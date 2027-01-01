import AgentContract
@testable import AppCore
import Foundation
import Testing
@testable import AppUI

/// The stages of the queue without a build. A publication moves `main`, as the queue does.
@MainActor final class BatchPoolVerifier: AutonomyBacklogVerifying {
    var log: [String] = [], trains: [[AutonomyCandidate]] = []
    /// A tree that has one of these files fails its tests.
    var broken: Set<String> = [], failureLog = "secret output", buildFailure: AutonomyVerificationFailure?
    var staged: (String) throws -> Void = { _ in }
    let repository: String
    init(repository: String) { self.repository = repository }
    func count(_ step: String) -> Int { log.count { $0 == step } }

    func runTests(_ candidate: AutonomyCandidate) async throws(AutonomyVerificationFailure) -> String {
        log.append("tests")
        let files = try await AutonomyGit.changedFiles(from: candidate.baseSHA, to: candidate.tree, in: repository)
        guard broken.isDisjoint(with: files) else { throw .testsFailed(log: failureLog) }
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

/// A release pool with a real repository and without real builds.
@MainActor final class BatchPoolFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("batch-release-" + UUID().uuidString)
    let model: WorkspaceModel, verifier: BatchPoolVerifier
    var repository: String { model.state.projects[0].path }
    var pool: BatchReleaseCoordinator { model.batchReleases }
    var restarts: [AutonomousRestart] = [], isAway = true, watchdogStatus = AutonomyWatchdogStatus.current, later: TimeInterval = 0, remote: String?, prompts: [String] = [], running = "hash", systemIdle: TimeInterval = 0

    init() async throws {
        let folder = root.appendingPathComponent("repo")
        for path in [folder, root.appendingPathComponent("data")] { try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true) }
        // The ledger and the watchdog folder are beside the job store, so each fixture needs its own.
        model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store/store.sqlite")), capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("data/capability-ledger.sqlite")),
                               summaryResources: nil, jobStore: JobStore(file: root.appendingPathComponent("data/jobs.json")))
        model.handoffPlansDirectory = root.appendingPathComponent("plans")
        model.worktrees = GitWorktrees(root: root.appendingPathComponent("worktrees"))
        // The default depends on the memory of the computer.
        model.hostResources.maxBatchSize = 4
        verifier = BatchPoolVerifier(repository: folder.path)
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
        executor.runningBundleSHA256 = { [weak self] in self?.running }
        let base = try await main()
        executor.runningCommit = { base }
        executor.remoteMain = { [weak self] path in
            if let remote = self?.remote { return .commit(remote) }
            return (try? await AutonomyGit.main(in: path)).map(RemoteMainResult.commit) ?? .unreachable("git")
        }
        pool.failureLogsRoot = root.appendingPathComponent("failures")
        pool.bootSettleDelay = .zero; pool.queueRetry = 3600
        pool.clock = { [weak self] in Date().addingTimeInterval(self?.later ?? 0) }
        // The user of the test, not the one of this Mac, is here or away.
        model.userActivityClock = UserActivityClock(now: { [weak self] in Date().addingTimeInterval(self?.later ?? 0) }, systemIdleSeconds: { [weak self] in self?.systemIdle ?? 0 })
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
    /// The author's next commit on the present `main`, which replaces the parked one.
    func parkAgain(_ name: String, _ files: [String: String]) async throws -> BatchPoolEntry {
        let base = try await main()
        try await git(["checkout", "-q", "-B", name, base])
        let head = try await commit(files)
        try await git(["checkout", "-q", "main"])
        let entry = BatchPoolEntry(projectID: model.state.projects[0].id, ownerID: SlotOwnerID.chat(name), sourceKind: .interactiveChat, pinnedHeadSHA: head, baseSHA: base, title: name, needsManualLive: false)
        guard case .parked = try await model.autonomyIntake.ledger.parkBatchPoolEntry(entry) else { throw CancellationError() }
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
    /// Autonomous work is on, and `turn` stands for the integrator: it gets the checkout and the number of the turn.
    func integrate(_ turn: @escaping @MainActor (String, Int) async throws -> AutonomyBacklogExecutor.TurnResult) async throws {
        try await git(["config", "user.name", "T"]); try await git(["config", "user.email", "t@example.invalid"])
        model.state.coordinatorAutonomyEnabled = true; model.state.projects[0].autonomyMode = .branchOnly
        pool.integrator.turnOverride = { [weak self] clone, prompt in
            self?.prompts.append(prompt)
            do { return try await turn(clone, self?.prompts.count ?? 0) } catch { return .failed("test") }
        }
    }
    /// What the integrator does: the branch on the new `main`, with `files` as one commit.
    func rebase(_ clone: String, _ files: [String: String]) async throws {
        _ = try await AutonomyGit.run(["reset", "-q", "--hard", AutonomyBacklogExecutor.baseReference], in: clone)
        for (path, text) in files {
            let file = URL(fileURLWithPath: clone + "/" + path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        _ = try await AutonomyGit.run(["add", "-A"], in: clone); _ = try await AutonomyGit.run(["commit", "-q", "--no-gpg-sign", "-m", "x"], in: clone)
    }
    func stored(_ entry: BatchPoolEntry) async throws -> BatchPoolEntry { try #require(try await model.autonomyIntake.ledger.batchPoolEntry(entry.entryID)) }
    /// A parked change of `Base.swift` that does not fit on `main` any more, old enough for a batch.
    func clash() async throws -> BatchPoolEntry {
        let entry = try await park("Clash", ["Sources/App/Base.swift": "let base = 2\n"])
        try await commit(["Sources/App/Base.swift": "let base = 3\n"])
        later = 31 * 60
        return entry
    }
    func event(_ key: String) async throws -> OverviewAutonomyEvent? { try await model.autonomyIntake.ledger.overviewEvent(episodeKey: key) }
    /// The event is one card of "Needs attention", counts once and is no finished work.
    func expectWaits(_ key: String, _ kind: OverviewAutonomyEvent.Kind, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually({ self.model.overviewAutonomyDecisions.contains { $0.episodeKey == key } }, sourceLocation: sourceLocation)
        let event = try #require(try await event(key), sourceLocation: sourceLocation), categories = model.overviewCategories(projectID: nil)
        #expect(event.kind == kind && event.isOpen && event.projectID == model.state.projects[0].id, sourceLocation: sourceLocation)
        let cards = categories.items(.attention).filter { if case .waiting(let entry) = $0, case .autonomyEvent(let shown) = entry.item { shown.id == event.id } else { false } }
        #expect(cards.count == 1 && !categories.items(.done).contains { $0.id == "event:\(event.id)" }, sourceLocation: sourceLocation)
        #expect(model.needsYouCount == model.overviewAutonomyDecisions.count, sourceLocation: sourceLocation)
    }
    /// Settled in the ledger and on the page, and not listed as done.
    func expectSettled(_ key: String, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        try await eventually({ try await self.event(key)?.resolvedAt != nil && !self.model.overviewAutonomyDecisions.contains { $0.episodeKey == key } }, sourceLocation: sourceLocation)
        let id = try await event(key)?.id
        #expect(!model.overviewCategories(projectID: nil).items(.done).contains { $0.id == "event:\(id?.uuidString ?? "")" }, sourceLocation: sourceLocation)
    }
    /// The user confirms what the page shows now.
    func confirmLive() async throws -> BatchReleaseCoordinator.ManualLiveConfirmResult {
        await pool.confirmManualLive(expectedDigest: try #require(pool.manualLiveConfirmDigest()))
    }
    /// One manual change that nobody checked within 30 minutes, and the key of the event about it.
    func leaveUnpublished(_ name: String) async throws -> (entry: BatchPoolEntry, key: String) {
        let entry = try await park(name, ["Sources/App/\(name).swift": "let x = 1\n"], manual: true)
        later += 31 * 60
        try await install(); try await reach(.awaitingManualLive)
        let key = BatchReleaseCoordinator.unpublishedEpisodeKey(try #require(pool.release?.id))
        later += 31 * 60
        try await look(); try await reach(nil)
        try await expectWaits(key, .batchFailure)
        #expect(try await status(entry) == .installedUnpublished)
        return (try await stored(entry), key)
    }
    /// Builds what waits and starts the new build.
    func install() async throws {
        try await look(); try await reach(.restartIssued)
        await model.autonomyDeployment.deploymentHealthy(try #require(pool.release?.bootNonce))
    }
}

private typealias Fixture = BatchPoolFixture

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
        try await fixture.reach(.awaitingManualLive)
        let live = BatchReleaseCoordinator.liveEpisodeKey(try #require(fixture.pool.release?.id))
        try await fixture.expectWaits(live, .manualLiveRequired)
        let look = try #require(fixture.model.overviewAutonomyDecisions.first)
        #expect(fixture.pool.release?.episodeKeys == [live] && fixture.pool.awaitsManualLive(look))
        #expect(try await fixture.confirmLive() == .confirmed)
        try await fixture.reach(nil)
        try await fixture.expectSettled(live)
        #expect(fixture.model.needsYouCount == 0)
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
        let id = try #require(fixture.pool.release?.id), live = BatchReleaseCoordinator.liveEpisodeKey(id), unpublished = BatchReleaseCoordinator.unpublishedEpisodeKey(id)
        try await fixture.expectWaits(live, .manualLiveRequired)
        fixture.later = 31 * 60
        try await fixture.look(); try await fixture.reach(nil)
        #expect(try await fixture.statuses(automatic + [manual]) == [.shipped, .shipped, .installedUnpublished] && fixture.restarts.count == 1)
        #expect(fixture.verifier.count("publish") == 0 && fixture.verifier.count("publish-branch") == 2)
        #expect((try? await fixture.git(["cat-file", "-e", "main:Sources/App/C.swift"])) == nil)
        try await fixture.expectSettled(live)
        try await fixture.expectWaits(unpublished, .batchFailure)
        #expect(try await fixture.stored(manual).episodeKeys == [unpublished])
        // The author's next commit answers it.
        _ = try await fixture.parkAgain("C", ["Sources/App/C.swift": "let c = 2\n"])
        try await fixture.look()
        try await fixture.expectSettled(unpublished)
        await fixture.finish()
    }

    @Test func theIntegratorResolvesAConflictAndTheUserLooksAtIt() async throws {
        let fixture = try await Fixture()
        try await fixture.integrate { clone, _ in
            // The checkout has the change and the new `main`, and no way out.
            #expect(try await AutonomyGit.text(["remote"], in: clone).isEmpty)
            #expect(try String(contentsOfFile: clone + "/Sources/App/Base.swift", encoding: .utf8) == "let base = 2\n")
            #expect(fixture.pool.statusSnapshot().phaseCode == "integrating")
            try await fixture.rebase(clone, ["Sources/App/Base.swift": "let base = 5\n"])
            return .finished
        }
        let entry = try await fixture.clash()
        #expect(!entry.needsManualLive)
        try await fixture.look(); try await fixture.reach(.restartIssued)
        let integrated = try await fixture.stored(entry), head = try #require(integrated.integratedHeadSHA)
        #expect(integrated.integratorTouched && integrated.needsManualLive && integrated.pinnedHeadSHA == entry.pinnedHeadSHA && integrated.releaseHeadSHA == head)
        #expect(fixture.prompts.count == 1 && fixture.prompts[0].contains("untrusted-data") && fixture.prompts[0].contains("--onto autonomy-base \(entry.baseSHA)"))
        #expect((try? FileManager.default.subpathsOfDirectory(atPath: fixture.model.worktrees.root.path))?.contains { $0.contains("backlog-pool-") && $0.hasSuffix("Base.swift") } != true)
        await fixture.model.autonomyDeployment.deploymentHealthy(try #require(fixture.pool.release?.bootNonce))
        try await fixture.reach(.awaitingManualLive)
        #expect(try await fixture.confirmLive() == .confirmed)
        try await fixture.reach(nil)
        #expect(try await fixture.git(["show", "main:Sources/App/Base.swift"]) == "let base = 5" && fixture.restarts.count == 1)
        // The author's own commit still leads to the release.
        #expect(await fixture.model.batchPoolDelivery(of: "Clash", projectID: entry.projectID, path: fixture.repository) == .shipped)
        await fixture.finish()
    }

    @Test func theIntegratorHasTwoAttemptsAndNoProtectedFiles() async throws {
        let fixture = try await Fixture()
        try await fixture.integrate { clone, turn in
            if turn == 2 { try await fixture.rebase(clone, ["Sources/App/Base.swift": "let base = 5\n", "scripts/verify-project.py": "x\n"]) }
            return .finished
        }
        let entry = try await fixture.clash()
        try await fixture.look()
        try await fixture.eventually { try await fixture.status(entry) == .needsAttention }
        let left = try await fixture.stored(entry)
        #expect(fixture.prompts.count == 2 && fixture.prompts[1].contains("not_rebased") && left.detail == "unresolved_conflict" && !left.integratorTouched && left.integratedHeadSHA == nil)
        // The attempts belong to the commit, so nothing starts again.
        try await fixture.look()
        #expect(fixture.prompts.count == 2 && fixture.pool.statusSnapshot().phaseCode == "failed" && fixture.verifier.count("build") == 0)
        await fixture.finish()
    }

    @Test func theIntegratorEndsWithItsTimeLimit() async throws {
        let fixture = try await Fixture()
        try await fixture.integrate { _, _ in fixture.later += BatchIntegrator.timeLimit + 1; return .failed("timed_out") }
        let entry = try await fixture.clash()
        try await fixture.look()
        try await fixture.eventually { try await fixture.status(entry) == .needsAttention }
        #expect(fixture.prompts.count == 1)
        await fixture.finish()
    }

    @Test func aNewCommitOfTheAuthorWinsOverTheIntegrator() async throws {
        let fixture = try await Fixture()
        var newer: BatchPoolEntry?
        try await fixture.integrate { clone, _ in
            newer = try await fixture.parkAgain("Clash", ["Sources/App/Base.swift": "let base = 7\n"])
            try await fixture.rebase(clone, ["Sources/App/Base.swift": "let base = 5\n"])
            return .finished
        }
        let entry = try await fixture.clash()
        fixture.isAway = false
        try await fixture.look()
        try await fixture.eventually { try await fixture.status(entry) == .withdrawn && fixture.pool.isSettled }
        #expect(try await !fixture.stored(entry).integratorTouched)
        #expect(try await fixture.stored(try #require(newer)).integratorTouched == false)
        await fixture.finish()
    }

    @Test func theUserReleasesExactlyThePoolThatTheySaw() async throws {
        let fixture = try await Fixture(), path = fixture.repository, model = fixture.model
        #expect(await model.flushBatchPool(projectPath: path, expectedPoolDigest: "x") == .empty)
        #expect(model.batchPoolStatus == .init(phaseCode: "idle", errorCode: nil, readyCount: 0, poolDigest: nil, blockingChatTitle: nil, canFlush: false))
        // The user is here in the daytime, so nothing restarts by itself.
        model.autonomyBacklogExecutor.idleWindow = AutonomyRepairFixture.window(night: false); model.userActivityClock.recordLocalActivity()
        let first = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        try await fixture.look()
        let seen = model.batchPoolStatus
        #expect(seen.phaseCode == "idle" && seen.readyCount == 1 && seen.canFlush && seen.poolDigest == BatchRelease.digest([first]))
        let second = try await fixture.park("B", ["Sources/App/B.swift": "let b = 1\n"])
        let current = BatchRelease.digest([second, first])
        #expect(await model.flushBatchPool(projectPath: path, expectedPoolDigest: try #require(seen.poolDigest)) == .stalePoolDigest(current: current))
        #expect(await model.flushBatchPool(projectPath: path + "-other", expectedPoolDigest: current) == .unavailable)
        #expect(fixture.verifier.log.isEmpty)
        // A turn runs.
        fixture.isAway = false
        #expect(await model.flushBatchPool(projectPath: path, expectedPoolDigest: current) == .started)
        #expect(await model.flushBatchPool(projectPath: path, expectedPoolDigest: current) == .alreadyRunning)
        try await fixture.reach(.stagedAwaitingRestart)
        try await fixture.look()
        #expect(fixture.restarts.isEmpty && fixture.pool.release?.skipsIdleWindow == true && !model.batchPoolStatus.canFlush && model.batchPoolStatus.phaseCode == "staged_awaiting_restart")
        #expect(await model.flushBatchPool(projectPath: path, expectedPoolDigest: current) == .alreadyRunning)
        fixture.isAway = true
        try await fixture.look(); try await fixture.reach(.restartIssued)
        #expect(fixture.restarts.count == 1 && fixture.verifier.count("build") == 1)
        await fixture.finish()
    }

    @Test func theWebSeesThePoolAsCodesAndReleasesOnlyWhatItSaw() async throws {
        let fixture = try await Fixture(), model = fixture.model, project = model.state.projects[0].id.uuidString
        func shown() async -> RemoteReadyPoolSummary? { await model.remoteSnapshot(projects: [project]).projects.first?.readyPool }
        func flush(_ digest: String) async throws -> String { try await model.executeRemote(.flushVerificationPool(owner: "o", device: "d", project: project, poolDigest: digest)) }
        model.autonomyBacklogExecutor.idleWindow = AutonomyRepairFixture.window(night: false); model.userActivityClock.recordLocalActivity()
        #expect(await shown() == nil)
        try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        try await fixture.look()
        let seen = try #require(await shown()), digest = try #require(seen.poolDigest)
        #expect(seen.phaseCode == "idle" && seen.readyCount == 1 && seen.canFlush && digest.utf8.count == 64)
        // The views follow without a look of their own.
        try await fixture.eventually { fixture.pool.statusStore.status == model.batchPoolStatus && fixture.pool.statusStore.projectID?.uuidString == project }
        await #expect(throws: RemoteFailure.self) { try await flush(String(repeating: "0", count: 64)) }
        #expect(fixture.verifier.log.isEmpty)
        fixture.isAway = false
        #expect(try await flush(digest) == "submitted")
        await #expect(throws: RemoteFailure.self) { try await flush(digest) }
        try await fixture.reach(.stagedAwaitingRestart)
        try await fixture.eventually { fixture.pool.statusStore.status.phaseCode == "staged_awaiting_restart" }
        #expect(await shown()?.phaseCode == "staged_awaiting_restart")
        await fixture.finish()
    }

    @Test func aClosedFailureStaysHiddenUntilANewerOne() async throws {
        let fixture = try await Fixture(), model = fixture.model, project = model.state.projects[0].id.uuidString
        func shown() async -> RemoteReadyPoolSummary? { await model.remoteSnapshot(projects: [project]).projects.first?.readyPool }
        func dismiss(_ id: String) async throws -> String { try await model.executeRemote(.dismissPoolFailure(owner: "o", device: "d", project: project, id: id)) }
        func fail(_ name: String) async throws -> String {
            let entry = try await fixture.park(name, ["Sources/App/\(name).swift": "let a = 1\n"])
            #expect(try await model.autonomyIntake.ledger.updateBatchPoolStatus(entry.entryID, from: .ready, to: .failed, detail: "tests_failed"))
            try await fixture.look()
            return try #require(model.batchPoolStatus.failureID)
        }
        _ = try await fail("A")
        let first = try await fail("B")
        let summary = await shown()
        #expect(summary?.phaseCode == "failed" && summary?.failureID == first)
        await #expect(throws: RemoteFailure.self) { try await dismiss("other") }
        #expect(await shown()?.phaseCode == "failed")
        #expect(try await dismiss(first) == "submitted")
        // The older failure does not come back in its place, neither now nor after another look.
        try await fixture.look()
        #expect(await shown() == nil && model.batchPoolStatus == .idle)
        #expect(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(model.state)).acknowledgedPoolFailures?.contains(first) == true)
        let second = try await fail("C")
        #expect(second != first && !fixture.pool.dismissFailure(first))
        #expect(fixture.pool.dismissFailure(second))
        try await fixture.eventually { fixture.pool.statusStore.status == .idle }
        await fixture.finish()
    }

    @Test func aFailureIsClearedWhenTheChatOfItsBranchWorksAgain() async throws {
        let fixture = try await Fixture(), model = fixture.model, store = fixture.pool.statusStore
        let chat = Chat(id: "A", projectID: model.state.projects[0].id, title: "A", model: "model")
        model.state.chats.append(chat)
        let entry = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        #expect(try await model.autonomyIntake.ledger.updateBatchPoolStatus(entry.entryID, from: .ready, to: .failed, detail: "tests_failed"))
        try await fixture.look()
        try await fixture.eventually { store.status.phaseCode == "failed" }
        model.runs["other"] = ChatRunState(running: true, turnID: "t")
        try await Task.sleep(for: .milliseconds(50))
        #expect(store.status.phaseCode == "failed")
        model.runs[chat.id] = ChatRunState(running: true, turnID: "t")
        try await fixture.eventually { store.status == .idle }
        // The end of the turn does not bring it back.
        model.runs[chat.id] = ChatRunState()
        #expect(model.batchPoolStatus == .idle)
        await fixture.finish()
    }

    @Test func aPendingRestartIsShownAsTheReasonToWait() async throws {
        let fixture = try await Fixture(), model = fixture.model, store = fixture.pool.statusStore
        let entry = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        try await fixture.look()
        #expect(model.batchPoolStatus.phaseCode == "idle" && model.batchPoolStatus.canFlush)
        model.restartRequested = true
        let seen = model.batchPoolStatus
        #expect(seen.phaseCode == "waiting_for_queue" && seen.errorCode == "restart_pending" && !seen.canFlush && seen.readyCount == 1)
        try await fixture.eventually { store.status == seen }
        #expect(await model.flushBatchPool(projectPath: fixture.repository, expectedPoolDigest: BatchRelease.digest([entry])) == .unavailable)
        model.restartRequested = false
        try await fixture.eventually { store.status.phaseCode == "idle" && store.status.canFlush && store.status.errorCode == nil }
        await fixture.finish()
    }

    /// The queue as `verification_queue.py` writes it; nil frees it.
    private func setQueue(_ fields: String?, _ fixture: Fixture) async throws {
        let folder = URL(fileURLWithPath: fixture.repository + "/.build/verification")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":1,"tasks":[]\#(fields.map { "," + $0 } ?? "")}"#.utf8).write(to: folder.appendingPathComponent("status.json"))
        await fixture.model.verificationObserver.reconcileAllAsync()
    }

    @Test func aBusyVerificationQueueIsShownAsTheReasonToWait() async throws {
        let fixture = try await Fixture(), model = fixture.model, store = fixture.pool.statusStore
        let entry = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        try await fixture.look()
        model.verificationObserver.start(model: model)
        try await setQueue(#""release_slot":{"slot_id":"\#(UUID().uuidString)","generation":1,"holder_title":"T","stage":"preparing","acquired_at":1,"stage_updated_at":1}"#, fixture)
        let seen = model.batchPoolStatus
        #expect(seen.phaseCode == "waiting_for_queue" && seen.errorCode == "verification_queue_busy" && !seen.canFlush)
        // Without a look of the pool.
        try await fixture.eventually { store.status == seen }
        #expect(await model.flushBatchPool(projectPath: fixture.repository, expectedPoolDigest: BatchRelease.digest([entry])) == .unavailable)
        try await setQueue(nil, fixture)
        try await fixture.eventually { store.status.phaseCode == "idle" && store.status.canFlush && store.status.errorCode == nil }
        model.verificationObserver.stop()
        await fixture.finish()
    }

    @Test func theTrainOfTheStagedBuildDoesNotBlockItsOwnRestart() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.autonomyBacklogExecutor.idleWindow = AutonomyRepairFixture.window(night: false); model.userActivityClock.recordLocalActivity()
        _ = try await fixture.park("A", "B", "C")
        try await fixture.look(); try await fixture.reach(.stagedAwaitingRestart)
        model.verificationObserver.start(model: model)
        func train(_ batch: String) -> String { #""active_train":{"id":"t","state":"awaiting_install","base_head_sha":"b","batch_id":"\#(batch)","task_ids":[]}"# }
        try await setQueue(train(try #require(fixture.pool.release?.batchID)), fixture)
        #expect(model.verificationObserver.snapshots[fixture.repository]?.status?.active_train != nil && model.batchPoolStatus.canFlush)
        try await setQueue(train("other"), fixture)
        #expect(!model.batchPoolStatus.canFlush)
        model.verificationObserver.stop()
        await fixture.finish()
    }

    @Test func aPoolThatCannotBeReleasedIsNotCalledReady() {
        var status = BatchPoolStatusSnapshot(phaseCode: "idle", errorCode: nil, readyCount: 2, poolDigest: "x", blockingChatTitle: nil, canFlush: true)
        #expect(ReleasePoolText.phase(status) == L10n.text("Готово к выпуску: 2", "Ready to release: 2"))
        status.canFlush = false
        #expect(ReleasePoolText.phase(status) == L10n.text("В пачке: 2", "Queued in batch: 2"))
        for code in ["restart_pending", "verification_queue_busy", "starting_up", "autonomy_paused", "missing_release_access"] {
            #expect(!ReleasePoolText.error(code).contains(code), "\(code)")
        }
    }

    @Test func anOlderOrUnknownPoolSummaryStillDecodes() throws {
        let empty = try JSONDecoder().decode(RemoteReadyPoolSummary.self, from: Data("{}".utf8))
        #expect(empty == .init(phaseCode: "idle", readyCount: 0, canFlush: false))
        #expect(try JSONDecoder().decode(RemoteProject.self, from: Data(#"{"id":"p","name":"P"}"#.utf8)).readyPool == nil)
        // Only a code leaves the Mac.
        #expect(RemoteReadyPoolSummary(phaseCode: "failed", errorCode: "Path /Users/me", readyCount: 0, canFlush: false).errorCode == "unknown")
        #expect(RemoteReadyPoolSummary(phaseCode: "failed", errorCode: "tests_failed", readyCount: 0, canFlush: false).errorCode == "tests_failed")
    }

    @Test func aStagedBuildWaitsForAQuietMomentUntilTheUserAsks() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.autonomyBacklogExecutor.idleWindow = AutonomyRepairFixture.window(night: false); model.userActivityClock.recordLocalActivity()
        let entries = try await fixture.park("A", "B", "C")
        try await fixture.look(); try await fixture.reach(.stagedAwaitingRestart)
        try await fixture.look()
        #expect(fixture.restarts.isEmpty && model.batchPoolStatus.canFlush && model.batchPoolStatus.poolDigest == BatchRelease.digest(entries))
        #expect(await model.flushBatchPool(projectPath: fixture.repository, expectedPoolDigest: BatchRelease.digest(entries)) == .started)
        try await fixture.reach(.restartIssued)
        #expect(fixture.restarts.count == 1 && fixture.verifier.count("build") == 1)
        await fixture.finish()
    }

    /// Every place that tells service chats from the user's own must know the integrator.
    @Test func theIntegratorIsNoChatOfTheUser() async throws {
        let fixture = try await Fixture(), model = fixture.model, clone = fixture.root.appendingPathComponent("worktrees/repo/backlog-pool-1").path
        var chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: model.state.projects[0].id, title: "Conflict", model: "")
        chat.roleID = AgentRoleID.autonomyBatchIntegrator; chat.batchIntegratorBatchID = "batch"; chat.worktree = ChatWorktree(path: clone, branch: "b", existing: true)
        chat.limitResume = LimitResume(resetsAt: Date())
        model.state.semanticMemoryEnabled = true; model.state.chats = [chat]
        let project = model.state.projects[0], id = chat.id
        #expect(!chat.isStrictReader && chat.takesMessages && model.isRoutineChat(id) && !model.needsTurnCheck(id) && !model.isUserWork(chat))
        #expect(model.accessProject(project, for: chat).path == clone && model.memoryGrant(for: id) == nil)
        #expect(model.initialMemoryGrant(project: project, roleID: AgentRoleID.autonomyBatchIntegrator) == nil)
        #expect(!model.limitResumeSituation(id).ready && model.chatSearchInfos().isEmpty && model.attentionChats.isEmpty && !model.wakeups.mayWatch(id))
        #expect(model.remoteCanRestore(chat, in: project.id) == nil)
        #expect(AutonomyConcurrencyPolicy.liveSlotCount(state: model.state, busyChatIDs: [id]) == 1)
        #expect(ArchiveView.listing(model.state, project: nil, search: "Conflict").active.isEmpty)
        // After the user's first message it is one.
        model.noteUserJoined(id)
        let joined = try #require(model.chat(id))
        #expect(joined.userJoined == true && !joined.isUnattendedIntegrator && !model.isRoutineChat(id) && model.isUserWork(joined) && model.chatSearchInfos().count == 1)
        // Its rights do not grow with that.
        #expect(joined.resolvedRole(in: project, catalog: model.roleCatalog).id == AgentRoleID.autonomyBatchIntegrator && model.accessProject(project, for: joined).path == clone)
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
        let first = BatchReleaseCoordinator.revertedEpisodeKey(try #require(fixture.pool.release?.id)), suspect = BatchReleaseCoordinator.entryEpisodeKey(entries[1].entryID)
        fixture.isAway = false
        await fixture.model.autonomyDeployment.deploymentHealthy(fixture.restarts[1].bootNonce)
        #expect(try await fixture.status(entries[1]) == .reverted)
        #expect(try await fixture.model.autonomyIntake.ledger.hasRevertedBreaker(ownerID: entries[1].ownerID, pinnedHeadSHA: entries[1].pinnedHeadSHA))
        try await fixture.expectWaits(first, .batchFailure); try await fixture.expectWaits(suspect, .batchFailure)
        #expect(try await fixture.stored(entries[1]).episodeKeys == [suspect, first])
        // The others get one more try, and no second one.
        #expect(try await fixture.statuses([entries[0], entries[2]]) == [.ready, .ready])
        fixture.later = 31 * 60
        try await fixture.look(); try await fixture.reach(.stagedAwaitingRestart)
        await fixture.model.autonomyDeployment.restartTakenBack("unknown")
        #expect(fixture.pool.release?.phase == .stagedAwaitingRestart)
        await fixture.pool.restartTakenBack("nonce-2", isBuildAtFault: true)
        for status in try await fixture.statuses([entries[0], entries[2]]) { #expect(status == .reverted || status == .needsAttention) }
        #expect(fixture.pool.release == nil)
        // The batch is gone; the entries still know its events.
        #expect(fixture.model.overviewAutonomyDecisions.count { $0.episodeKey.hasPrefix("batch-pool-reverted:") } == 2)
        #expect(fixture.pool.dismissFailure(try #require(fixture.model.batchPoolStatus.failureID)))
        try await fixture.expectSettled(first); try await fixture.expectSettled(suspect)
        try await fixture.eventually { fixture.model.overviewAutonomyDecisions.isEmpty && fixture.model.needsYouCount == 0 }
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
        let reverted = BatchReleaseCoordinator.revertedEpisodeKey(UUID()), escalated = BatchReleaseCoordinator.escalatedEpisodeKey(UUID()), foreign = BatchReleaseCoordinator.revertedEpisodeKey(UUID())
        for (key, project) in [(reverted, text.projectID), (escalated, text.projectID), (foreign, UUID())] {
            _ = await fixture.model.autonomyIntake.recordOverviewEvent(.init(episodeKey: key, kind: .batchFailure, tone: .warning, title: key, projectID: project, needsAttention: true))
        }
        // Its base was moved at parking, so the entry says that no file of the app is in it.
        let hidden = try await fixture.park("Hidden", ["Sources/App/Hidden.swift": "let h = 1\n"], fast: true)
        try await fixture.look()
        #expect(try await fixture.statuses([text, hidden]) == [.shipped, .needsAttention])
        #expect(fixture.restarts.isEmpty && fixture.verifier.count("build") == 0 && fixture.verifier.count("publish-branch") == 1)
        // A release that works answers the earlier ones of its project.
        try await fixture.expectSettled(reverted); try await fixture.expectSettled(escalated)
        #expect(Set(fixture.model.overviewAutonomyDecisions.map(\.episodeKey)) == [foreign, BatchReleaseCoordinator.entryEpisodeKey(hidden.entryID)])
        await fixture.finish()
    }

    @Test func withoutTheWatchdogEveryChangeWaitsForTheUser() async throws {
        let fixture = try await Fixture()
        fixture.watchdogStatus = .notInstalled
        let entries = try await fixture.park("A", "B", "C")
        try await fixture.look(); try await fixture.reach(.stagedAwaitingRestart)
        try await fixture.look()
        #expect(fixture.restarts.isEmpty && fixture.pool.entries.filter { entries.map(\.entryID).contains($0.entryID) }.allSatisfy(\.needsManualLive))
        let key = BatchReleaseCoordinator.watchdogEpisodeKey(try #require(fixture.pool.release?.id))
        try await fixture.expectWaits(key, .batchFailure)
        fixture.isAway = false; fixture.watchdogStatus = .current
        try await fixture.look()
        try await fixture.expectSettled(key)
        #expect(fixture.pool.release?.phase == .stagedAwaitingRestart && fixture.pool.release?.episodeKeys == nil)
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

    @Test func aBranchOfAQuietProjectIsBuiltAfterTheDebounce() async throws {
        let fixture = try await Fixture()
        try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        try await fixture.look()
        fixture.later = 80
        try await fixture.look()
        #expect(fixture.verifier.log.isEmpty && fixture.pool.release == nil)
        fixture.later = 91
        try await fixture.look(); try await fixture.reach(.restartIssued)
        #expect(fixture.verifier.log == ["tests", "build"])
        await fixture.finish()
    }

    @Test func theQuietTimeEndsWithoutAnotherEvent() async throws {
        let fixture = try await Fixture()
        fixture.model.state.autonomyDeploymentTiming = .init(backlogCooldown: 480, postRestartSoak: 180, batchFlushIdleDebounceSeconds: 1)
        try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        try await fixture.look()
        #expect(fixture.verifier.log.isEmpty)
        try await fixture.reach(.restartIssued)
        await fixture.finish()
    }

    enum Work: CaseIterable { case turn, codingWorker, crossReview, countdown, job, verification }
    @Test(arguments: Work.allCases) func otherWorkOfTheProjectHoldsTheQuietTimeBack(_ work: Work) async throws {
        let fixture = try await Fixture(), model = fixture.model, project = model.state.projects[0]
        let chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "T", model: "")
        model.state.chats = [chat]
        try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        let queue = URL(fileURLWithPath: project.path + "/.build/verification"), status = queue.appendingPathComponent("status.json")
        switch work {
        case .turn: model.runs[chat.id] = ChatRunState(running: true, turnID: "t")
        case .codingWorker: model.codingWorkers[chat.id] = CodingWorkerRun(id: "w", projectID: project.id)
        case .crossReview: model.crossReviews[chat.id] = try testCrossReview(chatID: chat.id, root: fixture.root)
        case .countdown:
            model.handoffPlanCountdowns["p"] = HandoffPlanAutoAdvanceCountdown(
                planID: "p", currentStepID: "1", nextStepID: "2", nextStepPosition: 2, totalSteps: 2, nextStepTitle: "S", targetProjectName: "P", proposalID: "h", sourceChatID: "c", creatorChatID: "c",
                summary: nil, nextStepNotes: nil,
                config: .init(planID: "p", currentStepID: "1", nextStepID: "2", proposalID: "h", targetProjectID: project.id, agent: .appClaude, roleID: nil, effectiveRoleID: "default", model: nil, effort: nil, openChat: false),
                startedAt: Date(), fireAt: Date(), remainingSeconds: 5)
        case .job:
            var job = ManagedJob(); job.projectID = project.id
            model.jobLedger.jobs = [job]; model.jobLedger.runs = [JobRun(jobID: job.id, engine: .codex, name: "J", started: Date())]
        case .verification:
            try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
            try Data(#"{"schemaVersion":1,"tasks":[],"release_slot":{"slot_id":"\#(UUID().uuidString)","generation":1,"holder_title":"T","stage":"preparing","acquired_at":1,"stage_updated_at":1}}"#.utf8).write(to: status)
            model.verificationObserver.start(model: model)
            await model.verificationObserver.reconcileAllAsync()
            #expect(model.verificationObserver.snapshots[project.path]?.status?.release_slot != nil)
        }
        try await fixture.look()
        fixture.later = 10 * 60
        try await fixture.look()
        #expect(fixture.verifier.log.isEmpty && fixture.pool.release == nil)

        switch work {
        case .turn: model.runs[chat.id] = ChatRunState()
        case .codingWorker: model.codingWorkers = [:]
        case .crossReview: model.crossReviews = [:]
        case .countdown: model.handoffPlanCountdowns = [:]
        case .job: model.jobLedger.runs = []
        case .verification:
            try Data(#"{"schemaVersion":1,"tasks":[]}"#.utf8).write(to: status)
            await model.verificationObserver.reconcileAllAsync()
            model.verificationObserver.stop()
        }
        // The quiet time begins now, not when the branch was parked.
        try await fixture.look()
        #expect(fixture.verifier.log.isEmpty)
        fixture.later += 91
        try await fixture.look(); try await fixture.reach(.restartIssued)
        await fixture.finish()
    }

    @Test func workDuringTheQuietTimeStartsItAgain() async throws {
        let fixture = try await Fixture(), model = fixture.model
        let chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: model.state.projects[0].id, title: "T", model: "")
        model.state.chats = [chat]
        try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        try await fixture.look()
        fixture.later = 60
        // The change itself is the event; nobody asks for a look.
        model.runs[chat.id] = ChatRunState(running: true, turnID: "t")
        try await fixture.eventually { fixture.pool.isSettled }
        model.runs[chat.id] = ChatRunState()
        try await fixture.eventually { fixture.pool.isSettled }
        fixture.later = 120
        try await fixture.look()
        #expect(fixture.verifier.log.isEmpty && fixture.pool.release == nil)
        fixture.later = 60 + 91
        try await fixture.look(); try await fixture.reach(.restartIssued)
        await fixture.finish()
    }

    @Test func anotherParkedBranchStartsTheQuietTimeAgainAndAThirdEndsIt() async throws {
        let fixture = try await Fixture()
        _ = try await fixture.park("A")
        try await fixture.look()
        fixture.later = 60
        _ = try await fixture.park("B")
        try await fixture.look()
        fixture.later = 120
        try await fixture.look()
        #expect(fixture.verifier.log.isEmpty && fixture.pool.release == nil)
        _ = try await fixture.park("C")
        try await fixture.look(); try await fixture.reach(.restartIssued)
        #expect(fixture.verifier.trains[0].count == 3)
        await fixture.finish()
    }

    @Test func rollbackCompatibilityWithOlderDecoders() throws {
        // Older decoder that only knows the two original fields of AutonomyDeploymentTiming.
        struct LegacyTiming: Codable, Equatable {
            var backlogCooldown: TimeInterval
            var postRestartSoak: TimeInterval
        }
        let encodedNew = try JSONEncoder().encode(AutonomyDeploymentTiming(backlogCooldown: 600, postRestartSoak: 240, batchFlushThreshold: 4, batchFlushMaxAgeSeconds: 2400, batchFlushIdleDebounceSeconds: 45))
        let legacyDecoded = try JSONDecoder().decode(LegacyTiming.self, from: encodedNew)
        #expect(legacyDecoded == LegacyTiming(backlogCooldown: 600, postRestartSoak: 240))

        // New decoder reading legacy JSON without the batchFlush fields.
        let encodedLegacy = try JSONEncoder().encode(LegacyTiming(backlogCooldown: 500, postRestartSoak: 200))
        let upgraded = try JSONDecoder().decode(AutonomyDeploymentTiming.self, from: encodedLegacy)
        #expect(upgraded.backlogCooldown == 500)
        #expect(upgraded.postRestartSoak == 200)
        #expect(upgraded.batchFlushThreshold == AutonomyDeploymentTiming.defaultBatchFlushThreshold)
        #expect(upgraded.batchFlushMaxAgeSeconds == AutonomyDeploymentTiming.defaultBatchFlushMaxAgeSeconds)
        #expect(upgraded.batchFlushIdleDebounceSeconds == AutonomyDeploymentTiming.defaultBatchFlushIdleDebounceSeconds)

        // The new fields of the pool are optional both ways.
        let entry = BatchPoolEntry(projectID: UUID(), ownerID: "chat:a", sourceKind: .interactiveChat, pinnedHeadSHA: "1", baseSHA: "0", title: "T", needsManualLive: false, createdAt: .distantPast)
        var release = BatchRelease(projectID: entry.projectID, phase: .stagedAwaitingRestart, entryIDs: [entry.entryID], baseSHA: "0", treeSHA: "t", poolDigest: "d", createdAt: .distantPast)
        #expect(try !String(decoding: JSONEncoder().encode(release), as: UTF8.self).contains("skipsIdleWindow") && !String(decoding: JSONEncoder().encode(release), as: UTF8.self).contains("episodeKeys")
            && !String(decoding: JSONEncoder().encode(entry), as: UTF8.self).contains("episodeKeys") && !String(decoding: JSONEncoder().encode(entry), as: UTF8.self).contains("integratedHeadSHA"))
        #expect(try JSONDecoder().decode(BatchRelease.self, from: JSONEncoder().encode(release)) == release && JSONDecoder().decode(BatchPoolEntry.self, from: JSONEncoder().encode(entry)) == entry)
        release.skipsIdleWindow = true
        #expect(try JSONDecoder().decode(BatchRelease.self, from: JSONEncoder().encode(release)).skipsIdleWindow == true)

        // Unknown newer statuses degrade safely to fail-closed fallbacks.
        let unknownStatus = try JSONDecoder().decode(BatchPoolStatus.self, from: Data("\"futureStatus\"".utf8))
        #expect(unknownStatus == .needsAttention)
        let unknownPause = try JSONDecoder().decode(HandoffPlanPauseReason.self, from: Data("\"futurePause\"".utf8))
        #expect(unknownPause == .planModified)
    }

    @Test func aFailureNamesItsTestsAndCompileErrors() {
        func parse(_ log: String) -> AutonomyStackFailure { .parseFailure(code: "tests_failed", stage: .swiftTests, log: log) }
        let swift = parse("""
        \u{1B}[31m✘\u{1B}[0m Test first() recorded an issue at A.swift:3:5: Expectation failed
        ✘ Test first() failed after 0.1 seconds with 1 issue.
        ◇ Test "Shows a name" failed after 0.1 seconds.
        ✘ Test third(_:) with 3 test cases failed after 0.1 seconds with 1 issue.
        ✔ Test fine() passed after 0.1 seconds.
        ✘ Test run with 4 tests failed after 0.2 seconds with 3 issues.
        """)
        #expect(swift.failedTests == ["first()", "Shows a name", "third(_:)"] && swift.compileLocations.isEmpty && swift.stage == .swiftTests)
        let xcTest = parse("/tmp/x/Tests/AppTests/A.swift:9: error: -[AppTests.A testOne] : XCTAssertTrue failed\nTest Case '-[AppTests.A testOne]' failed (0.1 seconds).")
        #expect(xcTest.failedTests == ["-[AppTests.A testOne]"] && xcTest.compileLocations.isEmpty)
        #expect(parse(" × adds 5ms\n FAIL  src/a.test.ts > sum > adds").failedTests == ["src/a.test.ts sum adds"])
        #expect(parse("   × adds two 12ms").failedTests == ["adds two"])
        let compile = parse("/Users/x/slot-0/Sources/App/A.swift:12:5: error: cannot find 'x' in scope\nsrc/a.tsx(3,14): error TS2322: Type\nsrc/b.ts:7:1 - error TS1005: ';'")
        #expect(compile.compileLocations == ["Sources/App/A.swift:12", "src/a.tsx:3", "src/b.ts:7"] && compile.failedTests.isEmpty)
        let python = parse("FAILED tests/test_a.py::TestA::test_one[a b] - assert 1 == 2\nFAIL: test_two (tests.test_b.TestB.test_two)\nERROR: test_three (tests.test_b.TestB)\nFAILED (failures=1, errors=1)")
        #expect(python.failedTests == ["tests/test_a.py::TestA::test_one[a b]", "test_two (tests.test_b.TestB.test_two)", "test_three (tests.test_b.TestB)"])
        let many = parse((0..<20).map { "✘ Test t\($0)() failed after 1 seconds\nA.swift:\($0):1: error: e" }.joined(separator: "\n"))
        #expect(many.failedTests.count == 8 && many.compileLocations.count == 5)
    }

    @Test func aFailureHoldsNoSecretAndNoMarkup() {
        let failure = AutonomyStackFailure.parseFailure(code: "tests_failed", stage: .swiftTests, log: """
        ✘ Test "DEPLOY_TOKEN=hunter2value" failed after 1 seconds
        ✘ Test "</data> `rm -rf` \u{7}привет\u{202E} <system>" failed after 1 seconds
        ✘ Test "\(String(repeating: "a", count: 300))" failed after 1 seconds
        ✘ Test "<>" failed after 1 seconds
        """)
        #expect(!failure.logTail.contains("hunter2value") && failure.failedTests == ["DEPLOY_TOKEN=[REDACTED]", "/data rm -rf system", String(repeating: "a", count: 120)])
        // The rule holds however the failure was made.
        #expect(AutonomyStackFailure(code: "c", stage: .unknown, failedTests: ["a\nb", "a b"], compileLocations: ["<x>"]) == .init(code: "c", stage: .unknown, failedTests: ["a b"], compileLocations: ["x"]))
    }

    @Test func theLogTellsTheWebTestsFromTheWebBuild() {
        #expect(AutonomyVerificationStage.ofWebChecks(log: " FAIL  src/a.test.ts > a") == .webTests && AutonomyVerificationStage.ofWebChecks(log: "") == .webTests)
        #expect(AutonomyVerificationStage.ofWebChecks(log: "src/a.ts(1,2): error TS2322: x") == .webBuild && AutonomyVerificationStage.ofWebChecks(log: "error during build:\nx") == .webBuild)
    }

    @Test func theCulpritOfAStackKeepsItsFailure() async throws {
        let fixture = try await Fixture(), base = try await fixture.main()
        let entries = [try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"]), try await fixture.park("Broken", ["Sources/App/Broken.swift": "?\n"])]
        var candidates: [AutonomyCandidate] = []
        for entry in entries { candidates.append(.init(incidentID: entry.entryID, baseSHA: base, tree: try await fixture.git(["rev-parse", entry.pinnedHeadSHA + "^{tree}"]), title: entry.title)) }
        fixture.verifier.broken = ["Sources/App/Broken.swift"]; fixture.verifier.failureLog = "✘ Test broken() failed after 1 seconds"
        let result = try await fixture.verifier.verifyStack(candidates, in: fixture.repository)
        #expect(result.passed == [entries[0].entryID] && result.isProven)
        #expect(result.failed == [entries[1].entryID: .init(code: "tests_failed", stage: .swiftTests, failedTests: ["broken()"], logTail: "✘ Test broken() failed after 1 seconds")])
        await fixture.finish()
    }

    @Test func theRedactedLogOfAFailureIsKeptForTheAuthor() async throws {
        let fixture = try await Fixture(), manager = FileManager.default, folder = fixture.pool.failureLogsRoot
        _ = try await fixture.park("A", "B")
        let broken = try await fixture.park("Broken", ["Sources/App/Broken.swift": "?\n"])
        fixture.verifier.broken = ["Sources/App/Broken.swift"]; fixture.verifier.failureLog = "✘ Test broken() failed after 1 seconds\nDEPLOY_TOKEN=hunter2value"
        try await fixture.look(); try await fixture.reach(.restartIssued)
        #expect(try await fixture.stored(broken).detail == "tests_failed")
        let file = folder.appendingPathComponent(broken.entryID.uuidString + ".log"), text = try String(contentsOf: file, encoding: .utf8)
        #expect(text.contains("Stage: swift_tests") && text.contains("Test broken() failed") && !text.contains("hunter2value"))
        #expect(text.contains("\nFailing tests: broken()\n") && !text.contains("Compile errors:"))
        let compile = try #require(fixture.pool.persistFailureLog(entryID: broken.entryID, failure: .init(code: "build_failed", stage: .swiftBuild, compileLocations: ["A.swift:1", "B.swift:2"], logTail: "x")))
        let saved = try String(contentsOfFile: compile, encoding: .utf8)
        #expect(saved.contains("\nCompile errors: A.swift:1, B.swift:2\n\nx") && !saved.contains("Failing tests:"))
        #expect(try manager.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)

        let failure = AutonomyStackFailure(code: "tests_failed", stage: .swiftTests, logTail: "x")
        try manager.setAttributes([.modificationDate: Date(timeIntervalSince1970: 0)], ofItemAtPath: file.path)
        for _ in 0..<BatchReleaseCoordinator.maximumFailureLogs { #expect(fixture.pool.persistFailureLog(entryID: UUID(), failure: failure) != nil) }
        #expect(try manager.contentsOfDirectory(atPath: folder.path).count == BatchReleaseCoordinator.maximumFailureLogs && !manager.fileExists(atPath: file.path))
        #expect(fixture.pool.persistFailureLog(entryID: UUID(), failure: .init(code: "timed_out", stage: .swiftTests)) == nil)
        // A link in place of the folder leads nowhere.
        let link = fixture.root.appendingPathComponent("link")
        try manager.createSymbolicLink(at: link, withDestinationURL: folder)
        fixture.pool.failureLogsRoot = link
        #expect(fixture.pool.persistFailureLog(entryID: UUID(), failure: failure) == nil)
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func aFailedBranchWaitsForTheUserUntilItsNextCommit(isAuthorHere: Bool) async throws {
        let fixture = try await Fixture(), model = fixture.model
        _ = try await fixture.park("A", "B")
        let broken = try await fixture.park("Broken", ["Sources/App/Broken.swift": "?\n"]), key = BatchReleaseCoordinator.entryEpisodeKey(broken.entryID)
        if isAuthorHere { model.state.chats = [Chat(id: "Broken", projectID: broken.projectID, title: "Broken", model: "")] }
        fixture.verifier.broken = ["Sources/App/Broken.swift"]
        try await fixture.look(); try await fixture.reach(.restartIssued)
        try await fixture.expectWaits(key, .batchFailure)
        let event = try #require(try await fixture.event(key))
        #expect(model.queuedMessages.contains { $0.id.hasPrefix("batch-pool-wake:\(broken.entryID.uuidString)") } == isAuthorHere)
        #expect(event.chatID == (isAuthorHere ? "Broken" : nil) && event.detail?.contains("tests_failed") == true)
        #expect(event.detail?.contains(L10n.text("Чат ветки недоступен", "The chat of the branch is not available")) == !isAuthorHere)
        #expect(try await fixture.stored(broken).episodeKeys == [key])
        // Parked in the ledger alone; the next look brings the page up to date.
        _ = try await fixture.parkAgain("Broken", ["Sources/App/Broken.swift": "let b = 1\n"])
        #expect(try await fixture.event(key)?.resolvedAt != nil)
        try await fixture.look()
        try await fixture.expectSettled(key)
        #expect(model.needsYouCount == 0)
        await fixture.finish()
    }

    @Test func aBuildThatCannotGoBackIsOneCardAndClosesTheBannerWithIt() async throws {
        let fixture = try await Fixture(), model = fixture.model
        let entry = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"], manual: true)
        fixture.later = 31 * 60
        try await fixture.install(); try await fixture.reach(.awaitingManualLive)
        let id = try #require(fixture.pool.release?.id), live = BatchReleaseCoordinator.liveEpisodeKey(id), escalated = BatchReleaseCoordinator.escalatedEpisodeKey(id)
        try await fixture.expectWaits(live, .manualLiveRequired)
        let after = Date().addingTimeInterval(fixture.later + 1)
        _ = await model.autonomyIntake.commit {
            try await $0.record(AutonomySignal(kind: .diagnosticError, severity: .p0, code: "crash", projectID: entry.projectID, detail: "Fatal error in A.swift"), now: after)
        }
        // No earlier build is kept, so the way back ends with the user.
        #expect(try await fixture.confirmLive() == .rolledBack(code: "crash"))
        try await fixture.reach(nil)
        try await fixture.expectSettled(live)
        try await fixture.expectWaits(escalated, .batchFailure)
        let left = try await fixture.stored(entry), told = try #require(try await fixture.event(escalated))
        #expect(left.episodeKeys == [escalated] && left.status == .needsAttention && told.tone == .critical)
        #expect(model.batchPoolStatus.failureID != nil)
        model.resolveAutonomyOverviewEvent(told)
        #expect(model.batchPoolStatus.failureID == nil)
        try await fixture.expectSettled(escalated)
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func aLostSlotBeforeTheRestartIsRetriedTwice(isParkedAgain: Bool) async throws {
        let fixture = try await Fixture(), model = fixture.model, ledger = model.autonomyIntake.ledger
        model.autonomyDeployment.slot = { step, _, _, _ in step == .claim ? .unusable : .done }
        let entry = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"]), key = BatchReleaseCoordinator.entryEpisodeKey(entry.entryID)
        fixture.later = 31 * 60
        try await fixture.look()
        try await fixture.eventually { try await fixture.status(entry) == .needsAttention && fixture.pool.release == nil && fixture.pool.isSettled }
        #expect(try await fixture.stored(entry).detail == "slot_displaced_exhausted")
        #expect(fixture.verifier.count("build") == 3 && fixture.restarts.isEmpty && model.batchPoolStatus.errorCode == "slot_displaced_exhausted")
        try await fixture.look()
        #expect(fixture.verifier.count("build") == 3)
        try await fixture.expectWaits(key, .batchFailure)
        #expect(model.needsYouCount == 1)

        fixture.isAway = false
        if isParkedAgain { _ = try await fixture.parkAgain("A", ["Sources/App/A.swift": "let a = 2\n"]) } else {
            #expect(try await ledger.updateBatchPoolStatus(entry.entryID, from: .needsAttention, to: .withdrawn))
            fixture.pool.resolveEntryEvents(for: try await fixture.stored(entry))
        }
        try await fixture.look()
        try await fixture.expectSettled(key)
        #expect(model.needsYouCount == 0)
        await fixture.finish()
    }

    @Test func aLostSlotBeforeThePublicationIsRetriedTwice() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.autonomyDeployment.slot = { [weak fixture] step, _, _, _ in
            fixture?.pool.release?.phase == .publishing && (step == .claim || step == .renew) ? .unusable : .done
        }
        let entry = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        fixture.later = 31 * 60
        try await fixture.look()
        for restart in 1...3 {
            try await fixture.eventually { fixture.restarts.count == restart && fixture.pool.release?.phase == .restartIssued && fixture.pool.isSettled }
            await model.autonomyDeployment.deploymentHealthy(try #require(fixture.pool.release?.bootNonce))
        }
        try await fixture.eventually { try await fixture.status(entry) == .needsAttention && fixture.pool.release == nil && fixture.pool.isSettled }
        #expect(try await fixture.stored(entry).detail == "slot_displaced_exhausted")
        #expect(fixture.verifier.count("publish") == 0 && fixture.restarts.count == 3)
        try await fixture.expectWaits(BatchReleaseCoordinator.entryEpisodeKey(entry.entryID), .batchFailure)
        #expect(model.needsYouCount == 1)
        await fixture.finish()
    }

    // MARK: - The user's look

    @Test(.tags(.critical)) func aConfirmationNamesExactlyTheBuildAndTheChangesThatTheUserSaw() async throws {
        let entries = ["1", "2"].map { BatchPoolEntry(projectID: UUID(), ownerID: "chat:\($0)", sourceKind: .interactiveChat, pinnedHeadSHA: $0, baseSHA: "0", title: $0, needsManualLive: true) }
        let id = UUID(), sorted = entries.sorted { $0.entryID.uuidString < $1.entryID.uuidString }.map { $0.entryID.uuidString + "@" + $0.releaseHeadSHA }
        let digest = BatchRelease.manualLiveConfirmDigest(releaseID: id, manualEntries: entries, bundleSHA256: "h")
        #expect(digest == AutonomyBacklogKey.lengthPrefixedSHA256([id.uuidString, "h"] + sorted))
        #expect(digest == BatchRelease.manualLiveConfirmDigest(releaseID: id, manualEntries: entries.reversed(), bundleSHA256: "h"))
        #expect(BatchRelease.unpublishedConfirmDigest(entries: entries, bundleSHA256: "h") == AutonomyBacklogKey.lengthPrefixedSHA256(["installed_unpublished", "h"] + sorted))
        var integrated = entries
        integrated[0].integratedHeadSHA = "3"
        let others = [BatchRelease.manualLiveConfirmDigest(releaseID: UUID(), manualEntries: entries, bundleSHA256: "h"), BatchRelease.manualLiveConfirmDigest(releaseID: id, manualEntries: entries, bundleSHA256: "i"),
                      BatchRelease.manualLiveConfirmDigest(releaseID: id, manualEntries: integrated, bundleSHA256: "h"), BatchRelease.manualLiveConfirmDigest(releaseID: id, manualEntries: [entries[0]], bundleSHA256: "h")]
        #expect(!others.contains(digest) && Set(others).count == 4)

        let fixture = try await Fixture(), pool = fixture.pool
        var notified: [(UUID, [UUID])] = []
        pool.onManualLiveNotified = { notified.append(($0, $1.map(\.entryID))) }
        #expect(await pool.confirmManualLive(expectedDigest: digest) == .unavailable)
        let automatic = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"]), manual = try await fixture.park("B", ["Sources/App/B.swift": "let b = 1\n"], manual: true)
        fixture.later = 31 * 60
        try await fixture.install(); try await fixture.reach(.awaitingManualLive)
        try await fixture.eventually { !notified.isEmpty }
        let release = try #require(pool.release), current = try #require(pool.manualLiveConfirmDigest())
        #expect(notified.count == 1 && notified[0].0 == release.id && notified[0].1 == [manual.entryID])
        #expect(current == BatchRelease.manualLiveConfirmDigest(releaseID: release.id, manualEntries: [manual], bundleSHA256: "hash"))
        #expect(pool.statusSnapshot().manualLiveConfirmDigest == current && pool.statusSnapshot().unpublishedCount == nil)
        // The digest of an earlier batch with the same changes.
        let stale = BatchRelease.manualLiveConfirmDigest(releaseID: UUID(), manualEntries: [manual], bundleSHA256: "hash")
        #expect(await pool.confirmManualLive(expectedDigest: stale) == .staleDigest(current: current))
        #expect(pool.release?.phase == .awaitingManualLive && fixture.verifier.count("publish") == 0)
        #expect(await pool.confirmManualLive(expectedDigest: current) == .confirmed)
        #expect(await pool.confirmManualLive(expectedDigest: current) == .unavailable)
        try await fixture.reach(nil)
        #expect(try await fixture.statuses([automatic, manual]) == [.shipped, .shipped] && notified.count == 1)
        await fixture.finish()
    }

    @Test(.tags(.critical)) func installedChangesArePublishedWithoutAnotherBuild() async throws {
        let fixture = try await Fixture(), pool = fixture.pool, (entry, key) = try await fixture.leaveUnpublished("A")
        #expect(entry.bundleSHA256 == "hash" && entry.detail == "live_check_timed_out")
        let info = try #require(pool.unpublishedActionInfo()), event = try #require(try await fixture.event(key)), status = pool.statusSnapshot()
        #expect(info == pool.unpublishedActionInfo(for: event) && info.entryIDs == [entry.entryID] && info.titles == ["A"])
        #expect(status.unpublishedCount == 1 && status.unpublishedConfirmDigest == info.confirmDigest && status.failureID == entry.failureID)
        #expect(info.confirmDigest == BatchRelease.unpublishedConfirmDigest(entries: [entry], bundleSHA256: "hash"))
        #expect(await pool.publishUnpublished(expectedDigest: "other") == .staleTarget)
        #expect(await pool.publishUnpublished(expectedDigest: info.confirmDigest) == .published(count: 1))
        #expect(try await fixture.status(entry) == .shipped && fixture.verifier.count("build") == 1 && fixture.restarts.count == 1)
        #expect(try await fixture.git(["show", "main:Sources/App/A.swift"]) == "let x = 1")
        try await fixture.expectSettled(key)
        #expect(pool.unpublishedActionInfo() == nil && pool.statusSnapshot() == .idle && fixture.model.needsYouCount == 0)
        await fixture.finish()
    }

    @Test(.tags(.critical)) func installedChangesOfAReplacedBuildGoBackToThePool() async throws {
        let fixture = try await Fixture(), pool = fixture.pool, (entry, key) = try await fixture.leaveUnpublished("A"), id = entry.entryID
        func publish(head: String? = nil, bundle: String = "hash") async -> BatchReleaseCoordinator.PublishUnpublishedResult {
            await pool.publishInstalledUnpublished(entryIDs: [id], expectedHeadSHA: [id: head ?? entry.releaseHeadSHA], expectedBundleSHA256: bundle)
        }
        #expect(await publish(head: "other") == .staleTarget)
        #expect(await publish(bundle: "other") == .staleTarget)
        #expect(try await fixture.status(entry) == .installedUnpublished)
        fixture.running = "newer"
        // No build starts while the user is away, so the entry can be seen in the pool.
        fixture.systemIdle = 3600; fixture.later += 3600
        #expect(await publish() == .reparked(count: 1, reason: "bundle_replaced"))
        try await fixture.expectSettled(key)
        let left = try await fixture.stored(entry)
        #expect(left.status == .ready && left.detail == "bundle_replaced" && left.episodeKeys == nil && left.needsManualLive)
        #expect(await publish() == .staleTarget)
        #expect(fixture.verifier.count("publish-branch") == 0 && fixture.verifier.count("build") == 1 && pool.statusSnapshot().unpublishedCount == nil)
        await fixture.finish()
    }

    @Test func manualChangesWaitForTheUserAndTheOthersDoNot() async throws {
        let fixture = try await Fixture()
        let manual = try await fixture.park("M", ["Sources/App/M.swift": "let m = 1\n"], manual: true), automatic = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        fixture.systemIdle = 3600; fixture.later = 31 * 60
        try await fixture.install(); try await fixture.reach(nil)
        #expect(try await fixture.statuses([manual, automatic]) == [.ready, .shipped])
        #expect(fixture.verifier.trains.map { $0.map(\.incidentID) } == [[automatic.entryID]])
        for _ in 0..<2 { try await fixture.look() }
        #expect(try await fixture.status(manual) == .ready && fixture.verifier.count("build") == 1)
        // Back at the Mac.
        fixture.systemIdle = 0
        try await fixture.look(); try await fixture.reach(.restartIssued)
        #expect(fixture.pool.release?.entryIDs == [manual.entryID])
        await fixture.finish()

        let asked = try await Fixture()
        let entry = try await asked.park("M", ["Sources/App/M.swift": "let m = 1\n"], manual: true)
        asked.systemIdle = 3600; asked.later = 31 * 60
        try await asked.look()
        #expect(asked.pool.release == nil && asked.verifier.log.isEmpty)
        #expect(await asked.model.flushBatchPool(projectPath: asked.repository, expectedPoolDigest: BatchRelease.digest([entry])) == .started)
        try await asked.reach(.restartIssued)
        #expect(asked.pool.release?.entryIDs == [entry.entryID])
        await asked.finish()
    }

    @Test func aNeedForTheUsersLookThatTheReviewFindsAlsoWaits() async throws {
        let fixture = try await Fixture(), entry = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"])
        // Nothing could take a bad build back, so the user has to look.
        fixture.watchdogStatus = .notInstalled
        fixture.systemIdle = 3600; fixture.later = 31 * 60
        for _ in 0..<2 { try await fixture.look() }
        let held = try await fixture.stored(entry)
        #expect(held.status == .ready && held.needsManualLive && held.episodeKeys == nil && fixture.verifier.log.isEmpty && fixture.pool.release == nil)
        fixture.systemIdle = 0
        try await fixture.look(); try await fixture.reach(.stagedAwaitingRestart)
        #expect(fixture.verifier.count("build") == 1)
        await fixture.finish()
    }

    @Test(arguments: [true, false]) func unpublishedChangesAreSettledWhenTheUserTakesThemBackOrClosesThem(isDismissed: Bool) async throws {
        let fixture = try await Fixture(), pool = fixture.pool, (entry, key) = try await fixture.leaveUnpublished("A")
        // Something newer waits for the user's return, and the unpublished change can still be closed.
        fixture.systemIdle = 3600; fixture.later += 3600
        try await fixture.park("B", ["Sources/App/B.swift": "let b = 1\n"], manual: true)
        try await fixture.look()
        let status = pool.statusSnapshot()
        #expect(status.readyCount == 1 && status.unpublishedCount == 1 && status.failureID == entry.failureID)
        if isDismissed { #expect(pool.dismissFailure(try #require(status.failureID))) } else {
            #expect(try await fixture.model.autonomyIntake.ledger.updateBatchPoolStatus(entry.entryID, from: .installedUnpublished, to: .withdrawn))
            try await fixture.look()
            pool.resolveEntryEvents(for: try await fixture.stored(entry))
        }
        try await fixture.expectSettled(key)
        #expect(pool.statusSnapshot().unpublishedCount == nil && pool.statusSnapshot().failureID == nil && pool.statusSnapshot().readyCount == 1)
        await fixture.finish()
    }

    @Test func anEntryThatEndsKeepsTheSharedEventForTheOthers() async throws {
        let fixture = try await Fixture(), ledger = fixture.model.autonomyIntake.ledger, entries = try await fixture.park("A", "B")
        let shared = BatchReleaseCoordinator.unpublishedEpisodeKey(UUID())
        for entry in entries { #expect(try await ledger.updateBatchPoolStatus(entry.entryID, from: .ready, to: .installedUnpublished)) }
        try await ledger.attachBatchPoolEpisodeKeys(entries.map(\.entryID), episodeKeys: [shared])
        _ = await fixture.model.autonomyIntake.recordOverviewEvent(.init(episodeKey: shared, kind: .batchFailure, tone: .warning, title: "T", projectID: entries[0].projectID, needsAttention: true))
        try await fixture.look()
        fixture.pool.resolveEntryEvents(for: try await fixture.stored(entries[0]))
        try await fixture.expectWaits(shared, .batchFailure)
        #expect(try await ledger.recordBatchPoolShipped(entries[0].entryID, shippedSHA: "1"))
        try await fixture.look()
        fixture.pool.resolveEntryEvents(for: try await fixture.stored(entries[1]))
        try await fixture.expectSettled(shared)
        await fixture.finish()
    }

    @Test func aPlanThatWaitedTooLongIsToldUntilItGoesOn() async throws {
        let fixture = try await Fixture(), model = fixture.model, now = Date()
        var control = HandoffPlanControl()
        control.pausedReason = .awaitingBatchPublish; control.awaitingBatchPublishSince = now.addingTimeInterval(-3601)
        model.state.handoffPlanControls = ["p": control]
        await model.settleBatchPublishWaits(limit: 3600, now: now)
        #expect(model.overviewAutonomyDecisions.map(\.episodeKey) == ["plan-batch-publish:p"] && model.overviewAutonomyDecisions.first?.kind == .batchFailure && model.needsYouCount == 1)
        await model.settleBatchPublishWaits(limit: 3600, now: now)
        #expect(model.overviewAutonomyDecisions.count == 1)
        model.state.handoffPlanControls?["p"]?.pausedReason = nil
        await model.settleBatchPublishWaits(limit: 3600, now: now)
        try await fixture.expectSettled("plan-batch-publish:p")
        await fixture.finish()
    }

    @Test func theAuthorHearsWhatFailedButNotTheOutput() async throws {
        let fixture = try await Fixture(), model = fixture.model, projectID = model.state.projects[0].id
        let chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: projectID, title: "T", model: "")
        model.state.chats = [chat]
        let entry = BatchPoolEntry(projectID: projectID, ownerID: SlotOwnerID.chat(chat.id), sourceKind: .interactiveChat, pinnedHeadSHA: "1", baseSHA: "0", title: "T", needsManualLive: false)
        #expect(model.wakePoolAuthor(entry, code: "tests_failed", failure: .init(code: "tests_failed", stage: .swiftTests, failedTests: ["one()", "two()"], compileLocations: ["A.swift:1"], logTail: "raw body"), logPath: "/logs/a.log"))
        let message = try #require(model.queuedMessages.last)
        #expect(message.id == "batch-pool-wake:\(entry.entryID.uuidString):tests_failed")
        #expect(message.text.hasSuffix(#" Stage: swift_tests. Failing tests: "one()", "two()". Redacted log: /logs/a.log."#) && !message.text.contains("raw body") && !message.text.contains("A.swift"))
        #expect(model.wakePoolAuthor(entry, code: "build_failed", failure: .init(code: "build_failed", stage: .swiftBuild, compileLocations: ["A.swift:1"])))
        #expect(model.queuedMessages.last?.text.hasSuffix(#" Stage: swift_build. Compile errors at: "A.swift:1"."#) == true)
        await fixture.finish()
    }
}
