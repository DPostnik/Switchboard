import CryptoKit
import Foundation
import AgentContract
import Security
import ImageIO

/// Installer handoff in the app's own container. Consume once; never bundle credentials.
public struct RemoteSetup: Codable, Sendable {
    public var url: String
    public var key: String
    public var email: String
    public var password: String
    public static func consume(_ file: URL) throws -> RemoteSetup? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = try Data(contentsOf: file)
        guard data.count <= 16_384 else { throw RemoteFailure.configuration }
        let setup = try JSONDecoder().decode(Self.self, from: data)
        // Validate configuration only; importing a handoff must not read an existing session.
        _ = try RemoteAPI(url: setup.url, key: setup.key, storage: .init(read: { _ in nil }, write: { _, _ in }))
        guard !setup.email.isEmpty, !setup.password.isEmpty else { throw RemoteFailure.configuration }
        try FileManager.default.removeItem(at: file)
        return setup
    }
}

/// Version 1 is shared verbatim with the native iOS target. No engine credentials cross this boundary.
public enum RemoteAccessMode: String, Codable, CaseIterable, Sendable {
    case standard, fullAccess
    public var title: String {
        self == .fullAccess ? L10n.text("Полный доступ", "Full access") : L10n.text("С подтверждениями", "Ask for approval")
    }
}
public struct RemoteModelOption: Codable, Identifiable, Sendable, Equatable {
    public static let codexAgent = "codex", claudeAgent = "claude", antigravityAgent = "antigravity"
    public static let knownAgents: Set<String> = [codexAgent, claudeAgent, antigravityAgent]
    public var id: String
    public var name: String
    /// Engine that runs the model; nil means Codex (older hosts). Kept a string so a future agent never breaks snapshot decoding.
    public var agent: String?
    /// Supported reasoning effort levels for this model; nil/empty when the model has no selectable reasoning effort.
    public var efforts: [String]?
    /// Default reasoning effort for this model when none is chosen explicitly.
    public var defaultEffort: String?
    public init(id: String, name: String, agent: String? = nil, efforts: [String]? = nil, defaultEffort: String? = nil) {
        self.id = id; self.name = name; self.agent = agent; self.efforts = efforts; self.defaultEffort = defaultEffort
    }
    public var agentTitle: String { Self.agentTitle(agent) }
    public static func agentTitle(_ agent: String?) -> String {
        switch agent {
        case claudeAgent: "Claude"
        case antigravityAgent: "Antigravity"
        default: "Codex"
        }
    }
}
public struct RemoteChatOptions: Codable, Sendable, Equatable {
    public static let addOnLimit = 8
    public var model: String
    /// Reasoning effort level (e.g. "low", "medium", "high"); nil keeps the model or project default (or leaves it unchanged in `configure`).
    public var effort: String?
    /// nil inherits the project's interactive default without changing it.
    public var access: RemoteAccessMode?
    /// Role id (v2 phones); wins over `access`. One of the roles the Mac lists in `RemoteChatSettings.roles`.
    /// Sending it needs the interactions schema (`RemoteAPI.checkInteractionSchema`).
    public var role: String?
    /// Role add-on ids (`RemoteAddOnOption.id`). In a chat's published settings: the add-ons the chat runs with now.
    /// In a `configure` change, nil leaves the chat's add-ons unchanged (older phones never send it); in `create`, nil follows
    /// the project's add-ons. Sending it needs the interactions schema.
    public var addOns: [String]?
    public init(model: String, access: RemoteAccessMode? = nil, role: String? = nil, addOns: [String]? = nil, effort: String? = nil) {
        self.model = model; self.effort = effort; self.access = access; self.role = role; self.addOns = addOns
    }
    public func validate() throws {
        guard !model.isEmpty, model.utf8.count <= 200 else { throw RemoteFailure.invalidCommand }
        if let effort { guard !effort.isEmpty, effort.utf8.count <= 64 else { throw RemoteFailure.invalidCommand } }
        if let role { guard !role.isEmpty, role.utf8.count <= 200 else { throw RemoteFailure.invalidCommand } }
        if let addOns {
            guard addOns.count <= Self.addOnLimit, Set(addOns).count == addOns.count,
                  addOns.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 64 }) else { throw RemoteFailure.invalidCommand }
        }
    }
    /// The stale check of a settings change: `self` is what the phone saw. A phone that did not send add-ons or effort
    /// (older builds) is compared without them; add-ons compare as a set.
    public func matches(current: RemoteChatOptions) -> Bool {
        guard model == current.model, access == current.access, role == current.role else { return false }
        if let effort, effort != current.effort { return false }
        guard let addOns else { return true }
        return Set(addOns) == Set(current.addOns ?? [])
    }
    /// Uses fields that only the interactions schema accepts in the cloud queue.
    var needsInteractionSchema: Bool { role != nil || addOns != nil }
}
public struct RemoteChatSettings: Codable, Sendable, Equatable {
    public var options: RemoteChatOptions
    public var projectAccess: RemoteAccessMode
    public var canEdit: Bool
    /// Additive for v2 phones: the project's default role and the roles the phone may pick (never above it).
    public var projectRole: String?
    public var roles: [RemoteRoleOption]?
    /// Only in the cloud copy (`RemoteSnapshot.sharingCatalogs`): `roles` is left out and equals the list in the first project's settings.
    public var sharesRoles: Bool?
    /// Add-ons the phone may turn on or off here: those within the project's default plus the ones already on.
    /// Absent on older hosts (no add-on choice). `options.addOns` holds the current ones.
    public var addOns: [RemoteAddOnOption]?
    /// The project's default add-ons for new chats.
    public var projectAddOns: [String]?
    public init(options: RemoteChatOptions, projectAccess: RemoteAccessMode, canEdit: Bool, projectRole: String? = nil, roles: [RemoteRoleOption]? = nil,
                addOns: [RemoteAddOnOption]? = nil, projectAddOns: [String]? = nil) {
        self.options = options; self.projectAccess = projectAccess; self.canEdit = canEdit; self.projectRole = projectRole; self.roles = roles
        self.addOns = addOns; self.projectAddOns = projectAddOns
    }
}
public struct RemoteRoleOption: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}
/// A role add-on ("Mail and connectors", "My Chrome"): widens a chat's role without switching it.
public struct RemoteAddOnOption: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var summary: String?
    /// SF Symbol the desktop role chip shows for it.
    public var symbol: String?
    public init(id: String, name: String, summary: String? = nil, symbol: String? = nil) {
        self.id = id; self.name = name; self.summary = summary; self.symbol = symbol
    }
}
/// One add-on toggle of the phone's role picker.
public struct RemoteAddOnChoice: Sendable, Equatable, Identifiable {
    public var option: RemoteAddOnOption
    public var isOn: Bool
    /// The phone may turn it on; turning an add-on off is always allowed.
    public var canTurnOn: Bool
    /// On at the Mac but not granted by the project default: once it is off there, only the Mac can turn it on again.
    public var outsideDefault: Bool
    public var id: String { option.id }
    public init(option: RemoteAddOnOption, isOn: Bool, canTurnOn: Bool, outsideDefault: Bool) {
        self.option = option; self.isOn = isOn; self.canTurnOn = canTurnOn; self.outsideDefault = outsideDefault
    }
}
extension RemoteChatSettings {
    /// The phone's add-on rule, from what the host published: `addOns` lists the selectable ones, `options.addOns` the ones on
    /// at the Mac now. A phone may turn on only add-ons the project default grants (`granted`: the project's published
    /// `addOns`; nil when these settings are the project's own, which list only granted ones) or the ones on now,
    /// and may always turn off the ones that are on. `selected` is the edited choice.
    public func addOnChoices(selected: [String], granted: [String]? = nil) -> [RemoteAddOnChoice] {
        let current = Set(options.addOns ?? [])
        let listed = addOns ?? []
        let unlisted = selected.filter { id in !listed.contains { $0.id == id } }.map { RemoteAddOnOption(id: $0, name: $0) }
        return (listed + unlisted).map { option in
            let isGranted = listed.contains(option) && (granted?.contains(option.id) ?? true)
            return RemoteAddOnChoice(option: option, isOn: selected.contains(option.id), canTurnOn: isGranted || current.contains(option.id),
                                     outsideDefault: !isGranted && current.contains(option.id))
        }
    }
    /// `selected` with one add-on switched, in the published order. Turning on an add-on the rule refuses changes nothing.
    public func addOns(_ selected: [String], setting id: String, on: Bool, granted: [String]? = nil) -> [String] {
        let choices = addOnChoices(selected: selected, granted: granted)
        if on, choices.first(where: { $0.id == id })?.canTurnOn != true { return selected }
        let next = on ? Set(selected).union([id]) : Set(selected).subtracting([id])
        return choices.map(\.id).filter(next.contains)
    }
}
public struct RemoteSettingsChange: Codable, Sendable, Equatable {
    public var options: RemoteChatOptions
    public var expected: RemoteChatOptions?
    public var expectedProjectAccess: RemoteAccessMode?
    public init(options: RemoteChatOptions, expected: RemoteChatOptions? = nil, expectedProjectAccess: RemoteAccessMode? = nil) {
        self.options = options; self.expected = expected; self.expectedProjectAccess = expectedProjectAccess
    }
}
/// An unresolved important message from a scheduled run (`AttentionItem`), published inside its shared `RemoteProject`.
public struct RemoteAttentionItem: Codable, Identifiable, Sendable, Equatable {
    public static let projectLimit = 50
    public static let textLimit = 500
    public static let detailLimit = 500
    public static let jobNameLimit = 200
    /// `AttentionItem.id` (lowercase UUID string).
    public var id: String
    /// `AttentionItem.Kind` raw value (`blocker`, `runProblem`, `quotaWait`); kept a string so a future kind never breaks decoding.
    public var kind: String
    public var jobName: String
    public var text: String
    public var detail: String?
    /// Related chat ID, when the run created or used one.
    public var threadID: String?
    /// True when the related chat exists in this project and can be restored to the web client.
    public var canRestoreChat: Bool?
    /// ISO 8601 timestamps.
    public var created: String
    public var lastSeen: String
    public var occurrences: Int
    public init(id: String, kind: String, jobName: String, text: String, detail: String? = nil,
                threadID: String? = nil, canRestoreChat: Bool? = nil,
                created: String, lastSeen: String, occurrences: Int = 1) {
        self.id = id; self.kind = kind
        self.jobName = String(jobName.prefix(Self.jobNameLimit))
        self.text = String(text.prefix(Self.textLimit))
        self.detail = detail.map { String($0.prefix(Self.detailLimit)) }
        self.threadID = threadID; self.canRestoreChat = canRestoreChat
        self.created = created; self.lastSeen = lastSeen; self.occurrences = max(1, occurrences)
    }
}
public struct RemoteProject: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var name: String
    /// Absent on older hosts. Creation is an initial send to a reserved app conversation ID.
    public var canCreateChat: Bool?
    /// Codex models for existing Codex chats' settings.
    public var models: [RemoteModelOption]?
    /// Models a new chat can start with, from every ready agent; the chosen model selects the agent. Absent on older hosts: use `models`.
    public var newChatModels: [RemoteModelOption]?
    /// Only in the cloud copy (`RemoteSnapshot.sharingCatalogs`): `models` and `newChatModels` are left out and equal those of the first project.
    public var sharesModels: Bool?
    public var settings: RemoteChatSettings?
    /// 1: audio and images; 2: any file up to 128 MB. Absent on older hosts and when the cloud schema has no attachments table.
    public var attachmentVersion: Int?
    /// The Mac can start an archive search (`RemoteCommand.search`). Web client only; absent on older hosts.
    public var canSearchChats: Bool?
    /// The cloud schema and the Mac carry web chats (`remote_web_version`). Absent on older hosts.
    public var canUseWeb: Bool?
    /// Open important messages (`AttentionItem`) belonging to this project; nil when none or on older hosts.
    public var attention: [RemoteAttentionItem]?
    /// True when this project uses `scripts/verify-project.py` and supports per-chat / handoff-plan verify-build toggling.
    public var supportsVerifyBuild: Bool?
    /// True when the project is hidden in the Mac sidebar: the web lists it in a separate section. Absent otherwise.
    public var hidden: Bool?
    /// The Switchboard build running on the Mac, the same for every project: `patch_remote_snapshot` carries only
    /// projects and chats. Absent on older hosts.
    public var appVersion: RemoteAppVersion?
    /// What waits for the user besides chats, `attention` and `overview.cards`; nil when nothing or on older hosts.
    public var waiting: [RemoteWaitingItem]?
    /// The latest events of the Mac's autonomy, resolved ones too; nil when none or on older hosts.
    public var autonomyEvents: [RemoteAutonomyEvent]?
    /// Rollout-safe auto-ready `light` items (queued, running or finished) with 1-click Cancel; nil when empty or on older hosts.
    public var autoReadyItems: [RemoteAutoReadyItem]?
    /// Decisions, finished branches and runs of the backlog autonomy; nil when empty or on older hosts.
    public var backlogCards: [RemoteBacklogCard]?
    /// How many cards did not fit into `backlogCards`; nil when all did.
    public var backlogCardsOmitted: Int?
    /// @deprecated Superseded by `assistantBriefing` (`assistant_briefing_v1`).
    /// shortcut: legacy `backlogItems` dual-publish kept for one release cycle until `assistant_briefing_v1` is deployed on `origin/main` and verified for cached Web clients.
    public var backlogItems: [RemoteBacklogItem]?
    /// @deprecated Superseded by `assistantBriefing` (`assistant_briefing_v1`); how many open backlog items did not fit into `backlogItems`.
    public var backlogItemsOmitted: Int?
    /// Counts of the open backlog items; nil when there are none or on older hosts.
    public var backlogSummary: RemoteBacklogSummary?
    /// `RemoteSnapshot.remoteCapabilities` in order, on the first shared project only: `patch_remote_snapshot` carries only
    /// projects and chats. Absent on older hosts.
    public var remoteCapabilities: [String]?
    /// The Overview module of a visible project that has it on. The host publishes it only to a cloud schema with
    /// `remote_overview_version`, so its presence also means that the Mac accepts `RemoteCommand.controlKind`.
    public var overview: RemoteOverview?
    /// The Overview coordinator starts its chat in this project, and the web may start a new conversation with it
    /// (`RemoteControl.startCoordinator`). Absent when it cannot, and on older hosts.
    public var canStartCoordinator: Bool?
    /// Account usage limits of every installed provider on the Mac, carried on the first shared project so
    /// `patch_remote_snapshot` syncs it once per snapshot. Absent on older hosts.
    public var accountLimits: RemoteAccountLimits?
    /// Database backups of the Mac, carried on the first shared project like `accountLimits`. Absent on older hosts and
    /// until the Mac has read their state.
    public var backupStatus: RemoteBackupStatus?
    /// The project's verification train, a broken base branch or a recent rollback; nil when idle or on older hosts.
    public var verificationTrain: RemoteVerificationTrain?
    /// Roles that a ready agent refuses in this project: agent tag -> role ID -> missing `AgentRoleRequirement` raw values.
    /// Nil when every pair works or on older hosts.
    public var roleRefusals: [String: [String: [String]]]?
    /// Nil outside a git repository, while the Mac does not track the folder (a hidden project) and on older hosts.
    public var git: RemoteGitStatus?
    /// True when the project's folder is gone; nil otherwise.
    public var folderMissing: Bool?
    /// Chats that `RemoteProjectChatsPage` lists for the project; the snapshot can carry fewer. Nil on older hosts.
    public var chatCount: Int?
    /// Unfinished handoff plans, each on the project its current step works in, without step prompts and countdown; at most
    /// `RemoteHandoffPlan.snapshotLimit` in all projects together. Nil when none or on older hosts.
    public var activePlans: [RemoteHandoffPlan]?
    /// What the user settled within the last hour, the newest first; at most `RemoteRecentDoneItem.snapshotLimit` in all
    /// projects together. Entries of no known project are on the first one. Nil when none or on older hosts.
    public var recentDone: [RemoteRecentDoneItem]?
    /// The Mac summarizes the progress of running turns on its own; on the first shared project like `accountLimits`, and
    /// changed with `RemoteControl.setTurnProgressAutoSummary`. Nil on older hosts.
    public var turnProgressAutoSummary: Bool?
    /// The error and warning the Mac's window shows now, on the first shared project; nil when none or on older hosts.
    public var hostNotices: RemoteHostNotices?
    /// Whether the Mac can run routines now, on the first shared project. Nil on older hosts.
    public var scheduler: RemoteSchedulerState?
    /// Every routine of the project, at most `RemoteRoutine.projectLimit`. Nil on older hosts, which publish only `overview.routines`.
    public var routines: [RemoteRoutine]?
    /// Repeated crashes of a macOS service, on the first shared project; nil when none, after the web dismissed it, or on older hosts.
    public var hostHealthAlert: RemoteHostHealthAlert?
    /// The release pool, on the project this app is built from; nil when it is idle and empty, or on older hosts.
    public var readyPool: RemoteReadyPoolSummary?
    /// IDs of the access sets that are on in the project. Nil on older hosts.
    public var accessPresets: [String]?
    /// The project's SSH targets as `user@host[:port]`, read-only and without the key file name. Nil when none or on older hosts.
    public var sshTargets: [String]?
    /// Roles the project can take with `RemoteControl.narrowProjectAccess`; any other one needs `DirectDangerousAction.widenProjectRole`.
    /// Nil on older hosts.
    public var narrowerProjectRoles: [String]?
    /// Every access set this Mac knows, on the first shared project. Nil on older hosts.
    public var accessPresetCatalog: [RemoteAccessPresetOption]?
    /// The coordinator's autonomy and the Watchdog, on the first shared project. Nil on older hosts.
    public var autonomy: RemoteAutonomyState?
    /// `ProjectAutonomyMode` raw value. `RemoteControl.setProjectAutonomyMode` lowers it, `DirectDangerousAction.raiseProjectAutonomyMode`
    /// raises it. Nil on older hosts.
    public var autonomyMode: String?
    /// On the project of `canStartCoordinator`: the tag of the coordinator's agent, the agents it can have, and whether
    /// `RemoteControl.setCoordinatorAgent` would work now. Nil elsewhere and on older hosts.
    public var coordinatorAgent: String?
    public var coordinatorAgents: [String]?
    public var canChangeCoordinatorAgent: Bool?
    /// The app-wide settings, read-only, on the first shared project. Nil on older hosts.
    public var appSettings: RemoteAppSettingsSummary?
    /// The project's settings that have no field of their own above, read-only. Nil on older hosts.
    public var projectSettings: RemoteProjectSettingsSummary?
    /// The briefing about the shared projects and the state of the assistant, on the first shared project. Nil on older hosts.
    public var assistantBriefing: RemoteAssistantBriefing?
    public var assistantStatus: RemoteAssistantStatus?
    /// Backlog workers of the project run without network. `RemoteControl.setOfflineBacklogWorker` turns it on,
    /// `DirectDangerousAction.setOfflineBacklogWorker` off. Nil on older hosts.
    public var allowOfflineBacklogWorker: Bool?
    /// `ProjectDeliveryBoundary` raw value. `RemoteControl.setProjectDeliveryBoundary` narrows it to `client`,
    /// `DirectDangerousAction.setProjectDeliveryBoundary` widens it to `own`. Nil on older hosts.
    public var deliveryBoundary: String?
    public init(id: String, name: String, canCreateChat: Bool? = nil) {
        self.id = id; self.name = name; self.canCreateChat = canCreateChat
    }
}
public struct RemoteCodingWorkerSettingsSummary: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var model: String
    public var effort: String
    public var maxTurns: Int
    public var timeoutSeconds: Int
    public init(_ settings: CodingWorkerSettings) {
        enabled = settings.enabled; model = settings.model; effort = settings.effort
        maxTurns = settings.maxTurns; timeoutSeconds = settings.timeoutSeconds
    }
}
public struct RemoteVisualTaskRoutingSummary: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var model: String
    public init(enabled: Bool, model: String) { self.enabled = enabled; self.model = model }
}
public struct RemoteAutoArchiveSummary: Codable, Sendable, Equatable {
    public var enabled: Bool
    public var timeoutMinutes: Int
    public init(enabled: Bool, timeoutMinutes: Int) { self.enabled = enabled; self.timeoutMinutes = timeoutMinutes }
}
public struct RemoteFolderSummary: Codable, Sendable, Equatable {
    public var path: String
    public var writable: Bool
    public init(path: String, writable: Bool) { self.path = path; self.writable = writable }
}
/// The app-wide settings without host-only secrets.
public struct RemoteAppSettingsSummary: Codable, Sendable, Equatable {
    public var codingWorker: RemoteCodingWorkerSettingsSummary
    public var visualTaskRouting: RemoteVisualTaskRoutingSummary
    public var semanticMemory: Bool
    public var turnProgressAutoSummary: Bool
    /// `AutonomySelfHealingMode` raw value.
    public var autonomySelfHealing: String
    public var sharedRootsCount: Int
    /// Only on the direct connection: host paths never go to the cloud.
    public var sharedRoots: [RemoteFolderSummary]?
    public var backlogHubConfigured: Bool
    /// Only on the direct connection, like `sharedRoots`.
    public var backlogHubPath: String?
    /// Relative to the hub, like `backlogHubInbox`.
    public var backlogHubFile: String?
    public var backlogHubInbox: String?
    public var autoArchive: RemoteAutoArchiveSummary
    public init(codingWorker: RemoteCodingWorkerSettingsSummary, visualTaskRouting: RemoteVisualTaskRoutingSummary, semanticMemory: Bool,
                turnProgressAutoSummary: Bool, autonomySelfHealing: String, sharedRootsCount: Int, sharedRoots: [RemoteFolderSummary]? = nil,
                backlogHubConfigured: Bool, backlogHubPath: String? = nil, backlogHubFile: String? = nil, backlogHubInbox: String? = nil,
                autoArchive: RemoteAutoArchiveSummary) {
        self.codingWorker = codingWorker; self.visualTaskRouting = visualTaskRouting; self.semanticMemory = semanticMemory
        self.turnProgressAutoSummary = turnProgressAutoSummary; self.autonomySelfHealing = autonomySelfHealing
        self.sharedRootsCount = sharedRootsCount; self.sharedRoots = sharedRoots
        self.backlogHubConfigured = backlogHubConfigured; self.backlogHubPath = backlogHubPath
        self.backlogHubFile = backlogHubFile; self.backlogHubInbox = backlogHubInbox; self.autoArchive = autoArchive
    }
}
public struct RemoteModelChoiceSummary: Codable, Sendable, Equatable {
    public var model: String?
    public var effort: String?
    public init(model: String? = nil, effort: String? = nil) { self.model = model; self.effort = effort }
}
public struct RemoteCodingWorkerOverrideSummary: Codable, Sendable, Equatable {
    public var enabled: Bool?
    public var model: String?
    public var effort: String?
    public init(enabled: Bool? = nil, model: String? = nil, effort: String? = nil) { self.enabled = enabled; self.model = model; self.effort = effort }
}
/// The name of a Keychain item, never its secret.
public struct RemoteKeychainItemSummary: Codable, Sendable, Equatable {
    public var service: String
    public var account: String?
    public init(service: String, account: String? = nil) { self.service = service; self.account = account }
}
/// A project's settings without host-only secrets. Lists and texts are nil when empty.
public struct RemoteProjectSettingsSummary: Codable, Sendable, Equatable {
    public static let commandLimit = 1_000
    /// By agent ID.
    public var chatModels: [String: RemoteModelChoiceSummary]?
    /// Nil when the project follows the app.
    public var codingWorker: RemoteCodingWorkerOverrideSummary?
    public var jobRole: String
    public var commandSandbox: Bool
    public var sandboxCommands: [String]?
    public var developmentEnvFiles: Bool
    /// `isolated`, `personal`, `off` or `shared:<slug>`.
    public var memoryScope: String
    public var allowedDomains: [String]?
    public var cookieSites: [String]?
    public var keychainItems: [RemoteKeychainItemSummary]?
    /// Names of the approved servers, never their definitions.
    public var mcpServers: [String]?
    public var autonomyVerifyCommand: String?
    public var autonomyPrepareCommand: String?
    public var autonomyHotspots: [String]?
    public var autonomyProtectedPaths: [String]?
    public var extraRootsCount: Int
    public init(project: Project, catalog: AgentRoleCatalog) {
        func list<T>(_ values: [T]) -> [T]? { values.isEmpty ? nil : values }
        func command(_ text: String?) -> String? {
            guard let text, !text.isEmpty else { return nil }
            return String(CodingWorkerRedaction.redact(text).prefix(Self.commandLimit))
        }
        let models = (project.chatModels ?? [:]).filter { !$0.value.isEmpty }.mapValues { RemoteModelChoiceSummary(model: $0.model, effort: $0.effort) }
        chatModels = models.isEmpty ? nil : models
        codingWorker = project.codingWorker.flatMap { $0.isEmpty ? nil : .init(enabled: $0.enabled, model: $0.model, effort: $0.effort) }
        jobRole = project.jobRole(catalog).id
        commandSandbox = project.usesCommandSandbox
        sandboxCommands = list((project.sandboxCommands ?? []).compactMap(command))
        developmentEnvFiles = project.developmentEnvFiles != false
        memoryScope = switch project.resolvedMemoryScope {
        case .isolated: "isolated"
        case .personal: "personal"
        case .off: "off"
        case .shared(let slug): "shared:" + slug
        }
        allowedDomains = list(AllowedDomainRule.usable(project.allowedDomains ?? []))
        cookieSites = list(project.cookieSites ?? [])
        keychainItems = list(KeychainItemRule.usable(project.keychainItems ?? []).map { RemoteKeychainItemSummary(service: $0.service, account: $0.account) })
        mcpServers = list((project.mcpServers ?? [:]).keys.sorted())
        autonomyVerifyCommand = command(project.autonomyVerifyCommand)
        autonomyPrepareCommand = command(project.autonomyVerifyPrepareCommand)
        autonomyHotspots = list(project.autonomyHotspots ?? [])
        autonomyProtectedPaths = list(project.autonomyProtectedPaths ?? [])
        extraRootsCount = (project.extraRoots ?? []).count
    }
}
public struct RemoteAccessPresetOption: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var name: String
    public init(id: String, name: String) { self.id = id; self.name = name }
}
/// The switch of the coordinator's autonomy, what holds it back, and the Watchdog.
public struct RemoteAutonomyState: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// Why autonomy does less than usual now, in the language of the Mac; nil when nothing holds it.
    public var pauseReason: String?
    /// The same by language code, `ru` and `en`.
    public var pauseReasons: [String: String]?
    /// Repeated failures stopped autonomous work; `DirectDangerousAction.clearAutonomyPause` resets it.
    public var breakerOpen: Bool
    /// True when the saved state of the breaker is damaged; nil otherwise.
    public var breakerCorrupt: Bool?
    /// `not_installed`, `current` or `changed`.
    public var watchdogStatus: String
    /// `DirectDangerousAction.installWatchdog` has something to install.
    public var watchdogCanInstall: Bool
    /// Why the last installation failed.
    public var watchdogError: String?
    /// The active chat that already has the current finished and stuck tasks, by scope: `RemoteControl.allProjectsScope` or a project ID.
    public var triageChats: [String: String]?
    public init(enabled: Bool, pauseReason: String? = nil, pauseReasons: [String: String]? = nil, breakerOpen: Bool = false, breakerCorrupt: Bool? = nil,
                watchdogStatus: String, watchdogCanInstall: Bool, watchdogError: String? = nil, triageChats: [String: String]? = nil) {
        self.enabled = enabled; self.pauseReason = pauseReason; self.pauseReasons = pauseReasons
        self.breakerOpen = breakerOpen; self.breakerCorrupt = breakerCorrupt
        self.watchdogStatus = watchdogStatus; self.watchdogCanInstall = watchdogCanInstall; self.watchdogError = watchdogError
        self.triageChats = triageChats
    }
}
/// `AssistantBriefing` with dates as text, so the cloud and the direct connection carry the same JSON.
public struct RemoteAssistantBriefing: Codable, Equatable, Sendable {
    public var generatedAt: String
    public var windowDays: Int
    public var shipped: [RemoteAssistantBriefingShippedItem]
    public var decisionsMade: [RemoteAssistantBriefingDecisionItem]
    public var fixedInBackground: [RemoteAssistantBriefingFixedItem]
    /// The most urgent first.
    public var trulyNeedsYou: [RemoteAssistantBriefingNeedsYouItem]
    public var shadowReviewItems: [RemoteAssistantBriefingDecisionItem]
    public var needsYouCount: Int
    /// By project ID; a matter of no project is only in `needsYouCount`.
    public var needsYouByProject: [String: Int]

    public init(_ briefing: AssistantBriefing, formatDate: (Date) -> String) {
        generatedAt = formatDate(briefing.generatedAt); windowDays = briefing.windowDays
        shipped = briefing.shipped.map { .init($0, formatDate: formatDate) }
        decisionsMade = briefing.decisionsMade.map { .init($0, formatDate: formatDate) }
        fixedInBackground = briefing.fixedInBackground.map { .init($0, formatDate: formatDate) }
        trulyNeedsYou = briefing.trulyNeedsYou.map { .init($0, formatDate: formatDate) }
        shadowReviewItems = briefing.shadowReviewItems.map { .init($0, formatDate: formatDate) }
        needsYouCount = briefing.needsYouCount; needsYouByProject = briefing.needsYouByProject
    }

    /// The same briefing built again stays equal, so `RemoteSnapshotPatch` can leave out an unchanged project list. An item without a date of its
    /// own carries the date of the briefing; it keeps the one it had first.
    public func keepingDates(of previous: RemoteAssistantBriefing?) -> RemoteAssistantBriefing {
        guard let previous else { return self }
        var result = self
        let known = Dictionary(previous.trulyNeedsYou.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in result.trulyNeedsYou.indices {
            guard let old = known[result.trulyNeedsYou[index].id] else { continue }
            if result.trulyNeedsYou[index].createdAt == generatedAt { result.trulyNeedsYou[index].createdAt = old.createdAt }
            if result.trulyNeedsYou[index].updatedAt == generatedAt { result.trulyNeedsYou[index].updatedAt = old.updatedAt }
        }
        result.generatedAt = previous.generatedAt
        if result != previous { result.generatedAt = generatedAt }
        return result
    }
}
public struct RemoteAssistantBriefingShippedItem: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var episodeKey: String
    /// `AssistantBriefingShippedItem.SourceKind` raw value.
    public var sourceKind: String
    public var projectID: String
    public var projectName: String
    public var title: String
    public var summary: String
    public var detail: String?
    public var chatID: String?
    public var planID: String?
    public var itemKey: String?
    public var shippedSHA: String?
    public var timestamp: String
    public var recapBullets: [String]?
    /// A snapshot also goes to the cloud, so it names the video only. The file itself is served over the Direct connection.
    public var hasVideoGuide: Bool?
    public var videoGuideID: String?

    public init(_ item: AssistantBriefingShippedItem, formatDate: (Date) -> String) {
        id = item.id; episodeKey = item.episodeKey; sourceKind = item.sourceKind.rawValue; projectID = item.projectID; projectName = item.projectName
        title = item.title; summary = item.summary; detail = item.detail; chatID = item.chatID; planID = item.planID; itemKey = item.itemKey
        shippedSHA = item.shippedSHA; timestamp = formatDate(item.timestamp)
        recapBullets = item.recapBullets; hasVideoGuide = item.hasVideoGuide; videoGuideID = item.videoGuideID
    }
}
public struct RemoteAssistantBriefingDecisionItem: Codable, Identifiable, Equatable, Sendable {
    /// The ID of the decision, or `groomer:<item key>`.
    public var id: String
    public var decisionID: String?
    public var episodeKey: String
    /// `AssistantBriefingDecisionItem.SourceKind` raw value.
    public var sourceKind: String
    public var projectID: String
    public var projectName: String
    public var action: String
    public var title: String
    public var rationale: String?
    public var itemKey: String?
    public var chatID: String?
    public var shippedSHA: String?
    public var userFeedback: String?
    public var overrideReason: String?
    public var outcomeStatus: String?
    public var redoState: String?
    public var canRedo: Bool
    /// True: `DirectDangerousAction.assistantRedoDecision`; false: `RemoteControl.assistantRedoDecision`.
    public var redoRequiresDirect: Bool
    public var redoDigest: String?
    public var timestamp: String

    public init(_ item: AssistantBriefingDecisionItem, formatDate: (Date) -> String) {
        id = item.id; decisionID = item.decisionID?.uuidString; episodeKey = item.episodeKey; sourceKind = item.sourceKind.rawValue
        projectID = item.projectID; projectName = item.projectName; action = item.action; title = item.title; rationale = item.rationale
        itemKey = item.itemKey; chatID = item.chatID; shippedSHA = item.shippedSHA; userFeedback = item.userFeedback; overrideReason = item.overrideReason
        outcomeStatus = item.outcomeStatus; redoState = item.redoState; canRedo = item.canRedo; redoRequiresDirect = item.redoRequiresDirect
        redoDigest = item.redoDigest; timestamp = formatDate(item.timestamp)
    }
}
public struct RemoteAssistantBriefingFixedItem: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var episodeKey: String
    /// `AssistantBriefingFixedItem.SourceKind` raw value.
    public var sourceKind: String
    public var projectID: String
    public var projectName: String
    public var title: String
    public var detail: String?
    public var chatID: String?
    public var timestamp: String

    public init(_ item: AssistantBriefingFixedItem, formatDate: (Date) -> String) {
        id = item.id; episodeKey = item.episodeKey; sourceKind = item.sourceKind.rawValue; projectID = item.projectID; projectName = item.projectName
        title = item.title; detail = item.detail; chatID = item.chatID; timestamp = formatDate(item.timestamp)
    }
}
public struct RemoteAssistantPlanStep: Codable, Equatable, Sendable {
    public var title: String
    public var instructions: String
    public var files: [String]
    public init(_ step: AssistantPlanStep) { title = step.title; instructions = step.instructions; files = step.files }
}
public struct RemoteAssistantBriefingNeedsYouItem: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var dedupKey: String
    /// 0 is the most urgent.
    public var priority: Int
    /// `AssistantNeedsYouKind` raw value.
    public var kind: String
    /// Nil for a matter of the whole app.
    public var projectID: String?
    public var projectName: String?
    public var title: String
    public var summary: String
    public var detail: String?
    public var createdAt: String
    public var updatedAt: String
    public var episodeKey: String?
    public var chatID: String?
    public var itemKey: String?
    public var runID: String?
    public var releaseID: String?
    public var planID: String?
    public var trainID: String?
    public var cardID: String?
    public var digest: String?
    public var confirmDigest: String?
    public var planSteps: [RemoteAssistantPlanStep]?
    public var files: [String]?
    public var workerRoleID: String?
    public var canDirectApprove: Bool
    public var actions: [String]

    public init(_ item: AssistantBriefingNeedsYouItem, formatDate: (Date) -> String) {
        id = item.id; dedupKey = item.dedupKey; priority = item.priority; kind = item.kind.rawValue; projectID = item.projectID; projectName = item.projectName
        title = item.title; summary = item.summary; detail = item.detail; createdAt = formatDate(item.createdAt); updatedAt = formatDate(item.updatedAt)
        episodeKey = item.episodeKey; chatID = item.chatID; itemKey = item.itemKey; runID = item.runID; releaseID = item.releaseID; planID = item.planID
        trainID = item.trainID; cardID = item.cardID; digest = item.digest; confirmDigest = item.confirmDigest
        planSteps = item.planSteps?.map(RemoteAssistantPlanStep.init); files = item.files; workerRoleID = item.workerRoleID
        canDirectApprove = item.canDirectApprove; actions = item.actions
    }
}
public struct RemoteAssistantBudgetSummary: Codable, Equatable, Sendable {
    public var investigationsLastHour: Int
    public var investigationsPerHour: Int
    public var investigationsToday: Int
    public var investigationsPerDay: Int
    public var reversibleDecisionsToday: Int
    public var reversibleDecisionsPerDay: Int
    public var nonUrgentFixesToday: Int
    public var nonUrgentFixesPerDay: Int
    public var urgentFixesToday: Int
    public var urgentFixesPerDay: Int

    public init(_ budget: AssistantBudgetSummary) {
        investigationsLastHour = budget.investigationsLastHour; investigationsPerHour = budget.investigationsPerHour
        investigationsToday = budget.investigationsToday; investigationsPerDay = budget.investigationsPerDay
        reversibleDecisionsToday = budget.reversibleDecisionsToday; reversibleDecisionsPerDay = budget.reversibleDecisionsPerDay
        nonUrgentFixesToday = budget.nonUrgentFixesToday; nonUrgentFixesPerDay = budget.nonUrgentFixesPerDay
        urgentFixesToday = budget.urgentFixesToday; urgentFixesPerDay = budget.urgentFixesPerDay
    }
}
/// `AssistantStatus` with dates as text.
public struct RemoteAssistantStatus: Codable, Equatable, Sendable {
    /// `AssistantMode` raw value.
    public var mode: String
    public var enabledProjectIDs: [String]
    public var shadowStartedAt: String?
    public var shadowExpiresAt: String?
    public var shadowExtended: Bool
    public var shadowDaysRemaining: Int?
    public var liveEnabledAt: String?
    public var rampRaised: Bool
    public var shadowEvaluatedCount: Int
    public var shadowTotalCount: Int
    public var shadowRecommendedTarget: Int
    public var evalsPassed: Bool
    public var evalsPassedAt: String?
    /// `DirectAssistantModeTarget.earlyLive` would be accepted now.
    public var canEnableEarlyLive: Bool
    public var budget: RemoteAssistantBudgetSummary
    public var openRunsCount: Int
    public var waitingUserPlansCount: Int
    public var activeRedoCount: Int

    public init(_ status: AssistantStatus, formatDate: (Date) -> String) {
        mode = status.mode.rawValue; enabledProjectIDs = status.enabledProjectIDs
        shadowStartedAt = status.shadowStartedAt.map(formatDate); shadowExpiresAt = status.shadowExpiresAt.map(formatDate)
        shadowExtended = status.shadowExtended; shadowDaysRemaining = status.shadowDaysRemaining
        liveEnabledAt = status.liveEnabledAt.map(formatDate); rampRaised = status.rampRaised
        shadowEvaluatedCount = status.shadowEvaluatedCount; shadowTotalCount = status.shadowTotalCount; shadowRecommendedTarget = status.shadowRecommendedTarget
        evalsPassed = status.evalsPassed; evalsPassedAt = status.evalsPassedAt.map(formatDate); canEnableEarlyLive = status.canEnableEarlyLive
        budget = .init(status.budget); openRunsCount = status.openRunsCount
        waitingUserPlansCount = status.waitingUserPlansCount; activeRedoCount = status.activeRedoCount
    }
}
/// What the Mac's window reports outside the chats. `RemoteControl.dismissHostNotice` clears one of them.
public struct RemoteHostNotices: Codable, Sendable, Equatable {
    public static let textLimit = 500
    public var error: String?
    public var warning: String?
    /// Nil when there is nothing to show.
    public init?(error: String?, warning: String?) {
        self.error = Self.clip(error); self.warning = Self.clip(warning)
        if self.error == nil, self.warning == nil { return nil }
    }
    /// The published form of a notice, which a dismissal is compared with.
    public static func clip(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return String(CodingWorkerRedaction.redact(text).prefix(textLimit))
    }
}
/// Whether the Mac's scheduler works. Routine commands other than stopping an active run need `ready`.
public struct RemoteSchedulerState: Codable, Sendable, Equatable {
    public enum ErrorKind: String, Sendable {
        /// Another app instance owns the schedules.
        case lockBusy = "lock_busy"
        /// The schedules could not be read or written.
        case storage
        /// Switchboard is quitting.
        case stopping
        /// The schedules are not loaded yet.
        case starting
        public init(_ error: Error) { self = error is JobStoreLockBusy ? .lockBusy : .storage }
    }
    public var ready: Bool
    /// `ErrorKind` raw value; nil when ready. Clients must accept values they do not know.
    public var errorKind: String?
    /// The Mac's own text for `lock_busy` and `storage`.
    public var error: String?
    public init(ready: Bool, errorKind: ErrorKind? = nil, error: String? = nil) {
        self.ready = ready
        if !ready { self.errorKind = (errorKind ?? .starting).rawValue; self.error = RemoteHostNotices.clip(error) }
    }
}
/// One scheduled job in the snapshot. Its instructions and history come on demand (`RemoteRoutineDetail`).
public struct RemoteRoutine: Codable, Identifiable, Sendable, Equatable {
    public static let projectLimit = 200
    public static let nameLimit = 120
    /// `ManagedJob.id`.
    public var id: String
    public var name: String
    public var enabled: Bool
    /// It has no schedule and starts only by hand.
    public var manual: Bool?
    /// RRULE of a recurring job, or the ISO 8601 time of a one-time job.
    public var scheduleRule: String?
    public var scheduleOnce: String?
    public var timeZone: String
    /// ISO 8601; nil when it is paused or manual.
    public var next: String?
    /// The active, waiting or latest run: its `JobRunStatus`, when it ended or started, and its ID for `stop_job_run` and `check_job_quota`.
    public var status: String?
    public var at: String?
    public var runID: String?
    /// The chat of the latest run that still has one.
    public var chat: String?
    /// The Mac can bring `chat` back when the snapshot does not list it.
    public var canRestoreChat: Bool?
    /// `RoutineRunIndex.Blocker` case name: why it cannot start now.
    public var blocker: String?
    /// ISO 8601, for a run that waits for quota. The reset is nil when the Mac does not know it.
    public var quotaResetAt: String?
    public var quotaNextCheckAt: String?
    public var quotaChecking: Bool?
    public var keepsChatsFromAutoArchive: Bool?
    public init(job: ManagedJob, run: JobRun?, chat: String? = nil, canRestoreChat: Bool? = nil, blocker: String? = nil,
                quotaChecking: Bool = false, formatDate: (Date) -> String) {
        id = job.id.uuidString.lowercased(); name = String(job.name.prefix(Self.nameLimit)); enabled = job.enabled
        manual = job.isManual ? true : nil
        scheduleRule = job.schedule.once != nil || job.schedule.rule.isEmpty ? nil : job.schedule.rule
        scheduleOnce = job.schedule.once.map(formatDate); timeZone = job.schedule.timeZone
        next = job.isManual || !job.enabled ? nil : job.nextRun.map(formatDate)
        status = run?.status.rawValue; at = run.map { formatDate($0.finished ?? $0.started) }; runID = run?.id.uuidString.lowercased()
        self.chat = chat; self.canRestoreChat = canRestoreChat; self.blocker = blocker
        if run?.status == .waitingForQuota {
            quotaResetAt = run?.quotaWait?.resetAt.map(formatDate); quotaNextCheckAt = run?.quotaWait.map { formatDate($0.nextCheckAt) }
            if quotaChecking { self.quotaChecking = true }
        }
        if job.keepsChatsFromAutoArchive { keepsChatsFromAutoArchive = true }
    }
}
/// On-demand instructions, settings and run history of one routine (`kind: "routine_detail"`). It never goes to the cloud
/// database. Texts are redacted before they are cut: a cut secret no longer matches its pattern.
public struct RemoteRoutineDetail: Codable, Sendable, Equatable {
    /// The web client drops a longer live payload (`maxLiveJSONBytes`).
    public static let maxEncodedBytes = 48_000
    public static let promptBytes = 32 * 1024
    public static let outputBytes = 8 * 1024
    public static let runLimit = 50
    /// One run, or consecutive checks that found nothing new.
    public struct RunEntry: Codable, Identifiable, Sendable, Equatable {
        /// `JobRun.id`; for joined checks, of the newest one.
        public var id: String
        /// `JobRunStatus` raw value.
        public var status: String
        /// ISO 8601.
        public var started: String
        public var finished: String?
        /// How many checks the entry joins and when the oldest one started; nil for a run.
        public var skippedCount: Int?
        public var skippedSince: String?
        public var chat: String?
        public var canRestoreChat: Bool?
        public var output: String?
        public var outputTruncated: Bool?
        /// Later occurrences that joined this run's wait for quota.
        public var coalescedOccurrences: Int?
        public init(run: JobRun, chat: String? = nil, canRestoreChat: Bool? = nil, formatDate: (Date) -> String) {
            id = run.id.uuidString.lowercased(); status = run.status.rawValue
            started = formatDate(run.started); finished = run.finished.map(formatDate)
            self.chat = chat; self.canRestoreChat = canRestoreChat
            if !run.output.isEmpty {
                let text = CodingWorkerRedaction.redact(run.output)
                output = RemoteRoutineDetail.clip(text, bytes: RemoteRoutineDetail.outputBytes)
                if output != text { outputTruncated = true }
            }
            coalescedOccurrences = run.quotaWait?.coalescedOccurrences.flatMap { $0 > 0 ? $0 : nil }
        }
        /// Newest first; nil when empty.
        public init?(skipped runs: [JobRun], formatDate: (Date) -> String) {
            guard let newest = runs.first, let oldest = runs.last else { return nil }
            self.init(run: newest, formatDate: formatDate)
            skippedCount = runs.count; skippedSince = formatDate(oldest.started)
        }
    }
    public var project: String
    public var job: String
    /// The project has no such routine.
    public var notFound: Bool?
    /// `JobEngine` raw value and its product name.
    public var engine: String?
    public var engineTitle: String?
    public var model: String?
    public var effort: String?
    /// The role a run gets now, and whether the agent can only audit it.
    public var roleID: String?
    public var roleTitle: String?
    public var roleAudit: Bool?
    public var prompt: String?
    public var promptTruncated: Bool?
    public var hasPrecondition: Bool?
    public var preconditionCommand: String?
    /// The site whose Chrome sign-in a run may import, or `ChromeSessionImportPolicy.anySite`.
    public var browserSessionImport: String?
    public var keepsChatsFromAutoArchive: Bool?
    public var allowsRemoteConnectors: Bool?
    /// Newest first, at most `runLimit`.
    public var runs: [RunEntry]
    /// Runs the Mac keeps for this routine, each joined check counted.
    public var totalRuns: Int
    /// `runs` leaves out older entries.
    public var hasMoreRuns: Bool?

    public init(project: String, job: String) {
        self.project = project; self.job = job; notFound = true; runs = []; totalRuns = 0
    }
    /// `runs` holds at most `runLimit` entries; `hasMoreRuns` says that there are older ones.
    public init(project: String, job: ManagedJob, role: AgentRole?, roleAudit: Bool, runs: [RunEntry], totalRuns: Int, hasMoreRuns: Bool) {
        self.project = project; self.job = job.id.uuidString.lowercased()
        engine = job.engine.rawValue; engineTitle = job.engine.title
        model = job.model.isEmpty ? nil : job.model; effort = job.effort.isEmpty ? nil : job.effort
        roleID = role?.id; roleTitle = role?.title; self.roleAudit = roleAudit ? true : nil
        let text = CodingWorkerRedaction.redact(job.prompt)
        prompt = Self.clip(text, bytes: Self.promptBytes)
        if prompt != text { promptTruncated = true }
        if let precondition = job.precondition, !precondition.isEmpty {
            hasPrecondition = true; preconditionCommand = CodingWorkerRedaction.redact(precondition.command)
        }
        browserSessionImport = job.browserSessionImport?.site
        keepsChatsFromAutoArchive = job.keepsChatsFromAutoArchive ? true : nil
        allowsRemoteConnectors = job.allowsRemoteConnectors ? true : nil
        self.runs = Array(runs.prefix(Self.runLimit)); self.totalRuns = totalRuns
        self.hasMoreRuns = hasMoreRuns || runs.count > Self.runLimit ? true : nil
    }
    static func clip(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var end = text.utf8.index(text.startIndex, offsetBy: bytes)
        while end.samePosition(in: text.unicodeScalars) == nil { end = text.utf8.index(before: end) }
        return String(text[..<end])
    }
    /// Cuts long outputs, then older runs, then the instructions until the rest fits one live packet.
    public func encodedJSON() -> String {
        var detail = self
        repeat {
            if let json = RemoteTurnHistory.encoded(detail, limit: Self.maxEncodedBytes) { return json }
        } while detail.shrink()
        return RemoteTurnHistory.encoded(Self(project: "", job: ""), limit: Self.maxEncodedBytes) ?? "{}"
    }
    private mutating func shrink() -> Bool {
        let longest = runs.map { $0.output?.utf8.count ?? 0 }.max() ?? 0
        if longest > 512 {
            let limit = max(512, longest / 2)
            for index in runs.indices where (runs[index].output?.utf8.count ?? 0) > limit {
                runs[index].output = runs[index].output.map { Self.clip($0, bytes: limit) }
                runs[index].outputTruncated = true
            }
            return true
        }
        if runs.count > 10 {
            runs.removeLast(min(5, runs.count - 10)); hasMoreRuns = true
            return true
        }
        if let text = prompt, text.utf8.count > 512 {
            prompt = Self.clip(text, bytes: text.utf8.count * 3 / 4); promptTruncated = true
            return true
        }
        if let command = preconditionCommand, command.utf8.count > 512 {
            preconditionCommand = Self.clip(command, bytes: command.utf8.count / 2) + "…"
            return true
        }
        guard !runs.isEmpty else { return false }
        runs.removeLast(); hasMoreRuns = true
        return true
    }
}
/// Mirrors `HostHealthAlert`. The client writes its own localized text.
public struct RemoteHostHealthAlert: Codable, Identifiable, Sendable, Equatable {
    /// `HostHealthAlert.eventID`, the `digest` of `RemoteControl.dismissHostHealthAlert`.
    public var id: String
    public var crashCount: Int
    public var threshold: Int
    /// ISO 8601.
    public var latestCrashAt: String
    public var latestReportName: String
    public var lastFixture: String?
    public init(_ alert: HostHealthAlert, formatDate: (Date) -> String) {
        id = alert.eventID; crashCount = alert.crashCount; threshold = alert.threshold
        latestCrashAt = formatDate(alert.latestCrashAt); latestReportName = alert.latestReportName; lastFixture = alert.lastFixture
    }
}
/// The parked branches that wait for a common build, and the step of the batch under way. Codes only: the client writes its own text.
public struct RemoteReadyPoolSummary: Codable, Sendable, Equatable {
    public static let idlePhase = "idle", titleLimit = 200
    /// `BatchPoolPhaseCode`; a client can meet a code it does not know.
    public var phaseCode: String
    public var errorCode: String?
    public var readyCount: Int
    /// Names what `RemoteControl.flushVerificationPool` would release; its `digest`.
    public var poolDigest: String?
    /// The chat that holds the restart back; nil when none, or when its project is not shared.
    public var blockingChatTitle: String?
    /// The Mac accepts `RemoteControl.flushVerificationPool` now.
    public var canFlush: Bool
    /// The failure that `RemoteControl.dismissPoolFailure` hides; its `digest`. Nil when there is nothing to hide.
    public var failureID: String?
    /// Installed changes that are not published, and the `confirmDigest` that publishes them.
    public var unpublishedCount: Int?
    public var unpublishedConfirmDigest: String?
    public init(phaseCode: String, errorCode: String? = nil, readyCount: Int, poolDigest: String? = nil, blockingChatTitle: String? = nil, canFlush: Bool, failureID: String? = nil,
                unpublishedCount: Int? = nil, unpublishedConfirmDigest: String? = nil) {
        self.phaseCode = phaseCode; self.errorCode = errorCode.flatMap(Self.code); self.readyCount = readyCount
        self.poolDigest = poolDigest; self.blockingChatTitle = blockingChatTitle.map { String($0.prefix(Self.titleLimit)) }; self.canFlush = canFlush
        self.failureID = failureID
        self.unpublishedCount = unpublishedCount; self.unpublishedConfirmDigest = unpublishedConfirmDigest
    }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(phaseCode: try values.decodeIfPresent(String.self, forKey: .phaseCode) ?? Self.idlePhase,
                  errorCode: try values.decodeIfPresent(String.self, forKey: .errorCode),
                  readyCount: try values.decodeIfPresent(Int.self, forKey: .readyCount) ?? 0,
                  poolDigest: try values.decodeIfPresent(String.self, forKey: .poolDigest),
                  blockingChatTitle: try values.decodeIfPresent(String.self, forKey: .blockingChatTitle),
                  canFlush: try values.decodeIfPresent(Bool.self, forKey: .canFlush) ?? false,
                  failureID: try values.decodeIfPresent(String.self, forKey: .failureID),
                  unpublishedCount: try values.decodeIfPresent(Int.self, forKey: .unpublishedCount),
                  unpublishedConfirmDigest: try values.decodeIfPresent(String.self, forKey: .unpublishedConfirmDigest))
    }
    /// Free text never crosses to the web as a code.
    private static func code(_ text: String) -> String {
        text.utf8.count <= 80 && text.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 95 } ? text : "unknown"
    }
}
/// The offer to continue a chat after a usage limit resets (`LimitResume`).
public struct RemoteLimitResume: Codable, Sendable, Equatable {
    /// ISO 8601. The reset the continuation waits for; nil when the Mac does not know it.
    public var resetsAt: String?
    /// ISO 8601. When the continuation goes out; nil until the user arms it.
    public var continueAt: String?
    /// The Mac accepts `RemoteControl.limitResume` with `arm` now.
    public var canArm: Bool
    public init(resetsAt: String? = nil, continueAt: String? = nil, canArm: Bool) {
        self.resetsAt = resetsAt; self.continueAt = continueAt; self.canArm = canArm
    }
}
/// One settled entry of the Mac's "Done" page.
public struct RemoteRecentDoneItem: Codable, Identifiable, Sendable, Equatable {
    public static let snapshotLimit = 20
    public static let titleLimit = 300
    public var id: String
    public var projectID: String?
    public var chatID: String?
    public var title: String
    /// ISO 8601 timestamp.
    public var at: String
    public init(id: String, projectID: String? = nil, chatID: String? = nil, title: String, at: String) {
        self.id = id; self.projectID = projectID; self.chatID = chatID; self.title = String(title.prefix(Self.titleLimit)); self.at = at
    }
}
/// `GitStatus` of a project folder for clients.
public struct RemoteGitStatus: Codable, Sendable, Equatable {
    /// The branch, or the short commit when `detached`.
    public var branch: String
    /// Nil when a branch is checked out.
    public var detached: Bool?
    /// Commits ahead of and behind the upstream, and changed files; nil when zero.
    public var ahead: Int?
    public var behind: Int?
    public var changed: Int?
    public init(_ status: GitStatus) {
        branch = status.displayName
        detached = status.isDetached ? true : nil
        ahead = status.ahead > 0 ? status.ahead : nil
        behind = status.behind > 0 ? status.behind : nil
        changed = status.hasChanges ? status.changedFiles : nil
    }
}
/// The batch of tasks that the verification queue builds, installs and publishes together.
public struct RemoteVerificationTrain: Codable, Sendable, Equatable {
    public static let detailLimit = 240
    public var id: String
    /// Raw queue state. Clients must accept values they do not know.
    public var state: String
    public var taskCount: Int
    public var survivorCount: Int?
    public var culpritCount: Int?
    public var conflictCount: Int?
    /// The base branch fails its own checks; nil otherwise.
    public var baseBroken: Bool?
    public var detail: String?
    /// ISO 8601.
    public var updatedAt: String?
    /// Nobody leads or owns the train, so `DirectDangerousAction.cancelOrphanTrain` may end it; nil otherwise.
    public var canCancelOrphanTrain: Bool?
    public init(id: String, state: String, taskCount: Int, survivorCount: Int? = nil, culpritCount: Int? = nil, conflictCount: Int? = nil,
                baseBroken: Bool? = nil, detail: String? = nil, updatedAt: String? = nil, canCancelOrphanTrain: Bool? = nil) {
        self.id = id; self.state = state; self.taskCount = taskCount; self.survivorCount = survivorCount
        self.culpritCount = culpritCount; self.conflictCount = conflictCount; self.baseBroken = baseBroken
        let text = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.detail = text.isEmpty ? nil : String(text.prefix(Self.detailLimit)); self.updatedAt = updatedAt
        self.canCancelOrphanTrain = canCancelOrphanTrain
    }
}
public struct RemoteLimitWindow: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var remainingPercent: Int?
    public var durationMinutes: Int?
    /// ISO 8601.
    public var resetsAt: String?
    public init(id: String, remainingPercent: Int? = nil, durationMinutes: Int? = nil, resetsAt: String? = nil) {
        self.id = id; self.remainingPercent = remainingPercent; self.durationMinutes = durationMinutes; self.resetsAt = resetsAt
    }
}
public struct RemoteLimitBucket: Codable, Identifiable, Sendable, Equatable {
    public static let nameLimit = 200
    public var id: String
    public var name: String
    public var windows: [RemoteLimitWindow]
    public init(id: String, name: String, windows: [RemoteLimitWindow]) {
        self.id = id; self.name = String(name.prefix(Self.nameLimit)); self.windows = windows
    }
}
/// One installed provider's account limits as shown in Mac's `AccountLimitsView`. Never holds email, account ID, or tokens.
public struct RemoteAccountLimitProvider: Codable, Identifiable, Sendable, Equatable {
    public static let errorLimit = 500
    /// `codex`, `claude`, `antigravity`, or raw `AgentID` for any future provider.
    public var id: String
    /// Product display name as on Mac (e.g. "Codex", "Claude Code", "Antigravity").
    public var name: String
    public var connected: Bool
    public var authenticated: Bool
    public var connecting: Bool?
    /// Per-chat engines connect on demand to read limits.
    public var connectsOnDemand: Bool?
    public var refreshing: Bool?
    public var error: String?
    public var ordinaryUsageAllowed: Bool?
    /// ISO 8601 timestamp when limits were last fetched on the Mac.
    public var fetchedAt: String?
    public var buckets: [RemoteLimitBucket]
    public init(id: String, name: String, connected: Bool, authenticated: Bool, connecting: Bool? = nil,
                connectsOnDemand: Bool? = nil, refreshing: Bool? = nil, error: String? = nil,
                ordinaryUsageAllowed: Bool? = nil, fetchedAt: String? = nil, buckets: [RemoteLimitBucket] = []) {
        self.id = id; self.name = name; self.connected = connected; self.authenticated = authenticated
        self.connecting = connecting; self.connectsOnDemand = connectsOnDemand; self.refreshing = refreshing
        self.error = error.map { String($0.prefix(Self.errorLimit)) }
        self.ordinaryUsageAllowed = ordinaryUsageAllowed; self.fetchedAt = fetchedAt; self.buckets = buckets
    }
}
public struct RemoteAccountLimits: Codable, Sendable, Equatable {
    public var providers: [RemoteAccountLimitProvider]
    /// True when the Mac and cloud schema accept `RemoteControl.refreshAccountLimits`.
    public var canRefresh: Bool?
    public init(providers: [RemoteAccountLimitProvider], canRefresh: Bool? = nil) {
        self.providers = providers; self.canRefresh = canRefresh
    }
}
/// The session of a `RemoteChat` that is not on the Mac. Codes only: the client writes the text.
public struct RemoteColdSession: Codable, Sendable, Equatable {
    /// `cold`, or `restoring` while the Mac brings the session back.
    public var state: ColdSessionState
    /// Why the last restore failed; nil when none did.
    public var errorCode: ColdSessionErrorCode?
    /// ISO 8601.
    public var offloadedAt: String?
    public var originalBytes: Int64?
    public init(state: ColdSessionState, errorCode: ColdSessionErrorCode? = nil, offloadedAt: String? = nil, originalBytes: Int64? = nil) {
        self.state = state; self.errorCode = errorCode; self.offloadedAt = offloadedAt; self.originalBytes = originalBytes
    }
}
/// Offloading of old sessions to Google Drive, with the progress of the current or last run. Codes only.
public struct RemoteColdOffloadStatus: Codable, Sendable, Equatable {
    /// The nightly run.
    public var enabled: Bool
    public var inactivityDays: Int
    /// Google Drive is selected and connected, and the user has the current recovery key.
    public var canEnable: Bool
    public var running: Bool
    public var completed: Int
    public var total: Int
    public var candidateCount: Int
    public var coldCount: Int
    /// Chats that the app gave up on; `RemoteControl.resetSkippedColdSessions` clears them.
    public var skippedCount: Int
    public var freedBytes: Int64
    public var lastErrorCode: ColdSessionErrorCode?
    public init(enabled: Bool, inactivityDays: Int, canEnable: Bool, running: Bool = false, completed: Int = 0, total: Int = 0,
                candidateCount: Int = 0, coldCount: Int = 0, skippedCount: Int = 0, freedBytes: Int64 = 0, lastErrorCode: ColdSessionErrorCode? = nil) {
        self.enabled = enabled; self.inactivityDays = inactivityDays; self.canEnable = canEnable; self.running = running
        self.completed = completed; self.total = total; self.candidateCount = candidateCount; self.coldCount = coldCount
        self.skippedCount = skippedCount; self.freedBytes = freedBytes; self.lastErrorCode = lastErrorCode
    }
}
/// `SQLiteBackupStatus` for the web client; dates are ISO 8601. It never holds a secret, only whether one is stored.
public struct RemoteBackupStatus: Codable, Sendable, Equatable {
    public var running: Bool
    public var localEnabled: Bool
    public var remoteEnabled: Bool
    public var endpoint: String
    public var bucket: String
    public var region: String
    public var prefix: String
    public var nightlyHour: Int
    public var credentialsConfigured: Bool
    public var encryptionKeyConfigured: Bool
    public var lastBackupAt: String?
    /// `SQLiteBackupTier` raw value.
    public var lastBackupTier: String?
    public var lastCompressedBytes: Int64?
    public var localCount: Int
    /// `SQLiteBackupStatus.Remote` raw value. Clients must accept values they do not know.
    public var remoteStatus: String
    public var lastRemoteUploadAt: String?
    public var remoteCount: Int?
    public var lastError: String?
    /// True when the Mac and cloud schema accept `RemoteControl.runBackupNow` and `RemoteControl.configureBackup`.
    public var canControl: Bool?
    /// `SQLiteBackupRemoteProvider` raw value. This and the fields below are absent on older hosts.
    public var remoteProvider: String?
    public var googleDriveRootPath: String?
    public var remoteRetentionDays: Int?
    /// `BackupRemoteErrorCode` raw value. Clients must accept values they do not know.
    public var lastErrorCode: String?
    public var rcloneInstalled: Bool?
    public var googleDriveConfigured: Bool?
    /// Only whether the user has the current recovery key, never the key or its ID.
    public var keyExportConfirmed: Bool?
    /// Nil on older hosts.
    public var coldOffload: RemoteColdOffloadStatus?
    public init(_ status: SQLiteBackupStatus, canControl: Bool? = nil, timestamp: (Date) -> String) {
        running = status.running; localEnabled = status.localEnabled; remoteEnabled = status.remoteEnabled
        endpoint = status.endpoint; bucket = status.bucket; region = status.region; prefix = status.prefix; nightlyHour = status.nightlyHour
        credentialsConfigured = status.credentialsConfigured; encryptionKeyConfigured = status.encryptionKeyConfigured
        lastBackupAt = status.lastBackupAt.map(timestamp); lastBackupTier = status.lastBackupTier?.rawValue
        lastCompressedBytes = status.lastCompressedBytes; localCount = status.localCount
        remoteStatus = status.remoteStatus.rawValue; lastRemoteUploadAt = status.lastRemoteUploadAt.map(timestamp)
        remoteCount = status.remoteCount; lastError = status.lastError; self.canControl = canControl
        remoteProvider = status.remoteProvider?.rawValue; googleDriveRootPath = status.googleDriveRootPath
        remoteRetentionDays = status.remoteRetentionDays; lastErrorCode = status.lastErrorCode?.rawValue
        rcloneInstalled = status.rcloneInstalled; googleDriveConfigured = status.googleDriveConfigured; keyExportConfirmed = status.keyExportConfirmed
    }
}
/// Payload of `RemoteControl.configureBackup`: the whole non-secret configuration.
public struct RemoteBackupConfig: Codable, Sendable, Equatable {
    public var localEnabled: Bool
    public var remoteEnabled: Bool
    public var endpoint: String
    public var bucket: String
    public var region: String
    public var prefix: String
    public var nightlyHour: Int
    /// Absent, like the two fields below, in a command of an older client, which knows only S3.
    public var remoteProvider: SQLiteBackupRemoteProvider?
    public var googleDriveRootPath: String?
    public var remoteRetentionDays: Int?
    /// Absent, like the field below, in a command of a client that does not know offloading.
    public var coldOffloadEnabled: Bool?
    public var coldOffloadInactivityDays: Int?
    public init(_ config: SQLiteBackupConfig) {
        localEnabled = config.localEnabled; remoteEnabled = config.remoteEnabled; endpoint = config.endpoint; bucket = config.bucket
        region = config.region; prefix = config.prefix; nightlyHour = config.nightlyHour
        remoteProvider = config.remoteProvider; googleDriveRootPath = config.googleDriveRootPath; remoteRetentionDays = config.remoteRetentionDays
        coldOffloadEnabled = config.coldOffloadEnabled; coldOffloadInactivityDays = config.coldOffloadInactivityDays
    }
    /// The normalized configuration to store; an invalid one throws. What the payload does not have stays as in `existing`.
    public func validated(merging existing: SQLiteBackupConfig? = nil) throws -> SQLiteBackupConfig {
        var config = existing ?? .default
        // An older client means S3 when it sends another bucket, or turns uploads on where nothing is stored yet.
        let changesS3 = endpoint != config.endpoint || bucket != config.bucket
        config.remoteProvider = remoteProvider ?? (changesS3 || (existing == nil && remoteEnabled) ? .s3 : config.remoteProvider)
        config.localEnabled = localEnabled; config.remoteEnabled = remoteEnabled; config.endpoint = endpoint; config.bucket = bucket
        config.region = region; config.prefix = prefix; config.nightlyHour = nightlyHour
        if let googleDriveRootPath { config.googleDriveRootPath = googleDriveRootPath }
        if let remoteRetentionDays { config.remoteRetentionDays = remoteRetentionDays }
        if let coldOffloadEnabled { config.coldOffloadEnabled = coldOffloadEnabled }
        if let coldOffloadInactivityDays { config.coldOffloadInactivityDays = coldOffloadInactivityDays }
        do { return try config.validated() } catch { throw RemoteFailure.invalidCommand }
    }
}
public struct RemoteAppVersion: Codable, Sendable, Equatable {
    /// "1.0.0 (263)"
    public var label: String
    /// Short commit, with "+" when the build has uncommitted changes.
    public var commit: String?
    /// ISO 8601.
    public var builtAt: String?
    public init(label: String, commit: String?, builtAt: String?) { self.label = label; self.commit = commit; self.builtAt = builtAt }
}
/// A note of the hub inbox that `backlog_inbox_reconciler.py` left there. Agents write the notes, so every text is redacted and short.
public struct RemoteBacklogInboxNote: Codable, Sendable, Equatable {
    /// Of one event; the event's `detail` has the full counts.
    public static let eventLimit = 10
    public static let textLimit = 240
    /// The file name, the argument of `RemoteControl.archiveInboxNote`.
    public var file: String
    /// A code of the script, for example `target_already_closed`.
    public var reason: String
    public var title: String?
    public var detail: String?
    /// The start of the note's text.
    public var preview: String?
    public init(file: String, reason: String, title: String? = nil, detail: String? = nil, preview: String? = nil) {
        func clean(_ text: String?) -> String? {
            guard let text, !text.isEmpty else { return nil }
            return String(CodingWorkerRedaction.redact(text).prefix(Self.textLimit))
        }
        self.file = file; self.reason = reason; self.title = clean(title); self.detail = clean(detail); self.preview = clean(preview)
    }
}
/// Something the Mac did or could not do without the user (`OverviewAutonomyEvent`), published inside its shared `RemoteProject`.
public struct RemoteAutonomyEvent: Codable, Identifiable, Sendable, Equatable {
    /// Of one snapshot, for all its projects together.
    public static let snapshotLimit = 30
    public static let textLimit = 500
    /// `OverviewAutonomyEvent.id` (lowercase UUID string).
    public var id: String
    /// `OverviewAutonomyEvent.Kind` and `Tone` raw values; kept strings so a future one never breaks decoding.
    public var kind: String
    public var tone: String
    public var title: String
    public var detail: String?
    public var chatID: String?
    /// True when the chat exists in this project and can be restored to the web client.
    public var canRestoreChat: Bool?
    public var planID: String?
    public var needsAttention: Bool
    /// True once the user or the Mac settled an event that needed attention.
    public var resolved: Bool?
    public var occurrences: Int
    /// ISO 8601, the last time it happened.
    public var at: String
    /// The open event of the backlog inbox only: the notes that wait for the user.
    public var inboxNotes: [RemoteBacklogInboxNote]?
    public init(id: String, kind: String, tone: String, title: String, detail: String? = nil, chatID: String? = nil, canRestoreChat: Bool? = nil,
                planID: String? = nil, needsAttention: Bool = false, resolved: Bool? = nil, occurrences: Int = 1, at: String, inboxNotes: [RemoteBacklogInboxNote]? = nil) {
        self.inboxNotes = inboxNotes
        self.id = id; self.kind = kind; self.tone = tone; self.title = String(title.prefix(Self.textLimit))
        self.detail = detail.map { String($0.prefix(Self.textLimit)) }; self.chatID = chatID; self.canRestoreChat = canRestoreChat
        self.planID = planID; self.needsAttention = needsAttention; self.resolved = resolved; self.occurrences = max(1, occurrences); self.at = at
    }
}
/// One rollout-safe auto-ready `light` backlog item shown in the Overview "Auto-ready" section on Mac and Web.
public struct RemoteAutoReadyItem: Codable, Identifiable, Sendable, Equatable {
    public static let snapshotLimit = 20
    public static let textLimit = 500
    /// `AutonomyBacklogWorkItem.itemKey`.
    public var id: String
    public var title: String
    public var summary: String?
    /// `queued`, `running`, or `finished`.
    public var state: String
    public var branch: String?
    public var chatID: String?
    public var canRestoreChat: Bool?
    public var canCancel: Bool
    /// ISO 8601.
    public var at: String
    public init(id: String, title: String, summary: String? = nil, state: String, branch: String? = nil,
                chatID: String? = nil, canRestoreChat: Bool? = nil, canCancel: Bool, at: String) {
        self.id = id; self.title = String(title.prefix(Self.textLimit))
        self.summary = summary.map { String($0.prefix(Self.textLimit)) }
        self.state = state; self.branch = branch; self.chatID = chatID
        self.canRestoreChat = canRestoreChat; self.canCancel = canCancel; self.at = at
    }
}
/// One decision, finished branch or run of the backlog autonomy, as the Mac's Overview shows it.
public struct RemoteBacklogCard: Codable, Identifiable, Sendable, Equatable {
    public static let projectLimit = 30
    public static let textLimit = 500
    public static let questionLimit = 5, optionLimit = 6, answerLimit = 1_000
    public static let matchedFilesLimit = 20
    public struct Question: Codable, Sendable, Equatable {
        public var question: String
        public var options: [String]
        /// Index in `options`.
        public var recommended: Int?
        /// The recommendation when it names none of the options.
        public var recommendation: String?
        /// What each option does when it is not the start of the work: `close`, `defer` or `waiting`, and `ready` for the others.
        /// Nil when every option is `ready`, and from an older Mac.
        public var outcomes: [String]?
        public init(question: String, options: [String], recommended: Int?, recommendation: String?, outcomes: [String] = []) {
            self.question = String(question.prefix(RemoteBacklogCard.textLimit))
            self.options = options.prefix(RemoteBacklogCard.optionLimit).map { String($0.prefix(RemoteBacklogCard.textLimit)) }
            self.recommended = recommended.flatMap { $0 < RemoteBacklogCard.optionLimit ? $0 : nil }
            self.recommendation = recommendation.map { String($0.prefix(RemoteBacklogCard.textLimit)) }
            self.outcomes = outcomes.allSatisfy { $0 == "ready" } ? nil : Array(outcomes.prefix(RemoteBacklogCard.optionLimit))
        }
    }
    /// The question before an action that has one.
    public struct Confirmation: Codable, Sendable, Equatable {
        public var title: String, message: String, button: String
        public init(title: String, message: String, button: String) { self.title = title; self.message = message; self.button = button }
    }
    /// The app's own texts in another language; what reads the same there is nil.
    public struct Texts: Codable, Sendable, Equatable {
        public var tag: String?, title: String?, detail: String?, chips: [String]?, confirmation: Confirmation?
    }
    /// What a click on the web may do. `WorkspaceModel` checks it again when the click arrives.
    public enum Action: String, Codable, Sendable {
        case approve, coordinator, postpone, confirm, deliver, retry, fixMerge, resume, stop, closePending, retryPublish, discard
        /// A new chat of the user goes on with the work of a run.
        case takeOver
        /// Ends the automatic work on a run; its chat and checkout stay for the user.
        case releaseToUser
        /// Hides an incident.
        case dismiss
        /// Closes the backlog item of a decision without starting it.
        case close
        /// Prepares the backlog item of a decision again.
        case regroom
    }

    public var id: String
    /// `OverviewCategory` raw value; a string, so a future one never breaks decoding.
    public var category: String
    public var tag: String
    /// True when `tag` is a warning, whatever the category's colour is.
    public var warns: Bool?
    public var title: String
    public var detail: String?
    public var chips: [String]
    /// The texts above are in the Mac's language; the web has its own. By `AppLanguage` raw value.
    public var texts: [String: Texts]?
    public var questions: [Question]
    /// The version the user sees. An action names it, and the Mac refuses an older one.
    public var digest: String
    /// Primary `Action` raw values, the main one first.
    public var actions: [String]
    /// Secondary `Action` raw values shown inside an overflow menu (`…`).
    public var secondaryActions: [String]?
    public var confirmation: Confirmation?
    /// True when it may be approved together with others: every question has a recommendation and nothing needs a closer look.
    public var batch: Bool?
    public var busy: Bool?
    /// Why the last action from the web failed.
    public var error: String?
    public var chatID: String?
    public var canRestoreChat: Bool?
    /// Stable code of why the card waits or stopped; the web words it itself.
    public var reasonCode: String?
    /// The first `matchedFilesLimit` protected files behind `reasonCode`.
    public var matchedFiles: [String]?
    /// An `https` page with the change of the branch.
    public var diffURL: String?
    /// What started the run when it was no backlog item: `self_healing` for the repair of an incident.
    public var sourceCode: String?
    public init(id: String, category: String, tag: String, warns: Bool? = nil, title: String, detail: String? = nil, chips: [String] = [], questions: [Question] = [],
                digest: String, actions: [Action] = [], secondaryActions: [Action] = [], confirmation: Confirmation? = nil, batch: Bool? = nil, busy: Bool? = nil, error: String? = nil,
                chatID: String? = nil, canRestoreChat: Bool? = nil, reasonCode: String? = nil, matchedFiles: [String]? = nil, diffURL: String? = nil, sourceCode: String? = nil) {
        func cut(_ text: String) -> String { String(text.prefix(Self.textLimit)) }
        self.id = id; self.category = category; self.tag = cut(tag); self.warns = warns; self.title = cut(title); self.detail = detail.map(cut)
        self.chips = chips.map(cut); self.questions = Array(questions.prefix(Self.questionLimit)); self.digest = digest
        self.actions = actions.map(\.rawValue); self.secondaryActions = secondaryActions.isEmpty ? nil : secondaryActions.map(\.rawValue)
        self.confirmation = confirmation; self.batch = batch; self.busy = busy; self.error = error.map(cut)
        self.chatID = chatID; self.canRestoreChat = canRestoreChat
        self.reasonCode = reasonCode; self.diffURL = diffURL; self.sourceCode = sourceCode
        self.matchedFiles = matchedFiles.flatMap { $0.isEmpty ? nil : $0.prefix(Self.matchedFilesLimit).map(cut) }
    }
    /// Takes the texts of the same card built in another language.
    public mutating func translate(from card: RemoteBacklogCard, _ language: AppLanguage) {
        let other = Texts(tag: card.tag == tag ? nil : card.tag, title: card.title == title ? nil : card.title, detail: card.detail == detail ? nil : card.detail,
                          chips: card.chips == chips ? nil : card.chips, confirmation: card.confirmation == confirmation ? nil : card.confirmation)
        if other != Texts() { texts = [language.rawValue: other] }
    }
}
/// One open structured backlog item (from local or hub backlog), displayed as a card on Web Overview.
public struct RemoteBacklogItem: Codable, Identifiable, Sendable, Equatable {
    public static let projectLimit = 50
    public static let textLimit = 500
    public static let metaLimit = 160

    public var id: String
    public var title: String
    public var details: String?
    /// Markdown section or project heading where the item lives.
    public var section: String?
    /// `local` or `hub`.
    public var source: String
    /// Structured readiness status (`raw`, `needs_decision`, `waiting_external`, `ready`, `deferred`), or nil when untagged.
    public var readiness: String?
    /// Effort estimate (`light`, `medium`, `heavy`), or nil when unset.
    public var effort: String?
    /// Relative backlog file path (e.g. `BACKLOG.md` or `wiki/backlog.md`).
    public var file: String?
    /// True when an inbox note already asks the hub to close this item; nil otherwise.
    public var pendingClose: Bool?

    public init(id: String, title: String, details: String? = nil, section: String? = nil, source: String,
                readiness: String? = nil, effort: String? = nil, file: String? = nil, pendingClose: Bool? = nil) {
        func trimmed(_ value: String?, limit: Int) -> String? {
            let text = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : String(text.prefix(limit))
        }
        self.id = id
        self.title = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.textLimit))
        self.details = trimmed(details, limit: Self.textLimit)
        self.section = trimmed(section, limit: Self.metaLimit)
        self.source = String(source.prefix(Self.metaLimit))
        self.readiness = trimmed(readiness, limit: Self.metaLimit)
        self.effort = trimmed(effort, limit: Self.metaLimit)
        self.file = trimmed(file, limit: Self.metaLimit)
        self.pendingClose = pendingClose == true ? true : nil
    }
}
/// How many open backlog items a project has; the cards themselves come on demand (`RemoteBacklogCardsPage`).
public struct RemoteBacklogSummary: Codable, Sendable, Equatable {
    public var total = 0
    /// By the status that counts on the Mac, not by the tag in the file.
    public var raw = 0, needsDecision = 0, waitingExternal = 0, ready = 0, deferred = 0, untagged = 0
    /// Items with an inbox note that the hub has not applied yet.
    public var pendingInbox = 0
    public init() {}
}
/// One open backlog item in `RemoteBacklogCardsPage`. `RemoteBacklogCard` is something else: a decision or a run of the autonomy.
public struct RemoteBacklogCardEntry: Codable, Identifiable, Sendable, Equatable {
    public static let textLimit = RemoteBacklogItem.textLimit
    public static let metaLimit = RemoteBacklogItem.metaLimit
    /// What `RemoteControl.backlogCardAction` may do. The Mac checks it again when the click arrives.
    public enum Action: String, Codable, Sendable, CaseIterable {
        case approveReady = "approve_ready"
        case `defer`
        case waitingExternal = "waiting_external"
        /// Closes the item; it never starts work.
        case closeDuplicate = "close_duplicate"
        /// Sends a question about the item; it changes nothing by itself.
        case askCoordinator = "ask_coordinator"
    }
    /// Unique in its project.
    public var id: String
    public var project: String
    public var title: String
    public var summary: String?
    public var section: String?
    /// `local` or `hub`.
    public var source: String
    public var file: String?
    /// `AutonomyBacklogStatus` that counts on the Mac; nil for an item without one.
    public var status: String?
    /// `light`, `medium` or `heavy`.
    public var effort: String?
    /// `AutonomyPathZone`; nil when no files are predicted.
    public var zone: String?
    /// `yyyy-MM-dd`.
    public var added: String?
    /// `BatchPoolStatus` or `AutonomyBacklogExecutionState` of the latest run.
    public var phase: String?
    /// `AutonomyBacklogProvenance` of the status.
    public var provenance: String?
    /// True while an inbox note waits for the hub.
    public var pendingInbox: Bool?
    /// True when the item has questions with options: it is approved in Decisions, with an answer.
    public var needsAnswer: Bool?
    /// True when every attempt to prepare the item failed: `RemoteControl.retryBacklogGrooming` starts again.
    public var groomingFailed: Bool?
    /// The content the user sees. An action names it, and the Mac refuses an older one.
    public var digest: String
    /// `Action` raw values that the Mac accepts now.
    public var actions: [String]
    public init(id: String, project: String, title: String, summary: String? = nil, section: String? = nil, source: String, file: String? = nil, status: String? = nil,
                effort: String? = nil, zone: String? = nil, added: String? = nil, phase: String? = nil, provenance: String? = nil, pendingInbox: Bool = false,
                needsAnswer: Bool = false, groomingFailed: Bool = false, digest: String, actions: [Action] = []) {
        func meta(_ value: String?) -> String? { value.map { String($0.prefix(Self.metaLimit)) } }
        self.id = id; self.project = project; self.title = String(title.prefix(Self.textLimit)); self.summary = summary.map { String($0.prefix(Self.textLimit)) }
        self.section = meta(section); self.source = source; self.file = meta(file); self.status = status; self.effort = meta(effort); self.zone = zone
        self.added = meta(added); self.phase = phase; self.provenance = provenance; self.pendingInbox = pendingInbox ? true : nil
        self.needsAnswer = needsAnswer ? true : nil; self.groomingFailed = groomingFailed ? true : nil; self.digest = digest; self.actions = actions.map(\.rawValue)
    }
}
/// On-demand page of open backlog items (`kind: "backlog_cards"`). It never goes to the cloud database.
public struct RemoteBacklogCardsPage: Codable, Sendable, Equatable {
    public static let pageSize = 20
    public static let queryLimit = 200
    public static let maxEncodedBytes = 32 * 1024
    public var cards: [RemoteBacklogCardEntry]
    /// Position of the first card of this page among all matching cards.
    public var offset: Int
    /// All matching cards.
    public var total: Int
    /// `offset` of the next page; nil on the last one.
    public var nextOffset: Int?
    public init(cards: [RemoteBacklogCardEntry], offset: Int, total: Int) {
        self.cards = cards; self.offset = offset; self.total = total
        updateNextOffset()
    }
    private mutating func updateNextOffset() {
        let end = offset + cards.count
        nextOffset = end < total && !cards.isEmpty ? end : nil
    }
    /// Moves cards from the end to the next page until this one fits one live packet.
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var page = self
        while let data = try? encoder.encode(page) {
            if data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
            guard !page.cards.isEmpty else { break }
            page.cards.removeLast()
            page.updateNextOffset()
        }
        return #"{"cards":[],"offset":0,"total":0}"#
    }
}
/// A parked browser tab, a pull request alert, an open autonomy event or an unread completion on the Mac's Overview page.
public struct RemoteWaitingItem: Codable, Identifiable, Sendable, Equatable {
    public static let projectLimit = 20
    public static let textLimit = 500
    public var id: String
    /// `browser`, `pullRequest`, `autonomyEvent` or `notice`.
    public var kind: String
    public var title: String
    public var detail: String?
    /// `PullRequestAlert.Kind` of a pull request; `done` or `uncertain` for a tab the user finished or that may not have closed;
    /// `OverviewAutonomyEvent.Tone` of an autonomy event.
    public var state: String?
    public var chat: String?
    /// Autonomy event: the chat exists in this project and can be restored to the web client.
    public var canRestoreChat: Bool?
    public var url: String?
    public init(id: String, kind: String, title: String, detail: String? = nil, state: String? = nil, chat: String? = nil, canRestoreChat: Bool? = nil,
                url: String? = nil) {
        self.id = id; self.kind = kind; self.title = String(title.prefix(Self.textLimit)); self.canRestoreChat = canRestoreChat
        self.detail = detail.map { String($0.prefix(Self.textLimit)) }; self.state = state; self.chat = chat; self.url = url
    }
}
/// A chat's open question from `TurnCheck`, ready for quick-reply buttons on remote clients.
public struct RemoteChatQuestion: Codable, Sendable, Equatable {
    public static let textLimit = TurnTriage.maximumQuestionLength
    public static let contextLimit = StructuredActionParser.maximumContextLength
    public static let optionLimit = TurnTriage.maximumOptionLength
    public var text: String
    public var context: String?
    public var options: [String]
    /// ISO 8601 timestamp of `TurnCheck.checkedUpdatedAt`, echoed back when answering an option.
    public var checkedAt: String
    /// Non-nil when an option was already sent with an unknown outcome.
    public var reply: String?

    public init(text: String, context: String? = nil, options: [String] = [], checkedAt: String, reply: String? = nil) {
        self.text = String(text.prefix(Self.textLimit))
        let trimmedContext = context?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.context = trimmedContext.isEmpty ? nil : String(trimmedContext.prefix(Self.contextLimit))
        self.options = Array(options.prefix(TurnTriage.maximumOptions)).map { String($0.prefix(Self.optionLimit)) }
        self.checkedAt = checkedAt
        self.reply = reply.map { String($0.prefix(Self.optionLimit)) }
    }
}
/// The Mac's one answer about where a chat stands (`ChatState`), so clients do not compute their own.
public struct RemoteChatState: Codable, Sendable, Equatable {
    public static let summaryLimit = 300
    /// `waiting`, `progress` or `done`.
    public var section: String
    /// `ChatState.Waiting` or `ChatState.Progress` case name; nil for a done chat.
    public var reason: String?
    /// What the chat waits for, or how its last turn ended.
    public var summary: String?
    /// Concrete question and quick-reply options for `.waiting(.reply)` chats; nil otherwise or on older hosts.
    public var question: RemoteChatQuestion?
    /// The reason has its own card on the page, so the chat is not listed or counted a second time.
    public var ownCard: Bool?
    /// A routine's chat that the sidebar leaves to the project's routines block.
    public var routine: Bool?
    public init(section: String, reason: String? = nil, summary: String? = nil, ownCard: Bool? = nil, routine: Bool? = nil,
                question: RemoteChatQuestion? = nil) {
        self.section = section; self.reason = reason; self.ownCard = ownCard; self.routine = routine; self.question = question
        self.summary = summary.map { String($0.prefix(Self.summaryLimit)) }
    }
}
/// A project's Overview module as clients show it: read-only copies of its data file and its routines.
public struct RemoteOverview: Codable, Sendable, Equatable {
    public struct Card: Codable, Identifiable, Sendable, Equatable {
        public var id: String
        public var kind: String
        public var title: String
        public var summary: String?
        public var body: String?
        /// The body did not fit into `byteLimit` and is only on the Mac.
        public var bodyOnMac: Bool?
        public var url: String?
        public var createdAt: String?
        public var expiresAt: String?
        /// Names the version of the card the user sees (`ProjectOverview.Card.digest`); an action carries it back.
        public var digest: String?
        public var actions: [Action]?
        public var run: Run?
    }
    public struct Action: Codable, Identifiable, Sendable, Equatable {
        public struct Input: Codable, Sendable, Equatable {
            public struct Option: Codable, Identifiable, Sendable, Equatable { public var id: String; public var label: String }
            /// `text` or `choice`.
            public var type: String
            public var prefillsBody: Bool?
            public var required: Bool?
            public var options: [Option]?
        }
        public var id: String
        public var label: String
        /// `primary` or `destructive`; nil for an ordinary button.
        public var style: String?
        public var confirm: Bool?
        /// The user must be able to read the whole body first (`ProjectOverview.Card.usesBody`).
        public var usesBody: Bool?
        public var input: Input?
        /// Why it cannot start from the web: `mac`, `noScript` or `unknown`.
        public var blocker: String?
    }
    /// The card's started action (`OverviewActionRecord`).
    public struct Run: Codable, Sendable, Equatable {
        public var id: String
        public var state: String
        public var label: String
        public var message: String?
        public var chat: String?
    }
    public struct Metrics: Codable, Sendable, Equatable {
        public struct Row: Codable, Sendable, Equatable {
            public var label: String
            public var values: [Double]
        }
        public var title: String?
        public var columns: [String]
        public var rows: [Row]
    }
    public struct Event: Codable, Identifiable, Sendable, Equatable {
        public var id: String
        public var at: String
        public var text: String
        public var tone: String
        public var url: String?
    }
    public struct Routine: Codable, Identifiable, Sendable, Equatable {
        /// `ManagedJob.id`.
        public var id: String
        public var name: String
        public var enabled: Bool
        /// It has no schedule and starts only by hand.
        public var manual: Bool?
        public var next: String?
        /// `JobRunStatus` of the active, waiting or latest run, and when that run ended or started.
        public var status: String?
        public var at: String?
        /// The chat of the latest run that still has one.
        public var chat: String?
        /// The Mac can bring `chat` back when the snapshot does not list it.
        public var canRestoreChat: Bool?
        /// `RoutineRunIndex.Blocker` case name: why it cannot start now.
        public var blocker: String?
        public init(id: String, name: String, enabled: Bool, manual: Bool? = nil, next: String? = nil, status: String? = nil,
                    at: String? = nil, chat: String? = nil, canRestoreChat: Bool? = nil, blocker: String? = nil) {
            self.id = id; self.name = String(name.prefix(120)); self.enabled = enabled; self.manual = manual; self.next = next
            self.status = status; self.at = at; self.chat = chat; self.canRestoreChat = canRestoreChat; self.blocker = blocker
        }
    }
    /// Encoded JSON, per project.
    public static let byteLimit = 48 * 1024
    /// Nil when the project's data could never be read.
    public var generatedAt: String?
    /// Why the newest data file cannot be used (`ProjectOverviewFile.Failure`), with the file or the field it is about.
    public var problem: String?
    public var problemDetail: String?
    public var skippedCards: Int?
    public var skippedEvents: Int?
    public var metricsInvalid: Bool?
    public var cards: [Card]?
    public var metrics: Metrics?
    public var events: [Event]?
    public var routines: [Routine]
    /// The chat that carries out card actions.
    public var handlerChat: String?
    /// Left out to fit into `byteLimit`; they are on the Mac.
    public var droppedCards: Int?
    public var droppedEvents: Int?
    public var droppedRoutines: Int?
    public init(routines: [Routine] = []) { self.routines = routines }
}
public struct RemoteAudioJob: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let stage: String
    public let path: String?
    public init(id: String, stage: String, path: String?) { self.id = id; self.stage = stage; self.path = path }
}
public struct RemoteChat: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var project: String
    public var audioJobs: [RemoteAudioJob]?
    public var title: String
    public var running: Bool
    public var turn: String?
    public var messages: [RemoteMessage]
    public var approvals: [RemoteApproval]
    public var supportsPhotos: Bool?
    public var settings: RemoteChatSettings?
    /// Absent on older hosts. A Claude scheduled-run record accepts no messages from any device.
    public var readOnly: Bool?
    /// The agent running this chat (`RemoteModelOption.codexAgent`, `.claudeAgent`, or `.antigravityAgent`); nil on older hosts and for a chat
    /// whose agent session has not started yet. A string, so a future agent never breaks snapshot decoding.
    public var agent: String?
    /// The running turn's current action ("Bash · npm test") or agent status; nil when idle or on older hosts.
    public var activity: String?
    /// ISO 8601 start of the running turn; nil when idle or on older hosts.
    public var runningSince: String?
    /// ISO 8601 timestamp of the running turn's last observed event; nil when idle or on older hosts.
    public var lastActivityAt: String?
    /// ISO 8601 timestamp when the running turn became stalled on the Mac; nil when progressing, idle, or on older hosts.
    public var stalledSince: String?
    /// Pending questions and tool forms (not approvals); nil on older hosts. At most `RemoteInteraction.chatLimit`.
    public var interactions: [RemoteInteraction]?
    /// The chat's desktop queue in delivery order, at most `RemoteQueuedMessage.chatLimit`; nil on older hosts or when empty.
    public var queue: [RemoteQueuedMessage]?
    /// All queued messages, when more than `queue` lists.
    public var queueCount: Int?
    /// The queue waits for the user on the Mac (after a stop or a failed turn); new messages join it and wait too.
    public var queuePaused: Bool?
    /// `QueueWaitReasonCode` of a queue that does not move, or `worktreeMissing`; nil otherwise and on older hosts.
    public var queueWaitReasonCode: String?
    /// ISO 8601 time since which the queue does not move.
    public var queueWaitingSince: String?
    /// True when the chat's worktree folder is gone: it takes no messages, only `RemoteControl.archiveChat` or a new chat.
    public var worktreeMissing: Bool?
    /// The unsent text of such a chat, without Mac folder paths; at most `worktreeMissingTextLimit` characters.
    public var worktreeMissingText: String?
    public static let worktreeMissingTextLimit = 4000
    /// The Mac accepts `RemoteCommand.queue` for this chat: the message joins the desktop queue and runs after the current turn.
    public var canQueue: Bool?
    /// The Mac accepts `RemoteCommand.interruptAndSend` for the running `turn` now.
    public var canInterrupt: Bool?
    /// True when the user explicitly disabled verify build for this chat (`Chat.skipVerifyBuild == true`).
    public var skipVerifyBuild: Bool?
    /// True when the user opted this chat out of 5-minute idle coordinator auto-replies (`Chat.disableIdleTakeover`); nil on older hosts or ineligible chats.
    public var disableIdleTakeover: Bool?
    /// A web-originated or restored chat (`WebChats`) with full 500-message cloud retention; nil for regular Mac chats
    /// (which also appear on Web and read their full text from `remote_web_messages` when published).
    public var web: Bool?
    /// Messages of this chat whose full text is in `remote_web_messages`: every web chat and the phone's listed chats.
    /// Nil on older hosts and when the cloud holds none; the phone then shows the clipped `messages`.
    public var webMessages: Int?
    /// An archive-search chat; its answers carry `switchboard-chat:<id>` links the web can restore.
    public var chatSearch: Bool?
    /// True for the Overview coordinator, whose handoffs never keep its own model; nil otherwise and on older hosts.
    public var coordinator: Bool?
    /// True for a chat the Overview coordinator started; nil otherwise and on older hosts.
    public var launchedByCoordinator: Bool?
    /// True for the log of a wakeup. It is archived on the Mac but takes messages, and its role is fixed; nil otherwise and on older hosts.
    public var wakeupAudit: Bool?
    /// True when pinned to favorites on the Mac; nil on older hosts.
    public var pinned: Bool?
    /// True when protected from hourly auto-archiving on the Mac; nil on older hosts.
    public var keepActive: Bool?
    /// ISO 8601 last-update timestamp on the Mac; nil on older hosts.
    public var updated: String?
    /// Saved sidebar position within the project on the Mac; nil when unordered or on older hosts.
    public var sidebarOrder: Int?
    /// True when the chat has an unread completion on the Mac; nil when read or on older hosts.
    public var unread: Bool?
    /// Unread completion identifier on the Mac (e.g. `turn:<chat>:<turn>`); nil when read or on older hosts.
    public var unreadCompletionID: String?
    /// Live turn progress digest and checklist while running; absent on older hosts or idle chats.
    public var progress: RemoteTurnProgress?
    /// The chat's latest agent plan, also while idle; nil on older hosts or without a plan.
    public var plan: RemoteChatPlan?
    /// Persistent `/cross-review` stage tracker; stays present across stops and restarts until dismissed.
    public var crossReview: RemoteCrossReview?
    /// Pending handoff confirmation cards staged by `prepare_handoff`; nil on older hosts or when empty.
    public var handoffs: [RemoteHandoffProposal]?
    /// Multi-step `/handoff-plan` tracker associated with this chat (step chat or creator chat); nil on older hosts or when absent.
    public var handoffPlan: RemoteHandoffPlan?
    /// Compact current state of sub-agents in this chat; nil when empty or on older hosts.
    public var subagents: [RemoteSubagent]?
    /// Compact current state of background tasks in this chat; nil when empty or on older hosts.
    public var backgroundTasks: [RemoteBackgroundTask]?
    /// Nil on older hosts.
    public var state: RemoteChatState?
    /// The Mac accepts `RemoteControl.archiveChat` for this chat now; nil on older hosts and for a chat that is never archived this way.
    public var canArchive: Bool?
    /// The work that keeps the chat out of the archive, in the Mac's language; nil when none runs.
    public var archiveBlockReason: String?
    /// The Mac accepts `RemoteControl.deleteChat` for this chat now; nil on older hosts and for a chat that is never deleted this way.
    public var canDelete: Bool?
    /// ISO 8601 time when the Mac continues the chat after a usage limit; nil unless the user scheduled it.
    public var limitContinueAt: String?
    /// True when the chat waits for the app restart; nil otherwise.
    public var restartWaiting: Bool?
    /// ISO 8601 time of the app restart that interrupted the chat's work. Nil while the chat runs or sends, once a later turn
    /// finishes, and on older hosts.
    public var restartInterruptedAt: String?
    /// The chat whose handoff card started this one; nil when there is none, it is not shared, and on older hosts.
    public var handoffParentChatID: String?
    public var handoffParentChatTitle: String?
    /// The latest active chats started from this chat's handoff cards, at most `RemoteHandoffLink.chatLimit`; nil when none or on older hosts.
    public var handoffChildren: [RemoteHandoffLink]?
    /// The card that started this chat since the Mac app's launch, so the client that launched it can open the chat.
    public var handoffProposalID: String?
    /// Context use of the chat; nil on older hosts and until its agent reports token counts.
    public var context: RemoteChatContext?
    /// The latest context compactions, oldest first, at most `RemoteCompactionMarker.chatLimit`; nil when none or on older hosts.
    public var compactions: [RemoteCompactionMarker]?
    /// All user and agent messages of the chat on the Mac, which `chat_history` pages through; nil when none or on older hosts.
    public var totalMessages: Int?
    /// Thinking, actions and plans of the turns that `messages` belong to; nil when none or on older hosts.
    public var turnSummaries: [RemoteTurnSummary]?
    /// True when the running turn is stuck and the Mac accepts `RemoteControl.retryStuckTurn` for it now; nil otherwise.
    public var canRetryStuckTurn: Bool?
    /// True when the idle chat stopped (last turn cancelled) and can be resumed with a one-click Continue action; nil otherwise and on older hosts.
    public var stopped: Bool?
    /// Set while the idle chat stopped on a usage limit; nil otherwise and on older hosts.
    public var limitResume: RemoteLimitResume?
    /// The chat's latest coding workers, newest first; nil when none or on older hosts.
    public var codingWorkers: [RemoteCodingWorker]?
    /// Set while the chat's session is in Google Drive or its restore failed; nil otherwise and on older hosts.
    public var coldSession: RemoteColdSession?
    public static let activityLimit = 160
    public init(id: String, project: String, title: String, running: Bool, messages: [RemoteMessage], approvals: [RemoteApproval], turn: String? = nil) { self.id = id; self.project = project; self.title = title; self.running = running; self.messages = messages; self.approvals = approvals; self.turn = turn; supportsPhotos = true }
    public static var readOnlyNotice: String {
        L10n.text("Запись запуска задания Claude — только для чтения. Чтобы продолжить, начни новый чат.",
                  "A Claude scheduled run record is read-only. Start a new chat to follow up.")
    }
}
extension RemoteChat {
    /// Agent messages that end a reply: the last one before the user's next message, or the chat's last one once the
    /// turn is over. Only these get Copy and Share; the agent's progress notes in between and a model refusal do not.
    public var answerEnds: Set<String> {
        var ends = Set<String>()
        let messages = messages.filter { $0.role != "refusal" }
        for (index, message) in messages.enumerated() where message.role != "user" {
            let next = messages.index(after: index)
            if next < messages.endIndex ? messages[next].role == "user" : !running { ends.insert(message.id) }
        }
        return ends
    }

    /// The chat's messages with the full text the cloud holds (`full`, rows of `remote_web_messages`). Streaming runs
    /// ahead of the table: a complete, longer snapshot text wins, and snapshot messages the table lacks come last.
    public func transcript(full: [RemoteWebMessage]?) -> [RemoteMessage] {
        guard let full, !full.isEmpty else { return messages }
        let latest = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        var result = full.sorted { $0.seq < $1.seq }.map { row -> RemoteMessage in
            let live = latest[row.id]
            let at = live?.at ?? row.at
            let duration = live?.duration ?? row.duration
            if let live, live.truncated != true, live.text.count > row.text.count {
                var merged = live
                merged.at = at
                merged.duration = duration
                return merged
            }
            // The table has no refusal role, so only the snapshot names it.
            var message = RemoteMessage(id: row.id, role: live?.role ?? row.role, text: row.text, origin: row.origin ?? live?.origin, at: at, duration: duration)
            message.truncated = row.truncated
            message.images = row.images ?? live?.images
            message.imageError = live?.imageError ?? row.imageError
            return message
        }
        let known = Set(result.map(\.id))
        result += messages.filter { !known.contains($0.id) }
        return result
    }

    /// Compact elapsed time of the running turn, matching the desktop working row.
    public func elapsed(now: Date = Date()) -> String? {
        guard running, let runningSince, let start = ISO8601DateFormatter().date(from: runningSince) else { return nil }
        let value = now.timeIntervalSince(start)
        guard value.isFinite, value < 1e9 else { return nil }
        let seconds = max(0, Int(value))
        return seconds >= 60
            ? L10n.text("\(seconds / 60) мин \(seconds % 60) с", "\(seconds / 60)m \(seconds % 60)s")
            : L10n.text("\(seconds) с", "\(seconds)s")
    }
}
/// Context use of a `RemoteChat` with the Mac's own percentages and thresholds (`ContextUsageThresholds`).
/// A flag is true or absent.
public struct RemoteChatContext: Codable, Sendable, Equatable {
    /// Share of the window in use; nil while the window is unknown.
    public var percent: Int?
    /// Tokens in use, and the size of the window.
    public var last: Int?
    public var window: Int?
    /// Token totals of the conversation; `cached` is part of `input`.
    public var input: Int?
    public var cached: Int?
    public var cachedPercent: Int?
    public var output: Int?
    public var measuredAt: String
    /// The prompt cache expires `cacheTTL` seconds after this time.
    public var lastRequestAt: String?
    public var cacheTTL: Int?
    public var high: Bool?
    public var suggestCompact: Bool?
    /// The Mac accepts `RemoteControl.compactChat` for this chat now.
    public var canCompact: Bool?
    /// Suggest a new chat for the next task (`HighContextNudgePolicy`), naming `nudgeTokensText` tokens.
    public var nudgeNewChat: Bool?
    public var nudgeTokensText: String?

    /// Nil when the agent reported no token counts.
    public init?(usage: UsageSnapshot?, canCompact: Bool, nudgeNewChat: Bool, nudgeTokensText: String?, formatDate: (Date) -> String) {
        guard let usage, usage.last != nil || usage.window != nil || usage.input != nil || usage.output != nil else { return nil }
        percent = ContextUsageThresholds.percent(usage)
        last = usage.last; window = usage.window
        input = usage.input; cached = usage.cached; output = usage.output
        cachedPercent = ContextUsageThresholds.cachedPercent(usage)
        measuredAt = formatDate(usage.measuredAt)
        lastRequestAt = usage.lastRequestAt.map(formatDate)
        cacheTTL = usage.cacheTTL.flatMap { Int(exactly: $0.rounded()) }
        high = ContextUsageThresholds.isHigh(usage) ? true : nil
        suggestCompact = ContextUsageThresholds.shouldSuggestCompact(usage) ? true : nil
        self.canCompact = canCompact ? true : nil
        self.nudgeNewChat = nudgeNewChat ? true : nil
        self.nudgeTokensText = nudgeNewChat ? nudgeTokensText : nil
    }
}
/// A context compaction in a `RemoteChat`, placed after the message `afterMessageID`.
public struct RemoteCompactionMarker: Codable, Identifiable, Sendable, Equatable {
    public static let chatLimit = 20
    public var id: String
    /// The last user or agent message before the compaction; nil when there is none. The snapshot may no longer list it.
    public var afterMessageID: String?
    /// Context tokens before and after, when known.
    public var before: Int?
    public var after: Int?
    /// `ContextCompaction.trigger`.
    public var trigger: String?
    public var inProgress: Bool?
    public init(id: String, afterMessageID: String? = nil, before: Int? = nil, after: Int? = nil, trigger: String? = nil, inProgress: Bool? = nil) {
        self.id = id; self.afterMessageID = afterMessageID; self.before = before; self.after = after
        self.trigger = trigger; self.inProgress = inProgress
    }
    public static func extract(from items: [TranscriptItem], limit: Int = chatLimit) -> [RemoteCompactionMarker] {
        var markers: [RemoteCompactionMarker] = [], message: String?
        for item in items {
            switch item.kind {
            case _ where RemoteTurnHistory.isMessage(item): message = item.id
            case "compaction":
                markers.append(.init(id: item.id, afterMessageID: message, before: item.compaction?.before, after: item.compaction?.after,
                                     trigger: item.compaction?.trigger, inProgress: item.phase == "inProgress" ? true : nil))
            default: break
            }
        }
        return Array(markers.suffix(limit))
    }
}
/// A bounded live progress snapshot published inside a running `RemoteChat` (optional; ignored by older clients).
public struct RemoteTurnProgress: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable {
        public var title: String
        public var status: String
        public init(title: String, status: String) { self.title = title; self.status = status }
    }
    public struct Checkpoint: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var current: String
        public var done: [String]
        public var next: String?
        public var elapsedSeconds: Int
        public var generatedAt: String
        public init(id: String, current: String, done: [String], next: String? = nil, elapsedSeconds: Int, generatedAt: String) {
            self.id = id; self.current = current; self.done = done; self.next = next
            self.elapsedSeconds = elapsedSeconds; self.generatedAt = generatedAt
        }
    }
    public var turnID: String
    public var current: String?
    public var done: [String]
    public var next: String?
    public var updatedAt: String?
    public var startedAt: String?
    public var activeTool: String?
    public var refreshing: Bool?
    public var model: String?
    public var steps: [Step]?
    public var history: [Checkpoint]?

    public init(turnID: String, current: String? = nil, done: [String] = [], next: String? = nil,
                updatedAt: String? = nil, startedAt: String? = nil, activeTool: String? = nil,
                refreshing: Bool? = nil, model: String? = nil,
                steps: [Step]? = nil, history: [Checkpoint]? = nil) {
        self.turnID = turnID; self.current = current; self.done = done; self.next = next
        self.updatedAt = updatedAt; self.startedAt = startedAt; self.activeTool = activeTool
        self.refreshing = refreshing; self.model = model
        self.steps = steps; self.history = history
    }

    public init(state: TurnProgressState, formatDate: (Date) -> String) {
        let latest = state.latest
        let remoteSteps = state.steps.prefix(TurnProgressBuffer.maxSteps).map {
            Step(title: String($0.title.prefix(160)), status: $0.remoteStatus)
        }
        let remoteHistory = state.history.suffix(TurnProgress.maxRemoteHistoryEntries).map { entry in
            Checkpoint(id: entry.id, current: String(entry.currentStep.prefix(TurnProgress.maxCurrentChars)),
                       done: entry.done.prefix(TurnProgress.maxDoneItems).map { String($0.prefix(TurnProgress.maxDoneItemChars)) },
                       next: entry.nextStep.map { String($0.prefix(TurnProgress.maxNextChars)) },
                       elapsedSeconds: entry.elapsedSeconds, generatedAt: formatDate(entry.generatedAt))
        }
        self.init(
            turnID: state.turnID,
            current: latest.map { String($0.currentStep.prefix(TurnProgress.maxCurrentChars)) },
            done: latest?.done.prefix(TurnProgress.maxDoneItems).map { String($0.prefix(TurnProgress.maxDoneItemChars)) } ?? [],
            next: latest?.nextStep.map { String($0.prefix(TurnProgress.maxNextChars)) },
            updatedAt: latest.map { formatDate($0.generatedAt) },
            startedAt: formatDate(state.startedAt),
            activeTool: state.activeToolTitle.map { String($0.prefix(140)) },
            refreshing: state.isRefreshing ? true : nil,
            model: latest?.model,
            steps: remoteSteps.isEmpty ? nil : Array(remoteSteps),
            history: remoteHistory.isEmpty ? nil : Array(remoteHistory)
        )
    }
}
/// The bounded latest agent plan of a `RemoteChat` (optional; ignored by older clients).
public struct RemoteChatPlan: Codable, Sendable, Equatable {
    public struct Step: Codable, Sendable, Equatable {
        public var title: String
        /// `AgentPlan.Entry.Status.remoteStatus`; a string, so a future status never breaks snapshot decoding.
        public var status: String
        public init(title: String, status: String) { self.title = title; self.status = status }
    }
    public static let maxSteps = 30
    public static let maxTitleChars = 200
    public static let maxExplanationChars = 400
    public var turnID: String?
    public var explanation: String?
    public var steps: [Step]

    /// Nil when the plan has no titled step, so a cleared plan disappears.
    public init?(plan: AgentPlan, turnID: String? = nil) {
        let titled = plan.entries.lazy.compactMap { entry -> Step? in
            let title = entry.content.trimmingCharacters(in: .whitespacesAndNewlines)
            return title.isEmpty ? nil : Step(title: String(title.prefix(Self.maxTitleChars)), status: entry.status.remoteStatus)
        }
        steps = Array(titled.prefix(Self.maxSteps))
        guard !steps.isEmpty else { return nil }
        self.turnID = turnID
        let note = plan.explanation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        explanation = note.isEmpty ? nil : String(note.prefix(Self.maxExplanationChars))
    }
}
/// A bounded cross-review progress snapshot published inside `RemoteChat` (optional; ignored by older clients).
public struct RemoteCrossReview: Codable, Sendable, Equatable {
    public struct Stage: Codable, Sendable, Equatable {
        public var kind: String
        public var status: String
        public var startedAt: String?
        public var finishedAt: String?
        public var summary: String?
        public var error: String?
        public var model: String?
        public var modelTitle: String?
        public var effort: String?

        public init(kind: String, status: String, startedAt: String? = nil, finishedAt: String? = nil,
                    summary: String? = nil, error: String? = nil, model: String? = nil,
                    modelTitle: String? = nil, effort: String? = nil) {
            self.kind = kind; self.status = status; self.startedAt = startedAt; self.finishedAt = finishedAt
            self.summary = summary; self.error = error; self.model = model
            self.modelTitle = modelTitle; self.effort = effort
        }
    }

    public struct Round: Codable, Sendable, Equatable, Identifiable {
        public var id: Int { number }
        public var number: Int
        public var reviewerModel: String?
        public var reviewerModelTitle: String?
        public var reviewerEffort: String?
        public var draft: Stage
        public var review: Stage
        public var feedback: Stage

        public init(number: Int, reviewerModel: String? = nil, reviewerModelTitle: String? = nil,
                    reviewerEffort: String? = nil, draft: Stage, review: Stage, feedback: Stage) {
            self.number = number; self.reviewerModel = reviewerModel
            self.reviewerModelTitle = reviewerModelTitle; self.reviewerEffort = reviewerEffort
            self.draft = draft; self.review = review; self.feedback = feedback
        }
    }

    public var id: String
    public var task: String
    public var totalRounds: Int
    public var currentRound: Int
    public var status: String
    public var authorModel: String?
    public var authorModelTitle: String?
    public var authorEffort: String?
    public var defaultReviewerModel: String
    public var defaultReviewerModelTitle: String
    public var defaultReviewerEffort: String
    public var startedAt: String
    public var updatedAt: String
    public var finishedAt: String?
    public var pauseReason: String?
    public var finalSummary: String?
    public var resumable: Bool
    /// The Mac accepts `RemoteControl.stopCrossReview` now; nil otherwise and on older hosts.
    public var canStop: Bool?
    public var rounds: [Round]

    public init(state: CrossReviewState, canStop: Bool = false, formatDate: (Date) -> String, modelTitle: (String) -> String) {
        func mapStage(_ stage: CrossReviewStage) -> Stage {
            Stage(
                kind: stage.kind.rawValue,
                status: stage.status.rawValue,
                startedAt: stage.startedAt.map(formatDate),
                finishedAt: stage.finishedAt.map(formatDate),
                summary: stage.summary.map { String($0.prefix(CrossReviewState.maxSummaryChars)) },
                error: stage.error.map { String($0.prefix(CrossReviewState.maxErrorChars)) },
                model: stage.model,
                modelTitle: stage.model.map(modelTitle),
                effort: stage.effort
            )
        }
        self.id = state.id
        self.task = String(state.task.prefix(CrossReviewState.maxTaskChars))
        self.totalRounds = state.totalRounds
        self.currentRound = state.currentRound
        self.status = state.status.rawValue
        self.authorModel = state.authorModel
        self.authorModelTitle = state.authorModel.map(modelTitle)
        self.authorEffort = state.authorEffort
        self.defaultReviewerModel = state.defaultReviewerModel
        self.defaultReviewerModelTitle = modelTitle(state.defaultReviewerModel)
        self.defaultReviewerEffort = state.defaultReviewerEffort
        self.startedAt = formatDate(state.startedAt)
        self.updatedAt = formatDate(state.updatedAt)
        self.finishedAt = state.finishedAt.map(formatDate)
        self.pauseReason = state.pauseReason.map { String($0.prefix(CrossReviewState.maxErrorChars)) }
        self.finalSummary = state.finalSummary.map { String($0.prefix(CrossReviewState.maxSummaryChars)) }
        self.resumable = state.isResumable
        self.canStop = canStop ? true : nil
        self.rounds = state.rounds.map { round in
            Round(
                number: round.number,
                reviewerModel: round.reviewerModel,
                reviewerModelTitle: round.reviewerModel.map(modelTitle),
                reviewerEffort: round.reviewerEffort,
                draft: mapStage(round.draft),
                review: mapStage(round.review),
                feedback: mapStage(round.feedback)
            )
        }
    }
}
/// A bounded generated-image preview. Contains bytes, never a local path or remote URL.
public struct RemoteMessageImage: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var mimeType: String
    public var data: String
    /// Opaque 64-bit FNV-1a hex digests of normalized Markdown targets (`![alt](href)` or `[label](href)`)
    /// that resolved to this image, so Web can render inline local images without exposing host paths.
    public var refs: [String]?
    /// `data` is the poster frame of a video; its bytes travel only as an `original:` answer.
    public var video: Bool?
    public init(id: String, name: String, mimeType: String, data: String, refs: [String]? = nil, video: Bool? = nil) {
        self.id = id; self.name = name; self.mimeType = mimeType; self.data = data; self.refs = refs; self.video = video
    }
    /// Opaque 16-char lowercase hex FNV-1a 64-bit hash of a normalized Markdown target.
    public static func refHash(_ source: String) -> String {
        var normalized = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("<"), normalized.hasSuffix(">"), normalized.count >= 2 {
            normalized = String(normalized.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        normalized = normalized.removingPercentEncoding ?? normalized
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in normalized.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(format: "%016llx", hash)
    }
}
public struct RemoteMessage: Codable, Identifiable, Sendable, Equatable {
    /// Phone history keeps at most this many characters per message.
    public static let textLimit = 2000
    public var id: String
    /// `user`, `assistant` or `refusal` (the model declined to answer).
    public var role: String
    public var text: String
    /// Set when the Mac cut the message at `textLimit`; absent on older hosts.
    public var truncated: Bool?
    public var images: [RemoteMessageImage]?
    public var imageError: Bool?
    /// Who wrote a user message; nil means the user or an older host.
    public var origin: MessageOrigin?
    /// ISO 8601 timestamp of the message (reply completion time or turn start time); nil when unknown or on older hosts.
    public var at: String?
    /// Elapsed turn duration in whole seconds for assistant replies; nil when unknown or on older hosts.
    public var duration: Int?
    public init(id: String, role: String, text: String, origin: MessageOrigin? = nil, at: String? = nil, duration: Int? = nil) {
        self.id = id; self.role = role; self.text = text; self.origin = origin; self.at = at; self.duration = duration
    }
    /// Clips the full message text to the phone limit and records whether anything was cut.
    public init(id: String, role: String, fullText: String, origin: MessageOrigin? = nil, at: String? = nil, duration: Int? = nil) {
        self.init(id: id, role: role, text: Self.clip(fullText), origin: origin, at: at, duration: duration)
        if fullText.count > Self.textLimit { truncated = true }
    }
    /// Appends streamed text within the limit.
    public mutating func append(_ more: String) {
        guard truncated != true else { return }
        let combined = text + more
        text = Self.clip(combined)
        if combined.count > Self.textLimit { truncated = true }
    }
    /// Resolves `(at, duration)` for each visible user/assistant message in order.
    /// Uses `timing.completedAt` for final replies, `createdAt` for user and intermediate agent stage messages,
    /// and falls back to turn start times for older transcripts that predate `createdAt`.
    public static func resolveTimestamps(
        for messages: [TranscriptItem],
        running: Bool = false,
        runningTurnID: String? = nil,
        runningSince: Date? = nil,
        formatDate: (Date) -> String
    ) -> [(at: String?, duration: Int?)] {
        var turnStartByID: [String: Date] = [:]
        for item in messages {
            if let turnID = item.turnID, let startedAt = item.timing?.startedAt, turnStartByID[turnID] == nil {
                turnStartByID[turnID] = startedAt
            }
        }
        if running, let runningTurnID, let runningSince, turnStartByID[runningTurnID] == nil {
            turnStartByID[runningTurnID] = runningSince
        }
        return messages.enumerated().map { index, item in
            if item.kind != "user" {
                let date = item.timing?.completedAt ?? item.createdAt
                return (date.map(formatDate), item.timing?.resolvedDurationSeconds)
            }
            var nextTurnStart: Date?
            var cursor = index + 1
            while cursor < messages.count && messages[cursor].kind != "user" {
                if let startedAt = messages[cursor].timing?.startedAt {
                    nextTurnStart = startedAt
                    break
                }
                cursor += 1
            }
            let date = item.createdAt
                ?? item.turnID.flatMap { turnStartByID[$0] }
                ?? nextTurnStart
                ?? (running && cursor == messages.count ? runningSince : nil)
            return (date.map(formatDate), nil)
        }
    }
    private static let orderedListRegex = try! NSRegularExpression(pattern: #"\d{1,3}[.)] "#)
    private static let sentenceBoundaryRegex = try! NSRegularExpression(pattern: #"[.!?…](?=\s)"#)

    /// Cuts at the last whole Markdown block that fits, never inside a code fence or table.
    /// Falls back to a sentence or word boundary (closing an open fence), then to a hard cut.
    public static func clip(_ text: String, limit: Int = textLimit) -> String {
        guard text.count > limit else { return text }
        let head = String(text.prefix(limit))
        let lines = head.split(separator: "\n", omittingEmptySubsequences: false)
        func fence(_ line: Substring) -> Bool {
            let value = line.drop { $0 == " " }
            return value.hasPrefix("```") || value.hasPrefix("~~~")
        }
        func table(_ line: Substring) -> Bool { line.drop { $0 == " " }.hasPrefix("|") }
        func blockStart(_ line: Substring) -> Bool {
            let value = line.drop { $0 == " " }
            if value.isEmpty || value.hasPrefix("#") || value.hasPrefix(">") || fence(line) || table(line) { return true }
            if ["- ", "* ", "+ "].contains(where: value.hasPrefix) { return true }
            return Self.orderedListRegex.firstMatch(in: head, options: .anchored, range: NSRange(value.startIndex..<value.endIndex, in: head)) != nil
        }
        // Character offsets where a line ends and the next one starts a new block outside a fence.
        var inFence = false, offset = 0, block: Int?
        var fences: [(end: Int, open: Bool)] = []
        for (index, line) in lines.enumerated() {
            if fence(line) { inFence.toggle() }
            offset += line.count
            fences.append((offset, inFence))
            if index + 1 < lines.count {
                let next = lines[index + 1]
                if !inFence, blockStart(next), !(table(line) && table(next)), offset >= limit * 2 / 5 { block = offset }
            }
            offset += 1
        }
        if let block {
            return String(head.prefix(block)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let minimum = head.index(head.startIndex, offsetBy: limit * 2 / 5)
        let sentence = Self.sentenceBoundaryRegex.matches(in: head, range: NSRange(minimum..., in: head)).last
            .flatMap { Range($0.range, in: head)?.upperBound }
        let word = head[minimum...].lastIndex(where: \.isWhitespace)
        guard let cut = sentence ?? word else { return head }
        var result = String(head[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
        let position = head.distance(from: head.startIndex, to: cut)
        if fences.last(where: { $0.end < position })?.open == true { result += "\n```" }
        return result
    }
}
public struct RemoteApproval: Codable, Identifiable, Sendable, Equatable {
    /// Longer details are cut, and a request the phone cannot show whole cannot be approved from it.
    public static let detailsLimit = 32_000
    public var id: String
    public var details: String
    public var canAllow: Bool
    /// A persistent project settings request rather than a one-time tool approval. Absent on older hosts.
    public var projectSettings: Bool?
    /// The Mac accepts `RemoteCommand.allowTurnDecision` for this request: this and later requests of the same tool
    /// until the turn ends, as the desktop's "Allow for this turn". Absent on older hosts.
    public var canAllowTurn: Bool?
    /// The Mac accepts `RemoteCommand.allowChatDecision`: the desktop's "Allow in this chat". Absent on older hosts.
    public var canAllowChat: Bool?
    /// Why the agent asks, in its own words: data, cut at `reasonLimit`. Absent on older hosts.
    public static let reasonLimit = 2_000
    public var reason: String?
    /// Why the Mac asks although the project allows similar commands, in Russian and in English.
    public var explanation: String?
    public var explanationEn: String?
    /// `details` is only the start of a request of `detailsLength` characters; `RemoteApprovalDetail` has the rest.
    public var detailsTruncated: Bool?
    public var detailsLength: Int?
    /// For cut details: the Mac accepts `RemoteCommand.allowFull` with the digest of the whole text. `canAllowTurn` and `canAllowChat` then
    /// name the wider scopes that need the same digest.
    public var canAllowAfterLoad: Bool?
    /// The parts of a settings request (`projectSettings`). Nil for tool approvals and on older hosts.
    public var settingsProposal: RemoteSettingsProposalPayload?
    public init(id: String, details: String, canAllow: Bool, projectSettings: Bool? = nil) {
        self.id = id; self.details = details; self.canAllow = canAllow; self.projectSettings = projectSettings
    }
    /// A tool approval whose details are cut at `detailsLimit`; a cut one is allowed only with the digest of the whole text.
    public init(id: String, fullDetails: String, canAllow: Bool, canAllowTurn: Bool, canAllowChat: Bool) {
        let whole = fullDetails.count <= Self.detailsLimit
        self.init(id: id, details: String(fullDetails.prefix(Self.detailsLimit)), canAllow: canAllow && whole)
        if canAllow && canAllowTurn { self.canAllowTurn = true }
        if canAllow && canAllowChat { self.canAllowChat = true }
        if !whole { detailsTruncated = true; detailsLength = fullDetails.count; canAllowAfterLoad = canAllow }
    }
}
/// One changed setting of a request, in the language of the Mac. Values are data.
public struct RemoteSettingsProposalItem: Codable, Sendable, Equatable {
    /// `app` or `project`.
    public var scope: String
    public var projectID: String?
    public var projectName: String?
    /// Stable identifier of the setting, independent of the language.
    public var field: String
    public var label: String
    public var before: String
    public var after: String
    /// `SettingsProposalRisk` raw value.
    public var risk: String
    public init(_ item: SettingsProposalDiffItem) {
        scope = item.scope.rawValue; projectID = item.projectID?.uuidString; projectName = item.projectName
        field = item.field; label = item.label; before = item.before; after = item.after; risk = item.risk.rawValue
    }
}
public struct RemoteSettingsProposalPayload: Codable, Sendable, Equatable {
    /// With `digest`, names the request in a `DirectSettingsProposalTarget`.
    public var handle: String
    public var digest: String
    /// `SettingsProposalRisk` raw value, computed by the Mac.
    public var risk: String
    /// Approving needs `DirectDangerousAction.applySettingsProposal`; declining works over every connection.
    public var directRequired: Bool
    public var reason: String?
    /// Like `RemoteApproval.details`, cut for a request too long to approve remotely.
    public var items: [RemoteSettingsProposalItem]
    public var skipped: [String]?
    public init(handle: String, digest: String, risk: String, directRequired: Bool, reason: String? = nil, items: [RemoteSettingsProposalItem], skipped: [String]? = nil) {
        self.handle = handle; self.digest = digest; self.risk = risk; self.directRequired = directRequired
        self.reason = reason; self.items = items; self.skipped = skipped
    }
}
/// Cuts a long text into live packets. Offsets count characters.
enum RemoteTextPage {
    /// The JSON of the longest page from `offset` that fits into `limit` bytes; `page` gets its text and the offset of the next one,
    /// nil on the last. Nil for an offset outside the text, and when not even one character fits.
    static func encode(_ text: String, offset: Int, total: Int, limit: Int, page: (_ part: String, _ next: Int?) -> some Encodable) -> String? {
        guard offset >= 0, offset < total || (offset == 0 && total == 0) else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let rest = text.dropFirst(offset)
        var length = min(limit, total - offset)
        repeat {
            let next = offset + length
            guard let data = try? encoder.encode(page(String(rest.prefix(length)), next < total ? next : nil)) else { return nil }
            if data.count <= limit { return String(decoding: data, as: UTF8.self) }
            length = length * 3 / 4
        } while length > 0
        return nil
    }
}
/// On-demand page (`kind: "approval_detail"`) of the whole text of a tool approval that the snapshot cut. It never goes to the cloud database.
public struct RemoteApprovalDetail: Codable, Sendable, Equatable {
    public static let maxEncodedBytes = 32_768
    public var chat: String
    public var approval: String
    public var offset: Int
    public var text: String
    /// `offset` of the next page; nil on the last one.
    public var nextOffset: Int?
    public var totalChars: Int
    /// `RemoteQueuedMessage.textHash` of the whole text, only on the last page: a client that has it was sent everything.
    public var digest: String?
    /// The approval no longer waits.
    public var notFound: Bool?
    /// The JSON of one page of `details`, or of `notFound` without them; nil for an offset outside the text.
    public static func encodedJSON(chat: String, approval: String, details: String?, offset: Int) -> String? {
        let total = details?.count ?? 0
        return RemoteTextPage.encode(details ?? "", offset: details == nil ? 0 : offset, total: total, limit: maxEncodedBytes) { part, next in
            Self(chat: chat, approval: approval, offset: offset, text: part, nextOffset: next, totalChars: total,
                 digest: next == nil ? details.map(RemoteQueuedMessage.textHash) : nil, notFound: details == nil ? true : nil)
        }
    }
}
/// On-demand page (`kind: "interaction_detail"`) of a form that is too large for the snapshot. The joined `chunk`s are the JSON of a
/// `RemoteInteraction` without limits. It never goes to the cloud database, and a form with a secret field is never sent.
public struct RemoteInteractionDetail: Codable, Sendable, Equatable {
    public static let maxEncodedBytes = 32_768
    public var chat: String
    public var interaction: String
    public var offset: Int
    public var chunk: String
    /// `offset` of the next page; nil on the last one.
    public var nextOffset: Int?
    public var totalChars: Int
    /// `RemoteQueuedMessage.textHash` of the whole JSON, only on the last page; `RemoteControl.answerInteraction` sends it back.
    public var digest: String?
    /// The request no longer waits, or it can be answered only on the Mac.
    public var notFound: Bool?
    /// The JSON of one page of `form`, or of `notFound` without it; nil for an offset outside the text.
    public static func encodedJSON(chat: String, interaction: String, form: String?, offset: Int) -> String? {
        let total = form?.count ?? 0
        return RemoteTextPage.encode(form ?? "", offset: form == nil ? 0 : offset, total: total, limit: maxEncodedBytes) { part, next in
            Self(chat: chat, interaction: interaction, offset: offset, chunk: part, nextOffset: next, totalChars: total,
                 digest: next == nil ? form.map(RemoteQueuedMessage.textHash) : nil, notFound: form == nil ? true : nil)
        }
    }
}
/// A pending structured question or tool form, as the desktop's request card shows it. Approvals stay in `RemoteApproval`.
/// Agent text is data. When the phone cannot show the request faithfully, `canAnswer` is false and `macOnly` says why:
/// the phone then shows "answer on the Mac" instead of a reduced form.
public struct RemoteInteraction: Codable, Identifiable, Sendable, Equatable {
    public enum Kind: String, Sendable { case questions, form, link, unsupported }
    /// Why the request can be answered only on the Mac. Codes stay stable; `message` owns the wording.
    public enum MacOnly: String, Sendable, CaseIterable {
        /// A field asks for a secret; secrets never pass through the cloud queue.
        case secret
        /// Text or option lists exceed the phone limits; a shortened form could send a different answer.
        case tooLarge
        /// The tool's form uses restrictions the app does not support (the desktop can only decline it).
        case unsupported
        /// The tool asks to finish an action on its web page, next to the Mac's session.
        case link
        /// The cloud schema or the Mac app predates phone answers.
        case setup
        public func message(language: AppLanguage = L10n.language) -> String {
            switch self {
            case .secret: L10n.text("Запрос просит секрет. Ответь на Mac: секреты не передаются через облако.", "The request asks for a secret. Answer on the Mac: secrets are never sent through the cloud.", language: language)
            case .tooLarge: L10n.text("Запрос слишком длинный для телефона. Ответь на Mac.", "The request is too long for the phone. Answer on the Mac.", language: language)
            case .unsupported: L10n.text("Такую форму можно только отклонить или заполнить на Mac.", "This form can only be declined here or answered on the Mac.", language: language)
            case .link: L10n.text("Инструмент просит завершить действие на его странице. Сделай это на Mac.", "The tool asks you to finish an action on its page. Do it on the Mac.", language: language)
            case .setup: L10n.text("Чтобы отвечать с телефона, обнови приложение на Mac и схему мобильного доступа в Supabase.", "To answer from the phone, update the Mac app and the Supabase mobile access schema.", language: language)
            }
        }
    }
    public static let chatLimit = 32
    public static let questionLimit = 8, optionLimit = 12
    public static let textLimit = 2000, headerLimit = 200, labelLimit = 300, descriptionLimit = 600, previewLimit = 1500, messageLimit = 4000
    /// All text of one request; above it descriptions and previews are dropped and the request is Mac-only.
    public static let characterBudget = 16_000
    /// One answer value, in UTF-8 bytes.
    public static let answerBytes = 8000
    /// Pending request handle; the answer command carries it in `RemoteCommand.approval`.
    public var id: String
    /// `Kind` raw value; kept a string so a future kind never breaks snapshot decoding.
    public var kind: String
    /// The form's or link's own message; nil for questions.
    public var message: String?
    public var questions: [RemoteQuestion]
    /// The phone may submit `RemoteCommand.answer` for it.
    public var canAnswer: Bool
    /// The phone may submit `RemoteCommand.decline` (the desktop's Decline button). Questions have none, as on the desktop.
    public var canDecline: Bool
    /// `MacOnly` raw value when `canAnswer` is false.
    public var macOnly: String?
    public var kindValue: Kind? { Kind(rawValue: kind) }
    public var macOnlyReason: MacOnly? { macOnly.flatMap(MacOnly.init(rawValue:)) }
    /// What the phone shows instead of a form; a generic Mac hint for codes from newer hosts.
    public var macOnlyMessage: String? {
        guard !canAnswer else { return nil }
        return macOnlyReason?.message() ?? L10n.text("Ответь на Mac.", "Answer on the Mac.")
    }
    public init(id: String, kind: Kind, message: String? = nil, questions: [RemoteQuestion], canAnswer: Bool, canDecline: Bool, macOnly: MacOnly? = nil) {
        self.id = id; self.kind = kind.rawValue; self.message = message; self.questions = questions
        self.canAnswer = canAnswer; self.canDecline = canDecline; self.macOnly = macOnly?.rawValue
    }
    /// Characters of all agent text, for `characterBudget`.
    var characters: Int {
        (message?.count ?? 0) + questions.reduce(0) { total, question in
            total + question.id.count + question.text.count + (question.header?.count ?? 0)
                + question.options.reduce(0) { $0 + $1.label.count + ($1.description?.count ?? 0) + ($1.preview?.count ?? 0) }
        }
    }
    /// Marks the request Mac-only, e.g. while the cloud schema cannot carry answers.
    public mutating func requireMac(_ reason: MacOnly) {
        guard canAnswer else { return }
        canAnswer = false; macOnly = reason.rawValue
    }
    /// The answers the Mac accepts: one value per answered question (an option's exact `label`, or free text where
    /// `allowsOther`), every required question answered, and for `questions` every question. Throws `invalidAnswer`.
    public func validate(answers: [String: String]) throws {
        guard canAnswer, kindValue == .questions || kindValue == .form else { throw RemoteFailure.invalidCommand }
        let ids = Set(questions.map(\.id))
        guard Set(answers.keys).isSubset(of: ids), kindValue != .questions || Set(answers.keys) == ids else { throw RemoteFailure.invalidAnswer }
        for question in questions {
            let value = answers[question.id]
            let blank = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard !question.required || !blank, (value?.utf8.count ?? 0) <= Self.answerBytes, value?.contains("\0") != true else { throw RemoteFailure.invalidAnswer }
            if let value, !blank, !question.allowsOther, !question.options.isEmpty {
                guard question.options.contains(where: { $0.label == value }) else { throw RemoteFailure.invalidAnswer }
            }
        }
    }
}
public struct RemoteQuestion: Codable, Identifiable, Sendable, Equatable {
    /// The answer key; send it back unchanged.
    public var id: String
    /// Short label shown above the question (Claude and Codex "header"); nil when the agent sent none.
    public var header: String?
    public var text: String
    public var options: [RemoteQuestionOption]
    /// Several options may be chosen. Never true today: the Mac declines multi-select questions before they reach any UI.
    public var multiSelect: Bool?
    /// A free-text answer is accepted besides the options ("Other"), as the desktop's answer field allows.
    public var allowsOther: Bool
    /// The desktop masks the field; such a request is Mac-only.
    public var secret: Bool?
    public var required: Bool
    public init(id: String, header: String? = nil, text: String, options: [RemoteQuestionOption], multiSelect: Bool? = nil,
                allowsOther: Bool = true, secret: Bool? = nil, required: Bool) {
        self.id = id; self.header = header; self.text = text; self.options = options; self.multiSelect = multiSelect
        self.allowsOther = allowsOther; self.secret = secret; self.required = required
    }
}
public struct RemoteQuestionOption: Codable, Sendable, Equatable {
    /// The value sent back when the option is chosen.
    public var label: String
    public var description: String?
    /// Longer agent text (often code) the desktop shows for the selected option.
    public var preview: String?
    public init(label: String, description: String? = nil, preview: String? = nil) { self.label = label; self.description = description; self.preview = preview }
}
/// A chat linked to another one by a handoff.
public struct RemoteHandoffLink: Codable, Identifiable, Sendable, Equatable {
    public static let chatLimit = 20
    public var id: String
    public var title: String
    public var projectID: String?
    public init(id: String, title: String, projectID: String? = nil) { self.id = id; self.title = title; self.projectID = projectID }
}
/// One pending handoff confirmation card staged by `prepare_handoff` on the Mac.
/// Self-contained in `MobileRemote.swift` so the frozen iOS target compiles without `HandoffProposals.swift`.
public struct RemoteHandoffProposal: Codable, Identifiable, Sendable, Equatable {
    public static let chatLimit = 10
    public static let maximumIDLength = 80
    public static let maximumTitleLength = 160
    public static let maximumPromptBytes = 65_536
    public var id: String
    public var targetProjectID: String
    public var targetProjectName: String
    public var title: String
    public var prompt: String
    public var useWorktree: Bool?
    /// ISO 8601 timestamp.
    public var createdAt: String
    /// Default agent tag (`codex`, `claude`, `antigravity`) matching desktop `defaultHandoffAgent(for:)`.
    public var defaultAgent: String?
    /// Optional default model ID (e.g. approved plan step model) for pre-filling Web handoff cards.
    public var defaultModel: String?
    /// Optional default reasoning effort (e.g. approved plan step effort) for pre-filling Web handoff cards.
    public var defaultEffort: String?
    /// Optional default add-on IDs (`mail`, `userChrome`) for pre-filling Web handoff cards; nil inherits project defaults.
    public var defaultRoleAddOns: [String]?
    /// Optional default verify-build opt-out for pre-filling Web handoff cards.
    public var defaultSkipVerifyBuild: Bool?
    /// True when the target project supports verify-build toggling.
    public var supportsVerifyBuild: Bool?
    /// True while the Mac is currently launching this handoff.
    public var launching: Bool?
    /// Optional `/handoff-plan` metadata when this proposal represents a plan step; nil for standalone handoffs or older hosts.
    public var planID: String?
    public var stepID: String?
    public var stepPosition: Int?
    public var totalSteps: Int?
    /// Active 5-second auto-advance countdown remaining seconds and ISO 8601 fire timestamp; nil when no countdown is active.
    public var countdownSeconds: Int?
    public var countdownFireAt: String?
    /// Code of the problem with the default provider or suggested model (`HandoffSuggestedSelectionIssue.code`); launching needs another choice.
    public var selectionIssue: String?
    /// True when the defaults come from a named model or effort, an approval or a manual override, not from remembered settings.
    public var hasSuggestedSelection: Bool?
    /// True when the user collapsed ("Hide") the full card while keeping the proposal open.
    public var hidden: Bool?
    /// The chat that holds the card.
    public var sourceChatID: String?
    public var sourceChatTitle: String?
    /// Report of the plan step before this one; nil for a standalone card and on older hosts.
    public var previousStepSummary: String?
    public var previousStepNotes: String?
    public init(id: String, targetProjectID: String, targetProjectName: String, title: String, prompt: String,
                useWorktree: Bool? = nil, createdAt: String, defaultAgent: String? = nil,
                defaultModel: String? = nil, defaultEffort: String? = nil, defaultRoleAddOns: [String]? = nil,
                defaultSkipVerifyBuild: Bool? = nil, supportsVerifyBuild: Bool? = nil,
                launching: Bool? = nil,
                planID: String? = nil, stepID: String? = nil, stepPosition: Int? = nil, totalSteps: Int? = nil,
                countdownSeconds: Int? = nil, countdownFireAt: String? = nil,
                selectionIssue: String? = nil, hasSuggestedSelection: Bool? = nil, hidden: Bool? = nil,
                sourceChatID: String? = nil, sourceChatTitle: String? = nil,
                previousStepSummary: String? = nil, previousStepNotes: String? = nil) {
        self.id = id
        self.targetProjectID = targetProjectID
        self.targetProjectName = targetProjectName
        self.title = title
        self.prompt = prompt
        self.useWorktree = useWorktree
        self.createdAt = createdAt
        self.defaultAgent = defaultAgent
        self.defaultModel = defaultModel
        self.defaultEffort = defaultEffort
        self.defaultRoleAddOns = defaultRoleAddOns
        self.defaultSkipVerifyBuild = defaultSkipVerifyBuild
        self.supportsVerifyBuild = supportsVerifyBuild
        self.launching = launching
        self.planID = planID
        self.stepID = stepID
        self.stepPosition = stepPosition
        self.totalSteps = totalSteps
        self.countdownSeconds = countdownSeconds
        self.countdownFireAt = countdownFireAt
        self.selectionIssue = selectionIssue
        self.hasSuggestedSelection = hasSuggestedSelection
        self.hidden = hidden
        self.sourceChatID = sourceChatID
        self.sourceChatTitle = sourceChatTitle
        self.previousStepSummary = previousStepSummary
        self.previousStepNotes = previousStepNotes
    }
    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= maximumIDLength && !id.hasPrefix(".") && !id.contains("/") && !id.contains("\\") && !id.contains("..")
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
    }
}
/// User-confirmed launch parameters sent by the Web client in a `handoff-launch:` command.
public struct RemoteHandoffLaunch: Codable, Sendable, Equatable {
    public var id: String
    public var project: String
    public var agent: String
    /// nil inherits the target project's default role.
    public var role: String?
    /// Optional explicit model ID; nil when inheriting default or sent by legacy clients.
    public var model: String?
    /// Optional explicit reasoning effort; nil when inheriting default or sent by legacy clients.
    public var effort: String?
    /// True when the client explicitly confirmed "Project default" (mutually exclusive with `model`/`effort`).
    public var useDefaultModel: Bool?
    /// Optional explicit add-on IDs (`mail`, `userChrome`); nil inherits project/step defaults.
    public var roleAddOns: [String]?
    /// Optional explicit verify-build opt-out; nil inherits step default.
    public var skipVerifyBuild: Bool?
    public var title: String
    public var prompt: String
    public var worktree: Bool?
    public init(id: String, project: String, agent: String, role: String? = nil,
                model: String? = nil, effort: String? = nil, useDefaultModel: Bool? = nil,
                roleAddOns: [String]? = nil, skipVerifyBuild: Bool? = nil,
                title: String, prompt: String, worktree: Bool? = nil) {
        self.id = id
        self.project = project
        self.agent = agent
        self.role = role
        self.model = model
        self.effort = effort
        self.useDefaultModel = useDefaultModel
        self.roleAddOns = roleAddOns
        self.skipVerifyBuild = skipVerifyBuild
        self.title = title
        self.prompt = prompt
        self.worktree = worktree
    }
    static let validRoleAddOnIDs = Set(["mail", "userChrome"])
    static func isValidRoleAddOns(_ addOns: [String]) -> Bool {
        guard addOns.count <= validRoleAddOnIDs.count, Set(addOns).count == addOns.count else { return false }
        return addOns.allSatisfy { validRoleAddOnIDs.contains($0) }
    }
    static func isValidSelectionField(_ value: String, maxBytes: Int) -> Bool {
        guard !value.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && value.utf8.count <= maxBytes
    }
    public func validate() throws {
        guard RemoteHandoffProposal.isValidID(id),
              UUID(uuidString: project) != nil,
              !agent.isEmpty, agent.utf8.count <= 64 else { throw RemoteFailure.invalidCommand }
        if let role {
            guard !role.isEmpty, role.utf8.count <= 200 else { throw RemoteFailure.invalidCommand }
        }
        if useDefaultModel == true && (model != nil || effort != nil) {
            throw RemoteFailure.invalidCommand
        }
        if let model {
            guard Self.isValidSelectionField(model, maxBytes: RemoteCommand.modelBytes) else {
                throw RemoteFailure.invalidCommand
            }
        }
        if let effort {
            guard Self.isValidSelectionField(effort, maxBytes: RemoteCommand.effortBytes) else {
                throw RemoteFailure.invalidCommand
            }
        }
        if let roleAddOns {
            guard Self.isValidRoleAddOns(roleAddOns) else {
                throw RemoteFailure.invalidCommand
            }
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, trimmedTitle.count <= RemoteHandoffProposal.maximumTitleLength,
              !trimmedPrompt.isEmpty, trimmedPrompt.utf8.count <= RemoteHandoffProposal.maximumPromptBytes else {
            throw RemoteFailure.invalidCommand
        }
    }
}
/// One step of a `/handoff-plan` published in `RemoteChat.handoffPlan`.
/// Self-contained in `MobileRemote.swift` so the frozen iOS target compiles without `HandoffPlan.swift`.
public struct RemoteHandoffPlanStep: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var position: Int
    public var title: String
    public var targetProjectID: String
    public var targetProjectName: String
    public var prompt: String
    public var acceptanceCriteria: String?
    public var useWorktree: Bool?
    /// Effective status (`pending | staged | running | preparing | launching | uncertain | completed | skipped | cancelled`).
    public var status: String
    /// What the agent reported for a completed step (`done | not_done`); nil when it reported nothing.
    public var result: String?
    public var chatID: String?
    public var summary: String?
    public var commitSHA: String?
    public var effectiveRoleID: String?
    public var effectiveRoleName: String?
    public var isOperatorRole: Bool?
    public var canStageNext: Bool?
    public var isDismissed: Bool?
    /// Resolved/configured agent tag (`codex`, `claude`, `antigravity`) for this step.
    public var agent: String?
    /// Optional agent-suggested model from `create_handoff_plan`.
    public var suggestedModel: String?
    /// Optional agent-suggested reasoning effort from `create_handoff_plan`.
    public var suggestedEffort: String?
    /// Effective configured model for this step (manual override > approved > valid suggestion; nil = project default).
    public var model: String?
    /// Effective configured reasoning effort for this step (manual override > approved > valid suggestion; nil = project default).
    public var effort: String?
    /// True when the user explicitly overrode the step's model (even if set to project default).
    public var hasModelOverride: Bool?
    /// True when the user explicitly overrode the step's effort (even if set to project default).
    public var hasEffortOverride: Bool?
    /// Explicit user-configured add-ons (`mail`, `userChrome`); nil means inherit the target project's `chatRoleAddOns`.
    public var roleAddOns: [String]?
    /// Effective resolved add-ons (`roleAddOns ?? targetProject.chatRoleAddOns`).
    public var effectiveRoleAddOns: [String]?
    /// Effective verify-build opt-out for this step.
    public var skipVerifyBuild: Bool?
    /// True when the step's target project supports verify-build toggling.
    public var supportsVerifyBuild: Bool?
    /// Code of the problem with the step's default provider or suggested model (`HandoffSuggestedSelectionIssue.code`).
    public var selectionIssue: String?
    /// What the step's agent left for the next step; nil when nothing or on older hosts.
    public var nextStepNotes: String?
    public init(
        id: String,
        position: Int,
        title: String,
        targetProjectID: String,
        targetProjectName: String,
        prompt: String,
        acceptanceCriteria: String? = nil,
        useWorktree: Bool? = nil,
        status: String,
        result: String? = nil,
        chatID: String? = nil,
        summary: String? = nil,
        commitSHA: String? = nil,
        effectiveRoleID: String? = nil,
        effectiveRoleName: String? = nil,
        isOperatorRole: Bool? = nil,
        canStageNext: Bool? = nil,
        isDismissed: Bool? = nil,
        agent: String? = nil,
        suggestedModel: String? = nil,
        suggestedEffort: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        hasModelOverride: Bool? = nil,
        hasEffortOverride: Bool? = nil,
        roleAddOns: [String]? = nil,
        effectiveRoleAddOns: [String]? = nil,
        skipVerifyBuild: Bool? = nil,
        supportsVerifyBuild: Bool? = nil,
        selectionIssue: String? = nil,
        nextStepNotes: String? = nil
    ) {
        self.selectionIssue = selectionIssue
        self.nextStepNotes = nextStepNotes
        self.id = id
        self.position = position
        self.title = title
        self.targetProjectID = targetProjectID
        self.targetProjectName = targetProjectName
        self.prompt = prompt
        self.acceptanceCriteria = acceptanceCriteria
        self.useWorktree = useWorktree
        self.status = status
        self.result = result
        self.chatID = chatID
        self.summary = summary
        self.commitSHA = commitSHA
        self.effectiveRoleID = effectiveRoleID
        self.effectiveRoleName = effectiveRoleName
        self.isOperatorRole = isOperatorRole
        self.canStageNext = canStageNext
        self.isDismissed = isDismissed
        self.agent = agent
        self.suggestedModel = suggestedModel
        self.suggestedEffort = suggestedEffort
        self.model = model
        self.effort = effort
        self.hasModelOverride = hasModelOverride
        self.hasEffortOverride = hasEffortOverride
        self.roleAddOns = roleAddOns
        self.effectiveRoleAddOns = effectiveRoleAddOns
        self.skipVerifyBuild = skipVerifyBuild
        self.supportsVerifyBuild = supportsVerifyBuild
    }
}
/// Active 5-second auto-advance countdown published in `RemoteHandoffPlan.countdown`.
public struct RemoteHandoffPlanCountdown: Codable, Sendable, Equatable {
    public var planID: String
    public var nextStepID: String
    public var nextStepPosition: Int
    public var totalSteps: Int
    public var nextStepTitle: String
    public var targetProjectName: String
    public var proposalID: String
    public var remainingSeconds: Int
    /// ISO 8601 fire timestamp so the Web client can tick smoothly between snapshot refreshes.
    public var fireAt: String
    public var summary: String?
    public var nextStepNotes: String?
    public init(
        planID: String,
        nextStepID: String,
        nextStepPosition: Int,
        totalSteps: Int,
        nextStepTitle: String,
        targetProjectName: String,
        proposalID: String,
        remainingSeconds: Int,
        fireAt: String,
        summary: String? = nil,
        nextStepNotes: String? = nil
    ) {
        self.planID = planID
        self.nextStepID = nextStepID
        self.nextStepPosition = nextStepPosition
        self.totalSteps = totalSteps
        self.nextStepTitle = nextStepTitle
        self.targetProjectName = targetProjectName
        self.proposalID = proposalID
        self.remainingSeconds = remainingSeconds
        self.fireAt = fireAt
        self.summary = summary
        self.nextStepNotes = nextStepNotes
    }
}
/// Multi-step `/handoff-plan` state published in `RemoteChat.handoffPlan`.
public struct RemoteHandoffPlan: Codable, Identifiable, Sendable, Equatable {
    public static let maximumSteps = 15
    /// Plans in `RemoteProject.activePlans` of all projects together.
    public static let snapshotLimit = 30
    /// Longest step text in `RemoteProject.activePlans`, so that the project list stays small.
    public static let compactTextLimit = 500
    public var id: String
    public var title: String
    public var sourceChatID: String
    public var documentPath: String?
    public var completedCount: Int
    public var totalSteps: Int
    public var cancelled: Bool?
    public var finished: Bool?
    /// The user closed the plan on the Mac; `finished` is then true as well, so older clients hide the active controls.
    public var closed: Bool?
    public var autoAdvanceEnabled: Bool?
    public var autoAdvanceOpenChat: Bool?
    public var autoAdvanceAgent: String?
    public var autoAdvanceModel: String?
    public var autoAdvanceEffort: String?
    public var pausedReason: String?
    /// What exactly is unavailable, in the Mac's language; nil when the reason says it all.
    public var pausedDetail: String?
    public var pausedRequiresReapproval: Bool?
    public var pausedIsTransient: Bool?
    public var operatorBlocked: Bool?
    public var planImmutableDigest: String
    public var countdown: RemoteHandoffPlanCountdown?
    public var steps: [RemoteHandoffPlanStep]
    /// The project the current step works in; nil on older hosts.
    public var projectID: String?
    /// Place in the plan queue (`waiting | predecessorFailed | expired`); nil when the plan is not queued.
    public var queueState: String?
    public var queuedAfterPlanID: String?
    /// Title of the plan or chat that must end first; nil when it is not shared.
    public var queuedAfterPlanTitle: String?
    /// The Mac accepts `RemoteCommand.handoffPlanClose` now.
    public var canClose: Bool?
    /// How the steps deliver their work now (`plan_branch | per_step`); nil on older hosts.
    public var deliveryPolicy: String?
    /// The branch the steps share; nil before the first step starts and without `plan_branch`.
    public var planBranch: String?
    /// The Mac accepts `RemoteCommand.handoffPlanDeliveryPolicy` now.
    public var canToggleDeliveryPolicy: Bool?
    public init(
        id: String,
        title: String,
        sourceChatID: String,
        documentPath: String? = nil,
        completedCount: Int,
        totalSteps: Int,
        cancelled: Bool? = nil,
        finished: Bool? = nil,
        closed: Bool? = nil,
        autoAdvanceEnabled: Bool? = nil,
        autoAdvanceOpenChat: Bool? = nil,
        autoAdvanceAgent: String? = nil,
        autoAdvanceModel: String? = nil,
        autoAdvanceEffort: String? = nil,
        pausedReason: String? = nil,
        pausedDetail: String? = nil,
        pausedRequiresReapproval: Bool? = nil,
        pausedIsTransient: Bool? = nil,
        operatorBlocked: Bool? = nil,
        planImmutableDigest: String,
        countdown: RemoteHandoffPlanCountdown? = nil,
        steps: [RemoteHandoffPlanStep],
        projectID: String? = nil,
        queueState: String? = nil,
        queuedAfterPlanID: String? = nil,
        queuedAfterPlanTitle: String? = nil,
        canClose: Bool? = nil,
        deliveryPolicy: String? = nil,
        planBranch: String? = nil,
        canToggleDeliveryPolicy: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.sourceChatID = sourceChatID
        self.documentPath = documentPath
        self.completedCount = completedCount
        self.totalSteps = totalSteps
        self.cancelled = cancelled
        self.finished = finished
        self.closed = closed
        self.autoAdvanceEnabled = autoAdvanceEnabled
        self.autoAdvanceOpenChat = autoAdvanceOpenChat
        self.autoAdvanceAgent = autoAdvanceAgent
        self.autoAdvanceModel = autoAdvanceModel
        self.autoAdvanceEffort = autoAdvanceEffort
        self.pausedReason = pausedReason
        self.pausedDetail = pausedDetail
        self.pausedRequiresReapproval = pausedRequiresReapproval
        self.pausedIsTransient = pausedIsTransient
        self.operatorBlocked = operatorBlocked
        self.planImmutableDigest = planImmutableDigest
        self.countdown = countdown
        self.steps = steps
        self.projectID = projectID
        self.queueState = queueState
        self.queuedAfterPlanID = queuedAfterPlanID
        self.queuedAfterPlanTitle = queuedAfterPlanTitle
        self.canClose = canClose
        self.deliveryPolicy = deliveryPolicy
        self.planBranch = planBranch
        self.canToggleDeliveryPolicy = canToggleDeliveryPolicy
    }
}
/// Per-step selection inside `RemoteHandoffPlanAuto` (`enable` / `reapprove`).
public struct RemoteHandoffPlanAutoStep: Codable, Sendable, Equatable {
    public var stepID: String
    public var agent: String?
    public var model: String?
    public var effort: String?
    public var useDefaultModel: Bool?
    public var roleAddOns: [String]?
    public var skipVerifyBuild: Bool?
    public init(
        stepID: String,
        agent: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        useDefaultModel: Bool? = nil,
        roleAddOns: [String]? = nil,
        skipVerifyBuild: Bool? = nil
    ) {
        self.stepID = stepID.lowercased()
        self.agent = agent
        self.model = model
        self.effort = effort
        self.useDefaultModel = useDefaultModel
        self.roleAddOns = roleAddOns
        self.skipVerifyBuild = skipVerifyBuild
    }
    public func validate() throws {
        guard UUID(uuidString: stepID) != nil else { throw RemoteFailure.invalidCommand }
        if let agent {
            guard !agent.isEmpty, agent.utf8.count <= 64 else { throw RemoteFailure.invalidCommand }
        }
        if useDefaultModel == true && (model != nil || effort != nil) {
            throw RemoteFailure.invalidCommand
        }
        if let model {
            guard RemoteHandoffLaunch.isValidSelectionField(model, maxBytes: RemoteCommand.modelBytes) else {
                throw RemoteFailure.invalidCommand
            }
        }
        if let effort {
            guard RemoteHandoffLaunch.isValidSelectionField(effort, maxBytes: RemoteCommand.effortBytes) else {
                throw RemoteFailure.invalidCommand
            }
        }
        if let roleAddOns {
            guard RemoteHandoffLaunch.isValidRoleAddOns(roleAddOns) else {
                throw RemoteFailure.invalidCommand
            }
        }
    }
}
/// User-confirmed per-step configuration payload sent in a `handoff-plan-step-config:` queue command.
public struct RemoteHandoffPlanStepConfig: Codable, Sendable, Equatable {
    public var planID: String
    public var stepID: String
    public var agent: String?
    public var model: String?
    public var effort: String?
    public var useDefaultModel: Bool?
    public var useDefaultEffort: Bool?
    public var roleAddOns: [String]?
    public var inheritProjectAddOns: Bool?
    public var skipVerifyBuild: Bool?
    public init(
        planID: String,
        stepID: String,
        agent: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        useDefaultModel: Bool? = nil,
        useDefaultEffort: Bool? = nil,
        roleAddOns: [String]? = nil,
        inheritProjectAddOns: Bool? = nil,
        skipVerifyBuild: Bool? = nil
    ) {
        self.planID = planID.lowercased()
        self.stepID = stepID.lowercased()
        self.agent = agent
        self.model = model
        self.effort = effort
        self.useDefaultModel = useDefaultModel
        self.useDefaultEffort = useDefaultEffort
        self.roleAddOns = roleAddOns
        self.inheritProjectAddOns = inheritProjectAddOns
        self.skipVerifyBuild = skipVerifyBuild
    }
    public func validate() throws {
        guard UUID(uuidString: planID) != nil, UUID(uuidString: stepID) != nil else {
            throw RemoteFailure.invalidCommand
        }
        if let agent {
            guard !agent.isEmpty, agent.utf8.count <= 64 else { throw RemoteFailure.invalidCommand }
        }
        if useDefaultModel == true && model != nil {
            throw RemoteFailure.invalidCommand
        }
        if useDefaultEffort == true && effort != nil {
            throw RemoteFailure.invalidCommand
        }
        if inheritProjectAddOns == true && roleAddOns != nil {
            throw RemoteFailure.invalidCommand
        }
        if let model {
            guard RemoteHandoffLaunch.isValidSelectionField(model, maxBytes: RemoteCommand.modelBytes) else {
                throw RemoteFailure.invalidCommand
            }
        }
        if let effort {
            guard RemoteHandoffLaunch.isValidSelectionField(effort, maxBytes: RemoteCommand.effortBytes) else {
                throw RemoteFailure.invalidCommand
            }
        }
        if let roleAddOns {
            guard RemoteHandoffLaunch.isValidRoleAddOns(roleAddOns) else {
                throw RemoteFailure.invalidCommand
            }
        }
    }
}
/// User-confirmed auto-advance control payload sent in a `handoff-plan-auto:` queue command.
public struct RemoteHandoffPlanAuto: Codable, Sendable, Equatable {
    public static let validActions = Set(["enable", "disable", "resume", "reapprove"])
    public var planID: String
    public var action: String
    public var planDigest: String?
    public var agent: String?
    public var model: String?
    public var effort: String?
    /// True when the client explicitly confirmed "Project default" (mutually exclusive with `model`/`effort`).
    public var useDefaultModel: Bool?
    public var roleAddOns: [String]?
    /// Optional per-step overrides confirmed in the auto-advance review panel.
    public var stepSelections: [RemoteHandoffPlanAutoStep]?
    public var openChat: Bool?
    public init(
        planID: String,
        action: String,
        planDigest: String? = nil,
        agent: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        useDefaultModel: Bool? = nil,
        roleAddOns: [String]? = nil,
        stepSelections: [RemoteHandoffPlanAutoStep]? = nil,
        openChat: Bool? = nil
    ) {
        self.planID = planID.lowercased()
        self.action = action
        self.planDigest = planDigest?.lowercased()
        self.agent = agent
        self.model = model
        self.effort = effort
        self.useDefaultModel = useDefaultModel
        self.roleAddOns = roleAddOns
        self.stepSelections = stepSelections
        self.openChat = openChat
    }
    public static func isValidSHA256Hex(_ value: String) -> Bool {
        value.count == 64 && value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39)
                || (scalar.value >= 0x61 && scalar.value <= 0x66)
                || (scalar.value >= 0x41 && scalar.value <= 0x46)
        }
    }
    public func validate() throws {
        guard UUID(uuidString: planID) != nil, Self.validActions.contains(action) else {
            throw RemoteFailure.invalidCommand
        }
        if action == "enable" || action == "reapprove" {
            guard let planDigest, Self.isValidSHA256Hex(planDigest),
                  let agent, !agent.isEmpty, agent.utf8.count <= 64 else {
                throw RemoteFailure.invalidCommand
            }
            if useDefaultModel == true && (model != nil || effort != nil) {
                throw RemoteFailure.invalidCommand
            }
            if let model {
                guard RemoteHandoffLaunch.isValidSelectionField(model, maxBytes: RemoteCommand.modelBytes) else {
                    throw RemoteFailure.invalidCommand
                }
            }
            if let effort {
                guard RemoteHandoffLaunch.isValidSelectionField(effort, maxBytes: RemoteCommand.effortBytes) else {
                    throw RemoteFailure.invalidCommand
                }
            }
            if let roleAddOns {
                guard RemoteHandoffLaunch.isValidRoleAddOns(roleAddOns) else {
                    throw RemoteFailure.invalidCommand
                }
            }
            if let stepSelections {
                guard stepSelections.count <= RemoteHandoffPlan.maximumSteps else {
                    throw RemoteFailure.invalidCommand
                }
                var seen: Set<String> = []
                for step in stepSelections {
                    try step.validate()
                    guard seen.insert(step.stepID.lowercased()).inserted else {
                        throw RemoteFailure.invalidCommand
                    }
                }
            }
        } else if action == "resume" {
            guard let planDigest, Self.isValidSHA256Hex(planDigest),
                  model == nil, effort == nil, useDefaultModel == nil, roleAddOns == nil, stepSelections == nil else {
                throw RemoteFailure.invalidCommand
            }
        } else {
            if let planDigest {
                guard Self.isValidSHA256Hex(planDigest) else { throw RemoteFailure.invalidCommand }
            }
            guard model == nil, effort == nil, useDefaultModel == nil, roleAddOns == nil, stepSelections == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if let agent {
            guard !agent.isEmpty, agent.utf8.count <= 64 else { throw RemoteFailure.invalidCommand }
        }
    }
}
/// Manual fallback payload sent in a `handoff-plan-stage-next:` queue command.
public struct RemoteHandoffPlanStageNext: Codable, Sendable, Equatable {
    public static let maximumSummaryBytes = 2_048
    public var planID: String
    public var stepID: String
    public var summary: String?
    public init(planID: String, stepID: String, summary: String? = nil) {
        self.planID = planID.lowercased()
        self.stepID = stepID.lowercased()
        self.summary = summary
    }
    public func validate() throws {
        guard UUID(uuidString: planID) != nil, UUID(uuidString: stepID) != nil else {
            throw RemoteFailure.invalidCommand
        }
        if let summary {
            guard summary.utf8.count <= Self.maximumSummaryBytes, !summary.contains("\0") else {
                throw RemoteFailure.invalidCommand
            }
        }
    }
}
/// Payload of a `handoff-plan-step-action:` queue command. The Mac accepts a repeated action and does nothing; no action launches a step.
public struct RemoteHandoffPlanStepAction: Codable, Sendable, Equatable {
    /// Clears an unconfirmed launch and stages the step's card again.
    public static let resetUncertain = "reset_uncertain"
    /// Brings back the dismissed card of a step.
    public static let restoreDismissed = "restore_dismissed"
    public static let skip = "skip"
    public static let unskip = "unskip"
    public var planID: String
    public var stepID: String
    public var action: String
    public init(planID: String, stepID: String, action: String) {
        self.planID = planID.lowercased(); self.stepID = stepID.lowercased(); self.action = action
    }
    public func validate() throws {
        guard UUID(uuidString: planID) != nil, UUID(uuidString: stepID) != nil,
              [Self.resetUncertain, Self.restoreDismissed, Self.skip, Self.unskip].contains(action) else { throw RemoteFailure.invalidCommand }
    }
}
/// Payload of a `handoff-plan-delivery-policy:` queue command.
public struct RemoteHandoffPlanDeliveryPolicy: Codable, Sendable, Equatable {
    /// All steps work in one branch and checkout.
    public static let planBranch = "plan_branch"
    /// Each step delivers its own work.
    public static let perStep = "per_step"
    public var planID: String
    public var deliveryPolicy: String
    public init(planID: String, deliveryPolicy: String) {
        self.planID = planID.lowercased(); self.deliveryPolicy = deliveryPolicy
    }
    public func validate() throws {
        guard UUID(uuidString: planID) != nil, [Self.planBranch, Self.perStep].contains(deliveryPolicy) else { throw RemoteFailure.invalidCommand }
    }
}
/// One message waiting in a chat's desktop queue.
public struct RemoteQueuedMessage: Codable, Identifiable, Sendable, Equatable {
    public static let chatLimit = 10
    public static let textLimit = 500
    /// Desktop queue identity (not a command ID).
    public var id: String
    public var text: String
    public var truncated: Bool?
    /// The phone command that queued it; nil for messages typed on the Mac or queued by the app.
    public var command: String?
    /// The Mac is sending it now or chose it for "Interrupt and send"; it can no longer change.
    public var claimed: Bool?
    /// Who wrote it; nil means the user or an older host.
    public var origin: MessageOrigin?
    public init(id: String, text: String, command: String? = nil, claimed: Bool? = nil, origin: MessageOrigin? = nil) {
        self.id = id; self.command = command; self.claimed = claimed; self.origin = origin
        self.text = String(text.prefix(Self.textLimit))
        if text.count > Self.textLimit { truncated = true }
    }
    /// SHA-256 of the UTF-8 text in lowercase hex: the version of a message that a full-text edit started from.
    public static func textHash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
/// On-demand full text (`kind: "queue_detail"`) of one queued message. `truncated` means that the text does not fit
/// one live packet, so it is left out and the message can be edited only on the Mac.
public struct RemoteQueuedMessageDetail: Codable, Sendable, Equatable {
    public static let maxTextBytes = 40_000
    /// The web client drops a longer live payload (`maxLiveJSONBytes`).
    public static let maxEncodedBytes = 48_000
    public var id: String?
    public var text: String?
    public var baseHash: String?
    public var truncated: Bool?
    public var notFound: Bool?
    /// `text` is the message's full text; nil when it is no longer in the queue.
    public init(id: String, text: String?) {
        self.id = id
        guard let text else { notFound = true; return }
        guard text.utf8.count <= Self.maxTextBytes else { truncated = true; return }
        self.text = text
        baseHash = RemoteQueuedMessage.textHash(text)
    }
    /// JSON escapes can make a text within `maxTextBytes` too long for a packet; such a text is reported as `truncated`.
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        if let data = try? encoder.encode(self), data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
        return #"{"truncated":true}"#
    }
}
/// On-demand page (`kind: "queue_list"`) of a chat's desktop queue, in delivery order; the snapshot has only its start.
/// It never goes to the cloud database.
public struct RemoteQueueList: Codable, Sendable, Equatable {
    public static let pageSize = 50
    public static let maxEncodedBytes = 32_768
    public var chat: String
    /// Position of the first message of this page in the queue.
    public var offset: Int
    public var items: [RemoteQueuedMessage]
    /// All messages of the queue.
    public var total: Int
    /// `offset` of the next page; nil on the last one.
    public var nextOffset: Int?
    public init(chat: String, offset: Int, items: [RemoteQueuedMessage], total: Int) {
        self.chat = chat; self.offset = offset; self.items = items; self.total = total
        updateNextOffset()
    }
    private mutating func updateNextOffset() {
        let end = offset + items.count
        nextOffset = end < total && !items.isEmpty ? end : nil
    }
    /// Moves messages from the end to the next page until this one fits one live packet.
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var page = self
        while let data = try? encoder.encode(page) {
            if data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
            guard !page.items.isEmpty else { break }
            page.items.removeLast()
            page.updateNextOffset()
        }
        return #"{"chat":"","offset":0,"items":[],"total":0}"#
    }
}
/// On-demand source of one backlog decision (`kind: "backlog_detail"`). It never goes to the cloud database.
/// Only `project` and `item` are set when the decision no longer waits.
public struct RemoteBacklogDetail: Codable, Sendable, Equatable {
    public static let maxEncodedBytes = 32 * 1024
    public var project: String
    /// The backlog item's key.
    public var item: String
    public var summary: String?
    /// The item's full text in the backlog file.
    public var sourceText: String?
    public var section: String?
    public var file: String?
    public var predictedFiles: [String]?
    public var protectedFiles: [String]?
    /// The texts or the file lists are cut.
    public var truncated: Bool?
    public init(project: String, item: String, summary: String? = nil, sourceText: String? = nil, section: String? = nil, file: String? = nil,
                predictedFiles: [String] = [], protectedFiles: [String] = []) {
        self.project = project; self.item = item; self.summary = summary; self.sourceText = sourceText; self.section = section; self.file = file
        self.predictedFiles = predictedFiles.isEmpty ? nil : predictedFiles; self.protectedFiles = protectedFiles.isEmpty ? nil : protectedFiles
    }
    /// Cuts the longest part first until the rest fits one live packet.
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        func half(_ text: String?) -> String? { text.flatMap { $0.count > 1 ? String($0.prefix($0.count / 2)) : nil } }
        func half(_ files: [String]?) -> [String]? { files.flatMap { $0.count > 1 ? Array($0.prefix($0.count / 2)) : nil } }
        func bytes(_ files: [String]?) -> Int { (files ?? []).reduce(0) { $0 + $1.utf8.count } }
        var detail = self
        while let data = try? encoder.encode(detail) {
            if data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
            let sizes = [detail.sourceText?.utf8.count ?? 0, detail.summary?.utf8.count ?? 0, bytes(detail.predictedFiles), bytes(detail.protectedFiles)]
            guard let longest = sizes.max(), longest > 0 else { break }
            switch sizes.firstIndex(of: longest) {
            case 0:
                // Three quarters keep more of a text that is only a little too long.
                detail.sourceText = detail.sourceText.flatMap { $0.count > 3 ? RemoteMessage.clip($0, limit: $0.count * 3 / 4) : nil }
            case 1: detail.summary = half(detail.summary)
            case 2: detail.predictedFiles = half(detail.predictedFiles)
            default: detail.protectedFiles = half(detail.protectedFiles)
            }
            detail.truncated = true
        }
        return #"{"project":"","item":"","truncated":true}"#
    }
}
/// On-demand body of one project card (`kind: "overview_card_body"`) that `RemoteOverview.Card.bodyOnMac` left out of the
/// snapshot. It never goes to the cloud database. `body` is nil when the card is gone or no longer has this `digest`.
public struct RemoteOverviewCardBody: Codable, Sendable, Equatable {
    public static let maxEncodedBytes = 32 * 1024
    public var project: String
    public var card: String
    public var digest: String
    public var body: String?
    /// `body` is cut, so it does not count as read (`RemoteControl.bodyLoaded`).
    public var truncated: Bool?
    public init(project: String, card: String, digest: String, body: String?) {
        self.project = project; self.card = card; self.digest = digest; self.body = body
    }
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var detail = self
        while let data = try? encoder.encode(detail) {
            if data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
            guard let body = detail.body else { break }
            detail.body = body.count > 3 ? RemoteMessage.clip(body, limit: body.count * 3 / 4) : nil
            detail.truncated = true
        }
        return #"{"project":"","card":"","digest":"","truncated":true}"#
    }
}
/// One skill of the web composer's list. `invocation` is what the composer inserts.
public struct RemoteSkillItem: Codable, Sendable, Equatable {
    public static let descriptionLimit = 160
    public var name: String
    public var invocation: String
    public var description: String
    /// `SkillInfo.Origin` raw value.
    public var origin: String
    public init(_ skill: SkillInfo, syntax: SkillMentionSyntax) {
        name = syntax.invokedName(skill); invocation = syntax.invocation(skill)
        description = String(skill.description.prefix(Self.descriptionLimit)); origin = skill.origin.rawValue
    }
}
/// On-demand skill list (`kind: "skills_list"`) of one project and agent. It never goes to the cloud database.
public struct RemoteSkillsList: Codable, Sendable, Equatable {
    public static let maxSkills = 100
    public static let maxEncodedBytes = 32 * 1024
    public var skills: [RemoteSkillItem]
    /// The list does not have every skill.
    public var truncated: Bool?
    public init(_ all: [SkillInfo], syntax: SkillMentionSyntax) {
        skills = all.prefix(Self.maxSkills).map { RemoteSkillItem($0, syntax: syntax) }
        if all.count > skills.count { truncated = true }
    }
    /// Drops skills from the end until the list fits one live packet.
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var list = self
        while let data = try? encoder.encode(list) {
            if data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
            list.skills.removeLast()
            list.truncated = true
        }
        return #"{"skills":[],"truncated":true}"#
    }
}
/// One archived chat of the web client's Archive page.
public struct RemoteArchiveChat: Codable, Sendable, Equatable, Identifiable {
    public static let titleLimit = 200
    public static let snippetLimit = 300
    public var id: String
    public var project: String
    public var title: String
    /// ISO 8601 time of the last update.
    public var updated: String
    public var agent: String?
    /// The part of a message that matches the search; nil when only the title or the project matches.
    public var snippet: String?
    /// A `send` command to this chat restores it and delivers the message.
    public var canSend: Bool
    /// The Mac accepts `RemoteControl.deleteChat` for this chat.
    public var canDelete: Bool
    public init(id: String, project: String, title: String, updated: String, agent: String? = nil, snippet: String? = nil,
                canSend: Bool, canDelete: Bool) {
        self.id = id; self.project = project; self.title = String(title.prefix(Self.titleLimit)); self.updated = updated
        self.agent = agent; self.snippet = snippet.map { String($0.prefix(Self.snippetLimit)) }
        self.canSend = canSend; self.canDelete = canDelete
    }
}
/// On-demand page of archived chats (`kind: "archive_list"`). It never goes to the cloud database.
public struct RemoteArchiveList: Codable, Sendable, Equatable {
    public static let pageSize = 50
    public static let queryLimit = 200
    public static let maxEncodedBytes = 32 * 1024
    public var chats: [RemoteArchiveChat]
    /// Position of the first chat of this page among all matching chats.
    public var offset: Int
    /// All matching chats.
    public var total: Int
    /// `offset` of the next page; nil on the last one.
    public var nextOffset: Int?
    public init(chats: [RemoteArchiveChat], offset: Int, total: Int) {
        self.chats = chats; self.offset = offset; self.total = total
        updateNextOffset()
    }
    private mutating func updateNextOffset() {
        let end = offset + chats.count
        nextOffset = end < total && !chats.isEmpty ? end : nil
    }
    /// Moves chats from the end to the next page until this one fits one live packet.
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var list = self
        while let data = try? encoder.encode(list) {
            if data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
            guard !list.chats.isEmpty else { break }
            list.chats.removeLast()
            list.updateNextOffset()
        }
        return #"{"chats":[],"offset":0,"total":0}"#
    }
}
/// One sidebar row of `RemoteProjectChatsPage`; the fields mean the same as in `RemoteChat`.
public struct RemoteSidebarChat: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var project: String
    public var title: String
    /// ISO 8601 time of the last update.
    public var updated: String
    public var sidebarOrder: Int?
    public var agent: String?
    public var running: Bool
    public var pinned: Bool?
    public var keepActive: Bool?
    public var unread: Bool?
    public var unreadCompletionID: String?
    public var chatSearch: Bool?
    public var coordinator: Bool?
    public var state: RemoteChatState?
    public var limitContinueAt: String?
    public var restartWaiting: Bool?
    public var restartInterruptedAt: String?
    public var canArchive: Bool?
    public var archiveBlockReason: String?
    public var canDelete: Bool?
    public init(id: String, project: String, title: String, updated: String, running: Bool) {
        self.id = id; self.project = project; self.title = String(title.prefix(RemoteArchiveChat.titleLimit))
        self.updated = updated; self.running = running
    }
}
/// On-demand page of one project's active chats in sidebar order (`kind: "project_chats"`). It never goes to the cloud database.
public struct RemoteProjectChatsPage: Codable, Sendable, Equatable {
    public static let pageSize = 50
    public static let maxEncodedBytes = 32 * 1024
    public var chats: [RemoteSidebarChat]
    /// Position of the first chat of this page among the project's chats.
    public var offset: Int
    /// All listed chats of the project.
    public var total: Int
    /// `offset` of the next page; nil on the last one.
    public var nextOffset: Int?
    public init(chats: [RemoteSidebarChat], offset: Int, total: Int) {
        self.chats = chats; self.offset = offset; self.total = total
        updateNextOffset()
    }
    private mutating func updateNextOffset() {
        let end = offset + chats.count
        nextOffset = end < total && !chats.isEmpty ? end : nil
    }
    /// Moves chats from the end to the next page until this one fits one live packet.
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var page = self
        while let data = try? encoder.encode(page) {
            if data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
            guard !page.chats.isEmpty else { break }
            page.chats.removeLast()
            page.updateNextOffset()
        }
        return #"{"chats":[],"offset":0,"total":0}"#
    }
}
/// On-demand page of one archived chat's messages (`kind: "archive_chat"`). It never goes to the cloud database.
public struct RemoteArchiveChatDetail: Codable, Sendable, Equatable {
    public static let pageSize = 40
    /// Longest text of one message; a longer one is cut and marked `truncated`.
    public static let textLimit = 12_000
    public static let maxEncodedBytes = 32 * 1024
    public var chat: RemoteArchiveChat?
    /// Oldest first.
    public var messages: [RemoteMessage]
    /// Message ID to send as `before` for the previous page; nil when nothing older is left.
    public var before: String?
    /// The chat is not in the archive of a shared project.
    public var notFound: Bool?
    /// The stored transcript could not be read.
    public var unavailable: Bool?
    public init(notFound: Bool? = nil, unavailable: Bool? = nil, chat: RemoteArchiveChat? = nil) {
        self.chat = chat; messages = []; self.notFound = notFound; self.unavailable = unavailable
    }
    /// The latest messages of `history` (oldest first), or the ones that precede the message `before`. An unknown `before` gives no messages.
    public init(chat: RemoteArchiveChat, history: [RemoteMessage], before cursor: String? = nil) {
        self.init(chat: chat)
        let end = cursor.map { id in history.firstIndex { $0.id == id } ?? 0 } ?? history.count
        let page = history[..<end].suffix(Self.pageSize)
        messages = page.map { message in
            guard message.text.count > Self.textLimit else { return message }
            var cut = message
            cut.text = RemoteMessage.clip(message.text, limit: Self.textLimit); cut.truncated = true
            return cut
        }
        if page.startIndex > 0 { before = messages.first?.id }
    }
    /// Moves the oldest messages to the previous page until this one fits one live packet; a single longer message is cut.
    public func encodedJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var detail = self
        while let data = try? encoder.encode(detail) {
            if data.count <= Self.maxEncodedBytes { return String(decoding: data, as: UTF8.self) }
            if detail.messages.count > 1 {
                detail.messages.removeFirst()
                detail.before = detail.messages.first?.id
            } else if let text = detail.messages.first?.text, text.count > 1 {
                detail.messages[0].text = RemoteMessage.clip(text, limit: text.count / 2)
                detail.messages[0].truncated = true
            } else { break }
        }
        return #"{"messages":[],"unavailable":true}"#
    }
}
/// Web client chats (`docs/web-client-plan.md`). Their full text lives in `remote_web_messages`; the cloud keeps a chat
/// for `retention` after its last activity, the Mac keeps it for good.
public enum WebChats {
    public static let prefix = "web:"
    public static let retention: TimeInterval = 15 * 24 * 60 * 60
    /// The cloud keeps this many latest messages of a web chat.
    public static let messageLimit = 500
    /// Latest messages of a phone chat (not a web chat) that the cloud keeps in full. Every new subscription uploads
    /// them again for up to 20 chats before the snapshot, so the window stays small.
    public static let phoneMessageLimit = 60
    public static let searchLimit = 2000
    /// Web chats listed in the snapshot beside the phone's chats.
    public static let snapshotLimit = 40
    /// Clipped messages that a web chat outside the phone's list carries in the snapshot.
    public static let snapshotMessages = 4
    /// Encoded message bytes per upload call.
    public static let chunkBytes = 1_000_000
    /// Last activity of a web chat; nil for other chats.
    public static func lastActive(updated: Date, webSince: Date?) -> Date? { webSince.map { max($0, updated) } }
    public static func isVisible(updated: Date, webSince: Date?, archived: Bool, now: Date = Date()) -> Bool {
        guard !archived, let active = lastActive(updated: updated, webSince: webSince) else { return false }
        return now.timeIntervalSince(active) < retention
    }
    /// Order numbers for a chat's messages that keep the ones already published (`previous`, message ID -> seq), so an
    /// appended message or older messages leaving the window do not renumber the rest. Always strictly increasing.
    public static func sequence(_ ids: [String], previous: [String: Int]) -> [Int] {
        var result: [Int] = [], last = -1
        for id in ids {
            if let seq = previous[id], seq > last { last = seq } else { last += 1 }
            result.append(last)
        }
        return result
    }
    /// Upload batches: each stays under `chunkBytes` of text (a single larger message goes alone).
    public static func chunks(_ messages: [RemoteWebMessage]) -> [[RemoteWebMessage]] {
        var result: [[RemoteWebMessage]] = [], current: [RemoteWebMessage] = [], bytes = 0
        for message in messages {
            let size = (try? JSONEncoder().encode(message).count) ?? chunkBytes
            if !current.isEmpty, bytes + size > chunkBytes { result.append(current); current = []; bytes = 0 }
            current.append(message); bytes += size
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}
#if !os(iOS)
extension Chat {
    /// Started from the web client: such chats keep the `web:` ID they were created with.
    public var startedOnWeb: Bool { id.hasPrefix(WebChats.prefix) }
}
#endif
/// One message of a web chat, full text up to `textLimit` characters.
public struct RemoteWebMessage: Codable, Sendable, Hashable {
    public static let textLimit = 100_000
    public var id: String
    public var seq: Int
    public var role: String
    public var text: String
    public var truncated: Bool?
    public var images: [RemoteMessageImage]?
    public var imageError: Bool?
    /// The row's last change, set by the cloud; the Mac never sends it. A reader passes the latest one it saw
    /// to `RemoteAPI.webMessages(device:chat:after:)` and gets only later changes.
    public var updated: String?
    /// Who wrote a user message; nil means the user or an older host.
    public var origin: MessageOrigin?
    /// ISO 8601 timestamp of the message (send time, stage time, or reply completion time); nil when unknown or on older hosts.
    public var at: String?
    /// Elapsed turn duration in whole seconds for assistant replies; nil when unknown or on older hosts.
    public var duration: Int?
    public init(id: String, seq: Int, role: String, fullText: String, origin: MessageOrigin? = nil, at: String? = nil, duration: Int? = nil) {
        self.id = id; self.seq = seq; self.role = role; self.origin = origin; self.at = at; self.duration = duration
        if fullText.count > Self.textLimit { text = RemoteMessage.clip(fullText, limit: Self.textLimit); truncated = true }
        else { text = fullText }
    }
}
public struct RemoteSnapshot: Codable, Sendable, Equatable {
    /// Top chats carrying up to 20 clipped messages in the snapshot for phone previews.
    public static let fullPreviewChatLimit = 20
    /// Maximum chats carried in one snapshot (matches `patch_remote_snapshot`'s 60-chat limit).
    public static let chatLimit = fullPreviewChatLimit + WebChats.snapshotLimit
    public var version = 1
    public var projects: [RemoteProject]
    public var chats: [RemoteChat]
    /// What this Mac supports beyond `version`; nil on older hosts.
    public var remoteCapabilities: Set<String>?
    /// `backlog_cards_v1`: `RemoteBacklogCardsPage` and `RemoteControl.backlogCardAction`.
    /// `confirm_manual_live_v1`: `DirectDangerousAction.confirmManualLive`.
    /// `assistant_briefing_v1`: `RemoteProject.assistantBriefing`, `assistantStatus` and the actions of the assistant.
    public static let currentCapabilities: Set<String> = ["backlog_cards_v1", "confirm_manual_live_v1", "assistant_briefing_v1"]
    public init(projects: [RemoteProject], chats: [RemoteChat], remoteCapabilities: Set<String>? = nil) {
        self.projects = projects; self.chats = chats; self.remoteCapabilities = remoteCapabilities
    }
    /// The copy for the cloud, which stores the whole snapshot again on every write: the model and role lists stay only on the
    /// first project, and the other projects and the chats with equal lists refer to it. The web client fills them in again.
    public func sharingCatalogs() -> RemoteSnapshot {
        guard let first = projects.first else { return self }
        func shareRoles(_ settings: inout RemoteChatSettings?) {
            guard let roles = first.settings?.roles, settings?.roles == roles else { return }
            settings?.roles = nil; settings?.sharesRoles = true
        }
        var result = self
        for index in result.projects.indices.dropFirst() {
            if result.projects[index].models == first.models, result.projects[index].newChatModels == first.newChatModels {
                result.projects[index].models = nil; result.projects[index].newChatModels = nil
                result.projects[index].sharesModels = true
            }
            shareRoles(&result.projects[index].settings)
        }
        for index in result.chats.indices { shareRoles(&result.chats[index].settings) }
        return result
    }
}
public struct RemoteDevice: Codable, Identifiable, Sendable {
    public var id: String
    public var owner: String
    public var name: String
    public var seen: String
    public var snapshot: RemoteSnapshot
    public var projects: [String]
    public var revision: Int64?
    public init(id: String, owner: String, snapshot: RemoteSnapshot) {
        self.id = id; self.owner = owner; name = "Mac"
        seen = ISO8601DateFormatter().string(from: Date()); self.snapshot = snapshot
        projects = snapshot.projects.map(\.id)
    }
}
/// Bounded JPEG payload; filenames and destination paths are generated by the receiving Mac.
public struct RemotePhoto: Codable, Sendable, Equatable, Identifiable {
    public static let maximumCount = 4
    public static let maximumBytes = 512 * 1024
    public var id: UUID
    public var data: Data
    public init(id: UUID = UUID(), data: Data) { self.id = id; self.data = data }
    public func validate() throws {
        guard !data.isEmpty, data.count <= Self.maximumBytes,
              data.starts(with: [0xff, 0xd8, 0xff]),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 4096, height <= 4096,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { throw RemoteFailure.invalidPhoto }
    }
}

public struct RemoteCommand: Codable, Identifiable, Sendable {
    public var id: String
    public var owner: String
    public var device: String
    public var project: String
    public var chat: String
    public var kind: String
    public var text: String
    public var approval: String?
    public var turn: String?
    public var status: String
    public var attachment_ids: [UUID]?
    public var photos: [RemotePhoto]?
    public var settings: RemoteSettingsChange?
    /// `answer` only: question id -> answer (an option's label or free text). Needs the interactions schema.
    public var answers: [String: String]?
    /// Kinds that bring a message to the agent; the cloud queue runs them one at a time per chat.
    public static let messageKinds: Set<String> = ["send", "create", "queue", "interrupt"]
    /// Message text cap, equal to the cloud's `remote_commands_text_check` (migration `202612070001`): fits a long meeting
    /// transcript and stays under Codex's 1,048,576-character input cap.
    public static let textBytes = 1_000_000
    public static let modelBytes = 200, effortBytes = 64
    /// Kinds that only the interactions schema (`remote_interactions_version`) accepts.
    public static let interactionKinds: Set<String> = ["answer", "queue", "interrupt"]
    /// Kinds that only the web schema (`remote_web_version`) accepts: bring a chat back to the web, start an archive search.
    public static let webKinds: Set<String> = ["restore", "search"]
    /// Existing text column: a client explicitly confirms persistent settings, never an old "Allow once" button.
    public static let projectSettingsDecision = "project-settings"
    /// Existing text column of an `allow`: the scope the phone chose where `RemoteApproval` offers it. Empty text allows once.
    public static let allowTurnDecision = "allow-turn", allowChatDecision = "allow-chat"
    /// First part of an `allow` command's `text` for a request with cut details (`allow-full:<sha256>`, `allow-turn:<sha256>`,
    /// `allow-chat:<sha256>`); the digest comes from the last page of `RemoteApprovalDetail`.
    public static let allowFullDecision = "allow-full"
    /// The scope and the digest of such a text; nil for any other one.
    public var fullApproval: (scope: String, digest: String)? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard kind == "allow", parts.count == 2, [Self.allowFullDecision, Self.allowTurnDecision, Self.allowChatDecision].contains(parts[0]) else { return nil }
        return (parts[0], parts[1])
    }
    /// Prefix of an `interrupt` command's `text` that promotes an existing desktop queued message by its ID.
    public static let queuePromotePrefix = "queue-promote:"
    /// Prefix of a `queue` command's `text` that edits an existing desktop queued message (`queue-edit:<id>\n<text>`).
    public static let queueEditPrefix = "queue-edit:"
    /// Prefix of a `queue` command's `text` that replaces the full text of a queued message, only while the Mac still has
    /// the text the edit started from (`queue-edit-v2:<id>\n<RemoteQueuedMessage.textHash>\n<text>`).
    public static let queueEditFullPrefix = "queue-edit-v2:"
    /// Prefix of a `queue` command's `text` that sends a queued message now in an idle chat (`queue-send-now:<id>`).
    public static let queueSendNowPrefix = "queue-send-now:"
    /// Whole `text` of an `interrupt` command that combines the chat's queue into one message and sends it next.
    public static let queuePromoteAllPrefix = "queue-promote-all"
    /// Whole `text` of a `queue` command that combines the queue of an idle chat into one message and sends it now.
    public static let queueSendAllNowPrefix = "queue-send-all-now"
    /// Prefix of a `queue` command's `text` that removes an existing desktop queued message (`queue-remove:<id>`).
    public static let queueRemovePrefix = "queue-remove:"
    /// Prefix of a `queue` command's `text` that sets a chat's auto-archive protection (`chat-keep-active:1` or `0`).
    public static let chatKeepActivePrefix = "chat-keep-active:"
    /// Prefix of a `queue` command's `text` that sets a chat's favorite pin (`chat-pin:1` or `0`).
    public static let chatPinPrefix = "chat-pin:"
    /// Prefix of a `queue` command's `text` that sets a chat's verify-build opt-out (`chat-skip-verify-build:1` or `0`).
    public static let chatSkipVerifyBuildPrefix = "chat-skip-verify-build:"
    /// Prefix of a `queue` command's `text` that acknowledges reading a chat's unread completion (`chat-read:<completionID>`).
    public static let chatReadPrefix = "chat-read:"
    /// Maximum UTF-8 byte length of a completion identifier acknowledged via `chatReadPrefix`.
    public static let unreadCompletionIDBytes = 512
    /// Prefix of a `queue` command's `text` that resolves an open `AttentionItem` (`attention-resolve:<uuid>`).
    public static let attentionResolvePrefix = "attention-resolve:"
    /// Synthetic chat column prefix for `resolveAttention` commands (`attention:<uuid>`).
    public static let attentionChatPrefix = "attention:"
    /// Prefix of a `queue` command's `text` that requests an immediate live progress digest refresh (`progress-refresh:<turnID>`).
    public static let progressRefreshPrefix = "progress-refresh:"
    /// Prefix of a `queue` command's `text` that dismisses a non-running cross-review tracker (`cross-review-dismiss:<reviewID>`).
    public static let crossReviewDismissPrefix = "cross-review-dismiss:"
    /// Prefix of a `queue` command's `text` that dismisses a staged handoff card (`handoff-dismiss:<proposalID>`).
    public static let handoffDismissPrefix = "handoff-dismiss:"
    /// Prefix of a `queue` command's `text` that launches a staged handoff card (`handoff-launch:<json>`).
    public static let handoffLaunchPrefix = "handoff-launch:"
    /// Prefix of a `queue` command's `text` that enables/disables/resumes `/handoff-plan` auto-advance (`handoff-plan-auto:<json>`).
    public static let handoffPlanAutoPrefix = "handoff-plan-auto:"
    /// Prefix of a `queue` command's `text` that pauses `/handoff-plan` auto-advance or its 5-s countdown (`handoff-plan-pause:<planID>`).
    public static let handoffPlanPausePrefix = "handoff-plan-pause:"
    /// Prefix of a `queue` command's `text` that cancels a `/handoff-plan` (`handoff-plan-cancel:<planID>`).
    public static let handoffPlanCancelPrefix = "handoff-plan-cancel:"
    /// Prefix of a `queue` command's `text` that manually stages the next step of a `/handoff-plan` (`handoff-plan-stage-next:<json>`).
    public static let handoffPlanStageNextPrefix = "handoff-plan-stage-next:"
    /// Prefix of a `queue` command's `text` that updates a pending step's model/effort/add-ons (`handoff-plan-step-config:<json>`).
    public static let handoffPlanStepConfigPrefix = "handoff-plan-step-config:"
    /// Prefix of a `queue` command's `text` that recovers, restores, skips or returns a plan step (`handoff-plan-step-action:<json>`).
    public static let handoffPlanStepActionPrefix = "handoff-plan-step-action:"
    /// Prefix of a `queue` command's `text` that takes a plan out of the plan queue (`handoff-plan-dequeue:<planID>`).
    public static let handoffPlanDequeuePrefix = "handoff-plan-dequeue:"
    /// Prefix of a `queue` command's `text` that closes an unfinished plan (`handoff-plan-close:<planID>`).
    public static let handoffPlanClosePrefix = "handoff-plan-close:"
    /// Prefix of a `queue` command's `text` that starts a queued plan now, without the plan or chat before it (`handoff-plan-launch-queued:<planID>`).
    public static let handoffPlanLaunchQueuedPrefix = "handoff-plan-launch-queued:"
    /// Prefix of a `queue` command's `text` that sets how a plan delivers its work (`handoff-plan-delivery-policy:<json>`).
    public static let handoffPlanDeliveryPolicyPrefix = "handoff-plan-delivery-policy:"
    /// True when `text` acts on messages that already wait in the chat's desktop queue.
    public static func isQueuedMessageActionText(_ text: String) -> Bool {
        [queuePromotePrefix, queueEditPrefix, queueEditFullPrefix, queueRemovePrefix, queueSendNowPrefix].contains { text.hasPrefix($0) }
            || text == queuePromoteAllPrefix || text == queueSendAllNowPrefix
    }
    /// True when a `queue` or `interrupt` command's `text` is a control directive rather than a new queued message.
    public static func isQueueControlText(_ text: String) -> Bool {
        isQueuedMessageActionText(text)
            || text.hasPrefix(chatKeepActivePrefix) || text.hasPrefix(chatPinPrefix) || text.hasPrefix(chatSkipVerifyBuildPrefix) || text.hasPrefix(chatReadPrefix)
            || text.hasPrefix(attentionResolvePrefix) || text.hasPrefix(progressRefreshPrefix)
            || text.hasPrefix(crossReviewDismissPrefix)
            || text.hasPrefix(handoffDismissPrefix) || text.hasPrefix(handoffLaunchPrefix)
            || text.hasPrefix(handoffPlanAutoPrefix) || text.hasPrefix(handoffPlanPausePrefix)
            || text.hasPrefix(handoffPlanCancelPrefix) || text.hasPrefix(handoffPlanStageNextPrefix)
            || text.hasPrefix(handoffPlanStepConfigPrefix) || text.hasPrefix(handoffPlanStepActionPrefix)
            || text.hasPrefix(handoffPlanDequeuePrefix) || text.hasPrefix(handoffPlanClosePrefix)
            || text.hasPrefix(handoffPlanLaunchQueuedPrefix) || text.hasPrefix(handoffPlanDeliveryPolicyPrefix)
    }
    /// An app action whose name and parameters are in `text` (`RemoteControl`). New app actions belong here, not in a new
    /// `queue` prefix: a Mac that does not know the action rejects it instead of queueing its text as a message.
    public static let controlKind = "control"
    public static let kinds = Set(["send", "stop", "allow", "deny", "create", "configure", "file", "restart", controlKind]).union(interactionKinds).union(webKinds)
    /// `restart` belongs to no chat: its chat column holds this prefix and the command ID, and its project is any project the
    /// Mac shares (the cloud accepts commands only for those). Only the restart schema (`remote_restart_version`) accepts it.
    public static let restartChatPrefix = "app:"
    /// Uses the existing immutable send envelope and queue; no database migration required.
    /// The first send owns the new app ID. Later sends cannot recreate a missing conversation.
    public var createsChat: Bool {
        (["send", "create"].contains(kind) && chat == "mobile:" + id.lowercased()) || createsWebChat
    }
    /// A web client's new chat or archive search: the chat is a web chat from the start.
    public var createsWebChat: Bool { ["create", "search"].contains(kind) && chat == WebChats.prefix + id.lowercased() }
    /// A new web chat; `options` as in `newChat`.
    public static func newWebChat(owner: String, device: String, project: String, text: String, options: RemoteChatOptions) -> Self {
        var command = Self(owner: owner, device: device, project: project, chat: "", kind: "create", text: text)
        command.chat = WebChats.prefix + command.id
        command.settings = RemoteSettingsChange(options: options)
        return command
    }
    /// Starts an archive-search chat (the archive's "Find with agent") as a web chat.
    public static func search(owner: String, device: String, project: String, query: String) -> Self {
        var command = Self(owner: owner, device: device, project: project, chat: "", kind: "search", text: query)
        command.chat = WebChats.prefix + command.id
        return command
    }
    /// Brings an existing chat back to the web (un-archiving it on the Mac).
    public static func restore(owner: String, device: String, project: String, chat: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "restore")
    }
    public static func newChat(owner: String, device: String, project: String, text: String, options: RemoteChatOptions? = nil) -> Self {
        var command = Self(owner: owner, device: device, project: project, chat: "", kind: options == nil ? "send" : "create", text: text)
        command.chat = "mobile:" + command.id
        command.settings = options.map { RemoteSettingsChange(options: $0) }
        return command
    }
    /// `options` is usually `expected.options` with the user's changes. Add-ons are sent only when they change and the
    /// host offers them (`expected.addOns`); otherwise both sides drop them, so the Mac leaves them as they are and a
    /// model-only change keeps working on a cloud schema without the interactions migration.
    public static func configure(owner: String, device: String, project: String, chat: String, options: RemoteChatOptions, expected: RemoteChatSettings) -> Self {
        var command = Self(owner: owner, device: device, project: project, chat: chat, kind: "configure")
        var options = options, seen = expected.options
        if options.effort == seen.effort || options.effort == nil {
            options.effort = nil; seen.effort = nil
        }
        if expected.addOns == nil || options.addOns.map(Set.init) == seen.addOns.map(Set.init) || options.addOns == nil {
            options.addOns = nil; seen.addOns = nil
        } else if seen.addOns == nil { seen.addOns = [] }
        command.settings = RemoteSettingsChange(options: options, expected: seen, expectedProjectAccess: expected.projectAccess)
        return command
    }
    /// Answers a pending question or form (`RemoteInteraction`) with the exact request handle it was published with.
    /// The Mac rejects unknown, answered or changed requests and answers that `RemoteInteraction.validate(answers:)` refuses.
    public static func answer(owner: String, device: String, project: String, chat: String, interaction: String, answers: [String: String]) -> Self {
        var command = Self(owner: owner, device: device, project: project, chat: chat, kind: "answer", approval: interaction)
        command.answers = answers
        return command
    }
    /// The desktop's Decline for a form, link or unsupported request (`RemoteInteraction.canDecline`); an approval uses `deny` too.
    public static func decline(owner: String, device: String, project: String, chat: String, interaction: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "deny", approval: interaction)
    }
    /// Puts the message in the chat's desktop queue (`RemoteChat.canQueue`): it runs after the current turn, in queue order,
    /// exactly like a message typed on the Mac while the chat works. A paused queue keeps it waiting for the Mac.
    public static func queue(owner: String, device: String, project: String, chat: String, text: String, photos: [RemotePhoto] = []) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: text, photos: photos)
    }
    /// The desktop's "Interrupt and send" (`RemoteChat.canInterrupt`): stops the observed `turn` and sends the message next,
    /// with the note that the previous turn was interrupted. Rejected when that turn is no longer the running one.
    public static func interruptAndSend(owner: String, device: String, project: String, chat: String, turn: String, text: String, photos: [RemotePhoto] = []) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "interrupt", text: text, turn: turn, photos: photos)
    }
    /// Promotes an existing queued message (`queuedID`) to the front, interrupts the observed `turn`, and sends it next.
    public static func interruptQueued(owner: String, device: String, project: String, chat: String, turn: String, queuedID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "interrupt", text: queuePromotePrefix + queuedID, turn: turn)
    }
    /// Combines all queued messages, interrupts the observed `turn`, and sends them next as one message.
    public static func interruptAllQueued(owner: String, device: String, project: String, chat: String, turn: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "interrupt", text: queuePromoteAllPrefix, turn: turn)
    }
    /// Sends an existing queued message (`queuedID`) now; the chat must be idle.
    public static func sendQueuedNow(owner: String, device: String, project: String, chat: String, queuedID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: queueSendNowPrefix + queuedID)
    }
    /// Sends all queued messages now as one message; the chat must be idle.
    public static func sendAllQueuedNow(owner: String, device: String, project: String, chat: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: queueSendAllNowPrefix)
    }
    /// Replaces the full text of a queued message whose current text still has `baseHash`.
    public static func editQueuedFull(owner: String, device: String, project: String, chat: String, queuedID: String, baseHash: String, text: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: queueEditFullPrefix + queuedID + "\n" + baseHash + "\n" + text)
    }
    /// Edits the text of an existing unclaimed queued message (`queuedID`). The Mac refuses it for a message longer than
    /// `RemoteQueuedMessage.textLimit`, whose published text is cut; `editQueuedFull` edits those.
    public static func editQueued(owner: String, device: String, project: String, chat: String, queuedID: String, text: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: queueEditPrefix + queuedID + "\n" + text)
    }
    /// Removes an existing unclaimed queued message (`queuedID`) from the queue.
    public static func removeQueued(owner: String, device: String, project: String, chat: String, queuedID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: queueRemovePrefix + queuedID)
    }
    /// Sets whether the Mac protects `chat` from hourly auto-archiving (`Chat.keepActive`).
    public static func setKeepActive(owner: String, device: String, project: String, chat: String, enabled: Bool) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: chatKeepActivePrefix + (enabled ? "1" : "0"))
    }
    /// Sets whether the Mac pins `chat` to favorites (`Chat.pinned`).
    public static func setPinned(owner: String, device: String, project: String, chat: String, enabled: Bool) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: chatPinPrefix + (enabled ? "1" : "0"))
    }
    /// Sets whether the Mac disables verify build for `chat` (`Chat.skipVerifyBuild`).
    public static func setSkipVerifyBuild(owner: String, device: String, project: String, chat: String, skip: Bool) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: chatSkipVerifyBuildPrefix + (skip ? "1" : "0"))
    }
    /// Acknowledges that a remote client read the chat's unread completion (`Chat.unreadCompletionID`).
    public static func markRead(owner: String, device: String, project: String, chat: String, completionID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: chatReadPrefix + completionID)
    }
    /// Extracts and validates the completion identifier carried by a `chat-read:` command.
    public func chatReadCompletionID() throws -> String {
        guard kind == "queue", text.hasPrefix(Self.chatReadPrefix) else { throw RemoteFailure.invalidCommand }
        let completionID = String(text.dropFirst(Self.chatReadPrefix.count))
        guard !completionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              completionID.utf8.count <= Self.unreadCompletionIDBytes,
              !completionID.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) }) else {
            throw RemoteFailure.invalidCommand
        }
        return completionID
    }
    /// Marks an open important message (`AttentionItem`) resolved on the Mac.
    public static func resolveAttention(owner: String, device: String, project: String, attentionID: String) -> Self {
        let id = attentionID.lowercased()
        return Self(owner: owner, device: device, project: project, chat: attentionChatPrefix + id, kind: "queue", text: attentionResolvePrefix + id)
    }
    /// Dismisses a staged handoff confirmation card (`HandoffProposal`) on the Mac.
    public static func dismissHandoff(owner: String, device: String, project: String, chat: String, proposalID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffDismissPrefix + proposalID)
    }
    /// Launches a staged handoff confirmation card (`HandoffProposal`) on the Mac with user-confirmed parameters.
    public static func launchHandoff(owner: String, device: String, project: String, chat: String, payload: RemoteHandoffLaunch) throws -> Self {
        try payload.validate()
        let data = try JSONEncoder().encode(payload)
        guard let encoded = String(data: data, encoding: .utf8) else { throw RemoteFailure.invalidCommand }
        return Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffLaunchPrefix + encoded)
    }
    public func handoffDismissID() throws -> String {
        guard kind == "queue", text.hasPrefix(Self.handoffDismissPrefix) else { throw RemoteFailure.invalidCommand }
        let proposalID = String(text.dropFirst(Self.handoffDismissPrefix.count))
        guard RemoteHandoffProposal.isValidID(proposalID) else { throw RemoteFailure.invalidCommand }
        return proposalID
    }
    public func handoffLaunchPayload() throws -> RemoteHandoffLaunch {
        guard kind == "queue", text.hasPrefix(Self.handoffLaunchPrefix) else { throw RemoteFailure.invalidCommand }
        let raw = String(text.dropFirst(Self.handoffLaunchPrefix.count))
        guard let data = raw.data(using: .utf8),
              let payload = try? JSONDecoder().decode(RemoteHandoffLaunch.self, from: data) else {
            throw RemoteFailure.invalidCommand
        }
        try payload.validate()
        return payload
    }
    public static func handoffPlanAuto(owner: String, device: String, project: String, chat: String, payload: RemoteHandoffPlanAuto) throws -> Self {
        try payload.validate()
        let data = try JSONEncoder().encode(payload)
        guard let encoded = String(data: data, encoding: .utf8) else { throw RemoteFailure.invalidCommand }
        return Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanAutoPrefix + encoded)
    }
    public static func handoffPlanPause(owner: String, device: String, project: String, chat: String, planID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanPausePrefix + planID.lowercased())
    }
    public static func handoffPlanCancel(owner: String, device: String, project: String, chat: String, planID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanCancelPrefix + planID.lowercased())
    }
    public static func handoffPlanStageNext(owner: String, device: String, project: String, chat: String, payload: RemoteHandoffPlanStageNext) throws -> Self {
        try payload.validate()
        let data = try JSONEncoder().encode(payload)
        guard let encoded = String(data: data, encoding: .utf8) else { throw RemoteFailure.invalidCommand }
        return Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanStageNextPrefix + encoded)
    }
    public static func handoffPlanStepConfig(owner: String, device: String, project: String, chat: String, payload: RemoteHandoffPlanStepConfig) throws -> Self {
        try payload.validate()
        let data = try JSONEncoder().encode(payload)
        guard let encoded = String(data: data, encoding: .utf8) else { throw RemoteFailure.invalidCommand }
        return Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanStepConfigPrefix + encoded)
    }
    /// `chat` may be any chat of the plan; a card the action brings back is staged there while that chat is active.
    public static func handoffPlanStepAction(owner: String, device: String, project: String, chat: String, payload: RemoteHandoffPlanStepAction) throws -> Self {
        try payload.validate()
        let encoded = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        return Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanStepActionPrefix + encoded)
    }
    public static func handoffPlanDequeue(owner: String, device: String, project: String, chat: String, planID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanDequeuePrefix + planID.lowercased())
    }
    public static func handoffPlanClose(owner: String, device: String, project: String, chat: String, planID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanClosePrefix + planID.lowercased())
    }
    /// Starts the first step of a queued plan in the project's own role.
    public static func handoffPlanLaunchQueued(owner: String, device: String, project: String, chat: String, planID: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanLaunchQueuedPrefix + planID.lowercased())
    }
    /// A change of an approved plan pauses its auto-advance until the user approves the plan again.
    public static func handoffPlanDeliveryPolicy(owner: String, device: String, project: String, chat: String, payload: RemoteHandoffPlanDeliveryPolicy) throws -> Self {
        try payload.validate()
        let encoded = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        return Self(owner: owner, device: device, project: project, chat: chat, kind: "queue", text: handoffPlanDeliveryPolicyPrefix + encoded)
    }
    public func handoffPlanDeliveryPolicyPayload() throws -> RemoteHandoffPlanDeliveryPolicy {
        guard kind == "queue", text.hasPrefix(Self.handoffPlanDeliveryPolicyPrefix),
              let payload = try? JSONDecoder().decode(RemoteHandoffPlanDeliveryPolicy.self, from: Data(text.dropFirst(Self.handoffPlanDeliveryPolicyPrefix.count).utf8)) else {
            throw RemoteFailure.invalidCommand
        }
        try payload.validate()
        return payload
    }
    public func handoffPlanStepActionPayload() throws -> RemoteHandoffPlanStepAction {
        guard kind == "queue", text.hasPrefix(Self.handoffPlanStepActionPrefix),
              let payload = try? JSONDecoder().decode(RemoteHandoffPlanStepAction.self, from: Data(text.dropFirst(Self.handoffPlanStepActionPrefix.count).utf8)) else {
            throw RemoteFailure.invalidCommand
        }
        try payload.validate()
        return payload
    }
    public func handoffPlanDequeueID() throws -> String { try planID(after: Self.handoffPlanDequeuePrefix) }
    public func handoffPlanCloseID() throws -> String { try planID(after: Self.handoffPlanClosePrefix) }
    public func handoffPlanLaunchQueuedID() throws -> String { try planID(after: Self.handoffPlanLaunchQueuedPrefix) }
    private func planID(after prefix: String) throws -> String {
        guard kind == "queue", text.hasPrefix(prefix), let id = UUID(uuidString: String(text.dropFirst(prefix.count))) else { throw RemoteFailure.invalidCommand }
        return id.uuidString.lowercased()
    }
    public func handoffPlanAutoPayload() throws -> RemoteHandoffPlanAuto {
        guard kind == "queue", text.hasPrefix(Self.handoffPlanAutoPrefix) else { throw RemoteFailure.invalidCommand }
        let raw = String(text.dropFirst(Self.handoffPlanAutoPrefix.count))
        guard let data = raw.data(using: .utf8),
              let payload = try? JSONDecoder().decode(RemoteHandoffPlanAuto.self, from: data) else {
            throw RemoteFailure.invalidCommand
        }
        try payload.validate()
        return payload
    }
    public func handoffPlanPauseID() throws -> String {
        guard kind == "queue", text.hasPrefix(Self.handoffPlanPausePrefix) else { throw RemoteFailure.invalidCommand }
        let raw = String(text.dropFirst(Self.handoffPlanPausePrefix.count))
        guard let uuid = UUID(uuidString: raw) else { throw RemoteFailure.invalidCommand }
        return uuid.uuidString.lowercased()
    }
    public func handoffPlanCancelID() throws -> String {
        guard kind == "queue", text.hasPrefix(Self.handoffPlanCancelPrefix) else { throw RemoteFailure.invalidCommand }
        let raw = String(text.dropFirst(Self.handoffPlanCancelPrefix.count))
        guard let uuid = UUID(uuidString: raw) else { throw RemoteFailure.invalidCommand }
        return uuid.uuidString.lowercased()
    }
    public func handoffPlanStageNextPayload() throws -> RemoteHandoffPlanStageNext {
        guard kind == "queue", text.hasPrefix(Self.handoffPlanStageNextPrefix) else { throw RemoteFailure.invalidCommand }
        let raw = String(text.dropFirst(Self.handoffPlanStageNextPrefix.count))
        guard let data = raw.data(using: .utf8),
              let payload = try? JSONDecoder().decode(RemoteHandoffPlanStageNext.self, from: data) else {
            throw RemoteFailure.invalidCommand
        }
        try payload.validate()
        return payload
    }
    public func handoffPlanStepConfigPayload() throws -> RemoteHandoffPlanStepConfig {
        guard kind == "queue", text.hasPrefix(Self.handoffPlanStepConfigPrefix) else { throw RemoteFailure.invalidCommand }
        let raw = String(text.dropFirst(Self.handoffPlanStepConfigPrefix.count))
        guard let data = raw.data(using: .utf8),
              let payload = try? JSONDecoder().decode(RemoteHandoffPlanStepConfig.self, from: data) else {
            throw RemoteFailure.invalidCommand
        }
        try payload.validate()
        return payload
    }
    /// The cloud schema must have the interactions migration before this command can be queued.
    public var needsInteractionSchema: Bool {
        Self.interactionKinds.contains(kind) || settings.map { $0.options.needsInteractionSchema || $0.expected?.needsInteractionSchema == true } == true
    }
    /// Read-only request for one file of the chat's project; `text` carries the path as written in the answer.
    public static func file(owner: String, device: String, project: String, chat: String, path: String) -> Self {
        Self(owner: owner, device: device, project: project, chat: chat, kind: "file", text: path)
    }
    /// The Mac menu's "Restart after tasks finish": Switchboard on the Mac restarts once every chat is idle.
    public static func restart(owner: String, device: String, project: String) -> Self {
        var command = Self(owner: owner, device: device, project: project, chat: "", kind: "restart")
        command.chat = restartChatPrefix + command.id
        return command
    }
    /// The Mac's "Run now" of a scheduled job. It belongs to no chat: its chat column holds `RemoteControl.jobChatPrefix` and the job ID.
    public static func runJob(owner: String, device: String, project: String, job: String) throws -> Self {
        let text = String(decoding: try JSONEncoder().encode(RemoteControl(action: RemoteControl.runJob, job: job.lowercased())), as: UTF8.self)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.jobChatPrefix + job.lowercased(), kind: controlKind, text: text)
    }
    /// A click on a project card. The command's own ID is the request ID, so the Mac runs it at most once.
    /// `bodyLoaded` says that the client showed the whole body from `RemoteOverviewCardBody`.
    public static func cardAction(owner: String, device: String, project: String, card: String, action: String, digest: String, input: String?,
                                  bodyLoaded: Bool? = nil) throws -> Self {
        let control = RemoteControl(action: RemoteControl.cardAction, card: card, cardAction: action, digest: digest, input: input, bodyLoaded: bodyLoaded)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.cardChatPrefix + digest, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Cancels one auto-ready `light` backlog item (queued -> needs_decision, running -> stop + needs_decision, finished -> manual review).
    public static func cancelAutoReady(owner: String, device: String, project: String, itemKey: String) throws -> Self {
        let control = RemoteControl(action: RemoteControl.cancelAutoReady, itemKey: itemKey)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.autoReadyChatPrefix + itemKey, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// A click on a backlog card of the page. `answers` holds the chosen option of each question, -1 for none; `input` the user's own answer.
    public static func backlogAction(owner: String, device: String, project: String, card: String, action: RemoteBacklogCard.Action, digest: String,
                                     answers: [Int]? = nil, input: String? = nil) throws -> Self {
        let control = RemoteControl(action: RemoteControl.backlogAction, card: card, cardAction: action.rawValue, digest: digest, input: input, answers: answers)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.backlogChatPrefix + card, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// A click on a card of `RemoteBacklogCardsPage`. `input` is the user's question for `ask_coordinator`.
    public static func backlogCardAction(owner: String, device: String, project: String, card: String, action: RemoteBacklogCardEntry.Action, digest: String,
                                         input: String? = nil) throws -> Self {
        try control(RemoteControl(action: RemoteControl.backlogCardAction, card: card, cardAction: action.rawValue, digest: digest, input: input),
                    column: RemoteControl.backlogCardPrefix + card, owner: owner, device: device, project: project)
    }
    /// Prepares a `RemoteBacklogCardEntry` with `groomingFailed` again.
    public static func retryBacklogGrooming(owner: String, device: String, project: String, card: String, digest: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.retryBacklogGrooming, card: card, digest: digest),
                    column: RemoteControl.backlogCardPrefix + card, owner: owner, device: device, project: project)
    }
    /// Dismisses one deliverables event of the page, or all of them with `RemoteControl.allDeliverables`.
    public static func dismissAutonomyEvent(owner: String, device: String, project: String, eventID: String) throws -> Self {
        let control = RemoteControl(action: RemoteControl.dismissAutonomyEvent, eventID: eventID)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.autonomyEventChatPrefix + eventID, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Marks one open autonomy event as resolved; unlike a dismissed one it stays in the list.
    public static func resolveAutonomyEvent(owner: String, device: String, project: String, eventID: String) throws -> Self {
        let control = RemoteControl(action: RemoteControl.resolveAutonomyEvent, eventID: eventID)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.autonomyEventChatPrefix + eventID, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Moves one note of the backlog inbox to its `done` folder.
    public static func archiveInboxNote(owner: String, device: String, project: String, file: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.archiveInboxNote, file: file), column: RemoteControl.inboxNotePrefix + file, owner: owner, device: device, project: project)
    }
    /// Settles a waiting chat (`reply`, `failed`, `coordinatorPaused`, or `important` with `resolved`) without sending a message to it.
    public static func dismissChatWaiting(owner: String, device: String, project: String, chat: String, resolved: Bool = true) throws -> Self {
        let control = RemoteControl(action: RemoteControl.dismissChatWaiting, chat: chat, resolved: resolved)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.chatWaitingPrefix + chat, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Sends a quick-reply option from `TurnCheck.question` to a waiting chat, guarded by `checkedAt`.
    public static func answerChatQuestion(owner: String, device: String, project: String, chat: String, option: String, checkedAt: String) throws -> Self {
        let control = RemoteControl(action: RemoteControl.answerChatQuestion, digest: checkedAt, input: option, chat: chat)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.chatAnswerPrefix + chat, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Reports Web/mobile focus or typing presence so idle chat takeover stays paused while the user is active remotely.
    public static func presenceHeartbeat(owner: String, device: String, project: String, chat: String? = nil, typing: Bool = false) throws -> Self {
        let control = RemoteControl(action: RemoteControl.presenceHeartbeat, chat: chat, typing: typing)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.presenceChatPrefix + (chat ?? "app"), kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Toggles per-chat opt-out ("Don't answer for me") for 5-minute idle coordinator auto-replies.
    public static func setIdleTakeoverOptOut(owner: String, device: String, project: String, chat: String, disabled: Bool) throws -> Self {
        let control = RemoteControl(action: RemoteControl.setIdleTakeoverOptOut, chat: chat, disabled: disabled)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.takeoverOptOutChatPrefix + chat, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Collapses or expands a staged handoff card (`HandoffProposal`) without dismissing it.
    public static func setHandoffHidden(owner: String, device: String, project: String, chat: String, proposalID: String, hidden: Bool) throws -> Self {
        guard RemoteHandoffProposal.isValidID(proposalID), !chat.isEmpty else { throw RemoteFailure.invalidCommand }
        let control = RemoteControl(action: RemoteControl.setHandoffHidden, chat: chat, proposalID: proposalID, hidden: hidden)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.handoffHiddenChatPrefix + proposalID, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Hides a project in the Mac's sidebar or shows it again.
    public static func setProjectHidden(owner: String, device: String, project: String, hidden: Bool) throws -> Self {
        let control = RemoteControl(action: RemoteControl.setProjectHidden, hidden: hidden)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.projectHiddenPrefix + project.lowercased(), kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Takes a right away from the project. `operation` is one of `RemoteControl.narrowingOperations`, `value` the role, add-on, folder or access set.
    public static func narrowProjectAccess(owner: String, device: String, project: String, operation: String, value: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.narrowProjectAccess, cardAction: operation, input: value),
                    column: RemoteControl.narrowProjectAccessPrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Connects the chat's agent if needed and releases its paused queue.
    public static func retryQueue(owner: String, device: String, project: String, chat: String) throws -> Self {
        try chatControl(RemoteControl.retryQueue, prefix: RemoteControl.queueRetryChatPrefix, owner: owner, device: device, project: project, chat: chat)
    }
    /// Removes the chat's queued messages.
    public static func clearQueue(owner: String, device: String, project: String, chat: String) throws -> Self {
        try chatControl(RemoteControl.clearQueue, prefix: RemoteControl.queueClearChatPrefix, owner: owner, device: device, project: project, chat: chat)
    }
    /// Archives an idle chat (`RemoteChat.canArchive`).
    public static func archiveChat(owner: String, device: String, project: String, chat: String) throws -> Self {
        try chatControl(RemoteControl.archiveChat, prefix: RemoteControl.archiveChatPrefix, owner: owner, device: device, project: project, chat: chat)
    }
    /// Compacts the context of an idle chat (`RemoteChatContext.canCompact`).
    public static func compactChat(owner: String, device: String, project: String, chat: String) throws -> Self {
        try chatControl(RemoteControl.compactChat, prefix: RemoteControl.compactChatPrefix, owner: owner, device: device, project: project, chat: chat)
    }
    /// Makes `model` the default of new chats: the project's, or every project's when `projectOnly` is false.
    public static func setDefaultModel(owner: String, device: String, project: String, model: String, effort: String?, projectOnly: Bool) throws -> Self {
        let control = RemoteControl(action: RemoteControl.setDefaultModel, model: model, effort: effort, projectOnly: projectOnly)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.defaultModelPrefix + project.lowercased(), kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Deletes a chat for good (`RemoteChat.canDelete`). `confirmed` says that the user confirmed it; the Mac refuses the command without it.
    public static func deleteChat(owner: String, device: String, project: String, chat: String, confirmed: Bool) throws -> Self {
        let control = RemoteControl(action: RemoteControl.deleteChat, chat: chat, confirmed: confirmed)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.deleteChatPrefix + chat, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// "Back up now" of the Mac's databases.
    public static func runBackupNow(owner: String, device: String, project: String) throws -> Self {
        let control = RemoteControl(action: RemoteControl.runBackupNow)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.backupNowChatPrefix, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Replaces the backup settings. Credentials never travel this way.
    public static func configureBackup(owner: String, device: String, project: String, config: RemoteBackupConfig) throws -> Self {
        let control = RemoteControl(action: RemoteControl.configureBackup, backupConfig: RemoteBackupConfig(try config.validated()))
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.backupConfigChatPrefix, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    /// Brings the session of a chat back from Google Drive (`RemoteChat.coldSession`).
    public static func restoreColdSession(owner: String, device: String, project: String, chat: String) throws -> Self {
        try chatControl(RemoteControl.restoreColdSession, prefix: RemoteControl.restoreColdSessionPrefix, owner: owner, device: device, project: project, chat: chat)
    }
    /// "Offload old now" of the backup settings.
    public static func runColdOffloadNow(owner: String, device: String, project: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.runColdOffloadNow), column: RemoteControl.runColdOffloadChat, owner: owner, device: device, project: project)
    }
    public static func cancelColdOffload(owner: String, device: String, project: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.cancelColdOffload), column: RemoteControl.cancelColdOffloadChat, owner: owner, device: device, project: project)
    }
    public static func resetSkippedColdSessions(owner: String, device: String, project: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.resetSkippedColdSessions), column: RemoteControl.resetSkippedColdSessionsChat, owner: owner, device: device, project: project)
    }
    /// Stops the chat's running `/cross-review` (`RemoteCrossReview.canStop`) with its current turn.
    public static func stopCrossReview(owner: String, device: String, project: String, chat: String) throws -> Self {
        try chatControl(RemoteControl.stopCrossReview, prefix: RemoteControl.stopCrossReviewPrefix, owner: owner, device: device, project: project, chat: chat)
    }
    /// Interrupts the stuck `turn` and sends its request again (`RemoteChat.canRetryStuckTurn`).
    public static func retryStuckTurn(owner: String, device: String, project: String, chat: String, turn: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.retryStuckTurn, digest: turn, chat: chat), column: RemoteControl.retryStuckTurnPrefix + chat,
                    owner: owner, device: device, project: project)
    }
    /// `choice` is one of `RemoteControl.limitResumeChoices`.
    public static func limitResume(owner: String, device: String, project: String, chat: String, choice: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.limitResume, input: choice, chat: chat), column: RemoteControl.limitResumePrefix + chat,
                    owner: owner, device: device, project: project)
    }
    /// Stops one background task or sub-agent of the chat, or all of them without `task`.
    public static func stopBackgroundTask(owner: String, device: String, project: String, chat: String, task: String? = nil) throws -> Self {
        try control(RemoteControl(action: RemoteControl.stopBackgroundTask, input: task, chat: chat), column: RemoteControl.stopBackgroundTaskPrefix + chat,
                    owner: owner, device: device, project: project)
    }
    /// Stops the chat's running coding worker; its edits stay.
    public static func stopCodingWorker(owner: String, device: String, project: String, chat: String) throws -> Self {
        try chatControl(RemoteControl.stopCodingWorker, prefix: RemoteControl.stopCodingWorkerPrefix, owner: owner, device: device, project: project, chat: chat)
    }
    /// Turns the Mac's own summaries of running turns on or off, for all projects.
    public static func setTurnProgressAutoSummary(owner: String, device: String, project: String, enabled: Bool) throws -> Self {
        try control(RemoteControl(action: RemoteControl.setTurnProgressAutoSummary, enabled: enabled),
                    column: RemoteControl.turnProgressAutoSummaryPrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Gives the Mac the language that the user chose on the web.
    public static func setLanguage(owner: String, device: String, project: String, language: AppLanguage) throws -> Self {
        try control(RemoteControl(action: RemoteControl.setLanguage, language: language.rawValue),
                    column: RemoteControl.setLanguagePrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Turns the coordinator's autonomy off. The Mac refuses `enabled`, which only a confirmed `DirectDangerousAction.enableAutonomy` may set.
    public static func setAutonomyEnabled(owner: String, device: String, project: String, enabled: Bool) throws -> Self {
        try control(RemoteControl(action: RemoteControl.setAutonomyEnabled, enabled: enabled),
                    column: RemoteControl.setAutonomyEnabledPrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Lowers the project's autonomy mode. The Mac refuses a higher one.
    public static func setProjectAutonomyMode(owner: String, device: String, project: String, mode: ProjectAutonomyMode) throws -> Self {
        try control(RemoteControl(action: RemoteControl.setProjectAutonomyMode, input: mode.rawValue),
                    column: RemoteControl.setProjectAutonomyModePrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Gives the coordinator another agent; `chat` is its conversation that the user saw.
    public static func setCoordinatorAgent(owner: String, device: String, project: String, agent: String, chat: String? = nil) throws -> Self {
        try control(RemoteControl(action: RemoteControl.setCoordinatorAgent, chat: chat, agent: agent),
                    column: RemoteControl.setCoordinatorAgentPrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Gives the finished and stuck autonomous tasks of `project`, or of all shared projects, to one chat.
    public static func handOffAutonomousTasks(owner: String, device: String, project: String, allProjects: Bool) throws -> Self {
        let scope = allProjects ? RemoteControl.allProjectsScope : project.lowercased()
        return try control(RemoteControl(action: RemoteControl.handOffAutonomousTasks, scope: scope),
                           column: RemoteControl.handOffAutonomousTasksPrefix + scope, owner: owner, device: device, project: project)
    }
    /// Clears the Mac's `error` or `warning`; `text` is the one the user saw in `RemoteHostNotices`.
    public static func dismissHostNotice(owner: String, device: String, project: String, notice: String, text: String?) throws -> Self {
        try control(RemoteControl(action: RemoteControl.dismissHostNotice, digest: text, input: notice),
                    column: RemoteControl.dismissHostNoticePrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Hides the alert `id` (`RemoteHostHealthAlert.id`) on the web until a newer crash.
    public static func dismissHostHealthAlert(owner: String, device: String, project: String, id: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.dismissHostHealthAlert, digest: id),
                    column: RemoteControl.dismissHostHealthAlertPrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Builds and releases the pool that the user saw (`RemoteReadyPoolSummary.poolDigest`). The Mac refuses another one.
    public static func flushVerificationPool(owner: String, device: String, project: String, poolDigest: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.flushVerificationPool, digest: poolDigest),
                    column: RemoteControl.flushVerificationPoolPrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Hides the failure of the release pool that the user saw (`RemoteReadyPoolSummary.failureID`). The Mac keeps a newer one.
    public static func dismissPoolFailure(owner: String, device: String, project: String, id: String) throws -> Self {
        try control(RemoteControl(action: RemoteControl.dismissPoolFailure, digest: id),
                    column: RemoteControl.dismissPoolFailurePrefix + project.lowercased(), owner: owner, device: device, project: project)
    }
    /// Answers a form that is too large for `answer`, after the client loaded all of it (`RemoteInteractionDetail`).
    public static func answerInteraction(owner: String, device: String, project: String, chat: String, interaction: String, digest: String,
                                         answers: [String: String]) throws -> Self {
        try control(RemoteControl(action: RemoteControl.answerInteraction, digest: digest, chat: chat, interaction: interaction, formAnswers: answers),
                    column: RemoteControl.answerInteractionPrefix + chat, owner: owner, device: device, project: project)
    }
    private static func control(_ control: RemoteControl, column: String, owner: String, device: String, project: String) throws -> Self {
        Self(owner: owner, device: device, project: project, chat: column, kind: controlKind, text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    private static func chatControl(_ action: String, prefix: String, owner: String, device: String, project: String, chat: String) throws -> Self {
        try control(RemoteControl(action: action, chat: chat), column: prefix + chat, owner: owner, device: device, project: project)
    }
    public static func uiActions(owner: String, device: String, project: String, session: String, events: [RemoteUIActionEvent]) throws -> Self {
        guard !session.isEmpty, session.utf8.count <= UIActionEvent.maxTokenBytes,
              !events.isEmpty, events.count <= RemoteControl.maxUIActionsPerBatch else { throw RemoteFailure.invalidCommand }
        try events.forEach { try $0.validate() }
        let control = RemoteControl(action: RemoteControl.uiActions, events: events)
        return Self(owner: owner, device: device, project: project, chat: RemoteControl.uiActionsChatPrefix + session, kind: controlKind,
                    text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    public func control() throws -> RemoteControl {
        guard kind == Self.controlKind, text.utf8.count <= RemoteControl.textBytes,
              let control = try? JSONDecoder().decode(RemoteControl.self, from: Data(text.utf8)) else { throw RemoteFailure.invalidCommand }
        return control
    }
    public init(owner: String, device: String, project: String, chat: String, kind: String, text: String = "", approval: String? = nil, turn: String? = nil, photos: [RemotePhoto] = []) {
        id = UUID().uuidString.lowercased(); self.owner = owner; self.device = device
        self.project = project; self.chat = chat; self.kind = kind; self.text = text
        self.approval = approval; self.turn = turn; status = "pending"
        self.photos = photos.isEmpty ? nil : photos
    }
    public func validate() throws {
        guard UUID(uuidString: id) != nil, UUID(uuidString: project) != nil,
              !chat.isEmpty, text.utf8.count <= Self.textBytes,
              Self.kinds.contains(kind),
              !Self.messageKinds.contains(kind) || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !(photos ?? []).isEmpty || !(attachment_ids ?? []).isEmpty,
              !["allow", "deny", "answer"].contains(kind) || approval.flatMap(UUID.init(uuidString:)) != nil,
              (turn?.utf8.count ?? 0) <= 500
        else { throw RemoteFailure.invalidCommand }
        if let ids = attachment_ids {
            guard Self.messageKinds.contains(kind), (1...4).contains(ids.count), Set(ids).count == ids.count else { throw RemoteFailure.invalidCommand }
        }
        if kind == "answer" {
            guard let answers, answers.count <= RemoteInteraction.questionLimit, text.isEmpty, turn == nil, (photos ?? []).isEmpty, settings == nil,
                  answers.allSatisfy({ !$0.key.isEmpty && $0.key.utf8.count <= RemoteInteraction.textLimit * 4 && $0.value.utf8.count <= RemoteInteraction.answerBytes }),
                  answers.reduce(0, { $0 + $1.key.utf8.count + $1.value.utf8.count }) <= 24_000 else { throw RemoteFailure.invalidCommand }
        } else if answers != nil { throw RemoteFailure.invalidCommand }
        if kind == "interrupt" {
            guard let turn, !turn.isEmpty else { throw RemoteFailure.invalidCommand }
        }
        if kind == "queue" || kind == "interrupt" {
            guard approval == nil else { throw RemoteFailure.invalidCommand }
        }
        if kind == "queue", text.hasPrefix(Self.chatReadPrefix) {
            _ = try chatReadCompletionID()
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", text.hasPrefix(Self.attentionResolvePrefix) {
            let rawID = String(text.dropFirst(Self.attentionResolvePrefix.count))
            guard let id = UUID(uuidString: rawID),
                  chat == Self.attentionChatPrefix + id.uuidString.lowercased(),
                  turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", text.hasPrefix(Self.handoffDismissPrefix) {
            _ = try handoffDismissID()
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", text.hasPrefix(Self.handoffLaunchPrefix) {
            _ = try handoffLaunchPayload()
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", text.hasPrefix(Self.handoffPlanAutoPrefix) {
            _ = try handoffPlanAutoPayload()
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", text.hasPrefix(Self.handoffPlanPausePrefix) {
            _ = try handoffPlanPauseID()
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", text.hasPrefix(Self.handoffPlanCancelPrefix) {
            _ = try handoffPlanCancelID()
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", text.hasPrefix(Self.handoffPlanStageNextPrefix) {
            _ = try handoffPlanStageNextPayload()
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", text.hasPrefix(Self.handoffPlanStepConfigPrefix) {
            _ = try handoffPlanStepConfigPayload()
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else {
                throw RemoteFailure.invalidCommand
            }
        }
        if kind == "queue", [Self.handoffPlanStepActionPrefix, Self.handoffPlanDequeuePrefix, Self.handoffPlanClosePrefix, Self.handoffPlanLaunchQueuedPrefix,
                              Self.handoffPlanDeliveryPolicyPrefix].contains(where: text.hasPrefix) {
            if text.hasPrefix(Self.handoffPlanStepActionPrefix) { _ = try handoffPlanStepActionPayload() }
            else if text.hasPrefix(Self.handoffPlanDeliveryPolicyPrefix) { _ = try handoffPlanDeliveryPolicyPayload() }
            else if text.hasPrefix(Self.handoffPlanDequeuePrefix) { _ = try handoffPlanDequeueID() }
            else if text.hasPrefix(Self.handoffPlanLaunchQueuedPrefix) { _ = try handoffPlanLaunchQueuedID() }
            else { _ = try handoffPlanCloseID() }
            guard turn == nil, (photos ?? []).isEmpty, (attachment_ids ?? []).isEmpty, settings == nil else { throw RemoteFailure.invalidCommand }
        }
        if Self.webKinds.contains(kind) {
            guard approval == nil, turn == nil, (photos ?? []).isEmpty, settings == nil,
                  kind == "restore" ? text.isEmpty : (createsWebChat && text.count <= WebChats.searchLimit
                      && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else { throw RemoteFailure.invalidCommand }
        }
        if kind == "file" {
            let path = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !path.isEmpty, text.utf8.count <= 4096, !text.contains("\n"), !text.contains("\0"),
                  approval == nil, turn == nil, (photos ?? []).isEmpty, settings == nil else { throw RemoteFailure.invalidCommand }
        }
        if kind == "restart" {
            guard chat == Self.restartChatPrefix + id.lowercased(), text.isEmpty, approval == nil, turn == nil,
                  (photos ?? []).isEmpty, settings == nil else { throw RemoteFailure.invalidCommand }
        }
        if kind == Self.controlKind {
            let control = try control()
            switch control.action {
            case RemoteControl.runBackupNow:
                guard chat == RemoteControl.backupNowChatPrefix, control.backupConfig == nil else { throw RemoteFailure.invalidCommand }
            case RemoteControl.configureBackup:
                guard chat == RemoteControl.backupConfigChatPrefix, let config = control.backupConfig else { throw RemoteFailure.invalidCommand }
                _ = try config.validated()
            case RemoteControl.restoreColdSession:
                try requireChat(control, prefix: RemoteControl.restoreColdSessionPrefix)
            case RemoteControl.runColdOffloadNow:
                guard chat == RemoteControl.runColdOffloadChat else { throw RemoteFailure.invalidCommand }
            case RemoteControl.cancelColdOffload:
                guard chat == RemoteControl.cancelColdOffloadChat else { throw RemoteFailure.invalidCommand }
            case RemoteControl.resetSkippedColdSessions:
                guard chat == RemoteControl.resetSkippedColdSessionsChat else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setProjectHidden:
                guard control.hidden != nil, chat == RemoteControl.projectHiddenPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setAutonomyEnabled:
                guard control.enabled != nil, chat == RemoteControl.setAutonomyEnabledPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setProjectAutonomyMode:
                guard control.input.flatMap(ProjectAutonomyMode.init(rawValue:)) != nil,
                      chat == RemoteControl.setProjectAutonomyModePrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setCoordinatorAgent:
                guard control.agent?.isEmpty == false, chat == RemoteControl.setCoordinatorAgentPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.handOffAutonomousTasks:
                guard let scope = control.scope?.lowercased(), scope == RemoteControl.allProjectsScope || scope == project.lowercased(),
                      chat == RemoteControl.handOffAutonomousTasksPrefix + scope else { throw RemoteFailure.invalidCommand }
            case RemoteControl.backlogCardAction:
                guard let card = control.card, !card.isEmpty, chat == RemoteControl.backlogCardPrefix + card,
                      control.cardAction.flatMap(RemoteBacklogCardEntry.Action.init) != nil, control.digest?.isEmpty == false,
                      (control.input?.count ?? 0) <= RemoteBacklogCard.answerLimit else { throw RemoteFailure.invalidCommand }
            case RemoteControl.retryBacklogGrooming:
                guard let card = control.card, !card.isEmpty, chat == RemoteControl.backlogCardPrefix + card,
                      control.digest?.isEmpty == false else { throw RemoteFailure.invalidCommand }
            case RemoteControl.narrowProjectAccess:
                guard chat == RemoteControl.narrowProjectAccessPrefix + project.lowercased(),
                      let operation = control.cardAction, RemoteControl.narrowingOperations.contains(operation),
                      let value = control.input, !value.isEmpty, value.utf8.count <= 4096, !DirectRemoteProtocol.hasControlCharacters(value) else { throw RemoteFailure.invalidCommand }
            case RemoteControl.compactChat:
                guard let target = control.chat, !target.isEmpty, chat == RemoteControl.compactChatPrefix + target else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setDefaultModel:
                guard chat == RemoteControl.defaultModelPrefix + project.lowercased(), control.projectOnly != nil,
                      let model = control.model, !model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, model.utf8.count <= Self.modelBytes,
                      (control.effort?.utf8.count ?? 0) <= Self.effortBytes else { throw RemoteFailure.invalidCommand }
            case RemoteControl.stopCrossReview:
                try requireChat(control, prefix: RemoteControl.stopCrossReviewPrefix)
            case RemoteControl.stopCodingWorker:
                try requireChat(control, prefix: RemoteControl.stopCodingWorkerPrefix)
            case RemoteControl.retryStuckTurn:
                try requireChat(control, prefix: RemoteControl.retryStuckTurnPrefix)
                guard let turn = control.digest, !turn.isEmpty, turn.utf8.count <= 500 else { throw RemoteFailure.invalidCommand }
            case RemoteControl.limitResume:
                try requireChat(control, prefix: RemoteControl.limitResumePrefix)
                guard let choice = control.input, RemoteControl.limitResumeChoices.contains(choice) else { throw RemoteFailure.invalidCommand }
            case RemoteControl.stopBackgroundTask:
                try requireChat(control, prefix: RemoteControl.stopBackgroundTaskPrefix)
                guard (control.input?.count ?? 0) <= 200 else { throw RemoteFailure.invalidCommand }
            case RemoteControl.answerInteraction:
                try requireChat(control, prefix: RemoteControl.answerInteractionPrefix)
                guard control.interaction.flatMap(UUID.init(uuidString:)) != nil, control.digest?.utf8.count == 64,
                      let answers = control.answers?.values, answers.values.allSatisfy({ $0.utf8.count <= RemoteInteraction.answerBytes }) else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setTurnProgressAutoSummary:
                guard control.enabled != nil, chat == RemoteControl.turnProgressAutoSummaryPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setLanguage:
                guard control.language.flatMap(AppLanguage.init(rawValue:)) != nil,
                      chat == RemoteControl.setLanguagePrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.dismissHostNotice:
                guard let notice = control.input, [RemoteControl.errorNotice, RemoteControl.warningNotice].contains(notice),
                      chat == RemoteControl.dismissHostNoticePrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.toggleJob:
                guard control.enabled != nil else { throw RemoteFailure.invalidCommand }
                try requireID(control.job, prefix: RemoteControl.jobTogglePrefix)
            case RemoteControl.deleteJob:
                try requireID(control.job, prefix: RemoteControl.jobDeletePrefix)
            case RemoteControl.stopJobRun, RemoteControl.checkJobQuota:
                guard control.job.flatMap(UUID.init(uuidString:)) != nil else { throw RemoteFailure.invalidCommand }
                try requireID(control.request, prefix: control.action == RemoteControl.stopJobRun ? RemoteControl.jobStopPrefix : RemoteControl.jobQuotaPrefix)
            case RemoteControl.dismissHostHealthAlert:
                guard control.digest?.isEmpty == false, chat == RemoteControl.dismissHostHealthAlertPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.dismissPoolFailure:
                guard control.digest?.isEmpty == false, chat == RemoteControl.dismissPoolFailurePrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.flushVerificationPool:
                guard control.digest?.utf8.count == 64, chat == RemoteControl.flushVerificationPoolPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.assistantDecisionFeedback:
                try requireID(control.decisionID, prefix: RemoteControl.assistantDecisionPrefix)
                guard RemoteControl.isAssistantFeedback(control.input),
                      (control.overrideReason?.count ?? 0) <= AssistantDecisionRecord.textLimit else { throw RemoteFailure.invalidCommand }
            case RemoteControl.assistantRedoDecision:
                try requireID(control.decisionID, prefix: RemoteControl.assistantRedoPrefix)
                guard RemoteControl.isAssistantFeedback(control.input), control.digest?.utf8.count == 64 else { throw RemoteFailure.invalidCommand }
            case RemoteControl.assistantBriefingDismiss:
                guard let scope = control.scope.flatMap(AssistantBriefingDismissScope.init(rawValue:)) else { throw RemoteFailure.invalidCommand }
                let entry: String?
                switch scope {
                case .item: entry = control.episodeKey ?? control.id
                case .decision: entry = control.id
                case .shipped, .decisionsMade, .fixedInBackground, .allViewed: entry = scope.rawValue
                }
                guard let entry, !entry.isEmpty, chat == RemoteControl.assistantDismissPrefix + entry else { throw RemoteFailure.invalidCommand }
            case RemoteControl.assistantPlanAction:
                try requireID(control.runID, prefix: RemoteControl.assistantPlanPrefix)
                guard control.planAction.flatMap(AssistantPlanUserAction.init(rawValue:)) != nil, control.digest?.isEmpty == false else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setAssistantMode:
                guard control.mode.flatMap(AssistantMode.init(rawValue:)) != nil,
                      chat == RemoteControl.setAssistantModePrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setOfflineBacklogWorker:
                guard control.enabled != nil, chat == RemoteControl.setOfflineBacklogWorkerPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setProjectDeliveryBoundary:
                guard control.deliveryBoundary.flatMap(ProjectDeliveryBoundary.init(rawValue:)) != nil,
                      chat == RemoteControl.setProjectDeliveryBoundaryPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            case RemoteControl.setAssistantProjectEnabled:
                guard control.enabled != nil, chat == RemoteControl.setAssistantProjectEnabledPrefix + project.lowercased() else { throw RemoteFailure.invalidCommand }
            default: break
            }
            guard approval == nil, turn == nil, (photos ?? []).isEmpty, settings == nil else { throw RemoteFailure.invalidCommand }
        }
        let photos = photos ?? []
        guard photos.count <= RemotePhoto.maximumCount,
              photos.isEmpty || Self.messageKinds.contains(kind), Set(photos.map(\.id)).count == photos.count else { throw RemoteFailure.invalidPhoto }
        try photos.forEach { try $0.validate() }
        if ["create", "configure"].contains(kind) {
            guard let settings, approval == nil, turn == nil else { throw RemoteFailure.invalidCommand }
            try settings.options.validate()
            if kind == "create" {
                guard createsChat, settings.expected == nil, settings.expectedProjectAccess == nil else { throw RemoteFailure.invalidCommand }
            } else {
                guard text.isEmpty, photos.isEmpty, let expected = settings.expected, settings.expectedProjectAccess != nil,
                      // An add-on change is checked against the add-ons the phone saw.
                      settings.options.addOns == nil || expected.addOns != nil else { throw RemoteFailure.invalidCommand }
                try expected.validate()
            }
        } else if settings != nil { throw RemoteFailure.invalidCommand }
    }
    private func requireChat(_ control: RemoteControl, prefix: String) throws {
        guard let target = control.chat, !target.isEmpty, chat == prefix + target else { throw RemoteFailure.invalidCommand }
    }
    private func requireID(_ value: String?, prefix: String) throws {
        guard let id = value.flatMap(UUID.init(uuidString:)), chat == prefix + id.uuidString.lowercased() else { throw RemoteFailure.invalidCommand }
    }
    /// Where the web composer placed photo N (from 1) inside the text.
    private static let photoMarker = try? NSRegularExpression(pattern: #"\[((?:Фото|Image) #?(\d+))\]"#)
    /// Keep received files for the conversation, including uncertain submissions; never overwrite.
    /// A photo with a marker in the text is named there; the others are listed after the text.
    public func photoPrompt(directory: URL) throws -> String {
        try validate()
        guard let photos, !photos.isEmpty else { return text }
        let folder = directory.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        #if os(macOS)
        try MobilePhotoRetention.register(folder: folder, chat: chat)
        #endif
        var paths: [String] = []
        for photo in photos {
            let file = folder.appendingPathComponent(photo.id.uuidString + ".jpg")
            try photo.data.write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            paths.append(file.path)
        }
        let prompt = NSMutableString(string: text)
        var placed = Set<Int>()
        for match in (Self.photoMarker?.matches(in: text, range: NSRange(location: 0, length: prompt.length)) ?? []).reversed() {
            guard let number = Int(prompt.substring(with: match.range(at: 2))), paths.indices.contains(number - 1) else { continue }
            prompt.replaceCharacters(in: match.range, with: paths[number - 1])
            placed.insert(number - 1)
        }
        let text = prompt as String
        paths = paths.indices.filter { !placed.contains($0) }.map { paths[$0] }
        guard !paths.isEmpty else { return text }
        return text + "\n\n" + L10n.text("Прикреплённые фотографии (открой для обработки):", "Attached photos (open to process):") + "\n" + paths.joined(separator: "\n")
    }
}
/// One privacy-safe Web UI interaction event sent in a `RemoteControl.uiActions` batch.
public struct RemoteUIActionEvent: Codable, Sendable, Equatable {
    /// Epoch timestamp in milliseconds from the Web client.
    public var ts: Double
    public var session: String
    public var screen: String
    public var element: String
    public var action: String
    public var category: String
    public var friction: String?
    public var project: String?
    public var chat: String?
    public var target: String?
    public var outcome: String?
    public var durationMs: Int?

    public init(ts: Double, session: String, screen: String, element: String, action: String, category: String,
                friction: String? = nil, project: String? = nil, chat: String? = nil, target: String? = nil,
                outcome: String? = nil, durationMs: Int? = nil) {
        self.ts = ts; self.session = session; self.screen = screen; self.element = element
        self.action = action; self.category = category; self.friction = friction
        self.project = project; self.chat = chat; self.target = target; self.outcome = outcome; self.durationMs = durationMs
    }

    public func validate() throws {
        guard ts.isFinite, ts > 0,
              !session.isEmpty, session.utf8.count <= UIActionEvent.maxTokenBytes,
              !screen.isEmpty, screen.utf8.count <= UIActionEvent.maxTokenBytes,
              !element.isEmpty, element.utf8.count <= UIActionEvent.maxIdentifierBytes,
              UIActionKind(rawValue: action) != nil,
              UIActionCategory(rawValue: category) != nil else { throw RemoteFailure.invalidCommand }
        if let friction, UIFrictionSignal(rawValue: friction) == nil { throw RemoteFailure.invalidCommand }
        if let project, UUID(uuidString: project) == nil { throw RemoteFailure.invalidCommand }
        if let chat, chat.utf8.count > UIActionEvent.maxIdentifierBytes { throw RemoteFailure.invalidCommand }
        if let target, target.utf8.count > UIActionEvent.maxIdentifierBytes { throw RemoteFailure.invalidCommand }
        if let outcome, outcome.utf8.count > UIActionEvent.maxTokenBytes { throw RemoteFailure.invalidCommand }
        if let durationMs, durationMs < 0 || durationMs > 86_400_000 { throw RemoteFailure.invalidCommand }
    }

    public func toUIActionEvent() -> UIActionEvent? {
        guard let kind = UIActionKind(rawValue: action),
              let cat = UIActionCategory(rawValue: category) else { return nil }
        return UIActionEvent(
            date: Date(timeIntervalSince1970: ts / 1000.0),
            surface: .web,
            sessionID: session,
            screen: screen,
            elementID: element,
            action: kind,
            category: cat,
            frictionSignal: friction.flatMap(UIFrictionSignal.init(rawValue:)),
            projectID: project.flatMap(UUID.init(uuidString:)),
            chatID: chat,
            targetID: target,
            outcome: outcome,
            durationMs: durationMs
        )
    }
}

/// Payload of a `control` command. `WorkspaceModel.executeRemote` rejects an action it does not know.
public struct RemoteControl: Codable, Sendable, Equatable {
    public static let textBytes = 65_536
    public static let maxUIActionsPerBatch = 50
    public static let runJob = "run_job"
    public static let jobChatPrefix = "job:"
    // Each routine action has its own chat column, so an uncertain `run_job` cannot hold back a stop or a pause.
    /// Turns the schedule of `job` on or off (`enabled`).
    public static let toggleJob = "toggle_job"
    /// Synthetic chat column prefix (`job-toggle:<jobID>`).
    public static let jobTogglePrefix = "job-toggle:"
    /// Stops the run `request` of `job`, or cancels its wait for quota.
    public static let stopJobRun = "stop_job_run"
    /// Synthetic chat column prefix (`job-stop:<runID>`).
    public static let jobStopPrefix = "job-stop:"
    /// Checks the quota for the waiting run `request` of `job` now; the run goes on when there is some.
    public static let checkJobQuota = "check_job_quota"
    /// Synthetic chat column prefix (`job-quota:<runID>`).
    public static let jobQuotaPrefix = "job-quota:"
    /// Deletes `job` with its run history; chats of its runs stay.
    public static let deleteJob = "delete_job"
    /// Synthetic chat column prefix (`job-delete:<jobID>`).
    public static let jobDeletePrefix = "job-delete:"
    public static let cardAction = "card_action"
    /// The user checked an unconfirmed card action, or takes back one that has not started.
    public static let unlockCard = "unlock_card"
    /// Followed by the card's digest.
    public static let cardChatPrefix = "card:"
    /// Cancels one auto-ready `light` item from Web Overview.
    public static let cancelAutoReady = "cancel_auto_ready"
    /// Followed by the backlog item key.
    public static let autoReadyChatPrefix = "auto-ready:"
    /// A click on a `RemoteBacklogCard`: `card`, `cardAction`, `digest`, and for a decision `answers` and `input`.
    public static let backlogAction = "backlog_action"
    /// Followed by the card's ID.
    public static let backlogChatPrefix = "backlog-card:"
    /// A click on a `RemoteBacklogCardEntry`: `card`, `cardAction`, `digest`, and for `ask_coordinator` an optional `input`.
    public static let backlogCardAction = "backlog_card_action"
    /// Prepares a `RemoteBacklogCardEntry` again after its grooming failed: `card` and `digest`.
    public static let retryBacklogGrooming = "retry_backlog_grooming"
    /// Synthetic chat column prefix, followed by the entry's ID.
    public static let backlogCardPrefix = "backlog-item:"
    /// Removes a deliverables event from Overview.
    public static let dismissAutonomyEvent = "dismiss_autonomy_event"
    /// Resolves an open autonomy event of any kind, as the Mac's "Resolved".
    public static let resolveAutonomyEvent = "resolve_autonomy_event"
    /// Moves the note `file` of the backlog inbox to its `done` folder.
    public static let archiveInboxNote = "archive_inbox_note"
    /// Followed by `file`.
    public static let inboxNotePrefix = "inbox-note:"
    /// The name of one visible Markdown file, never a path; `backlog_inbox_reconciler.py` checks the same.
    public static func isInboxNoteFile(_ name: String) -> Bool {
        name.utf8.count <= 255 && name.lowercased().hasSuffix(".md") && !name.hasPrefix(".") && !name.contains("..")
            && !name.unicodeScalars.contains { $0 == "/" || $0 == "\\" || $0.properties.generalCategory == .control }
    }
    /// Followed by `eventID`.
    public static let autonomyEventChatPrefix = "autonomy-event:"
    /// `eventID` that stands for every deliverables event of the shared projects.
    public static let allDeliverables = "all-deliverables"
    /// Web/mobile focus or typing heartbeat every 30 s.
    public static let presenceHeartbeat = "presence_heartbeat"
    /// Synthetic chat column prefix for presence heartbeats (`presence:<chatID|app>`).
    public static let presenceChatPrefix = "presence:"
    /// Per-chat opt-out toggle ("Don't answer for me") for idle chat takeover.
    public static let setIdleTakeoverOptOut = "set_idle_takeover_opt_out"
    /// Synthetic chat column prefix for idle takeover opt-out commands (`takeover-opt-out:<chatID>`).
    public static let takeoverOptOutChatPrefix = "takeover-opt-out:"
    /// Collapses or expands a staged handoff card without dismissing the proposal.
    public static let setHandoffHidden = "set_handoff_hidden"
    /// Synthetic chat column prefix for handoff visibility commands (`handoff-hidden:<proposalID>`).
    public static let handoffHiddenChatPrefix = "handoff-hidden:"
    /// Batched privacy-safe Web UI interaction events for local UX friction analysis.
    public static let uiActions = "ui_actions"
    /// Synthetic chat column prefix for Web UI action batches (`ui-actions:<sessionID>`).
    public static let uiActionsChatPrefix = "ui-actions:"
    /// Starts a new conversation with the Overview coordinator: `input` is its first message, `chat` the coordinator chat
    /// that the user saw and replaces, absent when there was none. `agent` optionally names the agent of the new conversation.
    public static let startCoordinator = "start_coordinator"
    /// Synthetic chat column prefix, followed by `newCoordinatorChat`.
    public static let coordinatorChatPrefix = "coordinator:"
    public static let newCoordinatorChat = "new"
    /// Turns the coordinator's autonomy off (`enabled` false). Turning it on needs `DirectDangerousAction.enableAutonomy`.
    public static let setAutonomyEnabled = "set_autonomy_enabled"
    /// Synthetic chat column prefix (`autonomy-enabled:<lowercase project ID>`).
    public static let setAutonomyEnabledPrefix = "autonomy-enabled:"
    /// Lowers the autonomy of the command's project to the mode `input`. A higher one needs `DirectDangerousAction.raiseProjectAutonomyMode`.
    public static let setProjectAutonomyMode = "set_project_autonomy_mode"
    /// Synthetic chat column prefix (`autonomy-mode:<lowercase project ID>`).
    public static let setProjectAutonomyModePrefix = "autonomy-mode:"
    /// Gives the coordinator the agent `agent`, one of `RemoteProject.coordinatorAgents`; its conversation goes to the archive.
    /// `chat` is the coordinator chat that the user saw; without it the Mac does not compare.
    public static let setCoordinatorAgent = "set_coordinator_agent"
    /// Synthetic chat column prefix (`coordinator-agent:<lowercase project ID>`).
    public static let setCoordinatorAgentPrefix = "coordinator-agent:"
    /// Starts one chat that sorts out the finished and stuck autonomous tasks of `scope`: the command's project or `allProjectsScope`.
    /// A chat that already has the same tasks is kept instead.
    public static let handOffAutonomousTasks = "hand_off_autonomous_tasks"
    /// Synthetic chat column prefix, followed by the lowercase scope.
    public static let handOffAutonomousTasksPrefix = "autonomy-handoff:"
    public static let allProjectsScope = "all"
    /// Settles a waiting chat (`reply`, `failed`, `coordinatorPaused`, or `important` unless `resolved` is false) from Overview, Decisions or the chat menu.
    public static let dismissChatWaiting = "dismiss_chat_waiting"
    /// Synthetic chat column prefix for dismissing a waiting chat (`chat-waiting:<chatID>`).
    public static let chatWaitingPrefix = "chat-waiting:"
    /// Sends one offered quick-reply option from `TurnCheck.question` to a waiting chat (`chat`, `input`, `digest` = `checkedAt`).
    public static let answerChatQuestion = "answer_chat_question"
    /// Synthetic chat column prefix for answering a waiting chat question (`chat-answer:<chatID>`).
    public static let chatAnswerPrefix = "chat-answer:"
    /// Refreshes account limits on the Mac; `input` optionally names a provider (`codex`, `claude`, `antigravity`), nil refreshes all installed providers.
    public static let refreshAccountLimits = "refresh_account_limits"
    /// Synthetic chat column prefix for account limit refresh commands (`account-limits:<provider|all>`).
    public static let accountLimitsChatPrefix = "account-limits:"
    public static let allAccountLimits = "all"
    /// Connects the agent if needed and releases the queue of `chat`.
    public static let retryQueue = "retry_queue"
    /// Synthetic chat column prefix (`queue-retry:<chatID>`).
    public static let queueRetryChatPrefix = "queue-retry:"
    /// Removes the queued messages of `chat`.
    public static let clearQueue = "clear_queue"
    /// Synthetic chat column prefix (`queue-clear:<chatID>`).
    public static let queueClearChatPrefix = "queue-clear:"
    /// Archives `chat`, which must be idle. A chat whose worktree is gone is archived also while its agent is offline.
    public static let archiveChat = "archive_chat"
    /// Synthetic chat column prefix (`archive-chat:<chatID>`).
    public static let archiveChatPrefix = "archive-chat:"
    /// Deletes `chat`, active or archived, for good; it needs `confirmed`.
    public static let deleteChat = "delete_chat"
    /// Synthetic chat column prefix (`delete-chat:<chatID>`).
    public static let deleteChatPrefix = "delete-chat:"
    /// Starts a backup of the databases.
    public static let runBackupNow = "run_backup_now"
    /// The whole synthetic chat column of `runBackupNow`.
    public static let backupNowChatPrefix = "backup:now"
    /// Replaces the backup settings with `backupConfig`.
    public static let configureBackup = "configure_backup"
    /// The whole synthetic chat column of `configureBackup`.
    public static let backupConfigChatPrefix = "backup:config"
    /// Brings the session of `chat` back from Google Drive.
    public static let restoreColdSession = "restore_cold_session"
    /// Synthetic chat column prefix (`cold-restore:<chatID>`).
    public static let restoreColdSessionPrefix = "cold-restore:"
    /// Moves the sessions of old chats to Google Drive now, also while the nightly run is off. The whole synthetic chat column follows
    /// each of these actions.
    public static let runColdOffloadNow = "run_cold_offload_now"
    public static let runColdOffloadChat = "cold-offload:run"
    /// Stops the running offload; the sessions that are already in Google Drive stay there.
    public static let cancelColdOffload = "cancel_cold_offload"
    public static let cancelColdOffloadChat = "cold-offload:cancel"
    /// Lets the app try the chats again that it gave up on.
    public static let resetSkippedColdSessions = "reset_skipped_cold_sessions"
    public static let resetSkippedColdSessionsChat = "cold-offload:reset"
    /// Hides the command's project in the Mac's sidebar, or shows it again (`hidden`).
    public static let setProjectHidden = "set_project_hidden"
    /// Synthetic chat column prefix (`project-hidden:<lowercase project ID>`).
    public static let projectHiddenPrefix = "project-hidden:"
    /// Takes a right away from the command's project: `cardAction` is one of `narrowingOperations`, `input` its value.
    /// The Mac refuses a change that would add a right.
    public static let narrowProjectAccess = "narrow_project_access"
    /// Synthetic chat column prefix (`project-narrow:<lowercase project ID>`).
    public static let narrowProjectAccessPrefix = "project-narrow:"
    public static let narrowRole = "role", removeAddOn = "remove_add_on", folderReadOnly = "folder_read_only", removeFolder = "remove_folder",
                      removeAccessPreset = "remove_access_preset"
    public static let narrowingOperations = [narrowRole, removeAddOn, folderReadOnly, removeFolder, removeAccessPreset]
    /// Compacts the context of `chat`, which must be idle, without queued messages or pending requests.
    public static let compactChat = "compact_chat"
    /// Synthetic chat column prefix (`compact-chat:<chatID>`).
    public static let compactChatPrefix = "compact-chat:"
    /// Makes `model` with `effort` the default of new chats: the command's project only, or all projects (`projectOnly`).
    public static let setDefaultModel = "set_default_model"
    /// Synthetic chat column prefix (`default-model:<lowercase project ID>`).
    public static let defaultModelPrefix = "default-model:"
    /// Stops the running cross-review of `chat`, whether its author or its reviewer works.
    public static let stopCrossReview = "stop_cross_review"
    /// Synthetic chat column prefix (`cross-review-stop:<chatID>`).
    public static let stopCrossReviewPrefix = "cross-review-stop:"
    /// Interrupts the stuck turn of `chat` and sends its request again; `digest` is the turn the user saw.
    public static let retryStuckTurn = "retry_stuck_turn"
    /// Synthetic chat column prefix (`retry-stuck-turn:<chatID>`).
    public static let retryStuckTurnPrefix = "retry-stuck-turn:"
    /// `input` arms, cancels or dismisses the continuation of `chat` after a usage limit.
    public static let limitResume = "limit_resume"
    /// Synthetic chat column prefix (`limit-resume:<chatID>`).
    public static let limitResumePrefix = "limit-resume:"
    public static let armLimitResume = "arm", cancelLimitResume = "cancel", dismissLimitResume = "dismiss"
    public static let limitResumeChoices = [armLimitResume, cancelLimitResume, dismissLimitResume]
    /// Stops the background task or sub-agent `input` of `chat`; without `input` all of them.
    public static let stopBackgroundTask = "stop_background_task"
    /// Synthetic chat column prefix (`stop-task:<chatID>`).
    public static let stopBackgroundTaskPrefix = "stop-task:"
    /// Stops the running coding worker of `chat`.
    public static let stopCodingWorker = "stop_coding_worker"
    /// Synthetic chat column prefix (`stop-coding-worker:<chatID>`).
    public static let stopCodingWorkerPrefix = "stop-coding-worker:"
    /// Answers the pending form `interaction` of `chat` with `answers` (question ID -> answer); `digest` is the one of `RemoteInteractionDetail`.
    public static let answerInteraction = "answer_interaction"
    /// Synthetic chat column prefix (`interaction-answer:<chatID>`).
    public static let answerInteractionPrefix = "interaction-answer:"
    /// Turns automatic turn summaries on or off (`enabled`).
    public static let setTurnProgressAutoSummary = "set_turn_progress_auto_summary"
    /// Synthetic chat column prefix (`turn-progress-auto:<lowercase project ID>`).
    public static let turnProgressAutoSummaryPrefix = "turn-progress-auto:"
    /// Changes the Mac's interface language to `language`.
    public static let setLanguage = "set_language"
    /// Synthetic chat column prefix (`app-language:<lowercase project ID>`).
    public static let setLanguagePrefix = "app-language:"
    /// Clears the Mac's notice `input`; `digest` is the text the user saw.
    public static let dismissHostNotice = "dismiss_host_notice"
    /// Synthetic chat column prefix (`host-notice-dismiss:<lowercase project ID>`).
    public static let dismissHostNoticePrefix = "host-notice-dismiss:"
    public static let errorNotice = "error", warningNotice = "warning"
    /// Hides the health alert `digest` on the web.
    public static let dismissHostHealthAlert = "dismiss_host_health_alert"
    /// Synthetic chat column prefix (`host-health-dismiss:<lowercase project ID>`).
    public static let dismissHostHealthAlertPrefix = "host-health-dismiss:"
    /// Builds the release pool `digest` now and restarts the app when its chats are idle.
    public static let flushVerificationPool = "flush_verification_pool"
    /// Synthetic chat column prefix (`flush-verification-pool:<lowercase project ID>`).
    public static let flushVerificationPoolPrefix = "flush-verification-pool:"
    /// Hides the failure `digest` of the release pool on the Mac and the web.
    public static let dismissPoolFailure = "dismiss_pool_failure"
    /// Synthetic chat column prefix (`pool-failure-dismiss:<lowercase project ID>`).
    public static let dismissPoolFailurePrefix = "pool-failure-dismiss:"
    /// Saves what the user thinks of the assistant's decision `decisionID`: `input`, and optionally `overrideReason`.
    public static let assistantDecisionFeedback = "assistant_decision_feedback"
    /// Synthetic chat column prefix (`assistant-decision:<lowercase decision ID>`).
    public static let assistantDecisionPrefix = "assistant-decision:"
    /// Takes back the unpublished decision `decisionID` with the feedback `input`; `digest` is its `redoDigest`. A published one needs
    /// `DirectDangerousAction.assistantRedoDecision`.
    public static let assistantRedoDecision = DirectDangerousAction.assistantRedoDecision.rawValue
    /// Synthetic chat column prefix (`assistant-redo:<lowercase decision ID>`).
    public static let assistantRedoPrefix = "assistant-redo:"
    /// Closes entries of the briefing: `scope` is an `AssistantBriefingDismissScope`, `episodeKey` or `id` names the entry of `item` and `id` the one
    /// of `decision`. With `projectOnly` only those of the command's project.
    public static let assistantBriefingDismiss = "assistant_briefing_dismiss"
    /// Synthetic chat column prefix, followed by the name of the entry, or by the scope of a whole block.
    public static let assistantDismissPrefix = "assistant-dismiss:"
    /// Answers the waiting plan of the run `runID` with `planAction` (`AssistantPlanUserAction`); `digest` is the plan the user saw.
    public static let assistantPlanAction = "assistant_plan_action"
    /// Synthetic chat column prefix (`assistant-plan:<lowercase run ID>`).
    public static let assistantPlanPrefix = "assistant-plan:"
    /// Lowers the assistant to `mode`; `off` always works. A higher one needs `DirectDangerousAction.setAssistantMode`.
    public static let setAssistantMode = DirectDangerousAction.setAssistantMode.rawValue
    /// Synthetic chat column prefix (`assistant-mode:<lowercase project ID>`).
    public static let setAssistantModePrefix = "assistant-mode:"
    /// Takes the network from the backlog workers of the command's project (`enabled` true). Giving it back needs
    /// `DirectDangerousAction.setOfflineBacklogWorker`.
    public static let setOfflineBacklogWorker = DirectDangerousAction.setOfflineBacklogWorker.rawValue
    /// Synthetic chat column prefix (`offline-backlog-worker:<lowercase project ID>`).
    public static let setOfflineBacklogWorkerPrefix = "offline-backlog-worker:"
    /// Keeps autonomous work on the command's project off its main branch (`deliveryBoundary` is `client`). `own` needs
    /// `DirectDangerousAction.setProjectDeliveryBoundary`.
    public static let setProjectDeliveryBoundary = DirectDangerousAction.setProjectDeliveryBoundary.rawValue
    /// Synthetic chat column prefix (`project-delivery-boundary:<lowercase project ID>`).
    public static let setProjectDeliveryBoundaryPrefix = "project-delivery-boundary:"
    /// Takes the command's project away from the assistant (`enabled` false). Giving it one needs
    /// `DirectDangerousAction.setAssistantProjectEnabled`.
    public static let setAssistantProjectEnabled = DirectDangerousAction.setAssistantProjectEnabled.rawValue
    /// Synthetic chat column prefix (`assistant-project:<lowercase project ID>`).
    public static let setAssistantProjectEnabledPrefix = "assistant-project:"
    /// Feedback that the ledger keeps whole.
    public static func isAssistantFeedback(_ text: String?) -> Bool {
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return text.count <= AssistantDecisionRecord.textLimit
    }
    /// Always refused as commands: they need a confirmation that only the direct connection gives (`DirectConfirmationGate`).
    public static let addProject = DirectDangerousAction.addProject.rawValue
    public static let deleteProject = DirectDangerousAction.deleteProject.rawValue
    public static let launchPlanStepFullAccess = DirectDangerousAction.launchPlanStepFullAccess.rawValue
    public static let widenProjectRole = DirectDangerousAction.widenProjectRole.rawValue
    public static let enableProjectAddOn = DirectDangerousAction.enableProjectAddOn.rawValue
    public static let addProjectFolder = DirectDangerousAction.addProjectFolder.rawValue
    public static let grantProjectFolderWrite = DirectDangerousAction.grantProjectFolderWrite.rawValue
    public static let enableProjectAccessPreset = DirectDangerousAction.enableProjectAccessPreset.rawValue
    public static let relocateProject = DirectDangerousAction.relocateProject.rawValue
    public static let runOverviewCardAction = DirectDangerousAction.runOverviewCardAction.rawValue
    public static let enableAutonomy = DirectDangerousAction.enableAutonomy.rawValue
    public static let clearAutonomyPause = DirectDangerousAction.clearAutonomyPause.rawValue
    public static let installWatchdog = DirectDangerousAction.installWatchdog.rawValue
    public static let raiseProjectAutonomyMode = DirectDangerousAction.raiseProjectAutonomyMode.rawValue
    public static let confirmManualLive = DirectDangerousAction.confirmManualLive.rawValue
    public static let applySettingsProposal = DirectDangerousAction.applySettingsProposal.rawValue
    public static let cancelOrphanTrain = DirectDangerousAction.cancelOrphanTrain.rawValue
    public static let runNeedsNetworkStandard = DirectDangerousAction.runNeedsNetworkStandard.rawValue
    public var action: String
    public var job: String?
    public var card: String?
    public var cardAction: String?
    public var digest: String?
    public var input: String?
    /// `OverviewActionRecord.id`, or `JobRun.id` for `stop_job_run` and `check_job_quota`.
    public var request: String?
    /// `AutonomyBacklogWorkItem.itemKey`.
    public var itemKey: String?
    /// Target chat ID for `presence_heartbeat`, `set_idle_takeover_opt_out`, `dismiss_chat_waiting`, `answer_chat_question`, `retry_queue`, `clear_queue`, `archive_chat`, `compact_chat`, `delete_chat`, `stop_cross_review`, `retry_stuck_turn`, `limit_resume`, `stop_background_task`, `stop_coding_worker`, or `answer_interaction`; the replaced chat for `start_coordinator`.
    public var chat: String?
    /// True when the remote user is actively typing in `chat`.
    public var typing: Bool?
    /// Target opt-out flag for `set_idle_takeover_opt_out`.
    public var disabled: Bool?
    /// Whether `dismiss_chat_waiting` marks the question as resolved so repeats stay dismissed (defaults to true).
    public var resolved: Bool?
    /// Batched UI interaction events for `ui_actions`.
    public var events: [RemoteUIActionEvent]?
    /// `OverviewAutonomyEvent.id` or `allDeliverables`.
    public var eventID: String?
    /// `answers` in JSON: a list for `backlog_action`, an object for `answer_interaction`.
    public enum Answers: Codable, Sendable, Equatable {
        /// The option chosen for each question of a backlog decision, -1 for none.
        case options([Int])
        /// Question ID -> an option's label or free text.
        case values([String: String])
        public var options: [Int]? { if case .options(let list) = self { list } else { nil } }
        public var values: [String: String]? { if case .values(let map) = self { map } else { nil } }
        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            self = if let list = try? container.decode([Int].self) { .options(list) } else { .values(try container.decode([String: String].self)) }
        }
        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .options(let list): try container.encode(list)
            case .values(let map): try container.encode(map)
            }
        }
    }
    public var answers: Answers?
    /// `RemoteInteraction.id` for `answer_interaction`.
    public var interaction: String?
    /// Target staged handoff proposal ID for `set_handoff_hidden`.
    public var proposalID: String?
    /// Target collapsed state for `set_handoff_hidden`, or hidden state for `set_project_hidden`.
    public var hidden: Bool?
    /// New settings for `configure_backup`.
    public var backupConfig: RemoteBackupConfig?
    /// The user confirmed `delete_chat`.
    public var confirmed: Bool?
    /// For `card_action`: the client showed the card's whole body from `RemoteOverviewCardBody` for this `digest`.
    public var bodyLoaded: Bool?
    /// New default for `set_default_model`; without `effort` the Mac keeps its default level when the model has it.
    public var model: String?
    public var effort: String?
    public var projectOnly: Bool?
    /// New state for `set_turn_progress_auto_summary`, `toggle_job`, `set_autonomy_enabled`, `set_offline_backlog_worker` and `set_assistant_project_enabled`.
    public var enabled: Bool?
    /// The agent's tag for `set_coordinator_agent` and `start_coordinator`, as in `RemoteProject.coordinatorAgents`.
    public var agent: String?
    /// A project ID or `allProjectsScope` for `hand_off_autonomous_tasks`.
    public var scope: String?
    /// `AppLanguage` for `set_language`.
    public var language: String?
    /// The file name for `archive_inbox_note`.
    public var file: String?
    /// `AssistantDecisionRecord.id` for `assistant_decision_feedback` and `assistant_redo_decision`.
    public var decisionID: String?
    public var overrideReason: String?
    /// The entry that `assistant_briefing_dismiss` closes.
    public var id: String?
    public var episodeKey: String?
    /// `AssistantRunRecord.id` and the answer for `assistant_plan_action`.
    public var runID: String?
    public var planAction: String?
    /// `AssistantMode` for `set_assistant_mode`.
    public var mode: String?
    /// `ProjectDeliveryBoundary` for `set_project_delivery_boundary`.
    public var deliveryBoundary: String?
    public init(action: String, job: String? = nil, card: String? = nil, cardAction: String? = nil, digest: String? = nil, input: String? = nil, request: String? = nil, itemKey: String? = nil, chat: String? = nil, typing: Bool? = nil, disabled: Bool? = nil, resolved: Bool? = nil, events: [RemoteUIActionEvent]? = nil, eventID: String? = nil, answers: [Int]? = nil, proposalID: String? = nil, hidden: Bool? = nil, backupConfig: RemoteBackupConfig? = nil, confirmed: Bool? = nil, bodyLoaded: Bool? = nil, model: String? = nil, effort: String? = nil, projectOnly: Bool? = nil, enabled: Bool? = nil, interaction: String? = nil, formAnswers: [String: String]? = nil, agent: String? = nil, scope: String? = nil, language: String? = nil, file: String? = nil,
                decisionID: String? = nil, overrideReason: String? = nil, id: String? = nil, episodeKey: String? = nil, runID: String? = nil, planAction: String? = nil, mode: String? = nil,
                deliveryBoundary: String? = nil) {
        self.decisionID = decisionID; self.overrideReason = overrideReason; self.id = id; self.episodeKey = episodeKey
        self.runID = runID; self.planAction = planAction; self.mode = mode; self.deliveryBoundary = deliveryBoundary
        self.file = file; self.interaction = interaction; self.agent = agent; self.scope = scope; self.language = language
        self.action = action; self.job = job; self.card = card; self.cardAction = cardAction; self.digest = digest; self.input = input; self.request = request; self.itemKey = itemKey; self.chat = chat; self.typing = typing; self.disabled = disabled; self.resolved = resolved; self.events = events; self.eventID = eventID; self.answers = answers.map(Answers.options) ?? formAnswers.map(Answers.values); self.proposalID = proposalID; self.hidden = hidden; self.backupConfig = backupConfig; self.confirmed = confirmed; self.bodyLoaded = bodyLoaded; self.model = model; self.effort = effort; self.projectOnly = projectOnly; self.enabled = enabled
    }
}
public enum RemoteFailure: Error, LocalizedError {
    case configuration, signedOut, request(Int), invalidCommand, uncertain, duplicate
    case invalidPhoto, photoSetup, settingsSetup
    case interactionSetup, invalidAnswer, restartSetup
    case realtimeSetup, realtimeProtocol, realtimeTimeout
    case keychain(OSStatus)
    public var errorDescription: String? {
        switch self {
        case .invalidPhoto: L10n.text("Не удалось подготовить фото. Выбери до 4 изображений; каждое должно помещаться в 512 КБ после сжатия.", "Could not prepare photos. Choose up to 4 images; each must fit within 512 KB after compression.")
        case .photoSetup: L10n.text("Для отправки фото обнови схему мобильного доступа в Supabase (миграция photos).", "To send photos, update the Supabase mobile access schema (photos migration).")
        case .settingsSetup: L10n.text("Для выбора модели и доступа обнови схему мобильного доступа в Supabase и приложение на Mac.", "To choose a model and access mode, update the Supabase mobile access schema and Mac app.")
        case .interactionSetup: L10n.text("Чтобы отвечать на вопросы, ставить сообщения в очередь и выбирать роль с телефона, обнови схему мобильного доступа в Supabase (миграция interactions) и приложение на Mac.", "To answer questions, queue messages and choose roles from the phone, update the Supabase mobile access schema (interactions migration) and the Mac app.")
        case .restartSetup: L10n.text("Чтобы перезапускать Switchboard с телефона, обнови схему мобильного доступа в Supabase (миграция restart).", "To restart Switchboard from the phone, update the Supabase mobile access schema (restart migration).")
        case .invalidAnswer: L10n.text("Ответь на все обязательные вопросы. Ничего не отправлено.", "Answer every required question. Nothing was sent.")
        case .configuration: L10n.text("Проверь HTTPS URL Supabase и публичный ключ.", "Check the Supabase HTTPS URL and public key.")
        case .signedOut: L10n.text("Войди в Supabase заново.", "Sign in to Supabase again.")
        case .keychain(let code): Self.keychainDescription(code, language: L10n.language)
        case .request(let code): L10n.text("Ошибка Supabase (\(code)).", "Supabase error (\(code)).")
        case .invalidCommand: L10n.text("Команда недоступна или устарела.", "Command unavailable or stale.")
        case .uncertain: L10n.text("Результат неизвестен. Проверь историю; автоматического повтора нет.", "Outcome unknown. Check history; no automatic retry.")
        case .duplicate: L10n.text("Команда уже обработана или её результат неизвестен.", "Command already handled or its outcome is unknown.")
        case .realtimeSetup: L10n.text("Обнови схему мобильного доступа в Supabase до версии 2.", "Update the Supabase mobile access schema to version 2.")
        case .realtimeProtocol: L10n.text("Не удалось подписаться на защищённые события Supabase. Проверь настройки Realtime.", "Could not subscribe to private Supabase events. Check Realtime settings.")
        case .realtimeTimeout: L10n.text("Сервер не ответил вовремя. Восстанавливаем соединение.", "The server did not respond in time. Reconnecting.")
        }
    }
    static func keychainDescription(_ code: OSStatus, language: AppLanguage) -> String {
        L10n.text("Не удалось получить доступ к сессии в Связке ключей (код \(code)). Проверь, что Связка ключей разблокирована и доступ для Switchboard разрешён.", "Could not access the session in Keychain (code \(code)). Check that Keychain is unlocked and Switchboard is allowed access.", language: language)
    }
}
extension RemoteFailure {
    /// The cloud answered and refused the rows themselves (a constraint, a size limit): the same upload would fail again.
    /// Sign-in failures, timeouts and server errors are connection problems and go to the usual recovery.
    public var refusedRows: Bool {
        guard case .request(let code) = self else { return false }
        return (400..<500).contains(code) && ![401, 403, 408, 429].contains(code)
    }
    /// The Keychain cannot answer right now (a locked screen, an early boot); the same call can succeed later.
    public var isTransientKeychain: Bool {
        guard case .keychain(let code) = self else { return false }
        return code == errSecInteractionNotAllowed || code == errSecNotAvailable
    }
}
/// A command submit failed in a way that proves the queue does not hold it.
public struct RemoteNotStored: Error, LocalizedError {
    public let cause: Error
    public var errorDescription: String? { cause.localizedDescription }
}
public enum RemoteVault {
    /// Pre-rename service name of the Supabase session: renaming it would mean copying the stored session secret.
    /// Remove when the session is stored under a new service after a sign-in or a migration.
    public static let defaultService = AppIdentity.mobileRemoteKeychainService
    public static func read(_ account: String, service: String = defaultService) -> Data? {
        try? readChecked(account, service: service)
    }
    public static func readChecked(_ account: String, service: String = defaultService) throws -> Data? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account,
            kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        try check(status, missingAllowed: true)
        return status == errSecSuccess ? result as? Data : nil
    }
    static func check(_ status: OSStatus, missingAllowed: Bool = false) throws {
        guard status == errSecSuccess || (missingAllowed && status == errSecItemNotFound) else {
            throw RemoteFailure.keychain(status)
        }
    }
    public static func save(_ data: Data?, account: String, service: String = defaultService) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecAttrAccount as String: account]
        if let data {
            let changes: [String: Any] = [kSecValueData as String: data]
            let result = SecItemUpdate(query as CFDictionary, changes as CFDictionary)
            if result == errSecItemNotFound {
                var item = query; item[kSecValueData as String] = data
                item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                try check(SecItemAdd(item as CFDictionary, nil))
            } else { try check(result) }
        } else { try check(SecItemDelete(query as CFDictionary), missingAllowed: true) }
    }
    public static func readCheckedAsync(_ account: String, service: String = defaultService) async throws -> Data? {
        try await KeychainOffMain.run { try readChecked(account, service: service) }
    }
    public static func saveAsync(_ data: Data?, account: String, service: String = defaultService) async throws {
        try await KeychainOffMain.run { try save(data, account: account, service: service) }
    }
}
/// Injectable storage keeps authentication tests independent of real Keychain sessions.
public struct RemoteSessionStorage: Sendable {
    public var read: @Sendable (String) throws -> Data?
    public var write: @Sendable (Data?, String) throws -> Void
    public init(read: @escaping @Sendable (String) throws -> Data?, write: @escaping @Sendable (Data?, String) throws -> Void) {
        self.read = read; self.write = write
    }
    public static let keychain = Self(read: { try RemoteVault.readChecked($0) }, write: { try RemoteVault.save($0, account: $1) })
}

public actor RemoteAPI {
    private struct Session: Codable, Sendable {
        var access_token: String
        var refresh_token: String
        var expires_at: Double?
        var user: User
        struct User: Codable, Sendable { var id: String }
    }
    private let transport: URLSession
    private let base: URL
    private let key: String
    private let account: String
    private let storage: RemoteSessionStorage
    private var session: Session?
    private var sessionLoaded = false
    private var sessionLoadTask: Task<Session?, Error>?
    private var refreshTask: Task<Session, Error>?
    private var authGeneration = UUID()
    public init(url: String, key: String, transport: URLSession? = nil, storage: RemoteSessionStorage = .keychain) throws {
        guard let base = URL(string: url), base.scheme == "https", base.host != nil,
              base.user == nil, base.password == nil, base.query == nil, base.fragment == nil,
              base.path.isEmpty || base.path == "/", !key.isEmpty, !key.hasPrefix("sb_secret_") else { throw RemoteFailure.configuration }
        if key.hasPrefix("ey") {
            let pieces = key.split(separator: ".")
            guard pieces.count == 3 else { throw RemoteFailure.configuration }
            var payload = String(pieces[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
            guard let data = Data(base64Encoded: payload),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any], json["role"] as? String == "anon" else { throw RemoteFailure.configuration }
        } else if !key.hasPrefix("sb_publishable_") { throw RemoteFailure.configuration }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil; configuration.httpCookieStorage = nil
        self.transport = transport ?? URLSession(configuration: configuration)
        self.storage = storage
        self.base = base; self.key = key; account = base.absoluteString
    }
    /// Loads the persisted session off-actor on first use so `init` never blocks `@MainActor` on a Keychain prompt.
    private func ensureSessionLoaded() async throws -> Session? {
        if sessionLoaded { return session }
        if let sessionLoadTask { return try await sessionLoadTask.value }
        let generation = authGeneration
        let storage = self.storage
        let account = self.account
        let task = Task<Session?, Error> {
            let raw = try await KeychainOffMain.run { try storage.read(account) }
            return raw.flatMap { try? JSONDecoder().decode(Session.self, from: $0) }
        }
        sessionLoadTask = task
        defer { if authGeneration == generation { sessionLoadTask = nil } }
        let loaded = try await task.value
        guard authGeneration == generation else { return session }
        session = loaded
        sessionLoaded = true
        return loaded
    }
    public func owner() async throws -> String {
        // Identity lookup must not initiate a token refresh before network
        // reachability is known (e.g. opening the phone in airplane mode).
        if let session = try await ensureSessionLoaded() { return session.user.id }
        guard let refreshTask else { throw RemoteFailure.signedOut }
        let generation = authGeneration
        let value = try await refreshTask.value
        guard generation == authGeneration else { throw RemoteFailure.signedOut }
        return value.user.id
    }
    public func signIn(email: String, password: String) async throws {
        let data = try await request("auth/v1/token?grant_type=password", method: "POST", body: JSONEncoder().encode(["email": email, "password": password]), auth: false)
        let value = try JSONDecoder().decode(Session.self, from: data)
        let encoded = try JSONEncoder().encode(value)
        let storage = self.storage
        let account = self.account
        try await KeychainOffMain.run { try storage.write(encoded, account) }
        authGeneration = UUID(); sessionLoadTask?.cancel(); sessionLoadTask = nil
        session = value; sessionLoaded = true
    }
    public func signOut() async throws {
        authGeneration = UUID(); refreshTask?.cancel(); refreshTask = nil
        sessionLoadTask?.cancel(); sessionLoadTask = nil
        session = nil; sessionLoaded = true
        let storage = self.storage
        let account = self.account
        try await KeychainOffMain.run { try storage.write(nil, account) }
    }
    /// The request provably never left this Mac, so the server cannot have consumed the refresh token.
    private static func isLocalPreSendError(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        return [.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost,
                .dataNotAllowed, .internationalRoamingOff, .callIsActive].contains(code)
    }
    private func validSession() async throws -> Session {
        if let refreshTask {
            let generation = authGeneration
            let value = try await refreshTask.value
            guard authGeneration == generation else { throw RemoteFailure.signedOut }
            return value
        }
        guard let current = try await ensureSessionLoaded() else { throw RemoteFailure.signedOut }
        // Re-check after awaiting initial load in case another caller already started a refresh.
        if let refreshTask {
            let generation = authGeneration
            let value = try await refreshTask.value
            guard authGeneration == generation else { throw RemoteFailure.signedOut }
            return value
        }
        guard (current.expires_at ?? 0) < Date().timeIntervalSince1970 + 120 else { return current }
        // One refresh for concurrent REST and socket requests. Never retry an
        // uncertain refresh, and never restore a session after sign-out. Only a
        // refresh that was never sent gives the old session back.
        let generation = authGeneration
        let storage = self.storage
        let account = self.account
        let task = Task<Session, Error> {
            // Invalidate the old refresh token before sending, but preserve the
            // Keychain item and its user-granted ACL. Delete/re-add loses that ACL.
            // Empty data restores as signed out after a crash or uncertain refresh.
            // If this write fails (a locked Keychain), nothing was sent and the session stays usable.
            try await KeychainOffMain.run { try storage.write(Data(), account) }
            try Task.checkCancellation()
            guard self.authGeneration == generation else { throw RemoteFailure.signedOut }
            self.session = nil
            do {
                let data = try await self.request("auth/v1/token?grant_type=refresh_token", method: "POST",
                    body: JSONEncoder().encode(["refresh_token": current.refresh_token]), auth: false)
                let value = try JSONDecoder().decode(Session.self, from: data)
                try Task.checkCancellation()
                guard self.authGeneration == generation else { throw RemoteFailure.signedOut }
                let encoded = try JSONEncoder().encode(value)
                try await KeychainOffMain.run { try storage.write(encoded, account) }
                guard self.authGeneration == generation else { throw RemoteFailure.signedOut }
                self.session = value
                return value
            } catch {
                if case RemoteFailure.keychain = error { throw error }
                guard Self.isLocalPreSendError(error), self.authGeneration == generation else { throw RemoteFailure.signedOut }
                let encoded = try JSONEncoder().encode(current)
                try await KeychainOffMain.run { try storage.write(encoded, account) }
                guard self.authGeneration == generation else { throw RemoteFailure.signedOut }
                self.session = current
                throw error
            }
        }
        refreshTask = task
        defer { if authGeneration == generation { refreshTask = nil } }
        return try await task.value
    }
    public func realtimeCredentials() async throws -> RemoteRealtimeCredentials {
        let value = try await validSession()
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        components.scheme = "wss"; components.path = "/realtime/v1/websocket"
        components.queryItems = [URLQueryItem(name: "apikey", value: key), URLQueryItem(name: "vsn", value: "1.0.0")]
        return RemoteRealtimeCredentials(url: components.url!, owner: value.user.id, token: value.access_token)
    }
    /// Internal so feature extensions in other files (push devices) share authentication and error mapping.
    func request(_ path: String, method: String = "GET", body: Data? = nil, auth: Bool = true, prefer: String? = nil, contentType: String = "application/json") async throws -> Data {
        let credentials = auth ? try await validSession() : nil
        try Task.checkCancellation()
        guard let url = URL(string: base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + path) else { throw RemoteFailure.configuration }
        var req = URLRequest(url: url); req.httpMethod = method; req.httpBody = body; req.timeoutInterval = 20
        req.setValue(key, forHTTPHeaderField: "apikey")
        if let credentials { req.setValue("Bearer " + credentials.access_token, forHTTPHeaderField: "Authorization") }
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if let prefer { req.setValue(prefer, forHTTPHeaderField: "Prefer") }
        let (data, response) = try await transport.data(for: req)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            // The server refused this token before its local expiry: the next request refreshes it. This one is never retried.
            if status == 401, let credentials, session?.access_token == credentials.access_token { session?.expires_at = 0 }
            throw RemoteFailure.request(status)
        }
        return data
    }
    public func checkRealtimeSchema() async throws {
        do {
            let version = try JSONDecoder().decode(Int.self, from: await request("rest/v1/rpc/remote_protocol_version", method: "POST", body: Data("{}".utf8)))
            guard version == 2 else { throw RemoteFailure.realtimeSetup }
        } catch RemoteFailure.request(404) { throw RemoteFailure.realtimeSetup }
    }
    /// `keepsProjects`: the schema has `remote_overview_version`, so an unchanged project list stays home.
    /// Returns the size of the sent body.
    @discardableResult
    public func publishChanges(_ device: RemoteDevice, previous: RemoteSnapshot?, keepsProjects: Bool = false) async throws -> Int {
        let body = try JSONEncoder().encode(RemoteSnapshotPatch(device: device, previous: previous, keepsProjects: keepsProjects))
        _ = try await request("rest/v1/rpc/patch_remote_snapshot", method: "POST", body: body)
        return body.count
    }
    /// Returns false when the cloud schema has neither `control` commands nor a project list that may be left out.
    public func supportsOverview() async throws -> Bool {
        do {
            return try JSONDecoder().decode(Int.self, from: await request("rest/v1/rpc/remote_overview_version", method: "POST", body: Data("{}".utf8))) == 1
        } catch RemoteFailure.request(404) { return false }
    }
    public func changes(device: String, since: Int64) async throws -> RemoteSnapshotDelta? {
        struct Query: Encodable { let device_id: String; let since_revision: Int64 }
        guard UUID(uuidString: device) != nil else { throw RemoteFailure.invalidCommand }
        return try JSONDecoder().decode(RemoteSnapshotDelta?.self, from: await request("rest/v1/rpc/read_remote_changes", method: "POST",
            body: JSONEncoder().encode(Query(device_id: device, since_revision: since))))
    }
    public func command(id: String) async throws -> RemoteCommand? {
        guard UUID(uuidString: id) != nil else { throw RemoteFailure.invalidCommand }
        return try JSONDecoder().decode([RemoteCommand].self, from: await request("rest/v1/remote_commands?select=id,owner,device,project,chat,kind,text,approval,turn,status&id=eq.\(id)&limit=1")).first
    }
    public func devices() async throws -> [RemoteDevice] {
        try JSONDecoder().decode([RemoteDevice].self, from: await request("rest/v1/remote_devices?select=*&limit=20"))
    }
    public func publish(_ device: RemoteDevice) async throws {
        _ = try await request("rest/v1/remote_devices?on_conflict=id", method: "POST", body: JSONEncoder().encode(device), prefer: "resolution=merge-duplicates")
    }
    public func checkPhotoSchema() async throws {
        do { _ = try await request("rest/v1/remote_commands?select=photos&limit=0") }
        catch RemoteFailure.request(400) { throw RemoteFailure.photoSetup }
    }
    public func checkSettingsSchema() async throws {
        do {
            let version = try JSONDecoder().decode(Int.self, from: await request("rest/v1/rpc/remote_settings_version", method: "POST", body: Data("{}".utf8)))
            guard version == 1 else { throw RemoteFailure.settingsSetup }
        } catch RemoteFailure.request(404) { throw RemoteFailure.settingsSetup }
    }
    /// Phone: questions, queue, interrupt-and-send, roles and add-ons need the interactions migration. Throws `interactionSetup`.
    public func checkInteractionSchema() async throws {
        guard try await supportsInteractions() else { throw RemoteFailure.interactionSetup }
    }
    /// Returns false when the cloud schema predates phone answers, queueing and role choices.
    public func supportsInteractions() async throws -> Bool {
        do {
            return try JSONDecoder().decode(Int.self, from: await request("rest/v1/rpc/remote_interactions_version", method: "POST", body: Data("{}".utf8))) == 1
        } catch RemoteFailure.request(404) { return false }
    }
    /// Returns false when the cloud schema predates web chats.
    public func supportsWeb() async throws -> Bool {
        do {
            return try JSONDecoder().decode(Int.self, from: await request("rest/v1/rpc/remote_web_version", method: "POST", body: Data("{}".utf8))) == 1
        } catch RemoteFailure.request(404) { return false }
    }
    public func supportsWebImages() async throws -> Bool {
        do {
            _ = try await request("rest/v1/remote_web_messages?select=images,imageError&limit=0")
            return true
        } catch RemoteFailure.request(400) { return false }
    }
    /// Mac side: upserts a web chat and `messages`; with `keep`, the cloud drops the chat's other messages.
    public func putWebChat(device: String, chat: String, active: Date, messages: [RemoteWebMessage], keep: [String]?) async throws {
        struct Body: Encodable { let device_id: String; let chat_id: String; let active: String; let messages: [RemoteWebMessage]; let keep: [String]? }
        guard UUID(uuidString: device) != nil, !chat.isEmpty, messages.count <= WebChats.messageLimit,
              (keep?.count ?? 0) <= WebChats.messageLimit else { throw RemoteFailure.invalidCommand }
        _ = try await request("rest/v1/rpc/put_remote_web_chat", method: "POST", body: JSONEncoder().encode(Body(
            device_id: device, chat_id: chat, active: ISO8601DateFormatter().string(from: active), messages: messages, keep: keep)))
    }
    /// Mac side: removes a web chat and its messages from the cloud.
    public func dropWebChat(device: String, chat: String) async throws {
        guard UUID(uuidString: device) != nil else { throw RemoteFailure.invalidCommand }
        _ = try await request("rest/v1/rpc/drop_remote_web_chat", method: "POST", body: JSONEncoder().encode(["device_id": device, "chat_id": chat]))
    }
    /// Web chats the cloud holds for this Mac.
    public func webChats(device: String) async throws -> [String] {
        struct Row: Decodable { let chat: String }
        guard UUID(uuidString: device) != nil else { throw RemoteFailure.invalidCommand }
        return try JSONDecoder().decode([Row].self, from: await request("rest/v1/remote_web_chats?select=chat&device=eq.\(device.lowercased())&limit=1000")).map(\.chat)
    }
    /// Phone side: the chat's full messages in order; with `after` (the latest `updated` read before) only rows changed since.
    public func webMessages(device: String, chat: String, after: String? = nil) async throws -> [RemoteWebMessage] {
        try JSONDecoder().decode([RemoteWebMessage].self, from: await request(
            try Self.webRows(device: device, chat: chat, select: "*") + (try after.map { "&updated=gt." + (try Self.queryValue($0)) } ?? "")))
    }
    /// Phone side: IDs of the messages the cloud holds for the chat now. A message that left the chat's window shows only here.
    public func webMessageIDs(device: String, chat: String) async throws -> Set<String> {
        struct Row: Decodable { let id: String }
        return Set(try JSONDecoder().decode([Row].self, from: await request(try Self.webRows(device: device, chat: chat, select: "id"))).map(\.id))
    }
    private static func webRows(device: String, chat: String, select: String) throws -> String {
        guard UUID(uuidString: device) != nil, !chat.isEmpty else { throw RemoteFailure.invalidCommand }
        return "rest/v1/remote_web_messages?select=\(select)&device=eq.\(device.lowercased())&chat=eq.\(try queryValue(chat))&order=seq.asc&limit=\(WebChats.messageLimit)"
    }
    /// Chat IDs and timestamps carry `:` and `+`, which a query string would read as syntax.
    private static func queryValue(_ value: String) throws -> String {
        guard let encoded = value.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")) else { throw RemoteFailure.invalidCommand }
        return encoded
    }
    /// Every schema check the command needs, before a delivery receipt is saved: photos, chat settings, interactions.
    public func preflight(_ command: RemoteCommand) async throws {
        try command.validate()
        if !(command.photos ?? []).isEmpty { try await checkPhotoSchema() }
        if ["create", "configure"].contains(command.kind) { try await checkSettingsSchema() }
        if command.needsInteractionSchema { try await checkInteractionSchema() }
        if command.kind == "restart", !(try await supportsRestart()) { throw RemoteFailure.restartSetup }
    }
    /// Returns false when the cloud schema predates the phone's restart command.
    public func supportsRestart() async throws -> Bool {
        do {
            return try JSONDecoder().decode(Int.self, from: await request("rest/v1/rpc/remote_restart_version", method: "POST", body: Data("{}".utf8))) == 1
        } catch RemoteFailure.request(404) { return false }
    }
    /// Throws `RemoteNotStored` only when the failure proves the queue does not hold the command;
    /// any other failure leaves the outcome unknown.
    public func submit(_ command: RemoteCommand) async throws {
        try command.validate()
        // Authenticate before sending: a failure here means nothing reached the server.
        do { _ = try await validSession() } catch { throw RemoteNotStored(cause: error) }
        do { _ = try await request("rest/v1/remote_commands", method: "POST", body: JSONEncoder().encode(command)) }
        // The ID is the primary key: a conflict means an earlier attempt with this command was stored.
        catch RemoteFailure.request(409) { return }
        // The server answered and rolled back the insert. Timeouts and 5xx stay unknown.
        catch RemoteFailure.request(let code) where (400..<500).contains(code) && code != 408 {
            throw RemoteNotStored(cause: RemoteFailure.request(code))
        }
    }
    public func claim(device: String) async throws -> [RemoteCommand] {
        try JSONDecoder().decode([RemoteCommand].self, from: await request("rest/v1/rpc/claim_remote_command", method: "POST", body: JSONEncoder().encode(["device_id": device])))
    }
    public func finish(id: String, status: String) async throws {
        guard UUID(uuidString: id) != nil else { throw RemoteFailure.invalidCommand }
        _ = try await request("rest/v1/remote_commands?id=eq.\(id)&status=eq.claimed", method: "PATCH", body: JSONEncoder().encode(["status": status]))
    }
    public func commands(device: String) async throws -> [RemoteCommand] {
        guard UUID(uuidString: device) != nil else { throw RemoteFailure.invalidCommand }
        return try JSONDecoder().decode([RemoteCommand].self, from: await request("rest/v1/remote_commands?select=id,owner,device,project,chat,kind,text,approval,turn,status&device=eq.\(device)&order=created.desc&limit=30"))
    }
    public func deleteDevice(_ id: String) async throws {
        guard UUID(uuidString: id) != nil else { throw RemoteFailure.invalidCommand }
        _ = try await request("rest/v1/remote_devices?id=eq.\(id)", method: "DELETE")
    }
}
/// Record intent before contacting an engine. A crash can lose progress, never permit redispatch.
public actor RemoteJournal {
    private let file: URL
    private var entries: Set<String>?
    public init(file: URL) { self.file = file }
    public func begin(_ command: RemoteCommand) throws {
        try command.validate()
        var current: Set<String>
        if let cached = entries {
            current = cached
        } else if FileManager.default.fileExists(atPath: file.path) {
            current = try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: file))
            entries = current
        } else {
            current = []
        }
        guard current.insert(command.id.lowercased()).inserted else { throw RemoteFailure.duplicate }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(current).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        entries = current
    }
}
