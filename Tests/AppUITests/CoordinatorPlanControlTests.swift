import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// The boss's turn is the user's, both switches are on, and the project is safe to launch in.
@MainActor struct CoordinatorPlanFixture {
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
        return (0..<20).count { _ in budget.consume(.taskLaunch, now: Date()) }
    }
    func autoLaunchesLeft() -> Int {
        var budget = model.state.autonomyQueueBudget ?? .init()
        return (0..<100).count { _ in budget.consume(now: Date()) }
    }
    /// Rows of the capability ledger; they are written by a task of their own.
    func ledger(_ reason: String, count: Int = 1) async throws -> [CapabilityDecision] {
        for _ in 0..<50 {
            let rows = try await model.capabilityLedger.recent(days: 1).filter { $0.reason == reason }
            if rows.count >= count { return rows }
            try await Task.sleep(for: .milliseconds(10))
        }
        return try await model.capabilityLedger.recent(days: 1).filter { $0.reason == reason }
    }
    /// The project reads a Keychain item, a folder outside it and its `.env` files, as `super-wiki` does.
    func addSecrets() throws -> URL {
        let folder = base.root.appendingPathComponent("Notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model.state.projects[0].keychainItems = [.init(service: "deploy")]
        model.state.projects[0].extraRoots = [.init(path: folder.path, writable: true)]
        return folder
    }
    func refuse(_ chat: Chat, reason: String, tool: String = "Bash", target: String?, turn: String = "t1") async {
        let record = AgentCapabilityRecord(tool: tool, capability: .read, target: target, decision: .denied, turn: turn, reason: reason)
        await model.capabilityLedger.record(.init(chatID: chat.id, runID: nil, projectID: chat.projectID, roleID: chat.roleID ?? "", agent: "claude", record: record, audit: false))
    }
    /// The first step, launched without the project's secrets, has ended its turn.
    func narrowStep() async throws -> (plan: HandoffPlan, chat: Chat) {
        let plan = try newPlan(), reply = await ask(.launchPlan, plan: plan)
        #expect(reply.status == .done, "\(reply.message)")
        let chat = try #require(launched.first)
        model.runs[chat.id] = nil
        return (plan, chat)
    }
}

private typealias PlanFixture = CoordinatorPlanFixture

@Suite @MainActor struct CoordinatorPlanControlTests {
    @Test func aCardIsLaunchedOnceWithABadgeAndARecord() async throws {
        let fixture = try await PlanFixture(), card = try fixture.card()
        let reply = await fixture.ask(.launchHandoff) { $0.proposalID = card.id }
        #expect(reply.status == .done, "\(reply.message)")
        let chat = try #require(fixture.launched.first)
        #expect(reply.launchedChatID == chat.id && chat.title == "Fix login" && chat.inheritsProjectAccess == true && chat.handoffParentChatID == "boss")
        #expect(fixture.launchesLeft() == 9)
        #expect(fixture.actions.map(\.kind) == [.launchHandoff] && fixture.actions.first?.chatID == chat.id && fixture.actions.first?.mode == .userRequested)
        #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id }.status == .refused)
        #expect(fixture.launched.count == 1 && fixture.launchesLeft() == 9)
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
        model.state.coordinatorLaunchMandateEnabled = false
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
        #expect(fixture.launched.isEmpty && fixture.actions.isEmpty && fixture.launchesLeft() == 10)
        await fixture.base.remove()
    }

    enum Unsafe: CaseIterable { case operatorRole, userChrome, mail, keychain, proxy, noSandbox, noBoundary, removed, lowQuota, spentBudget, unknownModel }

    @Test(arguments: Unsafe.allCases) func anUnsafeTargetIsNeverLaunched(_ unsafe: Unsafe) async throws {
        let fixture = try await PlanFixture(), model = fixture.model, card = try fixture.card(), plan = try fixture.newPlan()
        switch unsafe {
        case .operatorRole: model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
        case .userChrome: model.state.projects[0].chatRoleAddOns = [RoleAddOn.userChrome.rawValue]
        case .mail: model.state.projects[0].chatRoleAddOns = [RoleAddOn.mail.rawValue]
        // Alone, secrets only narrow the launch (`aProjectWithSecretsRunsWithoutThemAndTheReplySaysSo`).
        case .keychain:
            model.state.projects[0].keychainItems = [.init(service: "deploy")]
            model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
        case .proxy:
            model.state.projects[0].proxyCredentials = [.init(name: "api", upstream: "https://example.com", keychainService: "api", envVar: "API")]
            model.state.projects[0].commandSandbox = false
        case .noSandbox: model.state.projects[0].commandSandbox = false
        case .noBoundary: model.coordinatorAutomation.boundaryOverride = { _ in false }
        case .removed: model.state.projects[0].removed = true
        case .lowQuota: await fixture.base.setQuota(9)
        case .spentBudget: for _ in 0..<10 { #expect(model.consumeCoordinatorBudget(.taskLaunch, now: Date())) }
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
        #expect(fixture.launched.isEmpty && fixture.launchesLeft() == 10)

        let reply = await fixture.ask(.advancePlanStep, plan: plan)
        #expect(reply.status == .done && reply.stepID == plan.steps[1].id, "\(reply.message)")
        #expect(fixture.launched.first?.handoffPlanRef?.stepID == plan.steps[1].id && fixture.launchesLeft() == 9)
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
        await fixture.base.setQuota(9)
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
        await fixture.base.setQuota(9)
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: "a", status: .completed, hasError: false, wasStopped: false)
        #expect(fixture.control(plan).pausedReason == .queuedQuotaWait && fixture.launched.isEmpty)
        #expect(fixture.control(plan).transientWaitSince != nil && fixture.control(plan).resumeAfter != nil)

        await fixture.base.setQuota(80)
        #expect(await fixture.ask(.resumePlan, plan: plan).status == .done)
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: "a", status: .completed, hasError: false, wasStopped: false)
        try await fixture.base.eventually { fixture.actions.last?.kind == .advancePlan }
        // Auto-advance has its own budget; the refusal before it cost neither a launch nor an attempt.
        #expect(fixture.launched.first?.handoffPlanRef?.stepID == plan.steps[1].id && fixture.launchesLeft() == 10 && fixture.autoLaunchesLeft() == 29)
        #expect(try await model.autonomyIntake.ledger.launchAttemptCount(planID: plan.id, stepID: plan.steps[1].id) == 1)
        #expect(try await fixture.ledger("autonomyLaunchGateRefused").map(\.target) == ["quotaLow \(plan.id):\(plan.steps[1].id)"])
        #expect(fixture.actions.last?.mode == .autonomous && fixture.actions.last?.outcome == .done)
        await fixture.base.remove()
    }

    // MARK: Closed cards

    @Test func aLaunchBringsBackEveryClosedCardAndSaysSo() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, plan = try fixture.newPlan(), step = plan.steps[0], last = plan.steps[2]
        model.dismissHandoffPlanStep(planID: plan.id, stepID: step.id)
        model.mutateHandoffPlanControl(for: plan.id) { $0.dismissedStepIDs.insert(last.id) }
        fixture.turn(.appInitiated)
        #expect(await fixture.ask(.launchPlan, plan: plan).status == .refused)
        fixture.turn(.user)
        // A refused launch keeps the cards closed.
        await fixture.base.setQuota(9)
        #expect(await fixture.ask(.launchPlan, plan: plan).status == .refused)
        #expect(fixture.control(plan).dismissedStepIDs.count == 2 && fixture.control(plan).dismissedRestoredAt.isEmpty && fixture.launched.isEmpty)
        await fixture.base.setQuota(80)
        // Older prompts still name one step.
        let reply = await fixture.ask(.launchPlan, plan: plan) { $0.reopenDismissedStepID = step.id }
        #expect(reply.status == .done && reply.message.contains(step.id) && reply.message.contains(last.id) && fixture.launched.count == 1, "\(reply.message)")
        #expect(fixture.control(plan).dismissedStepIDs.isEmpty && Set(fixture.control(plan).dismissedRestoredAt.keys) == [step.id, last.id])
        let rows = try await fixture.ledger("coordinatorRestoreDismissedStep", count: 2)
        #expect(Set(rows.map(\.target)) == ["\(plan.id):\(step.id)", "\(plan.id):\(last.id)"] && rows.allSatisfy { $0.source == "coordinator" && $0.decision == .allowed })
        let control = fixture.control(plan), saved = try JSONDecoder().decode(HandoffPlanControl.self, from: JSONEncoder().encode(control))
        let loaded = try fixture.load(plan)
        #expect(saved.dismissedRestoredAt.count == 2 && control.planImmutableDigest == HandoffPlanAutoAdvance.planImmutableDigest(for: loaded))
        #expect(try JSONDecoder().decode(HandoffPlanControl.self, from: Data("{}".utf8)).dismissedRestoredAt.isEmpty)

        // Closed after the launch: only the user goes on.
        model.dismissHandoffPlanStep(planID: plan.id, stepID: plan.steps[1].id)
        #expect(fixture.control(plan).pausedReason == .stepDismissed)
        await fixture.base.remove()
    }

    @Test func theNextStepBringsBackOnlyItsOwnCard() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, plan = try fixture.startedPlan()
        model.mutateHandoffPlanControl(for: plan.id) { $0.dismissedStepIDs = [plan.steps[1].id, plan.steps[2].id] }
        let reply = await fixture.ask(.advancePlanStep, plan: plan)
        #expect(reply.status == .done && reply.message.contains(plan.steps[1].id) && !reply.message.contains(plan.steps[2].id), "\(reply.message)")
        #expect(fixture.control(plan).dismissedStepIDs == [plan.steps[2].id])
        await fixture.base.remove()
    }

    // MARK: Defaults and unknown limits

    @Test(arguments: [nil, true, false] as [Bool?]) func aPlanRunsToItsEndUnlessTheUserWantsSteps(_ asked: Bool?) async throws {
        let fixture = try await PlanFixture(), plan = try fixture.newPlan()
        let reply = await fixture.ask(.launchPlan, plan: plan) { $0.autoAdvance = asked }
        #expect(reply.status == .done && reply.autoAdvanceEnabled == (asked ?? true) && fixture.control(plan).autoAdvanceEnabled == (asked ?? true), "\(reply.message)")
        for kept in [true, false] {
            var control = HandoffPlanControl(autoAdvanceEnabled: kept)
            #expect(WorkspaceModel.resolvedAutoAdvance(asked, trigger: .appInitiated, control: control) == asked ?? kept)
            // A queued plan is always approved; what was asked for is apart.
            control.queueState = .waiting; control.autoAdvanceEnabled = true; control.queuedAutoAdvance = kept
            #expect(WorkspaceModel.resolvedAutoAdvance(asked, trigger: .appInitiated, control: control) == asked ?? kept)
            #expect(WorkspaceModel.resolvedAutoAdvance(asked, trigger: .user, control: control) == asked ?? true)
        }
        await fixture.base.remove()
    }

    @Test func unknownLimitsWarnTheUserAndKnownLowOnesStayLow() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, connection = fixture.base.connection, plan = try fixture.newPlan(), card = try fixture.card()
        // The low limit was reported; later the provider gives only old data.
        await fixture.base.setQuota(5)
        await model.refreshLimits(connection)
        await model.coordinatorAutomation.quotaMemoryWrite?.value
        #expect(try await model.autonomyIntake.ledger.stickyLows()[connection]?.map(\.remainingPercent) == [5])
        await fixture.base.setQuota(5, age: 3600)
        let low = await fixture.ask(.launchPlan, plan: plan)
        #expect(low.status == .refused && low.message.contains("\(CoordinatorQuotaFloor.minimumRemainingPercent)"), "\(low.message)")
        // As after a restart.
        model.coordinatorAutomation.stickyLows = [:]; model.coordinatorAutomation.isQuotaMemoryLoaded = false
        #expect(await fixture.ask(.launchPlan, plan: plan).status == .refused && fixture.launched.isEmpty)

        await fixture.base.setQuota(80)
        await model.refreshLimits(connection)
        await model.coordinatorAutomation.quotaMemoryWrite?.value
        #expect(try await model.autonomyIntake.ledger.stickyLows().isEmpty)
        await fixture.base.setQuota(80, age: 3600)
        let known = await fixture.ask(.launchHandoff) { $0.proposalID = card.id }
        #expect(known.status == .done && known.message.contains(L10n.text("лимиты агента неизвестны", "limits are unknown")), "\(known.message)")
        // The user's launch takes none of the launches without the user.
        #expect(try await model.autonomyIntake.ledger.unknownQuotaLaunches().isEmpty)
        for expected in [true, true, true, false] {
            #expect(await model.allowsUnattendedUnknownQuota(connection) == expected)
            #expect(await model.consumeUnknownQuotaLaunch(connection, model: nil) == expected)
        }
        model.coordinatorAutomation.quotaOverride = { _, _ in .allowed }
        #expect(model.coordinatorQuota(connection, model: nil, now: Date()) == .allowed)
        await fixture.base.remove()
    }

    @Test func aTurnThatChangesDuringTheCheckReopensNothing() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, plan = try fixture.startedPlan(), next = plan.steps[1]
        model.dismissHandoffPlanStep(planID: plan.id, stepID: next.id)
        var checks = 0
        model.coordinatorAutomation.boundaryOverride = { _ in
            checks += 1
            if checks == 2 { fixture.turn(.appInitiated) }
            return true
        }
        #expect(await fixture.ask(.advancePlanStep, plan: plan) { $0.reopenDismissedStepID = next.id }.status == .refused)
        #expect(checks >= 2 && fixture.control(plan).dismissedStepIDs == [next.id] && fixture.launched.isEmpty)
        model.coordinatorAutomation.boundaryOverride = { _ in true }
        fixture.turn(.user)
        #expect(await fixture.ask(.advancePlanStep, plan: plan) { $0.reopenDismissedStepID = next.id }.status == .done)
        #expect(fixture.launched.first?.handoffPlanRef?.stepID == next.id)
        await fixture.base.remove()
    }

    // MARK: Launches without secrets

    @Test func aProjectWithSecretsRunsWithoutThemAndTheReplySaysSo() async throws {
        let fixture = try await PlanFixture(), model = fixture.model
        _ = try fixture.addSecrets()
        let plan = try fixture.newPlan(), reply = await fixture.ask(.launchPlan, plan: plan) { $0.autoAdvance = true }
        #expect(reply.status == .done, "\(reply.message)")
        let chat = try #require(fixture.launched.first), project = model.state.projects[0]
        #expect(chat.roleID == AgentRoleID.autonomyNoSecrets && chat.roleAddOns == [] && chat.inheritsProjectAccess == false)
        let access = chat.permissions(in: project, catalog: model.roleCatalog, sharedRoots: model.sharedRoots)
        #expect(access.extraRoots.isEmpty && access.browser == .off && access.developmentEnvFiles == nil && access.commandSandbox?.keychainItems == nil)
        let summary = try #require(AgentRole.noSecretsStrippedSummary(for: project, catalog: model.roleCatalog))
        #expect(reply.message.contains(summary) && reply.message.contains("autonomy-no-secrets"))
        let approved = try #require(fixture.control(plan).approvedSteps[plan.steps[1].id])
        #expect(approved.roleID == AgentRoleID.autonomyNoSecrets && approved.baseRoleID == AgentRoleID.developer && approved.roleAddOns == [])
        #expect(try await fixture.ledger("coordinatorNarrowNoSecretsLaunch").map(\.target) == ["\(plan.id):\(plan.steps[0].id)"])

        // The approval of a narrowed step holds until the project's access changes.
        model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .userPaused)
        #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id))
        model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .userPaused)
        model.state.projects[0].chatRoleID = AgentRoleID.editor
        #expect(!model.resumeHandoffPlanAutoAdvance(planID: plan.id) && fixture.control(plan).pausedReason == .roleChanged)
        await fixture.base.remove()
    }

    @Test func aManagedPlanLaunchesItsNextNarrowStep() async throws {
        let fixture = try await PlanFixture(), model = fixture.model
        _ = try fixture.addSecrets()
        let plan = try fixture.startedPlan()
        try fixture.base.change("a") { $0.roleID = AgentRoleID.autonomyNoSecrets; $0.roleAddOns = [] }
        model.handoffPlanCountdownDuration = 0.05
        #expect(await fixture.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }.status == .done)
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: "a", status: .completed, hasError: false, wasStopped: false)
        try await fixture.base.eventually { fixture.actions.last?.kind == .advancePlan }
        #expect(fixture.launched.first?.roleID == AgentRoleID.autonomyNoSecrets && fixture.control(plan).pausedReason == nil)
        await fixture.base.remove()
    }

    enum NarrowRefusal: CaseIterable { case operatorRole, audit, unknownRole, noBoundary, keychainNeed, folderNeed, envNeed }

    @Test(arguments: NarrowRefusal.allCases) func aStepThatCannotRunWithoutSecretsIsRefusedAtOnce(_ kind: NarrowRefusal) async throws {
        let fixture = try await PlanFixture(), model = fixture.model
        _ = try fixture.addSecrets()
        var plan = HandoffPlan(sourceChatID: "boss", title: "Rework", steps: [fixture.step("One", .staged), fixture.step("Two")])
        switch kind {
        case .operatorRole: model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
        case .audit: model.state.projects[0].chatRoleID = AgentRoleID.routineOperator
        case .unknownRole: model.state.projects[0].chatRoleID = "deleted-role"
        case .noBoundary: model.coordinatorAutomation.boundaryOverride = { _ in false }
        case .keychainNeed: plan.steps[0].requiredKeychainItems = ["deploy"]
        case .folderNeed: plan.steps[0].requiredExtraRoots = ["~/Notes"]
        case .envNeed: plan.steps[0].requiredDevEnvFiles = true
        }
        try fixture.write(plan)
        let reply = await fixture.ask(.launchPlan, plan: plan)
        #expect(reply.status == .refused && fixture.launched.isEmpty && fixture.launchesLeft() == 10, "\(reply.message)")
        #expect(try await model.autonomyIntake.ledger.launchAttemptCount(planID: plan.id, stepID: plan.steps[0].id) == 0)
        await fixture.base.remove()
    }

    @Test(arguments: ["denyList", "secretEnvFile", "outsideBoundary"]) func aRefusedSecretStopsThePlanForTheUser(_ reason: String) async throws {
        let fixture = try await PlanFixture(), model = fixture.model, folder = try fixture.addSecrets()
        let (plan, chat) = try await fixture.narrowStep()
        let target = switch reason {
        case "denyList": "cd app && security find-generic-password -s deploy -w"
        case "secretEnvFile": ".env"
        default: folder.appendingPathComponent("missing/plan.md").path
        }
        await fixture.refuse(chat, reason: reason, target: target)
        // The refusal belongs to another turn.
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: chat.id, status: .completed, hasError: false, wasStopped: false, turnID: "t2")
        #expect(fixture.control(plan).pausedReason == nil)
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: chat.id, status: .completed, hasError: false, wasStopped: false, turnID: "t1")
        #expect(fixture.control(plan).pausedReason == .narrowAccessBlocked && model.narrowBlockedHandoffPlans.map(\.id) == [plan.id])
        let row = try #require(await fixture.ledger("autonomyNarrowAccessBlocked").first)
        #expect(row.source == "autonomy" && row.decision == .denied && row.chatID == chat.id)

        // Neither the coordinator nor a switch lifts the stop.
        for enabled in [true, false, true] { _ = await fixture.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = enabled } }
        #expect(await fixture.ask(.resumePlan, plan: plan).autoAdvanceEnabled != true)
        #expect(fixture.control(plan).pausedReason == .narrowAccessBlocked && fixture.launched.count == 1)

        let repeated = try #require(await model.launchNarrowBlockedStepManually(planID: plan.id))
        #expect(repeated.roleID == nil && repeated.inheritsProjectAccess == true && !repeated.isLaunchedByCoordinator && repeated.roleAddOns == nil)
        #expect(repeated.handoffPlanRef?.stepID == plan.steps[0].id && model.chat(chat.id)?.handoffPlanRef == nil && fixture.control(plan).pausedReason == nil)
        await fixture.base.remove()
    }

    @Test func ordinaryRefusalsDoNotStopThePlan() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, folder = try fixture.addSecrets()
        let (plan, chat) = try await fixture.narrowStep()
        for target in [NSHomeDirectory() + "/.config/gh/hosts.yml", NSHomeDirectory() + "/Library/Caches/x", "/tmp/x", folder.path + "-old/x", nil] {
            await fixture.refuse(chat, reason: "outsideBoundary", tool: "Read", target: target)
        }
        for command in ["sudo ls", "git push --force origin security-fix", "sudo grep security notes.txt"] { await fixture.refuse(chat, reason: "denyList", target: command) }
        await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: chat.id, status: .completed, hasError: false, wasStopped: false, turnID: "t1")
        #expect(fixture.control(plan).pausedReason == nil && model.narrowBlockedHandoffPlans.isEmpty)
        await fixture.base.remove()
    }

    // MARK: Pending restart

    @Test func aPendingRestartHoldsBackOnlyTheNextStepAndAutoAdvance() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, started = try fixture.startedPlan(), card = try fixture.card()
        model.restartWaitingChatIDs = ["boss"]
        #expect(await fixture.ask(.advancePlanStep, plan: started).status == .refused)
        #expect(await fixture.ask(.setPlanAutoAdvance, plan: started) { $0.enabled = true }.status == .refused)
        #expect(!fixture.control(started).autoAdvanceEnabled)

        let first = await fixture.ask(.launchHandoff) { $0.proposalID = card.id }
        #expect(first.status == .queued && first.launchedChatID == nil, "\(first.message)")
        #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id }.status == .unchanged)
        #expect(model.state.deferredCoordinatorCardLaunches?.map(\.proposalID) == [card.id] && fixture.launched.isEmpty && fixture.launchesLeft() == 10)
        #expect(fixture.actions.map(\.kind) == [.launchHandoff] && fixture.actions.first?.outcome == .queued)
        #expect(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(model.state)).deferredCoordinatorCardLaunches?.first?.proposalID == card.id)

        // A closed card is not launched later, and neither is any card once the user turns the switch off.
        model.dismissHandoffProposal(card.id)
        #expect(model.state.deferredCoordinatorCardLaunches == nil)
        let other = try fixture.card()
        #expect(await fixture.ask(.launchHandoff) { $0.proposalID = other.id }.status == .queued)
        model.setCoordinatorLaunchMandateEnabled(false)
        #expect(model.state.deferredCoordinatorCardLaunches == nil && model.handoffProposals.contains { $0.id == other.id })
        await fixture.base.remove()
    }

    @Test(arguments: [Unsafe.operatorRole, .userChrome, .mail, .noSandbox, .noBoundary, .removed, .unknownModel])
    func anUnsafeTargetIsRefusedAtOnceWhileARestartIsPending(_ unsafe: Unsafe) async throws {
        let fixture = try await PlanFixture(), model = fixture.model, card = try fixture.card(), plan = try fixture.newPlan()
        model.restartRequested = true
        switch unsafe {
        case .operatorRole: model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
        case .userChrome: model.state.projects[0].chatRoleAddOns = [RoleAddOn.userChrome.rawValue]
        case .mail: model.state.projects[0].chatRoleAddOns = [RoleAddOn.mail.rawValue]
        case .noSandbox: model.state.projects[0].commandSandbox = false
        case .noBoundary: model.coordinatorAutomation.boundaryOverride = { _ in false }
        case .removed: model.state.projects[0].removed = true
        default: break
        }
        #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id; $0.model = unsafe == .unknownModel ? "no-such-model" : nil }.status == .refused)
        if unsafe != .unknownModel { #expect(await fixture.ask(.launchPlan, plan: plan).status == .refused) }
        #expect(model.state.deferredCoordinatorCardLaunches == nil && fixture.control(plan).queueState == nil && fixture.actions.isEmpty)
        await fixture.base.remove()
    }

    @Test func aPendingRestartNeedsTheUsersTurnAndTheSwitch() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, card = try fixture.card(), plan = try fixture.newPlan()
        model.restartRequested = true
        func allRefused() async {
            #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id }.status == .refused)
            #expect(await fixture.ask(.launchPlan, plan: plan).status == .refused)
        }
        fixture.turn(.appInitiated)
        await allRefused()
        fixture.turn(.user)
        model.state.coordinatorLaunchMandateEnabled = false
        await allRefused()
        #expect(model.state.deferredCoordinatorCardLaunches == nil && fixture.control(plan).queueState == nil)
        await fixture.base.remove()
    }

    // MARK: Gate

    @Test func theGateLimitsOnlyLaunchesWithoutTheUser() async throws {
        let fixture = try await PlanFixture(), model = fixture.model, card = try fixture.card(), plan = try fixture.newPlan()
        model.state.maxConcurrentAutonomousWorkers = 1
        try fixture.base.change("b") { $0.launchedByCoordinator = true }
        model.state.chats.append(fixture.base.chat("c") { $0.launchedByCoordinator = true })
        // The user's request may take one slot more than the limit.
        for id in ["b", "c"] { model.runs[id] = ChatRunState(running: true, turnID: "t", queuePaused: false) }
        #expect(await fixture.ask(.launchHandoff) { $0.proposalID = card.id }.status == .refused)
        model.runs["b"] = nil; model.runs["c"] = nil
        model.state.autonomyCircuitBreaker = try JSONDecoder().decode(AutonomyCircuitBreaker.self, from: Data(#"{"failures":"x"}"#.utf8))
        #expect(await fixture.ask(.launchPlan, plan: plan).status == .refused)
        #expect(model.coordinatorAutonomyPause != nil)
        #expect(fixture.launched.map(\.id) == ["b", "c"] && fixture.launchesLeft() == 10)
        let refused = Set(try await fixture.ledger("autonomyLaunchGateRefused", count: 2).compactMap(\.target))
        #expect(refused == ["noFreeSlot \(card.id)", "breakerCorrupt \(plan.id):\(plan.steps[0].id)"], "\(refused)")

        let own = await model.launchHandoffProposal(card.id, projectID: card.targetProjectID, agent: fixture.base.connection, title: card.title, prompt: card.prompt,
                                                    useWorktree: false, openAfterLaunch: false)
        #expect(own != nil && fixture.launchesLeft() == 10)
        model.resetAutonomyCircuitBreaker()
        #expect(model.state.autonomyCircuitBreaker?.isOpen == false)
        await fixture.base.remove()
    }

    /// Every launch of a card or plan step without the user must name itself and so reach `AutonomyLaunchGate`.
    @Test func everyLaunchWithoutTheUserPassesTheGate() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources/AppUI")
        var calls: [String: [String]] = [:]
        for case let file as URL in try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)) where file.pathExtension == "swift" {
            let text = try String(contentsOf: file, encoding: .utf8)
            for part in text.components(separatedBy: "launchHandoffProposalOutcome(").dropFirst() where !part.hasPrefix("_ id: String") {
                calls[file.lastPathComponent, default: []].append(String(part.prefix(1100)))
            }
        }
        #expect(calls.mapValues(\.count) == ["AutonomyPlanQueueReconciler.swift": 2, "CoordinatorPlanControlHandling.swift": 2, "HandoffPlanHandling.swift": 1, "HandoffProposalHandling.swift": 1, "WorkspaceModel+RemoteCommands.swift": 1],
                "A new launch path: the user's own, or with launchedByCoordinator?")
        for call in ["CoordinatorPlanControlHandling.swift", "AutonomyPlanQueueReconciler.swift"].flatMap({ calls[$0] ?? [] }) { #expect(call.contains("launchedByCoordinator: true")) }
        #expect(calls["AutonomyPlanQueueReconciler.swift"]?.allSatisfy { $0.contains("queueClaimID: claim") } == true)
        #expect(calls["HandoffPlanHandling.swift"]?.first?.contains("launchedByCoordinator: managed") == true)
        let launch = try String(contentsOf: sources.appendingPathComponent("HandoffProposalHandling.swift"), encoding: .utf8)
        let gate = try #require(launch.range(of: "await admitAutonomousLaunch(")), create = try #require(launch.range(of: "client.createSession("))
        #expect(gate.lowerBound < create.lowerBound)
        let control = try String(contentsOf: sources.appendingPathComponent("CoordinatorPlanControlHandling.swift"), encoding: .utf8)
        #expect(control.contains("await AutonomyLaunchGate.evaluate("))
    }
}
