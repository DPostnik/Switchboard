import Foundation
import AppCore
import AgentContract

extension AgentPermissionSupport {
    /// Claude enforces roles with its tool set, settings rules, the app's answers and a command hook. It has no OS sandbox
    /// (a sandboxed shell becomes no shell), cannot keep the network off while the shell runs and never prompts without
    /// restrictions. With `enforcesAuditRoles` (when the external boundary is active) Routine operator runs as written.
    public static func claudeRestrictedFiles(enforcesAuditRoles: Bool = false) -> Self {
        Self(roleProfiles: true,
             enforced: [.shellOff, .commandInspection, .commandSandboxPaths, .trustedCommands, .selectedConnectors, .scratchInReadOnly, .userChrome],
             enforcesAuditRoles: enforcesAuditRoles)
    }
    public static let claudeRestrictedFiles = claudeRestrictedFiles(enforcesAuditRoles: false)
}

/// Role encoding for the Claude CLI. Claude has no OS sandbox here, so a role is layered: the tool set,
/// settings rules, the app's `can_use_tool` answers and a `PreToolUse` hook for command text (plan 4.5).
struct ClaudeLaunchPolicy: Equatable {
    static let readTools = ["Read", "Glob", "Grep"]
    static let editTools = ["Write", "Edit"]
    static let fetchTools = ["WebFetch", "WebSearch"]
    static let hookCallback = "switchboard-bash"
    /// `SendMessage` also reaches the user's other Claude sessions; the hook lets it through only to the chat's own sub-agents.
    static let sendCallback = "switchboard-send"
    static let envDenyRules = ["Read(**/.env)", "Read(**/.env.*)"]
    /// Secrets no restricted role may read even inside its roots.
    static let secretDenyRules = ["Read(~/.ssh/**)", "Read(~/.aws/**)", "Read(~/.gnupg/**)", "Read(~/.config/gh/**)",
                                  "Read(~/.codex/auth.json)", "Read(~/.claude/.credentials.json)"] + envDenyRules

    let profile: AgentPermissionProfile
    let scheduled: Bool
    /// nil keeps every built-in tool (unrestricted roles).
    let tools: [String]?
    let permissionMode: String
    let restricted: Bool
    /// Whether the account's claude.ai connectors are loaded.
    let connectors: Bool
    let userChrome: Bool
    let allowRules: [String]
    let denyRules: [String]
    let askRules: [String]
    let additionalDirectories: [String]
    /// Tool names a subagent may keep (`--agents` definitions are capped to them); nil passes them unchanged, empty drops them.
    let subagentTools: [String]?
    let delegation: Bool
    let inspectsCommands: Bool
    /// Audit mode: the engine runs unrestricted and the hook only records what the role would have denied.
    let audit: Bool
    /// The OS sandbox for Bash (Seatbelt); nil runs commands unconfined.
    let sandbox: AgentPermissionProfile.CommandSandbox?
    /// The CLI runs under the external boundary (nono): the OS holds the role's folders for the whole process tree, so
    /// the CLI's own sandbox is off (invariant 8), Bash runs without a question and the hook keeps the role's lists.
    let boundary: Bool

    init(_ requested: AgentPermissionProfile, scheduled: Bool, userChromeEnabled: Bool, boundary: Bool = false) {
        let profile = requested.effective
        self.profile = profile; self.scheduled = scheduled; self.audit = requested.audit
        let unrestricted = profile.filesystem == .unrestricted
        self.boundary = boundary && !unrestricted
        sandbox = !unrestricted && profile.shell == .on && !self.boundary ? profile.commandSandbox : nil
        self.tools = Self.toolList(profile)
        if unrestricted && profile.approvals == .never { permissionMode = "bypassPermissions" }
        else if profile.projectWrites == .silent, profile.filesystem != .readOnly { permissionMode = "acceptEdits" }
        else { permissionMode = "default" }
        // `--restricted` confines files to the project and drops code-running tools unless named; roots or a shell need the open form.
        restricted = !unrestricted && profile.extraRoots.isEmpty && profile.shell != .on
        connectors = profile.connectors != .off
        userChrome = userChromeEnabled && profile.browser == .appAndUserChrome && !scheduled
        var allow: [String] = [], deny: [String] = [], ask: [String] = []
        if let scratch = profile.scratch, profile.filesystem == .readOnly {
            allow += Self.editTools.map { "\($0)(\(scratch)/**)" }
        }
        // A sandboxed shell has no blanket rule: sandboxed commands are allowed by the CLI itself, and a command outside
        // the sandbox reaches the app's answer instead of running unasked (a rule would auto-approve it).
        if profile.shell == .on, !unrestricted, sandbox == nil { allow.append("Bash") }
        if profile.network, !unrestricted { allow += Self.fetchTools }
        if !unrestricted, profile.network || profile.shell == .on {
            // Under the boundary a session that reads the project's development env files gets no rule for env files: a deny
            // rule cannot except a folder. `closesEnvFile` answers the CLI's requests and Seatbelt holds every read and write.
            let readsDevelopmentEnv = self.boundary && profile.developmentEnvFiles == true
            deny += Self.secretDenyRules.filter { !readsDevelopmentEnv || !Self.envDenyRules.contains($0) }
            // Claude supports ordered gitignore negation within one deny list. Under nono the OS still checks reads and writes.
            if self.boundary, !readsDevelopmentEnv { deny += ProjectSecretFiles.templates.map { "Read(!**/\($0))" } }
        }
        switch profile.connectors {
        case .off, .all where scheduled: break
        // Attended operator chats still hold connector writes for approval, as full access always did.
        case .all, .askWrites where !scheduled: ask += ClaudeIntegration.connectorApprovalRules
        case .askWrites, .read: deny += ClaudeIntegration.connectorApprovalRules
        }
        if profile.connectors == .read || profile.connectors == .askWrites, !unrestricted { allow.append("mcp__claude_ai_*") }
        allowRules = allow; denyRules = deny; askRules = ask
        // `--add-dir` makes a folder writable for sandboxed commands, and a deny over a read-only folder would also close
        // the writable folders inside it (deny wins); read-only folders reach commands through `allowRead` instead.
        additionalDirectories = (sandbox == nil ? profile.extraRoots : profile.extraRoots.filter(\.writable)).map(\.path)
        if let cap = profile.subagentRole {
            // A capped worker gets no scratch writes: the parent's edit mode would widen them beyond the scratch folder.
            var capped = AgentRoleCatalog.preset(cap).profile.effective; capped.scratch = nil
            subagentTools = Self.toolList(capped).map { $0.filter { $0 != "SendMessage" } }
        } else { subagentTools = [] }
        delegation = profile.subagentRole != nil
        inspectsCommands = profile.shell == .on && !unrestricted && (!profile.commandInspection.isEmpty || !profile.network)
    }

    /// Built-in tools for a profile; nil keeps every tool (unrestricted roles).
    static func toolList(_ profile: AgentPermissionProfile) -> [String]? {
        guard profile.filesystem != .unrestricted else { return nil }
        var list = readTools
        switch profile.filesystem {
        case .readOnly: if profile.scratch != nil { list += editTools }
        default: list += editTools
        }
        if profile.shell == .on { list.append("Bash") }
        if profile.network { list += fetchTools } else if profile.webSearch { list.append("WebSearch") }
        // `SendMessage` continues a sub-agent (new instructions, a resumed finished one); the send hook limits its targets.
        if profile.subagentRole != nil { list += ["Agent", "SendMessage"] }
        // `Skill` only loads a skill's instructions into the turn; the tools the skill then uses keep this list's limits.
        // `AskUserQuestion` is excluded (D5): clarifying questions use plain text in chat per `AgentAutonomy`.
        list.append("Skill")
        return list
    }
    /// `permissions` for `--settings`; nil when the launch carries none.
    var settings: JSONValue? {
        var permissions: [String: JSONValue] = [:]
        if !allowRules.isEmpty { permissions["allow"] = .array(allowRules.map(JSONValue.string)) }
        if !denyRules.isEmpty { permissions["deny"] = .array(denyRules.map(JSONValue.string)) }
        if !askRules.isEmpty { permissions["ask"] = .array(askRules.map(JSONValue.string)) }
        if !additionalDirectories.isEmpty { permissions["additionalDirectories"] = .array(additionalDirectories.map(JSONValue.string)) }
        return permissions.isEmpty ? nil : .object(["permissions": .object(permissions)])
    }
    /// `hooks` for the control-protocol `initialize`; the app answers each callback with the role's decision.
    var hooks: JSONValue {
        var matchers: [JSONValue] = []
        if inspectsCommands || audit {
            matchers.append(.object(["matcher": .string("Bash"), "hookCallbackIds": .array([.string(Self.hookCallback)]), "timeout": .number(600)]))
        }
        // Unrestricted roles keep the CLI's full SendMessage, other sessions included.
        if delegation, tools != nil {
            matchers.append(.object(["matcher": .string("SendMessage"), "hookCallbackIds": .array([.string(Self.sendCallback)]), "timeout": .number(60)]))
        }
        return matchers.isEmpty ? .null : .object(["PreToolUse": .array(matchers)])
    }

    /// The `sandbox` flag setting: the home folder is closed to commands except the chat's folder, the project's
    /// roots and presets and `extraReads` (the app's own files a command needs, such as skill scripts). Temporary
    /// folders stay writable. Commands outside the sandbox stay possible but reach `permission()` (see `trusts`).
    /// No `excludedCommands`: Claude Code (2.1.292 `shouldUseSandbox`) then sandboxes every Bash command unless the
    /// call sets `dangerouslyDisableSandbox`, so that input field alone is the CLI's own sandbox decision.
    func sandboxSettings(cwd: String?, extraReads: [String] = [], extraWrites: [String] = []) -> JSONValue? {
        // A nested Seatbelt under nono cannot start; the outer boundary stays (invariant 8, B1 probe check 5).
        if boundary { return .object(["enabled": .bool(false)]) }
        guard let sandbox else { return nil }
        func unique(_ values: [String]) -> [String] { var seen = Set<String>(); return values.filter { !$0.isEmpty && seen.insert($0).inserted } }
        // Access-set sockets (Docker): the CLI's `network.allowUnixSockets` (macOS only, paths) and a read grant of the socket
        // file itself; both the given path and its link target, since Seatbelt checks the resolved one.
        let sockets = unique((sandbox.unixSockets ?? []).flatMap { path -> [String] in
            let expanded = path.hasPrefix("~/") ? NSHomeDirectory() + path.dropFirst(1) : path
            let resolved = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
            return [expanded, resolved]
        })
        let write = unique([cwd].compactMap { $0 } + sandbox.write + ["/private/tmp"] + extraWrites)
        let read = unique(write + sandbox.read + extraReads + sockets)
        let filesystem: [String: JSONValue] = ["denyRead": .array([.string("~/")]),
                                               "allowRead": .array(read.map(JSONValue.string)),
                                               "allowWrite": .array(write.map(JSONValue.string))]
        // `*` keeps the network open for roles that have it; the CLI's proxy then passes every host.
        var network: [String: JSONValue] = ["allowedDomains": .array(profile.network ? [.string("*")] : []),
                                            "allowLocalBinding": .bool(profile.network)]
        if !sockets.isEmpty { network["allowUnixSockets"] = .array(sockets.map(JSONValue.string)) }
        return .object(["enabled": .bool(true), "failIfUnavailable": .bool(true), "autoAllowBashIfSandboxed": .bool(true),
                        "allowUnsandboxedCommands": .bool(true),
                        "filesystem": .object(filesystem), "network": .object(network)])
    }
    /// Existing project command grants are evaluated by the shared deterministic policy; `cwd` is the session's
    /// working directory, the project that owns relative trusted scripts.
    func trusts(_ command: String, cwd: String? = nil) -> Bool { AgentCommandPolicy(profile).trusts(command, cwd: cwd) }
    /// Ledger reason a command is not trusted (`AgentCommandPolicy.TrustRejection`), nil when it is trusted.
    func trustRejection(_ command: String, cwd: String? = nil) -> String? {
        let policy = AgentCommandPolicy(profile)
        if let reason = policy.trustRejection(command, cwd: cwd) { return reason }
        return policy.trusts(command, cwd: cwd) ? nil : "untrusted"
    }
    enum CommandDecision: Equatable { case allow, ask, deny(String) }
    /// Inspection of one shell command against the role: deny-list first, then the network list, then the ask-list.
    /// A recursive delete whose every target stays inside the project, a writable root or a temporary folder is not asked.
    func inspect(command: String, cwd: String? = nil) -> CommandDecision { inspection(command: command, cwd: cwd).decision }
    /// `inspect` with the ledger reason of a non-allow answer: `denyList`, `network`, `askList`, or `roleAsk` for an ask-list
    /// hit under the external boundary (asked, or refused in an unattended run). `temporaryRoot` is the worker's own `TMPDIR`.
    /// `allowSettingsProposal` is false for an agent without a proposal folder (the coding worker).
    func inspection(command: String, cwd: String? = nil, temporaryRoot: String? = nil, allowSettingsProposal: Bool = true) -> (decision: CommandDecision, reason: String?) {
        switch AgentCommandPolicy.inspectRestriction(command: command, profile: profile, cwd: cwd, boundary: boundary,
                                                     temporaryRoot: boundary ? temporaryRoot : nil) {
        case .allow: return (.allow, nil)
        case .deny(let hit): return (.deny(ClaudeIntegration.roleDenyRefusal(hit, allowSettingsProposal: allowSettingsProposal)), "denyList")
        case .network(let hit): return (.deny(L10n.text("Роль без сети: \(hit)", "The role has no network: \(hit)")), "network")
        case .ask:
            let refusal = boundary ? ClaudeIntegration.unattendedAskListRefusal()
                : ClaudeIntegration.unattendedRefusal(allowSettingsProposal: allowSettingsProposal)
            return (profile.approvals == .ask && !scheduled ? .ask : .deny(refusal), boundary ? "roleAsk" : "askList")
        }
    }

    /// Whether a file tool must not open `path` because it is a secret env file under the external boundary. Open: templates,
    /// and reading the project's own development files when the profile has them. Closed: any write, dependencies
    /// (`node_modules`), the project's extra folders and every other suffix. The names before and after links both count.
    func closesEnvFile(_ path: String, writing: Bool, cwd: String) -> Bool {
        guard boundary else { return false }
        let absolute = path.hasPrefix("/") ? path : cwd + "/" + path
        let real = ClaudeIntegration.canonicalPath(absolute)
        let names = [absolute, real ?? absolute].map { ($0 as NSString).lastPathComponent }
        let secrets = names.filter { ProjectSecretFiles.isSecret($0.lowercased()) }
        guard !secrets.isEmpty else { return false }
        guard !writing, profile.developmentEnvFiles == true, secrets.allSatisfy(ProjectSecretFiles.isDevelopment),
              let real, let project = ClaudeIntegration.canonicalPath(cwd), real.hasPrefix(project + "/"),
              !real.dropFirst(project.count).lowercased().split(separator: "/").contains("node_modules") else { return true }
        return readableRoots.compactMap(ClaudeIntegration.canonicalPath).contains { $0.hasPrefix(project + "/") && real.hasPrefix($0 + "/") }
    }

    /// Tools the app answers `can_use_tool` for; anything else is unsupported and denied.
    func permits(tool name: String) -> Bool {
        if name.hasPrefix(ClaudeIntegration.connectorToolPrefix) { return connectors }
        if name.hasPrefix("mcp__" + MailBroker.serverName + "__") { return connectors }
        if name.hasPrefix("mcp__switchboard_browser__") { return profile.browser != .off }
        if name.hasPrefix("mcp__" + ClaudeIntegration.userChromeServerName + "__") { return userChrome }
        if name.hasPrefix("mcp__" + ChatDirectory.serverName + "__") { return true }
        if projectServer(of: name) != nil { return true }
        guard let tools else { return true }
        return tools.contains(name)
    }
    /// The approved project server a tool belongs to (`mcp__<server>__<tool>`), or nil.
    func projectServer(of tool: String) -> String? {
        (profile.mcpServers ?? [:]).keys.first { tool.hasPrefix("mcp__" + $0 + "__") }
    }
    /// Roots the role may read (all) and write (writable ones); the project itself is implied.
    var readableRoots: [String] { profile.extraRoots.map(\.path) }
    var writableRoots: [String] { profile.extraRoots.filter(\.writable).map(\.path) }

    static let mediaExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "tif", "tiff", "bmp", "pdf"]
    /// Files any role reads without a prompt: the user's attachments in the app's own home, and screenshots or PDFs
    /// in temporary folders (where agents save their own captures). Reading only; writes keep the role's roots.
    static func isAttachment(_ path: String, attachments: [String] = attachmentRoots) -> Bool {
        // A relative path would resolve against the root being tested, not against the chat's folder.
        guard path.hasPrefix("/") else { return false }
        if attachments.contains(where: { ClaudeIntegration.isWithinProject(path, cwd: $0) }) { return true }
        guard mediaExtensions.contains((path as NSString).pathExtension.lowercased()) else { return false }
        let temporary = ["/tmp", "/var/folders"] + [ProcessInfo.processInfo.environment["TMPDIR"]].compactMap { $0 }
        return temporary.contains { ClaudeIntegration.isWithinProject(path, cwd: $0) }
    }
    /// Files in the user's shared skill folders, which any role reads without a prompt. Reading only, like `isAttachment`.
    static func isSharedSkill(_ path: String, home: URL = FileManager.default.homeDirectoryForCurrentUser, manager: FileManager = .default) -> Bool {
        guard path.hasPrefix("/") else { return false }
        return SkillCatalog.sharedSkillReadRoots(home: home, manager: manager).contains { ClaudeIntegration.isWithinProject(path, cwd: $0) }
    }
    /// Temporary folders a sandboxed command may write (`/private/tmp`, the user's `/private/var/folders` ones).
    static var temporaryRoots: [String] { ["/private/tmp"] + ClaudeIntegration.userTemporaryFolders }
    static var attachmentRoots: [String] {
        DroppedFiles.attachmentDirectories.map(\.path)
    }
}

extension ClaudeIntegration {
    /// The app's own files a sandboxed command still reads: the CLI's shell snapshots, skill scripts (the plugin folder
    /// and the folders its links point to; the sandbox checks resolved paths), shared skills and the user's attachments.
    static func sandboxReads(home: URL?, skills: String?, userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
                             manager: FileManager = .default) -> [String] {
        var result = ClaudeLaunchPolicy.attachmentRoots
        if let home { result += ["shell-snapshots", "session-env"].map { home.appendingPathComponent($0, isDirectory: true).path } }
        if let skills {
            result.append(skills)
            for entry in (try? manager.contentsOfDirectory(atPath: skills)) ?? [] {
                let link = URL(fileURLWithPath: skills).appendingPathComponent(entry).appendingPathComponent("skills")
                let target = link.resolvingSymlinksInPath().path
                if target != link.path { result.append(target) }
            }
        }
        for path in SkillCatalog.sharedSkillReadRoots(home: userHome, manager: manager) where !result.contains(path) { result.append(path) }
        return result
    }
    /// The user's per-boot temporary and cache folders under /var/folders (compilers keep module caches there).
    static var userTemporaryFolders: [String] {
        [_CS_DARWIN_USER_TEMP_DIR, _CS_DARWIN_USER_CACHE_DIR].compactMap { name in
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
            guard confstr(name, &buffer, buffer.count) > 0, let resolved = realpath(buffer, nil) else { return nil }
            defer { free(resolved) }
            let path = String(cString: resolved)
            return path.hasPrefix("/private/var/folders/") ? path : nil
        }
    }
}

extension ProjectAgents {
    /// `--agents` definitions capped to `tools`: a subagent never exceeds the role's cap, whatever its file says.
    public static func capped(_ definitions: JSONValue, to tools: [String]) -> JSONValue {
        var capped: [String: JSONValue] = [:]
        for (name, value) in definitions.object {
            var definition = value.object
            let own = definition["tools"]?.array.compactMap(\.string)
            let kept = (own ?? tools).filter { tools.contains($0) }
            definition["tools"] = .array(kept.map(JSONValue.string))
            let blocked = ["Bash", "Write", "Edit", "Agent", "WebFetch", "WebSearch"].filter { !tools.contains($0) }
            let disallowed = Set(definition["disallowedTools"]?.array.compactMap(\.string) ?? []).union(blocked)
            definition["disallowedTools"] = .array(disallowed.sorted().map(JSONValue.string))
            capped[name] = .object(definition)
        }
        return .object(capped)
    }
}

/// Claude permission-rule globs for tool names (`mcp__claude_ai_*__*send*`): `*` matches any run of characters.
enum ClaudeToolRule {
    static func matches(_ name: String, _ pattern: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return name == pattern }
        var position = name.startIndex
        for (index, part) in parts.enumerated() {
            if part.isEmpty { continue }
            if index == 0 { guard name.hasPrefix(part) else { return false }; position = name.index(position, offsetBy: part.count); continue }
            if index == parts.count - 1 { return name[position...].hasSuffix(part) }
            guard let range = name.range(of: part, range: position..<name.endIndex) else { return false }
            position = range.upperBound
        }
        return true
    }
}
