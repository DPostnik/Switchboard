import Foundation

extension DeskModel {
    /// Waiting chats already represent their notifications. Keep the underlying notices for acknowledgement.
    var attentionNotices: [DeskNotice] {
        let waiting = Set(attentionChats.map { $0.chat.id })
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id))
        let chatsByID = Dictionary(state.chats.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return notices.filter { notice in
            guard !waiting.contains(notice.threadID) else { return false }
            guard let chat = chatsByID[notice.threadID] else { return true }
            if chat.isArchived || hidden.contains(chat.projectID) { return false }
            if notice.completionID != nil && (isBusy(threadID: chat.id) || chat.limitResume?.isArmed == true) {
                return false
            }
            return true
        }
    }

    /// Use the same entries for the badge and the Needs you page.
    var needsYouCount: Int {
        attentionChats.count + openAttentionCount + attentionNotices.count + pullRequests.openAlerts.count
    }
}
