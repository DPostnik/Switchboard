import AgentContract
import AppCore
import Foundation
import Observation

/// Running work of the coordinator on approval requests, by `PendingAction.id`. Nothing here survives a restart: neither do the requests.
@MainActor @Observable final class CoordinatorAccessRuntime {
    /// Notes on the cards.
    var banners: [String: CoordinatorAccessBanner] = [:]
    /// Changes at every switch of the mode or of autonomy: work that waited stops.
    @ObservationIgnored fileprivate(set) var session = UUID()
    /// Requests that the live mode is deciding now, with their chats. Their notifications wait.
    @ObservationIgnored fileprivate(set) var activeLiveTriage: [String: String] = [:]
    /// Each one ends the wait for its request.
    @ObservationIgnored fileprivate(set) var heldNotificationTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored fileprivate(set) var notifiedActionIDs: Set<String> = []
    /// Recommendations of the trial mode that the user has not answered yet.
    @ObservationIgnored fileprivate(set) var trialDecisions: [String: CoordinatorAccessTriage.Outcome] = [:]
    @ObservationIgnored fileprivate var triageTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored fileprivate var runners: [String: AgentGenerationRunner] = [:]
    /// The coordinator's answer is on its way to the agent. It is never sent twice and cannot be taken back.
    @ObservationIgnored fileprivate(set) var answering: Set<String> = []

    @ObservationIgnored var holdDuration: Duration = .seconds(25)
    /// Tests decide themselves.
    @ObservationIgnored var triageOverride: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> CoordinatorAccessTriage.Outcome)?

    /// Stops the check of one request. An answer already on its way goes on.
    fileprivate func stop(_ id: String) {
        triageTasks.removeValue(forKey: id)?.cancel()
        heldNotificationTasks.removeValue(forKey: id)?.cancel()
        runners[id] = nil
        activeLiveTriage[id] = nil
    }
    /// Forgets requests that were answered or withdrawn.
    func prune(keeping open: [PendingAction]) {
        let known = Set(banners.keys).union(activeLiveTriage.keys).union(triageTasks.keys).union(trialDecisions.keys).union(notifiedActionIDs)
        guard !known.isEmpty else { return }
        for id in known.subtracting(open.map(\.id)) {
            stop(id)
            banners[id] = nil; trialDecisions[id] = nil; notifiedActionIDs.remove(id)
        }
    }
}

/// The coordinator's answers to yellow approval requests (invariant 5 of the permission model and its one exception).
/// A red request never gets here, and no path of this file declines a request unless the user asked for it.
@MainActor extension WorkspaceModel {
    // MARK: Switch

    func setCoordinatorAccessMode(_ mode: CoordinatorAccessMode) {
        guard mode != state.resolvedCoordinatorAccessMode else { return }
        state.coordinatorAccessMode = mode
        cancelCoordinatorAccessTriage()
        persist()
        AppLog.lifecycle.notice("Coordinator access mode: \(mode.rawValue, privacy: .public)")
    }

    /// Returns every waiting request to the user at once.
    func cancelCoordinatorAccessTriage() {
        let runtime = coordinatorAccess, held = runtime.activeLiveTriage.keys
        runtime.session = UUID()
        for id in Set(runtime.triageTasks.keys).union(held) { runtime.stop(id) }
        runtime.banners = [:]; runtime.trialDecisions = [:]
        for action in pending where held.contains(action.id) && !runtime.answering.contains(action.id) { releaseNotification(action) }
    }

    func stopCoordinatorAccessTriage() async {
        let runners = Array(coordinatorAccess.runners.values)
        cancelCoordinatorAccessTriage()
        for runner in runners { await runner.stop() }
    }

    // MARK: New request

    /// Notifies about a new request: at once, or after the live mode has looked at it.
    func announcePendingAction(_ action: PendingAction) {
        let mode = state.resolvedCoordinatorAccessMode, runtime = coordinatorAccess, id = action.id
        guard !shuttingDown, state.isCoordinatorAutonomyEnabled, mode != .off, let basis = accessBasis(action),
              CoordinatorApprovalClassifier.mayBeYellow(action.interaction, profile: basis.profile) else { return notify(action) }
        let session = runtime.session
        if mode == .live {
            runtime.activeLiveTriage[id] = action.threadID
            runtime.heldNotificationTasks[id] = Task { [weak self] in
                do { try await Task.sleep(for: runtime.holdDuration) } catch { return }
                guard let self, runtime.activeLiveTriage[id] != nil, !runtime.answering.contains(id) else { return }
                self.escalateAccess(action, L10n.text("проверка не успела закончиться.", "the check did not finish in time."))
            }
        } else { releaseNotification(action) }
        runtime.triageTasks[id] = Task { [weak self] in await self?.triageAccess(action, mode: mode, session: session) }
    }

    /// Posts the held notification once, while the request still waits.
    private func releaseNotification(_ action: PendingAction) {
        guard !shuttingDown, pending.contains(where: { $0.id == action.id }), coordinatorAccess.notifiedActionIDs.insert(action.id).inserted else { return }
        notify(action)
    }

    /// The user has seen the card, so a held notification has nothing to tell.
    func noteAccessCardSeen(_ action: PendingAction) {
        if coordinatorAccess.activeLiveTriage[action.id] != nil { coordinatorAccess.notifiedActionIDs.insert(action.id) }
    }

    // MARK: Triage

    /// Whoever cancels this task also decides about the notification.
    private func triageAccess(_ action: PendingAction, mode: CoordinatorAccessMode, session: UUID) async {
        let runtime = coordinatorAccess
        let first = await classifyAccess(action)
        guard !Task.isCancelled else { return }
        guard case .yellow(_, let targets) = first else {
            runtime.stop(action.id)
            return releaseNotification(action)
        }
        let outcome: CoordinatorAccessTriage.Outcome
        do { outcome = try await requestAccessTriage(action, targets: targets) }
        catch {
            guard !Task.isCancelled else { return }
            return escalateAccess(action, error.localizedDescription)
        }
        guard !Task.isCancelled else { return }
        guard mayAnswerAccess(action, mode: mode, session: session) else {
            runtime.stop(action.id)
            return releaseNotification(action)
        }
        guard mode == .live else {
            runtime.stop(action.id)
            runtime.trialDecisions[action.id] = outcome
            runtime.banners[action.id] = CoordinatorAccessBanner(outcome)
            return recordAccessDecision(action, .asked, reason: outcome.decision == .allowOnce ? "coordinatorTrialAllow" : "coordinatorTrialEscalate")
        }
        guard outcome.decision == .allowOnce else { return escalateAccess(action, outcome) }
        // Files, the role or the switch may have changed while the model was thinking.
        let second = await classifyAccess(action)
        guard !Task.isCancelled else { return }
        guard second == first, mayAnswerAccess(action, mode: .live, session: session) else {
            return escalateAccess(action, L10n.text("за время проверки что-то изменилось.", "something changed during the check."))
        }
        let failure = await answerAccess(action, allow: true)
        finishAccessAnswer(action, allowed: true, mode: .autonomous, reason: outcome.reason, failure: failure)
    }

    /// Everything the live answer needs, without a suspension point between this check and the answer.
    private func mayAnswerAccess(_ action: PendingAction, mode: CoordinatorAccessMode, session: UUID) -> Bool {
        !shuttingDown && state.isCoordinatorAutonomyEnabled && state.resolvedCoordinatorAccessMode == mode && coordinatorAccess.session == session
            && canAnswerAccess(action)
    }
    /// The request still waits in the same session, and nobody answers it now.
    func canAnswerAccess(_ action: PendingAction) -> Bool {
        pending.contains { $0.id == action.id } && appID(for: action.interaction.session) == action.threadID
            && !coordinatorAccess.answering.contains(action.id) && chatConnected(action.threadID)
    }

    private struct AccessBasis: Equatable {
        let profile: AgentPermissionProfile
        let scope: CoordinatorApprovalClassifier.Scope
    }
    /// The rights and folders of the chat, from the app's own state; nil for a chat the coordinator does not control. A request of an
    /// autonomous worker ends its work, so no model may answer it.
    private func accessBasis(_ action: PendingAction) -> AccessBasis? {
        guard let chat = chat(action.threadID), !chat.isCoordinator, !chat.isWakeupAudit, !chat.isArchived, !chat.isScheduledRecord,
              chat.autonomyBacklogItemKey == nil, chat.autonomyIncidentID == nil, !chat.isBatchIntegrator,
              let project = project(chat.projectID), let folder = workingDirectory(forChat: chat.id) else { return nil }
        let connection = action.interaction.session.connection
        return AccessBasis(profile: runningProfile(chat.permissions(in: project, catalog: roleCatalog, sharedRoots: sharedRoots), agent: connection),
                           scope: .init(projectOrWorktree: folder, antigravityHome: connection.agent == .antigravity ? registration(connection)?.home.path : nil))
    }
    /// Nil when the rights or folders changed meanwhile or are unknown; treat it as red.
    func classifyAccess(_ action: PendingAction) async -> CoordinatorApprovalClassifier.Verdict? {
        guard let basis = accessBasis(action) else { return nil }
        let verdict = await CoordinatorApprovalClassifier().classify(action.interaction, profile: basis.profile, scope: basis.scope)
        return accessBasis(action) == basis ? verdict : nil
    }

    /// Throws only errors whose text the card can show.
    private func requestAccessTriage(_ action: PendingAction, targets paths: [String]) async throws -> CoordinatorAccessTriage.Outcome {
        guard let chat = chat(action.threadID), let command = action.interaction.approvalMetadata?.rawCommand else { throw CancellationError() }
        let now = Date()
        var targets: [TurnTriageTarget] = []
        for target in turnTriageTargets(for: chat) where await freshCoordinatorQuota(target.connection, model: target.model, now: now) == .allowed {
            targets.append(target)
        }
        try Task.checkCancellation()
        guard !targets.isEmpty else {
            throw ClientFailure(L10n.text("для проверки мало квоты, или лимиты неизвестны.", "there is too little quota for a check, or the limits are unknown."))
        }
        guard consumeCoordinatorBudget(.accessTriage, now: now) else {
            throw ClientFailure(L10n.text("бюджет проверок исчерпан.", "the budget of checks is spent."))
        }
        let runtime = coordinatorAccess
        do {
            let input = try CoordinatorAccessTriage.encode(.init(command: command, verifiedTargets: paths,
                                                                 workingDirectory: action.interaction.approvalMetadata?.authoritativeWorkingDirectory,
                                                                 chatTitle: chat.title, project: project(chat.projectID)?.name, agentReason: action.interaction.reason))
            return try await runCoordinatorGeneration(targets) { target in
                if let decide = runtime.triageOverride { return try await decide(target, input) }
                guard let client = client(target.connection) else { return nil }
                let runner = AgentGenerationRunner(integration: client.integration)
                runtime.runners[action.id] = runner
                return try await runner.coordinatorAccessTriage(input: input, model: target.model, route: target.route,
                                                                environment: generationEnvironment(connection: target.connection, workspace: ".summary-workspace")).outcome
            }
        } catch {
            AppLog.lifecycle.warning("Access check in chat \(chat.id, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            throw ClientFailure(L10n.text("проверка не удалась.", "the check failed."))
        }
    }

    // MARK: Results

    private func escalateAccess(_ action: PendingAction, _ reason: String) { escalateAccess(action, .init(decision: .escalate, reason: reason)) }

    /// Leaves the request to the user, with the reason on its card.
    private func escalateAccess(_ action: PendingAction, _ outcome: CoordinatorAccessTriage.Outcome) {
        let live = coordinatorAccess.activeLiveTriage[action.id] != nil
        coordinatorAccess.stop(action.id)
        guard pending.contains(where: { $0.id == action.id }) else { return }
        coordinatorAccess.banners[action.id] = CoordinatorAccessBanner(outcome)
        recordAccessDecision(action, .asked, reason: live ? "coordinatorEscalated" : "coordinatorTrialEscalate")
        releaseNotification(action)
    }

    /// Sends one answer of the coordinator. Call `canAnswerAccess` right before it.
    func answerAccess(_ action: PendingAction, allow: Bool) async -> String? {
        let runtime = coordinatorAccess, id = action.id
        runtime.answering.insert(id)
        // From here on neither the deadline nor the switch may interrupt the delivery. The present task may be the triage itself.
        runtime.triageTasks[id] = nil
        runtime.heldNotificationTasks.removeValue(forKey: id)?.cancel()
        defer {
            runtime.answering.remove(id)
            runtime.stop(id)
        }
        return await answer(action, result: allow ? .allowOnce : .deny)
    }

    /// Records the answer. After a failure it may still have arrived: it is not repeated, and the user gets the card.
    func finishAccessAnswer(_ action: PendingAction, allowed: Bool, mode: CoordinatorActionRecord.Mode, reason: String, failure: String?) {
        if failure != nil, pending.contains(where: { $0.id == action.id }) {
            coordinatorAccess.banners[action.id] = CoordinatorAccessBanner(kind: .escalated, reason: L10n.text(
                "ответ не подтверждён и не повторён.", "the answer is not confirmed and was not repeated."))
            releaseNotification(action)
        }
        recordAccessDecision(action, allowed ? .allowed : .denied, reason: allowed ? "coordinatorAllowOnce" : "coordinatorManualDeny",
                             stage: .responded, outcome: failure == nil ? nil : .unknown)
        guard mode == .autonomous, let chat = chat(action.threadID) else { return }
        logCoordinatorAction(id: UUID().uuidString, kind: .accessAllowOnce, mode: mode, outcome: failure == nil ? .done : .uncertain, chat: chat,
                             summary: action.interaction.approvalMetadata?.rawCommand ?? "", reason: reason)
    }

    private func recordAccessDecision(_ action: PendingAction, _ decision: AgentCapabilityRecord.Decision, reason: String,
                                      stage: AgentCapabilityRecord.Stage? = nil, outcome: AgentCapabilityRecord.Outcome? = nil) {
        guard let chat = chat(action.threadID), let project = project(chat.projectID) else { return }
        let connection = action.interaction.session.connection, metadata = action.interaction.approvalMetadata
        let record = AgentCapabilityRecord(tool: metadata?.toolName ?? "interaction", capability: metadata?.capability ?? .other, target: metadata?.rawCommand,
                                           decision: decision, turn: action.interaction.turn, requestID: action.interaction.auditRequestID ?? action.id,
                                           source: "coordinator", stage: stage, outcome: outcome, reason: reason)
        let row = CapabilityDecision(chatID: chat.id, runID: nil, projectID: project.id, roleID: chat.resolvedRole(in: project, catalog: roleCatalog).id,
                                     agent: profile(connection)?.engine.rawValue ?? connection.agent.rawValue, record: record, audit: false)
        Task { [capabilityLedger] in await capabilityLedger.record(row) }
    }

    // MARK: The user's answer

    /// The user answers now, so a running check has nothing left to decide. Returns the trial recommendation: the agent may
    /// report the request as resolved, which forgets it, before the answer is confirmed.
    func userAnswersAccess(_ action: PendingAction) -> CoordinatorAccessTriage.Outcome? {
        guard !coordinatorAccess.answering.contains(action.id) else { return nil }
        coordinatorAccess.stop(action.id)
        return coordinatorAccess.trialDecisions[action.id]
    }
    /// Compares a delivered answer of the user with the trial recommendation.
    func recordTrialAnswer(_ outcome: CoordinatorAccessTriage.Outcome?, _ response: AgentInteractionResponse) {
        guard let outcome else { return }
        let allowed: Bool
        switch response {
        case .allowOnce, .allowTurn, .allowChat: allowed = true
        case .deny: allowed = false
        default: return
        }
        var stats = state.coordinatorAccessTrialStats ?? .init()
        stats.record(outcome, userAllowed: allowed)
        state.coordinatorAccessTrialStats = stats
        persist()
    }
}
