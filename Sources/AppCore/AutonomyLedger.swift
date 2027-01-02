import Foundation
import SQLite3
import AgentContract

/// Who handles an episode that both the assistant and an older router can see.
public enum AutonomyEpisodeOwner: String, Codable, Hashable, Sendable { case assistant, legacy }

/// Incidents the app found in its own work, with their state changes. Separate from `metadata.sqlite`: a rollback of the
/// app's state must not undo what is known about the failure that caused it.
public actor AutonomyLedger {
    public static let fileName = "autonomy-ledger.sqlite"
    /// Closed incidents are kept this long; open ones forever.
    public static let retention: TimeInterval = 30 * 86_400
    /// A backlog item that left its file keeps its row this long: it may come back, or turn out to be renamed.
    public static let backlogOrphanRetention: TimeInterval = 7 * 86_400
    /// Decisions of the assistant and the user's feedback to them are kept longer than the runs that made them.
    public static let assistantDecisionsRetention: TimeInterval = 180 * 86_400
    private let file: URL
    /// Closes the handle when released; dropped after a failure so the next call reopens the file.
    private final class Connection: @unchecked Sendable {
        let db: OpaquePointer
        init(_ db: OpaquePointer) { self.db = db }
        deinit { sqlite3_close(db) }
    }
    private var connection: Connection?
    public init(file: URL) { self.file = file }

    /// Counts the signal towards the open incident of the same problem, or opens a new one.
    @discardableResult public func record(_ signal: AutonomySignal, now: Date = Date()) throws -> AutonomyIncident {
        try transaction { db in
            let fingerprint = signal.fingerprint
            if var known = try Self.incidents(db, where: "fingerprint = ? AND project IS ? AND state NOT IN (\(Self.closedStates)) ORDER BY last_seen DESC LIMIT 1",
                                              [.text(fingerprint), .text(signal.projectID?.uuidString)]).first {
                known.occurrences += 1; known.lastSeen = max(known.lastSeen, now)
                known.severity = known.severity.mostSevere(signal.severity)
                known.chatID = signal.chatID ?? known.chatID; known.detail = signal.detail ?? known.detail
                try Self.run(db, "UPDATE incidents SET severity = ?, chat = ?, detail = ?, occurrences = ?, last_seen = ? WHERE id = ?",
                             [.text(known.severity.rawValue), .text(known.chatID), .text(known.detail), .int(known.occurrences),
                              .real(known.lastSeen), .text(known.id.uuidString)])
                return known
            }
            let incident = AutonomyIncident(id: UUID(), fingerprint: fingerprint, kind: signal.kind, severity: signal.severity, state: .detected,
                                            code: signal.code, projectID: signal.projectID, chatID: signal.chatID, detail: signal.detail,
                                            occurrences: 1, firstSeen: now, lastSeen: now)
            try Self.run(db, """
                INSERT INTO incidents (id, fingerprint, kind, severity, state, code, project, chat, detail, occurrences, first_seen, last_seen, updated)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, [.text(incident.id.uuidString), .text(fingerprint), .text(incident.kind.rawValue), .text(incident.severity.rawValue),
                      .text(incident.state.rawValue), .text(incident.code), .text(incident.projectID?.uuidString), .text(incident.chatID),
                      .text(incident.detail), .int(1), .real(now), .real(now), .real(now)])
            try Self.event(db, incident.id, .detected, reason: nil, now: now)
            return incident
        }
    }

    /// Moves an open incident on; a closed or unknown one stays as it is and gives false.
    @discardableResult public func transition(_ id: UUID, to state: AutonomyIncidentState, reason: String? = nil, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, "UPDATE incidents SET state = ?, updated = ? WHERE id = ? AND state NOT IN (\(Self.closedStates))",
                         [.text(state.rawValue), .real(now), .text(id.uuidString)])
            guard sqlite3_changes(db) > 0 else { return false }
            try Self.event(db, id, state, reason: AutonomySignal.sanitized(reason), now: now)
            return true
        }
    }

    /// Takes a waiting incident for its diagnosis; false when it is closed or already on its way.
    public func beginTriage(_ id: UUID, now: Date = Date()) throws -> Bool {
        try transaction { try Self.move($0, id, from: .detected, to: .triaging, reason: nil, now: now) }
    }
    /// Ends the diagnosis of an incident, with its result if there is one. Shadow mode does nothing else, so the incident waits
    /// again. False, and nothing stored, when the diagnosis was cancelled or the incident closed meanwhile.
    @discardableResult public func finishTriage(_ id: UUID, _ diagnosis: AutonomyDiagnosis?, now: Date = Date()) throws -> Bool {
        try transaction { db in
            guard try Self.move(db, id, from: .triaging, to: .detected, reason: diagnosis?.outcome.action.rawValue ?? "diagnosis failed", now: now) else { return false }
            if let diagnosis {
                try Self.run(db, "INSERT OR REPLACE INTO incident_diagnoses (incident, diagnosed, agent, model, outcome) VALUES (?,?,?,?,?)",
                             [.text(id.uuidString), .real(diagnosis.date), .text(diagnosis.agent), .text(diagnosis.model),
                              .text(String(decoding: try JSONEncoder().encode(diagnosis.outcome), as: UTF8.self))])
            }
            return true
        }
    }
    /// Gives back incidents whose diagnosis was cancelled, or ended with the app.
    public func returnTriaging(now: Date = Date()) throws {
        try transaction { db in
            for incident in try Self.incidents(db, where: "state = ?", [.text(AutonomyIncidentState.triaging.rawValue)]) {
                _ = try Self.move(db, incident.id, from: .triaging, to: .detected, reason: "diagnosis interrupted", now: now)
            }
        }
    }
    private static func move(_ db: OpaquePointer, _ id: UUID, from old: AutonomyIncidentState, to new: AutonomyIncidentState, reason: String?, now: Date) throws -> Bool {
        try run(db, "UPDATE incidents SET state = ?, updated = ? WHERE id = ? AND state = ?",
                [.text(new.rawValue), .real(now), .text(id.uuidString), .text(old.rawValue)])
        guard sqlite3_changes(db) > 0 else { return false }
        try event(db, id, new, reason: reason, now: now)
        return true
    }

    /// Every incident that is not closed, latest first.
    public func open(limit: Int = 100) throws -> [AutonomyIncident] {
        try withDatabase { try Self.incidents($0, where: "state NOT IN (\(Self.closedStates)) ORDER BY last_seen DESC LIMIT ?", [.int(limit)]) }
    }
    public func incident(_ id: UUID) throws -> AutonomyIncident? {
        try withDatabase { try Self.incidents($0, where: "id = ?", [.text(id.uuidString)]).first }
    }

    // MARK: - Deployments

    /// Stores a restart before it starts. A boot nonce is used once, so a second record of it fails.
    public func recordDeployment(_ deployment: AutonomyDeployment) throws {
        try transaction { db in
            try Self.run(db, "INSERT INTO deployments (boot_nonce, incident, batch_id, tree_sha, bundle_sha256, state, issued, updated, backlog_item_key, boot_session_id, issued_uptime) VALUES (?,?,?,?,?,?,?,?,?,?,?)",
                         [.text(deployment.bootNonce), .text(deployment.incidentID?.uuidString), .text(deployment.batchID), .text(deployment.treeSHA),
                          .text(deployment.bundleSHA256), .text(deployment.state.rawValue), .real(deployment.issued), .real(deployment.updated),
                          .text(deployment.backlogItemKey), .text(deployment.bootSessionID), .double(deployment.issuedUptime)])
        }
    }
    /// Stores how an issued restart ended; false for an unknown nonce or one that already has a result.
    @discardableResult public func finishDeployment(_ bootNonce: String, _ state: AutonomyDeploymentState, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, "UPDATE deployments SET state = ?, updated = ? WHERE boot_nonce = ? AND state = ?",
                         [.text(state.rawValue), .real(now), .text(bootNonce), .text(AutonomyDeploymentState.restartIssued.rawValue)])
            return sqlite3_changes(db) > 0
        }
    }
    public func deployment(_ bootNonce: String) throws -> AutonomyDeployment? {
        try withDatabase { try Self.deployments($0, where: "boot_nonce = ?", [.text(bootNonce)]).first }
    }
    /// Latest first.
    public func deployments(limit: Int = 20) throws -> [AutonomyDeployment] {
        try withDatabase { try Self.deployments($0, where: "1 ORDER BY issued DESC LIMIT ?", [.int(limit)]) }
    }
    private static func deployments(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [AutonomyDeployment] {
        let statement = try prepare(db, """
            SELECT boot_nonce, incident, batch_id, tree_sha, bundle_sha256, state, issued, updated, backlog_item_key, boot_session_id, issued_uptime FROM deployments WHERE \(condition)
            """, values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String { sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "" }
        func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, index)) }
        var result: [AutonomyDeployment] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw failure }
            result.append(AutonomyDeployment(bootNonce: text(0), incidentID: UUID(uuidString: text(1)), batchID: text(2), treeSHA: text(3), bundleSHA256: text(4),
                                             state: AutonomyDeploymentState(rawValue: text(5)) ?? .unknownFallback, issued: date(6), updated: date(7),
                                             backlogItemKey: sqlite3_column_text(statement, 8).map { String(cString: $0) },
                                             bootSessionID: sqlite3_column_text(statement, 9).map { String(cString: $0) },
                                             issuedUptime: sqlite3_column_type(statement, 10) == SQLITE_NULL ? nil : sqlite3_column_double(statement, 10)))
        }
    }
    /// Incidents that were solved since `date`, the latest first.
    public func resolvedIncidents(projectID: UUID? = nil, since date: Date, limit: Int = 100) throws -> [AutonomyIncident] {
        let project = projectID?.uuidString
        return try withDatabase {
            try Self.incidents($0, where: "state = 'resolved' AND updated >= ? AND (? IS NULL OR project = ?) ORDER BY updated DESC LIMIT ?",
                               [.real(date), .text(project), .text(project), .int(limit)])
        }
    }

    // MARK: - Fixes

    public func saveFixRun(_ run: AutonomyFixRun, now: Date = Date()) throws {
        let text = String(decoding: try JSONEncoder().encode(run), as: UTF8.self)
        try transaction { db in
            try Self.run(db, "INSERT OR REPLACE INTO fix_runs (incident, updated, run) VALUES (?,?,?)", [.text(run.incidentID.uuidString), .real(now), .text(text)])
        }
    }
    /// Latest first. A run that this build cannot read is left out; its incident then waits for the user.
    public func fixRuns(limit: Int = 100) throws -> [AutonomyFixRun] {
        try withDatabase { db in
            let statement = try Self.prepare(db, "SELECT run FROM fix_runs ORDER BY updated DESC LIMIT ?", [.int(limit)])
            defer { sqlite3_finalize(statement) }
            var result: [AutonomyFixRun] = []
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return result }
                guard step == SQLITE_ROW else { throw Self.failure }
                if let text = sqlite3_column_text(statement, 0), let run = try? JSONDecoder().decode(AutonomyFixRun.self, from: Data(String(cString: text).utf8)) {
                    result.append(run)
                }
            }
        }
    }
    /// Takes one attempt of `kind` for a problem; false when all of them are used.
    public func consumeAttempt(_ kind: String, fingerprint: String, limit: Int, now: Date = Date()) throws -> Bool {
        try transaction { db in
            let statement = try Self.prepare(db, "SELECT COUNT(*) FROM fix_attempts WHERE kind = ? AND fingerprint = ?", [.text(kind), .text(fingerprint)])
            let step = sqlite3_step(statement), used = Int(sqlite3_column_int64(statement, 0))
            sqlite3_finalize(statement)
            guard step == SQLITE_ROW else { throw Self.failure }
            guard used < limit else { return false }
            try Self.run(db, "INSERT INTO fix_attempts (kind, fingerprint, date) VALUES (?,?,?)", [.text(kind), .text(fingerprint), .real(now)])
            return true
        }
    }

    // MARK: - Launch attempts

    public static func antiSpinKey(planID: String, stepID: String) -> String { planID.lowercased() + ":" + stepID.lowercased() }
    /// How often the app really tried to launch this step on its own (`AutonomyAntiSpinPolicy`).
    public func launchAttemptCount(planID: String, stepID: String) throws -> Int {
        try withDatabase { try Self.launchAttempts($0, Self.antiSpinKey(planID: planID, stepID: stepID)) }
    }
    /// Counts a launch that starts now. A launch that `AutonomyLaunchGate` refused is not one and must not be counted.
    @discardableResult public func recordRealLaunchAttempt(planID: String, stepID: String, at now: Date = Date()) throws -> Int {
        try countLaunchAttempt(Self.antiSpinKey(planID: planID, stepID: stepID), at: now)
    }
    private func countLaunchAttempt(_ key: String, at now: Date) throws -> Int {
        try transaction { db in
            try Self.run(db, """
                INSERT INTO launch_attempts (key, attempts, last_attempt) VALUES (?,1,?)
                ON CONFLICT(key) DO UPDATE SET attempts = attempts + 1, last_attempt = excluded.last_attempt
                """, [.text(key), .real(now)])
            return try Self.launchAttempts(db, key)
        }
    }
    /// Forgets the attempts of every step of a plan, for example after the user approved it again.
    public func clearLaunchAttempts(planID: String) throws {
        let prefix = Self.antiSpinKey(planID: planID, stepID: "")
        try transaction { try Self.run($0, "DELETE FROM launch_attempts WHERE substr(key, 1, length(?)) = ?", [.text(prefix), .text(prefix)]) }
    }
    private static func launchAttempts(_ db: OpaquePointer, _ key: String) throws -> Int {
        let statement = try prepare(db, "SELECT attempts FROM launch_attempts WHERE key = ?", [.text(key)])
        defer { sqlite3_finalize(statement) }
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return Int(sqlite3_column_int64(statement, 0))
        case SQLITE_DONE: return 0
        default: throw failure
        }
    }

    // MARK: - Quota

    /// The windows of every account that were low when they were last seen.
    public func stickyLows() throws -> [AgentConnectionID: [CoordinatorStickyLow]] {
        try withDatabase { db in
            let statement = try Self.prepare(db, "SELECT connection_id, bucket_id, bucket_name, window, remaining, resets_at FROM quota_sticky_lows ORDER BY connection_id, window_id", [])
            defer { sqlite3_finalize(statement) }
            func text(_ index: Int32) -> String { sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "" }
            var result: [AgentConnectionID: [CoordinatorStickyLow]] = [:]
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return result }
                guard step == SQLITE_ROW else { throw Self.failure }
                guard let connection = Self.connection(text(0)) else { continue }
                result[connection, default: []].append(.init(
                    bucketID: text(1), bucketName: text(2), window: text(3), remainingPercent: Int(sqlite3_column_int64(statement, 4)),
                    resetsAt: sqlite3_column_type(statement, 5) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 5))))
            }
        }
    }
    /// Replaces what is stored for one account.
    public func saveStickyLows(_ lows: [CoordinatorStickyLow], for connection: AgentConnectionID) throws {
        try transaction { db in
            try Self.run(db, "DELETE FROM quota_sticky_lows WHERE connection_id = ?", [.text(Self.key(connection))])
            for low in lows {
                try Self.run(db, "INSERT OR REPLACE INTO quota_sticky_lows (connection_id, window_id, bucket_id, bucket_name, window, remaining, resets_at) VALUES (?,?,?,?,?,?,?)",
                             [.text(Self.key(connection)), .text(low.windowID), .text(low.bucketID), .text(low.bucketName), .text(low.window), .int(low.remainingPercent),
                              low.resetsAt.map(Value.real) ?? .text(nil)])
            }
        }
    }
    /// Launches without the user since the limits of each account became unknown.
    public func unknownQuotaLaunches() throws -> [AgentConnectionID: Int] {
        try withDatabase { db in
            let statement = try Self.prepare(db, "SELECT connection_id, SUM(launches) FROM quota_unknown_launches GROUP BY connection_id", [])
            defer { sqlite3_finalize(statement) }
            var result: [AgentConnectionID: Int] = [:]
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return result }
                guard step == SQLITE_ROW else { throw Self.failure }
                if let text = sqlite3_column_text(statement, 0), let connection = Self.connection(String(cString: text)) { result[connection] = Int(sqlite3_column_int64(statement, 1)) }
            }
        }
    }
    /// Takes one such launch; false when the account has none left. The model is stored because some accounts report the limits
    /// of only a part of their models.
    public func consumeUnknownQuotaLaunch(_ connection: AgentConnectionID, model: String, at now: Date = Date()) throws -> Bool {
        try transaction { db in
            let statement = try Self.prepare(db, "SELECT COALESCE(SUM(launches), 0) FROM quota_unknown_launches WHERE connection_id = ?", [.text(Self.key(connection))])
            let step = sqlite3_step(statement), used = Int(sqlite3_column_int64(statement, 0))
            sqlite3_finalize(statement)
            guard step == SQLITE_ROW else { throw Self.failure }
            guard used < AutonomyUnknownQuotaPolicy.maximumLaunches else { return false }
            try Self.run(db, """
                INSERT INTO quota_unknown_launches (connection_id, model, launches, last_launch) VALUES (?,?,1,?)
                ON CONFLICT(connection_id, model) DO UPDATE SET launches = launches + 1, last_launch = excluded.last_launch
                """, [.text(Self.key(connection)), .text(model), .real(now)])
            return true
        }
    }
    /// The limits of these models are known again.
    public func endUnknownQuota(_ connection: AgentConnectionID, where isKnown: @Sendable (_ model: String) -> Bool = { _ in true }) throws {
        try transaction { db in
            let statement = try Self.prepare(db, "SELECT model FROM quota_unknown_launches WHERE connection_id = ?", [.text(Self.key(connection))])
            var models: [String] = [], step = sqlite3_step(statement)
            while step == SQLITE_ROW { models.append(sqlite3_column_text(statement, 0).map { String(cString: $0) } ?? ""); step = sqlite3_step(statement) }
            sqlite3_finalize(statement)
            guard step == SQLITE_DONE else { throw Self.failure }
            for model in models where isKnown(model) {
                try Self.run(db, "DELETE FROM quota_unknown_launches WHERE connection_id = ? AND model = ?", [.text(Self.key(connection)), .text(model)])
            }
        }
    }
    private static func key(_ connection: AgentConnectionID) -> String { connection.agent.rawValue + ":" + connection.id.uuidString }
    private static func connection(_ key: String) -> AgentConnectionID? {
        guard let colon = key.lastIndex(of: ":"), let id = UUID(uuidString: String(key[key.index(after: colon)...])) else { return nil }
        return .init(agent: AgentID(rawValue: String(key[..<colon])), id: id)
    }

    // MARK: - Overview events

    /// Stores an event. A repeat of its episode renews the known row, also one that was resolved. Returns the stored row.
    @discardableResult public func recordOverviewEvent(_ event: OverviewAutonomyEvent) throws -> OverviewAutonomyEvent {
        try transaction { db in
            try Self.run(db, """
                INSERT INTO overview_autonomy_events (id, episode_key, kind, tone, title, detail, project_id, chat_id, plan_id, needs_attention, resolved_at, occurrences, created_at, updated_at)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(episode_key) DO UPDATE SET kind = excluded.kind, tone = excluded.tone, title = excluded.title, detail = excluded.detail,
                    project_id = excluded.project_id, chat_id = excluded.chat_id, plan_id = excluded.plan_id, needs_attention = excluded.needs_attention,
                    resolved_at = excluded.resolved_at, occurrences = occurrences + 1, updated_at = MAX(updated_at, excluded.updated_at)
                """, [.text(event.id.uuidString), .text(event.episodeKey), .text(event.kind.rawValue), .text(event.tone.rawValue), .text(event.title), .text(event.detail),
                      .text(event.projectID?.uuidString), .text(event.chatID), .text(event.planID), .int(event.needsAttention ? 1 : 0),
                      event.resolvedAt.map(Value.real) ?? .text(nil), .int(event.occurrences), .real(event.createdAt), .real(event.updatedAt)])
            guard let stored = try Self.overviewEvents(db, where: "episode_key = ?", [.text(event.episodeKey)]).first else { throw Self.failure }
            return stored
        }
    }
    /// Adds a paragraph to the detail; the episode does not count as repeated.
    public func appendOverviewEventDetail(episodeKey: String, _ text: String) throws {
        try transaction { db in
            guard let event = try Self.overviewEvents(db, where: "episode_key = ?", [.text(episodeKey)]).first,
                  let detail = AutonomySignal.sanitized([event.detail, text].compactMap(\.self).joined(separator: "\n\n"), limit: OverviewAutonomyEvent.detailLimit) else { return }
            try Self.run(db, "UPDATE overview_autonomy_events SET detail = ? WHERE episode_key = ?", [.text(detail), .text(episodeKey)])
        }
    }
    /// Latest first.
    public func recentOverviewEvents(limit: Int = 30) throws -> [OverviewAutonomyEvent] {
        try withDatabase { try Self.overviewEvents($0, where: "1 ORDER BY updated_at DESC, id LIMIT ?", [.int(limit)]) }
    }
    /// Everything that waits for the user, latest first, however old it is. Operational events only inform.
    public func unresolvedAttentionOverviewEvents() throws -> [OverviewAutonomyEvent] {
        try withDatabase { try Self.overviewEvents($0, where: "needs_attention = 1 AND resolved_at IS NULL AND kind IN (\(Self.attentionKinds)) ORDER BY updated_at DESC, id", []) }
    }
    public func overviewEvent(episodeKey: String) throws -> OverviewAutonomyEvent? {
        try withDatabase { try Self.overviewEvents($0, where: "episode_key = ?", [.text(episodeKey)]).first }
    }
    /// False for an unknown event and one that is already resolved.
    @discardableResult public func resolveOverviewEvent(id: UUID, now: Date = Date()) throws -> Bool { try resolveOverviewEvent("id", id.uuidString, now) }
    @discardableResult public func resolveOverviewEvent(episodeKey: String, now: Date = Date()) throws -> Bool { try resolveOverviewEvent("episode_key", episodeKey, now) }
    private func resolveOverviewEvent(_ column: String, _ value: String, _ now: Date) throws -> Bool {
        try transaction { try Self.resolveOverviewEvent($0, column, value, now) }
    }
    @discardableResult private static func resolveOverviewEvent(_ db: OpaquePointer, _ column: String, _ value: String, _ now: Date) throws -> Bool {
        try run(db, "UPDATE overview_autonomy_events SET resolved_at = ? WHERE \(column) = ? AND resolved_at IS NULL", [.real(now), .text(value)])
        return sqlite3_changes(db) > 0
    }
    /// Deletes the event; false for an unknown one.
    @discardableResult public func dismissOverviewEvent(id: UUID) throws -> Bool { try deleteOverviewEvents("id = ?", [.text(id.uuidString)]) > 0 }
    @discardableResult public func dismissOverviewEvent(episodeKey: String) throws -> Bool { try deleteOverviewEvents("episode_key = ?", [.text(episodeKey)]) > 0 }
    /// Deletes every deliverables event and returns how many there were.
    @discardableResult public func dismissDeliverablesOverviewEvents() throws -> Int { try deleteOverviewEvents("kind = 'deliverables'", []) }
    private func deleteOverviewEvents(_ condition: String, _ values: [Value]) throws -> Int {
        try transaction { db in
            try Self.run(db, "DELETE FROM overview_autonomy_events WHERE \(condition)", values)
            return Int(sqlite3_changes(db))
        }
    }
    /// The chats that Overview links to now: those of the latest events and of everything that waits for the user.
    public func recentOverviewEventChatIDs() throws -> Set<String> {
        Set(try (recentOverviewEvents() + unresolvedAttentionOverviewEvents()).compactMap(\.chatID))
    }
    private static func overviewEvents(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [OverviewAutonomyEvent] {
        let statement = try prepare(db, """
            SELECT id, episode_key, kind, tone, title, detail, project_id, chat_id, plan_id, needs_attention, resolved_at, occurrences, created_at, updated_at
            FROM overview_autonomy_events WHERE \(condition)
            """, values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, index)) }
        func known<Stored: UnknownTolerantEnum>(_ index: Int32) -> Stored { text(index).flatMap(Stored.init(rawValue:)) ?? .unknownFallback }
        var result: [OverviewAutonomyEvent] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw failure }
            guard let id = text(0).flatMap(UUID.init) else { continue }
            result.append(OverviewAutonomyEvent(
                id: id, episodeKey: text(1) ?? "", kind: known(2), tone: known(3), title: text(4) ?? "", detail: text(5), projectID: text(6).flatMap(UUID.init),
                chatID: text(7), planID: text(8), needsAttention: sqlite3_column_int64(statement, 9) != 0,
                resolvedAt: sqlite3_column_type(statement, 10) == SQLITE_NULL ? nil : date(10), occurrences: Int(sqlite3_column_int64(statement, 11)),
                createdAt: date(12), updatedAt: date(13)))
        }
    }

    // MARK: - Backlog

    /// Stores what is known about an item that is in its backlog file.
    public func upsertBacklogWorkItem(_ item: AutonomyBacklogWorkItem) throws {
        try transaction { try Self.upsert($0, item) }
    }
    public func backlogWorkItem(key: String) throws -> AutonomyBacklogWorkItem? {
        try withDatabase { try Self.backlogItems($0, where: "item_key = ?", [.text(key)]).first }
    }
    /// Items that are still in their files, latest first.
    public func backlogWorkItems(projectID: UUID) throws -> [AutonomyBacklogWorkItem] {
        try withDatabase {
            try Self.backlogItems($0, where: "project_id = ? AND orphaned_at IS NULL ORDER BY updated_at DESC, item_key", [.text(projectID.uuidString)])
        }
    }

    /// Compares the rows of one backlog with every open item that it holds now. A new item takes over the row of a vanished one
    /// with the same content in the same section, if both are the only ones. The tag in the file never changes what the user or
    /// the groomer decided, and a decision keeps the content it was made about. New content undoes only what the groomer did.
    public func reconcileBacklogSnapshot(projectID: UUID, source: String, items: [AutonomyBacklogSnapshotEntry], now: Date = Date()) throws {
        struct Content: Hashable {
            let section: String, hash: String
            init(_ section: String?, _ hash: String) { self.section = AutonomyBacklogKey.normalize(section ?? ""); self.hash = hash }
        }
        try transaction { db in
            var rows: [String: AutonomyBacklogWorkItem] = [:]
            for row in try Self.backlogItems(db, where: "project_id = ? AND source = ?", [.text(projectID.uuidString), .text(source)]) { rows[row.itemKey] = row }
            let live = Dictionary(grouping: items, by: \.itemKey)
            var vanished = Dictionary(grouping: rows.values.filter { live[$0.itemKey] == nil }) { Content($0.section, $0.contentHash) }
            let added = Dictionary(grouping: items.filter { rows[$0.itemKey] == nil }) { Content($0.section, $0.contentHash) }
            for (content, entries) in added {
                guard entries.count == 1, let entry = entries.first, live[entry.itemKey]?.count == 1, let old = vanished[content], old.count == 1 else { continue }
                try Self.run(db, "UPDATE backlog_work_items SET item_key = ?, section = ?, title = ?, updated_at = ?, orphaned_at = NULL WHERE item_key = ?",
                             [.text(entry.itemKey), .text(entry.section), .text(entry.title), .real(now), .text(old[0].itemKey)])
                // Its runs and what it completed belong to it under the new key too.
                try Self.run(db, "UPDATE OR IGNORE backlog_executions SET item_key = ? WHERE item_key = ?", [.text(entry.itemKey), .text(old[0].itemKey)])
                try Self.run(db, """
                    INSERT OR IGNORE INTO backlog_completed_tombstones (item_key, content_hash, outcome, completed_at)
                    SELECT ?, content_hash, outcome, completed_at FROM backlog_completed_tombstones WHERE item_key = ?
                    """, [.text(entry.itemKey), .text(old[0].itemKey)])
                rows[entry.itemKey] = old[0]
                vanished[content] = nil
            }
            for row in vanished.values.joined() {
                try Self.run(db, "UPDATE backlog_work_items SET orphaned_at = COALESCE(orphaned_at, ?) WHERE item_key = ?", [.real(now), .text(row.itemKey)])
            }
            for (key, entries) in live {
                try Self.run(db, "UPDATE backlog_work_items SET orphaned_at = NULL WHERE item_key = ?", [.text(key)])
                // Two items with one title share a key, so neither can be told apart.
                guard entries.count == 1, let entry = entries.first else { continue }
                if let row = rows[key], row.statusProvenance.isUserConfirmed {
                    // The hub applied exactly what the user decided. Any other edit still needs the user.
                    if var decision = row.userDecision, let pending = decision.pendingAppliedContentHash, entry.contentHash == pending,
                       entry.fileTag == nil || entry.fileTag == row.backlogStatus {
                        decision.pendingAppliedContentHash = nil
                        try Self.run(db, "UPDATE backlog_work_items SET content_hash = ?, user_decision_json = ?, updated_at = ? WHERE item_key = ?",
                                     [.text(pending), .text(String(decoding: try JSONEncoder().encode(decision), as: UTF8.self)), .real(now), .text(key)])
                        try Self.adopt(db, pending, itemKey: key, from: row.contentHash)
                    }
                    continue
                }
                // An item without a tag has no status to store.
                guard let tag = entry.fileTag else { continue }
                if let row = rows[key] {
                    if row.contentHash != entry.contentHash {
                        try Self.run(db, """
                            UPDATE backlog_work_items SET backlog_status = ?, status_provenance = ?, content_hash = ?, phase = ?, attempt_count = 0,
                                spec_json = NULL, groomed_at = NULL, routed_to_coordinator_at = NULL, updated_at = ? WHERE item_key = ?
                            """, [.text(tag.rawValue), .text(AutonomyBacklogProvenance.fileTag.rawValue), .text(entry.contentHash),
                                  .text(AutonomyBacklogPhase.pending.rawValue), .real(now), .text(key)])
                    } else if row.statusProvenance == .fileTag, row.backlogStatus != tag, row.phase == .pending || tag != .raw {
                        // The file keeps `[raw]` after grooming, so that tag says nothing new. Any other one ends the grooming, also a running one.
                        try Self.run(db, "UPDATE backlog_work_items SET backlog_status = ?, phase = ?, updated_at = ? WHERE item_key = ?",
                                     [.text(tag.rawValue), .text(AutonomyBacklogPhase.pending.rawValue), .real(now), .text(key)])
                    } else if row.statusProvenance == .groomerReadyLight || row.statusProvenance == .assistantReversible, tag != .raw {
                        // A non-raw tag edited into the file (`[deferred]`, `[waiting_external]`, `[needs_decision]`) supersedes what the app decided.
                        try Self.run(db, "UPDATE backlog_work_items SET backlog_status = ?, status_provenance = ?, updated_at = ? WHERE item_key = ?",
                                     [.text(tag.rawValue), .text(AutonomyBacklogProvenance.fileTag.rawValue), .real(now), .text(key)])
                    }
                } else {
                    try Self.upsert(db, AutonomyBacklogWorkItem(itemKey: key, projectID: projectID, source: source, section: entry.section, title: entry.title,
                                                                contentHash: entry.contentHash, backlogStatus: tag, statusProvenance: .fileTag, updatedAt: now))
                }
            }
        }
    }

    /// Failed attempts per content of an item.
    public static let maximumGroomingAttempts = 2

    /// Claims an item for one grooming pass. False: another pass has it, its content changed, or it is not a raw item any more.
    /// `again` claims an item that is already prepared; it keeps its status and spec until a new result replaces them.
    public func beginBacklogGrooming(itemKey: String, expectedContentHash: String, again: Bool = false, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, """
                UPDATE backlog_work_items SET phase = ?, updated_at = ? WHERE item_key = ? AND content_hash = ? AND phase = ? AND attempt_count < ?
                    AND backlog_status \(again ? "!=" : "=") ? AND status_provenance = ? AND orphaned_at IS NULL AND routed_to_coordinator_at IS NULL
                """, [.text(AutonomyBacklogPhase.grooming.rawValue), .real(now), .text(itemKey), .text(expectedContentHash),
                      .text((again ? AutonomyBacklogPhase.groomed : .pending).rawValue), .int(Self.maximumGroomingAttempts),
                      .text(AutonomyBacklogStatus.raw.rawValue), .text(AutonomyBacklogProvenance.fileTag.rawValue)])
            return sqlite3_changes(db) > 0
        }
    }
    /// Stores the result of a pass. False and unchanged when the content changed or the user decided meanwhile.
    public func finishBacklogGrooming(itemKey: String, expectedContentHash: String, evaluation: AutonomyBacklogGroomer.Evaluation, now: Date = Date()) throws -> Bool {
        let spec = String(decoding: try JSONEncoder().encode(evaluation.spec), as: UTF8.self)
        return try finishGrooming(itemKey, expectedContentHash, "backlog_status = ?, status_provenance = ?, phase = ?, spec_json = ?, groomed_at = ?, updated_at = ?",
                                  [.text(evaluation.status.rawValue), .text(evaluation.provenance.rawValue), .text(AutonomyBacklogPhase.groomed.rawValue),
                                   .text(spec), .real(now), .real(now)])
    }
    /// Stores the result of a pass and, when rollout-safe auto-ready `light` applies (`allowAutoReadyLight`, `now >= enabledAt`,
    /// deterministic light eligibility, and daily per-project cap not exhausted), atomically promotes to `.groomerReadyLight`.
    /// Returns the stored provenance, or `nil` if the item changed or was decided meanwhile.
    public func finishBacklogGrooming(itemKey: String, expectedContentHash: String, projectID: UUID, evaluation: AutonomyBacklogGroomer.Evaluation,
                                      allowAutoReadyLight: Bool, enabledAt: Date?, dailyCap: Int = AutonomyBacklogGroomer.autoReadyLightDailyCapPerProject,
                                      now: Date = Date()) throws -> AutonomyBacklogProvenance? {
        let spec = String(decoding: try JSONEncoder().encode(evaluation.spec), as: UTF8.self)
        let dayKey = Self.utcDayKey(now)
        return try transaction { db in
            var provenance = evaluation.provenance
            let wantsAutoReady = allowAutoReadyLight && evaluation.isAutoReadyLightEligible
                && evaluation.status == .ready && evaluation.provenance == .groomerReady
                && enabledAt.map { now >= $0 } == true && dailyCap > 0
            if wantsAutoReady {
                let current = try Self.autoReadyCount(db, projectID: projectID, dayKey: dayKey)
                if current < dailyCap {
                    provenance = .groomerReadyLight
                }
            }
            try Self.run(db, """
                UPDATE backlog_work_items SET backlog_status = ?, status_provenance = ?, phase = ?, spec_json = ?, groomed_at = ?, updated_at = ?,
                    attempt_count = CASE WHEN backlog_status = ? THEN attempt_count ELSE ? END
                WHERE item_key = ? AND content_hash = ? AND phase = ? AND status_provenance = ?
                """, [.text(evaluation.status.rawValue), .text(provenance.rawValue), .text(AutonomyBacklogPhase.groomed.rawValue),
                      .text(spec), .real(now), .real(now), .text(AutonomyBacklogStatus.raw.rawValue), .int(Self.maximumGroomingAttempts),
                      .text(itemKey), .text(expectedContentHash),
                      .text(AutonomyBacklogPhase.grooming.rawValue), .text(AutonomyBacklogProvenance.fileTag.rawValue)])
            guard sqlite3_changes(db) > 0 else { return nil }
            if provenance == .groomerReadyLight {
                try Self.run(db, """
                    INSERT INTO backlog_auto_ready_daily (project_id, day_key, count, updated_at) VALUES (?,?,1,?)
                    ON CONFLICT(project_id, day_key) DO UPDATE SET count = count + 1, updated_at = excluded.updated_at
                    """, [.text(projectID.uuidString), .text(dayKey), .real(now)])
            }
            return provenance
        }
    }
    /// How many items of `projectID` were auto-promoted to `.groomerReadyLight` on `now`'s UTC day.
    public func autoReadyLightDailyCount(projectID: UUID, now: Date = Date()) throws -> Int {
        try withDatabase { try Self.autoReadyCount($0, projectID: projectID, dayKey: Self.utcDayKey(now)) }
    }
    /// Demotes a `.groomerReadyLight` item to `needs_decision` with `.userUI` provenance (`phase = .groomed`) so it moves to Decisions
    /// and is never re-groomed into `.groomerReadyLight` until the user decides or edits it.
    @discardableResult
    public func demoteAutoReadyBacklogItem(itemKey: String, expectedContentHash: String? = nil, now: Date = Date()) throws -> Bool {
        try demoteBacklogItem(itemKey, from: .groomerReadyLight, expectedContentHash: expectedContentHash, now: now)
    }
    /// The same for an `.assistantReversible` item: the assistant cannot promote it again until the user decides or edits it.
    @discardableResult
    public func demoteAssistantReversibleBacklogItem(itemKey: String, expectedContentHash: String? = nil, now: Date = Date()) throws -> Bool {
        try demoteBacklogItem(itemKey, from: .assistantReversible, expectedContentHash: expectedContentHash, now: now)
    }
    private func demoteBacklogItem(_ itemKey: String, from provenance: AutonomyBacklogProvenance, expectedContentHash: String?, now: Date) throws -> Bool {
        try transaction { db in
            // What the user wrote about the item stays, also when its run ends only after that.
            let note = try Self.backlogItems(db, where: "item_key = ?", [.text(itemKey)]).first?.userDecision?.note
            let decision = AutonomyBacklogUserDecision(status: .needsDecision, note: note, decidedAt: now, provenance: .userUI)
            let decisionJSON = String(decoding: try JSONEncoder().encode(decision), as: UTF8.self)
            var sql = """
                UPDATE backlog_work_items SET backlog_status = ?, status_provenance = ?, phase = ?, user_decision_json = ?, updated_at = ?
                WHERE item_key = ? AND status_provenance = ? AND orphaned_at IS NULL
                """
            var values: [Value] = [
                .text(AutonomyBacklogStatus.needsDecision.rawValue), .text(AutonomyBacklogProvenance.userUI.rawValue),
                .text(AutonomyBacklogPhase.groomed.rawValue), .text(decisionJSON), .real(now),
                .text(itemKey), .text(provenance.rawValue)
            ]
            if let expectedContentHash { sql += " AND content_hash = ?"; values.append(.text(expectedContentHash)) }
            try Self.run(db, sql, values)
            return sqlite3_changes(db) > 0
        }
    }
    /// Keeps what the user wrote about an item, redacted; its status stays.
    @discardableResult
    public func noteBacklogItem(itemKey: String, note: String, now: Date = Date()) throws -> Bool {
        try transaction { db in
            guard let item = try Self.backlogItems(db, where: "item_key = ? AND orphaned_at IS NULL", [.text(itemKey)]).first else { return false }
            var decision = item.userDecision ?? .init(status: item.backlogStatus, decidedAt: now, provenance: .userUI)
            decision.note = AutonomySignal.sanitized(note, limit: AssistantDecisionRecord.textLimit)
            try Self.run(db, "UPDATE backlog_work_items SET user_decision_json = ?, updated_at = ? WHERE item_key = ?",
                         [.text(String(decoding: try JSONEncoder().encode(decision), as: UTF8.self)), .real(now), .text(itemKey)])
            return true
        }
    }
    /// Moves a `.groomerReadyLight` item out of auto-ready into manual `.groomerReady` (used when a finished branch is cancelled into manual review).
    @discardableResult
    public func markAutoReadyItemManualReview(itemKey: String, now: Date = Date()) throws -> Bool {
        try markManualReview(itemKey, from: .groomerReadyLight, now: now)
    }
    /// The same for an `.assistantReversible` item.
    @discardableResult
    public func markAssistantReversibleManualReview(itemKey: String, now: Date = Date()) throws -> Bool {
        try markManualReview(itemKey, from: .assistantReversible, now: now)
    }
    private func markManualReview(_ itemKey: String, from provenance: AutonomyBacklogProvenance, now: Date) throws -> Bool {
        try transaction { db in
            try Self.run(db, """
                UPDATE backlog_work_items SET status_provenance = ?, updated_at = ?
                WHERE item_key = ? AND status_provenance = ? AND orphaned_at IS NULL
                """, [.text(AutonomyBacklogProvenance.groomerReady.rawValue), .real(now), .text(itemKey), .text(provenance.rawValue)])
            return sqlite3_changes(db) > 0
        }
    }
    /// Makes an item `ready` on a decision that `AssistantActionGate` allowed. False and unchanged when its content changed, the user
    /// decided about it, it is deferred, waits for someone else, is being groomed or with the coordinator, a run has it, this content
    /// is done, or the spec touches protected files.
    public func promoteBacklogItemByAssistant(itemKey: String, expectedContentHash: String, spec: AutonomyTaskSpec, now: Date = Date()) throws -> Bool {
        try transaction { db in
            guard !spec.touchesProtectedPaths, var item = try Self.itemForAssistant(db, itemKey, expectedContentHash),
                  !item.statusProvenance.authorizesExecution else { return false }
            item.backlogStatus = .ready; item.statusProvenance = .assistantReversible; item.phase = .groomed
            item.spec = spec; item.groomedAt = item.groomedAt ?? now; item.updatedAt = now
            try Self.upsert(db, item)
            return true
        }
    }
    /// Gives an item another status than `ready` on a decision that `AssistantActionGate` allowed. False and unchanged in the cases of
    /// `promoteBacklogItemByAssistant`. A tag in the file still goes first.
    public func setBacklogStatusByAssistant(itemKey: String, expectedContentHash: String, status: AutonomyBacklogStatus, now: Date = Date()) throws -> Bool {
        try transaction { db in
            guard status != .ready, var item = try Self.itemForAssistant(db, itemKey, expectedContentHash), !item.statusProvenance.isUserConfirmed else { return false }
            item.backlogStatus = status; item.statusProvenance = .fileTag; item.phase = status == .raw ? .pending : .groomed; item.updatedAt = now
            try Self.upsert(db, item)
            return true
        }
    }
    /// The item, if nothing but its provenance keeps the assistant from changing it.
    private static func itemForAssistant(_ db: OpaquePointer, _ itemKey: String, _ contentHash: String) throws -> AutonomyBacklogWorkItem? {
        guard let item = try backlogItems(db, where: "item_key = ? AND orphaned_at IS NULL", [.text(itemKey)]).first,
              item.contentHash == contentHash, item.phase != .grooming,
              item.backlogStatus != .deferred, item.backlogStatus != .waitingExternal, item.routedToCoordinatorAt == nil,
              try backlogRuns(db, where: "item_key = ? AND state NOT IN (\(releasedStates))", [.text(itemKey)]).isEmpty,
              try completedOutcome(db, itemKey: itemKey, contentHash: contentHash) == nil else { return nil }
        return item
    }
    /// Stores a spec that was judged again without a model. One that now touches protected files loses the `ready` that only the app gave it.
    /// False and unchanged when the item changed meanwhile.
    public func updateBacklogSpec(itemKey: String, expectedContentHash: String, from old: AutonomyTaskSpec, to spec: AutonomyTaskSpec, now: Date = Date()) throws -> Bool {
        try transaction { db in
            guard var item = try Self.backlogItems(db, where: "item_key = ? AND orphaned_at IS NULL", [.text(itemKey)]).first,
                  item.contentHash == expectedContentHash, item.spec == old else { return false }
            item.spec = spec; item.updatedAt = now
            if spec.touchesProtectedPaths, [.groomerReady, .groomerReadyLight, .assistantReversible].contains(item.statusProvenance) {
                item.backlogStatus = .needsDecision; item.statusProvenance = .fileTag
            }
            try Self.upsert(db, item)
            return true
        }
    }
    /// Gives an item to the coordinator, once per content. False: it changed, was given already, or a run has it.
    public func routeBacklogItemToCoordinator(itemKey: String, expectedContentHash: String, now: Date = Date()) throws -> Bool {
        try transaction { db in
            guard var item = try Self.backlogItems(db, where: "item_key = ? AND orphaned_at IS NULL", [.text(itemKey)]).first,
                  item.covers(expectedContentHash), item.routedToCoordinatorAt == nil,
                  try Self.backlogRuns(db, where: "item_key = ? AND state NOT IN (\(Self.releasedStates))", [.text(itemKey)]).isEmpty else { return false }
            item.routedToCoordinatorAt = now; item.updatedAt = now
            try Self.upsert(db, item)
            return true
        }
    }
    /// The coordinator did not get the item after all.
    public func returnBacklogItemFromCoordinator(itemKey: String, now: Date = Date()) throws {
        try transaction { db in
            try Self.run(db, "UPDATE backlog_work_items SET routed_to_coordinator_at = NULL, updated_at = ? WHERE item_key = ?", [.real(now), .text(itemKey)])
        }
    }
    private static func utcDayKey(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
    private static func autoReadyCount(_ db: OpaquePointer, projectID: UUID, dayKey: String) throws -> Int {
        let statement = try prepare(db, "SELECT count FROM backlog_auto_ready_daily WHERE project_id = ? AND day_key = ?", [.text(projectID.uuidString), .text(dayKey)])
        defer { sqlite3_finalize(statement) }
        switch sqlite3_step(statement) {
        case SQLITE_ROW: return Int(sqlite3_column_int64(statement, 0))
        case SQLITE_DONE: return 0
        default: throw failure
        }
    }
    /// Counts a failed pass; the last one leaves the item `failed` until its content changes. An item that was prepared before keeps that
    /// result and is not prepared again.
    public func failBacklogGrooming(itemKey: String, expectedContentHash: String, now: Date = Date()) throws -> Bool {
        let raw = Value.text(AutonomyBacklogStatus.raw.rawValue), limit = Value.int(Self.maximumGroomingAttempts)
        return try finishGrooming(itemKey, expectedContentHash, """
            phase = CASE WHEN backlog_status != ? THEN ? WHEN attempt_count + 1 >= ? THEN ? ELSE ? END,
            attempt_count = CASE WHEN backlog_status != ? THEN ? ELSE attempt_count + 1 END, updated_at = ?
            """, [raw, .text(AutonomyBacklogPhase.groomed.rawValue), limit, .text(AutonomyBacklogPhase.failed.rawValue),
                  .text(AutonomyBacklogPhase.pending.rawValue), raw, limit, .real(now)])
    }
    /// The user's retry: a failed or prepared item waits for grooming again, with new attempts. False and unchanged when the content changed,
    /// a pass has the item, or the user or the coordinator already took it.
    public func resetBacklogGrooming(itemKey: String, expectedContentHash: String, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, """
                UPDATE backlog_work_items SET phase = ?, attempt_count = 0, backlog_status = ?, spec_json = NULL, groomed_at = NULL, updated_at = ?
                WHERE item_key = ? AND content_hash = ? AND phase IN (?, ?) AND status_provenance = ? AND orphaned_at IS NULL AND routed_to_coordinator_at IS NULL
                """, [.text(AutonomyBacklogPhase.pending.rawValue), .text(AutonomyBacklogStatus.raw.rawValue), .real(now), .text(itemKey), .text(expectedContentHash),
                      .text(AutonomyBacklogPhase.failed.rawValue), .text(AutonomyBacklogPhase.groomed.rawValue), .text(AutonomyBacklogProvenance.fileTag.rawValue)])
            return sqlite3_changes(db) > 0
        }
    }
    private func finishGrooming(_ itemKey: String, _ contentHash: String, _ assignments: String, _ values: [Value]) throws -> Bool {
        try transaction { db in
            try Self.run(db, "UPDATE backlog_work_items SET \(assignments) WHERE item_key = ? AND content_hash = ? AND phase = ? AND status_provenance = ?",
                         values + [.text(itemKey), .text(contentHash), .text(AutonomyBacklogPhase.grooming.rawValue), .text(AutonomyBacklogProvenance.fileTag.rawValue)])
            return sqlite3_changes(db) > 0
        }
    }
    /// Gives back items whose grooming was cancelled, or ended with the app. It counts as no attempt.
    public func returnGrooming(now: Date = Date()) throws {
        try transaction { db in
            try Self.run(db, "UPDATE backlog_work_items SET phase = CASE WHEN backlog_status = ? THEN ? ELSE ? END, updated_at = ? WHERE phase = ?",
                         [.text(AutonomyBacklogStatus.raw.rawValue), .text(AutonomyBacklogPhase.pending.rawValue), .text(AutonomyBacklogPhase.groomed.rawValue),
                          .real(now), .text(AutonomyBacklogPhase.grooming.rawValue)])
        }
    }

    // MARK: - Backlog runs

    public enum BacklogClaim: Equatable, Sendable {
        case claimed
        /// The item has a run that is under way or waits for the user, whatever content it was started for.
        case alreadyActive
        /// This very content was delivered or dismissed before.
        case alreadyCompleted
        /// The user has not confirmed this content as `ready`, the item left its file, or the incident is closed.
        case notConfirmed
        /// The run to replace is gone or not one that the user may replace.
        case notReplaceable
    }

    /// Stores a new run if the item or the open incident may have one. The caller compared an item with its file right before.
    /// `allowAssistantReversible`: the assistant is live on the project of the run.
    public func claimBacklogRun(_ run: AutonomyBacklogRun, allowAutoReadyLight: Bool = true, autoReadyLightEnabledAt: Date? = nil,
                                allowAssistantReversible: Bool = false) throws -> BacklogClaim {
        try transaction {
            try Self.claim($0, run, allowAutoReadyLight: allowAutoReadyLight, autoReadyLightEnabledAt: autoReadyLightEnabledAt, allowAssistantReversible: allowAssistantReversible)
        }
    }
    /// The user's Retry: replaces a run that waits for the user with a new one in the next epoch, which has its own attempts. Nothing
    /// changes unless the new run is claimed.
    public func replaceBacklogRun(_ oldID: UUID, with run: AutonomyBacklogRun, allowAutoReadyLight: Bool = true, autoReadyLightEnabledAt: Date? = nil,
                                  allowAssistantReversible: Bool = false) throws -> BacklogClaim {
        try transaction { db in
            guard var old = try Self.backlogRuns(db, where: "run_id = ?", [.text(oldID.uuidString)]).first, old.itemKey == run.itemKey, old.projectID == run.projectID,
                  old.state.isRetryable else { return .notReplaceable }
            var run = run
            run.epoch = old.epoch + 1
            if let refusal = try Self.refusal(db, run, replacing: oldID, allowAutoReadyLight: allowAutoReadyLight, autoReadyLightEnabledAt: autoReadyLightEnabledAt,
                                              allowAssistantReversible: allowAssistantReversible) { return refusal }
            old.state = .superseded; old.updatedAt = run.createdAt
            try Self.store(db, old)
            return try Self.claim(db, run, allowAutoReadyLight: allowAutoReadyLight, autoReadyLightEnabledAt: autoReadyLightEnabledAt, allowAssistantReversible: allowAssistantReversible)
        }
    }
    /// Stores a run with its new state, together with the mark that its content is done. False and unchanged when the run is over or
    /// no longer in `expected`; the state may stay the same.
    @discardableResult public func updateBacklogRun(_ run: AutonomyBacklogRun, from expected: AutonomyBacklogExecutionState, now: Date = Date()) throws -> Bool {
        try transaction { db in
            guard let stored = try Self.backlogRuns(db, where: "run_id = ?", [.text(run.runID.uuidString)]).first, stored.state == expected, !expected.releasesItem else { return false }
            var run = run
            // The key moves with a renamed item (`reconcileBacklogSnapshot`), and the caller may still have the old one.
            run.itemKey = stored.itemKey; run.contentHash = stored.contentHash; run.updatedAt = now
            try Self.store(db, run)
            // The same problem may come back, and then it is repaired again.
            if run.state.completesContent, !stored.source.isIncident {
                try Self.run(db, """
                    INSERT INTO backlog_completed_tombstones (item_key, content_hash, outcome, completed_at) VALUES (?,?,?,?)
                    ON CONFLICT(item_key, content_hash) DO UPDATE SET outcome = excluded.outcome, completed_at = excluded.completed_at
                    """, [.text(stored.itemKey), .text(stored.contentHash), .text(run.state.rawValue), .real(now)])
            }
            return true
        }
    }
    /// The hub wrote the user's own decision into its file, so the run of the item goes on with that content. False for any other content.
    public func adoptAppliedBacklogContent(itemKey: String, contentHash: String) throws -> Bool {
        try transaction { db in
            guard let item = try Self.backlogItems(db, where: "item_key = ?", [.text(itemKey)]).first, item.statusProvenance.isUserConfirmed,
                  item.userDecision?.pendingAppliedContentHash == contentHash else { return false }
            return try Self.adopt(db, contentHash, itemKey: itemKey, from: item.contentHash)
        }
    }
    @discardableResult private static func adopt(_ db: OpaquePointer, _ contentHash: String, itemKey: String, from old: String) throws -> Bool {
        let active = try backlogRuns(db, where: "item_key = ? AND content_hash = ? AND state NOT IN (\(releasedStates))", [.text(itemKey), .text(old)])
        for var run in active where run.contentHash == old && old != contentHash {
            // Its attempts stay spent.
            try Self.run(db, "UPDATE OR REPLACE launch_attempts SET key = ? WHERE key = ?",
                         [.text(antiSpinKey(itemKey: itemKey, contentHash: contentHash, epoch: run.epoch)), .text(antiSpinKey(itemKey: itemKey, contentHash: old, epoch: run.epoch))])
            run.contentHash = contentHash
            try Self.run(db, "UPDATE backlog_executions SET content_hash = ? WHERE run_id = ?", [.text(contentHash), .text(run.runID.uuidString)])
            try store(db, run)
        }
        return !active.isEmpty
    }
    public func backlogRun(_ runID: UUID) throws -> AutonomyBacklogRun? {
        try withDatabase { try Self.backlogRuns($0, where: "run_id = ?", [.text(runID.uuidString)]).first }
    }
    /// Runs whose change reached the main branch since `date`, the latest first.
    public func completedBacklogRuns(projectID: UUID? = nil, since date: Date, limit: Int = 100) throws -> [AutonomyBacklogRun] {
        try withDatabase {
            try Self.backlogRuns($0, where: "state IN ('published', 'mergedByUser') AND updated_at >= ? AND project_id = COALESCE(?, project_id) ORDER BY updated_at DESC LIMIT ?",
                                 [.real(date), .text(projectID?.uuidString), .int(limit)])
        }
    }
    /// Every run whose item cannot get another one, oldest first.
    public func activeBacklogRuns() throws -> [AutonomyBacklogRun] {
        try withDatabase { try Self.backlogRuns($0, where: "state NOT IN (\(Self.releasedStates))", []) }.sorted { ($0.createdAt, $0.itemKey) < ($1.createdAt, $1.itemKey) }
    }
    /// The checkouts that now belong to the user, although their runs are over.
    public func handedOffClonePaths() throws -> Set<String> {
        try withDatabase { Set(try Self.backlogRuns($0, where: "state = 'handedOffToUser'", []).compactMap(\.clonePath)) }
    }
    /// How this content of an item ended; nil while it may still run.
    public func completedBacklogOutcome(itemKey: String, contentHash: String) throws -> AutonomyBacklogExecutionState? {
        try withDatabase { try Self.completedOutcome($0, itemKey: itemKey, contentHash: contentHash) }
    }

    /// Never the key of a plan step: those hold a colon.
    public static func antiSpinKey(itemKey: String, contentHash: String, epoch: Int) -> String { "backlog/\(itemKey)/\(contentHash)/\(epoch)" }
    /// How often an agent really started on this content since the user's last Retry (`AutonomyAntiSpinPolicy`).
    public func backlogAttemptCount(_ run: AutonomyBacklogRun) throws -> Int {
        try withDatabase { try Self.launchAttempts($0, Self.antiSpinKey(itemKey: run.itemKey, contentHash: run.contentHash, epoch: run.epoch)) }
    }
    @discardableResult public func recordBacklogAttempt(_ run: AutonomyBacklogRun, at now: Date = Date()) throws -> Int {
        try countLaunchAttempt(Self.antiSpinKey(itemKey: run.itemKey, contentHash: run.contentHash, epoch: run.epoch), at: now)
    }

    private static func claim(_ db: OpaquePointer, _ run: AutonomyBacklogRun, allowAutoReadyLight: Bool, autoReadyLightEnabledAt: Date?,
                              allowAssistantReversible: Bool) throws -> BacklogClaim {
        if let refusal = try refusal(db, run, replacing: nil, allowAutoReadyLight: allowAutoReadyLight, autoReadyLightEnabledAt: autoReadyLightEnabledAt,
                                     allowAssistantReversible: allowAssistantReversible) { return refusal }
        try Self.run(db, "INSERT INTO backlog_executions (run_id, item_key, project_id, content_hash, epoch, state, updated_at, run_json) VALUES (?,?,?,?,?,?,?,?)",
                     [.text(run.runID.uuidString), .text(run.itemKey), .text(run.projectID.uuidString), .text(run.contentHash), .int(run.epoch),
                      .text(run.state.rawValue), .real(run.updatedAt), .text(try json(run))])
        return .claimed
    }
    private static func refusal(_ db: OpaquePointer, _ run: AutonomyBacklogRun, replacing oldID: UUID?, allowAutoReadyLight: Bool, autoReadyLightEnabledAt: Date?,
                                allowAssistantReversible: Bool) throws -> BacklogClaim? {
        let active = try backlogRuns(db, where: "item_key = ? AND state NOT IN (\(releasedStates))", [.text(run.itemKey)])
        guard active.allSatisfy({ $0.runID == oldID }) else { return .alreadyActive }
        if let incidentID = run.source.incidentID {
            guard run.itemKey == AutonomyBacklogRun.incidentItemKey(incidentID),
                  let incident = try incidents(db, where: "id = ?", [.text(incidentID.uuidString)]).first, !incident.state.isTerminal else { return .notConfirmed }
            return nil
        }
        guard try completedOutcome(db, itemKey: run.itemKey, contentHash: run.contentHash) == nil else { return .alreadyCompleted }
        let item = try backlogItems(db, where: "item_key = ? AND project_id = ? AND orphaned_at IS NULL", [.text(run.itemKey), .text(run.projectID.uuidString)]).first
        guard let item, item.covers(run.contentHash), item.backlogStatus == .ready, item.routedToCoordinatorAt == nil else { return .notConfirmed }
        if item.statusProvenance.isUserConfirmed || item.statusProvenance == .assistantReversible && allowAssistantReversible { return nil }
        if item.statusProvenance == .groomerReadyLight, allowAutoReadyLight,
           let groomedAt = item.groomedAt, autoReadyLightEnabledAt.map({ groomedAt >= $0 }) ?? true {
            return nil
        }
        return .notConfirmed
    }
    private static func store(_ db: OpaquePointer, _ run: AutonomyBacklogRun) throws {
        try Self.run(db, "UPDATE backlog_executions SET state = ?, updated_at = ?, run_json = ? WHERE run_id = ?",
                     [.text(run.state.rawValue), .real(run.updatedAt), .text(try json(run)), .text(run.runID.uuidString)])
    }
    private static func json(_ run: AutonomyBacklogRun) throws -> String { String(decoding: try JSONEncoder().encode(run), as: UTF8.self) }
    private static func completedOutcome(_ db: OpaquePointer, itemKey: String, contentHash: String) throws -> AutonomyBacklogExecutionState? {
        let statement = try prepare(db, "SELECT outcome FROM backlog_completed_tombstones WHERE item_key = ? AND content_hash = ?", [.text(itemKey), .text(contentHash)])
        defer { sqlite3_finalize(statement) }
        switch sqlite3_step(statement) {
        // An outcome of a newer build is one too.
        case SQLITE_ROW: return sqlite3_column_text(statement, 0).flatMap { .init(rawValue: String(cString: $0)) } ?? .dismissed
        case SQLITE_DONE: return nil
        default: throw failure
        }
    }
    /// The columns decide over the JSON. A run that this build cannot read still blocks its item and waits for the user.
    private static func backlogRuns(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [AutonomyBacklogRun] {
        let statement = try prepare(db, "SELECT run_id, item_key, project_id, content_hash, epoch, state, updated_at, run_json FROM backlog_executions WHERE \(condition)", values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String { sqlite3_column_text(statement, index).map { String(cString: $0) } ?? "" }
        var result: [AutonomyBacklogRun] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw failure }
            guard let id = UUID(uuidString: text(0)), let project = UUID(uuidString: text(2)) else { throw failure }
            let state = AutonomyBacklogExecutionState(rawValue: text(5)) ?? .unknownFallback
            if var run = try? JSONDecoder().decode(AutonomyBacklogRun.self, from: Data(text(7).utf8)), run.runID == id {
                run.itemKey = text(1); run.state = state
                if AutonomyBacklogExecutionState(rawValue: text(5)) == nil { run.quarantineReason = .unknown }
                result.append(run)
            } else {
                var run = AutonomyBacklogRun(runID: id, itemKey: text(1), projectID: project, contentHash: text(3), epoch: Int(sqlite3_column_int64(statement, 4)),
                                             state: state.releasesItem ? state : .quarantined, baseBranch: "", baseSHA: "",
                                             createdAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 6)))
                run.quarantineReason = .unknown
                result.append(run)
            }
        }
    }

    private static func upsert(_ db: OpaquePointer, _ item: AutonomyBacklogWorkItem) throws {
        func json(_ value: (some Encodable)?) throws -> String? { try value.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) } }
        try run(db, """
            INSERT INTO backlog_work_items (item_key, project_id, source, section, title, content_hash, backlog_status, status_provenance, phase,
                attempt_count, spec_json, user_decision_json, groomed_at, updated_at, routed_to_coordinator_at, orphaned_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,NULL)
            ON CONFLICT(item_key) DO UPDATE SET project_id = excluded.project_id, source = excluded.source, section = excluded.section,
                title = excluded.title, content_hash = excluded.content_hash, backlog_status = excluded.backlog_status,
                status_provenance = excluded.status_provenance, phase = excluded.phase, attempt_count = excluded.attempt_count,
                spec_json = excluded.spec_json, user_decision_json = excluded.user_decision_json, groomed_at = excluded.groomed_at,
                updated_at = excluded.updated_at, routed_to_coordinator_at = excluded.routed_to_coordinator_at, orphaned_at = NULL
            """, [.text(item.itemKey), .text(item.projectID.uuidString), .text(item.source), .text(item.section), .text(item.title), .text(item.contentHash),
                  .text(item.backlogStatus.rawValue), .text(item.statusProvenance.rawValue), .text(item.phase.rawValue), .int(item.attemptCount),
                  .text(try json(item.spec)), .text(try json(item.userDecision)), item.groomedAt.map(Value.real) ?? .text(nil), .real(item.updatedAt),
                  item.routedToCoordinatorAt.map(Value.real) ?? .text(nil)])
    }
    private static func backlogItems(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [AutonomyBacklogWorkItem] {
        let statement = try prepare(db, """
            SELECT item_key, project_id, source, section, title, content_hash, backlog_status, status_provenance, phase, attempt_count,
                spec_json, user_decision_json, groomed_at, updated_at, routed_to_coordinator_at FROM backlog_work_items WHERE \(condition)
            """, values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        func date(_ index: Int32) -> Date? {
            sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, index))
        }
        func known<Stored: UnknownTolerantEnum>(_ index: Int32) -> Stored { text(index).flatMap(Stored.init(rawValue:)) ?? .unknownFallback }
        func json<Stored: Decodable>(_ index: Int32) -> Stored? { text(index).flatMap { try? JSONDecoder().decode(Stored.self, from: Data($0.utf8)) } }
        var result: [AutonomyBacklogWorkItem] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw failure }
            guard let key = text(0), let project = text(1).flatMap(UUID.init) else { continue }
            result.append(AutonomyBacklogWorkItem(itemKey: key, projectID: project, source: text(2) ?? "", section: text(3), title: text(4) ?? "",
                                                   contentHash: text(5) ?? "", backlogStatus: known(6), statusProvenance: known(7), phase: known(8),
                                                   attemptCount: Int(sqlite3_column_int64(statement, 9)), spec: json(10), userDecision: json(11),
                                                   groomedAt: date(12), updatedAt: date(13) ?? .distantPast, routedToCoordinatorAt: date(14)))
        }
    }

    // MARK: - Wakeups

    /// Takes a failure for its triage; false when the same failure of the same source was already taken.
    public func claimWakeup(_ claim: CoordinatorWakeupClaim) throws -> Bool {
        try transaction { db in
            try Self.run(db, """
                INSERT INTO wakeup_claims (id, idempotency_key, source_id, failure_fingerprint, project_id, trigger_kind, phase, attempt_count, created_at, updated_at)
                VALUES (?,?,?,?,?,?,?,?,?,?) ON CONFLICT(idempotency_key) DO NOTHING
                """, [.text(claim.id.uuidString), .text(claim.idempotencyKey), .text(claim.sourceID), .text(claim.failureFingerprint), .text(claim.projectID?.uuidString),
                      .text(claim.trigger.rawValue), .text(claim.phase.rawValue), .int(claim.attemptCount), .real(claim.createdAt), .real(claim.updatedAt)])
            return sqlite3_changes(db) > 0
        }
    }
    /// Takes an episode (`AssistantEpisodeKey`) for one owner; false when anyone, also the same owner, already has it.
    public func claimSharedEpisode(_ episodeKey: String, owner: AutonomyEpisodeOwner, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, "INSERT OR IGNORE INTO shared_episode_claims (episode_key, owner, updated_at) VALUES (?,?,?)",
                         [.text(episodeKey), .text(owner.rawValue), .real(now)])
            return sqlite3_changes(db) > 0
        }
    }
    /// Nil for a free episode. An owner that only a newer build knows is an error, so nobody takes the episode for a free one.
    public func sharedEpisodeOwner(_ episodeKey: String) throws -> AutonomyEpisodeOwner? {
        try withDatabase { db in
            let statement = try Self.prepare(db, "SELECT owner FROM shared_episode_claims WHERE episode_key = ?", [.text(episodeKey)])
            defer { sqlite3_finalize(statement) }
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return nil }
            guard step == SQLITE_ROW, let text = sqlite3_column_text(statement, 0), let owner = AutonomyEpisodeOwner(rawValue: String(cString: text)) else { throw Self.failure }
            return owner
        }
    }
    /// Frees an episode; the claim of another owner stays.
    public func releaseSharedEpisode(_ episodeKey: String, owner: AutonomyEpisodeOwner) throws {
        try transaction { try Self.run($0, "DELETE FROM shared_episode_claims WHERE episode_key = ? AND owner = ?", [.text(episodeKey), .text(owner.rawValue)]) }
    }
    /// Moves a claim on; false when it is not in `old` any more. A verdict or chat that is not given stays as stored.
    @discardableResult
    public func moveWakeupClaim(_ id: UUID, from old: CoordinatorWakeupClaim.Phase, to new: CoordinatorWakeupClaim.Phase, verdict: CoordinatorWakeupVerdict? = nil,
                                auditChatID: String? = nil, now: Date = Date()) throws -> Bool {
        let json = try verdict.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        return try transaction { db in
            try Self.run(db, """
                UPDATE wakeup_claims SET phase = ?, verdict_json = COALESCE(?, verdict_json), audit_chat_id = COALESCE(?, audit_chat_id), updated_at = ?
                WHERE id = ? AND phase = ?
                """, [.text(new.rawValue), .text(json), .text(auditChatID), .real(now), .text(id.uuidString), .text(old.rawValue)])
            return sqlite3_changes(db) > 0
        }
    }
    /// The action of an `executing` claim went out. After a restart nothing else proves it.
    @discardableResult public func markWakeupDelivered(_ id: UUID, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, "UPDATE wakeup_claims SET delivered_at = ?, updated_at = ? WHERE id = ? AND phase = 'executing' AND delivered_at IS NULL",
                         [.real(now), .real(now), .text(id.uuidString)])
            return sqlite3_changes(db) > 0
        }
    }
    public func wakeupClaim(key: String) throws -> CoordinatorWakeupClaim? {
        try withDatabase { try Self.wakeupClaims($0, where: "idempotency_key = ?", [.text(key)]).first }
    }
    /// The claims that a stopped run left behind, oldest first, apart from `running`. A claim to triage again is `claimed` afterwards and
    /// has used one more attempt; the others change only when the caller has told the user, so a crash meanwhile repeats just that.
    public func recoverPendingWakeupClaims(excluding running: Set<UUID> = [], now: Date = Date()) throws -> [(claim: CoordinatorWakeupClaim, recovery: CoordinatorWakeupRecovery)] {
        try transaction { db in
            try Self.wakeupClaims(db, where: "phase IN ('claimed', 'triaging', 'executing') ORDER BY created_at, id", []).filter { !running.contains($0.id) }.map { claim in
                if claim.phase == .executing { return (claim, claim.deliveredAt == nil ? .park : .alreadyDelivered) }
                guard claim.attemptCount < CoordinatorWakeupClaim.maximumAttempts else { return (claim, .park) }
                var claim = claim
                claim.phase = .claimed; claim.attemptCount += 1; claim.updatedAt = now
                try Self.run(db, "UPDATE wakeup_claims SET phase = ?, attempt_count = ?, updated_at = ? WHERE id = ?",
                             [.text(claim.phase.rawValue), .int(claim.attemptCount), .real(now), .text(claim.id.uuidString)])
                return (claim, .triageAgain)
            }
        }
    }
    private static func wakeupClaims(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [CoordinatorWakeupClaim] {
        let statement = try prepare(db, """
            SELECT id, source_id, failure_fingerprint, project_id, trigger_kind, phase, attempt_count, verdict_json, audit_chat_id, delivered_at, created_at, updated_at
            FROM wakeup_claims WHERE \(condition)
            """, values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, index)) }
        func known<Stored: UnknownTolerantEnum>(_ index: Int32) -> Stored { text(index).flatMap(Stored.init(rawValue:)) ?? .unknownFallback }
        var result: [CoordinatorWakeupClaim] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, let id = text(0).flatMap(UUID.init(uuidString:)), let source = text(1), let fingerprint = text(2) else { throw failure }
            result.append(CoordinatorWakeupClaim(
                id: id, sourceID: source, failureFingerprint: fingerprint, projectID: text(3).flatMap(UUID.init(uuidString:)), trigger: known(4), phase: known(5),
                attemptCount: Int(sqlite3_column_int64(statement, 6)), verdict: text(7).flatMap { try? JSONDecoder().decode(CoordinatorWakeupVerdict.self, from: Data($0.utf8)) },
                auditChatID: text(8), deliveredAt: sqlite3_column_type(statement, 9) == SQLITE_NULL ? nil : date(9), createdAt: date(10), updatedAt: date(11)))
        }
    }

    // MARK: - Idle takeover triages

    public func takeoverTriage(chatID: String, turnID: String) throws -> CoordinatorTakeoverTriageRecord? {
        try withDatabase { db in
            let statement = try Self.prepare(db, """
                SELECT chat_id, turn_id, status, verdict, decided_at, attempt_count, audit_chat_id
                FROM takeover_triages WHERE chat_id = ? AND turn_id = ?
                """, [.text(chatID), .text(turnID)])
            defer { sqlite3_finalize(statement) }
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
                let status = text(2).flatMap(CoordinatorTakeoverTriageRecord.Status.init(rawValue:)) ?? .unknownFallback
                let verdict = text(3).flatMap { try? JSONDecoder().decode(CoordinatorTakeoverVerdict.self, from: Data($0.utf8)) }
                return CoordinatorTakeoverTriageRecord(
                    chatID: text(0) ?? chatID,
                    turnID: text(1) ?? turnID,
                    status: status,
                    verdict: verdict,
                    decidedAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 4)),
                    attemptCount: max(1, Int(sqlite3_column_int64(statement, 5))),
                    auditChatID: text(6)
                )
            default: throw Self.failure
            }
        }
    }

    public func saveTakeoverTriage(_ record: CoordinatorTakeoverTriageRecord) throws {
        let verdictJSON = try record.verdict.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        try transaction { db in
            try Self.run(db, """
                INSERT INTO takeover_triages (chat_id, turn_id, status, verdict, decided_at, attempt_count, audit_chat_id)
                VALUES (?,?,?,?,?,?,?)
                ON CONFLICT(chat_id, turn_id) DO UPDATE SET
                    status = excluded.status,
                    verdict = COALESCE(excluded.verdict, takeover_triages.verdict),
                    decided_at = excluded.decided_at,
                    attempt_count = excluded.attempt_count,
                    audit_chat_id = COALESCE(excluded.audit_chat_id, takeover_triages.audit_chat_id)
                """, [.text(record.chatID), .text(record.turnID), .text(record.status.rawValue), .text(verdictJSON),
                      .real(record.decidedAt), .int(record.attemptCount), .text(record.auditChatID)])
        }
    }

    // MARK: - Assistant

    /// Adds a run; false when its episode already has an open one.
    @discardableResult public func insertAssistantRun(_ run: AssistantRunRecord) throws -> Bool {
        try transaction { db in
            try Self.run(db, """
                INSERT INTO assistant_runs (id, episode_key, project_id, mode, trigger_kind, state, intent_phase, intent_json, interrupted_attempts,
                    audit_chat_id, created_at, updated_at)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT DO NOTHING
                """, [.text(run.id.uuidString), .text(run.episodeKey), .text(run.projectID.uuidString), .text(run.mode.rawValue), .text(run.trigger),
                      .text(run.state.rawValue), .text(run.intentPhase), .text(run.intentJSON), .int(run.interruptedAttempts), .text(run.auditChatID),
                      .real(run.createdAt), .real(run.updatedAt)])
            return sqlite3_changes(db) > 0
        }
    }
    /// Stores the changed fields of a run; false when it is not in `expected` any more. A state of a newer build never matches.
    @discardableResult public func updateAssistantRun(_ run: AssistantRunRecord, from expected: AssistantRunState, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, """
                UPDATE assistant_runs SET state = ?, intent_phase = ?, intent_json = ?, interrupted_attempts = ?, audit_chat_id = ?, updated_at = ?
                WHERE id = ? AND state = ?
                """, [.text(run.state.rawValue), .text(run.intentPhase), .text(run.intentJSON), .int(run.interruptedAttempts), .text(run.auditChatID),
                      .real(now), .text(run.id.uuidString), .text(expected.rawValue)])
            return sqlite3_changes(db) > 0
        }
    }
    public func assistantRun(_ id: UUID) throws -> AssistantRunRecord? {
        try withDatabase { try Self.assistantRuns($0, where: "id = ?", [.text(id.uuidString)]).first }
    }
    /// Oldest first, also those in a state of a newer build.
    public func openAssistantRuns() throws -> [AssistantRunRecord] {
        try withDatabase { try Self.assistantRuns($0, where: "state NOT IN (\(Self.closedAssistantStates)) ORDER BY created_at", []) }
    }
    /// Oldest first.
    public func assistantRuns(states: Set<AssistantRunState>) throws -> [AssistantRunRecord] {
        try withDatabase {
            try Self.assistantRuns($0, where: "state IN (\(Self.marks(states.count))) ORDER BY created_at", states.map { .text($0.rawValue) })
        }
    }
    /// Runs created since `date`, whatever became of them.
    public func assistantRunCount(since date: Date, mode: AssistantMode) throws -> Int {
        try withDatabase { try Self.count($0, "assistant_runs WHERE created_at >= ? AND mode = ?", [.real(date), .text(mode.rawValue)]) }
    }
    /// Decisions for one of `actions` since `date`, also the dismissed ones.
    public func assistantDecisionCount(since date: Date, mode: AssistantMode, actions: Set<AssistantActionKind>) throws -> Int {
        try withDatabase {
            try Self.count($0, "assistant_decisions WHERE created_at >= ? AND mode = ? AND action IN (\(Self.marks(actions.count)))",
                           [.real(date), .text(mode.rawValue)] + actions.map { .text($0.rawValue) })
        }
    }
    /// Investigations that a model started since `date`. A run that changed later counts again, so the number is never too low.
    public func assistantInvestigationCount(since date: Date, mode: AssistantMode) throws -> Int {
        let waiting: [AssistantRunState] = [.queued, .budgetWait, .quotaWait, .clearedByKillSwitch]
        return try withDatabase {
            try Self.count($0, "assistant_runs WHERE updated_at >= ? AND mode = ? AND state NOT IN (\(Self.marks(waiting.count)))",
                           [.real(date), .text(mode.rawValue)] + waiting.map { .text($0.rawValue) })
        }
    }
    /// Repairs since `date`, either the urgent ones or all others. One whose run is gone counts as not urgent.
    public func assistantFixCount(since date: Date, mode: AssistantMode, urgent: Bool) throws -> Int {
        let triggers = AssistantTriggerKind.allCases.filter(\.isUrgentP0P1)
        return try withDatabase {
            try Self.count($0, """
                assistant_decisions AS d LEFT JOIN assistant_runs AS r ON r.id = d.run_id
                WHERE d.created_at >= ? AND d.mode = ? AND d.action = ? AND COALESCE(r.trigger_kind, '') \(urgent ? "IN" : "NOT IN") (\(Self.marks(triggers.count)))
                """, [.real(date), .text(mode.rawValue), .text(AssistantActionKind.dispatchBoundedFix.rawValue)] + triggers.map { .text($0.rawValue) })
        }
    }
    private static func marks(_ count: Int) -> String { Array(repeating: "?", count: count).joined(separator: ",") }
    private static func count(_ db: OpaquePointer, _ source: String, _ values: [Value]) throws -> Int {
        let statement = try prepare(db, "SELECT COUNT(*) FROM \(source)", values)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw failure }
        return Int(sqlite3_column_int64(statement, 0))
    }
    private static func assistantRuns(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [AssistantRunRecord] {
        let statement = try prepare(db, """
            SELECT id, episode_key, project_id, mode, trigger_kind, state, intent_phase, intent_json, interrupted_attempts, audit_chat_id, created_at, updated_at
            FROM assistant_runs WHERE \(condition)
            """, values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, index)) }
        func known<Stored: UnknownTolerantEnum>(_ index: Int32) -> Stored { text(index).flatMap(Stored.init(rawValue:)) ?? .unknownFallback }
        var result: [AssistantRunRecord] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, let id = text(0).flatMap(UUID.init(uuidString:)), let episode = text(1),
                  let project = text(2).flatMap(UUID.init(uuidString:)) else { throw failure }
            result.append(AssistantRunRecord(
                id: id, episodeKey: episode, projectID: project, mode: known(3), trigger: text(4) ?? "", state: known(5), intentPhase: text(6), intentJSON: text(7),
                interruptedAttempts: Int(sqlite3_column_int64(statement, 8)), auditChatID: text(9), createdAt: date(10), updatedAt: date(11)))
        }
    }

    /// Adds a decision; one that is already stored stays as it is.
    public func insertAssistantDecision(_ decision: AssistantDecisionRecord) throws {
        try transaction { db in
            try Self.run(db, """
                INSERT INTO assistant_decisions (id, run_id, episode_key, project_id, mode, action, title, rationale, item_key, chat_id, user_feedback,
                    override_reason, feedback_at, outcome_status, redo_state, dismissed_at, created_at, updated_at, redo_idempotency_key, redo_run_id,
                    redo_started_at, redo_target_sha)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(id) DO NOTHING
                """, [.text(decision.id.uuidString), .text(decision.runID?.uuidString), .text(decision.episodeKey), .text(decision.projectID.uuidString),
                      .text(decision.mode.rawValue), .text(decision.action), .text(decision.title), .text(decision.rationale), .text(decision.itemKey),
                      .text(decision.chatID), .text(decision.userFeedback), .text(decision.overrideReason), .double(decision.feedbackAt?.timeIntervalSince1970),
                      .text(decision.outcomeStatus), .text(decision.redoState), .double(decision.dismissedAt?.timeIntervalSince1970),
                      .real(decision.createdAt), .real(decision.updatedAt), .text(decision.redoIdempotencyKey), .text(decision.redoRunID?.uuidString),
                      .double(decision.redoStartedAt?.timeIntervalSince1970), .text(decision.redoTargetSHA)])
        }
    }
    /// The latest rollback or opened breaker since `date`, for `AssistantRampPolicy`.
    public func lastAssistantRampDisqualifierDate(since date: Date) throws -> Date? {
        try withDatabase { db in
            // `updated_at` of the event: every trip of the breaker renews one row, which keeps the `created_at` of the first.
            let statement = try Self.prepare(db, """
                SELECT MAX(date) FROM (SELECT updated AS date FROM deployments WHERE state = ? AND updated >= ?
                    UNION ALL SELECT updated_at FROM overview_autonomy_events WHERE kind = ? AND updated_at >= ?)
                """, [.text(AutonomyDeploymentState.rolledBack.rawValue), .real(date), .text(OverviewAutonomyEvent.Kind.breakerOpened.rawValue), .real(date)])
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw Self.failure }
            return sqlite3_column_type(statement, 0) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
        }
    }
    /// Stores the user's answer to a decision, redacted.
    @discardableResult public func recordAssistantFeedback(_ id: UUID, feedback: String, overrideReason: String? = nil, now: Date = Date()) throws -> Bool {
        let limit = AssistantDecisionRecord.textLimit
        return try updateAssistantDecision(id, "user_feedback = ?, override_reason = ?, feedback_at = ?",
                                           [.text(AutonomySignal.sanitized(feedback, limit: limit)), .text(AutonomySignal.sanitized(overrideReason, limit: limit)), .real(now)], now: now)
    }
    @discardableResult public func setAssistantDecisionOutcome(_ id: UUID, _ status: String, now: Date = Date()) throws -> Bool {
        try updateAssistantDecision(id, "outcome_status = ?", [.text(status)], now: now)
    }
    /// Moves the redo of a decision on; false when it is not in `old` any more, so a repeated request starts nothing twice.
    @discardableResult public func moveAssistantRedo(_ id: UUID, from old: String?, to new: String, now: Date = Date()) throws -> Bool {
        try updateAssistantDecision(id, "redo_state = ?", [.text(new)], where: "redo_state IS ?", [.text(old)], now: now)
    }
    /// Starts the redo of a decision, once: false when it already has one.
    public func beginAssistantRedo(_ id: UUID, idempotencyKey: String, to newState: String, targetSHA: String?, runID: UUID?, now: Date) throws -> Bool {
        try updateAssistantDecision(id, "redo_state = ?, redo_idempotency_key = ?, redo_target_sha = ?, redo_run_id = ?, redo_started_at = ?",
                                    [.text(newState), .text(idempotencyKey), .text(targetSHA), .text(runID?.uuidString), .real(now)], where: "redo_state IS NULL", now: now)
    }
    /// Moves a redo on; false when it is not in `oldState` any more.
    public func advanceAssistantRedo(_ id: UUID, from oldState: String, to newState: String, runID: UUID? = nil, now: Date) throws -> Bool {
        try updateAssistantDecision(id, "redo_state = ?, redo_run_id = COALESCE(?, redo_run_id)", [.text(newState), .text(runID?.uuidString)],
                                    where: "redo_state = ?", [.text(oldState)], now: now)
    }
    /// Redos that are under way, the oldest first.
    public func activeAssistantRedoDecisions() throws -> [AssistantDecisionRecord] {
        try withDatabase { try Self.assistantDecisions($0, where: "redo_state IN ('redo_queued', 'redo_running') ORDER BY created_at", []) }
    }
    /// Hides the decisions that the user has seen, made not after `date`; nil means every project or mode.
    @discardableResult public func dismissAssistantDecisions(projectID: UUID?, mode: AssistantMode?, before date: Date, now: Date) throws -> Int {
        try transaction { db in
            try Self.run(db, """
                UPDATE assistant_decisions SET dismissed_at = ?, updated_at = ?
                WHERE dismissed_at IS NULL AND project_id = COALESCE(?, project_id) AND mode = COALESCE(?, mode) AND created_at <= ?
                """, [.real(now), .real(now), .text(projectID?.uuidString), .text(mode?.rawValue), .real(date)])
            return Int(sqlite3_changes(db))
        }
    }
    /// How many decisions of the shadow period the user has judged.
    public func assistantShadowFeedbackCounts(projectID: UUID? = nil) throws -> (evaluated: Int, total: Int) {
        let shadow = "assistant_decisions WHERE mode = 'shadow' AND project_id = COALESCE(?, project_id)", project = Value.text(projectID?.uuidString)
        return try withDatabase { (try Self.count($0, shadow + " AND user_feedback IS NOT NULL", [project]), try Self.count($0, shadow, [project])) }
    }
    @discardableResult public func dismissAssistantDecision(_ id: UUID, now: Date = Date()) throws -> Bool {
        try updateAssistantDecision(id, "dismissed_at = ?", [.real(now)], where: "dismissed_at IS NULL", now: now)
    }
    private func updateAssistantDecision(_ id: UUID, _ assignments: String, _ values: [Value], where condition: String = "1", _ conditionValues: [Value] = [],
                                         now: Date) throws -> Bool {
        try transaction { db in
            try Self.run(db, "UPDATE assistant_decisions SET \(assignments), updated_at = ? WHERE id = ? AND \(condition)",
                         values + [.real(now), .text(id.uuidString)] + conditionValues)
            return sqlite3_changes(db) > 0
        }
    }
    public func assistantDecision(_ id: UUID) throws -> AssistantDecisionRecord? {
        try withDatabase { try Self.assistantDecisions($0, where: "id = ?", [.text(id.uuidString)]).first }
    }
    /// Newest first, also the dismissed ones; `projectID` nil means every project.
    public func assistantDecisions(projectID: UUID? = nil, limit: Int = 100) throws -> [AssistantDecisionRecord] {
        try withDatabase {
            try Self.assistantDecisions($0, where: "project_id = COALESCE(?, project_id) ORDER BY created_at DESC LIMIT ?", [.text(projectID?.uuidString), .int(limit)])
        }
    }
    private static func assistantDecisions(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [AssistantDecisionRecord] {
        let statement = try prepare(db, """
            SELECT id, run_id, episode_key, project_id, mode, action, title, rationale, item_key, chat_id, user_feedback, override_reason, feedback_at,
                outcome_status, redo_state, dismissed_at, created_at, updated_at, redo_idempotency_key, redo_run_id, redo_started_at, redo_target_sha
            FROM assistant_decisions WHERE \(condition)
            """, values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, index)) }
        func optionalDate(_ index: Int32) -> Date? { sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : date(index) }
        func known<Stored: UnknownTolerantEnum>(_ index: Int32) -> Stored { text(index).flatMap(Stored.init(rawValue:)) ?? .unknownFallback }
        var result: [AssistantDecisionRecord] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, let id = text(0).flatMap(UUID.init(uuidString:)), let episode = text(2),
                  let project = text(3).flatMap(UUID.init(uuidString:)) else { throw failure }
            result.append(AssistantDecisionRecord(
                id: id, runID: text(1).flatMap(UUID.init(uuidString:)), episodeKey: episode, projectID: project, mode: known(4), action: text(5) ?? "",
                title: text(6) ?? "", rationale: text(7), itemKey: text(8), chatID: text(9), userFeedback: text(10), overrideReason: text(11),
                feedbackAt: optionalDate(12), outcomeStatus: text(13), redoState: text(14), dismissedAt: optionalDate(15), createdAt: date(16), updatedAt: date(17),
                redoIdempotencyKey: text(18), redoRunID: text(19).flatMap(UUID.init(uuidString:)), redoStartedAt: optionalDate(20), redoTargetSHA: text(21)))
        }
    }

    /// Adds an item, or refreshes the texts of the one that its episode already has. A dismissed item stays dismissed.
    public func saveAssistantBriefingItem(_ item: AssistantBriefingItemRecord) throws {
        try transaction { db in
            try Self.run(db, """
                INSERT INTO assistant_briefing_items (id, kind, episode_key, project_id, title, detail, chat_id, dismissed_at, created_at, updated_at)
                VALUES (?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT(kind, episode_key) DO UPDATE SET title = excluded.title, detail = excluded.detail, chat_id = excluded.chat_id, updated_at = excluded.updated_at
                """, [.text(item.id.uuidString), .text(item.kind.rawValue), .text(item.episodeKey), .text(item.projectID.uuidString), .text(item.title),
                      .text(item.detail), .text(item.chatID), .double(item.dismissedAt?.timeIntervalSince1970), .real(item.createdAt), .real(item.updatedAt)])
        }
    }
    @discardableResult public func dismissAssistantBriefingItem(_ id: UUID, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, "UPDATE assistant_briefing_items SET dismissed_at = ?, updated_at = ? WHERE id = ? AND dismissed_at IS NULL",
                         [.real(now), .real(now), .text(id.uuidString)])
            return sqlite3_changes(db) > 0
        }
    }
    /// Hides one matter of the briefing, also one that is only read from other tables and has no row here yet.
    public func dismissAssistantBriefingEpisode(kind: AssistantBriefingItemKind, episodeKey: String, projectID: UUID, title: String, now: Date) throws {
        let item = AssistantBriefingItemRecord(kind: kind, episodeKey: episodeKey, projectID: projectID, title: title, createdAt: now)
        try transaction { db in
            try Self.run(db, """
                INSERT INTO assistant_briefing_items (id, kind, episode_key, project_id, title, dismissed_at, created_at, updated_at) VALUES (?,?,?,?,?,?,?,?)
                ON CONFLICT(kind, episode_key) DO UPDATE SET dismissed_at = COALESCE(dismissed_at, excluded.dismissed_at), updated_at = excluded.updated_at
                """, [.text(item.id.uuidString), .text(kind.rawValue), .text(episodeKey), .text(projectID.uuidString), .text(item.title), .real(now), .real(now), .real(now)])
        }
    }
    public func dismissedBriefingEpisodeKeys(kind: AssistantBriefingItemKind? = nil, projectID: UUID? = nil) throws -> Set<String> {
        try withDatabase { db in
            let statement = try Self.prepare(db, """
                SELECT episode_key FROM assistant_briefing_items WHERE dismissed_at IS NOT NULL AND kind = COALESCE(?, kind) AND project_id = COALESCE(?, project_id)
                """, [.text(kind?.rawValue), .text(projectID?.uuidString)])
            defer { sqlite3_finalize(statement) }
            var result: Set<String> = []
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return result }
                guard step == SQLITE_ROW, let key = sqlite3_column_text(statement, 0) else { throw Self.failure }
                result.insert(String(cString: key))
            }
        }
    }
    /// Hides the stored items that the user has seen, not changed after `date`.
    @discardableResult public func dismissAssistantBriefingItems(kind: AssistantBriefingItemKind, projectID: UUID?, before date: Date, now: Date) throws -> Int {
        try transaction { db in
            try Self.run(db, """
                UPDATE assistant_briefing_items SET dismissed_at = ?, updated_at = ?
                WHERE dismissed_at IS NULL AND kind = ? AND project_id = COALESCE(?, project_id) AND updated_at <= ?
                """, [.real(now), .real(now), .text(kind.rawValue), .text(projectID?.uuidString), .real(date)])
            return Int(sqlite3_changes(db))
        }
    }
    /// Newest first, without the dismissed ones; `projectID` nil means every project.
    public func assistantBriefingItems(projectID: UUID? = nil, limit: Int = 100) throws -> [AssistantBriefingItemRecord] {
        try withDatabase { db in
            let statement = try Self.prepare(db, """
                SELECT id, kind, episode_key, project_id, title, detail, chat_id, created_at, updated_at FROM assistant_briefing_items
                WHERE dismissed_at IS NULL AND project_id = COALESCE(?, project_id) ORDER BY created_at DESC LIMIT ?
                """, [.text(projectID?.uuidString), .int(limit)])
            defer { sqlite3_finalize(statement) }
            func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
            func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, index)) }
            var result: [AssistantBriefingItemRecord] = []
            while true {
                let step = sqlite3_step(statement)
                if step == SQLITE_DONE { return result }
                guard step == SQLITE_ROW, let id = text(0).flatMap(UUID.init(uuidString:)), let episode = text(2),
                      let project = text(3).flatMap(UUID.init(uuidString:)) else { throw Self.failure }
                result.append(AssistantBriefingItemRecord(
                    id: id, kind: text(1).flatMap(AssistantBriefingItemKind.init(rawValue:)) ?? .unknownFallback, episodeKey: episode, projectID: project,
                    title: text(4) ?? "", detail: text(5), chatID: text(6), createdAt: date(7), updatedAt: date(8)))
            }
        }
    }

    // MARK: - Release pool

    /// Puts a branch into the pool. An earlier entry of the owner that no batch works on is withdrawn in the same transaction, and the events
    /// about the owner's earlier entries are resolved: the new commit answers them.
    public func parkBatchPoolEntry(_ entry: BatchPoolEntry, now: Date = Date()) throws -> BatchPoolParkOutcome {
        try transaction { db in
            guard try !Self.hasRevertedBreaker(db, ownerID: entry.ownerID, pinnedHeadSHA: entry.pinnedHeadSHA) else { return .refusedReverted }
            let same = try Self.batchPoolEntries(db, where: "owner_id = ? AND pinned_head_sha = ? ORDER BY created_at DESC", [.text(entry.ownerID), .text(entry.pinnedHeadSHA)])
            if var known = same.first(where: { $0.status == .ready || $0.status == .waitingForQueue || $0.status == .shipped || $0.status.isIntegrating }) {
                if known.status == .ready || known.status == .waitingForQueue {
                    known.title = entry.title; known.verifyHint = entry.verifyHint; known.updatedAt = now
                    known.needsManualLive = known.needsManualLive || entry.needsManualLive
                    try Self.run(db, "UPDATE batch_pool SET title = ?, verify_hint = ?, needs_manual_live = ?, updated_at = ? WHERE entry_id = ?",
                                 [.text(known.title), .text(known.verifyHint), .int(known.needsManualLive ? 1 : 0), .real(now), .text(known.entryID.uuidString)])
                }
                return .unchanged(known)
            }
            // By the stored text, so a status of a newer build is never withdrawn.
            let waiting = "owner_id = ? AND status IN (\(Self.supersededStatuses))"
            let superseded = try Self.batchPoolEntries(db, where: waiting, [.text(entry.ownerID)]).map(\.entryID)
            try Self.run(db, "UPDATE batch_pool SET status = ?, updated_at = ? WHERE \(waiting)",
                         [.text(BatchPoolStatus.withdrawn.rawValue), .real(now), .text(entry.ownerID)])
            try Self.resolveReplacedEntryEvents(db, superseded: superseded, by: entry, now: now)
            try Self.run(db, """
                INSERT INTO batch_pool (entry_id, project_id, owner_id, source_kind, pinned_head_sha, base_sha, patch_id, shipped_sha, title, needs_manual_live,
                    verify_hint, integrator_touched, fast_lane, status, batch_id, boot_nonce, attempts, reverted_breaker_key, created_at, updated_at, detail, episode_keys, bundle_sha256)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, [.text(entry.entryID.uuidString), .text(entry.projectID.uuidString), .text(entry.ownerID), .text(entry.sourceKind.rawValue),
                      .text(entry.pinnedHeadSHA), .text(entry.baseSHA), .text(entry.patchID), .text(entry.shippedSHA), .text(entry.title),
                      .int(entry.needsManualLive ? 1 : 0), .text(entry.verifyHint), .int(entry.integratorTouched ? 1 : 0), .int(entry.fastLane ? 1 : 0),
                      .text(entry.status.rawValue), .text(entry.batchID), .text(entry.bootNonce), .int(entry.attempts), .text(entry.revertedBreakerKey),
                      .real(entry.createdAt), .real(entry.updatedAt), .text(entry.detail), .text(try Self.episodeKeysText(entry.episodeKeys)),
                      .text(entry.bundleSHA256)])
            return .parked(entry, superseded: superseded)
        }
    }
    private static func resolveReplacedEntryEvents(_ db: OpaquePointer, superseded: [UUID], by entry: BatchPoolEntry, now: Date) throws {
        var seen: Set<UUID> = []
        let candidates = try superseded.flatMap { try batchPoolEntries(db, where: "entry_id = ?", [.text($0.uuidString)]) }
            + batchPoolEntries(db, where: "owner_id = ? AND project_id = ? AND status IN ('reverted', 'installed_unpublished', 'withdrawn', 'failed', 'conflict', 'needs_attention')",
                               [.text(entry.ownerID), .text(entry.projectID.uuidString)])
        let replaced = candidates.filter { seen.insert($0.entryID).inserted }
        var released: Set<String> = []
        for old in replaced {
            try resolveOverviewEvent(db, "episode_key", BatchPoolEntry.episodeKey(old.entryID), now)
            let keys = old.episodeKeys ?? []
            let shared = keys.filter { key in BatchPoolEntry.sharedFailureEpisodePrefixes.contains { key.hasPrefix($0) } }
            guard !shared.isEmpty else { continue }
            released.formUnion(shared)
            // The entry stays in the table, so without this it would keep holding the shared event for the other owners of its batch.
            try setEpisodeKeys(db, old.entryID, keys.filter { !shared.contains($0) })
        }
        guard !released.isEmpty else { return }
        let held = Set(try batchPoolEntries(db, where: "project_id = ? AND episode_keys IS NOT NULL", [.text(entry.projectID.uuidString)]).flatMap { $0.episodeKeys ?? [] })
        for key in released.subtracting(held) { try resolveOverviewEvent(db, "episode_key", key, now) }
    }
    /// Notes which Overview events tell about the entries. `updated_at` stays: it names a failure that the user may have closed.
    public func attachBatchPoolEpisodeKeys(_ entryIDs: [UUID], episodeKeys: [String]) throws {
        try transaction { db in
            for id in entryIDs {
                guard let entry = try Self.batchPoolEntries(db, where: "entry_id = ?", [.text(id.uuidString)]).first else { continue }
                var keys = entry.episodeKeys ?? []
                for key in episodeKeys where !keys.contains(key) { keys.append(key) }
                if keys != entry.episodeKeys ?? [] { try Self.setEpisodeKeys(db, id, keys) }
            }
        }
    }
    /// For entries that go back to the pool: they no longer hold the events that start with `prefix`. `updated_at` stays, as above.
    public func clearBatchPoolEpisodeKeys(_ entryIDs: [UUID], matchingPrefix prefix: String) throws {
        try transaction { db in
            for id in entryIDs {
                guard let keys = try Self.batchPoolEntries(db, where: "entry_id = ?", [.text(id.uuidString)]).first?.episodeKeys else { continue }
                let left = keys.filter { !$0.hasPrefix(prefix) }
                if left != keys { try Self.setEpisodeKeys(db, id, left) }
            }
        }
    }
    private static func setEpisodeKeys(_ db: OpaquePointer, _ id: UUID, _ keys: [String]) throws {
        try run(db, "UPDATE batch_pool SET episode_keys = ? WHERE entry_id = ?", [.text(try episodeKeysText(keys)), .text(id.uuidString)])
    }
    private static func episodeKeysText(_ keys: [String]?) throws -> String? {
        guard let keys, !keys.isEmpty else { return nil }
        return String(decoding: try JSONEncoder().encode(keys), as: UTF8.self)
    }
    /// Oldest first; without `statuses` every entry of the project.
    public func batchPoolEntries(projectID: UUID, statuses: Set<BatchPoolStatus>? = nil) throws -> [BatchPoolEntry] {
        try withDatabase { try Self.batchPoolEntries($0, where: "project_id = ? ORDER BY created_at, entry_id", [.text(projectID.uuidString)]) }
            .filter { statuses?.contains($0.status) ?? true }
    }
    /// The latest change first. `projectID` and `statuses` nil mean all of them; `since` is about the latest change.
    public func batchPoolEntries(projectID: UUID? = nil, statuses: Set<BatchPoolStatus>? = nil, since: Date? = nil, limit: Int = 100) throws -> [BatchPoolEntry] {
        let statuses = statuses.map(Array.init), filter = statuses.map { " AND status IN (\(Self.marks($0.count)))" } ?? ""
        let values: [Value] = [.text(projectID?.uuidString), .real(since ?? .distantPast)] + (statuses ?? []).map { .text($0.rawValue) } + [.int(limit)]
        return try withDatabase {
            try Self.batchPoolEntries($0, where: "project_id = COALESCE(?, project_id) AND updated_at >= ?\(filter) ORDER BY updated_at DESC, entry_id LIMIT ?", values)
        }
    }
    public func batchPoolEntry(_ id: UUID) throws -> BatchPoolEntry? {
        try withDatabase { try Self.batchPoolEntries($0, where: "entry_id = ?", [.text(id.uuidString)]).first }
    }
    /// Moves an entry on; false when it is not in `old` any more. A value that is not given stays as stored. Every start of a build counts
    /// as an attempt, and `reverted` keeps the same commit out from then on. Only `recordBatchPoolShipped` ships an entry.
    @discardableResult
    public func updateBatchPoolStatus(_ id: UUID, from old: BatchPoolStatus, to new: BatchPoolStatus, batchID: String? = nil, bootNonce: String? = nil,
                                      bundleSHA256: String? = nil, detail: String? = nil, now: Date = Date()) throws -> Bool {
        guard new != .shipped, !old.isTerminal else { return false }
        return try transaction { db in
            try Self.run(db, """
                UPDATE batch_pool SET status = ?, batch_id = COALESCE(?, batch_id), boot_nonce = COALESCE(?, boot_nonce),
                    bundle_sha256 = COALESCE(?, bundle_sha256), detail = COALESCE(?, detail),
                    attempts = attempts + ?, reverted_breaker_key = CASE WHEN ? THEN owner_id || '@' || pinned_head_sha ELSE reverted_breaker_key END, updated_at = ?
                WHERE entry_id = ? AND status = ?
                """, [.text(new.rawValue), .text(batchID), .text(bootNonce), .text(bundleSHA256), .text(detail), .int(new == .building ? 1 : 0), .int(new == .reverted ? 1 : 0),
                      .real(now), .text(id.uuidString), .text(old.rawValue)])
            return sqlite3_changes(db) > 0
        }
    }
    /// The commit that carries the entry on `main`; false unless a batch works on the entry.
    @discardableResult
    public func recordBatchPoolShipped(_ id: UUID, shippedSHA: String, patchID: String? = nil, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, """
                UPDATE batch_pool SET status = ?, shipped_sha = ?, patch_id = COALESCE(?, patch_id), updated_at = ?
                WHERE entry_id = ? AND status IN (\(Self.integratingStatuses))
                """, [.text(BatchPoolStatus.shipped.rawValue), .text(shippedSHA), .text(patchID), .real(now), .text(id.uuidString)])
            return sqlite3_changes(db) > 0
        }
    }
    /// Where a parked commit went: its own hash is not on `main` after the release.
    public func batchPoolShippedSHA(projectID: UUID, pinnedHeadSHA: String) throws -> String? {
        try withDatabase {
            try Self.batchPoolEntries($0, where: "project_id = ? AND pinned_head_sha = ? AND status = 'shipped' ORDER BY updated_at DESC LIMIT 1",
                                      [.text(projectID.uuidString), .text(pinnedHeadSHA)]).first?.shippedSHA
        }
    }
    /// What the real base showed about an entry before its build; a live check that is needed is never taken back.
    public func noteBatchPoolReview(_ id: UUID, needsManualLive: Bool, patchID: String?, now: Date = Date()) throws {
        try transaction { db in
            try Self.run(db, "UPDATE batch_pool SET needs_manual_live = MAX(needs_manual_live, ?), patch_id = COALESCE(?, patch_id), updated_at = ? WHERE entry_id = ?",
                         [.int(needsManualLive ? 1 : 0), .text(patchID), .real(now), .text(id.uuidString)])
        }
    }
    /// The integrator resolved the conflict of an entry; false when the entry no longer waits for it. `ready` releases `headSHA` instead of the
    /// parked commit; `withdrawn` ends an entry whose run goes through its own checks again.
    @discardableResult
    public func recordBatchPoolIntegration(_ id: UUID, headSHA: String, patchID: String?, to status: BatchPoolStatus, now: Date = Date()) throws -> Bool {
        guard status == .ready || status == .withdrawn else { return false }
        return try transaction { db in
            try Self.run(db, """
                UPDATE batch_pool SET status = ?, integrated_head_sha = ?, integrator_touched = 1, needs_manual_live = 1, patch_id = ?, detail = NULL, updated_at = ?
                WHERE entry_id = ? AND status = ? AND detail = ?
                """, [.text(status.rawValue), .text(headSHA), .text(patchID), .real(now), .text(id.uuidString), .text(BatchPoolStatus.conflict.rawValue),
                      .text(BatchPoolEntry.awaitsIntegratorDetail)])
            return sqlite3_changes(db) > 0
        }
    }
    /// The batch under way; nil also for a row that this build cannot read.
    public func batchRelease(projectID: UUID) throws -> BatchRelease? {
        try withDatabase { db in
            let statement = try Self.prepare(db, "SELECT release FROM batch_releases WHERE project_id = ?", [.text(projectID.uuidString)])
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
            return try? JSONDecoder().decode(BatchRelease.self, from: Data(String(cString: text).utf8))
        }
    }
    public func saveBatchRelease(_ release: BatchRelease) throws {
        let text = String(decoding: try JSONEncoder().encode(release), as: UTF8.self)
        try transaction { db in
            try Self.run(db, "INSERT INTO batch_releases (project_id, release) VALUES (?,?) ON CONFLICT(project_id) DO UPDATE SET release = excluded.release",
                         [.text(release.projectID.uuidString), .text(text)])
        }
    }
    public func removeBatchRelease(projectID: UUID) throws {
        try transaction { db in try Self.run(db, "DELETE FROM batch_releases WHERE project_id = ?", [.text(projectID.uuidString)]) }
    }
    public func hasRevertedBreaker(ownerID: String, pinnedHeadSHA: String) throws -> Bool {
        try withDatabase { try Self.hasRevertedBreaker($0, ownerID: ownerID, pinnedHeadSHA: pinnedHeadSHA) }
    }
    private static func hasRevertedBreaker(_ db: OpaquePointer, ownerID: String, pinnedHeadSHA: String) throws -> Bool {
        try !batchPoolEntries(db, where: "reverted_breaker_key = ? LIMIT 1", [.text(BatchPoolEntry.breakerKey(ownerID: ownerID, pinnedHeadSHA: pinnedHeadSHA))]).isEmpty
    }
    private static func batchPoolEntries(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [BatchPoolEntry] {
        let statement = try prepare(db, """
            SELECT entry_id, project_id, owner_id, source_kind, pinned_head_sha, base_sha, patch_id, shipped_sha, title, needs_manual_live, verify_hint,
                integrator_touched, fast_lane, status, batch_id, boot_nonce, attempts, reverted_breaker_key, created_at, updated_at, detail, integrated_head_sha, episode_keys,
                bundle_sha256
            FROM batch_pool WHERE \(condition)
            """, values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        func int(_ index: Int32) -> Int { Int(sqlite3_column_int64(statement, index)) }
        func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, index)) }
        func known<Stored: UnknownTolerantEnum>(_ index: Int32) -> Stored { text(index).flatMap(Stored.init(rawValue:)) ?? .unknownFallback }
        var result: [BatchPoolEntry] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW, let id = text(0).flatMap(UUID.init(uuidString:)), let project = text(1).flatMap(UUID.init(uuidString:)),
                  let owner = text(2), let head = text(4), let base = text(5) else { throw failure }
            result.append(BatchPoolEntry(entryID: id, projectID: project, ownerID: owner, sourceKind: known(3), pinnedHeadSHA: head, baseSHA: base,
                                         patchID: text(6), shippedSHA: text(7), title: text(8) ?? "", needsManualLive: int(9) != 0, verifyHint: text(10),
                                         integratorTouched: int(11) != 0, fastLane: int(12) != 0, status: known(13), batchID: text(14), bootNonce: text(15),
                                         attempts: int(16), revertedBreakerKey: text(17), createdAt: date(18), updatedAt: date(19), detail: text(20), integratedHeadSHA: text(21),
                                         episodeKeys: text(22).flatMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) }, bundleSHA256: text(23)))
        }
    }

    /// Start-up maintenance. Deletes by the closed states, so open incidents stay, also those in a state of a newer build.
    public func sweep(now: Date = Date()) throws {
        try transaction { db in
            let old = "SELECT id FROM incidents WHERE state IN (\(Self.closedStates)) AND updated < ?"
            let cutoff = Value.real(now.addingTimeInterval(-Self.retention))
            try Self.run(db, "DELETE FROM incident_events WHERE incident IN (\(old))", [cutoff])
            try Self.run(db, "DELETE FROM incidents WHERE id IN (\(old))", [cutoff])
            // Also those of incidents that an older build swept, which does not know this table.
            for table in ["incident_diagnoses", "fix_runs"] { try Self.run(db, "DELETE FROM \(table) WHERE incident NOT IN (SELECT id FROM incidents)", []) }
            try Self.run(db, "DELETE FROM fix_attempts WHERE date < ?", [cutoff])
            try Self.run(db, "DELETE FROM quota_sticky_lows WHERE resets_at <= ?", [.real(now)])
            // What still waits for the user stays, however old it is.
            try Self.run(db, "DELETE FROM overview_autonomy_events WHERE updated_at < ? AND (needs_attention = 0 OR resolved_at IS NOT NULL)", [cutoff])
            // An older build asked the user about the deliverables of every finished plan.
            try Self.run(db, "DELETE FROM overview_autonomy_events WHERE kind = 'deliverables' AND needs_attention = 1", [])
            // An older build also asked the user about operational events; they stay as recent ones.
            try Self.run(db, "UPDATE overview_autonomy_events SET needs_attention = 0 WHERE needs_attention = 1 AND kind NOT IN (\(Self.attentionKinds))", [])
            // An unfinished claim stays for `recoverPendingWakeupClaims`.
            try Self.run(db, "DELETE FROM wakeup_claims WHERE phase IN ('done', 'parked') AND updated_at < ?", [cutoff])
            try Self.run(db, "DELETE FROM shared_episode_claims WHERE updated_at < ?", [cutoff])
            // `backlog_completed_tombstones` is never swept: a finished item must not run again.
            try Self.run(db, "DELETE FROM backlog_executions WHERE state IN (\(Self.releasedStates)) AND updated_at < ?", [cutoff])
            // A run that still waits keeps its attempts (`antiSpinKey(itemKey:contentHash:epoch:)`).
            try Self.run(db, """
                DELETE FROM launch_attempts WHERE last_attempt < ? AND key NOT IN
                    (SELECT 'backlog/' || item_key || '/' || content_hash || '/' || epoch FROM backlog_executions WHERE state NOT IN (\(Self.releasedStates)))
                """, [cutoff])
            try Self.run(db, "DELETE FROM backlog_work_items WHERE orphaned_at IS NOT NULL AND orphaned_at < ?",
                         [.real(now.addingTimeInterval(-Self.backlogOrphanRetention))])
            try Self.run(db, "DELETE FROM backlog_auto_ready_daily WHERE updated_at < ?", [cutoff])
            try Self.run(db, "DELETE FROM takeover_triages WHERE decided_at < ?", [cutoff])
            // `reverted` stays: its commit must not be released again.
            try Self.run(db, "DELETE FROM batch_pool WHERE status IN ('shipped', 'withdrawn') AND updated_at < ?", [cutoff])
            // Also keeps a run in a state, and an item of a kind, that only a newer build knows.
            try Self.run(db, "DELETE FROM assistant_runs WHERE state IN (\(Self.closedAssistantStates)) AND updated_at < ?", [cutoff])
            try Self.run(db, "DELETE FROM assistant_briefing_items WHERE kind IN (\(Self.briefingKinds)) AND updated_at < ?", [cutoff])
            try Self.run(db, "DELETE FROM assistant_decisions WHERE updated_at < ?", [.real(now.addingTimeInterval(-Self.assistantDecisionsRetention))])
        }
        try flush()
    }

    /// Every write is already committed; this folds the write-ahead log into the file.
    public func flush() throws {
        guard connection != nil else { return }
        try withDatabase { _ = sqlite3_exec($0, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) }
    }

    // MARK: - SQLite

    private static let attentionKinds = OverviewAutonomyEvent.Kind.allCases.filter(\.isAttentionKind).map { "'\($0.rawValue)'" }.joined(separator: ",")
    private static let closedStates = AutonomyIncidentState.allCases.filter(\.isTerminal).map { "'\($0.rawValue)'" }.joined(separator: ",")
    private static let releasedStates = AutonomyBacklogExecutionState.allCases.filter(\.releasesItem).map { "'\($0.rawValue)'" }.joined(separator: ",")
    private static let activeRunIndex = """
        CREATE UNIQUE INDEX IF NOT EXISTS backlog_executions_item_active_unique ON backlog_executions(item_key) WHERE state NOT IN (\(releasedStates))
        """
    private static let supersededStatuses = BatchPoolStatus.allCases.filter { !$0.isIntegrating && !$0.isTerminal }.map { "'\($0.rawValue)'" }.joined(separator: ",")
    private static let integratingStatuses = BatchPoolStatus.allCases.filter(\.isIntegrating).map { "'\($0.rawValue)'" }.joined(separator: ",")
    private static let closedAssistantStates = AssistantRunState.allCases.filter(\.isClosed).map { "'\($0.rawValue)'" }.joined(separator: ",")
    private static let briefingKinds = AssistantBriefingItemKind.allCases.map { "'\($0.rawValue)'" }.joined(separator: ",")
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static var failure: ClientFailure { ClientFailure(L10n.text("Не удалось записать журнал инцидентов", "Could not write the incident ledger")) }
    private enum Value { case text(String?), int(Int), real(Date), double(Double?) }

    private static func prepare(_ db: OpaquePointer, _ sql: String, _ values: [Value]) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .text(let text?): sqlite3_bind_text(statement, index, text, -1, transient)
            case .text(nil): sqlite3_bind_null(statement, index)
            case .int(let number): sqlite3_bind_int64(statement, index, Int64(number))
            case .real(let date): sqlite3_bind_double(statement, index, date.timeIntervalSince1970)
            case .double(let number?): sqlite3_bind_double(statement, index, number)
            case .double(nil): sqlite3_bind_null(statement, index)
            }
        }
        return statement
    }
    private static func run(_ db: OpaquePointer, _ sql: String, _ values: [Value]) throws {
        let statement = try prepare(db, sql, values)
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
    }
    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }
    private static func event(_ db: OpaquePointer, _ id: UUID, _ state: AutonomyIncidentState, reason: String?, now: Date) throws {
        try run(db, "INSERT INTO incident_events (incident, date, state, reason) VALUES (?,?,?,?)",
                [.text(id.uuidString), .real(now), .text(state.rawValue), .text(reason)])
    }
    private static func incidents(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [AutonomyIncident] {
        let statement = try prepare(db, """
            SELECT id, fingerprint, kind, severity, state, code, project, chat, detail, occurrences, first_seen, last_seen,
                diagnosed, agent, model, outcome, updated FROM incidents LEFT JOIN incident_diagnoses ON incident = id WHERE \(condition)
            """, values)
        defer { sqlite3_finalize(statement) }
        func text(_ index: Int32) -> String? { sqlite3_column_text(statement, index).map { String(cString: $0) } }
        func date(_ index: Int32) -> Date { Date(timeIntervalSince1970: sqlite3_column_double(statement, index)) }
        func known<Stored: UnknownTolerantEnum>(_ index: Int32) -> Stored { text(index).flatMap(Stored.init(rawValue:)) ?? .unknownFallback }
        func diagnosis() -> AutonomyDiagnosis? {
            guard let agent = text(13), let model = text(14), let outcome = text(15),
                  let answer = try? JSONDecoder().decode(AgentIncidentDiagnosis.self, from: Data(outcome.utf8)) else { return nil }
            return AutonomyDiagnosis(outcome: answer, agent: agent, model: model, date: date(12))
        }
        var result: [AutonomyIncident] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw failure }
            guard let id = text(0).flatMap(UUID.init) else { continue }
            let state: AutonomyIncidentState = known(4)
            result.append(AutonomyIncident(id: id, fingerprint: text(1) ?? "", kind: known(2), severity: known(3), state: state, code: text(5) ?? "",
                                           projectID: text(6).flatMap(UUID.init), chatID: text(7), detail: text(8),
                                           occurrences: Int(sqlite3_column_int64(statement, 9)), firstSeen: date(10), lastSeen: date(11), diagnosis: diagnosis(),
                                           closedAt: state.isTerminal ? date(16) : nil))
        }
    }

    private func transaction<T>(_ operation: (OpaquePointer) throws -> T) throws -> T {
        try withDatabase { db in
            try Self.exec(db, "BEGIN IMMEDIATE")
            do {
                let result = try operation(db)
                try Self.exec(db, "COMMIT")
                return result
            } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
        }
    }
    private func withDatabase<T>(_ operation: (OpaquePointer) throws -> T) throws -> T {
        let db = try database()
        do { return try operation(db) } catch { connection = nil; throw error }
    }
    private func database() throws -> OpaquePointer {
        if let connection { return connection.db }
        let manager = FileManager.default, folder = file.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        // SQLite gives the `-wal` and `-shm` files the mode of the database, so it is private before SQLite opens it.
        if !manager.fileExists(atPath: file.path) { manager.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var handle: OpaquePointer?
        guard sqlite3_open(file.path, &handle) == SQLITE_OK, let db = handle else { if let handle { sqlite3_close(handle) }; throw Self.failure }
        let opened = Connection(db)
        sqlite3_busy_timeout(db, 2000)
        try Self.exec(db, "PRAGMA journal_mode=WAL")
        // macOS SQLite defaults to NORMAL in WAL mode; the last state before a crash or power loss matters most here.
        try Self.exec(db, "PRAGMA synchronous=FULL")
        try Self.exec(db, """
            CREATE TABLE IF NOT EXISTS incidents (id TEXT PRIMARY KEY, fingerprint TEXT NOT NULL, kind TEXT NOT NULL, severity TEXT NOT NULL,
                state TEXT NOT NULL, code TEXT NOT NULL, project TEXT, chat TEXT, detail TEXT, occurrences INTEGER NOT NULL,
                first_seen REAL NOT NULL, last_seen REAL NOT NULL, updated REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS incidents_fingerprint ON incidents(fingerprint);
            CREATE TABLE IF NOT EXISTS incident_events (id INTEGER PRIMARY KEY AUTOINCREMENT, incident TEXT NOT NULL, date REAL NOT NULL,
                state TEXT NOT NULL, reason TEXT);
            CREATE INDEX IF NOT EXISTS incident_events_incident ON incident_events(incident);
            CREATE TABLE IF NOT EXISTS incident_diagnoses (incident TEXT PRIMARY KEY, diagnosed REAL NOT NULL, agent TEXT NOT NULL,
                model TEXT NOT NULL, outcome TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS deployments (boot_nonce TEXT PRIMARY KEY, incident TEXT, batch_id TEXT NOT NULL, tree_sha TEXT NOT NULL,
                bundle_sha256 TEXT NOT NULL, state TEXT NOT NULL, issued REAL NOT NULL, updated REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS fix_runs (incident TEXT PRIMARY KEY, updated REAL NOT NULL, run TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS fix_attempts (kind TEXT NOT NULL, fingerprint TEXT NOT NULL, date REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS launch_attempts (key TEXT PRIMARY KEY, attempts INTEGER NOT NULL, last_attempt REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS quota_sticky_lows (connection_id TEXT NOT NULL, window_id TEXT NOT NULL, bucket_id TEXT NOT NULL, bucket_name TEXT NOT NULL,
                window TEXT NOT NULL, remaining INTEGER NOT NULL, resets_at REAL, PRIMARY KEY (connection_id, window_id));
            CREATE TABLE IF NOT EXISTS quota_unknown_launches (connection_id TEXT NOT NULL, model TEXT NOT NULL, launches INTEGER NOT NULL,
                last_launch REAL NOT NULL, PRIMARY KEY (connection_id, model));
            CREATE TABLE IF NOT EXISTS backlog_work_items (item_key TEXT PRIMARY KEY, project_id TEXT NOT NULL, source TEXT NOT NULL, section TEXT,
                title TEXT NOT NULL, content_hash TEXT NOT NULL, backlog_status TEXT NOT NULL, status_provenance TEXT NOT NULL, phase TEXT NOT NULL,
                attempt_count INTEGER NOT NULL DEFAULT 0, spec_json TEXT, user_decision_json TEXT, groomed_at REAL, updated_at REAL NOT NULL, orphaned_at REAL);
            CREATE INDEX IF NOT EXISTS backlog_work_items_project ON backlog_work_items(project_id);
            CREATE INDEX IF NOT EXISTS backlog_work_items_content ON backlog_work_items(project_id, content_hash);
            CREATE TABLE IF NOT EXISTS backlog_executions (run_id TEXT PRIMARY KEY, item_key TEXT NOT NULL, project_id TEXT NOT NULL, content_hash TEXT NOT NULL,
                epoch INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL, updated_at REAL NOT NULL, run_json TEXT NOT NULL);
            \(Self.activeRunIndex);
            CREATE TABLE IF NOT EXISTS backlog_completed_tombstones (item_key TEXT NOT NULL, content_hash TEXT NOT NULL, outcome TEXT NOT NULL,
                completed_at REAL NOT NULL, PRIMARY KEY (item_key, content_hash));
            CREATE TABLE IF NOT EXISTS overview_autonomy_events (id TEXT PRIMARY KEY, episode_key TEXT NOT NULL UNIQUE, kind TEXT NOT NULL, tone TEXT NOT NULL,
                title TEXT NOT NULL, detail TEXT, project_id TEXT, chat_id TEXT, plan_id TEXT, needs_attention INTEGER NOT NULL DEFAULT 0, resolved_at REAL,
                occurrences INTEGER NOT NULL DEFAULT 1, created_at REAL NOT NULL, updated_at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS overview_autonomy_events_updated ON overview_autonomy_events(updated_at DESC);
            CREATE INDEX IF NOT EXISTS overview_autonomy_events_project ON overview_autonomy_events(project_id);
            CREATE TABLE IF NOT EXISTS wakeup_claims (id TEXT PRIMARY KEY, idempotency_key TEXT NOT NULL UNIQUE, source_id TEXT NOT NULL, failure_fingerprint TEXT NOT NULL,
                project_id TEXT, trigger_kind TEXT NOT NULL, phase TEXT NOT NULL, attempt_count INTEGER NOT NULL DEFAULT 1, verdict_json TEXT, audit_chat_id TEXT,
                delivered_at REAL, created_at REAL NOT NULL, updated_at REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS backlog_auto_ready_daily (project_id TEXT NOT NULL, day_key TEXT NOT NULL, count INTEGER NOT NULL,
                updated_at REAL NOT NULL, PRIMARY KEY (project_id, day_key));
            CREATE TABLE IF NOT EXISTS takeover_triages (chat_id TEXT NOT NULL, turn_id TEXT NOT NULL, status TEXT NOT NULL, verdict TEXT,
                decided_at REAL NOT NULL, attempt_count INTEGER NOT NULL DEFAULT 1, audit_chat_id TEXT, PRIMARY KEY (chat_id, turn_id));
            CREATE TABLE IF NOT EXISTS batch_pool (entry_id TEXT PRIMARY KEY, project_id TEXT NOT NULL, owner_id TEXT NOT NULL, source_kind TEXT NOT NULL,
                pinned_head_sha TEXT NOT NULL, base_sha TEXT NOT NULL, patch_id TEXT, shipped_sha TEXT, title TEXT NOT NULL,
                needs_manual_live INTEGER NOT NULL DEFAULT 0, verify_hint TEXT, integrator_touched INTEGER NOT NULL DEFAULT 0,
                fast_lane INTEGER NOT NULL DEFAULT 0, status TEXT NOT NULL, batch_id TEXT, boot_nonce TEXT, attempts INTEGER NOT NULL DEFAULT 0,
                reverted_breaker_key TEXT, created_at REAL NOT NULL, updated_at REAL NOT NULL, detail TEXT);
            CREATE TABLE IF NOT EXISTS batch_releases (project_id TEXT PRIMARY KEY, release TEXT NOT NULL);
            CREATE INDEX IF NOT EXISTS batch_pool_project_status ON batch_pool(project_id, status);
            CREATE INDEX IF NOT EXISTS batch_pool_owner ON batch_pool(owner_id);
            CREATE TABLE IF NOT EXISTS assistant_runs (id TEXT PRIMARY KEY, episode_key TEXT NOT NULL, project_id TEXT NOT NULL, mode TEXT NOT NULL,
                trigger_kind TEXT NOT NULL, state TEXT NOT NULL, intent_phase TEXT, intent_json TEXT, interrupted_attempts INTEGER NOT NULL DEFAULT 0,
                audit_chat_id TEXT, created_at REAL NOT NULL, updated_at REAL NOT NULL);
            CREATE UNIQUE INDEX IF NOT EXISTS assistant_runs_episode_open_unique ON assistant_runs(episode_key)
                WHERE state NOT IN ('completed', 'escalated', 'cancelled', 'cleared_by_kill_switch', 'uncertain_stop', 'expired', 'digest_mismatch', 'dismissed', 'approved');
            CREATE INDEX IF NOT EXISTS assistant_runs_state ON assistant_runs(state, updated_at);
            CREATE TABLE IF NOT EXISTS assistant_decisions (id TEXT PRIMARY KEY, run_id TEXT, episode_key TEXT NOT NULL, project_id TEXT NOT NULL,
                mode TEXT NOT NULL, action TEXT NOT NULL, title TEXT NOT NULL, rationale TEXT, item_key TEXT, chat_id TEXT, user_feedback TEXT,
                override_reason TEXT, feedback_at REAL, outcome_status TEXT, redo_state TEXT, dismissed_at REAL, created_at REAL NOT NULL, updated_at REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS assistant_decisions_project ON assistant_decisions(project_id, created_at);
            CREATE TABLE IF NOT EXISTS assistant_briefing_items (id TEXT PRIMARY KEY, kind TEXT NOT NULL, episode_key TEXT NOT NULL, project_id TEXT NOT NULL,
                title TEXT NOT NULL, detail TEXT, chat_id TEXT, dismissed_at REAL, created_at REAL NOT NULL, updated_at REAL NOT NULL, UNIQUE (kind, episode_key));
            CREATE INDEX IF NOT EXISTS assistant_briefing_items_project ON assistant_briefing_items(project_id, created_at);
            CREATE TABLE IF NOT EXISTS shared_episode_claims (episode_key TEXT PRIMARY KEY, owner TEXT NOT NULL, updated_at REAL NOT NULL);
            """)
        try Self.updateActiveRunIndex(db)
        try Self.addColumn(db, "deployments", "backlog_item_key", "TEXT")
        try Self.addColumn(db, "deployments", "boot_session_id", "TEXT")
        try Self.addColumn(db, "deployments", "issued_uptime", "REAL")
        try Self.addColumn(db, "backlog_work_items", "routed_to_coordinator_at", "REAL")
        try Self.addColumn(db, "batch_pool", "integrated_head_sha", "TEXT")
        try Self.addColumn(db, "batch_pool", "episode_keys", "TEXT")
        try Self.addColumn(db, "batch_pool", "bundle_sha256", "TEXT")
        try Self.addColumn(db, "assistant_decisions", "redo_idempotency_key", "TEXT")
        try Self.addColumn(db, "assistant_decisions", "redo_run_id", "TEXT")
        try Self.addColumn(db, "assistant_decisions", "redo_started_at", "REAL")
        try Self.addColumn(db, "assistant_decisions", "redo_target_sha", "TEXT")
        connection = opened
        return db
    }

    /// An index of an older build still counts a run that was handed to the user as active, so its item could not get another one.
    private static func updateActiveRunIndex(_ db: OpaquePointer) throws {
        func isCurrent() throws -> Bool {
            let statement = try prepare(db, "SELECT instr(sql, ?) FROM sqlite_master WHERE type = 'index' AND name = 'backlog_executions_item_active_unique'",
                                        [.text("'\(AutonomyBacklogExecutionState.handedOffToUser.rawValue)'")])
            defer { sqlite3_finalize(statement) }
            switch sqlite3_step(statement) {
            case SQLITE_ROW: return sqlite3_column_int64(statement, 0) > 0
            case SQLITE_DONE: return false
            default: throw failure
            }
        }
        guard try !isCurrent() else { return }
        try exec(db, "BEGIN IMMEDIATE")
        do {
            // Another process may have replaced it before the lock.
            if try !isCurrent() { try exec(db, "DROP INDEX IF EXISTS backlog_executions_item_active_unique; \(activeRunIndex)") }
            try exec(db, "COMMIT")
        } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
    }
    /// Older builds name every column they read and write, so they keep working with a new one.
    private static func addColumn(_ db: OpaquePointer, _ table: String, _ column: String, _ type: String) throws {
        func exists() throws -> Bool {
            let statement = try prepare(db, "SELECT 1 FROM pragma_table_info(?) WHERE name = ?", [.text(table), .text(column)])
            defer { sqlite3_finalize(statement) }
            let step = sqlite3_step(statement)
            guard step == SQLITE_ROW || step == SQLITE_DONE else { throw failure }
            return step == SQLITE_ROW
        }
        guard try !exists() else { return }
        try exec(db, "BEGIN IMMEDIATE")
        do {
            // Another process may have added it before the lock.
            if try !exists() { try exec(db, "ALTER TABLE \(table) ADD COLUMN \(column) \(type)") }
            try exec(db, "COMMIT")
        } catch { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw error }
    }

    func pragmasForTesting() throws -> (synchronous: Int, journalMode: String) {
        try withDatabase { db in
            func value(_ name: String) throws -> String {
                let statement = try Self.prepare(db, "PRAGMA " + name, [])
                defer { sqlite3_finalize(statement) }
                guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { throw Self.failure }
                return String(cString: text)
            }
            return (Int(try value("synchronous")) ?? -1, try value("journal_mode"))
        }
    }
}
