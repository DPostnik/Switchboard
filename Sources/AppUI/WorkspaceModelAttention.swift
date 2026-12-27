import AppCore
import Foundation

struct AttentionChatsMemoKey: Equatable {
    let stateRevision: UInt64
    let pendingRevision: UInt64
    let runsRevision: UInt64
    let proposalsRevision: UInt64
    let signals: ChatStateSignals
}

struct AttentionNoticesMemoKey: Equatable {
    let chatsKey: AttentionChatsMemoKey
    let noticesRevision: UInt64
}

extension WorkspaceModel {
    /// A chat already in the queue (itself, or by its browser tab, pull request or important message) represents its
    /// notifications, and a finished turn is the chat's own state, not a notification.
    /// Keep the underlying notices for acknowledgement.
    var attentionNotices: [AppNotice] {
        let chatsKey = AttentionChatsMemoKey(
            stateRevision: stateRevision,
            pendingRevision: pendingRevision,
            runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision,
            signals: chatStateSignals
        )
        let key = AttentionNoticesMemoKey(chatsKey: chatsKey, noticesRevision: attentionState.noticesRevision)
        if let cached = attentionNoticesCache, cached.key == key {
            return cached.value
        }
        let signals = chatsKey.signals
        let listed = Set(attentionChats.map { $0.chat.id }).union(signals.browser).union(signals.pullRequests).union(signals.important)
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id))
        let computed = notices.filter { notice in
            guard !listed.contains(notice.threadID) else { return false }
            guard let chat = chat(notice.threadID) else { return true }
            return !chat.isArchived && !chat.isCoordinator && !chat.isWakeupAudit && !hidden.contains(chat.projectID) && notice.completionID == nil
        }
        attentionNoticesCache = (key, computed)
        return computed
    }

    /// Open messages without those a project card on the same page already asks about.
    var overviewAttention: [AttentionItem] {
        attention.open.filter { item in
            guard let card = item.cardID, let project = overviewModuleProjects.first(where: { $0.id == projectID(of: item) }) else { return true }
            // Until the project's file is read after a launch, the card is on its way.
            return projectOverviews.snapshots[project.id].map { snapshot in !snapshot.cards.contains { $0.id == card } } ?? false
        }
    }

    /// "Mark read" on the Overview page: the answer counts as read without opening the chat.
    func markOverviewChatRead(_ chatID: String) {
        guard let index = chatIndex(chatID), let completionID = state.chats[index].unreadCompletionID else { return }
        state.chats[index].unreadCompletionID = nil
        state.chats[index].readAt = Date()
        unreadResponseItems[chatID] = nil
        finishClearingUnreadResponse(threadID: chatID, completionID: completionID)
        persist(); refreshDockBadge()
        recordOverviewDone(L10n.text("Прочитано: \(state.chats[index].title)", "Read: \(state.chats[index].title)"), chatID: chatID)
    }

    /// Adds a line to "Done in the last hour".
    func recordOverviewDone(_ title: String, chatID: String, now: Date = Date()) {
        attentionState.recordDone(OverviewDoneEntry(id: UUID().uuidString, projectID: chat(chatID)?.projectID, chatID: chatID, title: title, at: now))
    }

    /// Use the same entries for the mode switch, the Dock badge and the Overview page.
    var needsYouCount: Int {
        // A stopped plan has an event of its own soon after it stops; until then only the plan counts.
        let told = Set(overviewAutonomyDecisions.compactMap { $0.planID?.lowercased() })
        return overviewWaiting.count + queueBlockedHandoffPlans.count { !told.contains($0.id.lowercased()) }
    }
}
