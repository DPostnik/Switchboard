import Foundation
import AgentContract
import AppCore

/// State of the check loop for stuck turns (`TurnStallMonitoring`).
@MainActor final class TurnStallClock {
    var task: Task<Void, Never>?
    var lastCheck: Date?
    /// When the Mac last woke up, judged from a late check; sleep stops the agents too.
    var awakeSince: Date?
    /// Chat ID -> activity of its running turn.
    var turns: [String: TurnActivityTracker] = [:]
    /// Chat ID -> the running turn's request without Switchboard's notes and who wrote it, for Retry.
    var prompts: [String: (turnID: String, text: String, origin: MessageOrigin?)] = [:]
    /// Chat ID -> turn the app already stopped at a runaway limit.
    var autoStopped: [String: String] = [:]
    /// Chats whose Retry waits for the interruption to be accepted.
    var retrying: Set<String> = []
    /// Chats whose silent turn is being checked by the watchdog now.
    var watchdogInFlight: Set<String> = []
    /// Chat ID -> turn the user was already alerted about.
    var watchdogAlerted: [String: String] = [:]
    /// Chat ID -> the watchdog's latest check.
    var watchdogLastProbe: [String: (turnID: String, date: Date)] = [:]
}

/// Every `TurnStallWatch.checkInterval` while turns run: a turn without progress is marked in the chat with Stop and
/// Retry. Only a runaway output is stopped automatically, and nothing is repeated without the user's click. With the
/// coordinator's autonomy on, a silent turn may also be stopped and continued once (`CoordinatorEventRouter.swift`), and a
/// chat of the coordinator whose runaway turn was stopped gets one look (`CoordinatorWakeupRouter`). After
/// `TurnStallWatch.watchdogInactivityLimit` the watchdog ends a turn whose process is gone and alerts about one that still runs.
@MainActor extension WorkspaceModel {
    func beginTurnStallWatch(chatID: String, turnID: String, now: Date = Date()) {
        // Engines may announce the same turn twice.
        guard turnStallClock.turns[chatID]?.turnID != turnID, chat(chatID)?.isWakeupAudit != true, chat(chatID)?.isBatchIntegrator != true else { return }
        endTurnStallWatch(chatID: chatID, keepingPromptOf: turnID)
        turnStallClock.turns[chatID] = TurnActivityTracker(turnID: turnID, startedAt: now)
        guard turnStallClock.task == nil else { return }
        turnStallClock.lastCheck = now
        turnStallClock.task = Task { [weak self] in
            while true {
                do { try await Task.sleep(for: .seconds(TurnStallWatch.checkInterval)) } catch { return }
                guard let self else { return }
                guard self.checkStalledTurns() else { self.turnStallClock.task = nil; return }
            }
        }
    }

    func noteTurnPrompt(_ text: String, chatID: String, turnID: String, origin: MessageOrigin? = nil) {
        turnStallClock.prompts[chatID] = (turnID, text, origin)
    }

    func observeTurnActivityItem(_ item: TranscriptItem, chatID: String, now: Date = Date()) {
        updateTurnActivity(chatID, turnID: item.turnID) { $0.observe(item, at: now) }
        if item.kind == "user", let turn = item.turnID, turnStallClock.turns[chatID]?.turnID == turn,
           turnStallClock.prompts[chatID]?.turnID != turn {
            noteTurnPrompt(item.text, chatID: chatID, turnID: turn, origin: item.origin)
        }
    }
    func observeTurnActivityDelta(turnID: String?, chatID: String, now: Date = Date()) {
        updateTurnActivity(chatID, turnID: turnID) { $0.observeDelta(at: now) }
    }
    func observeTurnActivityStatus(turnID: String?, chatID: String, now: Date = Date()) {
        updateTurnActivity(chatID, turnID: turnID) { $0.touch(at: now) }
    }
    /// Called before `tokenTotals` takes the report, which is the count of the step before it.
    func observeTurnActivityUsage(turnID: String?, total: TokenCounters?, snapshot: UsageSnapshot, chatID: String, now: Date = Date()) {
        updateTurnActivity(chatID, turnID: turnID) { $0.observeUsage(previous: tokenTotals[chatID], total: total, snapshot: snapshot, at: now) }
    }

    private func updateTurnActivity(_ chatID: String, turnID: String?, _ change: (inout TurnActivityTracker) -> Void) {
        guard var turn = turnStallClock.turns[chatID], turnID == nil || turnID == turn.turnID else { return }
        change(&turn)
        turnStallClock.turns[chatID] = turn
        resolveWatchdogAlert(chatID)
        let argument = turn.activeToolArgument
        activity.setToolArgumentProgress((argument?.bytes ?? 0) >= TurnStallWatch.toolArgumentVisibleBytes ? argument : nil, for: chatID)
        // Progress ends a silence at once; a runaway output is judged by the next check.
        if let stall = activity.turnStalls[chatID], stall.reason != .runawayOutput { activity.setTurnStall(nil, for: chatID) }
    }

    func endTurnStallWatch(chatID: String, keepingPromptOf turnID: String? = nil) {
        turnStallClock.turns[chatID] = nil
        turnStallClock.autoStopped[chatID] = nil
        turnStallClock.watchdogLastProbe[chatID] = nil
        resolveWatchdogAlert(chatID)
        if turnID == nil || turnStallClock.prompts[chatID]?.turnID != turnID { turnStallClock.prompts[chatID] = nil }
        activity.setTurnStall(nil, for: chatID)
        activity.setToolArgumentProgress(nil, for: chatID)
    }

    func stopAllTurnStallWatches() {
        turnStallClock.task?.cancel(); turnStallClock.task = nil
        for id in Array(turnStallClock.turns.keys) { endTurnStallWatch(chatID: id) }
    }

    /// One pass over every running turn. Returns false when none runs any more.
    @discardableResult
    func checkStalledTurns(now: Date = Date()) -> Bool {
        // A check far later than planned means the Mac slept; silence counts from the wake-up.
        if let last = turnStallClock.lastCheck, now.timeIntervalSince(last) > TurnStallWatch.checkInterval + 60 { turnStallClock.awakeSince = now }
        turnStallClock.lastCheck = now
        for (chatID, turn) in turnStallClock.turns {
            guard runningTurnID(for: chatID) == turn.turnID else { endTurnStallWatch(chatID: chatID); continue }
            let otherWork = hasWorkBesideTurn(chatID)
            // Silence counts from the end of a wait for the user, a worker or background work.
            if otherWork { turnStallClock.turns[chatID]?.deferSilence(at: now) }
            let stall = TurnStallWatch.evaluate(turn, now: now, awakeSince: turnStallClock.awakeSince, hasOtherWork: otherWork)
            if let stall, activity.turnStalls[chatID] == nil {
                AppLog.delivery.notice("Chat \(chatID, privacy: .public): turn \(turn.turnID, privacy: .public) looks stuck: \(stall.reason.rawValue, privacy: .public)")
                autonomyIntake.collect(.turnStalled, .p2, code: "turn-stall." + stall.reason.rawValue, chatID: chatID, now: now)
            }
            activity.setTurnStall(stall, for: chatID)
            if let stall { recoverStalledTurn(chatID, stall: stall, now: now) }
            if TurnStallWatch.shouldRunWatchdog(turn, now: now, awakeSince: turnStallClock.awakeSince, hasOtherWork: otherWork) {
                startTurnWatchdog(chatID: chatID, turn: turn, now: now)
            }
            guard let stall, TurnStallWatch.shouldAutoStop(stall), turnStallClock.autoStopped[chatID] != turn.turnID,
                  runs[chatID]?.stopRequested != true else { continue }
            turnStallClock.autoStopped[chatID] = turn.turnID
            warning = stall.autoStopNotice()
            ChatEventLog.append(chat: chatID, kind: "turn", text: "Turn \(turn.turnID) stopped by the app: " + stall.autoStopNotice(language: .english))
            Task {
                guard await interruptThread(chatID, pauseOwner: .appError), wakeups.mayWatch(chatID),
                      await endOfTurn(turn.turnID, in: chatID) != nil else { return }
                await wakeups.wake(.runawayStopped, chatID: chatID)
            }
        }
        return !turnStallClock.turns.isEmpty
    }

    // MARK: Watchdog

    private func startTurnWatchdog(chatID: String, turn: TurnActivityTracker, now: Date) {
        if let last = turnStallClock.watchdogLastProbe[chatID], last.turnID == turn.turnID,
           now.timeIntervalSince(last.date) < TurnStallWatch.watchdogProbeInterval { return }
        guard !shuttingDown, turnStallClock.watchdogInFlight.insert(chatID).inserted else { return }
        turnStallClock.watchdogLastProbe[chatID] = (turn.turnID, now)
        Task {
            await runTurnWatchdog(chatID: chatID, turn: turn, now: now)
            turnStallClock.watchdogInFlight.remove(chatID)
        }
    }

    private func runTurnWatchdog(chatID: String, turn: TurnActivityTracker, now: Date) async {
        guard let session = try? sessionForChat(chatID) else { return }
        let turnID = turn.turnID
        let probe = await probeSilentTurn(chatID: chatID, turnID: turnID, session: session)
        var recorded: [TranscriptItem] = []
        if probe.processState == .gone, let snapshot = try? await store.loadTranscript(conversationID: chatID) {
            // From the turn's first item on: a tool call stored without a turn ID still shows that the text before it is not final.
            recorded = Array(LocalHistory.items(snapshot).drop { $0.turnID != turnID })
        }
        // The turn may have ended, moved on or got other work during the check.
        guard !shuttingDown, runningTurnID(for: chatID) == turnID, let current = turnStallClock.turns[chatID], current == turn,
              !hasWorkBesideTurn(chatID) else { return }
        switch TurnStallWatch.watchdogAction(turn: current, probe: probe, fallbackAssistantReply: AgentTurnWatchdogProbe.finalReply(in: recorded)) {
        case .wait: break
        case .reconcileCompleted(let reply): await reconcileFinishedTurn(chatID: chatID, turnID: turnID, session: session, reply: reply, recorded: recorded)
        case .failAndAlert: await failLostTurn(chatID: chatID, turnID: turnID, session: session, now: now)
        case .alertStalled: await alertStalledTurn(chatID: chatID, turn: current, now: now)
        }
    }

    private func probeSilentTurn(chatID: String, turnID: String, session: AgentSessionReference) async -> AgentTurnWatchdogProbe {
        guard chatConnected(chatID), let client = client(session.connection) else { return .init(processState: .gone) }
        do { return try await client.probeRunningTurn(turnID, session: session) } catch {
            if case .unsupported? = (error as? AgentOperationFailure)?.rejection { return .init(processState: .unknown) }
            return .init(processState: .gone)
        }
    }

    private func reconcileFinishedTurn(chatID: String, turnID: String, session: AgentSessionReference, reply: String, recorded: [TranscriptItem]) async {
        logWatchdog(chatID, turnID, "finished without a completion event; its process is gone and its final reply is stored, so it is marked completed")
        if !recorded.contains(where: { $0.kind == "assistant" && $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == reply }) {
            var item = TranscriptItem(id: Self.recoveredReplyID(turnID), kind: "assistant", text: reply)
            item.turnID = turnID
            await receive(AgentEvent(session: session, payload: .item(item)), from: session.connection)
        }
        // The real completion may have arrived while the reply was stored.
        guard runningTurnID(for: chatID) == turnID else { return }
        latestAnswers[chatID] = reply
        await receive(AgentEvent(session: session, payload: .completed(AgentTurnCompletion(
            id: turnID, status: .completed, hasError: false, error: nil, history: Self.emptyHistory(turnID)))), from: session.connection)
    }

    private func failLostTurn(chatID: String, turnID: String, session: AgentSessionReference, now: Date) async {
        logWatchdog(chatID, turnID, "lost its process without a final reply; it is marked failed and not repeated")
        let message = L10n.text("Процесс агента завершился без финального ответа. Запрос не повторён.",
                                "The agent process ended without a final reply. The request was not repeated.")
        autonomyIntake.collect(.turnStalled, .p1, code: "turn-watchdog.process-gone-no-reply", chatID: chatID, now: now) { message }
        await autonomyIntake.recordOverviewEvent(OverviewAutonomyEvent(
            episodeKey: "turn-watchdog:\(chatID):\(turnID)", kind: .routineFailed, tone: .critical,
            title: L10n.text("Ход прерван: процесс агента завершился", "Turn interrupted: the agent process ended"), detail: message,
            projectID: chat(chatID)?.projectID, chatID: chatID, createdAt: now))
        guard runningTurnID(for: chatID) == turnID else { return }
        await receive(AgentEvent(session: session, payload: .completed(AgentTurnCompletion(
            id: turnID, status: .failed, hasError: true, error: message, history: Self.emptyHistory(turnID)))), from: session.connection)
    }

    private func alertStalledTurn(chatID: String, turn: TurnActivityTracker, now: Date) async {
        guard turnStallClock.watchdogAlerted[chatID] != turn.turnID else { return }
        turnStallClock.watchdogAlerted[chatID] = turn.turnID
        logWatchdog(chatID, turn.turnID, "is silent past the watchdog limit but may still run; the user is alerted")
        let title = L10n.text("Ход агента завис", "An agent turn is stuck")
        let silence = ResponseTiming.duration(max(0, Int(now.timeIntervalSince(turn.lastActivityAt))), language: L10n.language)
        let detail = L10n.text("Нет активности \(silence), финального ответа нет. Ход не остановлен: проверь чат, останови или повтори запрос.",
                               "No activity for \(silence) and no final reply. The turn was not stopped: check the chat, then stop or retry it.")
        let identifier = Self.stalledEpisodeKey(chatID, turn.turnID)
        postNotice(threadID: chatID, title: title, identifier: identifier, body: detail)
        mobileRemote.postPush(thread: chatID, id: identifier, subject: .turnFailed, text: detail)
        autonomyIntake.collect(.turnStalled, .p1, code: "turn-watchdog.stalled-no-reply", chatID: chatID, now: now) { detail }
        await autonomyIntake.recordOverviewEvent(OverviewAutonomyEvent(
            episodeKey: identifier, kind: .routineFailed, tone: .warning, title: title, detail: detail,
            projectID: chat(chatID)?.projectID, chatID: chatID, createdAt: now))
    }

    private func resolveWatchdogAlert(_ chatID: String) {
        guard let turnID = turnStallClock.watchdogAlerted.removeValue(forKey: chatID) else { return }
        autonomyIntake.resolveOverviewEvent(episodeKey: Self.stalledEpisodeKey(chatID, turnID))
    }

    private static func stalledEpisodeKey(_ chatID: String, _ turnID: String) -> String { "turn-watchdog-stalled:\(chatID):\(turnID)" }

    private static func recoveredReplyID(_ turnID: String) -> String { "watchdog:\(turnID):assistant" }

    /// A history reload replaces the stored transcript; a recovered reply that the adapter's history lacks stays in its turn.
    static func keepingRecoveredReplies(from stored: [TranscriptItem], in turns: [AgentHistoryTurn]) -> [AgentHistoryTurn] {
        let replies = stored.filter { $0.id.hasPrefix("watchdog:") }
        guard !replies.isEmpty else { return turns }
        return turns.map { turn in
            guard let id = turn.id, let reply = replies.first(where: { $0.id == recoveredReplyID(id) }),
                  AgentTurnWatchdogProbe.finalReply(in: turn.items) == nil else { return turn }
            return turn.replacingItems(turn.items + [reply])
        }
    }

    /// The app's own transcript keeps the items; without dates the timing falls back to what the app observed.
    private static func emptyHistory(_ turnID: String) -> AgentHistoryTurn {
        AgentHistoryTurn(id: turnID, items: [], startedAt: nil, completedAt: nil, duration: nil)
    }

    private func logWatchdog(_ chatID: String, _ turnID: String, _ text: String) {
        AppLog.delivery.notice("Watchdog, chat \(chatID, privacy: .public): turn \(turnID, privacy: .public) \(text, privacy: .public)")
        ChatEventLog.append(chat: chatID, kind: "turn", text: "Watchdog: turn \(turnID) \(text)")
    }

    private func hasWorkBesideTurn(_ chatID: String) -> Bool {
        codingWorkerHoldsChat(chatID) || crossReviews[chatID] != nil
            || (seesStalledBackgroundTasks(chatID) ? activity.hasLiveBackgroundActivity(for: chatID) : activity.hasBackgroundActivity(for: chatID))
            || pending.contains { $0.threadID == chatID }
    }

    /// A stalled background task no longer excuses a silent turn when it holds a restart, or in a project with autonomy.
    private func seesStalledBackgroundTasks(_ chatID: String) -> Bool {
        restartRequested || (chat(chatID).flatMap { project($0.projectID) }?.resolvedAutonomyMode ?? .off) != .off
    }

    /// The turn is stuck right now, with nothing else working or waiting in its chat.
    func isTurnStalled(chatID: String, turnID: String?) -> Bool {
        guard let turnID, let stall = activity.turnStalls[chatID] else { return false }
        return stall.turnID == turnID && runningTurnID(for: chatID) == turnID && !isSending(threadID: chatID) && !hasWorkBesideTurn(chatID)
    }

    /// The Retry of the web, which shows it only when it would work now.
    func canRetryStuckTurn(_ chatID: String) -> Bool {
        guard let turn = runs[chatID]?.turnID else { return false }
        return isTurnStalled(chatID: chatID, turnID: turn) && turnStallClock.prompts[chatID]?.turnID == turn
            && runs[chatID]?.priorityMessageID == nil && !turnStallClock.retrying.contains(chatID)
    }

    /// The user's Retry: interrupts the stuck turn and sends its request again only after the turn ended cleanly.
    /// After an uncertain or failed end the request stays in the paused queue for the user to decide.
    /// False when nothing was queued.
    @discardableResult func retryStuckTurn(_ chatID: String) async -> Bool {
        guard !shuttingDown, let turn = runningTurnID(for: chatID), isTurnStalled(chatID: chatID, turnID: turn),
              runs[chatID]?.priorityMessageID == nil, let chat = chat(chatID), !chat.isArchived, !isChangingChat(chatID) else { return false }
        guard let prompt = turnStallClock.prompts[chatID], prompt.turnID == turn else {
            error = L10n.text("Агент начал этот ход сам, повторять нечего. Останови его и напиши новое сообщение.",
                              "The agent started this turn itself, so there is no request to retry. Stop it and write a new message.")
            return false
        }
        guard turnStallClock.retrying.insert(chatID).inserted else { return false }
        defer { turnStallClock.retrying.remove(chatID) }
        // The repeated request keeps the authority of the turn it repeats.
        let trigger = chatID == coordinator.chat?.id ? coordinator.activeTurn?.trigger : nil
        // An unconfirmed interruption must not leave a claim that repeats the request when the turn completes later.
        guard await interruptThread(chatID), hasChat(chatID), !isChangingChat(chatID) else { return false }
        let message = QueuedMessage(id: "local-user:" + UUID().uuidString, threadID: chatID, projectID: chat.projectID,
                                    text: prompt.text, model: dispatchModel(chat), effort: dispatchEffort(chat), origin: prompt.origin)
        if let trigger { coordinator.registerTrigger(trigger, for: message.id, chatID: chatID) }
        state.queuedMessages = [message] + queuedMessages
        if runs[chatID]?.turnID == turn {
            runs[chatID, default: ChatRunState()].priorityMessageID = message.id
        } else if let end = completedTurns[chatID + ":" + turn], end.status == .cancelled || end.status == .completed, !end.hasError,
                  !isBusy(threadID: chatID) {
            // The turn ended before the interrupt call returned.
            releaseQueue(chatID)
            runs[chatID, default: ChatRunState()].interruptedFor = end.status == .cancelled ? message.id : nil
            scheduleQueue(threadID: chatID)
        }
        persist()
        return true
    }
}
