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

/// The current or last run of `runColdOffloadBatch`.
struct ColdOffloadProgress: Equatable {
    var running = false
    /// Sessions moved to Google Drive.
    var completed = 0
    var total = 0
    var lastErrorCode: ColdSessionErrorCode?
}

/// What the open chat and the web client say about a session that is not on this Mac.
enum ColdSessionNotice: Equatable {
    case cold, restoring, failed(ColdSessionErrorCode)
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
        // The age check first: it leaves few chats for the others, and every remote snapshot counts the candidates.
        let old = ColdSessionOffloadManager.candidates(in: chats, queued: queuedMessages, runs: jobLedger.runs, inUse: offloadingChatIDs,
                                                       inactivityDays: currentBackupConfig.coldOffloadInactivityDays)
        guard !old.isEmpty else { return [] }
        let backgroundWork = backgroundWorkChatIDs
        return old.filter { chat in
            let id = chat.id
            return !isChatWorking(id) && !isSending(threadID: id) && !isChangingChat(id) && !isSummarizingArchiveChat(id) && !restoringChatIDs.contains(id)
                && !backgroundWork.contains(id) && !pending.contains { $0.threadID == id } && !isChatProtectedByActiveHandoffPlan(chat)
        }
    }
    /// All chats that a run would offload now, the oldest first.
    var coldOffloadCandidates: [Chat] {
        offloadCandidates(in: state.chats.filter { traits($0.nativeSession?.connection).contains(.sessionOffload) && !chatsWithoutSessionFiles.contains($0.id) })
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

    // MARK: runs

    /// Google Drive is selected and connected, and the user has the current recovery key.
    var canOffloadColdSessions: Bool { canOffloadColdSessions(with: currentBackupConfig) }
    func canOffloadColdSessions(with config: SQLiteBackupConfig) -> Bool {
        config.remoteProvider == .googleDrive && sqliteBackupStatus?.googleDriveConfigured == true && sqliteBackupStatus?.keyExportConfirmed == true
    }
    /// Offloads the oldest chats one after another and returns at the end. `maxDuration` limits the start of the next chat.
    /// Without limits of the caller only the nightly run has them.
    func runColdOffloadBatch(manual: Bool, maxChats: Int? = nil, maxDuration: Duration? = nil) async {
        await startColdOffloadBatch(manual: manual, maxChats: maxChats, maxDuration: maxDuration)?.value
    }
    /// The new run, already visible in `coldOffloadStatus`; nil when none may start.
    private func startColdOffloadBatch(manual: Bool, maxChats: Int? = nil, maxDuration: Duration? = nil) -> Task<Void, Never>? {
        guard coldOffloadBatch == nil, !shuttingDown, !restartRequested, canOffloadColdSessions, manual || currentBackupConfig.coldOffloadEnabled else { return nil }
        let chatLimit = maxChats ?? (manual ? Int.max : 50), durationLimit = maxDuration ?? (manual ? nil : .seconds(1200))
        let candidates = coldOffloadCandidates
        coldOffloadProgress = ColdOffloadProgress(running: true, total: min(candidates.count, chatLimit))
        let task = Task {
            await offloadOldChats(candidates, maxChats: chatLimit, maxDuration: durationLimit)
            coldOffloadBatch = nil
            logColdOffloadEnd()
        }
        coldOffloadBatch = task
        return task
    }
    private func logColdOffloadEnd() {
        AppLog.lifecycle.notice("Cold offload finished: \(self.coldOffloadProgress.completed, privacy: .public) of \(self.coldOffloadProgress.total, privacy: .public), error \(self.coldOffloadProgress.lastErrorCode?.rawValue ?? "-", privacy: .public)")
    }
    private func offloadOldChats(_ candidates: [Chat], maxChats: Int, maxDuration: Duration?) async {
        let start = ContinuousClock.now
        var waiting = candidates[...], attempts = 0, transportFailures = 0
        defer { coldOffloadProgress.running = false }
        for agent in Set(waiting.compactMap { $0.nativeSession?.connection }) where !agentState(agent).connected { await connect(agent) }
        while attempts < maxChats, let chat = waiting.popFirst() {
            if anyChatRunsOrSends { try? await Task.sleep(for: activityCleanupBusyPause) }
            guard !Task.isCancelled, !shuttingDown, !restartRequested, maxDuration.map({ ContinuousClock.now - start < $0 }) ?? true else { return }
            do {
                // It refuses a chat that is in use by now.
                try await offloadSession(forChat: chat.id)
                attempts += 1; transportFailures = 0
                coldOffloadProgress.completed += 1
            } catch {
                let code = Self.coldSessionCode(error)
                switch code {
                // The chat is in use, or its user has just come back to it.
                case .sessionBusy, .cancelled: break
                case .sessionMissing: chatsWithoutSessionFiles.insert(chat.id)
                default:
                    attempts += 1
                    coldOffloadProgress.lastErrorCode = code
                }
                switch code {
                // Every other chat would fail too.
                case .keyExportRequired, .keyMissing, .unsupportedProvider: return
                case .authRequired, .network, .quotaExceeded, .rcloneNotInstalled, .keychainUnavailable:
                    transportFailures += 1
                    if transportFailures == Self.coldOffloadTransportFailureLimit { return }
                    if coldOffloadTransportBackoff > .zero, attempts < maxChats, !waiting.isEmpty {
                        try? await Task.sleep(for: coldOffloadTransportBackoff * transportFailures)
                    }
                default: break
                }
            }
            guard !Task.isCancelled else { return }
            let total = min(attempts + waiting.count, maxChats)
            if coldOffloadProgress.total != total { coldOffloadProgress.total = total }
        }
    }
    /// Failures in a row that end a run: Google Drive does not answer.
    private static let coldOffloadTransportFailureLimit = 3
    /// Returns when the run has ended. The sessions that are already in Google Drive stay there.
    func cancelColdOffloadBatch() async {
        guard let batch = coldOffloadBatch else { return }
        batch.cancel()
        await cancelAllOffloads()
        await batch.value
    }
    /// The next run tries the chats again that the engine gave up on, and with `includePendingRetries` those that wait for a retry.
    func resetSkippedColdSessions(includePendingRetries: Bool = false) async throws {
        chatsWithoutSessionFiles = []
        for index in state.chats.indices {
            guard let ref = state.chats[index].coldSessionRef,
                  ref.skippedReason != nil || includePendingRetries && ref.state == .hot && (ref.failureCount > 0 || ref.nextRetryAt != nil) else { continue }
            state.chats[index].coldSessionRef?.skippedReason = nil
            state.chats[index].coldSessionRef?.failureCount = 0
            state.chats[index].coldSessionRef?.nextRetryAt = nil
        }
        try await store.save(state)
    }
    var coldOffloadStatus: RemoteColdOffloadStatus {
        let config = currentBackupConfig, progress = coldOffloadProgress
        var status = RemoteColdOffloadStatus(enabled: config.coldOffloadEnabled, inactivityDays: config.coldOffloadInactivityDays, canEnable: canOffloadColdSessions,
                                             running: progress.running, completed: progress.completed, total: progress.total,
                                             candidateCount: coldOffloadCandidates.count, lastErrorCode: progress.lastErrorCode)
        for ref in state.chats.lazy.compactMap(\.coldSessionRef) {
            if ref.state == .cold { status.coldCount += 1; status.freedBytes += ref.originalBytes ?? 0 }
            if ref.skippedReason != nil { status.skippedCount += 1 }
        }
        return status
    }

    // MARK: tool

    func startColdOffloadControlWatcher() {
        coldOffloadControlWatcher?.cancel()
        coldOffloadControlWatcher = Self.watchWrites(to: coldOffloadControlDirectory) { [weak self] in
            Task { @MainActor [weak self] in await self?.processColdOffloadControlRequests() }
        }
    }

    func processColdOffloadControlRequests() async {
        guard !shuttingDown else { return }
        let directory = coldOffloadControlDirectory
        for request in ColdOffloadControlInbox.take(directory: directory) {
            let reply = await answerColdOffloadControl(request)
            AppLog.lifecycle.notice("Cold offload \(request.action.rawValue, privacy: .public) asked by \(request.sourceChatID, privacy: .public): \(reply.status.rawValue, privacy: .public)")
            do { try ColdOffloadControlInbox.answer(reply, directory: directory) }
            catch { AppLog.lifecycle.error("Cold offload answer not saved: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// `cold_offload`: the same actions as in the backup settings, for the chats that have the app-state tools.
    func answerColdOffloadControl(_ request: ColdOffloadControlRequest) async -> ColdOffloadControlReply {
        func reply(_ status: ColdOffloadControlReply.Status, _ message: String) -> ColdOffloadControlReply {
            ColdOffloadControlReply(id: request.id, status: status, message: message, coldOffload: coldOffloadStatus)
        }
        guard !shuttingDown, let source = chat(request.sourceChatID), mayUseAppStateControls(source) else {
            return reply(.refused, L10n.text("Этот чат не может управлять выгрузкой старых сессий.", "This chat cannot control the offload of old sessions."))
        }
        if request.action != .status, source.isCoordinator, coordinator.activeTurn?.trigger != .user { return reply(.refused, Self.coordinatorTriggerRefusal) }
        switch request.action {
        case .status:
            return reply(.unchanged, L10n.text("Текущее состояние выгрузки.", "The current state of the offload."))
        case .run:
            guard coldOffloadBatch == nil else { return reply(.unchanged, L10n.text("Выгрузка уже идёт.", "The offload already runs.")) }
            guard canOffloadColdSessions else {
                return reply(.refused, L10n.text("Сначала подключи Google Drive и экспортируй ключ восстановления в настройках бэкапов.",
                                                 "Connect Google Drive and export the recovery key in the backup settings first."))
            }
            guard startColdOffloadBatch(manual: true) != nil else {
                return reply(.refused, L10n.text("Приложение ждёт перезапуска.", "The app waits for a restart."))
            }
            return reply(.done, L10n.text("Выгрузка запущена.", "The offload started."))
        case .cancel:
            guard coldOffloadBatch != nil else { return reply(.unchanged, L10n.text("Выгрузка не идёт.", "No offload runs.")) }
            await cancelColdOffloadBatch()
            return reply(.done, L10n.text("Выгрузка остановлена.", "The offload stopped."))
        case .resetSkipped:
            guard coldOffloadBatch == nil else { return reply(.refused, L10n.text("Сначала останови выгрузку.", "Stop the offload first.")) }
            do { try await resetSkippedColdSessions(includePendingRetries: request.includePendingRetries ?? false) } catch {
                return reply(.refused, L10n.text("Не удалось сохранить сброс.", "Could not save the reset."))
            }
            return reply(.done, L10n.text("Следующая выгрузка снова попробует эти чаты.", "The next offload tries these chats again."))
        }
    }

    // MARK: restore

    /// Nil for a chat whose session is on this Mac, and for an archived chat, which takes no messages.
    func coldSessionNotice(for chat: Chat) -> ColdSessionNotice? {
        if restoringChatIDs.contains(chat.id) { return .restoring }
        guard !chat.isArchived else { return nil }
        if let code = coldRestoreErrors[chat.id] { return .failed(code) }
        return chat.coldSessionRef.map { [.cold, .restoring].contains($0.state) } == true ? .cold : nil
    }
    func remoteColdSession(_ chat: Chat) -> RemoteColdSession? {
        guard let notice = coldSessionNotice(for: chat) else { return nil }
        let ref = chat.coldSessionRef
        var remote = RemoteColdSession(state: notice == .restoring ? .restoring : .cold, offloadedAt: ref?.offloadedAt.map(Self.remoteTimestampFormatter.string(from:)),
                                       originalBytes: ref?.originalBytes)
        if case .failed(let code) = notice { remote.errorCode = code }
        return remote
    }
    /// The user's "Restore" and "Retry" in the chat. `coldRestoreErrors` has the result of a failure.
    func restoreColdSessionNow(forChat id: String) async {
        guard !shuttingDown, let chat = chat(id), !isChangingChat(id), !restoringChatIDs.contains(id), let connection = chat.nativeSession?.connection else { return }
        if !chatConnected(id) { await connect(connection) }
        guard chatConnected(id) else {
            coldRestoreErrors[id] = .failed
            return
        }
        // Without `restoredAt` the next nightly run takes the session away again.
        if (try? await ensureHotSession(forChat: id)) != nil, let index = chatIndex(id) {
            state.chats[index].restoredAt = Date()
            persist()
        }
        // Messages that came during the restore.
        if hasChat(id) { scheduleQueue(threadID: id) }
    }
    /// A new chat of the same project with the text that waits in the cold one, which keeps its copy.
    func openNewChatFromCold(chatID id: String) {
        guard let chat = chat(id), project(chat.projectID)?.isRemoved == false else { return }
        let text = draft(chatID: id)
        projectID = chat.projectID
        newChat()
        if !text.isEmpty, !draft.contains(text) { draft = draft.isEmpty ? text : draft + "\n\n" + text }
    }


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
        if coldRestoreErrors[id] != nil { coldRestoreErrors[id] = nil }
        if let ref = chat.coldSessionRef, ref.state != .hot { noteRestoring(id) }
        defer { if restoringChatIDs.remove(id) != nil { updateQueueWait(id) } }
        do {
            if try await coldSessionManager.ensureHotSession(chat, client: client, config: currentBackupConfig, commit: saveColdSession) {
                loadedThreads.remove(id)
                AppLog.lifecycle.notice("Session of chat \(id, privacy: .public) restored from Google Drive")
            }
        } catch {
            let code = Self.coldSessionCode(error)
            AppLog.lifecycle.error("Session of chat \(id, privacy: .public) not restored: \(code.rawValue, privacy: .public)")
            if hasChat(id) { coldRestoreErrors[id] = code }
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
        await cancelColdOffloadBatch()
        await cancelAllOffloads()
    }
    /// Moves the archive of a deleted chat to the trash of Google Drive. The engine repeats it while Drive does not answer.
    func trashColdSession(of removed: Chat) {
        guard removed.coldSessionRef != nil else { return }
        let manager = coldSessionManager, config = currentBackupConfig
        Task { await manager.trashSession(of: removed, config: config) }
    }
}
