import AgentContract
import AppCore
import Foundation

/// Failed restores of the session that a chat's queue waits for.
struct ColdRestoreRetry {
    var failures = 0
    var code = ColdSessionErrorCode.failed
    /// Set while the queue waits for the next attempt.
    var timer: Task<Void, Never>?
}

/// Sessions of old chats in Google Drive. The engine is `ColdSessionOffloadManager`.
@MainActor extension WorkspaceModel {
    /// Not part of `isChangingChat`: a message, a compaction or a deletion stops the offload instead of waiting for it.
    var offloadingChatIDs: Set<String> { Set(coldOffloadTasks.keys) }

    func makeColdSessionManager() -> ColdSessionOffloadManager { ColdSessionOffloadManager(dataRoot: backupDataRoot) }

    private var saveColdSession: ColdSessionOffloadManager.Commit {
        { [weak self] id, ref in
            guard let self else { throw CancellationError() }
            try await saveColdSessionRef(ref, chatID: id)
        }
    }
    private func saveColdSessionRef(_ ref: ColdSessionRef, chatID id: String) async throws {
        guard let index = chatIndex(id) else { throw CancellationError() }
        // The engine also finds archives of chats without a record.
        if ref.state == .restoring { noteRestoring(id) }
        state.chats[index].coldSessionRef = ref
        try await store.save(state)
    }

    // MARK: offload

    /// Those of `chats` that are old enough and that nothing in the app uses.
    func offloadCandidates(in chats: [Chat]) -> [Chat] {
        let unused = chats.filter { chat in
            let id = chat.id
            return !isChatWorking(id) && !isSending(threadID: id) && !isChangingChat(id) && !isSummarizingArchiveChat(id) && !restoringChatIDs.contains(id)
                && !backgroundWorkChatIDs.contains(id) && !pending.contains { $0.threadID == id } && !isChatProtectedByActiveHandoffPlan(chat)
        }
        return ColdSessionOffloadManager.candidates(in: unused, queued: queuedMessages, runs: jobLedger.runs, inUse: offloadingChatIDs)
    }
    /// Moves the raw session of one old chat to Google Drive.
    func offloadSession(forChat id: String) async throws {
        guard !shuttingDown, !restartRequested, let chat = chat(id), chatConnected(id), !offloadCandidates(in: [chat]).isEmpty else {
            throw ColdSessionFailure(.sessionBusy)
        }
        let client = try clientForChat(id), manager = coldSessionManager, config = currentBackupConfig, commit = saveColdSession
        let task = Task {
            defer {
                coldOffloadTasks[id] = nil
                loadedThreads.remove(id)
            }
            return try await manager.offload(chat, client: client, config: config, commit: commit)
        }
        coldOffloadTasks[id] = task
        _ = try await task.value
    }
    /// Returns when the offload has ended. The session is then on this Mac or its record says that it is not.
    func cancelOffload(forChat id: String) async {
        guard let task = coldOffloadTasks[id] else { return }
        task.cancel()
        _ = await task.result
    }
    func cancelAllOffloads() async {
        let tasks = Array(coldOffloadTasks.values)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.result }
    }

    // MARK: restore

    /// False when the agent already works with the session, so no restore can be necessary.
    func sessionMayBeAway(_ id: String) -> Bool {
        guard let chat = chat(id), chat.nativeSession != nil, !chat.hasNoEngineSession else { return false }
        return !loadedThreads.contains(id) || offloadingChatIDs.contains(id) || chat.coldSessionRef.map { $0.state != .hot } ?? false
    }
    /// Call before every resume of a chat's session. Throws when the session is in Google Drive and does not come back.
    func ensureHotSession(forChat id: String) async throws {
        await cancelOffload(forChat: id)
        // Without its agent the resume itself reports the problem.
        guard sessionMayBeAway(id), let chat = chat(id), chatConnected(id), let client = try? clientForChat(id) else { return }
        if let ref = chat.coldSessionRef, ref.state != .hot { noteRestoring(id) }
        defer { if restoringChatIDs.remove(id) != nil { updateQueueWait(id) } }
        do {
            if try await coldSessionManager.ensureHotSession(chat, client: client, config: currentBackupConfig, commit: saveColdSession) {
                loadedThreads.remove(id)
                AppLog.lifecycle.notice("Session of chat \(id, privacy: .public) restored from Google Drive")
            }
        } catch {
            AppLog.lifecycle.error("Session of chat \(id, privacy: .public) not restored: \(Self.coldSessionCode(error).rawValue, privacy: .public)")
            throw error
        }
        resumeAfterColdRestore(id)
    }
    private func noteRestoring(_ id: String) {
        if restoringChatIDs.insert(id).inserted { updateQueueWait(id) }
    }
    private static func coldSessionCode(_ error: any Error) -> ColdSessionErrorCode { (error as? ColdSessionFailure)?.code ?? .failed }

    // MARK: queues

    /// Restores the session that the chat's queue needs. After a failure the messages stay in the queue: it tries again
    /// after each of `coldRestoreRetryDelays`, and then it pauses for the user.
    func restoreSessionForQueue(_ id: String) async -> Bool {
        runs[id, default: ChatRunState()].sending = true
        defer { if hasChat(id) { runs[id, default: ChatRunState()].sending = false } }
        do {
            try await ensureHotSession(forChat: id)
            return true
        } catch {
            noteColdRestoreFailure(id, code: Self.coldSessionCode(error))
            return false
        }
    }
    private func noteColdRestoreFailure(_ id: String, code: ColdSessionErrorCode) {
        guard hasChat(id) else { return }
        var retry = coldRestoreRetries[id] ?? ColdRestoreRetry()
        retry.failures += 1; retry.code = code
        guard retry.failures <= coldRestoreRetryDelays.count else {
            coldRestoreRetries[id] = retry
            pauseQueue(id, owner: .coldRestore)
            return
        }
        let delay = coldRestoreRetryDelays[retry.failures - 1]
        retry.timer = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            coldRestoreRetries[id]?.timer = nil
            if queue(for: id).isEmpty { forgetColdRestore(id) } else { scheduleQueue(threadID: id) }
        }
        coldRestoreRetries[id] = retry
    }
    func waitsForColdRestoreRetry(_ id: String) -> Bool { coldRestoreRetries[id]?.timer != nil }
    func forgetColdRestore(_ id: String) { coldRestoreRetries.removeValue(forKey: id)?.timer?.cancel() }
    /// Starts the attempts anew. A pause of another owner stays.
    private func resumeAfterColdRestore(_ id: String) {
        guard coldRestoreRetries[id] != nil || state.queuePauseOwners?[id] == .coldRestore else { return }
        forgetColdRestore(id)
        if queuePauseOwner(threadID: id) == .coldRestore { releaseQueue(id) }
        scheduleQueue(threadID: id)
    }
    /// Google Drive answers again.
    func resumeAllColdRestores() {
        let paused = (state.queuePauseOwners ?? [:]).filter { $0.value == .coldRestore }.keys
        for id in Set(coldRestoreRetries.keys).union(paused) { resumeAfterColdRestore(id) }
    }
    /// The user's "Retry" in Overview.
    func retryColdRestore(chatID: String) async {
        guard queuePauseOwner(threadID: chatID) == .coldRestore else { return }
        await retryQueue(threadID: chatID)
    }
    /// Chats whose messages wait because their session did not come back.
    func coldRestoreAlerts(projectID: UUID?) -> [OverviewCategoryItem] {
        guard let owners = state.queuePauseOwners, owners.values.contains(.coldRestore) else { return [] }
        return state.chats.compactMap { chat in
            guard owners[chat.id] == .coldRestore, projectID == nil || chat.projectID == projectID, !chat.isArchived,
                  isQueuePaused(threadID: chat.id), !queue(for: chat.id).isEmpty else { return nil }
            return .coldRestoreAlert(chatID: chat.id, projectID: chat.projectID, title: chat.title, code: coldRestoreRetries[chat.id]?.code ?? .failed)
        }
    }

    // MARK: lifecycle

    /// Called by `boot()` of the app only, like the backups.
    func startColdSessionReconcile(every interval: Duration = .seconds(300)) {
        guard coldSessionLoop == nil else { return }
        let manager = coldSessionManager, commit = saveColdSession
        coldSessionLoop = Task { [weak self] in
            await manager.keepReconciled(every: interval, chats: { [weak self] in await self?.state.chats ?? [] },
                                         client: { [weak self] in await self?.coldSessionClient },
                                         config: { [weak self] in await self?.currentBackupConfig ?? .default }, commit: commit)
        }
    }
    /// Only one agent supports offloading, so every unsettled record belongs to it. The engine treats the sessions of another
    /// agent as unknown.
    private var coldSessionClient: AgentClient? {
        state.chats.first { chat in chat.coldSessionRef.map { $0.state != .hot } ?? false }?.nativeSession.flatMap { client($0.connection) }
    }
    func stopColdSessionOffload() async {
        coldSessionLoop?.cancel(); coldSessionLoop = nil
        for id in Array(coldRestoreRetries.keys) { forgetColdRestore(id) }
        await cancelAllOffloads()
    }
    /// Moves the archive of a deleted chat to the trash of Google Drive. The engine repeats it while Drive does not answer.
    func trashColdSession(of removed: Chat) {
        guard removed.coldSessionRef != nil else { return }
        let manager = coldSessionManager, config = currentBackupConfig
        Task { await manager.trashSession(of: removed, config: config) }
    }
}
