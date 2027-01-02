import AppKit
import Foundation
import UserNotifications
import AgentContract
import AppCore

/// Lifecycle for staged cross-project / task handoff cards (`prepare_handoff` MCP tool, channel 3).
/// Staging creates no chat and grants no access; only the user's explicit launch creates and starts the target chat
/// under the target project's own permissions, attaching a `switchboard-chat:<UUID>` reference to the parent chat.
@MainActor extension WorkspaceModel {
    static let handoffProposalNoticePrefix = "handoff-proposal:"
    static func handoffProposalNoticeID(_ id: String) -> String { handoffProposalNoticePrefix + id }

    func refreshHandoffProposalsAsync() async {
        let snapshot = state
        let directory = handoffProposalDirectory
        let current = await Task.detached(priority: .utility) {
            HandoffProposalInbox.load(state: snapshot, directory: directory)
        }.value
        applyHandoffProposals(current)
    }

    func refreshHandoffProposals() {
        applyHandoffProposals(HandoffProposalInbox.load(state: state, directory: handoffProposalDirectory))
    }

    /// The coordinator prepares cards only in a turn that the user started. Steps after the first are staged by the chats
    /// of the plan and by the app.
    private func acceptsCoordinatorProposal(_ proposal: HandoffProposal) -> Bool {
        guard proposal.sourceChatID == coordinator.chat?.id else { return true }
        let key = proposal.planID?.lowercased() ?? proposal.id
        if acceptedCoordinatorProposals.contains(key) || (proposal.isPlanStep && proposal.stepPosition != 1) { return true }
        let createdAt = proposal.planID.flatMap { handoffPlan(id: $0)?.createdAt } ?? proposal.createdAt
        let trigger = coordinator.activeTurn?.trigger
        guard createdAt < launchedAt || trigger == .user || (trigger == nil && !handoffProposalsLoaded) else { return false }
        acceptedCoordinatorProposals.insert(key)
        return true
    }

    private func discardCoordinatorProposal(_ proposal: HandoffProposal) {
        HandoffProposalInbox.remove(proposal.id, directory: handoffProposalDirectory)
        if let planID = proposal.planID {
            // An open plan would stage its card again. The user can still restore a closed one.
            mutateHandoffPlanControl(for: planID.lowercased()) { if !$0.isWithdrawn { $0.closedAt = Date() } }
            persist()
        }
        if proposal.replacesKind == "card", let replaced = proposal.replacesID {
            HandoffProposalInbox.restoreReplaced(replaced, by: [proposal.id, proposal.planID].compactMap { $0 }, directory: handoffProposalDirectory)
        }
        AppLog.lifecycle.notice("Handoff card \(proposal.id, privacy: .public) of the coordinator discarded: the user did not start its turn")
    }

    private func applyHandoffProposals(_ loaded: [HandoffProposal]) {
        let current = loaded.filter(acceptsCoordinatorProposal).map(taggingCoordinatorWave)
        for proposal in loaded where !current.contains(where: { $0.id == proposal.id }) { discardCoordinatorProposal(proposal) }
        let announce = handoffProposalsLoaded
        handoffProposalsLoaded = true
        guard current != handoffProposals else {
            // The first look also tells what was loaded before the plans, when nothing could be published.
            if !announce { publishCoordinatorState(); reconcileCoordinatorDigests() }
            return
        }
        let known = Set(handoffProposals.map(\.id))
        handoffProposals = current
        publishCoordinatorState()
        pruneHiddenHandoffProposalIDs(keeping: Set(current.map(\.id)))
        if announce {
            for proposal in current where !known.contains(proposal.id) {
                postNotice(threadID: proposal.sourceChatID,
                           title: L10n.text("Агент подготовил хендофф", "The agent prepared a handoff"),
                           identifier: Self.handoffProposalNoticeID(proposal.id),
                           actionID: Self.handoffProposalNoticeID(proposal.id),
                           body: "\(proposal.targetProjectName) · \(proposal.title)")
            }
        }
        let open = Set(current.map { Self.handoffProposalNoticeID($0.id) })
        let decided = Set(notices.compactMap(\.actionID).filter { $0.hasPrefix(Self.handoffProposalNoticePrefix) && !open.contains($0) })
            .union(known.subtracting(Set(current.map(\.id))).map(Self.handoffProposalNoticeID))
        if !decided.isEmpty {
            notices.removeAll { notice in notice.actionID.map { decided.contains($0) } == true }
            if Bundle.main.bundleURL.pathExtension == "app" {
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: Array(decided))
            }
        }
        refreshDockBadge()
        reconcileCoordinatorDigests()
    }

    /// Cards of one turn of the coordinator form a wave, whose chats get one digest. The wave is kept in the card's file.
    private func taggingCoordinatorWave(_ proposal: HandoffProposal) -> HandoffProposal {
        guard !proposal.isPlanStep, proposal.coordinatorWaveID == nil, proposal.sourceChatID == coordinator.chat?.id else { return proposal }
        var tagged = proposal
        // Card files keep whole seconds. A card from before the turn, or of an unknown turn, is a wave of its own.
        let turn = coordinator.activeTurn.flatMap { proposal.createdAt.addingTimeInterval(1) >= $0.startedAt ? $0 : nil }
        tagged.coordinatorWaveID = turn?.localID ?? proposal.id
        do { try HandoffProposalInbox.write(tagged, directory: handoffProposalDirectory) }
        catch { AppLog.lifecycle.error("Handoff card \(proposal.id, privacy: .public) has no digest group: \(error.localizedDescription, privacy: .public)"); return proposal }
        return tagged
    }

    var handoffProposalsByChat: [String: [HandoffProposal]] {
        var result: [String: [HandoffProposal]] = [:]
        for proposal in handoffProposals {
            // A queued plan waits on its predecessor or shows `QueuedPlanCard`, not a manual launch prompt.
            if let planID = proposal.planID, handoffPlanControl(for: planID).queueState != nil { continue }
            result[proposal.sourceChatID, default: []].append(proposal)
        }
        return result
    }

    var currentHandoffProposals: [HandoffProposal] {
        guard let chatID else { return [] }
        return handoffProposalsByChat[chatID] ?? []
    }

    var currentHandoffProposal: HandoffProposal? { currentHandoffProposals.first }

    /// Active chats spawned via a handoff card from `parentChatID`.
    func handoffChildChats(for parentChatID: String) -> [Chat] {
        activeChats.filter { !$0.isScheduledRecord && $0.handoffParentChatID == parentChatID }
    }

    /// The parent chat that spawned `chat`, when it still exists in `state.chats`.
    func handoffParentChat(for chat: Chat) -> Chat? {
        guard let parentID = chat.handoffParentChatID else { return nil }
        return self.chat(parentID)
    }

    /// Provider of a handoff that names no model: the target project's default, then the app's. It stays selected when it
    /// cannot run; the card then shows the problem instead of switching to another provider.
    func defaultHandoffAgent(for project: UUID?) -> AgentConnectionID {
        projectDefaultHandoffAgent(for: project) ?? appDefaultHandoffAgent()
    }

    func appDefaultHandoffAgent() -> AgentConnectionID {
        if let standard = state.defaultConnection, isRegistered(standard) { return standard }
        return agentIDs.first ?? .unregistered
    }

    /// Provider of the project's saved default: an explicit `defaultChatAgent` wins while registered; otherwise saved
    /// `chatModels` prefer those with a model over effort-only ones, then the app default, then registration order.
    func projectDefaultHandoffAgent(for project: UUID?) -> AgentConnectionID? {
        guard let projectRecord = project.flatMap({ self.project($0) }) else { return nil }
        if let explicit = projectRecord.defaultChatAgent,
           let matched = agentIDs.first(where: { $0.agent.rawValue == explicit }) {
            return matched
        }
        guard let choices = projectRecord.chatModels else { return nil }
        func saved(_ field: KeyPath<ModelChoice, String?>) -> [AgentConnectionID] {
            agentIDs.filter { HandoffPlanAutoAdvance.normalizedSelection(choices[$0.agent.rawValue]?[keyPath: field]) != nil }
        }
        let withModel = saved(\.model)
        let matches = withModel.isEmpty ? saved(\.effort) : withModel
        let standard = appDefaultHandoffAgent()
        return matches.contains(standard) ? standard : matches.first
    }

    /// Parallel work that a handoff into `projectID` would share the project folder with; nil when it gets a worktree.
    func handoffParallelEditConflict(projectID: UUID, sourceChatID: String, useWorktree: Bool, now: Date = Date()) -> HandoffParallelEditConflict? {
        guard !useWorktree, let project = project(projectID) else { return nil }
        let snapshot = verificationObserver.snapshots[project.path]
        let slot = snapshot?.status?.release_slot
        return HandoffParallelEditConflict.detect(
            projectID: projectID, sourceChatID: sourceChatID, useWorktree: useWorktree,
            chats: state.chats, busyChatIDs: Set(busyChatIDs), releaseSlot: slot,
            slotHolderChatID: RestartContinuation.chatID(requestedBy: slot?.holder_requester, in: state.chats),
            forceReleasedSlotIDs: snapshot?.forceReleasedSlotIDs ?? [], now: now
        )
    }

    func isHandoffProposalHidden(_ id: String) -> Bool {
        state.hiddenHandoffProposalIDs?.contains(id) == true
    }

    func setHandoffProposalHidden(_ id: String, hidden: Bool) {
        let changed = applyHandoffProposalHidden(id, hidden: hidden)
        guard changed else { return }
        recordUIAction(elementID: UIElementID.handoffHide, action: .toggle, category: .handoff,
                       targetID: id, outcome: hidden ? "hide" : "show")
        persist()
    }

    @discardableResult
    func applyHandoffProposalHidden(_ id: String, hidden: Bool) -> Bool {
        var ids = state.hiddenHandoffProposalIDs ?? []
        if hidden {
            guard !ids.contains(id) else { return false }
            ids.append(id)
        } else {
            guard let index = ids.firstIndex(of: id) else { return false }
            ids.remove(at: index)
        }
        state.hiddenHandoffProposalIDs = ids.isEmpty ? nil : ids
        return true
    }

    private func pruneHiddenHandoffProposalIDs(keeping activeIDs: Set<String>) {
        guard let existing = state.hiddenHandoffProposalIDs, !existing.isEmpty else { return }
        let kept = existing.filter { activeIDs.contains($0) }
        guard kept.count != existing.count else { return }
        state.hiddenHandoffProposalIDs = kept.isEmpty ? nil : kept
        persist()
    }

    func dismissHandoffProposal(_ id: String) {
        if let proposal = handoffProposals.first(where: { $0.id == id }),
           let planID = proposal.planID, let stepID = proposal.stepID {
            dismissHandoffPlanStep(planID: planID, stepID: stepID)
            return
        }
        recordUIAction(elementID: UIElementID.handoffDismiss, action: .dismiss, category: .handoff,
                       frictionSignal: .handoffDismissed, targetID: id)
        HandoffProposalInbox.remove(id, directory: handoffProposalDirectory)
        if clearDeferredCoordinatorCardLaunch(id) { persist() }
        refreshHandoffProposals()
    }

    enum HandoffLaunchOutcome {
        case launched(Chat)
        case rejected
        case uncertain
    }

    /// Creates and starts a new chat for a staged handoff card after the user explicitly clicks Launch.
    /// Removes the proposal file only once the new chat is created and persisted so a pre-launch error keeps the card
    /// intact while a post-creation crash can never launch the same handoff twice.
    @discardableResult
    func launchHandoffProposal(_ id: String, projectID: UUID, agent: AgentConnectionID, roleID: String? = nil,
                               model: String? = nil, effort: String? = nil, roleAddOns: [String]? = nil,
                               skipVerifyBuild: Bool = false,
                               title: String, prompt: String, useWorktree: Bool, openAfterLaunch: Bool) async -> Chat? {
        recordUIAction(elementID: UIElementID.handoffLaunch, action: .click, category: .handoff,
                       projectID: projectID, targetID: id)
        if case .launched(let chat) = await launchHandoffProposalOutcome(
            id, projectID: projectID, agent: agent, roleID: roleID, model: model, effort: effort, roleAddOns: roleAddOns,
            skipVerifyBuild: skipVerifyBuild,
            title: title, prompt: prompt, useWorktree: useWorktree, openAfterLaunch: openAfterLaunch, markWebVisible: false
        ) {
            return chat
        }
        return nil
    }

    /// Start of the event in the source chat's log; `TurnTriage.Excerpt.launchedHandoff` reads it.
    nonisolated static let handoffLaunchedEvent = "Launched handoff chat"

    /// `queueClaimID` names a launch of the plan queue, which has already marked the step `.preparing` or claimed the card that
    /// waited for a restart; losing the claim stops it.
    func launchHandoffProposalOutcome(_ id: String, projectID: UUID, agent: AgentConnectionID, roleID: String? = nil,
                                      model requestedModel: String?, effort requestedEffort: String?,
                                      roleAddOns requestedRoleAddOns: [String]? = nil,
                                      skipVerifyBuild requestedSkipVerifyBuild: Bool = false,
                                      title: String, prompt: String, useWorktree: Bool, openAfterLaunch: Bool,
                                      markWebVisible: Bool, isAutoAdvance: Bool = false,
                                      reportUIError: Bool = true,
                                      launchedByCoordinator: Bool = false,
                                      queueClaimID: String? = nil) async -> HandoffLaunchOutcome {
        guard !launchingHandoffProposalIDs.contains(id), !shuttingDown else { return .rejected }
        launchingHandoffProposalIDs.insert(id)
        defer { launchingHandoffProposalIDs.remove(id) }
        await refreshHandoffProposalsAsync()
        guard let proposal = handoffProposals.first(where: { $0.id == id }) else { return .rejected }
        guard let targetProject = state.projects.first(where: { $0.id == projectID && !$0.isRemoved }) else {
            if reportUIError { self.error = L10n.text("Целевой проект не найден.", "Target project not found.") }
            return .rejected
        }
        let trimmedTitle = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(HandoffProposal.maximumTitleLength))
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedPrompt.isEmpty, trimmedPrompt.utf8.count <= HandoffProposal.maximumPromptBytes else {
            if reportUIError {
                self.error = L10n.text("Укажи заголовок и текст хендоффа (до 64 КиБ).", "Enter a title and handoff prompt (up to 64 KiB).")
            }
            return .rejected
        }
        let normalizedModel = HandoffPlanAutoAdvance.normalizedSelection(requestedModel)
        let normalizedEffort = HandoffPlanAutoAdvance.normalizedSelection(requestedEffort)
        let normalizedRoleAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(requestedRoleAddOns)
        let effectiveSkipVerifyBuild = requestedSkipVerifyBuild && ChatDirectory.supportsVerifyBuild(projectPath: targetProject.path)
        /// What the user approved for this step; nil outside auto-advance.
        var approvedStep: HandoffPlanApprovedStep?
        if launchedByCoordinator, !proposal.isPlanStep { coordinatorAutomation.launchingCards.insert(id) }
        defer { coordinatorAutomation.launchingCards.remove(id) }

        // Unified synchronous launch gate for handoff plan steps (no await between checks and `.preparing`).
        var planSnapshot: (plan: HandoffPlan, step: HandoffPlanStep, position: Int)?
        if let rawPlanID = proposal.planID, let rawStepID = proposal.stepID {
            let planKey = rawPlanID.lowercased()
            let stepKey = rawStepID.lowercased()
            cancelHandoffPlanCountdown(planID: planKey, stepID: stepKey)
            guard let loadedPlan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
                  let stepIndex = loadedPlan.stepIndex(id: stepKey) else {
                if isAutoAdvance {
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: .planModified)
                }
                if reportUIError {
                    self.error = L10n.text("План хендоффов не найден.", "Handoff plan not found.")
                }
                return .rejected
            }
            let step = loadedPlan.steps[stepIndex]
            let control = handoffPlanControl(for: planKey)
            let expectedID = HandoffPlan.deterministicProposalID(planID: loadedPlan.id, stepID: step.id)
            let stepManuallyStaged: Bool = {
                guard stepIndex > 0 else { return false }
                let prevKey = loadedPlan.steps[stepIndex - 1].id.lowercased()
                return control.manualStepCompletions[prevKey] != nil
            }()
            // The coordinator also launches the step after a skipped one, whose card no step staged; the user may have to repeat it.
            let earlierFinished = (launchedByCoordinator || control.pausedReason == .narrowAccessBlocked) && stepIndex > 0 && loadedPlan.steps[..<stepIndex].allSatisfy {
                $0.status == .completed || control.manualStepCompletions[$0.id.lowercased()] != nil || control.skippedStepIDs.contains($0.id.lowercased())
            }
            let isClaimed = queueClaimID.map { holdsQueueClaim($0, planID: planKey) } == true
            let withdrawn = control.isWithdrawn || loadedPlan.unhandledReplacement(control: control) != nil
            guard !withdrawn,
                  proposal.id == expectedID,
                  (step.status == .staged || stepManuallyStaged || earlierFinished),
                  control.stepLaunchStates[stepKey] == nil || (isClaimed && control.stepLaunchStates[stepKey] == .preparing),
                  !state.chats.contains(where: { $0.handoffPlanRef == HandoffPlanRef(planID: planKey, stepID: stepKey) }) else {
                if isAutoAdvance {
                    let reason: HandoffPlanPauseReason = withdrawn ? .planCancelled : .proposalMismatch
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: reason)
                }
                if reportUIError {
                    self.error = L10n.text("Этот шаг плана уже запущен, отменён или недоступен.",
                                           "This plan step is already launched, cancelled, or unavailable.")
                }
                return .rejected
            }
            if isAutoAdvance {
                let expectedTitle = String(step.title.prefix(HandoffProposal.maximumTitleLength))
                let matchesCard = HandoffPlanAutoAdvance.proposalMatchesStep(proposal, step: step, planID: loadedPlan.id)
                    && projectID == step.targetProjectID
                    && trimmedTitle == expectedTitle
                    && trimmedPrompt == step.prompt
                    && useWorktree == step.useWorktree
                guard matchesCard else {
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: .proposalMismatch)
                    return .rejected
                }
                guard control.autoAdvanceEnabled, queueClaimID == nil ? control.pausedReason == nil : isClaimed else {
                    return .rejected
                }
                guard control.planImmutableDigest == HandoffPlanAutoAdvance.planImmutableDigest(for: loadedPlan) else {
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: .planModified)
                    return .rejected
                }
                guard let approved = control.approvedSteps[stepKey] ?? control.approvedSteps[step.id] else {
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: .planModified)
                    return .rejected
                }
                let gateRole = handoffStepRole(roleID, in: targetProject, roleAddOns: normalizedRoleAddOns)
                if gateRole.isUnrestricted {
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: .operatorRoleNotAutoLaunched)
                    return .rejected
                }
                if gateRole.drifted(from: approved) {
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: .roleChanged)
                    return .rejected
                }
                // The queue may start another route that the user approved for the step.
                let route = queueClaimID == nil || approved.routingMode != .autoQuota ? nil
                    : approved.allowedRoutes?.first { $0.agent == agent && $0.model == normalizedModel && $0.effort == normalizedEffort }
                guard route != nil || (approved.model == normalizedModel && approved.effort == normalizedEffort)
                    && approved.roleAddOns == normalizedRoleAddOns
                    && (approved.skipVerifyBuild == true) == effectiveSkipVerifyBuild else {
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: .planModified)
                    return .rejected
                }
                let expectedDigest = HandoffPlanAutoAdvance.stepDigest(
                    for: step,
                    agent: route == nil ? agent : approved.agent,
                    roleID: roleID,
                    effectiveRoleID: gateRole.role.id,
                    model: approved.model,
                    effort: approved.effort,
                    roleAddOns: normalizedRoleAddOns,
                    skipVerifyBuild: effectiveSkipVerifyBuild ? true : nil,
                    routingMode: approved.routingMode,
                    baseRoleID: gateRole.baseRoleID,
                    allowedRoutes: approved.allowedRoutes
                )
                guard approved.digest == expectedDigest else {
                    pauseHandoffPlanAutoAdvance(planID: planKey, reason: .planModified)
                    return .rejected
                }
                approvedStep = approved
                if let route {
                    // The last check asks only about the route that starts.
                    approvedStep?.agent = route.agent; approvedStep?.model = route.model; approvedStep?.effort = route.effort
                    approvedStep?.roleProfileDigest = route.roleProfileDigest
                    approvedStep?.routingMode = .pinned; approvedStep?.allowedRoutes = nil
                }
            }
            planSnapshot = (loadedPlan, step, stepIndex + 1)
            mutateHandoffPlanControl(for: planKey) {
                $0.stepLaunchStates[stepKey] = .preparing
                // The user starts this step, also through the coordinator.
                if !isAutoAdvance { $0.userPriority = true }
            }
            do { try await store.save(state) } catch {
                mutateHandoffPlanControl(for: planKey) { $0.stepLaunchStates.removeValue(forKey: stepKey) }
                if reportUIError { self.error = error.localizedDescription }
                return .rejected
            }
        }

        func rollbackPreparing() async {
            guard let snap = planSnapshot else { return }
            mutateHandoffPlanControl(for: snap.plan.id) {
                if $0.stepLaunchStates[snap.step.id] == .preparing {
                    $0.stepLaunchStates.removeValue(forKey: snap.step.id)
                }
            }
            try? await store.save(state)
        }

        /// Names the model and effort of a failed validation, which the paused plan shows.
        func unavailableDetail(_ failure: HandoffModelSelectionFailure) -> String {
            handoffSelectionIssue(agent: agent, model: normalizedModel, effort: normalizedEffort, project: targetProject.id)?
                .localizedDescription ?? failure.localizedDescription
        }

        if !agentState(agent).connected, !traits(agent).contains(.connectsAtLaunch) {
            await connect(agent)
        }
        guard !shuttingDown else { await rollbackPreparing(); return .rejected }
        guard let client = self.client(agent), agentState(agent).connected && agentState(agent).authenticated else {
            await rollbackPreparing()
            if isAutoAdvance, let snap = planSnapshot {
                let issue: HandoffSuggestedSelectionIssue = agentState(agent).installed && isRegistered(agent)
                    ? .providerNotConnected(agentName: handoffProviderName(agent)) : .providerNotInstalled(agentName: handoffProviderName(agent))
                pauseHandoffPlanAutoAdvance(planID: snap.plan.id, reason: .targetUnavailable, detail: issue.localizedDescription)
            } else if reportUIError {
                self.error = L10n.text("Агент \(agentName(agent)) не подключён или не выполнен вход.",
                                       "\(agentName(agent)) is not connected or not signed in.")
            }
            return .rejected
        }
        if !traits(agent).contains(.catalogModels),
           agentState(agent).models.isEmpty,
           (normalizedModel != nil || normalizedEffort != nil) {
            await refreshModels(agent)
        }
        var deferredSessionModelValidation = false
        switch validateHandoffModelSelection(
            agent: agent,
            model: requestedModel,
            effort: requestedEffort,
            project: targetProject.id,
            allowDeferredSessionDiscovery: true
        ) {
        case .valid:
            break
        case .deferredToSession:
            deferredSessionModelValidation = true
        case .invalid(let failure):
            await rollbackPreparing()
            if isAutoAdvance, let snap = planSnapshot {
                pauseHandoffPlanAutoAdvance(planID: snap.plan.id, reason: .targetUnavailable, detail: unavailableDetail(failure))
            } else if reportUIError {
                self.error = failure.localizedDescription
            }
            return .rejected
        }
        let route: RequestRoute = .direct
        let initialResolved = resolveValidatedHandoffModelAndEffort(
            agent: agent,
            model: normalizedModel,
            effort: normalizedEffort,
            project: targetProject.id
        )
        var model = initialResolved.model
        var effort = initialResolved.effort
        let explicitRole = roleID.flatMap { roleCatalog.role($0) }
        let stepRole = handoffStepRole(roleID, in: targetProject, roleAddOns: normalizedRoleAddOns)
        let resolvedRole = stepRole.role, permissions = stepRole.profile
        if let support = agentState(agent).descriptor?.permissions, !support.unmet(permissions).isEmpty {
            await rollbackPreparing()
            if isAutoAdvance, let snap = planSnapshot {
                pauseHandoffPlanAutoAdvance(planID: snap.plan.id, reason: .targetUnavailable, detail: handoffRoleUnsupported(agent))
            } else if reportUIError {
                self.error = handoffRoleUnsupported(agent)
            }
            return .rejected
        }

        var previousWorktreeBranch: String?
        if let snap = planSnapshot {
            let prevInfo = await previousWorktreeInfoForPlanStep(plan: snap.plan, stepID: snap.step.id, targetProject: targetProject)
            previousWorktreeBranch = prevInfo.branch
        }

        // An agent may have replaced the card or plan while the provider connected.
        await refreshHandoffProposalsAsync()
        let withdrawnMeanwhile = planSnapshot.map { snap in
            let control = handoffPlanControl(for: snap.plan.id)
            return control.isWithdrawn || queueClaimID.map { !holdsQueueClaim($0, planID: snap.plan.id) } == true
                || HandoffPlanStore.load(id: snap.plan.id, directory: handoffPlansDirectory)?.unhandledReplacement(control: control) != nil
        } ?? (!handoffProposals.contains { $0.id == id } || queueClaimID.map { holdsDeferredCardClaim($0, proposalID: id) } == false)
        guard !withdrawnMeanwhile else {
            await rollbackPreparing()
            if reportUIError {
                self.error = L10n.text("Эту карточку заменили или закрыли.", "This card was replaced or closed.")
            }
            return .rejected
        }

        // The step or card already holds its slot, so two launches never take the last one together.
        if launchedByCoordinator {
            let approved = approvedStep ?? HandoffPlanApprovedStep(
                agent: agent, roleID: roleID, effectiveRoleID: resolvedRole.id, model: normalizedModel, effort: normalizedEffort,
                roleAddOns: normalizedRoleAddOns, roleProfileDigest: stepRole.profileDigest, baseRoleID: stepRole.baseRoleID, digest: "")
            if let refusal = await admitAutonomousLaunch(queueClaimID != nil ? .queueReconciler : isAutoAdvance ? .coordinatorManagedAutoAdvance : .coordinator,
                                                         approved: approved, projectID: targetProject.id, cardID: id, plan: planSnapshot?.plan, step: planSnapshot?.step) {
                await rollbackPreparing()
                if isAutoAdvance, let snap = planSnapshot, queueClaimID.map({ holdsQueueClaim($0, planID: snap.plan.id) }) ?? (handoffPlanControl(for: snap.plan.id).pausedReason == nil) {
                    let pause = Self.handoffPlanPause(for: refusal)
                    pauseHandoffPlanAutoAdvance(planID: snap.plan.id, reason: pause.reason, detail: pause.detail)
                }
                return .rejected
            }
        }

        var worktree: ChatWorktree?
        // A step that the user moves to another project on its card leaves the plan's branch.
        let planOnBranch = planSnapshot.flatMap { $0.step.targetProjectID == targetProject.id && usesPlanBranch($0.plan) ? $0.plan : nil }
        /// The checkout of a launch that did not happen; the plan keeps its own for the next try.
        func discardWorktree() async {
            if planOnBranch == nil, let worktree { _ = await worktrees.remove(worktree, projectPath: targetProject.path) }
        }
        var stepBaseSHA: String?
        if useWorktree || planOnBranch != nil {
            let engine = worktrees, path = targetProject.path
            var baseRef: String?
            if let branch = previousWorktreeBranch {
                let verified = await Task.detached(priority: .utility) {
                    await engine.verifyRef(branch, in: path)
                }.value
                if verified != nil { baseRef = branch }
            }
            let resolvedBaseRef = baseRef
            do {
                if let planOnBranch {
                    let created = try await planWorktree(for: planOnBranch.id, project: targetProject, baseRef: resolvedBaseRef)
                    worktree = created
                    stepBaseSHA = await Task.detached { await engine.verifyRef("HEAD", in: created.path) }.value
                } else {
                    worktree = try await Task.detached { try await engine.create(projectPath: path, baseRef: resolvedBaseRef) }.value
                }
            } catch {
                await rollbackPreparing()
                if !launchedByCoordinator || reportUIError {
                    self.error = L10n.text("Не удалось создать worktree: ", "Could not create the worktree: ") + error.localizedDescription
                }
                return .rejected
            }
        }
        guard !launchedByCoordinator || state.coordinatorMayLaunch else {
            await discardWorktree()
            await rollbackPreparing()
            return .rejected
        }
        let workingDirectory = worktree?.workingDirectory ?? targetProject.path

        let sourceChat = chat(proposal.sourceChatID)
        let sourceProject = sourceChat.flatMap { self.project($0.projectID) }
        let fullPrompt: String
        if let snap = planSnapshot {
            var promptPlan = snap.plan
            if planOnBranch == nil { promptPlan.deliveryPolicy = nil }
            else { promptPlan.planBranch = worktree?.branch; promptPlan.planWorktreePath = worktree?.path }
            fullPrompt = HandoffProposal.resolvedPlanStepPrompt(
                plan: promptPlan,
                step: snap.step,
                stepPosition: snap.position,
                control: handoffPlanControl(for: snap.plan.id),
                promptOverride: trimmedPrompt,
                sourceChatID: proposal.sourceChatID,
                sourceChatTitle: sourceChat?.title,
                sourceProjectName: sourceProject?.name,
                targetProjectID: targetProject.id,
                targetProjectName: targetProject.name,
                targetProjectPath: workingDirectory,
                useWorktree: worktree != nil,
                previousStepBranch: previousWorktreeBranch
            )
        } else {
            fullPrompt = HandoffProposal.resolvedPrompt(prompt: trimmedPrompt, sourceChatID: proposal.sourceChatID,
                                                        sourceChatTitle: sourceChat?.title, sourceProjectName: sourceProject?.name)
        }
        let reservedID = UUID().uuidString
        do {
            let chromeGrant = try await UserChromeControl.shared.grant(chat: reservedID, projectRoot: workingDirectory,
                allowed: state.userChromeEnabled != false && permissions.effective.browser == .appAndUserChrome)
            let mailGrant = try await MailBroker.shared.grant(chat: reservedID, connectors: permissions.effective.connectors, scheduled: false)
            let memoryGrant = initialMemoryGrant(project: targetProject, roleID: resolvedRole.id, scheduled: false)
            noteChatReferences(chatID: reservedID, text: fullPrompt)

            // Point of no return: persist `.launching` immediately before `createSession`. The plan leaves the queue in the same
            // write, so a crash leaves either a claim without a chat or an uncertain launch.
            if let snap = planSnapshot {
                if let queueClaimID, !holdsQueueClaim(queueClaimID, planID: snap.plan.id) {
                    await discardWorktree()
                    await rollbackPreparing()
                    return .rejected
                }
                mutateHandoffPlanControl(for: snap.plan.id) {
                    $0.stepLaunchStates[snap.step.id] = .launching
                    $0.stepBaseSHAs[snap.step.id] = stepBaseSHA
                    $0.leaveQueue()
                }
                try await store.save(state)
            } else if let queueClaimID, !holdsDeferredCardClaim(queueClaimID, proposalID: id) {
                await discardWorktree()
                return .rejected
            }

            let session = try await client.createSession(projectPath: workingDirectory, permissions: permissions,
                                                         model: model, route: route, userChromeGrant: chromeGrant, mailGrant: mailGrant,
                                                         memoryGrant: memoryGrant,
                                                         chatDirectory: initialChatDirectoryArguments(id: reservedID, agent: agent, projectPath: workingDirectory, projectID: targetProject.id, projectName: targetProject.name, permissions: permissions, roleID: resolvedRole.id))
            if deferredSessionModelValidation {
                await refreshModels(agent)
                let postSessionOutcome = validateHandoffModelSelection(
                    agent: agent,
                    model: requestedModel,
                    effort: requestedEffort,
                    project: targetProject.id,
                    allowDeferredSessionDiscovery: false
                )
                switch postSessionOutcome {
                case .valid:
                    let revalidated = resolveValidatedHandoffModelAndEffort(
                        agent: agent,
                        model: normalizedModel,
                        effort: normalizedEffort,
                        project: targetProject.id
                    )
                    model = revalidated.model
                    effort = revalidated.effort
                case .deferredToSession, .invalid:
                    let failure: HandoffModelSelectionFailure = if case .invalid(let reason) = postSessionOutcome {
                        reason
                    } else {
                        .modelsNotLoaded(agentName: agentName(agent))
                    }
                    if let snap = planSnapshot {
                        mutateHandoffPlanControl(for: snap.plan.id) { control in
                            if control.stepLaunchStates[snap.step.id] == .launching {
                                control.stepLaunchStates.removeValue(forKey: snap.step.id)
                            }
                            if isAutoAdvance {
                                control.pausedReason = .targetUnavailable
                                control.pausedDetail = unavailableDetail(failure)
                            }
                        }
                        try? await store.save(state)
                    }
                    if !isAutoAdvance && reportUIError {
                        self.error = failure.localizedDescription
                    }
                    return .rejected
                }
            }
            guard !hasChat(reservedID),
                  ConversationIdentity.appID(for: session.nativeID, in: state, connection: session.connection) == nil else {
                throw ConversationIdentity.invalidStorage
            }
            var chat = Chat(session: session, projectID: targetProject.id, title: trimmedTitle, model: model)
            chat.id = reservedID
            chat.effort = effort
            chat.route = route
            chat.worktree = worktree
            chat.roleID = explicitRole?.id
            chat.roleAddOns = normalizedRoleAddOns
            chat.skipVerifyBuild = effectiveSkipVerifyBuild ? true : nil
            chat.accessMode = explicitRole?.legacyAccessMode
            chat.inheritsProjectAccess = explicitRole == nil
            chat.handoffParentChatID = proposal.sourceChatID
            if launchedByCoordinator { chat.launchedByCoordinator = true }
            if planSnapshot == nil { chat.coordinatorWaveID = proposal.coordinatorWaveID }
            if let snap = planSnapshot {
                chat.handoffPlanRef = HandoffPlanRef(planID: snap.plan.id, stepID: snap.step.id)
                mutateHandoffPlanControl(for: snap.plan.id) { control in
                    control.stepLaunchStates[snap.step.id] = .launched
                    control.stepChatIDs[snap.step.id] = reservedID
                    control.dismissedStepIDs.remove(snap.step.id)
                    // Manual launch after a boundaryCrossing pause resumes auto-advance inside the new (project, role) boundary.
                    if !isAutoAdvance && control.autoAdvanceEnabled && control.pausedReason == .boundaryCrossing {
                        control.pausedReason = nil
                    }
                    // The user started the step in the project's own role.
                    if !launchedByCoordinator && control.pausedReason == .narrowAccessBlocked { control.pausedReason = nil }
                }
            }
            if markWebVisible { chat.webSince = Date() }
            if let projectIndex = state.projects.firstIndex(where: { $0.id == targetProject.id }),
               state.projects[projectIndex].isHidden {
                state.projects[projectIndex].hidden = nil
            }
            state.chats.append(chat)
            // In the same write as the chat, so a launch that waited for a restart never runs twice.
            clearDeferredCoordinatorCardLaunch(id)
            tokenTotals[reservedID] = .zero
            try await store.save(state)
            loadedThreads.insert(reservedID)

            // Consume the proposal file once the new chat is durably saved so it can never launch twice.
            HandoffProposalInbox.remove(id, directory: handoffProposalDirectory)
            await refreshHandoffProposalsAsync()

            ChatEventLog.append(chat: proposal.sourceChatID, kind: "handoff",
                                text: Self.handoffLaunchedEvent + " \(trimmedTitle) (switchboard-chat:\(reservedID)) in \(targetProject.name)")
            ChatEventLog.append(chat: reservedID, kind: "handoff",
                                text: "Started as handoff from switchboard-chat:\(proposal.sourceChatID)")
            // The card held back the check of the turn that prepared it.
            scheduleTurnCheck(proposal.sourceChatID)

            if openAfterLaunch {
                await openChat(chat)
            }
            let localID = (markWebVisible ? "local-user:remote:handoff:" : "local-user:handoff:") + id
            let outcome = await deliver(text: fullPrompt, project: targetProject, threadID: chat.id,
                          localID: localID, selectedModel: model, selectedEffort: effort)
            guard outcome.isAcceptedOrQueued else {
                if let snap = planSnapshot {
                    mutateHandoffPlanControl(for: snap.plan.id) { control in
                        control.stepLaunchStates[snap.step.id] = .uncertain
                        if control.autoAdvanceEnabled {
                            control.pausedReason = !markWebVisible && (normalizedModel != nil || normalizedEffort != nil)
                                ? .targetUnavailable : .uncertainLaunch
                        }
                    }
                    try? await store.save(state)
                }
                return .uncertain
            }
            noteHandoffLaunched(chat: chat.id, proposal: id)
            return .launched(chat)
        } catch {
            if let snap = planSnapshot {
                mutateHandoffPlanControl(for: snap.plan.id) { control in
                    control.stepLaunchStates[snap.step.id] = .uncertain
                    if control.autoAdvanceEnabled { control.pausedReason = .uncertainLaunch }
                }
                try? await store.save(state)
            }
            if reportUIError { self.error = error.localizedDescription }
            return .uncertain
        }
    }
}
