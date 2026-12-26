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
    }

    // MARK: Entry

    /// `answerChatControl` has checked the coordinator, its token, the expiry and that the turn is known.
    func answerPlanControl(_ request: CoordinatorChatControlRequest, turn: CoordinatorTurn) async -> CoordinatorChatControlReply {
        let reason = request.reason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let launches = switch request.action {
        case .launchHandoff, .launchPlan, .advancePlanStep: true
        case .setPlanAutoAdvance: request.enabled == true
        default: false
        }
        do {
            guard turn.trigger == .user else { throw PlanRefusal(Self.coordinatorTriggerRefusal) }
            guard !reason.isEmpty, reason.utf8.count <= Request.maximumReasonBytes else {
                throw PlanRefusal(L10n.text("Укажи короткую причину действия.", "Give a short reason for the action."))
            }
            try checkPlanAuthority(turn, launches: launches)
            await refreshHandoffPlansAsync()
            await refreshHandoffProposalsAsync()
            try checkPlanAuthority(turn, launches: launches)
            let result = switch request.action {
            case .launchHandoff: try await launchCardFromCoordinator(request, turn: turn)
            case .launchPlan: try await launchPlanFromCoordinator(request, turn: turn)
            case .advancePlanStep: try await advancePlanFromCoordinator(request, turn: turn)
            case .pausePlan: try await pausePlanFromCoordinator(request, turn: turn)
            case .resumePlan: try await resumePlanFromCoordinator(request, turn: turn)
            case .setPlanAutoAdvance: try await setAutoAdvanceFromCoordinator(request, turn: turn)
            case .appendPlanStep: try await appendStepFromCoordinator(request, turn: turn)
            case .updatePlanStep: try await updateStepFromCoordinator(request, turn: turn)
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
        if let kind = result.logged, let outcome {
            logPlanAction(id: request.id, kind: kind, mode: .userRequested, outcome: outcome, planID: result.planID, chatID: result.launchedChatID,
                          title: result.title, projectID: result.projectID, summary: result.summary, reason: reason, undo: result.undo)
        }
        var reply = Reply(id: request.id, status: result.status, message: result.message, title: result.title, project: result.projectID.flatMap { project($0)?.name })
        reply.launchedChatID = result.launchedChatID
        reply.planID = result.planID
        reply.stepID = result.stepID
        reply.autoAdvanceEnabled = result.planID.map { let control = handoffPlanControl(for: $0); return control.autoAdvanceEnabled && control.pausedReason == nil }
        return reply
    }

    // MARK: Guardrails

    /// Repeated after every wait: the turn, the switches or a restart may have changed meanwhile.
    private func checkPlanAuthority(_ turn: CoordinatorTurn, launches: Bool) throws {
        guard !shuttingDown, coordinator.activeTurn?.nonce == turn.nonce else {
            throw PlanRefusal(L10n.text("Ход координатора уже закончился. Ничего не запущено.", "The coordinator's turn has already ended. Nothing was launched."))
        }
        guard launches else { return }
        guard state.coordinatorMayLaunch else {
            throw PlanRefusal(L10n.text("Координатор может запускать задачи, только когда в Обзоре включены «Автономия» и «Запуск задач». Включить их может только пользователь.",
                                        "The coordinator can launch tasks only while Autonomy and Launch tasks are on in Overview. Only the user can turn them on."))
        }
        guard !restartRequested, restartWaitingChatIDs.isEmpty else { throw PlanRefusal(HandoffPlanPauseReason.restartPending.localizedDescription()) }
    }

    /// Why the coordinator may not start a chat in this project with these settings; nil when it may. An unknown value refuses.
    func coordinatorLaunchRefusal(projectID: UUID, agent: AgentConnectionID, model: String?, effort: String?, roleAddOns: [String]?) -> String? {
        guard let target = state.projects.first(where: { $0.id == projectID && !$0.isRemoved }) else {
            return L10n.text("Целевой проект не найден.", "The target project was not found.")
        }
        func only(_ russian: String, _ english: String) -> String {
            L10n.text("Координатор не запускает задачи в проекте «\(target.name)»: \(russian). Запустить может только пользователь.",
                      "The coordinator does not launch tasks in \"\(target.name)\": \(english). Only the user can launch it.")
        }
        let role = target.chatRole(roleCatalog)
        let addOns = roleAddOns.map { Set($0.compactMap(RoleAddOn.init(rawValue:))) } ?? Self.projectAddOns(target)
        let access = role.profile(for: target, addOns: addOns, sharedRoots: sharedRoots).effective
        guard role.id != AgentRoleID.fullOperator, !role.profile.effective.isUnrestricted, !access.isUnrestricted else {
            return only("роль без ограничений", "its role has no limits")
        }
        guard !addOns.contains(.userChrome), access.browser != .appAndUserChrome else {
            return only("доступен Chrome пользователя", "it can use the user's Chrome")
        }
        guard !addOns.contains(.mail), access.connectors == .off else {
            return only("доступны почта или коннекторы", "it can use mail or connectors")
        }
        guard (target.keychainItems ?? []).isEmpty, (target.proxyCredentials ?? []).isEmpty else {
            return only("доступны секреты из Связки ключей", "it can use Keychain secrets")
        }
        var probe = Chat(session: AgentSessionReference(connection: agent, nativeID: "coordinator-launch-check"), projectID: target.id, title: "", model: model ?? "")
        probe.inheritsProjectAccess = true
        probe.roleAddOns = roleAddOns
        guard target.commandSandbox != false, runsUnderExternalBoundary(probe) else {
            return only("команды не изолированы песочницей", "its commands are not confined by the sandbox")
        }
        return handoffSelectionIssue(agent: agent, model: model, effort: effort, project: target.id, allowsConnectOnLaunch: true)?.localizedDescription
    }

    private func coordinatorLaunchQuotaAllows(_ agent: AgentConnectionID, model: String?, projectID: UUID) async -> Bool {
        let model = model ?? HandoffPlanAutoAdvance.normalizedSelection(resolvedDefaultModel(agent, project: projectID))
        return await freshCoordinatorQuota(agent, model: model, now: Date()) == .allowed
    }

    private static var coordinatorQuotaRefusal: String {
        L10n.text("У агента осталось меньше 20 % лимита, или лимиты неизвестны.", "The agent has less than 20% of its limit left, or its limits are unknown.")
    }

    private func checkLaunch(projectID: UUID, agent: AgentConnectionID, model: String?, effort: String?, roleAddOns: [String]?, turn: CoordinatorTurn) async throws {
        if let refusal = coordinatorLaunchRefusal(projectID: projectID, agent: agent, model: model, effort: effort, roleAddOns: roleAddOns) { throw PlanRefusal(refusal) }
        guard await coordinatorLaunchQuotaAllows(agent, model: model, projectID: projectID) else { throw PlanRefusal(Self.coordinatorQuotaRefusal) }
        try checkPlanAuthority(turn, launches: true)
        if let refusal = coordinatorLaunchRefusal(projectID: projectID, agent: agent, model: model, effort: effort, roleAddOns: roleAddOns) { throw PlanRefusal(refusal) }
        guard (state.coordinatorWakeupBudget ?? .init()).allows(.taskLaunch, now: Date()) else { throw PlanRefusal(Self.coordinatorLaunchBudgetRefusal) }
    }

    private static var coordinatorLaunchBudgetRefusal: String {
        L10n.text("Бюджет запусков исчерпан: не больше 6 в час и 20 в сутки.", "The launch budget is spent: at most 6 an hour and 20 a day.")
    }

    /// Why a plan the coordinator manages may not launch its next step now; nil when it may.
    func coordinatorAutoAdvanceBlock(projectID: UUID, agent: AgentConnectionID, model: String?, effort: String?, roleAddOns: [String]?) async -> HandoffPlanPauseReason? {
        guard state.coordinatorMayLaunch else { return .coordinatorMandatePaused }
        let quota = await coordinatorLaunchQuotaAllows(agent, model: model, projectID: projectID)
        guard state.coordinatorMayLaunch else { return .coordinatorMandatePaused }
        guard quota, (state.coordinatorWakeupBudget ?? .init()).allows(.taskLaunch, now: Date()),
              coordinatorLaunchRefusal(projectID: projectID, agent: agent, model: model, effort: effort, roleAddOns: roleAddOns) == nil else {
            return .coordinatorGuardrailBlocked
        }
        return nil
    }

    /// The user turned a switch off: nothing the coordinator set up launches any more.
    func pauseCoordinatorManagedPlans() {
        for (planID, control) in state.handoffPlanControls ?? [:]
        where control.autoAdvanceEnabled && control.coordinatorManagedAutoAdvance == true && control.pausedReason == nil && !control.isWithdrawn && control.finishedAt == nil {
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

    private func isStartedStep(_ step: HandoffPlanStep, of plan: HandoffPlan) -> Bool {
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

    private func stepChat(_ step: HandoffPlanStep, of plan: HandoffPlan) -> Chat? {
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
        var selection = resolvedHandoffProposalSelection(for: card)
        let model = HandoffPlanAutoAdvance.normalizedSelection(request.model), effort = HandoffPlanAutoAdvance.normalizedSelection(request.effort)
        if model != nil || effort != nil {
            selection = resolveSuggestedHandoffSelection(model: model ?? selection.model, effort: effort, project: card.targetProjectID,
                                                         fallbackAgent: selection.agent, allowsConnectOnLaunch: true)
        }
        if let issue = selection.issue { throw PlanRefusal(issue.localizedDescription) }
        try await checkLaunch(projectID: card.targetProjectID, agent: selection.agent, model: selection.model, effort: selection.effort, roleAddOns: nil, turn: turn)
        guard handoffProposals.contains(card) else {
            throw PlanRefusal(L10n.text("Карточка изменилась за время проверки. Ничего не запущено.", "The card changed during the check. Nothing was launched."))
        }
        guard consumeCoordinatorBudget(.taskLaunch, now: Date()) else { throw PlanRefusal(Self.coordinatorLaunchBudgetRefusal) }
        let outcome = await launchHandoffProposalOutcome(
            card.id, projectID: card.targetProjectID, agent: selection.agent, model: selection.model, effort: selection.effort,
            title: card.title, prompt: card.prompt, useWorktree: card.useWorktree == true, openAfterLaunch: false, markWebVisible: false,
            reportUIError: false, launchedByCoordinator: true)
        return launchResult(outcome, kind: .launchHandoff, reason: "coordinatorLaunchHandoff", title: card.title, projectID: card.targetProjectID, summary: card.title)
    }

    private func launchResult(_ outcome: HandoffLaunchOutcome, kind: CoordinatorActionRecord.Kind, reason: String, title: String, projectID: UUID,
                              planID: String? = nil, stepID: String? = nil, summary: String) -> PlanControlResult {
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

    /// Nothing about the unstarted step stands against its launch.
    private func checkUnstartedStep(_ index: Int, of plan: HandoffPlan) throws {
        let step = plan.steps[index]
        guard !isStartedStep(step, of: plan), !plan.steps[(index + 1)...].contains(where: { isStartedStep($0, of: plan) }) else {
            throw PlanRefusal(L10n.text("Этот или более поздний шаг уже запущен.", "This step or a later one has already started."))
        }
        guard !handoffPlanControl(for: plan.id).dismissedStepIDs.contains(step.id.lowercased()) else {
            throw PlanRefusal(L10n.text("Пользователь закрыл карточку этого шага. Вернуть её может только пользователь.",
                                        "The user closed this step's card. Only the user can bring it back."))
        }
    }

    /// Launches a step after all checks. No wait may stand between the last check and this call.
    private func launchStep(_ index: Int, of plan: HandoffPlan, config: ResolvedHandoffStepConfig, sourceChatID: String?,
                            kind: CoordinatorActionRecord.Kind, reason: String) async throws -> PlanControlResult {
        let step = plan.steps[index]
        let cardID = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: step.id)
        if !handoffProposals.contains(where: { $0.id == cardID }) { restoreHandoffPlanStep(planID: plan.id, stepID: step.id, sourceChatID: sourceChatID) }
        guard let card = handoffProposals.first(where: { $0.id == cardID }), HandoffPlanAutoAdvance.proposalMatchesStep(card, step: step, planID: plan.id) else {
            throw PlanRefusal(L10n.text("Карточка шага отсутствует или не совпадает с планом. Проверить её может только пользователь.",
                                        "The step's card is missing or differs from the plan. Only the user can review it."))
        }
        guard consumeCoordinatorBudget(.taskLaunch, now: Date()) else { throw PlanRefusal(Self.coordinatorLaunchBudgetRefusal) }
        let outcome = await launchHandoffProposalOutcome(
            card.id, projectID: step.targetProjectID, agent: config.agent, model: config.model, effort: config.effort, roleAddOns: config.roleAddOns,
            skipVerifyBuild: config.skipVerifyBuild, title: String(step.title.prefix(HandoffProposal.maximumTitleLength)), prompt: step.prompt,
            useWorktree: step.useWorktree, openAfterLaunch: false, markWebVisible: false, reportUIError: false, launchedByCoordinator: true)
        return launchResult(outcome, kind: kind, reason: reason, title: plan.title, projectID: step.targetProjectID, planID: plan.id, stepID: step.id, summary: step.title)
    }

    private func launchPlanFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        let plan = try controlledPlan(request), index = try firstUnfinishedStep(of: plan), step = plan.steps[index]
        guard !plan.steps.contains(where: { isStartedStep($0, of: plan) }) else {
            throw PlanRefusal(L10n.text("План уже начат. Следующий шаг запускает `advance_plan_step`.", "The plan has already started. `advance_plan_step` launches its next step."))
        }
        try checkUnstartedStep(index, of: plan)
        let config = try stepConfig(step, of: plan)
        try await checkLaunch(projectID: step.targetProjectID, agent: config.agent, model: config.model, effort: config.effort, roleAddOns: config.roleAddOns, turn: turn)
        let enables = request.autoAdvance == true && !handoffPlanControl(for: plan.id).autoAdvanceEnabled
        if enables { try await enableManagedAutoAdvance(plan, turn: turn) }
        do {
            guard try controlledPlan(request) == plan else { throw PlanRefusal(Self.planChangedRefusal) }
            try checkUnstartedStep(index, of: plan)
            var result = try await launchStep(index, of: plan, config: config, sourceChatID: nil, kind: .launchPlan, reason: "coordinatorLaunchPlan")
            if enables {
                if result.status == .failed { disableHandoffPlanAutoAdvance(planID: plan.id) } else { result.undo = .disablePlanAutoAdvance(plan.id) }
            }
            return result
        } catch {
            if enables { disableHandoffPlanAutoAdvance(planID: plan.id) }
            throw error
        }
    }

    private static var planChangedRefusal: String {
        L10n.text("План изменился за время проверки. Прочитай его ещё раз.", "The plan changed during the check. Read it again.")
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
        if !next.useWorktree, previous.targetProjectID == next.targetProjectID, let branch = previousChat.worktree?.branch, let target = project(next.targetProjectID) {
            // An unknown answer counts as unmerged.
            let engine = worktrees, ref = previous.commitSHA ?? branch, path = target.path
            guard await Task.detached(operation: { await engine.isAncestor(ref, of: "HEAD", in: path) }).value == true else {
                throw PlanRefusal(L10n.text("Коммиты предыдущего шага остались в его worktree и не влиты в проект.",
                                            "The previous step's commits are still in its worktree and not merged into the project."))
            }
        }
        let config = try stepConfig(next, of: plan)
        try await checkLaunch(projectID: next.targetProjectID, agent: config.agent, model: config.model, effort: config.effort, roleAddOns: config.roleAddOns, turn: turn)
        refreshHandoffPlans()
        guard try controlledPlan(request) == plan, try firstUnfinishedStep(of: plan) == first else { throw PlanRefusal(Self.planChangedRefusal) }
        _ = try checkStepEnded(previous, of: plan)
        try checkUnstartedStep(nextIndex, of: plan)
        if closesStep { stageNextHandoffPlanStep(planID: plan.id, currentStepID: previous.id, summary: summary, sourceChatID: previousChat.id) }
        return try await launchStep(nextIndex, of: plan, config: config, sourceChatID: previousChat.id, kind: .advancePlan, reason: "coordinatorAdvancePlan")
    }

    // MARK: Auto-advance

    /// Approves every remaining step in the user's place, so each one must pass the launch checks.
    private func enableManagedAutoAdvance(_ plan: HandoffPlan, turn: CoordinatorTurn, keepingPause: HandoffPlanPauseReason? = nil) async throws {
        try checkPlanAuthority(turn, launches: true)
        var selections: [String: HandoffPlanStepSelectionInput] = [:]
        for step in remainingStepsForAutoAdvanceReview(plan: plan) {
            let config = try stepConfig(step, of: plan)
            guard await coordinatorLaunchQuotaAllows(config.agent, model: config.model, projectID: step.targetProjectID) else { throw PlanRefusal(Self.coordinatorQuotaRefusal) }
            selections[step.id.lowercased()] = HandoffPlanStepSelectionInput(agent: config.agent, model: config.model, effort: config.effort,
                                                                             roleAddOns: config.roleAddOns, skipVerifyBuild: config.skipVerifyBuild)
        }
        try checkPlanAuthority(turn, launches: true)
        guard HandoffPlanStore.load(id: plan.id, projects: state.projects, directory: handoffPlansDirectory) == plan else { throw PlanRefusal(Self.planChangedRefusal) }
        for step in remainingStepsForAutoAdvanceReview(plan: plan) {
            guard let choice = selections[step.id.lowercased()], let agent = choice.agent else { throw PlanRefusal(Self.planChangedRefusal) }
            if let refusal = coordinatorLaunchRefusal(projectID: step.targetProjectID, agent: agent, model: choice.model, effort: choice.effort, roleAddOns: choice.roleAddOns) {
                throw PlanRefusal(refusal)
            }
        }
        let control = handoffPlanControl(for: plan.id)
        if let failure = enableHandoffPlanAutoAdvance(
            planID: plan.id, agent: defaultHandoffAgent(for: plan.steps.last?.targetProjectID), model: nil, effort: nil, stepSelections: selections,
            openChat: control.autoAdvanceEnabled && control.autoAdvanceOpenChat, currentChatID: (try? activeStepChat(of: plan))?.id,
            reportUIError: false, coordinatorManaged: true) {
            throw PlanRefusal(failure.localizedDescription())
        }
        if let keepingPause { pauseHandoffPlanAutoAdvance(planID: plan.id, reason: keepingPause) }
    }

    private func setAutoAdvanceFromCoordinator(_ request: Request, turn: CoordinatorTurn) async throws -> PlanControlResult {
        guard let enabled = request.enabled else { throw PlanRefusal(L10n.text("Укажи `enabled`.", "Give `enabled`.")) }
        let plan = try controlledPlan(request), control = handoffPlanControl(for: plan.id)
        var result = PlanControlResult(message: "", logged: enabled ? .enablePlanAutoAdvance : .disablePlanAutoAdvance,
                                       ledgerReason: enabled ? "coordinatorEnableAutoAdvance" : "coordinatorDisableAutoAdvance",
                                       title: plan.title, projectID: plan.steps.first?.targetProjectID, planID: plan.id)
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
            try await enableManagedAutoAdvance(plan, turn: turn)
            result.undo = .disablePlanAutoAdvance(plan.id)
            result.message = L10n.text("Автозапуск включён. Он сработает после следующего успешно завершённого шага.",
                                       "Auto-advance is on. It takes effect after the next step that ends successfully.")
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
        let pauses = control.autoAdvanceEnabled && control.pausedReason == nil
        if pauses {
            pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .coordinatorPaused)
            mobileRemote.requestPublication(immediate: true)
        }
        var result = PlanControlResult(
            status: pauses ? .done : .unchanged,
            message: pauses ? L10n.text("Автозапуск плана на паузе.", "The plan's auto-advance is paused.")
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
            switch paused {
            case .planModified, .coordinatorGuardrailBlocked:
                try await enableManagedAutoAdvance(plan, turn: turn)
            case .boundaryCrossing:
                throw PlanRefusal(paused.localizedDescription() + L10n.text(" Следующий шаг запускает `advance_plan_step`.", " `advance_plan_step` launches the next step."))
            case _ where !paused.isTransient:
                throw PlanRefusal(paused.localizedDescription() + L10n.text(" Возобновить может только пользователь.", " Only the user can resume it."))
            default:
                if control.coordinatorManagedAutoAdvance == true { try await checkRemainingSteps(plan, turn: turn) }
                guard resumeHandoffPlanAutoAdvance(planID: plan.id) else {
                    throw PlanRefusal((handoffPlanControl(for: plan.id).pausedReason ?? .planModified).localizedDescription())
                }
            }
            mobileRemote.requestPublication(immediate: true)
            result.status = .done
            result.message = L10n.text("Автозапуск плана возобновлён. Если шаг уже завершён, следующий запускает `advance_plan_step`.",
                                       "The plan's auto-advance is resumed. If the step has already ended, `advance_plan_step` launches the next one.")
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

    private func checkRemainingSteps(_ plan: HandoffPlan, turn: CoordinatorTurn) async throws {
        try checkPlanAuthority(turn, launches: true)
        for step in remainingStepsForAutoAdvanceReview(plan: plan) {
            let config = try stepConfig(step, of: plan)
            try await checkLaunch(projectID: step.targetProjectID, agent: config.agent, model: config.model, effort: config.effort, roleAddOns: config.roleAddOns, turn: turn)
        }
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
        if let plan = HandoffPlanStore.load(id: plan.id, projects: state.projects, directory: handoffPlansDirectory), control.planImmutableDigest == HandoffPlanAutoAdvance.planImmutableDigest(for: before), control.pausedReason?.isTransient != false,
           (try? await enableManagedAutoAdvance(plan, turn: turn, keepingPause: control.pausedReason)) != nil {
            return ""
        }
        if handoffPlanControl(for: plan.id).pausedReason?.isTransient != false { pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .planModified) }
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
        logPlanAction(id: id, kind: .advancePlan, mode: .autonomous, outcome: logged, planID: plan.id, chatID: result.launchedChatID, title: plan.title,
                      projectID: step.targetProjectID, summary: step.title, reason: L10n.text("Автозапуск плана", "The plan's auto-advance"), undo: nil)
    }

    private func logPlanAction(id: String, kind: CoordinatorActionRecord.Kind, mode: CoordinatorActionRecord.Mode, outcome: CoordinatorActionRecord.Outcome,
                               planID: String?, chatID: String?, title: String, projectID: UUID?, summary: String, reason: String, undo: CoordinatorActionRecord.Undo?) {
        let plan = planID.flatMap { handoffPlan(id: $0) }
        let shown = chatID ?? plan.flatMap { try? activeStepChat(of: $0).id } ?? plan?.sourceChatID ?? coordinator.chat?.id ?? ""
        state.logCoordinatorAction(CoordinatorActionRecord(id: id, kind: kind, mode: mode, outcome: outcome, chatID: shown, chatTitle: title,
                                                           projectName: projectID.flatMap { project($0)?.name }, summary: summary, reason: reason, undo: undo))
        persist()
    }

    private func recordPlanDecision(tool: String, reason: String, target: String?, allowed: Bool, outcome: AgentCapabilityRecord.Outcome? = nil,
                                    projectID: UUID?, requestID: String, turnID: String?) {
        let own = coordinator.chat, project = (projectID ?? own?.projectID).flatMap { self.project($0) }
        let connection = own?.nativeSession?.connection
        let record = AgentCapabilityRecord(tool: tool, capability: .other, target: target, decision: allowed ? .allowed : .denied, turn: turnID, requestID: requestID,
                                           source: "coordinator", outcome: outcome, reason: reason)
        let row = CapabilityDecision(chatID: own?.id, runID: nil, projectID: project?.id, roleID: project?.chatRole(roleCatalog).id ?? "",
                                     agent: connection.map { profile($0)?.engine.rawValue ?? $0.agent.rawValue } ?? "", record: record, audit: false)
        Task { [capabilityLedger] in await capabilityLedger.record(row) }
    }
}
