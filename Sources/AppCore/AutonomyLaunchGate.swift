import AgentContract
import Foundation

/// Who starts a plan step or card.
public enum AutonomyLaunchEntryPoint: CaseIterable, Sendable {
    /// The user, in the app or on the phone. Never limited.
    case manualUI
    /// The Overview coordinator in a turn of the user.
    case coordinator
    /// The next step of a plan whose auto-advance the coordinator turned on.
    case coordinatorManagedAutoAdvance
    /// The plan queue.
    case queueReconciler
    /// A `ready` item of a backlog.
    case backlogExecutor
}

/// How many agents may work at once without the user. The number in use always comes from the live state, never from a
/// counter, so it cannot drift after a crash.
public enum AutonomyConcurrencyPolicy {
    /// What any Mac may store; `HostHardwareTier.maxWorkers` is the limit of this one.
    public static let limits = 1...12
    public static let defaultLimit = 2
    public static func clamp(_ value: Int) -> Int { clamp(value, max: limits.upperBound) }
    public static func clamp(_ value: Int, max maxWorkers: Int) -> Int { Swift.min(Swift.max(value, limits.lowerBound), Swift.max(limits.lowerBound, maxWorkers)) }

    /// How many agents may work at once for this kind of launch. The user's own request gets one place more, so it never waits for
    /// background work. A serious incident that waits for its repair keeps one place free of backlog work, also the only one.
    public static func limit(_ maximum: Int, for entryPoint: AutonomyLaunchEntryPoint, reserveSlotForSeriousIncident: Bool = false) -> Int {
        switch entryPoint {
        case .coordinator: maximum + 1
        case .backlogExecutor where reserveSlotForSeriousIncident: max(0, maximum - 1)
        case .manualUI, .coordinatorManagedAutoAdvance, .queueReconciler, .backlogExecutor: maximum
        }
    }

    /// - Parameters:
    ///   - busyChatIDs: chats that run, send or do background work now.
    ///   - fixWorkerActive: a self-repair is under way, also while its chat does not run.
    ///   - own: the step being launched, which its caller has already marked `.preparing`.
    ///   - activeBacklogRuns: the backlog runs, apart from the one being launched. Those that wait hold no slot.
    public static func liveSlotCount(state: SavedState, busyChatIDs: Set<String>, fixWorkerActive: Bool, excluding own: HandoffPlanRef? = nil,
                                     activeBacklogRuns: [AutonomyBacklogRun] = []) -> Int {
        let chats = state.chats.filter {
            busyChatIDs.contains($0.id) && !$0.isWakeupAudit && ($0.isLaunchedByCoordinator || $0.roleID?.hasPrefix(AgentRoleID.internalPrefix) == true)
        }
        let chatIDs = Set(chats.map(\.id)), chatSteps = Set(chats.compactMap(\.handoffPlanRef))
        var steps: Set<HandoffPlanRef> = []
        for (planID, control) in state.handoffPlanControls ?? [:] {
            for (stepID, launch) in control.stepLaunchStates where launch == .preparing || launch == .launching {
                let step = HandoffPlanRef(planID: planID, stepID: stepID)
                // The chat of a step can exist before its launch ends.
                guard step != own, !chatSteps.contains(step), control.stepChatIDs[stepID].map(chatIDs.contains) != true else { continue }
                steps.insert(step)
            }
        }
        // The chat of a run can exist before the run knows it.
        let chatItems = Set(chats.compactMap { $0.autonomyBacklogItemKey ?? $0.autonomyIncidentID.map(AutonomyBacklogRun.incidentItemKey) })
        // A repair among the runs has a chat of the same role, which is not the one of `fixWorkerActive`.
        let repairs = Set(activeBacklogRuns.compactMap(\.source.incidentID))
        let fixWorker = fixWorkerActive && !chats.contains { $0.roleID == AgentRoleID.autonomyFixWorker && $0.autonomyIncidentID.map(repairs.contains) != true }
        let runs = Set(activeBacklogRuns.filter { run in
            run.state.holdsLiveSlot && !chatItems.contains(run.itemKey) && run.chatID.map(chatIDs.contains) != true
        }.map(\.runID))
        return chatIDs.count + steps.count + runs.count + (fixWorker ? 1 : 0)
    }
}

/// Stops a flood of launches that no model asked for (auto-advance, the plan queue and the backlog). Apart from
/// `CoordinatorWakeupBudget.Bucket.taskLaunch`, which limits the coordinator's own turns.
public struct AutonomyQueueBudget: Codable, Hashable, Sendable {
    public static let perHour = 30, perDay = 300
    private static let hour: TimeInterval = 3600, day: TimeInterval = 24 * 3600
    private var launches: [Date] = []
    private var dailyLimitToldAt: Date?
    public init() {}

    public func allows(now: Date) -> Bool {
        launches.count { now.timeIntervalSince($0) < Self.day } < Self.perDay && launches.count { now.timeIntervalSince($0) < Self.hour } < Self.perHour
    }
    /// Takes one launch; false and unchanged when the budget is spent.
    public mutating func consume(now: Date) -> Bool {
        guard allows(now: now) else { return false }
        launches = launches.filter { now.timeIntervalSince($0) < Self.day } + [now]
        return true
    }
    /// True once a day while the daily limit is reached. So many launches point to a loop, and the user hears of it.
    public mutating func takeDailyLimitNotice(now: Date) -> Bool {
        guard launches.count(where: { now.timeIntervalSince($0) < Self.day }) >= Self.perDay,
              dailyLimitToldAt.map({ now.timeIntervalSince($0) >= Self.day }) ?? true else { return false }
        dailyLimitToldAt = now
        return true
    }
}

/// A step that fails to start is not tried again and again (`AutonomyLedger.recordRealLaunchAttempt`).
public enum AutonomyAntiSpinPolicy {
    public static let maxRealAttempts = 2
    /// Nil means that the ledger could not be read, so nothing proves that an attempt is left.
    public static func allows(attempts: Int?) -> Bool { attempts.map { $0 < maxRealAttempts } ?? false }
}

/// The one check before any launch that the user does not make. It changes nothing: after `isAllowed` the caller takes the
/// budget and records the attempt; after a refusal it records only `Decision.ledgerReason`.
public enum AutonomyLaunchGate {
    /// An account whose limits are unknown is asked again after this long, and then ever later (`AutonomyUnknownQuotaPolicy.retry`).
    public static let quotaRetry: TimeInterval = 300

    public enum Refusal: Equatable, CaseIterable, Sendable {
        case mandateOff, breakerOpen, breakerCorrupt, noFreeSlot, budgetSpent, attemptsSpent
        case noApprovedRoute, routeUnavailable, roleChanged, roleNotAllowed, noExternalBoundary, permissionsUnmet
        case quotaUnknown, quotaLow
        case projectNotAutonomous, noAllowedProvider

        /// The state in which a backlog item waits for this to pass by itself, without a slot; nil when only the user or a setting helps.
        public var backlogWaitState: AutonomyBacklogExecutionState? {
            switch self {
            case .quotaUnknown, .quotaLow: .queuedQuotaWait
            case .noFreeSlot, .budgetSpent: .queuedCapacityWait
            default: nil
            }
        }

        public func localizedDescription(language: AppLanguage = L10n.language) -> String {
            switch self {
            case .mandateOff:
                L10n.text("Автономия координатора или его право запускать задачи выключены.", "The coordinator's autonomy or its permission to launch tasks is off.", language: language)
            case .breakerOpen:
                L10n.text("Автономия остановлена после повторных сбоев. Сбрось предохранитель в Настройках.", "Autonomy stopped after repeated failures. Reset the breaker in Settings.", language: language)
            case .breakerCorrupt:
                L10n.text("Состояние предохранителя автономии повреждено, поэтому запуски остановлены. Сбрось его в Настройках.", "The state of the autonomy breaker is damaged, so launches are stopped. Reset it in Settings.", language: language)
            case .noFreeSlot:
                L10n.text("Уже работает предельное число автономных агентов.", "The maximum number of autonomous agents is already working.", language: language)
            case .budgetSpent:
                L10n.text("Бюджет запусков исчерпан.", "The launch budget is spent.", language: language)
            case .attemptsSpent:
                L10n.text("Попытки запустить этот шаг без пользователя исчерпаны. Запусти его вручную.", "No attempts to launch this step without the user are left. Launch it manually.", language: language)
            case .noApprovedRoute:
                L10n.text("Для шага не утверждён ни один агент с моделью.", "No agent and model are approved for this step.", language: language)
            case .routeUnavailable:
                L10n.text("Утверждённый агент недоступен.", "The approved agent is unavailable.", language: language)
            case .roleChanged:
                L10n.text("Права роли изменились после подтверждения.", "The role's rights changed after approval.", language: language)
            case .roleNotAllowed:
                L10n.text("С этой ролью задачу может запустить только пользователь.", "Only the user can launch a task with this role.", language: language)
            case .noExternalBoundary:
                L10n.text("Команды агента не изолированы внешней песочницей.", "The agent's commands are not confined by the external sandbox.", language: language)
            case .permissionsUnmet:
                L10n.text("Утверждённый агент не поддерживает эту роль.", "The approved agent does not support this role.", language: language)
            case .quotaUnknown:
                L10n.text("Лимиты агента неизвестны или устарели.", "The agent's limits are unknown or out of date.", language: language)
            case .quotaLow:
                L10n.text("У агента осталось меньше \(CoordinatorQuotaFloor.minimumRemainingPercent) % лимита.",
                          "The agent has less than \(CoordinatorQuotaFloor.minimumRemainingPercent)% of its limit left.", language: language)
            case .projectNotAutonomous:
                L10n.text("В настройках проекта не разрешено выполнять задачи бэклога без пользователя.", "The project settings do not allow backlog tasks without the user.", language: language)
            case .noAllowedProvider:
                L10n.text("Ни одному доступному агенту не разрешено работать с бэклогом этого проекта.", "No available agent is allowed to work on this project's backlog.", language: language)
            }
        }
    }

    public struct Decision: Equatable, Sendable {
        /// The agent and model to launch with; nil for a refusal and for the user's own launch, which keeps its choice.
        public let route: HandoffPlanApprovedRoute?
        public let refusal: Refusal?
        /// When asking again makes sense; nil when only a change of the settings or the user helps, or the time is unknown.
        public let resumeAfter: Date?
        /// The limits of `route` are unknown. Without the user such a launch also takes one of `AutonomyUnknownQuotaPolicy.maximumLaunches`.
        public var hasUnknownQuota = false
        public var isAllowed: Bool { refusal == nil }
        public var ledgerReason: String? { refusal == nil ? nil : AgentCapabilityRecord.Reason.autonomyLaunchGateRefused }

        static func allowed(_ route: HandoffPlanApprovedRoute?, hasUnknownQuota: Bool = false) -> Self {
            .init(route: route, refusal: nil, resumeAfter: nil, hasUnknownQuota: hasUnknownQuota)
        }
        static func refused(_ refusal: Refusal, resumeAfter: Date? = nil) -> Self { .init(route: nil, refusal: refusal, resumeAfter: resumeAfter) }
    }

    /// What the app knows at one moment, apart from the routes.
    public struct Conditions: Sendable {
        var mayLaunch: Bool
        var breaker: AutonomyCircuitBreaker?
        var maxConcurrent: Int
        var coordinatorBudget: CoordinatorWakeupBudget
        var queueBudget: AutonomyQueueBudget
        var liveSlots: Int
        var realAttempts: Int?
        var reserveSlotForSeriousIncident: Bool
        var allowsUnknownQuota: Bool
        var unknownQuotaLaunches: [AgentConnectionID: Int]?
        /// `liveSlots` is `AutonomyConcurrencyPolicy.liveSlotCount`; `realAttempts` is 0 for a card outside a plan.
        /// `reserveSlotForSeriousIncident`: a P0 or P1 incident is ready for its repair, which has no slot yet.
        /// `unknownQuotaLaunches`: `AutonomyLedger.unknownQuotaLaunches`; nil when unreadable, which allows none.
        /// `maxWorkerCeiling`: the limit of this Mac.
        public init(state: SavedState, liveSlots: Int, realAttempts: Int?, reserveSlotForSeriousIncident: Bool = false, unknownQuotaLaunches: [AgentConnectionID: Int]?,
                    maxWorkerCeiling: Int = AutonomyConcurrencyPolicy.limits.upperBound) {
            mayLaunch = state.coordinatorMayLaunch; breaker = state.autonomyCircuitBreaker
            maxConcurrent = state.resolvedMaxConcurrentAutonomousWorkers(clampedTo: maxWorkerCeiling)
            coordinatorBudget = state.coordinatorWakeupBudget ?? .init(); queueBudget = state.autonomyQueueBudget ?? .init()
            self.liveSlots = liveSlots; self.realAttempts = realAttempts; self.reserveSlotForSeriousIncident = reserveSlotForSeriousIncident
            allowsUnknownQuota = state.isUnattendedUnknownQuotaAllowed; self.unknownQuotaLaunches = unknownQuotaLaunches
        }
    }

    /// The step's role as it is now on one connection.
    public struct RouteAccess: Sendable {
        public var role: AgentRole
        /// The project role that `role` narrows now; nil unless `role` is `autonomyNoSecrets` or `autonomyBacklogWorker`.
        public var baseRoleID: String?
        /// `role` resolved for the target project.
        public var profile: AgentPermissionProfile
        public var runsUnderExternalBoundary: Bool
        public var permissions: AgentPermissionSupport
        public init(role: AgentRole, baseRoleID: String? = nil, profile: AgentPermissionProfile, runsUnderExternalBoundary: Bool, permissions: AgentPermissionSupport) {
            self.role = role; self.baseRoleID = baseRoleID; self.profile = profile
            self.runsUnderExternalBoundary = runsUnderExternalBoundary; self.permissions = permissions
        }
        var digest: String {
            baseRoleID.map { HandoffPlanAutoAdvance.roleProfileDigest(for: role, baseRoleID: $0, profile: profile) } ?? HandoffPlanAutoAdvance.roleProfileDigest(for: role)
        }
    }

    /// Whether the step may start now, and on which approved route.
    /// - Parameters:
    ///   - conditions: read again after `refreshQuota`, because a switch, a slot or a budget may change during the wait.
    ///   - access: nil when the connection is unavailable.
    ///   - refreshQuota: asks the provider for its limits without using tokens; called only for unknown or old limits.
    public static func evaluate(
        _ entryPoint: AutonomyLaunchEntryPoint, step: HandoffPlanApprovedStep, order: [AgentID] = AutonomyQuotaRouter.defaultOrder, now: Date,
        conditions: () -> Conditions,
        access: (AgentConnectionID, _ model: String?) -> RouteAccess?,
        quota: (AgentConnectionID, _ model: String?) -> CoordinatorQuotaFloor.Decision,
        refreshQuota: ((AgentConnectionID, _ model: String?) async -> CoordinatorQuotaFloor.Decision)? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async -> Decision {
        guard entryPoint != .manualUI else { return .allowed(nil) }
        return await decide(routing: step.routingMode, order: order, now: now, quota: quota, refreshQuota: refreshQuota,
                            allowsUnknown: { allowsUnknownQuota(entryPoint, $0, conditions()) }, isolation: isolation) {
            if let refusal = refusal(entryPoint, conditions(), now: now) { return .failure(.init(refusal: refusal)) }
            return routes(step, access: access)
        }
    }

    /// One connection and model that may do a backlog task.
    public struct BacklogRoute: Equatable, Sendable {
        public let agent: AgentConnectionID
        public let model: String
        public let effort: String?
        public init(agent: AgentConnectionID, model: String, effort: String? = nil) { self.agent = agent; self.model = model; self.effort = effort }
    }

    /// Whether a backlog task may start now, and on which route. The caller has checked the item itself: `AutonomyLedger.claimBacklogRun`
    /// and `AutonomyConflictGraph`. Its budget is the one of the plan queue, and its attempts are `AutonomyLedger.backlogAttemptCount`.
    /// - Parameters:
    ///   - project: read again after `refreshQuota`, like `conditions`; nil when it is gone.
    ///   - chatAgents: the agents that the project's chats use (`AutonomyBacklogGroomer.allowedProviders`).
    ///   - isIncident: a repair, whose role `autonomyFixWorker` narrows no other one.
    public static func evaluateBacklog(
        routes candidates: [BacklogRoute], chatAgents: Set<AgentID>, isIncident: Bool = false, order: [AgentID] = AutonomyQuotaRouter.defaultOrder, now: Date,
        project: () -> Project?,
        conditions: () -> Conditions,
        access: (AgentConnectionID, _ model: String?) -> RouteAccess?,
        quota: (AgentConnectionID, _ model: String?) -> CoordinatorQuotaFloor.Decision,
        refreshQuota: ((AgentConnectionID, _ model: String?) async -> CoordinatorQuotaFloor.Decision)? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async -> Decision {
        await decide(routing: .autoQuota, order: order, now: now, quota: quota, refreshQuota: refreshQuota,
                     allowsUnknown: { allowsUnknownQuota(.backlogExecutor, $0, conditions()) }, isolation: isolation) {
            if let refusal = refusal(.backlogExecutor, conditions(), now: now) { return .failure(.init(refusal: refusal)) }
            guard let project = project(), !project.isRemoved, project.resolvedAutonomyMode >= .branchOnly else { return .failure(.init(refusal: .projectNotAutonomous)) }
            let allowed = AutonomyBacklogGroomer.allowedProviders(for: project, chatAgents: chatAgents)
            let candidates = candidates.filter { allowed.contains($0.agent.agent) && !$0.model.isEmpty }
            guard !candidates.isEmpty else { return .failure(.init(refusal: .noAllowedProvider)) }
            var usable: [HandoffPlanApprovedRoute] = [], first: Refusal?
            for route in candidates {
                guard let access = access(route.agent, route.model) else { first = first ?? .routeUnavailable; continue }
                guard isIncident ? access.role.id == AgentRoleID.autonomyFixWorker && access.baseRoleID == nil
                    : access.role.id == AgentRoleID.autonomyBacklogWorker && access.baseRoleID != nil else { return .failure(.init(refusal: .roleNotAllowed)) }
                switch refusal(access) {
                case .roleNotAllowed?: return .failure(.init(refusal: .roleNotAllowed))
                case let refusal?: first = first ?? refusal
                case nil: usable.append(.init(agent: route.agent, model: route.model, effort: route.effort, roleProfileDigest: access.digest))
                }
            }
            return usable.isEmpty ? .failure(.init(refusal: first ?? .routeUnavailable)) : .success(usable)
        }
    }

    /// Whether the app may write once, without the user, into an idle chat to continue its work. It counts as a launch of the plan
    /// queue, but the chat keeps its own agent, model and role, which `access` gives as they are now.
    public static func evaluateContinuation(
        agent: AgentConnectionID, model: String, effort: String?, now: Date,
        conditions: () -> Conditions,
        access: () -> RouteAccess?,
        quota: (AgentConnectionID, _ model: String?) -> CoordinatorQuotaFloor.Decision,
        refreshQuota: ((AgentConnectionID, _ model: String?) async -> CoordinatorQuotaFloor.Decision)? = nil,
        isolation: isolated (any Actor)? = #isolation
    ) async -> Decision {
        await decide(routing: nil, order: [], now: now, quota: quota, refreshQuota: refreshQuota,
                     allowsUnknown: { allowsUnknownQuota(.queueReconciler, $0, conditions()) }, isolation: isolation) {
            if let refusal = refusal(.queueReconciler, conditions(), now: now) { return .failure(.init(refusal: refusal)) }
            guard let access = access() else { return .failure(.init(refusal: .routeUnavailable)) }
            if let refusal = refusal(access) { return .failure(.init(refusal: refusal)) }
            return .success([.init(agent: agent, model: model, effort: effort, roleProfileDigest: access.digest)])
        }
    }

    /// Finds a route with quota among the usable ones, and asks for unknown limits once. `usableRoutes` runs again after that wait.
    private static func decide(
        routing: HandoffStepRoutingMode?, order: [AgentID], now: Date,
        quota: (AgentConnectionID, String?) -> CoordinatorQuotaFloor.Decision,
        refreshQuota: ((AgentConnectionID, String?) async -> CoordinatorQuotaFloor.Decision)?,
        allowsUnknown: (AgentConnectionID) -> Bool,
        isolation: isolated (any Actor)?,
        usableRoutes: () -> Result<[HandoffPlanApprovedRoute], RefusalError>
    ) async -> Decision {
        var usable: [HandoffPlanApprovedRoute]
        switch usableRoutes() {
        case .failure(let error): return .refused(error.refusal)
        case .success(let routes): usable = routes
        }
        var decisions: [(route: HandoffPlanApprovedRoute, quota: CoordinatorQuotaFloor.Decision)] = usable.map { ($0, quota($0.agent, $0.model)) }
        if let refreshQuota, decisions.contains(where: { $0.quota == .unknown }) {
            for index in decisions.indices where decisions[index].quota == .unknown {
                decisions[index].quota = await refreshQuota(decisions[index].route.agent, decisions[index].route.model)
            }
            switch usableRoutes() {
            case .failure(let error): return .refused(error.refusal)
            case .success(let routes): usable = routes
            }
            decisions.removeAll { !usable.contains($0.route) }
        }
        let choices = decisions.filter { $0.quota != .unknown || allowsUnknown($0.route.agent) }
        if let choice = choose(choices, routing: routing, order: order) { return .allowed(choice.route, hasUnknownQuota: choice.quota == .unknown) }
        if decisions.contains(where: { $0.quota == .unknown }) { return .refused(.quotaUnknown, resumeAfter: now.addingTimeInterval(quotaRetry)) }
        let resets = decisions.compactMap { decision -> Date? in if case .low(let until) = decision.quota { until } else { nil } }
        // Every route left has quota, but the router does not know its agent or it names no model.
        guard decisions.contains(where: { $0.quota != .allowed }) else { return .refused(.noApprovedRoute) }
        return .refused(.quotaLow, resumeAfter: resets.min())
    }

    /// The user's own request may go on without known limits. Other launches may a few times, so that an account whose limits
    /// cannot be read does not stop the work at once.
    private static func allowsUnknownQuota(_ entryPoint: AutonomyLaunchEntryPoint, _ connection: AgentConnectionID, _ now: Conditions) -> Bool {
        switch entryPoint {
        case .manualUI, .coordinator: true
        case .coordinatorManagedAutoAdvance, .queueReconciler, .backlogExecutor:
            now.allowsUnknownQuota && now.unknownQuotaLaunches.map { $0[connection, default: 0] < AutonomyUnknownQuotaPolicy.maximumLaunches } == true
        }
    }

    private struct RefusalError: Error { let refusal: Refusal }

    private static func refusal(_ entryPoint: AutonomyLaunchEntryPoint, _ now: Conditions, now date: Date) -> Refusal? {
        guard now.mayLaunch else { return .mandateOff }
        if let breaker = now.breaker, breaker.isOpen { return breaker.isCorrupt ? .breakerCorrupt : .breakerOpen }
        guard AutonomyAntiSpinPolicy.allows(attempts: now.realAttempts) else { return .attemptsSpent }
        let limit = AutonomyConcurrencyPolicy.limit(now.maxConcurrent, for: entryPoint, reserveSlotForSeriousIncident: now.reserveSlotForSeriousIncident)
        guard now.liveSlots < limit else { return .noFreeSlot }
        let budget = entryPoint == .coordinator ? now.coordinatorBudget.allows(.taskLaunch, now: date) : now.queueBudget.allows(now: date)
        return budget ? nil : .budgetSpent
    }

    /// The approved routes that still have the approved rights, each with the digest of now. A changed role refuses the whole
    /// step, because it is a security change; a route that is only unavailable leaves the others.
    private static func routes(_ step: HandoffPlanApprovedStep, access: (AgentConnectionID, String?) -> RouteAccess?) -> Result<[HandoffPlanApprovedRoute], RefusalError> {
        let approved: [(agent: AgentConnectionID, model: String?, effort: String?, digest: String?)] = step.routingMode == .autoQuota
            ? (step.allowedRoutes ?? []).map { ($0.agent, $0.model, $0.effort, $0.roleProfileDigest) }
            : [(step.agent, step.model, step.effort, step.roleProfileDigest)]
        var usable: [HandoffPlanApprovedRoute] = [], first: Refusal?
        for route in approved {
            guard let access = access(route.agent, route.model) else { first = first ?? .routeUnavailable; continue }
            let narrowed = access.role.id == AgentRoleID.autonomyNoSecrets
            // Only an ordinary step approved before digests existed has none; its role ID is all there is to compare.
            guard access.role.id == step.effectiveRoleID, access.baseRoleID == step.baseRoleID, narrowed == (access.baseRoleID != nil),
                  route.digest.map({ $0 == access.digest }) ?? !narrowed else { return .failure(.init(refusal: .roleChanged)) }
            switch refusal(access) {
            case .roleNotAllowed?: return .failure(.init(refusal: .roleNotAllowed))
            case let refusal?: first = first ?? refusal
            case nil: usable.append(.init(agent: route.agent, model: route.model, effort: route.effort, roleProfileDigest: access.digest))
            }
        }
        return usable.isEmpty ? .failure(.init(refusal: first ?? .noApprovedRoute)) : .success(usable)
    }
    /// Why no chat without the user may have these rights on this connection.
    private static func refusal(_ access: RouteAccess) -> Refusal? {
        guard access.role.id != AgentRoleID.fullOperator, !access.profile.effective.isUnrestricted, access.profile != AgentRole.unreadableProfile else { return .roleNotAllowed }
        guard access.runsUnderExternalBoundary else { return .noExternalBoundary }
        return access.permissions.unmet(access.profile).isEmpty ? nil : .permissionsUnmet
    }

    private static func choose(_ decisions: [(route: HandoffPlanApprovedRoute, quota: CoordinatorQuotaFloor.Decision)],
                               routing: HandoffStepRoutingMode?, order: [AgentID]) -> (route: HandoffPlanApprovedRoute, quota: CoordinatorQuotaFloor.Decision)? {
        // A pinned step may leave the model to the project's default and name an agent the router does not order.
        guard routing == .autoQuota else { return decisions.first { $0.quota == .allowed } ?? decisions.first { $0.quota == .unknown } }
        let candidates = decisions.map { AutonomyQuotaRouter.Candidate(connection: $0.route.agent, model: $0.route.model ?? "", quota: $0.quota) }
        guard let best = AutonomyQuotaRouter.select(candidates, order: order, allowUnknown: true).first else { return nil }
        return decisions.first { $0.route.agent == best.connection && $0.route.model == best.model && $0.quota == best.quota }
    }
}
