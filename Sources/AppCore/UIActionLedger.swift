import Foundation
import SQLite3

/// Surface where a UI interaction occurred.
public enum UIActionSurface: String, Codable, Hashable, Sendable, CaseIterable {
    case mac
    case web
}

/// High-level interaction verb recorded in the local UX action ledger.
public enum UIActionKind: String, Codable, Hashable, Sendable, CaseIterable {
    case screenView = "screen_view"
    case click
    case toggle
    case dismiss
    case submit
    case retry
    case cancel
    case open
    case close
    case shortcut
}

/// Functional area of a UI interaction.
public enum UIActionCategory: String, Codable, Hashable, Sendable, CaseIterable {
    case navigation
    case card
    case plan
    case handoff
    case approval
    case chat
    case autonomy
    case job
    case palette
    case friction
}

/// Explicit UX friction signal attached to an interaction for workflow audits.
public enum UIFrictionSignal: String, Codable, Hashable, Sendable, CaseIterable {
    case manualPlanRetry = "manual_plan_retry"
    case repeatedClick = "repeated_click"
    case cardDismissed = "card_dismissed"
    case handoffDismissed = "handoff_dismissed"
    case turnInterrupted = "turn_interrupted"
    case autoReadyCancelled = "auto_ready_cancelled"
    case proposalDenied = "proposal_denied"
    case quickBackNavigation = "quick_back_navigation"
    case crossReviewDismissed = "cross_review_dismissed"
}

/// Canonical screen and UI element identifiers shared across Mac and Web so multi-step user flows can be reconstructed.
public enum UIElementID {
    // Screens
    public static let screenOverviewProjects = "overview.projects"
    public static let screenOverviewNeedsYou = "overview.needs_you"
    public static let screenOverviewProject = "overview.project"
    public static let screenOverviewPlanArchive = "overview.project.plan_archive"
    public static let screenChat = "chat"
    public static let screenNewChat = "new_chat"
    public static let screenJobs = "jobs"
    public static let screenArchive = "archive"
    public static let screenSearch = "search"
    public static let screenLimits = "limits"
    public static let screenSettings = "settings"

    // Navigation elements
    public static let navScreenView = "nav.screen_view"
    public static let navBack = "nav.back"
    public static let navForward = "nav.forward"
    public static let navOverview = "nav.overview"
    public static let navNewChat = "nav.new_chat"
    public static let navLimits = "nav.limits"
    public static let navSettings = "nav.settings"
    public static let navOverviewTabProjects = "overview.tab.projects"
    public static let navOverviewTabNeedsYou = "overview.tab.needs_you"
    public static let navOverviewProject = "overview.project.open"
    public static let navOverviewPlanArchive = "overview.plan_archive.open"
    public static let navCoordinator = "overview.coordinator.open"
    public static let navChat = "nav.chat.open"
    public static let navJobs = "nav.jobs"
    public static let navArchive = "nav.archive"
    public static let navSidebarToggle = "nav.sidebar.toggle"
    public static let navSidebarProjectToggle = "nav.sidebar.project_toggle"

    // Command palette
    public static let paletteOpen = "palette.open"
    public static let paletteSelect = "palette.select"

    // Overview cards, attention & jobs
    public static let overviewCardAction = "overview.card.action"
    public static let overviewCardUnlock = "overview.card.unlock"
    public static let overviewAttentionResolve = "overview.attention.resolve"
    public static let overviewAutoReadyCancel = "overview.auto_ready.cancel"
    public static let overviewBacklogAction = "overview.backlog.action"
    public static let jobRunNow = "job.run_now"

    // Handoff proposals & plans
    public static let handoffLaunch = "handoff.launch"
    public static let handoffHide = "handoff.hide"
    public static let handoffDismiss = "handoff.dismiss"
    public static let planStepLaunch = "plan.step.launch"
    public static let planStepRetry = "plan.step.retry"
    public static let planStepDismiss = "plan.step.dismiss"
    public static let planAutoAdvanceToggle = "plan.auto_advance.toggle"
    public static let planPause = "plan.pause"
    public static let planCancel = "plan.cancel"
    public static let planQueueCancel = "plan.queue.cancel"

    // Approvals, questions & settings proposals
    public static let settingsProposalAllow = "settings_proposal.allow"
    public static let settingsProposalDeny = "settings_proposal.deny"
    public static let approvalAllow = "approval.allow"
    public static let approvalDeny = "approval.deny"
    public static let questionSubmit = "question.submit"
    public static let questionDismiss = "question.dismiss"

    // Autonomy decisions & backlog runs
    public static let autonomyDecisionsOpen = "autonomy.decisions.open"
    public static let autonomyDecisionApprove = "autonomy.decision.approve"
    public static let autonomyDecisionDefer = "autonomy.decision.defer"
    public static let autonomyDecisionClose = "autonomy.decision.close"
    public static let autonomyRunMerge = "autonomy.run.merge"
    public static let autonomyRunDiscard = "autonomy.run.discard"
    public static let autonomyRunRetryPublish = "autonomy.run.retry_publish"
    public static let autonomyRunFixMerge = "autonomy.run.fix_merge"
    public static let autonomyRunRetry = "autonomy.run.retry"
    public static let autonomyRunLaunchManual = "autonomy.run.launch_manual"
    public static let autonomyRunCoordinator = "autonomy.run.coordinator"
    public static let autonomyRunTakeOver = "autonomy.run.take_over"
    public static let autonomyRunReleaseToUser = "autonomy.run.release_to_user"

    // Chat actions (never log message text or titles)
    public static let chatCreate = "chat.create"
    public static let chatSend = "chat.send"
    public static let chatQueue = "chat.queue"
    public static let chatInterrupt = "chat.interrupt"
    public static let chatContinueStopped = "chat.continue_stopped"
    public static let chatArchive = "chat.archive"
    public static let chatModelSelect = "chat.model.select"
    public static let chatRoleSelect = "chat.role.select"
    public static let chatEffortSelect = "chat.effort.select"
    public static let chatCrossReviewDismiss = "chat.cross_review.dismiss"
}

/// One privacy-safe UI interaction event. Contains only stable identifiers and timing — never message contents, prompts, or secrets.
public struct UIActionEvent: Codable, Hashable, Sendable {
    public static let maxTokenBytes = 64
    public static let maxIdentifierBytes = 128

    public var date: Date
    public var surface: UIActionSurface
    public var sessionID: String
    public var screen: String
    public var elementID: String
    public var action: UIActionKind
    public var category: UIActionCategory
    public var frictionSignal: UIFrictionSignal?
    public var projectID: UUID?
    public var chatID: String?
    public var targetID: String?
    public var outcome: String?
    public var durationMs: Int?

    public init(date: Date = Date(),
                surface: UIActionSurface,
                sessionID: String,
                screen: String,
                elementID: String,
                action: UIActionKind,
                category: UIActionCategory,
                frictionSignal: UIFrictionSignal? = nil,
                projectID: UUID? = nil,
                chatID: String? = nil,
                targetID: String? = nil,
                outcome: String? = nil,
                durationMs: Int? = nil) {
        self.date = date
        self.surface = surface
        self.sessionID = Self.sanitize(sessionID, limit: Self.maxTokenBytes) ?? "unknown"
        self.screen = Self.sanitize(screen, limit: Self.maxTokenBytes) ?? "unknown"
        self.elementID = Self.sanitize(elementID, limit: Self.maxIdentifierBytes) ?? "unknown"
        self.action = action
        self.category = category
        self.frictionSignal = frictionSignal
        self.projectID = projectID
        self.chatID = Self.sanitize(chatID, limit: Self.maxIdentifierBytes)
        self.targetID = Self.sanitize(targetID, limit: Self.maxIdentifierBytes)
        self.outcome = Self.sanitize(outcome, limit: Self.maxTokenBytes)
        self.durationMs = durationMs.map { max(0, min($0, 86_400_000)) }
    }

    /// Strips control characters and caps length so free-form text or secrets cannot enter the ledger.
    static func sanitize(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        let cleaned = value.unicodeScalars
            .filter { $0.value >= 0x20 && $0.value != 0x7F }
            .map(Character.init)
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.count <= limit { return trimmed }
        var end = trimmed.startIndex
        var bytes = 0
        for index in trimmed.indices {
            let charBytes = String(trimmed[index]).utf8.count
            if bytes + charBytes > limit { break }
            bytes += charBytes
            end = trimmed.index(after: index)
        }
        let prefix = String(trimmed[..<end])
        return prefix.isEmpty ? nil : prefix
    }
}

/// Lightweight, strictly local SQLite ledger of Mac and Web UI interactions and UX friction signals.
/// Writes are buffered and flushed off the main actor; rows auto-rotate after 30 days (hard cap 250,000 rows).
public actor UIActionLedger {
    public static let fileName = "ui-actions.sqlite"
    public static let rawRetention: TimeInterval = 30 * 86_400
    public static let rawLimit = 250_000
    public static let autoSweepInterval: TimeInterval = 86_400
    static let batchLimit = 100

    private let file: URL
    private let flushDelay: Duration
    private var buffer: [UIActionEvent] = []
    private var flushTask: Task<Void, Never>?
    private var lastSweepAt: Date?

    private final class Connection: @unchecked Sendable {
        let db: OpaquePointer
        init(_ db: OpaquePointer) { self.db = db }
        deinit { sqlite3_close(db) }
    }
    private var connection: Connection?
    var commitCount = 0
    public private(set) var lastError: String?

    public init(file: URL, flushDelay: Duration = .seconds(5)) {
        self.file = file
        self.flushDelay = flushDelay
    }

    deinit { flushTask?.cancel() }

    public func record(_ event: UIActionEvent) {
        buffer.append(event)
        if buffer.count >= Self.batchLimit {
            flushTask?.cancel(); flushTask = nil
            flushNow()
            return
        }
        guard flushTask == nil else { return }
        let delay = flushDelay
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.flushScheduled()
        }
    }

    public func recordBatch(_ events: [UIActionEvent]) {
        guard !events.isEmpty else { return }
        buffer.append(contentsOf: events)
        if buffer.count >= Self.batchLimit {
            flushTask?.cancel(); flushTask = nil
            flushNow()
            return
        }
        guard flushTask == nil else { return }
        let delay = flushDelay
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.flushScheduled()
        }
    }

    private func flushScheduled() {
        flushTask = nil
        flushNow()
    }

    public func flush() {
        flushTask?.cancel()
        flushTask = nil
        flushNow()
    }

    private func flushNow() {
        guard !buffer.isEmpty else { return }
        let rows = buffer
        buffer.removeAll()
        let now = Date()
        let shouldPrune = lastSweepAt.map { now.timeIntervalSince($0) >= Self.autoSweepInterval } ?? false
        do {
            try withDatabase { db in
                try Self.insert(rows, db: db)
                if shouldPrune {
                    try Self.pruneExpired(db: db, now: now)
                }
            }
            if shouldPrune { lastSweepAt = now }
            lastError = nil
            commitCount += 1
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Startup and periodic maintenance: delete events older than 30 days or beyond `rawLimit`,
    /// vacuum when >25% pages are free, and truncate the WAL.
    public func sweep(now: Date = Date()) throws {
        flush()
        try withDatabase { db in
            try Self.pruneExpired(db: db, now: now)
            let free = Self.pragma(db, "freelist_count")
            let pages = Self.pragma(db, "page_count")
            if pages > 0, Double(free) / Double(pages) > 0.25 {
                try Self.exec(db, "VACUUM")
            }
            sqlite3_exec(db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
        }
        lastSweepAt = now
    }

    public func recent(days: Int, limit: Int = 500) throws -> [UIActionEvent] {
        flush()
        return try withDatabase { db in
            let since = Date().timeIntervalSince1970 - Double(max(0, days)) * 86_400
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            let sql = "SELECT \(Self.eventColumns) FROM events WHERE date >= ? ORDER BY id DESC LIMIT ?"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw Self.failure }
            sqlite3_bind_double(statement, 1, since)
            sqlite3_bind_int(statement, 2, Int32(max(1, limit)))
            return Self.readEvents(statement)
        }
    }

    public func count() throws -> Int {
        flush()
        return try withDatabase { db in
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM events", -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { throw Self.failure }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }

    // MARK: - SQLite

    private static let eventColumns = "date, surface, session_id, screen, element_id, action, category, friction_signal, project, chat, target_id, outcome, duration_ms"

    private static var failure: ClientFailure {
        ClientFailure(L10n.text("Не удалось записать журнал действий интерфейса", "Could not write the UI action ledger"))
    }

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    private static func text(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }

    private static func pragma(_ db: OpaquePointer, _ name: String) -> Int64 {
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA " + name, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW else { return 0 }
        return sqlite3_column_int64(statement, 0)
    }

    private static func readEvents(_ statement: OpaquePointer?) -> [UIActionEvent] {
        var result: [UIActionEvent] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let surface = UIActionSurface(rawValue: text(statement, 1) ?? ""),
                  let action = UIActionKind(rawValue: text(statement, 5) ?? ""),
                  let category = UIActionCategory(rawValue: text(statement, 6) ?? "") else { continue }
            let duration: Int? = sqlite3_column_type(statement, 12) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(statement, 12))
            result.append(UIActionEvent(
                date: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                surface: surface,
                sessionID: text(statement, 2) ?? "unknown",
                screen: text(statement, 3) ?? "unknown",
                elementID: text(statement, 4) ?? "unknown",
                action: action,
                category: category,
                frictionSignal: text(statement, 7).flatMap(UIFrictionSignal.init(rawValue:)),
                projectID: text(statement, 8).flatMap(UUID.init),
                chatID: text(statement, 9),
                targetID: text(statement, 10),
                outcome: text(statement, 11),
                durationMs: duration
            ))
        }
        return result
    }

    private static func pruneExpired(db: OpaquePointer, now: Date) throws {
        try exec(db, "BEGIN IMMEDIATE")
        do {
            try exec(db, "DELETE FROM events WHERE date < \(now.timeIntervalSince1970 - rawRetention)")
            try exec(db, "DELETE FROM events WHERE id <= (SELECT id FROM events ORDER BY id DESC LIMIT 1 OFFSET \(rawLimit))")
            try exec(db, "COMMIT")
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func withDatabase<T>(_ operation: (OpaquePointer) throws -> T) throws -> T {
        let db = try open()
        do { return try operation(db) } catch { connection = nil; throw error }
    }

    private func open() throws -> OpaquePointer {
        if let connection { return connection.db }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open(file.path, &handle) == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw Self.failure
        }
        let opened = Connection(handle)
        let db = handle
        sqlite3_busy_timeout(db, 2000)
        try Self.exec(db, "PRAGMA journal_mode=WAL")
        try Self.exec(db, "PRAGMA synchronous=NORMAL")
        try Self.exec(db, "PRAGMA temp_store=MEMORY")
        try Self.exec(db, """
            CREATE TABLE IF NOT EXISTS events (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                date REAL NOT NULL,
                surface TEXT NOT NULL,
                session_id TEXT NOT NULL,
                screen TEXT NOT NULL,
                element_id TEXT NOT NULL,
                action TEXT NOT NULL,
                category TEXT NOT NULL,
                friction_signal TEXT,
                project TEXT,
                chat TEXT,
                target_id TEXT,
                outcome TEXT,
                duration_ms INTEGER
            );
            CREATE INDEX IF NOT EXISTS events_date ON events(date);
            CREATE INDEX IF NOT EXISTS events_session ON events(session_id, date);
            CREATE INDEX IF NOT EXISTS events_friction ON events(date, friction_signal) WHERE friction_signal IS NOT NULL;
            """)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        connection = opened
        return db
    }

    private static func insert(_ rows: [UIActionEvent], db: OpaquePointer) throws {
        try exec(db, "BEGIN IMMEDIATE")
        do {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let sql = "INSERT INTO events (\(eventColumns)) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)"
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure }
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            func bind(_ index: Int32, _ value: String?) {
                if let value { _ = value.withCString { sqlite3_bind_text(statement, index, $0, -1, transient) } }
                else { sqlite3_bind_null(statement, index) }
            }
            for row in rows {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
                sqlite3_bind_double(statement, 1, row.date.timeIntervalSince1970)
                bind(2, row.surface.rawValue)
                bind(3, row.sessionID)
                bind(4, row.screen)
                bind(5, row.elementID)
                bind(6, row.action.rawValue)
                bind(7, row.category.rawValue)
                bind(8, row.frictionSignal?.rawValue)
                bind(9, row.projectID?.uuidString)
                bind(10, row.chatID)
                bind(11, row.targetID)
                bind(12, row.outcome)
                if let durationMs = row.durationMs { sqlite3_bind_int64(statement, 13, Int64(durationMs)) }
                else { sqlite3_bind_null(statement, 13) }
                guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
            }
            try exec(db, "COMMIT")
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }
}
