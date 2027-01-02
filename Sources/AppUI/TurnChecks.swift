import Foundation
import AgentContract
import AppCore

/// Finds out whether a finished turn waits for the user and what the chat came to: from the answer's final `[!ACTION]` block
/// (`StructuredActionParser`), otherwise from a light model (`TurnTriage`).
/// The answer is stored with that version of the chat, so each finished turn costs at most one model call.
extension WorkspaceModel {
    struct TurnTriageTarget: Hashable {
        let connection: AgentConnectionID
        let model: String
        let route: RequestRoute
    }

    /// Checks the chat after `turnCheckDelay`, unless a new turn starts first (`cancelTurnCheck`).
    func scheduleTurnCheck(_ id: String) {
        cancelTurnCheck(id)
        guard !shuttingDown, !isRoutineChat(id), chat(id)?.isCoordinator != true, chat(id)?.isWakeupAudit != true else { return }
        // A finished group waits only for this check before its digest.
        let delay = isLastOfCoordinatorGroup(id) ? min(turnCheckDelay, coordinatorAutomation.groupCheckDelay) : turnCheckDelay
        turnCheckTimers[id] = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self else { return }
            if self.needsTurnCheck(id) { _ = await self.checkTurn(id) }
            // A cancelled timer was already replaced or removed.
            if !Task.isCancelled { self.turnCheckTimers[id] = nil }
        }
    }

    func cancelTurnCheck(_ id: String) { turnCheckTimers.removeValue(forKey: id)?.cancel() }

    func stopTurnChecks() {
        for id in Array(turnCheckTimers.keys) { cancelTurnCheck(id) }
    }

    /// Checks lost with the previous launch: unread results and chats of the last day, in projects the user sees.
    /// Chats that wait by a check of an older build are checked once more. The coordinator never waits for the user by a check.
    func resumeTurnChecks(now: Date = Date()) {
        let hidden = Set(state.projects.filter(\.isHidden).map(\.id))
        for chat in activeChats where !chat.isCoordinator && !chat.isWakeupAudit && !hidden.contains(chat.projectID) && !isBusy(threadID: chat.id) {
            let recent = chat.hasUnreadResponse || now.timeIntervalSince(chat.updated) < 24 * 3600
            if chat.currentTurnCheck.map(\.isOutdated) ?? recent { scheduleTurnCheck(chat.id) }
        }
    }

    /// False when an exact rule already decides the chat's state; `ChatState` lets a question win only over the rest.
    func needsTurnCheck(_ id: String) -> Bool {
        guard let chat = chat(id), !chat.isArchived, !chat.isCoordinator, !chat.isWakeupAudit, chat.currentTurnCheck?.isOutdated != false, !isRoutineChat(id),
              !isCrossReviewActive(chatID: id) else { return false }
        return switch chatState(chat, chatStateContext()) {
        // Only an outdated check gets here with `reply`.
        case .done, .inProgress(.background), .waiting(.reply), .waiting(.important), .waiting(.pullRequest): true
        case .waiting, .inProgress: false
        }
    }

    /// The check of the chat's current version, made now if it is missing. Nil when the chat changed meanwhile.
    /// Checks run one at a time, so the timer and auto-archive never ask about the same turn twice.
    func checkTurn(_ id: String) async -> TurnCheck? {
        let previous = lastTurnCheck
        let task = Task { [weak self] () -> TurnCheck? in
            await previous?.value
            return await self?.performTurnCheck(id)
        }
        lastTurnCheck = Task { _ = await task.value }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private func performTurnCheck(_ id: String) async -> TurnCheck? {
        guard !Task.isCancelled, !shuttingDown, let chat = chat(id), !chat.isCoordinator, !chat.isWakeupAudit, !chat.isUnattendedIntegrator, !isCrossReviewActive(chatID: id) else { return nil }
        if let check = chat.currentTurnCheck, !check.isOutdated { return check }
        let outcome = await triageTurn(chat)
        guard !Task.isCancelled, !isBusy(threadID: id), !isCodingWorkerActive(chatID: id), !isCrossReviewActive(chatID: id),
              let index = chatIndex(id), state.chats[index].updated == chat.updated,
              // The user settled or answered an outdated question while it was checked again.
              state.chats[index].turnCheck == chat.turnCheck else { return nil }
        return recordTurnCheck(outcome, at: index)
    }

    /// Checks a turn that just ended by the `[!ACTION]` block of its final answer, without a model and a delay.
    /// False when there is no block or an exact rule already decides the chat's state.
    func checkTurnByAction(_ id: String, answer: String?) -> Bool {
        guard let outcome = answer.flatMap(StructuredActionParser.parse)?.outcome, !shuttingDown, needsTurnCheck(id),
              chat(id)?.isUnattendedIntegrator != true, let index = chatIndex(id) else { return false }
        cancelTurnCheck(id)
        _ = recordTurnCheck(outcome, at: index)
        return true
    }

    private func recordTurnCheck(_ outcome: TurnTriage.Outcome, at index: Int) -> TurnCheck {
        let chat = state.chats[index]
        let check = TurnCheck(checkedUpdatedAt: chat.updated, waits: outcome.decision == .waiting && !TurnTriage.repeats(outcome, resolved: chat.resolvedQuestion),
                              summary: outcome.summary, question: outcome.question, source: outcome.source)
        state.chats[index].turnCheck = check
        persist(); refreshDockBadge()
        reconcileCoordinatorDigests()
        if check.waits { wakeups.reconcileIdleTakeovers() }
        if let planID = chat.handoffPlanRef?.planID {
            Task { [weak self] in _ = await self?.autoArchiveCompletedPlanChats(planID: planID) }
        }
        return check
    }

    private func triageTurn(_ chat: Chat) async -> TurnTriage.Outcome {
        if let turnTriageOverride { return await turnTriageOverride(chat) }
        var turns = (try? await clientForChat(chat.id).history(sessionForChat(chat.id))) ?? []
        if turns.isEmpty, let stored = try? await store.recentMessages(conversationID: chat.id, limit: TurnTriage.maximumMessages), !stored.isEmpty {
            turns = [AgentHistoryTurn(id: "", items: stored, startedAt: nil, completedAt: nil, duration: nil, isComplete: true)]
        }
        let id = chat.id, turnStart = turns.last?.timing(fallback: nil)?.startedAt ?? chat.updated
        let launched = await Task.detached {
            ChatEventLog.events(chat: id).contains { $0.kind == "handoff" && $0.date >= turnStart && $0.text.hasPrefix(Self.handoffLaunchedEvent) }
        }.value
        let excerpt = TurnTriage.excerpt(title: chat.title, turns: turns, backgroundWork: backgroundWorkChatIDs.contains(id), launchedHandoff: launched,
                                         resolvedQuestion: chat.resolvedQuestion)
        let answer = turns.last?.items.last { $0.kind == "assistant" }?.text
        // A launch settles the request to launch, which the block cannot know.
        if !launched, let outcome = answer.flatMap(StructuredActionParser.parse)?.outcome { return outcome }
        guard !excerpt.messages.isEmpty, let encoded = try? TurnTriage.encode(excerpt) else { return TurnTriage.heuristic(excerpt, answer: answer) }
        let sourceSession = try? sessionForChat(chat.id)
        let quota = await coordinatorQuotaSnapshot(turnTriageTargets(for: chat))
        return await runTurnTriageTargets(chatID: chat.id, excerpt: excerpt, answer: answer, targets: turnTriageTargets(for: chat, quota: quota)) { target in
            guard let client = client(target.connection) else {
                throw ClientFailure(L10n.text("Агент недоступен", "Agent unavailable"))
            }
            let started = Date()
            let (outcome, usage) = try await AgentGenerationRunner(integration: client.integration).triageTurn(
                source: sourceSession?.connection == target.connection ? sourceSession : nil,
                input: encoded,
                model: target.model,
                route: target.route,
                environment: generationEnvironment(connection: target.connection, workspace: ".summary-workspace"),
                language: TurnTriage.language(of: excerpt)
            )
            func count(_ value: Int?) -> String { value.map(String.init) ?? "-" }
            AppLog.lifecycle.notice("Turn check of \(chat.id, privacy: .public): \(outcome.decision.rawValue, privacy: .public), \(target.model, privacy: .public), \(encoded.utf8.count, privacy: .public) bytes, tokens input \(count(usage?.input), privacy: .public) (cached \(count(usage?.cachedInput), privacy: .public)), output \(count(usage?.output), privacy: .public), \(Date().timeIntervalSince(started), format: .fixed(precision: 1), privacy: .public) s")
            return outcome
        }
    }

    /// The next target is tried only when nothing was sent to the previous one or its limit refused the call
    /// (`AgentOperationFailure.allowsNextProvider`); otherwise the offline heuristic answers.
    func runTurnTriageTargets(
        chatID: String,
        excerpt: TurnTriage.Excerpt,
        answer: String? = nil,
        targets: [TurnTriageTarget],
        attempt: (TurnTriageTarget) async throws -> TurnTriage.Outcome
    ) async -> TurnTriage.Outcome {
        for target in targets {
            do {
                return try await attempt(target)
            } catch {
                if Task.isCancelled { break }
                AppLog.lifecycle.warning(
                    "Turn check failed for \(chatID, privacy: .public) via \(target.connection.agent.rawValue, privacy: .public)/\(target.model, privacy: .public): \(error.localizedDescription, privacy: .public)"
                )
                if (error as? AgentOperationFailure)?.allowsNextProvider == false { break }
            }
        }
        return TurnTriage.heuristic(excerpt, answer: answer)
    }

    /// The user's archive summary model if one is chosen, then the light model of the chat's agent, Codex and Claude.
    /// With `quota`, a target with little quota left goes after the others, even the user's own choice.
    func turnTriageTargets(for chat: Chat, quota: CoordinatorQuotaSnapshot? = nil) -> [TurnTriageTarget] {
        let codex = AgentIntegrationFactory.codexProfile.connection
        let claude = AgentIntegrationFactory.claudeProfile.connection
        var targets: [TurnTriageTarget] = []
        func append(_ connection: AgentConnectionID, model: String?) {
            let status = agentState(connection)
            guard connection == codex || connection == claude, status.connected, status.authenticated, client(connection) != nil,
                  let model, !model.isEmpty else { return }
            let target = TurnTriageTarget(connection: connection, model: model, route: .direct)
            if !targets.contains(target) { targets.append(target) }
        }
        func light(_ connection: AgentConnectionID) -> String? {
            let preferred = AgentIntegrationFactory.turnTriageModels(for: connection), offered = agentState(connection).models
            guard connection == codex, !offered.isEmpty else { return preferred.first }
            return preferred.first { id in offered.contains { $0.id == id } } ?? CodexModelDefaults.resolve(state.model, available: offered)
        }
        if let override = state.resolvedArchiveSummaryModel {
            let offered = agentState(override.connection).models
            append(override.connection, model: override.connection == codex && !offered.isEmpty
                ? CodexModelDefaults.resolve(override.model, available: offered) : override.model)
        }
        if let own = chat.nativeSession?.connection { append(own, model: light(own)) }
        append(codex, model: light(codex))
        append(claude, model: light(claude))
        guard let quota else { return targets }
        return targets.filter { !quota.isLow($0) } + targets.filter(quota.isLow)
    }
}
