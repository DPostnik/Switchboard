import AgentContract
import AppCore
import Foundation

/// Running diagnosis of incidents, one at a time. What must survive a restart is in the incident ledger and `SavedState.autonomyTriageBudget`.
@MainActor final class AutonomyTriageRuntime {
    fileprivate(set) var task: Task<Void, Never>?
    fileprivate var runner: AgentGenerationRunner?
    /// The next look at the waiting incidents: a limit frees up, or a provider may be back.
    fileprivate(set) var wake: (at: Date, task: Task<Void, Never>)?

    /// Without a provider that is connected and has quota, incidents wait this long.
    static let retryInterval: TimeInterval = 600
    /// Tests answer themselves.
    var generationOverride: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> AutonomyIncidentTriage.Outcome)?
}

/// Shadow diagnosis of the app's own incidents: an isolated model without tools names the likely cause, and Overview shows it.
/// It changes no file, runs no command and writes to no chat. A pending restart does not wait for it (`restartBlockers`).
@MainActor extension WorkspaceModel {
    // MARK: Settings

    func setAutonomyShadowEnabled(_ enabled: Bool) {
        setAutonomySelfHealingMode(enabled ? .shadow : .off)
    }

    func setAutonomySelfHealingMode(_ mode: AutonomySelfHealingMode) {
        guard mode != (state.autonomySelfHealingMode ?? .off) else { return }
        state.autonomySelfHealingMode = mode
        applyAutonomySelfHealingTransition(mode)
    }

    /// Saves the new mode and starts or stops what depends on it; the state already holds `mode`.
    func applyAutonomySelfHealingTransition(_ mode: AutonomySelfHealingMode) {
        persist()
        AppLog.lifecycle.notice("Self-healing mode \(mode.rawValue, privacy: .public)")
        if mode == .off {
            cancelAutonomyTriage()
            autonomyEngine.cancel()
        } else {
            reconcileAutonomyTriage()
            if mode == .live { autonomyEngine.reconcile() } else { autonomyEngine.cancel() }
        }
    }

    func resetAutonomyCircuitBreaker() {
        guard state.autonomyCircuitBreaker?.isOpen == true else { return }
        var breaker = state.autonomyCircuitBreaker ?? .init()
        breaker.reset()
        state.autonomyCircuitBreaker = breaker
        persist()
        AppLog.lifecycle.notice("Autonomy circuit breaker reset by user")
        autonomyIntake.resolveOverviewEvent(episodeKey: Self.breakerEpisodeKey)
        reconcileAutonomyTriage()
        autonomyEngine.reconcile()
        planQueue.reconcile()
        reconcileAutonomyBacklogGrooming()
        autonomyBacklogExecutor.reconcile()
    }

    /// Moves a provider one place up (`-1`) or down (`1`) in the order of autonomous work.
    func moveAutonomyProvider(_ agent: AgentID, by offset: Int) {
        var order = AutonomyQuotaRouter.order(state.autonomyProviderOrder)
        guard let index = order.firstIndex(of: agent), order.indices.contains(index + offset) else { return }
        order.swapAt(index, index + offset)
        state.autonomyProviderOrder = order.map(\.rawValue)
        persist()
    }

    // MARK: Schedule

    private var mayTriageIncidents: Bool {
        !shuttingDown && !restartRequested && state.isCoordinatorAutonomyEnabled && state.isAutonomyShadowEnabled
    }

    /// Starts the diagnosis of the most severe waiting incident. Safe to call at any event.
    func reconcileAutonomyTriage(now: Date = Date()) {
        resolveObsoleteRestartIncidents()
        let runtime = autonomyTriage
        guard mayTriageIncidents, runtime.task == nil else { return }
        let budget = state.autonomyTriageBudget ?? .init()
        let undiagnosed = autonomyIntake.incidents.filter { $0.state == .detected && $0.diagnosis == nil && !isRoutineFailure($0) && incidentEvidence($0) != nil }
        for incident in undiagnosed { offerToAssistant(incident) }
        let waiting = undiagnosed.filter { !assistantOwnsIncident($0) && !assistantEngine.isTaken(AssistantEpisodeKey.incident(incidentID: $0.id)) }
            .map { (incident: $0, at: budget.nextAllowed($0.fingerprint, now: now)) }
        guard let next = waiting.min(by: { left, right in
            guard left.at == right.at else { return left.at < right.at }
            guard left.incident.severity == right.incident.severity else { return left.incident.severity.mostSevere(right.incident.severity) == left.incident.severity }
            return left.incident.lastSeen > right.incident.lastSeen
        }) else { return }
        guard next.at <= now else { return wakeAutonomyTriage(at: next.at) }
        runtime.task = Task { [weak self] in
            guard let self else { return }
            let retryAt = await self.triageIncident(next.incident, now: now)
            // Whoever cancels this task also cleans up after it.
            guard !Task.isCancelled else { return }
            runtime.task = nil; runtime.runner = nil
            if let retryAt { self.wakeAutonomyTriage(at: retryAt) } else { self.reconcileAutonomyTriage() }
        }
    }

    /// An incident of the app itself belongs to the project that the app is built from.
    func assistantOwnsIncident(_ incident: AutonomyIncident) -> Bool { assistantOwnsProject(incident.projectID ?? autonomyBacklogExecutor.hostProject) }
    private func offerToAssistant(_ incident: AutonomyIncident) {
        guard let projectID = incident.projectID ?? autonomyBacklogExecutor.hostProject, assistantObservesProject(projectID) else { return }
        let subject = AutonomyBacklogRun.incidentItemKey(incident.id), isRecursive = autonomyEngine.isRecursive(incident)
        assistantEngine.offer(.init(
            episodeKey: AssistantEpisodeKey.incident(incidentID: incident.id), projectID: projectID, trigger: AutonomyDeploymentCoordinator.isSerious(incident) ? .urgentIncident : .healthSweep,
            occurredAt: coordinatorAutomation.clock(), title: "\(incident.kind.rawValue) (\(incident.code))", details: incident.detail, itemKey: subject,
            // A problem of a repair may be repaired once more, a problem of that one not.
            recovery: .init(subject: subject, attemptCount: 0, recursionDepth: isRecursive ? AssistantPolicy.maxRecursionDepth : 0, isSameFailureFingerprint: false,
                            isCodesignFailure: AssistantRecoveryPolicy.isCodesignFailure(code: incident.code, detail: incident.detail))))
    }

    /// A failed routine is told in Overview and costs no tokens (`tellRoutineFailure`).
    private func isRoutineFailure(_ incident: AutonomyIncident) -> Bool {
        incident.kind == .scheduledJobFailed || incident.kind == .turnFailed && incident.chatID.flatMap { chat($0) }.map { $0.scheduledJobID != nil && $0.userJoined != true } == true
    }

    private func wakeAutonomyTriage(at date: Date) {
        let runtime = autonomyTriage
        if let wake = runtime.wake, wake.at <= date { return }
        runtime.wake?.task.cancel()
        runtime.wake = (date, Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow) + 0.1)) } catch { return }
            runtime.wake = nil
            self?.reconcileAutonomyTriage()
        })
    }

    /// Stops at once; the incident waits again as if it had not been looked at.
    func cancelAutonomyTriage() {
        let runtime = autonomyTriage
        runtime.wake?.task.cancel(); runtime.wake = nil
        guard let task = runtime.task else { return }
        task.cancel(); runtime.task = nil
        if let runner = runtime.runner { Task { await runner.stop() } }
        runtime.runner = nil
        autonomyIntake.returnTriaging()
    }

    func stopAutonomyTriage() async {
        let runner = autonomyTriage.runner
        cancelAutonomyTriage()
        await runner?.stop()
        await autonomyIntake.settle()
    }

    // MARK: Diagnosis

    /// Nil when the project does not allow autonomy now, or the incident's attribution is unclear.
    private func incidentEvidence(_ incident: AutonomyIncident, files: [AutonomyCodeContext.File]? = nil) -> AutonomyIncidentTriage.Evidence? {
        .init(incident, project: incident.projectID.flatMap(project), chatTitle: incident.chatID.flatMap(chat)?.title, files: files)
    }

    /// Connected providers with enough quota, best first, each with the model it is asked for.
    func autonomyTargets(now: Date) async -> [TurnTriageTarget] {
        var candidates: [AutonomyQuotaRouter.Candidate] = []
        for connection in agentIDs {
            let status = agentState(connection)
            guard status.connected, status.authenticated, client(connection) != nil else { continue }
            let offered = modelCatalog(connection)?.runnable.map(\.id) ?? status.models.map(\.id)
            guard let model = AutonomyQuotaRouter.pin(AgentIntegrationFactory.incidentTriageModels(for: connection), offered: offered) else { continue }
            candidates.append(.init(connection: connection, model: model, quota: await freshCoordinatorQuota(connection, model: model, now: now)))
        }
        return AutonomyQuotaRouter.select(candidates, order: AutonomyQuotaRouter.order(state.autonomyProviderOrder))
            .map { TurnTriageTarget(connection: $0.connection, model: $0.model, route: .direct) }
    }

    /// Returns when to look again if nothing could be asked, or nil when this attempt is over.
    private func triageIncident(_ incident: AutonomyIncident, now: Date) async -> Date? {
        let targets = await autonomyTargets(now: now)
        guard !Task.isCancelled else { return nil }
        guard !targets.isEmpty else { return now.addingTimeInterval(AutonomyTriageRuntime.retryInterval) }
        guard await claimEpisodeForLegacy(AssistantEpisodeKey.incident(incidentID: incident.id)) else {
            return assistantEngine.isTaken(AssistantEpisodeKey.incident(incidentID: incident.id)) ? nil : now.addingTimeInterval(AutonomyTriageRuntime.retryInterval)
        }
        // Asking for the limits takes time; the switches or the project may have changed.
        guard !Task.isCancelled, mayTriageIncidents, let evidence = incidentEvidence(incident) else { return nil }
        var budget = state.autonomyTriageBudget ?? .init()
        guard budget.consume(incident.fingerprint, now: now) else { return nil }
        state.autonomyTriageBudget = budget
        persist()
        guard await autonomyIntake.beginTriage(incident.id), !Task.isCancelled else { return nil }

        var asked = targets[0]
        do {
            let outcome = try await diagnose(incident, evidence, targets: targets) { asked = $0 }
            await recordTriageRun(incident, asked, action: outcome.action.rawValue, .succeeded)
            guard !Task.isCancelled else { return nil }
            // A project that withdrew its consent meanwhile gets no diagnosis stored either.
            let diagnosis = incidentEvidence(incident) == nil ? nil
                : AutonomyDiagnosis(outcome: outcome, agent: asked.connection.agent.rawValue, model: asked.model, date: Date())
            await autonomyIntake.finishTriage(incident.id, diagnosis)
        } catch {
            await recordTriageRun(incident, asked, action: nil, Task.isCancelled ? .cancelled : .failed)
            guard !Task.isCancelled else { return nil }
            AutonomyDiagnostics.log.warning("Incident diagnosis failed: \(error.localizedDescription, privacy: .private)")
            await autonomyIntake.finishTriage(incident.id, nil)
        }
        return nil
    }

    /// One request, and one more with the named files when the first asks for them. The second goes to the same model or not at all.
    private func diagnose(_ incident: AutonomyIncident, _ evidence: AutonomyIncidentTriage.Evidence, targets: [TurnTriageTarget],
                          asked: (TurnTriageTarget) -> Void) async throws -> AutonomyIncidentTriage.Outcome {
        var used = targets[0]
        let first = try await requestDiagnosis(evidence, targets: targets) { used = $0; asked($0) }
        guard first.action == .needsCodeContext, evidence.codeContext == .available, let root = incident.projectID.flatMap(project)?.path else { return first }
        let paths = first.targetFiles
        let files = await Task.detached(priority: .utility) { AutonomyCodeContext.read(paths, root: root) }.value
        try Task.checkCancellation()
        guard files.contains(where: { $0.content != nil }), let more = incidentEvidence(incident, files: files),
              coordinatorQuota(used.connection, model: used.model, now: Date()) == .allowed else { return first }
        do { return try await requestDiagnosis(more, targets: [used]) { _ in } }
        catch {
            try Task.checkCancellation()
            return first
        }
    }

    private func requestDiagnosis(_ evidence: AutonomyIncidentTriage.Evidence, targets: [TurnTriageTarget],
                                  asked: (TurnTriageTarget) -> Void) async throws -> AutonomyIncidentTriage.Outcome {
        let input = try AutonomyIncidentTriage.encode(evidence), runtime = autonomyTriage
        return try await runCoordinatorGeneration(targets) { target in
            try Task.checkCancellation()
            asked(target)
            if let answer = runtime.generationOverride { return try await answer(target, input) }
            guard let client = client(target.connection) else { return nil }
            let runner = AgentGenerationRunner(integration: client.integration)
            runtime.runner = runner
            return try await runner.autonomyIncidentTriage(input: input, model: target.model, route: target.route,
                                                           environment: generationEnvironment(connection: target.connection, workspace: ".incident-triage-workspace")).outcome
        }
    }

    private func recordTriageRun(_ incident: AutonomyIncident, _ target: TurnTriageTarget, action: String?, _ outcome: AgentCapabilityRecord.Outcome) async {
        let record = AgentCapabilityRecord(tool: "autonomy_triage", capability: .other,
                                           target: [incident.code, target.model, action].compactMap(\.self).joined(separator: " "), decision: .allowed,
                                           requestID: incident.id.uuidString, source: "autonomy", stage: .completed, outcome: outcome, reason: "autonomyTriageRun")
        await capabilityLedger.record(CapabilityDecision(chatID: incident.chatID, runID: nil, projectID: incident.projectID, roleID: AgentRoleID.reader,
                                                         agent: profile(target.connection)?.engine.rawValue ?? target.connection.agent.rawValue, record: record, audit: false))
    }
}
