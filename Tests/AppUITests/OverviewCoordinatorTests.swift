import AgentContract
import AppKit
import Foundation
import QuartzCore
import SwiftUI
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI
@testable import AppTranscript

/// A cross-review of the chat that nobody has started. Its folders are below `root`, except the exchange folder that `stop()` removes.
@MainActor func testCrossReview(chatID: String, root: URL, reviewerModelLocked: Bool = false) throws -> CrossReview {
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let skill = root.appendingPathComponent("Skills/cross-review")
    if !FileManager.default.fileExists(atPath: skill.path) {
        try FileManager.default.createDirectory(at: skill.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: repository.appendingPathComponent(".agents/skills/cross-review"), to: skill)
    }
    return try CrossReview(try #require(PlanReview.Invocation("/cross-review --rounds=1 Check it")),
                           reviewer: try #require(AgentIntegrationFactory.planReview.defaultReviewer(for: .appClaude)),
                           resources: root, reviewerModelLocked: reviewerModelLocked, chatID: chatID,
                           artifactsRoot: root.appendingPathComponent("reviews"))
}

@MainActor private struct CoordinatorFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("coordinator-\(UUID().uuidString)")
    let connection = AgentIntegrationFactory.antigravityProfile.connection
    let agent: PlanModelTestAgent
    /// The other installed provider.
    let claude = PlanModelTestAgent(connection: .appClaude, models: [])
    let model: WorkspaceModel
    let project: Project
    var coordinator: OverviewCoordinator { model.coordinator }

    init(claudeReady: Bool = true, profile: AgentProfile = AgentIntegrationFactory.antigravityProfile, withClaude: Bool = true) async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Shop"), withIntermediateDirectories: true)
        var profile = profile
        profile.installation = nil
        agent = PlanModelTestAgent(connection: connection, models: [
            AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium", "high"]),
            AgentModelInfo(id: "gemini-4-flash", displayName: "Gemini 4 Flash", defaultEffort: "low", efforts: ["low", "medium"])])
        let home = root.appendingPathComponent("antigravity")
        project = Project(path: root.appendingPathComponent("Shop").path)
        model = WorkspaceModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)]
                + (withClaude ? [AgentRegistration(profile: AgentIntegrationFactory.claudeProfile, integration: claude, home: home, generationHome: home, generationExecutable: nil)] : []),
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.state.projects = [project]
        model.state.browserEnabled = false
        model.state.defaultConnection = connection
        await model.connect(connection)
        if claudeReady, withClaude { await model.connect(.appClaude) }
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
    // Without an open project page no per-turn note is appended; the conversation shows the user's words, once.
    let sent = try #require(await fixture.agent.submitted.first)
    #expect(sent.prompt == "Fix the login")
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

@Test @MainActor func theCoordinatorOpensOnlyInItsPanel() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    try fixture.endTurn()
    let chat = try #require(coordinator.chat)
    func opens(on tab: OverviewTab, keeping project: UUID?, _ open: () async -> Void) async {
        coordinator.isExpanded = false
        let openings = coordinator.openings
        await open()
        #expect(await fixture.eventually { coordinator.isExpanded })
        #expect(model.mode == .overview && model.showingAttention && model.chatID != chat.id && coordinator.openings == openings + 1)
        #expect(model.attentionState.overviewTab == tab && model.attentionState.overviewProjectID == project)
    }
    model.openAttention(tab: .category(.questions))
    await opens(on: .category(.questions), keeping: nil) { await model.openChat(chat) }
    model.attentionState.overviewProjectID = fixture.project.id
    await opens(on: .category(.questions), keeping: fixture.project.id) { await model.focusAction(threadID: chat.id) }
    model.showMode(.chats)
    await opens(on: .home, keeping: nil) { model.openChatLink(chat.id) }

    // Even a pinned one is in no list that opens chats.
    let index = try #require(model.chatIndex(chat.id))
    model.state.chats[index].pinned = true
    #expect(model.state.sidebarHides(model.state.chats[index]) && model.state.visiblePinnedChats.isEmpty && model.state.recentChats().isEmpty)
    #expect(model.state.sidebarChatRows(SidebarListing(expanded: [fixture.project.id]), includeCollapsed: true).isEmpty)
    let ranking = PaletteRanking()
    ranking.update(model.state, query: "", chatLimit: 8, projectLimit: 6)
    #expect(ranking.chatIDs.isEmpty && ranking.projectIDs == [fixture.project.id])

    // An archived conversation opens in the archive; a restored one goes back to the panel.
    model.state.chats[index].pinned = nil
    await coordinator.startOver()
    await model.openChat(try #require(model.chat(chat.id)))
    #expect(model.chatID == chat.id && model.showingArchive)
    #expect(await model.setChatArchived(chat.id, archived: false))
    #expect(model.chatID == nil && coordinator.chat?.id == chat.id)
}

@Test @MainActor func theDraftSurvivesARestart() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    let file = fixture.root.appendingPathComponent("meta.sqlite")
    // Typing reaches the state after a pause.
    coordinator.composer.editorChanged("Fix the log")
    #expect(model.state.coordinatorDraft == nil)
    #expect(await fixture.eventually { model.state.coordinatorDraft == "Fix the log" })
    // Quitting does not wait for the pause.
    coordinator.composer.editorChanged("Fix the login")
    await model.shutdown(); await model.flushPersist()
    #expect(try await AppStore(file: file).load().coordinatorDraft == "Fix the login")

    let next = WorkspaceModel(agents: [], store: AppStore(file: file), capabilityLedger: CapabilityLedger(file: fixture.root.appendingPathComponent("next-ledger.sqlite")),
                         summaryResources: nil, summaryHome: fixture.root.appendingPathComponent("claude"),
                         jobStore: JobStore(file: fixture.root.appendingPathComponent("next-jobs.json")))
    await next.boot()
    #expect(next.coordinator.composer.text == "Fix the login")
    await next.awaitBootReadiness(); await next.launchConnectTask?.value
    await next.shutdown()
    #expect(try JSONDecoder().decode(SavedState.self, from: Data(#"{"projects":[],"chats":[],"model":"m"}"#.utf8)).coordinatorDraft == nil)
}

@Test @MainActor func aSentDraftIsForgottenAndARefusedOneIsKept() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    fixture.coordinator.composer.text = "Fix the login"
    fixture.coordinator.flushDraft()
    #expect(model.state.coordinatorDraft == "Fix the login")
    await fixture.agent.setSubmitReply(SubmitCase.rejection.reply)
    await fixture.coordinator.send()
    #expect(model.state.coordinatorDraft == "Fix the login")
    await fixture.agent.setSubmitReply(nil)
    await fixture.coordinator.send()
    #expect(model.state.coordinatorDraft == nil)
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

extension CoordinatorFixture {
    func startFromWeb(_ text: String, replacing chat: String? = nil) throws -> RemoteCommand {
        let control = RemoteControl(action: RemoteControl.startCoordinator, input: text, chat: chat)
        return RemoteCommand(owner: "owner", device: UUID().uuidString, project: project.id.uuidString,
                             chat: RemoteControl.coordinatorChatPrefix + RemoteControl.newCoordinatorChat, kind: RemoteCommand.controlKind,
                             text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    func isRefused(_ command: RemoteCommand) async -> Bool {
        do { _ = try await model.executeRemote(command); return false }
        catch RemoteFailure.invalidCommand { return true } catch { return false }
    }
    var coordinators: [Chat] { model.state.chats.filter(\.isCoordinator) }
}

@Test(.tags(.critical)) @MainActor func theWebStartsTheFirstCoordinatorConversationOnce() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    let shared: Set<String> = [fixture.project.id.uuidString]
    let command = try fixture.startFromWeb("Fix the login")
    #expect(await model.remoteSnapshot(projects: shared, useCache: false).projects.first?.canStartCoordinator == true)
    #expect(await fixture.isRefused(try fixture.startFromWeb(" \n")) && fixture.coordinators.isEmpty)

    #expect(try await model.executeRemote(command) == "submitted")
    let chat = try #require(coordinator.chat)
    #expect(chat.id == "web:" + command.id && chat.keepActive == true && chat.webSince != nil && chat.isStrictReader)
    #expect(await fixture.agent.submitted.map(\.prompt) == ["Fix the login"])
    #expect(coordinator.activeTurn?.trigger == .user && !coordinator.starting)
    #expect(coordinator.transcript.items.filter { $0.kind == "user" }.map(\.text) == ["Fix the login"])
    let published = await model.remoteSnapshot(projects: shared, useCache: false).chats.first { $0.id == chat.id }
    #expect(published?.coordinator == true)

    // The same command again, and a second tap that also saw no coordinator.
    try fixture.endTurn()
    #expect(await fixture.isRefused(command))
    #expect(await fixture.isRefused(try fixture.startFromWeb("Fix the login")))
    #expect(fixture.coordinators.map(\.id) == [chat.id] && !model.isArchived(chat.id))
    #expect(await fixture.agent.submitted.count == 1)
}

@Test(.tags(.critical)) @MainActor func theWebReplacesTheCoordinatorConversationItSaw() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    let old = try #require(coordinator.chat)
    // It still works on its turn.
    #expect(await fixture.isRefused(try fixture.startFromWeb("Two", replacing: old.id)))
    try fixture.endTurn()
    #expect(await fixture.isRefused(try fixture.startFromWeb("Two")))
    #expect(coordinator.chat?.id == old.id && fixture.coordinators.count == 1)

    let command = try fixture.startFromWeb("Two", replacing: old.id)
    #expect(try await model.executeRemote(command) == "submitted")
    #expect(model.isArchived(old.id) && coordinator.chat?.id == "web:" + command.id)
    #expect(coordinator.transcript.items.filter { $0.kind == "user" }.map(\.text) == ["Two"])
    // The first message carries the state of the app, once.
    let sent = try #require(await fixture.agent.submitted.last)
    #expect(sent.prompt.contains("Two") && sent.prompt != "Two" && !coordinator.needsFreshStateContext)

    try fixture.endTurn()
    #expect(await fixture.isRefused(try fixture.startFromWeb("Two", replacing: old.id)))
    #expect(fixture.coordinators.count == 2 && coordinator.chat?.id == "web:" + command.id)
}

@Test @MainActor func aWebStartThatCannotFinishKeepsTheConversation() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    try fixture.endTurn()
    let old = try #require(coordinator.chat)
    let command = try fixture.startFromWeb("Two", replacing: old.id)
    model.activity.replaceBackgroundWaits([old.id: 1])
    #expect(await fixture.isRefused(command))
    model.activity.replaceBackgroundWaits([:])
    await fixture.agent.setArchive { _ in .unavailable }
    #expect(await fixture.isRefused(command))
    #expect(coordinator.chat?.id == old.id && !coordinator.starting && !coordinator.needsFreshStateContext && fixture.coordinators.count == 1)
    #expect(coordinator.transcript.items.contains { $0.text == "One" })
    #expect(await fixture.agent.submitted.count == 1)
}

@Test @MainActor func aConversationWithOpenWorkIsNotStartedOver() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    try fixture.endTurn()
    let chat = try #require(coordinator.chat), index = try #require(model.chatIndex(chat.id))
    func isHeld(_ what: String) async {
        #expect(coordinator.agentChangeRefusal?.isEmpty == false && !coordinator.canStartOver, "\(what)")
        await coordinator.startOver()
        #expect(coordinator.chat?.id == chat.id, "\(what)")
    }
    model.activity.replaceBackgroundWaits([chat.id: 1])
    await isHeld("background work")
    model.activity.replaceBackgroundWaits([:])
    model.crossReviews[chat.id] = try testCrossReview(chatID: chat.id, root: fixture.root)
    await isHeld("cross-review")
    model.stopCrossReview(chat.id)
    model.codingWorkers[chat.id] = CodingWorkerRun(id: "worker", projectID: chat.projectID)
    await isHeld("coding worker")
    model.codingWorkers[chat.id] = nil
    model.state.chats[index].limitResume = LimitResume(resetsAt: nil, continueAt: Date().addingTimeInterval(600))
    await isHeld("limit")
    model.state.chats[index].limitResume = nil
    model.restartWaitingChatIDs = [chat.id]
    await isHeld("restart")
    model.restartWaitingChatIDs = []
    model.state.queuedMessages = [QueuedMessage(id: "q", threadID: chat.id, projectID: fixture.project.id, text: "Next", model: "gemini-4-neon", effort: "medium")]
    await isHeld("queue")
    model.state.queuedMessages = []

    let browser = fixture.root.appendingPathComponent("browser"), profiles = BrowserProfileStore(root: browser), session = try #require(chat.nativeSession)
    try FileManager.default.createDirectory(at: browser, withIntermediateDirectories: true)
    let grant = try profiles.prepareNew(project: fixture.project.path, connection: fixture.connection)
    try profiles.acknowledge(grant, session: session)
    let tabs = ParkedTabStore(root: browser).directory, tab = String(repeating: "a", count: 32)
    try FileManager.default.createDirectory(at: tabs, withIntermediateDirectories: true)
    let entry: [String: Any] = ["session": tab, "environment": grant.environment.uuidString.lowercased(), "targetId": "T", "site": "jobs.test",
                                "reason": "Sign in", "state": "waiting", "parkedAt": Date().timeIntervalSince1970]
    try JSONSerialization.data(withJSONObject: entry).write(to: tabs.appendingPathComponent(tab + ".json"))
    let idle = model.browserAssist
    model.browserAssist = BrowserAssistCenter(root: browser, runtime: nil)
    model.browserAssist.start(model: model)
    #expect(await fixture.eventually { model.browserAssist.items.first?.chatID == chat.id })
    await isHeld("parked tab")
    model.browserAssist = idle

    // Work of another chat holds nothing.
    model.activity.replaceBackgroundWaits(["other": 1])
    model.restartWaitingChatIDs = ["other"]
    #expect(coordinator.agentChangeRefusal == nil && coordinator.canStartOver)
    await coordinator.startOver()
    #expect(coordinator.chat == nil && model.isArchived(chat.id))
}

@Test @MainActor func aPageIsForgottenWithItsMessage() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.say("One")
    model.attentionState.overviewProjectID = fixture.project.id
    await fixture.say("Two")
    let message = try #require(model.queuedMessages.first).id
    try fixture.endTurn()
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 2 })
    #expect(await fixture.agent.submitted.last?.prompt.contains("Shop") == true)
    #expect(fixture.coordinator.note(for: message) == nil)
}

@Test func theCoordinatorNoteIsNotShown() {
    #expect(CoordinatorNote.text(project: nil) == nil)
    let current = #"[Switchboard: open project page: "Shop". A task naming no project belongs to it.]"#
    #expect(CoordinatorNote.text(project: "Shop") == current)
    // Saved transcripts still hold the full notes of earlier versions, in both languages.
    for note in [current, "[Switchboard: you are the coordinator. Old note.\n- Rule.]", "[Switchboard: ты координатор. Старая заметка.]"] {
        #expect(TranscriptItem(id: "1", kind: "user", text: CoordinatorNote.applying(note, to: "Fix [it]")).text == "Fix [it]")
        let both = CoordinatorNote.applying(note, to: ChatJobNote.applying(ChatJobNote.closed(done: true), to: "Fix it"))
        #expect(TranscriptItem(id: "1", kind: "user", text: both).text == "Fix it")
    }
    #expect(TranscriptItem(id: "1", kind: "assistant", text: CoordinatorNote.applying(current, to: "Quote")).text != "Quote")
}

@Test func theCoordinatorSystemPromptKeepsItsRules() {
    let prompt = CoordinatorNote.systemPrompt
    for token in ["add_backlog_item", "list_backlog", "list_projects", "list_chats", "prepare_handoff", "create_handoff_plan",
                  "inspect_chat", "include_diagnostics", "tool_chars", "truncation_hint", "pending_close", "model", "effort", "neon", "selection_issue", "sleep", "`replaces`", "open_cards",
                  "archive_chat", "allow_unfinished_plan_step", "unarchive_chat", "search_chats", "switchboard-chat:",
                  "send_chat_message", "interrupt_if_busy", "stop_chat", "continue_chat", "set_chat_model", "list_pending_access_requests", "decide_access_request", "allow_once",
                  "launch_handoff", "launch_plan", "pause_plan", "resume_plan", "set_plan_auto_advance", "append_plan_step", "update_plan_step", "advance_plan_step", "queue_plan", "dequeue_plan", "Launch tasks",
                  "feature-video-guide", "one video per plan"] {
        #expect(prompt.contains(token), "missing \(token)")
    }
    #expect(prompt.contains("\"yes\" during a discussion") && prompt.contains("into one plan") && prompt.contains("outdated versions"))
    #expect(prompt.contains("screenshot") && prompt.contains("not verified") && prompt.contains("-> backlog"))
}

@Test @MainActor func everySupportedProviderReceivesTheCoordinatorNote() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("coordinator-providers-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Shop"), withIntermediateDirectories: true)
    let home = root.appendingPathComponent("home")
    let project = Project(path: root.appendingPathComponent("Shop").path)
    var profiles = AgentIntegrationFactory.profiles.filter { $0.traits.contains(.chatDirectory) }
    #expect(profiles.map(\.connection) == [.originalCodex, .appClaude, AgentIntegrationFactory.antigravityProfile.connection])
    var fakes: [AgentConnectionID: PlanModelTestAgent] = [:]
    let registrations: [AgentRegistration] = profiles.indices.map { index in
        profiles[index].installation = nil
        let connection = profiles[index].connection
        let fake = PlanModelTestAgent(connection: connection, models: [])
        fakes[connection] = fake
        return AgentRegistration(profile: profiles[index], integration: fake, home: home, generationHome: home, generationExecutable: nil)
    }
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let model = WorkspaceModel(
        agents: registrations,
        store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
        capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
        summaryResources: repository, summaryHome: root.appendingPathComponent("claude"),
        jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    model.state.projects = [project]
    model.state.browserEnabled = false
    model.state.defaultConnection = profiles[0].connection
    for profile in profiles { await model.connect(profile.connection) }
    model.showMode(.overview)

    let coordinator = model.coordinator
    for profile in profiles {
        if coordinator.agent != profile.connection { await coordinator.select(agent: profile.connection) }
        #expect(coordinator.agent == profile.connection)
        let fake = try #require(fakes[profile.connection])

        model.attentionState.overviewProjectID = nil
        coordinator.composer.text = "Idea for \(profile.name)"
        await coordinator.send()
        let first = try #require(await fake.submitted.last)
        #expect(first.prompt == "Idea for \(profile.name)")
        #expect(coordinator.transcript.items.filter { $0.kind == "user" }.map(\.text) == ["Idea for \(profile.name)"])

        let chat = try #require(coordinator.chat), turn1 = try #require(model.runs[chat.id]?.turnID)
        let chatDirArgs = try #require(model.chatDirectoryArguments(for: chat.id, script: repository.appendingPathComponent("ChatDirectoryRuntime/server.py")))
        #expect(ChatDirectory.Capabilities.from(serverArguments: chatDirArgs).coordinator)
        model.finishActiveTurn(threadID: chat.id, turnID: turn1, status: .completed, hasError: false)

        model.attentionState.overviewProjectID = project.id
        coordinator.composer.text = "Launch for \(profile.name)"
        await coordinator.send()
        let second = try #require(await fake.submitted.last)
        #expect(second.prompt == "Launch for \(profile.name)\n\n" + (try #require(CoordinatorNote.text(project: "Shop"))))

        let turn2 = try #require(model.runs[chat.id]?.turnID)
        model.finishActiveTurn(threadID: chat.id, turnID: turn2, status: .completed, hasError: false)
    }
}

// MARK: Model

@Test @MainActor func aNewModelHoldsFromTheNextMessageOfTheSameConversation() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    coordinator.select(model: "gemini-4-neon")
    await fixture.say("One")
    let chat = try #require(coordinator.chat)
    #expect(await fixture.agent.submitted.last?.model.model == "gemini-4-neon")
    // Not while it replies, like in any chat.
    coordinator.select(model: "gemini-4-flash")
    #expect(coordinator.selection.model == "gemini-4-neon")
    try fixture.endTurn()

    let defaults = model.defaultModelSetting(fixture.connection)
    coordinator.select(model: "gemini-4-flash")
    coordinator.select(effort: "low")
    await fixture.say("Two")
    #expect(coordinator.chat?.id == chat.id)
    let sent = try #require(await fixture.agent.submitted.last)
    #expect(sent.model.model == "gemini-4-flash" && sent.model.effort == "low")
    #expect(model.defaultModelSetting(fixture.connection) == defaults && model.newChatModelChoices.isEmpty)

    // The next conversation keeps it.
    try fixture.endTurn()
    await coordinator.startOver()
    #expect(coordinator.selection == ("gemini-4-flash", "low"))
    await fixture.say("Three")
    #expect(coordinator.chat?.id != chat.id && coordinator.chat?.model == "gemini-4-flash" && coordinator.chat?.effort == "low")
}

@Test @MainActor func theCoordinatorModelSurvivesARestart() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    fixture.coordinator.select(model: "gemini-4-flash")
    fixture.coordinator.select(effort: "medium")
    try await model.store.save(model.state)
    let saved = try await AppStore(file: fixture.root.appendingPathComponent("meta.sqlite")).load()
    #expect(saved.coordinatorModel == CoordinatorModelChoice(connection: fixture.connection, choice: ModelChoice(model: "gemini-4-flash", effort: "medium")))
    #expect(try JSONDecoder().decode(SavedState.self, from: Data(#"{"projects":[],"chats":[],"model":"m"}"#.utf8)).coordinatorModel == nil)

    // A model the agent no longer lists gives way to the default instead of failing each message.
    model.state.coordinatorModel?.choice.model = "gemini-3-retired"
    #expect(fixture.coordinator.selection.model == model.resolvedDefaultModel(fixture.connection, project: fixture.project.id))
}

@Test @MainActor func anotherProviderStartsANewConversationAndKeepsTheOldOne() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    #expect(coordinator.agents == [fixture.connection, .appClaude])
    await fixture.say("One")
    let old = try #require(coordinator.chat)
    #expect(coordinator.agentChangeRefusal != nil)
    await coordinator.select(agent: .appClaude)
    #expect(coordinator.chat?.id == old.id)
    try fixture.endTurn()
    fixture.beginUserTurn()

    // An undecided card would be lost with the conversation.
    model.handoffProposalDirectory = fixture.root.appendingPathComponent("proposals")
    try HandoffProposalInbox.write(HandoffProposal(id: "card", sourceChatID: old.id, targetProjectID: fixture.project.id, targetProjectName: "Shop",
                                                   title: "Next", prompt: "Do it"), directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()
    await coordinator.select(agent: .appClaude)
    #expect(coordinator.chat?.id == old.id && coordinator.agent == fixture.connection)
    HandoffProposalInbox.remove("card", directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()

    await coordinator.select(agent: .appClaude)
    #expect(coordinator.chat == nil && coordinator.agent == .appClaude && model.isArchived(old.id))
    #expect(model.chat(old.id)?.nativeSession == old.nativeSession)
    #expect(model.state.defaultConnection == fixture.connection)
    coordinator.select(model: "claude-sonnet-5-6")
    await fixture.say("Two")
    #expect(coordinator.chat?.nativeSession?.connection == .appClaude)
    #expect(await fixture.claude.submitted.last?.model.model == "claude-sonnet-5-6")
}

@Test @MainActor func aProviderThatIsNotReadyChangesNothing() async throws {
    let fixture = try await CoordinatorFixture(claudeReady: false), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.claude.setFailConnect(true)
    await fixture.say("One")
    try fixture.endTurn()
    let chat = try #require(coordinator.chat)
    await coordinator.select(agent: .appClaude)
    #expect(coordinator.chat?.id == chat.id && coordinator.agent == fixture.connection && !coordinator.changingAgent)
    #expect(model.error != nil && model.state.coordinatorModel == nil)
}

/// The Antigravity profile without the chat tools the coordinator needs.
private func profileWithoutChatTools() -> AgentProfile {
    let base = AgentIntegrationFactory.antigravityProfile
    return AgentProfile(connection: base.connection, engine: base.engine, name: base.name, productName: base.productName,
                        traits: base.traits.subtracting(.chatDirectory), accountLine: base.accountLine, accountLabel: base.accountLabel,
                        signInPrompt: base.signInPrompt, noLimitsNotice: base.noLimitsNotice, browserImportTool: base.browserImportTool,
                        remoteAgent: base.remoteAgent, restartRequester: base.restartRequester, routineCapabilities: base.routineCapabilities,
                        accountCopy: base.accountCopy, modelCatalog: base.modelCatalog)
}

@Test @MainActor func onlyAnAgentWithTheCoordinatorsToolsStartsIt() async throws {
    let supported = try await CoordinatorFixture(); defer { supported.remove() }
    #expect(supported.coordinator.agent == supported.connection)
    supported.model.state.coordinatorModel = CoordinatorModelChoice(connection: .appClaude)
    #expect(supported.coordinator.agent == .appClaude)

    // The default agent has no chat tools: the first one that has them starts the conversation.
    let fixture = try await CoordinatorFixture(profile: profileWithoutChatTools()), model = fixture.model, coordinator = fixture.coordinator
    defer { fixture.remove() }
    #expect(model.backgroundChatAgent == fixture.connection && coordinator.agents == [.appClaude])
    #expect(coordinator.agent == .appClaude)
    model.state.coordinatorModel = CoordinatorModelChoice(connection: fixture.connection)
    #expect(coordinator.agent == .appClaude)

    // Nobody can run it, so nobody is offered and nothing is sent.
    let none = try await CoordinatorFixture(profile: profileWithoutChatTools(), withClaude: false); defer { none.remove() }
    #expect(none.model.backgroundChatAgent == none.connection && none.coordinator.agent == nil)
    await none.say("One")
    #expect(none.coordinator.chat == nil && none.coordinator.composer.text == "One" && none.model.error != nil)
    #expect(await none.agent.submitted.isEmpty)
}

@Test @MainActor func theCoordinatorKeepsItsRoleAndGetsNoCodingWorker() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.say("One")
    try fixture.endTurn()
    let chat = try #require(fixture.coordinator.chat)
    // The checks of the role hold even for a selected coordinator.
    model.chatID = chat.id
    model.selectRole(AgentRoleID.fullOperator)
    RoleAddOn.allCases.forEach(model.toggleAddOn)
    #expect(model.chat(chat.id)?.roleID == AgentRoleID.reader && model.chat(chat.id)?.inheritsProjectRole == false && model.chat(chat.id)?.roleAddOns == nil)
    #expect(model.remoteSettings(chat, project: fixture.project).roles?.count == 1)
    model.selectModel("gemini-4-flash")
    #expect(model.state.coordinatorModel?.choice.model == "gemini-4-flash")

    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ChatDirectoryRuntime/server.py")
    var ordinary = Chat(session: .init(connection: fixture.connection, nativeID: "ordinary"), projectID: fixture.project.id, title: "Login", model: "gemini-4-neon")
    ordinary.inheritsProjectAccess = true
    model.state.chats.append(ordinary)
    model.state.projects[0].chatRoleID = AgentRoleID.developer
    func codes(_ id: String) throws -> Bool {
        ChatDirectory.Capabilities.from(serverArguments: try #require(model.chatDirectoryArguments(for: id, script: script))).codingWorker
    }
    #expect(try !codes(chat.id) && codes(ordinary.id))
}

/// User decision 2026-12-26: a strict Reader with every provider and all its app tools, whatever the project grants.
@Test @MainActor func theCoordinatorLaunchesWithoutOutsideGrants() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    model.state.projects[0].chatRoleID = AgentRoleID.developer
    model.state.projects[0].extraRoots = [.init(path: fixture.root.path, writable: true)]
    model.state.projects[0].keychainItems = [.init(service: "deepgram-api")]
    model.state.projects[0].proxyCredentials = [.init(name: "api", upstream: "https://api.example.com", keychainService: "example-api", envVar: "EXAMPLE_KEY")]
    model.state.projects[0].chatRoleAddOns = RoleAddOn.allCases.map(\.rawValue)
    #expect(Set(fixture.coordinator.agents) == [fixture.connection, .appClaude])
    await fixture.say("One")
    let chat = try #require(fixture.coordinator.chat), project = try #require(model.state.projects.first)
    let profile = chat.permissions(in: project, catalog: model.roleCatalog, sharedRoots: [.init(path: "/work/shared", writable: true)])
    #expect(chat.resolvedRole(in: project, catalog: model.roleCatalog).id == AgentRoleID.reader)
    #expect(profile.shell == .off && profile.filesystem == .readOnly && profile.scratch == nil && profile.browser == .app && profile.connectors == .off)
    #expect(profile.commandSandbox == nil)
    // What the provider really received, when the chat was created and with the message.
    let prepared = await fixture.agent.prepared, submitted = await fixture.agent.submitted
    let sent = (prepared + submitted).map(\.permissions)
    #expect(!sent.isEmpty && sent.allSatisfy { $0 == .profile(profile, root: project.path) }, "\(sent.count)")
    // The tools of every provider, in a model that has all three registered.
    let all = WorkspaceModel(store: AppStore(file: fixture.root.appendingPathComponent("all.sqlite")), summaryResources: nil)
    all.state.projects = [project]
    all.handoffPlansDirectory = fixture.root.appendingPathComponent("plans")
    all.handoffProposalDirectory = fixture.root.appendingPathComponent("proposals")
    all.autoArchiveControlDirectory = fixture.root.appendingPathComponent("auto-archive")
    all.chatArchiveDirectory = fixture.root.appendingPathComponent("archive")
    all.chatControlDirectory = fixture.root.appendingPathComponent("control")
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ChatDirectoryRuntime/server.py")
    for connection in [fixture.connection, .appClaude, .originalCodex] {
        let arguments = try #require(all.initialChatDirectoryArguments(id: chat.id, agent: connection, projectPath: project.path, projectID: project.id,
            projectName: project.name, permissions: profile, roleID: AgentRoleID.reader, coordinator: true, script: script))
        let tools = ChatDirectory.Capabilities.from(serverArguments: arguments)
        #expect(["--snapshot", "--index", "--root"].allSatisfy(arguments.contains), "\(connection)")
        #expect(tools.coreChats && tools.inspect && tools.backlogRead && tools.backlogWrite && tools.chatArchive && tools.chatControl && tools.handoff && tools.handoffPlan && !tools.codingWorker, "\(connection)")
        #expect(tools.search && tools.crossReviewStart && tools.appState && tools.autoArchiveControl && tools.coordinator, "\(connection)")
        #expect(!tools.diagnostics && !tools.hostLog && !tools.hostRestart && !tools.scheduleWrite, "\(connection)")
        // The same profile in an ordinary Reader chat stays read-only.
        let ordinary = ChatDirectory.Capabilities.from(serverArguments: try #require(all.initialChatDirectoryArguments(
            id: "reader", agent: connection, projectPath: project.path, projectID: project.id, projectName: project.name,
            permissions: profile, roleID: AgentRoleID.reader, script: script)))
        #expect(ordinary.backlogRead && !ordinary.backlogWrite && !ordinary.appState && !ordinary.autoArchiveControl && !ordinary.chatArchive && !ordinary.chatControl, "\(connection)")
    }
}

// MARK: Archive on request

private extension CoordinatorFixture {
    /// A coordinator that has answered, and an idle chat of the project. The inboxes are the test's own.
    func archiveSetup() async throws -> Chat {
        model.handoffPlansDirectory = root.appendingPathComponent("plans")
        model.handoffProposalDirectory = root.appendingPathComponent("proposals")
        model.chatArchiveDirectory = root.appendingPathComponent("archive")
        model.chatControlDirectory = root.appendingPathComponent("control")
        await say("Archive the login chat")
        try endTurn()
        let chat = Chat(session: .init(connection: connection, nativeID: "login"), projectID: project.id, title: "Login", model: "gemini-4-neon")
        model.state.chats.append(chat)
        return chat
    }
    /// The coordinator acts on other chats only in a turn that the user started.
    func beginUserTurn() {
        guard coordinator.activeTurn == nil, let own = coordinator.chat?.id else { return }
        coordinator.registerTrigger(.user, for: "ask", chatID: own)
        coordinator.beginTurn(chatID: own, localID: "ask")
    }
    /// The request comes in a turn that the user started.
    func ask(_ chat: String, archived: Bool = true, allowPlan: Bool = false, from source: String? = nil) async -> ChatArchiveReply {
        beginUserTurn()
        return await model.answerChatArchive(ChatArchiveRequest(id: UUID().uuidString, sourceChatID: source ?? coordinator.chat?.id ?? "", chatID: chat,
                                                         archived: archived, allowUnfinishedPlanStep: allowPlan, expiresAt: Date().timeIntervalSince1970 + 60))
    }
    func isRefused(_ chat: Chat) async -> Bool {
        let reply = await ask(chat.id)
        return reply.status == .refused && !reply.message.isEmpty && !model.isArchived(chat.id)
    }
}

@Test @MainActor func theCoordinatorArchivesAnIdleChatAndBringsItBack() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let chat = try await fixture.archiveSetup()
    let reply = await fixture.ask(chat.id.lowercased())
    #expect(reply.status == .done && reply.title == "Login" && reply.project == fixture.project.name)
    #expect(model.isArchived(chat.id) && model.mode == .overview && !model.showingArchive)
    #expect(await fixture.ask(chat.id).status == .unchanged)
    #expect(await fixture.ask(chat.id, archived: false).status == .done)
    #expect(!model.isArchived(chat.id) && model.mode == .overview)
    #expect(await fixture.ask(chat.id, archived: false).status == .unchanged)
    #expect(ChatEventLog.events(chat: chat.id).filter { $0.kind == "archive" }.suffix(2).map(\.text)
        == ["Archived (source: coordinator)", "Unarchived (source: coordinator)"])
}

@Test @MainActor func onlyTheCoordinatorArchivesAndNeverItself() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let chat = try await fixture.archiveSetup()
    let own = try #require(fixture.coordinator.chat)
    #expect(await fixture.ask(chat.id, from: chat.id).status == .refused)
    #expect(await fixture.ask("missing").status == .refused)
    #expect(await fixture.isRefused(own))
    #expect(!model.isArchived(chat.id))
}

@Test @MainActor func aBusyQueuedOrWaitingChatIsNotArchived() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let chat = try await fixture.archiveSetup()
    model.runs[chat.id] = ChatRunState(running: true)
    #expect(await fixture.isRefused(chat))
    #expect(model.runs[chat.id]?.running == true && model.runs[chat.id]?.stopRequested != true)
    model.runs[chat.id] = nil

    // A paused queue counts too: archiving would strand its messages.
    model.state.queuedMessages = [QueuedMessage(id: "q", threadID: chat.id, projectID: fixture.project.id, text: "Next", model: "gemini-4-neon", effort: "medium")]
    #expect(await fixture.isRefused(chat))
    model.state.queuedMessages = []

    let index = try #require(model.chatIndex(chat.id))
    model.state.chats[index].limitResume = LimitResume(resetsAt: nil, continueAt: Date().addingTimeInterval(600))
    #expect(await fixture.isRefused(chat))
    model.state.chats[index].limitResume = nil

    model.pending = [PendingAction(interaction: AgentInteraction(id: UUID(), session: try #require(chat.nativeSession), turn: "t",
                                                                 kind: .approval(canAllow: true), reason: nil, details: "rm"), threadID: chat.id)]
    #expect(await fixture.isRefused(chat))
    model.pending = []

    // The inbox drops the cards of an archived chat for good.
    try HandoffProposalInbox.write(HandoffProposal(id: "card", sourceChatID: chat.id, targetProjectID: fixture.project.id, targetProjectName: "Shop",
                                                   title: "Next", prompt: "Do it"), directory: model.handoffProposalDirectory)
    #expect(await fixture.ask(chat.id, allowPlan: true).status == .refused)
    HandoffProposalInbox.remove("card", directory: model.handoffProposalDirectory)
    #expect(await fixture.ask(chat.id).status == .done)
}

@Test @MainActor func anUnfinishedPlanStepIsArchivedOnlyAfterConfirmation() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let chat = try await fixture.archiveSetup()
    let steps = ["One", "Two"].map { HandoffPlanStep(title: $0, targetProjectID: fixture.project.id, targetProjectName: "Shop", prompt: "Do it", status: $0 == "One" ? .staged : .pending) }
    let plan = HandoffPlan(sourceChatID: try #require(fixture.coordinator.chat).id, title: "Plan", steps: steps)
    try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
    let index = try #require(model.chatIndex(chat.id))
    model.state.chats[index].handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: steps[0].id)

    let refused = await fixture.ask(chat.id)
    #expect(refused.status == .refused && refused.message.contains("allow_unfinished_plan_step"))
    #expect(!model.isArchived(chat.id))
    #expect(await fixture.ask(chat.id, allowPlan: true).status == .done)
}

@Test @MainActor func archiveToolsReachOnlyTheCoordinator() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let chat = try await fixture.archiveSetup(), own = try #require(fixture.coordinator.chat)
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ChatDirectoryRuntime/server.py")
    func has(_ id: String) throws -> Bool {
        ChatDirectory.Capabilities.from(serverArguments: try #require(model.chatDirectoryArguments(for: id, script: script))).chatArchive
    }
    func controls(_ id: String) throws -> Bool {
        ChatDirectory.Capabilities.from(serverArguments: try #require(model.chatDirectoryArguments(for: id, script: script))).chatControl
    }
    #expect(try has(own.id) && !has(chat.id))
    #expect(try controls(own.id) && !controls(chat.id))
    #expect(model.chatDirectoryArguments(for: own.id, scheduled: true, script: script) == nil)

    // Codex fixes the tools when it creates the session, before the chat exists.
    let role = own.resolvedRole(in: fixture.project, catalog: model.roleCatalog)
    let permissions = role.profile(for: fixture.project, addOns: own.resolvedAddOns(in: fixture.project), sharedRoots: model.sharedRoots)
    func initial(coordinator: Bool) -> [String]? {
        model.initialChatDirectoryArguments(id: own.id, agent: fixture.connection, projectPath: fixture.project.path, projectName: fixture.project.name,
                                            permissions: permissions, roleID: role.id, coordinator: coordinator, script: script)
    }
    #expect(initial(coordinator: true) == model.chatDirectoryArguments(for: own.id, script: script))
    #expect(initial(coordinator: false)?.contains(ChatDirectory.Flag.chatArchive) == false)
    #expect(initial(coordinator: false)?.contains(ChatDirectory.Flag.chatControl) == false)
    // Antigravity adds its own, lower byte ceiling when it starts the server.
    #expect(initial(coordinator: true)?.contains(ChatDirectory.Flag.coordinator) == true)
    #expect(initial(coordinator: true)?.contains(ChatDirectory.Flag.maxObservationBytes) == false)
    #expect(initial(coordinator: false)?.contains(ChatDirectory.Flag.coordinator) == false)
}

private extension CoordinatorFixture {
    /// Another chat marked as the coordinator, used `age` seconds before the current one.
    @discardableResult func addCoordinator(_ id: String, age: TimeInterval, _ change: (inout Chat) -> Void = { _ in }) throws -> Chat {
        var chat = Chat(session: .init(connection: connection, nativeID: id), projectID: project.id, title: id, model: "gemini-4-neon")
        chat.coordinator = true; chat.keepActive = true
        chat.updated = try #require(coordinator.chat).updated.addingTimeInterval(-age)
        change(&chat)
        model.state.chats.append(chat)
        return chat
    }
}

@Test @MainActor func anOlderCoordinatorCannotArchiveChats() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let chat = try await fixture.archiveSetup(), own = try #require(fixture.coordinator.chat)
    let older = try fixture.addCoordinator("older", age: 60)
    #expect(fixture.coordinator.chat?.id == own.id && !model.isArchived(older.id))
    #expect(await fixture.ask(chat.id, from: older.id).status == .refused)
    #expect(!model.isArchived(chat.id))
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ChatDirectoryRuntime/server.py")
    func has(_ id: String) throws -> Bool {
        ChatDirectory.Capabilities.from(serverArguments: try #require(model.chatDirectoryArguments(for: id, script: script))).chatArchive
    }
    #expect(try has(own.id) && !has(older.id))
    #expect(await fixture.ask(chat.id).status == .done)
}

@Test @MainActor func olderCoordinatorsWithoutWorkGoToTheArchive() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let ordinary = try await fixture.archiveSetup(), own = try #require(fixture.coordinator.chat)
    let idle = try fixture.addCoordinator("idle", age: 60), busy = try fixture.addCoordinator("busy", age: 70)
    let background = try fixture.addCoordinator("background", age: 80), reviewed = try fixture.addCoordinator("reviewed", age: 90)
    let coded = try fixture.addCoordinator("coded", age: 100), queued = try fixture.addCoordinator("queued", age: 110)
    model.runs[busy.id] = ChatRunState(running: true)
    model.activity.replaceBackgroundWaits([background.id: 1])
    model.crossReviews[reviewed.id] = try testCrossReview(chatID: reviewed.id, root: fixture.root)
    defer { model.stopCrossReview(reviewed.id) }
    model.codingWorkers[coded.id] = CodingWorkerRun(id: "worker", projectID: coded.projectID)
    model.state.queuedMessages = [QueuedMessage(id: "q", threadID: queued.id, projectID: fixture.project.id, text: "Next", model: "", effort: "")]
    model.archiveOlderCoordinators()
    #expect(model.isArchived(idle.id))
    #expect([own, ordinary, busy, background, reviewed, coded, queued].allSatisfy { !model.isArchived($0.id) })
    model.codingWorkers = [:]
}

@Test @MainActor func aLaunchLeavesOneCoordinator() async throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("boot.sqlite")), project = Project(path: root.path)
    var state = SavedState(); state.projects = [project]
    state.chats = ["older", "newer"].enumerated().map { index, id in
        var chat = Chat(id: id, projectID: project.id, title: id, model: "")
        chat.coordinator = true; chat.updated = Date().addingTimeInterval(Double(index) * 60 - 600)
        return chat
    }
    try await store.save(state)
    let model = WorkspaceModel(agents: [], store: store, capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                          summaryResources: nil, summaryHome: root.appendingPathComponent("codex"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    await model.boot()
    #expect(model.coordinator.chat?.id == "newer" && model.isArchived("older") && !model.isArchived("newer"))
    await model.awaitBootReadiness(); await model.launchConnectTask?.value
    await model.shutdown()
}

@Test @MainActor func anArchivedCoordinatorReturnsOnlyWhenThereIsNoOther() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    try fixture.endTurn()
    let old = try #require(coordinator.chat)
    await coordinator.startOver()
    #expect(await model.setChatArchived(old.id, archived: false, revealArchive: false))
    #expect(coordinator.chat?.id == old.id)

    await coordinator.startOver()
    await fixture.say("Two")
    try fixture.endTurn()
    let current = try #require(coordinator.chat)
    model.error = nil
    #expect(await model.setChatArchived(old.id, archived: false) == false)
    #expect(model.isArchived(old.id) && coordinator.chat?.id == current.id && model.error != nil)

    // Restoring an ordinary chat shows its hidden project again; the coordinator must not.
    await coordinator.startOver()
    model.state.projects[0].hidden = true
    model.error = nil
    #expect(await model.setChatArchived(old.id, archived: false) == false)
    #expect(model.isArchived(old.id) && model.state.projects[0].isHidden && model.error != nil)
}

@Test @MainActor func autoArchiveNeverTakesTheCoordinator() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let ordinary = try await fixture.archiveSetup(), own = try #require(fixture.coordinator.chat)
    model.toggleChatKeepActive(own.id)
    #expect(model.chat(own.id)?.keepActive == true)
    model.toggleChatKeepActive(ordinary.id)
    #expect(model.chat(ordinary.id)?.keepActive == true)
    model.toggleChatKeepActive(ordinary.id)

    // An older build could remove the protection.
    let index = try #require(model.chatIndex(own.id))
    model.state.chats[index].keepActive = nil
    model.state.chats[index].unreadCompletionID = nil
    model.state.autoArchiveInactiveChats = true
    #expect(model.autoArchiveCandidates(now: Date().addingTimeInterval(60 * 24 * 3600)) == [ordinary.id])
}

@Test @MainActor func archiveRequestsAreTakenOnceAndAnswered() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let chat = try await fixture.archiveSetup(), folder = model.chatArchiveDirectory
    let source = try #require(fixture.coordinator.chat).id
    fixture.beginUserTurn()
    model.startChatArchiveWatcher()
    defer { model.chatArchiveWatcher?.cancel(); model.chatArchiveWatcher = nil }
    func send(_ id: String, expiresIn seconds: TimeInterval) throws {
        let request = ChatArchiveRequest(id: id, sourceChatID: source, chatID: chat.id, archived: true, expiresAt: Date().timeIntervalSince1970 + seconds)
        try JSONEncoder().encode(request).write(to: folder.appendingPathComponent(id + ".request.json"), options: .atomic)
    }
    func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
    // The tool stopped waiting for this one, so it must not run later.
    try send("late", expiresIn: -1)
    #expect(await fixture.eventually { !exists("late.request.json") })
    #expect(!exists("late.response.json") && !model.isArchived(chat.id))

    try send("now", expiresIn: 60)
    #expect(await fixture.eventually { exists("now.response.json") })
    let reply = try JSONDecoder().decode(ChatArchiveReply.self, from: Data(contentsOf: folder.appendingPathComponent("now.response.json")))
    #expect(reply.status == .done && model.isArchived(chat.id) && !exists("now.request.json"))
}

@Test @MainActor func autoArchiveRequestsAreTakenOnceCheckedAndAnswered() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let folder = fixture.root.appendingPathComponent("auto-archive")
    model.autoArchiveControlDirectory = folder
    var chat = try await fixture.archiveSetup()
    chat.roleID = AgentRoleID.developer
    model.state.chats[model.state.chats.count - 1] = chat
    model.setAutoArchiveEnabled(true); model.setAutoArchiveTimeout(.twentyMinutes)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    /// The answer, or nil when the request was dropped. The request file is gone in both cases.
    func ask(_ source: String, enabled: Bool? = nil, minutes: Int? = nil, expiresIn seconds: TimeInterval = 60) throws -> AutoArchiveControlReply? {
        let id = UUID().uuidString, request = folder.appendingPathComponent(id + ".request.json"), answer = folder.appendingPathComponent(id + ".response.json")
        try JSONEncoder().encode(AutoArchiveControlRequest(id: id, sourceChatID: source, enabled: enabled, timeoutMinutes: minutes, expiresAt: Date().timeIntervalSince1970 + seconds)).write(to: request)
        model.processAutoArchiveControlRequests()
        #expect(!FileManager.default.fileExists(atPath: request.path))
        guard let data = try? Data(contentsOf: answer) else { return nil }
        #expect(try FileManager.default.attributesOfItem(atPath: answer.path)[.posixPermissions] as? Int == 0o600)
        return try JSONDecoder().decode(AutoArchiveControlReply.self, from: data)
    }
    let read = try #require(try ask(chat.id))
    #expect(read.status == .unchanged && read.enabled && read.timeoutMinutes == 20 && read.timeoutLabel == AutoArchiveTimeout.twentyMinutes.title())
    let changed = try #require(try ask(chat.id, enabled: false, minutes: 240))
    #expect(changed.status == .done && !changed.enabled && changed.timeoutMinutes == 240)
    #expect(!model.state.isAutoArchiveEnabled && model.state.resolvedAutoArchiveTimeout == .fourHours)
    #expect(try ask(chat.id, enabled: false)?.status == .unchanged)
    #expect(try ask(chat.id, enabled: true, minutes: 7)?.status == .refused)
    #expect(try ask("missing", enabled: true)?.status == .refused)
    #expect(try ask(chat.id, enabled: true, expiresIn: -1) == nil)
    // A role without the app-state tools, and the coordinator outside a turn of the user.
    for role in [AgentRoleID.reader, AgentRoleID.editor, AgentRoleID.routineOperator] {
        model.state.chats[model.state.chats.count - 1].roleID = role
        #expect(try ask(chat.id, enabled: true)?.status == .refused, "\(role)")
    }
    let own = try #require(fixture.coordinator.chat).id
    #expect(try ask(own, enabled: true)?.status == .refused)
    #expect(!model.state.isAutoArchiveEnabled)
    fixture.beginUserTurn()
    #expect(try ask(own, enabled: true)?.status == .done)
    #expect(model.state.isAutoArchiveEnabled && model.state.resolvedAutoArchiveTimeout == .fourHours)
    // A symlinked request is never read.
    let outside = fixture.root.appendingPathComponent("outside.json"), link = folder.appendingPathComponent("link.request.json")
    try JSONEncoder().encode(AutoArchiveControlRequest(id: "link", sourceChatID: own, enabled: false, expiresAt: Date().timeIntervalSince1970 + 60)).write(to: outside)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    model.processAutoArchiveControlRequests()
    #expect(model.state.isAutoArchiveEnabled)
}

// MARK: Queue

@Test(.tags(.critical)) @MainActor func messagesToABusyCoordinatorGoOutOnceInOrder() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.say("One")
    let chat = try #require(fixture.coordinator.chat)
    model.attentionState.overviewProjectID = fixture.project.id
    for text in ["Two", "Three", "Four", "Five"] { await fixture.say(text) }
    #expect(model.queue(for: chat.id).map(\.text) == ["Two", "Three", "Four", "Five"])
    #expect(!model.isQueuePaused(threadID: chat.id) && model.visibleQueue.isEmpty)
    let ids = model.queue(for: chat.id).map(\.id)

    #expect(model.beginQueueEdit(ids[1]))
    model.queueEdit?.draft.text = "Three, edited"
    #expect(model.saveQueueEdit() == .applied)
    // Removing a message closes its editor and says nothing.
    #expect(model.beginQueueEdit(ids[2]))
    model.queueEdit?.draft.text = "Four, edited"
    model.removeQueuedMessage(ids[2])
    #expect(model.queueEdit == nil && model.error == nil && fixture.coordinator.composer.text.isEmpty)
    #expect(fixture.coordinator.note(for: ids[2]) == nil)
    #expect(model.moveQueuedMessage(ids[3], by: -1) == .applied)

    try fixture.endTurn()
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 2 })
    #expect(await fixture.agent.submitted.last?.prompt.hasPrefix("Two\n\nFive\n\nThree, edited\n\n[Switchboard:") == true)
    #expect(await fixture.eventually { !model.isSending(threadID: chat.id) })
    #expect(model.queue(for: chat.id).isEmpty && ids.allSatisfy { fixture.coordinator.note(for: $0) == nil })
    #expect(fixture.coordinator.transcript.items.filter { $0.kind == "user" }.map(\.text) == ["One", "Two\n\nFive\n\nThree, edited"])
    try fixture.endTurn()
    try await Task.sleep(for: .milliseconds(100))
    #expect(await fixture.agent.submitted.count == 2)
}

@Test(.tags(.critical)) @MainActor func aRefusedEditReturnsToTheCoordinatorsField() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    await fixture.say("Two")
    let chat = try #require(coordinator.chat), id = try #require(model.queuedMessages.first).id
    #expect(model.beginQueueEdit(id))
    model.queueEdit?.draft.text = "Two, edited"
    try fixture.endTurn()
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 2 })
    #expect(await fixture.agent.submitted.last?.prompt == "Two")
    #expect(model.queueEdit == nil && model.error != nil && model.composer.text.isEmpty)
    #expect(coordinator.composer.text == "Two, edited" && model.state.coordinatorDraft == "Two, edited")
    // A draft in the field is never replaced.
    #expect(model.editQueuedMessage(id, text: "Late", threadID: chat.id) == .gone)
    #expect(coordinator.composer.text == "Two, edited")
}

@Test(.tags(.critical)) @MainActor func aMessageToTheCoordinatorDuringAQuitGoesOutAfterTheRestart() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    // A new conversation cannot be created during the quit.
    model.shuttingDown = true
    await fixture.say("Early")
    #expect(coordinator.chat == nil && coordinator.composer.text == "Early" && model.error == nil)
    model.shuttingDown = false
    await fixture.say("One")
    try fixture.endTurn()
    let chat = try #require(coordinator.chat)

    model.shuttingDown = true
    // The agent may be closed already.
    model.agentStates[fixture.connection]?.connected = false
    // A send that was in flight leaves the conversation and goes first.
    let inFlight = QueuedMessage(id: "local-user:flight", threadID: chat.id, projectID: chat.projectID, text: "Two",
                                 model: model.dispatchModel(chat), effort: model.dispatchEffort(chat))
    coordinator.transcript.merge(TranscriptItem(id: inFlight.id, kind: "user", text: inFlight.text))
    coordinator.registerTrigger(.user, for: inFlight.id, chatID: chat.id)
    await fixture.say("Three")
    model.holdForRestart(inFlight, first: true)
    #expect(coordinator.composer.text.isEmpty && model.error == nil)
    #expect(coordinator.transcript.items.filter { $0.kind == "user" }.map(\.text) == ["One"])
    #expect(model.queue(for: chat.id).map(\.text) == ["Two", "Three"] && model.isQueuePaused(threadID: chat.id))
    #expect(model.queue(for: chat.id).allSatisfy { $0.heldForRestart == true })
    await model.flushPersist()
    let saved = try await AppStore(file: fixture.root.appendingPathComponent("meta.sqlite")).load()
    #expect(saved.queuedMessages?.map(\.text) == ["Two", "Three"])
    #expect(await fixture.agent.submitted.count == 1)

    // The next launch.
    model.state = saved
    model.runs = [:]
    model.shuttingDown = false
    model.agentStates[fixture.connection]?.connected = true
    model.releaseQueueHeldForRestart()
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 2 && !model.isSending(threadID: chat.id) })
    #expect(await fixture.agent.submitted.last?.prompt == "Two\n\nThree")
    #expect(model.queuedMessages.isEmpty)
}

@Test @MainActor func aPausedCoordinatorQueueResumesFromItsPanel() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.say("One")
    await fixture.say("Two")
    let chat = try #require(fixture.coordinator.chat), turn = try #require(model.runs[chat.id]?.turnID)
    model.finishActiveTurn(threadID: chat.id, turnID: turn, status: .failed, hasError: true)
    #expect(model.isQueuePaused(threadID: chat.id) && model.queue(for: chat.id).map(\.text) == ["Two"])
    model.resumeQueue(threadID: chat.id)
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 2 })
    #expect(model.queue(for: chat.id).isEmpty)
}

@Test @MainActor func filesDroppedOnThePanelGoOutWithTheQueuedMessage() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    // Not a temporary file, so the drop makes no copy.
    let image = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Web/public/icon-192.png").standardizedFileURL
    coordinator.composer.text = "Look at"
    coordinator.addDroppedFiles([image])
    #expect(coordinator.composer.text == "Look at [\(image.path)]" && coordinator.composer.images == [image])
    #expect(coordinator.composerFocusRequest != nil && model.composer.text.isEmpty)
    await coordinator.send()
    #expect(coordinator.composer.images.isEmpty && model.queuedMessages.map(\.text) == ["Look at [\(image.path)]"])
    try fixture.endTurn()
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 2 })
    #expect(await fixture.agent.submitted.last?.prompt.hasPrefix("Look at [\(image.path)]") == true)
}

@Test @MainActor func theQueueShowsInAClosedPanelUnderACardAndAfterATabSwitch() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    model.handoffProposalDirectory = fixture.root.appendingPathComponent("proposals")
    await fixture.say("One")
    let chat = try #require(coordinator.chat)
    coordinator.isExpanded = false
    _ = NSApplication.shared
    struct Tabs: View {
        @ObservedObject var model: WorkspaceModel
        let panelHeight: (CGFloat) -> Void
        var body: some View {
            VStack(spacing: 0) {
                Color.clear
                OverviewCoordinatorView(model: model, coordinator: model.coordinator, pageHeight: 900, contentWidth: 760)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { panelHeight($0) }
            }
        }
    }
    var height: CGFloat = 0
    let host = NSHostingView(rootView: Tabs(model: model) { height = $0 })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    window.orderBack(nil); defer { window.orderOut(nil) }
    func fields(_ view: NSView) -> [ComposerTextView] { ((view as? ComposerTextView).map { [$0] } ?? []) + view.subviews.flatMap(fields) }
    func shows(_ texts: [String]) async -> Bool {
        await fixture.eventually { host.layoutSubtreeIfNeeded(); return fields(host).map(\.string).sorted() == texts.sorted() }
    }
    #expect(await shows([""]))
    #expect(await fixture.eventually { host.layoutSubtreeIfNeeded(); return height > 0 })
    let empty = height

    await fixture.say("Two")
    await fixture.say("Three")
    coordinator.isExpanded = false
    // The rows take their place in the closed panel.
    #expect(await fixture.eventually { host.layoutSubtreeIfNeeded(); return height >= empty + 80 && height <= empty + 220 })

    // The row's editor is an AppKit view, so it shows where the queue is rendered.
    #expect(model.beginQueueEdit(try #require(model.queue(for: chat.id).first).id))
    #expect(await shows(["", "Two"]))
    func showsQueue() async -> Bool {
        await fixture.eventually { host.layoutSubtreeIfNeeded(); return fields(host).contains { $0.string == "Two" && !$0.visibleRect.isEmpty } }
    }
    for expanded in [true, false] {
        coordinator.isExpanded = expanded
        try await Task.sleep(for: .milliseconds(50))
        #expect(await showsQueue())
    }
    try HandoffProposalInbox.write(HandoffProposal(id: "card", sourceChatID: chat.id, targetProjectID: fixture.project.id, targetProjectName: "Shop",
                                                   title: "Next", prompt: "Do it"), directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()
    #expect(model.handoffProposalsByChat[chat.id]?.count == 1)
    let withQueue = height
    #expect(await fixture.eventually { host.layoutSubtreeIfNeeded(); return height > withQueue })
    #expect(await showsQueue())

    model.attentionState.overviewTab = .category(.questions)
    #expect(await showsQueue())
    #expect(model.queue(for: chat.id).map(\.text) == ["Two", "Three"])
    model.attentionState.overviewTab = .home
    #expect(await showsQueue())
}

// MARK: Panel

@Test func clicksOpenThePanelInsideAndCloseItOutside() {
    let panel = CGRect(x: 0, y: 0, width: 800, height: 300), toggle = CGRect(x: 24, y: 260, width: 120, height: 20)
    let content = CGRect(x: 0, y: 0, width: 800, height: 700)
    func click(_ x: CGFloat, _ y: CGFloat, covered: Bool = false, toggle: CGRect? = toggle, opensMenu: Bool = false) -> Bool? {
        CoordinatorPanelFocus.expanded(afterClickAt: CGPoint(x: x, y: y), panel: panel, toggle: toggle, content: content, covered: covered, opensMenu: opensMenu)
    }
    #expect(click(400, 40) == true && click(400, 500) == false)
    // The menu of a chat row leaves the conversation open.
    #expect(click(400, 500, opensMenu: true) == nil && click(400, 40, opensMenu: true) == true)
    // The arrow toggles by itself; before the first message there is none.
    #expect(click(60, 270) == nil && click(60, 270, toggle: nil) == true)
    // The title bar, and a sheet, popover or palette above the page.
    #expect(click(400, 720) == nil)
    #expect(click(400, 40, covered: true) == nil && click(400, 500, covered: true) == nil)
}

@Test func escapeClosesOnlyAnOpenUncoveredPanel() {
    #expect(CoordinatorPanelFocus.escapeCollapses(expanded: true, covered: false, editingText: false))
    #expect(!CoordinatorPanelFocus.escapeCollapses(expanded: false, covered: false, editingText: false))
    #expect(!CoordinatorPanelFocus.escapeCollapses(expanded: true, covered: true, editingText: false))
    #expect(!CoordinatorPanelFocus.escapeCollapses(expanded: true, covered: false, editingText: true))
}

@Test @MainActor func aCollapsedPanelKeepsTheDraftTheReplyAndTheConversation() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    let chat = try #require(coordinator.chat)
    let image = fixture.root.appendingPathComponent("shot.png")
    try Data().write(to: image)
    let draft = "Look at \(image.path) "
    coordinator.composer.text = draft
    let images = coordinator.composer.images
    #expect(images.count == 1)
    coordinator.isExpanded = true

    _ = NSApplication.shared
    let host = NSHostingView(rootView: VStack(spacing: 0) {
        Color.clear
        OverviewCoordinatorView(model: model, coordinator: coordinator, pageHeight: 700, contentWidth: 760)
    })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    func find<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
        (view as? View) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }
    #expect(await fixture.eventually { host.layoutSubtreeIfNeeded(); return find(TranscriptScrollView.self, in: host)?.frame.height ?? 0 > 0 })
    let conversation = try #require(find(TranscriptScrollView.self, in: host)), size = conversation.frame.size
    let field = try #require(find(ComposerTextView.self, in: host))
    #expect(conversation.fillsWidth && size.width == 752)
    let middle = NSPoint(x: 400, y: conversation.convert(conversation.bounds, to: nil).midY)
    func hit() -> NSView? { host.hitTest(host.superview?.convert(middle, from: nil) ?? middle) }
    #expect(hit()?.isDescendant(of: conversation) == true)
    window.makeFirstResponder(field)

    coordinator.isExpanded = false
    #expect(await fixture.eventually { host.layoutSubtreeIfNeeded(); return window.firstResponder !== field && conversation.transcript.visibleRect.isEmpty })
    // The same view at the same size, and what is behind it gets the clicks.
    #expect(find(TranscriptScrollView.self, in: host) === conversation && conversation.frame.size == size)
    #expect(hit()?.isDescendant(of: conversation) != true)
    #expect(TranscriptScrollView.findTarget(in: window) !== conversation)
    #expect(coordinator.composer.text == draft && coordinator.composer.images == images && field.string == draft)
    #expect(model.isBusy(threadID: chat.id))

    // The reply arrives unread and leaves the panel closed.
    try fixture.endTurn()
    #expect(!coordinator.isExpanded && coordinator.composer.text == draft)
}

@Test @MainActor func thePageMovesWithThePanelInEveryFrame() async throws {
    let fixture = try await CoordinatorFixture(), coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("One")
    coordinator.isExpanded = false
    _ = NSApplication.shared
    let page = NSView()
    struct Page: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }
    let host = NSHostingView(rootView: VStack(spacing: 0) {
        Page(view: page)
        OverviewCoordinatorView(model: fixture.model, coordinator: coordinator, pageHeight: 700, contentWidth: 760)
    })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    window.orderBack(nil); defer { window.orderOut(nil) }
    func find(_ view: NSView) -> TranscriptScrollView? { (view as? TranscriptScrollView) ?? view.subviews.lazy.compactMap(find).first }
    #expect(await fixture.eventually { host.layoutSubtreeIfNeeded(); return find(host)?.frame.height ?? 0 > 0 && page.frame.height > 0 })
    let conversation = try #require(find(host))
    // The first layout is over when nothing moves any more.
    var last = (CGSize.zero, CGFloat.zero), quiet = 0
    let laidOut = await fixture.eventually {
        let now = (conversation.frame.size, page.frame.height)
        quiet = now == last ? quiet + 1 : 0; last = now
        return quiet >= 20
    }
    #expect(laidOut)
    let size = conversation.frame.size, closed = page.frame.height
    for open in [true, false] {
        coordinator.isExpanded = open
        quiet = 0
        let settled = await fixture.eventually {
            // What the page gives up is what the conversation shows.
            #expect(abs(closed - page.frame.height - conversation.visibleRect.height) <= 2)
            #expect(conversation.frame.size == size)
            quiet = abs(closed - page.frame.height - (open ? size.height : 0)) <= 1 ? quiet + 1 : 0
            return quiet >= 20
        }
        #expect(settled)
        #expect(abs(closed - page.frame.height - (open ? size.height : 0)) <= 1)
    }
    // The open panel takes 80% of the page.
    #expect(abs(closed - size.height - 140) <= 4)
}

@Test @MainActor func windowEventsOpenAndCloseThePanel() async throws {
    let fixture = try await CoordinatorFixture(), coordinator = fixture.coordinator; defer { fixture.remove() }
    _ = NSApplication.shared
    // Reports the state SwiftUI has rendered.
    struct Page: View {
        @ObservedObject var coordinator: OverviewCoordinator
        let rendered: (Bool) -> Void
        var body: some View { Color.clear.onChange(of: coordinator.isExpanded, initial: true) { rendered(coordinator.isExpanded) } }
    }
    var rendered: Bool?
    let host = NSHostingView(rootView: VStack(spacing: 0) {
        Page(coordinator: coordinator) { rendered = $0 }
        OverviewCoordinatorView(model: fixture.model, coordinator: coordinator, pageHeight: 700, contentWidth: 760)
    })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    host.layoutSubtreeIfNeeded()
    func click(_ x: CGFloat, _ y: CGFloat) throws {
        NSApp.sendEvent(try #require(NSEvent.mouseEvent(with: .leftMouseDown, location: NSPoint(x: x, y: y), modifierFlags: [], timestamp: 0,
                                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
    }
    func find(_ view: NSView) -> ComposerTextView? { (view as? ComposerTextView) ?? view.subviews.lazy.compactMap(find).first }
    let field = try #require(find(host))
    // The panel's edge beside the field, then the page. There is no chat yet, so the panel has no header.
    try click(5, 5)
    // The next click closes the panel, and SwiftUI gives up the focus only for a panel it has rendered open.
    #expect(await fixture.eventually { host.layoutSubtreeIfNeeded(); return coordinator.isExpanded && rendered == true })
    window.makeFirstResponder(field)
    try click(400, 600)
    #expect(await fixture.eventually { !coordinator.isExpanded && window.firstResponder !== field })

    // SwiftUI reports a change only between rendered states.
    func open() async -> Bool {
        coordinator.isExpanded = true
        return await fixture.eventually { host.layoutSubtreeIfNeeded(); return rendered == true }
    }
    #expect(await open())
    window.makeFirstResponder(field)
    field.cancelOperation(nil)
    #expect(!coordinator.isExpanded)
    #expect(await fixture.eventually { window.firstResponder !== field })
    #expect(await open())
    NSApp.sendEvent(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
    #expect(!coordinator.isExpanded)
}

@Test @MainActor func aCollapsingPanelTakesTheFocusOnlyFromItsOwnField() async throws {
    let fixture = try await CoordinatorFixture(), coordinator = fixture.coordinator; defer { fixture.remove() }
    _ = NSApplication.shared
    struct Page: View {
        @ObservedObject var coordinator: OverviewCoordinator
        let rendered: (Bool) -> Void
        var body: some View { Color.clear.onChange(of: coordinator.isExpanded, initial: true) { rendered(coordinator.isExpanded) } }
    }
    var rendered: Bool?
    let host = NSHostingView(rootView: VStack(spacing: 0) {
        Page(coordinator: coordinator) { rendered = $0 }
        OverviewCoordinatorView(model: fixture.model, coordinator: coordinator, pageHeight: 700, contentWidth: 760)
    })
    // The page has a message field of its own above the panel.
    let content = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 700)), other = ComposerTextView(frame: NSRect(x: 100, y: 600, width: 300, height: 40))
    host.frame = content.bounds
    content.addSubview(host); content.addSubview(other)
    let window = NSWindow(contentRect: content.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = content
    host.layoutSubtreeIfNeeded()
    func find(_ view: NSView) -> ComposerTextView? { (view as? ComposerTextView) ?? view.subviews.lazy.compactMap(find).first }
    let field = try #require(find(host))
    func collapse(from responder: NSView) async -> Bool {
        coordinator.isExpanded = true
        guard await fixture.eventually({ host.layoutSubtreeIfNeeded(); return rendered == true }) else { return false }
        window.makeFirstResponder(responder)
        coordinator.isExpanded = false
        return await fixture.eventually { host.layoutSubtreeIfNeeded(); return rendered == false }
    }
    #expect(await collapse(from: other))
    try await Task.sleep(for: .milliseconds(50))
    #expect(window.firstResponder === other)
    #expect(await collapse(from: field))
    #expect(await fixture.eventually { window.firstResponder !== field })
}

@Test @MainActor func theCoordinatorTextFillsItsWidth() throws {
    let scroll = TranscriptScrollView()
    scroll.frame = NSRect(x: 0, y: 0, width: 1080, height: 500)
    scroll.update(items: (1...3).flatMap { [TranscriptItem(id: "u\($0)", kind: "user", text: "Question"), TranscriptItem(id: "a\($0)", kind: "assistant", text: "Answer")] },
                  conversationID: "width", followOutput: false)
    let container = try #require(scroll.transcript.textContainer)
    scroll.layoutSubtreeIfNeeded()
    #expect(container.size.width == TranscriptScrollView.readableWidth && scroll.transcript.textContainerInset == NSSize(width: 160, height: 24))
    #expect(!scroll.minimap.isHidden)
    scroll.fillsWidth = true
    scroll.layoutSubtreeIfNeeded()
    #expect(container.size.width == scroll.contentView.bounds.width && scroll.transcript.textContainerInset == NSSize(width: 0, height: 12))
    #expect(scroll.minimap.isHidden)
    #expect((scroll.transcript.layoutManager as? BubbleLayoutManager)?.isOnPanel == true)
}

@Test @MainActor func theCoordinatorComposerTextUsesFullFieldWidth() async throws {
    let fixture = try await CoordinatorFixture(), coordinator = fixture.coordinator; defer { fixture.remove() }
    let longDraft = "Запусти ещё одну задачу в Switchboard: проверь ширину поля ввода координатора, чтобы длинный текст использовал всю внутреннюю ширину поля на любой ширине окна и не оставлял пустую правую треть рядом с выбором модели."
    coordinator.composer.text = longDraft
    coordinator.isExpanded = false
    _ = NSApplication.shared

    let host = NSHostingView(rootView: VStack(spacing: 0) {
        Spacer(minLength: 0)
        OverviewCoordinatorView(model: fixture.model, coordinator: coordinator, pageHeight: 700, contentWidth: 920)
    })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    window.orderBack(nil); defer { window.orderOut(nil) }

    func findText(_ view: NSView) -> ComposerTextView? {
        (view as? ComposerTextView) ?? view.subviews.lazy.compactMap(findText).first
    }
    #expect(await fixture.eventually {
        host.layoutSubtreeIfNeeded()
        return (findText(host)?.enclosingScrollView?.frame.width ?? 0) > 850
    })
    let field = try #require(findText(host))
    let scroll = try #require(field.enclosingScrollView)
    let container = try #require(field.textContainer)
    let layout = try #require(field.layoutManager)
    // MessageComposer has 11 pt horizontal padding on each side inside the 920 pt field -> ~898 pt.
    let wideWidth = scroll.frame.width
    #expect(wideWidth >= 890 && wideWidth <= 905, "expected full inner field width (~898), got \(wideWidth)")
    #expect(abs(container.size.width - scroll.contentView.bounds.width) <= 1)
    layout.ensureLayout(for: container)
    let wideTextHeight = layout.usedRect(for: container).height

    if let dir = ProcessInfo.processInfo.environment["SWITCHBOARD_LAYOUT_SNAPSHOT_DIR"] {
        let folder = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        host.layoutSubtreeIfNeeded()
        if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds),
           let png = { host.cacheDisplay(in: host.bounds, to: bitmap); return bitmap.representation(using: .png, properties: [:]) }() {
            try png.write(to: folder.appendingPathComponent("coordinator-composer-\(L10n.language.rawValue).png"))
        }
    }

    // Live window width reduction: the text container narrows with the field and wraps into more lines.
    window.setContentSize(NSSize(width: 640, height: 700))
    #expect(await fixture.eventually {
        host.layoutSubtreeIfNeeded()
        return abs(scroll.frame.width - (640 - 48 - 22)) <= 6
    })
    #expect(abs(container.size.width - scroll.contentView.bounds.width) <= 1)
    layout.ensureLayout(for: container)
    let narrowTextHeight = layout.usedRect(for: container).height
    #expect(narrowTextHeight > wideTextHeight, "expected more wrapped lines when narrowed (\(narrowTextHeight) <= \(wideTextHeight))")

    // Project Overview page keeps the same full-width field.
    fixture.model.attentionState.overviewProjectID = fixture.project.id
    #expect(await fixture.eventually {
        host.layoutSubtreeIfNeeded()
        return abs(scroll.frame.width - (640 - 48 - 22)) <= 6
    })
}

@Test @MainActor func theExpandedCoordinatorPanelAcceptsDropsAcrossItsFullAreaWithoutBlockingClicks() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    model.handoffProposalDirectory = fixture.root.appendingPathComponent("proposals")
    await fixture.say("One")
    let chat = try #require(coordinator.chat)
    try HandoffProposalInbox.write(HandoffProposal(id: "card", sourceChatID: chat.id, targetProjectID: fixture.project.id, targetProjectName: "Shop",
                                                   title: "Next", prompt: "Do it"), directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()
    coordinator.isExpanded = true
    _ = NSApplication.shared

    let host = NSHostingView(rootView: VStack(spacing: 0) {
        Spacer(minLength: 0)
        OverviewCoordinatorView(model: model, coordinator: coordinator, pageHeight: 900, contentWidth: 760)
    })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    window.orderBack(nil); defer { window.orderOut(nil) }

    func allViews(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(allViews) }
    func find<V: NSView>(_ type: V.Type) -> V? { allViews(host).compactMap { $0 as? V }.first }
    func panelDropTargets() -> [NSView] {
        allViews(host).filter { !$0.registeredDraggedTypes.isEmpty && !($0 is ComposerTextView) }
    }

    #expect(await fixture.eventually {
        host.layoutSubtreeIfNeeded()
        guard let transcript = find(TranscriptScrollView.self), let composer = find(ComposerTextView.self) else { return false }
        let transcriptFrame = transcript.convert(transcript.bounds, to: host)
        let composerFrame = composer.convert(composer.bounds, to: host)
        return transcriptFrame.height > 100 && composerFrame.height > 10 && !panelDropTargets().isEmpty
    })

    let transcript = try #require(find(TranscriptScrollView.self))
    let composer = try #require(find(ComposerTextView.self))
    let dropTarget = try #require(panelDropTargets().max { $0.bounds.height < $1.bounds.height })
    let dropFrame = dropTarget.convert(dropTarget.bounds, to: host)
    let transcriptFrame = transcript.convert(transcript.bounds, to: host)
    let composerFrame = composer.convert(composer.bounds, to: host)

    // The panel's drop target covers top (above transcript/header), middle (transcript & handoff card), and bottom (composer).
    #expect(dropFrame.contains(NSPoint(x: dropFrame.midX, y: dropFrame.maxY - 12)))
    #expect(dropFrame.contains(NSPoint(x: transcriptFrame.midX, y: transcriptFrame.midY)))
    #expect(dropFrame.contains(NSPoint(x: composerFrame.midX, y: composerFrame.midY)))
    #expect(dropFrame.height >= transcriptFrame.height + composerFrame.height)

    // Read-only transcript must not register for dragged types (otherwise AppKit stops drags before the panel target).
    #expect(transcript.registeredDraggedTypes.isEmpty && transcript.transcript.registeredDraggedTypes.isEmpty)
    // Selection, clicks and scrolling remain active; no invisible overlay blocks hit-testing.
    #expect(transcript.transcript.isSelectable && transcript.hasVerticalScroller)
    func hit(atCenterOf view: NSView) -> NSView? {
        host.hitTest(view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: host.superview))
    }
    let transcriptHit = hit(atCenterOf: transcript)
    #expect(transcriptHit != nil && (transcriptHit === transcript || transcriptHit?.isDescendant(of: transcript) == true))
    let composerHit = hit(atCenterOf: composer)
    #expect(composerHit != nil && (composerHit === composer || composerHit?.isDescendant(of: composer) == true))

    // Collapsed panel keeps its visible bar as a drop target and leaves the composer clickable.
    coordinator.isExpanded = false
    #expect(await fixture.eventually {
        host.layoutSubtreeIfNeeded()
        return dropTarget.convert(dropTarget.bounds, to: host).height < dropFrame.height - 80
    })
    let collapsedDropFrame = dropTarget.convert(dropTarget.bounds, to: host)
    let collapsedComposerFrame = composer.convert(composer.bounds, to: host)
    #expect(collapsedDropFrame.contains(NSPoint(x: collapsedComposerFrame.midX, y: collapsedComposerFrame.midY)))
    let collapsedComposerHit = hit(atCenterOf: composer)
    #expect(collapsedComposerHit != nil && (collapsedComposerHit === composer || collapsedComposerHit?.isDescendant(of: composer) == true))
}

@Test @MainActor func coordinatorPanelDropHandlesMultipleUnsupportedTemporaryAndCoveredStates() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("Working")
    let chat = try #require(coordinator.chat)
    #expect(model.isBusy(threadID: chat.id))
    let sentBefore = await fixture.agent.submitted.count

    // Use non-temporary repo files so `DroppedFiles.preserving` keeps their original paths.
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let existingImage = repo.appendingPathComponent("Web/public/icon-192.png").standardizedFileURL
    let secondImage = repo.appendingPathComponent("Web/public/icon-512.png").standardizedFileURL
    let unsupported = repo.appendingPathComponent("Web/public/manifest.webmanifest").standardizedFileURL

    // Existing text and attachment stay when more files (including non-image files) are dropped while working.
    coordinator.composer.text = "Keep this [\(existingImage.path)]"
    coordinator.addDroppedFiles([secondImage, unsupported])
    #expect(coordinator.composer.text == "Keep this [\(existingImage.path)] [\(secondImage.path)]\n\(unsupported.path)")
    #expect(coordinator.composer.images == [existingImage, secondImage])
    #expect(coordinator.composerFocusRequest != nil)
    #expect(await fixture.agent.submitted.count == sentBefore)

    // Non-file URLs are ignored without touching the draft.
    let beforeIgnored = coordinator.composer.text
    coordinator.addDroppedFiles([try #require(URL(string: "https://example.com/image.png"))])
    #expect(coordinator.composer.text == beforeIgnored)

    // Temporary screenshot thumbnail is copied before the source deletes it.
    let tempShot = FileManager.default.temporaryDirectory.appendingPathComponent("NSIRD_screencaptureui_\(UUID().uuidString).png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: tempShot)
    coordinator.addDroppedFiles([tempShot])
    try? FileManager.default.removeItem(at: tempShot)
    let preserved = try #require(coordinator.composer.images.last)
    defer { try? FileManager.default.removeItem(at: preserved.deletingLastPathComponent()) }
    #expect(preserved != tempShot.standardizedFileURL && FileManager.default.fileExists(atPath: preserved.path))

    // ChatFileDrop evaluates its covered guard live.
    var covered = false
    var targeted = false
    let delegate = ChatFileDrop(enabled: !covered, targeted: Binding(get: { targeted }, set: { targeted = $0 })) { _ in }
    #expect(delegate.isEnabled())
    covered = true
    #expect(!delegate.isEnabled())
}

/// The split view measures a column at zero width, where an unbounded text is thousands of points tall. The panel takes 80% of the
/// page, so a page that followed that height pushed the panel's field and the page's top out of the window (Daniil, 2026-12-25).
/// The card's bounded scroll must also stay inflexible in `OverviewView`'s `VStack`, or the top `ScrollView` splits the window 50/50
/// and crushes the card to zero height (Daniil, 2026-12-25).
@Test(arguments: [1000, 850, 620] as [CGFloat]) @MainActor func aCardWithAWarningKeepsThePageInsideTheWindow(height: CGFloat) async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    model.handoffProposalDirectory = fixture.root.appendingPathComponent("proposals")
    await fixture.say("One")
    let chat = try #require(coordinator.chat)
    try fixture.endTurn()
    fixture.beginUserTurn()
    let other = Chat(id: "other", projectID: fixture.project.id, title: "Coordinator chat management design", model: "")
    model.state.chats.append(other)
    model.runs[other.id] = ChatRunState(running: true)
    try HandoffProposalInbox.write(HandoffProposal(id: "card", sourceChatID: chat.id, targetProjectID: fixture.project.id, targetProjectName: "Shop",
                                                   title: "Next", prompt: "Do it"), directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()
    #expect(model.handoffParallelEditConflict(projectID: fixture.project.id, sourceChatID: chat.id, useWorktree: false) != nil)
    coordinator.isExpanded = true

    _ = NSApplication.shared
    var pageHeight: CGFloat = 0
    let host = NSHostingView(rootView: NavigationSplitView { SplitColumn { Color.clear } } detail: {
        SplitColumn(minimumHeight: 320) { OverviewView(model: model).onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 } }
    })
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: height), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    window.orderBack(nil); defer { window.orderOut(nil) }
    func field(_ view: NSView) -> ComposerTextView? { (view as? ComposerTextView) ?? view.subviews.lazy.compactMap(field).first }
    func promptEditor(_ view: NSView) -> NSTextView? {
        if let tv = view as? NSTextView, !(tv is ComposerTextView), tv.isEditable, tv.string == "Do it" { return tv }
        for child in view.subviews { if let found = promptEditor(child) { return found } }
        return nil
    }
    #expect(await fixture.eventually { host.layoutSubtreeIfNeeded(); return pageHeight > 0 && field(host) != nil && promptEditor(host) != nil })
    for expanded in [true, false] {
        coordinator.isExpanded = expanded
        // A growing page takes several layouts to show.
        for _ in 0..<30 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(10)) }
        // The split view adds the title bar to the content.
        #expect(host.frame.height < height + 50 && pageHeight <= host.frame.height, "height \(height) expanded \(expanded): window \(host.frame.height), page \(pageHeight)")
        let composer = try #require(field(host))
        #expect(host.bounds.contains(composer.convert(composer.bounds, to: host)), "height \(height) expanded \(expanded): composer outside \(host.bounds)")
        // The card's prompt editor must be genuinely visible inside the window, not crushed to ~0 pt by the top ScrollView.
        let prompt = try #require(promptEditor(host))
        let promptFrame = prompt.convert(prompt.visibleRect, to: host)
        #expect(promptFrame.height >= 40, "height \(height) expanded \(expanded): card prompt was crushed: \(promptFrame)")
        #expect(host.bounds.contains(promptFrame), "height \(height) expanded \(expanded): card prompt \(promptFrame) outside \(host.bounds)")
    }
}

/// Opening the coordinator chat panel in Overview while top chrome (a category's header) is visible above its cards
/// must never shift the panel downward or clip the bottom half of the message composer off-screen (Daniil, 2026-12-27).
@Test(.serialized, arguments: [900, 720, 620] as [CGFloat]) @MainActor
func openingCoordinatorWithIncidentsKeepsComposerInsideWindow(height: CGFloat) async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    await fixture.say("Check status")
    try fixture.endTurn()
    fixture.beginUserTurn()

    // Open incidents have no list on Overview; the messages fill a category page below its header.
    for index in 1...3 {
        let accepted = model.autonomyIntake.collect(.diagnosticError, .p1, code: "overview-clip-\(index)")
        #expect(accepted)
    }
    await model.autonomyIntake.settle()
    #expect(model.autonomyIntake.incidents.count == 3)
    model.attention.items = (1...3).map { AttentionItem(kind: .blocker, text: "Blocker \($0)", jobID: nil, jobName: "Nightly", runID: nil, threadID: nil, now: Date()) }
    model.openAttention(tab: .category(.attention))

    _ = NSApplication.shared
    var pageHeight: CGFloat = 0
    let rootView = NavigationSplitView { SplitColumn { Color.clear } } detail: {
        SplitColumn(minimumHeight: 320) {
            OverviewView(model: model)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pageHeight = $0 }
        }
    }.transaction { $0.disablesAnimations = true }
    let host = NSHostingView(rootView: rootView)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: height),
                          styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host

    func flushLayout() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        CATransaction.flush()
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
    }
    func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let hit = view as? T { return hit }
        for child in view.subviews {
            if let hit = find(type, in: child) { return hit }
        }
        return nil
    }

    #expect(await fixture.eventually { flushLayout(); return pageHeight > 0 && find(ComposerTextView.self, in: host) != nil })
    for expanded in [false, true, false, true] {
        coordinator.isExpanded = expanded
        for _ in 0..<25 { flushLayout(); try await Task.sleep(for: .milliseconds(10)) }
        let composer = try #require(find(ComposerTextView.self, in: host))
        let composerFrame = composer.convert(composer.bounds, to: host)
        let visible = host.bounds
        #expect(host.frame.height < height + 50 && pageHeight <= host.frame.height,
                "height \(height) expanded \(expanded): host \(host.frame.height), page \(pageHeight)")
        #expect(visible.contains(composerFrame),
                "height \(height) expanded \(expanded): composer \(composerFrame) clipped outside \(visible)")
        // Leave room below the text view for the composer's bottom controls (model chip, dictation, send button) and padding.
        let bottomClearance = host.isFlipped ? (visible.maxY - composerFrame.maxY) : (composerFrame.minY - visible.minY)
        #expect(bottomClearance >= 30,
                "height \(height) expanded \(expanded): bottom composer bar clipped (clearance \(bottomClearance) pt, frame \(composerFrame), bounds \(visible))")
        if expanded {
            let transcript = try #require(find(TranscriptScrollView.self, in: host))
            let transcriptFrame = transcript.convert(transcript.bounds, to: host)
            #expect(transcriptFrame.height >= 120,
                    "height \(height): expanded coordinator conversation too small: \(transcriptFrame)")
            #expect(visible.insetBy(dx: -1, dy: -1).contains(transcriptFrame),
                    "height \(height): conversation \(transcriptFrame) outside \(visible)")
        }
    }
}

@Test func handoffCardOpenAfterLaunchDecision() {
    #expect(HandoffProposalCard.shouldOpenChatAfterLaunch(remainingCount: 1))
    #expect(HandoffProposalCard.shouldOpenChatAfterLaunch(remainingCount: 0))
    #expect(!HandoffProposalCard.shouldOpenChatAfterLaunch(remainingCount: 2))
    #expect(HandoffProposalCard.shouldOpenChatAfterLaunch(remainingCount: 2, countdownOpensChat: true))
    #expect(!HandoffProposalCard.shouldOpenChatAfterLaunch(remainingCount: 2, countdownOpensChat: false))
}

@Test @MainActor func launchingAHandoffCardFromTheCoordinatorOpensTheNewChat() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    model.handoffProposalDirectory = fixture.root.appendingPathComponent("proposals")
    let otherDir = fixture.root.appendingPathComponent("OtherApp")
    try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
    let otherProject = Project(path: otherDir.path)
    model.state.projects.append(otherProject)

    await fixture.say("Start")
    let coordChat = try #require(coordinator.chat)
    try fixture.endTurn()
    fixture.beginUserTurn()
    let sentBefore = await fixture.agent.submitted.count

    // Unsent text in the coordinator composer survives launching a card.
    coordinator.composer.text = "Follow-up note"
    coordinator.isExpanded = false

    // 1. Single card targeting another project from a collapsed coordinator opens the new chat at once.
    let crossCard = HandoffProposal(id: "cross-card", sourceChatID: coordChat.id, targetProjectID: otherProject.id,
                                    targetProjectName: otherProject.name, title: "Cross task", prompt: "Do cross work")
    try HandoffProposalInbox.write(crossCard, directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()
    await HandoffProposalCard(model: model, proposal: crossCard, remainingCount: 1).launch()

    let crossChat = try #require(model.state.chats.first { $0.title == "Cross task" }, "\(model.error ?? "")")
    #expect(!model.showingAttention)
    #expect(model.chatID == crossChat.id && model.projectID == otherProject.id)
    #expect(coordinator.composer.text == "Follow-up note")
    #expect(await fixture.agent.submitted.count == sentBefore + 1)
    #expect(model.overviewBack == .overview)

    // Back returns to Overview with the coordinator draft intact.
    model.goBackInOverview()
    #expect(model.showingAttention && coordinator.composer.text == "Follow-up note")

    // 2. Same-project card from an expanded coordinator opens the new chat; parent pill returns to the coordinator.
    coordinator.isExpanded = true
    let sameCard = HandoffProposal(id: "same-card", sourceChatID: coordChat.id, targetProjectID: fixture.project.id,
                                   targetProjectName: fixture.project.name, title: "Same task", prompt: "Do local work")
    try HandoffProposalInbox.write(sameCard, directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()
    await HandoffProposalCard(model: model, proposal: sameCard, remainingCount: 1).launch()

    let sameChat = try #require(model.state.chats.first { $0.title == "Same task" }, "\(model.error ?? "")")
    #expect(!model.showingAttention && model.chatID == sameChat.id && model.projectID == fixture.project.id)
    #expect(await fixture.agent.submitted.count == sentBefore + 2)
    #expect(model.handoffParentChat(for: sameChat)?.id == coordChat.id)

    await model.openChat(coordChat)
    #expect(model.showingAttention && coordinator.isExpanded && coordinator.composer.text == "Follow-up note")

    // 3. Failed launch (worktree creation in a non-git folder) stays in the coordinator and shows an error.
    let badCard = HandoffProposal(id: "bad-card", sourceChatID: coordChat.id, targetProjectID: fixture.project.id,
                                  targetProjectName: fixture.project.name, title: "Broken", prompt: "Should fail", useWorktree: true)
    try HandoffProposalInbox.write(badCard, directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()
    model.error = nil
    await HandoffProposalCard(model: model, proposal: badCard, remainingCount: 1).launch()

    #expect(model.showingAttention && model.error != nil)
    #expect(!model.state.chats.contains { $0.title == "Broken" })
    #expect(await fixture.agent.submitted.count == sentBefore + 2)
}

@Test @MainActor func launchingPlanStepAndMultipleCardsFromTheCoordinator() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model, coordinator = fixture.coordinator; defer { fixture.remove() }
    model.handoffProposalDirectory = fixture.root.appendingPathComponent("proposals")
    model.handoffPlansDirectory = fixture.root.appendingPathComponent("plans")
    await fixture.say("Plan")
    let coordChat = try #require(coordinator.chat)
    try fixture.endTurn()
    fixture.beginUserTurn()
    let sentBefore = await fixture.agent.submitted.count

    // 1. Plan step 1 launched from the coordinator opens the step 1 chat immediately.
    try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
    let plan = HandoffPlan(
        sourceChatID: coordChat.id, title: "Two steps",
        steps: [
            HandoffPlanStep(id: "step-1", title: "Step 1", targetProjectID: fixture.project.id, targetProjectName: fixture.project.name, prompt: "First step", status: .staged),
            HandoffPlanStep(id: "step-2", title: "Step 2", targetProjectID: fixture.project.id, targetProjectName: fixture.project.name, prompt: "Second step", status: .pending),
        ]
    )
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))
    #expect(!HandoffPlanControl().autoAdvanceOpenChat)
    let step1ProposalID = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: "step-1")
    let step1Card = HandoffProposal(id: step1ProposalID, sourceChatID: coordChat.id, targetProjectID: fixture.project.id,
                                    targetProjectName: fixture.project.name, title: "Step 1", prompt: "First step",
                                    planID: plan.id, stepID: "step-1", stepPosition: 1, totalSteps: 2)
    try HandoffProposalInbox.write(step1Card, directory: model.handoffProposalDirectory)
    await model.refreshHandoffPlansAsync()
    await model.refreshHandoffProposalsAsync()

    await HandoffProposalCard(model: model, proposal: step1Card, remainingCount: 1).launch()
    let step1Chat = try #require(model.state.chats.first { $0.handoffPlanRef == HandoffPlanRef(planID: plan.id, stepID: "step-1") }, "\(model.error ?? "")")
    #expect(!model.showingAttention && model.chatID == step1Chat.id)
    #expect(await fixture.agent.submitted.count == sentBefore + 1)

    // 2. Return to Overview: launching two cards one after another stays until the last card, then opens it.
    model.goBackInOverview()
    #expect(model.showingAttention)
    let cardA = HandoffProposal(id: "seq-a", sourceChatID: coordChat.id, targetProjectID: fixture.project.id,
                                targetProjectName: fixture.project.name, title: "Card A", prompt: "Prompt A")
    let cardB = HandoffProposal(id: "seq-b", sourceChatID: coordChat.id, targetProjectID: fixture.project.id,
                                targetProjectName: fixture.project.name, title: "Card B", prompt: "Prompt B")
    try HandoffProposalInbox.write(cardA, directory: model.handoffProposalDirectory)
    try HandoffProposalInbox.write(cardB, directory: model.handoffProposalDirectory)
    await model.refreshHandoffProposalsAsync()

    await HandoffProposalCard(model: model, proposal: cardA, remainingCount: 2).launch()
    #expect(model.showingAttention)
    #expect(model.state.chats.contains { $0.title == "Card A" })
    #expect(await fixture.agent.submitted.count == sentBefore + 2)

    await HandoffProposalCard(model: model, proposal: cardB, remainingCount: 1).launch()
    let chatB = try #require(model.state.chats.first { $0.title == "Card B" })
    #expect(!model.showingAttention && model.chatID == chatB.id)
    #expect(await fixture.agent.submitted.count == sentBefore + 3)
}
