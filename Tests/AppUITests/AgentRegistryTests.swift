import Foundation
import Testing
import AgentContract
import ClaudeAdapter
@testable import AppCore
@testable import AppUI

// Stage B: the app holds N agent connections. A third agent is one more registration; routing, state and events
// reach it without any change to the app's code.

private let thirdConnection = AgentConnectionID(agent: AgentID(rawValue: "third-agent"), id: UUID())

/// A minimal per-chat agent: connects, reports a signed-in account and records the interactions it is told to reject.
private actor ThirdAgent: AgentIntegration {
    nonisolated let events: AsyncStream<AgentEvent>
    private let sink: AsyncStream<AgentEvent>.Continuation
    private let context = AgentContext(connection: thirdConnection, accountRevision: UUID())
    private(set) var connects = 0
    private(set) var rejected: [UUID] = []
    private(set) var generations: [AgentGenerationRequest] = []
    private(set) var cancelledGenerations: [UUID] = []
    private(set) var historyReads = 0
    private(set) var pausedHandoff: CheckedContinuation<Void, Never>?
    private var handoffReleased = false
    func resumeHandoff() {
        handoffReleased = true
        pausedHandoff?.resume()
        pausedHandoff = nil
    }
    private(set) var preparations: [AgentExecutionRequest] = []
    private(set) var submissions: [AgentExecutionRequest] = []
    private let handoffMode: String?
    private var afterPrepare: (@Sendable () async -> Void)?
    init(handoffMode: String? = nil) {
        self.handoffMode = handoffMode
        (events, sink) = AsyncStream.makeStream()
    }
    func setAfterPrepare(_ action: @escaping @Sendable () async -> Void) { afterPrepare = action }
    func emit(_ event: AgentEvent) { sink.yield(event) }
    private var descriptorValue: AgentDescriptor {
        AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: handoffMode == nil ? [.interactiveSessions] : [.interactiveSessions, .isolatedGeneration, .modelDiscovery],
                        permissions: AgentPermissionSupport(roleProfiles: true), routes: [.direct])
    }
    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> { connects += 1; return .success(descriptorValue) }
    func descriptor() async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .success(.init(authenticated: true, plan: nil)) }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .rejected(.unsupported(.authenticationManagement)) }
    func models() async -> AgentResult<[AgentModelInfo]> {
        .success(handoffMode == nil ? [] : [.init(id: "source-model", displayName: "Source", efforts: ["high"])])
    }
    func limits() async -> AgentResult<AccountLimits> { .rejected(.unsupported(.accountLimits)) }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .rejected(.unsupported(.toolRegistration)) }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> {
        guard handoffMode != nil else { return .unavailable }
        if let issue = descriptorValue.validate(request) { return .rejected(issue) }
        preparations.append(request)
        await afterPrepare?()
        return .success(.init(connection: thirdConnection, nativeID: "handoff-target"))
    }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> {
        guard handoffMode != nil else { return .unavailable }
        if let issue = descriptorValue.validate(request) { return .rejected(issue) }
        submissions.append(request)
        if handoffMode == "uncertain" { return .failed(.init(delivery: .uncertain, diagnostic: "Fixture lost connection")) }
        return .success(.init(context: context, requestID: request.id, session: request.session, turnID: "handoff-turn"))
    }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { .unavailable }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { .unavailable }
    func rejectInteraction(_ id: UUID) async { rejected.append(id) }
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> {
        guard context == self.context else { return .rejected(.staleContext) }
        guard handoffMode != nil, session.nativeID == "handoff-source" else { return .success([]) }
        historyReads += 1
        if !handoffReleased,
           (handoffMode == "history" && historyReads == 1) || (handoffMode == "revalidate" && historyReads == 2) {
            await withCheckedContinuation { pausedHandoff = $0 }
        }
        return .success([.init(id: "source-turn", items: [.init(id: "source-message", kind: "user", text: "Continue reviewing")],
            startedAt: nil, completedAt: nil, duration: nil, isComplete: true)])
    }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> {
        guard let handoffMode else { return .unavailable }
        if let issue = descriptorValue.validate(request) { return .rejected(issue) }
        generations.append(request)
        if !handoffReleased, handoffMode == "generate", generations.count == 1 {
            // Model a provider response that crosses the cancellation request.
            await withCheckedContinuation { pausedHandoff = $0 }
        }
        return .success(.title("Review"))
    }
    func cancelGeneration(_ id: UUID) async { cancelledGenerations.append(id) }
}

private let thirdProfile = AgentProfile(
    connection: thirdConnection, engine: JobEngine(rawValue: "third"), name: "Third", productName: "Third CLI", traits: [],
    accountLine: { $0.authenticated ? "Third · on" : "Third · off" }, accountLabel: { _ in "Third account" }, signInPrompt: { "Sign in to Third" },
    noLimitsNotice: nil, browserImportTool: "browser_import_session", remoteAgent: "third",
    restartRequester: (key: "thirdSession", environment: "THIRD_SESSION_ID"), routineCapabilities: nil,
    accountCopy: AgentAccountCopy(section: { "Third" }, signIn: { "Sign in" }, signOut: { "Sign out" }, note: nil,
                                  limitsScope: { "Third limits" }, limitsSignIn: { "Sign in to see limits" }, handoffSignIn: nil),
    modelCatalog: nil)

@MainActor private func model(root: URL, third: ThirdAgent) -> WorkspaceModel {
    let agents = AgentIntegrationFactory.registrations(summaryHome: root.appendingPathComponent("codex"), claudeHome: root.appendingPathComponent("claude"),
                                                       antigravityHome: root.appendingPathComponent("antigravity"))
        + [AgentRegistration(profile: thirdProfile, integration: third, home: root.appendingPathComponent("third"),
                             generationHome: root.appendingPathComponent("third"), generationExecutable: nil)]
    return WorkspaceModel(agents: agents, store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                     capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                     summaryHome: root.appendingPathComponent("codex"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
}

@Test @MainActor func registryKeepsTheFactoryOrderAndProfiles() {
    let model = WorkspaceModel(summaryResources: nil)
    let antigravity = AgentIntegrationFactory.antigravityProfile.connection
    #expect(model.agentIDs == [.originalCodex, .appClaude, antigravity])
    #expect(model.agentIDs == AgentIntegrationFactory.profiles.map(\.connection))
    #expect(model.agentName(.originalCodex) == "Codex" && model.agentName(.appClaude) == "Claude")
    #expect(model.agentName(antigravity) == "Antigravity" && model.traits(antigravity) == [.sharedEngine, .sessionModels, .remoteChatSettings, .chatDirectory, .adapterHistory])
    #expect(model.connection(for: .codex) == .originalCodex && model.connection(for: .claude) == .appClaude)
    #expect(model.connection(for: JobEngine(rawValue: "unknown")) == nil)
    // Only the factory's traits tell agents apart.
    #expect(model.traits(.originalCodex).isSuperset(of: [.connectsAtLaunch, .sharedEngine, .remoteChatSettings]))
    #expect(model.traits(.appClaude).isSuperset(of: [.catalogModels, .remoteChatSettings, .chatDirectory, .chatSearchHost, .adapterHistory]))
    // Codex gets the chat tools too, but chat search stays on Claude.
    #expect(model.traits(.originalCodex).contains(.chatDirectory) && !model.traits(.originalCodex).contains(.chatSearchHost))
    #expect(model.traits(.appClaude).isDisjoint(with: [.connectsAtLaunch, .sharedEngine]))
    #expect(model.chatSearchAgent == .appClaude)
    // An unknown connection is never served, never named as another agent and has no traits.
    let unknown = AgentConnectionID(agent: AgentID(rawValue: "other"), id: UUID())
    #expect(!model.isRegistered(unknown) && model.client(unknown) == nil && model.traits(unknown).isEmpty && model.agentName(unknown) == "other")
    // Every registered agent runs scheduled jobs (ACP agent: user request 2026-12-09), and only those the build knows.
    #expect(Set(AgentIntegrationFactory.scheduled.keys) == Set(JobEngine.known) && Set(AgentIntegrationFactory.scheduledReadiness.keys) == Set(JobEngine.known))
    #expect(Set(AgentIntegrationFactory.profiles.map(\.engine)) == Set(JobEngine.known))
    #expect(AgentIntegrationFactory.quotaProvider(.antigravity) == .antigravity && AgentIntegrationFactory.quotaProvider(.gemini) == nil)
    #expect(AgentIntegrationFactory.quotaProvider(JobEngine(rawValue: "unknown")) == nil)
}

@Test @MainActor func connectionStatePublishesTheModel() {
    let model = WorkspaceModel(summaryResources: nil)
    var changes = 0
    let observation = model.objectWillChange.sink { changes += 1 }
    defer { observation.cancel() }
    model.agentStates[.appClaude]?.authenticated = true
    model.agentStates[.originalCodex]?.connected = true
    #expect(changes == 2)
    #expect(model.claudeAuthenticated && model.connected && !model.claudeConnected && !model.authenticated)
}

@Test @MainActor func aThirdAgentConnectsRoutesAndReceivesEventsThroughTheRegistry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("registry-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let third = ThirdAgent()
    let model = model(root: root, third: third)
    #expect(model.agentIDs == [.originalCodex, .appClaude, AgentIntegrationFactory.antigravityProfile.connection,
                               thirdConnection])
    model.state.model = "codex-default"

    await model.connect(thirdConnection)
    #expect(await third.connects == 1)
    #expect(model.agentState(thirdConnection).connected && model.agentState(thirdConnection).authenticated)
    #expect(model.agentState(thirdConnection).descriptor?.context.connection == thirdConnection)
    // The other connections are untouched, and the third agent's empty model list leaves Codex's default model alone.
    #expect(!model.agentState(.originalCodex).connected && !model.agentState(.appClaude).connected)
    #expect(model.state.model == "codex-default")

    let project = Project(path: root.path)
    let chat = Chat(session: AgentSessionReference(connection: thirdConnection, nativeID: "session-1"), projectID: project.id, title: "T", model: "")
    model.state.projects = [project]; model.state.chats = [chat]
    #expect(try model.clientForChat(chat.id) === model.client(thirdConnection))
    #expect(model.chatIsAvailable(chat.id) && model.chatConnected(chat.id) && model.chatAuthenticated(chat.id))
    #expect(model.supportsSummaries(chat) && model.canGenerateSummary(chat))
    #expect(model.summaryConnection(for: chat) == thirdConnection)
    model.state.archiveSummariesUseCodex = true
    #expect(model.summaryConnection(for: chat) == .originalCodex)
    #expect(!model.canGenerateSummary(chat))
    model.state.archiveSummariesUseCodex = nil
    #expect(model.generationEnvironment(for: chat.id, workspace: "w").home == root.appendingPathComponent("third"))

    // Events arrive through the connection's own loop: an interaction for an unknown session is rejected on it.
    model.chatID = chat.id
    await model.startEventLoops()
    let stray = AgentSessionReference(connection: thirdConnection, nativeID: "unknown")
    let strayID = UUID()
    await third.emit(AgentEvent(session: stray, payload: .interaction(AgentInteraction(id: strayID, session: stray, turn: nil,
        kind: .approval(canAllow: true), reason: nil, details: "ls"))))
    for _ in 0..<200 where await third.rejected.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await third.rejected == [strayID])

    let session = try #require(chat.nativeSession)
    let requestID = UUID()
    await model.receive(AgentEvent(session: session, payload: .interaction(AgentInteraction(id: requestID, session: session, turn: nil,
        kind: .approval(canAllow: true), reason: nil, details: "ls"))), from: thirdConnection)
    #expect(model.pending.map(\.interaction.id) == [requestID])
    await model.receive(AgentEvent(session: session, payload: .delta(turn: "t1", item: "a1", text: "hi")), from: thirdConnection)
    // A warning (a skipped folder grant) is not an error: it fills its own neutral notice.
    model.error = nil
    await model.receive(AgentEvent(session: nil, payload: .warning("skipped folder")), from: thirdConnection)
    #expect(model.warning == "skipped folder" && model.error == nil)

    // Losing a per-chat engine signs only that connection out and clears only its requests.
    await model.receive(AgentEvent(session: nil, payload: .disconnected), from: thirdConnection)
    #expect(!model.agentState(thirdConnection).connected && !model.agentState(thirdConnection).authenticated)
    #expect(model.pending.isEmpty)
    await model.shutdown()
}

@Test @MainActor func claudeCatalogReachesTheAppInNeutralForm() throws {
    let model = WorkspaceModel(summaryResources: nil)
    #expect(model.modelCatalog(.originalCodex) == nil)
    let catalog = try #require(model.modelCatalog(.appClaude))
    #expect(catalog.entries.map(\.id) == ClaudeModel.catalog.map(\.id))
    #expect(catalog.entries.map(\.menuTitle) == ClaudeModel.catalog.map(\.menuTitle))
    #expect(catalog.runnable.map(\.id) == ClaudeModel.catalog.filter { $0.isSupported() }.map(\.id))
    #expect(catalog.current.map(\.id) == ClaudeModel.current.map(\.id) && catalog.previous.map(\.id) == ClaudeModel.previous.map(\.id))
    #expect(catalog.defaultModel == ClaudeModel.defaultID && catalog.resolveModel(" ") == ClaudeModel.defaultID && catalog.resolveModel("custom") == "custom")
    #expect(catalog.efforts.map(\.id) == ClaudeEffort.allCases.map(\.rawValue) && catalog.defaultEffort.id == ClaudeEffort.defaultLevel.rawValue)
    #expect(catalog.resolveEffort("bogus") == "medium" && catalog.isDispatchableEffort("") && !catalog.isDispatchableEffort("bogus"))
    #expect(catalog.advisors.map(\.id) == ClaudeAdvisor.options.map(\.id))
    #expect(catalog.advisor("opus", "claude-sonnet-5-5") == "opus" && catalog.advisor("opus", "claude-opus-5-5") == nil)
    #expect(catalog.title("") == ClaudeModel.title(for: "") && catalog.requirementNote("claude-opus-5-5") == nil)
    // The composer's catalog values for a Claude chat and the Codex defaults stay apart.
    model.state.claudeModel = nil; model.state.model = "codex-default"
    #expect(model.resolvedDefaultModel(.appClaude) == ClaudeModel.defaultID && model.resolvedDefaultModel(.originalCodex) == "codex-default")
    #expect(model.defaultModelSetting(.appClaude) == "" && model.defaultModelSetting(.originalCodex) == "codex-default")
}

/// Counts connects; stands in for Gemini when its CLI is missing.
private actor CountingAgent: AgentIntegration {
    nonisolated let events: AsyncStream<AgentEvent>
    private(set) var connects = 0
    init() { events = AsyncStream { $0.finish() } }
    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> { connects += 1; return .unavailable }
    func descriptor() async -> AgentResult<AgentDescriptor> { .unavailable }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .unavailable }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .unavailable }
    func models() async -> AgentResult<[AgentModelInfo]> { .unavailable }
    func limits() async -> AgentResult<AccountLimits> { .unavailable }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> { .unavailable }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> { .unavailable }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { .unavailable }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { .unavailable }
    func rejectInteraction(_ id: UUID) async {}
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { .unavailable }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> { .unavailable }
    func cancelGeneration(_ id: UUID) async {}
}

private final class Flag: @unchecked Sendable { var value = false }

@Test @MainActor func geminiStaysRegisteredButStartsNothingWithoutItsCLI() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("registry-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let installed = Flag(), counting = CountingAgent()
    var profile = AgentIntegrationFactory.antigravityProfile
    let copy = try #require(profile.installation)
    profile.installation = AgentInstallation(isInstalled: { installed.value }, missing: copy.missing, hint: copy.hint)
    profile.legacy = true
    let antigravity = profile.connection
    let agents = AgentIntegrationFactory.registrations(antigravity: counting, antigravityProfile: profile,
                                                       summaryHome: root.appendingPathComponent("codex"),
                                                       claudeHome: root.appendingPathComponent("claude"),
                                                       antigravityHome: root.appendingPathComponent("antigravity"))
    let model = WorkspaceModel(agents: agents, store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                          summaryHome: root.appendingPathComponent("codex"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    // Registered (stored chats keep routing to it) but not selectable, and nothing starts.
    #expect(model.agentIDs.contains(antigravity) && !model.selectableAgentIDs.contains(antigravity) && !model.agentState(antigravity).installed)
    // A legacy agent nobody uses has no Settings section; a stored chat of it brings the section (and its install row) back.
    #expect(profile.legacy && !model.accountAgentIDs.contains(antigravity))
    #expect(model.accountAgentIDs == model.agentIDs.filter { $0 != antigravity })
    let stored = Chat(session: AgentSessionReference(connection: antigravity, nativeID: "legacy-session"), projectID: UUID(), title: "Old", model: "")
    model.state.chats = [stored]
    #expect(model.accountAgentIDs.contains(antigravity))
    model.state.chats = []
    #expect(copy.missing() == L10n.text("Antigravity не установлен", "Antigravity not installed"))
    #expect(profile.accountLine(model.agentState(antigravity)).contains("Antigravity"))
    model.state.defaultConnection = antigravity
    #expect(model.currentAgent == .originalCodex)
    model.selectAgent(antigravity)
    await model.connect(antigravity)
    await model.login(antigravity)
    #expect(await counting.connects == 0 && !model.agentState(antigravity).connected)
    #expect(profile.scheduledJobs && AgentIntegrationFactory.scheduled[profile.engine] != nil)
    // Once the CLI appears, a check lists it and a connect starts it.
    installed.value = true
    model.refreshInstallations()
    #expect(model.selectableAgentIDs.contains(antigravity) && model.currentAgent == antigravity && model.accountAgentIDs.contains(antigravity))
    await model.connect(antigravity)
    #expect(await counting.connects == 1)
    await model.shutdown()
}

@Test @MainActor func antigravityStartsNewChatsOnNeonMediumUntilTheUserSavesAnotherDefault() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("registry-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let model = model(root: root, third: ThirdAgent())
    let antigravity = AgentIntegrationFactory.antigravityProfile.connection
    model.draftEffort = "xhigh"
    // No session listed the model yet: the agent's own default, never an ID it might refuse.
    model.agentStates[antigravity]?.models = []
    #expect(model.defaultModelSetting(antigravity) == "" && model.resolvedDefaultModel(antigravity) == "")
    let levels = ["low", "medium", "high", "xhigh"]
    model.agentStates[antigravity]?.models = ["gemini-4-carbon", "gemini-4-neon"].map {
        AgentModelInfo(id: $0, displayName: $0, isDefault: false, defaultEffort: "high", efforts: levels)
    }
    #expect(model.resolvedDefaultModel(antigravity) == "gemini-4-neon" && model.resolvedDefaultEffort(antigravity) == "medium")
    #expect(model.sessionEffort(model.resolvedDefaultEffort(antigravity), model: "gemini-4-neon", agent: antigravity) == "medium")
    // The user's saved default wins over the built-in one.
    model.setDefaultModelSetting("gemini-4-carbon", agent: antigravity)
    #expect(model.resolvedDefaultModel(antigravity) == "gemini-4-carbon")
    model.setDefaultModelSetting("", agent: antigravity)
    // An agent without a built-in default keeps the composer's level.
    #expect(model.defaultEffortSetting(thirdConnection) == "xhigh")
    await model.shutdown()
}

@Test @MainActor func antigravityInstallsOnlyItsPinnedVerifiedBuild() throws {
    let profile = AgentIntegrationFactory.antigravityProfile
    let installation = try #require(profile.installation)
    #expect(profile.scheduledJobs && profile.remoteAgent == RemoteModelOption.antigravityAgent
            && profile.subagentsByDefault != nil && AgentIntegrationFactory.scheduled[profile.engine] != nil)
    #expect(installation.missing() == L10n.text("Antigravity не установлен", "Antigravity not installed"))
    #if arch(arm64)
    let link = try #require(installation.catalog)
    // Pinned official release archive only; no remote registry lookup.
    #expect(link.id == "antigravity-cli" && link.version == "1.6.2")
    #expect(link.binary.sha256 != nil && link.binary.archive.host == "storage.googleapis.com")
    #endif
}

@Test @MainActor func antigravityHidesSecondaryModelsFromPickersWhileKeepingRawModelsForInternalUse() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("antigravity-hidden-models-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let model = model(root: root, third: ThirdAgent())
    let antigravity = AgentIntegrationFactory.antigravityProfile.connection
    model.agentStates[antigravity]?.models = [
        AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini Neon", isDefault: true, defaultEffort: "high", efforts: ["low", "medium", "high", "xhigh"]),
        AgentModelInfo(id: "gemini-4-carbon", displayName: "Gemini Carbon", isDefault: false, defaultEffort: "high", efforts: ["low", "medium", "high"]),
        AgentModelInfo(id: "gemini-helium", displayName: "Gemini Helium", isDefault: false, defaultEffort: "high", efforts: ["low", "medium", "high", "xhigh"]),
        AgentModelInfo(id: "gemini-4-hydrogen", displayName: "Gemini Hydrogen", isDefault: false, defaultEffort: "high", efforts: ["low", "medium", "high", "xhigh"]),
        AgentModelInfo(id: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)", isDefault: false, defaultEffort: "high", efforts: ["high"]),
        AgentModelInfo(id: "gemini-pro-orchestrator", displayName: "Orchestrator (Carbon)", isDefault: false, defaultEffort: "high", efforts: ["high"]),
        AgentModelInfo(id: "claude-opus-5-5", displayName: "Claude Opus 5.5", isDefault: false, defaultEffort: "high", efforts: ["low", "medium", "high"]),
        AgentModelInfo(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5", isDefault: false, defaultEffort: "high", efforts: ["low", "medium", "high"]),
    ]
    #expect(model.selectableModels(for: antigravity).map(\.id) == ["gemini-4-neon", "claude-opus-5-5", "claude-sonnet-5-5"])
    #expect(model.remoteNewChatModels(antigravity).map(\.id) == ["gemini-4-neon", "claude-opus-5-5", "claude-sonnet-5-5"])
    #expect(model.handoffModelOptions(for: antigravity).map(\.id) == ["gemini-4-neon", "claude-opus-5-5", "claude-sonnet-5-5"])
    // Raw discovered models stay intact for internal features such as TurnProgressMonitor.
    #expect(model.agentState(antigravity).models.contains { $0.id == "gemini-helium" })
    await model.shutdown()
}

@Test @MainActor func permissionPresentationIsProviderNeutralAndDeduplicated() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("permission-presentation-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let third = ThirdAgent()
    let model = model(root: root, third: third)
    await model.connect(thirdConnection)
    let project = Project(path: root.path)
    let session = AgentSessionReference(connection: thirdConnection, nativeID: "permission-session")
    let chat = Chat(session: session, projectID: project.id, title: "Permissions", model: "")
    model.state.projects = [project]; model.state.chats = [chat]
    let interaction = AgentInteraction(id: UUID(), session: session, turn: "t1",
        kind: .form(message: "Private MCP prompt", fields: []), reason: nil, details: "Private diagnostic payload",
        auditSource: "mcpServer/elicitation/request", origin: .tool)
    let event = AgentEvent(session: session, payload: .interaction(interaction))
    await model.receive(event, from: thirdConnection)
    await model.receive(event, from: thirdConnection)
    #expect(model.pending.count == 1)
    #expect(model.permissionExplanation(for: try #require(model.pending.first)) != nil)
    var rows: [CapabilityDecision] = []
    for _ in 0..<100 {
        rows = try await model.capabilityLedger.recent(days: 1)
        if !rows.isEmpty { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(rows.count == 1)
    let row = try #require(rows.first)
    #expect(row.stage == .presented && row.requestID == interaction.id.uuidString)
    #expect(row.source == "mcpServer/elicitation/request" && row.target == nil)
    #expect(try await model.capabilityLedger.interruptions(days: 1) == 1)
    #expect(model.pending.count == 1) // Observation never accepts a request.
    model.state.projects[0].sandboxCommands = ["zsh scripts/test.sh"]
    model.state.chats[0].roleID = AgentRoleID.developer
    func commandAction(cwd: String, command: String = "zsh scripts/test.sh") -> PendingAction {
        PendingAction(interaction: AgentInteraction(id: UUID(), session: session, turn: "t1",
            kind: .approval(canAllow: true), reason: nil, details: "display-only",
            command: command, workingDirectory: cwd), threadID: chat.id)
    }
    let matching = commandAction(cwd: root.path)
    #expect(model.commandAssessment(for: matching)?.decision == .unsupportedGrant)
    #expect(model.permissionExplanation(for: matching) != nil)
    #expect(model.commandAssessment(for: commandAction(cwd: root.path, command: "/bin/zsh -lc 'zsh scripts/test.sh'"))?.decision == .unsupportedGrant)
    #expect(model.commandAssessment(for: commandAction(cwd: "/another-project")) == nil)
    let chainedReset = commandAction(cwd: root.path, command: "zsh scripts/test.sh && git fetch origin && git reset --hard origin/main")
    let ruAsk = try #require(model.permissionExplanation(for: chainedReset, language: .russian))
    let enAsk = try #require(model.permissionExplanation(for: chainedReset, language: .english))
    #expect(ruAsk.contains("git reset --hard") && ruAsk.contains("Разработчик"))
    #expect(enAsk.contains("git reset --hard") && enAsk.contains("Developer"))
    #expect(model.pending.count == 1)
    await model.shutdown()
}
