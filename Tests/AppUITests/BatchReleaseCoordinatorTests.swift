import AgentContract
import AppCore
import Foundation
import Testing
@testable import AppUI

/// The stages of the queue without a build. A publication moves `main`, as the queue does.
@MainActor private final class FakeVerifier: AutonomyBacklogVerifying {
    var log: [String] = [], trains: [[AutonomyCandidate]] = []
    /// A tree that has one of these files fails its tests.
    var broken: Set<String> = [], buildFailure: AutonomyVerificationFailure?
    var staged: (String) throws -> Void = { _ in }
    let repository: String
    init(repository: String) { self.repository = repository }
    func count(_ step: String) -> Int { log.count { $0 == step } }

    func runTests(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        log.append("tests")
        let files = try await AutonomyGit.changedFiles(from: candidate.baseSHA, to: candidate.tree, in: repository)
        guard broken.isDisjoint(with: files) else { throw .testsFailed(log: "secret output") }
        return "passed"
    }
    private func stage(_ step: String, _ candidates: [AutonomyCandidate]) throws(AutonomyVerificationFailure) -> AutonomyStagedBuild {
        log.append("build"); trains.append(candidates)
        if let buildFailure { throw buildFailure }
        let nonce = "nonce-\(trains.count)"
        do { try staged(nonce) } catch { throw .files("test") }
        return .init(bootNonce: nonce, batchID: "batch-\(trains.count)", bundleSHA256: "hash", runIDs: Set(candidates.map(\.incidentID)))
    }
    func build(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild { try stage("build", [candidate]) }
    func buildTrain(_ candidates: [AutonomyCandidate], trainID: String) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild { try stage("train", candidates) }
    private func commit(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        let tip = try await AutonomyGit.main(in: repository), tree = try await AutonomyGit.rebase(candidate.tree, from: candidate.baseSHA, onto: tip, in: repository)
        let commit = try await AutonomyGit.text(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit-tree", tree, "-p", tip, "-m", candidate.title], in: repository)
        _ = try await AutonomyGit.run(["update-ref", "refs/heads/main", commit], in: repository)
        return commit
    }
    func publish(_ candidate: AutonomyCandidate, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String {
        log.append("publish")
        return try await commit(trains[trains.count - 1][0])
    }
    func publishTrain(_ candidates: [AutonomyCandidate], trainID: String, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> [UUID: String] {
        log.append("publish")
        var result: [UUID: String] = [:]
        for candidate in trains[trains.count - 1] { result[candidate.incidentID] = try await commit(candidate) }
        return result
    }
    func buildBranch(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String { log.append("branch-build"); return "branch" }
    func publishBranch(_ candidate: AutonomyCandidate, batchID: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String {
        log.append("publish-branch")
        return try await commit(candidate)
    }
    func runProjectCheck(_ check: AutonomyProjectCheck) async throws(AutonomyVerificationFailure) -> String { throw .noTests }
    func runWebChecks(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String { log.append("web"); return "passed" }
    func buildWebOnly(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String { throw .notAllowed("node") }
    func pushCommit(_ commit: String, to branch: String, repository: String) async throws(AutonomyVerificationFailure) { throw .queueBusy }
    func discardTrain(_ trainID: String, state: String) async { log.append("discard") }
    func stop() {}
}

@MainActor private final class Fixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("batch-release-" + UUID().uuidString)
    let model: WorkspaceModel, verifier: FakeVerifier
    var repository: String { model.state.projects[0].path }
    var pool: BatchReleaseCoordinator { model.batchReleases }
    var restarts: [AutonomousRestart] = [], isAway = true, watchdogStatus = AutonomyWatchdogStatus.current, later: TimeInterval = 0, remote: String?

    init() async throws {
        let folder = root.appendingPathComponent("repo")
        for path in [folder, root.appendingPathComponent("data")] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        // The ledger and the watchdog folder are beside the job store, so each fixture needs its own.
        model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store/store.sqlite")), capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("data/capability-ledger.sqlite")),
                               summaryResources: nil, jobStore: JobStore(file: root.appendingPathComponent("data/jobs.json")))
        model.handoffPlansDirectory = root.appendingPathComponent("plans")
        // The default depends on the memory of the computer.
        model.hostResources.maxBatchSize = 4
        verifier = FakeVerifier(repository: folder.path)
        var project = Project(path: folder.path)
        project.accessPresets = ["apple-signing", "github"]
        model.state.projects = [project]
        model.hostBundle = (root.appendingPathComponent("build/\(AppIdentity.bundleName)"), nil)
        let watchdog = model.autonomyWatchdog.watchdog, id = project.id, list = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../" + AutonomyProtectedPaths.repositoryPath).standardizedFileURL
        verifier.staged = { try FileManager.default.createDirectory(at: watchdog.pendingBundle($0), withIntermediateDirectories: true) }
        try await git(["init", "-q", "-b", "main"])
        try await commit(["Sources/App/Base.swift": "let base = 1\n", "Notes.txt": "1\n"])

        model.requestAutonomousWatchdogRestart = { [weak self] in self?.restarts.append($0); return true }
        let deployment = model.autonomyDeployment, executor = model.autonomyBacklogExecutor
        deployment.watchdogStatus = { [weak self] in self?.watchdogStatus ?? .notInstalled }
        deployment.slot = { _, _, _, _ in .done }; deployment.worksAfterStart = { true }
        executor.verification = verifier; executor.hostProjectID = { id }; executor.heavyTasks = { 0 }; executor.freeDisk = { _ in 1 << 40 }; executor.soak = 0
        executor.protectedPaths = { try AutonomyProtectedPaths(url: list) }
        executor.idleWindow = AutonomyRepairFixture.window(night: true); executor.readyForRestart = { [weak self] in self?.isAway ?? false }
        executor.runningBundleSHA256 = { "hash" }
        let base = try await main()
        executor.runningCommit = { base }
        executor.remoteMain = { [weak self] path in
            if let remote = self?.remote { return .commit(remote) }
            return (try? await AutonomyGit.main(in: path)).map(RemoteMainResult.commit) ?? .unreachable("git")
        }
        pool.bootSettleDelay = .zero; pool.queueRetry = 3600
        pool.clock = { [weak self] in Date().addingTimeInterval(self?.later ?? 0) }
        pool.start()
        try await eventually { self.pool.isSettled }
    }
    func finish() async {
        await pool.stop()
        try? FileManager.default.removeItem(at: root)
    }
    @discardableResult func git(_ arguments: [String]) async throws -> String {
        try await AutonomyGit.text(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"] + arguments, in: root.appendingPathComponent("repo").path)
    }
    func main() async throws -> String { try await git(["rev-parse", "refs/heads/main"]) }
    @discardableResult func commit(_ files: [String: String]) async throws -> String {
        for (path, text) in files {
            let file = root.appendingPathComponent("repo/" + path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        try await git(["add", "-A"]); try await git(["commit", "-q", "-m", "c"])
        return try await git(["rev-parse", "HEAD"])
    }
    /// A parked branch with one commit on the present `main`.
    @discardableResult func park(_ name: String, _ files: [String: String], manual: Bool = false, fast: Bool = false) async throws -> BatchPoolEntry {
        let base = try await main()
        try await git(["reset", "-q", "--hard"]); try await git(["checkout", "-q", "-B", name, base])
        let head = try await commit(files)
        try await git(["checkout", "-q", "main"])
        let entry = BatchPoolEntry(projectID: model.state.projects[0].id, ownerID: SlotOwnerID.chat(name), sourceKind: .interactiveChat, pinnedHeadSHA: head, baseSHA: base, title: name,
                                   needsManualLive: manual, fastLane: fast)
        #expect(try await model.autonomyIntake.ledger.parkBatchPoolEntry(entry) == .parked(entry, superseded: []))
        return entry
    }
    func park(_ names: String...) async throws -> [BatchPoolEntry] {
        var result: [BatchPoolEntry] = []
        for name in names { result.append(try await park(name, ["Sources/App/\(name).swift": "let x = 1\n"])) }
        return result
    }
    func status(_ entry: BatchPoolEntry) async throws -> BatchPoolStatus? { try await model.autonomyIntake.ledger.batchPoolEntry(entry.entryID)?.status }
    func statuses(_ entries: [BatchPoolEntry]) async throws -> [BatchPoolStatus?] {
        var result: [BatchPoolStatus?] = []
        for entry in entries { result.append(try await status(entry)) }
        return result
    }
    func look() async throws { pool.reconcile(); try await eventually { self.pool.isSettled } }
    func eventually(_ condition: () async throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<1500 { if try await condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        Issue.record("Not reached; phase \(String(describing: pool.release?.phase)), \(pool.entries.map { "\($0.title) \($0.status) \($0.detail ?? "")" }), \(verifier.log)", sourceLocation: sourceLocation)
        throw CancellationError()
    }
    func reach(_ phase: BatchReleasePhase?, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually({ self.pool.release?.phase == phase && self.pool.isSettled }, sourceLocation: sourceLocation)
    }
    /// Builds what waits and starts the new build.
    func install() async throws {
        try await look(); try await reach(.restartIssued)
        await model.autonomyDeployment.deploymentHealthy(try #require(pool.release?.bootNonce))
    }
}

@Suite @MainActor struct BatchReleaseCoordinatorTests {
    @Test func branchesWithDifferentBasesShareOneBuildAndOneRestart() async throws {
        let fixture = try await Fixture()
        let first = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"], manual: true)
        try await fixture.commit(["Notes.txt": "2\n"])
        let second = try await fixture.park("B", ["Sources/App/B.swift": "let b = 1\n"])
        try await fixture.look()
        #expect(fixture.verifier.log.isEmpty && fixture.pool.release == nil)
        let third = try await fixture.park("C", ["Sources/App/C.swift": "let c = 1\n"])
        try await fixture.install()
        #expect(fixture.verifier.log == ["tests", "build"] && fixture.restarts.count == 1 && fixture.restarts[0].backlogItemKey?.hasPrefix(BatchRelease.deploymentKeyPrefix) == true)
        #expect(fixture.verifier.trains[0].map(\.incidentID) == [second.entryID, third.entryID, first.entryID])
        #expect(fixture.model.autonomyDeployment.holder == .batchPool(batchID: "batch-1", entryIDs: [second.entryID, third.entryID, first.entryID]))
        #expect(!fixture.model.autonomyDeployment.claimBuild(.backlog(UUID())))
        // The entry follows the phase of the batch.
        try await fixture.eventually { try await fixture.status(first) == .awaitingManualLive }
        #expect(try await fixture.status(second) == .soak && fixture.pool.release?.phase == .awaitingManualLive && fixture.verifier.count("publish") == 0)
        await fixture.pool.confirmManualLive()
        try await fixture.reach(nil)
        #expect(try await fixture.statuses([first, second, third]) == [.shipped, .shipped, .shipped] && fixture.restarts.count == 1)
        let shipped = try #require(try await fixture.model.autonomyIntake.ledger.batchPoolEntry(first.entryID))
        #expect(try await fixture.main() == shipped.shippedSHA && shipped.patchID != nil && shipped.shippedSHA != first.pinnedHeadSHA)
        #expect(await fixture.model.batchPoolDelivery(of: "A", projectID: first.projectID, path: fixture.repository) == .shipped)
        await fixture.finish()
    }

    @Test func aBrokenBranchAndAConflictLeaveTheOthersInTheBuild() async throws {
        let fixture = try await Fixture()
        let clean = try await fixture.park("A", "B")
        let conflict = try await fixture.park("Clash", ["Sources/App/A.swift": "let other = 2\n"]), broken = try await fixture.park("Broken", ["Sources/App/Broken.swift": "?\n"])
        fixture.verifier.broken = ["Sources/App/Broken.swift"]
        try await fixture.look(); try await fixture.reach(.restartIssued)
        #expect(try await fixture.statuses(clean + [conflict, broken]) == [.stagedAwaitingRestart, .stagedAwaitingRestart, .conflict, .failed])
        // The last tests are the ones of the build.
        #expect(fixture.verifier.log.suffix(2) == ["tests", "build"] && fixture.verifier.count("build") == 1 && fixture.verifier.trains[0].map(\.incidentID) == clean.map(\.entryID))
        #expect(try await fixture.model.autonomyIntake.ledger.batchPoolEntry(broken.entryID)?.detail == "tests_failed")
        await fixture.finish()
    }

    @Test func aStagedBuildOutlivesTheTimeLimitAndIsMadeAgainOnlyForNewAppCode() async throws {
        let fixture = try await Fixture()
        let entries = try await fixture.park("A", "B", "C")
        fixture.isAway = false
        try await fixture.look(); try await fixture.reach(.stagedAwaitingRestart)
        #expect(fixture.model.autonomyDeployment.isDrainingForAutonomousRestart)
        fixture.later = 46 * 60
        for _ in 0..<3 { try await fixture.look() }
        try await fixture.commit(["Notes.txt": "2\n"])
        try await fixture.look()
        #expect(fixture.pool.release?.phase == .stagedAwaitingRestart && fixture.verifier.count("build") == 1 && fixture.restarts.isEmpty)
        try await fixture.commit(["Sources/App/Base.swift": "let base = 2\n"])
        try await fixture.look()
        try await fixture.eventually { fixture.verifier.count("build") == 2 && fixture.pool.release?.phase == .stagedAwaitingRestart }
        // Only once by itself.
        try await fixture.commit(["Sources/App/Base.swift": "let base = 3\n"])
        try await fixture.look(); try await fixture.reach(nil)
        #expect(try await fixture.statuses(entries) == [.needsAttention, .needsAttention, .needsAttention] && fixture.verifier.count("build") == 2)
        await fixture.finish()
    }

    @Test func withoutTheUsersLookTheOthersArePublished() async throws {
        let fixture = try await Fixture()
        let automatic = try await fixture.park("A", "B"), manual = try await fixture.park("C", ["Sources/App/C.swift": "let c = 1\n"], manual: true)
        try await fixture.install(); try await fixture.reach(.awaitingManualLive)
        try await fixture.look()
        #expect(fixture.pool.release?.phase == .awaitingManualLive)
        fixture.later = 31 * 60
        try await fixture.look(); try await fixture.reach(nil)
        #expect(try await fixture.statuses(automatic + [manual]) == [.shipped, .shipped, .installedUnpublished] && fixture.restarts.count == 1)
        #expect(fixture.verifier.count("publish") == 0 && fixture.verifier.count("publish-branch") == 2)
        #expect((try? await fixture.git(["cat-file", "-e", "main:Sources/App/C.swift"])) == nil)
        await fixture.finish()
    }

    @Test func aBadBuildGoesBackOnceAndOnlyTheSuspectIsKeptOut() async throws {
        let fixture = try await Fixture()
        fixture.model.autonomyDeployment.worksAfterStart = { false }
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("build/.replaced/\(AppIdentity.executableName)-nonce-1.app"), withIntermediateDirectories: true)
        let entries = try await fixture.park("Alpha", "Beta", "Gamma")
        try await fixture.look(); try await fixture.reach(.restartIssued)
        let projectID = entries[0].projectID
        _ = await fixture.model.autonomyIntake.commit {
            try await $0.record(AutonomySignal(kind: .diagnosticError, severity: .p0, code: "crash", projectID: projectID, detail: "Fatal error in Beta.swift"), now: Date().addingTimeInterval(1))
        }
        await fixture.model.autonomyIntake.settle()
        await fixture.model.autonomyDeployment.deploymentHealthy("nonce-1")
        try await fixture.reach(.rollingBack)
        try await fixture.eventually { fixture.restarts.count == 2 }
        #expect(fixture.restarts[1].backlogItemKey == nil)
        fixture.isAway = false
        await fixture.model.autonomyDeployment.deploymentHealthy(fixture.restarts[1].bootNonce)
        #expect(try await fixture.status(entries[1]) == .reverted)
        #expect(try await fixture.model.autonomyIntake.ledger.hasRevertedBreaker(ownerID: entries[1].ownerID, pinnedHeadSHA: entries[1].pinnedHeadSHA))
        // The others get one more try, and no second one.
        #expect(try await fixture.statuses([entries[0], entries[2]]) == [.ready, .ready])
        fixture.later = 31 * 60
        try await fixture.look(); try await fixture.reach(.stagedAwaitingRestart)
        await fixture.model.autonomyDeployment.restartTakenBack("unknown")
        #expect(fixture.pool.release?.phase == .stagedAwaitingRestart)
        await fixture.pool.restartTakenBack("nonce-2", isBuildAtFault: true)
        for status in try await fixture.statuses([entries[0], entries[2]]) { #expect(status == .reverted || status == .needsAttention) }
        #expect(fixture.pool.release == nil)
        await fixture.finish()
    }

    @Test func aBusyQueueKeepsTheTestedTree() async throws {
        let fixture = try await Fixture(), entries = try await fixture.park("A", "B", "C")
        fixture.verifier.buildFailure = .queueBusy
        try await fixture.look()
        #expect(fixture.pool.release?.phase == .waitingForQueue && fixture.model.autonomyDeployment.holder == nil)
        #expect(try await fixture.statuses(entries) == [.waitingForQueue, .waitingForQueue, .waitingForQueue])
        fixture.later = 61 * 60
        try await fixture.look()
        #expect(fixture.pool.release?.isWaitTold == true)
        fixture.verifier.buildFailure = nil
        try await fixture.look(); try await fixture.reach(.restartIssued)
        #expect(fixture.verifier.count("tests") == 1 && fixture.verifier.count("build") == 3)
        await fixture.finish()
    }

    @Test func otherFilesOnMainNeedNoSecondRestart() async throws {
        let fixture = try await Fixture(), entries = try await fixture.park("A", "B", "C")
        try await fixture.look(); try await fixture.reach(.restartIssued)
        try await fixture.commit(["Notes.txt": "2\n"])
        await fixture.model.autonomyDeployment.deploymentHealthy("nonce-1")
        try await fixture.reach(nil)
        #expect(try await fixture.statuses(entries) == [.shipped, .shipped, .shipped] && fixture.restarts.count == 1 && fixture.verifier.count("build") == 1)
        #expect(fixture.verifier.count("tests") == 2 && fixture.verifier.count("publish-branch") == 3)
        await fixture.finish()
    }

    @Test func aFastLaneEntryNeedsNoBuildAndHidesNoAppCode() async throws {
        let fixture = try await Fixture()
        let text = try await fixture.park("Text", ["guides/a.md": "a\n"], fast: true)
        // Its base was moved at parking, so the entry says that no file of the app is in it.
        let hidden = try await fixture.park("Hidden", ["Sources/App/Hidden.swift": "let h = 1\n"], fast: true)
        try await fixture.look()
        #expect(try await fixture.statuses([text, hidden]) == [.shipped, .needsAttention])
        #expect(fixture.restarts.isEmpty && fixture.verifier.count("build") == 0 && fixture.verifier.count("publish-branch") == 1)
        await fixture.finish()
    }

    @Test func withoutTheWatchdogEveryChangeWaitsForTheUser() async throws {
        let fixture = try await Fixture()
        fixture.watchdogStatus = .notInstalled
        let entries = try await fixture.park("A", "B", "C")
        try await fixture.look(); try await fixture.reach(.stagedAwaitingRestart)
        try await fixture.look()
        #expect(fixture.restarts.isEmpty && fixture.pool.entries.filter { entries.map(\.entryID).contains($0.entryID) }.allSatisfy(\.needsManualLive))
        await fixture.finish()
    }

    @Test func theStateOfARunAndItsEntryMatch() {
        for state in AutonomyBacklogExecutionState.allCases {
            guard let status = BatchPoolStatus(runState: state) else { continue }
            #expect(BatchPoolStatus(runState: status.runState) == status, "\(state)")
        }
        #expect(BatchPoolStatus(runState: .running) == nil && BatchPoolStatus(runState: .branchReadyUnverified) == nil)
    }

    @Test func anIdleSlotMovesToTheReleaseAndAConflictLeavesIt() async throws {
        let fixture = try await Fixture(), slot = fixture.root.appendingPathComponent("slot").path
        let entry = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        try await fixture.git(["worktree", "add", "-q", slot, "A"])
        func inSlot(_ arguments: [String]) async throws -> String { try await AutonomyGit.text(["-c", "user.name=T", "-c", "user.email=t@example.invalid"] + arguments, in: slot) }
        var chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: entry.projectID, title: "T", model: "")
        chat.worktree = ChatWorktree(path: slot, branch: "A"); chat.worktree?.poolOwnerID = SlotOwnerID.chat(chat.id)
        fixture.model.state.chats = [chat]
        try await fixture.git(["config", "user.name", "T"]); try await fixture.git(["config", "user.email", "t@example.invalid"])
        let released = try await fixture.commit(["Sources/App/A.swift": "let a = 1\n", "Notes.txt": "9\n"])
        // Uncommitted work stays as it is.
        try Data("x".utf8).write(to: URL(fileURLWithPath: slot + "/New.txt"))
        await fixture.model.rebaseIdleWarmSlot(chatID: chat.id, pinnedHeadSHA: entry.pinnedHeadSHA, onto: released)
        #expect(try await inSlot(["rev-parse", "HEAD"]) == entry.pinnedHeadSHA)
        _ = try await inSlot(["add", "-A"]); _ = try await inSlot(["commit", "-q", "-m", "later"])
        await fixture.model.rebaseIdleWarmSlot(chatID: chat.id, pinnedHeadSHA: entry.pinnedHeadSHA, onto: released)
        #expect(try await inSlot(["rev-parse", "HEAD~1"]) == released)
        let head = try await inSlot(["rev-parse", "HEAD"]), other = try await fixture.commit(["New.txt": "other\n"])
        await fixture.model.rebaseIdleWarmSlot(chatID: chat.id, pinnedHeadSHA: released, onto: other)
        let after = try await inSlot(["rev-parse", "HEAD"]), changes = try await inSlot(["status", "--porcelain"]), branch = try await inSlot(["symbolic-ref", "--short", "HEAD"])
        #expect(after == head && changes.isEmpty && branch == "A")
        await fixture.finish()
    }

    @Test func rollbackCompatibilityWithOlderDecoders() throws {
        // Older decoder that only knows the two original fields of AutonomyDeploymentTiming.
        struct LegacyTiming: Codable, Equatable {
            var backlogCooldown: TimeInterval
            var postRestartSoak: TimeInterval
        }
        let encodedNew = try JSONEncoder().encode(AutonomyDeploymentTiming(backlogCooldown: 600, postRestartSoak: 240, batchFlushThreshold: 4, batchFlushMaxAgeSeconds: 2400))
        let legacyDecoded = try JSONDecoder().decode(LegacyTiming.self, from: encodedNew)
        #expect(legacyDecoded == LegacyTiming(backlogCooldown: 600, postRestartSoak: 240))

        // New decoder reading legacy JSON without batchFlushThreshold / batchFlushMaxAgeSeconds.
        let encodedLegacy = try JSONEncoder().encode(LegacyTiming(backlogCooldown: 500, postRestartSoak: 200))
        let upgraded = try JSONDecoder().decode(AutonomyDeploymentTiming.self, from: encodedLegacy)
        #expect(upgraded.backlogCooldown == 500)
        #expect(upgraded.postRestartSoak == 200)
        #expect(upgraded.batchFlushThreshold == AutonomyDeploymentTiming.defaultBatchFlushThreshold)
        #expect(upgraded.batchFlushMaxAgeSeconds == AutonomyDeploymentTiming.defaultBatchFlushMaxAgeSeconds)

        // Unknown newer statuses degrade safely to fail-closed fallbacks.
        let unknownStatus = try JSONDecoder().decode(BatchPoolStatus.self, from: Data("\"futureStatus\"".utf8))
        #expect(unknownStatus == .needsAttention)
        let unknownPause = try JSONDecoder().decode(HandoffPlanPauseReason.self, from: Data("\"futurePause\"".utf8))
        #expect(unknownPause == .planModified)
    }
}
