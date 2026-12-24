import AgentContract
import Foundation
import Testing
@testable import ContextCore
@testable import ContextDesk

@MainActor private struct CoordinatorFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("coordinator-\(UUID().uuidString)")
    let connection = AgentIntegrationFactory.antigravityProfile.connection
    let agent: PlanModelTestAgent
    let model: DeskModel
    let project: Project
    var coordinator: OverviewCoordinator { model.coordinator }

    init() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Shop"), withIntermediateDirectories: true)
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        agent = PlanModelTestAgent(connection: connection, models: [
            AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium", "high"])])
        let home = root.appendingPathComponent("antigravity")
        project = Project(path: root.appendingPathComponent("Shop").path)
        model = DeskModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.state.projects = [project]
        model.state.browserEnabled = false
        await model.connect(connection)
        model.showMode(.overview)
    }
    func say(_ text: String) async { coordinator.composer.text = text; await coordinator.send() }
    func endTurn() throws {
        let chat = try #require(coordinator.chat), turn = try #require(model.runs[chat.id]?.turnID)
        model.finishActiveTurn(threadID: chat.id, turnID: turn, status: .completed, hasError: false)
    }
    func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 { if await condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return await condition()
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func theFirstMessageCreatesOneHiddenCoordinatorChat() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    #expect(coordinator.chat == nil && !coordinator.canSend)
    await fixture.say("Fix the login")
    let chat = try #require(coordinator.chat)
    #expect(chat.projectID == fixture.project.id && chat.keepActive == true)
    #expect(coordinator.composer.text.isEmpty && !coordinator.starting && model.error == nil)
    // The page the user looks at stays; the chat is in no list and never waits for the user.
    #expect(model.mode == .overview && model.showingAttention && model.chatID != chat.id)
    #expect(model.state.sidebarHides(chat))
    #expect(!model.overviewChats.contains { $0.id == chat.id } && !model.attentionChats.contains { $0.chat.id == chat.id })
    // The agent gets its part with the message; the conversation shows only the user's words, once.
    let sent = try #require(await fixture.agent.submitted.first)
    #expect(sent.prompt.hasPrefix("Fix the login\n\n[Switchboard:") && sent.prompt.contains("prepare_handoff"))
    #expect(!sent.prompt.contains("Shop"))
    #expect(coordinator.transcript.items.filter { $0.kind == "user" }.map(\.text) == ["Fix the login"])

    try fixture.endTurn()
    model.attentionState.overviewProjectID = fixture.project.id
    await fixture.say("And the cart")
    #expect(await fixture.agent.submitted.last?.prompt.contains("Shop") == true)
    #expect(model.state.chats.filter(\.isCoordinator).count == 1)
}

@Test @MainActor func aMessageToABusyCoordinatorWaitsForItsTurn() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.say("One")
    model.attentionState.overviewProjectID = fixture.project.id
    await fixture.say("Two")
    #expect(model.queuedMessages.map(\.text) == ["Two"])
    #expect(await fixture.agent.submitted.count == 1)
    // It keeps the page it was written on.
    model.attentionState.overviewProjectID = nil
    try fixture.endTurn()
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 2 })
    #expect(await fixture.agent.submitted.last?.prompt.contains("Shop") == true)
    #expect(model.queuedMessages.isEmpty)
}

@Test @MainActor func aRefusedMessageReturnsToTheField() async throws {
    let fixture = try await CoordinatorFixture(), coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.agent.setSubmitReply(SubmitCase.rejection.reply)
    await fixture.say("Fix the login")
    #expect(coordinator.composer.text == "Fix the login" && fixture.model.error != nil)
    #expect(coordinator.transcript.items.allSatisfy { $0.kind != "user" })
    await fixture.agent.setSubmitReply(nil)
    await coordinator.send()
    #expect(coordinator.composer.text.isEmpty && fixture.model.state.chats.filter(\.isCoordinator).count == 1)
}

@Test @MainActor func startingOverArchivesTheConversation() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    let old = try #require(coordinator.chat)
    #expect(!coordinator.canStartOver)
    try fixture.endTurn()
    #expect(coordinator.canStartOver)
    await coordinator.startOver()
    #expect(coordinator.chat == nil && coordinator.transcript.items.isEmpty)
    #expect(model.chat(old.id)?.archived == true)
    await fixture.say("Two")
    #expect(coordinator.chat != nil && coordinator.chat?.id != old.id)
    #expect(coordinator.transcript.items.filter { $0.kind == "user" }.map(\.text) == ["Two"])
}

@Test func theCoordinatorNoteIsNotShown() {
    for note in [CoordinatorNote.russian(project: "Shop"), CoordinatorNote.english(project: nil)] {
        #expect(TranscriptItem(id: "1", kind: "user", text: CoordinatorNote.applying(note, to: "Fix [it]")).text == "Fix [it]")
        let both = CoordinatorNote.applying(note, to: ChatJobNote.applying(ChatJobNote.englishClosed(done: true), to: "Fix it"))
        #expect(TranscriptItem(id: "1", kind: "user", text: both).text == "Fix it")
    }
    #expect(TranscriptItem(id: "1", kind: "assistant", text: CoordinatorNote.applying(CoordinatorNote.english(project: nil), to: "Quote")).text != "Quote")
}
