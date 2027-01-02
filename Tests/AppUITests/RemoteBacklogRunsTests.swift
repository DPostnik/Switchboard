import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@Suite("RemoteBacklogRuns")
struct RemoteBacklogRunsTests {
    @MainActor
    private static func makeModel(folder: URL) -> (model: WorkspaceModel, project: Project) {
        let model = WorkspaceModel(
            store: AppStore(file: folder.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: folder.appendingPathComponent("cap.sqlite")),
            summaryResources: nil,
            jobStore: JobStore(file: folder.appendingPathComponent("jobs.json"))
        )
        model.worktrees = GitWorktrees(root: folder.appendingPathComponent("worktrees"))
        model.autonomyBacklogExecutor.bootSettleDelay = .zero
        model.autonomyBacklogExecutor.safetyInterval = .seconds(3600)
        var project = Project(path: folder.appendingPathComponent("Repo").path)
        project.autonomyMode = .fullCycle
        model.state.projects = [project]
        model.state.browserEnabled = false
        return (model, project)
    }

    @MainActor
    private static func seedRun(
        model: WorkspaceModel,
        project: Project,
        title: String,
        configure: (inout AutonomyBacklogRun) -> Void
    ) async throws -> AutonomyBacklogRun {
        let now = Date()
        let itemKey = AutonomyBacklogKey.itemKey(projectID: project.id, source: "local", section: nil, title: title)
        let contentHash = AutonomyBacklogKey.contentHash(title: title, details: "details")
        let workItem = AutonomyBacklogWorkItem(
            itemKey: itemKey, projectID: project.id, source: "local", section: nil, title: title,
            contentHash: contentHash, backlogStatus: .ready, statusProvenance: .userUI, phase: .groomed,
            updatedAt: now
        )
        try await model.autonomyIntake.ledger.upsertBacklogWorkItem(workItem)
        var run = AutonomyBacklogRun(
            itemKey: itemKey, projectID: project.id, contentHash: contentHash,
            state: .queued, baseBranch: "main", baseSHA: "abc1234", deliveryMode: .fullCycle, createdAt: now
        )
        let claim = try await model.autonomyIntake.ledger.claimBacklogRun(run)
        #expect(claim == .claimed)
        configure(&run)
        let updated = try await model.autonomyIntake.ledger.updateBacklogRun(run, from: .queued, now: now)
        #expect(updated)
        return run
    }

    @Test @MainActor func remoteRunCardsExposePlainStatusesAndPrimaryPlusSecondaryActions() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-runs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let (model, project) = Self.makeModel(folder: folder)

        // 1. Active run (queuedForVerify -> stoppable in secondary menu, plain-language detail, branch chip).
        let activeRun = try await Self.seedRun(model: model, project: project, title: "Verify UI") { run in
            run.state = .queuedForVerify
            run.branch = "switchboard/verify-ui"
        }
        // 2. Active run waiting for quota (queuedQuotaWait -> stoppable, plain-language quota explanation).
        let quotaRun = try await Self.seedRun(model: model, project: project, title: "Quota UI") { run in
            run.state = .queuedQuotaWait
            run.branch = "switchboard/quota-ui"
        }
        // 3. Quarantined due to protectedPathViolation (code in checkout, cannot auto-publish, retry + discard).
        let protectedRun = try await Self.seedRun(model: model, project: project, title: "Touch protected") { run in
            run.state = .quarantined
            run.quarantineReason = .protectedPathViolation
            run.clonePath = folder.appendingPathComponent("clone-protected").path
            run.branch = "switchboard/touch-protected"
        }
        // 4. Quarantined due to testsFailed (takeOver and releaseToUser primary + discard secondary, failure + review details).
        let failedRun = try await Self.seedRun(model: model, project: project, title: "Fix tests") { run in
            run.state = .quarantined
            run.quarantineReason = .testsFailed
            run.lastFailureDetail = "OverviewTests failed"
            run.evaluationSummary = "Missing edge case"
            run.clonePath = folder.appendingPathComponent("clone-failed").path
            run.branch = "switchboard/fix-tests"
        }
        // 5. Published but close pending (closePending primary, no discard).
        let closePendingRun = try await Self.seedRun(model: model, project: project, title: "Close item") { run in
            run.state = .publishedClosePending
        }
        // 6. Installed unpublished (retryPublish primary + discard secondary, plain reason).
        let unpublishedRun = try await Self.seedRun(model: model, project: project, title: "Retry pub") { run in
            run.state = .installedUnpublished
            run.unpublishedReason = "remote_main_moved"
        }
        // 7. Verified full-cycle ready branch (plain auto-merge explanation + discard in secondary menu).
        let readyRun = try await Self.seedRun(model: model, project: project, title: "Ready branch") { run in
            run.state = .branchReady
            run.candidateTree = "deadbeef"
            run.branch = "switchboard/ready-branch"
            run.deliveryMode = .fullCycle
        }

        await model.autonomyBacklogExecutor.recover()
        let cards = model.remoteBacklogCards(projectID: project.id)
        func card(_ id: String) throws -> RemoteBacklogCard {
            try #require(cards.first { $0.id == id })
        }

        let active = try card("run-active:\(activeRun.runID.uuidString)")
        #expect(active.category == "working")
        #expect(active.actions.isEmpty)
        #expect(active.secondaryActions == ["stop"])
        #expect(active.chips.contains("switchboard/verify-ui"))
        #expect(active.detail != nil && !(active.detail?.isEmpty ?? true))
        #expect(active.texts != nil)

        let quota = try card("run-active:\(quotaRun.runID.uuidString)")
        #expect(quota.secondaryActions == ["stop"])
        #expect(quota.detail?.contains("quota") == true || quota.texts?["en"]?.detail?.contains("quota") == true)

        let protected = try card("run-stopped:\(protectedRun.runID.uuidString)")
        #expect(protected.category == "attention")
        #expect(protected.actions == ["coordinator"])
        #expect(protected.secondaryActions == ["releaseToUser", "discard"])
        #expect(protected.warns == nil)
        #expect(protected.chips.contains("switchboard/touch-protected"))
        #expect(protected.chips.count == 2)
        #expect(protected.detail?.contains("protected") == true || protected.texts?["en"]?.detail?.contains("protected") == true)
        #expect(protected.detail?.contains("автоматически") == true || protected.texts?["ru"]?.detail?.contains("автоматически") == true)

        let failed = try card("run-stopped:\(failedRun.runID.uuidString)")
        #expect(failed.actions == ["takeOver", "releaseToUser"])
        #expect(failed.secondaryActions == ["discard"])
        #expect(failed.detail?.contains("OverviewTests failed") == true)
        #expect(failed.detail?.contains("Missing edge case") == true)
        #expect(failed.chips.contains("switchboard/fix-tests"))

        let closePending = try card("run-stopped:\(closePendingRun.runID.uuidString)")
        #expect(closePending.actions == ["closePending"])
        #expect(closePending.secondaryActions == nil)
        #expect(closePending.warns == true)

        let unpublished = try card("run-stopped:\(unpublishedRun.runID.uuidString)")
        #expect(unpublished.actions == ["retryPublish"])
        #expect(unpublished.secondaryActions == ["releaseToUser", "discard"])
        #expect(unpublished.warns == true)
        #expect(unpublished.detail?.contains("main") == true)

        let ready = try card("run-ready:\(readyRun.runID.uuidString)")
        #expect(ready.category == "merge")
        #expect(ready.actions == ["deliver"])
        #expect(ready.secondaryActions == ["takeOver", "releaseToUser", "discard"])
        #expect(ready.detail?.contains("automatically") == true || ready.texts?["en"]?.detail?.contains("automatically") == true)
    }

    @Test @MainActor func protectedPathCardsCarryTheirReasonFilesAndDiff() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-zones-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var (model, project) = Self.makeModel(folder: folder)
        project.autonomyProtectedPaths = ["Sources/Legacy.swift"]
        model.state.projects = [project]

        let files = (0..<25).map { "Sources/Yellow\($0).swift" }
        let yellow = try await Self.seedRun(model: model, project: project, title: "Yellow") { run in
            run.state = .branchReady; run.candidateTree = "tree"; run.branch = "autonomy/yellow"; run.deliveryMode = .branchOnly; run.yellowProtectedFiles = files
        }
        let green = try await Self.seedRun(model: model, project: project, title: "Green") { run in
            run.state = .branchReady; run.candidateTree = "tree"; run.branch = "autonomy/green"
        }
        func stop(_ title: String, _ reason: AutonomyBacklogQuarantineReason, _ configure: (inout AutonomyBacklogRun) -> Void) async throws -> AutonomyBacklogRun {
            try await Self.seedRun(model: model, project: project, title: title) { $0.state = .quarantined; $0.quarantineReason = reason; configure(&$0) }
        }
        let predicted = try await stop("Predicted", .protectedPathsPredicted) { $0.redProtectedFiles = ["Package.swift"] }
        let changed = try await stop("Changed", .protectedPathViolation) { $0.redProtectedFiles = ["AGENTS.md"]; $0.yellowProtectedFiles = ["Sources/Y.swift"] }
        let legacy = try await stop("Legacy", .protectedPathViolation) { $0.actualChangedFiles = ["Sources/Legacy.swift", "Sources/Free.swift"] }
        let conflict = try await stop("Conflict", .rebaseConflict) { $0.yellowProtectedFiles = ["Sources/Y.swift"]; $0.userApprovedYellowDelivery = true }
        let merge = try await stop("Merge", .mergeConflict) { _ in }

        await model.autonomyBacklogExecutor.recover()
        let cards = model.remoteBacklogCards(projectID: project.id)
        func card(_ run: AutonomyBacklogRun, _ kind: String = "run-stopped") throws -> RemoteBacklogCard {
            try #require(cards.first { $0.id == "\(kind):\(run.runID.uuidString)" })
        }
        let ready = try card(yellow, "run-ready")
        #expect(ready.reasonCode == "yellowProtectedPaths" && ready.matchedFiles == Array(files.prefix(RemoteBacklogCard.matchedFilesLimit)) && ready.warns == nil)
        #expect(ready.actions == ["deliver"] && ready.diffURL == nil)
        let plain = try card(green, "run-ready")
        #expect(plain.reasonCode == nil && plain.matchedFiles == nil && plain.diffURL == nil)

        for (run, code, matched) in [(predicted, "protectedPathsPredicted", ["Package.swift"]), (changed, "protectedPathViolation", ["AGENTS.md"]),
                                     (legacy, "protectedPathViolation", ["Sources/Legacy.swift"]), (conflict, "rebaseConflict", ["Sources/Y.swift"])] {
            let stopped = try card(run)
            #expect(stopped.reasonCode == code && stopped.matchedFiles == matched && stopped.warns == nil)
            #expect(stopped.actions == ["coordinator"] && stopped.secondaryActions == ["releaseToUser", "discard"])
            #expect(AutonomyBacklogRunsView.goesToCoordinator(run) && !AutonomyBacklogRunsView.isFixAndMerge(run))
        }
        let other = try card(merge)
        #expect(other.reasonCode == nil && other.matchedFiles == nil && other.actions == ["retry"])

        func waiting(_ reason: AutonomyBacklogExecutor.WaitReason) -> RemoteBacklogCard {
            model.remoteRunCard(.active(.init(id: "key", projectID: project.id, title: "Wait", run: nil, reason: reason)), .english)
        }
        let held = waiting(.yellowBranchesWaitForUser)
        #expect(held.reasonCode == "yellowBranchesWaitForUser" && held.warns == nil && held.actions.isEmpty && held.detail?.isEmpty == false)
        #expect(waiting(.slot).reasonCode == nil)

        let item = BacklogHostItem(source: "local", title: "Red", details: "text", readiness: "needs_decision", itemKey: "k", contentHash: "h")
        func decision(_ protection: AutonomyBacklogGroomer.ProtectedPathAssessment) -> RemoteBacklogCard {
            let entry = AutonomyBacklogDecisionEntry(projectID: project.id, projectName: "P", item: item, spec: nil, isUnconfirmedReady: false, protection: protection, protectedFiles: files)
            return model.remoteDecisionCard(.backlog(entry, isReady: false), .english)
        }
        let red = decision(.confirmedProtected)
        #expect(red.reasonCode == "protectedPathsPredicted" && red.matchedFiles?.count == RemoteBacklogCard.matchedFilesLimit && red.warns == nil && red.actions == ["coordinator", "postpone", "close"])
        #expect(decision(.clear).reasonCode == nil && decision(.clear).matchedFiles == nil)
    }

    @Test @MainActor func cardsOfARepairNameTheirSourceAndStandOut() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-repairs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = Self.makeModel(folder: folder)
        func run(_ state: AutonomyBacklogExecutionState, isRepair: Bool, _ configure: (inout AutonomyBacklogRun) -> Void = { _ in }) -> AutonomyBacklogRun {
            var run = AutonomyBacklogRun(itemKey: "k", projectID: project.id, contentHash: "h", state: state, baseBranch: "main", baseSHA: "s", createdAt: Date())
            run.candidateTree = "tree"
            if isRepair { run.runSource = .incident(incidentID: UUID(), severity: .p1); run.incidentTitle = "diagnosticError (x)" }
            configure(&run)
            return run
        }
        func active(_ run: AutonomyBacklogRun?) -> RemoteBacklogCard { model.remoteRunCard(.active(.init(id: "k", projectID: project.id, title: "T", run: run, reason: nil)), .english) }
        func ready(_ run: AutonomyBacklogRun) -> RemoteBacklogCard {
            model.remoteRunCard(.ready(.init(run: run, title: "T", isVerified: true, isStaleBase: false, isSwitchboard: true, installs: true)), .english)
        }
        func stopped(_ run: AutonomyBacklogRun) -> RemoteBacklogCard { model.remoteRunCard(.stopped(run), .english) }
        let yellow: (inout AutonomyBacklogRun) -> Void = { $0.deliveryMode = .branchOnly; $0.yellowProtectedFiles = ["Y.swift"] }
        let red: (inout AutonomyBacklogRun) -> Void = { $0.quarantineReason = .protectedPathViolation; $0.redProtectedFiles = ["AGENTS.md"] }

        for isRepair in [true, false] {
            let source = isRepair ? "self_healing" : nil, warns = isRepair ? true : nil
            #expect(active(run(.running, isRepair: isRepair)).sourceCode == source)
            let branch = ready(run(.branchReady, isRepair: isRepair, yellow)), stop = stopped(run(.quarantined, isRepair: isRepair, red))
            #expect(branch.sourceCode == source && branch.warns == warns && branch.actions == ["deliver"] && branch.reasonCode == "yellowProtectedPaths")
            #expect(stop.sourceCode == source && stop.warns == warns && stop.actions == ["coordinator"] && stop.matchedFiles == ["AGENTS.md"])
            #expect(ready(run(.branchReady, isRepair: isRepair)).warns == nil)
            #expect(try JSONDecoder().decode(RemoteBacklogCard.self, from: JSONEncoder().encode(stop)) == stop)
        }
        #expect(active(nil).sourceCode == nil)
    }

    @Test @MainActor func aDiffLinkNeedsABranchOnGitHubAndNeverCarriesASignIn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-diff-\(UUID().uuidString)")
        let refs = folder.appendingPathComponent(".git/refs/remotes/origin/autonomy")
        try FileManager.default.createDirectory(at: refs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        var run = AutonomyBacklogRun(itemKey: "k", projectID: UUID(), contentHash: "h", baseBranch: "main", baseSHA: "s", createdAt: Date())
        func link(_ address: String, branch: String? = "autonomy/x") throws -> String? {
            try "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = \(address)\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n"
                .write(to: folder.appendingPathComponent(".git/config"), atomically: true, encoding: .utf8)
            run.branch = branch
            return WorkspaceModel.remoteDiffURL(run, repository: folder.path)
        }
        #expect(try link("https://github.com/o/r.git") == nil)
        try Data("abc\n".utf8).write(to: refs.appendingPathComponent("x"))
        for address in ["https://github.com/o/r.git", "https://user:secret@github.com/o/r", "git@github.com:o/r.git"] {
            #expect(try link(address) == "https://github.com/o/r/compare/main...autonomy/x")
        }
        for address in ["https://example.com/o/r.git", "javascript:alert(1)", "/tmp/r.git", "https://github.com.example.com/o/r"] { #expect(try link(address) == nil) }
        for branch in [nil, "autonomy", "../x", "autonomy/x?y"] { #expect(try link("https://github.com/o/r.git", branch: branch) == nil) }
    }

    @Test @MainActor func remoteBacklogActionsExecuteDiscardAndStopWithDigestChecks() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-runs-act-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let (model, project) = Self.makeModel(folder: folder)
        let cloneDir = model.worktrees.root.appendingPathComponent("repo/backlog-discard")
        try FileManager.default.createDirectory(at: cloneDir, withIntermediateDirectories: true)

        let stoppedRun = try await Self.seedRun(model: model, project: project, title: "Discard me") { run in
            run.state = .quarantined
            run.quarantineReason = .testsFailed
            run.clonePath = cloneDir.path
        }
        let queuedRun = try await Self.seedRun(model: model, project: project, title: "Stop me") { run in
            run.state = .queuedForVerify
        }

        model.autonomyBacklogExecutor.start()
        for _ in 0..<500 where !model.autonomyBacklogExecutor.isReady {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.autonomyBacklogExecutor.isReady)
        let cards = model.remoteBacklogCards(projectID: project.id)
        let stoppedCard = try #require(cards.first { $0.id == "run-stopped:\(stoppedRun.runID.uuidString)" })
        let queuedCard = try #require(cards.first { $0.id == "run-active:\(queuedRun.runID.uuidString)" })

        // Wrong digest must be refused.
        await #expect(throws: RemoteFailure.self) {
            try await model.executeRemote(.backlogAction(
                owner: "o", device: "d", project: project.id.uuidString,
                card: stoppedCard.id, action: .discard, digest: "stale"
            ))
        }
        // Unlisted action must be refused.
        await #expect(throws: RemoteFailure.self) {
            try await model.executeRemote(.backlogAction(
                owner: "o", device: "d", project: project.id.uuidString,
                card: stoppedCard.id, action: .closePending, digest: stoppedCard.digest
            ))
        }

        // Valid discard dismisses the run and deletes its checkout.
        let discardResult = try await model.executeRemote(.backlogAction(
            owner: "o", device: "d", project: project.id.uuidString,
            card: stoppedCard.id, action: .discard, digest: stoppedCard.digest
        ))
        #expect(discardResult == "submitted")
        #expect(!model.autonomyBacklogExecutor.runs.contains { $0.runID == stoppedRun.runID })
        #expect(!FileManager.default.fileExists(atPath: cloneDir.path))

        // Valid stop transitions an active run to cancelled.
        let stopResult = try await model.executeRemote(.backlogAction(
            owner: "o", device: "d", project: project.id.uuidString,
            card: queuedCard.id, action: .stop, digest: queuedCard.digest
        ))
        #expect(stopResult == "submitted")
        #expect(model.autonomyBacklogExecutor.runs.first { $0.runID == queuedRun.runID }?.state == .cancelled)
        await model.autonomyBacklogExecutor.stop()
    }

    @Test @MainActor func remoteDiscardWorksBeforeExecutorIsReadyForArchivedQuarantinedRunAndIsIdempotent() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-discard-archived-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let (model, project) = Self.makeModel(folder: folder)
        var archivedChat = Chat(id: UUID().uuidString, projectID: project.id, title: "Archived worker", model: "")
        archivedChat.archived = true
        model.state.chats = [archivedChat]
        model.postNotice(threadID: archivedChat.id, title: "Quarantined", identifier: "notice-q")

        let stoppedRun = try await Self.seedRun(model: model, project: project, title: "Archived quarantined run") { run in
            run.state = .quarantined
            run.quarantineReason = .evaluationRejected
            run.chatID = archivedChat.id
            run.branch = "switchboard/backlog-archived"
        }

        // Load runs without `start()`, reproducing the post-restart window where cards are shown while `isReady == false`.
        await model.autonomyBacklogExecutor.loadRuns()
        #expect(!model.autonomyBacklogExecutor.isReady)
        let card = try #require(model.remoteBacklogCards(projectID: project.id).first { $0.id == "run-stopped:\(stoppedRun.runID.uuidString)" })
        #expect(card.canRestoreChat == true)
        #expect(card.secondaryActions == ["discard"])

        let discardCommand = try RemoteCommand.backlogAction(
            owner: "o", device: "d", project: project.id.uuidString,
            card: card.id, action: .discard, digest: card.digest
        )
        #expect(try await model.executeRemote(discardCommand) == "submitted")
        #expect(!model.autonomyBacklogExecutor.runs.contains { $0.runID == stoppedRun.runID })
        #expect(model.remoteBacklogCards(projectID: project.id).allSatisfy { $0.id != card.id })
        #expect(model.notices.allSatisfy { $0.threadID != archivedChat.id })
        #expect(try await model.autonomyIntake.ledger.backlogRun(stoppedRun.runID)?.state == .dismissed)

        // Recovery must not resurrect the dismissed run.
        await model.autonomyBacklogExecutor.recover()
        #expect(!model.autonomyBacklogExecutor.runs.contains { $0.runID == stoppedRun.runID })

        // Replaying the same discard command is idempotent.
        #expect(try await model.executeRemote(discardCommand) == "submitted")
    }

    @Test @MainActor func aReleasedRunLeavesTheCardsAndTheBriefing() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-release-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = Self.makeModel(folder: folder), clone = folder.appendingPathComponent("clone").path
        let coded = try await Self.seedRun(model: model, project: project, title: "Coded") { $0.state = .quarantined; $0.quarantineReason = .testsFailed; $0.clonePath = clone }
        let empty = try await Self.seedRun(model: model, project: project, title: "Empty") { $0.state = .quarantined; $0.quarantineReason = .preparingFailed }
        let sealed = try await Self.seedRun(model: model, project: project, title: "Sealed") { $0.state = .quarantined; $0.quarantineReason = .cloneTampered; $0.clonePath = clone }
        let network = try await Self.seedRun(model: model, project: project, title: "Network") { $0.state = .quarantined; $0.quarantineReason = .needsNetwork }
        let networkCoded = try await Self.seedRun(model: model, project: project, title: "NetworkCoded") { $0.state = .quarantined; $0.quarantineReason = .needsNetwork; $0.clonePath = clone }
        let protectedRun = try await Self.seedRun(model: model, project: project, title: "Protected") { $0.state = .quarantined; $0.quarantineReason = .protectedPathViolation; $0.clonePath = clone }
        let yellow = try await Self.seedRun(model: model, project: project, title: "Yellow") { $0.state = .branchReady; $0.yellowProtectedFiles = ["Y.swift"] }
        let installed = try await Self.seedRun(model: model, project: project, title: "Installed") { $0.state = .installedUnpublished }
        await model.autonomyBacklogExecutor.loadRuns()
        func actions(_ run: AutonomyBacklogRun) async -> [String]? {
            await model.assistantBriefing(projectIDs: [project.id]).trulyNeedsYou.first { $0.id == "run:" + run.runID.uuidString }?.actions
        }
        #expect(await actions(coded) == ["take_over", "release_to_user", "discard"])
        #expect(await actions(empty) == ["retry", "discard"])
        #expect(await actions(sealed) == ["retry", "discard"])
        #expect(await actions(network) == ["run_standard_role", "discard"])
        #expect(await actions(networkCoded) == ["run_standard_role", "take_over", "discard"])
        #expect(await actions(protectedRun) == ["coordinator", "release_to_user", "discard"])
        #expect(await actions(yellow) == ["merge_branch", "take_over", "discard"])
        #expect(await actions(installed) == ["retry_publish", "release_to_user", "discard"])

        let card = try #require(model.remoteBacklogCards(projectID: project.id).first { $0.id == "run-stopped:\(coded.runID.uuidString)" })
        let command = try RemoteCommand.backlogAction(owner: "o", device: "d", project: project.id.uuidString, card: card.id, action: .releaseToUser, digest: card.digest)
        #expect(try await model.executeRemote(command) == "submitted")
        #expect(try await model.autonomyIntake.ledger.backlogRun(coded.runID)?.state == .handedOffToUser)
        #expect(await actions(coded) == nil && model.remoteBacklogCards(projectID: project.id).allSatisfy { $0.id != card.id })
        // The same click again changes nothing and is no failure.
        #expect(try await model.executeRemote(command) == "submitted")
    }

    /// A picked option, or the user's own words while the recommended "Do it" is still selected.
    @Test(arguments: [(1, nil, true), (0, "Close as duplicate", true), (2, nil, false), (0, "Отложить", false)] as [(Int, String?, Bool)])
    @MainActor func aClosingOrDeferringAnswerNeverStartsTheItem(_ answer: Int, _ written: String?, _ closes: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("remote-answer-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (model, project) = Self.makeModel(folder: folder), ledger = model.autonomyIntake.ledger
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../ChatDirectoryRuntime/backlog.py").standardizedFileURL
        model.autonomyBacklogGrooming.script = script
        try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
        let file = URL(fileURLWithPath: project.path).appendingPathComponent("BACKLOG.md")
        try Data("- [ ] **Decide** [needs_decision] — text\n".utf8).write(to: file)
        var row = AutonomyBacklogWorkItem(
            itemKey: AutonomyBacklogKey.itemKey(projectID: project.id, source: "local", section: nil, title: "Decide"), projectID: project.id, source: "local", section: nil,
            title: "Decide", contentHash: AutonomyBacklogKey.contentHash(title: "Decide", details: "text"), backlogStatus: .needsDecision, statusProvenance: .fileTag, phase: .groomed, updatedAt: Date()
        )
        row.spec = .init(summary: "S", decisionQuestions: [.init(question: "What now?", options: ["Do it", "Закрыть как дубликат этих планов", "Defer"], recommendation: "Do it")])
        try await ledger.upsertBacklogWorkItem(row)
        await model.refreshBacklog(project.id, script: script)

        let card = try #require(model.remoteBacklogCards(projectID: project.id).first { $0.title == "Decide" })
        #expect(card.questions.first?.recommended == 0)
        #expect(try await model.executeRemote(.backlogAction(owner: "o", device: "d", project: project.id.uuidString, card: card.id, action: .approve, digest: card.digest,
                                                             answers: [answer], input: written)) == "submitted")
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.hasPrefix(closes ? "- [x] **Decide** [needs_decision]" : "- [ ] **Decide** [deferred]"), "\(text)")
        #expect(try await ledger.backlogWorkItem(key: row.itemKey)?.backlogStatus != .ready)
        #expect(try await ledger.activeBacklogRuns().isEmpty && model.autonomyBacklogExecutor.runs.isEmpty)
        await model.autonomyBacklogExecutor.stop()
    }
}
