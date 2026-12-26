import Foundation
import SQLite3
import AgentContract

/// Incidents the app found in its own work, with their state changes. Separate from `metadata.sqlite`: a rollback of the
/// app's state must not undo what is known about the failure that caused it.
public actor AutonomyLedger {
    public static let fileName = "autonomy-ledger.sqlite"
    /// Closed incidents are kept this long; open ones forever.
    public static let retention: TimeInterval = 30 * 86_400
    /// A backlog item that left its file keeps its row this long: it may come back, or turn out to be renamed.
    public static let backlogOrphanRetention: TimeInterval = 7 * 86_400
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
            try Self.run(db, "INSERT INTO deployments (boot_nonce, incident, batch_id, tree_sha, bundle_sha256, state, issued, updated) VALUES (?,?,?,?,?,?,?,?)",
                         [.text(deployment.bootNonce), .text(deployment.incidentID?.uuidString), .text(deployment.batchID), .text(deployment.treeSHA),
                          .text(deployment.bundleSHA256), .text(deployment.state.rawValue), .real(deployment.issued), .real(deployment.updated)])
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
            SELECT boot_nonce, incident, batch_id, tree_sha, bundle_sha256, state, issued, updated FROM deployments WHERE \(condition)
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
                                             state: AutonomyDeploymentState(rawValue: text(5)) ?? .unknownFallback, issued: date(6), updated: date(7)))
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
        let key = Self.antiSpinKey(planID: planID, stepID: stepID)
        return try transaction { db in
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
                rows[entry.itemKey] = old[0]
                vanished[content] = nil
            }
            for row in vanished.values.joined() {
                try Self.run(db, "UPDATE backlog_work_items SET orphaned_at = COALESCE(orphaned_at, ?) WHERE item_key = ?", [.real(now), .text(row.itemKey)])
            }
            for (key, entries) in live {
                try Self.run(db, "UPDATE backlog_work_items SET orphaned_at = NULL WHERE item_key = ?", [.text(key)])
                // Two items with one title share a key, so neither can be told apart. An item without a tag has no status to store.
                guard entries.count == 1, let entry = entries.first, let tag = entry.fileTag else { continue }
                if let row = rows[key] {
                    guard !row.statusProvenance.isUserConfirmed else { continue }
                    if row.contentHash != entry.contentHash {
                        try Self.run(db, """
                            UPDATE backlog_work_items SET backlog_status = ?, status_provenance = ?, content_hash = ?, phase = ?, attempt_count = 0,
                                spec_json = NULL, groomed_at = NULL, updated_at = ? WHERE item_key = ?
                            """, [.text(tag.rawValue), .text(AutonomyBacklogProvenance.fileTag.rawValue), .text(entry.contentHash),
                                  .text(AutonomyBacklogPhase.pending.rawValue), .real(now), .text(key)])
                    } else if row.statusProvenance == .fileTag, row.backlogStatus != tag, row.phase == .pending || tag != .raw {
                        // The file keeps `[raw]` after grooming, so that tag says nothing new. Any other one ends the grooming, also a running one.
                        try Self.run(db, "UPDATE backlog_work_items SET backlog_status = ?, phase = ?, updated_at = ? WHERE item_key = ?",
                                     [.text(tag.rawValue), .text(AutonomyBacklogPhase.pending.rawValue), .real(now), .text(key)])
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
    public func beginBacklogGrooming(itemKey: String, expectedContentHash: String, now: Date = Date()) throws -> Bool {
        try transaction { db in
            try Self.run(db, """
                UPDATE backlog_work_items SET phase = ?, updated_at = ? WHERE item_key = ? AND content_hash = ? AND phase = ? AND attempt_count < ?
                    AND backlog_status = ? AND status_provenance = ? AND orphaned_at IS NULL
                """, [.text(AutonomyBacklogPhase.grooming.rawValue), .real(now), .text(itemKey), .text(expectedContentHash),
                      .text(AutonomyBacklogPhase.pending.rawValue), .int(Self.maximumGroomingAttempts),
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
    /// Counts a failed pass; the last one leaves the item `failed` until its content changes.
    public func failBacklogGrooming(itemKey: String, expectedContentHash: String, now: Date = Date()) throws -> Bool {
        try finishGrooming(itemKey, expectedContentHash, "phase = CASE WHEN attempt_count + 1 >= ? THEN ? ELSE ? END, attempt_count = attempt_count + 1, updated_at = ?",
                           [.int(Self.maximumGroomingAttempts), .text(AutonomyBacklogPhase.failed.rawValue), .text(AutonomyBacklogPhase.pending.rawValue), .real(now)])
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
            try Self.run(db, "UPDATE backlog_work_items SET phase = ?, updated_at = ? WHERE phase = ?",
                         [.text(AutonomyBacklogPhase.pending.rawValue), .real(now), .text(AutonomyBacklogPhase.grooming.rawValue)])
        }
    }

    private static func upsert(_ db: OpaquePointer, _ item: AutonomyBacklogWorkItem) throws {
        func json(_ value: (some Encodable)?) throws -> String? { try value.map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) } }
        try run(db, """
            INSERT INTO backlog_work_items (item_key, project_id, source, section, title, content_hash, backlog_status, status_provenance, phase,
                attempt_count, spec_json, user_decision_json, groomed_at, updated_at, orphaned_at) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,NULL)
            ON CONFLICT(item_key) DO UPDATE SET project_id = excluded.project_id, source = excluded.source, section = excluded.section,
                title = excluded.title, content_hash = excluded.content_hash, backlog_status = excluded.backlog_status,
                status_provenance = excluded.status_provenance, phase = excluded.phase, attempt_count = excluded.attempt_count,
                spec_json = excluded.spec_json, user_decision_json = excluded.user_decision_json, groomed_at = excluded.groomed_at,
                updated_at = excluded.updated_at, orphaned_at = NULL
            """, [.text(item.itemKey), .text(item.projectID.uuidString), .text(item.source), .text(item.section), .text(item.title), .text(item.contentHash),
                  .text(item.backlogStatus.rawValue), .text(item.statusProvenance.rawValue), .text(item.phase.rawValue), .int(item.attemptCount),
                  .text(try json(item.spec)), .text(try json(item.userDecision)), item.groomedAt.map(Value.real) ?? .text(nil), .real(item.updatedAt)])
    }
    private static func backlogItems(_ db: OpaquePointer, where condition: String, _ values: [Value]) throws -> [AutonomyBacklogWorkItem] {
        let statement = try prepare(db, """
            SELECT item_key, project_id, source, section, title, content_hash, backlog_status, status_provenance, phase, attempt_count,
                spec_json, user_decision_json, groomed_at, updated_at FROM backlog_work_items WHERE \(condition)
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
                                                   groomedAt: date(12), updatedAt: date(13) ?? .distantPast))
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
            try Self.run(db, "DELETE FROM launch_attempts WHERE last_attempt < ?", [cutoff])
            try Self.run(db, "DELETE FROM backlog_work_items WHERE orphaned_at IS NOT NULL AND orphaned_at < ?",
                         [.real(now.addingTimeInterval(-Self.backlogOrphanRetention))])
        }
        try flush()
    }

    /// Every write is already committed; this folds the write-ahead log into the file.
    public func flush() throws {
        guard connection != nil else { return }
        try withDatabase { _ = sqlite3_exec($0, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil) }
    }

    // MARK: - SQLite

    private static let closedStates = AutonomyIncidentState.allCases.filter(\.isTerminal).map { "'\($0.rawValue)'" }.joined(separator: ",")
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private static var failure: ClientFailure { ClientFailure(L10n.text("Не удалось записать журнал инцидентов", "Could not write the incident ledger")) }
    private enum Value { case text(String?), int(Int), real(Date) }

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
                diagnosed, agent, model, outcome FROM incidents LEFT JOIN incident_diagnoses ON incident = id WHERE \(condition)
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
            result.append(AutonomyIncident(id: id, fingerprint: text(1) ?? "", kind: known(2), severity: known(3), state: known(4), code: text(5) ?? "",
                                           projectID: text(6).flatMap(UUID.init), chatID: text(7), detail: text(8),
                                           occurrences: Int(sqlite3_column_int64(statement, 9)), firstSeen: date(10), lastSeen: date(11), diagnosis: diagnosis()))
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
            CREATE TABLE IF NOT EXISTS backlog_work_items (item_key TEXT PRIMARY KEY, project_id TEXT NOT NULL, source TEXT NOT NULL, section TEXT,
                title TEXT NOT NULL, content_hash TEXT NOT NULL, backlog_status TEXT NOT NULL, status_provenance TEXT NOT NULL, phase TEXT NOT NULL,
                attempt_count INTEGER NOT NULL DEFAULT 0, spec_json TEXT, user_decision_json TEXT, groomed_at REAL, updated_at REAL NOT NULL, orphaned_at REAL);
            CREATE INDEX IF NOT EXISTS backlog_work_items_project ON backlog_work_items(project_id);
            CREATE INDEX IF NOT EXISTS backlog_work_items_content ON backlog_work_items(project_id, content_hash);
            """)
        connection = opened
        return db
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
