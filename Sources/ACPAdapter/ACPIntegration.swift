import Foundation
import AgentContract
import AppCore

/// A generic Agent Client Protocol v1 client behind the common contract (Antigravity over ACP).
///
/// Process model: one primary agent process per connection handles authentication, models, limits, Operator and fallback
/// chats. When `profile.supportsExternalBoundary` is true, eligible restricted chats (such as Developer) run in dedicated
/// per-chat worker processes wrapped in Switchboard's `nono` external boundary (`ExternalSandboxLaunch`). Losing a worker
/// ends only that chat's running turn as uncertain; losing the primary process ends primary turns and stops workers.
/// History: the app keeps its own record per session (`ACPSessionStore`) in the agent's app home, because v1 agents need
/// not list or replay sessions. Turn content outside a running turn (for example a `session/load` replay) is not surfaced;
/// session state is: commands (`AgentCommand`) and config options (`AgentConfigOption`) whenever the agent reports them,
/// repeated when a turn starts (commands also when it ends).
/// Permissions: under the external boundary (`nono`), the OS enforces the project roots, extra folders, access sets,
/// secret `.env` denial, Keychain denial and mediated commands; the adapter applies the role's command inspection
/// (`deny`/`ask` lists) and allows ordinary inside-boundary requests with `allow_once` (ledger reason `boundary`). On the
/// native fallback path every prompt goes to the user (an unattended turn's are refused, see `decide`); in Operator (`isUnrestricted`) every prompt is allowed with
/// `allow_once` (`unrestrictedRole`). A role the primary process cannot hold (`requiresBoundary`, such as Reader) runs under
/// the boundary or not at all. The app never selects `allow_always` or `reject_always`.
/// Never retries a request after uncertain delivery and never answers a request it does not recognize except with -32601.
public actor ACPIntegration: AgentIntegration {
    public nonisolated let events: AsyncStream<AgentEvent>
    private let sink: AsyncStream<AgentEvent>.Continuation
    let profile: ACPLaunchProfile
    private let drift: CompatibilityDrift
    private let clientInfo: ACPImplementation
    private let boundaryHelper: (@Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>)?
    private let browserRoot: URL
    private var transport: ACPConnection?
    private var reader: Task<Void, Never>?
    private var context: AgentContext
    var home: URL?
    private var resources: URL?
    private var browserResources: URL?
    private var userChromeEnabled = false
    /// The running agent's executable, for boundary workers and the profile's own commands beside ACP (usage limits).
    private var executable: URL?
    private var engine: AgentEngineVersion?
    private var capabilities = ACPAgentCapabilities()
    private var authMethods: [ACPAuthMethod] = []
    private var authenticated = false
    private var records: [String: ACPSessionRecord] = [:]
    /// Sessions attached to their current process (created, resumed or loaded in it).
    private var live = Set<String>()
    /// App-owned MCP servers attached to each live session; a change triggers re-attach or worker replacement.
    private var sessionMCP: [String: [String: ExternalSandboxServer]] = [:]
    private var sessionProjectMCP: [String: [ACPMCPServer]] = [:]
    /// App-owned system instructions appended to each live session via `_meta.antigravity.systemPrompt.append`.
    private var sessionSystemPrompt: [String: String] = [:]
    private var turns: [String: ACPTurn] = [:]
    private var handles: [String: AgentExecutionHandle] = [:]
    private var busy = Set<String>()
    private var consumed = Set<UUID>()
    /// Sessions whose `session/load` history replay is still arriving; their updates are dropped.
    private var replaying: [String: Date] = [:]
    private var lastUpdate: [String: Date] = [:]
    /// The commands each session last offered (`available_commands_update`); repeated when a turn starts, because the
    /// first list arrives right after `session/new`, before the app knows the chat.
    private var commands: [String: [AgentCommand]] = [:]
    struct BoundaryScope: Equatable {
        let project: String
        let permissions: AgentPermissionProfile
        let authority: [String]
        let inboxFolder: String
        let browserAttached: Bool
        let userChromeGrant: AgentUserChromeGrant?
        var mailGrant: AgentMailGrant? = nil
        var memoryGrant: AgentMemoryGrant? = nil
        let chatDirectory: [String]?
        var projectServers: [ACPMCPServer] = []
    }
    private struct BoundaryWorker {
        let connection: ACPConnection
        let reader: Task<Void, Never>
        let scope: BoundaryScope
        let plan: ExternalSandboxPlan
        let inbox: URL?
    }
    private var workers: [String: BoundaryWorker] = [:]
    private var workerSessions: [ObjectIdentifier: String] = [:]
    private var idleWorkers: [String: (token: UUID, since: Date, connection: ACPConnection)] = [:]
    private let warmWorkerLimit: Int
    private let warmWorkerTimeout: Duration
    /// Test seam: live per-chat boundary workers.
    var liveWorkerCount: Int { workers.count }
    private var loggedBoundaryReasons = Set<String>()
    private var boundaryNotices: [String: String] = [:]
    private struct RequestKey: Hashable {
        let connection: ObjectIdentifier
        let id: JSONValue
    }
    private struct Permission {
        let connection: ACPConnection
        let request: JSONValue
        let session: String
        let turn: String
        let options: [ACPPermissionOption]
        let tool: ACPTurn.ACPToolState?
        let call: String
    }
    private var permissions: [UUID: Permission] = [:]
    private struct PendingElicitation {
        let connection: ACPConnection
        let request: JSONValue
        let session: String
        let turn: String
        let elicitation: ACPElicitation
    }
    private var elicitations: [UUID: PendingElicitation] = [:]
    /// The role of each session's running turn, for prompts the role refuses without asking.
    private var sessionProfiles: [String: AgentPermissionProfile] = [:]
    private var finishedTurns = Set<String>()
    /// Running `session/prompt` requests by connection + JSON-RPC id: session and turn. Their responses arrive in stream order.
    private var prompts: [RequestKey: (session: String, turn: String)] = [:]
    /// A prompt response processed while `submit` was still between dispatch and registering it (actor reentrancy).
    private var unclaimed: [RequestKey: Result<JSONValue, ACPTransportError>] = [:]
    /// Known updates and requests that the current contract cannot carry yet, by `update:<kind>` or `request:<method>`.
    private(set) var unsurfaced: [String: Int] = [:]
    /// Per-session incremental native transcript tail readers (Antigravity only; nil when the profile declares none).
    private var transcriptReaders: [String: (reader: AntigravityTranscriptReader, lastPoll: Date)] = [:]
    private var modelContextCache = AgentModelContextCache<String>()
    private var transcriptWatchers: [String: Task<Void, Never>] = [:]
    private let transcriptPollInterval: TimeInterval
    /// Filenames present in the session's generated-images directory at turn start, so completion surfaces only new ones.
    var generatedImageBaselines: [String: Set<String>] = [:]
    /// Dedicated isolated worker for lightweight live turn progress digests (Antigravity only).
    private let generationRunner: ACPGenerationRunner
    /// One worker per isolated plan review or incident diagnosis, so a long one never blocks progress digests or another chat.
    private var oneShotRunners: [UUID: ACPGenerationRunner] = [:]
    private var cancelledGenerations = Set<UUID>()

    public init(profile: ACPLaunchProfile, drift: CompatibilityDrift = .shared, clientVersion: String? = nil,
                browserRoot: URL = BrowserEnvironmentStore.directory,
                warmWorkerLimit: Int = 4, warmWorkerTimeout: Duration = .seconds(480),
                transcriptPollInterval: TimeInterval = 1.5,
                boundaryHelper: (@Sendable () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>)? = { ExternalSandboxHelper.bundled() }) {
        self.profile = profile; self.drift = drift; self.browserRoot = browserRoot
        self.warmWorkerLimit = max(1, warmWorkerLimit); self.warmWorkerTimeout = warmWorkerTimeout
        self.transcriptPollInterval = max(0.01, transcriptPollInterval)
        self.boundaryHelper = profile.supportsExternalBoundary ? boundaryHelper : nil
        let version = clientVersion ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
        let info = ACPImplementation(name: "switchboard", title: "Switchboard", version: version)
        clientInfo = info
        generationRunner = ACPGenerationRunner(profile: profile, clientInfo: info)
        context = AgentContext(connection: profile.connection, accountRevision: UUID())
        let pair = AsyncStream<AgentEvent>.makeStream(); events = pair.stream; sink = pair.continuation
    }
    deinit {
        reader?.cancel()
        for worker in workers.values { worker.reader.cancel() }
        for watcher in transcriptWatchers.values { watcher.cancel() }
        sink.finish()
    }

    // MARK: connection

    public func observe(sessions: [AgentSessionReference]) {}

    public func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> {
        await disconnect()
        let home = configuration.home
        let connection = ACPConnection()
        let executable: URL
        do {
            try profile.prepareHome(home)
            executable = try configuration.executable ?? profile.executable(home: home)
            let environment = profile.environment(home, executable, ProcessInfo.processInfo.environment)
            try await connection.start(executable: executable, arguments: profile.launchArguments(home), environment: environment, directory: home)
        } catch { await connection.stop(); return .failed(.init(delivery: .notSent, diagnostic: error.localizedDescription)) }
        transport = connection
        reader = Task { [weak self] in
            for await event in connection.events { await self?.receive(event, from: connection) }
        }
        let response: ACPInitializeResponse
        do {
            let request = ACPInitializeRequest(protocolVersion: ACPProtocolSurface.protocolVersion, clientCapabilities: .honest, clientInfo: clientInfo)
            let raw = try await connection.request("initialize", params: ACPCodec.encode(request), timeout: profile.startupTimeout, closeOnTimeout: true)
            if raw["agentInfo"]["version"].string == nil { drift.record(profile.agent, version: nil, .missingField, "initialize:agentInfo.version") }
            response = try ACPCodec.decode(ACPInitializeResponse.self, from: raw)
        } catch {
            let startup = await connection.startupError
            await stop(connection)
            let detail = [error.localizedDescription, startup].compactMap { $0 }.joined(separator: ": ")
            return .failed(.init(delivery: .notSent, diagnostic: detail))
        }
        // Version negotiation: a different protocol version, or a build outside the version policy, is never used.
        guard transport === connection, response.protocolVersion == ACPProtocolSurface.protocolVersion,
              let version = response.agentInfo?.version, let engine = Self.engine(version, verified: profile.verifiedVersions) else {
            await stop(connection); return .rejected(.incompatibleContract)
        }
        if !engine.verified { drift.noteUnverified(profile.agent, version: engine.version) }
        self.home = home; self.resources = configuration.resources; self.engine = engine; self.executable = executable
        self.userChromeEnabled = configuration.userChromeEnabled
        if configuration.browserEnabled, let res = configuration.resources,
           FileManager.default.fileExists(atPath: res.appendingPathComponent("BrowserRuntime/server.py").path),
           FileManager.default.fileExists(atPath: browserRoot.appendingPathComponent("runtime.json").path) {
            self.browserResources = res
        } else {
            self.browserResources = nil
        }
        capabilities = response.agentCapabilities; authMethods = response.authMethods
        authenticated = ACPAccountState.load(home: home)?.authenticated ?? false
        context = AgentContext(connection: profile.connection, accountRevision: UUID())
        let result = descriptor()
        if case .success(let value) = result { sink.yield(.init(session: nil, payload: .descriptor(value))) }
        return result
    }

    static func engine(_ version: String, verified: [String]) -> AgentEngineVersion? {
        switch AgentVersionPolicy.evaluate(version, verified: verified) {
        case .verified: AgentEngineVersion(version: version, verified: true)
        case .sameMinor(let nearest): AgentEngineVersion(version: version, verified: false, nearestVerified: nearest)
        case .rejected: nil
        }
    }

    public func descriptor() -> AgentResult<AgentDescriptor> {
        guard transport != nil, home != nil, let engine else { return .unavailable }
        var capabilities: Set<AgentCapability> = [.interactiveSessions, .scheduledExecution, .history, .archive, .streaming, .approvals,
                                                  .interruption, .usage]
        if profile.supportsExternalBoundary && boundaryHelper != nil { capabilities.insert(.taskCancellation) }
        if profile.agent == AntigravityProfile.agent { capabilities.insert(.liveProgressSummary) }
        // The CLI has no flag that turns its tools off, so a review needs the external boundary.
        if profile.agent == AntigravityProfile.agent && boundaryHelper != nil { capabilities.insert(.planReview) }
        if browserResources != nil { capabilities.insert(.browserProfiles) }
        if profile.limits != nil { capabilities.insert(.accountLimits) }
        if signInMethod() != nil || self.capabilities.auth.logout != nil { capabilities.insert(.authenticationManagement) }
        return .success(AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: capabilities,
                                        permissions: permissionSupport,
                                        routes: [.direct], engine: engine))
    }

    /// With the external boundary an audit role (Routine operator) runs as written: under the boundary its requests get
    /// the boundary decision, outside it every request of its unattended turns is refused (user decision 2026-12-09).
    private var permissionSupport: AgentPermissionSupport {
        .acpPromptPolicy(profile.roleRequirements, enforced: profile.enforcedRules, enforcesAuditRoles: boundaryHelper != nil)
    }

    /// The request's role as this adapter runs it (`AgentPermissionSupport.running`).
    private func running(_ intent: AgentPermissionIntent) -> AgentPermissionIntent {
        guard case .profile(let role, let root) = intent else { return intent }
        return .profile(permissionSupport.running(role), root: root)
    }

    public func disconnect() async {
        await stopAllWorkers()
        if let transport { await stop(transport) }
        reader?.cancel(); reader = nil
        home = nil; resources = nil; browserResources = nil; userChromeEnabled = false; engine = nil; executable = nil
        capabilities = ACPAgentCapabilities(); authMethods = []; authenticated = false
        records.removeAll(); replaying.removeAll(); lastUpdate.removeAll(); sessionProfiles.removeAll(); commands.removeAll(); sessionMCP.removeAll(); sessionProjectMCP.removeAll(); sessionSystemPrompt.removeAll(); modelContextCache.invalidateAll()
        loggedBoundaryReasons.removeAll(); boundaryNotices.removeAll()
        context = AgentContext(connection: profile.connection, accountRevision: UUID())
    }

    /// Stops a process and settles everything that depended on it (once; later events of that process are ignored).
    private func stop(_ connection: ACPConnection) async {
        guard transport === connection else { await connection.stop(); return }
        transport = nil
        await connection.stop()
        await stopAllWorkers()
        lost(reason: nil)
    }

    private func stopAllWorkers() async {
        await generationRunner.stop()
        for runner in oneShotRunners.values { await runner.stop() }
        let running = Array(workers.values)
        workers.removeAll(); workerSessions.removeAll(); idleWorkers.removeAll(); preparedBoundaries.removeAll()
        await withTaskGroup(of: Void.self) { group in
            for worker in running {
                worker.reader.cancel()
                let connection = worker.connection
                group.addTask { await connection.stop() }
            }
        }
    }

    private func stopWorker(_ session: String) async {
        idleWorkers.removeValue(forKey: session)
        guard let worker = workers.removeValue(forKey: session) else { return }
        workerSessions.removeValue(forKey: ObjectIdentifier(worker.connection))
        worker.reader.cancel()
        live.remove(session)
        modelContextCache.invalidate(session)
        sessionMCP.removeValue(forKey: session)
        sessionProjectMCP.removeValue(forKey: session)
        sessionSystemPrompt.removeValue(forKey: session)
        stopTranscriptWatcher(session: session)
        stopTranscriptTasks(session: session)
        resolvePermissions(session: session)
        await worker.connection.stop()
    }

    private func isWorkerIdle(_ session: String) -> Bool {
        turns[session] == nil && !busy.contains(session) && !permissions.values.contains { $0.session == session }
            && !hasRunningTranscriptActivity(session)
    }

    private func parkWorkerIfIdle(_ session: String) async {
        guard let worker = workers[session], isWorkerIdle(session) else { return }
        let token = UUID(), timeout = warmWorkerTimeout
        idleWorkers[session] = (token, Date(), worker.connection)
        Task { [weak self] in
            try? await Task.sleep(for: timeout)
            await self?.expireWorker(session, token: token)
        }
        idleWorkers = idleWorkers.filter { workers[$0.key]?.connection === $0.value.connection && isWorkerIdle($0.key) }
        let surplus = workers.count - warmWorkerLimit
        guard surplus > 0 else { return }
        for (oldest, entry) in idleWorkers.sorted(by: { $0.value.since < $1.value.since }).prefix(surplus) {
            await expireWorker(oldest, token: entry.token)
        }
    }

    private func expireWorker(_ session: String, token: UUID) async {
        guard let entry = idleWorkers[session], entry.token == token else { return }
        idleWorkers[session] = nil
        guard workers[session]?.connection === entry.connection, isWorkerIdle(session) else { return }
        await stopWorker(session)
        if isWorkerIdle(session) { records[session] = nil }
    }

    public func releaseIdleWorkers() async {
        await generationRunner.releaseIfIdle()
        for session in Array(workers.keys) where isWorkerIdle(session) {
            await stopWorker(session)
        }
        for session in Array(records.keys) where isWorkerIdle(session) && workers[session] == nil {
            records[session] = nil
        }
    }

    private func resolvePermissions(session: String) {
        for (token, value) in permissions where value.session == session {
            permissions[token] = nil
            sink.yield(.init(session: reference(session), payload: .resolved(token)))
        }
        for (token, value) in elicitations where value.session == session {
            elicitations[token] = nil
            sink.yield(.init(session: reference(session), payload: .resolved(token)))
        }
    }

    private func lost(reason: String?) {
        let error = reason ?? L10n.text("Процесс агента завершился. Проверь историю перед новой отправкой; повторов не было.",
                                        "The agent process ended. Review history before sending again; nothing was retried.")
        prompts.removeAll(); unclaimed.removeAll()
        for id in Array(turns.keys) { finish(id, outcome: .uncertain, error: error) }
        for task in transcriptWatchers.values { task.cancel() }
        transcriptWatchers.removeAll()
        for id in Array(transcriptReaders.keys) { stopTranscriptTasks(session: id) }
        for id in Array(permissions.keys) { permissions[id] = nil; sink.yield(.init(session: nil, payload: .resolved(id))) }
        for id in Array(elicitations.keys) { elicitations[id] = nil; sink.yield(.init(session: nil, payload: .resolved(id))) }
        live.removeAll(); busy.removeAll(); sessionMCP.removeAll(); sessionProjectMCP.removeAll(); sessionSystemPrompt.removeAll(); transcriptReaders.removeAll(); generatedImageBaselines.removeAll(); modelContextCache.invalidateAll()
    }

    private func lostWorker(session: String, connection: ACPConnection, reason: String?) {
        let key = ObjectIdentifier(connection)
        workerSessions.removeValue(forKey: key)
        if let worker = workers[session], worker.connection === connection {
            worker.reader.cancel()
            workers.removeValue(forKey: session)
        }
        live.remove(session)
        modelContextCache.invalidate(session)
        sessionMCP.removeValue(forKey: session)
        sessionProjectMCP.removeValue(forKey: session)
        sessionSystemPrompt.removeValue(forKey: session)
        prompts = prompts.filter { $0.key.connection != key }
        unclaimed = unclaimed.filter { $0.key.connection != key }
        let message = reason ?? L10n.text("Процесс этого чата отключился. Результат действия неизвестен; повторной отправки не было.",
                                          "This chat's process disconnected. The action outcome is unknown; nothing was resent.")
        if turns[session] != nil { finish(session, outcome: .uncertain, error: message) }
        stopTranscriptWatcher(session: session)
        stopTranscriptTasks(session: session)
        resolvePermissions(session: session)
        sink.yield(.init(session: reference(session), payload: .diagnostic(message)))
    }

    // MARK: inbound

    private func receive(_ event: ACPConnection.Event, from connection: ACPConnection) async {
        let isPrimary = transport === connection
        let workerSession = isPrimary ? nil : workerSessions[ObjectIdentifier(connection)]
        guard isPrimary || (workerSession.flatMap { workers[$0]?.connection === connection } == true) else { return }
        switch event {
        case .closed(_, let reason):
            if isPrimary {
                transport = nil
                await stopAllWorkers()
                lost(reason: reason)
                sink.yield(.init(session: nil, payload: .disconnected))
            } else if let session = workerSession {
                lostWorker(session: session, connection: connection, reason: reason)
            }
        case .malformed(let name):
            drift.record(profile.agent, version: engine?.version, .frameType, name)
        case .response(let id, let result):
            let key = RequestKey(connection: ObjectIdentifier(connection), id: id)
            guard let prompt = prompts.removeValue(forKey: key) else { unclaimed[key] = result; return }
            await completed(prompt.session, turn: prompt.turn, result: result.mapError { $0 as any Error })
        case .message(let message):
            ACPProtocolSurface.record(message, agent: profile.agent, version: engine?.version, into: drift)
            let method = message["method"].string ?? ""
            if message["id"] != .null { await request(message, method: method, connection: connection) }
            else { notification(message["params"], method: method, connection: connection) }
        }
    }

    private func request(_ message: JSONValue, method: String, connection: ACPConnection) async {
        let id = message["id"]
        switch method {
        case "session/request_permission": await permission(id: id, params: message["params"], connection: connection)
        case "elicitation/create": await elicit(id: id, params: message["params"], connection: connection)
        default:
            // Unknown methods are drift (recorded above); known ones are capabilities this client does not advertise.
            if ACPProtocolSurface.clientMethods.contains(method) { count("request:" + method) }
            try? await connection.respondError(id: id, code: -32601, message: "Method not found")
        }
    }

    private func notification(_ params: JSONValue, method: String, connection: ACPConnection) {
        switch method {
        case "session/update": update(params)
        case "elicitation/complete":
            if let elicitationId = params["elicitationId"].string {
                for (token, value) in elicitations where value.connection === connection && value.elicitation.elicitationId == elicitationId {
                    elicitations[token] = nil
                    sink.yield(.init(session: reference(value.session), payload: .resolved(token)))
                }
            }
        case "$/cancel_request":
            // The agent withdrew one of its own requests: a permission prompt or elicitation the user has not answered yet.
            let request = params["requestId"]
            for (token, value) in permissions where value.connection === connection && value.request == request {
                permissions[token] = nil; sink.yield(.init(session: reference(value.session), payload: .resolved(token)))
                mark(value.call, nil, session: value.session)
            }
            for (token, value) in elicitations where value.connection === connection && value.request == request {
                elicitations[token] = nil; sink.yield(.init(session: reference(value.session), payload: .resolved(token)))
            }
        default: if ACPProtocolSurface.clientMethods.contains(method) { count("notification:" + method) }
        }
    }

    private func update(_ params: JSONValue) {
        guard let session = params["sessionId"].string else { return }
        let update = params["update"], kind = update["sessionUpdate"].string ?? ""
        guard ACPProtocolSurface.sessionUpdates.contains(kind) else { return } // Drift, counted by name above.
        let now = Date()
        lastUpdate[session] = now
        // Session state, current even during a history replay and outside turns. The title has no place in the contract
        // (the app names its chats), so it stays in the record.
        switch kind {
        case "config_option_update":
            if let options = ACPConfigOption.list(update["configOptions"]) { setOptions(options, session: session); return }
        case "available_commands_update":
            let list = ACPCommand.list(update["availableCommands"])
            commands[session] = list
            sink.yield(.init(session: reference(session), payload: .commands(list)))
            return
        case "session_info_update":
            if let title = update["title"].string?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
                let capped = String(title.prefix(160))
                records[session]?.title = capped
                sink.yield(.init(session: reference(session), payload: .sessionTitle(capped)))
            }
            return
        default: break
        }
        guard replaying[session] == nil, var turn = turns[session] else { count("update:" + kind + (replaying[session] == nil ? ":idle" : ":replay")); return }
        guard let payloads = turn.apply(kind, update, at: now) else { turns[session] = turn; count("update:" + kind); return }
        turns[session] = turn
        for payload in payloads { sink.yield(.init(session: reference(session), payload: payload)) }
        if transcriptReaders[session] != nil,
           kind == "tool_call" || kind == "tool_call_update" || kind == "agent_message_chunk" {
            let status = update["status"].string
            let immediate = (kind == "tool_call" || kind == "tool_call_update") && (status == "completed" || status == "failed")
            pollTranscript(session: session, turnID: turn.id, at: now, force: immediate)
        }
    }

    private func prepareTranscriptReader(session: String, home: URL) {
        guard let resolve = profile.nativeTranscript, let url = resolve(home, session) else { return }
        if var existing = transcriptReaders[session] {
            existing.reader.beginTurn()
            transcriptReaders[session] = existing
        } else {
            let reader = AntigravityTranscriptReader(url: url, contextWindow: profile.contextWindow ?? { _ in nil }, startAtEnd: true)
            transcriptReaders[session] = (reader, .distantPast)
        }
        ensureTranscriptWatcher(session: session)
    }

    private func hasRunningTranscriptActivity(_ session: String) -> Bool {
        transcriptReaders[session]?.reader.hasRunningActivity == true
    }

    private func ensureTranscriptWatcher(session: String) {
        guard transcriptReaders[session] != nil, transcriptWatchers[session] == nil else { return }
        let interval = Duration.milliseconds(max(10, Int((transcriptPollInterval * 1000).rounded())))
        transcriptWatchers[session] = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self else { break }
                if !(await self.tickTranscriptWatcher(session: session)) { break }
            }
        }
    }

    private func stopTranscriptWatcher(session: String) {
        transcriptWatchers.removeValue(forKey: session)?.cancel()
    }

    private func tickTranscriptWatcher(session: String) async -> Bool {
        guard transcriptReaders[session] != nil else {
            transcriptWatchers[session] = nil
            return false
        }
        if let turn = turns[session] {
            pollTranscript(session: session, turnID: turn.id, at: Date(), force: false)
            return true
        }
        if hasRunningTranscriptActivity(session) {
            pollTranscript(session: session, turnID: "", at: Date(), force: true)
            if hasRunningTranscriptActivity(session) { return true }
            transcriptWatchers[session] = nil
            if workers[session] != nil { await parkWorkerIfIdle(session) }
            return false
        }
        transcriptWatchers[session] = nil
        return false
    }

    private func pollTranscript(session: String, turnID: String, at now: Date, force: Bool) {
        guard var entry = transcriptReaders[session] else { return }
        if !force, now.timeIntervalSince(entry.lastPoll) < transcriptPollInterval { return }
        let running = Set(entry.reader.backgroundTasks.filter { $0.status == .running }.map(\.id))
        let polled = entry.reader.poll(turnID: turnID, at: now)
        if entry.reader.backgroundTasks.contains(where: { $0.status == .stopped && running.contains($0.id) }) {
            stopAbandonedCommands(session: session)
        }
        entry.lastPoll = now
        transcriptReaders[session] = entry
        if !polled.historyItems.isEmpty, var turn = turns[session], turn.id == turnID {
            for item in polled.historyItems { turn.recordHistoryItem(item) }
            turns[session] = turn
        }
        for signal in polled.contextSignals {
            switch signal {
            case .entry:
                modelContextCache.observeTranscript(session: session)
            case .inputTokens(let tokens):
                modelContextCache.observeTranscript(session: session, inputTokens: tokens)
            case .compaction:
                modelContextCache.observeTranscript(session: session, compacted: true)
            }
        }
        for payload in polled.payloads { sink.yield(.init(session: reference(session), payload: payload)) }
    }

    private func stopAbandonedCommands(session: String) {
        guard let connection = workers[session]?.connection else { return }
        Task { await connection.stopAbandonedCommands() }
    }

    /// Marks still-running transcript subagents/tasks as stopped when a worker stops/disconnects or turn outcome is uncertain.
    private func stopTranscriptTasks(session: String, at now: Date = Date()) {
        guard var entry = transcriptReaders[session] else { return }
        let payloads = entry.reader.stopAllRunning(at: now)
        transcriptReaders[session] = entry
        guard !payloads.isEmpty else { return }
        let ref = reference(session)
        for payload in payloads { sink.yield(.init(session: ref, payload: payload)) }
    }

    private func permission(id: JSONValue, params: JSONValue, connection: ACPConnection) async {
        guard let request = ACPPermissionRequest(json: params), var turn = turns[request.sessionId], !turn.cancelRequested else {
            // Outside a running turn nothing can be approved.
            try? await connection.respond(id: id, result: ACPPermissionOutcome.cancelled)
            return
        }
        let session = request.sessionId, call = request.toolCall.toolCallId
        for payload in turn.observe(permission: request.toolCall) { sink.yield(.init(session: reference(session), payload: payload)) }
        let tool = turn.tool(call)
        let state = tool ?? ACPTurn.ACPToolState(title: request.toolCall.title ?? call, started: Date())
        let underBoundary = workers[session]?.connection === connection
        let settingsInbox = workers[session]?.inbox
        var attachedMCPServers = Set(sessionMCP[session]?.keys.map { $0 } ?? [])
        for server in sessionProjectMCP[session] ?? [] { attachedMCPServers.insert(server.name) }
        let decision = Self.decide(state, turn: turn, profile: sessionProfiles[session], underBoundary: underBoundary,
                                   settingsInbox: settingsInbox, attachedMCPServers: attachedMCPServers)
        switch decision {
        case .allow(let reason):
            if let option = request.options.first(where: { $0.kind == "allow_once" }) {
                turns[session] = turn
                var allowed = ACPTurn.capability(state, cwd: turn.cwd, decision: .allowed, turn: turn.id)
                allowed.reason = reason
                record(allowed, session: session)
                try? await connection.respond(id: id, result: ACPPermissionOutcome.selected(option.optionId))
                return
            }
            // No `allow_once` option offered: never select `allow_always`; refuse when unattended, else ask.
            if !turn.attended {
                turn.recordRefusal(reason: "unattended", target: Self.refusalTarget(state))
                turns[session] = turn
                mark(call, .rejected, session: session)
                var denied = ACPTurn.capability(state, cwd: turn.cwd, decision: .denied, turn: turn.id)
                denied.reason = "unattended"
                record(denied, session: session)
                try? await connection.respond(id: id, result: Self.reject(request.options))
                return
            }
            askUser(id: id, session: session, call: call, tool: tool, state: state, turn: &turn, options: request.options, connection: connection, reason: nil)
        case .deny(let reason):
            turn.recordRefusal(reason: reason, target: Self.refusalTarget(state))
            turns[session] = turn
            mark(call, .rejected, session: session)
            var denied = ACPTurn.capability(state, cwd: turn.cwd, decision: .denied, turn: turn.id)
            denied.reason = reason
            record(denied, session: session)
            try? await connection.respond(id: id, result: Self.reject(request.options))
        case .ask(let reason):
            askUser(id: id, session: session, call: call, tool: tool, state: state, turn: &turn, options: request.options, connection: connection, reason: reason)
        }
    }

    private func elicit(id: JSONValue, params: JSONValue, connection: ACPConnection) async {
        guard let parsed = ACPElicitation.parse(params), let turn = turns[parsed.sessionId], !turn.cancelRequested else {
            try? await connection.respond(id: id, result: ACPElicitation.cancelled)
            return
        }
        let session = parsed.sessionId
        guard turn.attended else {
            record(AgentCapabilityRecord(tool: "elicitation", capability: .question, target: ActivityDetail.oneLine(parsed.message, limit: 200),
                                         decision: .denied, turn: turn.id, source: "elicitation/create", reason: "unattended"), session: session)
            try? await connection.respond(id: id, result: ACPElicitation.declined)
            return
        }
        let token = UUID()
        elicitations[token] = PendingElicitation(connection: connection, request: id, session: session, turn: turn.id, elicitation: parsed)
        record(AgentCapabilityRecord(tool: "elicitation", capability: .question, target: ActivityDetail.oneLine(parsed.message, limit: 200),
                                     decision: .asked, turn: turn.id, source: "elicitation/create", reason: "elicitation"), session: session)
        sink.yield(.init(session: reference(session), payload: .interaction(.init(
            id: token, session: reference(session), turn: turn.id, kind: parsed.kind,
            reason: parsed.message, details: params.display, auditSource: "elicitation/create", origin: .agent))))
    }

    private func askUser(id: JSONValue, session: String, call: String, tool: ACPTurn.ACPToolState?, state: ACPTurn.ACPToolState,
                         turn: inout ACPTurn, options: [ACPPermissionOption], connection: ACPConnection, reason: String?) {
        turns[session] = turn
        mark(call, .awaitingApproval, session: session)
        let token = UUID()
        permissions[token] = Permission(connection: connection, request: id, session: session, turn: turn.id, options: options, tool: tool, call: call)
        var asked = ACPTurn.capability(state, cwd: turn.cwd, decision: .asked, turn: turn.id)
        asked.reason = reason
        record(asked, session: session)
        let canAllow = options.contains { $0.kind == "allow_once" }
        let command = state.kind == "execute" ? Self.commandText(state) : nil
        let worker = workers[session].flatMap { $0.connection === connection ? $0 : nil }
        // Without the title the record's tool and capability come from the protocol's `kind` alone.
        var untitled = state
        untitled.title = ""
        let known = ACPTurn.capability(untitled, cwd: turn.cwd, decision: .asked, turn: turn.id)
        let metadata = AgentApprovalMetadata(
            toolName: known.tool, capability: known.capability, askReason: reason,
            executionMode: worker != nil ? .externalBoundary : .noBoundary, sandboxBypassRequested: worker == nil,
            rawCommand: state.kind == "execute" ? Self.rawCommandText(state) : nil,
            authoritativeWorkingDirectory: turn.cwd.isEmpty ? nil : turn.cwd,
            sessionTemporaryRoot: worker?.plan.temporary.path, mcpServer: nil)
        sink.yield(.init(session: reference(session), payload: .interaction(.init(
            id: token, session: reference(session), turn: turn.id, kind: .approval(canAllow: canAllow),
            reason: state.title, details: ACPTurn.callText(state), canAllowTurn: false,
            auditSource: "session/request_permission", command: command, workingDirectory: turn.cwd, approvalMetadata: metadata))))
    }

    enum PermissionDecision: Equatable {
        case allow(reason: String)
        case ask(reason: String?)
        case deny(reason: String)
    }

    /// Shell command text carried in an ACP `execute` tool call, for role command inspection (`deny` and `ask` lists).
    static func commandText(_ state: ACPTurn.ACPToolState) -> String { rawCommandText(state) ?? state.title }

    /// The command from the call's own input; nil when the input carries none. The title is agent-written text and is never used.
    static func rawCommandText(_ state: ACPTurn.ACPToolState) -> String? {
        guard let input = state.rawInput,
              let text = input["CommandLine"].string ?? input["command"].string ?? input["cmd"].string ?? input.string, !text.isEmpty else { return nil }
        return text
    }

    /// Antigravity 1.6.2 classifies `call_mcp_tool` permission requests as `kind: "execute"` with structured
    /// `ServerName` and `ToolName` (or resource `Uri`, or single-key `ServerName` for `list_resources`) fields and no
    /// shell command field. Recognize only calls targeting an MCP server attached to this session so shell-off roles
    /// allow their own MCP tools while refusing shell commands and unknown servers.
    static func attachedMCPServer(_ state: ACPTurn.ACPToolState, attachedServers: Set<String>) -> String? {
        guard state.kind == "execute",
              ACPTurn.shellCommand(state) == nil,
              let input = state.rawInput,
              let server = input["ServerName"].string, !server.isEmpty,
              attachedServers.contains(server) else { return nil }
        let hasTool = input["ToolName"].string?.isEmpty == false
        let hasResource = input["Uri"].string?.isEmpty == false
        let isListResources = input.object.keys.count == 1
        guard hasTool || hasResource || isListResources else { return nil }
        return server
    }

    /// Role and boundary decision for one `session/request_permission` prompt.
    /// Under the external boundary (`nono`), the OS holds the project roots, secrets, Keychain and mediated commands, so
    /// ordinary inside-boundary requests are allowed with `allow_once` (reason `boundary`), while role command inspection
    /// still enforces the deny list (`denyList`) and prompts for the ask list (`askList`). An unattended (scheduled or
    /// Routine operator) turn gets the same decision under the boundary, except that a question nobody can answer is
    /// refused (`unattended`); outside the boundary it is refused everything (user decision 2026-12-09, invariant 9).
    static func decide(_ state: ACPTurn.ACPToolState, turn: ACPTurn, profile: AgentPermissionProfile?,
                       underBoundary: Bool = false, settingsInbox: URL? = nil,
                       attachedMCPServers: Set<String> = []) -> PermissionDecision {
        if profile?.isUnrestricted == true { return .allow(reason: "unrestrictedRole") }
        guard turn.attended || underBoundary else { return .deny(reason: "unattended") }
        let decision = roleDecision(state, turn: turn, profile: profile, underBoundary: underBoundary,
                                    settingsInbox: settingsInbox, attachedMCPServers: attachedMCPServers)
        if !turn.attended, case .ask = decision { return .deny(reason: "unattended") }
        return decision
    }

    private static func roleDecision(_ state: ACPTurn.ACPToolState, turn: ACPTurn, profile: AgentPermissionProfile?,
                                     underBoundary: Bool, settingsInbox: URL?,
                                     attachedMCPServers: Set<String>) -> PermissionDecision {
        if let profile {
            let outsideReason = underBoundary ? "outsideBoundary" : "outsideRoots"
            switch state.kind {
            case "edit", "delete", "move":
                let inboxPath = underBoundary ? settingsInbox?.path : nil
                func insideInbox(_ path: String) -> Bool { inboxPath.map { ACPTurn.isInside(path, $0) } == true }
                if profile.filesystem == .readOnly {
                    // The same scratch folders as `ExternalSandboxPlanner.plan` grants.
                    let scratchRoot = profile.scratch
                        .flatMap { $0.isEmpty || $0.hasPrefix("/") || $0.split(separator: "/").contains("..") ? nil : $0 }
                        .map { URL(fileURLWithPath: turn.cwd).appendingPathComponent($0).path }
                    let allowed = !state.locations.isEmpty && state.locations.allSatisfy { location in
                        (scratchRoot.map { ACPTurn.isInside(location.path, $0) } == true) || insideInbox(location.path)
                    }
                    if !allowed { return .deny(reason: outsideReason) }
                } else if case .project = profile.filesystem, !state.locations.allSatisfy({ location in
                    ACPTurn.isInside(location.path, turn.cwd)
                        || profile.extraRoots.contains { $0.writable && ACPTurn.isInside(location.path, $0.path) }
                        || insideInbox(location.path)
                }) {
                    return .deny(reason: outsideReason)
                }
            case "execute":
                if Self.attachedMCPServer(state, attachedServers: attachedMCPServers) != nil { break }
                if profile.shell == .off { return .deny(reason: "shellOff") }
                switch AgentCommandPolicy.inspectRestriction(command: commandText(state), profile: profile, cwd: turn.cwd, boundary: underBoundary) {
                case .deny: return .deny(reason: "denyList")
                case .network: return .deny(reason: "network")
                case .ask: return .ask(reason: "askList")
                case .allow: break
                }
            case "fetch":
                if !profile.network { return .deny(reason: "network") }
            default: break
            }
        }
        return underBoundary ? .allow(reason: "boundary") : .ask(reason: nil)
    }

    /// Why the turn's role refuses a prompt without asking, or nil to ask the user.
    static func refusal(_ state: ACPTurn.ACPToolState, turn: ACPTurn, profile: AgentPermissionProfile?) -> String? {
        if case .deny(let reason) = decide(state, turn: turn, profile: profile, underBoundary: false) { return reason }
        return nil
    }

    static func reject(_ options: [ACPPermissionOption]) -> JSONValue {
        options.first { $0.kind == "reject_once" }.map { ACPPermissionOutcome.selected($0.optionId) } ?? ACPPermissionOutcome.cancelled
    }

    static func refusalTarget(_ state: ACPTurn.ACPToolState) -> String {
        let raw = state.kind == "execute" ? commandText(state) : (state.locations.first?.path ?? state.title)
        return ActivityDetail.oneLine(raw, limit: 160)
    }

    /// Maximum automatic in-turn continuations when an ACP agent ends a turn silently right after an app-side
    /// permission refusal (Antigravity 1.5.26/1.6.2 aborts the cascade on `reject_once`). Strictly bounded and never
    /// repeated for the same refusal or on scheduled/cancelled turns.
    static let maxRefusalContinuations = 2

    /// Agent-facing system prompt sent inside the same turn after Antigravity silently ends on `reject_once`, so the
    /// model can explain the restriction or finish answering without dying silently.
    static func refusalContinuationPrompt(_ refusal: ACPTurn.AppRefusal) -> String {
        let rule: String = switch refusal.reason {
        case "shellOff":
            "Shell commands (`run_command`) are disabled in this chat's role."
        case "outsideBoundary", "outsideRoots":
            "Writing or modifying files outside the role's allowed folders is disabled in this chat's role."
        case "denyList":
            "That command is blocked by this chat's role deny list."
        case "network":
            "Network access is disabled in this chat's role."
        default:
            "That action was refused by this chat's policy (\(refusal.reason))."
        }
        return """
        [Switchboard: your previous tool call was refused (\(refusal.reason): \(refusal.target)). \(rule)
        Do not retry or work around the refused action. Continue answering the user without performing it, or explain clearly that this role does not allow it.]
        """
    }

    static func validatedScratchFolder(_ scratch: String?) -> String? {
        scratch.flatMap { $0.isEmpty || $0.hasPrefix("/") || $0.split(separator: "/").contains("..") ? nil : $0 }
    }

    /// Explicit role-limit guidance appended to Antigravity's system prompt when shell or file writes are disabled,
    /// since `antigravity acp` still advertises `run_command`/`write_file`/`edit_file` in its tool schema.
    static func roleLimitsGuidance(readOnly: Bool, scratchFolder: String?, shellEnabled: Bool) -> String? {
        var lines: [String] = []
        if !shellEnabled {
            lines.append("- Shell commands (`run_command`) are disabled in this role; do not call `run_command`.")
        }
        if readOnly {
            if let scratchFolder, !scratchFolder.isEmpty {
                lines.append("- Project file writes are disabled outside `\(scratchFolder)/`; do not call `write_file` or `edit_file` on other project files.")
            } else {
                lines.append("- This role is strictly read-only: do not call `write_file` or `edit_file` on project files.")
            }
        }
        guard !lines.isEmpty else { return nil }
        return "Role limits in Switchboard (enforced by the app; calling a forbidden tool is refused):\n" + lines.joined(separator: "\n")
    }

    /// User-visible RU/EN notice when an ACP agent ends a turn with `end_turn` right after an app-side permission
    /// refusal without emitting any assistant reply (Antigravity 1.5.26 cancels the cascade on `reject_once`).
    static func refusalNotice(_ refusal: ACPTurn.AppRefusal, language: AppLanguage = L10n.language) -> String {
        switch refusal.reason {
        case "denyList":
            AgentCommandPolicy.containsSigningIdentityLookup(refusal.target)
                ? L10n.text("Ход остановлен после отказа роли (denyList): \(refusal.target). Для проверки и подписи сертификатами Apple включи набор доступа «Подпись приложений Apple» (`apple-signing`) в настройках проекта или попроси агента продолжить без этой команды.",
                            "Turn stopped after a role refusal (denyList): \(refusal.target). To inspect or sign with Apple certificates, enable the Apple code signing (`apple-signing`) access set in Project Settings, or ask the agent to continue without this command.",
                            language: language)
                : L10n.text("Ход остановлен после отказа роли (denyList): \(refusal.target). Команда запрещена ролью; при необходимости измени роль чата или попроси агента продолжить без неё.",
                            "Turn stopped after a role refusal (denyList): \(refusal.target). The command is forbidden by the role; change the chat's role if needed or ask the agent to continue without it.",
                            language: language)
        case "outsideBoundary", "outsideRoots":
            L10n.text("Ход остановлен после отказа границы (\(refusal.reason)): \(refusal.target). Действие выходит за разрешённые папки; при необходимости добавь папку в настройках проекта.",
                      "Turn stopped after a boundary refusal (\(refusal.reason)): \(refusal.target). The action is outside the allowed folders; add the folder in project settings if needed.",
                      language: language)
        case "shellOff":
            L10n.text("Ход остановлен после отказа роли (shellOff): \(refusal.target). В текущей роли выполнение команд отключено.",
                      "Turn stopped after a role refusal (shellOff): \(refusal.target). Shell commands are disabled in the current role.",
                      language: language)
        case "network":
            L10n.text("Ход остановлен после отказа роли (network): \(refusal.target). В текущей роли доступ к сети отключён.",
                      "Turn stopped after a role refusal (network): \(refusal.target). Network access is disabled in the current role.",
                      language: language)
        case "unattended":
            L10n.text("Ход остановлен после отказа без присмотра (unattended): \(refusal.target). Запуск не может ждать подтверждения.",
                      "Turn stopped after an unattended refusal (unattended): \(refusal.target). The run cannot wait for approval.",
                      language: language)
        default:
            L10n.text("Ход остановлен после отказа политики (\(refusal.reason)): \(refusal.target).",
                      "Turn stopped after a policy refusal (\(refusal.reason)): \(refusal.target).",
                      language: language)
        }
    }

    /// Shows the app's state of a call of the session's running turn (nil returns to the agent's own status).
    private func mark(_ call: String, _ status: AgentToolCall.Status?, session: String) {
        guard var turn = turns[session] else { return }
        let payloads = turn.mark(call, status)
        turns[session] = turn
        for payload in payloads { sink.yield(.init(session: reference(session), payload: payload)) }
    }

    /// New settings of a session: kept in its record and in the connection's model cache, and reported to the app.
    private func setOptions(_ options: [ACPConfigOption], session: String) {
        records[session]?.configOptions = options
        if let home { ACPOptionCache(options: options.filter { ["model", "thought_level"].contains($0.category) }).save(home: home) }
        sink.yield(.init(session: reference(session), payload: .configOptions(options.compactMap(\.contract))))
    }

    private func record(_ value: AgentCapabilityRecord, session: String) {
        sink.yield(.init(session: reference(session), payload: .capability(value)))
    }

    private func count(_ key: String) { unsurfaced[key, default: 0] += 1 }

    // MARK: account

    private func signInMethod() -> ACPAuthMethod? {
        let agentMethods = authMethods.filter(\.isAgentFlow)
        if let preferred = profile.signInMethod, let method = agentMethods.first(where: { $0.id == preferred }) { return method }
        return agentMethods.count == 1 ? agentMethods[0] : nil
    }

    public func account() -> AgentResult<AgentAccountInfo> {
        guard transport != nil, home != nil else { return .unavailable }
        // shortcut: ACP reports no account identity, so the sign-in epoch of this connection stands for it in scheduled
        // runs; a reconnect or a new sign-in ends a run's account binding. Replace when an agent reports a stable account ID.
        let fingerprint = authenticated ? ScheduledAccountIdentity.fingerprint(provider: profile.agent.rawValue, accountType: "acp-sign-in",
                                                                                accountID: context.accountRevision.uuidString) : nil
        return .success(.init(authenticated: authenticated, plan: nil, canSignOut: capabilities.auth.logout != nil, identityFingerprint: fingerprint))
    }

    /// Records the sign-in state. An explicit sign-in or a lost sign-in starts a new account revision; a session that simply
    /// works (the CLI found its stored credentials) only updates the remembered state.
    private func setAuthenticated(_ value: Bool, error: String? = nil, rotate: Bool = true) async {
        let changed = value != authenticated
        authenticated = value
        if let home { try? ACPAccountState(authenticated: value).save(home: home) }
        guard rotate, changed || value else { return }
        await stopAllWorkers()
        // Another account may offer other models: every session attaches again and reports its own before any is offered.
        if let home { try? FileManager.default.removeItem(at: ACPOptionCache.file(home: home)) }
        for id in records.keys { records[id]?.configOptions = nil }
        live.removeAll(); modelContextCache.invalidateAll()
        context = AgentContext(connection: profile.connection, accountRevision: UUID())
        sink.yield(.init(session: nil, payload: .accountChanged(error: error)))
        if case .success(let value) = descriptor() { sink.yield(.init(session: nil, payload: .descriptor(value))) }
    }

    /// The agent answered auth-required (-32000): shown to the user instead of the agent's own text.
    private var signInRequired: String {
        L10n.text("\(profile.productName) просит войти. Открой Настройки → Аккаунты.",
                  "\(profile.productName) asks you to sign in. Open Settings → Accounts.")
    }

    public func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> {
        guard let transport, turns.isEmpty, busy.isEmpty else { return .unavailable }
        switch action {
        case .beginSignIn:
            // Terminal-type methods need the client to run the agent in a terminal; not supported yet.
            guard let method = signInMethod() else { return .rejected(.unsupported(.authenticationManagement)) }
            do {
                _ = try await transport.request("authenticate", params: .object(["methodId": .string(method.id)]), timeout: profile.signInTimeout)
                await setAuthenticated(true)
                return .success(.complete)
            } catch { return failure(error) }
        case .signOut:
            guard capabilities.auth.logout != nil else { return .rejected(.unsupported(.authenticationManagement)) }
            do {
                await stopAllWorkers()
                _ = try await transport.request("logout", params: .object([:]), timeout: profile.sessionTimeout)
                live.removeAll(); modelContextCache.invalidateAll()
                await setAuthenticated(false)
                return .success(.complete)
            } catch { return failure(error) }
        }
    }

    public func models() -> AgentResult<[AgentModelInfo]> {
        // Models are a per-session config option in ACP; a loaded session that reported one stands for the connection.
        // Without one, the options the last session reported (cached in the home) stand for it until a session reports them.
        let cached = home.flatMap(ACPOptionCache.load)?.options ?? []
        let sources = records.values.compactMap(\.configOptions) + [cached]
        guard let option = sources.lazy.compactMap({ $0.first { $0.category == "model" && $0.type == "select" } }).first else {
            return .rejected(.unsupported(.modelDiscovery))
        }
        let efforts = sources.lazy.compactMap { $0.first { $0.category == "thought_level" && $0.type == "select" } }.first
        return .success(option.options.map {
            AgentModelInfo(id: $0.value, displayName: $0.name, isDefault: option.currentValue.string == $0.value,
                           defaultEffort: efforts?.currentValue.string ?? "", efforts: efforts?.options.map(\.value) ?? [])
        })
    }

    public func limits() async -> AgentResult<AccountLimits> {
        guard let read = profile.limits else { return .rejected(.unsupported(.accountLimits)) }
        guard transport != nil, let home, let executable else { return .unavailable }
        let epoch = context
        do {
            let value = try await read(executable, profile.environment(home, executable, ProcessInfo.processInfo.environment), home)
            // An account that changed meanwhile owns other limits.
            guard context == epoch else { return .rejected(.staleContext) }
            return .success(value)
        } catch { return failure(error) }
    }
    public func configure(_ tools: AgentToolConfiguration, context: AgentContext) -> AgentResult<Void> { .rejected(.unsupported(.toolRegistration)) }

    // MARK: app-owned MCP servers

    public static let browserServerName = SwitchboardMCPServers.browser
    public static let userChromeServerName = SwitchboardMCPServers.userChrome

    static func browserServer(resources: URL?, root: URL, permissions: AgentPermissionProfile, scheduled: Bool,
                              grant: BrowserProfileGrant?) -> ExternalSandboxServer? {
        SwitchboardMCPServers.browserArguments(resources: resources, root: root, permissions: permissions,
                                               scheduled: scheduled, grant: grant)
            .map { ExternalSandboxServer(command: SwitchboardMCPServers.pythonExecutable, arguments: $0) }
    }

    static func userChromeServer(enabled: Bool, permissions: AgentPermissionProfile, scheduled: Bool,
                                 resources: URL?, grant: AgentUserChromeGrant?) -> ExternalSandboxServer? {
        guard SwitchboardMCPServers.userChromeAllowed(enabled: enabled, permissions: permissions, scheduled: scheduled, grant: grant),
              let args = SwitchboardMCPServers.userChromeArgumentsIfValid(
                resources: resources, grant: grant, maxObservationBytes: BrowserGuidance.antigravityObservationBudgetBytes
              ) else { return nil }
        return ExternalSandboxServer(command: SwitchboardMCPServers.pythonExecutable, arguments: args)
    }

    static func chatDirectoryServer(arguments: [String]?) -> ExternalSandboxServer? {
        SwitchboardMCPServers.chatDirectoryArguments(arguments, maxObservationBytes: BrowserGuidance.antigravityObservationBudgetBytes)
            .map { ExternalSandboxServer(command: SwitchboardMCPServers.pythonExecutable, arguments: $0) }
    }

    static func mailServer(permissions: AgentPermissionProfile, resources: URL?, grant: AgentMailGrant?) -> ExternalSandboxServer? {
        SwitchboardMCPServers.mailArguments(permissions: permissions, resources: resources, grant: grant)
            .map { ExternalSandboxServer(command: SwitchboardMCPServers.pythonExecutable, arguments: $0) }
    }

    /// Approved project `.mcp.json` servers converted for ACP (channel 1, inside the boundary, never relayed).
    static func projectMCPServers(projectPath: String, permissions: AgentPermissionProfile?) -> [ACPMCPServer] {
        guard let approvals = permissions?.mcpServers, !approvals.isEmpty else { return [] }
        let approved = ProjectMCPServers.approved(projectPath: projectPath, approvals: approvals)
        return approved.keys.sorted().compactMap { name -> ACPMCPServer? in
            guard let def = approved[name] else { return nil }
            if let command = def["command"].string, !command.isEmpty {
                let args = def["args"].array.compactMap(\.string)
                let env = def["env"].object.sorted(by: { $0.key < $1.key }).compactMap { key, val -> ACPMCPServer.EnvVariable? in
                    val.string.map { ACPMCPServer.EnvVariable(name: key, value: $0) }
                }
                return .stdio(name: name, command: command, args: args, env: env)
            }
            if let url = def["url"].string, !url.isEmpty {
                let headers = def["headers"].object.sorted(by: { $0.key < $1.key }).compactMap { key, val -> ACPMCPServer.Header? in
                    val.string.map { ACPMCPServer.Header(name: key, value: $0) }
                }
                return .http(name: name, url: url, headers: headers)
            }
            return nil
        }
    }

    /// Encodes app-owned MCP servers (channel 3) plus approved project `.mcp.json` servers (channel 1)
    /// for ACP `session/new`, `session/resume`, and `session/load`.
    /// Under the external boundary (`plan != nil`), app-owned servers are written to `servers.json` for
    /// `ExternalSandboxHost` and passed via `mcp_relay.py`; project servers stay direct inside the boundary.
    static func mcpServers(servers: [String: ExternalSandboxServer], projectServers: [ACPMCPServer] = [],
                           plan: ExternalSandboxPlan?) throws -> [ACPMCPServer] {
        let names = servers.keys.sorted()
        let appEntries: [ACPMCPServer]
        if let plan {
            try plan.writeServers(servers)
            appEntries = names.map { name in
                let relay = plan.relayCommand(for: name)
                return .stdio(name: name, command: relay.command, args: relay.arguments)
            }
        } else {
            appEntries = names.compactMap { name in
                guard let server = servers[name] else { return nil }
                let env = server.environment.sorted(by: { $0.key < $1.key }).map { ACPMCPServer.EnvVariable(name: $0.key, value: $0.value) }
                return .stdio(name: name, command: server.command, args: server.arguments, env: env)
            }
        }
        return appEntries + projectServers
    }

    private func sessionServers(permissions: AgentPermissionIntent, scheduled: Bool,
                                browserGrant: BrowserProfileGrant?, userChromeGrant: AgentUserChromeGrant?,
                                mailGrant: AgentMailGrant?, memoryGrant: AgentMemoryGrant?, chatDirectory: [String]?) -> [String: ExternalSandboxServer] {
        let roleProfile: AgentPermissionProfile?
        if case .profile(let profile, _) = permissions { roleProfile = profile } else { roleProfile = nil }
        return SwitchboardMCPServers.externalSandboxServers(
            permissions: roleProfile, scheduled: scheduled,
            browserResources: browserResources, browserRoot: browserRoot, browserGrant: browserGrant,
            resources: resources, userChromeEnabled: userChromeEnabled, userChromeGrant: userChromeGrant,
            mailGrant: mailGrant, memoryGrant: scheduled ? nil : memoryGrant, chatDirectory: chatDirectory
        )
    }

    // MARK: external boundary

    /// The planner input for an ACP worker under the external boundary (`nono`), shared with settings proposal review.
    public static func boundaryInput(project: String, permissions: AgentPermissionProfile, home: URL, executable: URL, resources: URL?,
                                     inbox: URL?, userHome: URL = FileManager.default.homeDirectoryForCurrentUser) -> ExternalSandboxPlanner.Input {
        var input = ExternalSandboxPlanner.Input(project: project, profile: permissions, providerHome: home, providerExecutable: executable,
                                                 resources: resources, workflowDirectories: [], home: userHome)
        if let inbox {
            try? FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            input.extraWrites = [inbox.path]
        }
        input.mediateProcessList = true
        input.commandInventory = true
        input.modelDomains = ["*.googleapis.com"]
        input.denyShellExecution = permissions.effective.shell == .off
        return input
    }

    /// Whether only the external boundary can hold this role: the agent runs tools without asking, so a read-only, shell-off
    /// or never-prompting role would be unprotected on the primary process.
    static func requiresBoundary(_ profile: AgentPermissionProfile) -> Bool {
        let effective = profile.effective
        return !effective.isUnrestricted && (effective.filesystem == .readOnly || effective.shell == .off || effective.approvals == .never)
    }

    static func boundaryRequiredError(_ reason: ExternalSandboxPlanner.Ineligible?, productName: String, language: AppLanguage = L10n.language) -> String {
        let detail = reason.map { ": " + $0.description(language: language) } ?? ""
        return L10n.text("Роль этого чата работает в \(productName) только под внешней границей, а она недоступна\(detail). Ничего не отправлено.",
                         "This chat's role runs in \(productName) only under the external boundary, which is unavailable\(detail). Nothing was sent.",
                         language: language)
    }

    static func boundaryDecision(_ input: ExternalSandboxPlanner.Input, inbox: URL? = nil,
                                 helper: () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure>)
        -> Result<ExternalSandboxLaunch, ExternalSandboxPlanner.Ineligible> {
        if let reason = ExternalSandboxPlanner.eligibility(input.profile, modelDomains: input.modelDomains) { return .failure(reason) }
        let helper = helper()
        switch ExternalSandboxPlanner.plan(input, helper: helper) {
        case .success(let plan):
            guard case .success(let verified) = helper else { return .failure(.helper(.missing(""))) }
            return .success(ExternalSandboxLaunch(plan: plan, helper: verified, settingsInbox: inbox))
        case .failure(let reason): return .failure(reason)
        }
    }

    static func inboxFolderName(for session: String?, agent: String) -> String {
        session.flatMap { SettingsProposalInbox.isFolderName($0) ? $0 : nil } ?? "\(agent)-\(UUID().uuidString.lowercased())"
    }

    static func showsFallbackNotice(_ reason: ExternalSandboxPlanner.Ineligible) -> Bool {
        switch reason {
        case .unrestricted, .networkOff: false
        case .commandSandboxOff, .helper, .resourcesMissing, .trustedCommandOutside, .invalidAllowedDomains: true
        }
    }

    static func fallbackNoticeText(_ reason: ExternalSandboxPlanner.Ineligible, productName: String, language: AppLanguage = L10n.language) -> String {
        ExternalSandboxPlanner.fallbackNotice(reason.description(language: language),
                                              sandbox: ("политикой \(productName)", "\(productName)'s policy"), language: language)
    }

    private func planBoundary(project: String, permissions: AgentPermissionIntent, inboxFolder: String)
        -> (launch: ExternalSandboxLaunch?, fallback: ExternalSandboxPlanner.Ineligible?) {
        guard profile.supportsExternalBoundary, let boundaryHelper, let home, let executable,
              case .profile(let roleProfile, _) = permissions else { return (nil, nil) }
        let inbox = SettingsProposalInbox.chatFolder(inboxFolder)
        let input = Self.boundaryInput(project: project, permissions: roleProfile, home: home, executable: executable,
                                       resources: resources, inbox: inbox)
        switch Self.boundaryDecision(input, inbox: inbox, helper: boundaryHelper) {
        case .success(let launch): return (launch, nil)
        case .failure(let reason):
            if let inbox { SettingsProposalInbox.removeEmptyFolder(inbox) }
            let text = reason.description(language: .english)
            if loggedBoundaryReasons.insert(project + "\n" + text).inserted {
                ExternalSandboxLog.logger.notice("Native \(self.profile.productName, privacy: .public) path for \(project, privacy: .public): \(text, privacy: .public)")
            }
            return (nil, reason)
        }
    }

    private func noteFallback(_ reason: ExternalSandboxPlanner.Ineligible?, session: String) {
        guard let reason else { boundaryNotices[session] = nil; return }
        guard Self.showsFallbackNotice(reason) else { return }
        let key = reason.description(language: .english)
        guard boundaryNotices[session] != key else { return }
        boundaryNotices[session] = key
        sink.yield(.init(session: reference(session), payload: .diagnostic(Self.fallbackNoticeText(reason, productName: profile.productName))))
    }

    private func startBoundaryWorker(_ launch: ExternalSandboxLaunch) async throws -> (connection: ACPConnection, reader: Task<Void, Never>) {
        guard let home, let executable else { throw ACPTransportError.notConnected }
        let worker = ACPConnection()
        do {
            let environment = profile.environment(home, executable, ProcessInfo.processInfo.environment)
            try await worker.start(executable: executable, arguments: profile.launchArguments(home), environment: environment,
                                   directory: home, boundary: launch, resources: resources)
        } catch {
            await worker.stop()
            throw error
        }
        let task = Task { [weak self] in
            for await event in worker.events { await self?.receive(event, from: worker) }
        }
        do {
            let request = ACPInitializeRequest(protocolVersion: ACPProtocolSurface.protocolVersion, clientCapabilities: .honest, clientInfo: clientInfo)
            let raw = try await worker.request("initialize", params: ACPCodec.encode(request), timeout: profile.startupTimeout, closeOnTimeout: true)
            let response = try ACPCodec.decode(ACPInitializeResponse.self, from: raw)
            guard response.protocolVersion == ACPProtocolSurface.protocolVersion,
                  let version = response.agentInfo?.version, Self.engine(version, verified: profile.verifiedVersions) != nil else {
                task.cancel(); await worker.stop()
                throw ClientFailure(L10n.text("Несовместимая версия \(profile.productName) под внешней границей.",
                                              "Incompatible \(profile.productName) version under the external boundary."))
            }
            return (worker, task)
        } catch {
            let startup = await worker.startupError
            task.cancel(); await worker.stop()
            if let startup, !startup.isEmpty { throw ClientFailure("\(error.localizedDescription): \(startup)") }
            throw error
        }
    }

    private func bindWorker(_ started: (connection: ACPConnection, reader: Task<Void, Never>), session: String,
                            scope: BoundaryScope, plan: ExternalSandboxPlan, inbox: URL?) {
        idleWorkers.removeValue(forKey: session)
        workers[session] = BoundaryWorker(connection: started.connection, reader: started.reader, scope: scope, plan: plan, inbox: inbox)
        workerSessions[ObjectIdentifier(started.connection)] = session
    }

    private struct PreparedBoundary {
        let project: String
        let permissions: AgentPermissionIntent
        let userChromeGrant: AgentUserChromeGrant?
        let mailGrant: AgentMailGrant?
        let memoryGrant: AgentMemoryGrant?
        let chatDirectory: [String]?
        let projectServers: [ACPMCPServer]
        let hasMissingFolders: Bool
        let preparedAt: Date
    }
    /// Single-use boundary plan handoff from `prepare` to the immediate `submit` of the same send flow.
    /// Any grant/permission/project/MCP change discards it and recompiles `ExternalSandboxPlan`.
    private var preparedBoundaries: [String: PreparedBoundary] = [:]

    /// Selects or replaces the connection serving `session` for `permissions`: keeps a warm worker when its compiled
    /// authority matches, replaces it on any settings or role change (invariant 10), and falls back to primary when ineligible.
    /// A role that requires the boundary never reaches the primary process: it throws instead.
    private func ensureTransport(for session: String, cwd: String, permissions: AgentPermissionIntent,
                                 userChromeGrant: AgentUserChromeGrant?, mailGrant: AgentMailGrant?,
                                 memoryGrant: AgentMemoryGrant?, chatDirectory: [String]?, projectServers: [ACPMCPServer],
                                 allowPrepared: Bool = false) async throws -> ACPConnection {
        guard let primary = transport else { throw ACPTransportError.notConnected }
        let boundaryOnly = permissions.profile.map(Self.requiresBoundary) == true
        guard profile.supportsExternalBoundary, boundaryHelper != nil else {
            if boundaryOnly { throw ClientFailure(Self.boundaryRequiredError(nil, productName: profile.productName)) }
            return primary
        }
        if allowPrepared, let prepared = preparedBoundaries.removeValue(forKey: session),
           !prepared.hasMissingFolders,
           Date().timeIntervalSince(prepared.preparedAt) < 5,
           prepared.project == cwd,
           prepared.permissions == permissions,
           prepared.userChromeGrant == userChromeGrant,
           prepared.mailGrant == mailGrant,
           prepared.memoryGrant == memoryGrant,
           prepared.chatDirectory == chatDirectory,
           prepared.projectServers == projectServers,
           let current = workers[session],
           await current.connection.isRunning {
            idleWorkers.removeValue(forKey: session)
            return current.connection
        }
        let existingFolder = workers[session]?.scope.inboxFolder
        let folder = existingFolder ?? Self.inboxFolderName(for: session, agent: profile.agent.rawValue)
        let decision = planBoundary(project: cwd, permissions: permissions, inboxFolder: folder)
        if let launch = decision.launch, case .profile(let roleProfile, _) = permissions {
            let scope = BoundaryScope(project: cwd, permissions: roleProfile, authority: launch.plan.authority, inboxFolder: folder,
                                      browserAttached: browserResources != nil && roleProfile.effective.browser != .off,
                                      userChromeGrant: userChromeEnabled && roleProfile.effective.browser == .appAndUserChrome ? userChromeGrant : nil,
                                      mailGrant: roleProfile.effective.connectors != .off ? mailGrant : nil,
                                      memoryGrant: memoryGrant,
                                      chatDirectory: chatDirectory,
                                      projectServers: projectServers)
            let prepared = PreparedBoundary(
                project: cwd, permissions: permissions, userChromeGrant: userChromeGrant,
                mailGrant: mailGrant, memoryGrant: memoryGrant, chatDirectory: chatDirectory, projectServers: projectServers,
                hasMissingFolders: !launch.plan.missingFolders.isEmpty, preparedAt: Date())
            if let current = workers[session], current.scope == scope, await current.connection.isRunning {
                idleWorkers.removeValue(forKey: session)
                preparedBoundaries[session] = prepared
                return current.connection
            }
            await stopWorker(session)
            live.remove(session)
            var timing = Perf.Phases()
            let started = try await startBoundaryWorker(launch)
            timing.mark("start")
            timing.log("worker.start agent=\(profile.agent.rawValue) session=\(session)")
            bindWorker(started, session: session, scope: scope, plan: launch.plan, inbox: launch.settingsInbox)
            preparedBoundaries[session] = prepared
            noteFallback(nil, session: session)
            if let text = launch.plan.foldersNotice() { sink.yield(.init(session: reference(session), payload: .warning(text))) }
            if let text = launch.plan.sshNotice() { sink.yield(.init(session: reference(session), payload: .warning(text))) }
            return started.connection
        }
        preparedBoundaries.removeValue(forKey: session)
        if workers[session] != nil {
            await stopWorker(session)
            live.remove(session)
        }
        if boundaryOnly { throw ClientFailure(Self.boundaryRequiredError(decision.fallback, productName: profile.productName)) }
        noteFallback(decision.fallback, session: session)
        return primary
    }

    // MARK: execution

    private func validate(_ request: AgentExecutionRequest) -> AgentRejection? {
        guard case .success(let descriptor) = descriptor() else { return .staleContext }
        return descriptor.validate(request)
    }

    /// Only an interactive turn of a role that asks has someone to answer a prompt.
    private func attended(_ request: AgentExecutionRequest, permissions: AgentPermissionIntent) -> Bool {
        guard request.kind == .interactive, case .profile(let profile, _) = permissions else { return false }
        return profile.effective.approvals == .ask
    }

    public func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> {
        if let rejection = validate(request) { return .rejected(rejection) }
        guard let primary = transport, let home else { return .unavailable }
        let intent = running(request.permissions)
        if let session = request.session {
            do {
                let record = try load(session.nativeID)
                guard record.cwd == request.projectPath else { return .rejected(.invalidInput) }
                let roleProfile: AgentPermissionProfile? = if case .profile(let p, _) = intent { p } else { nil }
                let projectServers = Self.projectMCPServers(projectPath: record.cwd, permissions: roleProfile)
                _ = try await ensureTransport(for: session.nativeID, cwd: record.cwd, permissions: intent,
                                              userChromeGrant: request.userChromeGrant, mailGrant: request.mailGrant,
                                              memoryGrant: request.kind == .scheduled ? nil : request.memoryGrant,
                                              chatDirectory: request.chatDirectory, projectServers: projectServers)
                return .success(session)
            } catch { return .failed(.init(delivery: .notSent, diagnostic: error.localizedDescription)) }
        }
        let epoch = context
        let folder = Self.inboxFolderName(for: nil, agent: profile.agent.rawValue)
        let decision = planBoundary(project: request.projectPath, permissions: intent, inboxFolder: folder)
        if decision.launch == nil, intent.profile.map(Self.requiresBoundary) == true {
            return .failed(.init(delivery: .notSent, diagnostic: Self.boundaryRequiredError(decision.fallback, productName: profile.productName)))
        }
        var startedWorker: (connection: ACPConnection, reader: Task<Void, Never>)?
        do {
            guard request.browserProfile == nil || browserResources != nil else { throw BrowserProfileError.scope }
            let roleProfile: AgentPermissionProfile? = if case .profile(let p, _) = intent { p } else { nil }
            let profiles = BrowserProfileStore(root: browserRoot)
            let browserGrant: BrowserProfileGrant?
            if let browserResources, roleProfile?.effective.browser != .off {
                browserGrant = try profiles.prepareNew(project: request.projectPath, connection: profile.connection, selection: request.browserProfile) { environment in
                    try BrowserProfileControl.verifyClosed(environment: environment, runtime: browserResources.appendingPathComponent("BrowserRuntime"))
                }
            } else {
                browserGrant = nil
            }
            let servers = sessionServers(permissions: intent, scheduled: request.kind == .scheduled,
                                         browserGrant: browserGrant, userChromeGrant: request.userChromeGrant,
                                         mailGrant: request.mailGrant, memoryGrant: request.memoryGrant,
                                         chatDirectory: request.chatDirectory)
            let projectServers = Self.projectMCPServers(projectPath: request.projectPath, permissions: roleProfile)
            let target: ACPConnection
            if let launch = decision.launch {
                let started = try await startBoundaryWorker(launch)
                startedWorker = started
                target = started.connection
            } else {
                target = primary
            }
            let mcp = try Self.mcpServers(servers: servers, projectServers: projectServers, plan: decision.launch?.plan)
            let promptContext = Self.promptContext(boundary: decision.launch != nil,
                                                   shellEnabled: roleProfile.map { $0.effective.shell == .on } ?? true,
                                                   readOnly: roleProfile?.effective.filesystem == .readOnly,
                                                   scratchFolder: Self.validatedScratchFolder(roleProfile?.effective.scratch),
                                                   scheduled: request.kind == .scheduled,
                                                   servers: servers, mailGrant: request.mailGrant,
                                                   sshTargets: decision.launch?.plan.activeSSHTargets ?? [])
            let (systemPrompt, meta) = sessionSystemPromptMeta(promptContext)
            let raw = try await target.request("session/new", params: ACPCodec.encode(ACPSessionRequest(cwd: request.projectPath, mcpServers: mcp, meta: meta)),
                                               timeout: profile.sessionTimeout)
            let response = try ACPCodec.decode(ACPNewSessionResponse.self, from: raw)
            guard self.transport === primary, context == epoch else {
                if let startedWorker { startedWorker.reader.cancel(); await startedWorker.connection.stop() }
                return .rejected(.staleContext)
            }
            if let browserGrant { try profiles.acknowledge(browserGrant, session: reference(response.sessionId)) }
            let record = ACPSessionRecord(id: response.sessionId, cwd: request.projectPath,
                                          systemPromptDigest: systemPrompt.map { SummarySource.hash(Data($0.utf8)) })
            records[record.id] = record
            if let options = ACPConfigOption.session(raw) { setOptions(options, session: record.id) }
            try ACPSessionStore(home: home).save(records[record.id] ?? record)
            if let startedWorker, let launch = decision.launch, let roleProfile {
                let scope = BoundaryScope(project: request.projectPath, permissions: roleProfile, authority: launch.plan.authority, inboxFolder: folder,
                                          browserAttached: browserResources != nil && roleProfile.effective.browser != .off,
                                          userChromeGrant: userChromeEnabled && roleProfile.effective.browser == .appAndUserChrome ? request.userChromeGrant : nil,
                                          mailGrant: roleProfile.effective.connectors != .off ? request.mailGrant : nil,
                                          memoryGrant: request.kind == .scheduled ? nil : request.memoryGrant,
                                          chatDirectory: request.chatDirectory,
                                          projectServers: projectServers)
                bindWorker(startedWorker, session: record.id, scope: scope, plan: launch.plan, inbox: launch.settingsInbox)
                preparedBoundaries[record.id] = PreparedBoundary(
                    project: request.projectPath, permissions: intent, userChromeGrant: request.userChromeGrant,
                    mailGrant: request.mailGrant, memoryGrant: request.kind == .scheduled ? nil : request.memoryGrant,
                    chatDirectory: request.chatDirectory, projectServers: projectServers,
                    hasMissingFolders: !launch.plan.missingFolders.isEmpty, preparedAt: Date())
                if launch.settingsInbox != nil { SettingsProposalInbox.recordAuthor(folder: folder, session: record.id) }
                noteFallback(nil, session: record.id)
                if let text = launch.plan.foldersNotice() { sink.yield(.init(session: reference(record.id), payload: .warning(text))) }
                if let text = launch.plan.sshNotice() { sink.yield(.init(session: reference(record.id), payload: .warning(text))) }
            } else {
                noteFallback(decision.fallback, session: record.id)
            }
            live.insert(record.id)
            sessionMCP[record.id] = servers
            sessionProjectMCP[record.id] = projectServers
            sessionSystemPrompt[record.id] = systemPrompt
            if !authenticated { await setAuthenticated(true, rotate: false) }
            return .success(reference(record.id))
        } catch let error as ACPTransportError {
            if let startedWorker { startedWorker.reader.cancel(); await startedWorker.connection.stop() }
            if let inbox = decision.launch?.settingsInbox { SettingsProposalInbox.removeEmptyFolder(inbox) }
            return await sessionFailure(error)
        } catch {
            if let startedWorker { startedWorker.reader.cancel(); await startedWorker.connection.stop() }
            if let inbox = decision.launch?.settingsInbox { SettingsProposalInbox.removeEmptyFolder(inbox) }
            return failure(error)
        }
    }

    public func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> {
        if let rejection = validate(request) { return .rejected(rejection) }
        guard consumed.insert(request.id).inserted else { return .rejected(.unknownRequest) }
        let session: AgentSessionReference
        if let existing = request.session { session = existing } else {
            switch await prepare(request) {
            case .success(let value): session = value
            case .rejected(let reason): return .rejected(reason)
            case .unavailable: return .unavailable
            case .failed(let failure): return .failed(failure)
            }
        }
        let id = session.nativeID
        guard session.connection == profile.connection, turns[id] == nil, busy.insert(id).inserted else { return .rejected(.invalidInput) }
        defer { busy.remove(id) }
        guard let primary = transport, let home else { return .unavailable }
        let intent = running(request.permissions)
        let store = ACPSessionStore(home: home)
        var delivered = false
        do {
            var record = try load(id)
            guard record.cwd == request.projectPath else { return .rejected(.invalidInput) }
            if let stale = record.active {
                // A turn from an earlier process: its outcome is unknown and it is never resent.
                record.turns.append(AgentHistoryTurn(id: stale, items: record.current, startedAt: nil, completedAt: nil, duration: nil))
                record.active = nil; record.current = []
                records[id] = record; try store.save(record)
            }
            let roleProfile: AgentPermissionProfile? = if case .profile(let p, _) = intent { p } else { nil }
            let projectServers = Self.projectMCPServers(projectPath: record.cwd, permissions: roleProfile)
            let active = try await ensureTransport(for: id, cwd: record.cwd, permissions: intent,
                                                   userChromeGrant: request.userChromeGrant, mailGrant: request.mailGrant,
                                                   memoryGrant: request.kind == .scheduled ? nil : request.memoryGrant,
                                                   chatDirectory: request.chatDirectory, projectServers: projectServers,
                                                   allowPrepared: true)
            let profiles = BrowserProfileStore(root: browserRoot)
            let browserGrant: BrowserProfileGrant? = if browserResources != nil, roleProfile?.effective.browser != .off {
                try profiles.prepare(session: reference(id), project: record.cwd)
            } else { nil }
            let servers = sessionServers(permissions: intent, scheduled: request.kind == .scheduled,
                                         browserGrant: browserGrant, userChromeGrant: request.userChromeGrant,
                                         mailGrant: request.mailGrant, memoryGrant: request.memoryGrant,
                                         chatDirectory: request.chatDirectory)
            let promptContext = Self.promptContext(boundary: workers[id] != nil,
                                                   shellEnabled: roleProfile.map { $0.effective.shell == .on } ?? true,
                                                   readOnly: roleProfile?.effective.filesystem == .readOnly,
                                                   scratchFolder: Self.validatedScratchFolder(roleProfile?.effective.scratch),
                                                   scheduled: request.kind == .scheduled,
                                                   servers: servers, mailGrant: request.mailGrant,
                                                   sshTargets: workers[id]?.plan.activeSSHTargets ?? [])
            let (systemPrompt, meta) = sessionSystemPromptMeta(promptContext)
            if live.contains(id), sessionMCP[id] != servers || sessionProjectMCP[id] != projectServers || sessionSystemPrompt[id] != systemPrompt { live.remove(id) }
            try await attach(id, cwd: record.cwd, transport: active, servers: servers, projectServers: projectServers,
                             plan: workers[id]?.plan, systemPrompt: systemPrompt, meta: meta)
            if let browserGrant { try profiles.acknowledge(browserGrant, session: reference(id)) }
            try await configure(id, model: request.model, transport: active)
            guard self.transport === primary, (workers[id]?.connection ?? primary) === active,
                  context == request.model.context, turns[id] == nil else { return .rejected(.staleContext) }
            let currentDigest = systemPrompt.map { SummarySource.hash(Data($0.utf8)) }
            let needsPromptInstructions = systemPrompt != nil && record.systemPromptDigest != currentDigest
            let turn = request.id.uuidString
            let prompt = ACPTurn.userItem(turn: turn, text: request.prompt)
            record = records[id] ?? record
            record.active = turn; record.current = [prompt]
            if needsPromptInstructions { record.systemPromptDigest = currentDigest }
            records[id] = record
            try store.save(record) // Durable uncertain claim, including the prompt, before a byte of the turn is sent.
            if let profile = intent.profile { sessionProfiles[id] = profile } else { sessionProfiles[id] = nil }
            turns[id] = ACPTurn(id: turn, cwd: record.cwd, prompt: prompt, attended: attended(request, permissions: intent),
                                interactive: request.kind == .interactive)
            prepareTranscriptReader(session: id, home: home)
            generatedImageBaselines[id] = Set(generatedImages(sessionID: id).map(\.url.lastPathComponent))
            let handle = AgentExecutionHandle(context: request.model.context, requestID: request.id, session: session, turnID: turn)
            handles[id] = handle
            sink.yield(.init(session: session, payload: .started(turn: turn)))
            sink.yield(.init(session: session, payload: .item(prompt)))
            // Session state reported before the app knew the chat (right after `session/new` or a load).
            if let list = commands[id] { sink.yield(.init(session: session, payload: .commands(list))) }
            if let options = records[id]?.configOptions { sink.yield(.init(session: session, payload: .configOptions(options.compactMap(\.contract)))) }
            if let title = records[id]?.title, !title.isEmpty { sink.yield(.init(session: session, payload: .sessionTitle(title))) }
            delivered = true
            var promptBlocks: [ACPContentBlock] = [.text(request.prompt)]
            if needsPromptInstructions, let systemPrompt {
                promptBlocks.append(.text(Self.resumedInstructionsBlock(systemPrompt)))
            }
            if profile.agent == AntigravityProfile.agent {
                let prepared = modelContextCache.prepare(session: id, model: request.model.model, provider: .antigravity,
                                                         useSubagents: request.useSubagents, skipVerifyBuild: request.skipVerifyBuild,
                                                         codingWorkerTarget: request.codingWorkerTarget,
                                                         visualRoutingGuidance: request.visualRoutingGuidance)
                if let contextBlock = prepared.block {
                    promptBlocks.append(.text(contextBlock))
                }
            }
            let params = try ACPCodec.encode(ACPPromptRequest(sessionId: id, prompt: promptBlocks))
            // A turn has no deadline; a cancelled one that does not answer is closed by `cancel`. The response comes as an
            // ordered event, so every update the agent sent for the turn is applied before it completes.
            let requestID = try await active.dispatch("session/prompt", params: params, timeout: nil, ordered: true)
            let key = RequestKey(connection: ObjectIdentifier(active), id: requestID)
            if let early = unclaimed.removeValue(forKey: key), (workers[id]?.connection ?? self.transport) === active {
                await completed(id, turn: turn, result: early.mapError { $0 as any Error })
            } else { prompts[key] = (id, turn) }
            return .success(handle)
        } catch {
            modelContextCache.invalidate(id)
            guard delivered else { return await sessionFailure(error) }
            if turns[id] != nil {
                finish(id, outcome: .uncertain, error: L10n.text("Не удалось подтвердить отправку. Проверь историю; повторов не было.",
                                                                 "Delivery could not be confirmed. Review history; nothing was retried."))
            }
            return .failed(.init(delivery: .uncertain, diagnostic: error.localizedDescription))
        }
    }

    static let instructionsOpeningMarker = "<switchboard-instructions>"
    static let instructionsClosingMarker = "</switchboard-instructions>"

    struct SystemPromptContext: Equatable {
        let boundary: Bool
        let shellEnabled: Bool
        let readOnly: Bool
        let scratchFolder: String?
        let scheduled: Bool
        let browserAttached: Bool
        let userChromeAttached: Bool
        let chatDirectory: ChatDirectory.Capabilities?
        let mail: AntigravityToolGuidance.MailCapability?
        let memoryAttached: Bool
        let sshTargets: [AgentPermissionProfile.SSHTarget]

        init(boundary: Bool, shellEnabled: Bool = true, readOnly: Bool = false, scratchFolder: String? = nil,
             scheduled: Bool = false,
             browserAttached: Bool, userChromeAttached: Bool,
             chatDirectory: ChatDirectory.Capabilities? = nil,
             mail: AntigravityToolGuidance.MailCapability? = nil,
             memoryAttached: Bool = false,
             sshTargets: [AgentPermissionProfile.SSHTarget] = []) {
            self.boundary = boundary
            self.shellEnabled = shellEnabled
            self.readOnly = readOnly
            self.scratchFolder = scratchFolder
            self.scheduled = scheduled
            self.browserAttached = browserAttached
            self.userChromeAttached = userChromeAttached
            self.chatDirectory = chatDirectory
            self.mail = mail
            self.memoryAttached = memoryAttached
            self.sshTargets = sshTargets
        }
    }

    static func promptContext(boundary: Bool, shellEnabled: Bool = true, readOnly: Bool = false, scratchFolder: String? = nil,
                              scheduled: Bool = false,
                              servers: [String: ExternalSandboxServer],
                              mailGrant: AgentMailGrant?,
                              sshTargets: [AgentPermissionProfile.SSHTarget] = []) -> SystemPromptContext {
        let chatCaps = servers[ChatDirectory.serverName]
            .map { ChatDirectory.Capabilities.from(serverArguments: $0.arguments) }
            .flatMap { $0.isEmpty ? nil : $0 }
        let mailCap = servers[MailBroker.serverName] != nil
            ? AntigravityToolGuidance.MailCapability(allowWrites: mailGrant?.allowWrites == true)
            : nil
        return SystemPromptContext(boundary: boundary,
                                   shellEnabled: shellEnabled,
                                   readOnly: readOnly,
                                   scratchFolder: scratchFolder,
                                   scheduled: scheduled,
                                   browserAttached: servers[Self.browserServerName] != nil,
                                   userChromeAttached: servers[Self.userChromeServerName] != nil,
                                   chatDirectory: chatCaps,
                                   mail: mailCap,
                                   memoryAttached: servers[SwitchboardMCPServers.memory] != nil,
                                   sshTargets: sshTargets)
    }

    /// App-owned instructions appended via `_meta.antigravity.systemPrompt.append` when the server advertises support.
    /// Includes settings-proposal instructions only under the external boundary, where `$SWITCHBOARD_SETTINGS_PROPOSALS`
    /// points to this chat's writable inbox folder, and MCP tool cheat sheets only for servers actually attached.
    static func systemPromptAppend(_ context: SystemPromptContext) -> String {
        let autonomyContext = AgentAutonomy.Context(
            shellEnabled: context.shellEnabled,
            externalBoundary: context.boundary,
            scheduled: context.scheduled,
            browserAttached: context.browserAttached,
            userChromeAttached: context.userChromeAttached,
            chatDirectory: context.chatDirectory,
            compactToolGuidance: true,
            hostLog: context.chatDirectory?.hostLog ?? false,
            hostRestart: context.chatDirectory?.hostRestart ?? false,
            hasSettingsProposalInbox: context.boundary,
            claudeBoundary: false,
            memoryAttached: context.memoryAttached
        )
        var parts = [AgentAutonomy.instructions(autonomyContext)]
        if let limits = Self.roleLimitsGuidance(readOnly: context.readOnly, scratchFolder: context.scratchFolder, shellEnabled: context.shellEnabled) {
            parts.append(limits)
        }
        if context.boundary { parts.append(SettingsProposalInbox.instructions(shellEnabled: context.shellEnabled)) }
        if context.boundary, let ssh = SSHTargetRule.agentInstructions(targets: context.sshTargets) { parts.append(ssh) }
        if context.boundary, context.shellEnabled { parts.append(AntigravityToolGuidance.antigravityResearchSubagent()) }
        if context.userChromeAttached { parts.append(BrowserGuidance.userChrome(style: .antigravity)) }
        if context.browserAttached { parts.append(BrowserGuidance.antigravityBrowser()) }
        if let chatDirectory = context.chatDirectory,
           let sheet = AntigravityToolGuidance.antigravityChatDirectory(chatDirectory) {
            parts.append(sheet)
        }
        if let mail = context.mail {
            parts.append(AntigravityToolGuidance.antigravityMail(mail))
        }
        if context.memoryAttached { parts.append(AntigravityToolGuidance.antigravityMemory()) }
        return parts.joined(separator: "\n\n")
    }

    /// Delivered once on a resumed turn when `ACPSessionRecord.systemPromptDigest` is missing (pre-existing sessions) or
    /// changed (boundary mode switch or browser attachment change): Antigravity 1.5.26 merges
    /// `_meta.antigravity.systemPrompt.append` into `sessionCustomAgent` on `session/new`, while `session/resume` only
    /// sets `TurnOverlay` and keeps earlier prompt sections.
    static func resumedInstructionsBlock(_ instructions: String) -> String {
        instructionsOpeningMarker + "\n" + instructions + "\n" + instructionsClosingMarker
    }

    private func sessionSystemPromptMeta(_ context: SystemPromptContext) -> (prompt: String?, meta: JSONValue?) {
        guard capabilities.supportsAntigravitySystemPromptAppend else { return (nil, nil) }
        let text = Self.systemPromptAppend(context)
        return (text, ACPSessionRequest.antigravitySystemPromptMeta(text))
    }

    /// Makes a stored session usable in the running process. Never sends work; a failure leaves the session idle.
    private func attach(_ id: String, cwd: String, transport: ACPConnection, servers: [String: ExternalSandboxServer],
                        projectServers: [ACPMCPServer], plan: ExternalSandboxPlan?, systemPrompt: String?, meta: JSONValue?) async throws {
        guard !live.contains(id) else { return }
        modelContextCache.invalidate(id)
        let mcp = try Self.mcpServers(servers: servers, projectServers: projectServers, plan: plan)
        let params = try ACPCodec.encode(ACPSessionRequest(sessionId: id, cwd: cwd, mcpServers: mcp, meta: meta))
        if capabilities.sessionCapabilities.resume != nil {
            let raw = try await transport.request("session/resume", params: params, timeout: profile.sessionTimeout)
            if let options = ACPConfigOption.session(raw) { setOptions(options, session: id) }
        } else if capabilities.loadSession {
            // The agent replays the whole conversation as updates; the app already has it, so they are dropped until quiet.
            replaying[id] = Date()
            defer { replaying[id] = nil }
            let raw = try await transport.request("session/load", params: params, timeout: profile.sessionTimeout)
            if let options = ACPConfigOption.session(raw) { setOptions(options, session: id) }
            let settle = profile.replaySettle
            let seconds = Double(settle.components.seconds) + Double(settle.components.attoseconds) / 1e18
            for _ in 0..<50 {
                try await Task.sleep(for: settle)
                guard let last = lastUpdate[id], Date().timeIntervalSince(last) < seconds else { break }
            }
        } else {
            throw ClientFailure(L10n.text("\(profile.productName) не умеет продолжать сохранённые сессии. Начни новый чат.",
                                          "\(profile.productName) cannot continue saved sessions. Start a new chat."))
        }
        guard (workers[id]?.connection ?? self.transport) === transport else { throw ACPTransportError.closed }
        live.insert(id)
        sessionMCP[id] = servers
        sessionProjectMCP[id] = projectServers
        sessionSystemPrompt[id] = systemPrompt
    }

    /// Selects the requested model and effort through the session's config options before the prompt. An empty model keeps
    /// the agent's default; a model the session does not offer is refused instead of silently ignored. An effort is applied
    /// only when the session has a thought-level option, and refused when that option does not offer it.
    private func configure(_ id: String, model: AgentModelSelection, transport: ACPConnection) async throws {
        for (category, value) in [("model", model.model), ("thought_level", model.effort ?? "")] where !value.isEmpty {
            let option = records[id]?.configOptions?.first(where: { $0.category == category && $0.type == "select" })
            if option == nil, category == "thought_level" { continue }
            guard let option, option.options.contains(where: { $0.value == value }) else { throw RejectedInput() }
            guard option.currentValue.string != value else { continue }
            let raw = try await transport.request("session/set_config_option", params: .object([
                "sessionId": .string(id), "configId": .string(option.id), "value": .string(value)]), timeout: profile.sessionTimeout)
            if let options = ACPConfigOption.list(raw["configOptions"]) { setOptions(options, session: id) }
        }
    }
    private struct RejectedInput: Error {}

    private func completed(_ id: String, turn: String, result: Result<JSONValue, any Error>) async {
        guard turns[id]?.id == turn else { return }
        switch result {
        case .success(let value):
            let reason = value["stopReason"].string ?? ""
            if !ACPStopReason.all.contains(reason) {
                drift.record(profile.agent, version: engine?.version, .missingField, "session/prompt:stopReason=" + reason)
            }
            let stop = ACPStopReason.contract(reason)
            switch reason {
            case ACPStopReason.endTurn:
                if let refusal = turns[id]?.silentRefusal {
                    if let activeTurn = turns[id],
                       activeTurn.interactive,
                       !activeTurn.cancelRequested,
                       refusal.reason != "unattended",
                       activeTurn.refusalCount > activeTurn.lastContinuedRefusalCount,
                       activeTurn.refusalContinuations < Self.maxRefusalContinuations,
                       let active = workers[id]?.connection ?? transport,
                       await active.isRunning {
                        turns[id]?.lastContinuedRefusalCount = activeTurn.refusalCount
                        turns[id]?.refusalContinuations += 1
                        let continuation = Self.refusalContinuationPrompt(refusal)
                        do {
                            let params = try ACPCodec.encode(ACPPromptRequest(sessionId: id, prompt: [.text(continuation)]))
                            let requestID = try await active.dispatch("session/prompt", params: params, timeout: nil, ordered: true)
                            let key = RequestKey(connection: ObjectIdentifier(active), id: requestID)
                            if let early = unclaimed.removeValue(forKey: key), (workers[id]?.connection ?? self.transport) === active {
                                await completed(id, turn: turn, result: early.mapError { $0 as any Error })
                            } else {
                                prompts[key] = (id, turn)
                            }
                            return
                        } catch {
                            finish(id, outcome: .failed, error: Self.refusalNotice(refusal), stopReason: .refusal)
                            return
                        }
                    }
                    finish(id, outcome: .failed, error: Self.refusalNotice(refusal), stopReason: .refusal)
                } else {
                    finish(id, outcome: .completed, error: nil, stopReason: stop)
                }
            case ACPStopReason.cancelled: finish(id, outcome: .cancelled, error: nil, stopReason: stop)
            case ACPStopReason.refusal:
                finish(id, outcome: .failed, error: L10n.text("Агент отказался выполнять запрос.", "The agent refused the request."), stopReason: stop)
            case ACPStopReason.maxTokens:
                finish(id, outcome: .failed, error: L10n.text("Ответ остановлен: достигнут предел токенов.", "The response stopped at the token limit."), stopReason: stop)
            case ACPStopReason.maxTurnRequests:
                finish(id, outcome: .failed, error: L10n.text("Ход остановлен: достигнут предел запросов к модели.", "The turn stopped at the model request limit."),
                       stopReason: stop)
            default: finish(id, outcome: .failed, error: L10n.text("Неизвестная причина остановки хода.", "Unknown reason for the end of the turn."))
            }
        case .failure(let error as ACPTransportError):
            if case .remote(let code, let message) = error {
                if code == -32000 { await setAuthenticated(false, error: signInRequired) }
                finish(id, outcome: .failed, error: code == -32000 ? signInRequired : message)
            } else {
                finish(id, outcome: .uncertain, error: error.localizedDescription)
            }
        case .failure(let error): finish(id, outcome: .uncertain, error: error.localizedDescription)
        }
    }

    private func finish(_ id: String, outcome: AgentExecutionOutcome, error: String?, stopReason: AgentStopReason? = nil) {
        if let activeTurn = turns[id] { pollTranscript(session: id, turnID: activeTurn.id, at: Date(), force: true) }
        if profile.agent == AntigravityProfile.agent {
            if outcome == .completed {
                modelContextCache.complete(id, requireTranscriptConfirmation: true)
            } else {
                modelContextCache.invalidate(id)
            }
        }
        if outcome == .uncertain { stopTranscriptTasks(session: id) }
        if outcome == .cancelled { stopAbandonedCommands(session: id) }
        guard var turn = turns.removeValue(forKey: id) else { return }
        if !hasRunningTranscriptActivity(id) { stopTranscriptWatcher(session: id) }
        handles[id] = nil; sessionProfiles[id] = nil; finishedTurns.insert(turn.id)
        let session = reference(id)
        for payload in turn.close(outcome: outcome) { sink.yield(.init(session: session, payload: payload)) }
        if let baseline = generatedImageBaselines.removeValue(forKey: id) {
            let existing = Set(turn.items.map(\.id))
            for image in generatedImages(sessionID: id) where !baseline.contains(image.url.lastPathComponent) {
                let item = Self.generatedImageItem(image.url, turn: turn.id)
                guard !existing.contains(item.id) else { continue }
                turn.recordHistoryItem(item)
                sink.yield(.init(session: session, payload: .item(item)))
            }
        }
        for (token, value) in permissions where value.session == id {
            permissions[token] = nil; sink.yield(.init(session: session, payload: .resolved(token)))
        }
        for (token, value) in elicitations where value.session == id {
            elicitations[token] = nil; sink.yield(.init(session: session, payload: .resolved(token)))
        }
        let now = Date()
        let history = AgentHistoryTurn(id: turn.id, items: turn.items, startedAt: turn.startedAt, completedAt: now,
                                       duration: now.timeIntervalSince(turn.startedAt), isComplete: outcome == .completed)
        if var record = records[id] {
            record.turns.append(history); record.active = nil; record.current = []
            records[id] = record
            if let home {
                do { try ACPSessionStore(home: home).save(record) }
                catch { sink.yield(.init(session: session, payload: .diagnostic(error.localizedDescription))) }
            }
        }
        sink.yield(.init(session: session, payload: .status(turn: turn.id, text: nil)))
        // Repeated at the end too: a list that arrived during the turn's start may have preceded the app's chat.
        if let list = commands[id] { sink.yield(.init(session: session, payload: .commands(list))) }
        sink.yield(.init(session: session, payload: .completed(.init(id: turn.id, status: outcome, hasError: outcome != .completed && outcome != .cancelled,
                                                                    error: error, history: history, stopReason: stopReason))))
        if workers[id] != nil {
            Task { [weak self] in await self?.parkWorkerIfIdle(id) }
        }
    }

    public func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> {
        guard let session = execution.session, session.connection == profile.connection else { return .rejected(.unknownRequest) }
        let id = session.nativeID
        guard let turn = turns[id], turn.id == execution.turnID else {
            return execution.turnID.map(finishedTurns.contains) == true ? .success(.alreadyFinished) : .rejected(.unknownRequest)
        }
        guard let activeHandle = handles[id], activeHandle.context == execution.context, activeHandle.session == session, activeHandle.turnID == turn.id else {
            return .rejected(.unknownRequest)
        }
        guard let active = workers[id]?.connection ?? transport else { return .success(.uncertain) }
        if turn.cancelRequested { return .success(.requested) }
        turns[id]?.cancelRequested = true
        modelContextCache.invalidate(id)
        // Pending prompts of the turn are answered `cancelled`, as the protocol requires.
        for (token, value) in permissions where value.session == id {
            permissions[token] = nil
            try? await value.connection.respond(id: value.request, result: ACPPermissionOutcome.cancelled)
            sink.yield(.init(session: session, payload: .resolved(token)))
        }
        for (token, value) in elicitations where value.session == id {
            elicitations[token] = nil
            try? await value.connection.respond(id: value.request, result: ACPElicitation.cancelled)
            sink.yield(.init(session: session, payload: .resolved(token)))
        }
        do { try await active.notify("session/cancel", params: .object(["sessionId": .string(id)])) }
        catch { return .success(.uncertain) }
        let grace = profile.cancelGrace, turnID = turn.id
        Task { [weak self] in
            try? await Task.sleep(for: grace)
            await self?.cancelExpired(id, turn: turnID, transport: active)
        }
        return .success(.requested)
    }

    public func stopTasks(_ task: String?, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        guard context == self.context else { return .rejected(.staleContext) }
        guard session.connection == profile.connection else { return .rejected(.unknownRequest) }
        guard transport != nil else { return .unavailable }
        let id = session.nativeID
        guard turns[id] == nil && !busy.contains(id) else {
            return .failed(.init(delivery: .notSent, diagnostic: L10n.text(
                "Сначала останови текущий ход агента.",
                "Stop the agent's current turn first.")))
        }
        if workers[id] != nil {
            await stopWorker(id)
            return .success(())
        }
        guard !hasRunningTranscriptActivity(id) else {
            return .failed(.init(delivery: .notSent, diagnostic: L10n.text(
                "Остановка фоновых задач для \(profile.productName) доступна только в изолированном режиме чата.",
                "Stopping background tasks in \(profile.productName) is only available for isolated chat workers.")))
        }
        return .success(())
    }

    /// The agent did not end a cancelled turn in time: its state is ambiguous, so its process is stopped.
    private func cancelExpired(_ id: String, turn: String, transport: ACPConnection) async {
        guard turns[id]?.id == turn else { return }
        if workers[id]?.connection === transport {
            await stopWorker(id)
            finish(id, outcome: .uncertain, error: L10n.text("Процесс чата не остановил ход вовремя и был завершён. Проверь историю; повторов не было.",
                                                             "The chat process did not end the cancelled turn in time and was stopped. Review history; nothing was retried."))
            return
        }
        guard self.transport === transport else { return }
        await stop(transport)
        sink.yield(.init(session: nil, payload: .disconnected))
    }

    public func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> {
        if let pending = elicitations[id] {
            guard reference(pending.session) == session, context == self.context else { return .rejected(.unknownRequest) }
            guard await pending.connection.isRunning else { return .unavailable }
            guard let result = pending.elicitation.encode(response) else { return .rejected(.invalidResponse) }
            elicitations[id] = nil
            sink.yield(.init(session: session, payload: .resolved(id)))
            let decision: AgentCapabilityRecord.Decision = if case .deny = response { .denied } else { .answered }
            record(AgentCapabilityRecord(tool: "elicitation", capability: .question,
                                         target: ActivityDetail.oneLine(pending.elicitation.message, limit: 200),
                                         decision: decision, turn: pending.turn, source: "elicitation/create",
                                         reason: decision == .denied ? "userDenied" : "userAnswered"), session: pending.session)
            do { try await pending.connection.respond(id: pending.request, result: result); return .success(()) }
            catch { return .failed(.init(delivery: .uncertain, diagnostic: error.localizedDescription)) }
        }
        guard let pending = permissions[id], reference(pending.session) == session, context == self.context else { return .rejected(.unknownRequest) }
        guard await pending.connection.isRunning else { return .unavailable }
        let result: JSONValue, decision: AgentCapabilityRecord.Decision
        switch response {
        case .allowOnce:
            guard let option = pending.options.first(where: { $0.kind == "allow_once" }) else { return .rejected(.invalidResponse) }
            result = ACPPermissionOutcome.selected(option.optionId); decision = .allowed
        case .deny: result = Self.reject(pending.options); decision = .denied
        // ACP has no turn-scoped grant, and `allow_always` would outlive the role inside the agent.
        case .allowTurn, .allowChat, .answers, .completed: return .rejected(.invalidResponse)
        }
        permissions[id] = nil
        sink.yield(.init(session: session, payload: .resolved(id)))
        mark(pending.call, decision == .allowed ? .inProgress : .rejected, session: pending.session)
        if let tool = pending.tool, let cwd = records[pending.session]?.cwd {
            record(ACPTurn.capability(tool, cwd: cwd, decision: decision, turn: pending.turn), session: pending.session)
        }
        do { try await pending.connection.respond(id: pending.request, result: result); return .success(()) }
        catch { return .failed(.init(delivery: .uncertain, diagnostic: error.localizedDescription)) }
    }

    public func rejectInteraction(_ id: UUID) async {
        if let pending = elicitations[id] {
            _ = await answer(id, session: reference(pending.session), context: context, response: .deny)
            return
        }
        guard let pending = permissions[id] else { return }
        _ = await answer(id, session: reference(pending.session), context: context, response: .deny)
    }

    // MARK: history

    private func reference(_ id: String) -> AgentSessionReference { .init(connection: profile.connection, nativeID: id) }

    private func load(_ id: String) throws -> ACPSessionRecord {
        if let record = records[id] { return record }
        guard let home else { throw ConversationIdentity.unavailable }
        let record = try ACPSessionStore(home: home).load(id)
        records[id] = record
        return record
    }
    /// Reads a record for history or the summary source. One decoded only for this call is dropped again: chat open and
    /// the connect-time backfill read every chat's history, and keeping each one held its whole history in memory. A
    /// resident record (a live session, a turn, or one a send loaded) stays; nothing changes it within this call.
    private func peek(_ id: String) throws -> ACPSessionRecord {
        let resident = records[id] != nil
        let record = try load(id)
        if !resident { records[id] = nil }
        return record
    }
    /// Test seam: session records held in memory.
    var residentRecordCount: Int { records.count }

    private func checked(_ session: AgentSessionReference, context: AgentContext) -> Bool {
        session.connection == profile.connection && context == self.context && home != nil
    }

    public func taskOutput(_ task: String, session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentTaskOutput> {
        guard context == self.context, session.connection == profile.connection, let home,
              let resolve = profile.nativeTranscript, let transcript = resolve(home, session.nativeID),
              let output = AntigravityTranscriptReader.readTaskOutput(sessionTranscript: transcript, taskID: task) else {
            return .rejected(.unknownRequest)
        }
        return .success(output)
    }

    public func history(_ session: AgentSessionReference, context: AgentContext) -> AgentResult<[AgentHistoryTurn]> {
        guard checked(session, context: context) else { return .rejected(.wrongConnection) }
        do {
            let record = try peek(session.nativeID)
            let current = turns[session.nativeID]?.items ?? record.current
            let completed = attachGeneratedImages(to: record.turns, sessionID: session.nativeID)
            return .success(completed + (record.active.map { [AgentHistoryTurn(id: $0, items: current, startedAt: nil, completedAt: nil, duration: nil)] } ?? []))
        } catch { return .failed(.init(delivery: .notSent, diagnostic: error.localizedDescription)) }
    }

    public func probeRunningTurn(_ turnID: String, session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentTurnWatchdogProbe> {
        guard checked(session, context: context), let home else { return .rejected(.wrongConnection) }
        let id = session.nativeID
        if let connection = workers[id]?.connection ?? transport, await connection.isRunning,
           turns[id]?.id == turnID, prompts.values.contains(where: { $0.session == id && $0.turn == turnID }) {
            return .success(.init(processState: .alive))
        }
        let active = turns[id].flatMap { $0.id == turnID ? $0 : nil }
        let record = try? peek(id), stored = record?.turns.last { $0.id == turnID }
        let items = active?.items ?? stored?.items ?? (record?.active == turnID ? record?.current : nil) ?? []
        var reply = AgentTurnWatchdogProbe.finalReply(in: items)
        // Without the turn's start the native reply could belong to an earlier turn.
        if reply == nil, let started = active?.startedAt ?? stored?.timing(fallback: nil)?.startedAt,
           let transcript = profile.nativeTranscript?(home, id) {
            reply = AntigravityTranscriptReader.finalAssistantReply(at: transcript, since: started)
        }
        return .success(.init(processState: .gone, finalAssistantReply: reply))
    }

    public func summarySource(_ session: AgentSessionReference, context: AgentContext) -> AgentResult<AgentSummarySource> {
        guard checked(session, context: context) else { return .rejected(.wrongConnection) }
        do {
            let record = try peek(session.nativeID)
            guard record.active == nil, turns[session.nativeID] == nil else {
                throw ClientFailure(L10n.text("История содержит незавершённый запрос", "History contains an active turn"))
            }
            return .success(try AgentSummarySource.from(turns: record.turns))
        } catch { return .failed(.init(delivery: .notSent, diagnostic: error.localizedDescription)) }
    }

    func generatedImages(sessionID: String) -> [(url: URL, modified: Date)] {
        guard let home, let resolve = profile.generatedImagesDirectory,
              let folder = resolve(home, sessionID) else { return [] }
        return GeneratedImageScanner.scan(directory: folder)
    }

    static func generatedImageItem(_ url: URL, turn: String?) -> TranscriptItem {
        GeneratedImageScanner.item(for: url, turn: turn)
    }

    func attachGeneratedImages(to turns: [AgentHistoryTurn], sessionID: String) -> [AgentHistoryTurn] {
        GeneratedImageScanner.attach(images: generatedImages(sessionID: sessionID), to: turns)
    }

    /// Rewrites `switchboard-sessions/<sha256>.json` with the tool bodies of its turns reduced (`ActivityRetention.reduce`).
    /// Refused while the session has a live worker, an active turn, or pending work; returns nil when already reduced.
    public func reduceHistory(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentHistoryReduction?> {
        guard checked(session, context: context), let home else { return .rejected(.wrongConnection) }
        let id = session.nativeID
        guard turns[id] == nil, !busy.contains(id), workers[id] == nil, records[id]?.active == nil else {
            return .failed(.init(delivery: .notSent, diagnostic: L10n.text("Чат ещё работает; история не сокращена", "The chat is still working; history was not reduced")))
        }
        do {
            let store = ACPSessionStore(home: home)
            let path = try store.file(id)
            let before = try Data(contentsOf: path)
            var value = try JSONDecoder().decode(ACPSessionRecord.self, from: before)
            guard value.version == 1, value.id == id, value.active == nil else { throw ConversationIdentity.invalidStorage }
            guard !ActivityRetention.isReduced(value.turns.flatMap(\.items)) else { return .success(nil) }
            value.turns = ActivityRetention.reduce(value.turns)
            let after = try JSONEncoder().encode(value)
            try after.write(to: path, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
            records.removeValue(forKey: id)
            return .success(.init(bytesBefore: before.count, bytesAfter: after.count))
        } catch {
            return failure(error)
        }
    }

    /// Titles and archive state belong to the app; the agent keeps its own session files in its isolated home.
    public func rename(_ session: AgentSessionReference, title: String, context: AgentContext) -> AgentResult<Void> {
        checked(session, context: context) ? .success(()) : .rejected(.wrongConnection)
    }
    public func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        guard checked(session, context: context) else { return .rejected(.wrongConnection) }
        if archived, isWorkerIdle(session.nativeID) {
            await stopWorker(session.nativeID)
            stopTranscriptWatcher(session: session.nativeID)
            records[session.nativeID] = nil
            transcriptReaders[session.nativeID] = nil
            modelContextCache.invalidate(session.nativeID)
        }
        return .success(())
    }
    /// Points an idle session at a moved project folder. Its worker runs in the old folder, so it is stopped; the next
    /// turn attaches the session again with the new folder.
    public func relocate(_ session: AgentSessionReference, to directory: String, context: AgentContext) async -> AgentResult<Void> {
        let id = session.nativeID
        guard checked(session, context: context), let home else { return .rejected(.wrongConnection) }
        // Held while the worker stops, so a turn cannot start in the old folder meanwhile.
        guard turns[id] == nil, busy.insert(id).inserted else { return .rejected(.invalidInput) }
        defer { busy.remove(id) }
        do {
            let resident = records[id] != nil
            var record = try peek(id)
            guard record.active == nil else { return .rejected(.invalidInput) }
            guard record.cwd != directory else { return .success(()) }
            await stopWorker(id)
            live.remove(id)
            preparedBoundaries[id] = nil
            sessionMCP[id] = nil
            sessionProjectMCP[id] = nil
            sessionSystemPrompt[id] = nil
            modelContextCache.invalidate(id)
            record.cwd = directory
            try ACPSessionStore(home: home).save(record)
            records[id] = resident ? record : nil
            return .success(())
        } catch { return failure(error) }
    }
    /// Hides the chat only: the app's record and the agent's own files stay.
    public func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> {
        let id = session.nativeID
        guard checked(session, context: context), turns[id] == nil, !busy.contains(id) else { return .rejected(.wrongConnection) }
        await stopWorker(id)
        stopTranscriptWatcher(session: id)
        records[id] = nil
        transcriptReaders[id] = nil
        modelContextCache.invalidate(id)
        sink.yield(.init(session: session, payload: .background(tasks: 0)))
        sink.yield(.init(session: session, payload: .subagents([])))
        sink.yield(.init(session: session, payload: .backgroundTasks([])))
        return .success(())
    }

    public func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                         willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> {
        let purpose: ACPGenerationRunner.Purpose
        switch request.recipe {
        case .turnProgressV1: purpose = .turnProgress
        case .planReviewV1: purpose = .planReview
        case .autonomyIncidentTriageV1: purpose = .autonomyIncidentTriage
        case .autonomyFixEvaluateV1: purpose = .autonomyFixEvaluate
        case .autonomyBacklogGroomV1: purpose = .autonomyBacklogGroom
        case .coordinatorWakeupTriageV1: purpose = .coordinatorWakeupTriage
        case .coordinatorTakeoverTriageV1: purpose = .coordinatorTakeoverTriage
        case .assistantInvestigatorV1: purpose = .assistantInvestigator
        default: return .rejected(.unsupported(.isolatedGeneration))
        }
        guard case .success(let desc) = descriptor() else { return .unavailable }
        if let reason = desc.validate(request) { return .rejected(reason) }
        guard authenticated, let home, let executable else { return .unavailable }
        guard environment.home.standardizedFileURL == home.standardizedFileURL,
              environment.executable.map({ $0.standardizedFileURL == executable.standardizedFileURL }) ?? true else {
            return .rejected(.wrongConnection)
        }
        guard !cancelledGenerations.contains(request.id), consumed.insert(request.id).inserted else {
            return .rejected(.unknownRequest)
        }
        let epoch = request.model.context
        let language = AppLanguage(rawValue: request.language) ?? .english
        let resources = [.planReview, .assistantInvestigator].contains(purpose) ? environment.resources ?? self.resources : self.resources
        var review: ACPGenerationRunner.ReadOnlyReview?
        if purpose == .planReview, let access = environment.readOnlyProject, profile.supportsExternalBoundary, let boundaryHelper {
            switch ACPGenerationRunner.ReadOnlyReview.plan(access, home: home, executable: executable, resources: resources, helper: boundaryHelper) {
            case .success(let planned): review = planned
            case .failure(let reason):
                ExternalSandboxLog.logger.notice("\(self.profile.productName, privacy: .public) plan review runs without tools: \(reason.description(language: .english), privacy: .public)")
            }
        }
        var investigationInstructions = "", investigationMaxOutputBytes = purpose.maxOutputBytes
        if purpose == .assistantInvestigator {
            guard let access = environment.assistantInvestigation, let schema = access.validatedOutputSchema() else { return .rejected(.invalidInput) }
            guard profile.supportsExternalBoundary, let boundaryHelper else { return .rejected(.unsupported(.planReview)) }
            switch ACPGenerationRunner.ReadOnlyReview.plan(access, home: home, executable: executable, resources: resources, helper: boundaryHelper) {
            case .success(let planned): review = planned
            case .failure(let reason):
                return .failed(.init(delivery: .notSent, diagnostic: AgentAssistantInvestigationAccess.boundaryRequiredMessage(reason.description())))
            }
            // ACP has no structured output parameter.
            investigationInstructions = access.instructions(language: language)
                + "\nAnswer with one JSON object that matches this JSON Schema, without other text:\n" + schema.display
            investigationMaxOutputBytes = access.maxOutputBytes
        }
        let instructions: String, defaultEffort: String
        switch purpose {
        case .assistantInvestigator: (instructions, defaultEffort) = (investigationInstructions, AntigravityProfile.defaultEffort)
        case .turnProgress: (instructions, defaultEffort) = (TurnProgress.instructions(language: language), AntigravityProfile.progressSummaryEffort)
        case .planReview: (instructions, defaultEffort) = (PlanReview.plainTextInstructions(language: language, readOnlyTools: review != nil), "high")
        case .autonomyIncidentTriage: (instructions, defaultEffort) = (AutonomyIncidentTriage.instructions(language: language), AntigravityProfile.defaultEffort)
        case .autonomyFixEvaluate: (instructions, defaultEffort) = (AutonomyFixEvaluator.instructions(for: request.historicalInput, language: language), AntigravityProfile.defaultEffort)
        case .autonomyBacklogGroom: (instructions, defaultEffort) = (AutonomyBacklogGroomer.instructions(language: language), AntigravityProfile.defaultEffort)
        case .coordinatorWakeupTriage: (instructions, defaultEffort) = (CoordinatorWakeupTriage.instructions(language: language), "low")
        case .coordinatorTakeoverTriage: (instructions, defaultEffort) = (CoordinatorTakeoverTriage.instructions(language: language), "low")
        }
        let id = request.id
        let check: @Sendable () async throws -> Void = { [weak self] in
            guard let self else { throw CancellationError() }
            try await self.checkGeneration(id, context: epoch)
            try await willStart()
            try await self.checkGeneration(id, context: epoch)
        }
        let runner = purpose.isOneShot ? ACPGenerationRunner(purpose: purpose, profile: profile, clientInfo: clientInfo) : generationRunner
        if purpose.isOneShot { oneShotRunners[id] = runner }
        defer {
            if purpose.isOneShot {
                oneShotRunners[id] = nil
                Task { await runner.stop() }
            }
        }
        do {
            // Fail closed to one-shot when source is nil.
            let effectiveScopeKey = request.source != nil ? request.scopeKey : nil
            let text = try await runner.generate(
                id: id, input: request.historicalInput, instructions: instructions,
                model: request.model.model, effort: request.model.effort ?? defaultEffort,
                home: home, executable: executable, workspace: environment.workspace,
                resources: resources, boundaryHelper: boundaryHelper, scopeKey: effectiveScopeKey, review: review, willStart: check
            )
            guard context == epoch else {
                return .failed(.init(delivery: .confirmed, diagnostic:
                    L10n.text("Аккаунт изменился во время \(purpose.ru.genitive).", "The account changed during the \(purpose.en.inline).")))
            }
            switch purpose {
            case .turnProgress: return .success(.turnProgress(text))
            case .planReview: return .success(.planReview(try PlanReview.validatedFindings(text)))
            case .autonomyIncidentTriage: return .success(.autonomyIncidentTriage(try ACPGenerationRunner.diagnosis(text), usage: nil))
            case .autonomyFixEvaluate: return .success(.autonomyFixEvaluate(try ACPGenerationRunner.evaluation(text), usage: nil))
            case .autonomyBacklogGroom: return .success(.autonomyBacklogGroom(try ACPGenerationRunner.grooming(text), usage: nil))
            case .coordinatorWakeupTriage: return .success(.coordinatorWakeupTriage(try ACPGenerationRunner.wakeupVerdict(text), usage: nil))
            case .coordinatorTakeoverTriage: return .success(.coordinatorTakeoverTriage(try ACPGenerationRunner.takeoverVerdict(text), usage: nil))
            case .assistantInvestigator:
                return .success(.assistantInvestigator(try ACPGenerationRunner.investigation(text, maxOutputBytes: investigationMaxOutputBytes), usage: nil))
            }
        } catch is CancellationError {
            return .failed(.init(delivery: .uncertain, diagnostic:
                L10n.text("Остановлено: \(purpose.ru.name.lowercased()).", "\(purpose.en.name) stopped.")))
        } catch let rejection as ACPGenerationRejection {
            return .rejected(rejection.reason)
        } catch let failure as ACPGenerationFailure {
            return .failed(.init(delivery: failure.delivery, diagnostic: failure.message))
        } catch {
            return failure(error)
        }
    }

    private func checkGeneration(_ id: UUID, context epoch: AgentContext) throws {
        try Task.checkCancellation()
        guard !cancelledGenerations.contains(id), context == epoch, authenticated else { throw CancellationError() }
    }

    public func cancelGeneration(_ id: UUID) async {
        cancelledGenerations.insert(id)
        await (oneShotRunners[id] ?? generationRunner).cancel(id: id)
    }

    public func releaseGenerationScope(_ scopeKey: String) async {
        await generationRunner.releaseScope(scopeKey)
    }

    private func sessionFailure<T>(_ error: any Error) async -> AgentResult<T> {
        if let remote = error as? ACPTransportError, case .remote(-32000, _) = remote {
            await setAuthenticated(false, error: signInRequired)
            return .failed(.init(delivery: remote.delivery, diagnostic: signInRequired))
        }
        return failure(error)
    }

    private func failure<T>(_ error: any Error) -> AgentResult<T> {
        if error is RejectedInput { return .rejected(.invalidInput) }
        if let error = error as? ACPTransportError { return .failed(.init(delivery: error.delivery, diagnostic: error.localizedDescription)) }
        return .failed(.init(delivery: .notSent, diagnostic: error.localizedDescription))
    }
}

extension AgentPermissionSupport {
    /// ACP agents apply their own tool policy; the app answers their permission prompts. Role profiles are accepted when every
    /// prompt can be asked or refused, and the external policy runs with every prompt refused. Without the external boundary
    /// tools the agent runs without asking are not limited, so a restricted role without prompts is refused, with the agent's
    /// own `requirements`, and every rule outside `enforced` is shown as an approximation. The unrestricted role is accepted
    /// and every prompt of it allowed, because nothing is outside it. With `enforcesAuditRoles` (an agent under the external
    /// boundary) an audit role is judged and run as written, so Routine operator is accepted, and the boundary holds file
    /// writes and the shell, so Reader is too (`ACPIntegration.requiresBoundary` refuses it a fallback). Network stays required.
    public static func acpPromptPolicy(_ requirements: Set<AgentRoleRequirement>, enforced: Set<AgentPermissionRule> = [],
                                       enforcesAuditRoles: Bool = false) -> Self {
        Self(roleProfiles: true, externalPolicy: true,
             enforced: enforcesAuditRoles ? enforced.union([.shellOff, .scratchInReadOnly]) : enforced,
             requires: enforcesAuditRoles ? requirements.subtracting([.fileWrites, .shell]) : requirements.union([.prompts]),
             enforcesAuditRoles: enforcesAuditRoles)
    }
}
