import Foundation
import AgentContract
import AppCore

struct ACPGenerationFailure: LocalizedError, Sendable {
    let delivery: AgentFailure.Delivery
    let message: String
    var errorDescription: String? { message }
}

struct ACPGenerationRejection: Error, Sendable {
    let reason: AgentRejection
}

/// Dedicated, read-only, tool-free ACP generation worker for Antigravity live progress digests, isolated plan reviews, incident diagnoses, fix evaluations, backlog grooming and wakeup triage.
/// Runs inside a minimal `nono` external boundary when available (empty `0o700` workspace, no project access,
/// no shell, no MCP servers, no Keychain) and fails closed on any tool call or permission prompt. A plan review with
/// `ReadOnlyReview` reads the project and `list_backlog` inside the same boundary; every other call or prompt still stops it.
/// An assistant investigation always has a `ReadOnlyReview`, with its own tool list, and never runs without one.
actor ACPGenerationRunner {
    /// What the worker generates: limits, output contract and user-facing wording.
    enum Purpose: Sendable {
        case turnProgress, planReview, autonomyIncidentTriage, autonomyFixEvaluate, autonomyBacklogGroom, coordinatorWakeupTriage, coordinatorTakeoverTriage, assistantInvestigator

        /// One worker, one session and exactly the requested model for one request.
        var isOneShot: Bool { self != .turnProgress }
        var timeout: Duration {
            switch self {
            case .turnProgress: .seconds(45)
            case .planReview: .seconds(600)
            case .autonomyFixEvaluate: .seconds(180)
            case .assistantInvestigator: .seconds(AgentAssistantInvestigationAccess.defaultTimeoutSeconds)
            case .autonomyIncidentTriage, .autonomyBacklogGroom, .coordinatorWakeupTriage, .coordinatorTakeoverTriage: .seconds(90)
            }
        }
        var maxOutputBytes: Int {
            switch self {
            case .turnProgress: TurnProgress.maxOutputBytes
            case .planReview: PlanReview.maximumFindingsBytes
            case .autonomyIncidentTriage: AutonomyIncidentTriage.maximumOutputBytes
            case .autonomyFixEvaluate: AutonomyFixEvaluator.maximumOutputBytes
            case .autonomyBacklogGroom: AutonomyBacklogGroomer.maximumOutputBytes
            case .coordinatorWakeupTriage: CoordinatorWakeupTriage.maximumOutputBytes
            case .coordinatorTakeoverTriage: CoordinatorTakeoverTriage.maximumOutputBytes
            case .assistantInvestigator: AgentAssistantInvestigationAccess.defaultMaxOutputBytes
            }
        }
        /// The input's heading in the prompt, with and without the instructions in the system prompt.
        var inputHeading: (withSystemPrompt: String, inline: String) {
            switch self {
            case .turnProgress: ("Summarize the following turn observation JSON into the required JSON object:", "Turn observation JSON:")
            case .planReview: ("Review the implementation plan in the following JSON and answer with the findings only:", "Plan review JSON:")
            case .autonomyIncidentTriage: ("Diagnose the incident in the following evidence block and answer with the required JSON object only:", "Incident evidence:")
            case .autonomyFixEvaluate: ("Evaluate the candidate fix in the following evidence blocks and answer with the required JSON object only:", "Candidate fix evidence:")
            case .autonomyBacklogGroom: ("Prepare the backlog item in the following block and answer with the required JSON object only:", "Backlog item block:")
            case .coordinatorWakeupTriage: ("Choose the next step for the failure in the following evidence block and answer with the required JSON object only:", "Failure evidence:")
            case .coordinatorTakeoverTriage: ("Evaluate the open question in the following evidence block and answer with the required JSON object only:", "Question evidence:")
            case .assistantInvestigator: ("Investigate the request in the following block and answer with the required JSON object only:", "Investigation request:")
            }
        }
        var ru: (name: String, genitive: String) {
            switch self {
            case .turnProgress: ("Сводка хода", "сводки хода")
            case .planReview: ("Проверка плана", "проверки плана")
            case .autonomyIncidentTriage: ("Диагностика сбоя", "диагностики сбоя")
            case .autonomyFixEvaluate: ("Проверка исправления", "проверки исправления")
            case .autonomyBacklogGroom: ("Подготовка задачи", "подготовки задачи")
            case .coordinatorWakeupTriage: ("Разбор остановки", "разбора остановки")
            case .coordinatorTakeoverTriage: ("Перехват вопроса", "перехвата вопроса")
            case .assistantInvestigator: ("Проверка проекта", "проверки проекта")
            }
        }
        var en: (name: String, inline: String) {
            switch self {
            case .turnProgress: ("Progress summary", "progress summary")
            case .planReview: ("Plan review", "plan review")
            case .autonomyIncidentTriage: ("Incident diagnosis", "incident diagnosis")
            case .autonomyFixEvaluate: ("Fix evaluation", "fix evaluation")
            case .autonomyBacklogGroom: ("Backlog grooming", "backlog grooming")
            case .coordinatorWakeupTriage: ("Wakeup triage", "wakeup triage")
            case .coordinatorTakeoverTriage: ("Idle takeover triage", "idle takeover triage")
            case .assistantInvestigator: ("Project investigation", "project investigation")
            }
        }
        func validate(_ text: String, maxOutputBytes: Int? = nil) throws {
            switch self {
            case .turnProgress: _ = try TurnProgress.validate(text)
            case .planReview: _ = try PlanReview.validatedFindings(text)
            case .autonomyIncidentTriage: _ = try ACPGenerationRunner.diagnosis(text)
            case .autonomyFixEvaluate: _ = try ACPGenerationRunner.evaluation(text)
            case .autonomyBacklogGroom: _ = try ACPGenerationRunner.grooming(text)
            case .coordinatorWakeupTriage: _ = try ACPGenerationRunner.wakeupVerdict(text)
            case .coordinatorTakeoverTriage: _ = try ACPGenerationRunner.takeoverVerdict(text)
            case .assistantInvestigator: _ = try ACPGenerationRunner.investigation(text, maxOutputBytes: maxOutputBytes ?? self.maxOutputBytes)
            }
        }
    }

    /// The agent has no structured output, so its JSON may come inside a Markdown fence.
    static func diagnosis(_ text: String) throws -> AgentIncidentDiagnosis {
        try AutonomyIncidentTriage.validate(TurnProgress.extractJSONObject(from: text))
    }
    static func evaluation(_ text: String) throws -> AgentFixEvaluation {
        try AutonomyFixEvaluator.validate(TurnProgress.extractJSONObject(from: text))
    }
    static func grooming(_ text: String) throws -> AgentBacklogGroomingOutcome {
        try AutonomyBacklogGroomer.validate(TurnProgress.extractJSONObject(from: text))
    }
    static func wakeupVerdict(_ text: String) throws -> CoordinatorWakeupVerdict {
        try CoordinatorWakeupTriage.validate(TurnProgress.extractJSONObject(from: text))
    }
    static func takeoverVerdict(_ text: String) throws -> CoordinatorTakeoverVerdict {
        try CoordinatorTakeoverTriage.validate(TurnProgress.extractJSONObject(from: text))
    }
    static func investigation(_ text: String, maxOutputBytes: Int) throws -> String {
        guard let answer = AgentAssistantInvestigationAccess.answer(from: text, maxOutputBytes: maxOutputBytes) else {
            throw ACPGenerationFailure(delivery: .confirmed, message: AgentAssistantInvestigationAccess.invalidAnswerMessage())
        }
        return answer
    }

    static let defaultIdleTimeout: Duration = .seconds(180)
    static let defaultSessionIdleTTL: Duration = .seconds(180)
    static let defaultMaxCachedSessions = 4
    /// Validated by 1B.0 caching spike (Antigravity 1.5.26, gemini-helium-low, 60s interval):
    /// 8 ticks in 1 session saved 55.2% weighted token cost (40.7% even at 0.25x cache / 6x output) with 8/8 valid digests.
    static let defaultMaxSessionReuses = 8
    private static let maxReleasedTombstones = 256

    /// A plan review or an assistant investigation inside a planned external boundary, with the project folder read-only and
    /// `switchboard_chats` behind the relay.
    struct ReadOnlyReview: Sendable {
        /// Antigravity has no grep tool in read-only mode and batches 6–8 parallel `read_file` calls per model turn;
        /// ACP reports individual calls rather than turns and cannot soft-refuse `read_file` without aborting the round.
        static let toolCallsPerTurn = 10
        static func toolCallBudget(maxTurns: Int) -> Int { max(1, maxTurns) * toolCallsPerTurn }

        let directory: URL
        let launch: ExternalSandboxLaunch
        let servers: [String: ExternalSandboxServer]
        let maxToolCalls: Int
        var allowedMCPTools: Set<String> = ["list_backlog"]
        /// Nil keeps the purpose's own limits.
        var timeout: Duration?
        var maxOutputBytes: Int?

        static func plan(_ access: AgentReadOnlyProjectAccess, home: URL, executable: URL, resources: URL?,
                         helper: () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>) -> Result<Self, ExternalSandboxPlanner.Ineligible> {
            let input = isolationBoundaryInput(workspace: access.projectDirectory, home: home, executable: executable, resources: resources)
            return ACPIntegration.boundaryDecision(input, helper: helper).map { launch in
                let backlog = SwitchboardMCPServers.chatDirectoryArguments(access.backlogServerArguments)
                return Self(directory: access.projectDirectory, launch: launch,
                            servers: backlog.map { [SwitchboardMCPServers.chats: .init(command: SwitchboardMCPServers.pythonExecutable, arguments: $0)] } ?? [:],
                            maxToolCalls: toolCallBudget(maxTurns: access.maxTurns))
            }
        }

        /// Without the server there is no investigation.
        static func plan(_ access: AgentAssistantInvestigationAccess, home: URL, executable: URL, resources: URL?,
                         helper: () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>) -> Result<Self, ExternalSandboxPlanner.Ineligible> {
            guard let server = SwitchboardMCPServers.chatDirectoryArguments(access.investigatorServerArguments) else { return .failure(.resourcesMissing) }
            let input = investigationBoundaryInput(project: access.projectDirectory, home: home, executable: executable, resources: resources)
            return ACPIntegration.boundaryDecision(input, helper: helper).map { launch in
                Self(directory: access.projectDirectory, launch: launch,
                     servers: [SwitchboardMCPServers.chats: .init(command: SwitchboardMCPServers.pythonExecutable, arguments: server)],
                     maxToolCalls: toolCallBudget(maxTurns: access.maxTurns), allowedMCPTools: Set(AgentAssistantInvestigationAccess.allowedMCPTools),
                     timeout: .seconds(access.timeoutSeconds), maxOutputBytes: access.maxOutputBytes)
            }
        }

        /// File reads, listings and searches, and `allowedMCPTools`. A call without a recognized kind is refused.
        func allows(_ call: ACPTurn.ACPToolState) -> Bool {
            switch call.kind {
            case "read", "search": true
            default: isAllowedMCPCall(call)
            }
        }

        /// The exact structured MCP call, never a shell command. The only call whose permission request is granted.
        func isAllowedMCPCall(_ call: ACPTurn.ACPToolState) -> Bool {
            ACPIntegration.attachedMCPServer(call, attachedServers: Set(servers.keys)) == SwitchboardMCPServers.chats
                && call.rawInput?["ToolName"].string.map(allowedMCPTools.contains) == true
        }
    }

    private struct ActivePrompt {
        let id: UUID
        let sessionID: String
        let scopeKey: String?
        var requestID: JSONValue?
        var text = ""
        var review: ReadOnlyReview?
        var tools: [String: ACPTurn.ACPToolState] = [:]
        var continuation: CheckedContinuation<String, any Error>?
        var settled: Result<String, any Error>?

        /// Merges a call's fields into its known state; each distinct call uses one unit of the tool budget.
        mutating func observe(_ call: ACPToolCall) -> ACPTurn.ACPToolState {
            var state = tools[call.toolCallId] ?? .init(title: call.title ?? call.toolCallId, started: Date())
            if let kind = call.kind { state.kind = kind }
            if let input = call.rawInput { state.rawInput = input }
            tools[call.toolCallId] = state
            return state
        }
    }

    private struct CachedSession {
        let sessionID: String
        let model: String
        let effort: String?
        let instructions: String
        var reuseCount: Int
        var lastUsedAt: ContinuousClock.Instant
        let workerID: ObjectIdentifier
    }

    private let purpose: Purpose
    private let profile: ACPLaunchProfile
    private let clientInfo: ACPImplementation
    private let idleTimeout: Duration
    private let sessionIdleTTL: Duration
    private let maxCachedSessions: Int
    private let maxSessionReuses: Int
    private let reuseDisabled: @Sendable () -> Bool
    private var connection: ACPConnection?
    private var reader: Task<Void, Never>?
    private var capabilities = ACPAgentCapabilities()
    private var active: ActivePrompt?
    private var earlyResponses: [JSONValue: Result<JSONValue, ACPTransportError>] = [:]
    private var busy = false
    private var idleTask: Task<Void, Never>?
    private var sessionSweepTask: Task<Void, Never>?
    private var cancelledIDs = Set<UUID>()
    private var cachedSessions: [String: CachedSession] = [:]
    private var inFlightScopeKeys: Set<String> = []
    private var releasedScopes: [String] = []
    private var releasedScopeSet: Set<String> = []

    init(purpose: Purpose = .turnProgress, profile: ACPLaunchProfile, clientInfo: ACPImplementation,
         idleTimeout: Duration = defaultIdleTimeout,
         sessionIdleTTL: Duration = defaultSessionIdleTTL,
         maxCachedSessions: Int = defaultMaxCachedSessions,
         maxSessionReuses: Int = defaultMaxSessionReuses,
         reuseDisabled: @escaping @Sendable () -> Bool = { TurnProgress.isSessionReuseDisabled }) {
        self.purpose = purpose
        self.profile = profile
        self.clientInfo = clientInfo
        self.idleTimeout = idleTimeout
        self.sessionIdleTTL = sessionIdleTTL
        self.maxCachedSessions = max(1, maxCachedSessions)
        self.maxSessionReuses = max(1, maxSessionReuses)
        self.reuseDisabled = reuseDisabled
    }

    deinit {
        reader?.cancel()
        idleTask?.cancel()
        sessionSweepTask?.cancel()
    }

    var cachedSessionCount: Int { cachedSessions.count }

    static func isolationBoundaryInput(workspace: URL, home: URL, executable: URL, resources: URL?) -> ExternalSandboxPlanner.Input {
        let role = AgentPermissionProfile(
            filesystem: .readOnly, network: true, webSearch: false, shell: .off,
            browser: .off, connectors: .off, approvals: .blocked
        )
        var input = ExternalSandboxPlanner.Input(
            project: workspace.path, profile: role, providerHome: home,
            providerExecutable: executable, resources: resources, workflowDirectories: []
        )
        input.attachmentDirectories = []
        input.includeSharedSkills = false
        input.modelDomains = ["*.googleapis.com"]
        input.denyShellExecution = true
        return input
    }

    /// Like `isolationBoundaryInput` for the project folder, but only the model's own domains are reachable.
    static func investigationBoundaryInput(project: URL, home: URL, executable: URL, resources: URL?) -> ExternalSandboxPlanner.Input {
        var input = isolationBoundaryInput(workspace: project, home: home, executable: executable, resources: resources)
        input.profile = AgentPermissionProfile(filesystem: .readOnly, network: false, webSearch: false, shell: .off,
                                               browser: .off, connectors: .off, approvals: .blocked)
        return input
    }

    /// Selects the requested model if offered, else the first offered Antigravity lightweight fallback.
    static func resolvedModel(_ requested: String, in option: ACPConfigOption,
                              fallbacks: [String] = AntigravityProfile.progressSummaryModels) -> String? {
        let offered = Set(option.options.map(\.value))
        if offered.contains(requested) { return requested }
        for candidate in fallbacks where offered.contains(candidate) { return candidate }
        return nil
    }

    /// Selects the requested effort if offered, else `"low"`, else nil (keeps model default).
    static func resolvedEffort(_ requested: String?, in option: ACPConfigOption) -> String? {
        let offered = Set(option.options.map(\.value))
        if let requested, !requested.isEmpty, offered.contains(requested) { return requested }
        if offered.contains("low") { return "low" }
        return nil
    }

    func generate(
        id: UUID, input: String, instructions: String, model: String, effort: String?,
        home: URL, executable: URL, workspace: URL, resources: URL?,
        boundaryHelper: (@Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>)?,
        scopeKey: String? = nil, review: ReadOnlyReview? = nil,
        willStart: @Sendable () async throws -> Void
    ) async throws -> String {
        guard !cancelledIDs.contains(id) else { throw CancellationError() }
        guard purpose != .assistantInvestigator || review != nil else {
            throw ACPGenerationFailure(delivery: .notSent,
                                       message: AgentAssistantInvestigationAccess.boundaryRequiredMessage(L10n.text("доступ не подготовлен", "the access was not prepared")))
        }
        guard !busy else {
            throw ACPGenerationFailure(delivery: .notSent,
                                       message: L10n.text("\(purpose.ru.name) уже выполняется.", "\(purpose.en.name) is already running."))
        }
        busy = true
        idleTask?.cancel(); idleTask = nil
        let effectiveScopeKey: String? = if let scopeKey, !scopeKey.isEmpty, !reuseDisabled(), !releasedScopeSet.contains(scopeKey) {
            scopeKey
        } else {
            nil
        }
        if let key = effectiveScopeKey {
            inFlightScopeKeys.insert(key)
        }
        defer {
            if let key = effectiveScopeKey {
                inFlightScopeKeys.remove(key)
            }
            busy = false
            scheduleIdleStop()
        }

        if review == nil {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        let directory = review?.directory ?? workspace
        let worker = try await ensureWorker(home: home, executable: executable, workspace: directory,
                                            resources: resources, boundaryHelper: boundaryHelper, review: review)
        try Task.checkCancellation()
        guard !cancelledIDs.contains(id) else { throw CancellationError() }

        let workerID = ObjectIdentifier(worker)
        let meta = capabilities.supportsAntigravitySystemPromptAppend
            ? ACPSessionRequest.antigravitySystemPromptMeta(instructions) : nil

        var reusedSession: CachedSession?
        if let key = effectiveScopeKey, let cached = cachedSessions.removeValue(forKey: key) {
            let now = ContinuousClock.now
            let fresh = now - cached.lastUsedAt < sessionIdleTTL
            let matches = cached.workerID == workerID && cached.model == model && cached.effort == effort
                && cached.instructions == instructions && cached.reuseCount < maxSessionReuses && fresh
            if matches {
                reusedSession = cached
            } else if connection === worker, cached.workerID == workerID {
                await cleanupSession(cached.sessionID, on: worker)
            }
        }

        let sessionID: String
        if let reused = reusedSession {
            sessionID = reused.sessionID
        } else {
            let servers = try review.map { try ACPIntegration.mcpServers(servers: $0.servers, plan: $0.launch.plan) } ?? []
            let sessionRaw = try await worker.request("session/new",
                params: ACPCodec.encode(ACPSessionRequest(cwd: directory.path, mcpServers: servers, meta: meta)),
                timeout: profile.sessionTimeout, closeOnTimeout: true)
            guard let openedID = sessionRaw["sessionId"].string, !openedID.isEmpty else {
                throw ACPGenerationFailure(delivery: .notSent,
                                           message: L10n.text("Агент не открыл сессию для \(purpose.ru.genitive).", "The agent did not open a \(purpose.en.inline) session."))
            }
            sessionID = openedID
            if purpose.isOneShot {
                try await configureExactly(sessionID: sessionID, options: ACPConfigOption.session(sessionRaw) ?? [],
                                           model: model, effort: effort, on: worker)
            } else if let options = ACPConfigOption.session(sessionRaw) {
                try await configure(sessionID: sessionID, options: options, model: model, effort: effort, on: worker)
            }
        }

        var sessionSettled = false
        defer {
            if !sessionSettled, connection === worker {
                Task { [weak self] in await self?.cleanupSession(sessionID, on: worker) }
            }
        }

        try Task.checkCancellation()
        guard !cancelledIDs.contains(id) else { throw CancellationError() }
        try await willStart()
        try Task.checkCancellation()
        guard !cancelledIDs.contains(id) else { throw CancellationError() }

        let promptText = meta != nil
            ? purpose.inputHeading.withSystemPrompt + "\n" + input
            : instructions + "\n\n" + purpose.inputHeading.inline + "\n" + input
        let params = try ACPCodec.encode(ACPPromptRequest(sessionId: sessionID, prompt: [.text(promptText)]))

        active = ActivePrompt(id: id, sessionID: sessionID, scopeKey: effectiveScopeKey, review: review)
        earlyResponses.removeAll()
        var dispatched = false
        let timeout = review?.timeout ?? purpose.timeout
        let deadlineTask = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            await self?.timeoutActive(id: id)
        }
        defer { deadlineTask.cancel() }

        do {
            let requestID = try await worker.dispatch("session/prompt", params: params, timeout: nil, ordered: true)
            dispatched = true
            if active?.id == id {
                active?.requestID = requestID
                if let early = earlyResponses.removeValue(forKey: requestID) {
                    applyPromptResponse(early)
                }
            }
            let rawText = try await withTaskCancellationHandler {
                try await waitForActive(id: id)
            } onCancel: {
                Task { await self.cancel(id: id) }
            }
            // Validate strictly at the adapter boundary before returning or caching the session.
            try purpose.validate(rawText, maxOutputBytes: review?.maxOutputBytes)
            if purpose.isOneShot {
                // The caller stops this one-shot worker next; delete the session with the submitted text before that.
                sessionSettled = true
                await cleanupSession(sessionID, on: worker)
                return rawText
            }

            let nextReuseCount = (reusedSession?.reuseCount ?? 0) + 1
            // Check tombstone (`releasedScopeSet`) AFTER every await before caching back.
            if let key = effectiveScopeKey,
               !reuseDisabled(),
               !releasedScopeSet.contains(key),
               connection === worker,
               nextReuseCount < maxSessionReuses {
                evictLRUIfNeeded(excluding: key, on: worker)
                cachedSessions[key] = CachedSession(
                    sessionID: sessionID, model: model, effort: effort, instructions: instructions,
                    reuseCount: nextReuseCount, lastUsedAt: ContinuousClock.now, workerID: workerID
                )
                sessionSettled = true
                scheduleSessionSweep()
            }
            return rawText
        } catch is CancellationError {
            if let key = effectiveScopeKey, releasedScopeSet.contains(key) {
                throw CancellationError()
            }
            await abortWorker(sessionID: dispatched ? sessionID : nil)
            throw CancellationError()
        } catch let failure as ACPGenerationFailure {
            if failure.delivery == .uncertain || active != nil {
                await abortWorker(sessionID: dispatched ? sessionID : nil)
            }
            throw failure
        } catch {
            await abortWorker(sessionID: dispatched ? sessionID : nil)
            throw ACPGenerationFailure(delivery: dispatched ? .uncertain : .notSent, message: error.localizedDescription)
        }
    }

    func releaseScope(_ scopeKey: String) async {
        guard !scopeKey.isEmpty else { return }
        recordReleased(scopeKey)
        if let cached = cachedSessions.removeValue(forKey: scopeKey),
           let worker = connection, ObjectIdentifier(worker) == cached.workerID {
            await cleanupSession(cached.sessionID, on: worker)
        }
        if let current = active, current.scopeKey == scopeKey {
            let sessionID = current.sessionID
            settleActive(.failure(CancellationError()))
            if let worker = connection {
                try? await worker.notify("session/cancel", params: .object(["sessionId": .string(sessionID)]))
                await cleanupSession(sessionID, on: worker)
            }
        }
        scheduleSessionSweep()
    }

    func cancel(id: UUID) async {
        cancelledIDs.insert(id)
        guard active?.id == id else { return }
        let sessionID = active?.sessionID
        settleActive(.failure(CancellationError()))
        await abortWorker(sessionID: sessionID)
    }

    func stop() async {
        idleTask?.cancel(); idleTask = nil
        sessionSweepTask?.cancel(); sessionSweepTask = nil
        if active != nil {
            settleActive(.failure(CancellationError()))
        }
        reader?.cancel(); reader = nil
        earlyResponses.removeAll()
        cachedSessions.removeAll()
        inFlightScopeKeys.removeAll()
        releasedScopes.removeAll()
        releasedScopeSet.removeAll()
        if let worker = connection {
            connection = nil
            await worker.stop()
        }
        capabilities = ACPAgentCapabilities()
    }

    private func recordReleased(_ scopeKey: String) {
        if releasedScopeSet.insert(scopeKey).inserted {
            releasedScopes.append(scopeKey)
            if releasedScopes.count > Self.maxReleasedTombstones {
                let oldest = releasedScopes.removeFirst()
                releasedScopeSet.remove(oldest)
            }
        }
    }

    private func evictLRUIfNeeded(excluding protectedKey: String?, on worker: ACPConnection) {
        let workerID = ObjectIdentifier(worker)
        while cachedSessions.count >= maxCachedSessions {
            guard let victim = cachedSessions
                .filter({ $0.key != protectedKey && !inFlightScopeKeys.contains($0.key) })
                .min(by: { $0.value.lastUsedAt < $1.value.lastUsedAt }) else {
                break
            }
            cachedSessions.removeValue(forKey: victim.key)
            if connection === worker, victim.value.workerID == workerID {
                let sid = victim.value.sessionID
                Task { [weak self] in await self?.cleanupSession(sid, on: worker) }
            }
        }
    }

    private func scheduleSessionSweep() {
        sessionSweepTask?.cancel(); sessionSweepTask = nil
        guard !cachedSessions.isEmpty else { return }
        let eligible = cachedSessions.filter { !inFlightScopeKeys.contains($0.key) }
        guard let earliest = eligible.values.map(\.lastUsedAt).min() else { return }
        let deadline = earliest + sessionIdleTTL
        let now = ContinuousClock.now
        let delay: Duration = deadline > now ? (deadline - now) : .milliseconds(10)
        sessionSweepTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.sweepExpiredSessions()
        }
    }

    private func sweepExpiredSessions() async {
        let now = ContinuousClock.now
        let expiredKeys = cachedSessions.compactMap { key, entry -> String? in
            guard !inFlightScopeKeys.contains(key), now - entry.lastUsedAt >= sessionIdleTTL else { return nil }
            return key
        }
        for key in expiredKeys {
            guard let entry = cachedSessions.removeValue(forKey: key) else { continue }
            if let worker = connection, ObjectIdentifier(worker) == entry.workerID {
                await cleanupSession(entry.sessionID, on: worker)
            }
        }
        scheduleSessionSweep()
    }

    func releaseIfIdle() async {
        guard !busy, active == nil else { return }
        await stop()
    }

    private func ensureWorker(home: URL, executable: URL, workspace: URL, resources: URL?,
                              boundaryHelper: (@Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>)?,
                              review: ReadOnlyReview?) async throws -> ACPConnection {
        if let existing = connection, await existing.isRunning { return existing }
        await stop()

        var launch = review?.launch
        if launch == nil, profile.supportsExternalBoundary, let boundaryHelper {
            let input = Self.isolationBoundaryInput(workspace: workspace, home: home, executable: executable, resources: resources)
            switch ACPIntegration.boundaryDecision(input, helper: boundaryHelper) {
            case .success(let planned): launch = planned
            case .failure(let reason):
                throw ACPGenerationFailure(delivery: .notSent,
                                           message: L10n.text("Не удалось изолировать процесс \(purpose.ru.genitive): ", "Could not isolate the \(purpose.en.inline) worker: ") + reason.description())
            }
        }

        let worker = ACPConnection()
        do {
            let environment = profile.environment(home, executable, ProcessInfo.processInfo.environment)
            try await worker.start(executable: executable, arguments: profile.launchArguments(home),
                                   environment: environment, directory: workspace, boundary: launch, resources: resources)
        } catch {
            await worker.stop()
            throw ACPGenerationFailure(delivery: .notSent, message: error.localizedDescription)
        }

        let task = Task { [weak self] in
            for await event in worker.events { await self?.receive(event, from: worker) }
        }

        do {
            let request = ACPInitializeRequest(protocolVersion: ACPProtocolSurface.protocolVersion,
                                               clientCapabilities: .honest, clientInfo: clientInfo)
            let raw = try await worker.request("initialize", params: ACPCodec.encode(request),
                                               timeout: profile.startupTimeout, closeOnTimeout: true)
            let response = try ACPCodec.decode(ACPInitializeResponse.self, from: raw)
            guard response.protocolVersion == ACPProtocolSurface.protocolVersion,
                  let version = response.agentInfo?.version,
                  ACPIntegration.engine(version, verified: profile.verifiedVersions) != nil else {
                task.cancel(); await worker.stop()
                throw ACPGenerationFailure(delivery: .notSent,
                                           message: L10n.text("Несовместимая версия \(profile.productName) для \(purpose.ru.genitive).",
                                                              "Incompatible \(profile.productName) version for \(purpose.en.inline)."))
            }
            connection = worker
            reader = task
            capabilities = response.agentCapabilities
            return worker
        } catch {
            let startup = await worker.startupError
            task.cancel(); await worker.stop()
            if let failure = error as? ACPGenerationFailure { throw failure }
            let detail = [error.localizedDescription, startup].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
            throw ACPGenerationFailure(delivery: .notSent, message: detail)
        }
    }

    /// Sets exactly the requested model. A model or effort the session does not offer fails before anything is sent:
    /// a one-shot request never falls back to another model.
    private func configureExactly(sessionID: String, options: [ACPConfigOption], model: String, effort: String?, on worker: ACPConnection) async throws {
        var options = options
        for (category, value) in [("model", model), ("thought_level", effort ?? "")] {
            guard let option = options.first(where: { $0.category == category && $0.type == "select" }),
                  option.options.contains(where: { $0.value == value }) else {
                throw ACPGenerationFailure(delivery: .notSent,
                                           message: L10n.text("Модель \(model) (\(effort ?? "—")) недоступна в \(profile.productName).",
                                                              "Model \(model) (\(effort ?? "—")) is unavailable in \(profile.productName)."))
            }
            guard option.currentValue.string != value else { continue }
            let raw = try await worker.request("session/set_config_option",
                params: .object(["sessionId": .string(sessionID), "configId": .string(option.id), "value": .string(value)]),
                timeout: profile.sessionTimeout)
            // Another model can offer other effort levels.
            if let updated = ACPConfigOption.session(raw), updated.contains(where: { $0.category == "thought_level" }) { options = updated }
        }
    }

    private func configure(sessionID: String, options: [ACPConfigOption], model: String, effort: String?, on worker: ACPConnection) async throws {
        if let modelOption = options.first(where: { $0.category == "model" && $0.type == "select" }) {
            guard let target = Self.resolvedModel(model, in: modelOption) else {
                throw ACPGenerationRejection(reason: .invalidInput)
            }
            if modelOption.currentValue.string != target {
                _ = try await worker.request("session/set_config_option",
                    params: .object(["sessionId": .string(sessionID), "configId": .string(modelOption.id), "value": .string(target)]),
                    timeout: profile.sessionTimeout)
            }
        }
        if let effortOption = options.first(where: { $0.category == "thought_level" && $0.type == "select" }),
           let target = Self.resolvedEffort(effort, in: effortOption),
           effortOption.currentValue.string != target {
            _ = try await worker.request("session/set_config_option",
                params: .object(["sessionId": .string(sessionID), "configId": .string(effortOption.id), "value": .string(target)]),
                timeout: profile.sessionTimeout)
        }
    }

    private func waitForActive(id: UUID) async throws -> String {
        if let current = active, current.id == id, let settled = current.settled {
            active = nil
            return try settled.get()
        }
        return try await withCheckedThrowingContinuation { continuation in
            guard var current = active, current.id == id else {
                continuation.resume(throwing: CancellationError())
                return
            }
            if let settled = current.settled {
                active = nil
                continuation.resume(with: settled)
                return
            }
            current.continuation = continuation
            active = current
        }
    }

    private func settleActive(_ result: Result<String, any Error>) {
        guard var current = active else { return }
        if let continuation = current.continuation {
            active = nil
            continuation.resume(with: result)
        } else {
            current.settled = result
            active = current
        }
    }

    private func timeoutActive(id: UUID) async {
        guard active?.id == id else { return }
        let sessionID = active?.sessionID
        settleActive(.failure(ACPGenerationFailure(delivery: .uncertain,
            message: L10n.text("Истекло время ожидания \(purpose.ru.genitive).", "\(purpose.en.name) timed out."))))
        await abortWorker(sessionID: sessionID)
    }

    private func abortWorker(sessionID: String?) async {
        if let sessionID, let worker = connection {
            try? await worker.notify("session/cancel", params: .object(["sessionId": .string(sessionID)]))
        }
        await stop()
    }

    private func applyPromptResponse(_ result: Result<JSONValue, ACPTransportError>) {
        guard let current = active else { return }
        switch result {
        case .success(let value):
            let reason = value["stopReason"].string ?? ""
            guard reason == ACPStopReason.endTurn else {
                settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                    message: L10n.text("\(purpose.ru.name) завершилась без результата.", "\(purpose.en.name) ended without a result."))))
                return
            }
            settleActive(.success(current.text))
        case .failure(let error):
            settleActive(.failure(ACPGenerationFailure(delivery: error.delivery, message: error.localizedDescription)))
        }
    }

    private func cleanupSession(_ sessionID: String, on worker: ACPConnection) async {
        guard connection === worker, await worker.isRunning else { return }
        if capabilities.sessionCapabilities.delete != nil {
            _ = try? await worker.request("session/delete", params: .object(["sessionId": .string(sessionID)]), timeout: .seconds(5))
        } else if capabilities.sessionCapabilities.close != nil {
            _ = try? await worker.request("session/close", params: .object(["sessionId": .string(sessionID)]), timeout: .seconds(5))
        }
    }

    private func scheduleIdleStop() {
        idleTask?.cancel()
        guard connection != nil else { return }
        let delay = idleTimeout
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.releaseIfIdle()
        }
    }

    /// The allow-once option and the tool of an allowed MCP call of the active review within its budget; nil refuses the request.
    private func mcpPermission(_ params: JSONValue) -> (option: String, tool: String)? {
        guard let request = ACPPermissionRequest(json: params), var current = active, current.settled == nil,
              current.sessionID == request.sessionId, let review = current.review,
              let option = request.options.first(where: { $0.kind == "allow_once" }) else { return nil }
        let state = current.observe(request.toolCall)
        guard review.isAllowedMCPCall(state), let tool = state.rawInput?["ToolName"].string,
              current.tools.count <= review.maxToolCalls else { return nil }
        active = current
        return (option.optionId, tool)
    }

    private func receive(_ event: ACPConnection.Event, from source: ACPConnection) async {
        guard connection === source else { return }
        switch event {
        case .closed(_, let reason):
            connection = nil
            reader?.cancel(); reader = nil
            sessionSweepTask?.cancel(); sessionSweepTask = nil
            cachedSessions.removeAll()
            if active != nil {
                settleActive(.failure(ACPGenerationFailure(delivery: .uncertain,
                    message: reason ?? L10n.text("Соединение для \(purpose.ru.genitive) закрылось.", "The \(purpose.en.inline) connection closed."))))
            }
        case .malformed:
            break
        case .response(let id, let result):
            guard let current = active else { return }
            if current.requestID == nil {
                earlyResponses[id] = result
                return
            }
            guard current.requestID == id else { return }
            applyPromptResponse(result)
        case .message(let raw):
            let method = raw["method"].string ?? ""
            let requestID = raw["id"]
            if requestID != .null {
                if method == "session/request_permission", let allowed = mcpPermission(raw["params"]) {
                    ExternalSandboxLog.logger.notice("\(self.profile.productName, privacy: .public) \(self.purpose.en.inline, privacy: .public): allowed \(allowed.tool, privacy: .public) once")
                    try? await source.respond(id: requestID, result: ACPPermissionOutcome.selected(allowed.option))
                    return
                }
                // Fail closed on every other agent request (other permission prompts and elicitations).
                try? await source.respondError(id: requestID, code: -32601, message: "Prohibited in isolated \(purpose.en.inline)")
                if active != nil {
                    let sessionID = active?.sessionID
                    settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                        message: L10n.text("\(purpose.ru.name) запросила запрещённое действие; запрос остановлен.",
                                           "\(purpose.en.name) requested a prohibited action; stopped."))))
                    await abortWorker(sessionID: sessionID)
                }
                return
            }
            guard method == "session/update",
                  let sessionID = raw["params"]["sessionId"].string,
                  var current = active, current.sessionID == sessionID else { return }
            let update = raw["params"]["update"]
            let kind = update["sessionUpdate"].string ?? ""
            switch kind {
            case "agent_message_chunk":
                let chunk = ACPTurn.chunkText(update)
                guard !chunk.isEmpty else { return }
                if current.text.utf8.count + chunk.utf8.count > current.review?.maxOutputBytes ?? purpose.maxOutputBytes {
                    settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                        message: L10n.text("Ответ \(purpose.ru.genitive) превысил допустимый размер.", "\(purpose.en.name) output exceeded the size limit."))))
                    await abortWorker(sessionID: sessionID)
                    return
                }
                current.text += chunk
                active = current
            case "tool_call", "tool_call_update":
                if let review = current.review, let call = ACPToolCall(json: update) {
                    let state = current.observe(call)
                    if !review.allows(state) {
                        let toolName = state.rawInput?["ToolName"].string ?? "-"
                        ExternalSandboxLog.logger.notice("\(self.profile.productName, privacy: .public) \(self.purpose.en.inline, privacy: .public): stopped on prohibited tool kind=\(state.kind ?? "nil", privacy: .public) tool=\(toolName, privacy: .public)")
                        settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                            message: L10n.text("\(purpose.ru.name) вызвала запрещённый инструмент; запрос остановлен.",
                                               "\(purpose.en.name) called a prohibited tool; stopped."))))
                        await abortWorker(sessionID: sessionID)
                        return
                    }
                    if current.tools.count > review.maxToolCalls {
                        ExternalSandboxLog.logger.notice("\(self.profile.productName, privacy: .public) \(self.purpose.en.inline, privacy: .public): stopped after \(current.tools.count) tool calls (limit \(review.maxToolCalls))")
                        settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                            message: L10n.text("\(purpose.ru.name) превысила лимит вызовов инструментов (\(review.maxToolCalls)); запрос остановлен.",
                                               "\(purpose.en.name) exceeded the tool call limit (\(review.maxToolCalls)); stopped."))))
                        await abortWorker(sessionID: sessionID)
                        return
                    }
                    // Text before and after a call is separate; the findings are the whole answer.
                    if !current.text.isEmpty, !current.text.hasSuffix("\n") { current.text += "\n\n" }
                    active = current
                    return
                }
                settleActive(.failure(ACPGenerationFailure(delivery: .confirmed,
                    message: current.review == nil
                        ? L10n.text("\(purpose.ru.name) попыталась вызвать инструмент; запрос остановлен.",
                                    "\(purpose.en.name) attempted a tool call; stopped.")
                        : L10n.text("\(purpose.ru.name) отправила некорректный вызов инструмента; запрос остановлен.",
                                    "\(purpose.en.name) sent a malformed tool call; stopped."))))
                await abortWorker(sessionID: sessionID)
            default:
                break
            }
        }
    }
}
