import AppKit
import Foundation
import UserNotifications
import AppCore
import AgentContract

@MainActor extension WorkspaceModel {
    func enableNotifications() async {
        do {
            let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            notificationsAllowed = allowed
            notificationStatus = allowed ? L10n.text("Уведомления включены", "Notifications are on") : L10n.text("Уведомления запрещены в настройках macOS", "Notifications are disabled in macOS Settings")
        } catch { self.error = error.localizedDescription }
    }
    /// The turn's answer (or error) as one short line; persisted with the chat by `recordUnreadCompletion`.
    /// Returns the final answer of this turn.
    @discardableResult
    func recordRecap(threadID: String, failed: Bool, error: String?) -> String? {
        guard let index = chatIndex(threadID) else { return nil }
        let final = latestAnswers.removeValue(forKey: threadID)
        let answer = final
            ?? (chatID == threadID ? items.last(where: { $0.kind == "assistant" })?.text : nil)
        state.chats[index].lastTurnFailed = failed ? true : nil
        if state.chats[index].userJoined == true,
           !jobLedger.runs.contains(where: { $0.threadID == threadID && $0.status.active }) {
            let clean = !failed && answer.map { AttentionMarkers.blockers(in: $0).isEmpty } == true
            attentionState.followUpAttentionClearance[threadID] = clean ? .clean : .blocked
        }
        if let recap = TurnRecap.make((failed ? error : nil) ?? answer ?? "") { state.chats[index].recap = recap }
        return final
    }
    /// Chats that wait for the user (`ChatState`), most urgent first, without those whose reason has its own card on the page.
    /// Memoized per `AttentionChatsMemoKey` so repeated reads in `overviewWaiting`, `attentionNotices`, and `OverviewView`
    /// do not re-scan and re-sort `state.chats`.
    var attentionChats: [(chat: Chat, waiting: ChatState.Waiting)] {
        let key = AttentionChatsMemoKey(
            stateRevision: stateRevision,
            pendingRevision: pendingRevision,
            runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision,
            signals: chatStateSignals
        )
        if let cached = attentionChatsCache, cached.key == key {
            return cached.value
        }
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id))
        let context = chatStateContext()
        let computed = activeChats.compactMap { chat -> (chat: Chat, waiting: ChatState.Waiting)? in
            // The coordinator asks at the bottom of the same page.
            guard !hidden.contains(chat.projectID), !chat.isCoordinator, !chat.isWakeupAudit, !chat.isUnattendedIntegrator,
                  case .waiting(let waiting) = chatState(chat, context), !waiting.hasOwnCard else { return nil }
            return (chat: chat, waiting: waiting)
        }.sorted { $0.waiting != $1.waiting ? $0.waiting < $1.waiting : $0.chat.updated > $1.chat.updated }
        attentionChatsCache = (key, computed)
        return computed
    }
    /// Second line of a waiting chat: what the request asks, otherwise the turn's summary or recap.
    func attentionDetail(_ chat: Chat) -> String? {
        if let request = pending.first(where: { $0.threadID == chat.id }) {
            let reason = (request.interaction.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return reason.isEmpty ? request.title : request.title + ": " + reason
        }
        if settingsProposalsByChat[chat.id] != nil { return L10n.text("Агент просит доступ", "The agent asks for access") }
        if let handoff = handoffProposalsByChat[chat.id]?.first {
            return L10n.text("Хендофф в \(handoff.targetProjectName): \(handoff.title)",
                             "Handoff to \(handoff.targetProjectName): \(handoff.title)")
        }
        return chat.currentTurnCheck?.summary ?? chat.recap
    }
    func postNotice(threadID: String, title: String, identifier: String, completionID: String? = nil, actionID: String? = nil, body: String? = nil) {
        let chat = chat(threadID)
        let project = state.projects.first { $0.id == chat?.projectID }
        let detail = [project?.name, chat?.title].compactMap { $0 }.joined(separator: " · ")
        notices.insert(AppNotice(threadID: threadID, title: title, detail: detail, completionID: completionID, actionID: actionID), at: 0)
        notices = Array(notices.prefix(50))
        // System notifications need an app bundle; headless hosts (tests) keep the in-app notice only.
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        if let body { content.subtitle = detail; content.body = body } else { content.body = detail }
        content.sound = .default; content.userInfo = ["threadID": threadID]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil), withCompletionHandler: nil)
    }
    func recordUnreadCompletion(threadID: String, completionID: String) {
        guard let index = chatIndex(threadID), !state.chats[index].isWakeupAudit else { return }
        state.chats[index].unreadCompletionID = completionID
        unreadResponseItems[threadID] = chatID == threadID ? items.last(where: { $0.kind == "assistant" })?.id : nil
        persist()
    }

    func markResponseRead(threadID: String, completionID: String) {
        // Incomplete history must contain the completed turn; a failed or stopped turn may have no assistant answer.
        let onCoordinator = showingAttention && coordinator.transcript(of: threadID) != nil
        if !onCoordinator, localHistoryNotice != nil && !items.contains(where: {
            $0.turnID.map { "turn:" + threadID + ":" + $0 } == completionID
        }) { return }
        guard onCoordinator || (chatID == threadID && !showingJobs && !showingAttention && (!showingArchive || archiveViewingChat) && !loadingChat),
              let index = chatIndex(threadID),
              state.chats[index].unreadCompletionID == completionID else { return }
        state.chats[index].unreadCompletionID = nil
        state.chats[index].readAt = Date()
        unreadResponseItems[threadID] = nil
        finishClearingUnreadResponse(threadID: threadID, completionID: completionID)
        persist()
    }

    func finishClearingUnreadResponse(threadID: String, completionID: String) {
        let currentUnread = chat(threadID)?.unreadCompletionID
        if currentUnread == nil {
            mobileRemote.push.withdraw(chats: [threadID])
            // Approval/input notices are acknowledged separately when their request is visible.
            notices.removeAll { $0.threadID == threadID && $0.completionID != nil }
            let identifiers = notifiedTurns.filter { $0.hasPrefix(threadID + ":") }.map { "turn:" + $0 }
            removeDeliveredSystemNotifications(identifiers + [completionID])
            if overviewAttention.contains(where: { $0.threadID == threadID && $0.kind != .quotaWait }) {
                Task { [weak self] in await self?.reconcileReviewedChatAttention(threadID) }
            }
        } else {
            notices.removeAll { $0.threadID == threadID && $0.completionID == completionID }
            removeDeliveredSystemNotifications([completionID])
        }
    }

    /// Clears stale unread markers left on archived chats and restores in-memory notices for active, visible unread chats.
    func restoreUnreadNoticesOnLaunch() {
        var cleanedArchived = false
        var staleIdentifiers: [String] = []
        for index in state.chats.indices where state.chats[index].isArchived && state.chats[index].hasUnreadResponse {
            if let completionID = state.chats[index].unreadCompletionID {
                staleIdentifiers.append(completionID)
            }
            state.chats[index].unreadCompletionID = nil
            unreadResponseItems[state.chats[index].id] = nil
            cleanedArchived = true
        }
        removeDeliveredSystemNotifications(staleIdentifiers)
        if cleanedArchived { persist() }
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id))
        for chat in activeChats where chat.hasUnreadResponse && !hidden.contains(chat.projectID) && chat.limitResume?.isArmed != true {
            let project = state.projects.first { $0.id == chat.projectID }
            notices.append(AppNotice(threadID: chat.id, title: L10n.text("Непрочитанный ответ", "Unread response"),
                                      detail: [project?.name, chat.title].compactMap { $0 }.joined(separator: " · "),
                                      completionID: chat.unreadCompletionID))
        }
    }

    /// Clears the notifications shown on the Overview page and persists acknowledgement of any backing unread completions.
    func clearAttentionNotices() {
        let visible = attentionNotices
        guard !visible.isEmpty else { return }
        let visibleIDs = Set(visible.map(\.id))
        notices.removeAll { visibleIDs.contains($0.id) }
        var clearedChats: Set<String> = []
        var identifiers: Set<String> = []
        var stateChanged = false
        for notice in visible {
            if let completionID = notice.completionID {
                identifiers.insert(completionID)
                if let index = chatIndex(notice.threadID),
                   let current = state.chats[index].unreadCompletionID {
                    identifiers.insert(current)
                    state.chats[index].unreadCompletionID = nil
                    unreadResponseItems[notice.threadID] = nil
                    clearedChats.insert(notice.threadID)
                    stateChanged = true
                }
                for key in notifiedTurns where key.hasPrefix(notice.threadID + ":") {
                    identifiers.insert("turn:" + key)
                }
            }
            if let actionID = notice.actionID {
                identifiers.insert(actionID)
            }
        }
        if !clearedChats.isEmpty {
            mobileRemote.push.withdraw(chats: clearedChats)
        }
        removeDeliveredSystemNotifications(Array(identifiers))
        if stateChanged { persist() }
    }

    func clearChatNotifications(_ id: String) {
        var identifiers = Set(notifiedTurns.filter { $0.hasPrefix(id + ":") }.map { "turn:" + $0 })
        if let index = chatIndex(id),
           let completionID = state.chats[index].unreadCompletionID {
            identifiers.insert(completionID)
            state.chats[index].unreadCompletionID = nil
        }
        unreadResponseItems[id] = nil
        for notice in notices where notice.threadID == id {
            if let completionID = notice.completionID { identifiers.insert(completionID) }
            if let actionID = notice.actionID { identifiers.insert(actionID) }
        }
        notices.removeAll { $0.threadID == id }
        removeDeliveredSystemNotifications(Array(identifiers))
    }

    func removeDeliveredSystemNotifications(_ identifiers: [String]) {
        guard !identifiers.isEmpty, Bundle.main.bundleIdentifier != nil else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: identifiers)
    }

    func notify(_ action: PendingAction) {
        let subject: PushSubject
        if case .approval = action.interaction.kind { subject = .approval } else { subject = .question }
        mobileRemote.postPush(thread: action.threadID, id: action.id, subject: subject,
            text: [action.interaction.details, action.interaction.reason].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n"))
        postNotice(threadID: action.threadID, title: action.title, identifier: action.id, actionID: action.id)
        refreshDockBadge()
    }
    /// Acknowledging a notice never answers or approves the underlying request.
    func markActionRead(_ action: PendingAction) {
        guard chatID == action.threadID, !showingJobs, !showingAttention, (!showingArchive || archiveViewingChat), !loadingChat,
              currentAction?.id == action.id else { return }
        noteAccessCardSeen(action)
        removeActionNotices([action])
    }
    func removeActionNotices(_ actions: [PendingAction]) {
        mobileRemote.push.withdraw(events: Set(actions.map(\.id)))
        notices.removeAll { notice in
            actions.contains { $0.id == notice.actionID && $0.threadID == notice.threadID }
        }
        if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: actions.map(\.id))
        }
    }
    func focusAction(threadID: String) async {
        guard let chat = chat(threadID) else { return }
        await openChat(chat)
    }
    /// Names the request and the decision only: an answer's own text can be private.
    private func recordOverviewAnswer(_ action: PendingAction, _ result: AgentInteractionResponse) {
        let title = switch result {
        case .allowOnce, .allowTurn, .allowChat: L10n.text("Разрешено: \(action.title)", "Allowed: \(action.title)")
        case .deny: L10n.text("Отклонено: \(action.title)", "Denied: \(action.title)")
        case .answers, .completed: L10n.text("Отвечено: \(action.title)", "Answered: \(action.title)")
        }
        recordOverviewDone(title, chatID: action.threadID)
    }
    /// Returns a failure shown on the card itself; the answer is never retried automatically.
    @discardableResult
    func answer(_ action: PendingAction, result: AgentInteractionResponse) async -> String? {
        guard pending.contains(where: { $0.id == action.id }) else { return nil }
        if let continuation = appApprovalContinuations.removeValue(forKey: action.interaction.id) {
            let approved: Bool = switch result {
            case .allowOnce, .allowTurn, .allowChat: true
            default: false
            }
            pending.removeAll { $0.id == action.id }
            removeActionNotices([action])
            refreshDockBadge()
            recordOverviewAnswer(action, result)
            continuation.resume(returning: approved)
            return nil
        }
        guard chatIsAvailable(action.threadID), chatConnected(action.threadID) else {
            return L10n.text("Чат сейчас не подключён, ответ не отправлен.", "The chat is not connected; the answer was not sent.")
        }
        let recommendation = userAnswersAccess(action)
        do {
            try await clientForChat(action.threadID).answer(action.interaction.id, session: action.interaction.session, response: result)
            recordTrialAnswer(recommendation, result)
            pending.removeAll { $0.id == action.id }
            removeActionNotices([action])
            refreshDockBadge()
            recordOverviewAnswer(action, result)
            return nil
        } catch {
            self.error = error.localizedDescription
            return L10n.text("Ответ не отправлен: ", "The answer was not sent: ") + error.localizedDescription
        }
    }
}
