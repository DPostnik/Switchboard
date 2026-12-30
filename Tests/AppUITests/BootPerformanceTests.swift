import Foundation
import os
import Testing
import TestSupport
import AgentContract
@testable import ClaudeAdapter
@testable import AppCore
@testable import AppUI

private actor SlowBootAgent: AgentIntegration {
    nonisolated let events: AsyncStream<AgentEvent>
    private let sink: AsyncStream<AgentEvent>.Continuation
    private let context: AgentContext
    private let connectDelay: Duration
    private let limitsDelay: Duration
    private(set) var connects = 0
    private(set) var limitsCalls = 0
    private var releaseConnect: CheckedContinuation<Void, Never>?
    private var unblocked = false
    private let gated: Bool

    init(connection: AgentConnectionID, connectDelay: Duration = .zero, limitsDelay: Duration = .zero, gated: Bool = false) {
        self.context = AgentContext(connection: connection, accountRevision: UUID())
        self.connectDelay = connectDelay
        self.limitsDelay = limitsDelay
        self.gated = gated
        (events, sink) = AsyncStream.makeStream()
    }

    func unblockConnect() {
        unblocked = true
        releaseConnect?.resume()
        releaseConnect = nil
    }

    private var descriptorValue: AgentDescriptor {
        AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: [.interactiveSessions, .accountLimits],
                        permissions: AgentPermissionSupport(roleProfiles: true), routes: [.direct])
    }

    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> {
        connects += 1
        if gated && !unblocked { await withCheckedContinuation { releaseConnect = $0 } }
        if connectDelay > .zero { try? await Task.sleep(for: connectDelay) }
        return .success(descriptorValue)
    }
    func descriptor() async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .success(.init(authenticated: true, plan: nil)) }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .rejected(.unsupported(.authenticationManagement)) }
    func models() async -> AgentResult<[AgentModelInfo]> { .success([]) }
    func limits() async -> AgentResult<AccountLimits> {
        limitsCalls += 1
        if limitsDelay > .zero { try? await Task.sleep(for: limitsDelay) }
        return .rejected(.unsupported(.accountLimits))
    }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .rejected(.unsupported(.toolRegistration)) }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> { .unavailable }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> { .unavailable }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { .unavailable }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { .unavailable }
    func rejectInteraction(_ id: UUID) async {}
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { .success([]) }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> { .unavailable }
    func cancelGeneration(_ id: UUID) async {}
}

@Test func claudeConnectDoesNotDuplicateAuthStatusCheck() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let log = root.appendingPathComponent("calls.log")
    let binary = root.appendingPathComponent("claude")
    let script = """
    #!\(fixturePython)
    import json, sys
    with open(\(String(reflecting: log.path)), "a", encoding="utf-8") as f:
        f.write(" ".join(sys.argv[1:]) + "\\n")
    if sys.argv[1:] == ["--version"]:
        print("\(ClaudeRuntime.pinnedVersion) (Claude Code)")
    elif sys.argv[1:] == ["auth", "status", "--json"]:
        print(json.dumps({"loggedIn": True, "apiProvider": "firstParty", "email": "user@example.com", "orgId": "org-1", "authMethod": "oauth"}))
    else:
        sys.exit(1)
    """
    try Data(script.utf8).write(to: binary)
    try installFixtureExecutable(at: binary)

    let adapter = ClaudeIntegration()
    let home = root.appendingPathComponent("home")
    _ = try await adapter.connect(.init(executable: binary, home: home)).value()

    // Immediate post-connect account() reuses connect()'s fresh result without a second subprocess.
    let first = try await adapter.account().value()
    #expect(first.authenticated)
    var calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    #expect(calls.filter { $0 == "auth status --json" }.count == 1)

    // Subsequent account() checks run a fresh subprocess as before.
    let second = try await adapter.account().value()
    #expect(second.authenticated)
    calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
    #expect(calls.filter { $0 == "auth status --json" }.count == 2)
    await adapter.disconnect()
}

@Test @MainActor func launchAgentIDsSkipsArchivedOnlyNonLaunchAgents() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: root.path)
    var archivedAntigravity = Chat(session: .init(connection: AgentIntegrationFactory.antigravityProfile.connection, nativeID: "ag-1"),
                                   projectID: project.id, title: "Archived AG", model: "m")
    archivedAntigravity.archived = true
    let activeClaude = Chat(session: .init(connection: .appClaude, nativeID: "cl-1"),
                            projectID: project.id, title: "Active Claude", model: "m")
    var state = SavedState()
    state.projects = [project]
    state.chats = [archivedAntigravity, activeClaude]
    state.defaultConnection = .originalCodex
    try await store.save(state)

    let model = WorkspaceModel(
        agents: [
            AgentRegistration(profile: AgentIntegrationFactory.codexProfile, integration: SlowBootAgent(connection: .originalCodex),
                              home: root.appendingPathComponent("codex"), generationHome: root.appendingPathComponent("codex"), generationExecutable: nil),
            AgentRegistration(profile: AgentIntegrationFactory.claudeProfile, integration: SlowBootAgent(connection: .appClaude),
                              home: root.appendingPathComponent("claude"), generationHome: root.appendingPathComponent("claude"), generationExecutable: nil),
            AgentRegistration(profile: AgentIntegrationFactory.antigravityProfile, integration: SlowBootAgent(connection: AgentIntegrationFactory.antigravityProfile.connection),
                              home: root.appendingPathComponent("ag"), generationHome: root.appendingPathComponent("ag"), generationExecutable: nil)
        ],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("codex"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.state = state

    // Codex (.connectsAtLaunch) + Claude (active chat) connect; Antigravity (archived-only) does not.
    let ids = model.launchAgentIDs(jobEngines: [], continuations: [])
    #expect(ids.contains(.originalCodex))
    #expect(ids.contains(.appClaude))
    #expect(!ids.contains(AgentIntegrationFactory.antigravityProfile.connection))

    // An enabled job for Antigravity brings it into the launch set.
    let withJob = model.launchAgentIDs(jobEngines: [JobEngine.antigravity], continuations: [])
    #expect(withJob.contains(AgentIntegrationFactory.antigravityProfile.connection))
    await model.shutdown()
}

@Test @MainActor func bootUnblocksUIBeforeSlowAgentsFinishConnecting() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: root.path)
    let claudeChat = Chat(session: .init(connection: .appClaude, nativeID: "cl-active"), projectID: project.id, title: "Active", model: "m")
    var state = SavedState(); state.projects = [project]; state.chats = [claudeChat]
    try await store.save(state)

    let slowCodex = SlowBootAgent(connection: .originalCodex, limitsDelay: .seconds(5), gated: true)
    let slowClaude = SlowBootAgent(connection: .appClaude, limitsDelay: .seconds(5), gated: true)
    let model = WorkspaceModel(
        agents: [
            AgentRegistration(profile: AgentIntegrationFactory.codexProfile, integration: slowCodex,
                              home: root.appendingPathComponent("codex"), generationHome: root.appendingPathComponent("codex"), generationExecutable: nil),
            AgentRegistration(profile: AgentIntegrationFactory.claudeProfile, integration: slowClaude,
                              home: root.appendingPathComponent("claude"), generationHome: root.appendingPathComponent("claude"), generationExecutable: nil)
        ],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("codex"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )

    await model.boot()
    // UI is already unblocked while slow agent connections are still in flight.
    #expect(!model.isBootstrapping)
    #expect(model.isLaunchConnecting)
    #expect(!model.readyForRestart)

    // Wait for both parallel connect tasks to reach their gate, then release both.
    for _ in 0..<200 {
        let codexCount = await slowCodex.connects
        let claudeCount = await slowClaude.connects
        if codexCount >= 1 && claudeCount >= 1 { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await slowCodex.connects == 1)
    #expect(await slowClaude.connects == 1)
    await slowCodex.unblockConnect()
    await slowClaude.unblockConnect()

    // Launch connect finishes without waiting for the 5-second limits probes.
    let started = ContinuousClock.now
    await model.launchConnectTask?.value
    let elapsed = started.duration(to: .now)
    #expect(elapsed < .seconds(2))
    #expect(!model.isLaunchConnecting)
    #expect(model.connected)
    #expect(model.claudeConnected)
    #expect(model.readyForRestart)
    await model.shutdown()
}

@Test @MainActor func projectFolderMissingCachesAndRefreshesOffMainActor() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("proj", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: folder.path)
    let model = WorkspaceModel(store: store, summaryHome: root.appendingPathComponent("codex"))
    model.state.projects = [project]

    // First lookup populates cache (folder exists).
    #expect(!model.projectFolderMissing(project))

    // Removing the folder on disk does not re-stat synchronously on every sidebar render while cached.
    try FileManager.default.removeItem(at: folder)
    #expect(!model.projectFolderMissing(project))

    // Background refresh updates the cache cleanly.
    model.refreshProjectFolderCache()
    for _ in 0..<100 where !model.projectFolderMissing(project) {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.projectFolderMissing(project))
    await model.shutdown()
}

@Test func claudeProbeAccountCacheReusesWithinTTLAndInvalidatesOnCredentialSourceSwitch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let log = root.appendingPathComponent("calls.log")
    let accountFile = root.appendingPathComponent("account.json")
    try Data(#"{"loggedIn":true,"apiProvider":"firstParty","email":"one@example.com","orgId":"org-1","authMethod":"oauth"}"#.utf8).write(to: accountFile)
    let binary = root.appendingPathComponent("claude")
    let script = """
    #!\(fixturePython)
    import json, sys
    with open(\(String(reflecting: log.path)), "a", encoding="utf-8") as f:
        f.write(" ".join(sys.argv[1:]) + "\\n")
    if sys.argv[1:] == ["--version"]:
        print("\(ClaudeRuntime.pinnedVersion) (Claude Code)")
    elif sys.argv[1:] == ["auth", "status", "--json"]:
        with open(\(String(reflecting: accountFile.path)), "r", encoding="utf-8") as af:
            print(af.read())
    elif "-p" in sys.argv[1:]:
        print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "ok"}))
    else:
        sys.exit(1)
    """
    try Data(script.utf8).write(to: binary)
    try installFixtureExecutable(at: binary)

    let activeSource = OSAllocatedUnfairLock(initialState: "keychain-v1")
    let adapter = ClaudeIntegration(accountProbeTTL: 60, credentialStamp: { _ in activeSource.withLock { $0 } })
    let home = root.appendingPathComponent("home")
    let descriptor = try await adapter.connect(.init(executable: binary, home: home)).value()

    func authStatusCalls() throws -> Int {
        try String(contentsOf: log, encoding: .utf8)
            .split(separator: "\n")
            .filter { $0 == "auth status --json" }
            .count
    }

    #expect(try authStatusCalls() == 1)

    // Cached probeAccount(allowCache: true) reuses connect()'s result while credential source and TTL are unchanged.
    let cached1 = try await adapter.probeAccount(allowCache: true).value()
    #expect(cached1.authenticated)
    #expect(try authStatusCalls() == 1)

    // Negative test: switching the credential source invalidates cache immediately
    // and detects the new account identity (bumping context).
    activeSource.withLock { $0 = "keychain-v2" }
    try Data(#"{"loggedIn":true,"apiProvider":"firstParty","email":"two@example.com","orgId":"org-2","authMethod":"oauth"}"#.utf8).write(to: accountFile)
    let afterTokenSwitch = try await adapter.probeAccount(allowCache: true).value()
    #expect(afterTokenSwitch.authenticated)
    #expect(try authStatusCalls() == 2)
    let newContext = try await adapter.descriptor().value().context
    #expect(newContext != descriptor.context)

    // Negative test: modifying .credentials.json in home also invalidates cache.
    try Data(#"{"rev":1}"#.utf8).write(to: home.appendingPathComponent(".credentials.json"))
    let afterFileChange = try await adapter.probeAccount(allowCache: true).value()
    #expect(afterFileChange.authenticated)
    #expect(try authStatusCalls() == 3)

    // Unchanged credential source reuses the refreshed cache entry.
    _ = try await adapter.probeAccount(allowCache: true).value()
    #expect(try authStatusCalls() == 3)
    await adapter.disconnect()
}

@Test func claudeProfileCommandUsesTerminationHandlerAndEnforcesCancellation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let home = root.appendingPathComponent("home")
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

    let fast = root.appendingPathComponent("fast")
    try Data("#!\(fixturePython)\nprint('hello')\n".utf8).write(to: fast)
    try installFixtureExecutable(at: fast)

    let (code, data) = try await ClaudeProfile.command(executable: fast, home: home, arguments: [])
    #expect(code == 0)
    #expect(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == "hello")

    let slow = root.appendingPathComponent("slow")
    try Data("#!\(fixturePython)\nimport time\ntime.sleep(30)\n".utf8).write(to: slow)
    try installFixtureExecutable(at: slow)

    let task = Task {
        try await ClaudeProfile.command(executable: slow, home: home, arguments: [], timeout: 10)
    }
    try await Task.sleep(for: .milliseconds(100))
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("Expected CancellationError")
    } catch is CancellationError {
        // Expected
    }
}

@Test @MainActor func bootReadinessGatesUnblockUIAndAwaitOnFirstUse() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("boot-gates-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: root.path)
    var state = SavedState()
    state.projects = [project]
    try await store.save(state)

    let model = WorkspaceModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("codex"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )

    await model.boot()
    #expect(!model.isBootstrapping)
    // Explicit readiness gates exist for boot subsystems.
    #expect(model.handoffReadyTask != nil)
    #expect(model.schedulerReadyTask != nil)
    #expect(model.installationsReadyTask != nil)
    #expect(model.attentionReadyTask != nil)
    #expect(model.pullRequestsReadyTask != nil)
    #expect(model.mailBrokerReadyTask != nil)
    #expect(model.chromePolicyReadyTask != nil)

    // First-use consumer (`saveJob`) awaits scheduler readiness cleanly even immediately after boot().
    var job = ManagedJob()
    job.name = "Gate Test Job"
    job.prompt = "Check readiness"
    job.projectID = project.id
    job.enabled = false
    let saved = await model.saveJob(job)
    #expect(saved)
    #expect(model.schedulerReady)
    #expect(model.jobLedger.jobs.contains { $0.id == job.id })

    await model.awaitBootReadiness()
    await model.launchConnectTask?.value
    #expect(model.readyForRestart)
    await model.shutdown()
}

/// A suspended launch resumes inside a main-queue job, and `boot()` never runs under the app's run loop.
@Test @MainActor func ordinaryLaunchNeverSuspendsBeforeTheAppStarts() async {
    var otherTaskRan = false
    let other = Task { @MainActor in otherTaskRan = true }
    let handled = await AppEntry.runCommand(arguments: ["Switchboard"])
    #expect(!handled)
    #expect(!otherTaskRan, "A launch command left the main actor; mark its run(arguments:) @MainActor")
    await other.value
}
