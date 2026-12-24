import AgentContract
import ContextCore
import ContextTranscript
import Foundation

/// The chat at the bottom of Overview: one for all projects. The user gives it tasks and asks what is going on; it prepares
/// launch cards, which only the user starts (PERMISSIONS.md section 4). It is an ordinary chat with the project's own role,
/// marked `Chat.coordinator`; `CoordinatorNote` tells the agent its part with every message.
@MainActor final class OverviewCoordinator: ObservableObject {
    private unowned let model: DeskModel
    /// The page shows the chat while another one is open, so its messages have their own copy.
    let transcript = TranscriptPresentation()
    let composer = ComposerState()
    /// The first message is creating the chat.
    @Published private(set) var starting = false
    /// The chat whose messages `transcript` holds.
    private var loadedChatID: String?
    /// The project page that was open when a message was written, by message ID: a queued message goes out later.
    private var pages: [String: String] = [:]

    init(model: DeskModel) { self.model = model }

    var chat: Chat? {
        model.activeChats.filter { chat in chat.isCoordinator && model.state.visibleProjects.contains { $0.id == chat.projectID } }.max { $0.updated < $1.updated }
    }
    /// The backlog hub knows about every project; without one the coordinator lives in the first project.
    var home: Project? {
        let projects = model.state.visibleProjects
        return projects.first { $0.path == model.backlogHub?.hubPath } ?? projects.first
    }

    // MARK: Messages

    func transcript(of chat: String) -> TranscriptPresentation? { chat == loadedChatID ? transcript : nil }
    func setPhase(_ id: String, _ phase: String) {
        guard var item = transcript.items.last(where: { $0.id == id }) else { return }
        item.phase = phase
        transcript.merge(item)
    }
    func remove(_ id: String) {
        guard transcript.items.contains(where: { $0.id == id }) else { return }
        transcript.replace(transcript.items.filter { $0.id != id })
    }

    /// Loads the saved messages of the current chat once; later ones arrive as events.
    func load() async {
        guard !starting, chat?.id != loadedChatID else { return }
        transcript.cancelPending(); transcript.replace([])
        loadedChatID = chat?.id
        guard let id = loadedChatID else { return }
        let saved = try? await model.store.loadTranscript(conversationID: id)
        guard loadedChatID == id, let saved else { return }
        let arrived = transcript.items
        transcript.replace(LocalHistory.items(saved))
        arrived.forEach(transcript.merge)
    }

    func note(for message: String) -> String {
        let project = pages[message]
        return L10n.text(CoordinatorNote.russian(project: project), CoordinatorNote.english(project: project))
    }

    // MARK: Actions

    var canSend: Bool { composer.hasMessage && !starting && !model.shuttingDown && home != nil && chat.map { !model.isChangingChat($0.id) } != false }

    func send() async {
        guard canSend else { return }
        await load()
        let text = composer.text, id = "local-user:" + UUID().uuidString
        composer.text = ""
        if let page = model.overviewProject?.name { pages[id] = page }
        do {
            let chat = if let chat { chat } else { try await create(showing: text, id) }
            guard let project = model.project(chat.projectID), let agent = chat.nativeSession?.connection else { throw ConversationIdentity.unavailable }
            try await model.requireReadyAgent(agent)
            let outcome = await model.sendOrQueue(text, project: project, threadID: chat.id, localID: id, model: model.dispatchModel(chat), effort: model.dispatchEffort(chat))
            // `deliver` has shown the reason. Nothing was sent, so the text returns to the field.
            if case .rejected = outcome { takeBack(id, text) }
        } catch {
            takeBack(id, text)
            model.error = error.localizedDescription
        }
    }
    private func takeBack(_ id: String, _ text: String) {
        pages[id] = nil
        remove(id)
        if !composer.hasText { composer.text = text }
    }

    private func create(showing text: String, _ message: String) async throws -> Chat {
        guard let project = home, let agent = model.backgroundChatAgent else { throw ConversationIdentity.unavailable }
        starting = true; defer { starting = false }
        transcript.merge(TranscriptItem(id: message, kind: "user", text: text, phase: L10n.text("Отправляется…", "Sending…")))
        try await model.requireReadyAgent(agent)
        let choice = model.resolveValidatedHandoffModelAndEffort(agent: agent, model: nil, effort: nil, project: project.id)
        let chat = try await model.createBackgroundChat(in: project, agent: agent, model: choice.model, effort: choice.effort,
                                                        title: L10n.text("Координатор", "Coordinator")) {
            $0.coordinator = true
            // Auto-archive would end the conversation.
            $0.keepActive = true
        }.chat
        loadedChatID = chat.id
        return chat
    }

    func stop() async { if let chat { await model.interruptThread(chat.id) } }

    /// The next message starts a new chat; the old one stays in the archive.
    var canStartOver: Bool { chat.map { model.canDeleteChat($0.id) } == true && !starting }
    func startOver() async {
        guard canStartOver, let chat else { return }
        await model.archiveChats([chat.id])
        await load()
    }
}
