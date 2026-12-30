import AgentContract
import Foundation

/// Chooses the connection and model of autonomous work. Each choice names one verified model of one connection, so a request
/// never moves to another model on its own; the last `CoordinatorQuotaFloor.minimumRemainingPercent` of each account stays with the user.
public enum AutonomyQuotaRouter {
    public static let defaultOrder: [AgentID] = [.claudeCode, .antigravity, .codex]

    public struct Candidate: Equatable, Sendable {
        public let connection: AgentConnectionID
        public let model: String
        public let quota: CoordinatorQuotaFloor.Decision
        public init(connection: AgentConnectionID, model: String, quota: CoordinatorQuotaFloor.Decision) {
            self.connection = connection; self.model = model; self.quota = quota
        }
    }

    /// The stored order without repeated and unknown agents; agents it does not name follow in the default order.
    public static func order(_ stored: [String]?) -> [AgentID] {
        ((stored ?? []).map(AgentID.init(rawValue:)).filter(defaultOrder.contains) + defaultOrder)
            .reduce(into: []) { order, agent in if !order.contains(agent) { order.append(agent) } }
    }

    /// The first preferred model the connection offers. Before it has listed any, the first preferred one; the adapter then
    /// refuses the request unsent if that model is missing.
    public static func pin(_ preferred: [String], offered: [String]) -> String? {
        offered.isEmpty ? preferred.first : preferred.first(where: offered.contains)
    }

    /// Candidates with enough quota, best first; a later one is used only when nothing was sent to the one before.
    /// `excluding` keeps an independent check away from the connection whose work it judges. `allowUnknown` adds those with
    /// unknown limits after all others.
    public static func select(_ candidates: [Candidate], order: [AgentID] = defaultOrder, excluding: AgentConnectionID? = nil, allowUnknown: Bool = false) -> [Candidate] {
        (allowUnknown ? [CoordinatorQuotaFloor.Decision.allowed, .unknown] : [.allowed]).flatMap { quota in
            order.flatMap { agent in
                candidates.filter { $0.connection.agent == agent && $0.connection != excluding && $0.quota == quota && !$0.model.isEmpty }
            }
        }
    }
}

/// Rolling limits of incident diagnoses, apart from the coordinator's budgets, and a growing pause for each repeated problem.
public struct AutonomyTriageBudget: Codable, Hashable, Sendable {
    public static let perHour = 6, perDay = 24
    public static let firstPause: TimeInterval = 1800, longestPause: TimeInterval = 86_400
    /// A problem that was not diagnosed for this long starts again without a pause.
    static let memory: TimeInterval = 7 * 86_400
    private static let hour: TimeInterval = 3600, day: TimeInterval = 86_400

    private struct Attempts: Codable, Hashable, Sendable { var count: Int; var last: Date }
    private var uses: [Date] = []
    private var attempts: [String: Attempts] = [:]
    public init() {}

    /// When a diagnosis of this problem may start: `now`, or the later of the rate limit and the problem's own pause.
    public func nextAllowed(_ fingerprint: String, now: Date) -> Date {
        func free(_ limit: Int, _ window: TimeInterval) -> Date {
            let used = uses.filter { now.timeIntervalSince($0) < window }.sorted()
            return used.count < limit ? now : used[used.count - limit].addingTimeInterval(window)
        }
        var next = max(free(Self.perHour, Self.hour), free(Self.perDay, Self.day))
        if let known = attempts[fingerprint], now.timeIntervalSince(known.last) < Self.memory {
            next = max(next, known.last.addingTimeInterval(min(Self.firstPause * pow(2, Double(known.count - 1)), Self.longestPause)))
        }
        return next
    }
    /// Takes one use; false and unchanged when it is too early.
    public mutating func consume(_ fingerprint: String, now: Date) -> Bool {
        guard nextAllowed(fingerprint, now: now) <= now else { return false }
        uses = uses.filter { now.timeIntervalSince($0) < Self.day } + [now]
        attempts = attempts.filter { now.timeIntervalSince($0.value.last) < Self.memory }
        attempts[fingerprint] = Attempts(count: (attempts[fingerprint]?.count ?? 0) + 1, last: now)
        return true
    }
}
