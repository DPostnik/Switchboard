import Foundation
import Testing
import AgentContract
@testable import AppCore

@Test func handoffPlanControlDecodesStage1aPayloadBackwardCompatibly() throws {
    let legacyJSON = """
    {
      "stepChatIDs": {"step-1": "chat-1"},
      "stepLaunchStates": {"step-1": "launched"},
      "dismissedStepIDs": [],
      "skippedStepIDs": [],
      "manualStepCompletions": {}
    }
    """
    let control = try JSONDecoder().decode(HandoffPlanControl.self, from: Data(legacyJSON.utf8))
    #expect(control.stepChatIDs["step-1"] == "chat-1")
    #expect(control.stepLaunchStates["step-1"] == .launched)
    #expect(control.autoAdvanceEnabled == false)
    #expect(control.autoAdvanceOpenChat == false)
    #expect(control.planImmutableDigest == nil)
    #expect(control.approvedSteps.isEmpty)
    #expect(control.pausedReason == nil)
    #expect(control.evaluatedAutoAdvanceStepIDs.isEmpty)
    #expect(control.coordinatorManagedAutoAdvance == nil)
}

@Test func handoffPlanPauseReasonsHaveNonEmptyRUAndENCopy() {
    for reason in HandoffPlanPauseReason.allCases {
        #expect(!reason.localizedDescription(language: .russian).isEmpty)
        #expect(!reason.localizedDescription(language: .english).isEmpty)
    }
    #expect(HandoffPlanPauseReason.planModified.requiresReapproval)
    #expect(HandoffPlanPauseReason.proposalMismatch.requiresReapproval)
    #expect(HandoffPlanPauseReason.roleChanged.requiresReapproval)
    #expect(!HandoffPlanPauseReason.userPaused.requiresReapproval)
    #expect(HandoffPlanPauseReason.userPaused.isTransient)
    for reason in [HandoffPlanPauseReason.stepNotDone, .coordinatorPaused, .coordinatorMandatePaused] { #expect(reason.isTransient) }
    #expect(!HandoffPlanPauseReason.coordinatorGuardrailBlocked.isTransient && HandoffPlanPauseReason.coordinatorGuardrailBlocked.requiresReapproval)
    #expect(HandoffPlanPauseReason.appRestarted.isTransient)
    #expect(HandoffPlanPauseReason.boundaryCrossing.isBoundaryCrossing)
    #expect(!HandoffPlanPauseReason.boundaryCrossing.isTransient)
    #expect(!HandoffPlanPauseReason.narrowAccessBlocked.isTransient && !HandoffPlanPauseReason.narrowAccessBlocked.requiresReapproval)
}

@Test func queuePausesFollowTheResumeMatrixAndOnlyTheQueueWaitsResumeThemselves() {
    let matrix: [(HandoffPlanPauseReason, transient: Bool, reapproval: Bool, detail: Bool)] = [
        (.queuedWaiting, false, false, false), (.queuedPredecessorFailed, false, true, true), (.queuedExpired, false, true, true),
        (.queuedQuotaWait, true, false, true), (.queuedCapacityWait, true, false, true),
        (.yieldedToUser, true, false, true), (.ambiguousPromotedPlans, false, true, true)]
    for (reason, transient, reapproval, detail) in matrix {
        #expect(reason.isTransient == transient && reason.requiresReapproval == reapproval, "\(reason)")
        var control = HandoffPlanControl(pausedReason: .targetUnavailable, pausedDetail: "Why")
        control.pausedReason = reason
        #expect(control.pausedDetail == (detail ? "Why" : nil), "\(reason)")
    }
    #expect(HandoffPlanPauseReason.allCases.filter(\.isAutoResumableByQueue) == [.queuedQuotaWait, .queuedCapacityWait, .yieldedToUser])
}

@Test func queueFieldsRoundTripAndAnUnknownStateFailsClosed() throws {
    let date = Date(timeIntervalSince1970: 1_000)
    let control = HandoffPlanControl(pausedReason: .queuedWaiting, queueState: .waiting, queuedAfterPlanID: "a", queuedForProjectID: UUID(), queuedAt: date,
                                     queuedEligibleSince: date, queuedAutoAdvance: true, queuedByCoordinatorChatID: "c", queuedLaunchClaimID: "claim",
                                     resumeAfter: date, transientWaitSince: date)
    let data = try JSONEncoder().encode(control)
    #expect(try JSONDecoder().decode(HandoffPlanControl.self, from: data) == control)
    var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    json["queueState"] = "from_newer_build"
    #expect(try JSONDecoder().decode(HandoffPlanControl.self, from: JSONSerialization.data(withJSONObject: json)).queueState == .predecessorFailed)
    #expect(try JSONDecoder().decode(HandoffPlanControl.self, from: Data("{}".utf8)) == HandoffPlanControl())
}

@Test func evaluateDecisionMatrixCoversAllCircuitBreakersAndNoops() {
    let projectA = UUID()
    let projectB = UUID()
    let agent = AgentConnectionID.appClaude
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: projectA, targetProjectName: "ProjA", prompt: "Do 1", status: .completed, summary: "Done 1")
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: projectA, targetProjectName: "ProjA", prompt: "Do 2", useWorktree: false, acceptanceCriteria: "Tests pass", status: .staged)
    let plan = HandoffPlan(sourceChatID: "creator", title: "Matrix Plan", steps: [step1, step2])

    let det2 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id)
    let proposal2 = HandoffProposal(
        id: det2,
        sourceChatID: "chat-1",
        targetProjectID: projectA,
        targetProjectName: "ProjA",
        title: step2.title,
        prompt: step2.prompt,
        useWorktree: step2.useWorktree,
        planID: plan.id,
        stepID: step2.id,
        stepPosition: 2,
        totalSteps: 2
    )

    let approved2 = HandoffPlanAutoAdvance.approvedStep(
        for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil
    )
    let baseControl = HandoffPlanControl(
        autoAdvanceEnabled: true,
        autoAdvanceOpenChat: true,
        planImmutableDigest: HandoffPlanAutoAdvance.planImmutableDigest(for: plan),
        approvedSteps: [step2.id: approved2]
    )

    func makeInput(
        plan: HandoffPlan? = plan,
        currentStepID: String? = step1.id,
        control: HandoffPlanControl = baseControl,
        turnStatus: AgentExecutionOutcome = .completed,
        hasError: Bool = false,
        wasStopped: Bool = false,
        hasLimitResume: Bool = false,
        isChatIdleForAutoAdvance: Bool = true,
        hasPendingApproval: Bool = false,
        hasOpenSettingsProposal: Bool = false,
        isRestartPending: Bool = false,
        isShuttingDown: Bool = false,
        alreadyLaunchedStepIDs: Set<String> = [],
        matchingProposal: HandoffProposal? = proposal2,
        currentEffectiveRoleID: String = AgentRoleID.developer,
        currentRoleIsUnrestricted: Bool = false,
        nextEffectiveRoleID: String? = AgentRoleID.developer,
        nextRoleIsUnrestricted: Bool = false,
        targetProjectExists: Bool = true,
        targetAgentAvailable: Bool = true,
        targetRoleSupported: Bool = true,
        hasUnmergedWorktreeCommits: Bool = false,
        currentTurnWaitsForUser: Bool = false,
        coordinatorBlock: HandoffPlanPauseReason? = nil
    ) -> HandoffPlanAutoAdvance.Input {
        HandoffPlanAutoAdvance.Input(
            plan: plan,
            currentStepID: currentStepID,
            control: control,
            turnStatus: turnStatus,
            hasError: hasError,
            wasStopped: wasStopped,
            hasLimitResume: hasLimitResume,
            isChatIdleForAutoAdvance: isChatIdleForAutoAdvance,
            hasPendingApproval: hasPendingApproval,
            hasOpenSettingsProposal: hasOpenSettingsProposal,
            isRestartPending: isRestartPending,
            isShuttingDown: isShuttingDown,
            alreadyLaunchedStepIDs: alreadyLaunchedStepIDs,
            matchingProposal: matchingProposal,
            currentEffectiveRoleID: currentEffectiveRoleID,
            currentRoleIsUnrestricted: currentRoleIsUnrestricted,
            nextEffectiveRoleID: nextEffectiveRoleID,
            nextRoleIsUnrestricted: nextRoleIsUnrestricted,
            targetProjectExists: targetProjectExists,
            targetAgentAvailable: targetAgentAvailable,
            targetRoleSupported: targetRoleSupported,
            hasUnmergedWorktreeCommits: hasUnmergedWorktreeCommits,
            currentTurnWaitsForUser: currentTurnWaitsForUser,
            coordinatorAutoAdvanceBlockedReason: coordinatorBlock
        )
    }

    // A step that was not done, or that waits for the user, never starts the next one.
    var notDone = plan
    notDone.steps[0].result = .notDone
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(plan: notDone)) == .pause(.stepNotDone))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(currentTurnWaitsForUser: true)) == .pause(.pendingApproval))
    // The coordinator's limits hold only the plans it manages.
    var managed = baseControl
    managed.coordinatorManagedAutoAdvance = true
    for reason in [HandoffPlanPauseReason.coordinatorMandatePaused, .coordinatorGuardrailBlocked] {
        #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(control: managed, coordinatorBlock: reason)) == .pause(reason))
    }
    if case .startCountdown = HandoffPlanAutoAdvance.evaluate(input: makeInput(coordinatorBlock: .coordinatorGuardrailBlocked)) {} else {
        Issue.record("The user's own plan must not stop at the coordinator's limits")
    }

    // Happy path -> startCountdown.
    if case .startCountdown(let p, let next, let cfg) = HandoffPlanAutoAdvance.evaluate(input: makeInput()) {
        #expect(p.id == det2)
        #expect(next.id == step2.id)
        #expect(cfg.agent == agent)
        #expect(cfg.openChat == true)
    } else {
        Issue.record("Expected startCountdown on clean happy path")
    }

    // Noop cases.
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(plan: nil)) == .noop)
    var disabledControl = baseControl
    disabledControl.autoAdvanceEnabled = false
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(control: disabledControl)) == .noop)
    var alreadyPaused = baseControl
    alreadyPaused.pausedReason = .userPaused
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(control: alreadyPaused)) == .noop)
    var alreadyEvaluated = baseControl
    alreadyEvaluated.evaluatedAutoAdvanceStepIDs.insert(step2.id)
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(control: alreadyEvaluated)) == .noop)
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(alreadyLaunchedStepIDs: [step2.id])) == .noop)

    // Multi-turn step (clean turn, step not yet completed) -> .noop (toggle stays armed).
    var multiTurnPlan = plan
    multiTurnPlan.steps[0].status = .staged
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(plan: multiTurnPlan)) == .noop)

    // Cancelled plan -> .pause(.planCancelled).
    var cancelledControl = baseControl
    cancelledControl.cancelledAt = Date()
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(control: cancelledControl)) == .pause(.planCancelled))

    // Turn failures / stop / limit.
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(hasLimitResume: true)) == .pause(.limitReached))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(turnStatus: .cancelled, wasStopped: true)) == .pause(.turnStopped))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(hasError: true)) == .pause(.turnFailed))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(turnStatus: .failed)) == .pause(.turnFailed))

    // Approvals, settings proposals, restart, busy, dismissed.
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(hasPendingApproval: true)) == .pause(.pendingApproval))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(hasOpenSettingsProposal: true)) == .pause(.settingsProposalOpen))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(isRestartPending: true)) == .pause(.restartPending))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(isShuttingDown: true)) == .pause(.restartPending))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(isChatIdleForAutoAdvance: false)) == .pause(.chatBusy))
    var dismissedControl = baseControl
    dismissedControl.dismissedStepIDs.insert(step2.id)
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(control: dismissedControl)) == .pause(.stepDismissed))

    // Target availability & Operator ban.
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(targetProjectExists: false)) == .pause(.targetUnavailable))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(targetAgentAvailable: false)) == .pause(.targetUnavailable))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(targetRoleSupported: false)) == .pause(.targetUnavailable))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(currentEffectiveRoleID: AgentRoleID.fullOperator)) == .pause(.operatorRoleNotAutoLaunched))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(nextEffectiveRoleID: AgentRoleID.fullOperator)) == .pause(.operatorRoleNotAutoLaunched))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(nextRoleIsUnrestricted: true)) == .pause(.operatorRoleNotAutoLaunched))

    // Plan modified / role changed / missing proposal / proposal mismatch.
    var mutatedPlan = plan
    mutatedPlan.steps[1].prompt = "Tampered prompt"
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(plan: mutatedPlan)) == .pause(.planModified))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(nextEffectiveRoleID: AgentRoleID.editor)) == .pause(.roleChanged))
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(matchingProposal: nil)) == .pause(.missingProposal))
    var tamperedProposal = proposal2
    tamperedProposal.prompt = "Injected prompt"
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(matchingProposal: tamperedProposal)) == .pause(.proposalMismatch))

    // Boundary crossing (different project OR different role).
    let step2OtherProject = HandoffPlanStep(id: step2.id, title: step2.title, targetProjectID: projectB, targetProjectName: "ProjB", prompt: step2.prompt, status: .staged)
    let crossPlan = HandoffPlan(id: plan.id, sourceChatID: "creator", title: plan.title, steps: [step1, step2OtherProject])
    var crossControl = baseControl
    crossControl.planImmutableDigest = HandoffPlanAutoAdvance.planImmutableDigest(for: crossPlan)
    crossControl.approvedSteps[step2.id] = HandoffPlanAutoAdvance.approvedStep(
        for: step2OtherProject, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil
    )
    var crossProposal = proposal2
    crossProposal.targetProjectID = projectB
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(plan: crossPlan, control: crossControl, matchingProposal: crossProposal)) == .pause(.boundaryCrossing))

    // Unmerged worktree commits pause when next step uses worktree: false.
    #expect(HandoffPlanAutoAdvance.evaluate(input: makeInput(hasUnmergedWorktreeCommits: true)) == .pause(.unmergedWorktreeCommits))

    // The same role ID with other rights pauses; a step approved before profile digests existed is checked by ID only.
    var changed = AgentRoleCatalog.preset(AgentRoleID.developer)
    let developerDigest = HandoffPlanAutoAdvance.roleProfileDigest(for: changed)
    changed.titleEN = "Renamed"
    #expect(HandoffPlanAutoAdvance.roleProfileDigest(for: changed) == developerDigest)
    changed.profile.network.toggle()
    let changedDigest = HandoffPlanAutoAdvance.roleProfileDigest(for: changed)
    #expect(changedDigest != developerDigest)
    var profileControl = baseControl
    profileControl.approvedSteps[step2.id]?.roleProfileDigest = developerDigest
    var profileInput = makeInput(control: profileControl)
    profileInput.nextRoleProfileDigest = changedDigest
    #expect(HandoffPlanAutoAdvance.evaluate(input: profileInput) == .pause(.roleChanged))
    profileInput.nextRoleProfileDigest = developerDigest
    guard case .startCountdown = HandoffPlanAutoAdvance.evaluate(input: profileInput) else { Issue.record("an unchanged role was refused"); return }
    profileInput = makeInput()
    profileInput.nextRoleProfileDigest = changedDigest
    guard case .startCountdown = HandoffPlanAutoAdvance.evaluate(input: profileInput) else { Issue.record("a legacy approval was refused"); return }
}

@Test func threeStepChainPerformsTwoConsecutiveAutoAdvancesWithStableDigests() {
    let project = UUID()
    let agent = AgentConnectionID.originalCodex
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project, targetProjectName: "Repo", prompt: "Implement core", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project, targetProjectName: "Repo", prompt: "Wire UI", status: .pending)
    let step3 = HandoffPlanStep(title: "Step 3", targetProjectID: project, targetProjectName: "Repo", prompt: "Add tests", status: .pending)
    var plan = HandoffPlan(sourceChatID: "creator", title: "3-Step Relay", steps: [step1, step2, step3])

    // User opts into autoAdvance before step 1 finishes: approve all remaining steps once.
    var control = HandoffPlanControl(
        autoAdvanceEnabled: true,
        autoAdvanceOpenChat: false,
        planImmutableDigest: HandoffPlanAutoAdvance.planImmutableDigest(for: plan),
        approvedSteps: [
            step1.id: HandoffPlanAutoAdvance.approvedStep(for: step1, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil),
            step2.id: HandoffPlanAutoAdvance.approvedStep(for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil),
            step3.id: HandoffPlanAutoAdvance.approvedStep(for: step3, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil),
        ]
    )

    // Transition 1 -> 2: step 1 mutates runtime fields (status, summary, commitSHA, nextStepNotes); step 2 becomes staged.
    plan.steps[0].status = .completed
    plan.steps[0].summary = "Core built"
    plan.steps[0].commitSHA = "abcdef1"
    plan.steps[0].nextStepNotes = "Wire the popover"
    plan.steps[1].status = .staged
    let det2 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id)
    plan.steps[1].proposalID = det2
    let prop2 = HandoffProposal(id: det2, sourceChatID: "chat-1", targetProjectID: project, targetProjectName: "Repo", title: step2.title, prompt: step2.prompt, useWorktree: false, planID: plan.id, stepID: step2.id, stepPosition: 2, totalSteps: 3)

    let decision1 = HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step1.id, control: control, matchingProposal: prop2))
    guard case .startCountdown(let p2, let next2, let cfg2) = decision1 else {
        Issue.record("Expected auto-advance countdown from step 1 -> step 2, got \(decision1)")
        return
    }
    #expect(p2.id == det2)
    #expect(next2.id == step2.id)
    #expect(cfg2.nextStepID == step2.id)
    control.evaluatedAutoAdvanceStepIDs.insert(step2.id)
    control.stepLaunchStates[step2.id] = .launched

    // Transition 2 -> 3: step 2 mutates runtime fields; step 3 becomes staged. Digests MUST still match!
    plan.steps[1].status = .completed
    plan.steps[1].summary = "UI wired"
    plan.steps[1].commitSHA = "1234567"
    plan.steps[2].status = .staged
    let det3 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step3.id)
    plan.steps[2].proposalID = det3
    let prop3 = HandoffProposal(id: det3, sourceChatID: "chat-2", targetProjectID: project, targetProjectName: "Repo", title: step3.title, prompt: step3.prompt, useWorktree: false, planID: plan.id, stepID: step3.id, stepPosition: 3, totalSteps: 3)

    let decision2 = HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step2.id, control: control, matchingProposal: prop3))
    guard case .startCountdown(let p3, let next3, let cfg3) = decision2 else {
        Issue.record("Expected auto-advance countdown from step 2 -> step 3, got \(decision2)")
        return
    }
    #expect(p3.id == det3)
    #expect(next3.id == step3.id)
    #expect(cfg3.nextStepID == step3.id)
    control.evaluatedAutoAdvanceStepIDs.insert(step3.id)
    control.stepLaunchStates[step3.id] = .launched

    // Step 3 completes -> no more steps -> .noop.
    plan.steps[2].status = .completed
    let decision3 = HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step3.id, control: control))
    #expect(decision3 == .noop)
}

@Test func handoffPlanApprovedStepLegacyDecodeNormalizationAndV1V2Digests() throws {
    let project = UUID()
    let agent = AgentConnectionID.appClaude
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project, targetProjectName: "Repo", prompt: "First", status: .completed)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project, targetProjectName: "Repo", prompt: "Second", status: .staged)
    let plan = HandoffPlan(sourceChatID: "creator", title: "Model Plan", steps: [step1, step2])
    let det2 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id)
    let prop2 = HandoffProposal(
        id: det2, sourceChatID: "chat-1", targetProjectID: project, targetProjectName: "Repo",
        title: step2.title, prompt: step2.prompt, useWorktree: false,
        planID: plan.id, stepID: step2.id, stepPosition: 2, totalSteps: 2
    )

    // 1. Legacy JSON without `model` and `effort` decodes to nil and matches v1 digest.
    let v1Digest = HandoffPlanAutoAdvance.stepDigest(
        for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil
    )
    let v1BlankDigest = HandoffPlanAutoAdvance.stepDigest(
        for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: "   ", effort: "\n"
    )
    #expect(v1Digest == v1BlankDigest)

    let agentJSON = String(data: try JSONEncoder().encode(agent), encoding: .utf8)!
    let legacyJSON = """
    {
      "agent": \(agentJSON),
      "roleID": null,
      "effectiveRoleID": "\(AgentRoleID.developer)",
      "digest": "\(v1Digest)"
    }
    """
    let decodedLegacy = try JSONDecoder().decode(HandoffPlanApprovedStep.self, from: Data(legacyJSON.utf8))
    #expect(decodedLegacy.model == nil)
    #expect(decodedLegacy.effort == nil)
    #expect(decodedLegacy.digest == v1Digest)

    // 2. Explicit model + effort produce distinct v2 digest, propagate into LaunchConfig, and detect tampering.
    let approvedV2 = HandoffPlanAutoAdvance.approvedStep(
        for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: "  gemini-4-neon ", effort: " high "
    )
    #expect(approvedV2.model == "gemini-4-neon")
    #expect(approvedV2.effort == "high")
    #expect(approvedV2.digest != v1Digest)

    let control = HandoffPlanControl(
        autoAdvanceEnabled: true,
        autoAdvanceOpenChat: false,
        planImmutableDigest: HandoffPlanAutoAdvance.planImmutableDigest(for: plan),
        approvedSteps: [step2.id: approvedV2]
    )
    let decision = HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step1.id, control: control, matchingProposal: prop2))
    guard case .startCountdown(_, _, let cfg) = decision else {
        Issue.record("Expected startCountdown with v2 approved model/effort, got \(decision)")
        return
    }
    #expect(cfg.model == "gemini-4-neon")
    #expect(cfg.effort == "high")

    var tamperedModel = control
    tamperedModel.approvedSteps[step2.id]?.model = "gemini-4-flash"
    #expect(HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step1.id, control: tamperedModel, matchingProposal: prop2)) == .pause(.planModified))

    var tamperedEffort = control
    tamperedEffort.approvedSteps[step2.id]?.effort = "medium"
    #expect(HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step1.id, control: tamperedEffort, matchingProposal: prop2)) == .pause(.planModified))

    // 3. Explicit roleAddOns produce v3 digest, propagate into LaunchConfig, canonicalize order, and detect tampering.
    let approvedV3 = HandoffPlanAutoAdvance.approvedStep(
        for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: "gemini-4-neon", effort: "high", roleAddOns: ["userChrome", "mail", "userChrome"]
    )
    #expect(approvedV3.roleAddOns == ["mail", "userChrome"])
    #expect(approvedV3.digest != approvedV2.digest)
    #expect(approvedV3.digest != v1Digest)

    let approvedV3Empty = HandoffPlanAutoAdvance.approvedStep(
        for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: "gemini-4-neon", effort: "high", roleAddOns: []
    )
    #expect(approvedV3Empty.roleAddOns == [])
    #expect(approvedV3Empty.digest != approvedV2.digest)
    #expect(approvedV3Empty.digest != approvedV3.digest)

    let controlV3 = HandoffPlanControl(
        autoAdvanceEnabled: true,
        autoAdvanceOpenChat: false,
        planImmutableDigest: HandoffPlanAutoAdvance.planImmutableDigest(for: plan),
        approvedSteps: [step2.id: approvedV3]
    )
    let decisionV3 = HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step1.id, control: controlV3, matchingProposal: prop2))
    guard case .startCountdown(_, _, let cfgV3) = decisionV3 else {
        Issue.record("Expected startCountdown with v3 roleAddOns, got \(decisionV3)")
        return
    }
    #expect(cfgV3.roleAddOns == ["mail", "userChrome"])

    var tamperedAddOns = controlV3
    tamperedAddOns.approvedSteps[step2.id]?.roleAddOns = ["mail"]
    #expect(HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step1.id, control: tamperedAddOns, matchingProposal: prop2)) == .pause(.planModified))

    // 4. RemoteHandoffPlanStepConfig & RemoteHandoffLaunch fail closed on unknown add-ons.
    let validConfig = try RemoteCommand.handoffPlanStepConfig(
        owner: UUID().uuidString, device: UUID().uuidString, project: project.uuidString, chat: "chat-1",
        payload: RemoteHandoffPlanStepConfig(planID: plan.id, stepID: step2.id, model: "gemini-4-neon", effort: "high", roleAddOns: ["mail", "userChrome"])
    )
    try validConfig.validate()
    #expect(RemoteCommand.isQueueControlText(validConfig.text))

    #expect(throws: Error.self) {
        _ = try RemoteCommand.handoffPlanStepConfig(
            owner: UUID().uuidString, device: UUID().uuidString, project: project.uuidString, chat: "chat-1",
            payload: RemoteHandoffPlanStepConfig(planID: plan.id, stepID: step2.id, roleAddOns: ["unknownAddOn"])
        )
    }
    #expect(throws: Error.self) {
        _ = try RemoteCommand.launchHandoff(
            owner: UUID().uuidString, device: UUID().uuidString, project: project.uuidString, chat: "chat-1",
            payload: RemoteHandoffLaunch(id: det2, project: project.uuidString, agent: "claude", roleAddOns: ["bogus"], title: "T", prompt: "P")
        )
    }

    // 5. skipVerifyBuild bumps stepDigest to v4 only when true, preserves v1/v2/v3 when nil/false, and propagates into LaunchConfig.
    let v3Unchanged = HandoffPlanAutoAdvance.stepDigest(
        for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: "gemini-4-neon", effort: "high", roleAddOns: ["mail", "userChrome"], skipVerifyBuild: false
    )
    #expect(v3Unchanged == approvedV3.digest)

    let approvedV4 = HandoffPlanAutoAdvance.approvedStep(
        for: step2, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: "gemini-4-neon", effort: "high", roleAddOns: ["mail", "userChrome"], skipVerifyBuild: true
    )
    #expect(approvedV4.skipVerifyBuild == true)
    #expect(approvedV4.digest != approvedV3.digest)

    let controlV4 = HandoffPlanControl(
        autoAdvanceEnabled: true,
        autoAdvanceOpenChat: false,
        planImmutableDigest: HandoffPlanAutoAdvance.planImmutableDigest(for: plan),
        approvedSteps: [step2.id: approvedV4]
    )
    let decisionV4 = HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: step1.id, control: controlV4, matchingProposal: prop2))
    guard case .startCountdown(_, _, let cfgV4) = decisionV4 else {
        Issue.record("Expected startCountdown with v4 skipVerifyBuild, got \(decisionV4)")
        return
    }
    #expect(cfgV4.skipVerifyBuild == true)
}

@Test func routingFieldsUseTheirOwnDigestVersionAndLeaveEarlierOnesAlone() throws {
    let project = try #require(UUID(uuidString: "11111111-2222-4333-8444-555555555555")), agent = AgentConnectionID.appClaude
    let step = HandoffPlanStep(id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", title: "Step", targetProjectID: project, targetProjectName: "App", prompt: "Do it",
                               useWorktree: true, acceptanceCriteria: "Tests pass")
    func approved(model: String? = nil, addOns: [String]? = nil, skip: Bool? = nil, mode: HandoffStepRoutingMode? = nil, base: String? = nil,
                  routes: [HandoffPlanApprovedRoute]? = nil) -> HandoffPlanApprovedStep {
        HandoffPlanAutoAdvance.approvedStep(for: step, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: model, effort: model == nil ? nil : "high",
                                            roleAddOns: addOns, skipVerifyBuild: skip, routingMode: mode, baseRoleID: base, allowedRoutes: routes)
    }
    // Computed outside the app from the format of the builds before routing: stored approvals must keep matching.
    #expect(HandoffPlanAutoAdvance.planImmutableDigest(for: HandoffPlan(sourceChatID: "chat", title: "Plan", steps: [step])) == "86f5527f4f953051cfb0422d6d3bc6f642f8368c77107d5225c3d64de8ebeb00")
    let earlier = [approved(), approved(model: "m"), approved(model: "m", addOns: ["mail"]), approved(model: "m", addOns: ["mail"], skip: true)].map(\.digest)
    #expect(earlier == ["c764c9fc7029d41c348d7e175e78d69ffa620fe6daf6bb07e219683fa6df84f3", "ccb65f2f95abf60d7be46b406b4554f50ce9afbdf38263c76fa4f00b7c60d439",
                        "dbafec9b5ebca04083550583288343f4f1b550847a1b6f43dfe2753b42b38d59", "64214750d8f825db8cc3f8ce8df37c1f5f10b0d4bfbc26654e7b9c7d6a845a3e"])
    #expect(approved(mode: .pinned).digest == earlier[0])

    let route = HandoffPlanApprovedRoute(agent: agent, model: " m ", effort: "", roleProfileDigest: "d")
    #expect(route.model == "m" && route.effort == nil)
    let routed = [approved(mode: .autoQuota), approved(base: "developer"), approved(base: "editor"), approved(routes: []), approved(routes: [route]),
                  approved(mode: .autoQuota, routes: [route]), approved(mode: .autoQuota, routes: [route, route]),
                  approved(mode: .autoQuota, routes: [.init(agent: agent, model: "m", effort: nil, roleProfileDigest: "e")]),
                  approved(addOns: [], mode: .autoQuota), approved(skip: true, mode: .autoQuota)]
    #expect(Set(routed.map(\.digest) + earlier).count == routed.count + earlier.count)
    for step in routed { #expect(try JSONDecoder().decode(HandoffPlanApprovedStep.self, from: JSONEncoder().encode(step)) == step) }
    // An older build ignores the fields and computes one of the earlier versions; a newer mode reads as pinned. Neither matches.
    let old = HandoffPlanAutoAdvance.stepDigest(for: step, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil)
    #expect(!routed.map(\.digest).contains(old))
    #expect(try JSONDecoder().decode([HandoffStepRoutingMode].self, from: Data(#"["autoQuota","newer"]"#.utf8)) == [.autoQuota, .pinned])
}

@Test func aRoutedStepAdvancesOnlyWithItsApprovedRoutes() {
    let project = UUID(), agent = AgentConnectionID.appClaude
    let first = HandoffPlanStep(title: "One", targetProjectID: project, targetProjectName: "App", prompt: "One", status: .completed)
    let next = HandoffPlanStep(title: "Two", targetProjectID: project, targetProjectName: "App", prompt: "Two", status: .staged)
    let plan = HandoffPlan(sourceChatID: "chat", title: "Plan", steps: [first, next])
    let card = HandoffProposal(id: HandoffPlan.deterministicProposalID(planID: plan.id, stepID: next.id), sourceChatID: "chat", targetProjectID: project, targetProjectName: "App",
                               title: next.title, prompt: next.prompt, useWorktree: false, planID: plan.id, stepID: next.id, stepPosition: 2, totalSteps: 2)
    var control = HandoffPlanControl(autoAdvanceEnabled: true, planImmutableDigest: HandoffPlanAutoAdvance.planImmutableDigest(for: plan), approvedSteps: [
        next.id: HandoffPlanAutoAdvance.approvedStep(for: next, agent: agent, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil,
                                                     routingMode: .autoQuota, allowedRoutes: [.init(agent: agent, model: "m", effort: nil, roleProfileDigest: "d")])])
    func decision() -> HandoffPlanAutoAdvance.Decision { HandoffPlanAutoAdvance.evaluate(input: .init(plan: plan, currentStepID: first.id, control: control, matchingProposal: card)) }
    guard case .startCountdown = decision() else { Issue.record("Not started: \(decision())"); return }
    control.approvedSteps[next.id]?.allowedRoutes?.append(.init(agent: .originalCodex, model: "m", effort: nil, roleProfileDigest: "d"))
    #expect(decision() == .pause(.planModified))
    control.approvedSteps[next.id]?.allowedRoutes = nil; control.approvedSteps[next.id]?.routingMode = nil
    #expect(decision() == .pause(.planModified))
}

@Test func theNarrowedProfileDigestCoversTheBaseRoleAndTheProject() throws {
    let role = try #require(AgentRoleCatalog.internalRole(AgentRoleID.autonomyNoSecrets))
    var project = Project(path: "/tmp/narrow"); project.chatRoleID = AgentRoleID.developer
    func digest(_ base: String = AgentRoleID.developer) -> String {
        HandoffPlanAutoAdvance.roleProfileDigest(for: role, baseRoleID: base, profile: role.profile(for: project))
    }
    let approved = digest()
    #expect(digest() == approved && digest(AgentRoleID.editor) != approved && approved != HandoffPlanAutoAdvance.roleProfileDigest(for: role))
    // What the role takes away anyway does not matter; what it inherits does.
    project.keychainItems = [.init(service: "service")]
    #expect(digest() == approved)
    project.sandboxCommands = ["make"]
    #expect(digest() != approved)
}
