import Foundation
import Testing
import AgentContract
@testable import ContextCore
@testable import ContextDesk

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

    let model = DeskModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        pluginDirectory: root.appendingPathComponent("plugins"),
        summaryResources: nil,
        summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
    )
    model.state = state
    model.handoffProposalDirectory = inbox
    model.handoffPlansDirectory = plansDir
    model.recoverHandoffPlanLaunchStatesOnLaunch()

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

    let model = DeskModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        pluginDirectory: root.appendingPathComponent("plugins"),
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

    let model = DeskModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        pluginDirectory: root.appendingPathComponent("plugins"),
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
    model.recoverHandoffPlanLaunchStatesOnLaunch()
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .appRestarted)

    model.mutateHandoffPlanControl(for: plan.id) {
        $0.stepLaunchStates[step2.id] = .launching
        $0.pausedReason = nil
    }
    model.recoverHandoffPlanLaunchStatesOnLaunch()
    #expect(model.handoffPlanControl(for: plan.id).stepLaunchStates[step2.id] == .uncertain)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .interruptedLaunch)

    // Clear uncertain launch state and enable autoAdvance cleanly.
    model.mutateHandoffPlanControl(for: plan.id) { $0.stepLaunchStates.removeValue(forKey: step2.id) }
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, openChat: false, currentChatID: step1Chat.id) == nil)
    #expect(model.handoffPlanControl(for: plan.id).autoAdvanceEnabled)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    // 2. Countdown producers: userPaused, userActivityInChat, restartPending, stepDismissed.
    let cfg = HandoffPlanAutoAdvance.LaunchConfig(
        planID: plan.id, currentStepID: step1.id, nextStepID: step2.id, proposalID: det2,
        targetProjectID: project.id, agent: .appClaude, roleID: nil, effectiveRoleID: AgentRoleID.developer, openChat: false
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
    #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, openChat: false, currentChatID: step1Chat.id) == nil)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    // Operator role blocks enabling autoAdvance.
    model.state.projects[0].chatRoleID = AgentRoleID.fullOperator
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, openChat: false, currentChatID: step1Chat.id) == .operatorRoleNotAutoLaunched)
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

    let model = DeskModel(
        agents: [],
        store: store,
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        pluginDirectory: root.appendingPathComponent("plugins"),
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
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, openChat: false, currentChatID: step1Chat.id) == nil)

    // 1. Tampered proposal file on disk -> launch gate rejects with .proposalMismatch.
    var tamperedProp = prop2
    tamperedProp.prompt = "Tampered prompt in card"
    try HandoffProposalInbox.write(tamperedProp, directory: inbox)
    let outcome1 = await model.launchHandoffProposalOutcome(
        det2, projectID: project.id, agent: .appClaude, roleID: nil,
        title: step2.title, prompt: tamperedProp.prompt, useWorktree: false,
        openAfterLaunch: false, markWebVisible: false, isAutoAdvance: true
    )
    if case .rejected = outcome1 {} else { Issue.record("Expected .rejected for tampered proposal") }
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .proposalMismatch)

    // Restore valid proposal and re-approve.
    try HandoffProposalInbox.write(prop2, directory: inbox)
    #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, openChat: false, currentChatID: step1Chat.id) == nil)

    // 2. Tampered plan.json on disk -> launch gate rejects with .planModified.
    var tamperedPlan = plan
    tamperedPlan.steps[1].prompt = "Tampered prompt in plan.json"
    try encoder.encode(tamperedPlan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    var matchingTamperedProp = prop2
    matchingTamperedProp.prompt = tamperedPlan.steps[1].prompt
    try HandoffProposalInbox.write(matchingTamperedProp, directory: inbox)
    let outcome2 = await model.launchHandoffProposalOutcome(
        det2, projectID: project.id, agent: .appClaude, roleID: nil,
        title: step2.title, prompt: tamperedPlan.steps[1].prompt, useWorktree: false,
        openAfterLaunch: false, markWebVisible: false, isAutoAdvance: true
    )
    if case .rejected = outcome2 {} else { Issue.record("Expected .rejected for tampered plan.json") }
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .planModified)

    // Restore valid plan + proposal + re-approve.
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    try HandoffProposalInbox.write(prop2, directory: inbox)
    #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, openChat: false, currentChatID: step1Chat.id) == nil)

    // 3. Manual Launch cancels active countdown without double-launching.
    let cfg = HandoffPlanAutoAdvance.LaunchConfig(
        planID: plan.id, currentStepID: step1.id, nextStepID: step2.id, proposalID: det2,
        targetProjectID: project.id, agent: .appClaude, roleID: nil, effectiveRoleID: AgentRoleID.developer, openChat: false
    )
    model.handoffPlanCountdownDuration = 10
    model.startHandoffPlanCountdown(plan: plan, currentStep: step1, nextStep: step2, proposal: prop2, config: cfg)
    #expect(model.handoffPlanCountdowns[plan.id] != nil)
    // Manual launch enters gate (cancels countdown immediately even though no agent client is connected in test).
    _ = await model.launchHandoffProposalOutcome(
        det2, projectID: project.id, agent: .appClaude, roleID: nil,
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

    let model = DeskModel(
        store: AppStore(file: dir.appendingPathComponent("meta.sqlite")),
        pluginDirectory: dir.appendingPathComponent("plugins"),
        summaryResources: nil,
        jobStore: JobStore(file: dir.appendingPathComponent("jobs.json"))
    )
    model.handoffPlansDirectory = plansDir
    model.handoffProposalDirectory = inboxDir
    model.state.projects = [pA, pB]
    model.state.chats = [creator]
    model.refreshHandoffPlans()

    // Enable auto-advance first.
    #expect(model.enableHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, openChat: false, currentChatID: creator.id) == nil)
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
    #expect(model.reapproveAndResumeHandoffPlanAutoAdvance(planID: plan.id, agent: .appClaude, openChat: false, currentChatID: creator.id) == nil)
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == nil)

    #expect(model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step3.id, skipped: true) == true)
    #expect(model.handoffPlanControl(for: plan.id).skippedStepIDs.contains(step3.id))
    #expect(model.handoffPlanControl(for: plan.id).pausedReason == .planModified)

    // Unskipping restores step 3 to pending.
    #expect(model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step3.id, skipped: false) == true)
    #expect(!model.handoffPlanControl(for: plan.id).skippedStepIDs.contains(step3.id))
}
