import Foundation
@_exported import AgentContract

public struct AgentOperationFailure: LocalizedError, Sendable {
    public let rejection: AgentRejection?
    public let failure: AgentFailure?
    public var uncertain: Bool { failure?.delivery == .uncertain }
    public var isQuotaExhausted: Bool { failure?.isQuotaExhausted == true }
    /// Whether a call without tools may go to the next provider: nothing was sent, or the account's limit refused it.
    public var allowsNextProvider: Bool {
        switch failure?.delivery {
        case nil, .notSent: true
        case .confirmed: isQuotaExhausted
        case .uncertain: false
        }
    }
    public var errorDescription: String? {
        if let diagnostic = failure?.diagnostic { return diagnostic }
        switch rejection {
        case .unverifiedEngineVersion(let version): return Self.versionMessage(version)
        case .incompatibleContract: return L10n.text("Версия движка не поддерживается этим адаптером. Подключение остановлено.", "This adapter does not support the engine version. Connection stopped.")
        case .staleContext: return L10n.text("Аккаунт или подключение изменились. Действие не повторено.", "The account or connection changed. The action was not retried.")
        case .routeUnavailable: return L10n.text("Выбранный маршрут недоступен", "The selected route is unavailable")
        case .unsupportedPermissions: return L10n.text("Агент не работает с ролью этого чата. Выбери другую роль; запрос не отправлен.", "This agent does not run with this chat's role. Choose another role; nothing was sent.")
        case .unsupported: return L10n.text("Движок не поддерживает это действие", "The engine does not support this operation")
        case .wrongConnection: return L10n.text("Этот разговор принадлежит другому подключению", "This conversation belongs to a different connection")
        case .unknownRequest, .invalidResponse, .invalidInput: return L10n.text("Запрос устарел или недопустим. Действие не повторено.", "The request is stale or invalid. The action was not retried.")
        case nil: return L10n.text("Движок недоступен. Подключись заново.", "The engine is unavailable. Reconnect.")
        }
    }
    public static func versionMessage(_ version: String?, language: AppLanguage = L10n.language) -> String {
        let suffix = version.map { " " + $0 } ?? ""
        return L10n.text("Версия агента\(suffix) не проверена. Подключение остановлено до проверки аккаунта. Повторный вход не поможет. Используй проверенную версию и нажми «Переподключить».",
                         "Agent version\(suffix) is unverified. Connection stopped before checking your account. Signing in again will not help. Use a verified version, then reconnect.", language: language)
    }
    public func result<T: Sendable>() -> AgentResult<T> {
        if let rejection { return .rejected(rejection) }
        if let failure { return .failed(failure) }
        return .unavailable
    }
}
extension AgentResult {
    public func value() throws -> Value {
        switch self {
        case .success(let value): return value
        case .rejected(let reason): throw AgentOperationFailure(rejection: reason, failure: nil)
        case .failed(let failure): throw AgentOperationFailure(rejection: nil, failure: failure)
        case .unavailable: throw AgentOperationFailure(rejection: nil, failure: nil)
        }
    }
}

/// Application-facing conveniences use only the common integration contract.
public actor AgentClient {
    public nonisolated let integration: any AgentIntegration
    public nonisolated var events: AsyncStream<AgentEvent> { integration.events }
    private var sessionContexts: [AgentSessionReference: AgentContext] = [:]
    private var sessionRoutes: [AgentSessionReference: RequestRoute] = [:]
    public init(integration: any AgentIntegration) { self.integration = integration }
    public func observeEvents(sessions: [AgentSessionReference] = []) async { await integration.observe(sessions: sessions) }
    public func start(_ configuration: AgentConnectionConfiguration) async throws -> AgentDescriptor {
        try await integration.connect(configuration).value()
    }
    public func descriptor() async throws -> AgentDescriptor { try await integration.descriptor().value() }
    public func stop() async { sessionContexts.removeAll(); sessionRoutes.removeAll(); await integration.disconnect() }
    public func account() async throws -> AgentAccountInfo { try await integration.account().value() }
    public func signInURL() async throws -> URL {
        guard case .openURL(let url) = try await integration.authenticate(.beginSignIn).value() else {
            throw AgentOperationFailure(rejection: .unsupported(.authenticationManagement), failure: nil)
        }
        return url
    }
    public func signOut() async throws { _ = try await integration.authenticate(.signOut).value() }
    public func models() async throws -> [AgentModelInfo] { try await integration.models().value() }
    public func limits() async throws -> AccountLimits { try await integration.limits().value() }
    public func registerWorkflows(at directory: URL) async throws {
        let context = try await descriptor().context
        try await integration.configure(.init(servers: [], workflowDirectories: [directory]), context: context).value()
    }
    private func request(prompt: String, session: AgentSessionReference?, projectPath: String, permissions profile: AgentPermissionProfile,
                         model: String, effort: String = "", advisor: String? = nil, route: RequestRoute, kind: AgentExecutionRequest.Kind = .interactive,
                         conversation: ConversationID = ConversationID(), context suppliedContext: AgentContext? = nil,
                         browserProfile: AgentBrowserProfile? = nil, chatDirectory: [String]? = nil,
                         userChromeGrant: AgentUserChromeGrant? = nil, mailGrant: AgentMailGrant? = nil,
                         memoryGrant: AgentMemoryGrant? = nil, useSubagents: Bool? = nil,
                         skipVerifyBuild: Bool? = nil, codingWorkerTarget: String? = nil,
                         visualRoutingGuidance: String? = nil) async throws -> AgentExecutionRequest {
        let context: AgentContext
        if let suppliedContext { context = suppliedContext } else { context = try await descriptor().context }
        return AgentExecutionRequest(conversation: conversation, session: session, kind: kind, prompt: prompt, projectPath: projectPath,
            permissions: .profile(profile, root: projectPath),
            model: .init(context: context, model: model, effort: effort, advisor: advisor), route: route.agentRoute, browserProfile: browserProfile,
            chatDirectory: chatDirectory, userChromeGrant: userChromeGrant, mailGrant: mailGrant, memoryGrant: memoryGrant, useSubagents: useSubagents,
            skipVerifyBuild: skipVerifyBuild, codingWorkerTarget: codingWorkerTarget, visualRoutingGuidance: visualRoutingGuidance)
    }
    public func createSession(projectPath: String, permissions: AgentPermissionProfile, model: String, route: RequestRoute,
                              context: AgentContext? = nil, browserProfile: AgentBrowserProfile? = nil,
                              kind: AgentExecutionRequest.Kind = .interactive, userChromeGrant: AgentUserChromeGrant? = nil,
                              mailGrant: AgentMailGrant? = nil, memoryGrant: AgentMemoryGrant? = nil,
                              chatDirectory: [String]? = nil) async throws -> AgentSessionReference {
        let request = try await request(prompt: "", session: nil, projectPath: projectPath, permissions: permissions, model: model, route: route, kind: kind, context: context, browserProfile: browserProfile, chatDirectory: chatDirectory, userChromeGrant: userChromeGrant, mailGrant: mailGrant, memoryGrant: memoryGrant)
        let session = try await integration.prepare(request).value(); sessionRoutes[session] = route; sessionContexts[session] = request.model.context; return session
    }
    public func resume(_ session: AgentSessionReference, projectPath: String, permissions: AgentPermissionProfile, route: RequestRoute,
                       kind: AgentExecutionRequest.Kind = .interactive, userChromeGrant: AgentUserChromeGrant? = nil,
                       mailGrant: AgentMailGrant? = nil, memoryGrant: AgentMemoryGrant? = nil, chatDirectory: [String]? = nil) async throws {
        let request = try await request(prompt: "", session: session, projectPath: projectPath, permissions: permissions, model: "", route: route, kind: kind, chatDirectory: chatDirectory, userChromeGrant: userChromeGrant, mailGrant: mailGrant, memoryGrant: memoryGrant)
        _ = try await integration.prepare(request).value(); sessionRoutes[session] = route; sessionContexts[session] = request.model.context
    }
    public func send(_ text: String, to session: AgentSessionReference, projectPath: String, permissions: AgentPermissionProfile,
                     model: String, effort: String, advisor: String? = nil, kind: AgentExecutionRequest.Kind = .interactive,
                     conversation: ConversationID = ConversationID(), chatDirectory: [String]? = nil,
                     userChromeGrant: AgentUserChromeGrant? = nil, mailGrant: AgentMailGrant? = nil,
                     memoryGrant: AgentMemoryGrant? = nil, useSubagents: Bool? = nil,
                     skipVerifyBuild: Bool? = nil, codingWorkerTarget: String? = nil,
                     visualRoutingGuidance: String? = nil) async throws -> String? {
        guard let route = sessionRoutes[session], let context = sessionContexts[session] else {
            throw AgentOperationFailure(rejection: .staleContext, failure: nil)
        }
        let request = try await request(prompt: text, session: session, projectPath: projectPath, permissions: permissions, model: model,
            effort: effort, advisor: advisor, route: route, kind: kind, conversation: conversation, context: context, chatDirectory: chatDirectory,
            userChromeGrant: userChromeGrant, mailGrant: mailGrant, memoryGrant: memoryGrant, useSubagents: useSubagents, skipVerifyBuild: skipVerifyBuild,
            codingWorkerTarget: codingWorkerTarget, visualRoutingGuidance: visualRoutingGuidance)
        return try await integration.submit(request).value().turnID
    }
    public func interrupt(_ session: AgentSessionReference, turn: String) async throws {
        let context = try await descriptor().context
        _ = try await integration.cancel(.init(context: context, requestID: UUID(), session: session, turnID: turn)).value()
    }
    /// Stops one background task or sub-agent of the session, or all of them when `task` is nil.
    public func stopTasks(_ task: String?, session: AgentSessionReference) async throws {
        try await integration.stopTasks(task, session: session, context: descriptor().context).value()
    }
    /// The end of a background task's output.
    public func taskOutput(_ task: String, session: AgentSessionReference) async throws -> AgentTaskOutput {
        try await integration.taskOutput(task, session: session, context: descriptor().context).value()
    }
    public func answer(_ id: UUID, session: AgentSessionReference, response: AgentInteractionResponse) async throws {
        try await integration.answer(id, session: session, context: descriptor().context, response: response).value()
    }
    public func rejectInteraction(_ id: UUID) async { await integration.rejectInteraction(id) }
    public func history(_ session: AgentSessionReference, context: AgentContext? = nil) async throws -> [AgentHistoryTurn] {
        let boundContext: AgentContext
        if let context { boundContext = context } else { boundContext = try await descriptor().context }
        return try await integration.history(session, context: boundContext).value()
    }
    public func probeRunningTurn(_ turnID: String, session: AgentSessionReference) async throws -> AgentTurnWatchdogProbe {
        try await integration.probeRunningTurn(turnID, session: session, context: descriptor().context).value()
    }
    public func summarySource(_ session: AgentSessionReference) async throws -> SummarySource {
        let source = try await integration.summarySource(session, context: descriptor().context).value()
        return try SummarySource(digest: source.digest, fragments: source.fragments.map { .init(reference: $0.reference, kind: $0.kind, text: $0.text) }, turnDates: source.turnDates, omittedDetails: source.omittedDetails)
    }
    /// Sizes before and after the adapter reduced its stored history; nil when it was already reduced.
    public func reduceHistory(_ session: AgentSessionReference) async throws -> AgentHistoryReduction? {
        try await integration.reduceHistory(session, context: descriptor().context).value()
    }
    /// Nil when the agent does not support offloading.
    public func sessionOffloadPlan(_ session: AgentSessionReference) async throws -> AgentSessionOffloadPlan? {
        try await integration.sessionOffloadPlan(session, context: descriptor().context).value()
    }
    public func restoreOffloadedSession(_ session: AgentSessionReference, from directory: URL) async throws {
        try await integration.restoreOffloadedSession(session, from: directory, context: descriptor().context).value()
    }
    public func removeOffloadedSessionFiles(_ session: AgentSessionReference, paths: [AgentSessionOffloadPlan.File]) async throws {
        try await integration.removeOffloadedSessionFiles(session, paths: paths, context: descriptor().context).value()
    }
    public func compact(_ session: AgentSessionReference) async throws {
        try await integration.compact(session, context: descriptor().context).value()
    }
    public func rename(_ session: AgentSessionReference, title: String) async throws { try await integration.rename(session, title: title, context: descriptor().context).value() }
    public func setArchived(_ archived: Bool, session: AgentSessionReference) async throws { try await integration.setArchived(archived, session: session, context: descriptor().context).value() }
    public func delete(_ session: AgentSessionReference) async throws { try await integration.delete(session, context: descriptor().context).value() }
    public func relocate(_ session: AgentSessionReference, to directory: String) async throws {
        try await integration.relocate(session, to: directory, context: descriptor().context).value()
    }
    public func releaseIdleWorkers() async { await integration.releaseIdleWorkers() }
}
extension RequestRoute {
    public var agentRoute: AgentRoute { .direct }
}

/// Separate cancellable generation handles preserve parallel title/summary lifetimes.
public actor AgentGenerationRunner {
    private let integration: any AgentIntegration
    private var active: UUID?
    public init(integration: any AgentIntegration) { self.integration = integration }
    public func stop() async { if let active { await integration.cancelGeneration(active) } }
    public func title(source: AgentSessionReference, firstMessage: String, model: String, route: RequestRoute,
                      environment: AgentGenerationEnvironment) async throws -> String {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: source, recipe: .chatTitleV1, historicalInput: firstMessage,
            model: .init(context: context, model: model), route: route.agentRoute, language: L10n.language.rawValue)
        active = request.id; defer { active = nil }
        guard case .title(let title) = try await integration.generate(request, environment: environment, willStart: {}).value() else {
            throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
        }
        return title
    }
    public func summarize(source: AgentSessionReference?, chunk: SummarySource.Chunk, model: String, route: RequestRoute,
                          environment: AgentGenerationEnvironment, language: AppLanguage,
                          willStart: @escaping @Sendable () async throws -> Void) async throws -> SummaryPart {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: source, recipe: .archiveSummaryV1, historicalInput: chunk.json,
            model: .init(context: context, model: model), route: route.agentRoute, language: language.rawValue)
        active = request.id; defer { active = nil }
        guard case .summary(let summary, let usage, let seconds) = try await integration.generate(request, environment: environment, willStart: willStart).value() else {
            throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
        }
        let content = try JSONDecoder().decode(SummaryContent.self, from: JSONEncoder().encode(summary))
        let tokens = usage.flatMap { usage -> TokenCounters? in
            guard let input = usage.input, let cached = usage.cachedInput, let output = usage.output else { return nil }
            return TokenCounters(input: input, cached: cached, output: output)
        }
        return SummaryPart(sourceDigest: chunk.digest, content: content, tokens: tokens, seconds: seconds)
    }
    /// One live progress digest for an active turn (isolated, no tools, bounded input).
    public func turnProgress(source: AgentSessionReference, input: String, model: String, effort: String? = "low",
                             route: RequestRoute = .direct, environment: AgentGenerationEnvironment,
                             language: AppLanguage, context: AgentContext, scopeKey: String? = nil) async throws -> TurnProgress.ParsedDigest {
        let request = AgentGenerationRequest(source: source, recipe: .turnProgressV1, historicalInput: input,
            model: .init(context: context, model: model, effort: effort), route: route.agentRoute,
            language: language.rawValue, scopeKey: scopeKey)
        try Task.checkCancellation()
        active = request.id; defer { active = nil }
        return try await withTaskCancellationHandler {
            let result = await integration.generate(request, environment: environment, willStart: { try Task.checkCancellation() })
            try Task.checkCancellation()
            guard case .turnProgress(let output) = try result.value() else {
                throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
            }
            return try TurnProgress.validate(output)
        } onCancel: { [integration] in
            Task { await integration.cancelGeneration(request.id) }
        }
    }
    /// One isolated check of a finished turn; cancelling the calling task stops it.
    public func triageTurn(source: AgentSessionReference?, input: String, model: String, route: RequestRoute,
                                  environment: AgentGenerationEnvironment,
                                  language: AppLanguage = L10n.language) async throws -> (outcome: TurnTriage.Outcome, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: source, recipe: .turnTriageV1, historicalInput: input,
            model: .init(context: context, model: model), route: route.agentRoute, language: language.rawValue)
        active = request.id; defer { active = nil }
        guard case .turnTriage(let waits, let summary, let question, let usage) = try await integration.generate(request, environment: environment, willStart: {}).value() else {
            throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
        }
        return (.init(decision: waits ? .waiting : .done, summary: summary, question: question), usage)
    }
    /// One isolated digest of a finished chat group; `input` comes from `CoordinatorDigest.encode`.
    public func coordinatorDigest(input: String, model: String, route: RequestRoute, environment: AgentGenerationEnvironment,
                                  language: AppLanguage = L10n.language) async throws -> (text: String, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: nil, recipe: .coordinatorDigestV1, historicalInput: input,
            model: .init(context: context, model: model), route: route.agentRoute, language: language.rawValue)
        active = request.id; defer { active = nil }
        guard case .coordinatorDigest(let text, let usage) = try await integration.generate(request, environment: environment, willStart: {}).value() else {
            throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
        }
        return (text, usage)
    }
    /// One isolated look at an approval request; `input` comes from `CoordinatorAccessTriage.encode`. Cancelling the calling task stops it.
    public func coordinatorAccessTriage(input: String, model: String, route: RequestRoute, environment: AgentGenerationEnvironment,
                                        language: AppLanguage = L10n.language) async throws -> (outcome: CoordinatorAccessTriage.Outcome, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: nil, recipe: .coordinatorAccessTriageV1, historicalInput: input,
            model: .init(context: context, model: model), route: route.agentRoute, language: language.rawValue)
        try Task.checkCancellation()
        active = request.id; defer { active = nil }
        return try await withTaskCancellationHandler {
            let result = await integration.generate(request, environment: environment, willStart: { try Task.checkCancellation() })
            try Task.checkCancellation()
            guard case .coordinatorAccessTriage(let decision, let suggestDeny, let reason, let usage) = try result.value() else {
                throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
            }
            return (.init(decision: decision, suggestDeny: suggestDeny, reason: reason), usage)
        } onCancel: { [integration] in
            Task { await integration.cancelGeneration(request.id) }
        }
    }
    /// One isolated diagnosis of an incident; `input` comes from `AutonomyIncidentTriage.encode`. Cancelling the calling task stops it.
    public func autonomyIncidentTriage(input: String, model: String, route: RequestRoute, environment: AgentGenerationEnvironment,
                                       language: AppLanguage = L10n.language) async throws -> (outcome: AutonomyIncidentTriage.Outcome, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: nil, recipe: .autonomyIncidentTriageV1, historicalInput: input,
            model: .init(context: context, model: model), route: route.agentRoute, language: language.rawValue)
        try Task.checkCancellation()
        active = request.id; defer { active = nil }
        return try await withTaskCancellationHandler {
            let result = await integration.generate(request, environment: environment, willStart: { try Task.checkCancellation() })
            try Task.checkCancellation()
            guard case .autonomyIncidentTriage(let outcome, let usage) = try result.value() else {
                throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
            }
            return (outcome, usage)
        } onCancel: { [integration] in
            Task { await integration.cancelGeneration(request.id) }
        }
    }
    /// One isolated opinion about a candidate fix; `input` comes from `AutonomyFixEvaluator.encode`. Cancelling the calling task stops it.
    public func autonomyFixEvaluate(input: String, model: String, route: RequestRoute, environment: AgentGenerationEnvironment,
                                    language: AppLanguage = L10n.language) async throws -> (outcome: AutonomyFixEvaluator.Outcome, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: nil, recipe: .autonomyFixEvaluateV1, historicalInput: input,
            model: .init(context: context, model: model), route: route.agentRoute, language: language.rawValue)
        try Task.checkCancellation()
        active = request.id; defer { active = nil }
        return try await withTaskCancellationHandler {
            let result = await integration.generate(request, environment: environment, willStart: { try Task.checkCancellation() })
            try Task.checkCancellation()
            guard case .autonomyFixEvaluate(let outcome, let usage) = try result.value() else {
                throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
            }
            return (outcome, usage)
        } onCancel: { [integration] in
            Task { await integration.cancelGeneration(request.id) }
        }
    }
    /// One isolated proposal for a raw backlog item; `input` comes from `AutonomyBacklogGroomer.encode`. Cancelling the calling task stops it.
    public func autonomyBacklogGroom(input: String, model: String, route: RequestRoute, environment: AgentGenerationEnvironment,
                                     language: AppLanguage = AutonomyBacklogGroomer.decisionLanguage) async throws -> (outcome: AutonomyBacklogGroomer.Outcome, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: nil, recipe: .autonomyBacklogGroomV1, historicalInput: input,
            model: .init(context: context, model: model), route: route.agentRoute, language: language.rawValue)
        try Task.checkCancellation()
        active = request.id; defer { active = nil }
        return try await withTaskCancellationHandler {
            let result = await integration.generate(request, environment: environment, willStart: { try Task.checkCancellation() })
            try Task.checkCancellation()
            guard case .autonomyBacklogGroom(let outcome, let usage) = try result.value() else {
                throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
            }
            return (outcome, usage)
        } onCancel: { [integration] in
            Task { await integration.cancelGeneration(request.id) }
        }
    }
    /// One isolated choice about a failed chat, at low effort; `input` comes from `CoordinatorWakeupTriage.encode`. Cancelling the calling task stops it.
    public func coordinatorWakeupTriage(input: String, model: String, route: RequestRoute, environment: AgentGenerationEnvironment,
                                        language: AppLanguage = L10n.language) async throws -> (verdict: CoordinatorWakeupVerdict, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: nil, recipe: .coordinatorWakeupTriageV1, historicalInput: input,
            model: .init(context: context, model: model, effort: "low"), route: route.agentRoute, language: language.rawValue)
        try Task.checkCancellation()
        active = request.id; defer { active = nil }
        return try await withTaskCancellationHandler {
            let result = await integration.generate(request, environment: environment, willStart: { try Task.checkCancellation() })
            try Task.checkCancellation()
            guard case .coordinatorWakeupTriage(let verdict, let usage) = try result.value() else {
                throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
            }
            return (verdict, usage)
        } onCancel: { [integration] in
            Task { await integration.cancelGeneration(request.id) }
        }
    }
    /// One isolated choice about an idle chat waiting on a text question, at low effort; `input` comes from `CoordinatorTakeoverTriage.encode`.
    public func coordinatorTakeoverTriage(input: String, model: String, route: RequestRoute, environment: AgentGenerationEnvironment,
                                          language: AppLanguage = L10n.language) async throws -> (verdict: CoordinatorTakeoverVerdict, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: nil, recipe: .coordinatorTakeoverTriageV1, historicalInput: input,
            model: .init(context: context, model: model, effort: "low"), route: route.agentRoute, language: language.rawValue)
        try Task.checkCancellation()
        active = request.id; defer { active = nil }
        return try await withTaskCancellationHandler {
            let result = await integration.generate(request, environment: environment, willStart: { try Task.checkCancellation() })
            try Task.checkCancellation()
            guard case .coordinatorTakeoverTriage(let verdict, let usage) = try result.value() else {
                throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
            }
            return (verdict, usage)
        } onCancel: { [integration] in
            Task { await integration.cancelGeneration(request.id) }
        }
    }
    /// One isolated read-only investigation of `environment.assistantInvestigation`'s project. Cancelling the calling task stops it.
    public func assistantInvestigate(input: String, model: String, effort: String? = nil, route: RequestRoute = .direct,
                                     environment: AgentGenerationEnvironment,
                                     language: AppLanguage = L10n.language) async throws -> (text: String, usage: AgentUsage?) {
        let context = try await integration.descriptor().value().context
        let request = AgentGenerationRequest(source: nil, recipe: .assistantInvestigatorV1, historicalInput: input,
            model: .init(context: context, model: model, effort: effort), route: route.agentRoute, language: language.rawValue)
        try Task.checkCancellation()
        active = request.id; defer { active = nil }
        return try await withTaskCancellationHandler {
            let result = await integration.generate(request, environment: environment, willStart: { try Task.checkCancellation() })
            try Task.checkCancellation()
            guard case .assistantInvestigator(let text, let usage) = try result.value() else {
                throw AgentOperationFailure(rejection: .invalidResponse, failure: nil)
            }
            return (text, usage)
        } onCancel: { [integration] in
            Task { await integration.cancelGeneration(request.id) }
        }
    }
}

extension AgentAssistantInvestigationAccess {
    /// The answer's schema, or nil when this access must be refused: no server, no budget, or a schema that is not a JSON object.
    public func validatedOutputSchema() -> JSONValue? {
        guard !investigatorServerArguments.isEmpty, maxTurns > 0, timeoutSeconds > 0, maxOutputBytes > 0,
              let schema = try? JSONDecoder().decode(JSONValue.self, from: Data((outputSchemaJSON ?? Self.defaultOutputSchemaJSON).utf8)),
              case .object = schema else { return nil }
        return schema
    }
    /// The JSON object of an answer given as text, without a Markdown fence; nil when there is none or it is over the limit.
    public static func answer(from text: String, maxOutputBytes: Int) -> String? {
        let object = TurnProgress.extractJSONObject(from: text)
        guard object.utf8.count <= maxOutputBytes,
              case .object? = try? JSONDecoder().decode(JSONValue.self, from: Data(object.utf8)) else { return nil }
        return object
    }
    public static func invalidAnswerMessage(language: AppLanguage = L10n.language) -> String {
        L10n.text("Модель не вернула JSON-объект допустимого размера; запрос не повторён.",
                  "The model returned no JSON object within the size limit; the request was not retried.", language: language)
    }
    public static func boundaryRequiredMessage(_ reason: String, language: AppLanguage = L10n.language) -> String {
        L10n.text("Проверка проекта работает только под внешней границей, а она недоступна: \(reason). Ничего не отправлено.",
                  "A project investigation runs only inside the external boundary, which is unavailable: \(reason). Nothing was sent.", language: language)
    }
    public func instructions(language: AppLanguage) -> String {
        (instructions ?? Self.defaultInstructions) + "\nWrite in " + (language == .russian ? "Russian." : "English.")
    }
}
