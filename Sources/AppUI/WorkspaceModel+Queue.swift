import Foundation
import AppCore
import AppTranscript
import AgentContract

/// One stretch in which a chat's queue does not move. The alert task fires at most once in it.
struct QueueWaitState {
    var since: Date
    var alert: Task<Void, Never>
}

@MainActor extension WorkspaceModel {
    var queuedMessages: [QueuedMessage] { state.queuedMessages ?? [] }
    var visibleQueue: [QueuedMessage] { queue(for: chatID) }
    func queue(for threadID: String?) -> [QueuedMessage] { queuedMessages.filter { $0.threadID == threadID } }
    func isQueuePaused(threadID: String) -> Bool { runs[threadID]?.queuePaused ?? true }
    /// Who paused the queue; nil while it is not paused. A pause nobody is recorded for is the user's.
    func queuePauseOwner(threadID: String) -> QueuePauseOwner? {
        isQueuePaused(threadID: threadID) ? state.queuePauseOwners?[threadID] ?? .user : nil
    }
    /// An automatic pause never takes over one the user made for messages that still wait.
    func pauseQueue(_ threadID: String, owner: QueuePauseOwner) {
        let keepsUserPause = owner != .user && isQueuePaused(threadID: threadID)
            && state.queuePauseOwners?[threadID] == .user && queuedMessages.contains { $0.threadID == threadID }
        runs[threadID, default: ChatRunState()].queuePaused = true
        if !keepsUserPause, hasChat(threadID) { setQueuePauseOwner(owner, for: threadID) }
        updateQueueWait(threadID)
    }
    func releaseQueue(_ threadID: String) {
        runs[threadID, default: ChatRunState()].queuePaused = false
        setQueuePauseOwner(nil, for: threadID)
        forgetColdRestore(threadID)
    }
    func setQueuePauseOwner(_ owner: QueuePauseOwner?, for threadID: String) {
        guard state.queuePauseOwners?[threadID] != owner else { return }
        var owners = state.queuePauseOwners ?? [:]
        owners[threadID] = owner
        state.queuePauseOwners = owners.isEmpty ? nil : owners
        persist()
    }
    func priorityMessageID(for threadID: String) -> String? { runs[threadID]?.priorityMessageID }
    func removeQueuedMessage(_ id: String) {
        guard !runs.values.contains(where: { $0.priorityMessageID == id }) else { return }
        if queueEdit?.id == id { queueEdit = nil }
        coordinator.forgetPage(for: id)
        state.queuedMessages = queuedMessages.filter { $0.id != id }
        persist()
    }
    /// Messages the drain has claimed: "Interrupt and send" chose them, or their interruption finished and they go out next.
    var claimedQueueIDs: Set<String> {
        Set(runs.values.flatMap { [$0.priorityMessageID, $0.interruptedFor].compactMap { $0 } })
    }
    /// A claimed message can be neither edited nor moved, and nothing moves past it.
    func queuedMessageIsClaimed(_ id: String) -> Bool { claimedQueueIDs.contains(id) }
    /// The chat's queue can be edited and reordered: not archived and not being archived or deleted.
    func canChangeQueue(_ threadID: String) -> Bool {
        chatIsAvailable(threadID) && !isChangingChat(threadID) && !isArchived(threadID)
    }
    /// Replaces a queued message's text; its ID, place, model and effort stay. Everything here runs on the main actor, and
    /// the drain takes a message out of the queue before its first suspension, so an edit either lands before the dequeue
    /// and goes out, or finds the message gone and is refused with a notice. Nothing is sent from here.
    @discardableResult
    func editQueuedMessage(_ id: String, text: String, threadID: String) -> QueueChange {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return .unchanged }
        guard let index = queuedMessages.firstIndex(where: { $0.id == id }) else {
            refuseQueueEdit(text, threadID: threadID, notice: L10n.text("Сообщение уже вышло из очереди, правка не применена.",
                                                                        "The message already left the queue; the edit was not applied."))
            return .gone
        }
        guard !queuedMessageIsClaimed(id), canChangeQueue(threadID) else {
            refuseQueueEdit(text, threadID: threadID, notice: L10n.text("Сообщение уже отправляется, правка не применена.",
                                                                        "The message is already being sent; the edit was not applied."))
            return .claimed
        }
        guard queuedMessages[index].text != text else { return .unchanged }
        state.queuedMessages?[index].text = text
        // The user's wording is the user's message; the coordinator can no longer take it back.
        if let origin = queuedMessages[index].origin, origin != .user {
            state.queuedMessages?[index].origin = .user
            state.queuedMessages?[index].coordinatorActionID = nil
        }
        persist()
        AppLog.delivery.notice("Queued message edited in chat \(threadID, privacy: .public)")
        return .applied
    }
    /// Opens the in-place editor on a queued message that is still waiting.
    @discardableResult
    func beginQueueEdit(_ id: String) -> Bool {
        guard let message = queuedMessages.first(where: { $0.id == id }), !queuedMessageIsClaimed(id), canChangeQueue(message.threadID) else { return false }
        queueEdit = QueueEditSession(message)
        return true
    }
    func cancelQueueEdit() { queueEdit = nil }
    /// Saves the open edit; a blank text keeps the editor open (removing the message is a separate action).
    @discardableResult
    func saveQueueEdit() -> QueueChange {
        guard let edit = queueEdit, edit.draft.hasMessage else { return .unchanged }
        queueEdit = nil
        return editQueuedMessage(edit.id, text: edit.draft.text, threadID: edit.threadID)
    }
    /// The drain took the message under edit: the edit closes, and a changed text is refused with a notice instead of being lost.
    private func closeQueueEdit(dequeued id: String) {
        guard let edit = queueEdit, edit.id == id else { return }
        queueEdit = nil
        guard edit.draft.text != edit.original, edit.draft.hasMessage else { return }
        refuseQueueEdit(edit.draft.text, threadID: edit.threadID, notice: L10n.text("Сообщение ушло агенту до сохранения правки, отправлен прежний текст.",
                                                                                     "The message went to the agent before the edit was saved; the earlier text was sent."))
    }
    /// A refused edit keeps the user's text: it goes into the empty composer of the open chat or the coordinator, and the notice says so.
    private func refuseQueueEdit(_ text: String, threadID: String, notice: String) {
        guard hasChat(threadID) else { return } // The chat itself was deleted.
        AppLog.delivery.notice("Queued message edit refused in chat \(threadID, privacy: .public): it is no longer waiting")
        let onCoordinator = threadID == coordinator.chat?.id
        let field = onCoordinator ? coordinator.composer : threadID == chatID && !isArchived(threadID) ? composer : nil
        if let field, !field.hasText {
            field.text = text
            if onCoordinator { coordinator.flushDraft() }
            error = notice + L10n.text(" Исправленный текст в поле ввода.", " The edited text is in the composer.")
        } else {
            error = notice
        }
    }
    func canMoveQueuedMessage(_ id: String, by offset: Int) -> Bool { movedQueue(id, by: offset) != nil }
    /// Moves a message up (negative) or down among its chat's queued messages; delivery follows the new order.
    @discardableResult
    func moveQueuedMessage(_ id: String, by offset: Int) -> QueueChange {
        applyQueueMove(id, movedQueue(id, by: offset))
    }
    /// Drag and drop: moves a message onto another one's place, before it when moving up and after it when moving down.
    @discardableResult
    func moveQueuedMessage(_ id: String, onto targetID: String) -> QueueChange {
        guard let message = queuedMessages.first(where: { $0.id == id }) else { return .gone }
        let chat = queuedMessages.filter { $0.threadID == message.threadID }
        guard let target = chat.firstIndex(where: { $0.id == targetID }) else { return .unchanged }
        return applyQueueMove(id, canChangeQueue(message.threadID) ? queuedMessages.movingQueued(id, toChatPosition: target, pinned: claimedQueueIDs) : nil)
    }
    private func movedQueue(_ id: String, by offset: Int) -> [QueuedMessage]? {
        guard let message = queuedMessages.first(where: { $0.id == id }), canChangeQueue(message.threadID),
              let position = queuedMessages.filter({ $0.threadID == message.threadID }).firstIndex(where: { $0.id == id }) else { return nil }
        let target = position + offset
        guard target >= 0, target < queuedMessages.filter({ $0.threadID == message.threadID }).count else { return nil }
        return queuedMessages.movingQueued(id, toChatPosition: target, pinned: claimedQueueIDs)
    }
    private func applyQueueMove(_ id: String, _ moved: [QueuedMessage]?) -> QueueChange {
        guard let message = queuedMessages.first(where: { $0.id == id }) else { return .gone }
        guard let moved else {
            let claimed = claimedQueueIDs
            let blocked = !canChangeQueue(message.threadID) || queuedMessages.contains { $0.threadID == message.threadID && claimed.contains($0.id) }
            return blocked ? .claimed : .unchanged
        }
        state.queuedMessages = moved
        persist()
        return .applied
    }
    func sendQueuedMessageNow(_ id: String) async {
        guard let message = queuedMessages.first(where: { $0.id == id }), chatIsAvailable(message.threadID), chatConnected(message.threadID),
              !isChangingChat(message.threadID), !isArchived(message.threadID) else { return }
        let thread = message.threadID
        guard !codingWorkerHoldsChat(thread) else { noteMessageWaitsForCodingWorker(); return }
        let run = runs[thread] ?? ChatRunState()
        guard !run.sending, run.priorityMessageID == nil,
              !run.running || run.turnID != nil else { return }
        state.queuedMessages = [message] + queuedMessages.filter { $0.id != id }
        persist()
        if !run.running {
            releaseQueue(thread)
            scheduleQueue(threadID: thread)
            return
        }
        guard let turn = run.turnID else { return }
        runs[thread, default: ChatRunState()].priorityMessageID = id
        pauseQueue(thread, owner: .user)
        do {
            try await clientForChat(thread).interrupt(sessionForChat(thread), turn: turn)
            // Only matching turn/completed releases this chat's next message.
        } catch {
            if runs[thread]?.priorityMessageID == id {
                runs[thread, default: ChatRunState()].priorityMessageID = nil
                pauseQueue(thread, owner: .appError)
                self.error = error.localizedDescription
            }
        }
    }
    /// Combines every unclaimed queued message of `threadID` into one message in order and sends it now
    /// (interrupting the running turn first when the chat is busy).
    func sendAllQueuedMessagesNow(threadID: String) async {
        let messages = queuedMessages.filter { $0.threadID == threadID }
        guard !messages.isEmpty, chatIsAvailable(threadID), chatConnected(threadID),
              !isChangingChat(threadID), !isArchived(threadID) else { return }
        guard !codingWorkerHoldsChat(threadID) else { noteMessageWaitsForCodingWorker(); return }
        if messages.count == 1 {
            await sendQueuedMessageNow(messages[0].id)
            return
        }
        let claimed = claimedQueueIDs
        guard messages.allSatisfy({ !claimed.contains($0.id) }) else { return }
        let run = runs[threadID] ?? ChatRunState()
        guard !run.sending, run.priorityMessageID == nil,
              !run.running || run.turnID != nil else { return }
        if let edit = queueEdit, messages.contains(where: { $0.id == edit.id }) { queueEdit = nil }
        let first = messages[0], last = messages[messages.count - 1]
        let combinedText = messages.map(\.text).joined(separator: "\n\n")
        let sharedOrigin = messages.allSatisfy { $0.origin == first.origin } ? first.origin : nil
        let combined = QueuedMessage(
            id: "local-user:" + UUID().uuidString,
            threadID: threadID,
            projectID: first.projectID,
            text: combinedText,
            model: last.model,
            effort: last.effort,
            origin: sharedOrigin
        )
        let mergedIDs = Set(messages.map(\.id))
        state.queuedMessages = [combined] + queuedMessages.filter { !mergedIDs.contains($0.id) }
        persist()
        await sendQueuedMessageNow(combined.id)
    }
    /// Queues the fixed continuation message for chats that requested the restart; it is
    /// delivered like any queued message, with the chat's own model, route and failure handling.
    /// Keeps a message that arrived while the app was quitting. Nothing was delivered; the entry is marked so the next
    /// launch sends it (`releaseQueueHeldForRestart`). The queue stays paused: the quit was judged idle already.
    func holdForRestart(_ message: QueuedMessage, first: Bool) {
        var held = message; held.heldForRestart = true
        items.removeAll { $0.id == message.id }
        coordinator.remove(message.id)
        let others = queuedMessages.filter { $0.id != message.id }
        state.queuedMessages = first ? [held] + others : others + [held]
        pauseQueue(message.threadID, owner: .appError)
        AppLog.delivery.notice("Message for chat \(message.threadID, privacy: .public) held for the next launch: the app is quitting; nothing was delivered")
        persist()
    }
    /// Sends the messages held at the last quit in every chat whose agent is connected; the others stay in the
    /// paused queue, visible in the chat, until the user resumes it.
    func releaseQueueHeldForRestart() {
        var released: Set<String> = [], cleared = false
        for (index, message) in queuedMessages.enumerated() where message.heldForRestart == true {
            state.queuedMessages?[index].heldForRestart = nil
            cleared = true
            let id = message.threadID
            guard chatIsAvailable(id), chatConnected(id), chatAuthenticated(id), !isArchived(id), !isChangingChat(id) else { continue }
            releaseQueue(id)
            released.insert(id)
        }
        guard cleared else { return }
        AppLog.delivery.notice("Messages held at the last quit: queue released in \(released.count, privacy: .public) chat(s)")
        persist()
        for id in released { scheduleQueue(threadID: id) }
    }
    func continueAfterRestart(_ chatIDs: [String]) {
        let queued = chatIDs.filter { queueContinuation($0, text: RestartContinuation.message) }
        pauseUnqueuedPlannedRestartAutoAdvancePlans(queuedChatIDs: Set(queued))
        guard !queued.isEmpty else { return }
        AppLog.lifecycle.notice("Restart continuation queued for \(queued.count, privacy: .public) chat(s)")
    }
    /// Queues an app-written continuation; with `removingLimitResume` the chat's limit-resume record goes in the same
    /// state change, so the continuation is queued at most once. It is delivered like any queued message.
    @discardableResult
    func queueContinuation(_ id: String, text: String, localID: String = "local-user:" + UUID().uuidString,
                           removingLimitResume: Bool = false, model: String? = nil, effort: String? = nil) -> Bool {
        guard let index = chatIndex(id), !state.chats[index].isArchived, chatIsAvailable(id) else { return false }
        let chat = state.chats[index]
        if removingLimitResume { state.chats[index].limitResume = nil }
        // The app wrote it: the coordinator may answer it but not act on other chats.
        coordinator.registerTrigger(.appInitiated, for: localID, chatID: id)
        state.queuedMessages = queuedMessages + [QueuedMessage(id: localID, threadID: id,
            projectID: chat.projectID, text: text, model: model ?? dispatchModel(chat), effort: effort ?? dispatchEffort(chat))]
        releaseQueue(id)
        persist()
        scheduleQueue(threadID: id)
        return true
    }
    /// The chat directory server's command line (Claude, Codex and Antigravity): every interactive chat gets
    /// read-only access to other chats (`list_chats`, `read_chat`, `search_chats`, `chat_outline`, `read_messages`,
    /// `inspect_chat`) without per-chat permission; diagnostics, host tools, mobile install and cross-review keep
    /// their existing role and project gates.
    var hasDeliverableQueue: Bool {
        queuedMessages.contains { message in runs[message.threadID].map { !$0.queuePaused } ?? false }
    }
    /// What keeps the app from being idle, listed in the Restart menu while a restart waits.
    var restartBlockers: [String] {
        func title(_ id: String) -> String { chat(id)?.title ?? L10n.text("новый чат", "new chat") }
        var reasons: Set<String> = []
        if isBootstrapping || isLaunchConnecting || anyAgentConnecting { reasons.insert(L10n.text("Подключение к агентам", "Connecting to agents")) }
        for (id, run) in runs where run.sending
            || (run.running && !deadlockedRestartInitiatorChatIDs.contains(id) && !isTurnStalled(chatID: id, turnID: run.turnID)) {
            reasons.insert(id.hasPrefix("job:") ? L10n.text("Запуск задания", "Scheduled run starting") : L10n.text("Выполняется: ", "Running: ") + title(id))
        }
        for id in Set(codingWorkers.keys).union(stoppingWorkers.keys) { reasons.insert(L10n.text("Работает кодер: ", "Coding worker running: ") + title(id)) }
        for id in crossReviews.keys { reasons.insert(L10n.text("Идёт кросс-ревью: ", "Cross-review running: ") + title(id)) }
        for action in pending { reasons.insert(L10n.text("Ждёт твоего действия: ", "Waiting for your action: ") + title(action.threadID)) }
        for id in backgroundWorkChatIDs.subtracting(deadlockedRestartInitiatorChatIDs) { reasons.insert(L10n.text("Ждёт фоновые задачи: ", "Waiting for background tasks: ") + title(id)) }
        for message in queuedMessages where runs[message.threadID].map({ !$0.queuePaused }) ?? false {
            reasons.insert(L10n.text("Сообщение в очереди: ", "Queued message: ") + title(message.threadID))
        }
        for run in jobLedger.runs where run.status.active { reasons.insert(L10n.text("Задание: ", "Scheduled task: ") + run.name) }
        for summary in activeArchiveSummaries.values {
            reasons.insert(L10n.text("Сводка архива для чата «\(title(summary.threadID))»", "Archive summary for “\(title(summary.threadID))”"))
        }
        if archiveSummaryQueueUpdating {
            reasons.insert(L10n.text("Сохранение очереди сводок", "Saving archive summary queue"))
        }
        if overviewActions.isWorking { reasons.insert(L10n.text("Действие карточки проекта", "Project card action")) }
        if sqliteBackupStatus?.running == true { reasons.insert(L10n.text("Идёт резервное копирование баз", "Database backup running")) }
        for id in restoringChatIDs { reasons.insert(L10n.text("Сессия возвращается из Google Drive: ", "Restoring a session from Google Drive: ") + title(id)) }
        // Keep restart reasons clean without legacy handoff preparation.
        if !deletingChatIDs.isEmpty || !archivingChatIDs.isEmpty { reasons.insert(L10n.text("Архивирование или удаление чатов", "Archiving or deleting chats")) }
        if chatControlRequestsInFlight > 0 { reasons.insert(L10n.text("Координатор управляет чатом", "The coordinator is controlling a chat")) }
        for id in coordinatorAccess.activeLiveTriage.values { reasons.insert(L10n.text("Координатор проверяет запрос: ", "The coordinator is checking a request: ") + title(id)) }
        for name in verificationObserver.activeExecutorProjects(in: state.projects) {
            reasons.insert(L10n.text("Ждёт завершения проверки проекта: ", "Waiting for project verification: ") + name)
        }
        if autonomySelfCheck.isRunning { reasons.insert(L10n.text("Идёт самопроверка автономности", "Autonomy self-check running")) }
        return reasons.sorted()
    }
    /// The title of a chat that keeps the app from being idle.
    var restartBlockingChatTitle: String? {
        let ids = Set(busyChatIDs).union(backgroundWorkChatIDs).subtracting(deadlockedRestartInitiatorChatIDs).union(pending.map(\.threadID)).union(codingWorkers.keys).union(crossReviews.keys)
        return ids.compactMap { chat($0)?.title }.min()
    }
    func resumeQueue() { if let chatID { resumeQueue(threadID: chatID) } }
    func resumeQueue(threadID: String) {
        guard canChangeQueue(threadID) else { return }
        releaseQueue(threadID)
        scheduleQueue(threadID: threadID)
    }
    /// The user's "Retry": connects the agent when it is offline or signed out, then releases the queue.
    func retryQueue(threadID: String) async {
        guard canChangeQueue(threadID), !queue(for: threadID).isEmpty else { return }
        guard !isWorktreeMissing(forChat: threadID) else { markChatWorktreeMissing(threadID); return }
        if let connection = connectionOfChat(threadID), !chatConnected(threadID) || !chatAuthenticated(threadID) { await connect(connection) }
        resumeQueue(threadID: threadID)
    }
    /// The user's "Clear queue". A message that "Interrupt and send" chose stays, as in `removeQueuedMessage`.
    func clearQueue(threadID: String) {
        for message in queue(for: threadID) { removeQueuedMessage(message.id) }
    }
    /// The agent is connected and signed in: queues that waited only for that move again. A paused queue and a chat whose
    /// last turn has an unknown outcome stay for the user (PERMISSIONS.md, invariant 13).
    func wakeQueuedChats(for connection: AgentConnectionID) {
        for id in Set(queuedMessages.map(\.threadID)) where connectionOfChat(id) == connection
            && !isQueuePaused(threadID: id) && chat(id)?.turnInFlightID == nil {
            scheduleQueue(threadID: id)
        }
    }
    /// Why the chat's queue does not move; nil for an empty queue and while a turn or a send runs. A send that restores the session has a reason.
    func queueWaitReason(for threadID: String) -> QueueWaitReasonCode? {
        if isWorktreeMissing(forChat: threadID) { return .worktreeMissing }
        guard let next = queuedMessages.first(where: { $0.threadID == threadID }) else { return nil }
        if codingWorkerHoldsChat(threadID) { return .codingWorkerHoldsChat }
        if restoringChatIDs.contains(threadID) { return .restoringSession }
        let run = runs[threadID] ?? ChatRunState()
        if run.running || run.sending || run.priorityMessageID != nil { return nil }
        if !chatIsAvailable(threadID) { return .chatUnavailable }
        if isChangingChat(threadID) { return .isChangingChat }
        if chat(threadID)?.takesMessages != true { return .chatNotAcceptingMessages }
        if run.queuePaused { return .queuePaused }
        if project(next.projectID) == nil { return .missingProject }
        let agent = agentState(connectionOfChat(threadID))
        if agent.connected && agent.authenticated { return .queueWaiting }
        if agent.connecting { return .agentConnecting }
        return agent.connected ? .authRequired : .agentOffline
    }
    /// Starts or ends the chat's waiting stretch after a change of its queue or run.
    func updateQueueWait(_ threadID: String) {
        guard queuedMessages.contains(where: { $0.threadID == threadID }), queueWaitReason(for: threadID) != nil else {
            queueWaitStates.removeValue(forKey: threadID)?.alert.cancel()
            return
        }
        guard queueWaitStates[threadID] == nil else { return }
        let delay = queueWaitAlertDelay
        queueWaitStates[threadID] = QueueWaitState(since: Date(), alert: Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            self?.alertQueueWait(threadID)
        })
    }
    private func alertQueueWait(_ threadID: String) {
        updateQueueWait(threadID)
        // The queue of an archived chat waits because the user archived it.
        guard let wait = queueWaitStates[threadID], let reason = queueWaitReason(for: threadID), !isArchived(threadID) else { return }
        let id = "queue-wait:\(threadID):\(Int(wait.since.timeIntervalSince1970))"
        AppLog.delivery.notice("Queue of chat \(threadID, privacy: .public) does not move: \(reason.rawValue, privacy: .public)")
        postNotice(threadID: threadID, title: reason.localizedTitle(), identifier: id, body: reason.localizedHint())
        mobileRemote.postPush(thread: threadID, id: id, subject: .queueWaiting(reason: reason))
    }
    func isWorktreeMissing(forChat id: String) -> Bool {
        // A chat that gave its warm slot back gets a folder with its next message.
        guard let chat = chat(id), chat.worktree?.poolDetached != true else { return false }
        return chat.isWorktreeMissing || chat.worktree.map { !FileManager.default.fileExists(atPath: $0.workingDirectory) } == true
    }
    func markMissingWorktreesOnLaunch() {
        for chat in activeChats where !chat.isWorktreeMissing && isWorktreeMissing(forChat: chat.id) { markChatWorktreeMissing(chat.id) }
    }
    /// The chat's folder is gone, and nothing goes to the project folder instead. Queued messages and the `attempted` one are
    /// not sent; their text is kept in `worktreeMissingClearedText`, and the user's own text also in an empty composer.
    func markChatWorktreeMissing(_ id: String, attempted: String? = nil, origin: MessageOrigin = .user) {
        guard let index = chatIndex(id) else { return }
        if !state.chats[index].isWorktreeMissing {
            state.chats[index].worktreeMissing = true
            AppLog.lifecycle.notice("Worktree of chat \(id, privacy: .public) is missing")
        }
        lastDeliveryErrorCode[id] = QueueWaitReasonCode.worktreeMissing.rawValue
        let queued = queue(for: id)
        var unsent = queued.map { (text: $0.text, origin: $0.origin ?? .user) }
        if let attempted, !attempted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { unsent.append((attempted, origin)) }
        if !queued.isEmpty {
            state.queuedMessages = queuedMessages.filter { $0.threadID != id }
            runs[id]?.priorityMessageID = nil
            runs[id]?.interruptedFor = nil
            for message in queued {
                closeQueueEdit(dequeued: message.id)
                coordinator.forgetPage(for: message.id)
            }
        }
        // A second attempt with the same text adds nothing.
        for message in unsent {
            let kept = worktreeMissingClearedText[id]
            if kept == message.text || kept?.hasSuffix("\n\n" + message.text) == true { continue }
            worktreeMissingClearedText[id] = [kept, message.text].compactMap { $0 }.joined(separator: "\n\n")
        }
        let own = unsent.filter { $0.origin == .user }.map(\.text).joined(separator: "\n\n")
        if !own.isEmpty { updateDraft(chatID: id) { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? own : $0 } }
        persist()
        if !unsent.isEmpty {
            let reason = QueueWaitReasonCode.worktreeMissing
            error = reason.localizedHint()
            postNotice(threadID: id, title: reason.localizedTitle(), identifier: "worktree-missing:" + id, body: reason.localizedHint())
        }
        mobileRemote.requestPublication(immediate: true)
    }
    /// The message that can go out now, with its project.
    private func nextDeliverable(_ threadID: String) -> (message: QueuedMessage, project: Project)? {
        let run = runs[threadID] ?? ChatRunState()
        guard !codingWorkerHoldsChat(threadID), !waitsForColdRestoreRetry(threadID),
              chatIsAvailable(threadID), !isChangingChat(threadID), chat(threadID)?.takesMessages == true, !run.queuePaused, !run.running, !run.sending, chatConnected(threadID), chatAuthenticated(threadID),
              let next = queuedMessages.first(where: { $0.threadID == threadID }),
              let project = state.projects.first(where: { $0.id == next.projectID }) else { return nil }
        return (next, project)
    }
    private func drainQueue(threadID: String) async {
        if !isBusy(threadID: threadID), !isSending(threadID: threadID), isWorktreeMissing(forChat: threadID) {
            markChatWorktreeMissing(threadID)
            return
        }
        // The messages stay in the queue during a restore, which can take minutes; the user can change them, the queue and the chat.
        if sessionMayBeAway(threadID), nextDeliverable(threadID) != nil {
            guard await restoreSessionForQueue(threadID) else { updateQueueWait(threadID); return }
        }
        guard let (next, project) = nextDeliverable(threadID) else { return }
        let run = runs[threadID] ?? ChatRunState()
        runs[threadID, default: ChatRunState()].sending = true
        updateQueueWait(threadID)
        defer {
            runs[threadID, default: ChatRunState()].sending = false
            scheduleQueue(threadID: threadID)
        }
        let afterInterrupt = run.interruptedFor == next.id
        runs[threadID, default: ChatRunState()].interruptedFor = nil
        var batch: [QueuedMessage] = [next]
        // Only the user's own messages are joined: a joined message has one author and one coordinator action.
        func joins(_ message: QueuedMessage) -> Bool { (message.origin ?? .user) == .user }
        if !afterInterrupt && joins(next) && !next.id.hasPrefix(CrossReviewRequest.queueLocalIDPrefix) {
            let threadQueue = queuedMessages.filter { $0.threadID == threadID }
            for item in threadQueue.dropFirst() {
                guard joins(item), !item.id.hasPrefix(CrossReviewRequest.queueLocalIDPrefix),
                      item.projectID == next.projectID, item.model == next.model, item.effort == next.effort,
                      coordinator.trigger(for: item.id) == coordinator.trigger(for: next.id) else { break }
                batch.append(item)
            }
        }
        let batchIDs = Set(batch.map(\.id))
        let previousQueue = state.queuedMessages
        state.queuedMessages = queuedMessages.filter { !batchIDs.contains($0.id) }
        for item in batch { closeQueueEdit(dequeued: item.id) }
        do { try await store.save(state) }
        catch {
            state.queuedMessages = previousQueue
            pauseQueue(threadID, owner: .appError)
            self.error = error.localizedDescription
            return
        }
        // The batch goes out under the first message's ID, with its page.
        for item in batch.dropFirst() { coordinator.forgetPage(for: item.id) }
        let combinedText = batch.map(\.text).joined(separator: "\n\n")
        _ = await deliver(text: combinedText, project: project, threadID: threadID, localID: next.id,
                      selectedModel: next.model, selectedEffort: next.effort, afterInterrupt: afterInterrupt,
                      origin: next.origin ?? .user, coordinatorActionID: next.coordinatorActionID)
    }
    func scheduleQueue(threadID: String) {
        updateQueueWait(threadID)
        let run = runs[threadID] ?? ChatRunState()
        guard !run.queuePaused, !run.running, !run.sending, !codingWorkerHoldsChat(threadID), !waitsForColdRestoreRetry(threadID),
              queuedMessages.contains(where: { $0.threadID == threadID }) else { return }
        Task { await drainQueue(threadID: threadID) }
    }
}
