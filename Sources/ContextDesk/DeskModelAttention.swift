import Foundation

struct AttentionChatsMemoKey: Equatable {
    let stateRevision: UInt64
    let pendingRevision: UInt64
    let runsRevision: UInt64
    let proposalsRevision: UInt64
}

struct AttentionNoticesMemoKey: Equatable {
    let chatsKey: AttentionChatsMemoKey
    let noticesRevision: UInt64
}

extension DeskModel {
    /// Waiting chats already represent their notifications. Keep the underlying notices for acknowledgement.
    var attentionNotices: [DeskNotice] {
        let chatsKey = AttentionChatsMemoKey(
            stateRevision: stateRevision,
            pendingRevision: pendingRevision,
            runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision
        )
        let key = AttentionNoticesMemoKey(chatsKey: chatsKey, noticesRevision: attentionState.noticesRevision)
        if let cached = attentionNoticesCache, cached.key == key {
            return cached.value
        }
        let waiting = Set(attentionChats.map { $0.chat.id })
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id))
        let computed = notices.filter { notice in
            guard !waiting.contains(notice.threadID) else { return false }
            guard let chat = chat(notice.threadID) else { return true }
            if chat.isArchived || hidden.contains(chat.projectID) { return false }
            if notice.completionID != nil && (isBusy(threadID: chat.id) || chat.limitResume?.isArmed == true) {
                return false
            }
            return true
        }
        attentionNoticesCache = (key, computed)
        return computed
    }

    /// Use the same entries for the badge and the Needs you page.
    var needsYouCount: Int {
        attentionChats.count + browserAssist.items.count + openAttentionCount + attentionNotices.count + pullRequests.openAlerts.count
    }
}
