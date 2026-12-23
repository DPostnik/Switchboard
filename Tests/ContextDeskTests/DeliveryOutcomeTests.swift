import Foundation
import Testing
@testable import ContextCore
@testable import ContextDesk

/// What the engine answers to a send, and what the caller must learn from it.
enum SubmitCase: CaseIterable, Sendable {
    case turn, rejection, notSent, uncertain, unavailable, noTurnID

    var reply: AgentResult<String?>? {
        switch self {
        case .turn: nil
        case .rejection: .rejected(.invalidInput)
        case .notSent: .failed(.init(delivery: .notSent))
        case .uncertain: .failed(.init(delivery: .uncertain))
        case .unavailable: .unavailable
        case .noTurnID: .success(nil)
        }
    }
    var outcome: DeliveryOutcome {
        switch self {
        case .turn: .accepted
        case .rejection, .notSent: .rejected
        case .uncertain, .unavailable, .noTurnID: .unknown
        }
    }
}

@MainActor private struct DeliveryFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("delivery-\(UUID().uuidString)", isDirectory: true)
    let connection = AgentIntegrationFactory.antigravityProfile.connection
    let agent: PlanModelTestAgent
    let model: DeskModel
    let project: Project
    let chat: Chat

    init(_ submit: SubmitCase) async throws {
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        agent = PlanModelTestAgent(connection: connection, models: [
            AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium", "high"])])
        await agent.setSubmitReply(submit.reply)
        let home = root.appendingPathComponent("antigravity")
        var project = Project(path: root.appendingPathComponent("Repo").path)
        project.chatRoleID = AgentRoleID.developer
        try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
        self.project = project
        chat = Chat(session: .init(connection: connection, nativeID: "existing"), projectID: project.id, title: "Existing", model: "gemini-4-neon")
        model = DeskModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.handoffPlansDirectory = root.appendingPathComponent("plans", isDirectory: true)
        model.handoffProposalDirectory = root.appendingPathComponent("inbox", isDirectory: true)
        for folder in [model.handoffPlansDirectory, model.handoffProposalDirectory] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        model.state.projects = [project]
        model.state.chats = [chat]
        await model.connect(connection)
    }

    func deliver() async -> DeliveryOutcome {
        await model.deliver(text: "Hello", project: project, threadID: chat.id, localID: "local-user:" + UUID().uuidString,
                            selectedModel: chat.model, selectedEffort: "medium")
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test(arguments: SubmitCase.allCases) @MainActor func ordinaryDeliveryReportsWhatIsKnown(_ submit: SubmitCase) async throws {
    let fixture = try await DeliveryFixture(submit)
    defer { fixture.remove() }
    #expect(await fixture.deliver() == submit.outcome)
    #expect(await fixture.agent.submitted.count == 1)
    #expect((fixture.model.error == nil) == (submit == .turn || submit == .noTurnID))
}

@Test @MainActor func deliveryThatStopsBeforeTheEngineIsRejected() async throws {
    let fixture = try await DeliveryFixture(.turn)
    defer { fixture.remove() }
    fixture.model.state.chats[0].worktree = ChatWorktree(path: fixture.root.appendingPathComponent("missing").path, branch: nil)
    #expect(await fixture.deliver() == .rejected)
    #expect(await fixture.agent.submitted.isEmpty)
}

@Test @MainActor func deliveryDuringTheQuitIsQueued() async throws {
    let fixture = try await DeliveryFixture(.uncertain)
    defer { fixture.remove() }
    fixture.model.shuttingDown = true
    #expect(await fixture.deliver() == .queued)
    #expect(fixture.model.queuedMessages.map(\.text) == ["Hello"])
}

@Test(arguments: SubmitCase.allCases) @MainActor func remoteDeliveryConfirmsOnlyAcceptedMessages(_ submit: SubmitCase) async throws {
    let fixture = try await DeliveryFixture(submit)
    defer { fixture.remove() }
    let command = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: fixture.project.id.uuidString,
                                chat: fixture.chat.id, kind: "send", text: "Hello")
    #expect(try await fixture.model.executeRemote(command) == (submit == .turn ? "submitted" : "uncertain"))
    #expect(await fixture.agent.submitted.count == 1)
}

@Test(arguments: SubmitCase.allCases, [false, true]) @MainActor
func handoffLaunchesOnlyWithAnAcceptedMessage(_ submit: SubmitCase, web: Bool) async throws {
    let fixture = try await DeliveryFixture(submit)
    defer { fixture.remove() }
    let proposal = HandoffProposal(sourceChatID: fixture.chat.id, targetProjectID: fixture.project.id, targetProjectName: fixture.project.name,
                                   title: "Next", prompt: "Do it", useWorktree: false)
    try HandoffProposalInbox.write(proposal, directory: fixture.model.handoffProposalDirectory)
    let launch = await fixture.model.launchHandoffProposalOutcome(
        proposal.id, projectID: fixture.project.id, agent: fixture.connection, model: "gemini-4-neon", effort: "medium",
        title: proposal.title, prompt: proposal.prompt, useWorktree: false, openAfterLaunch: false, markWebVisible: web)
    switch launch {
    case .launched: #expect(submit == .turn)
    case .uncertain: #expect(submit != .turn)
    case .rejected: Issue.record("The chat exists, so its launch cannot be rejected")
    }
    #expect(await fixture.agent.submitted.count == 1)
}

@Test(arguments: SubmitCase.allCases) @MainActor func scheduledDeliveryReportsWhatIsKnown(_ submit: SubmitCase) async throws {
    let fixture = try await DeliveryFixture(submit)
    defer { fixture.remove() }
    let model = fixture.model
    var job = ManagedJob()
    job.name = "Routine"; job.prompt = "Run"; job.engine = .antigravity; job.projectID = fixture.project.id; job.model = "gemini-4-neon"
    job.enabled = true
    model.schedulerReady = true
    #expect(await model.saveJob(job))
    let (claimed, run) = try #require(try await model.jobStore.claim(job.id, manual: true, accountID: "account"))
    let access = claimed.role(project: fixture.project, catalog: model.roleCatalog).profile(for: fixture.project, sharedRoots: model.sharedRoots)
    model.jobLedger = try await model.jobStore.bindExecution(run.id, model: claimed.model, permissions: access, accountID: "account")
    let now = Date()
    model.scheduledQuota.cached[fixture.connection] = .init(accountID: "account",
        limits: .init(buckets: [], ordinaryUsageAllowed: nil, fetchedAt: now),
        context: model.agentState(fixture.connection).descriptor?.context, fetchedAt: now)

    #expect(await model.deliverScheduled(claimed, run: run, project: fixture.project, agent: fixture.connection) == submit.outcome)
    #expect(await fixture.agent.submitted.count == 1)
    #expect(model.jobLedger.runs.first?.status == (submit == .turn ? .running : .uncertain))

    // A run that no longer holds its slot sends nothing.
    await model.finishJob(run.id, status: .interrupted)
    #expect(await model.deliverScheduled(claimed, run: run, project: fixture.project, agent: fixture.connection) == .rejected)
    #expect(await fixture.agent.submitted.count == 1)
}
