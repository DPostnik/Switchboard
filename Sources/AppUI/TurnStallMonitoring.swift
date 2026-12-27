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
}

/// Every `TurnStallWatch.checkInterval` while turns run: a turn without progress is marked in the chat with Stop and
/// Retry. Only a runaway output is stopped automatically, and nothing is repeated without the user's click. With the
/// coordinator's autonomy on, a silent turn may also be stopped and continued once (`CoordinatorEventRouter.swift`), and a
/// chat of the coordinator whose runaway turn was stopped gets one look (`CoordinatorWakeupRouter`).
@MainActor extension WorkspaceModel {
    func beginTurnStallWatch(chatID: String, turnID: String, now: Date = Date()) {
        // Engines may announce the same turn twice.
        guard turnStallClock.turns[chatID]?.turnID != turnID, chat(chatID)?.isWakeupAudit != true else { return }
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
        let argument = turn.activeToolArgument
        activity.setToolArgumentProgress((argument?.bytes ?? 0) >= TurnStallWatch.toolArgumentVisibleBytes ? argument : nil, for: chatID)
        // Progress ends a silence at once; a runaway output is judged by the next check.
        if let stall = activity.turnStalls[chatID], stall.reason != .runawayOutput { activity.setTurnStall(nil, for: chatID) }
    }

    func endTurnStallWatch(chatID: String, keepingPromptOf turnID: String? = nil) {
        turnStallClock.turns[chatID] = nil
        turnStallClock.autoStopped[chatID] = nil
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

    /// The user's Retry: interrupts the stuck turn and sends its request again only after the turn ended cleanly.
    /// After an uncertain or failed end the request stays in the paused queue for the user to decide.
    func retryStuckTurn(_ chatID: String) async {
        guard !shuttingDown, let turn = runningTurnID(for: chatID), isTurnStalled(chatID: chatID, turnID: turn),
              runs[chatID]?.priorityMessageID == nil, let chat = chat(chatID), !chat.isArchived, !isChangingChat(chatID) else { return }
        guard let prompt = turnStallClock.prompts[chatID], prompt.turnID == turn else {
            error = L10n.text("Агент начал этот ход сам, повторять нечего. Останови его и напиши новое сообщение.",
                              "The agent started this turn itself, so there is no request to retry. Stop it and write a new message.")
            return
        }
        guard turnStallClock.retrying.insert(chatID).inserted else { return }
        defer { turnStallClock.retrying.remove(chatID) }
        // The repeated request keeps the authority of the turn it repeats.
        let trigger = chatID == coordinator.chat?.id ? coordinator.activeTurn?.trigger : nil
        // An unconfirmed interruption must not leave a claim that repeats the request when the turn completes later.
        guard await interruptThread(chatID), hasChat(chatID), !isChangingChat(chatID) else { return }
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
    }
}
