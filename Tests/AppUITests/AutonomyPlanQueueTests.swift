import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// Plan A ran in chat "a", which has a worktree branch; plan B waits behind it.
@MainActor private struct QueueFixture {
    let plans: CoordinatorPlanFixture
    var base: CoordinatorAutomationFixture { plans.base }
    var model: WorkspaceModel { plans.model }
    var queue: AutonomyPlanQueueReconciler { model.planQueue }

    init() async throws {
        plans = try await CoordinatorPlanFixture()
        queue.settleDelay = .zero
        queue.safetyInterval = .seconds(3600)
        queue.isMerged = { _, _ in true }
        await model.coordinator.load()
    }
    func start() async throws {
        queue.start()
        try await base.eventually { queue.isReady }
        await queue.settled()
    }
    func reconcile() async { queue.reconcile(); await queue.settled() }

    /// Its only step ran in chat "a".
    func previous(done: Bool, result: HandoffPlanStepResult? = nil, project: Project? = nil) throws -> HandoffPlan {
        let project = project ?? base.project
        var step = HandoffPlanStep(title: "First", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do it", status: done ? .completed : .staged)
        step.result = result
        if done { step.completedByChatID = "a" }
        let plan = HandoffPlan(sourceChatID: "boss", title: "Plan A", steps: [step])
        model.mutateHandoffPlanControl(for: plan.id) { $0.stepLaunchStates[step.id] = .launched; $0.stepChatIDs[step.id] = "a" }
        try plans.write(plan)
        return plan
    }
    func finish(_ plan: HandoffPlan, chatID: String = "a", result: HandoffPlanStepResult? = nil) throws {
        var plan = plan
        for index in plan.steps.indices { plan.steps[index].status = .completed; plan.steps[index].completedByChatID = chatID; plan.steps[index].result = result }
        model.runs[chatID] = nil
        try base.change(chatID) { $0.lastTurnOutcome = .completed }
        try plans.write(plan)
    }
    func plan(_ title: String, steps: Int = 1, project: Project? = nil, change: (inout HandoffPlan) -> Void = { _ in }) throws -> HandoffPlan {
        let project = project ?? base.project
        var plan = HandoffPlan(sourceChatID: "boss", title: title, steps: (1...steps).map {
            HandoffPlanStep(title: "\(title) \($0)", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do \($0)", status: $0 == 1 ? .staged : .pending)
        })
        change(&plan)
        try plans.write(plan)
        return plan
    }
    @discardableResult func enqueue(_ plan: HandoffPlan, after previous: HandoffPlan, autoAdvance: Bool? = nil) async -> CoordinatorChatControlReply {
        await plans.ask(.queuePlan, plan: plan) { $0.afterPlanID = previous.id; $0.autoAdvance = autoAdvance }
    }
    /// Plan B in the queue behind plan A.
    func queued(done: Bool = false, result: HandoffPlanStepResult? = nil) async throws -> (a: HandoffPlan, b: HandoffPlan) {
        let a = try previous(done: done, result: result), b = try plan("Plan B")
        let reply = await enqueue(b, after: a)
        #expect(reply.status == .done, "\(reply.message)")
        return (a, b)
    }
    func control(_ plan: HandoffPlan) -> HandoffPlanControl { plans.control(plan) }
    func chat(of plan: HandoffPlan) -> Chat? { plans.launched.first { $0.handoffPlanRef?.planID == plan.id } }
    func events() async -> [OverviewAutonomyEvent] { (try? await model.autonomyIntake.ledger.recentOverviewEvents(limit: 100)) ?? [] }
    func alerts() async -> [OverviewAutonomyEvent] { await events().filter { $0.episodeKey.hasPrefix("queue:") } }
    /// Plan B in the queue behind chat "a", where nobody wrote for `quiet`.
    func queuedBehindChat(quiet: TimeInterval = 660) async throws -> HandoffPlan {
        try base.change("a") { $0.updated = Date().addingTimeInterval(-quiet) }
        let b = try plan("Plan B"), reply = await enqueue(b, afterChat: "a")
        #expect(reply.status == .done, "\(reply.message)")
        return b
    }
    @discardableResult func enqueue(_ plan: HandoffPlan, afterChat chatID: String, priority: String? = nil) async -> CoordinatorChatControlReply {
        await plans.ask(.queuePlan, plan: plan) { $0.afterChatID = chatID; $0.priority = priority }
    }
    func work(in chatID: String, _ works: Bool = true) { model.runs[chatID] = works ? ChatRunState(running: true, turnID: "own", queuePaused: false) : nil }
    func attempts(_ plan: HandoffPlan) async throws -> Int { try await model.autonomyIntake.ledger.launchAttemptCount(planID: plan.id, stepID: plan.steps[0].id) }
    func giveWorktree(_ chatID: String = "a", path: String = "/tmp/none", branch: String = "work/a") throws {
        try base.change(chatID) { $0.worktree = .init(path: path, branch: branch) }
    }
    func isFree(_ plan: HandoffPlan) -> Bool { control(plan).stepLaunchStates.isEmpty && control(plan).queuedLaunchClaimID == nil && chat(of: plan) == nil }
    func addProject(_ name: String) throws -> Project {
        let folder = base.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var project = Project(path: folder.path)
        project.chatRoleID = AgentRoleID.developer
        model.state.projects.append(project)
        return project
    }
}

@Suite @MainActor struct AutonomyPlanQueueTests {
    // MARK: Start after the predecessor

    @Test func aPlanStartsWhenThePlanBeforeItEnds() async throws {
        let fixture = try await QueueFixture(), (a, b) = try await fixture.queued()
        let control = fixture.control(b), approved = try #require(control.approvedSteps[b.steps[0].id]), loaded = try fixture.plans.load(b)
        #expect(control.queueState == .waiting && control.pausedReason == .queuedWaiting && control.queuedAfterPlanID == a.id && control.queuedForProjectID == fixture.base.project.id)
        #expect(control.queuedAt != nil && control.queuedEligibleSince == nil && control.queuedByCoordinatorChatID == "boss" && control.coordinatorManagedAutoAdvance == true)
        #expect(approved.allowedRoutes?.count == 1 && control.planImmutableDigest == HandoffPlanAutoAdvance.planImmutableDigest(for: loaded))
        try await fixture.start()
        #expect(fixture.isFree(b) && fixture.control(b).queuedEligibleSince == nil)

        try fixture.finish(a)
        await fixture.model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: "a", status: .completed, hasError: false, wasStopped: false)
        await fixture.queue.settled()
        let chat = try #require(fixture.chat(of: b)), after = fixture.control(b)
        #expect(chat.isLaunchedByCoordinator && after.stepLaunchStates[b.steps[0].id] == .launched)
        #expect(after.queueState == nil && after.queuedLaunchClaimID == nil && after.queuedAfterPlanID == nil && after.pausedReason == nil && after.autoAdvanceEnabled)
        #expect(try await fixture.attempts(b) == 1 && fixture.plans.autoLaunchesLeft() == 29 && fixture.plans.launchesLeft() == 10)
        let row = try #require(try await fixture.plans.ledger("autonomyPlanQueueLaunched").first)
        #expect(row.source == "autonomy" && row.tool == "autonomy_plan_queue")
        #expect(fixture.plans.actions.map(\.kind) == [.queuePlan, .launchPlan] && fixture.plans.actions.last?.mode == .autonomous)
        #expect(await fixture.alerts().isEmpty)
        await fixture.base.remove()
    }

    @Test func autoAdvanceStaysOnOnlyWhenAskedFor() async throws {
        let fixture = try await QueueFixture(), a = try fixture.previous(done: true), b = try fixture.plan("Plan B", steps: 2)
        #expect(await fixture.enqueue(b, after: a, autoAdvance: true).status == .done)
        try await fixture.start()
        let control = fixture.control(b)
        #expect(fixture.chat(of: b) != nil && control.autoAdvanceEnabled && control.coordinatorManagedAutoAdvance == true && control.pausedReason == nil && control.approvedSteps.count == 2)
        await fixture.base.remove()
    }

    @Test func nothingStartsBeforeTheAppHasSettled() async throws {
        let fixture = try await QueueFixture(), (_, b) = try await fixture.queued(done: true)
        fixture.queue.settleDelay = .seconds(3600)
        fixture.queue.start()
        await fixture.reconcile()
        #expect(!fixture.queue.isReady && fixture.isFree(b) && fixture.control(b).queuedEligibleSince == nil)
        await fixture.base.remove()
    }

    @Test func aProjectRunsOnePlanAtATimeInQueueOrder() async throws {
        let fixture = try await QueueFixture(), a = try fixture.previous(done: false), b = try fixture.plan("Plan B"), c = try fixture.plan("Plan C")
        #expect(await fixture.enqueue(b, after: a).status == .done)
        #expect(await fixture.enqueue(c, after: a).status == .done)
        try fixture.finish(a)
        try await fixture.start()
        let first = try #require(fixture.chat(of: b))
        #expect(fixture.isFree(c) && fixture.control(c).pausedReason == .queuedWaiting)
        await fixture.reconcile()
        #expect(fixture.isFree(c))
        try fixture.finish(b, chatID: first.id)
        await fixture.reconcile()
        #expect(fixture.chat(of: c) != nil && fixture.plans.launched.count == 2)
        await fixture.base.remove()
    }

    @Test func projectsRunSideBySideWithinTheSlots() async throws {
        let fixture = try await QueueFixture()
        fixture.model.state.maxConcurrentAutonomousWorkers = 3
        var waiting: [HandoffPlan] = []
        for name in ["One", "Two", "Three", "Four"] {
            let project = try fixture.addProject(name), a = try fixture.previous(done: true, project: project), b = try fixture.plan("After " + name, project: project)
            let reply = await fixture.enqueue(b, after: a)
            #expect(reply.status == .done, "\(reply.message)")
            waiting.append(b)
        }
        try await fixture.start()
        #expect(waiting.map { fixture.chat(of: $0) != nil } == [true, true, true, false])
        let last = waiting[3]
        #expect(fixture.control(last).pausedReason == .queuedCapacityWait && fixture.control(last).queueState == .waiting && fixture.control(last).transientWaitSince != nil)

        try fixture.finish(waiting[0], chatID: try #require(fixture.chat(of: waiting[0])).id)
        await fixture.reconcile()
        #expect(fixture.chat(of: last) != nil && fixture.control(last).transientWaitSince == nil)
        await fixture.base.remove()
    }

    @Test func onlyAPlanThatCouldStartKeepsASlotFreeAndNotForLong() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, queue = fixture.queue, a = try fixture.previous(done: false)
        let b = try fixture.plan("Plan B"), c = try fixture.plan("Plan C"), now = Date()
        #expect(await fixture.enqueue(b, after: a).status == .done)
        #expect(await fixture.enqueue(c, after: a).status == .done)
        // Every slot is taken, so nothing starts by itself.
        model.state.maxConcurrentAutonomousWorkers = 1
        model.coordinatorAutomation.launchingCards.insert("other")
        #expect(queue.readyLaunchablePlanDemand(now: now) == 0)
        try await fixture.start()
        #expect(queue.readyLaunchablePlanDemand(now: now) == 0)
        try fixture.finish(a)
        await fixture.reconcile()
        // One project runs one plan at a time.
        #expect(fixture.isFree(b) && fixture.isFree(c) && queue.readyLaunchablePlanDemand(now: now) == 1)
        #expect(queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(89)) == 1 && queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(90)) == 0)
        #expect(!queue.isReconciling)

        // A plan that could not start for a while gets a new reservation.
        let other = try fixture.plan("Other")
        model.mutateHandoffPlanControl(for: other.id) { $0.stepLaunchStates[other.steps[0].id] = .preparing }
        #expect(queue.readyLaunchablePlanDemand(now: now) == 0)
        model.mutateHandoffPlanControl(for: other.id) { $0.stepLaunchStates = [:] }
        #expect(queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(100)) == 1)
        for plan in [b, c] { model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .queuedQuotaWait, resumeAfter: now.addingTimeInterval(200)) }
        #expect(queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(100)) == 0 && queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(201)) == 1)
        await fixture.base.remove()
    }

    @Test func queuedCapacityWaitGetsAFreshSlotReservationAfterCapacityClears() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, queue = fixture.queue, a = try fixture.previous(done: true)
        let b = try fixture.plan("Plan B"), now = Date()
        #expect(await fixture.enqueue(b, after: a).status == .done)
        model.state.maxConcurrentAutonomousWorkers = 1
        model.coordinatorAutomation.launchingCards.insert("other")
        try await fixture.start()
        #expect(fixture.control(b).pausedReason == .queuedCapacityWait)

        // Expire the reservation window, then reset it as the backlog executor does while no slot is free.
        #expect(queue.readyLaunchablePlanDemand(now: now) == 1)
        #expect(queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(95)) == 0)
        queue.resetSlotReservations()
        #expect(queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(120)) == 1)

        // Reconciling while all slots are still occupied also clears a stale reservation for the waiting plan.
        #expect(queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(220)) == 0)
        await fixture.reconcile()
        #expect(queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(220)) == 1)

        // An already-started plan waiting on capacity also reserves a slot.
        let otherProject = try fixture.addProject("Other"), active = try fixture.plan("Active", project: otherProject)
        model.mutateHandoffPlanControl(for: active.id) {
            $0.autoAdvanceEnabled = true
            $0.pausedReason = .queuedCapacityWait
        }
        #expect(queue.readyLaunchablePlanDemand(now: now.addingTimeInterval(220)) == 2)
        await fixture.base.remove()
    }

    // MARK: Claim

    enum Drift: CaseIterable { case dequeued, userPaused, cancelled, switchOff, edited, predecessorChanged, projectTaken }

    @Test(arguments: Drift.allCases) func theClaimIsSavedFirstAndRolledBackOnAnyChange(_ drift: Drift) async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, b) = try await fixture.queued(done: true)
        try fixture.giveWorktree()
        var saved: HandoffPlanControl?
        fixture.queue.isMerged = { _, _ in
            saved = try? await model.store.load().handoffPlanControls?[b.id]
            switch drift {
            case .dequeued: model.dequeueHandoffPlan(b.id)
            case .userPaused: model.pauseHandoffPlanAutoAdvance(planID: b.id, reason: .userPaused)
            case .cancelled: model.cancelHandoffPlan(b.id)
            case .switchOff: model.setCoordinatorLaunchMandateEnabled(false)
            case .edited: var plan = b; plan.steps[0].prompt = "Something else"; try? fixture.plans.write(plan)
            case .predecessorChanged: try? fixture.finish(a, result: .notDone)
            case .projectTaken:
                if let other = try? fixture.plan("Other") { model.mutateHandoffPlanControl(for: other.id) { $0.stepLaunchStates[other.steps[0].id] = .preparing } }
            }
            return true
        }
        try await fixture.start()
        #expect(saved?.stepLaunchStates[b.steps[0].id] == .preparing && saved?.queuedLaunchClaimID != nil && saved?.queueState == .waiting)
        #expect(fixture.isFree(b) && fixture.plans.launched.isEmpty)
        #expect(try await fixture.attempts(b) == 0 && fixture.plans.autoLaunchesLeft() == 30)
        let control = fixture.control(b)
        switch drift {
        case .dequeued: #expect(control.queueState == nil && !control.autoAdvanceEnabled)
        case .userPaused: #expect(control.queueState == nil && control.pausedReason == .userPaused)
        case .cancelled: #expect(control.queueState == nil && control.cancelledAt != nil)
        case .switchOff: #expect(control.queueState == .waiting && control.pausedReason == .coordinatorMandatePaused)
        case .edited: #expect(control.queueState == .waiting && control.pausedReason == .planModified)
        case .predecessorChanged: #expect(control.queueState == .predecessorFailed && control.pausedReason == .queuedPredecessorFailed)
        case .projectTaken: #expect(control.queueState == .waiting && control.pausedReason == .queuedWaiting)
        }
        await fixture.base.remove()
    }

    @Test func aClaimLeftByACrashCostsOneAttempt() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (_, b) = try await fixture.queued()
        func crash() { model.mutateHandoffPlanControl(for: b.id) { $0.queuedLaunchClaimID = "old"; $0.stepLaunchStates[b.steps[0].id] = .preparing } }
        crash()
        model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [])
        #expect(fixture.control(b).pausedReason == .queuedWaiting)
        try await fixture.start()
        #expect(fixture.isFree(b) && fixture.control(b).queueState == .waiting && fixture.control(b).pausedReason == .queuedWaiting)
        #expect(try await fixture.attempts(b) == 1)

        fixture.queue.stop()
        crash()
        try await fixture.start()
        #expect(try await fixture.attempts(b) == 2)
        #expect(fixture.isFree(b) && fixture.control(b).pausedReason == .coordinatorGuardrailBlocked && fixture.control(b).pausedDetail != nil)
        #expect(await fixture.alerts().count == 1)
        await fixture.base.remove()
    }

    @Test(arguments: [HandoffPlanPauseReason.queuedWaiting, .queuedQuotaWait, .queuedCapacityWait]) func aRestartKeepsThePlaceInTheQueue(_ reason: HandoffPlanPauseReason) async throws {
        let fixture = try await QueueFixture(), (_, b) = try await fixture.queued()
        if reason != .queuedWaiting { fixture.model.pauseHandoffPlanAutoAdvance(planID: b.id, reason: reason) }
        let before = fixture.control(b)
        fixture.model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [])
        #expect(fixture.control(b) == before && before.pausedReason == reason)
        await fixture.base.remove()
    }

    @Test(arguments: [true, false]) func theReplyNamesTheRequestedAutoAdvanceAndAPlannedRestartKeepsIt(_ autoAdvance: Bool) async throws {
        let fixture = try await QueueFixture(), model = fixture.model, a = try fixture.previous(done: false), b = try fixture.plan("Plan B", steps: 2)
        let reply = await fixture.enqueue(b, after: a, autoAdvance: autoAdvance)
        #expect(reply.status == .done && reply.autoAdvanceEnabled == autoAdvance, "\(reply.message)")
        let again = await fixture.enqueue(b, after: a, autoAdvance: autoAdvance)
        #expect(again.status == .unchanged && again.autoAdvanceEnabled == autoAdvance)

        let before = fixture.control(b), intentURL = fixture.base.root.appendingPathComponent("intent.json")
        try PlannedRestartIntent(kind: .plannedRestart, recordedAt: Date(), activeAutoAdvancePlanIDs: model.activeAutoAdvancePlanIDsForPlannedRestart()).save(to: intentURL)
        model.recoverHandoffPlansForBoot(continuationURL: fixture.base.root.appendingPathComponent("none.json"), intentURL: intentURL)
        #expect(fixture.control(b) == before && before.queuedAutoAdvance == autoAdvance)

        try fixture.finish(a)
        try await fixture.start()
        #expect(fixture.chat(of: b) != nil && fixture.control(b).autoAdvanceEnabled == autoAdvance && fixture.control(b).pausedReason == nil)
        // The started plan is an active one now, and the next planned restart keeps it too.
        #expect(model.activeAutoAdvancePlanIDsForPlannedRestart() == (autoAdvance ? [b.id] : []))
        try PlannedRestartIntent(kind: .plannedRestart, recordedAt: Date(), activeAutoAdvancePlanIDs: model.activeAutoAdvancePlanIDsForPlannedRestart()).save(to: intentURL)
        model.recoverHandoffPlansForBoot(continuationURL: fixture.base.root.appendingPathComponent("none.json"), intentURL: intentURL)
        #expect(fixture.control(b).autoAdvanceEnabled == autoAdvance && fixture.control(b).pausedReason == nil)
        await fixture.base.remove()
    }

    // MARK: Launches that waited for a restart

    @Test func aCardStartsOnceAfterTheRestart() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, card = try fixture.plans.card()
        model.restartRequested = true
        #expect(await fixture.plans.ask(.launchHandoff) { $0.proposalID = card.id }.status == .queued)
        try await fixture.start()
        #expect(fixture.plans.launched.isEmpty && model.state.deferredCoordinatorCardLaunches?.count == 1)

        model.restartRequested = false
        await fixture.reconcile()
        await fixture.reconcile()
        let chat = try #require(fixture.plans.launched.first)
        #expect(fixture.plans.launched.count == 1 && chat.title == card.title && chat.handoffParentChatID == "boss")
        #expect(model.state.deferredCoordinatorCardLaunches == nil && !model.handoffProposals.contains { $0.id == card.id })
        #expect(try await model.store.load().deferredCoordinatorCardLaunches == nil)
        #expect(fixture.plans.autoLaunchesLeft() == 29 && fixture.plans.launchesLeft() == 10)
        #expect(fixture.plans.actions.map(\.outcome) == [.queued, .done] && fixture.plans.actions.last?.chatID == chat.id)
        #expect(try await fixture.plans.ledger("autonomyPlanQueueLaunched").map(\.target) == [card.id])
        await fixture.base.remove()
    }

    @Test func anInterruptedLaunchOfACardIsNeverRepeated() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, card = try fixture.plans.card()
        model.restartRequested = true
        #expect(await fixture.plans.ask(.launchHandoff) { $0.proposalID = card.id }.status == .queued)
        model.mutateDeferredCoordinatorCardLaunch(card.id) { $0.claimID = "old" }
        model.restartRequested = false
        try await fixture.start()
        #expect(fixture.plans.launched.isEmpty && model.state.deferredCoordinatorCardLaunches == nil)
        #expect(model.handoffProposals.contains { $0.id == card.id } && fixture.plans.actions.last?.outcome == .uncertain)
        await fixture.base.remove()
    }

    enum CardChange: CaseIterable { case edited, roleChanged, lowQuota }

    @Test(arguments: CardChange.allCases) func aCardIsCheckedAgainAfterTheRestart(_ change: CardChange) async throws {
        let fixture = try await QueueFixture(), model = fixture.model, card = try fixture.plans.card()
        model.restartRequested = true
        #expect(await fixture.plans.ask(.launchHandoff) { $0.proposalID = card.id }.status == .queued)
        switch change {
        case .edited:
            var edited = card
            edited.prompt = "Something else"
            try HandoffProposalInbox.write(edited, directory: model.handoffProposalDirectory)
        case .roleChanged: model.state.projects[0].chatRoleID = AgentRoleID.editor
        case .lowQuota: await fixture.base.setQuota(5)
        }
        model.restartRequested = false
        try await fixture.start()
        #expect(fixture.plans.launched.isEmpty && model.handoffProposals.contains { $0.id == card.id })
        guard change == .lowQuota else {
            #expect(model.state.deferredCoordinatorCardLaunches == nil && fixture.plans.actions.last?.outcome == .failed)
            return await fixture.base.remove()
        }
        // Low quota only delays the launch.
        let waiting = try #require(model.deferredCoordinatorCardLaunch(card.id))
        #expect(waiting.claimID == nil && waiting.resumeAfter != nil)
        await fixture.base.setQuota(80)
        model.mutateDeferredCoordinatorCardLaunch(card.id) { $0.resumeAfter = nil }
        await fixture.reconcile()
        #expect(fixture.plans.launched.count == 1 && model.state.deferredCoordinatorCardLaunches == nil)
        await fixture.base.remove()
    }

    @Test func aPlanStartsOnceAfterTheRestart() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, b = try fixture.plan("Plan B", steps: 2)
        model.restartWaitingChatIDs = ["boss"]
        let reply = await fixture.plans.ask(.launchPlan, plan: b)
        #expect(reply.status == .queued && reply.autoAdvanceEnabled == true, "\(reply.message)")
        #expect(await fixture.plans.ask(.launchPlan, plan: b).status == .unchanged)
        let before = fixture.control(b)
        #expect(before.waitsForNothing && before.isUserPriority && before.pausedReason == .queuedWaiting && before.queuePlace != nil)
        model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [])
        #expect(fixture.control(b) == before)
        try await fixture.start()
        #expect(fixture.isFree(b))

        model.restartWaitingChatIDs = []
        await fixture.reconcile()
        await fixture.reconcile()
        #expect(fixture.chat(of: b) != nil && fixture.plans.launched.count == 1)
        #expect(fixture.control(b).queueState == nil && fixture.control(b).autoAdvanceEnabled && fixture.control(b).pausedReason == nil)
        #expect(await fixture.alerts().isEmpty)
        await fixture.base.remove()
    }

    @Test func aPlanIsQueuedBehindAnotherWhileARestartIsPending() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, a = try fixture.previous(done: true), b = try fixture.plan("Plan B")
        model.restartRequested = true
        #expect(await fixture.enqueue(b, after: a).status == .done)
        try await fixture.start()
        #expect(fixture.isFree(b))
        model.restartRequested = false
        await fixture.reconcile()
        #expect(fixture.chat(of: b) != nil && fixture.plans.launched.count == 1)
        await fixture.base.remove()
    }

    // MARK: Predecessor

    enum Trouble: CaseIterable { case missing, foreign, cancelled, notDone, turnFailed, paused }

    @Test(arguments: Trouble.allCases) func aFailedPredecessorStopsThePlanAndTellsOnce(_ trouble: Trouble) async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, b) = try await fixture.queued()
        try await fixture.start()
        switch trouble {
        case .missing: try FileManager.default.removeItem(at: HandoffPlanStore.planURL(id: a.id, directory: model.handoffPlansDirectory))
        case .foreign:
            let other = try fixture.addProject("Other")
            var plan = a; plan.steps[0].targetProjectID = other.id; plan.steps[0].targetProjectName = other.name
            try fixture.plans.write(plan)
        case .cancelled: model.cancelHandoffPlan(a.id)
        case .notDone: try fixture.finish(a, result: .notDone)
        case .turnFailed: try fixture.base.change("a") { $0.lastTurnOutcome = .failed; $0.lastTurnFailed = true }
        case .paused: model.mutateHandoffPlanControl(for: a.id) { $0.autoAdvanceEnabled = true; $0.pausedReason = .planModified }
        }
        await fixture.reconcile(); await fixture.reconcile()
        let control = fixture.control(b)
        #expect(control.queueState == .predecessorFailed && control.pausedReason == .queuedPredecessorFailed && control.pausedDetail != nil && fixture.isFree(b))
        let alerts = await fixture.alerts()
        #expect(alerts.count == 1 && alerts.first?.needsAttention == false && alerts.first?.kind == .queueBlocked && alerts.first?.detail?.contains("Plan B") == true && alerts.first?.planID == b.id)
        #expect(model.queueBlockedHandoffPlans.map(\.id) == [b.id])
        // Only the stopped plan waits for the user; its event informs the coordinator.
        #expect(model.overviewAutonomyDecisions.isEmpty && model.needsYouCount == model.overviewWaiting.count + 1)
        #expect(model.coordinatorQueueSnapshot().recentEvents.items.contains { $0.status == "queueBlocked" })
        let rows = try await fixture.plans.ledger("autonomyPlanQueueBlocked")
        #expect(rows.count == 1 && rows.first?.decision == .denied && rows.first?.tool == "autonomy_plan_queue" && rows.first?.source == "autonomy")

        // A blind resume is refused; taking the plan out of the queue ends the matter.
        #expect(!model.resumeHandoffPlanAutoAdvance(planID: b.id))
        #expect(await fixture.plans.ask(.resumePlan, plan: b).status == .refused)
        #expect(await fixture.plans.ask(.dequeuePlan, plan: b).status == .done)
        #expect(model.queueBlockedHandoffPlans.isEmpty && fixture.control(b).queueState == nil && fixture.control(b).pausedReason == nil)
        try await fixture.base.eventually { model.autonomyIntake.unsettledOverviewEvents.isEmpty }
        await fixture.base.remove()
    }

    /// Publishing rewrites the commits of a plan's branch, so the branch counts; the commits do only once the branch is deleted.
    @Test(arguments: [(true, false, true), (false, true, false), (nil, true, true), (nil, false, false)] as [(Bool?, Bool, Bool)])
    func thePlanBranchAnswersForItsSteps(_ branch: Bool?, _ commit: Bool, _ starts: Bool) async throws {
        let fixture = try await QueueFixture()
        var a = try fixture.previous(done: true)
        a.planBranch = "work/a"
        for index in a.steps.indices { a.steps[index].commitSHA = "abcdef1" }
        try fixture.plans.write(a)
        let b = try fixture.plan("Plan B")
        #expect(await fixture.enqueue(b, after: a).status == .done)
        try fixture.giveWorktree()
        fixture.queue.isMerged = { ref, _ in ref == "work/a" ? branch : commit }
        try await fixture.start()
        #expect((fixture.chat(of: b) != nil) == starts && (fixture.control(b).pausedReason == .unmergedWorktreeCommits) == !starts)
        await fixture.base.remove()
    }

    @Test(arguments: [false, true]) func workThatIsNotMergedStopsThePlan(_ usesWorktree: Bool) async throws {
        let fixture = try await QueueFixture(), a = try fixture.previous(done: true)
        let b = try fixture.plan("Plan B") { $0.steps[0].useWorktree = usesWorktree }
        #expect(await fixture.enqueue(b, after: a).status == .done)
        try fixture.giveWorktree()
        var asked: [String] = [], merged: Bool?
        fixture.queue.isMerged = { ref, path in asked.append(ref + " " + path); return merged }
        try await fixture.start()
        #expect(asked == ["work/a " + fixture.base.project.path])
        #expect(fixture.isFree(b) && fixture.control(b).queueState == .waiting && fixture.control(b).pausedReason == .unmergedWorktreeCommits)
        #expect(await fixture.alerts().count == 1)
        guard !usesWorktree else { return await fixture.base.remove() }

        // After the merge the user returns the plan to the queue, which checks again.
        merged = true
        #expect(await fixture.plans.ask(.resumePlan, plan: b).status == .done)
        await fixture.queue.settled()
        #expect(asked.count == 2 && fixture.chat(of: b) != nil)
        await fixture.base.remove()
    }

    @Test func gitDecidesWhetherTheWorkIsMerged() async throws {
        let fixture = try await QueueFixture(), path = fixture.base.project.path
        func git(_ arguments: String...) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", path, "-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + arguments
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            #expect(process.terminationStatus == 0, "\(arguments)")
        }
        try git("init", "-b", "main"); try git("commit", "--allow-empty", "-m", "Base")
        try git("checkout", "-b", "work/a"); try git("commit", "--allow-empty", "-m", "Work"); try git("checkout", "main")
        let queue = AutonomyPlanQueueReconciler(model: fixture.model)
        #expect(await queue.isMerged("work/a", path) == false)
        #expect(await queue.isMerged("gone", path) != true)
        try git("merge", "--ff-only", "work/a")
        #expect(await queue.isMerged("work/a", path) == true)
        await fixture.base.remove()
    }

    @Test func aPlanReadyForThreeDaysExpires() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (_, b) = try await fixture.queued(done: true)
        // Another plan holds the project.
        let other = try fixture.plan("Other")
        model.mutateHandoffPlanControl(for: other.id) { $0.stepLaunchStates[other.steps[0].id] = .preparing }
        try await fixture.start()
        let since = try #require(fixture.control(b).queuedEligibleSince)
        await fixture.reconcile()
        #expect(fixture.control(b).queuedEligibleSince == since && fixture.isFree(b))
        model.mutateHandoffPlanControl(for: b.id) { $0.queuedEligibleSince = Date().addingTimeInterval(-71.9 * 3600) }
        await fixture.reconcile()
        #expect(fixture.control(b).pausedReason == .queuedWaiting)
        model.mutateHandoffPlanControl(for: b.id) { $0.queuedEligibleSince = Date().addingTimeInterval(-72 * 3600) }
        await fixture.reconcile()
        #expect(fixture.control(b).queueState == .expired && fixture.control(b).pausedReason == .queuedExpired && fixture.isFree(b))
        #expect(await fixture.alerts().count == 1)
        #expect(try await fixture.plans.ledger("autonomyPlanQueueExpired").count == 1)
        #expect(!model.resumeHandoffPlanAutoAdvance(planID: b.id))
        #expect(await fixture.plans.ask(.resumePlan, plan: b).status == .refused)
        await fixture.base.remove()
    }

    // MARK: Waits

    @Test func aQuotaWaitEndsByItselfAndIsReportedAfter45Minutes() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (_, b) = try await fixture.queued(done: true)
        await fixture.base.setQuota(0)
        try await fixture.start()
        let since = try #require(fixture.control(b).transientWaitSince)
        #expect(fixture.control(b).pausedReason == .queuedQuotaWait && fixture.control(b).queueState == .waiting && fixture.isFree(b))
        #expect(await fixture.alerts().isEmpty && model.queueBlockedHandoffPlans.isEmpty)

        model.mutateHandoffPlanControl(for: b.id) { $0.transientWaitSince = since.addingTimeInterval(-46 * 60); $0.resumeAfter = Date().addingTimeInterval(-1) }
        await fixture.reconcile(); await fixture.reconcile()
        // No tokens at 0% quota: only the fixed text.
        #expect(await fixture.alerts().count == 1 && model.queueBlockedHandoffPlans.map(\.id) == [b.id])
        #expect(try #require(fixture.control(b).resumeAfter) > Date() && fixture.control(b).pausedReason == .queuedQuotaWait)
        // The gate is not asked again while the quota is low.
        #expect(try await fixture.plans.ledger("autonomyLaunchGateRefused").count == 1)

        await fixture.base.setQuota(80)
        model.mutateHandoffPlanControl(for: b.id) { $0.resumeAfter = Date().addingTimeInterval(-1) }
        await fixture.reconcile()
        #expect(fixture.chat(of: b) != nil && fixture.control(b).transientWaitSince == nil && model.queueBlockedHandoffPlans.isEmpty)
        await fixture.base.remove()
    }

    @Test func aWaitFollowsTheResetAndUnknownLimitsEndItAfterADay() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (_, b) = try await fixture.queued(done: true), connection = fixture.base.connection
        await fixture.base.setQuota(5)
        try await fixture.start()
        let reset = try #require(model.agentState(connection).limits?.buckets.first?.windows.first?.resetsAt)
        let resume = try #require(fixture.control(b).resumeAfter)
        #expect(fixture.control(b).pausedReason == .queuedQuotaWait && abs(resume.timeIntervalSince(reset)) < 1)
        #expect(fixture.control(b).quotaUnknownSince == nil)

        // Later nothing is known, and the launches without known limits are used up.
        for _ in 0..<3 { #expect(await model.consumeUnknownQuotaLaunch(connection, model: nil)) }
        var time = Date().addingTimeInterval(7200)
        model.coordinatorAutomation.clock = { time }
        await fixture.reconcile()
        let since = try #require(fixture.control(b).quotaUnknownSince)
        #expect(fixture.control(b).resumeAfter == since.addingTimeInterval(300) && fixture.isFree(b))
        time = since.addingTimeInterval(900)
        await fixture.reconcile()
        #expect(fixture.control(b).resumeAfter == time.addingTimeInterval(900) && fixture.control(b).quotaUnknownSince == since)
        time = since.addingTimeInterval(24 * 3600)
        await fixture.reconcile()
        #expect(fixture.control(b).pausedReason == .coordinatorGuardrailBlocked && fixture.isFree(b) && model.queueBlockedHandoffPlans.map(\.id) == [b.id])
        await fixture.base.remove()
    }

    @Test func aStartedPlanGoesOnAfterItsWaitButNeverAfterAPause() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, plan = try fixture.plans.startedPlan()
        model.handoffPlanCountdownDuration = 0.05
        #expect(await fixture.plans.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .done)
        try await fixture.start()
        for reason in [HandoffPlanPauseReason.userPaused, .coordinatorPaused, .coordinatorMandatePaused] {
            model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: reason)
            await fixture.reconcile()
            #expect(fixture.control(plan).pausedReason == reason && fixture.plans.launched.isEmpty)
        }
        model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .queuedCapacityWait)
        await fixture.reconcile()
        try await fixture.base.eventually { fixture.plans.launched.first?.handoffPlanRef?.stepID == plan.steps[1].id }
        #expect(fixture.control(plan).transientWaitSince == nil)
        await fixture.base.remove()
    }

    // MARK: Switch, pause and resume

    @Test func aSwitchKeepsThePlaceAndTurnedOnLaunchesNothing() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (_, b) = try await fixture.queued(done: true)
        let started = try fixture.plan("Started", steps: 2)
        model.mutateHandoffPlanControl(for: started.id) { $0.autoAdvanceEnabled = true; $0.coordinatorManagedAutoAdvance = true }
        model.pauseHandoffPlanAutoAdvance(planID: started.id, reason: .queuedQuotaWait)
        model.setCoordinatorLaunchMandateEnabled(false)
        #expect(fixture.control(b).pausedReason == .coordinatorMandatePaused && fixture.control(b).queueState == .waiting && fixture.control(b).queuedAfterPlanID != nil)
        #expect(fixture.control(started).pausedReason == .coordinatorMandatePaused && fixture.control(started).transientWaitSince == nil && fixture.control(started).resumeAfter == nil)
        #expect(!model.resumeHandoffPlanAutoAdvance(planID: b.id))
        #expect(fixture.control(b).pausedReason == .coordinatorMandatePaused)
        try await fixture.start()

        model.setCoordinatorLaunchMandateEnabled(true)
        await fixture.queue.settled(); await fixture.reconcile()
        #expect(fixture.isFree(b) && fixture.control(b).pausedReason == .coordinatorMandatePaused)
        fixture.queue.stop()
        #expect(model.resumeHandoffPlanAutoAdvance(planID: b.id))
        #expect(fixture.isFree(b) && fixture.control(b).pausedReason == .queuedWaiting && fixture.control(b).queueState == .waiting)
        try await fixture.start()
        #expect(fixture.chat(of: b) != nil)
        await fixture.base.remove()
    }

    @Test func aResumeAfterAChangeAsksForANewApproval() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (_, b) = try await fixture.queued()
        model.setCoordinatorLaunchMandateEnabled(false); model.setCoordinatorLaunchMandateEnabled(true)
        var plan = b; plan.steps[0].prompt = "Something else"
        try fixture.plans.write(plan)
        #expect(!model.resumeHandoffPlanAutoAdvance(planID: b.id))
        #expect(fixture.control(b).pausedReason == .planModified && fixture.control(b).queueState == .waiting)
        // The coordinator renews the approval in a user turn; the plan keeps its place.
        let at = fixture.control(b).queuedAt
        #expect(await fixture.plans.ask(.resumePlan, plan: b).status == .done)
        #expect(fixture.control(b).pausedReason == .queuedWaiting && fixture.control(b).queuedAt == at && fixture.isFree(b))
        await fixture.base.remove()
    }

    @Test func aWaitingPlanIsNotResumedAndAPauseTakesItOut() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, b) = try await fixture.queued()
        #expect(!model.resumeHandoffPlanAutoAdvance(planID: b.id))
        #expect(await fixture.plans.ask(.resumePlan, plan: b).status == .refused)
        #expect(await fixture.plans.ask(.launchPlan, plan: b).status == .refused)
        #expect(fixture.control(b).pausedReason == .queuedWaiting && fixture.isFree(b))
        #expect(await fixture.plans.ask(.pausePlan, plan: b).status == .done)
        #expect(fixture.control(b).queueState == nil && fixture.control(b).queuedAfterPlanID == nil && fixture.control(b).pausedReason == .coordinatorPaused)

        #expect(await fixture.enqueue(b, after: a).status == .done)
        #expect(await fixture.plans.ask(.dequeuePlan, plan: b).status == .done)
        #expect(await fixture.plans.ask(.dequeuePlan, plan: b).status == .unchanged)
        #expect(!fixture.control(b).autoAdvanceEnabled)
        #expect(await fixture.enqueue(b, after: a).status == .done)
        #expect(model.closeHandoffPlans([b.id]).count == 1 && fixture.control(b).queueState == nil && fixture.control(b).pausedReason == nil)
        await fixture.base.remove()
    }

    @Test func theUserCanStartAQueuedPlanAtOnce() async throws {
        // The plan keeps what its place in the queue had: it runs to its end by default, or only its first step.
        for (requested, continues) in [(nil, true), (false, false)] as [(Bool?, Bool)] {
            let fixture = try await QueueFixture(), a = try fixture.previous(done: false), b = try fixture.plan("Plan B")
            #expect(await fixture.enqueue(b, after: a, autoAdvance: requested).status == .done)
            let chat = try #require(await fixture.model.launchQueuedHandoffPlanManually(planID: b.id))
            #expect(!chat.isLaunchedByCoordinator && fixture.control(b).queueState == nil && fixture.control(b).pausedReason == nil)
            #expect(fixture.control(b).autoAdvanceEnabled == continues && fixture.plans.autoLaunchesLeft() == 30)
            await fixture.base.remove()
        }
    }

    // MARK: Alerts

    @Test func detailsFollowTheAlertOnlyWithinBudgetAndQuota() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, _) = try await fixture.queued()
        var asked: [String] = []
        fixture.queue.enrichmentOverride = { _, input in asked.append(input); return "The tests still fail." }
        try await fixture.start()
        try fixture.finish(a, result: .notDone)
        await fixture.reconcile()
        let alert = try #require(await fixture.alerts().first)
        #expect(asked.count == 1 && alert.detail?.hasSuffix("\n\nThe tests still fail.") == true && alert.detail?.contains("Plan B") == true)
        // Overview shows it; the coordinator's conversation stays clean.
        #expect(model.coordinator.transcript(of: "boss")?.items.isEmpty != false)
        #expect(try await model.store.coordinatorDigests(for: "boss").isEmpty)

        func block(_ title: String) async throws -> String {
            let before = Set(await fixture.alerts().map(\.id)), a = try fixture.previous(done: false), b = try fixture.plan(title)
            #expect(await fixture.enqueue(b, after: a).status == .done)
            try fixture.finish(a, result: .notDone)
            await fixture.reconcile()
            return try #require(await fixture.alerts().first { !before.contains($0.id) }?.detail)
        }
        await fixture.base.setQuota(9)
        #expect(try await !block("Low quota").contains("tests still fail") && asked.count == 1)
        await fixture.base.setQuota(80)
        while model.consumeCoordinatorBudget(.planQueueAlert, now: Date()) {}
        #expect(try await !block("No budget").contains("tests still fail") && asked.count == 1)
        await fixture.base.remove()
    }

    @Test func anAlertIsNotRepeatedAfterARestart() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, _) = try await fixture.queued()
        try fixture.finish(a, result: .notDone)
        try await fixture.start()
        #expect(await fixture.alerts().count == 1)
        fixture.queue.stop()
        let b = try #require(model.queueBlockedHandoffPlans.first)
        let again = AutonomyPlanQueueReconciler(model: model)
        again.settleDelay = .zero; again.safetyInterval = .seconds(3600)
        model.planQueue = again
        model.mutateHandoffPlanControl(for: b.id) { $0.queueState = .waiting; $0.pausedReason = .queuedWaiting }
        try await fixture.start()
        #expect(fixture.control(b).queueState == .predecessorFailed)
        #expect(await fixture.alerts().count == 1)
        #expect(try await fixture.plans.ledger("autonomyPlanQueueBlocked").count == 1)
        await fixture.base.remove()
    }

    @Test func alertsAndControlsAreInBothLanguages() {
        for reason in [HandoffPlanPauseReason.queuedPredecessorFailed, .queuedExpired, .unmergedWorktreeCommits, .queuedQuotaWait, .queuedCapacityWait, .uncertainLaunch] {
            let texts = [AppLanguage.russian, .english].map { AutonomyPlanQueueReconciler.alertText(plan: "B", predecessor: "A", reason: reason, detail: nil, language: $0) }
            #expect(texts[0] != texts[1] && texts[0].contains("«B»") && texts[1].contains("plan \"B\"") && texts.allSatisfy { $0.split(separator: "\n").count == 2 })
        }
    }

    @Test func aQueuedPlanIsShownAsQueued() async throws {
        let fixture = try await QueueFixture(), (_, b) = try await fixture.queued()
        let progress = try #require(OverviewPlanProgress.make(b, control: fixture.control(b), chatStates: [:], chat: { fixture.model.chat($0) }))
        #expect(progress.mode == .queued(reason: HandoffPlanPauseReason.queuedWaiting.localizedDescription()) && progress.mode.title == QueuedPlanCard.badge)
        // The place in the queue does not depend on auto-advance, and a change of it redraws the row.
        var control = fixture.control(b)
        control.autoAdvanceEnabled = false
        let manual = try #require(OverviewPlanProgress.make(b, control: control, chatStates: [:], chat: { fixture.model.chat($0) }))
        control.queuedAfterPlanID = "other"
        #expect(manual.mode == progress.mode && manual.queueState == .waiting)
        #expect(OverviewPlanProgress.make(b, control: control, chatStates: [:], chat: { fixture.model.chat($0) }) != manual)
        // A queued plan must not keep a manual "Launch chat / Needs decision" card open in the coordinator or source chat.
        #expect(fixture.model.handoffProposalsByChat["boss"]?.contains(where: { $0.planID == b.id }) != true)
        #expect(fixture.model.dequeueHandoffPlan(b.id))
        #expect(fixture.model.handoffProposalsByChat["boss"]?.contains(where: { $0.planID == b.id }) == true)
        await fixture.base.remove()
    }

    @Test(arguments: [true, false]) func aPlanBehindAClosedOneIsReleasedWhileLaunchesAreOff(_ cancels: Bool) async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, b) = try await fixture.queued()
        try await fixture.start()
        model.setCoordinatorLaunchMandateEnabled(false)
        await fixture.reconcile()
        #expect(fixture.control(b).queueState == .waiting && fixture.control(b).pausedReason == .coordinatorMandatePaused)
        if cancels { model.cancelHandoffPlan(a.id) } else { model.mutateHandoffPlanControl(for: a.id) { $0.closedAt = Date() }; model.planQueue.reconcile() }
        await fixture.queue.settled()
        #expect(fixture.control(b).queueState == .predecessorFailed && fixture.control(b).pausedReason == .queuedPredecessorFailed && fixture.isFree(b))
        #expect(await fixture.alerts().count == 1)
        // A closed plan that kept its place leaves the queue too.
        model.mutateHandoffPlanControl(for: b.id) { $0.closedAt = Date() }
        await fixture.reconcile()
        #expect(fixture.control(b).queueState == nil && fixture.plans.launched.isEmpty)
        await fixture.base.remove()
    }

    @Test func aPlanFinishedByHandLeavesTheQueue() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, b) = try await fixture.queued(), c = try fixture.plan("Plan C", steps: 2)
        #expect(await fixture.enqueue(c, after: a).status == .done)
        _ = model.stageNextHandoffPlanStep(planID: b.id, currentStepID: b.steps[0].id)
        #expect(fixture.control(b).finishedAt != nil && fixture.control(b).queueState == nil)
        _ = model.stageNextHandoffPlanStep(planID: c.id, currentStepID: c.steps[0].id)
        #expect(fixture.control(c).queueState == .waiting)
        #expect(model.setHandoffPlanStepSkipped(planID: c.id, stepID: c.steps[1].id, skipped: true) && fixture.control(c).queueState == nil)
        await fixture.base.remove()
    }

    @Test func theWebStartsAQueuedPlanOrReturnsItToTheQueue() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (_, b) = try await fixture.queued(), project = fixture.base.project.id.uuidString
        func launch() async throws -> String {
            try await model.executeRemote(.handoffPlanLaunchQueued(owner: "o", device: "d", project: project, chat: "overview", planID: b.id))
        }
        model.setCoordinatorLaunchMandateEnabled(false); model.setCoordinatorLaunchMandateEnabled(true)
        #expect(fixture.control(b).pausedReason == .coordinatorMandatePaused)
        let digest = HandoffPlanAutoAdvance.planImmutableDigest(for: try fixture.plans.load(b))
        func auto(_ action: String, _ digest: String) async throws -> String {
            try await model.executeRemote(.handoffPlanAuto(owner: "o", device: "d", project: project, chat: "overview", payload: .init(planID: b.id, action: action, planDigest: digest)))
        }
        await #expect(throws: (any Error).self) { try await auto("resume", String(repeating: "0", count: 64)) }
        await #expect(throws: (any Error).self) { try await auto("disable", digest) }
        #expect(try await auto("resume", digest) == "submitted" && fixture.control(b).pausedReason == .queuedWaiting && fixture.control(b).queueState == .waiting)

        model.mutateHandoffPlanControl(for: b.id) { $0.pausedReason = .narrowAccessBlocked }
        await #expect(throws: RemoteFailure.self) { try await launch() }
        model.mutateHandoffPlanControl(for: b.id) { $0.pausedReason = .queuedWaiting; $0.queuedLaunchClaimID = "claim" }
        #expect(try await launch() == "submitted" && fixture.chat(of: b) == nil)
        model.mutateHandoffPlanControl(for: b.id) { $0.queuedLaunchClaimID = nil }
        #expect(try await launch() == "submitted")
        #expect(model.state.chats.contains { $0.handoffPlanRef?.planID == b.id } && fixture.control(b).queueState == nil)
        await #expect(throws: RemoteFailure.self) { try await launch() }
        await fixture.base.remove()
    }

    // MARK: A chat before the plan

    @Test func aPlanStartsWhenTheChatBeforeItIsQuiet() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, b = try await fixture.queuedBehindChat(quiet: 60)
        #expect(fixture.control(b).queuedAfterChatID == "a" && fixture.control(b).queuedAfterPlanID == nil && fixture.control(b).isUserPriority)
        fixture.work(in: "a")
        try await fixture.start()
        #expect(fixture.isFree(b) && fixture.control(b).queuedEligibleSince == nil)
        fixture.work(in: "a", false)
        await fixture.reconcile()
        #expect(fixture.isFree(b) && fixture.control(b).queuedEligibleSince != nil)
        // The user goes on, so the wait begins anew.
        fixture.work(in: "a")
        await fixture.reconcile()
        #expect(fixture.control(b).queuedEligibleSince == nil)
        fixture.work(in: "a", false)
        try fixture.base.change("a") { $0.updated = Date().addingTimeInterval(-660) }
        model.updateDraft(chatID: "a") { _ in "One more thing" }
        await fixture.reconcile()
        #expect(fixture.isFree(b) && model.chatDraftUpdatedAt["a"] != nil)
        model.updateDraft(chatID: "a") { _ in "" }
        await fixture.reconcile()
        #expect(fixture.chat(of: b) != nil && fixture.control(b).queuedAfterChatID == nil && model.chatDraftUpdatedAt["a"] == nil)
        #expect(await fixture.alerts().isEmpty)
        await fixture.base.remove()
    }

    @Test func aPlanMadeByTheChatStandsForItAndTwoAreAmbiguous() async throws {
        let fixture = try await QueueFixture(), b = try await fixture.queuedBehindChat()
        let promoted = try fixture.plan("Promoted") { $0.sourceChatID = "a" }
        try await fixture.start()
        #expect(fixture.isFree(b) && fixture.control(b).pausedReason == .queuedWaiting && fixture.control(b).queuedEligibleSince == nil)
        // A plan made before the wait began does not count.
        _ = try fixture.plan("Earlier") { $0.sourceChatID = "a"; $0.createdAt = Date().addingTimeInterval(-3600) }
        await fixture.reconcile()
        #expect(fixture.control(b).pausedReason == .queuedWaiting)
        // The promoted plan cannot wait for the plan that waits for it.
        #expect(await fixture.enqueue(promoted, after: b).status == .refused)
        _ = try fixture.plan("Promoted too") { $0.sourceChatID = "a" }
        await fixture.reconcile()
        #expect(fixture.isFree(b) && fixture.control(b).pausedReason == .ambiguousPromotedPlans && fixture.control(b).queueState == .predecessorFailed)
        #expect(await fixture.alerts().first?.detail?.contains("Promoted too") == true)
        #expect(await fixture.plans.ask(.resumePlan, plan: b).status == .refused)
        await fixture.base.remove()
    }

    @Test func aLongQuestionKeepsThePlaceAndIsToldOnce() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, b = try await fixture.queuedBehindChat(quiet: 3 * 3600)
        try fixture.base.change("a") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which one?") }
        try await fixture.start()
        await fixture.reconcile()
        #expect(fixture.isFree(b) && fixture.control(b).pausedReason == .queuedWaiting && fixture.control(b).queuedEligibleSince == nil)
        let told = await fixture.events()
        #expect(told.count == 1 && told.first?.kind == .queueWaiting && told.first?.occurrences == 1 && told.first?.needsAttention == false && told.first?.chatID == "a")
        #expect(await fixture.alerts().isEmpty && model.queueBlockedHandoffPlans.isEmpty)
        // The answer ends the notice.
        try fixture.base.change("a") { $0.turnCheck = nil; $0.updated = Date() }
        await fixture.reconcile()
        try await fixture.base.eventually { model.autonomyIntake.overviewEvents.allSatisfy { $0.kind != .queueWaiting || $0.resolvedAt != nil } }
        #expect(fixture.isFree(b))
        await fixture.base.remove()
    }

    enum ChatTrouble: CaseIterable { case turnFailed, deleted, unmerged, expired }

    @Test(arguments: ChatTrouble.allCases) func aChatThatDidNotEndWellParksThePlan(_ trouble: ChatTrouble) async throws {
        let fixture = try await QueueFixture(), model = fixture.model, b = try await fixture.queuedBehindChat()
        let expected: (HandoffPlanPauseReason, HandoffPlanQueueState)
        switch trouble {
        case .turnFailed:
            try fixture.base.change("a") { $0.lastTurnOutcome = .failed; $0.lastTurnFailed = true }
            expected = (.queuedPredecessorFailed, .predecessorFailed)
        case .deleted:
            model.state.chats.removeAll { $0.id == "a" }
            expected = (.queuedPredecessorFailed, .predecessorFailed)
        case .unmerged:
            try fixture.giveWorktree()
            fixture.queue.isMerged = { _, _ in false }
            expected = (.unmergedWorktreeCommits, .waiting)
        case .expired:
            // A stopped turn says nothing about the work.
            try fixture.base.change("a") { $0.lastTurnOutcome = nil }
            model.mutateHandoffPlanControl(for: b.id) { $0.queuedEligibleSince = Date().addingTimeInterval(-72 * 3600) }
            expected = (.queuedExpired, .expired)
        }
        try await fixture.start()
        await fixture.reconcile()
        #expect(fixture.isFree(b) && fixture.control(b).pausedReason == expected.0 && fixture.control(b).queueState == expected.1)
        let alerts = await fixture.alerts()
        #expect(alerts.count == 1 && alerts.first?.isOpen == false && alerts.first?.resolvedAt == nil && alerts.first?.occurrences == 1)
        await fixture.base.remove()
    }

    @Test func aPlaceBehindAChatIsChecked() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, a = try fixture.previous(done: false), b = try fixture.plan("Plan B"), other = try fixture.addProject("Other")
        model.state.chats.append(fixture.base.chat("old") { $0.archived = true })
        var foreign = fixture.base.chat("foreign"); foreign.projectID = other.id
        model.state.chats.append(foreign)
        for id in ["boss", "old", "foreign", "gone"] { #expect(await fixture.enqueue(b, afterChat: id).status == .refused, "\(id)") }
        #expect(await fixture.plans.ask(.queuePlan, plan: b).status == .refused)
        #expect(await fixture.plans.ask(.queuePlan, plan: b) { $0.afterPlanID = a.id; $0.afterChatID = "a" }.status == .refused)
        #expect(await fixture.enqueue(b, afterChat: "b", priority: "urgent").status == .refused)
        #expect(fixture.control(b).queueState == nil)
        #expect(await fixture.enqueue(b, afterChat: "b").status == .done)
        #expect(await fixture.enqueue(b, afterChat: "b", priority: "normal").status == .unchanged)
        #expect(await fixture.enqueue(b, afterChat: "b", priority: "back_of_queue").status == .done)
        #expect(!fixture.control(b).isUserPriority)
        await fixture.base.remove()
    }

    // MARK: The user's own work

    @Test func aBackgroundPlanWaitsForTheUsersChatAndForTheUsersPlan() async throws {
        let fixture = try await QueueFixture(), a = try fixture.previous(done: true), background = try fixture.plan("Background"), own = try fixture.plan("Own")
        #expect(await fixture.plans.ask(.queuePlan, plan: background) { $0.afterPlanID = a.id; $0.priority = "back_of_queue" }.status == .done)
        fixture.work(in: "b")
        try await fixture.start()
        #expect(fixture.isFree(background) && fixture.control(background).pausedReason == .queuedWaiting)
        // Queued later, but the user's own.
        #expect(await fixture.enqueue(own, after: a).status == .done)
        fixture.work(in: "b", false)
        await fixture.reconcile()
        let chat = try #require(fixture.chat(of: own))
        #expect(fixture.isFree(background))
        try fixture.finish(own, chatID: chat.id)
        await fixture.reconcile()
        #expect(fixture.chat(of: background) != nil)
        await fixture.base.remove()
    }

    @Test func aStartedBackgroundPlanGivesWayBetweenStepsAndGoesOn() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, plan = try fixture.plans.startedPlan()
        model.handoffPlanCountdownDuration = 0.05
        #expect(await fixture.plans.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .done)
        fixture.work(in: "b")
        let next = plan.steps[1]
        #expect(await model.coordinatorAutoAdvanceBlock(plan: plan, step: next)?.reason == .yieldedToUser)
        model.mutateHandoffPlanControl(for: plan.id) { $0.userPriority = true }
        #expect(await model.coordinatorAutoAdvanceBlock(plan: plan, step: next)?.reason != .yieldedToUser)
        model.mutateHandoffPlanControl(for: plan.id) { $0.userPriority = nil }
        model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .yieldedToUser)
        // A long wait for the user's own work is no trouble.
        model.mutateHandoffPlanControl(for: plan.id) { $0.transientWaitSince = Date().addingTimeInterval(-2 * 3600) }
        try await fixture.start()
        #expect(fixture.control(plan).pausedReason == .yieldedToUser && fixture.plans.launched.isEmpty)
        #expect(await fixture.alerts().isEmpty && model.queueBlockedHandoffPlans.isEmpty)
        fixture.work(in: "b", false)
        await fixture.reconcile()
        try await fixture.base.eventually { fixture.plans.launched.first?.handoffPlanRef?.stepID == next.id }
        #expect(fixture.control(plan).pausedReason == nil)
        await fixture.base.remove()
    }

    // MARK: Routines and the coordinator's state

    @Test func aFailingRoutineIsOneEventAndOpensTheBreaker() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, job = UUID(), now = Date()
        func run(_ status: JobRunStatus, _ output: String = "The disk is full.") async {
            var run = JobRun(jobID: job, engine: .claude, name: "Nightly", started: now)
            run.status = status; run.finished = now; run.threadID = "a"; run.output = output
            model.jobLedger.runs.append(run)
            await model.noteRoutineOutcome(run, status: status, reason: output, now: now)
        }
        await run(.failed, "usage limit")
        #expect(await fixture.events().isEmpty)
        model.jobLedger.runs = []
        await run(.failed); await run(.blocked)
        let event = try #require(await fixture.events().first)
        #expect(event.kind == .routineFailed && !event.isOpen && event.resolvedAt == nil && event.occurrences == 2 && event.chatID == "a" && model.autonomyIntake.overviewEventChatIDs == ["a"])
        #expect(model.state.autonomyCircuitBreaker?.isOpen != true)
        await run(.completed, "")
        try await fixture.base.eventually { model.autonomyIntake.unsettledOverviewEvents.isEmpty }
        await run(.failed); await run(.failed)
        #expect(model.state.autonomyCircuitBreaker?.isOpen != true)
        model.jobLedger.runs.removeAll { $0.status == .completed }
        await run(.failed)
        #expect(model.state.autonomyCircuitBreaker?.isOpen == true)
        #expect(await fixture.events().contains { $0.kind == .breakerOpened && $0.tone == .critical })
        #expect(await fixture.base.agent.submitted.isEmpty)
        await fixture.base.remove()
    }

    @Test func theStateFileFollowsTheQueueAndStartsANewConversation() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, b) = try await fixture.queued()
        model.refreshHandoffPlans()
        await model.writeCoordinatorState()
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let data = try Data(contentsOf: model.coordinatorStateFile), text = String(decoding: data, as: UTF8.self)
        #expect(data.count <= CoordinatorQueueSnapshot.maximumBytes && text.contains("plan:" + a.id.lowercased()) && text.contains("Plan B"))
        #expect(try FileManager.default.attributesOfItem(atPath: model.coordinatorStateFile.path)[.posixPermissions] as? Int == 0o600)
        #expect(model.coordinatorQueueSnapshot().queuedPlans.items.map(\.id) == [b.id.lowercased()])

        #expect(model.coordinator.stateNote(for: "m0") == nil)
        await model.coordinator.startOver()
        #expect(model.coordinator.needsFreshStateContext)
        let note = try #require(model.coordinator.stateNote(for: "m1"))
        #expect(note.contains("Plan B") && SwitchboardNotes.stripped(CoordinatorStateNote.applying(note, to: "Hello")) == "Hello")
        #expect(model.coordinator.stateNote(for: "m2") == nil)
        // The message did not go out, so the next one carries the note.
        _ = model.coordinator.abandonTurn(localID: "m1")
        #expect(model.coordinator.stateNote(for: "m3") != nil)
        await fixture.base.remove()
    }

    // MARK: queue_plan

    @Test func queueingNeedsTheUsersTurnAndBothSwitches() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, a = try fixture.previous(done: false), b = try fixture.plan("Plan B")
        for trigger in [CoordinatorTurnTrigger.appInitiated, .autonomous(kind: .digest, allowedChatIDs: ["a"])] {
            fixture.plans.turn(trigger)
            #expect(await fixture.enqueue(b, after: a).status == .refused)
        }
        fixture.plans.turn(.user)
        model.state.coordinatorLaunchMandateEnabled = false
        #expect(await fixture.enqueue(b, after: a).status == .refused)
        model.state.coordinatorLaunchMandateEnabled = true
        #expect(fixture.control(b).queueState == nil && fixture.plans.actions.isEmpty)
        // Low quota does not matter yet.
        await fixture.base.setQuota(5)
        #expect(await fixture.enqueue(b, after: a).status == .done)
        #expect(await fixture.enqueue(b, after: a).status == .unchanged)
        // Leaving the queue needs a user turn, but no switch.
        fixture.plans.turn(.appInitiated)
        #expect(await fixture.plans.ask(.dequeuePlan, plan: b).status == .refused)
        fixture.plans.turn(.user)
        model.state.coordinatorLaunchMandateEnabled = false
        #expect(await fixture.plans.ask(.dequeuePlan, plan: b).status == .done)
        // An accepted call without a change is a row too.
        #expect(try await fixture.plans.ledger("coordinatorQueuePlan", count: 2).count == 2)
        #expect(try await fixture.plans.ledger("coordinatorDequeuePlan").count == 1)
        await fixture.base.remove()
    }

    @Test func aPlaceThatCannotWorkIsRefused() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, a = try fixture.previous(done: false), b = try fixture.plan("Plan B"), c = try fixture.plan("Plan C")
        #expect(await fixture.plans.ask(.queuePlan, plan: b) { $0.afterPlanID = UUID().uuidString }.status == .refused)
        #expect(await fixture.enqueue(b, after: b).status == .refused)
        #expect(await fixture.enqueue(a, after: b).status == .refused)
        let foreign = try fixture.previous(done: false, project: fixture.addProject("Other"))
        #expect(await fixture.enqueue(b, after: foreign).status == .refused)
        #expect(await fixture.enqueue(b, after: c).status == .done)
        #expect(await fixture.enqueue(c, after: b).status == .refused)
        #expect(fixture.control(c).queueState == nil)
        model.cancelHandoffPlan(a.id)
        #expect(await fixture.enqueue(c, after: a).status == .refused)
        await fixture.base.remove()
    }

    @Test func aProjectHoldsTenQueuedPlans() async throws {
        let fixture = try await QueueFixture(), a = try fixture.previous(done: false)
        for index in 1...10 { #expect(await fixture.enqueue(try fixture.plan("Plan \(index)"), after: a).status == .done) }
        let reply = await fixture.enqueue(try fixture.plan("One more"), after: a)
        #expect(reply.status == .refused && reply.message.contains("10"))
        await fixture.base.remove()
    }

    @Test func everyRemainingStepIsCheckedAtOnce() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, a = try fixture.previous(done: false)
        let needsSecret = try fixture.plan("Needs a key", steps: 2) { $0.steps[1].requiredKeychainItems = ["deploy"] }
        model.state.projects[0].keychainItems = [.init(service: "deploy")]
        #expect(await fixture.enqueue(needsSecret, after: a).status == .refused)
        model.state.projects[0].keychainItems = nil
        var elsewhere = try fixture.addProject("Admin")
        elsewhere.chatRoleID = AgentRoleID.fullOperator
        model.state.projects[1] = elsewhere
        let operates = try fixture.plan("Operator later", steps: 2) { $0.steps[1].targetProjectID = elsewhere.id; $0.steps[1].targetProjectName = elsewhere.name }
        #expect(await fixture.enqueue(operates, after: a).status == .refused)
        #expect(fixture.control(needsSecret).queueState == nil && fixture.control(operates).queueState == nil)

        // The user closed cards of later steps and now asks for the plan.
        let b = try fixture.plan("Plan B", steps: 3), closed = [b.steps[1], b.steps[2]]
        model.mutateHandoffPlanControl(for: b.id) { $0.dismissedStepIDs = Set(closed.map(\.id)) }
        let reply = await fixture.enqueue(b, after: a)
        #expect(reply.status == .done && fixture.control(b).dismissedStepIDs.isEmpty && fixture.control(b).approvedSteps.count == 3, "\(reply.message)")
        #expect(closed.allSatisfy { reply.message.contains($0.id) } && reply.autoAdvanceEnabled == true)
        #expect(try await fixture.plans.ledger("coordinatorRestoreDismissedStep", count: 2).count == 2)
        await fixture.base.remove()
    }

    @Test func closingOrReplacingPredecessorReconcilesWaitingPlanEvenWhenLaunchesArePaused() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, (a, b) = try await fixture.queued()
        // Turn launches off so `mayWork == false` and the waiting plan is mandate-paused.
        model.setCoordinatorLaunchMandateEnabled(false)
        try await fixture.start()
        #expect(fixture.control(b).queueState == .waiting && fixture.control(b).pausedReason == .coordinatorMandatePaused)

        // Closing the predecessor reconciles the waiting plan immediately instead of leaving it stuck.
        #expect(model.closeHandoffPlan(a.id))
        await fixture.queue.settled()
        #expect(fixture.control(b).queueState == .predecessorFailed && fixture.control(b).pausedReason == .queuedPredecessorFailed)
        #expect(model.queueBlockedHandoffPlans.map(\.id) == [b.id])
        #expect(model.dequeueHandoffPlan(b.id))
        #expect(model.queueBlockedHandoffPlans.isEmpty && fixture.control(b).queueState == nil && fixture.control(b).pausedReason == nil)

        // Replacing a predecessor plan also reconciles its dependent plan when plans refresh.
        let c = try fixture.previous(done: false), d = try fixture.plan("Plan D")
        model.setCoordinatorLaunchMandateEnabled(true)
        #expect(await fixture.enqueue(d, after: c).status == .done)
        model.setCoordinatorLaunchMandateEnabled(false)
        var replaced = c
        replaced.replacedByID = UUID().uuidString
        replaced.replacedAt = Date()
        try fixture.plans.write(replaced)
        model.refreshHandoffPlans()
        await fixture.queue.settled()
        #expect(fixture.control(d).queueState == .predecessorFailed && fixture.control(d).pausedReason == .queuedPredecessorFailed)

        // A transient unreadable predecessor file does not permanently mark predecessorFailed while launches are off.
        model.setCoordinatorLaunchMandateEnabled(true)
        let e = try fixture.previous(done: false), f = try fixture.plan("Plan F")
        #expect(await fixture.enqueue(f, after: e).status == .done)
        model.setCoordinatorLaunchMandateEnabled(false)
        try FileManager.default.removeItem(at: HandoffPlanStore.planURL(id: e.id, directory: model.handoffPlansDirectory))
        await fixture.reconcile()
        #expect(fixture.control(f).queueState == .waiting && fixture.control(f).pausedReason == .coordinatorMandatePaused)

        // Deleting a predecessor chat reconciles its waiting plan even when launches are off.
        model.setCoordinatorLaunchMandateEnabled(true)
        let behindChat = try await fixture.queuedBehindChat()
        model.setCoordinatorLaunchMandateEnabled(false)
        model.state.chats.removeAll { $0.id == "a" }
        await fixture.reconcile()
        #expect(fixture.control(behindChat).queueState == .predecessorFailed && fixture.control(behindChat).pausedReason == .queuedPredecessorFailed)
        await fixture.base.remove()
    }

    @Test func archivingCompletedPredecessorChatReconcilesWaitingPlanImmediately() async throws {
        let fixture = try await QueueFixture(), model = fixture.model
        let b = try await fixture.queuedBehindChat(quiet: 10)
        try await fixture.start()
        #expect(fixture.isFree(b) && fixture.control(b).pausedReason == .queuedWaiting)

        try fixture.base.change("a") { $0.lastTurnOutcome = .completed; $0.archived = true }
        await fixture.reconcile()
        #expect(fixture.chat(of: b) != nil && fixture.control(b).queueState == nil && fixture.control(b).pausedReason == nil)
        await fixture.base.remove()
    }

    @Test func dequeuedUnstartedOrReplacedPlansDoNotStayInQueueBlockedOrOverviewQueued() async throws {
        let fixture = try await QueueFixture(), model = fixture.model
        let unstarted = try fixture.plan("Unstarted dequeued")
        model.mutateHandoffPlanControl(for: unstarted.id) {
            $0.autoAdvanceEnabled = true
            $0.pausedReason = .queuedQuotaWait
            $0.transientWaitSince = Date().addingTimeInterval(-2 * 3600)
        }
        #expect(model.queueBlockedHandoffPlans.isEmpty)
        let unstartedProgress = try #require(OverviewPlanProgress.make(unstarted, control: fixture.control(unstarted), chatStates: [:], chat: { model.chat($0) }))
        #expect(unstartedProgress.mode == .auto && unstartedProgress.detail == nil)

        // A started plan with auto-advance off must not stay in queueBlockedHandoffPlans either.
        let disabled = try fixture.plans.startedPlan()
        model.mutateHandoffPlanControl(for: disabled.id) {
            $0.autoAdvanceEnabled = false
            $0.pausedReason = .queuedCapacityWait
            $0.transientWaitSince = Date().addingTimeInterval(-2 * 3600)
        }
        #expect(model.queueBlockedHandoffPlans.isEmpty)
        #expect(!fixture.control(disabled).isQuietlyQueued)

        // A dequeued plan with a stale `.queuedWaiting` pause reason is shown neither as `.queued` nor as `.paused` in Overview.
        model.mutateHandoffPlanControl(for: unstarted.id) {
            $0.autoAdvanceEnabled = true
            $0.queueState = nil
            $0.pausedReason = .queuedWaiting
        }
        let progress = try #require(OverviewPlanProgress.make(unstarted, control: fixture.control(unstarted), chatStates: [:], chat: { model.chat($0) }))
        #expect(progress.mode == .auto && progress.detail == nil)

        // A week-old blocked queued plan stays visible until the user acts, while a replaced plan is excluded.
        let (_, queuedPlan) = try await fixture.queued()
        model.mutateHandoffPlanControl(for: queuedPlan.id) {
            $0.queueState = .predecessorFailed
            $0.pausedReason = .queuedPredecessorFailed
        }
        var oldPlan = queuedPlan
        oldPlan.createdAt = Date().addingTimeInterval(-8 * 86_400)
        oldPlan.updatedAt = Date().addingTimeInterval(-8 * 86_400)
        try fixture.plans.write(oldPlan)
        model.refreshHandoffPlans()
        #expect(model.queueBlockedHandoffPlans.map(\.id) == [queuedPlan.id])

        var replacedPlan = oldPlan
        replacedPlan.replacedByID = UUID().uuidString
        replacedPlan.replacedAt = Date()
        try fixture.plans.write(replacedPlan)
        model.refreshHandoffPlans()
        #expect(model.queueBlockedHandoffPlans.isEmpty)
        await fixture.base.remove()
    }

    @Test func dequeueingAndPausingSettleQueueWaitingAndQueueBlockedEvents() async throws {
        let fixture = try await QueueFixture(), model = fixture.model, b = try await fixture.queuedBehindChat(quiet: 3 * 3600)
        try fixture.base.change("a") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which one?") }
        try await fixture.start()
        #expect(model.autonomyIntake.overviewEvents.contains { $0.kind == .queueWaiting && $0.planID == b.id && $0.resolvedAt == nil })

        #expect(model.dequeueHandoffPlan(b.id))
        try await fixture.base.eventually {
            !model.autonomyIntake.overviewEvents.contains { $0.kind == .queueWaiting && $0.planID == b.id && $0.resolvedAt == nil }
        }
        await fixture.base.remove()
    }
}
