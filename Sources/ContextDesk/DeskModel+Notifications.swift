import AppKit
import Foundation
import UserNotifications
import ContextCore
import AgentContract

@MainActor extension DeskModel {
    func enableNotifications() async {
        do {
            let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])
            notificationsAllowed = allowed
            notificationStatus = allowed ? L10n.text("Уведомления включены", "Notifications are on") : L10n.text("Уведомления запрещены в настройках macOS", "Notifications are disabled in macOS Settings")
        } catch { self.error = error.localizedDescription }
    }
    /// The turn's answer (or error) as one short line; persisted with the chat by `recordUnreadCompletion`.
    func recordRecap(threadID: String, failed: Bool, error: String?) {
        guard let index = state.chats.firstIndex(where: { $0.id == threadID }) else { return }
        let answer = latestAnswers.removeValue(forKey: threadID)
            ?? (chatID == threadID ? items.last(where: { $0.kind == "assistant" })?.text : nil)
        state.chats[index].lastTurnFailed = failed ? true : nil
        if let recap = TurnRecap.make((failed ? error : nil) ?? answer ?? "") { state.chats[index].recap = recap }
    }
    /// Chats that wait for the user: approvals and questions first, then failed and unread results.
    /// Memoized per `(stateRevision, pendingRevision, runsRevision, proposalsRevision)` so repeated reads
    /// in `needsYouCount`, `attentionNotices`, and `AttentionView` do not re-scan and re-sort `state.chats`.
    var attentionChats: [(chat: Chat, attention: ChatAttention)] {
        let key = AttentionChatsMemoKey(
            stateRevision: stateRevision,
            pendingRevision: pendingRevision,
            runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision
        )
        if let cached = attentionChatsCache, cached.key == key {
            return cached.value
        }
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id))
        let proposals = settingsProposalsByChat
        let handoffs = handoffProposalsByChat
        var pendingByChat: [String: (hasApproval: Bool, hasAny: Bool)] = [:]
        for item in pending {
            var entry = pendingByChat[item.threadID] ?? (false, false)
            entry.hasAny = true
            if case .approval = item.interaction.kind { entry.hasApproval = true }
            pendingByChat[item.threadID] = entry
        }
        let computed = state.chats.compactMap { chat -> (chat: Chat, attention: ChatAttention)? in
            guard !chat.isArchived, !hidden.contains(chat.projectID) else { return nil }
            let req = pendingByChat[chat.id]
            let approval = (req?.hasApproval == true) || proposals[chat.id] != nil || handoffs[chat.id] != nil
            guard let attention = ChatAttention.of(approval: approval, question: (req?.hasAny == true) && !approval, running: isBusy(threadID: chat.id),
                                                   unread: chat.hasUnreadResponse && chat.limitResume?.isArmed != true,
                                                   failed: chat.lastTurnFailed == true) else { return nil }
            return (chat: chat, attention: attention)
        }.sorted { $0.attention != $1.attention ? $0.attention < $1.attention : $0.chat.updated > $1.chat.updated }
        attentionChatsCache = (key, computed)
        return computed
    }
    /// Second line of a waiting chat: what the request asks, otherwise the turn's recap.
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
        return chat.recap
    }
    func postNotice(threadID: String, title: String, identifier: String, completionID: String? = nil, actionID: String? = nil, body: String? = nil) {
        let chat = state.chats.first { $0.id == threadID }
        let project = state.projects.first { $0.id == chat?.projectID }
        let detail = [project?.name, chat?.title].compactMap { $0 }.joined(separator: " · ")
        notices.insert(DeskNotice(threadID: threadID, title: title, detail: detail, completionID: completionID, actionID: actionID), at: 0)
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
        guard let index = state.chats.firstIndex(where: { $0.id == threadID }) else { return }
        state.chats[index].unreadCompletionID = completionID
        unreadResponseItems[threadID] = chatID == threadID ? items.last(where: { $0.kind == "assistant" })?.id : nil
        persist()
    }

    func markResponseRead(threadID: String, completionID: String) {
        // Incomplete history must contain the completed turn; a failed or stopped turn may have no assistant answer.
        if localHistoryNotice != nil && !items.contains(where: {
            $0.turnID.map { "turn:" + threadID + ":" + $0 } == completionID
        }) { return }
        guard chatID == threadID, !showingJobs, !showingAttention, (!showingArchive || archiveViewingChat), !loadingChat,
              let index = state.chats.firstIndex(where: { $0.id == threadID }),
              state.chats[index].unreadCompletionID == completionID else { return }
        state.chats[index].unreadCompletionID = nil
        unreadResponseItems[threadID] = nil
        finishClearingUnreadResponse(threadID: threadID, completionID: completionID)
        persist()
    }

    func finishClearingUnreadResponse(threadID: String, completionID: String) {
        let currentUnread = state.chats.first(where: { $0.id == threadID })?.unreadCompletionID
        if currentUnread == nil {
            mobileRemote.push.withdraw(chats: [threadID])
            // Approval/input notices are acknowledged separately when their request is visible.
            notices.removeAll { $0.threadID == threadID && $0.completionID != nil }
            let identifiers = notifiedTurns.filter { $0.hasPrefix(threadID + ":") }.map { "turn:" + $0 }
            removeDeliveredSystemNotifications(identifiers + [completionID])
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
        for chat in state.chats where chat.hasUnreadResponse && !chat.isArchived && !hidden.contains(chat.projectID) && chat.limitResume?.isArmed != true {
            let project = state.projects.first { $0.id == chat.projectID }
            notices.append(DeskNotice(threadID: chat.id, title: L10n.text("Непрочитанный ответ", "Unread response"),
                                      detail: [project?.name, chat.title].compactMap { $0 }.joined(separator: " · "),
                                      completionID: chat.unreadCompletionID))
        }
    }

    /// Clears the notifications shown on the Needs you page and persists acknowledgement of any backing unread completions.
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
                if let index = state.chats.firstIndex(where: { $0.id == notice.threadID }),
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
        if let index = state.chats.firstIndex(where: { $0.id == id }),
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
        guard let chat = state.chats.first(where: { $0.id == threadID }) else { return }
        await openChat(chat)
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
            continuation.resume(returning: approved)
            return nil
        }
        guard chatIsAvailable(action.threadID), chatConnected(action.threadID) else {
            return L10n.text("Чат сейчас не подключён, ответ не отправлен.", "The chat is not connected; the answer was not sent.")
        }
        do {
            try await clientForChat(action.threadID).answer(action.interaction.id, session: action.interaction.session, response: result)
            pending.removeAll { $0.id == action.id }
            removeActionNotices([action])
            refreshDockBadge()
            return nil
        } catch {
            self.error = error.localizedDescription
            return L10n.text("Ответ не отправлен: ", "The answer was not sent: ") + error.localizedDescription
        }
    }
}
