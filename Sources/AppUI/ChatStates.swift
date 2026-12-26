import SwiftUI
import AppTranscript
import AppCore

/// Chats with a parked tab, a pending app restart or an open message or alert. Compared by value in the memo keys,
/// because these sources have no revision of their own.
struct ChatStateSignals: Equatable {
    var browser: Set<String> = []
    var restart: Set<String> = []
    var important: Set<String> = []
    var quota: Set<String> = []
    var pullRequests: Set<String> = []
}

/// Per-chat lookups for `WorkspaceModel.chatState`, built once per pass over the chats.
struct ChatStateContext {
    var signals: ChatStateSignals
    var approvals: Set<String>
    var questions: Set<String>
    var queued: Set<String>
    var background: Set<String>
}

extension WorkspaceModel {
    var chatStateSignals: ChatStateSignals {
        var signals = ChatStateSignals(browser: Set(browserAssist.items.compactMap(\.chatID)), restart: Set(restartWaitingChatIDs),
                                       pullRequests: Set(pullRequests.openAlerts.map(\.chatID)))
        for item in overviewAttention {
            guard let id = item.threadID else { continue }
            if item.kind == .quotaWait { signals.quota.insert(id) } else { signals.important.insert(id) }
        }
        return signals
    }

    /// Chats whose work goes on outside their own turn: background tasks, coding workers (a stopping one too) and cross-reviews.
    var chatStateBackground: Set<String> {
        backgroundWorkChatIDs.union(codingWorkers.keys).union(stoppingWorkers.keys).union(crossReviews.keys)
    }

    func chatStateContext() -> ChatStateContext {
        var approvals = Set(settingsProposalsByChat.keys).union(handoffProposalsByChat.keys), questions: Set<String> = []
        for item in pending {
            if case .approval = item.interaction.kind { approvals.insert(item.threadID) } else { questions.insert(item.threadID) }
        }
        return ChatStateContext(signals: chatStateSignals, approvals: approvals, questions: questions,
                                queued: Set(queuedMessages.map(\.threadID)), background: chatStateBackground)
    }

    func chatState(_ chat: Chat, _ context: ChatStateContext) -> ChatState {
        let id = chat.id
        var facts = ChatState.Facts()
        facts.approval = context.approvals.contains(id)
        facts.question = context.questions.contains(id)
        facts.browser = context.signals.browser.contains(id)
        facts.running = isChatWorking(id)
        facts.limit = chat.limitResume?.isArmed == true || context.signals.quota.contains(id)
        facts.restart = context.signals.restart.contains(id)
        // The important message of a failed routine run outlives reading its chat; the chat itself then waits for nobody.
        facts.failed = chat.lastTurnFailed == true && (chat.hasUnreadResponse || !isRoutineChat(id))
        facts.coordinatorPaused = queuePauseOwner(threadID: id) == .coordinator && !isBusy(threadID: id) && !isSending(threadID: id)
            && chat.turnInFlightID == nil
        facts.queued = context.queued.contains(id)
        facts.asks = chat.currentTurnCheck?.waits == true
        facts.important = context.signals.important.contains(id)
        facts.pullRequest = context.signals.pullRequests.contains(id)
        facts.background = context.background.contains(id)
        return ChatState.of(facts)
    }

    /// The user settles a failed or asking chat without a reply; a later turn is judged anew. A question marked `resolved`
    /// also stays away while later turns only repeat it (`Chat.resolvedQuestion`).
    func clearChatWaiting(_ id: String, resolved: Bool = false) {
        guard let index = chatIndex(id) else { return }
        // The queue stays paused; from now on it is the user's pause.
        if queuePauseOwner(threadID: id) == .coordinator { setQueuePauseOwner(.user, for: id) }
        var chat = state.chats[index]
        chat.lastTurnFailed = nil
        if var check = chat.currentTurnCheck {
            if resolved, check.waits { chat.resolvedQuestion = check.question?.text ?? check.summary }
            check.waits = false; chat.turnCheck = check
        } else {
            // A failed turn has no check; without one the settled turn would be checked and could ask after all.
            chat.turnCheck = TurnCheck(checkedUpdatedAt: chat.updated, waits: false, summary: chat.recap ?? ChatState.Waiting.failed.title)
        }
        guard chat != state.chats[index] else { return }
        state.chats[index] = chat
        persist(); refreshDockBadge()
        recordOverviewDone(resolved ? L10n.text("Решено: \(chat.title)", "Resolved: \(chat.title)")
                               : L10n.text("Неактуально: \(chat.title)", "Not relevant: \(chat.title)"), chatID: id)
    }
}

extension ChatState.Waiting {
    var symbol: String {
        switch self {
        case .approval, .question, .browser, .important, .pullRequest: "exclamationmark.circle.fill"
        case .failed: "xmark.octagon.fill"
        case .coordinatorPaused: "pause.circle.fill"
        case .reply: "ellipsis.message.fill"
        }
    }
    @MainActor var tint: Color { self == .failed ? AppPalette.problem : AppPalette.attention }
    /// What the user has to do, for the narrow rows of a project tile.
    var shortTitle: String { shortTitle(language: L10n.language) }
    func shortTitle(language: AppLanguage) -> String {
        switch self {
        case .approval: L10n.text("Подтвердить", "Approve", language: language)
        case .question, .reply: L10n.text("Ответить", "Answer", language: language)
        case .browser: L10n.text("Помочь в браузере", "Help in browser", language: language)
        case .failed: L10n.text("Проверить ошибку", "Check error", language: language)
        case .coordinatorPaused: L10n.text("Продолжить чат", "Continue chat", language: language)
        case .important: L10n.text("Разобрать", "Look into it", language: language)
        case .pullRequest: L10n.text("Посмотреть PR", "Check PR", language: language)
        }
    }
}
