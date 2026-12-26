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
}

/// How many agents may work at once without the user. The number in use always comes from the live state, never from a
/// counter, so it cannot drift after a crash.
public enum AutonomyConcurrencyPolicy {
    public static let limits = 1...3
    public static let defaultLimit = 2
    public static func clamp(_ value: Int) -> Int { min(max(value, limits.lowerBound), limits.upperBound) }

    /// - Parameters:
    ///   - busyChatIDs: chats that run, send or do background work now.
    ///   - fixWorkerActive: a self-repair is under way, also while its chat does not run.
    ///   - own: the step being launched, which its caller has already marked `.preparing`.
    public static func liveSlotCount(state: SavedState, busyChatIDs: Set<String>, fixWorkerActive: Bool, excluding own: HandoffPlanRef? = nil) -> Int {
        let chats = state.chats.filter {
            busyChatIDs.contains($0.id) && ($0.isLaunchedByCoordinator || $0.roleID?.hasPrefix(AgentRoleID.internalPrefix) == true)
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
        let fixWorker = fixWorkerActive && !chats.contains { $0.roleID == AgentRoleID.autonomyFixWorker }
        return chatIDs.count + steps.count + (fixWorker ? 1 : 0)
    }
}

/// Stops a flood of launches that no model asked for (auto-advance and the plan queue). Apart from
/// `CoordinatorWakeupBudget.Bucket.taskLaunch`, which limits the coordinator's own turns.
public struct AutonomyQueueBudget: Codable, Hashable, Sendable {
    public static let perHour = 20, perDay = 80
    private static let hour: TimeInterval = 3600, day: TimeInterval = 24 * 3600
    private var launches: [Date] = []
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
    /// An account whose limits are unknown is asked again after this long.
    public static let quotaRetry: TimeInterval = 300

    public enum Refusal: Equatable, CaseIterable, Sendable {
        case mandateOff, breakerOpen, breakerCorrupt, noFreeSlot, budgetSpent, attemptsSpent
        case noApprovedRoute, routeUnavailable, roleChanged, roleNotAllowed, noExternalBoundary, permissionsUnmet
        case quotaUnknown, quotaLow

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
                L10n.text("У агента осталось меньше 20 % лимита.", "The agent has less than 20% of its limit left.", language: language)
            }
        }
    }

    public struct Decision: Equatable, Sendable {
        /// The agent and model to launch with; nil for a refusal and for the user's own launch, which keeps its choice.
        public let route: HandoffPlanApprovedRoute?
        public let refusal: Refusal?
        /// When asking again makes sense; nil when only a change of the settings or the user helps, or the time is unknown.
        public let resumeAfter: Date?
        public var isAllowed: Bool { refusal == nil }
        public var ledgerReason: String? { refusal == nil ? nil : AgentCapabilityRecord.Reason.autonomyLaunchGateRefused }

        static func allowed(_ route: HandoffPlanApprovedRoute?) -> Self { .init(route: route, refusal: nil, resumeAfter: nil) }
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
        /// `liveSlots` is `AutonomyConcurrencyPolicy.liveSlotCount`; `realAttempts` is 0 for a card outside a plan.
        public init(state: SavedState, liveSlots: Int, realAttempts: Int?) {
            mayLaunch = state.coordinatorMayLaunch; breaker = state.autonomyCircuitBreaker
            maxConcurrent = state.resolvedMaxConcurrentAutonomousWorkers
            coordinatorBudget = state.coordinatorWakeupBudget ?? .init(); queueBudget = state.autonomyQueueBudget ?? .init()
            self.liveSlots = liveSlots; self.realAttempts = realAttempts
        }
    }

    /// The step's role as it is now on one connection.
    public struct RouteAccess: Sendable {
        public var role: AgentRole
        /// The project role that `role` narrows now; nil unless `role` is `autonomyNoSecrets`.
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
        func usableRoutes() -> Result<[HandoffPlanApprovedRoute], RefusalError> {
            if let refusal = refusal(entryPoint, conditions(), now: now) { return .failure(.init(refusal: refusal)) }
            return routes(step, access: access)
        }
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
        if let route = choose(decisions, routing: step.routingMode, order: order) { return .allowed(route) }
        if decisions.contains(where: { $0.quota == .unknown }) { return .refused(.quotaUnknown, resumeAfter: now.addingTimeInterval(quotaRetry)) }
        let resets = decisions.compactMap { decision -> Date? in if case .low(let until) = decision.quota { until } else { nil } }
        // Every route left has quota, but the router does not know its agent or it names no model.
        guard decisions.contains(where: { $0.quota != .allowed }) else { return .refused(.noApprovedRoute) }
        return .refused(.quotaLow, resumeAfter: resets.min())
    }

    private struct RefusalError: Error { let refusal: Refusal }

    private static func refusal(_ entryPoint: AutonomyLaunchEntryPoint, _ now: Conditions, now date: Date) -> Refusal? {
        guard now.mayLaunch else { return .mandateOff }
        if let breaker = now.breaker, breaker.isOpen { return breaker.isCorrupt ? .breakerCorrupt : .breakerOpen }
        guard AutonomyAntiSpinPolicy.allows(attempts: now.realAttempts) else { return .attemptsSpent }
        guard now.liveSlots < now.maxConcurrent else { return .noFreeSlot }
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
            guard access.role.id != AgentRoleID.fullOperator, !access.profile.effective.isUnrestricted,
                  access.profile != AgentRole.unreadableProfile else { return .failure(.init(refusal: .roleNotAllowed)) }
            guard access.runsUnderExternalBoundary else { first = first ?? .noExternalBoundary; continue }
            guard access.permissions.unmet(access.profile).isEmpty else { first = first ?? .permissionsUnmet; continue }
            usable.append(.init(agent: route.agent, model: route.model, effort: route.effort, roleProfileDigest: access.digest))
        }
        return usable.isEmpty ? .failure(.init(refusal: first ?? .noApprovedRoute)) : .success(usable)
    }

    private static func choose(_ decisions: [(route: HandoffPlanApprovedRoute, quota: CoordinatorQuotaFloor.Decision)],
                               routing: HandoffStepRoutingMode?, order: [AgentID]) -> HandoffPlanApprovedRoute? {
        // A pinned step may leave the model to the project's default and name an agent the router does not order.
        guard routing == .autoQuota else { return decisions.first { $0.quota == .allowed }?.route }
        let candidates = decisions.map { AutonomyQuotaRouter.Candidate(connection: $0.route.agent, model: $0.route.model ?? "", quota: $0.quota) }
        guard let best = AutonomyQuotaRouter.select(candidates, order: order).first else { return nil }
        return decisions.first { $0.route.agent == best.connection && $0.route.model == best.model && $0.quota == .allowed }?.route
    }
}
