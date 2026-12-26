import Foundation
import os
import SQLite3
import AgentContract

/// One recorded capability use or permission decision, with the chat, run and role it happened under.
public struct CapabilityDecision: Codable, Hashable, Sendable {
    public var date: Date
    public var chatID: String?
    public var runID: UUID?
    public var projectID: UUID?
    public var roleID: String
    /// Stable provider identifier, such as `codex` or `claude`.
    public var agent: String
    public var tool: String
    public var capability: AgentCapabilityRecord.Capability
    public var target: String?
    public var decision: AgentCapabilityRecord.Decision
    public var turn: String?
    public var audit: Bool
    public var requestID: String?
    public var source: String?
    public var stage: AgentCapabilityRecord.Stage?
    public var outcome: AgentCapabilityRecord.Outcome?
    public var ruleID: String?
    public var reason: String?
    public init(date: Date = Date(), chatID: String?, runID: UUID?, projectID: UUID?, roleID: String, agent: String,
                record: AgentCapabilityRecord, audit: Bool) {
        self.date = date; self.chatID = chatID; self.runID = runID; self.projectID = projectID; self.roleID = roleID; self.agent = agent
        self.tool = record.tool; self.capability = record.capability; self.target = record.target; self.decision = record.decision
        self.turn = record.turn; self.audit = audit
        self.requestID = record.requestID; self.source = record.source; self.stage = record.stage; self.outcome = record.outcome; self.ruleID = record.ruleID
        self.reason = record.reason
    }
}

/// A daily count kept for a year after the raw rows are gone.
public struct CapabilityDailyCount: Codable, Hashable, Sendable {
    public var day: String
    public var projectID: UUID?
    public var roleID: String
    public var agent: String
    public var capability: AgentCapabilityRecord.Capability
    public var decision: AgentCapabilityRecord.Decision
    public var count: Int
}

/// Phase 0 of the roles plan: every decision is a row, written in batches off the main actor, never blocking a decision.
/// Raw rows live 30 days (hard cap 500,000, oldest first); daily aggregates live one year.
/// One connection stays open in WAL mode (older builds open the same file; WAL is persistent and readable by them) and
/// rows are written at most every `flushDelay` (5 s) or per 200 rows; reads and `flush()` (quit) write the buffer first.
public actor CapabilityLedger {
    public static let rawRetention: TimeInterval = 30 * 86_400
    public static let aggregateRetention: TimeInterval = 366 * 86_400
    public static let rawLimit = 500_000
    static let batchLimit = 200
    private let file: URL
    private var buffer: [CapabilityDecision] = []
    private var flushTask: Task<Void, Never>?
    private let flushDelay: Duration
    /// Closes the handle when released; dropped after a failure so the next write reopens the file.
    private final class Connection: @unchecked Sendable {
        let db: OpaquePointer
        init(_ db: OpaquePointer) { self.db = db }
        deinit { sqlite3_close(db) }
    }
    private var connection: Connection?
    /// Write transactions committed; exposed for tests.
    var commitCount = 0
    /// Write failures are reported once per failure streak, not per row.
    public private(set) var lastError: String?
    public init(file: URL, flushDelay: Duration = .seconds(5)) { self.file = file; self.flushDelay = flushDelay }
    deinit { flushTask?.cancel() }

    public func record(_ decision: CapabilityDecision) {
        buffer.append(decision)
        if buffer.count >= Self.batchLimit { flushTask?.cancel(); flushTask = nil; flushNow(); return }
        guard flushTask == nil else { return }
        let delay = flushDelay
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.flushScheduled()
        }
    }
    private func flushScheduled() { flushTask = nil; flushNow() }
    public func flush() { flushTask?.cancel(); flushTask = nil; flushNow() }
    private func flushNow() {
        guard !buffer.isEmpty else { return }
        let rows = buffer; buffer.removeAll()
        do { try withDatabase { db in try Self.insert(rows, db: db) }; lastError = nil; commitCount += 1 }
        catch { lastError = error.localizedDescription }
    }

    /// Start-up maintenance: drop raw rows past retention or beyond the cap, aggregates past a year,
    /// then compact the file when more than a quarter of its pages are free and truncate the WAL.
    public func sweep(now: Date = Date()) throws {
        flush()
        try withDatabase { db in
            try Self.exec(db, "BEGIN IMMEDIATE")
            do {
                try Self.exec(db, "DELETE FROM decisions WHERE date < \(now.timeIntervalSince1970 - Self.rawRetention)")
                try Self.exec(db, "DELETE FROM decisions WHERE id <= (SELECT id FROM decisions ORDER BY id DESC LIMIT 1 OFFSET \(Self.rawLimit))")
                try Self.exec(db, "DELETE FROM daily WHERE day < '\(Self.day(now.addingTimeInterval(-Self.aggregateRetention)))'")
                try Self.exec(db, "COMMIT")
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
            let free = Self.pragma(db, "freelist_count"), pages = Self.pragma(db, "page_count")
            if pages > 0, Double(free) / Double(pages) > 0.25 {
                try Self.exec(db, "VACUUM")
            }
            sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        }
    }

    private static func pragma(_ db: OpaquePointer, _ name: String) -> Int64 {
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA " + name, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(statement, 0)
    }

    public func recent(days: Int, limit: Int = 2000) throws -> [CapabilityDecision] {
        flush()
        return try withDatabase { db in
            let since = Date().timeIntervalSince1970 - Double(days) * 86_400
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT \(Self.decisionColumns) FROM decisions WHERE date >= ? ORDER BY id DESC LIMIT ?", -1, &statement, nil) == SQLITE_OK else { throw Self.failure }
            sqlite3_bind_double(statement, 1, since); sqlite3_bind_int(statement, 2, Int32(limit))
            return Self.decisions(statement)
        }
    }

    /// Every decision of one chat, newest first; `turn` and `since` narrow them.
    public func decisions(chatID: String, turn: String? = nil, since: Date? = nil) throws -> [CapabilityDecision] {
        flush()
        return try withDatabase { db in
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            let sql = "SELECT \(Self.decisionColumns) FROM decisions WHERE chat = ?1 AND (?2 IS NULL OR turn = ?2) AND date >= ?3 ORDER BY id DESC"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Self.failure }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            sqlite3_bind_text(statement, 1, chatID, -1, transient)
            if let turn { sqlite3_bind_text(statement, 2, turn, -1, transient) } else { sqlite3_bind_null(statement, 2) }
            sqlite3_bind_double(statement, 3, since?.timeIntervalSince1970 ?? 0)
            return Self.decisions(statement)
        }
    }

    private static let decisionColumns = "date, chat, run, project, role, agent, tool, capability, target, decision, turn, audit, request_id, source, stage, outcome, rule_id, reason"
    /// Reads the rows of a query for `decisionColumns`.
    private static func decisions(_ statement: OpaquePointer?) -> [CapabilityDecision] {
        var result: [CapabilityDecision] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let capability = AgentCapabilityRecord.Capability(rawValue: text(statement, 7) ?? ""),
                  let decision = AgentCapabilityRecord.Decision(rawValue: text(statement, 9) ?? "") else { continue }
            let record = AgentCapabilityRecord(tool: text(statement, 6) ?? "", capability: capability, target: text(statement, 8), decision: decision, turn: text(statement, 10),
                requestID: text(statement, 12), source: text(statement, 13), stage: text(statement, 14).flatMap(AgentCapabilityRecord.Stage.init(rawValue:)),
                outcome: text(statement, 15).flatMap(AgentCapabilityRecord.Outcome.init(rawValue:)), ruleID: text(statement, 16),
                reason: text(statement, 17))
            result.append(CapabilityDecision(date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)), chatID: text(statement, 1),
                runID: text(statement, 2).flatMap(UUID.init), projectID: text(statement, 3).flatMap(UUID.init), roleID: text(statement, 4) ?? "",
                agent: text(statement, 5) ?? "", record: record, audit: sqlite3_column_int(statement, 11) == 1))
        }
        return result
    }

    public func daily(days: Int) throws -> [CapabilityDailyCount] {
        flush()
        return try withDatabase { db in
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT day, project, role, agent, capability, decision, count FROM daily WHERE day >= ? ORDER BY day DESC", -1, &statement, nil) == SQLITE_OK else { throw Self.failure }
            let since = Self.day(Date().addingTimeInterval(-Double(days) * 86_400))
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            _ = since.withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) }
            var result: [CapabilityDailyCount] = []
            while sqlite3_step(statement) == SQLITE_ROW {
                guard let capability = AgentCapabilityRecord.Capability(rawValue: Self.text(statement, 4) ?? ""),
                      let decision = AgentCapabilityRecord.Decision(rawValue: Self.text(statement, 5) ?? "") else { continue }
                result.append(.init(day: Self.text(statement, 0) ?? "", projectID: Self.text(statement, 1).flatMap(UUID.init), roleID: Self.text(statement, 2) ?? "",
                                    agent: Self.text(statement, 3) ?? "", capability: capability, decision: decision, count: Int(sqlite3_column_int64(statement, 6))))
            }
            return result
        }
    }

    public func count() throws -> Int {
        flush()
        return try withDatabase { db in
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM decisions", -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else { throw Self.failure }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    /// Actual app-presented interruptions, once per request. Historical rows cannot establish presentation.
    public func interruptions(days: Int) throws -> Int {
        flush()
        return try withDatabase { db in
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            let sql = """
                SELECT COUNT(*) FROM (SELECT agent, chat, request_id FROM decisions
                WHERE date >= ? AND stage = 'presented' AND request_id IS NOT NULL
                GROUP BY agent, chat, request_id)
                """
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Self.failure }
            sqlite3_bind_double(statement, 1, Date().timeIntervalSince1970 - Double(days) * 86_400)
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Self.failure }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    // MARK: - SQLite

    private static var failure: ClientFailure { ClientFailure(L10n.text("Не удалось записать журнал разрешений", "Could not write the permissions ledger")) }
    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }
    private static func text(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }
    private static let dayFormatter = OSAllocatedUnfairLock<DateFormatter>(initialState: {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }())

    static func day(_ date: Date) -> String {
        dayFormatter.withLock { formatter in
            let current = TimeZone.current
            if formatter.timeZone != current { formatter.timeZone = current }
            return formatter.string(from: date)
        }
    }

    func connectionPragmasForTesting() throws -> (synchronous: Int64, tempStore: Int64, journalMode: String) {
        try withDatabase { db in
            let sync = Self.pragma(db, "synchronous")
            let temp = Self.pragma(db, "temp_store")
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            let mode: String
            if sqlite3_prepare_v2(db, "PRAGMA journal_mode", -1, &statement, nil) == SQLITE_OK,
               sqlite3_step(statement) == SQLITE_ROW {
                mode = Self.text(statement, 0)?.lowercased() ?? ""
            } else {
                mode = ""
            }
            return (sync, temp, mode)
        }
    }
    private func withDatabase<T>(_ operation: (OpaquePointer) throws -> T) throws -> T {
        let db = try open()
        do { return try operation(db) } catch { connection = nil; throw error }
    }
    /// The open connection, or a new one: WAL, busy timeout, schema created once per connection.
    private func open() throws -> OpaquePointer {
        if let connection { return connection.db }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open(file.path, &handle) == SQLITE_OK, let handle else { if let handle { sqlite3_close(handle) }; throw Self.failure }
        let opened = Connection(handle), db = handle
        sqlite3_busy_timeout(db, 2000)
        try Self.exec(db, "PRAGMA journal_mode=WAL")
        // macOS SQLite defaults to synchronous=NORMAL in WAL mode; the audit ledger stays on FULL (Decision #2).
        try Self.exec(db, "PRAGMA synchronous=FULL")
        try Self.exec(db, "PRAGMA temp_store=MEMORY")
        Perf.logSQLitePragmas(name: "CapabilityLedger", db: db)
        try Self.exec(db, """
            CREATE TABLE IF NOT EXISTS decisions (id INTEGER PRIMARY KEY AUTOINCREMENT, date REAL NOT NULL, chat TEXT, run TEXT, project TEXT,
                role TEXT NOT NULL, agent TEXT NOT NULL, tool TEXT NOT NULL, capability TEXT NOT NULL, target TEXT, decision TEXT NOT NULL, turn TEXT, audit INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS decisions_date ON decisions(date);
            CREATE INDEX IF NOT EXISTS decisions_chat ON decisions(chat);
            CREATE TABLE IF NOT EXISTS daily (day TEXT NOT NULL, project TEXT NOT NULL, role TEXT NOT NULL, agent TEXT NOT NULL, capability TEXT NOT NULL,
                decision TEXT NOT NULL, count INTEGER NOT NULL, PRIMARY KEY (day, project, role, agent, capability, decision));
            """)
        // Nullable additions preserve old rows and let older builds keep inserting their original columns.
        // Serialize discovery and ALTERs so two ledger instances cannot race the migration.
        try Self.exec(db, "BEGIN IMMEDIATE")
        do {
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "PRAGMA table_info(decisions)", -1, &statement, nil) == SQLITE_OK else { throw Self.failure }
            var columns: Set<String> = []
            while sqlite3_step(statement) == SQLITE_ROW { if let name = Self.text(statement, 1) { columns.insert(name) } }
            for name in ["request_id", "source", "stage", "outcome", "rule_id", "reason"] where !columns.contains(name) {
                try Self.exec(db, "ALTER TABLE decisions ADD COLUMN \(name) TEXT")
            }
            try Self.exec(db, """
                CREATE INDEX IF NOT EXISTS decisions_presented
                ON decisions(date, agent, chat, request_id)
                WHERE stage = 'presented' AND request_id IS NOT NULL
                """)
            try Self.exec(db, "COMMIT")
        } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        connection = opened
        return db
    }
    private static func insert(_ rows: [CapabilityDecision], db: OpaquePointer) throws {
        try exec(db, "BEGIN IMMEDIATE")
        do {
            var insert: OpaquePointer?, upsert: OpaquePointer?
            defer { sqlite3_finalize(insert); sqlite3_finalize(upsert) }
            guard sqlite3_prepare_v2(db, "INSERT INTO decisions (date, chat, run, project, role, agent, tool, capability, target, decision, turn, audit, request_id, source, stage, outcome, rule_id, reason) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)", -1, &insert, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(db, "INSERT INTO daily (day, project, role, agent, capability, decision, count) VALUES (?,?,?,?,?,?,1) ON CONFLICT(day, project, role, agent, capability, decision) DO UPDATE SET count = count + 1", -1, &upsert, nil) == SQLITE_OK else { throw failure }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            func bind(_ statement: OpaquePointer?, _ index: Int32, _ value: String?) {
                if let value { _ = value.withCString { sqlite3_bind_text(statement, index, $0, -1, transient) } } else { sqlite3_bind_null(statement, index) }
            }
            for row in rows {
                sqlite3_reset(insert); sqlite3_clear_bindings(insert)
                sqlite3_bind_double(insert, 1, row.date.timeIntervalSince1970)
                bind(insert, 2, row.chatID); bind(insert, 3, row.runID?.uuidString); bind(insert, 4, row.projectID?.uuidString)
                bind(insert, 5, row.roleID); bind(insert, 6, row.agent); bind(insert, 7, row.tool); bind(insert, 8, row.capability.rawValue)
                bind(insert, 9, row.target); bind(insert, 10, row.decision.rawValue); bind(insert, 11, row.turn)
                sqlite3_bind_int(insert, 12, row.audit ? 1 : 0)
                bind(insert, 13, row.requestID); bind(insert, 14, row.source); bind(insert, 15, row.stage?.rawValue)
                bind(insert, 16, row.outcome?.rawValue); bind(insert, 17, row.ruleID); bind(insert, 18, row.reason)
                guard sqlite3_step(insert) == SQLITE_DONE else { throw failure }
                sqlite3_reset(upsert); sqlite3_clear_bindings(upsert)
                bind(upsert, 1, day(row.date)); bind(upsert, 2, row.projectID?.uuidString ?? ""); bind(upsert, 3, row.roleID)
                bind(upsert, 4, row.agent); bind(upsert, 5, row.capability.rawValue); bind(upsert, 6, row.decision.rawValue)
                guard sqlite3_step(upsert) == SQLITE_DONE else { throw failure }
            }
            try exec(db, "COMMIT")
        } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
    }
}
