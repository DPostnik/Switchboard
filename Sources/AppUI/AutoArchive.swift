import AppKit
import Foundation
import AgentContract
import AppCore

extension Chat {
    /// The inactivity delay of auto-archiving counts from here.
    var autoArchiveClockStart: Date { max(updated, webSince ?? .distantPast, readAt ?? .distantPast, restoredAt ?? .distantPast) }
}

extension WorkspaceModel {
    func toggleChatKeepActive(_ id: String) {
        // The coordinator always keeps its protection.
        guard chat(id)?.isCoordinator != true else { return }
        if state.toggleChatKeepActive(id) { persist() }
    }

    func setAutoArchiveEnabled(_ enabled: Bool) {
        guard state.isAutoArchiveEnabled != enabled else { return }
        state.autoArchiveInactiveChats = enabled
        persist()
    }

    func setAutoArchiveTimeout(_ timeout: AutoArchiveTimeout) {
        guard state.resolvedAutoArchiveTimeout != timeout else { return }
        state.autoArchiveTimeoutMinutes = timeout.rawValue
        state.autoArchiveTimeoutHours = timeout.legacyHours
        persist()
    }

    /// Active chats eligible for auto-archiving: done (`ChatState`), inactive longer than `autoArchiveInactivityThreshold`,
    /// not pinned, protected, unread, open or running an active job, and not needed by an unfinished handoff plan. Never the coordinator.
    func autoArchiveCandidates(now: Date = Date()) -> [String] {
        guard state.isAutoArchiveEnabled, !shuttingDown else { return [] }
        let context = chatStateContext()
        let waitUntilReadJobIDs = Set(jobLedger.jobs.lazy.filter(\.keepsChatsFromAutoArchive).map(\.id))
        var scheduledRunChats: Set<String> = []
        var waitUntilReadChats: Set<String> = []
        var waitUntilReadRecords: Set<UUID> = []
        for run in jobLedger.runs {
            let waitUntilRead = waitUntilReadJobIDs.contains(run.jobID)
            if let threadID = run.threadID {
                scheduledRunChats.insert(threadID)
                if waitUntilRead { waitUntilReadChats.insert(threadID) }
            }
            if waitUntilRead { waitUntilReadRecords.insert(run.id) }
        }
        let threshold = autoArchiveInactivityThreshold
        return state.chats.compactMap { chat in
            let isScheduledChat = chat.isScheduledRecord || chat.scheduledJobID != nil || scheduledRunChats.contains(chat.id)
            let waitUntilRead = waitUntilReadChats.contains(chat.id)
                || chat.scheduledRecord.map { waitUntilReadRecords.contains($0) } == true
                || chat.scheduledJobID.map { waitUntilReadJobIDs.contains($0) } == true
            let canArchiveUnread = isScheduledChat && !waitUntilRead
            guard !chat.isArchived,
                  !chat.isCoordinator,
                  !chat.isProtectedFromAutoArchive,
                  !chat.isPinned,
                  (!chat.hasUnreadResponse || canArchiveUnread),
                  chat.job?.isActive != true,
                  now.timeIntervalSince(chat.autoArchiveClockStart) > threshold,
                  canArchiveChat(chat.id),
                  chatState(chat, context) == .done,
                  !isChatProtectedByActiveHandoffPlan(chat),
                  !(chat.id == chatID && !showingPage),
                  !(chat.id == chatID && composer.hasMessage) else { return nil }
            return chat.id
        }
    }

    /// Runs one auto-archive pass and returns the chat IDs that were confirmed archived. A chat whose latest turn
    /// was not checked yet (`checkTurn`) is checked first; an existing check is reused without a model call.
    @discardableResult
    func runAutoArchivePass(now: Date = Date()) async -> [String] {
        guard !autoArchivePassRunning else { return [] }
        autoArchivePassRunning = true
        defer { autoArchivePassRunning = false }
        var toArchive: [String] = []
        for id in autoArchiveCandidates(now: now) {
            guard !shuttingDown, let chat = chat(id) else { continue }
            if !chat.isScheduledRecord {
                guard await checkTurn(id) != nil else { continue }
            }
            // The check may have found a question, and the chat may have changed while it ran.
            if autoArchiveCandidates(now: now).contains(id) { toArchive.append(id) }
        }
        guard !toArchive.isEmpty else { return [] }
        await archiveChats(toArchive, autoArchivedAt: now, source: .automatic)
        let archived = toArchive.filter { isArchived($0) }
        if !archived.isEmpty {
            AppLog.lifecycle.notice("Auto-archived \(archived.count, privacy: .public) inactive chat(s)")
        }
        return archived
    }

    /// Periodic pass that archives inactive chats while the app runs, with a catch-up pass after Mac wake.
    func startAutoArchiveClock() {
        if autoArchiveWakeObserver == nil {
            autoArchiveWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.restartAutoArchiveClock(initialDelay: self?.autoArchiveWakeDelay ?? .seconds(30)) }
            }
        }
        guard autoArchiveTask == nil else { return }
        restartAutoArchiveClock(initialDelay: autoArchiveInitialDelay)
    }

    func restartAutoArchiveClock(initialDelay: Duration) {
        autoArchiveTask?.cancel()
        autoArchiveTask = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: initialDelay) } catch { return }
            while !Task.isCancelled {
                if !self.shuttingDown {
                    _ = await self.runAutoArchivePass()
                }
                do { try await Task.sleep(for: self.autoArchiveInterval) } catch { return }
            }
        }
    }

    func stopAutoArchiveClock() {
        autoArchiveTask?.cancel()
        autoArchiveTask = nil
        if let observer = autoArchiveWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            autoArchiveWakeObserver = nil
        }
    }
}
