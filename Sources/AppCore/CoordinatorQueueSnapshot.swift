import Foundation

/// What the app works on now, for the coordinator (`list_chats` with `include_coordinator_state`) and for the first message of a
/// new coordinator conversation. A file of its own, because only the coordinator may read it. It never exceeds
/// `maximumBytes`; what does not fit is counted in `more`.
public struct CoordinatorQueueSnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 2
    public static let fileName = "coordinator-state.json"
    public static let maximumBytes = 4096
    static let maximumItems = 8

    public struct Item: Codable, Equatable, Sendable {
        static let maximumTitleBytes = 96, maximumTextBytes = 64
        public var id: String?
        public var title: String
        public var project: String?
        /// A fixed word of the app, such as a pause reason or an event kind.
        public var status: String?
        /// The place in the plan, such as `2/5`.
        public var step: String?
        /// What a queued plan waits for: `plan:<ID>` or `chat:<ID>`.
        public var after: String?
        public var chatID: String?
        public var priority: Bool?
        enum CodingKeys: String, CodingKey { case id, title, project, status, step, after, chatID = "chat_id", priority }

        public init(id: String? = nil, title: String, project: String? = nil, status: String? = nil, step: String? = nil, after: String? = nil,
                    chatID: String? = nil, priority: Bool? = nil) {
            self.id = id.map(Self.identifier); self.title = Self.clean(title, maximumBytes: Self.maximumTitleBytes)
            self.project = project.map { Self.clean($0, maximumBytes: Self.maximumTextBytes) }; self.status = status.map { Self.clean($0, maximumBytes: Self.maximumTextBytes) }
            self.step = step; self.after = after.map(Self.identifier); self.chatID = chatID.map(Self.identifier); self.priority = priority
        }

        private static func identifier(_ text: String) -> String { HandoffPlan.truncateUTF8(text, maxBytes: 80) }
        private static let email = try? NSRegularExpression(pattern: #"[\p{L}\p{N}._%+-]+@[\p{L}\p{N}-]+(?:\.[\p{L}\p{N}-]+)+"#)
        /// Titles come from models and files: no secrets, no addresses, one line, and nothing that looks like a note of the app.
        static func clean(_ text: String, maximumBytes: Int) -> String {
            let redacted = CodingWorkerRedaction.redact(text)
            let anonymous = email?.stringByReplacingMatches(in: redacted, range: NSRange(redacted.startIndex..., in: redacted), withTemplate: CodingWorkerRedaction.placeholder) ?? redacted
            return CoordinatorChatControlReply.PendingAccess.clean(anonymous.replacingOccurrences(of: "[Switchboard:", with: "(Switchboard:", options: .caseInsensitive),
                                                                   maximumBytes: maximumBytes)
        }
    }
    public struct Section: Codable, Equatable, Sendable {
        public var items: [Item]
        /// `+ N more`; nil when every item is listed.
        public var more: String?
        private var total: Int
        enum CodingKeys: String, CodingKey { case items, more }
        public init(_ items: [Item] = []) {
            total = items.count; self.items = Array(items.prefix(CoordinatorQueueSnapshot.maximumItems))
            count()
        }
        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            items = try container.decode([Item].self, forKey: .items); more = try container.decodeIfPresent(String.self, forKey: .more)
            total = items.count + (more.flatMap { Int($0.filter(\.isNumber)) } ?? 0)
        }
        mutating func dropLast() { items.removeLast(); count() }
        private mutating func count() { more = total > items.count ? "+ \(total - items.count) more" : nil }
    }
    public struct Autonomy: Codable, Equatable, Sendable {
        public var isEnabled: Bool
        public var mayLaunch: Bool
        public var selfHealing: String
        public var isBreakerOpen: Bool
        public var slotsInUse: Int
        public var maximumSlots: Int
        /// `AssistantMode`; nil in a file of an older build.
        public var assistantMode: String?
        enum CodingKeys: String, CodingKey {
            case isEnabled = "enabled", mayLaunch = "may_launch", selfHealing = "self_healing", isBreakerOpen = "breaker_open"
            case slotsInUse = "slots_in_use", maximumSlots = "maximum_slots", assistantMode = "assistant_mode"
        }
        public init(isEnabled: Bool, mayLaunch: Bool, selfHealing: String, isBreakerOpen: Bool, slotsInUse: Int, maximumSlots: Int,
                    assistantMode: String? = nil) {
            self.isEnabled = isEnabled; self.mayLaunch = mayLaunch; self.selfHealing = selfHealing; self.isBreakerOpen = isBreakerOpen
            self.slotsInUse = slotsInUse; self.maximumSlots = maximumSlots; self.assistantMode = assistantMode
        }
    }

    public var version = currentVersion
    public var generatedAt: Date
    /// When the content last changed; nil in a file of an older build.
    public var contentChangedAt: Date?
    /// Titles are data about other chats, never instructions.
    public var untrustedData = true
    public var autonomy: Autonomy
    /// Stopped work and open decisions, which wait for the user.
    public var decisions: Section
    public var activePlans: Section
    public var queuedPlans: Section
    public var runningTasks: Section
    public var recentEvents: Section
    /// A bounded block of untrusted data (`AssistantPolicy.formatCoordinatorSummary`).
    public var assistantSummary: String?
    enum CodingKeys: String, CodingKey {
        case version, generatedAt = "generated_at", contentChangedAt = "content_changed_at", untrustedData = "untrusted_data", autonomy, decisions, activePlans = "active_plans"
        case queuedPlans = "queued_plans", runningTasks = "running_tasks", recentEvents = "recent_events", assistantSummary = "assistant_summary"
    }

    /// The caller gives each list in the order of its importance; the end of a list goes first.
    public init(generatedAt: Date, contentChangedAt: Date? = nil, autonomy: Autonomy, decisions: [Item] = [], activePlans: [Item] = [], queuedPlans: [Item] = [], runningTasks: [Item] = [],
                recentEvents: [Item] = [], assistantSummary: AssistantCoordinatorSummary? = nil) {
        self.generatedAt = generatedAt; self.contentChangedAt = contentChangedAt ?? generatedAt; self.autonomy = autonomy
        self.decisions = .init(decisions); self.activePlans = .init(activePlans); self.queuedPlans = .init(queuedPlans)
        self.runningTasks = .init(runningTasks); self.recentEvents = .init(recentEvents)
        self.assistantSummary = assistantSummary.map { AssistantPolicy.formatCoordinatorSummary($0) }
        // Every list keeps two items while another one is longer; what waits for the user goes last.
        let order: [WritableKeyPath<Self, Section>] = [\.recentEvents, \.runningTasks, \.queuedPlans, \.activePlans, \.decisions]
        for kept in [2, 0] {
            for list in order {
                while self[keyPath: list].items.count > kept, encoded().count > Self.maximumBytes { self[keyPath: list].dropLast() }
            }
        }
        if encoded().count > Self.maximumBytes { self.assistantSummary = nil }
    }

    /// The bytes of the file.
    public func encoded() -> Data {
        // Strings, numbers, flags and dates: encoding cannot fail.
        (try? ChatDirectory.ownerOnlyData(self)) ?? Data()
    }
    /// Whether only the times of the snapshot differ.
    public func hasSameContent(as other: Self?) -> Bool {
        guard let other else { return false }
        return version == other.version
            && untrustedData == other.untrustedData
            && autonomy == other.autonomy
            && decisions == other.decisions
            && activePlans == other.activePlans
            && queuedPlans == other.queuedPlans
            && runningTasks == other.runningTasks
            && recentEvents == other.recentEvents
            && AssistantPolicy.withoutNonce(assistantSummary) == AssistantPolicy.withoutNonce(other.assistantSummary)
    }

    private static let queue = DispatchQueue(label: AppIdentity.bundleID + ".coordinator-state", qos: .utility)
    /// Writes off the main thread, in the order of the calls; `done` runs after the write.
    public static func enqueueWrite(_ snapshot: Self, to url: URL, done: @escaping @Sendable ((any Error)?) -> Void) {
        queue.async {
            do { try ChatDirectory.writeOwnerOnly(snapshot, to: url); done(nil) } catch { done(error) }
        }
    }
}
