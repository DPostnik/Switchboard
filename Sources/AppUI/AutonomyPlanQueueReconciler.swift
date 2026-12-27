import AgentContract
import AppCore
import AppTranscript
import Foundation

/// Starts queued plans after the plans before them, one plan at a time in a project, and resumes plans that wait for quota
/// or a free slot. It uses no tokens; only the optional second part of an alert asks a model.
///
/// The place in the queue and the claim of a launch are in `HandoffPlanControl`, so both survive a restart. A launch takes
/// its claim before the first wait, and everything is checked again after each wait.
@MainActor final class AutonomyPlanQueueReconciler {
    static let maximumQueuedPerProject = 10
    /// How long a plan may stand ready behind an ended predecessor.
    static let eligibleLimit: TimeInterval = 72 * 3600
    /// A wait for quota or a slot is told to the user after this long.
    nonisolated static let waitAlertDelay: TimeInterval = 45 * 60
    static let tool = "autonomy_plan_queue"

    private unowned let model: WorkspaceModel

    // Tests replace these.
    var settleDelay: Duration = .seconds(15)
    var safetyInterval: Duration = .seconds(60)
    /// Whether a commit or branch of the predecessor is in the project's `HEAD`; nil when git cannot tell.
    lazy var isMerged: (_ ref: String, _ projectPath: String) async -> Bool? = { [engine = model.worktrees] ref, path in
        await Task.detached(priority: .utility) { await engine.isAncestor(ref, of: "HEAD", in: path) }.value
    }
    var enrichmentOverride: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> String)?

    private var schedule: Task<Void, Never>?
    private var passTask: Task<Void, Never>?
    private(set) var isReady = false
    private(set) var isReconciling = false
    private var needsAnotherPass = false
    /// Alerts of this launch by plan, predecessor and reason, with the start of the trouble they told about.
    private var alerted: [String: Date] = [:]
    private var enrichment: Task<Void, Never>?
    private var runner: AgentGenerationRunner?

    init(model: WorkspaceModel) { self.model = model }

    // MARK: - Schedule

    /// Call after the boot recovery of the plans and the first connections.
    func start() {
        guard schedule == nil else { return }
        schedule = Task { [weak self] in
            while self?.isLoaded == false {
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            }
            guard let delay = self?.settleDelay else { return }
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.recoverClaims()
            guard !Task.isCancelled else { return }
            self?.isReady = true
            self?.reconcile()
            while let interval = self?.safetyInterval {
                do { try await Task.sleep(for: interval) } catch { return }
                self?.reconcile()
            }
        }
    }
    private var isLoaded: Bool { model.handoffPlansLoaded && model.handoffProposalsLoaded }

    /// Safe to call at any event. A call during a pass starts another one after it.
    func reconcile() {
        guard isReady, mayWork, hasWork else { return }
        needsAnotherPass = true
        guard !isReconciling else { return }
        isReconciling = true
        // The pass keeps the model alive; it is not cancelled, because a launch may be on its way.
        passTask = Task { [model] in
            let queue = model.planQueue
            while queue.needsAnotherPass {
                queue.needsAnotherPass = false
                await queue.pass()
            }
            queue.isReconciling = false
        }
    }
    /// The running pass and the alerts it started have ended.
    func settled() async {
        await passTask?.value
        await enrichment?.value
    }
    func cancelEnrichment() {
        enrichment?.cancel(); enrichment = nil
        if let runner { Task { await runner.stop() } }
        runner = nil
    }
    func stop() {
        isReady = false; needsAnotherPass = false
        schedule?.cancel(); schedule = nil
        cancelEnrichment()
    }

    private var controls: [String: HandoffPlanControl] { model.state.handoffPlanControls ?? [:] }
    private var hasWork: Bool { controls.values.contains { $0.queueState == .waiting || $0.pausedReason?.isAutoResumableByQueue == true } }
    private var mayWork: Bool {
        !model.shuttingDown && model.state.coordinatorMayLaunch && !model.restartRequested && model.restartWaitingChatIDs.isEmpty
            && model.state.autonomyCircuitBreaker?.isOpen != true && !model.autonomyDeployment.isDrainingForAutonomousRestart
    }

    // MARK: - Pass

    private func pass() async {
        guard isReady, mayWork else { return }
        await model.refreshHandoffProposalsAsync()
        await model.refreshHandoffPlansAsync()
        for planKey in queuedPlans() where mayWork { await checkPredecessor(planKey) }
        for planKey in waitingActivePlans() where mayWork { await resumeActive(planKey) }
        for planKey in queuedPlans() where mayWork { await launch(planKey) }
        guard mayWork else { return }
        for (planKey, control) in controls where control.isLongQueueWait(now: model.coordinatorAutomation.clock()) && !control.isWithdrawn && control.finishedAt == nil {
            await alert(planKey, control, reason: control.pausedReason ?? .queuedQuotaWait)
        }
    }

    /// Plans the queue may start by itself, in their order. A plan paused for any other reason keeps its place but waits for a person.
    private func queuedPlans() -> [String] {
        controls.filter { _, control in
            control.queueState == .waiting && control.queuedLaunchClaimID == nil && !control.isWithdrawn && control.finishedAt == nil
                && (control.pausedReason == .queuedWaiting || control.pausedReason?.isAutoResumableByQueue == true)
        }
        .sorted { ($0.value.queuedAt ?? .distantPast, $0.key) < ($1.value.queuedAt ?? .distantPast, $1.key) }.map(\.key)
    }
    /// Started plans whose next step waits for quota or a slot.
    private func waitingActivePlans() -> [String] {
        controls.filter { _, control in
            control.queueState == nil && control.autoAdvanceEnabled && !control.isWithdrawn && control.finishedAt == nil
                && control.pausedReason?.isAutoResumableByQueue == true
        }
        .sorted { ($0.value.transientWaitSince ?? .distantPast, $0.key) < ($1.value.transientWaitSince ?? .distantPast, $1.key) }.map(\.key)
    }

    private func load(_ planKey: String) -> HandoffPlan? {
        HandoffPlanStore.load(id: planKey, projects: model.state.projects, directory: model.handoffPlansDirectory)
    }
    private func approvedStep(_ step: HandoffPlanStep, _ control: HandoffPlanControl) -> HandoffPlanApprovedStep? {
        control.approvedSteps[step.id.lowercased()] ?? control.approvedSteps[step.id]
    }

    // MARK: - Predecessor

    enum Predecessor: Equatable { case working, ended, failed(String) }

    /// Work, a question or an open request holds the chat; a chat that waits for its limit goes on by itself.
    private func isWorking(_ chat: Chat) -> Bool {
        !model.isChatIdleForAutoAdvance(chat.id) || model.isSending(threadID: chat.id) || model.isCrossReviewActive(chatID: chat.id)
            || model.chatHasBlockingCard(chat.id) || chat.currentTurnCheck?.waits == true || chat.limitResume?.isArmed == true
    }
    func predecessor(id: String?, projectID: UUID?) -> Predecessor {
        guard let id, let projectID, let plan = load(id) else {
            return .failed(L10n.text("Предыдущий план не найден.", "The previous plan was not found."))
        }
        let control = model.handoffPlanControl(for: id)
        guard plan.steps.contains(where: { $0.targetProjectID == projectID }) else {
            return .failed(L10n.text("Предыдущий план больше не работает в этом проекте.", "The previous plan no longer works in this project."))
        }
        guard !control.isWithdrawn, plan.unhandledReplacement(control: control) == nil else {
            return .failed(L10n.text("Предыдущий план отменён, закрыт или заменён.", "The previous plan was cancelled, closed or replaced."))
        }
        guard !plan.steps.contains(where: { $0.result == .notDone }) else { return .failed(HandoffPlanPauseReason.stepNotDone.localizedDescription()) }
        let chats = plan.steps.compactMap { model.stepChat($0, of: plan) }
        if chats.contains(where: isWorking) { return .working }
        guard !chats.contains(where: { $0.lastTurnFailed == true }) else {
            return .failed(L10n.text("Последний ход в чате предыдущего плана завершился с ошибкой.", "The last turn in a chat of the previous plan ended with an error."))
        }
        if control.finishedAt != nil || plan.isFinished(control: control) { return .ended }
        if control.autoAdvanceEnabled || control.pausedReason == .narrowAccessBlocked, let reason = control.pausedReason,
           !reason.isTransient, reason != .queuedWaiting {
            return .failed(L10n.text("Предыдущий план остановлен. ", "The previous plan stopped. ") + (control.pausedDetail ?? reason.localizedDescription()))
        }
        return .working
    }
    private func predecessor(of control: HandoffPlanControl) -> Predecessor { predecessor(id: control.queuedAfterPlanID, projectID: control.queuedForProjectID) }

    private func checkPredecessor(_ planKey: String) async {
        let control = model.handoffPlanControl(for: planKey), now = Date()
        switch predecessor(of: control) {
        case .working: return
        case .failed(let detail): await block(planKey, .queuedPredecessorFailed, queueState: .predecessorFailed, detail: detail)
        case .ended:
            guard let since = control.queuedEligibleSince else {
                model.mutateHandoffPlanControl(for: planKey) { $0.queuedEligibleSince = now }
                model.persist()
                return
            }
            if now.timeIntervalSince(since) >= Self.eligibleLimit { await block(planKey, .queuedExpired, queueState: .expired) }
        }
    }

    /// Every commit that the predecessor made in a worktree is in the project. An unknown answer counts as unmerged.
    private func isPredecessorMerged(_ control: HandoffPlanControl) async -> Bool {
        guard let plan = control.queuedAfterPlanID.flatMap(load), let project = control.queuedForProjectID.flatMap({ model.project($0) }) else { return false }
        let skipped = model.handoffPlanControl(for: plan.id).skippedStepIDs
        for step in plan.steps where step.targetProjectID == project.id && !skipped.contains(step.id.lowercased()) {
            guard let branch = model.stepChat(step, of: plan)?.worktree?.branch, !branch.isEmpty else { continue }
            guard await isMerged(step.commitSHA ?? branch, project.path) == true else { return false }
        }
        return true
    }

    /// Another plan works in the project or is between two of its steps. A plan that nobody touched for a week does not count.
    func isProjectTaken(_ projectID: UUID, by planKey: String) -> Bool {
        var stale: Set<String>?
        return model.handoffPlans.contains { plan in
            let key = plan.id.lowercased()
            guard key != planKey, plan.steps.contains(where: { $0.targetProjectID == projectID }) else { return false }
            let control = model.handoffPlanControl(for: key)
            if control.stepLaunchStates.values.contains(where: { $0 == .preparing || $0 == .launching }) || model.handoffPlanCountdowns[key] != nil { return true }
            if plan.steps.contains(where: { step in model.stepChat(step, of: plan).map { $0.projectID == projectID && isWorking($0) } == true }) { return true }
            guard !control.isWithdrawn, plan.unhandledReplacement(control: control) == nil, control.finishedAt == nil, !plan.isFinished(control: control),
                  plan.steps.contains(where: { model.isStartedStep($0, of: plan) }) else { return false }
            let old = stale ?? Set(model.overviewUnfinishedPlans(now: Date()).filter(\.isOld).map { $0.id.lowercased() })
            stale = old
            return !old.contains(key)
        }
    }

    // MARK: - Launch

    /// Claim before wait: nothing between the first check and the claim suspends, and each later wait ends with `holds`.
    private func launch(_ planKey: String) async {
        if model.handoffPlanControl(for: planKey).pausedReason == .queuedQuotaWait {
            guard await isQuotaBack(planKey), mayWork, queuedPlans().contains(planKey) else { return }
        }
        let control = model.handoffPlanControl(for: planKey)
        guard predecessor(of: control) == .ended else { return }
        guard let plan = load(planKey) else {
            return await block(planKey, .planModified)
        }
        let remaining = model.remainingStepsForAutoAdvanceReview(plan: plan)
        guard let step = remaining.first, !plan.steps.contains(where: { model.isStartedStep($0, of: plan) }) else {
            // The user started or finished the plan in the meantime.
            model.mutateHandoffPlanControl(for: planKey) { $0.leaveQueue() }
            return model.persist()
        }
        if let drift = model.approvedHandoffPlanDrift(plan: plan, control: control) {
            return await block(planKey, drift.reason, detail: drift.detail)
        }
        guard step.targetProjectID == control.queuedForProjectID, let approved = approvedStep(step, control) else { return await block(planKey, .planModified) }
        guard !isProjectTaken(step.targetProjectID, by: planKey) else { return }
        guard !remaining.contains(where: { model.isDismissed($0, of: plan) }) else { return await block(planKey, .stepDismissed) }
        guard model.autonomousSlotsInUse() < model.state.resolvedMaxConcurrentAutonomousWorkers else {
            if control.pausedReason != .queuedCapacityWait { model.pauseHandoffPlanAutoAdvance(planID: planKey, reason: .queuedCapacityWait) }
            return
        }
        let stepKey = step.id.lowercased(), cardID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: stepKey)
        guard model.handoffProposals.contains(where: { $0.id == cardID }) || model.restoreHandoffPlanStep(planID: planKey, stepID: stepKey) else {
            return await block(planKey, .missingProposal)
        }

        let claim = UUID().uuidString
        model.mutateHandoffPlanControl(for: planKey) {
            $0.stepLaunchStates[stepKey] = .preparing
            $0.queuedLaunchClaimID = claim
            $0.pausedReason = .queuedWaiting
        }
        func release() {
            model.mutateHandoffPlanControl(for: planKey) {
                // Nobody else launches a step that is `.preparing`, so the mark is still this claim's own.
                if $0.stepLaunchStates[stepKey] == .preparing { $0.stepLaunchStates.removeValue(forKey: stepKey) }
                if $0.queuedLaunchClaimID == claim { $0.queuedLaunchClaimID = nil }
            }
            model.persist()
        }
        /// Something changed during a wait. The next pass looks at it at once and claims only what passes the same checks.
        func drift() {
            release()
            needsAnotherPass = true
        }
        func holds() -> Bool {
            mayWork && model.holdsQueueClaim(claim, planID: planKey) && load(planKey) == plan
                && !remaining.contains { model.isDismissed($0, of: plan) }
                && predecessor(of: model.handoffPlanControl(for: planKey)) == .ended && !isProjectTaken(step.targetProjectID, by: planKey)
        }
        do { try await model.store.save(model.state) } catch {
            AppLog.lifecycle.error("Plan \(planKey, privacy: .public) keeps its place in the queue, its claim was not saved: \(error.localizedDescription, privacy: .public)")
            return release()
        }
        guard holds() else { return drift() }
        let merged = await isPredecessorMerged(control)
        guard holds() else { return drift() }
        guard merged else { release(); return await block(planKey, .unmergedWorktreeCommits) }
        let decision = await model.autonomyLaunchDecision(.queueReconciler, approved: approved, projectID: step.targetProjectID, cardID: cardID, plan: plan, step: step, reserved: true)
        guard holds() else { return drift() }
        guard let route = decision.route else { release(); return await refuse(planKey, decision.refusal ?? .noApprovedRoute, resumeAfter: decision.resumeAfter) }

        let ledger = model.autonomyIntake.ledger, attempts = try? await ledger.launchAttemptCount(planID: planKey, stepID: stepKey)
        guard holds() else { return drift() }
        // Leaves the queue in the same write that marks the step `.launching`.
        let outcome = await model.launchHandoffProposalOutcome(
            cardID, projectID: step.targetProjectID, agent: route.agent, roleID: approved.roleID, model: route.model, effort: route.effort,
            roleAddOns: approved.roleAddOns, skipVerifyBuild: approved.skipVerifyBuild == true, title: String(step.title.prefix(HandoffProposal.maximumTitleLength)),
            prompt: step.prompt, useWorktree: step.useWorktree, openAfterLaunch: false, markWebVisible: false, isAutoAdvance: true, reportUIError: false,
            launchedByCoordinator: true, queueClaimID: claim)
        switch outcome {
        case .launched: record(outcome, plan: plan, step: step, approved: approved)
        case .uncertain:
            record(outcome, plan: plan, step: step, approved: approved)
            await alert(planKey, control, reason: .uncertainLaunch)
        case .rejected:
            let lost = model.handoffPlanControl(for: planKey)
            release()
            guard mayWork, !lost.isWithdrawn, let reason = lost.pausedReason else { return }
            if reason == .queuedWaiting {
                // A launch that got as far as an attempt may be repeated within the limit; another refusal would only repeat itself.
                guard lost.queuedLaunchClaimID == claim, (try? await ledger.launchAttemptCount(planID: planKey, stepID: stepKey)) == attempts,
                      model.handoffPlanControl(for: planKey).pausedReason == .queuedWaiting else { return }
                await block(planKey, .targetUnavailable)
            } else if lost.queueState == .waiting || reason == .targetUnavailable, !reason.isAutoResumableByQueue, reason != .coordinatorMandatePaused {
                await alert(planKey, control, reason: reason, detail: lost.pausedDetail)
            }
        }
    }

    private func refuse(_ planKey: String, _ refusal: AutonomyLaunchGate.Refusal, resumeAfter: Date?) async {
        // An open breaker holds the whole queue and has its own notice.
        guard refusal != .breakerOpen, refusal != .breakerCorrupt else { return }
        let pause = WorkspaceModel.handoffPlanPause(for: refusal)
        if pause.reason.isAutoResumableByQueue || pause.reason == .coordinatorMandatePaused {
            model.pauseHandoffPlanAutoAdvance(planID: planKey, reason: pause.reason, detail: pause.detail, resumeAfter: resumeAfter)
        } else {
            await block(planKey, pause.reason, detail: pause.detail)
        }
    }

    private func record(_ outcome: WorkspaceModel.HandoffLaunchOutcome, plan: HandoffPlan, step: HandoffPlanStep, approved: HandoffPlanApprovedStep) {
        let id = UUID().uuidString, target = plan.id.lowercased() + ":" + step.id.lowercased()
        let chatID: String? = if case .launched(let chat) = outcome { chat.id } else { nil }
        let result: AgentCapabilityRecord.Outcome = chatID == nil ? .unknown : .succeeded
        model.recordPlanDecision(tool: Self.tool, reason: AgentCapabilityRecord.Reason.autonomyPlanQueueLaunched, target: target, allowed: true, outcome: result,
                                 projectID: step.targetProjectID, requestID: id, turnID: nil, source: "autonomy")
        if approved.roleID == AgentRoleID.autonomyNoSecrets {
            model.recordPlanDecision(tool: Self.tool, reason: AgentCapabilityRecord.Reason.coordinatorNarrowNoSecretsLaunch, target: target, allowed: true, outcome: result,
                                     projectID: step.targetProjectID, requestID: id, turnID: nil)
        }
        model.logPlanAction(id: id, kind: .launchPlan, mode: .autonomous, outcome: chatID == nil ? .uncertain : .done, planID: plan.id, chatID: chatID, title: plan.title,
                            projectID: step.targetProjectID, summary: step.title, reason: L10n.text("Очередь планов", "The plan queue"), undo: nil)
        model.mobileRemote.requestPublication(immediate: true)
    }

    // MARK: - Waits

    /// One approved route may launch again. Otherwise the next try is set: at the reset of the limit, or, without a known one,
    /// ever later until the plan stops for the user after a day.
    private func isQuotaBack(_ planKey: String) async -> Bool {
        let control = model.handoffPlanControl(for: planKey), now = model.coordinatorAutomation.clock()
        guard let step = load(planKey).flatMap({ model.remainingStepsForAutoAdvanceReview(plan: $0).first }), let approved = approvedStep(step, control) else { return true }
        let routes: [(AgentConnectionID, String?)] = approved.routingMode == .autoQuota
            ? (approved.allowedRoutes ?? []).map { ($0.agent, $0.model) } : [(approved.agent, approved.model)]
            .map { ($0.0, model.launchModel($0.0, $0.1, projectID: step.targetProjectID)) }
        // Limits that arrived on their own may show quota before its time.
        if routes.contains(where: { model.coordinatorQuota($0.0, model: $0.1, now: now) == .allowed }) { return true }
        guard control.resumeAfter.map({ now >= $0 }) != false else { return false }
        var resets: [Date] = [], isOpenEnded = false
        for (agent, name) in routes {
            switch await model.freshCoordinatorQuota(agent, model: name, now: now) {
            case .allowed: return true
            case .low(let until?) where until > now: resets.append(until)
            case .low: isOpenEnded = true
            case .unknown:
                if await model.allowsUnattendedUnknownQuota(agent) { return true }
                isOpenEnded = true
            }
        }
        let latest = model.handoffPlanControl(for: planKey)
        guard latest.pausedReason == .queuedQuotaWait else { return false }
        let since = isOpenEnded ? latest.quotaUnknownSince ?? now : nil
        if let since, resets.isEmpty, now.timeIntervalSince(since) >= AutonomyUnknownQuotaPolicy.maximumWait {
            await stopWaiting(planKey, latest)
            return false
        }
        model.mutateHandoffPlanControl(for: planKey) {
            $0.quotaUnknownSince = since
            $0.resumeAfter = (resets + (since.map { [AutonomyUnknownQuotaPolicy.retry(since: $0, now: now)] } ?? [])).min()
        }
        model.persist()
        return false
    }
    /// The limits stayed unknown for a day. A started plan has no place in the queue to keep.
    private func stopWaiting(_ planKey: String, _ control: HandoffPlanControl) async {
        let detail = L10n.text("Лимиты агента неизвестны больше суток. Проверь подключение и подтверди план ещё раз.",
                               "The agent's limits have been unknown for more than a day. Check the connection and approve the plan again.")
        guard control.queueState == nil else { return await block(planKey, .coordinatorGuardrailBlocked, detail: detail) }
        model.pauseHandoffPlanAutoAdvance(planID: planKey, reason: .coordinatorGuardrailBlocked, detail: detail)
        await alert(planKey, control, reason: .coordinatorGuardrailBlocked, detail: detail)
    }

    private func resumeActive(_ planKey: String) async {
        let reason = model.handoffPlanControl(for: planKey).pausedReason
        if reason == .queuedQuotaWait {
            guard await isQuotaBack(planKey) else { return }
        } else if model.autonomousSlotsInUse() >= model.state.resolvedMaxConcurrentAutonomousWorkers { return }
        // The user may have paused the plan during the wait.
        guard mayWork, model.handoffPlanControl(for: planKey).pausedReason == reason else { return }
        guard model.resumeHandoffPlanAutoAdvance(planID: planKey, afterWait: true) else { return }
        AppLog.lifecycle.notice("Plan \(planKey, privacy: .public) goes on after \(reason?.rawValue ?? "", privacy: .public)")
        await model.continueHandoffPlanAfterWait(planKey)
    }

    // MARK: - Recovery

    /// The app ended between a claim and the launch: the step has no chat. It costs one attempt, so a launch that crashes the app
    /// is not repeated forever.
    private func recoverClaims() async {
        for (planKey, control) in controls where control.queuedLaunchClaimID != nil {
            let plan = load(planKey)
            let hasStarted = plan.map { plan in
                plan.steps.contains { step in model.stepChat(step, of: plan) != nil || [.launching, .launched, .uncertain].contains(control.stepLaunchStates[step.id.lowercased()]) }
            } ?? false
            model.mutateHandoffPlanControl(for: planKey) {
                $0.queuedLaunchClaimID = nil
                $0.stepLaunchStates = $0.stepLaunchStates.filter { $0.value != .preparing }
                if hasStarted { $0.leaveQueue() }
            }
            model.persist()
            guard !hasStarted, let step = plan.flatMap({ model.remainingStepsForAutoAdvanceReview(plan: $0).first }) else { continue }
            let attempts = try? await model.autonomyIntake.ledger.recordRealLaunchAttempt(planID: planKey, stepID: step.id)
            AppLog.lifecycle.notice("Plan \(planKey, privacy: .public) is back in the queue after an interrupted launch")
            guard !AutonomyAntiSpinPolicy.allows(attempts: attempts), model.handoffPlanControl(for: planKey).pausedReason == .queuedWaiting else { continue }
            await block(planKey, .coordinatorGuardrailBlocked, detail: AutonomyLaunchGate.Refusal.attemptsSpent.localizedDescription())
        }
    }

    // MARK: - Alerts

    /// Stops the plan until a person acts, and tells the user once.
    private func block(_ planKey: String, _ reason: HandoffPlanPauseReason, queueState: HandoffPlanQueueState = .waiting, detail: String? = nil) async {
        model.mutateHandoffPlanControl(for: planKey) { $0.queueState = queueState }
        model.pauseHandoffPlanAutoAdvance(planID: planKey, reason: reason, detail: detail)
        await alert(planKey, model.handoffPlanControl(for: planKey), reason: reason, detail: detail)
    }

    /// First part: a fixed text in the coordinator's conversation, the badge and a ledger row, without a model and at any quota.
    /// `control` is the state the trouble was found in: a started plan has already left the queue.
    private func alert(_ planKey: String, _ control: HandoffPlanControl, reason: HandoffPlanPauseReason, detail: String? = nil) async {
        let key = ["queue", planKey, control.queuedAfterPlanID?.lowercased() ?? "", reason.rawValue].joined(separator: ":")
        let since = (reason.isAutoResumableByQueue ? control.transientWaitSince : control.queuedAt) ?? .distantPast
        guard alerted[key] != since else { return }
        alerted[key] = since
        model.refreshDockBadge()
        model.mobileRemote.requestPublication(immediate: true)

        let stored: [AnchoredCoordinatorDigest]
        if let own = model.coordinator.chat { stored = await model.coordinatorDigests(own) } else { stored = [] }
        // Told before a restart.
        guard !stored.contains(where: { $0.groupID == key && $0.deliveredAt >= since }) else { return }
        let plan = load(planKey), projectID = plan.flatMap { model.remainingStepsForAutoAdvanceReview(plan: $0).first?.targetProjectID } ?? control.queuedForProjectID
        model.recordPlanDecision(tool: Self.tool, reason: reason == .queuedExpired ? AgentCapabilityRecord.Reason.autonomyPlanQueueExpired : AgentCapabilityRecord.Reason.autonomyPlanQueueBlocked,
                                 target: "\(reason.rawValue) \(planKey)", allowed: false, projectID: projectID, requestID: UUID().uuidString, turnID: nil, source: "autonomy")
        AppLog.lifecycle.notice("Plan \(planKey, privacy: .public) needs the user: \(reason.rawValue, privacy: .public)")
        let before = control.queuedAfterPlanID.flatMap(load)
        let text = Self.alertText(plan: plan?.title ?? planKey, predecessor: before?.title, reason: reason, detail: detail)
        guard let digest = await deliver(text, key: key) else { return }
        enrich(digest, plan: before ?? plan)
    }

    /// The daily limit of launches without the user is reached (`AutonomyQueueBudget.takeDailyLimitNotice` allows one notice a day).
    func tellDailyLimit() {
        let text = L10n.text("За сутки без тебя запущено \(AutonomyQueueBudget.perDay) задач, это предел. Новые запуски ждут. Проверь, не повторяется ли одна и та же работа.",
                             "\(AutonomyQueueBudget.perDay) tasks started without you within a day, which is the limit. New launches wait. Check that the same work is not repeating.")
        AppLog.lifecycle.notice("The daily limit of launches without the user is reached")
        Task { [model] in
            _ = await model.planQueue.deliver(text, key: "queue-daily-limit")
            model.refreshDockBadge()
            model.mobileRemote.requestPublication(immediate: true)
        }
    }

    nonisolated static func alertText(plan: String, predecessor: String?, reason: HandoffPlanPauseReason, detail: String?, language: AppLanguage = L10n.language) -> String {
        let cause = detail ?? reason.localizedDescription(language: language)
        var lines = [reason.isAutoResumableByQueue
            ? L10n.text("План «\(plan)» ждёт уже больше 45 минут. \(cause)", "The plan \"\(plan)\" has waited for more than 45 minutes. \(cause)", language: language)
            : reason == .uncertainLaunch
            ? L10n.text("Запуск плана «\(plan)» из очереди не подтверждён. Проверь список чатов перед повтором.",
                        "The launch of the queued plan \"\(plan)\" is not confirmed. Check the chat list before another try.", language: language)
            : L10n.text("План «\(plan)» не запущен из очереди. \(cause)", "The plan \"\(plan)\" did not start from the queue. \(cause)", language: language)]
        if let predecessor { lines.append(L10n.text("Предыдущий план: «\(predecessor)».", "The previous plan: \"\(predecessor)\".", language: language)) }
        return lines.joined(separator: "\n")
    }

    private func deliver(_ text: String, key: String) async -> (digest: AnchoredCoordinatorDigest, chatID: String)? {
        guard let target = model.coordinator.chat else { return nil }
        do {
            let items: [TranscriptItem] = if let shown = model.coordinator.transcript(of: target.id)?.items { shown }
                else { try await model.store.loadTranscript(conversationID: target.id).map(LocalHistory.items) ?? [] }
            let anchor = items.last { $0.kind != AnchoredCoordinatorDigest.itemKind && $0.kind != "loading" }
            let digest = AnchoredCoordinatorDigest(groupID: key, text: text, deliveredAt: Date(), after: anchor, needsAttention: true)
            // Read last: another digest may have been saved during the wait.
            let stored = try await model.store.coordinatorDigests(for: target.id)
            try await model.store.saveCoordinatorDigestDelivery(state: model.state, coordinatorChatID: target.id, digests: stored + [digest])
            model.coordinator.transcript(of: target.id)?.merge(digest.item)
            return (digest, target.id)
        } catch {
            AppLog.lifecycle.error("Queue alert \(key, privacy: .public) was not saved: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Second part, when autonomy, budget and quota allow it: a model without tools adds what the chats of `plan` ended with.
    private func enrich(_ delivered: (digest: AnchoredCoordinatorDigest, chatID: String), plan: HandoffPlan?) {
        guard let plan, (model.state.coordinatorWakeupBudget ?? .init()).allows(.planQueueAlert, now: Date()) else { return }
        let chats = plan.steps.compactMap { model.stepChat($0, of: plan) }
        guard !chats.isEmpty else { return }
        let previous = enrichment
        enrichment = Task { [model] in
            await previous?.value
            let queue = model.planQueue
            do {
                guard !Task.isCancelled, let own = model.coordinator.chat, own.id == delivered.chatID else { return }
                var targets: [WorkspaceModel.TurnTriageTarget] = []
                for target in model.turnTriageTargets(for: own)
                where await model.freshCoordinatorQuota(target.connection, model: target.model, now: Date()) == .allowed { targets.append(target) }
                guard !Task.isCancelled, model.state.isCoordinatorAutonomyEnabled, !targets.isEmpty,
                      model.consumeCoordinatorBudget(.planQueueAlert, now: Date()) else { return }
                let input = try CoordinatorDigest.encode(title: plan.title, chats: chats.map(model.coordinatorDigestResult))
                let text = try await model.runCoordinatorGeneration(targets) { target in
                    if let write = queue.enrichmentOverride { return try await write(target, input) }
                    guard let client = model.client(target.connection) else { return nil }
                    let runner = AgentGenerationRunner(integration: client.integration)
                    queue.runner = runner
                    return try await runner.coordinatorDigest(input: input, model: target.model, route: target.route,
                                                              environment: model.generationEnvironment(connection: target.connection, workspace: ".summary-workspace")).text
                }
                guard !Task.isCancelled else { return }
                queue.runner = nil
                var stored = try await model.store.coordinatorDigests(for: delivered.chatID)
                guard !Task.isCancelled, let index = stored.firstIndex(where: { $0.digestID == delivered.digest.digestID }) else { return }
                stored[index].text += "\n\n" + text
                try await model.store.saveCoordinatorDigestDelivery(state: model.state, coordinatorChatID: delivered.chatID, digests: stored)
                model.coordinator.transcript(of: delivered.chatID)?.merge(stored[index].item)
            } catch {
                AppLog.lifecycle.warning("Queue alert stays without details: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

// MARK: - Place in the queue

/// What a queued plan waits for; kept over a new approval, which clears the queue fields.
struct HandoffPlanQueuePlace: Equatable {
    var afterPlanID: String
    var projectID: UUID
    var queuedAt: Date
    var autoAdvance: Bool
    var coordinatorChatID: String?
}

extension HandoffPlanControl {
    var queuePlace: HandoffPlanQueuePlace? {
        guard queueState != nil, let queuedAfterPlanID, let queuedForProjectID else { return nil }
        return .init(afterPlanID: queuedAfterPlanID, projectID: queuedForProjectID, queuedAt: queuedAt ?? .distantPast, autoAdvance: queuedAutoAdvance == true,
                     coordinatorChatID: queuedByCoordinatorChatID)
    }
    mutating func joinQueue(_ place: HandoffPlanQueuePlace) {
        queueState = .waiting
        queuedAfterPlanID = place.afterPlanID; queuedForProjectID = place.projectID; queuedAt = place.queuedAt
        queuedAutoAdvance = place.autoAdvance; queuedByCoordinatorChatID = place.coordinatorChatID
        queuedEligibleSince = nil; queuedLaunchClaimID = nil
        clearTransientWait()
        coordinatorManagedAutoAdvance = true
        pausedReason = .queuedWaiting
    }
    /// Auto-advance stays only when it was asked for with the queue.
    mutating func leaveQueue() {
        if queueState != nil, queuedAutoAdvance != true { autoAdvanceEnabled = false; coordinatorManagedAutoAdvance = nil }
        queueState = nil; queuedAfterPlanID = nil; queuedForProjectID = nil; queuedAt = nil; queuedEligibleSince = nil
        queuedAutoAdvance = nil; queuedByCoordinatorChatID = nil; queuedLaunchClaimID = nil
        clearTransientWait()
        switch pausedReason {
        case .queuedWaiting, .queuedPredecessorFailed, .queuedExpired, .queuedQuotaWait, .queuedCapacityWait: pausedReason = nil
        default: break
        }
    }
    mutating func clearTransientWait() { resumeAfter = nil; transientWaitSince = nil; quotaUnknownSince = nil }

    /// In the queue or in a wait that ends by itself, with nothing for the user to do yet.
    var isQuietlyQueued: Bool { pausedReason == .queuedWaiting || pausedReason?.isAutoResumableByQueue == true }
    func isLongQueueWait(now: Date) -> Bool {
        guard pausedReason?.isAutoResumableByQueue == true, let transientWaitSince else { return false }
        return now.timeIntervalSince(transientWaitSince) >= AutonomyPlanQueueReconciler.waitAlertDelay
    }
    /// The queue cannot go on with the plan without the user.
    func needsUserInQueue(now: Date) -> Bool {
        guard !isWithdrawn, finishedAt == nil, let pausedReason else { return false }
        if pausedReason.isAutoResumableByQueue { return isLongQueueWait(now: now) }
        return queueState != nil && pausedReason != .queuedWaiting && pausedReason != .coordinatorMandatePaused
    }
}

@MainActor extension WorkspaceModel {
    /// The queue still owns this launch: nobody took the plan out, paused it or turned launches off since the claim.
    func holdsQueueClaim(_ claim: String, planID: String) -> Bool {
        let control = handoffPlanControl(for: planID)
        return control.queuedLaunchClaimID == claim && control.queueState == .waiting && control.pausedReason == .queuedWaiting && !control.isWithdrawn
            && state.coordinatorMayLaunch && !shuttingDown && !restartRequested
    }

    /// Plans that wait for the user because the queue cannot go on.
    var queueBlockedHandoffPlans: [HandoffPlan] {
        let now = Date(), keys = Set((state.handoffPlanControls ?? [:]).filter { $0.value.needsUserInQueue(now: now) }.map { $0.key.lowercased() })
        return keys.isEmpty ? [] : handoffPlans.filter { keys.contains($0.id.lowercased()) && !$0.isFinished(control: handoffPlanControl(for: $0.id)) }
    }

    /// Takes the plan out of the queue; it then starts only on request. False when it was not queued.
    @discardableResult
    func dequeueHandoffPlan(_ planID: String) -> Bool {
        guard handoffPlanControl(for: planID).queueState != nil else { return false }
        disableHandoffPlanAutoAdvance(planID: planID)
        mobileRemote.requestPublication(immediate: true)
        refreshDockBadge()
        planQueue.reconcile()
        return true
    }

    /// The user's click on "Launch now": starts the first step in the project's own role, without waiting for the predecessor.
    @discardableResult
    func launchQueuedHandoffPlanManually(planID: String) async -> Chat? {
        let planKey = planID.lowercased(), control = handoffPlanControl(for: planKey)
        guard control.queueState != nil, let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              let step = remainingStepsForAutoAdvanceReview(plan: plan).first else { return nil }
        let config = resolvedHandoffStepConfig(for: step, control: control, allowsConnectOnLaunch: true)
        if let issue = config.issue { error = issue.localizedDescription; return nil }
        let chat = await launchHandoffStepManually(planKey: planKey, step: step, config: config, sourceChatID: nil)
        refreshDockBadge()
        return chat
    }
}
