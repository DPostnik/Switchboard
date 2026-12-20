import Foundation
import ContextCore
import ContextTranscript
import AgentContract

@MainActor extension DeskModel {
    func remoteSnapshot(projects: Set<String>) async -> RemoteSnapshot {
        await refreshSettingsProposalsAsync()
        await refreshHandoffProposalsAsync()
        let selected = state.visibleProjects.filter { projects.contains($0.id.uuidString) }
        let selectedIDs = Set(selected.map(\.id))
        var chats: [RemoteChat] = []
        var projectApprovals: [String: [RemoteApproval]] = [:]
        for chat in state.chats where selectedIDs.contains(chat.projectID) && !chat.isArchived {
            let requests = remoteSettingsProposals.approvals(chat: chat.id, sharedProjects: projects)
            if !requests.isEmpty { projectApprovals[chat.id] = requests }
        }
        let handoffsByChat = handoffProposalsByChat
        let defaultHandoffAgentTag = profile(defaultHandoffAgent())?.remoteAgent
        let awaitingApproval = Set(pending.map(\.threadID)).union(projectApprovals.keys).union(handoffsByChat.keys)
        let enabled = state.chats.filter { selectedIDs.contains($0.projectID) && !$0.isArchived }
        let phoneChats = enabled.sorted(by: {
            if awaitingApproval.contains($0.id) != awaitingApproval.contains($1.id) { return awaitingApproval.contains($0.id) }
            return $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated
        }).prefix(RemoteSnapshot.fullPreviewChatLimit)
        // Beyond the top 20 full-preview chats, publish the remaining active chats (macOS and web) up to the
        // 60-chat snapshot cap with only their latest few messages so the payload stays compact.
        let phoneIDs = Set(phoneChats.map(\.id))
        let additionalChats = enabled.filter { !phoneIDs.contains($0.id) }.sorted(by: {
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            let lhsBusy = isBusy(threadID: $0.id), rhsBusy = isBusy(threadID: $1.id)
            if lhsBusy != rhsBusy { return lhsBusy }
            return $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated
        }).prefix(WebChats.snapshotLimit)
        for chat in Array(phoneChats) + additionalChats {
            let messages: [TranscriptItem]
            if chat.id == chatID { messages = items }
            else {
                // Publication runs on every model change; decode stored transcripts only when they changed.
                let revision = await store.transcriptRevision(conversationID: chat.id)
                if let cached = remoteHistoryCache[chat.id], cached.revision == revision, cached.session == chat.nativeSession {
                    messages = cached.messages
                } else {
                    messages = (try? await store.recentMessages(conversationID: chat.id, limit: 20)) ?? []
                    remoteHistoryCache[chat.id] = (revision, chat.nativeSession, messages)
                }
            }
            let approvals = pending.filter { $0.threadID == chat.id }.compactMap { action -> RemoteApproval? in
                guard case .approval(let canAllow) = action.interaction.kind else { return nil }
                return RemoteApproval(id: action.id, fullDetails: action.interaction.details, canAllow: canAllow,
                                      canAllowTurn: action.interaction.canAllowTurn, canAllowChat: action.interaction.canAllowChat)
            }
            let allApprovals = (projectApprovals[chat.id] ?? []) + approvals
            let shown = phoneIDs.contains(chat.id) ? 20 : WebChats.snapshotMessages
            var remote = RemoteChat(id: chat.id, project: chat.projectID.uuidString, title: chat.title,
                running: isBusy(threadID: chat.id), messages: messages.filter { ["user", "assistant"].contains($0.kind) }.suffix(shown).map {
                    RemoteMessage(id: $0.id, role: $0.kind, fullText: $0.text)
                }, approvals: allApprovals, turn: runs[chat.id]?.turnID)
            if chat.isWebVisible { remote.web = true }
            if chat.chatSearch == true { remote.chatSearch = true }
            remote.pinned = chat.isPinned
            remote.keepActive = chat.isProtectedFromAutoArchive
            remote.updated = Self.remoteTimestampFormatter.string(from: chat.updated)
            remote.sidebarOrder = chat.sidebarOrder
            if let unreadCompletionID = chat.unreadCompletionID {
                remote.unread = true
                remote.unreadCompletionID = unreadCompletionID
            }
            if remote.running, let run = runs[chat.id] {
                // The host replaces this with the current tool call when it saw one.
                remote.activity = activity.statuses[chat.id].map { String($0.prefix(RemoteChat.activityLimit)) }
                remote.runningSince = run.turnID.flatMap { turnStarts[chat.id + ":" + $0] }.map { Self.remoteTimestampFormatter.string(from: $0) }
                if let progress = activity.turnProgress[chat.id], progress.turnID == run.turnID, progress.hasVisibleContent {
                    remote.progress = RemoteTurnProgress(state: progress, formatDate: Self.remoteTimestampFormatter.string(from:))
                }
            }
            if let reviewState = chat.crossReview {
                remote.crossReview = RemoteCrossReview(
                    state: reviewState,
                    formatDate: Self.remoteTimestampFormatter.string(from:),
                    modelTitle: { self.crossReviewModelTitle($0) }
                )
            }
            if chat.isScheduledRecord { remote.readOnly = true; remote.supportsPhotos = false }
            remote.agent = profile(chat.nativeSession?.connection)?.remoteAgent
            if !chat.isScheduledRecord, let project = selected.first(where: { $0.id == chat.projectID }), traits(chat.nativeSession?.connection).contains(.remoteChatSettings) {
                remote.settings = remoteSettings(chat, project: project)
            }
            let chatHandoffs = (handoffsByChat[chat.id] ?? []).prefix(RemoteHandoffProposal.chatLimit).map { proposal in
                let countdown = handoffPlanCountdown(forProposalID: proposal.id)
                let approvedStep: HandoffPlanApprovedStep? = {
                    guard let planID = proposal.planID, let stepID = proposal.stepID else { return nil }
                    let control = handoffPlanControl(for: planID)
                    return control.approvedSteps[stepID.lowercased()] ?? control.approvedSteps[stepID]
                }()
                let proposalDefaultAgent = approvedStep.flatMap { profile($0.agent)?.remoteAgent } ?? defaultHandoffAgentTag
                return RemoteHandoffProposal(
                    id: proposal.id,
                    targetProjectID: proposal.targetProjectID.uuidString,
                    targetProjectName: proposal.targetProjectName,
                    title: proposal.title,
                    prompt: proposal.prompt,
                    useWorktree: proposal.wantsWorktree ? true : nil,
                    createdAt: Self.remoteTimestampFormatter.string(from: proposal.createdAt),
                    defaultAgent: proposalDefaultAgent,
                    defaultModel: approvedStep?.model,
                    defaultEffort: approvedStep?.effort,
                    launching: launchingHandoffProposalIDs.contains(proposal.id) ? true : nil,
                    planID: proposal.planID?.lowercased(),
                    stepID: proposal.stepID?.lowercased(),
                    stepPosition: proposal.stepPosition,
                    totalSteps: proposal.totalSteps,
                    countdownSeconds: countdown?.remainingSeconds,
                    countdownFireAt: countdown.map { Self.remoteTimestampFormatter.string(from: $0.fireAt) }
                )
            }
            if !chatHandoffs.isEmpty { remote.handoffs = chatHandoffs }
            remote.handoffPlan = remoteHandoffPlan(for: chat)
            publishRemoteWork(chat, into: &remote)
            chats.append(remote)
        }
        // Existing chats' settings list the models of the agent whose chats the phone may configure.
        let settingsOptions = remoteSettingsAgent.map { agent in
            agentState(agent).models.map { remoteModelOption($0, agent: agent) }
        } ?? []
        // New-chat models of every ready agent: the default agent's first, then the others in registration order.
        let lists = agentIDs.map { id in (id, remoteReady(id) ? remoteNewChatModels(id) : []) }.filter { !$0.1.isEmpty }
        let ordered = lists.filter { $0.0 == state.defaultConnection } + lists.filter { $0.0 != state.defaultConnection }
        let newChatModels = ordered.flatMap(\.1)
        // The phone's preselected model and effort for a project's new chat: the project default, else the app's.
        func defaultModel(_ project: UUID) -> String {
            guard let (lead, options) = ordered.first else { return state.model }
            let configured = resolvedDefaultModel(lead, project: project)
            return options.contains(where: { $0.id == configured }) ? configured : options.first?.id ?? state.model
        }
        func defaultEffort(_ project: UUID, model: String) -> String? {
            guard let (lead, options) = ordered.first,
                  let option = options.first(where: { $0.id == model }),
                  let efforts = option.efforts, !efforts.isEmpty else { return nil }
            let configured = resolvedDefaultEffort(lead, project: project)
            return efforts.contains(configured) ? configured : option.defaultEffort
        }
        var attentionByProject: [UUID: [RemoteAttentionItem]] = [:]
        for item in attention.open {
            guard let projectID = attentionProjectID(for: item),
                  projects.contains(projectID.uuidString) else { continue }
            var list = attentionByProject[projectID] ?? []
            guard list.count < RemoteAttentionItem.projectLimit else { continue }
            let canRestore: Bool? = item.threadID.flatMap { threadID in
                guard let chat = state.chats.first(where: { $0.id == threadID && $0.projectID == projectID }),
                      !chat.isScheduledRecord, chat.chatSearch != true else { return nil }
                return true
            }
            list.append(RemoteAttentionItem(
                id: item.id.uuidString.lowercased(),
                kind: item.kind.rawValue,
                jobName: item.jobName,
                text: item.text,
                detail: item.detail,
                threadID: item.threadID,
                canRestoreChat: canRestore,
                created: Self.remoteTimestampFormatter.string(from: item.created),
                lastSeen: Self.remoteTimestampFormatter.string(from: item.lastSeen),
                occurrences: item.occurrences
            ))
            attentionByProject[projectID] = list
        }
        return RemoteSnapshot(projects: selected.map {
            let defaultModel = defaultModel($0.id)
            var project = RemoteProject(id: $0.id.uuidString, name: $0.name, canCreateChat: canCreateRemoteChat)
            project.canSearchChats = canStartChatSearch ? true : nil
            project.models = settingsOptions
            project.newChatModels = newChatModels
            let projectRole = $0.chatRole(roleCatalog)
            project.settings = RemoteChatSettings(options: RemoteChatOptions(model: defaultModel, effort: defaultEffort($0.id, model: defaultModel)),
                projectAccess: RemoteAccessMode(rawValue: projectRole.legacyAccessMode.rawValue)!, canEdit: !newChatModels.isEmpty,
                projectRole: projectRole.id, roles: remoteRoles(),
                addOns: Self.remoteAddOnOptions(remoteAllowedAddOns(project: $0)), projectAddOns: Self.remoteAddOnIDs(Self.projectAddOns($0)))
            project.attention = attentionByProject[$0.id]
            return project
        }, chats: chats)
    }
    /// Resolves the project an `AttentionItem` belongs to, preferring its chat and falling back to its scheduled job.
    func attentionProjectID(for item: AttentionItem) -> UUID? {
        if let threadID = item.threadID,
           let chat = state.chats.first(where: { $0.id == threadID }) {
            return chat.projectID
        }
        if let jobID = item.jobID,
           let job = jobLedger.jobs.first(where: { $0.id == jobID }) {
            return job.projectID
        }
        return nil
    }
    /// Full user and assistant messages of a published chat, the latest `limit`: the open chat from memory,
    /// others from the store, decoded again only when the stored transcript changed. Nil for an unknown chat.
    func webMessages(_ id: String, limit: Int) async -> [TranscriptItem]? {
        guard let chat = state.chats.first(where: { $0.id == id }) else { return nil }
        if id == chatID { return Array(items.filter { ["user", "assistant"].contains($0.kind) }.suffix(limit)) }
        let revision = await store.transcriptRevision(conversationID: id)
        if let cached = webHistoryCache[id], cached.revision == revision, cached.session == chat.nativeSession, cached.limit == limit { return cached.messages }
        // A failed read publishes nothing rather than an empty chat.
        guard let messages = try? await store.recentMessages(conversationID: id, limit: limit) else { return nil }
        webHistoryCache[id] = (revision, chat.nativeSession, limit, messages)
        return messages
    }
    /// Drops the cached full messages of chats the cloud no longer shows.
    func keepWebHistory(_ shown: Set<String>) {
        webHistoryCache = webHistoryCache.filter { shown.contains($0.key) }
    }
    /// Desktop queue identity of a message a phone queued; the suffix is its command ID.
    static let phoneQueuePrefix = "local-user:phone:"
    /// Pending questions and forms, the desktop queue and whether the phone may queue or interrupt-and-send now.
    /// The host withdraws the phone actions while the cloud schema cannot carry them.
    private func publishRemoteWork(_ chat: Chat, into remote: inout RemoteChat) {
        let interactions = pending.filter { $0.threadID == chat.id }.compactMap { RemoteInteraction($0.interaction) }
        remote.interactions = interactions.isEmpty ? nil : Array(interactions.prefix(RemoteInteraction.chatLimit))
        let queued = queuedMessages.filter { $0.threadID == chat.id }
        let run = runs[chat.id] ?? ChatRunState()
        if !queued.isEmpty {
            let claimed = claimedQueueIDs
            remote.queue = queued.prefix(RemoteQueuedMessage.chatLimit).map { message in
                RemoteQueuedMessage(id: message.id, text: message.text,
                                    command: message.id.hasPrefix(Self.phoneQueuePrefix) ? String(message.id.dropFirst(Self.phoneQueuePrefix.count)) : nil,
                                    claimed: claimed.contains(message.id) ? true : nil)
            }
            if queued.count > RemoteQueuedMessage.chatLimit { remote.queueCount = queued.count }
            // A priority message pauses the queue only until its interruption completes.
            if run.queuePaused && run.priorityMessageID == nil && !run.sending { remote.queuePaused = true }
        }
        let open = !chat.isScheduledRecord && !chat.isArchived && chatIsAvailable(chat.id) && !isChangingChat(chat.id)
            && chatConnected(chat.id) && chatAuthenticated(chat.id)
        remote.canQueue = open
        remote.canInterrupt = open && run.running && run.turnID != nil && !run.sending && run.priorityMessageID == nil
    }
    static func projectAddOns(_ project: Project) -> Set<RoleAddOn> { Set((project.chatRoleAddOns ?? []).compactMap(RoleAddOn.init(rawValue:))) }
    static func remoteAddOnIDs(_ addOns: Set<RoleAddOn>) -> [String] { RoleAddOn.allCases.filter(addOns.contains).map(\.rawValue) }
    static func remoteAddOnOptions(_ addOns: Set<RoleAddOn>) -> [RemoteAddOnOption] {
        RoleAddOn.allCases.filter(addOns.contains).map { RemoteAddOnOption(id: $0.rawValue, name: $0.title, summary: $0.summary, symbol: $0.symbol) }
    }
    /// Add-ons the phone may turn on: only those the project's chat default (role and project add-ons) already grants,
    /// so a phone's add-on never widens a chat beyond the project default (audit M3). The chat's role is the phone's own
    /// choice (`remoteRoles`).
    func remoteAllowedAddOns(project: Project) -> Set<RoleAddOn> {
        let base = project.chatRole(roleCatalog).profile(for: project, addOns: Self.projectAddOns(project), sharedRoots: sharedRoots)
        return Set(RoleAddOn.allCases.filter { addOn in
            var widened = base
            addOn.apply(to: &widened)
            return widened == base
        })
    }
    /// The add-ons a phone command asks for, or nil when it names none. Unknown ids and add-ons outside `allowed` fail closed.
    func remoteAddOns(_ options: RemoteChatOptions?, allowed: Set<RoleAddOn>) throws -> Set<RoleAddOn>? {
        guard let ids = options?.addOns else { return nil }
        var result: Set<RoleAddOn> = []
        for id in ids {
            guard let addOn = RoleAddOn(rawValue: id), allowed.contains(addOn) else { throw RemoteFailure.invalidCommand }
            result.insert(addOn)
        }
        return result
    }
    /// The phone offers the desktop composer's roles, Operator included, whatever the project's role is (user decision
    /// 2026-12-01, PERMISSIONS.md section 4): the phone signs in as the same owner who picks roles on the Mac.
    private func remoteRoles() -> [RemoteRoleOption] {
        roleCatalog.interactive.map { RemoteRoleOption(id: $0.id, name: $0.title) }
    }
    /// The role a phone command asks for, or nil to inherit. `role` wins over the legacy `access`; an unknown role fails closed.
    func remoteRole(_ options: RemoteChatOptions?) throws -> AgentRole? {
        if let id = options?.role {
            guard let role = roleCatalog.interactive.first(where: { $0.id == id }) else { throw RemoteFailure.invalidCommand }
            return role
        }
        return options?.access.map { AgentRoleCatalog.preset(AccessMode(rawValue: $0.rawValue)!.legacyRoleID) }
    }
    func remoteSettings(_ chat: Chat, project: Project) -> RemoteChatSettings {
        let projectRole = project.chatRole(roleCatalog), role = chat.resolvedRole(in: project, catalog: roleCatalog)
        let addOns = chat.resolvedAddOns(in: project)
        let conn = chat.nativeSession?.connection
        let hasModels = traits(conn).contains(.catalogModels)
            ? !(modelCatalog(conn)?.runnable.isEmpty ?? true)
            : !agentState(conn).models.isEmpty
        return RemoteChatSettings(options: RemoteChatOptions(model: chat.model,
            access: chat.inheritsProjectRole ? nil : RemoteAccessMode(rawValue: role.legacyAccessMode.rawValue), role: chat.inheritsProjectRole ? nil : role.id,
            addOns: Self.remoteAddOnIDs(addOns), effort: chat.effort.flatMap { $0.isEmpty ? nil : $0 }),
            projectAccess: RemoteAccessMode(rawValue: projectRole.legacyAccessMode.rawValue)!,
            canEdit: agentState(conn).connected && agentState(conn).authenticated
                && hasModels && !isChangingChat(chat.id) && !isBusy(threadID: chat.id)
                && !pending.contains(where: { $0.threadID == chat.id }) && !queuedMessages.contains(where: { $0.threadID == chat.id }),
            projectRole: projectRole.id, roles: remoteRoles(),
            // Turning off is always allowed; turning on only within the project default.
            addOns: Self.remoteAddOnOptions(remoteAllowedAddOns(project: project).union(addOns)), projectAddOns: Self.remoteAddOnIDs(Self.projectAddOns(project)))
    }
    func remoteModel(_ options: RemoteChatOptions, agent: AgentConnectionID?) throws -> AgentModelInfo {
        guard let model = agentState(agent).models.first(where: { $0.id == options.model }) else { throw RemoteFailure.invalidCommand }
        return model
    }
    /// The agent whose chats the phone may configure (model and role).
    var remoteSettingsAgent: AgentConnectionID? { firstAgent(with: .remoteChatSettings) }
    /// A phone may start a chat on any ready agent, independent of the desktop's default agent.
    func remoteReady(_ id: AgentConnectionID) -> Bool {
        agentState(id).connected && agentState(id).authenticated
    }
    private func remoteModelOption(_ info: AgentModelInfo, agent: AgentConnectionID, tag: String? = nil) -> RemoteModelOption {
        let hidden = profile(agent)?.hiddenComposerEfforts ?? []
        let efforts = info.efforts.filter { !hidden.contains($0) }
        let preferred = profile(agent)?.sessionDefault?.effort
        let defaultEffort: String? = efforts.isEmpty ? nil : (
            preferred.flatMap { efforts.contains($0) ? $0 : nil }
            ?? (efforts.contains(info.defaultEffort) ? info.defaultEffort : efforts.first)
        )
        return RemoteModelOption(id: info.id, name: info.displayName, agent: tag,
                                 efforts: efforts.isEmpty ? nil : efforts, defaultEffort: defaultEffort)
    }
    /// Models the phone may start a chat with on this agent: the listed ones, or the catalog models the pinned build runs.
    func remoteNewChatModels(_ id: AgentConnectionID) -> [RemoteModelOption] {
        guard let tag = profile(id)?.remoteAgent else { return [] }
        if traits(id).contains(.catalogModels) {
            let catalog = modelCatalog(id)
            // Maximum is hidden for every Claude model, matching desktop ModelChip.
            let efforts = (catalog?.efforts ?? []).map(\.id).filter { $0 != "max" }
            let defaultEffort = efforts.isEmpty ? nil : (catalog?.defaultEffort.id ?? efforts.first)
            return (catalog?.runnable ?? []).map {
                RemoteModelOption(id: $0.id, name: $0.name, agent: tag,
                                  efforts: efforts.isEmpty ? nil : efforts, defaultEffort: defaultEffort)
            }
        }
        return agentState(id).models.map { remoteModelOption($0, agent: id, tag: tag) }
    }
    private var canCreateRemoteChat: Bool { agentIDs.contains(where: remoteReady) }
}
