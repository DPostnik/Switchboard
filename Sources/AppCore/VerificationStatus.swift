import Foundation

/// Read-only projection written atomically by the project verification coordinator.
public struct VerificationStatus: Decodable, Equatable, Sendable {
    public let schemaVersion: Int
    public let tasks: [Entry]
    public let batches: [Batch]?
    public let slot_generation: Int?
    public let release_slot: ReleaseSlot?
    public let waitlist: [WaitlistEntry]?
    public let train_runs: [TrainRun]?
    public let active_train: TrainRun?
    public let base_health: BaseHealth?
    /// The batch whose build was installed last; absent in the status of an older queue script.
    public let install_lease: InstallLease?
    /// One verified batch, one installation and one publication for the tasks of several chats.
    public struct TrainRun: Decodable, Identifiable, Equatable, Sendable {
        public let id: String
        public let state: String
        public let base_head_sha: String
        public let verified_head_sha: String?
        public let batch_id: String?
        public let task_ids: [String]
        public let survivor_task_ids: [String]?
        public let culprit_task_ids: [String]?
        public let conflict_task_ids: [String]?
        public let leader_requester: [String: String]?
        public let leader_pid: Int32?
        public let reclaim_reason: String?
        public let deadline_at: Double?
        public let attempts: Int?
        public let infra_retries: Int?
        /// By the requester as canonical JSON, or `manual` for a confirmation without a chat.
        public let participant_confirmations: [String: ParticipantConfirmation]?
        public let detail: String?
        public let created_at: Double?
        public let updated_at: Double?
        /// The tasks that are still in the train.
        public var passengerIDs: [String] { survivor_task_ids.flatMap { $0.isEmpty ? nil : $0 } ?? task_ids }
        public var isFinished: Bool { ["published", "failed", "cancelled", "reverted", "escalated", "base_broken"].contains(state) }
    }
    /// The evidence is written by agents, so a field of another type counts as absent.
    public struct ParticipantConfirmation: Decodable, Equatable, Sendable {
        public let at: Double?
        public let verified_by: String?
        public let checks: [String]?
        private enum CodingKeys: String, CodingKey { case at, verified_by, checks }
        public init(from decoder: any Decoder) throws {
            let values = try? decoder.container(keyedBy: CodingKeys.self)
            at = try? values?.decodeIfPresent(Double.self, forKey: .at)
            verified_by = try? values?.decodeIfPresent(String.self, forKey: .verified_by)
            checks = try? values?.decodeIfPresent([String].self, forKey: .checks)
        }
    }
    public struct BaseHealth: Decodable, Equatable, Sendable {
        public let head_sha: String
        public let status: String
        public let checked_at: Double?
        public let detail: String?
    }
    public struct InstallLease: Decodable, Equatable, Sendable {
        public let batch_id: String
    }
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
        /// `train` when every participant holds the slot; absent or `solo` for one chat.
        public let slot_kind: String?
        public let participant_requesters: [[String: String]]?
        public let train_id: String?
        public let train_leader: [String: String]?
        public let reclaim_reason: String?
        /// Set while the slot waits for the app restart; its time then stands still, up to the cap.
        public let restart_paused_at: Double?
        /// `RESTART_WAIT_HARD_CAP_SECONDS` of the queue.
        public static let restartWaitCapSeconds: Double = 45 * 60
        public var waitsForRestart: Bool { stage == "awaiting_restart" && restart_paused_at != nil }
        private var deadline: Double? { waitsForRestart ? stage_updated_at + Self.restartWaitCapSeconds : expires_at }
        public func isExpired(at now: Date = Date()) -> Bool {
            if let deadline, deadline.isFinite {
                return now.timeIntervalSince1970 >= deadline
            }
            return expired ?? false
        }
        public func remainingSeconds(at now: Date = Date()) -> Int? {
            guard let deadline, deadline.isFinite else { return nil }
            let delta = deadline - now.timeIntervalSince1970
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
        public let commit_message: String?
        public let touched_targets: [String]?
        public let train_eligible: Bool?
        public let skip_count: Int?
        public let eligible_wait_seconds: Double?
        public let wake_sent_at: Double?
        public let train_id: String?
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
        case "batch_conflict": pair = ("Не сочетается с пачкой, вернётся в очередь", "Conflicts with the batch, returns to the queue")
        case "base_broken": pair = ("Основная ветка не проходит проверку", "The base branch fails its checks")
        case "stale": pair = ("Устарело, нужна новая заявка", "Out of date, submit it again")
        case "reverted": pair = ("Возвращена прежняя сборка", "Previous build restored")
        case "escalated": pair = ("Нужно решение пользователя", "Needs the user's decision")
        case "stale_restart_wait": pair = ("Не дождалось перезапуска, нужна новая заявка", "The restart did not come in time, submit it again")
        case "legacy_build_running": pair = ("Ожидает окончания другой сборки", "Waiting for another build to end")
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
    public static func trainStateTitle(_ state: String, language: AppLanguage = L10n.language) -> String {
        let pair: (String, String)
        switch state {
        case "collecting": pair = ("Сбор задач", "Collecting tasks")
        case "pre_check": pair = ("Предварительная проверка", "Preliminary check")
        case "running": pair = ("Идёт сборка и тесты", "Building and testing")
        case "flake_check": pair = ("Повтор нестабильной проверки", "Repeating an unstable check")
        case "isolating": pair = ("Поиск задачи с ошибкой", "Finding the failing task")
        case "base_health_check": pair = ("Проверка основной ветки", "Checking the base branch")
        case "recombining": pair = ("Пересборка пачки", "Combining the batch again")
        case "infra_requeue": pair = ("Повтор после сбоя среды", "Repeating after an environment failure")
        case "awaiting_install": pair = ("Ожидает установки", "Awaiting install")
        case "awaiting_restart": pair = ("Ожидает перезапуска и проверки", "Awaiting restart and live check")
        case "post_restart_soak": pair = ("Наблюдение после перезапуска", "Observation after the restart")
        case "verified": pair = ("Проверено", "Verified")
        case "publishing": pair = ("Публикация в main", "Publishing to main")
        case "published": pair = ("Опубликовано", "Published")
        case "failed": pair = ("Проверка не прошла", "Checks failed")
        case "base_broken": pair = ("Основная ветка не проходит проверку", "The base branch fails its checks")
        case "reverted": pair = ("Возвращена прежняя сборка", "Previous build restored")
        case "escalated": pair = ("Нужно решение пользователя", "Needs the user's decision")
        case "cancelled": pair = ("Отменено", "Cancelled")
        default: pair = ("Неизвестная фаза", "Unknown phase")
        }
        return L10n.text(pair.0, pair.1, language: language)
    }
    private static func trainTitle(_ train: TrainRun, language: AppLanguage) -> String {
        let count = train.passengerIDs.count, tens = count % 100, units = count % 10
        let word = (11...14).contains(tens) ? "задач" : units == 1 ? "задача" : (2...4).contains(units) ? "задачи" : "задач"
        return L10n.text("Пачка: \(count) \(word)", "Batch: \(count) \(count == 1 ? "task" : "tasks")", language: language)
    }
    public static func trainSummaryLine(_ train: TrainRun, language: AppLanguage = L10n.language) -> String {
        trainTitle(train, language: language) + " · " + trainStateTitle(train.state, language: language)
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
        case "queued", "ready", "waiting", "waiting_dependencies", "planned", "running", "batch_conflict":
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
        if let train = currentTrain(forceReleasedSlotIDs) {
            summary.current = (Self.trainTitle(train, language: language), Self.trainStateTitle(train.state, language: language))
        } else if let slot = release_slot, !forceReleasedSlotIDs.contains(slot.slot_id) {
            summary.current = (slot.holder_title, Self.stageTitle(slot.stage, language: language))
        } else if let running = active.first(where: { $0.status == "running" }) {
            summary.current = (running.title ?? running.id, Self.title(running.status, language: language))
        }
        summary.waiting = (waitlist ?? []).filter { !removedWaitlistIDs.contains($0.id) }.count
            + active.filter { Self.isActiveTaskStatus($0.status) && $0.status != "running" }.count
        summary.needsLiveCheck = active.filter { !Self.isActiveTaskStatus($0.status) }.count
        return summary
    }
    /// The unfinished train, unless another holder has the slot or the user released the train's own.
    private func currentTrain(_ forceReleasedSlotIDs: Set<String>) -> TrainRun? {
        guard let active_train, !active_train.isFinished else { return nil }
        if let slot = release_slot, slot.train_id != active_train.id || forceReleasedSlotIDs.contains(slot.slot_id) { return nil }
        return active_train
    }
    /// Returns only tasks truly in the live queue right now: queued/planned/running tasks,
    /// plus `awaiting_live` tasks belonging to the current active `release_slot` batch.
    /// Historical `verified` and abandoned `awaiting_live` tasks from earlier batches are excluded.
    public func activeQueueTasks(forceReleasedSlotIDs: Set<String> = [], limit: Int = 10) -> [Entry] {
        let activeBatchID: String? = {
            guard let slot = release_slot, !forceReleasedSlotIDs.contains(slot.slot_id) else { return nil }
            return slot.batch_id
        }() ?? currentTrain(forceReleasedSlotIDs)?.batch_id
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
