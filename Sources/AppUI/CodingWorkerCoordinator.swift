import Foundation
import AgentContract
import AppCore
import AppTranscript

/// Tracks one active cross-agent coding worker execution for a chat.
@MainActor final class CodingWorkerRun {
    let id: String
    let projectID: UUID
    let runner: any CodingWorkerExecuting
    var task: Task<Void, Never>?

    init(id: String, projectID: UUID, runner: any CodingWorkerExecuting = AgentIntegrationFactory.makeCodingWorkerRunner()) {
        self.id = id
        self.projectID = projectID
        self.runner = runner
    }

    func stop() {
        task?.cancel()
        task = nil
        let activeRunner = runner
        Task { await activeRunner.cancel() }
    }
}

@MainActor extension WorkspaceModel {
    var hasActiveCodingWorker: Bool {
        !codingWorkers.isEmpty || !stoppingWorkers.isEmpty
    }

    func isCodingWorkerActive(chatID: String) -> Bool {
        codingWorkers[chatID] != nil
    }

    /// A running turn or a running coding worker: the chat works, whichever agent does it.
    func isChatWorking(_ id: String) -> Bool {
        isBusy(threadID: id) || isCodingWorkerActive(chatID: id)
    }

    /// The worker ended and its wakeup is about to start the chat's next turn.
    func isCodingWorkerWakeInFlight(chatID: String) -> Bool {
        guard let worker = chat(chatID)?.codingWorker, worker.wakeDelivered, chatConnected(chatID) else { return false }
        return isSending(threadID: chatID)
            || (runs[chatID]?.queuePaused == false && queuedMessages.contains { $0.id == worker.wakeLocalID })
    }

    /// Live line of a chat whose coding worker runs, for the lists and Fringe.
    func codingWorkerActivityStatus(chatID: String) -> String? {
        guard isCodingWorkerActive(chatID: chatID), var worker = chat(chatID)?.codingWorker else { return nil }
        if let progress = activity.codingWorkerProgress[chatID] {
            worker.updateProgress(turn: progress.turn, activity: progress.activity)
        }
        let title = L10n.text("Кодер Claude", "Claude coding worker")
        return [title, worker.activity].compactMap { $0 }.joined(separator: " · ")
    }

    /// The chat's workers, newest first; the running one shows its live step.
    func codingWorkersForDisplay(chatID: String) -> [CodingWorkerState] {
        guard var workers = chat(chatID)?.allCodingWorkers else { return [] }
        if let progress = activity.codingWorkerProgress[chatID], let index = workers.firstIndex(where: \.isActive) {
            workers[index].updateProgress(turn: progress.turn, activity: progress.activity)
        }
        return workers
    }

    /// Scans per-chat coding-worker inboxes off `@MainActor` and launches valid requests.
    func processCodingWorkerRequestsAsync() async {
        guard !shuttingDown else { return }
        let root = codingWorkerInboxRoot
        let pending = await Task.detached(priority: .utility) {
            CodingWorkerInbox.loadWithDiagnostics(root: root)
        }.value
        applyOversizedCodingWorkerRequests(pending.oversized)
        applyCodingWorkerRequests(pending.requests)
    }

    func processCodingWorkerRequests(for chatID: String? = nil) {
        guard !shuttingDown else { return }
        let pending = CodingWorkerInbox.loadWithDiagnostics(chatID: chatID, root: codingWorkerInboxRoot)
        applyOversizedCodingWorkerRequests(pending.oversized)
        applyCodingWorkerRequests(pending.requests)
    }

    func discardCodingWorkerRequests(for chatID: String) {
        let pending = CodingWorkerInbox.loadWithDiagnostics(chatID: chatID, root: codingWorkerInboxRoot)
        for url in pending.requests.map(\.url) + pending.oversized.map(\.url) {
            CodingWorkerInbox.consume(url)
        }
    }

    /// Workers of the previous launch must be gone before their chats count as interrupted: a chat that continues next to
    /// a live orphan would share its workspace.
    func bootNormalizeInterruptedCodingWorkers(sweeper: ProcessSweeper = .shared, inboxRoot: URL? = nil) async {
        await sweeper.sweepOrphanedCodingWorkers(activeLabels: Set(codingWorkers.map { "cw:\($0.key):\($0.value.id)" }))
        normalizeInterruptedCodingWorkers(inboxRoot: inboxRoot)
    }

    func normalizeInterruptedCodingWorkers(inboxRoot: URL? = nil, now: Date = Date()) {
        CodingWorkerInbox.removeStaleArtifacts(root: inboxRoot ?? codingWorkerInboxRoot)
        var changed = false
        for index in state.chats.indices {
            func normalized(_ worker: CodingWorkerState) -> CodingWorkerState {
                var worker = worker
                worker.markInterruptedForRestart(now: now)
                // Older builds counted every content block as a turn.
                worker.currentTurn = min(worker.currentTurn, worker.maxTurns)
                return worker
            }
            let chat = state.chats[index]
            let worker = chat.codingWorker.map(normalized), history = chat.codingWorkerHistory?.map(normalized)
            guard worker != chat.codingWorker || history != chat.codingWorkerHistory else { continue }
            state.chats[index].codingWorker = worker
            state.chats[index].codingWorkerHistory = history
            if worker?.interruptedByRestart == true, chat.codingWorker?.interruptedByRestart != true {
                state.chats[index].restartInterruptedAt = worker?.finishedAt ?? now
            }
            changed = true
        }
        if changed { persist() }
    }

    /// Wakes every chat whose worker the previous exit interrupted, once.
    func continueInterruptedCodingWorkersAfterRestart() {
        guard !shuttingDown else { return }
        for chat in state.chats where !chat.isArchived {
            guard let worker = chat.codingWorker, worker.interruptedByRestart == true, !worker.wakeDelivered else { continue }
            wakeAfterCodingWorker(chatID: chat.id, text: CodingWorkerWake.interruptedByRestartMessage(for: worker))
        }
    }

    private func applyCodingWorkerRequests(_ items: [(url: URL, request: CodingWorkerRequest)]) {
        guard !shuttingDown, !items.isEmpty else { return }
        var handledChats: Set<String> = []
        for item in items {
            let request = item.request
            let chatID = request.chatID
            // A running turn may still fail or be stopped, and a stopping worker still holds the workspace. The file stays
            // for `finishActiveTurn`, the end of the stop, or the next watcher tick.
            guard !isBusy(threadID: chatID), stoppingWorkers[chatID] == nil else { continue }
            // Consume each request file once before launching (Invariant 13).
            guard CodingWorkerInbox.consume(item.url) else { continue }
            guard handledChats.insert(chatID).inserted else { continue }
            guard codingWorkers[chatID] == nil,
                  runs[chatID]?.stopRequested != true else { continue }
            startCodingWorker(chatID: chatID, request: request)
        }
    }

    /// Tells each chat whose request exceeded the size limit, once: the file goes first (Invariant 13).
    private func applyOversizedCodingWorkerRequests(_ items: [CodingWorkerOversizedRequest]) {
        guard !shuttingDown else { return }
        for item in items {
            let folder = CodingWorkerInbox.folderName(chatID: item.chatID)
            guard let chat = state.chats.first(where: { CodingWorkerInbox.folderName(chatID: $0.id) == folder }) else {
                CodingWorkerInbox.consume(item.url) // The chat is gone.
                continue
            }
            guard !isBusy(threadID: chat.id), stoppingWorkers[chat.id] == nil else { continue }
            guard CodingWorkerInbox.consume(item.url), runs[chat.id]?.stopRequested != true else { continue }
            AppLog.lifecycle.error("Coding worker request \(item.workerID, privacy: .public) of chat \(chat.id, privacy: .public) refused: \(item.byteCount, privacy: .public) bytes")
            ChatEventLog.append(chat: chat.id, kind: "coding-worker", text: "Refused \(item.workerID): \(item.byteCount) bytes")
            queueContinuation(chat.id, text: CodingWorkerWake.oversizedRequestMessage(byteCount: item.byteCount),
                              localID: "coding-worker-oversized:\(item.workerID)")
        }
    }

    private func startCodingWorker(chatID: String, request: CodingWorkerRequest) {
        guard let chatIndex = chatIndex(chatID),
              !state.chats[chatIndex].isArchived,
              !state.chats[chatIndex].isScheduledRecord,
              state.chats[chatIndex].chatSearch != true,
              state.chats[chatIndex].nativeSession?.connection.agent == .antigravity,
              state.chats[chatIndex].useSubagents != false,
              !state.chats[chatIndex].isCoordinator,
              !state.chats[chatIndex].isWakeupAudit, !state.chats[chatIndex].isBatchIntegrator,
              let project = state.projects.first(where: { $0.id == state.chats[chatIndex].projectID }),
              let cwd = workingDirectory(forChat: chatID) else { return }

        let role = state.chats[chatIndex].resolvedRole(in: project, catalog: roleCatalog)
        guard ChatDirectory.codingWorkerAllowed(roleID: role.id) else { return }

        let settings = resolvedCodingWorker(for: project)
        guard settings.enabled else { return }

        // The restart waits for every worker, so a new one could hold it back without end.
        guard !restartRequested else {
            AppLog.lifecycle.notice("Coding worker request \(request.id, privacy: .public) of chat \(chatID, privacy: .public) refused: a restart is pending")
            ChatEventLog.append(chat: chatID, kind: "coding-worker", text: "Refused \(request.id): a restart is pending")
            registerRestartContinuation?(chatID)
            queueContinuation(chatID, text: CodingWorkerWake.restartPendingRefusedMessage(), localID: "coding-worker-restart:\(request.id)")
            return
        }

        if let issue = request.specIssue(cwd: cwd) {
            AppLog.lifecycle.error("Coding worker request \(request.id, privacy: .public) of chat \(chatID, privacy: .public) refused: spec or spec_path")
            ChatEventLog.append(chat: chatID, kind: "coding-worker", text: "Refused \(request.id): spec or spec_path")
            queueContinuation(chatID, text: CodingWorkerWake.specRefusedMessage(issue: issue), localID: "coding-worker-spec:\(request.id)")
            return
        }

        let profile = role.profile(for: project, addOns: state.chats[chatIndex].resolvedAddOns(in: project, catalog: roleCatalog), sharedRoots: sharedRoots, catalog: roleCatalog)
        let maxTurns = request.resolvedMaxTurns(default: settings.maxTurns)
        let (effort, effortClampedFrom) = CodingWorkerSettings.resolveEffort(requested: request.effort, base: settings.effort)
        let timeoutSeconds = request.resolvedTimeoutSeconds(default: settings.timeoutSeconds, effectiveEffort: effort,
                                                            effectiveMaxTurns: maxTurns, configuredDefaultMaxTurns: settings.maxTurns)

        // Minimal diagnostics-only `switchboard_chats` so the worker shares heavy-work `project_diagnostics`
        // without exposing `run_coding_worker` (prevents recursion) or cross-chat tools.
        let diagnosticsArgs: [String]? = {
            guard profile.shell != .off,
                  let script = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/server.py"),
                  FileManager.default.fileExists(atPath: script.path) else { return nil }
            return ChatDirectory.serverArguments(script: script.path, snapshot: nil, chat: chatID, diagnosticsProject: cwd)
        }()

        CodingWorkerInbox.writeActiveMarker(chatID: chatID, workerID: request.id, root: codingWorkerInboxRoot)
        let workerState = CodingWorkerState(
            id: request.id,
            goal: request.goal,
            model: settings.model,
            effort: effort,
            maxTurns: maxTurns,
            timeoutSeconds: timeoutSeconds,
            status: .running,
            activity: L10n.text("Запускаю кодера Claude…", "Starting Claude coding worker…")
        )
        state.chats[chatIndex].beginCodingWorker(workerState)
        activity.retainCodingWorkerTimelines(state.chats[chatIndex].allCodingWorkers.map(\.id), for: chatID)
        persist()

        let run = CodingWorkerRun(id: request.id, projectID: project.id)
        codingWorkers[chatID] = run
        activity.setCodingWorkerProgress(nil, for: chatID)
        refreshDockBadge()
        let projectID = project.id
        let roleID = role.id
        let ledger = capabilityLedger
        let input = CodingWorkerExecutionInput(
            request: request,
            model: settings.model,
            effort: effort,
            effortClampedFrom: effortClampedFrom,
            maxTurns: maxTurns,
            timeoutSeconds: timeoutSeconds,
            cwd: cwd,
            profile: profile,
            diagnosticsServerArguments: diagnosticsArgs,
            chatID: chatID,
            home: Locations.claudeHome,
            resources: Bundle.main.resourceURL
        )

        AppLog.lifecycle.notice("Coding worker \(request.id, privacy: .public) started for chat \(chatID, privacy: .public) (model: \(settings.model, privacy: .public), effort: \(effort, privacy: .public), maxTurns: \(maxTurns))")
        ChatEventLog.append(chat: chatID, kind: "coding-worker", text: "Started \(settings.model) (\(effort)), maxTurns=\(maxTurns), timeout=\(timeoutSeconds)s")

        run.task = Task { [weak self, weak run] in
            guard let run else { return }
            let result = await run.runner.run(
                input,
                onProgress: { [weak self] progress in
                    Task { @MainActor [weak self] in
                        self?.updateCodingWorkerProgress(chatID: chatID, workerID: request.id, progress: progress)
                    }
                },
                onCapability: { record in
                    let decision = CapabilityDecision(
                        chatID: chatID,
                        runID: nil,
                        projectID: projectID,
                        roleID: roleID,
                        agent: "claude",
                        record: record,
                        audit: false
                    )
                    Task { await ledger.record(decision) }
                }
            )
            await MainActor.run { [weak self] in
                self?.finishCodingWorker(chatID: chatID, workerID: request.id, result: result)
            }
        }
    }

    func updateCodingWorkerProgress(chatID: String, workerID: String, progress: CodingWorkerProgress) {
        guard codingWorkers[chatID]?.id == workerID else { return }
        // The lists read the progress; without the steps they redraw only when the turn or the activity changes.
        activity.setCodingWorkerProgress(.init(turn: progress.turn, activity: progress.activity), for: chatID)
        if !progress.steps.isEmpty { activity.setCodingWorkerTimeline(.init(progress), for: chatID, worker: workerID) }
    }

    func finishCodingWorker(chatID: String, workerID: String, result: CodingWorkerResult) {
        // A stop or the app's shutdown already settled a run that is no longer registered.
        guard codingWorkers[chatID]?.id == workerID else {
            recordChangesOfStoppedWorker(chatID: chatID, workerID: workerID, result: result)
            return
        }
        codingWorkers.removeValue(forKey: chatID)
        CodingWorkerInbox.removeActiveMarker(chatID: chatID, matchingWorkerID: workerID, root: codingWorkerInboxRoot)
        // Messages that waited for the worker go out even when it wakes nobody; a paused queue stays paused.
        defer { scheduleQueue(threadID: chatID) }
        activity.setCodingWorkerProgress(nil, for: chatID)
        AppLog.lifecycle.notice("Coding worker \(workerID, privacy: .public) finished for chat \(chatID, privacy: .public) with status \(result.status.rawValue, privacy: .public) (turns: \(result.turnsUsed)/\(result.maxTurns), elapsed: \(result.elapsedSeconds)s)")
        ChatEventLog.append(chat: chatID, kind: "coding-worker", text: "Finished \(result.status.rawValue) (\(result.turnsUsed)/\(result.maxTurns) turns, \(result.elapsedSeconds)s)")

        guard let index = chatIndex(chatID), state.chats[index].codingWorker?.id == workerID else { return }
        state.chats[index].codingWorker?.finish(result: result)
        // A cancelled run was stopped on purpose: nothing wakes the chat, and its queue keeps the user's pause.
        if result.status == .cancelled {
            state.chats[index].codingWorker?.markWakeDelivered()
            persist()
            refreshDockBadge()
            return
        }
        guard !state.chats[index].isArchived else { persist(); return }
        wakeAfterCodingWorker(chatID: chatID, text: CodingWorkerWake.message(for: result))
    }

    /// A stopped worker reads the workspace changes only after its process ended; the rest of its state stands.
    private func recordChangesOfStoppedWorker(chatID: String, workerID: String, result: CodingWorkerResult) {
        guard !shuttingDown, let index = chatIndex(chatID), var worker = state.chats[index].codingWorker,
              worker.id == workerID, worker.status == .cancelled else { return }
        worker.recordChanges(of: result)
        guard worker != state.chats[index].codingWorker else { return }
        state.chats[index].codingWorker = worker
        persist()
    }

    /// Queues the chat's continuation after its worker ended. The delivery mark is saved before the send
    /// (Invariant 13), so each run wakes the chat at most once.
    private func wakeAfterCodingWorker(chatID: String, text: String) {
        guard let index = chatIndex(chatID), var worker = state.chats[index].codingWorker,
              worker.markWakeDelivered() else { return }
        state.chats[index].codingWorker = worker
        persist()
        defer { refreshDockBadge() }
        let localID = worker.wakeLocalID, chat = state.chats[index]
        guard !queuedMessages.contains(where: { $0.id == localID }) else { return }
        if shuttingDown {
            holdForRestart(QueuedMessage(id: localID, threadID: chatID, projectID: chat.projectID, text: text,
                                         model: dispatchModel(chat), effort: dispatchEffort(chat)), first: false)
            return
        }
        guard queueContinuation(chatID, text: text, localID: localID) else {
            noteCodingWorkerWakeFailed(chatID: chatID, worker: worker)
            return
        }
        guard let connection = chat.nativeSession?.connection, !chatConnected(chatID) || !chatAuthenticated(chatID) else { return }
        Task { [weak self] in await self?.connectForCodingWorkerWake(chatID: chatID, connection: connection, worker: worker) }
    }

    /// Nothing drains the queue when an agent connects, so the wakeup is sent from here. Without an agent it stays
    /// in the paused queue, and the chat asks for attention.
    private func connectForCodingWorkerWake(chatID: String, connection: AgentConnectionID, worker: CodingWorkerState) async {
        if !chatConnected(chatID) { await connectForContinuation(connection) }
        while agentState(connection).connecting {
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
        }
        guard !shuttingDown, queuedMessages.contains(where: { $0.id == worker.wakeLocalID }) else { return }
        if chatConnected(chatID), chatAuthenticated(chatID) {
            scheduleQueue(threadID: chatID)
        } else {
            pauseQueue(chatID, owner: .appError)
            noteCodingWorkerWakeFailed(chatID: chatID, worker: worker)
            refreshDockBadge()
        }
    }

    /// The chat cannot continue by itself, so it asks for the user's attention like a failed turn.
    private func noteCodingWorkerWakeFailed(chatID: String, worker: CodingWorkerState) {
        guard let index = chatIndex(chatID) else { return }
        AppLog.lifecycle.error("Coding worker \(worker.id, privacy: .public): chat \(chatID, privacy: .public) could not be continued")
        let recap = L10n.text("Кодер закончил работу, но чат не удалось продолжить автоматически. Проверь подключение агента и напиши в чат.",
                              "The coding worker ended, but the chat could not continue on its own. Check the agent connection and send a message.")
        state.chats[index].lastTurnFailed = true
        state.chats[index].recap = recap
        recordUnreadCompletion(threadID: chatID, completionID: worker.wakeLocalID)
        postNotice(threadID: chatID, title: L10n.text("Чат не продолжен", "Chat not continued"),
                   identifier: worker.wakeLocalID, completionID: worker.wakeLocalID, body: recap)
    }

    /// Settles the chat's worker at once. Until its process is gone, `stoppingWorkers` holds the chat's queue and requests.
    func stopCodingWorker(chatID: String, reason: CodingWorkerStopReason = .userStopped) {
        let active = codingWorkers.removeValue(forKey: chatID)
        if let active {
            active.task?.cancel()
            let token = UUID(), previous = stoppingWorkers[chatID]?.task
            stoppingWorkers[chatID] = (token, Task { [weak self] in
                await previous?.value
                await active.runner.cancel()
                guard let self, self.stoppingWorkers[chatID]?.id == token else { return }
                self.stoppingWorkers.removeValue(forKey: chatID)
                // A request that a turn wrote meanwhile comes before the messages queued behind it.
                self.processCodingWorkerRequests(for: chatID)
                self.scheduleQueue(threadID: chatID)
                self.refreshDockBadge()
            })
        }
        CodingWorkerInbox.removeActiveMarker(chatID: chatID, root: codingWorkerInboxRoot)
        discardCodingWorkerRequests(for: chatID)
        if let index = chatIndex(chatID), state.chats[index].codingWorker?.isActive == true {
            if let progress = activity.codingWorkerProgress[chatID] {
                state.chats[index].codingWorker?.updateProgress(turn: progress.turn, activity: progress.activity)
            }
            state.chats[index].codingWorker?.markStopped(reason: reason)
            persist()
        }
        activity.setCodingWorkerProgress(nil, for: chatID)
        if let active {
            ChatEventLog.append(chat: chatID, kind: "coding-worker", text: "Stopped \(active.id) (\(reason))")
            refreshDockBadge()
        }
    }

    func stopCodingWorkers(forProject projectID: UUID, reason: CodingWorkerStopReason = .permissionRevoked) {
        let matching = codingWorkers.filter { $0.value.projectID == projectID }.map(\.key)
        for chatID in matching {
            stopCodingWorker(chatID: chatID, reason: reason)
        }
    }

    func stopAllCodingWorkers(reason: CodingWorkerStopReason = .permissionRevoked) {
        for chatID in Array(codingWorkers.keys) {
            stopCodingWorker(chatID: chatID, reason: reason)
        }
    }

    /// The chat's workspace belongs to a coding worker that runs or is still stopping, so no turn may start there.
    func codingWorkerHoldsChat(_ chatID: String) -> Bool {
        isCodingWorkerActive(chatID: chatID) || stoppingWorkers[chatID] != nil
    }

    func noteMessageWaitsForCodingWorker() {
        error = L10n.text("Сообщение ждёт в очереди: оно уйдёт, когда кодер Claude закончит или остановится.",
                          "The message waits in the queue: it goes out when the Claude coding worker finishes or stops.")
    }

    func stopAllCodingWorkersForShutdown() {
        for (chatID, run) in codingWorkers {
            run.stop()
            CodingWorkerInbox.removeActiveMarker(chatID: chatID, root: codingWorkerInboxRoot)
            if let index = chatIndex(chatID) {
                if let progress = activity.codingWorkerProgress[chatID] {
                    state.chats[index].codingWorker?.updateProgress(turn: progress.turn, activity: progress.activity)
                }
                state.chats[index].codingWorker?.markInterruptedForRestart()
                // The next launch finds this worker already marked, so its time is recorded here.
                if let worker = state.chats[index].codingWorker, worker.interruptedByRestart == true {
                    state.chats[index].restartInterruptedAt = worker.finishedAt
                }
            }
            activity.setCodingWorkerProgress(nil, for: chatID)
        }
        codingWorkers.removeAll()
    }

    /// Resolved target label passed into `<switchboard-current-turn-context>` when `run_coding_worker` is enabled.
    func codingWorkerTargetLabel(chatID: String, connection: AgentConnectionID?, project: Project?,
                                 roleID: String?, useSubagents: Bool?, isInteractive: Bool) -> String? {
        guard isInteractive,
              connection?.agent == .antigravity,
              useSubagents != false,
              ChatDirectory.codingWorkerAllowed(roleID: roleID) else { return nil }
        let settings = resolvedCodingWorker(for: project)
        return settings.enabled ? settings.targetLabel : nil
    }

    /// Optional per-turn visual/UI task routing instruction passed into `<switchboard-current-turn-context>`.
    func visualRoutingGuidance(connection: AgentConnectionID?, isCoordinator: Bool,
                               useSubagents: Bool?, isInteractive: Bool,
                               codingWorkerTarget: String?) -> String? {
        guard isInteractive else { return nil }
        let settings = state.resolvedVisualTaskRouting
        guard settings.enabled else { return nil }
        if isCoordinator {
            return VisualTaskRouting.coordinatorGuidance(settings: settings)
        }
        guard connection?.agent == .antigravity, useSubagents != false else { return nil }
        return VisualTaskRouting.antigravityDelegationGuidance(settings: settings, codingWorkerTarget: codingWorkerTarget)
    }
}
