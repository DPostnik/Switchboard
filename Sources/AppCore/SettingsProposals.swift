import CryptoKit
import Foundation
import AgentContract

/// A change to project settings that an agent proposes and only the user applies (the agent can never change them).
/// The agent writes one JSON file into `SettingsProposalInbox.directory`; the app shows it as a review and applies it on
/// the user's click. The file is data: every field is checked against the current state before it is shown.
public struct SettingsProposal: Codable, Sendable {
    public struct Change: Codable, Sendable {
        /// The project's UUID, folder path (`~/` allowed), name or folder name (`SettingsProposalReview.resolveProject`).
        public var project: String
        public var sandbox: Bool?
        public var addPresets: [String]?
        public var removePresets: [String]?
        public var addFolders: [AgentPermissionProfile.Root]?
        public var removeFolders: [String]?
        public var addCommands: [String]?
        public var removeCommands: [String]?
        /// Named Keychain items (`KeychainItemRule`): exact service and optional account, never a pattern.
        public var addKeychainItems: [AgentPermissionProfile.KeychainItem]?
        public var removeKeychainItems: [AgentPermissionProfile.KeychainItem]?
        /// SSH targets (`SSHTargetRule`). The user and the host identify a target to remove.
        public var addSSHTargets: [AgentPermissionProfile.SSHTarget]?
        public var removeSSHTargets: [AgentPermissionProfile.SSHTarget]?
        /// The project's semantic memory group (`SemanticMemoryScope.proposed`).
        public var memoryScope: String?
        /// A role of the user's catalog (`AgentRoleCatalog.all`); `jobRole` only one a scheduled job may have.
        public var chatRole: String?
        public var jobRole: String?
        /// Default add-ons of new chats (`RoleAddOn.projectDefaultCases`).
        public var addAddOns: [String]?
        public var removeAddOns: [String]?
        public var developmentEnvFiles: Bool?
        public var addAllowedDomains: [String]?
        public var removeAllowedDomains: [String]?
        public var addCookieSites: [String]?
        public var removeCookieSites: [String]?
        /// Server names from the project's `.mcp.json`. The app computes the fingerprint; the agent never supplies one.
        public var approveMCPServers: [String]?
        public var revokeMCPServers: [String]?
        /// By agent ID. A missing field keeps the project's value; an empty choice follows the app default again.
        public var chatModels: [String: ModelChoice]?
        /// A missing field keeps the project's value; `clearCodingWorker` removes the whole override.
        public var codingWorker: CodingWorkerOverride?
        public var clearCodingWorker: Bool?
        public var autonomyMode: String?
        /// An empty command or list clears its field; a list replaces the stored one.
        public var autonomyVerifyCommand: String?
        public var autonomyPrepareCommand: String?
        public var autonomyHotspots: [String]?
        public var autonomyProtectedPaths: [String]?
        /// Names of host-only keys found in the JSON, never their values (`SettingsProposalSecrets`).
        public var rejectedSecretFields: [String] = []
        public init(project: String) { self.project = project }

        private enum CodingKeys: String, CodingKey {
            case project, sandbox, addPresets, removePresets, addFolders, removeFolders
            case addCommands, removeCommands, addKeychainItems, removeKeychainItems, addSSHTargets, removeSSHTargets
            case memoryScope, chatRole, jobRole, addAddOns, removeAddOns, developmentEnvFiles
            case addAllowedDomains, removeAllowedDomains, addCookieSites, removeCookieSites, approveMCPServers, revokeMCPServers
            case chatModels, codingWorker, clearCodingWorker, autonomyMode, autonomyVerifyCommand, autonomyPrepareCommand
            case autonomyHotspots, autonomyProtectedPaths
        }
        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            project = try values.decode(String.self, forKey: .project)
            sandbox = try values.decodeIfPresent(Bool.self, forKey: .sandbox)
            addPresets = try values.decodeIfPresent([String].self, forKey: .addPresets)
            removePresets = try values.decodeIfPresent([String].self, forKey: .removePresets)
            addFolders = try values.decodeIfPresent([AgentPermissionProfile.Root].self, forKey: .addFolders)
            removeFolders = try values.decodeIfPresent([String].self, forKey: .removeFolders)
            addCommands = try values.decodeIfPresent([String].self, forKey: .addCommands)
            removeCommands = try values.decodeIfPresent([String].self, forKey: .removeCommands)
            addKeychainItems = try values.decodeIfPresent([AgentPermissionProfile.KeychainItem].self, forKey: .addKeychainItems)
            removeKeychainItems = try values.decodeIfPresent([AgentPermissionProfile.KeychainItem].self, forKey: .removeKeychainItems)
            addSSHTargets = try values.decodeIfPresent([AgentPermissionProfile.SSHTarget].self, forKey: .addSSHTargets)
            removeSSHTargets = try values.decodeIfPresent([AgentPermissionProfile.SSHTarget].self, forKey: .removeSSHTargets)
            memoryScope = try values.decodeIfPresent(String.self, forKey: .memoryScope)
            chatRole = try values.decodeIfPresent(String.self, forKey: .chatRole)
            jobRole = try values.decodeIfPresent(String.self, forKey: .jobRole)
            addAddOns = try values.decodeIfPresent([String].self, forKey: .addAddOns)
            removeAddOns = try values.decodeIfPresent([String].self, forKey: .removeAddOns)
            developmentEnvFiles = try values.decodeIfPresent(Bool.self, forKey: .developmentEnvFiles)
            addAllowedDomains = try values.decodeIfPresent([String].self, forKey: .addAllowedDomains)
            removeAllowedDomains = try values.decodeIfPresent([String].self, forKey: .removeAllowedDomains)
            addCookieSites = try values.decodeIfPresent([String].self, forKey: .addCookieSites)
            removeCookieSites = try values.decodeIfPresent([String].self, forKey: .removeCookieSites)
            approveMCPServers = try values.decodeIfPresent([String].self, forKey: .approveMCPServers)
            revokeMCPServers = try values.decodeIfPresent([String].self, forKey: .revokeMCPServers)
            chatModels = try values.decodeIfPresent([String: ModelChoice].self, forKey: .chatModels)
            codingWorker = try values.decodeIfPresent(CodingWorkerOverride.self, forKey: .codingWorker)
            clearCodingWorker = try values.decodeIfPresent(Bool.self, forKey: .clearCodingWorker)
            autonomyMode = try values.decodeIfPresent(String.self, forKey: .autonomyMode)
            autonomyVerifyCommand = try values.decodeIfPresent(String.self, forKey: .autonomyVerifyCommand)
            autonomyPrepareCommand = try values.decodeIfPresent(String.self, forKey: .autonomyPrepareCommand)
            autonomyHotspots = try values.decodeIfPresent([String].self, forKey: .autonomyHotspots)
            autonomyProtectedPaths = try values.decodeIfPresent([String].self, forKey: .autonomyProtectedPaths)
            rejectedSecretFields = try SettingsProposalSecrets.fields(in: decoder)
        }
    }
    /// The proposing chat's session ID. Agent-written, so it is read only for a file in the inbox root (sessions started
    /// before per-chat folders); a file in a chat's own folder gets its author from the folder and this field is ignored.
    /// It only chooses where the request card is shown; the message that chat later receives is fixed app text.
    public var chat: String?
    public var reason: String?
    public var changes: [Change]
    /// The app-wide semantic memory switch; it belongs to no project.
    public var semanticMemory: Bool?
    /// The other app-wide settings; they belong to no project either.
    public var turnProgressAutoSummary: Bool?
    public var codingWorker: CodingWorkerProposal?
    public var visualTaskRouting: VisualTaskRoutingProposal?
    public var autonomyEnabled: Bool?
    public var autonomySelfHealing: String?
    public var addSharedRoots: [AgentPermissionProfile.Root]?
    public var removeSharedRoots: [String]?
    public var backlogHub: BacklogHubProposal?
    public var removeBacklogHub: Bool?
    /// Names of host-only keys found in the JSON, never their values (`SettingsProposalSecrets`).
    public var rejectedSecretFields: [String] = []
    public init(chat: String? = nil, reason: String? = nil, changes: [Change]) { self.chat = chat; self.reason = reason; self.changes = changes }

    private enum CodingKeys: String, CodingKey {
        case changes, chat, reason, semanticMemory, turnProgressAutoSummary, codingWorker
        case visualTaskRouting, autonomyEnabled, autonomySelfHealing, addSharedRoots, removeSharedRoots, backlogHub
        case removeBacklogHub
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        changes = try values.decodeIfPresent([Change].self, forKey: .changes) ?? []
        chat = try values.decodeIfPresent(String.self, forKey: .chat)
        reason = try values.decodeIfPresent(String.self, forKey: .reason)
        semanticMemory = try values.decodeIfPresent(Bool.self, forKey: .semanticMemory)
        turnProgressAutoSummary = try values.decodeIfPresent(Bool.self, forKey: .turnProgressAutoSummary)
        codingWorker = try values.decodeIfPresent(CodingWorkerProposal.self, forKey: .codingWorker)
        visualTaskRouting = try values.decodeIfPresent(VisualTaskRoutingProposal.self, forKey: .visualTaskRouting)
        autonomyEnabled = try values.decodeIfPresent(Bool.self, forKey: .autonomyEnabled)
        autonomySelfHealing = try values.decodeIfPresent(String.self, forKey: .autonomySelfHealing)
        addSharedRoots = try values.decodeIfPresent([AgentPermissionProfile.Root].self, forKey: .addSharedRoots)
        removeSharedRoots = try values.decodeIfPresent([String].self, forKey: .removeSharedRoots)
        backlogHub = try values.decodeIfPresent(BacklogHubProposal.self, forKey: .backlogHub)
        removeBacklogHub = try values.decodeIfPresent(Bool.self, forKey: .removeBacklogHub)
        rejectedSecretFields = try SettingsProposalSecrets.fields(in: decoder)
    }
}

/// Fields of the app-wide coding worker to change; a missing one keeps its value.
public struct CodingWorkerProposal: Codable, Equatable, Sendable {
    public var enabled: Bool?
    public var model: String?
    public var effort: String?
    public var maxTurns: Int?
    public var timeoutSeconds: Int?
    public init(enabled: Bool? = nil, model: String? = nil, effort: String? = nil, maxTurns: Int? = nil, timeoutSeconds: Int? = nil) {
        self.enabled = enabled; self.model = model; self.effort = effort; self.maxTurns = maxTurns; self.timeoutSeconds = timeoutSeconds
    }
}

public struct VisualTaskRoutingProposal: Codable, Equatable, Sendable {
    public var enabled: Bool?
    public var model: String?
    public init(enabled: Bool? = nil, model: String? = nil) { self.enabled = enabled; self.model = model }
}

/// A missing file or inbox keeps the stored value while the hub folder stays the same; an empty inbox clears it.
public struct BacklogHubProposal: Codable, Equatable, Sendable {
    public var hubPath: String
    public var backlogFile: String?
    public var inboxFolder: String?
    public init(hubPath: String, backlogFile: String? = nil, inboxFolder: String? = nil) {
        self.hubPath = hubPath; self.backlogFile = backlogFile; self.inboxFolder = inboxFolder
    }
}

/// Settings that no proposal may carry: credentials and state only the host owns. Spelling (`api_key`, `apiKey`) does not matter.
enum SettingsProposalSecrets {
    private static let forbidden: Set<String> = [
        "mailaccount", "sqlitebackup", "proxycredentials", "addproxycredentials", "removeproxycredentials", "autonomywatchdogsha256",
        "autonomycircuitbreaker", "rclone", "rcloneconfig", "gdrive", "googledrive", "directremote", "directtailscale", "tailscalekey",
        "oauth", "oauthtoken", "accesstoken", "refreshtoken", "clientsecret", "keychainsecret", "apikey", "privatekey", "password", "secret",
        "token", "grantorigins",
    ]
    private struct AnyCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }
    static func fields(in decoder: any Decoder) throws -> [String] {
        try decoder.container(keyedBy: AnyCodingKey.self).allKeys.map(\.stringValue).filter {
            forbidden.contains($0.lowercased().filter { $0 != "_" && $0 != "-" })
        }.map { String($0.prefix(40)) }.sorted()
    }
}

/// Whether a change may widen what agents reach or do on their own. Computed by the app, never read from the proposal.
public enum SettingsProposalRisk: String, Codable, Hashable, Sendable { case safe, boundary }

/// One effective change in the user's language. Values from the proposal are data.
public struct SettingsProposalDiffItem: Codable, Equatable, Sendable {
    public enum Scope: String, Codable, Equatable, Sendable { case app, project }
    public var scope: Scope
    public var projectID: UUID?
    public var projectName: String?
    /// Stable identifier of the setting, independent of the language.
    public var field: String
    public var label: String
    public var before: String
    public var after: String
    public var risk: SettingsProposalRisk
}

/// An MCP server the app found in `.mcp.json` while reviewing. The approval is bound to this definition.
public struct ApprovedMCPServer: Equatable, Sendable {
    public var name: String
    public var fingerprint: String
    public var summary: String
}

/// The app-wide settings a proposal can change, as they were at the review.
public struct SettingsProposalAppSnapshot: Encodable, Equatable, Sendable {
    public var semanticMemory: Bool
    public var turnProgressAutoSummary: Bool
    public var codingWorker: CodingWorkerSettings
    public var visualTaskRouting: VisualTaskRoutingSettings
    public var autonomyEnabled: Bool
    public var autonomySelfHealing: AutonomySelfHealingMode
    public var sharedRoots: [AgentPermissionProfile.Root]
    public var backlogHub: BacklogHubConfig?
    init(state: SavedState, turnProgressAutoSummary: Bool, home: String = NSHomeDirectory()) {
        semanticMemory = state.isSemanticMemoryEnabled
        self.turnProgressAutoSummary = turnProgressAutoSummary
        codingWorker = state.resolvedCodingWorker
        visualTaskRouting = state.resolvedVisualTaskRouting
        autonomyEnabled = state.isCoordinatorAutonomyEnabled
        autonomySelfHealing = state.autonomySelfHealingMode ?? .off
        sharedRoots = SharedRoots.usable(state.sharedRoots ?? [], home: home)
        backlogHub = state.backlogHub
    }
}

/// One proposal checked against the current state: only the parts that would change something.
public struct SettingsProposalReview: Identifiable, Equatable, Sendable {
    public struct ProjectDiff: Equatable, Sendable {
        public var projectID: UUID
        public var name: String
        /// The project and the roles at the review: the "before" side, and what the risk is measured against.
        public internal(set) var previous: Project
        var catalog: AgentRoleCatalog
        public var sandbox: Bool?
        public var addPresets: [String] = []
        public var removePresets: [String] = []
        /// New folders and folders whose write flag changes.
        public var addFolders: [AgentPermissionProfile.Root] = []
        public var removeFolders: [String] = []
        public var addCommands: [String] = []
        public var removeCommands: [String] = []
        /// Checked items (`KeychainItemRule.checked`) the project does not have yet, and listed items to remove.
        public var addKeychainItems: [AgentPermissionProfile.KeychainItem] = []
        public var removeKeychainItems: [AgentPermissionProfile.KeychainItem] = []
        /// Checked targets (`SSHTargetRule.checked`) the project does not have yet, and its own targets to remove.
        public var addSSHTargets: [AgentPermissionProfile.SSHTarget] = []
        public var removeSSHTargets: [AgentPermissionProfile.SSHTarget] = []
        public var memoryScope: SemanticMemoryScope?
        public var chatRole: String?
        public var jobRole: String?
        public var addAddOns: [String] = []
        public var removeAddOns: [String] = []
        public var developmentEnvFiles: Bool?
        public var addAllowedDomains: [String] = []
        public var removeAllowedDomains: [String] = []
        public var addCookieSites: [String] = []
        public var removeCookieSites: [String] = []
        public var approveMCPServers: [ApprovedMCPServer] = []
        public var revokeMCPServers: [String] = []
        /// The resulting choice of each agent that changes; an empty one removes the project's default.
        public var chatModels: [String: ModelChoice] = [:]
        /// The resulting override.
        public var codingWorker: CodingWorkerOverride?
        public var clearCodingWorker = false
        public var autonomyMode: ProjectAutonomyMode?
        /// Empty clears the field.
        public var autonomyVerifyCommand: String?
        public var autonomyPrepareCommand: String?
        public var autonomyHotspots: [String]?
        public var autonomyProtectedPaths: [String]?
        public var isEmpty: Bool {
            !changesAccess && memoryScope == nil && chatModels.isEmpty && codingWorker == nil && !clearCodingWorker && autonomyMode == nil
                && autonomyVerifyCommand == nil && autonomyPrepareCommand == nil && autonomyHotspots == nil && autonomyProtectedPaths == nil
        }
        /// Whether the rights of the project's chats or jobs change, so its running workers hold outdated ones.
        public var changesAccess: Bool {
            !(sandbox == nil && addPresets.isEmpty && removePresets.isEmpty && addFolders.isEmpty && removeFolders.isEmpty
                && addCommands.isEmpty && removeCommands.isEmpty && addKeychainItems.isEmpty && removeKeychainItems.isEmpty
                && addSSHTargets.isEmpty && removeSSHTargets.isEmpty && chatRole == nil && jobRole == nil && addAddOns.isEmpty
                && removeAddOns.isEmpty && developmentEnvFiles == nil && addAllowedDomains.isEmpty && removeAllowedDomains.isEmpty
                && addCookieSites.isEmpty && removeCookieSites.isEmpty && approveMCPServers.isEmpty && revokeMCPServers.isEmpty)
        }
        var onlyAddsCommands: Bool {
            var rest = self
            rest.addCommands = []
            return !addCommands.isEmpty && rest.isEmpty
        }
        var resultingDomains: [String] {
            AllowedDomainRule.usable((previous.allowedDomains ?? []).filter { !removeAllowedDomains.contains($0.lowercased()) } + addAllowedDomains)
        }
    }
    /// The file's path relative to the inbox: `<name>.json` in the root, `<folder>/<name>.json` in a chat's folder.
    public var id: String
    /// The session ID of the chat that asked. For a file in a chat's folder the app sets it from the folder
    /// (`folder` is non-nil); for a root file it is the agent-written `chat` field.
    public var chat: String?
    /// The per-chat folder the file lies in, chosen by the app at launch; nil for a file in the inbox root.
    public var folder: String?
    public var reason: String?
    public var projects: [ProjectDiff]
    /// The new state of the app-wide semantic memory switch; nil when it does not change.
    public var semanticMemory: Bool?
    /// The app-wide settings at the review, and the new values of those that change.
    public internal(set) var previous: SettingsProposalAppSnapshot
    public var turnProgressAutoSummary: Bool?
    public var codingWorker: CodingWorkerSettings?
    public var visualTaskRouting: VisualTaskRoutingSettings?
    public var autonomyEnabled: Bool?
    public var autonomySelfHealing: AutonomySelfHealingMode?
    /// New folders for every project and those whose write flag changes.
    public var addSharedRoots: [AgentPermissionProfile.Root] = []
    public var removeSharedRoots: [String] = []
    public var backlogHub: BacklogHubConfig?
    public var removeBacklogHub = false
    public var changesApp: Bool {
        semanticMemory != nil || turnProgressAutoSummary != nil || codingWorker != nil || visualTaskRouting != nil || autonomyEnabled != nil
            || autonomySelfHealing != nil || !addSharedRoots.isEmpty || !removeSharedRoots.isEmpty || backlogHub != nil || removeBacklogHub
    }
    public var changesNothing: Bool { projects.isEmpty && !changesApp }
    /// From the effective changes only: one that may widen access makes the whole proposal `.boundary`.
    public var risk: SettingsProposalRisk { diffItems(language: .english).contains { $0.risk == .boundary } ? .boundary : .safe }
    /// Parts that were dropped, in the user's language (unknown project, relative path, unknown set).
    public var skipped: [String]
    /// At least one change named a known project or an app-wide setting. With no diff and nothing skipped, the request asks for settings that
    /// are already in effect (`SettingsProposalOutcome.alreadyGranted`).
    public var namesKnownProject = false

    static let maximumText = 300

    /// `author` is the app's mapping of `folder` to a session ID; with a folder the proposal's own `chat` is ignored.
    public init(id: String, proposal: SettingsProposal, state: SavedState, home: String = NSHomeDirectory(), folder: String? = nil, author: String? = nil,
                turnProgressAutoSummary currentAutoSummary: Bool = TurnProgress.isAutoSummaryEnabled) {
        self.id = id
        previous = SettingsProposalAppSnapshot(state: state, turnProgressAutoSummary: currentAutoSummary, home: home)
        self.folder = folder
        chat = folder == nil ? proposal.chat.map { String($0.prefix(80)) } : author
        reason = proposal.reason.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maximumText)) }.flatMap { $0.isEmpty ? nil : $0 }
        var projects: [ProjectDiff] = [], skipped = proposal.rejectedSecretFields.map(Self.secretLine)
        let catalog = state.roleCatalog
        for change in proposal.changes.prefix(32) {
            skipped += change.rejectedSecretFields.map(Self.secretLine)
            let target = change.project.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let project = Self.resolveProject(target, in: state.projects, home: home) else {
                skipped.append(L10n.text("Проект не найден: \(target.prefix(120))", "Project not found: \(target.prefix(120))")); continue
            }
            namesKnownProject = true
            var diff = projects.first { $0.projectID == project.id } ?? ProjectDiff(projectID: project.id, name: project.name, previous: project, catalog: catalog)
            if let sandbox = change.sandbox, sandbox != project.usesCommandSandbox { diff.sandbox = sandbox }
            if let raw = change.memoryScope {
                if let scope = SemanticMemoryScope.proposed(raw) {
                    diff.memoryScope = scope == project.resolvedMemoryScope ? nil : scope
                } else {
                    skipped.append(L10n.text("Неизвестная группа памяти: \(raw.prefix(60))", "Unknown memory group: \(raw.prefix(60))"))
                }
            }
            let presets = Set(project.accessPresets ?? [])
            for id in change.addPresets ?? [] {
                guard AccessPresetCatalog.preset(id) != nil else { skipped.append(L10n.text("Неизвестный набор: \(id.prefix(40))", "Unknown set: \(id.prefix(40))")); continue }
                if !presets.contains(id), !diff.addPresets.contains(id) { diff.addPresets.append(id) }
            }
            for id in change.removePresets ?? [] where presets.contains(id) && !diff.removePresets.contains(id) { diff.removePresets.append(id) }
            let roots = project.extraRoots ?? []
            for folder in change.addFolders ?? [] {
                guard let path = Self.absolute(folder.path, home: home), path != project.path, path != "/" else {
                    skipped.append(L10n.text("Папка должна быть полным путём: \(folder.path.prefix(120))", "A folder must be a full path: \(folder.path.prefix(120))")); continue
                }
                if roots.contains(.init(path: path, writable: folder.writable)) || diff.addFolders.contains(where: { $0.path == path }) { continue }
                let narrows = !folder.writable && roots.contains { $0.path == path }
                guard narrows || SharedRoots.refusal(path, home: home) == nil else {
                    skipped.append(L10n.text("Домашнюю папку и данные приложения нельзя открыть проекту: \(path.prefix(120))",
                                             "The home folder and the app's data cannot be opened to a project: \(path.prefix(120))")); continue
                }
                diff.addFolders.append(.init(path: path, writable: folder.writable))
            }
            for raw in change.removeFolders ?? [] {
                if let path = Self.absolute(raw, home: home), roots.contains(where: { $0.path == path }), !diff.removeFolders.contains(path) { diff.removeFolders.append(path) }
            }
            let commands = project.sandboxCommands ?? []
            for raw in change.addCommands ?? [] {
                let command = raw.trimmingCharacters(in: .whitespaces)
                guard !command.isEmpty, command.count <= Self.maximumText, !command.contains(where: \.isNewline) else {
                    skipped.append(L10n.text("Команда пустая, длинная или в несколько строк", "A command is empty, too long or has several lines")); continue
                }
                if !commands.contains(command), !diff.addCommands.contains(command) { diff.addCommands.append(command) }
            }
            for raw in change.removeCommands ?? [] {
                let command = raw.trimmingCharacters(in: .whitespaces)
                if commands.contains(command), !diff.removeCommands.contains(command) { diff.removeCommands.append(command) }
            }
            let items = KeychainItemRule.usable(project.keychainItems ?? [])
            for raw in change.removeKeychainItems ?? [] {
                if case .success(let item) = KeychainItemRule.checked(raw), items.contains(item), !diff.removeKeychainItems.contains(item) {
                    diff.removeKeychainItems.append(item)
                }
            }
            for raw in (change.addKeychainItems ?? []).prefix(KeychainItemRule.maximumPerChange) {
                switch KeychainItemRule.checked(raw) {
                case .failure(let rejection): skipped.append(rejection.message(raw))
                case .success(let item):
                    if items.contains(item) || diff.addKeychainItems.contains(item) { continue }
                    let kept = items.filter { !diff.removeKeychainItems.contains($0) }.count + diff.addKeychainItems.count
                    guard kept < KeychainItemRule.maximumPerProject else {
                        let line = KeychainItemRule.limitMessage()
                        if !skipped.contains(line) { skipped.append(line) }
                        continue
                    }
                    diff.addKeychainItems.append(item)
                }
            }
            Self.reviewSSHTargets(of: change, in: project, diff: &diff, skipped: &skipped)
            Self.reviewRoles(of: change, in: project, diff: &diff, skipped: &skipped)
            Self.reviewSites(of: change, in: project, diff: &diff, skipped: &skipped)
            Self.reviewMCPServers(of: change, in: project, diff: &diff, skipped: &skipped)
            Self.reviewModels(of: change, in: project, diff: &diff, skipped: &skipped)
            Self.reviewAutonomy(of: change, in: project, diff: &diff, skipped: &skipped)
            if let index = projects.firstIndex(where: { $0.projectID == project.id }) { projects[index] = diff } else { projects.append(diff) }
        }
        self.projects = projects.filter { !$0.isEmpty }
        self.skipped = skipped
        reviewApp(proposal, home: home)
    }

    /// The app-wide part. An invalid value is refused with a line, never adjusted.
    private mutating func reviewApp(_ proposal: SettingsProposal, home: String) {
        if let enabled = proposal.semanticMemory { namesKnownProject = true; semanticMemory = enabled == previous.semanticMemory ? nil : enabled }
        if let enabled = proposal.turnProgressAutoSummary {
            namesKnownProject = true
            turnProgressAutoSummary = enabled == previous.turnProgressAutoSummary ? nil : enabled
        }
        if let raw = proposal.codingWorker {
            namesKnownProject = true
            let model = raw.model.map(Self.modelName), effort = raw.effort.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if model == .some(nil) || effort.map({ !CodingWorkerSettings.effortLevels.contains($0) }) == true
                || raw.maxTurns.map({ !(CodingWorkerSettings.minMaxTurns...CodingWorkerSettings.maxMaxTurns).contains($0) }) == true
                || raw.timeoutSeconds.map({ !(CodingWorkerSettings.minTimeoutSeconds...CodingWorkerSettings.maxTimeoutSeconds).contains($0) }) == true {
                skipped.append(Self.workerLine())
            } else {
                var next = previous.codingWorker
                if let enabled = raw.enabled { next.enabled = enabled }
                if let model = model ?? nil { next.model = model }
                if let effort { next.effort = effort }
                if let turns = raw.maxTurns { next.maxTurns = turns }
                if let timeout = raw.timeoutSeconds { next.timeoutSeconds = timeout }
                codingWorker = next == previous.codingWorker ? nil : next
            }
        }
        if let raw = proposal.visualTaskRouting {
            namesKnownProject = true
            let model = raw.model.map(Self.modelName)
            if model == .some(nil) { skipped.append(Self.invalidLine("visualTaskRouting")) } else {
                var next = previous.visualTaskRouting
                if let enabled = raw.enabled { next.enabled = enabled }
                if let model = model ?? nil { next.model = model }
                visualTaskRouting = next == previous.visualTaskRouting ? nil : next
            }
        }
        if let enabled = proposal.autonomyEnabled { namesKnownProject = true; autonomyEnabled = enabled == previous.autonomyEnabled ? nil : enabled }
        if let raw = proposal.autonomySelfHealing {
            namesKnownProject = true
            if let mode = AutonomySelfHealingMode(rawValue: raw) { autonomySelfHealing = mode == previous.autonomySelfHealing ? nil : mode }
            else { skipped.append(Self.invalidLine("autonomySelfHealing")) }
        }
        if proposal.addSharedRoots != nil || proposal.removeSharedRoots != nil { namesKnownProject = true }
        for root in Self.bounded(proposal.addSharedRoots, "addSharedRoots", &skipped) {
            guard let path = Self.absolute(root.path, home: home) else {
                skipped.append(SharedRoots.Refusal.notAbsolute.message(Self.oneLine(root.path))); continue
            }
            if let refusal = SharedRoots.refusal(path, home: home) { skipped.append(refusal.message(Self.oneLine(path))); continue }
            let next = AgentPermissionProfile.Root(path: path, writable: root.writable)
            if !previous.sharedRoots.contains(next), !addSharedRoots.contains(where: { $0.path == path }) { addSharedRoots.append(next) }
        }
        for raw in Self.bounded(proposal.removeSharedRoots, "removeSharedRoots", &skipped) {
            guard let path = Self.absolute(raw, home: home), previous.sharedRoots.contains(where: { $0.path == path }),
                  !addSharedRoots.contains(where: { $0.path == path }), !removeSharedRoots.contains(path) else { continue }
            removeSharedRoots.append(path)
        }
        reviewBacklogHub(proposal, home: home)
    }

    private mutating func reviewBacklogHub(_ proposal: SettingsProposal, home: String) {
        let removes = proposal.removeBacklogHub == true
        if proposal.backlogHub != nil || removes { namesKnownProject = true }
        guard let raw = proposal.backlogHub else { removeBacklogHub = removes && previous.backlogHub != nil; return }
        guard !removes else { skipped.append(Self.conflictLine("backlogHub", "removeBacklogHub")); return }
        guard let path = Self.absolute(raw.hubPath, home: home) else {
            skipped.append(SharedRoots.Refusal.notAbsolute.message(Self.oneLine(raw.hubPath))); return
        }
        let same = previous.backlogHub.flatMap { $0.hubPath == path ? $0 : nil }
        let config = BacklogHubConfig(hubPath: path, backlogFile: raw.backlogFile ?? same?.backlogFile ?? BacklogHub.defaultBacklogFile,
                                      inboxFolder: raw.inboxFolder ?? same?.inboxFolder)
        switch BacklogHub.validate(config, home: home) {
        case .success(let valid): backlogHub = valid == previous.backlogHub ? nil : valid
        case .failure(let refusal): skipped.append(refusal.message(Self.oneLine(path)))
        }
    }

    private static let maximumList = 64, maximumCommand = 1000, maximumModel = 120

    private static func secretLine(_ field: String) -> String {
        L10n.text("Поле «\(field)» нельзя менять запросом: секреты и служебные данные задаёт только пользователь на Mac.",
                  "The field \"\(field)\" cannot be changed by a request: only the user sets secrets and host data, on the Mac.")
    }
    private static func invalidLine(_ field: String) -> String {
        L10n.text("Недопустимое значение поля «\(field)»", "Invalid value of the field \"\(field)\"")
    }
    private static func conflictLine(_ first: String, _ second: String) -> String {
        L10n.text("Поля «\(first)» и «\(second)» противоречат друг другу", "The fields \"\(first)\" and \"\(second)\" contradict each other")
    }
    private static func workerLine() -> String {
        let levels = CodingWorkerSettings.effortLevels.joined(separator: ", ")
        let turns = "\(CodingWorkerSettings.minMaxTurns)–\(CodingWorkerSettings.maxMaxTurns)"
        let seconds = "\(CodingWorkerSettings.minTimeoutSeconds)–\(CodingWorkerSettings.maxTimeoutSeconds)"
        return L10n.text("Недопустимые настройки кодера (`codingWorker`): effort \(levels); maxTurns \(turns); timeoutSeconds \(seconds); model одной строкой",
                         "Invalid coding worker settings (`codingWorker`): effort \(levels); maxTurns \(turns); timeoutSeconds \(seconds); model on one line")
    }
    /// Text from the proposal inside one review line.
    private static func oneLine(_ raw: String, limit: Int = 120) -> String {
        String(raw.prefix(limit).map { hasControlCharacters(String($0)) ? " " : $0 })
    }
    private static func hasControlCharacters(_ text: String) -> Bool {
        text.contains(where: \.isNewline) || text.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    /// The first entries of a list; a longer one leaves a line, so that the rest is not dropped unseen.
    private static func bounded<T>(_ list: [T]?, _ field: String, _ skipped: inout [String]) -> ArraySlice<T> {
        let list = list ?? []
        if list.count > maximumList {
            skipped.append(L10n.text("Слишком длинный список «\(field)»: не больше \(maximumList)", "The list \"\(field)\" is too long: at most \(maximumList)"))
        }
        return list.prefix(maximumList)
    }
    private static func modelName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || name.count > maximumModel || hasControlCharacters(name) ? nil : name
    }

    private static func reviewRoles(of change: SettingsProposal.Change, in project: Project, diff: inout ProjectDiff, skipped: inout [String]) {
        let catalog = diff.catalog
        func usable(_ raw: String, in roles: [AgentRole], current: AgentRole) -> String?? {
            guard !raw.hasPrefix(AgentRoleID.internalPrefix), roles.contains(where: { $0.id == raw }) else { return nil }
            return .some(raw == current.id ? nil : raw)
        }
        if let raw = change.chatRole {
            if let role = usable(raw, in: catalog.all, current: project.chatRole(catalog)) { diff.chatRole = role }
            else { skipped.append(L10n.text("Недопустимая роль чатов: \(oneLine(raw, limit: 60))", "Role not available for chats: \(oneLine(raw, limit: 60))")) }
        }
        if let raw = change.jobRole {
            if let role = usable(raw, in: catalog.scheduled, current: project.jobRole(catalog)) { diff.jobRole = role }
            else { skipped.append(L10n.text("Недопустимая роль заданий: \(oneLine(raw, limit: 60))", "Role not available for scheduled jobs: \(oneLine(raw, limit: 60))")) }
        }
        let addOns = project.chatRoleAddOns ?? []
        func known(_ raw: String) -> Bool {
            if RoleAddOn.projectDefaultCases.contains(where: { $0.rawValue == raw }) { return true }
            skipped.append(L10n.text("Дополнение нельзя задать проекту: \(oneLine(raw, limit: 60))", "This add-on cannot be a project default: \(oneLine(raw, limit: 60))"))
            return false
        }
        for raw in bounded(change.addAddOns, "addAddOns", &skipped) where known(raw) && !addOns.contains(raw) && !diff.addAddOns.contains(raw) { diff.addAddOns.append(raw) }
        for raw in bounded(change.removeAddOns, "removeAddOns", &skipped) where known(raw) && addOns.contains(raw) && !diff.removeAddOns.contains(raw) { diff.removeAddOns.append(raw) }
        if let enabled = change.developmentEnvFiles { diff.developmentEnvFiles = enabled == (project.developmentEnvFiles != false) ? nil : enabled }
    }

    private static func reviewSites(of change: SettingsProposal.Change, in project: Project, diff: inout ProjectDiff, skipped: inout [String]) {
        let domains = AllowedDomainRule.usable(project.allowedDomains ?? [])
        for raw in bounded(change.addAllowedDomains, "addAllowedDomains", &skipped) {
            guard let domain = AllowedDomainRule.normalize(raw) else {
                skipped.append(L10n.text("Недопустимый домен: \(oneLine(raw))", "Invalid domain: \(oneLine(raw))")); continue
            }
            if !domains.contains(domain), !diff.addAllowedDomains.contains(domain) { diff.addAllowedDomains.append(domain) }
        }
        for raw in bounded(change.removeAllowedDomains, "removeAllowedDomains", &skipped) {
            if let domain = AllowedDomainRule.normalize(raw), domains.contains(domain), !diff.removeAllowedDomains.contains(domain) { diff.removeAllowedDomains.append(domain) }
        }
        let sites = project.cookieSites ?? []
        for raw in bounded(change.addCookieSites, "addCookieSites", &skipped) {
            guard let site = AllowedDomainRule.normalize(raw), !site.contains("*") else {
                skipped.append(L10n.text("Недопустимый сайт для cookie: \(oneLine(raw))", "Invalid cookie site: \(oneLine(raw))")); continue
            }
            if !sites.contains(site), !diff.addCookieSites.contains(site) { diff.addCookieSites.append(site) }
        }
        for raw in bounded(change.removeCookieSites, "removeCookieSites", &skipped) {
            let site = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if sites.contains(site), !diff.removeCookieSites.contains(site) { diff.removeCookieSites.append(site) }
        }
    }

    private static func reviewMCPServers(of change: SettingsProposal.Change, in project: Project, diff: inout ProjectDiff, skipped: inout [String]) {
        let approvals = project.mcpServers ?? [:]
        for name in bounded(change.revokeMCPServers, "revokeMCPServers", &skipped) where approvals[name] != nil && !diff.revokeMCPServers.contains(name) {
            diff.revokeMCPServers.append(name)
        }
        let wanted = bounded(change.approveMCPServers, "approveMCPServers", &skipped)
        guard !wanted.isEmpty else { return }
        let servers = ProjectMCPServers.servers(projectPath: project.path)
        for name in wanted {
            guard let server = servers.first(where: { $0.name == name }) else {
                skipped.append(L10n.text("В .mcp.json проекта нет подходящего сервера: \(oneLine(name, limit: 64))",
                                         "The project's .mcp.json has no usable server: \(oneLine(name, limit: 64))")); continue
            }
            if approvals[name] == server.fingerprint || diff.revokeMCPServers.contains(name) || diff.approveMCPServers.contains(where: { $0.name == name }) { continue }
            diff.approveMCPServers.append(.init(name: name, fingerprint: server.fingerprint, summary: server.summary))
        }
    }

    private static func reviewModels(of change: SettingsProposal.Change, in project: Project, diff: inout ProjectDiff, skipped: inout [String]) {
        for (agent, raw) in (change.chatModels ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard [AgentID.codex, .claudeCode, .antigravity].contains(AgentID(rawValue: agent)) else {
                skipped.append(L10n.text("Неизвестный агент: \(oneLine(agent, limit: 60))", "Unknown agent: \(oneLine(agent, limit: 60))")); continue
            }
            let model = raw.model.map(modelName), effort = raw.effort.map(modelName)
            guard model != .some(nil), effort != .some(nil) else { skipped.append(invalidLine("chatModels")); continue }
            let current = project.chatModels?[agent] ?? ModelChoice()
            let next = raw.isEmpty ? raw : ModelChoice(model: (model ?? nil) ?? current.model, effort: (effort ?? nil) ?? current.effort)
            diff.chatModels[agent] = next == current ? nil : next
        }
        let clears = change.clearCodingWorker == true
        guard let raw = change.codingWorker else {
            if clears { diff.codingWorker = nil; diff.clearCodingWorker = project.codingWorker != nil }
            return
        }
        guard !clears else { skipped.append(conflictLine("codingWorker", "clearCodingWorker")); return }
        let model = raw.model.map(modelName), effort = raw.effort.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard model != .some(nil), effort.map(CodingWorkerSettings.effortLevels.contains) != false else { skipped.append(workerLine()); return }
        let current = project.codingWorker ?? CodingWorkerOverride()
        let next = CodingWorkerOverride(enabled: raw.enabled ?? current.enabled, model: (model ?? nil) ?? current.model, effort: effort ?? current.effort)
        diff.codingWorker = next == current ? nil : next
        diff.clearCodingWorker = false
    }

    private static func reviewAutonomy(of change: SettingsProposal.Change, in project: Project, diff: inout ProjectDiff, skipped: inout [String]) {
        if let raw = change.autonomyMode {
            if let mode = ProjectAutonomyMode(rawValue: raw) { diff.autonomyMode = mode == project.resolvedAutonomyMode ? nil : mode }
            else { skipped.append(L10n.text("Неизвестный режим автономии: \(oneLine(raw, limit: 60))", "Unknown autonomy mode: \(oneLine(raw, limit: 60))")) }
        }
        func command(_ raw: String?, _ current: String?, _ field: String) -> String?? {
            guard let text = raw?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
            guard text.count <= maximumCommand, !hasControlCharacters(text) else { skipped.append(invalidLine(field)); return nil }
            return .some(text == current ?? "" ? nil : text)
        }
        if let text = command(change.autonomyVerifyCommand, project.autonomyVerifyCommand, "autonomyVerifyCommand") { diff.autonomyVerifyCommand = text }
        if let text = command(change.autonomyPrepareCommand, project.autonomyVerifyPrepareCommand, "autonomyPrepareCommand") { diff.autonomyPrepareCommand = text }
        func patterns(_ raw: [String]?, _ current: [String]?, _ field: String) -> [String]?? {
            guard let list = raw?.map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }) else { return nil }
            guard list.count <= maximumList, list.allSatisfy({ !$0.isEmpty && $0.count <= 240 && !hasControlCharacters($0) }),
                  (try? AutonomyProtectedPaths.universal(extraPatterns: list)) != nil else { skipped.append(invalidLine(field)); return nil }
            return .some(list == current ?? [] ? nil : list)
        }
        if let list = patterns(change.autonomyHotspots, project.autonomyHotspots, "autonomyHotspots") { diff.autonomyHotspots = list }
        if let list = patterns(change.autonomyProtectedPaths, project.autonomyProtectedPaths, "autonomyProtectedPaths") { diff.autonomyProtectedPaths = list }
    }

    /// Removals first: a new key or port for a known user and host needs the old target removed in the same request.
    private static func reviewSSHTargets(of change: SettingsProposal.Change, in project: Project, diff: inout ProjectDiff, skipped: inout [String]) {
        let current = SSHTargetRule.usable(project.sshTargets ?? [])
        func same(_ a: AgentPermissionProfile.SSHTarget, _ b: AgentPermissionProfile.SSHTarget) -> Bool { SSHTargetRule.destination(a) == SSHTargetRule.destination(b) }
        for raw in change.removeSSHTargets ?? [] {
            guard case .success(let target) = SSHTargetRule.checked(raw), let known = current.first(where: { same($0, target) }),
                  !diff.removeSSHTargets.contains(known) else { continue }
            diff.removeSSHTargets.append(known)
        }
        for raw in (change.addSSHTargets ?? []).prefix(SSHTargetRule.maximumPerChange) {
            // The key name stays out of these lines: the web client shows them too.
            func skip(_ rejection: SSHTargetRule.Rejection) {
                let name = String("\(raw.user.prefix(64))@\(raw.host.prefix(120))".map { $0.isNewline ? " " : $0 })
                let line = rejection == .limit ? rejection.message() : L10n.text("SSH-цель \(name): ", "SSH target \(name): ") + rejection.message()
                if !skipped.contains(line) { skipped.append(line) }
            }
            switch SSHTargetRule.checked(raw) {
            case .failure(let rejection): skip(rejection)
            case .success(let target):
                if current.contains(target) || diff.addSSHTargets.contains(target) { continue }
                let kept = current.filter { !diff.removeSSHTargets.contains($0) } + diff.addSSHTargets
                if kept.contains(where: { same($0, target) }) { skip(.duplicate); continue }
                guard kept.count < SSHTargetRule.maximumPerProject else { skip(.limit); continue }
                diff.addSSHTargets.append(target)
            }
        }
    }

    /// The app chat that asked: an existing, unarchived, interactive chat whose agent session ID (or app chat ID) equals
    /// `chat`. Nil otherwise; such a proposal stays a global review with `unknownAuthorNotice`. For a root file the label
    /// is agent-written, so it only picks where the card is shown: the chat later receives fixed app text
    /// (`SettingsProposalOutcome.message`), never its strings.
    public func requestingChat(in chats: [Chat]) -> Chat? { Self.chat(labeled: chat, in: chats) }
    public static func chat(labeled label: String?, in chats: [Chat]) -> Chat? {
        guard let label, !label.isEmpty else { return nil }
        return chats.first { chat in
            !chat.isArchived && !chat.isScheduledRecord && (chat.nativeSession?.nativeID == label || chat.id == label)
        }
    }
    /// Reviews by the ID of their `requestingChat`, in one pass over the chats; reviews without one are left out.
    public static func proposalsByChat(_ reviews: [SettingsProposalReview], in chats: [Chat]) -> [String: [SettingsProposalReview]] {
        guard !reviews.isEmpty else { return [:] }
        let chatIDs = chatIDsByLabel(in: chats)
        var result: [String: [SettingsProposalReview]] = [:]
        for review in reviews { if let label = review.chat, let id = chatIDs[label] { result[id, default: []].append(review) } }
        return result
    }
    /// `chat(labeled:in:)` for many labels: the first chat that has a label keeps it.
    static func chatIDsByLabel(in chats: [Chat]) -> [String: String] {
        var result: [String: String] = [:]
        for chat in chats where !chat.isArchived && !chat.isScheduledRecord {
            for label in [chat.id, chat.nativeSession?.nativeID] {
                if let label, !label.isEmpty, result[label] == nil { result[label] = chat.id }
            }
        }
        return result
    }

    public static func memoryScopeLine(_ scope: SemanticMemoryScope, language: AppLanguage = L10n.language) -> String {
        L10n.text("Группа памяти: ", "Memory group: ", language: language) + scope.displayName(language: language)
    }
    public static func semanticMemoryLine(_ enabled: Bool, language: AppLanguage = L10n.language) -> String {
        enabled
            ? L10n.text("Включить семантическую память: агенты смогут искать по чатам всех проектов своей группы",
                        "Turn semantic memory on: agents can search the chats of every project in their group", language: language)
            : L10n.text("Выключить семантическую память", "Turn semantic memory off", language: language)
    }

    /// Shown on a global review (no requesting chat): nothing continues the task after the decision.
    public static func unknownAuthorNotice(language: AppLanguage = L10n.language) -> String {
        L10n.text("Неизвестно, какой чат запросил это изменение, поэтому после «Применить» задача сама не продолжится: вернись в тот чат и скажи ему продолжить.",
                  "The chat that requested this change is unknown, so after Apply the task will not continue by itself: return to that chat and tell it to continue.",
                  language: language)
    }

    /// Display and Apply use a fresh filesystem check, not proposal-time state. This never creates a folder.
    public var missingFolders: [String] {
        (projects.flatMap(\.addFolders) + addSharedRoots).map(\.path).filter { !FileManager.default.fileExists(atPath: $0) }
    }
    public static func missingFolderWarning(language: AppLanguage = L10n.language) -> String {
        L10n.text("Папка отсутствует. Доступ сохранится, но внешняя граница не включит этот путь до создания папки. Приложение не создаст её и не даст доступ к родительской папке. После создания граница заново скомпилирует сохранённые права со следующего сообщения; повторный запрос не нужен.",
                  "The folder does not exist. Access will be saved, but the external boundary omits this path until the folder exists. The app will not create it or grant its parent. After creation, the boundary recompiles saved grants on the next message; no repeated request is needed.", language: language)
    }

    /// The project an agent names by UUID, folder path, name or folder name, in that order. The first kind that matches
    /// decides; nil when it matches several projects. Removed projects never match.
    static func resolveProject(_ raw: String, in projects: [Project], home: String) -> Project? {
        let target = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        let active = projects.filter { !$0.isRemoved }
        let folded = target.lowercased()
        func url(_ path: String) -> URL { URL(fileURLWithPath: path).standardizedFileURL }
        var tiers: [(Project) -> Bool] = [{ $0.id.uuidString.lowercased() == folded }]
        if let path = absolute(target, home: home) {
            tiers.append { url($0.path).path == path }
            let resolved = url(path).resolvingSymlinksInPath().path
            tiers.append { url($0.path).resolvingSymlinksInPath().path == resolved }
        }
        tiers += [{ $0.name == target }, { $0.name.lowercased() == folded }, { url($0.path).lastPathComponent.lowercased() == folded }]
        for matches in tiers {
            let found = active.filter(matches)
            if !found.isEmpty { return found.count == 1 ? found[0] : nil }
        }
        return nil
    }

    /// `~/` expanded, standardized; nil for relative paths and `..` components.
    static func absolute(_ raw: String, home: String) -> String? {
        var path = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if path == "~" { path = home } else if path.hasPrefix("~/") { path = home + path.dropFirst(1) }
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

extension SavedState {
    /// Applies a reviewed proposal; returns whether anything changed.
    @discardableResult public mutating func apply(_ review: SettingsProposalReview, now: Date = Date()) -> Bool {
        var changed = false
        if let enabled = review.semanticMemory, enabled != isSemanticMemoryEnabled {
            semanticMemoryEnabled = enabled ? true : nil
            changed = true
        }
        changed = applyApp(review) || changed
        for diff in review.projects {
            guard let index = projects.firstIndex(where: { $0.id == diff.projectID }) else { continue }
            let previous = projects[index]
            var project = previous
            if let sandbox = diff.sandbox { project.commandSandbox = sandbox ? nil : false }
            if let scope = diff.memoryScope { project.memoryScope = scope == .isolated ? nil : scope }
            // An untouched field stays as it is: `accessPresets` is nil until the suggested sets are filled in.
            if !diff.addPresets.isEmpty || !diff.removePresets.isEmpty {
                var presets = (project.accessPresets ?? []).filter { !diff.removePresets.contains($0) }
                presets += diff.addPresets.filter { !presets.contains($0) }
                project.accessPresets = AccessPresetCatalog.all.map(\.id).filter(presets.contains)
            }
            if !diff.addFolders.isEmpty || !diff.removeFolders.isEmpty {
                project.extraRoots = (project.extraRoots ?? []).filter { root in
                    !diff.removeFolders.contains(root.path) && !diff.addFolders.contains { $0.path == root.path }
                } + diff.addFolders
            }
            var commands = (project.sandboxCommands ?? []).filter { !diff.removeCommands.contains($0) }
            commands += diff.addCommands.filter { !commands.contains($0) }
            project.sandboxCommands = commands.isEmpty ? nil : commands
            var items = KeychainItemRule.usable(project.keychainItems ?? []).filter { !diff.removeKeychainItems.contains($0) }
            items += diff.addKeychainItems.filter { !items.contains($0) }
            items = Array(items.prefix(KeychainItemRule.maximumPerProject))
            project.keychainItems = items.isEmpty ? nil : items
            let removed = Set(diff.removeSSHTargets.map(SSHTargetRule.destination))
            var targets = SSHTargetRule.usable(project.sshTargets ?? []).filter { !removed.contains(SSHTargetRule.destination($0)) }
            let kept = Set(targets.map(SSHTargetRule.destination))
            targets += diff.addSSHTargets.filter { !kept.contains(SSHTargetRule.destination($0)) }
            targets = Array(targets.prefix(SSHTargetRule.maximumPerProject))
            project.sshTargets = targets.isEmpty ? nil : targets
            project.applySettings(diff, catalog: roleCatalog)
            project.reconcileGrantOrigins(previous: previous, source: "proposal", chatID: review.chat, reason: review.reason, now: now)
            if project != previous { projects[index] = project; changed = true }
        }
        return changed
    }

    /// The app-wide part, except `turnProgressAutoSummary`, which is a preference outside the saved state.
    private mutating func applyApp(_ review: SettingsProposalReview) -> Bool {
        var changed = false
        func set<T: Equatable>(_ field: inout T, _ value: T) { if field != value { field = value; changed = true } }
        if let worker = review.codingWorker { set(&codingWorker, worker.clamped) }
        if let routing = review.visualTaskRouting { set(&visualTaskRouting, routing.clamped) }
        if let enabled = review.autonomyEnabled { set(&coordinatorAutonomyEnabled, enabled) }
        if let mode = review.autonomySelfHealing { set(&autonomySelfHealingMode, mode) }
        if !review.addSharedRoots.isEmpty || !review.removeSharedRoots.isEmpty {
            let roots = (sharedRoots ?? []).filter { root in
                !review.removeSharedRoots.contains(SharedRoots.canonical(root.path)) && !review.addSharedRoots.contains { $0.path == SharedRoots.canonical(root.path) }
            } + review.addSharedRoots
            set(&sharedRoots, roots.isEmpty ? nil : roots)
        }
        if let hub = review.backlogHub { set(&backlogHub, hub) } else if review.removeBacklogHub { set(&backlogHub, nil) }
        return changed
    }
}

extension Project {
    /// The parts of a reviewed proposal beyond the grants.
    fileprivate mutating func applySettings(_ diff: SettingsProposalReview.ProjectDiff, catalog: AgentRoleCatalog) {
        if let role = diff.chatRole.flatMap(catalog.role) { chatRoleID = role.id; defaultChatAccessMode = role.legacyAccessMode }
        if let role = diff.jobRole.flatMap(catalog.role), role.id != AgentRoleID.fullOperator { jobRoleID = role.id; accessMode = role.legacyAccessMode }
        if !diff.addAddOns.isEmpty || !diff.removeAddOns.isEmpty {
            let wanted = (chatRoleAddOns ?? []).filter { !diff.removeAddOns.contains($0) } + diff.addAddOns
            let kept = RoleAddOn.projectDefaultCases.map(\.rawValue).filter(wanted.contains)
            chatRoleAddOns = kept.isEmpty ? nil : kept
        }
        if let enabled = diff.developmentEnvFiles { developmentEnvFiles = enabled ? nil : false }
        if !diff.addAllowedDomains.isEmpty || !diff.removeAllowedDomains.isEmpty {
            let domains = AllowedDomainRule.usable((allowedDomains ?? []).filter { !diff.removeAllowedDomains.contains($0.lowercased()) } + diff.addAllowedDomains)
            allowedDomains = domains.isEmpty ? nil : domains
        }
        if !diff.addCookieSites.isEmpty || !diff.removeCookieSites.isEmpty {
            let sites = (cookieSites ?? []).filter { !diff.removeCookieSites.contains($0) }
            cookieSites = sites + diff.addCookieSites.filter { !sites.contains($0) }
        }
        if !diff.approveMCPServers.isEmpty || !diff.revokeMCPServers.isEmpty {
            var approvals = (mcpServers ?? [:]).filter { !diff.revokeMCPServers.contains($0.key) }
            for server in diff.approveMCPServers { approvals[server.name] = server.fingerprint }
            mcpServers = approvals.isEmpty ? nil : approvals
        }
        for (agent, choice) in diff.chatModels {
            setChatModel(choice, agent: agent)
            if choice.isEmpty, defaultChatAgent == agent { defaultChatAgent = nil }
        }
        if let worker = diff.codingWorker { codingWorker = worker } else if diff.clearCodingWorker { codingWorker = nil }
        if let mode = diff.autonomyMode { autonomyMode = mode == .off ? nil : mode }
        if let command = diff.autonomyVerifyCommand { autonomyVerifyCommand = command.isEmpty ? nil : command }
        if let command = diff.autonomyPrepareCommand { autonomyVerifyPrepareCommand = command.isEmpty ? nil : command }
        if let list = diff.autonomyHotspots { autonomyHotspots = list.isEmpty ? nil : list }
        if let list = diff.autonomyProtectedPaths { autonomyProtectedPaths = list.isEmpty ? nil : list }
    }
}

extension SettingsProposalReview {
    /// Every effective change with its state before and after and its risk. SSH key names never appear here: the web shows these.
    public func diffItems(language: AppLanguage = L10n.language) -> [SettingsProposalDiffItem] {
        appItems(language: language) + projects.flatMap { $0.items(language: language) }
    }

    private func appItems(language: AppLanguage) -> [SettingsProposalDiffItem] {
        let words = SettingsProposalWords(language: language)
        func text(_ ru: String, _ en: String) -> String { words.text(ru, en) }
        var items: [SettingsProposalDiffItem] = []
        func add(_ field: String, _ label: String, _ before: String, _ after: String, _ risk: SettingsProposalRisk) {
            items.append(.init(scope: .app, projectID: nil, projectName: nil, field: field, label: label, before: before, after: after, risk: risk))
        }
        if let semanticMemory { add("semanticMemory", text("Семантическая память", "Semantic memory"), words.onOff(!semanticMemory), words.onOff(semanticMemory), .safe) }
        if let enabled = turnProgressAutoSummary {
            add("turnProgressAutoSummary", text("Автоматическая сводка хода работы", "Automatic turn progress summaries"), words.onOff(!enabled), words.onOff(enabled), .safe)
        }
        if let codingWorker {
            func describe(_ value: CodingWorkerSettings) -> String {
                [words.onOff(value.enabled), value.model, "effort: \(value.effort)", text("ходов: \(value.maxTurns)", "turns: \(value.maxTurns)"),
                 text("лимит: \(value.timeoutSeconds) с", "timeout: \(value.timeoutSeconds) s")].joined(separator: ", ")
            }
            add("codingWorker", text("Кодер Claude", "Claude coding worker"), describe(previous.codingWorker), describe(codingWorker), .safe)
        }
        if let visualTaskRouting {
            func describe(_ value: VisualTaskRoutingSettings) -> String { words.onOff(value.enabled) + ", " + value.model }
            add("visualTaskRouting", text("Визуальные задачи через Claude", "Visual tasks through Claude"), describe(previous.visualTaskRouting), describe(visualTaskRouting), .safe)
        }
        if let enabled = autonomyEnabled {
            add("autonomyEnabled", text("Автономия координатора", "Coordinator autonomy"), words.onOff(!enabled), words.onOff(enabled), enabled ? .boundary : .safe)
        }
        if let mode = autonomySelfHealing {
            func describe(_ value: AutonomySelfHealingMode) -> String {
                switch value {
                case .off: words.onOff(false)
                case .shadow: text("только диагностика", "diagnosis only")
                case .live: text("диагностика и исправления", "diagnosis and repairs")
                }
            }
            func rank(_ value: AutonomySelfHealingMode) -> Int { switch value { case .off: 0; case .shadow: 1; case .live: 2 } }
            add("autonomySelfHealing", text("Самовосстановление приложения", "App self-healing"), describe(previous.autonomySelfHealing), describe(mode),
                rank(mode) > rank(previous.autonomySelfHealing) ? .boundary : .safe)
        }
        for root in addSharedRoots {
            let old = previous.sharedRoots.first { $0.path == root.path }
            add("sharedRoots", text("Папка для всех проектов: ", "Folder for every project: ") + root.path, words.access(old), words.access(root),
                old?.writable == true && !root.writable ? .safe : .boundary)
        }
        for path in removeSharedRoots {
            add("sharedRoots", text("Папка для всех проектов: ", "Folder for every project: ") + path, words.access(previous.sharedRoots.first { $0.path == path }), words.access(nil), .safe)
        }
        if backlogHub != nil || removeBacklogHub {
            func describe(_ value: BacklogHubConfig?) -> String {
                guard let value else { return words.unset }
                return ([value.hubPath, value.backlogFile] + [value.inboxFolder].compactMap { $0 }).joined(separator: ", ")
            }
            add("backlogHub", text("Общий бэклог", "Central backlog"), describe(previous.backlogHub), describe(backlogHub), backlogHub == nil ? .safe : .boundary)
        }
        return items
    }
}

private struct SettingsProposalWords {
    let language: AppLanguage
    func text(_ ru: String, _ en: String) -> String { L10n.text(ru, en, language: language) }
    func onOff(_ value: Bool) -> String { value ? text("включено", "on") : text("выключено", "off") }
    func access(_ root: AgentPermissionProfile.Root?) -> String {
        guard let root else { return text("нет доступа", "no access") }
        return root.writable ? text("чтение и запись", "read and write") : text("только чтение", "read only")
    }
    var unset: String { text("не задано", "not set") }
    var byDefault: String { text("по умолчанию", "default") }
}

extension SettingsProposalReview.ProjectDiff {
    fileprivate func items(language: AppLanguage) -> [SettingsProposalDiffItem] {
        let words = SettingsProposalWords(language: language)
        func text(_ ru: String, _ en: String) -> String { words.text(ru, en) }
        var items: [SettingsProposalDiffItem] = []
        func add(_ field: String, _ label: String, _ before: String, _ after: String, _ risk: SettingsProposalRisk) {
            items.append(.init(scope: .project, projectID: projectID, projectName: name, field: field, label: label, before: before, after: after, risk: risk))
        }
        /// A grant that is there or not: adding one widens, removing one narrows.
        func grants(_ field: String, _ title: String, add added: [String], remove removed: [String]) {
            let no = text("нет", "not granted"), yes = text("разрешено", "granted")
            for value in added { add(field, title + ": " + value, no, yes, .boundary) }
            for value in removed { add(field, title + ": " + value, yes, no, .safe) }
        }
        func set(_ id: String) -> String { AccessPresetCatalog.preset(id)?.title(language: language) ?? id }
        func addOn(_ id: String) -> String { RoleAddOn(rawValue: id)?.title(language: language) ?? id }

        if let id = chatRole, let role = catalog.role(id) {
            let old = previous.chatRole(catalog)
            add("chatRole", text("Роль чатов", "Chat role"), old.title(language: language), role.title(language: language), Self.roleRisk(from: old, to: role))
        }
        if let id = jobRole, let role = catalog.role(id) {
            let old = previous.jobRole(catalog)
            add("jobRole", text("Роль заданий по расписанию", "Scheduled job role"), old.title(language: language), role.title(language: language), Self.roleRisk(from: old, to: role))
        }
        grants("addOns", text("Дополнение новых чатов", "Add-on of new chats"), add: addAddOns.map(addOn), remove: removeAddOns.map(addOn))
        if let sandbox { add("sandbox", text("Песочница команд", "Command sandbox"), words.onOff(!sandbox), words.onOff(sandbox), sandbox ? .safe : .boundary) }
        if let enabled = developmentEnvFiles {
            add("developmentEnvFiles", text("Чтение dev-файлов .env", "Reading development .env files"), words.onOff(!enabled), words.onOff(enabled), enabled ? .boundary : .safe)
        }
        grants("presets", text("Набор доступа", "Access set"), add: addPresets.map(set), remove: removePresets.map(set))
        for root in addFolders {
            let old = previous.extraRoots?.first { $0.path == root.path }
            add("folders", text("Папка: ", "Folder: ") + root.path, words.access(old), words.access(root), old?.writable == true && !root.writable ? .safe : .boundary)
        }
        for path in removeFolders where !addFolders.contains(where: { $0.path == path }) {
            add("folders", text("Папка: ", "Folder: ") + path, words.access(previous.extraRoots?.first { $0.path == path }), words.access(nil), .safe)
        }
        grants("commands", text("Доверенная команда", "Trusted command"), add: addCommands, remove: removeCommands)
        grants("keychainItems", text("Запись Связки ключей", "Keychain item"), add: addKeychainItems.map(KeychainItemRule.label), remove: removeKeychainItems.map(KeychainItemRule.label))
        grants("sshTargets", text("SSH-цель", "SSH target"), add: addSSHTargets.map(SSHTargetRule.label), remove: removeSSHTargets.map(SSHTargetRule.label))
        if !addAllowedDomains.isEmpty || !removeAllowedDomains.isEmpty {
            func describe(_ list: [String]) -> String { list.isEmpty ? text("любые (сеть не ограничена)", "any (network not limited)") : list.joined(separator: ", ") }
            // Without a list the network is open, so removing the last domain widens access.
            add("allowedDomains", text("Разрешённые домены", "Allowed domains"), describe(AllowedDomainRule.usable(previous.allowedDomains ?? [])), describe(resultingDomains),
                addAllowedDomains.isEmpty && !resultingDomains.isEmpty ? .safe : .boundary)
        }
        grants("cookieSites", text("Импорт cookie", "Cookie import"), add: addCookieSites, remove: removeCookieSites)
        for server in approveMCPServers {
            let summary = String(CodingWorkerRedaction.redact(server.summary).map { $0.isNewline ? " " : $0 })
            add("mcpServers", text("MCP-сервер: ", "MCP server: ") + server.name,
                previous.mcpServers?[server.name] == nil ? text("не одобрен", "not approved") : text("одобрено прежнее определение", "an earlier definition approved"),
                text("одобрен: ", "approved: ") + summary, .boundary)
        }
        for server in revokeMCPServers {
            add("mcpServers", text("MCP-сервер: ", "MCP server: ") + server, text("одобрен", "approved"), text("не одобрен", "not approved"), .safe)
        }
        if let memoryScope {
            add("memoryScope", text("Группа памяти", "Memory group"), previous.resolvedMemoryScope.displayName(language: language), memoryScope.displayName(language: language), .safe)
        }
        for (agent, choice) in chatModels.sorted(by: { $0.key < $1.key }) {
            func describe(_ value: ModelChoice?) -> String { (value?.model ?? words.byDefault) + ", effort: " + (value?.effort ?? words.byDefault) }
            add("chatModels", text("Модель новых чатов: ", "Model of new chats: ") + agent, describe(previous.chatModels?[agent]), describe(choice), .safe)
        }
        if codingWorker != nil || clearCodingWorker {
            func describe(_ value: CodingWorkerOverride?) -> String {
                guard let value, !value.isEmpty else { return text("как в приложении", "same as the app") }
                return [value.enabled.map(words.onOff), value.model, value.effort.map { "effort: " + $0 }].compactMap { $0 }.joined(separator: ", ")
            }
            add("codingWorker", text("Кодер Claude", "Claude coding worker"), describe(previous.codingWorker), describe(codingWorker), .safe)
        }
        if let mode = autonomyMode {
            func describe(_ value: ProjectAutonomyMode) -> String {
                switch value {
                case .off: words.onOff(false)
                case .groomingOnly: text("только разбор бэклога", "backlog grooming only")
                case .branchOnly: text("работа в отдельных ветках", "work in separate branches")
                case .fullCycle: text("полный цикл", "full cycle")
                }
            }
            add("autonomyMode", text("Автономия проекта", "Project autonomy"), describe(previous.resolvedAutonomyMode), describe(mode),
                mode > previous.resolvedAutonomyMode ? .boundary : .safe)
        }
        func value(_ text: String?) -> String { text.flatMap { $0.isEmpty ? nil : $0 } ?? words.unset }
        if let command = autonomyVerifyCommand {
            add("autonomyVerifyCommand", text("Команда проверки автономных веток", "Check command of autonomous branches"), value(previous.autonomyVerifyCommand), value(command), .boundary)
        }
        if let command = autonomyPrepareCommand {
            add("autonomyPrepareCommand", text("Команда подготовки к проверке", "Preparation command of the check"), value(previous.autonomyVerifyPrepareCommand), value(command), .boundary)
        }
        if let list = autonomyHotspots {
            add("autonomyHotspots", text("Общие файлы автономии", "Shared files of autonomy"), value(previous.autonomyHotspots?.joined(separator: ", ")), value(list.joined(separator: ", ")), .boundary)
        }
        if let list = autonomyProtectedPaths {
            add("autonomyProtectedPaths", text("Защищённые файлы автономии", "Protected files of autonomy"), value(previous.autonomyProtectedPaths?.joined(separator: ", ")), value(list.joined(separator: ", ")), .boundary)
        }
        return items
    }
    private static func roleRisk(from old: AgentRole, to new: AgentRole) -> SettingsProposalRisk {
        ProjectAccessChangePolicy.isStrictlyNarrowerRole(from: old, to: new) ? .safe : .boundary
    }
}

/// The user's decision on a proposal, and the one fixed message the requesting chat receives for it. The message never
/// carries text from the proposal (paths, commands, reason): any chat can name another chat in its proposal.
public enum SettingsProposalOutcome: Sendable {
    /// `appliedWithoutEffect`: applied, but every added trusted command stays inside this chat's external boundary
    /// (`SettingsProposalOutcome.afterApply(_:notes:)`), so nothing new applies and a retry would fail the same way.
    /// `unusable`: not a decision. The file in the chat's own folder did not decode or changed nothing, so the app removed
    /// it unseen; the chat learns that and gets the format once more instead of believing the request waits.
    /// `alreadyGranted`: not a decision either. The file named a known project and asked only for settings it already has,
    /// so it must distinguish saved settings from the process's effective grants and report the refusal, not ask again.
    case applied, appliedPendingFolders, appliedWithoutEffect, rejected, unusable, alreadyGranted
    public func message(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .alreadyGranted: L10n.text(
            "Switchboard: твой запрос на изменение настроек проекта ничего не меняет: всё запрошенное у проекта уже есть. Приложение удалило файл, пользователь его не видел. Не отправляй этот запрос снова. Сохранённый доступ может ещё не действовать в процессе: отсутствующая папка не входит во внешнюю границу; после её создания процесс обновится со следующего сообщения. Не создавай её через обход и не запрашивай родительскую папку. Сообщи точную команду или путь и полный текст ошибки, затем продолжай независимую часть задачи.",
            "Switchboard: your project settings request changes nothing: the project already has everything it asks for. The app removed the file and the user never saw it. Do not send this request again. Saved access may not yet be effective in the process: a missing folder is omitted from the external boundary; after creation the process refreshes on the next message. Do not create it through a workaround or request its parent. Report the exact command or path and full error text, then continue independent work.",
            language: language)
        case .unusable: L10n.text(
            "Switchboard: твой запрос на изменение настроек проекта не принят: файл не соответствует формату или ничего не меняет (например, указан неизвестный проект). Приложение удалило его, пользователь его не видел. Если доступ всё ещё нужен, запиши запрос заново в папку \"$\(SettingsProposalInbox.environmentKey)\" строго в формате: \(SettingsProposalInbox.format()). Не придумывай другие поля.",
            "Switchboard: your project settings request was not accepted: the file does not match the format or changes nothing (for example, an unknown project). The app removed it and the user never saw it. If you still need the access, write the request again into the folder \"$\(SettingsProposalInbox.environmentKey)\" in exactly this format: \(SettingsProposalInbox.format()). Do not invent other fields.",
            language: language)
        case .applied: L10n.text(
            "Switchboard: пользователь применил твой запрос на изменение настроек проекта. Процесс обновит доступ с этого сообщения. Отсутствующие папки не входят во внешнюю границу до их создания и следующего сообщения. Можно повторить только шаг с подтверждённым отказом до выполнения; действие с неопределённым результатом не повторяй. Продолжай задачу.",
            "Switchboard: the user applied your project settings request. The process refreshes access from this message. Missing folders remain outside the external boundary until created and the next message starts. Retry only a step confirmed refused before execution; never repeat an action with an uncertain outcome. Continue the task.",
            language: language)
        case .appliedPendingFolders: L10n.text(
            "Switchboard: пользователь применил настройки проекта. Доступ сохранён, но некоторые добавленные папки отсутствуют: внешняя граница пока не включает их. Приложение не создаёт папки и не даёт доступ к их родителям. Сообщи, какая папка отсутствует; после её создания доступ обновится со следующего сообщения. Не отправляй тот же запрос снова и не повторяй действие с неопределённым результатом. Продолжай независимую часть задачи.",
            "Switchboard: the user applied the project settings. Access is saved, but some added folders do not exist: the external boundary omits them for now. The app does not create folders or grant their parents. Report the missing folder; after creation access refreshes on the next message. Do not submit the same request again or replay an action with an uncertain outcome. Continue independent work.", language: language)
        case .appliedWithoutEffect: L10n.text(
            "Switchboard: пользователь применил твой запрос на изменение настроек проекта, но этот чат работает под внешней границей: добавленная доверенная команда всё равно выполняется внутри неё и не получает дополнительного доступа. Не повторяй тот же шаг. Сообщи, что задача заблокирована, или запроси правильный доступ: набор доступа с командой-посредником, папку, запись Связки ключей (`addKeychainItems`) или инструмент приложения.",
            "Switchboard: the user applied your project settings request, but this chat runs under the external boundary: the added trusted command still runs inside it and gets no extra access. Do not retry the same step. Report that the task is blocked, or request the right access: an access set with a mediated command, a folder, a Keychain item (`addKeychainItems`) or an app-owned tool.",
            language: language)
        case .rejected: L10n.text(
            "Switchboard: пользователь отклонил твой запрос на изменение настроек проекта. Не ищи другой способ получить тот же доступ. Продолжай независимую часть задачи или сообщи, что без этого доступа задача заблокирована.",
            "Switchboard: the user rejected your project settings request. Do not look for another way to get the same access. Continue the independent part of the task, or report that the task is blocked without this access.",
            language: language)
        }
    }
}

/// The folder agents write proposals to and its reader. Each chat's provider process gets its own subfolder, chosen by the
/// app at launch (`chatFolder`): the variable points there and the write grant covers only it, so the app knows the author
/// of a proposal from the folder it lies in, without any agent-written field. Files in the root come from sessions started
/// before per-chat folders and keep the old rule (the agent-written `chat`).
public enum SettingsProposalInbox {
    public static let environmentKey = "SWITCHBOARD_SETTINGS_PROPOSALS"
    public static var directory: URL { Locations.root.appendingPathComponent("settings-proposals", isDirectory: true) }
    static let maximumFiles = 20, maximumSize = 64 * 1024, maximumFolders = 500
    /// An empty folder of no current chat is removed only after this long, so a launch that has just created it (a new
    /// Codex thread before its ID is known) never loses it.
    static let staleFolderAge: TimeInterval = 3600

    /// A folder name the app chose: a session ID or an app token. ASCII letters, digits, `-` and `_` only, starting with a
    /// letter or digit, so it can never be `..`, a nested path or hidden.
    public static func isFolderName(_ name: String) -> Bool {
        (1...100).contains(name.count) && name.first.map { $0.isASCII && ($0.isLetter || $0.isNumber) } == true
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }
    /// One chat's folder: `name` is the session ID the app launched the process for (Claude) or an app token (a Codex
    /// worker). Nil for a name the app would not create. With `create`, the folder exists afterwards.
    public static func chatFolder(_ name: String, directory: URL = directory, create: Bool = false) -> URL? {
        guard isFolderName(name) else { return nil }
        let folder = directory.appendingPathComponent(name, isDirectory: true)
        if create { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        return folder
    }
    /// The folder for `propose_settings_change` of the chat `id`, created when it is missing. An ID that cannot be a folder
    /// name (`web:<UUID>`) gets a derived name with a digest, so that two chats never share a folder, and `recordAuthor`
    /// maps it back to the chat.
    public static func ensureChatFolder(forChatID id: String, directory: URL = directory) -> URL? {
        if isFolderName(id) { return chatFolder(id, directory: directory, create: true) }
        guard (1...100).contains(id.count) else { return nil }
        let digest = SHA256.hash(data: Data(id.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let name = "chat-" + String(id.prefix(60).map { isFolderName(String($0)) ? $0 : "-" }) + "-" + digest
        guard let folder = chatFolder(name, directory: directory, create: true) else { return nil }
        if authors(directory: directory)[name] != id { recordAuthor(folder: name, session: id, directory: directory) }
        return folder
    }
    /// Where the app records which session a token folder belongs to (a new Codex thread gets its ID only after its worker
    /// started). Next to the inbox, never inside it: no agent grant covers it.
    public static func authorsFile(directory: URL = directory) -> URL {
        directory.deletingLastPathComponent().appendingPathComponent(directory.lastPathComponent + "-authors.json")
    }
    /// Records that `folder` belongs to `session`; entries of folders that no longer exist are dropped. Called by the app
    /// only, with a name it chose and the session ID the provider returned.
    public static func recordAuthor(folder: String, session: String, directory: URL = directory) {
        guard isFolderName(folder), !session.isEmpty, session.count <= 100 else { return }
        var map = authors(directory: directory).filter { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.key).path) }
        map[folder] = session
        guard let data = try? JSONEncoder().encode(map) else { return }
        try? data.write(to: authorsFile(directory: directory), options: .atomic)
    }
    static func authors(directory: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: authorsFile(directory: directory)),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return map.filter { isFolderName($0.key) }
    }
    /// Removes a folder only while it is empty (`rmdir`): a file written meanwhile is never deleted with it.
    public static func removeEmptyFolder(_ folder: URL) { _ = rmdir(folder.path) }

    /// Pending proposals, oldest first. Unreadable or oversized files and proposals that change nothing are removed.
    /// Reads the root and one level of per-chat folders; links are never followed. A file in a folder is authored by the
    /// session the folder belongs to; an empty folder of no current chat is removed once it is stale.
    /// `unusable` receives the author label (the folder's session) of each removed file from a chat's own folder and why it
    /// was removed: `.unusable` (did not decode, or named no known project) or `.alreadyGranted` (a known project already has
    /// everything it asks for). Root files have no known author and are removed silently, as before.
    public static func load(state: SavedState, directory: URL = directory, manager: FileManager = .default, now: Date = Date(),
                            turnProgressAutoSummary: Bool = TurnProgress.isAutoSummaryEnabled,
                            unusable: ((String, SettingsProposalOutcome) -> Void)? = nil) -> [SettingsProposalReview] {
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let entries = (try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys)) ?? []
        let map = authors(directory: directory)
        func proposalFiles(_ urls: [URL]) -> [URL] { urls.filter { $0.pathExtension == "json" && !$0.lastPathComponent.hasPrefix(".") } }
        var files: [(url: URL, folder: String?)] = proposalFiles(entries).map { ($0, nil) }
        var folders = 0
        lazy var chatIDs = SettingsProposalReview.chatIDsByLabel(in: state.chats)
        for entry in entries where isFolderName(entry.lastPathComponent) {
            let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
            guard values?.isDirectory == true, values?.isSymbolicLink != true else { continue }
            folders += 1
            guard folders <= maximumFolders else { break }
            let name = entry.lastPathComponent
            let inside = proposalFiles((try? manager.contentsOfDirectory(at: entry, includingPropertiesForKeys: keys)) ?? [])
            if inside.isEmpty {
                if chatIDs[map[name] ?? name] == nil,
                   now.timeIntervalSince(values?.contentModificationDate ?? now) > staleFolderAge { removeEmptyFolder(entry) }
                continue
            }
            files += inside.map { ($0, name) }
        }
        func id(_ file: (url: URL, folder: String?)) -> String { (file.folder.map { $0 + "/" } ?? "") + file.url.lastPathComponent }
        files.sort { (date($0.url) ?? .distantPast, id($0)) < (date($1.url) ?? .distantPast, id($1)) }
        var result: [SettingsProposalReview] = []
        for file in files.prefix(maximumFiles) {
            let values = try? file.url.resourceValues(forKeys: Set(keys))
            let author = file.folder.map { map[$0] ?? $0 }
            func discard(_ outcome: SettingsProposalOutcome = .unusable) {
                try? manager.removeItem(at: file.url)
                if let author, (try? manager.attributesOfItem(atPath: file.url.path)) == nil { unusable?(author, outcome) }
            }
            guard values?.isRegularFile == true, values?.isSymbolicLink != true, (values?.fileSize ?? .max) <= maximumSize,
                  let data = try? Data(contentsOf: file.url), let proposal = try? JSONDecoder().decode(SettingsProposal.self, from: data) else {
                discard(); continue
            }
            let review = SettingsProposalReview(id: id(file), proposal: proposal, state: state, folder: file.folder, author: author,
                                                turnProgressAutoSummary: turnProgressAutoSummary)
            if review.changesNothing && review.skipped.isEmpty { discard(review.namesKnownProject ? .alreadyGranted : .unusable); continue }
            result.append(review)
        }
        return result
    }
    /// Removes one proposal file; true when it is gone afterwards. A decided proposal is continued only after its file
    /// is gone, so a restart can never show it again and a continuation is sent at most once. The id is `<name>` or
    /// `<folder>/<name>` and never reaches outside the inbox: no `..`, no deeper path, no hidden name, no linked folder.
    @discardableResult public static func remove(_ id: String, directory: URL = directory) -> Bool {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard (1...2).contains(parts.count), let name = parts.last, !name.isEmpty, !name.hasPrefix(".") else { return false }
        var parent = directory
        if parts.count == 2 {
            guard isFolderName(parts[0]) else { return false }
            parent = directory.appendingPathComponent(parts[0], isDirectory: true)
            // `attributesOfItem` does not follow a link; a missing folder means the file is gone.
            guard let type = (try? FileManager.default.attributesOfItem(atPath: parent.path))?[.type] as? FileAttributeType else { return true }
            guard type == .typeDirectory else { return false }
        }
        let file = parent.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: file)
        return (try? FileManager.default.attributesOfItem(atPath: file.path)) == nil
    }
    /// The JSON shape of a proposal, as the instructions and the `unusable` continuation show it.
    public static func format(sharedChatVariable: String? = nil) -> String {
        let chat = sharedChatVariable.map { #""chat": "<$"# + $0 + #">", "# } ?? ""
        return "{" + chat + #""reason": "...", "changes": [{"project": "<project path or name>", "addPresets": ["vercel"], "removePresets": [], "addFolders": [{"path": "~/path", "writable": false}], "removeFolders": [], "addCommands": ["zsh scripts/build.sh"], "removeCommands": [], "addKeychainItems": [{"service": "example-api", "account": "me"}], "removeKeychainItems": [], "memoryScope": "shared:work", "sandbox": true}], "semanticMemory": true}"#
    }
    /// How a chat writes a proposal, shared by every provider whose sessions can write to the inbox. Without
    /// `sharedChatVariable` the variable names the chat's own folder and the app knows the author, so the format has no
    /// `chat`. With it (a process that writes to the shared root) `chat` is required and holds that variable's value.
    public static func instructions(sharedChatVariable: String? = nil, shellEnabled: Bool = true) -> String {
        let presets = AccessPresetCatalog.all.map(\.id).joined(separator: ", ")
        let format = format(sharedChatVariable: sharedChatVariable)
        let author = sharedChatVariable.map { "- `chat` is REQUIRED (`$\($0)`); without it the task will not continue by itself." } ?? "- Per-chat folder: no `chat` field is needed."
        let shellRules = shellEnabled ? "\n" + [boundaryCommandRule(), keychainItemRule(), gitBoundaryRule()].joined(separator: "\n") : ""
        return """
            Only the user changes Switchboard project settings (sandbox, access sets, folders, commands, Keychain, semantic memory). To propose a change:
            - Write one JSON file in "$\(environmentKey)/<short-name>.json" (writable in sandbox). Format: \(format). Omit unused fields; one file may cover several projects. `reason` max \(SettingsProposalReview.maximumText) chars.
            \(author)
            - Sets: \(presets).
            - `memoryScope` (`isolated`, `personal`, `shared:<name>`, `off`) groups cross-project chat search; `semanticMemory` toggles it app-wide. Propose only on user request.
            \(folderBoundaryRule())\(shellRules)
            - Tell the user the proposal awaits their decision; only propose what the task needs (unsandboxed commands access the whole Mac). Continue independent work until the app delivers the decision.
            """
    }
    /// Under the external boundary a trusted command stays inside (PERMISSIONS.md, section 1); shared with the Claude
    /// boundary instructions.
    /// How git works under the external boundary: the Keychain only for push, fetch and ls-remote.
    public static func gitBoundaryRule() -> String {
        "- Git under boundary: only `git push`, `git fetch` and `git ls-remote` get Keychain credentials (https, `github.com` only). Use `git fetch` + merge/rebase instead of `git pull`. For private repos use `git init`, `git remote add origin <https>`, `git fetch`, `git checkout <branch>`; `git clone` has no credentials."
    }
    public static func folderBoundaryRule() -> String {
        "- Saved and running folder grants can differ. Missing paths are omitted and refresh on the next message after creation. Never re-request, request the parent, or work around a refusal; report path and error and continue. Subagents refresh with the parent. Never replay uncertain actions."
    }

    public static func boundaryCommandRule() -> String {
        "- Under `SWITCHBOARD_EXTERNAL_SANDBOX=1`, `addCommands` does not take a command outside. Request `addKeychainItems` for Keychain items and `addPresets` for mediated credentials (`docker` for Docker daemon); never a trusted command. Credential folders (`~/.docker`, `~/.ssh`, `~/.aws`, `~/.kube`) stay closed."
    }
    /// How a project script reads a granted Keychain item under the external boundary, and the one request when it is missing.
    public static func keychainItemRule() -> String {
        "- Under boundary, `security` reads only listed Keychain items via `security find-generic-password -s <service> [-a <account>] -w` (by name, not `/usr/bin/security`). On \"command policy denied security\", propose exact `addKeychainItems` (no wildcards). Never print the secret."
    }
    private static func date(_ file: URL) -> Date? { try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate }
}
