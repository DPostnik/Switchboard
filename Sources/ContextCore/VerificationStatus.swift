import Foundation

/// Read-only projection written atomically by the project verification coordinator.
public struct VerificationStatus: Decodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let tasks: [Entry]
    public let batches: [Batch]?
    public let slot_generation: Int?
    public let release_slot: ReleaseSlot?
    public let waitlist: [WaitlistEntry]?
    public struct ReleaseSlot: Decodable, Equatable, Sendable {
        public let slot_id: String
        public let generation: Int
        public let holder_requester: [String: String]?
        public let holder_title: String
        public let batch_id: String?
        public let reserved_entry_id: String?
        public let stage: String
        public let acquired_at: Double
        public let stage_updated_at: Double
        public let expires_at: Double?
        public let expired: Bool?
        public func isExpired(at now: Date = Date()) -> Bool {
            if let expires_at, expires_at.isFinite {
                return now.timeIntervalSince1970 >= expires_at
            }
            return expired ?? false
        }
        public func remainingSeconds(at now: Date = Date()) -> Int? {
            guard let expires_at, expires_at.isFinite else { return nil }
            let delta = expires_at - now.timeIntervalSince1970
            guard delta.isFinite else { return nil }
            return Int(max(0, min(delta, 315_576_000_000)))
        }
    }
    public struct WaitlistEntry: Decodable, Identifiable, Equatable, Sendable {
        public let id: String
        public let kind: String
        public let requester: [String: String]
        public let title: String
        public let queued_at: Double
        public let attempts: Int
        public let status: String
    }
    public struct Batch: Decodable, Identifiable, Equatable, Sendable {
        public let id: String
        public let status: String
        public let created_at: Double
        public let started_at: Double?
        public let finished_at: Double?
        public var waitingSeconds: Int { Self.elapsed(from: created_at, to: started_at ?? finished_at ?? Date().timeIntervalSince1970) }
        public var runningSeconds: Int? {
            started_at.map { Self.elapsed(from: $0, to: finished_at ?? Date().timeIntervalSince1970) }
        }
        private static func elapsed(from start: Double, to end: Double) -> Int {
            let seconds = end - start
            guard seconds.isFinite, seconds > 0 else { return 0 }
            return Int(min(seconds, 315_576_000_000))
        }
    }
    public struct Entry: Decodable, Identifiable, Equatable, Sendable {
        public let id: String
        public let title: String?
        public let status: String
        public let blocker: String?
        public let batch_id: String?
        /// The chat session that submitted the task.
        public let requester: [String: String]?
        /// The commit that published the task.
        public let commit: String?
    }
    public static func decode(_ data: Data) throws -> Self {
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.schemaVersion == 1 else { throw StatusError.unsupportedVersion }
        return value
    }
    public enum StatusError: Error { case unsupportedVersion }
    public static func title(_ status: String, language: AppLanguage = L10n.language) -> String {
        let pair: (String, String)
        switch status {
        case "queued", "ready": pair = ("Готово к проверке", "Ready for verification")
        case "waiting", "waiting_dependencies": pair = ("Ожидает зависимость", "Waiting for dependency")
        case "planned": pair = ("В очереди проверки", "Verification queued")
        case "running": pair = ("Идёт проверка", "Verification running")
        case "passed", "verified": pair = ("Проверено", "Verified")
        case "awaiting_live", "awaiting_live_verification": pair = ("Нужна проверка в приложении", "App verification needed")
        case "failed": pair = ("Нужно исправление", "Fix needed")
        case "flaky": pair = ("Нестабильная проверка", "Unstable check")
        case "interrupted": pair = ("Прервано; результат не подтверждён", "Interrupted; result unconfirmed")
        case "blocked", "conflict": pair = ("Проверка заблокирована", "Verification blocked")
        case "cancelled": pair = ("Отменено", "Cancelled")
        case "published": pair = ("Опубликовано", "Published")
        default: pair = ("Неизвестное состояние", "Unknown status")
        }
        return L10n.text(pair.0, pair.1, language: language)
    }
    public static func stageTitle(_ stage: String, language: AppLanguage = L10n.language) -> String {
        let pair: (String, String)
        switch stage {
        case "reserved": pair = ("Зарезервирован за следующим чатом", "Reserved for next chat")
        case "preparing": pair = ("Подготовка патча", "Preparing patch")
        case "building": pair = ("Идёт сборка и тесты", "Building and testing")
        case "fixing": pair = ("Исправление ошибки", "Fixing failure")
        case "awaiting_install": pair = ("Ожидает установки", "Awaiting install")
        case "awaiting_restart": pair = ("Ожидает перезапуска и проверки", "Awaiting restart and live check")
        case "publishing": pair = ("Публикация в main", "Publishing to main")
        default: pair = ("Неизвестная стадия", "Unknown stage")
        }
        return L10n.text(pair.0, pair.1, language: language)
    }
    public static func waitlistStatusTitle(_ status: String, language: AppLanguage = L10n.language) -> String {
        let pair: (String, String)
        switch status {
        case "waiting": pair = ("В очереди", "Waiting")
        case "missed": pair = ("Не ответил на пробуждение", "Missed wake-up")
        default: pair = ("Неизвестно", "Unknown")
        }
        return L10n.text(pair.0, pair.1, language: language)
    }
    public static func isValidUUID(_ value: String) -> Bool {
        UUID(uuidString: value) != nil
    }
    public static func isActiveTaskStatus(_ status: String) -> Bool {
        switch status {
        case "queued", "ready", "waiting", "waiting_dependencies", "planned", "running":
            return true
        default:
            return false
        }
    }
    /// The queue in one line for the Overview page.
    public struct Summary: Equatable, Sendable {
        /// What holds the release slot or is being verified, with its stage.
        public var current: (title: String, stage: String)?
        public var waiting = 0
        public var needsLiveCheck = 0
        public var isIdle: Bool { current == nil && waiting == 0 && needsLiveCheck == 0 }
        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.current?.title == rhs.current?.title && lhs.current?.stage == rhs.current?.stage
                && lhs.waiting == rhs.waiting && lhs.needsLiveCheck == rhs.needsLiveCheck
        }
    }
    public func summary(forceReleasedSlotIDs: Set<String> = [], removedWaitlistIDs: Set<String> = [], language: AppLanguage = L10n.language) -> Summary {
        let active = activeQueueTasks(forceReleasedSlotIDs: forceReleasedSlotIDs, limit: tasks.count)
        var summary = Summary()
        if let slot = release_slot, !forceReleasedSlotIDs.contains(slot.slot_id) {
            summary.current = (slot.holder_title, Self.stageTitle(slot.stage, language: language))
        } else if let running = active.first(where: { $0.status == "running" }) {
            summary.current = (running.title ?? running.id, Self.title(running.status, language: language))
        }
        summary.waiting = (waitlist ?? []).filter { !removedWaitlistIDs.contains($0.id) }.count
            + active.filter { Self.isActiveTaskStatus($0.status) && $0.status != "running" }.count
        summary.needsLiveCheck = active.filter { !Self.isActiveTaskStatus($0.status) }.count
        return summary
    }
    /// Returns only tasks truly in the live queue right now: queued/planned/running tasks,
    /// plus `awaiting_live` tasks belonging to the current active `release_slot` batch.
    /// Historical `verified` and abandoned `awaiting_live` tasks from earlier batches are excluded.
    public func activeQueueTasks(forceReleasedSlotIDs: Set<String> = [], limit: Int = 10) -> [Entry] {
        let activeBatchID: String? = {
            guard let slot = release_slot, !forceReleasedSlotIDs.contains(slot.slot_id) else { return nil }
            return slot.batch_id
        }()
        let filtered = tasks.filter { task in
            if Self.isActiveTaskStatus(task.status) { return true }
            if (task.status == "awaiting_live" || task.status == "awaiting_live_verification"),
               let activeBatchID, task.batch_id == activeBatchID {
                return true
            }
            return false
        }
        return Array(filtered.suffix(max(0, limit)).reversed())
    }
}
