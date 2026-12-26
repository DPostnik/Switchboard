import Foundation
import SQLite3
import Testing
@testable import AppCore

struct AutonomyLedgerTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let project = UUID()
    private func withLedger(_ body: (AutonomyLedger, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(AutonomyLedger.fileName)
        try await body(AutonomyLedger(file: file), file)
    }
    private func signal(_ detail: String, project: UUID?, severity: AutonomySeverity = .p2) -> AutonomySignal {
        AutonomySignal(kind: .turnFailed, severity: severity, code: "turn.failed", projectID: project, chatID: "chat", detail: detail)
    }

    @Test func theFilesArePrivateAndEveryCommitIsDurable() async throws {
        try await withLedger { ledger, file in
            try await ledger.record(signal("x", project: project), now: now)
            let pragmas = try await ledger.pragmasForTesting()
            #expect(pragmas.synchronous == 2 && pragmas.journalMode == "wal")
            func mode(_ path: String) throws -> Int? { try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int }
            #expect(try mode(file.deletingLastPathComponent().path) == 0o700)
            for suffix in ["", "-wal", "-shm"] { #expect(try mode(file.path + suffix) == 0o600, "\(suffix)") }
        }
    }

    @Test func aRepeatedProblemIsOneIncidentUntilItCloses() async throws {
        try await withLedger { ledger, file in
            let first = try await ledger.record(signal("Build failed in /tmp/a/b.swift, pid 4312", project: project), now: now)
            let again = try await ledger.record(signal("Build failed in /tmp/c/d.swift, pid 99", project: project, severity: .p1), now: now.addingTimeInterval(60))
            #expect(again.id == first.id && again.occurrences == 2 && again.severity == .p1 && again.firstSeen == now)
            #expect(try await ledger.record(signal("Build failed in /tmp/a/b.swift, pid 1", project: UUID()), now: now).id != first.id)
            #expect(try await ledger.transition(first.id, to: .ignored, now: now))
            // A closed incident stays closed, and the next occurrence opens a new one.
            #expect(try await !ledger.transition(first.id, to: .fixing, now: now))
            #expect(try await ledger.record(signal("Build failed in /tmp/a/b.swift, pid 1", project: project), now: now).id != first.id)
            // Another process finds the same state.
            let reopened = AutonomyLedger(file: file)
            #expect(try await reopened.incident(first.id)?.state == .ignored)
            #expect(try await reopened.open().count == 2)
        }
    }

    @Test func aDiagnosisIsAddedToALedgerOfAnOlderBuildAndGoesWithItsIncident() async throws {
        try await withLedger { ledger, file in
            let incident = try await ledger.record(signal("x", project: project), now: now)
            try await ledger.flush()
            func sql(_ text: String) {
                var db: OpaquePointer?
                #expect(sqlite3_open(file.path, &db) == SQLITE_OK && sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK)
                sqlite3_close(db)
            }
            sql("DROP TABLE incident_diagnoses")
            let current = AutonomyLedger(file: file)
            #expect(try await current.open().first?.diagnosis == nil)
            let diagnosis = AutonomyDiagnosis(outcome: .init(action: .fix, closeTail: true, rootCause: "C", targetFiles: ["a"]), agent: "codex", model: "m", date: now)
            // Only a running diagnosis can end, and only one runs per incident.
            #expect(try await !current.finishTriage(incident.id, diagnosis, now: now))
            #expect(try await current.beginTriage(incident.id, now: now))
            #expect(try await !current.beginTriage(incident.id, now: now))
            try await current.returnTriaging(now: now)
            #expect(try await !current.finishTriage(incident.id, diagnosis, now: now))
            let returned = try #require(try await current.incident(incident.id))
            #expect(returned.diagnosis == nil && returned.state == .detected)
            #expect(try await current.beginTriage(incident.id, now: now))
            #expect(try await current.finishTriage(incident.id, diagnosis, now: now))
            let diagnosed = try #require(try await current.open().first)
            #expect(diagnosed.diagnosis == diagnosis && diagnosed.state == .detected)
            // An action of a newer build waits for the user.
            sql(#"UPDATE incident_diagnoses SET outcome = replace(outcome, '"fix"', '"rewrite"')"#)
            #expect(try await current.incident(incident.id)?.diagnosis?.outcome.action == .quarantine)
            // Dismissed while the model was thinking.
            #expect(try await current.beginTriage(incident.id, now: now))
            #expect(try await current.transition(incident.id, to: .ignored, now: now))
            #expect(try await !current.finishTriage(incident.id, diagnosis, now: now))
            try await current.sweep(now: now.addingTimeInterval(AutonomyLedger.retention + 1))
            #expect(try await current.record(signal("x", project: project), now: now).diagnosis == nil)
            var db: OpaquePointer?, rows: OpaquePointer?
            defer { sqlite3_finalize(rows); sqlite3_close(db) }
            #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
            #expect(sqlite3_prepare_v2(db, "SELECT count(*) FROM incident_diagnoses", -1, &rows, nil) == SQLITE_OK && sqlite3_step(rows) == SQLITE_ROW)
            #expect(sqlite3_column_int(rows, 0) == 0)
        }
    }

    @Test func sweepDeletesOnlyOldClosedIncidents() async throws {
        try await withLedger { ledger, file in
            var ids: [AutonomyIncidentState: UUID] = [:]
            for state in AutonomyIncidentState.allCases {
                let incident = try await ledger.record(signal("problem \(state.rawValue)", project: project), now: now)
                ids[state] = incident.id
                if state != .detected { #expect(try await ledger.transition(incident.id, to: state, now: now)) }
            }
            // A state only a newer build knows waits for the user and is never swept.
            let newer = try await ledger.record(signal("newer", project: project), now: now)
            try await ledger.flush()
            var db: OpaquePointer?
            #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
            #expect(sqlite3_exec(db, "UPDATE incidents SET state = 'from_newer_build' WHERE id = '\(newer.id.uuidString)'", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)

            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.retention - 1))
            #expect(try await ledger.incident(#require(ids[.resolved])) != nil)
            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.retention * 100))
            for (state, id) in ids { #expect(try await (ledger.incident(id) == nil) == (state == .resolved || state == .ignored), "\(state)") }
            #expect(try await ledger.incident(newer.id)?.state == .quarantined)
            #expect(try await ledger.open().count == AutonomyIncidentState.allCases.count - 1)
        }
    }

    @Test func aSignalKeepsNoSecretAndNoTextWithoutAProject() {
        let secret = "sk-" + String(repeating: "a", count: 40)
        #expect(signal("key \(secret)", project: project).detail == "key [REDACTED]")
        #expect(signal(String(repeating: "x", count: 499) + " " + secret, project: project).detail?.contains("sk-") == false)
        let system = signal("private text", project: nil)
        #expect(system.detail == nil && system.metadataOnly)
    }

    @Test func aFingerprintIgnoresWhatChangesBetweenOccurrences() {
        let first = "Chat 5F0C1C9A-3B1E-4E0B-9C55-0A1B2C3D4E5F at 2026-12-26T10:00:01Z: /Users/a/Library/Application Support/x.log pid 77 0x7ffee4 commit 1a2b3c4d5e"
        let second = "Chat 6A0C1C9A-3B1E-4E0B-9C55-0A1B2C3D4E5F at 2026-12-27 11:12:13.5+01:00: /Users/b/Library/Application Support/y.log pid 81234 0x10 commit 9f8e7d6c5b"
        #expect(AutonomyFingerprint.normalize(first) == AutonomyFingerprint.normalize(second))
        #expect(AutonomyFingerprint.normalize("exit code 1") != AutonomyFingerprint.normalize("exit code 2"))
        #expect(AutonomyFingerprint.make(kind: .turnFailed, code: "a", detail: nil) != AutonomyFingerprint.make(kind: .turnFailed, code: "b", detail: nil))
    }

    @Test func warningsCountOnlyInsideTheWindow() {
        var buffer = AutonomyWarningRingBuffer()
        let events: [(key: String, at: TimeInterval)] = [("a", 0), ("a", 10), ("b", 10), ("a", 1805), ("a", 1806), ("a", 1807)]
        var bursts: [Bool] = []
        for event in events { bursts.append(buffer.record(event.key, at: now.addingTimeInterval(event.at))) }
        #expect(bursts == [false, false, false, false, true, false])
    }

    @Test func theBreakerOpensOnThreeFailuresAndStaysOpen() throws {
        var breaker = AutonomyCircuitBreaker()
        var opened: [Bool] = []
        for seconds: TimeInterval in [0, 800, 1000, 1100, 9000] { opened.append(breaker.recordFailure(at: now.addingTimeInterval(seconds))) }
        #expect(opened == [false, false, false, true, false])
        #expect(breaker.isOpen)
        #expect(try JSONDecoder().decode(AutonomyCircuitBreaker.self, from: JSONEncoder().encode(breaker)) == breaker)
        breaker.reset()
        #expect(!breaker.isOpen)
        #expect(ProjectAutonomyMode.allCases == ProjectAutonomyMode.allCases.sorted())
    }

    @Test func aDeploymentIsStoredOnceAndEndsOnce() async throws {
        try await withLedger { ledger, file in
            let incident = UUID()
            var first = AutonomyDeployment(bootNonce: "one", incidentID: incident, batchID: "batch", treeSHA: "tree", bundleSHA256: "hash", issued: now)
            try await ledger.recordDeployment(first)
            await #expect(throws: ClientFailure.self) { try await ledger.recordDeployment(first) }
            let second = AutonomyDeployment(bootNonce: "two", incidentID: nil, batchID: "batch", treeSHA: "tree", bundleSHA256: "hash", issued: now.addingTimeInterval(1))
            try await ledger.recordDeployment(second)
            #expect(try await ledger.finishDeployment("one", .rolledBack, now: now.addingTimeInterval(5)))
            #expect(try await !ledger.finishDeployment("one", .healthy, now: now))
            #expect(try await !ledger.finishDeployment("none", .healthy, now: now))
            first.state = .rolledBack; first.updated = now.addingTimeInterval(5)
            // Another process finds the same state.
            let other = AutonomyLedger(file: file)
            #expect(try await other.deployment("one") == first)
            #expect(try await other.deployments() == [second, first])
            #expect(try await other.deployment("none") == nil)
        }
    }

    @Test func aDamagedBreakerIsOpenUntilItIsReset() throws {
        let decode = { (json: String) in try JSONDecoder().decode(AutonomyCircuitBreaker.self, from: Data(json.utf8)) }
        for json in [#"{"failures":"none"}"#, #"{"failures":[],"openedAt":"soon"}"#, #"{"failures":[],"isCorrupt":3}"#, "{}", "[]", #""closed""#, "7"] {
            var breaker = try decode(json)
            #expect(breaker.isOpen && breaker.isCorrupt && breaker.openedAt != nil, "\(json)")
            #expect(try decode(String(decoding: JSONEncoder().encode(breaker), as: UTF8.self)) == breaker, "\(json)")
            breaker.reset()
            #expect(breaker == AutonomyCircuitBreaker() && !breaker.isOpen && !breaker.isCorrupt, "\(json)")
        }
        // Stored before the flag existed.
        #expect(try decode(#"{"failures":[]}"#) == AutonomyCircuitBreaker())
        #expect(try decode(#"{"failures":[],"openedAt":1}"#).isOpen)

        // The rest of the state stays readable, and the store learns that saving would lose a value.
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(SavedState())) as? [String: Any])
        json["autonomyCircuitBreaker"] = "damaged"
        let report = DowngradeReport(), decoder = JSONDecoder(); decoder.userInfo[SavedState.downgradeReportKey] = report
        let state = try decoder.decode(SavedState.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(state.autonomyCircuitBreaker?.isCorrupt == true && report.isLossy)
    }

    @Test func realLaunchAttemptsCountPerStepAndExpire() async throws {
        #expect(AutonomyLedger.antiSpinKey(planID: "PLAN", stepID: "Step") == "plan:step")
        try await withLedger { ledger, file in
            #expect(try await ledger.launchAttemptCount(planID: "plan", stepID: "one") == 0)
            #expect(try await ledger.recordRealLaunchAttempt(planID: "PLAN", stepID: "One", at: now) == 1)
            #expect(try await ledger.recordRealLaunchAttempt(planID: "plan", stepID: "one", at: now.addingTimeInterval(1)) == 2)
            try await ledger.recordRealLaunchAttempt(planID: "plan", stepID: "two", at: now)
            try await ledger.recordRealLaunchAttempt(planID: "plan-b", stepID: "one", at: now.addingTimeInterval(AutonomyLedger.retention))
            // The count survives a restart.
            let other = AutonomyLedger(file: file)
            #expect(try await other.launchAttemptCount(planID: "plan", stepID: "one") == 2)
            try await other.clearLaunchAttempts(planID: "Plan")
            #expect(try await other.launchAttemptCount(planID: "plan", stepID: "one") == 0)
            #expect(try await other.launchAttemptCount(planID: "plan", stepID: "two") == 0)
            #expect(try await other.launchAttemptCount(planID: "plan-b", stepID: "one") == 1)
            try await other.recordRealLaunchAttempt(planID: "plan", stepID: "one", at: now)
            try await other.sweep(now: now.addingTimeInterval(AutonomyLedger.retention + 1))
            #expect(try await other.launchAttemptCount(planID: "plan", stepID: "one") == 0)
            #expect(try await other.launchAttemptCount(planID: "plan-b", stepID: "one") == 1)
        }
    }
}
