import Foundation
import AppCore
import AppTranscript
import AgentContract

/// How much one snapshot carries. The cloud schema fixes the `supabase` limits; `direct` goes to the user's own browser over Tailscale.
enum RemoteSnapshotProfile: Sendable {
    case supabase, direct

    /// Chats with `fullPreviewMessages` latest messages, and the ones listed after them with `additionalMessages`.
    var fullPreviewChatLimit: Int { self == .direct ? 40 : RemoteSnapshot.fullPreviewChatLimit }
    var additionalLimit: Int { self == .direct ? 120 : WebChats.snapshotLimit }
    var fullPreviewMessages: Int { self == .direct ? 40 : 20 }
    var additionalMessages: Int { self == .direct ? 12 : WebChats.snapshotMessages }

    private static let directSlot = "direct\n"
    /// The key of a chat in the snapshot caches. Each profile has its own entries, so one does not evict the other's.
    func cacheSlot(_ chat: String) -> String { self == .direct ? Self.directSlot + chat : chat }
    func ownsCacheSlot(_ slot: String) -> Bool { slot.hasPrefix(Self.directSlot) == (self == .direct) }
}

struct RemoteChatCacheKey: Equatable {
    struct MessageInput: Equatable {
        var id: String
        var kind: String
        var text: String
        var origin: MessageOrigin?
        var at: String?
        var duration: Int?
    }
    var profile: RemoteSnapshotProfile
    var chat: Chat
    var isWebVisible: Bool
    var shownMessages: Int
    var messages: [MessageInput]
    var running: Bool
    var turnID: String?
    var approvals: [RemoteApproval]
    var activityStatus: String?
    var runningSince: Date?
    var lastActivityAt: Date?
    var stalledSince: Date?
    var turnProgress: TurnProgressState?
    var plan: RemoteChatPlan?
    var crossReviewTitles: [String: String]
    var agent: String?
    var settings: RemoteChatSettings?
    var handoffs: [RemoteHandoffProposal]
    var handoffPlan: RemoteHandoffPlan?
    var subagents: [RemoteSubagent]?
    var backgroundTasks: [RemoteBackgroundTask]?
    var interactions: [RemoteInteraction]?
    var queue: [RemoteQueuedMessage]?
    var queueCount: Int?
    var queuePaused: Bool?
    var queueWaitReasonCode: String?
    var queueWaitingSince: Date?
    var worktreeMissing: Bool
    var worktreeMissingText: String?
    var canQueue: Bool
    var canInterrupt: Bool
    var state: RemoteChatState
    var canArchive: Bool?
    var archiveBlockReason: String?
    var canDelete: Bool?
    var limitContinueAt: String?
    var restartWaiting: Bool?
    var restartInterruptedAt: String?
    var handoffParent: RemoteHandoffLink?
    var handoffChildren: [RemoteHandoffLink]?
    var handoffProposalID: String?
    var context: RemoteChatContext?
    var compactions: [RemoteCompactionMarker]?
    var totalMessages: Int?
    var turnSummaries: [RemoteTurnSummary]?
    var canStopCrossReview: Bool
    var coldSession: RemoteColdSession?
    var canRetryStuckTurn: Bool?
    var stopped: Bool?
    var limitResume: RemoteLimitResume?
    var codingWorkers: [RemoteCodingWorker]?
}

struct RemoteRoleRefusalsKey: Equatable {
    let project: Project
    let sharedRoots: [AgentPermissionProfile.Root]
    let catalog: AgentRoleCatalog
    let tags: [String]
    let supports: [AgentPermissionSupport]
}

@MainActor extension WorkspaceModel {
    func remoteSnapshot(projects: Set<String>, profile limits: RemoteSnapshotProfile = .supabase, useCache: Bool = true) async -> RemoteSnapshot {
        await refreshSettingsProposalsAsync()
        await refreshHandoffProposalsAsync()
        let (assistantBriefing, assistantStatus) = await remoteAssistant(projects)
        let selected = (state.visibleProjects + state.hiddenProjects).filter { projects.contains($0.id.uuidString) }
        let selectedByID = Dictionary(uniqueKeysWithValues: selected.map { ($0.id, $0) })
        let selectedIDs = Set(selectedByID.keys)
        var chats: [RemoteChat] = []
        var projectApprovals: [String: [RemoteApproval]] = [:]
        let enabled = activeChats.filter { selectedIDs.contains($0.projectID) }
        for chat in enabled {
            let requests = remoteSettingsProposals.approvals(chat: chat.id, sharedProjects: projects)
            if !requests.isEmpty { projectApprovals[chat.id] = requests }
        }
        let pendingByChat = Dictionary(grouping: pending, by: \.threadID)
        let queuedByChat = Dictionary(grouping: queuedMessages, by: \.threadID)
        let claimed = claimedQueueIDs
        let roles = remoteRoles()
        let allowedAddOnsByProject = Dictionary(uniqueKeysWithValues: selected.map { ($0.id, remoteAllowedAddOns(project: $0)) })
        let handoffsByChat = handoffProposalsByChat
        let awaitingApproval = Set(pendingByChat.keys).union(projectApprovals.keys).union(handoffsByChat.keys)
        let phoneChats = enabled.sorted(by: {
            if awaitingApproval.contains($0.id) != awaitingApproval.contains($1.id) { return awaitingApproval.contains($0.id) }
            return $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated
        }).prefix(limits.fullPreviewChatLimit)
        // Beyond the full-preview chats, publish the remaining active chats (macOS and web) up to the profile's
        // cap (60 chats in the cloud) with only their latest few messages so the payload stays compact.
        let phoneIDs = Set(phoneChats.map(\.id))
        // The web page must list every chat the Mac's page lists as waiting.
        let waitingIDs = Set(attentionChats.map(\.chat.id)), stateContext = chatStateContext()
        let additionalChats = enabled.filter { !phoneIDs.contains($0.id) }.sorted(by: {
            let lhsWaits = waitingIDs.contains($0.id), rhsWaits = waitingIDs.contains($1.id)
            if lhsWaits != rhsWaits { return lhsWaits }
            if $0.isCoordinator != $1.isCoordinator { return $0.isCoordinator }
            if $0.isPinned != $1.isPinned { return $0.isPinned }
            let lhsBusy = isChatWorking($0.id), rhsBusy = isChatWorking($1.id)
            if lhsBusy != rhsBusy { return lhsBusy }
            // Restoring an old chat to the web counts as activity.
            let lhsActive = max($0.updated, $0.webSince ?? .distantPast), rhsActive = max($1.updated, $1.webSince ?? .distantPast)
            return lhsActive == rhsActive ? $0.id < $1.id : lhsActive > rhsActive
        })
        let audits = remoteWakeupAudits(projects)
        let listedChats = Array(phoneChats) + additionalChats.prefix(limits.additionalLimit - audits.count) + audits
        let snapshotNow = Date()
        let handoffChildren = Dictionary(grouping: activeChats.filter { !$0.isScheduledRecord && $0.handoffParentChatID != nil && projects.contains($0.projectID.uuidString) },
                                         by: { $0.handoffParentChatID ?? "" })
        chats.reserveCapacity(listedChats.count)
        var activeSnapshotIDs = Set<String>(minimumCapacity: listedChats.count)
        for chat in listedChats {
            let slot = limits.cacheSlot(chat.id)
            activeSnapshotIDs.insert(slot)
            let messages: [TranscriptItem]
            let plan: RemoteChatPlan?
            let compactions: [RemoteCompactionMarker]
            let totalMessages: Int, turnSummaries: [RemoteTurnSummary]
            let shown = phoneIDs.contains(chat.id) ? limits.fullPreviewMessages : limits.additionalMessages
            if chat.id == chatID {
                messages = items
                compactions = RemoteCompactionMarker.extract(from: items)
                plan = AgentPlan.latest(in: items).flatMap { RemoteChatPlan(plan: $0.plan, turnID: $0.turnID) }
                totalMessages = items.count(where: RemoteTurnHistory.isMessage)
                turnSummaries = RemoteTurnHistory.summaries(in: items, lastMessages: shown)
            } else {
                // Publication runs on every model change; decode stored transcripts only when they changed.
                let revision = await store.transcriptRevision(conversationID: chat.id)
                if let cached = remoteHistoryCache[slot], cached.revision == revision, cached.session == chat.nativeSession, cached.limit == shown {
                    messages = cached.messages
                    plan = cached.plan
                    compactions = cached.compactions
                    totalMessages = cached.totalMessages
                    turnSummaries = cached.turnSummaries
                } else {
                    var stored = try? await store.recentMessagesAndPlan(conversationID: chat.id, limit: shown)
                    if var result = stored, result.messages.contains(where: { $0.kind == "assistant" && $0.timing == nil }) {
                        let timings = (try? await store.loadTimings(threadID: chat.id)) ?? [:]
                        if !timings.isEmpty {
                            result.messages = result.messages.map { item in
                                guard item.kind == "assistant", item.timing == nil, let timing = timings[item.id] else { return item }
                                var updated = item; updated.timing = timing; return updated
                            }
                            stored = result
                        }
                    }
                    messages = stored?.messages ?? []
                    plan = stored?.plan.flatMap { RemoteChatPlan(plan: $0.plan, turnID: $0.turnID) }
                    compactions = stored?.compactions ?? []
                    totalMessages = stored?.totalMessages ?? 0
                    turnSummaries = stored?.turnSummaries ?? []
                    remoteHistoryCache[slot] = (revision, chat.nativeSession, shown, messages, plan, compactions, totalMessages, turnSummaries)
                }
            }
            let chatPending = pendingByChat[chat.id] ?? []
            let approvals = chatPending.compactMap { action -> RemoteApproval? in
                guard case .approval(let canAllow) = action.interaction.kind else { return nil }
                var approval = RemoteApproval(id: action.id, fullDetails: action.interaction.details, canAllow: canAllow,
                                              canAllowTurn: action.interaction.canAllowTurn, canAllowChat: action.interaction.canAllowChat)
                approval.reason = action.interaction.reason.flatMap { $0.isEmpty ? nil : String($0.prefix(RemoteApproval.reasonLimit)) }
                approval.explanation = permissionExplanation(for: action, language: .russian)
                approval.explanationEn = permissionExplanation(for: action, language: .english)
                return approval
            }
            let allApprovals = (projectApprovals[chat.id] ?? []) + approvals
            let visibleMessages = Array(messages.filter(RemoteTurnHistory.isMessage).suffix(shown))
            let running = isChatWorking(chat.id)
            let run = runs[chat.id]
            let isWebVisible = chat.isWebVisible
            let (activityStatus, runningSince) = runActivity(threadID: chat.id)
            let lastActivityAt: Date? = running ? (turnStallClock.turns[chat.id]?.lastEventAt ?? runningSince) : nil
            let stalledSince: Date? = running ? activity.turnStalls[chat.id]?.since : nil
            let resolvedTimestamps = RemoteMessage.resolveTimestamps(
                for: visibleMessages,
                running: running,
                runningTurnID: run?.turnID,
                runningSince: runningSince,
                formatDate: Self.remoteTimestampFormatter.string(from:)
            )
            let messageInputs: [RemoteChatCacheKey.MessageInput] = zip(visibleMessages, resolvedTimestamps).map { item, resolved in
                RemoteChatCacheKey.MessageInput(id: item.id, kind: item.kind, text: item.text, origin: item.origin, at: resolved.at, duration: resolved.duration)
            }
            let turnProgress: TurnProgressState?
            if let run, run.running {
                if let progress = activity.turnProgress[chat.id], progress.turnID == run.turnID, progress.hasVisibleContent {
                    turnProgress = progress
                } else {
                    turnProgress = nil
                }
            } else {
                turnProgress = nil
            }
            let crossReviewTitles = Self.crossReviewTitles(for: chat.crossReview, resolve: crossReviewModelTitle)
            let agent = profile(chat.nativeSession?.connection)?.remoteAgent
            let chatQueued = queuedByChat[chat.id] ?? []
            let settings: RemoteChatSettings?
            if !chat.isScheduledRecord, let project = selectedByID[chat.projectID], traits(chat.nativeSession?.connection).contains(.remoteChatSettings) {
                settings = remoteSettings(chat, project: project, hasPending: !chatPending.isEmpty, hasQueued: !chatQueued.isEmpty,
                                          roles: roles)
            } else {
                settings = nil
            }
            let chatHandoffs: [RemoteHandoffProposal] = (handoffsByChat[chat.id] ?? []).prefix(RemoteHandoffProposal.chatLimit).map { proposal in
                let countdown = handoffPlanCountdown(forProposalID: proposal.id), previousStep = previousHandoffStepReport(for: proposal)
                let resolvedStep: ResolvedHandoffStepConfig? = {
                    guard let planID = proposal.planID, let stepID = proposal.stepID,
                          let plan = handoffPlan(id: planID),
                          let step = plan.step(id: stepID) else { return nil }
                    return resolvedHandoffStepConfig(for: step, control: handoffPlanControl(for: planID))
                }()
                let selection = resolvedHandoffProposalSelection(for: proposal)
                let suggested = selection.isSuggested ? selection : nil
                let proposalDefaultAgent = profile(selection.agent)?.remoteAgent ?? profile(defaultHandoffAgent(for: proposal.targetProjectID))?.remoteAgent
                let proposalSupportsVerify = projectSupportsVerifyBuild(proposal.targetProjectID)
                return RemoteHandoffProposal(
                    id: proposal.id,
                    targetProjectID: proposal.targetProjectID.uuidString,
                    targetProjectName: proposal.targetProjectName,
                    title: proposal.title,
                    prompt: proposal.prompt,
                    useWorktree: proposal.wantsWorktree ? true : nil,
                    createdAt: Self.remoteTimestampFormatter.string(from: proposal.createdAt),
                    defaultAgent: proposalDefaultAgent,
                    defaultModel: suggested?.model,
                    defaultEffort: suggested?.effort,
                    defaultRoleAddOns: resolvedStep?.roleAddOns,
                    defaultSkipVerifyBuild: (proposalSupportsVerify && resolvedStep?.skipVerifyBuild == true) ? true : nil,
                    supportsVerifyBuild: proposalSupportsVerify ? true : nil,
                    launching: launchingHandoffProposalIDs.contains(proposal.id) ? true : nil,
                    planID: proposal.planID?.lowercased(),
                    stepID: proposal.stepID?.lowercased(),
                    stepPosition: proposal.stepPosition,
                    totalSteps: proposal.totalSteps,
                    countdownSeconds: countdown?.remainingSeconds,
                    countdownFireAt: countdown.map { Self.remoteTimestampFormatter.string(from: $0.fireAt) },
                    selectionIssue: selection.issue?.code,
                    hasSuggestedSelection: suggested == nil ? nil : true,
                    hidden: isHandoffProposalHidden(proposal.id) ? true : nil,
                    sourceChatID: chat.id,
                    sourceChatTitle: chat.title,
                    previousStepSummary: previousStep.summary,
                    previousStepNotes: previousStep.notes
                )
            }
            let handoffPlan = remoteHandoffPlan(for: chat, projects: projects)
            let compactSubagents = RemoteSubagent.compact(
                activity.subagents[chat.id] ?? [],
                stalled: activity.stalledSubagents[chat.id] ?? [],
                now: snapshotNow,
                formatDate: Self.remoteTimestampFormatter.string(from:)
            )
            let remoteSubagents = compactSubagents.isEmpty ? nil : compactSubagents
            let compactTasks = RemoteBackgroundTask.compact(
                activity.backgroundTasks[chat.id] ?? [],
                stalled: activity.stalledBackgroundTasks[chat.id] ?? [],
                now: snapshotNow,
                formatDate: Self.remoteTimestampFormatter.string(from:)
            )
            let remoteBackgroundTasks = compactTasks.isEmpty ? nil : compactTasks
            let state = remoteState(chat, stateContext)
            let waitReason = queueWaitReason(for: chat.id), worktreeMissing = waitReason == .worktreeMissing
            let work = remoteWorkState(chat, worktreeMissing: worktreeMissing, pending: chatPending, queued: chatQueued, claimed: claimed, run: run ?? ChatRunState())
            let canArchive = canRemoteArchiveChat(chat, worktreeMissing: worktreeMissing)
            let context = activity.usage[chat.id].flatMap { usage -> RemoteChatContext? in
                let nudge = highContextNudgeTokens(for: chat)
                return RemoteChatContext(usage: usage, canCompact: canCompactChat(chat.id), nudgeNewChat: nudge != nil, nudgeTokensText: nudge,
                                         formatDate: Self.remoteTimestampFormatter.string(from:))
            }
            let cacheKey = RemoteChatCacheKey(
                profile: limits,
                chat: chat,
                isWebVisible: isWebVisible,
                shownMessages: shown,
                messages: messageInputs,
                running: running,
                turnID: run?.turnID,
                approvals: allApprovals,
                activityStatus: activityStatus,
                runningSince: runningSince,
                lastActivityAt: lastActivityAt,
                stalledSince: stalledSince,
                turnProgress: turnProgress,
                plan: plan,
                crossReviewTitles: crossReviewTitles,
                agent: agent,
                settings: settings,
                handoffs: chatHandoffs,
                handoffPlan: handoffPlan,
                subagents: remoteSubagents,
                backgroundTasks: remoteBackgroundTasks,
                interactions: work.interactions,
                queue: work.queue,
                queueCount: work.queueCount,
                queuePaused: work.queuePaused,
                queueWaitReasonCode: waitReason?.rawValue,
                queueWaitingSince: waitReason == nil ? nil : queueWaitStates[chat.id]?.since,
                worktreeMissing: worktreeMissing,
                worktreeMissingText: worktreeMissing ? worktreeMissingClearedText[chat.id].map(Self.remoteUnsentText) : nil,
                canQueue: work.canQueue,
                canInterrupt: work.canInterrupt,
                state: state,
                canArchive: canArchive,
                archiveBlockReason: canArchive == false ? archiveBlockReason(chat.id) : nil,
                canDelete: chat.isCoordinator || chat.isWakeupAudit ? nil : canRemoteDeleteChat(chat),
                limitContinueAt: chat.limitResume?.continueAt.map { Self.remoteTimestampFormatter.string(from: $0) },
                restartWaiting: stateContext.signals.restart.contains(chat.id) ? true : nil,
                restartInterruptedAt: remoteRestartInterruptedAt(chat, running: running),
                handoffParent: remoteChatID(chat.handoffParentChatID, shared: projects).flatMap(self.chat).map(Self.remoteHandoffLink),
                handoffChildren: handoffChildren[chat.id].map { $0.suffix(RemoteHandoffLink.chatLimit).map(Self.remoteHandoffLink) },
                handoffProposalID: handoffProposalIDByChat[chat.id],
                context: context,
                compactions: compactions.isEmpty ? nil : compactions,
                totalMessages: chat.isWakeupAudit || totalMessages == 0 ? nil : totalMessages, // `chat_history` refuses a wakeup log.
                turnSummaries: chat.isWakeupAudit || turnSummaries.isEmpty ? nil : turnSummaries,
                canStopCrossReview: crossReviews[chat.id] != nil,
                coldSession: remoteColdSession(chat),
                canRetryStuckTurn: canRetryStuckTurn(chat.id) ? true : nil,
                stopped: canContinueStoppedChat(chat.id) ? true : nil,
                limitResume: remoteLimitResume(chat, now: snapshotNow),
                codingWorkers: RemoteCodingWorker.compact(codingWorkersForDisplay(chatID: chat.id), formatDate: Self.remoteTimestampFormatter.string(from:))
            )
            if useCache, let cached = remoteChatCache[slot], cached.key == cacheKey {
                chats.append(cached.value)
                continue
            }
            var remote = RemoteChat(id: chat.id, project: chat.projectID.uuidString, title: chat.title,
                running: running, messages: messageInputs.map {
                    RemoteMessage(id: $0.id, role: $0.kind, fullText: $0.text, origin: $0.origin, at: $0.at, duration: $0.duration)
                }, approvals: allApprovals, turn: run?.turnID)
            if isWebVisible { remote.web = true }
            if chat.chatSearch == true { remote.chatSearch = true }
            if chat.isCoordinator { remote.coordinator = true }
            if chat.isLaunchedByCoordinator { remote.launchedByCoordinator = true }
            if chat.isWakeupAudit { remote.wakeupAudit = true }
            remote.pinned = chat.isPinned
            remote.keepActive = chat.isProtectedFromAutoArchive
            if chat.skipVerifyBuild == true { remote.skipVerifyBuild = true }
            if !chat.isCoordinator && !chat.isWakeupAudit && !chat.isScheduledRecord {
                remote.disableIdleTakeover = chat.disableIdleTakeover
            }
            remote.updated = Self.remoteTimestampFormatter.string(from: chat.updated)
            remote.sidebarOrder = chat.sidebarOrder
            if let unreadCompletionID = chat.unreadCompletionID {
                remote.unread = true
                remote.unreadCompletionID = unreadCompletionID
            }
            if running {
                // The host replaces this with the current tool call when it saw one.
                remote.activity = activityStatus.map { String($0.prefix(RemoteChat.activityLimit)) }
                remote.runningSince = runningSince.map { Self.remoteTimestampFormatter.string(from: $0) }
                remote.lastActivityAt = lastActivityAt.map { Self.remoteTimestampFormatter.string(from: $0) }
                remote.stalledSince = stalledSince.map { Self.remoteTimestampFormatter.string(from: $0) }
                if let turnProgress {
                    remote.progress = RemoteTurnProgress(state: turnProgress, formatDate: Self.remoteTimestampFormatter.string(from:))
                }
            }
            if let reviewState = chat.crossReview {
                remote.crossReview = RemoteCrossReview(
                    state: reviewState,
                    canStop: cacheKey.canStopCrossReview,
                    formatDate: Self.remoteTimestampFormatter.string(from:),
                    modelTitle: { crossReviewTitles[$0] ?? self.crossReviewModelTitle($0) }
                )
            }
            if chat.isScheduledRecord { remote.readOnly = true; remote.supportsPhotos = false }
            remote.plan = plan
            remote.agent = agent
            remote.settings = settings
            if !chatHandoffs.isEmpty { remote.handoffs = chatHandoffs }
            remote.handoffPlan = handoffPlan
            remote.subagents = remoteSubagents
            remote.backgroundTasks = remoteBackgroundTasks
            remote.interactions = work.interactions
            remote.queue = work.queue
            remote.queueCount = work.queueCount
            remote.queuePaused = work.queuePaused
            remote.queueWaitReasonCode = cacheKey.queueWaitReasonCode
            remote.queueWaitingSince = cacheKey.queueWaitingSince.map { Self.remoteTimestampFormatter.string(from: $0) }
            if worktreeMissing { remote.worktreeMissing = true }
            remote.worktreeMissingText = cacheKey.worktreeMissingText
            remote.canQueue = work.canQueue
            remote.canInterrupt = work.canInterrupt
            remote.state = state
            remote.canArchive = canArchive
            remote.archiveBlockReason = cacheKey.archiveBlockReason
            remote.canDelete = cacheKey.canDelete
            remote.limitContinueAt = cacheKey.limitContinueAt
            remote.restartWaiting = cacheKey.restartWaiting
            remote.restartInterruptedAt = cacheKey.restartInterruptedAt
            remote.handoffParentChatID = cacheKey.handoffParent?.id
            remote.handoffParentChatTitle = cacheKey.handoffParent?.title
            remote.handoffChildren = cacheKey.handoffChildren
            remote.handoffProposalID = cacheKey.handoffProposalID
            remote.context = cacheKey.context
            remote.compactions = cacheKey.compactions
            remote.totalMessages = cacheKey.totalMessages
            remote.turnSummaries = cacheKey.turnSummaries
            remote.canRetryStuckTurn = cacheKey.canRetryStuckTurn
            remote.stopped = cacheKey.stopped
            remote.limitResume = cacheKey.limitResume
            remote.codingWorkers = cacheKey.codingWorkers
            remote.coldSession = cacheKey.coldSession
            if useCache {
                remoteChatCache[slot] = (cacheKey, remote)
            }
            chats.append(remote)
        }
        if useCache {
            remoteChatCache = remoteChatCache.filter { !limits.ownsCacheSlot($0.key) || activeSnapshotIDs.contains($0.key) }
            // A deleted chat clears only its cloud entry.
            if limits == .direct { remoteHistoryCache = remoteHistoryCache.filter { !limits.ownsCacheSlot($0.key) || activeSnapshotIDs.contains($0.key) } }
        }
        // Existing chats' settings list the models of the agent whose chats the phone may configure.
        let settingsOptions = remoteSettingsAgent.map { agent in
            selectableModels(for: agent).map { remoteModelOption($0, agent: agent) }
        } ?? []
        // New-chat models of every ready agent: the default agent's first, then the others in registration order.
        let lists = agentIDs.map { id in (id, remoteReady(id) ? remoteNewChatModels(id) : []) }.filter { !$0.1.isEmpty }
        let ordered = lists.filter { $0.0 == state.defaultConnection } + lists.filter { $0.0 != state.defaultConnection }
        let newChatModels = ordered.flatMap(\.1)
        let readyAgents = lists.map(\.0), sharedRoots = sharedRoots
        // The phone's preselected model and effort for a project's new chat: the project default, else the app's.
        func defaultSelection(_ project: UUID) -> (model: String, effort: String?) {
            let leadEntry: (AgentConnectionID, [RemoteModelOption])? = {
                if let projectAgent = projectDefaultHandoffAgent(for: project),
                   let match = ordered.first(where: { $0.0 == projectAgent }) {
                    return match
                }
                return ordered.first
            }()
            guard let (lead, options) = leadEntry else { return (state.model, nil) }
            let configured = resolvedDefaultModel(lead, project: project)
            let model = options.contains(where: { $0.id == configured }) ? configured : options.first?.id ?? state.model
            guard let option = options.first(where: { $0.id == model }),
                  let efforts = option.efforts, !efforts.isEmpty else { return (model, nil) }
            let configuredEffort = resolvedDefaultEffort(lead, project: project)
            return (model, efforts.contains(configuredEffort) ? configuredEffort : option.defaultEffort)
        }
        var attentionByProject: [UUID: [RemoteAttentionItem]] = [:]
        for item in overviewAttention {
            guard let projectID = projectID(of: item),
                  projects.contains(projectID.uuidString) else { continue }
            var list = attentionByProject[projectID] ?? []
            guard list.count < RemoteAttentionItem.projectLimit else { continue }
            list.append(RemoteAttentionItem(
                id: item.id.uuidString.lowercased(),
                kind: item.kind.rawValue,
                jobName: item.jobName,
                text: item.text,
                detail: item.detail,
                threadID: item.threadID,
                canRestoreChat: item.threadID.flatMap(chat).flatMap { remoteCanRestore($0, in: projectID) },
                created: Self.remoteTimestampFormatter.string(from: item.created),
                lastSeen: Self.remoteTimestampFormatter.string(from: item.lastSeen),
                occurrences: item.occurrences
            ))
            attentionByProject[projectID] = list
        }
        let appVersion = AppVersion.current.remote
        let accountLimits = remoteAccountLimits()
        let waitingByProject = remoteWaiting(projects), eventsByProject = remoteAutonomyEvents(projects), autoReadyByProject = remoteAutoReadyItems(projects), runIndex = RoutineRunIndex(runs: jobLedger.runs, selectedJobID: nil)
        let activePlans = remoteActivePlans(projects: Set(selected.map(\.id.uuidString)), fallback: selected.first?.id)
        let recentDone = remoteRecentDone(projects: Set(selected.map(\.id.uuidString)), fallback: selected.first?.id, now: snapshotNow)
        // The web replaces only a coordinator chat it can see, so one in a project that is not shared holds the offer back.
        let coordinatorHome = coordinator.agent != nil && !shuttingDown && coordinator.chat.map { projects.contains($0.projectID.uuidString) } != false
            ? coordinator.home?.id : nil
        return RemoteSnapshot(projects: selected.enumerated().map { index, selectedProject in
            let selection = defaultSelection(selectedProject.id)
            var project = RemoteProject(id: selectedProject.id.uuidString, name: selectedProject.name, canCreateChat: canCreateRemoteChat)
            project.canSearchChats = canStartChatSearch ? true : nil
            project.appVersion = appVersion
            if index == 0 {
                project.remoteCapabilities = RemoteSnapshot.currentCapabilities.sorted()
                project.accountLimits = accountLimits; project.backupStatus = remoteBackupStatus()
                project.turnProgressAutoSummary = TurnProgress.isAutoSummaryEnabled
                project.accessPresetCatalog = AccessPresetCatalog.all.map { RemoteAccessPresetOption(id: $0.id, name: $0.title) }
                project.hostNotices = RemoteHostNotices(error: error, warning: warning)
                project.scheduler = remoteSchedulerState
                project.autonomy = remoteAutonomyState(sharedProjectIDs: projects)
                project.appSettings = remoteAppSettings(limits)
                project.assistantBriefing = assistantBriefing; project.assistantStatus = assistantStatus
                if let alert = hostHealthAlert, alert.eventID != dismissedHostHealthEventID {
                    project.hostHealthAlert = RemoteHostHealthAlert(alert, formatDate: Self.remoteTimestampFormatter.string(from:))
                }
            }
            project.models = settingsOptions
            project.newChatModels = newChatModels
            let projectRole = selectedProject.chatRole(roleCatalog)
            project.accessPresets = selectedProject.resolvedAccessPresets.map(\.id)
            let sshTargets = SSHTargetRule.remoteSummary(selectedProject.sshTargets ?? [])
            project.sshTargets = sshTargets.isEmpty ? nil : sshTargets
            project.narrowerProjectRoles = roleCatalog.interactive.filter { ProjectAccessChangePolicy.isStrictlyNarrowerRole(from: projectRole, to: $0) }.map(\.id)
            project.settings = RemoteChatSettings(options: RemoteChatOptions(model: selection.model, effort: selection.effort),
                projectAccess: RemoteAccessMode(rawValue: projectRole.legacyAccessMode.rawValue)!, canEdit: !newChatModels.isEmpty,
                projectRole: projectRole.id, roles: roles,
                addOns: Self.remoteAddOnOptions(allowedAddOnsByProject[selectedProject.id] ?? []), projectAddOns: Self.remoteAddOnIDs(Self.projectAddOns(selectedProject)))
            project.attention = attentionByProject[selectedProject.id]
            project.waiting = waitingByProject[selectedProject.id]
            project.autonomyEvents = eventsByProject[selectedProject.id]
            project.autoReadyItems = autoReadyByProject[selectedProject.id]
            project.activePlans = activePlans[selectedProject.id]
            project.recentDone = recentDone[selectedProject.id]
            let backlog = remoteBacklogCards(projectID: selectedProject.id)
            if !backlog.isEmpty { project.backlogCards = Array(backlog.prefix(RemoteBacklogCard.projectLimit)) }
            if backlog.count > RemoteBacklogCard.projectLimit { project.backlogCardsOmitted = backlog.count - RemoteBacklogCard.projectLimit }
            let backlogItems = remoteBacklogItems(projectID: selectedProject.id)
            if !backlogItems.isEmpty { project.backlogItems = Array(backlogItems.prefix(RemoteBacklogItem.projectLimit)) }
            if backlogItems.count > RemoteBacklogItem.projectLimit { project.backlogItemsOmitted = backlogItems.count - RemoteBacklogItem.projectLimit }
            project.backlogSummary = remoteBacklogSummary(projectID: selectedProject.id)
            if selectedProject.hasOverviewModule, !selectedProject.isHidden { project.overview = remoteOverview(selectedProject, runIndex) }
            project.routines = remoteRoutines(selectedProject.id, runIndex, shared: projects)
            if selectedProject.isHidden { project.hidden = true }
            project.autonomyMode = selectedProject.resolvedAutonomyMode.rawValue
            project.allowOfflineBacklogWorker = selectedProject.usesOfflineBacklogWorker
            project.deliveryBoundary = selectedProject.resolvedDeliveryBoundary.rawValue
            if selectedProject.id == coordinatorHome {
                project.canStartCoordinator = true
                project.coordinatorAgent = coordinator.agent.map(remoteCoordinatorAgentTag)
                project.coordinatorAgents = coordinator.agents.map(remoteCoordinatorAgentTag)
                project.canChangeCoordinatorAgent = coordinator.canChangeModel && coordinator.agentChangeRefusal == nil
            }
            if ChatDirectory.supportsVerifyBuild(projectPath: selectedProject.path) { project.supportsVerifyBuild = true }
            project.verificationTrain = remoteVerificationTrain(for: selectedProject)
            project.readyPool = remoteReadyPool(for: selectedProject, sharedProjectIDs: projects)
            project.roleRefusals = remoteRoleRefusals(selectedProject, agents: readyAgents, sharedRoots: sharedRoots)
            project.git = gitStatus.status(for: selectedProject.path).map(RemoteGitStatus.init)
            if projectFolderMissing(selectedProject) { project.folderMissing = true }
            project.chatCount = activeChatsByProject[selectedProject.id]?.count ?? 0
            project.projectSettings = RemoteProjectSettingsSummary(project: selectedProject, catalog: roleCatalog)
            return project
        }, chats: chats, remoteCapabilities: RemoteSnapshot.currentCapabilities)
    }
    private func remoteAppSettings(_ profile: RemoteSnapshotProfile) -> RemoteAppSettingsSummary {
        let routing = state.resolvedVisualTaskRouting, roots = sharedRoots, hub = state.backlogHub, direct = profile == .direct
        return RemoteAppSettingsSummary(
            codingWorker: .init(state.resolvedCodingWorker),
            visualTaskRouting: .init(enabled: routing.enabled, model: routing.model),
            semanticMemory: state.isSemanticMemoryEnabled,
            turnProgressAutoSummary: TurnProgress.isAutoSummaryEnabled,
            autonomySelfHealing: (state.autonomySelfHealingMode ?? .off).rawValue,
            sharedRootsCount: roots.count,
            sharedRoots: direct && !roots.isEmpty ? roots.map { .init(path: $0.path, writable: $0.writable) } : nil,
            backlogHubConfigured: hub != nil,
            backlogHubPath: direct ? hub?.hubPath : nil,
            backlogHubFile: hub?.backlogFile,
            backlogHubInbox: hub?.inboxFolder,
            autoArchive: .init(enabled: state.isAutoArchiveEnabled, timeoutMinutes: state.resolvedAutoArchiveTimeout.rawValue))
    }
    private func remoteAssistant(_ projects: Set<String>) async -> (RemoteAssistantBriefing, RemoteAssistantStatus) {
        let format = Self.remoteTimestampFormatter.string(from:)
        // Nil also brings the matters of no project.
        let shared = projects.isSuperset(of: state.remoteProjectIDs) ? nil : Set(projects.compactMap(UUID.init(uuidString:)))
        let briefing = RemoteAssistantBriefing(await assistantBriefing(projectIDs: shared), formatDate: format).keepingDates(of: latestRemoteBriefing)
        latestRemoteBriefing = briefing
        var status = await assistantStatus()
        status.enabledProjectIDs.removeAll { !projects.contains($0) }
        return (briefing, RemoteAssistantStatus(status, formatDate: format))
    }
    func remoteCoordinatorAgentTag(_ id: AgentConnectionID) -> String {
        profile(id)?.remoteAgent ?? AccountLimitsSnapshot.providerKind(id.agent)
    }
    var remoteWatchdogStatus: AutonomyWatchdogStatus {
        autonomyWatchdogStatus(bundled: AutonomyWatchdog.bundledSHA256(autonomyWatchdog.bundledScript))
    }
    func remoteAutonomyState(sharedProjectIDs: Set<String>) -> RemoteAutonomyState {
        let breaker = state.autonomyCircuitBreaker, watchdog = remoteWatchdogStatus
        let pauses = Dictionary(uniqueKeysWithValues: AppLanguage.allCases.compactMap { language in
            coordinatorAutonomyPause(language: language).map { (language.rawValue, $0) }
        })
        let status = switch watchdog {
        case .notInstalled: "not_installed"
        case .current: "current"
        case .changed: "changed"
        }
        return RemoteAutonomyState(
            enabled: state.isCoordinatorAutonomyEnabled, pauseReason: pauses[L10n.language.rawValue], pauseReasons: pauses.isEmpty ? nil : pauses,
            breakerOpen: breaker?.isOpen == true, breakerCorrupt: breaker?.isCorrupt == true ? true : nil,
            watchdogStatus: status, watchdogCanInstall: watchdog != .current && AutonomyWatchdog.bundledSHA256(autonomyWatchdog.bundledScript) != nil,
            watchdogError: RemoteHostNotices.clip(autonomyWatchdogError), triageChats: remoteAutonomyHandoffChats(shared: sharedProjectIDs))
    }
    private func remoteLimitResume(_ chat: Chat, now: Date) -> RemoteLimitResume? {
        guard let resume = chat.limitResume, !chat.isArchived, !isBusy(threadID: chat.id) else { return nil }
        let format = Self.remoteTimestampFormatter.string(from:), reset = limitResumeReset(chat, now: now)
        return RemoteLimitResume(resetsAt: reset.map(format), continueAt: resume.continueAt.map(format), canArm: !resume.isArmed && reset != nil)
    }
    /// Steps and result of one coding worker of `chat`, for the web client that opens it.
    func remoteCodingWorkerDetail(chat: String, id: String) -> RemoteWorkDetail {
        guard let worker = codingWorkersForDisplay(chatID: chat).first(where: { $0.id == id }) else { return RemoteWorkDetail(notFound: true) }
        return .forCodingWorker(worker, timeline: activity.codingWorkerTimelines[chat]?[id])
    }
    /// Roles each agent refuses in this project, so the web can say so before the user sends; nil when there are none.
    func remoteRoleRefusals(_ project: Project, agents: [AgentConnectionID], sharedRoots: [AgentPermissionProfile.Root]) -> [String: [String: [String]]]? {
        let supports = agents.compactMap { id -> (tag: String, support: AgentPermissionSupport)? in
            guard let tag = profile(id)?.remoteAgent, let support = agentState(id).descriptor?.permissions, !support.requires.isEmpty else { return nil }
            return (tag, support)
        }
        guard !supports.isEmpty else { return nil }
        // Every snapshot asks for every project; the role profiles are costly and their inputs rarely change.
        let key = RemoteRoleRefusalsKey(project: project, sharedRoots: sharedRoots, catalog: roleCatalog, tags: supports.map(\.tag), supports: supports.map(\.support))
        if let cached = remoteRoleRefusalsCache[project.id], cached.key == key { return cached.value }
        var refusals: [String: [String: [String]]] = [:]
        for role in roleCatalog.interactive {
            let permissions = role.profile(for: project, addOns: Self.projectAddOns(project), sharedRoots: sharedRoots, catalog: roleCatalog)
            for (tag, support) in supports {
                let unmet = support.unmet(permissions).map(\.rawValue)
                if !unmet.isEmpty { refusals[tag, default: [:]][role.id] = unmet }
            }
        }
        let result = refusals.isEmpty ? nil : refusals
        remoteRoleRefusalsCache[project.id] = (key, result)
        return result
    }
    /// The release pool on the project this app is built from, while it has something to show.
    func remoteReadyPool(for project: Project, sharedProjectIDs: Set<String>) -> RemoteReadyPoolSummary? {
        guard project.id == autonomyBacklogExecutor.hostProject else { return nil }
        let status = batchPoolStatus
        guard status.isVisible else { return nil }
        // A chat of a project that is not shared keeps its title on the Mac.
        let title = status.blockingChatTitle.flatMap { title in
            state.chats.contains { $0.title == title && sharedProjectIDs.contains($0.projectID.uuidString) } ? title : nil
        }
        return RemoteReadyPoolSummary(phaseCode: status.phaseCode, errorCode: status.errorCode, readyCount: status.readyCount, poolDigest: status.poolDigest,
                                      blockingChatTitle: title, canFlush: status.canFlush, failureID: status.failureID,
                                      unpublishedCount: status.unpublishedCount, unpublishedConfirmDigest: status.unpublishedConfirmDigest)
    }
    /// The active train, else a broken base branch, else a rollback or escalation of the last 30 minutes.
    func remoteVerificationTrain(for project: Project) -> RemoteVerificationTrain? {
        guard let status = verificationObserver.snapshots[project.path]?.status else { return nil }
        let baseBroken = status.base_health?.status == "base_broken"
        func timestamp(_ seconds: Double?) -> String? {
            seconds.flatMap { $0.isFinite ? Self.remoteTimestampFormatter.string(from: Date(timeIntervalSince1970: $0)) : nil }
        }
        func count(_ ids: [String]?) -> Int? { ids.flatMap { $0.isEmpty ? nil : $0.count } }
        func remote(_ train: VerificationStatus.TrainRun) -> RemoteVerificationTrain {
            RemoteVerificationTrain(id: train.id, state: train.state, taskCount: train.task_ids.count, survivorCount: count(train.survivor_task_ids),
                                    culpritCount: count(train.culprit_task_ids), conflictCount: count(train.conflict_task_ids),
                                    baseBroken: baseBroken || train.state == "base_broken" ? true : nil, detail: train.detail,
                                    updatedAt: timestamp(train.updated_at ?? train.created_at),
                                    canCancelOrphanTrain: verificationObserver.canCancelOrphanTrain(train.id, in: project) ? true : nil)
        }
        if let train = status.active_train { return remote(train) }
        if baseBroken {
            return RemoteVerificationTrain(id: "base-broken", state: "base_broken", taskCount: 0, baseBroken: true, detail: status.base_health?.detail,
                                           updatedAt: timestamp(status.base_health?.checked_at))
        }
        guard let latest = status.train_runs?.max(by: { ($0.created_at ?? 0) < ($1.created_at ?? 0) }), ["reverted", "escalated"].contains(latest.state),
              let updated = latest.updated_at ?? latest.created_at, Date().timeIntervalSince1970 - updated < 30 * 60 else { return nil }
        return remote(latest)
    }
    /// Account usage limits of every installed provider, matching `AccountLimitsView`.
    func remoteAccountLimits() -> RemoteAccountLimits {
        let providers = selectableAgentIDs.map { id -> RemoteAccountLimitProvider in
            let agent = agentState(id)
            let providerID = profile(id)?.remoteAgent ?? AccountLimitsSnapshot.providerKind(id.agent)
            let productName = profile(id)?.productName ?? agentName(id)
            let buckets = (agent.limits?.buckets ?? []).map { bucket in
                RemoteLimitBucket(
                    id: bucket.id,
                    name: bucket.name,
                    windows: bucket.windows.map { window in
                        RemoteLimitWindow(
                            id: window.id,
                            remainingPercent: window.remainingPercent,
                            durationMinutes: window.durationMinutes,
                            resetsAt: window.resetsAt.map { Self.remoteTimestampFormatter.string(from: $0) }
                        )
                    }
                )
            }
            return RemoteAccountLimitProvider(
                id: providerID,
                name: productName,
                connected: agent.connected,
                authenticated: agent.authenticated,
                connecting: agent.connecting ? true : nil,
                connectsOnDemand: !traits(id).contains(.sharedEngine) ? true : nil,
                refreshing: agent.refreshingLimits ? true : nil,
                error: agent.limitsError,
                ordinaryUsageAllowed: agent.limits?.ordinaryUsageAllowed,
                fetchedAt: agent.limits.map { Self.remoteTimestampFormatter.string(from: $0.fetchedAt) },
                buckets: buckets
            )
        }
        return RemoteAccountLimits(providers: providers, canRefresh: true)
    }
    private static func crossReviewTitles(for state: CrossReviewState?, resolve: (String) -> String) -> [String: String] {
        guard let state else { return [:] }
        var titles: [String: String] = [:]
        func record(_ modelID: String?) {
            guard let modelID, titles[modelID] == nil else { return }
            titles[modelID] = resolve(modelID)
        }
        record(state.authorModel)
        record(state.defaultReviewerModel)
        for round in state.rounds {
            record(round.reviewerModel)
            record(round.draft.model)
            record(round.review.model)
            record(round.feedback.model)
        }
        return titles
    }
    private func remoteState(_ chat: Chat, _ context: ChatStateContext) -> RemoteChatState {
        var state = chatState(chat, context)
        // Its replies are read in its panel; what it asks the user to decide still shows.
        if chat.isCoordinator, state == .waiting(.reply) { state = .done }
        let summary: String? = switch state {
        case .waiting: attentionDetail(chat)
        case .inProgress: nil
        case .done: chat.currentTurnCheck?.summary ?? chat.recap
        }
        let question: RemoteChatQuestion? = if state == .waiting(.reply), let check = chat.currentTurnCheck, let asked = check.question {
            RemoteChatQuestion(text: asked.text, context: asked.context, options: asked.options,
                               checkedAt: Self.remoteTimestampFormatter.string(from: check.checkedUpdatedAt), reply: check.reply)
        } else { nil }
        return RemoteChatState(state, summary: summary, routine: !chat.isCoordinator && self.state.sidebarHides(chat), question: question)
    }
    func remoteCanRestore(_ chat: Chat, in project: UUID) -> Bool? {
        chat.projectID == project && !chat.isScheduledRecord && !chat.isUnattendedIntegrator && chat.chatSearch != true ? true : nil
    }
    /// Rollout-safe auto-ready `light` items grouped by shared project for Web Overview.
    private func remoteAutoReadyItems(_ projects: Set<String>) -> [UUID: [RemoteAutoReadyItem]] {
        var byProject: [UUID: [RemoteAutoReadyItem]] = [:]
        for item in autoReadyOverviewItems() {
            guard projects.contains(item.projectID.uuidString) else { continue }
            var list = byProject[item.projectID] ?? []
            guard list.count < RemoteAutoReadyItem.snapshotLimit else { continue }
            let chatID = remoteChatID(item.chatID, shared: projects)
            list.append(RemoteAutoReadyItem(
                id: item.id, title: item.title, summary: item.summary, state: item.phase.rawValue,
                branch: item.branch, chatID: chatID,
                canRestoreChat: chatID.flatMap(chat).flatMap { remoteCanRestore($0, in: item.projectID) },
                canCancel: item.canCancel, at: Self.remoteTimestampFormatter.string(from: item.updatedAt)
            ))
            byProject[item.projectID] = list
        }
        return byProject
    }
    private static let wakeupAuditLimit = 12
    /// The wakeup logs the web can open now: those it was asked to open and those its events name. They stay in the archive on the Mac.
    private func remoteWakeupAudits(_ projects: Set<String>) -> [Chat] {
        let named = Set(remoteAutonomyEvents(projects).values.joined().compactMap(\.chatID))
        // By index: filtering the elements copies every chat of the archive.
        let list = state.chats
        return Array(list.indices.filter { list[$0].isWakeupAudit }.map { list[$0] }
            .filter { projects.contains($0.projectID.uuidString) && ($0.isWebVisible || named.contains($0.id)) }
            .sorted { $0.isWebVisible != $1.isWebVisible ? $0.isWebVisible : $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated }
            .prefix(Self.wakeupAuditLimit))
    }
    /// The shared project that carries an autonomy event of `owner`. An event of the whole app goes to the first visible one.
    private func remoteEventProject(_ owner: UUID?, shared projects: Set<String>) -> UUID? {
        if let owner { return projects.contains(owner.uuidString) ? owner : nil }
        return state.visibleProjects.first { projects.contains($0.id.uuidString) }?.id
    }
    /// The entries of the page that the web client counts too.
    func remoteWaitingCount(_ projects: Set<String>) -> Int {
        overviewWaiting.count { entry in
            if case .autonomyEvent(let event) = entry.item { return remoteEventProject(event.projectID, shared: projects) != nil }
            return entry.project.map { projects.contains($0.uuidString) } == true
        }
    }
    /// A chat of a project that is not shared stays on the Mac.
    func remoteChatID(_ id: String?, shared projects: Set<String>) -> String? {
        id.flatMap(chat).flatMap { projects.contains($0.projectID.uuidString) ? $0.id : nil }
    }
    private static func remoteHandoffLink(_ chat: Chat) -> RemoteHandoffLink {
        RemoteHandoffLink(id: chat.id, title: chat.title, projectID: chat.projectID.uuidString)
    }
    /// Entries settled lately by project; one of no known project goes to `fallback`.
    private func remoteRecentDone(projects: Set<String>, fallback: UUID?, now: Date) -> [UUID: [RemoteRecentDoneItem]] {
        let entries = overviewRecentDone(now: now).lazy.compactMap { entry -> (project: UUID, entry: OverviewDoneEntry)? in
            guard let owner = entry.projectID ?? entry.chatID.flatMap(self.chat)?.projectID else { return fallback.map { ($0, entry) } }
            return projects.contains(owner.uuidString) ? (owner, entry) : nil
        }
        return entries.prefix(RemoteRecentDoneItem.snapshotLimit).reduce(into: [:]) { result, item in
            result[item.project, default: []].append(RemoteRecentDoneItem(
                id: item.entry.id, projectID: item.entry.projectID?.uuidString, chatID: remoteChatID(item.entry.chatID, shared: projects),
                title: item.entry.title, at: Self.remoteTimestampFormatter.string(from: item.entry.at)))
        }
    }
    private func remoteAutonomyEvents(_ projects: Set<String>) -> [UUID: [RemoteAutonomyEvent]] {
        let shared = autonomyIntake.overviewEvents.lazy.compactMap { event in self.remoteEventProject(event.projectID, shared: projects).map { (project: $0, event: event) } }
        return shared.prefix(RemoteAutonomyEvent.snapshotLimit).reduce(into: [:]) { result, entry in
            let event = entry.event, chatID = remoteChatID(event.chatID, shared: projects)
            result[entry.project, default: []].append(RemoteAutonomyEvent(
                id: event.id.uuidString.lowercased(), kind: event.kind.rawValue, tone: event.tone.rawValue, title: event.title, detail: event.detail,
                chatID: chatID, canRestoreChat: chatID.flatMap(chat).flatMap { remoteCanRestore($0, in: entry.project) }, planID: event.planID,
                needsAttention: event.isOpen, resolved: event.resolvedAt == nil ? nil : true, occurrences: event.occurrences,
                at: Self.remoteTimestampFormatter.string(from: event.updatedAt), inboxNotes: event.isOpen ? remoteInboxNotes(event) : nil))
        }
    }
    private func remoteInboxNotes(_ event: OverviewAutonomyEvent) -> [RemoteBacklogInboxNote]? {
        guard event.episodeKey == BacklogStore.inboxEpisodeKey, let report = backlogStore.inboxReconcileReport else { return nil }
        // A name that the archive command refuses is only in the event's text.
        let notes = report.problems.lazy.filter { RemoteControl.isInboxNoteFile($0.file) }.prefix(RemoteBacklogInboxNote.eventLimit)
        return notes.isEmpty ? nil : notes.map { RemoteBacklogInboxNote(file: $0.file, reason: $0.reason, title: $0.title, detail: $0.detail, preview: $0.preview) }
    }
    /// The page's entries that no other published field carries, by project. An entry without a known project stays on the Mac,
    /// except an autonomy event (`remoteEventProject`).
    private func remoteWaiting(_ projects: Set<String>) -> [UUID: [RemoteWaitingItem]] {
        var result: [UUID: [RemoteWaitingItem]] = [:]
        for (owner, entry) in overviewWaiting {
            let project = if case .autonomyEvent(let event) = entry { remoteEventProject(event.projectID, shared: projects) } else { owner }
            guard let project, result[project, default: []].count < RemoteWaitingItem.projectLimit else { continue }
            let item: RemoteWaitingItem
            switch entry {
            case .card, .chat, .important: continue
            case .browser(let tab):
                item = RemoteWaitingItem(id: tab.id, kind: "browser", title: tab.tab.site, detail: tab.tab.reason,
                                         state: tab.tab.state == ParkedTab.closeUncertain ? "uncertain" : tab.done ? "done" : nil, chat: tab.chatID)
            case .pullRequest(let alert):
                item = RemoteWaitingItem(id: alert.id.uuidString.lowercased(), kind: "pullRequest", title: "#\(alert.number) \(alert.title)",
                                         state: alert.kind.rawValue, chat: alert.chatID, url: alert.url.isEmpty ? nil : alert.url)
            case .autonomyEvent(let event):
                let chatID = remoteChatID(event.chatID, shared: projects)
                item = RemoteWaitingItem(id: event.id.uuidString.lowercased(), kind: "autonomyEvent", title: event.title, detail: event.detail, state: event.tone.rawValue,
                                         chat: chatID, canRestoreChat: chatID.flatMap(chat).flatMap { remoteCanRestore($0, in: project) })
            case .notice(let notice):
                item = RemoteWaitingItem(id: notice.id.uuidString.lowercased(), kind: "notice", title: notice.title, detail: notice.detail, chat: notice.threadID)
            }
            result[project, default: []].append(item)
        }
        return result
    }
    var remoteSchedulerState: RemoteSchedulerState {
        RemoteSchedulerState(ready: schedulerReady && !schedulerStopping, errorKind: schedulerStopping ? .stopping : jobsStore.schedulerErrorKind,
                             error: schedulerStopping ? nil : jobsStore.schedulerError)
    }
    /// Every routine of the project, also those that its Overview hides.
    private func remoteRoutines(_ project: UUID, _ index: RoutineRunIndex, shared: Set<String>) -> [RemoteRoutine] {
        jobLedger.jobs.lazy.filter { $0.projectID == project }.prefix(RemoteRoutine.projectLimit).map { job in
            let run = index.shownRun(of: job.id), chat = remoteChatID(latestRunChat(of: job.id)?.id, shared: shared).flatMap(self.chat)
            return RemoteRoutine(job: job, run: run, chat: chat?.id, canRestoreChat: chat.flatMap { remoteCanRestore($0, in: project) },
                                 blocker: index.runBlocker(job, schedulerReady: schedulerReady)?.rawValue,
                                 quotaChecking: run.map { scheduledQuota.checking.contains($0.id) } == true,
                                 formatDate: Self.remoteTimestampFormatter.string(from:))
        }
    }
    /// Instructions and run history of one routine, for the web client that opens it.
    func remoteRoutineDetail(project id: UUID, job jobID: UUID, projects: Set<String>) -> RemoteRoutineDetail {
        guard let project = project(id), let job = jobLedger.jobs.first(where: { $0.id == jobID && $0.projectID == id }) else {
            return RemoteRoutineDetail(project: id.uuidString, job: jobID.uuidString.lowercased())
        }
        let format = Self.remoteTimestampFormatter.string(from:), index = RoutineRunIndex(runs: jobLedger.runs, selectedJobID: jobID)
        let entries = index.groupedEntries.prefix(RemoteRoutineDetail.runLimit).compactMap { entry -> RemoteRoutineDetail.RunEntry? in
            switch entry {
            case .skipped(let runs): return .init(skipped: runs, formatDate: format)
            case .run(let run):
                let chat = remoteChatID(run.threadID ?? state.chats.first { $0.scheduledRecord == run.id }?.id, shared: projects).flatMap(self.chat)
                return .init(run: run, chat: chat?.id, canRestoreChat: chat.flatMap { remoteCanRestore($0, in: id) }, formatDate: format)
            }
        }
        let role = job.role(project: project, catalog: roleCatalog)
        return RemoteRoutineDetail(project: id.uuidString, job: job, role: role,
                                   roleAudit: runningProfile(role.profile, agent: connection(for: job.engine)).audit, runs: entries,
                                   totalRuns: index.selectedRuns.count, hasMoreRuns: index.groupedEntries.count > entries.count)
    }
    func remoteOverview(_ project: Project, _ index: RoutineRunIndex) -> RemoteOverview {
        let snapshot = projectOverviews.snapshots[project.id]
        let routines = overviewJobs(of: project.id, snapshot?.overview).map { job in
            let run = index.shownRun(of: job.id), chat = latestRunChat(of: job.id)
            return RemoteOverview.Routine(
                id: job.id.uuidString.lowercased(), name: job.name, enabled: job.enabled, manual: job.isManual ? true : nil,
                next: job.isManual || !job.enabled ? nil : job.nextRun?.ISO8601Format(), status: run?.status.rawValue,
                at: run.map { ($0.finished ?? $0.started).ISO8601Format() }, chat: chat?.id,
                canRestoreChat: chat.flatMap { remoteCanRestore($0, in: project.id) },
                blocker: index.runBlocker(job, schedulerReady: schedulerReady)?.rawValue)
        }
        var overview = RemoteOverview(overview: snapshot?.overview, failure: snapshot?.failure, file: project.overview?.resolvedDataFile ?? "",
                                      cards: snapshot?.cards ?? [], records: overviewActions.records.filter { $0.projectID == project.id },
                                      hasScript: project.overview?.actionScript != "", routines: routines)
        overview.handlerChat = overviewActions.handlerChat(of: project.id)?.id
        return overview.limited()
    }
    /// Reads recent user/assistant messages and latest plan from stored transcript blobs while preserving `createdAt` and `timing`.
    private func storedMessagesAndPlan(conversationID id: String, limit: Int) async
        -> (messages: [TranscriptItem], plan: (plan: AgentPlan, turnID: String?)?)? {
        if let blob = (try? await store.transcriptBlobs(conversationIDs: [id]))?[id] {
            let timings = (try? await store.loadTimings(threadID: id)) ?? [:]
            if let decoded = LocalHistory.recentMessagesAndPlan(from: blob, conversationID: id, limit: limit, timings: timings) {
                return decoded
            }
        }
        guard let stored = try? await store.recentMessagesAndPlan(conversationID: id, limit: limit) else { return nil }
        return (stored.messages, stored.plan)
    }

    /// Full messages of a published chat, the latest `limit`: the open chat from memory,
    /// others from the store, decoded again only when the stored transcript changed. Nil for an unknown chat.
    func webMessages(_ id: String, limit: Int) async -> [TranscriptItem]? {
        guard let chat = chat(id) else { return nil }
        if id == chatID { return Array(items.filter(RemoteTurnHistory.isMessage).suffix(limit)) }
        let revision = await store.transcriptRevision(conversationID: id)
        if let cached = webHistoryCache[id], cached.revision == revision, cached.session == chat.nativeSession, cached.limit == limit { return cached.messages }
        // A failed read publishes nothing rather than an empty chat.
        guard let stored = await storedMessagesAndPlan(conversationID: id, limit: limit) else { return nil }
        let messages = stored.messages
        webHistoryCache[id] = (revision, chat.nativeSession, limit, messages)
        return messages
    }
    /// Drops the cached full messages of chats the cloud no longer shows.
    func keepWebHistory(_ shown: Set<String>) {
        webHistoryCache = webHistoryCache.filter { shown.contains($0.key) }
    }
    /// One page of a shared project's active chats in sidebar order, for the web client that asks; the snapshot lists only some of them.
    func remoteProjectChats(projectID: UUID, offset: Int, projects: Set<String>) -> RemoteProjectChatsPage {
        let listed = projects.contains(projectID.uuidString) ? activeChatsByProject[projectID] ?? [] : []
        let start = min(max(0, offset), listed.count), context = chatStateContext()
        return RemoteProjectChatsPage(chats: listed[start...].prefix(RemoteProjectChatsPage.pageSize).map { remoteSidebarChat($0, context) },
                                      offset: start, total: listed.count)
    }
    private func remoteRestartInterruptedAt(_ chat: Chat, running: Bool) -> String? {
        guard !running, !isSending(threadID: chat.id) else { return nil }
        return chat.restartInterruptedAt.map { Self.remoteTimestampFormatter.string(from: $0) }
    }
    private func remoteSidebarChat(_ chat: Chat, _ context: ChatStateContext) -> RemoteSidebarChat {
        var remote = RemoteSidebarChat(id: chat.id, project: chat.projectID.uuidString, title: chat.title,
                                       updated: Self.remoteTimestampFormatter.string(from: chat.updated), running: isChatWorking(chat.id))
        remote.sidebarOrder = chat.sidebarOrder
        remote.agent = profile(chat.nativeSession?.connection)?.remoteAgent
        if chat.isPinned { remote.pinned = true }
        if chat.isProtectedFromAutoArchive { remote.keepActive = true }
        if let unreadCompletionID = chat.unreadCompletionID { remote.unread = true; remote.unreadCompletionID = unreadCompletionID }
        if chat.chatSearch == true { remote.chatSearch = true }
        if chat.isCoordinator { remote.coordinator = true }
        remote.state = remoteState(chat, context)
        remote.limitContinueAt = chat.limitResume?.continueAt.map { Self.remoteTimestampFormatter.string(from: $0) }
        if context.signals.restart.contains(chat.id) { remote.restartWaiting = true }
        remote.restartInterruptedAt = remoteRestartInterruptedAt(chat, running: remote.running)
        remote.canArchive = canRemoteArchiveChat(chat, worktreeMissing: isWorktreeMissing(forChat: chat.id))
        if remote.canArchive == false { remote.archiveBlockReason = archiveBlockReason(chat.id) }
        remote.canDelete = canRemoteDeleteChat(chat)
        return remote
    }
    // MARK: Archive page
    /// One page of the shared projects' archived chats, newest first, for the web client that asks. `query` matches the
    /// title, the project and the messages. Throws `CancellationError` when a newer search in `scope` replaced this one.
    func remoteArchiveList(projects: Set<String>, project: String?, query: String, offset: Int, scope: String) async throws -> RemoteArchiveList {
        let query = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(RemoteArchiveList.queryLimit))
        var snippets: [String: String] = [:]
        if !query.isEmpty {
            do {
                snippets = Dictionary(try await chatSearchIndex.search(query, scope: scope).map { ($0.chatID, $0.snippet) }, uniquingKeysWith: { first, _ in first })
            } catch is CancellationError { throw CancellationError() } catch {
                AppLog.remote.error("Archive text search failed, only titles match: \(error.localizedDescription, privacy: .public)")
            }
        }
        // Read after the search: chats may have left the archive meanwhile.
        let shared = state.projects.filter { !$0.isRemoved && projects.contains($0.id.uuidString) && (project == nil || $0.id.uuidString == project) }
        let names = Dictionary(shared.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let matching = state.chats.filter { chat in
            guard chat.isArchived, !chat.isWakeupAudit, let name = names[chat.projectID] else { return false }
            return query.isEmpty || snippets[chat.id] != nil || chat.title.localizedCaseInsensitiveContains(query) || name.localizedCaseInsensitiveContains(query)
        }.sorted { $0.updated == $1.updated ? $0.id < $1.id : $0.updated > $1.updated }
        let start = min(max(0, offset), matching.count)
        return RemoteArchiveList(chats: matching[start...].prefix(RemoteArchiveList.pageSize).map { remoteArchiveChat($0, snippet: snippets[$0.id]) },
                                 offset: start, total: matching.count)
    }
    /// Messages of one archived chat from the store. The chat stays in the archive, and the Mac's open chat stays open.
    func remoteArchiveChatDetail(_ id: String, projects: Set<String>, before: String?) async -> RemoteArchiveChatDetail {
        func archived() -> Chat? {
            chat(id).flatMap { $0.isArchived && !$0.isWakeupAudit && projects.contains($0.projectID.uuidString) ? $0 : nil }
        }
        guard archived() != nil else { return RemoteArchiveChatDetail(notFound: true) }
        let stored = try? await store.recentMessages(conversationID: id, limit: 100_000)
        guard let chat = archived() else { return RemoteArchiveChatDetail(notFound: true) }
        let header = remoteArchiveChat(chat)
        guard let stored else { return RemoteArchiveChatDetail(unavailable: true, chat: header) }
        let history = zip(stored, RemoteTurnHistory.messageTimes(stored)).map { item, time in
            RemoteMessage(id: item.id, role: item.kind, text: item.text, origin: item.origin,
                          at: time.at.map { Self.remoteTimestampFormatter.string(from: $0) }, duration: time.duration)
        }
        return RemoteArchiveChatDetail(chat: header, history: history, before: before)
    }
    // MARK: Chat history
    /// One page of a shared chat's messages, for the web client that scrolls past the ones it has.
    func remoteChatHistory(_ id: String, projects: Set<String>, before: String?) async -> RemoteChatHistoryPage {
        guard isRemoteHistoryShared(id, projects) else { return RemoteChatHistoryPage(notFound: true) }
        let stored = await remoteTranscript(id)
        guard isRemoteHistoryShared(id, projects) else { return RemoteChatHistoryPage(notFound: true) }
        guard let stored else { return RemoteChatHistoryPage(unavailable: true) }
        let running = isChatWorking(id), turnID = runs[id]?.turnID, since = runActivity(threadID: id).since
        return await Task.detached(priority: .userInitiated) {
            RemoteChatHistoryPage(items: stored, before: before, running: running, turnID: turnID, runningSince: since)
        }.value
    }
    /// Thinking, actions, one action (`step`) or the plan of one turn of a shared chat; `turn` is `RemoteTurnSummary.id`.
    func remoteTurnDetail(_ id: String, projects: Set<String>, turn: String, section: String, step: String?, offset: Int) async -> RemoteTurnDetail {
        guard let section = RemoteTurnDetail.Section(rawValue: section), isRemoteHistoryShared(id, projects) else { return RemoteTurnDetail(notFound: true) }
        let stored = await remoteTranscript(id)
        guard isRemoteHistoryShared(id, projects) else { return RemoteTurnDetail(notFound: true) }
        guard let stored else { return RemoteTurnDetail(unavailable: true) }
        return await Task.detached(priority: .userInitiated) {
            RemoteTurnHistory.detail(stored, turn: turn, section: section, step: step, offset: offset)
        }.value
    }
    private func isRemoteHistoryShared(_ id: String, _ projects: Set<String>) -> Bool {
        chat(id).map { !$0.isWakeupAudit && projects.contains($0.projectID.uuidString) } ?? false
    }
    /// Nil when the stored transcript cannot be read; empty for a chat without one.
    private func remoteTranscript(_ id: String) async -> [TranscriptItem]? {
        if id == chatID { return items }
        do { return try await store.loadTranscriptItems(conversationID: id) ?? [] } catch {
            AppLog.remote.error("Chat history read failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
    private func remoteArchiveChat(_ chat: Chat, snippet: String? = nil) -> RemoteArchiveChat {
        RemoteArchiveChat(id: chat.id, project: chat.projectID.uuidString, title: chat.title,
                          updated: Self.remoteTimestampFormatter.string(from: chat.updated),
                          agent: profile(chat.nativeSession?.connection)?.remoteAgent, snippet: snippet,
                          canSend: canRemoteSendToArchivedChat(chat), canDelete: canRemoteDeleteChat(chat))
    }
    /// Desktop queue identity of a message a phone queued; the suffix is its command ID.
    static let phoneQueuePrefix = "local-user:phone:"
    private struct RemoteWorkState {
        var interactions: [RemoteInteraction]?
        var queue: [RemoteQueuedMessage]?
        var queueCount: Int?
        var queuePaused: Bool?
        var canQueue: Bool
        var canInterrupt: Bool
    }
    /// Pending questions and forms, the desktop queue and whether the phone may queue or interrupt-and-send now.
    /// The host withdraws the phone actions while the cloud schema cannot carry them.
    private func remoteWorkState(_ chat: Chat, worktreeMissing: Bool, pending chatPending: [PendingAction], queued: [QueuedMessage],
                                 claimed: Set<String>, run: ChatRunState) -> RemoteWorkState {
        let interactions = chatPending.compactMap { RemoteInteraction($0.interaction) }
        var queue: [RemoteQueuedMessage]?
        var queueCount: Int?
        var queuePaused: Bool?
        if !queued.isEmpty {
            queue = queued.prefix(RemoteQueuedMessage.chatLimit).map { Self.remoteQueuedMessage($0, claimed: claimed) }
            if queued.count > RemoteQueuedMessage.chatLimit { queueCount = queued.count }
            // A priority message pauses the queue only until its interruption completes.
            if run.queuePaused && run.priorityMessageID == nil && !run.sending { queuePaused = true }
        }
        let open = !worktreeMissing && !chat.isScheduledRecord && chat.takesMessages && chatIsAvailable(chat.id) && !isChangingChat(chat.id)
            && chatConnected(chat.id) && chatAuthenticated(chat.id)
        let canInterrupt = open && !run.sending && run.priorityMessageID == nil
            && (run.running ? run.turnID != nil : isCodingWorkerActive(chatID: chat.id))
        return RemoteWorkState(
            interactions: interactions.isEmpty ? nil : Array(interactions.prefix(RemoteInteraction.chatLimit)),
            queue: queue,
            queueCount: queueCount,
            queuePaused: queuePaused,
            canQueue: open,
            canInterrupt: canInterrupt
        )
    }
    private static func remoteQueuedMessage(_ message: QueuedMessage, claimed: Set<String>) -> RemoteQueuedMessage {
        RemoteQueuedMessage(id: message.id, text: message.text,
                            command: message.id.hasPrefix(phoneQueuePrefix) ? String(message.id.dropFirst(phoneQueuePrefix.count)) : nil,
                            claimed: claimed.contains(message.id) ? true : nil, origin: message.origin)
    }
    /// A page of the chat's whole queue, in delivery order.
    func remoteQueueList(chat: String, offset: Int) -> RemoteQueueList {
        let queued = queue(for: chat), claimed = claimedQueueIDs
        return RemoteQueueList(chat: chat, offset: offset, items: queued.dropFirst(offset).prefix(RemoteQueueList.pageSize).map { Self.remoteQueuedMessage($0, claimed: claimed) },
                               total: queued.count)
    }
    private static let macPath = try? NSRegularExpression(pattern: #"/(?:Users|Volumes|private|var|tmp)/(?:[^\s/"'`]+/)*([^\s/"'`]*)"#)
    /// Unsent text for the web: a Mac path, such as one of a received attachment, keeps only its last component.
    static func remoteUnsentText(_ text: String) -> String {
        guard let macPath else { return "" }
        // The app's own folder has a space in its name, where the pattern would stop.
        let text = text.replacingOccurrences(of: Locations.root.path, with: "/Users")
        let clean = macPath.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "…/$1")
        return String(clean.prefix(RemoteChat.worktreeMissingTextLimit))
    }
    static func projectAddOns(_ project: Project) -> Set<RoleAddOn> { Set(RoleAddOn.projectDefaultCases.filter { project.chatRoleAddOns?.contains($0.rawValue) == true }) }
    static func remoteAddOnIDs(_ addOns: Set<RoleAddOn>) -> [String] { RoleAddOn.allCases.filter(addOns.contains).map(\.rawValue) }
    static func remoteAddOnOptions(_ addOns: Set<RoleAddOn>) -> [RemoteAddOnOption] {
        RoleAddOn.allCases.filter(addOns.contains).map { RemoteAddOnOption(id: $0.rawValue, name: $0.title, summary: $0.summary, symbol: $0.symbol) }
    }
    /// Add-ons the authenticated owner may assign from Switchboard Web: `mail` and `userChrome`, plus chat-only `ssh`
    /// when the project and chat meet `SSHTargetRule.isAddOnEligible` (user decision 2026-12-31).
    /// Strict Reader, scheduled, and handoff/plan chats never receive `.ssh`; unknown IDs fail closed.
    func remoteAllowedAddOns(project: Project, role: AgentRole? = nil, chat: Chat? = nil) -> Set<RoleAddOn> {
        var result = Set(RoleAddOn.projectDefaultCases)
        let eligibleChat = chat.map { !$0.isStrictReader && !$0.isScheduledRecord && $0.handoffParentChatID == nil && $0.handoffPlanRef == nil } ?? true
        if eligibleChat,
           SSHTargetRule.canEnableFromRemote(.ssh),
           SSHTargetRule.isAddOnEligible(role: role ?? project.chatRole(roleCatalog), usesExternalBoundary: project.usesCommandSandbox, targets: project.sshTargets ?? []) {
            result.insert(.ssh)
        }
        return result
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
    func remoteSettings(_ chat: Chat, project: Project, hasPending: Bool? = nil, hasQueued: Bool? = nil,
                        roles: [RemoteRoleOption]? = nil, allowedAddOns: Set<RoleAddOn>? = nil) -> RemoteChatSettings {
        let projectRole = project.chatRole(roleCatalog), role = chat.resolvedRole(in: project, catalog: roleCatalog)
        let addOns = chat.resolvedAddOns(in: project, catalog: roleCatalog)
        let conn = chat.nativeSession?.connection
        let hasModels = traits(conn).contains(.catalogModels)
            ? !(modelCatalog(conn)?.runnable.isEmpty ?? true)
            : !agentState(conn).models.isEmpty
        let anyPending = hasPending ?? pending.contains(where: { $0.threadID == chat.id })
        let anyQueued = hasQueued ?? queuedMessages.contains(where: { $0.threadID == chat.id })
        return RemoteChatSettings(options: RemoteChatOptions(model: chat.model,
            access: chat.inheritsProjectRole ? nil : RemoteAccessMode(rawValue: role.legacyAccessMode.rawValue), role: chat.inheritsProjectRole ? nil : role.id,
            addOns: Self.remoteAddOnIDs(addOns), effort: chat.effort.flatMap { $0.isEmpty ? nil : $0 }),
            projectAccess: RemoteAccessMode(rawValue: projectRole.legacyAccessMode.rawValue)!,
            canEdit: agentState(conn).connected && agentState(conn).authenticated
                && hasModels && !isChangingChat(chat.id) && !isBusy(threadID: chat.id)
                && !anyPending && !anyQueued,
            // One role leaves the phone nothing to choose: the role of a strict Reader is fixed.
            projectRole: projectRole.id, roles: chat.isStrictReader ? [RemoteRoleOption(id: role.id, name: role.title)] : roles ?? remoteRoles(),
            // Strict Reader chats (coordinator, wakeup audit) receive no add-ons; all other chats offer the allowed ones and those on now.
            addOns: Self.remoteAddOnOptions(chat.isStrictReader ? [] : (allowedAddOns ?? remoteAllowedAddOns(project: project, role: role, chat: chat)).union(addOns)), projectAddOns: Self.remoteAddOnIDs(Self.projectAddOns(project)))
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
        return selectableModels(for: id).map { remoteModelOption($0, agent: id, tag: tag) }
    }
    private var canCreateRemoteChat: Bool { agentIDs.contains(where: remoteReady) }
}
