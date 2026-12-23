import Foundation
import ContextCore

/// A chat of the "In progress" or "Done" section.
struct OverviewChat: Identifiable, Equatable {
    let chat: Chat
    /// Nil when the chat is done.
    let progress: ChatState.Progress?
    var id: String { chat.id }
}

struct OverviewChatsMemoKey: Equatable {
    let chats: AttentionChatsMemoKey
    let background: Set<String>
}

/// One entry of "Waiting for you", with the project it belongs to when that is known.
enum OverviewWaitingItem {
    case card(ProjectOverview.Card), browser(BrowserAssistCenter.Item), chat(Chat, ChatState.Waiting)
    case pullRequest(PullRequestAlert), important(AttentionItem), notice(DeskNotice)
}

extension DeskModel {
    /// Everything that waits for the user: the page's first section, the sidebar badge and the Dock badge.
    var overviewWaiting: [(project: UUID?, item: OverviewWaitingItem)] {
        var result: [(project: UUID?, item: OverviewWaitingItem)] = []
        for project in overviewModuleProjects {
            result += (projectOverviews.snapshots[project.id]?.cards ?? []).map { (project.id, .card($0)) }
        }
        result += browserAssist.items.map { ($0.chatID.flatMap(chat)?.projectID, .browser($0)) }
        result += attentionChats.map { ($0.chat.projectID, .chat($0.chat, $0.waiting)) }
        result += pullRequests.openAlerts.map { (chat($0.chatID)?.projectID, .pullRequest($0)) }
        result += attention.open.map { (projectID(of: $0), .important($0)) }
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

    /// Chats that work or are done, newest first. Finished routine chats the sidebar hides stay in their routines block.
    var overviewChats: [OverviewChat] {
        let background = backgroundWorkChatIDs
        let key = OverviewChatsMemoKey(chats: AttentionChatsMemoKey(
            stateRevision: stateRevision, pendingRevision: pendingRevision, runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision, signals: chatStateSignals), background: background)
        if let cached = overviewChatsCache, cached.key == key { return cached.value }
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id)), context = chatStateContext()
        let computed = state.chats.compactMap { chat -> OverviewChat? in
            guard !chat.isArchived, !hidden.contains(chat.projectID) else { return nil }
            switch chatState(chat, context) {
            case .waiting: return nil
            case .inProgress(let progress): return OverviewChat(chat: chat, progress: progress)
            case .done: return state.sidebarHides(chat) ? nil : OverviewChat(chat: chat, progress: nil)
            }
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
            guard wanted.contains(chat.id), entry.progress == nil,
                  !chat.isPinned, !chat.isProtectedFromAutoArchive, chat.job?.isActive != true,
                  !(chat.id == chatID && composer.hasMessage), !isChatInActiveHandoffPlan(chat),
                  !chat.hasUnreadResponse || chat.currentTurnCheck != nil || isRoutineChat(chat.id),
                  canDeleteChat(chat.id) else { return nil }
            return chat.id
        }
    }

    /// `ids` are the chats the user saw; each one is checked again before it is archived.
    func archiveDoneChats(_ ids: [String]) async {
        let ready = archivableDoneChats(ids)
        if !ready.isEmpty { await archiveChats(ready) }
    }

    /// The chat of the job's newest run that still has one; the job ID on the chat outlives the run history.
    func latestRunChat(of job: UUID) -> Chat? {
        let threads = jobLedger.runs.filter { $0.jobID == job && $0.threadID != nil }.sorted { $0.started > $1.started }.compactMap(\.threadID)
        return threads.lazy.compactMap(chat).first ?? state.chats.filter { $0.scheduledJobID == job }.max { $0.updated < $1.updated }
    }

    /// The user wrote in a scheduled run's or handler chat, so it returns to the sidebar (`SavedState.sidebarHides`).
    func noteUserJoined(_ id: String) {
        guard let index = state.chats.firstIndex(where: { $0.id == id }),
              state.chats[index].scheduledJobID != nil || state.chats[index].isOverviewHandler, state.chats[index].userJoined != true else { return }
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
}
