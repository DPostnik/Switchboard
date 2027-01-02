import Foundation
import AgentContract
import os

/// Where autonomous work on a project may end up. `client`: only on a branch of its own, never on `main` or `master`.
public enum ProjectDeliveryBoundary: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case own, client
    public static var unknownFallback: Self { .client }
}

public struct Project: Identifiable, Codable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var path: String
    public var accessMode: AccessMode?
    /// Default for interactive chats, independent of scheduled execution permissions.
    public var defaultChatAccessMode: AccessMode?
    /// Role defaults (`AgentRoleID`); nil falls back to the legacy access modes above.
    public var chatRoleID: String?
    public var jobRoleID: String?
    /// Add-ons (`RoleAddOn` raw values; unknown ones are skipped) new chats get on top of the chat role; scheduled jobs never use them.
    public var chatRoleAddOns: [String]?
    /// Folders outside the project a `developer` or `routine-operator` role may use; declared here, never by the agent.
    public var extraRoots: [AgentPermissionProfile.Root]?
    /// Ticked `AccessPreset` ids; nil until the suggested ones are filled in (`migrateAccessPresets`).
    public var accessPresets: [String]?
    /// Shell commands of roles with a shell run in the command sandbox; nil means on.
    public var commandSandbox: Bool?
    /// The project's own command prefixes that run outside the sandbox without a prompt.
    public var sandboxCommands: [String]?
    /// Named Keychain items this project's agents may read under the external boundary (`KeychainItemRule`); set only by the user.
    public var keychainItems: [AgentPermissionProfile.KeychainItem]?
    /// Network-layer proxy credentials injected by `nono` outside the sandbox (`ProxyCredentialRule`); set only by the user.
    public var proxyCredentials: [AgentPermissionProfile.ProxyCredential]?
    /// SSH destinations a chat with `RoleAddOn.ssh` may reach under the external boundary (`SSHTargetRule`); set only by the user.
    public var sshTargets: [AgentPermissionProfile.SSHTarget]?
    /// Provenance of project grants (when, by which source/chat, why). Metadata only; never grants rights.
    public var grantOrigins: [String: GrantOrigin]?
    /// Whether the Developer role reads this project's development env files under the external boundary; nil means on.
    /// Set only by the user in the project settings.
    public var developmentEnvFiles: Bool?
    /// Optional outbound network domain allowlist for the external boundary (`nono` proxy); nil/empty keeps outbound network open.
    public var allowedDomains: [String]?
    /// Sites a `routine-operator` job may import Chrome cookies for.
    public var cookieSites: [String]?
    /// Approved servers from the project's `.mcp.json`: name -> fingerprint of the approved entry (`ProjectMCPServers`).
    public var mcpServers: [String: String]?
    /// Sidebar visibility only; chats, permissions and scheduled work are retained.
    public var hidden: Bool?
    public var isHidden: Bool { hidden == true }
    /// Deleted by the user: hidden, its chats archived, and left out of the hidden projects menu. The record stays so
    /// the archive still lists its chats; restoring one of them or adding the folder again brings the project back.
    public var removed: Bool?
    public var isRemoved: Bool { removed == true }
    /// Agent ID -> model and effort new chats of the project start with; a missing field follows the app default.
    public var chatModels: [String: ModelChoice]?
    /// Agent ID whose model starts new chats in this project; nil follows `SavedState.defaultConnection`.
    public var defaultChatAgent: String?
    /// Optional per-project override for delegating Antigravity (Gemini) coding tasks to a Claude CLI worker.
    public var codingWorker: CodingWorkerOverride?
    /// The Overview module; nil means off. Set only by the user in the project settings.
    public var overview: OverviewModule?
    public var hasOverviewModule: Bool { overview?.enabled == true }
    /// How far the app may act on its own in this project; absent means off.
    public var autonomyMode: ProjectAutonomyMode?
    public var resolvedAutonomyMode: ProjectAutonomyMode { autonomyMode ?? .off }
    /// Set only by the user; absent means `.own`. `autonomyMode` still decides how far work on an own project goes.
    public var deliveryBoundary: ProjectDeliveryBoundary?
    public var resolvedDeliveryBoundary: ProjectDeliveryBoundary { deliveryBoundary ?? .own }
    /// Agent IDs that may see this project's backlog without the user; absent means the agents the project already uses.
    public var autonomyAllowedProviders: [String]?
    /// The project's own files that only one autonomous task may touch at a time (`AutonomyHotspotPolicy`).
    public var autonomyHotspots: [String]?
    /// The project's own files that autonomous work must not change (`AutonomyProtectedPaths.universal`).
    public var autonomyProtectedPaths: [String]?
    /// Checks a finished autonomous branch; absent means that such a branch stays unverified. Set only by the user.
    public var autonomyVerifyCommand: String?
    /// Prepares the dependencies of `autonomyVerifyCommand` on the unchanged base commit. Set only by the user.
    public var autonomyVerifyPrepareCommand: String?
    /// Backlog workers of this project run as `AgentRoleID.autonomyBacklogWorkerOffline`, without network; absent means off.
    /// shortcut: off by default until the offline worker passes its live check (Step 8 of the assistant plan).
    public var allowOfflineBacklogWorker: Bool?
    public var usesOfflineBacklogWorker: Bool { allowOfflineBacklogWorker == true }
    /// Physical semantic memory isolation scope (`funes`); absent defaults to `.isolated` when Semantic Memory is enabled.
    public var memoryScope: SemanticMemoryScope?
    public var resolvedMemoryScope: SemanticMemoryScope { memoryScope ?? .isolated }
    public init(path: String) {
        self.id = UUID(); self.path = URL(fileURLWithPath: path).standardizedFileURL.path
        self.name = URL(fileURLWithPath: path).lastPathComponent
    }
}
/// Model and reasoning effort for new chats at one level (composer pick, project default). A nil field follows the
/// next level, ending at the app default.
public struct ModelChoice: Codable, Hashable, Sendable {
    public var model: String?
    public var effort: String?
    public init(model: String? = nil, effort: String? = nil) { self.model = model; self.effort = effort }
    public var isEmpty: Bool { model == nil && effort == nil }
    /// Each field from the first level that sets it, most specific level first.
    public static func resolve(_ levels: [ModelChoice?]) -> ModelChoice {
        ModelChoice(model: levels.lazy.compactMap { $0?.model }.first, effort: levels.lazy.compactMap { $0?.effort }.first)
    }
}
public extension Project {
    /// Sets or clears the project's default for `agent`; an empty choice removes it.
    mutating func setChatModel(_ choice: ModelChoice, agent: String) {
        var models = chatModels ?? [:]
        models[agent] = choice.isEmpty ? nil : choice
        chatModels = models.isEmpty ? nil : models
    }

    /// Updates `grantOrigins` after changing presets, folders, commands, Keychain items or SSH targets: stamps newly added or widened
    /// grants with `source`/`chatID`/`reason` and drops entries for removed grants.
    mutating func reconcileGrantOrigins(previous: Project, source: String, chatID: String? = nil, reason: String? = nil, now: Date = Date()) {
        let old = previous.grantOrigins ?? [:]
        let oldPresets = Set(previous.accessPresets ?? [])
        let oldFolders = Dictionary((previous.extraRoots ?? []).map { ($0.path, $0.writable) }, uniquingKeysWith: { _, new in new })
        let oldCommands = Set(previous.sandboxCommands ?? [])
        let oldKeychain = Set(KeychainItemRule.usable(previous.keychainItems ?? []))
        let oldProxy = Set(ProxyCredentialRule.usable(previous.proxyCredentials ?? []))
        let oldSSH = Set(SSHTargetRule.usable(previous.sshTargets ?? []))
        let trimmedReason = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        let origin = GrantOrigin(addedAt: now, source: source, chatID: chatID?.isEmpty == false ? chatID : nil,
                                 reason: trimmedReason?.isEmpty == false ? trimmedReason : nil)
        var next: [String: GrantOrigin] = [:]
        for preset in accessPresets ?? [] {
            let key = GrantOrigin.presetKey(preset)
            if oldPresets.contains(preset) { if let existing = old[key] { next[key] = existing } }
            else { next[key] = origin }
        }
        for root in extraRoots ?? [] {
            let key = GrantOrigin.folderKey(root.path)
            if let wasWritable = oldFolders[root.path], !(root.writable && !wasWritable) {
                if let existing = old[key] { next[key] = existing }
            } else { next[key] = origin }
        }
        for command in sandboxCommands ?? [] {
            let key = GrantOrigin.commandKey(command)
            if oldCommands.contains(command) { if let existing = old[key] { next[key] = existing } }
            else { next[key] = origin }
        }
        for item in KeychainItemRule.usable(keychainItems ?? []) {
            let key = GrantOrigin.keychainKey(item)
            if oldKeychain.contains(item) { if let existing = old[key] { next[key] = existing } }
            else { next[key] = origin }
        }
        for cred in ProxyCredentialRule.usable(proxyCredentials ?? []) {
            let key = GrantOrigin.proxyKey(cred.name)
            if oldProxy.contains(cred) { if let existing = old[key] { next[key] = existing } }
            else { next[key] = origin }
        }
        for target in SSHTargetRule.usable(sshTargets ?? []) {
            let key = GrantOrigin.sshTargetKey(target)
            if oldSSH.contains(target) { if let existing = old[key] { next[key] = existing } }
            else { next[key] = origin }
        }
        grantOrigins = next.isEmpty ? nil : next
    }
}

/// Validates outbound domain allowlist entries for `nono` proxy `network.allow_domain`.
/// Accepts plain hostnames (`api.github.com`) and single-leading-wildcard domains (`*.googleapis.com`);
/// rejects schemes, paths, ports, whitespace, control characters and bare wildcards.
public enum AllowedDomainRule {
    public static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty, trimmed.count <= 253 else { return nil }
        guard !trimmed.contains("://"), !trimmed.contains("/"), !trimmed.contains(":"),
              !trimmed.contains(where: { $0.isWhitespace || $0.isNewline }) else { return nil }
        let host: Substring
        if trimmed.hasPrefix("*.") {
            host = trimmed.dropFirst(2)
            guard !host.isEmpty, !host.contains("*") else { return nil }
        } else {
            guard !trimmed.contains("*") else { return nil }
            host = Substring(trimmed)
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return nil }
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        }
        return trimmed
    }

    /// Valid, normalized, deduplicated domains in sorted order.
    public static func usable(_ raw: [String]) -> [String] {
        Array(Set(raw.compactMap(normalize))).sorted()
    }
}

/// Provenance of a project permission grant: when, by which source/chat, and why it was added.
/// Metadata only; enforcement never reads this (PERMISSIONS.md, invariant 1).
public struct GrantOrigin: Codable, Hashable, Sendable {
    public var addedAt: Date
    public var source: String
    public var chatID: String?
    public var reason: String?
    public init(addedAt: Date = Date(), source: String, chatID: String? = nil, reason: String? = nil) {
        self.addedAt = addedAt; self.source = source; self.chatID = chatID; self.reason = reason
    }
    public static func presetKey(_ id: String) -> String { "preset:\(id)" }
    public static func folderKey(_ path: String) -> String { "folder:\(path)" }
    public static func commandKey(_ prefix: String) -> String { "command:\(prefix)" }
    public static func keychainKey(_ item: AgentPermissionProfile.KeychainItem) -> String {
        "keychain:\(KeychainItemRule.label(item))"
    }
    public static func proxyKey(_ name: String) -> String { "proxy:\(name)" }
    public static func sshTargetKey(_ target: AgentPermissionProfile.SSHTarget) -> String { "ssh:\(SSHTargetRule.destination(target))" }
    public func summary(language: AppLanguage = L10n.language) -> String {
        let day = addedAt.formatted(date: .abbreviated, time: .omitted)
        let originLabel = source == "proposal"
            ? L10n.text("из запроса агента", "from agent request", language: language)
            : L10n.text("в настройках", "in settings", language: language)
        var text = L10n.text("Добавлено \(day) (\(originLabel))", "Added \(day) (\(originLabel))", language: language)
        if let reason, !reason.isEmpty { text += ": \(reason)" }
        return text
    }
}
public enum AccessMode: String, Codable, CaseIterable, Sendable, UnknownTolerantEnum {
    case standard, fullAccess
    public static var unknownFallback: Self { .standard }

    public var title: String { self == .fullAccess ? L10n.text("Полный доступ", "Full access") : L10n.text("С подтверждениями", "Ask for approval") }

}
/// Legacy decode-only provenance kept on `Chat.handoffOrigin` so existing `metadata.sqlite` rows remain readable and downgrade-safe.
public struct HandoffProvenance: Codable, Hashable, Sendable {
    public let id: UUID
    public let conversation: ConversationID
    public let session: AgentSessionReference
    public let revision: String
    public let capturedAt: Date
    public init(id: UUID = UUID(), conversation: ConversationID, session: AgentSessionReference, revision: String, capturedAt: Date) {
        self.id = id; self.conversation = conversation; self.session = session
        self.revision = revision; self.capturedAt = capturedAt
    }
}

public enum ChatAutonomyRoleKind: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
    case wakeupAudit, takeoverAudit
    /// The log of one assistant investigation. Create its chat with `archived = true`: an older build reads the role as `unknown`, which is
    /// not `isWakeupAudit` there, and only the archive keeps the chat out of active and busy work.
    case assistantAudit
    case unknown
    /// A strict Reader too (`Chat.isStrictReader`).
    public static var unknownFallback: Self { .unknown }
}

/// Where the raw CLI files of a chat's session are.
public enum ColdSessionState: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
    /// `hot`: on this Mac. `verifyingUpload` with a `remoteObjectID`: the upload is verified and the local files may be partly removed.
    case hot, offloading, verifyingUpload, cold, restoring
    /// Safe to act on: a restore looks at the local files first and never overwrites them.
    public static var unknownFallback: Self { .cold }
}
/// Why a session was not offloaded or restored. The raw values are stored.
public enum ColdSessionErrorCode: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case tooLarge = "too_large", keyExportRequired = "key_export_required", unsupportedProvider = "unsupported_provider"
    case unsupportedAgent = "unsupported_agent", sessionBusy = "session_busy", sessionMissing = "session_missing"
    case remoteMissing = "remote_missing", archiveDamaged = "archive_damaged", keyMissing = "key_missing", cancelled, failed
    case authRequired = "auth_required", network, quotaExceeded = "quota_exceeded", rcloneNotInstalled = "rclone_not_installed"
    case checksumMismatch = "checksum_mismatch", keychainUnavailable = "keychain_unavailable"
    public static var unknownFallback: Self { .failed }
}
/// The encrypted copy of a chat's CLI session in Google Drive (`ColdSessionOffloadManager`). It stays after a restore, because
/// a rollback of the database may need it again.
public struct ColdSessionRef: Codable, Hashable, Sendable {
    public var state: ColdSessionState
    /// Key in the storage; it names the chat and its session, so it is found without this record too.
    public var remoteName: String
    public var remoteObjectID: String?
    /// `SQLiteBackupCrypto.keyID` of the key of the archive. `SQLiteBackupManager.hasColdSessions` reads this path.
    public var keyID: String?
    /// Of the encrypted archive.
    public var sha256: String?
    public var compressedBytes: Int64?
    public var originalBytes: Int64?
    public var offloadedAt: Date?
    /// Failed offloads in a row.
    public var failureCount: Int
    public var nextRetryAt: Date?
    /// Set when the app gave up on offloading; only the user clears it.
    public var skippedReason: ColdSessionErrorCode?
    public init(state: ColdSessionState, remoteName: String) {
        self.state = state; self.remoteName = remoteName; failureCount = 0
    }
    /// A missing field must not make the whole chat unreadable.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        state = try values.decodeIfPresent(ColdSessionState.self, forKey: .state) ?? .unknownFallback
        remoteName = try values.decodeIfPresent(String.self, forKey: .remoteName) ?? ""
        remoteObjectID = try values.decodeIfPresent(String.self, forKey: .remoteObjectID)
        keyID = try values.decodeIfPresent(String.self, forKey: .keyID)
        sha256 = try values.decodeIfPresent(String.self, forKey: .sha256)
        compressedBytes = try values.decodeIfPresent(Int64.self, forKey: .compressedBytes)
        originalBytes = try values.decodeIfPresent(Int64.self, forKey: .originalBytes)
        offloadedAt = try values.decodeIfPresent(Date.self, forKey: .offloadedAt)
        failureCount = try values.decodeIfPresent(Int.self, forKey: .failureCount) ?? 0
        nextRetryAt = try values.decodeIfPresent(Date.self, forKey: .nextRetryAt)
        skippedReason = try values.decodeIfPresent(ColdSessionErrorCode.self, forKey: .skippedReason)
    }
}

public struct Chat: Identifiable, Codable, Hashable, Sendable {
    /// App identity; never pass this value directly to an engine.
    public var conversationID: ConversationID { ConversationID(id) }
    public var nativeSession: AgentSessionReference?
    public var handoffOrigin: HandoffProvenance?
    /// The Switchboard chat ID that spawned this chat via a cross-project/task handoff card.
    public var handoffParentChatID: String?
    /// The coordinator's wave of cards that started this chat; its chats get one digest (`CoordinatorGroupResolver`). Nil on
    /// chats started before digests existed.
    public var coordinatorWaveID: String?
    /// The Overview coordinator started this chat under the launch mandate; chats show a badge.
    public var launchedByCoordinator: Bool?
    public var isLaunchedByCoordinator: Bool { launchedByCoordinator == true }
    /// The latest completion remains unread until its transcript end is visible.
    public var unreadCompletionID: String?
    public var hasUnreadResponse: Bool { unreadCompletionID != nil }
    /// When the user last read an unread answer here; it delays auto-archiving without reordering the chat like `updated`.
    public var readAt: Date? = nil
    /// Short line about the latest finished turn (`TurnRecap`), for the sidebar and notifications.
    public var recap: String?
    /// The latest turn ended with an error; cleared by the next successful turn.
    public var lastTurnFailed: Bool?
    /// The latest turn stopped on an exhausted usage limit; armed once the user asks to continue after the reset.
    public var limitResume: LimitResume?
    /// The user let this chat read the other chats through the chat directory tools.
    public var chatDirectoryAccess: Bool?
    /// A chat the archive opened to find other chats: its chat tools carry the search recipe.
    public var chatSearch: Bool?
    /// Started from the web client or brought back to it (`WebChats`); the web lists the chat while it stays active.
    public var webSince: Date?
    public var isWebVisible: Bool {
        let sharedSince = webSince ?? (id.hasPrefix("mobile:") ? updated : nil)
        return WebChats.isVisible(updated: updated, webSince: sharedSince, archived: !takesMessages)
    }
    /// The git branch checked out in the project when the chat's latest turn started; nil outside a repository
    /// or on a detached HEAD.
    public var turnBranch: String?
    /// The chat works in its own git worktree instead of the project folder (`workingDirectory(in:)`); nil for the
    /// project folder.
    public var worktree: ChatWorktree?
    /// The worktree's folder was deleted: the chat takes no messages and is never moved to the project folder.
    public var worktreeMissing: Bool?
    public var isWorktreeMissing: Bool { worktreeMissing == true }
    /// The user's current or last job for this chat ("done when" criterion and status); nil until one is started.
    public var job: ChatJob?
    /// Persistent stage-by-stage progress for `/cross-review`, surviving turn stops and app restarts.
    public var crossReview: CrossReviewState?
    /// Live and latest status of a cross-agent coding worker (`run_coding_worker`), persisted for UI and wakeup idempotency.
    public var codingWorker: CodingWorkerState?
    /// Earlier coding workers of this chat, newest first.
    public var codingWorkerHistory: [CodingWorkerState]?
    static let maxCodingWorkerHistory = 12
    /// The current or latest worker, then the earlier ones, newest first.
    public var allCodingWorkers: [CodingWorkerState] {
        guard let codingWorker else { return codingWorkerHistory ?? [] }
        return [codingWorker] + (codingWorkerHistory ?? []).filter { $0.id != codingWorker.id }
    }
    /// Makes `worker` the current one and keeps the previous one readable.
    public mutating func beginCodingWorker(_ worker: CodingWorkerState) {
        let earlier = allCodingWorkers.filter { $0.id != worker.id }.prefix(Self.maxCodingWorkerHistory)
        codingWorkerHistory = earlier.isEmpty ? nil : Array(earlier)
        codingWorker = worker
    }
    /// The autonomy incident this chat works on (`AutonomyLedger`).
    public var autonomyIncidentID: UUID?
    /// The backlog item this chat works on without the user (`AutonomyBacklogRun.itemKey`).
    public var autonomyBacklogItemKey: String?
    /// The release batch whose conflict this chat resolves without the user (`BatchIntegrator`). Never a `ChatAutonomyRoleKind`:
    /// that would make the chat a strict Reader.
    public var batchIntegratorBatchID: String?
    public var isBatchIntegrator: Bool { batchIntegratorBatchID != nil }
    /// Only the app writes in it; after the user's first message it is a chat like any other.
    public var isUnattendedIntegrator: Bool { isBatchIntegrator && userJoined != true }
    /// Link to the handoff plan and step this chat executes, when launched from a `/handoff-plan` card.
    public var handoffPlanRef: HandoffPlanRef?
    public var sidebarOrder: Int?
    public var pinned: Bool?
    public var isPinned: Bool { pinned == true }
    /// When true, the hourly auto-archive pass skips this chat regardless of inactivity.
    public var keepActive: Bool?
    public var isProtectedFromAutoArchive: Bool { keepActive == true }
    /// The check of the latest finished turn; read it through `currentTurnCheck`.
    public var turnCheck: TurnCheck?
    /// The check of this version of the chat; nil once a later turn changed it.
    public var currentTurnCheck: TurnCheck? { turnCheck?.checkedUpdatedAt == updated ? turnCheck : nil }
    /// The latest question the user marked resolved without writing here. A later turn that only repeats it does not ask again;
    /// the user's next message in the chat forgets it.
    public var resolvedQuestion: String?
    public var archived: Bool?
    public var isArchived: Bool { archived == true }
    /// Non-nil when this chat was archived automatically by the hourly pass; cleared on restore or manual archive.
    public var autoArchivedAt: Date?
    public var isAutoArchived: Bool { isArchived && autoArchivedAt != nil }
    /// When this chat last left the archive; it delays auto-archiving without reordering the chat like `updated`.
    public var restoredAt: Date?
    /// True once the agent's own history file was reduced to headlines and metadata (`ActivityRetention`), so the
    /// launch cleanup skips the file without reading it; cleared when the chat leaves the archive.
    public var historyReduced: Bool?
    /// Nil until the first offload of the session.
    public var coldSessionRef: ColdSessionRef?
    public var route: RequestRoute?
    /// Read-only record of one Claude scheduled print run (the run ID). No engine session backs it:
    /// its transcript exists only in local history and it never dispatches or resumes work.
    public var scheduledRecord: UUID?
    public var isScheduledRecord: Bool { scheduledRecord != nil }
    /// The scheduled job whose run started this chat; stays after the job or its run history is gone.
    public var scheduledJobID: UUID?
    /// The project's background chat that carries out card actions (`OverviewActionCenter`).
    public var overviewHandler: Bool?
    public var isOverviewHandler: Bool { overviewHandler == true }
    /// The chat at the bottom of Overview (`OverviewCoordinator`). Lists of chats on the Mac leave it out.
    public var coordinator: Bool?
    public var isCoordinator: Bool { coordinator == true }
    /// What the app itself uses this chat for; nil for every chat with an agent.
    public var autonomyRoleKind: ChatAutonomyRoleKind?
    /// The log of one wakeup or idle takeover (`CoordinatorWakeupRouter`) or assistant investigation: always archived, and never work, a slot or a reason for another wakeup,
    /// also when the user asks something in it.
    public var isWakeupAudit: Bool { autonomyRoleKind == .wakeupAudit || isTakeoverAudit || isAssistantAudit }
    public var isTakeoverAudit: Bool { autonomyRoleKind == .takeoverAudit }
    public var isAssistantAudit: Bool { autonomyRoleKind == .assistantAudit }
    /// The log names no real engine session until the user first writes in it (`WorkspaceModel.deliver`).
    public var hasSyntheticAuditSession: Bool { isWakeupAudit && userJoined != true }
    /// Nothing at the engine belongs to this chat, so the engine is never asked about it.
    public var hasNoEngineSession: Bool { isScheduledRecord || hasSyntheticAuditSession }
    /// Any other archived chat leaves the archive before it takes a message.
    public var takesMessages: Bool { !isArchived || isWakeupAudit }
    /// The user does not want the coordinator to answer in this chat (`CoordinatorDeliveryGuard`).
    public var coordinatorTakeoverOptOut: Bool?
    public var isCoordinatorTakeoverOptedOut: Bool { coordinatorTakeoverOptOut == true }
    public var disableIdleTakeover: Bool {
        get { coordinatorTakeoverOptOut == true }
        set { coordinatorTakeoverOptOut = newValue ? true : nil }
    }
    /// The user wrote in this scheduled run's or handler chat, so the sidebar lists it like any other chat; in a wakeup log, so it
    /// has an engine session (`hasSyntheticAuditSession`).
    public var userJoined: Bool?
    public var id: String
    public var projectID: UUID
    public var title: String
    public var model: String
    public var effort: String?
    /// Explicit choice in the composer; older chats and untouched drafts use the model default.
    public var useSubagents: Bool?
    /// Explicit user override for project verify-build workflow (`true` = disabled, `false` = re-enabled, `nil` = default ON).
    public var skipVerifyBuild: Bool?
    public var isVerifyBuildDisabled: Bool { skipVerifyBuild == true }
    /// Missing legacy values do not inherit a folder-wide permission escalation.
    public var accessMode: AccessMode?
    /// Only an explicit true inherits; legacy records retain their stored permissions.
    public var inheritsProjectAccess: Bool?
    /// Explicit role (`AgentRoleID`); nil with `inheritsProjectAccess` follows the project, otherwise the legacy `accessMode`.
    public var roleID: String?
    /// Add-ons on top of the role (`RoleAddOn`); nil follows the project's `chatRoleAddOns`.
    public var roleAddOns: [String]?
    /// Derived from the resolved role; kept for the phone protocol and older call sites.
    public func resolvedAccessMode(in project: Project, catalog: AgentRoleCatalog = AgentRoleCatalog()) -> AccessMode {
        resolvedRole(in: project, catalog: catalog).legacyAccessMode
    }
    /// The turn that was sent and has not finished: its turn ID, or the message's local ID until the engine names the turn.
    /// After a restart a value left here means that the turn's outcome is unknown.
    public var turnInFlightID: String?
    /// When the Switchboard restart that interrupted this chat's in-flight turn or coding worker happened; cleared when a later
    /// turn finishes.
    public var restartInterruptedAt: Date?
    /// How the latest turn ended; nil is unknown.
    public var lastTurnOutcome: AgentExecutionOutcome?
    public var updated: Date
    public init(id: String, projectID: UUID, title: String, model: String) {
        self.id = id; self.projectID = projectID; self.title = title; self.model = model; updated = Date()
        self.nativeSession = AgentSessionReference(connection: .originalCodex, nativeID: id)
    }
    public init(session: AgentSessionReference, projectID: UUID, title: String, model: String) {
        self.init(id: UUID().uuidString, projectID: projectID, title: title, model: model)
        nativeSession = session
    }
}
public struct QueuedMessage: Codable, Identifiable, Sendable, Equatable {
    /// `threadID` is the historical storage name for the app conversation key.
    public var conversationID: ConversationID { ConversationID(threadID) }
    public var id: String
    public var threadID: String
    public var projectID: UUID
    public var text: String
    public var model: String
    public var effort: String
    /// Sent while the app was quitting, so nothing reached the agent; the next launch delivers it once the chat's agent is connected.
    public var heldForRestart: Bool?
    /// Who wrote the message; nil means the user.
    public var origin: MessageOrigin?
    /// The coordinator action that queued it.
    public var coordinatorActionID: String?
    public init(id: String, threadID: String, projectID: UUID, text: String, model: String, effort: String,
                origin: MessageOrigin? = nil, coordinatorActionID: String? = nil) {
        self.id = id; self.threadID = threadID; self.projectID = projectID
        self.text = text; self.model = model; self.effort = effort
        self.origin = origin; self.coordinatorActionID = coordinatorActionID
    }
}
/// Who paused a chat's queue. Only the owner's own pause may be lifted without the user.
public enum QueuePauseOwner: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
    /// `coldRestore`: the session did not come back from Google Drive.
    case user, coordinator, appError, coldRestore
    /// An older build keeps an unknown owner's queue paused for the user.
    public static var unknownFallback: Self { .user }
}
/// Why a chat's queued messages do not go out. The raw values are part of the web protocol.
public enum QueueWaitReasonCode: String, CaseIterable, Codable, Sendable {
    case worktreeMissing, codingWorkerHoldsChat, chatUnavailable, isChangingChat, chatNotAcceptingMessages, queuePaused
    case missingProject, agentConnecting, agentOffline, authRequired, queueWaiting, restoringSession

    public func localizedTitle(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .worktreeMissing: L10n.text("Рабочая папка чата удалена", "The chat's folder was deleted", language: language)
        case .codingWorkerHoldsChat: L10n.text("Очередь ждёт кодера", "The queue waits for the coding worker", language: language)
        case .chatUnavailable: L10n.text("Чат недоступен", "The chat is unavailable", language: language)
        case .isChangingChat: L10n.text("Чат изменяется", "The chat is changing", language: language)
        case .chatNotAcceptingMessages: L10n.text("Чат не принимает сообщения", "The chat does not accept messages", language: language)
        case .queuePaused: L10n.text("Очередь на паузе", "The queue is paused", language: language)
        case .missingProject: L10n.text("Проект не найден", "The project was not found", language: language)
        case .agentConnecting: L10n.text("Агент подключается", "The agent is connecting", language: language)
        case .agentOffline: L10n.text("Агент не подключён", "The agent is not connected", language: language)
        case .authRequired: L10n.text("Нужен вход в аккаунт агента", "Agent sign-in required", language: language)
        case .queueWaiting: L10n.text("Сообщение ждёт в очереди", "A message waits in the queue", language: language)
        case .restoringSession: L10n.text("Сессия восстанавливается из Google Drive", "The session is being restored from Google Drive", language: language)
        }
    }
    public func localizedHint(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .worktreeMissing: L10n.text("Рабочая папка этого чата (worktree) удалена. Сообщения не отправлены, их текст сохранён. Архивируй чат или начни новый чат с этим текстом.",
                                         "This chat's working folder (worktree) was deleted. The messages were not sent; their text is kept. Archive the chat or start a new chat with this text.", language: language)
        case .codingWorkerHoldsChat: L10n.text("Сообщение уйдёт, когда кодер закончит или остановится.", "The message goes out when the coding worker finishes or stops.", language: language)
        case .chatUnavailable: L10n.text("У чата нет доступной сессии агента. Отмени очередь и начни новый чат.", "The chat has no available agent session. Clear the queue and start a new chat.", language: language)
        case .isChangingChat: L10n.text("Сообщение подождёт, пока чат архивируется, удаляется или настраивается.", "The message waits while the chat is being archived, deleted or configured.", language: language)
        case .chatNotAcceptingMessages: L10n.text("Верни чат из архива, чтобы отправить сообщение.", "Restore the chat from the archive to send the message.", language: language)
        case .queuePaused: L10n.text("Повтори отправку или отмени очередь.", "Retry the queue or clear it.", language: language)
        case .missingProject: L10n.text("Проекта этого сообщения больше нет. Отмени очередь.", "The project of this message no longer exists. Clear the queue.", language: language)
        case .agentConnecting: L10n.text("Сообщение уйдёт, когда агент подключится.", "The message goes out when the agent connects.", language: language)
        case .agentOffline: L10n.text("Подключи агента или повтори отправку.", "Connect the agent or retry the queue.", language: language)
        case .authRequired: L10n.text("Войди в аккаунт агента на Mac, затем повтори отправку.", "Sign in to the agent on the Mac, then retry the queue.", language: language)
        case .queueWaiting: L10n.text("Сообщение ещё не отправлено. Повтори отправку или отмени очередь.", "The message has not been sent yet. Retry the queue or clear it.", language: language)
        case .restoringSession: L10n.text("Сообщение уйдёт, когда сессия вернётся на Mac.", "The message goes out when the session is back on the Mac.", language: language)
        }
    }
}
/// A message the coordinator sent to a chat, saved before it goes out (`AppStore.recordCoordinatorSent`), so the chat's
/// history can be attributed even when the engine returns the message without its note.
public struct CoordinatorSentMessageRecord: Codable, Hashable, Sendable {
    /// Newest records kept per chat.
    public static let chatLimit = 2_000
    public var localID: String
    public var turnID: String?
    /// Of the message as transcripts show it, without Switchboard's notes.
    public var textSHA256: String
    public var sentAt: Date
    public var coordinatorActionID: String?
    public var origin: MessageOrigin?
    public init(localID: String, turnID: String? = nil, textSHA256: String, sentAt: Date = Date(), coordinatorActionID: String? = nil, origin: MessageOrigin? = nil) {
        self.localID = localID; self.turnID = turnID; self.textSHA256 = textSHA256
        self.sentAt = sentAt; self.coordinatorActionID = coordinatorActionID; self.origin = origin
    }
}
/// An event the app reports to the coordinator.
public struct CoordinatorSystemEventRecord: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var kind: String
    public var text: String
    public var createdAt: Date
    public init(id: String, kind: String, text: String, createdAt: Date = Date()) {
        self.id = id; self.kind = kind; self.text = text; self.createdAt = createdAt
    }
}
public extension Array where Element == QueuedMessage {
    /// Moves a message to `position` among its own chat's messages; the drain sends each chat's first message next, so this
    /// is its delivery order. Other chats' messages keep their slots. `pinned` messages are already claimed for delivery:
    /// nil when one of them would move, or when the message is missing or already there.
    func movingQueued(_ id: String, toChatPosition position: Int, pinned: Set<String> = []) -> [QueuedMessage]? {
        guard let message = first(where: { $0.id == id }), !pinned.contains(id) else { return nil }
        let slots = indices.filter { self[$0].threadID == message.threadID }
        var chat = slots.map { self[$0] }
        guard let from = chat.firstIndex(where: { $0.id == id }) else { return nil }
        let to = Swift.min(Swift.max(position, 0), chat.count - 1)
        guard to != from else { return nil }
        chat.insert(chat.remove(at: from), at: to)
        // A claimed message keeps its place: nothing moves past it.
        for (offset, item) in chat.enumerated() where pinned.contains(item.id) {
            guard self[slots[offset]].id == item.id else { return nil }
        }
        var result = self
        for (slot, item) in zip(slots, chat) { result[slot] = item }
        return result
    }
}
/// Explicit model override for archive summaries.
public struct ArchiveSummaryModelChoice: Codable, Hashable, Sendable {
    public var connection: AgentConnectionID
    public var model: String
    public init(connection: AgentConnectionID, model: String) {
        self.connection = connection
        self.model = model
    }
}

/// What the user picked for the Overview coordinator. It also holds for its later conversations.
public struct CoordinatorModelChoice: Codable, Hashable, Sendable {
    public var connection: AgentConnectionID
    /// Absent fields follow the defaults of a new chat.
    public var choice: ModelChoice
    public init(connection: AgentConnectionID, choice: ModelChoice = ModelChoice()) {
        self.connection = connection
        self.choice = choice
    }
}

/// A stored enum that reads a value it does not know as `unknownFallback`. `SavedState` is one JSON value, so otherwise
/// a single case stored by a newer build would leave an older one with no chats and no projects.
/// The fallback must be safe to act on: never one that runs, launches, approves or reports success.
public protocol UnknownTolerantEnum: RawRepresentable, Decodable where RawValue == String {
    static var unknownFallback: Self { get }
}
extension UnknownTolerantEnum {
    public init(from decoder: any Decoder) throws {
        if let known = Self(rawValue: try decoder.singleValueContainer().decode(String.self)) { self = known; return }
        self = .unknownFallback
        decoder.recordDowngrade()
    }
}

/// Set while decoding when a stored value of a newer build was replaced by its fallback: saving the state would then lose it.
/// `AppStore` passes one under `SavedState.downgradeReportKey`; other decoders have none and record nothing.
final class DowngradeReport: Sendable {
    private let lossy = OSAllocatedUnfairLock(initialState: false)
    var isLossy: Bool { lossy.withLock { $0 } }
    func record() { lossy.withLock { $0 = true } }
}
extension Decoder {
    func recordDowngrade() { (userInfo[SavedState.downgradeReportKey] as? DowngradeReport)?.record() }
}

public struct SavedState: Codable, Sendable {
    static let downgradeReportKey = CodingUserInfoKey(rawValue: "SavedState.downgradeReport")!
    public var identityVersion: Int? = 2
    /// `model` and `defaultRoute` belong to this connection, never another engine.
    public var defaultConnection: AgentConnectionID? = .originalCodex
    public var claudeModel: String?
    /// Legacy boolean archive-only opt-in; migrated through `resolvedArchiveSummaryModel`.
    public var archiveSummariesUseCodex: Bool?
    /// Explicit archive summary target agent and model. Absent keeps the archived chat's own agent and model.
    public var archiveSummaryModel: ArchiveSummaryModelChoice?
    public var resolvedArchiveSummaryModel: ArchiveSummaryModelChoice? {
        if let archiveSummaryModel { return archiveSummaryModel }
        if archiveSummariesUseCodex == true {
            return ArchiveSummaryModelChoice(connection: .originalCodex, model: CodexModelDefaults.model)
        }
        return nil
    }
    /// Absent until the user picks a model for the coordinator; it then follows the app default like a new chat.
    public var coordinatorModel: CoordinatorModelChoice?
    /// The unsent message in the coordinator's field; absent when it is empty.
    public var coordinatorDraft: String?
    /// Absent means on: Switchboard regularly archives done chats inactive longer than `resolvedAutoArchiveTimeout`.
    public var autoArchiveInactiveChats: Bool?
    public var isAutoArchiveEnabled: Bool { autoArchiveInactiveChats != false }
    /// Inactivity timeout in minutes (`AutoArchiveTimeout`); absent falls back to `autoArchiveTimeoutHours`.
    public var autoArchiveTimeoutMinutes: Int?
    /// The same timeout in whole hours, for states of older builds and for a downgrade.
    public var autoArchiveTimeoutHours: Int?
    /// One-time move of the 1-hour default to 20 minutes (`applyAutoArchive20MinDefault`).
    public var autoArchive20MinDefaultApplied: Bool?
    public var resolvedAutoArchiveTimeout: AutoArchiveTimeout {
        autoArchiveTimeoutMinutes.flatMap(AutoArchiveTimeout.init(rawValue:))
            ?? autoArchiveTimeoutHours.flatMap(AutoArchiveTimeout.init(legacyHours:)) ?? .defaultTimeout
    }
    /// Default model of new chats for agents whose models come from their sessions (Gemini CLI), by agent ID; absent or
    /// empty keeps the agent's own default. `model` stays the setting of the first agent with listed models.
    public var agentModels: [String: String]?
    /// Default reasoning effort of new chats for non-catalog agents, by agent ID; absent or empty keeps the agent's own default.
    public var agentEfforts: [String: String]?
    /// Empty or absent keeps the CLI default reasoning effort.
    public var claudeEffort: String?
    /// Advisor for Claude chats on a weaker main model ("opus", "fable"); absent or empty runs without one.
    public var claudeAdvisor: String?
    public var browserEnabled: Bool?
    /// Absent means on: interactive chats with the My Chrome add-on may use the user's Chrome via the Switchboard extension.
    public var userChromeEnabled: Bool?
    /// App-owned IMAP/SMTP mail connector settings (password stays in Keychain under `Switchboard.Mail.v1`).
    public var mailAccount: MailAccountConfig?
    public var defaultRoute: RequestRoute?
    public var queuedMessages: [QueuedMessage]?
    /// Chat ID -> who paused its queue; a paused queue without an entry is the user's.
    public var queuePauseOwners: [String: QueuePauseOwner]?
    /// Chat ID -> unsent text of a chat whose worktree is gone; it outlives a restart because the queue no longer holds it.
    public var worktreeMissingClearedText: [String: String]?
    /// Custom roles; presets always exist.
    public var roles: AgentRoleCatalog?
    /// Set once the legacy access modes were mapped to roles.
    public var roleMigration: RoleMigrationRecord?
    /// Folders for every project (`SharedRoots`), applied like a project's own folders to roles that accept them.
    /// Absent means none; older saved states decode without the key.
    public var sharedRoots: [AgentPermissionProfile.Root]?
    /// Optional central backlog hub configured by the user (Settings → Advanced → Backlog).
    /// Passed to app-owned backlog MCP tools (`switchboard_chats`) outside the sandbox; never modified by agents.
    public var backlogHub: BacklogHubConfig?
    /// Nightly database backups; absent means `SQLiteBackupConfig.default`. The credentials stay in the Keychain.
    public var sqliteBackup: SQLiteBackupConfig?
    /// Global opt-in for local cross-agent semantic memory (`huggingface/funes`); absent means off.
    public var semanticMemoryEnabled: Bool?
    public var isSemanticMemoryEnabled: Bool { semanticMemoryEnabled == true }
    public var projects: [Project] = []
    public var chats: [Chat] = []
    public var model: String = CodexModelDefaults.model
    /// One-time adoption of the requested app default; later user choices remain authoritative.
    public var codexSolDefaultApplied: Bool?
    /// One-time move of GPT-6.1 Sol defaults to GPT-6.2 Sol (`applyCodexSol62Default`).
    public var codexSol62DefaultApplied: Bool?
    /// One-time move of Claude Opus 5.5 defaults to Opus 5.6 (`applyClaudeOpus56Default`).
    public var claudeOpus56DefaultApplied: Bool?
    /// Actions the user started on project cards, until the project's data shows their result.
    public var overviewActions: [OverviewActionRecord]?
    /// What the Overview coordinator did to other chats, oldest first (`CoordinatorActionRecord.limit`).
    public var coordinatorActions: [CoordinatorActionRecord]?
    /// The coordinator may act without a request from the user; absent means off.
    public var coordinatorAutonomyEnabled: Bool?
    public var isCoordinatorAutonomyEnabled: Bool { coordinatorAutonomyEnabled == true }
    /// The coordinator may launch handoff cards and plan steps; absent means on. It needs autonomy too, which is off by default.
    public var coordinatorLaunchMandateEnabled: Bool?
    public var isCoordinatorLaunchMandateEnabled: Bool { coordinatorLaunchMandateEnabled ?? true }
    public var coordinatorMayLaunch: Bool { isCoordinatorAutonomyEnabled && isCoordinatorLaunchMandateEnabled }
    /// Digests of finished chat groups (`CoordinatorDigestOutbox`), oldest first.
    public var coordinatorDigestOutbox: [CoordinatorDigestRecord]?
    public var coordinatorAntiLoop: CoordinatorAntiLoopState?
    public var coordinatorWakeupBudget: CoordinatorWakeupBudget?
    /// A failed chat of the coordinator gets one look by a model without tools (`CoordinatorWakeupRouter`); absent means on. It needs autonomy too.
    public var coordinatorWakeupEnabled: Bool?
    public var isCoordinatorWakeupEnabled: Bool { coordinatorWakeupEnabled ?? true }
    /// The model asked first; absent means `CoordinatorWakeupTriage.defaultModel`.
    public var coordinatorWakeupModel: String?
    public var resolvedCoordinatorWakeupModel: String { coordinatorWakeupModel.flatMap { $0.isEmpty ? nil : $0 } ?? CoordinatorWakeupTriage.defaultModel }
    /// What the coordinator does with harmless approval requests; absent means `.trial`. It needs autonomy too.
    public var coordinatorAccessMode: CoordinatorAccessMode?
    public var resolvedCoordinatorAccessMode: CoordinatorAccessMode { coordinatorAccessMode ?? .trial }
    public var coordinatorAccessTrialStats: CoordinatorAccessTrialStats?
    /// App-owned control state for multi-step `/handoff-plan` workflows, keyed by lowercase `planID`.
    public var handoffPlanControls: [String: HandoffPlanControl]?
    /// Staged handoff proposal IDs that the user collapsed ("Hide") while keeping the proposal open; synced with Web.
    public var hiddenHandoffProposalIDs: [String]?
    /// Cards that the coordinator launched while a restart of Switchboard was pending, oldest first; one per card.
    public var deferredCoordinatorCardLaunches: [DeferredCoordinatorCardLaunch]?
    /// Global default for delegating Antigravity (Gemini) coding tasks to a Claude CLI worker (`run_coding_worker`).
    public var codingWorker: CodingWorkerSettings?
    public var resolvedCodingWorker: CodingWorkerSettings { (codingWorker ?? .default).clamped }
    /// Global rule for routing image, visual mockup, and UI design/redesign tasks to Claude across all projects.
    public var visualTaskRouting: VisualTaskRoutingSettings?
    public var resolvedVisualTaskRouting: VisualTaskRoutingSettings { (visualTaskRouting ?? .default).clamped }
    /// Whether the app may repair itself; absent means off.
    public var autonomySelfHealingMode: AutonomySelfHealingMode?
    /// Whether incidents are diagnosed. This build only diagnoses, also when a newer one stored `.live`.
    public var isAutonomyShadowEnabled: Bool { (autonomySelfHealingMode ?? .off) != .off }
    public var autonomyTriageBudget: AutonomyTriageBudget?
    /// Chats that got a set of finished and stuck autonomous tasks from the web (`WorkspaceModel.handOffAutonomousTasks`), by scope and set.
    public var autonomyHandoffChats: [String: String]?
    /// Agent IDs in the order autonomous work prefers them; absent keeps the app's order.
    public var autonomyProviderOrder: [String]?
    /// Digest of the watchdog script the user installed.
    public var autonomyWatchdogSHA256: String?
    public var autonomyCircuitBreaker: AutonomyCircuitBreaker?
    /// Failures of the release pool that the user closed or whose chat works again (`BatchPoolEntry.failureID`).
    public var acknowledgedPoolFailures: Set<String>?
    /// Absent means the defaults. A stored value may be out of range, so read `resolvedAutonomyDeploymentTiming`.
    public var autonomyDeploymentTiming: AutonomyDeploymentTiming?
    public var resolvedAutonomyDeploymentTiming: AutonomyDeploymentTiming { (autonomyDeploymentTiming ?? .default).clamped }
    /// Agents that may work at once without the user. A decoded value is as another build stored it, so read
    /// `resolvedMaxConcurrentAutonomousWorkers`.
    public var maxConcurrentAutonomousWorkers: Int? {
        didSet { maxConcurrentAutonomousWorkers = maxConcurrentAutonomousWorkers.map(AutonomyConcurrencyPolicy.clamp) }
    }
    public var resolvedMaxConcurrentAutonomousWorkers: Int { resolvedMaxConcurrentAutonomousWorkers(clampedTo: AutonomyConcurrencyPolicy.limits.upperBound) }
    /// `maxWorkers` is the limit of this Mac.
    public func resolvedMaxConcurrentAutonomousWorkers(clampedTo maxWorkers: Int) -> Int {
        AutonomyConcurrencyPolicy.clamp(maxConcurrentAutonomousWorkers ?? AutonomyConcurrencyPolicy.defaultLimit, max: maxWorkers)
    }
    /// The last valid `host-resources.json`. The file lies in a cache folder that may be emptied at any time.
    public var lastValidHostResources: HostResourceConfig?
    /// One-time move of the old default of 2 workers to the default of a large Mac (`applyHostResourceTierDefault`).
    public var hostResourceTierHWorkersDefaultApplied: Bool?
    /// True when the number of workers changed. A Mac of another tier leaves the state as it is.
    @discardableResult public mutating func applyHostResourceTierDefault(for hardware: HostHardwareProfile) -> Bool {
        guard hardware.tier == .high, hostResourceTierHWorkersDefaultApplied != true else { return false }
        hostResourceTierHWorkersDefaultApplied = true
        // The first start on a large Mac: a saved copy can only describe the smaller one that the data came from.
        lastValidHostResources = nil
        guard maxConcurrentAutonomousWorkers == nil || maxConcurrentAutonomousWorkers == AutonomyConcurrencyPolicy.defaultLimit else { return false }
        maxConcurrentAutonomousWorkers = HostHardwareTier.high.defaultWorkers
        return true
    }
    public var autonomyQueueBudget: AutonomyQueueBudget?
    public var autonomyGroomingBudget: AutonomyGroomingBudget?
    /// Work without the user may start a few times while the limits of its agent are unknown (`AutonomyUnknownQuotaPolicy`); absent means yes.
    public var unknownQuotaAllowUnattended: Bool?
    public var isUnattendedUnknownQuotaAllowed: Bool { unknownQuotaAllowUnattended ?? true }
    /// Clear `light` backlog items groomed after `autoReadyLightEnabledAt` may auto-promote to `ready` (cap 5/project/day); absent means on.
    public var backlogAutoReadyLightEnabled: Bool?
    public var isBacklogAutoReadyLightEnabled: Bool { backlogAutoReadyLightEnabled ?? true }
    /// Rollout cutoff: only items groomed at or after this timestamp may auto-promote or auto-launch via `.groomerReadyLight`.
    public var autoReadyLightEnabledAt: Date?
    /// Whether the coordinator may auto-answer reversible/isolated text questions after 5 minutes of user inactivity; absent means on.
    public var idleChatTakeoverEnabled: Bool?
    public var isIdleChatTakeoverEnabled: Bool { idleChatTakeoverEnabled ?? true }
    /// Rollout cutoff: only waiting turns updated at or after this timestamp (and younger than 24 h) are evaluated for idle takeover.
    public var idleTakeoverEnabledAt: Date?
    /// Which chats idle takeover may answer; absent means `.coordinatorAndPlans`.
    public var idleChatTakeoverScope: CoordinatorDeliveryGuard.Scope?
    public var resolvedIdleChatTakeoverScope: CoordinatorDeliveryGuard.Scope { idleChatTakeoverScope ?? .coordinatorAndPlans }
    /// What the assistant may do; absent means off.
    public var assistantMode: AssistantMode?
    public var resolvedAssistantMode: AssistantMode { assistantMode ?? .off }
    /// Start of the time-limited shadow period.
    public var assistantShadowStartedAt: Date?
    /// The shadow period was extended; it can be extended only once.
    public var assistantShadowExtended: Bool?
    public var isAssistantShadowExtended: Bool { assistantShadowExtended == true }
    public var assistantLiveEnabledAt: Date?
    /// The user raised the daily limits of the first live days.
    public var assistantRampRaised: Bool?
    public var isAssistantRampRaised: Bool { assistantRampRaised == true }
    /// The latest event that started the clean days of `AssistantRampPolicy` again.
    public var assistantRampDisqualifiedAt: Date?
    /// Projects that the assistant works in; absent means none.
    public var assistantEnabledProjects: Set<UUID>?
    public var resolvedAssistantEnabledProjects: Set<UUID> { assistantEnabledProjects ?? [] }
    public init() {}

    /// Move onto a project's position: before it when moving up, after it when moving down.
    @discardableResult public mutating func moveProject(_ id: UUID, to targetID: UUID) -> Bool {
        guard id != targetID,
              let source = projects.firstIndex(where: { $0.id == id }),
              let target = projects.firstIndex(where: { $0.id == targetID }) else { return false }
        let project = projects.remove(at: source)
        projects.insert(project, at: target)
        return true
    }

    public func orderedChats(projectID: UUID, archived: Bool) -> [Chat] {
        Self.sidebarOrdered(chats.filter { $0.projectID == projectID && $0.isArchived == archived })
    }
    /// Sidebar order within a project: the saved order, new chats above it, the rest by last update.
    static func sidebarOrdered(_ chats: [Chat]) -> [Chat] {
        chats.sorted {
            switch ($0.sidebarOrder, $1.sidebarOrder) {
            case let (a?, b?) where a != b: return a < b
            case (nil, _?): return true // New chats appear above the saved order.
            case (_?, nil): return false
            default: return $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated
            }
        }
    }

    @discardableResult public mutating func moveChat(_ id: String, to targetID: String) -> Bool {
        guard id != targetID, let source = chats.first(where: { $0.id == id }),
              let target = chats.first(where: { $0.id == targetID }),
              source.projectID == target.projectID, source.isArchived == target.isArchived else { return false }
        var siblings = orderedChats(projectID: source.projectID, archived: source.isArchived)
        guard let from = siblings.firstIndex(where: { $0.id == id }),
              let to = siblings.firstIndex(where: { $0.id == targetID }) else { return false }
        siblings.insert(siblings.remove(at: from), at: to)
        let ranks = Dictionary(uniqueKeysWithValues: siblings.enumerated().map { ($0.element.id, $0.offset) })
        for index in chats.indices {
            if let rank = ranks[chats[index].id] { chats[index].sidebarOrder = rank }
        }
        return true
    }

    @discardableResult public mutating func toggleChatPin(_ id: String) -> Bool {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return false }
        chats[index].pinned = !chats[index].isPinned
        return true
    }

    @discardableResult public mutating func toggleChatKeepActive(_ id: String) -> Bool {
        guard let index = chats.firstIndex(where: { $0.id == id }) else { return false }
        chats[index].keepActive = chats[index].isProtectedFromAutoArchive ? nil : true
        return true
    }
}

/// A handoff card that the coordinator launched at the user's request while a restart of Switchboard was pending. The app
/// launches it once after the restart (`AutonomyPlanQueueReconciler`).
public struct DeferredCoordinatorCardLaunch: Codable, Equatable, Sendable {
    public var proposalID: String
    /// The agent, model, effort and role that passed the checks at the request.
    public var approved: HandoffPlanApprovedStep
    public var cardDigest: String
    public var queuedAt: Date
    /// The next try after a refusal that passes by itself, such as low quota.
    public var resumeAfter: Date?
    /// Saved before the launch begins. A claim found when the app starts belongs to an interrupted launch, which is never repeated.
    public var claimID: String?

    public init(card: HandoffProposal, approved: HandoffPlanApprovedStep, queuedAt: Date) {
        proposalID = card.id; self.approved = approved; cardDigest = Self.digest(of: card); self.queuedAt = queuedAt
    }
    /// SHA-256 of what the user asked to launch. The app itself adds `coordinatorWaveID` later, so it does not count.
    public static func digest(of card: HandoffProposal) -> String {
        AutonomyBacklogKey.lengthPrefixedSHA256([card.id, card.sourceChatID, card.targetProjectID.uuidString, card.title, card.prompt,
                                                 card.wantsWorktree ? "worktree" : "", card.model ?? "", card.effort ?? ""])
    }
}

public enum Locations {
    /// `SWITCHBOARD_DATA_ROOT` replaces the folder; the test runner sets it so tests never touch the user's data.
    public static var root: URL {
        if let override { return override }
        return applicationSupport.appendingPathComponent(AppIdentity.dataDirName, isDirectory: true)
    }
    /// The data folder before the rename to Switchboard (2026-10-17). `LegacyDataMigration` moves it to `root`
    /// once and leaves a symbolic link here, so paths recorded in chats and other projects keep resolving.
    /// Remove when no stored path uses the old folder.
    public static var legacyRoot: URL {
        if let override { return override.deletingLastPathComponent().appendingPathComponent(AppIdentity.legacyDataDirName, isDirectory: true) }
        return applicationSupport.appendingPathComponent(AppIdentity.legacyDataDirName, isDirectory: true)
    }
    private static var override: URL? {
        guard let path = ProcessInfo.processInfo.environment["SWITCHBOARD_DATA_ROOT"], !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
    private static var applicationSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }
    public static var codexHome: URL { root.appendingPathComponent("codex", isDirectory: true) }
    public static var claudeHome: URL { root.appendingPathComponent("claude", isDirectory: true) }
    public static var antigravityHome: URL { root.appendingPathComponent("antigravity", isDirectory: true) }
    /// App-managed agent CLIs installed by `BinaryArchiveInstaller`.
    public static var agentsHome: URL { root.appendingPathComponent("agents", isDirectory: true) }
    public static var automations: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/automations") }

}

extension ResponseTiming {
    /// Whole elapsed seconds when finite and non-negative; nil otherwise.
    public var resolvedDurationSeconds: Int? {
        guard let elapsed = durationSeconds ?? startedAt.map({ completedAt.timeIntervalSince($0) }),
              elapsed.isFinite, elapsed >= 0, elapsed < Double(Int.max) else {
            return nil
        }
        return Int(elapsed)
    }

    public func label(language: AppLanguage = L10n.language) -> String {
        guard let seconds = resolvedDurationSeconds else {
            return L10n.text("Работа завершена", "Work finished", language: language)
        }
        let duration = Self.duration(seconds, language: language)
        return L10n.text("Работал \(duration)", "Worked for \(duration)", language: language)
    }
    /// Compact elapsed time shared by finished responses and the live working row.
    public static func duration(_ seconds: Int, language: AppLanguage = L10n.language) -> String {
        seconds >= 60
            ? L10n.text("\(seconds / 60) мин \(seconds % 60) с", "\(seconds / 60)m \(seconds % 60)s", language: language)
            : L10n.text("\(seconds) с", "\(seconds)s", language: language)
    }
}
