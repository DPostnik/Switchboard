import Foundation
import AppCore

/// A chat on the Overview page with its state.
struct OverviewChat: Identifiable, Equatable {
    let chat: Chat
    let state: ChatState
    var id: String { chat.id }
    var isWaiting: Bool { if case .waiting = state { true } else { false } }
    /// A finished answer the user has not opened yet.
    var isUnreadDone: Bool { state == .done && chat.hasUnreadResponse }

    /// Waits for the user, works, continues by itself later, done.
    private var rank: Int {
        switch state {
        case .waiting: 0
        case .inProgress(.running): 1
        case .inProgress(.background): 2
        case .inProgress(.limit), .inProgress(.restart), .inProgress(.queued): 3
        case .done: 4
        }
    }

    /// Page order: by state, waiting chats by urgency, then the newest first.
    static func ordered(_ chats: [OverviewChat]) -> [OverviewChat] {
        chats.sorted {
            let ranks = ($0.rank, $1.rank)
            if ranks.0 != ranks.1 { return ranks.0 < ranks.1 }
            if case .waiting(let left) = $0.state, case .waiting(let right) = $1.state, left != right { return left < right }
            return $0.chat.updated > $1.chat.updated
        }
    }

    /// The right side of the chat's row: finished steps of a running turn that has a step list, otherwise the state, or the time of a done chat.
    /// `short` is the tile's wording: what the user has to do.
    func status(_ progress: TurnProgressState?, short: Bool, now: Date = Date()) -> String {
        switch state {
        case .waiting(let waiting): return short ? waiting.shortTitle : waiting.title
        case .inProgress(.running):
            guard let progress, !progress.steps.isEmpty else { return ChatState.Progress.running.title }
            return L10n.text("\(progress.completedStepCount) из \(progress.steps.count)", "\(progress.completedStepCount) of \(progress.steps.count)")
        case .inProgress(let progress): return short ? progress.shortTitle : progress.title
        case .done: return short && chat.hasUnreadResponse ? Self.readLabel() : L10n.shortDate(chat.updated, now: now)
        }
    }

    static func readLabel(language: AppLanguage = L10n.language) -> String { L10n.text("Прочитать", "Read", language: language) }
    static func unreadLabel(language: AppLanguage = L10n.language) -> String { L10n.text("Непрочитанный ответ", "Unread response", language: language) }

    /// What VoiceOver reads for `status`.
    func statusAccessibilityLabel(_ progress: TurnProgressState?, short: Bool, now: Date = Date()) -> String {
        if short, isUnreadDone { return "\(Self.unreadLabel()), \(L10n.shortDate(chat.updated, now: now))" }
        let text = status(progress, short: short, now: now)
        if state == .done { return L10n.text("Готово, \(text)", "Done, \(text)") }
        return state == .inProgress(.running) && text != ChatState.Progress.running.title
            ? L10n.text("Работает, шаги: \(text)", "Working, steps: \(text)") : text
    }

    /// The tile row's tooltip: the full title and state, then the summary. It uses only this value, because tiles are compared by value.
    func tileTooltip(now: Date = Date()) -> String {
        var lines = [chat.title, isUnreadDone ? "\(Self.unreadLabel()) · \(L10n.shortDate(chat.updated, now: now))" : status(nil, short: false, now: now)]
        if let summary = chat.currentTurnCheck?.summary ?? chat.recap, !summary.isEmpty { lines.append(summary) }
        return lines.joined(separator: "\n")
    }
}

/// Where an unfinished step stands: its chat works, its chat waits for the user, it has not started, its chat ended, or something went wrong.
enum OverviewPlanHealth: Equatable {
    case running, waitingForUser, waiting, stopped, failed

    /// The step's chat works or needs the user, so its plan stays in sight and cannot be closed.
    var isBusy: Bool { self == .running || self == .waitingForUser }

    var title: String {
        switch self {
        case .running: L10n.text("Работает", "Running")
        case .waitingForUser: L10n.text("Ждёт ответа", "Waiting for answer")
        case .waiting: L10n.text("Ждёт запуска", "Waiting to start")
        case .stopped: L10n.text("Остановлен", "Stopped")
        case .failed: L10n.text("Ошибка", "Failed")
        }
    }
}

struct OverviewPlanStep: Identifiable, Equatable {
    enum Status: Equatable {
        /// `completedNotDone`: the agent finished the step but reported it as not done, or its chat ended with an error.
        case completed, completedNotDone, skipped, open(OverviewPlanHealth)

        var title: String {
            switch self {
            case .completed: L10n.text("Готово", "Done")
            case .completedNotDone: L10n.text("Не выполнен", "Not done")
            case .skipped: L10n.text("Пропущен", "Skipped")
            case .open(let health): health.title
            }
        }
    }
    let id: String
    let number: Int
    let title: String
    let projectName: String
    var status: Status
    /// The step's chat, when it still exists.
    let chatID: String?
}

/// Why an unfinished plan is folded into "Old plans".
enum OverviewPlanStaleReason: String, Equatable {
    case neverLaunchedInArchivedChat, inactiveForWeek

    var title: String {
        switch self {
        case .neverLaunchedInArchivedChat: L10n.text("Не запускался, исходный чат в архиве или удалён", "Never started; its source chat is archived or deleted")
        case .inactiveForWeek: L10n.text("Нет активности больше недели", "No activity for over a week")
        }
    }
}

/// An unfinished handoff plan in the tile of the project its current step works in.
struct OverviewPlanProgress: Identifiable, Equatable {
    enum Mode: Equatable {
        case manual, auto, paused(reason: String)

        var title: String {
            switch self {
            case .manual: L10n.text("Вручную", "Manual")
            case .auto: L10n.text("Авто", "Auto")
            case .paused: L10n.text("Пауза", "Paused")
            }
        }
    }
    let id: String
    let title: String
    var targetProjectID: UUID
    let currentStepNumber: Int
    let totalSteps: Int
    let completedSteps: Int
    let currentStepTitle: String
    let nextStep: OverviewPlanStep?
    let mode: Mode
    let health: OverviewPlanHealth
    /// Why the current step does not move.
    let detail: String?
    let steps: [OverviewPlanStep]
    /// The latest change of the plan, its steps or their chats. Never the source chat, which lives on without the plan.
    let lastActivity: Date
    let staleReason: OverviewPlanStaleReason?
    let closedAt: Date?
    /// Closed because an agent prepared a newer version.
    var isReplaced = false

    var isOld: Bool { closedAt != nil || staleReason != nil }
    var canClose: Bool { closedAt == nil && !Self.isBusy(steps) }
    /// Why the plan is in "Old plans" or can be closed.
    var reason: String {
        if isReplaced { return L10n.text("Заменён", "Replaced") }
        if closedAt != nil { return L10n.text("Закрыт", "Closed") }
        return staleReason?.title ?? detail ?? health.title
    }
    var progressLabel: String { L10n.text("\(completedSteps) из \(totalSteps)", "\(completedSteps) of \(totalSteps)") }
    /// Progress, date and reason in one line, with the project when it is not obvious.
    func summary(project: String?, now: Date = Date()) -> String {
        [project, progressLabel, L10n.shortDate(closedAt ?? lastActivity, now: now), reason].compactMap(\.self).joined(separator: " · ")
    }

    private static func isBusy(_ steps: [OverviewPlanStep]) -> Bool {
        steps.contains { if case .open(let health) = $0.status { health.isBusy } else { false } }
    }

    var stepLabel: String { L10n.text("Шаг \(currentStepNumber) из \(totalSteps)", "Step \(currentStepNumber) of \(totalSteps)") }

    /// Every step with the reason it does not move. `chatStates` has the active chats only; `chat` also knows the archived ones.
    /// `activeChatIDs` are the keys of `chatStates`, which a caller with many plans collects once.
    fileprivate static func steps(of plan: HandoffPlan, control: HandoffPlanControl, chatStates: [String: ChatState], activeChatIDs: Set<String>?,
                                  chat: (String) -> Chat?) -> [(step: OverviewPlanStep, detail: String?)] {
        let active = activeChatIDs ?? Set(chatStates.keys)
        return plan.steps.enumerated().map { index, step in
            let chatID = chatID(of: step, control), stepChat = chatID.flatMap(chat)
            var (status, detail) = status(plan.effectiveStatus(for: step, control: control, activeChatIDs: active), chat: chatID.flatMap { chatStates[$0] })
            if status == .completed, step.result == .notDone || stepChat?.lastTurnFailed == true {
                status = .completedNotDone
            }
            return (OverviewPlanStep(id: step.id, number: index + 1, title: step.title, projectName: step.targetProjectName,
                                     status: status, chatID: stepChat?.id), detail)
        }
    }
    private static func chatID(of step: HandoffPlanStep, _ control: HandoffPlanControl) -> String? {
        control.stepChatIDs[step.id.lowercased()] ?? control.stepChatIDs[step.id] ?? step.completedByChatID
    }
    fileprivate static func manualCompletion(of step: HandoffPlanStep, _ control: HandoffPlanControl) -> HandoffPlanManualCompletion? {
        control.manualStepCompletions[step.id.lowercased()] ?? control.manualStepCompletions[step.id]
    }

    private static func staleReason(_ plan: HandoffPlan, control: HandoffPlanControl, closedAt: Date?, steps: [OverviewPlanStep], lastActivity: Date,
                                    chat: (String) -> Chat?, now: Date) -> OverviewPlanStaleReason? {
        guard closedAt == nil, !isBusy(steps) else { return nil }
        let started = !control.stepLaunchStates.isEmpty || !control.stepChatIDs.isEmpty || steps.contains { if case .open = $0.status { false } else { true } }
        if !started, chat(plan.sourceChatID)?.isArchived != false { return .neverLaunchedInArchivedChat }
        return now.timeIntervalSince(lastActivity) >= 7 * 86_400 ? .inactiveForWeek : nil
    }

    /// Nil for a finished or cancelled plan; a closed one stays, so that it can be restored.
    static func make(_ plan: HandoffPlan, control: HandoffPlanControl, chatStates: [String: ChatState], activeChatIDs: Set<String>? = nil,
                     chat: (String) -> Chat?, now: Date = Date()) -> OverviewPlanProgress? {
        let closedAt = control.closedAt ?? plan.unhandledReplacement(control: control)
        guard control.cancelledAt == nil, closedAt != nil || (control.finishedAt == nil && !plan.isFinished(control: control)) else { return nil }
        let entries = Self.steps(of: plan, control: control, chatStates: chatStates, activeChatIDs: activeChatIDs, chat: chat), details = entries.map(\.detail)
        var steps = entries.map(\.step)
        // A step that has started wins over an earlier one that has not.
        let started = steps.firstIndex { if case .open(let health) = $0.status { health != .waiting } else { false } }
        // A closed plan may have finished afterwards; it then stands at its last step.
        guard let index = started ?? steps.firstIndex(where: { if case .open = $0.status { true } else { false } }) ?? steps.indices.last else { return nil }
        let open: OverviewPlanHealth? = if case .open(let health) = steps[index].status { health } else { nil }
        var health = open ?? .stopped
        var detail = details[index], mode = control.autoAdvanceEnabled ? Mode.auto : .manual
        if control.autoAdvanceEnabled, let reason = control.pausedReason {
            let text = control.pausedDetail ?? reason.localizedDescription()
            mode = .paused(reason: text)
            // A chat that works again outlives the pause of the automatic start.
            if !health.isBusy, health != .failed {
                if [.turnFailed, .uncertainLaunch, .interruptedLaunch].contains(reason) { health = .failed }
                detail = text
            }
        }
        if open != nil { steps[index].status = .open(health) }
        let next = plan.nextPendingStep(after: steps[index].id, control: control).flatMap { next in steps.first { $0.id == next.id } }
        let dates = plan.steps.flatMap { step in
            [step.completedAt, manualCompletion(of: step, control)?.completedAt, chatID(of: step, control).flatMap(chat)?.updated].compactMap(\.self)
        }
        let lastActivity = dates.reduce(max(plan.createdAt, plan.updatedAt), max)
        return OverviewPlanProgress(id: plan.id, title: plan.title, targetProjectID: plan.steps[index].targetProjectID,
                                    currentStepNumber: index + 1, totalSteps: steps.count, completedSteps: steps.count { $0.status == .completed },
                                    currentStepTitle: steps[index].title, nextStep: next, mode: mode, health: health, detail: detail, steps: steps, lastActivity: lastActivity,
                                    staleReason: staleReason(plan, control: control, closedAt: closedAt, steps: steps, lastActivity: lastActivity, chat: chat, now: now),
                                    closedAt: closedAt, isReplaced: plan.isReplaced(control: control))
    }

    /// `HandoffPlan.effectiveStatus` calls a step running while its chat is active, so the chat's state decides.
    private static func status(_ status: HandoffPlanEffectiveStepStatus, chat: ChatState?) -> (OverviewPlanStep.Status, detail: String?) {
        switch status {
        case .completed: (.completed, nil)
        case .skipped, .cancelled: (.skipped, nil)
        case .launching, .preparing: (.open(.running), nil)
        case .staged, .pending: (.open(.waiting), nil)
        case .running, .uncertain:
            switch chat {
            case .inProgress(let progress): (.open(.running), progress == .running ? nil : progress.title)
            case .waiting(let waiting): (.open(waiting == .failed ? .failed : .waitingForUser), waiting.title)
            case .done, nil:
                status == .uncertain ? (.open(.failed), L10n.text("Запуск шага не подтверждён.", "The step launch is not confirmed."))
                    : (.open(.stopped), L10n.text("Чат закончил ход, но шаг не завершён.", "The chat ended its turn, but the step is not complete."))
            }
        }
    }

    /// The quiet link on the "Needs you" tab.
    static func tabLink(_ plans: [OverviewPlanProgress], projectName: (UUID) -> String?) -> String? {
        guard let plan = plans.first else { return nil }
        let step = L10n.text("План: шаг \(plan.currentStepNumber) из \(plan.totalSteps)", "Plan: step \(plan.currentStepNumber) of \(plan.totalSteps)")
        return [step, projectName(plan.targetProjectID)].compactMap(\.self).joined(separator: " · ") + (plans.count > 1 ? " +\(plans.count - 1)" : "")
    }
}

/// A finished handoff plan with the project most of its steps worked in.
struct OverviewCompletedPlan: Identifiable, Equatable {
    let id: String
    let title: String
    let projectID: UUID
    let finishedAt: Date
    let steps: [OverviewPlanStep]
    var doneSteps: Int { steps.count { $0.status == .completed } }
    /// A step was skipped, reported as not done or left open, so the plan is not a plain success.
    var hasIssues: Bool { doneSteps < steps.count }

    var statusLabel: String {
        hasIssues ? L10n.text("Завершён не полностью, \(doneSteps) из \(steps.count)", "Finished with issues, \(doneSteps) of \(steps.count)")
            : L10n.text("Выполнен, \(doneSteps) из \(steps.count)", "Completed, \(doneSteps) of \(steps.count)")
    }
    func summary(now: Date = Date()) -> String { "\(statusLabel) · \(L10n.shortDate(finishedAt, now: now))" }

    /// Nil for an unfinished, cancelled or closed plan.
    static func make(_ plan: HandoffPlan, control: HandoffPlanControl, chatStates: [String: ChatState], activeChatIDs: Set<String>? = nil,
                     chat: (String) -> Chat?, hasProject: (UUID) -> Bool) -> OverviewCompletedPlan? {
        guard !control.isWithdrawn, control.finishedAt != nil || plan.isFinished(control: control), let first = plan.steps.first else { return nil }
        let projects = plan.steps.map(\.targetProjectID).filter(hasProject)
        let counts = Dictionary(projects.map { ($0, 1) }, uniquingKeysWith: +), most = counts.values.max()
        let dates = plan.steps.compactMap { $0.completedAt ?? OverviewPlanProgress.manualCompletion(of: $0, control)?.completedAt }
        return OverviewCompletedPlan(id: plan.id, title: plan.title, projectID: projects.last { counts[$0] == most } ?? first.targetProjectID,
                                     finishedAt: control.finishedAt ?? dates.max() ?? plan.updatedAt,
                                     steps: OverviewPlanProgress.steps(of: plan, control: control, chatStates: chatStates, activeChatIDs: activeChatIDs, chat: chat).map(\.step))
    }
}

/// A plan in a project's plan archive: completed, or unfinished and closed, replaced or stale.
enum OverviewArchivedPlan: Identifiable, Equatable {
    case completed(OverviewCompletedPlan), old(OverviewPlanProgress)

    var id: String { switch self { case .completed(let plan): plan.id; case .old(let plan): plan.id } }
    var title: String { switch self { case .completed(let plan): plan.title; case .old(let plan): plan.title } }
    var steps: [OverviewPlanStep] { switch self { case .completed(let plan): plan.steps; case .old(let plan): plan.steps } }
    var archivedAt: Date {
        switch self {
        case .completed(let plan): plan.finishedAt
        case .old(let plan): plan.closedAt ?? plan.lastActivity
        }
    }
    var isCompleted: Bool { if case .completed = self { true } else { false } }
    /// Closed by the user or replaced by a newer version.
    var isClosed: Bool { if case .old(let plan) = self { plan.closedAt != nil } else { false } }
    var canRestore: Bool { isClosed }

    func matches(query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || title.localizedCaseInsensitiveContains(query) || steps.contains { $0.title.localizedCaseInsensitiveContains(query) }
    }
}

enum OverviewProjectFilter: CaseIterable, Hashable {
    case visible, all, hidden

    var title: String {
        switch self {
        case .visible: L10n.text("Основные", "Main")
        case .all: L10n.text("Все", "All")
        case .hidden: L10n.text("Скрытые", "Hidden")
        }
    }
    func includes(_ status: OverviewProjectStatus) -> Bool {
        switch self {
        case .visible: !status.isHidden
        case .all: true
        case .hidden: status.isHidden
        }
    }
}

/// A row of "Project status": the project's latest chat, archived ones included.
struct OverviewProjectStatus: Identifiable, Equatable {
    let project: Project
    let isHidden: Bool
    let isActive: Bool
    /// The title of the latest chat; nil without chats.
    let lastWork: String?
    let lastActivity: Date?
    var id: UUID { project.id }
    var tooltip: String { [project.path, lastWork].compactMap(\.self).joined(separator: "\n") }

    func when(now: Date = Date()) -> String? {
        isActive ? L10n.text("сейчас", "now") : lastActivity.map { L10n.shortDate($0, now: now) }
    }

    static func filtered(_ statuses: [OverviewProjectStatus], by filter: OverviewProjectFilter, query: String) -> [OverviewProjectStatus] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return statuses.filter {
            filter.includes($0) && (query.isEmpty || $0.project.name.localizedCaseInsensitiveContains(query)
                                    || $0.lastWork?.localizedCaseInsensitiveContains(query) == true)
        }
    }
}

/// A project on the "Projects" tab: its chats in progress and what is left out. What waits for the user is only counted,
/// because the "Needs you" tab lists it. Unread answers are only on that tab.
struct OverviewTile: Identifiable, Equatable {
    static let rowLimit = 3
    let project: Project
    /// Every listed chat, for the expanded tile.
    let allRows: [OverviewChat]
    /// The rows of the collapsed tile.
    var rows: [OverviewChat] { Array(allRows.prefix(Self.rowLimit)) }
    /// Chats behind "N more".
    var more: Int { max(0, allRows.count - Self.rowLimit) }
    /// Chats that wait for the user, and the project's cards and messages that no such chat stands for.
    let waiting: Int
    /// Unfinished handoff plans whose current step works in the project.
    var plans: [OverviewPlanProgress] = []
    var id: UUID { project.id }
    /// The project has no tile, only its row in "Project status".
    var isQuiet: Bool { allRows.isEmpty && waiting == 0 && plans.isEmpty }

    static func make(_ project: Project, chats: [OverviewChat], entries: Int = 0, plans: [OverviewPlanProgress] = []) -> OverviewTile {
        let waiting = chats.count(where: \.isWaiting)
        let listed = OverviewChat.ordered(chats.filter { !$0.isWaiting && $0.state != .done })
        return OverviewTile(project: project, allRows: listed, waiting: waiting + entries, plans: plans)
    }
}

struct OverviewChatsMemoKey: Equatable {
    let chats: AttentionChatsMemoKey
    let background: Set<String>
}

/// Everything the Overview plans are built from.
struct OverviewPlansMemoKey: Equatable {
    let chats: OverviewChatsMemoKey
    let handoffPlansRevision: UInt64
    /// The current minute for plans that grow old; nil when time changes nothing.
    var timeBucket: Int?
}

/// Everything a project's page snapshot depends on, for O(1) reuse across unrelated model publishes.
struct ProjectPageMemoKey: Equatable {
    let project: Project
    let plans: OverviewPlansMemoKey
    let agentStatesRevision: UInt64
    let sidebarInputsRevision: UInt64
    let noticesRevision: UInt64
    let openAttentionCount: Int
    let resolvedIDs: [UUID]
    let pullRequestAlertIDs: [UUID]
    let browserAssistIDs: [String]
    let overview: ProjectOverview?
    let notices: [String]
    let activeChatID: String?
    let composerHasMessage: Bool
    let summarizingIDs: Set<String>
    let backgroundActivityIDs: Set<String>
    let day: Date
}

/// The project page as values; see `WorkspaceModel.projectPageSnapshot`.
struct ProjectPageSnapshot: Equatable {
    struct ChatRow: Identifiable, Equatable {
        let entry: OverviewChat
        /// The second line; nil while the chat runs, because the row then follows its live action.
        let detail: String?
        let canArchive: Bool
        let archiveBlockReason: String?
        var id: String { entry.id }
    }
    let project: Project
    let chats: [ChatRow]
    /// The chats "Archive all done" takes.
    let archivable: [String]
    let notices: [String]
    /// The project has cards, messages or resolved messages; the section reads them itself.
    let showsWaiting: Bool
    /// The unfinished plans without the old and the closed ones, which wait in the plan archive.
    let activePlans: [OverviewPlanProgress]
    let archivedPlanCount: Int
    let overview: ProjectOverview?
    /// Rows show the time of today's chats and the date of older ones.
    let day: Date
}

/// One entry of "Waiting for you", with the project it belongs to when that is known.
enum OverviewWaitingItem {
    case card(ProjectOverview.Card), browser(BrowserAssistCenter.Item), chat(Chat, ChatState.Waiting)
    case pullRequest(PullRequestAlert), important(AttentionItem), notice(AppNotice)

    /// The row's identity in the queue. Card IDs are unique only inside their project's file.
    func id(in project: UUID?) -> String {
        switch self {
        case .card(let card): "card:\(project?.uuidString ?? ""):\(card.id)"
        case .browser(let item): "browser:\(item.id)"
        case .chat(let chat, _): "chat:\(chat.id)"
        case .pullRequest(let alert): "pull-request:\(alert.id)"
        case .important(let item): "important:\(item.id)"
        case .notice(let notice): "notice:\(notice.id)"
        }
    }

    var isChat: Bool { if case .chat = self { true } else { false } }

    var chatID: String? {
        switch self {
        case .card: nil
        case .browser(let item): item.chatID
        case .chat(let chat, _): chat.id
        case .pullRequest(let alert): alert.chatID
        case .important(let item): item.threadID
        case .notice(let notice): notice.threadID
        }
    }
}

extension WorkspaceModel {
    /// Everything that waits for the user: the "Needs you" tab, the sidebar badge and the Dock badge.
    var overviewWaiting: [(project: UUID?, item: OverviewWaitingItem)] {
        var result: [(project: UUID?, item: OverviewWaitingItem)] = []
        for project in overviewModuleProjects {
            result += (projectOverviews.snapshots[project.id]?.cards ?? []).map { (project.id, .card($0)) }
        }
        result += browserAssist.items.map { ($0.chatID.flatMap(chat)?.projectID, .browser($0)) }
        result += attentionChats.map { ($0.chat.projectID, .chat($0.chat, $0.waiting)) }
        result += pullRequests.openAlerts.map { (chat($0.chatID)?.projectID, .pullRequest($0)) }
        result += overviewAttention.map { (projectID(of: $0), .important($0)) }
        result += attentionNotices.map { (chat($0.threadID)?.projectID, .notice($0)) }
        return result
    }

    /// The "Read" part of the "Needs you" tab: finished answers nobody opened. A chat with a notification is already in
    /// the part above and comes here when that is cleared.
    var overviewUnreadDone: [OverviewChat] {
        let noticed = Set(attentionNotices.map(\.threadID))
        return overviewChats.filter { $0.isUnreadDone && !noticed.contains($0.id) }
    }

    /// Visible projects with the Overview module on.
    var overviewModuleProjects: [Project] { state.projects.filter { $0.hasOverviewModule && !$0.isHidden } }

    /// The project's scheduled jobs without those its data file keeps out of the routines block.
    func overviewJobs(of project: UUID, _ overview: ProjectOverview?) -> [ManagedJob] {
        jobLedger.jobs.filter { $0.projectID == project && overview?.hiddenJobs.contains($0.name) != true }
    }

    func projectID(of item: AttentionItem) -> UUID? {
        item.threadID.flatMap(chat)?.projectID ?? item.jobID.flatMap { id in jobLedger.jobs.first { $0.id == id }?.projectID }
    }

    /// The tiles of the common page in sidebar order, quiet projects included.
    func overviewTiles(_ waiting: [(project: UUID?, item: OverviewWaitingItem)]) -> [OverviewTile] {
        let listed = overviewChats, chats = Dictionary(grouping: listed, by: \.chat.projectID)
        let plans = Dictionary(grouping: overviewPlans, by: \.targetProjectID)
        let rows = Set(listed.lazy.filter(\.isWaiting).map(\.id))
        let entries = waiting.reduce(into: [UUID: Int]()) { counts, entry in
            guard let project = entry.project, entry.item.chatID.map(rows.contains) != true else { return }
            counts[project, default: 0] += 1
        }
        return state.visibleProjects.map { .make($0, chats: chats[$0.id] ?? [], entries: entries[$0.id] ?? 0, plans: plans[$0.id] ?? []) }
    }

    /// The plans in progress, without the old and the closed ones; the newest first.
    var overviewPlans: [OverviewPlanProgress] { overviewUnfinishedPlans().filter { !$0.isOld } }

    /// Unfinished handoff plans, the old and the closed ones included; the newest first. Built once per change and minute.
    func overviewUnfinishedPlans() -> [OverviewPlanProgress] {
        guard !handoffPlans.isEmpty else { return [] }
        let now = Date(), key = overviewPlansMemoKey(timeBucket: Int(now.timeIntervalSince1970 / 60))
        if let cached = overviewUnfinishedPlansCache, cached.key == key { return cached.value }
        let computed = overviewUnfinishedPlans(now: now)
        overviewUnfinishedPlansCache = (key, computed)
        return computed
    }

    private func overviewPlansMemoKey(timeBucket: Int? = nil) -> OverviewPlansMemoKey {
        OverviewPlansMemoKey(chats: overviewChatsMemoKey, handoffPlansRevision: proposalsStore.handoffPlansRevision, timeBucket: timeBucket)
    }

    /// The same for an exact time, never cached.
    func overviewUnfinishedPlans(now: Date) -> [OverviewPlanProgress] {
        guard !handoffPlans.isEmpty else { return [] }
        let states = overviewPlanChatStates, active = Set(states.keys)
        return handoffPlans.compactMap { plan in
            var progress = OverviewPlanProgress.make(plan, control: handoffPlanControl(for: plan.id), chatStates: states, activeChatIDs: active, chat: chat, now: now)
            if let target = progress?.targetProjectID, project(target) == nil, let first = plan.steps.first { progress?.targetProjectID = first.targetProjectID }
            return progress
        }
    }

    /// Completed handoff plans, the latest first.
    var overviewCompletedPlans: [OverviewCompletedPlan] {
        guard !handoffPlans.isEmpty else { return [] }
        let key = overviewPlansMemoKey()
        if let cached = overviewCompletedPlansCache, cached.key == key { return cached.value }
        let states = overviewPlanChatStates, active = Set(states.keys)
        let computed = handoffPlans.compactMap { plan in
            OverviewCompletedPlan.make(plan, control: handoffPlanControl(for: plan.id), chatStates: states, activeChatIDs: active, chat: chat) { project($0)?.isRemoved == false }
        }.sorted { $0.finishedAt > $1.finishedAt }
        overviewCompletedPlansCache = (key, computed)
        return computed
    }

    /// The plan archive of a project, the latest first. Without `now` it uses the cached unfinished plans.
    func overviewArchivedPlans(for projectID: UUID, now: Date? = nil) -> [OverviewArchivedPlan] {
        let unfinished = now.map { overviewUnfinishedPlans(now: $0) } ?? overviewUnfinishedPlans()
        let plans = overviewCompletedPlans.filter { $0.projectID == projectID }.map(OverviewArchivedPlan.completed)
            + unfinished.filter { $0.isOld && $0.targetProjectID == projectID }.map(OverviewArchivedPlan.old)
        return plans.sorted { ($0.archivedAt, $0.id) > ($1.archivedAt, $1.id) }
    }

    /// One line per unfinished plan and per project's latest completed plan, for the app log.
    func handoffPlanLogLines(now: Date = Date()) -> [String] {
        func line(_ id: String, _ project: UUID, _ status: String, _ done: Int, _ total: Int, _ date: Date, _ title: String) -> String {
            "Handoff plan \(id.prefix(8)) [\(self.project(project)?.name ?? "?")] \(status) \(done)/\(total) \(date.formatted(.iso8601.year().month().day())) \(title.prefix(60))"
        }
        let unfinished = overviewUnfinishedPlans(now: now).map { plan in
            let status = plan.isReplaced ? "replaced" : plan.closedAt != nil ? "closed" : plan.staleReason.map { "stale:\($0.rawValue)" } ?? "active:\(plan.health)"
            return line(plan.id, plan.targetProjectID, status, plan.completedSteps, plan.totalSteps, plan.closedAt ?? plan.lastActivity, plan.title)
        }
        var seen: Set<UUID> = []
        return unfinished + overviewCompletedPlans.filter { seen.insert($0.projectID).inserted }.map {
            line($0.id, $0.projectID, $0.hasIssues ? "completed-with-issues" : "completed", $0.doneSteps, $0.steps.count, $0.finishedAt, $0.title)
        }
    }

    private var overviewPlanChatStates: [String: ChatState] {
        let listed = Dictionary(allOverviewChats.map { ($0.id, $0.state) }) { first, _ in first }
        // A finished routine chat is active but not listed.
        return Dictionary(activeChats.lazy.filter { !$0.isScheduledRecord }.map { ($0.id, listed[$0.id] ?? .done) }) { first, _ in first }
    }

    /// Every project but the deleted ones: those with work first, then by the latest chat. Uses only saved chats, no model.
    var overviewProjectStatuses: [OverviewProjectStatus] {
        let chats = state.chats
        var latest: [UUID: Int] = [:]
        for index in chats.indices where !chats[index].isCoordinator {
            if let known = latest[chats[index].projectID], chats[known].updated >= chats[index].updated { continue }
            latest[chats[index].projectID] = index
        }
        var active = Set(allOverviewChats.lazy.filter { if case .inProgress = $0.state { true } else { false } }.map(\.chat.projectID))
        active.formUnion(overviewPlans.lazy.filter { $0.health == .running }.map(\.targetProjectID))
        return state.projects.filter { !$0.isRemoved }.map { project in
            let chat = latest[project.id].map { chats[$0] }
            return OverviewProjectStatus(project: project, isHidden: project.isHidden, isActive: active.contains(project.id),
                                         lastWork: chat?.title, lastActivity: chat?.updated)
        }.sorted {
            if $0.isActive != $1.isActive { return $0.isActive }
            return ($0.lastActivity ?? .distantPast) > ($1.lastActivity ?? .distantPast)
        }
    }

    /// Active chats of visible projects, newest first.
    var overviewChats: [OverviewChat] {
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id))
        return allOverviewChats.filter { !hidden.contains($0.chat.projectID) }
    }

    /// The chats of a project's page, which a hidden project has too.
    func overviewChats(for project: Project) -> [OverviewChat] { allOverviewChats.filter { $0.chat.projectID == project.id } }

    private var overviewChatsMemoKey: OverviewChatsMemoKey {
        OverviewChatsMemoKey(chats: AttentionChatsMemoKey(
            stateRevision: stateRevision, pendingRevision: pendingRevision, runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision, signals: chatStateSignals), background: chatStateBackground)
    }

    /// Cached project page snapshot for the current time; avoids rebuilding and deeply comparing rows on unrelated publishes.
    func projectPageSnapshot(_ project: Project) -> ProjectPageSnapshot {
        let now = Date(), day = Calendar.current.startOfDay(for: now)
        var backgroundActivityIDs: Set<String> = []
        for (id, list) in activity.subagents where list.contains(where: { $0.status == .running }) { backgroundActivityIDs.insert(id) }
        for (id, list) in activity.backgroundTasks where list.contains(where: { $0.status == .running }) { backgroundActivityIDs.insert(id) }
        for (id, count) in activity.backgroundWaits where count > 0 { backgroundActivityIDs.insert(id) }
        let overview = project.hasOverviewModule ? projectOverviews.snapshots[project.id]?.overview : nil
        let notices = project.hasOverviewModule ? overviewModuleNotices(project) : []
        let key = ProjectPageMemoKey(
            project: project,
            plans: overviewPlansMemoKey(timeBucket: Int(now.timeIntervalSince1970 / 60)),
            agentStatesRevision: agentStatesRevision,
            sidebarInputsRevision: sidebarInputsRevision,
            noticesRevision: attentionState.noticesRevision,
            openAttentionCount: attentionState.openAttentionCount,
            resolvedIDs: attention.resolved.map(\.id),
            pullRequestAlertIDs: pullRequests.openAlerts.map(\.id),
            browserAssistIDs: browserAssist.items.map(\.id),
            overview: overview,
            notices: notices,
            activeChatID: chatID,
            composerHasMessage: composer.hasMessage,
            summarizingIDs: Set(activeArchiveSummaries.values.map(\.threadID)),
            backgroundActivityIDs: backgroundActivityIDs,
            day: day
        )
        if let cached = overviewProjectPageCache, cached.key == key { return cached.value }
        let snapshot = projectPageSnapshot(project, waiting: nil, now: now, notices: notices, overview: overview)
        overviewProjectPageCache = (key, snapshot)
        return snapshot
    }

    /// Everything the project page shows from plain values. A publication that changes none of them leaves the page alone.
    func projectPageSnapshot(_ project: Project, waiting: [(project: UUID?, item: OverviewWaitingItem)]?, now: Date = Date(),
                             notices: [String]? = nil, overview: ProjectOverview?? = nil) -> ProjectPageSnapshot {
        let chats = OverviewChat.ordered(overviewChats(for: project))
        let hasWaitingCards: Bool = if let waiting {
            waiting.contains { $0.project == project.id && !$0.item.isChat }
        } else {
            (project.hasOverviewModule && !project.isHidden && !(projectOverviews.snapshots[project.id]?.cards ?? []).isEmpty)
                || browserAssist.items.contains { $0.chatID.flatMap(chat)?.projectID == project.id }
                || pullRequests.openAlerts.contains { chat($0.chatID)?.projectID == project.id }
                || overviewAttention.contains { projectID(of: $0) == project.id }
                || attentionNotices.contains { chat($0.threadID)?.projectID == project.id }
        }
        let resolvedOverview = overview ?? (project.hasOverviewModule ? projectOverviews.snapshots[project.id]?.overview : nil)
        return ProjectPageSnapshot(
            project: project,
            chats: chats.map { entry in
                let done = entry.state == .done, reason = done ? archiveBlockReason(entry.id) : nil
                return ProjectPageSnapshot.ChatRow(entry: entry, detail: entry.state == .inProgress(.running) ? nil : attentionDetail(entry.chat),
                                                   canArchive: done && reason == nil && canExplicitlyDeleteChat(entry.id), archiveBlockReason: reason)
            },
            archivable: chats.contains { $0.state == .done } ? archivableDoneChats(chats.map(\.id)) : [],
            notices: notices ?? overviewModuleNotices(project),
            // The list of chats names the waiting ones, so the section above it keeps only the cards.
            showsWaiting: attention.resolved.contains { projectID(of: $0) == project.id } || hasWaitingCards,
            activePlans: overviewPlans.filter { $0.targetProjectID == project.id },
            archivedPlanCount: overviewArchivedPlans(for: project.id).count,
            overview: resolvedOverview,
            day: Calendar.current.startOfDay(for: now))
    }

    /// Why the data of a project, or of every project when nil, is missing, old or incomplete.
    func overviewModuleNotices(_ project: Project?) -> [String] {
        overviewModuleProjects.filter { project == nil || $0.id == project?.id }.flatMap { entry in
            (projectOverviews.snapshots[entry.id]?.notices(file: entry.overview?.resolvedDataFile ?? "") ?? [])
                .map { project == nil ? "\(entry.name): \($0)" : $0 }
        }
    }

    /// Active chats of all projects, newest first. Finished routine chats the sidebar hides stay in their routines block.
    private var allOverviewChats: [OverviewChat] {
        let key = overviewChatsMemoKey
        if let cached = overviewChatsCache, cached.key == key { return cached.value }
        let context = chatStateContext()
        let computed = activeChats.compactMap { chat -> OverviewChat? in
            guard !chat.isCoordinator else { return nil }
            let current = chatState(chat, context)
            return current == .done && state.sidebarHides(chat) ? nil : OverviewChat(chat: chat, state: current)
        }.sorted { $0.chat.updated > $1.chat.updated }
        overviewChatsCache = (key, computed)
        return computed
    }

    /// The chats "Archive all done" takes: done, not kept by the user or a plan, and not an unread answer that nobody
    /// has checked for a question yet.
    func archivableDoneChats(_ ids: [String]) -> [String] {
        let wanted = Set(ids), isKept = activePlanProtection()
        return allOverviewChats.compactMap { entry in
            let chat = entry.chat
            guard wanted.contains(chat.id), entry.state == .done,
                  !chat.isPinned, !chat.isProtectedFromAutoArchive, chat.job?.isActive != true,
                  !(chat.id == chatID && composer.hasMessage), !isKept(chat),
                  !chat.hasUnreadResponse || chat.currentTurnCheck != nil || isRoutineChat(chat.id),
                  canArchiveChat(chat.id) else { return nil }
            return chat.id
        }
    }

    /// `isChatProtectedByActiveHandoffPlan` for many chats: the plans are read once, not once per chat.
    private func activePlanProtection() -> (Chat) -> Bool {
        let active = handoffPlans.filter { plan in
            let control = handoffPlanControl(for: plan.id)
            return control.closedAt == nil && !plan.isFinished(control: control)
        }
        let sources = Set(active.map(\.sourceChatID)), planIDs = Set(active.map { $0.id.lowercased() })
        return { chat in
            sources.contains(chat.id)
                || chat.handoffPlanRef.map { planIDs.contains($0.planID.lowercased()) } == true && self.isChatInActiveHandoffPlan(chat)
        }
    }

    /// `ids` are the chats the user saw; each one is checked again before it is archived.
    func archiveDoneChats(_ ids: [String]) async {
        let ready = archivableDoneChats(ids)
        if !ready.isEmpty { await archiveChats(ready) }
    }

    /// "Resolved" in the menu of a chat's row: only a chat that waits for a reply can be settled this way.
    func resolveReply(_ entry: OverviewChat) {
        guard entry.state == .waiting(.reply) else { return }
        clearChatWaiting(entry.id, resolved: true)
    }

    /// The chat of the job's newest run that still has one; the job ID on the chat outlives the run history.
    func latestRunChat(of job: UUID) -> Chat? {
        let threads = jobLedger.runs.filter { $0.jobID == job && $0.threadID != nil }.sorted { $0.started > $1.started }.compactMap(\.threadID)
        return threads.lazy.compactMap(chat).first ?? state.chats.filter { $0.scheduledJobID == job }.max { $0.updated < $1.updated }
    }

    /// The user wrote in the chat: a question resolved before may be asked again, and a scheduled run's or handler chat
    /// returns to the sidebar (`SavedState.sidebarHides`).
    func noteUserJoined(_ id: String) {
        guard let index = chatIndex(id) else { return }
        if state.chats[index].resolvedQuestion != nil { state.chats[index].resolvedQuestion = nil; persist() }
        guard state.chats[index].scheduledJobID != nil || state.chats[index].isOverviewHandler, state.chats[index].userJoined != true else { return }
        state.chats[index].userJoined = true
        persist()
    }

    func updateProjectOverview(_ id: UUID, _ module: OverviewModule) {
        guard let index = state.projects.firstIndex(where: { $0.id == id }), state.projects[index].overview != module.normalized else { return }
        state.projects[index].overview = module.normalized
        persist()
        Task { await projectOverviews.refresh() }
        refreshDockBadge()
    }
}

extension ChatState.Progress {
    var title: String {
        switch self {
        case .running: L10n.text("Работает", "Working")
        case .limit: L10n.text("Ждёт восстановления лимита", "Waiting for the limit to reset")
        case .restart: L10n.text("Ждёт перезапуска приложения", "Waiting for the app restart")
        case .queued: L10n.text("В очереди", "Queued")
        case .background: L10n.text("Ждёт фоновые задачи", "Waiting for background tasks")
        }
    }
    /// `title` for the narrow rows of a project tile.
    var shortTitle: String {
        switch self {
        case .running, .queued: title
        case .limit: L10n.text("Ждёт лимит", "Limit")
        case .restart: L10n.text("Ждёт перезапуска", "Restart")
        case .background: L10n.text("Фоновые задачи", "Background")
        }
    }
}
