import Foundation
import CryptoKit
import AgentContract
import AppCore

/// Native typed driver used by CodexIntegration and protocol diagnostics.
public actor CodexClient {
    let transport: CodexConnection
    public nonisolated let events: AsyncStream<CodexEvent>
    let eventSink: AsyncStream<CodexEvent>.Continuation
    var eventTask: Task<Void, Never>?
    var interactionEpoch = UUID()
    var requestGeneration: UUID?
    var seenRequestIDs = Set<JSONValue>()
    var knownSessions = Set<AgentSessionReference>()
    private var diagnosticScopes: [AgentSessionReference: (project: String, shell: AgentPermissionProfile.Shell, route: RequestRoute, scheduled: Bool, browser: AgentPermissionProfile.Browser, userChromeGrant: AgentUserChromeGrant?, mailGrant: AgentMailGrant?, memoryGrant: AgentMemoryGrant?)] = [:]
    private var chatDirectories: [AgentSessionReference: [String]] = [:]
    /// Matches the configured initial bundle so compaction and resumed-turn delivery use the same guidance.
    private var sessionGuidance: [AgentSessionReference: String] = [:]
    private var diagnosticsResources: URL?
    /// The running app's bundle and executable: `app_log` and `request_app_restart` reach a thread only when the bundle
    /// lies inside its project (`ChatDirectory.hostApplication`). Tests replace it; agents cannot.
    private var hostBundle: (bundle: URL, executable: URL?) = (Bundle.main.bundleURL, Bundle.main.executableURL)
    @_spi(NativeProtocol) public func setHostBundle(_ bundle: URL, executable: URL?) { hostBundle = (bundle, executable) }
    private var browserResources: URL?
    private var userChromeEnabled = false
    private var launch: (executable: URL, home: URL, arguments: [String])?
    /// The external boundary this worker runs under, with the host serving its app-owned MCP servers outside it.
    private var boundary: ExternalSandboxLaunch?
    private var boundaryHost: ExternalSandboxHost?
    var launchInfo: (executable: URL, home: URL)? { launch.map { ($0.executable, $0.home) } }
    var runsUnderExternalBoundary: Bool { boundary != nil }
    var boundaryTemporaryRoot: String? { boundary?.plan.temporary.path }
    /// How a chat under the boundary writes a settings proposal: only there the worker's own inbox folder is writable and in
    /// the environment (`CodexConnection`, `CodexIntegration.boundaryInput`), so the app knows the author and the format has
    /// no `chat`. The native path keeps its file roots (invariant 6), so it gets no text.
    static func settingsProposalInstructions(boundary: Bool, shellEnabled: Bool = true) -> String? {
        boundary ? SettingsProposalInbox.instructions(shellEnabled: shellEnabled) : nil
    }
    var registeredWorkflowDirectories: [URL] { workflowDirectories }
    private var workflowDirectories: [URL] = []
    /// This worker's project skills (`ProjectSkills` link folder) and the set it last registered; a worker serves one
    /// project, so the folder rides along with every `skills/extraRoots/set` of this process only.
    private(set) var projectSkillRoot: URL?
    private var projectSkillSet: [ProjectSkills.Skill] = []
    /// The roots `skills/extraRoots/set` last sent (tests).
    private(set) var registeredSkillRoots: [URL] = []
    private var browserRoot = BrowserConfiguration.directory
    var interactions: [UUID: (pending: CodexPendingInteraction, generation: UUID, token: UUID)] = [:]
    var capabilityItems: [CodexCapabilityItemKey: AgentCapabilityRecord] = [:]
    /// Tool servers the user allowed for the rest of a chat. Memory only: a reset or restart asks again.
    var chatToolGrants = Set<CodexChatToolGrant>()
    var compactions = CodexCompactionMeter()
    var modelContextCache = AgentModelContextCache<AgentSessionReference>()
    var reasoning = CodexReasoningStream()
    var backgroundTerminals: [AgentSessionReference: [CodexBackgroundTerminal]] = [:]
    var terminalWatches: [AgentSessionReference: Task<Void, Never>] = [:]
    var terminalTurns: [AgentSessionReference: String] = [:]
    var subagentTracker = CodexSubagentTracker()
    var subagentHistoryTasks: [String: Task<Void, Never>] = [:]
    var generatedImagesHome: URL?
    var generatedImageBaselines: [AgentSessionReference: Set<String>] = [:]

    public init() {
        let transport = CodexConnection()
        self.transport = transport
        let pair = AsyncStream<CodexEvent>.makeStream(); events = pair.stream; eventSink = pair.continuation
    }

    @_spi(NativeProtocol) public init(transport: CodexConnection) {
        self.transport = transport
        let pair = AsyncStream<CodexEvent>.makeStream(); events = pair.stream; eventSink = pair.continuation
    }

    public func start(executable: URL, home: URL, extraArguments: [String] = [],
                      diagnosticsResources: URL? = nil, browserResources: URL? = nil, browserRoot: URL = BrowserConfiguration.directory,
                      userChromeEnabled: Bool = false, boundary: ExternalSandboxLaunch? = nil) async throws {
        self.launch = (executable, home, extraArguments)
        self.boundary = boundary
        if let boundary {
            // The boundary never starts without its host: an app-owned server the sandbox cannot reach would fail the thread.
            guard let diagnosticsResources else { throw ClientFailure(L10n.text("Компонент SandboxRuntime отсутствует в сборке.", "The SandboxRuntime component is missing from this build.")) }
            try SandboxSharedFiles.write { try boundary.plan.materialize() }
            let host = ExternalSandboxHost(plan: boundary.plan, resources: diagnosticsResources)
            do { try await host.start() } catch { boundary.plan.removeWorkerFolder(); throw error }
            boundaryHost = host
        }
        generatedImagesHome = home.appendingPathComponent("generated_images", isDirectory: true)
        generatedImageBaselines.removeAll()
        diagnosticScopes.removeAll(); chatDirectories.removeAll(); sessionGuidance.removeAll(); modelContextCache.invalidateAll()
        self.diagnosticsResources = diagnosticsResources
        self.browserResources = browserResources
        self.browserRoot = browserRoot
        self.userChromeEnabled = userChromeEnabled
        observeEvents()
        do { try await transport.start(executable: executable, home: home, extraArguments: extraArguments, boundary: boundary) }
        catch { await stopBoundary(); throw error }
        if let boundary {
            ExternalSandboxLog.logger.notice("External boundary active: worker \(boundary.plan.workerID, privacy: .public) project \(boundary.plan.project, privacy: .public) readOnly \(boundary.plan.readOnlyProject, privacy: .public) mediated \(boundary.plan.commands.map(\.name).joined(separator: ","), privacy: .public)")
        }
    }
    private func stopBoundary() async {
        await boundaryHost?.stop(); boundaryHost = nil
        boundary?.plan.removeWorkerFolder()
    }
    /// A cold worker applies thread MCP overrides without changing other chats or the account epoch.
    func isolatedSibling(permissionArguments: [String] = [], boundary: ExternalSandboxLaunch? = nil,
                         projectSkills: (folder: URL, skills: [ProjectSkills.Skill])? = nil) async throws -> CodexClient {
        guard let launch else { throw ClientFailure(L10n.text("Codex не подключён", "Codex is not connected")) }
        let worker = CodexClient(transport: await transport.sibling(preservingAccountRevision: true))
        await worker.setHostBundle(hostBundle.bundle, executable: hostBundle.executable)
        try await worker.start(executable: launch.executable, home: launch.home, extraArguments: launch.arguments + permissionArguments,
                               diagnosticsResources: diagnosticsResources, browserResources: browserResources,
                               browserRoot: browserRoot, userChromeEnabled: userChromeEnabled, boundary: boundary)
        let expectedAgent = await transport.serverUserAgent
        guard await worker.transport.serverUserAgent == expectedAgent else {
            await worker.stop()
            throw ClientFailure(L10n.text("Версия Codex изменилась. Подключи движок заново.", "The Codex version changed. Reconnect the engine."))
        }
        do {
            await worker.setProjectSkills(projectSkills)
            if !workflowDirectories.isEmpty || projectSkills != nil { try await worker.registerWorkflows(at: workflowDirectories) }
        } catch { await worker.stop(); throw error }
        return worker
    }
    private func setProjectSkills(_ value: (folder: URL, skills: [ProjectSkills.Skill])?) {
        projectSkillRoot = value?.folder; projectSkillSet = value?.skills ?? []
    }
    /// Brings this worker's project skills up to date before a turn: a new or removed folder is registered again, a changed
    /// set inside the same folder makes Codex rescan its skills for the project. Nothing is sent when nothing changed.
    func refreshProjectSkills(_ value: (folder: URL, skills: [ProjectSkills.Skill])?, projectPath: String) async throws {
        let skills = value?.skills ?? []
        guard value?.folder != projectSkillRoot || skills != projectSkillSet else { return }
        let rootChanged = value?.folder != projectSkillRoot
        setProjectSkills(value)
        if rootChanged { try await registerWorkflows(at: workflowDirectories) }
        else { _ = try await transport.request("skills/list", params: .object(["cwds": .array([.string(projectPath)]), "forceReload": .bool(true)])) }
    }
    public func stop(waitForExit: Bool = false) async {
        resetInteractions(); sessionGuidance.removeAll(); modelContextCache.invalidateAll()
        if waitForExit { await transport.stopAndWait() } else { await transport.stop() }
        await stopBoundary()
    }
    deinit {
        for task in terminalWatches.values { task.cancel() }
        for task in subagentHistoryTasks.values { task.cancel() }
        eventTask?.cancel(); eventSink.finish()
    }

    public func account() async throws -> CodexAccount {
        let result = try await transport.request("account/read", params: .object(["refreshToken": .bool(false)]))
        return Self.decodeAccount(result)
    }
    nonisolated static func decodeAccount(_ result: JSONValue) -> CodexAccount {
        let account = result["account"]
        let authenticated = account != .null
        let fingerprint = authenticated ? ScheduledAccountIdentity.fingerprint(
            provider: "codex", accountType: account["type"].string ?? "", accountID: account["email"].string) : nil
        return CodexAccount(authenticated: authenticated, plan: account["planType"].string,
                            identityFingerprint: fingerprint)
    }
    public func signInURL() async throws -> URL {
        let result = try await transport.request("account/login/start", params: .object(["type": .string("chatgpt")]))
        guard let text = result["authUrl"].string, let url = URL(string: text),
              url.scheme == "https", let host = url.host,
              host == "chatgpt.com" || host == "auth.openai.com" || host.hasSuffix(".openai.com") else {
            throw ClientFailure(L10n.text("Движок не вернул допустимую ссылку входа", "The engine did not return a valid sign-in link"))
        }
        return url
    }
    public func signOut() async throws { resetInteractions(); modelContextCache.invalidateAll(); _ = try await transport.request("account/logout") }
    public func models() async throws -> [CodexModel] {
        let result = try await transport.request("model/list", params: .object(["limit": .number(100), "includeHidden": .bool(false)]))
        return result["data"].array.compactMap(CodexModel.init)
    }
    public func limits() async throws -> AccountLimits {
        CodexDecoding.accountLimits(response: try await transport.request("account/rateLimits/read"))
    }
    public func registerWorkflows(at directory: URL) async throws { try await registerWorkflows(at: [directory]) }
    func registerWorkflows(at directories: [URL]) async throws {
        let roots = directories + (projectSkillRoot.map { directories.contains($0) ? [] : [$0] } ?? [])
        _ = try await transport.request("skills/extraRoots/set", params: .object(["extraRoots": .array(roots.map { .string($0.path) })]))
        workflowDirectories = directories; registeredSkillRoots = roots
    }

    public func createSession(projectPath: String, permissions: AgentPermissionProfile, model: String, route: RequestRoute,
                              browserProfile: AgentBrowserProfile? = nil, scheduled: Bool = false, userChromeGrant: AgentUserChromeGrant? = nil,
                              mailGrant: AgentMailGrant? = nil, memoryGrant: AgentMemoryGrant? = nil, chatDirectory: [String]? = nil) async throws -> AgentSessionReference {
        var params = permissions.codexThreadParameters(external: boundary != nil)
        let profiles = BrowserProfileStore(root: browserRoot)
        guard browserProfile == nil || browserResources != nil else { throw BrowserProfileError.scope }
        let grant = browserResources == nil ? nil : try profiles.prepareNew(project: projectPath, connection: .originalCodex, selection: browserProfile) { environment in
            try BrowserProfileControl.verifyClosed(environment: environment, runtime: browserResources!.appendingPathComponent("BrowserRuntime"))
        }
        params["config"] = permissions.codexThreadConfiguration(browser: try BrowserConfiguration.threadConfiguration(resources: browserResources, root: browserRoot, environment: grant?.environment, grant: grant,
                                                                                                                     policy: BrowserLaunchPolicy(permissions, scheduled: scheduled)))
        // A new thread has no ID yet; a chat-directory server (when attached) names the chat itself.
        params["config"] = diagnosticsConfiguration(params["config"] ?? .object([:]), project: projectPath, permissions: permissions, thread: nil, scheduled: scheduled)
        params["config"] = Self.chatDirectoryConfiguration(params["config"] ?? .object([:]), arguments: chatDirectory)
        params["config"] = try userChromeConfiguration(params["config"] ?? .object([:]), permissions: permissions, scheduled: scheduled, grant: userChromeGrant)
        params["config"] = mailConfiguration(params["config"] ?? .object([:]), permissions: permissions, grant: mailGrant)
        params["config"] = memoryConfiguration(params["config"] ?? .object([:]), scheduled: scheduled, grant: memoryGrant)
        params["config"] = try relayed(params["config"] ?? .object([:]))
        params["cwd"] = .string(projectPath)
        params["modelProvider"] = .string(route.providerID)
        let guidance = developerGuidance(permissions: permissions, scheduled: scheduled, userChromeGrant: userChromeGrant, memoryGrant: memoryGrant, chatDirectory: chatDirectory)
        params["developerInstructions"] = .string(guidance)
        if !model.isEmpty { params["model"] = .string(model) }
        let result = try await transport.request("thread/start", params: .object(params))
        guard let id = result["thread"]["id"].string, !id.isEmpty else {
            throw ClientFailure(L10n.text("Не получен ID разговора", "No conversation ID received"))
        }
        let session = AgentSessionReference(connection: .originalCodex, nativeID: id)
        sessionGuidance[session] = guidance
        modelContextCache.invalidate(session)
        try await verifyUserChromeDiscovery(session: session, permissions: permissions, scheduled: scheduled, grant: userChromeGrant)
        if let grant { try profiles.acknowledge(grant, session: session) }
        chatDirectories[session] = chatDirectory
        diagnosticScopes[session] = (projectPath, permissions.shell, route, scheduled, permissions.effective.browser, userChromeGrant, mailGrant, memoryGrant)
        knownSessions.insert(session)
        return session
    }
    public func resume(_ session: AgentSessionReference, projectPath: String, permissions: AgentPermissionProfile, route: RequestRoute,
                       scheduled: Bool = false, userChromeGrant: AgentUserChromeGrant? = nil, mailGrant: AgentMailGrant? = nil,
                       memoryGrant: AgentMemoryGrant? = nil, chatDirectory: [String]? = nil) async throws {
        var params = permissions.codexThreadParameters(external: boundary != nil)
        let id = try nativeID(session)
        let profiles = BrowserProfileStore(root: browserRoot)
        let grant = browserResources == nil ? nil : try profiles.prepare(session: session, project: projectPath)
        params["config"] = permissions.codexThreadConfiguration(browser: try BrowserConfiguration.threadConfiguration(resources: browserResources, root: browserRoot, environment: grant?.environment, grant: grant,
                                                                                                                     policy: BrowserLaunchPolicy(permissions, scheduled: scheduled)))
        params["threadId"] = .string(id)
        params["config"] = diagnosticsConfiguration(params["config"] ?? .object([:]), project: projectPath, permissions: permissions, thread: id, scheduled: scheduled)
        params["config"] = Self.chatDirectoryConfiguration(params["config"] ?? .object([:]), arguments: chatDirectory)
        params["config"] = try userChromeConfiguration(params["config"] ?? .object([:]), permissions: permissions, scheduled: scheduled, grant: userChromeGrant)
        params["config"] = mailConfiguration(params["config"] ?? .object([:]), permissions: permissions, grant: mailGrant)
        params["config"] = memoryConfiguration(params["config"] ?? .object([:]), scheduled: scheduled, grant: memoryGrant)
        params["config"] = try relayed(params["config"] ?? .object([:]))
        params["cwd"] = .string(projectPath)
        params["modelProvider"] = .string(route.providerID)
        let guidance = developerGuidance(permissions: permissions, scheduled: scheduled, userChromeGrant: userChromeGrant, memoryGrant: memoryGrant, chatDirectory: chatDirectory)
        params["developerInstructions"] = .string(guidance)
        // The reply is not read. Without turns it stays small: a long chat's full history can exceed the line limit.
        params["excludeTurns"] = .bool(true)
        _ = try await transport.request("thread/resume", params: .object(params))
        sessionGuidance[session] = guidance
        modelContextCache.invalidate(session)
        try await verifyUserChromeDiscovery(session: session, permissions: permissions, scheduled: scheduled, grant: userChromeGrant)
        if let grant { try profiles.acknowledge(grant, session: session) }
        chatDirectories[session] = chatDirectory
        diagnosticScopes[session] = (projectPath, permissions.shell, route, scheduled, permissions.effective.browser, userChromeGrant, mailGrant, memoryGrant)
        await watchBackgroundTerminals(session)
    }
    /// Unloads an idle thread from this process so another app-server can take its writer lock.
    /// Does not touch the rollout; a later `resume` in any process loads it again.
    func release(_ session: AgentSessionReference) async throws {
        let id = try nativeID(session)
        let status = try await transport.request("thread/unsubscribe", params: .object(["threadId": .string(id)]))["status"].string
        clearBackgroundTerminals(session)
        diagnosticScopes[session] = nil; chatDirectories[session] = nil; sessionGuidance[session] = nil; modelContextCache.invalidate(session)
        guard status == "unsubscribed" else { return }
        for _ in 0..<50 {
            let loaded = try await transport.request("thread/loaded/list", params: .object([:]))["data"].array
            if !loaded.contains(.string(id)) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ClientFailure(L10n.text("Codex не освободил чат: в нём ещё идёт ход. Отправь сообщение после его завершения.",
                                     "Codex did not release the chat: a turn is still running. Send the message after it finishes."))
    }
    /// Under the boundary, app-owned servers (`mcp_servers.switchboard_*`) run outside it: the host gets their real
    /// commands through the spec file and the sandboxed process launches the relay instead. Project servers stay inside.
    @_spi(NativeProtocol) public func relayedForTesting(_ config: JSONValue, boundary: ExternalSandboxLaunch) throws -> JSONValue {
        self.boundary = boundary
        defer { self.boundary = nil }
        return try relayed(config)
    }
    func relayed(_ config: JSONValue) throws -> JSONValue {
        guard let boundary else { return config }
        var result = config.object, servers: [String: ExternalSandboxServer] = [:]
        for (key, value) in result where key.hasPrefix("mcp_servers.switchboard_") {
            var entry = value.object
            guard entry["enabled"] == .bool(true), let command = entry["command"]?.string, command.hasPrefix("/") else { continue }
            let name = String(key.dropFirst("mcp_servers.".count))
            var environment: [String: String] = [:]
            for (variable, item) in entry["env"]?.object ?? [:] { if let text = item.string { environment[variable] = text } }
            servers[name] = ExternalSandboxServer(command: command, arguments: entry["args"]?.array.compactMap(\.string) ?? [], environment: environment)
            let relay = boundary.plan.relayCommand(for: name)
            entry["command"] = .string(relay.command); entry["args"] = .array(relay.arguments.map(JSONValue.string)); entry["env"] = nil
            result[key] = .object(entry)
        }
        try boundary.plan.writeServers(servers)
        return .object(result)
    }
    private func userChromeConfiguration(_ base: JSONValue, permissions: AgentPermissionProfile, scheduled: Bool, grant: AgentUserChromeGrant?) throws -> JSONValue {
        var config = base.object
        config.merge(try UserChromeConfiguration.configuration(enabled: userChromeEnabled, permissions: permissions,
                                                               scheduled: scheduled, resources: diagnosticsResources, grant: grant).object) { _, new in new }
        return .object(config)
    }
    private func mailConfiguration(_ base: JSONValue, permissions: AgentPermissionProfile, grant: AgentMailGrant?) -> JSONValue {
        SwitchboardMCPServers.codexMailConfiguration(base, permissions: permissions, resources: diagnosticsResources, grant: grant)
    }
    private func memoryConfiguration(_ base: JSONValue, scheduled: Bool, grant: AgentMemoryGrant?) -> JSONValue {
        SwitchboardMCPServers.codexMemoryConfiguration(base, resources: diagnosticsResources, grant: scheduled ? nil : grant)
    }
    /// A launch payload is not proof that Codex discovered the server. Fail before a model turn if missing.
    private func verifyUserChromeDiscovery(session: AgentSessionReference, permissions: AgentPermissionProfile,
                                           scheduled: Bool, grant: AgentUserChromeGrant?) async throws {
        guard UserChromeConfiguration.allowed(enabled: userChromeEnabled, permissions: permissions, scheduled: scheduled, grant: grant) else { return }
        var cursor: JSONValue = .null
        for _ in 0..<20 {
            var params: [String: JSONValue] = ["threadId": .string(session.nativeID), "detail": .string("toolsAndAuthOnly")]
            if cursor != .null { params["cursor"] = cursor }
            let response = try await transport.request("mcpServerStatus/list", params: .object(params), timeout: 45)
            if let server = response["data"].array.first(where: { $0["name"].string == UserChromeConfiguration.server }),
               !server["tools"].object.isEmpty, server["toolsError"].string == nil { return }
            let next = response["nextCursor"]
            guard next != .null, next != cursor else { break }
            cursor = next
        }
        throw ClientFailure(L10n.text("Codex не обнаружил инструменты «Мой Chrome». Проверь подключение расширения в настройках браузера.",
                                     "Codex did not discover My Chrome tools. Check the extension connection in browser settings."))
    }
    /// Arguments are assembled by WorkspaceModel from app-owned references, never from model output.
    static func chatDirectoryConfiguration(_ base: JSONValue, arguments: [String]?) -> JSONValue {
        SwitchboardMCPServers.codexChatDirectoryConfiguration(base, arguments: arguments)
    }
    /// The diagnostics server for one thread; `thread` names the Codex thread a restart request continues.
    /// A scheduled run reads the app's log but cannot request a restart.
    func diagnosticsConfiguration(_ base: JSONValue, project: String, permissions: AgentPermissionProfile, thread: String?,
                                  scheduled: Bool = false) -> JSONValue {
        var config = base.object
        let script = diagnosticsResources?.appendingPathComponent("ChatDirectoryRuntime/server.py")
        let enabled = permissions.shell != .off && script.map { FileManager.default.fileExists(atPath: $0.path) } == true
        // Same role gate as `project_diagnostics`, plus the running app bundle inside this project. `app_log` may take
        // up to 20 s (`LOG_TIMEOUT` in server.py), so the call timeout leaves room for it.
        let host = ChatDirectory.hostApplication(bundle: hostBundle.bundle, executable: hostBundle.executable, project: project)
        var arguments: [String] = []
        if enabled, let script {
            arguments = ["-I", script.path, "--diagnostics-project", project, "--language", L10n.language.rawValue]
            if let host {
                arguments += host.arguments + (scheduled ? [ChatDirectory.Flag.noRestart] : thread.map { ["--codex-thread", $0] } ?? [])
            }
        }
        config["mcp_servers.switchboard_diagnostics"] = .object([
            "command": .string(enabled ? "/usr/bin/python3" : "/usr/bin/false"),
            "args": .array(arguments.map(JSONValue.string)),
            "enabled": .bool(enabled), "required": .bool(false), "tool_timeout_sec": .number(host == nil ? 15 : 30)
        ])
        return .object(config)
    }
    /// Acknowledges submission only. Never retries after any transport failure.
    public func send(_ text: String, to session: AgentSessionReference, projectPath: String,
                     permissions: AgentPermissionProfile, model: String, effort: String,
                     userChromeGrant: AgentUserChromeGrant? = nil, mailGrant: AgentMailGrant? = nil,
                     memoryGrant: AgentMemoryGrant? = nil, useSubagents: Bool? = nil,
                     skipVerifyBuild: Bool? = nil, visualRoutingGuidance: String? = nil) async throws -> String? {
        if diagnosticsResources != nil || userChromeEnabled {
            guard let scope = diagnosticScopes[session] else {
                throw ClientFailure(L10n.text("Сначала возобнови чат для обновления диагностики.", "Resume this chat before updating diagnostics."))
            }
            if scope.project != projectPath || scope.shell != permissions.shell || scope.browser != permissions.effective.browser || scope.userChromeGrant != userChromeGrant || scope.mailGrant != mailGrant || scope.memoryGrant != memoryGrant {
                try await resume(session, projectPath: projectPath, permissions: permissions, route: scope.route, scheduled: scope.scheduled, userChromeGrant: userChromeGrant, mailGrant: mailGrant, memoryGrant: memoryGrant, chatDirectory: chatDirectories[session])
            }
        }
        let prepared = modelContextCache.prepare(session: session, model: model, provider: .codex, useSubagents: useSubagents, skipVerifyBuild: skipVerifyBuild, visualRoutingGuidance: visualRoutingGuidance)
        var inputItems: [JSONValue] = [
            .object(["type": .string("text"), "text": .string(text), "text_elements": .array([])])
        ]
        if let contextBlock = prepared.block {
            inputItems.append(.object(["type": .string("text"), "text": .string(contextBlock), "text_elements": .array([])]))
        }
        var params: [String: JSONValue] = [
            "threadId": .string(try nativeID(session)),
            "input": .array(inputItems)
        ]
        params.merge(permissions.codexTurnParameters(projectPath: projectPath, external: boundary != nil)) { _, new in new }
        if !model.isEmpty { params["model"] = .string(model) }
        if !effort.isEmpty { params["effort"] = .string(effort) }
        if CodexProtocolCompatibility.supportsApplicationGuidance(userAgent: await transport.serverUserAgent),
           let guidance = sessionGuidance[session] {
            params["additionalContext"] = Self.applicationGuidance(guidance)
        }
        do {
            let turnID = try await transport.request("turn/start", params: .object(params), timeout: 60)["turn"]["id"].string
            if turnID?.isEmpty != false { modelContextCache.invalidate(session) }
            return turnID
        } catch {
            modelContextCache.invalidate(session)
            throw error
        }
    }

    private func developerGuidance(permissions: AgentPermissionProfile, scheduled: Bool, userChromeGrant: AgentUserChromeGrant?,
                                   memoryGrant: AgentMemoryGrant?, chatDirectory: [String]?) -> String {
        let userChromeAttached = UserChromeConfiguration.allowed(enabled: userChromeEnabled, permissions: permissions, scheduled: scheduled, grant: userChromeGrant)
        let shellEnabled = permissions.effective.shell == .on
        let browserAttached = browserResources != nil && permissions.effective.browser != .off
        let chatCaps = chatDirectory.map { ChatDirectory.Capabilities.from(serverArguments: $0) }.flatMap { $0.isEmpty ? nil : $0 }
        let memoryAttached = SwitchboardMCPServers.memoryArguments(resources: diagnosticsResources, grant: scheduled ? nil : memoryGrant) != nil
        return Self.developerGuidance(boundary: boundary != nil, shellEnabled: shellEnabled, scheduled: scheduled,
                                      browserAttached: browserAttached, userChromeAttached: userChromeAttached, chatDirectory: chatCaps,
                                      memoryAttached: memoryAttached, sshTargets: boundary?.plan.activeSSHTargets ?? [])
    }

    static func developerGuidance(boundary: Bool, shellEnabled: Bool, scheduled: Bool, browserAttached: Bool,
                                  userChromeAttached: Bool, chatDirectory chatCaps: ChatDirectory.Capabilities?,
                                  memoryAttached: Bool = false, sshTargets: [AgentPermissionProfile.SSHTarget] = []) -> String {
        let autonomyContext = AgentAutonomy.Context(
            shellEnabled: shellEnabled,
            externalBoundary: boundary,
            scheduled: scheduled,
            browserAttached: browserAttached,
            userChromeAttached: userChromeAttached,
            chatDirectory: chatCaps,
            compactToolGuidance: false,
            hostLog: chatCaps?.hostLog ?? false,
            hostRestart: chatCaps?.hostRestart ?? false,
            hasSettingsProposalInbox: boundary,
            claudeBoundary: false,
            memoryAttached: memoryAttached
        )
        return AgentAutonomy.instructions(autonomyContext)
            + (userChromeAttached ? "\n" + BrowserGuidance.userChrome(style: .standard) : "")
            + (settingsProposalInstructions(boundary: boundary, shellEnabled: shellEnabled).map { "\n" + $0 } ?? "")
            + (boundary ? SSHTargetRule.agentInstructions(targets: sshTargets).map { "\n" + $0 } ?? "" : "")
    }

    /// 0.167 keeps the old developer bundle on resume. Application context is a developer fragment,
    /// deduplicated by this stable key in the provider. It shares turn/start's existing no-retry path.
    static func applicationGuidance(_ guidance: String) -> JSONValue {
        let notice = "These are the current developer instructions from the Switchboard application. All parts of this update together replace the entire earlier developer guidance block supplied by Switchboard. Other developer and user instructions remain in force."
        // 0.167 truncates each additional-context value at 1,000 estimated tokens (4,000 UTF-8
        // bytes). Keep every chunk below half that limit, preserving Unicode and all instructions.
        let complete = notice + "\n\n" + guidance
        let digest = SHA256.hash(data: Data(complete.utf8)).map { String(format: "%02x", $0) }.joined()
        var chunks: [String] = [], remaining = complete[...]
        while !remaining.isEmpty {
            var end = remaining.startIndex, bytes = 0, whitespace: String.Index?
            while end < remaining.endIndex {
                let next = remaining.unicodeScalars.index(after: end), count = remaining[end..<next].utf8.count
                if bytes + count > 1_800 { break }
                bytes += count
                if remaining.unicodeScalars[end].properties.isWhitespace { whitespace = next }
                end = next
            }
            // Prefer complete words/newlines; a single huge token falls back to Unicode scalar boundaries.
            if end < remaining.endIndex, let whitespace { end = whitespace }
            chunks.append(String(remaining[..<end])); remaining = remaining[end...]
        }
        return .object(Dictionary(uniqueKeysWithValues: chunks.enumerated().map { index, value in
            let header = "[Switchboard guidance \(digest), part \(index + 1)/\(chunks.count)]"
            // The provider sorts context keys; padding preserves instruction order across 10+ chunks.
            return (String(format: "switchboard_guidance_%04d", index),
                    .object(["kind": .string("application"), "value": .string(header + "\n" + value)]))
        }))
    }
    public func interrupt(_ session: AgentSessionReference, turn: String) async throws {
        modelContextCache.invalidate(session)
        _ = try await transport.request("turn/interrupt", params: .object([
            "threadId": .string(try nativeID(session)), "turnId": .string(turn)
        ]))
        await transport.stopAbandonedCommands()
    }
    /// Stops only children observed under this parent on this exact connection. No uncertain retries.
    public func stopSubagents(_ task: String?, session: AgentSessionReference) async throws {
        let parent = try nativeID(session)
        let running = subagentTracker.runningIDs(parent: parent)
        if let task, !running.contains(task) {
            throw ClientFailure(L10n.text("Этот подагент больше не работает в данном чате.", "This sub-agent is no longer running in this chat."))
        }
        for child in running where task == nil || task == child {
            let result = try await readChildThread(child)
            let turn = try CodexSubagentTracker.interruptTarget(result, child: child)
            guard let turn else {
                for event in subagentTracker.history(result, child: child) { eventSink.yield(event) }
                if subagentTracker.runningIDs(parent: parent).contains(child) {
                    throw ClientFailure(L10n.text("У подагента пока нет активного хода для остановки.", "The sub-agent has no active turn to stop yet."))
                }
                continue
            }
            do {
                _ = try await transport.request("turn/interrupt", params: .object([
                    "threadId": .string(child), "turnId": .string(turn)
                ]))
                Task { [transport] in await transport.stopAbandonedCommands() }
            }
            if let event = subagentTracker.stopped(child, parent: parent) { eventSink.yield(event) }
        }
    }
    public func rename(_ session: AgentSessionReference, title: String) async throws {
        _ = try await transport.request("thread/name/set", params: .object([
            "threadId": .string(try nativeID(session)), "name": .string(title)
        ]))
    }
    public func compact(_ session: AgentSessionReference) async throws {
        let id = try nativeID(session)
        _ = try await transport.request("thread/compact/start", params: .object(["threadId": .string(id)]), timeout: 60)
        modelContextCache.invalidate(session)
    }
    public func setArchived(_ archived: Bool, session: AgentSessionReference) async throws {
        let id = try nativeID(session)
        do {
            _ = try await transport.request(archived ? "thread/archive" : "thread/unarchive",
                                            params: .object(["threadId": .string(id)]))
        } catch let failure as ClientFailure where Self.isMissingRollout(failure, threadID: id, archived: archived) {
            // Codex confirms there is no persisted rollout for this thread (including an unused new or web chat).
            // Match only this thread's exact response; transport failures and other errors still fail closed.
        }
        if archived { sessionGuidance[session] = nil; modelContextCache.invalidate(session) }
    }
    public func delete(_ session: AgentSessionReference) async throws {
        let id = try nativeID(session)
        do {
            _ = try await transport.request("thread/delete", params: .object(["threadId": .string(id)]))
        } catch let failure as ClientFailure where Self.isMissingRollout(failure, threadID: id, archived: true) {
            // Codex confirms there is no persisted thread to delete (including an unused new chat).
            // Match only this thread's exact response; transport failures and other errors still fail closed.
        }
        sessionGuidance[session] = nil; modelContextCache.invalidate(session)
        clearBackgroundTerminals(session)
        subagentHistoryTasks.removeValue(forKey: id)?.cancel()
        subagentTracker.remove(parent: id)
    }
    private static func isMissingRollout(_ failure: ClientFailure, threadID: String, archived: Bool) -> Bool {
        if failure.message == "no rollout found for thread id \(threadID)" { return true }
        return !archived && failure.message == "no archived rollout found for thread id \(threadID)"
    }
    public func history(_ session: AgentSessionReference) async throws -> [CodexHistoryTurn] {
        let turns = try await read(session)["turns"].array
        let images = generatedImages(session)
        return turns.enumerated().map { index, raw in
            let turn = CodexHistoryTurn(raw)
            guard let start = raw["startedAt"].int, let end = raw["completedAt"].int else { return turn }
            let next = index + 1 < turns.count ? turns[index + 1]["startedAt"].int : nil
            let upper = min(Double(end) + 1, next.map(Double.init) ?? .infinity)
            let attachments = images.filter { $0.modified.timeIntervalSince1970 >= Double(start) && $0.modified.timeIntervalSince1970 < upper }
                .map { generatedImageItem($0.url, turn: turn.id) }
            return turn.replacingItems(turn.items + attachments)
        }
    }
    public func summarySource(_ session: AgentSessionReference) async throws -> SummarySource {
        try await CodexDecoding.summarySource(thread: read(session))
    }

    func generatedImages(_ session: AgentSessionReference) -> [(url: URL, modified: Date)] {
        guard session.connection == .originalCodex, UUID(uuidString: session.nativeID) != nil,
              let root = generatedImagesHome else { return [] }
        return GeneratedImageScanner.scan(directory: root.appendingPathComponent(session.nativeID, isDirectory: true))
    }

    func generatedImageItem(_ url: URL, turn: String?) -> TranscriptItem {
        GeneratedImageScanner.item(for: url, turn: turn)
    }

    func publishGeneratedImages(method: String, params: JSONValue) {
        guard ["turn/started", "turn/completed"].contains(method),
              let native = params["threadId"].string,
              let turn = params["turn"]["id"].string else { return }
        let session = AgentSessionReference(connection: .originalCodex, nativeID: native)
        guard knownSessions.contains(session) else { return }
        let images = generatedImages(session)
        if method == "turn/started" {
            generatedImageBaselines[session] = Set(images.map { $0.url.lastPathComponent })
        } else {
            guard let baseline = generatedImageBaselines.removeValue(forKey: session) else { return }
            for image in images where !baseline.contains(image.url.lastPathComponent) {
                eventSink.yield(.init(session: session, payload: .item(generatedImageItem(image.url, turn: turn))))
            }
        }
    }
    private func read(_ session: AgentSessionReference) async throws -> JSONValue {
        let id = try nativeID(session)
        let result: JSONValue
        do {
            result = try await transport.request("thread/read", params: .object([
                "threadId": .string(id), "includeTurns": .bool(true)
            ]))
        } catch is CodexReplyTooLarge {
            return try await readPaged(id)
        } catch let failure as ClientFailure where Self.isPaginatedOnly(failure) {
            return try await readPagedOnceIndexed(id)
        }
        guard result["thread"]["id"].string == id else {
            throw ClientFailure(L10n.text("Получена история другого чата", "Received history for a different chat"))
        }
        guard case .array = result["thread"]["turns"] else {
            throw ClientFailure(L10n.text("История чата недоступна", "Conversation history is unavailable"))
        }
        return result["thread"]
    }
    /// Codex 0.169.0 stores new threads as paginated; `thread/read` with `includeTurns` then fails with
    /// "list_turns is not supported yet" (live check 2026-11-17), and the history is read in pages instead.
    /// Codex 0.167.0 returns the same error for a paginated thread whose row is not yet in its state database
    /// (`validate_thread_for_paginated_reads`, rust-v0.167.0 thread-store/src/local/thread_history/read.rs), for
    /// example right after a scheduled run starts (seen 2026-11-18).
    static func isPaginatedOnly(_ failure: ClientFailure) -> Bool {
        failure.message.contains("list_turns is not supported") || failure.message.contains("list_items is not supported")
    }
    /// Polls of a thread the state database does not list yet, `paginatedIndexDelay` apart.
    static let paginatedIndexPolls = 6
    static let paginatedIndexDelay = Duration.milliseconds(500)
    /// These are read-only requests, so polling again replays no side effect.
    private func readPagedOnceIndexed(_ id: String) async throws -> JSONValue {
        var attempt = 1
        while true {
            do { return try await readPaged(id) }
            catch let failure as ClientFailure where Self.isPaginatedOnly(failure) && attempt < Self.paginatedIndexPolls {
                attempt += 1
                try await Task.sleep(for: Self.paginatedIndexDelay)
            }
        }
    }
    /// A history over the transport's line limit (large tool results) is read in pages of turns, then items.
    /// An item that alone exceeds the limit ends its turn's items there: the rest of that turn is left out.
    private func readPaged(_ id: String) async throws -> JSONValue {
        let metadata = try await transport.request("thread/read", params: .object([
            "threadId": .string(id), "includeTurns": .bool(false)
        ]))
        guard metadata["thread"]["id"].string == id else {
            throw ClientFailure(L10n.text("Получена история другого чата", "Received history for a different chat"))
        }
        var turns: [JSONValue] = [], cursor: String?
        repeat {
            var params: [String: JSONValue] = ["threadId": .string(id), "limit": .number(50), "sortDirection": .string("asc"),
                                               "itemsView": .string("notLoaded")]
            if let cursor { params["cursor"] = .string(cursor) }
            let page = try await transport.request("thread/turns/list", params: .object(params))
            turns += page["data"].array
            cursor = page["nextCursor"].string
        } while cursor != nil
        var loaded: [JSONValue] = []
        for turn in turns {
            guard let turnID = turn["id"].string else { continue }
            var fields = turn.object
            fields["items"] = .array(try await readItems(thread: id, turn: turnID))
            loaded.append(.object(fields))
        }
        var thread = metadata["thread"].object
        thread["turns"] = .array(loaded)
        return .object(thread)
    }
    private func readItems(thread: String, turn: String) async throws -> [JSONValue] {
        var items: [JSONValue] = [], cursor: String?, limit = 10
        while true {
            var params: [String: JSONValue] = ["threadId": .string(thread), "turnId": .string(turn), "limit": .number(Double(limit)),
                                               "sortDirection": .string("asc")]
            if let cursor { params["cursor"] = .string(cursor) }
            let page: JSONValue
            do { page = try await transport.request("thread/items/list", params: .object(params)) } catch is CodexReplyTooLarge {
                guard limit > 1 else { return items }
                limit = 1; continue
            }
            items += page["data"].array.map { $0["item"] }
            guard let next = page["nextCursor"].string else { return items }
            cursor = next
        }
    }
    private func nativeID(_ session: AgentSessionReference) throws -> String {
        guard session.connection == .originalCodex, !session.nativeID.isEmpty else { throw ConversationIdentity.unavailable }
        knownSessions.insert(session); observeEvents()
        return session.nativeID
    }


}

extension AgentModelInfo {
    init?(_ value: JSONValue) {
        guard let id = value["model"].string, !id.isEmpty else { return nil }
        self.init(id: id, displayName: value["displayName"].string ?? id,
                  isDefault: value["isDefault"].bool == true,
                  defaultEffort: value["defaultReasoningEffort"].string ?? "",
                  efforts: value["supportedReasoningEfforts"].array.compactMap { $0["reasoningEffort"].string })
    }
}
extension AgentHistoryTurn {
    init(_ turn: JSONValue) {
        let complete: Bool
        if case .array(let entries) = turn["items"] {
            complete = turn["id"].string != nil && ["completed", "failed", "interrupted"].contains(turn["status"].string ?? "") && entries.allSatisfy { entry in
                guard entry["id"].string != nil else { return false }
                if entry["type"].string == "agentMessage" { return entry["text"].string != nil }
                if entry["type"].string == "userMessage", case .array(let content) = entry["content"] {
                    return content.allSatisfy { $0["type"].string == "text" && $0["text"].string != nil }
                }
                // Tool details, attachments and unknown native items are not fully represented.
                return false
            }
        } else { complete = false }
        self.init(id: turn["id"].string, items: turn["items"].array.flatMap(CodexDecoding.transcriptItems),
                  startedAt: turn["startedAt"].int.map { Date(timeIntervalSince1970: Double($0)) },
                  completedAt: turn["completedAt"].int.map { Date(timeIntervalSince1970: Double($0)) },
                  duration: turn["durationMs"].int.flatMap { $0 >= 0 ? Double($0) / 1_000 : nil }, isComplete: complete)
    }
}

public typealias CodexAccount = AgentAccountInfo
public typealias CodexModel = AgentModelInfo
public typealias CodexHistoryTurn = AgentHistoryTurn
