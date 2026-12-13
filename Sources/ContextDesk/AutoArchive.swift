import Foundation
import ContextCore

extension DeskModel {
    func toggleChatKeepActive(_ id: String) {
        if state.toggleChatKeepActive(id) { persist() }
    }

    func setAutoArchiveEnabled(_ enabled: Bool) {
        guard state.isAutoArchiveEnabled != enabled else { return }
        state.autoArchiveInactiveChats = enabled
        persist()
    }

    /// Active chats eligible for hourly auto-archiving: inactive longer than `autoArchiveInactivityThreshold`,
    /// not marked "Keep from auto-archiving", with no open important messages or PR alerts, and idle with no
    /// queued, pending, or background work.
    func autoArchiveCandidates(now: Date = Date()) -> [String] {
        guard state.isAutoArchiveEnabled, !shuttingDown else { return [] }
        let busyBackground = backgroundWorkChatIDs
        let queued = Set(queuedMessages.map(\.threadID))
        let restartWaiting = Set(restartWaitingChatIDs)
        let attentionThreads = Set(attention.open.compactMap(\.threadID))
        let pullRequestAlertChats = Set(pullRequests.openAlerts.map(\.chatID))
        return state.chats.compactMap { chat in
            guard !chat.isArchived,
                  !chat.isProtectedFromAutoArchive,
                  now.timeIntervalSince(chat.updated) > autoArchiveInactivityThreshold,
                  canDeleteChat(chat.id),
                  !queued.contains(chat.id),
                  !busyBackground.contains(chat.id),
                  chat.limitResume == nil,
                  !restartWaiting.contains(chat.id),
                  settingsProposalsByChat[chat.id] == nil,
                  !attentionThreads.contains(chat.id),
                  !pullRequestAlertChats.contains(chat.id),
                  !(chat.id == chatID && composer.hasMessage) else { return nil }
            return chat.id
        }
    }

    /// Runs one auto-archive pass and returns the chat IDs that were confirmed archived.
    @discardableResult
    func runAutoArchivePass(now: Date = Date()) async -> [String] {
        let candidates = autoArchiveCandidates(now: now)
        guard !candidates.isEmpty else { return [] }
        await archiveChats(candidates)
        let archived = candidates.filter { isArchived($0) }
        if !archived.isEmpty {
            AppLog.lifecycle.notice("Auto-archived \(archived.count, privacy: .public) inactive chat(s)")
        }
        return archived
    }

    /// Periodic hourly pass that archives inactive chats while the app runs.
    func startAutoArchiveClock() {
        guard autoArchiveTask == nil else { return }
        autoArchiveTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: self.autoArchiveInitialDelay)
            while !Task.isCancelled {
                if !self.shuttingDown {
                    _ = await self.runAutoArchivePass()
                }
                try? await Task.sleep(for: self.autoArchiveInterval)
            }
        }
    }
}
