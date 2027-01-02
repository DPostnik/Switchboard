import Foundation
import AgentContract

/// A named permission profile. Presets cover the observed workloads (`docs/agent-roles-plan.md`, 4.2);
/// a project fills in its extra roots and cookie sites when the role is resolved.
public struct AgentRole: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var titleRU: String
    public var titleEN: String
    public var summaryRU: String
    public var summaryEN: String
    public var profile: AgentPermissionProfile
    public var builtin: Bool
    /// Whether the project's declared extra roots apply; the editor stays strictly inside the project.
    public var acceptsExtraRoots: Bool
    public init(id: String, titleRU: String, titleEN: String, summaryRU: String, summaryEN: String, profile: AgentPermissionProfile, builtin: Bool = true, acceptsExtraRoots: Bool = true) {
        self.id = id; self.titleRU = titleRU; self.titleEN = titleEN; self.summaryRU = summaryRU; self.summaryEN = summaryEN
        self.profile = profile; self.builtin = builtin; self.acceptsExtraRoots = acceptsExtraRoots
    }
    /// A profile this build cannot read (`AgentPermissionProfile` stays strict) becomes `unreadableProfile` as a whole:
    /// one replaced dimension could widen the others. The role, its chats and the rest of the state stay readable.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        titleRU = try container.decode(String.self, forKey: .titleRU)
        titleEN = try container.decode(String.self, forKey: .titleEN)
        summaryRU = try container.decode(String.self, forKey: .summaryRU)
        summaryEN = try container.decode(String.self, forKey: .summaryEN)
        builtin = try container.decode(Bool.self, forKey: .builtin)
        acceptsExtraRoots = try container.decode(Bool.self, forKey: .acceptsExtraRoots)
        do { profile = try container.decode(AgentPermissionProfile.self, forKey: .profile) } catch is DecodingError {
            profile = Self.unreadableProfile
            decoder.recordDowngrade()
        }
    }
    public static let unreadableProfile = AgentPermissionProfile(filesystem: .readOnly, network: false, webSearch: false, shell: .off, projectWrites: .ask,
                                                          browser: .off, connectors: .off, cookieImport: .none, approvals: .blocked)
    public func title(language: AppLanguage = L10n.language) -> String { L10n.text(titleRU, titleEN, language: language) }
    public var title: String { title() }
    public func summary(language: AppLanguage = L10n.language) -> String { L10n.text(summaryRU, summaryEN, language: language) }
    public var summary: String { summary() }
    /// The permission vocabulary the rest of the app and the phone still understand.
    public var legacyAccessMode: AccessMode { profile.effective.isUnrestricted ? .fullAccess : .standard }
    /// Roles ordered by reach; a scheduled job can never select one above the project default.
    public var rank: Int { AgentRoleID.order.firstIndex(of: id) ?? AgentRoleID.order.count }

    /// The profile for one project: extra roots, cookie sites and approved MCP servers come from the project, never from the agent.
    /// `sharedRoots` are the app-level folders for every project (`SavedState.sharedRoots`); they join the project's own
    /// folders for roles that accept extra roots and never reach the Editor or the Reader.
    /// `catalog` finds the project's own role, which `autonomyNoSecrets` narrows.
    public func profile(for project: Project, sharedRoots: [AgentPermissionProfile.Root] = [],
                        catalog: AgentRoleCatalog = AgentRoleCatalog()) -> AgentPermissionProfile {
        if AgentRoleID.hasFixWorkerProfile(id) { return fixWorkerProfile(for: project) }
        if id == AgentRoleID.autonomyNoSecrets { return noSecretsProfile(for: project, catalog: catalog) }
        if id == AgentRoleID.autonomyBacklogWorker { return backlogWorkerProfile(for: project, catalog: catalog) }
        if id == AgentRoleID.autonomyBacklogWorkerOffline { return offlineBacklogWorkerProfile(for: project, catalog: catalog) }
        var result = profile
        // Only the SSH add-on of one chat fills the targets (`profile(for:addOns:)`); a stored profile cannot.
        result.commandSandbox?.sshTargets = nil
        if case .project = result.filesystem {
            let roots = acceptsExtraRoots ? SharedRoots.merged(project: project, shared: sharedRoots) : []
            result.filesystem = .project(extraRoots: roots)
            // Commands of a role with a shell are confined to the project, its folders and its presets.
            if result.shell == .on { result.commandSandbox = project.commandSandbox(extraRoots: roots) }
        }
        if project.developmentEnvFiles == false { result.developmentEnvFiles = nil }
        if result.network {
            let domains = AllowedDomainRule.usable(project.allowedDomains ?? [])
            result.allowedDomains = domains.isEmpty ? nil : domains
        }
        if case .sites = result.cookieImport {
            result.cookieImport = .sites((project.cookieSites ?? []).map { $0.lowercased() })
        }
        result.mcpServers = project.mcpServers.flatMap { $0.isEmpty ? nil : $0 }
        return result
    }
    /// The project profile widened by the chat's add-ons; the rest of the role stays as it is.
    /// The Overview coordinator (`coordinator`, user decision 2026-12-26; also `Chat.isWakeupAudit`) is a strict Reader whatever this role, the project
    /// and the app settings grant: also no research folder and no connectors. It acts through the app's own chat tools.
    public func profile(for project: Project, addOns: Set<RoleAddOn>, sharedRoots: [AgentPermissionProfile.Root] = [],
                        coordinator: Bool = false, catalog: AgentRoleCatalog = AgentRoleCatalog()) -> AgentPermissionProfile {
        if coordinator {
            var own = project
            own.extraRoots = nil; own.keychainItems = nil; own.proxyCredentials = nil; own.sshTargets = nil
            var result = AgentRoleCatalog.preset(AgentRoleID.reader).profile(for: own)
            result.scratch = nil; result.connectors = .off
            return result
        }
        var result = profile(for: project, sharedRoots: sharedRoots, catalog: catalog)
        if AgentRoleID.isAutonomousBacklogWorker(id) || AgentRoleID.hasFixWorkerProfile(id) || id == AgentRoleID.autonomyNoSecrets { return result }
        for addOn in addOns { addOn.apply(to: &result) }
        if addOns.contains(.ssh), !id.hasPrefix(AgentRoleID.internalPrefix), result.shell == .on, result.network, result.commandSandbox != nil {
            result.commandSandbox?.sshTargets = SSHTargetRule.usable(project.sshTargets ?? [])
        }
        return result
    }
    /// Access sets that reach a sign-in or the Keychain; the autonomous workers never get them or their commands.
    static let fixWorkerExcludedPresets = ["github", "apple-signing"]
    private static let fixWorkerExcludedCommands = fixWorkerExcludedPresets.compactMap(AccessPresetCatalog.preset).flatMap(\.unsandboxed)
    /// The same for the text of a command: without the access set it would still run, only without the sign-in.
    static let workerDeniedCommands = ["git push", "gh ", "codesign"]
    /// The autonomous worker gets its own project folder and toolchain sets only: nothing the user granted to the project for
    /// attended work (folders, credentials, sockets, MCP servers), no network, and always the command sandbox.
    private func fixWorkerProfile(for project: Project) -> AgentPermissionProfile {
        // Audit mode runs unrestricted, so a stored profile with it is refused like one this build cannot read.
        guard case .project = profile.filesystem, !profile.audit else { return Self.unreadableProfile }
        var own = project
        own.commandSandbox = true
        own.accessPresets = project.accessPresets?.filter { !Self.fixWorkerExcludedPresets.contains($0) }
        own.keychainItems = nil; own.proxyCredentials = nil; own.sshTargets = nil
        var result = profile
        result.filesystem = .project(extraRoots: [])
        result.network = false; result.webSearch = false; result.allowedDomains = nil
        result.browser = .off; result.connectors = .off; result.cookieImport = .none
        result.subagentRole = nil; result.mcpServers = nil; result.developmentEnvFiles = nil
        result.commandSandbox = result.shell == .on ? own.commandSandbox(extraRoots: []) : nil
        // A daemon socket would reach the network and other folders past the sandbox.
        result.commandSandbox?.unixSockets = nil
        result.commandSandbox?.removeTrusted(Self.fixWorkerExcludedCommands)
        return result
    }

    /// Access sets with a sign-in, a certificate or a daemon that reaches past the sandbox. `github` stays: its broker is apart
    /// from the project's Keychain items (user decision 2026-12-26).
    static let noSecretsExcludedPresets = ["apple-signing", "docker", "vercel"]
    /// `docker` and `vercel` trust no command themselves, but the project may; `security` reads the Keychain.
    private static let noSecretsExcludedCommands = noSecretsExcludedPresets.compactMap(AccessPresetCatalog.preset).flatMap(\.unsandboxed)
        + ["docker", "vercel", "security"]

    /// The project's chat role that `autonomyNoSecrets` narrows; nil when it may not be narrowed. A role this catalog lacks also
    /// gives nil, because the fallback of `Project.chatRole` may be wider than the role the user chose.
    private static func noSecretsBase(for project: Project, catalog: AgentRoleCatalog) -> AgentRole? {
        guard project.chatRoleID == nil || catalog.role(project.chatRoleID) != nil else { return nil }
        let base = project.chatRole(catalog)
        guard base.id != AgentRoleID.fullOperator, !base.id.hasPrefix(AgentRoleID.internalPrefix), !base.profile.effective.isUnrestricted,
              !base.profile.audit, base.profile != unreadableProfile else { return nil }
        return base
    }
    /// The project's own chat role without everything that reaches a secret or a folder outside the project. It never grants
    /// more than that role.
    private func noSecretsProfile(for project: Project, catalog: AgentRoleCatalog) -> AgentPermissionProfile {
        guard profile != Self.unreadableProfile, !profile.effective.isUnrestricted, !profile.audit,
              let base = Self.noSecretsBase(for: project, catalog: catalog) else { return Self.unreadableProfile }
        var own = project
        own.commandSandbox = true
        own.accessPresets = project.accessPresets?.filter { !Self.noSecretsExcludedPresets.contains($0) }
        own.extraRoots = nil; own.keychainItems = nil; own.proxyCredentials = nil; own.sshTargets = nil
        var result = base.profile(for: own)
        let readOnly = result.filesystem == .readOnly
        result.filesystem = readOnly ? .readOnly : .project(extraRoots: [])
        result.browser = .off; result.connectors = .off; result.cookieImport = .none
        result.subagentRole = nil; result.mcpServers = nil; result.developmentEnvFiles = nil
        if !result.network { result.allowedDomains = nil }
        result.commandSandbox = result.shell == .on ? own.commandSandbox(extraRoots: []) : nil
        // The sandbox of the project may write its folder; a read-only role may not.
        if readOnly { result.commandSandbox?.write = [] }
        result.commandSandbox?.unixSockets = nil
        result.commandSandbox?.removeTrusted(Self.noSecretsExcludedCommands)
        return result
    }

    /// The project's own chat role for a backlog task without the user (user decision D1, 2026-12-27): no GitHub or signing sign-in,
    /// connectors, add-ons or folders shared by every project, so only the app or the user can push. A project with secrets starts
    /// from `noSecretsProfile`. A role that cannot do the work inside a sandbox closes it.
    private func backlogWorkerProfile(for project: Project, catalog: AgentRoleCatalog) -> AgentPermissionProfile {
        guard profile != Self.unreadableProfile, !profile.effective.isUnrestricted, !profile.audit, project.usesCommandSandbox,
              let base = Self.noSecretsBase(for: project, catalog: catalog), base.profile.filesystem != .readOnly, base.profile.shell != .off else { return Self.unreadableProfile }
        var own = project
        own.accessPresets = project.accessPresets?.filter { !Self.fixWorkerExcludedPresets.contains($0) }
        own.sshTargets = nil
        let hasSecrets = project.keychainItems?.isEmpty == false || project.proxyCredentials?.isEmpty == false
        var result = hasSecrets ? noSecretsProfile(for: own, catalog: catalog) : base.profile(for: own)
        guard result != Self.unreadableProfile else { return result }
        result.connectors = .off
        // The user's own Chrome is an add-on (`RoleAddOn.userChrome`), also when a custom role includes it.
        if result.browser == .appAndUserChrome { result.browser = .app }
        // Only a role with a shell has a sandbox compiled from the project; a stored one could hold secrets.
        if result.shell != .on { result.commandSandbox = nil }
        result.commandSandbox?.removeTrusted(Self.fixWorkerExcludedCommands)
        result.commandInspection.deny += Self.workerDeniedCommands.filter { !result.commandInspection.deny.contains($0) }
        return result
    }

    /// The backlog worker without network: closed for the same base roles as `backlogWorkerProfile`, and with nothing that
    /// `fixWorkerProfile` or `noSecretsProfile` takes away, also in a project without secrets.
    private func offlineBacklogWorkerProfile(for project: Project, catalog: AgentRoleCatalog) -> AgentPermissionProfile {
        let standard = backlogWorkerProfile(for: project, catalog: catalog)
        guard standard != Self.unreadableProfile else { return standard }
        var own = project
        own.accessPresets = project.accessPresets?.filter { !Self.fixWorkerExcludedPresets.contains($0) }
        var result = noSecretsProfile(for: own, catalog: catalog)
        guard result != Self.unreadableProfile else { return result }
        result.network = false; result.webSearch = false; result.allowedDomains = nil
        result.commandSandbox?.removeTrusted(Self.fixWorkerExcludedCommands)
        result.commandInspection = standard.commandInspection
        return result
    }

    /// The project's folders that `autonomyNoSecrets` closes.
    public static func strippedExtraRoots(for project: Project) -> [AgentPermissionProfile.Root] {
        (project.extraRoots ?? []).filter { $0.path.hasPrefix("/") }
    }
    /// What `autonomyNoSecrets` takes away from this project's chats, for the user; nil when it takes nothing away or may not run.
    public static func noSecretsStrippedSummary(for project: Project, catalog: AgentRoleCatalog = AgentRoleCatalog(),
                                                language: AppLanguage = L10n.language) -> String? {
        guard let base = noSecretsBase(for: project, catalog: catalog) else { return nil }
        let access = base.profile(for: project)
        var parts: [String] = []
        func add(_ russian: String, _ english: String, count: Int) {
            if count > 0 { parts.append(L10n.text("\(russian): \(count)", "\(english): \(count)", language: language)) }
        }
        add("элементы Связки ключей", "Keychain items", count: project.keychainItems?.count ?? 0)
        add("прокси-ключи", "proxy credentials", count: project.proxyCredentials?.count ?? 0)
        add("внешние папки", "extra folders", count: access.extraRoots.count)
        add("MCP-серверы проекта", "project MCP servers", count: access.mcpServers?.count ?? 0)
        if access.developmentEnvFiles == true { parts.append(L10n.text("файлы .env*", ".env* files", language: language)) }
        if access.browser != .off { parts.append(L10n.text("браузер", "the browser", language: language)) }
        if access.connectors != .off { parts.append(L10n.text("коннекторы", "connectors", language: language)) }
        parts += project.resolvedAccessPresets.filter { noSecretsExcludedPresets.contains($0.id) }.map { $0.title(language: language) }
        parts += RoleAddOn.projectDefaultCases.filter { project.chatRoleAddOns?.contains($0.rawValue) == true }.map { $0.title(language: language) }
        guard !parts.isEmpty else { return nil }
        return L10n.text("Недоступно в этом запуске: ", "Not available in this run: ", language: language) + parts.joined(separator: ", ") + "."
    }
}

extension AgentPermissionProfile.CommandSandbox {
    /// Drops trusted commands that overlap with `excluded`, either way round: "git" would also trust "git push".
    fileprivate mutating func removeTrusted(_ excluded: [String]) {
        func words(_ command: String) -> [String] { command.split(whereSeparator: \.isWhitespace).map(String.init) }
        let excluded = excluded.map(words)
        unsandboxed.removeAll { command in
            var words = words(command)
            if let executable = words.first { words[0] = (executable as NSString).lastPathComponent }
            return excluded.contains { $0.starts(with: words) || words.starts(with: $0) }
        }
    }
}

/// An extra permission a chat adds to its role instead of switching to a wider one.
public enum RoleAddOn: String, Codable, CaseIterable, Identifiable, Sendable {
    /// claude.ai connectors (Gmail, Calendar…): reads run silently, sends and other writes are asked.
    case mail
    /// The user's own Chrome next to the app's browser.
    case userChrome
    /// Mediated `ssh` to the project's targets (`SSHTargetRule`). Chat-only: never a project default, never in a handoff.
    case ssh

    /// The add-ons a project, a handoff card or a plan step may set.
    public static let projectDefaultCases: [RoleAddOn] = [.mail, .userChrome]
    public var id: String { rawValue }
    public func title(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .mail: L10n.text("Почта и коннекторы", "Mail and connectors", language: language)
        case .userChrome: L10n.text("Мой Chrome", "My Chrome", language: language)
        case .ssh: L10n.text("SSH-доступ", "SSH access", language: language)
        }
    }
    public var title: String { title() }
    /// The SF Symbol the role chip shows after the role's name.
    public var symbol: String {
        switch self {
        case .mail: "envelope"
        case .userChrome: "globe"
        case .ssh: "terminal"
        }
    }
    public func summary(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .mail: L10n.text("Gmail, Календарь и другие коннекторы: чтение без вопросов, отправка и изменения с подтверждением.",
                              "Gmail, Calendar and other connectors: reads without prompts, sends and changes ask first.", language: language)
        case .userChrome: L10n.text("Агент может работать в вашем Chrome, где вы уже вошли на сайты.",
                                    "The agent can work in your Chrome, where you are already signed in to sites.", language: language)
        case .ssh: L10n.text("Агент может выполнять команды на SSH-серверах из настроек проекта. Ключи ему не видны. Действует только в этом чате.",
                             "The agent can run commands on the SSH servers from the project settings. It cannot see the keys. Applies to this chat only.", language: language)
        }
    }
    public var summary: String { summary() }
    /// Widens only; a role that already allows more keeps it.
    public func apply(to profile: inout AgentPermissionProfile) {
        switch self {
        case .mail: if profile.connectors == .off || profile.connectors == .read { profile.connectors = .askWrites }
        case .userChrome: profile.browser = .appAndUserChrome
        case .ssh: break  // The targets come from the project: `AgentRole.profile(for:addOns:)`.
        }
    }
}

public enum AgentRoleID {
    public static let reader = "reader", editor = "editor", developer = "developer", routineOperator = "routine-operator", fullOperator = "operator"
    /// Internal: only the app starts chats with it.
    public static let autonomyFixWorker = "autonomy-fix-worker"
    /// Internal: the project's own chat role without secrets, outside folders and browser, for launches of the coordinator.
    public static let autonomyNoSecrets = "autonomy-no-secrets"
    /// Internal: the project's own chat role without a way to push or sign, for one backlog task.
    public static let autonomyBacklogWorker = "autonomy-backlog-worker"
    /// Internal: `autonomyBacklogWorker` without network, secrets, outside folders and browser (`Project.usesOfflineBacklogWorker`).
    public static let autonomyBacklogWorkerOffline = "autonomy-backlog-worker-offline"
    public static func isAutonomousBacklogWorker(_ id: String?) -> Bool { id == autonomyBacklogWorker || id == autonomyBacklogWorkerOffline }
    /// Internal: resolves a conflict between a parked branch and `main`, with the limits of `autonomyFixWorker`.
    public static let autonomyBatchIntegrator = "autonomy-batch-integrator"
    /// Internal: makes the video guide of a published feature, with the limits of `autonomyFixWorker`.
    public static let autonomyVideoGuideWorker = "autonomy-video-guide-worker"
    /// Roles with only the project folder and its commands (`AgentRole.fixWorkerProfile`).
    public static func hasFixWorkerProfile(_ id: String?) -> Bool { id == autonomyFixWorker || id == autonomyBatchIntegrator || id == autonomyVideoGuideWorker }
    /// Internal roles of any build start with this.
    static let internalPrefix = "autonomy-"
    public static let order = [reader, editor, developer, routineOperator, fullOperator]
}

public struct AgentRoleCatalog: Codable, Hashable, Sendable {
    public var custom: [AgentRole]
    public init(custom: [AgentRole] = []) { self.custom = custom }

    public static let presets: [AgentRole] = [
        AgentRole(id: AgentRoleID.reader, titleRU: "Читатель", titleEN: "Reader",
                  summaryRU: "Чтение, поиск в сети и браузер приложения без подтверждений. Записывает только в папку research внутри проекта.",
                  summaryEN: "Reads, searches the web and uses the app browser without prompts. Writes only to the research folder inside the project.",
                  profile: .init(filesystem: .readOnly, network: true, webSearch: true, shell: .off, projectWrites: .silent, browser: .app,
                                 connectors: .read, cookieImport: .any, approvals: .never, subagentRole: AgentRoleID.reader, scratch: "research")),
        AgentRole(id: AgentRoleID.editor, titleRU: "Редактор", titleEN: "Editor",
                  summaryRU: "Правит файлы проекта без подтверждений. Без команд (Claude) и без сети.",
                  summaryEN: "Edits project files without prompts. No commands (Claude), no network.",
                  profile: .workspace(), acceptsExtraRoots: false),
        AgentRole(id: AgentRoleID.developer, titleRU: "Разработчик", titleEN: "Developer",
                  summaryRU: "Проект и объявленные папки, команды, сборка и сеть. Читает dev-файлы .env проекта, если это не выключено в его настройках. Системные команды запрещены, опасные спрашивают.",
                  summaryEN: "The project and declared folders, commands, builds and network. Reads the project's development .env files unless its settings turn this off. System commands are denied, destructive ones ask.",
                  profile: .init(filesystem: .project(extraRoots: []), network: true, webSearch: true, shell: .on, projectWrites: .silent, browser: .app,
                                 connectors: .off, cookieImport: .any, approvals: .ask,
                                 commandInspection: .init(deny: ["sudo ", "launchctl ", "defaults write", "security ", "diskutil ", "git push --force", "git push -f", "osascript"],
                                                          ask: ["rm -rf", "rm -fr", "rm -r ", "git reset --hard", "git clean"]),
                                 subagentRole: AgentRoleID.developer, developmentEnvFiles: true)),
        AgentRole(id: AgentRoleID.routineOperator, titleRU: "Оператор рутин", titleEN: "Routine operator",
                  summaryRU: "Для заданий по расписанию: браузер приложения, команды без системных, коннекторы по умолчанию выключены. Действия вне роли откладываются, запуск не ждёт.",
                  summaryEN: "For scheduled jobs: app browser, commands without system changes, connectors off by default. Actions outside the role are deferred; a run never waits.",
                  profile: .init(filesystem: .project(extraRoots: []), network: true, webSearch: true, shell: .on, projectWrites: .silent, browser: .app,
                                 connectors: .off, cookieImport: .sites([]), approvals: .blocked,
                                 commandInspection: .init(deny: ["sudo ", "launchctl ", "defaults write", "security ", "diskutil ", "git push --force", "git push -f", "osascript"], denyRootRemoval: true),
                                 subagentRole: AgentRoleID.reader, audit: true)),
        AgentRole(id: AgentRoleID.fullOperator, titleRU: "Оператор", titleEN: "Operator",
                  summaryRU: "Полный доступ без подтверждений: команды, сеть, коннекторы, Chrome пользователя. Только для этого чата.",
                  summaryEN: "Full access without prompts: commands, network, connectors, the user's Chrome. For this chat only.",
                  profile: .unrestricted)
    ]

    /// Roles the app itself assigns. No picker, project setting or scheduled job offers them.
    public static let internalRoles: [AgentRole] = [
        AgentRole(id: AgentRoleID.autonomyFixWorker, titleRU: "Автоисправление", titleEN: "Autonomous fix",
                  summaryRU: "Служебная роль Switchboard: правит только файлы проекта и запускает проверки. Без сети, браузера, коннекторов и секретов.",
                  summaryEN: "Internal Switchboard role: edits only project files and runs checks. No network, browser, connectors or secrets.",
                  profile: .init(filesystem: .project(extraRoots: []), network: false, webSearch: false, shell: .on, projectWrites: .silent, browser: .off,
                                 connectors: .off, cookieImport: .none, approvals: .ask,
                                 commandInspection: .init(deny: preset(AgentRoleID.developer).profile.commandInspection.deny + AgentRole.workerDeniedCommands,
                                                          ask: preset(AgentRoleID.developer).profile.commandInspection.ask)),
                  acceptsExtraRoots: false),
        // Its rights come from the project's chat role (`AgentRole.noSecretsProfile`); the profile here only bounds what that can be.
        AgentRole(id: AgentRoleID.autonomyNoSecrets, titleRU: "Без секретов", titleEN: "No secrets",
                  summaryRU: "Служебная роль Switchboard: роль проекта без Связки ключей, внешних папок, файлов .env, браузера и коннекторов.",
                  summaryEN: "Internal Switchboard role: the project's role without the Keychain, outside folders, .env files, browser and connectors.",
                  profile: .init(filesystem: .project(extraRoots: []), network: true, webSearch: true, shell: .on, projectWrites: .silent, browser: .off,
                                 connectors: .off, cookieImport: .none, approvals: .ask,
                                 commandInspection: preset(AgentRoleID.developer).profile.commandInspection),
                  acceptsExtraRoots: false),
        // Its rights come from the project's chat role too (`AgentRole.backlogWorkerProfile`).
        AgentRole(id: AgentRoleID.autonomyBacklogWorker, titleRU: "Исполнитель бэклога", titleEN: "Backlog worker",
                  summaryRU: "Служебная роль Switchboard: роль проекта без отправки в GitHub, подписи приложений, коннекторов и дополнений.",
                  summaryEN: "Internal Switchboard role: the project's role without pushing to GitHub, app signing, connectors and add-ons.",
                  profile: .init(filesystem: .project(extraRoots: []), network: true, webSearch: true, shell: .on, projectWrites: .silent, browser: .off,
                                 connectors: .off, cookieImport: .none, approvals: .ask,
                                 commandInspection: .init(deny: preset(AgentRoleID.developer).profile.commandInspection.deny + AgentRole.workerDeniedCommands,
                                                          ask: preset(AgentRoleID.developer).profile.commandInspection.ask)),
                  acceptsExtraRoots: false),
        // Its rights come from the project's chat role too (`AgentRole.offlineBacklogWorkerProfile`).
        AgentRole(id: AgentRoleID.autonomyBacklogWorkerOffline, titleRU: "Исполнитель бэклога без сети", titleEN: "Offline backlog worker",
                  summaryRU: "Служебная роль Switchboard: роль проекта только с его папкой и командами. Без сети, браузера, коннекторов, секретов, GitHub и подписи.",
                  summaryEN: "Internal Switchboard role: the project's role with only its folder and commands. No network, browser, connectors, secrets, GitHub or signing.",
                  profile: .init(filesystem: .project(extraRoots: []), network: false, webSearch: false, shell: .on, projectWrites: .silent, browser: .off,
                                 connectors: .off, cookieImport: .none, approvals: .ask,
                                 commandInspection: .init(deny: preset(AgentRoleID.developer).profile.commandInspection.deny + AgentRole.workerDeniedCommands,
                                                          ask: preset(AgentRoleID.developer).profile.commandInspection.ask)),
                  acceptsExtraRoots: false),
        AgentRole(id: AgentRoleID.autonomyBatchIntegrator, titleRU: "Интегратор выпуска", titleEN: "Release integrator",
                  summaryRU: "Служебная роль Switchboard: решает конфликт ветки с main в отдельной копии. Без сети, браузера, коннекторов, секретов, GitHub и подписи.",
                  summaryEN: "Internal Switchboard role: resolves the conflict of a branch with main in a separate copy. No network, browser, connectors, secrets, GitHub or signing.",
                  profile: .init(filesystem: .project(extraRoots: []), network: false, webSearch: false, shell: .on, projectWrites: .silent, browser: .off,
                                 connectors: .off, cookieImport: .none, approvals: .ask,
                                 commandInspection: .init(deny: preset(AgentRoleID.developer).profile.commandInspection.deny + AgentRole.workerDeniedCommands,
                                                          ask: preset(AgentRoleID.developer).profile.commandInspection.ask)),
                  acceptsExtraRoots: false),
        AgentRole(id: AgentRoleID.autonomyVideoGuideWorker, titleRU: "Автор видеогайда", titleEN: "Video guide author",
                  summaryRU: "Служебная роль Switchboard: собирает короткое видео о выпущенной функции. Без сети, браузера, коннекторов, секретов, GitHub и подписи.",
                  summaryEN: "Internal Switchboard role: makes a short video about a shipped feature. No network, browser, connectors, secrets, GitHub or signing.",
                  profile: .init(filesystem: .project(extraRoots: []), network: false, webSearch: false, shell: .on, projectWrites: .silent, browser: .off,
                                 connectors: .off, cookieImport: .none, approvals: .ask,
                                 commandInspection: .init(deny: preset(AgentRoleID.developer).profile.commandInspection.deny + AgentRole.workerDeniedCommands,
                                                          ask: preset(AgentRoleID.developer).profile.commandInspection.ask)),
                  acceptsExtraRoots: false)
    ]
    public static func internalRole(_ id: String) -> AgentRole? { internalRoles.first { $0.id == id } }

    public var all: [AgentRole] { Self.presets + custom.filter { role in !(Self.presets + Self.internalRoles).contains { $0.id == role.id } } }
    /// An internal role this build does not know stays closed: without a role a chat would fall back to its project's default.
    /// Any other missing role is a deleted custom one and returns nil.
    public func role(_ id: String?) -> AgentRole? {
        guard let id else { return nil }
        if let known = Self.internalRole(id) ?? all.first(where: { $0.id == id }) { return known }
        guard id.hasPrefix(AgentRoleID.internalPrefix) else { return nil }
        return AgentRole(id: id, titleRU: "Неизвестная служебная роль", titleEN: "Unknown internal role",
                         summaryRU: "Эту роль создала другая версия Switchboard. Доступно только чтение проекта.",
                         summaryEN: "Another version of Switchboard created this role. Only reading the project is allowed.",
                         profile: AgentRole.unreadableProfile, acceptsExtraRoots: false)
    }
    public static func preset(_ id: String) -> AgentRole { presets.first { $0.id == id }! }
    /// Roles the composer offers for an interactive chat.
    public var interactive: [AgentRole] { all }
    /// Roles a scheduled job may run with; `operator` needs the desktop UI and is never a job default by migration.
    public var scheduled: [AgentRole] { all.filter { $0.id != AgentRoleID.fullOperator } }
}

extension AccessMode {
    /// The role an old access mode stands for.
    public var legacyRoleID: String { self == .fullAccess ? AgentRoleID.fullOperator : AgentRoleID.editor }
}

extension Project {
    public func chatRole(_ catalog: AgentRoleCatalog) -> AgentRole {
        catalog.role(chatRoleID) ?? AgentRoleCatalog.preset((defaultChatAccessMode ?? .standard).legacyRoleID)
    }
    public func jobRole(_ catalog: AgentRoleCatalog) -> AgentRole {
        catalog.role(jobRoleID) ?? AgentRoleCatalog.preset((accessMode ?? .standard).legacyRoleID)
    }
}

extension Chat {
    /// The Overview coordinator and the app's own record chats, also those of a newer build, are strict Readers whatever is stored
    /// or inherited (`AgentRole.profile(for:addOns:sharedRoots:coordinator:)`).
    public var isStrictReader: Bool { isCoordinator || autonomyRoleKind != nil }
    /// Reader for a strict Reader, whatever is stored; otherwise the explicit role, else the project default when the
    /// chat inherits, else the legacy stored mode.
    public func resolvedRole(in project: Project, catalog: AgentRoleCatalog) -> AgentRole {
        if isStrictReader { return AgentRoleCatalog.preset(AgentRoleID.reader) }
        if let role = catalog.role(roleID) { return role }
        if inheritsProjectAccess == true { return project.chatRole(catalog) }
        return AgentRoleCatalog.preset((accessMode ?? .standard).legacyRoleID)
    }
    /// The rights of this chat in its project: its role, its add-ons and the limits of a strict Reader.
    public func permissions(in project: Project, catalog: AgentRoleCatalog, sharedRoots: [AgentPermissionProfile.Root]) -> AgentPermissionProfile {
        resolvedRole(in: project, catalog: catalog)
            .profile(for: project, addOns: resolvedAddOns(in: project, catalog: catalog), sharedRoots: sharedRoots, coordinator: isStrictReader, catalog: catalog)
    }
    public var inheritsProjectRole: Bool { !isStrictReader && roleID == nil && inheritsProjectAccess == true }
    /// A strict Reader has no add-ons (`AgentRole.profile(for:addOns:sharedRoots:coordinator:)`).
    /// SSH also needs the user's own choice in this chat and its prerequisites (`allowsSSH`).
    public func resolvedAddOns(in project: Project, catalog: AgentRoleCatalog? = nil) -> Set<RoleAddOn> {
        guard !isStrictReader else { return [] }
        var result = Set((roleAddOns ?? project.chatRoleAddOns ?? []).compactMap(RoleAddOn.init(rawValue:)))
        if !allowsSSH(in: project, catalog: catalog) { result.remove(.ssh) }
        return result
    }
    /// Never inherited from the project, a handoff or a plan step. Without a catalog a custom role cannot be judged here;
    /// `AgentRole.profile(for:addOns:)` still requires its shell and network.
    private func allowsSSH(in project: Project, catalog: AgentRoleCatalog?) -> Bool {
        guard roleAddOns?.contains(RoleAddOn.ssh.rawValue) == true, handoffParentChatID == nil, handoffPlanRef == nil, !isScheduledRecord else { return false }
        let targets = project.sshTargets ?? []
        let chosen = roleID ?? (inheritsProjectAccess == true ? project.chatRoleID : nil)
        if catalog == nil, chosen != nil, AgentRoleCatalog().role(chosen) == nil {
            return project.usesCommandSandbox && !SSHTargetRule.usable(targets).isEmpty
        }
        return SSHTargetRule.isAddOnEligible(role: resolvedRole(in: project, catalog: catalog ?? AgentRoleCatalog()),
                                             usesExternalBoundary: project.usesCommandSandbox, targets: targets)
    }
}

/// One-time mapping of stored access modes to explicit roles; reversible while the access fields stay populated.
public struct RoleMigrationRecord: Codable, Hashable, Sendable {
    public var date: Date
    public var chats: [String: Int]
    public var projects: [String: Int]
    public var jobs: [String: Int]
    public init(date: Date, chats: [String: Int], projects: [String: Int], jobs: [String: Int]) {
        self.date = date; self.chats = chats; self.projects = projects; self.jobs = jobs
    }
}

extension SavedState {
    public var roleCatalog: AgentRoleCatalog { roles ?? AgentRoleCatalog() }

    /// Maps legacy access modes to roles once. Chats keep their behaviour: `standard` -> editor, `fullAccess` -> operator,
    /// inherited stays inherited. Job defaults of `fullAccess` become `routine-operator` in audit mode, which still runs
    /// unrestricted; that is the one deliberate mapping beyond the old vocabulary and it is recorded.
    public mutating func migrateRoles(now: Date = Date()) -> Bool {
        guard roleMigration == nil else { return false }
        var chatCounts: [String: Int] = [:], projectCounts: [String: Int] = [:], jobCounts: [String: Int] = [:]
        for index in chats.indices where chats[index].roleID == nil {
            let chat = chats[index]
            let key: String
            if chat.inheritsProjectAccess == true { key = "inherited" }
            else {
                let role = (chat.accessMode ?? .standard).legacyRoleID
                chats[index].roleID = role; key = (chat.accessMode?.rawValue ?? "none") + "->" + role
            }
            chatCounts[key, default: 0] += 1
        }
        for index in projects.indices {
            if projects[index].chatRoleID == nil, let mode = projects[index].defaultChatAccessMode {
                projects[index].chatRoleID = mode.legacyRoleID
                projectCounts[mode.rawValue + "->" + mode.legacyRoleID, default: 0] += 1
            }
            if projects[index].jobRoleID == nil, let mode = projects[index].accessMode {
                let role = mode == .fullAccess ? AgentRoleID.routineOperator : AgentRoleID.editor
                projects[index].jobRoleID = role
                jobCounts[mode.rawValue + "->" + role, default: 0] += 1
            }
        }
        roleMigration = RoleMigrationRecord(date: now, chats: chatCounts, projects: projectCounts, jobs: jobCounts)
        return true
    }
}

/// Folders the user grants to every project (Settings → Advanced → Folders for every project). They behave exactly like a
/// project's own folders; the app's data folder, any folder containing it and the home folder itself are refused.
public enum SharedRoots {
    public enum Refusal: Equatable, Sendable {
        case notAbsolute, home, dataFolder
        public func message(_ path: String, language: AppLanguage = L10n.language) -> String {
            switch self {
            case .notAbsolute:
                L10n.text("Папка «\(path)» не добавлена: нужен полный путь.", "The folder “\(path)” was not added: a full path is required.", language: language)
            case .home:
                L10n.text("Домашнюю папку целиком нельзя открыть всем проектам. Выбери папку внутри неё.",
                          "The whole home folder cannot be opened to every project. Choose a folder inside it.", language: language)
            case .dataFolder:
                L10n.text("Папка «\(path)» содержит данные приложения или лежит внутри них, поэтому её нельзя открыть всем проектам.",
                          "The folder “\(path)” holds or lies inside the app's data, so it cannot be opened to every project.", language: language)
            }
        }
    }
    /// The suggested first entry shown as a hint; nothing is granted until the user adds a folder.
    public static let suggestedPath = "~/Public/self-projects"

    /// The stored form: `~` expanded, `.`/`..` and a trailing slash removed, like project folders.
    public static func canonical(_ path: String, home: String = NSHomeDirectory()) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let expanded = trimmed == "~" ? home : trimmed.hasPrefix("~/") ? home + trimmed.dropFirst() : trimmed
        guard expanded.hasPrefix("/") else { return expanded }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    /// Why a folder cannot be shared with every project, or nil when it can.
    public static func refusal(_ path: String, home: String = NSHomeDirectory(), dataRoots: [String]? = nil) -> Refusal? {
        let candidate = canonical(path, home: home)
        guard candidate.hasPrefix("/") else { return .notAbsolute }
        func resolved(_ value: String) -> String { URL(fileURLWithPath: value).standardizedFileURL.resolvingSymlinksInPath().path }
        let forms = Set([candidate, resolved(candidate)])
        if forms.contains(canonical(home)) || forms.contains(resolved(home)) { return .home }
        let protected = (dataRoots ?? defaultDataRoots(home: home)).flatMap { [canonical($0, home: home), resolved($0)] }
        func related(_ a: String, _ b: String) -> Bool { a == b || a == "/" || b.hasPrefix(a + "/") || a.hasPrefix(b + "/") }
        if forms.contains(where: { form in protected.contains { related(form, $0) } }) { return .dataFolder }
        return nil
    }
    /// The app's data folder (also when the test runner moves it) and the pre-rename alias. The alias still resolves to the
    /// same data, so it stays refused; remove it together with `Locations.legacyRoot`.
    public static func defaultDataRoots(home: String = NSHomeDirectory()) -> [String] {
        let support = home + "/Library/Application Support"
        return [Locations.root.path, Locations.legacyRoot.path, support + "/" + AppIdentity.dataDirName, support + "/" + AppIdentity.legacyDataDirName]
    }
    /// The stored folders that may be applied: canonical, refused ones dropped, one entry per path.
    public static func usable(_ roots: [AgentPermissionProfile.Root], home: String = NSHomeDirectory(), dataRoots: [String]? = nil) -> [AgentPermissionProfile.Root] {
        var result: [AgentPermissionProfile.Root] = []
        for root in roots where refusal(root.path, home: home, dataRoots: dataRoots) == nil {
            let path = canonical(root.path, home: home)
            if let index = result.firstIndex(where: { $0.path == path }) { result[index].writable = result[index].writable || root.writable }
            else { result.append(.init(path: path, writable: root.writable)) }
        }
        return result
    }
    /// The project's own folders followed by the shared ones; a folder in both keeps write access if either grants it.
    static func merged(project: Project, shared: [AgentPermissionProfile.Root]) -> [AgentPermissionProfile.Root] {
        var result = (project.extraRoots ?? []).filter { $0.path.hasPrefix("/") }
        let projectPath = canonical(project.path)
        for root in usable(shared) where root.path != projectPath {
            if let index = result.firstIndex(where: { canonical($0.path) == root.path }) { result[index].writable = result[index].writable || root.writable }
            else { result.append(root) }
        }
        return result
    }
}
