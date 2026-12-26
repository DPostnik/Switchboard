import AgentContract
import AppCore
import Foundation

/// Answers a chat's question from the Overview page. An option goes out once, as the user's own message, and only while the chat
/// is the one the question was made for. Approvals, question forms and launch cards are other states, so they never get here.
extension WorkspaceModel {
    /// Sends the option's text to the chat. `checkedAt` names the version of the chat whose question the user saw.
    @discardableResult
    func answerQuestion(_ id: String, option: String, checkedAt: Date) async -> DeliveryOutcome {
        guard !shuttingDown, let chat = chat(id), let check = chat.currentTurnCheck, check.checkedUpdatedAt == checkedAt, check.reply == nil,
              check.question?.options.contains(option) == true, chatState(chat, chatStateContext()) == .waiting(.reply),
              !chat.isArchived, !chat.isScheduledRecord, !isSending(threadID: id), !isChangingChat(id), let project = project(chat.projectID) else {
            error = L10n.text("Чат изменился, ответ не отправлен. Открой чат.", "The chat has changed, so the answer was not sent. Open the chat.")
            return .rejected
        }
        guard chatIsAvailable(id), chatConnected(id), chatAuthenticated(id) else {
            error = L10n.text("Агент этого чата не подключён. Ответ не отправлен.", "The agent of this chat is not connected. The answer was not sent.")
            return .rejected
        }
        // Saved first: after a crash in the middle the page says that the outcome is unknown and does not offer the options again.
        setQuestionReply(option, of: id, checkedAt: checkedAt)
        do { try await store.save(state) } catch {
            setQuestionReply(nil, of: id, checkedAt: checkedAt)
            self.error = error.localizedDescription
            return .rejected
        }
        // The chat may have moved on while the state was saved.
        guard !shuttingDown, let current = self.chat(id), current.currentTurnCheck?.checkedUpdatedAt == checkedAt,
              chatState(current, chatStateContext()) == .waiting(.reply), !isSending(threadID: id), !isChangingChat(id) else {
            setQuestionReply(nil, of: id, checkedAt: checkedAt)
            error = L10n.text("Чат изменился, ответ не отправлен. Открой чат.", "The chat has changed, so the answer was not sent. Open the chat.")
            return .rejected
        }
        noteUserActivityInChatForHandoffPlan(id)
        noteUserJoined(id)
        let outcome = await deliver(text: option, project: project, threadID: id, localID: "local-user:" + UUID().uuidString,
                                    selectedModel: dispatchModel(current), selectedEffort: dispatchEffort(current))
        AppLog.delivery.notice("Overview answer to chat \(id, privacy: .public): \(String(describing: outcome), privacy: .public)")
        switch outcome {
        case .rejected: setQuestionReply(nil, of: id, checkedAt: checkedAt)
        case .unknown:
            // A send without a turn ID dates the chat anew; the question stays until a turn really ends.
            if isBusy(threadID: id), let index = chatIndex(id), state.chats[index].turnCheck?.reply == option {
                state.chats[index].turnCheck?.checkedUpdatedAt = state.chats[index].updated
                persist()
            }
        case .accepted, .queued: recordOverviewDone(L10n.text("Ответ «\(option)»", "Answered “\(option)”"), chatID: id)
        }
        return outcome
    }

    private func setQuestionReply(_ reply: String?, of id: String, checkedAt: Date) {
        guard let index = chatIndex(id), state.chats[index].turnCheck?.checkedUpdatedAt == checkedAt else { return }
        state.chats[index].turnCheck?.reply = reply
        persist(); refreshDockBadge()
    }
}
