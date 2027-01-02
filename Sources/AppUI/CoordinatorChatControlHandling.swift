import AgentContract
import AppCore
import Foundation

/// What started the coordinator's turn. Only the app sets it, before the message goes out; the agent cannot claim another one.
/// A turn without a trigger has no authority to change other chats.
enum CoordinatorTurnTrigger: Equatable {
    enum AutonomousKind: String { case digest, stallRecovery, accessTriage }
    /// The user's own message.
    case user
    /// A turn the app started by the user's standing permission; it may act only on the named chats.
    case autonomous(kind: AutonomousKind, allowedChatIDs: Set<String>, stallSnapshot: TurnStallState? = nil)
    /// A continuation the app wrote: after a limit, a restart, an interruption or a background result.
    case appInitiated

    func allows(_ action: CoordinatorChatControlRequest.Action, on chatID: String) -> Bool {
        switch self {
        case .user: true
        case .autonomous(_, let chats, _): (action == .stop || action == .continueChat) && chats.contains(chatID)
        case .appInitiated: false
        }
    }
    var actionMode: CoordinatorActionRecord.Mode { self == .user ? .userRequested : .autonomous }
}

/// The coordinator's current turn. The nonce differs in every turn, so work that waited is not finished with a later turn's authority.
struct CoordinatorTurn: Equatable {
    let chatID: String
    let localID: String
    let trigger: CoordinatorTurnTrigger
    let nonce = UUID()
    let startedAt = Date()
    /// Nil until the engine confirms the message.
    var turnID: String?
}

/// Chat-control requests of the Overview coordinator (the decisions on it are in section 4 of the permission model).
/// The checks repeat what a person sees in the chat before acting; the user's own paths do the work.
@MainActor extension WorkspaceModel {
    private typealias Request = CoordinatorChatControlRequest
    private typealias Reply = CoordinatorChatControlReply

    /// Sent when `continue_chat` has no text.
    static let coordinatorContinueText = "Continue the work from where it stopped. First check the present state; do not repeat an action whose outcome is unknown."

    // MARK: Access

    /// The request folder and token file for the coordinator's server; nil when the token cannot be stored.
    /// Another coordinator chat gets another token.
    func chatControlAccess() -> (directory: String, tokenFile: String)? {
        let owner = coordinator.chat?.id
        if chatControlToken == nil || chatControlToken?.chatID != owner {
            chatControlToken = nil
            do { chatControlToken = (owner, try CoordinatorChatControlInbox.rotateToken(directory: chatControlDirectory)) }
            catch {
                AppLog.lifecycle.error("Chat control token not saved: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
        return (chatControlDirectory.path, CoordinatorChatControlInbox.tokenFile(in: chatControlDirectory).path)
    }

    func startChatControlWatcher() {
        chatControlWatcher?.cancel()
        // Replaces the token of the previous launch.
        _ = chatControlAccess()
        chatControlWatcher = Self.watchWrites(to: chatControlDirectory) { [weak self] in
            Task { @MainActor [weak self] in await self?.processChatControlRequests() }
        }
    }

    func processChatControlRequests() async {
        guard !shuttingDown else { return }
        let requests = CoordinatorChatControlInbox.take(directory: chatControlDirectory)
        chatControlRequestsInFlight += requests.count
        for request in requests {
            let reply = await answerChatControl(request)
            chatControlRequestsInFlight -= 1
            AppLog.lifecycle.notice("Coordinator \(request.action.rawValue, privacy: .public) of \(request.chatID ?? "all chats", privacy: .public): \(reply.status.rawValue, privacy: .public)")
            do { try CoordinatorChatControlInbox.answer(reply, directory: chatControlDirectory) }
            catch { AppLog.lifecycle.error("Chat control answer not saved: \(error.localizedDescription, privacy: .public)") }
        }
    }

    func answerChatControl(_ request: CoordinatorChatControlRequest) async -> CoordinatorChatControlReply {
        func refuse(_ message: String) -> Reply { Reply(id: request.id, status: .refused, message: message) }
        // An older coordinator chat has no authority, even while it is not archived.
        guard !shuttingDown, let own = coordinator.chat, request.sourceChatID == own.id, chatControlAccess() != nil,
              let token = chatControlToken?.value, CoordinatorChatControlInbox.matches(request.token, token) else {
            return refuse(L10n.text("Управлять чатами может только текущий координатор.", "Only the current coordinator can control chats."))
        }
        // An earlier request of the same batch may have taken long; nobody waits for this one any more.
        guard request.expiresAt > Date().timeIntervalSince1970 else {
            return refuse(L10n.text("Запрос устарел. Ничего не сделано.", "The request expired. Nothing was done."))
        }
        if request.action == .listPendingAccess { return pendingAccess(request) }

        guard let turn = coordinator.activeTurn, request.createdAt >= turn.startedAt.timeIntervalSince1970 else {
            return refuse(L10n.text("Неизвестно, кто начал этот ход координатора. Действие доступно после нового сообщения пользователя.",
                                    "It is not known what started this turn of the coordinator. The action is available after a new message from the user."))
        }
        if request.action.isPlanControl { return await answerPlanControl(request, turn: turn) }
        guard let target = state.chats.first(where: { $0.id.caseInsensitiveCompare(request.chatID ?? "") == .orderedSame }) else {
            return refuse(L10n.text("Чата с таким ID нет. Найди ID через `list_chats` или `search_chats`.", "No chat has this ID. Find the ID with `list_chats` or `search_chats`."))
        }
        guard turn.trigger.allows(request.action, on: target.id) else { return refuse(Self.coordinatorTriggerRefusal) }
        let reason = request.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !reason.isEmpty, reason.utf8.count <= Request.maximumReasonBytes else {
            return refuse(L10n.text("Укажи короткую причину действия.", "Give a short reason for the action."))
        }
        if let refusal = chatControlRefusal(target) { return Reply(id: request.id, status: .refused, message: refusal, title: target.title, project: project(target.projectID)?.name) }

        let result: ChatControlResult = switch request.action {
        case .sendMessage: await sendFromCoordinator(request, to: target, turn: turn)
        case .stop: await stopFromCoordinator(target, turn: turn)
        case .continueChat: await continueFromCoordinator(request, chat: target, turn: turn)
        case .setModel: setModelFromCoordinator(request, chat: target)
        case .decideAccess: await decideAccessFromCoordinator(request, chat: target, turn: turn, reason: reason)
        case .listPendingAccess, .launchHandoff, .launchPlan, .pausePlan, .resumePlan, .setPlanAutoAdvance, .appendPlanStep, .updatePlanStep, .advancePlanStep,
             .queuePlan, .dequeuePlan:
            ChatControlResult(.refused, "")
        }
        if let kind = result.logged, let outcome = result.outcome {
            logCoordinatorAction(id: request.id, kind: kind, mode: turn.trigger.actionMode, outcome: outcome, chat: target,
                                 summary: result.summary, reason: reason, undo: result.undo)
        }
        return Reply(id: request.id, status: result.status, message: result.message, title: target.title, project: project(target.projectID)?.name)
    }

    static var coordinatorTriggerRefusal: String {
        L10n.text("В этом ходе координатор не может выполнить действие: ход начал не пользователь. Предложи действие пользователю и дождись его сообщения.",
                  "The coordinator cannot do this in the present turn: the user did not start the turn. Suggest the action to the user and wait for a message.")
    }

    /// What one action did. Refusals and unchanged chats are not logged.
    struct ChatControlResult {
        var status: CoordinatorChatControlReply.Status
        var message: String
        var logged: CoordinatorActionRecord.Kind?
        var summary = ""
        var undo: CoordinatorActionRecord.Undo?
        init(_ status: CoordinatorChatControlReply.Status, _ message: String, logged: CoordinatorActionRecord.Kind? = nil, summary: String = "",
             undo: CoordinatorActionRecord.Undo? = nil) {
            self.status = status; self.message = message; self.logged = logged; self.summary = summary; self.undo = undo
        }
        var outcome: CoordinatorActionRecord.Outcome? {
            switch status {
            case .done: .done
            case .queued: .queued
            case .failed: .failed
            case .uncertain: .uncertain
            case .unchanged, .refused: nil
            }
        }
    }

    // MARK: Checks

    /// Holds for every action on the chat.
    private func chatControlRefusal(_ chat: Chat) -> String? {
        if chat.isCoordinator { return L10n.text("Это разговор координатора. Им управляет только пользователь.", "This is a coordinator conversation. Only the user controls it.") }
        if chat.isArchived { return L10n.text("Чат в архиве. Сначала верни его из архива.", "The chat is archived. Return it from the archive first.") }
        if chat.isScheduledRecord { return L10n.text("Это запись запуска по расписанию, а не чат.", "This is a record of a scheduled run, not a chat.") }
        return nil
    }

    /// The chat waits for the user's decision, which a message or a continuation must not go around.
    func chatHasBlockingCard(_ id: String) -> Bool {
        pending.contains { $0.threadID == id } || hasSettingsProposal(for: id) || browserAssist.items.contains { $0.chatID == id }
    }

    /// Why a message cannot go to the chat now, or nil.
    private func coordinatorMessageRefusal(_ chat: Chat) -> String? {
        if chatHasBlockingCard(chat.id) {
            return L10n.text("Чат ждёт пользователя: разрешения, ответа, действия во вкладке или решения по карточке.",
                             "The chat waits for the user: an approval, an answer, an action in a tab or a decision on a card.")
        }
        guard chatIsAvailable(chat.id), chatConnected(chat.id), chatAuthenticated(chat.id), !isChangingChat(chat.id) else {
            return L10n.text("Агент чата не подключён, или чат сейчас изменяется.", "The chat's agent is not connected, or the chat is being changed.")
        }
        return nil
    }

    // MARK: Actions

    private func sendFromCoordinator(_ request: CoordinatorChatControlRequest, to chat: Chat, turn: CoordinatorTurn) async -> ChatControlResult {
        let text = request.text ?? ""
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= Request.maximumTextBytes else {
            return .init(.refused, L10n.text("Сообщение должно содержать от 1 до 16000 байт UTF-8.", "A message must have 1 to 16000 UTF-8 bytes."))
        }
        if let refusal = coordinatorMessageRefusal(chat) { return .init(.refused, refusal) }
        guard request.interruptIfBusy == true, isBusy(threadID: chat.id) || isSending(threadID: chat.id) else {
            return await deliverFromCoordinator(text, to: chat, actionID: request.id, kind: .sendMessage)
        }

        guard let running = runningTurnID(for: chat.id), !isSending(threadID: chat.id), runs[chat.id]?.stopRequested != true,
              priorityMessageID(for: chat.id) == nil, !codingWorkerHoldsChat(chat.id), !isCrossReviewActive(chatID: chat.id) else {
            return .init(.refused, L10n.text("Ход сейчас нельзя безопасно прервать. Отправь сообщение без `interrupt_if_busy`: оно встанет в очередь.",
                                             "The turn cannot be interrupted safely now. Send the message without `interrupt_if_busy`: it waits in the queue."))
        }
        // Without its events the app cannot tell whether a tool runs.
        guard let activity = turnStallClock.turns[chat.id], activity.turnID == running, !activity.hasOpenCalls else {
            return .init(.refused, L10n.text("В чате выполняется вызов инструмента, прерывание может оставить его наполовину сделанным. Отправь сообщение без `interrupt_if_busy`: оно встанет в очередь.",
                                             "A tool call runs in the chat, and an interruption could leave it half done. Send the message without `interrupt_if_busy`: it waits in the queue."))
        }
        func withheld() -> ChatControlResult {
            .init(.uncertain, L10n.text("Остановка хода не подтверждена. Сообщение не отправлено. Проверь чат и не повторяй вызов.",
                                        "The stop of the turn is not confirmed. The message was not sent. Check the chat and do not repeat the call."),
                  logged: .sendMessage, summary: text)
        }
        guard await interruptThread(chat.id, pauseOwner: .coordinator),
              let end = await endOfTurn(running, in: chat.id), end.status == .cancelled || end.status == .completed, !end.hasError else { return withheld() }
        // The user may have acted in either chat while the turn was ending.
        guard !shuttingDown, coordinator.activeTurn?.nonce == turn.nonce, let current = self.chat(chat.id), chatControlRefusal(current) == nil,
              coordinatorMessageRefusal(current) == nil, !isBusy(threadID: chat.id), !isSending(threadID: chat.id) else {
            return .init(.failed, L10n.text("Ход остановлен, но за это время чат или ход координатора изменился. Сообщение не отправлено.",
                                            "The turn was stopped, but the chat or the coordinator's turn changed meanwhile. The message was not sent."),
                         logged: .sendMessage, summary: text)
        }
        return await deliverFromCoordinator(text, to: current, actionID: request.id, kind: .sendMessage, first: true, afterInterrupt: end.status == .cancelled)
    }

    /// Waits for the engine's own report about the turn. Nil means that its end is unknown.
    func endOfTurn(_ turnID: String, in chatID: String) async -> (status: AgentExecutionOutcome, hasError: Bool)? {
        let deadline = ContinuousClock.now + chatControlInterruptWait
        while true {
            if let end = completedTurns[chatID + ":" + turnID] { return end }
            guard ContinuousClock.now < deadline, !shuttingDown else { return nil }
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// `first` sends now, ahead of messages that wait in a paused queue; otherwise the message takes its place behind them.
    private func deliverFromCoordinator(_ text: String, to chat: Chat, actionID: String, kind: CoordinatorActionRecord.Kind,
                                        first: Bool = false, afterInterrupt: Bool = false) async -> ChatControlResult {
        guard let project = project(chat.projectID) else {
            return .init(.refused, L10n.text("Проект чата не найден.", "The chat's project was not found."))
        }
        // As with the user's own message, a plan does not go on by itself after somebody else steered its chat.
        noteUserActivityInChatForHandoffPlan(chat.id)
        let localID = "local-user:coordinator:" + actionID
        let outcome: DeliveryOutcome
        if first {
            outcome = await deliver(text: text, project: project, threadID: chat.id, localID: localID, selectedModel: dispatchModel(chat),
                                    selectedEffort: dispatchEffort(chat), afterInterrupt: afterInterrupt, origin: .coordinator, coordinatorActionID: actionID)
            // Messages that waited before the coordinator's stop go on after this one.
            if outcome == .accepted, queuePauseOwner(threadID: chat.id) == .coordinator {
                releaseQueue(chat.id)
                scheduleQueue(threadID: chat.id)
            }
        } else {
            outcome = await sendOrQueue(text, project: project, threadID: chat.id, localID: localID, model: dispatchModel(chat),
                                        effort: dispatchEffort(chat), origin: .coordinator, coordinatorActionID: actionID)
        }
        switch outcome {
        case .accepted:
            return .init(.done, L10n.text("Сообщение отправлено.", "The message was sent."), logged: kind, summary: text)
        case .queued:
            return .init(.queued, isQueuePaused(threadID: chat.id)
                ? L10n.text("Сообщение стоит в очереди чата. Очередь на паузе: оно уйдёт после её продолжения.",
                            "The message waits in the chat's queue. The queue is paused: the message goes out after the queue is resumed.")
                : L10n.text("Сообщение стоит в очереди чата и уйдёт после текущего хода.", "The message waits in the chat's queue and goes out after the present turn."),
                logged: kind, summary: text, undo: .cancelQueuedMessage(localID))
        case .rejected:
            return .init(.failed, L10n.text("Сообщение не отправлено: ", "The message was not sent: ") + (error ?? ""), logged: kind, summary: text)
        case .unknown:
            return .init(.uncertain, L10n.text("Доставка не подтверждена. Проверь чат и не повторяй вызов.",
                                               "The delivery is not confirmed. Check the chat and do not repeat the call."), logged: kind, summary: text)
        }
    }

    func stopFromCoordinator(_ chat: Chat, turn: CoordinatorTurn) async -> ChatControlResult {
        guard isBusy(threadID: chat.id) || isSending(threadID: chat.id) || codingWorkerHoldsChat(chat.id) || isCrossReviewActive(chatID: chat.id) else {
            return .init(.unchanged, L10n.text("Чат не работает.", "The chat is not running."))
        }
        let running = runningTurnID(for: chat.id)
        if case .autonomous(_, _, let stall?) = turn.trigger, stall.turnID != running {
            return .init(.refused, L10n.text("Зависший ход уже закончился.", "The stuck turn has already ended."))
        }
        let accepted = await interruptThread(chat.id, pauseOwner: .coordinator)
        // Before the engine names its turn the stop is only recorded, and the delivery carries it out.
        guard accepted || running == nil else {
            return .init(.uncertain, L10n.text("Агент не подтвердил остановку. Проверь чат и не повторяй вызов.",
                                               "The agent did not confirm the stop. Check the chat and do not repeat the call."), logged: .stop)
        }
        return .init(.done, L10n.text("Остановка запрошена. Очередь чата на паузе.", "The stop was requested. The chat's queue is paused."), logged: .stop)
    }

    func continueFromCoordinator(_ request: CoordinatorChatControlRequest, chat: Chat, turn: CoordinatorTurn) async -> ChatControlResult {
        let id = chat.id
        if let text = request.text, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text.utf8.count > Request.maximumTextBytes {
            return .init(.refused, L10n.text("Сообщение должно содержать от 1 до 16000 байт UTF-8.", "A message must have 1 to 16000 UTF-8 bytes."))
        }
        guard !isBusy(threadID: id), !isSending(threadID: id), !codingWorkerHoldsChat(id), !isCrossReviewActive(chatID: id) else {
            return .init(.refused, L10n.text("Чат работает.", "The chat is running."))
        }
        guard chat.turnInFlightID == nil, let last = chat.lastTurnOutcome, last != .uncertain else {
            return .init(.refused, L10n.text("Неизвестно, чем закончился последний ход чата. Продолжить его может только пользователь.",
                                             "The outcome of the chat's last turn is unknown. Only the user can continue it."))
        }
        if let refusal = coordinatorMessageRefusal(chat) { return .init(.refused, refusal) }
        let owner = queuePauseOwner(threadID: id)
        guard turn.trigger == .user || owner == nil || owner == .coordinator else {
            return .init(.refused, L10n.text("Чат остановил пользователь или ошибка. Продолжить его может только пользователь.",
                                             "The user or an error paused the chat. Only the user can continue it."))
        }
        if request.text == nil, queuedMessages.contains(where: { $0.threadID == id }) {
            resumeQueue(threadID: id)
            return .init(.done, L10n.text("Очередь чата продолжена.", "The chat's queue was resumed."), logged: .continueChat)
        }
        let result = await deliverFromCoordinator(request.text ?? Self.coordinatorContinueText, to: chat, actionID: request.id, kind: .continueChat, first: true)
        if result.status == .done, isQueuePaused(threadID: id) { resumeQueue(threadID: id) }
        return result
    }

    private func setModelFromCoordinator(_ request: CoordinatorChatControlRequest, chat: Chat) -> ChatControlResult {
        let id = chat.id
        guard !isBusy(threadID: id), !isSending(threadID: id), !isChangingChat(id) else {
            return .init(.refused, L10n.text("Чат работает или изменяется. Модель можно сменить, когда он закончит.",
                                             "The chat is running or being changed. The model can be changed when it has finished."))
        }
        guard let agent = chat.nativeSession?.connection, let index = chatIndex(id) else {
            return .init(.refused, L10n.text("Агент чата недоступен.", "The chat's agent is not available."))
        }
        let requested = (model: HandoffPlanAutoAdvance.normalizedSelection(request.model), effort: HandoffPlanAutoAdvance.normalizedSelection(request.effort))
        guard requested.model != nil || requested.effort != nil else {
            return .init(.refused, L10n.text("Укажи модель, уровень рассуждения или оба.", "Give a model, a reasoning effort or both."))
        }
        // An effort alone is checked against the chat's own model, not the project's default.
        let model = requested.model ?? dispatchModel(chat)
        if case .invalid(let failure) = validateHandoffModelSelection(agent: agent, model: model, effort: requested.effort, project: chat.projectID) {
            let models = handoffModelOptions(for: agent).map(\.id).joined(separator: ", ")
            let efforts = allowedHandoffEfforts(for: agent, modelID: model).joined(separator: ", ")
            return .init(.refused, failure.localizedDescription + L10n.text(" Модели: \(models). Уровни: \(efforts).", " Models: \(models). Efforts: \(efforts)."))
        }
        let previous = CoordinatorActionRecord.ModelSetting(model: chat.model, effort: chat.effort)
        if let wanted = requested.model, wanted != chat.model {
            setModel(wanted, chatAt: index)
            // Only what was asked changes, while the new model has the old effort.
            if requested.effort == nil, let effort = previous.effort, allowedHandoffEfforts(for: agent, modelID: wanted).contains(effort) { setEffort(effort, chatAt: index) }
        }
        if let effort = requested.effort, effort != state.chats[index].effort { setEffort(effort, chatAt: index) }
        let applied = CoordinatorActionRecord.ModelSetting(model: state.chats[index].model, effort: state.chats[index].effort)
        guard applied != previous else { return .init(.unchanged, L10n.text("Модель и уровень уже такие.", "The chat already has this model and effort.")) }
        func label(_ setting: CoordinatorActionRecord.ModelSetting) -> String {
            [setting.model, setting.effort ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
        }
        return .init(.done, L10n.text("Со следующего сообщения: \(label(applied)).", "From the next message on: \(label(applied))."),
                     logged: .setModel, summary: label(previous) + " → " + label(applied), undo: .restoreModel(previous, applied: applied))
    }

    /// Everything that waits for the user: requests first, then the cards by chat, then parked tabs. Only requests can be answered from here.
    private func pendingAccess(_ request: CoordinatorChatControlRequest) -> CoordinatorChatControlReply {
        func isAsked(_ chatID: String) -> Bool { request.chatID.map { chatID.caseInsensitiveCompare($0) == .orderedSame } ?? true }
        var items = pending.filter { isAsked($0.threadID) }.map { action in
            let interaction = action.interaction
            let (classification, text): (String, String?) = switch interaction.kind {
            case .approval: (interaction.command == nil ? "approval" : "command_approval", interaction.command)
            case .questions(let fields): ("question", fields.first?.text)
            case .form(let message, _): ("form", message)
            case .link(let message, _): ("link", message)
            case .unsupported(let message): ("unsupported", message)
            }
            return Reply.PendingAccess(chatID: action.threadID, requestID: action.id, tool: interaction.auditSource ?? interaction.origin.rawValue,
                                       classification: classification, title: text ?? interaction.reason ?? interaction.details)
        }
        for (chatID, reviews) in settingsProposalsByChat.sorted(by: { $0.key < $1.key }) where isAsked(chatID) {
            items += reviews.map { Reply.PendingAccess(kind: "settings_proposal", chatID: chatID, requestID: $0.id, tool: "settings_proposal",
                                                       classification: "settings_proposal", title: $0.coordinatorTitle) }
        }
        for (chatID, proposals) in handoffProposalsByChat.sorted(by: { $0.key < $1.key }) where isAsked(chatID) {
            items += proposals.map { Reply.PendingAccess(kind: "handoff_proposal", chatID: chatID, requestID: $0.id, tool: "handoff_proposal",
                                                         classification: $0.isPlanStep ? "plan_step" : "handoff", title: "\($0.targetProjectName) · \($0.title)") }
        }
        items += browserAssist.items.filter { isAsked($0.chatID ?? "") }.map {
            Reply.PendingAccess(kind: "browser_assist", chatID: $0.chatID ?? "", requestID: $0.id, tool: "browser_assist",
                                classification: $0.tab.state, title: $0.coordinatorTitle)
        }
        return Reply(id: request.id, status: .done, message: items.isEmpty ? L10n.text("Никто не ждёт решения.", "Nothing waits for a decision.")
            : L10n.text("Решение принимает только пользователь.", "Only the user decides."), requests: items)
    }

    /// Passes on the user's own decision about one yellow request. Everything else is answered only on the card.
    private func decideAccessFromCoordinator(_ request: CoordinatorChatControlRequest, chat: Chat, turn: CoordinatorTurn, reason: String) async -> ChatControlResult {
        guard turn.trigger == .user else { return .init(.refused, Self.coordinatorTriggerRefusal) }
        guard state.resolvedCoordinatorAccessMode == .live else {
            return .init(.refused, L10n.text("Координатор отвечает на запросы только в боевом режиме доступа. Ответить может пользователь на карточке.",
                                             "The coordinator answers requests only in the Live access mode. The user can answer on the card."))
        }
        let allow: Bool
        switch request.decision {
        case "allow_once": allow = true
        case "deny": allow = false
        default: return .init(.refused, L10n.text("Решение должно быть `allow_once` или `deny`.", "The decision must be `allow_once` or `deny`."))
        }
        guard let action = pending.first(where: { $0.threadID == chat.id && $0.id.caseInsensitiveCompare(request.requestID ?? "") == .orderedSame }) else {
            return .init(.refused, L10n.text("Такого запроса в чате нет. Возможно, на него уже ответили.", "The chat has no such request. It may have been answered already."))
        }
        guard case .yellow = await classifyAccess(action) else {
            return .init(.refused, L10n.text("На этот запрос отвечает только пользователь на карточке: это не простая очистка временных папок или кэша сборки.",
                                             "Only the user answers this request, on its card: it is not plain cleanup of temporary or build folders."))
        }
        // The user, the switch or the live check may have acted meanwhile.
        guard !shuttingDown, coordinator.activeTurn?.nonce == turn.nonce, state.resolvedCoordinatorAccessMode == .live, canAnswerAccess(action) else {
            return .init(.refused, L10n.text("За время проверки запрос, режим или ход координатора изменился. Ответ не отправлен.",
                                             "The request, the mode or the coordinator's turn changed during the check. No answer was sent."))
        }
        let failure = await answerAccess(action, allow: allow)
        finishAccessAnswer(action, allowed: allow, mode: .userRequested, reason: reason, failure: failure)
        let kind: CoordinatorActionRecord.Kind = allow ? .accessAllowOnce : .accessManualDeny
        let command = action.interaction.approvalMetadata?.rawCommand ?? ""
        guard failure == nil else {
            return .init(.uncertain, L10n.text("Ответ не подтверждён. Проверь чат и не повторяй вызов.", "The answer is not confirmed. Check the chat and do not repeat the call."),
                         logged: kind, summary: command)
        }
        return .init(.done, allow ? L10n.text("Команда разрешена один раз.", "The command was allowed once.")
            : L10n.text("В запросе отказано.", "The request was declined."), logged: kind, summary: command)
    }

    // MARK: Action log

    func logCoordinatorAction(id: String, kind: CoordinatorActionRecord.Kind, mode: CoordinatorActionRecord.Mode, outcome: CoordinatorActionRecord.Outcome,
                              chat: Chat, summary: String = "", reason: String = "", undo: CoordinatorActionRecord.Undo? = nil) {
        state.logCoordinatorAction(CoordinatorActionRecord(id: id, kind: kind, mode: mode, outcome: outcome, chatID: chat.id, chatTitle: chat.title,
                                                           projectName: project(chat.projectID)?.name, summary: summary, reason: reason, undo: undo))
        persist()
    }

    /// Nothing has happened since that the undo would destroy.
    func canUndoCoordinatorAction(_ record: CoordinatorActionRecord) -> Bool {
        guard record.undoneAt == nil, let undo = record.undo, !shuttingDown else { return false }
        if undo.kind == .disablePlanAutoAdvance {
            guard let control = undo.planID.map({ handoffPlanControl(for: $0) }) else { return false }
            return control.autoAdvanceEnabled && control.coordinatorManagedAutoAdvance == true && !control.isWithdrawn && control.finishedAt == nil
        }
        guard let chat = chat(record.chatID) else { return false }
        switch undo.kind {
        case .restoreModel:
            guard undo.previous != nil, let applied = undo.applied else { return false }
            return !chat.isArchived && chat.model == applied.model && chat.effort == applied.effort
                && !isBusy(threadID: chat.id) && !isSending(threadID: chat.id) && !isChangingChat(chat.id)
        case .unarchive: return chat.isArchived && canExplicitlyDeleteChat(chat.id)
        case .archive: return !chat.isArchived && canArchiveChat(chat.id) && !queuedMessages.contains { $0.threadID == chat.id }
        case .cancelQueuedMessage:
            return queuedMessages.contains { $0.id == undo.messageID && $0.origin == .coordinator && $0.coordinatorActionID == record.id && !queuedMessageIsClaimed($0.id) }
        case .disablePlanAutoAdvance, .unavailable: return false
        }
    }

    /// The user's click on Undo.
    func undoCoordinatorAction(_ id: String) async {
        guard let record = state.coordinatorActions?.last(where: { $0.id == id }), canUndoCoordinatorAction(record), let undo = record.undo else { return }
        let undone: Bool
        switch undo.kind {
        case .restoreModel:
            guard let index = chatIndex(record.chatID), let previous = undo.previous else { return }
            state.chats[index].model = previous.model
            state.chats[index].effort = previous.effort
            undone = true
        case .unarchive:
            undone = await setChatArchived(record.chatID, archived: false, revealArchive: false, openRestored: false)
        case .archive:
            await archiveChats([record.chatID])
            undone = isArchived(record.chatID)
        case .cancelQueuedMessage:
            guard let message = undo.messageID else { return }
            removeQueuedMessage(message)
            undone = !queuedMessages.contains { $0.id == message }
        case .disablePlanAutoAdvance:
            guard let planID = undo.planID else { return }
            disableHandoffPlanAutoAdvance(planID: planID)
            mobileRemote.requestPublication(immediate: true)
            undone = true
        case .unavailable: undone = false
        }
        guard undone, let index = state.coordinatorActions?.lastIndex(where: { $0.id == id }) else { return }
        state.coordinatorActions?[index].undoneAt = Date()
        persist()
    }
}
