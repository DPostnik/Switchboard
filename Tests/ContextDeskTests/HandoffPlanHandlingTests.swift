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
