import AgentContract
import AppCore
import Foundation

/// Handoff cards and plans in the coordinator's hands (the decisions on it are in section 4 of the permission model).
/// Every action needs the user's own turn. A launch also needs both switches, a narrow target, quota and a free budget slot.
@MainActor extension WorkspaceModel {
    private typealias Request = CoordinatorChatControlRequest
    private typealias Reply = CoordinatorChatControlReply

    private struct PlanRefusal: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    /// What one action did. `logged` is nil when nothing changed.
    private struct PlanControlResult {
        var status: CoordinatorChatControlReply.Status = .done
        var message: String
        var logged: CoordinatorActionRecord.Kind?
        var ledgerReason: String
        var title: String
        var projectID: UUID?
        var planID: String?
        var stepID: String?
        var launchedChatID: String?
        var summary = ""
        var undo: CoordinatorActionRecord.Undo?
        /// The launched chat has no secrets of its project (`autonomyNoSecrets`).
        var narrowed = false
    }

    // MARK: Entry

    /// Launches that wait in the queue while a restart is pending. Every other launch is refused until the app has restarted.
    private static func waitsForRestart(_ action: Request.Action) -> Bool { [.launchHandoff, .launchPlan, .queuePlan].contains(action) }

    /// `answerChatControl` has checked the coordinator, its token, the expiry and that the turn is known.
    func answerPlanControl(_ request: CoordinatorChatControlRequest, turn: CoordinatorTurn) async -> CoordinatorChatControlReply {
        let reason = request.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let launches = switch request.action {
        case .launchHandoff, .launchPlan, .advancePlanStep, .queuePlan: true
        case .setPlanAutoAdvance: request.enabled == true
        default: false
        }
        do {
            guard turn.trigger == .user else { throw PlanRefusal(Self.coordinatorTriggerRefusal) }
            guard !reason.isEmpty, reason.utf8.count <= Request.maximumReasonBytes else {
                throw PlanRefusal(L10n.text("Укажи короткую причину действия.", "Give a short reason for the action."))
            }
            let waitsForRestart = Self.waitsForRestart(request.action)
            try checkPlanAuthority(turn, launches: launches, waitsForRestart: waitsForRestart)
            await refreshHandoffPlansAsync()
            await refreshHandoffProposalsAsync()
            try checkPlanAuthority(turn, launches: launches, waitsForRestart: waitsForRestart)
            let result = switch request.action {
            case .launchHandoff: try await launchCardFromCoordinator(request, turn: turn)
            case .launchPlan: try await launchPlanFromCoordinator(request, turn: turn)
            case .advancePlanStep: try await advancePlanFromCoordinator(request, turn: turn)
            case .pausePlan: try await pausePlanFromCoordinator(request, turn: turn)
            case .resumePlan: try await resumePlanFromCoordinator(request, turn: turn)
            case .setPlanAutoAdvance: try await setAutoAdvanceFromCoordinator(request, turn: turn)
            case .appendPlanStep: try await appendStepFromCoordinator(request, turn: turn)
            case .updatePlanStep: try await updateStepFromCoordinator(request, turn: turn)
            case .queuePlan: try await queuePlanFromCoordinator(request, turn: turn)
            case .dequeuePlan: try dequeuePlanFromCoordinator(request)
            case .sendMessage, .stop, .continueChat, .setModel, .listPendingAccess, .decideAccess: throw PlanRefusal(Self.coordinatorTriggerRefusal)
            }
            return finishPlanControl(request, result, turn: turn, reason: reason)
        } catch {
            let message = (error as? PlanRefusal)?.message ?? error.localizedDescription
            recordPlanDecision(tool: request.action.rawValue, reason: "coordinatorLaunchRefused", target: request.planID ?? request.proposalID, allowed: false,
                               projectID: nil, requestID: request.id, turnID: turn.turnID)
            return Reply(id: request.id, status: .refused, message: message)
        }
    }

    private func finishPlanControl(_ request: Request, _ result: PlanControlResult, turn: CoordinatorTurn, reason: String) -> Reply {
        let outcome: CoordinatorActionRecord.Outcome? = switch result.status {
        case .done: .done
        case .queued: .queued
        case .failed: .failed
        case .uncertain: .uncertain
        case .unchanged, .refused: nil
        }
        recordPlanDecision(tool: request.action.rawValue, reason: result.ledgerReason, target: result.planID ?? request.proposalID, allowed: true,
                           outcome: ledgerOutcome(outcome ?? .done), projectID: result.projectID, requestID: request.id, turnID: turn.turnID)
        if result.narrowed {
            recordNarrowLaunch(tool: request.action.rawValue, target: launchTarget(planID: result.planID, stepID: result.stepID) ?? request.proposalID,
                               outcome: ledgerOutcome(outcome ?? .done), projectID: result.projectID, requestID: request.id, turnID: turn.turnID)
        }
        if let kind = result.logged, let outcome {
            logPlanAction(id: request.id, kind: kind, mode: .userRequested, outcome: outcome, planID: result.planID, chatID: result.launchedChatID,
                          title: result.title, projectID: result.projectID, summary: result.summary, reason: reason, undo: result.undo)
        }
        var reply = Reply(id: request.id, status: result.status, message: result.message, title: result.title, project: result.projectID.flatMap { project($0)?.name })
        reply.launchedChatID = result.launchedChatID
        reply.planID = result.planID
        reply.stepID = result.stepID
        reply.autoAdvanceEnabled = result.planID.map {
            let control = handoffPlanControl(for: $0)
            // A queued plan always has a pause of the queue; what counts is whether auto-advance was asked for.
            guard control.queueState != nil else { return control.autoAdvanceEnabled && control.pausedReason == nil }
            return control.autoAdvanceEnabled && control.queuedAutoAdvance == true && control.isQuietlyQueued
        }
        return reply
    }

    // MARK: Guardrails

    /// Repeated after every wait: the turn, the switches or a restart may have changed meanwhile.
    /// With `waitsForRestart` the caller puts the launch in the queue while a restart is pending.
    private func checkPlanAuthority(_ turn: CoordinatorTurn, launches: Bool, waitsForRestart: Bool = false) throws {
        guard !shuttingDown, let active = coordinator.activeTurn, active.nonce == turn.nonce, active.trigger == .user else {
            throw PlanRefusal(L10n.text("Ход координатора уже закончился. Ничего не запущено.", "The coordinator's turn has already ended. Nothing was launched."))
        }
        guard launches else { return }
        guard state.coordinatorMayLaunch else {
            throw PlanRefusal(L10n.text("Координатор может запускать задачи, только когда в Обзоре включены «Автономия» и «Запуск задач». Включить их может только пользователь.",
                                        "The coordinator can launch tasks only while Autonomy and Launch tasks are on in Overview. Only the user can turn them on."))
        }
        guard waitsForRestart || !isRestartPending else { throw PlanRefusal(HandoffPlanPauseReason.restartPending.localizedDescription()) }
    }

    /// The rights of a chat that the coordinator starts.
    private struct LaunchAccess: Equatable {
        /// `autonomyNoSecrets`; nil for the project's own role.
        var roleID: String?
        var roleAddOns: [String]?
        /// What the narrowed chat does not have, for the reply; nil for the project's own role.
        var disclosure: String?
        /// The agent's limits were unknown at the check.
        var hasUnknownQuota = false
    }

    /// The rights for a chat the coordinator starts in this project with these settings. Throws the reason when it may start
    /// none; an unknown value refuses. A project with Keychain secrets gets a chat without them (`autonomyNoSecrets`).
    private func launchAccess(projectID: UUID, agent: AgentConnectionID, model: String?, effort: String?, roleAddOns: [String]?,
                              step: HandoffPlanStep?) throws -> LaunchAccess {
        guard let target = state.projects.first(where: { $0.id == projectID && !$0.isRemoved }) else {
            throw PlanRefusal(L10n.text("Целевой проект не найден.", "The target project was not found."))
        }
        func only(_ russian: String, _ english: String) -> PlanRefusal {
            PlanRefusal(L10n.text("Координатор не запускает задачи в проекте «\(target.name)»: \(russian). Запустить может только пользователь.",
                                  "The coordinator does not launch tasks in \"\(target.name)\": \(english). Only the user can launch it."))
        }
        // SSH is chat-only: it neither reaches the launch nor counts as a secret that narrows it.
        let roleAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(roleAddOns)
        let own = handoffStepRole(nil, in: target, roleAddOns: roleAddOns)
        guard !own.isUnrestricted, !own.profile.effective.isUnrestricted else { throw only("роль без ограничений", "its role has no limits") }
        var access = LaunchAccess(roleAddOns: roleAddOns)
        var probe = Chat(session: AgentSessionReference(connection: agent, nativeID: "coordinator-launch-check"), projectID: target.id, title: "", model: model ?? "")
        if (target.keychainItems ?? []).isEmpty, (target.proxyCredentials ?? []).isEmpty {
            let addOns = roleAddOns.map { Set($0.compactMap(RoleAddOn.init(rawValue:))) } ?? Self.projectAddOns(target)
            guard !addOns.contains(.userChrome), own.profile.effective.browser != .appAndUserChrome else {
                throw only("доступен Chrome пользователя", "it can use the user's Chrome")
            }
            guard !addOns.contains(.mail), own.profile.effective.connectors == .off else {
                throw only("доступны почта или коннекторы", "it can use mail or connectors")
            }
            probe.inheritsProjectAccess = true
        } else {
            // The narrowed role is unreadable when the project's own one is in audit mode, unknown or unreadable.
            guard handoffStepRole(AgentRoleID.autonomyNoSecrets, in: target).profile != AgentRole.unreadableProfile else {
                throw only("его роль нельзя сузить до запуска без секретов", "its role cannot be narrowed to a run without secrets")
            }
            guard (step?.requiredKeychainItems ?? []).isEmpty, (step?.requiredExtraRoots ?? []).isEmpty, step?.requiredDevEnvFiles != true else {
                throw only("шагу нужны секреты, внешние папки или файлы .env, а координатор запускает здесь только без них",
                           "the step needs secrets, outside folders or .env files, and the coordinator launches here only without them")
            }
            var shown = target
            if let roleAddOns { shown.chatRoleAddOns = roleAddOns }
            access = LaunchAccess(roleID: AgentRoleID.autonomyNoSecrets, roleAddOns: [], disclosure: AgentRole.noSecretsStrippedSummary(for: shown, catalog: roleCatalog))
            probe.roleID = access.roleID
            probe.inheritsProjectAccess = false
        }
        probe.roleAddOns = access.roleAddOns
        guard target.commandSandbox != false, runsUnderExternalBoundary(probe) else {
            throw only("команды не изолированы песочницей", "its commands are not confined by the sandbox")
        }
        if let issue = handoffSelectionIssue(agent: agent, model: model, effort: effort, project: target.id, allowsConnectOnLaunch: true) {
            throw PlanRefusal(issue.localizedDescription)
        }
        return access
    }

    func launchModel(_ agent: AgentConnectionID, _ model: String?, projectID: UUID) -> String? {
        model ?? HandoffPlanAutoAdvance.normalizedSelection(resolvedDefaultModel(agent, project: projectID))
    }

    private static var unknownQuotaWarning: String {
        L10n.text(" Внимание: лимиты агента неизвестны, поэтому остаток не проверен.", " Warning: the agent's limits are unknown, so the quota left was not checked.")
    }

    /// Agents that work without the user now, apart from the launch being checked.
    func autonomousSlotsInUse(excluding own: HandoffPlanRef? = nil, cardID: String? = nil, backlogRun: UUID? = nil) -> Int {
        // The user leads a backlog chat from the first own message on.
        let busy = Set(busyChatIDs).union(backgroundWorkChatIDs).filter { id in chat(id).map { $0.autonomyBacklogItemKey == nil && !$0.isBatchIntegrator || $0.userJoined != true } ?? true }
        return AutonomyConcurrencyPolicy.liveSlotCount(state: state, busyChatIDs: busy, excluding: own,
                                                       activeBacklogRuns: autonomyBacklogExecutor.slotRuns.filter { $0.runID != backlogRun })
            + coordinatorAutomation.launchingCards.count { $0 != cardID }
    }

    /// `AutonomyLaunchGate` with what the app knows now. Only a refusal leaves a trace: its ledger row.
    /// `reserved` says that this step or card already holds its slot.
    func autonomyLaunchDecision(_ entryPoint: AutonomyLaunchEntryPoint, approved: HandoffPlanApprovedStep, projectID: UUID, cardID: String,
                                        plan: HandoffPlan?, step: HandoffPlanStep?, reserved: Bool) async -> AutonomyLaunchGate.Decision {
        let ref = plan.flatMap { plan in step.map { HandoffPlanRef(planID: plan.id.lowercased(), stepID: $0.id.lowercased()) } }
        var attempts: Int? = 0
        if let ref { attempts = try? await autonomyIntake.ledger.launchAttemptCount(planID: ref.planID, stepID: ref.stepID) }
        let unknownLaunches = try? await autonomyIntake.ledger.unknownQuotaLaunches(), clock = coordinatorAutomation.clock
        await loadQuotaMemory()
        let isVisualTask = approved.routingMode == .autoQuota && VisualTaskRouting.matches(
            title: step?.title ?? plan?.title ?? "",
            details: step?.prompt
        )
        let order = VisualTaskRouting.providerOrder(
            base: AutonomyQuotaRouter.order(state.autonomyProviderOrder),
            settings: state.resolvedVisualTaskRouting,
            matchesVisualTask: isVisualTask
        )
        let decision = await AutonomyLaunchGate.evaluate(
            entryPoint, step: approved, order: order, now: clock(),
            conditions: {
                // Before a restart for an autonomous change no slot is free; a launch that the user asks for goes on.
                let isDraining = entryPoint != .coordinator && autonomyDeployment.isDrainingForAutonomousRestart
                return .init(state: state, liveSlots: isDraining ? .max : autonomousSlotsInUse(excluding: reserved ? ref : nil, cardID: cardID), realAttempts: attempts,
                             unknownQuotaLaunches: unknownLaunches, maxWorkerCeiling: tierMaxWorkers)
            },
            access: { agent, model in
                // The project may have gained secrets since the approval, so its rights are found again, not only the role.
                guard let target = project(projectID), let support = agentState(agent).descriptor?.permissions,
                      let access = try? launchAccess(projectID: projectID, agent: agent, model: model, effort: approved.effort, roleAddOns: approved.roleAddOns, step: step)
                else { return nil }
                let role = handoffStepRole(access.roleID, in: target, roleAddOns: access.roleAddOns)
                return .init(role: role.role, baseRoleID: role.baseRoleID, profile: role.profile, runsUnderExternalBoundary: true, permissions: support)
            },
            quota: { coordinatorQuota($0, model: launchModel($0, $1, projectID: projectID), now: clock()) },
            refreshQuota: { await self.freshCoordinatorQuota($0, model: self.launchModel($0, $1, projectID: projectID), now: clock()) })
        if let reason = decision.ledgerReason, let refusal = decision.refusal {
            recordPlanDecision(tool: "autonomy_launch", reason: reason, target: "\(refusal) " + (ref.map { "\($0.planID):\($0.stepID)" } ?? cardID), allowed: false,
                               projectID: projectID, requestID: UUID().uuidString, turnID: entryPoint == .coordinator ? coordinator.activeTurn?.turnID : nil, source: "autonomy")
        }
        return decision
    }

    /// The last check of a launch that the user does not make, right before its work starts: takes one launch from the budget
    /// and counts the attempt. Returns why it may not start; a refusal of the gate costs nothing.
    func admitAutonomousLaunch(_ entryPoint: AutonomyLaunchEntryPoint, approved: HandoffPlanApprovedStep, projectID: UUID, cardID: String,
                               plan: HandoffPlan?, step: HandoffPlanStep?) async -> AutonomyLaunchGate.Refusal? {
        let decision = await autonomyLaunchDecision(entryPoint, approved: approved, projectID: projectID, cardID: cardID, plan: plan, step: step, reserved: true)
        if let refusal = decision.refusal { return refusal }
        // The caller starts the approved agent; another route of an `autoQuota` step is not what the gate allowed for it.
        guard decision.route?.agent == approved.agent, decision.route?.model == approved.model else { return .noApprovedRoute }
        if decision.hasUnknownQuota, entryPoint != .coordinator {
            guard await consumeUnknownQuotaLaunch(approved.agent, model: launchModel(approved.agent, approved.model, projectID: projectID)) else { return .quotaUnknown }
        }
        let now = coordinatorAutomation.clock()
        guard entryPoint == .coordinator ? consumeCoordinatorBudget(.taskLaunch, now: now) : consumeAutonomyQueueBudget(now: now) else { return .budgetSpent }
        if let plan, let step {
            do { try await autonomyIntake.ledger.recordRealLaunchAttempt(planID: plan.id, stepID: step.id) } catch {
                AppLog.lifecycle.error("Launch attempt of plan \(plan.id, privacy: .public) was not counted, so it did not start: \(error.localizedDescription, privacy: .public)")
                return .attemptsSpent
            }
        }
        return nil
    }

    /// The pause of a managed plan after a refusal of the gate.
    static func handoffPlanPause(for refusal: AutonomyLaunchGate.Refusal) -> (reason: HandoffPlanPauseReason, detail: String?) {
        switch refusal {
        case .mandateOff: (.coordinatorMandatePaused, nil)
        case .roleChanged: (.roleChanged, nil)
        // The plan queue resumes these by itself.
        case .quotaLow, .quotaUnknown: (.queuedQuotaWait, nil)
        case .noFreeSlot: (.queuedCapacityWait, nil)
        default: (.coordinatorGuardrailBlocked, refusal.localizedDescription())
        }
    }

    private func approvedLaunch(projectID: UUID, selection: (agent: AgentConnectionID, model: String?, effort: String?), access: LaunchAccess) throws -> HandoffPlanApprovedStep {
        guard let target = project(projectID) else { throw PlanRefusal(L10n.text("Целевой проект не найден.", "The target project was not found.")) }
        let role = handoffStepRole(access.roleID, in: target, roleAddOns: access.roleAddOns)
        return HandoffPlanApprovedStep(agent: selection.agent, roleID: access.roleID, effectiveRoleID: role.role.id, model: selection.model, effort: selection.effort,
                                       roleAddOns: access.roleAddOns, roleProfileDigest: role.profileDigest, baseRoleID: role.baseRoleID, digest: "")
    }

    /// Every check of a launch at the user's request. The launch itself asks the gate again with its slot reserved.
    private func checkLaunch(projectID: UUID, selection: (agent: AgentConnectionID, model: String?, effort: String?), roleAddOns: [String]?, cardID: String,
                             plan: HandoffPlan? = nil, step: HandoffPlanStep? = nil, turn: CoordinatorTurn, waitsForRestart: Bool = false) async throws -> LaunchAccess {
        func currentAccess() throws -> LaunchAccess {
            try launchAccess(projectID: projectID, agent: selection.agent, model: selection.model, effort: selection.effort, roleAddOns: roleAddOns, step: step)
        }
        var access = try currentAccess()
        let approved = try approvedLaunch(projectID: projectID, selection: selection, access: access)
        let decision = await autonomyLaunchDecision(.coordinator, approved: approved, projectID: projectID, cardID: cardID, plan: plan, step: step, reserved: false)
        try checkPlanAuthority(turn, launches: true, waitsForRestart: waitsForRestart)
        if let refusal = decision.refusal { throw PlanRefusal(refusal.localizedDescription()) }
        guard try currentAccess() == access else { throw PlanRefusal(AutonomyLaunchGate.Refusal.roleChanged.localizedDescription()) }
        access.hasUnknownQuota = decision.hasUnknownQuota
        return access
    }

    /// The checks of a step that may launch later by itself. Slots, budgets and attempts count only at its launch, and the quota
    /// of a queued plan too. Returns whether the limits of its agent are unknown.
    private func checkFutureLaunch(_ step: HandoffPlanStep, config: ResolvedHandoffStepConfig, turn: CoordinatorTurn, checksQuota: Bool = true,
                                   waitsForRestart: Bool = false) async throws -> Bool {
        func check() throws {
            _ = try launchAccess(projectID: step.targetProjectID, agent: config.agent, model: config.model, effort: config.effort, roleAddOns: config.roleAddOns, step: step)
        }
        try check()
        guard checksQuota else { return false }
        let model = launchModel(config.agent, config.model, projectID: step.targetProjectID)
        let quota = await freshCoordinatorQuota(config.agent, model: model, now: coordinatorAutomation.clock())
        if case .low = quota { throw PlanRefusal(AutonomyLaunchGate.Refusal.quotaLow.localizedDescription()) }
        try checkPlanAuthority(turn, launches: true, waitsForRestart: waitsForRestart)
        try check()
        return quota == .unknown
    }

    /// Why a plan the coordinator manages may not launch its next step now; nil when it may.
    func coordinatorAutoAdvanceBlock(plan: HandoffPlan, step: HandoffPlanStep) async -> (reason: HandoffPlanPauseReason, detail: String?)? {
        guard state.coordinatorMayLaunch else { return (.coordinatorMandatePaused, nil) }
        let key = step.id.lowercased(), control = handoffPlanControl(for: plan.id)
        if planQueue.mustYield(plan.id, in: step.targetProjectID) { return (.yieldedToUser, nil) }
        // Without an approval the plan pauses at the check of its digests.
        guard let approved = control.approvedSteps[key] ?? control.approvedSteps[step.id] else { return nil }
        do {
            _ = try launchAccess(projectID: step.targetProjectID, agent: approved.agent, model: approved.model, effort: approved.effort, roleAddOns: approved.roleAddOns, step: step)
        } catch { return (.coordinatorGuardrailBlocked, (error as? PlanRefusal)?.message) }
        let decision = await autonomyLaunchDecision(.coordinatorManagedAutoAdvance, approved: approved, projectID: step.targetProjectID,
                                                    cardID: HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step.id), plan: plan, step: step, reserved: false)
        return decision.refusal.map(Self.handoffPlanPause)
    }

    /// The user turned a switch off: nothing the coordinator set up launches any more. A queued plan keeps its place, and a wait
    /// for quota or a slot ends. A card that waits for a restart stays for the user.
    func pauseCoordinatorManagedPlans() {
        if state.deferredCoordinatorCardLaunches != nil { state.deferredCoordinatorCardLaunches = nil; persist() }
        for (planID, control) in state.handoffPlanControls ?? [:]
        where control.autoAdvanceEnabled && control.coordinatorManagedAutoAdvance == true && (control.pausedReason == nil || control.isQuietlyQueued) && !control.isWithdrawn && control.finishedAt == nil {
            pauseHandoffPlanAutoAdvance(planID: planID, reason: .coordinatorMandatePaused)
        }
        mobileRemote.requestPublication(immediate: true)
    }

    // MARK: Plan lookup

    private func controlledPlan(_ request: Request) throws -> HandoffPlan {
        guard let id = request.planID.flatMap(HandoffPlan.normalizedUUID),
              let plan = HandoffPlanStore.load(id: id, projects: state.projects, directory: handoffPlansDirectory) else {
            throw PlanRefusal(L10n.text("Плана с таким ID нет.", "No plan has this ID."))
        }
        let control = handoffPlanControl(for: plan.id)
        guard !control.isWithdrawn, plan.unhandledReplacement(control: control) == nil else {
            throw PlanRefusal(L10n.text("План отменён, закрыт или заменён.", "The plan is cancelled, closed or replaced."))
        }
        guard control.finishedAt == nil, !plan.isFinished(control: control) else { throw PlanRefusal(L10n.text("План уже завершён.", "The plan is already finished.")) }
        return plan
    }

    private func isFinishedStep(_ step: HandoffPlanStep, _ control: HandoffPlanControl) -> Bool {
        let key = step.id.lowercased()
        return step.status == .completed || control.manualStepCompletions[key] != nil || control.manualStepCompletions[step.id] != nil
            || control.skippedStepIDs.contains(key) || control.skippedStepIDs.contains(step.id)
    }

    func isStartedStep(_ step: HandoffPlanStep, of plan: HandoffPlan) -> Bool {
        let key = step.id.lowercased(), control = handoffPlanControl(for: plan.id)
        return control.stepLaunchStates[key] != nil || control.stepChatIDs[key] != nil || step.status == .completed || control.manualStepCompletions[key] != nil
            || state.chats.contains { $0.handoffPlanRef == HandoffPlanRef(planID: plan.id.lowercased(), stepID: key) }
    }

    private func firstUnfinishedStep(of plan: HandoffPlan) throws -> Int {
        let control = handoffPlanControl(for: plan.id)
        guard let index = plan.steps.firstIndex(where: { !isFinishedStep($0, control) }) else {
            throw PlanRefusal(L10n.text("План уже завершён.", "The plan is already finished."))
        }
        return index
    }

    func stepChat(_ step: HandoffPlanStep, of plan: HandoffPlan) -> Chat? {
        let key = step.id.lowercased()
        return (handoffPlanControl(for: plan.id).stepChatIDs[key] ?? step.completedByChatID).flatMap { chat($0) }
            ?? state.chats.first { $0.handoffPlanRef == HandoffPlanRef(planID: plan.id.lowercased(), stepID: key) }
    }

    /// The chat of the step that runs or waits now.
    private func activeStepChat(of plan: HandoffPlan) throws -> Chat {
        let step = plan.steps[try firstUnfinishedStep(of: plan)]
        guard isStartedStep(step, of: plan), let chat = stepChat(step, of: plan), !chat.isArchived else {
            throw PlanRefusal(L10n.text("У плана нет начатого шага с открытым чатом.", "The plan has no started step with an open chat."))
        }
        return chat
    }

    // MARK: Launch

    private func launchCardFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        guard let id = request.proposalID, let card = handoffProposals.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }) else {
            throw PlanRefusal(L10n.text("Такой открытой карточки нет: её запустили, закрыли или заменили.", "No open card has this ID: it was launched, closed or replaced."))
        }
        guard !card.isPlanStep else {
            throw PlanRefusal(L10n.text("Это шаг плана. Используй `launch_plan` или `advance_plan_step`.", "This card is a plan step. Use `launch_plan` or `advance_plan_step`."))
        }
        if deferredCoordinatorCardLaunch(card.id)?.claimID != nil {
            return PlanControlResult(status: .unchanged, message: L10n.text("Приложение уже запускает эту карточку.", "The app is already launching this card."),
                                     ledgerReason: "coordinatorLaunchHandoff", title: card.title, projectID: card.targetProjectID)
        }
        var selection = resolvedHandoffProposalSelection(for: card)
        let model = HandoffPlanAutoAdvance.normalizedSelection(request.model), effort = HandoffPlanAutoAdvance.normalizedSelection(request.effort)
        if model != nil || effort != nil {
            selection = resolveSuggestedHandoffSelection(model: model ?? selection.model, effort: effort, project: card.targetProjectID,
                                                         fallbackAgent: selection.agent, allowsConnectOnLaunch: true)
        }
        if let issue = selection.issue { throw PlanRefusal(issue.localizedDescription) }
        let chosen = (agent: selection.agent, model: selection.model, effort: selection.effort)
        // Quota, slots and budget count at the launch after the restart.
        let access = isRestartPending
            ? try launchAccess(projectID: card.targetProjectID, agent: chosen.agent, model: chosen.model, effort: chosen.effort, roleAddOns: nil, step: nil)
            : try await checkLaunch(projectID: card.targetProjectID, selection: chosen, roleAddOns: nil, cardID: card.id, turn: turn, waitsForRestart: true)
        guard handoffProposals.contains(card) else {
            throw PlanRefusal(L10n.text("Карточка изменилась за время проверки. Ничего не запущено.", "The card changed during the check. Nothing was launched."))
        }
        if isRestartPending { return try deferCard(card, approved: approvedLaunch(projectID: card.targetProjectID, selection: chosen, access: access), access: access) }
        let outcome = await launchHandoffProposalOutcome(
            card.id, projectID: card.targetProjectID, agent: selection.agent, roleID: access.roleID, model: selection.model, effort: selection.effort,
            roleAddOns: access.roleAddOns, title: card.title, prompt: card.prompt, useWorktree: card.useWorktree == true, openAfterLaunch: false, markWebVisible: false,
            reportUIError: false, launchedByCoordinator: true)
        return launchResult(outcome, kind: .launchHandoff, reason: "coordinatorLaunchHandoff", title: card.title, projectID: card.targetProjectID, summary: card.title,
                            access: access)
    }

    /// Keeps the launch until the restart is over. A repeated call adds nothing; one with another model replaces the first.
    private func deferCard(_ card: HandoffProposal, approved: HandoffPlanApprovedStep, access: LaunchAccess) -> PlanControlResult {
        let entry = DeferredCoordinatorCardLaunch(card: card, approved: approved, queuedAt: Date()), old = deferredCoordinatorCardLaunch(card.id)
        var result = PlanControlResult(status: .queued, message: L10n.text("Ожидается перезапуск Switchboard. Карточка в очереди: приложение само запустит её один раз после перезапуска. Не повторяй вызов.",
                                                                          "A restart of Switchboard is pending. The card is queued: the app launches it once by itself after the restart. Do not repeat the call."),
                                       logged: .launchHandoff, ledgerReason: "coordinatorLaunchHandoff", title: card.title, projectID: card.targetProjectID, summary: card.title)
        if let old, old.approved == entry.approved, old.cardDigest == entry.cardDigest {
            result.status = .unchanged; result.logged = nil
            result.message = L10n.text("Карточка уже в очереди и запустится после перезапуска Switchboard.", "The card is already queued and launches after the restart of Switchboard.")
        } else {
            state.deferredCoordinatorCardLaunches = (state.deferredCoordinatorCardLaunches ?? []).filter { $0.proposalID != card.id } + [entry]
            persist()
        }
        result.message += Self.narrowNote(access)
        return result
    }

    /// What a chat without the project's secrets does not have; empty for the project's own role.
    private static func narrowNote(_ access: LaunchAccess?) -> String {
        guard access?.roleID == AgentRoleID.autonomyNoSecrets else { return "" }
        return " " + L10n.text("Чат работает в роли `autonomy-no-secrets`, без секретов проекта.", "The chat has the role `autonomy-no-secrets`, without the project's secrets.")
            + (access?.disclosure.map { " " + $0 } ?? "")
    }

    private func launchResult(_ outcome: HandoffLaunchOutcome, kind: CoordinatorActionRecord.Kind, reason: String, title: String, projectID: UUID,
                              planID: String? = nil, stepID: String? = nil, summary: String, access: LaunchAccess? = nil) -> PlanControlResult {
        var result = PlanControlResult(message: "", logged: kind, ledgerReason: reason, title: title, projectID: projectID, planID: planID, stepID: stepID, summary: summary)
        switch outcome {
        case .launched(let chat):
            result.launchedChatID = chat.id
            result.message = L10n.text("Задача запущена в новом чате.", "The task was launched in a new chat.")
        case .rejected:
            result.status = .failed
            result.message = L10n.text("Запуск не состоялся: карточка, агент, доступ или режим координатора изменились. Чат не создан.",
                                       "The launch did not happen: the card, the agent, the access or the coordinator's switches changed. No chat was created.")
        case .uncertain:
            result.status = .uncertain
            result.message = L10n.text("Запуск не подтверждён. Проверь список чатов и не повторяй вызов.", "The launch is not confirmed. Check the chat list and do not repeat the call.")
        }
        if result.status != .failed, access?.roleID == AgentRoleID.autonomyNoSecrets {
            result.narrowed = true
            result.message += Self.narrowNote(access)
        }
        if result.status != .failed, access?.hasUnknownQuota == true { result.message += Self.unknownQuotaWarning }
        if let planID, let paused = handoffPlanControl(for: planID).pausedReason {
            result.message += " " + L10n.text("Автозапуск на паузе: ", "Auto-advance is paused: ") + paused.localizedDescription()
        }
        return result
    }

    private func stepConfig(_ step: HandoffPlanStep, of plan: HandoffPlan) throws -> ResolvedHandoffStepConfig {
        let config = resolvedHandoffStepConfig(for: step, control: handoffPlanControl(for: plan.id), allowsConnectOnLaunch: true)
        if let issue = config.issue { throw PlanRefusal(issue.localizedDescription) }
        return config
    }

    func isDismissed(_ step: HandoffPlanStep, of plan: HandoffPlan) -> Bool {
        let dismissed = handoffPlanControl(for: plan.id).dismissedStepIDs
        return dismissed.contains(step.id.lowercased()) || dismissed.contains(step.id)
    }

    /// Nothing about the unstarted step stands against its launch. A closed card does not: every caller is the user's own
    /// request, which brings it back (`restoreDismissed`).
    private func checkUnstartedStep(_ index: Int, of plan: HandoffPlan) throws {
        let step = plan.steps[index]
        guard !isStartedStep(step, of: plan), !plan.steps[(index + 1)...].contains(where: { isStartedStep($0, of: plan) }) else {
            throw PlanRefusal(L10n.text("Этот или более поздний шаг уже запущен.", "This step or a later one has already started."))
        }
    }

    /// Brings back those of the steps whose cards the user closed, because the user now asks for the launch. Call it after the
    /// last check, with no wait between. Returns the sentence for the reply; empty when none was closed.
    private func restoreDismissed(_ steps: [HandoffPlanStep], of plan: HandoffPlan, request: Request, turn: CoordinatorTurn) throws -> String {
        let closed = steps.filter { isDismissed($0, of: plan) }
        guard !closed.isEmpty else { return "" }
        try checkPlanAuthority(turn, launches: true, waitsForRestart: Self.waitsForRestart(request.action))
        let now = Date()
        mutateHandoffPlanControl(for: plan.id) { control in
            for step in closed {
                control.dismissedStepIDs.remove(step.id.lowercased()); control.dismissedStepIDs.remove(step.id)
                control.dismissedRestoredAt[step.id.lowercased()] = now
            }
        }
        persist()
        for step in closed {
            recordPlanDecision(tool: request.action.rawValue, reason: AgentCapabilityRecord.Reason.coordinatorRestoreDismissedStep,
                               target: launchTarget(planID: plan.id, stepID: step.id.lowercased()), allowed: true, outcome: .succeeded,
                               projectID: step.targetProjectID, requestID: request.id, turnID: turn.turnID)
        }
        let names = closed.map { "\($0.title) (`\($0.id)`)" }.joined(separator: ", ")
        return L10n.text(" Возвращены закрытые карточки шагов: \(names).", " Closed step cards were brought back: \(names).")
    }

    /// Without `auto_advance` in the call the user's request runs the whole plan; any other call keeps what the plan has.
    static func resolvedAutoAdvance(_ requested: Bool?, trigger: CoordinatorTurnTrigger, control: HandoffPlanControl) -> Bool {
        requested ?? (trigger == .user ? true : control.queueState != nil ? control.queuedAutoAdvance == true : control.autoAdvanceEnabled)
    }

    /// Launches a step after all checks. No wait may stand between the last check and this call.
    private func launchStep(_ index: Int, of plan: HandoffPlan, config: ResolvedHandoffStepConfig, access: LaunchAccess, sourceChatID: String?,
                            kind: CoordinatorActionRecord.Kind, reason: String) async throws -> PlanControlResult {
        let step = plan.steps[index]
        let cardID = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step.id)
        if !handoffProposals.contains(where: { $0.id == cardID }) { restoreHandoffPlanStep(planID: plan.id, stepID: step.id, sourceChatID: sourceChatID) }
        guard let card = handoffProposals.first(where: { $0.id == cardID }), HandoffPlanAutoAdvance.proposalMatchesStep(card, step: step, planID: plan.id) else {
            throw PlanRefusal(L10n.text("Карточка шага отсутствует или не совпадает с планом. Проверить её может только пользователь.",
                                        "The step's card is missing or differs from the plan. Only the user can review it."))
        }
        let outcome = await launchHandoffProposalOutcome(
            card.id, projectID: step.targetProjectID, agent: config.agent, roleID: access.roleID, model: config.model, effort: config.effort, roleAddOns: access.roleAddOns,
            skipVerifyBuild: config.skipVerifyBuild, title: String(step.title.prefix(HandoffProposal.maximumTitleLength)), prompt: step.prompt,
            useWorktree: step.useWorktree, openAfterLaunch: false, markWebVisible: false, reportUIError: false, launchedByCoordinator: true)
        return launchResult(outcome, kind: kind, reason: reason, title: plan.title, projectID: step.targetProjectID, planID: plan.id, stepID: step.id, summary: step.title,
                            access: access)
    }

    private func launchPlanFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        let plan = try controlledPlan(request), index = try firstUnfinishedStep(of: plan), step = plan.steps[index]
        guard !plan.steps.contains(where: { isStartedStep($0, of: plan) }) else {
            throw PlanRefusal(L10n.text("План уже начат. Следующий шаг запускает `advance_plan_step`.", "The plan has already started. `advance_plan_step` launches its next step."))
        }
        let control = handoffPlanControl(for: plan.id)
        if let place = control.queuePlace, control.isQuietlyQueued, place.afterPlanID == nil, place.afterChatID == nil, request.autoAdvance ?? place.autoAdvance == place.autoAdvance {
            return PlanControlResult(status: .unchanged, message: L10n.text("План уже в очереди и запустится сам.", "The plan is already queued and starts by itself."),
                                     ledgerReason: AgentCapabilityRecord.Reason.coordinatorQueuePlan, title: plan.title, projectID: step.targetProjectID, planID: plan.id)
        }
        guard control.queueState == nil else { throw PlanRefusal(Self.planQueuedRefusal) }
        try checkUnstartedStep(index, of: plan)
        if isRestartPending { return try await queuePlanForRestart(plan, request: request, turn: turn) }
        let config = try stepConfig(step, of: plan)
        let access = try await checkLaunch(projectID: step.targetProjectID, selection: (config.agent, config.model, config.effort), roleAddOns: config.roleAddOns,
                                           cardID: HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step.id), plan: plan, step: step, turn: turn,
                                           waitsForRestart: true)
        let autoAdvance = Self.resolvedAutoAdvance(request.autoAdvance, trigger: turn.trigger, control: control)
        let enables = autoAdvance && !handoffPlanControl(for: plan.id).autoAdvanceEnabled
        var hasUnknownQuota = false
        if enables {
            do { hasUnknownQuota = try await enableManagedAutoAdvance(plan, turn: turn, waitsForRestart: true) } catch let refusal as PlanRefusal where request.autoAdvance == nil {
                throw PlanRefusal(refusal.message + L10n.text(" Только первый шаг запускает `auto_advance: false`, если пользователь этого хочет.",
                                                              " `auto_advance: false` launches only the first step, if the user wants that."))
            }
        }
        do {
            guard try controlledPlan(request) == plan else { throw PlanRefusal(Self.planChangedRefusal) }
            try checkUnstartedStep(index, of: plan)
            // The restart was requested during the checks.
            if isRestartPending { return try await queuePlanForRestart(plan, request: request, turn: turn) }
            let restored = try restoreDismissed(remainingStepsForAutoAdvanceReview(plan: plan), of: plan, request: request, turn: turn)
            var result = try await launchStep(index, of: plan, config: config, access: access, sourceChatID: nil, kind: .launchPlan, reason: "coordinatorLaunchPlan")
            if enables {
                if result.status == .failed { disableHandoffPlanAutoAdvance(planID: plan.id) } else { result.undo = .disablePlanAutoAdvance(plan.id) }
            } else if !autoAdvance, result.status != .failed, handoffPlanControl(for: plan.id).autoAdvanceEnabled {
                disableHandoffPlanAutoAdvance(planID: plan.id)
            }
            if hasUnknownQuota, !access.hasUnknownQuota, result.status != .failed { result.message += Self.unknownQuotaWarning }
            result.message += restored
            return result
        } catch {
            if enables { disableHandoffPlanAutoAdvance(planID: plan.id) }
            throw error
        }
    }

    private static var planChangedRefusal: String {
        L10n.text("План изменился за время проверки. Прочитай его ещё раз.", "The plan changed during the check. Read it again.")
    }

    private static var planQueuedRefusal: String {
        L10n.text("План стоит в очереди. Чтобы управлять им напрямую, сначала вызови `dequeue_plan`.",
                  "The plan is in the queue. To control it directly, call `dequeue_plan` first.")
    }

    // MARK: Queue

    /// What must end before a queued plan: a plan or a chat.
    private struct QueuePredecessor: Equatable {
        var planID: String?
        var chatID: String?
        var title: String
    }

    /// The work that must end first, after every check that needs no wait.
    private func checkQueuePlace(_ plan: HandoffPlan, _ request: Request) throws -> QueuePredecessor {
        guard !plan.steps.contains(where: { isStartedStep($0, of: plan) }) else {
            throw PlanRefusal(L10n.text("План уже начат, поэтому в очередь его поставить нельзя.", "The plan has already started, so it cannot be queued."))
        }
        guard (request.afterPlanID == nil) != (request.afterChatID == nil) else {
            throw PlanRefusal(L10n.text("Укажи ровно одно: `after_plan_id` или `after_chat_id`.", "Give exactly one of `after_plan_id` and `after_chat_id`."))
        }
        guard let projectID = remainingStepsForAutoAdvanceReview(plan: plan).first?.targetProjectID else {
            throw PlanRefusal(L10n.text("План уже завершён.", "The plan is already finished."))
        }
        let previous = try request.afterChatID.map { try queueChat($0, before: plan, projectID: projectID) } ?? queuePlan(request, before: plan, projectID: projectID)
        guard !waits(previous, for: plan.id.lowercased(), projectID: projectID) else {
            throw PlanRefusal(L10n.text("Планы ждали бы друг друга по кругу.", "The plans would wait for each other in a circle."))
        }
        try checkQueueCapacity(plan, projectID: projectID)
        return previous
    }

    private func checkQueueCapacity(_ plan: HandoffPlan, projectID: UUID) throws {
        let queued = (state.handoffPlanControls ?? [:]).count { key, control in
            key.lowercased() != plan.id.lowercased() && control.queueState == .waiting && control.queuedForProjectID == projectID && !control.isWithdrawn
        }
        guard queued < AutonomyPlanQueueReconciler.maximumQueuedPerProject else {
            throw PlanRefusal(L10n.text("В очереди проекта уже \(AutonomyPlanQueueReconciler.maximumQueuedPerProject) планов, это предел.",
                                        "The project's queue already has \(AutonomyPlanQueueReconciler.maximumQueuedPerProject) plans, the maximum."))
        }
    }

    /// Puts a plan in the queue behind nothing but the pending restart.
    private func queuePlanForRestart(_ plan: HandoffPlan, request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        let steps = remainingStepsForAutoAdvanceReview(plan: plan)
        guard let first = steps.first else { throw PlanRefusal(L10n.text("План уже завершён.", "The plan is already finished.")) }
        try checkQueueCapacity(plan, projectID: first.targetProjectID)
        let place = HandoffPlanQueuePlace(projectID: first.targetProjectID, queuedAt: Date(),
                                          autoAdvance: Self.resolvedAutoAdvance(request.autoAdvance, trigger: turn.trigger, control: handoffPlanControl(for: plan.id)),
                                          coordinatorChatID: coordinator.chat?.id, userPriority: true)
        var restored = ""
        try await approveForQueue(plan, place: place, turn: turn, waitsForRestart: true) {
            guard try controlledPlan(request) == plan else { throw PlanRefusal(Self.planChangedRefusal) }
            try checkUnstartedStep(firstUnfinishedStep(of: plan), of: plan)
            try checkQueueCapacity(plan, projectID: first.targetProjectID)
            restored = try restoreDismissed(steps, of: plan, request: request, turn: turn)
        }
        planQueue.reconcile()
        let message = L10n.text("Ожидается перезапуск Switchboard. План в очереди: приложение само запустит его один раз после перезапуска. Не повторяй вызов.",
                                "A restart of Switchboard is pending. The plan is queued: the app launches it once by itself after the restart. Do not repeat the call.")
        return PlanControlResult(status: .queued, message: message + narrowPlanNote(steps, of: plan) + restored, logged: .launchPlan,
                                 ledgerReason: AgentCapabilityRecord.Reason.coordinatorQueuePlan, title: plan.title, projectID: first.targetProjectID, planID: plan.id,
                                 stepID: first.id, summary: first.title)
    }

    /// What the chats of a queued plan do not have; empty when each step has its project's own role.
    private func narrowPlanNote(_ steps: [HandoffPlanStep], of plan: HandoffPlan) -> String {
        guard let step = steps.first(where: { handoffPlanControl(for: plan.id).approvedSteps[$0.id.lowercased()]?.roleID == AgentRoleID.autonomyNoSecrets }),
              let target = project(step.targetProjectID), let hidden = AgentRole.noSecretsStrippedSummary(for: target, catalog: roleCatalog) else { return "" }
        return " " + L10n.text("Чаты плана получат роль `autonomy-no-secrets`, без секретов проекта.", "The plan's chats get the role `autonomy-no-secrets`, without the project's secrets.")
            + " " + hidden
    }

    private func queuePlan(_ request: Request, before plan: HandoffPlan, projectID: UUID) throws -> QueuePredecessor {
        guard let id = request.afterPlanID.flatMap(HandoffPlan.normalizedUUID),
              let previous = HandoffPlanStore.load(id: id, projects: state.projects, directory: handoffPlansDirectory) else {
            throw PlanRefusal(L10n.text("Плана с ID из `after_plan_id` нет.", "No plan has the ID in `after_plan_id`."))
        }
        guard previous.id.caseInsensitiveCompare(plan.id) != .orderedSame else {
            throw PlanRefusal(L10n.text("План не может ждать сам себя.", "A plan cannot wait for itself."))
        }
        if case .failed(let cause) = planQueue.predecessor(id: id, projectID: projectID) {
            throw PlanRefusal(L10n.text("За этим планом нельзя поставить другой: ", "Another plan cannot be queued behind this one: ") + cause)
        }
        return .init(planID: previous.id.lowercased(), title: previous.title)
    }

    private func queueChat(_ raw: String, before plan: HandoffPlan, projectID: UUID) throws -> QueuePredecessor {
        guard let chat = state.chats.first(where: { $0.id.caseInsensitiveCompare(raw) == .orderedSame }) else {
            throw PlanRefusal(L10n.text("Чата с ID из `after_chat_id` нет.", "No chat has the ID in `after_chat_id`."))
        }
        guard !chat.isCoordinator else {
            throw PlanRefusal(L10n.text("План не может ждать разговор координатора.", "A plan cannot wait for the coordinator's conversation."))
        }
        guard !chat.isArchived else { throw PlanRefusal(L10n.text("Чат в архиве, ждать его нечего.", "The chat is archived, so there is nothing to wait for.")) }
        guard chat.projectID == projectID else {
            throw PlanRefusal(L10n.text("Чат относится к другому проекту, а не к проекту первого шага плана.", "The chat belongs to another project than the plan's first step."))
        }
        guard chat.handoffPlanRef?.planID.caseInsensitiveCompare(plan.id) != .orderedSame, !handoffPlanControl(for: plan.id).stepChatIDs.values.contains(chat.id) else {
            throw PlanRefusal(L10n.text("План не может ждать собственный чат.", "A plan cannot wait for its own chat."))
        }
        if case .failed(let cause) = planQueue.predecessor(chatID: chat.id, projectID: projectID, queuedAt: Date(), by: plan.id.lowercased()) {
            throw PlanRefusal(L10n.text("За этим чатом нельзя поставить план: ", "A plan cannot be queued behind this chat: ") + cause)
        }
        return .init(chatID: chat.id, title: chat.title)
    }

    /// The work in front of the new place waits, directly or through other plans, for this plan. A chat stands for its own plan
    /// and for the plans that it made while something waited for it.
    private func waits(_ previous: QueuePredecessor, for planKey: String, projectID: UUID) -> Bool {
        func plans(behind chatID: String, since: Date, projectID: UUID) -> [String] {
            [chat(chatID)?.handoffPlanRef?.planID].compactMap(\.self) + planQueue.promotedPlans(of: chatID, projectID: projectID, since: since, excluding: "").map(\.id)
        }
        var seen: Set<String> = [], open = previous.planID.map { [$0] } ?? previous.chatID.map { plans(behind: $0, since: Date(), projectID: projectID) } ?? []
        while let current = open.popLast()?.lowercased() {
            if current == planKey { return true }
            guard seen.insert(current).inserted else { continue }
            let control = handoffPlanControl(for: current)
            if let next = control.queuedAfterPlanID { open.append(next) }
            if let chatID = control.queuedAfterChatID { open += plans(behind: chatID, since: control.queuedAt ?? .distantPast, projectID: control.queuedForProjectID ?? projectID) }
        }
        return false
    }

    private func queuePlanFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        guard let priority = request.priority.map({ Request.Priority(rawValue: $0) }) ?? .normal else {
            throw PlanRefusal(L10n.text("`priority` может быть `normal` или `back_of_queue`.", "`priority` can be `normal` or `back_of_queue`."))
        }
        let plan = try controlledPlan(request), previous = try checkQueuePlace(plan, request), control = handoffPlanControl(for: plan.id)
        let steps = remainingStepsForAutoAdvanceReview(plan: plan)
        guard let first = steps.first else { throw PlanRefusal(L10n.text("План уже завершён.", "The plan is already finished.")) }
        let autoAdvance = Self.resolvedAutoAdvance(request.autoAdvance, trigger: turn.trigger, control: control)
        var restored = ""
        var result = PlanControlResult(message: "", logged: .queuePlan, ledgerReason: AgentCapabilityRecord.Reason.coordinatorQueuePlan, title: plan.title,
                                       projectID: first.targetProjectID, planID: plan.id, summary: previous.title)
        if control.isQuietlyQueued, let place = control.queuePlace, place.afterPlanID == previous.planID, place.afterChatID == previous.chatID,
           place.autoAdvance == autoAdvance, place.userPriority == (priority == .normal) {
            result.status = .unchanged; result.logged = nil
            result.message = L10n.text("План уже стоит в очереди за «\(previous.title)».", "The plan is already queued behind \"\(previous.title)\".")
                + (try restoreDismissed(steps, of: plan, request: request, turn: turn))
            return result
        }
        let place = HandoffPlanQueuePlace(afterPlanID: previous.planID, afterChatID: previous.chatID, projectID: first.targetProjectID, queuedAt: Date(),
                                          autoAdvance: autoAdvance, coordinatorChatID: coordinator.chat?.id, userPriority: priority == .normal)
        try await approveForQueue(plan, place: place, turn: turn, waitsForRestart: true) {
            guard try controlledPlan(request) == plan, try checkQueuePlace(plan, request) == previous else { throw PlanRefusal(Self.planChangedRefusal) }
            restored = try restoreDismissed(steps, of: plan, request: request, turn: turn)
        }
        planQueue.reconcile()
        result.message = previous.chatID != nil
            ? L10n.text("План поставлен в очередь. Его первый шаг запустится сам, когда чат «\(previous.title)» успешно закончит работу.",
                        "The plan is queued. Its first step starts by itself when the chat \"\(previous.title)\" ends its work well.")
            : L10n.text("План поставлен в очередь. Его первый шаг запустится сам, когда план «\(previous.title)» успешно завершится.",
                                   "The plan is queued. Its first step starts by itself when the plan \"\(previous.title)\" ends well.")
        result.message += narrowPlanNote(steps, of: plan) + restored
        return result
    }

    /// Approves the remaining steps and puts the plan in `place`. `lastCheck` runs after every wait; nothing suspends after it.
    private func approveForQueue(_ plan: HandoffPlan, place: HandoffPlanQueuePlace, turn: CoordinatorTurn, waitsForRestart: Bool = false,
                                 lastCheck: () throws -> Void = {}) async throws {
        try await enableManagedAutoAdvance(plan, turn: turn, checksQuota: false, waitsForRestart: waitsForRestart, lastCheck: lastCheck)
        mutateHandoffPlanControl(for: plan.id) { control in
            for step in plan.steps {
                guard let approved = control.approvedSteps[step.id.lowercased()] else { continue }
                // The approval names its only route, so the launch may take no other agent or model.
                let route = HandoffPlanApprovedRoute(agent: approved.agent, model: approved.model, effort: approved.effort, roleProfileDigest: approved.roleProfileDigest ?? "")
                control.approvedSteps[step.id.lowercased()] = HandoffPlanAutoAdvance.approvedStep(
                    for: step, agent: approved.agent, roleID: approved.roleID, effectiveRoleID: approved.effectiveRoleID, model: approved.model, effort: approved.effort,
                    roleAddOns: approved.roleAddOns, skipVerifyBuild: approved.skipVerifyBuild, roleProfileDigest: approved.roleProfileDigest, routingMode: .pinned,
                    baseRoleID: approved.baseRoleID, allowedRoutes: [route])
            }
            control.joinQueue(place)
        }
        persist()
        refreshDockBadge()
        mobileRemote.requestPublication(immediate: true)
    }

    private func dequeuePlanFromCoordinator(_ request: Request) throws -> PlanControlResult {
        let plan = try controlledPlan(request), projectID = handoffPlanControl(for: plan.id).queuedForProjectID ?? plan.steps.first?.targetProjectID
        var result = PlanControlResult(message: L10n.text("План снят с очереди. Он запустится только по просьбе.", "The plan left the queue. It starts only on request."),
                                       logged: .dequeuePlan, ledgerReason: AgentCapabilityRecord.Reason.coordinatorDequeuePlan, title: plan.title, projectID: projectID, planID: plan.id)
        if !dequeueHandoffPlan(plan.id) {
            result.status = .unchanged; result.logged = nil
            result.message = L10n.text("План не стоит в очереди.", "The plan is not in the queue.")
        }
        return result
    }

    // MARK: Next step

    /// The work of the step ended well and its chat waits for nobody.
    private func checkStepEnded(_ step: HandoffPlanStep, of plan: HandoffPlan) throws -> Chat {
        guard let chat = stepChat(step, of: plan) else {
            throw PlanRefusal(L10n.text("Чат предыдущего шага не найден, его результат нельзя проверить.", "The previous step's chat was not found, so its result cannot be checked."))
        }
        guard step.result != .notDone else { throw PlanRefusal(HandoffPlanPauseReason.stepNotDone.localizedDescription()) }
        guard isChatIdleForAutoAdvance(chat.id), !isSending(threadID: chat.id), !isCrossReviewActive(chatID: chat.id) else {
            throw PlanRefusal(HandoffPlanPauseReason.chatBusy.localizedDescription())
        }
        guard !chatHasBlockingCard(chat.id), chat.currentTurnCheck?.waits != true else { throw PlanRefusal(HandoffPlanPauseReason.pendingApproval.localizedDescription()) }
        guard chat.lastTurnFailed != true, chat.lastTurnOutcome == .completed, chat.turnInFlightID == nil, chat.limitResume == nil else {
            throw PlanRefusal(L10n.text("Последний ход предыдущего шага не завершился успешно.", "The last turn of the previous step did not end successfully."))
        }
        return chat
    }

    private func advancePlanFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        let plan = try controlledPlan(request), control = handoffPlanControl(for: plan.id), first = try firstUnfinishedStep(of: plan)
        let closesStep = isStartedStep(plan.steps[first], of: plan)
        var summary: String?
        let previousIndex: Int, nextIndex: Int
        if closesStep {
            guard control.stepLaunchStates[plan.steps[first].id.lowercased()] == .launched else {
                throw PlanRefusal(HandoffPlanPauseReason.uncertainLaunch.localizedDescription())
            }
            guard let text = request.summary.flatMap({ HandoffPlan.sanitizeMultiLine($0, maxBytes: HandoffPlan.maximumSummaryBytes) }) else {
                throw PlanRefusal(L10n.text("Шаг не отмечен завершённым. Проверь его результат и передай краткий итог в `summary`.",
                                            "The step is not marked complete. Check its result and pass a short `summary`."))
            }
            summary = text
            guard let next = plan.nextPendingStep(after: plan.steps[first].id, control: control), let index = plan.stepIndex(id: next.id) else {
                throw PlanRefusal(L10n.text("Это последний шаг плана.", "This is the last step of the plan."))
            }
            (previousIndex, nextIndex) = (first, index)
        } else {
            guard let previous = plan.steps[..<first].lastIndex(where: { isStartedStep($0, of: plan) }) else {
                throw PlanRefusal(L10n.text("План ещё не начат. Используй `launch_plan`.", "The plan has not started. Use `launch_plan`."))
            }
            (previousIndex, nextIndex) = (previous, first)
        }
        let previous = plan.steps[previousIndex], next = plan.steps[nextIndex]
        let previousChat = try checkStepEnded(previous, of: plan)
        try checkUnstartedStep(nextIndex, of: plan)
        if !next.useWorktree, !usesPlanBranch(plan), previous.targetProjectID == next.targetProjectID, let branch = previousChat.worktree?.branch, let target = project(next.targetProjectID) {
            // An unknown answer counts as unmerged.
            let engine = worktrees, ref = previous.commitSHA ?? branch, path = target.path
            let isMerged = await Task.detached(operation: { await engine.isAncestor(ref, of: "HEAD", in: path) }).value == true
            let isDelivered = if isMerged { true } else { await batchPoolDelivery(of: ref, projectID: target.id, path: path) == .shipped }
            guard isDelivered else {
                throw PlanRefusal(L10n.text("Коммиты предыдущего шага остались в его worktree и не влиты в проект.",
                                            "The previous step's commits are still in its worktree and not merged into the project."))
            }
        }
        let config = try stepConfig(next, of: plan)
        let access = try await checkLaunch(projectID: next.targetProjectID, selection: (config.agent, config.model, config.effort), roleAddOns: config.roleAddOns,
                                           cardID: HandoffPlan.deterministicProposalID(planID: plan.id, stepID: next.id), plan: plan, step: next, turn: turn)
        refreshHandoffPlans()
        guard try controlledPlan(request) == plan, try firstUnfinishedStep(of: plan) == first else { throw PlanRefusal(Self.planChangedRefusal) }
        _ = try checkStepEnded(previous, of: plan)
        try checkUnstartedStep(nextIndex, of: plan)
        let restored = try restoreDismissed([next], of: plan, request: request, turn: turn)
        if closesStep { stageNextHandoffPlanStep(planID: plan.id, currentStepID: previous.id, summary: summary, sourceChatID: previousChat.id) }
        var result = try await launchStep(nextIndex, of: plan, config: config, access: access, sourceChatID: previousChat.id, kind: .advancePlan, reason: "coordinatorAdvancePlan")
        result.message += restored
        return result
    }

    // MARK: Auto-advance

    /// Approves every remaining step in the user's place, so each one must pass the launch checks. Returns whether the limits of
    /// one of their agents are unknown.
    @discardableResult private func enableManagedAutoAdvance(_ plan: HandoffPlan, turn: CoordinatorTurn, keepingPause: HandoffPlanPauseReason? = nil, checksQuota: Bool = true,
                                          waitsForRestart: Bool = false, lastCheck: () throws -> Void = {}) async throws -> Bool {
        try checkPlanAuthority(turn, launches: true, waitsForRestart: waitsForRestart)
        var hasUnknownQuota = false
        guard handoffPlanControl(for: plan.id).pausedReason != .narrowAccessBlocked else { throw PlanRefusal(HandoffPlanPauseReason.narrowAccessBlocked.localizedDescription()) }
        var selections: [String: HandoffPlanStepSelectionInput] = [:], noSecrets: Set<String> = []
        for step in remainingStepsForAutoAdvanceReview(plan: plan) {
            let config = try stepConfig(step, of: plan)
            if try await checkFutureLaunch(step, config: config, turn: turn, checksQuota: checksQuota, waitsForRestart: waitsForRestart) { hasUnknownQuota = true }
            selections[step.id.lowercased()] = HandoffPlanStepSelectionInput(agent: config.agent, model: config.model, effort: config.effort,
                                                                             roleAddOns: config.roleAddOns, skipVerifyBuild: config.skipVerifyBuild)
        }
        try checkPlanAuthority(turn, launches: true, waitsForRestart: waitsForRestart)
        guard HandoffPlanStore.load(id: plan.id, projects: state.projects, directory: handoffPlansDirectory) == plan else { throw PlanRefusal(Self.planChangedRefusal) }
        for step in remainingStepsForAutoAdvanceReview(plan: plan) {
            guard let choice = selections[step.id.lowercased()], let agent = choice.agent else { throw PlanRefusal(Self.planChangedRefusal) }
            let access = try launchAccess(projectID: step.targetProjectID, agent: agent, model: choice.model, effort: choice.effort, roleAddOns: choice.roleAddOns, step: step)
            if access.roleID == AgentRoleID.autonomyNoSecrets { noSecrets.insert(step.id.lowercased()) }
        }
        try lastCheck()
        let control = handoffPlanControl(for: plan.id)
        if let failure = enableHandoffPlanAutoAdvance(
            planID: plan.id, agent: defaultHandoffAgent(for: plan.steps.last?.targetProjectID), model: nil, effort: nil, stepSelections: selections,
            openChat: control.autoAdvanceEnabled && control.autoAdvanceOpenChat, currentChatID: (try? activeStepChat(of: plan))?.id,
            reportUIError: false, coordinatorManaged: true, noSecretsStepIDs: noSecrets) {
            throw PlanRefusal(failure.localizedDescription())
        }
        if let keepingPause { pauseHandoffPlanAutoAdvance(planID: plan.id, reason: keepingPause) }
        return hasUnknownQuota
    }

    private func setAutoAdvanceFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        guard let enabled = request.enabled else { throw PlanRefusal(L10n.text("Укажи `enabled`.", "Give `enabled`.")) }
        let plan = try controlledPlan(request), control = handoffPlanControl(for: plan.id)
        var result = PlanControlResult(message: "", logged: enabled ? .enablePlanAutoAdvance : .disablePlanAutoAdvance,
                                       ledgerReason: enabled ? "coordinatorEnableAutoAdvance" : "coordinatorDisableAutoAdvance",
                                       title: plan.title, projectID: plan.steps.first?.targetProjectID, planID: plan.id)
        guard !enabled || control.queueState == nil else { throw PlanRefusal(Self.planQueuedRefusal) }
        if control.autoAdvanceEnabled == enabled {
            if enabled, let paused = control.pausedReason {
                throw PlanRefusal(L10n.text("Автозапуск включён, но на паузе: ", "Auto-advance is on but paused: ") + paused.localizedDescription()
                    + L10n.text(" Используй `resume_plan`.", " Use `resume_plan`."))
            }
            result.status = .unchanged; result.logged = nil
            result.message = enabled ? L10n.text("Автозапуск уже включён.", "Auto-advance is already on.") : L10n.text("Автозапуск уже выключен.", "Auto-advance is already off.")
            return result
        }
        if enabled {
            let hasUnknownQuota = try await enableManagedAutoAdvance(plan, turn: turn)
            result.undo = .disablePlanAutoAdvance(plan.id)
            result.message = L10n.text("Автозапуск включён. Он сработает после следующего успешно завершённого шага.",
                                       "Auto-advance is on. It takes effect after the next step that ends successfully.")
                + (hasUnknownQuota ? Self.unknownQuotaWarning : "")
        } else {
            disableHandoffPlanAutoAdvance(planID: plan.id)
            mobileRemote.requestPublication(immediate: true)
            result.message = L10n.text("Автозапуск выключен.", "Auto-advance is off.")
        }
        return result
    }

    private func pausePlanFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        let plan = try controlledPlan(request), control = handoffPlanControl(for: plan.id)
        let chat = request.stopActiveStep == true ? try activeStepChat(of: plan) : nil
        // An earlier pause may need the user's review, so it stays.
        let pauses = control.autoAdvanceEnabled && (control.pausedReason == nil || control.queueState != nil || control.isQuietlyQueued)
        if pauses {
            pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .coordinatorPaused)
            mobileRemote.requestPublication(immediate: true)
        }
        var result = PlanControlResult(
            status: pauses ? .done : .unchanged,
            message: pauses && control.queueState != nil ? L10n.text("План снят с очереди и остановлен.", "The plan left the queue and is paused.")
                : pauses ? L10n.text("Автозапуск плана на паузе.", "The plan's auto-advance is paused.")
                : L10n.text("Автозапуск плана и так не действует.", "The plan's auto-advance was not active."),
            logged: .pausePlan, ledgerReason: "coordinatorPausePlan", title: plan.title, projectID: plan.steps.first?.targetProjectID, planID: plan.id)
        if let chat {
            let stop = await stopFromCoordinator(chat, turn: turn)
            if stop.status != .unchanged { result.status = stop.status }
            result.message += " " + stop.message
            result.stepID = chat.handoffPlanRef?.stepID
            result.projectID = chat.projectID
            result.summary = chat.title
        }
        return result
    }

    private func resumePlanFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        let plan = try controlledPlan(request), control = handoffPlanControl(for: plan.id)
        var chat: Chat?
        if request.continueActiveStep == true {
            let active = try activeStepChat(of: plan)
            guard queuePauseOwner(threadID: active.id) == .coordinator else {
                throw PlanRefusal(L10n.text("Чат шага остановил не координатор. Продолжить его может пользователь или `continue_chat` по просьбе пользователя.",
                                            "The coordinator did not stop the step's chat. The user can continue it, or `continue_chat` at the user's request."))
            }
            chat = active
        }
        var result = PlanControlResult(status: .unchanged, message: L10n.text("Автозапуск плана не на паузе.", "The plan's auto-advance is not paused."),
                                       logged: .resumePlan, ledgerReason: "coordinatorResumePlan", title: plan.title,
                                       projectID: plan.steps.first?.targetProjectID, planID: plan.id)
        if control.autoAdvanceEnabled, let paused = control.pausedReason {
            var hasUnknownQuota = false
            switch paused {
            case .queuedWaiting, .queuedPredecessorFailed, .queuedExpired, .ambiguousPromotedPlans:
                throw PlanRefusal(paused.localizedDescription() + " " + Self.planQueuedRefusal)
            case .planModified, .coordinatorGuardrailBlocked:
                if let place = control.queuePlace { try await approveForQueue(plan, place: place, turn: turn) } else { hasUnknownQuota = try await enableManagedAutoAdvance(plan, turn: turn) }
            case .boundaryCrossing:
                throw PlanRefusal(paused.localizedDescription() + L10n.text(" Следующий шаг запускает `advance_plan_step`.", " `advance_plan_step` launches the next step."))
            case _ where !paused.isTransient:
                throw PlanRefusal(paused.localizedDescription() + L10n.text(" Возобновить может только пользователь.", " Only the user can resume it."))
            default:
                if control.coordinatorManagedAutoAdvance == true { hasUnknownQuota = try await checkRemainingSteps(plan, turn: turn, checksQuota: control.queueState == nil) }
                guard resumeHandoffPlanAutoAdvance(planID: plan.id) else {
                    throw PlanRefusal((handoffPlanControl(for: plan.id).pausedReason ?? .planModified).localizedDescription())
                }
            }
            mobileRemote.requestPublication(immediate: true)
            result.status = .done
            planQueue.reconcile()
            result.message = control.queueState != nil ? L10n.text("План снова в очереди. Он запустится после предыдущей работы.", "The plan is back in the queue. It starts after the previous work.")
                : L10n.text("Автозапуск плана возобновлён. Если шаг уже завершён, следующий запускает `advance_plan_step`.",
                                       "The plan's auto-advance is resumed. If the step has already ended, `advance_plan_step` launches the next one.")
            if hasUnknownQuota { result.message += Self.unknownQuotaWarning }
        }
        if let chat {
            let next = await continueFromCoordinator(Request(id: request.id, token: "", sourceChatID: request.sourceChatID, action: .continueChat, chatID: chat.id,
                                                             reason: request.reason, createdAt: request.createdAt, expiresAt: request.expiresAt), chat: chat, turn: turn)
            if next.status == .refused, result.status == .unchanged { throw PlanRefusal(next.message) }
            // A resumed plan stays resumed when its chat cannot go on.
            if next.status != .refused { result.status = next.status }
            result.message += " " + next.message
            result.stepID = chat.handoffPlanRef?.stepID
            result.projectID = chat.projectID
            result.summary = chat.title
        }
        return result
    }

    private func checkRemainingSteps(_ plan: HandoffPlan, turn: CoordinatorTurn, checksQuota: Bool) async throws -> Bool {
        try checkPlanAuthority(turn, launches: true)
        var hasUnknownQuota = false
        for step in remainingStepsForAutoAdvanceReview(plan: plan) {
            if try await checkFutureLaunch(step, config: try stepConfig(step, of: plan), turn: turn, checksQuota: checksQuota) { hasUnknownQuota = true }
        }
        return hasUnknownQuota
    }

    // MARK: Editing

    private func editedProject(_ raw: String) throws -> Project {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines), projects = state.projects.filter { !$0.isRemoved }
        let matchers: [(Project) -> Bool] = [
            { $0.id.uuidString.caseInsensitiveCompare(name) == .orderedSame },
            { $0.path == name },
            { $0.name.caseInsensitiveCompare(name) == .orderedSame },
            { URL(fileURLWithPath: $0.path).lastPathComponent.caseInsensitiveCompare(name) == .orderedSame },
        ]
        for matches in matchers {
            let found = projects.filter(matches)
            if found.count == 1 { return found[0] }
            if found.count > 1 { throw PlanRefusal(L10n.text("Проектов с таким именем несколько. Передай ID проекта.", "Several projects have this name. Pass the project ID.")) }
        }
        throw PlanRefusal(L10n.text("Проект «\(name)» не найден.", "Project \"\(name)\" was not found."))
    }

    /// Applies the fields that the request names; an empty string clears an optional one.
    private func applying(_ request: Request, to step: HandoffPlanStep) throws -> HandoffPlanStep {
        var step = step
        if let raw = request.project {
            let target = try editedProject(raw)
            step.targetProjectID = target.id; step.targetProjectName = target.name
        }
        if let title = request.title { step.title = title }
        if let prompt = request.prompt { step.prompt = prompt }
        if let worktree = request.worktree { step.useWorktree = worktree }
        if let criteria = request.acceptanceCriteria { step.acceptanceCriteria = criteria }
        if let model = request.model { step.model = HandoffPlanAutoAdvance.normalizedSelection(model) }
        if let effort = request.effort { step.effort = HandoffPlanAutoAdvance.normalizedSelection(effort) }
        do { return try HandoffPlanStore.cleaned(step) } catch { throw planStoreRefusal(error) }
    }

    private func planStoreRefusal(_ error: Error) -> PlanRefusal {
        let message = switch error as? HandoffPlanStoreError {
        case .invalidTitle: L10n.text("Заголовок шага пустой или длиннее 240 байт.", "The step's title is empty or longer than 240 bytes.")
        case .invalidPrompt: L10n.text("Текст шага пустой или длиннее 16 КиБ.", "The step's prompt is empty or longer than 16 KiB.")
        case .invalidAcceptanceCriteria: L10n.text("Критерии приёмки длиннее 4 КиБ.", "The acceptance criteria are longer than 4 KiB.")
        case .tooManySteps: L10n.text("В плане уже \(HandoffPlan.maximumSteps) шагов, это предел.", "The plan already has \(HandoffPlan.maximumSteps) steps, the maximum.")
        case .fileTooLarge: L10n.text("План стал бы слишком большим.", "The plan would become too large.")
        case .stepNotPending: L10n.text("Шаг уже начат или завершён.", "The step has already started or finished.")
        default: L10n.text("Не удалось сохранить план.", "Could not save the plan.")
        }
        return PlanRefusal(message)
    }

    private func checkNoCountdown(_ plan: HandoffPlan) throws {
        guard handoffPlanCountdowns[plan.id.lowercased()] == nil else {
            throw PlanRefusal(L10n.text("Идёт отсчёт до запуска следующего шага. Сначала вызови `pause_plan`.", "The next step is about to launch. Call `pause_plan` first."))
        }
    }

    private func appendStepFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        let plan = try controlledPlan(request)
        try checkNoCountdown(plan)
        guard let project = request.project, let title = request.title, let prompt = request.prompt else {
            throw PlanRefusal(L10n.text("Укажи `project`, `title` и `prompt`.", "Give `project`, `title` and `prompt`."))
        }
        let target = try editedProject(project)
        let step = try applying(request, to: HandoffPlanStep(id: UUID().uuidString.lowercased(), title: title, targetProjectID: target.id, targetProjectName: target.name, prompt: prompt))
        _ = try stepConfig(step, of: plan)
        let updated: HandoffPlan
        do { updated = try HandoffPlanStore.appendStepLocked(planID: plan.id, step: step, directory: handoffPlansDirectory) } catch { throw planStoreRefusal(error) }
        refreshHandoffPlans()
        let note = await rebindAfterEdit(updated, before: plan, turn: turn)
        return PlanControlResult(message: L10n.text("Шаг \(updated.steps.count) добавлен в план.", "Step \(updated.steps.count) was added to the plan.") + note,
                                 logged: .appendPlanStep, ledgerReason: "coordinatorEditPlan", title: plan.title, projectID: step.targetProjectID,
                                 planID: plan.id, stepID: step.id, summary: step.title)
    }

    private func updateStepFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        let plan = try controlledPlan(request)
        try checkNoCountdown(plan)
        guard let old = request.stepID.flatMap({ plan.step(id: $0) }) else { throw PlanRefusal(L10n.text("Такого шага в плане нет.", "The plan has no such step.")) }
        let key = old.id.lowercased(), wasSkipped = handoffPlanControl(for: plan.id).skippedStepIDs.contains(key)
        guard !isStartedStep(old, of: plan) else { throw planStoreRefusal(HandoffPlanStoreError.stepNotPending) }
        guard !wasSkipped || request.skipped == false else {
            throw PlanRefusal(L10n.text("Шаг пропущен. Сначала верни его: `skipped: false`.", "The step is skipped. Bring it back first with `skipped: false`."))
        }
        let step = try applying(request, to: old), changesContent = step != old
        let changesSkip = request.skipped.map { $0 != wasSkipped } ?? false
        var result = PlanControlResult(message: L10n.text("Шаг изменён.", "The step was changed."), logged: .updatePlanStep, ledgerReason: "coordinatorEditPlan",
                                       title: plan.title, projectID: step.targetProjectID, planID: plan.id, stepID: old.id, summary: step.title)
        guard changesContent || changesSkip else {
            result.status = .unchanged
            result.message = L10n.text("Шаг уже такой.", "The step is already like this.")
            return result
        }
        var control = handoffPlanControl(for: plan.id)
        // The old approval names the old content. The user's own add-ons and build choice stay.
        control.approvedSteps.removeValue(forKey: key)
        if step.model != old.model || step.effort != old.effort || step.targetProjectID != old.targetProjectID, var choice = control.stepOverrides[key] {
            choice.agent = nil
            choice.hasModelOverride = false; choice.model = nil
            choice.hasEffortOverride = false; choice.effort = nil
            control.stepOverrides[key] = choice.isEmpty ? nil : choice
        }
        if let issue = resolvedHandoffStepConfig(for: step, control: control, allowsConnectOnLaunch: true).issue { throw PlanRefusal(issue.localizedDescription) }

        var updated = plan
        if changesContent {
            do { updated = try HandoffPlanStore.updateUnstartedStepLocked(planID: plan.id, step: step, directory: handoffPlansDirectory) } catch { throw planStoreRefusal(error) }
        }
        mutateHandoffPlanControl(for: plan.id) {
            $0.approvedSteps = control.approvedSteps
            $0.stepOverrides = control.stepOverrides
            if request.skipped == true { $0.skippedStepIDs.insert(key) } else if request.skipped == false { $0.skippedStepIDs.remove(key) }
        }
        persist()
        if changesContent, let failure = rewriteStepCard(step, of: plan) {
            if handoffPlanControl(for: plan.id).autoAdvanceEnabled { pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .proposalMismatch) }
            refreshHandoffPlans()
            result.status = .failed
            result.message = L10n.text("Шаг в плане изменён, но его карточка не сохранена: ", "The step was changed in the plan, but its card was not saved: ") + failure
            return result
        }
        refreshHandoffPlans()
        refreshHandoffProposals()
        result.message += await rebindAfterEdit(updated, before: plan, turn: turn)
        return result
    }

    /// The staged card repeats its step exactly, or the launch gate refuses it. Returns the write error.
    private func rewriteStepCard(_ step: HandoffPlanStep, of plan: HandoffPlan) -> String? {
        let cardID = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step.id)
        guard var card = handoffProposals.first(where: { $0.id == cardID }) else { return nil }
        card.targetProjectID = step.targetProjectID
        card.targetProjectName = step.targetProjectName
        card.title = String(step.title.prefix(HandoffProposal.maximumTitleLength))
        card.prompt = step.prompt
        card.useWorktree = step.useWorktree
        card.model = step.model
        card.effort = step.effort
        do { try HandoffProposalInbox.write(card, directory: handoffProposalDirectory); return nil } catch { return error.localizedDescription }
    }

    /// Keeps auto-advance running only when it was bound to the plan before the edit and every remaining step passes the
    /// launch checks. Otherwise the user confirms the changed plan. Returns the sentence for the reply.
    private func rebindAfterEdit(_ plan: HandoffPlan, before: HandoffPlan, turn: CoordinatorTurn) async -> String {
        let control = handoffPlanControl(for: plan.id)
        guard control.autoAdvanceEnabled else { return "" }
        // Read back, because plan files keep whole seconds.
        if let plan = HandoffPlanStore.load(id: plan.id, projects: state.projects, directory: handoffPlansDirectory), control.planImmutableDigest == HandoffPlanAutoAdvance.planImmutableDigest(for: before), control.pausedReason?.isTransient != false || control.pausedReason == .queuedWaiting {
            if let place = control.queuePlace {
                if (try? await approveForQueue(plan, place: place, turn: turn)) != nil {
                    // Another pause than the queue's own outlives the edit.
                    if let paused = control.pausedReason, !control.isQuietlyQueued { pauseHandoffPlanAutoAdvance(planID: plan.id, reason: paused) }
                    return ""
                }
            } else if (try? await enableManagedAutoAdvance(plan, turn: turn, keepingPause: control.pausedReason)) != nil { return "" }
        }
        let paused = handoffPlanControl(for: plan.id).pausedReason
        if paused?.isTransient != false || paused == .queuedWaiting { pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .planModified) }
        mobileRemote.requestPublication(immediate: true)
        return L10n.text(" Автозапуск на паузе: план изменён, и его нужно подтвердить.", " Auto-advance is paused: the plan changed and needs a confirmation.")
    }

    // MARK: Records

    private func ledgerOutcome(_ outcome: CoordinatorActionRecord.Outcome) -> AgentCapabilityRecord.Outcome {
        switch outcome {
        case .done, .queued: .succeeded
        case .failed: .failed
        default: .unknown
        }
    }

    /// An auto-advance launch or its refusal in a plan the coordinator manages.
    func recordManagedAdvance(_ outcome: HandoffLaunchOutcome?, plan: HandoffPlan, step: HandoffPlanStep) {
        let id = UUID().uuidString
        guard let outcome else {
            recordPlanDecision(tool: Request.Action.advancePlanStep.rawValue, reason: "coordinatorLaunchRefused", target: plan.id, allowed: false,
                               projectID: step.targetProjectID, requestID: id, turnID: nil)
            return
        }
        let result = launchResult(outcome, kind: .advancePlan, reason: "coordinatorAdvancePlan", title: plan.title, projectID: step.targetProjectID,
                                  planID: plan.id, stepID: step.id, summary: step.title)
        let logged: CoordinatorActionRecord.Outcome = switch outcome { case .launched: .done; case .rejected: .failed; case .uncertain: .uncertain }
        recordPlanDecision(tool: Request.Action.advancePlanStep.rawValue, reason: result.ledgerReason, target: plan.id, allowed: true, outcome: ledgerOutcome(logged),
                           projectID: step.targetProjectID, requestID: id, turnID: nil)
        if logged != .failed, handoffPlanControl(for: plan.id).approvedSteps[step.id.lowercased()]?.roleID == AgentRoleID.autonomyNoSecrets {
            recordNarrowLaunch(tool: Request.Action.advancePlanStep.rawValue, target: launchTarget(planID: plan.id, stepID: step.id), outcome: ledgerOutcome(logged),
                               projectID: step.targetProjectID, requestID: id, turnID: nil)
        }
        logPlanAction(id: id, kind: .advancePlan, mode: .autonomous, outcome: logged, planID: plan.id, chatID: result.launchedChatID, title: plan.title,
                      projectID: step.targetProjectID, summary: step.title, reason: L10n.text("Автозапуск плана", "The plan's auto-advance"), undo: nil)
    }

    func logPlanAction(id: String, kind: CoordinatorActionRecord.Kind, mode: CoordinatorActionRecord.Mode, outcome: CoordinatorActionRecord.Outcome,
                               planID: String?, chatID: String?, title: String, projectID: UUID?, summary: String, reason: String, undo: CoordinatorActionRecord.Undo?) {
        let plan = planID.flatMap { handoffPlan(id: $0) }
        let shown = chatID ?? plan.flatMap { try? activeStepChat(of: $0).id } ?? plan?.sourceChatID ?? coordinator.chat?.id ?? ""
        state.logCoordinatorAction(CoordinatorActionRecord(id: id, kind: kind, mode: mode, outcome: outcome, chatID: shown, chatTitle: title,
                                                           projectName: projectID.flatMap { project($0)?.name }, summary: summary, reason: reason, undo: undo))
        persist()
    }

    /// How the ledger names one step of a plan.
    private func launchTarget(planID: String?, stepID: String?) -> String? {
        planID.flatMap { plan in stepID.map { plan.lowercased() + ":" + $0.lowercased() } }
    }
    private func recordNarrowLaunch(tool: String, target: String?, outcome: AgentCapabilityRecord.Outcome, projectID: UUID?, requestID: String, turnID: String?) {
        recordPlanDecision(tool: tool, reason: AgentCapabilityRecord.Reason.coordinatorNarrowNoSecretsLaunch, target: target, allowed: true, outcome: outcome,
                           projectID: projectID, requestID: requestID, turnID: turnID)
    }

    func recordPlanDecision(tool: String, reason: String, target: String?, allowed: Bool, outcome: AgentCapabilityRecord.Outcome? = nil,
                                    projectID: UUID?, requestID: String, turnID: String?, source: String = "coordinator") {
        let own = coordinator.chat, project = (projectID ?? own?.projectID).flatMap { self.project($0) }
        let connection = own?.nativeSession?.connection
        let record = AgentCapabilityRecord(tool: tool, capability: .other, target: target, decision: allowed ? .allowed : .denied, turn: turnID, requestID: requestID,
                                           source: source, outcome: outcome, reason: reason)
        let row = CapabilityDecision(chatID: own?.id, runID: nil, projectID: project?.id, roleID: project?.chatRole(roleCatalog).id ?? "",
                                     agent: connection.map { profile($0)?.engine.rawValue ?? $0.agent.rawValue } ?? "", record: record, audit: false)
        Task { [capabilityLedger] in await capabilityLedger.record(row) }
    }
}
