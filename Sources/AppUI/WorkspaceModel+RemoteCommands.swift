import Foundation
import AppCore
import AppTranscript
import AgentContract

extension RemoteCommand {
    /// Sent by an open page every 30 seconds, not by the user.
    var isPresenceHeartbeat: Bool { kind == Self.controlKind && (try? control())?.action == RemoteControl.presenceHeartbeat }
}

@MainActor extension WorkspaceModel {
    private func createRemoteChat(_ command: RemoteCommand) async throws -> String {
        guard !hasChat(command.chat),
              let project = state.projects.first(where: { $0.id.uuidString == command.project }) else { throw RemoteFailure.invalidCommand }
        let options = command.settings?.options
        // The command carries only a model ID; the Mac resolves its agent (the first registered one that offers the model).
        // Older phones without options mean the agent whose chats the phone configures.
        let agent = options.map { remoteAgent(offering: $0.model) } ?? remoteSettingsAgent
        guard let agent, remoteReady(agent), let client = client(agent) else { throw RemoteFailure.invalidCommand }
        let model: String, effort: String, route = RequestRoute.direct
        if let options {
            model = options.model
            effort = try remoteEffort(options.effort, model: options.model, agent: agent, project: project.id)
        } else {
            model = resolvedDefaultModel(agent, project: project.id)
            effort = resolvedDefaultEffort(agent, project: project.id)
        }
        let explicitRole = try remoteRole(options)
        let role = explicitRole ?? project.chatRole(roleCatalog)
        let explicitAddOns = try remoteAddOns(options, allowed: remoteAllowedAddOns(project: project, role: role))
        // Persist the stable app ID before sending. Native identity never comes from the phone.
        // Include staged remote attachment grants before session creation so `deliver` keeps the same worker scope.
        let basePermissions = role.profile(for: project, addOns: explicitAddOns ?? Self.projectAddOns(project), sharedRoots: sharedRoots, catalog: roleCatalog)
        let permissions = RemoteAttachmentInbox.access(basePermissions, project: project.id, projectPath: project.path, chat: command.chat)
        if let support = agentState(agent).descriptor?.permissions, !support.unmet(permissions).isEmpty {
            throw RemoteFailure.invalidCommand
        }
        let chromeGrant = try await UserChromeControl.shared.grant(chat: command.chat, projectRoot: project.path,
            allowed: state.userChromeEnabled != false && permissions.effective.browser == .appAndUserChrome)
        let mailGrant = try await MailBroker.shared.grant(chat: command.chat, connectors: permissions.effective.connectors, scheduled: false)
        let memoryGrant = initialMemoryGrant(project: project, roleID: role.id, scheduled: false)
        noteChatReferences(chatID: command.chat, text: command.text)
        let session = try await client.createSession(projectPath: project.path, permissions: permissions,
                                                     model: model, route: route, userChromeGrant: chromeGrant, mailGrant: mailGrant,
                                                     memoryGrant: memoryGrant,
                                                     chatDirectory: initialChatDirectoryArguments(id: command.chat, agent: agent, projectPath: project.path, projectID: project.id, projectName: project.name, permissions: permissions, roleID: role.id))
        guard !hasChat(command.chat),
              ConversationIdentity.appID(for: session.nativeID, in: state, connection: session.connection) == nil else { throw RemoteFailure.invalidCommand }
        var chat = Chat(session: session, projectID: project.id, title: ChatTitle.placeholder(), model: model)
        chat.id = command.chat; chat.effort = effort; chat.route = route
        chat.roleID = explicitRole?.id; chat.accessMode = explicitRole?.legacyAccessMode; chat.inheritsProjectAccess = explicitRole == nil
        chat.roleAddOns = explicitAddOns.map(Self.remoteAddOnIDs)
        if command.createsWebChat { chat.webSince = Date() }
        state.chats.append(chat)
        try await store.save(state)
        loadedThreads.insert(chat.id)
        let prompt = try command.photoPrompt(directory: Locations.root.appendingPathComponent("mobile-photos", isDirectory: true))
        let outcome = await deliver(text: prompt, project: project, threadID: chat.id, localID: "local-user:remote:" + command.id,
                      selectedModel: model, selectedEffort: effort)
        if outcome.isAcceptedOrQueued { generateChatTitle(chat.id, firstMessage: command.text, model: model, route: route) }
        return outcome.isAcceptedOrQueued ? "submitted" : "uncertain"
    }
    /// The first registered ready agent that offers the model; a command carries only the model's ID.
    private func remoteAgent(offering model: String) -> AgentConnectionID? {
        agentIDs.first { remoteReady($0) && remoteNewChatModels($0).contains { $0.id == model } }
    }
    /// The requested effort when the model takes it, else the project's default level or, if the model lacks that, the model's own.
    private func remoteEffort(_ requested: String?, model: String, agent: AgentConnectionID, project: UUID) throws -> String {
        let preferred = resolvedDefaultEffort(agent, project: project)
        if traits(agent).contains(.catalogModels) {
            guard let requested else { return preferred }
            guard modelCatalog(agent)?.isDispatchableEffort(requested) == true else { throw RemoteFailure.invalidCommand }
            return requested
        }
        let info = try remoteModel(RemoteChatOptions(model: model), agent: agent)
        if let requested {
            guard info.efforts.contains(requested) || requested == info.defaultEffort else { throw RemoteFailure.invalidCommand }
            return requested
        }
        return info.efforts.isEmpty || info.efforts.contains(preferred) ? preferred : info.defaultEffort
    }
    /// The routine a command names, which must belong to the command's shared project.
    private func remoteJob(_ command: RemoteCommand, _ control: RemoteControl) async throws -> ManagedJob {
        await ensureSchedulerReady()
        guard state.remoteProjectIDs.contains(command.project), let id = control.job.flatMap(UUID.init(uuidString:)),
              let job = jobLedger.jobs.first(where: { $0.id == id && $0.projectID?.uuidString == command.project }) else { throw RemoteFailure.invalidCommand }
        return job
    }
    private func remoteJobRun(_ command: RemoteCommand, _ control: RemoteControl) async throws -> JobRun {
        let job = try await remoteJob(command, control)
        guard let id = control.request.flatMap(UUID.init(uuidString:)),
              let run = jobLedger.runs.first(where: { $0.id == id && $0.jobID == job.id }) else { throw RemoteFailure.invalidCommand }
        return run
    }
    /// A job that runs or is about to run keeps its settings.
    private func canRemoteChangeJob(_ id: UUID) -> Bool {
        schedulerReady && !schedulerStopping && !scheduledQuota.launching.contains(id)
            && !jobLedger.runs.contains { $0.jobID == id && $0.status.active }
    }
    /// App actions outside chats. Each one checks its own object; an unknown action is rejected.
    private func runRemoteControl(_ command: RemoteCommand) async throws -> String {
        let control = try command.control()
        switch control.action {
        case RemoteControl.runJob:
            let job = try await remoteJob(command, control), id = job.id
            // Reserved here, not in the task: a second command must not pass these checks before the task runs.
            guard command.chat == RemoteControl.jobChatPrefix + id.uuidString.lowercased(),
                  RoutineRunIndex(runs: jobLedger.runs, selectedJobID: nil).runBlocker(job, schedulerReady: schedulerReady) == nil,
                  reserveJobLaunch(id) else { throw RemoteFailure.invalidCommand }
            AppLog.remote.notice("Remote client starts scheduled job \(id.uuidString, privacy: .public)")
            // Admission can take seconds; the project's routines report the run itself.
            Task { await launchReservedJob(id) }
            return "submitted"
        case RemoteControl.toggleJob:
            var job = try await remoteJob(command, control)
            guard let enabled = control.enabled, !job.isManual, canRemoteChangeJob(job.id) else { throw RemoteFailure.invalidCommand }
            guard job.enabled != enabled else { return "submitted" }
            job.enabled = enabled
            // Saving pauses a one-time job whose time has passed and drops a wait for quota, so check first.
            guard (try? job.validate()) != nil, !enabled || (try? job.schedule.next(after: Date())) != nil else { throw RemoteFailure.invalidCommand }
            guard await saveJob(job) else { throw RemoteFailure.uncertain }
            return "submitted"
        case RemoteControl.deleteJob:
            let id = try await remoteJob(command, control).id
            guard canRemoteChangeJob(id) else { throw RemoteFailure.invalidCommand }
            AppLog.remote.notice("Remote client deletes scheduled job \(id.uuidString, privacy: .public)")
            await deleteJob(id)
            guard !jobLedger.jobs.contains(where: { $0.id == id }) else { throw RemoteFailure.uncertain }
            return "submitted"
        case RemoteControl.stopJobRun:
            let run = try await remoteJobRun(command, control)
            if run.status.active {
                // An agent can take seconds to stop; the routine reports the run's end.
                Task { await stopJob(run) }
                return "submitted"
            }
            guard run.status == .waitingForQuota, schedulerReady else { throw RemoteFailure.invalidCommand }
            await stopJob(run)
            guard jobLedger.runs.first(where: { $0.id == run.id })?.status.blocksDuplicate != true else { throw RemoteFailure.uncertain }
            return "submitted"
        case RemoteControl.checkJobQuota:
            let run = try await remoteJobRun(command, control)
            guard run.status == .waitingForQuota, schedulerReady, !schedulerStopping,
                  !scheduledQuota.checking.contains(run.id), !scheduledQuota.cleanup.contains(run.id) else { throw RemoteFailure.invalidCommand }
            // It returns when the resumed run ends.
            Task { await checkScheduledQuotaWait(run.id, manual: true) }
            return "submitted"
        case RemoteControl.cardAction:
            guard let card = control.card, let action = control.cardAction, let digest = control.digest,
                  command.chat == RemoteControl.cardChatPrefix + digest else { throw RemoteFailure.invalidCommand }
            // The digest is compared with the newest data, so the body's visibility must come from the same data.
            await projectOverviews.reread()
            guard !shuttingDown, let project = overviewModuleProjects.first(where: { $0.id.uuidString == command.project }) else { throw RemoteFailure.invalidCommand }
            // What the web could show: a body that did not fit into the published copy was read there only after `overview_card_body`.
            let published = remoteOverview(project, RoutineRunIndex(runs: jobLedger.runs, selectedJobID: nil)).cards?.first { $0.id == card }
            let request = OverviewActionRequest(id: command.id.lowercased(), projectID: project.id, cardID: card, actionID: action, digest: digest, input: control.input)
            do { try await overviewActions.submit(request, remote: true, bodyVisible: published != nil && (published?.bodyOnMac != true || control.bodyLoaded == true)) } catch {
                AppLog.remote.notice("Card action from the web refused: \(String(describing: error), privacy: .public)")
                throw RemoteFailure.invalidCommand
            }
            return "submitted"
        case RemoteControl.unlockCard:
            guard let request = control.request, let digest = control.digest, command.chat == RemoteControl.cardChatPrefix + digest,
                  overviewActions.records.contains(where: { $0.id == request && $0.projectID.uuidString == command.project && $0.digest == digest }),
                  overviewActions.unlock(request) else { throw RemoteFailure.invalidCommand }
            return "submitted"
        case RemoteControl.cancelAutoReady:
            guard let itemKey = control.itemKey, !itemKey.isEmpty, command.chat == RemoteControl.autoReadyChatPrefix + itemKey,
                  let project = state.projects.first(where: { $0.id.uuidString == command.project && !$0.isRemoved }),
                  state.remoteProjectIDs.contains(project.id.uuidString),
                  autoReadyOverviewItems(projectID: project.id).contains(where: { $0.id == itemKey && $0.canCancel }) else { throw RemoteFailure.invalidCommand }
            do { try await autonomyBacklogExecutor.cancelAutoReady(itemKey: itemKey) } catch { throw RemoteFailure.invalidCommand }
            return "submitted"
        case RemoteControl.backlogAction:
            return try await runRemoteBacklogAction(command, control)
        case RemoteControl.backlogCardAction:
            return try await runRemoteBacklogCardAction(command, control)
        case RemoteControl.retryBacklogGrooming:
            return try await runRemoteBacklogGroomingRetry(command, control)
        case RemoteControl.dismissAutonomyEvent:
            guard let eventID = control.eventID, command.chat == RemoteControl.autonomyEventChatPrefix + eventID,
                  state.remoteProjectIDs.contains(command.project),
                  state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }) else { throw RemoteFailure.invalidCommand }
            // Only what the web can list: deliverables of shared projects.
            let shared = autonomyIntake.overviewEvents.filter { event in
                event.kind == .deliverables && event.projectID.map { state.remoteProjectIDs.contains($0.uuidString) } != false
            }
            let dismissed = eventID == RemoteControl.allDeliverables ? shared : shared.filter { $0.id == UUID(uuidString: eventID) }
            guard !dismissed.isEmpty else { throw RemoteFailure.invalidCommand }
            dismissDeliverablesEvents(dismissed)
            return "submitted"
        case RemoteControl.resolveAutonomyEvent:
            guard let rawID = control.eventID, let eventID = UUID(uuidString: rawID), command.chat == RemoteControl.autonomyEventChatPrefix + rawID,
                  state.remoteProjectIDs.contains(command.project),
                  state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }),
                  // An event of the whole app is shown in any shared project.
                  let event = (autonomyIntake.openOverviewEvents + autonomyIntake.overviewEvents).first(where: {
                      $0.id == eventID && ($0.projectID == nil || $0.projectID?.uuidString == command.project)
                  }) else { throw RemoteFailure.invalidCommand }
            guard event.resolvedAt == nil else { return "submitted" }
            resolveAutonomyOverviewEvent(event)
            await autonomyIntake.settle()
            // The ledger only logs a failed write.
            guard !(autonomyIntake.openOverviewEvents + autonomyIntake.overviewEvents).contains(where: { $0.id == eventID && $0.resolvedAt == nil }) else {
                throw RemoteFailure.uncertain
            }
            return "submitted"
        case RemoteControl.archiveInboxNote:
            guard let file = control.file, RemoteControl.isInboxNoteFile(file), command.chat == RemoteControl.inboxNotePrefix + file,
                  state.remoteProjectIDs.contains(command.project),
                  state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }),
                  // Only what the web can list.
                  backlogStore.inboxReconcileReport?.problems.contains(where: { $0.file == file }) == true else { throw RemoteFailure.invalidCommand }
            do { try await backlogStore.archiveInboxNote(file: file, model: self) } catch is ClientFailure { throw RemoteFailure.invalidCommand }
            return "submitted"
        case RemoteControl.presenceHeartbeat:
            guard command.chat.hasPrefix(RemoteControl.presenceChatPrefix),
                  state.remoteProjectIDs.contains(command.project),
                  state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }) else { throw RemoteFailure.invalidCommand }
            let now = coordinatorAutomation.clock()
            userActivityClock.recordRemoteHeartbeat(at: now)
            if control.typing == true, let targetChatID = control.chat, !targetChatID.isEmpty,
               state.chats.contains(where: { $0.id == targetChatID && $0.projectID.uuidString == command.project && !$0.isArchived }) {
                noteRemoteTypingDraft(chatID: targetChatID, at: now)
            }
            return "submitted"
        case RemoteControl.setIdleTakeoverOptOut:
            guard let targetChatID = control.chat, !targetChatID.isEmpty,
                  let disabled = control.disabled,
                  command.chat == RemoteControl.takeoverOptOutChatPrefix + targetChatID,
                  state.remoteProjectIDs.contains(command.project),
                  let index = state.chats.firstIndex(where: {
                      $0.id == targetChatID && $0.projectID.uuidString == command.project && !$0.isArchived && !$0.isCoordinator && !$0.isWakeupAudit && !$0.isScheduledRecord
                  }) else { throw RemoteFailure.invalidCommand }
            let previous = state.chats[index].coordinatorTakeoverOptOut
            state.chats[index].disableIdleTakeover = disabled
            do { try await store.save(state) }
            catch {
                if let current = chatIndex(targetChatID) { state.chats[current].coordinatorTakeoverOptOut = previous }
                throw error
            }
            return "submitted"
        case RemoteControl.setHandoffHidden:
            guard let targetChatID = control.chat, !targetChatID.isEmpty,
                  let proposalID = control.proposalID, RemoteHandoffProposal.isValidID(proposalID),
                  let hidden = control.hidden,
                  command.chat == RemoteControl.handoffHiddenChatPrefix + proposalID,
                  state.remoteProjectIDs.contains(command.project),
                  state.chats.contains(where: { $0.id == targetChatID && $0.projectID.uuidString == command.project && !$0.isArchived }) else {
                throw RemoteFailure.invalidCommand
            }
            await refreshHandoffProposalsAsync()
            guard handoffProposals.contains(where: { $0.id == proposalID && $0.sourceChatID == targetChatID }) else {
                throw RemoteFailure.invalidCommand
            }
            let previous = state.hiddenHandoffProposalIDs
            if applyHandoffProposalHidden(proposalID, hidden: hidden) {
                do { try await store.save(state) }
                catch {
                    state.hiddenHandoffProposalIDs = previous
                    throw error
                }
            }
            return "submitted"
        case RemoteControl.setProjectHidden:
            guard let hidden = control.hidden, command.chat == RemoteControl.projectHiddenPrefix + command.project.lowercased(),
                  state.remoteProjectIDs.contains(command.project),
                  let id = state.projects.first(where: { $0.id.uuidString == command.project && !$0.isRemoved })?.id else { throw RemoteFailure.invalidCommand }
            guard hidden ? state.hideProject(id) : state.showProject(id) else { return "submitted" }
            do { try await store.save(state) }
            catch {
                if hidden { state.showProject(id) } else { state.hideProject(id) }
                throw error
            }
            if hidden, projectID == id {
                projectID = state.visibleProjects.first?.id
                newChat()
            }
            return "submitted"
        case RemoteControl.uiActions:
            guard command.chat.hasPrefix(RemoteControl.uiActionsChatPrefix),
                  state.remoteProjectIDs.contains(command.project),
                  state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }),
                  let rawEvents = control.events, !rawEvents.isEmpty, rawEvents.count <= RemoteControl.maxUIActionsPerBatch else {
                throw RemoteFailure.invalidCommand
            }
            try rawEvents.forEach { try $0.validate() }
            let mapped = rawEvents.compactMap { $0.toUIActionEvent() }
            guard !mapped.isEmpty else { throw RemoteFailure.invalidCommand }
            await uiActionLedger.recordBatch(mapped)
            return "submitted"
        case RemoteControl.startCoordinator:
            guard command.chat == RemoteControl.coordinatorChatPrefix + RemoteControl.newCoordinatorChat,
                  state.remoteProjectIDs.contains(command.project),
                  state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }),
                  let text = control.input, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw RemoteFailure.invalidCommand }
            let outcome = try await coordinator.startFromRemote(text: text, expectedChatID: control.chat, chatID: WebChats.prefix + command.id.lowercased(),
                                                                localID: "local-user:remote:" + command.id, agent: try control.agent.map(remoteCoordinatorAgent))
            return outcome.isAcceptedOrQueued ? "submitted" : "uncertain"
        case RemoteControl.setCoordinatorAgent:
            try requireRemoteProject(command)
            guard let tag = control.agent, control.chat == nil || control.chat == coordinator.chat?.id else { throw RemoteFailure.invalidCommand }
            try await coordinator.selectFromRemote(agent: remoteCoordinatorAgent(tag))
            return "submitted"
        case RemoteControl.setAutonomyEnabled:
            try requireRemoteProject(command)
            guard control.enabled == false else { throw refuseWithoutConfirmation(control.action, target: DirectDangerousAction.autonomyTarget) }
            setCoordinatorAutonomyEnabled(false)
            try await store.save(state)
            return "submitted"
        case RemoteControl.setProjectAutonomyMode:
            try requireRemoteProject(command)
            guard let mode = control.input.flatMap(ProjectAutonomyMode.init(rawValue:)),
                  let project = state.projects.first(where: { $0.id.uuidString == command.project }) else { throw RemoteFailure.invalidCommand }
            guard mode <= project.resolvedAutonomyMode else { throw refuseWithoutConfirmation(control.action, target: command.project) }
            updateProjectAutonomyMode(project.id, mode)
            try await store.save(state)
            return "submitted"
        case RemoteControl.handOffAutonomousTasks:
            try requireRemoteProject(command)
            return try await handOffAutonomousTasks(command, control)
        case RemoteControl.dismissChatWaiting:
            guard let targetChatID = control.chat, !targetChatID.isEmpty,
                  command.chat == RemoteControl.chatWaitingPrefix + targetChatID,
                  state.remoteProjectIDs.contains(command.project),
                  let targetChat = state.chats.first(where: {
                      $0.id == targetChatID && $0.projectID.uuidString == command.project && !$0.isArchived && !$0.isCoordinator && !$0.isWakeupAudit
                  }),
                  case .waiting(let waiting) = chatState(targetChat, chatStateContext()) else { throw RemoteFailure.invalidCommand }
            switch waiting {
            case .reply, .failed, .coordinatorPaused:
                clearChatWaiting(targetChatID, resolved: control.resolved ?? true)
            case .important where control.resolved != false:
                guard await resolveChatAttention(targetChatID) else { throw RemoteFailure.uncertain }
            default: throw RemoteFailure.invalidCommand
            }
            return "submitted"
        case RemoteControl.answerChatQuestion:
            guard let targetChatID = control.chat, !targetChatID.isEmpty,
                  let option = control.input, !option.isEmpty,
                  let checkedAt = control.digest, !checkedAt.isEmpty,
                  command.chat == RemoteControl.chatAnswerPrefix + targetChatID,
                  state.remoteProjectIDs.contains(command.project),
                  let targetChat = state.chats.first(where: {
                      $0.id == targetChatID && $0.projectID.uuidString == command.project && !$0.isArchived && !$0.isCoordinator && !$0.isWakeupAudit
                  }),
                  let check = targetChat.currentTurnCheck,
                  Self.remoteTimestampFormatter.string(from: check.checkedUpdatedAt) == checkedAt else { throw RemoteFailure.invalidCommand }
            let outcome = await answerQuestion(targetChatID, option: option, checkedAt: check.checkedUpdatedAt)
            switch outcome {
            case .accepted, .queued: return "submitted"
            case .unknown: return "uncertain"
            case .rejected: throw RemoteFailure.invalidCommand
            }
        case RemoteControl.refreshAccountLimits:
            let trimmed = control.input?.trimmingCharacters(in: .whitespacesAndNewlines)
            let requestedProvider = (trimmed?.isEmpty == false) ? trimmed : nil
            let expectedChat = RemoteControl.accountLimitsChatPrefix + (requestedProvider ?? RemoteControl.allAccountLimits)
            guard command.chat == expectedChat,
                  state.remoteProjectIDs.contains(command.project),
                  state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }) else {
                throw RemoteFailure.invalidCommand
            }
            let targets: [AgentConnectionID]
            if let requestedProvider {
                guard let id = selectableAgentIDs.first(where: {
                    (profile($0)?.remoteAgent ?? AccountLimitsSnapshot.providerKind($0.agent)) == requestedProvider
                }) else { throw RemoteFailure.invalidCommand }
                targets = [id]
            } else {
                targets = selectableAgentIDs
            }
            guard !targets.isEmpty else { throw RemoteFailure.invalidCommand }
            AppLog.remote.notice("Remote client refreshes account limits for \(requestedProvider ?? RemoteControl.allAccountLimits, privacy: .public)")
            Task {
                for id in targets {
                    if !traits(id).contains(.sharedEngine) && !agentState(id).connected {
                        await connect(id)
                    }
                    await refreshLimits(id)
                }
            }
            return "submitted"
        case RemoteControl.runBackupNow, RemoteControl.configureBackup:
            guard state.remoteProjectIDs.contains(command.project),
                  state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }) else {
                throw RemoteFailure.invalidCommand
            }
            if control.action == RemoteControl.runBackupNow {
                try runRemoteBackupNow()
            } else {
                guard let config = control.backupConfig else { throw RemoteFailure.invalidCommand }
                try await configureRemoteBackup(config)
            }
            return "submitted"
        case RemoteControl.restoreColdSession:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.restoreColdSessionPrefix)
            guard let chat = chat(id), coldSessionNotice(for: chat) != nil else { throw RemoteFailure.invalidCommand }
            // The download takes longer than a command may; `RemoteChat.coldSession` reports the result.
            Task { await restoreColdSessionNow(forChat: id) }
            return "submitted"
        case RemoteControl.runColdOffloadNow:
            try requireRemoteProject(command)
            try runRemoteColdOffloadNow()
            return "submitted"
        case RemoteControl.cancelColdOffload:
            try requireRemoteProject(command)
            await cancelColdOffloadBatch()
            return "submitted"
        case RemoteControl.resetSkippedColdSessions:
            try requireRemoteProject(command)
            try await resetSkippedColdSessions()
            return "submitted"
        case RemoteControl.retryQueue:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.queueRetryChatPrefix)
            guard !isWorktreeMissing(forChat: id) else { markChatWorktreeMissing(id); throw RemoteFailure.invalidCommand }
            // Starting an agent takes seconds; the queue state reports the result.
            Task { await retryQueue(threadID: id) }
            return "submitted"
        case RemoteControl.clearQueue:
            clearQueue(threadID: try remoteControlChat(command, control, prefix: RemoteControl.queueClearChatPrefix))
            try await store.save(state)
            return "submitted"
        case RemoteControl.archiveChat:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.archiveChatPrefix)
            guard let chat = chat(id), !chat.isCoordinator, !chat.isWakeupAudit else { throw RemoteFailure.invalidCommand }
            if isWorktreeMissing(forChat: id) {
                guard await archiveMissingWorktreeChat(id, source: .remote) else { throw RemoteFailure.invalidCommand }
                return "submitted"
            }
            guard canArchiveChat(id) else { throw RemoteFailure.invalidCommand }
            guard await setChatArchived(id, archived: true, revealArchive: false, source: .remote, openRestored: false) else { throw RemoteFailure.uncertain }
            if chatID == id { leaveRemovedChat() }
            return "submitted"
        case RemoteControl.compactChat:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.compactChatPrefix)
            guard canCompactChat(id) else { throw RemoteFailure.invalidCommand }
            guard await compactChat(id) else { throw RemoteFailure.uncertain }
            return "submitted"
        case RemoteControl.setDefaultModel:
            guard let model = control.model, let projectOnly = control.projectOnly,
                  command.chat == RemoteControl.defaultModelPrefix + command.project.lowercased(),
                  state.remoteProjectIDs.contains(command.project),
                  let project = state.projects.first(where: { $0.id.uuidString == command.project && !$0.isRemoved }),
                  let agent = remoteAgent(offering: model) else { throw RemoteFailure.invalidCommand }
            let effort = try remoteEffort(control.effort, model: model, agent: agent, project: project.id)
            saveDefaultModel(agent: agent, model: model, effort: effort, projectID: project.id, projectOnly: projectOnly)
            try await store.save(state)
            return "submitted"
        case RemoteControl.deleteChat:
            guard control.confirmed == true, let id = control.chat, command.chat == RemoteControl.deleteChatPrefix + id,
                  state.remoteProjectIDs.contains(command.project),
                  let chat = chat(id), chat.projectID.uuidString == command.project, canRemoteDeleteChat(chat) else { throw RemoteFailure.invalidCommand }
            // An unknown result stays unknown: the journal refuses this command again, and nothing here repeats it.
            guard await deleteChat(id) else { throw RemoteFailure.uncertain }
            return "submitted"
        case RemoteControl.stopCrossReview:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.stopCrossReviewPrefix)
            guard crossReviews[id] != nil else { throw RemoteFailure.invalidCommand }
            try await stopRemoteWork(id)
            return "submitted"
        case RemoteControl.stopCodingWorker:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.stopCodingWorkerPrefix)
            guard isCodingWorkerActive(chatID: id) else { throw RemoteFailure.invalidCommand }
            // Before the stop, which lets the queue go on once the worker's process is gone.
            pauseQueue(id, owner: .user)
            stopCodingWorker(chatID: id, reason: .userStopped)
            return "submitted"
        case RemoteControl.retryStuckTurn:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.retryStuckTurnPrefix)
            guard let turn = control.digest, runs[id]?.turnID == turn, canRetryStuckTurn(id), !isChangingChat(id) else { throw RemoteFailure.invalidCommand }
            // An unconfirmed interruption sends nothing again.
            guard await retryStuckTurn(id) else { throw RemoteFailure.uncertain }
            return "submitted"
        case RemoteControl.limitResume:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.limitResumePrefix)
            guard let chat = chat(id), let resume = chat.limitResume, !isBusy(threadID: id) else { throw RemoteFailure.invalidCommand }
            switch control.input {
            case RemoteControl.armLimitResume where !resume.isArmed && limitResumeReset(chat) != nil: armLimitResume(id)
            case RemoteControl.cancelLimitResume where resume.isArmed: cancelLimitResume(id)
            case RemoteControl.dismissLimitResume: dropLimitResume(id)
            default: throw RemoteFailure.invalidCommand
            }
            try await store.save(state)
            return "submitted"
        case RemoteControl.stopBackgroundTask:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.stopBackgroundTaskPrefix)
            let task = control.input.flatMap { $0.isEmpty ? nil : $0 }
            if let task {
                let statuses = (backgroundTasks[id] ?? []).filter { $0.id == task }.map(\.status)
                    + (subagents[id] ?? []).filter { $0.id == task }.map(\.status)
                if !statuses.contains(.running) {
                    // The phone may still show a row that stopped a moment ago: the wanted state is already reached.
                    guard statuses.contains(.stopped) else { throw RemoteFailure.invalidCommand }
                    return "submitted"
                }
            }
            guard await stopBackgroundTasks(threadID: id, task: task) else { throw RemoteFailure.uncertain }
            return "submitted"
        case RemoteControl.setTurnProgressAutoSummary:
            try requireRemoteProject(command)
            guard let enabled = control.enabled else { throw RemoteFailure.invalidCommand }
            objectWillChange.send()
            UserDefaults.standard.set(enabled, forKey: TurnProgress.autoSummaryPreferenceKey)
            return "submitted"
        case RemoteControl.setLanguage:
            try requireRemoteProject(command)
            guard let language = control.language.flatMap(AppLanguage.init(rawValue:)) else { throw RemoteFailure.invalidCommand }
            language.save()
            L10n.use(language)
            // Its entries hold text in the previous language.
            remoteChatCache.removeAll()
            objectWillChange.send()
            mobileRemote.requestPublication(immediate: true)
            directRemote.publishNow()
            return "submitted"
        case RemoteControl.dismissHostNotice:
            try requireRemoteProject(command)
            // A newer notice than the one the user saw stays.
            func isSeen(_ text: String?) -> Bool { text == nil || control.digest == nil || RemoteHostNotices.clip(text) == control.digest }
            switch control.input {
            case RemoteControl.errorNotice where isSeen(error): error = nil
            case RemoteControl.warningNotice where isSeen(warning): warning = nil
            default: throw RemoteFailure.invalidCommand
            }
            return "submitted"
        case RemoteControl.dismissHostHealthAlert:
            try requireRemoteProject(command)
            guard let alert = hostHealthAlert else { return "submitted" }
            guard control.digest == alert.eventID else { throw RemoteFailure.invalidCommand }
            dismissedHostHealthEventID = alert.eventID
            return "submitted"
        case RemoteControl.flushVerificationPool:
            try requireRemoteProject(command)
            guard let digest = control.digest, let project = state.projects.first(where: { $0.id.uuidString == command.project }),
                  await flushBatchPool(projectPath: project.path, expectedPoolDigest: digest) == .started else { throw RemoteFailure.invalidCommand }
            return "submitted"
        case RemoteControl.dismissPoolFailure:
            try requireRemoteProject(command)
            guard let id = control.digest, command.project == autonomyBacklogExecutor.hostProject?.uuidString,
                  batchReleases.dismissFailure(id) else { throw RemoteFailure.invalidCommand }
            return "submitted"
        case RemoteControl.answerInteraction:
            let id = try remoteControlChat(command, control, prefix: RemoteControl.answerInteractionPrefix)
            // The digest proves that the client loaded the request that waits now, with every field.
            guard let handle = control.interaction.flatMap(UUID.init(uuidString:)), let given = control.answers?.values, let digest = control.digest,
                  let action = pending.first(where: { $0.threadID == id && $0.interaction.id == handle }),
                  digest == RemoteInteraction.fullDigest(for: action.interaction),
                  let answers = try? RemoteInteraction.validateFull(answers: given, for: action.interaction),
                  chatConnected(id), chatAuthenticated(id) else { throw RemoteFailure.invalidCommand }
            try await answerRemote(action, response: .answers(answers))
            return "submitted"
        case RemoteControl.narrowProjectAccess:
            try requireRemoteProject(command)
            guard command.chat == RemoteControl.narrowProjectAccessPrefix + command.project.lowercased(), let operation = control.cardAction, let value = control.input,
                  let project = state.projects.first(where: { $0.id.uuidString == command.project }) else { throw RemoteFailure.invalidCommand }
            try narrowProjectAccess(project, operation: operation, value: value)
            try await store.save(state)
            return "submitted"
        case RemoteControl.assistantDecisionFeedback:
            let id = try await sharedAssistantDecision(control), feedback = control.input ?? ""
            try await assistantCommand { try await recordAssistantDecisionFeedback(decisionID: id, feedback: feedback, overrideReason: control.overrideReason) }
            return "submitted"
        case RemoteControl.assistantRedoDecision:
            let id = try await sharedAssistantDecision(control), feedback = control.input ?? "", digest = control.digest ?? ""
            // A published change is refused here: a command carries no confirmation.
            _ = try await assistantCommand { try await redoAssistantDecision(decisionID: id, feedback: feedback, expectedDigest: digest, origin: .supabase, confirmationToken: nil) }
            return "submitted"
        case RemoteControl.assistantBriefingDismiss:
            guard let scope = control.scope.flatMap(AssistantBriefingDismissScope.init(rawValue:)) else { throw RemoteFailure.invalidCommand }
            if control.projectOnly == true { try requireRemoteProject(command) }
            let project = control.projectOnly == true ? UUID(uuidString: command.project) : nil
            try await assistantCommand { try await dismissAssistantBriefing(scope: scope, id: control.id, episodeKey: control.episodeKey, projectID: project) }
            return "submitted"
        case RemoteControl.assistantPlanAction:
            guard let id = control.runID.flatMap(UUID.init(uuidString:)), let action = control.planAction.flatMap(AssistantPlanUserAction.init(rawValue:)), let digest = control.digest,
                  let run = try await autonomyIntake.ledger.assistantRun(id), state.remoteProjectIDs.contains(run.projectID.uuidString) else { throw RemoteFailure.invalidCommand }
            let result = try await assistantCommand { try await handleAssistantPlanAction(runID: id, action: action, expectedDigest: digest) }
            guard result == .approved || result == .dismissed else { throw RemoteFailure.invalidCommand }
            return "submitted"
        case RemoteControl.setAssistantMode:
            guard let mode = control.mode.flatMap(AssistantMode.init(rawValue:)) else { throw RemoteFailure.invalidCommand }
            guard !Self.raisesAssistant(state.resolvedAssistantMode, to: mode) else { throw refuseWithoutConfirmation(control.action, target: mode.rawValue) }
            await setAssistantMode(mode, reason: "remote")
            try await store.save(state)
            return "submitted"
        case RemoteControl.setOfflineBacklogWorker:
            try requireRemoteProject(command)
            guard let enabled = control.enabled, let project = UUID(uuidString: command.project) else { throw RemoteFailure.invalidCommand }
            guard enabled else { throw refuseWithoutConfirmation(control.action, target: command.project) }
            setOfflineBacklogWorker(projectID: project, enabled: true)
            try await store.save(state)
            return "submitted"
        case RemoteControl.setProjectDeliveryBoundary:
            try requireRemoteProject(command)
            guard let boundary = control.deliveryBoundary.flatMap(ProjectDeliveryBoundary.init(rawValue:)), let project = UUID(uuidString: command.project) else { throw RemoteFailure.invalidCommand }
            guard boundary == .client else { throw refuseWithoutConfirmation(control.action, target: command.project) }
            await setProjectDeliveryBoundary(projectID: project, boundary: boundary)
            try await store.save(state)
            return "submitted"
        case RemoteControl.setAssistantProjectEnabled:
            try requireRemoteProject(command)
            guard let enabled = control.enabled, let project = UUID(uuidString: command.project) else { throw RemoteFailure.invalidCommand }
            guard !enabled else { throw refuseWithoutConfirmation(control.action, target: command.project) }
            await setAssistantProjectEnabled(projectID: project, enabled: false)
            try await store.save(state)
            return "submitted"
        case RemoteControl.addProject, RemoteControl.deleteProject, RemoteControl.launchPlanStepFullAccess, RemoteControl.widenProjectRole,
             RemoteControl.enableProjectAddOn, RemoteControl.addProjectFolder, RemoteControl.grantProjectFolderWrite,
             RemoteControl.enableProjectAccessPreset, RemoteControl.relocateProject, RemoteControl.runOverviewCardAction,
             RemoteControl.enableAutonomy, RemoteControl.clearAutonomyPause, RemoteControl.installWatchdog, RemoteControl.raiseProjectAutonomyMode,
             RemoteControl.confirmManualLive, RemoteControl.applySettingsProposal, RemoteControl.cancelOrphanTrain, RemoteControl.runNeedsNetworkStandard:
            throw refuseWithoutConfirmation(control.action, target: control.input ?? command.project)
        default: throw RemoteFailure.invalidCommand
        }
    }
    /// A command carries no confirmation, whichever channel brought it.
    private func refuseWithoutConfirmation(_ action: String, target: String) -> RemoteFailure {
        if case .failure(let refusal) = directConfirmationGate.consume(token: nil, origin: .supabase, action: action, target: target) {
            AppLog.remote.notice("Remote command \(action, privacy: .public) refused: \(refusal.rawValue, privacy: .public)")
        }
        return .invalidCommand
    }
    private enum SettingsProposalDecision { case done, notApplied, uncertain }
    /// Applies or declines a request that `RemoteSettingsProposals.take` handed out, then continues the chat that asked.
    private func decideSettingsProposal(_ review: SettingsProposalReview, allow: Bool, chat: String) async -> SettingsProposalDecision {
        let outcome: SettingsProposalOutcome = allow ? .afterApply(review, notes: proposalBoundaryNotes(review)) : .rejected
        if allow, !applyReviewedSettingsProposal(review) { return .notApplied }
        guard SettingsProposalInbox.remove(review.id, directory: settingsProposalDirectory) else {
            persist()
            return .uncertain
        }
        await refreshSettingsProposalsAsync()
        // A failed durable save is uncertain, never a false success or an invitation to resend.
        if allow {
            guard await saveSettingsDecision() else { return .uncertain }
            persist()
        }
        // Use the same fixed continuation as a desktop decision, without proposal-supplied text.
        if queueContinuation(chat, text: outcome.message()) {
            guard await saveSettingsDecision() else { return .uncertain }
        }
        AppLog.lifecycle.notice("Web resolved settings proposal \(review.id, privacy: .public): \(allow ? "allow" : "deny", privacy: .public)")
        return .done
    }
    private func saveSettingsDecision() async -> Bool {
        do { try await store.save(state); return true } catch {
            self.error = error.localizedDescription
            persist()
            return false
        }
    }
    private static func raisesAssistant(_ current: AssistantMode, to mode: AssistantMode) -> Bool {
        switch mode {
        case .off: false
        case .shadow: current == .off
        case .live: current != .live
        }
    }
    private func sharedAssistantDecision(_ control: RemoteControl) async throws -> UUID {
        guard let id = control.decisionID.flatMap(UUID.init(uuidString:)), let decision = try await autonomyIntake.ledger.assistantDecision(id),
              state.remoteProjectIDs.contains(decision.projectID.uuidString) else { throw RemoteFailure.invalidCommand }
        return id
    }
    /// A definite refusal rejects the command. A failed write may still have changed something, so its outcome stays unknown.
    private func assistantCommand<Result>(_ work: () async throws -> Result) async throws -> Result {
        do { return try await work() } catch let failure as AssistantBriefingFailure where failure != .storage { throw RemoteFailure.invalidCommand }
    }
    private func remoteCoordinatorAgent(_ tag: String) throws -> AgentConnectionID {
        guard let agent = coordinator.agents.first(where: { remoteCoordinatorAgentTag($0) == tag }) else { throw RemoteFailure.invalidCommand }
        return agent
    }
    /// Whether `RemoteControl.archiveChat` would archive the chat now; nil for a chat it never archives.
    func canRemoteArchiveChat(_ chat: Chat, worktreeMissing: Bool) -> Bool? {
        guard !chat.isArchived, !chat.isCoordinator, !chat.isWakeupAudit, !chat.isScheduledRecord else { return nil }
        guard worktreeMissing else { return canArchiveChat(chat.id) }
        // The checks of `archiveMissingWorktreeChat`, which does not need the agent.
        return !isChangingChat(chat.id) && !isSummarizingArchiveChat(chat.id) && !isChatBusy(chat.id)
            && !pending.contains { $0.threadID == chat.id } && archiveBlockReason(chat.id) == nil
    }
    /// A remote delete never stops work, unlike the Mac's own one.
    func canRemoteDeleteChat(_ chat: Chat) -> Bool {
        !chat.isCoordinator && !chat.isWakeupAudit && canExplicitlyDeleteChat(chat.id) && !codingWorkerHoldsChat(chat.id)
            && !isCrossReviewActive(chatID: chat.id) && !activity.hasBackgroundActivity(for: chat.id)
    }
    /// An archived chat that a remote message restores before it is delivered.
    func canRemoteSendToArchivedChat(_ chat: Chat) -> Bool {
        chat.isArchived && !chat.isScheduledRecord && !chat.isWakeupAudit && chat.chatSearch != true
            && !isWorktreeMissing(forChat: chat.id) && !isChangingChat(chat.id) && chatIsAvailable(chat.id)
            && chatConnected(chat.id) && chatAuthenticated(chat.id) && canExplicitlyDeleteChat(chat.id)
            && !codingWorkerHoldsChat(chat.id) && !queuedMessages.contains { $0.threadID == chat.id }
            && coordinatorRestoreRefusal(chat.id) == nil
    }
    /// Restores the archived chat of a `send` command in the background and lists it on the web again.
    private func restoreForRemoteSend(_ command: RemoteCommand) async throws {
        guard let chat = chat(command.chat), chat.projectID.uuidString == command.project, canRemoteSendToArchivedChat(chat),
              await setChatArchived(chat.id, archived: false, revealArchive: false, source: .send, openRestored: false),
              let index = chatIndex(chat.id) else { throw RemoteFailure.invalidCommand }
        state.chats[index].webSince = Date()
        try await store.save(state)
    }
    private func requireRemoteProject(_ command: RemoteCommand) throws {
        guard state.remoteProjectIDs.contains(command.project),
              state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }) else { throw RemoteFailure.invalidCommand }
    }
    /// Every operation only takes a right away that the project has now; anything else is refused on every channel.
    private func narrowProjectAccess(_ project: Project, operation: String, value: String) throws {
        switch operation {
        case RemoteControl.narrowRole:
            guard let role = roleCatalog.interactive.first(where: { $0.id == value }),
                  ProjectAccessChangePolicy.isStrictlyNarrowerRole(from: project.chatRole(roleCatalog), to: role) else { throw RemoteFailure.invalidCommand }
            changeProjectAccess(project, chatRole: role.id)
        case RemoteControl.removeAddOn:
            var addOns = Self.projectAddOns(project)
            guard let addOn = RoleAddOn(rawValue: value), addOns.remove(addOn) != nil else { throw RemoteFailure.invalidCommand }
            changeProjectAccess(project, addOns: addOns)
        case RemoteControl.folderReadOnly:
            var roots = project.extraRoots ?? []
            let writable = extraRootIndices(roots, matching: value).filter { roots[$0].writable }
            guard !writable.isEmpty else { throw RemoteFailure.invalidCommand }
            for index in writable { roots[index].writable = false }
            changeProjectAccess(project, extraRoots: roots)
        case RemoteControl.removeFolder:
            let roots = project.extraRoots ?? [], removed = extraRootIndices(roots, matching: value)
            guard !removed.isEmpty else { throw RemoteFailure.invalidCommand }
            changeProjectAccess(project, extraRoots: roots.indices.filter { !removed.contains($0) }.map { roots[$0] })
        case RemoteControl.removeAccessPreset:
            let presets = project.accessPresets ?? []
            guard presets.contains(value) else { throw RemoteFailure.invalidCommand }
            changeProjectAccess(project, presets: presets.filter { $0 != value })
        default: throw RemoteFailure.invalidCommand
        }
    }
    /// Every entry that opens the folder, also through a link: a second one would keep the right.
    private func extraRootIndices(_ roots: [AgentPermissionProfile.Root], matching path: String) -> [Int] {
        let canonical = ProtectedFolderPolicy.canonicalPath(path) ?? path
        return roots.indices.filter { roots[$0].path == path || ProtectedFolderPolicy.canonicalPath(roots[$0].path) == canonical }
    }
    /// The same steps as saving the project settings on the Mac.
    private func changeProjectAccess(_ project: Project, chatRole: String? = nil, extraRoots: [AgentPermissionProfile.Root]? = nil,
                                     addOns: Set<RoleAddOn>? = nil, presets: [String]? = nil) {
        updateProjectRoles(project.id, chatRole: chatRole, jobRole: nil, extraRoots: extraRoots, cookieSites: nil, chatAddOns: addOns,
                           sandbox: presets.map { (project.usesCommandSandbox, $0, project.sandboxCommands ?? []) })
        // A new role or access set may let waiting items start.
        autonomyBacklogExecutor.reconcile()
    }
    /// Stops the chat's coding worker, cross-review and turn, whichever run. Its queue waits for the user.
    private func stopRemoteWork(_ id: String) async throws {
        pauseQueue(id, owner: .user)
        if isCodingWorkerActive(chatID: id) { stopCodingWorker(chatID: id, reason: .userStopped) }
        if crossReviews[id] != nil {
            stopActiveCrossReview(chatID: id)
            discardCrossReviewRequests(for: id)
        }
        // A turn that is still starting has no ID yet and ends on this flag.
        if isBusy(threadID: id) || runs[id]?.turnID != nil { runs[id, default: ChatRunState()].stopRequested = true }
        guard let turn = runs[id]?.turnID else { return }
        try await clientForChat(id).interrupt(sessionForChat(id), turn: turn)
    }
    /// The shared, active chat that a queue, archive or stop control names. Its agent may be offline.
    private func remoteControlChat(_ command: RemoteCommand, _ control: RemoteControl, prefix: String) throws -> String {
        guard let id = control.chat, !id.isEmpty, command.chat == prefix + id, state.remoteProjectIDs.contains(command.project),
              state.chats.contains(where: {
                  $0.id == id && $0.projectID.uuidString == command.project && !$0.isArchived && !$0.isScheduledRecord
              }) else { throw RemoteFailure.invalidCommand }
        return id
    }
    /// A command of the Direct Tailscale web app. Its attachments are already local files named in the text.
    func executeDirectRemote(_ command: RemoteCommand) async throws -> String {
        guard state.remoteProjectIDs.contains(command.project), command.attachment_ids == nil else { throw RemoteFailure.invalidCommand }
        return try await executeRemote(command)
    }
    func executeRemote(_ command: RemoteCommand) async throws -> String {
        try command.validate()
        // A heartbeat has its own clock entry (`recordRemoteHeartbeat`), made after its checks.
        if !command.isPresenceHeartbeat { userActivityClock.recordRemoteActivity(at: coordinatorAutomation.clock()) }
        if command.kind == "search" { return try await startRemoteChatSearch(command) }
        if command.kind == "restore" { return try await restoreWebChat(command) }
        if command.createsChat { return try await createRemoteChat(command) }
        if command.kind == RemoteCommand.controlKind { return try await runRemoteControl(command) }
        // Settings decisions belong to the user, not a provider connection. A stopped/disconnected
        // agent must not prevent the phone from resolving a project access request.
        if ["allow", "deny"].contains(command.kind) {
            await refreshSettingsProposalsAsync()
            let allow = command.kind == "allow"
            if let handle = command.approval,
               state.chats.contains(where: { $0.id == command.chat && !$0.isArchived && $0.projectID.uuidString == command.project }),
               !allow || command.text == RemoteCommand.projectSettingsDecision {
                // A command carries no confirmation, so a request that may widen access stays undecided.
                if allow, remoteSettingsProposals.entry(handle: handle, chat: command.chat, sharedProjects: state.remoteProjectIDs)?.review.risk == .boundary {
                    throw refuseWithoutConfirmation(RemoteControl.applySettingsProposal, target: handle)
                }
                if let review = remoteSettingsProposals.take(handle: handle, chat: command.chat, allow: allow, sharedProjects: state.remoteProjectIDs) {
                    switch await decideSettingsProposal(review, allow: allow, chat: command.chat) {
                    case .notApplied: throw RemoteFailure.invalidCommand
                    case .uncertain: return "uncertain"
                    case .done: return "submitted"
                    }
                }
            }
        }
        // Pinning and auto-archive protection belong to chat metadata, not a live agent connection.
        if command.kind == "queue", (command.photos ?? []).isEmpty, (command.attachment_ids ?? []).isEmpty {
            if command.text.hasPrefix(RemoteCommand.chatKeepActivePrefix) {
                let value = String(command.text.dropFirst(RemoteCommand.chatKeepActivePrefix.count))
                guard value == "1" || value == "0",
                      let index = state.chats.firstIndex(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }),
                      value == "1" || !state.chats[index].isCoordinator else {
                    throw RemoteFailure.invalidCommand
                }
                let previous = state.chats[index].keepActive
                state.chats[index].keepActive = value == "1" ? true : nil
                do { try await store.save(state) }
                catch {
                    if let current = chatIndex(command.chat) { state.chats[current].keepActive = previous }
                    throw error
                }
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.chatPinPrefix) {
                let value = String(command.text.dropFirst(RemoteCommand.chatPinPrefix.count))
                guard value == "1" || value == "0",
                      let index = state.chats.firstIndex(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }) else {
                    throw RemoteFailure.invalidCommand
                }
                let previous = state.chats[index].pinned
                state.chats[index].pinned = value == "1"
                do { try await store.save(state) }
                catch {
                    if let current = chatIndex(command.chat) { state.chats[current].pinned = previous }
                    throw error
                }
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.chatSkipVerifyBuildPrefix) {
                let value = String(command.text.dropFirst(RemoteCommand.chatSkipVerifyBuildPrefix.count))
                guard value == "1" || value == "0",
                      let index = state.chats.firstIndex(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived && !$0.isScheduledRecord && !$0.isCoordinator }),
                      projectSupportsVerifyBuild(state.chats[index].projectID) else {
                    throw RemoteFailure.invalidCommand
                }
                let previous = state.chats[index].skipVerifyBuild
                if value == "1" {
                    state.chats[index].skipVerifyBuild = true
                } else {
                    state.chats[index].skipVerifyBuild = previous == true ? false : (previous == false ? false : nil)
                }
                do { try await store.save(state) }
                catch {
                    if let current = chatIndex(command.chat) { state.chats[current].skipVerifyBuild = previous }
                    throw error
                }
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.chatReadPrefix) {
                let completionID = try command.chatReadCompletionID()
                guard let index = state.chats.firstIndex(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }) else {
                    throw RemoteFailure.invalidCommand
                }
                // Only clear when the acknowledged completion matches the current unread one:
                // an already-read chat or a stale ack from before a newer turn stays a safe no-op.
                guard state.chats[index].unreadCompletionID == completionID else {
                    return "submitted"
                }
                let previousCompletionID = state.chats[index].unreadCompletionID
                let previousItemID = unreadResponseItems[command.chat], previousReadAt = state.chats[index].readAt
                state.chats[index].unreadCompletionID = nil
                state.chats[index].readAt = Date()
                unreadResponseItems[command.chat] = nil
                do { try await store.save(state) }
                catch {
                    if let current = chatIndex(command.chat),
                       state.chats[current].unreadCompletionID == nil {
                        state.chats[current].unreadCompletionID = previousCompletionID
                        state.chats[current].readAt = previousReadAt
                        unreadResponseItems[command.chat] = previousItemID
                    }
                    throw error
                }
                finishClearingUnreadResponse(threadID: command.chat, completionID: completionID)
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.progressRefreshPrefix) {
                let requestedTurn = String(command.text.dropFirst(RemoteCommand.progressRefreshPrefix.count))
                guard !requestedTurn.isEmpty,
                      state.chats.contains(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }),
                      let run = runs[command.chat], run.running, run.turnID == requestedTurn,
                      supportsLiveProgressSummary(for: command.chat) else {
                    throw RemoteFailure.invalidCommand
                }
                refreshTurnProgress(chatID: command.chat, manual: true)
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.crossReviewDismissPrefix) {
                let requestedID = String(command.text.dropFirst(RemoteCommand.crossReviewDismissPrefix.count))
                guard !requestedID.isEmpty,
                      let chat = state.chats.first(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }),
                      let reviewState = chat.crossReview, reviewState.id == requestedID,
                      !(isBusy(threadID: command.chat) && crossReviews[command.chat] != nil) else {
                    throw RemoteFailure.invalidCommand
                }
                dismissCrossReview(chatID: command.chat)
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.attentionResolvePrefix) {
                let rawID = String(command.text.dropFirst(RemoteCommand.attentionResolvePrefix.count))
                guard let attentionID = UUID(uuidString: rawID),
                      command.chat == RemoteCommand.attentionChatPrefix + attentionID.uuidString.lowercased(),
                      let item = attention.open.first(where: { $0.id == attentionID }),
                      let projectID = projectID(of: item),
                      projectID.uuidString.caseInsensitiveCompare(command.project) == .orderedSame else {
                    throw RemoteFailure.invalidCommand
                }
                guard await resolveAttention(attentionID) else { throw RemoteFailure.uncertain }
                AppLog.lifecycle.notice("Remote client resolved attention item \(attentionID.uuidString, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffDismissPrefix) {
                let proposalID = try command.handoffDismissID()
                await refreshHandoffProposalsAsync()
                guard let proposal = handoffProposals.first(where: { $0.id == proposalID }),
                      proposal.sourceChatID == command.chat,
                      state.chats.contains(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }) else {
                    throw RemoteFailure.invalidCommand
                }
                if let planID = proposal.planID, let stepID = proposal.stepID {
                    dismissHandoffPlanStep(planID: planID, stepID: stepID)
                } else {
                    guard HandoffProposalInbox.remove(proposalID, directory: handoffProposalDirectory) else {
                        return "uncertain"
                    }
                    await refreshHandoffProposalsAsync()
                }
                AppLog.lifecycle.notice("Remote client dismissed handoff proposal \(proposalID, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffLaunchPrefix) {
                let payload = try command.handoffLaunchPayload()
                await refreshHandoffPlansAsync()
                await refreshHandoffProposalsAsync()
                guard let proposal = handoffProposals.first(where: { $0.id == payload.id }),
                      proposal.sourceChatID == command.chat,
                      state.chats.contains(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }),
                      !launchingHandoffProposalIDs.contains(payload.id),
                      let targetProjectID = UUID(uuidString: payload.project),
                      state.projects.contains(where: { $0.id == targetProjectID && !$0.isRemoved }),
                      let agentID = agentIDs.first(where: { profile($0)?.remoteAgent == payload.agent }) else {
                    throw RemoteFailure.invalidCommand
                }
                if let roleID = payload.role, !roleCatalog.interactive.contains(where: { $0.id == roleID }) {
                    throw RemoteFailure.invalidCommand
                }
                var launchModel = payload.model
                var launchEffort = payload.effort
                var launchRoleAddOns = payload.roleAddOns
                var launchSkipVerifyBuild = payload.skipVerifyBuild
                if payload.useDefaultModel != true && launchModel == nil && launchEffort == nil {
                    let selection = resolvedHandoffProposalSelection(for: proposal, project: targetProjectID, fallbackAgent: agentID)
                    // The client chose no model, so the named one applies or the launch stops; it never falls back to a default.
                    // An agent that is not registered here has no tag, so the client could not have shown it.
                    if selection.isSuggested, selection.agent == agentID || !isRegistered(selection.agent) {
                        guard selection.issue == nil else { throw RemoteFailure.invalidCommand }
                        launchModel = selection.model
                        launchEffort = selection.effort
                    }
                }
                if let planID = proposal.planID, let stepID = proposal.stepID,
                   let plan = handoffPlan(id: planID) ?? HandoffPlanStore.load(id: planID, projects: state.projects, directory: handoffPlansDirectory),
                   let step = plan.step(id: stepID) {
                    let control = handoffPlanControl(for: planID)
                    let resolved = resolvedHandoffStepConfig(for: step, control: control, fallbackAgent: agentID)
                    if launchRoleAddOns == nil {
                        launchRoleAddOns = resolved.roleAddOns
                    }
                    if launchSkipVerifyBuild == nil {
                        launchSkipVerifyBuild = resolved.skipVerifyBuild
                    }
                }
                let outcome = await launchHandoffProposalOutcome(
                    payload.id,
                    projectID: targetProjectID,
                    agent: agentID,
                    roleID: payload.role,
                    model: launchModel,
                    effort: launchEffort,
                    roleAddOns: launchRoleAddOns,
                    skipVerifyBuild: launchSkipVerifyBuild == true,
                    title: payload.title,
                    prompt: payload.prompt,
                    useWorktree: payload.worktree == true,
                    openAfterLaunch: false,
                    markWebVisible: true,
                    reportUIError: false
                )
                switch outcome {
                case .launched:
                    AppLog.lifecycle.notice("Remote client launched handoff proposal \(payload.id, privacy: .public)")
                    return "submitted"
                case .rejected:
                    throw RemoteFailure.invalidCommand
                case .uncertain:
                    return "uncertain"
                }
            }
            if command.text.hasPrefix(RemoteCommand.handoffPlanAutoPrefix) {
                let payload = try command.handoffPlanAutoPayload()
                await refreshHandoffPlansAsync()
                let chat = state.chats.first {
                    $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived
                        && handoffPlans(forChat: $0).contains { $0.id.lowercased() == payload.planID }
                }
                // Overview returns a plan to the queue without a chat of the plan.
                if chat == nil {
                    guard payload.action == "resume" else { throw RemoteFailure.invalidCommand }
                    _ = try await remoteSharedPlan(command, id: payload.planID)
                }
                guard let plan = HandoffPlanStore.load(id: payload.planID, projects: state.projects, directory: handoffPlansDirectory)
                        ?? handoffPlan(id: payload.planID) else {
                    throw RemoteFailure.invalidCommand
                }
                switch payload.action {
                case "disable":
                    disableHandoffPlanAutoAdvance(planID: payload.planID)
                case "enable", "reapprove":
                    let currentDigest = HandoffPlanAutoAdvance.planImmutableDigest(for: plan)
                    guard payload.planDigest?.lowercased() == currentDigest,
                          let agentTag = payload.agent,
                          let agentID = agentIDs.first(where: { profile($0)?.remoteAgent == agentTag }),
                          !operatorBlockerForAutoAdvance(plan: plan, currentChatID: chat?.id) else {
                        throw RemoteFailure.invalidCommand
                    }
                    if payload.action == "reapprove",
                       payload.stepSelections == nil,
                       payload.useDefaultModel != true,
                       payload.model == nil,
                       payload.effort == nil {
                        let control = handoffPlanControl(for: payload.planID)
                        let hasExplicitApproved = remainingStepsForAutoAdvanceReview(plan: plan).contains { step in
                            let approved = control.approvedSteps[step.id.lowercased()] ?? control.approvedSteps[step.id]
                            return approved?.model != nil || approved?.effort != nil
                        }
                        if hasExplicitApproved {
                            throw RemoteFailure.invalidCommand
                        }
                    }
                    var perStepSelections: [String: HandoffPlanStepSelectionInput] = [:]
                    if let rawSteps = payload.stepSelections {
                        for item in rawSteps {
                            let stepAgentID: AgentConnectionID?
                            if let tag = item.agent {
                                guard let resolved = agentIDs.first(where: { profile($0)?.remoteAgent == tag }) else {
                                    throw RemoteFailure.invalidCommand
                                }
                                stepAgentID = resolved
                            } else {
                                stepAgentID = nil
                            }
                            perStepSelections[item.stepID.lowercased()] = HandoffPlanStepSelectionInput(
                                agent: stepAgentID,
                                model: item.useDefaultModel == true ? nil : item.model,
                                effort: item.useDefaultModel == true ? nil : item.effort,
                                roleAddOns: item.roleAddOns,
                                skipVerifyBuild: item.skipVerifyBuild
                            )
                        }
                    }
                    let failure = payload.action == "reapprove"
                        ? reapproveAndResumeHandoffPlanAutoAdvance(
                            planID: payload.planID,
                            agent: agentID,
                            model: payload.model,
                            effort: payload.effort,
                            roleAddOns: payload.roleAddOns,
                            stepSelections: perStepSelections,
                            openChat: payload.openChat == true,
                            currentChatID: chat?.id,
                            reportUIError: false
                        )
                        : enableHandoffPlanAutoAdvance(
                            planID: payload.planID,
                            agent: agentID,
                            model: payload.model,
                            effort: payload.effort,
                            roleAddOns: payload.roleAddOns,
                            stepSelections: perStepSelections,
                            openChat: payload.openChat == true,
                            currentChatID: chat?.id,
                            reportUIError: false
                        )
                    guard failure == nil else { throw RemoteFailure.invalidCommand }
                case "resume":
                    let currentDigest = HandoffPlanAutoAdvance.planImmutableDigest(for: plan)
                    guard payload.planDigest?.lowercased() == currentDigest,
                          !operatorBlockerForAutoAdvance(plan: plan, currentChatID: chat?.id),
                          resumeHandoffPlanAutoAdvance(planID: payload.planID) else {
                        throw RemoteFailure.invalidCommand
                    }
                default:
                    throw RemoteFailure.invalidCommand
                }
                AppLog.lifecycle.notice("Remote client updated handoff plan auto-advance (\(payload.action, privacy: .public)) for \(payload.planID, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffPlanPausePrefix) {
                let planID = try command.handoffPlanPauseID()
                await refreshHandoffPlansAsync()
                guard let chat = state.chats.first(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }),
                      handoffPlans(forChat: chat).contains(where: { $0.id.lowercased() == planID }) else {
                    throw RemoteFailure.invalidCommand
                }
                pauseHandoffPlanAutoAdvance(planID: planID, reason: .userPaused)
                AppLog.lifecycle.notice("Remote client paused handoff plan \(planID, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffPlanCancelPrefix) {
                let planID = try command.handoffPlanCancelID()
                await refreshHandoffPlansAsync()
                guard let chat = state.chats.first(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }),
                      handoffPlans(forChat: chat).contains(where: { $0.id.lowercased() == planID }) else {
                    throw RemoteFailure.invalidCommand
                }
                cancelHandoffPlan(planID)
                AppLog.lifecycle.notice("Remote client cancelled handoff plan \(planID, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffPlanStageNextPrefix) {
                let payload = try command.handoffPlanStageNextPayload()
                await refreshHandoffPlansAsync()
                guard let chat = state.chats.first(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }),
                      let plan = handoffPlans(forChat: chat).first(where: { $0.id.lowercased() == payload.planID }),
                      plan.step(id: payload.stepID) != nil else {
                    throw RemoteFailure.invalidCommand
                }
                let staged = stageNextHandoffPlanStep(
                    planID: payload.planID,
                    currentStepID: payload.stepID,
                    summary: payload.summary,
                    sourceChatID: chat.id
                )
                guard staged != nil || plan.isFinished(control: handoffPlanControl(for: payload.planID)) else {
                    throw RemoteFailure.invalidCommand
                }
                AppLog.lifecycle.notice("Remote client staged next handoff plan step for \(payload.planID, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffPlanStepConfigPrefix) {
                let payload = try command.handoffPlanStepConfigPayload()
                await refreshHandoffPlansAsync()
                guard let chat = state.chats.first(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && !$0.isArchived }),
                      let plan = handoffPlans(forChat: chat).first(where: { $0.id.lowercased() == payload.planID }),
                      plan.step(id: payload.stepID) != nil else {
                    throw RemoteFailure.invalidCommand
                }
                let stepAgentID: AgentConnectionID?
                if let tag = payload.agent {
                    guard let resolved = agentIDs.first(where: { profile($0)?.remoteAgent == tag }) else {
                        throw RemoteFailure.invalidCommand
                    }
                    stepAgentID = resolved
                } else {
                    stepAgentID = nil
                }
                let updateModel = payload.model != nil || payload.useDefaultModel == true
                let updateEffort = payload.effort != nil || payload.useDefaultEffort == true
                let updateRoleAddOns = payload.roleAddOns != nil || payload.inheritProjectAddOns == true
                let updateSkipVerifyBuild = payload.skipVerifyBuild != nil
                let updated = updatePendingHandoffPlanStepConfig(
                    planID: payload.planID,
                    stepID: payload.stepID,
                    agent: stepAgentID,
                    model: payload.useDefaultModel == true ? nil : payload.model,
                    updateModel: updateModel,
                    effort: payload.useDefaultEffort == true ? nil : payload.effort,
                    updateEffort: updateEffort,
                    roleAddOns: payload.inheritProjectAddOns == true ? nil : payload.roleAddOns,
                    updateRoleAddOns: updateRoleAddOns,
                    skipVerifyBuild: payload.skipVerifyBuild,
                    updateSkipVerifyBuild: updateSkipVerifyBuild,
                    reportUIError: false
                )
                guard updated else { throw RemoteFailure.invalidCommand }
                AppLog.lifecycle.notice("Remote client updated handoff plan step config \(payload.stepID, privacy: .public) in \(payload.planID, privacy: .public)")
                return "submitted"
            }
        }
        if command.kind == "queue" {
            if command.text.hasPrefix(RemoteCommand.handoffPlanStepActionPrefix) { return try await runRemotePlanStepAction(command) }
            if command.text.hasPrefix(RemoteCommand.handoffPlanDequeuePrefix) {
                let plan = try await remoteSharedPlan(command, id: command.handoffPlanDequeueID())
                // False when the plan already left the queue.
                if dequeueHandoffPlan(plan.id) { AppLog.lifecycle.notice("Remote client removed handoff plan \(plan.id, privacy: .public) from the queue") }
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffPlanLaunchQueuedPrefix) {
                let plan = try await remoteSharedPlan(command, id: command.handoffPlanLaunchQueuedID()), control = handoffPlanControl(for: plan.id)
                // A step that lacked access starts only after a confirmation on the direct connection.
                guard control.pausedReason != .narrowAccessBlocked, !control.isWithdrawn, control.finishedAt == nil else { throw RemoteFailure.invalidCommand }
                if control.queuedLaunchClaimID != nil || control.stepLaunchStates.values.contains(where: { $0 == .preparing || $0 == .launching }) { return "submitted" }
                guard control.queueState != nil, await launchQueuedHandoffPlanManually(planID: plan.id) != nil else { throw RemoteFailure.invalidCommand }
                AppLog.lifecycle.notice("Remote client launched queued handoff plan \(plan.id, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffPlanDeliveryPolicyPrefix) {
                let payload = try command.handoffPlanDeliveryPolicyPayload(), plan = try await remoteSharedPlan(command, id: payload.planID)
                guard let policy = HandoffPlanDeliveryPolicy(rawValue: payload.deliveryPolicy), canChoosePlanBranch(plan),
                      setHandoffPlanDeliveryPolicy(planID: plan.id, policy: policy) else { throw RemoteFailure.invalidCommand }
                AppLog.lifecycle.notice("Remote client set delivery policy \(payload.deliveryPolicy, privacy: .public) of handoff plan \(plan.id, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.handoffPlanClosePrefix) {
                let plan = try await remoteSharedPlan(command, id: command.handoffPlanCloseID())
                if handoffPlanControl(for: plan.id).closedAt != nil { return "submitted" }
                guard canCloseHandoffPlan(plan.id), closeHandoffPlan(plan.id) else { throw RemoteFailure.invalidCommand }
                AppLog.lifecycle.notice("Remote client closed handoff plan \(plan.id, privacy: .public)")
                return "submitted"
            }
        }
        if command.kind == "send", chat(command.chat)?.takesMessages == false { try await restoreForRemoteSend(command) }
        // Before the connection check: the refusal and the kept text must reach the client also while the agent is offline.
        if ["send", "queue", "interrupt"].contains(command.kind),
           !RemoteCommand.isQueuedMessageActionText(command.text),
           state.chats.contains(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && $0.takesMessages }),
           isWorktreeMissing(forChat: command.chat) {
            markChatWorktreeMissing(command.chat, attempted: command.text)
            throw RemoteFailure.invalidCommand
        }
        guard let chat = state.chats.first(where: { $0.id == command.chat && $0.projectID.uuidString == command.project && $0.takesMessages }),
              let project = state.projects.first(where: { $0.id == chat.projectID }),
              !isChangingChat(chat.id), chatIsAvailable(chat.id), chatConnected(chat.id), chatAuthenticated(chat.id) else { throw RemoteFailure.invalidCommand }
        switch command.kind {
        case "configure":
            let conn = chat.nativeSession?.connection
            guard !chat.isScheduledRecord, traits(conn).contains(.remoteChatSettings), let change = command.settings else {
                AppLog.remote.notice("Remote configure rejected for \(chat.id, privacy: .public): unsupported chat or missing settings")
                throw RemoteFailure.invalidCommand
            }
            let current = remoteSettings(chat, project: project)
            guard current.canEdit else {
                AppLog.remote.notice("Remote configure rejected for \(chat.id, privacy: .public): chat not editable")
                throw RemoteFailure.invalidCommand
            }
            guard let expected = change.expected, expected.matches(current: current.options),
                  change.expectedProjectAccess == current.projectAccess else {
                AppLog.remote.notice("Remote configure rejected for \(chat.id, privacy: .public): stale expected settings")
                throw RemoteFailure.invalidCommand
            }
            let selectedModelID: String
            let defaultEffortForModel: String
            let requestedEffort = change.options.effort
            let currentEffort = chat.effort.flatMap { $0.isEmpty ? nil : $0 }
            if change.options.model == chat.model, requestedEffort == nil || requestedEffort == currentEffort {
                selectedModelID = chat.model
                defaultEffortForModel = chat.effort ?? ""
            } else if traits(conn).contains(.catalogModels) {
                guard let catalog = modelCatalog(conn),
                      catalog.runnable.contains(where: { $0.id == change.options.model }) else {
                    AppLog.remote.notice("Remote configure rejected for \(chat.id, privacy: .public): model not runnable")
                    throw RemoteFailure.invalidCommand
                }
                if let requestedEffort, !catalog.isDispatchableEffort(requestedEffort) {
                    AppLog.remote.notice("Remote configure rejected for \(chat.id, privacy: .public): effort not dispatchable")
                    throw RemoteFailure.invalidCommand
                }
                selectedModelID = change.options.model
                defaultEffortForModel = conn.map { resolvedDefaultEffort($0, project: project.id) } ?? catalog.defaultEffort.id
            } else {
                let selectedModel = try remoteModel(change.options, agent: conn)
                if let requestedEffort {
                    guard selectedModel.efforts.contains(requestedEffort) || requestedEffort == selectedModel.defaultEffort else {
                        AppLog.remote.notice("Remote configure rejected for \(chat.id, privacy: .public): unsupported effort")
                        throw RemoteFailure.invalidCommand
                    }
                }
                selectedModelID = selectedModel.id
                defaultEffortForModel = selectedModel.defaultEffort
            }
            let role = try remoteRole(change.options)
            let currentAddOns = chat.resolvedAddOns(in: project, catalog: roleCatalog)
            let targetRole = role ?? project.chatRole(roleCatalog)
            let addOns = try remoteAddOns(change.options, allowed: remoteAllowedAddOns(project: project, role: targetRole, chat: chat).union(currentAddOns))
            // Only the model of a strict Reader may change.
            if chat.isStrictReader {
                let resolved = chat.resolvedRole(in: project, catalog: roleCatalog)
                guard (role ?? resolved).id == resolved.id,
                      addOns.map({ $0 == currentAddOns }) != false else { throw RemoteFailure.invalidCommand }
            }
            let coordinatorModel = state.coordinatorModel
            configuringRemoteChats.insert(chat.id)
            defer { configuringRemoteChats.remove(chat.id); objectWillChange.send() }
            guard let index = chatIndex(chat.id) else { throw RemoteFailure.invalidCommand }
            state.chats[index].model = selectedModelID
            if let requestedEffort { state.chats[index].effort = requestedEffort }
            else if chat.model != selectedModelID { state.chats[index].effort = defaultEffortForModel }
            rememberCoordinatorModel(state.chats[index])
            if !chat.isStrictReader {
                state.chats[index].roleID = role?.id
                state.chats[index].accessMode = role?.legacyAccessMode
                state.chats[index].inheritsProjectAccess = role == nil
            }
            // Unchanged add-ons keep following the project; a change stores them for this chat, as the desktop chip does.
            if let addOns, addOns != currentAddOns { state.chats[index].roleAddOns = Self.remoteAddOnIDs(addOns) }
            resetSSHAddOn(chatAt: index, in: project)
            do { try await store.save(state) }
            catch {
                state.coordinatorModel = coordinatorModel
                if let index = chatIndex(chat.id) {
                    state.chats[index].model = chat.model; state.chats[index].effort = chat.effort
                    state.chats[index].accessMode = chat.accessMode; state.chats[index].inheritsProjectAccess = chat.inheritsProjectAccess
                    state.chats[index].roleID = chat.roleID; state.chats[index].roleAddOns = chat.roleAddOns
                }
                throw error
            }
            if let updated = self.chat(chat.id) {
                revokeUserChromeIfNeeded(updated)
                // A model or effort change alone revokes nothing.
                if updated.resolvedRole(in: project, catalog: roleCatalog).id != chat.resolvedRole(in: project, catalog: roleCatalog).id
                    || updated.resolvedAddOns(in: project, catalog: roleCatalog) != currentAddOns {
                    stopCodingWorker(chatID: chat.id, reason: .permissionRevoked)
                }
            }
            return "submitted"
        case "send":
            guard !isBusy(threadID: chat.id), !codingWorkerHoldsChat(chat.id), runs[chat.id]?.sending != true,
                  !queuedMessages.contains(where: { $0.threadID == chat.id }), !pending.contains(where: { $0.threadID == chat.id }) else { throw RemoteFailure.invalidCommand }
            noteUserJoined(chat.id)
            // Existing delivery preserves routing, project permissions and the desktop's selected chat.
            let prompt = try command.photoPrompt(directory: Locations.root.appendingPathComponent("mobile-photos", isDirectory: true))
            coordinator.registerTrigger(.user, for: "local-user:remote:" + command.id, chatID: chat.id)
            let outcome = await deliver(text: prompt, project: project, threadID: chat.id,
                          localID: "local-user:remote:" + command.id, selectedModel: chat.model, selectedEffort: chat.effort ?? "",
                          afterInterrupt: chat.lastTurnOutcome == .cancelled)
            return outcome.isAcceptedOrQueued ? "submitted" : "uncertain"
        case "queue":
            // The desktop queue: like a message typed while the chat works, it runs after the current turn, in queue order.
            guard !chat.isScheduledRecord else { throw RemoteFailure.invalidCommand }
            if command.text.hasPrefix(RemoteCommand.queueEditPrefix), (command.photos ?? []).isEmpty {
                let payload = String(command.text.dropFirst(RemoteCommand.queueEditPrefix.count))
                guard let split = payload.firstIndex(of: "\n") else { throw RemoteFailure.invalidCommand }
                let targetID = String(payload[..<split])
                let updatedText = String(payload[payload.index(after: split)...])
                // The client saw only the first `textLimit` characters of a longer message: this edit would lose the rest.
                guard let existing = queuedMessages.first(where: { $0.id == targetID && $0.threadID == chat.id }),
                      existing.text.count <= RemoteQueuedMessage.textLimit else { throw RemoteFailure.invalidCommand }
                return try await applyRemoteQueueEdit(existing, text: updatedText)
            }
            if command.text.hasPrefix(RemoteCommand.queueEditFullPrefix) {
                let parts = command.text.dropFirst(RemoteCommand.queueEditFullPrefix.count)
                    .split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                guard (command.photos ?? []).isEmpty, parts.count == 3,
                      let existing = queuedMessages.first(where: { $0.id == parts[0] && $0.threadID == chat.id }),
                      RemoteQueuedMessage.textHash(existing.text) == parts[1] else { throw RemoteFailure.invalidCommand }
                return try await applyRemoteQueueEdit(existing, text: parts[2])
            }
            if command.text.hasPrefix(RemoteCommand.queueSendNowPrefix) {
                let targetID = String(command.text.dropFirst(RemoteCommand.queueSendNowPrefix.count))
                guard (command.photos ?? []).isEmpty, canSendRemoteQueueNow(chat.id),
                      queuedMessages.contains(where: { $0.id == targetID && $0.threadID == chat.id }) else { throw RemoteFailure.invalidCommand }
                await sendQueuedMessageNow(targetID)
                AppLog.delivery.notice("Remote client sent a queued message now in chat \(chat.id, privacy: .public)")
                return "submitted"
            }
            if command.text == RemoteCommand.queueSendAllNowPrefix {
                guard (command.photos ?? []).isEmpty, canSendRemoteQueueNow(chat.id) else { throw RemoteFailure.invalidCommand }
                await sendAllQueuedMessagesNow(threadID: chat.id)
                AppLog.delivery.notice("Remote client sent the whole queue now in chat \(chat.id, privacy: .public)")
                return "submitted"
            }
            if command.text.hasPrefix(RemoteCommand.queueRemovePrefix), (command.photos ?? []).isEmpty {
                let targetID = String(command.text.dropFirst(RemoteCommand.queueRemovePrefix.count))
                guard !targetID.isEmpty,
                      queuedMessages.contains(where: { $0.id == targetID && $0.threadID == chat.id }),
                      !queuedMessageIsClaimed(targetID) else { throw RemoteFailure.invalidCommand }
                removeQueuedMessage(targetID)
                try await store.save(state)
                return "submitted"
            }
            let id = Self.phoneQueuePrefix + command.id.lowercased()
            guard !queuedMessages.contains(where: { $0.id == id }) else { throw RemoteFailure.invalidCommand }
            let prompt = try command.photoPrompt(directory: Locations.root.appendingPathComponent("mobile-photos", isDirectory: true))
            noteUserJoined(chat.id)
            // As on the desktop: a message joining a waiting (paused) queue waits too; an empty queue starts moving.
            if !queuedMessages.contains(where: { $0.threadID == chat.id }) { releaseQueue(chat.id) }
            coordinator.registerTrigger(.user, for: id, chatID: chat.id)
            state.queuedMessages = queuedMessages + [QueuedMessage(id: id, threadID: chat.id, projectID: chat.projectID, text: prompt,
                                                                   model: dispatchModel(chat), effort: dispatchEffort(chat))]
            // Saved before the phone is told "submitted": an acknowledged message survives a quit or crash.
            try await saveRemoteQueued(id)
            AppLog.delivery.notice("Phone message queued in chat \(chat.id, privacy: .public)")
            scheduleQueue(threadID: chat.id)
            return "submitted"
        case "interrupt":
            // The desktop's "Interrupt and send": only for the turn the phone saw running. Nothing is sent here; the
            // message goes first in the queue and the drain sends it, with the interruption note, once that turn ends.
            let run = runs[chat.id] ?? ChatRunState()
            guard !chat.isScheduledRecord, run.running, let turn = run.turnID, command.turn == turn,
                  !run.sending, run.priorityMessageID == nil else { throw RemoteFailure.invalidCommand }
            let wasPaused = run.queuePaused
            let id: String
            let previousQueue = state.queuedMessages
            let promotedExisting: Bool
            var merged: [QueuedMessage] = []
            if command.text.hasPrefix(RemoteCommand.queuePromotePrefix), (command.photos ?? []).isEmpty {
                let targetID = String(command.text.dropFirst(RemoteCommand.queuePromotePrefix.count))
                guard let existing = queuedMessages.first(where: { $0.id == targetID && $0.threadID == chat.id }),
                      !claimedQueueIDs.contains(existing.id) else { throw RemoteFailure.invalidCommand }
                id = existing.id
                promotedExisting = true
                state.queuedMessages = [existing] + queuedMessages.filter { $0.id != existing.id }
            } else if command.text == RemoteCommand.queuePromoteAllPrefix {
                merged = queue(for: chat.id)
                let claimed = claimedQueueIDs
                guard (command.photos ?? []).isEmpty, let first = merged.first, let last = merged.last,
                      merged.allSatisfy({ !claimed.contains($0.id) }) else { throw RemoteFailure.invalidCommand }
                // Combined as in `sendAllQueuedMessagesNow`.
                id = "local-user:" + UUID().uuidString
                promotedExisting = false
                if let edit = queueEdit, merged.contains(where: { $0.id == edit.id }) { queueEdit = nil }
                state.queuedMessages = [QueuedMessage(id: id, threadID: chat.id, projectID: first.projectID,
                                                      text: merged.map(\.text).joined(separator: "\n\n"), model: last.model, effort: last.effort,
                                                      origin: merged.allSatisfy { $0.origin == first.origin } ? first.origin : nil)]
                    + queuedMessages.filter { $0.threadID != chat.id }
            } else {
                id = Self.phoneQueuePrefix + command.id.lowercased()
                promotedExisting = false
                guard !queuedMessages.contains(where: { $0.id == id }) else { throw RemoteFailure.invalidCommand }
                let prompt = try command.photoPrompt(directory: Locations.root.appendingPathComponent("mobile-photos", isDirectory: true))
                coordinator.registerTrigger(.user, for: id, chatID: chat.id)
                state.queuedMessages = [QueuedMessage(id: id, threadID: chat.id, projectID: chat.projectID, text: prompt,
                                                      model: dispatchModel(chat), effort: dispatchEffort(chat))] + queuedMessages
            }
            // Claimed before the save suspends, so a turn that ends meanwhile releases the message as "Interrupt and send" would.
            runs[chat.id, default: ChatRunState()].priorityMessageID = id
            pauseQueue(chat.id, owner: .user)
            do {
                if promotedExisting || !merged.isEmpty { try await store.save(state) } else { try await saveRemoteQueued(id) }
            } catch {
                if promotedExisting { state.queuedMessages = previousQueue }
                // Only while the combined message still waits: one the drain already took must not go out again in parts.
                if !merged.isEmpty { state.queuedMessages = queuedMessages.flatMap { $0.id == id ? merged : [$0] } }
                if runs[chat.id]?.priorityMessageID == id {
                    runs[chat.id, default: ChatRunState()].priorityMessageID = nil
                    if wasPaused { pauseQueue(chat.id, owner: .user) } else { releaseQueue(chat.id) }
                }
                if runs[chat.id]?.interruptedFor == id { runs[chat.id, default: ChatRunState()].interruptedFor = nil }
                throw error
            }
            // The turn ended during the save: the message is already released to go next; there is nothing to stop.
            guard runs[chat.id]?.priorityMessageID == id, runs[chat.id]?.turnID == turn else {
                AppLog.delivery.notice("Phone interrupt-and-send in chat \(chat.id, privacy: .public): turn \(turn, privacy: .public) ended before the stop; the message stays first in the queue")
                return "submitted"
            }
            do {
                try await clientForChat(chat.id).interrupt(sessionForChat(chat.id), turn: turn)
            } catch {
                // The message stays in the paused queue for the user on the Mac; it is never sent on its own.
                if runs[chat.id]?.priorityMessageID == id {
                    runs[chat.id, default: ChatRunState()].priorityMessageID = nil
                    pauseQueue(chat.id, owner: .appError)
                }
                throw error
            }
            AppLog.delivery.notice("Phone interrupt-and-send in chat \(chat.id, privacy: .public) for turn \(turn, privacy: .public)")
            return "submitted"
        case "answer":
            // Only the exact pending request, as the phone saw it: still answerable in full, with answers the desktop accepts.
            guard let handle = command.approval.flatMap(UUID.init(uuidString:)), let answers = command.answers,
                  let action = pending.first(where: { $0.threadID == chat.id && $0.interaction.id == handle }),
                  let published = RemoteInteraction(action.interaction), published.canAnswer,
                  (try? published.validate(answers: answers)) != nil else { throw RemoteFailure.invalidCommand }
            try await answerRemote(action, response: .answers(answers))
            return "submitted"
        case "stop":
            // Without a turn a coding worker or a reviewer may still work.
            guard command.turn == runs[chat.id]?.turnID,
                  command.turn != nil || isCodingWorkerActive(chatID: chat.id) || crossReviews[chat.id] != nil else { throw RemoteFailure.invalidCommand }
            try await stopRemoteWork(chat.id)
            return "stop_requested"
        case "deny" where remoteRequest(command, chat: chat.id).map({ if case .approval = $0.interaction.kind { false } else { true } }) == true:
            // The desktop's Decline of a form, link or unsupported request. Questions have no Decline there, so none here.
            guard let action = remoteRequest(command, chat: chat.id), RemoteInteraction(action.interaction)?.canDecline == true else { throw RemoteFailure.invalidCommand }
            try await answerRemote(action, response: .deny)
            return "submitted"
        case "allow", "deny":
            guard let approvalID = command.approval.flatMap(UUID.init(uuidString:)),
                  let action = pending.first(where: { $0.threadID == chat.id && $0.interaction.id == approvalID }),
                  case .approval(let canAllow) = action.interaction.kind else { throw RemoteFailure.invalidCommand }
            // The published approval says what the phone could see and choose; anything else fails closed.
            let offered = RemoteApproval(id: action.id, fullDetails: action.interaction.details, canAllow: canAllow,
                                         canAllowTurn: action.interaction.canAllowTurn, canAllowChat: action.interaction.canAllowChat)
            let response: AgentInteractionResponse
            switch (command.kind, command.text) {
            case ("deny", _): response = .deny
            case ("allow", "") where offered.canAllow: response = .allowOnce
            case ("allow", RemoteCommand.allowTurnDecision) where offered.canAllow && offered.canAllowTurn == true: response = .allowTurn
            case ("allow", RemoteCommand.allowChatDecision) where offered.canAllow && offered.canAllowChat == true: response = .allowChat
            case ("allow", _):
                // Cut details: the digest proves that the client loaded the whole text.
                guard offered.canAllowAfterLoad == true, let full = command.fullApproval,
                      full.digest == RemoteQueuedMessage.textHash(action.interaction.details) else { throw RemoteFailure.invalidCommand }
                switch full.scope {
                case RemoteCommand.allowFullDecision: response = .allowOnce
                case RemoteCommand.allowTurnDecision where offered.canAllowTurn == true: response = .allowTurn
                case RemoteCommand.allowChatDecision where offered.canAllowChat == true: response = .allowChat
                default: throw RemoteFailure.invalidCommand
                }
            default: throw RemoteFailure.invalidCommand
            }
            let recommendation = userAnswersAccess(action)
            try await clientForChat(chat.id).answer(action.interaction.id, session: action.interaction.session, response: response)
            recordTrialAnswer(recommendation, response)
            pending.removeAll { $0.id == action.id }; removeActionNotices([action])
            refreshDockBadge()
            return "submitted"
        default: throw RemoteFailure.invalidCommand
        }
    }
    /// The plan a command names, when the web can see it through a shared project.
    private func remoteSharedPlan(_ command: RemoteCommand, id: String) async throws -> HandoffPlan {
        await refreshHandoffPlansAsync()
        guard state.remoteProjectIDs.contains(command.project), state.projects.contains(where: { $0.id.uuidString == command.project && !$0.isRemoved }),
              let plan = handoffPlan(id: id), isHandoffPlanShared(plan, projects: state.remoteProjectIDs) else { throw RemoteFailure.invalidCommand }
        return plan
    }
    /// Recovers, restores, skips or returns one step. It never launches it: an uncertain launch only gets its card back.
    private func runRemotePlanStepAction(_ command: RemoteCommand) async throws -> String {
        let payload = try command.handoffPlanStepActionPayload()
        let plan = try await remoteSharedPlan(command, id: payload.planID)
        func control() -> HandoffPlanControl { handoffPlanControl(for: plan.id) }
        guard let step = plan.step(id: payload.stepID), !control().isWithdrawn else { throw RemoteFailure.invalidCommand }
        let active = Set(activeChats.filter { !$0.isScheduledRecord }.map(\.id))
        let status = plan.effectiveStatus(for: step, control: control(), activeChatIDs: active), notStarted = status == .pending || status == .staged
        // The card goes to the chat the user acts from, when that is a chat of the plan.
        let source = chat(command.chat).flatMap { chat in
            chat.projectID.uuidString == command.project && handoffPlans(forChat: chat).contains { $0.id == plan.id } ? chat.id : nil
        }
        let done: Bool
        switch payload.action {
        case RemoteHandoffPlanStepAction.resetUncertain:
            if status == .uncertain {
                _ = resetAndRestageUncertainHandoffPlanStep(planID: plan.id, stepID: step.id, sourceChatID: source)
                // Without an active chat for the card the step is still reset and can be staged later.
                done = control().stepLaunchStates[step.id.lowercased()] != .uncertain
            } else { done = notStarted }
        case RemoteHandoffPlanStepAction.restoreDismissed:
            done = notStarted && (!control().dismissedStepIDs.contains(step.id.lowercased())
                || restoreHandoffPlanStep(planID: plan.id, stepID: step.id, sourceChatID: source))
        case RemoteHandoffPlanStepAction.skip:
            done = status == .skipped || (status == .pending && setHandoffPlanStepSkipped(planID: plan.id, stepID: step.id, skipped: true))
        case RemoteHandoffPlanStepAction.unskip:
            // A returned step can already have its card.
            done = notStarted || (status == .skipped && setHandoffPlanStepSkipped(planID: plan.id, stepID: step.id, skipped: false))
        default: throw RemoteFailure.invalidCommand
        }
        guard done else { throw RemoteFailure.invalidCommand }
        AppLog.lifecycle.notice("Remote client: \(payload.action, privacy: .public) of step \(step.id, privacy: .public) in handoff plan \(plan.id, privacy: .public)")
        return "submitted"
    }
    private func applyRemoteQueueEdit(_ message: QueuedMessage, text: String) async throws -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !queuedMessageIsClaimed(message.id) else { throw RemoteFailure.invalidCommand }
        let change = editQueuedMessage(message.id, text: text, threadID: message.threadID)
        guard change == .applied || change == .unchanged else { throw RemoteFailure.invalidCommand }
        try await store.save(state)
        return "submitted"
    }
    /// An idle chat with a waiting, unclaimed queue. The caller has checked that the agent is connected and signed in.
    private func canSendRemoteQueueNow(_ chat: String) -> Bool {
        let messages = queue(for: chat), claimed = claimedQueueIDs, run = runs[chat] ?? ChatRunState()
        return !messages.isEmpty && !run.running && !run.sending && run.priorityMessageID == nil
            && messages.allSatisfy { !claimed.contains($0.id) }
            && !codingWorkerHoldsChat(chat) && !isWorktreeMissing(forChat: chat)
    }
    /// Writes the state with a phone message just put in the desktop queue, before the command is acknowledged. When the
    /// write fails and the message still waits, it is taken out again and the command is rejected: nothing was queued or
    /// sent. A message the drain already took has gone out, so its command stands.
    private func saveRemoteQueued(_ id: String) async throws {
        do { try await store.save(state) } catch {
            guard queuedMessages.contains(where: { $0.id == id }) else { return }
            state.queuedMessages = queuedMessages.filter { $0.id != id }
            persist()
            AppLog.delivery.error("Phone message not queued, the app state could not be saved: \(error.localizedDescription, privacy: .public)")
            throw RemoteFailure.invalidCommand
        }
    }
    /// The pending request a phone command names by its handle, in that chat only.
    private func remoteRequest(_ command: RemoteCommand, chat: String) -> PendingAction? {
        guard let id = command.approval.flatMap(UUID.init(uuidString:)) else { return nil }
        return pending.first { $0.threadID == chat && $0.interaction.id == id }
    }
    /// Answers a pending request for the phone. A definite rejection sent nothing; any other failure stays uncertain.
    private func answerRemote(_ action: PendingAction, response: AgentInteractionResponse) async throws {
        do {
            try await clientForChat(action.threadID).answer(action.interaction.id, session: action.interaction.session, response: response)
        } catch let failure as AgentOperationFailure where failure.rejection != nil && !failure.uncertain {
            throw RemoteFailure.invalidCommand
        }
        pending.removeAll { $0.id == action.id }; removeActionNotices([action])
        refreshDockBadge()
    }
}

// MARK: dangerous actions of the direct connection

@MainActor extension WorkspaceModel {
    private static func directError(_ status: Int, _ code: String, _ message: String) -> DirectActionError {
        DirectActionError(status: status, errorCode: code, message: message)
    }

    func listDirectFolders(path: String?, allowExistingProjects: Bool = false) async -> Result<DirectFolderListResponse, DirectActionError> {
        let projects = Set(state.visibleProjects.map(\.path))
        // A slow disk or a system permission dialog must not hold the main thread.
        return await Task.detached {
            ProtectedFolderPolicy.listSubdirectories(at: path, existingProjectPaths: projects, allowExistingProjects: allowExistingProjects).mapError(\.directError)
        }.value
    }

    func confirmDirectDangerousAction(_ request: DirectConfirmRequest, sessionID: UUID) async -> Result<DirectConfirmResponse, DirectActionError> {
        guard let action = DirectDangerousAction(rawValue: request.action) else { return .failure(Self.unknownDirectAction) }
        let summary: (target: String, title: String, effect: String, details: [String])
        do {
            summary = switch action {
            case .addProject: try addProjectSummary(request.target)
            case .deleteProject: try await deleteProjectSummary(request.target)
            case .launchPlanStepFullAccess: try launchPlanStepSummary(request.target)
            case .widenProjectRole, .enableProjectAddOn, .addProjectFolder, .grantProjectFolderWrite, .enableProjectAccessPreset,
                 .setProjectDeliveryBoundary, .setAssistantProjectEnabled:
                try projectAccessChange(action, request.target).summary
            case .relocateProject: try relocateProjectSummary(request.target)
            case .runOverviewCardAction: try await cardActionSummary(request.target)
            case .enableAutonomy: try enableAutonomySummary(request.target)
            case .clearAutonomyPause: try clearAutonomyPauseSummary(request.target)
            case .installWatchdog: try installWatchdogSummary(request.target)
            case .raiseProjectAutonomyMode: try raisedAutonomyMode(request.target).summary
            case .confirmManualLive: try manualLiveSummary(request.target)
            case .applySettingsProposal: try await applySettingsProposalSummary(request.target)
            case .cancelOrphanTrain: try orphanTrain(request.target).summary
            case .runNeedsNetworkStandard: try needsNetworkRun(request.target).summary
            case .setAssistantMode: try await raisedAssistantMode(request.target).summary
            case .setOfflineBacklogWorker: try onlineBacklogWorker(request.target).summary
            case .assistantRedoDecision: try await publishedRedoSummary(request.target)
            }
        } catch { return .failure(error) }
        let issued = directConfirmationGate.issue(sessionID: sessionID, action: action.rawValue, target: confirmedSubject(action, summary.target))
        return .success(DirectConfirmResponse(token: issued.token, expiresAt: Self.remoteTimestampFormatter.string(from: issued.expiresAt), action: action.rawValue,
                                              target: summary.target, title: summary.title, effect: summary.effect, details: summary.details))
    }

    func executeDirectDangerousAction(_ request: DirectExecuteActionRequest, sessionID: UUID) async -> Result<DirectExecuteActionResponse, DirectActionError> {
        guard let action = DirectDangerousAction(rawValue: request.action) else { return .failure(Self.unknownDirectAction) }
        if case .failure(let refusal) = directConfirmationGate.consume(token: request.confirmationToken, origin: .direct(sessionID: sessionID), action: action.rawValue,
                                                                       target: confirmedSubject(action, request.target)) {
            AppLog.remote.notice("Direct action \(action.rawValue, privacy: .public) refused: \(refusal.rawValue, privacy: .public)")
            return .failure(refusal.directError)
        }
        userActivityClock.recordRemoteActivity(at: coordinatorAutomation.clock())
        do {
            let response = switch action {
            case .addProject: try addDirectProject(request.target)
            case .deleteProject: try await deleteDirectProject(request.target)
            case .launchPlanStepFullAccess: try await launchDirectPlanStep(request.target)
            case .widenProjectRole, .enableProjectAddOn, .addProjectFolder, .grantProjectFolderWrite, .enableProjectAccessPreset,
                 .setProjectDeliveryBoundary, .setAssistantProjectEnabled:
                try await widenDirectProject(action, request.target)
            case .relocateProject: try await relocateDirectProject(request.target)
            case .runOverviewCardAction: try await runDirectCardAction(request.target)
            case .enableAutonomy: try enableDirectAutonomy(request.target)
            case .clearAutonomyPause: try clearDirectAutonomyPause(request.target)
            case .installWatchdog: try installDirectWatchdog(request.target)
            case .raiseProjectAutonomyMode: try raiseDirectAutonomyMode(request.target)
            case .confirmManualLive: try await confirmDirectManualLive(request.target)
            case .applySettingsProposal: try await applyDirectSettingsProposal(request.target)
            case .cancelOrphanTrain: try await cancelDirectOrphanTrain(request.target)
            case .runNeedsNetworkStandard: try await launchDirectNeedsNetworkRun(request.target)
            case .setAssistantMode: try await raiseDirectAssistantMode(request.target)
            case .setOfflineBacklogWorker: try restoreDirectBacklogNetwork(request.target)
            case .assistantRedoDecision: try await redoDirectPublishedDecision(request.target)
            }
            AppLog.remote.notice("Direct action \(action.rawValue, privacy: .public) done")
            return .success(response)
        } catch {
            AppLog.remote.notice("Direct action \(action.rawValue, privacy: .public) failed: \(error.errorCode, privacy: .public)")
            return .failure(error)
        }
    }

    private static var unknownDirectAction: DirectActionError {
        directError(400, "unknown_action", L10n.text("Mac не знает это действие. Обнови Switchboard.", "The Mac does not know this action. Update Switchboard."))
    }

    /// What a confirmation is bound to. For a plan also the step itself: an agent can rewrite the plan after the user confirmed.
    /// For a moved project also the project it would be merged into.
    private func confirmedSubject(_ action: DirectDangerousAction, _ target: String) -> String {
        switch action {
        case .addProject: return ProtectedFolderPolicy.canonicalPath(target) ?? target
        case .deleteProject: return target.lowercased()
        case .enableAutonomy, .clearAutonomyPause, .installWatchdog: return target
        case .launchPlanStepFullAccess:
            guard let (plan, step) = try? narrowBlockedStep(target) else { return target.lowercased() }
            return [plan.id.lowercased(), step.id.lowercased(), step.targetProjectID.uuidString, step.title, step.prompt].joined(separator: "\n")
        case .widenProjectRole, .enableProjectAddOn, .addProjectFolder, .grantProjectFolderWrite, .enableProjectAccessPreset, .relocateProject, .raiseProjectAutonomyMode,
             .cancelOrphanTrain, .runNeedsNetworkStandard, .setOfflineBacklogWorker, .setProjectDeliveryBoundary, .setAssistantProjectEnabled:
            guard var request = DirectProjectActionTarget(target) else { return target }
            let id = UUID(uuidString: request.project)
            request.project = id?.uuidString ?? request.project
            request.path = request.path.map { ProtectedFolderPolicy.canonicalPath($0) ?? $0 }
            guard action == .relocateProject, let id, let path = request.path else { return request.target }
            return request.target + "\n" + (projectToMergeInto(id, path: path)?.id.uuidString ?? "")
        case .runOverviewCardAction:
            guard var request = DirectOverviewCardActionTarget(target) else { return target }
            request.projectID = UUID(uuidString: request.projectID)?.uuidString ?? request.projectID
            return request.target
        case .confirmManualLive: return DirectConfirmManualLiveTarget(target)?.target ?? target
        case .applySettingsProposal: return DirectSettingsProposalTarget(target).map(Self.canonical)?.target ?? target
        case .setAssistantMode: return Self.assistantMode(target)?.request.target ?? target
        case .assistantRedoDecision: return Self.assistantRedo(target)?.request.target ?? target
        }
    }

    // MARK: add_project

    private func newProjectFolder(_ target: String) throws(DirectActionError) -> String {
        let path: String
        switch ProtectedFolderPolicy.validateProjectFolder(target) {
        case .success(let folder): path = folder
        case .failure(let refusal): throw refusal.directError
        }
        guard !state.visibleProjects.contains(where: { ProtectedFolderPolicy.canonicalPath($0.path) == path }) else {
            throw Self.directError(409, "already_project", ProtectedFolderPolicy.alreadyProjectMessage())
        }
        return path
    }
    private func addProjectSummary(_ target: String) throws(DirectActionError) -> (target: String, title: String, effect: String, details: [String]) {
        let path = try newProjectFolder(target)
        return (path, L10n.text("Добавить проект «\(URL(fileURLWithPath: path).lastPathComponent)»?", "Add the project “\(URL(fileURLWithPath: path).lastPathComponent)”?"),
                L10n.text("Агенты в чатах этого проекта смогут читать и менять файлы в папке.", "Agents in this project's chats will be able to read and change files in the folder."),
                [L10n.text("Папка на Mac: \(path)", "Folder on the Mac: \(path)"),
                 L10n.text("Если проект уже был в Switchboard, вернутся его чаты.", "If the project was in Switchboard before, its chats come back.")])
    }
    private func addDirectProject(_ target: String) throws(DirectActionError) -> DirectExecuteActionResponse {
        let id = addProjects(paths: [try newProjectFolder(target)])[0]
        // The page that is open on the Mac stays.
        if projectID == nil { selectProject(id) }
        return DirectExecuteActionResponse(ok: true, projectId: id.uuidString)
    }

    // MARK: delete_project

    private func directProject(_ id: String) throws(DirectActionError) -> Project {
        guard let id = UUID(uuidString: id), let project = self.project(id), !project.isRemoved else {
            throw Self.directError(404, "project_not_found", L10n.text("Такого проекта уже нет.", "This project no longer exists."))
        }
        return project
    }
    private func deletableProject(_ target: String) async throws(DirectActionError) -> Project {
        // Before that the job list may still be empty.
        await ensureSchedulerReady()
        let project = try directProject(target)
        if let blocker = projectDeletionBlocker(project.id) { throw Self.directError(409, "project_has_jobs", blocker) }
        return project
    }
    private func deleteProjectSummary(_ target: String) async throws(DirectActionError) -> (target: String, title: String, effect: String, details: [String]) {
        let project = try await deletableProject(target), count = state.chats.count { $0.projectID == project.id && !$0.isArchived }
        return (project.id.uuidString, L10n.text("Удалить проект «\(project.name)»?", "Delete the project “\(project.name)”?"),
                L10n.text("Проект пропадёт из Switchboard, а его активные чаты уйдут в архив.", "The project leaves Switchboard, and its active chats go to the archive."),
                [L10n.text("Активных чатов в архив: \(count)", "Active chats to archive: \(count)"),
                 L10n.text("Папка и файлы останутся на Mac: \(project.path)", "The folder and its files stay on the Mac: \(project.path)")])
    }
    private func deleteDirectProject(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let project = try await deletableProject(target), earlier = error
        guard await deleteProject(project.id) else {
            throw Self.directError(409, "project_not_deleted", newError(since: earlier)
                ?? L10n.text("Не все чаты проекта удалось заархивировать, поэтому он остался. Останови их работу и повтори.",
                             "Not all chats of the project could be archived, so it stays. Stop their work and try again."))
        }
        return DirectExecuteActionResponse(ok: true, projectId: project.id.uuidString)
    }

    // MARK: launch_plan_step_full_access

    private func narrowBlockedStep(_ target: String) throws(DirectActionError) -> (plan: HandoffPlan, step: HandoffPlanStep) {
        // From the disk, like the launch itself.
        guard let plan = HandoffPlanStore.load(id: target.lowercased(), projects: state.projects, directory: handoffPlansDirectory),
              isHandoffPlanShared(plan, projects: state.remoteProjectIDs) else {
            throw Self.directError(404, "plan_not_found", L10n.text("Такого плана уже нет.", "This plan no longer exists."))
        }
        let control = handoffPlanControl(for: plan.id)
        guard control.pausedReason == .narrowAccessBlocked, !control.isWithdrawn, control.finishedAt == nil,
              let step = remainingStepsForAutoAdvanceReview(plan: plan).first else {
            throw Self.directError(409, "plan_not_blocked", L10n.text("План больше не ждёт ручного запуска с полными правами.", "The plan no longer waits for a manual launch with full access."))
        }
        return (plan, step)
    }
    private func launchPlanStepSummary(_ target: String) throws(DirectActionError) -> (target: String, title: String, effect: String, details: [String]) {
        let (plan, step) = try narrowBlockedStep(target), project = self.project(step.targetProjectID)?.name ?? step.targetProjectName
        return (plan.id.lowercased(), L10n.text("Запустить шаг «\(step.title)» с полными правами?", "Launch the step “\(step.title)” with full access?"),
                L10n.text("Агент получит все права проекта, в том числе его ключи, файлы .env и внешние папки.",
                          "The agent gets the project's full access, including its secrets, .env files and outside folders."),
                [L10n.text("План: \(plan.title)", "Plan: \(plan.title)"), L10n.text("Проект: \(project)", "Project: \(project)")])
    }
    private func launchDirectPlanStep(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let (plan, step) = try narrowBlockedStep(target), earlier = error
        guard let chat = await launchNarrowBlockedStepManually(planID: plan.id) else {
            throw Self.directError(409, "launch_failed", newError(since: earlier)
                ?? L10n.text("Шаг не запустился. Проверь план на Mac.", "The step did not start. Check the plan on the Mac."))
        }
        return DirectExecuteActionResponse(ok: true, projectId: step.targetProjectID.uuidString, chatId: chat.id)
    }

    // MARK: run_overview_card_action

    /// The card and the action as the project's data has them now, both before the confirmation and before the start.
    private func macCardAction(_ target: String) async throws(DirectActionError)
        -> (target: DirectOverviewCardActionTarget, project: Project, card: ProjectOverview.Card, action: ProjectOverview.Action, request: OverviewActionRequest) {
        guard var target = DirectOverviewCardActionTarget(target), target.inputText == nil || target.choiceID == nil else { throw Self.invalidProjectTarget }
        await projectOverviews.reread()
        guard !shuttingDown, let id = UUID(uuidString: target.projectID), state.remoteProjectIDs.contains(id.uuidString),
              let project = overviewModuleProjects.first(where: { $0.id == id }), let snapshot = projectOverviews.snapshots[id] else {
            throw Self.cardRefusal(.unavailable)
        }
        target.projectID = id.uuidString
        let request = OverviewActionRequest(projectID: id, cardID: target.cardID, actionID: target.actionID, digest: target.digest, input: target.inputText ?? target.choiceID)
        do throws(OverviewActionRequest.Refusal) {
            let (card, action) = try request.resolve(cards: snapshot.cards, records: overviewActions.records, hasScript: project.overview?.actionScript != "",
                                                     remote: true, allowMacOnly: true, bodyVisible: target.bodyVisible)
            // Every other action has its own command, and an ID in the wrong field is not what the user approved.
            guard action.requiresMac else { throw OverviewActionRequest.Refusal.unknownAction }
            if case .choice = action.input { guard target.inputText == nil else { throw OverviewActionRequest.Refusal.badInput } }
            if case .text = action.input { guard target.choiceID == nil else { throw OverviewActionRequest.Refusal.badInput } }
            return (target, project, card, action, request)
        } catch { throw Self.cardRefusal(error) }
    }
    private static func cardRefusal(_ refusal: OverviewActionRequest.Refusal) -> DirectActionError {
        let code = switch refusal {
        case .cardChanged: "card_changed"
        case .busy: "card_busy"
        case .needsMac: "needs_mac"
        case .bodyHidden: "body_hidden"
        case .badInput: "invalid_input"
        case .unavailable, .unknownAction, .noScript, .notSaved: "card_action_unavailable"
        }
        return directError(409, code, refusal.message)
    }
    private func cardActionSummary(_ target: String) async throws(DirectActionError) -> ActionSummary {
        let (target, project, card, action, _) = try await macCardAction(target)
        var details = [L10n.text("Проект: \(project.name)", "Project: \(project.name)"), L10n.text("Карточка: \(card.title)", "Card: \(card.title)")]
        if let text = target.inputText, !text.isEmpty { details.append(L10n.text("Твой текст: \(text)", "Your text: \(text)")) }
        if case .choice(let options, _) = action.input, let choice = options.first(where: { $0.id == target.choiceID }) {
            details.append(L10n.text("Твой выбор: \(choice.label)", "Your choice: \(choice.label)"))
        }
        return (target.target, L10n.text("Выполнить «\(action.label)» на Mac?", "Run “\(action.label)” on the Mac?"),
                L10n.text("Проект отметил это действие «только на Mac». Оно выполнится на Mac без тебя рядом и может открыть там окно или ждать ответа.",
                          "The project marked this action as Mac only. It runs on the Mac while you are away and may open a window or wait for an answer there."),
                details)
    }
    private func runDirectCardAction(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let (target, project, _, _, request) = try await macCardAction(target)
        do { try await overviewActions.submit(request, remote: true, allowMacOnly: true, bodyVisible: target.bodyVisible) } catch { throw Self.cardRefusal(error) }
        return DirectExecuteActionResponse(ok: true, projectId: project.id.uuidString)
    }

    // MARK: project settings

    private typealias ActionSummary = (target: String, title: String, effect: String, details: [String])

    private func projectActionTarget(_ target: String) throws(DirectActionError) -> (project: Project, request: DirectProjectActionTarget) {
        guard let request = DirectProjectActionTarget(target) else { throw Self.invalidProjectTarget }
        return (try directProject(request.project), request)
    }
    private static var invalidProjectTarget: DirectActionError {
        directError(400, "invalid_target", L10n.text("Mac не понимает, что изменить. Обнови страницу.", "The Mac does not understand what to change. Reload the page."))
    }
    private static func alreadyOn(_ name: String) -> DirectActionError {
        directError(409, "already_set", L10n.text("«\(name)» уже включено в проекте.", "“\(name)” is already on in the project."))
    }

    /// Checks the change against the project as it is now, both before the confirmation and before `apply`.
    private func projectAccessChange(_ action: DirectDangerousAction, _ target: String) throws(DirectActionError) -> (summary: ActionSummary, project: Project, apply: () async -> Void) {
        let (project, request) = try projectActionTarget(target), id = project.id.uuidString
        let projectLine = L10n.text("Проект: \(project.name)", "Project: \(project.name)")
        switch action {
        case .widenProjectRole:
            let current = project.chatRole(roleCatalog)
            guard let role = roleCatalog.interactive.first(where: { $0.id == request.value }) else { throw Self.invalidProjectTarget }
            guard role.id != current.id else { throw Self.alreadyOn(role.title) }
            let effect = role.id == AgentRoleID.fullOperator
                ? L10n.text("Агенты получат полный доступ к Mac без подтверждений: файлы, команды, сеть, коннекторы и твой Chrome.",
                            "Agents get full access to the Mac without prompts: files, commands, network, connectors and your Chrome.")
                : role.summary
            return ((DirectProjectActionTarget(project: id, value: role.id).target,
                     L10n.text("Дать проекту роль «\(role.title)»?", "Give the project the role “\(role.title)”?"), effect,
                     [projectLine, L10n.text("Роль сейчас: \(current.title)", "Role now: \(current.title)"),
                      L10n.text("Роль получат новые чаты и чаты без своей роли.", "New chats and chats without a role of their own get it.")]),
                    project, { self.changeProjectAccess(project, chatRole: role.id) })
        case .enableProjectAddOn:
            let addOns = Self.projectAddOns(project)
            guard let addOn = request.value.flatMap(RoleAddOn.init(rawValue:)), SSHTargetRule.canEnableProjectDefaultFromRemote(addOn) else { throw Self.invalidProjectTarget }
            guard !addOns.contains(addOn) else { throw Self.alreadyOn(addOn.title) }
            return ((DirectProjectActionTarget(project: id, value: addOn.rawValue).target,
                     L10n.text("Включить «\(addOn.title)» в проекте?", "Turn on “\(addOn.title)” in the project?"), addOn.summary,
                     [projectLine, L10n.text("Дополнение получат новые чаты и чаты без своих дополнений.", "New chats and chats without add-ons of their own get it.")]),
                    project, { self.changeProjectAccess(project, addOns: addOns.union([addOn])) })
        case .enableProjectAccessPreset:
            let presets = project.accessPresets ?? []
            guard let preset = request.value.flatMap(AccessPresetCatalog.preset) else { throw Self.invalidProjectTarget }
            guard !presets.contains(preset.id) else { throw Self.alreadyOn(preset.title) }
            var details = [projectLine]
            func add(_ russian: String, _ english: String, _ values: [String]) {
                if !values.isEmpty { details.append(L10n.text(russian, english) + ": " + values.joined(separator: ", ")) }
            }
            add("Чтение", "Reads", preset.read)
            add("Запись", "Writes", preset.write)
            add("Команды вне песочницы", "Commands outside the sandbox", preset.unsandboxed)
            add("Сокеты", "Sockets", preset.unixSockets)
            return ((DirectProjectActionTarget(project: id, value: preset.id).target,
                     L10n.text("Включить набор «\(preset.title)» в проекте?", "Turn on the set “\(preset.title)” in the project?"), preset.summary, details),
                    project, { self.changeProjectAccess(project, presets: presets + [preset.id]) })
        case .addProjectFolder:
            let path = try projectFolder(request), roots = project.extraRoots ?? [], writable = request.writable == true
            guard path != ProtectedFolderPolicy.canonicalPath(project.path), extraRootIndices(roots, matching: path).isEmpty else {
                throw Self.directError(409, "already_added", L10n.text("Эта папка уже доступна проекту.", "The project already has this folder."))
            }
            return ((DirectProjectActionTarget(project: id, path: path, writable: writable).target,
                     L10n.text("Открыть проекту папку «\(URL(fileURLWithPath: path).lastPathComponent)»?", "Open the folder “\(URL(fileURLWithPath: path).lastPathComponent)” to the project?"),
                     writable ? Self.folderWriteEffect : L10n.text("Агенты проекта смогут читать файлы в этой папке.", "The project's agents will be able to read files in this folder."),
                     [projectLine, L10n.text("Папка на Mac: \(path)", "Folder on the Mac: \(path)")]),
                    project, { self.changeProjectAccess(project, extraRoots: roots + [.init(path: path, writable: writable)]) })
        case .grantProjectFolderWrite:
            let path = try projectFolder(request)
            var roots = project.extraRoots ?? []
            let matching = extraRootIndices(roots, matching: path)
            guard !matching.isEmpty else {
                throw Self.directError(404, "folder_not_added", L10n.text("Этой папки уже нет в проекте.", "The project no longer has this folder."))
            }
            guard matching.contains(where: { !roots[$0].writable }) else {
                throw Self.directError(409, "already_set", L10n.text("Запись в эту папку уже разрешена.", "Writing to this folder is already allowed."))
            }
            for index in matching { roots[index].writable = true }
            let changed = roots
            return ((DirectProjectActionTarget(project: id, path: path, writable: true).target,
                     L10n.text("Разрешить запись в «\(URL(fileURLWithPath: path).lastPathComponent)»?", "Allow writing to “\(URL(fileURLWithPath: path).lastPathComponent)”?"),
                     Self.folderWriteEffect, [projectLine, L10n.text("Папка на Mac: \(path)", "Folder on the Mac: \(path)")]),
                    project, { self.changeProjectAccess(project, extraRoots: changed) })
        case .setProjectDeliveryBoundary:
            guard request.value == ProjectDeliveryBoundary.own.rawValue, request.path == nil, request.writable == nil else { throw Self.invalidProjectTarget }
            guard project.resolvedDeliveryBoundary != .own else {
                throw Self.directError(409, "already_set", L10n.text("Проект уже отмечен как твой.", "The project is already marked as your own."))
            }
            return ((DirectProjectActionTarget(project: id, value: ProjectDeliveryBoundary.own.rawValue).target,
                     L10n.text("Отметить проект как свой?", "Mark the project as your own?"),
                     L10n.text("В режиме полного цикла приложение сможет само вливать проверенные ветки в основную ветку и отправлять их на сервер.",
                               "In the full cycle mode the app will be able to merge verified branches into the main branch and push them by itself."),
                     [projectLine, L10n.text("Сейчас: клиентский проект, только отдельные ветки", "Now: a client project, separate branches only"),
                      L10n.text("Режим автономности: \(ProjectSettingsView.title(project.resolvedAutonomyMode))", "Autonomy mode: \(ProjectSettingsView.title(project.resolvedAutonomyMode))")]),
                    project, { await self.setProjectDeliveryBoundary(projectID: project.id, boundary: .own) })
        case .setAssistantProjectEnabled:
            guard request.value == "true", request.path == nil, request.writable == nil else { throw Self.invalidProjectTarget }
            guard !state.resolvedAssistantEnabledProjects.contains(project.id) else { throw Self.alreadyOn(L10n.text("Ассистент", "Assistant")) }
            return ((DirectProjectActionTarget(project: id, value: "true").target,
                     L10n.text("Включить ассистента в проекте?", "Turn on the assistant in the project?"),
                     L10n.text("Ассистент сможет читать чаты, бэклог и историю git этого проекта. Что он делает сам, решает его режим.",
                               "The assistant will be able to read the chats, the backlog and the git history of this project. Its mode decides what it does by itself."),
                     [projectLine, L10n.text("Режим ассистента: \(Self.title(state.resolvedAssistantMode))", "Mode of the assistant: \(Self.title(state.resolvedAssistantMode))"),
                      project.resolvedDeliveryBoundary == .own ? L10n.text("Граница доставки: свой проект", "Delivery boundary: your own project")
                          : L10n.text("Граница доставки: клиентский проект, только отдельные ветки", "Delivery boundary: a client project, separate branches only")]),
                    project, { await self.setAssistantProjectEnabled(projectID: project.id, enabled: true) })
        case .addProject, .deleteProject, .launchPlanStepFullAccess, .relocateProject, .runOverviewCardAction,
             .enableAutonomy, .clearAutonomyPause, .installWatchdog, .raiseProjectAutonomyMode, .confirmManualLive, .applySettingsProposal, .cancelOrphanTrain,
             .runNeedsNetworkStandard, .setAssistantMode, .setOfflineBacklogWorker, .assistantRedoDecision: throw Self.unknownDirectAction
        }
    }
    private static var folderWriteEffect: String {
        L10n.text("Агенты проекта смогут читать, менять и удалять файлы в этой папке.", "The project's agents will be able to read, change and delete files in this folder.")
    }
    private func projectFolder(_ request: DirectProjectActionTarget) throws(DirectActionError) -> String {
        switch ProtectedFolderPolicy.validateProjectFolder(request.path ?? "") {
        case .success(let folder): return folder
        case .failure(let refusal): throw refusal.directError
        }
    }
    private func widenDirectProject(_ action: DirectDangerousAction, _ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let change = try projectAccessChange(action, target)
        await change.apply()
        return DirectExecuteActionResponse(ok: true, projectId: change.project.id.uuidString)
    }

    // MARK: autonomy and Watchdog

    private func requireTarget(_ target: String, _ expected: String) throws(DirectActionError) {
        guard target == expected else { throw Self.invalidProjectTarget }
    }
    private func requireAutonomyOff(_ target: String) throws(DirectActionError) {
        try requireTarget(target, DirectDangerousAction.autonomyTarget)
        guard !state.isCoordinatorAutonomyEnabled else {
            throw Self.directError(409, "already_set", L10n.text("Автономия координатора уже включена.", "The coordinator's autonomy is already on."))
        }
    }
    private func enableAutonomySummary(_ target: String) throws(DirectActionError) -> ActionSummary {
        try requireAutonomyOff(target)
        let projects = state.projects.filter { !$0.isRemoved && $0.resolvedAutonomyMode != .off }
        var details = projects.map { "\($0.name): \(ProjectSettingsView.title($0.resolvedAutonomyMode))" }
        if details.isEmpty { details = [L10n.text("Во всех проектах автономность сейчас выключена.", "Autonomy is now off in every project.")] }
        details.append(state.isCoordinatorLaunchMandateEnabled
            ? L10n.text("Координатор сможет сам запускать задачи.", "The coordinator will be able to launch tasks by itself.")
            : L10n.text("Запуск задач координатором останется выключен.", "Task launches by the coordinator stay off."))
        return (target, L10n.text("Включить автономию координатора?", "Turn on the coordinator's autonomy?"),
                L10n.text("Приложение будет само продолжать чаты и работать с бэклогом, без твоего нажатия. Что можно в проекте, решает его режим.",
                          "The app will continue chats and work on the backlog by itself, without your click. Each project's mode decides what is allowed there."),
                details)
    }
    private func enableDirectAutonomy(_ target: String) throws(DirectActionError) -> DirectExecuteActionResponse {
        try requireAutonomyOff(target)
        setCoordinatorAutonomyEnabled(true)
        return DirectExecuteActionResponse(ok: true)
    }

    private func openBreaker(_ target: String) throws(DirectActionError) -> AutonomyCircuitBreaker {
        try requireTarget(target, DirectDangerousAction.autonomyTarget)
        guard let breaker = state.autonomyCircuitBreaker, breaker.isOpen else {
            throw Self.directError(409, "nothing_to_clear", L10n.text("Предохранитель автономии не сработал. Квоты и бюджеты восстановятся сами.",
                                                                      "The autonomy circuit breaker is not open. Quotas and budgets recover by themselves."))
        }
        return breaker
    }
    private func clearAutonomyPauseSummary(_ target: String) throws(DirectActionError) -> ActionSummary {
        let breaker = try openBreaker(target)
        return (target, L10n.text("Снять паузу автономии?", "Clear the autonomy pause?"),
                L10n.text("Автономная работа продолжится. Если причина сбоев осталась, они могут повториться.",
                          "Autonomous work goes on. If the cause of the failures is still there, they can happen again."),
                [CoordinatorAutonomySettings.breakerSummary(corrupt: breaker.isCorrupt)])
    }
    private func clearDirectAutonomyPause(_ target: String) throws(DirectActionError) -> DirectExecuteActionResponse {
        _ = try openBreaker(target)
        resetAutonomyCircuitBreaker()
        return DirectExecuteActionResponse(ok: true)
    }

    private func installableWatchdog(_ target: String) throws(DirectActionError) -> AutonomyWatchdogStatus {
        try requireTarget(target, DirectDangerousAction.watchdogTarget)
        let status = remoteWatchdogStatus
        guard status != .current else {
            throw Self.directError(409, "already_set", L10n.text("Watchdog уже установлен и совпадает с этой сборкой.", "The Watchdog is already installed and matches this build."))
        }
        return status
    }
    private func installWatchdogSummary(_ target: String) throws(DirectActionError) -> ActionSummary {
        let status = try installableWatchdog(target)
        return (target, status.installTitle() + "?",
                L10n.text("Watchdog из этой сборки сможет перезапускать Switchboard и возвращать прошлую сборку, если новая не запустилась. Без него приложение не устанавливает свои сборки само.",
                          "The Watchdog from this build will be able to restart Switchboard and bring back the previous build when a new one does not start. Without it the app does not install its own builds."),
                [L10n.text("Сейчас: \(status.title())", "Now: \(status.title())")])
    }
    private func installDirectWatchdog(_ target: String) throws(DirectActionError) -> DirectExecuteActionResponse {
        _ = try installableWatchdog(target)
        installAutonomyWatchdog(from: autonomyWatchdog.bundledScript)
        if let problem = autonomyWatchdogError { throw Self.directError(409, "watchdog_not_installed", problem) }
        autonomyBacklogExecutor.reconcile()
        return DirectExecuteActionResponse(ok: true)
    }

    /// Checked against the project's mode both before the confirmation and before the change.
    private func raisedAutonomyMode(_ target: String) throws(DirectActionError) -> (summary: ActionSummary, project: Project, mode: ProjectAutonomyMode) {
        let (project, request) = try projectActionTarget(target), current = project.resolvedAutonomyMode
        guard let mode = request.value.flatMap(ProjectAutonomyMode.init(rawValue:)), request.path == nil, request.writable == nil else { throw Self.invalidProjectTarget }
        guard mode > current else {
            throw Self.directError(409, "already_set", L10n.text("В проекте уже такой или более высокий режим автономности.", "The project already has this autonomy mode or a higher one."))
        }
        let title = ProjectSettingsView.title(mode)
        var details = [L10n.text("Проект: \(project.name)", "Project: \(project.name)"),
                       L10n.text("Режим сейчас: \(ProjectSettingsView.title(current))", "Mode now: \(ProjectSettingsView.title(current))")]
        if !state.isCoordinatorAutonomyEnabled {
            details.append(L10n.text("Начнёт работать, когда ты включишь автономию координатора.", "It takes effect when you turn on the coordinator's autonomy."))
        }
        return ((DirectProjectActionTarget(project: project.id.uuidString, value: mode.rawValue).target,
                 L10n.text("Включить в проекте режим «\(title)»?", "Set the project to “\(title)”?"), ProjectSettingsView.hint(mode), details), project, mode)
    }
    private func raiseDirectAutonomyMode(_ target: String) throws(DirectActionError) -> DirectExecuteActionResponse {
        let change = try raisedAutonomyMode(target)
        updateProjectAutonomyMode(change.project.id, change.mode)
        return DirectExecuteActionResponse(ok: true, projectId: change.project.id.uuidString)
    }

    // MARK: confirm_manual_live

    private static var staleConfirmDigest: DirectActionError {
        directError(409, "stale_confirm_digest", ReleasePoolText.staleCheck)
    }
    private static var unpublishedUnavailable: DirectActionError {
        directError(409, "unpublished_unavailable", L10n.text("Сейчас эти изменения нельзя опубликовать. Повтори позже.", "These changes cannot be published now. Try again later."))
    }
    /// The changes that the target names, as the pool has them now: both before the confirmation and before the publication.
    private func manualLiveChanges(_ target: String) throws(DirectActionError) -> (request: DirectConfirmManualLiveTarget, titles: [String], bundle: String) {
        guard let request = DirectConfirmManualLiveTarget(target) else { throw Self.invalidProjectTarget }
        guard let info = batchReleases.unpublishedActionInfo() else { throw Self.unpublishedUnavailable }
        guard info.confirmDigest == request.confirmDigest else { throw Self.staleConfirmDigest }
        return (request, info.titles, info.bundleSHA256)
    }
    private func manualLiveSummary(_ target: String) throws(DirectActionError) -> ActionSummary {
        let (request, titles, bundle) = try manualLiveChanges(target), hash = String(bundle.prefix(12))
        let effect = L10n.text("Mac опубликует изменения в main без новой сборки. Если уже работает другая сборка, изменения вернутся в пачку.",
                               "The Mac publishes the changes to main without a new build. If another build runs already, the changes go back to the batch.")
        return (request.target, L10n.text("Опубликовать изменения (\(titles.count))?", "Publish the changes (\(titles.count))?"), effect,
                titles.map { L10n.text("Ветка: \($0)", "Branch: \($0)") } + [L10n.text("Сборка: \(hash)", "Build: \(hash)")])
    }
    private func confirmDirectManualLive(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let request = try manualLiveChanges(target).request, project = autonomyBacklogExecutor.hostProject?.uuidString
        switch await batchReleases.startPublishUnpublished(expectedDigest: request.confirmDigest) {
        case .started: return .init(ok: true, projectId: project, message: ReleasePoolText.publishing)
        case .finished(let result):
            switch result {
            case .published, .reparked: return .init(ok: true, projectId: project, message: ReleasePoolText.outcome(result))
            case .staleTarget: throw Self.staleConfirmDigest
            case .unavailable: throw Self.unpublishedUnavailable
            case .failed: throw Self.directError(409, "not_published", ReleasePoolText.outcome(result))
            }
        }
    }

    // MARK: apply_settings_proposal

    private static func canonical(_ target: DirectSettingsProposalTarget) -> DirectSettingsProposalTarget {
        .init(chat: target.chat, handle: UUID(uuidString: target.handle)?.uuidString ?? target.handle, digest: target.digest.lowercased())
    }
    private static var proposalNotApplicable: DirectActionError {
        directError(409, "proposal_not_applicable", L10n.text("Этот запрос нельзя применить удалённо. Проверь его на Mac.",
                                                              "This request cannot be applied remotely. Review it on the Mac."))
    }
    /// The request as it reads now, both before the confirmation and before it is applied.
    private func settingsProposal(_ target: String) async throws(DirectActionError)
        -> (target: DirectSettingsProposalTarget, chat: Chat, review: SettingsProposalReview, notes: [SettingsProposalBoundaryNote]) {
        guard let target = DirectSettingsProposalTarget(target).map(Self.canonical) else { throw Self.invalidProjectTarget }
        await refreshSettingsProposalsAsync()
        guard let chat = state.chats.first(where: { $0.id == target.chat && !$0.isArchived }), state.remoteProjectIDs.contains(chat.projectID.uuidString),
              let entry = remoteSettingsProposals.entry(handle: target.handle, chat: chat.id, sharedProjects: state.remoteProjectIDs) else {
            throw Self.directError(404, "proposal_not_found", L10n.text("Такого запроса настроек уже нет: он решён или изменился.",
                                                                        "This settings request no longer exists: it was decided or has changed."))
        }
        guard entry.digest == target.digest else {
            throw Self.directError(409, "proposal_changed", L10n.text("Запрос настроек изменился. Проверь его ещё раз.",
                                                                      "The settings request changed. Review it again."))
        }
        guard entry.canAllow else { throw Self.proposalNotApplicable }
        return (target, chat, entry.review, entry.notes)
    }
    private func applySettingsProposalSummary(_ target: String) async throws(DirectActionError) -> ActionSummary {
        let (target, _, review, notes) = try await settingsProposal(target)
        let title = review.projects.isEmpty ? L10n.text("Изменить настройки приложения?", "Change the app settings?")
            : review.changesApp ? L10n.text("Изменить настройки приложения и проекта?", "Change the app and project settings?")
            : L10n.text("Изменить настройки проекта?", "Change the project settings?")
        return (target.target, title, review.remoteEffect(), review.confirmationDetails(boundaryNotes: notes))
    }
    private func applyDirectSettingsProposal(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let (target, chat, _, _) = try await settingsProposal(target)
        guard let review = remoteSettingsProposals.take(handle: target.handle, chat: chat.id, allow: true, sharedProjects: state.remoteProjectIDs,
                                                        allowBoundary: true, expectedDigest: target.digest) else { throw Self.proposalNotApplicable }
        switch await decideSettingsProposal(review, allow: true, chat: chat.id) {
        case .done: return DirectExecuteActionResponse(ok: true, projectId: chat.projectID.uuidString, chatId: chat.id)
        case .notApplied: throw Self.proposalNotApplicable
        case .uncertain:
            throw Self.directError(409, "proposal_uncertain", L10n.text("Настройки могли измениться, но Mac не завершил запрос. Проверь их на Mac, прежде чем повторять.",
                                                                        "The settings may have changed, but the Mac did not finish the request. Check them on the Mac before you try again."))
        }
    }

    // MARK: cancel_orphan_train

    private static var trainNotOrphaned: DirectActionError {
        directError(409, "train_not_orphaned", L10n.text("Эта пачка проверки уже завершена или снова в работе.", "This verification batch has already ended or is in work again."))
    }
    /// Checked against the queue as it is now, both before the confirmation and before the cancellation.
    private func orphanTrain(_ target: String) throws(DirectActionError) -> (summary: ActionSummary, project: Project, trainID: String) {
        let (project, request) = try projectActionTarget(target)
        guard let id = request.value, request.path == nil, request.writable == nil else { throw Self.invalidProjectTarget }
        guard verificationObserver.canCancelOrphanTrain(id, in: project), let train = remoteVerificationTrain(for: project), train.id == id else { throw Self.trainNotOrphaned }
        return ((DirectProjectActionTarget(project: project.id.uuidString, value: id).target,
                 L10n.text("Отменить брошенную пачку проверки?", "Cancel the abandoned verification batch?"),
                 L10n.text("Никто больше не ведёт эту пачку. Очередь отменит её незавершённые задачи при следующей команде. Ветки и файлы останутся.",
                           "Nobody leads this batch any more. The queue cancels its unfinished tasks at its next command. Branches and files stay."),
                 [L10n.text("Проект: \(project.name)", "Project: \(project.name)"), L10n.text("Задач в пачке: \(train.taskCount)", "Tasks in the batch: \(train.taskCount)")]), project, id)
    }
    private func cancelDirectOrphanTrain(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let (_, project, id) = try orphanTrain(target)
        guard await verificationObserver.cancelOrphanTrain(id, in: project) else { throw Self.trainNotOrphaned }
        return DirectExecuteActionResponse(ok: true, projectId: project.id.uuidString)
    }

    // MARK: run_needs_network_standard

    private static var needsNetworkUnavailable: DirectActionError {
        directError(409, "needs_network_unavailable", L10n.text("Эта задача больше не ждёт запуска со стандартной ролью.", "This task no longer waits for a start with the standard role."))
    }
    /// Checked against the run as it is now, both before the confirmation and before the launch.
    private func needsNetworkRun(_ target: String) throws(DirectActionError) -> (summary: ActionSummary, project: Project, runID: UUID) {
        let (project, request) = try projectActionTarget(target)
        guard let id = request.value.flatMap(UUID.init(uuidString:)), request.path == nil, request.writable == nil else { throw Self.invalidProjectTarget }
        guard let run = autonomyBacklogExecutor.run(id), run.projectID == project.id, AutonomyBacklogExecutor.awaitsNetworkDecision(run) else { throw Self.needsNetworkUnavailable }
        let title = autonomyBacklogExecutor.title(of: run)
        return ((DirectProjectActionTarget(project: project.id.uuidString, value: id.uuidString).target,
                 L10n.text("Запустить задачу со стандартной ролью?", "Start the task with the standard role?"),
                 L10n.text("Агент начнёт задачу заново с правами роли проекта, в том числе с её доступом к сети. Это относится только к этому запуску.",
                           "The agent starts the task again with the rights of the project's role, including its network access. This applies only to this run."),
                 [L10n.text("Проект: \(project.name)", "Project: \(project.name)"), L10n.text("Задача: \(title)", "Task: \(title)")]), project, id)
    }
    private func launchDirectNeedsNetworkRun(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let (_, project, id) = try needsNetworkRun(target)
        do { try await autonomyBacklogExecutor.launchNeedsNetworkWithStandardRole(id) } catch {
            throw Self.directError(409, "not_launched", error.localizedDescription)
        }
        return DirectExecuteActionResponse(ok: true, projectId: project.id.uuidString)
    }

    // MARK: set_assistant_mode

    /// The target with one text for one meaning: `earlyLive` stays only where it says something.
    private static func assistantMode(_ target: String) -> (request: DirectAssistantModeTarget, mode: AssistantMode)? {
        guard let request = DirectAssistantModeTarget(target), let mode = AssistantMode(rawValue: request.mode) else { return nil }
        return (.init(mode: mode.rawValue, earlyLive: mode == .live && request.earlyLive == true ? true : nil), mode)
    }
    private static func title(_ mode: AssistantMode) -> String {
        switch mode {
        case .off: L10n.text("Выключен", "Off")
        case .shadow: L10n.text("Наблюдение", "Shadow")
        case .live: L10n.text("Действует сам", "Live")
        }
    }
    /// Checked against the mode and the evals as they are now, both before the confirmation and before the change.
    private func raisedAssistantMode(_ target: String) async throws(DirectActionError) -> (summary: ActionSummary, mode: AssistantMode, isEarly: Bool) {
        guard let (request, mode) = Self.assistantMode(target) else { throw Self.invalidProjectTarget }
        let status = await assistantStatus(), isEarly = request.earlyLive == true
        guard Self.raisesAssistant(state.resolvedAssistantMode, to: mode) else {
            throw Self.directError(409, "already_set", L10n.text("Ассистент уже в этом или более высоком режиме.", "The assistant already has this mode or a higher one."))
        }
        let evaluated = status.shadowEvaluatedCount, recommended = AssistantStatus.recommendedShadowFeedback
        var details = [L10n.text("Режим сейчас: \(Self.title(status.mode))", "Mode now: \(Self.title(status.mode))")]
        let effect: String
        if mode == .live {
            guard evaluated >= recommended || isEarly && status.canEnableEarlyLive else {
                throw Self.directError(409, "assistant_live_not_ready",
                                       L10n.text("Рано включать: оценено решений \(evaluated) из \(recommended). Раньше можно только после успешной проверки ассистента.",
                                                 "Not ready yet: \(evaluated) of \(recommended) decisions are judged. An earlier start needs passed evals of the assistant."))
            }
            effect = L10n.text("Ассистент будет сам принимать обратимые решения и запускать исправления в разрешённых проектах.",
                               "The assistant will make reversible decisions and start fixes by itself in the allowed projects.")
            details.append(L10n.text("Оценено решений: \(evaluated) из \(recommended)", "Judged decisions: \(evaluated) of \(recommended)"))
            if isEarly {
                let limits = AssistantBudget.limits(mode: .live, rampRaised: state.isAssistantRampRaised)
                details.append(L10n.text("Ранний запуск. Лимиты в день: решений \(limits.reversibleDecisionsPerDay), исправлений \(limits.nonUrgentFixesPerDay)",
                                         "Early start. Limits per day: \(limits.reversibleDecisionsPerDay) decisions, \(limits.nonUrgentFixesPerDay) fixes"))
            }
        } else {
            effect = L10n.text("Ассистент будет изучать события и записывать, что он бы сделал. Менять он ничего не будет.",
                               "The assistant will study events and record what it would do. It will change nothing.")
        }
        return ((request.target, L10n.text("Включить ассистенту режим «\(Self.title(mode))»?", "Set the assistant to “\(Self.title(mode))”?"), effect, details), mode, isEarly)
    }
    private func raiseDirectAssistantMode(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let change = try await raisedAssistantMode(target)
        await setAssistantMode(change.mode, reason: change.isEarly ? "direct_early_live" : "direct")
        return DirectExecuteActionResponse(ok: true)
    }

    // MARK: set_offline_backlog_worker

    private func onlineBacklogWorker(_ target: String) throws(DirectActionError) -> (summary: ActionSummary, project: Project) {
        let (project, request) = try projectActionTarget(target)
        guard request.value == "false", request.path == nil, request.writable == nil else { throw Self.invalidProjectTarget }
        guard project.usesOfflineBacklogWorker else {
            throw Self.directError(409, "already_set", L10n.text("Задачи бэклога в проекте уже идут со стандартной ролью.", "Backlog tasks of the project already run with the standard role."))
        }
        return ((DirectProjectActionTarget(project: project.id.uuidString, value: "false").target,
                 L10n.text("Вернуть задачам бэклога доступ к сети?", "Give backlog tasks network access again?"),
                 L10n.text("Задачи бэклога снова получат стандартную роль с доступом к сети.", "Backlog tasks get the standard role with network access again."),
                 [L10n.text("Проект: \(project.name)", "Project: \(project.name)")]), project)
    }
    private func restoreDirectBacklogNetwork(_ target: String) throws(DirectActionError) -> DirectExecuteActionResponse {
        let project = try onlineBacklogWorker(target).project
        setOfflineBacklogWorker(projectID: project.id, enabled: false)
        return DirectExecuteActionResponse(ok: true, projectId: project.id.uuidString)
    }

    // MARK: assistant_redo_decision

    private static func assistantRedo(_ target: String) -> (request: DirectAssistantRedoTarget, id: UUID)? {
        guard var request = DirectAssistantRedoTarget(target), let id = UUID(uuidString: request.decisionID) else { return nil }
        request.decisionID = id.uuidString
        return (request, id)
    }
    private static func redoError(_ error: any Error) -> DirectActionError {
        guard let failure = error as? AssistantBriefingFailure else { return directError(409, "redo_unavailable", error.localizedDescription) }
        let (status, code) = switch failure {
        case .notFound: (404, "decision_not_found")
        case .digestMismatch: (409, "stale_digest")
        case .feedbackRequired: (400, "feedback_required")
        case .alreadyRedone: (409, "already_redone")
        case .settling: (409, "decision_settling")
        case .storage: (409, "not_saved")
        case .notRedoable, .poolUnavailable, .planUnavailable, .confirmation: (409, "redo_unavailable")
        }
        return directError(status, code, failure.localizedDescription)
    }
    private func publishedRedo(_ target: String) throws(DirectActionError) -> (request: DirectAssistantRedoTarget, id: UUID) {
        guard let redo = Self.assistantRedo(target), redo.request.feedback.count <= AssistantDecisionRecord.textLimit else { throw Self.invalidProjectTarget }
        return redo
    }
    private func publishedRedoSummary(_ target: String) async throws(DirectActionError) -> ActionSummary {
        let (request, id) = try publishedRedo(target)
        do {
            let (decision, commit, project) = try await validatePublishedRedo(decisionID: id, feedback: request.feedback, expectedDigest: request.expectedDigest)
            return (request.target, L10n.text("Отменить «\(decision.title)»?", "Take back “\(decision.title)”?"),
                    L10n.text("Mac сделает новый коммит, который отменяет этот, и выпустит его через пул релизов. История в main останется, force-push не будет.",
                              "The Mac makes a new commit that reverts this one and releases it through the release pool. The history of main stays, without a force-push."),
                    [L10n.text("Проект: \(project.name)", "Project: \(project.name)"), L10n.text("Коммит: \(commit)", "Commit: \(commit)"),
                     L10n.text("Твой комментарий: \(request.feedback)", "Your feedback: \(request.feedback)")])
        } catch { throw Self.redoError(error) }
    }
    private func redoDirectPublishedDecision(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let (request, id) = try publishedRedo(target)
        do {
            let outcome = try await executeConfirmedPublishedRedo(decisionID: id, feedback: request.feedback, expectedDigest: request.expectedDigest)
            return DirectExecuteActionResponse(ok: true, message: outcome.state.rawValue)
        } catch { throw Self.redoError(error) }
    }

    // MARK: relocate_project

    /// Another project, also a deleted one, that already has the folder (`SavedState.relocateProject`).
    private func projectToMergeInto(_ id: UUID, path: String) -> Project? {
        state.projects.first { $0.id != id && ProtectedFolderPolicy.canonicalPath($0.path) == path }
    }
    private func relocation(_ target: String) throws(DirectActionError) -> (project: Project, path: String) {
        let (project, request) = try projectActionTarget(target), path = try projectFolder(request)
        guard path != ProtectedFolderPolicy.canonicalPath(project.path) else {
            throw Self.directError(409, "already_set", L10n.text("Проект уже в этой папке.", "The project already uses this folder."))
        }
        if let blocker = projectRelocationBlocker(project.id) { throw Self.directError(409, "project_busy", blocker) }
        return (project, path)
    }
    private func relocateProjectSummary(_ target: String) throws(DirectActionError) -> ActionSummary {
        let (project, path) = try relocation(target), other = projectToMergeInto(project.id, path: path)
        let effect = other.map {
            L10n.text("В этой папке уже есть проект «\($0.name)»: чаты перейдут в него и получат его права, а запись «\(project.name)» пропадёт.",
                      "The project “\($0.name)” already uses this folder: the chats move to it and get its rights, and “\(project.name)” goes away.")
        } ?? L10n.text("Чаты проекта продолжат работу в новой папке и получат доступ к её файлам.", "The project's chats go on in the new folder and get access to its files.")
        return (DirectProjectActionTarget(project: project.id.uuidString, path: path).target,
                L10n.text("Сменить папку проекта «\(project.name)»?", "Change the folder of the project “\(project.name)”?"), effect,
                [L10n.text("Сейчас: \(project.path)", "Now: \(project.path)"), L10n.text("Новая папка: \(path)", "New folder: \(path)"),
                 L10n.text("Файлы на Mac не переносятся.", "Files on the Mac are not moved.")])
    }
    private func relocateDirectProject(_ target: String) async throws(DirectActionError) -> DirectExecuteActionResponse {
        let (project, path) = try relocation(target), other = projectToMergeInto(project.id, path: path)?.id, earlier = error
        await relocateProject(project.id, to: path)
        let current = self.project(project.id), problem = newError(since: earlier)
        guard current.map({ ProtectedFolderPolicy.canonicalPath($0.path) == path }) ?? (other != nil) else {
            throw Self.directError(409, "project_not_relocated", problem ?? L10n.text("Папка проекта не изменилась. Проверь проект на Mac.", "The project folder did not change. Check the project on the Mac."))
        }
        // The folder changed, but some chats or browser profiles may have stayed behind.
        return DirectExecuteActionResponse(ok: true, projectId: (current?.id ?? other)?.uuidString, message: problem)
    }

    /// The reason an operation left in `error`, unless it was there before.
    private func newError(since earlier: String?) -> String? { error == earlier ? nil : error }
}
