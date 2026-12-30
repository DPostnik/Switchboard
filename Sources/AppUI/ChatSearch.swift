import Foundation
import AppCore

/// Chat search (plan `docs/agent-chat-search-plan.md`): keeps the local full-text index current and opens
/// a Claude chat that finds earlier chats with the read-only chat tools.
extension WorkspaceModel {
    var chatSearchIndexFile: URL { jobStore.file.deletingLastPathComponent().appendingPathComponent(ChatSearchIndex.fileName) }
    /// User-editable copy of the recipe. It stays outside `workflows`, so Codex chats never load it as a skill.
    var chatSearchRecipe: URL { jobStore.file.deletingLastPathComponent().appendingPathComponent("chat-search/SKILL.md") }
    static let chatSearchModel = "claude-sonnet-5-5"

    /// Chats the index covers: everything a person wrote or read, not scheduled records, wakeup logs or search chats themselves.
    func chatSearchInfos() -> [ChatSearchIndex.ChatInfo] {
        let projects = Dictionary(state.projects.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return state.chats.compactMap { chat in
            guard !chat.isScheduledRecord, !chat.isWakeupAudit, chat.chatSearch != true, let project = projects[chat.projectID] else { return nil }
            let summary = archiveSummaries[chat.id].flatMap { record in
                record.status == .ready ? record.parts.flatMap { [$0.content.overview] + $0.content.activities.map(\.goal) }.joined(separator: "\n") : nil
            } ?? ""
            return .init(id: chat.id, projectID: project.id.uuidString, project: project.name, projectPath: project.path, title: chat.title,
                         agent: agentName(chat.nativeSession?.connection), archived: chat.isArchived,
                         updated: chat.updated, summary: summary, session: chat.nativeSession)
        }
    }

    /// Cheap fingerprint of chat metadata and ready summaries so 15 s idle ticks skip allocating `chatSearchInfos()`.
    private func chatSearchFingerprint() -> Int {
        var hasher = Hasher()
        hasher.combine(state.projects.count)
        for project in state.projects {
            hasher.combine(project.id); hasher.combine(project.name); hasher.combine(project.path)
        }
        hasher.combine(state.chats.count)
        for chat in state.chats where !chat.isScheduledRecord && !chat.isWakeupAudit && chat.chatSearch != true {
            hasher.combine(chat.id); hasher.combine(chat.projectID); hasher.combine(chat.title)
            hasher.combine(chat.isArchived); hasher.combine(chat.updated.timeIntervalSinceReferenceDate)
            hasher.combine(chat.nativeSession)
            if let record = archiveSummaries[chat.id], record.status == .ready {
                hasher.combine(record.parts.count)
                hasher.combine(record.parts.last?.sourceDigest)
            }
        }
        return hasher.finalize()
    }

    /// Brings the index up to date in the background; a run already in progress is left alone, and nothing runs while
    /// the chats still match the last completed run (the scheduler calls this every 15 s).
    func refreshChatSearchIndex() {
        guard chatIndexTask == nil else { return }
        let fingerprint = chatSearchFingerprint()
        if chatIndexedInfos != nil, chatIndexedFingerprint == fingerprint { return }
        let infos = chatSearchInfos()
        guard infos != chatIndexedInfos else { chatIndexedFingerprint = fingerprint; return }
        let index = chatSearchIndex, store = store
        chatIndexTask = Task.detached(priority: .utility) { [weak self] in
            var completed = false
            do {
                let plan = try await index.plan(infos)
                if !plan.isEmpty {
                    let byID = Dictionary(infos.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    if !plan.removed.isEmpty { try await index.remove(plan.removed) }
                    if !plan.metadata.isEmpty { try await index.updateMetadata(plan.metadata.compactMap { byID[$0] }) }
                    // Small batches: a transcript blob can reach tens of megabytes.
                    for start in stride(from: 0, to: plan.content.count, by: 8) {
                        try Task.checkCancellation()
                        let batch = Array(plan.content[start..<min(start + 8, plan.content.count)])
                        let blobs = try await store.transcriptBlobs(conversationIDs: batch)
                        try await index.index(batch.compactMap { id in byID[id].map { ($0, blobs[id]) } })
                    }
                    AppLog.lifecycle.notice("Chat index updated: \(plan.content.count, privacy: .public) read, \(plan.metadata.count, privacy: .public) renamed, \(plan.removed.count, privacy: .public) removed")
                }
                completed = true
            } catch is CancellationError {
            } catch {
                AppLog.lifecycle.error("Chat index update failed: \(error.localizedDescription, privacy: .public)")
            }
            // A failed or cancelled run leaves no memo, so the next tick tries again.
            await MainActor.run {
                self?.chatIndexTask = nil
                self?.chatIndexedInfos = completed ? infos : nil
                self?.chatIndexedFingerprint = completed ? fingerprint : nil
                if completed, self?.state.isSemanticMemoryEnabled == true {
                    self?.scheduleSemanticMemorySync()
                }
            }
        }
    }

    /// Text matches for the archive search: chat id and a short snippet. Empty while the index is not built, and for
    /// a search that a newer archive search replaced.
    func chatTextMatches(_ query: String) async -> [String: String] {
        let hits = (try? await chatSearchIndex.search(query, scope: "archive")) ?? []
        return Dictionary(hits.map { ($0.chatID, $0.snippet) }, uniquingKeysWith: { first, _ in first })
    }

    /// A clicked `switchboard-chat:` link or its chat ID. It only opens an existing chat, an archived one in the archive.
    func openChatLink(_ raw: String) {
        let id = ChatLink.parseID(raw) ?? raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let chat = chat(id) ?? state.chats.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
            error = L10n.text("Чат не найден. Возможно, он удалён.", "Chat not found. It may have been deleted.")
            return
        }
        guard !isChangingChat(chat.id) else {
            error = L10n.text("Чат сейчас изменяется. Попробуй ещё раз чуть позже.", "The chat is being changed. Try again in a moment.")
            return
        }
        Task { await openChat(chat) }
    }

    /// Chat search runs on the agent that hosts it (Claude), not on every agent with the chat tools.
    var chatSearchAgent: AgentConnectionID? { firstAgent(with: .chatSearchHost) }
    var canStartChatSearch: Bool { agentState(chatSearchAgent).connected && agentState(chatSearchAgent).authenticated }

    func prepareChatSearchRecipe() throws {
        guard !FileManager.default.fileExists(atPath: chatSearchRecipe.path),
              let source = summaryResources?.appendingPathComponent("chat-search/SKILL.md"),
              FileManager.default.fileExists(atPath: source.path) else { return }
        try FileManager.default.createDirectory(at: chatSearchRecipe.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.copyItem(at: source, to: chatSearchRecipe)
    }

    /// Opens a Claude chat with read-only access and the chat tools, and sends the request to it.
    func startChatSearch(query: String, projectID: UUID?) async {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, canStartChatSearch,
              let project = projectID.flatMap({ id in state.projects.first { $0.id == id } }) ?? selectedProject ?? state.projects.first else { return }
        do {
            _ = try await launchChatSearch(query: query, project: project, scoped: projectID != nil, web: nil, localID: "local-user:" + UUID().uuidString)
        } catch { self.error = L10n.text("Не удалось начать поиск: ", "Could not start the search: ") + error.localizedDescription }
    }

    /// The web client's "Find in archive": the same search chat, created under the command's web ID and scoped to its
    /// project. The desktop's selected chat stays as it is.
    func startRemoteChatSearch(_ command: RemoteCommand) async throws -> String {
        let query = command.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard command.createsWebChat, !query.isEmpty, canStartChatSearch, !hasChat(command.chat),
              let project = state.projects.first(where: { $0.id.uuidString == command.project }) else { throw RemoteFailure.invalidCommand }
        let outcome = try await launchChatSearch(query: query, project: project, scoped: true, web: command.chat, localID: "local-user:remote:" + command.id)
        return outcome.isAcceptedOrQueued ? "submitted" : "uncertain"
    }

    /// Brings a chat of any shared project back to the web (a chat link can lead to another project): un-archives it and lists it there for another `WebChats.retention`.
    /// A wakeup log is listed there and stays in the archive.
    func restoreWebChat(_ command: RemoteCommand) async throws -> String {
        guard let chat = chat(command.chat) ?? state.chats.first(where: { $0.id.caseInsensitiveCompare(command.chat) == .orderedSame }),
              state.remoteProjectIDs.contains(command.project),
              state.remoteProjectIDs.contains(chat.projectID.uuidString),
              !chat.isScheduledRecord, chat.chatSearch != true else { throw RemoteFailure.invalidCommand }
        if !chat.takesMessages {
            guard await setChatArchived(chat.id, archived: false, revealArchive: false, source: .remote, openRestored: false) else { throw RemoteFailure.invalidCommand }
        }
        guard let index = chatIndex(chat.id) else { throw RemoteFailure.invalidCommand }
        state.chats[index].webSince = Date()
        try await store.save(state)
        return "submitted"
    }

    /// Creates the search chat and sends the request. `web` is the web chat ID: the chat is then not opened on the desktop.
    private func launchChatSearch(query: String, project: Project, scoped: Bool, web: String?, localID: String) async throws -> DeliveryOutcome {
        guard let agent = chatSearchAgent, let client = client(agent) else { throw RemoteFailure.invalidCommand }
        let model = modelCatalog(agent)?.runnable.first { $0.id == Self.chatSearchModel }?.id ?? resolvedDefaultModel(agent, project: project.id)
        let effort = resolvedDefaultEffort(agent, project: project.id)
        let role = roleCatalog.role(AgentRoleID.reader) ?? project.chatRole(roleCatalog)
        try prepareChatSearchRecipe()
        refreshChatSearchIndex()
        let session = try await client.createSession(projectPath: project.path, permissions: role.profile(for: project, sharedRoots: sharedRoots, catalog: roleCatalog), model: model, route: .direct)
        guard ConversationIdentity.appID(for: session.nativeID, in: state, connection: session.connection) == nil else { throw ConversationIdentity.invalidStorage }
        var chat = Chat(session: session, projectID: project.id, title: L10n.text("Поиск: ", "Search: ") + String(query.prefix(60)), model: model)
        if let web {
            guard !hasChat(web) else { throw RemoteFailure.invalidCommand }
            chat.id = web; chat.webSince = Date()
        }
        chat.effort = effort; chat.route = .direct
        chat.roleID = role.id; chat.accessMode = role.legacyAccessMode; chat.inheritsProjectAccess = false
        // Access before the first send, so the first turn already has the tools.
        chat.chatDirectoryAccess = true; chat.chatSearch = true
        state.chats.append(chat)
        try await store.save(state)
        loadedThreads.insert(chat.id)
        await refreshChatDirectory()
        if web == nil { await openChat(chat) }
        let scope = scoped ? L10n.text("\nПроект: \(project.name)", "\nProject: \(project.name)") : ""
        return await deliver(text: L10n.text("Найди чат: ", "Find the chat: ") + query + scope, project: project, threadID: chat.id,
                      localID: localID, selectedModel: model, selectedEffort: effort)
    }
}
