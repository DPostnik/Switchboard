import Foundation
import AppCore
import AgentContract

/// Chat-to-connection routing through the registry: a chat belongs to the connection of its native session, and only a
/// registered connection serves it. Agent-specific model and effort rules follow the connection's traits.
extension WorkspaceModel {
    func sessionForChat(_ appID: String) throws -> AgentSessionReference {
        guard let session = chat(appID)?.nativeSession, !session.nativeID.isEmpty,
              isRegistered(session.connection) else { throw ConversationIdentity.unavailable }
        return session
    }
    /// Application identity ownership remains independent of the native event decoder.
    func nativeThread(_ appID: String) throws -> String { try sessionForChat(appID).nativeID }
    func chatIsAvailable(_ appID: String) -> Bool {
        (try? nativeThread(appID)) != nil
    }
    func clientForChat(_ id: String) throws -> AgentClient {
        guard let client = client(try sessionForChat(id).connection) else { throw ConversationIdentity.unavailable }
        return client
    }
    func chatConnected(_ id: String) -> Bool { agentState(connectionOfChat(id)).connected }
    func chatAuthenticated(_ id: String) -> Bool { agentState(connectionOfChat(id)).authenticated }
    func canStopBackgroundTasks(_ id: String) -> Bool {
        agentState(connectionOfChat(id)).descriptor?.capabilities.contains(.taskCancellation) == true
    }
    /// The selected chat's connection, else the agent chosen for new chats (while registered and installed), else the first
    /// registered installed one.
    var currentAgent: AgentConnectionID {
        if let connection = selectedChat?.nativeSession?.connection { return connection }
        if let chosen = state.defaultConnection, isRegistered(chosen) && agentState(chosen).installed { return chosen }
        return agentIDs.first(where: { agentState($0).installed }) ?? agentIDs.first ?? .unregistered
    }
    var currentAgentName: String { agentName(currentAgent) }
    var currentAgentConnected: Bool { agentState(currentAgent).connected }
    var currentAgentAuthenticated: Bool { agentState(currentAgent).authenticated }

    /// The app's model catalog of an agent with `catalogModels` (the adapter's, through the composition root).
    func modelCatalog(_ agent: AgentConnectionID?) -> AgentModelCatalog? {
        traits(agent).contains(.catalogModels) ? profile(agent)?.modelCatalog?() : nil
    }
    /// The agent's default model setting as stored: a catalog agent keeps its own (possibly empty) setting.
    /// `SavedState.claudeModel`, `claudeEffort` and `claudeAdvisor` are the stored settings of the catalog agent.
    func defaultModelSetting(_ agent: AgentConnectionID) -> String {
        if traits(agent).contains(.sessionModels) {
            if let saved = state.agentModels?[agent.agent.rawValue] { return saved }
            // The built-in default, once a session listed that model; before that the agent's own default.
            let preferred = profile(agent)?.sessionDefault?.model
            return preferred.flatMap { id in agentState(agent).models.contains { $0.id == id } ? id : nil } ?? ""
        }
        return modelCatalog(agent) != nil ? state.claudeModel ?? "" : state.model
    }
    /// A session-models agent's own default model (empty keeps the agent's default).
    func setDefaultModelSetting(_ model: String, agent: AgentConnectionID) {
        var models = state.agentModels ?? [:]
        models[agent.agent.rawValue] = model.isEmpty ? nil : model
        state.agentModels = models.isEmpty ? nil : models
    }
    /// A non-catalog agent's own default effort (empty keeps the agent's built-in default).
    func setDefaultEffortSetting(_ effort: String, agent: AgentConnectionID) {
        var efforts = state.agentEfforts ?? [:]
        efforts[agent.agent.rawValue] = effort.isEmpty ? nil : effort
        state.agentEfforts = efforts.isEmpty ? nil : efforts
    }
    /// The app default effort setting of `agent` as stored: the catalog agent's own, else the saved per-agent effort,
    /// else the built-in level or composer session value.
    func defaultEffortSetting(_ agent: AgentConnectionID) -> String? {
        if modelCatalog(agent) != nil { return state.claudeEffort }
        if let saved = state.agentEfforts?[agent.agent.rawValue], !saved.isEmpty { return saved }
        // A session-models agent with a built-in level starts from it, not from another agent's composer level.
        if traits(agent).contains(.sessionModels), let preferred = profile(agent)?.sessionDefault?.effort { return preferred }
        return draftEffort
    }
    /// The project's own default for new chats of `agent`; empty when it follows the app default.
    func projectModelChoice(_ agent: AgentConnectionID, project: UUID?) -> ModelChoice {
        project.flatMap { self.project($0)?.chatModels?[agent.agent.rawValue] } ?? ModelChoice()
    }
    /// What a new chat of `agent` in `project` starts with before the app default: the composer's pick for the
    /// project's next chat, then the project default. A pick never changes any default.
    func newChatChoice(_ agent: AgentConnectionID, project: UUID?) -> ModelChoice {
        let picked = project.flatMap { newChatModelChoices[$0]?[agent.agent.rawValue] }
        return ModelChoice.resolve([picked, projectModelChoice(agent, project: project)])
    }
    /// Records the composer's pick for the selected project's next new chat only.
    func pickNewChatModel(_ change: (inout ModelChoice) -> Void) {
        guard let project = projectID else { return }
        var picks = newChatModelChoices[project] ?? [:]
        var choice = picks[currentAgent.agent.rawValue] ?? ModelChoice()
        change(&choice)
        picks[currentAgent.agent.rawValue] = choice.isEmpty ? nil : choice
        newChatModelChoices[project] = picks.isEmpty ? nil : picks
    }
    /// Saves the composer's current model and effort as the default of new chats: the project's, or the app's (which
    /// also clears the project's own, so the project follows it).
    func saveCurrentModelAsDefault(projectOnly: Bool) {
        guard let project = selectedChat?.projectID ?? projectID else { return }
        saveDefaultModel(agent: currentAgent, model: currentModel, effort: currentEffort, projectID: project, projectOnly: projectOnly)
    }
    /// The app's default also makes `agent` the one new chats start with.
    func saveDefaultModel(agent: AgentConnectionID, model: String, effort: String, projectID project: UUID, projectOnly: Bool) {
        guard let index = state.projects.firstIndex(where: { $0.id == project }) else { return }
        let choice = ModelChoice(model: model, effort: effort)
        if projectOnly {
            state.projects[index].setChatModel(choice, agent: agent.agent.rawValue)
            state.projects[index].defaultChatAgent = agent.agent.rawValue
        } else {
            if modelCatalog(agent) != nil { state.claudeModel = choice.model; state.claudeEffort = choice.effort }
            else if traits(agent).contains(.sessionModels) {
                setDefaultModelSetting(choice.model ?? "", agent: agent)
                setDefaultEffortSetting(choice.effort ?? "", agent: agent)
            } else {
                state.model = choice.model ?? ""
                draftEffort = choice.effort ?? "medium"
                setDefaultEffortSetting(choice.effort ?? "", agent: agent)
            }
            state.projects[index].chatModels = nil
            state.projects[index].defaultChatAgent = nil
            if state.defaultConnection != agent, isRegistered(agent), agentState(agent).installed {
                // Browser profiles belong to one agent, as in `selectAgent`.
                newChatBrowserProfiles.removeAll()
                state.defaultConnection = agent
            }
        }
        newChatModelChoices[project]?[agent.agent.rawValue] = nil
        persist()
    }
    /// The default model a new message uses (project default, else the app's); a catalog agent resolves an unset
    /// setting to the app default.
    func resolvedDefaultModel(_ agent: AgentConnectionID, project: UUID? = nil) -> String {
        let setting = projectModelChoice(agent, project: project).model ?? defaultModelSetting(agent)
        return modelCatalog(agent)?.resolveModel(setting) ?? setting
    }
    /// The effort sent to a session-models agent: only one the model lists, else none (the agent's own default).
    func sessionEffort(_ effort: String?, model: String, agent: AgentConnectionID?) -> String {
        guard let effort, let listed = agentState(agent).models.first(where: { $0.id == model })?.efforts, listed.contains(effort) else { return "" }
        return effort
    }
    /// The default effort of a new chat (project default, else the app's).
    func resolvedDefaultEffort(_ agent: AgentConnectionID, project: UUID? = nil) -> String {
        let setting = projectModelChoice(agent, project: project).effort ?? defaultEffortSetting(agent)
        return modelCatalog(agent)?.resolveEffort(setting) ?? setting ?? draftEffort
    }
    /// Model and effort a queued app message (continuation) is sent with on the chat's own agent.
    func dispatchModel(_ chat: Chat) -> String {
        modelCatalog(chat.nativeSession?.connection)?.resolveModel(chat.model) ?? chat.model
    }
    func dispatchEffort(_ chat: Chat) -> String {
        let agent = chat.nativeSession?.connection
        // Backlog chats of older builds stored the size of the task, which no agent takes as an effort.
        let effort = chat.effort == "light" || chat.effort == "heavy" ? AutonomyBacklogGroomer.reasoningEffort(for: chat.effort) : chat.effort
        if traits(agent).contains(.sessionModels) { return sessionEffort(effort, model: chat.model, agent: agent) }
        return modelCatalog(agent)?.resolveEffort(effort ?? state.claudeEffort) ?? effort ?? "medium"
    }
    var currentModel: String {
        let setting = selectedChat?.model ?? newChatChoice(currentAgent, project: projectID).model ?? defaultModelSetting(currentAgent)
        // A catalog agent has an app default, so a blank value never reaches the CLI as "its own choice".
        return modelCatalog(currentAgent)?.resolveModel(setting) ?? setting
    }
    var supportsSubagentChoice: Bool { profile(currentAgent)?.subagentsByDefault != nil }
    var currentChatUsesSubagents: Bool {
        guard let delegatesByDefault = profile(currentAgent)?.subagentsByDefault else { return false }
        let choice = chatID == nil ? projectID.flatMap { newChatSubagentChoices[$0] } : selectedChat?.useSubagents
        return choice ?? delegatesByDefault(currentModel)
    }
    func setCurrentChatUsesSubagents(_ value: Bool) {
        guard supportsSubagentChoice else { return }
        if let chatID {
            guard let index = chatIndex(chatID), !state.chats[index].isScheduledRecord, !state.chats[index].isWakeupAudit else { return }
            state.chats[index].useSubagents = value
            persist()
        } else if let projectID {
            newChatSubagentChoices[projectID] = value
        }
    }
    func projectSupportsVerifyBuild(_ projectID: UUID?) -> Bool {
        guard let projectID,
              let project = state.projects.first(where: { $0.id == projectID && !$0.isRemoved }) else { return false }
        return ChatDirectory.supportsVerifyBuild(projectPath: project.path)
    }
    var currentProjectSupportsVerifyBuild: Bool {
        if let workingDir = selectedWorkingDirectory {
            return ChatDirectory.supportsVerifyBuild(projectPath: workingDir)
        }
        return projectSupportsVerifyBuild(projectID)
    }
    var currentChatSkipsVerifyBuild: Bool {
        if let chatID {
            return chat(chatID)?.skipVerifyBuild == true
        }
        return projectID.flatMap { newChatSkipVerifyBuildChoices[$0] } == true
    }
    func setCurrentChatSkipsVerifyBuild(_ skip: Bool) {
        guard currentProjectSupportsVerifyBuild else { return }
        if let chatID {
            setChatSkipsVerifyBuild(chatID: chatID, skip: skip)
        } else if let projectID {
            if skip {
                newChatSkipVerifyBuildChoices[projectID] = true
            } else {
                newChatSkipVerifyBuildChoices.removeValue(forKey: projectID)
            }
        }
    }
    func setChatSkipsVerifyBuild(chatID: String, skip: Bool) {
        guard let index = chatIndex(chatID), !state.chats[index].isScheduledRecord, !state.chats[index].isWakeupAudit else { return }
        guard projectSupportsVerifyBuild(state.chats[index].projectID) else { return }
        let previous = state.chats[index].skipVerifyBuild
        if skip {
            state.chats[index].skipVerifyBuild = true
        } else {
            // Preserve explicit `false` when re-enabling after a disable so the next turn overrides the earlier notice.
            state.chats[index].skipVerifyBuild = previous == true ? false : (previous == false ? false : nil)
        }
        persist()
        mobileRemote.requestPublication(immediate: true)
    }
    /// The effort the composer sends with: the catalog level, the selected model's free-form effort, or for a
    /// session-models agent only an effort its model lists.
    var currentEffort: String {
        if modelCatalog(currentAgent) != nil { return claudeEffort }
        if traits(currentAgent).contains(.sessionModels) { return sessionEffort(effort, model: currentModel, agent: currentAgent) }
        return effort
    }
    /// Holds from the chat's next message.
    func setModel(_ value: String, chatAt index: Int) {
        state.chats[index].model = value
        // A catalog's levels hold for all its models; another agent's model may not have the old level.
        if modelCatalog(state.chats[index].nativeSession?.connection) == nil { state.chats[index].effort = "medium" }
        rememberCoordinatorModel(state.chats[index])
        saveAgentChoice()
    }
    func setEffort(_ value: String, chatAt index: Int) {
        state.chats[index].effort = value
        rememberCoordinatorModel(state.chats[index])
        saveAgentChoice()
    }
    func rememberCoordinatorModel(_ chat: Chat) {
        guard chat.isCoordinator, let connection = chat.nativeSession?.connection else { return }
        state.coordinatorModel = CoordinatorModelChoice(connection: connection, choice: ModelChoice(model: chat.model, effort: chat.effort))
    }
    /// In a new chat the pick holds for the project's next chat only; the defaults change through
    /// `saveCurrentModelAsDefault` and the project settings.
    func selectCurrentModel(_ value: String) {
        if modelCatalog(currentAgent) != nil {
            if let index = chatID.flatMap(chatIndex) { setModel(value, chatAt: index) }
            else { pickNewChatModel { $0.model = value } }
        } else { selectModel(value) }
    }
    /// A catalog agent keeps its own effort so another agent's default never leaks into its session.
    /// An unset or blank value resolves to the app default level.
    var claudeEffort: String {
        let configured = selectedChat.map { $0.effort ?? state.claudeEffort }
            ?? newChatChoice(currentAgent, project: projectID).effort ?? state.claudeEffort
        return (modelCatalog(currentAgent) ?? modelCatalog(firstAgent(with: .catalogModels)))?.resolveEffort(configured) ?? configured ?? ""
    }
    func selectClaudeEffort(_ value: String) {
        guard let catalog = modelCatalog(currentAgent), catalog.isDispatchableEffort(value) else { return }
        if let index = chatID.flatMap(chatIndex) { setEffort(value, chatAt: index) }
        else { pickNewChatModel { $0.effort = value } }
    }
}
