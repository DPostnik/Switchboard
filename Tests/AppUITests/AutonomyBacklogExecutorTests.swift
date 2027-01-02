import AgentContract
import AppKit
import Foundation
import SwiftUI
import TestSupport
import Testing
@testable import ACPAdapter
@testable import AppCore
@testable import AppUI

private typealias Executor = AutonomyBacklogExecutor
private typealias Run = AutonomyBacklogRun
private typealias State = AutonomyBacklogExecutionState
private typealias Reason = AutonomyBacklogQuarantineReason
private typealias Failure = AutonomyBacklogExecutor.ActionFailure

/// Answers in place of the sandboxed checks.
@MainActor private final class FakeBacklogVerification: AutonomyBacklogVerifying {
    var checks: [AutonomyProjectCheck] = [], pushed: [String] = []
    var onCheck: (AutonomyProjectCheck) async throws(AutonomyVerificationFailure) -> Void = { _ in }
    /// Whether the app's own tests find something to run.
    var hasTests = false
    func runTests(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        guard hasTests else { throw .noTests }
        return "ok"
    }
    func runProjectCheck(_ check: AutonomyProjectCheck) async throws(AutonomyVerificationFailure) -> String {
        checks.append(check)
        try await onCheck(check)
        return "ok"
    }
    func build(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild { throw .queueBusy }
    func publish(_ candidate: AutonomyCandidate, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String { throw .queueBusy }
    func buildBranch(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String { throw .queueBusy }
    func runWebChecks(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String { throw .noTests }
    func buildWebOnly(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String { throw .queueBusy }
    func publishBranch(_ candidate: AutonomyCandidate, batchID: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String { throw .queueBusy }
    func pushCommit(_ commit: String, to branch: String, repository: String) async throws(AutonomyVerificationFailure) { pushed.append(branch + " " + commit) }
    func stop() {}
}

/// Holds a worker until the test lets it go.
@MainActor private final class Gate {
    var isOpen = false
    func pass() async { while !isOpen, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) } }
}

/// The app over a real git repository, the real `backlog.py` and a real ledger; only the worker and the checks are made up.
@MainActor private final class Fixture {
    static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../ChatDirectoryRuntime/backlog.py").standardizedFileURL
    static func backlog(_ titles: [String], tag: String = "ready", details: String = "text") -> String { titles.map { "- [ ] **\($0)** [\(tag)] — \(details)\n" }.joined() }

    let root: URL, model: WorkspaceModel, agent: PlanModelTestAgent, connection: AgentConnectionID
    let verification = FakeBacklogVerification()
    private(set) var base = ""
    /// The runs that a worker started on, and what it was told.
    var worked: [Run] = [], prompts: [String] = []
    var work: @MainActor (Run) async throws -> Executor.TurnResult = { _ in .finished }
    /// How often the executor read the backlog; `onList` runs before each read.
    var lists = 0
    var onList: @MainActor (Int) throws -> Void = { _ in }
    private var known: (text: String, snapshot: BacklogHostSnapshot)?

    var executor: Executor { model.autonomyBacklogExecutor }
    var ledger: AutonomyLedger { model.autonomyIntake.ledger }
    var project: Project { model.state.projects[0] }
    var repository: URL { URL(fileURLWithPath: project.path) }
    var file: URL { repository.appendingPathComponent("BACKLOG.md") }

    init(_ titles: [String] = ["Fix"], tag: String = "ready", profile: AgentProfile = AgentIntegrationFactory.claudeProfile,
         resources: any HostResourceProvider = StaticHostResourceProvider()) async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("backlog-executor-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("Shop")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var profile = profile
        profile.installation = nil
        connection = profile.connection
        let isGemini = profile.engine == .antigravity
        agent = PlanModelTestAgent(connection: connection, models: isGemini ? [AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini", defaultEffort: "medium", efforts: ["low", "medium"])] : [])
        await agent.setCancelReply(.success(.requested)); await agent.setAnswerReply(.success(()))
        let window = LimitWindow(id: "w", remainingPercent: 80, durationMinutes: 300, resetsAt: Date().addingTimeInterval(3600))
        await agent.setLimits(AccountLimits(buckets: ["all", "codex", "gemini"].map { .init(id: $0, name: $0, windows: [window]) }, ordinaryUsageAllowed: nil, fetchedAt: Date()))
        model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: agent, home: root, generationHome: root, generationExecutable: nil)],
                               store: AppStore(file: root.appendingPathComponent("meta.sqlite")), capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                               summaryResources: nil, summaryHome: root.appendingPathComponent("claude"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")),
                               hostResourceProvider: resources)
        model.handoffPlansDirectory = root.appendingPathComponent("plans"); model.handoffProposalDirectory = root.appendingPathComponent("proposals")
        model.chatArchiveDirectory = root.appendingPathComponent("archive"); model.chatControlDirectory = root.appendingPathComponent("control")
        model.turnCheckDelay = .seconds(60)
        model.worktrees = GitWorktrees(root: root.appendingPathComponent("worktrees"))
        model.hostBundle = (root.appendingPathComponent("build/\(AppIdentity.bundleName)"), nil)
        var project = Project(path: folder.path)
        project.chatRoleID = AgentRoleID.developer; project.autonomyMode = .branchOnly; project.autonomyAllowedProviders = [connection.agent.rawValue]
        model.state.projects = [project]; model.state.browserEnabled = false
        model.state.coordinatorAutonomyEnabled = true; model.state.coordinatorLaunchMandateEnabled = true
        if isGemini { model.state.agentModels = [connection.agent.rawValue: "gemini-4-neon"] }
        model.coordinatorAutomation.boundaryOverride = { _ in true }

        let executor = model.autonomyBacklogExecutor
        executor.bootSettleDelay = .zero; executor.safetyInterval = .seconds(3600); executor.watchDebounce = .milliseconds(20); executor.retryInterval = 0.05
        executor.hostProjectID = { nil }; executor.freeDisk = { _ in 1 << 40 }; executor.heavyTasks = { 0 }; executor.remoteMain = { _ in .unreachable("test") }
        executor.verification = verification
        executor.workerOverride = { [weak self] run, prompt in
            guard let self else { return .uncertain }
            self.worked.append(run); self.prompts.append(prompt)
            do { return try await self.work(run) } catch { Issue.record(error); return .failed("test") }
        }
        work = { [weak self] run in try self?.edit(run); return .finished }
        model.autonomyBacklogGrooming.script = Self.script
        model.autonomyBacklogGrooming.listOverride = { [weak self] _ in
            guard let self else { throw CancellationError() }
            self.lists += 1
            try self.onList(self.lists)
            return try await self.list()
        }

        for name in ["A.swift", "B.swift", "C.swift"] { try write(name, "let value = 1\n") }
        try write("BACKLOG.md", Self.backlog(titles, tag: tag))
        try await git(["init", "-q", "-b", "main"])
        try await git(["config", "user.name", "T"]); try await git(["config", "user.email", "t@example.invalid"])
        base = try await commit("base")
        await model.connect(connection)
        try await eventually { self.model.agentState(self.connection).limits != nil }
    }
    /// Makes the project the app's own one, with a list of three zones. Its checks pass, and nobody reviews until a test asks for it.
    func useZones() async throws {
        let id = project.id, list = file.deletingLastPathComponent().appendingPathComponent(AutonomyProtectedPaths.repositoryPath)
        try write(AutonomyProtectedPaths.repositoryPath, #"{"schemaVersion": 2, "yellow": ["Yellow*.swift", "Red*.swift"], "red": ["AGENTS.md", "Red.swift"]}"#)
        for name in ["Red.swift", "Yellow.swift"] { try write(name, "let value = 1\n") }
        base = try await commit("zones")
        executor.hostProjectID = { id }; executor.protectedPaths = { try AutonomyProtectedPaths(url: list) }
        executor.reviewers = { _ in .init(connected: [], targets: []) }
        verification.hasTests = true
    }
    /// `useZones` with self-healing, a full cycle and a reviewer; returns the diagnosed incident.
    func useRepairs(_ severity: AutonomySeverity = .p1) async throws -> UUID {
        try await useZones()
        model.autonomyEngine.hostProject = { [weak model] in model?.state.projects.first }
        model.state.autonomySelfHealingMode = .live
        model.state.projects[0].autonomyMode = .fullCycle; model.state.projects[0].accessPresets = ["apple-signing", "github"]
        model.autonomyDeployment.watchdogStatus = { .current }
        executor.reviewers = { _ in .init(connected: [.codex], targets: [.init(connection: .originalCodex, model: "m", route: .direct)]) }
        executor.evaluationOverride = { _ in AgentFixEvaluation(verdict: .approve, fixesRootCause: true, testCoversFix: true, summary: "ok") }
        let project = project.id
        return try #require(await model.autonomyIntake.commit { ledger in
            let id = try await ledger.record(AutonomySignal(kind: .turnFailed, severity: severity, code: "x", projectID: project, detail: "d")).id
            _ = try await ledger.beginTriage(id)
            try await ledger.finishTriage(id, .init(outcome: .init(action: .fix, closeTail: false, rootCause: "wrong value"), agent: "claude", model: "m", date: Date()))
            return id
        })
    }
    /// An edit with the test that the checks of this app want.
    func editTested(_ run: Run, _ paths: String...) throws {
        for path in paths { try edit(run, path) }
        try edit(run, "Tests/AppTests/ValueTests.swift", "import Testing\n\n@Test func valueIsTwo() {\n    #expect(value == 2)\n}\n")
    }
    func finish() async {
        await model.stopCoordinatorAutomation(); model.stopTurnChecks(); model.stopAllTurnStallWatches()
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: Files

    @discardableResult func git(_ arguments: [String], in folder: String? = nil) async throws -> String {
        try await AutonomyGit.text(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"] + arguments, in: folder ?? repository.path)
    }
    @discardableResult func commit(_ message: String, in folder: String? = nil) async throws -> String {
        try await git(["add", "-A"], in: folder); try await git(["commit", "-q", "-m", message], in: folder)
        return try await git(["rev-parse", "HEAD"], in: folder)
    }
    func write(_ path: String, _ text: String, in folder: String? = nil) throws {
        let target = (folder.map { URL(fileURLWithPath: $0) } ?? repository).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: target)
    }
    func text(_ path: String) throws -> String { try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8) }
    func edit(_ run: Run, _ path: String = "A.swift", _ text: String = "let value = 2\n") throws { try write(path, text, in: #require(run.clonePath)) }
    /// Checkouts on the disk.
    func clones() -> [String] {
        let root = model.worktrees.root
        return ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).flatMap { project in
            (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent(project).path)) ?? []
        }
    }

    // MARK: Backlog

    /// The backlog as the real script reads it; the same text is read once.
    func list() async throws -> BacklogHostSnapshot {
        let text = try String(contentsOf: file, encoding: .utf8)
        if let known, known.text == text { return known.snapshot }
        let snapshot = try await BacklogHostReader(script: Self.script).list(project: project, hub: nil)
        known = (text, snapshot)
        return snapshot
    }
    /// What the ledger knows about an item: by default, that the user confirmed its content as `ready`.
    @discardableResult func confirm(_ title: String = "Fix", files: [String] = ["A.swift"], status: AutonomyBacklogStatus = .ready, by provenance: AutonomyBacklogProvenance = .userUI,
                                    hash: String? = nil, effort: String? = nil) async throws -> AutonomyBacklogWorkItem {
        let item = try #require(try await list().items.first { $0.title == title })
        let row = AutonomyBacklogWorkItem(itemKey: item.itemKey, projectID: project.id, source: item.source, section: item.section, title: title, contentHash: hash ?? item.contentHash,
                                          backlogStatus: status, statusProvenance: provenance, spec: .init(summary: "Do it", predictedFiles: files, effort: effort), updatedAt: Date())
        try await ledger.upsertBacklogWorkItem(row)
        return row
    }
    /// A run that an earlier start of the app left behind.
    func store(_ state: State, title: String = "Fix", clone: Bool = false, change: (inout Run) throws -> Void = { _ in }) async throws -> Run {
        let row = try await confirm(title)
        var run = Run(itemKey: row.itemKey, projectID: project.id, contentHash: row.contentHash, state: state, baseBranch: "main", baseSHA: base, createdAt: Date())
        if clone {
            let path = model.worktrees.root.appendingPathComponent("shop/backlog-" + run.runID.uuidString.prefix(8).lowercased()).path
            run.clonePath = path; run.branch = Executor.branch(run.itemKey)
            try await AutonomyBacklogClone.create(at: path, branch: Executor.branch(run.itemKey), repository: repository.path, baseSHA: base)
        }
        try change(&run)
        #expect(try await ledger.claimBacklogRun(run) == .claimed)
        return run
    }

    // MARK: Progress

    func eventually(_ condition: () async throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<3000 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Not reached; runs: \(executor.runs.map { "\($0.state) \($0.quarantineReason?.rawValue ?? "-")" }), blockers: \(executor.blockers.values), waiting: \(executor.waiting.map(\.reason))",
                     sourceLocation: sourceLocation)
        throw CancellationError()
    }
    func start(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        executor.start()
        try await eventually({ self.executor.isReady }, sourceLocation: sourceLocation)
    }
    func settle(sourceLocation: SourceLocation = #_sourceLocation) async throws { try await eventually({ self.executor.isSettled }, sourceLocation: sourceLocation) }
    func look(sourceLocation: SourceLocation = #_sourceLocation) async throws { executor.reconcile(); try await settle(sourceLocation: sourceLocation) }
    /// The only run, once it is in `state`.
    @discardableResult func reach(_ state: State, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Run {
        try await eventually({ self.executor.runs.first?.state == state }, sourceLocation: sourceLocation)
        try await settle(sourceLocation: sourceLocation)
        return try #require(executor.runs.first, sourceLocation: sourceLocation)
    }
    /// What an agent leaves in the ledger when its role refuses it the network.
    func refuseNetwork(_ run: Run) async throws {
        let record = AgentCapabilityRecord(tool: "WebFetch", capability: .network, target: "registry.npmjs.org", decision: .denied, turn: "t", reason: "network")
        await model.capabilityLedger.record(CapabilityDecision(chatID: try #require(run.chatID), runID: nil, projectID: run.projectID, roleID: run.workerRoleID ?? "", agent: "claude", record: record, audit: false))
    }
    func reasons() async throws -> [String] {
        await model.capabilityLedger.flush()
        return try await model.capabilityLedger.recent(days: 1).compactMap(\.reason)
    }
}

@MainActor private func failure(_ body: () async throws -> Void) async -> Failure? {
    do { try await body(); return nil } catch { return error as? Failure }
}

@Suite @MainActor struct AutonomyBacklogExecutorTests {
    // MARK: Which items may start

    enum Unfit: CaseIterable { case groomerReady, fileTagOnly, staleHash, deferredByUser, deferredInFile, duplicate }

    @Test(arguments: Unfit.allCases) func onlyTheUsersOwnReadyStartsWork(_ unfit: Unfit) async throws {
        let fixture = try await Fixture(unfit == .duplicate ? ["Fix", "Fix"] : ["Fix"], tag: unfit == .groomerReady ? "raw" : "ready")
        switch unfit {
        case .groomerReady: try await fixture.confirm(by: .groomerReady)
        case .fileTagOnly: try await fixture.confirm(by: .fileTag)
        case .staleHash: try await fixture.confirm(hash: String(repeating: "0", count: 64))
        case .deferredByUser: try await fixture.confirm(status: .deferred)
        case .deferredInFile: try await fixture.confirm(); try fixture.write("BACKLOG.md", Fixture.backlog(["Fix"], tag: "deferred"))
        case .duplicate: try await fixture.confirm()
        }
        try await fixture.start()
        try await fixture.look()
        #expect(fixture.executor.runs.isEmpty && fixture.worked.isEmpty && fixture.clones().isEmpty && fixture.model.autonomousSlotsInUse() == 0)
        #expect(try await fixture.ledger.activeBacklogRuns().isEmpty)

        // The same item starts once the user confirms this very content.
        if unfit == .fileTagOnly {
            try await fixture.confirm(by: .userCoordinatorTurn)
            fixture.executor.reconcile()
            try await fixture.reach(.branchReadyUnverified)
            #expect(fixture.worked.count == 1)
        }
        await fixture.finish()
    }

    /// The answer goes the way of the Decisions review, for an item of the project's file and of the hub, while the executor looks for work.
    @Test(arguments: ["Do it", "Закрыть как дубликат этих планов", "Defer"], [false, true])
    func onlyAnApprovingDecisionStartsARun(_ option: String, _ isHub: Bool) async throws {
        let fixture = try await Fixture(isHub ? [] : ["Fix"], tag: "needs_decision"), model = fixture.model, options = ["Do it", "Закрыть как дубликат этих планов", "Defer"]
        let hub = fixture.root.appendingPathComponent("hub"), inbox = hub.appendingPathComponent("inbox/hub")
        if isHub {
            for folder in ["wiki", "inbox/hub"] { try FileManager.default.createDirectory(at: hub.appendingPathComponent(folder), withIntermediateDirectories: true) }
            try Data("## Shop\n\n- [ ] **Fix** [needs_decision] — text\n".utf8).write(to: hub.appendingPathComponent("wiki/backlog.md"))
            model.state.backlogHub = BacklogHubConfig(hubPath: hub.path, backlogFile: "wiki/backlog.md", inboxFolder: "inbox")
        }
        func list() async throws -> BacklogHostSnapshot { try await BacklogHostReader(script: Fixture.script).list(project: fixture.project, hub: model.backlogHub) }
        model.autonomyBacklogGrooming.listOverride = { _ in try await list() }
        let item = try #require(try await list().items.first { $0.title == "Fix" })
        #expect(item.source == (isHub ? "hub" : "local"))
        let questions = [AutonomyDecisionQuestion(question: "What now?", options: options, recommendation: "Do it")]
        try await fixture.ledger.upsertBacklogWorkItem(.init(itemKey: item.itemKey, projectID: fixture.project.id, source: item.source, section: item.section, title: item.title, contentHash: item.contentHash,
                                                             backlogStatus: .needsDecision, statusProvenance: .fileTag, spec: .init(summary: "S", predictedFiles: ["A.swift"], decisionQuestions: questions), updatedAt: Date()))
        try await fixture.start()
        await model.refreshBacklog(fixture.project.id, script: Fixture.script)
        let entry = try #require(model.autonomyBacklogGrooming.decisions.first { $0.item.title == "Fix" })

        let answers = [0: try #require(options.firstIndex(of: option))], note = AutonomyDecisionsModalView.decisionNote(questions, answers: answers, language: .english)
        try await model.applyBacklogDecision(entry, .init(questions, answers: answers, note: note), detailsAppend: note)
        try await fixture.look()
        let notes = isHub ? try FileManager.default.contentsOfDirectory(atPath: inbox.path) : []
        if option == "Do it" {
            try await fixture.reach(.branchReadyUnverified)
            #expect(fixture.worked.count == 1)
        } else {
            #expect(fixture.executor.runs.isEmpty && fixture.worked.isEmpty && fixture.clones().isEmpty)
            #expect(try await fixture.ledger.activeBacklogRuns().isEmpty)
            #expect(try await fixture.ledger.backlogWorkItem(key: item.itemKey)?.backlogStatus == (option == "Defer" ? .deferred : .needsDecision))
            if isHub {
                #expect(notes.count == 1 && notes[0].contains(option == "Defer" ? "backlog-update" : "backlog-close"), "\(notes)")
            } else {
                #expect(try String(contentsOf: fixture.file, encoding: .utf8).hasPrefix(option == "Defer" ? "- [ ] **Fix** [deferred]" : "- [x] **Fix**"))
            }
        }
        await fixture.finish()
    }

    @Test(arguments: ["- [ ] **Fix** [deferred] — text\n", "- [x] **Fix** [ready] — text\n"]) func aStaleBacklogStoreStartsNothing(_ backlog: String) async throws {
        let fixture = try await Fixture(), store = fixture.model.backlogStore
        try await fixture.confirm()
        store.listOverride = { [weak fixture] _ in try await #require(fixture).list() }
        await store.refreshAll(model: fixture.model)
        #expect(store.cards.map(\.effectiveStatus) == [.ready])
        // The user stops the item, and the store has not seen it yet.
        try fixture.write("BACKLOG.md", backlog)
        try await fixture.start()
        try await fixture.look()
        #expect(store.cards.map(\.effectiveStatus) == [.ready] && fixture.lists > 0)
        #expect(fixture.executor.runs.isEmpty && fixture.worked.isEmpty)
        await fixture.finish()
    }

    @Test func aRunIsSupersededFromTheFileAndNotFromTheBacklogStore() async throws {
        let fixture = try await Fixture(), store = fixture.model.backlogStore
        try await fixture.confirm()
        store.listOverride = { [weak fixture] _ in try await #require(fixture).list() }
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        await store.refreshAll(model: fixture.model)
        #expect(store.cards.first?.executionPhase == State.branchReadyUnverified.rawValue)
        try fixture.write("BACKLOG.md", Fixture.backlog(["Fix"], details: "something else"))
        try await fixture.look()
        #expect(store.cards.first?.item.contentHash == run.contentHash && fixture.executor.run(run.runID)?.isSupersededContent == true)
        await fixture.finish()
    }

    @Test func anItemThatTheHubUpdatedAsDecidedStarts() async throws {
        let fixture = try await Fixture()
        var row = try await fixture.confirm(hash: String(repeating: "0", count: 64))
        let applied = try #require(try await fixture.list().items.first).contentHash
        row.userDecision = .init(status: .ready, decidedAt: Date(), provenance: .userUI, pendingAppliedContentHash: applied)
        try await fixture.ledger.upsertBacklogWorkItem(row)
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(run.contentHash == applied && fixture.worked.count == 1 && fixture.executor.waiting.isEmpty)
        await fixture.finish()
    }

    enum Edit: CaseIterable { case applied, appliedAndRead, unrelated }

    @Test(arguments: Edit.allCases) func onlyTheUsersOwnDecisionMovesTheContentOfARun(_ edit: Edit) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        var row = try await fixture.confirm()
        let applied = AutonomyBacklogKey.contentHash(title: "Fix", details: "decided")
        row.userDecision = .init(status: .ready, decidedAt: Date(), provenance: .userUI, pendingAppliedContentHash: applied)
        try await fixture.ledger.upsertBacklogWorkItem(row)
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(run.contentHash == row.contentHash && run.contentHash != applied)

        // The hub writes the decision into its file, or somebody edits the text.
        try fixture.write("BACKLOG.md", Fixture.backlog(["Fix"], details: edit == .unrelated ? "something else" : "decided"))
        if edit == .appliedAndRead {
            let snapshot = try await fixture.list()
            let entries = snapshot.items.map { AutonomyBacklogSnapshotEntry(itemKey: $0.itemKey, section: $0.section, title: $0.title, contentHash: $0.contentHash, fileTag: $0.fileTag) }
            try await fixture.ledger.reconcileBacklogSnapshot(projectID: fixture.project.id, source: "local", items: entries, now: Date())
            #expect(try await fixture.ledger.backlogWorkItem(key: row.itemKey)?.userDecision?.pendingAppliedContentHash == nil)
        }
        try await fixture.look()
        let after = try #require(executor.run(run.runID))
        #expect(after.contentHash == (edit == .unrelated ? run.contentHash : applied) && after.isSupersededContent == (edit == .unrelated))
        #expect(try await fixture.ledger.backlogAttemptCount(after) == 1 && fixture.worked.count == 1)
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func anUnconfirmedReadyItemWaitsForOneClick(isStale: Bool) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        if isStale { try await fixture.confirm(hash: String(repeating: "0", count: 64)) } else { try await fixture.confirm(by: .fileTag) }
        try await fixture.start()
        try await fixture.look()
        let waiting = try #require(executor.waiting.first)
        #expect(executor.waiting.count == 1 && waiting.reason == (isStale ? .needsReconfirmation : .needsConfirmation) && fixture.worked.isEmpty)

        // The click counts only for the content that was listed.
        try fixture.write("BACKLOG.md", Fixture.backlog(["Fix"], details: "other text"))
        await #expect(throws: ClientFailure.self) { try await executor.confirmWaitingItem(waiting.itemKey) }
        try await fixture.settle()
        try await fixture.look()
        #expect(fixture.worked.isEmpty && executor.waiting.first?.contentHash != waiting.contentHash)

        try await executor.confirmWaitingItem(waiting.itemKey)
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(run.contentHash == AutonomyBacklogKey.contentHash(title: "Fix", details: "other text") && fixture.worked.count == 1 && executor.waiting.isEmpty)
        await fixture.finish()
    }

    @Test func aRunStoppedBeforeAnyEditStaysVisibleAndNeverStartsAgainByItself() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, gate = Gate()
        try await fixture.confirm()
        fixture.work = { _ in await gate.pass(); return .finished }
        try await fixture.start()
        try await fixture.eventually { fixture.worked.count == 1 }
        await executor.stopRun(fixture.worked[0].runID)
        gate.isOpen = true
        let run = try await fixture.reach(.cancelled)
        #expect(run.clonePath == nil && fixture.clones().isEmpty && !executor.canLaunchManually(run) && fixture.model.autonomousSlotsInUse() == 0)
        // Without this row the item would be blocked with no button to free it.
        #expect(AutonomyBacklogRunsView.needsAttention(run) && run.state.isRetryable)
        _ = NSApplication.shared
        let items = AutonomyBacklogRunsView.items(model: fixture.model, executor: executor).filter { if case .stopped = $0 { true } else { false } }
        let item = try #require(items.first)
        #expect(items.count == 1 && OverviewCategory(item) == .attention)
        #expect(fixture.model.overviewCategories(projectID: nil).items(.attention).contains { $0.id == item.id })
        let host = NSHostingView(rootView: AutonomyBacklogRunsView(model: fixture.model, executor: executor, item: item).frame(width: 900))
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.height > 40 && host.fittingSize.height <= 320)
        for _ in 0..<2 { try await fixture.look() }
        #expect(fixture.worked.count == 1 && executor.runs.map(\.state) == [.cancelled])

        // Retry is a new epoch with its own attempts and a new checkout.
        fixture.work = { [weak fixture] in try fixture?.edit($0); return .finished }
        try await executor.retryRun(run.runID)
        let second = try await fixture.reach(.branchReadyUnverified)
        #expect(second.runID != run.runID && second.epoch == 1 && fixture.worked.count == 2)
        #expect(try await fixture.ledger.backlogRun(run.runID)?.state == .superseded)
        #expect(try await fixture.ledger.backlogAttemptCount(second) == 1)
        await fixture.finish()
    }

    @Test func aDismissedItemNeverRunsAgainEvenAfterTheSweep() async throws {
        let fixture = try await Fixture(), row = try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        try await fixture.executor.discardRun(run.runID)
        #expect(fixture.executor.runs.isEmpty && fixture.clones().isEmpty)
        try await fixture.ledger.sweep(now: Date().addingTimeInterval(40 * 86_400))
        #expect(try await fixture.ledger.backlogRun(run.runID) == nil)
        #expect(try await fixture.ledger.completedBacklogOutcome(itemKey: row.itemKey, contentHash: row.contentHash) == .dismissed)
        #expect(try await fixture.ledger.backlogWorkItem(key: row.itemKey)?.backlogStatus == .ready)
        try await fixture.settle()
        try await fixture.look()
        #expect(fixture.worked.count == 1 && fixture.executor.runs.isEmpty)
        await fixture.finish()
    }

    @Test func anEditedItemMakesItsFinishedBranchOutdated() async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        try await fixture.confirm()
        try await fixture.start()
        let old = try await fixture.reach(.branchReadyUnverified)
        #expect(executor.readyBranches.map(\.canDeliver) == [true])
        // Nobody checked this branch, so the web only shows it.
        let card = try #require(fixture.model.remoteBacklogCards(projectID: fixture.project.id).first { $0.category == "merge" })
        #expect(card.actions.isEmpty && card.confirmation == nil && card.warns == true)
        await #expect(throws: RemoteFailure.self) {
            try await fixture.model.executeRemote(.backlogAction(owner: "o", device: "d", project: fixture.project.id.uuidString, card: card.id, action: .deliver, digest: card.digest))
        }
        try fixture.write("BACKLOG.md", Fixture.backlog(["Fix"], details: "other text"))
        let edited = try await fixture.confirm()
        #expect(edited.itemKey == old.itemKey && edited.contentHash != old.contentHash)
        try await fixture.look()
        #expect(executor.run(old.runID)?.isSupersededContent == true && executor.readyBranches.map(\.canDeliver) == [false] && fixture.worked.count == 1)
        #expect(await failure { try await executor.mergeAndClose(old.runID, confirmedUnverified: true) } == .itemChanged)
        #expect(try await fixture.git(["rev-parse", "main"]) == fixture.base)

        try await executor.retryRun(old.runID)
        try await fixture.eventually { executor.runs.first?.runID != old.runID && executor.runs.first?.state == .branchReadyUnverified }
        #expect(executor.runs.first?.contentHash == edited.contentHash && executor.runs.first?.isSupersededContent == false && fixture.worked.count == 2)
        await fixture.finish()
    }

    @Test func anItemWithProtectedFilesOrGivenToTheCoordinatorNeverStarts() async throws {
        let fixture = try await Fixture(["Protected", "Routed"]), executor = fixture.executor
        // The spec was judged without this list.
        try await fixture.confirm("Protected", files: ["AGENTS.md"])
        let routed = try await fixture.confirm("Routed", files: ["B.swift"])
        #expect(try await fixture.ledger.routeBacklogItemToCoordinator(itemKey: routed.itemKey, expectedContentHash: routed.contentHash))
        #expect(try await !fixture.ledger.routeBacklogItemToCoordinator(itemKey: routed.itemKey, expectedContentHash: routed.contentHash))
        try await fixture.start()
        let run = try await fixture.reach(.quarantined)
        try await fixture.look()
        #expect(run.quarantineReason == .protectedPathsPredicted && run.clonePath == nil && executor.runs.count == 1 && fixture.worked.isEmpty)
        #expect(run.lastFailureDetail?.contains("AGENTS.md") == true)
        #expect(!executor.waiting.contains { $0.itemKey == routed.itemKey })
        let own = Run(itemKey: routed.itemKey, projectID: fixture.project.id, contentHash: routed.contentHash, baseBranch: "main", baseSHA: fixture.base, createdAt: Date())
        #expect(try await fixture.ledger.claimBacklogRun(own) == .notConfirmed)
        // A run quarantined for predicted protected files can be handed directly to the coordinator without retrying into quarantine again.
        let routedRun = try await executor.routeQuarantinedRunToCoordinator(run.runID)
        #expect(!routedRun && executor.runs.isEmpty)
        #expect(try await fixture.ledger.backlogWorkItem(key: run.itemKey)?.routedToCoordinatorAt != nil)
        await fixture.finish()
    }

    @Test func aRunThatChangesAProtectedFileIsNotQuarantined() async throws {
        let fixture = try await Fixture(["TouchProtected"]), executor = fixture.executor
        fixture.model.state.projects[0].autonomyProtectedPaths = ["Sources/AppCore/Models.swift"]
        try await fixture.confirm("TouchProtected", files: ["Sources/AppCore/Normal.swift"])
        fixture.work = { [weak fixture] in try fixture?.edit($0, "Sources/AppCore/Models.swift"); return .finished }
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(run.quarantineReason == nil && run.actualChangedFiles == ["Sources/AppCore/Models.swift"] && executor.canLaunchManually(run))
        #expect(try await fixture.ledger.recentOverviewEvents().isEmpty)
        #expect(try await !fixture.reasons().contains("autonomyProtectedPathBlocked"))
        await fixture.finish()
    }

    @Test func aLinkAtAProtectedPathIsStillQuarantined() async throws {
        let fixture = try await Fixture()
        try await fixture.confirm()
        fixture.work = { run in
            try FileManager.default.createSymbolicLink(atPath: #require(run.clonePath) + "/AGENTS.md", withDestinationPath: "/etc/hosts")
            return .finished
        }
        try await fixture.start()
        let run = try await fixture.reach(.quarantined)
        #expect(run.quarantineReason == .unsafeFiles)
        #expect(try await fixture.reasons().contains("autonomyProtectedPathBlocked"))
        await fixture.finish()
    }

    /// Runs that an older build stopped for protected files.
    @Test(arguments: [true, false]) func anOldProtectedPathQuarantineCanBeRetriedOrRouted(_ retries: Bool) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        let old = try await fixture.store(.quarantined, clone: true) { $0.quarantineReason = .protectedPathViolation }
        try await fixture.start()
        #expect(executor.canLaunchManually(old))
        if retries {
            try await executor.retryRun(old.runID)
            #expect(try await fixture.reach(.branchReadyUnverified).epoch == 1)
        } else {
            #expect(try await !executor.routeQuarantinedRunToCoordinator(old.runID) && executor.runs.isEmpty)
            #expect(try await fixture.ledger.backlogWorkItem(key: old.itemKey)?.routedToCoordinatorAt != nil)
        }
        await fixture.finish()
    }

    @Test func aStoppedRunFreesTheQueueOnceItsWorkerHasEnded() async throws {
        let fixture = try await Fixture(["One", "Two"]), executor = fixture.executor, model = fixture.model
        let stopped = try await fixture.store(.quarantined, title: "One") { $0.clonePath = fixture.root.path; $0.quarantineReason = .uncertainOutcome; $0.chatID = "w"; $0.updatedAt = Date().addingTimeInterval(-61) }
        try await fixture.confirm("Two", files: ["B.swift"])
        model.runs["w"] = ChatRunState(running: true, turnID: "t", queuePaused: false)
        try await fixture.start()
        try await fixture.look()
        #expect(fixture.worked.isEmpty && executor.waiting.map(\.reason) == [.conflict(title: "One")])
        model.runs["w"] = nil
        executor.workerStopGrace = 3600
        try await fixture.look()
        #expect(fixture.worked.isEmpty)
        executor.workerStopGrace = 60
        executor.reconcile()
        try await fixture.eventually { executor.runs.contains { $0.runID != stopped.runID && $0.state == .branchReadyUnverified } }
        await fixture.finish()
    }

    @Test func theUsersOwnChatInTheProjectHoldsNoItem() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try await fixture.confirm()
        var chat = Chat(session: .init(connection: fixture.connection, nativeID: "own"), projectID: fixture.project.id, title: "Mine", model: "m")
        chat.id = "own"; chat.updated = Date()
        model.state.chats.append(chat)
        model.runs["own"] = ChatRunState(running: true, turnID: "t", queuePaused: false)
        try await fixture.start()
        try await fixture.reach(.branchReadyUnverified)
        #expect(fixture.worked.count == 1)
        await fixture.finish()
    }

    @Test(arguments: [(Provider.claude, "light", "low"), (.claude, "medium", "medium"), (.claude, "heavy", "high"), (.acp, "light", "low"), (.acp, "heavy", "medium")])
    func theSizeOfTheTaskReachesTheAgentAsAnEffort(_ provider: Provider, _ size: String, _ effort: String) async throws {
        let fixture = try await Fixture(profile: provider.profile), model = fixture.model
        // An effort that the model does not list gives way to the default.
        model.state.projects[0].setChatModel(ModelChoice(effort: "medium"), agent: fixture.connection.agent.rawValue)
        try await fixture.confirm(effort: size)
        var sent: [String] = []
        fixture.work = { [weak fixture] run in
            guard let fixture, let id = run.chatID, let index = model.chatIndex(id) else { return .uncertain }
            sent.append(model.dispatchEffort(model.state.chats[index]))
            // The first turn changes nothing, so a second one follows in the same chat, as an older build stored it.
            guard sent.count > 1 else { model.state.chats[index].effort = size; return .finished }
            try fixture.edit(run)
            return .finished
        }
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(sent.first == effort && sent.count == 2 && fixture.worked.map(\.chatID) == [run.chatID, run.chatID])
        // What the model does not list is never sent.
        #expect(sent.last == (provider == .acp && size == "heavy" ? "" : effort))

        // After a restart the stored chat gives the same.
        try await model.store.save(model.state)
        let restored = try #require(try await model.store.load().chats.first { $0.id == run.chatID })
        #expect(restored.effort == size && model.dispatchEffort(restored) == sent.last)
        await fixture.finish()
    }

    @Test func theEffortOfAnOrdinaryChatIsSentAsPicked() async throws {
        let fixture = try await Fixture(), model = fixture.model
        var chat = Chat(session: .init(connection: fixture.connection, nativeID: "own"), projectID: fixture.project.id, title: "Mine", model: "")
        chat.id = "own"
        model.state.chats = [chat]
        for effort in ["low", "medium", "high", "max"] {
            model.setEffort(effort, chatAt: 0)
            #expect(model.state.chats[0].effort == effort && model.dispatchEffort(model.state.chats[0]) == effort, "\(effort)")
        }
        await fixture.finish()
    }

    // MARK: Separate checkouts

    @Test func threeWorkersAndTheUsersOwnGitDoNotDisturbEachOther() async throws {
        let titles = ["One", "Two", "Three"], files = ["A.swift", "B.swift", "C.swift"], fixture = try await Fixture(titles), executor = fixture.executor, gate = Gate()
        fixture.model.state.maxConcurrentAutonomousWorkers = 3
        var fileOfItem: [String: String] = [:]
        for (title, file) in zip(titles, files) { fileOfItem[try await fixture.confirm(title, files: [file]).itemKey] = file }
        let remote = fixture.root.appendingPathComponent("remote.git").path
        try FileManager.default.createDirectory(atPath: remote, withIntermediateDirectories: true)
        try await fixture.git(["init", "-q", "--bare", "-b", "main"], in: remote)
        try await fixture.git(["remote", "add", "origin", remote]); try await fixture.git(["push", "-q", "origin", "main"])
        fixture.work = { [weak fixture] run in
            await gate.pass()
            try fixture?.edit(run, try #require(fileOfItem[run.itemKey]), "let value = 3\n")
            return .finished
        }
        try await fixture.start()
        try await fixture.eventually { fixture.worked.count == 3 }
        #expect(fixture.model.autonomousSlotsInUse() == 3 && Set(fixture.worked.compactMap(\.clonePath)).count == 3)
        for run in fixture.worked {
            let clone = try #require(run.clonePath)
            #expect(try await fixture.git(["remote"], in: clone).isEmpty && FileManager.default.fileExists(atPath: clone + "/.git/config"))
        }

        // The user goes on in the main repository while all three work.
        try fixture.write("user.txt", "mine\n")
        let user = try await fixture.commit("user")
        try await fixture.git(["push", "-q", "origin", "main"]); try await fixture.git(["fetch", "-q", "origin"]); try await fixture.git(["tag", "mine"])
        gate.isOpen = true
        try await fixture.eventually { executor.runs.count == 3 && executor.runs.allSatisfy { $0.state == .branchReadyUnverified } }
        for run in executor.runs {
            let file = try #require(fileOfItem[run.itemKey])
            #expect(run.quarantineReason == nil && run.actualChangedFiles == [file] && run.workerBaseSHA == fixture.base && run.baseSHA == user)
            #expect(try await fixture.git(["show", #require(run.candidateTree) + ":user.txt"]) == "mine")
        }
        #expect(fixture.worked.count == 3 && fixture.model.autonomousSlotsInUse() == 0)
        #expect(try await fixture.git(["for-each-ref", "--format=%(refname)", "refs/heads"]) == "refs/heads/main")
        #expect(try await fixture.git(["rev-parse", "main"]) == user)
        #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
        await fixture.finish()
    }

    enum Attack: String, CaseIterable { case fsmonitor, hooksPath, sshCommand, credential, hook, linkedHook, replaceRef, alternates }

    @Test(arguments: Attack.allCases) func aCheckoutWithChangedGitFilesIsNeverUsed(_ attack: Attack) async throws {
        let fixture = try await Fixture(), executor = fixture.executor, marker = fixture.root.appendingPathComponent("marker").path
        try await fixture.confirm()
        fixture.work = { [weak fixture] run in
            try fixture?.edit(run)
            let git = URL(fileURLWithPath: try #require(run.clonePath) + "/.git"), manager = FileManager.default
            func configure(_ text: String) throws {
                let config = git.appendingPathComponent("config")
                try Data((String(contentsOf: config, encoding: .utf8) + text).utf8).write(to: config)
            }
            switch attack {
            case .fsmonitor: try configure("[core]\n\tfsmonitor = touch \(marker)\n")
            case .hooksPath: try configure("[core]\n\thooksPath = /tmp/hooks\n")
            case .sshCommand: try configure("[core]\n\tsshCommand = touch \(marker)\n")
            case .credential: try configure("[credential]\n\thelper = !touch \(marker)\n")
            case .hook:
                try manager.createDirectory(at: git.appendingPathComponent("hooks"), withIntermediateDirectories: true)
                try manager.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: git.appendingPathComponent("hooks/pre-commit"))
            case .linkedHook:
                let hook = git.appendingPathComponent("hooks/post-checkout")
                try manager.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("#!\(fixturePython)\nopen('\(marker)', 'w')\n".utf8).write(to: hook)
                try installFixtureExecutable(at: hook)
            case .replaceRef: try manager.createDirectory(at: git.appendingPathComponent("refs/replace"), withIntermediateDirectories: true)
            case .alternates:
                try manager.createDirectory(at: git.appendingPathComponent("objects/info"), withIntermediateDirectories: true)
                try Data("/tmp/objects\n".utf8).write(to: git.appendingPathComponent("objects/info/alternates"))
            }
            return .finished
        }
        try await fixture.start()
        let run = try await fixture.reach(.quarantined)
        #expect(run.quarantineReason == .cloneTampered && run.candidateTree == nil && fixture.worked.count == 1 && fixture.clones().count == 1)
        #expect(!executor.canLaunchManually(run) && fixture.model.autonomousSlotsInUse() == 0)
        #expect(await failure { try await executor.launchManuallyFullAccess(run.runID) } == .unavailable)
        #expect(!FileManager.default.fileExists(atPath: marker))
        #expect(try await fixture.reasons().contains(AgentCapabilityRecord.Reason.autonomyBacklogExecQuarantined))
        await fixture.finish()
    }

    @Test(arguments: [(".env.example", true), (".env.sample", true), ("web/.env.template", true), (".env", false), (".env.local", false), ("web/.env.local", false)])
    func onlyTemplatesOfSecretFilesMayBeChanged(_ path: String, isAllowed: Bool) async throws {
        let fixture = try await Fixture()
        try await fixture.confirm()
        fixture.work = { [weak fixture] in try fixture?.edit($0, path, "PORT=1\n"); return .finished }
        try await fixture.start()
        let run = try await fixture.reach(isAllowed ? .branchReadyUnverified : .quarantined)
        #expect(run.quarantineReason == (isAllowed ? nil : .unsafeFiles) && run.actualChangedFiles == (isAllowed ? [path] : nil) && fixture.worked.count == 1)
        await fixture.finish()
    }

    @Test(arguments: ["AGENTS.md", ".github/workflows/ci.yml", "BACKLOG.md", "infra/main.tf", "docs/guide.md"])
    func protectedFilesOfAForeignProjectDoNotStopTheRun(_ path: String) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        fixture.model.state.projects[0].autonomyProtectedPaths = ["infra/**"]
        try await fixture.confirm()
        fixture.work = { [weak fixture] in try fixture?.edit($0, path, "text\n"); return .finished }
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(run.quarantineReason == nil && run.actualChangedFiles == [path] && fixture.worked.count == 1 && executor.canLaunchManually(run))
        #expect(try await !fixture.reasons().contains("autonomyProtectedPathBlocked"))
        await fixture.finish()
    }

    // MARK: Changes while a run is prepared

    enum Moment: CaseIterable { case eligibility, session, lastLook }
    enum Drift: CaseIterable { case itemEdited, autonomyOff, projectOff, mandateOff }

    @Test(arguments: Moment.allCases, Drift.allCases) func aChangeDuringThePreparationTakesTheClaimBack(_ moment: Moment, _ drift: Drift) async throws {
        let fixture = try await Fixture(), model = fixture.model, executor = fixture.executor
        try await fixture.confirm()
        var drifted = false, slots = 0
        func change() {
            guard !drifted else { return }
            drifted = true; slots = model.autonomousSlotsInUse()
            switch drift {
            case .itemEdited: do { try fixture.write("BACKLOG.md", Fixture.backlog(["Fix"], details: "other text")) } catch { Issue.record(error) }
            case .autonomyOff: model.setCoordinatorAutonomyEnabled(false)
            case .projectOff: model.updateProjectAutonomyMode(model.state.projects[0].id, .off)
            case .mandateOff: model.setCoordinatorLaunchMandateEnabled(false)
            }
        }
        // A run reads the backlog before its claim, and again right before the prompt, when it already has its chat.
        fixture.onList = { _ in
            guard executor.slotRuns.contains(where: { $0.state == .preparing }) else { return }
            let hasChat = model.state.chats.contains { $0.autonomyBacklogItemKey != nil }
            if moment == (hasChat ? .lastLook : .eligibility) { change() }
        }
        model.coordinatorAutomation.boundaryOverride = { _ in if moment == .session { change() }; return true }
        try await fixture.start()
        try await fixture.eventually { drifted }
        try await fixture.settle()
        try await fixture.look()

        // The run held its slot at that moment, and nothing holds one now.
        #expect(slots == 1 && model.autonomousSlotsInUse() == 0)
        #expect(!executor.runs.contains { $0.state.holdsLiveSlot } && !executor.slotRuns.contains { $0.state.holdsLiveSlot })
        #expect(fixture.worked.isEmpty && fixture.clones().isEmpty)
        #expect(await fixture.agent.submitted.isEmpty)
        let stored = try await fixture.ledger.activeBacklogRuns()
        #expect(stored.map(\.runID) == executor.runs.map(\.runID) && stored.map(\.state) == executor.runs.map(\.state))
        for run in stored {
            #expect(run.clonePath == nil && run.state == (drift == .itemEdited ? .cancelled : run.state))
            #expect(try await fixture.ledger.backlogAttemptCount(run) == 0)
        }
        if moment == .eligibility, drift != .mandateOff { #expect(stored.isEmpty) }
        await fixture.finish()
    }

    // MARK: After a restart

    @Test func preparationsCutOffByRestartsCostNothingButEnd() async throws {
        let fixture = try await Fixture(), run = try await fixture.store(.preparing, clone: true)
        for round in 1...Executor.maximumPreparations {
            await fixture.executor.recover()
            let current = try #require(fixture.executor.run(run.runID))
            #expect(current.state == .queued && current.clonePath == nil && fixture.clones().isEmpty, "\(round)")
            #expect(try await fixture.ledger.backlogAttemptCount(run) == 0)
            var again = current
            again.state = .preparing
            #expect(try await fixture.ledger.updateBacklogRun(again, from: .queued))
        }
        await fixture.executor.recover()
        #expect(fixture.executor.run(run.runID)?.state == .quarantined && fixture.executor.run(run.runID)?.quarantineReason == .preparingFailed)
        await fixture.finish()
    }

    enum CutTurn: CaseIterable {
        case completed, completedWithoutChange, failed, neverStarted, uncertain, stillInFlight, userJoined, tampered, checkoutGone
        fileprivate var end: (state: State, reason: Reason?) {
            switch self {
            case .completed: (.queuedForVerify, nil)
            case .completedWithoutChange, .failed, .neverStarted: (.quarantined, .interruptedByRestart)
            case .uncertain, .stillInFlight, .checkoutGone: (.quarantined, .uncertainOutcome)
            case .userJoined: (.quarantined, .userTookOver)
            case .tampered: (.quarantined, .cloneTampered)
            }
        }
    }

    @Test(arguments: CutTurn.allCases) func aTurnCutOffByARestartIsNeverRepeated(_ turn: CutTurn) async throws {
        let fixture = try await Fixture(), model = fixture.model
        let run = try await fixture.store(.running, clone: true) { run in
            if turn != .completedWithoutChange { try fixture.edit(run) }
            if turn == .tampered { try fixture.write(".git/objects/info/alternates", "/tmp\n", in: run.clonePath) }
            if turn == .checkoutGone { run.clonePath = nil }
            guard turn != .neverStarted else { return }
            run.chatID = "worker"
            var chat = Chat(session: .init(connection: fixture.connection, nativeID: "native"), projectID: run.projectID, title: "Fix", model: "m")
            chat.id = "worker"; chat.autonomyBacklogItemKey = run.itemKey
            chat.lastTurnOutcome = turn == .failed ? .failed : turn == .uncertain ? .uncertain : .completed
            if turn == .stillInFlight { chat.turnInFlightID = "turn" }
            if turn == .userJoined { chat.userJoined = true }
            model.state.chats.append(chat)
        }
        await fixture.executor.recover()
        let after = try #require(fixture.executor.run(run.runID))
        #expect(after.state == turn.end.state && after.quarantineReason == turn.end.reason && after.clonePath == run.clonePath)
        #expect(try await fixture.ledger.backlogRun(run.runID)?.state == turn.end.state)
        if turn == .completed { #expect(after.actualChangedFiles == ["A.swift"] && after.candidateTree != nil) }
        #expect(fixture.worked.isEmpty)
        #expect(await fixture.agent.submitted.isEmpty)
        await fixture.finish()
    }

    @Test func checksCutOffByARestartWaitForTheirTurnAgainAndTheRestStays() async throws {
        for state in State.allCases where !state.releasesItem && ![.preparing, .running, .awaitingWindow, .installing, .restartIssued, .postRestartSoak, .publishing].contains(state) {
            let fixture = try await Fixture(), run = try await fixture.store(state)
            await fixture.executor.recover()
            let expected: State = switch state { case .verifying: .queuedForVerify; case .evaluating: .queuedForEvaluation; default: state }
            #expect(fixture.executor.run(run.runID)?.state == expected && fixture.model.autonomousSlotsInUse() == 0, "\(state)")
            #expect(try await fixture.ledger.backlogAttemptCount(run) == 0)
            await fixture.finish()
        }
    }

    @Test func aStagedBuildCountsOnlyForItsOwnBase() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, watchdog = fixture.model.autonomyWatchdog.watchdog
        try FileManager.default.createDirectory(at: watchdog.pendingBundle("nonce"), withIntermediateDirectories: true)
        let run = try await fixture.store(.awaitingWindow) { $0.bootNonce = "nonce"; $0.batchID = "batch-1"; $0.bundleSHA256 = "hash" }
        await executor.recover()
        #expect(executor.run(run.runID)?.state == .awaitingWindow && executor.run(run.runID)?.bootNonce == "nonce")

        try fixture.write("user.txt", "mine\n")
        try await fixture.commit("user")
        for round in 1...3 {
            await executor.recover()
            let current = try #require(executor.run(run.runID))
            #expect(current.state == .queuedForVerify && current.bootNonce == nil && current.batchID == nil && current.bundleSHA256 == nil, "\(round)")
            var again = current
            again.state = .awaitingWindow
            #expect(try await fixture.ledger.updateBacklogRun(again, from: .queuedForVerify))
        }
        #expect(!FileManager.default.fileExists(atPath: watchdog.pendingBundle("nonce").path))
        await executor.recover()
        #expect(executor.run(run.runID)?.state == .quarantined && executor.run(run.runID)?.quarantineReason == .mainKeepsMoving)
        await fixture.finish()
    }

    enum Installation: CaseIterable { case healthy, otherBuild, rolledBack, neverIssued, unknown }

    @Test(arguments: Installation.allCases, [State.installing, .restartIssued]) private func anInstallationIsSettledByTheDeploymentAndTheRunningBuild(_ installation: Installation, _ state: State) async throws {
        let fixture = try await Fixture(), bundle = fixture.model.hostBundle.bundle
        try fixture.write("app", "new", in: bundle.path)
        let hash = try AutonomyWatchdog.bundleSHA256(at: bundle)
        let run = try await fixture.store(state) { run in
            run.batchID = "batch-1"; run.bundleSHA256 = installation == .otherBuild ? "other" : hash
            if installation != .unknown { run.bootNonce = "nonce" }
        }
        if [.healthy, .otherBuild, .rolledBack].contains(installation) {
            try await fixture.ledger.recordDeployment(.init(bootNonce: "nonce", incidentID: nil, batchID: "batch-1", treeSHA: "t", bundleSHA256: hash,
                                                            state: installation == .rolledBack ? .rolledBack : .healthy, issued: Date(), backlogItemKey: run.itemKey))
        }
        await fixture.executor.recover()
        let after = try #require(fixture.executor.run(run.runID))
        switch installation {
        case .healthy: #expect(after.state == .installedUnpublished && after.healthyAt != nil)
        case .otherBuild, .rolledBack: #expect(after.state == .quarantined && after.quarantineReason == .watchdogRolledBack)
        case .neverIssued: #expect(after.state == .queuedForVerify && after.bootNonce == nil)
        case .unknown: #expect(after.state == .quarantined && after.quarantineReason == .uncertainOutcome)
        }
        await fixture.finish()
    }

    @Test(arguments: [false, true]) func onlyACrashDuringTheSoakOpensTheBreaker(cleanQuit: Bool) async throws {
        let fixture = try await Fixture(), run = try await fixture.store(.postRestartSoak) { $0.cleanQuitRequested = cleanQuit }
        await fixture.executor.recover()
        #expect(fixture.executor.run(run.runID)?.state == .installedUnpublished)
        #expect((fixture.model.state.autonomyCircuitBreaker?.isOpen == true) == !cleanQuit)
        #expect(try await fixture.reasons().contains("autonomyCircuitBreakerTripped") == !cleanQuit)
        await fixture.finish()
    }

    enum Publication: CaseIterable { case noBatch, neverBegan, confirmed, arrived, refused, remoteUnknown }

    @Test(arguments: Publication.allCases) func aPublicationIsComparedWithTheRemoteAndNeverRepeated(_ publication: Publication) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        let run = try await fixture.store(.publishing) { if publication != .noBatch { $0.batchID = "batch-1" } }
        let commit = try await fixture.git(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "candidate"]), base = fixture.base
        if ![.noBatch, .neverBegan].contains(publication) {
            try fixture.write(".build/verification/batches/batch-1/publication-attempt.json", #"{"state":"\#(publication == .confirmed ? "published" : "pushing")","plan":{"head":"\#(commit)"}}"#)
        }
        executor.remoteMain = { _ in switch publication { case .arrived: .commit(commit); case .refused: .commit(base); default: .unreachable("test") } }
        await executor.recover()
        let after = try #require(try await fixture.ledger.backlogRun(run.runID))
        switch publication {
        case .noBatch, .remoteUnknown: #expect(after.state == .quarantined && after.quarantineReason == .uncertainOutcome)
        case .neverBegan, .refused: #expect(after.state == .branchReady && after.publishedCommit == nil)
        case .confirmed, .arrived:
            #expect(after.state == .published && after.publishedCommit == commit && executor.runs.isEmpty)
            #expect(try await fixture.ledger.completedBacklogOutcome(itemKey: run.itemKey, contentHash: run.contentHash) == .published)
            #expect(try await fixture.list().items.isEmpty)
        }
        #expect(fixture.verification.pushed.isEmpty)
        await fixture.finish()
    }

    @Test func aMergeThatTheAppCouldNotRecordIsFound() async throws {
        let fixture = try await Fixture()
        try fixture.write("A.swift", "let value = 2\n")
        let commit = try await fixture.commit("merged"), run = try await fixture.store(.branchReady) { $0.expectedPublishedCommit = commit }
        await fixture.executor.recover()
        #expect(fixture.executor.run(run.runID)?.state == .publishedClosePending && fixture.executor.run(run.runID)?.publishedCommit == commit)
        await fixture.finish()
    }

    // MARK: Approval requests

    enum Provider: CaseIterable {
        case claude, codex, acp
        @MainActor var profile: AgentProfile {
            switch self {
            case .claude: AgentIntegrationFactory.claudeProfile
            case .codex: AgentIntegrationFactory.codexProfile
            case .acp: AgentIntegrationFactory.antigravityProfile
            }
        }
    }

    @Test(arguments: Provider.allCases) func anApprovalRequestIsDeniedAndEndsTheRun(_ provider: Provider) async throws {
        let fixture = try await Fixture(profile: provider.profile), model = fixture.model, executor = fixture.executor
        // The real way of the prompt to the agent, with the coordinator ready to answer requests.
        executor.workerOverride = nil
        model.state.coordinatorAccessMode = .live
        model.coordinatorAccess.triageOverride = { _, _ in Issue.record("The coordinator judged a worker's request"); return .init(decision: .allowOnce, reason: "r") }
        try await fixture.confirm()
        try await fixture.start()
        try await fixture.eventually { let submitted = await fixture.agent.submitted.count; return submitted == 1 && executor.runs.first.flatMap { run in run.chatID.map { model.runs[$0]?.turnID != nil } } == true }
        let run = try #require(executor.runs.first), chatID = try #require(run.chatID), chat = try #require(model.chat(chatID)), session = try #require(chat.nativeSession)
        #expect(run.state == .running && session.connection == fixture.connection && chat.autonomyBacklogItemKey == run.itemKey && chat.roleID == AgentRoleID.autonomyBacklogWorker)
        try fixture.edit(run)

        let request = AgentInteraction(id: UUID(), session: session, turn: "turn-1", kind: .approval(canAllow: true), reason: nil, details: "details",
            approvalMetadata: .init(toolName: "Bash", capability: .shell, askReason: "roleAsk", executionMode: .externalBoundary, sandboxBypassRequested: false, rawCommand: "rm -rf /tmp/x",
                                    authoritativeWorkingDirectory: try #require(run.clonePath), sessionTemporaryRoot: fixture.root.path, mcpServer: nil))
        await model.receive(AgentEvent(session: session, payload: .interaction(request)), from: fixture.connection)
        try await fixture.eventually { await !fixture.agent.cancelled.isEmpty && model.pending.isEmpty }
        let answers = await fixture.agent.answers
        #expect(answers.map(\.id) == [request.id] && answers.map { "\($0.response)" } == ["deny"])
        #expect(model.coordinatorAccess.banners.isEmpty && model.coordinatorAccess.activeLiveTriage.isEmpty)

        let completion = AgentTurnCompletion(id: "turn-1", status: .cancelled, hasError: false, error: nil, history: .init(id: "turn-1", items: [], startedAt: nil, completedAt: Date(), duration: nil, isComplete: true))
        await model.receive(AgentEvent(session: session, payload: .completed(completion)), from: fixture.connection)
        let after = try await fixture.reach(.quarantined)
        #expect(after.quarantineReason == .pendingAction && after.clonePath == run.clonePath && fixture.clones().count == 1 && after.actualChangedFiles == ["A.swift"])
        #expect(model.autonomousSlotsInUse() == 0)
        #expect(await fixture.agent.submitted.count == 1)
        await fixture.finish()
    }

    // MARK: The user steps in

    @Test func theUsersOwnMessageFreesTheSlotAtOnce() async throws {
        let fixture = try await Fixture(), model = fixture.model, gate = Gate()
        try await fixture.confirm()
        fixture.work = { [weak fixture] run in try fixture?.edit(run); await gate.pass(); return .finished }
        try await fixture.start()
        try await fixture.eventually { fixture.worked.count == 1 }
        #expect(model.autonomousSlotsInUse() == 1)
        let chatID = try #require(fixture.executor.runs.first?.chatID)
        model.noteUserJoined(chatID)
        #expect(model.autonomousSlotsInUse() == 0 && model.chat(chatID)?.userJoined == true)
        gate.isOpen = true
        let run = try await fixture.reach(.quarantined)
        #expect(run.quarantineReason == .userTookOver && fixture.clones().count == 1 && fixture.executor.canLaunchManually(run) && fixture.worked.count == 1)
        #expect(model.chat(chatID)?.isArchived == false)
        await fixture.finish()
    }

    @Test func aBranchChangedAfterItsCheckIsCheckedAgainByItself() async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        fixture.model.state.projects[0].autonomyVerifyCommand = "make test"
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReady)
        #expect(executor.readyBranches.map(\.isVerified) == [true])
        try fixture.edit(run, "A.swift", "let value = 9\n")
        // No question to the user: the new files go through the checks again and come back ready.
        #expect(await failure { try await executor.mergeAndClose(run.runID) } == .recheckStarted)
        #expect(try await fixture.git(["rev-parse", "main"]) == fixture.base)
        let checked = try await fixture.reach(.branchReady)
        #expect(checked.candidateTree != run.candidateTree)
        try await executor.mergeAndClose(run.runID)
        #expect(try fixture.text("A.swift") == "let value = 9\n")
        await fixture.finish()
    }

    @Test func aBacklogFileReplacedAsAWholeIsStillWatched() async throws {
        let fixture = try await Fixture()
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        try await Task.sleep(for: .milliseconds(100))
        try await fixture.settle()
        /// As `os.replace` does it: another file takes the name.
        func replace(_ text: String) throws {
            let new = fixture.root.appendingPathComponent("new.md")
            try Data(text.utf8).write(to: new)
            func inode() throws -> Int? { try FileManager.default.attributesOfItem(atPath: fixture.file.path)[.systemFileNumber] as? Int }
            let before = try inode()
            #expect(rename(new.path, fixture.file.path) == 0)
            #expect(try inode() != before)
        }
        let lists = fixture.lists
        try replace(Fixture.backlog(["Fix", "Other"]))
        try await fixture.eventually { fixture.lists > lists }
        try await fixture.settle()
        #expect(fixture.executor.run(run.runID)?.isSupersededContent == false)
        // The first replacement did not take the watcher with it.
        try replace(Fixture.backlog(["Fix"], details: "other text"))
        try await fixture.eventually { fixture.executor.run(run.runID)?.isSupersededContent == true }
        await fixture.finish()
    }

    // MARK: Checks of a foreign project

    @Test func aRedBaseCostsTheItemNothingAndIsCheckedOnce() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, verification = fixture.verification
        fixture.model.state.projects[0].autonomyVerifyCommand = "make test"
        verification.onCheck = { _ throws(AutonomyVerificationFailure) in throw .testsFailed(log: "red") }
        try await fixture.confirm()
        try await fixture.start()
        try await fixture.eventually { executor.blockers[fixture.project.id] == [.baseTestsFailing] }
        try await fixture.settle()
        let run = try #require(executor.runs.first)
        #expect(run.state == .queuedForVerify && verification.checks.map { $0.tree == nil } == [false, true] && fixture.worked.count == 1)
        for _ in 0..<2 { try await fixture.look() }
        #expect(verification.checks.count == 2 && fixture.worked.count == 1)
        #expect(try await fixture.ledger.backlogAttemptCount(run) == 1)

        // A new base commit is checked anew.
        verification.onCheck = { _ in }
        try fixture.write("user.txt", "mine\n")
        let user = try await fixture.commit("repair")
        executor.reconcile()
        #expect(try await fixture.reach(.branchReady).baseSHA == user)
        try await fixture.look()
        #expect(executor.blockers.isEmpty && fixture.worked.count == 1)
        await fixture.finish()
    }

    @Test func unreviewedCapBlocksAtFifteenAndAllowsFourteen() async throws {
        #expect(Executor.maximumUnreviewed == 15)
        func check(total: Int, expectBlocked: Bool) async throws {
            let titles = (0..<total).map { "Item \($0)" }
            let fixture = try await Fixture(titles), executor = fixture.executor, projectID = fixture.project.id
            for (index, title) in titles.enumerated() {
                if index < 5 {
                    let clone = fixture.root.appendingPathComponent("retained-\(index)").path
                    try FileManager.default.createDirectory(atPath: clone, withIntermediateDirectories: true)
                    _ = try await fixture.store(.quarantined, title: title) {
                        $0.clonePath = clone
                        $0.quarantineReason = .testsFailed
                    }
                } else {
                    _ = try await fixture.store(.branchReady, title: title)
                }
            }
            try await fixture.start()
            try await fixture.look()
            #expect((executor.blockers[projectID]?.contains(.tooManyUnreviewed) ?? false) == expectBlocked)
            await fixture.finish()
        }
        try await check(total: 14, expectBlocked: false)
        try await check(total: 15, expectBlocked: true)
    }

    @Test func aFailureOverAGreenBaseGetsOneMoreAttempt() async throws {
        let fixture = try await Fixture(), verification = fixture.verification
        fixture.model.state.projects[0].autonomyVerifyCommand = "make test"
        verification.onCheck = { check throws(AutonomyVerificationFailure) in if check.tree != nil { throw .testsFailed(log: "expected 3") } }
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.quarantined)
        #expect(run.quarantineReason == .testsFailed && fixture.worked.count == 2 && fixture.worked[0].clonePath == fixture.worked[1].clonePath)
        #expect(fixture.prompts[1].contains("tests_failed") && fixture.prompts[1].contains("expected 3") && !fixture.prompts[0].contains("check-output"))
        // The green base is known, so it is not checked again.
        #expect(verification.checks.map { $0.tree == nil } == [false, true, false])
        #expect(try await fixture.ledger.backlogAttemptCount(run) == 2)
        await fixture.finish()
    }

    @Test func withoutACommandTheBranchIsUnverified() async throws {
        let fixture = try await Fixture()
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(fixture.verification.checks.isEmpty && fixture.executor.readyBranches.map(\.isVerified) == [false])
        #expect(await failure { try await fixture.executor.mergeAndClose(run.runID) } == .confirmationNeeded)
        await fixture.finish()
    }

    @Test func dependenciesArePreparedOncePerBase() async throws {
        let fixture = try await Fixture(["One", "Two"]), model = fixture.model
        let cache = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("autonomy-cache-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cache) }
        // The plan of the sandbox is real; no process starts.
        try fixture.write("SandboxRuntime/mcp_relay.py", "", in: fixture.root.appendingPathComponent("resources").path)
        try fixture.write("nono", "#!\(fixturePython)\n", in: fixture.root.path)
        let helper = fixture.root.appendingPathComponent("nono")
        try installFixtureExecutable(at: helper)
        model.proposalBoundaryHelper = { .success(ExternalSandboxHelper(executable: helper, version: "fixture")) }
        model.proposalBoundaryResources = fixture.root.appendingPathComponent("resources")
        model.state.projects[0].autonomyVerifyPrepareCommand = "npm ci"; model.state.projects[0].autonomyVerifyCommand = "npm test"
        let runner = AutonomyVerificationRunner(model: model) { [weak model] in model?.state.projects.first }
        runner.checkCache = cache
        var prepared = 0, checked: [String] = []
        runner.execute = { command throws(AutonomyVerificationFailure) in
            let folder = URL(fileURLWithPath: command.directory)
            func text(_ name: String) -> String? { try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) }
            if command.sandbox.blocksNetwork {
                #expect(command.arguments.last == "npm test" && text("deps") == "installed")
                checked.append(["A.swift", "B.swift"].compactMap { text($0)?.contains("2") == true ? $0 : nil }.joined())
            } else {
                // Only the unchanged base is prepared with network.
                #expect(command.arguments.last == "npm ci" && text("A.swift") == "let value = 1\n" && text("B.swift") == "let value = 1\n")
                prepared += 1
                do { try Data("installed".utf8).write(to: folder.appendingPathComponent("deps")) } catch { throw .files("deps") }
            }
            return .init(status: 0, log: "ok")
        }
        fixture.executor.verification = runner
        let one = try await fixture.confirm("One", files: ["A.swift"])
        try await fixture.confirm("Two", files: ["B.swift"])
        fixture.work = { [weak fixture] run in try fixture?.edit(run, run.itemKey == one.itemKey ? "A.swift" : "B.swift"); return .finished }
        try await fixture.start()
        try await fixture.eventually { fixture.executor.runs.count == 2 && fixture.executor.runs.allSatisfy { $0.state == .branchReady } }
        #expect(prepared == 1 && checked.sorted() == ["A.swift", "B.swift"])

        // Any sandbox may write to the cache, so a changed copy is made anew.
        let run = try #require(fixture.executor.runs.first)
        let check = AutonomyProjectCheck(projectID: run.projectID, repository: fixture.repository.path, subfolder: nil, baseSHA: run.baseSHA, tree: run.candidateTree, command: "npm test", prepareCommand: "npm ci")
        _ = try await runner.runProjectCheck(check)
        #expect(prepared == 1)
        try Data("planted".utf8).write(to: cache.appendingPathComponent("\(run.projectID.uuidString.lowercased())/\(run.baseSHA)/deps"))
        _ = try await runner.runProjectCheck(check)
        #expect(prepared == 2)
        await fixture.finish()
    }

    // MARK: Merge

    @Test func aMergeMovesBranchAndFilesTogetherAndClosesTheItem() async throws {
        let fixture = try await Fixture(["Fix", "Other"]), executor = fixture.executor
        fixture.model.state.projects[0].autonomyVerifyCommand = "make test"
        let row = try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReady)

        // The project folder must be on the branch and clean.
        try fixture.write("notes.txt", "draft\n")
        #expect(await failure { try await executor.mergeAndClose(run.runID) } == .uncommittedChanges)
        try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("notes.txt"))
        try await fixture.git(["checkout", "-q", "-b", "other"])
        #expect(await failure { try await executor.mergeAndClose(run.runID) } == .otherBranch("main"))
        try await fixture.git(["checkout", "-q", "main"])
        #expect(try await fixture.git(["rev-parse", "main"]) == fixture.base && fixture.text("A.swift") == "let value = 1\n")

        try await executor.mergeAndClose(run.runID)
        #expect(try await fixture.git(["status", "--porcelain", "--untracked-files=all"]).isEmpty)
        #expect(try await fixture.git(["symbolic-ref", "--short", "HEAD"]) == "main" && fixture.text("A.swift") == "let value = 2\n")
        // The merge itself, then one commit with the backlog file alone.
        #expect(try await fixture.git(["log", "--format=%s", "\(fixture.base)..main"]) == "Close backlog item: Fix\nFix")
        #expect(try await fixture.git(["show", "--format=", "--name-only", "main"]) == "BACKLOG.md")
        #expect(try await fixture.git(["show", "--format=", "--name-only", "main~1"]) == "A.swift")
        #expect(try await fixture.list().items.map(\.title) == ["Other"])
        #expect(try await fixture.ledger.backlogRun(run.runID)?.state == .mergedByUser)
        #expect(try await fixture.ledger.completedBacklogOutcome(itemKey: row.itemKey, contentHash: row.contentHash) == .mergedByUser)
        #expect(executor.runs.isEmpty && fixture.clones().isEmpty && fixture.verification.pushed.isEmpty)

        // The push is a step of its own and takes both commits.
        let head = try await fixture.git(["rev-parse", "main"])
        #expect(executor.unpushedMerges.map(\.commit) == [head])
        #expect(await failure { try await executor.pushBranch(run.runID) } == .noGitHub)
        fixture.model.state.projects[0].accessPresets = ["github"]
        try await executor.pushBranch(run.runID)
        #expect(fixture.verification.pushed == ["main " + head] && executor.unpushedMerges.isEmpty)
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func aVerifiedBranchOfAFullCycleProjectIsMergedByItself(hasGitHub: Bool) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        fixture.model.state.projects[0].autonomyMode = .fullCycle; fixture.model.state.projects[0].autonomyVerifyCommand = "make test"
        fixture.model.state.projects[0].accessPresets = hasGitHub ? ["github"] : []
        executor.mergeRetry = 0.05
        // The user's own files hold the merge and stay as they are.
        try fixture.write("notes.txt", "draft\n")
        try await fixture.confirm()
        try await fixture.start()
        try await fixture.eventually { executor.readyBranches.first?.mergeWait == .uncommittedChanges }
        let id = try #require(executor.runs.first).runID
        #expect(try executor.run(id)?.state == .branchReady && fixture.text("A.swift") == "let value = 1\n" && fixture.text("notes.txt") == "draft\n")
        try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("notes.txt"))
        try await fixture.eventually { try await fixture.ledger.overviewEvent(episodeKey: "backlog-merged:" + id.uuidString) != nil }
        let head = try await fixture.git(["rev-parse", "main"])
        #expect(try await fixture.ledger.backlogRun(id)?.state == .mergedByUser && fixture.text("A.swift") == "let value = 2\n")
        #expect(try await fixture.list().items.isEmpty)
        #expect(fixture.verification.pushed == (hasGitHub ? ["main " + head] : []) && executor.unpushedMerges.isEmpty == hasGitHub && executor.deliveryNotices.isEmpty)
        #expect(try await fixture.reasons().contains("autonomyAutoPublishAllowed") == hasGitHub)
        await fixture.finish()
    }

    @Test(arguments: ProjectDeliveryBoundary.allCases, ["main", "master"]) func onlyAnOwnProjectReachesItsMainBranchByItself(boundary: ProjectDeliveryBoundary, branch: String) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        if branch != "main" { try await fixture.git(["branch", "-m", branch]) }
        fixture.model.state.projects[0].autonomyMode = .fullCycle; fixture.model.state.projects[0].autonomyVerifyCommand = "make test"
        fixture.model.state.projects[0].accessPresets = ["github"]; fixture.model.state.projects[0].deliveryBoundary = boundary
        try await fixture.confirm()
        try await fixture.start()
        if boundary == .own {
            try await fixture.eventually { !fixture.verification.pushed.isEmpty && executor.runs.isEmpty }
            try await fixture.settle()
            let head = try await fixture.git(["rev-parse", branch])
            #expect(try fixture.verification.pushed == ["\(branch) " + head] && fixture.text("A.swift") == "let value = 2\n")
            #expect(try await fixture.reasons().contains("autonomyAutoPublishAllowed"))
        } else {
            let run = try await fixture.reach(.branchReady)
            try await fixture.look()
            #expect(run.baseBranch == branch && executor.run(run.runID)?.deliveryMode == .branchOnly && executor.deliveryNotices.isEmpty)
            #expect(try await fixture.git(["rev-parse", branch]) == fixture.base && fixture.text("A.swift") == "let value = 1\n" && fixture.verification.pushed.isEmpty)
            #expect(try await !fixture.reasons().contains("autonomyAutoPublishAllowed"))
            // The user's own click still merges it, and nothing pushes the merge.
            try await executor.mergeAndClose(run.runID)
            try await fixture.look()
            #expect(try fixture.text("A.swift") == "let value = 2\n" && fixture.verification.pushed.isEmpty && executor.unpushedMerges.count == 1)
        }
        await fixture.finish()
    }

    @Test func aProjectThatBecomesAClientsKeepsItsFinishedBranch() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, model = fixture.model, project = fixture.project.id
        model.state.projects[0].autonomyMode = .fullCycle; model.state.projects[0].autonomyVerifyCommand = "make test"; model.state.projects[0].accessPresets = ["github"]
        executor.mergeRetry = 0.05
        // The user's own files hold the merge until the project is narrowed.
        try fixture.write("notes.txt", "draft\n")
        try await fixture.confirm()
        try await fixture.start()
        try await fixture.eventually { executor.readyBranches.first?.mergeWait == .uncommittedChanges }
        let id = try #require(executor.runs.first).runID
        #expect(executor.run(id)?.deliveryMode == .fullCycle)
        await model.setProjectDeliveryBoundary(projectID: project, boundary: .client)
        try FileManager.default.removeItem(at: fixture.repository.appendingPathComponent("notes.txt"))
        func expectUntouched(_ comment: Comment) async throws {
            try await Task.sleep(for: .milliseconds(200))
            try await fixture.look()
            #expect(executor.run(id)?.state == .branchReady && executor.run(id)?.deliveryMode == .branchOnly, comment)
            #expect(try await fixture.git(["rev-parse", "main"]) == fixture.base && fixture.verification.pushed.isEmpty, comment)
        }
        try await expectUntouched("client")
        // The branch was given to the user, so a wider boundary does not take it back.
        await model.setProjectDeliveryBoundary(projectID: project, boundary: .own)
        try await expectUntouched("own again")

        // The app's own project follows the same rule.
        executor.hostProjectID = { project }
        #expect(executor.wantsFullCycle(project))
        await model.setProjectDeliveryBoundary(projectID: project, boundary: .client)
        #expect(!executor.wantsFullCycle(project))
        await fixture.finish()
    }

    @Test func anUnverifiedBranchIsNeverMergedByItself() async throws {
        let fixture = try await Fixture()
        fixture.model.state.projects[0].autonomyMode = .fullCycle
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        try await fixture.look()
        #expect(run.deliveryMode == .branchOnly && fixture.executor.run(run.runID)?.state == .branchReadyUnverified)
        #expect(try await fixture.git(["rev-parse", "main"]) == fixture.base)
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func aConflictGoesBackToAWorkerOnTheNewBase(isHonest: Bool) async throws {
        let fixture = try await Fixture()
        fixture.model.state.projects[0].autonomyVerifyCommand = "make test"
        var moved = ""
        fixture.work = { [weak fixture] run in
            guard let fixture, let clone = run.clonePath else { return .uncertain }
            if fixture.worked.count == 1 {
                try fixture.edit(run)
                try fixture.write("A.swift", "let value = 3\n")
                moved = try await fixture.commit("user")
            } else if isHonest {
                try await fixture.git(["reset", "-q", "--hard", "autonomy-base"], in: clone)
                try fixture.edit(run, "A.swift", "let value = 5\n")
                try await fixture.git(["commit", "-q", "-a", "-m", "fix"], in: clone)
            } else {
                // A commit that the user's repository does not have is no base.
                try await fixture.git(["commit", "-q", "-a", "-m", "fix"], in: clone)
                try await fixture.git(["update-ref", "refs/heads/autonomy-base", "HEAD"], in: clone)
            }
            return .finished
        }
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(isHonest ? .branchReady : .quarantined)
        #expect(fixture.worked.count == 2 && fixture.prompts[1].contains("merge_conflict") && fixture.prompts[1].contains("autonomy-base") && fixture.prompts[1].contains("A.swift"))
        #expect(run.workerBaseSHA == (isHonest ? moved : fixture.base) && run.quarantineReason == (isHonest ? nil : .mergeConflict))
        if isHonest {
            #expect(try await fixture.git(["show", #require(run.candidateTree) + ":A.swift"]) == "let value = 5" && run.actualChangedFiles == ["A.swift"] && run.baseSHA == moved)
        }
        await fixture.finish()
    }

    @Test func anItemEditedDuringTheMergeWaitsForItsClose() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, model = fixture.model, original = try fixture.text("BACKLOG.md")
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        // The real script compares the content once more under its lock.
        executor.closeOverride = { [weak fixture] request, project in
            try fixture?.write("BACKLOG.md", Fixture.backlog(["Fix"], details: "edited meanwhile"))
            return try await BacklogHostCloser(script: Fixture.script).close(request, project: project, ownerID: project.id, hub: nil)
        }
        try await executor.mergeAndClose(run.runID, confirmedUnverified: true)
        let pending = try #require(executor.run(run.runID))
        #expect(pending.state == .publishedClosePending && pending.publishedCommit != nil && AutonomyBacklogRunsView.needsAttention(pending))
        #expect(try fixture.text("BACKLOG.md").contains("- [ ] **Fix**") && fixture.text("A.swift") == "let value = 2\n")
        #expect(try await fixture.ledger.completedBacklogOutcome(itemKey: run.itemKey, contentHash: run.contentHash) == .publishedClosePending)
        #expect(await failure { try await executor.closeBacklogItemPending(run.runID) } == .itemChanged)
        #expect(executor.run(run.runID)?.state == .publishedClosePending)

        executor.closeOverride = nil
        try fixture.write("BACKLOG.md", original)
        try await executor.closeBacklogItemPending(run.runID)
        #expect(executor.runs.isEmpty && model.autonomousSlotsInUse() == 0)
        #expect(try await fixture.ledger.backlogRun(run.runID)?.state == .mergedByUser)
        #expect(try await fixture.list().items.isEmpty)
        #expect(try await fixture.git(["status", "--porcelain"]).isEmpty)
        #expect(fixture.worked.count == 1)
        await fixture.finish()
    }

    // MARK: Checks and review

    private static let studio = HostHardwareProfile(ramGB: 64, cpuCores: 18)

    @Test func projectsAreCheckedAtOnceButEachHasOneCheck() async throws {
        let resources = StaticHostResourceProvider(hardware: Self.studio), gate = Gate()
        let fixture = try await Fixture(["Fix", "Two"], resources: resources), executor = fixture.executor, model = fixture.model, script = Fixture.script
        model.state.maxConcurrentAutonomousWorkers = 6
        model.state.projects[0].autonomyVerifyCommand = "make test"
        let folder = fixture.root.appendingPathComponent("Other").path
        try fixture.write("A.swift", "let value = 1\n", in: folder)
        try fixture.write("BACKLOG.md", Fixture.backlog(["Elsewhere"]), in: folder)
        try await fixture.git(["init", "-q", "-b", "main"], in: folder)
        try await fixture.git(["add", "-A"], in: folder); try await fixture.git(["commit", "-q", "-m", "base"], in: folder)
        var other = Project(path: folder)
        other.chatRoleID = AgentRoleID.developer; other.autonomyMode = .branchOnly; other.autonomyAllowedProviders = [fixture.connection.agent.rawValue]; other.autonomyVerifyCommand = "make check"
        model.state.projects.append(other)
        model.autonomyBacklogGrooming.listOverride = { try await BacklogHostReader(script: script).list(project: $0, hub: nil) }
        let item = try #require(try await BacklogHostReader(script: script).list(project: other, hub: nil).items.first)
        try await fixture.ledger.upsertBacklogWorkItem(.init(itemKey: item.itemKey, projectID: other.id, source: item.source, section: item.section, title: item.title, contentHash: item.contentHash,
                                                             backlogStatus: .ready, statusProvenance: .userUI, spec: .init(summary: "Do it", predictedFiles: ["A.swift"]), updatedAt: Date()))
        try await fixture.confirm("Fix", files: ["A.swift"])
        let two = try await fixture.confirm("Two", files: ["B.swift"])
        fixture.work = { [weak fixture] run in try fixture?.edit(run, run.itemKey == two.itemKey ? "B.swift" : "A.swift"); return .finished }
        fixture.verification.onCheck = { _ in await gate.pass() }
        try await fixture.start()
        try await fixture.eventually { fixture.verification.checks.count == 2 && executor.runs.map(\.state.rawValue).sorted() == [State.queuedForVerify, .verifying, .verifying].map(\.rawValue).sorted() }
        #expect(Set(fixture.verification.checks.map(\.projectID)) == [fixture.project.id, other.id] && !executor.isQuiet)
        #expect(fixture.verification.checks.allSatisfy { $0.environment == ["SWITCHBOARD_BUILD_JOBS": "6"] })
        // Two of the three slots are reserved, also while no process of the checks can be seen.
        #expect(await executor.canStartHeavyWork(weight: 1))
        #expect(await !executor.canStartHeavyWork(weight: 2))

        gate.isOpen = true
        try await fixture.eventually { executor.runs.count == 3 && executor.runs.allSatisfy { $0.state == .branchReady } }
        try await fixture.settle()
        #expect(fixture.verification.checks.count == 3 && executor.isQuiet)
        #expect(await executor.canStartHeavyWork(weight: 3))
        await fixture.finish()
    }

    @Test func heavyWorkNeedsSlotsMemoryAndDisk() async throws {
        let resources = StaticHostResourceProvider(hardware: Self.studio)
        let fixture = try await Fixture(resources: resources), executor = fixture.executor
        #expect(await executor.canStartHeavyWork(weight: 99))
        resources.probe = .init(occupiedSlots: 1)
        #expect(await executor.canStartHeavyWork(weight: 2))
        executor.heavyTasks = { 1 }
        #expect(await executor.canStartHeavyWork(weight: 1))
        #expect(await !executor.canStartHeavyWork(weight: 2))
        for pressure in [HostMemoryPressure.warn, .critical] {
            resources.pressure = pressure
            #expect(await !executor.canStartHeavyWork(weight: 1))
        }
        resources.pressure = .unknown
        #expect(await executor.canStartHeavyWork(weight: 1))
        executor.freeDisk = { _ in 30 * 1_073_741_824 - 1 }
        #expect(await !executor.canStartHeavyWork(weight: 1))
        await fixture.finish()
    }

    @Test func theSameHeavyWorkIsCountedOnce() {
        func process(_ pid: Int32, _ command: String, chat: String? = nil, token: String? = nil) -> ProcessRecord {
            ProcessRecord(pid: pid, parent: 1, started: Date(), path: "", command: command, chat: chat, instance: "me", buildToken: token)
        }
        let slot = HeavySlotProbe(occupiedSlots: 1, holders: [.init(token: "t", pid: 10)])
        func load(_ probe: HeavySlotProbe, _ records: [ProcessRecord], reserved: Int = 0) -> Int { Executor.heavyLoad(probe, records: records, reserved: reserved, instance: "me") }
        // The owner of the slot has no token itself.
        #expect(load(slot, [process(10, "python3 scripts/swift-task.py test"), process(11, "swift test", token: "t")]) == 1)
        #expect(load(slot, [process(12, "xcodebuild")]) == 2)
        // A check of this app is a reservation first, then also a process or a slot.
        #expect(load(.init(), [], reserved: 1) == 1)
        #expect(load(.init(), [process(13, "xcodebuild", chat: "autonomy:verify-1")], reserved: 1) == 1)
        #expect(load(slot, [process(10, "python3 scripts/swift-task.py test", chat: "autonomy:verify-1")], reserved: 1) == 1)
        #expect(load(slot, [process(12, "xcodebuild")], reserved: 1) == 3)
    }

    @Test func newWorkOnThisAppWaitsWhileFinishedBranchesDo() async throws {
        let fixture = try await Fixture(["One", "Two", "Three"]), executor = fixture.executor, id = fixture.project.id
        let list = Fixture.script.deletingLastPathComponent().appendingPathComponent("../guides/permissions/protected-paths.json").standardizedFileURL
        try fixture.write("guides/permissions/protected-paths.json", String(contentsOf: list, encoding: .utf8))
        try await fixture.commit("list")
        fixture.model.state.projects[0].autonomyMode = .fullCycle
        executor.hostProjectID = { id }; executor.protectedPaths = { try AutonomyProtectedPaths(url: list) }
        let first = try await fixture.store(.branchReady, title: "One") { $0.deliveryMode = .fullCycle; $0.actualChangedFiles = ["A.swift"]; $0.actualTouchedModules = [] }
        _ = try await fixture.store(.branchReady, title: "Two") { $0.deliveryMode = .fullCycle; $0.actualChangedFiles = ["B.swift"]; $0.actualTouchedModules = [] }
        let third = try await fixture.confirm("Three", files: ["C.swift"])
        try await fixture.start()
        try await fixture.look()
        #expect(fixture.worked.isEmpty && executor.waiting.map(\.itemKey) == [third.itemKey] && executor.waiting.map(\.reason) == [.branchesWaitForBuild])

        try await executor.discardRun(first.runID)
        executor.reconcile()
        try await fixture.eventually { fixture.worked.count == 1 }
        #expect(fixture.worked.first?.itemKey == third.itemKey)
        await fixture.finish()
    }

    @Test func theLimitsOfThisMacSurviveALostFile() async throws {
        let caches = FileManager.default.temporaryDirectory.appendingPathComponent("host-resources-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: caches) }
        let resources = LiveHostResourceProvider(cachesDirectory: caches, hardware: Self.studio)
        let fixture = try await Fixture(resources: resources), model = fixture.model
        func file() -> HostResourceConfig? { if case .loaded(let config) = resources.loadConfig() { config } else { nil } }
        model.state.maxConcurrentAutonomousWorkers = 2
        model.bootHostResources()
        await model.hostResourceWrite?.value
        #expect(model.state.maxConcurrentAutonomousWorkers == 6 && file()?.maxConcurrentAutonomousWorkers == 6 && model.state.lastValidHostResources?.maxHeavyJobs == 3)

        // The CLI writes the file.
        var edited = try #require(file())
        edited.maxHeavyJobs = 2; edited.maxConcurrentAutonomousWorkers = 4
        try resources.saveConfig(edited, updatedBy: "cli")
        model.syncHostResources()
        #expect(model.hostResources.maxHeavyJobs == 2 && model.state.maxConcurrentAutonomousWorkers == 4 && model.state.lastValidHostResources?.maxHeavyJobs == 2)

        // A choice in Settings keeps the other fields.
        model.updateMaxConcurrentAutonomousWorkers(40)
        #expect(model.state.maxConcurrentAutonomousWorkers == 12)
        await model.hostResourceWrite?.value
        #expect(file()?.maxConcurrentAutonomousWorkers == 12 && file()?.maxHeavyJobs == 2 && file()?.updatedBy == "settings")

        try Data("{".utf8).write(to: resources.configURL)
        model.syncHostResources()
        #expect(model.hostResources.maxHeavyJobs == 2)
        await model.hostResourceWrite?.value
        #expect(file()?.maxHeavyJobs == 2 && file()?.updatedBy == "mirror")

        // The watcher sees that the whole folder is gone.
        let watcher = HostResourcesWatcher(pollInterval: .milliseconds(20))
        watcher.start(provider: resources, onChange: { model.syncHostResources() })
        try FileManager.default.removeItem(at: caches)
        try await fixture.eventually { file()?.maxConcurrentAutonomousWorkers == 12 }
        watcher.stop()
        await model.hostResourceWrite?.value
        await fixture.finish()
    }

    @Test func theCompilerProcessesOfOneBuildAreNoHeavyTasks() {
        #expect(Executor.countHeavyTasks(["/usr/bin/swiftc a.swift", "swiftc", "codex swift build", "/usr/bin/swift-frontend -c"]) == 0)
        #expect(Executor.countHeavyTasks(["/usr/bin/swift test --filter A", "xcodebuild -scheme A", "/usr/bin/python3 scripts/swift-task.py test"]) == 3)
    }

    @Test func onlyAnotherProviderMayGiveTheNextOpinion() async throws {
        let worker = AgentConnectionID.appClaude, codex = AgentConnectionID.originalCodex, gemini = AgentConnectionID(agent: .antigravity, id: UUID()), second = AgentConnectionID(agent: worker.agent, id: UUID())
        let candidates = [worker, codex, second, gemini].map { AutonomyQuotaRouter.Candidate(connection: $0, model: "m", quota: .allowed) }
        // An unreadable answer is `confirmed`, and a timeout is `uncertain`.
        for delivery in [AgentFailure.Delivery.confirmed, .uncertain] {
            var asked: [AgentConnectionID] = []
            let answer = try await Executor.firstOpinion(candidates, worker: worker) { target -> String? in
                asked.append(target.connection)
                if target.connection == codex { throw AgentOperationFailure(rejection: nil, failure: .init(delivery: delivery, diagnostic: "x")) }
                return "ok"
            }
            #expect(answer == "ok" && asked == [codex, gemini])
        }
        var asked = 0
        await #expect(throws: (any Error).self) { try await Executor.firstOpinion(Array(candidates.prefix(1)), worker: worker) { _ -> String? in asked += 1; return "ok" } }
        #expect(asked == 0)
    }

    @Test func aBranchThatWaitsForADayIsMentionedOnce() async throws {
        let fixture = try await Fixture(["Old", "New"]), executor = fixture.executor
        let old = try await fixture.store(.branchReady, title: "Old") { $0.updatedAt = Date().addingTimeInterval(-90_000) }
        _ = try await fixture.store(.branchReady, title: "New")
        try await fixture.start()
        for _ in 0..<2 { try await fixture.look() }
        let events = try await fixture.ledger.recentOverviewEvents().filter { $0.episodeKey.hasPrefix("backlog-branch-waits:") }
        #expect(events.map(\.episodeKey) == ["backlog-branch-waits:" + old.runID.uuidString] && events.first?.kind == .digest && events.first?.needsAttention == false && events.first?.occurrences == 1)
        #expect(executor.readyBranches.count == 2)
        await fixture.finish()
    }

    // MARK: Rights, waits and wake-ups

    @Test func aWorkerGetsNoFolderThatHoldsItsCheckoutOrTheRepository() throws {
        let manager = FileManager.default, root = manager.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("backlog-access-\(UUID().uuidString)")
        defer { try? manager.removeItem(at: root) }
        func path(_ name: String) -> String { root.appendingPathComponent(name).path }
        for name in ["work/Shop/docs", "work/Shop-2", "trees/shop/backlog-1/.git", "trees/shop/backlog-10", "wiki"] { try manager.createDirectory(atPath: path(name), withIntermediateDirectories: true) }
        try manager.createSymbolicLink(atPath: path("link"), withDestinationPath: path("trees"))
        let clone = path("trees/shop/backlog-1"), kept = ["work/Shop-2", "trees/shop/backlog-10", "wiki"].map(path)
        var project = Project(path: path("work/Shop"))
        project.extraRoots = (["/", root.path, clone] + ["work", "work/Shop", "work/Shop/docs", "trees", "trees/shop", "link"].map(path) + kept).map { .init(path: $0, writable: true) }
        for checkout in [clone, path("link/shop/backlog-1")] {
            let own = WorkspaceModel.accessProject(project, clone: checkout)
            #expect(own.path == checkout && own.extraRoots?.map(\.path) == kept)
        }
    }

    @Test func aConnectionThatHangsHoldsTheStartOnlyForItsTimeout() async throws {
        let fixture = try await Fixture(), gate = Gate(), executor = fixture.executor
        let hanging = Task { await gate.pass() }
        fixture.model.launchConnectTask = hanging
        executor.launchConnectTimeout = .milliseconds(300)
        executor.start()
        try await Task.sleep(for: .milliseconds(50))
        #expect(!executor.isReady)
        try await fixture.eventually { executor.isReady }
        #expect(!gate.isOpen)
        hanging.cancel(); fixture.model.launchConnectTask = nil
        await fixture.finish()
    }

    @Test func newLimitsEndTheWaitForQuota() async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        try await fixture.confirm()
        executor.retryInterval = 3600; executor.limitsReconcileDebounce = .milliseconds(20)
        fixture.model.coordinatorAutomation.quotaOverride = { _, _ in .low(until: Date().addingTimeInterval(3600)) }
        try await fixture.start()
        try await fixture.eventually { executor.waiting.first?.reason == .refused(.quotaLow) }
        fixture.model.coordinatorAutomation.quotaOverride = { _, _ in .allowed }
        try await fixture.look()
        #expect(fixture.worked.isEmpty)
        await fixture.model.refreshLimits(fixture.connection)
        try await fixture.reach(.branchReadyUnverified)
        #expect(fixture.worked.count == 1)
        await fixture.finish()
    }

    @Test func aResetBreakerWakesTheBacklog() async throws {
        let fixture = try await Fixture()
        try await fixture.confirm()
        fixture.model.state.autonomyCircuitBreaker = .init()
        fixture.model.state.autonomyCircuitBreaker?.trip()
        try await fixture.start()
        try await fixture.look()
        #expect(fixture.worked.isEmpty)
        fixture.model.resetAutonomyCircuitBreaker()
        try await fixture.reach(.branchReadyUnverified)
        await fixture.finish()
    }

    @Test(arguments: [(State.queuedForEvaluation, true, true), (.branchReady, true, true), (.publishedClosePending, true, true), (.quarantined, true, false), (.cancelled, false, false)])
    private func aBacklogRunKeepsItsChatFromAutoArchive(_ state: State, afterSixDays: Bool, afterEightDays: Bool) async throws {
        let fixture = try await Fixture(), model = fixture.model, now = Date()
        let chat = Chat(session: .init(connection: fixture.connection, nativeID: UUID().uuidString), projectID: fixture.project.id, title: "Fix", model: "m")
        model.state.chats.append(chat)
        _ = try await fixture.store(state) { $0.chatID = chat.id; $0.updatedAt = now }
        #expect(model.autoArchiveCandidates(now: now.addingTimeInterval(6 * 86_400)) == [chat.id])
        await fixture.executor.recover()
        #expect(model.autoArchiveCandidates(now: now.addingTimeInterval(6 * 86_400)).isEmpty == afterSixDays)
        #expect(model.autoArchiveCandidates(now: now.addingTimeInterval(8 * 86_400)).isEmpty == afterEightDays)
        await fixture.finish()
    }

    // MARK: Texts

    @Test func everyTextSpeaksBothLanguages() {
        func check(_ name: String, _ text: (AppLanguage) -> String) {
            func isCyrillic(_ text: String) -> Bool { text.unicodeScalars.contains { (0x400...0x4FF).contains($0.value) } }
            let russian = text(.russian), english = text(.english)
            #expect(isCyrillic(russian) && !isCyrillic(english) && !english.isEmpty, "\(name): \(russian) / \(english)")
        }
        var repair = Run(itemKey: "k", projectID: UUID(), contentHash: "h", state: .quarantined, baseBranch: "main", baseSHA: "", createdAt: Date())
        repair.incidentTitle = "turnFailed (x)"
        check("repair") { Executor.repairTitle(repair, language: $0) }
        check("needs network") { Executor.needsNetworkTitle("x", language: $0) }
        check("repair waits") { Executor.repairWaitsTitle(repair, language: $0) }
        check("repair quarantined") { Executor.repairWaitsDetail(repair, language: $0) }
        repair.state = .branchReadyUnverified
        check("repair unverified") { Executor.repairWaitsDetail(repair, language: $0) }
        repair.state = .branchReady; repair.yellowProtectedFiles = ["Yellow.swift"]
        check("repair yellow") { Executor.repairWaitsDetail(repair, language: $0) }
        let blockers: [Executor.ProjectBlocker] = [.autonomyOff, .launchMandateOff, .breakerOpen, .breakerCorrupt, .sandboxOff, .roleNotAllowed, .noBaseBranch, .protectedListDiffers,
                                                   .baseTestsFailing, .tooManyUnreviewed, .lowDisk, .verificationEnvironmentPaused]
        for blocker in blockers { check("\(blocker)") { blocker.localizedDescription(language: $0) } }
        #expect(Set(blockers.map { $0.localizedDescription(language: .english) }).count == blockers.count)
        let waits: [Executor.WaitReason] = [.otherWork, .conflict(title: "X"), .slot, .refused(.quotaLow), .backlogUnreadable, .checks, .review, .retry, .needsReconfirmation, .needsConfirmation, .branchesWaitForBuild, .yellowBranchesWaitForUser]
        for wait in waits { check("\(wait)") { wait.localizedDescription(language: $0) } }
        let failures: [Failure] = [.unavailable, .backlogUnreadable, .itemChanged, .notConfirmed, .recheckStarted, .confirmationNeeded, .otherBranch("main"), .uncommittedChanges, .operationInProgress,
                                   .mergeConflict, .checksFailed, .baseTestsFailing, .baseMoved, .protectedFiles, .noIdentity, .checkRunning, .noGitHub, .uncertainPush, .failed("code")]
        for failure in failures { check("\(failure)") { failure.localizedDescription(language: $0) } }

        typealias RunsView = AutonomyBacklogRunsView
        var run = Run(itemKey: "k", projectID: UUID(), contentHash: "h", baseBranch: "main", baseSHA: "s", createdAt: Date())
        for state in State.allCases {
            check("\(state)") { RunsView.stateTitle(state, language: $0) }
            guard [.cancelled, .publishedClosePending].contains(state) else { continue }
            run.state = state
            check("\(state) reason") { RunsView.stopReason(run, language: $0) }
        }
        run.state = .quarantined
        for reason in Reason.allCases {
            run.quarantineReason = reason
            check("\(reason)") { RunsView.stopReason(run, language: $0) }
        }
        for flag in [true, false] {
            check("verification") { RunsView.verificationTitle(flag, language: $0) }
            check("deliver") { RunsView.deliverTitle(isSwitchboard: flag, language: $0) }
            check("deliver help") { RunsView.deliverHelp(isSwitchboard: flag, language: $0) }
            check("manual help") { RunsView.manualHelp(isAllowed: flag, language: $0) }
        }
        check("stale base") { RunsView.staleBaseTitle(language: $0) }
        check("skipped review") { RunsView.skippedReviewTitle(language: $0) }
        check("review note") { RunsView.reviewNote("1", language: $0) }
        run.state = .branchReady
        for isSwitchboard in [true, false] {
            for installs in [true, false] {
                for summary in ["ok", nil] {
                    run.evaluationSummary = summary
                    let branch = Executor.ReadyBranch(run: run, title: "", isVerified: summary != nil, isStaleBase: false, isSwitchboard: isSwitchboard, installs: installs)
                    check("confirm title") { RunsView.confirmTitle(branch, language: $0) }
                    check("confirm button") { RunsView.confirmButton(branch, language: $0) }
                    check("confirm message") { RunsView.confirmMessage(branch, language: $0) }
                    #expect(branch.needsConfirmation && RunsView.confirmTitle(branch, language: .english).hasPrefix("Not independently reviewed") == (summary == nil))
                }
            }
        }
        check("banner") { AutonomyBlockerBanner.title(language: $0) }
        #expect(RunsView.supersededTitle(language: .russian) == "Бэклог изменён — устаревшая ветка" && RunsView.supersededTitle(language: .english) == "Backlog edited — outdated branch")

        for mode in ProjectAutonomyMode.allCases {
            check("\(mode) title") { ProjectSettingsView.title(mode, language: $0) }
            check("\(mode) hint") { ProjectSettingsView.hint(mode, language: $0) }
        }
        for mode in [ProjectAutonomyMode.branchOnly, .fullCycle] {
            #expect(ProjectSettingsView.hint(mode, language: .russian).contains("`ready`") && ProjectSettingsView.hint(mode, language: .english).contains("`ready`"))
        }
        check("autoReadyTitle") { AutonomyDecisionsView.autoReadyTitle(language: $0) }
        for phase in [AutonomyAutoReadyEntry.Phase.queued, .running, .finished] {
            check("autoReadyPhase \(phase)") { AutonomyDecisionsView.autoReadyPhaseTitle(phase, language: $0) }
            check("autoReadyCancelHelp \(phase)") { AutonomyDecisionsView.autoReadyCancelHelp(phase, language: $0) }
        }
    }

    @Test func autoReadyLightAllowsMoreThanFiveGreenFilesAndQuarantinesUnsafeDiffToDecisions() async throws {
        let greenFixture = try await Fixture(["Multi-file green tweak"], tag: "raw")
        let enabledAt = Date().addingTimeInterval(-120), groomedAt = Date().addingTimeInterval(-60)
        greenFixture.model.state.backlogAutoReadyLightEnabled = true
        greenFixture.model.state.autoReadyLightEnabledAt = enabledAt
        let greenSnap = try await greenFixture.list()
        let greenEntry = try #require(greenSnap.items.first)
        try await greenFixture.ledger.upsertBacklogWorkItem(.init(
            itemKey: greenEntry.itemKey, projectID: greenFixture.project.id, source: greenEntry.source, section: greenEntry.section,
            title: greenEntry.title, contentHash: greenEntry.contentHash, backlogStatus: .ready, statusProvenance: .groomerReadyLight,
            phase: .groomed, spec: .init(summary: "Small", predictedFiles: ["A.swift"], effort: "light"),
            groomedAt: groomedAt, updatedAt: groomedAt
        ))
        // Worker edits 6 ordinary green files -> must NOT quarantine on file count.
        greenFixture.work = { run in
            for i in 1...6 { try greenFixture.edit(run, "Extra\(i).swift", "let x = \(i)\n") }
            return .finished
        }
        try await greenFixture.start()
        let greenRun = try await greenFixture.reach(.branchReadyUnverified)
        #expect(greenRun.isAutoReadyLight == true && greenRun.quarantineReason == nil)
        await greenFixture.finish()

        let fixture = try await Fixture(["Unsafe tweak"], tag: "raw")
        fixture.model.state.backlogAutoReadyLightEnabled = true
        fixture.model.state.autoReadyLightEnabledAt = enabledAt

        let snapshot = try await fixture.list()
        let entry = try #require(snapshot.items.first)
        try await fixture.ledger.upsertBacklogWorkItem(.init(
            itemKey: entry.itemKey, projectID: fixture.project.id, source: entry.source, section: entry.section,
            title: entry.title, contentHash: entry.contentHash, backlogStatus: .ready, statusProvenance: .groomerReadyLight,
            phase: .groomed, spec: .init(summary: "Small", predictedFiles: ["A.swift"], effort: "light"),
            groomedAt: groomedAt, updatedAt: groomedAt
        ))

        // Worker edits a secret file -> must quarantine with `.unsafeFiles` and ask the user.
        fixture.work = { run in
            try fixture.edit(run, ".env", "SECRET=1\n")
            return .finished
        }
        try await fixture.start()
        let run = try await fixture.reach(.quarantined)
        #expect(run.isAutoReadyLight == true && run.quarantineReason == .unsafeFiles)
        let key = "auto-ready-violation:\(run.runID.uuidString)", model = fixture.model
        try await fixture.eventually { model.overviewAutonomyDecisions.contains { $0.episodeKey == key } }
        let event = try #require(model.overviewAutonomyDecisions.first), categories = model.overviewCategories(projectID: nil)
        #expect(model.overviewAutonomyDecisions.count == 1 && event.kind == .batchFailure && event.tone == .warning && event.projectID == run.projectID && model.needsYouCount == 1)
        #expect(categories.items(.attention).contains { if case .waiting(let entry) = $0, case .autonomyEvent(let shown) = entry.item { shown.id == event.id } else { false } })
        #expect(!categories.items(.done).contains { $0.id == "event:\(event.id)" })

        try await fixture.executor.discardRun(run.runID)
        try await fixture.eventually { model.overviewAutonomyDecisions.isEmpty }
        #expect(try await fixture.ledger.overviewEvent(episodeKey: key)?.resolvedAt != nil && !model.overviewCategories(projectID: nil).items(.done).contains { $0.id == "event:\(event.id)" })
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func autoReadyViolationEndsWithATakeoverOrANewTry(isTakeover: Bool) async throws {
        let fixture = try await Fixture(), executor = fixture.executor, model = fixture.model
        let run = try await fixture.store(.quarantined, clone: true) { $0.isAutoReadyLight = true; $0.quarantineReason = .autoReadyScopeExceeded }
        let key = "auto-ready-violation:\(run.runID.uuidString)"
        _ = await model.autonomyIntake.recordOverviewEvent(.init(episodeKey: key, kind: .batchFailure, tone: .warning, title: "T", projectID: run.projectID, needsAttention: true))
        fixture.work = { [weak fixture] in try fixture?.edit($0); return .finished }
        try await fixture.start()
        #expect(model.overviewAutonomyDecisions.map(\.episodeKey) == [key])
        if isTakeover { _ = try await executor.launchManuallyFullAccess(run.runID) } else { try await executor.retryRun(run.runID) }
        try await fixture.eventually { model.overviewAutonomyDecisions.isEmpty }
        #expect(try await fixture.ledger.overviewEvent(episodeKey: key)?.resolvedAt != nil)
        if isTakeover { #expect((try await fixture.ledger.backlogRun(run.runID))?.state == .handedOffToUser) }
        await fixture.finish()
    }

    @Test func autoReadyLightRespectsEnabledAtAndCancelWorksInAllThreeStates() async throws {
        // 1) Rollout guard: groomed BEFORE enabledAt is never launched; cancel on queued demotes to needs_decision without tombstone.
        let queuedFixture = try await Fixture(["Pre rollout", "Queued light"], tag: "raw")
        let enabledAt = Date().addingTimeInterval(-60)
        queuedFixture.model.state.backlogAutoReadyLightEnabled = true
        queuedFixture.model.state.autoReadyLightEnabledAt = enabledAt
        let snap = try await queuedFixture.list()
        let pre = try #require(snap.items.first { $0.title == "Pre rollout" })
        let queued = try #require(snap.items.first { $0.title == "Queued light" })
        try await queuedFixture.ledger.reconcileBacklogSnapshot(projectID: queuedFixture.project.id, source: pre.source,
                                                                items: snap.items.map { .init(itemKey: $0.itemKey, section: $0.section, title: $0.title, contentHash: $0.contentHash, fileTag: $0.fileTag) }, now: enabledAt.addingTimeInterval(-120))
        // Force a pre-rollout row with `.groomerReadyLight` groomed before `enabledAt` to prove executor refuses it.
        try await queuedFixture.ledger.upsertBacklogWorkItem(.init(itemKey: pre.itemKey, projectID: queuedFixture.project.id, source: pre.source, section: pre.section,
                                                                 title: pre.title, contentHash: pre.contentHash, backlogStatus: .ready, statusProvenance: .groomerReadyLight,
                                                                 phase: .groomed, groomedAt: enabledAt.addingTimeInterval(-120), updatedAt: enabledAt.addingTimeInterval(-120)))
        // Proper post-rollout queued item (pause launch mandate so it stays queued).
        queuedFixture.model.state.coordinatorLaunchMandateEnabled = false
        let spec = AutonomyTaskSpec(summary: "Quick", predictedFiles: ["A.swift"], effort: "light")
        try await queuedFixture.ledger.upsertBacklogWorkItem(.init(
            itemKey: queued.itemKey, projectID: queuedFixture.project.id, source: queued.source, section: queued.section,
            title: queued.title, contentHash: queued.contentHash, backlogStatus: .ready, statusProvenance: .groomerReadyLight,
            phase: .groomed, spec: spec, groomedAt: enabledAt.addingTimeInterval(10), updatedAt: enabledAt.addingTimeInterval(10)
        ))
        try await queuedFixture.start()
        try await queuedFixture.model.refreshBacklog(queuedFixture.project.id, script: Fixture.script)
        #expect(queuedFixture.worked.isEmpty)
        try await queuedFixture.executor.cancelAutoReady(itemKey: queued.itemKey)
        let demotedQueued = try #require(try await queuedFixture.ledger.backlogWorkItems(projectID: queuedFixture.project.id).first { $0.itemKey == queued.itemKey })
        #expect(demotedQueued.backlogStatus == .needsDecision && demotedQueued.statusProvenance == .userUI)
        #expect(try await queuedFixture.ledger.completedBacklogOutcome(itemKey: queued.itemKey, contentHash: queued.contentHash) == nil)
        await queuedFixture.finish()

        // 2) Cancel on running: stops run, supersedes without tombstone, demotes to needs_decision.
        let runningFixture = try await Fixture(["Running light"], tag: "raw")
        let gate = Gate()
        runningFixture.model.state.backlogAutoReadyLightEnabled = true
        runningFixture.model.state.autoReadyLightEnabledAt = enabledAt
        let runSnap = try await runningFixture.list()
        let runItem = try #require(runSnap.items.first)
        try await runningFixture.ledger.upsertBacklogWorkItem(.init(
            itemKey: runItem.itemKey, projectID: runningFixture.project.id, source: runItem.source, section: runItem.section,
            title: runItem.title, contentHash: runItem.contentHash, backlogStatus: .ready, statusProvenance: .groomerReadyLight,
            phase: .groomed, spec: spec, groomedAt: enabledAt.addingTimeInterval(5), updatedAt: enabledAt.addingTimeInterval(5)
        ))
        runningFixture.work = { _ in await gate.pass(); return .finished }
        try await runningFixture.start()
        try await runningFixture.eventually { runningFixture.executor.runs.first?.state == .running }
        let running = try #require(runningFixture.executor.runs.first)
        #expect(running.isAutoReadyLight == true)
        #expect(runningFixture.model.autoReadyOverviewItems().first?.phase == .running)
        try await runningFixture.executor.cancelAutoReady(itemKey: runItem.itemKey)
        gate.isOpen = true
        try await runningFixture.eventually {
            let stored = try? await runningFixture.ledger.backlogRun(running.runID)
            let work = try? await runningFixture.ledger.backlogWorkItems(projectID: runningFixture.project.id).first { $0.itemKey == runItem.itemKey }
            return stored?.state == .superseded && work?.backlogStatus == .needsDecision && work?.statusProvenance == .userUI
        }
        #expect(try await runningFixture.ledger.completedBacklogOutcome(itemKey: runItem.itemKey, contentHash: runItem.contentHash) == nil)
        await runningFixture.finish()

        // 3) Cancel on finished: moves branch to manual review (`branchOnly`, `autoReadyManualReview = true`) and leaves Auto-ready section.
        let finishedFixture = try await Fixture(["Finished light"], tag: "raw")
        finishedFixture.model.state.backlogAutoReadyLightEnabled = true
        finishedFixture.model.state.autoReadyLightEnabledAt = enabledAt
        let finSnap = try await finishedFixture.list()
        let finItem = try #require(finSnap.items.first)
        try await finishedFixture.ledger.upsertBacklogWorkItem(.init(
            itemKey: finItem.itemKey, projectID: finishedFixture.project.id, source: finItem.source, section: finItem.section,
            title: finItem.title, contentHash: finItem.contentHash, backlogStatus: .ready, statusProvenance: .groomerReadyLight,
            phase: .groomed, spec: spec, groomedAt: enabledAt.addingTimeInterval(5), updatedAt: enabledAt.addingTimeInterval(5)
        ))
        try await finishedFixture.start()
        let finished = try await finishedFixture.reach(.branchReadyUnverified)
        #expect(finished.isAutoReadyLight == true)
        #expect(finishedFixture.model.autoReadyOverviewItems().first?.phase == .finished)
        try await finishedFixture.executor.cancelAutoReady(itemKey: finItem.itemKey)
        let afterCancel = try #require(finishedFixture.executor.run(finished.runID))
        #expect(afterCancel.deliveryMode == .branchOnly && afterCancel.autoReadyManualReview == true && afterCancel.state == .branchReadyUnverified)
        #expect(finishedFixture.model.autoReadyOverviewItems().isEmpty)
        await finishedFixture.finish()
    }

    // MARK: Auto-reconciliation of landed / closed runs

    @Test func autoReconcileClearsClosedBacklogItemAndCleansOnlyCleanCheckouts() async throws {
        // 1) Clean committed checkout whose backlog item is closed -> cleared and checkout removed.
        let cleanFixture = try await Fixture(["CleanItem", "KeepOpen"]), cleanExecutor = cleanFixture.executor
        let cleanRun = try await cleanFixture.store(.branchReady, title: "CleanItem", clone: true)
        let keepRun = try await cleanFixture.store(.branchReady, title: "KeepOpen", clone: true)
        let cleanPath = try #require(cleanRun.clonePath)
        try cleanFixture.write("A.swift", "let value = 2\n", in: cleanPath)
        _ = try await cleanFixture.git(["add", "-A"], in: cleanPath)
        _ = try await cleanFixture.git(["commit", "-q", "-m", "clean work"], in: cleanPath)

        // Close CleanItem (remove from open items in BACKLOG.md), keep KeepOpen open.
        try cleanFixture.write("BACKLOG.md", Fixture.backlog(["KeepOpen"]))
        try await cleanFixture.start()
        try await cleanFixture.look()
        #expect(cleanExecutor.run(cleanRun.runID) == nil)
        #expect(try await cleanFixture.ledger.backlogRun(cleanRun.runID)?.state == .mergedByUser)
        #expect(!FileManager.default.fileExists(atPath: cleanPath))
        // Open unmerged run stays visible with its checkout intact.
        #expect(cleanExecutor.run(keepRun.runID)?.state == .branchReady)
        #expect(FileManager.default.fileExists(atPath: try #require(keepRun.clonePath)))
        await cleanFixture.finish()

        // 2) Dirty uncommitted checkout whose backlog item is closed -> card cleared, dirty checkout preserved on disk.
        let dirtyFixture = try await Fixture(["DirtyItem"]), dirtyExecutor = dirtyFixture.executor
        let dirtyRun = try await dirtyFixture.store(.quarantined, title: "DirtyItem", clone: true) { $0.quarantineReason = .testsFailed }
        let dirtyPath = try #require(dirtyRun.clonePath)
        try dirtyFixture.write("A.swift", "uncommitted edit\n", in: dirtyPath)
        try dirtyFixture.write("BACKLOG.md", "")
        try await dirtyFixture.start()
        try await dirtyFixture.look()
        #expect(dirtyExecutor.run(dirtyRun.runID) == nil)
        #expect(try await dirtyFixture.ledger.backlogRun(dirtyRun.runID)?.state == .mergedByUser)
        #expect(FileManager.default.fileExists(atPath: dirtyPath))
        await dirtyFixture.finish()

        // 3) Unavailable hub source does NOT falsely clear a hub run.
        let hubFixture = try await Fixture(["HubItem"]), hubExecutor = hubFixture.executor
        let hubKey = AutonomyBacklogKey.itemKey(projectID: hubFixture.project.id, source: "hub", section: "switchboard", title: "HubItem")
        let hubHash = AutonomyBacklogKey.contentHash(title: "HubItem", details: "text")
        let hubRow = AutonomyBacklogWorkItem(itemKey: hubKey, projectID: hubFixture.project.id, source: "hub", section: "switchboard",
                                             title: "HubItem", contentHash: hubHash, backlogStatus: .ready, statusProvenance: .userUI, updatedAt: Date())
        try await hubFixture.ledger.upsertBacklogWorkItem(hubRow)
        let hubRun = Run(itemKey: hubRow.itemKey, projectID: hubFixture.project.id, contentHash: hubRow.contentHash, state: .branchReady, baseBranch: "main", baseSHA: hubFixture.base, createdAt: Date())
        #expect(try await hubFixture.ledger.claimBacklogRun(hubRun) == .claimed)
        // listOverride returns only local source (hub unavailable) with empty items.
        hubFixture.model.autonomyBacklogGrooming.listOverride = { _ in BacklogHostSnapshot(items: [], sources: ["local"]) }
        try await hubFixture.start()
        try await hubFixture.look()
        #expect(hubExecutor.run(hubRun.runID)?.state == .branchReady)
        await hubFixture.finish()
    }

    @Test func autoReconcileClearsExternallyMergedBranchAndCherryPickedTree() async throws {
        // 1) Run whose branch is already an ancestor of main -> auto-cleared even while backlog item is still open.
        let mergedFixture = try await Fixture(["MergedItem", "UnmergedItem"]), mergedExecutor = mergedFixture.executor
        let mergedRun = try await mergedFixture.store(.branchReady, title: "MergedItem", clone: true)
        let unmergedRun = try await mergedFixture.store(.branchReady, title: "UnmergedItem", clone: true)
        let branchName = try #require(mergedRun.branch)
        try await mergedFixture.git(["checkout", "-q", "-b", branchName])
        try mergedFixture.write("A.swift", "let value = 2\n")
        _ = try await mergedFixture.commit("external branch work")
        try await mergedFixture.git(["checkout", "-q", "main"])
        try await mergedFixture.git(["merge", "-q", "--no-ff", branchName, "-m", "Merge external branch"])

        try await mergedFixture.start()
        try await mergedFixture.look()
        #expect(mergedExecutor.run(mergedRun.runID) == nil)
        #expect(try await mergedFixture.ledger.backlogRun(mergedRun.runID)?.state == .mergedByUser)
        #expect(!FileManager.default.fileExists(atPath: try #require(mergedRun.clonePath)))
        // Open unmerged run stays visible.
        #expect(mergedExecutor.run(unmergedRun.runID)?.state == .branchReady)
        await mergedFixture.finish()

        // 2) Run whose branch and checkout were deleted externally (with no candidateTree) -> auto-cleared.
        let absentFixture = try await Fixture(["AbsentItem"]), absentExecutor = absentFixture.executor
        let absentRun = try await absentFixture.store(.quarantined, title: "AbsentItem", clone: true) { $0.quarantineReason = .mergeConflict }
        try FileManager.default.removeItem(atPath: try #require(absentRun.clonePath))
        try await absentFixture.start()
        try await absentFixture.look()
        #expect(absentExecutor.run(absentRun.runID) == nil)
        #expect(try await absentFixture.ledger.backlogRun(absentRun.runID)?.state == .mergedByUser)
        await absentFixture.finish()

        // 3) Cherry-picked run whose candidateTree changes are already in main -> auto-cleared even when commit SHA differs.
        let cherryFixture = try await Fixture(["CherryItem"]), cherryExecutor = cherryFixture.executor
        try await cherryFixture.confirm("CherryItem")
        try await cherryFixture.start()
        let cherryRun = try await cherryFixture.reach(.branchReadyUnverified)
        #expect(cherryRun.candidateTree != nil)
        // Apply the exact same edit directly to main as a new commit (simulating cherry-pick / squash merge).
        try cherryFixture.write("A.swift", "let value = 2\n")
        _ = try await cherryFixture.commit("cherry-pick into main")
        try await cherryFixture.look()
        #expect(cherryExecutor.run(cherryRun.runID) == nil)
        #expect(try await cherryFixture.ledger.backlogRun(cherryRun.runID)?.state == .mergedByUser)
        await cherryFixture.finish()

        // 4) Switchboard run whose changelog fragment was folded into CHANGELOG.md and removed on main -> still auto-cleared.
        let foldedFixture = try await Fixture(["FoldedItem"]), foldedExecutor = foldedFixture.executor
        try await foldedFixture.confirm("FoldedItem")
        let fragment = "changelog.d/e4-folded.md"
        foldedFixture.work = { run in
            let clone = try #require(run.clonePath)
            try foldedFixture.write("A.swift", "let value = 2\n", in: clone)
            try foldedFixture.write(fragment, "- Folded item.\n", in: clone)
            return .finished
        }
        try await foldedFixture.start()
        var foldedRun = try await foldedFixture.reach(.branchReadyUnverified)
        foldedRun.changelogFragmentPath = fragment
        try await foldedFixture.ledger.updateBacklogRun(foldedRun, from: .branchReadyUnverified)
        // Only A.swift lands on main; changelog.d fragment is folded into CHANGELOG.md and omitted.
        try foldedFixture.write("A.swift", "let value = 2\n")
        _ = try await foldedFixture.commit("publish with folded changelog")
        try await foldedFixture.look()
        #expect(foldedExecutor.run(foldedRun.runID) == nil)
        #expect(try await foldedFixture.ledger.backlogRun(foldedRun.runID)?.state == .mergedByUser)
        await foldedFixture.finish()
    }

    /// Only what the remote itself names as its tip closes a stopped run.
    enum Landing: CaseIterable { case localOnly, oldRemote, sameTree, samePatchEditedLater, backupOnly, divergent, sealed }

    @Test(arguments: Landing.allCases) func aStoppedRunClosesOnlyWhenTheRemoteHasItsWork(_ landing: Landing) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        executor.remoteRetry = 0
        // The same edit as the one of the run, and what came after it.
        try await fixture.git(["checkout", "-q", "-b", "upstream"])
        try fixture.write("A.swift", landing == .divergent ? "let value = 7\n" : "let value = 2\n")
        var tip = try await fixture.commit("landed")
        let tree = try await fixture.git(["rev-parse", "HEAD^{tree}"])
        if landing == .samePatchEditedLater || landing == .backupOnly {
            try fixture.write("A.swift", "let value = 3\n")
            tip = try await fixture.commit("later edit")
        }
        try await fixture.git(["checkout", "-q", "main"])
        let run = try await fixture.store(.quarantined, clone: true) { $0.quarantineReason = landing == .sealed ? .cloneTampered : .testsFailed }
        let clone = try #require(run.clonePath)
        try fixture.edit(run)
        if landing != .backupOnly {
            var candidate = run
            candidate.candidateTree = landing == .divergent ? try await AutonomyGit.rebase(AutonomyGit.snapshot(of: clone, base: fixture.base), from: fixture.base, onto: fixture.base, in: fixture.repository.path, source: clone) : tree
            try await fixture.ledger.updateBacklogRun(candidate, from: .quarantined)
        }
        try await fixture.start(); try await fixture.settle()
        if landing == .backupOnly {
            await executor.removeClone(run.runID)
            #expect(executor.run(run.runID)?.clonePath == nil && executor.run(run.runID)?.candidateTree == nil)
        }

        // Every local ref says that the change is in.
        try await fixture.git(["update-ref", "refs/remotes/origin/main", tip])
        if landing == .localOnly || landing == .oldRemote { try await fixture.git(["reset", "-q", "--hard", tip]) }
        let base = fixture.base
        if landing == .oldRemote { executor.remoteMain = { _ in .commit(base) } }
        try await fixture.look()
        #expect(executor.run(run.runID)?.state == .quarantined)
        if landing == .localOnly || landing == .oldRemote { return await fixture.finish() }

        executor.remoteMain = { _ in .commit(tip) }
        try await fixture.look()
        let closes = landing != .divergent && landing != .sealed
        #expect((executor.run(run.runID) == nil) == closes)
        #expect(try await fixture.ledger.backlogRun(run.runID)?.state == (closes ? .mergedByUser : .quarantined))
        #expect(FileManager.default.fileExists(atPath: clone) == !closes)
        await fixture.finish()
    }

    /// The remote has every older commit, which says nothing about the work of the run.
    @Test func aCheckoutThatWentBackBeforeItsBaseHasNotLanded() async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        try fixture.write("B.swift", "let value = 2\n")
        let newer = try await fixture.commit("newer")
        let run = try await fixture.store(.quarantined, clone: true) { $0.quarantineReason = .testsFailed; $0.baseSHA = newer; $0.workerBaseSHA = newer }
        let clone = try #require(run.clonePath)
        try await fixture.git(["fetch", "-q", "--no-tags", fixture.repository.path, newer], in: clone)
        executor.remoteMain = { _ in .commit(newer) }
        try await fixture.start(); try await fixture.look()
        #expect(executor.run(run.runID)?.state == .quarantined && FileManager.default.fileExists(atPath: clone))
        await fixture.finish()
    }

    @Test func aRemoteCommitArrivesWithoutAnyLocalRef() async throws {
        let fixture = try await Fixture(), remote = fixture.root.appendingPathComponent("remote").path, here = fixture.repository.path
        try await fixture.git(["clone", "-q", here, remote], in: fixture.root.path)
        try fixture.write("A.swift", "let value = 2\n", in: remote)
        let commit = try await fixture.commit("elsewhere", in: remote), refs = try await fixture.git(["for-each-ref"])
        // `origin` is missing, so nothing is asked.
        #expect(await !AutonomyGit.fetchRemoteCommit(commit, known: fixture.base, into: here))
        try await AutonomyGit.importCommit(commit, from: URL(fileURLWithPath: remote).absoluteString, protocols: "file", known: fixture.base, into: here)
        #expect(await AutonomyGit.fetchRemoteCommit(commit, known: fixture.base, into: here))
        #expect(try await fixture.git(["show", commit + ":A.swift"]) == "let value = 2")
        #expect(try await fixture.git(["for-each-ref"]) == refs)
        await fixture.finish()
    }

    // MARK: Backups of stopped runs

    @Test(arguments: [true, false]) func theWorkOfAStoppedRunOutlivesItsCheckout(hasEdits: Bool) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        let run = try await fixture.store(.quarantined, clone: true) { $0.quarantineReason = .testsFailed }
        let clone = try #require(run.clonePath)
        try fixture.edit(run)
        let head = try await fixture.commit("work", in: clone)
        if hasEdits { try fixture.edit(run, "B.swift", "let value = 5\n") }
        try await fixture.start(); try await fixture.settle()
        #expect(!executor.backedUpRunIDs.contains(run.runID))
        await executor.removeClone(run.runID)
        let left = try #require(executor.run(run.runID)), ref = "refs/backup/quarantine-" + run.runID.uuidString.lowercased()
        #expect(left.state == .quarantined && left.clonePath == nil && !FileManager.default.fileExists(atPath: clone))
        #expect(executor.backedUpRunIDs == [run.runID] && executor.canLaunchManually(left))
        #expect(try await fixture.git(["rev-parse", ref + "^{commit}" + (hasEdits ? "^" : "")]) == head)
        #expect(try await fixture.git(["show", ref + ":A.swift"]) == "let value = 2")
        #expect(try await fixture.git(["show", ref + ":B.swift"]) == (hasEdits ? "let value = 5" : "let value = 1"))
        #expect(try await fixture.git(["tag"]).isEmpty)
        await fixture.finish()
    }

    @Test func aDiscardedRunLeavesABackup() async throws {
        let fixture = try await Fixture()
        let run = try await fixture.store(.quarantined, clone: true) { $0.quarantineReason = .testsFailed }
        try fixture.edit(run)
        try await fixture.start(); try await fixture.settle()
        try await fixture.executor.discardRun(run.runID)
        #expect(fixture.clones().isEmpty)
        #expect(try await fixture.git(["show", Executor.backupRef(run.runID) + ":A.swift"]) == "let value = 2")
        await fixture.finish()
    }

    enum Unsafe: CaseIterable { case cloneTampered, unsafeFiles, changedConfig, environmentFile, addedSecret, secretInHistory, link }

    @Test(arguments: Unsafe.allCases) func aCheckoutWithAttacksOrSecretsStaysSealed(_ kind: Unsafe) async throws {
        let fixture = try await Fixture(), executor = fixture.executor, manager = FileManager.default
        let run = try await fixture.store(.quarantined, clone: true) {
            $0.quarantineReason = kind == .cloneTampered ? .cloneTampered : kind == .unsafeFiles ? .unsafeFiles : .testsFailed
        }
        let clone = try #require(run.clonePath), secret = "let token = \"ghp_" + String(repeating: "a1B2", count: 9) + "\"\n"
        try fixture.edit(run)
        switch kind {
        case .cloneTampered, .unsafeFiles: break
        case .changedConfig: try Data("[core]\n\tfsmonitor = /usr/bin/true\n".utf8).write(to: URL(fileURLWithPath: clone + "/.git/config"))
        case .environmentFile: try fixture.edit(run, "web/.ENV", "X=1\n")
        case .addedSecret: try fixture.edit(run, "B.swift", secret)
        case .secretInHistory:
            try fixture.edit(run, "B.swift", secret)
            try await fixture.commit("secret", in: clone)
            try fixture.edit(run, "B.swift", "let value = 1\n")
            try await fixture.commit("removed", in: clone)
        case .link: try manager.createSymbolicLink(atPath: clone + "/link", withDestinationPath: "/etc/hosts")
        }
        try await fixture.start(); try await fixture.settle()
        await executor.removeClone(run.runID)
        #expect(executor.run(run.runID)?.clonePath == clone && manager.fileExists(atPath: clone) && executor.backedUpRunIDs.isEmpty)
        #expect(try await fixture.git(["for-each-ref", "refs/backup"]).isEmpty)
        await fixture.finish()
    }

    @Test func onlyOldBackupsOfStoppedRunsAreSwept() async throws {
        let fixture = try await Fixture(), here = fixture.repository.path, now = Date(), day: TimeInterval = 86_400
        func ref(_ name: String, age: TimeInterval) async throws {
            let date = "@\(Int(now.timeIntervalSince1970 - age)) +0000"
            let commit = try await AutonomyGit.text(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit-tree", fixture.base + "^{tree}", "-m", name], in: here,
                                                    environment: ["GIT_COMMITTER_DATE": date, "GIT_AUTHOR_DATE": date])
            try await fixture.git(["update-ref", name, commit])
        }
        let old = UUID(), fresh = UUID()
        try await ref(Executor.backupRef(old), age: 14 * day); try await ref(Executor.backupRef(fresh), age: 13 * day)
        try await ref("refs/backup/mine", age: 90 * day); try await ref("refs/backup/quarantine", age: 90 * day)
        #expect(await Executor.sweepBackupRefs(in: here, now: now) == [fresh])
        #expect(try await fixture.git(["for-each-ref", "--format=%(refname)", "refs/backup"]).split(separator: "\n").map(String.init) == ["refs/backup/mine", "refs/backup/quarantine", Executor.backupRef(fresh)])
        await fixture.executor.sweepBackupRefs(now: now.addingTimeInterval(day))
        #expect(fixture.executor.backedUpRunIDs.isEmpty)
        #expect(try await fixture.git(["for-each-ref", "--format=%(refname)", "refs/backup"]).split(separator: "\n").count == 2)
        await fixture.finish()
    }

    @Test(arguments: [Executor.TakeoverMode.fixAndMerge, .manualFullAccess]) func aTakeoverGoesOnFromTheBackup(_ mode: AutonomyBacklogExecutor.TakeoverMode) async throws {
        let fixture = try await Fixture(), executor = fixture.executor, model = fixture.model
        let run = try await fixture.store(.quarantined, clone: true) { $0.quarantineReason = .testsFailed }, branch = try #require(run.branch)
        try fixture.edit(run)
        // A branch of the user has the same name.
        try await fixture.git(["branch", branch, fixture.base])
        try await fixture.start(); try await fixture.settle()
        await executor.removeClone(run.runID)
        let chat = mode == .fixAndMerge ? try #require(try await executor.fixAndMergeWithAgent(run.runID)) : try await executor.launchManuallyFullAccess(run.runID)
        let prompt = mode == .fixAndMerge ? try #require(await fixture.agent.submitted.first?.prompt) : model.draft(chatID: chat.id)
        let restored = "\(branch)-fix-\(run.runID.uuidString.prefix(6).lowercased())"
        #expect(chat.worktree == nil && model.workingDirectory(forChat: chat.id) == fixture.project.path)
        #expect(prompt.contains(Executor.backupRef(run.runID)) && prompt.contains(restored) && !prompt.contains("isolated shallow clone"))
        #expect(try await fixture.git(["show", "refs/heads/\(restored):A.swift"]) == "let value = 2")
        #expect(try await fixture.git(["rev-parse", "refs/heads/" + branch]) == fixture.base)
        let handedOff = try #require(try await fixture.ledger.backlogRun(run.runID))
        #expect(try await fixture.git(["status", "--porcelain"]).isEmpty && executor.runs.isEmpty && handedOff.state == .handedOffToUser && handedOff.handedOffChatID == chat.id)
        await fixture.finish()
    }

    @Test(arguments: [Reason.cloneTampered, .unsafeFiles]) private func aSealedRunIsNeverTakenOverFromARef(_ reason: Reason) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        let run = try await fixture.store(.quarantined) { $0.quarantineReason = reason }
        try await fixture.git(["update-ref", Executor.backupRef(run.runID), fixture.base])
        try await fixture.start(); try await fixture.settle()
        #expect(executor.backedUpRunIDs == [run.runID] && !executor.canLaunchManually(run))
        #expect(await failure { _ = try await executor.launchManuallyFullAccess(run.runID) } == .unavailable)
        #expect(await failure { _ = try await executor.fixAndMergeWithAgent(run.runID) } == .unavailable)
        #expect(fixture.model.state.chats.isEmpty)
        await fixture.finish()
    }

    // MARK: The worker without network

    @Test(arguments: [nil, false, true]) func theProjectPicksTheRoleOfItsWorkers(isOffline: Bool?) async throws {
        let fixture = try await Fixture(), role = isOffline == true ? AgentRoleID.autonomyBacklogWorkerOffline : AgentRoleID.autonomyBacklogWorker
        #expect(!Project(path: "/tmp/x").usesOfflineBacklogWorker)
        fixture.model.state.projects[0].allowOfflineBacklogWorker = isOffline
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(run.workerRoleID == role && run.chatID.flatMap(fixture.model.chat)?.roleID == role)
        var repair = run
        repair.runSource = .incident(incidentID: UUID(), severity: .p1)
        #expect(Executor.workerRole(repair, project: fixture.project) == AgentRoleID.autonomyFixWorker)
        await fixture.finish()
    }

    @Test func onlyARefusalOfTheNetworkCounts() {
        func row(_ capability: AgentCapabilityRecord.Capability, _ decision: AgentCapabilityRecord.Decision, _ reason: String?) -> CapabilityDecision {
            .init(chatID: "c", runID: nil, projectID: nil, roleID: "r", agent: "claude", record: .init(tool: "t", capability: capability, target: nil, decision: decision, reason: reason), audit: false)
        }
        for reason in [nil, "network", "externalBoundary", "nono"] { #expect(Executor.isNetworkDenial(row(.network, .denied, reason)), "\(reason ?? "-")") }
        #expect(Executor.isNetworkDenial(row(.shell, .hookDenied, "network")))
        for other in [row(.network, .used, nil), row(.network, .allowed, "network"), row(.network, .denied, "user"), row(.shell, .denied, "externalBoundary"), row(.shell, .denied, nil)] {
            #expect(!Executor.isNetworkDenial(other))
        }
    }

    enum Breakdown: CaseIterable { case turn, noChanges, tests, environment }
    @Test(arguments: Breakdown.allCases) func aFailedOfflineRunThatNeededTheNetworkWaitsForTheUser(_ breakdown: Breakdown) async throws {
        let fixture = try await Fixture(["Fix", "Two"]), executor = fixture.executor, model = fixture.model
        model.state.projects[0].allowOfflineBacklogWorker = true; model.state.projects[0].autonomyVerifyCommand = "make test"
        fixture.verification.onCheck = { check throws(AutonomyVerificationFailure) in
            if breakdown == .environment { throw .environmentFailure(status: 134, log: "fatal: no network") }
            if check.tree != nil { throw .testsFailed(log: "error: no network") }
        }
        let first = try await fixture.confirm()
        fixture.work = { [weak fixture] run in
            try await fixture?.refuseNetwork(run)
            if breakdown == .turn { return .failed("turn_failed") }
            if breakdown != .noChanges { try fixture?.edit(run, run.itemKey == first.itemKey ? "A.swift" : "B.swift") }
            return .finished
        }
        try await fixture.start()
        try await fixture.reach(.quarantined)
        // The second failure of the same kind would pause the queue if it counted for the environment.
        try await fixture.confirm("Two", files: ["B.swift"])
        executor.reconcile()
        try await fixture.eventually { executor.runs.count { $0.state == .quarantined } == 2 }
        try await fixture.settle()
        #expect(executor.runs.allSatisfy { $0.quarantineReason == .needsNetwork } && fixture.worked.count == 2 && executor.blockers.isEmpty)
        #expect(try await fixture.ledger.overviewEvent(episodeKey: Executor.environmentPauseEpisode(fixture.project.id)) == nil)
        #expect(try await fixture.reasons().count { $0 == AgentCapabilityRecord.Reason.autonomyBacklogExecNeedsNetwork } == 2)
        for run in executor.runs {
            let event = try #require(try await fixture.ledger.overviewEvent(episodeKey: Executor.needsNetworkEpisode(run.runID)))
            #expect(event.isOpen && event.kind == .userDecision && event.tone == .warning && event.occurrences == 1 && event.projectID == run.projectID)
        }
        let discarded = try #require(executor.runs.first).runID
        try await executor.discardRun(discarded)
        try await fixture.eventually { try await fixture.ledger.overviewEvent(episodeKey: Executor.needsNetworkEpisode(discarded))?.isOpen == false }
        await fixture.finish()
    }

    @Test func aStandardRunIsNeverStoppedForTheNetwork() async throws {
        let fixture = try await Fixture()
        fixture.work = { [weak fixture] run in try await fixture?.refuseNetwork(run); return .failed("turn_failed") }
        try await fixture.confirm()
        try await fixture.start()
        #expect(try await fixture.reach(.quarantined).quarantineReason == .attemptsSpent && fixture.worked.count == 2)
        await fixture.finish()
    }

    @Test func aSuccessfulOfflineRunIsNeverStoppedForTheNetwork() async throws {
        let fixture = try await Fixture()
        fixture.model.state.projects[0].allowOfflineBacklogWorker = true; fixture.model.state.projects[0].autonomyVerifyCommand = "make test"
        fixture.work = { [weak fixture] run in try await fixture?.refuseNetwork(run); try fixture?.edit(run); return .finished }
        try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.branchReady)
        #expect(run.quarantineReason == nil && run.workerRoleID == AgentRoleID.autonomyBacklogWorkerOffline)
        #expect(try await !fixture.reasons().contains(AgentCapabilityRecord.Reason.autonomyBacklogExecNeedsNetwork))
        #expect(try await fixture.ledger.overviewEvent(episodeKey: Executor.needsNetworkEpisode(run.runID)) == nil)
        await fixture.finish()
    }

    @Test func theUserStartsAnItemThatNeedsTheNetworkWithTheStandardRole() async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        fixture.model.state.projects[0].allowOfflineBacklogWorker = true
        fixture.work = { [weak fixture] run in
            if run.workerRoleID == AgentRoleID.autonomyBacklogWorkerOffline { try await fixture?.refuseNetwork(run); return .failed("turn_failed") }
            try fixture?.edit(run)
            return .finished
        }
        try await fixture.confirm()
        try await fixture.start()
        let stopped = try await fixture.reach(.quarantined)
        #expect(stopped.quarantineReason == .needsNetwork)
        try await executor.launchNeedsNetworkWithStandardRole(stopped.runID)
        let run = try await fixture.reach(.branchReadyUnverified)
        #expect(run.runID != stopped.runID && run.useStandardRoleOverride == true && run.workerRoleID == AgentRoleID.autonomyBacklogWorker && fixture.worked.count == 2)
        #expect(run.chatID.flatMap(fixture.model.chat)?.roleID == AgentRoleID.autonomyBacklogWorker)
        #expect(try await fixture.ledger.overviewEvent(episodeKey: Executor.needsNetworkEpisode(stopped.runID))?.isOpen == false)
        #expect(await failure { try await executor.launchNeedsNetworkWithStandardRole(run.runID) } == .unavailable)
        await fixture.finish()
    }

    // MARK: A broken verification environment

    @Test(arguments: [true, false]) func theSameEnvironmentFailureTwiceStopsTheQueue(isSame: Bool) async throws {
        let fixture = try await Fixture(["Fix", "Two", "Three"]), executor = fixture.executor, model = fixture.model, verification = fixture.verification
        model.state.projects[0].autonomyVerifyCommand = "make test"
        verification.onCheck = { _ throws(AutonomyVerificationFailure) in
            throw .environmentFailure(status: 134, log: isSame || verification.checks.count == 1 ? "fatal: sandbox is gone" : "fatal: disk is gone")
        }
        let first = try await fixture.confirm()
        let files = [first.itemKey: "A.swift", try #require(try await fixture.list().items.first { $0.title == "Two" }).itemKey: "B.swift"]
        fixture.work = { [weak fixture] run in try fixture?.edit(run, files[run.itemKey] ?? "C.swift"); return .finished }
        try await fixture.start()
        #expect(try await fixture.reach(.quarantined).quarantineReason == .verificationEnvironmentFailed)
        #expect(executor.blockers.isEmpty)

        let second = try await fixture.confirm("Two", files: ["B.swift"]), key = Executor.environmentPauseEpisode(fixture.project.id)
        executor.reconcile()
        func run(_ row: AutonomyBacklogWorkItem) -> Run? { executor.runs.first { $0.itemKey == row.itemKey } }
        guard isSame else {
            try await fixture.eventually { run(second)?.state == .quarantined }
            try await fixture.settle()
            #expect(executor.blockers.isEmpty)
            #expect(try await fixture.ledger.overviewEvent(episodeKey: key) == nil)
            return await fixture.finish()
        }
        try await fixture.eventually { executor.blockers[fixture.project.id] == [.verificationEnvironmentPaused] }
        let third = try await fixture.confirm("Three", files: ["C.swift"])
        for _ in 0..<2 { try await fixture.look() }
        let held = try #require(run(second))
        #expect(held.state == .queuedForVerify && run(third) == nil && fixture.worked.count == 2 && verification.checks.count == 2)
        #expect(try await fixture.ledger.backlogAttemptCount(held) == 1)
        let event = try #require(try await fixture.ledger.overviewEvent(episodeKey: key))
        #expect(event.needsAttention && event.kind == .batchFailure && event.occurrences == 1 && model.overviewAutonomyDecisions.count { $0.episodeKey == key } == 1)

        verification.onCheck = { _ in }
        model.resolveAutonomyOverviewEvent(event)
        try await fixture.eventually { run(second)?.state == .branchReady && run(third)?.state == .branchReady }
        try await fixture.settle()
        #expect(executor.blockers.isEmpty && fixture.worked.count == 3)
        await fixture.finish()
    }

    @Test func autoReconcileNeverClearsRunningRunWhileInProgress() async throws {
        let fixture = try await Fixture(["RunningItem"]), executor = fixture.executor, gate = Gate()
        try await fixture.confirm("RunningItem")
        fixture.work = { _ in await gate.pass(); return .finished }
        try await fixture.start()
        try await fixture.eventually { executor.runs.first?.state == .running }
        let running = try #require(executor.runs.first)
        #expect(!Executor.isAutoReconcilable(running.state))
        // Trigger a look while running — run stays active.
        executor.reconcile()
        try await Task.sleep(for: .milliseconds(50))
        #expect(executor.run(running.runID)?.state == .running)
        gate.isOpen = true
        await fixture.finish()
    }

    @Test func whatTheIntegratorMadeOfARunIsCheckedAgain() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, model = fixture.model, project = fixture.project
        executor.hostProjectID = { project.id }
        model.state.projects[0].autonomyMode = .fullCycle
        let list = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../" + AutonomyProtectedPaths.repositoryPath).standardizedFileURL
        executor.protectedPaths = { try AutonomyProtectedPaths(url: list) }
        let id = UUID(), tree = try await AutonomyGit.text(["rev-parse", "HEAD^{tree}"], in: project.path)
        let run = try await fixture.store(.branchReady) { $0.poolEntryID = id; $0.candidateTree = tree; $0.deliveryMode = .fullCycle; $0.userApprovedYellowDelivery = true }
        let entry = BatchPoolEntry(entryID: id, projectID: project.id, ownerID: SlotOwnerID.backlog(run.runID), sourceKind: .backlogAuto, pinnedHeadSHA: fixture.base, baseSHA: fixture.base,
                                   title: "T", needsManualLive: false, status: .conflict, detail: BatchPoolEntry.awaitsIntegratorDetail)
        #expect(try await fixture.ledger.parkBatchPoolEntry(entry) == .parked(entry, superseded: []))
        // The run stays in the pool while the integrator works, also over a restart.
        try await fixture.start()
        await executor.followPoolEntry(entry)
        #expect(executor.run(run.runID)?.poolEntryID == id && executor.run(run.runID)?.state == .branchReady)
        let other = BatchPoolEntry(projectID: project.id, ownerID: entry.ownerID, sourceKind: .backlogAuto, pinnedHeadSHA: fixture.base, baseSHA: fixture.base, title: "T", needsManualLive: false)
        #expect(await executor.refusalOfIntegration(other, tree: tree, base: fixture.base) == "run_changed")
        await executor.recheckIntegrated(entry, tree: tree, base: fixture.base)
        let checked = try #require(executor.run(run.runID))
        #expect(checked.poolEntryID == nil && checked.candidateTree == tree && checked.userApprovedYellowDelivery == nil && checked.state != .branchReady)
        await fixture.finish()
    }

    @Test func fixAndMergeWithAgentLaunchesInMainCheckoutImportsBranchAndAttachesRestartTool() async throws {
        let fixture = try await Fixture(["Web: show Mac account limits for all models"]), executor = fixture.executor, model = fixture.model
        let run = try await fixture.store(.quarantined, title: "Web: show Mac account limits for all models", clone: true) {
            $0.quarantineReason = .diffTooLargeForAutoPublish
            $0.branch = "switchboard/backlog-92556ca7"
            $0.chatID = "6FF12DA1-3E79-4DD8-8ABC-E77574D1FBFF"
            $0.lastFailureDetail = "Diff exceeded 64 KiB auto-publish cap"
            $0.actualChangedFiles = ["Web/src/App.tsx", "Sources/AppUI/AccountLimitsView.swift"]
        }
        let clone = try #require(run.clonePath)
        try fixture.write("A.swift", "let value = 42\n", in: clone)
        let commitSHA = try await fixture.commit("implement web account limits", in: clone)
        // Place a fake host app bundle inside the main project checkout so `app_log` and `request_app_restart` attach only there.
        let bundle = URL(fileURLWithPath: fixture.project.path).appendingPathComponent(".build/Switchboard.app")
        let executable = bundle.appendingPathComponent("Contents/MacOS/Switchboard")
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
        model.hostBundle = (bundle, executable)
        let fakeScript = URL(fileURLWithPath: fixture.project.path).appendingPathComponent("fake-chat-dir.py")
        try Data("#!/usr/bin/env python3\n".utf8).write(to: fakeScript)
        try await fixture.start()
        // Explicit user click still launches Fix & Merge even when background coordinator autonomy is off.
        model.setCoordinatorAutonomyEnabled(false)

        let chat = try #require(try await executor.fixAndMergeWithAgent(run.runID))
        #expect(chat.worktree == nil)
        #expect(model.workingDirectory(forChat: chat.id) == fixture.project.path)
        #expect(chat.inheritsProjectAccess == true)
        // The user's own chat with the rights of the project, never the narrowed integrator of the release pool.
        #expect(!chat.isBatchIntegrator && chat.roleID == nil && chat.resolvedRole(in: fixture.project, catalog: model.roleCatalog).id == AgentRoleID.developer)
        #expect(model.chatID == chat.id)
        #expect(try await fixture.ledger.backlogRun(run.runID)?.handedOffChatID == chat.id && executor.runs.isEmpty)
        #expect(executor.actionErrors[run.runID] == nil)

        // The quarantined run's changes are imported onto the local branch in the main repository without disturbing main's HEAD.
        let importedFile = try await AutonomyGit.text(["show", "refs/heads/switchboard/backlog-92556ca7:A.swift"], in: fixture.project.path)
        #expect(importedFile == "let value = 42")
        let importedCommit = try await AutonomyGit.text(["rev-parse", "refs/heads/switchboard/backlog-92556ca7"], in: fixture.project.path)

        // Because the chat runs in the main project checkout, `app_log` and `request_app_restart` are attached (no `--no-restart`).
        let directoryArgs = try #require(model.chatDirectoryArguments(for: chat.id, script: fakeScript))
        let capabilities = ChatDirectory.Capabilities.from(serverArguments: directoryArgs)
        #expect(capabilities.hostLog && capabilities.hostRestart)
        #expect(directoryArgs.contains(ChatDirectory.Flag.hostApp))
        #expect(!directoryArgs.contains(ChatDirectory.Flag.noRestart))

        let submitted = await fixture.agent.submitted.map(\.prompt)
        #expect(submitted.count == 1)
        let prompt = try #require(submitted.first)
        #expect(prompt.contains("Web: show Mac account limits for all models"))
        #expect(prompt.contains("Imported branch (in this main repository): switchboard/backlog-92556ca7"))
        #expect(prompt.contains(importedCommit))
        #expect(prompt.contains(clone))
        #expect(prompt.contains(commitSHA))
        #expect(prompt.contains("diffTooLargeForAutoPublish"))
        #expect(prompt.contains("switchboard-chat:6FF12DA1-3E79-4DD8-8ABC-E77574D1FBFF"))
        #expect(prompt.contains("Diff exceeded 64 KiB auto-publish cap"))
        #expect(prompt.contains("Next steps:"))

        try await fixture.eventually {
            await model.uiActionLedger.flush()
            let events = (try? await model.uiActionLedger.recent(days: 1)) ?? []
            return events.contains { $0.elementID == UIElementID.autonomyRunFixMerge && $0.targetID == run.runID.uuidString && $0.outcome == "launched" }
        }
        await fixture.finish()
    }

    @Test func fixAndMergeWithAgentFromWebAvoidsCheckedOutBranchCollisionAndKeepsActiveMacChat() async throws {
        let fixture = try await Fixture(["Web fix-merge collision"]), executor = fixture.executor, model = fixture.model
        let run = try await fixture.store(.quarantined, title: "Web fix-merge collision", clone: true) {
            $0.quarantineReason = .testsFailed
            $0.branch = "main"
        }
        let clone = try #require(run.clonePath)
        try fixture.write("B.swift", "let b = 7\n", in: clone)
        _ = try await fixture.commit("unmerged fix", in: clone)
        try await fixture.start()
        let previousChatID = model.chatID

        // Web calls `fixAndMergeWithAgent(id, openChat: false)` and must launch in main checkout without touching checked-out `main`.
        let chat = try #require(try await executor.fixAndMergeWithAgent(run.runID, openChat: false))
        #expect(chat.worktree == nil)
        #expect(model.workingDirectory(forChat: chat.id) == fixture.project.path)
        #expect(model.chatID == previousChatID)
        let expectedBranch = "main-fix-\(run.runID.uuidString.prefix(6).lowercased())"
        let importedFile = try await AutonomyGit.text(["show", "refs/heads/\(expectedBranch):B.swift"], in: fixture.project.path)
        #expect(importedFile == "let b = 7")
        let prompt = try #require(await fixture.agent.submitted.first?.prompt)
        #expect(prompt.contains("Imported branch (in this main repository): \(expectedBranch)"))
        await fixture.finish()
    }

    @Test(arguments: [State.quarantined, .branchReady]) private func aTakeoverWorksInAWarmSlot(_ state: State) async throws {
        let fixture = try await Fixture(), executor = fixture.executor, model = fixture.model
        model.warmSlotStateRoot = fixture.root.appendingPathComponent("slots"); model.warmSlotFreeDiskGB = { _ in 500 }
        let script = fixture.repository.appendingPathComponent("scripts/verify-project.py")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#\n".utf8).write(to: script)
        try await fixture.commit("queue")
        let run = try await fixture.store(state, clone: true) { if state == .quarantined { $0.quarantineReason = .testsFailed } }
        try fixture.edit(run)
        try await fixture.start(); try await fixture.settle()
        let shown = model.chatID, chat = try await executor.takeOverIntoSlot(run.runID, openChat: false)
        let slot = try #require(chat.worktree)
        #expect(slot.poolOwnerID == SlotOwnerID.chat(chat.id) && slot.branchSettled == true && slot.path != run.clonePath && model.chatID == shown)
        #expect(try String(contentsOfFile: slot.path + "/A.swift", encoding: .utf8).contains("let value = 2"))
        #expect(model.draft(chatID: chat.id).contains(slot.path))
        #expect(FileManager.default.fileExists(atPath: try #require(run.clonePath)))
        #expect(await fixture.agent.submitted.isEmpty)
        let handedOff = try #require(try await fixture.ledger.backlogRun(run.runID))
        #expect(handedOff.state == .handedOffToUser && handedOff.handedOffChatID == chat.id && executor.runs.isEmpty)
        await fixture.finish()
    }

    /// Both ways leave the work where it is: the user writes in the chat, or takes the run without a message.
    @Test(arguments: [State.quarantined, .branchReady, .branchReadyUnverified, .installedUnpublished, .cancelled], [false, true])
    private func aStoppedRunIsHandedOffWithItsChatAndCheckout(_ state: State, isMessage: Bool) async throws {
        let fixture = try await Fixture(), executor = fixture.executor, model = fixture.model
        let run = try await fixture.store(state, clone: true) { $0.chatID = "worker"; if state == .quarantined { $0.quarantineReason = .testsFailed } }
        let clone = try #require(run.clonePath)
        var chat = Chat(session: AgentSessionReference(connection: fixture.connection, nativeID: "worker"), projectID: fixture.project.id, title: "worker", model: "")
        chat.id = "worker"; chat.autonomyBacklogItemKey = run.itemKey; chat.worktree = ChatWorktree(path: clone, branch: run.branch, existing: true)
        model.state.chats.append(chat)
        // Only the handover is under test, not what the schedule does with the run.
        await executor.loadRuns()
        if isMessage { model.noteUserJoined("worker") } else { try await executor.releaseRunToUser(run.runID) }
        try await fixture.eventually { executor.runs.isEmpty }
        let handedOff = try #require(try await fixture.ledger.backlogRun(run.runID))
        #expect(handedOff.state == .handedOffToUser && handedOff.handedOffChatID == "worker" && handedOff.clonePath == clone)
        #expect(FileManager.default.fileExists(atPath: clone) && !model.isArchived("worker") && model.chat("worker")?.userJoined == true)
        #expect(try await fixture.ledger.handedOffClonePaths() == [clone])
        await fixture.finish()
    }

    /// The worker's chat ends with its checkout; the user's chats in it stay and say that the folder is gone.
    @Test func deletingACheckoutLeavesNoLiveChatInIt() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, model = fixture.model
        let run = try await fixture.store(.quarantined, clone: true) { $0.quarantineReason = .testsFailed; $0.chatID = "worker" }
        let clone = try #require(run.clonePath)
        for id in ["worker", "joined", "own"] {
            var chat = Chat(session: AgentSessionReference(connection: fixture.connection, nativeID: id), projectID: fixture.project.id, title: id, model: "")
            chat.id = id; chat.worktree = ChatWorktree(path: clone + "/", branch: run.branch, existing: true)
            if id != "own" { chat.autonomyBacklogItemKey = run.itemKey }
            if id == "joined" { chat.userJoined = true }
            model.state.chats.append(chat)
        }
        try await fixture.start()
        // The engine does not confirm; the checkout goes anyway.
        await fixture.agent.setArchive { _ in .unavailable }
        try await executor.discardRun(run.runID)
        #expect(!FileManager.default.fileExists(atPath: clone) && model.isArchived("worker"))
        for id in ["joined", "own"] { #expect(!model.isArchived(id) && model.chat(id)?.isWorktreeMissing == true, "\(id)") }
        await fixture.finish()
    }

    @Test func fixAndMergeWithAgentSurfacesExplicitErrorAndLogsUIActionWhenBlocked() async throws {
        let fixture = try await Fixture(["BlockedItem"]), executor = fixture.executor, model = fixture.model
        let run = try await fixture.store(.quarantined, title: "BlockedItem", clone: true) {
            $0.quarantineReason = .diffTooLargeForAutoPublish
            $0.branch = "switchboard/backlog-blocked"
        }
        let clone = try #require(run.clonePath)
        // Tamper with git config so takeover must refuse and surface an explicit error instead of failing silently.
        try Data("[core]\n\tfsmonitor = /bin/true\n".utf8).write(to: URL(fileURLWithPath: clone).appendingPathComponent(".git/config"))
        try await fixture.start()

        #expect(await failure { _ = try await executor.fixAndMergeWithAgent(run.runID) } == .protectedFiles)
        #expect(executor.actionErrors[run.runID] == Failure.protectedFiles.localizedDescription)
        #expect(await fixture.agent.submitted.isEmpty)

        try await fixture.eventually {
            await model.uiActionLedger.flush()
            let events = (try? await model.uiActionLedger.recent(days: 1)) ?? []
            return events.contains { $0.elementID == UIElementID.autonomyRunFixMerge && $0.targetID == run.runID.uuidString && $0.outcome == "error" }
        }
        await fixture.finish()
    }

    @Test func launchManuallyFullAccessPrefillsComposerWithFullContextAndLogsUIAction() async throws {
        let fixture = try await Fixture(["Web: show Mac account limits for all models"]), executor = fixture.executor, model = fixture.model
        let run = try await fixture.store(.quarantined, title: "Web: show Mac account limits for all models", clone: true) {
            $0.quarantineReason = .diffTooLargeForAutoPublish
            $0.branch = "switchboard/backlog-92556ca7"
            $0.chatID = "6FF12DA1-3E79-4DD8-8ABC-E77574D1FBFF"
            $0.evaluationSummary = "Needs manual review due to size"
            $0.actualChangedFiles = ["Web/src/App.tsx"]
        }
        let clone = try #require(run.clonePath)
        try fixture.write("A.swift", "let value = 99\n", in: clone)
        let commitSHA = try await fixture.commit("manual takeover commit", in: clone)
        try await fixture.start()

        let chat = try await executor.launchManuallyFullAccess(run.runID)
        // Without a verification queue there is no warm slot, so the chat works in the project folder.
        #expect(chat.worktree == nil && FileManager.default.fileExists(atPath: clone))
        #expect(try await fixture.git(["show", "refs/heads/switchboard/backlog-92556ca7:A.swift"]) == "let value = 99")
        #expect(chat.inheritsProjectAccess == true)
        #expect(model.chatID == chat.id)
        #expect(model.composerFocusRequest != nil)
        #expect(await fixture.agent.submitted.isEmpty)

        let draft = model.draft(chatID: chat.id)
        #expect(draft == model.composer.text)
        #expect(draft.contains("Web: show Mac account limits for all models"))
        #expect(draft.contains("switchboard/backlog-92556ca7"))
        #expect(draft.contains(clone))
        #expect(draft.contains(commitSHA))
        #expect(draft.contains("diffTooLargeForAutoPublish"))
        #expect(draft.contains("Needs manual review due to size"))
        #expect(draft.contains("Next steps:"))

        try await fixture.eventually {
            await model.uiActionLedger.flush()
            let events = (try? await model.uiActionLedger.recent(days: 1)) ?? []
            return events.contains { $0.elementID == UIElementID.autonomyRunLaunchManual && $0.targetID == run.runID.uuidString && $0.outcome == "launched" }
        }
        await fixture.finish()
    }

    @Test func quarantinedRunPromptCoversReasonsAndModes() {
        var run = Run(itemKey: "k", projectID: UUID(), contentHash: "h", state: .quarantined, baseBranch: "main", baseSHA: "1234567890abcdef", createdAt: Date())
        run.branch = "switchboard/backlog-92556ca7"
        run.quarantineReason = .diffTooLargeForAutoPublish
        run.chatID = "6FF12DA1-3E79-4DD8-8ABC-E77574D1FBFF"

        let fixPrompt = Executor.quarantinedRunPrompt(run: run, title: "Web limits", projectName: "switchboard", clonePath: "/tmp/wt",
                                                      headSHA: "65e8076abcdef", isSwitchboard: true, mode: .fixAndMerge,
                                                      importedBranch: "switchboard/backlog-92556ca7", importedCommitSHA: "abcdef123456")
        #expect(fixPrompt.contains("Fix, verify, and merge"))
        #expect(fixPrompt.contains("Imported branch (in this main repository): switchboard/backlog-92556ca7"))
        #expect(fixPrompt.contains("abcdef123456"))
        #expect(fixPrompt.contains("65e8076abcdef"))
        #expect(fixPrompt.contains("diffTooLargeForAutoPublish"))
        #expect(fixPrompt.contains("verification workflow"))
        #expect(fixPrompt.contains("request_app_restart"))

        run.quarantineReason = .mergeConflict
        let manualPrompt = Executor.quarantinedRunPrompt(run: run, title: "Web limits", projectName: "shop", clonePath: "/tmp/wt",
                                                         headSHA: "65e8076abcdef", isSwitchboard: false, mode: .manualFullAccess,
                                                         importedBranch: "b", importedCommitSHA: "c", worktreePath: "/tmp/slot-0")
        #expect(manualPrompt.contains("manually with full project access"))
        #expect(manualPrompt.contains("- Worktree path: /tmp/slot-0") && manualPrompt.contains("`park_branch`"))
        #expect(manualPrompt.contains("mergeConflict"))
        #expect(manualPrompt.contains("Rebase or merge against the latest `main`"))
        #expect(!manualPrompt.contains("call `request_app_restart`"))
        #expect(fixPrompt.contains("close the backlog item") && manualPrompt.contains("close the backlog item"))

        run.runSource = .incident(incidentID: UUID(), severity: .p1)
        for isSwitchboard in [true, false] {
            for mode in [Executor.TakeoverMode.fixAndMerge, .manualFullAccess] {
                let prompt = Executor.quarantinedRunPrompt(run: run, title: "Repair", projectName: "p", clonePath: "/tmp/wt", headSHA: nil, isSwitchboard: isSwitchboard, mode: mode,
                                                           importedBranch: "b", importedCommitSHA: "c")
                #expect(prompt.contains("incident repair") && prompt.contains("- Incident: Repair") && prompt.contains("confirm that the incident no longer occurs"))
                #expect(!prompt.contains("backlog item") && !prompt.contains("backlog run"))
            }
        }
    }

    @Test func priorityQueuedPlanInCapacityWaitClaimsFreedSlotAheadOfBacklogExecutor() async throws {
        let titles = ["One", "Two", "Three"], files = ["A.swift", "B.swift", "C.swift"]
        let fixture = try await Fixture(titles), model = fixture.model, executor = fixture.executor
        let gateOne = Gate(), gateTwo = Gate()
        var now = Date()
        model.coordinatorAutomation.clock = { now }
        model.state.maxConcurrentAutonomousWorkers = 2

        var fileOfItem: [String: String] = [:], keyOfTitle: [String: String] = [:]
        for (title, file) in zip(titles, files) {
            let item = try await fixture.confirm(title, files: [file])
            fileOfItem[item.itemKey] = file
            keyOfTitle[title] = item.itemKey
        }
        fixture.work = { [weak fixture] run in
            if run.itemKey == keyOfTitle["One"] { await gateOne.pass() }
            if run.itemKey == keyOfTitle["Two"] { await gateTwo.pass() }
            try fixture?.edit(run, try #require(fileOfItem[run.itemKey]), "let value = 2\n")
            return .finished
        }
        try await fixture.start()
        try await fixture.eventually { fixture.worked.count == 2 }
        #expect(model.autonomousSlotsInUse() == 2)

        // Enqueue a priority plan whose predecessor chat has already finished, while both slots are full.
        let predecessor = Chat(session: .init(connection: fixture.connection, nativeID: "pred"), projectID: fixture.project.id, title: "Done", model: "")
        var doneChat = predecessor
        doneChat.id = "pred-chat"
        doneChat.lastTurnOutcome = .completed
        doneChat.updated = now.addingTimeInterval(-AutonomyPlanQueueReconciler.chatQuiescence - 60)
        model.state.chats.append(doneChat)

        let step = HandoffPlanStep(title: "Priority step", targetProjectID: fixture.project.id, targetProjectName: fixture.project.name, prompt: "Do priority work", status: .staged)
        let plan = HandoffPlan(sourceChatID: doneChat.id, title: "Priority Plan", steps: [step])
        let planID = plan.id.lowercased(), stepID = step.id.lowercased()
        try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
        let proposal = HandoffProposal(id: HandoffPlan.deterministicProposalID(planID: planID, stepID: stepID), sourceChatID: doneChat.id,
                                       targetProjectID: fixture.project.id, targetProjectName: fixture.project.name, title: step.title, prompt: step.prompt,
                                       planID: plan.id, stepID: step.id, stepPosition: 1, totalSteps: 1)
        try FileManager.default.createDirectory(at: model.handoffProposalDirectory, withIntermediateDirectories: true)
        try HandoffProposalInbox.write(proposal, directory: model.handoffProposalDirectory)
        await model.refreshHandoffProposalsAsync()
        await model.refreshHandoffPlansAsync()
        let role = try #require(model.roleCatalog.role(AgentRoleID.developer))
        let digest = HandoffPlanAutoAdvance.stepDigest(for: step, agent: fixture.connection, roleID: role.id, effectiveRoleID: role.id, model: nil, effort: nil)
        let approved = HandoffPlanApprovedStep(agent: fixture.connection, roleID: role.id, effectiveRoleID: role.id, model: nil, effort: nil,
                                               roleProfileDigest: HandoffPlanAutoAdvance.roleProfileDigest(for: role), digest: digest)
        model.mutateHandoffPlanControl(for: planID) {
            $0.autoAdvanceEnabled = true
            $0.coordinatorManagedAutoAdvance = true
            $0.planImmutableDigest = HandoffPlanAutoAdvance.planImmutableDigest(for: plan)
            $0.approvedSteps[stepID] = approved
            $0.queueState = .waiting
            $0.queuedAfterChatID = doneChat.id
            $0.queuedForProjectID = fixture.project.id
            $0.queuedAt = now
            $0.userPriority = true
            $0.pausedReason = .queuedWaiting
        }

        model.planQueue.settleDelay = .zero
        model.planQueue.safetyInterval = .seconds(3600)
        model.planQueue.start()
        try await fixture.eventually { model.planQueue.isReady }
        model.planQueue.reconcile()
        await model.planQueue.settled()
        #expect(model.handoffPlanControl(for: planID).pausedReason == .queuedCapacityWait)

        // Wait longer than slotReservation (90s) while all slots remain occupied by backlog runs.
        now = now.addingTimeInterval(AutonomyPlanQueueReconciler.slotReservation + 90)
        executor.reconcile()
        try await Task.sleep(for: .milliseconds(50))
        #expect(fixture.worked.count == 2)

        // Free one slot: the priority queued plan must claim it ahead of backlog item "Three".
        gateOne.isOpen = true
        try await fixture.eventually { model.handoffPlanControl(for: planID).stepChatIDs[stepID] != nil }
        #expect(!fixture.worked.contains { $0.itemKey == keyOfTitle["Three"] })
        #expect(model.handoffPlanControl(for: planID).queueState == nil)

        gateTwo.isOpen = true
        await fixture.finish()
    }

    // MARK: Three zones

    @Test(arguments: [false, true]) func aPredictedRedFileEndsTheItemQuietlyBeforeAnyTurn(isAutoReady: Bool) async throws {
        let fixture = try await Fixture(tag: isAutoReady ? "raw" : "ready")
        try await fixture.useZones()
        if isAutoReady {
            fixture.model.state.backlogAutoReadyLightEnabled = true
            fixture.model.state.autoReadyLightEnabledAt = Date().addingTimeInterval(-60)
        }
        var row = try await fixture.confirm(files: ["Yellow.swift", "./Red.swift"], by: isAutoReady ? .groomerReadyLight : .userUI)
        row.groomedAt = Date()
        try await fixture.ledger.upsertBacklogWorkItem(row)
        try await fixture.start()
        let run = try await fixture.reach(.quarantined)
        #expect(run.quarantineReason == .protectedPathsPredicted && run.redProtectedFiles == ["Red.swift"] && run.clonePath == nil && fixture.worked.isEmpty)
        #expect(try await fixture.ledger.backlogRun(run.runID)?.redProtectedFiles == ["Red.swift"] && run.isAutoReadyLight == (isAutoReady ? true : nil))
        #expect(try await fixture.ledger.backlogAttemptCount(run) == 0)
        #expect(try await fixture.ledger.recentOverviewEvents().isEmpty)
        await fixture.finish()
    }

    /// What a turn changes beside its own work.
    enum Slip: Sendable { case red, changelog, none }
    struct Slips: Sendable { let turns: [Slip], attempts: Int, retries: Int, reason: AutonomyBacklogQuarantineReason? }

    @Test(arguments: [
        Slips(turns: [.none], attempts: 1, retries: 0, reason: nil),
        Slips(turns: [.red, .none], attempts: 1, retries: 1, reason: nil),
        Slips(turns: [.red, .changelog, .none], attempts: 2, retries: 2, reason: nil),
        Slips(turns: [.changelog, .red, .none], attempts: 2, retries: 2, reason: nil),
        Slips(turns: [.red, .red], attempts: 1, retries: 1, reason: .protectedPathViolation),
        Slips(turns: [.changelog, .red, .changelog], attempts: 2, retries: 2, reason: .directChangelogEdit),
    ]) func redFilesGoBackToTheWorkerOnce(_ slips: Slips) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        try await fixture.useZones()
        try await fixture.confirm()
        fixture.work = { [weak fixture] run in
            guard let fixture else { return .uncertain }
            try fixture.editTested(run, "A.swift")
            switch slips.turns[fixture.worked.count - 1] {
            case .red: try fixture.edit(run, "Red.swift")
            case .changelog: try fixture.edit(run, "CHANGELOG.md")
            case .none: break
            }
            return .finished
        }
        try await fixture.start()
        let run = try await fixture.reach(slips.reason == nil ? .branchReady : .quarantined)
        #expect(run.quarantineReason == slips.reason && fixture.worked.count == slips.turns.count && (run.epochRetries ?? 0) == slips.retries)
        #expect(try await fixture.ledger.backlogAttemptCount(run) == slips.attempts)
        #expect(try await fixture.ledger.recentOverviewEvents().isEmpty)
        #expect(run.redPathRetried == (slips.turns.contains(.red) ? true : nil) && run.redProtectedFiles == (slips.reason == .protectedPathViolation ? ["Red.swift"] : nil))
        #expect(try await fixture.reasons().contains("autonomyProtectedPathBlocked") == slips.turns.contains(.red))
        #expect(fixture.prompts.allSatisfy { $0.contains("`AGENTS.md`, `Red.swift`") && !$0.contains("Yellow*.swift") })
        for (index, slip) in slips.turns.dropLast().enumerated() where slip == .red { #expect(fixture.prompts[index + 1].contains("red_protected_path")) }
        if slips.reason == nil {
            #expect(run.actualChangedFiles == ["A.swift", "Tests/AppTests/ValueTests.swift"] && run.yellowProtectedFiles == nil)
        } else {
            // The user's retry is a new epoch with nothing used up.
            fixture.work = { [weak fixture] in try fixture?.editTested($0, "A.swift"); return .finished }
            try await executor.retryRun(run.runID)
            let next = try await fixture.reach(.branchReady)
            #expect(next.epoch == 1 && next.redPathRetried == nil && next.epochRetries == nil && next.redProtectedFiles == nil && next.yellowProtectedFiles == nil && next.userApprovedYellowDelivery == nil)
        }
        await fixture.finish()
    }

    @Test func waitingYellowBranchesHoldBackOnlyPredictedYellowWork() async throws {
        let old = (1...Executor.maximumUnreviewed).map { "Old \($0)" }
        let fixture = try await Fixture(old + ["Predicted", "Surprise", "Web"]), executor = fixture.executor
        try await fixture.useZones()
        for (index, title) in old.enumerated() {
            _ = try await fixture.store(.branchReady, title: title) { $0.actualChangedFiles = ["Yellow\(index).swift"]; $0.actualTouchedModules = []; $0.yellowProtectedFiles = ["Yellow\(index).swift"] }
        }
        let predicted = try await fixture.confirm("Predicted", files: ["YellowNew.swift"])
        let surprise = try await fixture.confirm("Surprise", files: ["C.swift"]), web = try await fixture.confirm("Web", files: ["Web/src/a.ts"])
        fixture.work = { [weak fixture] run in
            if run.itemKey == web.itemKey { try fixture?.edit(run, "Web/src/a.ts") } else { try fixture?.editTested(run, "C.swift", "Yellow.swift") }
            return .finished
        }
        try await fixture.start()
        func state(_ key: String) -> State? { executor.runs.first { $0.itemKey == key }?.state }
        try await fixture.eventually { state(surprise.itemKey) == .branchReady && [.branchReady, .branchReadyUnverified].contains(state(web.itemKey)) }
        try await fixture.look()
        let late = try #require(executor.runs.first { $0.itemKey == surprise.itemKey })
        #expect(late.yellowProtectedFiles == ["Yellow.swift"] && late.deliveryMode == .branchOnly && late.quarantineReason == nil)
        #expect(state(predicted.itemKey) == nil && fixture.worked.count == 2 && executor.blockers.isEmpty)
        #expect(executor.waiting.map(\.reason) == [.yellowBranchesWaitForUser] && executor.waiting.map(\.itemKey) == [predicted.itemKey])
        await fixture.finish()
    }

    // MARK: Repairs of incidents

    @Test(arguments: [false, true]) func aRepairThatNeedsTheUserFreesTheBacklogAndSaysSo(isRed: Bool) async throws {
        let fixture = try await Fixture(), executor = fixture.executor, incident = try await fixture.useRepairs()
        fixture.work = { [weak fixture] in try fixture?.editTested($0, isRed ? "Red.swift" : "Yellow.swift"); return .finished }
        #expect(fixture.model.autonomyDeployment.isSeriousRepairPending)
        try await fixture.start()
        for incident in fixture.model.autonomyIntake.incidents { executor.enqueueIncident(incident); executor.enqueueIncident(incident) }
        let run = try await fixture.reach(isRed ? .quarantined : .branchReady)
        #expect(executor.runs.count == 1 && fixture.worked.count == (isRed ? 2 : 1) && run.source.incidentID == incident)
        #expect(isRed ? run.quarantineReason == .protectedPathViolation && run.redPathRetried == true : run.deliveryMode == .branchOnly && run.yellowProtectedFiles == ["Yellow.swift"])
        #expect(fixture.prompts.allSatisfy { $0.contains("wrong value") && $0.contains("`AGENTS.md`, `Red.swift`") } && (!isRed || fixture.prompts[1].contains("red_protected_path")))
        #expect(!fixture.model.autonomyDeployment.isSeriousRepairPending)
        let key = Executor.repairEpisode(incident)
        try await fixture.eventually { try await fixture.ledger.incident(incident)?.state == .quarantined }
        try await fixture.eventually { try await fixture.ledger.overviewEvent(episodeKey: key) != nil }
        let event = try #require(try await fixture.ledger.overviewEvent(episodeKey: key))
        #expect(event.kind == .userDecision && event.tone == .critical && event.needsAttention && event.resolvedAt == nil && event.chatID == run.chatID)
        #expect(AutonomyDecisionItem.decisionItems(grooming: fixture.model.autonomyBacklogGrooming, intake: fixture.model.autonomyIntake, projectID: nil).allSatisfy { if case .incident = $0 { false } else { true } })

        if isRed {
            fixture.work = { [weak fixture] in try fixture?.editTested($0, "Yellow.swift"); return .finished }
            try await executor.retryRun(run.runID)
            let next = try await fixture.reach(.branchReady)
            #expect(next.epoch == 1 && next.source == run.source && fixture.worked.count == 3)
        }
        try await executor.discardRun(#require(executor.runs.first).runID)
        try await fixture.eventually { try await fixture.ledger.incident(incident)?.state == .ignored }
        try await fixture.eventually { try await fixture.ledger.overviewEvent(episodeKey: key)?.resolvedAt != nil }
        #expect(executor.runs.isEmpty)
        await fixture.finish()
    }

    @Test func aRedRepairGoesToTheCoordinatorAndItsIncidentStaysOpen() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, incident = try await fixture.useRepairs()
        fixture.work = { [weak fixture] in try fixture?.editTested($0, "Red.swift"); return .finished }
        try await fixture.start()
        let run = try await fixture.reach(.quarantined)
        #expect(run.source.incidentID == incident && run.quarantineReason == .protectedPathViolation && AutonomyBacklogRunsView.goesToCoordinator(run))
        try await fixture.eventually { try await fixture.ledger.incident(incident)?.state == .quarantined }
        try await executor.routeQuarantinedRunToCoordinator(run.runID)
        #expect(executor.runs.isEmpty && fixture.clones().isEmpty)
        #expect(try await fixture.ledger.backlogRun(run.runID)?.state == .superseded)
        try await fixture.look()
        #expect(try await fixture.ledger.incident(incident)?.state == .quarantined && executor.runs.isEmpty && fixture.worked.count == 2)
        await fixture.finish()
    }

    @Test func theUsersMessageTakesOverARepair() async throws {
        let fixture = try await Fixture(), model = fixture.model, gate = Gate(), incident = try await fixture.useRepairs()
        fixture.work = { [weak fixture] in try fixture?.editTested($0, "A.swift"); await gate.pass(); return .finished }
        try await fixture.start()
        try await fixture.eventually { fixture.worked.count == 1 }
        let chatID = try #require(fixture.executor.repairRun(incident)?.chatID)
        model.noteUserJoined(chatID)
        #expect(model.chat(chatID)?.userJoined == true)
        gate.isOpen = true
        #expect(try await fixture.reach(.quarantined).quarantineReason == .userTookOver)
        await fixture.finish()
    }

    /// Repaired like a serious one, but the backlog does not wait for it and nobody is called urgently.
    @Test func aMinorIncidentIsRepairedWithoutPriority() async throws {
        let fixture = try await Fixture(), incident = try await fixture.useRepairs(.p2), deployment = fixture.model.autonomyDeployment
        var wasPending = deployment.isSeriousRepairPending
        fixture.work = { [weak fixture] in
            wasPending = wasPending || deployment.isSeriousRepairPending
            try fixture?.editTested($0, "Yellow.swift")
            return .finished
        }
        try await fixture.start()
        let run = try await fixture.reach(.branchReady)
        #expect(run.source == .incident(incidentID: incident, severity: .p2) && fixture.worked.count == 1 && !wasPending && !deployment.isSeriousRepairPending)
        try await fixture.eventually { try await fixture.ledger.incident(incident)?.state == .quarantined }
        #expect(try await fixture.ledger.overviewEvent(episodeKey: Executor.repairEpisode(incident)) == nil)
        await fixture.finish()
    }

    @Test func anIncidentInShadowModeGetsNoRun() async throws {
        let fixture = try await Fixture(), incident = try await fixture.useRepairs()
        fixture.model.state.autonomySelfHealingMode = .shadow
        try await fixture.start()
        try await fixture.look()
        #expect(fixture.executor.runs.isEmpty && !fixture.executor.ownsIncident(incident) && fixture.worked.isEmpty)
        await fixture.finish()
    }

    /// Only the listed states may hold back the backlog; each one ends by itself or by a click.
    @Test func everyStateOfARepairIsShownAtItsIncident() async throws {
        let fixture = try await Fixture(), id = try await fixture.useRepairs()
        let incident = try #require(try await fixture.ledger.incident(id))
        let underWay: Set<State> = [.queued, .queuedConflict, .queuedQuotaWait, .queuedCapacityWait, .preparing, .running, .queuedForVerify, .verifying, .queuedForEvaluation, .evaluating]
        let repairing: Set<AutonomyIncidentState> = [.detected, .fixing, .verifying, .evaluating]
        for state in State.allCases {
            var run = Run(incident: incident, projectID: fixture.project.id, createdAt: Date())
            run.state = state
            #expect(fixture.executor.isRepairUnderWay(run) == underWay.contains(state), "\(state)")
            let shown = AutonomyDeploymentCoordinator.incidentState(for: run)
            #expect((shown == nil) == (state == .superseded) && shown.map(repairing.contains) ?? false == underWay.contains(state), "\(state)")
        }
        var ready = Run(incident: incident, projectID: fixture.project.id, createdAt: Date())
        ready.state = .branchReady; ready.deliveryMode = .fullCycle
        #expect(AutonomyDeploymentCoordinator.incidentState(for: ready) == .evaluating)
        ready.yellowProtectedFiles = ["Yellow.swift"]
        #expect(AutonomyDeploymentCoordinator.incidentState(for: ready) == .quarantined && !fixture.executor.isRepairUnderWay(ready))
        await fixture.finish()
    }

    enum Moved: CaseIterable { case elsewhere, sameLines, notAtAll }

    @Test(arguments: Moved.allCases) func aYellowBranchGoesOutOnlyAfterTheUsersClick(_ moved: Moved) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        try await fixture.useZones()
        fixture.model.state.projects[0].autonomyMode = .fullCycle; fixture.model.state.projects[0].accessPresets = ["apple-signing", "github"]
        fixture.model.autonomyDeployment.watchdogStatus = { .current }
        executor.reviewers = { _ in .init(connected: [.codex], targets: [.init(connection: .originalCodex, model: "m", route: .direct)]) }
        var reviews = 0
        executor.evaluationOverride = { _ in
            reviews += 1
            return AgentFixEvaluation(verdict: .approve, fixesRootCause: true, testCoversFix: true, summary: "ok")
        }
        try await fixture.confirm(files: ["Yellow.swift"])
        fixture.work = { [weak fixture] in try fixture?.editTested($0, "Yellow.swift"); return .finished }
        try await fixture.start()
        let run = try await fixture.reach(.branchReady)
        try await fixture.look()
        #expect(run.deliveryMode == .branchOnly && run.yellowProtectedFiles == ["Yellow.swift"] && run.skippedReview != true && reviews == 1)
        #expect(executor.readyBranches.map(\.needsConfirmation) == [true])

        if moved != .notAtAll { try fixture.write(moved == .sameLines ? "Yellow.swift" : "C.swift", "let value = 3\n") }
        let tip = moved == .notAtAll ? fixture.base : try await fixture.commit("user")
        if moved == .sameLines {
            #expect(await failure { try await executor.installAndPublish(run.runID) } == .mergeConflict)
            let stopped = try await fixture.reach(.quarantined)
            #expect(stopped.quarantineReason == .rebaseConflict && stopped.clonePath != nil && fixture.worked.count == 1)
            #expect(try await fixture.git(["rev-parse", "main"]) == tip)
        } else {
            try await executor.installAndPublish(run.runID)
            try await fixture.eventually { executor.runs.first?.state == .branchReady && executor.runs.first?.deliveryMode == .fullCycle }
            let accepted = try #require(executor.runs.first)
            // A new base means new checks and a new review, but no second click.
            #expect(accepted.userApprovedYellowDelivery == true && accepted.baseSHA == tip && reviews == (moved == .elsewhere ? 2 : 1) && fixture.worked.count == 1)
        }
        await fixture.finish()
    }
}
