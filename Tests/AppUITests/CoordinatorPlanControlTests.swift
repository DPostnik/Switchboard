import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// The boss's turn is the user's, both switches are on, and the project is safe to launch in.
@MainActor private struct PlanFixture {
    let base: CoordinatorAutomationFixture
    var model: WorkspaceModel { base.model }

    init() async throws {
        base = try await CoordinatorAutomationFixture()
        model.state.coordinatorAutonomyEnabled = true
        model.state.coordinatorLaunchMandateEnabled = true
        model.state.projects[0].chatRoleID = AgentRoleID.developer
        turn(.user)
    }
    func turn(_ trigger: CoordinatorTurnTrigger?) {
        if let trigger { model.coordinator.registerTrigger(trigger, for: "next", chatID: "boss") }
        model.coordinator.beginTurn(chatID: "boss", localID: "next")
    }
    func ask(_ action: CoordinatorChatControlRequest.Action, plan: HandoffPlan? = nil, reason: String? = "Asked",
             _ change: (inout CoordinatorChatControlRequest) -> Void = { _ in }) async -> CoordinatorChatControlReply {
        _ = model.chatControlAccess()
        let now = Date().timeIntervalSince1970
        var request = CoordinatorChatControlRequest(id: UUID().uuidString, token: model.chatControlToken?.value ?? "", sourceChatID: "boss", action: action,
                                                    reason: reason, createdAt: now, expiresAt: now + 60)
        request.planID = plan?.id
        change(&request)
        return await model.answerChatControl(request)
    }
    func card() throws -> HandoffProposal {
        let card = HandoffProposal(id: UUID().uuidString.lowercased(), sourceChatID: "boss", targetProjectID: base.project.id, targetProjectName: "Shop",
                                   title: "Fix login", prompt: "Fix the login form", useWorktree: false, createdAt: Date())
        try HandoffProposalInbox.write(card, directory: model.handoffProposalDirectory)
        model.refreshHandoffProposals()
        return card
    }
    func step(_ title: String, _ status: HandoffPlanStepStatus = .pending) -> HandoffPlanStep {
        HandoffPlanStep(title: title, targetProjectID: base.project.id, targetProjectName: "Shop", prompt: "Do " + title, status: status)
    }
    func write(_ plan: HandoffPlan) throws {
        try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
        model.refreshHandoffPlans()
    }
    func newPlan() throws -> HandoffPlan {
        let plan = HandoffPlan(sourceChatID: "boss", title: "Rework", steps: [step("One", .staged), step("Two"), step("Three")])
        try write(plan)
        return plan
    }
    /// Step 1 ran in chat "a" and ended; its agent reported completion when `completed`, which stages step 2.
    func startedPlan(completed: Bool = true, result: HandoffPlanStepResult? = nil) throws -> HandoffPlan {
        var plan = HandoffPlan(sourceChatID: "boss", title: "Rework", steps: [step("One", completed ? .completed : .staged), step("Two", completed ? .staged : .pending), step("Three")])
        plan.steps[0].result = result
        if completed { plan.steps[0].completedByChatID = "a" }
        let ref = HandoffPlanRef(planID: plan.id, stepID: plan.steps[0].id)
        try base.change("a") { $0.handoffPlanRef = ref }
        model.mutateHandoffPlanControl(for: plan.id) { $0.stepLaunchStates[ref.stepID] = .launched; $0.stepChatIDs[ref.stepID] = "a" }
        try write(plan)
        return plan
    }
    func load(_ plan: HandoffPlan) throws -> HandoffPlan {
        try #require(HandoffPlanStore.load(id: plan.id, projects: model.state.projects, directory: model.handoffPlansDirectory))
    }
    func control(_ plan: HandoffPlan) -> HandoffPlanControl { model.handoffPlanControl(for: plan.id) }
    var launched: [Chat] { model.state.chats.filter(\.isLaunchedByCoordinator) }
    var actions: [CoordinatorActionRecord] { model.state.coordinatorActions ?? [] }
    func launchesLeft() -> Int {
        var budget = model.state.coordinatorWakeupBudget ?? .init()
        return (0..<10).count { _ in budget.consume(.taskLaunch, now: Date()) }
    }
}

@Suite @MainActor struct CoordinatorPlanControlTests {
    @Test func aCardIsLaunchedOnceWithABadgeAndARecord() async throws {
        let fixture = try await PlanFixture(), card = try fixture.card()
        let reply = await fixture.ask(.launchHandoff) { $0.proposalID = card.id }
        #expect(reply.status == .done, "\(reply.message)")
        let chat = try #require(fixture.launched.first)
        #expect(reply.launchedChatID == chat.id && chat.title == "Fix login" && chat.inheritsProjectAccess == true && chat.handoffParentChatID == "boss")
        #expect(fixture.launchesLeft() == 5)
        #expect(fixture.actions.map(\.kind) == [.launchHandoff] && fixture.actions.first?.chatID == chat.id && fixture.actions.first?.mode == .userRequested)
        #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id }.status == .refused)
        #expect(fixture.launched.count == 1 && fixture.launchesLeft() == 5)
        await fixture.base.remove()
    }

    @Test func launchesNeedTheUsersTurnAReasonAndBothSwitches() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, card = try fixture.card(), plan = try fixture.newPlan()
        func allRefused(_ label: String) async {
            #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id }.status == .refused, "\(label)")
            #expect(await fixture.ask(.launchPlan, plan: plan).status == .refused, "\(label)")
            #expect(await fixture.ask(.advancePlanStep, plan: plan).status == .refused, "\(label)")
            #expect(await fixture.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .refused, "\(label)")
        }
        model.state.coordinatorLaunchMandateEnabled = nil
        await allRefused("no mandate")
        model.state.coordinatorLaunchMandateEnabled = true
        model.state.coordinatorAutonomyEnabled = nil
        await allRefused("no autonomy")
        model.state.coordinatorAutonomyEnabled = true
        for trigger in [CoordinatorTurnTrigger.appInitiated, .autonomous(kind: .digest, allowedChatIDs: ["a", "b"])] {
            fixture.turn(trigger)
            await allRefused("app turn")
            #expect(await fixture.ask(.pausePlan, plan: plan).status == .refused)
            #expect(await fixture.ask(.updatePlanStep, plan: plan) { $0.stepID = plan.steps[1].id; $0.title = "X" }.status == .refused)
        }
        fixture.turn(nil)
        await allRefused("unknown turn")
        fixture.turn(.user)
        for reason in [nil, " ", String(repeating: "x", count: 501)] {
            #expect(await fixture.ask(.launchHandoff, reason: reason) { $0.proposalID = card.id }.status == .refused)
        }
        #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id; $0.token = "wrong" }.status == .refused)
        #expect(fixture.launched.isEmpty && fixture.actions.isEmpty && fixture.launchesLeft() == 6)
        await fixture.base.remove()
    }

    enum Unsafe: CaseIterable { case operatorRole, userChrome, mail, keychain, proxy, noSandbox, noBoundary, removed, lowQuota, unknownQuota, spentBudget, unknownModel }

    @Test(arguments: Unsafe.allCases) func anUnsafeTargetIsNeverLaunched(_ unsafe: Unsafe) async throws {
        let fixture = try await PlanFixture(), model = fixture.model, card = try fixture.card(), plan = try fixture.newPlan()
        switch unsafe {
        case .operatorRole: model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
        case .userChrome: model.state.projects[0].chatRoleAddOns = [RoleAddOn.userChrome.rawValue]
        case .mail: model.state.projects[0].chatRoleAddOns = [RoleAddOn.mail.rawValue]
        case .keychain: model.state.projects[0].keychainItems = [.init(service: "deploy")]
        case .proxy: model.state.projects[0].proxyCredentials = [.init(name: "api", upstream: "https://example.com", keychainService: "api", envVar: "API")]
        case .noSandbox: model.state.projects[0].commandSandbox = false
        case .noBoundary: model.coordinatorAutomation.boundaryOverride = { _ in false }
        case .removed: model.state.projects[0].removed = true
        case .lowQuota: await fixture.base.setQuota(19)
        case .unknownQuota: await fixture.base.setQuota(80, age: 3600)
        case .spentBudget: for _ in 0..<6 { #expect(model.consumeCoordinatorBudget(.taskLaunch, now: Date())) }
        case .unknownModel: break
        }
        let name = unsafe == .unknownModel ? "no-such-model" : nil
        #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id; $0.model = name }.status == .refused)
        if unsafe != .unknownModel { #expect(await fixture.ask(.launchPlan, plan: plan) { $0.autoAdvance = true }.status == .refused) }
        #expect(fixture.launched.isEmpty && !fixture.control(plan).autoAdvanceEnabled && fixture.actions.isEmpty)
        if unsafe == .spentBudget { #expect(model.coordinatorAutonomyPause != nil) }
        await fixture.base.remove()
    }

    @Test func aPlanStartsWithAutoAdvanceUntilASwitchGoesOff() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, plan = try fixture.newPlan()
        let reply = await fixture.ask(.launchPlan, plan: plan) { $0.autoAdvance = true }
        #expect(reply.status == .done && reply.autoAdvanceEnabled == true && reply.stepID == plan.steps[0].id, "\(reply.message)")
        #expect(fixture.launched.first?.handoffPlanRef == HandoffPlanRef(planID: plan.id, stepID: plan.steps[0].id))
        #expect(fixture.control(plan).coordinatorManagedAutoAdvance == true)
        #expect(await fixture.ask(.launchPlan, plan: plan).status == .refused)

        let record = try #require(fixture.actions.last)
        #expect(record.kind == .launchPlan && model.canUndoCoordinatorAction(record))
        model.setCoordinatorLaunchMandateEnabled(false)
        #expect(fixture.control(plan).pausedReason == .coordinatorMandatePaused)
        #expect(await fixture.ask(.resumePlan, plan: plan).status == .refused)
        // The user's plain resume does not run it without the mandate; a new approval makes the plan the user's own.
        #expect(!model.resumeHandoffPlanAutoAdvance(planID: plan.id) && fixture.control(plan).pausedReason?.requiresReapproval == true)
        #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: fixture.base.connection, model: nil, effort: nil, openChat: false) == nil)
        #expect(fixture.control(plan).coordinatorManagedAutoAdvance == nil && fixture.control(plan).pausedReason == nil)
        #expect(!model.canUndoCoordinatorAction(record))
        model.setCoordinatorAutonomyEnabled(false)
        #expect(fixture.control(plan).pausedReason == nil)
        await fixture.base.remove()
    }

    @Test func undoTurnsOffAutoAdvance() async throws {
        let fixture = try await PlanFixture(), plan = try fixture.startedPlan()
        #expect(await fixture.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .done)
        #expect(await fixture.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .unchanged)
        await fixture.model.undoCoordinatorAction(try #require(fixture.actions.last).id)
        #expect(!fixture.control(plan).autoAdvanceEnabled && fixture.actions.last?.undoneAt != nil)
        await fixture.base.remove()
    }

    @Test func theNextStepWaitsForAGoodEndOfThePreviousOne() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, plan = try fixture.startedPlan()
        func refused(_ label: String) async { #expect(await fixture.ask(.advancePlanStep, plan: plan).status == .refused, "\(label)") }
        model.runs["a"] = ChatRunState(running: true, turnID: "t1", queuePaused: false)
        await refused("busy")
        model.runs["a"] = nil
        try fixture.base.change("a") { $0.lastTurnOutcome = .failed }
        await refused("failed")
        try fixture.base.change("a") { $0.lastTurnOutcome = .completed; $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which one?") }
        await refused("waits")
        try fixture.base.change("a") { $0.turnCheck = nil }
        model.mutateHandoffPlanControl(for: plan.id) { $0.dismissedStepIDs.insert(plan.steps[1].id) }
        await refused("dismissed")
        model.mutateHandoffPlanControl(for: plan.id) { $0.dismissedStepIDs = [] }
        #expect(fixture.launched.isEmpty && fixture.launchesLeft() == 6)

        let reply = await fixture.ask(.advancePlanStep, plan: plan)
        #expect(reply.status == .done && reply.stepID == plan.steps[1].id, "\(reply.message)")
        #expect(fixture.launched.first?.handoffPlanRef?.stepID == plan.steps[1].id && fixture.launchesLeft() == 5)
        await fixture.base.remove()
    }

    @Test func aStepThatWasNotDoneStopsThePlan() async throws {
        let fixture = try await PlanFixture(), plan = try fixture.startedPlan(result: .notDone)
        #expect(await fixture.ask(.advancePlanStep, plan: plan).status == .refused)
        #expect(fixture.launched.isEmpty)
        await fixture.base.remove()
    }

    @Test func aStepWithoutAReportNeedsASummary() async throws {
        let fixture = try await PlanFixture(), plan = try fixture.startedPlan(completed: false)
        #expect(await fixture.ask(.advancePlanStep, plan: plan).status == .refused)
        #expect(fixture.control(plan).manualStepCompletions.isEmpty)
        let reply = await fixture.ask(.advancePlanStep, plan: plan) { $0.summary = "The form works" }
        #expect(reply.status == .done, "\(reply.message)")
        #expect(fixture.control(plan).manualStepCompletions[plan.steps[0].id]?.summary == "The form works" && fixture.launched.count == 1)
        await fixture.base.remove()
    }

    @Test func editsKeepTheCardEqualToTheStepAndTheApprovalBound() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, plan = try fixture.startedPlan()
        #expect(await fixture.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .done)
        let changed = await fixture.ask(.updatePlanStep, plan: plan) { $0.stepID = plan.steps[1].id; $0.title = "Second"; $0.prompt = "Do it well" }
        #expect(changed.status == .done && changed.autoAdvanceEnabled == true, "\(changed.message)")
        var saved = try fixture.load(plan)
        let card = try #require(model.handoffProposals.first { $0.stepID == plan.steps[1].id })
        #expect(saved.steps[1].title == "Second" && HandoffPlanAutoAdvance.proposalMatchesStep(card, step: saved.steps[1], planID: plan.id))

        let added = await fixture.ask(.appendPlanStep, plan: plan) { $0.project = "shop"; $0.title = "Four"; $0.prompt = "Finish" }
        #expect(added.status == .done && added.autoAdvanceEnabled == true, "\(added.message)")
        saved = try fixture.load(plan)
        #expect(saved.steps.count == 4 && fixture.control(plan).planImmutableDigest == HandoffPlanAutoAdvance.planImmutableDigest(for: saved))
        #expect(fixture.control(plan).approvedSteps[saved.steps[3].id] != nil)

        #expect(await fixture.ask(.updatePlanStep, plan: plan) { $0.stepID = plan.steps[0].id; $0.title = "Started" }.status == .refused)
        #expect(await fixture.ask(.updatePlanStep, plan: plan) { $0.stepID = plan.steps[1].id; $0.model = "no-such-model" }.status == .refused)
        #expect(await fixture.ask(.appendPlanStep, plan: plan) { $0.project = "nowhere"; $0.title = "Five"; $0.prompt = "P" }.status == .refused)
        #expect(await fixture.ask(.updatePlanStep, plan: plan) { $0.stepID = plan.steps[2].id; $0.skipped = true }.status == .done)
        #expect(fixture.control(plan).skippedStepIDs == [plan.steps[2].id])
        #expect(try fixture.load(plan).steps == saved.steps)

        // Without the mandate an edit is allowed, but only the user can approve it.
        model.state.coordinatorLaunchMandateEnabled = false
        #expect(await fixture.ask(.updatePlanStep, plan: plan) { $0.stepID = plan.steps[1].id; $0.title = "Again" }.autoAdvanceEnabled == false)
        #expect(fixture.control(plan).pausedReason == .planModified)
        await fixture.base.remove()
    }

    @Test func pauseAndResumeKeepStricterPauses() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, plan = try fixture.startedPlan()
        #expect(await fixture.ask(.pausePlan, plan: plan).status == .unchanged)
        #expect(await fixture.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .done)
        #expect(await fixture.ask(.pausePlan, plan: plan).status == .done)
        #expect(fixture.control(plan).pausedReason == .coordinatorPaused)
        #expect(await fixture.ask(.resumePlan, plan: plan).status == .done)
        #expect(fixture.control(plan).pausedReason == nil)
        for reason in [HandoffPlanPauseReason.roleChanged, .proposalMismatch, .operatorRoleNotAutoLaunched, .boundaryCrossing] {
            model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: reason)
            #expect(await fixture.ask(.resumePlan, plan: plan).status == .refused)
            #expect(await fixture.ask(.pausePlan, plan: plan).status == .unchanged)
            #expect(fixture.control(plan).pausedReason == reason)
        }
        model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .planModified)
        await fixture.base.setQuota(10)
        #expect(await fixture.ask(.resumePlan, plan: plan).status == .refused)
        await fixture.base.setQuota(80)
        #expect(await fixture.ask(.resumePlan, plan: plan).status == .done)
        // Only a chat the coordinator stopped is continued.
        #expect(await fixture.ask(.resumePlan, plan: plan) { $0.continueActiveStep = true }.status == .refused)
        await fixture.base.remove()
    }

    @Test func aManagedPlanLaunchesItsNextStepWithinTheLimits() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, plan = try fixture.startedPlan()
        model.handoffPlanCountdownDuration = 0.05
        #expect(await fixture.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .done)
        await fixture.base.setQuota(10)
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: "a", status: .completed, hasError: false, wasStopped: false)
        #expect(fixture.control(plan).pausedReason == .coordinatorGuardrailBlocked && fixture.launched.isEmpty)

        await fixture.base.setQuota(80)
        #expect(await fixture.ask(.resumePlan, plan: plan).status == .done)
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: "a", status: .completed, hasError: false, wasStopped: false)
        try await fixture.base.eventually { fixture.actions.last?.kind == .advancePlan }
        #expect(fixture.launched.first?.handoffPlanRef?.stepID == plan.steps[1].id && fixture.launchesLeft() == 5)
        #expect(fixture.actions.last?.mode == .autonomous && fixture.actions.last?.outcome == .done)
        await fixture.base.remove()
    }
}
