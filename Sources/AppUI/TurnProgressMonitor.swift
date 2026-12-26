import Foundation
import AgentContract
import AppCore

/// Live turn progress monitor for long-running Antigravity turns.
/// Keeps a bounded in-memory buffer per running turn, surfaces zero-token live state (steps checklist,
/// active tool, elapsed timer) to `ChatActivityStore.turnProgress` (consumed by macOS `ChatActivityStrip`
/// and Web remote sync), and supports on-demand AI digests plus opt-in periodic auto-summaries.
@MainActor extension WorkspaceModel {
    func supportsLiveProgressSummary(for chatID: String) -> Bool {
        guard let connection = connectionOfChat(chatID) else { return false }
        return supportsLiveProgressSummary(connection)
    }

    func supportsLiveProgressSummary(_ connection: AgentConnectionID) -> Bool {
        agentState(connection).descriptor?.capabilities.contains(.liveProgressSummary) == true
    }

    /// Preferred lightweight model in the chat's own provider family (Antigravity: Gemini Helium first).
    func turnProgressModel(for connection: AgentConnectionID) -> String {
        let preferred = AgentIntegrationFactory.progressSummaryModels(for: connection)
        let offered = Set(agentState(connection).models.map(\.id))
        if !offered.isEmpty {
            for candidate in preferred where offered.contains(candidate) {
                return candidate
            }
        }
        return preferred.first ?? ""
    }

    /// Display label for the lightweight progress model shown in the popover header.
    func turnProgressModelTitle(_ modelID: String, connection: AgentConnectionID?) -> String {
        if let connection, let found = agentState(connection).models.first(where: { $0.id == modelID }),
           !found.displayName.isEmpty {
            return found.displayName
        }
        switch modelID {
        case "gemini-helium": return "Gemini Helium"
        case "gemini-4-hydrogen": return "Gemini Hydrogen"
        case "gemini-4-carbon": return "Gemini Carbon"
        default: return modelID
        }
    }

    func beginTurnProgress(chatID: String, turnID: String, connection: AgentConnectionID, startedAt: Date) {
        stopTurnProgress(for: chatID)
        guard supportsLiveProgressSummary(connection) else { return }
        let existingPrompt = (chatID == self.chatID ? items.last(where: { $0.kind == "user" && $0.turnID == turnID })?.text : nil) ?? ""
        turnProgressBuffers[chatID] = TurnProgressBuffer(turnID: turnID, startedAt: startedAt, userPrompt: existingPrompt)

        let revealDelay = min(turnProgressRevealDelay, turnProgressInitialDelay)
        let remainingInitial = turnProgressInitialDelay > revealDelay ? (turnProgressInitialDelay - revealDelay) : .zero
        let interval = turnProgressInterval
        turnProgressTimers[chatID] = Task { [weak self] in
            if revealDelay > .zero {
                do { try await Task.sleep(for: revealDelay) } catch { return }
                self?.revealTurnProgressStripIfRunning(chatID: chatID, turnID: turnID)
            }
            guard let self, self.turnProgressAutoSummaryEnabled() else { return }
            if remainingInitial > .zero {
                do { try await Task.sleep(for: remainingInitial) } catch { return }
            }
            while !Task.isCancelled {
                guard self.isRunningTurn(chatID: chatID, turnID: turnID) else { return }
                if self.turnProgressAutoSummaryEnabled() {
                    self.refreshTurnProgress(chatID: chatID, manual: false)
                }
                do { try await Task.sleep(for: interval) } catch { return }
            }
        }
    }

    func observeTurnProgressItem(_ item: TranscriptItem, chatID: String) {
        guard var buffer = turnProgressBuffers[chatID] else { return }
        if let itemTurn = item.turnID, itemTurn != buffer.turnID { return }
        let previousSteps = buffer.steps
        let previousActiveTool = buffer.activeToolTitle
        buffer.observe(item)
        turnProgressBuffers[chatID] = buffer
        let stepsChanged = buffer.steps != previousSteps
        let toolChanged = buffer.activeToolTitle != previousActiveTool
        if stepsChanged || toolChanged {
            guard !buffer.steps.isEmpty || buffer.activeToolTitle != nil || activity.turnProgress[chatID] != nil else { return }
            var state = activity.turnProgress[chatID] ?? TurnProgressState(turnID: buffer.turnID, startedAt: buffer.startedAt)
            guard state.turnID == buffer.turnID else { return }
            state.steps = buffer.steps
            state.activeToolTitle = buffer.activeToolTitle
            activity.setTurnProgress(state, for: chatID)
        }
    }

    func observeTurnProgressDelta(_ text: String, turnID: String?, chatID: String) {
        guard var buffer = turnProgressBuffers[chatID] else { return }
        if let turnID, turnID != buffer.turnID { return }
        buffer.observeDelta(text)
        turnProgressBuffers[chatID] = buffer
    }

    func refreshTurnProgress(chatID: String, manual: Bool) {
        guard !shuttingDown,
              let turnID = runningTurnID(for: chatID),
              let buffer = turnProgressBuffers[chatID], buffer.turnID == turnID else { return }
        guard turnProgressTasks[chatID] == nil else { return }
        guard buffer.hasMeaningfulActivity else {
            if manual {
                var state = activity.turnProgress[chatID] ?? TurnProgressState(turnID: turnID, startedAt: buffer.startedAt, steps: buffer.steps)
                state.lastError = L10n.text("Пока нет новых шагов или размышлений для сводки.", "No thinking or tool activity yet to summarize.")
                activity.setTurnProgress(state, for: chatID)
            }
            return
        }
        let fingerprint = buffer.fingerprint()
        let existing = activity.turnProgress[chatID].flatMap { $0.turnID == turnID ? $0 : nil }
        if !manual, let existing, existing.lastObservedDigest == fingerprint {
            return
        }
        if manual, let existing, existing.lastObservedDigest == fingerprint,
           let last = existing.lastAttemptAt, Date().timeIntervalSince(last) < turnProgressMinimumManualInterval {
            return
        }
        guard let chat = chat(chatID), let source = chat.nativeSession,
              let connection = connectionOfChat(chatID),
              supportsLiveProgressSummary(connection),
              let context = agentState(connection).descriptor?.context,
              let client = client(connection) else { return }

        let modelID = turnProgressModel(for: connection)
        guard !modelID.isEmpty else { return }
        let effort = AgentIntegrationFactory.progressSummaryEffort(for: connection)
        let language = L10n.language
        let input: String
        do {
            input = try TurnProgress.buildInput(buffer: buffer, previous: existing?.latest)
        } catch {
            AppLog.turnProgress.error("Failed building turn progress input for \(chatID, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return
        }

        var refreshingState = existing ?? TurnProgressState(turnID: turnID, startedAt: buffer.startedAt, steps: buffer.steps, activeToolTitle: buffer.activeToolTitle)
        refreshingState.steps = buffer.steps
        refreshingState.activeToolTitle = buffer.activeToolTitle
        refreshingState.isRefreshing = true
        refreshingState.lastError = nil
        activity.setTurnProgress(refreshingState, for: chatID)

        let runner = AgentGenerationRunner(integration: client.integration)
        let environment = generationEnvironment(connection: connection, workspace: ".turn-progress-workspace")
        turnProgressRunners[chatID] = runner
        let startedAt = buffer.startedAt
        let scopeKey = buffer.progressScopeKey
        let callStart = Date()
        AppLog.turnProgress.info("Starting turn progress digest for chat \(chatID, privacy: .public) turn \(turnID, privacy: .public) model \(modelID, privacy: .public) manual=\(manual, privacy: .public)")

        turnProgressTasks[chatID] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.turnProgressTasks[chatID] = nil
                self.turnProgressRunners[chatID] = nil
            }
            do {
                let parsed = try await runner.turnProgress(
                    source: source, input: input, model: modelID,
                    effort: effort,
                    route: .direct, environment: environment,
                    language: language, context: context, scopeKey: scopeKey
                )
                try Task.checkCancellation()
                guard self.isRunningTurn(chatID: chatID, turnID: turnID) else { return }
                let now = Date()
                let elapsed = max(0, Int(now.timeIntervalSince(startedAt)))
                let entry = TurnProgressEntry(
                    currentStep: parsed.currentStep, done: parsed.done, nextStep: parsed.nextStep,
                    generatedAt: now, elapsedSeconds: elapsed, model: modelID
                )
                var next = self.activity.turnProgress[chatID].flatMap { $0.turnID == turnID ? $0 : nil }
                    ?? TurnProgressState(turnID: turnID, startedAt: startedAt)
                if let liveBuffer = self.turnProgressBuffers[chatID], liveBuffer.turnID == turnID {
                    next.steps = liveBuffer.steps
                    next.activeToolTitle = liveBuffer.activeToolTitle
                }
                next.record(entry, observedDigest: fingerprint)
                self.activity.setTurnProgress(next, for: chatID)
                AppLog.turnProgress.info("Turn progress ready for chat \(chatID, privacy: .public) in \(Date().timeIntervalSince(callStart), format: .fixed(precision: 1), privacy: .public)s")
            } catch is CancellationError {
                AppLog.turnProgress.info("Turn progress cancelled for chat \(chatID, privacy: .public)")
            } catch {
                AppLog.turnProgress.error("Turn progress failed for chat \(chatID, privacy: .public) after \(Date().timeIntervalSince(callStart), format: .fixed(precision: 1), privacy: .public)s: \(error.localizedDescription, privacy: .public)")
                guard !Task.isCancelled, self.isRunningTurn(chatID: chatID, turnID: turnID) else { return }
                var next = self.activity.turnProgress[chatID].flatMap { $0.turnID == turnID ? $0 : nil }
                    ?? TurnProgressState(turnID: turnID, startedAt: startedAt)
                next.isRefreshing = false
                next.lastAttemptAt = Date()
                next.lastError = error.localizedDescription
                self.activity.setTurnProgress(next, for: chatID)
            }
        }
    }

    func stopTurnProgress(for chatID: String) {
        turnProgressTimers.removeValue(forKey: chatID)?.cancel()
        turnProgressTasks.removeValue(forKey: chatID)?.cancel()
        if let runner = turnProgressRunners.removeValue(forKey: chatID) {
            Task { await runner.stop() }
        }
        let scopeKey = turnProgressBuffers.removeValue(forKey: chatID)?.progressScopeKey
        if let scopeKey, let connection = connectionOfChat(chatID), let client = client(connection) {
            let integration = client.integration
            Task { await integration.releaseGenerationScope(scopeKey) }
        }
        activity.setTurnProgress(nil, for: chatID)
    }

    func stopAllTurnProgress() {
        let ids = Set(turnProgressBuffers.keys)
            .union(turnProgressTimers.keys)
            .union(turnProgressTasks.keys)
            .union(activity.turnProgress.keys)
        for id in ids { stopTurnProgress(for: id) }
    }

    private func revealTurnProgressStripIfRunning(chatID: String, turnID: String) {
        guard isRunningTurn(chatID: chatID, turnID: turnID),
              let buffer = turnProgressBuffers[chatID], buffer.turnID == turnID,
              buffer.hasMeaningfulActivity else { return }
        if activity.turnProgress[chatID] == nil {
            activity.setTurnProgress(
                TurnProgressState(turnID: turnID, startedAt: buffer.startedAt, steps: buffer.steps, activeToolTitle: buffer.activeToolTitle),
                for: chatID
            )
        }
    }

    private func isRunningTurn(chatID: String, turnID: String) -> Bool {
        !shuttingDown && runningTurnID(for: chatID) == turnID
    }
}
