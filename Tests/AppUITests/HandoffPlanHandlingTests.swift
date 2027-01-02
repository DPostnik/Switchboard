import Foundation
import Testing
import AgentContract
@testable import AppCore
@testable import AppUI

@MainActor
@Test func handoffPlanLaunchGateStartupRecoveryAndUncertainScenarios() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: root.path)
    let sourceChat = Chat(id: "source-chat", projectID: project.id, title: "Planner", model: "m")
    var state = SavedState()
    state.projects = [project]
    state.chats = [sourceChat]

    let inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)

    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do step 1", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do step 2", status: .pending)
    var plan = HandoffPlan(sourceChatID: sourceChat.id, title: "Test Plan", steps: [step1, step2])
    let det1 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step1.id)
    plan.steps[0].proposalID = det1

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))

    // Test startup recovery: .preparing -> nil, .launching -> .uncertain.
    state.handoffPlanControls = [
        plan.id: HandoffPlanControl(stepLaunchStates: [step1.id: .preparing, step2.id: .launching])
    ]
    try await store.save(state)

    let model = WorkspaceModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.state = state
    model.handoffProposalDirectory = inbox
    model.handoffPlansDirectory = plansDir
    model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [])

    let recovered = model.handoffPlanControl(for: plan.id)
    #expect(recovered.stepLaunchStates[step1.id] == nil)
    #expect(recovered.stepLaunchStates[step2.id] == .uncertain)

    // Reconciliation restores missing deterministic card for staged step 1.
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()
    #expect(model.handoffProposals.map(\.id) == [det1])

    // Dismiss adds step1 to dismissedStepIDs and removes card; Restore brings it back.
    model.dismissHandoffProposal(det1)
    #expect(model.handoffPlanControl(for: plan.id).dismissedStepIDs.contains(step1.id))
    #expect(model.handoffProposals.isEmpty)
    #expect(model.restoreHandoffPlanStep(planID: plan.id, stepID: step1.id, sourceChatID: sourceChat.id))
    #expect(!model.handoffPlanControl(for: plan.id).dismissedStepIDs.contains(step1.id))
    #expect(model.handoffProposals.map(\.id) == [det1])

    // UI recovery Scenario 2 for .uncertain step without a chat: reset & restage.
    #expect(model.resetAndRestageUncertainHandoffPlanStep(planID: plan.id, stepID: step2.id, sourceChatID: sourceChat.id))
    #expect(model.handoffPlanControl(for: plan.id).stepLaunchStates[step2.id] == nil)
    let det2 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id)
    #expect(model.handoffProposals.contains { $0.id == det2 })

    // Cancel removes pending plan cards and marks cancelledAt.
    model.cancelHandoffPlan(plan.id)
    #expect(model.handoffPlanControl(for: plan.id).cancelledAt != nil)
    #expect(model.handoffProposals.isEmpty)
}

/// A finished step's chat is archived like any other once a later step has its chat; until then the plan keeps it.
@MainActor
@Test func archivingTakesFinishedPlanStepsOnceTheNextStepStarted() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = Project(path: root.path)
    let statuses: [HandoffPlanStepStatus] = [.completed, .completed, .staged, .pending]
    let steps = statuses.enumerated().map { index, status in
        HandoffPlanStep(title: "Step \(index + 1)", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do it", status: status)
    }
    let plan = HandoffPlan(sourceChatID: "source", title: "Plan", steps: steps)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    let model = WorkspaceModel(agents: [], store: AppStore(file: root.appendingPathComponent("metadata.sqlite")),
                          capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                          summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    model.state.projects = [project]
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let chats = steps.prefix(3).enumerated().map { index, step in
        var chat = Chat(id: "step\(index + 1)", projectID: project.id, title: step.title, model: "m")
        chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: step.id)
        return chat
    }
    func kept() -> [String] { chats.filter(model.isChatInActiveHandoffPlan).map(\.id) }
    // Step 3 is not launched: its card waits in the chat of step 2.
    model.state.handoffPlanControls = [plan.id: HandoffPlanControl(stepChatIDs: [steps[0].id: "step1", steps[1].id: "step2"])]
    model.refreshHandoffPlans()
    #expect(kept() == ["step2", "step3"])
    model.state.handoffPlanControls?[plan.id]?.stepChatIDs[steps[2].id] = "step3"
    #expect(kept() == ["step3"])
}

@MainActor
@Test func handoffPlanManualFallbackWorksWhenStepChatIsArchived() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: root.path)
    let sourceChat = Chat(id: "source-chat", projectID: project.id, title: "Planner", model: "m")
    var archivedStepChat = Chat(id: "step1-chat", projectID: project.id, title: "Step 1", model: "m")
    archivedStepChat.archived = true

    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 1", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 2", status: .pending)
    let plan = HandoffPlan(sourceChatID: sourceChat.id, title: "Fallback Plan", steps: [step1, step2])
    archivedStepChat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: step1.id)

    let inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))

    let model = WorkspaceModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.state.projects = [project]
    model.state.chats = [sourceChat, archivedStepChat]
    model.handoffProposalDirectory = inbox
    model.handoffPlansDirectory = plansDir
    model.refreshHandoffPlans()

    // Manual fallback from creator chat stages step 2 without mutating plan.json.
    let staged = try #require(model.stageNextHandoffPlanStep(planID: plan.id, currentStepID: step1.id, summary: "Done manually", sourceChatID: sourceChat.id))
    #expect(staged.id == HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id))
    #expect(staged.sourceChatID == sourceChat.id)
    #expect(model.handoffPlanControl(for: plan.id).manualStepCompletions[step1.id]?.summary == "Done manually")
    let reloaded = try #require(HandoffPlanStore.load(id: plan.id, directory: plansDir))
    #expect(reloaded.steps[0].status == .staged) // plan.json untouched by Swift!
}

@Test func gitWorktreesCreateWithBaseRefAndAncestorCheck() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let repo = root.appendingPathComponent("repo")
    let worktreeRoot = root.appendingPathComponent("worktrees")
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func git(_ args: [String], in dir: URL = repo) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        p.arguments = args
        p.currentDirectoryURL = dir
        p.environment = [
            "PATH": "/usr/bin:/bin",
            "GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "t@example.com",
            "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "t@example.com",
        ]
        try p.run()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
    }

    try git(["init", "-b", "main"])
    try Data("v1\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
    try git(["add", "."])
    try git(["commit", "-m", "init"])

    let engine = GitWorktrees(root: worktreeRoot)
    let wt1 = try await engine.create(projectPath: repo.path)
    let wt1URL = URL(fileURLWithPath: wt1.path)
    try Data("step1\n".utf8).write(to: wt1URL.appendingPathComponent("step1.txt"))
    try git(["add", "."], in: wt1URL)
    try git(["commit", "-m", "step1"], in: wt1URL)

    // wt1 branch is NOT an ancestor of main HEAD yet.
    let branch1 = try #require(wt1.branch)
    #expect(await engine.verifyRef(branch1, in: repo.path) != nil)
    #expect(await engine.isAncestor(branch1, of: "HEAD", in: repo.path) == false)

    // wt2 created with baseRef = branch1 inherits step1.txt!
    let wt2 = try await engine.create(projectPath: repo.path, baseRef: branch1)
    #expect(FileManager.default.fileExists(atPath: URL(fileURLWithPath: wt2.path).appendingPathComponent("step1.txt").path))
    #expect(await engine.isAncestor(branch1, of: wt2.branch!, in: repo.path) == true)
}

@Test func bundledHandoffPlanSkillAndWeb1aRegression() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let skillDir = repoRoot.appendingPathComponent("Skills/handoff-plan")
    let skillFile = skillDir.appendingPathComponent("SKILL.md")
    #expect(FileManager.default.fileExists(atPath: skillFile.path))

    let skills = SkillSuggestions.skills(.slash, projectPath: nil, userRoots: [], bundledReview: nil, bundledHandoffPlan: skillDir)
    #expect(skills.contains { $0.name == "handoff-plan" && $0.origin == .bundled })

    // Regression: existing Web/RemoteCommand parser accepts deterministic hp-... IDs without protocol changes.
    let detID = HandoffPlan.deterministicProposalID(planID: UUID().uuidString, stepID: UUID().uuidString)
    let dismissCmd = RemoteCommand(owner: "owner", device: "dev", project: UUID().uuidString, chat: "c1", kind: "queue", text: RemoteCommand.handoffDismissPrefix + detID)
    #expect(try dismissCmd.handoffDismissID() == detID)
}

@MainActor
@Test func handoffPlanAutoAdvanceProducersOutsideEvaluateAndResumeMachine() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    var project = Project(path: root.path)
    project.chatRoleID = AgentRoleID.developer
    let creatorChat = Chat(id: "creator", projectID: project.id, title: "Creator", model: "m")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 1", status: .completed, summary: "Done 1")
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 2", status: .staged)
    var plan = HandoffPlan(sourceChatID: creatorChat.id, title: "Auto Plan", steps: [step1, step2])
    let det2 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id)
    plan.steps[1].proposalID = det2

    var step1Chat = Chat(id: "step1-chat", projectID: project.id, title: "Step 1", model: "m")
    step1Chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: step1.id)

    let inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    let prop2 = HandoffProposal(id: det2, sourceChatID: step1Chat.id, targetProjectID: project.id, targetProjectName: project.name, title: step2.title, prompt: step2.prompt, useWorktree: false, planID: plan.id, stepID: step2.id, stepPosition: 2, totalSteps: 2)
    try HandoffProposalInbox.write(prop2, directory: inbox)

    let model = WorkspaceModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.state.projects = [project]
    model.state.chats = [creatorChat, step1Chat]
    model.handoffProposalDirectory = inbox
    model.handoffPlansDirectory = plansDir
    model.handoffPlanCountdownDuration = 10
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()

    // 1. Startup producer: active autoAdvance without .launching -> .appRestarted; with .launching -> .interruptedLaunch.
    model.mutateHandoffPlanControl(for: plan.id) {
        $0.autoAdvanceEnabled = true
        $0.pausedReason = nil
    }
    model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [])
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .appRestarted)

    model.mutateHandoffPlanControl(for: plan.id) {
        $0.stepLaunchStates[step2.id] = .launching
        $0.pausedReason = nil
    }
    model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [])
    #expect(model.handoffPlanControl(for: plan.id).stepLaunchStates[step2.id] == .uncertain)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .interruptedLaunch)

    // Clear uncertain launch state and enable autoAdvance cleanly.
    model.mutateHandoffPlanControl(for: plan.id) { $0.stepLaunchStates.removeValue(forKey: step2.id) }
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, openChat: false, currentChatID: step1Chat.id) == nil)
    #expect(model.handoffPlanControl(for: plan.id).autoAdvanceEnabled)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    // 2. Countdown producers: userPaused, userActivityInChat, restartPending, stepDismissed.
    let cfg = HandoffPlanAutoAdvance.LaunchConfig(
        planID: plan.id, currentStepID: step1.id, nextStepID: step2.id, proposalID: det2,
        targetProjectID: project.id, agent: .appClaude, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: nil, effort: nil, openChat: false
    )
    model.startHandoffPlanCountdown(plan: plan, currentStep: step1, nextStep: step2, proposal: prop2, config: cfg)
    #expect(model.handoffPlanCountdowns[plan.id] != nil)
    #expect(!model.readyForRestart)

    // userActivityInChat cancels countdown and pauses.
    model.noteUserActivityInChatForHandoffPlan(step1Chat.id)
    #expect(model.handoffPlanCountdowns[plan.id] == nil)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .userActivityInChat)

    // Transient pause resumes cleanly when digests are unchanged.
    #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id) == true)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    // restartPending cancels countdown when restartRequested flips to true.
    model.startHandoffPlanCountdown(plan: plan, currentStep: step1, nextStep: step2, proposal: prop2, config: cfg)
    model.restartRequested = true
    #expect(model.handoffPlanCountdowns[plan.id] == nil)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .restartPending)
    model.restartRequested = false
    #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id) == true)

    // userPaused cancels countdown.
    model.startHandoffPlanCountdown(plan: plan, currentStep: step1, nextStep: step2, proposal: prop2, config: cfg)
    model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .userPaused)
    #expect(model.handoffPlanCountdowns[plan.id] == nil)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .userPaused)
    #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id) == true)

    // stepDismissed cancels countdown and pauses.
    model.startHandoffPlanCountdown(plan: plan, currentStep: step1, nextStep: step2, proposal: prop2, config: cfg)
    model.dismissHandoffProposal(det2)
    #expect(model.handoffPlanCountdowns[plan.id] == nil)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .stepDismissed)
    #expect(model.restoreHandoffPlanStep(planID: plan.id, stepID: step2.id, sourceChatID: step1Chat.id))
    #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id) == true)

    // 3. Resume state machine: security-change pause after planModified / roleChanged requires re-approval.
    model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .userPaused)
    // Mutate project default role to Editor while paused -> transient resume must fail and transition to .roleChanged!
    model.state.projects[0].chatRoleID = AgentRoleID.editor
    #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id) == false)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .roleChanged)
    // Security-change pause cannot resume directly without re-approval.
    #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id) == false)
    // Re-approving updates digests and clears pausedReason.
    #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, openChat: false, currentChatID: step1Chat.id) == nil)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    // Operator role blocks enabling autoAdvance.
    model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, openChat: false, currentChatID: step1Chat.id) == .operatorRoleNotAutoLaunched)
}

@MainActor
@Test func handoffPlanLaunchGateRejectsTamperedFilesAndHandlesQueuedDrainAndWasStopped() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    var project = Project(path: root.path)
    project.chatRoleID = AgentRoleID.developer
    let creatorChat = Chat(id: "creator", projectID: project.id, title: "Creator", model: "m")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 1", status: .completed, summary: "Done")
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 2", status: .staged)
    var plan = HandoffPlan(sourceChatID: creatorChat.id, title: "Gate Plan", steps: [step1, step2])
    let det2 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id)
    plan.steps[1].proposalID = det2

    var step1Chat = Chat(id: "step1-chat", projectID: project.id, title: "Step 1", model: "m")
    step1Chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: step1.id)

    let inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    let prop2 = HandoffProposal(id: det2, sourceChatID: step1Chat.id, targetProjectID: project.id, targetProjectName: project.name, title: step2.title, prompt: step2.prompt, useWorktree: false, planID: plan.id, stepID: step2.id, stepPosition: 2, totalSteps: 2)
    try HandoffProposalInbox.write(prop2, directory: inbox)

    let model = WorkspaceModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.state.projects = [project]
    model.state.chats = [creatorChat, step1Chat]
    model.handoffProposalDirectory = inbox
    model.handoffPlansDirectory = plansDir
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, openChat: false, currentChatID: step1Chat.id) == nil)

    // 1. Tampered proposal file on disk -> launch gate rejects with .proposalMismatch.
    var tamperedProp = prop2
    tamperedProp.prompt = "Tampered prompt in card"
    try HandoffProposalInbox.write(tamperedProp, directory: inbox)
    let outcome1 = await model.launchHandoffProposalOutcome(
        det2, projectID: project.id, agent: .appClaude, roleID: nil, model: nil, effort: nil,
        title: step2.title, prompt: tamperedProp.prompt, useWorktree: false,
        openAfterLaunch: false, markWebVisible: false, isAutoAdvance: true
    )
    if case .rejected = outcome1 {} else { Issue.record("Expected .rejected for tampered proposal") }
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .proposalMismatch)

    // Restore valid proposal and re-approve.
    try HandoffProposalInbox.write(prop2, directory: inbox)
    #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, openChat: false, currentChatID: step1Chat.id) == nil)

    // 2. Tampered plan.json on disk -> launch gate rejects with .planModified.
    var tamperedPlan = plan
    tamperedPlan.steps[1].prompt = "Tampered prompt in plan.json"
    try encoder.encode(tamperedPlan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    var matchingTamperedProp = prop2
    matchingTamperedProp.prompt = tamperedPlan.steps[1].prompt
    try HandoffProposalInbox.write(matchingTamperedProp, directory: inbox)
    let outcome2 = await model.launchHandoffProposalOutcome(
        det2, projectID: project.id, agent: .appClaude, roleID: nil, model: nil, effort: nil,
        title: step2.title, prompt: tamperedPlan.steps[1].prompt, useWorktree: false,
        openAfterLaunch: false, markWebVisible: false, isAutoAdvance: true
    )
    if case .rejected = outcome2 {} else { Issue.record("Expected .rejected for tampered plan.json") }
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .planModified)

    // Restore valid plan + proposal + re-approve.
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    try HandoffProposalInbox.write(prop2, directory: inbox)
    #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, openChat: false, currentChatID: step1Chat.id) == nil)

    // 3. Manual Launch cancels active countdown without double-launching.
    let cfg = HandoffPlanAutoAdvance.LaunchConfig(
        planID: plan.id, currentStepID: step1.id, nextStepID: step2.id, proposalID: det2,
        targetProjectID: project.id, agent: .appClaude, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: nil, effort: nil, openChat: false
    )
    model.handoffPlanCountdownDuration = 10
    model.startHandoffPlanCountdown(plan: plan, currentStep: step1, nextStep: step2, proposal: prop2, config: cfg)
    #expect(model.handoffPlanCountdowns[plan.id] != nil)
    // Manual launch enters gate (cancels countdown immediately even though no agent client is connected in test).
    _ = await model.launchHandoffProposalOutcome(
        det2, projectID: project.id, agent: .appClaude, roleID: nil, model: nil, effort: nil,
        title: step2.title, prompt: step2.prompt, useWorktree: false,
        openAfterLaunch: false, markWebVisible: false, isAutoAdvance: false
    )
    #expect(model.handoffPlanCountdowns[plan.id] == nil)
    #expect(model.handoffPlanControl(for: plan.id).stepLaunchStates[step2.id] == nil) // rolled back cleanly from .preparing

    // 4. Queued message drain after finishActiveTurn makes isChatIdleForAutoAdvance false -> pauses with .chatBusy.
    model.mutateHandoffPlanControl(for: plan.id) {
        $0.evaluatedAutoAdvanceStepIDs.removeAll()
        $0.pausedReason = nil
    }
    model.state.queuedMessages = [
        QueuedMessage(id: "q1", threadID: step1Chat.id, projectID: project.id, text: "Wait!", model: "m", effort: "medium")
    ]
    #expect(!model.isChatIdleForAutoAdvance(step1Chat.id))
    await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: step1Chat.id, status: .completed, hasError: false, wasStopped: false)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .chatBusy)
    model.state.queuedMessages = []

    // 5. Capturing wasStopped before finishActiveTurn resets stopRequested -> pauses with .turnStopped.
    #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id) == true)
    model.runs[step1Chat.id] = ChatRunState(running: true, stopRequested: true, turnID: "turn-1")
    let capturedWasStopped = (AgentExecutionOutcome.completed == .cancelled) || (model.runs[step1Chat.id]?.stopRequested == true)
    model.finishActiveTurn(threadID: step1Chat.id, turnID: "turn-1", status: .completed, hasError: false)
    #expect(model.runs[step1Chat.id]?.stopRequested == false)
    #expect(capturedWasStopped == true)
    await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: step1Chat.id, status: .completed, hasError: false, wasStopped: capturedWasStopped)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .turnStopped)
}

@MainActor
@Test func editAndSkipPendingHandoffPlanStepsUnderFlockPauseAutoAdvance() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hp-edit-skip-\(UUID().uuidString)", isDirectory: true)
    let plansDir = dir.appendingPathComponent("plans", isDirectory: true)
    let inboxDir = dir.appendingPathComponent("inbox", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let pA = Project(path: dir.appendingPathComponent("Alpha").path)
    let pB = Project(path: dir.appendingPathComponent("Beta").path)
    let creator = Chat(id: "creator", projectID: pA.id, title: "Creator", model: "m")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: pA.id, targetProjectName: pA.name, prompt: "First", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: pA.id, targetProjectName: pA.name, prompt: "Second", status: .pending)
    let step3 = HandoffPlanStep(title: "Step 3", targetProjectID: pA.id, targetProjectName: pA.name, prompt: "Third", status: .pending)
    let plan = HandoffPlan(sourceChatID: creator.id, title: "Editable Plan", steps: [step1, step2, step3])

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))

    let model = WorkspaceModel(
        store: AppStore(file: dir.appendingPathComponent("meta.sqlite")),
        summaryResources: nil,
        jobStore: JobStore(file: dir.appendingPathComponent("jobs.json"))
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir
    model.state.projects = [pA, pB]
    model.state.chats = [creator]
    model.refreshHandoffPlans()

    // Enable auto-advance first.
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, openChat: false, currentChatID: creator.id) == nil)
    #expect(model.handoffPlanControl(for: plan.id).autoAdvanceEnabled == true)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    // Cannot edit or skip a staged step.
    #expect(model.editPendingHandoffPlanStep(
        planID: plan.id, stepID: step1.id, title: "Nope", prompt: "Nope",
        acceptanceCriteria: nil, targetProjectID: pA.id, useWorktree: false
    ) == false)
    #expect(model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step1.id, skipped: true) == false)

    // Editing pending step 2 updates disk + memory and pauses auto-advance with .planModified.
    #expect(model.editPendingHandoffPlanStep(
        planID: plan.id, stepID: step2.id, title: "Step 2 Edited", prompt: "Updated body",
        acceptanceCriteria: "Green tests", targetProjectID: pB.id, useWorktree: true
    ) == true)
    let reloaded = try #require(HandoffPlanStore.load(id: plan.id, projects: [pA, pB], directory: plansDir))
    #expect(reloaded.steps[1].title == "Step 2 Edited")
    #expect(reloaded.steps[1].targetProjectID == pB.id)
    #expect(reloaded.steps[1].useWorktree == true)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .planModified)

    // Re-approve resumes, then skipping pending step 3 pauses with .planModified again.
    #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, openChat: false, currentChatID: creator.id) == nil)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    #expect(model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step3.id, skipped: true) == true)
    #expect(model.handoffPlanControl(for: plan.id).skippedStepIDs.contains(step3.id))
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .planModified)

    // Unskipping restores step 3 to pending.
    #expect(model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step3.id, skipped: false) == true)
    #expect(!model.handoffPlanControl(for: plan.id).skippedStepIDs.contains(step3.id))
}

actor PlanModelTestAgent: AgentIntegration {
    nonisolated let events: AsyncStream<AgentEvent>
    private let sink: AsyncStream<AgentEvent>.Continuation
    let connection: AgentConnectionID
    private let context: AgentContext
    private var advertisedModels: [AgentModelInfo]
    private var postPrepareModels: [AgentModelInfo]?
    /// The answer to `submit`: a turn ID, no turn ID, or a failure. Nil confirms each turn with a new ID.
    private var submitReply: AgentResult<String?>?
    private var failConnect: Bool
    private(set) var prepared: [AgentExecutionRequest] = []
    private(set) var submitted: [AgentExecutionRequest] = []
    private(set) var cancelled: [String?] = []
    private var cancelReply: AgentResult<AgentCancellation> = .unavailable
    private var limitsReply: AgentResult<AccountLimits> = .rejected(.unsupported(.accountLimits))
    private var limitsDelay: Duration?
    /// Every answer to an approval that reached the agent.
    private(set) var answers: [(id: UUID, response: AgentInteractionResponse)] = []
    private var answerReply: AgentResult<Void> = .unavailable
    private var onDelete: (@Sendable () async -> AgentResult<Void>)?
    private var onStopTask: (@Sendable (String?) async -> AgentResult<Void>)?
    private var onArchive: (@Sendable (Bool) async -> AgentResult<Void>)?
    private var onProbe: (@Sendable (String) async -> AgentResult<AgentTurnWatchdogProbe>)?
    /// Turns the watchdog asked about.
    private(set) var probed: [String] = []

    init(
        connection: AgentConnectionID,
        models: [AgentModelInfo],
        postPrepareModels: [AgentModelInfo]? = nil,
        failConnect: Bool = false
    ) {
        self.connection = connection
        self.context = AgentContext(connection: connection, accountRevision: UUID())
        self.advertisedModels = models
        self.postPrepareModels = postPrepareModels
        self.failConnect = failConnect
        (events, sink) = AsyncStream.makeStream()
    }

    func setFailConnect(_ value: Bool) { failConnect = value }
    func setDelete(_ body: @escaping @Sendable () async -> AgentResult<Void>) { onDelete = body }
    func setStopTask(_ body: @escaping @Sendable (String?) async -> AgentResult<Void>) { onStopTask = body }
    func setArchive(_ body: (@Sendable (Bool) async -> AgentResult<Void>)?) { onArchive = body }
    func setModels(_ models: [AgentModelInfo]) { advertisedModels = models }
    func setProbe(_ body: @escaping @Sendable (String) async -> AgentResult<AgentTurnWatchdogProbe>) { onProbe = body }
    func probeRunningTurn(_ turnID: String, session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentTurnWatchdogProbe> {
        probed.append(turnID)
        return await onProbe?(turnID) ?? .rejected(.unsupported(.history))
    }
    func setPostPrepareModels(_ models: [AgentModelInfo]?) { postPrepareModels = models }
    func setCancelReply(_ value: AgentResult<AgentCancellation>) { cancelReply = value }
    func setAnswerReply(_ value: AgentResult<Void>) { answerReply = value }
    func setLimits(_ value: AccountLimits) { limitsReply = .success(value) }
    func setLimitsDelay(_ value: Duration?) { limitsDelay = value }
    func setSubmitReply(_ value: AgentResult<String?>?) { submitReply = value }

    private var descriptorValue: AgentDescriptor {
        AgentDescriptor(
            context: context,
            identityMode: .appOwnedHome,
            capabilities: [.interactiveSessions],
            permissions: AgentPermissionSupport(roleProfiles: true),
            routes: [.direct]
        )
    }

    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> { failConnect ? .unavailable : .success(descriptorValue) }
    func descriptor() async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .success(.init(authenticated: true, plan: nil)) }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .rejected(.unsupported(.authenticationManagement)) }
    func models() async -> AgentResult<[AgentModelInfo]> {
        if advertisedModels.isEmpty {
            return .rejected(.unsupported(.modelDiscovery))
        }
        return .success(advertisedModels)
    }
    func limits() async -> AgentResult<AccountLimits> {
        if let limitsDelay { try? await Task.sleep(for: limitsDelay) }
        return limitsReply
    }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .rejected(.unsupported(.toolRegistration)) }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> {
        prepared.append(request)
        if let postPrepareModels {
            advertisedModels = postPrepareModels
        }
        return .success(.init(connection: connection, nativeID: "native-\(prepared.count)"))
    }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> {
        submitted.append(request)
        let turn: String?
        switch submitReply ?? .success("turn-\(submitted.count)") {
        case .success(let value): turn = value
        case .rejected(let reason): return .rejected(reason)
        case .failed(let failure): return .failed(failure)
        case .unavailable: return .unavailable
        }
        return .success(.init(context: context, requestID: request.id, session: request.session, turnID: turn))
    }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { cancelled.append(execution.turnID); return cancelReply }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> {
        answers.append((id, response))
        return answerReply
    }
    func rejectInteraction(_ id: UUID) async {}
    private(set) var historyReads: [AgentSessionReference] = []
    private var historyTurns: [AgentHistoryTurn] = []
    func setHistory(_ turns: [AgentHistoryTurn]) { historyTurns = turns }
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { historyReads.append(session); return .success(historyTurns) }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { await onArchive?(archived) ?? .success(()) }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { await onDelete?() ?? .unavailable }
    func stopTasks(_ task: String?, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { await onStopTask?(task) ?? .unavailable }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> {
        generations.append(request)
        return generateReply
    }
    private(set) var generations: [AgentGenerationRequest] = []
    private var generateReply: AgentResult<AgentGenerationOutput> = .unavailable
    func setGenerateReply(_ value: AgentResult<AgentGenerationOutput>) { generateReply = value }
    func cancelGeneration(_ id: UUID) async {}
}

@MainActor
@Test func handoffPlanAutoAdvanceSurvivesPlannedRestartAndFailsClosedOtherwise() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hp-restart-\(UUID().uuidString)", isDirectory: true)
    let plansDir = root.appendingPathComponent("plans", isDirectory: true)
    let inboxDir = root.appendingPathComponent("inbox", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    var testProfile = AgentIntegrationFactory.antigravityProfile
    testProfile.installation = nil
    let connection = testProfile.connection
    let neon = AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["low", "medium", "high", "xhigh"])
    let agent = PlanModelTestAgent(connection: connection, models: [neon])
    let registration = AgentRegistration(
        profile: testProfile,
        integration: agent,
        home: root.appendingPathComponent("antigravity"),
        generationHome: root.appendingPathComponent("antigravity"),
        generationExecutable: nil
    )

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601

    var project = Project(path: root.appendingPathComponent("Repo").path)
    project.chatRoleID = AgentRoleID.developer
    try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)

    let creator = Chat(session: .init(connection: connection, nativeID: "creator-native"), projectID: project.id, title: "Creator", model: "gemini-4-neon")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Build & restart", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Follow-up", status: .pending)
    var plan1 = HandoffPlan(sourceChatID: creator.id, title: "Plan 1", steps: [step1, step2])
    var step1Chat = Chat(session: .init(connection: connection, nativeID: "ag-conv-step1"), projectID: project.id, title: "Step 1", model: "gemini-4-neon")
    step1Chat.handoffPlanRef = HandoffPlanRef(planID: plan1.id, stepID: step1.id)
    // An archived chat for step 2 from an aborted earlier attempt must NOT block survival.
    var archivedLaterChat = Chat(session: .init(connection: connection, nativeID: "ag-conv-archived"), projectID: project.id, title: "Old Step 2", model: "gemini-4-neon")
    archivedLaterChat.archived = true
    archivedLaterChat.handoffPlanRef = HandoffPlanRef(planID: plan1.id, stepID: step2.id)

    let p2Step1 = HandoffPlanStep(title: "Other 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Other", status: .staged)
    let p2Step2 = HandoffPlanStep(title: "Other 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Other 2", status: .pending)
    let plan2 = HandoffPlan(sourceChatID: creator.id, title: "Unrelated Plan 2", steps: [p2Step1, p2Step2])
    var p2Step1Chat = Chat(session: .init(connection: connection, nativeID: "ag-conv-p2"), projectID: project.id, title: "Other 1", model: "gemini-4-neon")
    p2Step1Chat.handoffPlanRef = HandoffPlanRef(planID: plan2.id, stepID: p2Step1.id)

    try encoder.encode(plan1).write(to: HandoffPlanStore.planURL(id: plan1.id, directory: plansDir))
    try encoder.encode(plan2).write(to: HandoffPlanStore.planURL(id: plan2.id, directory: plansDir))

    let model = WorkspaceModel(
        agents: [registration],
        store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir
    model.state.projects = [project]
    model.state.chats = [creator, step1Chat, archivedLaterChat, p2Step1Chat]
    await model.connect(connection)
    model.refreshHandoffPlans()

    // Arm both plans with explicit model + effort and mark step1 launched.
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan1.id, agent: connection, model: "gemini-4-neon", effort: "high", openChat: false, currentChatID: step1Chat.id) == nil)
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan2.id, agent: connection, model: "gemini-4-neon", effort: "high", openChat: false, currentChatID: p2Step1Chat.id) == nil)
    model.mutateHandoffPlanControl(for: plan1.id) {
        $0.stepLaunchStates[step1.id] = .launched
        $0.stepChatIDs[step1.id] = step1Chat.id
    }
    model.mutateHandoffPlanControl(for: plan2.id) {
        $0.stepLaunchStates[p2Step1.id] = .launched
        $0.stepChatIDs[p2Step1.id] = p2Step1Chat.id
    }

    // 1. Pre-restart teardown: step 1 requests restart and ends turn without calling complete_handoff_step -> stays armed, shutdown keeps state.
    model.restartRequested = true
    await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: step1Chat.id, status: .completed, hasError: false, wasStopped: false)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == nil)
    #expect(model.handoffPlanControl(for: plan1.id).stepLaunchStates[step1.id] == .launched)
    await model.shutdown()
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == nil)
    model.restartRequested = false
    await model.connect(connection)

    // 2. Both trigger paths (chatKey & session-ID via RestartContinuation.chatID) resolve to canonical chat.id.
    let viaChatKey = RestartContinuation.chatID(requestedBy: [RestartContinuation.chatKey: step1Chat.id], in: model.state.chats)
    let viaSessionKey = RestartContinuation.chatID(requestedBy: [RestartContinuation.antigravityConversationKey: "ag-conv-step1"], in: model.state.chats)
    #expect(viaChatKey == step1Chat.id)
    #expect(viaSessionKey == step1Chat.id)

    // 3. Planned restart via recoverHandoffPlansForBoot: plan1 survives, unrelated plan2 pauses (.appRestarted), continuation file is single-use.
    let continuationURL = root.appendingPathComponent("restart-continuation.json")
    try RestartContinuation(chatIDs: [step1Chat.id], requestedAt: Date()).save(to: continuationURL)
    let taken = model.recoverHandoffPlansForBoot(continuationURL: continuationURL)
    #expect(taken == [step1Chat.id])
    #expect(!FileManager.default.fileExists(atPath: continuationURL.path))
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == nil)
    #expect(model.handoffPlanControl(for: plan2.id).pausedReason == .appRestarted)
    #expect(model.pendingPlannedRestartAutoAdvancePlans[plan1.id] == step1Chat.id)

    // Positive continuation queueing clears pending map, delivers continuation turn, and keeps plan1 armed.
    model.continueAfterRestart(taken)
    #expect(model.pendingPlannedRestartAutoAdvancePlans.isEmpty)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == nil)
    for _ in 0..<400 {
        // The queue takes the message out before the send starts; `isSending` covers that gap.
        if model.runs[step1Chat.id]?.turnID != nil
            || !model.isBusy(threadID: step1Chat.id) && !model.isSending(threadID: step1Chat.id) && model.queuedMessages.isEmpty {
            break
        }
        try? await Task.sleep(for: .milliseconds(25))
    }
    if let activeTurnID = model.runs[step1Chat.id]?.turnID {
        model.finishActiveTurn(threadID: step1Chat.id, turnID: activeTurnID, status: .completed, hasError: false)
    }
    model.state.queuedMessages = []
    model.runs[step1Chat.id] = nil
    #expect(model.isChatIdleForAutoAdvance(step1Chat.id))
    // Remove the synthetic archived step-2 chat used to verify boot survival so step 2 is eligible for post-restart evaluation.
    model.state.chats.removeAll { $0.id == archivedLaterChat.id }

    // 4. Post-survival security invariants still hold: planModified pauses fail-closed, then after restore clean completion starts countdown with approved model/effort.
    plan1.steps[0].status = .completed
    plan1.steps[1].status = .staged
    let det2 = HandoffPlan.deterministicProposalID(planID: plan1.id, stepID: step2.id)
    plan1.steps[1].proposalID = det2
    let prop2 = HandoffProposal(id: det2, sourceChatID: step1Chat.id, targetProjectID: project.id, targetProjectName: project.name,
                                title: step2.title, prompt: step2.prompt, useWorktree: false,
                                planID: plan1.id, stepID: step2.id, stepPosition: 2, totalSteps: 2)
    try HandoffProposalInbox.write(prop2, directory: inboxDir)

    var modifiedPlan1 = plan1
    modifiedPlan1.steps[1].prompt = "Tampered after restart"
    try encoder.encode(modifiedPlan1).write(to: HandoffPlanStore.planURL(id: plan1.id, directory: plansDir))
    await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: step1Chat.id, status: .completed, hasError: false, wasStopped: false)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .planModified)

    // Restore unmodified plan1, re-clear pause, verify clean completion starts countdown with Gemini Neon High.
    try encoder.encode(plan1).write(to: HandoffPlanStore.planURL(id: plan1.id, directory: plansDir))
    model.mutateHandoffPlanControl(for: plan1.id) { $0.pausedReason = nil }
    model.handoffPlanCountdownDuration = 10
    await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: step1Chat.id, status: .completed, hasError: false, wasStopped: false)
    let countdown = try #require(model.handoffPlanCountdowns[plan1.id])
    #expect(countdown.config.model == "gemini-4-neon")
    #expect(countdown.config.effort == "high")
    model.cancelHandoffPlanCountdown(planID: plan1.id)

    // 5. Already-completed earlier step requesting restart does NOT keep plan armed.
    model.mutateHandoffPlanControl(for: plan1.id) { $0.pausedReason = nil }
    let survivingCompleted = model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [step1Chat.id])
    #expect(survivingCompleted.isEmpty)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .appRestarted)

    // 6. Expired continuation (> 600s) and missing file (Cmd+Q / crash) both fail closed to .appRestarted.
    plan1.steps[0].status = .staged
    plan1.steps[1].status = .pending
    try encoder.encode(plan1).write(to: HandoffPlanStore.planURL(id: plan1.id, directory: plansDir))
    model.mutateHandoffPlanControl(for: plan1.id) { $0.pausedReason = nil }
    try RestartContinuation(chatIDs: [step1Chat.id], requestedAt: Date().addingTimeInterval(-700)).save(to: continuationURL)
    #expect(model.recoverHandoffPlansForBoot(continuationURL: continuationURL).isEmpty)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .appRestarted)

    // Second boot without file (Cmd+Q / crash after take): .appRestarted.
    model.mutateHandoffPlanControl(for: plan1.id) { $0.pausedReason = nil }
    #expect(model.recoverHandoffPlansForBoot(continuationURL: continuationURL).isEmpty)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .appRestarted)

    // 7. Interrupted launch (.launching) overrides planned restart; pre-existing pause reason is never cleared.
    model.mutateHandoffPlanControl(for: plan1.id) {
        $0.pausedReason = nil
        $0.stepLaunchStates[step2.id] = .launching
    }
    let interrupted = model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [step1Chat.id])
    #expect(interrupted.isEmpty)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .interruptedLaunch)
    #expect(model.handoffPlanControl(for: plan1.id).stepLaunchStates[step2.id] == .uncertain)

    model.mutateHandoffPlanControl(for: plan1.id) {
        $0.stepLaunchStates.removeValue(forKey: step2.id)
        $0.pausedReason = .userPaused
    }
    _ = model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [step1Chat.id])
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .userPaused)

    // 8. Out-of-order step (step 2 requesting while step 1 is still uncompleted) does NOT survive.
    var step2Chat = Chat(session: .init(connection: connection, nativeID: "ag-conv-step2"), projectID: project.id, title: "Step 2", model: "gemini-4-neon")
    step2Chat.handoffPlanRef = HandoffPlanRef(planID: plan1.id, stepID: step2.id)
    model.state.chats.append(step2Chat)
    model.mutateHandoffPlanControl(for: plan1.id) {
        $0.pausedReason = nil
        $0.stepLaunchStates[step2.id] = .launched
        $0.stepChatIDs[step2.id] = step2Chat.id
    }
    #expect(model.recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: [step2Chat.id]).isEmpty)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .appRestarted)
    model.state.chats.removeAll { $0.id == step2Chat.id }
    model.mutateHandoffPlanControl(for: plan1.id) {
        $0.stepLaunchStates.removeValue(forKey: step2.id)
        $0.stepChatIDs.removeValue(forKey: step2.id)
    }

    // 9. continueAfterRestart dropping requester ID or awaitBootConnectionsAndContinue timeout/cancel pauses surviving plan fail-closed.
    model.mutateHandoffPlanControl(for: plan1.id) { $0.pausedReason = nil }
    try RestartContinuation(chatIDs: [step1Chat.id], requestedAt: Date()).save(to: continuationURL)
    _ = model.recoverHandoffPlansForBoot(continuationURL: continuationURL)
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == nil)
    // Dropped ID -> continueAfterRestart receives empty array -> pauses plan1 fail-closed.
    model.continueAfterRestart([])
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .appRestarted)

    // Timeout / cancelled connect task defer pauses surviving plan fail-closed when requester chat is unavailable.
    model.mutateHandoffPlanControl(for: plan1.id) { $0.pausedReason = nil }
    try RestartContinuation(chatIDs: [step1Chat.id], requestedAt: Date()).save(to: continuationURL)
    _ = model.recoverHandoffPlansForBoot(continuationURL: continuationURL)
    model.launchContinuationConnectTimeout = .milliseconds(30)
    // Archive step1Chat before continuation queueing so queueContinuation returns false.
    if let idx = model.state.chats.firstIndex(where: { $0.id == step1Chat.id }) {
        model.state.chats[idx].archived = true
    }
    await model.awaitBootConnectionsAndContinue(toConnect: [connection], continuations: [step1Chat.id]) { _ in
        try? await Task.sleep(for: .seconds(5))
    }
    #expect(model.handoffPlanControl(for: plan1.id).pausedReason == .appRestarted)
}

@MainActor
@Test func handoffPlanModelEffortValidationLaunchPropagationDeferredDiscoveryAndDeterminism() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hp-model-launch-\(UUID().uuidString)", isDirectory: true)
    let plansDir = root.appendingPathComponent("plans", isDirectory: true)
    let inboxDir = root.appendingPathComponent("inbox", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    var testProfile = AgentIntegrationFactory.antigravityProfile
    testProfile.installation = nil
    testProfile.hiddenComposerEfforts = ["max"]
    let connection = testProfile.connection
    let neon = AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["low", "medium", "high", "xhigh", "max"])
    let flash = AgentModelInfo(id: "gemini-4-flash", displayName: "Gemini 4 Flash", defaultEffort: "medium", efforts: ["low", "medium"])
    let agent = PlanModelTestAgent(connection: connection, models: [neon, flash])
    let registration = AgentRegistration(
        profile: testProfile,
        integration: agent,
        home: root.appendingPathComponent("antigravity"),
        generationHome: root.appendingPathComponent("antigravity"),
        generationExecutable: nil
    )

    var project = Project(path: root.appendingPathComponent("Repo").path)
    project.chatRoleID = AgentRoleID.developer
    try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)

    let creator = Chat(session: .init(connection: connection, nativeID: "creator-native"), projectID: project.id, title: "Creator", model: "gemini-4-neon")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 1", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 2", status: .pending)
    let plan = HandoffPlan(sourceChatID: creator.id, title: "Model Launch Plan", steps: [step1, step2])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))

    let det1 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step1.id)
    let prop1 = HandoffProposal(id: det1, sourceChatID: creator.id, targetProjectID: project.id, targetProjectName: project.name,
                                title: step1.title, prompt: step1.prompt, useWorktree: false,
                                planID: plan.id, stepID: step1.id, stepPosition: 1, totalSteps: 2)
    try HandoffProposalInbox.write(prop1, directory: inboxDir)

    let model = WorkspaceModel(
        agents: [registration],
        store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir
    model.state.projects = [project]
    model.state.chats = [creator]
    await model.connect(connection)
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()

    // 1. Parity: every option published by handoffModelOptions + handoffEffortOptions validates cleanly; hidden "max" is excluded & rejected.
    let publishedModels = model.handoffModelOptions(for: connection)
    #expect(publishedModels.map(\.id) == ["gemini-4-neon", "gemini-4-flash"])
    for m in publishedModels {
        let efforts = model.handoffEffortOptions(for: connection, model: m.id, project: project.id)
        #expect(!efforts.contains { $0.id == "max" })
        for e in efforts {
            let result = model.validateHandoffModelSelection(agent: connection, model: m.id, effort: e.id, project: project.id)
            #expect(result == .valid(model: m.id, effort: e.id))
        }
    }
    #expect(model.validateHandoffModelSelection(agent: connection, model: "gemini-4-neon", effort: "max", project: project.id) == .invalid(.effortUnavailable))
    #expect(model.validateHandoffModelSelection(agent: connection, model: "gemini-4-flash", effort: "high", project: project.id) == .invalid(.effortUnavailable))

    // 2. Explicit effort with nil model fails closed when resolvedDefaultModel is empty.
    model.state.agentModels = [connection.agent.rawValue: ""]
    #expect(model.validateHandoffModelSelection(agent: connection, model: nil, effort: "high", project: project.id) == .invalid(.effortUnavailable))
    model.state.agentModels = [:]

    // 3. Deterministic remoteHandoffPlan publication: reads strictly from the first remaining step (nil if first remaining step is not approved).
    let approvedStep2Only = HandoffPlanAutoAdvance.approvedStep(
        for: step2, agent: connection, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: "gemini-4-neon", effort: "high"
    )
    model.mutateHandoffPlanControl(for: plan.id) {
        $0.autoAdvanceEnabled = true
        $0.approvedSteps = [step2.id: approvedStep2Only]
    }
    let remoteUnapprovedFirst = try #require(model.remoteHandoffPlan(for: creator))
    #expect(remoteUnapprovedFirst.autoAdvanceModel == nil)
    #expect(remoteUnapprovedFirst.autoAdvanceEffort == nil)

    // Approve all remaining steps with Gemini Neon High.
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: connection, model: "gemini-4-neon", effort: "high", openChat: false, currentChatID: creator.id) == nil)
    let remoteApproved = try #require(model.remoteHandoffPlan(for: creator))
    #expect(remoteApproved.autoAdvanceModel == "gemini-4-neon")
    #expect(remoteApproved.autoAdvanceEffort == "high")

    // 4. Deferred .sessionModels discovery after restart: models empty at connect, populated after createSession.
    // Case A: session reports only flash (missing neon) -> aborts BEFORE submit and pauses .targetUnavailable (no fallback!).
    await agent.setModels([])
    await agent.setPostPrepareModels([flash])
    await model.refreshModels(connection)
    #expect(model.agentState(connection).models.isEmpty)

    let rejectedOutcome = await model.launchHandoffProposalOutcome(
        det1, projectID: project.id, agent: connection, roleID: nil,
        model: "gemini-4-neon", effort: "high",
        title: step1.title, prompt: step1.prompt, useWorktree: false,
        openAfterLaunch: false, markWebVisible: false, isAutoAdvance: true
    )
    if case .rejected = rejectedOutcome {} else { Issue.record("Expected .rejected when deferred session models do not contain approved model") }
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .targetUnavailable)
    #expect(model.handoffPlanControl(for: plan.id).stepLaunchStates[step1.id] == nil)
    #expect((await agent.submitted).isEmpty)

    // Case B: session reports neon with high -> succeeds and applies exact model & effort!
    model.mutateHandoffPlanControl(for: plan.id) { $0.pausedReason = nil }
    await agent.setModels([])
    await agent.setPostPrepareModels([neon, flash])
    await model.refreshModels(connection)

    let launchedOutcome = await model.launchHandoffProposalOutcome(
        det1, projectID: project.id, agent: connection, roleID: nil,
        model: "gemini-4-neon", effort: "high",
        title: step1.title, prompt: step1.prompt, useWorktree: false,
        openAfterLaunch: false, markWebVisible: false, isAutoAdvance: true
    )
    guard case .launched(let launchedChat) = launchedOutcome else {
        Issue.record("Expected .launched when deferred session discovery confirms approved model/effort")
        return
    }
    #expect(launchedChat.model == "gemini-4-neon")
    #expect(launchedChat.effort == "high")
    let submitted = await agent.submitted
    #expect(submitted.count == 1)
    #expect(submitted[0].model.model == "gemini-4-neon")
    #expect(submitted[0].model.effort == "high")

    // 5. Delivery rejection (client.send fails) on step 2 fails closed (.uncertain + .targetUnavailable), never returns .launched.
    var planStep2Staged = plan
    planStep2Staged.steps[0].status = .completed
    planStep2Staged.steps[1].status = .staged
    let det2 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step2.id)
    planStep2Staged.steps[1].proposalID = det2
    try encoder.encode(planStep2Staged).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    try HandoffProposalInbox.write(
        HandoffProposal(id: det2, sourceChatID: launchedChat.id, targetProjectID: project.id, targetProjectName: project.name,
                        title: step2.title, prompt: step2.prompt, useWorktree: false,
                        planID: plan.id, stepID: step2.id, stepPosition: 2, totalSteps: 2),
        directory: inboxDir
    )
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()
    await agent.setSubmitReply(.rejected(.invalidInput))
    let failedSubmitOutcome = await model.launchHandoffProposalOutcome(
        det2, projectID: project.id, agent: connection, roleID: nil,
        model: "gemini-4-neon", effort: "high",
        title: step2.title, prompt: step2.prompt, useWorktree: false,
        openAfterLaunch: false, markWebVisible: false, isAutoAdvance: true
    )
    if case .uncertain = failedSubmitOutcome {} else { Issue.record("Expected .uncertain when client.send rejects model/effort") }
    #expect(model.handoffPlanControl(for: plan.id).stepLaunchStates[step2.id] == .uncertain)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .targetUnavailable)

    // 6. Legacy remote handoff-launch omitting model/effort inherits approved step's (gemini-4-neon, high).
    await agent.setSubmitReply(nil)
    let step2Reset = HandoffPlanStep(title: "Step 3", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 3", status: .staged)
    let legacyPlan = HandoffPlan(sourceChatID: creator.id, title: "Legacy Launch Plan", steps: [step2Reset])
    try encoder.encode(legacyPlan).write(to: HandoffPlanStore.planURL(id: legacyPlan.id, directory: plansDir))
    let det3 = HandoffPlan.deterministicProposalID(planID: legacyPlan.id, stepID: step2Reset.id)
    try HandoffProposalInbox.write(
        HandoffProposal(id: det3, sourceChatID: creator.id, targetProjectID: project.id, targetProjectName: project.name,
                        title: step2Reset.title, prompt: step2Reset.prompt, useWorktree: false,
                        planID: legacyPlan.id, stepID: step2Reset.id, stepPosition: 1, totalSteps: 1),
        directory: inboxDir
    )
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()
    #expect(model.enableHandoffPlanAutoAdvance(planID: legacyPlan.id, agent: connection, model: "gemini-4-neon", effort: "high", openChat: false, currentChatID: creator.id) == nil)
    let legacyLaunchCmd = try RemoteCommand.launchHandoff(
        owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: creator.id,
        payload: RemoteHandoffLaunch(id: det3, project: project.id.uuidString, agent: RemoteModelOption.antigravityAgent, title: step2Reset.title, prompt: step2Reset.prompt)
    )
    #expect(try await model.executeRemote(legacyLaunchCmd) == "submitted")
    let lastSubmitted = try #require((await agent.submitted).last)
    #expect(lastSubmitted.model.model == "gemini-4-neon")
    #expect(lastSubmitted.model.effort == "high")
}

@MainActor
@Test func handoffPlanPerStepEffortModelAddOnsOverridePrecedenceAndRemoteSync() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hp-perstep-\(UUID().uuidString)", isDirectory: true)
    let plansDir = root.appendingPathComponent("plans", isDirectory: true)
    let inboxDir = root.appendingPathComponent("inbox", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    var testProfile = AgentIntegrationFactory.antigravityProfile
    testProfile.installation = nil
    testProfile.hiddenComposerEfforts = ["max"]
    let connection = testProfile.connection
    let neon = AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["low", "medium", "high", "xhigh", "max"])
    let flash = AgentModelInfo(id: "gemini-4-flash", displayName: "Gemini 4 Flash", defaultEffort: "medium", efforts: ["low", "medium"])
    let agent = PlanModelTestAgent(connection: connection, models: [neon, flash])
    let registration = AgentRegistration(
        profile: testProfile,
        integration: agent,
        home: root.appendingPathComponent("antigravity"),
        generationHome: root.appendingPathComponent("antigravity"),
        generationExecutable: nil
    )

    var project = Project(path: root.appendingPathComponent("Repo").path)
    project.chatRoleID = AgentRoleID.developer
    try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)

    let creator = Chat(session: .init(connection: connection, nativeID: "creator-native"), projectID: project.id, title: "Creator", model: "gemini-4-neon")
    let step1 = HandoffPlanStep(
        title: "Step 1", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 1",
        model: "gemini-4-neon", effort: "high", status: .staged
    )
    let step2 = HandoffPlanStep(
        title: "Step 2", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 2",
        model: "gemini-4-flash", effort: "low", status: .pending
    )
    let plan = HandoffPlan(sourceChatID: creator.id, title: "Per-Step Plan", steps: [step1, step2])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))

    let det1 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step1.id)
    try HandoffProposalInbox.write(
        HandoffProposal(id: det1, sourceChatID: creator.id, targetProjectID: project.id, targetProjectName: project.name,
                        title: step1.title, prompt: step1.prompt, useWorktree: false,
                        planID: plan.id, stepID: step1.id, stepPosition: 1, totalSteps: 2),
        directory: inboxDir
    )

    let model = WorkspaceModel(
        agents: [registration],
        store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir
    model.state.projects = [project]
    model.state.chats = [creator]
    await model.connect(connection)
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()

    // 1. Agent-suggested model/effort from plan.json are resolved before any manual override.
    let initialControl = model.handoffPlanControl(for: plan.id)
    let resolved1 = model.resolvedHandoffStepConfig(for: step1, control: initialControl)
    let resolved2 = model.resolvedHandoffStepConfig(for: step2, control: initialControl)
    #expect(resolved1.model == "gemini-4-neon")
    #expect(resolved1.effort == "high")
    #expect(resolved2.model == "gemini-4-flash")
    #expect(resolved2.effort == "low")
    #expect(resolved2.roleAddOns == nil)

    // 2. Manual UI override takes precedence over plan.json suggestion (including explicit project default = nil) and persists while autoAdvance is off.
    #expect(model.updatePendingHandoffPlanStepConfig(
        planID: plan.id, stepID: step2.id,
        model: nil, updateModel: true,
        effort: "medium", updateEffort: true,
        roleAddOns: ["userChrome", "mail"], updateRoleAddOns: true
    ))
    let overridden2 = model.resolvedHandoffStepConfig(for: step2, control: model.handoffPlanControl(for: plan.id))
    #expect(overridden2.hasManualModelOverride)
    #expect(overridden2.model == nil)
    #expect(overridden2.effort == "medium")
    #expect(overridden2.roleAddOns == ["mail", "userChrome"])
    #expect(overridden2.effectiveRoleAddOns == [.mail, .userChrome])

    // 3. Per-step autoAdvance binds distinct model/effort/add-ons per step and publishes them in remoteHandoffPlan.
    let enableFailure = model.enableHandoffPlanAutoAdvance(
        planID: plan.id,
        agent: connection,
        model: nil,
        effort: nil,
        stepSelections: [
            step1.id: HandoffPlanStepSelectionInput(agent: connection, model: "gemini-4-neon", effort: "xhigh", roleAddOns: ["mail"]),
            step2.id: HandoffPlanStepSelectionInput(agent: connection, model: "gemini-4-flash", effort: "low", roleAddOns: ["userChrome"]),
        ],
        openChat: false,
        currentChatID: creator.id
    )
    #expect(enableFailure == nil)
    let approvedControl = model.handoffPlanControl(for: plan.id)
    #expect(approvedControl.approvedSteps[step1.id]?.effort == "xhigh")
    #expect(approvedControl.approvedSteps[step1.id]?.roleAddOns == ["mail"])
    #expect(approvedControl.approvedSteps[step2.id]?.model == "gemini-4-flash")
    #expect(approvedControl.approvedSteps[step2.id]?.effort == "low")
    #expect(approvedControl.approvedSteps[step2.id]?.roleAddOns == ["userChrome"])

    let remotePlan = try #require(model.remoteHandoffPlan(for: creator))
    #expect(remotePlan.steps[0].effort == "xhigh")
    #expect(remotePlan.steps[0].roleAddOns == ["mail"])
    #expect(remotePlan.steps[1].model == "gemini-4-flash")
    #expect(remotePlan.steps[1].effort == "low")
    #expect(remotePlan.steps[1].roleAddOns == ["userChrome"])

    // 4. Remote handoff-plan-step-config updates pending step 2 while autoAdvance is ON and re-binds its stepDigest.
    let stepConfigCmd = try RemoteCommand.handoffPlanStepConfig(
        owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: creator.id,
        payload: RemoteHandoffPlanStepConfig(
            planID: plan.id, stepID: step2.id,
            model: "gemini-4-neon", effort: "high", roleAddOns: ["mail", "userChrome"]
        )
    )
    #expect(try await model.executeRemote(stepConfigCmd) == "submitted")
    let updatedApproved2 = try #require(model.handoffPlanControl(for: plan.id).approvedSteps[step2.id])
    #expect(updatedApproved2.model == "gemini-4-neon")
    #expect(updatedApproved2.effort == "high")
    #expect(updatedApproved2.roleAddOns == ["mail", "userChrome"])
    #expect(updatedApproved2.digest == HandoffPlanAutoAdvance.stepDigest(
        for: step2, agent: connection, roleID: nil, effectiveRoleID: AgentRoleID.developer,
        model: "gemini-4-neon", effort: "high", roleAddOns: ["mail", "userChrome"]
    ))

    // 5. Launching step 1 with explicit roleAddOns persists chat.roleAddOns on the created chat.
    let launchCmd = try RemoteCommand.launchHandoff(
        owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: creator.id,
        payload: RemoteHandoffLaunch(
            id: det1, project: project.id.uuidString, agent: RemoteModelOption.antigravityAgent,
            model: "gemini-4-neon", effort: "xhigh", roleAddOns: ["mail", "userChrome"],
            title: step1.title, prompt: step1.prompt
        )
    )
    #expect(try await model.executeRemote(launchCmd) == "submitted")
    let launchedChat = try #require(model.state.chats.first { $0.handoffPlanRef == HandoffPlanRef(planID: plan.id, stepID: step1.id) })
    #expect(launchedChat.roleAddOns == ["mail", "userChrome"])
}

@MainActor
@Test func verifyBuildToggleInChatAndHandoffPlanPersistsAndPropagates() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hp-verify-toggle-\(UUID().uuidString)", isDirectory: true)
    let plansDir = root.appendingPathComponent("plans", isDirectory: true)
    let inboxDir = root.appendingPathComponent("inbox", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    var testProfile = AgentIntegrationFactory.antigravityProfile
    testProfile.installation = nil
    let connection = testProfile.connection
    let neon = AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["low", "medium", "high"])
    let agent = PlanModelTestAgent(connection: connection, models: [neon])
    let registration = AgentRegistration(
        profile: testProfile,
        integration: agent,
        home: root.appendingPathComponent("antigravity"),
        generationHome: root.appendingPathComponent("antigravity"),
        generationExecutable: nil
    )

    // Verify-build-capable repo (has scripts/verify-project.py) vs plain repo.
    var sbProject = Project(path: root.appendingPathComponent("SwitchboardRepo").path)
    sbProject.chatRoleID = AgentRoleID.developer
    let sbScripts = URL(fileURLWithPath: sbProject.path).appendingPathComponent("scripts", isDirectory: true)
    try FileManager.default.createDirectory(at: sbScripts, withIntermediateDirectories: true)
    try Data("#!/usr/bin/env python3\n".utf8).write(to: sbScripts.appendingPathComponent("verify-project.py"))

    var plainProject = Project(path: root.appendingPathComponent("PlainRepo").path)
    plainProject.chatRoleID = AgentRoleID.developer
    try FileManager.default.createDirectory(atPath: plainProject.path, withIntermediateDirectories: true)

    let sbChat = Chat(session: .init(connection: connection, nativeID: "sb-native"), projectID: sbProject.id, title: "SB Chat", model: "gemini-4-neon")
    let plainChat = Chat(session: .init(connection: connection, nativeID: "plain-native"), projectID: plainProject.id, title: "Plain Chat", model: "gemini-4-neon")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: sbProject.id, targetProjectName: sbProject.name, prompt: "Do 1", skipVerifyBuild: true, status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: sbProject.id, targetProjectName: sbProject.name, prompt: "Do 2", status: .pending)
    let plan = HandoffPlan(sourceChatID: sbChat.id, title: "Verify Build Plan", steps: [step1, step2])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    let det1 = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step1.id)
    try HandoffProposalInbox.write(
        HandoffProposal(id: det1, sourceChatID: sbChat.id, targetProjectID: sbProject.id, targetProjectName: sbProject.name,
                        title: step1.title, prompt: step1.prompt, useWorktree: false,
                        planID: plan.id, stepID: step1.id, stepPosition: 1, totalSteps: 2),
        directory: inboxDir
    )

    let model = WorkspaceModel(
        agents: [registration],
        store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir
    model.state.projects = [sbProject, plainProject]
    model.state.chats = [sbChat, plainChat]
    await model.connect(connection)
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()

    // 1. Per-chat toggle works for Switchboard project, preserves explicit false on re-enable, and is ignored on plain project.
    #expect(model.projectSupportsVerifyBuild(sbProject.id))
    #expect(!model.projectSupportsVerifyBuild(plainProject.id))
    model.setChatSkipsVerifyBuild(chatID: sbChat.id, skip: true)
    #expect(model.chat(sbChat.id)?.skipVerifyBuild == true)
    model.setChatSkipsVerifyBuild(chatID: sbChat.id, skip: false)
    #expect(model.chat(sbChat.id)?.skipVerifyBuild == false)
    model.setChatSkipsVerifyBuild(chatID: plainChat.id, skip: true)
    #expect(model.chat(plainChat.id)?.skipVerifyBuild == nil)

    // 2. Remote command setSkipVerifyBuild toggles Switchboard chat and rejects plain project chat.
    let remoteSkipOn = RemoteCommand.setSkipVerifyBuild(owner: UUID().uuidString, device: UUID().uuidString, project: sbProject.id.uuidString, chat: sbChat.id, skip: true)
    #expect(try await model.executeRemote(remoteSkipOn) == "submitted")
    #expect(model.chat(sbChat.id)?.skipVerifyBuild == true)
    let remotePlainReject = RemoteCommand.setSkipVerifyBuild(owner: UUID().uuidString, device: UUID().uuidString, project: plainProject.id.uuidString, chat: plainChat.id, skip: true)
    await #expect(throws: Error.self) { _ = try await model.executeRemote(remotePlainReject) }

    // 3. Handoff plan step1 inherits plan.json skipVerifyBuild=true; step2 updated via step-config persists and propagates to remote snapshot.
    #expect(model.resolvedHandoffStepConfig(for: step1, control: model.handoffPlanControl(for: plan.id)).skipVerifyBuild == true)
    #expect(model.resolvedHandoffStepConfig(for: step2, control: model.handoffPlanControl(for: plan.id)).skipVerifyBuild == false)
    #expect(model.updatePendingHandoffPlanStepConfig(planID: plan.id, stepID: step2.id, skipVerifyBuild: true, updateSkipVerifyBuild: true))
    #expect(model.resolvedHandoffStepConfig(for: step2, control: model.handoffPlanControl(for: plan.id)).skipVerifyBuild == true)
    let remotePlan = try #require(model.remoteHandoffPlan(for: sbChat))
    #expect(remotePlan.steps[0].supportsVerifyBuild == true && remotePlan.steps[0].skipVerifyBuild == true)
    #expect(remotePlan.steps[1].supportsVerifyBuild == true && remotePlan.steps[1].skipVerifyBuild == true)

    // 4. Launching step1 propagates skipVerifyBuild=true to the created Chat and its AgentExecutionRequest.
    let launched = await model.launchHandoffProposal(
        det1, projectID: sbProject.id, agent: connection, model: "gemini-4-neon", effort: "medium",
        skipVerifyBuild: true, title: step1.title, prompt: step1.prompt, useWorktree: false, openAfterLaunch: false
    )
    let step1Chat = try #require(launched)
    #expect(step1Chat.skipVerifyBuild == true)
    let submitted = try #require((await agent.submitted).last)
    #expect(submitted.skipVerifyBuild == true)
}

@MainActor
@Test func handoffPreselectionCrossProviderAliasesDefaultsManualOverrideIssuesAndPerStepAutoAdvance() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hp-preselect-\(UUID().uuidString)", isDirectory: true)
    let plansDir = root.appendingPathComponent("plans", isDirectory: true)
    let inboxDir = root.appendingPathComponent("inbox", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    var claudeProfile = AgentIntegrationFactory.claudeProfile
    claudeProfile.installation = nil
    var antigravityProfile = AgentIntegrationFactory.antigravityProfile
    antigravityProfile.installation = nil
    var codexProfile = AgentIntegrationFactory.codexProfile
    codexProfile.installation = nil

    let claudeConn = claudeProfile.connection
    let agConn = antigravityProfile.connection
    let codexConn = codexProfile.connection

    let claudeAgent = PlanModelTestAgent(connection: claudeConn, models: [])
    let neon = AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["low", "medium", "high", "xhigh"])
    let agAgent = PlanModelTestAgent(connection: agConn, models: [neon])
    let sol = AgentModelInfo(id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", defaultEffort: "medium", efforts: ["low", "medium", "high", "xhigh"])
    let codexAgent = PlanModelTestAgent(connection: codexConn, models: [sol])

    let model = WorkspaceModel(
        agents: [
            AgentRegistration(profile: claudeProfile, integration: claudeAgent, home: root.appendingPathComponent("claude"), generationHome: root.appendingPathComponent("claude"), generationExecutable: nil),
            AgentRegistration(profile: antigravityProfile, integration: agAgent, home: root.appendingPathComponent("ag"), generationHome: root.appendingPathComponent("ag"), generationExecutable: nil),
            AgentRegistration(profile: codexProfile, integration: codexAgent, home: root.appendingPathComponent("codex"), generationHome: root.appendingPathComponent("codex"), generationExecutable: nil),
        ],
        store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir

    var project = Project(path: root.appendingPathComponent("Repo").path)
    project.chatRoleID = AgentRoleID.developer
    try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)

    var coordinatorChat = Chat(session: .init(connection: claudeConn, nativeID: "coord-1"), projectID: project.id, title: "Coordinator", model: "claude-opus-5-6")
    coordinatorChat.effort = "medium"
    coordinatorChat.coordinator = true
    model.state.projects = [project]
    model.state.chats = [coordinatorChat]
    model.state.defaultConnection = claudeConn
    model.coordinator.registerTrigger(.user, for: "test-turn", chatID: coordinatorChat.id)
    model.coordinator.beginTurn(chatID: coordinatorChat.id, localID: "test-turn")

    await model.connect(claudeConn)
    await model.connect(agConn)
    await model.connect(codexConn)

    // 1. Cross-provider model from a Claude coordinator chat switches to Antigravity and selects Gemini 4 Neon + high.
    let crossProposal = HandoffProposal(
        id: "prop-cross", sourceChatID: coordinatorChat.id, targetProjectID: project.id, targetProjectName: project.name,
        title: "Review", prompt: "Review changes", model: "gemini-4-neon", effort: "high"
    )
    let crossSel = model.resolvedHandoffProposalSelection(for: crossProposal)
    #expect(crossSel.agent == agConn)
    #expect(crossSel.model == "gemini-4-neon")
    #expect(crossSel.effort == "high")
    #expect(crossSel.issue == nil)
    #expect(crossSel.isSuggested == true)

    // 2. Aliases (`neon`, `opus`, `sol`, `gemini/neon`, `neon:x-high`) resolve to canonical provider, model and effort.
    let neonAlias = model.resolveSuggestedHandoffSelection(model: "neon", effort: "x-high", project: project.id)
    #expect(neonAlias.agent == agConn && neonAlias.model == "gemini-4-neon" && neonAlias.effort == "xhigh" && neonAlias.issue == nil)
    let opusAlias = model.resolveSuggestedHandoffSelection(model: "opus", effort: nil, project: project.id)
    #expect(opusAlias.agent == claudeConn && opusAlias.model == "claude-opus-5-6" && opusAlias.issue == nil)
    let solAlias = model.resolveSuggestedHandoffSelection(model: "sol:high", effort: nil, project: project.id)
    #expect(solAlias.agent == codexConn && solAlias.model == "gpt-6.2-sol" && solAlias.effort == "high" && solAlias.issue == nil)
    let qualifiedAlias = model.resolveSuggestedHandoffSelection(model: "gemini/neon", effort: "high", project: project.id)
    #expect(qualifiedAlias.agent == agConn && qualifiedAlias.model == "gemini-4-neon" && qualifiedAlias.effort == "high" && qualifiedAlias.issue == nil)

    // Also works for .sessionModels (Antigravity) before the first session lists models.
    await agAgent.setModels([])
    await model.refreshModels(agConn)
    let preSession = model.resolveSuggestedHandoffSelection(model: "neon", effort: "high", project: project.id)
    #expect(preSession.agent == agConn && preSession.model == "gemini-4-neon" && preSession.effort == "high" && preSession.issue == nil)
    await agAgent.setModels([neon])
    await model.refreshModels(agConn)

    // 3. No model given -> neither an ordinary chat (even on `xhigh`) nor the coordinator leaks its own model/effort;
    // both inherit the target project/app default (`model: nil, effort: nil`). Effort-only overrides apply on top of the project default model.
    var normalChat = Chat(session: .init(connection: claudeConn, nativeID: "normal-1"), projectID: project.id, title: "Normal", model: "claude-opus-5-6")
    normalChat.effort = "xhigh"
    model.state.chats.append(normalChat)
    let noModelProposal = HandoffProposal(
        id: "prop-default", sourceChatID: normalChat.id, targetProjectID: project.id, targetProjectName: project.name,
        title: "Default task", prompt: "Do default"
    )
    let defaultSel = model.resolvedHandoffProposalSelection(for: noModelProposal)
    #expect(defaultSel == ResolvedHandoffSelection(agent: claudeConn, model: nil, effort: nil, issue: nil, isSuggested: false))
    var effortOnlyProposal = noModelProposal
    effortOnlyProposal.effort = "low"
    let effortOnlySel = model.resolvedHandoffProposalSelection(for: effortOnlyProposal)
    #expect(effortOnlySel == ResolvedHandoffSelection(agent: claudeConn, model: nil, effort: "low", issue: nil, isSuggested: true))
    var coordinatorProposal = noModelProposal
    coordinatorProposal.sourceChatID = coordinatorChat.id
    #expect(model.resolvedHandoffProposalSelection(for: coordinatorProposal)
            == ResolvedHandoffSelection(agent: claudeConn, model: nil, effort: nil, issue: nil, isSuggested: false))

    // 4. Plan-step card before `handoffPlans` loads still resolves `model`/`effort` from the proposal (fixes 2026-12-24 race).
    let unloadedPlanProposal = HandoffProposal(
        id: "hp-111111111111-222222222222", sourceChatID: coordinatorChat.id, targetProjectID: project.id, targetProjectName: project.name,
        title: "Unloaded plan step", prompt: "Review",
        planID: "11111111-1111-1111-1111-111111111111", stepID: "22222222-2222-2222-2222-222222222222",
        stepPosition: 1, totalSteps: 1, model: "gemini-4-neon", effort: "high"
    )
    let unloadedSel = model.resolvedHandoffProposalSelection(for: unloadedPlanProposal)
    #expect(unloadedSel.agent == agConn && unloadedSel.model == "gemini-4-neon" && unloadedSel.effort == "high" && unloadedSel.issue == nil)

    // 5. Unknown model, bogus prefixed model, unsupported effort, and disconnected provider return issues (no silent fallback).
    let unknownSel = model.resolveSuggestedHandoffSelection(model: "nonexistent-model", effort: "high", project: project.id)
    #expect(unknownSel.issue == .unknownModel(model: "nonexistent-model"))
    let bogusPrefixSel = model.resolveSuggestedHandoffSelection(model: "gemini-99-fake", effort: "high", project: project.id)
    #expect(bogusPrefixSel.issue == .unknownModel(model: "gemini-99-fake"))
    let badEffortSel = model.resolveSuggestedHandoffSelection(model: "neon", effort: "turbo", project: project.id)
    if case .unsupportedEffort(let effort, _, _) = badEffortSel.issue {
        #expect(effort == "turbo")
    } else {
        Issue.record("Expected .unsupportedEffort, got \(String(describing: badEffortSel.issue))")
    }
    model.agentStates[agConn]?.connected = false
    let disconnectedSel = model.resolveSuggestedHandoffSelection(model: "neon", effort: "high", project: project.id)
    #expect(disconnectedSel.agent == agConn)
    if case .providerNotConnected = disconnectedSel.issue {} else {
        Issue.record("Expected .providerNotConnected, got \(String(describing: disconnectedSel.issue))")
    }
    // Remote launch omitting explicit model/effort is rejected while suggestion has an issue (no silent fallback to Claude).
    try HandoffProposalInbox.write(crossProposal, directory: inboxDir)
    model.refreshHandoffProposals()
    let blockedRemote = try RemoteCommand.launchHandoff(
        owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: coordinatorChat.id,
        payload: RemoteHandoffLaunch(id: crossProposal.id, project: project.id.uuidString, agent: "antigravity",
                                     title: crossProposal.title, prompt: crossProposal.prompt)
    )
    await #expect(throws: Error.self) { _ = try await model.executeRemote(blockedRemote) }

    // 6. Manual change before launch wins over suggestion (even when suggestion had an issue).
    let manualLaunch = try #require(await model.launchHandoffProposal(
        crossProposal.id, projectID: project.id, agent: codexConn,
        model: "gpt-6.2-sol", effort: "low",
        title: crossProposal.title, prompt: crossProposal.prompt, useWorktree: false, openAfterLaunch: false
    ))
    #expect(manualLaunch.nativeSession?.connection == codexConn)
    #expect(manualLaunch.model == "gpt-6.2-sol")
    #expect(manualLaunch.effort == "low")
    model.agentStates[agConn]?.connected = true

    // 7. Multi-step plan with different providers/models per step + auto-advance stops with clear reason on unavailable model.
    let step1 = HandoffPlanStep(title: "Step 1 Opus", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 1", model: "opus", effort: "high", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2 Neon", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 2", model: "neon", effort: "medium", status: .pending)
    let step3 = HandoffPlanStep(title: "Step 3 Sol", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do 3", model: "sol", effort: "low", status: .pending)
    let multiPlan = HandoffPlan(sourceChatID: coordinatorChat.id, title: "Multi-Provider Plan", steps: [step1, step2, step3])
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(multiPlan).write(to: HandoffPlanStore.planURL(id: multiPlan.id, directory: plansDir))
    let det1 = HandoffPlan.deterministicProposalID(planID: multiPlan.id, stepID: step1.id)
    try HandoffProposalInbox.write(
        HandoffProposal(id: det1, sourceChatID: coordinatorChat.id, targetProjectID: project.id, targetProjectName: project.name,
                        title: step1.title, prompt: step1.prompt, planID: multiPlan.id, stepID: step1.id,
                        stepPosition: 1, totalSteps: 3, model: step1.model, effort: step1.effort),
        directory: inboxDir
    )
    model.refreshHandoffPlans()
    model.refreshHandoffProposals()

    let control0 = model.handoffPlanControl(for: multiPlan.id)
    let res1 = model.resolvedHandoffStepConfig(for: step1, control: control0)
    let res2 = model.resolvedHandoffStepConfig(for: step2, control: control0)
    let res3 = model.resolvedHandoffStepConfig(for: step3, control: control0)
    #expect(res1.agent == claudeConn && res1.model == "claude-opus-5-6" && res1.effort == "high")
    #expect(res2.agent == agConn && res2.model == "gemini-4-neon" && res2.effort == "medium")
    #expect(res3.agent == codexConn && res3.model == "gpt-6.2-sol" && res3.effort == "low")

    // Enabling auto-advance with nil bulk model preserves each step's own provider, model and effort.
    #expect(model.enableHandoffPlanAutoAdvance(
        planID: multiPlan.id, agent: claudeConn, model: nil, effort: nil, openChat: false, currentChatID: coordinatorChat.id
    ) == nil)
    let approvedControl = model.handoffPlanControl(for: multiPlan.id)
    #expect(approvedControl.approvedSteps[step1.id]?.agent == claudeConn && approvedControl.approvedSteps[step1.id]?.model == "claude-opus-5-6")
    #expect(approvedControl.approvedSteps[step2.id]?.agent == agConn && approvedControl.approvedSteps[step2.id]?.model == "gemini-4-neon")
    #expect(approvedControl.approvedSteps[step3.id]?.agent == codexConn && approvedControl.approvedSteps[step3.id]?.model == "gpt-6.2-sol")

    // Launch step 1, complete step 1, stage step 2, then make step 2's model unavailable -> auto-advance stops with clear pausedDetail.
    let step1Chat = try #require(await model.launchHandoffProposal(
        det1, projectID: project.id, agent: claudeConn, model: "claude-opus-5-6", effort: "high",
        title: step1.title, prompt: step1.prompt, useWorktree: false, openAfterLaunch: false
    ))
    var completedPlan = multiPlan
    completedPlan.steps[0].status = .completed
    completedPlan.steps[0].completedByChatID = step1Chat.id
    completedPlan.steps[1].status = .staged
    let det2 = HandoffPlan.deterministicProposalID(planID: multiPlan.id, stepID: step2.id)
    completedPlan.steps[1].proposalID = det2
    try encoder.encode(completedPlan).write(to: HandoffPlanStore.planURL(id: multiPlan.id, directory: plansDir))
    try HandoffProposalInbox.write(
        HandoffProposal(id: det2, sourceChatID: step1Chat.id, targetProjectID: project.id, targetProjectName: project.name,
                        title: step2.title, prompt: step2.prompt, planID: multiPlan.id, stepID: step2.id,
                        stepPosition: 2, totalSteps: 3, model: step2.model, effort: step2.effort),
        directory: inboxDir
    )
    // Remove gemini-4-neon from Antigravity's discovered models so step 2's approved model is unavailable.
    await agAgent.setModels([AgentModelInfo(id: "gemini-4-flash", displayName: "Gemini 4 Flash", defaultEffort: "medium", efforts: ["low", "medium"])])
    await model.refreshModels(agConn)
    model.runs.removeValue(forKey: step1Chat.id)

    await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: step1Chat.id, status: .completed, hasError: false, wasStopped: false)
    let pausedControl = model.handoffPlanControl(for: multiPlan.id)
    #expect(pausedControl.pausedReason == .targetUnavailable)
    let detail = try #require(pausedControl.pausedDetail)
    #expect(detail.contains("gemini-4-neon"))
    #expect(model.handoffPlanCountdowns[multiPlan.id] == nil)
    #expect(model.remoteHandoffPlan(for: step1Chat)?.pausedDetail == detail)
}

/// Claude, Codex and Antigravity connected, with the Overview coordinator on `coordinatorAgent` as the open chat.
@MainActor private struct HandoffDefaultsFixture {
    nonisolated static let claude = AgentIntegrationFactory.claudeProfile.connection
    nonisolated static let codex = AgentIntegrationFactory.codexProfile.connection
    nonisolated static let antigravity = AgentIntegrationFactory.antigravityProfile.connection
    static let coordinatorModels = [claude: "claude-opus-5-6", codex: "gpt-6.2-sol", antigravity: "gemini-4-neon"]
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hp-defaults-\(UUID().uuidString)", isDirectory: true)
    let model: WorkspaceModel, project: Project, coordinator: Chat

    init(coordinatorAgent: AgentConnectionID, appDefault: AgentConnectionID, chatModels: [String: ModelChoice]? = nil) async throws {
        let repo = root.appendingPathComponent("Repo", isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        model = Self.makeModel(root: root)
        var project = Project(path: repo.path)
        project.chatRoleID = AgentRoleID.developer
        project.chatModels = chatModels
        var coordinator = Chat(session: .init(connection: coordinatorAgent, nativeID: "coord"), projectID: project.id, title: "Coordinator",
                               model: Self.coordinatorModels[coordinatorAgent] ?? "")
        coordinator.effort = "high"
        coordinator.coordinator = true
        self.project = project; self.coordinator = coordinator
        model.state.projects = [project]
        model.state.chats = [coordinator]
        model.state.defaultConnection = appDefault
        model.chatID = coordinator.id
        for agent in model.agentIDs { await model.connect(agent) }
    }
    /// A second call on the same root is the app after a restart.
    static func makeModel(root: URL) -> WorkspaceModel {
        let efforts = ["low", "medium", "high"]
        let models = [codex: AgentModelInfo(id: "gpt-6.2-sol", displayName: "GPT-6.2 Sol", defaultEffort: "medium", efforts: efforts),
                      antigravity: AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: efforts)]
        let profiles = [AgentIntegrationFactory.claudeProfile, AgentIntegrationFactory.codexProfile, AgentIntegrationFactory.antigravityProfile]
        let model = WorkspaceModel(
            agents: profiles.map { original in
                var profile = original
                profile.installation = nil
                let home = root.appendingPathComponent(profile.connection.agent.rawValue)
                return AgentRegistration(profile: profile,
                                         integration: PlanModelTestAgent(connection: profile.connection, models: models[profile.connection].map { [$0] } ?? []),
                                         home: home, generationHome: home, generationExecutable: nil)
            },
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
        )
        model.handoffPlansDirectory = root.appendingPathComponent("plans", isDirectory: true)
        model.handoffProposalDirectory = root.appendingPathComponent("inbox", isDirectory: true)
        return model
    }
    /// From before the launch: the app discards a newer card of the coordinator that no turn of the user asked for.
    func card(model named: String? = nil, effort: String? = nil) -> HandoffProposal {
        HandoffProposal(id: "card", sourceChatID: coordinator.id, targetProjectID: project.id, targetProjectName: project.name,
                        title: "Task", prompt: "Do it", createdAt: Date().addingTimeInterval(-60), model: named, effort: effort)
    }
    func step(_ title: String, status: HandoffPlanStepStatus, model named: String? = nil) -> HandoffPlanStep {
        HandoffPlanStep(title: title, targetProjectID: project.id, targetProjectName: project.name, prompt: title, model: named, status: status)
    }
    func write(_ plan: HandoffPlan) throws {
        try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
        model.refreshHandoffPlans()
    }
    func stage(_ plan: HandoffPlan, step index: Int, from chat: String) throws -> HandoffProposal {
        let step = plan.steps[index]
        let proposal = HandoffProposal(id: HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step.id), sourceChatID: chat,
                                       targetProjectID: project.id, targetProjectName: project.name, title: step.title, prompt: step.prompt,
                                       planID: plan.id, stepID: step.id, stepPosition: index + 1, totalSteps: plan.steps.count,
                                       model: step.model, effort: step.effort)
        try write(proposal)
        return proposal
    }
    func write(_ proposal: HandoffProposal) throws {
        try FileManager.default.createDirectory(at: model.handoffProposalDirectory, withIntermediateDirectories: true)
        try HandoffProposalInbox.write(proposal, directory: model.handoffProposalDirectory)
        model.refreshHandoffProposals()
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@MainActor
@Test(arguments: [HandoffDefaultsFixture.claude, HandoffDefaultsFixture.codex, HandoffDefaultsFixture.antigravity])
func coordinatorHandoffsStartWithTheTargetProjectsDefault(coordinatorAgent: AgentConnectionID) async throws {
    typealias F = HandoffDefaultsFixture
    // The project and the app each default to a provider the coordinator does not run on.
    let others = [F.claude, F.codex, F.antigravity].filter { $0 != coordinatorAgent }
    let choice = ModelChoice(model: F.coordinatorModels[others[0]], effort: "low")
    let fixture = try await F(coordinatorAgent: coordinatorAgent, appDefault: others[1], chatModels: [others[0].agent.rawValue: choice])
    defer { fixture.remove() }
    let model = fixture.model
    #expect(model.currentAgent == coordinatorAgent)

    func unnamed(_ agent: AgentConnectionID) -> ResolvedHandoffSelection { .init(agent: agent, model: nil, effort: nil, issue: nil, isSuggested: false) }
    #expect(model.resolvedHandoffProposalSelection(for: fixture.card()) == unnamed(others[0]))
    #expect(model.resolvedDefaultModel(others[0], project: fixture.project.id) == choice.model)

    // Every plan step follows the same rule, and a named model still picks its own provider.
    let named = try #require(F.coordinatorModels[coordinatorAgent])
    let plan = HandoffPlan(sourceChatID: fixture.coordinator.id, title: "Plan", steps: [
        fixture.step("One", status: .staged), fixture.step("Two", status: .pending), fixture.step("Three", status: .pending, model: named),
    ])
    try fixture.write(plan)
    let card = try fixture.stage(plan, step: 0, from: fixture.coordinator.id)
    #expect(model.resolvedHandoffProposalSelection(for: card) == unnamed(others[0]))
    let steps = plan.steps.map { model.resolvedHandoffStepConfig(for: $0, control: model.handoffPlanControl(for: plan.id)) }
    #expect(steps.map(\.agent) == [others[0], others[0], coordinatorAgent])
    #expect(steps.map(\.model) == [nil, nil, named])
    #expect(steps.allSatisfy { $0.issue == nil })
    let namedCard = model.resolvedHandoffProposalSelection(for: fixture.card(model: named, effort: "low"))
    #expect(namedCard == .init(agent: coordinatorAgent, model: named, effort: "low", issue: nil, isSuggested: true))

    // Without a saved project model the app default applies, even when it is the coordinator's provider.
    model.state.projects[0].chatModels = nil
    #expect(model.resolvedHandoffProposalSelection(for: fixture.card()) == unnamed(others[1]))
    model.state.defaultConnection = coordinatorAgent
    #expect(model.resolvedHandoffProposalSelection(for: fixture.card()) == unnamed(coordinatorAgent))
}

@MainActor
@Test func projectDefaultHandoffAgentPrefersModelsThenTheAppDefaultThenRegistrationOrder() async throws {
    typealias F = HandoffDefaultsFixture
    let fixture = try await F(coordinatorAgent: F.claude, appDefault: F.codex)
    defer { fixture.remove() }
    let model = fixture.model
    let claude = F.claude.agent.rawValue, codex = F.codex.agent.rawValue, antigravity = F.antigravity.agent.rawValue
    func projectDefault(_ choices: [String: ModelChoice]?) -> AgentConnectionID? {
        model.state.projects[0].chatModels = choices
        return model.projectDefaultHandoffAgent(for: fixture.project.id)
    }
    #expect(projectDefault(nil) == nil)
    #expect(projectDefault(["unregistered": .init(model: "x"), codex: .init()]) == nil)
    #expect(projectDefault([codex: .init(effort: "high"), antigravity: .init(model: "gemini-4-neon")]) == F.antigravity)
    #expect(projectDefault([claude: .init(model: "a"), codex: .init(model: "b")]) == F.codex)
    #expect(projectDefault([claude: .init(model: "a"), antigravity: .init(model: "b")]) == F.claude)
    #expect(projectDefault([claude: .init(effort: "low"), codex: .init(effort: "low")]) == F.codex)
}

@MainActor
@Test func aDefaultProviderThatCannotRunStaysSelectedWithItsIssue() async throws {
    typealias F = HandoffDefaultsFixture
    let fixture = try await F(coordinatorAgent: F.claude, appDefault: F.claude, chatModels: [F.codex.agent.rawValue: .init(model: "gpt-6.2-sol")])
    defer { fixture.remove() }
    let model = fixture.model
    let plan = HandoffPlan(sourceChatID: fixture.coordinator.id, title: "Plan", steps: [fixture.step("One", status: .staged)])
    try fixture.write(plan)
    let planCard = try fixture.stage(plan, step: 0, from: fixture.coordinator.id)
    try fixture.write(fixture.card())
    let name = model.handoffProviderName(F.codex)

    model.agentStates[F.codex]?.connected = false
    for card in [fixture.card(), planCard] {
        let selection = model.resolvedHandoffProposalSelection(for: card)
        #expect(selection == .init(agent: F.codex, model: nil, effort: nil, issue: .providerNotConnected(agentName: name), isSuggested: false))
    }
    let remote = try #require(await model.remoteSnapshot(projects: [fixture.project.id.uuidString]).chats.first { $0.id == fixture.coordinator.id })
    #expect(remote.coordinator == true)
    #expect(remote.handoffs?.count == 2)
    #expect(remote.handoffs?.allSatisfy { $0.defaultAgent == "codex" && $0.selectionIssue == "providerNotConnected" && $0.hasSuggestedSelection == nil } == true)
    #expect(remote.handoffPlan?.steps.first?.selectionIssue == "providerNotConnected")

    model.agentStates[F.codex]?.installed = false
    #expect(model.resolvedHandoffProposalSelection(for: fixture.card()).issue == .providerNotInstalled(agentName: name))
    #expect(model.resolvedHandoffProposalSelection(for: fixture.card()).agent == F.codex)

    model.agentStates[F.codex]?.installed = true
    model.agentStates[F.codex]?.connected = true
    #expect(model.resolvedHandoffProposalSelection(for: fixture.card()).issue == nil)
}

@MainActor
@Test func unnamedPlanStepsAutoAdvanceOnTheProjectDefaultAndKeepOverridesAfterRestart() async throws {
    typealias F = HandoffDefaultsFixture
    let fixture = try await F(coordinatorAgent: F.claude, appDefault: F.claude, chatModels: [F.codex.agent.rawValue: .init(model: "gpt-6.2-sol", effort: "low")])
    defer { fixture.remove() }
    let model = fixture.model
    var plan = HandoffPlan(sourceChatID: fixture.coordinator.id, title: "Plan", steps: [
        fixture.step("One", status: .staged), fixture.step("Two", status: .pending), fixture.step("Three", status: .pending),
    ])
    try fixture.write(plan)
    let card = try fixture.stage(plan, step: 0, from: fixture.coordinator.id)
    #expect(model.updatePendingHandoffPlanStepConfig(planID: plan.id, stepID: plan.steps[2].id, agent: F.antigravity,
                                                     model: "gemini-4-neon", updateModel: true))
    // The same selections the review sheet submits.
    let selections = Dictionary(uniqueKeysWithValues: plan.steps.map { step in
        let resolved = model.resolvedHandoffStepConfig(for: step, control: model.handoffPlanControl(for: plan.id))
        return (step.id, HandoffPlanStepSelectionInput(agent: resolved.agent, model: resolved.model, effort: resolved.effort))
    })
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: F.codex, model: nil, effort: nil, stepSelections: selections,
                                               openChat: false, currentChatID: fixture.coordinator.id) == nil)
    let approved = plan.steps.map { model.handoffPlanControl(for: plan.id).approvedSteps[$0.id] }
    #expect(approved.map { $0?.agent } == [F.codex, F.codex, F.antigravity])
    #expect(approved.map { $0?.model } == [nil, nil, "gemini-4-neon"])

    let selection = model.resolvedHandoffProposalSelection(for: card)
    let first = try #require(await model.launchHandoffProposal(card.id, projectID: fixture.project.id, agent: selection.agent, model: selection.model,
                                                              effort: selection.effort, title: card.title, prompt: card.prompt,
                                                              useWorktree: false, openAfterLaunch: false))
    #expect(first.nativeSession?.connection == F.codex && first.model == "gpt-6.2-sol" && first.effort == "low")
    plan.steps[0].status = .completed
    plan.steps[0].completedByChatID = first.id
    plan.steps[1].status = .staged
    try fixture.write(plan)
    let second = try fixture.stage(plan, step: 1, from: first.id)
    model.runs.removeValue(forKey: first.id)
    await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: first.id, status: .completed, hasError: false, wasStopped: false)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)
    #expect(model.handoffPlanCountdowns[plan.id] != nil)
    model.cancelHandoffPlanCountdown(planID: plan.id)

    try await model.store.save(model.state)
    let restarted = F.makeModel(root: fixture.root)
    restarted.state = try await restarted.store.load()
    for agent in restarted.agentIDs { await restarted.connect(agent) }
    restarted.refreshHandoffPlans()
    restarted.refreshHandoffProposals()
    #expect(restarted.resolvedHandoffProposalSelection(for: second).agent == F.codex)
    let third = restarted.resolvedHandoffStepConfig(for: plan.steps[2], control: restarted.handoffPlanControl(for: plan.id))
    #expect(third.agent == F.antigravity && third.model == "gemini-4-neon" && third.issue == nil)
    #expect(restarted.resolvedHandoffProposalSelection(for: fixture.card()).agent == F.codex)
}

/// A saved plan in a model without connected agents; its project can carry `scripts/verify-project.py`.
@MainActor private struct PlanFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hp-fix-\(UUID().uuidString)", isDirectory: true)
    let model: WorkspaceModel, project: Project, creator: Chat, plan: HandoffPlan
    static let customID = "custom-auditor"
    var control: HandoffPlanControl { model.handoffPlanControl(for: plan.id) }
    func approved(_ index: Int) -> HandoffPlanApprovedStep? { control.approvedSteps[plan.steps[index].id] }

    init(statuses: [HandoffPlanStepStatus] = [.staged, .pending], verifyBuild: Bool = false, agents: [AgentRegistration]? = nil) throws {
        let plans = root.appendingPathComponent("plans", isDirectory: true), inbox = root.appendingPathComponent("inbox", isDirectory: true)
        let repo = root.appendingPathComponent("Repo", isDirectory: true)
        for folder in [plans, inbox, repo.appendingPathComponent("scripts")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        if verifyBuild { try Data("#\n".utf8).write(to: repo.appendingPathComponent("scripts/verify-project.py")) }
        var project = Project(path: repo.path)
        project.chatRoleID = Self.customID
        let creator = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Planner", model: "m")
        let steps = statuses.enumerated().map { index, status in
            HandoffPlanStep(title: "Step \(index + 1)", targetProjectID: project.id, targetProjectName: project.name, prompt: "Do \(index + 1)", status: status)
        }
        let plan = HandoffPlan(sourceChatID: creator.id, title: "Plan", steps: steps)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plans))
        let store = AppStore(file: root.appendingPathComponent("meta.sqlite")), jobs = JobStore(file: root.appendingPathComponent("jobs.json"))
        if let agents {
            model = WorkspaceModel(agents: agents, store: store, capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                              summaryResources: nil, summaryHome: root.appendingPathComponent("claude"), jobStore: jobs)
        } else {
            model = WorkspaceModel(store: store, summaryResources: nil, jobStore: jobs)
        }
        model.handoffPlansDirectory = plans
        model.handoffProposalDirectory = inbox
        model.state.roles = AgentRoleCatalog(custom: [AgentRole(id: Self.customID, titleRU: "Аудитор", titleEN: "Auditor", summaryRU: "", summaryEN: "",
                                                                profile: .workspace(), builtin: false)])
        model.state.projects = [project]
        model.state.chats = [creator]
        model.refreshHandoffPlans()
        model.refreshHandoffProposals()
        self.project = project; self.creator = creator; self.plan = plan
    }
    func enable(stepSelections: [String: HandoffPlanStepSelectionInput] = [:]) {
        #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, model: nil, effort: nil, stepSelections: stepSelections, openChat: false) == nil)
    }
    /// Gives the custom role more rights under the same ID.
    func widenRole() { model.state.roles?.custom[0].profile.network.toggle() }
    func setAddOns(_ addOns: [String]?, step: Int = 1) -> Bool {
        model.updatePendingHandoffPlanStepConfig(planID: plan.id, stepID: plan.steps[step].id, roleAddOns: addOns, updateRoleAddOns: true)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@MainActor
@Test func changingAStepConfigNeverApprovesAChangedRole() throws {
    let fixture = try PlanFixture(), model = fixture.model; defer { fixture.remove() }
    fixture.enable()
    let signed = try #require(fixture.approved(1))
    #expect(signed.roleProfileDigest != nil)
    // The same role: the change is signed again and the plan keeps running.
    #expect(fixture.setAddOns(["mail"]))
    let resigned = try #require(fixture.approved(1))
    #expect(resigned.roleAddOns == ["mail"] && resigned.digest != signed.digest && resigned.roleProfileDigest == signed.roleProfileDigest)
    #expect(fixture.control.pausedReason == nil)

    // The same role ID with other rights: the choice is saved, the approval is not renewed, the countdown stops.
    let proposal = try #require(model.handoffProposals.first)
    let config = HandoffPlanAutoAdvance.LaunchConfig(planID: fixture.plan.id, currentStepID: fixture.plan.steps[0].id, nextStepID: fixture.plan.steps[1].id,
                                                     proposalID: proposal.id, targetProjectID: fixture.project.id, agent: .appClaude, roleID: nil,
                                                     effectiveRoleID: PlanFixture.customID, model: nil, effort: nil, openChat: false)
    model.handoffPlanCountdownDuration = 60
    model.startHandoffPlanCountdown(plan: fixture.plan, currentStep: fixture.plan.steps[0], nextStep: fixture.plan.steps[1], proposal: proposal, config: config)
    fixture.widenRole()
    #expect(fixture.setAddOns([]))
    #expect(fixture.control.pausedReason == .roleChanged && model.handoffPlanCountdowns.isEmpty)
    #expect(fixture.approved(1) == resigned && fixture.control.stepOverrides[fixture.plan.steps[1].id]?.roleAddOns == [])

    // Another role ID, then Operator.
    fixture.enable()
    model.state.projects[0].chatRoleID = AgentRoleID.developer
    let beforeDeveloper = fixture.approved(1)
    #expect(fixture.setAddOns(["mail"]))
    #expect(fixture.control.pausedReason == .roleChanged && fixture.approved(1) == beforeDeveloper)
    fixture.enable()
    model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
    let beforeOperator = fixture.approved(1)
    #expect(fixture.setAddOns([]))
    #expect(fixture.control.pausedReason == .operatorRoleNotAutoLaunched && fixture.approved(1) == beforeOperator)

    // A step that was never approved, and a plan without auto-advance.
    model.state.projects[0].chatRoleID = PlanFixture.customID
    fixture.enable()
    model.mutateHandoffPlanControl(for: fixture.plan.id) { $0.approvedSteps[fixture.plan.steps[1].id] = nil }
    #expect(fixture.setAddOns(["mail"]))
    #expect(fixture.control.pausedReason == .planModified && fixture.approved(1) == nil)
    fixture.enable()
    model.disableHandoffPlanAutoAdvance(planID: fixture.plan.id)
    fixture.widenRole()
    let untouched = fixture.control.approvedSteps
    #expect(fixture.setAddOns([]))
    #expect(fixture.control.approvedSteps == untouched && fixture.control.pausedReason == nil)
}

@MainActor
@Test func resumeAndLaunchGateNoticeARoleThatChangedUnderTheSameID() async throws {
    let fixture = try PlanFixture(), model = fixture.model; defer { fixture.remove() }
    fixture.enable()
    model.pauseHandoffPlanAutoAdvance(planID: fixture.plan.id, reason: .userPaused)
    fixture.widenRole()
    #expect(!model.resumeHandoffPlanAutoAdvance(planID: fixture.plan.id))
    #expect(fixture.control.pausedReason == .roleChanged)

    fixture.enable()
    fixture.widenRole()
    let step = fixture.plan.steps[0], card = try #require(model.handoffProposals.first)
    let outcome = await model.launchHandoffProposalOutcome(card.id, projectID: fixture.project.id, agent: .appClaude, model: nil, effort: nil,
                                                          title: step.title, prompt: step.prompt, useWorktree: false, openAfterLaunch: false,
                                                          markWebVisible: false, isAutoAdvance: true)
    guard case .rejected = outcome else { Issue.record("launched with a changed role"); return }
    #expect(fixture.control.pausedReason == .roleChanged && fixture.control.stepLaunchStates.isEmpty)
}

@MainActor
@Test func resumeKeepsAStepThatSkipsVerifyBuild() throws {
    let fixture = try PlanFixture(verifyBuild: true), model = fixture.model; defer { fixture.remove() }
    fixture.enable(stepSelections: [fixture.plan.steps[1].id: .init(agent: .appClaude, skipVerifyBuild: true)])
    #expect(fixture.approved(1)?.skipVerifyBuild == true)
    model.pauseHandoffPlanAutoAdvance(planID: fixture.plan.id, reason: .userPaused)
    #expect(model.resumeHandoffPlanAutoAdvance(planID: fixture.plan.id))
    #expect(fixture.control.pausedReason == nil)
}

@MainActor
@Test func theBulkVerifyBuildSwitchCoversOnlyStepsThatCanStillChange() throws {
    let fixture = try PlanFixture(statuses: [.completed, .staged, .staged, .pending], verifyBuild: true), model = fixture.model; defer { fixture.remove() }
    var running = Chat(id: "running", projectID: fixture.project.id, title: "Step 2", model: "m")
    running.handoffPlanRef = HandoffPlanRef(planID: fixture.plan.id, stepID: fixture.plan.steps[1].id)
    model.state.chats.append(running)
    model.mutateHandoffPlanControl(for: fixture.plan.id) {
        $0.stepChatIDs[fixture.plan.steps[1].id] = "running"
        $0.stepLaunchStates[fixture.plan.steps[1].id] = .launched
    }
    let editable = model.verifyBuildEditableSteps(in: fixture.plan)
    #expect(editable.map(\.title) == ["Step 3", "Step 4"])
    for step in editable {
        #expect(model.updatePendingHandoffPlanStepConfig(planID: fixture.plan.id, stepID: step.id, skipVerifyBuild: true, updateSkipVerifyBuild: true))
    }
}

@MainActor
@Test func theChatThatCreatedAnUnfinishedPlanStaysOutOfTheArchive() throws {
    let fixture = try PlanFixture(), model = fixture.model; defer { fixture.remove() }
    model.claudeConnected = true
    let later = Date().addingTimeInterval(60 * 24 * 3600), id = fixture.creator.id
    #expect(!model.isChatInActiveHandoffPlan(fixture.creator) && model.isChatProtectedByActiveHandoffPlan(fixture.creator))
    #expect(model.canArchiveChat(id) && !model.autoArchiveCandidates(now: later).contains(id))
    #expect(model.archivableDoneChats([id]).isEmpty)
    // Creator stays protected after Step 1 launches while Step 2 remains pending.
    model.mutateHandoffPlanControl(for: fixture.plan.id) {
        $0.stepChatIDs[fixture.plan.steps[0].id] = "step1-chat"
        $0.stepLaunchStates[fixture.plan.steps[0].id] = .launched
    }
    #expect(model.isChatProtectedByActiveHandoffPlan(fixture.creator))
    #expect(!model.autoArchiveCandidates(now: later).contains(id) && model.archivableDoneChats([id]).isEmpty)
    model.cancelHandoffPlan(fixture.plan.id)
    #expect(!model.isChatProtectedByActiveHandoffPlan(fixture.creator))
    #expect(model.autoArchiveCandidates(now: later) == [id] && model.archivableDoneChats([id]) == [id])
}

@MainActor
@Test func launchNowDuringTheCountdownStartsWhatTheCardShows() async throws {
    var profile = AgentIntegrationFactory.antigravityProfile
    profile.installation = nil
    let connection = profile.connection, home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let agent = PlanModelTestAgent(connection: connection, models: [
        AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium"])])
    let fixture = try PlanFixture(verifyBuild: true, agents: [
        AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)])
    defer { fixture.remove(); try? FileManager.default.removeItem(at: home) }
    let model = fixture.model, step = fixture.plan.steps[0]
    model.state.projects[0].chatRoleID = AgentRoleID.developer
    await model.connect(connection)
    #expect(model.updatePendingHandoffPlanStepConfig(planID: fixture.plan.id, stepID: step.id, roleAddOns: ["mail"], updateRoleAddOns: true,
                                                     skipVerifyBuild: true, updateSkipVerifyBuild: true))
    let proposal = try #require(model.handoffProposals.first)
    let countdown = HandoffPlanAutoAdvanceCountdown(
        planID: fixture.plan.id, currentStepID: step.id, nextStepID: step.id, nextStepPosition: 1, totalSteps: 2, nextStepTitle: step.title,
        targetProjectName: fixture.project.name, proposalID: proposal.id, sourceChatID: fixture.creator.id, creatorChatID: fixture.creator.id,
        summary: nil, nextStepNotes: nil,
        config: .init(planID: fixture.plan.id, currentStepID: step.id, nextStepID: step.id, proposalID: proposal.id, targetProjectID: fixture.project.id,
                      agent: connection, roleID: nil, effectiveRoleID: AgentRoleID.developer, model: nil, effort: nil, openChat: true),
        startedAt: Date(), fireAt: Date().addingTimeInterval(60), remainingSeconds: 60)
    await HandoffProposalCard(model: model, proposal: proposal, remainingCount: 2).launch(countdown: countdown)
    let launched = try #require(model.state.chats.first { $0.handoffPlanRef != nil }, "\(model.error ?? "")")
    #expect(launched.skipVerifyBuild == true && launched.roleAddOns == ["mail"])
    #expect(model.chatID == launched.id)
}

@MainActor
@Test func aReplacedPlanClosesOnceAndStaysOpenAfterRestore() async throws {
    let fixture = try PlanFixture(), model = fixture.model; defer { fixture.remove() }
    fixture.enable()
    let card = try #require(model.handoffProposals.first), file = HandoffPlanStore.planURL(id: fixture.plan.id, directory: model.handoffPlansDirectory)
    var replaced = try #require(HandoffPlanStore.load(id: fixture.plan.id, directory: model.handoffPlansDirectory))
    replaced.replacedAt = Date(timeIntervalSince1970: 1_798_000_000); replaced.replacedByID = "new"
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(replaced).write(to: file)

    // The card is still on screen, but it no longer launches.
    let launched = await model.launchHandoffProposal(card.id, projectID: fixture.project.id, agent: .appClaude, title: card.title, prompt: card.prompt,
                                                     useWorktree: false, openAfterLaunch: false)
    #expect(launched == nil && model.error != nil && fixture.control.stepLaunchStates.isEmpty && fixture.control.closedAt == nil)

    await model.refreshHandoffPlansAsync()
    #expect(fixture.control.closedAt == replaced.replacedAt && fixture.control.replacedAt == replaced.replacedAt)
    #expect(!fixture.control.autoAdvanceEnabled && fixture.control.pausedReason == nil && model.handoffProposals.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: model.handoffProposalDirectory.appendingPathComponent(card.id + ".json").path))
    #expect(!model.isChatProtectedByActiveHandoffPlan(fixture.creator))

    #expect(model.restoreHandoffPlan(fixture.plan.id))
    await model.refreshHandoffPlansAsync()
    model.refreshHandoffPlans()
    #expect(fixture.control.closedAt == nil && model.handoffProposals.map(\.id) == [card.id])
    #expect(model.handoffPlan(id: fixture.plan.id)?.isReplaced(control: fixture.control) == false)
}

@MainActor
@Test func completedHandoffPlanAutoMarksReadAndArchivesCleanStepChats() async throws {
    var profile = AgentIntegrationFactory.claudeProfile
    profile.installation = nil
    let connection = profile.connection, home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let agent = PlanModelTestAgent(connection: connection, models: [AgentModelInfo(id: "m", displayName: "M")])
    let fixture = try PlanFixture(statuses: [.completed, .completed], agents: [
        AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)])
    defer { fixture.remove(); try? FileManager.default.removeItem(at: home) }
    let model = fixture.model, plan = fixture.plan
    await model.connect(connection)
    model.state.autoArchiveInactiveChats = false
    model.showingAttention = true
    model.turnTriageOverride = { _ in TurnTriage.Outcome(decision: .done, summary: "Completed cleanly", question: nil) }

    var step1Chat = Chat(session: .init(connection: connection, nativeID: "n1"), projectID: fixture.project.id, title: "Step 1", model: "m")
    step1Chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: plan.steps[0].id)
    step1Chat.unreadCompletionID = "turn:s1:1"
    step1Chat.lastTurnOutcome = .completed
    var step2Chat = Chat(session: .init(connection: connection, nativeID: "n2"), projectID: fixture.project.id, title: "Step 2", model: "m")
    step2Chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: plan.steps[1].id)
    step2Chat.unreadCompletionID = "turn:s2:1"
    step2Chat.lastTurnOutcome = .completed
    model.state.chats.append(contentsOf: [step1Chat, step2Chat])
    model.notices.append(AppNotice(threadID: step1Chat.id, title: "Unread", detail: "Step 1", completionID: "turn:s1:1"))
    model.mutateHandoffPlanControl(for: plan.id) {
        $0.stepChatIDs[plan.steps[0].id] = step1Chat.id
        $0.stepChatIDs[plan.steps[1].id] = step2Chat.id
    }

    await model.refreshHandoffPlansAsync()

    let archived1 = try #require(model.chat(step1Chat.id))
    let archived2 = try #require(model.chat(step2Chat.id))
    #expect(archived1.isArchived && archived1.autoArchivedAt != nil && !archived1.hasUnreadResponse && archived1.readAt != nil)
    #expect(archived2.isArchived && archived2.autoArchivedAt != nil && !archived2.hasUnreadResponse && archived2.readAt != nil)
    #expect(model.notices.filter { $0.threadID == step1Chat.id }.isEmpty)
    #expect(model.overviewUnreadDone.isEmpty)
    #expect(model.chat(fixture.creator.id)?.isArchived == false)

    // Restoring an auto-archived step chat keeps it out of the archive on subsequent refreshes.
    #expect(await model.setChatArchived(step1Chat.id, archived: false, revealArchive: false, openRestored: false))
    #expect(await model.autoArchiveCompletedPlanChats(planID: plan.id).isEmpty)
    #expect(model.chat(step1Chat.id)?.isArchived == false)
}

@MainActor
@Test func completedHandoffPlanKeepsStepChatsWithUnresolvedErrorsUnreadAndUnarchived() async throws {
    var profile = AgentIntegrationFactory.claudeProfile
    profile.installation = nil
    let connection = profile.connection, home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let agent = PlanModelTestAgent(connection: connection, models: [AgentModelInfo(id: "m", displayName: "M")])
    let fixture = try PlanFixture(statuses: [.completed, .completed, .completed, .completed], agents: [
        AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)])
    defer { fixture.remove(); try? FileManager.default.removeItem(at: home) }
    let model = fixture.model
    await model.connect(connection)
    model.showingAttention = true
    model.turnTriageOverride = { _ in TurnTriage.Outcome(decision: .done, summary: "Done", question: nil) }

    var plan = fixture.plan
    plan.steps[0].result = .done
    plan.steps[2].result = .notDone
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
    model.refreshHandoffPlans()

    func makeStepChat(_ index: Int, failed: Bool = false, outcome: AgentExecutionOutcome = .completed) -> Chat {
        var chat = Chat(session: .init(connection: connection, nativeID: "err-\(index)"), projectID: fixture.project.id, title: "Step \(index + 1)", model: "m")
        chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: plan.steps[index].id)
        chat.unreadCompletionID = "turn:err-\(index):1"
        chat.lastTurnFailed = failed ? true : nil
        chat.lastTurnOutcome = outcome
        return chat
    }
    let clean = makeStepChat(0)
    let turnFailed = makeStepChat(1, failed: true, outcome: .failed)
    let notDone = makeStepChat(2)
    let failedOutcome = makeStepChat(3, failed: false, outcome: .failed)
    model.state.chats.append(contentsOf: [clean, turnFailed, notDone, failedOutcome])
    model.mutateHandoffPlanControl(for: plan.id) {
        for (i, chat) in [clean, turnFailed, notDone, failedOutcome].enumerated() {
            $0.stepChatIDs[plan.steps[i].id] = chat.id
        }
    }

    let archived = await model.autoArchiveCompletedPlanChats(planID: plan.id)
    #expect(archived == [clean.id])
    #expect(model.chat(clean.id)?.isArchived == true && model.chat(clean.id)?.hasUnreadResponse == false)
    for kept in [turnFailed.id, notDone.id, failedOutcome.id] {
        let chat = try #require(model.chat(kept))
        #expect(!chat.isArchived && chat.hasUnreadResponse && chat.readAt == nil)
    }

    // Settling the failed chat later does not abruptly auto-archive it.
    model.clearChatWaiting(turnFailed.id, resolved: true)
    #expect(await model.autoArchiveCompletedPlanChats(planID: plan.id).isEmpty)
    #expect(model.chat(turnFailed.id)?.isArchived == false)
}

@MainActor
@Test func completedHandoffPlanKeepsStepChatsWithOpenQuestionsOrRequestsUnreadAndUnarchived() async throws {
    var profile = AgentIntegrationFactory.claudeProfile
    profile.installation = nil
    let connection = profile.connection, home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let agent = PlanModelTestAgent(connection: connection, models: [AgentModelInfo(id: "m", displayName: "M")])
    let fixture = try PlanFixture(statuses: [.completed, .completed, .completed, .completed], agents: [
        AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)])
    defer { fixture.remove(); try? FileManager.default.removeItem(at: home) }
    let model = fixture.model, plan = fixture.plan
    await model.connect(connection)
    model.showingAttention = true

    func makeStepChat(_ index: Int) -> Chat {
        var chat = Chat(session: .init(connection: connection, nativeID: "q-\(index)"), projectID: fixture.project.id, title: "Step \(index + 1)", model: "m")
        chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: plan.steps[index].id)
        chat.unreadCompletionID = "turn:q-\(index):1"
        chat.lastTurnOutcome = .completed
        return chat
    }
    let clean = makeStepChat(0)
    let asking = makeStepChat(1)
    let pendingQuestion = makeStepChat(2)
    let openSettings = makeStepChat(3)
    model.state.chats.append(contentsOf: [clean, asking, pendingQuestion, openSettings])
    model.mutateHandoffPlanControl(for: plan.id) {
        for (i, chat) in [clean, asking, pendingQuestion, openSettings].enumerated() {
            $0.stepChatIDs[plan.steps[i].id] = chat.id
        }
    }

    model.turnTriageOverride = { chat in
        if chat.id == asking.id {
            return TurnTriage.Outcome(decision: .waiting, summary: "Needs clarification",
                                      question: AgentTurnQuestion(text: "Which branch should I deploy?", options: ["main", "staging"]))
        }
        return TurnTriage.Outcome(decision: .done, summary: "Done", question: nil)
    }
    model.pending.append(PendingAction(
        interaction: AgentInteraction(
            id: UUID(),
            session: try #require(pendingQuestion.nativeSession),
            turn: "t-q",
            kind: .questions([AgentInteraction.Field(id: "q1", text: "Continue?", options: [], secret: false, required: true, header: "Choice")]),
            reason: "Question",
            details: "Pick one"
        ),
        threadID: pendingQuestion.id
    ))
    model.pending.append(PendingAction(
        interaction: AgentInteraction(
            id: UUID(),
            session: try #require(openSettings.nativeSession),
            turn: "t-a",
            kind: .approval(canAllow: true),
            reason: "Needs approval",
            details: "Run command"
        ),
        threadID: openSettings.id
    ))

    let archived = await model.autoArchiveCompletedPlanChats(planID: plan.id)
    #expect(archived == [clean.id])
    #expect(model.chat(clean.id)?.isArchived == true && model.chat(clean.id)?.hasUnreadResponse == false)
    for kept in [asking.id, pendingQuestion.id, openSettings.id] {
        let chat = try #require(model.chat(kept))
        #expect(!chat.isArchived && chat.hasUnreadResponse)
    }
    #expect(model.chat(asking.id)?.currentTurnCheck?.waits == true)
}

@MainActor
@Test func completedHandoffPlanDefersBusyStepUntilTurnFinishesAndSkipsProtectedOrCancelledPlans() async throws {
    var profile = AgentIntegrationFactory.claudeProfile
    profile.installation = nil
    let connection = profile.connection, home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let agent = PlanModelTestAgent(connection: connection, models: [AgentModelInfo(id: "m", displayName: "M")])
    let fixture = try PlanFixture(statuses: [.completed, .completed, .completed], agents: [
        AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)])
    defer { fixture.remove(); try? FileManager.default.removeItem(at: home) }
    let model = fixture.model, plan = fixture.plan
    await model.connect(connection)
    model.showingAttention = true
    model.turnTriageOverride = { _ in TurnTriage.Outcome(decision: .done, summary: "Done", question: nil) }

    var step1 = Chat(session: .init(connection: connection, nativeID: "b1"), projectID: fixture.project.id, title: "Step 1", model: "m")
    step1.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: plan.steps[0].id)
    step1.unreadCompletionID = "turn:b1:1"
    var step2 = Chat(session: .init(connection: connection, nativeID: "b2"), projectID: fixture.project.id, title: "Step 2", model: "m")
    step2.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: plan.steps[1].id)
    step2.unreadCompletionID = "turn:b2:1"
    var step3 = Chat(session: .init(connection: connection, nativeID: "b3"), projectID: fixture.project.id, title: "Step 3", model: "m")
    step3.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: plan.steps[2].id)
    step3.unreadCompletionID = "turn:b3:1"
    step3.pinned = true
    model.state.chats.append(contentsOf: [step1, step2, step3])
    model.mutateHandoffPlanControl(for: plan.id) {
        $0.stepChatIDs[plan.steps[0].id] = step1.id
        $0.stepChatIDs[plan.steps[1].id] = step2.id
        $0.stepChatIDs[plan.steps[2].id] = step3.id
    }
    // Step 2 is still running its final turn when plan.json marks it completed.
    model.runs[step2.id] = ChatRunState(running: true, turnID: "t2")

    await model.refreshHandoffPlansAsync()
    #expect(model.chat(step1.id)?.isArchived == true && model.chat(step1.id)?.hasUnreadResponse == false)
    #expect(model.chat(step2.id)?.isArchived == false && model.chat(step2.id)?.hasUnreadResponse == true)
    #expect(model.chat(step3.id)?.isArchived == false)

    // Once Step 2 finishes its turn (even with autoAdvance off), evaluateHandoffPlanAutoAdvanceAfterTurn archives it.
    model.runs[step2.id]?.running = false
    model.runs[step2.id]?.turnID = nil
    if let i = model.state.chats.firstIndex(where: { $0.id == step2.id }) {
        model.state.chats[i].lastTurnOutcome = .completed
    }
    await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: step2.id, status: .completed, hasError: false, wasStopped: false)
    #expect(model.chat(step2.id)?.isArchived == true && model.chat(step2.id)?.hasUnreadResponse == false)
    #expect(model.chat(step3.id)?.isArchived == false)

    // Cancelled plans never auto-archive their step chats.
    let cancelledPlan = HandoffPlan(sourceChatID: fixture.creator.id, title: "Cancelled", steps: [
        HandoffPlanStep(title: "Done Step", targetProjectID: fixture.project.id, targetProjectName: fixture.project.name, prompt: "p", status: .completed)
    ])
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(cancelledPlan).write(to: HandoffPlanStore.planURL(id: cancelledPlan.id, directory: model.handoffPlansDirectory))
    var cancelledChat = Chat(session: .init(connection: connection, nativeID: "c1"), projectID: fixture.project.id, title: "Cancelled Step", model: "m")
    cancelledChat.handoffPlanRef = HandoffPlanRef(planID: cancelledPlan.id, stepID: cancelledPlan.steps[0].id)
    cancelledChat.unreadCompletionID = "turn:c1:1"
    model.state.chats.append(cancelledChat)
    model.mutateHandoffPlanControl(for: cancelledPlan.id) {
        $0.stepChatIDs[cancelledPlan.steps[0].id] = cancelledChat.id
        $0.cancelledAt = Date()
    }
    await model.refreshHandoffPlansAsync()
    #expect(model.chat(cancelledChat.id)?.isArchived == false && model.chat(cancelledChat.id)?.hasUnreadResponse == true)
}

@Test func plannedRestartIntentIsPrivateSingleUseAndExpires() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("intent-\(UUID().uuidString).json"), now = Date()
    defer { try? FileManager.default.removeItem(at: url) }
    func taken(_ kind: PlannedRestartIntent.Kind, age: TimeInterval) throws -> PlannedRestartIntent? {
        try PlannedRestartIntent(kind: kind, recordedAt: now.addingTimeInterval(-age), activeAutoAdvancePlanIDs: ["p"]).save(to: url)
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        let value = PlannedRestartIntent.take(from: url, now: now)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        return value
    }
    #expect(try taken(.plannedRestart, age: 599)?.activeAutoAdvancePlanIDs == ["p"])
    #expect(PlannedRestartIntent.take(from: url, now: now) == nil)
    #expect(try taken(.plannedRestart, age: 601) == nil)
    #expect(try taken(.cleanQuit, age: 86_400)?.kind == .cleanQuit)
    for kind in [PlannedRestartIntent.Kind.plannedRestart, .cleanQuit] { #expect(try taken(kind, age: -61) == nil) }
    try Data("{}".utf8).write(to: url)
    #expect(PlannedRestartIntent.take(from: url, now: now) == nil && !FileManager.default.fileExists(atPath: url.path))
}

/// A plan with auto-advance whose first step runs in chat "a", and the files of one restart.
@MainActor private struct RestartFixture {
    let plans: CoordinatorPlanFixture
    let plan: HandoffPlan
    var model: WorkspaceModel { plans.model }
    var continuationURL: URL { plans.base.root.appendingPathComponent("continuation.json") }
    var intentURL: URL { plans.base.root.appendingPathComponent("intent.json") }
    var reason: HandoffPlanPauseReason? { plans.control(plan).pausedReason }

    init(completed: Bool = false) async throws {
        plans = try await CoordinatorPlanFixture()
        plan = try plans.startedPlan(completed: completed)
        let reply = await plans.ask(.setPlanAutoAdvance, plan: plan) { $0.enabled = true }
        #expect(reply.status == .done, "\(reply.message)")
    }
    func intent(_ kind: PlannedRestartIntent.Kind) throws {
        try PlannedRestartIntent(kind: kind, recordedAt: Date(), activeAutoAdvancePlanIDs: model.activeAutoAdvancePlanIDsForPlannedRestart()).save(to: intentURL)
    }
    @discardableResult func boot() -> [String] { model.recoverHandoffPlansForBoot(continuationURL: continuationURL, intentURL: intentURL) }
    func incidents() async -> [AutonomyIncident] {
        await model.autonomyIntake.settle()
        return model.autonomyIntake.incidents.filter { $0.kind == .unexpectedRestart }
    }
}

@Suite @MainActor struct PlannedRestartPlanTests {
    @Test func aPlannedRestartKeepsAPlanThatDidNotAskForIt() async throws {
        let fixture = try await RestartFixture(), model = fixture.model
        #expect(model.activeAutoAdvancePlanIDsForPlannedRestart() == [fixture.plan.id])
        // An autonomous restart has no continuation; a manual one may continue only another chat.
        for continued in [[], ["boss"]] {
            try fixture.intent(.plannedRestart)
            if !continued.isEmpty { try RestartContinuation(chatIDs: continued, requestedAt: Date()).save(to: fixture.continuationURL) }
            #expect(fixture.boot() == continued)
            #expect(fixture.reason == nil && model.pendingPlannedRestartAutoAdvancePlans.isEmpty)
            model.pauseUnqueuedPlannedRestartAutoAdvancePlans()
            #expect(fixture.reason == nil && !FileManager.default.fileExists(atPath: fixture.intentURL.path))
        }
        #expect(await fixture.incidents().isEmpty)

        // The plan whose own chat asked still needs its continuation message.
        try fixture.intent(.plannedRestart)
        try RestartContinuation(chatIDs: ["a"], requestedAt: Date()).save(to: fixture.continuationURL)
        fixture.boot()
        #expect(fixture.reason == nil && model.pendingPlannedRestartAutoAdvancePlans == [fixture.plan.id: "a"])
        model.pauseUnqueuedPlannedRestartAutoAdvancePlans()
        #expect(fixture.reason == .appRestarted)
        await fixture.plans.base.remove()
    }

    @Test func aPlannedRestartFailsClosedOnDriftAnUnlistedPlanAndAnInterruptedLaunch() async throws {
        let fixture = try await RestartFixture(), model = fixture.model, plan = fixture.plan
        try PlannedRestartIntent(kind: .plannedRestart, recordedAt: Date(), activeAutoAdvancePlanIDs: []).save(to: fixture.intentURL)
        fixture.boot()
        #expect(fixture.reason == .appRestarted)

        model.mutateHandoffPlanControl(for: plan.id) { $0.pausedReason = nil }
        try fixture.intent(.plannedRestart)
        model.mutateHandoffPlanControl(for: plan.id) { $0.stepLaunchStates[plan.steps[1].id] = .launching }
        fixture.boot()
        #expect(fixture.reason == .interruptedLaunch && fixture.plans.control(plan).stepLaunchStates[plan.steps[1].id] == .uncertain)

        model.mutateHandoffPlanControl(for: plan.id) { $0.pausedReason = nil; $0.stepLaunchStates[plan.steps[1].id] = nil }
        try fixture.intent(.plannedRestart)
        var changed = plan
        changed.steps[1].prompt = "Something else"
        try fixture.plans.write(changed)
        fixture.boot()
        #expect(fixture.reason == .planModified)
        #expect(await fixture.incidents().isEmpty)
        await fixture.plans.base.remove()
    }

    @Test func aPlannedRestartBetweenTwoStepsStartsTheNextOne() async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model
        model.handoffPlanCountdownDuration = 60
        model.planQueue.settleDelay = .zero; model.planQueue.safetyInterval = .seconds(3600)
        try fixture.intent(.plannedRestart)
        fixture.boot()
        #expect(fixture.reason == nil && model.handoffPlanCountdowns[fixture.plan.id] == nil)
        model.planQueue.start()
        try await fixture.plans.base.eventually { model.handoffPlanCountdowns[fixture.plan.id] != nil || fixture.reason != nil }
        #expect(model.handoffPlanCountdowns[fixture.plan.id]?.nextStepID == fixture.plan.steps[1].id && fixture.reason == nil, "\(String(describing: fixture.reason))")
        model.cancelHandoffPlanCountdown(planID: fixture.plan.id)
        model.planQueue.stop()
        await fixture.plans.base.remove()
    }

    @Test(arguments: ["failed", "uncertain turn", "uncertain launch", "rollback", "old report", "long downtime"]) func onlyACleanPlannedRestartKeepsAutoAdvance(_ trouble: String) async throws {
        let fixture = try await RestartFixture(), model = fixture.model, plan = fixture.plan, watchdog = model.autonomyWatchdog.watchdog
        try fixture.intent(.plannedRestart)
        func report(_ date: Date) throws {
            try FileManager.default.createDirectory(at: watchdog.folder, withIntermediateDirectories: true)
            try Data(#"{"reason": "crash_loop", "boot_nonce": "n", "timestamp": \#(Int(date.timeIntervalSince1970))}"#.utf8).write(to: watchdog.reportFile)
        }
        var now = Date()
        switch trouble {
        case "failed": try fixture.plans.base.change("a") { $0.lastTurnFailed = true }
        case "uncertain turn": try fixture.plans.base.change("a") { $0.lastTurnOutcome = .uncertain }
        case "uncertain launch": model.mutateHandoffPlanControl(for: plan.id) { $0.stepLaunchStates[plan.steps[1].id] = .uncertain }
        case "rollback": try report(now)
        case "old report": try report(now.addingTimeInterval(-3600))
        default: now += 601
        }
        model.recoverHandoffPlansForBoot(continuationURL: fixture.continuationURL, intentURL: fixture.intentURL, now: now)
        #expect(fixture.reason == (trouble == "old report" ? nil : .appRestarted))
        await fixture.plans.base.remove()
    }

    @Test(arguments: [HandoffPlanPauseReason.userPaused, .queuedQuotaWait]) func aPlannedRestartKeepsAnEarlierPause(_ reason: HandoffPlanPauseReason) async throws {
        let fixture = try await RestartFixture()
        // The list was written before the pause.
        try fixture.intent(.plannedRestart)
        fixture.model.pauseHandoffPlanAutoAdvance(planID: fixture.plan.id, reason: reason)
        let before = fixture.plans.control(fixture.plan)
        fixture.boot()
        #expect(fixture.plans.control(fixture.plan) == before && fixture.reason == reason)
        await fixture.plans.base.remove()
    }

    @Test func aCleanQuitPausesWithoutAnIncident() async throws {
        let fixture = try await RestartFixture()
        try fixture.intent(.cleanQuit)
        fixture.boot()
        #expect(fixture.reason == .appRestarted)
        #expect(await fixture.incidents().isEmpty)
        await fixture.plans.base.remove()
    }

    @Test(arguments: [true, false]) func aCrashRaisesAnIncidentThatAResumeCloses(_ autonomy: Bool) async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model, plan = fixture.plan
        model.state.projects[0].autonomyMode = autonomy ? .groomingOnly : .off
        model.handoffPlanCountdownDuration = 10
        fixture.boot()
        #expect(fixture.reason == .appRestarted)
        let found = await fixture.incidents(), incident = try #require(found.first)
        #expect(found.count == 1 && incident.severity == .p1 && incident.code == WorkspaceModel.unexpectedRestartIncidentCode(planID: plan.id))
        #expect(WorkspaceModel.unexpectedRestartPlanID(from: incident.code) == plan.id && WorkspaceModel.unexpectedRestartPlanID(from: "turn.failed") == nil)
        // Without the project's consent nothing about it is kept.
        #expect(incident.projectID == (autonomy ? fixture.plans.base.project.id : nil) && incident.chatID == (autonomy ? "a" : nil))
        #expect((incident.detail?.contains(plan.title) == true) == autonomy)

        #expect(model.resumeHandoffPlanAutoAdvance(planID: plan.id) && fixture.reason == nil)
        try await fixture.plans.base.eventually { model.autonomyIntake.incidents.isEmpty }
        #expect(try await model.autonomyIntake.ledger.incident(incident.id)?.state == .resolved)
        await model.continueHandoffPlanAfterWait(plan.id)
        #expect(model.handoffPlanCountdowns[plan.id]?.nextStepID == plan.steps[1].id, "\(String(describing: fixture.reason))")
        model.cancelHandoffPlanCountdown(planID: plan.id)
        await fixture.plans.base.remove()
    }

    @Test(arguments: ["finished", "finished before the crash", "cancelled", "step by step"]) func anIncidentOfAPlanThatIsOverCloses(_ end: String) async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model, project = fixture.plans.base.project.id
        model.state.projects[0].autonomyMode = .groomingOnly
        var finished = fixture.plan
        for index in finished.steps.indices { finished.steps[index].status = .completed }
        if end == "finished before the crash" { try fixture.plans.write(finished) }
        fixture.boot()
        #expect(fixture.reason == .appRestarted)
        guard let incident = await fixture.incidents().first else {
            #expect(end == "finished before the crash")
            return await fixture.plans.base.remove()
        }
        // The plan still waits, so its card stays.
        model.refreshHandoffPlans()
        #expect(await fixture.incidents().map(\.id) == [incident.id] && model.autonomyDecisionItems(projectID: project).count == 1)

        switch end {
        case "finished": try fixture.plans.write(finished)
        case "cancelled": model.cancelHandoffPlan(fixture.plan.id)
        case "step by step": model.mutateHandoffPlanControl(for: fixture.plan.id) { $0.autoAdvanceEnabled = false }
        default: Issue.record("The finished plan raised an incident")
        }
        // The card goes at once, even before the plans are read again.
        if end != "finished" { #expect(model.autonomyDecisionItems(projectID: project).isEmpty) }
        model.refreshHandoffPlans()
        #expect(model.autonomyDecisionItems(projectID: project).isEmpty)
        #expect(await fixture.incidents().isEmpty)
        #expect(try await model.autonomyIntake.ledger.incident(incident.id)?.state == .resolved)
        await fixture.plans.base.remove()
    }

    @Test func theWebDismissesTheIncidentOfAPausedPlan() async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model, project = fixture.plans.base.project.id
        model.state.projects[0].autonomyMode = .groomingOnly
        fixture.boot()
        let incident = try #require(await fixture.incidents().first)
        func card() -> RemoteBacklogCard? { model.remoteBacklogCards(projectID: project).first { $0.id == "incident:" + incident.id.uuidString } }
        let shown = try #require(card())
        #expect(shown.actions == ["resume", "dismiss"])
        // A pause that the user cannot simply end still has a way out.
        model.mutateHandoffPlanControl(for: fixture.plan.id) { $0.pausedReason = .planModified }
        #expect(card()?.actions == ["dismiss"])
        let click = try RemoteCommand.backlogAction(owner: "o", device: "d", project: project.uuidString, card: shown.id, action: .dismiss, digest: shown.digest)
        #expect(try await model.executeRemote(click) == "submitted")
        #expect(card() == nil && fixture.reason == .planModified)
        #expect(try await model.autonomyIntake.ledger.incident(incident.id)?.state == .ignored)
        // Repeated dismissal is idempotent (`isIncidentAlreadyDismissed`), while resuming a dismissed incident is refused.
        #expect(try await model.executeRemote(click) == "submitted")
        let resume = try RemoteCommand.backlogAction(owner: "o", device: "d", project: project.uuidString, card: shown.id, action: .resume, digest: shown.digest)
        await #expect(throws: RemoteFailure.self) { try await model.executeRemote(resume) }
        await fixture.plans.base.remove()
    }

    @Test func aCrashDuringALaunchRaisesAnIncidentToo() async throws {
        let fixture = try await RestartFixture(completed: true)
        fixture.model.mutateHandoffPlanControl(for: fixture.plan.id) { $0.stepLaunchStates[fixture.plan.steps[1].id] = .launching }
        fixture.boot()
        #expect(fixture.reason == .interruptedLaunch)
        #expect(await fixture.incidents().count == 1)
        await fixture.plans.base.remove()
    }

    @Test func aPlanPausedForPendingRestartSurvivesPlannedRestart() async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model, plan = fixture.plan
        model.handoffPlanCountdownDuration = 60
        model.planQueue.settleDelay = .zero; model.planQueue.safetyInterval = .seconds(3600)

        // When a pending restart pauses auto-advance with .restartPending, it is still carried over a planned restart.
        model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .restartPending)
        #expect(fixture.reason == .restartPending)
        #expect(model.activeAutoAdvancePlanIDsForPlannedRestart() == [plan.id])
        try fixture.intent(.plannedRestart)
        fixture.boot()
        #expect(fixture.reason == nil)
        model.planQueue.start()
        try await fixture.plans.base.eventually { model.handoffPlanCountdowns[plan.id] != nil || fixture.reason != nil }
        #expect(model.handoffPlanCountdowns[plan.id]?.nextStepID == plan.steps[1].id && fixture.reason == nil, "\(String(describing: fixture.reason))")
        model.cancelHandoffPlanCountdown(planID: plan.id)
        model.planQueue.stop()

        // A clean quit with a stale .restartPending transitions cleanly to .appRestarted rather than staying .restartPending.
        model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .restartPending)
        try fixture.intent(.cleanQuit)
        fixture.boot()
        #expect(fixture.reason == .appRestarted)
        await fixture.plans.base.remove()
    }

    @Test func aUserApprovedPlanResumesAfterPlannedRestartEvenWithCoordinatorAutonomyOff() async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model, plan = fixture.plan
        model.handoffPlanCountdownDuration = 60
        model.planQueue.settleDelay = .zero; model.planQueue.safetyInterval = .seconds(3600)
        // Mark the plan as user-approved (not coordinator-managed) and turn coordinator autonomy off.
        model.mutateHandoffPlanControl(for: plan.id) { $0.coordinatorManagedAutoAdvance = nil }
        model.setCoordinatorAutonomyEnabled(false)
        #expect(!model.state.coordinatorMayLaunch)

        try fixture.intent(.plannedRestart)
        fixture.boot()
        #expect(fixture.reason == nil)
        model.planQueue.start()
        try await fixture.plans.base.eventually { model.handoffPlanCountdowns[plan.id] != nil || fixture.reason != nil }
        #expect(model.handoffPlanCountdowns[plan.id]?.nextStepID == plan.steps[1].id && fixture.reason == nil, "\(String(describing: fixture.reason))")
        model.cancelHandoffPlanCountdown(planID: plan.id)
        model.planQueue.stop()
        await fixture.plans.base.remove()
    }

    @Test func aManuallyCompletedStepWithAnEarlierFailureDoesNotPoisonPlannedRestart() async throws {
        let fixture = try await RestartFixture(completed: false), model = fixture.model, plan = fixture.plan
        try fixture.plans.base.change("a") { $0.lastTurnFailed = true }
        model.mutateHandoffPlanControl(for: plan.id) {
            $0.manualStepCompletions[plan.steps[0].id.lowercased()] = HandoffPlanManualCompletion(summary: "Resolved manually", completedAt: Date())
        }
        try fixture.intent(.plannedRestart)
        fixture.boot()
        #expect(fixture.reason == nil)
        await fixture.plans.base.remove()
    }

    @Test func topLevelAutonomySettingsPersistAcrossStoreReload() async throws {
        let fixture = try await RestartFixture(), model = fixture.model
        model.setCoordinatorAutonomyEnabled(true)
        model.setCoordinatorLaunchMandateEnabled(true)
        model.setAutonomySelfHealingMode(.shadow)
        await model.flushPersist()

        let reloaded = try await model.store.load()
        #expect(reloaded.isCoordinatorAutonomyEnabled)
        #expect(reloaded.isCoordinatorLaunchMandateEnabled)
        #expect(reloaded.autonomySelfHealingMode == .shadow)
        await fixture.plans.base.remove()
    }
}

@MainActor
@Test func completedHandoffPlanSurfacesDeliverablesInOverviewAndPlanSummaryWhileAutoArchiving() async throws {
    var profile = AgentIntegrationFactory.claudeProfile
    profile.installation = nil
    let connection = profile.connection, home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let agent = PlanModelTestAgent(connection: connection, models: [AgentModelInfo(id: "m", displayName: "M")])
    let fixture = try PlanFixture(statuses: [.completed, .completed], agents: [
        AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)])
    defer { fixture.remove(); try? FileManager.default.removeItem(at: home) }
    let model = fixture.model
    await model.connect(connection)
    model.showingAttention = true
    model.turnTriageOverride = { _ in TurnTriage.Outcome(decision: .done, summary: "Done", question: nil) }

    let projectRoot = URL(fileURLWithPath: fixture.project.path, isDirectory: true)
    let video = projectRoot.appendingPathComponent("docs/research/guide/tour.mp4")
    let sheet = projectRoot.appendingPathComponent("docs/research/guide/contact-sheet.png")
    let report = projectRoot.appendingPathComponent("docs/research/guide/report.pdf")
    let source = projectRoot.appendingPathComponent("Sources/Helper.swift")
    for file in [video, sheet, report, source] {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: file)
    }

    var plan = fixture.plan
    plan.steps[0].result = .done
    plan.steps[0].summary = "Recorded feature guide."
    plan.steps[0].nextStepNotes = "Video saved at docs/research/guide/tour.mp4 and contact sheet at docs/research/guide/contact-sheet.png."
    plan.steps[1].result = .done
    plan.steps[1].summary = "Published final report."
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
    model.refreshHandoffPlans()

    func makeStepChat(_ index: Int) -> Chat {
        var chat = Chat(session: .init(connection: connection, nativeID: "deliv-\(index)"), projectID: fixture.project.id, title: "Step \(index + 1)", model: "m")
        chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: plan.steps[index].id)
        chat.unreadCompletionID = "turn:deliv-\(index):1"
        chat.lastTurnOutcome = .completed
        return chat
    }
    let step1Chat = makeStepChat(0)
    let step2Chat = makeStepChat(1)
    model.state.chats.append(contentsOf: [step1Chat, step2Chat])
    model.mutateHandoffPlanControl(for: plan.id) {
        $0.stepChatIDs[plan.steps[0].id] = step1Chat.id
        $0.stepChatIDs[plan.steps[1].id] = step2Chat.id
    }
    model.persist()
    await model.flushPersist()
    // Persist the PDF deliverable only in Step 2's assistant transcript so transcript extraction is verified too.
    try await model.store.saveTranscript(
        AgentTranscriptSnapshot(
            conversation: ConversationID(step2Chat.id),
            source: try #require(step2Chat.nativeSession),
            revision: "1",
            capturedAt: Date(),
            completeness: .complete,
            items: [AgentTranscriptItem(id: "a1", kind: .assistant, text: "Report ready: [report.pdf](file://\(report.path)) (code in `Sources/Helper.swift`).")]
        )
    )

    let archived = await model.autoArchiveCompletedPlanChats(planID: plan.id)
    await model.autonomyIntake.settle()

    // Both step chats are still auto-archived.
    #expect(Set(archived) == Set([step1Chat.id, step2Chat.id]))
    #expect(model.chat(step1Chat.id)?.isArchived == true && model.chat(step2Chat.id)?.isArchived == true)

    // Deliverables are persisted on the plan summary and exposed in Overview completed plans.
    let deliverables = model.handoffPlanDeliverables(for: plan)
    #expect(deliverables.map(\.path) == [video.path, sheet.path, report.path])
    #expect(deliverables.map(\.kind) == [.video, .image, .document])
    let completedOverview = try #require(model.overviewCompletedPlans.first { $0.id == plan.id })
    #expect(completedOverview.deliverables.map(\.path) == [video.path, sheet.path, report.path])
    #expect(completedOverview.steps[0].deliverables.map(\.path) == [video.path, sheet.path])
    #expect(completedOverview.steps[1].deliverables.map(\.path) == [report.path])

    // Overview tells about them without asking for anything.
    func events() -> [OverviewAutonomyEvent] { model.autonomyIntake.overviewEvents.filter { $0.kind == .deliverables && $0.planID == plan.id } }
    let event = try #require(events().first)
    #expect(!event.needsAttention && event.detail?.contains("tour.mp4") == true)
    #expect(!model.autonomyIntake.openOverviewEvents.contains { $0.id == event.id } && !model.overviewAutonomyDecisions.contains { $0.id == event.id })
    #expect(!model.overviewWaiting.contains { if case .autonomyEvent(let item) = $0.item { item.id == event.id } else { false } })

    // The web dismisses it only through a shared project and only by its own ID; the event does not come back.
    func dismiss(_ eventID: String, project: UUID? = nil) async throws -> String {
        try await model.executeRemote(RemoteCommand.dismissAutonomyEvent(owner: "o", device: "d", project: (project ?? fixture.project.id).uuidString, eventID: eventID))
    }
    await #expect(throws: RemoteFailure.self) { try await dismiss(event.id.uuidString.lowercased(), project: UUID()) }
    await #expect(throws: RemoteFailure.self) { try await dismiss(UUID().uuidString.lowercased()) }
    #expect(try await dismiss(event.id.uuidString.lowercased()) == "submitted")
    await model.autonomyIntake.settle()
    #expect(events().isEmpty && model.handoffPlanControl(for: plan.id).deliverablesDismissedAt != nil && model.handoffPlanDeliverables(for: plan).isEmpty)
    model.mutateHandoffPlanControl(for: plan.id) { $0.deliverablesSurfacedAt = nil }
    #expect(await model.autoArchiveCompletedPlanChats(planID: plan.id).isEmpty)
    await model.autonomyIntake.settle()
    #expect(events().isEmpty)

    // A plan that finished more than a day ago keeps its files but gets no event.
    let now = Date()
    model.mutateHandoffPlanControl(for: plan.id) {
        $0.deliverablesDismissedAt = nil; $0.stepDeliverables = [:]
        $0.finishedAt = now.addingTimeInterval(-HandoffPlanDeliverables.surfaceMaxAge - 1)
    }
    await model.collectAndSurfacePlanDeliverables(for: plan, now: now)
    await model.autonomyIntake.settle()
    #expect(events().isEmpty && model.handoffPlanControl(for: plan.id).deliverablesSurfacedAt == now)
    #expect(model.handoffPlanDeliverables(for: plan).map(\.path) == [video.path, sheet.path, report.path])

    // One that finished within the day is told about, and "all" clears it.
    model.mutateHandoffPlanControl(for: plan.id) { $0.deliverablesSurfacedAt = nil; $0.finishedAt = now.addingTimeInterval(-3600) }
    await model.collectAndSurfacePlanDeliverables(for: plan, now: now)
    #expect(events().count == 1)
    #expect(try await dismiss(RemoteControl.allDeliverables) == "submitted")
    await model.autonomyIntake.settle()
    #expect(events().isEmpty)
}

@Suite @MainActor struct StalledAutoAdvanceRecoveryTests {
    @Test func recoversWhenTurnEndIsMissedAfterCompleteHandoffStep() async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model, plan = fixture.plan
        model.handoffPlanCountdownDuration = 60
        await model.refreshHandoffPlansAsync()
        await model.refreshHandoffProposalsAsync()

        // While the step chat is still running its turn, recovery must wait and not pause the plan.
        model.runs["a"] = ChatRunState(running: true, turnID: "turn-1")
        await model.recoverStalledHandoffPlanAutoAdvance()
        #expect(model.handoffPlanCountdowns[plan.id] == nil && fixture.reason == nil)

        // Turn-end event is missed and the run is cleared (e.g. server disconnect/reset): recovery launches the countdown.
        model.runs["a"] = nil
        await model.recoverStalledHandoffPlanAutoAdvance()
        #expect(model.handoffPlanCountdowns[plan.id]?.nextStepID == plan.steps[1].id && fixture.reason == nil, "\(String(describing: fixture.reason))")
        model.cancelHandoffPlanCountdown(planID: plan.id)
        await fixture.plans.base.remove()
    }

    @Test func defersRecoveryWhileProviderServerIsDisconnectedAndResumesOnReconnect() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("stalled-reconnect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Shop"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var profile = AgentIntegrationFactory.codexProfile
        profile.installation = nil
        let connection = profile.connection
        let agent = PlanModelTestAgent(connection: connection, models: [
            AgentModelInfo(id: "gpt-5.4", displayName: "GPT-5.4", isDefault: true, defaultEffort: "medium", efforts: ["medium", "high"])
        ])
        let project = Project(path: root.appendingPathComponent("Shop").path)
        var step1Chat = Chat(id: "a", projectID: project.id, title: "Step 1", model: "gpt-5.4")
        step1Chat.nativeSession = AgentSessionReference(connection: connection, nativeID: "s1")
        let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: project.id, targetProjectName: project.name,
                                    prompt: "Do step 1", status: .completed, result: .done, completedByChatID: "a")
        let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: project.id, targetProjectName: project.name,
                                    prompt: "Do step 2", status: .staged)
        let plan = HandoffPlan(sourceChatID: "boss", title: "Reconnect Plan", steps: [step1, step2])
        step1Chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: step1.id)

        let model = WorkspaceModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: root, generationHome: root, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
        )
        model.handoffPlansDirectory = root.appendingPathComponent("plans")
        model.handoffProposalDirectory = root.appendingPathComponent("proposals")
        try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: model.handoffProposalDirectory, withIntermediateDirectories: true)
        model.state.projects = [project]
        model.state.chats = [Chat(id: "boss", projectID: project.id, title: "Boss", model: "gpt-5.4"), step1Chat]
        model.handoffPlanCountdownDuration = 60
        model.planQueue.settleDelay = .zero; model.planQueue.safetyInterval = .seconds(3600)

        await model.connect(connection)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
        model.mutateHandoffPlanControl(for: plan.id) {
            $0.stepChatIDs[step1.id.lowercased()] = "a"
            $0.stepLaunchStates[step1.id.lowercased()] = .launched
        }
        #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: connection, model: "gpt-5.4", effort: "medium", openChat: false) == nil)
        await model.refreshHandoffPlansAsync()
        await model.refreshHandoffProposalsAsync()

        // Simulate provider server disconnect (shared connectsAtLaunch engine) after complete_handoff_step.
        model.agentStates[connection]?.connected = false
        await model.recoverStalledHandoffPlanAutoAdvance()
        #expect(model.handoffPlanCountdowns[plan.id] == nil && model.handoffPlanControl(for: plan.id).pausedReason == nil)

        // Once the provider server finishes restarting and reconnects, planQueue reconciliation recovers the stalled step.
        model.agentStates[connection]?.connected = true
        model.planQueue.start()
        let deadline = Date().addingTimeInterval(5)
        while model.handoffPlanCountdowns[plan.id] == nil && model.handoffPlanControl(for: plan.id).pausedReason == nil && Date() < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(model.handoffPlanCountdowns[plan.id]?.nextStepID == step2.id && model.handoffPlanControl(for: plan.id).pausedReason == nil,
                "\(String(describing: model.handoffPlanControl(for: plan.id).pausedReason))")
        model.cancelHandoffPlanCountdown(planID: plan.id)
        model.planQueue.stop()
    }

    @Test func recoversAfterEarlierFailedTurnWhenStepCompletedLater() async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model, plan = fixture.plan
        model.handoffPlanCountdownDuration = 60
        let earlier = Date().addingTimeInterval(-120)
        try fixture.plans.base.change("a") {
            $0.updated = earlier
            $0.lastTurnOutcome = .failed
            $0.lastTurnFailed = true
        }
        var updatedPlan = plan
        updatedPlan.steps[0].completedAt = earlier.addingTimeInterval(60)
        try fixture.plans.write(updatedPlan)
        await model.refreshHandoffPlansAsync()
        await model.refreshHandoffProposalsAsync()

        await model.recoverStalledHandoffPlanAutoAdvance()
        #expect(model.handoffPlanCountdowns[plan.id]?.nextStepID == plan.steps[1].id && fixture.reason == nil, "\(String(describing: fixture.reason))")
        model.cancelHandoffPlanCountdown(planID: plan.id)
        await fixture.plans.base.remove()
    }

    @Test func doesNotRecoverPausedOrDisabledPlans() async throws {
        let fixture = try await RestartFixture(completed: true), model = fixture.model, plan = fixture.plan
        model.handoffPlanCountdownDuration = 60
        await model.refreshHandoffPlansAsync()
        await model.refreshHandoffProposalsAsync()

        model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .userPaused)
        await model.recoverStalledHandoffPlanAutoAdvance()
        #expect(model.handoffPlanCountdowns[plan.id] == nil && fixture.reason == .userPaused)

        model.disableHandoffPlanAutoAdvance(planID: plan.id)
        await model.recoverStalledHandoffPlanAutoAdvance()
        #expect(model.handoffPlanCountdowns[plan.id] == nil && !fixture.plans.control(plan).autoAdvanceEnabled)
        await fixture.plans.base.remove()
    }
}
