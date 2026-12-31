import AgentContract
import AppCore
import Foundation

/// Starts queued plans after the plans before them, one plan at a time in a project, and resumes plans that wait for quota
/// or a free slot. It also launches the cards that waited for a restart. It uses no tokens; only the optional second part of an alert asks a model.
///
/// The place in the queue and the claim of a launch are in `HandoffPlanControl`, so both survive a restart. A launch takes
/// its claim before the first wait, and everything is checked again after each wait.
@MainActor final class AutonomyPlanQueueReconciler {
    static let maximumQueuedPerProject = 10
    /// How long a plan may stand ready behind an ended predecessor.
    static let eligibleLimit: TimeInterval = 72 * 3600
    /// A chat before a plan has ended when nobody wrote in it for this long.
    static let chatQuiescence: TimeInterval = 10 * 60
    /// A question that holds a queued plan is told to the user after this long.
    static let questionNoticeDelay: TimeInterval = 2 * 3600
    /// A wait for quota or a slot is told to the user after this long.
    nonisolated static let waitAlertDelay: TimeInterval = 45 * 60
    /// How long a slot is kept free for one plan that could start.
    static let slotReservation: TimeInterval = 90
    static let tool = "autonomy_plan_queue"

    private unowned let model: WorkspaceModel

    // Tests replace these.
    var settleDelay: Duration = .seconds(15)
    var safetyInterval: Duration = .seconds(60)
    /// Whether a commit or branch of the predecessor is in the project's `HEAD`; nil when git cannot tell.
    lazy var isMerged: (_ ref: String, _ projectPath: String) async -> Bool? = { [engine = model.worktrees] ref, path in
        await Task.detached(priority: .utility) { await engine.isAncestor(ref, of: "HEAD", in: path) }.value
    }
    /// Plans whose predecessor is in the release pool, as of the last look.
    private var awaitingRelease: Set<String> = []
    var enrichmentOverride: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> String)?

    private var schedule: Task<Void, Never>?
    private var passTask: Task<Void, Never>?
    private(set) var isReady = false
    private(set) var isReconciling = false
    private var needsAnotherPass = false
    /// Alerts of this launch by plan, predecessor and reason, with the start of the trouble they told about.
    private var alerted: [String: Date] = [:]
    /// Since when each plan could start at once.
    private var launchableSince: [String: Date] = [:]
    /// Active plans that a planned restart left between two steps.
    private var restarted: Set<String> = []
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
            await self?.model.wakeups.recoverClaims()
            guard !Task.isCancelled else { return }
            self?.isReady = true
            self?.reconcile()
            while let interval = self?.safetyInterval {
                do { try await Task.sleep(for: interval) } catch { return }
                self?.runPeriodicSweep()
            }
        }
    }
    /// A planned restart may have cut off the countdown to the next step, and no turn follows that would start it again.
    func resumeAfterRestart(_ planKey: String) {
        restarted.insert(planKey)
        reconcile()
    }
    private var isLoaded: Bool { model.handoffPlansLoaded && model.handoffProposalsLoaded }

    /// Periodic coordinator sweep: reconciles queued plans and cleans up stale backlog decision cards.
    func runPeriodicSweep() {
        reconcile()
        model.reconcileAutonomyBacklogGrooming()
    }

    /// Safe to call at any event. A call during a pass starts another one after it.
    func reconcile() {
        guard isReady else { return }
        model.wakeups.reconcileIdleTakeovers()
        if mayWork { wakeFailedSteps() }
        guard (mayWork && hasWork) || hasUpkeep || hasGonePredecessorWork || hasRestartedWork || hasStalledAutoAdvanceWork else { return settleEvents() }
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
            if queue.isReady { queue.settleEvents() }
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
    private var deferredCards: [DeferredCoordinatorCardLaunch] { model.state.deferredCoordinatorCardLaunches ?? [] }
    private var hasWork: Bool { !restarted.isEmpty || !deferredCards.isEmpty || controls.values.contains { $0.queueState == .waiting || $0.pausedReason?.isAutoResumableByQueue == true } }
    private var mayWork: Bool {
        !model.shuttingDown && model.state.coordinatorMayLaunch && !model.isRestartPending
            && model.state.autonomyCircuitBreaker?.isOpen != true && !model.autonomyDeployment.isDrainingForAutonomousRestart
    }
    private var canResumeRestarted: Bool {
        !model.shuttingDown && !model.isRestartPending && !model.autonomyDeployment.isDrainingForAutonomousRestart
    }
    /// A closed plan leaves the queue even while nothing may be launched.
    private var hasUpkeep: Bool { canResumeRestarted && !endedQueuedPlans().isEmpty }
    private var hasGonePredecessorWork: Bool {
        !model.shuttingDown && !waitingPlansWithGonePredecessors().isEmpty
    }
    private var hasRestartedWork: Bool {
        canResumeRestarted && restarted.contains { planKey in
            mayWork || model.handoffPlanControl(for: planKey).coordinatorManagedAutoAdvance != true
        }
    }
    private var hasStalledAutoAdvanceWork: Bool {
        canResumeRestarted && model.hasRecoverableStalledAutoAdvancePlan(allowCoordinatorManaged: mayWork)
    }

    /// A plan that the coordinator runs stopped because the last turn of a step failed.
    private func wakeFailedSteps() {
        for (planKey, control) in controls where control.pausedReason == .turnFailed && control.autoAdvanceEnabled && control.coordinatorManagedAutoAdvance == true
            && !control.isWithdrawn && control.finishedAt == nil {
            guard let chat = load(planKey).flatMap(failedChat) else { continue }
            Task { [model] in await model.wakeups.wake(.planStepFailed, chatID: chat.id) }
        }
    }
    private func failedChat(of plan: HandoffPlan) -> Chat? {
        plan.steps.lazy.compactMap { self.model.stepChat($0, of: plan) }.first { $0.lastTurnFailed == true && !$0.isWakeupAudit }
    }
    /// The chat whose failed turn holds the queued plan; nil when it fails for another reason.
    private func failedPredecessorChat(_ control: HandoffPlanControl) -> Chat? {
        if let id = control.queuedAfterChatID { return model.chat(id).flatMap { $0.lastTurnFailed == true && !$0.isWakeupAudit ? $0 : nil } }
        return control.queuedAfterPlanID.flatMap(load).flatMap(failedChat)
    }

    // MARK: - Pass

    private func pass() async {
        guard isReady, mayWork || hasUpkeep || hasGonePredecessorWork || hasRestartedWork || hasStalledAutoAdvanceWork else { return }
        await model.refreshHandoffProposalsAsync()
        await model.refreshHandoffPlansAsync()
        if canResumeRestarted { releaseEndedPlans() }
        for planKey in waitingPlansWithGonePredecessors() {
            if let detail = gonePredecessorDetail(for: planKey) {
                await block(planKey, .queuedPredecessorFailed, queueState: .predecessorFailed, detail: detail)
            }
        }
        for planKey in queuedPlans() where mayWork { await checkPredecessor(planKey) }
        for planKey in waitingActivePlans() where mayWork { await resumeActive(planKey) }
        for planKey in restarted.sorted() where mayWork || (canResumeRestarted && model.handoffPlanControl(for: planKey).coordinatorManagedAutoAdvance != true) {
            await goOnAfterRestart(planKey)
        }
        if canResumeRestarted {
            await model.recoverStalledHandoffPlanAutoAdvance(allowCoordinatorManaged: mayWork)
        }
        for entry in deferredCards where mayWork { await launchDeferredCard(entry.proposalID) }
        for planKey in queuedPlans() where mayWork { await launch(planKey) }
        guard mayWork else { return }
        for (planKey, control) in controls where control.isLongQueueWait(now: model.coordinatorAutomation.clock()) && !control.isWithdrawn && control.finishedAt == nil {
            await alert(planKey, control, reason: control.pausedReason ?? .queuedQuotaWait)
        }
    }

    /// Plans the queue may start by itself: the user's own first, then in their order. A plan paused for any other reason keeps its place but waits for a person.
    private func queuedPlans() -> [String] {
        controls.filter { _, control in
            control.queueState == .waiting && control.queuedLaunchClaimID == nil && !control.isWithdrawn && control.finishedAt == nil
                && (control.pausedReason == .queuedWaiting || control.pausedReason?.isAutoResumableByQueue == true)
        }
        .sorted { ($0.value.isUserPriority ? 0 : 1, $0.value.queuedAt ?? .distantPast, $0.key) < ($1.value.isUserPriority ? 0 : 1, $1.value.queuedAt ?? .distantPast, $1.key) }.map(\.key)
    }
    /// Queued plans whose predecessor is followed: also those that wait until the user turns launches on again.
    private func checkedPlans() -> [String] {
        queuedPlans() + controls.filter { _, control in
            control.queueState == .waiting && control.queuedLaunchClaimID == nil && !control.isWithdrawn && control.finishedAt == nil && control.pausedReason == .coordinatorMandatePaused
        }.map(\.key).sorted()
    }
    /// Plans that were closed, cancelled or finished without leaving the queue.
    private func endedQueuedPlans() -> [String] {
        controls.filter { planKey, control in
            control.queueState != nil && (control.isWithdrawn || control.finishedAt != nil || model.handoffPlan(id: planKey)?.isFinished(control: control) == true)
        }.map(\.key)
    }
    private func releaseEndedPlans() {
        let ended = endedQueuedPlans()
        guard !ended.isEmpty else { return }
        for planKey in ended { model.mutateHandoffPlanControl(for: planKey) { $0.leaveQueue() } }
        model.persist()
        model.refreshDockBadge()
        model.mobileRemote.requestPublication(immediate: true)
    }
    /// Started plans whose next step waits for quota, a slot or the user's own work.
    private func waitingActivePlans() -> [String] {
        controls.filter { _, control in
            control.queueState == nil && control.autoAdvanceEnabled && !control.isWithdrawn && control.finishedAt == nil
                && control.pausedReason?.isAutoResumableByQueue == true
        }
        .sorted { ($0.value.transientWaitSince ?? .distantPast, $0.key) < ($1.value.transientWaitSince ?? .distantPast, $1.key) }.map(\.key)
    }

    /// Slots that the backlog leaves to plans which the next pass would start: one per project, and none for a plan that did not start
    /// within `slotReservation`. Only reads; it starts no pass, so the backlog executor may ask during its own.
    func readyLaunchablePlanDemand(now: Date) -> Int {
        guard isReady, mayWork else { launchableSince = [:]; return 0 }
        var ready: [String: UUID] = [:]
        for planKey in waitingActivePlans() { if let project = launchableActiveProject(planKey, now: now) { ready[planKey] = project } }
        for planKey in queuedPlans() { if let project = launchableProject(planKey, now: now) { ready[planKey] = project } }
        launchableSince = ready.reduce(into: [:]) { $0[$1.key] = launchableSince[$1.key] ?? now }
        return Set(ready.filter { now.timeIntervalSince(launchableSince[$0.key] ?? now) < Self.slotReservation }.values).count
    }
    /// Clears reservation timers while no slot is free, so waiting plans get a fresh window once capacity opens.
    func resetSlotReservations() {
        launchableSince = [:]
    }
    private func launchableActiveProject(_ planKey: String, now: Date) -> UUID? {
        let control = model.handoffPlanControl(for: planKey)
        guard control.pausedReason != .queuedQuotaWait || control.resumeAfter.map({ $0 > now }) != true,
              let plan = model.handoffPlans.first(where: { $0.id.lowercased() == planKey }),
              let step = model.remainingStepsForAutoAdvanceReview(plan: plan).first,
              !mustYield(planKey, in: step.targetProjectID) else { return nil }
        return step.targetProjectID
    }
    private func launchableProject(_ planKey: String, now: Date) -> UUID? {
        let control = model.handoffPlanControl(for: planKey)
        guard let project = control.queuedForProjectID, control.pausedReason != .queuedQuotaWait || control.resumeAfter.map({ $0 > now }) != true,
              predecessor(of: planKey) == .ended, !isProjectTaken(project, by: planKey), !mustYield(planKey, in: project) else { return nil }
        return project
    }

    private func load(_ planKey: String) -> HandoffPlan? {
        HandoffPlanStore.load(id: planKey, projects: model.state.projects, directory: model.handoffPlansDirectory)
    }
    private func approvedStep(_ step: HandoffPlanStep, _ control: HandoffPlanControl) -> HandoffPlanApprovedStep? {
        control.approvedSteps[step.id.lowercased()] ?? control.approvedSteps[step.id]
    }

    // MARK: - Predecessor

    enum Predecessor: Equatable {
        case working, ended, failed(String)
        /// The chat asks the user something since then; an answer goes on with the work.
        case asking(since: Date)
        /// The chat does nothing, but its work has not ended for sure.
        case idle
        /// The chat made several plans.
        case ambiguous(String)
    }

    /// Waiting plans whose predecessor plan or chat is permanently gone (closed, cancelled, replaced, missing, foreign or deleted).
    private func waitingPlansWithGonePredecessors() -> [String] {
        controls.filter { key, control in
            control.queueState == .waiting && control.queuedLaunchClaimID == nil && !control.isWithdrawn && control.finishedAt == nil
                && gonePredecessorDetail(for: key) != nil
        }
        .sorted { ($0.value.queuedAt ?? .distantPast, $0.key) < ($1.value.queuedAt ?? .distantPast, $1.key) }.map(\.key)
    }
    private func gonePlanPredecessorDetail(id: String?, projectID: UUID?, allowMissing: Bool) -> String? {
        guard let id, let projectID else {
            return L10n.text("Предыдущий план не найден.", "The previous plan was not found.")
        }
        let control = model.handoffPlanControl(for: id)
        if control.isWithdrawn {
            return L10n.text("Предыдущий план отменён, закрыт или заменён.", "The previous plan was cancelled, closed or replaced.")
        }
        guard let plan = load(id) else {
            return allowMissing ? L10n.text("Предыдущий план не найден.", "The previous plan was not found.") : nil
        }
        guard plan.steps.contains(where: { $0.targetProjectID == projectID }) else {
            return L10n.text("Предыдущий план больше не работает в этом проекте.", "The previous plan no longer works in this project.")
        }
        guard plan.unhandledReplacement(control: control) == nil else {
            return L10n.text("Предыдущий план отменён, закрыт или заменён.", "The previous plan was cancelled, closed or replaced.")
        }
        return nil
    }
    private func goneChatPredecessorDetail(chatID: String, projectID: UUID?) -> String? {
        guard let chat = model.chat(chatID), let projectID, chat.projectID == projectID else {
            return L10n.text("Предыдущий чат не найден: он удалён или перенесён в другой проект.", "The previous chat was not found: it was deleted or moved to another project.")
        }
        return nil
    }
    private func gonePredecessorDetail(for planKey: String) -> String? {
        let control = model.handoffPlanControl(for: planKey)
        guard !control.waitsForNothing else { return nil }
        if let chatID = control.queuedAfterChatID {
            return goneChatPredecessorDetail(chatID: chatID, projectID: control.queuedForProjectID)
        }
        return gonePlanPredecessorDetail(id: control.queuedAfterPlanID, projectID: control.queuedForProjectID, allowMissing: false)
    }

    /// Work, a question or an open request holds the chat; a chat that waits for its limit goes on by itself.
    private func isWorking(_ chat: Chat) -> Bool {
        !model.isChatIdleForAutoAdvance(chat.id) || model.isSending(threadID: chat.id) || model.isCrossReviewActive(chatID: chat.id)
            || model.chatHasBlockingCard(chat.id) || chat.currentTurnCheck?.waits == true || chat.limitResume?.isArmed == true
    }
    func predecessor(id: String?, projectID: UUID?) -> Predecessor {
        if let gone = gonePlanPredecessorDetail(id: id, projectID: projectID, allowMissing: true) { return .failed(gone) }
        guard let id, let plan = load(id) else {
            return .failed(L10n.text("Предыдущий план не найден.", "The previous plan was not found."))
        }
        let control = model.handoffPlanControl(for: id)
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
    /// Work that goes on in a plan made by the chat is followed there: one such plan stands for the chat.
    func predecessor(chatID: String, projectID: UUID?, queuedAt: Date, by planKey: String) -> Predecessor {
        if let gone = goneChatPredecessorDetail(chatID: chatID, projectID: projectID) { return .failed(gone) }
        guard let chat = model.chat(chatID), let projectID else {
            return .failed(L10n.text("Предыдущий чат не найден: он удалён или перенесён в другой проект.", "The previous chat was not found: it was deleted or moved to another project."))
        }
        let promoted = promotedPlans(of: chat.id, projectID: projectID, since: queuedAt, excluding: planKey)
        if promoted.count > 1 { return .ambiguous(promoted.map { "«\($0.title)»" }.joined(separator: ", ")) }
        if let plan = promoted.first { return predecessor(id: plan.id, projectID: projectID) }
        if model.chatHasBlockingCard(chat.id) || chat.currentTurnCheck?.waits == true { return .asking(since: chat.updated) }
        if isWorking(chat) { return .working }
        guard chat.lastTurnFailed != true else {
            return .failed(L10n.text("Последний ход в предыдущем чате завершился с ошибкой.", "The last turn in the previous chat ended with an error."))
        }
        guard chat.lastTurnOutcome == .completed else { return .idle }
        let touched = max(chat.updated, model.chatDraftUpdatedAt[chat.id] ?? .distantPast)
        return chat.isArchived || model.coordinatorAutomation.clock().timeIntervalSince(touched) >= Self.chatQuiescence ? .ended : .idle
    }
    /// The plans that the chat made for the project since the wait began. Plan files keep whole seconds.
    func promotedPlans(of chatID: String, projectID: UUID, since: Date, excluding planKey: String) -> [HandoffPlan] {
        model.handoffPlans.filter { plan in
            let control = model.handoffPlanControl(for: plan.id)
            return plan.sourceChatID == chatID && plan.id.lowercased() != planKey && plan.createdAt.addingTimeInterval(1) > since
                && plan.steps.contains { $0.targetProjectID == projectID } && !control.isWithdrawn && plan.unhandledReplacement(control: control) == nil
        }
    }
    private func predecessor(of planKey: String) -> Predecessor {
        let control = model.handoffPlanControl(for: planKey)
        // The plan waited only for a restart.
        if control.waitsForNothing { return .ended }
        guard let chatID = control.queuedAfterChatID else { return predecessor(id: control.queuedAfterPlanID, projectID: control.queuedForProjectID) }
        return predecessor(chatID: chatID, projectID: control.queuedForProjectID, queuedAt: control.queuedAt ?? .distantPast, by: planKey)
    }

    private func checkPredecessor(_ planKey: String) async {
        let control = model.handoffPlanControl(for: planKey), state = predecessor(of: planKey)
        switch state {
        case .working, .asking:
            // Only a plan behind a chat may have been ready before: the user went on in the chat.
            if control.queuedAfterChatID != nil, control.queuedEligibleSince != nil {
                model.mutateHandoffPlanControl(for: planKey) { $0.queuedEligibleSince = nil }
                model.persist()
            }
            if mayWork, case .asking(let since) = state, let chatID = control.queuedAfterChatID, model.coordinatorAutomation.clock().timeIntervalSince(since) > Self.questionNoticeDelay {
                await tellLongQuestion(planKey, chatID: chatID, since: since)
            }
        case .failed(let detail):
            // One look at the failed chat may set its work going again; until it ends, the plan keeps its place.
            if mayWork, let chat = failedPredecessorChat(control) {
                if await model.wakeups.wake(.predecessorFailed, chatID: chat.id) { return }
                guard canResumeRestarted, checkedPlans().contains(planKey), case .failed = predecessor(of: planKey) else { return }
            }
            await block(planKey, .queuedPredecessorFailed, queueState: .predecessorFailed, detail: detail)
        case .ambiguous(let plans):
            await block(planKey, .ambiguousPromotedPlans, queueState: .predecessorFailed,
                        detail: HandoffPlanPauseReason.ambiguousPromotedPlans.localizedDescription() + " " + plans)
        case .ended, .idle:
            // The time limit counts only while the queue may start the plan.
            guard mayWork, queuedPlans().contains(planKey) else { return }
            // Work left in the chat's worktree does not merge by itself, so waiting for days would not help.
            if state == .ended, let chat = control.queuedAfterChatID.flatMap({ model.chat($0) }), chat.worktree != nil {
                let merged = await isPredecessorMerged(planKey)
                guard mayWork, queuedPlans().contains(planKey), predecessor(of: planKey) == .ended else { return }
                guard merged else { return await waitForRelease(planKey) }
                if control.awaitingBatchPublishSince != nil { model.mutateHandoffPlanControl(for: planKey) { $0.awaitingBatchPublishSince = nil } }
            }
            let now = model.coordinatorAutomation.clock()
            guard let since = control.queuedEligibleSince else {
                model.mutateHandoffPlanControl(for: planKey) { $0.queuedEligibleSince = now }
                model.persist()
                return
            }
            if now.timeIntervalSince(since) >= Self.eligibleLimit { await block(planKey, .queuedExpired, queueState: .expired) }
        }
    }

    /// Work that is not merged stops the plan, unless the release pool has it: then the plan keeps its place for an hour.
    private func waitForRelease(_ planKey: String) async {
        guard awaitingRelease.contains(planKey) else { return await block(planKey, .unmergedWorktreeCommits) }
        let now = model.coordinatorAutomation.clock(), since = model.handoffPlanControl(for: planKey).awaitingBatchPublishSince ?? now
        guard now.timeIntervalSince(since) < BatchReleaseCoordinator.planWaitLimit else { return await block(planKey, .awaitingBatchPublish) }
        model.mutateHandoffPlanControl(for: planKey) { $0.awaitingBatchPublishSince = since }
        model.persist()
    }
    /// `isMerged`, or released from the pool under another hash.
    private func isDelivered(_ ref: String, _ project: Project, for planKey: String) async -> Bool? {
        let merged = await isMerged(ref, project.path)
        guard merged != true else { return true }
        switch await model.batchPoolDelivery(of: ref, projectID: project.id, path: project.path) {
        case .shipped: return true
        case .waiting: awaitingRelease.insert(planKey)
        case nil: break
        }
        return merged
    }

    /// Every commit that the predecessor made in a worktree is in the project. An unknown answer counts as unmerged.
    private func isPredecessorMerged(_ planKey: String) async -> Bool {
        awaitingRelease.remove(planKey)
        let control = model.handoffPlanControl(for: planKey)
        if control.waitsForNothing { return true }
        guard let project = control.queuedForProjectID.flatMap({ model.project($0) }) else { return false }
        var plan = control.queuedAfterPlanID.flatMap(load)
        if let chatID = control.queuedAfterChatID {
            plan = promotedPlans(of: chatID, projectID: project.id, since: control.queuedAt ?? .distantPast, excluding: planKey).first
            if plan == nil {
                guard let chat = model.chat(chatID) else { return false }
                guard let branch = chat.worktree?.branch, !branch.isEmpty else { return true }
                return await isDelivered(branch, project, for: planKey) == true
            }
        }
        guard let plan else { return false }
        let skipped = model.handoffPlanControl(for: plan.id).skippedStepIDs
        for step in plan.steps where step.targetProjectID == project.id && !skipped.contains(step.id.lowercased()) {
            guard let branch = model.stepChat(step, of: plan)?.worktree?.branch, !branch.isEmpty else { continue }
            if branch == plan.planBranch {
                // Publishing gives the commits of the plan's branch new IDs, so the branch answers for its steps.
                let merged = await isDelivered(branch, project, for: planKey)
                if merged == true { continue }
                // Only a deleted branch leaves the answer to the step's commit.
                guard merged == nil, step.commitSHA != nil else { return false }
            }
            guard await isDelivered(step.commitSHA ?? branch, project, for: planKey) == true else { return false }
        }
        return true
    }

    // MARK: - The user's own work

    /// A background plan gives way now: the user's own task works in the project or is ready to start there.
    func mustYield(_ planID: String, in projectID: UUID) -> Bool {
        let control = model.handoffPlanControl(for: planID)
        return control.coordinatorManagedAutoAdvance == true && !control.isUserPriority && hasUserWork(in: projectID, besides: planID.lowercased())
    }
    private func hasUserWork(in projectID: UUID, besides planKey: String) -> Bool {
        if model.state.chats.contains(where: { chat in
            chat.projectID == projectID && model.isUserWork(chat)
                && (!model.isChatIdleForAutoAdvance(chat.id) || model.isSending(threadID: chat.id) || model.isCrossReviewActive(chatID: chat.id))
        }) { return true }
        return controls.contains { key, control in
            guard key != planKey, control.isUserPriority, !control.isWithdrawn, control.finishedAt == nil else { return false }
            let isStarting = control.stepLaunchStates.values.contains { $0 == .preparing || $0 == .launching } || model.handoffPlanCountdowns[key] != nil
            let isReady = control.queueState == .waiting && (control.pausedReason == .queuedWaiting || control.pausedReason == .queuedCapacityWait)
            guard isStarting || isReady, load(key).flatMap({ model.remainingStepsForAutoAdvanceReview(plan: $0).first })?.targetProjectID == projectID else { return false }
            return isStarting || predecessor(of: key) == .ended
        }
    }

    /// Another plan works in the project or is between two of its steps. A plan that nobody touched for a week does not count.
    func isProjectTaken(_ projectID: UUID, by planKey: String) -> Bool {
        var stale: Set<String>?
        let isUsers = model.handoffPlanControl(for: planKey).isUserPriority
        return model.handoffPlans.contains { plan in
            let key = plan.id.lowercased()
            guard key != planKey, plan.steps.contains(where: { $0.targetProjectID == projectID }) else { return false }
            let control = model.handoffPlanControl(for: key)
            if control.stepLaunchStates.values.contains(where: { $0 == .preparing || $0 == .launching }) || model.handoffPlanCountdowns[key] != nil { return true }
            if plan.steps.contains(where: { step in model.stepChat(step, of: plan).map { $0.projectID == projectID && isWorking($0) } == true }) { return true }
            // It gave way to the plan that asks.
            if isUsers, control.pausedReason == .yieldedToUser { return false }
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
        guard predecessor(of: planKey) == .ended else { return }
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
        guard !isProjectTaken(step.targetProjectID, by: planKey), !mustYield(planKey, in: step.targetProjectID) else { return }
        guard !remaining.contains(where: { model.isDismissed($0, of: plan) }) else { return await block(planKey, .stepDismissed) }
        guard model.autonomousSlotsInUse() < model.state.resolvedMaxConcurrentAutonomousWorkers else {
            launchableSince.removeValue(forKey: planKey)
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
                && predecessor(of: planKey) == .ended && !isProjectTaken(step.targetProjectID, by: planKey) && !mustYield(planKey, in: step.targetProjectID)
        }
        do { try await model.store.save(model.state) } catch {
            AppLog.lifecycle.error("Plan \(planKey, privacy: .public) keeps its place in the queue, its claim was not saved: \(error.localizedDescription, privacy: .public)")
            return release()
        }
        guard holds() else { return drift() }
        let merged = await isPredecessorMerged(planKey)
        guard holds() else { return drift() }
        guard merged else { release(); return await waitForRelease(planKey) }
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
        if pause.reason == .queuedCapacityWait { launchableSince.removeValue(forKey: planKey) }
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

    // MARK: - Cards that waited for a restart

    /// Claim before wait, as for a plan. A card that the user closed or launched meanwhile only leaves the list.
    private func launchDeferredCard(_ id: String) async {
        let now = model.coordinatorAutomation.clock()
        guard let entry = model.deferredCoordinatorCardLaunch(id), entry.claimID == nil, !model.launchingHandoffProposalIDs.contains(id),
              entry.resumeAfter.map({ now >= $0 }) != false else { return }
        func currentCard() -> HandoffProposal? { model.handoffProposals.first { $0.id == id } }
        guard let card = currentCard() else {
            model.clearDeferredCoordinatorCardLaunch(id)
            return model.persist()
        }
        guard DeferredCoordinatorCardLaunch.digest(of: card) == entry.cardDigest else {
            return dropDeferredCard(card, cause: L10n.text("Карточка изменилась после запроса.", "The card changed after the request."))
        }
        guard now.timeIntervalSince(entry.queuedAt) < Self.eligibleLimit else {
            return dropDeferredCard(card, cause: L10n.text("Карточка ждала запуска больше 72 часов.", "The card waited for its launch for more than 72 hours."))
        }
        guard model.autonomousSlotsInUse() < model.state.resolvedMaxConcurrentAutonomousWorkers else { return }

        let claim = UUID().uuidString, approved = entry.approved
        model.mutateDeferredCoordinatorCardLaunch(id) { $0.claimID = claim }
        func release(resumeAfter: Date? = nil) {
            model.mutateDeferredCoordinatorCardLaunch(id) { if $0.claimID == claim { $0.claimID = nil; $0.resumeAfter = resumeAfter } }
            model.persist()
        }
        func holds() -> Bool {
            mayWork && model.holdsDeferredCardClaim(claim, proposalID: id) && !model.launchingHandoffProposalIDs.contains(id)
                && currentCard().map(DeferredCoordinatorCardLaunch.digest) == entry.cardDigest
        }
        func drift() {
            release()
            needsAnotherPass = true
        }
        do { try await model.store.save(model.state) } catch {
            AppLog.lifecycle.error("Card \(id, privacy: .public) keeps waiting, its claim was not saved: \(error.localizedDescription, privacy: .public)")
            return release()
        }
        guard holds() else { return drift() }
        let decision = await model.autonomyLaunchDecision(.queueReconciler, approved: approved, projectID: card.targetProjectID, cardID: id, plan: nil, step: nil, reserved: true)
        guard holds() else { return drift() }
        guard let route = decision.route else {
            let refusal = decision.refusal ?? .noApprovedRoute
            // Quota, a slot and the budget come back by themselves.
            guard refusal.backlogWaitState == nil else { return release(resumeAfter: decision.resumeAfter ?? AutonomyUnknownQuotaPolicy.retry(since: entry.queuedAt, now: now)) }
            return dropDeferredCard(card, cause: refusal.localizedDescription())
        }
        let outcome = await model.launchHandoffProposalOutcome(
            id, projectID: card.targetProjectID, agent: route.agent, roleID: approved.roleID, model: route.model, effort: route.effort, roleAddOns: approved.roleAddOns,
            title: card.title, prompt: card.prompt, useWorktree: card.wantsWorktree, openAfterLaunch: false, markWebVisible: false, reportUIError: false,
            launchedByCoordinator: true, queueClaimID: claim)
        switch outcome {
        case .launched(let chat): recordDeferredCard(card, approved: approved, chatID: chat.id)
        case .uncertain:
            model.clearDeferredCoordinatorCardLaunch(id)
            recordDeferredCard(card, approved: approved, chatID: nil)
        case .rejected:
            // Nothing was created. Without the claim the user closed or launched the card, or turned launches off.
            guard model.deferredCoordinatorCardLaunch(id)?.claimID == claim else { return }
            guard mayWork else { return release() }
            dropDeferredCard(card, cause: L10n.text("Агент, доступ или лимиты изменились, чат не создан.", "The agent, the access or the limits changed; no chat was created."))
        }
    }

    /// The card stays open for the user, and the Actions list says why it did not start.
    private func dropDeferredCard(_ card: HandoffProposal, cause: String, outcome: CoordinatorActionRecord.Outcome = .failed) {
        model.clearDeferredCoordinatorCardLaunch(card.id)
        let id = UUID().uuidString
        model.recordPlanDecision(tool: Self.tool, reason: AgentCapabilityRecord.Reason.autonomyPlanQueueBlocked, target: card.id, allowed: false,
                                 projectID: card.targetProjectID, requestID: id, turnID: nil, source: "autonomy")
        model.logPlanAction(id: id, kind: .launchHandoff, mode: .autonomous, outcome: outcome, planID: nil, chatID: nil, title: card.title, projectID: card.targetProjectID,
                            summary: card.title, reason: cause + L10n.text(" Запусти карточку вручную.", " Launch the card yourself."), undo: nil)
        model.mobileRemote.requestPublication(immediate: true)
    }

    private func recordDeferredCard(_ card: HandoffProposal, approved: HandoffPlanApprovedStep, chatID: String?) {
        let id = UUID().uuidString, outcome: AgentCapabilityRecord.Outcome = chatID == nil ? .unknown : .succeeded
        let reasons = [(AgentCapabilityRecord.Reason.autonomyPlanQueueLaunched, "autonomy")]
            + (approved.roleID == AgentRoleID.autonomyNoSecrets ? [(AgentCapabilityRecord.Reason.coordinatorNarrowNoSecretsLaunch, "coordinator")] : [])
        for (reason, source) in reasons {
            model.recordPlanDecision(tool: Self.tool, reason: reason, target: card.id, allowed: true, outcome: outcome, projectID: card.targetProjectID, requestID: id,
                                     turnID: nil, source: source)
        }
        model.logPlanAction(id: id, kind: .launchHandoff, mode: .autonomous, outcome: chatID == nil ? .uncertain : .done, planID: nil, chatID: chatID, title: card.title,
                            projectID: card.targetProjectID, summary: card.title, reason: L10n.text("Запуск после перезапуска Switchboard", "Launch after the restart of Switchboard"), undo: nil)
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
        } else if model.autonomousSlotsInUse() >= model.state.resolvedMaxConcurrentAutonomousWorkers {
            launchableSince.removeValue(forKey: planKey)
            return
        }
        if reason == .yieldedToUser, let step = load(planKey).flatMap({ model.remainingStepsForAutoAdvanceReview(plan: $0).first }), mustYield(planKey, in: step.targetProjectID) { return }
        // The user may have paused the plan during the wait.
        guard mayWork, model.handoffPlanControl(for: planKey).pausedReason == reason else { return }
        guard model.resumeHandoffPlanAutoAdvance(planID: planKey, afterWait: true) else { return }
        AppLog.lifecycle.notice("Plan \(planKey, privacy: .public) goes on after \(reason?.rawValue ?? "", privacy: .public)")
        await model.continueHandoffPlanAfterWait(planKey)
    }

    private func goOnAfterRestart(_ planKey: String) async {
        restarted.remove(planKey)
        let control = model.handoffPlanControl(for: planKey)
        guard control.autoAdvanceEnabled, control.pausedReason == nil, !control.isWithdrawn, control.finishedAt == nil, model.handoffPlanCountdowns[planKey] == nil,
              let plan = load(planKey), let next = model.remainingStepsForAutoAdvanceReview(plan: plan).first, !model.isStartedStep(next, of: plan),
              // The end of a turn that still runs starts the next step by itself.
              !plan.steps.contains(where: { model.stepChat($0, of: plan).map(isWorking) == true }) else { return }
        await model.continueHandoffPlanAfterWait(planKey)
    }

    // MARK: - Recovery

    /// The app ended between a claim and the launch: the step has no chat. It costs one attempt, so a launch that crashes the app
    /// is not repeated forever.
    private func recoverClaims() async {
        for entry in deferredCards where entry.claimID != nil {
            // A chat may exist in the agent without a trace here, so only the user may launch the card again.
            guard let card = model.handoffProposals.first(where: { $0.id == entry.proposalID }) else {
                model.clearDeferredCoordinatorCardLaunch(entry.proposalID)
                model.persist()
                continue
            }
            AppLog.lifecycle.notice("Card \(card.id, privacy: .public) is not launched again after an interrupted launch")
            dropDeferredCard(card, cause: L10n.text("Запуск прервался, его результат неизвестен. Проверь список чатов.", "The launch was interrupted and its result is unknown. Check the chat list."),
                             outcome: .uncertain)
        }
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

    /// First part: an event in Overview, the badge and a ledger row, without a model and at any quota.
    /// `control` is the state the trouble was found in: a started plan has already left the queue.
    private func alert(_ planKey: String, _ control: HandoffPlanControl, reason: HandoffPlanPauseReason, detail: String? = nil) async {
        // The reason stands last: `settleEvents` reads it.
        let key = ["queue", planKey, (control.queuedAfterPlanID ?? control.queuedAfterChatID)?.lowercased() ?? "", reason.rawValue].joined(separator: ":")
        let since = (reason.isAutoResumableByQueue ? control.transientWaitSince : control.queuedAt) ?? .distantPast
        guard alerted[key] != since else { return }
        alerted[key] = since
        model.refreshDockBadge()
        model.mobileRemote.requestPublication(immediate: true)

        // Told before a restart. The same block after the user's answer to the first one is new.
        if let told = try? await model.autonomyIntake.ledger.overviewEvent(episodeKey: key), told.updatedAt >= since, told.resolvedAt == nil || reason.isAutoResumableByQueue { return }
        let plan = load(planKey), projectID = plan.flatMap { model.remainingStepsForAutoAdvanceReview(plan: $0).first?.targetProjectID } ?? control.queuedForProjectID
        model.recordPlanDecision(tool: Self.tool, reason: reason == .queuedExpired ? AgentCapabilityRecord.Reason.autonomyPlanQueueExpired : AgentCapabilityRecord.Reason.autonomyPlanQueueBlocked,
                                 target: "\(reason.rawValue) \(planKey)", allowed: false, projectID: projectID, requestID: UUID().uuidString, turnID: nil, source: "autonomy")
        AppLog.lifecycle.notice("Plan \(planKey, privacy: .public) needs the user: \(reason.rawValue, privacy: .public)")
        let before = control.queuedAfterPlanID.flatMap(load), chat = control.queuedAfterChatID.flatMap { model.chat($0) }, title = plan?.title ?? planKey
        let text = Self.alertText(plan: title, predecessor: before?.title, chat: chat?.title, reason: reason, detail: detail)
        guard await model.autonomyIntake.recordOverviewEvent(.init(
            episodeKey: key, kind: .queueBlocked, tone: .warning, title: Self.alertTitle(plan: title, reason: reason), detail: text, projectID: projectID,
            chatID: chat?.id ?? before.flatMap { plan in plan.steps.last { model.stepChat($0, of: plan) != nil }.flatMap { model.stepChat($0, of: plan)?.id } },
            planID: planKey)) != nil else { return }
        enrich(key, title: (before ?? plan)?.title ?? title, chats: chat.map { [$0] } ?? (before ?? plan).map { plan in plan.steps.compactMap { model.stepChat($0, of: plan) } } ?? [])
    }

    /// The chat before the plan asks the user something for a long time. The plan keeps its place, and nothing failed.
    private func tellLongQuestion(_ planKey: String, chatID: String, since: Date) async {
        let key = "queue-question:\(planKey):\(chatID.lowercased())"
        guard alerted[key] != since else { return }
        alerted[key] = since
        if let told = try? await model.autonomyIntake.ledger.overviewEvent(episodeKey: key), told.updatedAt >= since { return }
        guard let chat = model.chat(chatID) else { return }
        let plan = load(planKey)?.title ?? planKey
        await model.autonomyIntake.recordOverviewEvent(.init(
            episodeKey: key, kind: .queueWaiting, tone: .info, title: L10n.text("План «\(plan)» ждёт твоего ответа", "The plan \"\(plan)\" waits for your answer"),
            detail: L10n.text("Чат «\(chat.title)» ждёт ответа больше 2 часов. План останется в очереди и запустится после этого чата.",
                              "The chat \"\(chat.title)\" has waited for an answer for more than 2 hours. The plan stays in the queue and starts after this chat."),
            projectID: chat.projectID, chatID: chat.id, planID: planKey))
        model.mobileRemote.requestPublication(immediate: true)
    }

    /// Closes the alerts whose plan is no longer stopped or waiting for that reason.
    private func settleEvents() {
        let now = model.coordinatorAutomation.clock()
        for event in model.autonomyIntake.unsettledOverviewEvents where event.kind == .queueBlocked {
            guard let planID = event.planID, let reason = event.episodeKey.split(separator: ":").last else { continue }
            let planKey = planID.lowercased(), control = model.handoffPlanControl(for: planKey), plan = model.handoffPlan(id: planKey)
            let isOver = control.isWithdrawn || control.finishedAt != nil
                || plan?.unhandledReplacement(control: control) != nil || plan?.isFinished(control: control) == true
            let isUncertain = reason == HandoffPlanPauseReason.uncertainLaunch.rawValue
            let holds = isUncertain && control.stepLaunchStates.values.contains(.uncertain)
                || control.pausedReason?.rawValue == String(reason)
                    && (control.pausedReason?.isAutoResumableByQueue != true || ((control.queueState != nil || control.autoAdvanceEnabled) && control.isLongQueueWait(now: now)))
            guard isOver || !holds else { continue }
            alerted[event.episodeKey] = nil
            model.autonomyIntake.resolveOverviewEvent(id: event.id)
        }
        for event in model.autonomyIntake.overviewEvents where event.resolvedAt == nil && event.kind == .queueWaiting {
            guard let planID = event.planID else { continue }
            let planKey = planID.lowercased(), control = model.handoffPlanControl(for: planKey), plan = model.handoffPlan(id: planKey)
            let isOver = control.isWithdrawn || control.finishedAt != nil
                || plan?.unhandledReplacement(control: control) != nil || plan?.isFinished(control: control) == true
            let sameChat = event.chatID == nil || control.queuedAfterChatID == event.chatID
            let asking: Bool = if !isOver, sameChat, control.queueState == .waiting, case .asking = predecessor(of: planKey) { true } else { false }
            guard !asking else { continue }
            alerted[event.episodeKey] = nil
            model.autonomyIntake.resolveOverviewEvent(id: event.id)
        }
    }

    /// The daily limit of launches without the user is reached (`AutonomyQueueBudget.takeDailyLimitNotice` allows one notice a day).
    func tellDailyLimit() {
        let text = L10n.text("За сутки без тебя запущено \(AutonomyQueueBudget.perDay) задач, это предел. Новые запуски ждут. Проверь, не повторяется ли одна и та же работа.",
                             "\(AutonomyQueueBudget.perDay) tasks started without you within a day, which is the limit. New launches wait. Check that the same work is not repeating.")
        AppLog.lifecycle.notice("The daily limit of launches without the user is reached")
        Task { [model] in
            await model.autonomyIntake.recordOverviewEvent(.init(
                episodeKey: "queue-daily-limit", kind: .dailyLimit, tone: .warning, title: L10n.text("Дневной предел запусков достигнут", "The daily launch limit is reached"), detail: text))
            model.refreshDockBadge()
            model.mobileRemote.requestPublication(immediate: true)
        }
    }

    nonisolated static func alertTitle(plan: String, reason: HandoffPlanPauseReason, language: AppLanguage = L10n.language) -> String {
        reason.isAutoResumableByQueue ? L10n.text("План «\(plan)» долго ждёт", "The plan \"\(plan)\" has waited for long", language: language)
            : reason == .uncertainLaunch ? L10n.text("Запуск плана «\(plan)» не подтверждён", "The launch of the plan \"\(plan)\" is not confirmed", language: language)
            : L10n.text("План «\(plan)» не запущен из очереди", "The plan \"\(plan)\" did not start from the queue", language: language)
    }
    nonisolated static func alertText(plan: String, predecessor: String?, chat: String? = nil, reason: HandoffPlanPauseReason, detail: String?, language: AppLanguage = L10n.language) -> String {
        let cause = detail ?? reason.localizedDescription(language: language)
        var lines = [reason.isAutoResumableByQueue
            ? L10n.text("План «\(plan)» ждёт уже больше 45 минут. \(cause)", "The plan \"\(plan)\" has waited for more than 45 minutes. \(cause)", language: language)
            : reason == .uncertainLaunch
            ? L10n.text("Запуск плана «\(plan)» из очереди не подтверждён. Проверь список чатов перед повтором.",
                        "The launch of the queued plan \"\(plan)\" is not confirmed. Check the chat list before another try.", language: language)
            : L10n.text("План «\(plan)» не запущен из очереди. \(cause)", "The plan \"\(plan)\" did not start from the queue. \(cause)", language: language)]
        if let predecessor { lines.append(L10n.text("Предыдущий план: «\(predecessor)».", "The previous plan: \"\(predecessor)\".", language: language)) }
        if let chat { lines.append(L10n.text("Предыдущий чат: «\(chat)».", "The previous chat: \"\(chat)\".", language: language)) }
        return lines.joined(separator: "\n")
    }

    /// Second part, when autonomy, budget and quota allow it: a model without tools adds what `chats` ended with.
    private func enrich(_ episodeKey: String, title: String, chats: [Chat]) {
        guard !chats.isEmpty, (model.state.coordinatorWakeupBudget ?? .init()).allows(.planQueueAlert, now: Date()) else { return }
        let previous = enrichment
        enrichment = Task { [model] in
            await previous?.value
            let queue = model.planQueue
            do {
                guard !Task.isCancelled, let own = model.coordinator.chat else { return }
                var targets: [WorkspaceModel.TurnTriageTarget] = []
                for target in model.turnTriageTargets(for: own)
                where await model.freshCoordinatorQuota(target.connection, model: target.model, now: Date()) == .allowed { targets.append(target) }
                guard !Task.isCancelled, model.state.isCoordinatorAutonomyEnabled, !targets.isEmpty,
                      model.consumeCoordinatorBudget(.planQueueAlert, now: Date()) else { return }
                let input = try CoordinatorDigest.encode(title: title, chats: chats.map(model.coordinatorDigestResult))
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
                await model.autonomyIntake.commit { try await $0.appendOverviewEventDetail(episodeKey: episodeKey, text) }
            } catch {
                AppLog.lifecycle.warning("Queue alert stays without details: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

// MARK: - Place in the queue

/// What a queued plan waits for; kept over a new approval, which clears the queue fields.
struct HandoffPlanQueuePlace: Equatable {
    /// At most one of the two is set; neither for a plan that waited only for a restart.
    var afterPlanID: String?
    var afterChatID: String?
    var projectID: UUID
    var queuedAt: Date
    var autoAdvance: Bool
    var coordinatorChatID: String?
    var userPriority = false
}

extension HandoffPlanControl {
    var queuePlace: HandoffPlanQueuePlace? {
        guard queueState != nil, let queuedForProjectID else { return nil }
        return .init(afterPlanID: queuedAfterPlanID, afterChatID: queuedAfterChatID, projectID: queuedForProjectID, queuedAt: queuedAt ?? .distantPast, autoAdvance: queuedAutoAdvance == true,
                     coordinatorChatID: queuedByCoordinatorChatID, userPriority: isUserPriority)
    }
    /// In the queue without work in front of it: the plan waited only for a restart.
    var waitsForNothing: Bool { queueState != nil && queuedAfterPlanID == nil && queuedAfterChatID == nil }
    mutating func joinQueue(_ place: HandoffPlanQueuePlace) {
        queueState = .waiting
        queuedAfterPlanID = place.afterPlanID; queuedAfterChatID = place.afterChatID; userPriority = place.userPriority; queuedForProjectID = place.projectID; queuedAt = place.queuedAt
        queuedAutoAdvance = place.autoAdvance; queuedByCoordinatorChatID = place.coordinatorChatID
        queuedEligibleSince = nil; queuedLaunchClaimID = nil
        clearTransientWait()
        coordinatorManagedAutoAdvance = true
        pausedReason = .queuedWaiting
    }
    /// Auto-advance stays only when it was asked for with the queue.
    mutating func leaveQueue() {
        if queueState != nil, queuedAutoAdvance != true { autoAdvanceEnabled = false; coordinatorManagedAutoAdvance = nil }
        queueState = nil; queuedAfterPlanID = nil; queuedAfterChatID = nil; queuedForProjectID = nil; queuedAt = nil; queuedEligibleSince = nil
        queuedAutoAdvance = nil; queuedByCoordinatorChatID = nil; queuedLaunchClaimID = nil
        clearTransientWait()
        switch pausedReason {
        case .queuedWaiting, .queuedPredecessorFailed, .queuedExpired, .queuedQuotaWait, .queuedCapacityWait, .yieldedToUser, .ambiguousPromotedPlans: pausedReason = nil
        default: break
        }
    }
    mutating func clearTransientWait() { resumeAfter = nil; transientWaitSince = nil; quotaUnknownSince = nil }

    /// In the queue or in a wait that ends by itself, with nothing for the user to do yet.
    var isQuietlyQueued: Bool {
        guard !isWithdrawn, finishedAt == nil else { return false }
        if queueState != nil { return pausedReason == .queuedWaiting || pausedReason?.isAutoResumableByQueue == true }
        return autoAdvanceEnabled && pausedReason?.isAutoResumableByQueue == true
    }
    /// A plan that gave way to the user's own work is no trouble, however long that work takes.
    func isLongQueueWait(now: Date) -> Bool {
        guard pausedReason?.isAutoResumableByQueue == true, pausedReason != .yieldedToUser, let transientWaitSince else { return false }
        return now.timeIntervalSince(transientWaitSince) >= AutonomyPlanQueueReconciler.waitAlertDelay
    }
    /// The queue cannot go on with the plan without the user.
    func needsUserInQueue(now: Date) -> Bool {
        guard !isWithdrawn, finishedAt == nil, let pausedReason else { return false }
        if pausedReason.isAutoResumableByQueue {
            guard queueState != nil || autoAdvanceEnabled else { return false }
            return isLongQueueWait(now: now)
        }
        return queueState != nil && pausedReason != .queuedWaiting && pausedReason != .coordinatorMandatePaused
    }
}

@MainActor extension WorkspaceModel {
    /// A new launch would be cut off by the restart.
    var isRestartPending: Bool { restartRequested || !restartWaitingChatIDs.isEmpty }

    func deferredCoordinatorCardLaunch(_ proposalID: String) -> DeferredCoordinatorCardLaunch? {
        state.deferredCoordinatorCardLaunches?.first { $0.proposalID == proposalID }
    }
    func mutateDeferredCoordinatorCardLaunch(_ proposalID: String, _ body: (inout DeferredCoordinatorCardLaunch) -> Void) {
        guard let index = state.deferredCoordinatorCardLaunches?.firstIndex(where: { $0.proposalID == proposalID }) else { return }
        body(&state.deferredCoordinatorCardLaunches![index])
    }
    /// Returns whether the card waited; the caller saves the state.
    @discardableResult func clearDeferredCoordinatorCardLaunch(_ proposalID: String) -> Bool {
        guard deferredCoordinatorCardLaunch(proposalID) != nil else { return false }
        let left = (state.deferredCoordinatorCardLaunches ?? []).filter { $0.proposalID != proposalID }
        state.deferredCoordinatorCardLaunches = left.isEmpty ? nil : left
        return true
    }
    /// The app still owns the launch of this card: the user neither closed nor launched it, nor turned launches off, since the claim.
    func holdsDeferredCardClaim(_ claim: String, proposalID: String) -> Bool {
        deferredCoordinatorCardLaunch(proposalID)?.claimID == claim && state.coordinatorMayLaunch && !shuttingDown && !restartRequested
    }

    /// The queue still owns this launch: nobody took the plan out, paused it or turned launches off since the claim.
    func holdsQueueClaim(_ claim: String, planID: String) -> Bool {
        let control = handoffPlanControl(for: planID)
        return control.queuedLaunchClaimID == claim && control.queueState == .waiting && control.pausedReason == .queuedWaiting && !control.isWithdrawn
            && state.coordinatorMayLaunch && !shuttingDown && !restartRequested
    }

    /// The user leads this chat: neither a routine, a repair, a backlog run, an integrator nor a step of a background plan.
    func isUserWork(_ chat: Chat) -> Bool {
        guard !chat.isArchived, !chat.isCoordinator, !chat.isWakeupAudit, chat.autonomyIncidentID == nil else { return false }
        if chat.isScheduledRecord || chat.scheduledJobID != nil || chat.overviewHandler == true || chat.autonomyBacklogItemKey != nil || chat.isBatchIntegrator { return chat.userJoined == true }
        guard let planID = chat.handoffPlanRef?.planID else { return true }
        let control = handoffPlanControl(for: planID)
        return control.userPriority ?? (control.coordinatorManagedAutoAdvance != true)
    }

    /// Plans that wait for the user because the queue cannot go on.
    var queueBlockedHandoffPlans: [HandoffPlan] {
        let now = Date()
        let keys = Set((state.handoffPlanControls ?? [:]).filter { $0.value.needsUserInQueue(now: now) }.map { $0.key.lowercased() })
        guard !keys.isEmpty else { return [] }
        return handoffPlans.filter { plan in
            let key = plan.id.lowercased()
            guard keys.contains(key) else { return false }
            let control = handoffPlanControl(for: key)
            guard plan.unhandledReplacement(control: control) == nil, !plan.isFinished(control: control) else { return false }
            return control.queueState != nil || plan.steps.contains { isStartedStep($0, of: plan) }
        }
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
