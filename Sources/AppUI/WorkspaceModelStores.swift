import Combine
import Foundation
import Observation
import AppCore

/// Auto-advance countdowns for handoff plans (ticks every 1 s while active).
/// Kept in its own `@Observable` store so countdown ticks only re-render views that display them
/// instead of firing `WorkspaceModel.objectWillChange` across the entire window.
@MainActor @Observable final class HandoffPlanCountdownStore {
    private(set) var countdowns: [String: HandoffPlanAutoAdvanceCountdown] = [:]
    @ObservationIgnored let changes = PassthroughSubject<Void, Never>()
    @ObservationIgnored var recoveringAutoAdvancePlanIDs: Set<String> = []

    func replace(_ value: [String: HandoffPlanAutoAdvanceCountdown]) {
        guard countdowns != value else { return }
        countdowns = value
        Perf.event("handoffCountdown.publish", "countdowns")
        changes.send()
    }
}

/// Settings proposals, handoff proposals, and handoff plans waiting on or tracked by the user.
/// Kept in its own `@Observable` store so inbox refreshes only update views that read them.
@MainActor @Observable final class ProposalsStore {
    private(set) var settingsProposals: [SettingsProposalReview] = []
    private(set) var settingsProposalBoundaryNotes: [String: [SettingsProposalBoundaryNote]] = [:]
    private(set) var handoffProposals: [HandoffProposal] = []
    private(set) var launchingHandoffProposalIDs: Set<String> = []
    private(set) var handoffPlans: [HandoffPlan] = []
    /// The last logged state of the plans, so a refresh logs only what changed.
    @ObservationIgnored var loggedHandoffPlanLines: Set<String> = []
    /// The completed plans behind the last logged lines, with their controls.
    @ObservationIgnored var loggedCompletedPlans: (plans: [HandoffPlan], controls: [String: HandoffPlanControl]?, lines: [String])?
    /// Tracked revision bumped whenever `settingsProposals` or `handoffProposals` changes,
    /// allowing memoized `WorkspaceModel.attentionChats` to stay O(1) while preserving Observation tracking.
    private(set) var attentionInputsRevision: UInt64 = 0
    /// Tracked revision bumped whenever `handoffPlans` changes, for the memoized Overview plans.
    private(set) var handoffPlansRevision: UInt64 = 0
    @ObservationIgnored let changes = PassthroughSubject<Void, Never>()

    func replaceSettingsProposals(_ value: [SettingsProposalReview]) {
        guard settingsProposals != value else { return }
        settingsProposals = value
        attentionInputsRevision &+= 1
        changed("settingsProposals")
    }

    func replaceSettingsProposalBoundaryNotes(_ value: [String: [SettingsProposalBoundaryNote]]) {
        guard settingsProposalBoundaryNotes != value else { return }
        settingsProposalBoundaryNotes = value
        changed("settingsProposalBoundaryNotes")
    }

    func replaceHandoffProposals(_ value: [HandoffProposal]) {
        guard handoffProposals != value else { return }
        handoffProposals = value
        attentionInputsRevision &+= 1
        changed("handoffProposals")
    }

    func replaceLaunchingHandoffProposalIDs(_ value: Set<String>) {
        guard launchingHandoffProposalIDs != value else { return }
        launchingHandoffProposalIDs = value
        changed("launchingHandoffProposalIDs")
    }

    func replaceHandoffPlans(_ value: [HandoffPlan]) {
        guard handoffPlans != value else { return }
        handoffPlans = value
        handoffPlansRevision &+= 1
        changed("handoffPlans")
    }

    private func changed(_ name: StaticString) {
        Perf.event("proposals.publish", "\(name)")
        changes.send()
    }
}

/// What the common Overview page or a project's page shows: its tiles, the page of one category, or the backlog.
enum OverviewTab: Hashable { case home, category(OverviewCategory), backlog }

/// UI attention state (important messages ledger, notices, unread response anchors, the window's mode and the Overview page).
/// Distinct from `AppCore.AttentionStore` (the disk persistence actor).
@MainActor @Observable final class WorkspaceAttentionStore {
    enum FollowUpAttentionClearance: Equatable { case clean, blocked }

    private(set) var attention = AttentionLedger()
    private(set) var openAttentionCount = 0
    private(set) var notices: [AppNotice] = []
    /// Tracked revision bumped whenever `notices` changes so memoized `attentionNotices` stays Observation-tracked.
    private(set) var noticesRevision: UInt64 = 0
    private(set) var unreadResponseItems: [String: String] = [:]
    /// Whether a user-joined chat's latest follow-up turn finished cleanly without `BLOCKER:` markers.
    @ObservationIgnored var followUpAttentionClearance: [String: FollowUpAttentionClearance] = [:]
    /// `WorkspaceModel.boot` opens Overview.
    private(set) var mode = WorkspaceMode.chats
    /// Overview shows its own page, not a chat, the schedule or the archive in its place; true only in Overview.
    private(set) var showingAttention = false
    /// The project whose page Overview shows; nil shows the tiles of all projects.
    var overviewProjectID: UUID?
    /// That project's page shows its plan archive.
    var overviewShowingPlanArchive = false
    /// Projects whose tile shows all its chats. In memory only, so tiles are collapsed after an app restart.
    var expandedOverviewTileIDs: Set<UUID> = []
    /// Handoff plans that list their steps; in memory only, like the tiles.
    var expandedOverviewPlanIDs: Set<String> = []
    /// What the user settled on the Overview page within the last hour; `WorkspaceModel.overviewRecentDone` adds the important messages.
    private(set) var recentDone: [OverviewDoneEntry] = []
    /// Of the common page or of the project's page, whichever is shown.
    var overviewTab = OverviewTab.home
    @ObservationIgnored let changes = PassthroughSubject<Void, Never>()

    func replaceAttention(_ value: AttentionLedger) {
        guard attention != value else { return }
        attention = value
        let nextOpen = value.items.filter(\.isOpen).count
        if openAttentionCount != nextOpen { openAttentionCount = nextOpen }
        changed("attention")
    }

    func replaceNotices(_ value: [AppNotice]) {
        guard notices != value else { return }
        notices = value
        noticesRevision &+= 1
        changed("notices")
    }

    func replaceUnreadResponseItems(_ value: [String: String]) {
        guard unreadResponseItems != value else { return }
        unreadResponseItems = value
        changed("unreadResponseItems")
    }

    func recordDone(_ entry: OverviewDoneEntry) {
        recentDone = [entry] + recentDone.filter { $0.isRecent(now: entry.at) }
    }

    func replaceShowingAttention(_ value: Bool) {
        guard showingAttention != value else { return }
        showingAttention = value
        if value { mode = .overview }
        changed("showingAttention")
    }

    func enterChats() {
        guard mode != .chats else { return }
        mode = .chats; showingAttention = false
        changed("mode")
    }

    private func changed(_ name: StaticString) {
        Perf.event("attention.publish", "\(name)")
        changes.send()
    }
}

/// Scheduled-jobs UI state (`JobLedger`, scheduler readiness, selection, and Schedule page toggle).
/// Kept in its own `@Observable` store so periodic scheduler ticks never broadcast `WorkspaceModel.objectWillChange`.
@MainActor @Observable final class JobsStore {
    private(set) var jobLedger = JobLedger()
    private(set) var schedulerReady = false
    /// Why the scheduler stopped; both are nil while it is ready and before its first start.
    private(set) var schedulerError: String?
    private(set) var schedulerErrorKind: RemoteSchedulerState.ErrorKind?
    private(set) var selectedScheduledJobID: String?
    private(set) var showingJobs = false
    @ObservationIgnored let changes = PassthroughSubject<Void, Never>()

    func replaceJobLedger(_ value: JobLedger) {
        guard jobLedger != value else { return }
        jobLedger = value
        changed("jobLedger")
    }

    func replaceSchedulerReady(_ value: Bool) {
        guard schedulerReady != value else { return }
        schedulerReady = value
        if value { schedulerError = nil; schedulerErrorKind = nil }
        changed("schedulerReady")
    }

    func failScheduler(_ error: Error) {
        let message = error.localizedDescription, kind = RemoteSchedulerState.ErrorKind(error)
        guard schedulerReady || schedulerError != message || schedulerErrorKind != kind else { return }
        schedulerReady = false; schedulerError = message; schedulerErrorKind = kind
        changed("schedulerError")
    }

    /// `ScheduledQuotaState.checking` is not observable, so its owner reports the change.
    func noteQuotaChecking() { changed("quotaChecking") }

    func replaceSelectedScheduledJobID(_ value: String?) {
        guard selectedScheduledJobID != value else { return }
        selectedScheduledJobID = value
        changed("selectedScheduledJobID")
    }

    func replaceShowingJobs(_ value: Bool) {
        guard showingJobs != value else { return }
        showingJobs = value
        changed("showingJobs")
    }

    private func changed(_ name: StaticString) {
        Perf.event("jobs.publish", "\(name)")
        changes.send()
    }
}

/// Narrow `@Observable` slice read by `ChatHistoryView`, decoupling it from `WorkspaceModel.objectWillChange`
/// so unrelated `@Published` writes (errors, effort, browser state, archive summaries, etc.) do not re-render the transcript.
@MainActor @Observable final class ChatHistoryState {
    private(set) var projectID: UUID?
    private(set) var chatID: String?
    private(set) var runKey = ""
    private(set) var loadingChat = false
    private(set) var busy = false
    private(set) var workingSince: Date?
    private(set) var unreadCompletionID: String?
    private(set) var workingDirectory: String?
    private(set) var projectName = ""
    private(set) var chatIsArchived = false

    func sync(projectID: UUID?, chatID: String?, runKey: String, loadingChat: Bool,
              busy: Bool, workingSince: Date?, unreadCompletionID: String?,
              workingDirectory: String?, projectName: String, chatIsArchived: Bool) {
        if self.projectID != projectID { self.projectID = projectID }
        if self.chatID != chatID { self.chatID = chatID }
        if self.runKey != runKey { self.runKey = runKey }
        if self.loadingChat != loadingChat { self.loadingChat = loadingChat }
        if self.busy != busy { self.busy = busy }
        if self.workingSince != workingSince { self.workingSince = workingSince }
        if self.unreadCompletionID != unreadCompletionID { self.unreadCompletionID = unreadCompletionID }
        if self.workingDirectory != workingDirectory { self.workingDirectory = workingDirectory }
        if self.projectName != projectName { self.projectName = projectName }
        if self.chatIsArchived != chatIsArchived { self.chatIsArchived = chatIsArchived }
    }
}
