import Combine
import Foundation
import Observation
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI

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
    let model: WorkspaceModel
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
        model = WorkspaceModel(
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

    func deliver(_ origin: String = "local-user:") async -> DeliveryOutcome {
        await model.deliver(text: "Hello", project: project, threadID: chat.id, localID: origin + UUID().uuidString,
                            selectedModel: chat.model, selectedEffort: "medium")
    }
    /// A scheduled run that is ready to be sent.
    func claimRun() async throws -> (ManagedJob, JobRun) {
        var job = ManagedJob()
        job.name = "Routine"; job.prompt = "Run"; job.engine = .antigravity; job.projectID = project.id; job.model = "gemini-4-neon"
        job.enabled = true
        model.schedulerReady = true
        #expect(await model.saveJob(job))
        let (claimed, run) = try #require(try await model.jobStore.claim(job.id, manual: true, accountID: "account"))
        let access = claimed.role(project: project, catalog: model.roleCatalog).profile(for: project, sharedRoots: model.sharedRoots)
        model.jobLedger = try await model.jobStore.bindExecution(run.id, model: claimed.model, permissions: access, accountID: "account")
        let now = Date()
        model.scheduledQuota.cached[connection] = .init(accountID: "account",
            limits: .init(buckets: [], ordinaryUsageAllowed: nil, fetchedAt: now),
            context: model.agentState(connection).descriptor?.context, fetchedAt: now)
        return (claimed, run)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test(.tags(.critical), arguments: SubmitCase.allCases) @MainActor func ordinaryDeliveryReportsWhatIsKnown(_ submit: SubmitCase) async throws {
    let fixture = try await DeliveryFixture(submit)
    defer { fixture.remove() }
    #expect(await fixture.deliver() == submit.outcome)
    #expect(await fixture.agent.submitted.count == 1)
    #expect((fixture.model.error == nil) == (submit == .turn || submit == .noTurnID))
}

@Test(.tags(.critical)) @MainActor func deliveryThatStopsBeforeTheEngineIsRejected() async throws {
    let fixture = try await DeliveryFixture(.turn)
    defer { fixture.remove() }
    fixture.model.state.chats[0].worktree = ChatWorktree(path: fixture.root.appendingPathComponent("missing").path, branch: nil)
    #expect(await fixture.deliver() == .rejected)
    #expect(await fixture.agent.submitted.isEmpty)
}

@Test(.tags(.critical)) @MainActor func deliveryDuringTheQuitIsQueued() async throws {
    let fixture = try await DeliveryFixture(.uncertain)
    defer { fixture.remove() }
    fixture.model.shuttingDown = true
    #expect(await fixture.deliver() == .queued)
    #expect(fixture.model.queuedMessages.map(\.text) == ["Hello"])
}

/// The card's record tells the user what happened; a queued copy would run the action again.
@Test(arguments: [SubmitCase.rejection, .notSent, .uncertain, .unavailable]) @MainActor
func anOverviewActionIsNeverQueuedByTheQuit(_ submit: SubmitCase) async throws {
    let fixture = try await DeliveryFixture(submit)
    defer { fixture.remove() }
    fixture.model.shuttingDown = true
    #expect(await fixture.deliver("local-user:overview:") == submit.outcome)
    #expect(fixture.model.queuedMessages.isEmpty)
}

@Test(arguments: [("local-user:", DeliveryOutcome.queued), ("local-user:overview:", .rejected)]) @MainActor
func aRejectionByTheEnginesOwnTurnQueuesOnlyOrdinaryMessages(_ origin: String, _ expected: DeliveryOutcome) async throws {
    let fixture = try await DeliveryFixture(.rejection), model = fixture.model, id = fixture.chat.id
    defer { fixture.remove() }
    // The engine starts a turn of its own while the send is on its way.
    let engine = model.$runs.first { $0[id]?.sending == true }.sink { _ in Task { @MainActor in model.runs[id]?.turnID = "engine" } }
    defer { engine.cancel() }
    #expect(await fixture.deliver(origin) == expected)
    #expect(model.runs[id]?.turnID == "engine" && model.runs[id]?.running == true)
    #expect(model.queuedMessages.count == (expected == .queued ? 1 : 0))
    #expect(await fixture.agent.submitted.count == 1)
}

@Test(.tags(.critical), arguments: SubmitCase.allCases) @MainActor func remoteDeliveryConfirmsOnlyAcceptedMessages(_ submit: SubmitCase) async throws {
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

@Test(.tags(.critical), arguments: SubmitCase.allCases) @MainActor func scheduledDeliveryReportsWhatIsKnown(_ submit: SubmitCase) async throws {
    let fixture = try await DeliveryFixture(submit)
    defer { fixture.remove() }
    let model = fixture.model
    let (claimed, run) = try await fixture.claimRun()

    #expect(await model.deliverScheduled(claimed, run: run, project: fixture.project, agent: fixture.connection) == submit.outcome)
    #expect(await fixture.agent.submitted.count == 1)
    #expect(model.jobLedger.runs.first?.status == (submit == .turn ? .running : .uncertain))

    // A run that no longer holds its slot sends nothing.
    await model.finishJob(run.id, status: .interrupted)
    #expect(await model.deliverScheduled(claimed, run: run, project: fixture.project, agent: fixture.connection) == .rejected)
    #expect(await fixture.agent.submitted.count == 1)
}

/// The job ledger gets the run's thread before the send and its turn after it.
@MainActor private func stopSchedulerWhenTheTurnIsAttached(_ model: WorkspaceModel) {
    withObservationTracking { _ = model.jobLedger } onChange: {
        MainActor.assumeIsolated {
            if model.jobLedger.runs.first?.threadID == nil { stopSchedulerWhenTheTurnIsAttached(model) } else { model.schedulerStopping = true }
        }
    }
}

@Test(.tags(.critical)) @MainActor func anAcceptedRunWhoseNextStepFailsIsUnknown() async throws {
    let fixture = try await DeliveryFixture(.turn), model = fixture.model
    defer { fixture.remove() }
    let (claimed, run) = try await fixture.claimRun()
    // The scheduler stops right after the engine took the message, and this agent cannot interrupt a turn.
    stopSchedulerWhenTheTurnIsAttached(model)
    #expect(await model.deliverScheduled(claimed, run: run, project: fixture.project, agent: fixture.connection) == .unknown)
    #expect(await fixture.agent.submitted.count == 1)
    #expect(model.jobLedger.runs.first?.status == .uncertain)
}

// MARK: Answers from the Overview page

private extension DeliveryFixture {
    var id: String { chat.id }
    var waits: Bool { model.attentionChats.contains { $0.chat.id == id && $0.waiting == .reply } }
    var sent: [String] { get async { await agent.submitted.map(\.prompt) } }
    /// The chat asks; returns the version of the chat the question belongs to.
    func ask(_ options: [String] = ["Start with the long chats", "Measure first"]) -> Date {
        model.state.chats[0].turnCheck = TurnCheck(checkedUpdatedAt: model.state.chats[0].updated, waits: true, summary: "Choose the order.",
                                                   question: .init(text: "Start with the long chats?", context: "They stutter.", options: options))
        return model.state.chats[0].updated
    }
}

@Test(.tags(.critical)) @MainActor func anAnswerSendsExactlyTheTextOfItsButtonOnce() async throws {
    let fixture = try await DeliveryFixture(.turn), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let asked = fixture.ask()
    #expect(fixture.waits)
    // Only a listed option, and only for the version of the chat the user saw.
    #expect(await model.answerQuestion(fixture.id, option: "Delete everything", checkedAt: asked) == .rejected)
    #expect(await model.answerQuestion(fixture.id, option: "Measure first", checkedAt: asked.addingTimeInterval(-1)) == .rejected)
    #expect(await fixture.sent.isEmpty && fixture.waits)

    async let first = model.answerQuestion(fixture.id, option: "Measure first", checkedAt: asked)
    async let second = model.answerQuestion(fixture.id, option: "Measure first", checkedAt: asked)
    #expect(Set(await [first, second].map(String.init(describing:))) == ["accepted", "rejected"])
    let sent = await fixture.sent
    #expect(sent.count == 1 && sent[0] == "Measure first")
    #expect(!fixture.waits)
}

@Test(arguments: [SubmitCase.uncertain, .unavailable, .noTurnID]) @MainActor
func anAnswerWithAnUnclearOutcomeIsNeverRepeated(_ submit: SubmitCase) async throws {
    let fixture = try await DeliveryFixture(submit), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let asked = fixture.ask()
    #expect(await model.answerQuestion(fixture.id, option: "Measure first", checkedAt: asked) == .unknown)
    let check = try #require(model.chat(fixture.id)?.currentTurnCheck)
    #expect(check.waits && check.reply == "Measure first")
    // After a relaunch nothing runs, and the page still knows about the answer.
    model.runs = [:]
    #expect(fixture.waits)
    #expect(await model.answerQuestion(fixture.id, option: "Measure first", checkedAt: check.checkedUpdatedAt) == .rejected)
    #expect(await model.answerQuestion(fixture.id, option: "Start with the long chats", checkedAt: check.checkedUpdatedAt) == .rejected)
    #expect(await fixture.sent.count == 1)
    model.clearChatWaiting(fixture.id)
    #expect(!fixture.waits)
}

@Test @MainActor func anAnswerThatWasNotSentCanBeGivenAgain() async throws {
    let fixture = try await DeliveryFixture(.notSent), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let asked = fixture.ask()
    #expect(await model.answerQuestion(fixture.id, option: "Measure first", checkedAt: asked) == .rejected)
    #expect(fixture.waits && model.chat(fixture.id)?.currentTurnCheck?.reply == nil && model.overviewRecentDone().isEmpty)
    await fixture.agent.setSubmitReply(nil)
    #expect(await model.answerQuestion(fixture.id, option: "Measure first", checkedAt: asked) == .accepted)
    #expect(model.overviewRecentDone().map(\.title) == [L10n.text("Ответ «Measure first»", "Answered “Measure first”")])
}

@Test(.tags(.critical)) @MainActor func anAnswerButtonCannotTouchAPermissionRequestOrAChangedChat() async throws {
    let fixture = try await DeliveryFixture(.turn), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    var asked = fixture.ask(["Yes"])
    model.pending = [PendingAction(interaction: AgentInteraction(id: UUID(), session: try #require(fixture.chat.nativeSession), turn: "t",
                                                                 kind: .approval(canAllow: true), reason: nil, details: "rm"), threadID: fixture.id)]
    #expect(model.chatState(try #require(model.chat(fixture.id)), model.chatStateContext()) == .waiting(.approval))
    #expect(await model.answerQuestion(fixture.id, option: "Yes", checkedAt: asked) == .rejected)
    #expect(model.pending.count == 1)
    model.pending = []
    // A new message or turn dates the chat anew.
    model.state.chats[0].updated = Date().addingTimeInterval(5)
    #expect(await model.answerQuestion(fixture.id, option: "Yes", checkedAt: asked) == .rejected)
    asked = fixture.ask(["Yes"])
    model.runs[fixture.id, default: ChatRunState()].running = true
    #expect(await model.answerQuestion(fixture.id, option: "Yes", checkedAt: asked) == .rejected)
    #expect(await fixture.sent.isEmpty)
}

@Test @MainActor func aQuestionMarkedNotRelevantStaysAwayUntilTheNextReply() async throws {
    let fixture = try await DeliveryFixture(.turn), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = fixture.ask()
    let before = model.state.chats[0].updated
    model.clearChatWaiting(fixture.id)
    #expect(!fixture.waits && model.needsYouCount == 0 && model.state.chats[0].updated == before && !model.state.chats[0].isArchived)
    // Neither the timer nor a relaunch asks again about the same reply.
    #expect(!model.needsTurnCheck(fixture.id))
    model.resumeTurnChecks()
    #expect(model.turnCheckTimers.isEmpty)
    model.state.chats[0].updated = before.addingTimeInterval(60)
    _ = fixture.ask()
    #expect(fixture.waits)
}

@Test @MainActor func aReplyResolvesAQuestionAndOpeningTheChatDoesNot() async throws {
    let fixture = try await DeliveryFixture(.turn), model = fixture.model
    defer { fixture.remove() }
    _ = fixture.ask()
    model.state.chats[0].unreadCompletionID = "turn:1"
    await model.openChat(model.state.chats[0])
    model.markResponseRead(threadID: fixture.id, completionID: "turn:1")
    #expect(model.chatID == fixture.id && fixture.waits)

    model.state.chats[0].resolvedQuestion = "Resolved before"
    let reply = RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: fixture.project.id.uuidString,
                              chat: fixture.id, kind: "send", text: "Done, it works")
    #expect(try await model.executeRemote(reply) == "submitted")
    #expect(!fixture.waits && model.chat(fixture.id)?.resolvedQuestion == nil)
    // Also once the turn has ended, before the next check.
    model.runs = [:]
    #expect(!fixture.waits && model.chat(fixture.id)?.currentTurnCheck == nil)
}

@Test @MainActor func aQuestionOfAnOlderBuildIsCheckedOnceMore() async throws {
    let fixture = try await DeliveryFixture(.turn), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    var calls = 0
    model.turnTriageOverride = { _ in calls += 1; return .init(decision: .waiting, summary: "Choose.", question: .init(text: "Which one?")) }
    model.turnCheckDelay = .seconds(30)
    model.state.chats[0].updated = Date().addingTimeInterval(-5 * 24 * 3600)
    model.state.chats[0].turnCheck = TurnCheck(checkedUpdatedAt: model.state.chats[0].updated, waits: true, summary: "Old", version: nil)
    model.resumeTurnChecks()
    #expect(model.turnCheckTimers.count == 1 && model.needsTurnCheck(fixture.id) && fixture.waits)
    model.stopTurnChecks()
    #expect(await model.checkTurn(fixture.id)?.question?.text == "Which one?")
    _ = await model.checkTurn(fixture.id)
    model.resumeTurnChecks()
    #expect(calls == 1 && model.turnCheckTimers.isEmpty && !model.needsTurnCheck(fixture.id))
}
