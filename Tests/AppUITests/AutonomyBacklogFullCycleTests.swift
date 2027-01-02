import AgentContract
import Foundation
import TestSupport
import Testing
@testable import AppCore
@testable import AppUI

private typealias Executor = AutonomyBacklogExecutor
private typealias Run = AutonomyBacklogRun
private typealias State = AutonomyBacklogExecutionState

/// Answers in place of the sandboxed stages; a build leaves a staged bundle like the real one.
@MainActor private final class FakeStages: AutonomyBacklogVerifying {
    /// The stages in their order.
    var log: [String] = []
    var candidates: [AutonomyCandidate] = []
    var staged: (String) throws -> Void = { _ in }
    var buildFailure: AutonomyVerificationFailure?, webFailure: AutonomyVerificationFailure?, webBuildFailure: AutonomyVerificationFailure?, testFailure: AutonomyVerificationFailure?
    var branchBuild: Result<String, AutonomyVerificationFailure> = .failure(.queueBusy)
    var publication: Result<String, AutonomyVerificationFailure> = .success(String(repeating: "c", count: 40))
    var builds: Int { log.count { $0 == "build" } }
    var publications: Int { log.count { $0 == "publish" } }

    func runTests(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        log.append("tests")
        if let testFailure { throw testFailure }
        return "Test run with 1 test in 1 suite passed"
    }
    func build(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild {
        log.append("build"); candidates.append(candidate)
        if let buildFailure { throw buildFailure }
        do { try staged("nonce-\(builds)") } catch { throw .files("test") }
        return .init(bootNonce: "nonce-\(builds)", batchID: "batch-\(builds)", bundleSHA256: "hash")
    }
    func publish(_ candidate: AutonomyCandidate, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String {
        log.append("publish")
        return try publication.get()
    }
    func runProjectCheck(_ check: AutonomyProjectCheck) async throws(AutonomyVerificationFailure) -> String { throw .noTests }
    func buildBranch(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        log.append("branch-build")
        return try branchBuild.get()
    }
    func runWebChecks(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        log.append("web")
        if let webFailure { throw webFailure }
        return "Tests  1 passed (1)"
    }
    func buildWebOnly(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        log.append("web-build")
        if let webBuildFailure { throw webBuildFailure }
        return "web-batch"
    }
    func publishBranch(_ candidate: AutonomyCandidate, batchID: String, gitIntegrity: String) async throws(AutonomyVerificationFailure) -> String {
        log.append("publish-branch " + batchID)
        return try publication.get()
    }
    func pushCommit(_ commit: String, to branch: String, repository: String) async throws(AutonomyVerificationFailure) { throw .queueBusy }
    func stop() {}
    /// Off, every run gets a build of its own.
    var ridesTrains = false, trains: [[AutonomyCandidate]] = []
    func buildTrain(_ candidates: [AutonomyCandidate], trainID: String) async throws(AutonomyVerificationFailure) -> AutonomyStagedBuild {
        guard ridesTrains else { throw .notAllowed("train") }
        log.append("train-build"); trains.append(candidates)
        if let buildFailure { throw buildFailure }
        do { try staged("train-nonce") } catch { throw .files("test") }
        return .init(bootNonce: "train-nonce", batchID: "train-batch", bundleSHA256: "hash", runIDs: Set(candidates.map(\.incidentID)))
    }
    func publishTrain(_ candidates: [AutonomyCandidate], trainID: String, batchID: String, bundleSHA256: String,
                      gitIntegrity: String) async throws(AutonomyVerificationFailure) -> [UUID: String] {
        log.append("train-publish " + batchID)
        return Dictionary(uniqueKeysWithValues: candidates.enumerated().map { ($1.incidentID, String(repeating: String($0), count: 40)) })
    }
    func discardTrain(_ trainID: String, state: String) async { log.append("train-discard " + state) }
}

/// The app over its own project in `fullCycle` with a current watchdog. Git, `backlog.py` and the ledger are real; the worker, the
/// stages and the restart are made up.
@MainActor private final class Fixture {
    static let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardizedFileURL
    private static var failed: [Fixture] = []
    let root: URL, model: WorkspaceModel, agent: PlanModelTestAgent
    let stages = FakeStages()
    static let swiftEdits = ["Sources/App/Value.swift": "let value = 2\n", "Tests/AppTests/ValueTests.swift": "import Testing\n\n@Test func valueIsTwo() {\n    #expect(value == 2)\n}\n"]
    static let webEdits = ["Web/src/value.ts": "export const value = 2\n"]
    /// What a worker writes.
    var edits = swiftEdits
    /// Another provider than the worker's, with quota.
    var reviewers = Executor.Reviewers(connected: [.codex], targets: [.init(connection: .originalCodex, model: "m", route: .direct)])
    var reviewInputs: [String] = [], verdict = AgentFixEvaluation(verdict: .approve, fixesRootCause: true, testCoversFix: true, summary: "ok")
    var base = "", restarts: [AutonomousRestart] = [], worked = 0, watchdogStatus = AutonomyWatchdogStatus.current, remote: String?
    /// Nobody answers at the remote; else it has `remote` or the local `main`.
    var isRemoteDown = false, running: String? = "hash", runningCommit: String?
    var slotSteps: [String] = [], slotAnswer: (AutonomySlotStep) -> AutonomySlotResult = { _ in .done }, works = true

    var executor: Executor { model.autonomyBacklogExecutor }
    var deployment: AutonomyDeploymentCoordinator { model.autonomyDeployment }
    var ledger: AutonomyLedger { model.autonomyIntake.ledger }
    var watchdog: AutonomyWatchdog { model.autonomyWatchdog.watchdog }
    var project: Project { model.state.projects[0] }
    var repository: URL { URL(fileURLWithPath: project.path) }

    init(_ titles: [String] = ["Fix"], resources: any HostResourceProvider = StaticHostResourceProvider()) async throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("backlog-cycle-\(UUID().uuidString)")
        let folder = root.appendingPathComponent("App")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var profile = AgentIntegrationFactory.claudeProfile
        profile.installation = nil
        let connection = profile.connection
        agent = PlanModelTestAgent(connection: connection, models: [])
        let window = LimitWindow(id: "w", remainingPercent: 80, durationMinutes: 300, resetsAt: Date().addingTimeInterval(3600))
        await agent.setLimits(AccountLimits(buckets: [.init(id: "all", name: "all", windows: [window])], ordinaryUsageAllowed: nil, fetchedAt: Date()))
        model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: agent, home: root, generationHome: root, generationExecutable: nil)],
                               store: AppStore(file: root.appendingPathComponent("meta.sqlite")), capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                               summaryResources: nil, summaryHome: root.appendingPathComponent("claude"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")),
                               hostResourceProvider: resources)
        model.handoffPlansDirectory = root.appendingPathComponent("plans"); model.handoffProposalDirectory = root.appendingPathComponent("proposals")
        model.chatArchiveDirectory = root.appendingPathComponent("archive"); model.chatControlDirectory = root.appendingPathComponent("control")
        model.turnCheckDelay = .seconds(60)
        model.worktrees = GitWorktrees(root: root.appendingPathComponent("worktrees"))
        model.hostBundle = (root.appendingPathComponent("build/\(AppIdentity.bundleName)"), nil)
        model.autonomyWatchdog.boot = nil
        var project = Project(path: folder.path)
        project.chatRoleID = AgentRoleID.developer; project.autonomyMode = .fullCycle; project.autonomyAllowedProviders = [connection.agent.rawValue]; project.accessPresets = ["apple-signing", "github"]
        model.state.projects = [project]; model.state.browserEnabled = false
        model.state.coordinatorAutonomyEnabled = true; model.state.coordinatorLaunchMandateEnabled = true
        model.coordinatorAutomation.boundaryOverride = { _ in true }
        model.requestAutonomousWatchdogRestart = { [weak self] in self?.restarts.append($0); return true }
        model.autonomyBacklogGrooming.script = Self.sources.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
        model.autonomyWatchdog.launcher = { _ in throw AutonomyWatchdog.Failure.launch }
        deployment.worksAfterStart = { [weak self] in self?.works ?? false }
        deployment.slot = { [weak self] step, batch, _, _ in
            guard let self else { return .failed }
            self.slotSteps.append(step.arguments(batch).filter { !$0.hasPrefix("--") && $0 != String(AutonomySlotStep.ttl) }.joined(separator: " "))
            return self.slotAnswer(step)
        }
        deployment.watchdogStatus = { [weak self] in self?.watchdogStatus ?? .notInstalled }
        let watchdog = model.autonomyWatchdog.watchdog
        stages.staged = { try FileManager.default.createDirectory(at: watchdog.pendingBundle($0), withIntermediateDirectories: true) }
        configure(model.autonomyBacklogExecutor)

        try write("Sources/App/Value.swift", "let value = 1\n")
        try write("Tests/AppTests/ValueTests.swift", "import Testing\n")
        try write("guides/permissions/protected-paths.json", String(contentsOf: Self.sources.appendingPathComponent("guides/permissions/protected-paths.json"), encoding: .utf8))
        try write(".gitignore", ".build/\n")
        // The queue made its folder with the first build.
        try write(".build/verification/status.json", #"{"schemaVersion":1,"tasks":[{"id":"t0","status":"awaiting_live","batch_id":"batch"},{"id":"t1","status":"awaiting_live","batch_id":"batch-1"},{"id":"t2","status":"awaiting_live","batch_id":"batch-2"},{"id":"t3","status":"awaiting_live","batch_id":"train-batch"}]}"#)
        try write("BACKLOG.md", titles.map { "- [ ] **\($0)** [ready] — text\n" }.joined())
        try await git(["init", "-q", "-b", "main"])
        try await git(["config", "user.name", "T"]); try await git(["config", "user.email", "t@example.invalid"])
        base = try await commit("base")
        await model.connect(connection)
        try await eventually { self.model.agentState(connection).limits != nil }
        model.verificationObserver.start(model: model)
    }
    private func configure(_ executor: Executor) {
        let id = project.id, list = Self.sources.appendingPathComponent("guides/permissions/protected-paths.json")
        executor.bootSettleDelay = .zero; executor.safetyInterval = .seconds(3600); executor.watchDebounce = .milliseconds(20); executor.retryInterval = 0.25; executor.soak = 0
        executor.hostProjectID = { id }; executor.freeDisk = { _ in 1 << 40 }; executor.heavyTasks = { 0 }; executor.remoteMain = { [weak self] _ in
            guard let self, !self.isRemoteDown else { return .unreachable("test") }
            if let remote = self.remote { return .commit(remote) }
            return await (try? self.git(["rev-parse", "refs/heads/main"])).map(RemoteMainResult.commit) ?? .unreachable("git")
        }
        executor.runningBundleSHA256 = { [weak self] in self?.running }
        executor.runningCommit = { [weak self] in self.map { $0.runningCommit ?? $0.base } }
        executor.protectedPaths = { try AutonomyProtectedPaths(url: list) }
        executor.idleWindow = AutonomyRepairFixture.window(night: true); executor.readyForRestart = { true }
        executor.verification = stages
        executor.reviewers = { [weak self] _ in self?.reviewers ?? .init(connected: [], targets: []) }
        executor.evaluationOverride = { [weak self] input in
            guard let self else { throw CancellationError() }
            self.stages.log.append("review"); self.reviewInputs.append(input)
            return self.verdict
        }
        executor.workerOverride = { [weak self] run, _ in
            guard let self, let clone = run.clonePath else { return .uncertain }
            self.worked += 1
            do { try self.edit(clone, fragment: run.changelogFragmentPath) } catch { return .failed("test") }
            return .finished
        }
    }
    /// Another start of the app over the same data. Without `stop()` before it, the last one crashed.
    func startAgain() { model.autonomyBacklogExecutor = Executor(model: model); configure(executor) }
    /// The ledger shows an end before the executor has cleaned up after it, and its tasks use the model until then.
    func finish(dropsModel: Bool = false) async {
        if !dropsModel { Task { [model] in try? await Task.sleep(for: .seconds(5)); withExtendedLifetime(model) {} } }
        model.verificationObserver.stop()
        await model.stopCoordinatorAutomation(); model.stopTurnChecks(); model.stopAllTurnStallWatches()
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult func git(_ arguments: [String]) async throws -> String { try await AutonomyGit.text(["-c", "commit.gpgsign=false"] + arguments, in: repository.path) }
    @discardableResult func commit(_ message: String) async throws -> String {
        try await git(["add", "-A"])
        try await git(["-c", "user.name=T", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", message])
        return try await git(["rev-parse", "HEAD"])
    }
    func write(_ path: String, _ text: String, in folder: URL? = nil) throws {
        let file = (folder ?? repository).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    private func edit(_ clone: String, fragment: String?) throws {
        let folder = URL(fileURLWithPath: clone)
        for (path, text) in edits { try write(path, text, in: folder) }
        if let fragment { try write(fragment, "- The value is two.\n", in: folder) }
    }

    @discardableResult func confirm(_ title: String = "Fix", files: [String] = ["Sources/App/Value.swift"]) async throws -> AutonomyBacklogWorkItem {
        let snapshot = try await BacklogHostReader(script: #require(model.autonomyBacklogGrooming.script)).list(project: project, hub: nil)
        let item = try #require(snapshot.items.first { $0.title == title })
        let row = AutonomyBacklogWorkItem(itemKey: item.itemKey, projectID: project.id, source: item.source, section: item.section, title: title, contentHash: item.contentHash,
                                          backlogStatus: .ready, statusProvenance: .userUI, spec: .init(summary: "Do it", predictedFiles: files), updatedAt: Date())
        try await ledger.upsertBacklogWorkItem(row)
        return row
    }
    /// A verified run with a real checkout, which an earlier start left in `state`. From the window on it has a staged build.
    @discardableResult func store(_ state: State, title: String = "Fix", baseBranch: String = "main", since: Date = Date(), change: (inout Run) -> Void = { _ in }) async throws -> UUID {
        if baseBranch != "main" { try await git(["branch", "-f", baseBranch, base]) }
        let row = try await confirm(title)
        var run = Run(itemKey: row.itemKey, projectID: project.id, contentHash: row.contentHash, state: state, baseBranch: baseBranch, baseSHA: base, deliveryMode: .fullCycle, createdAt: Date())
        let clone = model.worktrees.root.appendingPathComponent("app/backlog-" + run.runID.uuidString.prefix(8).lowercased()).path
        run.clonePath = clone; run.branch = Executor.branch(run.itemKey); run.connection = agent.connection; run.changelogFragmentPath = AutonomyConflictGraph.changelogFragment(itemKey: run.itemKey)
        try await AutonomyBacklogClone.create(at: clone, branch: Executor.branch(run.itemKey), repository: repository.path, baseSHA: base)
        try edit(clone, fragment: run.changelogFragmentPath)
        let tree = try await AutonomyGit.snapshot(of: clone, base: base)
        run.candidateTree = try await AutonomyGit.rebase(tree, from: base, onto: base, in: repository.path, source: clone)
        run.actualChangedFiles = try await AutonomyGit.changedFiles(from: base, to: tree, in: repository.path)
        if state != .branchReady {
            run.bootNonce = "nonce"; run.batchID = "batch"; run.bundleSHA256 = "hash"; run.gitIntegrity = try AutonomyGit.integrity(of: repository.path); run.awaitingWindowSince = since
            if state == .awaitingWindow { try stages.staged("nonce") }
        }
        change(&run)
        #expect(try await ledger.claimBacklogRun(run) == .claimed)
        return run.runID
    }
    /// A diagnosed incident; `now` also places it before or after a deployment.
    @discardableResult func report(_ severity: AutonomySeverity, code: String = "x", now: Date = Date()) async throws -> UUID {
        let project = project.id
        return try #require(await model.autonomyIntake.commit { ledger in
            let id = try await ledger.record(AutonomySignal(kind: .turnFailed, severity: severity, code: code, projectID: project, detail: "d"), now: now).id
            _ = try await ledger.beginTriage(id)
            try await ledger.finishTriage(id, .init(outcome: .init(action: .fix, closeTail: false, rootCause: "r"), agent: "claude", model: "m", date: now))
            return id
        })
    }

    /// Verified runs that change different files, on a Mac whose trains take four of them.
    static func runs(_ titles: [String], in state: State = .branchReady, baseBranch: String = "main", hasTests: Bool = false, change: (inout Run) -> Void = { _ in }) async throws -> (fixture: Fixture, ids: [UUID]) {
        let fixture = try await Fixture(titles, resources: StaticHostResourceProvider(hardware: .init(ramGB: 64, cpuCores: 18)))
        var ids: [UUID] = []
        for title in titles {
            let name = title.lowercased()
            fixture.edits = ["Sources/App/\(title).swift": "let \(name) = 1\n"]
            // A change without a test gets no review.
            if hasTests { fixture.edits["Tests/AppTests/\(title)Tests.swift"] = "import Testing\n\n@Test func \(name)IsOne() {\n    #expect(\(name) == 1)\n}\n" }
            ids.append(try await fixture.store(state, title: title, baseBranch: baseBranch, change: change))
        }
        return (fixture, ids)
    }
    /// Three verified branches on a non-main base, and the build from before the restart into their train.
    static func train(keepsPreviousBuild: Bool = true) async throws -> (fixture: Fixture, ids: [UUID]) {
        let (fixture, ids) = try await runs(["Alpha", "Beta", "Gamma"], baseBranch: "release")
        fixture.stages.ridesTrains = true
        if keepsPreviousBuild {
            try fixture.write("app", "old", in: fixture.model.hostBundle.bundle.deletingLastPathComponent().appendingPathComponent(".replaced/\(AppIdentity.executableName)-train-nonce.app"))
        }
        try await fixture.start()
        for id in ids { try await fixture.reach(.restartIssued, id) }
        return (fixture, ids)
    }
    func eventually(_ condition: () async throws -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<2000 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Not reached; runs: \(executor.runs.map { "\($0.state) \($0.quarantineReason?.rawValue ?? $0.unpublishedReason ?? "-")" }), blockers: \(executor.blockers.values), waiting: \(executor.waiting.map(\.reason)), stages: \(stages.log), slot: \(slotSteps), settled: \(executor.isSettled), quiet: \(executor.isQuiet), restart: \(model.restartRequested), repair: \(deployment.isSeriousRepairPending), holder: \(String(describing: deployment.holder)), drain: \(String(describing: deployment.drainDeadline?.timeIntervalSinceNow))",
                     sourceLocation: sourceLocation)
        // Its tasks still run and use the model, which nothing else keeps after the throw.
        Self.failed.append(self)
        throw CancellationError()
    }
    func start(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        executor.start()
        try await eventually({ self.executor.isReady }, sourceLocation: sourceLocation)
    }
    func look(sourceLocation: SourceLocation = #_sourceLocation) async throws {
        executor.reconcile()
        try await eventually({ self.executor.isSettled }, sourceLocation: sourceLocation)
    }
    @discardableResult func reach(_ state: State, _ id: UUID? = nil, sourceLocation: SourceLocation = #_sourceLocation) async throws -> Run {
        var found: Run?
        try await eventually({
            if let id { found = try await self.ledger.backlogRun(id) } else { found = self.executor.runs.first }
            return found?.state == state
        }, sourceLocation: sourceLocation)
        return try #require(found, sourceLocation: sourceLocation)
    }
    var rolledBack: [String] {
        let file = repository.appendingPathComponent(".build/verification/host-directives.json")
        return (try? JSONDecoder().decode(VerificationHostDirectives.self, from: Data(contentsOf: file)).rolledBackBatches.map(\.batch_id)) ?? []
    }
    func isStaged(_ nonce: String) -> Bool { FileManager.default.fileExists(atPath: watchdog.pendingBundle(nonce).path) }
    var isBreakerOpen: Bool { model.state.autonomyCircuitBreaker?.isOpen == true }
    func reasons() async throws -> [String] {
        await model.capabilityLedger.flush()
        return try await model.capabilityLedger.recent(days: 1).compactMap(\.reason)
    }
}

@Suite @MainActor struct AutonomyBacklogFullCycleTests {
    // MARK: The whole way

    @Test func aReadyItemIsBuiltInstalledWatchedAndPublished() async throws {
        let fixture = try await Fixture(), row = try await fixture.confirm()
        try await fixture.start()
        let run = try await fixture.reach(.restartIssued)
        #expect(fixture.stages.log == ["tests", "review", "build"] && run.deliveryMode == .fullCycle && run.changelogFragmentPath != nil)
        #expect(fixture.restarts == [.init(bootNonce: "nonce-1", incidentID: nil, batchID: "batch-1", treeSHA: try #require(run.candidateTree), bundleSHA256: "hash", backlogItemKey: row.itemKey)])
        #expect(fixture.deployment.holder == .backlog(run.runID) && !fixture.deployment.claimBuild(.incident(UUID())))
        // An older build could not tell the rights of a worker's chat, so none is open when the restart begins.
        #expect(fixture.model.state.chats.contains { $0.autonomyBacklogItemKey == row.itemKey } && fixture.model.state.chats.allSatisfy { $0.autonomyBacklogItemKey == nil || $0.isArchived })

        await fixture.deployment.deploymentHealthy("another")
        #expect(fixture.stages.publications == 0)
        await fixture.deployment.deploymentHealthy("nonce-1")
        let published = try await fixture.reach(.published, run.runID)
        #expect(published.publishedCommit == String(repeating: "c", count: 40) && published.expectedPublishedCommit == published.publishedCommit && fixture.stages.publications == 1)
        #expect(try await fixture.ledger.completedBacklogOutcome(itemKey: row.itemKey, contentHash: row.contentHash) == .published)
        try await fixture.eventually { !FileManager.default.fileExists(atPath: run.clonePath ?? "/") }
        #expect(try !String(contentsOf: fixture.repository.appendingPathComponent("BACKLOG.md"), encoding: .utf8).contains("- [ ] **Fix**"))
        #expect(Set(try await fixture.reasons()).isSuperset(of: ["autonomyBacklogExecLaunched", "autonomyBacklogExecBranchReady", "autonomyAutoPublishAllowed", "autonomyBacklogExecPublished"]))
        #expect(!fixture.isBreakerOpen && fixture.worked == 1)
        await fixture.finish()
    }

    enum Fallback: CaseIterable { case missing, outdated, otherProject }

    @Test(arguments: Fallback.allCases) fileprivate func withoutTheWatchdogTheBranchWaitsForTheUser(_ fallback: Fallback) async throws {
        let fixture = try await Fixture()
        try await fixture.confirm()
        switch fallback {
        case .missing: fixture.watchdogStatus = .notInstalled
        case .outdated: fixture.watchdogStatus = .changed
        case .otherProject:
            // Another checkout of the same source: the same rules, but not what this app is built from.
            fixture.executor.hostProjectID = { nil }
            try fixture.write("scripts/verify-project.py", ""); try fixture.write("app-identity.json", "{}")
            fixture.base = try await fixture.commit("source")
        }
        try await fixture.start()
        let run = try await fixture.reach(.branchReady)
        try await fixture.look()
        #expect(run.deliveryMode == .branchOnly && fixture.stages.builds == 0 && fixture.restarts.isEmpty && fixture.executor.run(run.runID)?.state == .branchReady)
        let notice: Executor.DeliveryNotice = switch fallback { case .missing: .watchdogMissing; case .outdated: .watchdogOutdated; case .otherProject: .otherProject }
        #expect(fixture.executor.deliveryNotices == [fixture.project.id: notice])
        await fixture.finish()
    }

    @Test(arguments: ["apple-signing", "github", "node"]) func aMissingAccessSetIsToldBeforeAnyBuild(_ missing: String) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.branchReady), all = ["apple-signing", "github", "node"]
        // Only a project with a Web part needs Node.js.
        if missing == "node" { try FileManager.default.createDirectory(at: fixture.repository.appendingPathComponent("Web"), withIntermediateDirectories: true) }
        fixture.model.state.projects[0].accessPresets = all.filter { $0 != missing }
        try await fixture.start()
        try await fixture.look()
        let notice: Executor.DeliveryNotice = switch missing { case "node": .nodeAccessMissing; case "github": .githubAccessMissing; default: .signingAccessMissing }
        #expect(fixture.executor.deliveryNotices == [fixture.project.id: notice] && fixture.stages.builds == 0 && fixture.executor.run(id)?.state == .branchReady)
        fixture.model.state.projects[0].accessPresets = all
        fixture.executor.reconcile()
        try await fixture.reach(.restartIssued, id)
        #expect(fixture.executor.deliveryNotices.isEmpty)
        await fixture.finish()
    }

    // MARK: Web

    @Test func aWebChangeIsPublishedWithoutARestart() async throws {
        let fixture = try await Fixture()
        fixture.edits = Fixture.webEdits
        fixture.model.state.projects[0].accessPresets = ["github", "node"]
        // Nothing here would let a build of the app be installed.
        fixture.watchdogStatus = .notInstalled; fixture.executor.readyForRestart = { false }; fixture.runningCommit = String(repeating: "0", count: 40)
        try await fixture.confirm(files: ["Web/src/value.ts"])
        try await fixture.start()
        try await fixture.eventually { try await fixture.ledger.recentOverviewEvents().contains { $0.episodeKey.hasPrefix("backlog-web-published:") } }
        #expect(fixture.stages.log == ["web", "review", "web-build", "publish-branch web-batch"] && fixture.restarts.isEmpty && fixture.slotSteps.isEmpty)
        let event = try #require(try await fixture.ledger.recentOverviewEvents().first { $0.episodeKey.hasPrefix("backlog-web-published:") })
        let id = try #require(UUID(uuidString: String(event.episodeKey.dropFirst("backlog-web-published:".count))))
        let run = try #require(try await fixture.ledger.backlogRun(id))
        #expect(event.kind == .digest && !event.needsAttention && run.state == .published && run.publishedCommit == String(repeating: "c", count: 40) && run.bundleSHA256 == nil)
        #expect(try await fixture.reasons().contains("autonomyAutoPublishAllowed"))
        await fixture.finish()
    }

    @Test func aMixedChangeNeedsBothChecksAndTheApp() async throws {
        let fixture = try await Fixture()
        fixture.edits.merge(Fixture.webEdits) { first, _ in first }
        fixture.model.state.projects[0].accessPresets = ["apple-signing", "github", "node"]
        try await fixture.confirm()
        try await fixture.start()
        try await fixture.reach(.restartIssued)
        #expect(fixture.stages.log == ["tests", "web", "review", "build"])
        await fixture.finish()
    }

    @Test(arguments: [AutonomyVerificationFailure.nodeModulesMismatch, .notAllowed("node")]) func withoutTheWebChecksTheUserDecides(_ failure: AutonomyVerificationFailure) async throws {
        let fixture = try await Fixture()
        fixture.edits = Fixture.webEdits; fixture.stages.webFailure = failure
        fixture.model.state.projects[0].accessPresets = ["github", "node"]
        try await fixture.confirm(files: ["Web/src/value.ts"])
        try await fixture.start()
        let run = try await fixture.reach(.branchReadyUnverified)
        try await fixture.look()
        #expect(run.deliveryMode == .branchOnly && run.unpublishedReason == (failure == .nodeModulesMismatch ? "node_modules_mismatch" : nil) && fixture.stages.log == ["web"])
        await fixture.finish()
    }

    @Test func webEnvironmentFailureQuarantinesWithoutBurningWorkerAttemptOrLooping() async throws {
        let fixture = try await Fixture()
        fixture.edits = Fixture.webEdits; fixture.stages.webFailure = .environmentFailure(status: 134, log: "")
        fixture.model.state.projects[0].accessPresets = ["github", "node"]
        try await fixture.confirm(files: ["Web/src/value.ts"])
        try await fixture.start()
        let run = try await fixture.reach(.quarantined)
        try await fixture.look()
        try await fixture.look()
        #expect(run.quarantineReason == .verificationEnvironmentFailed)
        #expect(run.lastFailureDetail?.contains("134") == true)
        #expect(fixture.worked == 1 && fixture.stages.log == ["web"])
        await fixture.finish()
    }

    @Test func dependenciesThatChangedBeforeThePublicationStopIt() async throws {
        let fixture = try await Fixture()
        fixture.edits = Fixture.webEdits; fixture.stages.webBuildFailure = .nodeModulesMismatch
        fixture.model.state.projects[0].accessPresets = ["github", "node"]
        let id = try await fixture.store(.branchReady)
        try await fixture.start()
        try await fixture.eventually { fixture.executor.run(id)?.deliveryMode == .branchOnly }
        #expect(fixture.executor.run(id)?.state == .branchReady && fixture.executor.run(id)?.unpublishedReason == "node_modules_mismatch" && fixture.stages.log == ["web-build"])
        await fixture.finish()
    }

    @Test func aWebPublicationThatNeverBeganStartsAgainAfterARestart() async throws {
        let fixture = try await Fixture()
        fixture.edits = Fixture.webEdits
        fixture.model.state.projects[0].accessPresets = ["github", "node"]
        let id = try await fixture.store(.publishing) { $0.bootNonce = nil; $0.bundleSHA256 = nil; $0.batchID = "web-batch" }
        try await fixture.start()
        let run = try await fixture.reach(.published, id)
        #expect(run.unpublishedReason == nil && fixture.stages.log == ["web-build", "publish-branch web-batch"] && fixture.restarts.isEmpty)
        await fixture.finish()
    }

    @Test func anUncertainWebPushIsNotRepeated() async throws {
        let fixture = try await Fixture()
        fixture.edits = Fixture.webEdits; fixture.stages.publication = .failure(.uncertain("test"))
        fixture.model.state.projects[0].accessPresets = ["github", "node"]
        let id = try await fixture.store(.branchReady)
        try await fixture.start()
        let run = try await fixture.reach(.quarantined, id)
        #expect(run.quarantineReason == .uncertainOutcome && fixture.stages.log == ["web-build", "publish-branch web-batch"])
        await fixture.finish()
    }

    @Test func theUsersOwnPublicationOfAWebChangeBuildsNoApp() async throws {
        let fixture = try await Fixture()
        fixture.edits = Fixture.webEdits
        fixture.model.state.projects[0].accessPresets = ["apple-signing", "github", "node"]
        let id = try await fixture.store(.branchReady) { $0.deliveryMode = .branchOnly }
        try await fixture.start()
        try await fixture.look()
        #expect(fixture.executor.readyBranches.first.map { $0.isWebOnly && !$0.installs } == true)
        try await fixture.executor.verifyAndPublishSwitchboard(id)
        try await fixture.reach(.published, id)
        #expect(fixture.stages.log == ["web-build", "publish-branch web-batch"] && fixture.restarts.isEmpty)
        await fixture.finish()
    }

    // MARK: Release slot

    @Test func theSlotIsFreeWhileTheBuildWaitsAndHeldUntilThePublication() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.branchReady)
        fixture.executor.soak = 0.4; fixture.executor.slotHeartbeat = 0.05
        try await fixture.start()
        try await fixture.reach(.restartIssued, id)
        #expect(fixture.slotSteps == ["release-slot batch-1 awaiting_window", "claim-autonomous-restart batch-1"])
        await fixture.deployment.deploymentHealthy("nonce-1")
        try await fixture.reach(.published, id)
        let steps = fixture.slotSteps.dropFirst(2)
        #expect(steps.count { $0 == "renew-slot batch-1" } >= 3 && steps.last == "release-slot batch-1 published")
        #expect(steps.dropLast().allSatisfy { $0 == "renew-slot batch-1" })
        await fixture.finish()
    }

    @Test func aManualBatchGoesFirstWithoutCostingTheRunAnything() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.awaitingWindow)
        fixture.slotAnswer = { $0 == .claim ? .displaced : .done }
        try await fixture.start()
        try await fixture.eventually { fixture.slotSteps.contains("claim-autonomous-restart batch") }
        try await fixture.look()
        #expect(fixture.executor.run(id)?.state == .awaitingWindow && fixture.restarts.isEmpty && fixture.isStaged("nonce"))
        fixture.deployment.backlogDrain = 0
        try await fixture.look()
        let waiting = try #require(fixture.executor.run(id))
        #expect(waiting.state == .branchReady && waiting.windowFailureAttempts == nil && waiting.windowWaitSince != nil && !fixture.isStaged("nonce"))
        #expect(fixture.slotSteps.last == "release-slot batch drain_expired")
        await fixture.finish()
    }

    @Test func anInstalledBuildWithOtherChangesIsNeverOverwritten() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.awaitingWindow)
        try fixture.write("Sources/App/Manual.swift", "let manual = 1\n")
        try await fixture.git(["add", "-A"])
        let tree = try await fixture.git(["write-tree"])
        fixture.runningCommit = try await fixture.git(["commit-tree", tree, "-p", fixture.base, "-m", "snapshot"])
        try await fixture.git(["reset", "-q", "--hard"])
        try await fixture.start()
        try await fixture.eventually { fixture.executor.run(id)?.bootNonce == nil }
        #expect(fixture.restarts.isEmpty && !fixture.isStaged("nonce"))
        try await fixture.eventually { fixture.executor.deliveryNotices[fixture.project.id] == .installedBuildAhead || { fixture.executor.reconcile(); return false }() }
        #expect(fixture.stages.builds == 0 && fixture.executor.run(id)?.state == .branchReady)
        await fixture.finish()
    }

    @Test func anInstallationThatDoesNotBeginIsTriedTwice() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, id = try await fixture.store(.installing)
        try fixture.stages.staged("nonce")
        fixture.model.autonomyWatchdog.boot = .init(arguments: ["--watchdog-boot-nonce", "nonce", "--watchdog-attempt", "1"])
        #expect(executor.installLimit == 60 && Executor.maximumInstallAttempts == 2)
        executor.idleWindow = AutonomyRepairFixture.window(night: false); executor.installLimit = 0.05
        try await fixture.start()
        executor.limitInstallation("nonce")
        let again = try await fixture.reach(.awaitingWindow, id), nonce = try #require(again.bootNonce)
        #expect(nonce != "nonce" && again.installAttempts == 1 && fixture.isStaged(nonce) && !fixture.isStaged("nonce"))
        try await fixture.eventually { fixture.slotSteps.contains("release-slot batch install_failed") }

        fixture.model.autonomyWatchdog.boot = nil
        executor.idleWindow = AutonomyRepairFixture.window(night: true)
        executor.reconcile()
        try await fixture.reach(.restartIssued, id)
        await fixture.model.abandonAutonomousRestart(try #require(fixture.restarts.last), reason: "watchdog_launch_failed")
        let run = try await fixture.reach(.quarantined, id)
        #expect(run.quarantineReason == .preparingFailed && !fixture.isStaged(nonce) && !fixture.isBreakerOpen)
        await fixture.finish()
    }

    @Test(arguments: ["slot_displaced", "remote_unreachable"], [true, false]) func aPassingProblemIsRetriedThreeTimes(_ reason: String, passes: Bool) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.restartIssued)
        func setTrouble(_ on: Bool) {
            if reason == "slot_displaced" { fixture.slotAnswer = { step in if case .release = step { .done } else { on ? .displaced : .done } } } else { fixture.isRemoteDown = on }
        }
        #expect(fixture.executor.publishRetryDelays == [300, 900, 1800])
        fixture.executor.publishRetryDelays = [0.3, 0.05, 0.05]
        setTrouble(true)
        await fixture.deployment.deploymentHealthy("nonce")
        let first = try await fixture.reach(.installedUnpublished, id)
        #expect(first.unpublishedReason == reason && fixture.stages.publications == 0)
        try await fixture.eventually { fixture.slotSteps.last == "release-slot batch installedUnpublished" }
        // Retries begin with the first look of the executor.
        if passes { setTrouble(false) }
        try await fixture.start()
        if passes {
            let run = try await fixture.reach(.published, id)
            #expect((run.publishRetries ?? 0) >= 1 && fixture.stages.publications == 1)
        } else {
            try await fixture.eventually { fixture.executor.run(id)?.publishRetries == 3 && fixture.executor.acting.isEmpty }
            try await Task.sleep(for: .milliseconds(200))
            try await fixture.look()
            #expect(fixture.executor.run(id)?.publishRetries == 3 && fixture.executor.run(id)?.state == .installedUnpublished && fixture.stages.publications == 0)
        }
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func anItemThatCannotBeClosedIsTriedSixTimes(recovers: Bool) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.publishedClosePending) { $0.publishedCommit = "c" }
        var closes = 0
        #expect(fixture.executor.closeRetryDelay == 600)
        fixture.executor.closeRetryDelay = 0.02
        fixture.executor.closeOverride = { [weak fixture] _, _ in
            closes += 1
            // The next try reaches the real script.
            if recovers, closes == 2 { fixture?.executor.closeOverride = nil }
            throw CancellationError()
        }
        try await fixture.start()
        if recovers { try await fixture.reach(.published, id) } else {
            try await fixture.eventually { closes == 6 && fixture.executor.acting.isEmpty }
            try await Task.sleep(for: .milliseconds(150))
            try await fixture.look()
            #expect(closes == 6 && fixture.executor.run(id)?.state == .publishedClosePending)
        }
        await fixture.finish()
    }

    // MARK: Waiting for the user to be away

    @Test func theUsersActivityOnlyPostponesTheInstallation() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, id = try await fixture.store(.awaitingWindow, since: Date().addingTimeInterval(-3600))
        // The app was not used for an hour, but the Mac is.
        var time = Date().addingTimeInterval(-3600), idle: TimeInterval = 0
        fixture.model.userActivityClock = UserActivityClock(now: { time }, systemIdleSeconds: { idle })
        time = Date()
        executor.idleWindow = AutonomyRepairFixture.window(night: false)
        fixture.deployment.backlogCooldown = 0
        try await fixture.start()
        for _ in 0..<3 { try await fixture.look() }
        let run = try #require(executor.run(id))
        #expect(run.state == .branchReady && run.deliveryMode == .fullCycle && run.windowWaitSince != nil && run.windowFailureAttempts == nil && run.candidateTree != nil)
        #expect(fixture.stages.log.isEmpty && !fixture.isStaged("nonce") && fixture.deployment.holder == nil && fixture.slotSteps.contains("release-slot batch drain_expired"))

        // The next quiet moment needs a build, but no second check or review.
        idle = 3600
        executor.reconcile()
        try await fixture.reach(.restartIssued, id)
        #expect(fixture.stages.log == ["build"])
        await fixture.finish()
    }

    @Test func aBranchWithoutAQuietMomentGoesToTheUserAfterADay() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.branchReady) { $0.windowWaitSince = Date().addingTimeInterval(-86_401) }
        fixture.executor.idleWindow = AutonomyRepairFixture.window(night: false)
        try await fixture.start()
        try await fixture.eventually { fixture.executor.run(id)?.deliveryMode == .branchOnly }
        try await fixture.eventually { try await fixture.ledger.overviewEvent(episodeKey: "backlog-window-missed:" + id.uuidString) != nil }
        #expect(fixture.executor.run(id)?.state == .branchReady && fixture.stages.builds == 0)
        await fixture.finish()
    }

    @Test(arguments: [nil, 2]) func onlyWindowsWithARefusedRestartCount(_ before: Int?) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.awaitingWindow) { $0.windowFailureAttempts = before }
        var asked = 0
        fixture.model.requestAutonomousWatchdogRestart = { _ in asked += 1; return false }
        try await fixture.start()
        try await fixture.eventually { asked >= 1 && fixture.executor.run(id)?.state == .awaitingWindow && fixture.executor.isSettled }
        fixture.deployment.backlogDrain = 0
        try await fixture.look()
        let run = try #require(fixture.executor.run(id))
        #expect(run.state == .branchReady && run.windowFailureAttempts == (before ?? 0) + 1 && run.deliveryMode == (before == 2 ? .branchOnly : .fullCycle))
        #expect((try await fixture.ledger.overviewEvent(episodeKey: "backlog-window-missed:" + id.uuidString) != nil) == (before == 2))
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func anObservationWithoutTurnsAsksTheAppItself(works: Bool) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.restartIssued)
        fixture.works = works
        await fixture.deployment.deploymentHealthy("nonce")
        let run = try await fixture.reach(works ? .published : .installedUnpublished, id)
        #expect(run.unpublishedReason == (works ? nil : "not_working") && fixture.stages.publications == (works ? 1 : 0) && !fixture.isBreakerOpen)
        await fixture.finish()
    }

    @Test func aBuildThatFailsNeverReachesTheRestart() async throws {
        for (failure, expected) in [(AutonomyVerificationFailure.commandFailed(status: 1, log: ""), State.quarantined), (.notAllowed("apple-signing"), .branchReady)] {
            let fixture = try await Fixture(), id = try await fixture.store(.branchReady)
            fixture.stages.buildFailure = failure
            try await fixture.start()
            try await fixture.eventually { fixture.stages.builds == 1 && fixture.executor.isSettled }
            let run = try #require(fixture.executor.run(id))
            #expect(run.state == expected && (expected == .quarantined ? run.quarantineReason == .testsFailed : run.deliveryMode == .branchOnly))
            #expect(fixture.stages.builds == 1 && fixture.restarts.isEmpty && fixture.deployment.holder == nil)
            await fixture.finish()
        }
    }

    @Test func aFailedBuildGoesBackToAWorkerWithItsOutputUntilNoAttemptIsLeft() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.branchReady)
        fixture.stages.buildFailure = .commandFailed(status: 1, log: "Compiling\nValue.swift:1: error: boom\n}")
        try await fixture.start()
        let run = try await fixture.reach(.quarantined, id)
        #expect(run.quarantineReason == .testsFailed && run.lastFailureDetail == "Value.swift:1: error: boom")
        #expect(fixture.worked == 2 && fixture.stages.builds == 3 && fixture.restarts.isEmpty && fixture.deployment.holder == nil)
        await fixture.finish()
    }

    // MARK: Texts and media

    @Test func aChangeWithoutCodeIsPublishedWithoutARestart() async throws {
        let fixture = try await Fixture()
        fixture.edits = ["docs/guide.md": "A guide.\n"]
        fixture.stages.testFailure = .noTests; fixture.stages.branchBuild = .success("text-batch")
        fixture.watchdogStatus = .notInstalled; fixture.executor.readyForRestart = { false }
        try await fixture.confirm(files: ["docs/guide.md"])
        try await fixture.start()
        try await fixture.eventually { try await fixture.ledger.recentOverviewEvents().contains { $0.episodeKey.hasPrefix("backlog-published:") } }
        #expect(fixture.stages.log == ["tests", "review", "branch-build", "publish-branch text-batch"] && fixture.restarts.isEmpty && fixture.executor.runs.isEmpty)
        await fixture.finish()
    }

    @Test func onlyTextsAndMediaCountAsNoCode() {
        func isNonCode(_ files: [String]) -> Bool { AutonomyVerificationRunner.isNonCodeDiff(files, changelogFragment: "changelog.d/e4-1.md") }
        #expect(isNonCode(["docs/a.md", "guides/b.md", "media/c.png", "design/d.md", "README.md", "changelog.d/e4-1.md"]))
        for file in ["Sources/A.swift", "Web/README.md", "Tests/a.md", "scripts/a.py", "VERSION", "Package.swift", "Skills/a.md", "guides/permissions/protected-paths.json", "guides/permissions/channel3-tools.md",
                     "PERMISSIONS.md", "AGENTS.md", "agents.md"] {
            #expect(!isNonCode(["docs/a.md", file]), "\(file)")
        }
        #expect(!isNonCode([]))
    }

    @Test func aFailedClickNamesTheErrorInPlainWords() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.branchReady) { $0.deliveryMode = .branchOnly }
        let failure = AutonomyVerificationFailure.commandFailed(status: 1, log: "{\n}\nverify-project: ValueError: toolchain changed\n")
        fixture.stages.branchBuild = .failure(failure)
        try await fixture.start()
        await #expect(throws: Executor.ActionFailure.verification(failure)) { try await fixture.executor.verifyAndPublishSwitchboard(id) }
        let text = Executor.ActionFailure.from(failure).localizedDescription(language: .english)
        #expect(text.hasSuffix("ValueError: toolchain changed") && !text.contains("command_failed"))
        #expect(fixture.executor.run(id)?.state == .branchReady)
        await fixture.finish()

        let detail = try #require(AutonomyVerificationFailure.detail(of: "error: API_KEY=hunter2hunter2 " + String(repeating: "x", count: 400) + "\n}\n"))
        #expect(detail.count == 200 && !detail.contains("hunter2") && AutonomyVerificationFailure.detail(of: "\n{\n}\n") == nil)
    }

    // MARK: Independent review

    @Test func aStoredLogReachesTheReviewAfterARestart() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.queuedForEvaluation) { $0.lastTestLog = "Test run with 7 tests passed" }
        try await fixture.start()
        try await fixture.reach(.restartIssued, id)
        #expect(fixture.stages.log == ["review", "build"] && fixture.reviewInputs.first?.hasPrefix("<backlog-task-") == true && fixture.reviewInputs.first?.contains("with 7 tests passed") == true)
        let run = try #require(try await fixture.ledger.backlogRun(id))
        #expect(run.lastTestLog == nil && run.evaluationSummary == "ok" && run.skippedReview == nil)
        await fixture.finish()
    }

    enum NoReviewer: CaseIterable { case onlyTheWorkersOwn, ownHasQuota, waitedForADay }

    @Test(arguments: NoReviewer.allCases) fileprivate func withoutAnotherProviderTheUserDecides(_ reason: NoReviewer) async throws {
        let fixture = try await Fixture(), own = fixture.agent.connection
        let target = WorkspaceModel.TurnTriageTarget(connection: own, model: "m", route: .direct)
        fixture.reviewers = switch reason {
        case .onlyTheWorkersOwn: .init(connected: [own.agent], targets: [target])
        case .ownHasQuota: .init(connected: [own.agent, .codex], targets: [target])
        case .waitedForADay: .init(connected: [.codex], targets: [])
        }
        let id = try await fixture.store(.queuedForEvaluation) { if reason == .waitedForADay { $0.reviewQuotaWaitSince = Date().addingTimeInterval(-90_000) } }
        try await fixture.start()
        let run = try await fixture.reach(.branchReady, id)
        try await fixture.look()
        #expect(run.skippedReview == true && run.deliveryMode == .branchOnly && run.reviewQuotaWaitSince == nil && fixture.stages.log.isEmpty && fixture.restarts.isEmpty)
        let branch = try #require(fixture.executor.readyBranches.first)
        #expect(branch.skippedReview && branch.needsConfirmation && branch.installs && !branch.isReviewed)

        // The confirmed click takes the same way as any other build.
        try await fixture.executor.installAndPublish(id)
        try await fixture.reach(.restartIssued, id)
        #expect(fixture.stages.log == ["build"] && fixture.restarts.count == 1)
        await fixture.finish()
    }

    @Test func aReviewWaitsForQuotaAndAMissingAccessSetHoldsTheInstallation() async throws {
        let fixture = try await Fixture()
        fixture.reviewers = .init(connected: [.codex], targets: [])
        let id = try await fixture.store(.queuedForEvaluation)
        try await fixture.start()
        try await fixture.eventually { fixture.executor.run(id)?.reviewQuotaWaitSince != nil }
        #expect(fixture.executor.run(id)?.state == .queuedForEvaluation && fixture.stages.log.isEmpty)
        // A reviewer has quota again, and new limits end the wait early.
        fixture.reviewers = .init(connected: [.codex], targets: [.init(connection: .originalCodex, model: "m", route: .direct)])
        fixture.executor.limitsReconcileDebounce = .milliseconds(20)
        await fixture.model.refreshLimits(fixture.agent.connection)
        try await fixture.reach(.restartIssued, id)
        #expect(fixture.stages.log == ["review", "build"])
        await fixture.finish()

        let capped = try await Fixture(), ready = try await capped.store(.branchReady) { $0.deliveryMode = .branchOnly }
        capped.model.state.projects[0].accessPresets = ["apple-signing"]
        try await capped.start()
        #expect(capped.executor.readyBranches.map(\.installs) == [false])
        await #expect(throws: Executor.ActionFailure.unavailable) { try await capped.executor.installAndPublish(ready) }
        #expect(capped.executor.run(ready)?.deliveryMode == .branchOnly && capped.stages.builds == 0)
        await capped.finish()
    }

    @Test func aFullHourDoesNotUseUpTheDay() async throws {
        let fixture = try await Fixture(), hour = Int(Date().timeIntervalSince1970 / 3600), id = try await fixture.store(.queuedForEvaluation)
        for next in [hour, hour + 1] { for _ in 0..<12 { _ = try await fixture.ledger.consumeAttempt("backlog-review-hour", fingerprint: "\(next)", limit: 12) } }
        try await fixture.start()
        try await fixture.eventually { fixture.executor.run(id)?.reviewQuotaWaitSince != nil }
        // With a limit of one, only an unused day still has a place.
        #expect(try await fixture.ledger.consumeAttempt("backlog-review-day", fingerprint: "\(hour / 24)", limit: 1) && fixture.stages.log.isEmpty)
        await fixture.finish()
    }

    /// Reviews that go on until `isOpen`, told apart by the title of their item.
    @MainActor private final class HeldReviews {
        var running: Set<String> = [], peak = 0, isOpen = false
        init(_ fixture: Fixture, _ titles: [String]) {
            fixture.model.state.projects[0].autonomyMode = .branchOnly
            fixture.executor.evaluationOverride = { [weak self] input in
                let title = titles.first { input.contains("Sources/App/\($0).swift") } ?? "?"
                self?.running.insert(title); self?.peak = max(self?.peak ?? 0, self?.running.count ?? 0)
                defer { self?.running.remove(title) }
                while self?.isOpen == false { try await Task.sleep(for: .milliseconds(10)) }
                return AgentFixEvaluation(verdict: .approve, fixesRootCause: true, testCoversFix: true, summary: "ok " + title)
            }
        }
    }

    @Test func reviewsLeaveTheSlotsToPlansThatCouldStart() async throws {
        let titles = ["Alpha", "Beta", "Gamma"], (fixture, ids) = try await Fixture.runs(titles, in: .queuedForEvaluation, hasTests: true), executor = fixture.executor
        let reviews = HeldReviews(fixture, titles)
        fixture.model.state.maxConcurrentAutonomousWorkers = 4
        var demand = 4
        executor.priorityPlanDemand = { demand }
        try await fixture.start()
        try await fixture.look()
        #expect(reviews.peak == 0 && ids.allSatisfy { executor.run($0)?.state == .queuedForEvaluation })

        demand = 3
        executor.reconcile()
        try await fixture.eventually { reviews.running.count == 1 }
        executor.reconcile()
        try await Task.sleep(for: .milliseconds(300))
        #expect(reviews.peak == 1)

        // Half of the four slots, although this Mac allows three reviews.
        demand = 0
        #expect(executor.reviewConcurrencyLimit == 2 && fixture.model.hostResources.maxConcurrentReviews == 3)
        executor.reconcile()
        try await fixture.eventually { reviews.running.count == 2 }
        try await Task.sleep(for: .milliseconds(300))
        #expect(reviews.peak == 2 && fixture.model.autonomousSlotsInUse() == 2)
        reviews.isOpen = true
        for id in ids { try await fixture.reach(.branchReady, id) }
        #expect(reviews.peak == 2)
        await fixture.finish()
    }

    @Test func aStoppedReviewLeavesTheOthersAlone() async throws {
        let titles = ["Alpha", "Beta"], (fixture, ids) = try await Fixture.runs(titles, in: .queuedForEvaluation, hasTests: true), hour = Int(Date().timeIntervalSince1970 / 3600)
        let reviews = HeldReviews(fixture, titles)
        fixture.model.state.maxConcurrentAutonomousWorkers = 6
        // More than a small Mac may review in an hour.
        for _ in 0..<12 { #expect(try await fixture.ledger.consumeAttempt("backlog-review-hour", fingerprint: "\(hour)", limit: 12)) }
        try await fixture.start()
        try await fixture.eventually { reviews.running == Set(titles) }
        #expect(!fixture.executor.isQuiet)
        await fixture.executor.stopRun(ids[0])
        try await fixture.reach(.cancelled, ids[0])
        #expect(reviews.running == ["Beta"] && fixture.executor.run(ids[1])?.state == .evaluating)
        reviews.isOpen = true
        #expect(try await fixture.reach(.branchReady, ids[1]).evaluationSummary == "ok Beta")
        #expect(fixture.executor.run(ids[0])?.state == .cancelled)

        let budgets = [HostHardwareTier.low, .medium, .high].map(Executor.reviewBudget)
        #expect(budgets.map(\.perHour) == [12, 18, 24] && budgets.map(\.perDay) == [48, 72, 96])
        await fixture.finish()
    }

    @Test func aRefusedChangeKeepsTheReasonOfTheReview() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.queuedForEvaluation) { $0.lastTestLog = "log" }
        fixture.verdict = .init(verdict: .quarantine, fixesRootCause: false, testCoversFix: false, summary: "Deletes data", findings: ["Value.swift: no backup"])
        try await fixture.start()
        let run = try await fixture.reach(.quarantined, id)
        #expect(run.quarantineReason == .evaluationRejected && run.evaluationSummary == "Deletes data\nValue.swift: no backup" && run.lastTestLog == nil)
        await fixture.finish()
    }

    @Test func aChangeOfAProtectedFileIsCheckedReviewedAndDelivered() async throws {
        let fixture = try await Fixture()
        fixture.edits["Sources/AppCore/Models.swift"] = "let model = 2\n"
        let id = try await fixture.store(.queuedForVerify)
        try await fixture.start()
        let run = try await fixture.reach(.restartIssued, id)
        #expect(run.quarantineReason == nil && run.skippedReview != true && fixture.stages.log.contains("review"))
        #expect(fixture.reviewInputs.first?.contains("Sources/AppCore/Models.swift") == true)
        await fixture.finish()
    }

    @Test func aDifferingListHoldsTheChecksUntilTheBaseMoves() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.queuedForVerify), list = "guides/permissions/protected-paths.json"
        let original = try String(contentsOf: fixture.repository.appendingPathComponent(list), encoding: .utf8), key = "protected-list-differs:" + fixture.project.id.uuidString
        try fixture.write(list, original + "\n")
        try await fixture.commit("list")
        var checks = 0
        fixture.executor.heavyTasks = { checks += 1; return 0 }
        try await fixture.start()
        try await fixture.eventually { fixture.executor.blockers[fixture.project.id]?.contains(.protectedListDiffers) == true }
        try await fixture.look()
        let before = checks
        for _ in 0..<3 { try await Task.sleep(for: .milliseconds(300)); try await fixture.look() }
        #expect(checks == before && fixture.executor.run(id)?.state == .queuedForVerify && fixture.stages.log.isEmpty)
        #expect(!fixture.model.autonomyIntake.unsettledOverviewEvents.contains { $0.episodeKey == key })

        fixture.executor.differingListLimit = 0
        for _ in 0..<2 { try await fixture.look() }
        let event = try #require(try await fixture.ledger.overviewEvent(episodeKey: key))
        #expect(event.kind == .queueBlocked && !event.isOpen && event.resolvedAt == nil && event.occurrences == 1)

        try fixture.write(list, original)
        try await fixture.commit("list again")
        fixture.executor.reconcile()
        try await fixture.reach(.restartIssued, id)
        try await fixture.eventually { try await fixture.ledger.overviewEvent(episodeKey: key)?.resolvedAt != nil }
        await fixture.finish()
    }

    // MARK: Lane

    @Test func aSeriousRepairGoesFirst() async throws {
        let fixture = try await Fixture(), executor = fixture.executor, deployment = fixture.deployment
        fixture.model.autonomyEngine.hostProject = { [weak model = fixture.model] in model?.state.projects.first }
        fixture.model.state.autonomySelfHealingMode = .live
        executor.idleWindow = AutonomyRepairFixture.window(night: false)
        let id = try await fixture.store(.branchReady)
        // The repair changes other files than the item.
        fixture.edits = ["Sources/App/Other.swift": "let other = 1\n", "Tests/AppTests/OtherTests.swift": "import Testing\n\n@Test func otherIsOne() {\n    #expect(other == 1)\n}\n"]
        try await fixture.start()
        try await fixture.reach(.awaitingWindow, id)

        // A minor incident waits for the staged build like the rest of the work.
        let minor = try await fixture.report(.p2)
        try await fixture.look()
        #expect(!deployment.isSeriousRepairPending && deployment.holder == .backlog(id) && fixture.isStaged("nonce-1") && executor.repairRun(minor) == nil && fixture.worked == 0)
        _ = await fixture.model.autonomyIntake.commit { try await $0.transition(minor, to: .ignored) }

        // For a serious one the staged build gives the lane up, and no other one is built until the repair is over.
        let serious = try await fixture.report(.p0)
        #expect(deployment.isSeriousRepairPending)
        executor.reconcile()
        try await fixture.eventually { executor.repairRun(serious)?.state == .awaitingWindow }
        #expect(executor.run(id)?.bootNonce == nil && !fixture.isStaged("nonce-1") && fixture.rolledBack == ["batch-1"])
        #expect(fixture.stages.builds == 2 && deployment.holder == .incident(serious) && !deployment.claimBuild(.backlog(id)))

        executor.idleWindow = AutonomyRepairFixture.window(night: true)
        executor.reconcile()
        try await fixture.eventually { executor.repairRun(serious)?.state == .restartIssued }
        await deployment.deploymentHealthy("nonce-2")
        try await fixture.eventually { try await fixture.ledger.incident(serious)?.state == .resolved }
        try await fixture.reach(.restartIssued, id)
        #expect(fixture.stages.builds == 3 && fixture.restarts.map(\.incidentID) == [serious, nil])
        await fixture.finish()
    }

    enum Observation: CaseIterable { case allFailed, oneWorked, startedBefore, overloaded, failedBefore, silentAndBroken }

    @Test(arguments: Observation.allCases) func theTurnsUnderTheNewBuildDecide(_ observation: Observation) async throws {
        let fixture = try await Fixture(), model = fixture.model, executor = fixture.executor
        let sessions = ["a", "b"].map { AgentSessionReference(connection: fixture.agent.connection, nativeID: "native-" + $0) }, (a, b) = (sessions[0], sessions[1])
        for (name, session) in zip(["a", "b"], sessions) {
            var chat = Chat(session: session, projectID: fixture.project.id, title: "Chat " + name, model: "m")
            chat.id = name; chat.lastTurnOutcome = .completed
            model.state.chats.append(chat)
        }
        var checks = 0
        fixture.deployment.worksAfterStart = { checks += 1; return observation != .silentAndBroken }
        func begin(_ session: AgentSessionReference, _ turn: String) async { await model.receive(.init(session: session, payload: .started(turn: turn))) }
        func end(_ session: AgentSessionReference, _ turn: String, error: String?) async {
            await model.receive(.init(session: session, payload: .completed(.init(id: turn, status: error == nil ? .completed : .failed, hasError: error != nil, error: error,
                                                                                  history: AgentHistoryTurn(id: turn, items: [], startedAt: nil, completedAt: nil, duration: nil)))))
        }
        model.autonomyEngine.hostProject = { [weak model] in model?.state.projects.first }
        model.state.autonomySelfHealingMode = .live
        executor.soak = 1.5
        let id = try await fixture.report(.p2)
        try await fixture.start()
        try await fixture.eventually { executor.repairRun(id)?.state == .restartIssued }
        if observation == .failedBefore { await begin(a, "old"); await end(a, "old", error: "Internal error") }
        if observation == .startedBefore { await begin(a, "t1") }
        await fixture.deployment.deploymentHealthy("nonce-1")
        if ![.startedBefore, .silentAndBroken].contains(observation) { await begin(a, "t1") }
        if observation != .silentAndBroken { await end(a, "t1", error: observation == .overloaded ? "529 overloaded" : "Internal error") }
        if observation == .oneWorked { await begin(b, "t2"); await end(b, "t2", error: nil) }

        let isBlamed = observation == .allFailed, isPublished = !isBlamed && observation != .silentAndBroken
        try await fixture.eventually { try await fixture.ledger.incident(id)?.state == (isPublished ? .resolved : .installedUnpublished) }
        #expect(fixture.stages.publications == (isPublished ? 1 : 0), "\(observation)")
        if isBlamed { try await fixture.eventually { fixture.isBreakerOpen } } else { #expect(!fixture.isBreakerOpen) }
        // Without a turn that says anything, the app itself is asked.
        #expect(checks == ([.allFailed, .oneWorked].contains(observation) ? 0 : 1))
        await fixture.finish()
    }

    /// The pause after the last restart holds the finished branch of the backlog, but not the repair, which also takes no train.
    @Test func aSeriousIncidentIsRepairedInstalledAndPublishedFirst() async throws {
        let (fixture, ids) = try await Fixture.runs(["Alpha"]), executor = fixture.executor
        fixture.stages.ridesTrains = true; fixture.edits = Fixture.swiftEdits
        fixture.model.autonomyEngine.hostProject = { [weak model = fixture.model] in model?.state.projects.first }
        fixture.model.state.autonomySelfHealingMode = .live
        try await fixture.ledger.recordDeployment(.init(bootNonce: "recent", incidentID: nil, batchID: "b", treeSHA: "t", bundleSHA256: "h", state: .healthy, issued: Date().addingTimeInterval(-300), backlogItemKey: "k"))
        // Older than that build, so it is not to blame.
        let incident = try await fixture.report(.p0, now: Date().addingTimeInterval(-600))
        try await fixture.start()
        try await fixture.eventually { executor.repairRun(incident)?.state == .restartIssued }
        let run = try #require(executor.repairRun(incident)), chat = try #require(fixture.model.state.chats.first { $0.id == run.chatID })
        #expect(run.source == .incident(incidentID: incident, severity: .p0) && run.deliveryMode == .fullCycle && run.trainID == nil && fixture.stages.trains.isEmpty && fixture.worked == 1)
        #expect(chat.autonomyIncidentID == incident && chat.autonomyBacklogItemKey == nil && chat.roleID == AgentRoleID.autonomyFixWorker && chat.isArchived)
        #expect(fixture.restarts == [.init(bootNonce: "nonce-1", incidentID: incident, batchID: "batch-1", treeSHA: try #require(run.candidateTree), bundleSHA256: "hash")])
        #expect(fixture.deployment.holder == .incident(incident) && executor.run(ids[0])?.state == .branchReady)
        try await fixture.eventually { try await fixture.ledger.incident(incident)?.state == .restartIssued }

        await fixture.deployment.deploymentHealthy("nonce-1")
        try await fixture.reach(.published, run.runID)
        try await fixture.eventually { try await fixture.ledger.incident(incident)?.state == .resolved }
        #expect(!fixture.deployment.isSeriousRepairPending && fixture.stages.publications == 1 && executor.repairRun(incident) == nil)
        // The same problem may come back, so nothing closes it for good.
        #expect(try await fixture.ledger.completedBacklogOutcome(itemKey: run.itemKey, contentHash: run.contentHash) == nil)
        #expect(try await fixture.ledger.overviewEvent(episodeKey: Executor.repairEpisode(incident)) == nil)
        #expect(try String(contentsOf: fixture.repository.appendingPathComponent("BACKLOG.md"), encoding: .utf8).contains("- [ ] **Alpha**"))
        await fixture.finish()
    }

    @Test func restartsForTheBacklogKeepTheirDistance() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.branchReady), coordinator = fixture.deployment
        #expect(coordinator.backlogCooldown == 480 && coordinator.backlogDrain == 2700 && coordinator.incidentDrain == 1800)
        func record(_ nonce: String, minutesAgo: Double, _ state: AutonomyDeploymentState, item: String?) async throws {
            try await fixture.ledger.recordDeployment(.init(bootNonce: nonce, incidentID: nil, batchID: "b", treeSHA: "t", bundleSHA256: "h", state: state, issued: Date().addingTimeInterval(-minutesAgo * 60), backlogItemKey: item))
        }
        try await record("old", minutesAgo: 9, .healthy, item: "k")
        try await record("repair", minutesAgo: 5, .healthy, item: nil)
        try await record("never-began", minutesAgo: 1, .aborted, item: "k")
        #expect(await coordinator.backlogCooldownEnd() == nil)
        try await record("recent", minutesAgo: 5, .healthy, item: "k")
        let end = try #require(await coordinator.backlogCooldownEnd())
        #expect(abs(end.timeIntervalSinceNow - 180) < 30)
        try await fixture.start()
        try await fixture.look()
        #expect(fixture.stages.builds == 0 && fixture.executor.run(id)?.state == .branchReady && !coordinator.isDrainingForAutonomousRestart)

        coordinator.backlogCooldown = 60
        fixture.executor.reconcile()
        try await fixture.reach(.restartIssued)
        await fixture.finish()
    }

    @Test func thePausesAroundARestartBelongToTheApp() async throws {
        typealias Timing = AutonomyDeploymentTiming
        #expect(Timing.default == .init(backlogCooldown: 480, postRestartSoak: 180))
        #expect(Timing(backlogCooldown: 1, postRestartSoak: 1).clamped == .init(backlogCooldown: 60, postRestartSoak: 180))
        #expect(Timing(backlogCooldown: 1e9, postRestartSoak: 1e9).clamped == .init(backlogCooldown: 3600, postRestartSoak: 1800))
        #expect(Timing(backlogCooldown: .nan, postRestartSoak: .infinity).clamped == .default)

        let fixture = try await Fixture(), model = fixture.model, executor = Executor(model: model)
        #expect(model.state.autonomyDeploymentTiming == nil && fixture.deployment.backlogCooldown == 480 && executor.soak == 180)
        model.state.autonomyDeploymentTiming = .init(backlogCooldown: 600, postRestartSoak: 5)
        let stored = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(model.state))
        #expect(stored.autonomyDeploymentTiming == model.state.autonomyDeploymentTiming && stored.resolvedAutonomyDeploymentTiming == .init(backlogCooldown: 600, postRestartSoak: 180))
        #expect(fixture.deployment.backlogCooldown == 600 && executor.soak == 180)
        // A self-repair is watched longer, whatever is set here.
        #expect(AutonomyFixRun.soak == 600)

        func label(_ soak: TimeInterval, _ language: AppLanguage) -> String? { AutonomyIncidentsView.stateLabel(.postRestartSoak, soakDuration: soak, language: language) }
        #expect(label(180, .russian) == "контрольное наблюдение (3 мин)" && label(180, .english) == "post-restart soak (3 min)" && label(5, .english) == "post-restart soak (1 min)")
        #expect(AutonomyIncidentsView.stateLabel(.postRestartSoak, language: .russian) == "контрольное наблюдение (10 мин)")
        #expect(AutonomyIncidentsView.stateLabel(.postRestartSoak, language: .english) == "post-restart soak (10 min)")
        await fixture.finish()
    }

    // MARK: Fast lane

    /// A change of the Mac app in `state`, and a verified change of the Web app.
    private func macAndWeb(_ state: State, webBranch: String = "main") async throws -> (fixture: Fixture, mac: UUID, web: UUID) {
        let fixture = try await Fixture(["Mac", "Web"])
        fixture.model.state.projects[0].accessPresets = ["apple-signing", "github", "node"]
        fixture.executor.idleWindow = AutonomyRepairFixture.window(night: false)
        let mac = try await fixture.store(state, title: "Mac")
        fixture.edits = Fixture.webEdits
        if webBranch != "main" { try await fixture.git(["branch", webBranch]) }
        return (fixture, mac, try await fixture.store(.branchReady, title: "Web") { $0.baseBranch = webBranch })
    }

    @Test(arguments: [State.awaitingWindow, .postRestartSoak]) fileprivate func aWebChangeWaitsForAStagedBuildOfItsBranch(_ state: State) async throws {
        let (fixture, mac, web) = try await macAndWeb(state == .awaitingWindow ? state : .restartIssued), executor = fixture.executor
        executor.soak = 60
        if state == .postRestartSoak { await fixture.deployment.deploymentHealthy("nonce") }
        try await fixture.start()
        try await fixture.look()
        let holder = try #require(executor.run(mac)), deferral = try #require(executor.fastLaneDeferrals[web])
        let end = state == .awaitingWindow ? holder.awaitingWindowSince?.addingTimeInterval(2700) : holder.soakStartedAt?.addingTimeInterval(60)
        #expect(holder.state == state && deferral.reasonCode == "staged_train_holds_lane" && deferral.laneState == state.rawValue)
        #expect(abs(deferral.deadline.timeIntervalSince(try #require(end))) < 1)
        #expect(executor.waiting.map(\.reason) == [.fastLaneDeferred(deferral)] && executor.readyBranches.map(\.fastLaneDeferral) == [deferral])
        let card = try #require(fixture.model.remoteBacklogCards(projectID: fixture.project.id).first { $0.id == "run-ready:\(web)" })
        #expect(card.reasonCode == "staged_train_holds_lane")
        #expect(executor.run(web)?.state == .branchReady && fixture.stages.log.isEmpty)
        // The holder does not wait for itself, and another branch has nothing to do with it.
        #expect(fixture.deployment.fastLaneDeferral(projectID: fixture.project.id, branch: "main", excludingRunID: mac) == nil)
        #expect(fixture.deployment.fastLaneDeferral(projectID: fixture.project.id, branch: "release") == nil)

        if state == .awaitingWindow { fixture.deployment.backlogDrain = 0; fixture.deployment.backlogCooldown = 3600 } else { await executor.stop(); fixture.startAgain(); try await fixture.start() }
        executor.reconcile()
        try await fixture.reach(.published, web)
        #expect(fixture.stages.log == ["web-build", "publish-branch web-batch"] && fixture.executor.fastLaneDeferrals.isEmpty)
        await fixture.finish()
    }

    @Test func aWebChangeOfAnotherBranchPassesAStagedBuild() async throws {
        let (fixture, mac, web) = try await macAndWeb(.awaitingWindow, webBranch: "release")
        try await fixture.start()
        try await fixture.reach(.published, web)
        #expect(fixture.executor.run(mac)?.state == .awaitingWindow && fixture.isStaged("nonce") && fixture.stages.log == ["web-build", "publish-branch web-batch"])
        try await fixture.eventually { fixture.deployment.holder == .backlog(mac) }
        await fixture.finish()
    }

    @Test(arguments: ["cooldown", "installed build"]) func aWebChangeGoesBeforeAMacBuildThatWaits(_ obstacle: String) async throws {
        let (fixture, mac, web) = try await macAndWeb(.branchReady)
        if obstacle == "cooldown" {
            try await fixture.ledger.recordDeployment(.init(bootNonce: "last", incidentID: nil, batchID: "b", treeSHA: "t", bundleSHA256: "h", state: .healthy, issued: Date(), backlogItemKey: "k"))
        } else { fixture.runningCommit = String(repeating: "d", count: 40) }
        try await fixture.start()
        try await fixture.reach(.published, web)
        #expect(fixture.stages.log == ["web-build", "publish-branch web-batch"] && fixture.executor.run(mac)?.state == .branchReady)
        await fixture.finish()
    }

    // MARK: Drain

    @Test func newWorkWaitsForTheRestartButNotLongerThanTheLimit() async throws {
        let fixture = try await Fixture(["Fix", "Other"]), executor = fixture.executor
        executor.idleWindow = AutonomyRepairFixture.window(night: false)
        let id = try await fixture.store(.branchReady)
        let other = try await fixture.confirm("Other", files: ["docs/other.md"])
        fixture.model.state.maxConcurrentAutonomousWorkers = 1
        // The build takes the only place first; the other item then finds the staged build.
        try await fixture.start()
        try await fixture.eventually { executor.run(id)?.state == .awaitingWindow }
        try await fixture.eventually { executor.waiting.contains { $0.itemKey == other.itemKey && $0.reason == .restart } || fixture.worked > 0 }
        if fixture.worked == 0 {
            #expect(fixture.deployment.isDrainingForAutonomousRestart && fixture.restarts.isEmpty)
        }
        let staged = try #require(executor.run(id))
        #expect(abs(try #require(fixture.deployment.drainDeadline).timeIntervalSince(try #require(staged.awaitingWindowSince)) - 2700) < 1)

        fixture.deployment.backlogDrain = 0
        executor.reconcile()
        try await fixture.eventually { executor.run(id)?.bootNonce == nil && !fixture.isStaged("nonce-1") && fixture.rolledBack == ["batch-1"] }
        #expect(executor.run(id)?.state == .branchReady && executor.run(id)?.windowWaitSince != nil && !fixture.deployment.isDrainingForAutonomousRestart && fixture.deployment.holder == nil)
        #expect(fixture.restarts.isEmpty)
        // The other item gets its turn, and the first one does not build again at once.
        try await fixture.eventually { fixture.worked == 1 }
        #expect(fixture.stages.builds == 1 && !fixture.isBreakerOpen)
        await fixture.finish()
    }

    @Test func aStagedBuildGoesOnAfterAnotherStart() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.awaitingWindow)
        try await fixture.start()
        try await fixture.reach(.restartIssued, id)
        #expect(fixture.restarts.map(\.bootNonce) == ["nonce"] && fixture.stages.builds == 0)
        await fixture.finish()

        // One that waited past its limit while the app was closed does not.
        let late = try await Fixture(), old = try await late.store(.awaitingWindow, since: Date().addingTimeInterval(-3600))
        try await late.start()
        try await late.eventually { late.executor.run(old)?.bootNonce == nil }
        #expect(late.restarts.isEmpty && !late.isStaged("nonce") && late.executor.run(old)?.state == .branchReady)
        await late.finish()
    }

    @Test func aBaseThatMovesDuringTheWaitEndsTheWindow() async throws {
        let fixture = try await Fixture()
        fixture.executor.idleWindow = AutonomyRepairFixture.window(night: false)
        let id = try await fixture.store(.awaitingWindow)
        try await fixture.start()
        try await fixture.look()
        #expect(fixture.executor.run(id)?.state == .awaitingWindow)
        try fixture.write("user.txt", "mine\n")
        let moved = try await fixture.commit("user")
        try await fixture.eventually { fixture.executor.run(id)?.bootNonce == "nonce-1" }
        // Every check ran again on the new base before the second build.
        #expect(fixture.stages.log == ["tests", "review", "build"] && fixture.stages.candidates.map(\.baseSHA) == [moved] && fixture.restarts.isEmpty)
        await fixture.finish()
    }

    // MARK: Stale base

    /// A commit on top of the base that no branch has yet.
    private func commitAside(_ fixture: Fixture, _ path: String) async throws -> String {
        try fixture.write(path, "mine\n")
        try await fixture.git(["add", "-A"])
        let tree = try await fixture.git(["write-tree"]), commit = try await fixture.git(["commit-tree", tree, "-p", fixture.base, "-m", path])
        try await fixture.git(["reset", "-q", "--hard"])
        return commit
    }

    /// The installed build has the newer commit, so without the rebase the run would wait for ever.
    @Test(arguments: ["main", "release"]) func aVerifiedBranchIsRebasedOntoItsOwnBaseBeforeTheBuild(_ branch: String) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.branchReady) { $0.baseBranch = branch }
        let moved = try await commitAside(fixture, "user.txt")
        if branch != "main" { try await fixture.git(["update-ref", "refs/heads/main", try await commitAside(fixture, "other.txt")]) }
        try await fixture.git(["update-ref", "refs/heads/" + branch, moved])
        fixture.runningCommit = moved; fixture.remote = moved
        try await fixture.start()
        let run = try await fixture.reach(.restartIssued, id)
        #expect(run.baseSHA == moved && run.hostRebases == 1 && fixture.stages.log == ["tests", "review", "build"] && fixture.stages.candidates.map(\.baseSHA) == [moved])
        #expect(try await AutonomyGit.changedFiles(from: moved, to: #require(run.candidateTree), in: fixture.repository.path).contains("user.txt") == false)
        await fixture.finish()
    }

    @Test func aBaseThatMovesRightBeforeTheRestartIsNoticed() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.awaitingWindow), moved = try await commitAside(fixture, "user.txt")
        let main = fixture.repository.appendingPathComponent(".git/refs/heads/main")
        var hasMoved = false
        // Asked only after the first look at the base.
        fixture.executor.readyForRestart = {
            if !hasMoved { hasMoved = true; try? Data((moved + "\n").utf8).write(to: main) }
            return true
        }
        fixture.runningCommit = moved
        try await fixture.start()
        let run = try await fixture.reach(.restartIssued, id)
        #expect(hasMoved && run.baseSHA == moved && run.hostRebases == 1 && !fixture.isStaged("nonce") && fixture.rolledBack == ["batch"])
        #expect(fixture.restarts.map(\.bootNonce) == ["nonce-1"] && fixture.stages.log == ["tests", "review", "build"])
        await fixture.finish()
    }

    @Test func theThirdMoveOfTheBaseGoesToTheUser() async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        executor.idleWindow = AutonomyRepairFixture.window(night: false)
        let id = try await fixture.store(.awaitingWindow)
        try await fixture.start()
        try await fixture.look()
        for round in 1...2 {
            try fixture.write("user.txt", "\(round)\n")
            let moved = try await fixture.commit("user")
            executor.reconcile()
            try await fixture.eventually { executor.run(id)?.bootNonce == "nonce-\(round)" }
            #expect(executor.run(id)?.hostRebases == round && executor.run(id)?.baseSHA == moved)
        }
        let before = try #require(executor.run(id))
        try fixture.write("user.txt", "3\n")
        try await fixture.commit("user")
        executor.reconcile()
        let stopped = try await fixture.reach(.quarantined, id)
        #expect(stopped.quarantineReason?.rawValue == "rebase_cap_exceeded" && stopped.candidateTree == before.candidateTree && stopped.clonePath != nil)
        #expect(stopped.bootNonce == nil && !fixture.isStaged("nonce-2") && fixture.stages.builds == 2 && fixture.restarts.isEmpty)
        await fixture.finish()
    }

    @Test func aVerifiedBranchWithoutARebaseLeftGoesToTheUser() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.branchReady) { $0.hostRebases = 2 }
        try fixture.write("user.txt", "mine\n")
        try await fixture.commit("user")
        try await fixture.start()
        #expect(try await fixture.reach(.quarantined, id).quarantineReason == .rebaseCapExceeded && fixture.stages.log.isEmpty)
        await fixture.finish()
    }

    @Test(arguments: [State.branchReady, .awaitingWindow]) fileprivate func aBranchThatConflictsWithItsNewBaseWaitsForTheUser(_ state: State) async throws {
        let fixture = try await Fixture(), executor = fixture.executor
        executor.idleWindow = AutonomyRepairFixture.window(night: false)
        let id = try await fixture.store(state)
        // A start takes back a staged build whose base moved before it.
        if state == .awaitingWindow { try await fixture.start(); try await fixture.look() }
        try fixture.write("Sources/App/Value.swift", "let value = 3\n")
        try await fixture.commit("user")
        if state == .branchReady { try await fixture.start() } else { executor.reconcile() }
        try await fixture.eventually { executor.run(id)?.deliveryMode == .branchOnly }
        try await fixture.look()
        let run = try #require(executor.run(id))
        #expect(run.state == .branchReady && run.lastFailureDetail?.hasPrefix("rebaseConflict") == true && run.baseSHA == fixture.base && run.hostRebases == nil)
        #expect(run.bootNonce == nil && !fixture.isStaged("nonce") && fixture.stages.log.isEmpty && fixture.worked == 0)
        await fixture.finish()
    }

    @Test func anUnpublishedInstalledBuildStillHoldsARebasedBranch() async throws {
        let fixture = try await Fixture(["Installed", "Next"]), executor = fixture.executor
        let installed = try await fixture.store(.installedUnpublished, title: "Installed"), id = try await fixture.store(.branchReady, title: "Next")
        try fixture.write("user.txt", "mine\n")
        let moved = try await fixture.commit("user")
        try await fixture.start()
        try await fixture.eventually { executor.deliveryNotices[fixture.project.id] == .installedBuildAhead || { executor.reconcile(); return false }() }
        let run = try #require(executor.run(id))
        #expect(run.state == .branchReady && run.baseSHA == moved && run.hostRebases == 1 && executor.run(installed)?.state == .installedUnpublished)
        #expect(fixture.stages.log == ["tests", "review"] && fixture.restarts.isEmpty)
        await fixture.finish()
    }

    @Test func aRefusedOrWithdrawnRestartWaitsAgain() async throws {
        let fixture = try await Fixture()
        var asked = 0
        fixture.model.requestAutonomousWatchdogRestart = { [weak fixture] in asked += 1; if asked > 1 { fixture?.restarts.append($0) }; return asked > 1 }
        let id = try await fixture.store(.awaitingWindow)
        try await fixture.start()
        try await fixture.reach(.restartIssued, id)
        #expect(asked == 2)
        fixture.executor.idleWindow = AutonomyRepairFixture.window(night: false)
        fixture.deployment.restartWithdrawn(try #require(fixture.restarts.first))
        try await fixture.reach(.awaitingWindow, id)
        #expect(fixture.isStaged("nonce"))
        await fixture.finish()
    }

    // MARK: Point of no return

    @Test func anEditDuringTheInstallationKeepsTheItemOpen() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.restartIssued)
        // The watched start is not confirmed yet, so the run stays where it is.
        fixture.model.autonomyWatchdog.boot = .init(arguments: ["--watchdog-boot-nonce", "nonce", "--watchdog-attempt", "1"])
        try await fixture.start()
        try fixture.write("BACKLOG.md", "- [ ] **Fix** [ready] — something else\n")
        try await fixture.look()
        let run = try #require(fixture.executor.run(id))
        #expect(run.state == .restartIssued && run.suppressHostClose)
        await fixture.executor.stopRun(id)
        #expect(fixture.executor.run(id)?.state == .restartIssued)

        fixture.model.autonomyWatchdog.boot = nil
        await fixture.deployment.deploymentHealthy("nonce")
        try await fixture.reach(.publishedClosePending, id)
        #expect(try String(contentsOf: fixture.repository.appendingPathComponent("BACKLOG.md"), encoding: .utf8).contains("something else"))
        await fixture.finish()
    }

    @Test(arguments: [false, true]) func onlyACrashDuringTheObservationIsAFailure(cleanQuit: Bool) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.restartIssued)
        fixture.executor.soak = 60
        await fixture.deployment.deploymentHealthy("nonce")
        // The start that watches the build does not take its own observation for a cut-off one.
        await fixture.executor.recover()
        #expect(fixture.executor.run(id)?.state == .postRestartSoak && !fixture.isBreakerOpen)
        if cleanQuit { await fixture.executor.noteCleanQuit() }
        #expect(try await fixture.ledger.backlogRun(id)?.cleanQuitRequested == cleanQuit)

        fixture.startAgain()
        try await fixture.start()
        let run = try await fixture.reach(.installedUnpublished, id)
        #expect(run.unpublishedReason == (cleanQuit ? "quit_during_soak" : "crashed_during_soak") && fixture.isBreakerOpen == !cleanQuit)
        #expect(try await fixture.reasons().contains("autonomyCircuitBreakerTripped") == !cleanQuit)
        #expect(fixture.stages.publications == 0)
        await fixture.finish()
    }

    @Test func anOrphanedSoakTaskDoesNotOutliveItsWorkspaceModel() async throws {
        weak var orphanedExecutor: Executor?
        weak var droppedModel: WorkspaceModel?
        do {
            let fixture = try await Fixture(), _ = try await fixture.store(.restartIssued)
            fixture.executor.soak = 1.0
            orphanedExecutor = fixture.executor
            droppedModel = fixture.model
            await fixture.deployment.deploymentHealthy("nonce")
            // Let `soakTask` enter `finishSoak` and suspend on `Task.sleep` before replacing the executor.
            try await Task.sleep(for: .milliseconds(50))
            // Simulates a crash that abandons the previous executor without calling `stop()`.
            fixture.startAgain()
            await fixture.finish(dropsModel: true)
        }
        // `WorkspaceModel` must be gone BEFORE the 1.0s soak timer fires.
        #expect(droppedModel == nil)
        // Let the soak sleep elapse past 1.0s: if `soakTask` retained the orphaned executor across `Task.sleep`,
        // waking after `WorkspaceModel` deallocation crashes on `unowned let model`.
        try await Task.sleep(for: .milliseconds(1200))
        #expect(orphanedExecutor == nil)
    }

    @Test func aQuitBeforeTheConfirmationStartsTheObservationAnew() async throws {
        let fixture = try await Fixture(), bundle = fixture.model.hostBundle.bundle
        try fixture.write("app", "new", in: bundle)
        let hash = try AutonomyWatchdog.bundleSHA256(at: bundle)
        fixture.running = hash
        let id = try await fixture.store(.restartIssued) { $0.bundleSHA256 = hash }
        try await fixture.ledger.recordDeployment(.init(bootNonce: "nonce", incidentID: nil, batchID: "batch", treeSHA: "t", bundleSHA256: hash, state: .cleanQuit, issued: Date(), backlogItemKey: "k"))
        try await fixture.start()
        try await fixture.reach(.published, id)
        #expect(!fixture.isBreakerOpen)
        await fixture.finish()
    }

    @Test(arguments: ["autonomy", "mode"]) func switchingOffDuringTheObservationKeepsTheBuildUnpublished(_ off: String) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.restartIssued)
        fixture.executor.soak = 60
        await fixture.deployment.deploymentHealthy("nonce")
        try await fixture.start()
        if off == "autonomy" { fixture.model.setCoordinatorAutonomyEnabled(false) } else { fixture.model.updateProjectAutonomyMode(fixture.project.id, .branchOnly) }
        let run = try await fixture.reach(.installedUnpublished, id)
        #expect(run.unpublishedReason == "autonomy_off" && fixture.stages.publications == 0 && !fixture.isBreakerOpen)
        // `reach` reads the ledger, which is written before the copy in memory.
        try await fixture.eventually { fixture.deployment.holder == nil }
        await fixture.finish()
    }

    @Test func aRemoteThatMovedDuringTheObservationIsNeverOverwritten() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.restartIssued)
        fixture.remote = String(repeating: "d", count: 40)
        await fixture.deployment.deploymentHealthy("nonce")
        let run = try await fixture.reach(.installedUnpublished, id)
        #expect(run.unpublishedReason == "remote_main_moved" && fixture.stages.publications == 0 && !fixture.isBreakerOpen)
        await fixture.finish()
    }

    @Test(arguments: [false, true]) func aSeriousIncidentCountsAgainstTheDeployment(afterPublication: Bool) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.restartIssued)
        if !afterPublication { fixture.executor.soak = 60 }
        await fixture.deployment.deploymentHealthy("nonce")
        try await fixture.reach(afterPublication ? .published : .postRestartSoak, id)
        // Older, minor and late ones have nothing to do with it.
        try await fixture.report(.p2, now: Date().addingTimeInterval(1))
        #expect(!fixture.isBreakerOpen)
        fixture.model.autonomyIntake.collect(.diagnosticError, .p1, code: "late", now: Date().addingTimeInterval(1900))
        await fixture.model.autonomyIntake.settle()
        #expect(!fixture.isBreakerOpen)
        fixture.model.autonomyIntake.collect(.diagnosticError, .p1, code: "new", now: Date().addingTimeInterval(60))
        try await fixture.eventually { fixture.isBreakerOpen }
        let run = try #require(try await fixture.ledger.backlogRun(id))
        #expect(afterPublication ? run.state == .published : run.state == .installedUnpublished && run.unpublishedReason == "serious_incident" && run.failureAttributed == true)
        #expect(fixture.stages.publications == (afterPublication ? 1 : 0))
        await fixture.finish()
    }

    enum Recent: CaseIterable { case single, train, published }
    @Test(arguments: Recent.allCases) func troubleAfterSeveralDeploymentsBlamesNone(_ recent: Recent) async throws {
        var fixture: Fixture, ids: [UUID], nonce = "nonce"
        if recent == .train { (fixture, ids) = try await Fixture.train(); nonce = "train-nonce" } else {
            fixture = try await Fixture(["Fix", "Other"]); ids = [try await fixture.store(.restartIssued)]
        }
        func record(_ nonce: String, minutesAgo: Double, item: String?) async throws {
            try await fixture.ledger.recordDeployment(.init(bootNonce: nonce, incidentID: nil, batchID: "b", treeSHA: "t", bundleSHA256: "h", state: .healthy, issued: Date().addingTimeInterval(-minutesAgo * 60), backlogItemKey: item))
        }
        try await record("old", minutesAgo: 31, item: "k"); try await record("way-back", minutesAgo: 5, item: nil)
        #expect(await fixture.deployment.attributionWindowDeploymentNonces(including: nonce) == [nonce])
        try await record("earlier", minutesAgo: 10, item: "k")
        #expect(await Set(fixture.deployment.attributionWindowDeploymentNonces(including: nonce)) == [nonce, "earlier"])

        fixture.executor.idleWindow = AutonomyRepairFixture.window(night: false)
        if recent != .published { fixture.executor.soak = 3600 }
        await fixture.deployment.deploymentHealthy(nonce)
        for id in ids { try await fixture.reach(recent == .published ? .published : .postRestartSoak, id) }
        var staged: UUID?
        if recent == .published {
            // The closed item is a commit of its own.
            try await fixture.eventually { fixture.executor.run(ids[0]) == nil }
            fixture.base = try await fixture.git(["rev-parse", "HEAD"])
            fixture.edits = ["Sources/App/Other.swift": "let other = 1\n"]
            staged = try await fixture.store(.awaitingWindow, title: "Other") { $0.bootNonce = "nonce-2"; $0.batchID = "batch-2" }
            try fixture.stages.staged("nonce-2")
            try await fixture.start()
            try await fixture.look()
            #expect(fixture.executor.run(try #require(staged))?.state == .awaitingWindow)
        }
        let restarts = fixture.restarts.count
        fixture.model.autonomyIntake.collect(.diagnosticError, .p1, code: "new", now: Date().addingTimeInterval(60))
        try await fixture.eventually { try await fixture.ledger.overviewEvent(episodeKey: "ambiguous-attribution:" + nonce) != nil }
        let event = try #require(try await fixture.ledger.overviewEvent(episodeKey: "ambiguous-attribution:" + nonce))
        #expect(event.needsAttention && event.tone == .critical && event.kind == .queueBlocked && fixture.isBreakerOpen)
        for id in ids where recent != .published {
            let run = try await fixture.reach(.installedUnpublished, id)
            #expect(run.unpublishedReason == Executor.ambiguousAttribution && run.failureAttributed != true && run.quarantineReason == nil && run.revertNonce == nil)
        }
        if let staged {
            // The staged build is gone; its change is checked again once autonomy goes on.
            try await fixture.reach(.queuedForVerify, staged)
            try await fixture.eventually { !fixture.isStaged("nonce-2") }
        }
        #expect(fixture.restarts.count == restarts)
        await fixture.finish()
    }

    // MARK: Watchdog

    @Test(arguments: [false, true]) func aBuildThatTheWatchdogTookBackWaitsForTheUser(crashed: Bool) async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.restartIssued), key = try #require(try await fixture.ledger.backlogRun(id)).itemKey
        let restart = AutonomousRestart(bootNonce: "nonce", incidentID: nil, batchID: "batch", treeSHA: "t", bundleSHA256: "hash", backlogItemKey: key)
        try await fixture.ledger.recordDeployment(.init(bootNonce: "nonce", incidentID: nil, batchID: "batch", treeSHA: "t", bundleSHA256: "hash", issued: Date(), backlogItemKey: key))
        if crashed {
            try fixture.write("rollback-report.json", #"{"reason": "crash_loop", "boot_nonce": "nonce", "timestamp": 5}"#, in: fixture.watchdog.folder)
            await fixture.model.ingestWatchdogReport(crashReports: fixture.root)
            #expect(fixture.watchdog.report() == nil)
        } else { await fixture.model.abandonAutonomousRestart(restart) }
        let run = try await fixture.reach(.quarantined, id)
        #expect(run.quarantineReason == .watchdogRolledBack && run.clonePath != nil && fixture.rolledBack == ["batch"])
        #expect(try await fixture.ledger.deployment("nonce")?.state == (crashed ? .rolledBack : .aborted))
        #expect(fixture.isBreakerOpen == crashed && fixture.stages.publications == 0 && fixture.deployment.holder == nil)
        await fixture.finish()
    }

    // MARK: The user's decisions

    @Test func theUserPublishesAnInstalledBuildAgain() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.installedUnpublished) { $0.unpublishedReason = "crashed_during_soak" }
        // The crash stopped autonomy; the user's own click still counts.
        fixture.model.state.autonomyCircuitBreaker = .init()
        fixture.model.state.autonomyCircuitBreaker?.trip()
        try await fixture.start()
        let attempted = try await fixture.git(["commit-tree", "HEAD^{tree}", "-p", "HEAD", "-m", "candidate"])
        fixture.isRemoteDown = true
        try fixture.write(".build/verification/batches/batch/publication-attempt.json", #"{"state":"pushing","plan":{"head":"\#(attempted)"}}"#)
        await #expect(throws: Executor.ActionFailure.uncertainPush) { try await fixture.executor.retryUnpublishedPublish(id) }
        #expect(fixture.stages.publications == 0)

        fixture.isRemoteDown = false
        fixture.stages.publication = .failure(.bundle("not_running"))
        await #expect(throws: Executor.ActionFailure.failed("bundle_not_running")) { try await fixture.executor.retryUnpublishedPublish(id) }
        #expect(fixture.executor.run(id)?.state == .installedUnpublished && fixture.executor.run(id)?.unpublishedReason == "bundle_not_running")
        fixture.stages.publication = .success("second")
        try await fixture.executor.retryUnpublishedPublish(id)
        let run = try await fixture.reach(.published, id)
        #expect(run.publishedCommit == "second" && fixture.stages.publications == 2)
        await fixture.finish()
    }

    @Test func theUserGoesBackToThePreviousBuild() async throws {
        let fixture = try await Fixture(), id = try await fixture.store(.installedUnpublished), executor = fixture.executor
        try await fixture.start()
        await #expect(throws: Executor.ActionFailure.noPreviousBuild) { try await executor.revertToPreviousBuild(id) }
        try fixture.write("app", "old", in: fixture.model.hostBundle.bundle.deletingLastPathComponent().appendingPathComponent(".replaced/\(AppIdentity.executableName)-nonce.app"))
        try await executor.revertToPreviousBuild(id)
        let restart = try #require(fixture.restarts.first)
        // It is no restart for the backlog, so it neither counts for the distance nor for the deployment.
        #expect(restart.backlogItemKey == nil && restart.bootNonce != "nonce" && executor.run(id)?.state == .installedUnpublished && executor.run(id)?.revertNonce == restart.bootNonce)
        #expect(try AutonomyWatchdog.bundleSHA256(at: fixture.watchdog.pendingBundle(restart.bootNonce)) == restart.bundleSHA256)
        await fixture.deployment.deploymentHealthy(restart.bootNonce)
        let run = try await fixture.reach(.quarantined, id)
        #expect(run.quarantineReason == .revertedByUser && fixture.rolledBack == ["batch"] && fixture.stages.publications == 0)
        await fixture.finish()
    }

    // MARK: Trains

    @Test func severalReadyBranchesShareOneBuildRestartAndPublication() async throws {
        let (fixture, ids) = try await Fixture.train(), runs = ids.compactMap(fixture.executor.run), train = try #require(runs.first?.trainID)
        #expect(runs.allSatisfy { $0.trainID == train && $0.batchID == "train-batch" } && fixture.stages.log == ["train-build"] && Set(fixture.stages.trains[0].map(\.incidentID)) == Set(ids))
        guard case .backlogTrain(train, let holders) = fixture.deployment.holder else { Issue.record("No train holds the lane"); return }
        #expect(Set(holders) == Set(ids) && !fixture.deployment.claimBuild(.incident(UUID())))
        // The restart is for the files of all three.
        let restart = try #require(fixture.restarts.first), files = try await AutonomyGit.changedFiles(from: fixture.base, to: restart.treeSHA, in: fixture.repository.path)
        #expect(["Alpha", "Beta", "Gamma"].allSatisfy { files.contains("Sources/App/\($0).swift") } && restart.backlogItemKey != nil)
        await fixture.deployment.deploymentHealthy("train-nonce")
        var commits: Set<String> = []
        for id in ids { commits.insert(try #require(try await fixture.reach(.published, id).publishedCommit)) }
        #expect(commits.count == 3 && fixture.stages.log == ["train-build", "train-publish train-batch"] && fixture.restarts.count == 1 && !fixture.isBreakerOpen)
        await fixture.finish()
    }

    @Test func aTrainTakesNoMoreRunsThanTheMacAllows() async throws {
        let (fixture, ids) = try await Fixture.runs(["Alpha", "Beta", "Gamma", "Delta", "Epsilon"], baseBranch: "release")
        fixture.stages.ridesTrains = true
        #expect(fixture.model.hostResources.maxBatchSize == 4)
        try await fixture.start()
        try await fixture.eventually { fixture.executor.runs.count { $0.state == .restartIssued } == 4 }
        try await fixture.look()
        let left = fixture.executor.runs.filter { $0.state == .branchReady }
        #expect(ids.count == 5 && left.count == 1 && left[0].trainID == nil && fixture.stages.trains.map(\.count) == [4] && fixture.stages.log == ["train-build"])
        await fixture.finish()
    }

    @Test func aTrainThatWasCutOffDuringItsBuildIsDiscardedOnce() async throws {
        let (fixture, ids) = try await Fixture.runs(["Alpha", "Beta", "Gamma"], in: .verifying) { $0.trainID = "train" }
        try await fixture.start()
        // Before anything new starts.
        #expect(fixture.stages.log.first == "train-discard cancelled" && fixture.stages.log.count { $0.hasPrefix("train-discard") } == 1)
        #expect(ids.allSatisfy { fixture.executor.run($0)?.trainID == nil })
        await fixture.finish()
    }

    @Test func aCutOffPublicationOfATrainKeepsTheCommitOfEachRun() async throws {
        let (fixture, ids) = try await Fixture.runs(["Alpha", "Beta", "Gamma"], in: .publishing) { $0.trainID = "train"; $0.batchID = "train-batch" }
        // The queue lost the record of the last one, so it gets the commit of the batch.
        let tasks = ids.enumerated().map { index, id in
            let task = index == 2 ? "other" : AutonomyVerificationRunner.trainTask("train", id)
            return #"{"id":"\#(task)","status":"published","batch_id":"train-batch","commit":"\#(String(repeating: String(index), count: 40))"}"#
        }
        try fixture.write(".build/verification/status.json", #"{"schemaVersion":1,"tasks":[\#(tasks.joined(separator: ","))]}"#)
        try await fixture.start()
        for (id, digit) in zip(ids, ["0", "1", "0"]) { #expect(try await fixture.reach(.published, id).publishedCommit == String(repeating: digit, count: 40)) }
        #expect(!fixture.stages.log.contains { $0.hasPrefix("train-publish") })
        await fixture.finish()
    }

    @Test func aSeriousRepairGoesBeforeATrain() async throws {
        let fixture = try await Fixture()
        fixture.model.autonomyEngine.hostProject = { [weak model = fixture.model] in model?.state.projects.first }
        fixture.model.state.autonomySelfHealingMode = .live
        #expect(!fixture.deployment.isSeriousRepairPending)
        try await fixture.report(.p0)
        try await fixture.eventually { fixture.deployment.isSeriousRepairPending }
        #expect(!fixture.deployment.claimBuild(.backlogTrain(trainID: "t", runIDs: [UUID(), UUID()])) && fixture.deployment.claimBuild(.incident(UUID())))
        await fixture.finish()
    }

    @Test func aMinorRepairLeavesTheLaneToASeriousOne() async throws {
        let fixture = try await Fixture()
        fixture.model.autonomyEngine.hostProject = { [weak model = fixture.model] in model?.state.projects.first }
        fixture.model.state.autonomySelfHealingMode = .live
        let minor = try await fixture.report(.p2), incident = try #require(try await fixture.ledger.incident(minor))
        let run = Run(incident: incident, projectID: fixture.project.id, createdAt: Date())
        #expect(try await fixture.ledger.claimBacklogRun(run) == .claimed)
        await fixture.executor.loadRuns()
        #expect(fixture.deployment.claimBuild(.incident(minor)))
        fixture.deployment.releaseBuild(.incident(minor))
        try await fixture.report(.p0, code: "serious")
        #expect(!fixture.deployment.claimBuild(.incident(minor)) && !fixture.deployment.claimFastLane(run))
        await fixture.finish()
    }

    @Test func aFailedTrainBuildGivesEachBranchABuildOfItsOwn() async throws {
        let (fixture, _) = try await Fixture.runs(["Alpha", "Beta"], baseBranch: "release")
        try await fixture.start()
        try await fixture.eventually { fixture.restarts.count == 1 }
        #expect(fixture.stages.builds == 1 && fixture.executor.runs.allSatisfy { $0.trainID == nil } && fixture.restarts[0].batchID == "batch-1")
        await fixture.finish()
    }

    @Test func aTrainThatDoesNotWorkGoesBackOnceToThePreviousBuild() async throws {
        let (fixture, ids) = try await Fixture.train()
        fixture.works = false
        await fixture.deployment.deploymentHealthy("train-nonce")
        try await fixture.eventually { fixture.restarts.count == 2 }
        let back = fixture.restarts[1]
        #expect(back.backlogItemKey == nil && ids.allSatisfy { fixture.executor.run($0)?.state == .installedUnpublished && fixture.executor.run($0)?.revertNonce == back.bootNonce })
        await fixture.deployment.deploymentHealthy(back.bootNonce)
        for id in ids { #expect(try await fixture.reach(.quarantined, id).quarantineReason == .trainReverted) }
        try await fixture.look()
        #expect(fixture.restarts.count == 2 && fixture.rolledBack == ["train-batch"] && fixture.isBreakerOpen && fixture.stages.log == ["train-build", "train-discard reverted"])
        await fixture.finish()
    }

    @Test func aTrainWithoutAPreviousBuildNeedsTheUser() async throws {
        let (fixture, ids) = try await Fixture.train(keepsPreviousBuild: false)
        fixture.works = false
        await fixture.deployment.deploymentHealthy("train-nonce")
        for id in ids { #expect(try await fixture.reach(.quarantined, id).quarantineReason == .trainEscalated) }
        let train = try #require(fixture.executor.run(ids[0])?.trainID)
        var event: OverviewAutonomyEvent?
        try await fixture.eventually { event = try await fixture.ledger.overviewEvent(episodeKey: "train-escalated:" + train); return event != nil }
        #expect(event?.tone == .critical && event?.needsAttention == true && fixture.isBreakerOpen && fixture.restarts.count == 1 && fixture.stages.log == ["train-build", "train-discard escalated"])
        await fixture.finish()
    }

    @Test func theOnlyRunToBlameLeavesItsTrain() async throws {
        let (fixture, ids) = try await Fixture.train()
        // The base of the running build holds the next one back.
        fixture.runningCommit = String(repeating: "f", count: 40)
        fixture.executor.blamedRun = { _, _ in ids[1] }
        fixture.works = false
        await fixture.deployment.deploymentHealthy("train-nonce")
        #expect(try await fixture.reach(.quarantined, ids[1]).quarantineReason == .trainFailureAttributed)
        for id in [ids[0], ids[2]] {
            let run = try await fixture.reach(.branchReady, id)
            #expect(run.trainID == nil && run.bootNonce == nil && run.batchID == nil)
        }
        try await fixture.look()
        #expect(fixture.restarts.count == 1 && !fixture.isBreakerOpen)
        await fixture.finish()
    }

    @Test func theTroubleNamesAtMostOneRunOfATrain() async throws {
        let (fixture, ids) = try await Fixture.train(), executor = fixture.executor
        let members = ids.compactMap(executor.run).map { run in var run = run; run.healthyAt = Date(timeIntervalSinceNow: -60); return run }
        func record(_ detail: String, _ code: String) async { _ = await fixture.model.autonomyIntake.commit { try await $0.record(.init(kind: .diagnosticError, severity: .p0, code: code, projectID: fixture.project.id, detail: detail), now: Date()).id } }
        await record("Fatal error in Beta.swift:3", "one"); await record("Alpha and Gamma", "two")
        await fixture.model.autonomyIntake.settle()
        try await fixture.eventually { fixture.model.autonomyIntake.incidents.contains { $0.code == "two" } }
        #expect(executor.blamedRun(members, "one") == ids[1] && executor.blamedRun(members, "two") == nil && executor.blamedRun(members, "none") == nil)
        await fixture.finish()
    }

    @Test func aCrashDuringTheObservationOfATrainGoesBackOnce() async throws {
        let (fixture, ids) = try await Fixture.train()
        fixture.executor.soak = 3600
        await fixture.deployment.deploymentHealthy("train-nonce")
        for id in ids { try await fixture.reach(.postRestartSoak, id) }
        fixture.startAgain()
        try await fixture.start()
        try await fixture.eventually { fixture.restarts.count == 2 }
        #expect(ids.allSatisfy { fixture.executor.run($0)?.unpublishedReason == Executor.trainReverting } && fixture.isBreakerOpen)
        // The way back was withdrawn, so only the user can help.
        fixture.deployment.restartWithdrawn(fixture.restarts[1])
        for id in ids { #expect(try await fixture.reach(.quarantined, id).quarantineReason == .trainEscalated) }
        #expect(fixture.restarts.count == 2)
        await fixture.finish()
    }

    @Test func aTrainGetsOneRestartEachWay() async throws {
        let fixture = try await Fixture(), deployment = fixture.deployment
        func add(_ nonce: String, item: String?, _ state: AutonomyDeploymentState) async throws {
            try await fixture.ledger.recordDeployment(.init(bootNonce: nonce, incidentID: nil, batchID: "b", treeSHA: "t", bundleSHA256: "h", state: state, issued: Date(), backlogItemKey: item))
        }
        try await add("0", item: "k", .aborted)
        #expect(await deployment.mayRestart(trainBatch: "b", rollsBack: false))
        try await add("1", item: "k", .healthy)
        let (deploys, rollsBack) = (await deployment.mayRestart(trainBatch: "b", rollsBack: false), await deployment.mayRestart(trainBatch: "b", rollsBack: true))
        #expect(!deploys && rollsBack)
        try await add("2", item: nil, .restartIssued)
        #expect(await !deployment.mayRestart(trainBatch: "b", rollsBack: true))
        await fixture.finish()
    }

    @Test func hostMainBacklogRunsNeverFormDuplicateBacklogTrain() async throws {
        let (fixture, ids) = try await Fixture.runs(["Alpha", "Beta"])
        fixture.stages.ridesTrains = true
        try await fixture.start()
        try await fixture.eventually { fixture.restarts.count == 1 }
        #expect(fixture.stages.log == ["build"] && fixture.stages.trains.isEmpty && ids.allSatisfy { fixture.executor.run($0)?.trainID == nil })
        await fixture.finish()
    }

    @Test func hostMainBacklogRunParksUnconditionallyWhenReleasePoolIsReady() async throws {
        let (fixture, ids) = try await Fixture.runs(["Alpha"])
        fixture.model.batchReleases.bootSettleDelay = .zero
        fixture.model.batchReleases.queueRetry = 3600
        fixture.model.batchReleases.start()
        try await fixture.eventually { fixture.model.batchReleases.isReady }
        #expect(fixture.model.batchReleases.takesBacklogRuns(of: fixture.project.id))
        try await fixture.start()
        try await fixture.eventually { fixture.executor.run(ids[0])?.poolEntryID != nil }
        let entryID = try #require(fixture.executor.run(ids[0])?.poolEntryID)
        let entry = try #require(try await fixture.ledger.batchPoolEntry(entryID))
        #expect(entry.sourceKind == .backlogAuto && fixture.stages.trains.isEmpty)
        await fixture.model.batchReleases.stop()
        await fixture.finish()
    }

    // MARK: Older builds and texts

    @Test func runsOfOlderAndNewerBuildsAreReadable() throws {
        // As the build before the full cycle wrote it.
        let id = UUID(), project = UUID()
        let old = #"{"runID":"\#(id)","itemKey":"k","projectID":"\#(project)","contentHash":"h","epoch":0,"state":"awaitingWindow","baseBranch":"main","baseSHA":"s","workerBaseSHA":"s","deliveryMode":"fullCycle","isSupersededContent":false,"suppressHostClose":false,"cleanQuitRequested":false,"createdAt":1,"updatedAt":1}"#
        var run = try JSONDecoder().decode(Run.self, from: Data(old.utf8))
        #expect(run.runID == id && run.state == .awaitingWindow && run.awaitingWindowSince == nil && run.unpublishedReason == nil && run.revertNonce == nil && run.gitIntegrity == nil)
        // What this build adds are optional keys, and a reason that an older build reads as unknown.
        let before = try #require(JSONSerialization.jsonObject(with: Data(old.utf8)) as? [String: Any]).keys
        run.awaitingWindowSince = Date(); run.unpublishedReason = "x"; run.revertNonce = "n"; run.gitIntegrity = "g"
        #expect(run.lastTestLog == nil && run.skippedReview == nil && run.evaluationSummary == nil && run.reviewQuotaWaitSince == nil)
        run.lastTestLog = "l"; run.skippedReview = true; run.evaluationSummary = "e"; run.reviewQuotaWaitSince = Date()
        #expect(run.windowFailureAttempts == nil && run.windowWaitSince == nil && run.installAttempts == nil)
        run.windowFailureAttempts = 1; run.windowWaitSince = Date()
        #expect(run.lastFailureDetail == nil)
        run.lastFailureDetail = "d"
        #expect(run.trainID == nil)
        run.trainID = "t"
        #expect(run.hostRebases == nil)
        run.hostRebases = 1
        let stored = try JSONEncoder().encode(run), after = try #require(JSONSerialization.jsonObject(with: stored) as? [String: Any]).keys
        #expect(try JSONDecoder().decode(Run.self, from: stored).trainID == "t")
        #expect(Set(after).subtracting(before) == ["awaitingWindowSince", "unpublishedReason", "revertNonce", "gitIntegrity", "lastTestLog", "skippedReview", "evaluationSummary", "reviewQuotaWaitSince",
                                                       "windowFailureAttempts", "windowWaitSince", "lastFailureDetail", "trainID", "hostRebases"] && Set(before).isSubset(of: after))
        #expect(try JSONDecoder().decode([AutonomyBacklogQuarantineReason].self, from: Data(#"["reason of a newer build"]"#.utf8)) == [.unknown])
        let fix = #"{"incidentID":"\#(id)","fingerprint":"f","workerBaseSHA":"s","baseSHA":"s"}"#
        #expect(try JSONDecoder().decode(AutonomyFixRun.self, from: Data(fix.utf8)).awaitingWindowSince == nil)
    }

    @Test func everyNewTextSpeaksBothLanguages() {
        typealias RunsView = AutonomyBacklogRunsView
        func check(_ name: String, _ text: (AppLanguage) -> String) {
            func isCyrillic(_ text: String) -> Bool { text.unicodeScalars.contains { (0x400...0x4FF).contains($0.value) } }
            #expect(isCyrillic(text(.russian)) && !isCyrillic(text(.english)) && !text(.english).isEmpty, "\(name)")
        }
        for notice in Executor.DeliveryNotice.allCases { check("\(notice)") { notice.localizedDescription(language: $0) } }
        for code in RunsView.unpublishedReasons + ["other"] { check(code) { RunsView.unpublishedReason(code, language: $0) } }
        #expect(RunsView.unpublishedReasons.contains(Executor.trainReverting) && RunsView.unpublishedReason(Executor.trainReverting, language: .english) != RunsView.unpublishedReason("other", language: .english))
        for reason in [AutonomyBacklogQuarantineReason.trainFailureAttributed, .trainReverted, .trainEscalated, .rebaseCapExceeded] { check("\(reason)") { reason.localizedDescription(language: $0) } }
        check("train escalated") { Executor.trainEscalatedTitle(language: $0) }
        check("train escalated detail") { Executor.trainEscalatedDetail(["1"], language: $0) }
        check("restart") { Executor.WaitReason.restart.localizedDescription(language: $0) }
        let deferral = AutonomyDeploymentCoordinator.FastLaneDeferral(reasonCode: AutonomyDeploymentCoordinator.fastLaneDeferredCode, laneState: "building", deadline: Date())
        check("fast lane") { Executor.WaitReason.fastLaneDeferred(deferral).localizedDescription(language: $0) }
        check("ambiguous attribution") { Executor.ambiguousAttributionTitle(language: $0) }
        check("ambiguous attribution detail") { Executor.ambiguousAttributionDetail(code: "x", deployments: 2, language: $0) }
        #expect(RunsView.unpublishedReasons.contains(Executor.ambiguousAttribution))
        check("soak") { AutonomyIncidentsView.stateLabel(.postRestartSoak, soakDuration: 180, language: $0) ?? "" }
        check("missed window") { Executor.missedWindowTitle("1", language: $0) }
        check("missed window detail") { Executor.missedWindowDetail(language: $0) }
        check("no previous build") { Executor.ActionFailure.noPreviousBuild.localizedDescription(language: $0) }
        check("delivery") { RunsView.automaticDeliveryTitle(language: $0) }
        check("web delivery") { RunsView.automaticDeliveryTitle(isWebOnly: true, language: $0) }
        let failures: [AutonomyVerificationFailure] = [.notAllowed("x"), .revoked, .boundary("x"), .git("x"), .files("x"), .staleBase, .tampered, .queueBusy, .noTests, .nodeModulesMismatch, .slotDisplaced,
                                                       .remoteUnreachable, .testsFailed(log: "x"), .commandFailed(status: 1, log: "x"), .timedOut, .processesAlive, .bundle("x"), .uncertain("x")]
        for failure in failures {
            check(failure.code) { failure.localizedDescription(language: $0) }
            check("action " + failure.code) { Executor.ActionFailure.from(failure).localizedDescription(language: $0) }
            #expect(!Executor.ActionFailure.from(failure).localizedDescription(language: .english).contains(failure.code))
        }
        check("merge delivery") { RunsView.automaticDeliveryTitle(isSwitchboard: false, language: $0) }
        check("merge wait") { RunsView.mergeWaitNote(.uncommittedChanges, language: $0) }
        check("failure note") { RunsView.failureNote("x", language: $0) }
        check("published") { Executor.publishedTitle("1", language: $0) }
        check("published detail") { Executor.publishedDetail(language: $0) }
        check("merged") { Executor.mergedTitle("1", branch: "main", language: $0) }
        for flag in [true, false] { check("merged detail") { Executor.mergedDetail(isPushed: flag, language: $0) } }
        check("web published") { Executor.webPublishedTitle("1", language: $0) }
        check("web published detail") { Executor.webPublishedDetail(language: $0) }
        check("drain") { RunsView.drainNote(language: $0) }
        check("item") { RunsView.keepsItemNote(language: $0) }
        var run = Run(itemKey: "k", projectID: UUID(), contentHash: "h", state: .installedUnpublished, baseBranch: "main", baseSHA: "s", createdAt: Date())
        run.unpublishedReason = "autonomy_off"
        var stopped = run
        stopped.state = .quarantined
        for (reason, title) in [(AutonomyBacklogQuarantineReason.testsFailed, "Fix & Merge with Agent"), (.mergeConflict, "Fix & Merge with Agent"), (.protectedPathViolation, "Retry"), (.cloneTampered, "Retry"), (.unsafeFiles, "Retry")] {
            stopped.quarantineReason = reason
            check("retry \(reason)") { RunsView.retryTitle(stopped, language: $0) }
            #expect(RunsView.retryTitle(stopped, language: .english) == title)
        }
        #expect(RunsView.needsAttention(run) && !RunsView.isActive(run.state) && RunsView.stopReason(run) == RunsView.unpublishedReason("autonomy_off"))
    }
}
