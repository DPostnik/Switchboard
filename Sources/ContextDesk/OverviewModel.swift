import Foundation
import ContextCore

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
    static func ordered(_ chats: [OverviewChat]) -> [OverviewChat] { sorted(chats, by: \.rank) }

    /// Tile order: the page order with unread answers right after the waiting chats.
    static func tileOrdered(_ chats: [OverviewChat]) -> [OverviewChat] {
        sorted(chats) { $0.isWaiting ? 0 : $0.isUnreadDone ? 1 : $0.rank + 1 }
    }

    private static func sorted(_ chats: [OverviewChat], by rank: (OverviewChat) -> Int) -> [OverviewChat] {
        chats.sorted {
            let ranks = (rank($0), rank($1))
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

/// A project on the "Projects" tab: its most urgent chats and what is left out. What waits for the user is only counted,
/// because the "Needs you" tab lists it.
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
    var id: UUID { project.id }
    /// The project goes to the "No changes" line.
    var isQuiet: Bool { allRows.isEmpty && waiting == 0 }

    /// A done chat stays only until the user has read its answer.
    static func make(_ project: Project, chats: [OverviewChat], entries: Int = 0) -> OverviewTile {
        let waiting = chats.count(where: \.isWaiting)
        let listed = OverviewChat.tileOrdered(chats.filter { !$0.isWaiting && ($0.state != .done || $0.chat.hasUnreadResponse) })
        return OverviewTile(project: project, allRows: listed, waiting: waiting + entries)
    }
}

struct OverviewChatsMemoKey: Equatable {
    let chats: AttentionChatsMemoKey
    let background: Set<String>
}

/// One entry of "Waiting for you", with the project it belongs to when that is known.
enum OverviewWaitingItem {
    case card(ProjectOverview.Card), browser(BrowserAssistCenter.Item), chat(Chat, ChatState.Waiting)
    case pullRequest(PullRequestAlert), important(AttentionItem), notice(DeskNotice)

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

extension DeskModel {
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
        let chats = Dictionary(grouping: overviewChats, by: \.chat.projectID)
        let rows = Set(overviewChats.lazy.filter(\.isWaiting).map(\.id))
        let entries = waiting.reduce(into: [UUID: Int]()) { counts, entry in
            guard let project = entry.project, entry.item.chatID.map(rows.contains) != true else { return }
            counts[project, default: 0] += 1
        }
        return state.visibleProjects.map { .make($0, chats: chats[$0.id] ?? [], entries: entries[$0.id] ?? 0) }
    }

    /// Active chats of visible projects, newest first. Finished routine chats the sidebar hides stay in their routines block.
    var overviewChats: [OverviewChat] {
        let key = OverviewChatsMemoKey(chats: AttentionChatsMemoKey(
            stateRevision: stateRevision, pendingRevision: pendingRevision, runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision, signals: chatStateSignals), background: chatStateBackground)
        if let cached = overviewChatsCache, cached.key == key { return cached.value }
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id)), context = chatStateContext()
        let computed = activeChats.compactMap { chat -> OverviewChat? in
            guard !hidden.contains(chat.projectID), !chat.isCoordinator else { return nil }
            let current = chatState(chat, context)
            return current == .done && state.sidebarHides(chat) ? nil : OverviewChat(chat: chat, state: current)
        }.sorted { $0.chat.updated > $1.chat.updated }
        overviewChatsCache = (key, computed)
        return computed
    }

    /// The chats "Archive all done" takes: done, not kept by the user or a plan, and not an unread answer that nobody
    /// has checked for a question yet.
    func archivableDoneChats(_ ids: [String]) -> [String] {
        let wanted = Set(ids)
        return overviewChats.compactMap { entry in
            let chat = entry.chat
            guard wanted.contains(chat.id), entry.state == .done,
                  !chat.isPinned, !chat.isProtectedFromAutoArchive, chat.job?.isActive != true,
                  !(chat.id == chatID && composer.hasMessage), !isChatProtectedByActiveHandoffPlan(chat),
                  !chat.hasUnreadResponse || chat.currentTurnCheck != nil || isRoutineChat(chat.id),
                  canArchiveChat(chat.id) else { return nil }
            return chat.id
        }
    }

    /// `ids` are the chats the user saw; each one is checked again before it is archived.
    func archiveDoneChats(_ ids: [String]) async {
        let ready = archivableDoneChats(ids)
        if !ready.isEmpty { await archiveChats(ready) }
    }

    /// "Resolved" in the menu of a tile row: only a chat that waits for a reply can be settled this way.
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
