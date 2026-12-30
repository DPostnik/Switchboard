import Foundation
import AgentContract
import Darwin

/// The agent a scheduled job runs on, stored as its raw string in `scheduled-jobs.json` and run records.
/// Open like `AgentID`: a value written by a newer build (another agent) decodes as itself, is kept on save and never
/// runs as Codex; the app runs only engines it has registered (`AgentIntegrationFactory`).
public struct JobEngine: RawRepresentable, Codable, Hashable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer(); try container.encode(rawValue)
    }
    public static let codex = Self(rawValue: "codex")
    public static let claude = Self(rawValue: "claude")
    /// The ACP agent (user request 2026-12-09: scheduled jobs on Antigravity).
    public static let antigravity = Self(rawValue: "antigravity")
    /// Retired Gemini CLI engine; kept as a decode-compat constant so legacy `scheduled-jobs.json` entries stay readable.
    public static let gemini = Self(rawValue: "gemini")
    /// The engines this build knows; an agent request may only create jobs on one of them.
    public static let known: [JobEngine] = [.codex, .claude, .antigravity]
    public var title: String {
        switch self {
        case .codex: "Codex"
        case .claude: "Claude Code"
        case .antigravity: "Antigravity"
        case .gemini: "Gemini CLI"
        default: rawValue
        }
    }
    /// Legacy engine values predate `AgentID`; any other engine value is its agent's ID.
    public var agentID: AgentID {
        switch self {
        case .codex: .codex
        case .claude: .claudeCode
        case .gemini: AgentID(rawValue: "gemini-cli")
        default: AgentID(rawValue: rawValue)
        }
    }
}

/// Deliberately bounded RRULE support. Unsupported fields are rejected, never ignored.
public struct JobSchedule: Codable, Equatable, Sendable {
    public var rule: String
    public var timeZone: String
    public var once: Date?
    public init(rule: String = "FREQ=DAILY;BYHOUR=9;BYMINUTE=0", timeZone: String = TimeZone.current.identifier, once: Date? = nil) {
        self.rule = rule; self.timeZone = timeZone; self.once = once
    }
    public func next(after date: Date) throws -> Date? {
        guard let zone = TimeZone(identifier: timeZone) else { throw Self.invalid }
        if let once { return once > date ? once : nil }
        if rule.isEmpty { return nil }
        let raw = rule.hasPrefix("RRULE:") ? String(rule.dropFirst(6)) : rule
        var fields: [String: String] = [:]
        for part in raw.split(separator: ";", omittingEmptySubsequences: false) {
            let pair = part.split(separator: "=", omittingEmptySubsequences: false)
            guard pair.count == 2, fields[String(pair[0])] == nil else { throw Self.invalid }
            fields[String(pair[0])] = String(pair[1])
        }
        let interval = Int(fields["INTERVAL"] ?? "1") ?? 0
        guard (1...525600).contains(interval) else { throw Self.invalid }
        if fields["FREQ"] == "MINUTELY" || fields["FREQ"] == "HOURLY" {
            guard Set(fields.keys).isSubset(of: ["FREQ", "INTERVAL"]) else { throw Self.invalid }
            return date.addingTimeInterval(Double(interval) * (fields["FREQ"] == "HOURLY" ? 3600 : 60))
        }
        guard ["DAILY", "WEEKLY"].contains(fields["FREQ"] ?? ""), interval == 1,
              Set(fields.keys).isSubset(of: ["FREQ", "INTERVAL", "BYHOUR", "BYMINUTE", "BYSECOND", "BYDAY"]),
              fields["BYSECOND"] == nil || fields["BYSECOND"] == "0" else { throw Self.invalid }
        func numbers(_ key: String, range: ClosedRange<Int>) throws -> [Int] {
            guard let value = fields[key] else { throw Self.invalid }
            let parts = value.split(separator: ",", omittingEmptySubsequences: false)
            let values = parts.compactMap { Int($0) }
            guard !values.isEmpty, values.count == parts.count, values.allSatisfy(range.contains) else { throw Self.invalid }
            return Array(Set(values)).sorted()
        }
        let hours = try numbers("BYHOUR", range: 0...23), minutes = try numbers("BYMINUTE", range: 0...59)
        let weekdayMap = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]
        let days = fields["BYDAY"]?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
        guard days.allSatisfy({ weekdayMap[$0] != nil }), fields["FREQ"] != "WEEKLY" || !days.isEmpty else { throw Self.invalid }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
        var candidates: [Date] = []
        for hour in hours { for minute in minutes {
            for day in days.isEmpty ? [nil] : days.map({ weekdayMap[$0] }) {
                var components = DateComponents(); components.hour = hour; components.minute = minute; components.second = 0; components.weekday = day
                if let next = calendar.nextDate(after: date, matching: components, matchingPolicy: .nextTime, repeatedTimePolicy: .first) { candidates.append(next) }
            }
        } }
        return candidates.min()
    }
    public static var invalid: ClientFailure {
        ClientFailure(L10n.text("Неподдерживаемое расписание или часовой пояс. Используй минуты/часы с INTERVAL либо DAILY/WEEKLY с BYHOUR, BYMINUTE и BYDAY.", "Unsupported schedule or time zone. Use minutes/hours with INTERVAL, or DAILY/WEEKLY with BYHOUR, BYMINUTE and BYDAY."))
    }
    public static func readable(_ rule: String) -> String {
        let normalized = rule.hasPrefix("RRULE:") ? String(rule.dropFirst(6)) : rule
        let fields = normalized.split(separator: ";").reduce(into: [String: String]()) { result, part in
            let pair = part.split(separator: "=", maxSplits: 1)
            if pair.count == 2 { result[String(pair[0])] = String(pair[1]) }
        }
        let intervalText = fields["INTERVAL"] ?? "1"
        switch fields["FREQ"] {
        case "HOURLY" where Set(fields.keys).isSubset(of: ["FREQ", "INTERVAL"]):
            guard let interval = Int(intervalText), interval > 0 else { return rule }
            return interval == 1
                ? L10n.text("Каждый час", "Every hour")
                : L10n.text("Каждые \(interval) ч.", "Every \(interval) hr")
        case "MINUTELY" where Set(fields.keys).isSubset(of: ["FREQ", "INTERVAL"]):
            guard let interval = Int(intervalText), interval > 0 else { return rule }
            return interval == 1
                ? L10n.text("Каждую минуту", "Every minute")
                : L10n.text("Каждые \(interval) мин.", "Every \(interval) min")
        case "DAILY", "WEEKLY":
            guard intervalText == "1",
                  Set(fields.keys).isSubset(of: ["FREQ", "INTERVAL", "BYHOUR", "BYMINUTE", "BYSECOND", "BYDAY"]),
                  fields["BYSECOND"] == nil || fields["BYSECOND"] == "0",
                  let hours = parseNumbers(fields["BYHOUR"], range: 0...23),
                  let minutes = parseNumbers(fields["BYMINUTE"], range: 0...59)
            else { return rule }
            let times = hours.flatMap { h in minutes.map { m in String(format: "%02d:%02d", h, m) } }
            guard !times.isEmpty, times.count <= 4 else { return rule }
            let timeText = times.joined(separator: ", ")
            let orderedDays: [(code: String, ru: String, en: String)] = [
                ("MO", "Пн", "Mon"), ("TU", "Вт", "Tue"), ("WE", "Ср", "Wed"),
                ("TH", "Чт", "Thu"), ("FR", "Пт", "Fri"), ("SA", "Сб", "Sat"), ("SU", "Вс", "Sun")
            ]
            let validCodes = Set(orderedDays.map(\.code))
            let rawDays = fields["BYDAY"]?.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
            guard rawDays.allSatisfy(validCodes.contains),
                  fields["FREQ"] != "WEEKLY" || !rawDays.isEmpty
            else { return rule }
            let daySet = Set(rawDays)
            if daySet.isEmpty || daySet.count == 7 {
                return L10n.text("Ежедневно в \(timeText)", "Daily at \(timeText)")
            }
            if daySet == ["MO", "TU", "WE", "TH", "FR"] {
                return L10n.text("По будням в \(timeText)", "Weekdays at \(timeText)")
            }
            if daySet == ["SA", "SU"] {
                return L10n.text("По выходным в \(timeText)", "Weekends at \(timeText)")
            }
            let dayLabels = orderedDays.filter { daySet.contains($0.code) }.map { L10n.text($0.ru, $0.en) }.joined(separator: ", ")
            return L10n.text("\(dayLabels) в \(timeText)", "\(dayLabels) at \(timeText)")
        default:
            return rule.isEmpty ? L10n.text("Расписание недоступно", "Schedule unavailable") : rule
        }
    }

    private static func parseNumbers(_ raw: String?, range: ClosedRange<Int>) -> [Int]? {
        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        let values = parts.compactMap { Int($0) }
        guard !values.isEmpty, values.count == parts.count, values.allSatisfy(range.contains) else { return nil }
        return Array(Set(values)).sorted()
    }
}

public struct ManagedJob: Identifiable, Codable, Equatable, Sendable {
    public var id = UUID()
    public var name = ""
    public var prompt = ""
    public var engine = JobEngine.codex
    public var projectID: UUID?
    public var model = ""
    public var effort = ""
    public var route = RequestRoute.direct
    public var schedule = JobSchedule()
    public var enabled = false
    public var nextRun: Date?
    public var source: String?
    public var sourceDisabled = false
    /// Missing on legacy jobs: never infer consent from a project access mode.
    public var acceptsExternalPolicy: Bool?
    /// Role for this job's runs; nil uses the project's job default. Never above it (`ScheduleControl` cannot set it).
    public var roleID: String?
    /// Explicit per-task permission, propagated to each fresh browser environment.
    public var browserSessionImport: ChromeSessionImportPolicy?
    /// Legacy decode-only field preserved for downgrade compatibility with older `scheduled-jobs.json` files.
    public var routine: JSONValue?
    /// Command that decides whether a run starts; only the app's job editor sets it.
    public var precondition: JobPrecondition?
    /// When true, run chats stay active while unread and auto-archive after reading when nothing is needed from the user.
    public var keepChatsActive: Bool?
    /// Explicit per-task opt-in to read-only connectors and mail; missing on older jobs and off by default.
    public var allowRemoteConnectors: Bool?
    /// It has no schedule and starts only by hand.
    public var isManual: Bool { schedule.rule.isEmpty && schedule.once == nil }
    public var keepsChatsFromAutoArchive: Bool { keepChatsActive == true }
    public var allowsRemoteConnectors: Bool { allowRemoteConnectors == true }
    public init() {}
    public func validate() throws {
        try validateBrowserSessionImport()
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, projectID != nil else {
            throw ClientFailure(L10n.text("Укажи название, задание и проект.", "Enter a name, instructions and project."))
        }
        _ = try schedule.next(after: Date())
        guard !enabled || source == nil || sourceDisabled else {
            throw ClientFailure(L10n.text("Сначала отключи исходное расписание и подтверди это в редакторе.", "Disable the original schedule first and confirm this in the editor."))
        }
    }
}
public enum JobRunStatus: String, Codable, Sendable {
    case starting, running, waitingForQuota, completed, failed, interrupted, uncertain, blocked, skipped
    public var occupiesSlot: Bool { self == .starting || self == .running }
    public var blocksDuplicate: Bool { occupiesSlot || self == .waitingForQuota }
    public var active: Bool { occupiesSlot }
    public var title: String {
        switch self {
        case .starting: return L10n.text("Запускается", "Starting")
        case .running: return L10n.text("Выполняется", "Running")
        case .waitingForQuota: return L10n.text("Ожидает восстановления лимита", "Waiting for quota reset")
        case .completed: return L10n.text("Завершено", "Completed")
        case .failed: return L10n.text("Ошибка", "Failed")
        case .interrupted: return L10n.text("Остановлено", "Stopped")
        case .uncertain: return L10n.text("Результат не подтверждён", "Outcome unconfirmed")
        case .blocked: return L10n.text("Нужны разрешения", "Permissions needed")
        case .skipped: return L10n.text("Пропущено: нового нет", "Skipped: nothing new")
        }
    }
}
/// Frozen execution binding; a wait never silently adopts edits or another account.
public struct JobQuotaWait: Codable, Equatable, Sendable {
    public var resetAt: Date?
    public var nextCheckAt: Date
    public var checkCount: Int?
    public var coalescedOccurrences: Int?
    public var model: String
    public var accountID: String?
    public var suspendedTurnID: String?
    public var job: ManagedJob
    public var preconditionOutput: String?
    public init(resetAt: Date?, nextCheckAt: Date, model: String, accountID: String?, suspendedTurnID: String?, job: ManagedJob) {
        self.resetAt = resetAt; self.nextCheckAt = nextCheckAt; self.model = model; self.accountID = accountID
        self.suspendedTurnID = suspendedTurnID; self.job = job
    }
}
public struct JobRun: Identifiable, Codable, Equatable, Sendable {
    /// Kept under the legacy JSON key so migration cannot break cross-file links.
    public var conversationID: ConversationID? { threadID.map { ConversationID($0) } }
    public var id = UUID()
    public var jobID: UUID
    public var engine: JobEngine
    public var name: String
    public var started: Date
    public var finished: Date?
    public var status: JobRunStatus = .starting
    public var threadID: String?
    public var turnID: String?
    public var output = ""
    public var routine: JSONValue?
    public var quotaWait: JobQuotaWait?
    public var executionStartedAt: Date?
    public var executionAccountID: String?
    public var executionPermissions: AgentPermissionProfile?
    public var executionModel: String?
}
extension JobRun {
    /// Longest a scheduled run may stay active before the watchdog stops it. The longest observed run took
    /// 113 minutes (2026-10-19), so this only catches hung runs.
    public static let deadline: TimeInterval = 3 * 3600
    public func isOverdue(now: Date) -> Bool { status.active && now.timeIntervalSince(executionStartedAt ?? started) > Self.deadline }
}
public struct JobLedger: Codable, Equatable, Sendable {
    public var version = 1
    public var jobs: [ManagedJob] = []
    public var runs: [JobRun] = []
    /// One-time move of Codex jobs from GPT-6.1 Sol to GPT-6.2 Sol (user decision 2026-11-17); later choices stay.
    public var codexSol62Migrated: Bool?
    public init() {}

    /// Returns true when it changed the ledger. Run history keeps the models it actually used.
    public mutating func migrateCodexSol62() -> Bool {
        guard codexSol62Migrated != true else { return false }
        for index in jobs.indices where jobs[index].engine == .codex && jobs[index].model == CodexModelDefaults.previousSol {
            jobs[index].model = CodexModelDefaults.model
        }
        codexSol62Migrated = true
        return true
    }
}

/// Another process holds the schedules' lock, so this one must not run them.
public struct JobStoreLockBusy: LocalizedError, Sendable {
    public init() {}
    public var errorDescription: String? {
        L10n.text("Расписания уже обслуживает другое окно приложения.", "Another app instance already owns the schedules.")
    }
}

/// Single process owner plus write-before-dispatch ledger. A failed write never authorizes execution.
public actor JobStore {
    /// Completed (terminal) runs kept inline in `scheduled-jobs.json`; older ones archive to `scheduled-jobs-archive.jsonl` (Decision #3).
    public static let defaultMaxRetainedCompletedRuns = 200
    public nonisolated let file: URL
    public nonisolated let archiveFile: URL
    private let maxRetainedCompletedRuns: Int
    private var lock: Int32 = -1
    private var ledger: JobLedger?
    public init(file: URL, maxRetainedCompletedRuns: Int = JobStore.defaultMaxRetainedCompletedRuns) {
        self.file = file
        self.archiveFile = file.deletingLastPathComponent().appendingPathComponent("scheduled-jobs-archive.jsonl")
        self.maxRetainedCompletedRuns = max(0, maxRetainedCompletedRuns)
    }
    deinit { Self.unlock(lock) }
    private static func unlock(_ descriptor: Int32) {
        guard descriptor >= 0 else { return }
        // A child/duplicate may still hold the open file description. close alone
        // does not release flock until every copy closes (including pre-exec children).
        _ = flock(descriptor, LOCK_UN)
        close(descriptor)
    }
    public func load() throws -> JobLedger {
        if let ledger { return ledger }
        Perf.recordMainThreadIO("JobLedger.load")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ClientFailure(L10n.text("Не удалось открыть расписания", "Could not open schedules")) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd); throw JobStoreLockBusy()
        }
        lock = fd
        do {
            let existed = FileManager.default.fileExists(atPath: file.path)
            var value = existed ? try JSONDecoder().decode(JobLedger.self, from: Data(contentsOf: file)) : JobLedger()
            guard value.version == 1 else { throw JobSchedule.invalid }
            var changed = !existed
            if value.migrateCodexSol62() { changed = true }
            for index in value.runs.indices where value.runs[index].status.active {
                value.runs[index].status = .uncertain; value.runs[index].finished = Date()
                changed = true
                // The occurrence was consumed before dispatch. Keep the user's schedule
                // and its next occurrence; recovering this run must not replay it.
            }
            if value.runs.lazy.filter({ !$0.status.blocksDuplicate }).count > maxRetainedCompletedRuns {
                changed = true
            }
            if changed { value = try commit(value) } else { ledger = value }
            return value
        } catch { Self.unlock(lock); lock = -1; throw error }
    }
    @discardableResult
    private func commit(_ value: JobLedger) throws -> JobLedger {
        Perf.recordMainThreadIO("JobLedger.commit")
        var pruned = value
        let (retained, archived) = Self.partitionRuns(value.runs, keepCompleted: maxRetainedCompletedRuns)
        if !archived.isEmpty {
            // Append archived runs before atomically replacing scheduled-jobs.json so a crash never loses history.
            try appendArchivedRuns(archived)
            pruned.runs = retained
        }
        let data = try JSONEncoder().encode(pruned)
        // No data-protection class: scheduled runs read this file while the Mac is locked; 0600 keeps it private.
        try data.write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        ledger = pruned
        return pruned
    }
    /// Keeps all active/waiting runs plus the newest `keepCompleted` completed runs; returns overflow for archiving.
    static func partitionRuns(_ runs: [JobRun], keepCompleted: Int) -> (retained: [JobRun], archived: [JobRun]) {
        let completedIndices = runs.indices.filter { !runs[$0].status.blocksDuplicate }
        guard completedIndices.count > keepCompleted else { return (runs, []) }
        let sortedCompleted = completedIndices.sorted { lhs, rhs in
            if runs[lhs].started != runs[rhs].started { return runs[lhs].started > runs[rhs].started }
            return lhs < rhs
        }
        let archiveSet = Set(sortedCompleted.dropFirst(keepCompleted))
        var retained: [JobRun] = []
        retained.reserveCapacity(runs.count - archiveSet.count)
        var archived: [JobRun] = []
        archived.reserveCapacity(archiveSet.count)
        for index in runs.indices {
            if archiveSet.contains(index) { archived.append(runs[index]) } else { retained.append(runs[index]) }
        }
        return (retained, archived)
    }
    private func appendArchivedRuns(_ runs: [JobRun]) throws {
        guard !runs.isEmpty else { return }
        let encoder = JSONEncoder()
        var payload = Data()
        for run in runs {
            payload.append(try encoder.encode(run))
            payload.append(0x0A)
        }
        try FileManager.default.createDirectory(at: archiveFile.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !FileManager.default.fileExists(atPath: archiveFile.path) {
            guard FileManager.default.createFile(atPath: archiveFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        let handle = try FileHandle(forWritingTo: archiveFile)
        defer { try? handle.close() }
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: payload)
    }
    public func save(_ job: ManagedJob, now: Date = Date(), expected: ManagedJob? = nil) throws -> JobLedger {
        try job.validate()
        var value = try load()
        if let expected {
            guard expected.id == job.id, value.jobs.first(where: { $0.id == job.id }) == expected else { throw ScheduleControl.changed }
        }
        guard !value.runs.contains(where: { $0.jobID == job.id && $0.status.active }) else { throw Self.busy }
        for i in value.runs.indices where value.runs[i].jobID == job.id && value.runs[i].status == .waitingForQuota {
            value.runs[i].status = .interrupted; value.runs[i].finished = now
        }
        var job = job
        job.nextRun = job.enabled ? try job.schedule.next(after: now) : nil
        if job.enabled && job.nextRun == nil { job.enabled = false }
        if let index = value.jobs.firstIndex(where: { $0.id == job.id }) { value.jobs[index] = job } else { value.jobs.append(job) }
        do { return try commit(value) }
        catch {
            if expected != nil { throw ScheduleControlUncertain() }
            throw error
        }
    }
    public func insertImported(_ job: ManagedJob) throws -> JobLedger {
        try job.validate()
        var value = try load()
        guard !job.enabled, !job.sourceDisabled, job.nextRun == nil, let source = job.source,
              !value.jobs.contains(where: { $0.id == job.id || $0.source == source }) else {
            throw ClientFailure(L10n.text("Это расписание уже импортировано или копия не выключена.", "This schedule is already imported or the copy is not disabled."))
        }
        value.jobs.append(job)
        do { try commit(value) } catch { throw ScheduleControlUncertain() }
        return value
    }
    /// Add a task authored through the control channel. A lost acknowledgement is uncertain, never a retry.
    public func insertCreated(_ job: ManagedJob, now: Date = Date()) throws -> JobLedger {
        try job.validate()
        var value = try load()
        guard job.source == nil, !job.sourceDisabled, job.routine == nil, job.roleID == nil,
              !value.jobs.contains(where: { $0.id == job.id }) else { throw ScheduleControl.invalid }
        var job = job
        job.nextRun = job.enabled ? try job.schedule.next(after: now) : nil
        if job.enabled && job.nextRun == nil { job.enabled = false }
        value.jobs.append(job)
        do { try commit(value) } catch { throw ScheduleControlUncertain() }
        return value
    }
    public func remove(_ id: UUID) throws -> JobLedger {
        var value = try load()
        guard !value.runs.contains(where: { $0.jobID == id && $0.status.active }) else { throw Self.busy }
        value.jobs.removeAll { $0.id == id }; value.runs.removeAll { $0.jobID == id }
        return try commit(value)
    }
    public func claim(_ id: UUID, manual: Bool, now: Date = Date(), accountID: String? = nil) throws -> (ManagedJob, JobRun)? {
        var value = try load()
        guard let index = value.jobs.firstIndex(where: { $0.id == id }) else { return nil }
        if !manual, value.jobs[index].enabled, value.jobs[index].nextRun.map({ $0 <= now }) == true,
           value.runs.contains(where: { $0.jobID == id && $0.status == .waitingForQuota }) {
            if let waiting = value.runs.firstIndex(where: { $0.jobID == id && $0.status == .waitingForQuota }) {
                let count = (value.runs[waiting].quotaWait?.coalescedOccurrences ?? 0) + 1
                value.runs[waiting].quotaWait?.coalescedOccurrences = count
            }
            value.jobs[index].nextRun = try value.jobs[index].schedule.next(after: now)
            if value.jobs[index].nextRun == nil { value.jobs[index].enabled = false }
            try commit(value); return nil
        }
        guard value.runs.filter({ $0.status.active }).count < 3,
              !value.runs.contains(where: { $0.jobID == id && $0.status.blocksDuplicate }) else { return nil }
        let job = value.jobs[index]
        guard manual || (job.enabled && job.nextRun.map { $0 <= now } == true) else { return nil }
        try job.validate()
        var run = JobRun(jobID: id, engine: job.engine, name: job.name, started: now)
        run.routine = job.routine; run.executionAccountID = accountID
        value.runs.insert(run, at: 0)
        // No backlog after sleep. Manual runs leave the scheduled occurrence intact.
        if !manual {
            value.jobs[index].nextRun = try job.schedule.next(after: now)
            if value.jobs[index].nextRun == nil { value.jobs[index].enabled = false }
        }
        try commit(value); return (job, run)
    }
    /// Consume the occurrence without taking a concurrency slot. Persistence authorizes only waiting.
    public func deferForQuota(_ id: UUID, manual: Bool, resetAt: Date?, nextCheckAt: Date, model: String,
                              accountID: String?, now: Date = Date()) throws -> (ManagedJob, JobRun)? {
        var value = try load()
        guard let index = value.jobs.firstIndex(where: { $0.id == id }) else { return nil }
        let job = value.jobs[index]
        guard manual || (job.enabled && job.nextRun.map { $0 <= now } == true) else { return nil }
        if value.runs.contains(where: { $0.jobID == id && $0.status.blocksDuplicate }) {
            // Coalesce later occurrences into the outstanding wait; preserve the RRULE itself.
            if !manual, value.runs.contains(where: { $0.jobID == id && $0.status == .waitingForQuota }) {
                if let waiting = value.runs.firstIndex(where: { $0.jobID == id && $0.status == .waitingForQuota }) {
                    let count = (value.runs[waiting].quotaWait?.coalescedOccurrences ?? 0) + 1
                    value.runs[waiting].quotaWait?.coalescedOccurrences = count
                }
                value.jobs[index].nextRun = try job.schedule.next(after: now)
                if value.jobs[index].nextRun == nil { value.jobs[index].enabled = false }
                try commit(value)
            }
            return nil
        }
        try job.validate()
        var run = JobRun(jobID: id, engine: job.engine, name: job.name, started: now)
        run.routine = job.routine; run.executionAccountID = accountID; run.status = .waitingForQuota
        var snapshot = job; snapshot.model = model
        run.quotaWait = JobQuotaWait(resetAt: resetAt, nextCheckAt: nextCheckAt, model: model, accountID: accountID, suspendedTurnID: nil, job: snapshot)
        value.runs.insert(run, at: 0)
        if !manual {
            value.jobs[index].nextRun = try job.schedule.next(after: now)
            if value.jobs[index].nextRun == nil { value.jobs[index].enabled = false }
        }
        try commit(value); return (job, run)
    }
    /// Caller must confirm that the previous turn stopped before suspending it.
    public func suspendForQuota(_ id: UUID, resetAt: Date?, nextCheckAt: Date, model: String, accountID: String?,
                                now: Date = Date(), suspendedTurnID: String? = nil) throws -> JobLedger {
        var value = try load()
        guard let i = value.runs.firstIndex(where: { $0.id == id && $0.status.occupiesSlot }),
              let job = value.jobs.first(where: { $0.id == value.runs[i].jobID }) else { return value }
        let boundModel = value.runs[i].executionModel ?? model
        var snapshot = job; snapshot.model = boundModel
        value.runs[i].quotaWait = JobQuotaWait(resetAt: resetAt, nextCheckAt: nextCheckAt, model: boundModel, accountID: value.runs[i].executionAccountID ?? accountID,
                                              suspendedTurnID: suspendedTurnID ?? value.runs[i].turnID, job: snapshot)
        value.runs[i].status = .waitingForQuota; value.runs[i].finished = nil
        try commit(value); return value
    }
    /// Release the slot before dispatch. Keep any completed precondition output with the frozen job.
    public func deferClaimedForQuota(_ id: UUID, job: ManagedJob, accountID: String?, resetAt: Date?,
                                     nextCheckAt: Date, preconditionOutput: String?, output: String) throws -> JobLedger {
        var value = try load()
        guard let i = value.runs.firstIndex(where: { $0.id == id && $0.status == .starting && $0.threadID == nil }) else { return value }
        let binding = value.runs[i].executionAccountID ?? accountID
        var wait = value.runs[i].quotaWait ?? JobQuotaWait(resetAt: resetAt, nextCheckAt: nextCheckAt, model: job.model,
                                                          accountID: binding, suspendedTurnID: nil, job: job)
        wait.resetAt = resetAt
        wait.nextCheckAt = nextCheckAt
        wait.preconditionOutput = preconditionOutput
        value.runs[i].quotaWait = wait
        value.runs[i].executionAccountID = binding
        value.runs[i].status = .waitingForQuota
        value.runs[i].output = output
        try commit(value); return value
    }
    /// Write the send intent first. A crash or ambiguous dispatch can never reclaim this wait.
    public func claimQuotaResume(_ id: UUID, now: Date = Date(), accountID: String? = nil) throws -> (ManagedJob, JobRun)? {
        var value = try load()
        guard value.runs.filter({ $0.status.occupiesSlot }).count < 3,
              let i = value.runs.firstIndex(where: { $0.id == id && $0.status == .waitingForQuota }),
              let wait = value.runs[i].quotaWait,
              wait.nextCheckAt <= now,
              value.jobs.contains(where: { $0.id == value.runs[i].jobID }) else { return nil }
        // A wait before first dispatch may not yet know its account. Bind the first
        // confirmed admission atomically; an existing binding can never be replaced.
        if let original = wait.accountID, let accountID, original != accountID { return nil }
        // Resume and recurrence admission share one transaction: a due occurrence
        // joins the existing wait even when the scheduler checks recovery first.
        if let jobIndex = value.jobs.firstIndex(where: { $0.id == value.runs[i].jobID }),
           value.jobs[jobIndex].enabled, value.jobs[jobIndex].nextRun.map({ $0 <= now }) == true {
            value.jobs[jobIndex].nextRun = try value.jobs[jobIndex].schedule.next(after: now)
            if value.jobs[jobIndex].nextRun == nil { value.jobs[jobIndex].enabled = false }
            let count = (value.runs[i].quotaWait?.coalescedOccurrences ?? 0) + 1
            value.runs[i].quotaWait?.coalescedOccurrences = count
        }
        let binding = wait.accountID ?? accountID
        value.runs[i].executionAccountID = binding
        value.runs[i].quotaWait?.accountID = binding
        value.runs[i].status = .starting; value.runs[i].executionStartedAt = now
        value.runs[i].turnID = nil
        let run = value.runs[i]
        try commit(value); return (wait.job, run)
    }
    public func updateQuotaWait(_ id: UUID, resetAt: Date?, nextCheckAt: Date, output: String? = nil, countCheck: Bool = true) throws -> JobLedger {
        var value = try load()
        if let i = value.runs.firstIndex(where: { $0.id == id && $0.status == .waitingForQuota }) {
            if countCheck {
                let count = (value.runs[i].quotaWait?.checkCount ?? 0) + 1
                value.runs[i].quotaWait?.checkCount = count
            }
            value.runs[i].quotaWait?.resetAt = resetAt; value.runs[i].quotaWait?.nextCheckAt = nextCheckAt
            if let output { value.runs[i].output = output }
        }
        try commit(value); return value
    }
    public func cancelQuotaWait(_ id: UUID) throws -> JobLedger {
        var value = try load()
        if let i = value.runs.firstIndex(where: { $0.id == id && $0.status == .waitingForQuota }) {
            value.runs[i].status = .interrupted; value.runs[i].finished = Date()
        }
        return try commit(value)
    }
    /// Persist the resolved execution settings before a request can leave the process.
    public func bindExecution(_ id: UUID, model: String, permissions: AgentPermissionProfile,
                              accountID: String? = nil) throws -> JobLedger {
        var value = try load()
        if let i = value.runs.firstIndex(where: { $0.id == id && $0.status.occupiesSlot }) {
            value.runs[i].executionModel = model; value.runs[i].executionPermissions = permissions
            if value.runs[i].executionAccountID == nil { value.runs[i].executionAccountID = accountID }
        }
        try commit(value); return value
    }
    public func attach(_ id: UUID, thread: String? = nil, turn: String? = nil) throws -> JobLedger {
        var value = try load()
        if let i = value.runs.firstIndex(where: { $0.id == id && $0.status.active }) {
            value.runs[i].threadID = thread; value.runs[i].turnID = turn; value.runs[i].status = .running
        }
        try commit(value); return value
    }
    public func finish(_ id: UUID, status: JobRunStatus, output: String = "") throws -> JobLedger {
        var value = try load()
        if let i = value.runs.firstIndex(where: { $0.id == id && $0.status.blocksDuplicate }) {
            value.runs[i].status = status; value.runs[i].output = output; value.runs[i].finished = Date()
            // A run's outcome does not change the user's recurring schedule.
        }
        return try commit(value)
    }
    public func release() { ledger = nil; Self.unlock(lock); lock = -1 }
    public static var busy: ClientFailure { ClientFailure(L10n.text("Дождись завершения задания или останови его.", "Wait for the task to finish or stop it.")) }
}
