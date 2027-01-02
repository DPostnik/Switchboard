import Foundation
import AppCore
import AppTranscript
import AgentContract

@MainActor extension WorkspaceModel {
    func chatDirectoryArguments(for id: String, scheduled: Bool = false, script: URL? = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/server.py")) -> [String]? {
        // A wakeup log holds untrusted output, so its reader gets no tools of the app.
        guard let chat = chat(id), !chat.isWakeupAudit, traits(chat.nativeSession?.connection).contains(.chatDirectory),
              let script, FileManager.default.fileExists(atPath: script.path) else { return nil }
        let root = Locations.root.path
        let project = state.projects.first { $0.id == chat.projectID }
        let resolvedRole = project.map { chat.resolvedRole(in: $0, catalog: roleCatalog) }
        let permissions = project.map { chat.permissions(in: accessProject($0, for: chat), catalog: roleCatalog, sharedRoots: sharedRoots) }
        let diagnostics = permissions?.shell != nil && permissions?.shell != .off ? workingDirectory(forChat: id) : nil
        // A scheduled run gets only diagnostics and the app's log: no other chats, no app data folder, no restart.
        if scheduled, diagnostics == nil { return nil }
        // `app_log` and `request_app_restart` only where the running app bundle lies inside the diagnostics project.
        let host = diagnostics.flatMap { ChatDirectory.hostApplication(bundle: hostBundle.bundle, executable: hostBundle.executable, project: $0) }
        if !hasReviewBackgroundWork(id) { revokedReviewArguments[id] = nil }
        let review = crossReviews[id]?.arguments ?? revokedReviewArguments[id] ?? []
        let isInteractive = !scheduled && chat.chatSearch != true
        // An autonomous worker controls neither the app nor other chats, whatever else the chat is.
        let autonomousBacklog = AgentRoleID.isAutonomousBacklogWorker(resolvedRole?.id) || chat.autonomyBacklogItemKey != nil
        // It hands its result over with `park_branch` and has nothing else of a worker's surroundings.
        let isIntegrator = chat.isBatchIntegrator || resolvedRole?.id == AgentRoleID.autonomyBatchIntegrator
        let isAutonomousWorker = autonomousBacklog || isIntegrator || AgentRoleID.hasFixWorkerProfile(resolvedRole?.id)
        let mayControl = isInteractive && !isAutonomousWorker
        let supportsCrossReview = mayControl && chat.nativeSession.map { AgentIntegrationFactory.planReview.defaultReviewer(for: $0.connection) != nil } == true
        let isCoordinator = isInteractive && chat.isCoordinator
        let backlog: ChatDirectory.BacklogConfiguration? = {
            guard isInteractive, let project, let dir = workingDirectory(forChat: id) else { return nil }
            return ChatDirectory.BacklogConfiguration(
                projectPath: dir,
                projectName: project.name,
                hub: backlogHub,
                allowWrites: !autonomousBacklog && !isIntegrator && resolvedRole?.id != AgentRoleID.autonomyVideoGuideWorker && permissions.map { BacklogHub.allowsWrites($0, coordinator: isCoordinator) } ?? false
            )
        }()
        let appState = mayControl && ChatDirectory.appStateAllowed(roleID: resolvedRole?.id, coordinator: isCoordinator)
        let scheduleControl = appState && ChatDirectory.scheduleWriteAllowed(roleID: resolvedRole?.id) ? scheduleControlDirectory.path : nil
        let codingWorkerDir = codingWorkerDirectoryPath(
            chatID: id,
            connection: chat.nativeSession?.connection,
            project: project,
            roleID: resolvedRole?.id,
            useSubagents: chat.useSubagents,
            isInteractive: mayControl && !chat.isCoordinator
        )
        let folder = workingDirectory(forChat: id)
        let batchPoolDir = mayControl || isInteractive && isIntegrator ? batchPoolDirectoryPath(roleID: resolvedRole?.id, coordinator: isCoordinator, folder: folder) : nil
        let poolNoRestart = mayControl && batchPoolDir != nil && folder.flatMap { ChatDirectory.worktreeMainRoot(for: $0) } != nil
        return ChatDirectory.serverArguments(script: script.path, snapshot: scheduled ? nil : chatDirectoryFile.path, chat: id,
                                             index: scheduled ? nil : chatSearchIndexFile.path,
                                             recipe: chat.chatSearch == true ? chatSearchRecipe.path : nil, root: scheduled ? nil : root,
                                             diagnosticsProject: diagnostics, host: host, noRestart: scheduled || isAutonomousWorker,
                                             poolNoRestart: poolNoRestart,
                                             handoffInbox: mayControl ? handoffProposalDirectory.path : nil,
                                             handoffPlans: mayControl ? handoffPlansDirectory.path : nil,
                                             crossReviewInbox: supportsCrossReview ? crossReviewRequestDirectory.path : nil,
                                             backlog: backlog,
                                             appState: appState,
                                             scheduleControl: scheduleControl,
                                             codingWorkerDir: codingWorkerDir,
                                             chatArchiveDir: mayControl && id == coordinator.chat?.id ? chatArchiveDirectory.path : nil,
                                             autoArchiveControlDir: appState ? autoArchiveControlDirectory.path : nil,
                                             coldOffloadControlDir: appState ? coldOffloadControlDirectory.path : nil,
                                             chatControl: mayControl && id == coordinator.chat?.id ? chatControlAccess() : nil,
                                             coordinator: isCoordinator,
                                             autonomySelfCheckDir: mayControl && host != nil && ChatDirectory.autonomySelfCheckAllowed(roleID: resolvedRole?.id, coordinator: isCoordinator)
                                                 ? autonomySelfCheck.directory.path : nil,
                                             batchPoolDir: batchPoolDir,
                                             settingsProposalsDir: appState ? SettingsProposalInbox.ensureChatFolder(forChatID: id, directory: settingsProposalDirectory)?.path : nil,
                                             maxObservationBytes: coordinatorObservationBytes(isCoordinator, agent: chat.nativeSession?.connection)) + review
    }
    /// Reserve the final tool scope before Codex creates an in-memory-only empty thread.
    /// `projectPath` is the chat's folder; in a worktree it differs from the project's own path, so `projectID` names the project.
    func initialChatDirectoryArguments(id: String, agent: AgentConnectionID, projectPath: String,
                                       projectID: UUID? = nil,
                                       projectName: String? = nil,
                                       permissions: AgentPermissionProfile,
                                       roleID: String? = nil,
                                       scheduled: Bool = false, coordinator: Bool = false, autonomousBacklog: Bool = false,
                                       script: URL? = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/server.py")) -> [String]? {
        guard traits(agent).contains(.chatDirectory), let script,
              FileManager.default.fileExists(atPath: script.path) else { return nil }
        let diagnostics = permissions.shell == .off ? nil : projectPath
        // The same scheduled scope as `chatDirectoryArguments`.
        if scheduled, diagnostics == nil { return nil }
        let host = diagnostics.flatMap { ChatDirectory.hostApplication(bundle: hostBundle.bundle, executable: hostBundle.executable, project: $0) }
        let autonomousBacklog = autonomousBacklog || AgentRoleID.isAutonomousBacklogWorker(roleID)
        let isIntegrator = roleID == AgentRoleID.autonomyBatchIntegrator
        let isAutonomousWorker = autonomousBacklog || isIntegrator || AgentRoleID.hasFixWorkerProfile(roleID)
        let resolvedName = projectName ?? URL(fileURLWithPath: projectPath).lastPathComponent
        let backlog = scheduled ? nil : ChatDirectory.BacklogConfiguration(
            projectPath: projectPath,
            projectName: resolvedName,
            hub: backlogHub,
            allowWrites: !autonomousBacklog && !isIntegrator && roleID != AgentRoleID.autonomyVideoGuideWorker && BacklogHub.allowsWrites(permissions, coordinator: coordinator && !scheduled)
        )
        let mayControl = !scheduled && !isAutonomousWorker
        let appState = mayControl && ChatDirectory.appStateAllowed(roleID: roleID, coordinator: coordinator && !scheduled)
        let scheduleControl = appState && ChatDirectory.scheduleWriteAllowed(roleID: roleID) ? scheduleControlDirectory.path : nil
        let supportsCrossReview = mayControl && AgentIntegrationFactory.planReview.defaultReviewer(for: agent) != nil
        let project = projectID.flatMap { id in state.projects.first { $0.id == id } } ?? state.projects.first { $0.path == projectPath }
        let codingWorkerDir = codingWorkerDirectoryPath(
            chatID: id,
            connection: agent,
            project: project,
            roleID: roleID,
            useSubagents: project.flatMap { newChatSubagentChoices[$0.id] },
            isInteractive: mayControl && !coordinator
        )
        let batchPoolDir = mayControl || !scheduled && isIntegrator ? batchPoolDirectoryPath(roleID: roleID, coordinator: coordinator, folder: projectPath) : nil
        let poolNoRestart = mayControl && batchPoolDir != nil && ChatDirectory.worktreeMainRoot(for: projectPath) != nil
        return ChatDirectory.serverArguments(script: script.path, snapshot: scheduled ? nil : chatDirectoryFile.path, chat: id,
                                             index: scheduled ? nil : chatSearchIndexFile.path, root: scheduled ? nil : Locations.root.path,
                                             diagnosticsProject: diagnostics, host: host, noRestart: scheduled || isAutonomousWorker,
                                             poolNoRestart: poolNoRestart,
                                             handoffInbox: mayControl ? handoffProposalDirectory.path : nil,
                                             handoffPlans: mayControl ? handoffPlansDirectory.path : nil,
                                             crossReviewInbox: supportsCrossReview ? crossReviewRequestDirectory.path : nil,
                                             backlog: backlog,
                                             appState: appState,
                                             scheduleControl: scheduleControl,
                                             codingWorkerDir: codingWorkerDir,
                                             chatArchiveDir: coordinator && mayControl ? chatArchiveDirectory.path : nil,
                                             autoArchiveControlDir: appState ? autoArchiveControlDirectory.path : nil,
                                             coldOffloadControlDir: appState ? coldOffloadControlDirectory.path : nil,
                                             chatControl: coordinator && mayControl ? chatControlAccess() : nil,
                                             coordinator: coordinator && !scheduled,
                                             autonomySelfCheckDir: mayControl && host != nil && ChatDirectory.autonomySelfCheckAllowed(roleID: roleID, coordinator: coordinator)
                                                 ? autonomySelfCheck.directory.path : nil,
                                             batchPoolDir: batchPoolDir,
                                             settingsProposalsDir: appState ? SettingsProposalInbox.ensureChatFolder(forChatID: id, directory: settingsProposalDirectory)?.path : nil,
                                             maxObservationBytes: coordinatorObservationBytes(coordinator && !scheduled, agent: agent)) + (crossReviews[id]?.arguments ?? [])
    }
    /// The read-only server of an assistant that investigates one of its projects; nil for every other project. `investigatorDir` must already hold the project's
    /// scope (`HostGitReadOnlyMailbox.writeScope`), or the server does not start.
    func assistantInvestigatorDirectoryArguments(for projectID: UUID, investigatorDir: URL,
                                                 script: URL? = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/server.py")) -> [String]? {
        guard let project = state.projects.first(where: { $0.id == projectID && !$0.isRemoved }),
              let script, FileManager.default.fileExists(atPath: script.path) else { return nil }
        return ChatDirectory.assistantInvestigatorArguments(
            script: script.path, investigatorDir: investigatorDir.path, snapshot: chatDirectoryFile.path, index: chatSearchIndexFile.path,
            root: Locations.root.path, project: project, enabledProjects: state.resolvedAssistantEnabledProjects,
            host: ChatDirectory.hostApplication(bundle: hostBundle.bundle, executable: hostBundle.executable, project: project.path))
    }
    /// What an assistant investigation of one project may read; nil refuses it. Adapters run it only inside the external boundary.
    func assistantInvestigatorAccess(for projectID: UUID, investigatorDir: URL, instructions: String? = nil, outputSchemaJSON: String? = nil,
                                     script: URL? = Bundle.main.resourceURL?.appendingPathComponent("ChatDirectoryRuntime/server.py")) -> AgentAssistantInvestigationAccess? {
        guard let project = project(projectID),
              let arguments = assistantInvestigatorDirectoryArguments(for: projectID, investigatorDir: investigatorDir, script: script) else { return nil }
        return .init(projectID: projectID, projectDirectory: URL(fileURLWithPath: project.path, isDirectory: true),
                     investigatorServerArguments: arguments, instructions: instructions, outputSchemaJSON: outputSchemaJSON)
    }

    /// Antigravity adds its own lower ceiling to every chat (`SwitchboardMCPServers.chatDirectoryArguments`).
    private func coordinatorObservationBytes(_ isCoordinator: Bool, agent: AgentConnectionID?) -> Int? {
        isCoordinator && agent?.agent != .antigravity ? ChatDirectory.coordinatorObservationBudgetBytes : nil
    }

    /// `park_branch` for the chats of a project with the shared verification queue; the app checks the chat again at each call.
    private func batchPoolDirectoryPath(roleID: String?, coordinator: Bool, folder: String?) -> String? {
        guard ChatDirectory.batchPoolAllowed(roleID: roleID, coordinator: coordinator), let folder,
              ChatDirectory.supportsVerifyBuild(projectPath: folder) else { return nil }
        return batchPoolDirectory.path
    }

    func codingWorkerDirectoryPath(chatID: String, connection: AgentConnectionID?, project: Project?,
                                   roleID: String?, useSubagents: Bool?, isInteractive: Bool) -> String? {
        guard isInteractive,
              connection?.agent == .antigravity,
              useSubagents != false,
              ChatDirectory.codingWorkerAllowed(roleID: roleID),
              resolvedCodingWorker(for: project).enabled else { return nil }
        return CodingWorkerInbox.ensureChatDirectory(chatID: chatID, root: codingWorkerInboxRoot).path
    }
    /// Remembers the chats the user names in a message to this chat (`switchboard-chat:<ID>`, a chat ID or its agent
    /// session ID), so this chat may inspect them. IDs of unknown chats are ignored.
    func noteChatReferences(chatID: String, text: String) {
        guard chat(chatID)?.isWakeupAudit != true else { return }
        let found = ChatReferences.identifiers(in: text)
        var named = found.compactMap { id in
            let chatIDs = [id] + ChatLink.knownIDPrefixes.map { $0 + id }
            return state.chats.first { chatIDs.contains($0.id.lowercased()) || $0.nativeSession?.nativeID.lowercased() == id }?.id
        }.filter { $0 != chatID }
        // The first reference adds the server to the launch, which restarts a live CLI and would end its background
        // tasks and sub-agents; it waits for a message sent while none run.
        let backgroundWork = activity.hasBackgroundActivity(for: chatID)
        if backgroundWork, ChatReferences.load(chat: chatID).isEmpty {
            if !named.isEmpty { deferredChatReferences[chatID, default: []] += named }
            return
        }
        named += deferredChatReferences.removeValue(forKey: chatID) ?? []
        guard !named.isEmpty else { return }
        do { try ChatReferences.record(named, chat: chatID) }
        catch { AppLog.delivery.error("Chat references not saved: \(error.localizedDescription, privacy: .public)") }
    }
    var chatDirectoryFile: URL { Locations.root.appendingPathComponent(ChatDirectory.fileName) }
    /// Chats named while the chat's CLI ran background work; recorded with its next message.
    /// Rewrites the snapshot the chat directory server reads; removes it when no active chat exists.
    func refreshChatDirectory(now: Date = Date(), file customFile: URL? = nil) async {
        let file = customFile ?? chatDirectoryFile
        let listed = activeChats.filter { !$0.isScheduledRecord && !$0.isWakeupAudit }
        guard !listed.isEmpty else {
            directoryHistoryCache.removeAll()
            lastChatDirectoryContent = nil
            await ChatDirectory.removeAsync(at: file); return
        }
        let activeIDs = Set(listed.lazy.map(\.id))
        directoryHistoryCache = directoryHistoryCache.filter { activeIDs.contains($0.key) }
        let context = chatStateContext()
        var entries: [ChatDirectory.Entry] = []
        for chat in listed {
            let messages: [TranscriptItem]
            if let cached = directoryHistoryCache[chat.id], cached.updated == chat.updated { messages = cached.messages }
            else {
                messages = ((try? await store.recentMessages(conversationID: chat.id, limit: ChatDirectory.messageCount)) ?? []).filter { $0.kind != "refusal" }
                directoryHistoryCache[chat.id] = (chat.updated, messages)
            }
            let running = isChatWorking(chat.id)
            entries.append(.init(id: chat.id, title: chat.title, project: state.projects.first { $0.id == chat.projectID }?.name ?? "",
                                 agent: agentName(chat.nativeSession?.connection),
                                 state: ChatDirectory.state(chatState(chat, context), unread: chat.hasUnreadResponse), detail: attentionDetail(chat),
                                 activity: running ? runActivity(threadID: chat.id).status : nil, updated: chat.updated,
                                 messages: messages.map { .init(role: $0.kind, text: $0.text, origin: $0.origin) },
                                 runningBackgroundTasks: runningBackgroundTaskLabels(for: chat.id), projectID: chat.projectID.uuidString))
        }
        let projectEntries = state.projects.filter { !$0.isRemoved }.map {
            handoffProjectEntry($0)
        }
        let providers = handoffDirectoryProviders()
        let defaultProvider = appDefaultHandoffAgent().agent.rawValue
        if let last = lastChatDirectoryContent,
           last.file == file, last.chats == entries, last.projects == projectEntries,
           last.providers == providers, last.defaultProvider == defaultProvider {
            return
        }
        do {
            try await ChatDirectory.writeAsync(.init(generatedAt: now, chats: entries, projects: projectEntries,
                                                     handoffProviders: providers, defaultHandoffProvider: defaultProvider), to: file)
            lastChatDirectoryContent = (file, entries, projectEntries, providers, defaultProvider)
        }
        catch { AppLog.delivery.error("Chat directory snapshot failed: \(error.localizedDescription, privacy: .public)") }
    }
    /// Up to 10 running background tasks and sub-agents of a chat as `id: title`, or nil when none run.
    func runningBackgroundTaskLabels(for chatID: String) -> [String]? {
        let running = activity.runningBackgroundTasks(for: chatID).map { ($0.id, $0.title) }
            + activity.runningSubagents(for: chatID).map { ($0.id, $0.title) }
        return running.isEmpty ? nil : running.prefix(10).map { "\($0.0): \(ActivityDetail.oneLine($0.1, limit: 80))" }
    }
    /// Updates an already written snapshot after an agent connects, signs in or lists its models.
    func republishChatDirectoryProviders() {
        guard let last = lastChatDirectoryContent,
              last.providers != handoffDirectoryProviders() || last.defaultProvider != appDefaultHandoffAgent().agent.rawValue else { return }
        Task { [weak self] in await self?.refreshChatDirectory(file: last.file) }
    }
    private func handoffProjectEntry(_ project: Project) -> ChatDirectory.ProjectEntry {
        var models: [String: String] = [:], efforts: [String: String] = [:]
        for agent in agentIDs {
            let model = resolvedDefaultModel(agent, project: project.id), effort = resolvedDefaultEffort(agent, project: project.id)
            if !model.isEmpty { models[agent.agent.rawValue] = model }
            if !effort.isEmpty { efforts[agent.agent.rawValue] = effort }
        }
        return .init(id: project.id.uuidString, name: project.name, hidden: project.isHidden ? true : nil,
                     defaultModels: models.isEmpty ? nil : models, defaultEfforts: efforts.isEmpty ? nil : efforts,
                     defaultProvider: projectDefaultHandoffAgent(for: project.id)?.agent.rawValue)
    }
    /// Providers, aliases and models the handoff tools resolve a named model against.
    func handoffDirectoryProviders() -> [ChatDirectory.HandoffProvider] {
        AgentIntegrationFactory.planReview.providers.map { provider in
            let agent = provider.connection, state = agentState(agent), registered = isRegistered(agent)
            return .init(id: agent.agent.rawValue, name: handoffProviderName(agent), names: Array(provider.names).sorted(),
                         aliases: provider.aliases, modelPrefix: provider.modelPrefix, installed: registered && state.installed,
                         connected: registered && state.connected && state.authenticated,
                         models: registered ? handoffModelOptions(for: agent).map {
                             .init(id: $0.id, title: $0.title, efforts: allowedHandoffEfforts(for: agent, modelID: $0.id))
                         } : [])
        }
    }
    /// A chat whose unpaused queue will send next; a restart in that gap would leave it paused.
}
