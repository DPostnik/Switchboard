import AgentContract
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import ContextCore
@testable import ContextDesk
@testable import ContextTranscript

@MainActor private struct CoordinatorFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("coordinator-\(UUID().uuidString)")
    let connection = AgentIntegrationFactory.antigravityProfile.connection
    let agent: PlanModelTestAgent
    /// The other installed provider.
    let claude = PlanModelTestAgent(connection: .appClaude, models: [])
    let model: DeskModel
    let project: Project
    var coordinator: OverviewCoordinator { model.coordinator }

    init(claudeReady: Bool = true) async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Shop"), withIntermediateDirectories: true)
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        agent = PlanModelTestAgent(connection: connection, models: [
            AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium", "high"]),
            AgentModelInfo(id: "gemini-4-flash", displayName: "Gemini 4 Flash", defaultEffort: "low", efforts: ["low", "medium"])])
        let home = root.appendingPathComponent("antigravity")
        project = Project(path: root.appendingPathComponent("Shop").path)
        model = DeskModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil),
                     AgentRegistration(profile: AgentIntegrationFactory.claudeProfile, integration: claude, home: home, generationHome: home, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.state.projects = [project]
        model.state.browserEnabled = false
        model.state.defaultConnection = connection
        await model.connect(connection)
        if claudeReady { await model.connect(.appClaude) }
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
        #expect(note.contains("model") && note.contains("effort") && note.contains("neon") && note.contains("selection_issue"))
        let both = CoordinatorNote.applying(note, to: ChatJobNote.applying(ChatJobNote.englishClosed(done: true), to: "Fix it"))
        #expect(TranscriptItem(id: "1", kind: "user", text: both).text == "Fix it")
    }
    #expect(TranscriptItem(id: "1", kind: "assistant", text: CoordinatorNote.applying(CoordinatorNote.english(project: nil), to: "Quote")).text != "Quote")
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

@Test @MainActor func theCoordinatorKeepsItsRoleAndGetsNoCodingWorker() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.say("One")
    try fixture.endTurn()
    let chat = try #require(fixture.coordinator.chat)
    await model.openChat(chat)
    #expect(model.chatID == chat.id)
    model.selectRole(AgentRoleID.fullOperator)
    RoleAddOn.allCases.forEach(model.toggleAddOn)
    #expect(model.chat(chat.id)?.roleID == nil && model.chat(chat.id)?.inheritsProjectRole == true && model.chat(chat.id)?.roleAddOns == nil)
    #expect(model.remoteSettings(chat, project: fixture.project).roles?.count == 1)
    // Its own page changes the same choice.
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

// MARK: Archive on request

private extension CoordinatorFixture {
    /// A coordinator that has answered, and an idle chat of the project. The inboxes are the test's own.
    func archiveSetup() async throws -> Chat {
        model.handoffPlansDirectory = root.appendingPathComponent("plans")
        model.handoffProposalDirectory = root.appendingPathComponent("proposals")
        model.chatArchiveDirectory = root.appendingPathComponent("archive")
        await say("Archive the login chat")
        try endTurn()
        let chat = Chat(session: .init(connection: connection, nativeID: "login"), projectID: project.id, title: "Login", model: "gemini-4-neon")
        model.state.chats.append(chat)
        return chat
    }
    func ask(_ chat: String, archived: Bool = true, allowPlan: Bool = false, from source: String? = nil) async -> ChatArchiveReply {
        await model.answerChatArchive(ChatArchiveRequest(id: UUID().uuidString, sourceChatID: source ?? coordinator.chat?.id ?? "", chatID: chat,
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
    func has(_ id: String, scheduled: Bool = false) throws -> Bool {
        ChatDirectory.Capabilities.from(serverArguments: try #require(model.chatDirectoryArguments(for: id, scheduled: scheduled, script: script))).chatArchive
    }
    #expect(try has(own.id) && !has(own.id, scheduled: true) && !has(chat.id))

    // Codex fixes the tools when it creates the session, before the chat exists.
    let role = own.resolvedRole(in: fixture.project, catalog: model.roleCatalog)
    let permissions = role.profile(for: fixture.project, addOns: own.resolvedAddOns(in: fixture.project), sharedRoots: model.sharedRoots)
    func initial(coordinator: Bool) -> [String]? {
        model.initialChatDirectoryArguments(id: own.id, agent: fixture.connection, projectPath: fixture.project.path, projectName: fixture.project.name,
                                            permissions: permissions, roleID: role.id, coordinator: coordinator, script: script)
    }
    #expect(initial(coordinator: true) == model.chatDirectoryArguments(for: own.id, script: script))
    #expect(initial(coordinator: false)?.contains(ChatDirectory.Flag.chatArchive) == false)
}

@Test @MainActor func archiveRequestsAreTakenOnceAndAnswered() async throws {
    let fixture = try await CoordinatorFixture(), model = fixture.model; defer { fixture.remove() }
    let chat = try await fixture.archiveSetup(), folder = model.chatArchiveDirectory
    let source = try #require(fixture.coordinator.chat).id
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

// MARK: Panel

@Test func clicksOpenThePanelInsideAndCloseItOutside() {
    let panel = CGRect(x: 0, y: 0, width: 800, height: 300), toggle = CGRect(x: 24, y: 260, width: 120, height: 20)
    let content = CGRect(x: 0, y: 0, width: 800, height: 700)
    func click(_ x: CGFloat, _ y: CGFloat, covered: Bool = false, toggle: CGRect? = toggle) -> Bool? {
        CoordinatorPanelFocus.expanded(afterClickAt: CGPoint(x: x, y: y), panel: panel, toggle: toggle, content: content, covered: covered)
    }
    #expect(click(400, 40) == true && click(400, 500) == false)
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
    try await Task.sleep(for: .milliseconds(300))
    let size = conversation.frame.size, closed = page.frame.height
    for open in [true, false] {
        coordinator.isExpanded = open
        for _ in 0..<95 {
            try await Task.sleep(for: .milliseconds(10))
            // What the page gives up is what the conversation shows.
            #expect(abs(closed - page.frame.height - conversation.visibleRect.height) <= 2)
            #expect(conversation.frame.size == size)
        }
        #expect(abs(closed - page.frame.height - (open ? size.height : 0)) <= 1)
    }
    // The open panel takes 80% of the page.
    #expect(abs(closed - size.height - 140) <= 4)
}

@Test @MainActor func windowEventsOpenAndCloseThePanel() async throws {
    let fixture = try await CoordinatorFixture(), coordinator = fixture.coordinator; defer { fixture.remove() }
    _ = NSApplication.shared
    let host = NSHostingView(rootView: VStack(spacing: 0) {
        Color.clear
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
    #expect(await fixture.eventually { coordinator.isExpanded })
    window.makeFirstResponder(field)
    try click(400, 600)
    #expect(await fixture.eventually { !coordinator.isExpanded && window.firstResponder !== field })

    // SwiftUI reports a change only between rendered states.
    func open() async throws { coordinator.isExpanded = true; try await Task.sleep(for: .milliseconds(100)); host.layoutSubtreeIfNeeded() }
    try await open()
    window.makeFirstResponder(field)
    field.cancelOperation(nil)
    #expect(!coordinator.isExpanded)
    #expect(await fixture.eventually { window.firstResponder !== field })
    try await open()
    NSApp.sendEvent(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
    #expect(!coordinator.isExpanded)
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
