import AppCore
import Foundation

/// Who moved a chat into or out of the archive, for the chat's event log and the app log.
enum ArchiveActionSource: String {
    case manual, automatic, coordinator, send, remote
}

/// Archive requests of the Overview coordinator (`archive_chat`, `unarchive_chat`; PERMISSIONS.md section 4).
/// The user's own archive path does the work; this adds the checks a person makes by looking at the chat.
@MainActor extension WorkspaceModel {
    func startChatArchiveWatcher() {
        chatArchiveWatcher?.cancel()
        chatArchiveWatcher = Self.watchWrites(to: chatArchiveDirectory) { [weak self] in
            Task { @MainActor [weak self] in await self?.processChatArchiveRequests() }
        }
    }

    func processChatArchiveRequests() async {
        guard !shuttingDown else { return }
        for request in ChatArchiveInbox.take(directory: chatArchiveDirectory) {
            let reply = await answerChatArchive(request)
            AppLog.lifecycle.notice("Coordinator \(request.archived ? "archive" : "unarchive", privacy: .public) of \(request.chatID, privacy: .public): \(reply.status.rawValue, privacy: .public)")
            do { try ChatArchiveInbox.answer(reply, directory: chatArchiveDirectory) }
            catch { AppLog.lifecycle.error("Archive answer not saved: \(error.localizedDescription, privacy: .public)") }
        }
    }

    func answerChatArchive(_ request: ChatArchiveRequest) async -> ChatArchiveReply {
        // A plan step may have been completed, or a card staged, since the last poll.
        await refreshHandoffProposalsAsync()
        await refreshHandoffPlansAsync()
        // An older coordinator chat has no authority, even while it is not archived.
        guard !shuttingDown, let source = chat(request.sourceChatID), source.id == coordinator.chat?.id else {
            return ChatArchiveReply(id: request.id, status: .refused, message: L10n.text(
                "Архивировать чаты может только текущий координатор.", "Only the current coordinator can archive chats."))
        }
        guard let target = state.chats.first(where: { $0.id.caseInsensitiveCompare(request.chatID) == .orderedSame }) else {
            return ChatArchiveReply(id: request.id, status: .refused, message: L10n.text(
                "Чата с таким ID нет. Найди ID через `list_chats` или `search_chats`.", "No chat has this ID. Find the ID with `list_chats` or `search_chats`."))
        }
        func reply(_ status: ChatArchiveReply.Status, _ message: String) -> ChatArchiveReply {
            ChatArchiveReply(id: request.id, status: status, message: message, title: target.title, project: project(target.projectID)?.name)
        }
        if target.isCoordinator {
            return reply(.refused, L10n.text("Это разговор координатора. Новый разговор пользователь начинает сам в меню панели.",
                                             "This is a coordinator conversation. The user starts a new one in the menu of the panel."))
        }
        guard let turn = coordinator.activeTurn, turn.trigger == .user else { return reply(.refused, Self.coordinatorTriggerRefusal) }
        guard target.isArchived != request.archived else {
            return reply(.unchanged, target.isArchived ? L10n.text("Чат уже в архиве.", "The chat is already archived.")
                                                       : L10n.text("Чат не в архиве.", "The chat is not archived."))
        }
        if request.archived, let refusal = archiveRefusal(target, allowUnfinishedPlanStep: request.allowUnfinishedPlanStep) { return reply(.refused, refusal) }
        guard request.archived ? canArchiveChat(target.id) : canExplicitlyDeleteChat(target.id) else {
            return reply(.refused, L10n.text("Сейчас чат нельзя изменить: его агент не подключён или чат уже изменяется.",
                                             "The chat cannot be changed now: its agent is not connected, or the chat is already being changed."))
        }
        if request.archived { await archiveChats([target.id], source: .coordinator) }
        else { await setChatArchived(target.id, archived: false, revealArchive: false, source: .coordinator, openRestored: false) }
        guard isArchived(target.id) == request.archived else {
            logCoordinatorAction(id: request.id, kind: request.archived ? .archive : .unarchive, mode: .userRequested, outcome: .failed, chat: target)
            return reply(.failed, L10n.text("Агент чата не подтвердил изменение: ", "The chat's agent did not confirm the change: ") + (error ?? ""))
        }
        logCoordinatorAction(id: request.id, kind: request.archived ? .archive : .unarchive, mode: .userRequested, outcome: .done, chat: target,
                             undo: request.archived ? .unarchive : .archive)
        return reply(.done, request.archived ? L10n.text("Чат в архиве.", "The chat is archived.") : L10n.text("Чат возвращён из архива.", "The chat is out of the archive."))
    }

    /// Why the coordinator must leave the chat alone, or nil. It never stops a chat to archive it.
    private func archiveRefusal(_ chat: Chat, allowUnfinishedPlanStep: Bool) -> String? {
        let id = chat.id, cards = handoffProposalsByChat[id] ?? []
        if let reason = archiveBlockReason(id) { return reason }
        if chatHasBlockingCard(id) || cards.contains(where: { !$0.isPlanStep }) {
            return L10n.text("Чат ждёт пользователя: разрешения, ответа, действия во вкладке или решения по карточке.",
                             "The chat waits for the user: an approval, an answer, an action in a tab or a decision on a card.")
        }
        if isBusy(threadID: id) || isSending(threadID: id) || backgroundWorkChatIDs.contains(id) || isCrossReviewActive(chatID: id) || codingWorkerHoldsChat(id)
            || jobLedger.runs.contains(where: { $0.threadID == id && $0.status.active })
            || (chat.isOverviewHandler && overviewActions.records.contains { $0.projectID == chat.projectID && $0.usesHandler && $0.state.isActive }) {
            return L10n.text("Чат работает. Он не остановлен; архивируй его, когда он закончит.", "The chat is running. It was not stopped; archive it when it has finished.")
        }
        if queuedMessages.contains(where: { $0.threadID == id }) || chat.limitResume?.isArmed == true || restartWaitingChatIDs.contains(id)
            || handoffPlanCountdown(forChatID: id) != nil {
            return L10n.text("У чата есть сообщения в очереди или назначенное продолжение.", "The chat has queued messages or a scheduled continuation.")
        }
        if !allowUnfinishedPlanStep, !cards.isEmpty || isChatProtectedByActiveHandoffPlan(chat) {
            return L10n.text("Чат нужен незавершённому плану: план создан в этом чате, его шаг не закончен, или следующий шаг ещё не запущен. После архивирования карточка следующего шага может пропасть. Сообщи это пользователю; только после его подтверждения повтори вызов с `allow_unfinished_plan_step: true`.",
                             "An unfinished plan needs the chat: the plan was created in it, its step is not completed, or the next step has not started. Archiving it can lose the card of the next step. Tell the user; only after the user confirms, call again with `allow_unfinished_plan_step: true`.")
        }
        return nil
    }
}
