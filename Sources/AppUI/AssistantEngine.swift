import AgentContract
import AppCore
import Foundation

/// Takes episodes of the enabled projects one at a time: budget, quota, one read-only investigation, `AssistantActionGate`, and at most one
/// action. Every step is stored first (`AutonomyLedger`, `assistant_runs`). An action that may have started is never repeated.
///
/// The model only proposes. What happens is decided by the gate and done by fixed code here; none of its prose reaches a chat of the user.
@MainActor
final class AssistantEngine {
    static let tool = "assistant"
    /// `AssistantRunRecord.intentPhase`: what `intentJSON` holds, and for an action how far it came.
    static let episodePhase = "episode", planPhase = "plan", preEffectPhase = "pre_effect", inEffectPhase = "in_effect"
    private nonisolated static let maximumEvidenceLength = 6_000
    private static let quotaCardKey = "assistant-quota-wait"

    /// What the app noticed. The texts are data for the investigator.
    struct Episode: Codable, Hashable, Sendable {
        /// Stable identity of the matter, never free text.
        var episodeKey: String
        var projectID: UUID
        var trigger: AssistantTriggerKind
        var occurredAt: Date
        var title: String
        var details: String?
        var itemKey: String?
        var chatID: String?
        var recovery: AssistantActionGate.Recovery?
        init(episodeKey: String, projectID: UUID, trigger: AssistantTriggerKind, occurredAt: Date, title: String, details: String? = nil, itemKey: String? = nil,
             chatID: String? = nil, recovery: AssistantActionGate.Recovery? = nil) {
            self.episodeKey = episodeKey; self.projectID = projectID; self.trigger = trigger; self.occurredAt = occurredAt
            self.title = CodingWorkerRedaction.redact(title); self.details = details.map { String(CodingWorkerRedaction.redact($0).prefix(AssistantEngine.maximumEvidenceLength)) }
            self.itemKey = itemKey; self.chatID = chatID; self.recovery = recovery
        }
    }

    enum EffectOutcome: Equatable, Sendable {
        case done
        /// The matter went on without the assistant, so nothing was done.
        case superseded
        /// Nothing was done, and the user has to know why.
        case refused(String)
        case uncertain
    }

    /// Why an episode goes to the user.
    private enum Cause {
        case timedOut, unavailable(String), failed(String), quota, urgentBudget, interrupted, uncertain, refused(AssistantActionGate.Refusal), notDone(String), proposed(String)

        var code: String {
            switch self {
            case .timedOut: "timed_out"
            case .unavailable: "unavailable"
            case .failed: "failed"
            case .quota: "quota"
            case .urgentBudget: "urgent_budget"
            case .interrupted: "interrupted"
            case .uncertain: "uncertain"
            case .refused(let refusal): refusal.rawValue
            case .notDone: "not_done"
            case .proposed: "proposed"
            }
        }
        var text: String {
            switch self {
            case .timedOut: L10n.text("Разбор не уложился в отведённое время.", "The investigation took too long.")
            case .unavailable(let reason): L10n.text("Разбор не запускался: ", "The investigation did not start: ") + reason
            case .failed(let reason): L10n.text("Разбор не удался: ", "The investigation failed: ") + reason
            case .quota: L10n.text("Больше 12 часов нет агента с лимитом для этого проекта.", "No agent with quota has been available for this project for over 12 hours.")
            case .urgentBudget: L10n.text("Лимит срочных разборов и починок исчерпан.", "The limit of urgent investigations and repairs is spent.")
            case .interrupted: L10n.text("Приложение несколько раз закрывалось во время разбора.", "The app closed several times during the investigation.")
            case .uncertain: L10n.text("Результат действия неизвестен. Оно не повторялось. Проверь, что изменилось.", "The outcome of the action is unknown. It was not repeated. Check what changed.")
            case .refused(let refusal): Self.text(refusal)
            case .notDone(let reason), .proposed(let reason): reason
            }
        }
        private static func text(_ refusal: AssistantActionGate.Refusal) -> String {
            switch refusal {
            case .redOrSecretPath, .protectedListUnavailable: L10n.text("Дело касается защищённых файлов или действия, которое разрешает только пользователь.", "It touches protected files or an action that only the user may allow.")
            case .requiresPlanGate: L10n.text("Изменение слишком крупное: сначала нужен план и твоё согласие.", "The change is too large: it needs a plan and your approval first.")
            case .itemMismatch, .itemContentChanged, .itemNotEligible, .itemDecidedByUser, .promotionRefused:
                L10n.text("Статус этой задачи ассистент менять не может.", "The assistant may not change the status of this item.")
            case .attemptsSpent, .recursionLimit, .sameFailure: L10n.text("Сбой повторяется после починки.", "The failure came back after a repair.")
            case .codesignFailure: L10n.text("Сбой подписи приложения исправляет только пользователь.", "Only the user repairs a failure of code signing.")
            case .decisionBudgetSpent, .fixBudgetSpent, .urgentBudgetSpent: L10n.text("Лимит действий ассистента исчерпан.", "The limit of the assistant's actions is spent.")
            case .chatNotEligible, .unrestrictedChat, .outsideBoundary, .userActive, .chatOptedOut, .blockingCard:
                L10n.text("В этом чате ассистент не отвечает.", "The assistant does not answer in this chat.")
            case .freeText, .invalidOption: L10n.text("Ассистент может выбрать только вариант, который предложил сам чат.", "The assistant may only choose an option that the chat itself offered.")
            case .projectNotEnabled, .assistantOff, .circuitBreakerOpen: L10n.text("Ассистент сейчас не может действовать в этом проекте.", "The assistant cannot act in this project now.")
            case .invalidPath, .incomplete, .unknown: L10n.text("Предложение ассистента неполное.", "The assistant's proposal is incomplete.")
            }
        }
    }
    /// Also what `AssistantEvalRig` shows to a model, so that both ask the same question.
    struct Evidence: Encodable {
        struct Question: Encodable { let question: String?, offeredOptions: [CoordinatorTakeoverTriage.OfferedOption] }
        struct Item: Encodable { let itemKey, contentHash, title, status: String, spec: AutonomyTaskSpec? }
        let project, trigger, title: String, details, baseCommit: String?, item: Item?, recovery: AssistantActionGate.Recovery?, question: Question?
    }
    private struct Intent: Encodable { let action: String, target, version: String? }
    private struct IdleChat { let facts: AssistantActionGate.IdleChat, expected: CoordinatorDeliveryGuard.Expectation, question: String? }
    /// What the log and the summary of a run need.
    private struct Report { var input: String?, verdict: AssistantEpisodeVerdict?, baseSHA: String?, zone: AutonomyPathZone? }

    private unowned let model: WorkspaceModel
    let investigator: AssistantInvestigator

    // Tests replace these.
    var clock: () -> Date { didSet { investigator.clock = clock } }
    var investigationTimeout: TimeInterval { get { investigator.timeout } set { investigator.timeout = newValue } }
    var actingTimeout = AssistantPolicy.actingTimeout, quotaWaitEscalationAge = AssistantPolicy.quotaWaitEscalationAge
    var waitingUserPlanExpiry = AssistantPolicy.waitingUserPlanExpiry
    var bootSettleDelay: Duration = .seconds(15), sweepInterval: Duration = .seconds(60)
    var sideEffectOverride: (@MainActor (AssistantActionGate.AuthorizedAction) async -> EffectOutcome)?
    /// The commit that the investigator looks at.
    var baseCommit: @MainActor (Project) async -> String? = { try? await AutonomyGit.text(["rev-parse", "--verify", "HEAD^{commit}"], in: $0.path) }

    private(set) var latestCoordinatorSummary: AssistantCoordinatorSummary? { didSet { model.publishCoordinatorState() } }
    /// Changes at the kill switch and at the end of the app: work that waited stops, even when the assistant is on again.
    private var session = UUID()
    /// The one investigation and what follows from it. A plan that waits for the user has left it.
    private var slot: (id: UUID, task: Task<Void, Never>)?
    private var isInEffect = false
    private var passTask: Task<Void, Never>?, schedule: Task<Void, Never>?
    private var needsAnotherPass = false, isStopping = false, isQuotaWaitTold = false
    private var reenabledAt: Date?
    private var initialPickupsLeft = 0

    init(model: WorkspaceModel) {
        self.model = model
        investigator = AssistantInvestigator(model: model)
        clock = investigator.clock
    }

    // MARK: - Life cycle

    func start() {
        guard schedule == nil else { return }
        isStopping = false
        schedule = Task { [weak self] in
            guard let delay = self?.bootSettleDelay else { return }
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.reconcileOnLaunch()
            while let interval = self?.sweepInterval {
                do { try await Task.sleep(for: interval) } catch { return }
                self?.reconcile()
            }
        }
    }
    /// The app quits. An investigation is marked for a new one; an action that began keeps its mark, and nothing repeats it.
    func stop() async {
        guard !isStopping else { return }
        isStopping = true; session = UUID()
        schedule?.cancel(); schedule = nil
        let running = slot
        if !isInEffect { running?.task.cancel() }
        await passTask?.value
        if !isInEffect { await running?.task.value }
        for var run in await runs([.investigating, .validating]) { await store(&run, .interrupted) }
    }
    /// Finishes what the last start of the app left. Never takes up the session of a model again.
    func reconcileOnLaunch() async {
        investigator.removeLeftovers()
        guard model.state.resolvedAssistantMode != .off else { _ = await endEverything(); return }
        let session = session
        for var run in await runs([.investigating, .validating, .interrupted, .acting]) where run.id != slot?.id {
            guard session == self.session else { return }
            if run.state == .acting {
                let isStopped = await conclude(&run, .uncertainStop, in: session, title: waitsTitle(run), cause: .uncertain)
                if isStopped { await move(&run, to: .escalated, in: session) }
            } else if run.interruptedAttempts < AssistantPolicy.maxInterruptedAttempts {
                if run.state != .interrupted { await move(&run, to: .interrupted, in: session) }
                await move(&run, to: .queued, in: session) { $0.interruptedAttempts += 1 }
            } else { await escalate(&run, .interrupted, in: session) }
        }
        reconcile()
    }
    /// Safe to call at any event.
    func reconcile() {
        guard !isStopping, !model.shuttingDown, model.state.resolvedAssistantMode != .off else { return }
        needsAnotherPass = true
        guard passTask == nil else { return }
        passTask = Task { [weak self] in
            while let self, self.needsAnotherPass, !self.isStopping { self.needsAnotherPass = false; await self.pass() }
            self?.passTask = nil
        }
    }
    /// Nothing is under way.
    func settle() async { while let task = passTask ?? slot?.task { await task.value } }

    /// Adds an episode. False when it is already open, its project is not enabled, or it is an old one beyond the first few after the
    /// assistant was off.
    @discardableResult func enqueue(_ episode: Episode) async -> Bool {
        let mode = model.state.resolvedAssistantMode, session = session
        guard !isStopping, mode != .off, isEnabled(episode.projectID), let json = Self.json(episode) else { return false }
        let isOld = enabledSince.map { episode.occurredAt < $0 } ?? false
        if isOld {
            guard initialPickupsLeft > 0 else { return false }
            initialPickupsLeft -= 1
        }
        let now = clock()
        let run = AssistantRunRecord(episodeKey: episode.episodeKey, projectID: episode.projectID, mode: mode, trigger: episode.trigger.rawValue,
                                     intentPhase: Self.episodePhase, intentJSON: json, createdAt: now)
        guard await model.autonomyIntake.commit({ try await $0.insertAssistantRun(run) }) == true else {
            if isOld, session == self.session { initialPickupsLeft += 1 }
            return false
        }
        reconcile()
        return true
    }
    /// After a restart the first episodes were already taken, so then no old one is.
    private var enabledSince: Date? { reenabledAt ?? [model.state.assistantShadowStartedAt, model.state.assistantLiveEnabledAt].compactMap(\.self).max() }

    // MARK: - Switch

    func noteReenabled(now: Date) async {
        isStopping = false
        reenabledAt = now; initialPickupsLeft = AssistantPolicy.maxInitialPickupAfterReenable
        // Only what a failed write left; the newest go first.
        for var run in await runs([.queued, .budgetWait, .quotaWait]).reversed() {
            if initialPickupsLeft > 0 { initialPickupsLeft -= 1 } else { await store(&run, .clearedByKillSwitch) }
        }
        reconcile()
    }

    /// The kill switch. Ends every episode for good and returns how many actions have an unknown outcome. The mode is already off, so
    /// nothing new begins.
    func endEverything() async -> Int {
        session = UUID(); initialPickupsLeft = 0; isQuotaWaitTold = false
        // An action under way ends by itself; its result changes nothing any more.
        if !isInEffect { slot?.task.cancel(); slot = nil }
        var uncertain = 0, keys: Set<String> = [Self.quotaCardKey]
        // A write that was already on its way may move a run once more.
        for _ in 0..<3 {
            let open = ((try? await model.autonomyIntake.ledger.openAssistantRuns()) ?? []).filter { $0.state != .unknown }
            guard !open.isEmpty else { break }
            for var run in open {
                let state: AssistantRunState = switch run.state {
                case .queued, .budgetWait, .quotaWait, .interrupted: .clearedByKillSwitch
                case .acting where run.intentPhase != Self.preEffectPhase: .uncertainStop
                default: .cancelled
                }
                guard await store(&run, state) else { continue }
                keys.insert(Self.planKey(run.id))
                if state == .uncertainStop { uncertain += 1 }
                await note(run, state.rawValue)
            }
        }
        model.autonomyIntake.resolveOverviewEvents(episodeKeys: keys)
        latestCoordinatorSummary = nil
        return uncertain
    }
    func tellKillSwitch(withdrawn: Int, uncertain: Int, now: Date) async {
        var parts: [String] = []
        if withdrawn > 0 {
            parts.append(L10n.text("Неопубликованных работ возвращено: \(withdrawn). Готовые ветки ждут твоей проверки, остальные задачи ждут решения.",
                                   "Unpublished work taken back: \(withdrawn). Finished branches wait for your review, and the other items wait for a decision."))
        }
        if uncertain > 0 {
            parts.append(L10n.text("Действий с неизвестным результатом: \(uncertain). Они не повторялись. Проверь, что изменилось.",
                                   "Actions with an unknown outcome: \(uncertain). They were not repeated. Check what changed."))
        }
        await tell("assistant-kill-switch:" + UUID().uuidString, L10n.text("Ассистент выключен", "The assistant is off"), parts.joined(separator: " "),
                   projectID: model.state.assistantEnabledProjects?.first, now: now)
    }

    /// Ends the shadow period when its time is over; true when it did.
    @discardableResult func checkShadowExpiration(now: Date) async -> Bool {
        guard model.state.resolvedAssistantMode == .shadow else { return false }
        guard let startedAt = model.state.assistantShadowStartedAt else {
            model.state.assistantShadowStartedAt = now
            model.persist()
            return false
        }
        guard AssistantPolicy.isShadowExpired(startedAt: startedAt, extended: model.state.isAssistantShadowExtended, now: now) else { return false }
        await model.setAssistantMode(.off, reason: "shadow_window_expired", now: now)
        await tell("assistant-shadow-expired:\(Int(startedAt.timeIntervalSince1970))", L10n.text("Пробный период ассистента закончился", "The assistant's trial period is over"),
                   L10n.text("Ассистент выключен. Посмотри его пробные решения и реши, включать ли его для настоящей работы.",
                             "The assistant is off. Look at its trial decisions and decide whether to turn it on for real work."),
                   projectID: model.state.assistantEnabledProjects?.first, now: now)
        return true
    }

    // MARK: - Pass

    private func pass() async {
        let session = session
        if await checkShadowExpiration(now: clock()) { return }
        for var run in await runs([.waitingUserPlan]) where isPlanExpired(run) { await expire(&run) }
        for var run in await runs([.budgetWait]) {
            guard let episode = episode(run), await availability(episode) != .wait else { continue }
            await move(&run, to: .queued, in: session)
        }
        await settleQuotaWaits(session)
        await startNext(session)
    }

    private func settleQuotaWaits(_ session: UUID) async {
        var late: AssistantRunRecord?
        for var run in await runs([.quotaWait]) {
            guard session == self.session else { return }
            let age = clock().timeIntervalSince(run.updatedAt)
            if await hasQuota(run.projectID) { await move(&run, to: .queued, in: session) }
            else if age >= quotaWaitEscalationAge { await escalate(&run, .quota, in: session) }
            else if age >= AssistantPolicy.quotaWaitCardAge { late = late ?? run }
        }
        guard session == self.session, isQuotaWaitTold != (late != nil) else { return }
        isQuotaWaitTold = late != nil
        guard let late else { return model.autonomyIntake.resolveOverviewEvent(episodeKey: Self.quotaCardKey) }
        await tell(Self.quotaCardKey, L10n.text("Ассистент ждёт лимиты агентов", "The assistant waits for the agents' quota"),
                   L10n.text("Ни у одного разрешённого агента нет 10% лимита. Работа продолжится сама, когда лимит вернётся.",
                             "No allowed agent has 10% of its quota left. The work goes on by itself when the quota is back."), projectID: late.projectID, now: clock())
    }

    private func startNext(_ session: UUID) async {
        let queued = await runs([.queued]).sorted { (Self.trigger($0).priority, $0.createdAt) < (Self.trigger($1).priority, $1.createdAt) }
        for var run in queued {
            guard slot == nil, session == self.session, model.state.autonomyCircuitBreaker?.isOpen != true else { return }
            guard isEnabled(run.projectID), let episode = episode(run) else { await move(&run, to: .cancelled, in: session); continue }
            switch await availability(episode) {
            case .available: break
            case .wait: await move(&run, to: .budgetWait, in: session); continue
            case .escalate: await escalate(&run, .urgentBudget, in: session); continue
            }
            guard await hasQuota(run.projectID) else { await move(&run, to: .quotaWait, in: session); continue }
            guard session == self.session else { return }
            let started = run
            slot = (run.id, Task { [weak self] in
                await self?.work(started, episode, session)
                guard let self else { return }
                if self.slot?.id == started.id { self.slot = nil }
                self.reconcile()
            })
            return
        }
    }

    private func hasQuota(_ projectID: UUID) async -> Bool { !(await model.wakeups.connectedTargets(project: projectID)).isEmpty }

    /// Asked before a model is, so a spent budget costs nothing. Only the live mode takes actions.
    private func availability(_ episode: Episode) async -> AssistantBudgetSnapshot.Availability {
        let mode = model.state.resolvedAssistantMode
        guard let budget = await budget(mode) else { return episode.trigger.isUrgentP0P1 ? .escalate : .wait }
        let investigation = budget.investigation(for: episode.trigger)
        guard investigation == .available, mode == .live else { return investigation }
        if episode.trigger.isUrgentP0P1 || episode.recovery != nil { return budget.fix(for: episode.trigger) }
        return episode.trigger == .backlogItem ? budget.reversibleDecision : .available
    }
    func budget(_ mode: AssistantMode) async -> AssistantBudgetSnapshot? {
        let ledger = model.autonomyIntake.ledger, now = clock(), hour = now.addingTimeInterval(-3600), day = now.addingTimeInterval(-86_400)
        // A move that is still on its way must count.
        await model.autonomyIntake.settle()
        do {
            let fixes = try await ledger.assistantFixCount(since: day, mode: mode, urgent: false)
            return AssistantBudgetSnapshot(
                budget: .limits(mode: mode, rampRaised: model.state.isAssistantRampRaised),
                investigationsLastHour: try await ledger.assistantInvestigationCount(since: hour, mode: mode),
                investigationsToday: try await ledger.assistantInvestigationCount(since: day, mode: mode),
                recoveriesLastHour: try await ledger.assistantFixCount(since: hour, mode: mode, urgent: false), recoveriesToday: fixes,
                reversibleDecisionsToday: try await ledger.assistantDecisionCount(since: day, mode: mode, actions: [.makeReversibleDecisionAndEnqueue]),
                nonUrgentFixesToday: fixes, urgentFixesToday: try await ledger.assistantFixCount(since: day, mode: mode, urgent: true))
        } catch {
            AppLog.lifecycle.error("The assistant's budget is unknown: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    // MARK: - One episode

    private func work(_ started: AssistantRunRecord, _ episode: Episode, _ session: UUID) async {
        var run = started, report = Report()
        guard await move(&run, to: .investigating, in: session), let project = model.project(run.projectID) else { return }
        report.baseSHA = await baseCommit(project)
        let idle = await idleChat(episode.chatID), item = await item(episode)
        let evidence = Evidence(project: project.name, trigger: episode.trigger.rawValue, title: episode.title, details: episode.details, baseCommit: report.baseSHA,
                                item: item.map { .init(itemKey: $0.itemKey, contentHash: $0.contentHash, title: $0.title, status: $0.backlogStatus.rawValue, spec: $0.spec) },
                                recovery: episode.recovery, question: idle.map { .init(question: $0.question, offeredOptions: $0.facts.offeredOptions) })
        guard let input = try? AssistantPolicy.encodeEvidence(evidence) else { return await escalate(&run, .refused(.incomplete), in: session) }
        report.input = input
        guard session == self.session else { return }
        let outcome = await investigator.investigate(input, project: project)
        guard session == self.session else { return }
        let verdict: AssistantEpisodeVerdict
        switch outcome {
        case .verdict(let answer): verdict = answer
        case .timedOut: return await escalate(&run, .timedOut, in: session, report)
        case .unavailable(let reason): return await escalate(&run, .unavailable(reason), in: session, report)
        case .failed(let reason): return await escalate(&run, .failed(reason), in: session, report)
        case .cancelled: return
        }
        report.verdict = verdict
        record(AgentCapabilityRecord.Reason.autonomyAssistantInvestigated, run, verdict.action.rawValue)
        guard await move(&run, to: .validating, in: session) else { return }

        let current = await idleChat(episode.chatID)
        // The chat went on while the model looked at it, so there is nothing to answer.
        if verdict.action == .replyIdleQuestion, let idle, current?.expected != idle.expected { return await finish(&run, .cancelled, in: session, report, outcome: "superseded") }
        let fresh = await self.item(episode), budget = await budget(run.mode), nonce = HandoffPlan.randomNonceHex12()
        guard session == self.session, let budget else { return await escalate(&run, .refused(.incomplete), in: session, report) }
        // A run never gets more rights than it began with.
        let mode: AssistantMode = run.mode == .live ? model.state.resolvedAssistantMode : .shadow
        let decision = AssistantActionGate.evaluate(verdict, context: .init(
            projectID: run.projectID, mode: mode, enabledProjects: model.state.resolvedAssistantEnabledProjects, isCircuitBreakerOpen: model.state.autonomyCircuitBreaker?.isOpen == true,
            protectedPaths: try? model.autonomyBacklogExecutor.protectedList(project), trigger: episode.trigger, budget: budget, baseSHA: report.baseSHA, item: fresh,
            recovery: episode.recovery, chat: current?.facts, allowOfflineBacklogWorker: project.usesOfflineBacklogWorker, nonce: nonce))
        switch decision {
        case .shadowLogOnly:
            guard await decide(run, verdict, mode: .shadow, title: verdict.summary, outcome: "shadow_logged") else { return await escalate(&run, .refused(.incomplete), in: session, report) }
            record(AgentCapabilityRecord.Reason.autonomyAssistantShadowLogged, run, verdict.action.rawValue)
            await finish(&run, .completed, in: session, report, outcome: nil)
        case .escalate(let refusal):
            record(AgentCapabilityRecord.Reason.autonomyAssistantGateRefused, run, refusal.rawValue, allowed: false)
            if refusal == .redOrSecretPath { report.zone = .red }
            if refusal.waitsForBudget {
                if await move(&run, to: .budgetWait, in: session) { summarize(run, report, refusal: refusal) }
            } else { await escalate(&run, .refused(refusal), in: session, report) }
        case .execute(let action):
            await execute(action, &run, verdict, report, idle: current, in: session)
        }
    }

    private func execute(_ action: AssistantActionGate.AuthorizedAction, _ run: inout AssistantRunRecord, _ verdict: AssistantEpisodeVerdict, _ report: Report,
                         idle: IdleChat?, in session: UUID) async {
        var report = report
        let intent: Intent, title: String
        switch action {
        case .deferOrEscalate(let text):
            await decide(run, verdict, mode: .live, title: text, outcome: "escalated")
            return await escalate(&run, .proposed(text), in: session, report)
        case .awaitPlanSignoff(let plan, let yellow):
            report.zone = yellow.isEmpty ? .green : .yellow
            return await propose(plan, &run, verdict, report, in: session)
        case .recordBriefing(let text): (intent, title) = (.init(action: verdict.action.rawValue, target: nil, version: nil), text)
        case .makeReversibleDecision(let key, let hash, _, _, let yellow):
            (intent, title) = (.init(action: verdict.action.rawValue, target: key, version: hash), verdict.summary)
            report.zone = yellow.isEmpty ? .green : .yellow
        case .dispatchFix(let subject, let attempt, _, _, _, let yellow):
            (intent, title) = (.init(action: verdict.action.rawValue, target: subject, version: String(attempt)), verdict.summary)
            report.zone = yellow.isEmpty ? .green : .yellow
        case .updateBacklogStatus(let key, let hash, _): (intent, title) = (.init(action: verdict.action.rawValue, target: key, version: hash), verdict.summary)
        case .replyIdleQuestion(let chatID, let turnID, let text): (intent, title) = (.init(action: verdict.action.rawValue, target: chatID, version: turnID), text)
        }
        // Stored before the action, then the budget, then the mark that the action may have begun.
        guard let json = Self.json(intent) else { return await escalate(&run, .refused(.incomplete), in: session, report) }
        guard await move(&run, to: .acting, in: session, { $0.intentPhase = Self.preEffectPhase; $0.intentJSON = json }) else { return }
        guard await decide(run, verdict, mode: .live, title: title, outcome: Self.preEffectPhase) else { return await escalate(&run, .refused(.incomplete), in: session, report) }
        guard await move(&run, to: .acting, in: session, { $0.intentPhase = Self.inEffectPhase }) else { return }
        let result = await perform(action, run, idle, session)
        // Ended by the kill switch or by the end of the app.
        guard session == self.session else { return }
        switch result {
        case .done:
            record(verdict.action == .dispatchBoundedFix ? AgentCapabilityRecord.Reason.autonomyAssistantRecoveryDispatched : AgentCapabilityRecord.Reason.autonomyAssistantDecided,
                   run, verdict.action.rawValue)
            await finish(&run, .completed, in: session, report, outcome: "done")
        case .superseded: await finish(&run, .cancelled, in: session, report, outcome: "superseded")
        case .refused(let reason): await escalate(&run, .notDone(reason), in: session, report)
        case .uncertain:
            await conclude(&run, .uncertainStop, in: session, title: waitsTitle(run), cause: .uncertain, report)
            await note(run, AssistantRunState.uncertainStop.rawValue)
        }
    }

    private func perform(_ action: AssistantActionGate.AuthorizedAction, _ run: AssistantRunRecord, _ idle: IdleChat?, _ session: UUID) async -> EffectOutcome {
        isInEffect = true
        defer { isInEffect = false }
        let answer = WorkspaceModel.FirstAnswer(), limit = actingTimeout
        let effect = Task { () -> EffectOutcome in
            defer { answer.finish() }
            // Nothing suspends between this check and the action.
            guard session == self.session else { return .superseded }
            if let sideEffectOverride { return await sideEffectOverride(action) }
            return await self.effect(of: action, run, idle, session)
        }
        let timer = Task {
            do { try await Task.sleep(for: .seconds(limit)) } catch { return }
            answer.finish(timedOut: true)
        }
        defer { timer.cancel() }
        await withCheckedContinuation { answer.continuation = $0 }
        guard !answer.timedOut else { effect.cancel(); return .uncertain }
        return await effect.value
    }

    // MARK: - Actions

    private func effect(of action: AssistantActionGate.AuthorizedAction, _ run: AssistantRunRecord, _ idle: IdleChat?, _ session: UUID) async -> EffectOutcome {
        let intake = model.autonomyIntake, now = clock()
        /// A write that failed may still have reached the disk.
        func outcome(_ changed: Bool?) -> EffectOutcome { changed.map { $0 ? .done : .superseded } ?? .uncertain }
        switch action {
        case .recordBriefing(let text):
            let kind: AssistantBriefingItemKind = [.childChatCompleted, .postMergeVideoGuide].contains(Self.trigger(run)) ? .shipped : .fixedBackground
            let item = AssistantBriefingItemRecord(kind: kind, episodeKey: run.episodeKey, projectID: run.projectID, title: text, createdAt: now)
            return await intake.commit { try await $0.saveAssistantBriefingItem(item) } == nil ? .uncertain : .done
        case .makeReversibleDecision(let key, let hash, let brief, let files, _):
            guard let item = (try? await intake.ledger.backlogWorkItem(key: key)) ?? nil else { return .superseded }
            var spec = item.spec ?? AutonomyTaskSpec(summary: "")
            spec.summary = [spec.summary, brief].filter { !$0.isEmpty }.joined(separator: "\n")
            spec.predictedFiles = files; spec.decisionQuestions = []; spec.needsDecisionReason = nil
            let decided = spec
            let result = outcome(await intake.commit { try await $0.promoteBacklogItemByAssistant(itemKey: key, expectedContentHash: hash, spec: decided, now: now) })
            if result == .done { model.autonomyBacklogExecutor.reconcile(); model.overviewChanges.send() }
            return result
        case .updateBacklogStatus(let key, let hash, let status):
            let result = outcome(await intake.commit { try await $0.setBacklogStatusByAssistant(itemKey: key, expectedContentHash: hash, status: status, now: now) })
            if result == .done { model.overviewChanges.send() }
            return result
        case .dispatchFix:
            // shortcut: nothing starts a repair of the assistant yet; the closed recovery loop (step 3A of the plan) replaces this refusal.
            return .refused(L10n.text("Запуск починки ассистентом ещё не подключён. Описание починки есть в журнале.",
                                      "The assistant cannot start repairs yet. The log describes the repair."))
        case .replyIdleQuestion(let chatID, let turnID, let text):
            guard let idle else { return .superseded }
            return await reply(text, to: chatID, turnID: turnID, expected: idle.expected, session)
        case .awaitPlanSignoff, .deferOrEscalate: return .superseded
        }
    }

    /// Sends the fixed text of the gate, only while the chat still waits with the same question and its user is away.
    private func reply(_ text: String, to chatID: String, turnID: String, expected: CoordinatorDeliveryGuard.Expectation, _ session: UUID) async -> EffectOutcome {
        let router = model.wakeups
        guard let asked = model.chat(chatID) else { return .superseded }
        guard let launch = await router.gate(asked) else { return .refused(AutonomyLaunchGate.Refusal.routeUnavailable.localizedDescription()) }
        if let refusal = launch.refusal ?? (launch.hasUnknownQuota ? .quotaUnknown : nil) { return .refused(refusal.localizedDescription()) }
        // Compare and send: nothing suspends between this check and the message.
        let now = clock()
        guard session == self.session, !Task.isCancelled, let chat = model.chat(chatID), let project = model.project(chat.projectID), turnID == expected.lastTurnID,
              !model.isBusy(threadID: chatID), !model.isSending(threadID: chatID), !model.isChangingChat(chatID), !model.codingWorkerHoldsChat(chatID),
              !model.isCrossReviewActive(chatID: chatID), chat.turnInFlightID == nil, !model.queuedMessages.contains(where: { $0.threadID == chatID }),
              router.takeoverDeliveryDecision(chat, expected: expected, scope: model.state.resolvedIdleChatTakeoverScope, now: now) == .allow else { return .superseded }
        guard (model.state.coordinatorAntiLoop ?? .init()).refusal(chatID: chatID, now: now) == nil else {
            return .refused(L10n.text("Достигнут лимит авто-ответов в этом чате. Нужен твой ответ.", "Reached the auto-reply limit in this chat. Your reply is needed."))
        }
        model.updateAntiLoop {
            $0.prune(keeping: Set(model.state.chats.map(\.id)))
            $0.recordAction(chatID: chatID, now: now)
        }
        let actionID = UUID().uuidString
        let outcome = await model.deliver(text: text, project: project, threadID: chatID, localID: "local-user:assistant:" + actionID, selectedModel: model.dispatchModel(chat),
                                          selectedEffort: model.dispatchEffort(chat), origin: .coordinatorAutoReply, coordinatorActionID: actionID)
        model.updateAntiLoop { $0.recordOutcome(chatID: chatID, failed: outcome != .accepted) }
        model.logCoordinatorAction(id: actionID, kind: .sendMessage, mode: .autonomous, outcome: outcome == .accepted ? .done : outcome == .rejected ? .failed : .uncertain,
                                   chat: chat, summary: text)
        return switch outcome {
        case .accepted, .queued: .done
        case .rejected: .refused(L10n.text("Сообщение в чат не отправлено.", "The message to the chat was not sent."))
        default: .uncertain
        }
    }

    private func item(_ episode: Episode) async -> AutonomyBacklogWorkItem? {
        guard let key = episode.itemKey else { return nil }
        return (try? await model.autonomyIntake.ledger.backlogWorkItem(key: key)) ?? nil
    }
    private func idleChat(_ id: String?) async -> IdleChat? {
        guard let id, let asked = model.chat(id) else { return nil }
        let router = model.wakeups, (evidence, options) = await router.collectTakeoverEvidence(asked)
        guard let chat = model.chat(id), let project = model.project(chat.projectID) else { return nil }
        let now = clock(), role = chat.resolvedRole(in: project, catalog: model.roleCatalog)
        let facts = AssistantActionGate.IdleChat(
            chatID: id, turnID: CoordinatorWakeupRouter.fingerprint(chat), projectID: chat.projectID, roleID: role.id,
            profile: chat.permissions(in: model.accessProject(project, for: chat), catalog: model.roleCatalog, sharedRoots: model.sharedRoots),
            isUnderExternalBoundary: model.runsUnderExternalBoundary(chat), userIdleSeconds: now.timeIntervalSince(model.userActivityClock.effectiveLastActivityAt(at: now)),
            isOptedOut: chat.disableIdleTakeover, hasBlockingCard: model.chatHasBlockingCard(id), isArchived: chat.isArchived, isCoordinator: chat.isCoordinator,
            isScheduled: chat.isScheduledRecord || chat.scheduledJobID != nil, isAudit: chat.isWakeupAudit, offeredOptions: options)
        return IdleChat(facts: facts, expected: router.takeoverExpectation(chat, at: now), question: evidence.question)
    }

    // MARK: - Plans

    private static func planKey(_ id: UUID) -> String { "assistant-plan:" + id.uuidString }
    private func isPlanExpired(_ run: AssistantRunRecord) -> Bool { clock().timeIntervalSince(run.updatedAt) >= waitingUserPlanExpiry }

    /// The plan waits without the slot, so the next episode goes on meanwhile.
    private func propose(_ plan: AssistantRefactorPlan, _ run: inout AssistantRunRecord, _ verdict: AssistantEpisodeVerdict, _ report: Report, in session: UUID) async {
        guard let json = Self.json(plan), await decide(run, verdict, mode: .live, title: verdict.summary, outcome: AssistantRunState.waitingUserPlan.rawValue) else {
            return await escalate(&run, .refused(.incomplete), in: session, report)
        }
        let title = L10n.text("Ассистент предлагает план: \(subject(run))", "The assistant proposes a plan: \(subject(run))")
        let detail = L10n.text("Шагов: \(plan.steps.count). План ждёт твоего согласия.", "Steps: \(plan.steps.count). The plan waits for your approval.") + "\n\n" + verdict.summary
        let audit = await investigator.saveAudit(run, title: title, detail: detail, evidence: report.input, verdict: verdict)
        guard session == self.session else { return }
        let key = Self.planKey(run.id)
        await tell(key, title, detail, projectID: run.projectID, chatID: audit, now: clock())
        guard await move(&run, to: .waitingUserPlan, in: session, { $0.intentPhase = Self.planPhase; $0.intentJSON = json; $0.auditChatID = audit }) else {
            return model.autonomyIntake.resolveOverviewEvent(episodeKey: key)
        }
        summarize(run, report)
    }

    private func waitingPlan(_ id: UUID) async -> AssistantRunRecord? {
        guard let run = (try? await model.autonomyIntake.ledger.assistantRun(id)) ?? nil, run.state == .waitingUserPlan else { return nil }
        return run
    }
    /// The user's click on the plan with this digest: `.approved`, `.digestMismatch` when the plan, its base, its item or the role of its worker
    /// changed, or `.expired`. Nil when no such plan waits. The caller starts the work of an approved plan.
    func approveWaitingUserPlan(runID: UUID, approvedDigest: String, currentBaseSHA: String, currentContentHash: String?) async -> AssistantRunState? {
        guard var run = await waitingPlan(runID), model.state.resolvedAssistantMode == .live, let project = model.project(run.projectID), !project.isRemoved else { return nil }
        if isPlanExpired(run) { return await expire(&run) ? .expired : nil }
        let plan = run.intentJSON.flatMap { try? JSONDecoder().decode(AssistantRefactorPlan.self, from: Data($0.utf8)) }
        let isApproved = plan.map {
            AssistantActionGate.verifyWaitingUserPlanApproval($0, approvedDigest: approvedDigest, projectID: run.projectID, allowOfflineBacklogWorker: project.usesOfflineBacklogWorker,
                                                              baseSHA: currentBaseSHA, itemContentHash: currentContentHash) == .approved
        } == true
        let state: AssistantRunState = isApproved ? .approved : .digestMismatch
        return await leavePlan(&run, state) ? state : nil
    }
    @discardableResult func dismissWaitingUserPlan(runID: UUID) async -> Bool {
        guard var run = await waitingPlan(runID) else { return false }
        return await leavePlan(&run, .dismissed)
    }
    @discardableResult private func expire(_ run: inout AssistantRunRecord) async -> Bool {
        guard await leavePlan(&run, .expired) else { return false }
        await tell("assistant-plan-expired:" + run.id.uuidString, L10n.text("План ассистента устарел", "A plan of the assistant expired"),
                   L10n.text("План ждал твоего ответа 7 дней и закрыт. Ничего не запущено.", "The plan waited 7 days for your answer and is closed. Nothing was started."),
                   projectID: run.projectID, chatID: run.auditChatID, now: clock())
        return true
    }
    private func leavePlan(_ run: inout AssistantRunRecord, _ state: AssistantRunState) async -> Bool {
        guard await move(&run, to: state, in: session) else { return false }
        model.autonomyIntake.resolveOverviewEvent(episodeKey: Self.planKey(run.id))
        await note(run, state.rawValue)
        latestCoordinatorSummary = .init(runID: run.id, action: .proposeRefactorPlanForSignoff, state: state, text: "")
        return true
    }

    // MARK: - Records

    /// The only way a run changes while the assistant works. False when somebody else moved it, the ledger failed or the work has ended meanwhile;
    /// then nothing may follow.
    @discardableResult private func move(_ run: inout AssistantRunRecord, to state: AssistantRunState, in session: UUID,
                                         _ change: (inout AssistantRunRecord) -> Void = { _ in }) async -> Bool {
        guard session == self.session, !isStopping else { return false }
        return await store(&run, state, change) && session == self.session
    }
    @discardableResult private func store(_ run: inout AssistantRunRecord, _ state: AssistantRunState, _ change: (inout AssistantRunRecord) -> Void = { _ in }) async -> Bool {
        var new = run
        change(&new)
        new.state = state; new.updatedAt = clock()
        let stored = new, expected = run.state
        guard await model.autonomyIntake.commit({ try await $0.updateAssistantRun(stored, from: expected, now: stored.updatedAt) }) == true else { return false }
        run = stored
        model.overviewChanges.send()
        return true
    }
    private func runs(_ states: Set<AssistantRunState>) async -> [AssistantRunRecord] { (try? await model.autonomyIntake.ledger.assistantRuns(states: states)) ?? [] }

    private func escalate(_ run: inout AssistantRunRecord, _ cause: Cause, in session: UUID, _ report: Report = .init()) async {
        guard await conclude(&run, .escalated, in: session, title: waitsTitle(run), cause: cause, report) else { return }
        await note(run, cause.code)
    }
    private func finish(_ run: inout AssistantRunRecord, _ state: AssistantRunState, in session: UUID, _ report: Report, outcome: String?) async {
        guard await conclude(&run, state, in: session, title: L10n.text("Ассистент разобрал: \(subject(run))", "The assistant looked at: \(subject(run))"), cause: nil, report) else { return }
        if let outcome { await note(run, outcome) }
    }
    /// The log and the card come before the state, so a crash in between repeats them under the same names instead of losing them.
    @discardableResult private func conclude(_ run: inout AssistantRunRecord, _ state: AssistantRunState, in session: UUID, title: String, cause: Cause?,
                                             _ report: Report = .init()) async -> Bool {
        guard session == self.session, !isStopping else { return false }
        let detail = [cause?.text, report.verdict?.summary].compactMap(\.self).filter { !$0.isEmpty }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            .joined(separator: "\n\n")
        let audit = report.input == nil ? run.auditChatID
            : await investigator.saveAudit(run, title: title, detail: [detail, state.rawValue].filter { !$0.isEmpty }.joined(separator: "\n\n"), evidence: report.input, verdict: report.verdict)
        guard session == self.session, !isStopping else { return false }
        let key = "assistant:" + run.id.uuidString
        if cause != nil { await tell(key, title, detail, projectID: run.projectID, chatID: audit, now: clock()) }
        guard await move(&run, to: state, in: session, { $0.auditChatID = audit }) else {
            if cause != nil { model.autonomyIntake.dismissOverviewEvent(episodeKey: key) }
            return false
        }
        var refusal: AssistantActionGate.Refusal?
        if case .refused(let code)? = cause { refusal = code }
        summarize(run, report, refusal: refusal)
        return true
    }
    private func summarize(_ run: AssistantRunRecord, _ report: Report, refusal: AssistantActionGate.Refusal? = nil) {
        latestCoordinatorSummary = .init(runID: run.id, action: report.verdict?.action ?? .deferOrEscalate, state: run.state, refusal: refusal, zone: report.zone,
                                         itemKey: report.verdict?.itemKey, baseSHA: report.baseSHA, text: report.verdict?.summary ?? "")
    }
    /// A run decides at most once, so its decision has the same ID.
    @discardableResult private func decide(_ run: AssistantRunRecord, _ verdict: AssistantEpisodeVerdict, mode: AssistantMode, title: String, outcome: String) async -> Bool {
        let decision = AssistantDecisionRecord(id: run.id, runID: run.id, episodeKey: run.episodeKey, projectID: run.projectID, mode: mode, action: verdict.action.rawValue,
                                               title: title, rationale: verdict.brief, itemKey: verdict.itemKey, outcomeStatus: outcome, createdAt: clock())
        guard await model.autonomyIntake.commit({ try await $0.insertAssistantDecision(decision) }) != nil else { return false }
        model.overviewChanges.send()
        return true
    }
    private func note(_ run: AssistantRunRecord, _ outcome: String) async {
        let now = clock()
        _ = await model.autonomyIntake.commit { try await $0.setAssistantDecisionOutcome(run.id, outcome, now: now) }
    }
    private func record(_ reason: String, _ run: AssistantRunRecord, _ target: String, allowed: Bool = true) {
        model.recordPlanDecision(tool: Self.tool, reason: reason, target: target, allowed: allowed, outcome: allowed ? .succeeded : nil, projectID: run.projectID,
                                 requestID: run.id.uuidString, turnID: nil, source: "autonomy")
    }
    /// A card in "Needs a decision"; the user can close it.
    private func tell(_ key: String, _ title: String, _ detail: String, projectID: UUID?, chatID: String? = nil, now: Date) async {
        _ = await model.autonomyIntake.recordOverviewEvent(.init(episodeKey: key, kind: .userDecision, tone: .warning, title: title, detail: detail, projectID: projectID,
                                                                 chatID: chatID, needsAttention: true, createdAt: now))
        model.refreshDockBadge()
        model.mobileRemote.requestPublication(immediate: true)
    }

    private func waitsTitle(_ run: AssistantRunRecord) -> String { L10n.text("Нужно твоё решение: \(subject(run))", "Your decision is needed: \(subject(run))") }
    /// The title is stored with the episode; an action or a plan replaced it, but its log still has it.
    private func subject(_ run: AssistantRunRecord) -> String {
        episode(run)?.title ?? run.auditChatID.flatMap { model.chat($0)?.title } ?? Self.name(Self.trigger(run))
    }
    private static func name(_ trigger: AssistantTriggerKind) -> String {
        switch trigger {
        case .batchFailure: L10n.text("сбой общего выпуска", "failure of a common release")
        case .watchdogRollback: L10n.text("возврат к прошлой сборке", "return to the previous build")
        case .urgentIncident: L10n.text("срочный сбой", "urgent incident")
        case .backlogQuarantine: L10n.text("остановленная задача", "stopped item")
        case .childChatCompleted: L10n.text("завершённый чат", "finished chat")
        case .idleQuestion: L10n.text("вопрос в чате", "question in a chat")
        case .backlogItem: L10n.text("задача бэклога", "backlog item")
        case .healthSweep: L10n.text("проверка состояния", "health check")
        case .postMergeVideoGuide: L10n.text("видеогайд", "video guide")
        }
    }
    private func isEnabled(_ projectID: UUID) -> Bool {
        model.state.resolvedAssistantEnabledProjects.contains(projectID) && model.project(projectID).map { !$0.isRemoved } == true
    }
    private func episode(_ run: AssistantRunRecord) -> Episode? {
        guard run.intentPhase == Self.episodePhase else { return nil }
        return run.intentJSON.flatMap { try? JSONDecoder().decode(Episode.self, from: Data($0.utf8)) }
    }
    private static func trigger(_ run: AssistantRunRecord) -> AssistantTriggerKind { AssistantTriggerKind(rawValue: run.trigger) ?? .unknownFallback }
    private static func json(_ value: some Encodable) -> String? { (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } }
}
