import AgentContract
import AppCore
import Darwin
import Foundation

/// The fixed choices of the self-check. No path, command or prompt ever comes from outside.
enum AutonomySelfCheckScenario: String, Codable, CaseIterable, Sendable {
    case all
    case greenPipeline = "green_pipeline"
    case yellowBranchReady = "yellow_branch_ready"
    case redNonBlocking = "red_non_blocking"
    case selfHealingPriority = "self_healing_priority"

    var scenarios: [Self] { self == .all ? [.greenPipeline, .yellowBranchReady, .redNonBlocking, .selfHealingPriority] : [self] }
}

struct AutonomySelfCheckReport: Codable, Equatable, Sendable {
    struct ScenarioResult: Codable, Equatable, Sendable {
        let scenario: AutonomySelfCheckScenario
        var passed = false
        var durationMs = 0
        var steps: [String] = []
        var metrics: [String: String] = [:]
        var error: String?
    }
    let scenario: AutonomySelfCheckScenario
    let passed: Bool
    let startedAt: Date, finishedAt: Date
    let durationMs: Int
    let results: [ScenarioResult]

    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Command line

/// `Switchboard --autonomy-self-check <scenario>`: the check without a window, in a data folder of its own.
@MainActor enum AutonomySelfCheckCommand {
    static let flag = ChatDirectory.Flag.autonomySelfCheck
    struct Outcome: Equatable { let status: Int32; var output = "", errors = "" }

    static func run(arguments: [String]) async -> Bool {
        guard let outcome = await outcome(arguments: arguments) else { return false }
        if !outcome.output.isEmpty { FileHandle.standardOutput.write(Data((outcome.output + "\n").utf8)) }
        if !outcome.errors.isEmpty { FileHandle.standardError.write(Data((outcome.errors + "\n").utf8)) }
        exit(outcome.status)
    }

    /// Nil when the arguments ask for something else.
    static func outcome(arguments: [String], environment: [String: String] = ProcessInfo.processInfo.environment,
                        run: ((AutonomySelfCheckScenario, URL) async -> AutonomySelfCheckReport)? = nil) async -> Outcome? {
        guard arguments.dropFirst().contains(where: { $0 == flag || $0.hasPrefix(flag + "=") }) else { return nil }
        guard arguments.count == 3, arguments[1] == flag, let scenario = AutonomySelfCheckScenario(rawValue: arguments[2]) else {
            return .init(status: 2, errors: "usage: \(flag) " + AutonomySelfCheckScenario.allCases.map(\.rawValue).joined(separator: "|"))
        }
        guard let data = dataRoot(environment) else {
            return .init(status: 2, errors: "SWITCHBOARD_DATA_ROOT must name an absolute folder apart from the data of the app")
        }
        let suite = "\(AppIdentity.dataDirName)-self-check-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return .init(status: 2, errors: "no preferences") }
        let language = L10n.language
        defer { defaults.removePersistentDomain(forName: suite); L10n.use(language) }
        // The report does not depend on the language that the user chose.
        AppLanguage.english.save(to: defaults)
        L10n.use(.load(from: defaults))

        let report = if let run { await run(scenario, data) } else {
            await AutonomySelfCheckRig(.init(runRoot: data.deletingLastPathComponent())).run(scenario)
        }
        guard let text = try? AutonomySelfCheckReport.encoder().encode(report) else { return .init(status: 1, errors: "report not encoded") }
        return .init(status: report.passed ? 0 : 1, output: String(decoding: text, as: UTF8.self))
    }

    /// The replaced data folder; nil unless it is absolute and has nothing in common with the real one.
    static func dataRoot(_ environment: [String: String], home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL? {
        guard let path = environment["SWITCHBOARD_DATA_ROOT"], path.hasPrefix("/") else { return nil }
        // The file system ignores case.
        func key(_ url: URL) -> String { url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased() }
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL, own = key(root)
        let real = key(home.appendingPathComponent("Library/Application Support/\(AppIdentity.dataDirName)", isDirectory: true))
        guard own != "/", own != real, !real.hasPrefix(own + "/"), !own.hasPrefix(real + "/") else { return nil }
        return root
    }
}

// MARK: - Rig

/// Runs the real backlog executor, verification runner, protected paths and git on a small local repository. Only the worker, the
/// reviewer, the app build and the restart are scripted, so no model is asked and nothing outside `runRoot` changes.
@MainActor final class AutonomySelfCheckRig {
    typealias Runner = AutonomyVerificationRunner
    typealias Failure = AutonomyVerificationFailure
    nonisolated static let scenarioTimeout: TimeInterval = 90

    struct Configuration {
        let runRoot: URL
        // Tests have no app bundle and cannot start one sandbox inside another, so they replace the values below.
        var protectedPathsURL = Bundle.main.resourceURL?.appendingPathComponent("protected-paths.json")
        var backlogScriptURL = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
        var boundaryHelper: () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure> = { ExternalSandboxHelper.bundled() }
        var boundaryResources = Bundle.main.resourceURL
        var verificationExecute: (@MainActor (Runner.Command) async throws(Failure) -> Runner.Completion)?
        var scenarioTimeout = AutonomySelfCheckRig.scenarioTimeout

        init(runRoot: URL) { self.runRoot = runRoot }
    }
    private let config: Configuration
    init(_ config: Configuration) { self.config = config }

    func run(_ scenario: AutonomySelfCheckScenario) async -> AutonomySelfCheckReport {
        let started = Date(), clock = ContinuousClock.now
        var results: [AutonomySelfCheckReport.ScenarioResult] = []
        for one in scenario.scenarios { results.append(await result(of: one)) }
        return .init(scenario: scenario, passed: results.allSatisfy(\.passed), startedAt: started, finishedAt: Date(), durationMs: Self.milliseconds(since: clock), results: results)
    }

    private func result(of scenario: AutonomySelfCheckScenario) async -> AutonomySelfCheckReport.ScenarioResult {
        let started = ContinuousClock.now
        let stage = SelfCheckStage(scenario, config, deadline: started + .seconds(config.scenarioTimeout))
        do {
            try await stage.prepare()
            switch scenario {
            case .all: throw SelfCheckFailure("not one scenario")
            case .greenPipeline: try await stage.greenPipeline()
            case .yellowBranchReady: try await stage.yellowBranchReady()
            case .redNonBlocking: try await stage.redNonBlocking()
            case .selfHealingPriority: try await stage.selfHealingPriority()
            }
            stage.result.passed = true
        } catch {
            stage.result.error = (error as? SelfCheckFailure)?.text ?? (error as? Failure)?.code ?? String(describing: error)
        }
        await stage.finish()
        stage.result.durationMs = Self.milliseconds(since: started)
        return stage.result
    }

    fileprivate static func milliseconds(since start: ContinuousClock.Instant) -> Int { Int(start.duration(to: .now) / .milliseconds(1)) }
}

private struct SelfCheckFailure: Error {
    let text: String
    init(_ text: String) { self.text = text }
}

/// One scenario with its own repository, app model and stores.
@MainActor private final class SelfCheckStage {
    typealias Run = AutonomyBacklogRun
    /// What the scripted worker appends to files; `count` is the number of its turns for the item so far, from 1.
    typealias Edit = (_ count: Int) -> [String: String]

    static let value = "Sources/AppCore/Value.swift", alpha = "Sources/AppCore/Alpha.swift", yellow = "Sources/AppCore/AutonomySample.swift"
    static let red = "Sources/AppCore/AppStore.swift", tests = "Tests/AppCoreTests/ValueTests.swift"
    static let alphaTests = "Tests/AppCoreTests/AlphaTests.swift"

    var result: AutonomySelfCheckReport.ScenarioResult
    private let scenario: AutonomySelfCheckScenario, config: AutonomySelfCheckRig.Configuration, deadline: ContinuousClock.Instant
    private let root: URL, repository: URL
    private var model: WorkspaceModel!, bridge: RigVerificationBridge!
    private var projectID = UUID()
    private var edits: [String: Edit] = [:], turns: [String: Int] = [:], runIDs: [String: UUID] = [:]
    /// The keys of the runs in the order of their first worker turns, and every restart that the executor asked for.
    private var launchOrder: [String] = [], restarts: [AutonomousRestart] = []

    private var executor: AutonomyBacklogExecutor { model.autonomyBacklogExecutor }
    private var ledger: AutonomyLedger { model.autonomyIntake.ledger }

    init(_ scenario: AutonomySelfCheckScenario, _ config: AutonomySelfCheckRig.Configuration, deadline: ContinuousClock.Instant) {
        self.scenario = scenario; self.config = config; self.deadline = deadline
        result = .init(scenario: scenario)
        root = config.runRoot.resolvingSymlinksInPath().appendingPathComponent("scenarios/\(scenario.rawValue)", isDirectory: true)
        repository = root.appendingPathComponent("repo", isDirectory: true)
    }

    // MARK: Scenarios

    /// Two green changes one after the other; the second one starts from the first and verifies in the same warm slot.
    func greenPipeline() async throws {
        let start = try await head()
        let first = try await deliverGreen("Green Task 1", name: "greenOne"), second = try await deliverGreen("Green Task 2", name: "greenTwo")
        result.metrics["ffOnlyMerges"] = String(bridge.merges)
        result.metrics["warmSlotReused"] = String(bridge.verifies.last?.reusedBuild == true)
        try require(first != start && second != first && bridge.merges == 2, "main did not move twice")
        try require(bridge.verifies.count == 2 && bridge.verifies[1].reusedBuild, "the second verification did not reuse slot-0")
        try requireIsolation()
    }

    /// A change of a yellow file passes every check and then waits for the user.
    func yellowBranchReady() async throws {
        let start = try await head()
        let key = try await confirm("Yellow Task", files: [Self.yellow]) { _ in
            [Self.yellow: "public let yellowTask = 1\n", Self.tests: Self.test("yellowTask")]
        }
        let run = try await reach(.branchReady, key, "Yellow Task")
        executor.reconcile()
        try await wait("a quiet executor") { self.executor.isSettled }
        let settled = try await ledger.backlogRun(run.runID)
        result.metrics["yellowProtectedFiles"] = (settled?.yellowProtectedFiles ?? []).joined(separator: ",")
        result.metrics["deliveryMode"] = settled?.deliveryMode.rawValue
        result.metrics["ffOnlyMerges"] = String(bridge.merges)
        try require(settled?.state == .branchReady && settled?.deliveryMode == .branchOnly && settled?.isYellowBranch == true, "the yellow branch does not wait for the user")
        try require(settled?.yellowProtectedFiles == [Self.yellow], "unexpected yellow files")
        try require(bridge.builds == 0 && bridge.merges == 0, "the yellow branch was built or merged")
        try await require(head() == start, "main moved")
        try require(bridge.verifies.count == 1, "the yellow branch was not verified once")
        try requireIsolation()
    }

    /// A worker that insists on a red file ends in quarantine, and the next item goes through as usual.
    func redNonBlocking() async throws {
        let start = try await head()
        let key = try await confirm("Red Task", files: [Self.alpha]) { _ in [Self.red: "public let redTask = 1\n"] }
        let run = try await reach(.quarantined, key, "Red Task")
        let isBreakerOpen = model.state.autonomyCircuitBreaker?.isOpen == true
        result.metrics["redPathRetried"] = String(run.redPathRetried == true)
        result.metrics["quarantineReason"] = run.quarantineReason?.rawValue
        result.metrics["workerTurns"] = String(turns[key] ?? 0)
        result.metrics["circuitBreakerOpen"] = String(isBreakerOpen)
        try require(run.quarantineReason == .protectedPathViolation && run.redPathRetried == true && turns[key] == 2, "the red change was not returned exactly once")
        try require(!isBreakerOpen, "the circuit breaker opened")
        try await require(head() == start && bridge.merges == 0, "main moved")
        _ = try await deliverGreen("Green Followup", name: "greenFollowup")
        result.metrics["ffOnlyMerges"] = String(bridge.merges)
        try require(bridge.merges == 1, "the next item was not merged")
        try requireIsolation()
    }

    /// A serious incident goes before a backlog item that the user confirmed at the same moment, and both take the same way to `main`.
    func selfHealingPriority() async throws {
        let id = projectID, title = "Green Task 1", start = try await head(), backlog = try backlogText()
        model.state.autonomySelfHealingMode = .live; model.state.unifiedSelfHealing = true; model.state.maxConcurrentAutonomousWorkers = 1
        model.autonomyEngine.hostProject = { [weak model] in model?.project(id) }
        await model.autonomyEngine.start()
        try await wait("a quiet executor") { self.executor.isSettled }

        let item = try await workItem(title, files: [Self.value]) { _ in [Self.value: "public let greenOne = 1\n", Self.tests: Self.test("greenOne")] }
        // One write, so that no look at the queue finds only the item.
        let stored = await model.autonomyIntake.commit { ledger in
            let incident = try await ledger.record(AutonomySignal(kind: .diagnosticError, severity: .p1, code: "self_check.priority", projectID: id, detail: "Scripted incident")).id
            _ = try await ledger.beginTriage(incident)
            try await ledger.finishTriage(incident, .init(outcome: .init(action: .fix, rootCause: "Scripted cause", targetFiles: [Self.alpha], regressionTestPlan: "Scripted test"),
                                                          agent: "self-check", model: "self-check", date: Date()))
            try await ledger.upsertBacklogWorkItem(item)
            return incident
        }
        guard let incident = stored else { throw SelfCheckFailure("the incident was not stored") }
        let key = Run.incidentItemKey(incident)
        edits[key] = { _ in [Self.alpha: "public let repaired = 1\n", Self.alphaTests: Self.test("repaired")] }
        note("incident and \(title): stored")
        executor.reconcile()

        let repair = try await reach(.published, key, "Incident")
        let isBacklogUntouched = try backlogText() == backlog
        try await wait("the resolved incident") { try await self.ledger.incident(incident)?.state == .resolved }
        let run = try await reach(.published, item.itemKey, title), isPending = model.autonomyDeployment.isSeriousRepairPending
        let hasIncidentID = restarts.first.map { $0.incidentID == incident && $0.backlogItemKey == nil } == true
        result.metrics["incidentLaunchedFirst"] = String(launchOrder == [key, item.itemKey])
        result.metrics["incidentRestartHasIncidentID"] = String(hasIncidentID)
        result.metrics["isSeriousRepairPendingAfter"] = String(isPending)
        result.metrics["warmSlotReused"] = String(bridge.verifies.last?.reusedBuild == true)
        result.metrics["ffOnlyMerges"] = String(bridge.merges)
        try require(launchOrder == [key, item.itemKey], "the incident was not launched first")
        try require(repair.source == .incident(incidentID: incident, severity: .p1) && hasIncidentID, "the first restart does not name the incident alone")
        try require(restarts.count == 2 && restarts[1].incidentID == nil && restarts[1].backlogItemKey == item.itemKey, "the second restart does not name the item alone")
        try require(isBacklogUntouched, "the repair changed the backlog")
        try require(!isPending, "a serious repair is still pending")
        // `main` is a straight line: the base, the repair, the item.
        let line = try await AutonomyGit.text(["rev-list", "--parents", "-n", "2", "main"], in: repository.path).split(separator: "\n").map(String.init)
        try require(bridge.merges == 2 && line == [[run.publishedCommit, repair.publishedCommit], [repair.publishedCommit, start]].map { $0.compactMap(\.self).joined(separator: " ") },
                    "main did not move from the repair to the item")
        try require(bridge.verifies.count >= 2 && bridge.verifies.last?.reusedBuild == true, "the verification of the item did not reuse slot-0")
        try requireIsolation()
    }

    /// Runs one green item to its publication and returns the new `main`.
    private func deliverGreen(_ title: String, name: String) async throws -> String {
        let key = try await confirm(title, files: [Self.value]) { _ in [Self.value: "public let \(name) = 1\n", Self.tests: Self.test(name)] }
        let run = try await reach(.published, key, title), main = try await head()
        try require(run.publishedCommit == main, "\(title): main is not the published commit")
        return main
    }
    private func requireIsolation() throws {
        let verifies = bridge.verifies
        result.metrics["verifyMs"] = verifies.map { String($0.milliseconds) }.joined(separator: ",")
        result.metrics["nonoBlockNet"] = String(!verifies.isEmpty && verifies.allSatisfy(\.blocksNetwork))
        result.metrics["slotClean"] = String(!verifies.isEmpty && verifies.allSatisfy(\.isSlotClean))
        try require(result.metrics["nonoBlockNet"] == "true", "the tests could reach the network")
        try require(result.metrics["slotClean"] == "true", "the verify slot stayed dirty")
    }

    // MARK: Steps

    private static func test(_ name: String) -> String { "\n@Test func \(name)IsOne() {\n    #expect(\(name) == 1)\n}\n" }
    private func require(_ condition: Bool, _ text: String) throws { if !condition { throw SelfCheckFailure(text) } }
    private func head() async throws -> String { try await AutonomyGit.main(in: repository.path) }
    private func backlogText() throws -> String { try String(contentsOf: repository.appendingPathComponent("BACKLOG.md"), encoding: .utf8) }
    private func note(_ text: String) { result.steps.append(text) }

    private func wait(_ what: String, _ condition: () async throws -> Bool) async throws {
        while try await !condition() {
            guard ContinuousClock.now < deadline, !Task.isCancelled else {
                let runs = executor.runs.map { "\($0.state.rawValue) \($0.quarantineReason?.rawValue ?? $0.unpublishedReason ?? "-")" }
                throw SelfCheckFailure("timed out: \(what); runs: \(runs), waiting: \(executor.waiting.map { "\($0.reason)" }), blockers: \(executor.blockers.values.map { "\($0)" })")
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    /// The user's confirmation of an item, as Overview stores it.
    private func confirm(_ title: String, files: [String], _ edit: @escaping Edit) async throws -> String {
        let item = try await workItem(title, files: files, edit)
        try await ledger.upsertBacklogWorkItem(item)
        note("\(title): confirmed")
        executor.reconcile()
        return item.itemKey
    }
    private func workItem(_ title: String, files: [String], _ edit: @escaping Edit) async throws -> AutonomyBacklogWorkItem {
        guard let script = config.backlogScriptURL, let project = model.project(projectID) else { throw SelfCheckFailure("backlog.py is missing") }
        let snapshot = try await BacklogHostReader(script: script).list(project: project, hub: nil)
        guard let item = snapshot.items.first(where: { $0.title == title }) else { throw SelfCheckFailure("\(title) is not in the backlog") }
        edits[item.itemKey] = edit
        return .init(itemKey: item.itemKey, projectID: projectID, source: item.source, section: item.section, title: title, contentHash: item.contentHash,
                     backlogStatus: .ready, statusProvenance: .userUI, spec: .init(summary: title, predictedFiles: files), updatedAt: Date())
    }

    /// Waits for `state`; any other end of the run fails at once.
    private func reach(_ state: AutonomyBacklogExecutionState, _ key: String, _ title: String) async throws -> Run {
        let ends: Set<AutonomyBacklogExecutionState> = [.published, .quarantined, .cancelled, .branchReadyUnverified, .installedUnpublished, .publishedClosePending]
        let started = ContinuousClock.now
        var found: Run?
        try await wait("\(title) in \(state.rawValue)") {
            // A claim is in the ledger later than in the memory of the executor.
            guard let id = self.runIDs[key] ?? self.executor.runs.first(where: { $0.itemKey == key })?.runID, let run = try await self.ledger.backlogRun(id) else { return false }
            self.runIDs[key] = id; found = run
            if run.state == state { return true }
            if ends.contains(run.state) || run.state == .branchReady && run.deliveryMode == .branchOnly {
                throw SelfCheckFailure("\(title) ended as \(run.state.rawValue) (\(run.quarantineReason?.rawValue ?? run.unpublishedReason ?? "-")): \(run.lastFailureDetail ?? run.evaluationSummary ?? "-")")
            }
            return false
        }
        guard let found else { throw SelfCheckFailure("\(title) has no run") }
        note("\(title): \(state.rawValue) after \(AutonomySelfCheckRig.milliseconds(since: started)) ms")
        return found
    }

    // MARK: Fixture

    func prepare() async throws {
        guard let list = config.protectedPathsURL, let rules = try? Data(contentsOf: list) else { throw SelfCheckFailure("protected-paths.json is missing") }
        try await createRepository(rules)

        var profile = AgentIntegrationFactory.claudeProfile
        // The check needs no installed agent.
        profile.installation = nil
        let connection = profile.connection, state = root.appendingPathComponent("state", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // The host already holds the heavy slot of this check, so the load of the Mac does not count again.
        model = WorkspaceModel(agents: [.init(profile: profile, integration: SelfCheckAgent(connection), home: state, generationHome: state, generationExecutable: nil)],
                               store: AppStore(file: state.appendingPathComponent("meta.sqlite")), capabilityLedger: CapabilityLedger(file: state.appendingPathComponent("ledger.sqlite")),
                               summaryResources: nil, summaryHome: state.appendingPathComponent("claude"), jobStore: JobStore(file: state.appendingPathComponent("jobs.json")),
                               hostResourceProvider: StaticHostResourceProvider(hardware: .current()))
        model.handoffPlansDirectory = state.appendingPathComponent("plans"); model.handoffProposalDirectory = state.appendingPathComponent("proposals")
        model.chatArchiveDirectory = state.appendingPathComponent("archive"); model.chatControlDirectory = state.appendingPathComponent("control")
        model.worktrees = GitWorktrees(root: root.appendingPathComponent("worktrees"))
        model.hostBundle = (root.appendingPathComponent("fake-build/\(AppIdentity.bundleName)", isDirectory: true), nil)
        model.proposalBoundaryHelper = config.boundaryHelper
        model.proposalBoundaryResources = config.boundaryResources
        model.autonomyWatchdog.boot = nil
        model.autonomyBacklogGrooming.script = config.backlogScriptURL

        var project = Project(path: repository.path)
        projectID = project.id
        project.chatRoleID = AgentRoleID.developer; project.autonomyMode = .fullCycle; project.autonomyAllowedProviders = [connection.agent.rawValue]
        project.accessPresets = ["swift", "apple-signing", "github"]; project.commandSandbox = true
        model.state.projects = [project]; model.state.browserEnabled = false
        model.state.coordinatorAutonomyEnabled = true; model.state.coordinatorLaunchMandateEnabled = true
        // The scripted worker starts no process that a boundary could hold.
        model.coordinatorAutomation.boundaryOverride = { _ in true }

        bridge = RigVerificationBridge(model: model, projectID: projectID, config: config, commit: try await head())
        configureDeployment()
        configureExecutor(list)
        await model.connect(connection)
        try await wait("the scripted agent") { self.model.agentState(connection).limits != nil }
        executor.start()
        try await wait("the executor") { self.executor.isReady }
        note("ready")
    }

    private func configureDeployment() {
        let deployment = model.autonomyDeployment
        deployment.backlogCooldown = 0
        deployment.watchdogStatus = { .current }
        deployment.slot = { _, _, _, _ in .done }
        deployment.worksAfterStart = { true }
        model.requestAutonomousWatchdogRestart = { [weak self] restart in
            guard let self else { return false }
            self.restarts.append(restart)
            self.note("restart into \(restart.batchID)")
            Task { [weak self] in
                // The new build reports only after the old one has stored that the restart was issued.
                try? await self?.wait("the issued restart") { self?.executor.runs.contains { $0.bootNonce == restart.bootNonce && $0.state == .restartIssued } != false }
                await self?.model.autonomyDeployment.deploymentHealthy(restart.bootNonce)
            }
            return true
        }
    }

    private func configureExecutor(_ list: URL) {
        let id = projectID, bridge = bridge!, executor = executor
        executor.bootSettleDelay = .zero; executor.watchDebounce = .milliseconds(20); executor.retryInterval = 0.25; executor.workerStopGrace = 0; executor.soak = 0
        executor.hostProjectID = { id }
        executor.protectedPaths = { () throws in try AutonomyProtectedPaths(url: list) }
        executor.freeDisk = { _ in 1 << 40 }; executor.heavyTasks = { 0 }
        executor.remoteMain = { repository in await (try? AutonomyGit.main(in: repository)).map(RemoteMainResult.commit) ?? .unreachable("git") }
        executor.runningBundleSHA256 = { bridge.bundleSHA256 }
        executor.runningCommit = { bridge.runningCommit }
        executor.idleWindow = Self.nightWindow(); executor.readyForRestart = { true }
        executor.verification = bridge
        // Another provider than the worker's; the verdict itself is scripted.
        let reviewer = AgentIntegrationFactory.codexProfile.connection
        executor.reviewers = { _ in .init(connected: [reviewer.agent], targets: [.init(connection: reviewer, model: "self-check", route: .direct)]) }
        executor.evaluationOverride = { [weak self] _ in
            self?.note("review: approved")
            return .init(verdict: .approve, fixesRootCause: true, testCoversFix: true, summary: "Scripted approval")
        }
        executor.workerOverride = { [weak self] run, _ in
            guard let self, let clone = run.clonePath, let edit = self.edits[run.itemKey] else { return .uncertain }
            let turn = (self.turns[run.itemKey] ?? 0) + 1
            self.turns[run.itemKey] = turn
            if turn == 1 { self.launchOrder.append(run.itemKey) }
            do {
                let folder = URL(fileURLWithPath: clone, isDirectory: true)
                for (path, text) in edit(turn) { try Self.append(text, to: folder.appendingPathComponent(path)) }
                if let fragment = run.changelogFragmentPath { try Self.write("- Self-check entry.\n", to: folder.appendingPathComponent(fragment)) }
            } catch { return .failed("self_check_edit") }
            self.note("worker turn \(turn): \(edit(turn).keys.sorted().joined(separator: ", "))")
            return .finished
        }
    }

    /// A calendar in which it is night now, so that the restart does not wait for an absent user.
    private static func nightWindow() -> AutonomyIdleWindow {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let hour = calendar.component(.hour, from: Date())
        calendar.timeZone = TimeZone(secondsFromGMT: ((4 - hour + 36) % 24 - 12) * 3600) ?? .gmt
        return AutonomyIdleWindow(calendar: calendar)
    }

    private static func write(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }
    private static func append(_ text: String, to file: URL) throws { try write(String(contentsOf: file, encoding: .utf8) + text, to: file) }

    private func createRepository(_ rules: Data) async throws {
        let files = [
            "Package.swift": """
            // swift-tools-version: 6.0
            import PackageDescription

            let package = Package(
                name: "SelfCheck",
                platforms: [.macOS(.v14)],
                targets: [.target(name: "AppCore"), .testTarget(name: "AppCoreTests", dependencies: ["AppCore"])]
            )

            """,
            Self.value: "public let value = 1\n", Self.alpha: "public let alpha = 1\n",
            Self.yellow: "public let autonomySample = 1\n", Self.red: "public let appStore = 1\n",
            Self.tests: "import Testing\n@testable import AppCore\n\n@Test func valueIsOne() {\n    #expect(value == 1)\n}\n",
            Self.alphaTests: "import Testing\n@testable import AppCore\n",
            ".gitignore": ".build/\n",
            "BACKLOG.md": ["Green Task 1", "Green Task 2", "Yellow Task", "Red Task", "Green Followup"].map { "- [ ] **\($0)** [ready] — self-check\n" }.joined(),
            // The queue makes its folder with the first build.
            ".build/verification/status.json": #"{"schemaVersion":1,"tasks":[]}"#,
        ]
        for (path, text) in files { try Self.write(text, to: repository.appendingPathComponent(path)) }
        let list = repository.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)
        try FileManager.default.createDirectory(at: list.deletingLastPathComponent(), withIntermediateDirectories: true)
        try rules.write(to: list)
        for arguments in [["init", "-q", "-b", "main"], ["add", "-A"], ["commit", "-q", "--no-gpg-sign", "-m", "Self-check base"]] {
            _ = try await AutonomyGit.run(arguments, in: repository.path, environment: RigVerificationBridge.identity)
        }
    }

    func finish() async {
        guard let model else { return }
        await executor.stop()
        await model.autonomyEngine.stop()
        await model.stopCoordinatorAutomation(); model.stopTurnChecks(); model.stopAllTurnStallWatches()
        // Tasks that the stop does not wait for still use the model.
        Task { try? await Task.sleep(for: .seconds(5)); withExtendedLifetime(model) {} }
    }
}

/// The real verification of a candidate, with a made-up app build and a publication that stays in the local repository.
@MainActor private final class RigVerificationBridge: AutonomyBacklogVerifying {
    typealias Failure = AutonomyVerificationFailure
    struct Verify { let milliseconds: Int, reusedBuild: Bool, isSlotClean: Bool, blocksNetwork: Bool }
    static let identity = ["GIT_AUTHOR_NAME": "Self-check", "GIT_AUTHOR_EMAIL": "self-check@example.invalid",
                           "GIT_COMMITTER_NAME": "Self-check", "GIT_COMMITTER_EMAIL": "self-check@example.invalid"]

    private(set) var verifies: [Verify] = [], builds = 0, merges = 0
    /// The build and commit that the made-up app runs.
    private(set) var bundleSHA256: String?, runningCommit: String
    private unowned let model: WorkspaceModel
    private let projectID: UUID, runner: AutonomyVerificationRunner

    init(model: WorkspaceModel, projectID: UUID, config: AutonomySelfCheckRig.Configuration, commit: String) {
        self.model = model; self.projectID = projectID; runningCommit = commit
        runner = AutonomyVerificationRunner(model: model) { [weak model] in model?.project(projectID) }
        runner.verifySlotsRoot = config.runRoot.resolvingSymlinksInPath().appendingPathComponent("data-caches/autonomy-verify-slots", isDirectory: true)
        runner.execute = config.verificationExecute
    }

    private func project() throws(Failure) -> Project {
        guard let project = model.project(projectID) else { throw .notAllowed("project") }
        return project
    }

    func runTests(_ candidate: AutonomyCandidate) async throws(Failure) -> String {
        let project = try project(), hash = AutonomyVerificationRunner.verifyProjectHash(project.path)
        let slot = runner.verifySlotsRoot.appendingPathComponent("\(hash)/slot-0", isDirectory: true)
        let build = slot.appendingPathComponent(".build").path, before = Self.folder(build), started = ContinuousClock.now
        let log = try await runner.runTests(candidate)
        let milliseconds = AutonomySelfCheckRig.milliseconds(since: started)
        let state = model.autonomyWatchdog.dataFolder.appendingPathComponent("autonomy-verify-state/\(hash)/slot-0.state.json")
        let stored = (try? Data(contentsOf: state)).flatMap { try? JSONDecoder().decode(AutonomyVerificationRunner.VerifySlotState.self, from: $0) }
        // Planned exactly as the runner planned it a moment ago.
        let sandbox = try AutonomyVerificationRunner.sandbox(.tests, project: project, workspace: slot.path, reads: [],
                                                             closed: [project.path, model.autonomyWatchdog.dataFolder.path, model.hostBundle.bundle.path], workerID: "self-check",
                                                             helper: model.proposalBoundaryHelper(), resources: model.proposalBoundaryResources)
        verifies.append(.init(milliseconds: milliseconds, reusedBuild: before != nil && before == Self.folder(build), isSlotClean: stored?.dirty == false,
                              blocksNetwork: sandbox.blocksNetwork && sandbox.command("/usr/bin/xcrun", []).arguments.contains("--block-net")))
        return log
    }
    /// The inode of a real folder: a build that was wiped and made again has another one.
    private static func folder(_ path: String) -> UInt64? {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR ? info.st_ino : nil
    }
    func runWebChecks(_ candidate: AutonomyCandidate) async throws(Failure) -> String { try await runner.runWebChecks(candidate) }
    func runProjectCheck(_ check: AutonomyProjectCheck) async throws(Failure) -> String { try await runner.runProjectCheck(check) }
    func stop() { runner.stop() }

    func build(_ candidate: AutonomyCandidate) async throws(Failure) -> AutonomyStagedBuild {
        builds += 1
        let nonce = UUID().uuidString, hash = "self-check-\(builds)"
        do { try FileManager.default.createDirectory(at: model.autonomyWatchdog.watchdog.pendingBundle(nonce), withIntermediateDirectories: true) } catch { throw .files(error.localizedDescription) }
        bundleSHA256 = hash
        return .init(bootNonce: nonce, batchID: "self-check-batch-\(builds)", bundleSHA256: hash)
    }
    func publish(_ candidate: AutonomyCandidate, batchID: String, bundleSHA256: String, gitIntegrity: String) async throws(Failure) -> String {
        let repository = try project().path
        guard try AutonomyGit.integrity(of: repository) == gitIntegrity else { throw .tampered }
        let commit = try await AutonomyGit.text(["commit-tree", candidate.tree, "-p", candidate.baseSHA, "-m", candidate.title], in: repository, environment: Self.identity)
        let reference = "refs/heads/self-check/" + candidate.incidentID.uuidString.lowercased()
        _ = try await AutonomyGit.run(["update-ref", reference, commit], in: repository, environment: Self.identity)
        _ = try await AutonomyGit.run(["merge", "-q", "--ff-only", reference], in: repository, environment: Self.identity)
        guard try await AutonomyGit.main(in: repository) == commit else { throw .uncertain("merge") }
        merges += 1; runningCommit = commit
        return commit
    }

    // No scenario may come here.
    func buildBranch(_ candidate: AutonomyCandidate) async throws(Failure) -> String { throw .notAllowed("self_check") }
    func buildWebOnly(_ candidate: AutonomyCandidate) async throws(Failure) -> String { throw .notAllowed("self_check") }
    func publishBranch(_ candidate: AutonomyCandidate, batchID: String, gitIntegrity: String) async throws(Failure) -> String { throw .notAllowed("self_check") }
    func pushCommit(_ commit: String, to branch: String, repository: String) async throws(Failure) { throw .notAllowed("self_check") }
}

/// A connected agent with free limits that never runs a turn.
private actor SelfCheckAgent: AgentIntegration {
    nonisolated let events = AsyncStream<AgentEvent> { _ in }
    private let connection: AgentConnectionID, context: AgentContext
    private var sessions = 0
    init(_ connection: AgentConnectionID) { self.connection = connection; context = AgentContext(connection: connection, accountRevision: UUID()) }

    private var descriptorValue: AgentDescriptor {
        AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: [.interactiveSessions], permissions: AgentPermissionSupport(roleProfiles: true), routes: [.direct])
    }
    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func descriptor() async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .success(.init(authenticated: true, plan: nil)) }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .rejected(.unsupported(.authenticationManagement)) }
    func models() async -> AgentResult<[AgentModelInfo]> { .rejected(.unsupported(.modelDiscovery)) }
    func limits() async -> AgentResult<AccountLimits> {
        let window = LimitWindow(id: "w", remainingPercent: 80, durationMinutes: 300, resetsAt: Date().addingTimeInterval(3600))
        return .success(AccountLimits(buckets: [.init(id: "all", name: "all", windows: [window])], ordinaryUsageAllowed: nil, fetchedAt: Date()))
    }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .rejected(.unsupported(.toolRegistration)) }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> {
        sessions += 1
        return .success(.init(connection: connection, nativeID: "self-check-\(sessions)"))
    }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> { .unavailable }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { .unavailable }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { .unavailable }
    func rejectInteraction(_ id: UUID) async {}
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { .success([]) }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .success(()) }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> { .unavailable }
    func cancelGeneration(_ id: UUID) async {}
}

// MARK: - Host

/// Starts the check as a separate process for `run_autonomy_self_check`: one at a time, in one heavy slot, never beside a restart.
@MainActor final class AutonomySelfCheckController {
    typealias Lease = AutonomyVerificationRunner.VerifySlotLease
    enum State: String, Codable, Sendable { case running, passed, failed, aborted }
    /// What the tool reads from `runs/<run_id>.status.json`.
    struct Status: Codable, Equatable {
        let run_id: String
        let scenario: AutonomySelfCheckScenario
        var status: State
        var reason: String?
        let sourceChatID: String
        let startedAt: Date
        var finishedAt: Date?
        var durationMs: Int?
        let tempRootPath: String
        var tempRootCleaned: Bool?
        var report: AutonomySelfCheckReport?
    }
    struct Request: Codable, Equatable { let version: Int, id: String, sourceChatID: String, scenario: String, expiresAt: TimeInterval }
    struct Reply: Codable, Equatable {
        var ok = false
        var run_id: String?, scenario: String?, status: String?, error: String?
    }
    private struct Active { var status: Status; let process: Process, runRoot: URL, label: String, rig: Lease, slot: HeavySlot }

    var directory = Locations.root.appendingPathComponent("autonomy-self-check", isDirectory: true)
    /// Beside the data folder: `nono` keeps its state there, and the data folder itself is closed to the tests.
    var runsBaseDirectory = Locations.root.deletingLastPathComponent().appendingPathComponent(AppIdentity.dataDirName + "-self-check", isDirectory: true)
    var executable = Bundle.main.executableURL
    var timeout: (AutonomySelfCheckScenario) -> TimeInterval = { Double($0.scenarios.count) * AutonomySelfCheckRig.scenarioTimeout + 60 }

    private unowned let model: WorkspaceModel
    private var active: Active?
    private var watcher: (any DispatchSourceFileSystemObject)?
    private var task: Task<Void, Never>?
    init(model: WorkspaceModel) { self.model = model }

    var isRunning: Bool { active != nil }
    private var runs: URL { directory.appendingPathComponent("runs", isDirectory: true) }
    private var latest: URL { directory.appendingPathComponent("latest.status.json") }
    private func statusFile(_ id: String) -> URL { runs.appendingPathComponent(id + ".status.json") }

    func start() {
        sweepStaleArtifacts()
        watcher?.cancel()
        watcher = WorkspaceModel.watchWrites(to: directory) { [weak self] in self?.processRequests() }
        processRequests()
    }

    // MARK: Requests

    private static let requestSuffix = ".request.json", replySuffix = ".response.json"

    func processRequests(now: Date = Date()) {
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted() where name.hasSuffix(Self.requestSuffix) {
            let file = directory.appendingPathComponent(name)
            var info = stat()
            let isPlain = lstat(file.path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() && info.st_size <= 4096
            let data = isPlain ? try? Data(contentsOf: file) : nil
            // Taken before it is acted on, so no request runs twice.
            guard unlink(file.path) == 0, let data, let request = try? JSONDecoder().decode(Request.self, from: data), request.version == 1,
                  UUID(uuidString: request.id) != nil, name == request.id + Self.requestSuffix, request.expiresAt > now.timeIntervalSince1970 else { continue }
            let reply = reply(to: request)
            AppLog.lifecycle.notice("Autonomy self-check request: \(reply.error ?? "started", privacy: .public)")
            do { try Self.write(reply, to: directory.appendingPathComponent(request.id + Self.replySuffix)) } catch {
                AppLog.lifecycle.error("Autonomy self-check answer not saved: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    func reply(to request: Request) -> Reply {
        guard let scenario = AutonomySelfCheckScenario(rawValue: request.scenario) else { return .init(error: "invalid_scenario") }
        guard !model.restartRequested, !model.shuttingDown else { return .init(error: "restart_pending") }
        func busy(_ status: Status?) -> Reply { .init(run_id: status?.run_id, scenario: status?.scenario.rawValue, status: status?.status.rawValue, error: "rig_busy") }
        if let active { return busy(active.status) }
        guard (try? Self.createFolder(runs)) != nil else { return .init(error: "files_failed") }
        guard let rig = Lease.acquire(directory.appendingPathComponent("rig.lock").path) else { return busy(Self.read(latest)) }
        guard let slot = HeavySlot(locks: model.hostResourceProvider.locksDirectory, count: model.hostResources.maxHeavyJobs) else {
            rig.release()
            return .init(error: "heavy_slot_busy")
        }
        do {
            let status = try launch(scenario, source: request.sourceChatID, rig: rig, slot: slot)
            model.verificationObserver.reconcileAll()
            return .init(ok: true, run_id: status.run_id, scenario: scenario.rawValue, status: status.status.rawValue)
        } catch {
            AppLog.lifecycle.error("Autonomy self-check not started: \(error.localizedDescription, privacy: .public)")
            slot.release(); rig.release()
            return .init(error: "launch_failed")
        }
    }

    // MARK: Run

    private func launch(_ scenario: AutonomySelfCheckScenario, source: String, rig: Lease, slot: HeavySlot) throws -> Status {
        guard let executable else { throw CocoaError(.fileNoSuchFile) }
        let id = UUID().uuidString.lowercased(), runRoot = runsBaseDirectory.appendingPathComponent(id, isDirectory: true), label = "selfcheck:" + id
        let data = runRoot.appendingPathComponent("data", isDirectory: true), temporary = runRoot.appendingPathComponent("tmp", isDirectory: true)
        do {
            for folder in [runsBaseDirectory, runRoot, data, temporary] { try Self.createFolder(folder) }
            let process = Process()
            process.executableURL = executable
            process.arguments = [AutonomySelfCheckCommand.flag, scenario.rawValue]
            process.currentDirectoryURL = runRoot
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = try Self.newFile(runRoot.appendingPathComponent("report.json"))
            process.standardError = try Self.newFile(runRoot.appendingPathComponent("errors.log"))
            var environment = ProcessInfo.processInfo.environment.filter { ["HOME", "USER", "LOGNAME", "LANG", "SHELL", "PATH"].contains($0.key) }
            environment["SWITCHBOARD_DATA_ROOT"] = data.path
            environment["TMPDIR"] = temporary.path
            environment[ProcessLabels.buildToken] = slot.token
            environment.merge(ProcessLabels.environment(chat: label)) { _, new in new }
            process.environment = environment

            let status = Status(run_id: id, scenario: scenario, status: .running, sourceChatID: source, startedAt: Date(), tempRootPath: runRoot.path)
            // Known before the process runs, so that a crash of the app leaves a trace that the next start settles.
            try store(status)
            ProcessSweeper.shared.begin(chat: label)
            do { try process.run() } catch {
                ProcessSweeper.shared.end(chat: label)
                var failed = status
                failed.status = .failed; failed.reason = "launch_failed"; failed.finishedAt = Date()
                failed.tempRootCleaned = AutonomyVerificationRunner.removeTree(runRoot.path)
                try? store(failed)
                throw error
            }
            active = Active(status: status, process: process, runRoot: runRoot, label: label, rig: rig, slot: slot)
            let deadline = Date().addingTimeInterval(timeout(scenario))
            task = Task { [weak self] in await Self.watch(process, until: deadline); await self?.ended(id, timedOut: Date() >= deadline) }
            return status
        } catch {
            _ = AutonomyVerificationRunner.removeTree(runRoot.path)
            throw error
        }
    }

    private static func watch(_ process: Process, until deadline: Date) async {
        while process.isRunning, Date() < deadline { do { try await Task.sleep(for: .milliseconds(100)) } catch { return } }
    }

    private func ended(_ id: String, timedOut: Bool) async {
        guard let run = active, run.status.run_id == id else { return }
        // Read first: the end below replaces the status of a process that hangs.
        let isDone = !run.process.isRunning
        let isGone = await AutonomyVerificationRunner.confirmExit(of: run.process, group: run.process.processIdentifier, label: run.label)
        // A restart may have ended the run meanwhile.
        guard active?.status.run_id == id else { return }
        let report = (try? Data(contentsOf: run.runRoot.appendingPathComponent("report.json"))).flatMap { try? AutonomySelfCheckReport.decoder().decode(AutonomySelfCheckReport.self, from: $0) }
        let exit = isDone ? run.process.terminationStatus : -1
        let passed = isDone && exit == 0 && report?.passed == true
        let reason: String? = passed ? nil : !isDone && timedOut ? "timed_out" : report == nil
            ? "exit_\(exit): " + AutonomyVerificationRunner.tail(run.runRoot.appendingPathComponent("errors.log"), limit: 1000) : "scenario_failed"
        if !isGone { AppLog.lifecycle.error("Autonomy self-check: processes are still alive") }
        settle(passed ? .passed : .failed, reason: reason, report: report)
    }

    /// The app restarts or quits. The run ends now, without waiting for its result.
    func abortForRestart() {
        guard let run = active else { return }
        task?.cancel()
        ProcessGroupTerminator.terminate(group: run.process.processIdentifier)
        // The process does not catch the signal, so this is short; a folder that is written to cannot be removed.
        let deadline = Date().addingTimeInterval(1)
        while run.process.isRunning, Date() < deadline { usleep(10_000) }
        settle(.aborted, reason: "app_restart", report: nil)
    }

    private func settle(_ state: State, reason: String?, report: AutonomySelfCheckReport?) {
        guard let run = active else { return }
        active = nil; task = nil
        ProcessSweeper.shared.end(chat: run.label)
        _ = AutonomyVerificationRunner.removeTree(run.runRoot.path)
        var status = run.status
        status.status = state; status.reason = reason; status.report = report
        status.finishedAt = Date(); status.durationMs = Int(Date().timeIntervalSince(status.startedAt) * 1000)
        status.tempRootCleaned = !FileManager.default.fileExists(atPath: run.runRoot.path)
        do { try store(status) } catch { AppLog.lifecycle.error("Autonomy self-check status not saved: \(error.localizedDescription, privacy: .public)") }
        run.slot.release(); run.rig.release()
        AppLog.lifecycle.notice("Autonomy self-check \(status.scenario.rawValue, privacy: .public): \(state.rawValue, privacy: .public)")
        model.verificationObserver.reconcileAll()
    }

    // MARK: Files

    /// Settles what an earlier start of the app left. Another running copy of the app keeps its run.
    func sweepStaleArtifacts() {
        guard active == nil, (try? Self.createFolder(runs)) != nil, let rig = Lease.acquire(directory.appendingPathComponent("rig.lock").path) else { return }
        defer { rig.release() }
        let manager = FileManager.default
        for name in (try? manager.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasSuffix(Self.requestSuffix) { unlink(directory.appendingPathComponent(name).path) }
        if Self.isOwnFolder(runsBaseDirectory.path) {
            for name in (try? manager.contentsOfDirectory(atPath: runsBaseDirectory.path)) ?? [] {
                let path = runsBaseDirectory.appendingPathComponent(name).path
                if Self.isOwnFolder(path), !AutonomyVerificationRunner.removeTree(path) { AppLog.lifecycle.error("Stale autonomy self-check folder not removed") }
            }
        }
        let files = ((try? manager.contentsOfDirectory(atPath: runs.path)) ?? []).filter { $0.hasSuffix(".status.json") }.map(runs.appendingPathComponent) + [latest]
        for file in files {
            guard var status = Self.read(file), status.status == .running else { continue }
            status.status = .aborted; status.reason = "app_restarted"; status.finishedAt = Date()
            status.tempRootCleaned = !manager.fileExists(atPath: status.tempRootPath)
            try? Self.write(status, to: file)
        }
    }

    private func store(_ status: Status) throws {
        try Self.write(status, to: statusFile(status.run_id))
        try Self.write(status, to: latest)
    }
    private static func read(_ file: URL) -> Status? { (try? Data(contentsOf: file)).flatMap { try? AutonomySelfCheckReport.decoder().decode(Status.self, from: $0) } }
    private static func write(_ value: some Encodable, to file: URL) throws {
        let partial = file.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        try AutonomySelfCheckReport.encoder().encode(value).write(to: partial)
        guard chmod(partial.path, 0o600) == 0, rename(partial.path, file.path) == 0 else {
            unlink(partial.path)
            throw CocoaError(.fileWriteUnknown)
        }
    }
    private static func newFile(_ url: URL) throws -> FileHandle {
        try Data().write(to: url)
        return try FileHandle(forWritingTo: url)
    }
    private static func createFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard isOwnFolder(url.path), chmod(url.path, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
    }
    /// A folder of this user that is no link.
    private static func isOwnFolder(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR && info.st_uid == getuid()
    }

    /// One of the heavy slots that all builds of this Mac share (`host_locks.py`).
    @MainActor private final class HeavySlot {
        let token = UUID().uuidString.lowercased()
        private let lease: Lease, path: String

        init?(locks: URL, count: Int) {
            try? FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for index in 0..<max(1, count) {
                let path = locks.appendingPathComponent("heavy-slot-\(index).lock").path
                guard let lease = Lease.acquire(path) else { continue }
                self.lease = lease; self.path = path
                let holder = HeavySlotHolder(token: token, pid: ProcessInfo.processInfo.processIdentifier, bootTime: ProcessTable.bootTimeSeconds())
                guard let data = try? JSONEncoder().encode(holder), Self.fill(path, data) else { release(); return nil }
                return
            }
            return nil
        }
        func release() {
            // An owner in a free file would look like a build that crashed.
            _ = Self.fill(path, Data())
            lease.release()
        }
        /// In place: the lock belongs to this file, not to its name.
        private static func fill(_ path: String, _ data: Data) -> Bool {
            let file = open(path, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
            guard file >= 0 else { return false }
            defer { close(file) }
            return ftruncate(file, 0) == 0 && data.withUnsafeBytes { pwrite(file, $0.baseAddress, $0.count, 0) } == data.count
        }
    }
}
