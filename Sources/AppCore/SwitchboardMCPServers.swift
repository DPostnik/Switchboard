import Foundation
import AgentContract

/// Unified app-owned MCP server descriptor builder shared across Claude, Codex, and ACP adapters (channel 3).
/// All server names, grant validation, role gating, and adapter wire encodings live here so the three
/// adapters cannot drift on arguments, timeouts, or role boundaries.
public enum SwitchboardMCPServers {
    public static let browser = AppIdentity.mcpBrowser
    public static let userChrome = AppIdentity.mcpUserChrome
    public static let chats = ChatDirectory.serverName
    public static let mail = MailBroker.serverName
    public static let memory = AppIdentity.mcpMemory
    public static let diagnostics = AppIdentity.mcpDiagnostics
    public static let pythonExecutable = "/usr/bin/python3"
    public static let disabledExecutable = "/usr/bin/false"
    public static let allAppServers: Set<String> = [browser, chats, userChrome, mail, memory]

    /// Whether a session is permitted to attach `switchboard_user_chrome`.
    public static func userChromeAllowed(enabled: Bool, permissions: AgentPermissionProfile,
                                         scheduled: Bool, grant: AgentUserChromeGrant?) -> Bool {
        enabled && permissions.effective.browser == .appAndUserChrome && !scheduled && grant != nil
    }

    /// Validated command-line arguments (after `/usr/bin/python3`) for `switchboard_user_chrome`.
    /// Throws a localized `ClientFailure` when the bundled runtime or grant is invalid.
    public static func userChromeArguments(resources: URL?, grant: AgentUserChromeGrant,
                                           maxObservationBytes: Int? = nil) throws -> [String] {
        guard let resources,
              FileManager.default.fileExists(atPath: resources.appendingPathComponent("UserChromeRuntime/server.py").path) else {
            throw ClientFailure(L10n.text("Компонент расширения Chrome отсутствует в сборке приложения.",
                                          "The Chrome extension component is missing from this app build."))
        }
        guard !grant.chatID.isEmpty, UUID(uuidString: grant.profileID) != nil,
              grant.stateDirectory.isFileURL, grant.capabilityFile.isFileURL,
              grant.capabilityFile.standardizedFileURL.path.hasPrefix(grant.stateDirectory.standardizedFileURL.path + "/") else {
            throw ClientFailure(L10n.text("Разрешение расширения Chrome недействительно. Подключи профиль заново.",
                                          "The Chrome extension grant is invalid. Connect the profile again."))
        }
        var args = ["-I", resources.appendingPathComponent("UserChromeRuntime/server.py").path,
                    "mcp", "--state-dir", grant.stateDirectory.path, "--chat-id", grant.chatID,
                    "--profile-id", grant.profileID, "--capability-file", grant.capabilityFile.path]
        if let maxObservationBytes {
            args += ["--max-observation-bytes", String(maxObservationBytes)]
        }
        return args
    }

    /// Optional variant of `userChromeArguments` for adapters that omit the server when grant/runtime is absent.
    public static func userChromeArgumentsIfValid(resources: URL?, grant: AgentUserChromeGrant?,
                                                  maxObservationBytes: Int? = nil) -> [String]? {
        guard let grant else { return nil }
        return try? userChromeArguments(resources: resources, grant: grant, maxObservationBytes: maxObservationBytes)
    }

    /// Arguments (after `/usr/bin/python3`) for `switchboard_browser` when permitted by the role.
    public static func browserArguments(resources: URL?, root: URL, permissions: AgentPermissionProfile,
                                        scheduled: Bool, grant: BrowserProfileGrant?) -> [String]? {
        guard let resources, let grant, permissions.effective.browser != .off else { return nil }
        return BrowserEnvironmentStore.serverArguments(resources: resources, root: root, environment: grant.environment,
                                                       grant: grant, policy: BrowserLaunchPolicy(permissions, scheduled: scheduled))
    }

    /// Arguments (after `/usr/bin/python3`) for `switchboard_mail` when permitted by the role.
    public static func mailArguments(permissions: AgentPermissionProfile, resources: URL?,
                                     grant: AgentMailGrant?) -> [String]? {
        guard permissions.effective.connectors != .off else { return nil }
        return MailBroker.serverArguments(resources: resources, grant: grant)
    }

    /// Arguments (after `/usr/bin/python3`) for `switchboard_memory` (`FunesRuntime/server.py`) when granted.
    public static func memoryArguments(resources: URL?, grant: AgentMemoryGrant?,
                                       maxObservationBytes: Int? = nil) -> [String]? {
        SemanticMemoryPolicy.serverArguments(resources: resources, grant: grant, maxObservationBytes: maxObservationBytes)
    }

    /// Arguments (after `/usr/bin/python3`) for `switchboard_chats` (`-I` isolates sys.path).
    public static func chatDirectoryArguments(_ arguments: [String]?, maxObservationBytes: Int? = nil,
                                              allowEmpty: Bool = false) -> [String]? {
        guard let arguments, allowEmpty || !arguments.isEmpty else { return nil }
        var args = ["-I"] + arguments
        if let maxObservationBytes, !arguments.contains(ChatDirectory.Flag.maxObservationBytes) {
            args += [ChatDirectory.Flag.maxObservationBytes, String(maxObservationBytes)]
        }
        return args
    }

    // MARK: - Claude `--mcp-config` encoding

    /// Builds Claude CLI `--mcp-config` and `--allowedTools` arguments from resolved server arguments
    /// and approved project `.mcp.json` servers. Only `switchboard_browser` and `switchboard_chats` are pre-allowed.
    public static func claudeMCPArguments(browser: [String]? = nil, project: [String: JSONValue] = [:],
                                          chats: [String]? = nil, userChrome: [String]? = nil,
                                          mail: [String]? = nil, memory: [String]? = nil) throws -> [String] {
        var servers = project
        func stdio(_ args: [String]) -> JSONValue {
            .object(["type": .string("stdio"), "command": .string(pythonExecutable), "args": .array(args.map(JSONValue.string))])
        }
        if let userChrome { servers[Self.userChrome] = stdio(userChrome) }
        if let mail { servers[Self.mail] = stdio(mail) }
        if let browser { servers[Self.browser] = stdio(browser) }
        if let chats = chatDirectoryArguments(chats, allowEmpty: true) { servers[Self.chats] = stdio(chats) }
        if let memory { servers[Self.memory] = stdio(memory) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let allowed = (browser == nil ? [] : ["mcp__" + Self.browser])
            + (chats == nil ? [] : ["mcp__" + Self.chats])
            + (memory == nil ? [] : ["mcp__" + Self.memory])
        return ["--mcp-config", String(decoding: try encoder.encode(JSONValue.object(["mcpServers": .object(servers)])), as: UTF8.self)]
            + (allowed.isEmpty ? [] : ["--allowedTools", allowed.joined(separator: ",")])
    }

    // MARK: - Codex thread config override encoding

    /// Disabled Codex MCP entry with a valid transport so saved thread configuration is overridden without launching.
    public static func codexDisabledEntry(toolTimeoutSeconds: Int? = nil) -> JSONValue {
        var entry: [String: JSONValue] = [
            "command": .string(disabledExecutable), "args": .array([]),
            "enabled": .bool(false), "required": .bool(false)
        ]
        if let toolTimeoutSeconds { entry["tool_timeout_sec"] = .number(Double(toolTimeoutSeconds)) }
        return .object(entry)
    }

    /// Enabled Codex MCP entry backed by `/usr/bin/python3`.
    public static func codexEnabledEntry(arguments: [String], required: Bool,
                                         startupTimeoutSeconds: Int? = nil, toolTimeoutSeconds: Int? = nil) -> JSONValue {
        var entry: [String: JSONValue] = [
            "command": .string(pythonExecutable), "args": .array(arguments.map(JSONValue.string)),
            "enabled": .bool(true), "required": .bool(required)
        ]
        if let startupTimeoutSeconds { entry["startup_timeout_sec"] = .number(Double(startupTimeoutSeconds)) }
        if let toolTimeoutSeconds { entry["tool_timeout_sec"] = .number(Double(toolTimeoutSeconds)) }
        return .object(entry)
    }

    /// Codex `mcp_servers.switchboard_user_chrome` override.
    public static func codexUserChromeConfiguration(enabled: Bool, permissions: AgentPermissionProfile,
                                                    scheduled: Bool, resources: URL?,
                                                    grant: AgentUserChromeGrant?) throws -> JSONValue {
        let entry: JSONValue
        if userChromeAllowed(enabled: enabled, permissions: permissions, scheduled: scheduled, grant: grant), let grant {
            let args = try userChromeArguments(resources: resources, grant: grant)
            entry = codexEnabledEntry(arguments: args, required: true, startupTimeoutSeconds: 30, toolTimeoutSeconds: 90)
        } else {
            entry = codexDisabledEntry()
        }
        return .object(["mcp_servers.\(userChrome)": entry])
    }

    /// Codex `mcp_servers.switchboard_chats` override (also disables `switchboard_diagnostics` when active).
    public static func codexChatDirectoryConfiguration(_ base: JSONValue, arguments: [String]?) -> JSONValue {
        var config = base.object
        if let args = chatDirectoryArguments(arguments, allowEmpty: true) {
            config["mcp_servers.\(chats)"] = codexEnabledEntry(arguments: args, required: true, toolTimeoutSeconds: 90)
            config["mcp_servers.\(diagnostics)"] = codexDisabledEntry()
        } else {
            config["mcp_servers.\(chats)"] = codexDisabledEntry(toolTimeoutSeconds: 90)
        }
        return .object(config)
    }

    /// Codex `mcp_servers.switchboard_mail` override.
    public static func codexMailConfiguration(_ base: JSONValue, permissions: AgentPermissionProfile,
                                              resources: URL?, grant: AgentMailGrant?) -> JSONValue {
        var config = base.object
        if let args = mailArguments(permissions: permissions, resources: resources, grant: grant) {
            config["mcp_servers.\(mail)"] = codexEnabledEntry(arguments: args, required: false, toolTimeoutSeconds: 60)
        } else {
            config["mcp_servers.\(mail)"] = codexDisabledEntry(toolTimeoutSeconds: 60)
        }
        return .object(config)
    }

    /// Codex `mcp_servers.switchboard_memory` override.
    public static func codexMemoryConfiguration(_ base: JSONValue, resources: URL?,
                                                grant: AgentMemoryGrant?) -> JSONValue {
        var config = base.object
        if let args = memoryArguments(resources: resources, grant: grant) {
            config["mcp_servers.\(memory)"] = codexEnabledEntry(arguments: args, required: false, toolTimeoutSeconds: 60)
        } else {
            config["mcp_servers.\(memory)"] = codexDisabledEntry(toolTimeoutSeconds: 60)
        }
        return .object(config)
    }

    // MARK: - ACP `ExternalSandboxServer` map

    /// App-owned MCP servers for an ACP session, applying Antigravity's inline observation budget.
    public static func externalSandboxServers(
        permissions: AgentPermissionProfile?, scheduled: Bool,
        browserResources: URL?, browserRoot: URL, browserGrant: BrowserProfileGrant?,
        resources: URL?, userChromeEnabled: Bool, userChromeGrant: AgentUserChromeGrant?,
        mailGrant: AgentMailGrant?, memoryGrant: AgentMemoryGrant? = nil, chatDirectory: [String]?,
        maxObservationBytes: Int? = BrowserGuidance.antigravityObservationBudgetBytes
    ) -> [String: ExternalSandboxServer] {
        var servers: [String: ExternalSandboxServer] = [:]
        if let permissions {
            if let args = browserArguments(resources: browserResources, root: browserRoot, permissions: permissions,
                                           scheduled: scheduled, grant: browserGrant) {
                servers[browser] = ExternalSandboxServer(command: pythonExecutable, arguments: args)
            }
            if userChromeAllowed(enabled: userChromeEnabled, permissions: permissions, scheduled: scheduled, grant: userChromeGrant),
               let args = userChromeArgumentsIfValid(resources: resources, grant: userChromeGrant, maxObservationBytes: maxObservationBytes) {
                servers[userChrome] = ExternalSandboxServer(command: pythonExecutable, arguments: args)
            }
            if let args = mailArguments(permissions: permissions, resources: resources, grant: mailGrant) {
                servers[mail] = ExternalSandboxServer(command: pythonExecutable, arguments: args)
            }
        }
        if let args = memoryArguments(resources: resources, grant: memoryGrant, maxObservationBytes: maxObservationBytes) {
            servers[memory] = ExternalSandboxServer(command: pythonExecutable, arguments: args)
        }
        if let args = chatDirectoryArguments(chatDirectory, maxObservationBytes: maxObservationBytes) {
            servers[chats] = ExternalSandboxServer(command: pythonExecutable, arguments: args)
        }
        return servers
    }
}
