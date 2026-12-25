import Foundation
import Testing
import AgentContract
import AppCore
@testable import AppUI

@Test @MainActor func archiveNavigationPreservesDraftAndReturnsToWorkspace() async {
    let model = WorkspaceModel()
    let project = Project(path: "/tmp/archive-navigation")
    var archived = Chat(id: "archived", projectID: project.id, title: "История / History", model: "")
    archived.archived = true
    let active = Chat(id: "active", projectID: project.id, title: "Active", model: "")
    model.state.projects = [project]
    model.state.chats = [archived, active]
    model.selectProject(project.id)
    model.draft = "Draft / Черновик"
    model.showingJobs = true
    model.openArchive()
    #expect(model.showingArchive && !model.showingJobs)
    #expect(!model.archiveViewingChat)
    #expect(model.draft == "Draft / Черновик")
    model.closeArchive()
    #expect(!model.showingArchive)
    #expect(model.draft == "Draft / Черновик")

    // A disconnected read fails immediately, while navigation still selects history.
    await model.openChat(archived)
    #expect(model.showingArchive && model.archiveViewingChat)
    #expect(!model.canSend)
    model.openArchive()
    #expect(!model.archiveViewingChat)
    model.closeArchive()
    #expect(!model.showingArchive && model.chatID == nil)
    #expect(model.draft == "Draft / Черновик")

    model.openArchive()
    model.selectProject(project.id)
    #expect(!model.showingArchive)
    model.openArchive()
    await model.openChat(active)
    #expect(!model.showingArchive && model.chatID == active.id)
    model.draft = "Existing draft"
    model.openArchive()
    model.closeArchive()
    #expect(model.chatID == active.id && model.draft == "Existing draft")
    model.openArchive()
    model.newChat()
    #expect(!model.showingArchive)
    #expect(model.draft == "Draft / Черновик")
}

/// One archived chat of `profile`'s agent and one active chat of the same project.
@MainActor private struct ArchiveFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("archive-\(UUID().uuidString)")
    let agent: PlanModelTestAgent
    let model: WorkspaceModel
    let project: Project
    let archived: Chat
    let active: Chat
    private let connection: AgentConnectionID

    init(_ profile: AgentProfile = AgentIntegrationFactory.antigravityProfile, connected: Bool = true) async throws {
        var profile = profile
        profile.installation = nil
        connection = profile.connection
        let modelID = "test-model"
        agent = PlanModelTestAgent(connection: connection, models: [
            AgentModelInfo(id: modelID, displayName: "Test", defaultEffort: "medium", efforts: ["medium", "high"])])
        let home = root.appendingPathComponent("agent")
        project = Project(path: root.appendingPathComponent("Repo").path)
        try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
        var archived = Chat(session: .init(connection: connection, nativeID: "archived-" + UUID().uuidString), projectID: project.id, title: "Archived", model: modelID)
        archived.archived = true
        archived.updated = Date().addingTimeInterval(-90 * 24 * 3600)
        self.archived = archived
        active = Chat(session: .init(connection: connection, nativeID: "active-" + UUID().uuidString), projectID: project.id, title: "Active", model: modelID)
        model = WorkspaceModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("summaries"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.handoffPlansDirectory = root.appendingPathComponent("plans")
        model.handoffProposalDirectory = root.appendingPathComponent("proposals")
        model.chatArchiveDirectory = root.appendingPathComponent("archive")
        model.state.projects = [project]
        model.state.chats = [archived, active]
        model.state.browserEnabled = false
        model.projectID = project.id
        if connected { await model.connect(connection) }
    }
    func addArchivedCoordinator() -> Chat {
        var chat = Chat(session: .init(connection: connection, nativeID: "coordinator-" + UUID().uuidString), projectID: project.id, title: "Coordinator", model: "test-model")
        chat.coordinator = true; chat.archived = true
        model.state.chats.append(chat)
        return chat
    }
    var showsOnlyTheChat: Bool { !model.showingPage && !model.archiveViewingChat }
    var archiveEvents: [String] { ChatEventLog.events(chat: archived.id).filter { $0.kind == "archive" }.map(\.text) }
    var submitted: [String] { get async { await agent.submitted.map(\.prompt) } }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test(arguments: [WorkspaceMode.chats, .overview]) @MainActor func restoringTheOpenChatStaysInIt(mode: WorkspaceMode) async throws {
    let fixture = try await ArchiveFixture(), model = fixture.model; defer { fixture.remove() }
    model.showMode(mode)
    await model.openChat(fixture.archived)
    #expect(model.showingArchive && model.archiveViewingChat)
    model.draft = "Draft"
    #expect(await model.setChatArchived(fixture.archived.id, archived: false))
    #expect(fixture.showsOnlyTheChat && model.chatID == fixture.archived.id && model.mode == mode)
    #expect(model.draft == "Draft" && model.composerFocusRequest != nil)
    #expect(await fixture.submitted.isEmpty)
    #expect(fixture.archiveEvents == ["Unarchived (source: manual)"])
}

@Test @MainActor func restoringFromTheListOpensTheChat() async throws {
    let fixture = try await ArchiveFixture(), model = fixture.model; defer { fixture.remove() }
    await model.openChat(fixture.active)
    model.openArchive()
    #expect(await model.setChatArchived(fixture.archived.id, archived: false))
    #expect(fixture.showsOnlyTheChat && model.chatID == fixture.archived.id && model.composerFocusRequest != nil)
}

@Test @MainActor func restoringDoesNotTakeTheUserBackFromAnotherChat() async throws {
    let fixture = try await ArchiveFixture(), model = fixture.model; defer { fixture.remove() }
    model.openArchive()
    let active = fixture.active
    await fixture.agent.setArchive { _ in await model.openChat(active); return .success(()) }
    #expect(await model.setChatArchived(fixture.archived.id, archived: false))
    #expect(!model.isArchived(fixture.archived.id) && model.chatID == active.id)
}

@Test @MainActor func aBackgroundRestoreKeepsTheUsersPage() async throws {
    let fixture = try await ArchiveFixture(), model = fixture.model; defer { fixture.remove() }
    let id = fixture.archived.id
    // The web client's search result.
    await model.openChat(fixture.active)
    let command = RemoteCommand.restore(owner: "owner", device: "device", project: fixture.project.id.uuidString, chat: id)
    #expect(try await model.restoreWebChat(command) == "submitted")
    #expect(!model.isArchived(id) && model.chatID == fixture.active.id)
    #expect(fixture.archiveEvents == ["Unarchived (source: remote)"])

    // The archived chat stays selected behind Overview.
    await model.archiveChats([id])
    await model.openChat(try #require(model.chat(id)))
    model.openAttention()
    #expect(await model.setChatArchived(id, archived: false, revealArchive: false, source: .coordinator, openRestored: false))
    #expect(model.showingAttention && !model.showingArchive)
    // The archive's view of the chat has nothing to show after the restore.
    await model.archiveChats([id])
    await model.openChat(try #require(model.chat(id)))
    #expect(await model.setChatArchived(id, archived: false, revealArchive: false, source: .coordinator, openRestored: false))
    #expect(fixture.showsOnlyTheChat && model.chatID == id)
}

@Test(arguments: [true, false]) @MainActor func restoringACoordinatorOpensItsPanel(selected: Bool) async throws {
    let fixture = try await ArchiveFixture(), model = fixture.model; defer { fixture.remove() }
    let coordinator = fixture.addArchivedCoordinator()
    model.showMode(.chats)
    if selected {
        await model.openChat(coordinator)
        model.draft = "Hello"
        #expect(!model.canSend)
    } else { model.openArchive() }
    #expect(await model.setChatArchived(coordinator.id, archived: false))
    #expect(model.showingAttention && !model.showingArchive && model.chatID != coordinator.id)
    #expect(model.coordinator.chat?.id == coordinator.id)
}

@Test(arguments: AgentIntegrationFactory.profiles.map(\.connection))
@MainActor func sendingToAnArchivedChatRestoresItAndDeliversOnce(connection: AgentConnectionID) async throws {
    let profile = try #require(AgentIntegrationFactory.profiles.first { $0.connection == connection })
    let fixture = try await ArchiveFixture(profile), model = fixture.model; defer { fixture.remove() }
    let id = fixture.archived.id
    await model.openChat(fixture.archived)
    model.draft = "Continue"
    #expect(model.canSend && model.isArchived(id))
    #expect(await fixture.submitted.isEmpty)
    // A second Send while the agent confirms the restore does nothing.
    await fixture.agent.setArchive { _ in await model.send(); return .success(()) }
    await model.send()
    let prompts = await fixture.submitted
    #expect(prompts.count == 1 && prompts.first?.hasPrefix("Continue") == true, "\(model.error ?? "")")
    #expect(!model.isArchived(id) && fixture.showsOnlyTheChat && model.chatID == id && model.draft.isEmpty)
    #expect(fixture.archiveEvents == ["Unarchived (source: send)"])
}

@Test @MainActor func aFailedRestoreKeepsTheMessageAndTheArchive() async throws {
    let fixture = try await ArchiveFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.agent.setArchive { _ in .rejected(.invalidInput) }
    await model.openChat(fixture.archived)
    model.draft = "Continue"
    await model.send()
    #expect(model.isArchived(fixture.archived.id) && model.archiveViewingChat && model.draft == "Continue" && model.error != nil)
    #expect(await fixture.submitted.isEmpty)
    #expect(fixture.archiveEvents.isEmpty)
}

@Test @MainActor func aFailedDeliveryAfterTheRestoreReturnsTheMessage() async throws {
    let fixture = try await ArchiveFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.agent.setSubmitReply(SubmitCase.rejection.reply)
    await model.openChat(fixture.archived)
    model.draft = "Continue"
    await model.send()
    #expect(await fixture.submitted.count == 1)
    #expect(!model.isArchived(fixture.archived.id) && fixture.showsOnlyTheChat && model.chatID == fixture.archived.id)
    #expect(model.draft == "Continue" && model.error != nil && model.canSend)
}

@Test @MainActor func openingAnArchivedChatConnectsItsAgent() async throws {
    let fixture = try await ArchiveFixture(connected: false), model = fixture.model; defer { fixture.remove() }
    let connection = try #require(fixture.archived.nativeSession?.connection)
    model.agentStates[connection]?.installed = true
    await model.openChat(fixture.archived)
    for _ in 0..<500 where !model.chatConnected(fixture.archived.id) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.chatConnected(fixture.archived.id) && model.isArchived(fixture.archived.id))
}

@Test @MainActor func aRestoredChatIsNotAutoArchivedAtOnce() async throws {
    let fixture = try await ArchiveFixture(), model = fixture.model; defer { fixture.remove() }
    let id = fixture.archived.id
    #expect(await model.setChatArchived(id, archived: false, openRestored: false))
    let restored = try #require(model.chat(id)?.restoredAt)
    #expect(model.chat(id)?.updated == fixture.archived.updated)
    #expect(!model.autoArchiveCandidates(now: restored.addingTimeInterval(60)).contains(id))
    let later = restored.addingTimeInterval(60 * 24 * 3600)
    #expect(model.autoArchiveCandidates(now: later).contains(id))
    await model.archiveChats([id], autoArchivedAt: later, source: .automatic)
    #expect(model.isArchived(id) && model.chat(id)?.restoredAt == nil)
    #expect(fixture.archiveEvents == ["Unarchived (source: manual)", "Archived (source: automatic)"])
}
