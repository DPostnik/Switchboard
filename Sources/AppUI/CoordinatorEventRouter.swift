import AgentContract
import AppCore
import AppTranscript
import Foundation

/// Running work of the coordinator's automation. What must survive a restart is in `SavedState` (`CoordinatorAutomation.swift`).
@MainActor final class CoordinatorAutomationRuntime {
    /// Changes at every switch of autonomy: work that waited stops, even when autonomy is on again.
    var session = UUID()
    /// One digest is written at a time.
    var digestTask: Task<Void, Never>?
    var digestRunner: AgentGenerationRunner?
    /// The next look at the outbox: a chat settles without its check, or a delayed digest is tried again.
    var wake: (at: Date, task: Task<Void, Never>)?
    /// Chats whose stuck turn is being stopped and continued.
    var recovering: Set<String> = []
    /// Those of them whose continuation is going out now.
    var continuing: Set<String> = []
    /// Stuck turns outside the external boundary; their chats are not planned again at every check.
    var unboundedTurns: Set<String> = []
    var limitsAskedAt: [AgentConnectionID: Date] = [:]
    /// The low windows of `AutonomyLedger.stickyLows`, with every change since the app started.
    var stickyLows: [AgentConnectionID: [CoordinatorStickyLow]] = [:]
    var isQuotaMemoryLoaded = false
    /// The latest write of `stickyLows`; each one waits for the one before it.
    var quotaMemoryWrite: Task<Void, Never>?
    /// Connections that connected since the app started: another connect is a reconnect.
    var connectedOnce: Set<AgentConnectionID> = []
    /// Cards outside a plan that the coordinator launches now. A plan step holds its slot as `.preparing` instead.
    var launchingCards: Set<String> = []
    /// `WorkspaceModel.wakeups`.
    fileprivate var wakeups: CoordinatorWakeupRouter?

    var groupCheckDelay: Duration = .seconds(5)
    /// Tests write the text themselves.
    var digestOverride: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> String)?
    /// Tests have no sandbox helper.
    var boundaryOverride: ((Chat) -> Bool)?
    /// The clock of quota waits and launch budgets, and a quota that replaces the real one (`AutonomyDebugOverrides`).
    var clock: () -> Date = { AutonomyDebugOverrides.now() }
    var quotaOverride: (AgentConnectionID, _ model: String?) -> CoordinatorQuotaFloor.Decision? = { connection, _ in AutonomyDebugOverrides.quota(connection.agent) }
    /// How long a decision waits for fresh limits. A later answer still arrives and wakes the plan queue.
    var limitsTimeout: Duration = .seconds(5)

    /// A digest delayed without a known reset time is tried again after this.
    static let retryInterval: TimeInterval = 1800
    static let limitsAskInterval: TimeInterval = 300
}

/// Work the app does for the coordinator without a message to it: digests of finished chat groups in Overview and one continuation
/// of a silent turn. It starts no turn of the coordinator, and all of it needs the user's autonomy switch.
@MainActor extension WorkspaceModel {
    /// Why a digest waits (`CoordinatorDigestRecord.deferReason`).
    private enum DigestDelay: String { case lowQuota, unknownLimits, budget, autonomyOff, noCoordinator, failed }

    /// Looks at failed chats of the coordinator.
    var wakeups: CoordinatorWakeupRouter {
        if let router = coordinatorAutomation.wakeups { return router }
        let router = CoordinatorWakeupRouter(model: self)
        coordinatorAutomation.wakeups = router
        return router
    }

    // MARK: Switch

    func setCoordinatorAutonomyEnabled(_ enabled: Bool) {
        guard enabled != state.isCoordinatorAutonomyEnabled else { return }
        state.coordinatorAutonomyEnabled = enabled
        applyCoordinatorAutonomyTransition(enabled: enabled)
    }

    /// Saves the new state of the switch and starts or stops what depends on it; the state already holds `enabled`.
    func applyCoordinatorAutonomyTransition(enabled: Bool) {
        let runtime = coordinatorAutomation
        runtime.session = UUID()
        cancelCoordinatorAccessTriage()
        persist()
        AppLog.lifecycle.notice("Coordinator autonomy \(enabled ? "on" : "off", privacy: .public)")
        if enabled { wakeups.resume(); wakeups.reconcileIdleTakeovers(); reconcileCoordinatorDigests(); reconcileAutonomyTriage(); autonomyEngine.reconcile(); planQueue.reconcile(); reconcileAutonomyBacklogGrooming(); autonomyBacklogExecutor.reconcile(); return }
        wakeups.cancel()
        autonomyEngine.cancel()
        autonomyBacklogExecutor.cancel()
        cancelAutonomyTriage()
        cancelAutonomyBacklogGrooming()
        planQueue.cancelEnrichment()
        pauseCoordinatorManagedPlans()
        cancelCoordinatorDigestWork()
        updateDigestOutbox { outbox in
            for record in outbox.records where record.state == .synthesizing {
                _ = outbox.markDeferred(record.groupID, reason: DigestDelay.autonomyOff.rawValue, now: Date())
            }
        }
        // A continuation that has not reached the agent is stopped as soon as the agent names its turn.
        for id in runtime.continuing { Task { await interruptThread(id, pauseOwner: .coordinator) } }
    }

    /// The rollback switch of `CoordinatorWakeupRouter`. Off: no wakeup starts, a triage under way stops, and an action under way ends by itself.
    func setCoordinatorWakeupEnabled(_ enabled: Bool) {
        guard enabled != state.isCoordinatorWakeupEnabled else { return }
        state.coordinatorWakeupEnabled = enabled
        persist()
        AppLog.lifecycle.notice("Coordinator wakeups \(enabled ? "on" : "off", privacy: .public)")
        if enabled { wakeups.resume(); planQueue.reconcile() } else { wakeups.cancel() }
    }
    /// Holds from the next wakeup.
    func setCoordinatorWakeupModel(_ model: String) {
        guard model != state.resolvedCoordinatorWakeupModel else { return }
        state.coordinatorWakeupModel = model == CoordinatorWakeupTriage.defaultModel ? nil : model
        persist()
    }

    /// Rollback switch for auto-ready `light` backlog items. Turning on sets `autoReadyLightEnabledAt` so older groomed items never stampede.
    func setBacklogAutoReadyLightEnabled(_ enabled: Bool) {
        guard enabled != state.isBacklogAutoReadyLightEnabled else { return }
        state.backlogAutoReadyLightEnabled = enabled
        if enabled { state.autoReadyLightEnabledAt = coordinatorAutomation.clock() }
        persist()
        AppLog.lifecycle.notice("Backlog auto-ready light \(enabled ? "on" : "off", privacy: .public)")
        reconcileAutonomyBacklogGrooming()
        autonomyBacklogExecutor.reconcile()
    }

    /// Rollback switch for 5-minute idle chat takeover. Turning on sets `idleTakeoverEnabledAt` so older waiting turns never stampede.
    func setIdleChatTakeoverEnabled(_ enabled: Bool) {
        guard enabled != state.isIdleChatTakeoverEnabled else { return }
        state.idleChatTakeoverEnabled = enabled
        if enabled { state.idleTakeoverEnabledAt = coordinatorAutomation.clock() }
        persist()
        AppLog.lifecycle.notice("Idle chat takeover \(enabled ? "on" : "off", privacy: .public)")
        if enabled { wakeups.reconcileIdleTakeovers() } else { wakeups.cancelIdleTakeovers() }
    }

    func setIdleChatTakeoverScope(_ scope: CoordinatorDeliveryGuard.Scope) {
        guard scope != state.resolvedIdleChatTakeoverScope else { return }
        state.idleChatTakeoverScope = scope == .coordinatorAndPlans ? nil : scope
        persist()
        AppLog.lifecycle.notice("Idle chat takeover scope set to \(scope.rawValue, privacy: .public)")
        wakeups.reconcileIdleTakeovers()
    }

    /// The switch of `AssistantEngine`. `off` is the kill switch: every episode ends, and what the assistant decided and nobody published yet
    /// goes back to the user. It may be repeated. `reason` is a stable code for the log.
    func setAssistantMode(_ mode: AssistantMode, reason: String? = nil, now: Date = Date()) async {
        let old = state.resolvedAssistantMode
        guard mode != old || mode == .off else { return }
        state.assistantMode = mode
        if mode != .off {
            if mode == .shadow { state.assistantShadowStartedAt = now; state.assistantShadowExtended = false } else { state.assistantLiveEnabledAt = now }
            if state.resolvedAssistantEnabledProjects.isEmpty, let host = autonomyBacklogExecutor.hostProject { state.assistantEnabledProjects = [host] }
        }
        persist()
        AppLog.lifecycle.notice("Assistant \(mode.rawValue, privacy: .public), reason: \(reason ?? "user", privacy: .public)")
        assistantEngine.resetHealth()
        if mode != .live {
            autonomyIntake.resolveOverviewEvents(episodeKeys: [AssistantEpisodeKey.degradedCard, AssistantEpisodeKey.rampLiftCard])
        }
        if mode == .off {
            let uncertain = await assistantEngine.endEverything()
            let withdrawn = await autonomyBacklogExecutor.withdrawUnpublishedAssistantReversibleRuns()
            if withdrawn + uncertain > 0 { await assistantEngine.tellKillSwitch(withdrawn: withdrawn, uncertain: uncertain, now: now) }
        } else if old == .off { await assistantEngine.noteReenabled(now: now) } else { assistantEngine.reconcile() }
        if old == .live, mode != .live { resumeLegacyProtectors() }
        autonomyBacklogExecutor.reconcile()
        publishCoordinatorState()
        mobileRemote.requestPublication(immediate: true)
    }

    /// Whether the assistant works in the project. Taking a project away is the kill switch for this project alone: its episodes end, and what
    /// the assistant decided there and nobody published yet goes back to the user.
    func setAssistantProjectEnabled(projectID: UUID, enabled: Bool) async {
        var projects = state.resolvedAssistantEnabledProjects
        guard projects.contains(projectID) != enabled, !enabled || project(projectID).map({ !$0.isRemoved }) == true else { return }
        if enabled { projects.insert(projectID) } else { projects.remove(projectID) }
        state.assistantEnabledProjects = projects
        persist()
        AppLog.lifecycle.notice("Assistant \(enabled ? "on" : "off", privacy: .public) in project \(projectID.uuidString, privacy: .public)")
        if enabled { assistantEngine.reconcile() } else {
            await assistantEngine.disableProject(projectID)
            _ = await autonomyBacklogExecutor.withdrawUnpublishedAssistantReversibleRuns(projectID: projectID)
            resumeLegacyProtectors()
        }
        autonomyBacklogExecutor.reconcile()
        publishCoordinatorState()
        overviewChanges.send()
        mobileRemote.requestPublication(immediate: true)
    }
    /// Holds from the next step of every run. Finished branches of a project that becomes a client's one wait for the user.
    func setProjectDeliveryBoundary(projectID: UUID, boundary: ProjectDeliveryBoundary) async {
        guard let index = state.projects.firstIndex(where: { $0.id == projectID && !$0.isRemoved }), state.projects[index].resolvedDeliveryBoundary != boundary else { return }
        state.projects[index].deliveryBoundary = boundary
        persist()
        AppLog.lifecycle.notice("Project delivery boundary \(boundary.rawValue, privacy: .public)")
        await autonomyBacklogExecutor.downgradeClientProjectRuns(projectID)
        autonomyBacklogExecutor.projectModeChanged(projectID)
        overviewChanges.send()
        mobileRemote.requestPublication(immediate: true)
    }

    /// The live and healthy assistant works on the project, so the older routers leave its episodes alone.
    func assistantOwnsProject(_ projectID: UUID?) -> Bool { assistantEngine.ownsProject(projectID) }
    /// The assistant gets the episodes of the project, in the shadow mode beside the older routers.
    func assistantObservesProject(_ projectID: UUID?) -> Bool { assistantEngine.observesProject(projectID) }
    /// The older routers look again at what the assistant left. Each one keeps its own switches.
    func resumeLegacyProtectors() {
        reconcileAutonomyTriage(); autonomyEngine.reconcile()
        wakeups.resume(); wakeups.reconcileIdleTakeovers()
        reconcileAutonomyBacklogGrooming(); reconcileCoordinatorDigests()
    }
    /// True when an older router may work on the episode (`AssistantEpisodeKey`): it is free and now taken, or an older router has it already.
    /// False also when the ledger cannot tell.
    func claimEpisodeForLegacy(_ key: String) async -> Bool {
        guard !assistantEngine.isHeld(key) else { return false }
        let now = coordinatorAutomation.clock()
        let owner = await autonomyIntake.commit { ledger -> AutonomyEpisodeOwner? in
            try await ledger.claimSharedEpisode(key, owner: .legacy, now: now) ? .legacy : try await ledger.sharedEpisodeOwner(key)
        } ?? nil
        if owner == .assistant { assistantEngine.noteHeld(key) }
        return owner == .legacy
    }
    /// The user's one click after the clean days. False when there is nothing to raise.
    @discardableResult func raiseAssistantRamp(now: Date? = nil) -> Bool {
        guard state.resolvedAssistantMode == .live, !state.isAssistantRampRaised else { return false }
        state.assistantRampRaised = true
        persist()
        AppLog.lifecycle.notice("Assistant limits raised at \((now ?? self.coordinatorAutomation.clock()).ISO8601Format(), privacy: .public)")
        assistantEngine.noteRampLiftSettled()
        // What waits for the old limits may go on.
        assistantEngine.reconcile()
        overviewChanges.send()
        mobileRemote.requestPublication(immediate: true)
        return true
    }

    /// Three more days of the shadow period, once; false when that is not possible.
    @discardableResult func extendAssistantShadowWindow(now: Date = Date()) -> Bool {
        guard state.resolvedAssistantMode == .shadow, !state.isAssistantShadowExtended, let startedAt = state.assistantShadowStartedAt,
              !AssistantPolicy.isShadowExpired(startedAt: startedAt, extended: false, now: now) else { return false }
        state.assistantShadowExtended = true
        persist()
        mobileRemote.requestPublication(immediate: true)
        return true
    }

    func setChatIdleTakeoverOptOut(_ chatID: String, disabled: Bool) {
        guard let index = chatIndex(chatID), !state.chats[index].isCoordinator, !state.chats[index].isWakeupAudit, !state.chats[index].isScheduledRecord else { return }
        guard state.chats[index].disableIdleTakeover != disabled else { return }
        state.chats[index].disableIdleTakeover = disabled
        persist()
        mobileRemote.requestPublication(immediate: true)
    }

    func toggleChatIdleTakeoverOptOut(_ chatID: String) {
        guard let chat = chat(chatID) else { return }
        setChatIdleTakeoverOptOut(chatID, disabled: !chat.disableIdleTakeover)
    }

    func setCoordinatorLaunchMandateEnabled(_ enabled: Bool) {
        guard enabled != state.isCoordinatorLaunchMandateEnabled else { return }
        state.coordinatorLaunchMandateEnabled = enabled
        persist()
        AppLog.lifecycle.notice("Coordinator launch mandate \(enabled ? "on" : "off", privacy: .public)")
        // A plan paused by the switch goes back to the queue only when it is resumed.
        if enabled { planQueue.reconcile() } else { pauseCoordinatorManagedPlans() }
        autonomyBacklogExecutor.reconcile()
    }

    private func cancelCoordinatorDigestWork() {
        let runtime = coordinatorAutomation
        runtime.digestTask?.cancel(); runtime.digestTask = nil
        runtime.wake?.task.cancel(); runtime.wake = nil
        if let runner = runtime.digestRunner { Task { await runner.stop() } }
        runtime.digestRunner = nil
    }

    func stopCoordinatorAutomation() async {
        let runner = coordinatorAutomation.digestRunner
        coordinatorAutomation.session = UUID()
        cancelCoordinatorDigestWork()
        wakeups.cancel()
        await assistantEngine.stop()
        await runner?.stop()
        await stopCoordinatorAccessTriage()
        await autonomyEngine.stop()
        await batchReleases.stop()
        await autonomyBacklogExecutor.stop()
        planQueue.stop()
        await stopAutonomyTriage()
        await stopAutonomyBacklogGrooming()
        backlogStore.stop()
    }

    /// Why autonomy does less than usual now; nil while it is off or nothing holds it.
    var coordinatorAutonomyPause: String? { coordinatorAutonomyPause(language: L10n.language) }
    func coordinatorAutonomyPause(language: AppLanguage) -> String? {
        guard state.isCoordinatorAutonomyEnabled else { return nil }
        let now = Date(), budget = state.coordinatorWakeupBudget ?? .init()
        var reasons: [String] = []
        let quotas = coordinator.chat.map { turnTriageTargets(for: $0).map { coordinatorQuota($0.connection, model: $0.model, now: now) } } ?? []
        let waiting = Set(CoordinatorDigestOutbox(state.coordinatorDigestOutbox).pendingForReconcile().compactMap(\.deferReason))
        if !quotas.isEmpty, quotas.allSatisfy({ if case .low = $0 { true } else { false } }) {
            reasons.append(L10n.text("мало квоты", "low quota", language: language))
        } else if waiting.contains(DigestDelay.unknownLimits.rawValue), !quotas.contains(.allowed) {
            reasons.append(L10n.text("лимиты неизвестны", "limits unknown", language: language))
        }
        if !budget.allows(.digests, now: now) { reasons.append(L10n.text("исчерпан бюджет сводок", "digest budget spent", language: language)) }
        if !budget.allows(.stallRecovery, now: now) { reasons.append(L10n.text("исчерпан бюджет восстановлений", "recovery budget spent", language: language)) }
        if state.resolvedCoordinatorAccessMode != .off, !budget.allows(.accessTriage, now: now) {
            reasons.append(L10n.text("исчерпан бюджет проверок доступа", "access check budget spent", language: language))
        }
        if state.isIdleChatTakeoverEnabled, !budget.allows(.idleTakeover, now: now) {
            reasons.append(L10n.text("исчерпан бюджет авто-ответов", "idle auto-reply budget spent", language: language))
        }
        if state.isCoordinatorLaunchMandateEnabled, !budget.allows(.taskLaunch, now: now) {
            reasons.append(L10n.text("исчерпан бюджет запусков", "launch budget spent", language: language))
        }
        if state.isCoordinatorLaunchMandateEnabled, state.autonomyQueueBudget?.allows(now: now) == false {
            reasons.append(L10n.text("исчерпан бюджет автозапуска планов", "plan auto-advance budget spent", language: language))
        }
        if state.autonomyGroomingBudget?.allows(now: now) == false, state.projects.contains(where: { !$0.isRemoved && $0.resolvedAutonomyMode != .off }) {
            reasons.append(L10n.text("исчерпан бюджет разбора бэклога", "backlog grooming budget spent", language: language))
        }
        if let breaker = state.autonomyCircuitBreaker, breaker.isOpen {
            reasons.append(breaker.isCorrupt ? L10n.text("состояние предохранителя автономии повреждено", "autonomy circuit breaker state damaged", language: language)
                : L10n.text("сработал предохранитель автономии", "autonomy circuit breaker open", language: language))
        }
        return reasons.isEmpty ? nil : L10n.text("Пауза: ", "Paused: ", language: language) + reasons.joined(separator: ", ")
    }

    // MARK: Saved state

    private func updateDigestOutbox(_ change: (inout CoordinatorDigestOutbox) -> Void) {
        var outbox = CoordinatorDigestOutbox(state.coordinatorDigestOutbox)
        change(&outbox)
        guard outbox.records != state.coordinatorDigestOutbox ?? [] else { return }
        state.coordinatorDigestOutbox = outbox.records
        persist()
    }
    func updateAntiLoop(_ change: (inout CoordinatorAntiLoopState) -> Void) {
        var loop = state.coordinatorAntiLoop ?? .init()
        change(&loop)
        guard loop != state.coordinatorAntiLoop ?? .init() else { return }
        state.coordinatorAntiLoop = loop
        persist()
    }
    /// Takes one use, or returns false.
    func consumeCoordinatorBudget(_ bucket: CoordinatorWakeupBudget.Bucket, now: Date) -> Bool {
        var budget = state.coordinatorWakeupBudget ?? .init()
        guard budget.consume(bucket, now: now) else { return false }
        state.coordinatorWakeupBudget = budget
        persist()
        return true
    }
    /// The same for a launch that no model asked for (`AutonomyQueueBudget`).
    func consumeAutonomyQueueBudget(now: Date) -> Bool {
        var budget = state.autonomyQueueBudget ?? .init()
        guard budget.consume(now: now) else { return false }
        let tellsLimit = budget.takeDailyLimitNotice(now: now)
        state.autonomyQueueBudget = budget
        persist()
        if tellsLimit { planQueue.tellDailyLimit() }
        return true
    }
    func noteCoordinatorUserTurn(_ chatID: String) {
        updateAntiLoop { $0.recordUserTurn(chatID: chatID) }
        wakeups.resolveEvents(ofChat: chatID)
    }
    func markCoordinatorDigestsSent(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        updateDigestOutbox { $0.markContextSent(ids, now: Date()) }
    }
    /// Digests that older builds put into the chat; none in an ordinary one. New ones go to Overview. A failed read hides them until the next load.
    func coordinatorDigests(_ chat: Chat) async -> [AnchoredCoordinatorDigest] {
        guard chat.isCoordinator else { return [] }
        do { return try await store.coordinatorDigests(for: chat.id) }
        catch {
            AppLog.lifecycle.error("Digests of coordinator \(chat.id, privacy: .public) are unreadable: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }

    // MARK: Quota

    func coordinatorQuota(_ connection: AgentConnectionID, model: String?, now: Date) -> CoordinatorQuotaFloor.Decision {
        if let forced = coordinatorAutomation.quotaOverride(connection, model) { return forced }
        guard let provider = profile(connection).flatMap({ AgentIntegrationFactory.quotaProvider($0.engine) }) else { return .unknown }
        return CoordinatorQuotaFloor.evaluate(agentState(connection).limits, provider: provider, model: quotaModel(connection, model), now: now,
                                              stickyLows: coordinatorAutomation.stickyLows[connection] ?? [])
    }
    private func quotaModel(_ connection: AgentConnectionID, _ model: String?) -> String? { modelCatalog(connection)?.resolveModel(model) ?? model }
    /// Reads missing or old limits once before the decision.
    func freshCoordinatorQuota(_ connection: AgentConnectionID, model: String?, now: Date) async -> CoordinatorQuotaFloor.Decision {
        await loadQuotaMemory()
        let known = coordinatorQuota(connection, model: model, now: now)
        guard known == .unknown,
              now.timeIntervalSince(coordinatorAutomation.limitsAskedAt[connection] ?? .distantPast) >= CoordinatorAutomationRuntime.limitsAskInterval else { return known }
        coordinatorAutomation.limitsAskedAt[connection] = now
        let answer = FirstAnswer(), timeout = coordinatorAutomation.limitsTimeout
        await withCheckedContinuation { continuation in
            answer.continuation = continuation
            Task { await refreshLimits(connection, quiet: true); answer.finish() }
            Task { try? await Task.sleep(for: timeout); answer.finish() }
        }
        return coordinatorQuota(connection, model: model, now: coordinatorAutomation.clock())
    }
    /// The quota of the targets of one turn check, read once.
    struct CoordinatorQuotaSnapshot {
        var decisions: [TurnTriageTarget: CoordinatorQuotaFloor.Decision] = [:]
        func isLow(_ target: TurnTriageTarget) -> Bool {
            if case .low = decisions[target] { true } else { false }
        }
    }
    /// Asks each account for its limits at most once; its other models are decided by the same limits.
    func coordinatorQuotaSnapshot(_ targets: [TurnTriageTarget]) async -> CoordinatorQuotaSnapshot {
        let now = coordinatorAutomation.clock()
        var snapshot = CoordinatorQuotaSnapshot(), asked: Set<AgentConnectionID> = []
        for target in targets {
            snapshot.decisions[target] = asked.insert(target.connection).inserted
                ? await freshCoordinatorQuota(target.connection, model: target.model, now: now)
                : coordinatorQuota(target.connection, model: target.model, now: now)
        }
        return snapshot
    }
    /// Resumes once, for the limits or the timeout. The provider's request cannot be cancelled, so a task group would wait for it.
    @MainActor final class FirstAnswer {
        var continuation: CheckedContinuation<Void, Never>?
        private(set) var timedOut = false
        func finish(timedOut: Bool = false) {
            guard let waiting = continuation else { return }
            continuation = nil
            self.timedOut = timedOut
            waiting.resume()
        }
    }

    /// Fresh limits arrived: remembers the low windows, and ends the count of launches with unknown limits.
    func noteCoordinatorLimits(_ limits: AccountLimits, for connection: AgentConnectionID) {
        let runtime = coordinatorAutomation, now = runtime.clock()
        saveQuotaMemory(connection, CoordinatorStickyLow.updated(runtime.stickyLows[connection] ?? [], with: limits, now: now))
        guard let provider = profile(connection).flatMap({ AgentIntegrationFactory.quotaProvider($0.engine) }) else { return }
        Task { [ledger = autonomyIntake.ledger] in
            do {
                try await ledger.endUnknownQuota(connection) { CoordinatorQuotaFloor.evaluate(limits, provider: provider, model: $0, now: now) != .unknown }
            } catch { AppLog.lifecycle.error("Launches with unknown limits were not reset: \(error.localizedDescription, privacy: .public)") }
        }
    }
    /// Another account may answer now: nothing known about the old one counts.
    func forgetCoordinatorQuota(_ connection: AgentConnectionID) {
        coordinatorAutomation.limitsAskedAt[connection] = nil
        saveQuotaMemory(connection, [])
        Task { [ledger = autonomyIntake.ledger] in
            do { try await ledger.endUnknownQuota(connection) } catch {
                AppLog.lifecycle.error("Launches with unknown limits were not reset: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
    private func saveQuotaMemory(_ connection: AgentConnectionID, _ lows: [CoordinatorStickyLow]) {
        let runtime = coordinatorAutomation, previous = runtime.quotaMemoryWrite, forgets = lows.isEmpty && agentState(connection).limits == nil && !runtime.isQuotaMemoryLoaded
        guard !runtime.isQuotaMemoryLoaded || runtime.stickyLows[connection] ?? [] != lows else { return }
        runtime.stickyLows[connection] = lows
        publishAccountLimitsSnapshot()
        runtime.quotaMemoryWrite = Task {
            await previous?.value
            await loadQuotaMemory()
            // The stored windows came back with the load.
            if forgets, agentState(connection).limits == nil { runtime.stickyLows[connection] = []; publishAccountLimitsSnapshot() }
            do { try await autonomyIntake.ledger.saveStickyLows(runtime.stickyLows[connection] ?? [], for: connection) } catch {
                AppLog.lifecycle.error("Low limits were not stored: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
    /// Reads once what was low before the app started. The limits known by then count over it.
    func loadQuotaMemory() async {
        let runtime = coordinatorAutomation
        guard !runtime.isQuotaMemoryLoaded else { return }
        do {
            let stored = try await autonomyIntake.ledger.stickyLows()
            guard !runtime.isQuotaMemoryLoaded else { return }
            runtime.isQuotaMemoryLoaded = true
            defer { publishAccountLimitsSnapshot() }
            let now = runtime.clock()
            for (connection, lows) in stored {
                runtime.stickyLows[connection] = agentState(connection).limits.map { CoordinatorStickyLow.updated(lows, with: $0, now: now) } ?? lows.filter { $0.isActive(now: now) }
            }
        } catch { AppLog.lifecycle.error("Low limits are unreadable: \(error.localizedDescription, privacy: .public)") }
    }

    /// Takes one launch without the user from an account with unknown limits; false when none is left or the ledger failed.
    func consumeUnknownQuotaLaunch(_ connection: AgentConnectionID, model: String?) async -> Bool {
        (try? await autonomyIntake.ledger.consumeUnknownQuotaLaunch(connection, model: quotaModel(connection, model) ?? "", at: coordinatorAutomation.clock())) == true
    }
    /// Whether work without the user may still start on an account with unknown limits.
    func allowsUnattendedUnknownQuota(_ connection: AgentConnectionID) async -> Bool {
        guard state.isUnattendedUnknownQuotaAllowed, let launches = try? await autonomyIntake.ledger.unknownQuotaLaunches() else { return false }
        return launches[connection, default: 0] < AutonomyUnknownQuotaPolicy.maximumLaunches
    }
    func setUnknownQuotaAllowUnattended(_ allowed: Bool) {
        guard allowed != state.isUnattendedUnknownQuotaAllowed else { return }
        state.unknownQuotaAllowUnattended = allowed
        persist()
        planQueue.reconcile(); autonomyBacklogExecutor.reconcile()
    }

    // MARK: Groups

    func coordinatorGroupActivity() -> CoordinatorGroupResolver.Activity {
        let running = runs.filter { $0.value.running || $0.value.sending }.map(\.key)
        let queued = queuedMessages.map(\.threadID).filter { !isQueuePaused(threadID: $0) }
        let limited = state.chats.filter { $0.limitResume?.isArmed == true }.map(\.id)
        return .init(busy: chatStateBackground.union(running).union(queued).union(limited).union(restartWaitingChatIDs).union(coordinatorAutomation.recovering),
                     // `chatHasBlockingCard` for every chat at once.
                     blocked: Set(pending.map(\.threadID)).union(settingsProposalsByChat.keys).union(browserAssist.items.compactMap(\.chatID)))
    }
    private func coordinatorGroups(_ activity: CoordinatorGroupResolver.Activity, now: Date) -> [CoordinatorGroup] {
        CoordinatorGroupResolver.groups(state: state, plans: handoffPlans, proposals: handoffProposals, activity: activity, now: now)
    }
    /// Every other chat of the group has settled, so the group waits only for this chat's check.
    func isLastOfCoordinatorGroup(_ chatID: String, now: Date = Date()) -> Bool {
        guard state.isCoordinatorAutonomyEnabled, let chat = chat(chatID), chat.coordinatorWaveID != nil || chat.handoffPlanRef != nil else { return false }
        let activity = coordinatorGroupActivity()
        guard let group = coordinatorGroups(activity, now: now).first(where: { $0.chatIDs.contains(chatID) }),
              group.kind == .plan || group.chatIDs.count >= CoordinatorGroupResolver.minimumWaveChats else { return false }
        return group.chatIDs.allSatisfy { id in
            id == chatID || self.chat(id).map { CoordinatorGroupResolver.isSettled($0, activity: activity, now: now) } != false
        }
    }

    // MARK: Digests

    /// Records finished groups and starts the oldest waiting digest. Safe to call at any event.
    func reconcileCoordinatorDigests(now: Date = Date()) {
        // Before the cards are loaded an open one would not hold its wave.
        guard !shuttingDown, handoffProposalsLoaded, handoffPlansLoaded else { return }
        let activity = coordinatorGroupActivity(), groups = coordinatorGroups(activity, now: now)
        updateDigestOutbox { outbox in
            outbox.upsertPending(groups, now: now)
            for record in outbox.pendingForReconcile() where isAbandoned(record) { _ = outbox.markCancelled(record.groupID, now: now) }
        }
        // Without a check a chat settles by time (`CoordinatorGroupResolver.turnCheckTimeout`), which is no event.
        let settling = groups.filter { !$0.isReady }.flatMap(\.chatIDs).compactMap(chat)
            .filter { !activity.busy.contains($0.id) && !activity.blocked.contains($0.id) && $0.currentTurnCheck == nil }
            .map { $0.updated.addingTimeInterval(CoordinatorGroupResolver.turnCheckTimeout) }.filter { $0 > now }
        if let next = settling.min() { wakeCoordinatorDigests(at: next) }

        let runtime = coordinatorAutomation
        guard state.isCoordinatorAutonomyEnabled, runtime.digestTask == nil, coordinator.chat != nil else { return }
        // The user may have continued a chat of a waiting group.
        let next = CoordinatorDigestOutbox(state.coordinatorDigestOutbox).pendingForReconcile()
            .first { record in groups.first { $0.id == record.groupID }?.isReady != false && !assistantEngine.isTaken(AssistantEpisodeKey.groupDigest(groupID: record.groupID)) }
        guard let next else { return }
        runtime.digestTask = Task { [weak self] in
            guard let self else { return }
            let retryAt = await self.deliverCoordinatorDigest(next.groupID)
            guard !Task.isCancelled else { return }
            runtime.digestTask = nil; runtime.digestRunner = nil
            if let retryAt { self.wakeCoordinatorDigests(at: retryAt) } else { self.reconcileCoordinatorDigests() }
        }
    }

    /// Nothing is left to tell about: the plan was cancelled or closed, or its chats were deleted.
    private func isAbandoned(_ record: CoordinatorDigestRecord) -> Bool {
        if record.kind == .plan, handoffPlanControl(for: String(record.groupID.dropFirst("plan:".count))).isWithdrawn { return true }
        return !record.chatIDs.contains(where: hasChat)
    }

    private func wakeCoordinatorDigests(at date: Date) {
        let runtime = coordinatorAutomation
        if let wake = runtime.wake, wake.at <= date { return }
        runtime.wake?.task.cancel()
        runtime.wake = (date, Task { [weak self] in
            do { try await Task.sleep(for: .seconds(max(0, date.timeIntervalSinceNow) + 0.1)) } catch { return }
            runtime.wake = nil
            self?.reconcileCoordinatorDigests()
        })
    }

    /// Writes and delivers one digest. Returns when to try again, or nil when the record is settled.
    private func deliverCoordinatorDigest(_ groupID: String) async -> Date? {
        let now = Date(), runtime = coordinatorAutomation, retry = now.addingTimeInterval(CoordinatorAutomationRuntime.retryInterval)
        func delay(_ reason: DigestDelay, until: Date? = nil) -> Date {
            updateDigestOutbox { _ = $0.markDeferred(groupID, reason: reason.rawValue, now: Date()) }
            return min(until ?? retry, retry)
        }
        guard let own = coordinator.chat else { return delay(.noCoordinator) }
        let episodeKey = AssistantEpisodeKey.groupDigest(groupID: groupID)
        if let waiting = CoordinatorDigestOutbox(state.coordinatorDigestOutbox).records.first(where: { $0.groupID == groupID }) {
            let chats = waiting.chatIDs.compactMap(chat), projects = Set(chats.map(\.projectID))
            if projects.count == 1, let projectID = projects.first, assistantObservesProject(projectID) {
                let results = (try? CoordinatorDigest.encode(title: waiting.title, chats: chats.map(coordinatorDigestResult))) ?? ""
                let episode = AssistantEngine.Episode(episodeKey: episodeKey, projectID: projectID, trigger: .childChatCompleted, occurredAt: coordinatorAutomation.clock(),
                                                      title: waiting.title, details: results)
                if assistantOwnsProject(projectID) {
                    await assistantEngine.enqueue(episode)
                    // The record stays until the assistant is done with it (`finishAssistantDigest`) or gives it back.
                    let isOpen = ((try? await autonomyIntake.ledger.openAssistantRuns()) ?? []).contains { $0.episodeKey == episodeKey }
                    if isOpen { assistantEngine.noteHeld(episodeKey); return nil }
                } else { assistantEngine.offer(episode) }
            }
        }
        guard await claimEpisodeForLegacy(episodeKey) else {
            // The assistant finished it, or the ledger cannot tell.
            guard assistantEngine.isTaken(episodeKey) else { return delay(.failed) }
            finishAssistantDigest(groupID)
            return nil
        }
        guard (state.coordinatorWakeupBudget ?? .init()).allows(.digests, now: now) else { return delay(.budget) }
        var targets: [TurnTriageTarget] = [], until: Date?, low = false
        for target in turnTriageTargets(for: own) {
            switch await freshCoordinatorQuota(target.connection, model: target.model, now: now) {
            case .allowed: targets.append(target)
            case .low(let reset): low = true; until = [until, reset].compactMap { $0 }.min()
            case .unknown: break
            }
        }
        guard !Task.isCancelled else { return nil }
        guard !targets.isEmpty else { return delay(low ? .lowQuota : .unknownLimits, until: until) }
        guard let record = CoordinatorDigestOutbox(state.coordinatorDigestOutbox).records.first(where: { $0.groupID == groupID }),
              consumeCoordinatorBudget(.digests, now: now) else { return delay(.budget) }
        updateDigestOutbox { _ = $0.markSynthesizing(groupID, now: now) }

        let text: String
        do { text = try await synthesizeCoordinatorDigest(record, targets: targets) }
        catch {
            guard !Task.isCancelled else { return nil }
            AppLog.lifecycle.warning("Digest \(groupID, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
            return delay(.failed)
        }
        // The conversation may have been replaced while the text was written: the digest goes to the current one.
        guard !Task.isCancelled else { return nil }
        guard let target = coordinator.chat else { return delay(.noCoordinator) }
        // Quiet by the user's decision (2026-12-25), and outside the coordinator's conversation (2026-12-27): a line in Overview.
        // It is stored first: a quit before the outbox is saved only renews the same line.
        let chats = record.chatIDs.compactMap(chat), hasFailure = chats.contains { $0.lastTurnFailed == true }
        let planID = record.kind == .plan ? String(groupID.dropFirst("plan:".count)) : nil
        let deliverables = handoffPlanDeliverables(forPlanID: planID)
        let primaryProjectPath = chats.first.flatMap { project($0.projectID)?.path }
        let deliverableLine = HandoffPlanDeliverables.summaryLine(for: deliverables, projectPath: primaryProjectPath)
        var deliveredText = deliverableLine.map { text + "\n" + $0 } ?? text
        if let planID, handoffPlanNeedsVideoGuide(forPlanID: planID) {
            deliveredText += "\n" + HandoffPlanCompletion.missingVideoGuideNote()
        }
        guard await autonomyIntake.recordOverviewEvent(.init(
            episodeKey: "digest:" + groupID, kind: .digest, tone: hasFailure ? .warning : .success,
            title: L10n.text("Готово: \(record.title)", "Finished: \(record.title)"), detail: deliveredText, projectID: chats.first?.projectID, chatID: chats.last?.id,
            planID: planID)) != nil else { return delay(.failed) }
        guard !Task.isCancelled else { return nil }
        if let planID {
            mutateHandoffPlanControl(for: planID) { $0.finalSummary = deliveredText }
        }
        // The coordinator's agent gets the text with the next message of the user (`CoordinatorDigestContext`).
        let digest = AnchoredCoordinatorDigest(groupID: groupID, text: deliveredText, deliveredAt: Date(), after: nil)
        updateDigestOutbox { _ = $0.markDelivered(groupID, digest: digest, coordinatorChatID: target.id, now: digest.deliveredAt) }
        await flushPersist()
        mobileRemote.requestPublication(immediate: true)
        AppLog.lifecycle.notice("Digest \(groupID, privacy: .public) is in Overview")
        return nil
    }

    /// The assistant's briefing stands for the digest.
    func finishAssistantDigest(_ groupID: String) { updateDigestOutbox { _ = $0.markCancelled(groupID, now: Date()) } }

    private func synthesizeCoordinatorDigest(_ record: CoordinatorDigestRecord, targets: [TurnTriageTarget]) async throws -> String {
        let input = try CoordinatorDigest.encode(title: record.title, chats: record.chatIDs.compactMap(chat).map(coordinatorDigestResult))
        return try await runCoordinatorGeneration(targets) { target in
            if let write = coordinatorAutomation.digestOverride { return try await write(target, input) }
            guard let client = client(target.connection) else { return nil }
            let runner = AgentGenerationRunner(integration: client.integration)
            coordinatorAutomation.digestRunner = runner
            return try await runner.coordinatorDigest(input: input, model: target.model, route: target.route,
                                                      environment: generationEnvironment(connection: target.connection, workspace: ".summary-workspace")).text
        }
    }
    /// For calls without tools. The next target is tried under the same rule as in `runTurnTriageTargets`. Nil means that a target has no agent.
    func runCoordinatorGeneration<Output>(_ targets: [TurnTriageTarget], attempt: (TurnTriageTarget) async throws -> Output?) async throws -> Output {
        var failure: any Error = ClientFailure(L10n.text("Агент недоступен", "Agent unavailable"))
        for target in targets {
            do { if let output = try await attempt(target) { return output } }
            catch {
                failure = error
                if Task.isCancelled { break }
                if (error as? AgentOperationFailure)?.allowsNextProvider == false { break }
            }
        }
        throw failure
    }

    func coordinatorDigestResult(_ chat: Chat) -> CoordinatorDigest.ChatResult {
        let failed = chat.lastTurnFailed == true, check = chat.currentTurnCheck
        return .init(title: chat.title, project: project(chat.projectID)?.name,
                     summary: check?.summary ?? chat.recap ?? (failed ? "The last turn failed." : "The turn has ended; no summary is available."),
                     waitsForUser: check?.waits == true || chatHasBlockingCard(chat.id) || queuePauseOwner(threadID: chat.id) == .coordinator, failed: failed)
    }

    // MARK: Stall recovery

    /// Stops a silent turn and continues it once with the app's fixed text. A turn inside a tool call and a runaway output
    /// stay with the user.
    func recoverStalledTurn(_ chatID: String, stall: TurnStallState, now: Date) {
        let runtime = coordinatorAutomation
        guard !runtime.recovering.contains(chatID), let seen = turnStallClock.turns[chatID]?.lastActivityAt,
              let chat = stallRecoveryTarget(chatID, stall: stall, seen: seen, now: now), let connection = chat.nativeSession?.connection else { return }
        let session = runtime.session, turnModel = dispatchModel(chat)
        runtime.recovering.insert(chatID)
        Task {
            defer { runtime.recovering.remove(chatID); reconcileCoordinatorDigests() }
            guard await freshCoordinatorQuota(connection, model: turnModel, now: now) == .allowed, runtime.session == session,
                  // Everything is checked again: reading the limits takes time, and the turn may have gone on.
                  let chat = stallRecoveryTarget(chatID, stall: stall, seen: seen, now: now) else { return }
            guard runsUnderExternalBoundary(chat) else {
                runtime.unboundedTurns.insert(CoordinatorAntiLoopState.stallTurnKey(chatID: chatID, turnID: stall.turnID))
                return
            }
            guard consumeCoordinatorBudget(.stallRecovery, now: now) else { return }
            await stopAndContinue(chat, stall: stall, session: session, now: now)
        }
    }

    /// The chat, when the coordinator may stop and continue its stuck turn now.
    private func stallRecoveryTarget(_ chatID: String, stall: TurnStallState, seen: Date, now: Date) -> Chat? {
        let key = CoordinatorAntiLoopState.stallTurnKey(chatID: chatID, turnID: stall.turnID)
        guard !shuttingDown, state.isCoordinatorAutonomyEnabled, [.silentThinking, .toolArgumentGeneration, .silentAfterTool].contains(stall.reason),
              let activity = turnStallClock.turns[chatID], activity.lastActivityAt == seen, !activity.hasOpenCalls,
              isTurnStalled(chatID: chatID, turnID: stall.turnID), !turnStallClock.retrying.contains(chatID),
              runs[chatID]?.stopRequested != true, runs[chatID]?.priorityMessageID == nil,
              let chat = chat(chatID), !chat.isArchived, !chat.isCoordinator, !chat.isWakeupAudit, !chat.isScheduledRecord, !chat.isUnattendedIntegrator, !isChangingChat(chatID), !chatHasBlockingCard(chatID),
              // The user's own pause must not end with the continuation.
              queuePauseOwner(threadID: chatID) != .user || !queuedMessages.contains(where: { $0.threadID == chatID }),
              !coordinatorAutomation.unboundedTurns.contains(key),
              (state.coordinatorAntiLoop ?? .init()).refusal(chatID: chatID, stallTurnKey: key, now: now) == nil,
              (state.coordinatorWakeupBudget ?? .init()).allows(.stallRecovery, now: now) else { return nil }
        let role = effectiveRole(for: chat)
        return role.id == AgentRoleID.fullOperator || role.profile.effective.isUnrestricted ? nil : chat
    }

    /// Planned as the adapters plan a launch. A chat that a worker started without the boundary for a passing reason, such as
    /// an expired sign-in, is not known here.
    func runsUnderExternalBoundary(_ chat: Chat) -> Bool {
        if let decide = coordinatorAutomation.boundaryOverride { return decide(chat) }
        guard var project = project(chat.projectID), let registration = chat.nativeSession.flatMap({ self.registration($0.connection) }) else { return false }
        let access = chat.permissions(in: accessProject(project, for: chat), catalog: roleCatalog, sharedRoots: sharedRoots)
        project.path = workingDirectory(forChat: chat.id) ?? project.path
        guard let kind = AgentIntegrationFactory.proposalBoundaryKind(registration.profile, home: registration.home, executable: registration.generationExecutable,
                                                                      resources: proposalBoundaryResources, permissions: { _ in access }) else { return false }
        return SettingsProposalBoundary.holds(project, kind: kind, helper: proposalBoundaryHelper())
    }

    private func stopAndContinue(_ chat: Chat, stall: TurnStallState, session: UUID, now: Date) async {
        let runtime = coordinatorAutomation, chatID = chat.id, action = UUID().uuidString
        updateAntiLoop {
            $0.prune(keeping: Set(state.chats.map(\.id)))
            $0.recordAction(chatID: chatID, stallTurnKey: CoordinatorAntiLoopState.stallTurnKey(chatID: chatID, turnID: stall.turnID), now: now)
        }
        AppLog.delivery.notice("Chat \(chatID, privacy: .public): the coordinator recovers stuck turn \(stall.turnID, privacy: .public)")
        func finish(_ kind: CoordinatorActionRecord.Kind, _ outcome: CoordinatorActionRecord.Outcome) {
            updateAntiLoop { $0.recordOutcome(chatID: chatID, failed: outcome != .done) }
            if outcome != .done {
                // The pause names the coordinator, so Overview lists the chat (`ChatState.Waiting.coordinatorPaused`).
                if queuePauseOwner(threadID: chatID) != .user { pauseQueue(chatID, owner: .coordinator) }
                refreshDockBadge()
            }
            logCoordinatorAction(id: action, kind: kind, mode: .autonomous, outcome: outcome, chat: chat,
                                 summary: kind == .continueChat ? Self.coordinatorContinueText : "",
                                 reason: L10n.text("Ход завис: ", "The turn was stuck: ") + stall.headline(now: now))
            // An uncertain outcome stays with the user: another message could repeat the first one.
            if outcome == .failed { Task { await wakeups.wake(.stallRecoveryFailed, chatID: chatID) } }
        }
        let end = await interruptThread(chatID, pauseOwner: .coordinator) ? await endOfTurn(stall.turnID, in: chatID) : nil
        guard let end else { return finish(.stop, .uncertain) }
        // The user, the switch or a new request may have changed the chat while the turn was ending.
        guard end.status == .cancelled, !end.hasError, !shuttingDown, runtime.session == session, let current = self.chat(chatID), !current.isArchived,
              let project = project(current.projectID), !isBusy(threadID: chatID), !isSending(threadID: chatID), !isChangingChat(chatID),
              !chatHasBlockingCard(chatID), queuePauseOwner(threadID: chatID) == .coordinator, chatConnected(chatID) else { return finish(.stop, .failed) }
        runtime.continuing.insert(chatID)
        let outcome = await deliver(text: Self.coordinatorContinueText, project: project, threadID: chatID, localID: "local-user:coordinator:" + action,
                                    selectedModel: dispatchModel(current), selectedEffort: dispatchEffort(current), afterInterrupt: true,
                                    origin: .coordinator, coordinatorActionID: action)
        runtime.continuing.remove(chatID)
        guard outcome == .accepted, runtime.session == session else { return finish(.continueChat, outcome == .rejected ? .failed : .uncertain) }
        if queuePauseOwner(threadID: chatID) == .coordinator {
            releaseQueue(chatID)
            scheduleQueue(threadID: chatID)
        }
        finish(.continueChat, .done)
    }
}
