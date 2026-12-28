import AgentContract
import AppCore
import Foundation

/// Chats that the app itself starts for the user: the handler of project cards and the Overview coordinator.
extension WorkspaceModel {
    /// The app's default agent, otherwise an installed one.
    var backgroundChatAgent: AgentConnectionID? {
        if let standard = state.defaultConnection, isRegistered(standard) { return standard }
        return agentIDs.first { agentState($0).installed } ?? agentIDs.first
    }

    func requireReadyAgent(_ agent: AgentConnectionID) async throws {
        if !agentState(agent).connected, !traits(agent).contains(.connectsAtLaunch) { await connect(agent) }
        guard agentState(agent).connected, agentState(agent).authenticated else {
            throw ClientFailure(L10n.text("Агент \(agentName(agent)) не подключён или не выполнен вход. Ничего не сделано.",
                                          "\(agentName(agent)) is not connected or not signed in. Nothing was done."))
        }
    }

    /// The chat follows the project's chat role and add-ons like any new chat of the project; it gets nothing more. The
    /// Overview coordinator is a strict Reader instead (`AgentRole.profile(for:addOns:sharedRoots:coordinator:)`).
    func createBackgroundChat(in project: Project, agent: AgentConnectionID, model: String, effort: String, browserProfile: AgentBrowserProfile? = nil,
                              title: String, coordinator: Bool = false, _ mark: (inout Chat) -> Void) async throws -> (chat: Chat, session: AgentSessionReference) {
        guard let client = client(agent) else { throw ConversationIdentity.unavailable }
        let role = coordinator ? AgentRoleCatalog.preset(AgentRoleID.reader) : project.chatRole(roleCatalog)
        let permissions = role.profile(for: project, addOns: Self.projectAddOns(project), sharedRoots: sharedRoots, coordinator: coordinator, catalog: roleCatalog)
        if let support = agentState(agent).descriptor?.permissions, !support.unmet(permissions).isEmpty {
            throw ClientFailure(coordinator
                ? L10n.text("Агент \(agentName(agent)) сейчас не может работать только для чтения, как нужно координатору. Чат не создан.",
                            "\(agentName(agent)) cannot run read-only right now, as the coordinator requires. No chat was created.")
                : L10n.text("Агент \(agentName(agent)) не поддерживает роль чатов проекта.", "\(agentName(agent)) does not support the project's chat role."))
        }
        let id = UUID().uuidString
        let chrome = try await UserChromeControl.shared.grant(chat: id, projectRoot: project.path,
            allowed: state.userChromeEnabled != false && permissions.effective.browser == .appAndUserChrome)
        let mail = try await MailBroker.shared.grant(chat: id, connectors: permissions.effective.connectors, scheduled: false)
        let memory = initialMemoryGrant(project: project, roleID: role.id, scheduled: false, coordinator: coordinator)
        let session = try await client.createSession(projectPath: project.path, permissions: permissions, model: model, route: .direct,
                                                     browserProfile: browserProfile, userChromeGrant: chrome, mailGrant: mail,
                                                     memoryGrant: memory,
                                                     chatDirectory: initialChatDirectoryArguments(id: id, agent: agent, projectPath: project.path, projectID: project.id, projectName: project.name, permissions: permissions, roleID: role.id, coordinator: coordinator))
        guard ConversationIdentity.appID(for: session.nativeID, in: state, connection: session.connection) == nil else { throw ConversationIdentity.invalidStorage }
        var chat = Chat(session: session, projectID: project.id, title: title, model: model)
        chat.id = id; chat.effort = effort; chat.route = .direct; chat.inheritsProjectAccess = true
        if coordinator { chat.coordinator = true; chat.roleID = role.id; chat.inheritsProjectAccess = false }
        mark(&chat)
        state.chats.append(chat)
        tokenTotals[id] = .zero
        try await store.save(state)
        loadedThreads.insert(id)
        return (chat, session)
    }
}
