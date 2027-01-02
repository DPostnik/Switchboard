import AppKit
import Combine
import Foundation
import SwiftUI
import UserNotifications
import AppCore
import AppTranscript
import AgentContract

/// What the app menu reads from the model. The App body holds the model without observing it, so the
/// menu commands observe this object instead; it publishes only when an item's enabled state flips.
@MainActor final class AppMenuState: ObservableObject {
    /// The model finished booting: Open Project is available.
    @Published private(set) var ready = false
    /// A project is selected: New Chat is available.
    @Published private(set) var hasProject = false
    func update(ready: Bool, hasProject: Bool) {
        if self.ready != ready { self.ready = ready }
        if self.hasProject != hasProject { self.hasProject = hasProject }
    }
}

struct PendingAction: Identifiable {
    let interaction: AgentInteraction
    let threadID: String
    var id: String { interaction.id.uuidString }
    var title: String {
        if case .questions = interaction.kind { return L10n.text("Нужен твой ответ", "Your input is needed") }
        return L10n.text("Требуется действие", "Action required")
    }
}

struct AppNotice: Identifiable, Equatable {
    let id = UUID()
    let threadID: String
    let title: String
    let detail: String
    var completionID: String? = nil
    var actionID: String? = nil
}

/// What an edit or move of a queued message did.
enum QueueChange: Equatable {
    case applied, unchanged
    /// The message is claimed for delivery (or the chat cannot change now); nothing changed.
    case claimed
    /// The message is no longer queued: it was sent or removed.
    case gone
}

/// A queued message open in the in-place editor; `draft` is the editor's live text, so typing never publishes the model.
@MainActor final class QueueEditSession {
    let id: String
    let threadID: String
    let original: String
    let draft = ComposerState()
    /// Moves keyboard focus into the editor once it appears.
    let focus = UUID()
    init(_ message: QueuedMessage) {
        id = message.id; threadID = message.threadID; original = message.text
        draft.text = message.text
    }
}

/// ID -> position in `SavedState.chats` and `.projects`; the first position wins when an ID repeats.
struct StateLookup {
    let chats: [String: Int]
    let projects: [UUID: Int]
    init(_ state: SavedState) {
        // By index: iterating the elements copies every chat, and the archive holds thousands.
        let list = state.chats
        chats = Dictionary(list.indices.map { (list[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
        projects = Dictionary(state.projects.indices.map { (state.projects[$0].id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

struct ChatRunState: Equatable {
    var running = false
    var sending = false
    var stopRequested = false
    var turnID: String?
    var queuePaused = true
    var priorityMessageID: String?
    /// The queued message whose "Interrupt and send" stopped the last turn; it goes out with `InterruptedTurnNote`.
    var interruptedFor: String?
}

@MainActor final class WorkspaceModel: ObservableObject {
    let mobileRemote = MobileRemoteHost()
    let directRemote = DirectRemoteHost()
    /// Confirmations of dangerous Web actions. No agent tool or socket may reach it. Tests replace it to change the lifetime.
    var directConfirmationGate = DirectConfirmationGate()
    /// Sets of autonomous tasks whose chat is being created now (`handOffAutonomousTasks`).
    var autonomyHandoffsUnderWay: Set<String> = []
    /// Stops processes that chats leave behind (labelled through the launch environment).
    let orphanProcesses = OrphanProcessController()
    /// Watches `/Library/Logs/DiagnosticReports/syspolicyd-*.ips` for crash loops (`HostHealthWatching`).
    let hostHealthWatcher = HostHealthWatcher()
    @Published var hostHealthAlert: HostHealthAlert?
    /// `HostHealthAlert.eventID` that the web hid; only the web's copy of the alert follows it.
    @Published var dismissedHostHealthEventID: String?
    var isHostHealthPaused: Bool { hostHealthAlert != nil }
    /// This Mac's hardware and the file with its limits (`HostResourcesWatching`).
    let hostResourceProvider: any HostResourceProvider
    let hostResourcesWatcher = HostResourcesWatcher()
    @Published var hostResources: HostResourceConfig
    /// Own writes of the file that have not ended, and the last of them.
    var hostResourceWrites = 0
    var hostResourceWrite: Task<Void, Never>?
    var hostResourceWriteFailed = false
    /// Wall-clock checks for armed "continue after limit reset" requests (`LimitResumeScheduling`).
    let limitResumeClock = LimitResumeClock()
    let scheduledQuota = ScheduledQuotaState()
    /// Checks for sub-agents that stopped reporting (`SubagentWatching`).
    let subagentWatch = SubagentWatchClock()
    /// Checks for background tasks that stopped making progress (`SubagentWatching`).
    let backgroundTaskWatch = SubagentWatchClock()
    /// Checks for turns that stopped making progress (`TurnStallMonitoring`).
    let turnStallClock = TurnStallClock()
    var configuringRemoteChats: Set<String> = [] {
        didSet { sidebarInputsRevision &+= 1 }
    }
    /// Chat ID -> last `limit` stored messages, latest plan and turn summaries sent to the phone, keyed by store revision, native session and limit.
    var remoteHistoryCache: [String: (revision: Int, session: AgentSessionReference?, limit: Int, messages: [TranscriptItem], plan: RemoteChatPlan?, compactions: [RemoteCompactionMarker],
                                      totalMessages: Int, turnSummaries: [RemoteTurnSummary])] = [:]
    /// Chat ID -> cached `RemoteChat` snapshot entry, keyed by every input field of `RemoteChat`.
    var remoteChatCache: [String: (key: RemoteChatCacheKey, value: RemoteChat)] = [:]
    /// The briefing of the latest snapshot; the next one keeps its dates.
    var latestRemoteBriefing: RemoteAssistantBriefing?
    /// Project ID -> the roles its agents refuse, keyed by every input (`remoteRoleRefusals`).
    var remoteRoleRefusalsCache: [UUID: (key: RemoteRoleRefusalsKey, value: [String: [String: [String]]]?)] = [:]
    /// Chat ID -> the latest stored messages of a web chat in full (`WebChats.messageLimit`), keyed the same way.
    var webHistoryCache: [String: (revision: Int, session: AgentSessionReference?, limit: Int, messages: [TranscriptItem])] = [:]
    @Published var configuringBrowserChats: Set<String> = [] {
        didSet { sidebarInputsRevision &+= 1 }
    }
    @Published var newChatBrowserProfiles: [UUID: UUID] = [:]
    /// Project ID -> role picked in the composer for the project's next new chat; absent follows the project default.
    /// It applies to that chat only; the project default changes in the project settings.
    @Published var newChatRoles: [UUID: String] = [:]
    /// Project ID -> explicit subagent choice for the project's next new chat.
    @Published var newChatSubagentChoices: [UUID: Bool] = [:]
    /// Project ID -> explicit verify-build opt-out for the project's next new chat (`true` = disable verify build).
    @Published var newChatSkipVerifyBuildChoices: [UUID: Bool] = [:]
    /// Project ID -> agent ID -> model and effort picked in the composer for the project's next new chat; absent
    /// follows the project default, then the app default. It never changes either default.
    @Published var newChatModelChoices: [UUID: [String: ModelChoice]] = [:]
    /// Project ID -> role add-ons picked for the project's next new chat; absent follows the project's add-ons.
    @Published var newChatAddOns: [UUID: Set<RoleAddOn>] = [:]
    private var sshBoundaryAnswer: (key: SSHBoundaryKey, holds: Bool, at: ContinuousClock.Instant)?
    /// Project ID -> where the project's next new chat works; absent is `effectiveNewChatWorkspace(for:)` (`ChatWorktrees.swift`).
    @Published var newChatWorkspaces: [UUID: NewChatWorkspace] = [:]
    /// A new chat's worktree is being created; sending waits for it.
    @Published var creatingWorktree = false
    var worktrees = GitWorktrees()
    var warmSlotStateRoot = WorktreeSlotPool.defaultStateRoot
    var warmSlotFreeDiskGB: @Sendable (URL) -> Int? = { HostResourceConfig.freeDiskGB(at: $0) }
    /// Chat ID -> the operation on its warm slot that runs now.
    var warmSlotWork: [String: Task<Void, Never>] = [:]
    /// Chat ID -> PID of its running Chrome for Testing; refreshed by `startBrowserActivityMonitor`.
    @Published var runningBrowserChats: [String: Int32] = [:] {
        didSet { sidebarInputsRevision &+= 1; syncBrowsersMenu() }
    }
    /// Observed by the Browsers menu instead of the model (`WorkspaceApp`).
    let browsersMenu = RunningBrowsersState()
    @Published private(set) var composerFocusRequest: UUID?
    /// UI attention state (important messages, notices, unread anchors, Needs-you toggle); observed per property.
    let attentionState = WorkspaceAttentionStore()
    var notices: [AppNotice] {
        get { attentionState.notices }
        set { attentionState.replaceNotices(newValue) }
    }
    var unreadResponseItems: [String: String] {
        get { attentionState.unreadResponseItems }
        set { attentionState.replaceUnreadResponseItems(newValue) }
    }
    var notifiedTurns: Set<String> = []
    /// The latest answer text per chat during a turn; it becomes the chat's recap when the turn ends.
    var latestAnswers: [String: String] = [:]
    var crossReviews: [String: CrossReview] = [:]
    /// Owner-only inbox for agent-initiated `start_cross_review` requests; tests point it at a temp folder.
    var crossReviewRequestDirectory = CrossReviewRequestInbox.directory
    /// Owner-only inbox for the coordinator's archive requests; tests point it at a temp folder.
    var chatArchiveDirectory = ChatArchiveInbox.directory
    var chatArchiveWatcher: DispatchSourceFileSystemObject?
    /// Owner-only inbox for `configure_auto_archive` requests; tests point it at a temp folder.
    var autoArchiveControlDirectory = AutoArchiveControlInbox.directory
    var autoArchiveControlWatcher: DispatchSourceFileSystemObject?
    /// Owner-only inbox for `cold_offload` requests; tests point it at a temp folder.
    var coldOffloadControlDirectory = ColdOffloadControlInbox.directory
    var coldOffloadControlWatcher: DispatchSourceFileSystemObject?
    /// Owner-only inbox for `park_branch` requests; tests point it at a temp folder.
    var batchPoolDirectory = BatchPoolInbox.directory
    var batchPoolWatcher: DispatchSourceFileSystemObject?
    let accountLimitsSharing = AccountLimitsSharing()
    let coordinatorStateSharing = CoordinatorStateSharing()
    /// Owner-only inbox for the coordinator's chat-control requests; tests point it at a temp folder.
    var chatControlDirectory = CoordinatorChatControlInbox.directory
    var chatControlWatcher: DispatchSourceFileSystemObject?
    /// Proves that a request comes from the server of this coordinator chat; new in every launch and for every coordinator chat.
    var chatControlToken: (chatID: String?, value: String)?
    /// Requests taken from the inbox and not answered yet.
    var chatControlRequestsInFlight = 0
    /// How long `send_chat_message` waits for the interrupted turn to end.
    var chatControlInterruptWait: Duration = .seconds(15)
    // A worker with live children may keep the old server after revocation. Its deleted folder disables review.
    var revokedReviewArguments: [String: [String]] = [:]
    var turnProgressBuffers: [String: TurnProgressBuffer] = [:]
    var turnProgressTimers: [String: Task<Void, Never>] = [:]
    var turnProgressTasks: [String: Task<Void, Never>] = [:]
    var turnProgressRunners: [String: AgentGenerationRunner] = [:]
    /// Only a start or an end publishes; live progress stays in `activity.codingWorkerProgress`.
    var codingWorkers: [String: CodingWorkerRun] = [:] {
        didSet {
            guard oldValue.keys != codingWorkers.keys else { return }
            runsRevision &+= 1
            objectWillChange.send()
            batchReleases.projectActivityChanged()
        }
    }
    /// Workers told to stop whose process may still run, by chat. A newer stop of the same chat replaces the entry and waits for the older one.
    /// The chat counts as working until then, and nothing else reports the end of the stop.
    var stoppingWorkers: [String: (id: UUID, task: Task<Void, Never>)] = [:] {
        didSet {
            guard oldValue.keys != stoppingWorkers.keys else { return }
            runsRevision &+= 1
            objectWillChange.send()
            batchReleases.projectActivityChanged()
        }
    }
    var codingWorkerInboxRoot = CodingWorkerInbox.defaultRoot()
    /// Chat IDs whose high-context (>250k) nudge strip was dismissed during this app session.
    @Published var dismissedHighContextChatIDs: Set<String> = []
    func dismissHighContextNudge(for chatID: String) {
        dismissedHighContextChatIDs.insert(chatID)
    }
    /// The context size ("250k") the "start a new chat" nudge names; nil while the nudge is not shown.
    func highContextNudgeTokens(for chat: Chat) -> String? {
        guard let lastTokens = activity.usage[chat.id]?.last,
              HighContextNudgePolicy.shouldShow(
                  agent: chat.nativeSession?.connection.agent,
                  isCoordinator: chat.isCoordinator,
                  isScheduled: chat.isScheduledRecord || chat.scheduledJobID != nil || chat.isUnattendedIntegrator,
                  isArchived: chat.isArchived,
                  isWorking: isBusy(threadID: chat.id) || isSending(threadID: chat.id) || isCodingWorkerActive(chatID: chat.id),
                  lastContextTokens: lastTokens,
                  workers: chat.allCodingWorkers,
                  isDismissed: dismissedHighContextChatIDs.contains(chat.id)
              ) else { return nil }
        return HighContextNudgePolicy.formattedTokens(lastTokens)
    }
    var turnProgressRevealDelay: Duration = .seconds(20)
    var turnProgressInitialDelay: Duration = .seconds(45)
    var turnProgressInterval: Duration = .seconds(60)
    var turnProgressMinimumManualInterval: TimeInterval = 5
    /// Injectable check for opt-in periodic automatic AI turn progress summaries (defaults to UserDefaults: off).
    var turnProgressAutoSummaryEnabled: () -> Bool = { TurnProgress.isAutoSummaryEnabled }

    func runningTurnID(for chatID: String) -> String? {
        guard let run = runs[chatID], run.running else { return nil }
        return run.turnID
    }

    func hasReviewBackgroundWork(_ id: String) -> Bool {
        activity.hasBackgroundActivity(for: id)
    }

    func stopCrossReview(_ id: String) {
        guard let review = crossReviews.removeValue(forKey: id) else { return }
        review.stop()
        revokedReviewArguments[id] = review.arguments
    }

    /// Branch and changes per project folder (`GitStatusStore`).
    let gitStatus = GitStatusStore()
    /// The ACP agent catalog and the agents installed from it (`<root>/agents`); no I/O until Settings asks.
    var agentCatalog = AgentCatalogController()
    /// Pull request badges and the per-chat PR watch (`PullRequestStore`).
    let pullRequests: PullRequestStore
    /// Latest messages per chat for the chat directory, reloaded when the chat changes.
    var directoryHistoryCache: [String: (updated: Date, messages: [TranscriptItem])] = [:]
    /// Last written chat-directory payload so unchanged ticks skip disk writes.
    var lastChatDirectoryContent: (file: URL, chats: [ChatDirectory.Entry], projects: [ChatDirectory.ProjectEntry]?,
                                   providers: [ChatDirectory.HandoffProvider], defaultProvider: String?)?
    /// Explicit boot readiness gates (Wave 2C) so `boot()` unblocks UI immediately while consumers await-on-first-use.
    var handoffReadyTask: Task<[String], Never>?
    var schedulerReadyTask: Task<Void, Never>?
    var remoteReadyTask: Task<Void, Never>?
    var installationsReadyTask: Task<Void, Never>?
    var attentionReadyTask: Task<Void, Never>?
    var pullRequestsReadyTask: Task<Void, Never>?
    var mailBrokerReadyTask: Task<Void, Never>?
    var chromePolicyReadyTask: Task<Void, Never>?

    func ensureHandoffReady() async -> [String] { await handoffReadyTask?.value ?? [] }
    func ensureSchedulerReady() async { await schedulerReadyTask?.value }
    func ensureRemoteReady() async { await remoteReadyTask?.value }
    func ensureInstallationsReady() async { await installationsReadyTask?.value }
    func ensureAttentionReady() async { await attentionReadyTask?.value }
    func ensurePullRequestsReady() async { await pullRequestsReadyTask?.value }
    func ensureMailBrokerReady() async { await mailBrokerReadyTask?.value }
    func ensureChromeSessionImportPolicyReady() async { await chromePolicyReadyTask?.value }
    func awaitBootReadiness() async {
        _ = await ensureHandoffReady()
        await ensureSchedulerReady()
        await ensureRemoteReady()
        await ensureInstallationsReady()
        await ensureAttentionReady()
        await ensurePullRequestsReady()
        await ensureMailBrokerReady()
        await ensureChromeSessionImportPolicyReady()
    }
    @Published var state = SavedState() {
        // Any state change may add, remove or re-key a chat; the next event rebuilds the map.
        didSet {
            stateRevision &+= 1
            nativeSessionMap = nil; lookupIsCurrent = false; sidebarChats = nil; activeChatsCache = nil; latestJobChats = nil
            syncMenu(); syncBrowsersMenu(); syncHistoryState()
        }
    }
    /// Monotonic revisions bumped on `state`, `pending`, and `runs` writes for O(1) memoization keys.
    private(set) var stateRevision: UInt64 = 0
    private(set) var pendingRevision: UInt64 = 0
    private(set) var runsRevision: UInt64 = 0
    private(set) var sidebarInputsRevision: UInt64 = 0
    private(set) var archiveSummariesRevision: UInt64 = 0
    private(set) var agentStatesRevision: UInt64 = 0
    var attentionChatsCache: (key: AttentionChatsMemoKey, value: [(chat: Chat, waiting: ChatState.Waiting)])?
    var overviewChatsCache: (key: OverviewChatsMemoKey, value: [OverviewChat])?
    var overviewUnfinishedPlansCache: (key: OverviewPlansMemoKey, value: [OverviewPlanProgress])?
    var overviewCompletedPlansCache: (key: OverviewPlansMemoKey, value: [OverviewCompletedPlan])?
    var overviewProjectPageCache: (key: ProjectPageMemoKey, value: ProjectPageSnapshot)?
    var attentionNoticesCache: (key: AttentionNoticesMemoKey, value: [AppNotice])?
    var sidebarSnapshotCache: (key: SidebarSnapshotMemoKey, value: SidebarSnapshot)?
    /// Narrow `@Observable` slice read by `ChatHistoryView` instead of observing `WorkspaceModel.objectWillChange`.
    let historyState = ChatHistoryState()
    /// Observed by the app menu instead of the model (`WorkspaceApp`).
    let menu = AppMenuState()
    /// Command palette and chat shortcuts (`ChatNavigation.swift`).
    let navigation = WorkspaceNavigation()
    private func syncMenu() { menu.update(ready: !isBootstrapping, hasProject: selectedProject != nil) }
    private func syncBrowsersMenu() {
        guard !runningBrowserChats.isEmpty else { return browsersMenu.update([]) }
        browsersMenu.update(runningBrowserChats.keys.compactMap(chatIndex).sorted().map { index in
            let chat = state.chats[index]
            return RunningBrowsersState.Entry(id: chat.id, label: [chat.title, project(chat.projectID)?.name].compactMap { $0 }.joined(separator: " · "))
        })
    }
    /// (connection, native ID) -> chat ID for `receive`, built on demand after a state change instead of
    /// filtering every chat for every streamed delta.
    private var nativeSessionMap: NativeSessionMap?
    func appID(for session: AgentSessionReference) -> String? {
        if nativeSessionMap == nil { nativeSessionMap = NativeSessionMap(chats: state.chats) }
        return nativeSessionMap?.appID(for: session)
    }
    /// Chat and project positions by ID. Most state changes edit a chat in place, so positions outlive a change: each one
    /// is checked against the state, and only a miss after a change rebuilds them. A scan instead costs milliseconds per
    /// read with thousands of archived chats; use `chat`, `chatIndex` and `hasChat`.
    private var lookup = StateLookup(SavedState())
    private var lookupIsCurrent = false
    private func position(_ find: (StateLookup) -> Int?) -> Int? {
        if let index = find(lookup) { return index }
        guard !lookupIsCurrent else { return nil }
        lookup = StateLookup(state); lookupIsCurrent = true
        return find(lookup)
    }
    func chatIndex(_ id: String) -> Int? {
        position { lookup in lookup.chats[id].flatMap { state.chats.indices.contains($0) && state.chats[$0].id == id ? $0 : nil } }
    }
    func chat(_ id: String) -> Chat? { chatIndex(id).map { state.chats[$0] } }
    func project(_ id: UUID) -> Project? {
        position { lookup in lookup.projects[id].flatMap { state.projects.indices.contains($0) && state.projects[$0].id == id ? $0 : nil } }
            .map { state.projects[$0] }
    }
    func hasChat(_ id: String) -> Bool { chatIndex(id) != nil }
    private var activeChatsCache: [Chat]?
    /// Chats outside the archive in stored order, collected once per state change.
    var activeChats: [Chat] {
        if let activeChatsCache { return activeChatsCache }
        let active = state.activeChats()
        activeChatsCache = active
        return active
    }
    private var latestJobChats: [UUID: Int]?
    /// The newest chat of a scheduled job, archived ones included; one pass over the archive per state change serves every job.
    func latestScheduledChat(of job: UUID) -> Chat? {
        if latestJobChats == nil {
            let list = state.chats
            latestJobChats = list.indices.reduce(into: [:]) { newest, index in
                guard let job = list[index].scheduledJobID else { return }
                if let known = newest[job], list[known].updated >= list[index].updated { return }
                newest[job] = index
            }
        }
        return latestJobChats?[job].map { state.chats[$0] }
    }
    private var sidebarChats: [UUID: [Chat]]?
    /// Active chats per project in sidebar order, grouped once per state change instead of once per project row.
    var activeChatsByProject: [UUID: [Chat]] {
        if let sidebarChats { return sidebarChats }
        let grouped = state.activeChatsByProject(activeChats)
        sidebarChats = grouped
        return grouped
    }
    func sidebarSections(_ listing: SidebarListing) -> SidebarSections {
        state.sidebarSections(listing, chatsByProject: activeChatsByProject)
    }
    @Published var projectID: UUID? {
        didSet { syncMenu(); syncHistoryState() }
    }
    @Published var chatID: String? {
        didSet {
            if chatID != oldValue { transcript.cancelPending() }
            syncHistoryState()
        }
    }
    @Published var showingArchive = false
    /// Where the Settings window goes next; `SettingsView` takes it and clears it.
    @Published var pendingSettingsTarget: AppSettingsTarget?
    @Published var archiveViewingChat = false
    /// Scheduled-jobs UI state (`JobLedger`, readiness, selection, page toggle); observed per property.
    let jobsStore = JobsStore()
    var selectedScheduledJobID: String? {
        get { jobsStore.selectedScheduledJobID }
        set { jobsStore.replaceSelectedScheduledJobID(newValue) }
    }
    var showingJobs: Bool {
        get { jobsStore.showingJobs }
        set { jobsStore.replaceShowingJobs(newValue) }
    }
    var jobLedger: JobLedger {
        get { jobsStore.jobLedger }
        set { jobsStore.replaceJobLedger(newValue) }
    }
    var schedulerReady: Bool {
        get { jobsStore.schedulerReady }
        set { jobsStore.replaceSchedulerReady(newValue) }
    }
    /// Stops scheduling after `error`, shows it, and keeps it for the web client.
    func failScheduler(_ error: Error) {
        jobsStore.failScheduler(error)
        self.error = error.localizedDescription
    }
    let jobStore: JobStore
    var attention: AttentionLedger {
        get { attentionState.attention }
        set { attentionState.replaceAttention(newValue) }
    }
    var showingAttention: Bool {
        get { attentionState.showingAttention }
        set { attentionState.replaceShowingAttention(newValue) }
    }
    /// Lives next to the job ledger, so tests with a temporary job store never touch the user's file.
    let attentionStore: AttentionStore
    var schedulerTask: Task<Void, Never>?
    /// Earliest time the watchdog retries a scheduler that stopped after an error.
    var schedulerRecoveryAfter = Date.distantPast
    var jobTasks: [UUID: Task<Void, Never>] = [:]
    var jobExecutorFactories = AgentIntegrationFactory.scheduled
    /// The running app's bundle and executable; decides which chats get `app_log` and `request_app_restart`.
    /// Tests replace it; at runtime nothing an agent controls changes it.
    var hostBundle: (bundle: URL, executable: URL?) = (Bundle.main.bundleURL, Bundle.main.executableURL)
    var jobExecutors: [UUID: any AgentScheduledExecutor] = [:]
    var schedulerStopping = false
    var scheduleControlDirectory: URL { Locations.root.appendingPathComponent("schedule-control") }
    var scheduleControlWatcher: DispatchSourceFileSystemObject?
    var processingScheduleControl = false
    var pendingScheduleControlDrain = false
    @Published var archiveSummaries: [String: ArchiveSummaryRecord] = [:] {
        didSet { archiveSummariesRevision &+= 1 }
    }
    @Published var archiveSummaryQueueUpdating = false
    var archiveSummaryCancellationIDs: Set<String> = [] {
        didSet { sidebarInputsRevision &+= 1 }
    }
    enum SummaryWorker: Hashable { case primary, additional }
    struct ActiveArchiveSummary {
        let threadID: String
        let connection: AgentConnectionID
    }
    @Published var activeArchiveSummaries: [SummaryWorker: ActiveArchiveSummary] = [:]
    var summaryWorkers: [SummaryWorker: Task<Void, Never>] = [:]
    var summaryTask: Task<Void, Never>? { summaryWorkers[.primary] ?? summaryWorkers[.additional] }
    var summaryParallelCapacity: (() -> Bool)?
    var restartRequested = false {
        didSet {
            if oldValue != restartRequested {
                mobileRemote.restart = restartRequested ? .pending : nil
                directRemote.restart = restartRequested ? .pending : nil
                verificationObserver.reconcileAll(forceWritePaths: Set(state.projects.map(\.path)))
                batchReleases.refreshStatus()
                if restartRequested {
                    pauseActiveHandoffPlanCountdowns(reason: .restartPending)
                    cancelAutonomyTriage()
                    cancelAutonomyBacklogGrooming()
                    autonomyEngine.stopStalledTasksForRestart()
                    autonomySelfCheck.abortForRestart()
                } else { reconcileAutonomyTriage(); autonomyEngine.reconcile(); planQueue.reconcile(); reconcileAutonomyBacklogGrooming(); autonomyBacklogExecutor.reconcile(); batchReleases.reconcile() }
            }
        }
    }
    /// Chats that asked for the pending restart and stayed hung after the app tried to stop them; their turn and background
    /// work no longer hold it (`AppRestartController`).
    var deadlockedRestartInitiatorChatIDs: Set<String> = []
    /// Observes `.build/verification/status.json` across projects, writes outbound host directives, and wakes waiting chats.
    let verificationObserver = VerificationQueueObserver()
    var browserAssist = BrowserAssistCenter()
    let projectOverviews = ProjectOverviewCenter()
    lazy var overviewActions = OverviewActionCenter(model: self)
    lazy var coordinator = OverviewCoordinator(model: self)
    /// Something that waits for the user may have changed. Not part of `changes`: its other followers do not show these sources.
    let overviewChanges = PassthroughSubject<Void, Never>()
    /// Full-text index of chat dialogue for the archive search and the chat-search tools (`ChatSearch.swift`).
    let chatSearchIndex: ChatSearchIndex
    var chatIndexTask: Task<Void, Never>?
    /// Local cross-agent semantic memory (`huggingface/funes`) background indexer and status.
    lazy var semanticMemoryIndexer = SemanticMemoryIndexer(paths: SemanticMemoryPaths(appDataRoot: Locations.root))
    var semanticMemorySyncTask: Task<Void, Never>?
    /// Chats changed while a sync was waiting or running; another one follows it.
    var semanticMemoryChangedDuringSync = false
    @Published var semanticMemoryStatus = SemanticMemoryRuntimeStatus()
    /// The chats as the last completed index run saw them; an unchanged list skips the run.
    var chatIndexedInfos: [ChatSearchIndex.ChatInfo]?
    var chatIndexedFingerprint: Int?
    var titleTasks: [String: Task<Void, Never>] = [:]
    private var titleRunners: [String: AgentGenerationRunner] = [:]
    private var manuallyNamedChatIDs: Set<String> = []
    let summaryResources: URL?
    /// The home whose parent holds the app's workflow skills (`summarySkillsDirectory`).
    let summaryHome: URL
    let transcript = TranscriptPresentation()
    /// Git checkpoints at turn start and end (`TurnCheckpointing.swift`).
    let turnCheckpoints = TurnCheckpointCoordinator()
    var items: [TranscriptItem] {
        get { transcript.items }
        set { transcript.replace(newValue) }
    }
    @Published var localHistoryNotice: String?
    /// Periodic pass that archives inactive chats (`AutoArchive.swift`).
    var autoArchiveTask: Task<Void, Never>?
    var autoArchiveWakeObserver: NSObjectProtocol?
    var autoArchiveInitialDelay: Duration = .seconds(120)
    var autoArchiveWakeDelay: Duration = .seconds(30)
    var autoArchiveInterval: Duration = .seconds(300)
    var autoArchivePassRunning = false
    var completedPlanAutoArchiveRunning = false
    var completedPlanAutoArchiveNeedsRevisit = false
    /// Waiting and running checks of finished turns by chat, and the last of them, which the next one waits for (`TurnChecks.swift`).
    var turnCheckTimers: [String: Task<Void, Never>] = [:]
    var lastTurnCheck: Task<Void, Never>?
    var turnCheckDelay: Duration = .seconds(120)
    /// Digests and stall recovery (`CoordinatorEventRouter.swift`).
    let coordinatorAutomation = CoordinatorAutomationRuntime()
    let coordinatorAccess = CoordinatorAccessRuntime()
    let autonomyTriage = AutonomyTriageRuntime()
    let autonomyBacklogGrooming = AutonomyBacklogGroomingRuntime()
    let backlogStore = BacklogStore()
    let autonomyWatchdog: AutonomyWatchdogRuntime
    var userActivityClock = UserActivityClock()
    lazy var autonomyEngine = AutonomySelfHealingEngine(model: self)
    lazy var planQueue = AutonomyPlanQueueReconciler(model: self)
    lazy var autonomyBacklogExecutor = AutonomyBacklogExecutor(model: self)
    lazy var autonomyDeployment = AutonomyDeploymentCoordinator(model: self)
    lazy var batchReleases = BatchReleaseCoordinator(model: self)
    lazy var assistantEngine = AssistantEngine(model: self)
    /// Takes a published change of the assistant back (`WorkspaceModel+AssistantBriefing.swift`); tests replace it.
    var assistantRedoRevert: @Sendable (AssistantRedoWorktree.Request) async throws -> BatchPoolCandidate = { try await AssistantRedoWorktree.revert($0) }
    /// Redos whose commit is being made now.
    var assistantRedosInFlight: Set<UUID> = []
    var assistantRedoMonitor: Task<Void, Never>?
    /// Database backups (`WorkspaceModel+Backups.swift`), beside the job store like the ledgers.
    lazy var sqliteBackupManager = makeSQLiteBackupManager()
    /// The last known state of the backups; nil until it is read. Its changes publish a new remote snapshot.
    @Published var sqliteBackupStatus: SQLiteBackupStatus?
    var sqliteBackupLoop: Task<Void, Never>?
    /// Sessions of old chats in Google Drive (`WorkspaceModel+ColdOffload.swift`).
    lazy var coldSessionManager = makeColdSessionManager()
    var coldSessionLoop: Task<Void, Never>?
    var coldOffloadTasks: [String: Task<ColdSessionRef, Error>] = [:]
    /// The nightly or manual run over all old chats, and the progress of the current or last one.
    var coldOffloadBatch: Task<Void, Never>?
    @Published var coldOffloadProgress = ColdOffloadProgress()
    /// The wait of a run after a transport failure, times the failures in a row; tests turn it off.
    var coldOffloadTransportBackoff: Duration = .seconds(5)
    /// Old chats that turned out to have no session files on this Mac.
    var chatsWithoutSessionFiles: Set<String> = []
    /// Why the last restore of a chat's session failed, until the next attempt.
    @Published var coldRestoreErrors: [String: ColdSessionErrorCode] = [:]
    @Published var restoringChatIDs: Set<String> = []
    var coldRestoreRetries: [String: ColdRestoreRetry] = [:]
    /// Waits before the second and later attempts of a queue to restore its session; tests shorten them.
    var coldRestoreRetryDelays: [Duration] = [.seconds(60), .seconds(300), .seconds(900)]
    lazy var autonomySelfCheck = AutonomySelfCheckController(model: self)
    /// Starts a restart into a self-made build; false when another one waits. Set by the app delegate.
    var requestAutonomousWatchdogRestart: ((AutonomousRestart) -> Bool)?
    /// Registers a chat to be automatically continued after the currently pending restart completes. Set by the app delegate.
    var registerRestartContinuation: ((String) -> Void)?
    /// Why the last installation of the watchdog failed; shown in Settings.
    @Published var autonomyWatchdogError: String?
    var turnTriageOverride: (@MainActor (Chat) async -> TurnTriage.Outcome)?
    var autoArchiveInactivityThreshold: TimeInterval { state.resolvedAutoArchiveTimeout.interval }
    /// One-time launch pass that reduces the tool bodies of archived chats (`ActivityCleanup.swift`).
    var activityCleanupTask: Task<Void, Never>?
    /// The launch pass starts after this delay and, while any chat runs or sends, pauses before each chat so live turns
    /// keep most of the store and adapter actors; tests shorten both.
    var activityCleanupLaunchDelay: Duration = .seconds(60)
    var activityCleanupBusyPause: Duration = .seconds(1)
    /// Set by the app delegate once a quit or restart has started. Connections close in the next seconds, so a send
    /// in this window cannot be confirmed: `send` and a failing `deliver` keep the message in the persisted queue instead.
    var shuttingDown = false
    /// Agents whose `connect` found a running turn; tried again when a turn ends.
    private(set) var pendingConnectIDs: Set<AgentConnectionID> = []
    /// Chats whose queue does not move, and the one alert each of them may show; tests shorten the delay.
    var queueWaitStates: [String: QueueWaitState] = [:]
    var queueWaitAlertDelay: Duration = .seconds(60)
    /// Why the app refused the chat's latest message (`QueueWaitReasonCode`).
    var lastDeliveryErrorCode: [String: String] = [:]
    var worktreeMissingClearedText: [String: String] {
        get { state.worktreeMissingClearedText ?? [:] }
        set { state.worktreeMissingClearedText = newValue.isEmpty ? nil : newValue }
    }
    private(set) var historyRefreshTasks: [String: Task<Void, Never>] = [:]
    private var historyEventRevisions: [String: Int] = [:]
    /// Chat ID -> `historyEventRevisions[id]` at the last complete engine history sync in this connection epoch.
    private var syncedHistoryRevisions: [String: Int] = [:]
    /// Active engine history fetch for the currently opened chat; cancelled immediately on chat switch.
    private var openChatHistoryTask: Task<Void, Never>?
    /// Small main-actor MRU of recently opened transcripts so warm chat switches render on the first frame with no spinner flash.
    private struct WarmTranscript {
        let items: [TranscriptItem]
        let notice: String?
        let completeness: AgentTranscriptSnapshot.Completeness?
    }
    private var recentOpenTranscripts: [String: WarmTranscript] = [:]
    private var recentOpenTranscriptOrder: [String] = []
    private static let recentOpenTranscriptLimit = 4
    /// Launch delay before post-connect history backfill starts, so it does not compete with interactive opens.
    var backfillLaunchDelay: Duration = .seconds(5)

    func releaseOpenTranscriptCache(keeping kept: String? = nil) {
        if let kept, let entry = recentOpenTranscripts[kept] {
            recentOpenTranscripts = [kept: entry]
            recentOpenTranscriptOrder = [kept]
        } else {
            recentOpenTranscripts.removeAll()
            recentOpenTranscriptOrder.removeAll()
        }
    }

    /// Memory pressure hook: clears warm transcript, remote, web, and chat-directory history caches rebuilt on demand.
    func releaseMemoryCaches(keeping kept: String? = nil) {
        releaseOpenTranscriptCache(keeping: kept)
        remoteHistoryCache.removeAll()
        remoteChatCache.removeAll()
        remoteRoleRefusalsCache.removeAll()
        webHistoryCache.removeAll()
        directoryHistoryCache.removeAll()
        lastChatDirectoryContent = nil
    }

    private func rememberOpenTranscript(chatID id: String, items: [TranscriptItem], notice: String?, completeness: AgentTranscriptSnapshot.Completeness?) {
        guard !items.isEmpty else { return }
        recentOpenTranscripts[id] = WarmTranscript(items: items, notice: notice, completeness: completeness)
        recentOpenTranscriptOrder.removeAll { $0 == id }
        recentOpenTranscriptOrder.append(id)
        while recentOpenTranscriptOrder.count > Self.recentOpenTranscriptLimit {
            let evicted = recentOpenTranscriptOrder.removeFirst()
            recentOpenTranscripts.removeValue(forKey: evicted)
        }
    }

    private func invalidateCachedTranscript(_ id: String) {
        recentOpenTranscripts.removeValue(forKey: id)
        recentOpenTranscriptOrder.removeAll { $0 == id }
        syncedHistoryRevisions.removeValue(forKey: id)
    }
    @Published var pending: [PendingAction] = [] {
        didSet { pendingRevision &+= 1; coordinatorAccess.prune(keeping: pending); autonomyBacklogExecutor.pendingChanged(pending); batchReleases.integrator.pendingChanged(pending) }
    }
    var appApprovalContinuations: [UUID: CheckedContinuation<Bool, Never>] = [:]
    /// Chats that asked for the pending restart; mirrored from AppRestartController for the sidebar.
    @Published var restartWaitingChatIDs: [String] = [] {
        didSet { sidebarInputsRevision &+= 1 }
    }
    /// Thread ID -> context usage; lives in `activity`, so a usage report does not publish the model.
    var usage: [String: UsageSnapshot] {
        get { activity.usage }
        set { activity.replaceUsage(newValue) }
    }
    /// Models the current agent's engine listed; empty for catalog agents.
    var models: [AgentModelInfo] { agentState(currentAgent).models }
    /// Discovered models shown in model pickers (omitting `AgentProfile.hiddenModels`, which stay in `models` for internal features).
    func selectableModels(for id: AgentConnectionID?) -> [AgentModelInfo] {
        guard let id else { return [] }
        let hidden = profile(id)?.hiddenModels ?? []
        let list = agentState(id).models
        return hidden.isEmpty ? list : list.filter { !hidden.contains($0.id) }
    }
    var selectableModels: [AgentModelInfo] { selectableModels(for: currentAgent) }
    @Published var draftEffort = "medium"
    var effort: String {
        get {
            // A catalog agent's pick is `claudeEffort`; it never leaks into this free-form effort.
            guard let chat = selectedChat else {
                guard modelCatalog(currentAgent) == nil else { return draftEffort }
                return newChatChoice(currentAgent, project: projectID).effort ?? defaultEffortSetting(currentAgent) ?? draftEffort
            }
            return chat.effort ?? "medium"
        }
        set {
            if let index = chatID.flatMap(chatIndex) {
                setEffort(newValue, chatAt: index)
            } else { pickNewChatModel { $0.effort = newValue } }
        }
    }
    private var newChatDrafts: [UUID: String] = [:]
    private var chatDrafts: [String: String] = [:]
    /// When the unsent text of each chat last changed (`CoordinatorDeliveryGuard`); a chat without such text has no entry.
    private(set) var chatDraftUpdatedAt: [String: Date] = [:]
    /// The composer's live text. It is not part of the model's publication: the editor writes it on every
    /// keystroke, and only the views bound to it (editor, placeholder, send and restore buttons) follow it.
    let composer = ComposerState()
    /// The composer text as the model and its callers see it; a write reaches the editor through `composer`.
    var draft: String {
        get { composer.text }
        set { composer.text = newValue }
    }
    /// Every change, typed or set, is kept for the chat (or the project's new chat) it belongs to.
    private func storeDraft(_ draft: String) {
        if let chatID {
            setChatDraft(draft, for: chatID)
        } else if let projectID {
            newChatDrafts[projectID] = draft.isEmpty ? nil : draft
        }
    }
    /// Opening a chat stores its text again, which is no change.
    private func setChatDraft(_ draft: String, for id: String) {
        guard chatDrafts[id] ?? "" != draft else { return }
        chatDrafts[id] = draft.isEmpty ? nil : draft
        chatDraftUpdatedAt[id] = draft.isEmpty ? nil : coordinatorAutomation.clock()
        if !draft.isEmpty { userActivityClock.recordLocalActivity() }
    }
    /// Records a remote typing heartbeat as a fresh draft timestamp for `CoordinatorDeliveryGuard`.
    func noteRemoteTypingDraft(chatID: String, at date: Date) {
        chatDraftUpdatedAt[chatID] = date
    }
    /// Registered agent connections in the factory's order (`AgentIntegrationFactory.profiles`).
    let agentIDs: [AgentConnectionID]
    private let slots: [AgentConnectionID: AgentConnectionSlot]
    /// Connection, sign-in, descriptor, models and limits of every registered connection. One dictionary of values, so
    /// every change publishes the model as the separate per-agent properties did.
    @Published var agentStates: [AgentConnectionID: AgentConnectionState] {
        didSet { agentStatesRevision &+= 1 }
    }
    func agentState(_ id: AgentConnectionID?) -> AgentConnectionState { id.flatMap { agentStates[$0] } ?? AgentConnectionState() }
    func client(_ id: AgentConnectionID) -> AgentClient? { slots[id]?.client }
    /// The connection's runner for isolated generation (archive summaries).
    func generationRunner(connection id: AgentConnectionID) -> AgentGenerationRunner? { slots[id]?.generationRunner }
    func registration(_ id: AgentConnectionID) -> AgentRegistration? { slots[id]?.registration }
    func profile(_ id: AgentConnectionID?) -> AgentProfile? { id.flatMap { slots[$0]?.profile } }
    func traits(_ id: AgentConnectionID?) -> AgentAppTraits { profile(id)?.traits ?? [] }
    func isRegistered(_ id: AgentConnectionID?) -> Bool { id.map { slots[$0] != nil } ?? false }
    /// The registered connection that runs jobs stored with `engine`.
    func connection(for engine: JobEngine) -> AgentConnectionID? { agentIDs.first { slots[$0]?.profile.engine == engine } }
    /// The first registered connection with all of `traits`.
    func firstAgent(with traits: AgentAppTraits) -> AgentConnectionID? { agentIDs.first { self.traits($0).isSuperset(of: traits) } }
    func connectionOfChat(_ id: String) -> AgentConnectionID? { chat(id)?.nativeSession?.connection }
    /// Name of the agent that owns a session; an unknown agent shows its raw ID, never another agent's name.
    func agentName(_ connection: AgentConnectionID?) -> String { profile(connection)?.name ?? connection?.agent.rawValue ?? "" }
    var anyAgentConnecting: Bool { agentStates.values.contains { $0.connecting } }
    /// Agents new chats, jobs and limits may pick: every registered one whose CLI is present.
    var selectableAgentIDs: [AgentConnectionID] { agentIDs.filter { agentState($0).installed } }
    /// Agents with a section in Settings → Accounts: all but a legacy one nobody uses (no CLI and no chat of it).
    var accountAgentIDs: [AgentConnectionID] {
        agentIDs.filter { id in
            profile(id)?.legacy != true || agentState(id).installed || state.chats.contains { $0.nativeSession?.connection == id }
        }
    }
    /// Looks for the CLIs the user installs (file checks only); a found or removed CLI updates its agent.
    func refreshInstallations() {
        for id in agentIDs {
            guard let installation = profile(id)?.installation else { continue }
            let installed = installation.isInstalled()
            if agentState(id).installed != installed { agentStates[id]?.installed = installed }
        }
    }
    /// Stops an agent's engine before its CLI is removed; its chats show it disconnected until it connects again.
    func stopAgent(_ id: AgentConnectionID) async {
        guard let slot = slots[id] else { return }
        pendingConnectIDs.remove(id)
        slot.historyBackfillTask?.cancel()
        await slot.client.stop()
        agentStates[id]?.connected = false; agentStates[id]?.authenticated = false
        resetAgentState(id)
    }
    @Published private(set) var isBootstrapping = true {
        didSet { syncMenu() }
    }
    /// True when `store.load()` fails during `boot()`, preventing watchdog health confirmation.
    private(set) var storeLoadFailed = false
    /// Run flags per chat; they change at turn and send boundaries. The live activity line is in `activity.statuses`.
    @Published var runs: [String: ChatRunState] = [:] {
        didSet { runsRevision &+= 1; syncHistoryState(); batchReleases.projectActivityChanged(); publishCoordinatorState() }
    }
    /// Values that change many times per turn, observed per property by the views that show them (`ChatActivityStore`).
    let activity = ChatActivityStore()
    /// Settings proposals, handoff proposals, and handoff plans; observed per property (`ProposalsStore`).
    let proposalsStore = ProposalsStore()
    /// Auto-advance countdowns for handoff plans; observed per property (`HandoffPlanCountdownStore`).
    let handoffPlanCountdownStore = HandoffPlanCountdownStore()
    /// Every change Combine consumers (phone sync, notch island, Fringe) follow: the model's publications and extracted stores.
    /// `objectWillChange` alone no longer covers live activity, proposals, countdowns, attention, or scheduled jobs.
    var changes: AnyPublisher<Void, Never> {
        Publishers.MergeMany(
            objectWillChange.map { _ in () }.eraseToAnyPublisher(),
            activity.changes.eraseToAnyPublisher(),
            handoffPlanCountdownStore.changes.eraseToAnyPublisher(),
            proposalsStore.changes.eraseToAnyPublisher(),
            attentionState.changes.eraseToAnyPublisher(),
            jobsStore.changes.eraseToAnyPublisher()
        ).eraseToAnyPublisher()
    }
    /// Idle chats whose agent still runs background tasks and will resume on its own; thread ID -> task count.
    private(set) var backgroundWaits: [String: Int] {
        get { activity.backgroundWaits }
        set { publishingBackgroundWork { activity.replaceBackgroundWaits(newValue) } }
    }
    /// Thread ID -> sub-agents its agent delegated to (running ones and those finished since the last user message).
    private(set) var subagents: [String: [AgentSubagent]] {
        get { activity.subagents }
        set { publishingBackgroundWork { activity.replaceSubagents(newValue) } }
    }
    /// Thread ID -> background commands and watchers of its agent (running ones and those finished since the last user message).
    private(set) var backgroundTasks: [String: [AgentBackgroundTask]] {
        get { activity.backgroundTasks }
        set { publishingBackgroundWork { activity.replaceBackgroundTasks(newValue) } }
    }
    /// Progress of the same work changes often and is not in the coordinator's state.
    private func publishingBackgroundWork(_ change: () -> Void) {
        let before = backgroundWorkChatIDs
        change()
        if backgroundWorkChatIDs != before { publishCoordinatorState() }
    }
    /// Thread ID -> running sub-agents silent longer than `SubagentWatch` allows; set by `SubagentWatching`.
    var stalledSubagents: [String: Set<String>] {
        get { activity.stalledSubagents }
        set { activity.replaceStalledSubagents(newValue) }
    }
    /// Thread ID -> the commands and the settings its agent session last reported (ACP-shaped, stage C). Kept for the
    /// composer; not published because no view shows them yet (the composer has no command list, and the model and
    /// effort chips still come from the agent's model catalog).
    private(set) var sessionCommands: [String: [AgentCommand]] = [:]
    private(set) var sessionConfigOptions: [String: [AgentConfigOption]] = [:]
    /// Stop requests in flight, keyed by `stopKey`; their buttons stay disabled until the engine answers.
    @Published private(set) var stoppingTasks: Set<String> = []
    @Published private(set) var deletingChatIDs: Set<String> = [] {
        didSet { sidebarInputsRevision &+= 1 }
    }
    @Published private(set) var archivingChatIDs: Set<String> = [] {
        didSet { sidebarInputsRevision &+= 1 }
    }
    func isChangingChat(_ id: String) -> Bool { deletingChatIDs.contains(id) || archivingChatIDs.contains(id) || configuringRemoteChats.contains(id) || configuringBrowserChats.contains(id) || archiveSummaryCancellationIDs.contains(id) }
    func isArchived(_ id: String) -> Bool { chat(id)?.isArchived == true }
    var selectedChatIsArchived: Bool { selectedChat?.isArchived == true }
    private(set) var completedTurns: [String: (status: AgentExecutionOutcome, hasError: Bool)] = [:]
    private var currentRunKey: String { chatID ?? "new:" + selectionGeneration.uuidString }
    var sending: Bool { runs[currentRunKey]?.sending == true }
    /// Any chat with a running turn or a send in flight; background passes yield to them.
    var anyChatRunsOrSends: Bool { runs.values.contains { $0.running || $0.sending } }
    var busy: Bool { runs[currentRunKey]?.running == true }
    var workingStatus: String? { busy ? activity.statuses[currentRunKey] : nil }
    var workingSince: Date? { busy ? runs[currentRunKey]?.turnID.flatMap { turnStarts[currentRunKey + ":" + $0] } : nil }
    var queuePaused: Bool { runs[currentRunKey]?.queuePaused ?? true }
    var priorityMessageID: String? { runs[currentRunKey]?.priorityMessageID }
    var anyBusy: Bool { hasWorkOutsideArchiveSummaries || summaryTask != nil || archiveSummaryQueueUpdating }
    var hasWorkOutsideArchiveSummaries: Bool { hasWorkOutsideTurns || anyChatRunsOrSends }
    private var hasWorkOutsideTurns: Bool { jobLedger.runs.contains { $0.status.active } || !deletingChatIDs.isEmpty || !archivingChatIDs.isEmpty || hasActiveCodingWorker || !crossReviews.isEmpty || !restoringChatIDs.isEmpty }
    /// `anyBusy` without stuck turns and deadlocked restart initiators: they would hold a requested restart forever.
    var hasBusyWorkBlockingRestart: Bool {
        hasWorkOutsideTurns || summaryTask != nil || archiveSummaryQueueUpdating
            || runs.contains { id, run in
                run.sending || (run.running && !deadlockedRestartInitiatorChatIDs.contains(id) && !isTurnStalled(chatID: id, turnID: run.turnID))
            }
    }
    func isBusy(threadID: String) -> Bool { runs[threadID]?.running == true }
    func isSending(threadID: String) -> Bool { runs[threadID]?.sending == true }
    /// Chats with a running or sending turn, without scanning every chat.
    var activeRunChatIDs: [String] { runs.compactMap { $0.value.running || $0.value.sending ? $0.key : nil } }
    /// Live activity label and start of a chat's running turn, or of its coding worker while the chat itself is idle.
    func runActivity(threadID: String) -> (status: String?, since: Date?) {
        guard let run = runs[threadID], run.running else {
            guard isCodingWorkerActive(chatID: threadID) else { return (nil, nil) }
            return (codingWorkerActivityStatus(chatID: threadID), chat(threadID)?.codingWorker?.startedAt)
        }
        return (activity.statuses[threadID], run.turnID.flatMap { turnStarts[threadID + ":" + $0] })
    }
    /// An idle chat whose agent will continue on its own once its background tasks finish.
    func backgroundWaitNotice(_ threadID: String) -> String? {
        guard !isBusy(threadID: threadID), let count = backgroundWaits[threadID] else { return nil }
        return Self.backgroundWaitText(count)
    }
    static func stopKey(threadID: String, task: String?) -> String { threadID + ":" + (task ?? "*") }
    /// Stops one background task or sub-agent of a chat (`task`), or all of them (`nil`). The request is sent once.
    /// False when the agent did not confirm it.
    @discardableResult func stopBackgroundTasks(threadID: String, task: String? = nil) async -> Bool {
        let key = Self.stopKey(threadID: threadID, task: task)
        guard stoppingTasks.insert(key).inserted else { return true }
        defer { stoppingTasks.remove(key) }
        do { try await clientForChat(threadID).stopTasks(task, session: sessionForChat(threadID)); return true }
        catch { self.error = error.localizedDescription; return false }
    }
    /// The end of a background task's output; read-only, so a panel may poll it.
    func taskOutput(threadID: String, task: String) async throws -> AgentTaskOutput {
        try await clientForChat(threadID).taskOutput(task, session: sessionForChat(threadID))
    }
    var turnStarts: [String: Date] = [:] {
        didSet { syncHistoryState() }
    }
    var tokenTotals: [String: TokenCounters] = [:]
    private var turnTokens: [String: ResponseTokenTracker] = [:]
    private func resetRuns() {
        runs.removeAll(); activity.replaceStatuses([:]); turnStarts.removeAll(); tokenTotals.removeAll(); turnTokens.removeAll()
    }
    @Published var loadingChat = false {
        didSet { syncHistoryState() }
    }
    @Published var error: String?
    /// A notice that is not a failure (`AgentEvent.Payload.warning`), shown without the error style.
    @Published var warning: String?
    /// Project settings changes agents proposed (`SettingsProposalInbox`), waiting for the user's decision.
    var settingsProposals: [SettingsProposalReview] {
        get { proposalsStore.settingsProposals }
        set { proposalsStore.replaceSettingsProposals(newValue) }
    }
    var remoteSettingsProposals = RemoteSettingsProposals()
    /// The inbox the proposals are read from; tests point it at a folder of their own.
    var settingsProposalDirectory = SettingsProposalInbox.directory
    /// The first listing seeds the known proposals without announcing them (a restart re-derives the cards silently).
    var settingsProposalsLoaded = false
    /// Staged cross-project / task handoff cards (`HandoffProposalInbox`), waiting for the user to launch or dismiss.
    var handoffProposals: [HandoffProposal] {
        get { proposalsStore.handoffProposals }
        set { proposalsStore.replaceHandoffProposals(newValue) }
    }
    var launchingHandoffProposalIDs: Set<String> {
        get { proposalsStore.launchingHandoffProposalIDs }
        set { proposalsStore.replaceLaunchingHandoffProposalIDs(newValue) }
    }
    var handoffProposalDirectory = HandoffProposalInbox.directory
    var handoffProposalsLoaded = false
    /// Chat ID -> the handoff card that started it since launch, for the web client that launched the card.
    private(set) var handoffProposalIDByChat: [String: String] = [:]
    private var handoffLaunchOrder: [String] = []
    static let handoffLaunchLimit = 50
    func noteHandoffLaunched(chat: String, proposal: String) {
        handoffProposalIDByChat[chat] = proposal
        handoffLaunchOrder = handoffLaunchOrder.filter { $0 != chat } + [chat]
        while handoffLaunchOrder.count > Self.handoffLaunchLimit { handoffProposalIDByChat[handoffLaunchOrder.removeFirst()] = nil }
        mobileRemote.requestPublication(immediate: true)
    }
    /// Cards and plans (by lowercase plan ID) that the coordinator staged in a turn of the user, or that the user restored.
    var acceptedCoordinatorProposals: Set<String> = []
    /// Cards and plans older than this launch were already shown to the user.
    let launchedAt = Date()
    var handoffPlans: [HandoffPlan] {
        get { proposalsStore.handoffPlans }
        set { proposalsStore.replaceHandoffPlans(newValue) }
    }
    var handoffPlansDirectory = HandoffPlanStore.directory
    var handoffPlansLoaded = false
    var handoffPlanCountdowns: [String: HandoffPlanAutoAdvanceCountdown] {
        get { handoffPlanCountdownStore.countdowns }
        set { handoffPlanCountdownStore.replace(newValue); batchReleases.projectActivityChanged() }
    }
    var handoffPlanCountdownTasks: [String: Task<Void, Never>] = [:]
    var handoffPlanCountdownDuration: TimeInterval = 5
    /// Surviving `planKey -> requesterChatID` recorded by `recoverHandoffPlansForBoot`, reconciled once `continueAfterRestart` runs.
    var pendingPlannedRestartAutoAdvancePlans: [String: String] = [:]
    /// Bounded wait for boot connections before reconciling planned-restart continuations (tests shorten this).
    var launchContinuationConnectTimeout: Duration = .seconds(60)
    /// Warnings for added trusted commands under the external boundary, by proposal id; recomputed when the proposals change.
    var settingsProposalBoundaryNotes: [String: [SettingsProposalBoundaryNote]] {
        get { proposalsStore.settingsProposalBoundaryNotes }
        set { proposalsStore.replaceSettingsProposalBoundaryNotes(newValue) }
    }
    /// The helper and resources the review plans with: the bundled ones, as both adapters use; tests inject fixtures.
    var proposalBoundaryHelper: () -> Result<ExternalSandboxHelper, ExternalSandboxHelper.Failure> = { ExternalSandboxHelper.bundled() }
    var proposalBoundaryResources = Bundle.main.resourceURL
    /// The queued message being edited in place, at most one at a time.
    @Published var queueEdit: QueueEditSession?
    @Published var notificationStatus = L10n.text("Уведомления не включены", "Notifications are off")
    /// macOS allows the app's notifications; the Overview page offers to enable them otherwise.
    @Published var notificationsAllowed = false
    var loadedThreads: Set<String> = []
    private var selectionGeneration = UUID() {
        didSet { syncHistoryState() }
    }
    private var booted = false
    /// Background task connecting launch-time agents in parallel after the window is shown.
    var launchConnectTask: Task<Void, Never>?
    var isLaunchConnecting: Bool { launchConnectTask != nil }
    let store: AppStore
    /// Every capability use and permission decision (roles plan, Phase 0); writes never block a decision.
    let capabilityLedger: CapabilityLedger
    /// Local UI interaction and UX friction ledger (30-day auto-rotation); writes never block UI.
    let uiActionLedger: UIActionLedger
    var uiActionState = UIActionTrackerState()
    /// Failures the app noticed in its own work, with their ledger.
    let autonomyIntake: AutonomyIncidentIntake
    /// `agents` comes from `AgentIntegrationFactory.registrations` (the convenience initializer there builds it).
    init(agents: [AgentRegistration], store: AppStore, capabilityLedger: CapabilityLedger, autonomyLedger: AutonomyLedger? = nil,
         uiActionLedger: UIActionLedger? = nil,
         summaryResources: URL?, summaryHome: URL, jobStore: JobStore, hostResourceProvider: any HostResourceProvider = WorkspaceModel.defaultHostResourceProvider()) {
        self.jobStore = jobStore
        self.hostResourceProvider = hostResourceProvider
        self.hostResources = .defaults(for: hostResourceProvider.hardwareProfile())
        self.attentionStore = AttentionStore(file: jobStore.file.deletingLastPathComponent().appendingPathComponent("attention.json"))
        self.pullRequests = PullRequestStore(file: jobStore.file.deletingLastPathComponent().appendingPathComponent(PullRequestWatchStore.fileName))
        self.chatSearchIndex = ChatSearchIndex(file: jobStore.file.deletingLastPathComponent().appendingPathComponent(ChatSearchIndex.fileName))
        var ids: [AgentConnectionID] = [], slots: [AgentConnectionID: AgentConnectionSlot] = [:]
        for registration in agents where slots[registration.connection] == nil {
            ids.append(registration.connection); slots[registration.connection] = AgentConnectionSlot(registration)
        }
        self.agentIDs = ids; self.slots = slots
        self.agentStates = Dictionary(uniqueKeysWithValues: ids.map { id in
            var state = AgentConnectionState()
            state.installed = slots[id]?.profile.installation?.isInstalled() ?? true
            return (id, state)
        })
        self.store = store
        self.capabilityLedger = capabilityLedger
        self.uiActionLedger = uiActionLedger ?? UIActionLedger(file: jobStore.file.deletingLastPathComponent().appendingPathComponent(UIActionLedger.fileName))
        // Beside the job store like the files above, so a model with its own test folder never writes to the app's data.
        self.autonomyIntake = AutonomyIncidentIntake(
            ledger: autonomyLedger ?? AutonomyLedger(file: jobStore.file.deletingLastPathComponent().appendingPathComponent(AutonomyLedger.fileName)))
        self.autonomyWatchdog = AutonomyWatchdogRuntime(dataFolder: jobStore.file.deletingLastPathComponent())
        self.summaryResources = summaryResources; self.summaryHome = summaryHome
        autonomyIntake.attach(to: self)
        composer.onChange = { [weak self] text in self?.storeDraft(text) }
        syncHistoryState()
        if Perf.enabled { publicationSignposts = observePublications { Perf.event("model.publish", $0) } }
    }

    private func syncHistoryState() {
        let key = currentRunKey
        let isRunning = runs[key]?.running == true
        let since = isRunning ? runs[key]?.turnID.flatMap { turnStarts[key + ":" + $0] } : nil
        historyState.sync(
            projectID: projectID,
            chatID: chatID,
            runKey: key,
            loadingChat: loadingChat,
            busy: isRunning,
            workingSince: since,
            unreadCompletionID: selectedChat?.unreadCompletionID,
            workingDirectory: selectedWorkingDirectory,
            projectName: selectedProject?.name ?? "",
            chatIsArchived: selectedChatIsArchived
        )
    }
    /// `model.publish` signpost subscriptions, only with `PerfSignposts` on.
    private var publicationSignposts: [AnyCancellable] = []

    // Read the published IDs once: inside the predicate the @Published getter ran for every chat on every render.
    var selectedProject: Project? { guard let id = projectID else { return nil }; return project(id) }
    var selectedChat: Chat? { guard let id = chatID else { return nil }; return chat(id) }
    var chats: [Chat] { projectID.map { state.orderedChats(projectID: $0, archived: false) } ?? [] }
    var currentAction: PendingAction? { pending.first { $0.threadID == chatID } }
    var currentUsage: UsageSnapshot? { chatID.flatMap { usage[$0] } }
    var canSend: Bool { selectedChat?.isScheduledRecord != true && (chatID.map { chatIsAvailable($0) } ?? isRegistered(currentAgent)) && canSendToSelectedArchive && !isChangingChat(currentRunKey) && currentAgentConnected && currentAgentAuthenticated && roleRefusal.isEmpty && selectedProject != nil && !sending && !creatingWorktree && !loadingChat && composer.hasMessage }
    /// Sending to an archived chat restores it first, so it needs what Restore needs. An archived coordinator is never restored by a message.
    /// A wakeup log takes the message in the archive.
    private var canSendToSelectedArchive: Bool {
        guard let chat = selectedChat, !chat.takesMessages else { return true }
        return !chat.isCoordinator && canExplicitlyDeleteChat(chat.id)
    }
    /// True when the open chat has a started session and is idle enough to compact its context.
    var canCompactCurrentChat: Bool {
        guard let thread = chatID else { return false }
        return !loadingChat && canCompactChat(thread)
    }
    /// Chats whose compaction request is on its way; set before the first suspension, so a second request is refused.
    private var compactingChats: Set<String> = []
    /// True when the chat, open or not, has a started session and is idle enough to compact its context.
    func canCompactChat(_ thread: String) -> Bool {
        guard let chat = chat(thread), chat.nativeSession != nil, project(chat.projectID) != nil else { return false }
        return !compactingChats.contains(thread) && !isBusy(threadID: thread) && !isSending(threadID: thread)
            && !chat.hasNoEngineSession && chatIsAvailable(thread) && chat.takesMessages
            && !isChangingChat(thread) && chatConnected(thread) && chatAuthenticated(thread) && !shuttingDown
            && !queuedMessages.contains(where: { $0.threadID == thread }) && !pending.contains(where: { $0.threadID == thread })
            && roleRefusal(for: chat).isEmpty
    }
    private func supportsRPCCompaction(_ thread: String) -> Bool {
        guard let connection = connectionOfChat(thread) else { return false }
        return agentState(connection).descriptor?.capabilities.contains(.contextCompaction) == true
    }
    var supportedEfforts: [String] {
        models.first { $0.id == currentModel }?.efforts ?? []
    }

    private var photoCleanupTask: Task<Void, Never>?
    private func cleanTemporaryPhotos() {
        guard photoCleanupTask != nil else { return }
        // Queued messages (a phone's among them) may still point at their photos.
        let active = Set(runs.filter { $0.value.running || $0.value.sending }.map(\.key))
            .union(pending.map(\.threadID)).union(queuedMessages.map(\.threadID))
        let inboxes = Set(state.chats.filter { active.contains($0.id) }.map { RemoteAttachmentInbox.folder(project: $0.projectID, chat: $0.id).path })
        let photosRoot = Locations.root.appendingPathComponent("mobile-photos")
        Task.detached(priority: .utility) { [weak self] in
            do { try RemoteAttachmentInbox.sweep(active: inboxes) }
            catch {
                AppLog.remote.error("Remote inbox cleanup failed")
                AutonomyDiagnostics.shared.emit(category: "remote", severity: .warning, code: "inbox-cleanup-failed")
            }
            do { try MobilePhotoRetention.sweep(root: photosRoot, activeChats: active) }
            catch {
                let message = error.localizedDescription
                await MainActor.run {
                    self?.error = L10n.text("Не удалось очистить временные фотографии: ", "Could not clean up temporary photos: ") + message
                }
            }
        }
    }

    nonisolated private static func sweepOrphanedPlanReviews(root: URL = Locations.root, olderThan: TimeInterval = 24 * 3600, now: Date = Date()) -> Int {
        let manager = FileManager.default
        guard let entries = try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        let prefix = "plan-review-"
        var removed = 0
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(prefix),
                  UUID(uuidString: String(name.dropFirst(prefix.count))) != nil,
                  let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isSymbolicLink != true, values.isDirectory == true,
                  let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) >= olderThan else { continue }
            if (try? manager.removeItem(at: entry)) != nil { removed += 1 }
        }
        return removed
    }
    func boot() async {
        guard !booted else { return }; booted = true
        markWatchdogStart()
        // Each step's duration is logged so a slow launch names the step that held it up.
        let clock = ContinuousClock(); var mark = clock.now
        func step(_ name: String) {
            let elapsed = mark.duration(to: clock.now); mark = clock.now
            AppLog.lifecycle.notice("Boot step: \(name, privacy: .public) took \(Int(elapsed / .milliseconds(1)), privacy: .public) ms")
        }
        defer { isBootstrapping = false; step("rest") }
        do {
            state = try await store.load()
            usage = try await store.loadUsage()
            projectID = state.visibleProjects.first?.id
        } catch {
            storeLoadFailed = true
            self.error = error.localizedDescription
            return
        }
        coordinator.restoreDraft()
        if let backup = await store.consumeDowngradeBackup() {
            AppLog.lifecycle.notice("Saved state has values of a newer build; the original is kept in \(backup.path, privacy: .public)")
            notices.append(AppNotice(threadID: "", title: L10n.text("Часть данных сброшена: их сохранила более новая версия", "Some data was reset: a newer version saved it"),
                                      detail: L10n.text("Копия исходных данных: \(backup.lastPathComponent) в папке данных Switchboard.",
                                                        "Copy of the original data: \(backup.lastPathComponent) in the Switchboard data folder.")))
        }
        // Without projects the window starts in Chats, which offers to add one.
        if projectID != nil { openAttention() }
        if state.migrateRoles() { persist() }
        if state.migrateAccessPresets() { persist() }
        if state.applyCodexSolDefault() { persist() }
        if state.applyCodexSol62Default() { persist() }
        if state.applyClaudeOpus56Default() { persist() }
        if state.applyAutoArchive20MinDefault() { persist() }
        bootHostResources()
        normalizeInterruptedCrossReviewsOnLaunch()
        await bootNormalizeInterruptedCodingWorkers()
        archiveOlderCoordinators()
        markMissingWorktreesOnLaunch()
        mailBrokerReadyTask = Task { [weak self] in
            guard let self else { return }
            await MailBroker.shared.configure(account: self.state.mailAccount)
            await MailBroker.shared.setWriteApprover { [weak self] request in
                guard let self else { return false }
                return await self.approveMailWrite(request)
            }
        }
        // Sign the cookie-import consent files off-main once, when the signing key is first created (audit H2).
        chromePolicyReadyTask = Task(priority: .utility) {
            do {
                let signed = try await ChromeSessionImportPolicy.adoptExistingPoliciesAsync()
                if !signed.isEmpty { AppLog.browser.notice("Signed \(signed.count, privacy: .public) existing cookie-import permission files") }
            } catch { AppLog.browser.error("Could not sign cookie-import permission files: \(error.localizedDescription, privacy: .public)") }
        }
        Task { [capabilityLedger] in try? await capabilityLedger.sweep() }
        Task { [uiActionLedger] in try? await uiActionLedger.sweep() }
        autonomyIntake.start()
        refreshProjectFolderCache()
        if Bundle.main.bundleURL.pathExtension == "app" {
            NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshProjectFolderCache() }
            }
        }
        watchSettingsProposals()
        let isAppBundle = Bundle.main.bundleURL.pathExtension == "app"
        handoffReadyTask = Task { @MainActor [weak self] in
            guard let self else { return [] }
            let continuations = self.recoverHandoffPlansForBoot()
            self.reconcileCoordinatorDigests()
            if isAppBundle {
                Task { await self.sweepExpiredHandoffPlans() }
            }
            return continuations
        }
        if isAppBundle {
            userActivityClock.start()
            startChatArchiveWatcher()
            startAutoArchiveControlWatcher()
            startColdOffloadControlWatcher()
            startBatchPoolWatcher()
            startChatControlWatcher()
            startAccountLimitsSharing()
            verificationObserver.start(model: self)
            browserAssist.start(model: self)
            overviewActions.recoverAfterRestart()
            projectOverviews.start(model: self)
            autonomyBacklogGrooming.start(model: self)
            backlogStore.start(model: self)
            autonomyBacklogExecutor.start()
            batchReleases.start()
            assistantEngine.start()
            monitorAssistantRedos()
            autonomySelfCheck.start()
            startSQLiteBackups()
            startColdSessionReconcile()
        }
        startWatchdogFollowUp()
        photoCleanupTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.cleanTemporaryPhotos()
                do { try await Task.sleep(for: .seconds(300)) } catch { return }
            }
        }
        step("state"); startBrowserActivityMonitor()
        if isAppBundle {
            orphanProcesses.start()
            startHostHealthWatcher()
            startHostResourcesWatcher()
            let activeBrowserSessions = Set(state.chats.filter { !$0.isArchived }.compactMap { $0.nativeSession.map(BrowserProfileStore.key) })
            Task.detached(priority: .utility) {
                let dropped = DroppedFiles.sweep()
                let workers = ExternalSandboxLocations.sweepOrphanedWorkers()
                let reviews = Self.sweepOrphanedPlanReviews()
                let browser = BrowserProfileStore().sweep(activeSessionKeys: activeBrowserSessions)
                if dropped + workers + reviews + browser.totalActions > 0 {
                    AppLog.lifecycle.notice("Disk hygiene sweep removed \(dropped, privacy: .public) dropped-files, \(workers, privacy: .public) stale sandbox workers, \(reviews, privacy: .public) orphaned plan-review folders, \(browser.prunedEnvironments, privacy: .public) browser environments, \(browser.prunedCaches, privacy: .public) browser caches, trimmed \(browser.trimmedProfiles, privacy: .public) profiles, legacyCaches=\(browser.removedLegacyCaches, privacy: .public)")
                }
            }
        }
        await startEventLoops()
        restoreUnreadNoticesOnLaunch()
        Task { @MainActor [weak self] in
            await self?.restoreSummaryQueue()
        }
        attentionReadyTask = Task { @MainActor [weak self] in
            await self?.loadAttention()
        }
        pullRequestsReadyTask = Task { @MainActor [weak self] in
            await self?.startPullRequests()
        }
        installationsReadyTask = Task { @MainActor [weak self] in
            self?.refreshInstallations()
        }
        schedulerReadyTask = Task { @MainActor [weak self] in
            await self?.startScheduler()
        }
        startActivityCleanup()
        if isAppBundle {
            startAutoArchiveClock()
            resumeTurnChecks()
            remoteReadyTask = Task { @MainActor [weak self] in
                guard let self, !Task.isCancelled else { return }
                // Starts in the background: a slow Tailscale must not hold back the phone.
                self.directRemote.restoreOnLaunch(model: self)
                await self.mobileRemote.restoreOnLaunch(model: self)
            }
            if state.userChromeEnabled != false {
                Task.detached(priority: .utility) {
                    do { try await UserChromeControl.shared.startIfConfigured(resources: Bundle.main.resourceURL) }
                    catch { AppLog.lifecycle.error("Chrome coordinator did not start at launch: \(error.localizedDescription, privacy: .public)") }
                }
            }
        }
        startLimitResumeClock()
        if isAppBundle {
            Task { [weak self] in
                let settings = await UNUserNotificationCenter.current().notificationSettings()
                guard let self else { return }
                self.notificationsAllowed = settings.authorizationStatus == .authorized
                self.notificationStatus = settings.authorizationStatus == .authorized ? L10n.text("Уведомления включены", "Notifications are on") : L10n.text("Уведомления не включены", "Notifications are off")
            }
        }
        step("gates")
        // Wait for handoff + scheduler readiness inside launchConnectTask so boot() unblocks UI immediately.
        launchConnectTask = Task { [weak self] in
            guard let self else { return }
            let continuations = await self.ensureHandoffReady()
            await self.ensureSchedulerReady()
            let jobEngines = Set(self.jobLedger.jobs.filter(\.enabled).map(\.engine))
            let toConnect = self.launchAgentIDs(jobEngines: jobEngines, continuations: continuations)
            if toConnect.isEmpty {
                self.continueAfterRestart(continuations)
                self.continueInterruptedCodingWorkersAfterRestart()
                self.releaseQueueHeldForRestart()
                self.launchConnectTask = nil
            } else {
                await self.awaitBootConnectionsAndContinue(toConnect: toConnect, continuations: continuations)
            }
            if !self.shuttingDown { self.planQueue.start() }
        }
    }
    func awaitBootConnectionsAndContinue(
        toConnect: [AgentConnectionID],
        continuations: [String],
        connectAction: (@MainActor (AgentConnectionID) async -> Void)? = nil
    ) async {
        defer {
            self.launchConnectTask = nil
            if !self.shuttingDown {
                self.pauseUnqueuedPlannedRestartAutoAdvancePlans()
            }
        }
        let connector = connectAction ?? { [weak self] id in await self?.bootConnect(id) }
        if continuations.isEmpty && pendingPlannedRestartAutoAdvancePlans.isEmpty {
            await withTaskGroup(of: Void.self) { group in
                for id in toConnect {
                    group.addTask { await connector(id) }
                }
            }
            guard !Task.isCancelled else { return }
            continueAfterRestart(continuations)
            continueInterruptedCodingWorkersAfterRestart()
            releaseQueueHeldForRestart()
            return
        }
        let timeout = launchContinuationConnectTimeout
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withTaskGroup(of: Void.self) { inner in
                    for id in toConnect {
                        inner.addTask { await connector(id) }
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
            }
            _ = await group.next()
            group.cancelAll()
        }
        guard !Task.isCancelled else { return }
        continueAfterRestart(continuations)
        continueInterruptedCodingWorkersAfterRestart()
        releaseQueueHeldForRestart()
    }
    func connectForContinuation(_ id: AgentConnectionID) async {
        await bootConnect(id)
    }
    func isChatBusy(_ id: String) -> Bool {
        let run = runs[id]
        return (run?.running ?? false) || (run?.sending ?? false)
    }
    var busyChatIDs: [String] {
        runs.compactMap { id, run in (run.running || run.sending) ? id : nil }
    }
    private func bootConnect(_ id: AgentConnectionID) async {
        let started = ContinuousClock.now
        await connect(id)
        let elapsed = started.duration(to: .now)
        AppLog.lifecycle.notice("Boot connect: \(self.agentName(id), privacy: .public) took \(Int(elapsed / .milliseconds(1)), privacy: .public) ms")
    }
    /// Agents to connect automatically at launch: launch-default ones, plus non-launch agents needed by the
    /// default selection, enabled scheduled jobs, active (non-archived) chats, or pending restart continuations.
    func launchAgentIDs(jobEngines: Set<JobEngine>, continuations: [String]) -> [AgentConnectionID] {
        let pendingConnections = Set(continuations.compactMap { chat($0)?.nativeSession?.connection })
            .union(queuedMessages.filter { $0.heldForRestart == true }.compactMap { chat($0.threadID)?.nativeSession?.connection })
        return agentIDs.filter { id in
            if traits(id).contains(.connectsAtLaunch) { return true }
            return state.defaultConnection == id
                || profile(id).map { jobEngines.contains($0.engine) } == true
                || state.chats.contains(where: { !$0.isArchived && $0.nativeSession?.connection == id })
                || pendingConnections.contains(id)
        }
    }
    /// One event loop per registered connection; every event names the connection it came from.
    func startEventLoops() async {
        let sessions = state.chats.compactMap(\.nativeSession)
        for id in agentIDs {
            guard let slot = slots[id], slot.eventTask == nil else { continue }
            await slot.client.observeEvents(sessions: sessions.filter { $0.connection == id })
            slot.eventTask = Task { [weak self, client = slot.client] in
                for await event in client.events { await self?.receive(event, from: id) }
            }
        }
    }
    func selectBrowserEnabled(_ enabled: Bool) { state.browserEnabled = enabled; persist() }
    /// Applied by reconnecting Claude; while a Claude chat is busy it waits for the next reconnect.
    /// Read at every send; a changed advisor relaunches the chat's CLI on its next message.
    func selectClaudeAdvisor(_ advisor: String) {
        state.claudeAdvisor = advisor.isEmpty ? nil : advisor; persist()
    }
    /// Applied by reconnecting the connected agents that do not share one engine process (their reconnect waits only for
    /// their own chats); a shared engine picks it up at its next reconnect.
    func selectUserChromeEnabled(_ enabled: Bool) {
        state.userChromeEnabled = enabled; persist()
        Task {
            do { try await UserChromeControl.shared.setEnabled(enabled) }
            catch { self.error = error.localizedDescription }
        }
        BrowserSettingApply.shared.schedule(model: self)
        for id in agentIDs where !traits(id).contains(.sharedEngine) && agentState(id).connected { Task { await connect(id) } }
    }
    /// Connects one registered agent. A shared engine stops first and waits for the whole app to be idle;
    /// a per-chat engine waits only for its own chats and keeps their processes.
    func connect(_ id: AgentConnectionID) async {
        guard let slot = slots[id], !agentState(id).connecting else { return }
        // An agent whose CLI is missing starts no process.
        if let installation = slot.profile.installation {
            let installed = installation.isInstalled()
            if agentState(id).installed != installed { agentStates[id]?.installed = installed }
            guard installed else { return }
        }
        let traits = slot.profile.traits, shared = traits.contains(.sharedEngine)
        // A running shared engine restarts only when the whole app is idle; a first connection has nothing to stop
        // and waits only for its own chats.
        let blocked = shared && agentState(id).connected ? anyBusy
            : state.chats.contains { $0.nativeSession?.connection == id && isChatBusy($0.id) }
        guard !blocked else { pendingConnectIDs.insert(id); return }
        pendingConnectIDs.remove(id)
        if let old = agentState(id).versionIssue, error == old { error = nil }
        agentStates[id]?.versionIssue = nil
        agentStates[id]?.connecting = true; agentStates[id]?.connected = false
        clearLimits(id)
        // The first connect after a start keeps what the app knew about the account.
        if !coordinatorAutomation.connectedOnce.insert(id).inserted { forgetCoordinatorQuota(id) }
        defer { agentStates[id]?.connecting = false; publishAccountLimitsSnapshot() }
        slot.historyBackfillTask?.cancel()
        if shared { await slot.client.stop() } else { agentStates[id]?.authenticated = false }
        resetAgentState(id)
        do {
            let descriptor = try await slot.client.start(.init(home: slot.registration.home, resources: Bundle.main.resourceURL,
                browserEnabled: state.browserEnabled == true, userChromeEnabled: state.userChromeEnabled != false))
            agentStates[id]?.descriptor = descriptor
            agentStates[id]?.connected = true
            if descriptor.capabilities.contains(.workflowRegistration), summaryResources != nil {
                do {
                    try prepareSummarySkills()
                    try await slot.client.registerWorkflows(at: summarySkillsDirectory)
                } catch { self.error = L10n.text("Не удалось подключить навыки рутин: ", "Could not load routine skills: ") + error.localizedDescription }
            }
            if shared { clearConnectionError() }
            await refreshAccount(id)
            planQueue.reconcile()
            // Reading every history takes seconds with many long chats; it must not hold up launch or compete with initial opens.
            let chats = state.chats.filter { $0.nativeSession?.connection == id }
            let delay = backfillLaunchDelay
            slot.historyBackfillTask = Task { [weak self] in
                if delay > .zero {
                    do { try await Task.sleep(for: delay) } catch { return }
                }
                await self?.backfillHistory(chats)
            }
        } catch {
            if let failure = error as? AgentOperationFailure, case .unverifiedEngineVersion = failure.rejection {
                agentStates[id]?.versionIssue = failure.localizedDescription
                agentStates[id]?.authenticated = false
                agentStates[id]?.models = []
            }
            agentStates[id]?.connected = false; self.error = error.localizedDescription
        }
    }
    /// Starts the connects that a running turn held back; one that is still held back waits for the next turn's end.
    private func retryPendingConnectsIfIdle() {
        guard !shuttingDown else { return }
        for id in pendingConnectIDs { Task { await connect(id) } }
    }
    /// Reconnects every connection whose single engine process reads app settings (the browser) only at start.
    /// One that connects on first use and is not connected yet starts nothing.
    func reconnectSharedEngines() async {
        for id in agentIDs where traits(id).contains(.sharedEngine) && (traits(id).contains(.connectsAtLaunch) || agentState(id).connected) {
            await connect(id)
        }
    }
    func refreshAccount(_ id: AgentConnectionID) async {
        guard let slot = slots[id] else { return }
        defer { republishChatDirectoryProviders(); publishAccountLimitsSnapshot() }
        let shared = slot.profile.traits.contains(.sharedEngine)
        do {
            let result = try await slot.client.account()
            if shared { clearConnectionError() }
            agentStates[id]?.authenticated = result.authenticated
            agentStates[id]?.canSignOut = result.canSignOut
            agentStates[id]?.accountLabel = slot.profile.accountLabel(result)
        } catch let failure as AgentOperationFailure where shared && failure.rejection == .staleContext {
            // An account event superseded this metadata request. Never publish its obsolete result.
            return
        } catch {
            // A per-chat engine that cannot confirm the account is treated as signed out; a shared engine keeps its state.
            if !shared { agentStates[id]?.authenticated = false }
            self.error = error.localizedDescription
            if shared { return }
        }
        if agentState(id).authenticated {
            if !slot.profile.traits.contains(.catalogModels) { await refreshModels(id) }
            // Limits spawn a CLI or network probe; never hold up connect or boot for them.
            Task { [weak self] in await self?.refreshLimits(id) }
            startSummaryQueue()
            if agentState(id).connected { wakeQueuedChats(for: id) }
        } else { clearLimits(id) }
    }
    // A successful server response makes an earlier transport warning obsolete.
    // Keep unrelated errors (for example, persistence failures) visible.
    private func clearConnectionError() {
        guard let error else { return }
        var transportErrors = [
            L10n.text("Движок недоступен. Подключись заново.", "The engine is unavailable. Reconnect."),
            L10n.text("Соединение закрыто", "Connection closed")
        ]
        for id in agentIDs where traits(id).contains(.sharedEngine) {
            let name = agentName(id)
            transportErrors += [
                L10n.text("\(name) не подключён", "\(name) is not connected"),
                L10n.text("Соединение с \(name) закрыто", "The connection to \(name) is closed"),
                Self.disconnectedNotice(name)
            ]
        }
        if transportErrors.contains(error) { self.error = nil }
    }
    static func disconnectedNotice(_ name: String) -> String {
        L10n.text("\(name) отключился. Подключись заново; отправка не будет повторена автоматически.",
                  "\(name) disconnected. Reconnect; the message will not be sent again automatically.")
    }
    /// Starts the agent's own sign-in: a browser page, or a terminal in the app's profile for a CLI sign-in.
    /// An agent that runs the sign-in itself (an ACP agent's `authenticate`) answers only when it is done; meanwhile the
    /// account shows that it waits for the browser.
    func login(_ id: AgentConnectionID) async {
        guard let slot = slots[id], !agentState(id).signingIn else { return }
        if !agentState(id).connected { await connect(id) }
        agentStates[id]?.signingIn = true
        defer { agentStates[id]?.signingIn = false }
        do {
            switch try await slot.client.integration.authenticate(.beginSignIn).value() {
            case .openURL(let url):
                NSWorkspace.shared.open(url)
                agentStates[id]?.accountLabel = L10n.text("Заверши вход в браузере", "Finish signing in in your browser")
            case .openLocalSignIn(let url):
                guard NSWorkspace.shared.open(url) else { throw ConversationIdentity.unavailable }
            case .complete:
                await refreshAccount(id)
            case .externalCLIRequired:
                throw ConversationIdentity.unavailable
            }
        } catch { self.error = error.localizedDescription }
    }
    func logout(_ id: AgentConnectionID) async {
        guard !anyBusy, let client = client(id) else { return }
        do { try await client.signOut(); agentStates[id]?.authenticated = false; clearLimits(id); forgetCoordinatorQuota(id); await refreshAccount(id) }
        catch { self.error = error.localizedDescription }
    }
    /// The connection whose new chats use `SavedState.model`: the first registered one without a model catalog. Another
    /// agent with listed models needs a default setting of its own before it shares this one.
    func ownsDefaultModelSetting(_ id: AgentConnectionID) -> Bool { agentIDs.first { !traits($0).contains(.catalogModels) } == id }
    /// Lists the engine's models; the default model setting follows the engine's default when it is no longer listed.
    func refreshModels(_ id: AgentConnectionID) async {
        guard let client = client(id) else { return }
        defer { republishChatDirectoryProviders() }
        do {
            let models = try await client.models()
            if agentState(id).models != models { agentStates[id]?.models = models }
            if ownsDefaultModelSetting(id) {
                state.model = CodexModelDefaults.resolve(state.model, available: models)
            }
            // A session-models agent's default that its sessions no longer offer falls back to the agent's own default.
            let configured = defaultModelSetting(id)
            if traits(id).contains(.sessionModels), !models.isEmpty, !configured.isEmpty, !models.contains(where: { $0.id == configured }) {
                setDefaultModelSetting("", agent: id)
            }
            persist()
        } catch let failure as AgentOperationFailure where failure.rejection == .staleContext {
            return
        } catch let failure as AgentOperationFailure where failure.rejection == .unsupported(.modelDiscovery) && traits(id).contains(.sessionModels) {
            // No session has reported models yet; the first one does (`.configOptions`).
            agentStates[id]?.models = []
        } catch { self.error = error.localizedDescription }
    }
    func selectModel(_ model: String) {
        guard !isChangingChat(currentRunKey) else { return }
        if let index = chatID.flatMap(chatIndex) {
            setModel(model, chatAt: index)
        } else {
            // A new chat's pick holds for the project's next chat only; its effort follows the defaults again.
            pickNewChatModel { $0.model = model; $0.effort = nil }
        }
    }
    /// `quiet`: the engine reported new limits (Codex does after each model response, mid-turn). It shows no "Checking limits"
    /// state and writes the result in one change, so each report publishes the model once instead of three or four times;
    /// it waits for any refresh in flight. A user refresh supersedes a quiet one.
    func refreshLimits(_ id: AgentConnectionID, quiet: Bool = false) async {
        guard let slot = slots[id], agentState(id).connected, agentState(id).authenticated, !agentState(id).refreshingLimits,
              !quiet || slot.limitsRequestID == nil else { return }
        let requestID = UUID()
        slot.limitsRequestID = requestID
        if !quiet {
            agentStates[id]?.refreshingLimits = true
            agentStates[id]?.limitsError = nil
        }
        defer {
            if slot.limitsRequestID == requestID {
                slot.limitsRequestID = nil
                if !quiet { agentStates[id]?.refreshingLimits = false }
                publishAccountLimitsSnapshot()
            }
        }
        /// One publication for the whole result.
        func apply(limits: AccountLimits?, error: String?) {
            guard var next = agentStates[id] else { return }
            next.limits = limits; next.limitsError = error
            agentStates[id] = next
        }
        do {
            let result = try await slot.client.limits()
            guard slot.limitsRequestID == requestID, agentState(id).authenticated, agentState(id).connected else { return }
            apply(limits: result, error: nil)
            noteCoordinatorLimits(result, for: id)
            reconcileCoordinatorDigests()
            planQueue.reconcile()
            reconcileAutonomyBacklogGrooming()
            autonomyBacklogExecutor.scheduleLimitsReconcile()
        } catch let failure as AgentOperationFailure where failure.rejection == .staleContext {
            return
        } catch let failure as AgentOperationFailure where failure.rejection == .unsupported(.accountLimits) && slot.profile.noLimitsNotice != nil {
            guard slot.limitsRequestID == requestID else { return }
            apply(limits: nil, error: slot.profile.noLimitsNotice?())
        } catch {
            guard slot.limitsRequestID == requestID else { return }
            let message = agentState(id).limits == nil
                ? L10n.text("Не удалось получить лимиты. Попробуй обновить ещё раз.", "Could not fetch limits. Try refreshing again.")
                : L10n.text("Не удалось обновить лимиты. Показаны последние полученные данные.", "Could not refresh limits. Showing the last available data.")
            if agentState(id).limitsError != message { agentStates[id]?.limitsError = message }
        }
    }
    private func clearLimits(_ id: AgentConnectionID) {
        slots[id]?.limitsRequestID = nil
        agentStates[id]?.refreshingLimits = false
        agentStates[id]?.limits = nil
        agentStates[id]?.limitsError = nil
        publishAccountLimitsSnapshot()
    }
    /// Cached folder-existence results so `SidebarSnapshot` does not run synchronous `FileManager.fileExists`
    /// for every project on every `@Published` write. Refreshed off `@MainActor` at boot and on app activation.
    var projectFolderCache: [String: (missing: Bool, checkedAt: ContinuousClock.Instant)] = [:] {
        didSet { sidebarInputsRevision &+= 1 }
    }
    var projectFolderRefreshScheduledAt: ContinuousClock.Instant?
    static let projectFolderCacheTTL: Duration = .seconds(10)

    func newChat() {
        clearSelectedChat()
        showingArchive = false; showingJobs = false; showingAttention = false
        composerFocusRequest = UUID()
    }
    /// The selected chat was archived or deleted. Overview keeps its page, or goes back to it from that chat.
    func leaveRemovedChat() {
        guard mode == .overview else { newChat(); return }
        clearSelectedChat()
        if !showingPage { openAttention(keepingProject: true) }
    }
    private func clearSelectedChat() {
        openChatHistoryTask?.cancel(); openChatHistoryTask = nil
        if let previous = chatID, !loadingChat, !items.isEmpty {
            let completeness: AgentTranscriptSnapshot.Completeness? = syncedHistoryRevisions[previous] == historyEventRevisions[previous, default: 0] ? .complete : nil
            rememberOpenTranscript(chatID: previous, items: items, notice: localHistoryNotice, completeness: completeness)
        }
        selectionGeneration = UUID(); chatID = nil; items = []; localHistoryNotice = nil
        composer.text = projectID.flatMap { newChatDrafts[$0] } ?? ""
        loadingChat = false
    }
    /// A document preview fills the window; the sidebar hides until it collapses.
    @Published var documentExpanded = false
    /// Files dropped anywhere on the chat go into the draft as paths, then the editor takes focus.
    /// Temporary files (a screenshot thumbnail's) are copied first, because their source deletes them after the drop.
    /// Returns keyboard focus to the composer, e.g. after a drag that ended without a drop.
    func focusComposer() { composerFocusRequest = UUID() }
    func addDroppedFiles(_ urls: [URL]) {
        let updated = DroppedFiles.appending(DroppedFiles.preserving(urls, in: DroppedFiles.directory), to: composer.text)
        guard updated != composer.text else { return }
        composer.text = updated
        composerFocusRequest = UUID()
    }
    /// Replaces a chat's draft through `change`, whether or not the chat is open; nothing is sent.
    func updateDraft(chatID id: String?, _ change: (String) -> String) {
        guard let id, id != chatID else {
            composer.text = change(composer.text); return
        }
        setChatDraft(change(chatDrafts[id] ?? ""), for: id)
    }
    func draft(chatID id: String?) -> String {
        guard let id, id != chatID else { return composer.text }
        return chatDrafts[id] ?? ""
    }
    func openChat(_ chat: Chat, freshSession: Bool = false) async {
        guard !isChangingChat(chat.id), hasChat(chat.id) else { return }
        if chat.isCoordinator, !isArchived(chat.id) { openCoordinator(); return }
        Perf.begin("chat.open", id: chat.id); let perfLoad = Perf.span("chat.load", id: chat.id); defer { perfLoad.end() }
        openChatHistoryTask?.cancel(); openChatHistoryTask = nil
        if let previous = chatID, previous != chat.id, !loadingChat, !items.isEmpty {
            let prevCompleteness: AgentTranscriptSnapshot.Completeness? = syncedHistoryRevisions[previous] == historyEventRevisions[previous, default: 0] ? .complete : nil
            rememberOpenTranscript(chatID: previous, items: items, notice: localHistoryNotice, completeness: prevCompleteness)
        }
        transcript.cancelPending()
        showingArchive = isArchived(chat.id)
        archiveViewingChat = showingArchive
        showingJobs = false; showingAttention = false; projectID = chat.projectID; chatID = chat.id; composerFocusRequest = nil
        composer.text = chatDrafts[chat.id] ?? ""
        let generation = UUID(); selectionGeneration = generation
        defer { if selectionGeneration == generation { loadingChat = false } }
        var savedCompleteness: AgentTranscriptSnapshot.Completeness?
        if !freshSession, let warm = recentOpenTranscripts[chat.id] {
            loadingChat = false
            items = warm.items
            localHistoryNotice = warm.notice
            savedCompleteness = warm.completeness
        } else {
            loadingChat = true; items = []; localHistoryNotice = nil
        }
        if !chat.isScheduledRecord, let connection = chat.nativeSession?.connection,
           !traits(connection).contains(.connectsAtLaunch), isRegistered(connection),
           agentState(connection).installed, !agentState(connection).connected, !agentState(connection).connecting {
            Task { await connect(connection) }
        }
        if freshSession { return }
        if recentOpenTranscripts[chat.id] == nil {
            do {
                let saved = try await store.loadTranscript(conversationID: chat.id)
                let sent = await coordinatorSent(chat.id), digests = await coordinatorDigests(chat)
                guard selectionGeneration == generation else { return }
                var loadedItems = saved.map(LocalHistory.items) ?? []
                LocalHistory.applyOrigin(to: &loadedItems, records: sent)
                AnchoredCoordinatorDigest.carry(from: digests, into: &loadedItems)
                items = loadedItems
                localHistoryNotice = LocalHistory.notice(saved)
                savedCompleteness = saved?.completeness
                if saved != nil {
                    loadingChat = false
                    rememberOpenTranscript(chatID: chat.id, items: loadedItems, notice: localHistoryNotice, completeness: savedCompleteness)
                }
            } catch {
                if selectionGeneration == generation { self.error = error.localizedDescription }
            }
        }
        guard selectionGeneration == generation else { return }
        // Without an engine session local history is the complete source.
        if chat.hasNoEngineSession { localHistoryNotice = nil; return }
        let eventRevision = historyEventRevisions[chat.id, default: 0]
        if !isBusy(threadID: chat.id), runs[chat.id]?.sending != true, chatConnected(chat.id),
           savedCompleteness == .complete, syncedHistoryRevisions[chat.id] == eventRevision {
            localHistoryNotice = nil
            return
        }
        let refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let capturedAt = Date()
                let session = try self.sessionForChat(chat.id)
                let history = try await self.clientForChat(chat.id).history(session)
                guard !Task.isCancelled, self.selectionGeneration == generation else { return }
                // Engine histories have no plans; the stored transcript shown so far keeps each turn's latest one.
                let planned = AnchoredCoordinatorDigest.carry(from: await self.coordinatorDigests(chat), into: AgentPlan.carry(from: self.items, into: history))
                let timings = try await self.store.loadTimings(threadID: chat.id)
                let sent = await self.coordinatorSent(chat.id)
                guard !Task.isCancelled, self.selectionGeneration == generation else { return }
                let attributed = LocalHistory.applyOrigin(to: planned, records: sent, previous: self.items)
                let timestamped = LocalHistory.applyTimestamps(to: attributed, previous: self.items, timings: timings)
                let turns = Self.keepingAppItems(of: chat, from: self.items, in: timestamped)
                guard self.historyEventRevisions[chat.id, default: 0] == eventRevision else { return }
                let speaker = self.agentName(session.connection)
                var loaded = turns.flatMap { turn in
                    var entries = turn.items
                    for index in entries.indices { entries[index].turnID = turn.id }
                    LocalHistory.applyAgentName(to: &entries, agent: session.connection.agent, name: speaker)
                    ResponseTiming.apply(turn.timing(fallback: timings[turn.id ?? ""]), to: &entries)
                    return entries
                }
                // Codex history has no compaction sizes; the stored transcript shown so far has them.
                ContextCompaction.carry(from: self.items, into: &loaded)
                if loaded != self.items { self.items = loaded }
                let conversation = ConversationID(chat.id)
                let snapshot = try await Task.detached(priority: .utility) {
                    try LocalHistory.snapshot(conversation: conversation, source: session, turns: turns, timings: timings, capturedAt: capturedAt)
                }.value
                guard !Task.isCancelled, self.selectionGeneration == generation else { return }
                try await self.store.saveTranscript(snapshot)
                guard !Task.isCancelled, self.selectionGeneration == generation else { return }
                let notice = snapshot.completeness == .complete ? nil : LocalHistory.notice(snapshot)
                self.localHistoryNotice = notice
                self.rememberOpenTranscript(chatID: chat.id, items: self.items, notice: notice, completeness: snapshot.completeness)
                if snapshot.completeness == .complete { self.syncedHistoryRevisions[chat.id] = eventRevision }
                if let completion = self.chat(chat.id)?.unreadCompletionID,
                   let turn = turns.first(where: { "turn:" + chat.id + ":" + ($0.id ?? "") == completion }) {
                    self.unreadResponseItems[chat.id] = turn.items.last(where: { $0.kind == "assistant" })?.id
                }
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled, self.selectionGeneration == generation { self.error = error.localizedDescription }
            }
        }
        openChatHistoryTask = refreshTask
        await refreshTask.value
        if selectionGeneration == generation { loadingChat = false }
    }

    /// Messages the coordinator sent to the chat. A failed read costs a label at most, never the history.
    private func coordinatorSent(_ id: String) async -> [CoordinatorSentMessageRecord] {
        do { return try await store.loadCoordinatorSent(threadID: id) }
        catch {
            AppLog.delivery.error("Coordinator message records of chat \(id, privacy: .public) are unreadable: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }
    /// The engine knows neither a reply the watchdog recovered nor the log that stands before the user's first message in it.
    private static func keepingAppItems(of chat: Chat, from stored: [TranscriptItem], in turns: [AgentHistoryTurn]) -> [AgentHistoryTurn] {
        let turns = keepingRecoveredReplies(from: stored, in: turns)
        guard chat.isWakeupAudit else { return turns }
        let log = CoordinatorWakeupRouter.log(of: chat.id, in: stored)
        return log.isEmpty ? turns : [AgentHistoryTurn(id: chat.id, items: log, startedAt: nil, completedAt: nil, duration: nil, isComplete: true)] + turns
    }
    private func setTurnInFlight(_ turn: String?, chatID: String) {
        guard let index = chatIndex(chatID), state.chats[index].turnInFlightID != turn else { return }
        state.chats[index].turnInFlightID = turn
        persist()
    }

    /// Read-only backfill: never resumes sessions, dispatches work or changes the selected chat.
    /// Archived chats are skipped: reading every one at connect loaded hundreds of megabytes of agent history
    /// into memory and rewrote every stored transcript (performance audit 2026-10-31, item 3). An archived chat
    /// is refreshed when it is opened; archive summaries read the stored transcript.
    func backfillHistory(_ chats: [Chat]) async {
        for chat in chats {
            guard !Task.isCancelled else { return }
            guard !chat.hasNoEngineSession, chat.takesMessages, chatConnected(chat.id) else { continue }
            guard chatIsAvailable(chat.id), !isBusy(threadID: chat.id),
                  hasChat(chat.id), !isChangingChat(chat.id) else { continue }
            let eventRevision = historyEventRevisions[chat.id, default: 0]
            if syncedHistoryRevisions[chat.id] == eventRevision { continue }
            // Yield briefly while an interactive chat open is in progress so backfill does not contend on the agent actor.
            if loadingChat { try? await Task.sleep(for: .milliseconds(150)) }
            guard !Task.isCancelled else { return }
            do {
                let capturedAt = Date()
                let session = try sessionForChat(chat.id)
                let history = try await clientForChat(chat.id).history(session)
                guard !Task.isCancelled else { return }
                // Plans live only in the stored transcript; keep them when it is rewritten from the engine's history.
                let stored = (try? await store.loadTranscript(conversationID: chat.id)).flatMap { $0 }.map(LocalHistory.items) ?? []
                let kept = AnchoredCoordinatorDigest.carry(from: await coordinatorDigests(chat), into: AgentPlan.carry(from: stored, into: history))
                let timings = try await store.loadTimings(threadID: chat.id)
                let attributed = LocalHistory.applyOrigin(to: kept, records: await coordinatorSent(chat.id), previous: stored)
                let timestamped = LocalHistory.applyTimestamps(to: attributed, previous: stored, timings: timings)
                let turns = Self.keepingAppItems(of: chat, from: stored, in: timestamped)
                // Encoding a long transcript takes tens of milliseconds; on the main actor it made scrolling stutter.
                let conversation = ConversationID(chat.id)
                let snapshot = try await Task.detached(priority: .utility) {
                    try LocalHistory.snapshot(conversation: conversation, source: session, turns: turns, timings: timings, capturedAt: capturedAt)
                }.value
                try await store.saveTranscript(snapshot)
                if snapshot.completeness == .complete, historyEventRevisions[chat.id, default: 0] == eventRevision {
                    syncedHistoryRevisions[chat.id] = eventRevision
                }
            } catch {
                // Keep the last readable revision; opening the chat exposes any read error.
            }
        }
    }
    /// The refresh replaces the recorded transcript with the engine's history; when it is skipped (busy, scheduled record,
    /// disconnected) or fails, the turn's pending recorded items are written now instead of at the store's next interval.
    /// A refresh that saved leaves nothing pending, so a finished turn costs one blob write either way.
    private func refreshHistoryAfterTurn(_ id: String) {
        let store = store
        guard let chat = chat(id) else {
            Task { await store.flushTranscript(conversationID: id) }
            return
        }
        historyRefreshTasks[id]?.cancel()
        historyRefreshTasks[id] = Task { [weak self] in
            await self?.backfillHistory([chat])
            await store.flushTranscript(conversationID: id)
        }
    }
    func renameChat(_ id: String, title: String) async {
        guard !isChangingChat(id) else { return }
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        manuallyNamedChatIDs.insert(id)
        await cancelChatTitle(id)
        do {
            if !hasNoEngineSession(id) { try await clientForChat(id).rename(sessionForChat(id), title: title) }
            if let i = chatIndex(id) { state.chats[i].title = title; persist() }
            // A name given before the generated title arrived (which it cancels) names the worktree branch instead.
            settleWorktreeBranch(id)
        } catch { self.error = error.localizedDescription }
    }
    func canDeleteChat(_ id: String) -> Bool { canArchiveChat(id) }
    /// Archiving never stops work, so a chat with work that outlives its turn stays out of the archive.
    func canArchiveChat(_ id: String) -> Bool { canExplicitlyDeleteChat(id) && archiveBlockReason(id) == nil }
    /// The work that keeps the chat out of the archive, for the user; nil when none runs.
    func archiveBlockReason(_ id: String, language: AppLanguage = L10n.language) -> String? {
        if codingWorkerHoldsChat(id) {
            return L10n.text("В чате работает кодер. Архивируй чат, когда он закончит.",
                             "A coding worker is running in this chat. Archive the chat when it has finished.", language: language)
        }
        if isCrossReviewActive(chatID: id) {
            return L10n.text("В чате идёт кросс-ревью. Архивируй чат, когда оно закончится.",
                             "A cross-review is running in this chat. Archive the chat when it has finished.", language: language)
        }
        if activity.hasBackgroundActivity(for: id) {
            return L10n.text("В чате работают фоновые задачи. Архивируй чат, когда они закончатся.",
                             "Background tasks are running in this chat. Archive the chat when they have finished.", language: language)
        }
        if let hold = verificationObserver.activeQueueHold(chatID: id, in: self) {
            switch hold {
            case .releaseSlot:
                return L10n.text(
                    "Чат держит слот релиза (verify-project.py). Освободи слот в «Проверках проекта» или заверши публикацию, затем архивируй.",
                    "This chat holds the verification release slot (verify-project.py). Release the slot in Project Verification or finish publication, then archive.",
                    language: language
                )
            case .waitlist(let position, _):
                return L10n.text(
                    "Чат стоит в очереди проверки на позиции \(position) (verify-project.py). Убери его из очереди в «Проверках проекта» или дождись публикации, затем архивируй.",
                    "This chat is at position \(position) in the verification waitlist (verify-project.py). Remove it in Project Verification or wait for publication, then archive.",
                    language: language
                )
            }
        }
        return nil
    }
    /// The user confirmed the deletion, and `deleteChat` stops the chat's background work itself, so that work does not block it.
    func canExplicitlyDeleteChat(_ id: String) -> Bool {
        (chatConnected(id) || hasNoEngineSession(id)) && hasChat(id) &&
        !isChangingChat(id) && !isSummarizingArchiveChat(id) && !isBusy(threadID: id) &&
        runs[id]?.sending != true && !pending.contains(where: { $0.threadID == id })
    }
    /// Confirms all chats with their agents concurrently, then commits the confirmed ones in one save.
    /// Failures keep the remaining chats and are reported once.
    func archiveChats(_ ids: [String], autoArchivedAt: Date? = nil, markReadAt: Date? = nil, source: ArchiveActionSource = .manual) async {
        let ids = ids.filter { !isArchived($0) }
        var failures: [String?] = []
        var targets: [(id: String, client: AgentClient, session: AgentSessionReference, record: Bool)] = []
        for id in ids {
            guard canArchiveChat(id), let client = try? clientForChat(id), let session = try? sessionForChat(id) else { failures.append(archiveBlockReason(id)); continue }
            targets.append((id, client, session, hasNoEngineSession(id)))
        }
        let targetIDs = Set(targets.map(\.id))
        archivingChatIDs.formUnion(targetIDs)
        for id in targetIDs { pauseQueue(id, owner: .user) }
        defer { archivingChatIDs.subtract(targetIDs) }
        let results = await withTaskGroup(of: (String, String?).self) { group in
            for target in targets {
                group.addTask {
                    // Scheduled-run records have no engine session to confirm with.
                    if target.record { return (target.id, nil) }
                    do { try await target.client.setArchived(true, session: target.session); return (target.id, nil) }
                    catch { return (target.id, error.localizedDescription) }
                }
            }
            var results: [String: String?] = [:]
            for await (id, failure) in group { results[id] = failure }
            return results
        }
        var confirmed: [String] = []
        for target in targets {
            if let failure = results[target.id] ?? nil {
                failures.append(L10n.text("Не удалось подтвердить архивирование: ", "Could not confirm archiving: ") + failure)
            } else { confirmed.append(target.id) }
        }
        applyArchived(confirmed, archived: true, revealArchive: false, autoArchivedAt: autoArchivedAt, markReadAt: markReadAt, source: source)
        await saveArchived(confirmed)
        if selectedChatIsArchived { leaveRemovedChat() }
        for id in confirmed { await releaseWarmSlot(forChat: id) }
        if !failures.isEmpty {
            let first = failures.compactMap { $0 }.first
            error = L10n.text("Не удалось заархивировать чатов: \(failures.count) из \(ids.count).", "Could not archive \(failures.count) of \(ids.count) chats.") + (first.map { " " + $0 } ?? "")
        }
    }
    /// `openRestored` opens a chat that left the archive; a restore in the background keeps the user's page.
    @discardableResult
    func setChatArchived(_ id: String, archived: Bool, revealArchive: Bool = true, source: ArchiveActionSource = .manual, openRestored: Bool = true) async -> Bool {
        let selection = selectionGeneration
        guard await confirmChatArchived(id, archived: archived, revealArchive: revealArchive, source: source, openRestored: openRestored) else { return false }
        // The user may have opened another chat while the agent confirmed.
        guard !archived, openRestored, chatID != id, selectionGeneration == selection, let restored = chat(id) else { return true }
        await openChat(restored)
        if chatID == id { focusComposer() }
        return true
    }
    /// Archives a chat whose worktree is gone. The engine may be offline or fail without the folder, so its answer is not required.
    @discardableResult
    func archiveMissingWorktreeChat(_ id: String, source: ArchiveActionSource) async -> Bool {
        guard hasChat(id), !isArchived(id), !isChangingChat(id), !isSummarizingArchiveChat(id), !isChatBusy(id),
              !pending.contains(where: { $0.threadID == id }) else { return false }
        if let reason = archiveBlockReason(id) { error = reason; return false }
        archivingChatIDs.insert(id)
        defer { archivingChatIDs.remove(id) }
        clearQueue(threadID: id)
        pauseQueue(id, owner: .user)
        if chatConnected(id), !hasNoEngineSession(id) {
            do { try await clientForChat(id).setArchived(true, session: sessionForChat(id)) }
            catch { AppLog.lifecycle.notice("Agent did not confirm archiving chat \(id, privacy: .public) without a worktree: \(error.localizedDescription, privacy: .public)") }
        }
        guard hasChat(id) else { return false }
        applyArchived([id], archived: true, revealArchive: false, source: source)
        await saveArchived([id])
        if chatID == id { leaveRemovedChat() }
        await releaseWarmSlot(forChat: id)
        return true
    }
    /// Sends `message` to a new chat in the project folder. The chat without a worktree keeps its folder and access.
    func startNewChatFromMissingWorktree(_ id: String, message: String) async -> DeliveryOutcome {
        guard !shuttingDown, isWorktreeMissing(forChat: id), let project = chat(id).flatMap({ project($0.projectID) }), !project.isRemoved else { return .rejected }
        projectID = project.id
        newChat()
        let outcome = await deliver(text: message, project: project, threadID: nil, localID: "local-user:" + UUID().uuidString,
                                    selectedModel: currentModel, selectedEffort: currentEffort)
        if outcome.isAcceptedOrQueued { worktreeMissingClearedText[id] = nil; persist() }
        return outcome
    }
    private func confirmChatArchived(_ id: String, archived: Bool, revealArchive: Bool, source: ArchiveActionSource, openRestored: Bool) async -> Bool {
        if archived, isWorktreeMissing(forChat: id) { return await archiveMissingWorktreeChat(id, source: source) }
        guard canExplicitlyDeleteChat(id), isArchived(id) != archived else { return false }
        // A wakeup log never leaves the archive.
        if !archived, chat(id)?.isWakeupAudit == true { return false }
        if archived, let reason = archiveBlockReason(id) { error = reason; return false }
        if !archived, let refusal = coordinatorRestoreRefusal(id) { error = refusal; return false }
        archivingChatIDs.insert(id)
        pauseQueue(id, owner: .user)
        defer { archivingChatIDs.remove(id) }
        if !archived { await cancelOffload(forChat: id) }
        do {
            if !hasNoEngineSession(id) { try await clientForChat(id).setArchived(archived, session: sessionForChat(id)) }
        } catch {
            self.error = (archived ? L10n.text("Не удалось подтвердить архивирование: ", "Could not confirm archiving: ") : L10n.text("Не удалось подтвердить восстановление: ", "Could not confirm restoring: ")) + error.localizedDescription
            return false
        }
        guard hasChat(id) else { return false }
        applyArchived([id], archived: archived, revealArchive: revealArchive, source: source, openRestored: openRestored)
        await saveArchived([id])
        if archived { await releaseWarmSlot(forChat: id) } else { await reacquireWarmSlotIfNeeded(forChat: id) }
        return true
    }
    /// There is one coordinator for all projects, and restoring a chat must not bring a hidden project back for it.
    func coordinatorRestoreRefusal(_ id: String) -> String? {
        guard let chat = chat(id), chat.isCoordinator else { return nil }
        if coordinator.chat != nil || coordinator.starting {
            return L10n.text("Координатор может быть только один. Сначала начни новый разговор в меню его панели: текущий уйдёт в архив.",
                             "There can be only one coordinator. First start a new conversation in the menu of its panel: the current one goes to the archive.")
        }
        guard state.visibleProjects.contains(where: { $0.id == chat.projectID }) else {
            return L10n.text("Проект этого координатора скрыт. Сначала верни проект в боковую панель.",
                             "This coordinator's project is hidden. Return the project to the sidebar first.")
        }
        return nil
    }
    /// Leaves the coordinator that Overview shows. No agent is connected this early at launch, so only the app's own status changes.
    func archiveOlderCoordinators() {
        guard let current = coordinator.chat else { return }
        let older = activeChats.filter { chat in
            chat.isCoordinator && chat.id != current.id && !isBusy(threadID: chat.id) && !isSending(threadID: chat.id)
                && !chatStateBackground.contains(chat.id) && !queuedMessages.contains { $0.threadID == chat.id }
        }.map(\.id)
        guard !older.isEmpty else { return }
        applyArchived(older, archived: true, revealArchive: false, source: .automatic)
        persist()
        AppLog.lifecycle.notice("Archived \(older.count, privacy: .public) older coordinator chat(s); \(current.id, privacy: .public) stays")
    }
    /// Applies agent-confirmed status changes in memory. Summaries are never queued here:
    /// they are generated only on explicit request from the archive.
    private func applyArchived(_ ids: [String], archived: Bool, revealArchive: Bool, autoArchivedAt: Date? = nil,
                               markReadAt: Date? = nil, source: ArchiveActionSource, openRestored: Bool = false) {
        for id in ids {
            guard let index = chatIndex(id) else { continue }
            if archived {
                mobileRemote.withdrawPushChat(id)
                forgetTurnCheckpoints(chatID: id)
                clearChatNotifications(id)
                if let markReadAt { state.chats[index].readAt = markReadAt }
            }
            state.chats[index].archived = archived
            state.chats[index].autoArchivedAt = archived ? autoArchivedAt : nil
            state.chats[index].restoredAt = archived ? nil : Date()
            ChatEventLog.append(chat: id, kind: "archive", text: "\(archived ? "Archived" : "Unarchived") (source: \(source.rawValue))")
            AppLog.lifecycle.notice("Chat \(id, privacy: .public) \(archived ? "archived" : "unarchived", privacy: .public), source \(source.rawValue, privacy: .public)")
            // An archived chat's pause is the user's, which needs no entry.
            if archived { state.chats[index].limitResume = nil; setQueuePauseOwner(nil, for: id) }
            // Further turns add bodies to the history file; the next archive pass reads it again.
            if !archived { state.chats[index].historyReduced = nil }
            // A restored chat of a hidden or deleted project brings the project back to the sidebar.
            if !archived { state.showProject(state.chats[index].projectID) }
            if chatID == id {
                if !archived {
                    // A background restore moves the user only out of the archive's view of this chat, which is no longer there.
                    if openRestored || (showingArchive && archiveViewingChat) {
                        showingArchive = false; showingJobs = false; showingAttention = false
                    }
                    archiveViewingChat = false
                    // Its place is the panel in Overview; a selected one would be the open chat of Chats.
                    if state.chats[index].isCoordinator {
                        clearSelectedChat()
                        if openRestored { openCoordinator() }
                    } else if openRestored { focusComposer() }
                }
                else if revealArchive { openArchive() }
            }
            state.chats[index].sidebarOrder = nil
            loadedThreads.remove(id)
            if archived { cancelTurnCheck(id) }
            if archived {
                if let projectPath = project(state.chats[index].projectID)?.path {
                    verificationObserver.cleanupOrphanedWaitlist(for: state.chats[index], projectPath: projectPath)
                }
            }
            // A summary from an earlier archive may no longer match the conversation.
            if archived, var record = archiveSummaries[id], record.status == .ready {
                record.status = .stale
                record.issue = L10n.text("Чат восстанавливали из архива, итог может быть устаревшим", "The chat was restored from the archive; the summary may be outdated")
                archiveSummaries[id] = record
            }
        }
        refreshDockBadge()
        reconcileCoordinatorDigests()
        if archived, !ids.isEmpty { planQueue.reconcile() }
    }
    private func saveArchived(_ ids: [String]) async {
        guard !ids.isEmpty else { return }
        do { try await store.saveArchivingChats(state, summaries: ids.compactMap { archiveSummaries[$0] }) }
        catch { self.error = L10n.text("Статус чата изменён у агента, но не удалось сохранить его в приложении: ", "The chat status changed in the agent, but could not be saved in the app: ") + error.localizedDescription }
        // Tool bodies of the newly archived chats go after the archive flag is durable; restoring a chat keeps them reduced.
        Task { [weak self] in for id in ids { await self?.reduceArchivedActivity(id) } }
    }
    /// True once the chat is deleted at the agent and the change is saved. False after a refusal, or when either result is unknown.
    @discardableResult
    func deleteChat(_ id: String) async -> Bool {
        guard canExplicitlyDeleteChat(id) else { return false }
        deletingChatIDs.insert(id)
        stopCodingWorker(chatID: id, reason: .chatClosed)
        await stoppingWorkers[id]?.task.value
        stopActiveCrossReview(chatID: id)
        discardCrossReviewRequests(for: id)
        cancelTurnCheck(id)
        await cancelChatTitle(id)
        let wasPaused = runs[id]?.queuePaused ?? true
        pauseQueue(id, owner: .user)
        defer { deletingChatIDs.remove(id) }
        await cancelOffload(forChat: id)
        do {
            if !hasNoEngineSession(id) { try await clientForChat(id).delete(sessionForChat(id)) }
        } catch {
            // Keep the chat and queue on any unconfirmed server result. Never retry deletion.
            pauseQueue(id, owner: .user)
            self.error = L10n.text("Не удалось подтвердить удаление чата: ", "Could not confirm chat deletion: ") + error.localizedDescription +
                (wasPaused ? "" : L10n.text(" Очередь этого чата приостановлена.", " This chat’s queue is paused."))
            return false
        }
        await releaseWarmSlot(forChat: id)
        forgetTurnCheckpoints(chatID: id)
        mobileRemote.withdrawPushChat(id)
        let removed = chat(id)
        // The process sweeper labels events with the agent session ID.
        ChatReferences.remove(chat: id); ChatEventLog.remove(chat: id)
        CrossReview.removeArtifacts(chatID: id)
        try? FileManager.default.removeItem(at: CodingWorkerInbox.chatDirectory(chatID: id, root: codingWorkerInboxRoot))
        if let native = removed?.nativeSession?.nativeID { ChatEventLog.remove(chat: native) }
        state.chats.removeAll { $0.id == id }
        forgetColdRestore(id)
        coldRestoreErrors[id] = nil
        if let removed {
            trashColdSession(of: removed)
            try? FileManager.default.removeItem(at: RemoteGeneratedImagePreviews.historyFolder(project: removed.projectID, chat: id))
            if let session = removed.nativeSession {
                Task.detached(priority: .utility) {
                    _ = BrowserProfileStore().pruneDeletedSession(session)
                }
            }
            if let projectPath = project(removed.projectID)?.path {
                verificationObserver.cleanupOrphanedWaitlist(for: removed, projectPath: projectPath)
            }
        }
        state.queuedMessages = queuedMessages.filter { $0.threadID != id }
        setQueuePauseOwner(nil, for: id)
        usage.removeValue(forKey: id)
        archiveSummaries.removeValue(forKey: id)
        setChatDraft("", for: id)
        loadedThreads.remove(id)
        invalidateCachedTranscript(id)
        remoteHistoryCache.removeValue(forKey: id)
        remoteChatCache.removeValue(forKey: id)
        webHistoryCache.removeValue(forKey: id)
        directoryHistoryCache.removeValue(forKey: id)
        runs.removeValue(forKey: id)
        endTurnStallWatch(chatID: id)
        activity.clearRuns([id])
        activity.retainCodingWorkerTimelines([], for: id)
        activity.setCodingWorkerProgress(nil, for: id)
        subagentWatch.reported[id] = nil
        revokedReviewArguments[id] = nil
        var notificationIDs = Set(notifiedTurns.filter { $0.hasPrefix(id + ":") }.map { "turn:" + $0 })
        if let completionID = removed?.unreadCompletionID { notificationIDs.insert(completionID) }
        for notice in notices where notice.threadID == id {
            if let completionID = notice.completionID { notificationIDs.insert(completionID) }
            if let actionID = notice.actionID { notificationIDs.insert(actionID) }
        }
        notifiedTurns = notifiedTurns.filter { !$0.hasPrefix(id + ":") }
        completedTurns = completedTurns.filter { !$0.key.hasPrefix(id + ":") }
        notices.removeAll { $0.threadID == id }
        removeDeliveredSystemNotifications(Array(notificationIDs))
        if chatID == id { leaveRemovedChat() }
        planQueue.reconcile()
        do { try await store.saveDeletingChat(state, threadID: id, handoffID: removed?.handoffOrigin?.id); return true }
        catch { self.error = L10n.text("Чат удалён у агента, но не удалось сохранить изменения в приложении: ", "The chat was deleted in the agent, but the change could not be saved in the app: ") + error.localizedDescription; return false }
    }
    var roleCatalog: AgentRoleCatalog { state.roleCatalog }
    /// The role the selected chat runs with; for a new chat, the role picked for it or the project's chat default.
    var currentRole: AgentRole {
        guard let project = state.projects.first(where: { $0.id == projectID }) else { return AgentRoleCatalog.preset(AgentRoleID.editor) }
        if let chat = selectedChat { return chat.resolvedRole(in: project, catalog: roleCatalog) }
        return newChatRole(for: project) ?? project.chatRole(roleCatalog)
    }
    /// The coordinator's role and add-ons are fixed: a strict Reader (user decision 2026-12-26).
    var selectedChatIsCoordinator: Bool { selectedChat?.isCoordinator == true }
    /// Its role and add-ons are fixed.
    var selectedChatIsStrictReader: Bool { selectedChat?.isStrictReader == true }
    /// The explicit role picked for the project's next new chat, if it still exists in the catalog.
    func newChatRole(for project: Project) -> AgentRole? { roleCatalog.role(newChatRoles[project.id]) }
    var accessMode: AccessMode { currentRole.legacyAccessMode }
    /// nil while the selected chat (or the new chat) follows the project default.
    var roleSelection: String? {
        guard let chat = selectedChat else { return selectedProject.flatMap { newChatRole(for: $0)?.id } }
        return chat.inheritsProjectRole ? nil : currentRole.id
    }
    var accessSelection: AccessMode? { roleSelection.map { _ in accessMode } }
    var projectRoleTitle: String {
        let role = state.projects.first { $0.id == projectID }?.chatRole(roleCatalog) ?? AgentRoleCatalog.preset(AgentRoleID.editor)
        return L10n.text("По умолчанию проекта", "Project default") + ": " + role.title
    }
    var projectAccessTitle: String { projectRoleTitle }
    /// Dimensions the current agent can only approximate for the current role; shown, never silently downgraded.
    var roleApproximations: [AgentPermissionDimension] {
        guard roleRefusal.isEmpty, let project = state.projects.first(where: { $0.id == projectID }) else { return [] }
        return agentState(currentAgent).descriptor?.permissions.approximations(currentRole.profile(for: project, addOns: currentAddOns, sharedRoots: sharedRoots, coordinator: selectedChatIsStrictReader, catalog: roleCatalog)) ?? []
    }
    /// Role properties the current agent needs and the current role lacks; the agent would refuse the turn, so the
    /// composer says so and does not send.
    var roleRefusal: [AgentRoleRequirement] {
        if let chat = selectedChat { return roleRefusal(for: chat) }
        guard let project = state.projects.first(where: { $0.id == projectID }) else { return [] }
        return agentState(currentAgent).descriptor?.permissions.unmet(currentRole.profile(for: project, addOns: currentAddOns, sharedRoots: sharedRoots, catalog: roleCatalog)) ?? []
    }
    func roleRefusal(for chat: Chat) -> [AgentRoleRequirement] {
        guard let project = project(chat.projectID) else { return [] }
        return agentState(chat.nativeSession?.connection).descriptor?.permissions
            .unmet(chat.permissions(in: project, catalog: roleCatalog, sharedRoots: sharedRoots)) ?? []
    }
    var roleRefusalNotice: String {
        let names = roleRefusal.map(Self.requirementTitle).joined(separator: ", ")
        let agent = currentAgentName
        return L10n.text("\(agent) не работает с ролью «\(currentRole.title)»: роли нужны \(names). Выбери другую роль, например «\(AgentRoleCatalog.preset(AgentRoleID.developer).title)».",
                         "\(agent) does not run with the \(currentRole.title) role: the role needs \(names). Choose another role, for example \(AgentRoleCatalog.preset(AgentRoleID.developer).title).")
    }
    static func requirementTitle(_ requirement: AgentRoleRequirement) -> String {
        switch requirement {
        case .prompts: L10n.text("подтверждения действий", "action prompts")
        case .fileWrites: L10n.text("запись файлов", "file writes")
        case .shell: L10n.text("команды", "shell")
        case .network: L10n.text("сеть", "network")
        }
    }
    /// Add-ons of the selected chat, or the ones picked for the new chat; both fall back to the project's.
    var currentAddOns: Set<RoleAddOn> {
        guard let project = state.projects.first(where: { $0.id == projectID }) else { return [] }
        if let chat = selectedChat { return chat.resolvedAddOns(in: project, catalog: roleCatalog) }
        return resolvedNewChatAddOns(for: project)
    }
    /// The add-ons picked for the project's next new chat, or the project's own; SSH only with its prerequisites.
    private func resolvedNewChatAddOns(for project: Project) -> Set<RoleAddOn> {
        var addOns = newChatAddOns[project.id] ?? Self.projectAddOns(project)
        if addOns.contains(.ssh), !SSHTargetRule.isAddOnEligible(role: newChatRole(for: project) ?? project.chatRole(roleCatalog),
                                                                 usesExternalBoundary: project.usesCommandSandbox, targets: project.sshTargets ?? []) {
            addOns.remove(.ssh)
        }
        return addOns
    }
    /// The user's stored choice, also when SSH no longer applies: turning it off is always possible.
    var isSSHAddOnOn: Bool {
        if let chat = selectedChat { return chat.roleAddOns?.contains(RoleAddOn.ssh.rawValue) == true }
        return projectID.flatMap { newChatAddOns[$0] }?.contains(.ssh) == true
    }
    var canEnableSSHAddOn: Bool { sshAddOnUnavailableReason == nil }
    /// Why the user cannot turn on SSH in the selected or new chat, short enough for a menu line; nil when it is possible.
    var sshAddOnUnavailableReason: String? {
        let targets = selectedProject?.sshTargets ?? []
        if let chat = selectedChat, chat.isStrictReader || chat.isScheduledRecord || chat.handoffParentChatID != nil || chat.handoffPlanRef != nil {
            return L10n.text("Недоступно в чатах, созданных передачей или расписанием", "Not available in chats made by a handoff or a schedule")
        }
        guard let project = selectedProject, !SSHTargetRule.usable(targets).isEmpty else {
            return L10n.text("Сначала добавь SSH-цель в настройках проекта", "First add an SSH target in the project settings")
        }
        let role = currentRole
        if role.profile.filesystem == .unrestricted {
            return L10n.text("Роль «\(role.title)» работает без песочницы", "The \(role.title) role runs without the sandbox")
        }
        if role.profile.shell != .on || !role.profile.network {
            return L10n.text("У роли «\(role.title)» нет команд или сети", "The \(role.title) role has no commands or no network")
        }
        guard project.usesCommandSandbox else {
            return L10n.text("Песочница команд выключена в настройках проекта", "The command sandbox is off in the project settings")
        }
        guard SSHTargetRule.isAddOnEligible(role: role, usesExternalBoundary: holdsExternalBoundary(project, role: role), targets: targets) else {
            return L10n.text("Внешняя граница песочницы не работает для этого агента", "The external sandbox boundary is not active for this agent")
        }
        return nil
    }
    /// `runsUnderExternalBoundary` for the selected or new chat. The menu asks on each redraw and planning reads files, so an
    /// answer stays for a few seconds.
    private func holdsExternalBoundary(_ project: Project, role: AgentRole) -> Bool {
        var probe: Chat
        if let chat = selectedChat { probe = chat } else {
            probe = Chat(session: AgentSessionReference(connection: currentAgent, nativeID: "ssh-add-on-check"), projectID: project.id, title: "", model: "")
            probe.roleID = newChatRole(for: project)?.id
            probe.inheritsProjectAccess = probe.roleID == nil
        }
        let key = SSHBoundaryKey(project: project, role: role, chatID: selectedChat?.id, connection: probe.nativeSession?.connection), now = ContinuousClock.now
        if let known = sshBoundaryAnswer, known.key == key, now - known.at < .seconds(10) { return known.holds }
        let holds = runsUnderExternalBoundary(probe)
        sshBoundaryAnswer = (key, holds, now)
        return holds
    }
    private struct SSHBoundaryKey: Equatable { let project: Project, role: AgentRole, chatID: String?, connection: AgentConnectionID? }
    /// Takes SSH off a chat whose role, sandbox or targets no longer allow it, so a later change cannot bring it back unasked.
    func resetSSHAddOn(chatAt index: Int, in project: Project) {
        guard state.chats[index].roleAddOns?.contains(RoleAddOn.ssh.rawValue) == true,
              !state.chats[index].resolvedAddOns(in: project, catalog: roleCatalog).contains(.ssh) else { return }
        state.chats[index].roleAddOns?.removeAll { $0 == RoleAddOn.ssh.rawValue }
    }
    /// The same for every chat of the project and its new-chat draft.
    func resetSSHAddOns(in id: UUID) {
        guard let project = state.projects.first(where: { $0.id == id }) else { return }
        for index in state.chats.indices where state.chats[index].projectID == id { resetSSHAddOn(chatAt: index, in: project) }
        if newChatAddOns[id]?.contains(.ssh) == true, !resolvedNewChatAddOns(for: project).contains(.ssh) { newChatAddOns[id]?.remove(.ssh) }
    }
    /// Turns one add-on on or off for the selected chat (from the next message) or for the new chat.
    func toggleAddOn(_ addOn: RoleAddOn) {
        guard !busy, !sending, !isChangingChat(currentRunKey), !selectedChatIsStrictReader else { return }
        var addOns = currentAddOns
        if addOn == .ssh ? isSSHAddOnOn : addOns.contains(addOn) { addOns.remove(addOn) }
        else if addOn != .ssh || canEnableSSHAddOn { addOns.insert(addOn) }
        else { return }
        if let index = chatID.flatMap(chatIndex) {
            state.chats[index].roleAddOns = RoleAddOn.allCases.filter(addOns.contains).map(\.rawValue)
            revokeUserChromeIfNeeded(state.chats[index])
            stopCodingWorker(chatID: state.chats[index].id, reason: .permissionRevoked)
            persist()
        } else if chatID == nil, let projectID, state.projects.contains(where: { $0.id == projectID }) {
            newChatAddOns[projectID] = addOns
        }
    }
    var roleApproximationNotice: String {
        let names = roleApproximations.map(Self.dimensionTitle).joined(separator: ", ")
        let agent = currentAgentName
        return L10n.text("\(agent) не может точно применить для роли «\(currentRole.title)»: \(names). Ограничение приближено, не снято.",
                         "\(agent) cannot enforce for the \(currentRole.title) role: \(names). The restriction is approximated, not dropped.")
    }
    static func dimensionTitle(_ dimension: AgentPermissionDimension) -> String {
        switch dimension {
        case .filesystem: L10n.text("файлы", "files")
        case .network: L10n.text("сеть без команд", "network off with shell on")
        case .webSearch: L10n.text("веб-поиск", "web search")
        case .shell: L10n.text("команды", "shell")
        case .projectWrites: L10n.text("запись в проекте", "project writes")
        case .browser: L10n.text("браузер", "browser")
        case .connectors: L10n.text("коннекторы", "connectors")
        case .cookieImport: L10n.text("импорт cookie", "cookie import")
        case .approvals: L10n.text("подтверждения", "approvals")
        case .commandInspection: L10n.text("проверка команд", "command inspection")
        case .subagents: L10n.text("подагенты", "subagents")
        case .scratch: L10n.text("папка research", "research folder")
        }
    }
    /// A chat's role (nil follows the project). For a new chat it is the role of the chat being created only;
    /// the project default changes in the project settings (`updateProjectRoles`). The legacy mode stays in step for the phone.
    func selectRole(_ id: String?) {
        guard !busy, !sending, !isChangingChat(currentRunKey), !selectedChatIsStrictReader else { return }
        guard id == nil || roleCatalog.role(id) != nil else { return }
        if let index = chatID.flatMap(chatIndex) {
            state.chats[index].roleID = id
            state.chats[index].inheritsProjectAccess = id == nil
            state.chats[index].accessMode = roleCatalog.role(id)?.legacyAccessMode
            if let project = project(state.chats[index].projectID) { resetSSHAddOn(chatAt: index, in: project) }
            revokeUserChromeIfNeeded(state.chats[index])
            stopCodingWorker(chatID: state.chats[index].id, reason: .permissionRevoked)
            persist()
        } else if chatID == nil, let projectID, state.projects.contains(where: { $0.id == projectID }) {
            newChatRoles[projectID] = id
            resetSSHAddOns(in: projectID)
        }
    }
    func revokeUserChromeIfNeeded(_ chat: Chat) {
        guard let project = state.projects.first(where: { $0.id == chat.projectID }) else { return }
        let permissions = chat.permissions(in: project, catalog: roleCatalog, sharedRoots: sharedRoots)
        guard permissions.effective.browser != .appAndUserChrome else { return }
        Task {
            do { try await UserChromeControl.shared.revoke(chat: chat.id) }
            catch { self.error = error.localizedDescription }
        }
    }
    func selectAccessMode(_ mode: AccessMode?) { selectRole(mode?.legacyRoleID) }
    var unusableSettingsProposalReported: [String: Date] = [:]
    var deferredChatReferences: [String: [String]] = [:]
    func send() async {
        guard canSend, let project = selectedProject else { return }
        userActivityClock.recordLocalActivity()
        recordUIAction(elementID: chatID == nil ? UIElementID.chatCreate : UIElementID.chatSend,
                       action: .submit, category: .chat, projectID: project.id, chatID: chatID)
        if let thread = chatID, isWorktreeMissing(forChat: thread) {
            markChatWorktreeMissing(thread, attempted: composer.text)
            return
        }
        // The text stays in the composer until the agent confirms that the chat left the archive.
        if let thread = chatID, chat(thread)?.takesMessages == false {
            let selection = selectionGeneration
            guard await setChatArchived(thread, archived: false, revealArchive: false, source: .send, openRestored: true),
                  selectionGeneration == selection, chatID == thread, !isArchived(thread), canSend else { return }
        }
        if let thread = chatID {
            await cancelScheduledQuota(in: thread); dropLimitResume(thread) // The user's own message replaces a planned continuation.
            noteUserActivityInChatForHandoffPlan(thread)
            noteUserJoined(thread)
        }
        // A quit is in progress: a new chat cannot be created any more, so its text stays in the composer.
        if shuttingDown && chatID == nil { return }
        // A new chat's own worktree exists before anything is sent; after a git failure the text stays in the composer.
        var worktree: ChatWorktree?
        if chatID == nil {
            let selection = selectionGeneration
            let prepared = await worktreeForNewChat(project)
            guard !prepared.failed, selectionGeneration == selection, chatID == nil, !shuttingDown else { return }
            worktree = prepared.worktree
        }
        let text = composer.text; composer.text = ""
        if text.trimmingCharacters(in: .whitespacesAndNewlines) == "/compact",
           let thread = chatID, !busy, visibleQueue.isEmpty, !shuttingDown, !hasNoEngineSession(thread), supportsRPCCompaction(thread) {
            await compactCurrentChat()
            return
        }
        let localID = "local-user:" + UUID().uuidString
        if let thread = chatID {
            _ = await sendOrQueue(text, project: project, threadID: thread, localID: localID, model: currentModel, effort: currentEffort)
            return
        }
        _ = await deliver(text: text, project: project, threadID: nil, localID: localID,
                      selectedModel: currentModel, selectedEffort: currentEffort, worktree: worktree)
    }
    /// Sends to an existing chat. Behind a running turn or earlier waiting messages the text waits in the chat's queue.
    func sendOrQueue(_ text: String, project: Project, threadID: String, localID: String, model: String, effort: String,
                     origin: MessageOrigin = .user, coordinatorActionID: String? = nil) async -> DeliveryOutcome {
        let message = QueuedMessage(id: localID, threadID: threadID, projectID: project.id, text: text, model: model, effort: effort,
                                    origin: origin == .user ? nil : origin, coordinatorActionID: coordinatorActionID)
        if isWorktreeMissing(forChat: threadID) {
            markChatWorktreeMissing(threadID, attempted: text, origin: origin)
            return .rejected
        }
        if origin == .user { noteCoordinatorUserTurn(threadID) }
        if shuttingDown { holdForRestart(message, first: false); return .queued }
        let waiting = queuedMessages.contains { $0.threadID == threadID }
        // The user continues the chat, so the coordinator's stop is over.
        if origin == .user, !waiting, queuePauseOwner(threadID: threadID) == .coordinator { releaseQueue(threadID) }
        let heldByWorker = codingWorkerHoldsChat(threadID)
        if isChatWorking(threadID) || heldByWorker || waiting || restoringChatIDs.contains(threadID) {
            if heldByWorker { noteMessageWaitsForCodingWorker() }
            if !waiting { releaseQueue(threadID) }
            state.queuedMessages = queuedMessages + [message]
            persist()
            scheduleQueue(threadID: threadID)
            return .queued
        }
        return await deliver(text: text, project: project, threadID: threadID, localID: localID, selectedModel: model, selectedEffort: effort,
                             origin: origin, coordinatorActionID: coordinatorActionID)
    }
    func compactCurrentChat() async {
        guard canCompactCurrentChat, let thread = chatID else { return }
        await compactChat(thread)
    }
    /// Compacts the chat's context via RPC when the engine advertises `.contextCompaction`, or `/compact` otherwise.
    /// Returns whether the agent accepted the request.
    @discardableResult
    func compactChat(_ thread: String) async -> Bool {
        guard canCompactChat(thread), let chat = chat(thread), let project = project(chat.projectID) else { return false }
        compactingChats.insert(thread)
        defer { compactingChats.remove(thread) }
        await cancelScheduledQuota(in: thread)
        // A message may have started a turn during the wait.
        guard !isBusy(threadID: thread), !isSending(threadID: thread) else { return false }
        dropLimitResume(thread)
        noteUserActivityInChatForHandoffPlan(thread)
        guard supportsRPCCompaction(thread) else {
            let localID = "local-user:" + UUID().uuidString
            return await deliver(text: "/compact", project: project, threadID: thread, localID: localID,
                                 selectedModel: dispatchModel(chat), selectedEffort: dispatchEffort(chat)).isAcceptedOrQueued
        }
        runs[thread, default: ChatRunState()].sending = true
        activity.setStatus(L10n.text("Сжимает контекст…", "Compacting context…"), for: thread)
        defer {
            runs[thread, default: ChatRunState()].sending = false
            if runs[thread]?.running != true { activity.setStatus(nil, for: thread) }
            scheduleQueue(threadID: thread)
        }
        do {
            let client = try clientForChat(thread)
            let session = try sessionForChat(thread)
            guard await reacquireWarmSlotIfNeeded(forChat: thread) else { return false }
            try await ensureHotSession(forChat: thread)
            if !loadedThreads.contains(thread) {
                let workingDirectory = workingDirectory(forChat: thread) ?? project.path
                let baseAccess = self.chat(thread)?.permissions(in: accessProject(project, for: self.chat(thread)), catalog: roleCatalog, sharedRoots: sharedRoots)
                    ?? project.chatRole(roleCatalog).profile(for: project, addOns: [], sharedRoots: sharedRoots, catalog: roleCatalog)
                let access = RemoteAttachmentInbox.access(baseAccess, project: project.id, projectPath: workingDirectory, chat: thread)
                let userChromeGrant = try await UserChromeControl.shared.grant(chat: thread, projectRoot: workingDirectory,
                    allowed: state.userChromeEnabled != false && access.effective.browser == .appAndUserChrome)
                let mailGrant = try await MailBroker.shared.grant(chat: thread, connectors: access.effective.connectors, scheduled: false)
                let memoryGrant = memoryGrant(for: thread, scheduled: false)
                try await client.resume(session, projectPath: workingDirectory, permissions: access, route: .direct,
                                        kind: .interactive, userChromeGrant: userChromeGrant, mailGrant: mailGrant,
                                        memoryGrant: memoryGrant,
                                        chatDirectory: chatDirectoryArguments(for: thread))
                loadedThreads.insert(thread)
            }
            try await client.compact(session)
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
    /// `worktree` is the new chat's own worktree (only with `threadID == nil`); an existing chat keeps its own folder.
    func deliver(text: String, project: Project, threadID: String?, localID: String,
                         selectedModel: String, selectedEffort: String, scheduledRun: UUID? = nil, scheduledRoute: RequestRoute? = nil, scheduledBrowserImport: ChromeSessionImportPolicy? = nil,
                         scheduledAgent: AgentConnectionID? = nil, scheduledRole: AgentRole? = nil, scheduledAllowRemoteConnectors: Bool = false, afterInterrupt: Bool = false,
                         worktree: ChatWorktree? = nil, handoffContext: AgentContext? = nil,
                         handoffPermissions: AgentPermissionProfile? = nil,
                         origin: MessageOrigin = .user, coordinatorActionID: String? = nil) async -> DeliveryOutcome {
        if let threadID, isWorktreeMissing(forChat: threadID) {
            markChatWorktreeMissing(threadID, attempted: text, origin: origin)
            return .rejected
        }
        let initialKey = threadID ?? scheduledRun.map { "job:" + $0.uuidString } ?? currentRunKey
        // Read before the first wait below (slot, cold session): a turn that the engine starts during it is a new one.
        let priorTurn = runs[initialKey]?.turnID
        // What the caller learns if anything below throws; nothing reaches the engine before `client.send`.
        var outcome = DeliveryOutcome.rejected
        var cleanupFence: String?
        var reviewChat: String?
        var pendingCrossReviewState: CrossReviewState?
        var timing = Perf.Phases()
        var checkpointTask: Task<Void, Never>?
        var checkpointChatID: String?
        var inFlight: (chat: String, previous: String?)?
        /// The first message in a wakeup log: what stood for its session before.
        var auditPlaceholder: AgentSessionReference?
        var auditLog = ""
        let isWakeupAudit = threadID.flatMap { chat($0) }?.isWakeupAudit == true
        // The user's own messages are stored without an origin, as they were before it existed.
        let storedOrigin = origin == .user ? nil : origin
        defer {
            if let thread = cleanupFence {
                runs[thread, default: ChatRunState()].sending = false
                scheduleQueue(threadID: thread)
            }
        }
        /// Nothing went out: the queue waits, and the user's own text goes back to the composer.
        func keepUnsent(_ threadID: String) {
            pauseQueue(threadID, owner: .appError)
            // The web and a project card keep the text of a refused message themselves.
            if origin == .user, !localID.hasPrefix("local-user:remote:"), !localID.hasPrefix("local-user:overview:"), !localID.hasPrefix(LimitResume.messageIDPrefix) {
                updateDraft(chatID: threadID) { $0.isEmpty ? text : $0 + "\n\n" + text }
            }
        }
        // The chat's own folder comes back before anything below reads its path.
        if let threadID, chat(threadID)?.worktree?.poolDetached == true || warmSlotWork[threadID] != nil {
            cleanupFence = threadID
            runs[threadID, default: ChatRunState()].sending = true
            guard await reacquireWarmSlotIfNeeded(forChat: threadID) else {
                keepUnsent(threadID)
                return outcome
            }
        }
        if let threadID, sessionMayBeAway(threadID) {
            cleanupFence = threadID
            // Busy from here on, so another message goes to the queue.
            runs[threadID, default: ChatRunState()].running = true
            runs[threadID, default: ChatRunState()].sending = true
            do { try await ensureHotSession(forChat: threadID) } catch {
                runs[threadID, default: ChatRunState()].running = false
                self.error = L10n.text("Не удалось вернуть сессию чата из Google Drive: ", "Could not bring the chat's session back from Google Drive: ") + error.localizedDescription
                if let scheduledRun { await finishJob(scheduledRun, status: .failed, output: error.localizedDescription) }
                keepUnsent(threadID)
                return outcome
            }
        }
        if let threadID, let cleanup = scheduledQuota.cleanupTasks[threadID] {
            cleanupFence = threadID
            runs[threadID, default: ChatRunState()].sending = true
            await cleanup.value
        }
        if scheduledRun == nil, let threadID { await cancelScheduledQuota(in: threadID) }
        if let scheduledRun, !jobLedger.runs.contains(where: { $0.id == scheduledRun && $0.status.occupiesSlot }) { return outcome }
        let selection = selectionGeneration
        let visible = scheduledRun == nil && threadID == chatID && project.id == projectID
        if scheduledRun == nil, let threadID, !localID.hasPrefix(LimitResume.messageIDPrefix) { dropLimitResume(threadID) }
        let sent = TranscriptItem(id: localID, kind: "user", text: text, phase: L10n.text("Отправляется…", "Sending…"), origin: storedOrigin, createdAt: Date())
        if visible { items.append(sent) }
        if let threadID { coordinator.transcript(of: threadID)?.merge(sent) }
        var runKey = initialKey
        runs[runKey, default: ChatRunState()].running = true
        runs[runKey, default: ChatRunState()].sending = true
        defer {
            runs[runKey, default: ChatRunState()].sending = false
            if initialKey != runKey { runs.removeValue(forKey: initialKey) }
            scheduleQueue(threadID: runKey)
            retryPendingConnectsIfIdle()
        }
        // Capture the target's policy before suspension; selection can change while sending.
        let role: AgentRole
        if scheduledRun != nil { role = scheduledRole ?? project.jobRole(roleCatalog) }
        else if let threadID { role = chat(threadID)?.resolvedRole(in: project, catalog: roleCatalog) ?? project.chatRole(roleCatalog) }
        else { role = newChatRole(for: project) ?? project.chatRole(roleCatalog) }
        // A role picked for this new chat belongs to it; nil keeps the chat following the project default.
        let explicitNewChatRole = scheduledRun == nil && threadID == nil ? newChatRole(for: project) : nil
        // Add-ons belong to interactive chats; a scheduled run keeps its job role plus the job's own connector opt-in.
        // Only the user's own first message takes SSH from the new-chat draft.
        let addOns: Set<RoleAddOn> = scheduledRun != nil ? [] : threadID.flatMap { id in chat(id)?.resolvedAddOns(in: project, catalog: roleCatalog) }
            ?? resolvedNewChatAddOns(for: project).subtracting(threadID == nil && origin == .user ? [] : [.ssh])
        let explicitNewChatAddOns = scheduledRun == nil && threadID == nil ? newChatAddOns[project.id] : nil
        let roleAccess = role.profile(for: accessProject(project, for: threadID.flatMap { chat($0) }), addOns: addOns, sharedRoots: sharedRoots,
                                      coordinator: scheduledRun == nil && threadID.flatMap { chat($0) }?.isStrictReader == true, catalog: roleCatalog)
        let baseAccess = ManagedJob.applyingRemoteConnectors(scheduledRun != nil && scheduledAllowRemoteConnectors, to: roleAccess)
        let access = RemoteAttachmentInbox.access(baseAccess, project: project.id, projectPath: threadID.flatMap { workingDirectory(forChat: $0) } ?? project.path, chat: scheduledRun == nil ? threadID : nil)
        let useSubagents: Bool?
        if scheduledRun != nil { useSubagents = nil }
        else if let threadID { useSubagents = chat(threadID)?.useSubagents }
        else { useSubagents = newChatSubagentChoices[project.id] }
        let skipVerifyBuild: Bool?
        if scheduledRun != nil { skipVerifyBuild = nil }
        else if let threadID { skipVerifyBuild = chat(threadID)?.skipVerifyBuild }
        else { skipVerifyBuild = newChatSkipVerifyBuildChoices[project.id] == true ? true : nil }
        let newWorktree = threadID == nil && scheduledRun == nil ? worktree : nil
        // The chat's own folder (`Chat.workingDirectory(in:)`): engine cwd, permission root and checkpoints.
        let workingDirectory = newWorktree?.workingDirectory ?? threadID.flatMap { workingDirectory(forChat: $0) } ?? project.path
        var newConnection = scheduledRun == nil ? currentAgent : scheduledAgent ?? currentAgent
        var effectiveModel = selectedModel
        var effectiveEffort = selectedEffort
        let route: RequestRoute = .direct
        do {
            if let threadID {
                guard !isScheduledRecord(threadID) else { throw ClientFailure(Self.scheduledRecordReadOnly) }
                _ = try nativeThread(threadID)
            }
            if workingDirectory != project.path, !FileManager.default.fileExists(atPath: workingDirectory) {
                throw ClientFailure(L10n.text("Папка worktree этого чата не найдена: \(workingDirectory)", "This chat's worktree folder was not found: \(workingDirectory)"))
            }
            let reservedChatID = threadID ?? UUID().uuidString
            var author = threadID.flatMap(connectionOfChat) ?? newConnection
            if scheduledRun == nil, handoffContext == nil, let invocation = PlanReview.Invocation(text) {
                guard !isWakeupAudit else {
                    throw ClientFailure(L10n.text("В журнале разбора сбоя кросс-ревью не запускается. Начни его в обычном чате.",
                                                  "Cross-review does not run in the log of a failure. Start it in an ordinary chat."))
                }
                if let invalid = invocation.invalidOption {
                    throw ClientFailure(L10n.text("Недопустимый параметр команды кросс-ревью: \(invalid).",
                                                  "Invalid cross-review option: \(invalid)."))
                }
                let resumingState: CrossReviewState?
                if invocation.resume {
                    guard let threadID, let saved = chat(threadID)?.crossReview, saved.isResumable else {
                        throw ClientFailure(L10n.text("В этом чате нет приостановленного кросс-ревью для продолжения.",
                                                      "There is no paused cross-review in this chat to resume."))
                    }
                    resumingState = saved
                } else {
                    resumingState = nil
                }
                let resolvedAuthor = try AgentIntegrationFactory.planReview.resolveAuthor(
                    existingChat: threadID.flatMap(connectionOfChat),
                    currentConnection: newConnection,
                    currentModel: selectedModel,
                    currentEffort: selectedEffort,
                    spec: invocation.author,
                    defaultEffort: { self.resolvedDefaultEffort($0, project: project.id) },
                    models: { self.agentState($0).models },
                    installed: { self.isRegistered($0) && self.agentState($0).installed }
                )
                author = resolvedAuthor.connection
                if threadID == nil, resolvedAuthor.connection != newConnection {
                    newConnection = resolvedAuthor.connection
                }
                effectiveModel = resolvedAuthor.model
                effectiveEffort = resolvedAuthor.effort
                if let threadID, hasReviewBackgroundWork(threadID) {
                    throw ClientFailure(L10n.text("Дождись завершения фоновой задачи перед запуском кросс-ревью.",
                                                  "Wait for the background task to finish before starting cross-review."))
                }
                let reviewerSpec: PlanReview.ModelSpec? = invocation.reviewer ?? resumingState.map {
                    PlanReview.ModelSpec(model: $0.defaultReviewerModel, effort: $0.defaultReviewerEffort)
                }
                var reviewer = try AgentIntegrationFactory.planReview.resolveReviewer(
                    for: author, spec: reviewerSpec, models: { self.agentState($0).models }
                )
                guard let resources = Bundle.main.resourceURL else {
                    throw ClientFailure(L10n.text("Ресурсы кросс-ревью не найдены.",
                                                  "Cross-review resources were not found."))
                }
                if !agentState(author).connected {
                    await connect(author)
                }
                if !agentState(reviewer.connection).connected {
                    await connect(reviewer.connection)
                }
                if resumingState?.reviewerModelLocked != true, invocation.reviewer?.model == nil {
                    reviewer = await planReviewerWithQuota(reviewer, author: author,
                                                           keepsEffort: resumingState?.reviewerEffortLocked == true || invocation.reviewer?.effort != nil,
                                                           chatID: reservedChatID)
                }
                guard !shuttingDown, !Task.isCancelled, runs[initialKey]?.stopRequested != true else { throw CancellationError() }
                let effectiveInvocation: PlanReview.Invocation
                let nextState: CrossReviewState
                let modelLocked: Bool
                let effortLocked: Bool
                if var saved = resumingState {
                    saved.prepareResume()
                    nextState = saved
                    effectiveInvocation = PlanReview.Invocation(
                        task: saved.task,
                        rounds: saved.totalRounds,
                        author: invocation.author,
                        reviewer: reviewerSpec,
                        resume: true
                    )
                    modelLocked = saved.reviewerModelLocked || invocation.reviewer?.model != nil
                    effortLocked = saved.reviewerEffortLocked || invocation.reviewer?.effort != nil
                } else {
                    if let threadID, let old = chat(threadID)?.crossReview {
                        CrossReview.removeArtifacts(chatID: threadID, reviewID: old.id)
                    }
                    modelLocked = invocation.reviewer?.model != nil
                    effortLocked = invocation.reviewer?.effort != nil
                    nextState = CrossReviewState.start(
                        task: invocation.task,
                        totalRounds: invocation.rounds,
                        authorModel: effectiveModel,
                        authorEffort: effectiveEffort,
                        reviewerModel: reviewer.model,
                        reviewerEffort: reviewer.effort,
                        reviewerModelLocked: modelLocked,
                        reviewerEffortLocked: effortLocked
                    )
                    effectiveInvocation = invocation
                }
                let review = try CrossReview(effectiveInvocation, reviewer: reviewer, resources: resources,
                                             authorModel: effectiveModel,
                                             authorEffort: effectiveEffort,
                                             reviewerModelLocked: modelLocked,
                                             reviewerEffortLocked: effortLocked,
                                             reviewID: nextState.id,
                                             chatID: reservedChatID,
                                             resuming: resumingState)
                if let targetContext = agentState(reviewer.connection).descriptor?.context {
                    review.targetContexts[reviewer.connection] = targetContext
                }
                crossReviews.removeValue(forKey: reservedChatID)?.stop()
                crossReviews[reservedChatID] = review
                reviewChat = reservedChatID
                pendingCrossReviewState = nextState
                if let threadID, let i = chatIndex(threadID) {
                    state.chats[i].crossReview = nextState
                    persist()
                }
            }
            if threadID == nil, !isRegistered(newConnection) { throw ConversationIdentity.unavailable }
            guard let client = try threadID.map({ try clientForChat($0) }) ?? self.client(newConnection) else { throw ConversationIdentity.unavailable }
            timing.mark("setup")
            // Start the git turn-start checkpoint concurrently with grant, session creation/resume and state save.
            checkpointChatID = reservedChatID
            checkpointTask = Task { @MainActor [weak self] in
                await self?.turnCheckpoints.prepareStart(chatID: reservedChatID, projectPath: workingDirectory)
            }
            let userChromeGrant = try await UserChromeControl.shared.grant(chat: reservedChatID, projectRoot: workingDirectory,
                allowed: state.userChromeEnabled != false && scheduledRun == nil && access.effective.browser == .appAndUserChrome)
            let mailGrant = try await MailBroker.shared.grant(chat: reservedChatID, connectors: access.effective.connectors, scheduled: scheduledRun != nil)
            let memoryGrant: AgentMemoryGrant? = threadID.flatMap { memoryGrant(for: $0, scheduled: scheduledRun != nil) }
                ?? initialMemoryGrant(project: project, roleID: role.id, scheduled: scheduledRun != nil)
            if scheduledRun == nil && handoffContext == nil { noteChatReferences(chatID: reservedChatID, text: text) }
            var id = threadID
            if id == nil {
                // Browser profiles belong to the folder they were made in, so a worktree chat starts with its own.
                let browserProfile = scheduledRun == nil && state.browserEnabled == true && newWorktree == nil
                    ? newChatBrowserProfiles[project.id].map { AgentBrowserProfile(id: $0) } : nil
                let session = try await client.createSession(projectPath: workingDirectory, permissions: access,
                                                                 model: effectiveModel, route: route, browserProfile: browserProfile,
                                                                 kind: scheduledRun == nil ? .interactive : .scheduled, userChromeGrant: userChromeGrant,
                                                                 mailGrant: mailGrant, memoryGrant: memoryGrant,
                                                                 chatDirectory: initialChatDirectoryArguments(id: reservedChatID, agent: newConnection, projectPath: workingDirectory, projectID: project.id, projectName: project.name, permissions: access, roleID: role.id, scheduled: scheduledRun != nil))
                if let browserProfile, newChatBrowserProfiles[project.id] == browserProfile.id {
                    newChatBrowserProfiles.removeValue(forKey: project.id)
                }
                let nativeCreated = session.nativeID
                guard ConversationIdentity.appID(for: nativeCreated, in: state, connection: session.connection) == nil else { throw ConversationIdentity.invalidStorage }
                var chat = Chat(session: session, projectID: project.id, title: ChatTitle.placeholder(), model: effectiveModel)
                chat.id = reservedChatID
                chat.effort = effectiveEffort
                chat.useSubagents = useSubagents
                chat.skipVerifyBuild = skipVerifyBuild
                chat.worktree = try newWorktree.map { try claimWarmSlot($0, forChat: reservedChatID) }
                if let newWorktree { consumeNewChatWorktree(newWorktree, project: project.id) }
                else if scheduledRun == nil, newChatWorkspaces[project.id] == .projectFolder { newChatWorkspaces[project.id] = nil }
                let explicitRole = scheduledRun == nil ? explicitNewChatRole : role
                chat.accessMode = explicitRole?.legacyAccessMode
                chat.roleID = explicitRole?.id
                chat.inheritsProjectAccess = explicitRole == nil
                if let explicitNewChatRole, newChatRoles[project.id] == explicitNewChatRole.id {
                    newChatRoles.removeValue(forKey: project.id)
                }
                if scheduledRun == nil { newChatModelChoices.removeValue(forKey: project.id) }
                if let useSubagents, newChatSubagentChoices[project.id] == useSubagents {
                    newChatSubagentChoices.removeValue(forKey: project.id)
                }
                if let skipVerifyBuild, newChatSkipVerifyBuildChoices[project.id] == skipVerifyBuild {
                    newChatSkipVerifyBuildChoices.removeValue(forKey: project.id)
                }
                if let explicitNewChatAddOns {
                    chat.roleAddOns = RoleAddOn.allCases.filter(addOns.contains).map(\.rawValue)
                    if newChatAddOns[project.id] == explicitNewChatAddOns { newChatAddOns.removeValue(forKey: project.id) }
                }
                let created = chat.id
                id = created
                tokenTotals[created] = .zero
                runs[created] = runs[runKey]
                runs.removeValue(forKey: runKey)
                activity.moveStatus(from: runKey, to: created)
                runKey = created
                if visible && selectionGeneration == selection {
                    chatID = created
                    setChatDraft(composer.hasText ? composer.text : "", for: created)
                    newChatDrafts.removeValue(forKey: project.id)
                }
                loadedThreads.insert(created)
                chat.route = route
                if let scheduledRun, let run = jobLedger.runs.first(where: { $0.id == scheduledRun }) {
                    chat.title = run.name; chat.scheduledJobID = run.jobID
                }
                if let pendingCrossReviewState {
                    chat.crossReview = pendingCrossReviewState
                }
                state.chats.append(chat)
                try await store.save(state)
            }
            guard let id else { throw ClientFailure(L10n.text("Не выбран разговор", "No conversation selected")) }
            if let log = chat(id), log.hasSyntheticAuditSession {
                auditPlaceholder = log.nativeSession
                auditLog = CoordinatorWakeupRouter.log(of: id, in: try await store.loadTranscript(conversationID: id).map(LocalHistory.items) ?? []).map(\.text).joined(separator: "\n\n")
                let session = try await client.createSession(projectPath: workingDirectory, permissions: access, model: effectiveModel, route: route,
                                                             userChromeGrant: userChromeGrant, mailGrant: mailGrant)
                guard ConversationIdentity.appID(for: session.nativeID, in: state, connection: session.connection) == nil else { throw ConversationIdentity.invalidStorage }
                try await setWakeupAuditSession(id, session, userJoined: true)
                loadedThreads.insert(id)
            }
            if !loadedThreads.contains(id), handoffContext == nil {
                try await client.resume(sessionForChat(id), projectPath: workingDirectory, permissions: access, route: route,
                                        kind: scheduledRun == nil ? .interactive : .scheduled, userChromeGrant: userChromeGrant,
                                        mailGrant: mailGrant, memoryGrant: self.memoryGrant(for: id, scheduled: scheduledRun != nil),
                                        // The same scope as the send below: another one stops this worker and starts a second.
                                        chatDirectory: chatDirectoryArguments(for: id, scheduled: scheduledRun != nil))
                loadedThreads.insert(id)
            }
            if let scheduledRun {
                jobLedger = try await jobStore.attach(scheduledRun, thread: id)
                try Task.checkCancellation()
                guard !schedulerStopping else { throw CancellationError() }
            }
            let planPrompt: String? = {
                guard scheduledRun == nil, handoffContext == nil, reviewChat == nil, !isWakeupAudit,
                      let planInvocation = HandoffPlanInvocation(text) else { return nil }
                let skillURL = Bundle.main.resourceURL?.appendingPathComponent("Skills/handoff-plan/SKILL.md")
                let markdown = skillURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
                return planInvocation.prompt(skillMarkdown: markdown)
            }()
            let authorPrompt = reviewChat.flatMap { crossReviews[$0]?.prompt } ?? planPrompt ?? text
            let auditedPrompt = auditLog.isEmpty ? authorPrompt : WakeupAuditLogNote.applying(log: auditLog, nonce: HandoffPlan.randomNonceHex12(), to: authorPrompt)
            var outgoing = afterInterrupt ? InterruptedTurnNote.applying(InterruptedTurnNote.text, to: auditedPrompt) : auditedPrompt
            // Before the launch arguments are built: a newly named chat attaches `inspect_chat` to this turn.
            if scheduledRun == nil && handoffContext == nil { noteChatReferences(chatID: id, text: text) }
            if let scheduledBrowserImport, scheduledRun != nil, state.browserEnabled == true {
                let session = try sessionForChat(id)
                try await ScheduledBrowserImport.installAsync(scheduledBrowserImport, session: session, browserEnabled: state.browserEnabled == true)
                if let resources = Bundle.main.resourceURL {
                    let limit = UserDefaults.standard.object(forKey: "parallelBrowserLimit") as? Int ?? 2
                    let preflight = await Task.detached {
                        await ScheduledBrowserImport.preflight(scheduledBrowserImport, session: session,
                            runtime: resources.appendingPathComponent("BrowserRuntime"), maxBrowsers: limit,
                            sourceIsRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").isEmpty })
                    }.value
                    AppLog.delivery.info("Scheduled sign-in preflight for chat \(id, privacy: .public): \(String(describing: preflight), privacy: .public)")
                    let tool = profile(newConnection)?.browserImportTool ?? "browser_import_session"
                    outgoing = ScheduledBrowserImport.applying(preflight, policy: scheduledBrowserImport, to: text, tool: tool)
                }
            }
            let jobNote = scheduledRun == nil ? chat(id)?.job?.pendingNote : nil
            if let jobNote { outgoing = ChatJobNote.applying(ChatJob.noteText(jobNote), to: outgoing) }
            var digestIDs: Set<String> = []
            if chat(id)?.isCoordinator == true, coordinator.trigger(for: localID) == .user {
                let digests = CoordinatorDigestOutbox(state.coordinatorDigestOutbox).pendingContext(coordinatorChatID: id)
                if let note = CoordinatorDigestContext.note(digests, backlogDecisions: autonomyBacklogGrooming.coordinatorDecisionSummaries()) {
                    outgoing = CoordinatorDigestContextNote.applying(note, to: outgoing)
                    digestIDs = Set(digests.map(\.digestID))
                }
            }
            if chat(id)?.isCoordinator == true, coordinator.trigger(for: localID) == .user, let note = coordinator.stateNote(for: localID) {
                outgoing = CoordinatorStateNote.applying(note, to: outgoing)
            }
            if chat(id)?.isCoordinator == true, let note = coordinator.note(for: localID) { outgoing = CoordinatorNote.applying(note, to: outgoing) }
            if origin == .coordinatorAutoReply {
                outgoing = CoordinatorMessageNote.applying(CoordinatorMessageNote.autoReplyText, to: outgoing)
            } else if origin == .coordinator {
                outgoing = CoordinatorMessageNote.applying(CoordinatorMessageNote.text, to: outgoing)
            }
            if mobileRemote.attachmentsEnabled, let chat = chat(id), state.remoteProjectIDs.contains(chat.projectID.uuidString) {
                await RemoteSlideArchive.shared.begin(chat: id, path: workingDirectory)
            }
            timing.mark("session")
            await checkpointTask?.value
            timing.mark("checkpoint")
            // Both records are on disk before the message can leave: after a crash the turn reads as unknown, and the
            // chat's history still shows who wrote the message.
            if origin.isCoordinator {
                let shown = TranscriptItem(id: localID, kind: "user", text: outgoing).text
                try await store.recordCoordinatorSent(.init(localID: localID, textSHA256: CoordinatorSentMessageRecord.sha256(shown),
                                                            coordinatorActionID: coordinatorActionID, origin: origin), threadID: id)
            }
            if let i = chatIndex(id) {
                inFlight = (id, state.chats[i].turnInFlightID)
                state.chats[i].turnInFlightID = localID
                try await store.save(state)
            }
            if let scheduledRun {
                try Task.checkCancellation()
                let scheduledConnection = try sessionForChat(id).connection
                guard !schedulerStopping,
                      let bound = jobLedger.runs.first(where: { $0.id == scheduledRun && $0.status.occupiesSlot }),
                      let definition = bound.quotaWait?.job ?? jobLedger.jobs.first(where: { $0.id == bound.jobID }),
                      let currentProject = state.projects.first(where: { $0.id == project.id }),
                      bound.executionPermissions == access,
                      definition.executionProfile(project: currentProject, catalog: roleCatalog, sharedRoots: sharedRoots) == access,
                      let admission = scheduledQuota.cached[scheduledConnection],
                      admission.accountID == bound.executionAccountID, admission.accountID != nil,
                      admission.context == agentState(scheduledConnection).descriptor?.context else {
                    throw ClientFailure(L10n.text("Условия фонового запуска изменились. Отправка отменена.", "Scheduled execution conditions changed. Delivery was cancelled."))
                }
            }
            if let handoffContext {
                guard !shuttingDown, !Task.isCancelled,
                      let chat = chat(id), !chat.isArchived, !isChangingChat(id), chat.route == route,
                      agentState(chat.nativeSession?.connection).descriptor?.context == handoffContext,
                      loadedThreads.contains(id), project == self.project(project.id),
                      dispatchModel(chat) == selectedModel, dispatchEffort(chat) == selectedEffort,
                      chat.permissions(in: project, catalog: roleCatalog, sharedRoots: sharedRoots) == handoffPermissions,
                      baseAccess == handoffPermissions else { throw ConversationIdentity.unavailable }
            }
            if let reviewChat, let review = crossReviews[reviewChat] {
                guard !shuttingDown, !Task.isCancelled, runs[id]?.stopRequested != true,
                      chatDirectoryArguments(for: id) != nil else { throw CancellationError() }
                let authorContext = agentState(author).descriptor?.context
                let activeAuthor = author
                review.start(review: { [weak self, weak review] request in
                    guard let self, let review else { throw CancellationError() }
                    return try await self.runPlanReview(request, author: activeAuthor, authorContext: authorContext,
                                                        chatID: id, review: review)
                }, onRoundFinished: { [weak self, weak review] round, outcome in
                    guard let self, let review else { return }
                    self.handleCrossReviewRoundFinished(chatID: id, review: review, round: round, outcome: outcome)
                })
            } else if reviewChat != nil { throw CancellationError() }
            let targetConnection = threadID.flatMap { connectionOfChat($0) } ?? newConnection
            let targetRoleID = chat(id)?.resolvedRole(in: project, catalog: roleCatalog).id ?? project.chatRole(roleCatalog).id
            let isInteractiveChat = scheduledRun == nil && chat(id)?.chatSearch != true && chat(id)?.isBatchIntegrator != true
            let codingWorkerTarget = codingWorkerTargetLabel(
                chatID: id,
                connection: targetConnection,
                project: project,
                roleID: targetRoleID,
                useSubagents: useSubagents,
                isInteractive: isInteractiveChat && chat(id)?.isStrictReader != true
            )
            let visualRouting = visualRoutingGuidance(
                connection: targetConnection,
                isCoordinator: chat(id)?.isCoordinator == true,
                useSubagents: useSubagents,
                isInteractive: isInteractiveChat,
                codingWorkerTarget: codingWorkerTarget
            )
            // Before the message leaves: the agent may call a tool before the send returns.
            coordinator.beginTurn(chatID: id, localID: localID)
            let submittedTurn: String?
            do {
                submittedTurn = try await client.send(outgoing, to: sessionForChat(id), projectPath: workingDirectory,
                                                          permissions: access, model: effectiveModel, effort: effectiveEffort,
                                                          advisor: modelCatalog(targetConnection)?.advisor(state.claudeAdvisor, effectiveModel),
                                                          kind: scheduledRun == nil ? .interactive : .scheduled, conversation: ConversationID(id),
                                                          chatDirectory: chatDirectoryArguments(for: id, scheduled: scheduledRun != nil), userChromeGrant: userChromeGrant,
                                                          mailGrant: mailGrant, memoryGrant: self.memoryGrant(for: id, scheduled: scheduledRun != nil),
                                                          useSubagents: useSubagents, skipVerifyBuild: skipVerifyBuild,
                                                          codingWorkerTarget: codingWorkerTarget,
                                                          visualRoutingGuidance: visualRouting)
            } catch { outcome = DeliveryOutcome(sendFailure: error); throw error }
            timing.mark("submit")
            timing.log("send.timing agent=\(targetConnection.agent.rawValue) chat=\(id) \(threadID == nil ? "new" : "existing")")
            // Set before the steps below: their failure must not read as "not sent".
            outcome = submittedTurn == nil ? .unknown : .accepted
            coordinator.confirmTurn(localID: localID, turnID: submittedTurn)
            if outcome == .accepted { markCoordinatorDigestsSent(digestIDs) }
            if isWakeupAudit, origin == .user { wakeups.resolveEvents(ofAudit: id) }
            if threadID == nil && scheduledRun == nil {
                generateChatTitle(id, firstMessage: text, model: effectiveModel, route: route)
            }
            if let scheduledRun {
                guard let turn = submittedTurn else { throw ClientFailure(L10n.text("Не получен ID запуска", "No turn ID received")) }
                jobLedger = try await jobStore.attach(scheduledRun, thread: id, turn: turn)
                if Task.isCancelled || schedulerStopping {
                    try await client.interrupt(sessionForChat(id), turn: turn)
                }
            }
            clearConnectionError()
            setDelivery(localID, phase: L10n.text("Отправлено", "Sent"))
            if let turn = submittedTurn, runs[id]?.running == true {
                runs[id, default: ChatRunState()].turnID = turn
                setTurnInFlight(turn, chatID: id)
                noteTurnPrompt(text, chatID: id, turnID: turn, origin: storedOrigin)
                if let completion = completedTurns[id + ":" + turn] {
                    let wasStopped = (completion.status == .cancelled) || (runs[id]?.stopRequested == true)
                    finishActiveTurn(threadID: id, turnID: turn, status: completion.status, hasError: completion.hasError)
                    Task { [weak self] in
                        await self?.evaluateHandoffPlanAutoAdvanceAfterTurn(
                            threadID: id,
                            status: completion.status,
                            hasError: completion.hasError,
                            wasStopped: wasStopped,
                            turnID: turn
                        )
                    }
                } else if runs[id]?.stopRequested == true {
                    await interruptThread(id, pauseOwner: queuePauseOwner(threadID: id) ?? .user)
                }
            }
            if origin.isCoordinator, let turn = submittedTurn {
                // Without its turn the record still matches by text.
                do { try await store.patchCoordinatorSentTurnID(threadID: id, localID: localID, turnID: turn) }
                catch { AppLog.delivery.error("Coordinator message record of chat \(id, privacy: .public) has no turn: \(error.localizedDescription, privacy: .public)") }
            }
            if let i = chatIndex(id) {
                state.chats[i].updated = Date()
                if let jobNote { state.chats[i].job?.markAnnounced(jobNote) }
                persist()
            }
        } catch {
            // The engine took the message, but a step after it failed: nobody may read this as a clean send.
            if outcome == .accepted { outcome = .unknown }
            // Nothing reached the new session, so the next message brings the log again.
            if outcome == .rejected, let threadID, let auditPlaceholder {
                loadedThreads.remove(threadID)
                try? await setWakeupAuditSession(threadID, auditPlaceholder, userJoined: nil)
            }
            let coordinatorTrigger = coordinator.abandonTurn(localID: localID)
            func keepCoordinatorTrigger() {
                if let coordinatorTrigger, let threadID { coordinator.registerTrigger(coordinatorTrigger, for: localID, chatID: threadID) }
            }
            // Only a definite "not sent" takes the marks back; an unclear outcome stays marked until a later turn ends.
            if outcome == .rejected, let inFlight {
                if origin.isCoordinator { try? await store.removeCoordinatorSent(threadID: inFlight.chat, localID: localID) }
                if chat(inFlight.chat)?.turnInFlightID == localID { setTurnInFlight(inFlight.previous, chatID: inFlight.chat) }
            }
            // The web and a project card tell the user what happened and never repeat a message by themselves.
            let answersCaller = localID.hasPrefix("local-user:remote:") || localID.hasPrefix("local-user:overview:")
            if let reviewChat {
                updateCrossReviewState(for: reviewChat) { $0.markInterrupted(reason: error.localizedDescription) }
                crossReviews.removeValue(forKey: reviewChat)?.stop()
            }
            checkpointTask?.cancel()
            turnCheckpoints.discardPending(chatID: checkpointChatID ?? runKey)
            let engineTurn = runs[runKey]?.turnID.flatMap { $0 == priorTurn ? nil : $0 }
            // The app is quitting and closed its connections under this send: the message waits in the persisted
            // queue and goes out on the next launch (the quit itself was judged idle before the send arrived).
            if shuttingDown, let threadID, scheduledRun == nil, handoffContext == nil, reviewChat == nil, !answersCaller {
                holdForRestart(QueuedMessage(id: localID, threadID: threadID, projectID: project.id, text: text,
                                             model: selectedModel, effort: selectedEffort,
                                             origin: storedOrigin, coordinatorActionID: coordinatorActionID), first: true)
                keepCoordinatorTrigger()
                if engineTurn == nil {
                    runs[runKey, default: ChatRunState()].running = false
                    runs[runKey, default: ChatRunState()].turnID = nil
                }
                return .queued
            }
            // The engine started a turn of its own while this send was in flight (Claude resuming after its background
            // tasks): that turn keeps the chat running. A definite rejection delivered nothing, so the message waits
            // in the queue for that turn to finish, exactly as if it had been sent while the chat was busy.
            if let engineTurn, let threadID, scheduledRun == nil, handoffContext == nil, reviewChat == nil, !answersCaller,
               (error as? AgentOperationFailure)?.rejection != nil {
                AppLog.delivery.notice("Engine turn \(engineTurn, privacy: .public) started in chat \(threadID, privacy: .public) during a send; message queued, nothing was delivered")
                items.removeAll { $0.id == localID }
                coordinator.remove(localID)
                state.queuedMessages = [QueuedMessage(id: localID, threadID: threadID, projectID: project.id, text: text,
                                                      model: selectedModel, effort: selectedEffort,
                                                      origin: storedOrigin, coordinatorActionID: coordinatorActionID)] + queuedMessages
                keepCoordinatorTrigger()
                releaseQueue(threadID)
                if afterInterrupt { runs[threadID, default: ChatRunState()].interruptedFor = localID }
                persist()
                return .queued
            }
            if let scheduledRun { await finishJob(scheduledRun, status: .uncertain, output: error.localizedDescription) }
            if !shuttingDown, let threadID, let ref = chat(threadID)?.handoffPlanRef {
                let control = handoffPlanControl(for: ref.planID)
                if control.autoAdvanceEnabled && control.pausedReason == nil {
                    pauseHandoffPlanAutoAdvance(planID: ref.planID, reason: .turnFailed)
                }
            }
            AppLog.delivery.error("Delivery unconfirmed for chat \(runKey, privacy: .public) (\(String(describing: outcome), privacy: .public)): \(error.localizedDescription, privacy: .public)")
            setDelivery(localID, phase: L10n.text("Доставка не подтверждена", "Delivery unconfirmed"))
            self.error = error.localizedDescription + L10n.text(" Сообщение не отправлено повторно.", " The message was not sent again.")
            pauseQueue(runKey, owner: .appError)
            // An engine-started turn still runs; only its own completion releases the chat.
            if engineTurn == nil {
                runs[runKey, default: ChatRunState()].running = false
                runs[runKey, default: ChatRunState()].turnID = nil
            }
            if let threadID, handoffContext != nil {
                updateDraft(chatID: threadID) { $0.isEmpty ? text : $0 }
            } else if visible && origin == .user && selectionGeneration == selection && !composer.hasText { composer.text = text }
        }
        return outcome
    }
    private func setWakeupAuditSession(_ id: String, _ session: AgentSessionReference, userJoined: Bool?) async throws {
        guard let index = chatIndex(id), state.chats[index].nativeSession != session else { return }
        state.chats[index].nativeSession = session; state.chats[index].userJoined = userJoined
        state.chats[index].route = .direct
        try await store.save(state, movingTranscriptOf: id, to: session)
    }
    func scheduledAgentReady(_ agent: AgentConnectionID) -> Bool {
        agentState(agent).connected && agentState(agent).authenticated
    }
    func deliverScheduled(_ job: ManagedJob, run: JobRun, project: Project, agent: AgentConnectionID) async -> DeliveryOutcome {
        do {
            let prompt = try job.browserExecutionPrompt() + "\n\n" + AttentionMarkers.instructions()
            return await deliver(text: prompt, project: project, threadID: nil, localID: "local-user:" + run.id.uuidString,
                          selectedModel: job.model, selectedEffort: job.effort, scheduledRun: run.id, scheduledRoute: job.route,
                          scheduledBrowserImport: job.browserSessionImport, scheduledAgent: agent, scheduledRole: job.role(project: project, catalog: roleCatalog),
                          scheduledAllowRemoteConnectors: job.allowsRemoteConnectors)
        } catch {
            await finishJob(run.id, status: .blocked, output: error.localizedDescription)
            return .rejected
        }
    }
    /// `completion` is the engine's own report; a caller that only repeats a known end passes none, so a failure counts once.
    /// `answer` is the turn's final answer when it is known.
    func finishActiveTurn(threadID: String?, turnID: String?, status: AgentExecutionOutcome, hasError: Bool, completion: AgentTurnCompletion? = nil,
                          answer: String? = nil) {
        guard let threadID, let turnID else { return }
        if let completion { autonomyIntake.turnFinished(chatID: threadID, completion: completion, stopRequested: runs[threadID]?.stopRequested == true) }
        completedTurns[threadID + ":" + turnID] = (status, hasError)
        refreshGitStatus(afterTurnIn: threadID)
        verificationObserver.turnEnded(in: threadID, stopped: status != .completed || hasError)
        browserAssist.checkDue = true
        if let run = jobLedger.runs.first(where: { $0.threadID == threadID && $0.status.active && $0.quotaWait?.suspendedTurnID != turnID && ($0.turnID == nil || $0.turnID == turnID) }) {
            let outcome: JobRunStatus = status == .uncertain ? .uncertain : status == .completed && !hasError ? .completed : status == .cancelled ? .interrupted : .failed
            let failure = completion.flatMap { $0.usageLimit == nil ? $0.error : "usage limit" }
            Task { await finishJob(run.id, status: outcome, turnReported: true, failure: failure) }
        }
        guard runs[threadID]?.turnID == turnID else { return }
        coordinator.finishTurn(chatID: threadID)
        if shouldKeepCrossReviewAliveAfterTurnEnd(chatID: threadID, outcome: status, hasError: hasError) {
            // Author ended its turn cleanly after submitting a round; keep the reviewer worker and
            // channel-3 folder alive until Switchboard wakes this chat with the round's result.
        } else {
            if crossReviews[threadID] != nil {
                let finalText = latestAnswers[threadID]
                updateCrossReviewState(for: threadID) { $0.markTurnEnded(outcome: status, hasError: hasError, finalMessage: finalText) }
            }
            stopCrossReview(threadID)
        }
        stopTurnProgress(for: threadID)
        endTurnStallWatch(chatID: threadID)
        runs[threadID, default: ChatRunState()].running = false
        runs[threadID, default: ChatRunState()].turnID = nil
        let wasStopRequested = runs[threadID]?.stopRequested == true
        runs[threadID, default: ChatRunState()].stopRequested = false
        if let i = chatIndex(threadID) {
            state.chats[i].updated = Date()
            state.chats[i].turnInFlightID = nil
            state.chats[i].restartInterruptedAt = nil
            state.chats[i].codingWorker?.interruptedByRestart = nil
            state.chats[i].lastTurnOutcome = status
            persist()
        }
        if let priority = runs[threadID]?.priorityMessageID, (status == .cancelled || status == .completed) && !hasError {
            releaseQueue(threadID)
            runs[threadID, default: ChatRunState()].interruptedFor = status == .cancelled ? priority : nil
        } else if status != .completed || hasError {
            // A requested stop already named its owner.
            if wasStopRequested { runs[threadID, default: ChatRunState()].queuePaused = true }
            else { pauseQueue(threadID, owner: status == .cancelled ? .user : .appError) }
        }
        runs[threadID, default: ChatRunState()].priorityMessageID = nil
        cleanTemporaryPhotos()
        if status == .completed && !hasError && !wasStopRequested {
            processCrossReviewRequests(for: threadID)
            processCodingWorkerRequests(for: threadID)
            recordCompletedCoordinatorChildChatIfNeeded(threadID)
        } else {
            discardCrossReviewRequests(for: threadID)
            discardCodingWorkerRequests(for: threadID)
        }
        // A chat that handed its work to a coding worker is judged after the turn the worker wakes.
        if hasChat(threadID), !isCodingWorkerActive(chatID: threadID), !checkTurnByAction(threadID, answer: answer) { scheduleTurnCheck(threadID) }
        reconcileCoordinatorDigests()
        planQueue.reconcile()
        reconcileAutonomyBacklogGrooming()
        scheduleQueue(threadID: threadID)
        retryPendingConnectsIfIdle()
    }
    private func setDelivery(_ id: String, phase: String) {
        if let index = items.firstIndex(where: { $0.id == id }) { items[index].phase = phase }
        coordinator.setPhase(id, phase)
    }
    func interrupt() async {
        recordUIAction(elementID: UIElementID.chatInterrupt, action: .cancel, category: .chat,
                       frictionSignal: .turnInterrupted, chatID: currentRunKey)
        await interruptThread(currentRunKey)
    }
    /// True when the idle chat stopped (last turn cancelled) and can be continued in one click.
    func canContinueStoppedChat(_ threadID: String) -> Bool {
        guard let chat = chat(threadID),
              chat.lastTurnOutcome == .cancelled,
              !chat.isArchived, !chat.isScheduledRecord, chat.takesMessages,
              chat.turnInFlightID == nil, chat.limitResume == nil,
              chat.crossReview?.status != .paused,
              !isBusy(threadID: threadID), !isSending(threadID: threadID),
              !isWorktreeMissing(forChat: threadID), !codingWorkerHoldsChat(threadID),
              !queuedMessages.contains(where: { $0.threadID == threadID }),
              !pending.contains(where: { $0.threadID == threadID }) else { return false }
        return true
    }
    /// True when the Continue button is both visible and ready to send immediately.
    func canSendContinueStoppedChat(_ threadID: String) -> Bool {
        canContinueStoppedChat(threadID) && !shuttingDown && chatConnected(threadID) && chatAuthenticated(threadID)
    }
    /// Resumes a stopped chat in one click without requiring the user to type a continuation message.
    @discardableResult
    func continueStoppedChat(_ threadID: String) async -> DeliveryOutcome {
        guard canSendContinueStoppedChat(threadID),
              let chat = chat(threadID), let project = project(chat.projectID) else { return .rejected }
        userActivityClock.recordLocalActivity()
        recordUIAction(elementID: UIElementID.chatContinueStopped, action: .click, category: .chat,
                       projectID: project.id, chatID: threadID)
        await cancelScheduledQuota(in: threadID)
        dropLimitResume(threadID)
        noteUserActivityInChatForHandoffPlan(threadID)
        noteUserJoined(threadID)
        noteCoordinatorUserTurn(threadID)
        if queuePauseOwner(threadID: threadID) == .coordinator { releaseQueue(threadID) }
        guard canSendContinueStoppedChat(threadID) else { return .rejected }
        let localID = "local-user:" + UUID().uuidString
        return await deliver(text: LimitResume.message(), project: project, threadID: threadID, localID: localID,
                             selectedModel: dispatchModel(chat), selectedEffort: dispatchEffort(chat), afterInterrupt: true)
    }
    /// Starts a job with this "done when" criterion, or changes the criterion of the open one. The agent receives it
    /// with the next message (`ChatJobNote`). Returns false for an empty criterion or an unknown chat.
    @discardableResult
    func setChatJob(_ chatID: String, doneWhen: String) -> Bool {
        guard let criterion = ChatJob.criterion(doneWhen),
              let i = chatIndex(chatID), !state.chats[i].isScheduledRecord, !state.chats[i].isWakeupAudit else { return false }
        if state.chats[i].job?.isActive == true { state.chats[i].job?.doneWhen = criterion }
        else { state.chats[i].job = ChatJob(doneWhen: criterion, announced: state.chats[i].job?.announced) }
        persist()
        return true
    }
    /// Closes the open job as done or cancelled. Cancelling also stops the chat's running turn.
    func closeChatJob(_ chatID: String, done: Bool) async {
        guard let i = chatIndex(chatID), state.chats[i].job?.isActive == true else { return }
        state.chats[i].job?.close(done: done)
        persist()
        if !done, isBusy(threadID: chatID) { await interruptThread(chatID) }
    }
    /// Returns whether the engine accepted the interruption of a running turn.
    @discardableResult
    func interruptThread(_ thread: String, pauseOwner: QueuePauseOwner = .user) async -> Bool {
        // Stopping a scheduled-run record stops its job; no engine turn exists to interrupt.
        if let runID = chat(thread)?.scheduledRecord {
            if let run = jobLedger.runs.first(where: { $0.id == runID && $0.status.active }) { await stopJob(run) }
            return false
        }
        if crossReviews[thread] != nil {
            updateCrossReviewState(for: thread) {
                $0.markInterrupted(reason: L10n.text("Ход остановлен пользователем. Прогресс и артефакты сохранены.",
                                                     "Turn stopped by user. Progress and artifacts are preserved."))
            }
        }
        stopCrossReview(thread)
        removeQueuedCrossReviewWakeups(chatID: thread)
        discardCrossReviewRequests(for: thread)
        stopCodingWorker(chatID: thread)
        runs[thread, default: ChatRunState()].priorityMessageID = nil
        runs[thread, default: ChatRunState()].interruptedFor = nil
        pauseQueue(thread, owner: pauseOwner)
        runs[thread, default: ChatRunState()].stopRequested = true
        guard let turn = runs[thread]?.turnID else { return false }
        do { try await clientForChat(thread).interrupt(sessionForChat(thread), turn: turn); return true }
        catch { self.error = error.localizedDescription; return false }
    }
    func generateChatTitle(_ id: String, firstMessage: String, model: String, route: RequestRoute) {
        // The title names the task; a note about who sent it is not part of the task.
        let firstMessage = SwitchboardNotes.stripped(firstMessage)
        let log = AppLog.chatTitle
        let connection = chat(id)?.nativeSession?.connection.agent.rawValue ?? "none"
        let skip: String? = !hasChat(id) ? "chat not found"
            : !supportsSummaries(id) ? "connection \(connection) does not support generation"
            : titleTasks[id] != nil ? "generation already running"
            : manuallyNamedChatIDs.contains(id) ? "chat was renamed manually" : nil
        if let skip { log.info("Skipped title for chat \(id, privacy: .public): \(skip, privacy: .public)"); return }
        let client: AgentClient
        do { client = try clientForChat(id) } catch {
            log.error("Skipped title for chat \(id, privacy: .public): no client: \(error.localizedDescription, privacy: .public)")
            return
        }
        let runner = AgentGenerationRunner(integration: client.integration)
        let environment = generationEnvironment(for: id, workspace: ".title-workspace")
        titleRunners[id] = runner
        log.info("Generating title for chat \(id, privacy: .public) on \(connection, privacy: .public), model \(model, privacy: .public)")
        titleTasks[id] = Task { [weak self] in
            guard let self else { return }
            defer { self.titleTasks[id] = nil; self.titleRunners[id] = nil }
            let started = Date()
            do {
                let title = try await runner.title(source: self.sessionForChat(id), firstMessage: firstMessage, model: model, route: route,
                    environment: environment)
                try Task.checkCancellation()
                guard let index = self.chatIndex(id) else {
                    log.info("Discarded title for chat \(id, privacy: .public): chat was removed")
                    return
                }
                self.state.chats[index].title = title
                self.persist()
                self.settleWorktreeBranch(id)
                log.info("Title ready for chat \(id, privacy: .public) in \(Date().timeIntervalSince(started), format: .fixed(precision: 1), privacy: .public)s")
            } catch is CancellationError {
                log.info("Title cancelled for chat \(id, privacy: .public)")
            } catch {
                let rejection = (error as? AgentOperationFailure)?.rejection.map { String(describing: $0) } ?? "none"
                log.error("Title failed for chat \(id, privacy: .public) after \(Date().timeIntervalSince(started), format: .fixed(precision: 1), privacy: .public)s, rejection \(rejection, privacy: .public): \(error.localizedDescription, privacy: .public)")
                // Use the local message so a provider failure never requires another request.
                guard !Task.isCancelled, !self.manuallyNamedChatIDs.contains(id),
                      let index = self.chatIndex(id),
                      AppLanguage.allCases.contains(where: { ChatTitle.placeholder(language: $0) == self.state.chats[index].title }),
                      let title = ChatTitle.fallback(from: firstMessage) else { return }
                self.state.chats[index].title = title
                self.persist()
                log.info("Used local fallback title for chat \(id, privacy: .public)")
            }
        }
    }

    private func cancelChatTitle(_ id: String) async {
        let task = titleTasks[id]
        task?.cancel()
        await titleRunners[id]?.stop()
        await task?.value
    }

    /// Shared by every `remoteSnapshot` call: the publication runs on every model change, once per running chat.
    static let remoteTimestampFormatter = ISO8601DateFormatter()
    func shutdown() async {
        // Each awaited phase is logged so a stalled quit names the phase that never returned.
        let log = AppLog.lifecycle
        func step(_ name: String) { log.notice("Shutdown step: \(name, privacy: .public)") }
        // First: a shutdown that is cut off later must not look like a crash of a new build.
        await autonomyBacklogExecutor.noteCleanQuit()
        autonomySelfCheck.abortForRestart()
        flushDeltas()
        coordinator.flushDraft()
        autonomyWatchdog.task?.cancel(); autonomyWatchdog.task = nil
        userActivityClock.stop()
        launchConnectTask?.cancel(); launchConnectTask = nil
        handoffReadyTask?.cancel(); handoffReadyTask = nil
        schedulerReadyTask?.cancel(); schedulerReadyTask = nil
        remoteReadyTask?.cancel(); remoteReadyTask = nil
        installationsReadyTask?.cancel(); installationsReadyTask = nil
        attentionReadyTask?.cancel(); attentionReadyTask = nil
        pullRequestsReadyTask?.cancel(); pullRequestsReadyTask = nil
        mailBrokerReadyTask?.cancel(); mailBrokerReadyTask = nil
        chromePolicyReadyTask?.cancel(); chromePolicyReadyTask = nil
        photoCleanupTask?.cancel(); photoCleanupTask = nil
        accountLimitsSharing.stop()
        coldOffloadControlWatcher?.cancel(); coldOffloadControlWatcher = nil
        step("cold sessions"); await stopColdSessionOffload()
        step("database backup"); await stopSQLiteBackups()
        step("mobile remote"); await mobileRemote.disable()
        step("direct remote"); await directRemote.disable(restarting: restartRequested)
        for slot in slots.values { slot.historyBackfillTask?.cancel() }
        activityCleanupTask?.cancel()
        stopAutoArchiveClock()
        stopTurnChecks()
        await stopCoordinatorAutomation()
        openChatHistoryTask?.cancel(); openChatHistoryTask = nil
        for task in historyRefreshTasks.values { task.cancel() }
        let archiveWorkers = Array(summaryWorkers.values)
        for worker in archiveWorkers { worker.cancel() }
        step("handoff")
        for id in Array(crossReviews.keys) {
            updateCrossReviewState(for: id) { $0.markInterruptedForRestart() }
        }
        for review in crossReviews.values { review.stop() }
        crossReviews.removeAll()
        stopAllCodingWorkersForShutdown()
        stopAllTurnProgress()
        stopAllTurnStallWatches()
        let titleIDs = Array(titleTasks.keys)
        let runners = agentIDs.compactMap { slots[$0]?.generationRunner }
        let shutdownChrome = Bundle.main.bundleURL.pathExtension == "app"
        step("prepare (titles: \(titleIDs.count), scheduler, summaries, chrome)")
        await withTaskGroup(of: Void.self) { group in
            for id in titleIDs { group.addTask { await self.cancelChatTitle(id) } }
            group.addTask { await self.stopScheduler() }
            group.addTask {
                await withTaskGroup(of: Void.self) { inner in
                    for runner in runners { inner.addTask { await runner.stop() } }
                }
                for worker in archiveWorkers { await worker.value }
            }
            if shutdownChrome { group.addTask { await UserChromeControl.shared.shutdownIfIdle() } }
            group.addTask { await MailBroker.shared.shutdown() }
        }
        for (_, continuation) in appApprovalContinuations { continuation.resume(returning: false) }
        appApprovalContinuations.removeAll()
        let clientSlots = agentIDs.compactMap { slots[$0] }
        step("connections")
        await withTaskGroup(of: Void.self) { group in
            for slot in clientSlots {
                let client = slot.client
                group.addTask { await client.stop() }
                slot.eventTask?.cancel()
            }
        }
        step("chat directory & event log")
        await withTaskGroup(of: Void.self) { group in
            group.addTask { _ = await ChatDirectory.flush(timeout: 1.0) }
            group.addTask { _ = await ChatEventLog.flush(timeout: 1.0) }
        }
        step("capability ledger"); await capabilityLedger.flush()
        step("ui action ledger"); await uiActionLedger.flush()
        step("autonomy ledger"); await autonomyIntake.flush()
        step("orphan processes"); await orphanProcesses.shutdown()
        hostHealthWatcher.stop()
        hostResourcesWatcher.stop()
        step("done")
    }
    func saveAgentChoice() { persist() }

    func selectAgent(_ agent: AgentConnectionID) {
        guard chatID == nil, !sending, isRegistered(agent), agentState(agent).installed else { return }
        // Browser profiles belong to one agent; a picked profile does not carry over.
        if state.defaultConnection != agent { newChatBrowserProfiles.removeAll() }
        state.defaultConnection = agent; persist()
        if !traits(agent).contains(.connectsAtLaunch) && !agentState(agent).connected { Task { await connect(agent) } }
    }
    /// The composer's sign-in button. A shared engine that is not connected connects first; its account may already be
    /// signed in. Others sign in at once (connecting on the way).
    func loginCurrentAgent() async {
        let id = currentAgent
        if agentState(id).connected || !traits(id).contains(.sharedEngine) { await login(id) } else { await connect(id) }
    }
    private func resetAgentState(_ agent: AgentConnectionID) {
        let ids = Set(state.chats.filter { $0.nativeSession?.connection == agent }.map(\.id))
        clearAgentInteractions(agent)
        publishAccountLimitsSnapshot()
        for id in ids {
            if crossReviews[id] != nil {
                updateCrossReviewState(for: id) {
                    $0.markInterrupted(reason: L10n.text("Соединение с агентом было сброшено. Прогресс и артефакты сохранены.",
                                                         "Agent connection reset. Progress and artifacts are preserved."))
                }
            }
            crossReviews.removeValue(forKey: id)?.stop()
            revokedReviewArguments[id] = nil
            stopTurnProgress(for: id)
            endTurnStallWatch(chatID: id)
            // A lost turn may have reached the engine, so its queue waits for the user. A queue that only waited keeps waiting.
            let run = runs[id], owner = state.queuePauseOwners?[id]
            let lostTurn = isChatBusy(id) || chat(id)?.turnInFlightID != nil
            runs[id] = !lostTurn && run?.queuePaused == false && owner == nil ? ChatRunState(queuePaused: false) : nil
            if lostTurn { pauseQueue(id, owner: owner ?? .appError) }
            loadedThreads.remove(id)
            invalidateCachedTranscript(id)
        }
        activity.clearRuns(ids)
    }
    private func clearAgentInteractions(_ agent: AgentConnectionID) {
        let actions = pending.filter { $0.interaction.session.connection == agent }
        removeActionNotices(actions); pending.removeAll { $0.interaction.session.connection == agent }
        refreshDockBadge()
    }
    // MARK: State persistence
    /// `persist()` calls within this delay share one write (a turn makes 2-3 of them).
    /// A write stores the whole state (megabytes), so a short delay keeps the disk busy during turns.
    static let persistDelay: Duration = .seconds(1)
    /// Tests shorten it.
    var persistDelay: Duration = WorkspaceModel.persistDelay
    private var persistTask: Task<Void, Never>?
    private var persistWriting = false
    private var persistDirty = false
    /// Writes the coalesced persistence issued; tests count them.
    private(set) var persistWrites = 0
    /// Replaces `store.save` for coalesced writes; tests slow it down or record the written snapshots.
    var persistWriter: (@MainActor (SavedState) async throws -> Void)?

    /// Schedules a save of the latest state. One pending task per model: calls within `persistDelay` share one
    /// write, and a call during a running write queues exactly one follow-up. Every write takes `state` as it is
    /// at write time, so an older snapshot never overwrites a newer one. `flushPersist()` writes now (quit path).
    func persist() {
        persistDirty = true
        for id in queueWaitStates.keys where !queuedMessages.contains(where: { $0.threadID == id }) { updateQueueWait(id) }
        publishCoordinatorState()
        guard persistTask == nil else { return }
        persistTask = Task {
            // flushPersist cancels only this delay; the write itself never checks for cancellation.
            try? await Task.sleep(for: persistDelay)
            await writePendingState()
        }
    }
    private func writePendingState() async {
        persistWriting = true
        defer { persistWriting = false; persistTask = nil }
        while persistDirty {
            persistDirty = false
            let snapshot = state
            persistWrites += 1
            do {
                if let persistWriter { try await persistWriter(snapshot) } else { try await store.save(snapshot) }
            } catch { self.error = error.localizedDescription }
        }
    }
    /// Writes the pending state now and returns after the write (and its follow-up, if one was requested meanwhile).
    func flushPersist() async {
        guard let task = persistTask else { return }
        if !persistWriting { task.cancel() }
        await task.value
    }

    /// Every event of every registered connection, tagged with the connection it came from.
    func receive(_ event: AgentEvent, from id: AgentConnectionID) async {
        let thread = event.session.flatMap { appID(for: $0) }
        if event.session != nil && thread == nil {
            if case .interaction(let request) = event.payload { await client(id)?.rejectInteraction(request.id) }
            return
        }
        // The engine still reports while it stops a chat that is being deleted; that must not bring back activity, approvals or logs.
        if let thread, deletingChatIDs.contains(thread) {
            if case .interaction(let request) = event.payload { await client(id)?.rejectInteraction(request.id) }
            return
        }
        // A plan update is the turn's plan item: recorded, shown and carried over history reloads like any other item.
        if case .plan(let turn, let plan) = event.payload {
            guard let thread, let turn = turn ?? runs[thread]?.turnID else { return }
            let item = plan.transcriptItem(turn: turn, agentName: agentName(id))
            await receive(AgentEvent(session: event.session, payload: .item(item)), from: id)
            return
        }
        defer {
            mobileRemote.observe(event, thread: thread)
            directRemote.observe(event, thread: thread)
        }
        let traits = traits(id), name = agentName(id)
        switch event.payload {
        case .descriptor(let descriptor):
            if agentState(id).descriptor?.context != descriptor.context { agentStates[id]?.models = []; clearLimits(id) }
            agentStates[id]?.descriptor = descriptor
        case .interaction(let request):
            guard let thread else { await client(id)?.rejectInteraction(request.id); return }
            let action = PendingAction(interaction: request, threadID: thread)
            if !pending.contains(where: { $0.id == action.id }) {
                pending.append(action)
                recordPresentedInteraction(action)
                announcePendingAction(action)
            }
        case .interactionsReset:
            clearAgentInteractions(id)
        case .capability(let record):
            guard let thread, let chat = chat(thread),
                  let project = state.projects.first(where: { $0.id == chat.projectID }) else { return }
            let role = chat.resolvedRole(in: project, catalog: roleCatalog)
            let run = jobLedger.runs.first { $0.threadID == thread && $0.status.active }?.id
            // The ledger names the agent by its job engine value ("codex", "claude").
            let agent = profile(event.session?.connection ?? id)?.engine.rawValue ?? id.agent.rawValue
            let decision = CapabilityDecision(chatID: thread, runID: run, projectID: project.id, roleID: role.id,
                                              agent: agent, record: record, audit: runningProfile(role.profile, agent: id).audit)
            Task { [capabilityLedger] in await capabilityLedger.record(decision) }
            autonomyIntake.capabilityUsed(record, chatID: thread)
        case .accountChanged(let issue):
            scheduledQuota.cached[id] = nil
            if let engine = profile(id)?.engine {
                for run in jobLedger.runs where run.engine == engine && run.status == .waitingForQuota {
                    await finishJob(run.id, status: .interrupted, output: L10n.text("Аккаунт изменился; ожидание отменено.", "The account changed; quota wait cancelled."))
                }
            }
            if traits.contains(.sharedEngine) {
                // Titles of this connection's chats (and of chats no registered connection owns) ran on the old account.
                for (chatID, task) in titleTasks {
                    let owner = chat(chatID)?.nativeSession?.connection
                    if owner == id || !isRegistered(owner) { task.cancel() }
                }
            }
            agentStates[id]?.models = []; clearLimits(id); forgetCoordinatorQuota(id); resetAgentState(id)
            await interruptSummaries(id, issue: L10n.text("Аккаунт изменился. Проверь итог перед новым запуском.", "The account changed. Review the summary before starting again."))
            if traits.contains(.sharedEngine), let engine = profile(id)?.engine {
                for run in jobLedger.runs where run.engine == engine && run.status.active {
                    await finishJob(run.id, status: .uncertain, output: L10n.text("Аккаунт изменился; запуск не повторён.", "The account changed; the run was not retried."))
                }
            }
            if let issue { error = issue }
            await refreshAccount(id)
        case .limitsChanged: await refreshLimits(id, quiet: true)
        case .disconnected:
            flushDeltas()
            slots[id]?.historyBackfillTask?.cancel()
            if traits.contains(.sharedEngine) {
                // Every chat of the engine lost its turn: running scheduled runs end as uncertain and nothing is resent.
                openChatHistoryTask?.cancel(); openChatHistoryTask = nil
        for task in historyRefreshTasks.values { task.cancel() }
                agentStates[id]?.descriptor = nil; agentStates[id]?.models = []
                agentStates[id]?.connected = false
                if let engine = profile(id)?.engine {
                    for run in jobLedger.runs where run.engine == engine && run.status.active {
                        await finishJob(run.id, status: .uncertain, output: L10n.text("Соединение потеряно; повторной отправки не было.", "Connection lost; the task was not sent again."))
                    }
                }
                resetAgentState(id)
                agentStates[id]?.connected = false
                error = Self.disconnectedNotice(name)
            } else {
                resetAgentState(id)
                agentStates[id]?.connected = false; agentStates[id]?.authenticated = false; clearLimits(id)
                await interruptSummaries(id, issue: L10n.text("\(name) отключился. Итог не повторён автоматически.", "\(name) disconnected. The summary was not retried automatically."))
            }
        case .diagnostic(let message):
            error = message
            if let thread { ChatEventLog.append(chat: thread, kind: "diagnostic", text: message) }
        case .warning(let message):
            warning = message
            if let thread { ChatEventLog.append(chat: thread, kind: "warning", text: message) }
        case .resolved(let requestID):
            let resolved = pending.filter { $0.interaction.id == requestID && $0.threadID == thread }
            pending.removeAll { action in resolved.contains { $0.id == action.id } }
            removeActionNotices(resolved)
            refreshDockBadge()
        case .usage(let turn, let total, let snapshot):
            if let id = thread {
                observeTurnActivityUsage(turnID: turn, total: total, snapshot: snapshot, chatID: id)
                if let turn, let total {
                    let key = id + ":" + turn
                    // No baseline is assumed when attaching to a running turn.
                    if turnTokens[key] == nil { turnTokens[key] = ResponseTokenTracker(baseline: nil) }
                    turnTokens[key]?.observe(total)
                    tokenTotals[id] = total
                    // Some engines deliver the final usage notification after turn/completed.
                    if completedTurns[key] != nil,
                       var timing = try? await store.loadTimings(threadID: id)[turn] {
                        timing.tokens = turnTokens[key]?.result
                        if id == chatID, let index = items.lastIndex(where: { $0.kind == "assistant" && $0.turnID == turn }) {
                            items[index].timing = timing
                        }
                        try? await store.saveTiming(threadID: id, turnID: turn, timing: timing)
                    }
                } else if let total {
                    // A turn-less report is the engine's cumulative baseline before a turn starts.
                    tokenTotals[id] = total
                }
                // Turn-start and wake reports carry no request time; the cache age stays from the last call.
                var snapshot = snapshot
                if snapshot.lastRequestAt == nil, let previous = usage[id] {
                    snapshot.lastRequestAt = previous.lastRequestAt
                    snapshot.cacheTTL = snapshot.cacheTTL ?? previous.cacheTTL
                }
                // Message deltas often repeat the previous values; an identical snapshot must not redraw the window or write to SQLite.
                if usage[id] != snapshot {
                    usage[id] = snapshot
                    try? await store.saveUsage(threadID: id, snapshot: snapshot)
                }
            }
        case .started(let turn):
            if let thread,
               completedTurns[thread + ":" + turn] == nil {
                if turnStarts[thread + ":" + turn] == nil {
                    recordTurnBranch(threadID: thread)
                    ChatEventLog.append(chat: thread, kind: "turn", text: "Turn \(turn) started")
                }
                turnStarts[thread + ":" + turn] = turnStarts[thread + ":" + turn] ?? Date()
                if turnTokens[thread + ":" + turn] == nil {
                    turnTokens[thread + ":" + turn] = ResponseTokenTracker(baseline: tokenTotals[thread])
                }
                // One publication for the whole change, and none when nothing changed.
                var run = runs[thread] ?? ChatRunState()
                run.running = true; run.turnID = turn
                if runs[thread] != run { runs[thread] = run }
                activity.setStatus(nil, for: thread)
                if backgroundWaits[thread] != nil { backgroundWaits[thread] = nil }
                cancelTurnCheck(thread)
                refreshDockBadge()
                noteTurnStarted(chatID: thread, turnID: turn)
                beginTurnStallWatch(chatID: thread, turnID: turn)
                beginTurnProgress(chatID: thread, turnID: turn, connection: id, startedAt: turnStarts[thread + ":" + turn] ?? Date())
            }
        case .completed(let completion):
            flushDeltas()
            let turnID = completion.id
            var announce: (() -> Void)?, answer: String?
            if let threadID = thread,
               notifiedTurns.insert(threadID + ":" + turnID).inserted {
                let observed = ResponseTiming(startedAt: turnStarts.removeValue(forKey: threadID + ":" + turnID), completedAt: Date(),
                                              tokens: turnTokens[threadID + ":" + turnID]?.result)
                let timing = completion.timing(fallback: observed)
                if threadID == chatID, let index = items.lastIndex(where: { $0.kind == "assistant" && $0.turnID == turnID }) { items[index].timing = timing }
                try? await store.saveTiming(threadID: threadID, turnID: turnID, timing: timing)
                recordTurnChanges(chatID: threadID, turnID: turnID)
                let status = completion.status
                ChatEventLog.append(chat: threadID, kind: "turn", text: "Turn \(turnID) finished: \(status.rawValue)"
                                    + (completion.hasError ? ", error: " + (completion.error ?? "-") : ""))
                let title = completion.hasError || (status != .completed && status != .cancelled) ? L10n.text("Ошибка в разговоре", "Conversation error") : status == .cancelled ? L10n.text("Ответ остановлен", "Response stopped") : L10n.text("Ответ готов", "Response ready")
                let completionID = "turn:" + threadID + ":" + turnID
                answer = recordRecap(threadID: threadID, failed: completion.hasError || (status != .completed && status != .cancelled), error: completion.error)
                if !(await suspendScheduledQuota(threadID: threadID, completion: completion)) {
                    noteLimitStop(threadID: threadID, completion: completion)
                }
                // The answer in a wakeup log is read where it was asked.
                if chat(threadID)?.isWakeupAudit != true {
                    announce = { [self] in
                        recordUnreadCompletion(threadID: threadID, completionID: completionID)
                        postNotice(threadID: threadID, title: title, identifier: completionID, completionID: completionID,
                                   body: chat(threadID)?.recap)
                        mobileRemote.postPush(thread: threadID, id: completionID,
                            subject: completion.hasError || (status != .completed && status != .cancelled) ? .turnFailed : status == .cancelled ? .turnStopped : .turnReady,
                            text: chat(threadID)?.recap)
                    }
                }
                // The turn handed its work to a coding worker: the chat is not finished yet.
                let delegated = status == .completed && !completion.hasError
                    && (isCodingWorkerActive(chatID: threadID) || CodingWorkerInbox.hasPendingRequest(chatID: threadID, root: codingWorkerInboxRoot))
                if !delegated { announce?(); announce = nil }
            }
            let wasStopped = (completion.status == .cancelled) || (thread.flatMap { runs[$0]?.stopRequested } == true)
            finishActiveTurn(threadID: thread, turnID: turnID,
                             status: completion.status, hasError: completion.hasError, completion: completion, answer: answer)
            // A refused request started no worker, so the turn did finish the chat's work.
            if let thread, !isCodingWorkerActive(chatID: thread) { announce?() }
            if let thread {
                refreshHistoryAfterTurn(thread)
                Task { [weak self] in
                    await self?.evaluateHandoffPlanAutoAdvanceAfterTurn(
                        threadID: thread,
                        status: completion.status,
                        hasError: completion.hasError,
                        wasStopped: wasStopped,
                        turnID: turnID
                    )
                }
            }
            let resolved = pending.filter { $0.threadID == thread && $0.interaction.turn == turnID }
            if !resolved.isEmpty {
                pending.removeAll { action in resolved.contains { $0.id == action.id } }
                removeActionNotices(resolved)
            }
            refreshDockBadge()
            if completion.hasError { error = completion.error ?? L10n.text("Задача завершилась с ошибкой", "The task failed") }
        case .item(let incoming):
            var item = incoming
            if item.agentName == nil, !name.isEmpty { item.agentName = name }
            if item.createdAt == nil, item.kind == "user" || item.kind == "assistant" {
                item.createdAt = item.timing?.completedAt ?? Date()
            }
            if let thread {
                historyEventRevisions[thread, default: 0] += 1
                invalidateCachedTranscript(thread)
                observeTurnProgressItem(item, chatID: thread)
                observeTurnActivityItem(item, chatID: thread)
            }
            if let thread, item.kind == "assistant", !item.text.isEmpty { latestAnswers[thread] = item.text }
            if let thread, let source = event.session {
                do { try await store.recordTranscriptItem(item, conversationID: thread, source: source) }
                catch { self.error = error.localizedDescription }
            }
            if let thread, let transcript = coordinator.transcript(of: thread) { transcript.flush(); transcript.merge(item) }
            guard thread == chatID else { return }
            flushDeltas()
            transcript.merge(item)
        case .delta(let turn, let id, let text):
            if let thread {
                historyEventRevisions[thread, default: 0] += 1
                invalidateCachedTranscript(thread)
                observeTurnProgressDelta(text, turnID: turn, chatID: thread)
                observeTurnActivityDelta(turnID: turn, chatID: thread)
            }
            if let thread { coordinator.transcript(of: thread)?.enqueue(id: id, text: text, turn: turn) { $0.agentName = name } }
            guard thread == chatID else { return }
            transcript.enqueue(id: id, text: text, turn: turn) { $0.agentName = name }
        case .status(let turn, let text):
            guard let thread, let run = runs[thread], run.running, turn == nil || run.turnID == turn else { return }
            // Claude repeats the status on every content block; identical text must not publish.
            activity.setStatus(text, for: thread)
            observeTurnActivityStatus(turnID: turn, chatID: thread)
        case .background(let tasks):
            guard let thread else { return }
            let count = tasks > 0 ? tasks : nil
            if backgroundWaits[thread] != count {
                backgroundWaits[thread] = count
                ChatEventLog.append(chat: thread, kind: "background", text: count.map { "Waiting for \($0) background task(s) after the turn" } ?? "Background wait ended")
            }
        case .subagents(let list):
            guard let thread else { return }
            let agents = list.isEmpty ? nil : list
            if subagents[thread] != agents { subagents[thread] = agents }
            // A marked sub-agent that reported again loses its mark at once; the loop runs while any sub-agent does.
            if stalledSubagents[thread] != nil { markStalledSubagents(thread) }
            if list.contains(where: { $0.status == .running }) { startSubagentWatch() }
        case .backgroundTasks(let list):
            guard let thread else { return }
            let tasks = list.isEmpty ? nil : list
            if backgroundTasks[thread] != tasks { backgroundTasks[thread] = tasks }
            // A marked task that made progress or ended loses its mark at once; the loop runs while any task does.
            if activity.stalledBackgroundTasks[thread] != nil { markStalledBackgroundTasks(thread) }
            if list.contains(where: { $0.status == .running }) { startBackgroundTaskWatch() }
        case .commands(let list):
            guard let thread else { return }
            sessionCommands[thread] = list
        case .configOptions(let options):
            // A session-models agent lists the models its sessions report.
            if traits.contains(.sessionModels), options.contains(where: { $0.category == .model }) { await refreshModels(id) }
            guard let thread else { return }
            sessionConfigOptions[thread] = options
        case .sessionTitle(let raw):
            let title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let thread, !title.isEmpty, !manuallyNamedChatIDs.contains(thread),
                  let index = chatIndex(thread),
                  state.chats[index].title != title else { return }
            state.chats[index].title = title
            persist()
            settleWorktreeBranch(thread)
        case .plan: break // Converted to an item above.
        }
    }
    private func flushDeltas() { transcript.flush(); coordinator.transcript.flush() }

    /// Calls `handler` with the property name on every `@Published` write (each one is an `objectWillChange`), for the
    /// `model.publish` signpost (`PerfSignposts`) and the publication probes. Lives here because `runs` is private.
    func observePublications(_ handler: @escaping @MainActor (String) -> Void) -> [AnyCancellable] {
        func watch<P: Publisher>(_ publisher: P, _ name: String) -> AnyCancellable where P.Failure == Never {
            publisher.dropFirst().sink { _ in MainActor.assumeIsolated { handler(name) } }
        }
        return [
            watch($configuringBrowserChats, "configuringBrowserChats"), watch($newChatBrowserProfiles, "newChatBrowserProfiles"),
            watch($newChatRoles, "newChatRoles"), watch($newChatAddOns, "newChatAddOns"), watch($newChatWorkspaces, "newChatWorkspaces"), watch($creatingWorktree, "creatingWorktree"),
            watch($runningBrowserChats, "runningBrowserChats"),
            watch($composerFocusRequest, "composerFocusRequest"), watch($state, "state"), watch($projectID, "projectID"),
            watch($chatID, "chatID"), watch($showingArchive, "showingArchive"), watch($archiveViewingChat, "archiveViewingChat"),
            watch($archiveSummaries, "archiveSummaries"),
            watch($activeArchiveSummaries, "activeArchiveSummaries"), watch($localHistoryNotice, "localHistoryNotice"),
            watch($pending, "pending"), watch($restartWaitingChatIDs, "restartWaitingChatIDs"),
            watch($draftEffort, "draftEffort"), watch($newChatModelChoices, "newChatModelChoices"), watch($agentStates, "agentStates"), watch($isBootstrapping, "isBootstrapping"),
            watch($runs, "runs"), watch($stoppingTasks, "stoppingTasks"), watch($deletingChatIDs, "deletingChatIDs"),
            watch($archivingChatIDs, "archivingChatIDs"), watch($loadingChat, "loadingChat"), watch($error, "error"),
            watch($queueEdit, "queueEdit"), watch($notificationStatus, "notificationStatus"),
            watch($notificationsAllowed, "notificationsAllowed"), watch($documentExpanded, "documentExpanded"),
        ]
    }
}

