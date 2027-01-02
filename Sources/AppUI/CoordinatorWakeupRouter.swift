import AgentContract
import AppCore
import Foundation

/// One look at a chat of the coordinator that stopped with a failure while the user was away, in three phases:
/// A. The app checks the chat, stores a claim (`CoordinatorWakeupClaim`) and collects redacted evidence.
/// B. One model without tools chooses from a closed list (`CoordinatorWakeupTriage`).
/// C. The app checks the chat again and acts on it: a fixed message, the plan's own resume, or an entry in "Needs a decision".
///
/// The evidence is untrusted. So the target is always the chat of the trigger, and no text of the model reaches an agent: its
/// explanation is shown only in Overview and in the archived log (`Chat.isWakeupAudit`).
@MainActor final class CoordinatorWakeupRouter {
    static let tool = "coordinator_wakeup"
    static let takeoverTool = "coordinator_idle_takeover"
    /// Logs older than this are deleted, like their claims.
    static let auditRetention = AutonomyLedger.retention
    private static let sourcePrefix = "chat:"

    private unowned let model: WorkspaceModel

    // Tests replace these.
    var triageTimeout = CoordinatorWakeupTriage.totalTimeout
    var takeoverTriageTimeout = CoordinatorTakeoverTriage.totalTimeout
    var generationOverride: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> CoordinatorWakeupVerdict)?
    var takeoverGenerationOverride: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> CoordinatorTakeoverVerdict)?

    private struct Run {
        let claimID: UUID
        var task: Task<Void, Never>?
        /// From here on the outcome must be stored, so nothing cancels it.
        var isActing = false
    }
    /// By idempotency key.
    private var runs: [String: Run] = [:]
    /// Failures of this launch that were already looked at; saves the question to the ledger.
    private var settled: Set<String> = []
    /// Active idle takeover evaluations keyed by `takeover:<chatID>:<turnID>`.
    private var takeoverRuns: [String: Task<Void, Never>] = [:]
    /// Idle takeovers past CAS that must finish recording their outcome.
    private var takeoverActing: Set<String> = []

    init(model: WorkspaceModel) { self.model = model }

    /// Why a failure waits for the user.
    private enum ParkCause: Equatable {
        case verdict(CoordinatorWakeupVerdict.ParkReason)
        case budgetSpent, repeated, timedOut, noAgent, triageFailed, notAllowed, chatHeld, planRefused, notDelivered, uncertain, interrupted
        case gate(AutonomyLaunchGate.Refusal)

        var code: String {
            switch self {
            case .verdict(let reason): reason.rawValue
            case .gate(let refusal): "gate \(refusal)"
            default: "\(self)"
            }
        }
        func localizedDescription(language: AppLanguage = L10n.language) -> String {
            switch self {
            case .verdict(.needsUserDecision): L10n.text("Нужно твоё решение.", "Your decision is needed.", language: language)
            case .verdict(.restrictedAction): L10n.text("Дальше идёт действие, которое может разрешить только пользователь.", "The next action needs the user's permission.", language: language)
            case .verdict(.missingAccess): L10n.text("Чату не хватает доступа.", "The chat lacks an access.", language: language)
            case .verdict(.repeatedFailure): L10n.text("Сбой, скорее всего, повторится.", "The failure would probably repeat.", language: language)
            case .verdict(.unclearCause): L10n.text("Причина сбоя неясна.", "The cause of the failure is unclear.", language: language)
            case .budgetSpent: L10n.text("Бюджет разборов сбоев исчерпан.", "The budget for looking at failures is spent.", language: language)
            case .repeated: L10n.text("Чат уже продолжали без тебя, и он снова остановился.", "The chat was already continued without you and stopped again.", language: language)
            case .timedOut: L10n.text("Разбор сбоя не уложился в отведённое время.", "Looking at the failure took too long.", language: language)
            case .noAgent: L10n.text("Нет доступного агента с лимитом, которому разрешён этот проект.", "No available agent with quota is allowed to see this project.", language: language)
            case .triageFailed: L10n.text("Не удалось разобрать сбой.", "The failure could not be looked at.", language: language)
            case .notAllowed: L10n.text("Предложенное действие здесь не разрешено.", "The proposed action is not allowed here.", language: language)
            case .chatHeld: L10n.text("Чат ждёт тебя или закрыт для координатора.", "The chat waits for you or is closed to the coordinator.", language: language)
            case .planRefused: L10n.text("План не удалось продолжить.", "The plan could not go on.", language: language)
            case .notDelivered: L10n.text("Сообщение в чат не отправлено.", "The message to the chat was not sent.", language: language)
            case .uncertain: L10n.text("Доставка сообщения не подтверждена. Проверь чат перед повтором.", "The delivery of the message is not confirmed. Check the chat before another try.", language: language)
            case .interrupted: L10n.text("Приложение закрылось во время разбора. Действие не повторялось. Проверь чат.",
                                         "The app closed while it was handling the failure. Nothing was repeated. Check the chat.", language: language)
            case .gate(let refusal): refusal.localizedDescription(language: language)
            }
        }
    }
    private enum Result { case continued, planResumed, nothingToDo, chatWentOn }

    // MARK: - Phase A

    /// Takes the failure of this chat. True while it is being looked at; false when it was already, or may not be.
    @discardableResult
    func wake(_ trigger: CoordinatorWakeupTrigger, chatID: String) async -> Bool {
        guard let chat = target(chatID), decision(chat, expected: version(chat)) == .allow else { return false }
        let claim = CoordinatorWakeupClaim(sourceID: Self.sourcePrefix + chatID, failureFingerprint: Self.fingerprint(chat), projectID: chat.projectID,
                                           trigger: trigger, createdAt: now)
        let key = claim.idempotencyKey
        guard runs[key] == nil else { return true }
        guard !settled.contains(key) else { return false }
        if model.assistantObservesProject(chat.projectID) {
            let episode = AssistantEngine.Episode(
                episodeKey: key, projectID: chat.projectID, trigger: .healthSweep, occurredAt: now, title: chat.title,
                details: [trigger.rawValue, chat.currentTurnCheck?.summary ?? chat.recap].compactMap(\.self).joined(separator: "\n"), chatID: chatID, wakeTrigger: trigger)
            if model.assistantOwnsProject(chat.projectID) { return await model.assistantEngine.enqueue(episode) }
            // Nothing may suspend before `runs` has the key.
            model.assistantEngine.offer(episode)
        }
        runs[key] = Run(claimID: claim.id)
        guard await model.claimEpisodeForLegacy(key) else { runs[key] = nil; return false }
        guard await model.autonomyIntake.commit({ try await $0.claimWakeup(claim) }) == true else {
            runs[key] = nil; settled.insert(key)
            return false
        }
        start(claim)
        return true
    }
    /// A cheap first check for callers that must wait before they can wake.
    func mayWatch(_ chatID: String) -> Bool { mayWork && model.chat(chatID).map(isEligible) == true }

    private var now: Date { model.coordinatorAutomation.clock() }
    private var mayWork: Bool {
        !model.shuttingDown && !model.restartRequested && model.restartWaitingChatIDs.isEmpty && model.state.isCoordinatorWakeupEnabled
            && model.state.coordinatorMayLaunch && model.state.autonomyCircuitBreaker?.isOpen != true
    }
    /// Whether the app may ever act in this chat without the user. The evidence leaves the app, so its project must allow autonomy.
    private func isEligible(_ chat: Chat) -> Bool {
        guard !chat.isWakeupAudit, chat.autonomyRoleKind == nil, !chat.isCoordinator, !chat.isArchived, !chat.isScheduledRecord, chat.scheduledJobID == nil, !chat.isOverviewHandler,
              // Repairs and backlog tasks handle their own failures.
              chat.autonomyIncidentID == nil, chat.autonomyBacklogItemKey == nil, !chat.isBatchIntegrator,
              let project = model.project(chat.projectID), !project.isRemoved, project.resolvedAutonomyMode != .off else { return false }
        let role = chat.resolvedRole(in: project, catalog: model.roleCatalog)
        return role.id != AgentRoleID.fullOperator && !role.profile.effective.isUnrestricted && model.runsUnderExternalBoundary(chat)
    }
    /// The chat, when it is stopped for sure and nobody works in it.
    private func target(_ chatID: String) -> Chat? {
        guard mayWork, let chat = model.chat(chatID), isEligible(chat), !model.isBusy(threadID: chatID), !model.isSending(threadID: chatID), !model.isChangingChat(chatID),
              !model.codingWorkerHoldsChat(chatID), !model.isCrossReviewActive(chatID: chatID), chat.turnInFlightID == nil, chat.limitResume?.isArmed != true,
              let last = chat.lastTurnOutcome, last != .uncertain,
              // The user's own pause must not end with a continuation.
              model.queuePauseOwner(threadID: chatID) != .user || !model.queuedMessages.contains(where: { $0.threadID == chatID }) else { return nil }
        return chat
    }
    /// `updated` changes with every turn, as in `Chat.currentTurnCheck`, so it names this failure.
    static func fingerprint(_ chat: Chat) -> String { "turn-\(Int(chat.updated.timeIntervalSince1970 * 1000))" }
    private func version(_ chat: Chat) -> CoordinatorDeliveryGuard.Expectation {
        .init(lastTurnID: model.runs[chat.id]?.turnID, userActivityAt: chat.updated)
    }
    private func decision(_ chat: Chat, expected: CoordinatorDeliveryGuard.Expectation) -> CoordinatorDeliveryGuard.Decision {
        var facts = CoordinatorDeliveryGuard.ChatFacts(current: version(chat))
        facts.hasBlockingCard = model.chatHasBlockingCard(chat.id)
        facts.isOptedOut = chat.isCoordinatorTakeoverOptedOut
        facts.isCoordinatorOrPlanWork = chat.isLaunchedByCoordinator || chat.handoffPlanRef != nil
        facts.isInAutonomousProject = true
        facts.draftUpdatedAt = model.chatDraftUpdatedAt[chat.id]
        return CoordinatorDeliveryGuard.decide(facts, expected: expected, scope: .coordinatorAndPlans, now: now)
    }

    private func start(_ claim: CoordinatorWakeupClaim) {
        let key = claim.idempotencyKey
        runs[key] = Run(claimID: claim.id)
        // The run keeps the model alive: it may be sending.
        runs[key]?.task = Task { [model] in
            let router = model.wakeups
            await router.run(claim)
            router.runs[key] = nil
            // A cancelled claim stays open and is recovered later.
            if !Task.isCancelled { router.settled.insert(key) }
            model.planQueue.reconcile()
        }
    }

    private func run(_ claim: CoordinatorWakeupClaim) async {
        var claim = claim
        let chatID = String(claim.sourceID.dropFirst(Self.sourcePrefix.count))
        // The app's own last action in the chat must settle first.
        if case .coolingDown(let until)? = refusal(chatID) {
            do { try await Task.sleep(for: .seconds(max(0, until.timeIntervalSince(now)) + 0.1)) } catch { return }
        }
        // Something general holds the work, such as a restart: the claim stays open for the next launch.
        guard !Task.isCancelled, mayWork else { return }
        guard let chat = target(chatID), Self.fingerprint(chat) == claim.failureFingerprint else { return await settle(claim, .chatWentOn) }
        guard refusal(chatID) == nil else { return await park(claim, .repeated) }
        guard model.consumeCoordinatorBudget(.failureWakeup, now: now) else { return await park(claim, .budgetSpent) }
        guard await move(&claim, to: .triaging) else { return }

        let expected = version(chat), evidence = await collectEvidence(claim.trigger, chat)
        guard !Task.isCancelled else { return }
        let verdict: CoordinatorWakeupVerdict, input: String
        do {
            input = try CoordinatorWakeupTriage.encode(evidence)
            let answer = try await triage(input, project: chat.projectID)
            verdict = CoordinatorWakeupVerdict(action: answer.action, stepStatus: answer.stepStatus, parkReason: answer.parkReason,
                                               explanation: CoordinatorWakeupTriage.explanation(answer.explanation))
        } catch {
            guard !Task.isCancelled else { return }
            AppLog.lifecycle.warning("Wakeup triage of chat \(chatID, privacy: .public) failed: \(error.localizedDescription, privacy: .private)")
            let input = try? CoordinatorWakeupTriage.encode(evidence)
            return await park(claim, (error as? TriageFailure)?.cause ?? .triageFailed, evidence: input)
        }
        guard !Task.isCancelled else { return }
        claim.verdict = verdict
        model.recordPlanDecision(tool: Self.tool, reason: AgentCapabilityRecord.Reason.autonomyWakeupTriaged, target: "\(verdict.action.rawValue) \(claim.sourceID)", allowed: true,
                                 outcome: .succeeded, projectID: chat.projectID, requestID: claim.id.uuidString, turnID: nil, source: "autonomy")
        await act(claim, verdict, chat: chat, expected: expected, evidence: input)
    }

    private func refusal(_ chatID: String) -> CoordinatorAntiLoopState.Refusal? { (model.state.coordinatorAntiLoop ?? .init()).refusal(chatID: chatID, now: now) }
    /// False when somebody else moved the claim or the ledger failed. Nothing goes on without a stored phase.
    private func move(_ claim: inout CoordinatorWakeupClaim, to phase: CoordinatorWakeupClaim.Phase) async -> Bool {
        let old = claim, date = now
        guard await model.autonomyIntake.commit({ try await $0.moveWakeupClaim(old.id, from: old.phase, to: phase, verdict: old.verdict, now: date) }) == true else { return false }
        claim.phase = phase
        return true
    }

    private func collectEvidence(_ trigger: CoordinatorWakeupTrigger, _ chat: Chat) async -> CoordinatorWakeupTriage.Evidence {
        let items = ((try? await model.store.loadTranscript(conversationID: chat.id)) ?? nil).map(LocalHistory.items) ?? []
        let output = items.suffix(12).filter { $0.kind != "user" }.map(\.text).joined(separator: "\n")
        let step = chat.handoffPlanRef.flatMap { ref in model.handoffPlan(id: ref.planID)?.steps.first { $0.id.lowercased() == ref.stepID.lowercased() }?.title }
        return .init(trigger: trigger, project: model.project(chat.projectID)?.name ?? "", chat: chat.title, planStep: step, lastOutcome: chat.lastTurnOutcome?.rawValue,
                     summary: chat.currentTurnCheck?.summary ?? chat.recap, lastOutput: output.isEmpty ? nil : output)
    }

    // MARK: - Phase B

    private struct TriageFailure: Error { let cause: ParkCause }

    /// One answer within `triageTimeout`, which covers the limits and every model.
    private func triage(_ input: String, project projectID: UUID) async throws -> CoordinatorWakeupVerdict {
        let answer = WorkspaceModel.FirstAnswer(), limit = triageTimeout
        let work = Task {
            defer { answer.finish() }
            let targets = await connectedTargets(project: projectID)
            try Task.checkCancellation()
            guard !targets.isEmpty else { throw TriageFailure(cause: .noAgent) }
            return try await ask(targets, input)
        }
        let timer = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            answer.finish(timedOut: true)
        }
        defer { work.cancel(); timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { answer.continuation = $0 }
        } onCancel: { Task { @MainActor in answer.finish() } }
        try Task.checkCancellation()
        // A model that ignores the cancellation must not hold the chat.
        guard !answer.timedOut else { throw TriageFailure(cause: .timedOut) }
        return try await work.value
    }

    private func ask(_ targets: [WorkspaceModel.TurnTriageTarget], _ input: String) async throws -> CoordinatorWakeupVerdict {
        try await model.runCoordinatorGeneration(targets) { target in
            try Task.checkCancellation()
            if let generationOverride { return try await generationOverride(target, input) }
            guard let client = model.client(target.connection) else { return nil }
            return try await AgentGenerationRunner(integration: client.integration).coordinatorWakeupTriage(
                input: input, model: target.model, route: target.route,
                environment: model.generationEnvironment(connection: target.connection, workspace: ".wakeup-triage-workspace")).verdict
        }
    }

    /// The connected models with quota that may see this project, best first; never one of an agent that the project does not allow.
    func connectedTargets(project projectID: UUID) async -> [WorkspaceModel.TurnTriageTarget] {
        guard let project = model.project(projectID) else { return [] }
        let used = Set(model.state.chats.filter { $0.projectID == projectID && !$0.isCoordinator && !$0.isWakeupAudit }.compactMap { $0.nativeSession?.connection.agent })
        let allowed = AutonomyBacklogGroomer.allowedProviders(for: project, chatAgents: used)
        var targets: [WorkspaceModel.TurnTriageTarget] = []
        for candidate in CoordinatorWakeupTriage.candidates(primary: model.state.resolvedCoordinatorWakeupModel, allowed: allowed) {
            for connection in model.agentIDs where connection.agent == candidate.agent {
                let status = model.agentState(connection)
                guard status.connected, status.authenticated, model.client(connection) != nil else { continue }
                let offered = model.modelCatalog(connection)?.runnable.map(\.id) ?? status.models.map(\.id)
                guard AutonomyQuotaRouter.pin([candidate.model], offered: offered) != nil,
                      await model.freshCoordinatorQuota(connection, model: candidate.model, now: now) == .allowed else { continue }
                targets.append(.init(connection: connection, model: candidate.model, route: .direct))
            }
        }
        return targets
    }

    // MARK: - Phase C

    private func act(_ claim: CoordinatorWakeupClaim, _ verdict: CoordinatorWakeupVerdict, chat: Chat, expected: CoordinatorDeliveryGuard.Expectation, evidence: String) async {
        var claim = claim
        guard claim.trigger.allowedActions.contains(verdict.action) else { return await park(claim, .notAllowed, evidence: evidence) }
        switch verdict.action {
        case .noAction: return await settle(claim, .nothingToDo, evidence: evidence)
        case .parkToDecisions: return await park(claim, .verdict(verdict.parkReason ?? .unclearCause), evidence: evidence)
        case .advancePlanStep where verdict.stepStatus != .finished: return await park(claim, .notAllowed, evidence: evidence)
        case .continueWithStandardTemplate, .resumePlan, .advancePlanStep: break
        }
        let launch = await gate(chat)
        guard !Task.isCancelled else { return }
        guard let launch else { return await park(claim, .gate(.routeUnavailable), evidence: evidence) }
        if let refusal = launch.refusal { return await park(claim, .gate(refusal), evidence: evidence) }

        runs[claim.idempotencyKey]?.isActing = true
        guard await move(&claim, to: .executing) else { return }
        // Compare and send: nothing suspends between this check and the action.
        guard let chat = target(chat.id) else { return await settle(claim, .chatWentOn, evidence: evidence) }
        switch decision(chat, expected: expected) {
        case .allow: break
        case .deferred: return await settle(claim, .chatWentOn, evidence: evidence)
        case .blocked: return await park(claim, .chatHeld, evidence: evidence)
        }
        guard refusal(chat.id) == nil else { return await park(claim, .repeated, evidence: evidence) }
        if verdict.action == .continueWithStandardTemplate {
            await continueChat(claim, chat, launch: launch, evidence: evidence)
        } else { await resumePlan(claim, chat, advances: verdict.action == .advancePlanStep, evidence: evidence) }
    }

    func gate(_ chat: Chat) async -> AutonomyLaunchGate.Decision? {
        guard let connection = chat.nativeSession?.connection else { return nil }
        let unknownLaunches = try? await model.autonomyIntake.ledger.unknownQuotaLaunches()
        await model.loadQuotaMemory()
        return await AutonomyLaunchGate.evaluateContinuation(
            agent: connection, model: model.dispatchModel(chat), effort: model.dispatchEffort(chat), now: now,
            conditions: {
                .init(state: model.state, liveSlots: model.autonomyDeployment.isDrainingForAutonomousRestart ? .max : model.autonomousSlotsInUse(), realAttempts: 0,
                      unknownQuotaLaunches: unknownLaunches, maxWorkerCeiling: model.tierMaxWorkers)
            },
            access: {
                guard let current = model.chat(chat.id), let project = model.project(current.projectID), let support = model.agentState(connection).descriptor?.permissions else { return nil }
                return .init(role: current.resolvedRole(in: project, catalog: model.roleCatalog),
                             profile: current.permissions(in: model.accessProject(project, for: current), catalog: model.roleCatalog, sharedRoots: model.sharedRoots),
                             runsUnderExternalBoundary: model.runsUnderExternalBoundary(current), permissions: support)
            },
            quota: { self.model.coordinatorQuota($0, model: $1, now: self.now) },
            refreshQuota: { await self.model.freshCoordinatorQuota($0, model: $1, now: self.now) })
    }

    private func continueChat(_ claim: CoordinatorWakeupClaim, _ chat: Chat, launch: AutonomyLaunchGate.Decision, evidence: String) async {
        guard let project = model.project(chat.projectID), let connection = chat.nativeSession?.connection else { return await park(claim, .notDelivered, evidence: evidence) }
        guard model.consumeAutonomyQueueBudget(now: now) else { return await park(claim, .gate(.budgetSpent), evidence: evidence) }
        // Taken before the message, so an unknown outcome counts too.
        model.updateAntiLoop {
            $0.prune(keeping: Set(model.state.chats.map(\.id)))
            $0.recordAction(chatID: chat.id, now: now)
        }
        if launch.hasUnknownQuota {
            guard await model.consumeUnknownQuotaLaunch(connection, model: model.dispatchModel(chat)) else { return await park(claim, .gate(.quotaUnknown), evidence: evidence) }
            // The ledger answered meanwhile, so the chat is compared once more.
            guard let current = target(chat.id), decision(current, expected: version(chat)) == .allow else { return await settle(claim, .chatWentOn, evidence: evidence) }
        }
        let action = claim.id.uuidString, text = CoordinatorWakeupTriage.standardContinueTemplate
        let outcome = await model.deliver(text: text, project: project, threadID: chat.id, localID: "local-user:coordinator:" + action, selectedModel: model.dispatchModel(chat),
                                          selectedEffort: model.dispatchEffort(chat), afterInterrupt: chat.lastTurnOutcome == .cancelled, origin: .coordinator, coordinatorActionID: action)
        if outcome == .accepted { await delivered(claim) }
        model.updateAntiLoop { $0.recordOutcome(chatID: chat.id, failed: outcome != .accepted) }
        model.logCoordinatorAction(id: action, kind: .continueChat, mode: .autonomous, outcome: outcome == .accepted ? .done : outcome == .rejected ? .failed : .uncertain, chat: chat,
                                   summary: text, reason: claim.verdict?.explanation ?? "")
        guard outcome == .accepted else { return await park(claim, outcome == .rejected ? .notDelivered : .uncertain, evidence: evidence) }
        if model.queuePauseOwner(threadID: chat.id) == .coordinator {
            model.releaseQueue(chat.id)
            model.scheduleQueue(threadID: chat.id)
        }
        // The plan goes on after this turn as after any other.
        if claim.trigger == .planStepFailed, let ref = chat.handoffPlanRef { model.resumeHandoffPlanAutoAdvance(planID: ref.planID) }
        await settle(claim, .continued, evidence: evidence)
    }

    /// The plan's own rules decide: a changed plan or role, unmerged work or a refusal of the gate stops it again.
    private func resumePlan(_ claim: CoordinatorWakeupClaim, _ chat: Chat, advances: Bool, evidence: String) async {
        guard let planID = chat.handoffPlanRef?.planID.lowercased(), model.handoffPlanControl(for: planID).pausedReason == .turnFailed,
              model.resumeHandoffPlanAutoAdvance(planID: planID) else { return await park(claim, .planRefused, evidence: evidence) }
        model.updateAntiLoop { $0.recordAction(chatID: chat.id, now: now) }
        await delivered(claim)
        if advances {
            if let next = model.handoffPlan(id: planID).flatMap({ model.remainingStepsForAutoAdvanceReview(plan: $0).first }) {
                model.mutateHandoffPlanControl(for: planID) { $0.evaluatedAutoAdvanceStepIDs.remove(next.id.lowercased()) }
            }
            await model.evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: chat.id, status: .completed, hasError: false, wasStopped: false)
        } else { await model.continueHandoffPlanAfterWait(planID) }
        let paused = model.handoffPlanControl(for: planID).pausedReason
        model.updateAntiLoop { $0.recordOutcome(chatID: chat.id, failed: paused != nil) }
        guard paused == nil || paused?.isAutoResumableByQueue == true else { return await park(claim, .planRefused, evidence: evidence) }
        await settle(claim, .planResumed, evidence: evidence)
    }

    private func delivered(_ claim: CoordinatorWakeupClaim) async {
        let date = now
        _ = await model.autonomyIntake.commit { try await $0.markWakeupDelivered(claim.id, now: date) }
    }

    // MARK: - Records

    private func settle(_ claim: CoordinatorWakeupClaim, _ result: Result, evidence: String? = nil) async {
        let title = chatTitle(claim), outcome = switch result {
        case .continued: L10n.text("Координатор продолжил чат «\(title)»", "The coordinator continued the chat \"\(title)\"")
        case .planResumed: L10n.text("Координатор продолжил план чата «\(title)»", "The coordinator resumed the plan of the chat \"\(title)\"")
        case .nothingToDo: L10n.text("Сбой в чате «\(title)» не требует действий", "The failure in the chat \"\(title)\" needs no action")
        case .chatWentOn: L10n.text("Чат «\(title)» изменился, разбор сбоя закрыт", "The chat \"\(title)\" changed, so its failure was closed")
        }
        await finish(claim, to: .done, title: outcome, cause: nil, evidence: evidence)
    }

    private func park(_ claim: CoordinatorWakeupClaim, _ cause: ParkCause, evidence: String? = nil) async {
        let title = chatTitle(claim)
        model.recordPlanDecision(tool: Self.tool, reason: AgentCapabilityRecord.Reason.autonomyWakeupParked, target: "\(cause.code) \(claim.sourceID)", allowed: false,
                                 projectID: claim.projectID, requestID: claim.id.uuidString, turnID: nil, source: "autonomy")
        AppLog.lifecycle.notice("The failure of \(claim.sourceID, privacy: .public) waits for the user: \(cause.code, privacy: .public)")
        await finish(claim, to: .parked, title: L10n.text("Чат «\(title)» остановился и ждёт тебя", "The chat \"\(title)\" stopped and waits for you"),
                     cause: cause.localizedDescription(), evidence: evidence)
    }

    /// The log, the entry in Overview and then the claim: after a crash the same records are written again under the same IDs.
    private func finish(_ claim: CoordinatorWakeupClaim, to phase: CoordinatorWakeupClaim.Phase, title: String, cause: String?, evidence: String?) async {
        let detail = [cause, claim.verdict?.explanation].compactMap(\.self).joined(separator: "\n\n"), date = now
        let auditID = await saveAudit(claim, title: title, detail: detail, evidence: evidence)
        // An existing kind: this event has no plan ID, so the plan queue never closes it.
        let event = OverviewAutonomyEvent(episodeKey: claim.idempotencyKey, kind: phase == .parked ? .queueBlocked : .digest, tone: phase == .parked ? .warning : .info, title: title,
                                          detail: detail.isEmpty ? nil : detail, projectID: claim.projectID, chatID: auditID, createdAt: date)
        guard await model.autonomyIntake.recordOverviewEvent(event) != nil else { return }
        _ = await model.autonomyIntake.commit {
            try await $0.moveWakeupClaim(claim.id, from: claim.phase, to: phase, verdict: claim.verdict, auditChatID: auditID, now: date)
        }
        model.refreshDockBadge()
        model.mobileRemote.requestPublication(immediate: true)
    }
    private func chatTitle(_ claim: CoordinatorWakeupClaim) -> String {
        let title = model.chat(String(claim.sourceID.dropFirst(Self.sourcePrefix.count)))?.title ?? L10n.text("удалённый чат", "deleted chat")
        return CodingWorkerRedaction.redact(title)
    }

    /// An archived chat without an engine session, one for each claim. Nil when it could not be saved: the entry in Overview matters more.
    private func saveAudit(_ claim: CoordinatorWakeupClaim, title: String, detail: String, evidence: String?) async -> String? {
        let source = model.chat(String(claim.sourceID.dropFirst(Self.sourcePrefix.count))), id = claim.id.uuidString
        guard let projectID = claim.projectID, model.project(projectID) != nil,
              let connection = source?.nativeSession?.connection ?? model.agentIDs.first else { return nil }
        let session = AgentSessionReference(connection: connection, nativeID: "wakeup-" + id.lowercased())
        if model.chat(id) == nil {
            // For the user's questions: a model of the agent that would answer.
            var chat = Chat(session: session, projectID: projectID, title: title, model: source?.model ?? model.resolvedDefaultModel(connection, project: projectID))
            chat.effort = source?.effort
            chat.id = id; chat.autonomyRoleKind = .wakeupAudit
            chat.roleID = AgentRoleID.reader; chat.accessMode = .standard; chat.inheritsProjectAccess = false
            chat.updated = now; chat.archived = true; chat.autoArchivedAt = now
            model.state.chats.append(chat)
        }
        var items = evidence.map { [TranscriptItem(id: "evidence:" + id, kind: "user", text: $0, origin: .system, createdAt: now)] } ?? []
        let verdict = claim.verdict.map { "\n\n" + $0.action.rawValue + ($0.parkReason.map { " · " + $0.rawValue } ?? "") } ?? ""
        let link = source.map { "\n\nswitchboard-chat:" + $0.id } ?? ""
        items.append(TranscriptItem(id: "result:" + id, kind: "assistant", text: title + (detail.isEmpty ? "" : "\n\n" + detail) + verdict + link, createdAt: now))
        for index in items.indices { items[index].turnID = id }
        do {
            try await model.store.save(model.state)
            try await model.store.saveTranscript(LocalHistory.snapshot(conversation: ConversationID(id), source: session, items: items, completeness: .complete))
            return id
        } catch {
            AppLog.lifecycle.error("The log of a wakeup was not saved: \(error.localizedDescription, privacy: .public)")
            return model.chat(id)?.id
        }
    }

    /// What the app wrote into the log itself, before any message of the user.
    static func log(of auditID: String, in items: [TranscriptItem]) -> [TranscriptItem] { items.filter { $0.turnID == auditID } }
    static var auditNotice: String {
        let days = Int(auditRetention / 86_400)
        return L10n.text("Журнал разбора сбоя. Он остаётся в архиве и удаляется, если \(days) дней не меняется. Здесь можно задать вопрос: агент ответит в роли «\(AgentRoleCatalog.preset(AgentRoleID.reader).title)».",
                         "The log of a failure. It stays in the archive and is deleted after \(days) days without changes. You can ask about it here: the agent answers in the \(AgentRoleCatalog.preset(AgentRoleID.reader).title) role.")
    }
    static var takeoverAuditNotice: String {
        let days = Int(auditRetention / 86_400)
        return L10n.text("Журнал авто-ответа после 5 мин простоя. Он остаётся в архиве и удаляется, если \(days) дней не меняется. Здесь можно задать вопрос: агент ответит в роли «\(AgentRoleCatalog.preset(AgentRoleID.reader).title)».",
                         "The log of a 5-minute idle auto-reply. It stays in the archive and is deleted after \(days) days without changes. You can ask about it here: the agent answers in the \(AgentRoleCatalog.preset(AgentRoleID.reader).title) role.")
    }

    /// The user wrote in the chat, so its failure or takeover decision is in their hands.
    func resolveEvents(ofChat chatID: String) {
        let wakeupPrefix = CoordinatorWakeupClaim.key(sourceID: Self.sourcePrefix + chatID, failureFingerprint: "")
        let takeoverPrefix = AssistantEpisodeKey.idleQuestion(chatID: chatID, turnFingerprint: "")
        for event in model.autonomyIntake.unsettledOverviewEvents where event.episodeKey.hasPrefix(wakeupPrefix) || event.episodeKey.hasPrefix(takeoverPrefix) {
            model.autonomyIntake.resolveOverviewEvent(id: event.id)
        }
    }

    /// The same for the log of the failure or takeover.
    func resolveEvents(ofAudit auditID: String) {
        for event in model.autonomyIntake.unsettledOverviewEvents where event.chatID == auditID { model.autonomyIntake.resolveOverviewEvent(id: event.id) }
    }

    // MARK: - 5-Minute Idle Chat Takeover

    private var mayRunIdleTakeover: Bool {
        !model.shuttingDown && !model.restartRequested && model.restartWaitingChatIDs.isEmpty
            && model.state.isCoordinatorAutonomyEnabled && model.state.isIdleChatTakeoverEnabled
            && model.state.autonomyCircuitBreaker?.isOpen != true
    }

    /// Evaluates idle chats waiting on an open text question after 5 minutes of Mac + Switchboard + Web inactivity.
    func reconcileIdleTakeovers() {
        ensureIdleTakeoverRolloutTimestamp()
        guard mayRunIdleTakeover else { return }
        let current = now
        let effectiveActivity = model.userActivityClock.effectiveLastActivityAt(at: current)
        guard AutonomyIdleWindow().isChatTakeoverOpen(now: current, lastActivityAt: effectiveActivity) else { return }
        let scope = model.state.resolvedIdleChatTakeoverScope
        let enabledAt = model.state.idleTakeoverEnabledAt
        for chat in model.state.chats {
            guard isIdleTakeoverCandidate(chat, scope: scope, enabledAt: enabledAt, now: current) else { continue }
            let turnID = Self.fingerprint(chat)
            let key = AssistantEpisodeKey.idleQuestion(chatID: chat.id, turnFingerprint: turnID)
            guard takeoverRuns[key] == nil, !model.assistantEngine.isTaken(key) else { continue }
            if model.assistantObservesProject(chat.projectID) {
                model.assistantEngine.offer(.init(episodeKey: key, projectID: chat.projectID, trigger: .idleQuestion, occurredAt: chat.updated, title: chat.title,
                                                  details: chat.currentTurnCheck?.summary, chatID: chat.id))
            }
            if model.assistantOwnsProject(chat.projectID) { continue }
            takeoverRuns[key] = Task { [model] in
                let router = model.wakeups
                await router.runIdleTakeover(chatID: chat.id, turnID: turnID, key: key)
                router.takeoverRuns[key] = nil
                router.takeoverActing.remove(key)
            }
        }
    }

    func ensureIdleTakeoverRolloutTimestamp() {
        guard model.state.isIdleChatTakeoverEnabled, model.state.idleTakeoverEnabledAt == nil else { return }
        model.state.idleTakeoverEnabledAt = now
        model.persist()
    }

    private func isIdleTakeoverCandidate(_ chat: Chat, scope: CoordinatorDeliveryGuard.Scope, enabledAt: Date?, now: Date) -> Bool {
        guard isEligible(chat), !chat.disableIdleTakeover,
              !model.isBusy(threadID: chat.id), !model.isSending(threadID: chat.id), !model.isChangingChat(chat.id),
              !model.codingWorkerHoldsChat(chat.id), !model.isCrossReviewActive(chatID: chat.id),
              chat.turnInFlightID == nil, chat.limitResume?.isArmed != true,
              !model.queuedMessages.contains(where: { $0.threadID == chat.id }),
              chat.lastTurnOutcome == .completed, chat.lastTurnFailed != true,
              chat.currentTurnCheck?.waits == true,
              !model.chatHasBlockingCard(chat.id) else { return false }
        if let enabledAt, chat.updated < enabledAt { return false }
        let age = now.timeIntervalSince(chat.updated)
        guard age >= AutonomyIdleWindow.chatTakeoverIdle, age < CoordinatorTakeoverTriage.maximumTurnAge else { return false }
        let expected = takeoverExpectation(chat, at: now)
        return takeoverDeliveryDecision(chat, expected: expected, scope: scope, now: now) == .allow
    }

    func takeoverExpectation(_ chat: Chat, at date: Date) -> CoordinatorDeliveryGuard.Expectation {
        .init(lastTurnID: Self.fingerprint(chat), userActivityAt: model.userActivityClock.deliveryGuardActivityAt(at: date))
    }

    func takeoverDeliveryDecision(_ chat: Chat, expected: CoordinatorDeliveryGuard.Expectation,
                                  scope: CoordinatorDeliveryGuard.Scope, now: Date) -> CoordinatorDeliveryGuard.Decision {
        var facts = CoordinatorDeliveryGuard.ChatFacts(current: takeoverExpectation(chat, at: now))
        facts.hasBlockingCard = model.chatHasBlockingCard(chat.id)
        facts.isOptedOut = chat.disableIdleTakeover
        facts.isCoordinatorOrPlanWork = chat.isLaunchedByCoordinator || chat.handoffPlanRef != nil
        facts.isInAutonomousProject = model.project(chat.projectID)?.resolvedAutonomyMode != .off
        facts.draftUpdatedAt = model.chatDraftUpdatedAt[chat.id]
        return CoordinatorDeliveryGuard.decide(facts, expected: expected, scope: scope, now: now)
    }

    private func runIdleTakeover(chatID: String, turnID: String, key: String) async {
        let startNow = now
        let existing = await model.autonomyIntake.commit { try await $0.takeoverTriage(chatID: chatID, turnID: turnID) } ?? nil
        if let existing {
            switch existing.status {
            case .decided, .unknown:
                return
            case .deferred:
                guard existing.attemptCount < CoordinatorTakeoverTriage.maximumAttempts,
                      startNow.timeIntervalSince(existing.decidedAt) >= AutonomyIdleWindow.chatTakeoverIdle else { return }
            case .timedOut:
                guard existing.attemptCount < CoordinatorTakeoverTriage.maximumAttempts else { return }
            }
        }
        guard await model.claimEpisodeForLegacy(key) else { return }
        let attempt = (existing?.attemptCount ?? 0) + 1
        let scope = model.state.resolvedIdleChatTakeoverScope
        guard !Task.isCancelled, mayRunIdleTakeover,
              let chat = model.chat(chatID), Self.fingerprint(chat) == turnID,
              isIdleTakeoverCandidate(chat, scope: scope, enabledAt: model.state.idleTakeoverEnabledAt, now: startNow) else { return }

        if let loopRefusal = refusal(chatID) {
            switch loopRefusal {
            case .coolingDown:
                return
            case .needsUserTurn, .repeatedFailures, .turnAlreadyRecovered:
                await escalateIdleTakeover(
                    chat: chat, turnID: turnID, key: key, verdict: nil, attempt: attempt,
                    cause: L10n.text("Достигнут лимит авто-ответов координатора в этом чате (\(CoordinatorAntiLoopState.maximumConsecutiveActions) подряд). Нужен твой ответ.",
                                     "Reached the coordinator auto-reply limit in this chat (\(CoordinatorAntiLoopState.maximumConsecutiveActions) in a row). Your reply is needed."),
                    code: "anti_loop", evidence: nil, persistStatus: .decided
                )
                return
            }
        }

        guard model.consumeCoordinatorBudget(.idleTakeover, now: startNow) else { return }
        let expected = takeoverExpectation(chat, at: startNow)
        let (evidence, offeredOptions) = await collectTakeoverEvidence(chat)
        guard !Task.isCancelled else { return }

        let input: String
        let verdict: CoordinatorTakeoverVerdict
        do {
            input = try CoordinatorTakeoverTriage.encode(evidence)
            let raw = try await triageTakeover(input, project: chat.projectID)
            if raw.action == .selectOption {
                guard let idx = raw.optionIndex, offeredOptions.contains(where: { $0.index == idx }) else {
                    throw TriageFailure(cause: .notAllowed)
                }
            }
            verdict = CoordinatorTakeoverVerdict(
                action: raw.action, optionIndex: raw.optionIndex, escalationReason: raw.escalationReason,
                explanation: CoordinatorWakeupTriage.explanation(raw.explanation)
            )
        } catch {
            guard !Task.isCancelled else { return }
            let cause = (error as? TriageFailure)?.cause ?? .triageFailed
            let input = try? CoordinatorTakeoverTriage.encode(evidence)
            if cause == .timedOut {
                if attempt < CoordinatorTakeoverTriage.maximumAttempts {
                    let record = CoordinatorTakeoverTriageRecord(chatID: chatID, turnID: turnID, status: .timedOut, verdict: nil, decidedAt: now, attemptCount: attempt)
                    _ = await model.autonomyIntake.commit { try await $0.saveTakeoverTriage(record) }
                    return
                }
                await escalateIdleTakeover(
                    chat: chat, turnID: turnID, key: key, verdict: nil, attempt: attempt,
                    cause: L10n.text("Оценка вопроса в чате не уложилась в отведённое время после повтора.",
                                     "Evaluating the question in the idle chat timed out after retry."),
                    code: "timed_out", evidence: input, persistStatus: .timedOut
                )
                return
            }
            await escalateIdleTakeover(
                chat: chat, turnID: turnID, key: key, verdict: nil, attempt: attempt,
                cause: cause.localizedDescription(), code: cause.code, evidence: input, persistStatus: .decided
            )
            return
        }

        guard !Task.isCancelled else { return }
        model.recordPlanDecision(tool: Self.takeoverTool, reason: AgentCapabilityRecord.Reason.autonomyIdleTakeoverTriaged,
                                 target: "\(verdict.action.rawValue) chat:\(chatID)", allowed: true,
                                 outcome: .succeeded, projectID: chat.projectID, requestID: key, turnID: turnID, source: "autonomy")

        switch verdict.action {
        case .noAction:
            let record = CoordinatorTakeoverTriageRecord(chatID: chatID, turnID: turnID, status: .decided, verdict: verdict, decidedAt: now, attemptCount: attempt)
            _ = await model.autonomyIntake.commit { try await $0.saveTakeoverTriage(record) }
            return
        case .escalateToDecisions:
            await escalateIdleTakeover(
                chat: chat, turnID: turnID, key: key, verdict: verdict, attempt: attempt,
                cause: takeoverEscalationDescription(verdict.escalationReason ?? .unclearQuestion),
                code: (verdict.escalationReason ?? .unclearQuestion).rawValue, evidence: input, persistStatus: .decided
            )
            return
        case .selectOption, .useRecommendedDefault:
            break
        }

        guard let replyText = CoordinatorTakeoverTriage.replyText(for: verdict, offeredOptions: offeredOptions) else {
            await escalateIdleTakeover(
                chat: chat, turnID: turnID, key: key, verdict: verdict, attempt: attempt,
                cause: ParkCause.notAllowed.localizedDescription(), code: "invalid_option", evidence: input, persistStatus: .decided
            )
            return
        }

        let launch = await gate(chat)
        guard !Task.isCancelled else { return }
        guard let launch else {
            await escalateIdleTakeover(chat: chat, turnID: turnID, key: key, verdict: verdict, attempt: attempt,
                                       cause: AutonomyLaunchGate.Refusal.routeUnavailable.localizedDescription(),
                                       code: "gate_routeUnavailable", evidence: input, persistStatus: .decided)
            return
        }
        if let gateRefusal = launch.refusal {
            await escalateIdleTakeover(chat: chat, turnID: turnID, key: key, verdict: verdict, attempt: attempt,
                                       cause: gateRefusal.localizedDescription(), code: "gate_\(gateRefusal)", evidence: input, persistStatus: .decided)
            return
        }

        // Compare-and-send right before delivery: nothing suspends between this check and the send.
        let deliverNow = now
        guard mayRunIdleTakeover,
              let currentChat = model.chat(chatID),
              !model.isBusy(threadID: chatID), !model.isSending(threadID: chatID), !model.isChangingChat(chatID),
              !model.codingWorkerHoldsChat(chatID), !model.isCrossReviewActive(chatID: chatID),
              currentChat.turnInFlightID == nil, !model.queuedMessages.contains(where: { $0.threadID == chatID }),
              let project = model.project(currentChat.projectID),
              let connection = currentChat.nativeSession?.connection else {
            let record = CoordinatorTakeoverTriageRecord(chatID: chatID, turnID: turnID, status: .deferred, verdict: verdict, decidedAt: deliverNow, attemptCount: attempt)
            _ = await model.autonomyIntake.commit { try await $0.saveTakeoverTriage(record) }
            return
        }
        let cas = takeoverDeliveryDecision(currentChat, expected: expected, scope: model.state.resolvedIdleChatTakeoverScope, now: deliverNow)
        switch cas {
        case .allow:
            break
        case .deferred, .blocked(.freshDraft), .blocked(.turnChanged), .blocked(.userActive):
            let record = CoordinatorTakeoverTriageRecord(chatID: chatID, turnID: turnID, status: .deferred, verdict: verdict, decidedAt: deliverNow, attemptCount: attempt)
            _ = await model.autonomyIntake.commit { try await $0.saveTakeoverTriage(record) }
            return
        case .blocked(.blockingCard), .blocked(.optedOut), .blocked(.outOfScope):
            let record = CoordinatorTakeoverTriageRecord(chatID: chatID, turnID: turnID, status: .decided, verdict: verdict, decidedAt: deliverNow, attemptCount: attempt)
            _ = await model.autonomyIntake.commit { try await $0.saveTakeoverTriage(record) }
            return
        }
        if refusal(chatID) != nil {
            await escalateIdleTakeover(
                chat: currentChat, turnID: turnID, key: key, verdict: verdict, attempt: attempt,
                cause: L10n.text("Достигнут лимит авто-ответов координатора в этом чате. Нужен твой ответ.",
                                 "Reached the coordinator auto-reply limit in this chat. Your reply is needed."),
                code: "anti_loop", evidence: input, persistStatus: .decided
            )
            return
        }

        if launch.hasUnknownQuota {
            guard await model.consumeUnknownQuotaLaunch(connection, model: model.dispatchModel(currentChat)) else {
                await escalateIdleTakeover(chat: currentChat, turnID: turnID, key: key, verdict: verdict, attempt: attempt,
                                           cause: AutonomyLaunchGate.Refusal.quotaUnknown.localizedDescription(),
                                           code: "gate_quotaUnknown", evidence: input, persistStatus: .decided)
                return
            }
            guard let refreshed = model.chat(chatID),
                  takeoverDeliveryDecision(refreshed, expected: expected, scope: model.state.resolvedIdleChatTakeoverScope, now: now) == .allow else {
                let record = CoordinatorTakeoverTriageRecord(chatID: chatID, turnID: turnID, status: .deferred, verdict: verdict, decidedAt: now, attemptCount: attempt)
                _ = await model.autonomyIntake.commit { try await $0.saveTakeoverTriage(record) }
                return
            }
        }

        takeoverActing.insert(key)
        model.updateAntiLoop {
            $0.prune(keeping: Set(model.state.chats.map(\.id)))
            $0.recordAction(chatID: chatID, now: now)
        }
        let actionID = UUID().uuidString
        let outcome = await model.deliver(
            text: replyText, project: project, threadID: chatID, localID: "local-user:takeover:" + actionID,
            selectedModel: model.dispatchModel(currentChat), selectedEffort: model.dispatchEffort(currentChat),
            origin: .coordinatorAutoReply, coordinatorActionID: actionID
        )
        model.updateAntiLoop { $0.recordOutcome(chatID: chatID, failed: outcome != .accepted) }
        model.logCoordinatorAction(
            id: actionID, kind: .sendMessage, mode: .autonomous,
            outcome: outcome == .accepted ? .done : outcome == .rejected ? .failed : .uncertain,
            chat: currentChat, summary: replyText, reason: verdict.explanation
        )

        let delivered = outcome == .accepted
        let safeTitle = CodingWorkerRedaction.redact(currentChat.title)
        let title = delivered
            ? L10n.text("Авто-ответ координатора в чате «\(safeTitle)»", "Coordinator auto-reply in \"\(safeTitle)\"")
            : L10n.text("Не удалось отправить авто-ответ в «\(safeTitle)»", "Could not send auto-reply to \"\(safeTitle)\"")
        let detail = delivered
            ? [verdict.explanation, L10n.text("Отправлено: ", "Sent: ") + replyText].filter { !$0.isEmpty }.joined(separator: "\n\n")
            : [ParkCause.notDelivered.localizedDescription(), verdict.explanation].filter { !$0.isEmpty }.joined(separator: "\n\n")
        let auditID = await saveTakeoverAudit(chat: currentChat, auditUUID: UUID(uuidString: actionID) ?? UUID(), title: title, detail: detail, verdict: verdict, evidence: input)
        let date = now
        let event = OverviewAutonomyEvent(
            episodeKey: key, kind: delivered ? .digest : .queueBlocked, tone: delivered ? .info : .warning,
            title: title, detail: detail.isEmpty ? nil : detail, projectID: currentChat.projectID,
            chatID: auditID, createdAt: date
        )
        _ = await model.autonomyIntake.recordOverviewEvent(event)
        let record = CoordinatorTakeoverTriageRecord(chatID: chatID, turnID: turnID, status: .decided, verdict: verdict, decidedAt: date, attemptCount: attempt, auditChatID: auditID)
        _ = await model.autonomyIntake.commit { try await $0.saveTakeoverTriage(record) }
        model.recordPlanDecision(
            tool: Self.takeoverTool,
            reason: delivered ? AgentCapabilityRecord.Reason.autonomyIdleTakeoverDelivered : AgentCapabilityRecord.Reason.autonomyIdleTakeoverEscalated,
            target: "\(verdict.action.rawValue) chat:\(chatID)", allowed: delivered,
            outcome: delivered ? .succeeded : .failed, projectID: currentChat.projectID, requestID: actionID, turnID: turnID, source: "autonomy"
        )
        model.refreshDockBadge()
        model.mobileRemote.requestPublication(immediate: true)
    }

    func collectTakeoverEvidence(_ chat: Chat) async -> (CoordinatorTakeoverTriage.Evidence, [CoordinatorTakeoverTriage.OfferedOption]) {
        let items = ((try? await model.store.loadTranscript(conversationID: chat.id)) ?? nil).map(LocalHistory.items) ?? []
        let nonUser = items.suffix(12).filter { $0.kind != "user" }
        let output = nonUser.map(\.text).joined(separator: "\n")
        let lastAssistant = items.last(where: { $0.kind == "assistant" })?.text ?? output
        let options = CoordinatorTakeoverTriage.extractOptions(from: lastAssistant)
        let step = chat.handoffPlanRef.flatMap { ref in model.handoffPlan(id: ref.planID)?.steps.first { $0.id.lowercased() == ref.stepID.lowercased() }?.title }
        let questionText = [chat.currentTurnCheck?.question?.text, chat.currentTurnCheck?.question?.context].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n")
        let evidence = CoordinatorTakeoverTriage.Evidence(
            project: model.project(chat.projectID)?.name ?? "",
            chat: chat.title,
            planStep: step,
            question: questionText.isEmpty ? chat.currentTurnCheck?.summary : questionText,
            lastOutput: output.isEmpty ? nil : output,
            offeredOptions: options
        )
        return (evidence, options)
    }

    private func triageTakeover(_ input: String, project projectID: UUID) async throws -> CoordinatorTakeoverVerdict {
        let answer = WorkspaceModel.FirstAnswer(), limit = takeoverTriageTimeout
        let work = Task {
            defer { answer.finish() }
            let targets = await connectedTargets(project: projectID)
            try Task.checkCancellation()
            guard !targets.isEmpty else { throw TriageFailure(cause: .noAgent) }
            return try await askTakeover(targets, input)
        }
        let timer = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            answer.finish(timedOut: true)
        }
        defer { work.cancel(); timer.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { answer.continuation = $0 }
        } onCancel: { Task { @MainActor in answer.finish() } }
        try Task.checkCancellation()
        guard !answer.timedOut else { throw TriageFailure(cause: .timedOut) }
        return try await work.value
    }

    private func askTakeover(_ targets: [WorkspaceModel.TurnTriageTarget], _ input: String) async throws -> CoordinatorTakeoverVerdict {
        try await model.runCoordinatorGeneration(targets) { target in
            try Task.checkCancellation()
            if let takeoverGenerationOverride { return try await takeoverGenerationOverride(target, input) }
            guard let client = model.client(target.connection) else { return nil }
            return try await AgentGenerationRunner(integration: client.integration).coordinatorTakeoverTriage(
                input: input, model: target.model, route: target.route,
                environment: model.generationEnvironment(connection: target.connection, workspace: ".takeover-triage-workspace")).verdict
        }
    }

    private func takeoverEscalationDescription(_ reason: CoordinatorTakeoverVerdict.EscalationReason) -> String {
        switch reason {
        case .irreversibleAction: L10n.text("Вопрос касается необратимого действия — нужно твоё решение.", "The question involves an irreversible action — your decision is needed.")
        case .needsProductDecision: L10n.text("Вопрос требует продуктового или архитектурного решения.", "The question requires a product or architecture decision.")
        case .restrictedAction: L10n.text("Дальше идёт ограниченное действие, которое может разрешить только пользователь.", "The next step is a restricted action that only the user may authorize.")
        case .missingAccess: L10n.text("Чату не хватает доступа или учётных данных.", "The chat lacks access or credentials.")
        case .unclearQuestion: L10n.text("Вопрос неоднозначен — лучше ответить тебе.", "The question is unclear — left for you.")
        }
    }

    private func escalateIdleTakeover(chat: Chat, turnID: String, key: String, verdict: CoordinatorTakeoverVerdict?, attempt: Int,
                                      cause: String, code: String, evidence: String?, persistStatus: CoordinatorTakeoverTriageRecord.Status) async {
        let safeTitle = CodingWorkerRedaction.redact(chat.title)
        let title = L10n.text("Чат «\(safeTitle)» ждёт твоего решения", "Chat \"\(safeTitle)\" waits for your decision")
        let detail = [cause, verdict?.explanation].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n\n")
        let auditID = await saveTakeoverAudit(chat: chat, auditUUID: UUID(), title: title, detail: detail, verdict: verdict, evidence: evidence)
        let date = now
        let event = OverviewAutonomyEvent(
            episodeKey: key, kind: .userDecision, tone: .warning,
            title: title, detail: detail.isEmpty ? nil : detail,
            projectID: chat.projectID, chatID: auditID, needsAttention: true, createdAt: date
        )
        _ = await model.autonomyIntake.recordOverviewEvent(event)
        let record = CoordinatorTakeoverTriageRecord(chatID: chat.id, turnID: turnID, status: persistStatus, verdict: verdict, decidedAt: date, attemptCount: attempt, auditChatID: auditID)
        _ = await model.autonomyIntake.commit { try await $0.saveTakeoverTriage(record) }
        model.recordPlanDecision(tool: Self.takeoverTool, reason: AgentCapabilityRecord.Reason.autonomyIdleTakeoverEscalated,
                                 target: "\(code) chat:\(chat.id)", allowed: false,
                                 projectID: chat.projectID, requestID: key, turnID: turnID, source: "autonomy")
        model.refreshDockBadge()
        model.mobileRemote.requestPublication(immediate: true)
    }

    private func saveTakeoverAudit(chat source: Chat, auditUUID: UUID, title: String, detail: String,
                                   verdict: CoordinatorTakeoverVerdict?, evidence: String?) async -> String? {
        let id = auditUUID.uuidString
        guard model.project(source.projectID) != nil,
              let connection = source.nativeSession?.connection ?? model.agentIDs.first else { return nil }
        let session = AgentSessionReference(connection: connection, nativeID: "takeover-" + id.lowercased())
        if model.chat(id) == nil {
            var audit = Chat(session: session, projectID: source.projectID, title: title, model: source.model)
            audit.effort = source.effort
            audit.id = id; audit.autonomyRoleKind = .takeoverAudit
            audit.roleID = AgentRoleID.reader; audit.accessMode = .standard; audit.inheritsProjectAccess = false
            audit.updated = now; audit.archived = true; audit.autoArchivedAt = now
            model.state.chats.append(audit)
        }
        var items = evidence.map { [TranscriptItem(id: "evidence:" + id, kind: "user", text: $0, origin: .system, createdAt: now)] } ?? []
        let verdictLine = verdict.map {
            let extra = $0.optionIndex.map { " · option \($0)" } ?? $0.escalationReason.map { " · " + $0.rawValue } ?? ""
            return "\n\n" + $0.action.rawValue + extra
        } ?? ""
        let link = "\n\nswitchboard-chat:" + source.id
        items.append(TranscriptItem(id: "result:" + id, kind: "assistant", text: title + (detail.isEmpty ? "" : "\n\n" + detail) + verdictLine + link, createdAt: now))
        for index in items.indices { items[index].turnID = id }
        do {
            try await model.store.save(model.state)
            try await model.store.saveTranscript(LocalHistory.snapshot(conversation: ConversationID(id), source: session, items: items, completeness: .complete))
            return id
        } catch {
            AppLog.lifecycle.error("The log of an idle takeover was not saved: \(error.localizedDescription, privacy: .public)")
            return model.chat(id)?.id
        }
    }

    // MARK: - Life cycle

    /// Finishes what a stopped run left behind; safe to call again. An action that may have started is never repeated.
    func recoverClaims() async {
        await deleteOldAudits()
        guard model.state.isCoordinatorAutonomyEnabled, model.state.isCoordinatorWakeupEnabled else { return }
        let running = Set(runs.values.map(\.claimID)), date = now
        for (claim, recovery) in await model.autonomyIntake.commit({ try await $0.recoverPendingWakeupClaims(excluding: running, now: date) }) ?? [] {
            switch recovery {
            case .triageAgain: start(claim)
            case .alreadyDelivered: await settle(claim, claim.verdict?.action == .continueWithStandardTemplate ? .continued : .planResumed)
            case .park: await park(claim, .interrupted)
            }
        }
    }
    /// Autonomy is on again. At launch `AutonomyPlanQueueReconciler.start` recovers the claims instead.
    func resume() {
        guard model.planQueue.isReady else { return }
        Task { [model] in await model.wakeups.recoverClaims() }
    }
    /// Stops every triage; its claim stays open for `recoverClaims`. An action under way ends by itself.
    func cancel() {
        for run in runs.values where !run.isActing { run.task?.cancel() }
        cancelIdleTakeovers()
    }
    func cancelIdleTakeovers() {
        for (key, task) in takeoverRuns where !takeoverActing.contains(key) { task.cancel() }
    }
    /// Every run has ended.
    func finished() async {
        for run in Array(runs.values) { await run.task?.value }
        for task in Array(takeoverRuns.values) { await task.value }
    }

    private func deleteOldAudits() async {
        let cutoff = now.addingTimeInterval(-Self.auditRetention)
        let open = Set(model.autonomyIntake.unsettledOverviewEvents.compactMap(\.chatID))
        for chat in model.state.chats where chat.isWakeupAudit && chat.updated < cutoff && !open.contains(chat.id) { await model.deleteChat(chat.id) }
    }
}
