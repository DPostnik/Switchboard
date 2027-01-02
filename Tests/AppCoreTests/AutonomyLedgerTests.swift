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

    private func event(_ key: String, _ kind: OverviewAutonomyEvent.Kind = .userDecision, attention: Bool = false, at date: Date, chat: String? = nil) -> OverviewAutonomyEvent {
        .init(episodeKey: key, kind: kind, tone: .warning, title: "Title " + key, detail: "Detail", projectID: project, chatID: chat, needsAttention: attention, createdAt: date)
    }

    @Test func anOverviewEventIsOneRowPerEpisode() async throws {
        try await withLedger { ledger, file in
            let first = try await ledger.recordOverviewEvent(event("a", attention: true, at: now, chat: "c1"))
            #expect(try await ledger.resolveOverviewEvent(episodeKey: "a", now: now))
            #expect(try await ledger.unresolvedAttentionOverviewEvents().isEmpty)
            #expect(try await !ledger.resolveOverviewEvent(episodeKey: "a", now: now))
            // The trouble came back: the same row is open again.
            let again = try await ledger.recordOverviewEvent(event("a", attention: true, at: now.addingTimeInterval(60), chat: "c2"))
            #expect(again.id == first.id && again.occurrences == 2 && again.isOpen && again.createdAt == now && again.updatedAt == now.addingTimeInterval(60))
            try await ledger.appendOverviewEventDetail(episodeKey: "a", "More")
            #expect(try await ledger.overviewEvent(episodeKey: "a")?.detail == "Detail\n\nMore")
            for index in 0..<35 { try await ledger.recordOverviewEvent(event("n\(index)", at: now.addingTimeInterval(100 + Double(index)))) }
            let recent = try await AutonomyLedger(file: file).recentOverviewEvents()
            #expect(recent.count == 30 && recent.first?.episodeKey == "n34" && !recent.contains { $0.episodeKey == "a" })
            // Open questions keep their chat however old they are.
            #expect(try await ledger.recentOverviewEventChatIDs() == ["c2"])
            #expect(try await ledger.resolveOverviewEvent(id: first.id, now: now))
            #expect(try await ledger.recentOverviewEventChatIDs().isEmpty)
        }
    }

    @Test func sweepKeepsOpenOverviewEvents() async throws {
        try await withLedger { ledger, _ in
            let old = now.addingTimeInterval(-31 * 86_400)
            for (key, attention) in [("open", true), ("resolved", true), ("told", false)] { try await ledger.recordOverviewEvent(event(key, attention: attention, at: old)) }
            for kind in [OverviewAutonomyEvent.Kind.manualLiveRequired, .batchFailure] { try await ledger.recordOverviewEvent(event(kind.rawValue, kind, attention: true, at: old)) }
            try await ledger.resolveOverviewEvent(episodeKey: "resolved", now: old)
            try await ledger.recordOverviewEvent(event("new", at: now))
            try await ledger.sweep(now: now)
            #expect(try await Set(ledger.recentOverviewEvents().map(\.episodeKey)) == ["open", "new", "manualLiveRequired", "batchFailure"])
            #expect(try await Set(ledger.unresolvedAttentionOverviewEvents().map(\.kind)) == [.userDecision, .manualLiveRequired, .batchFailure])
            #expect(OverviewAutonomyEvent.Kind.allCases.filter(\.isAttentionKind) == [.userDecision, .manualLiveRequired, .batchFailure])
        }
    }

    @Test func operationalEventsOfAnOlderBuildStopWaitingButStayRecent() async throws {
        try await withLedger { ledger, _ in
            let kinds: [OverviewAutonomyEvent.Kind] = [.queueBlocked, .routineFailed, .breakerOpened, .dailyLimit, .userDecision]
            for kind in kinds { try await ledger.recordOverviewEvent(event(kind.rawValue, kind, attention: true, at: now)) }
            // Also before the sweep of the next start.
            #expect(try await ledger.unresolvedAttentionOverviewEvents().map(\.kind) == [.userDecision])
            #expect(try await ledger.recentOverviewEvents().filter(\.isOpen).map(\.kind) == [.userDecision])
            try await ledger.sweep(now: now)
            let recent = try await ledger.recentOverviewEvents()
            #expect(Set(recent.map(\.kind)) == Set(kinds) && recent.filter(\.needsAttention).map(\.kind) == [.userDecision] && recent.allSatisfy { $0.resolvedAt == nil })
            #expect(try await ledger.unresolvedAttentionOverviewEvents().map(\.kind) == [.userDecision])
        }
    }

    @Test func overviewEventsJoinALedgerOfAnOlderBuildAndUnknownWordsOfANewerOne() async throws {
        try await withLedger { ledger, file in
            try await ledger.record(signal("x", project: project), now: now)
            func sql(_ text: String) {
                var db: OpaquePointer?
                #expect(sqlite3_open(file.path, &db) == SQLITE_OK && sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK, "\(text)")
                sqlite3_close(db)
            }
            sql("DROP TABLE overview_autonomy_events")
            let newer = AutonomyLedger(file: file)
            try await newer.recordOverviewEvent(event("a", at: now))
            #expect(try await newer.open().count == 1)
            sql("UPDATE overview_autonomy_events SET kind = 'later', tone = 'loud'")
            let read = try #require(try await newer.recentOverviewEvents().first)
            #expect(read.kind == .unknown && read.tone == .info && read.title == "Title a")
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

    // MARK: Backlog

    private func entry(_ title: String, _ tag: AutonomyBacklogStatus?, details: String = "text", section: String? = "Work", project: UUID? = nil) -> AutonomyBacklogSnapshotEntry {
        .init(itemKey: AutonomyBacklogKey.itemKey(projectID: project ?? self.project, source: "local", section: section, title: title), section: section, title: title,
              contentHash: AutonomyBacklogKey.contentHash(title: title, details: details), fileTag: tag)
    }
    private func item(_ entry: AutonomyBacklogSnapshotEntry, _ status: AutonomyBacklogStatus, _ provenance: AutonomyBacklogProvenance) -> AutonomyBacklogWorkItem {
        .init(itemKey: entry.itemKey, projectID: project, source: "local", section: entry.section, title: entry.title, contentHash: entry.contentHash,
              backlogStatus: status, statusProvenance: provenance, updatedAt: now)
    }

    @Test func aBacklogItemKeepsEverythingInALedgerOfAnOlderBuild() async throws {
        try await withLedger { ledger, file in
            try await ledger.record(signal("x", project: project), now: now)
            try await ledger.flush()
            // A ledger from before the backlog table.
            var db: OpaquePointer?
            #expect(sqlite3_open(file.path, &db) == SQLITE_OK && sqlite3_exec(db, "DROP TABLE backlog_work_items", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)
            let opened = AutonomyLedger(file: file)
            var full = item(entry("Fix", .ready), .ready, .userUI)
            full.phase = .groomed; full.attemptCount = 1; full.groomedAt = now
            full.spec = AutonomyTaskSpec(summary: "Fix it", predictedFiles: ["a.swift"], touchedModules: ["AppCore"], decisionQuestions: [.init(question: "How?", options: ["A", "B"], recommendation: "A")],
                                         keychainHints: [.init(service: "mail", reason: "test")], requiresDevEnvFiles: true, touchesProtectedPaths: true, effort: "heavy")
            full.userDecision = .init(status: .ready, note: "Go", decidedAt: now, provenance: .userUI)
            try await opened.upsertBacklogWorkItem(full)
            try await opened.upsertBacklogWorkItem(full)
            let again = AutonomyLedger(file: file)
            #expect(try await again.backlogWorkItem(key: full.itemKey) == full)
            #expect(try await again.backlogWorkItems(projectID: project) == [full])
            #expect(try await again.backlogWorkItems(projectID: UUID()).isEmpty)
            #expect(try await again.open().count == 1)
            // Values of a newer build confirm nothing.
            #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
            #expect(sqlite3_exec(db, "UPDATE backlog_work_items SET status_provenance = 'new', backlog_status = 'new', phase = 'new', spec_json = '{'", nil, nil, nil) == SQLITE_OK)
            sqlite3_close(db)
            let unknown = try #require(try await AutonomyLedger(file: file).backlogWorkItem(key: full.itemKey))
            #expect(unknown.statusProvenance == .fileTag && unknown.backlogStatus == .needsDecision && unknown.phase == .failed && unknown.spec == nil)
        }
    }

    @Test func aSnapshotStoresTagsAndNeverADecision() async throws {
        try await withLedger { ledger, _ in
            let chosen = entry("Chosen", .raw), tagged = entry("Tagged", .ready), untagged = entry("Untagged", nil), twin = entry("Twin", .raw)
            try await ledger.upsertBacklogWorkItem(item(chosen, .ready, .userUI))
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [chosen, tagged, untagged, twin, twin], now: now)
            #expect(try await ledger.backlogWorkItem(key: chosen.itemKey) == item(chosen, .ready, .userUI))
            #expect(try await ledger.backlogWorkItem(key: tagged.itemKey) == item(tagged, .ready, .fileTag))
            for entry in [untagged, twin] { #expect(try await ledger.backlogWorkItem(key: entry.itemKey) == nil) }
            // New tags and content reach only the rows that came from the file.
            let edited = [entry("Chosen", .deferred, details: "new"), entry("Tagged", .deferred, details: "new")]
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: edited, now: now)
            #expect(try await ledger.backlogWorkItem(key: chosen.itemKey) == item(chosen, .ready, .userUI))
            #expect(try await ledger.backlogWorkItem(key: tagged.itemKey) == item(edited[1], .deferred, .fileTag))
        }
    }

    private func evaluation(_ status: AutonomyBacklogStatus, _ provenance: AutonomyBacklogProvenance) -> AutonomyBacklogGroomer.Evaluation {
        .init(spec: .init(summary: "S", predictedFiles: ["a.swift"]), status: status, provenance: provenance)
    }

    @Test func aGroomedItemKeepsItsResultUntilItsContentChanges() async throws {
        for (status, provenance) in [(AutonomyBacklogStatus.needsDecision, AutonomyBacklogProvenance.fileTag), (.ready, .groomerReady)] {
            try await withLedger { ledger, _ in
                let raw = entry("Fix", .raw), edited = entry("Fix", .raw, details: "new")
                func reconcile(_ entry: AutonomyBacklogSnapshotEntry) async throws -> AutonomyBacklogWorkItem? {
                    try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [entry], now: now)
                    return try await ledger.backlogWorkItem(key: entry.itemKey)
                }
                _ = try await reconcile(raw)
                #expect(try await !ledger.beginBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: edited.contentHash, now: now))
                #expect(try await ledger.beginBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: raw.contentHash, now: now))
                #expect(try await !ledger.beginBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: raw.contentHash, now: now))
                #expect(try await reconcile(raw)?.phase == .grooming)
                #expect(try await ledger.finishBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: raw.contentHash, evaluation: evaluation(status, provenance), now: now))
                var groomed = item(raw, status, provenance)
                groomed.phase = .groomed; groomed.groomedAt = now; groomed.spec = evaluation(status, provenance).spec
                #expect(try await reconcile(raw) == groomed)
                #expect(try await !ledger.beginBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: raw.contentHash, now: now))
                #expect(try await reconcile(edited) == item(edited, .raw, .fileTag))
                // A result about the old content comes too late.
                #expect(try await ledger.beginBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: edited.contentHash, now: now))
                #expect(try await !ledger.finishBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: raw.contentHash, evaluation: evaluation(status, provenance), now: now))
            }
        }
    }

    @Test func twoFailedGroomingsEndTheAttemptsAndAnInterruptionIsNone() async throws {
        try await withLedger { ledger, _ in
            let raw = entry("Fix", .raw), edited = entry("Fix", .raw, details: "new")
            func begin(_ entry: AutonomyBacklogSnapshotEntry) async throws -> Bool { try await ledger.beginBacklogGrooming(itemKey: entry.itemKey, expectedContentHash: entry.contentHash, now: now) }
            func fail() async throws -> Bool { try await ledger.failBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: raw.contentHash, now: now) }
            func state() async throws -> [String] { try await ledger.backlogWorkItem(key: raw.itemKey).map { [$0.phase.rawValue, "\($0.attemptCount)"] } ?? [] }
            func reconcile(_ entry: AutonomyBacklogSnapshotEntry) async throws { try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [entry], now: now) }
            try await reconcile(raw)
            #expect(try await !fail())
            #expect(try await begin(raw))
            try await ledger.returnGrooming(now: now)
            #expect(try await state() == ["pending", "0"])
            #expect(try await begin(raw))
            #expect(try await fail())
            #expect(try await state() == ["pending", "1"])
            #expect(try await begin(raw))
            #expect(try await fail())
            try await ledger.returnGrooming(now: now)
            try await reconcile(raw)
            #expect(try await state() == ["failed", "2"])
            #expect(try await !begin(raw))
            try await reconcile(edited)
            #expect(try await state() == ["pending", "0"])
            #expect(try await begin(edited))
        }
    }

    @Test func groomingNeverTouchesWhatTheUserOrTheFileDecided() async throws {
        try await withLedger { ledger, _ in
            let raw = entry("Fix", .raw)
            func reconcile(_ entry: AutonomyBacklogSnapshotEntry) async throws { try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [entry], now: now) }
            func begin() async throws -> Bool { try await ledger.beginBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: raw.contentHash, now: now) }
            func finish() async throws -> Bool {
                try await ledger.finishBacklogGrooming(itemKey: raw.itemKey, expectedContentHash: raw.contentHash, evaluation: evaluation(.ready, .groomerReady), now: now)
            }
            for (status, provenance) in [(AutonomyBacklogStatus.raw, AutonomyBacklogProvenance.userUI), (.deferred, .fileTag), (.waitingExternal, .fileTag), (.needsDecision, .fileTag), (.ready, .fileTag)] {
                try await ledger.upsertBacklogWorkItem(item(raw, status, provenance))
                #expect(try await !begin(), "\(status)")
            }
            // The user decides while the request runs.
            try await ledger.upsertBacklogWorkItem(item(raw, .raw, .fileTag))
            #expect(try await begin())
            var decided = item(raw, .deferred, .userUI); decided.phase = .grooming
            try await ledger.upsertBacklogWorkItem(decided)
            #expect(try await !finish())
            #expect(try await ledger.backlogWorkItem(key: raw.itemKey) == decided)
            // The file gets another tag while the request runs, and later the old one again.
            try await ledger.upsertBacklogWorkItem(item(raw, .raw, .fileTag))
            #expect(try await begin())
            try await reconcile(entry("Fix", .deferred))
            #expect(try await !finish())
            #expect(try await ledger.backlogWorkItem(key: raw.itemKey)?.backlogStatus == .deferred)
            try await reconcile(raw)
            #expect(try await begin())
            // An item that left its file is not groomed.
            try await ledger.returnGrooming(now: now)
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [], now: now)
            #expect(try await !begin())
        }
    }

    /// The content hash holds the title too, so a new key with the old hash needs a title that differs only in a status tag.
    @Test func aRenamedItemKeepsItsDecisionOnlyWhenItIsUnique() async throws {
        let old = entry("Fix [raw] login", .raw), new = entry("Fix login", .raw)
        #expect(old.itemKey != new.itemKey && old.contentHash == new.contentHash)
        try await withLedger { ledger, _ in
            try await ledger.upsertBacklogWorkItem(item(old, .ready, .userUI))
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [new], now: now)
            let moved = try #require(try await ledger.backlogWorkItem(key: new.itemKey))
            #expect(moved.statusProvenance == .userUI && moved.backlogStatus == .ready && moved.title == "Fix login")
            #expect(try await ledger.backlogWorkItem(key: old.itemKey) == nil)
            #expect(try await ledger.backlogWorkItems(projectID: project).count == 1)
        }
        let second = entry("Fix  [deferred] login [raw]", .raw)
        #expect(second.contentHash == new.contentHash)
        let elsewhere = entry("Fix login", .raw, section: "Other"), otherContent = entry("Fix login", .raw, details: "different")
        // Two new items, a second old one, another section, another content, another source.
        for (olds, news, source) in [([old], [new, second], "local"), ([old, second], [new], "local"), ([old], [elsewhere], "local"), ([old], [otherContent], "local"), ([old], [new], "hub")] {
            try await withLedger { ledger, _ in
                for old in olds { try await ledger.upsertBacklogWorkItem(item(old, .ready, .userUI)) }
                try await ledger.reconcileBacklogSnapshot(projectID: project, source: source, items: news, now: now)
                for new in news { #expect(try await ledger.backlogWorkItem(key: new.itemKey)?.statusProvenance == .fileTag) }
                #expect(try await ledger.backlogWorkItem(key: old.itemKey)?.statusProvenance == .userUI)
            }
        }
    }

    @Test func aVanishedItemIsKeptForSevenDays() async throws {
        try await withLedger { ledger, _ in
            let gone = entry("Gone", .raw), back = entry("Back", .raw), stays = entry("Stays", .raw), day: TimeInterval = 86_400
            for entry in [gone, back, stays] { try await ledger.upsertBacklogWorkItem(item(entry, .deferred, .userUI)) }
            func reconcile(_ items: [AutonomyBacklogSnapshotEntry], day number: Double) async throws {
                try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: items, now: now.addingTimeInterval(number * day))
            }
            try await reconcile([stays], day: 0)
            #expect(try await ledger.backlogWorkItems(projectID: project).map(\.title) == ["Stays"])
            // The first day counts, and an item that came back waits no more.
            try await reconcile([stays, back], day: 5)
            try await ledger.sweep(now: now.addingTimeInterval(7 * day))
            #expect(try await ledger.backlogWorkItem(key: gone.itemKey) != nil)
            try await ledger.sweep(now: now.addingTimeInterval(7 * day + 1))
            #expect(try await ledger.backlogWorkItem(key: gone.itemKey) == nil)
            #expect(try await ledger.backlogWorkItems(projectID: project).map(\.title).sorted() == ["Back", "Stays"])
        }
    }

    // MARK: Backlog runs

    private func run(_ entry: AutonomyBacklogSnapshotEntry, at offset: Double = 0) -> AutonomyBacklogRun {
        .init(itemKey: entry.itemKey, projectID: project, contentHash: entry.contentHash, baseBranch: "main", baseSHA: "base", createdAt: now.addingTimeInterval(offset))
    }
    private func sql(_ file: URL, _ text: String) {
        var db: OpaquePointer?
        #expect(sqlite3_open(file.path, &db) == SQLITE_OK && sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK, "\(String(cString: sqlite3_errmsg(db)))")
        sqlite3_close(db)
    }

    @Test func aRepairNeedsAnOpenIncidentAndNoItem() async throws {
        try await withLedger { ledger, _ in
            let incident = try await ledger.record(signal("x", project: project, severity: .p0), now: now)
            let first = AutonomyBacklogRun(incident: incident, projectID: project, createdAt: now), second = AutonomyBacklogRun(incident: incident, projectID: project, createdAt: now)
            #expect(first.source == .incident(incidentID: incident.id, severity: .p0) && first.source.isSeriousIncident && first.itemKey == AutonomyBacklogRun.incidentItemKey(incident.id))
            var foreign = first
            foreign.itemKey = "k"
            #expect(try await ledger.claimBacklogRun(foreign) == .notConfirmed)
            #expect(try await ledger.claimBacklogRun(first) == .claimed)
            #expect(try await ledger.claimBacklogRun(second) != .claimed)
            #expect(try await ledger.backlogRun(first.runID)?.source == first.source)
            var stopped = first
            stopped.state = .quarantined
            #expect(try await ledger.updateBacklogRun(stopped, from: .queued))
            #expect(try await ledger.replaceBacklogRun(first.runID, with: second) == .claimed)
            #expect(try await ledger.backlogRun(first.runID)?.state == .superseded)
            var published = second
            published.state = .published
            #expect(try await ledger.updateBacklogRun(published, from: .queued))
            #expect(try await ledger.completedBacklogOutcome(itemKey: second.itemKey, contentHash: second.contentHash) == nil)
            try await ledger.transition(incident.id, to: .resolved)
            #expect(try await ledger.claimBacklogRun(AutonomyBacklogRun(incident: incident, projectID: project, createdAt: now)) == .notConfirmed)
        }
    }

    @Test func rowsOfOlderBuildsAreBacklogRuns() throws {
        let old = run(entry("Fix", .ready))
        var row = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        row["runSource"] = nil
        let decoded = try JSONDecoder().decode(AutonomyBacklogRun.self, from: JSONSerialization.data(withJSONObject: row))
        #expect(decoded.runSource == nil && decoded.source == .backlog(itemKey: old.itemKey, contentHash: old.contentHash) && !decoded.source.isIncident)
    }

    @Test func aDeploymentKnowsWhatItIsFor() {
        func deployment(_ incidentID: UUID?, _ item: String?) -> AutonomyDeployment {
            .init(bootNonce: "n", incidentID: incidentID, batchID: "b", treeSHA: "t", bundleSHA256: "h", issued: now, backlogItemKey: item)
        }
        let id = UUID(), item = deployment(nil, "k"), repair = deployment(id, nil), back = deployment(nil, nil)
        #expect([item, repair, back].map(\.isBacklogDeployment) == [true, false, false] && [item, repair, back].map(\.isIncidentDeployment) == [false, true, false])
        #expect([item, repair, back].map(\.isForwardDeployment) == [true, true, false] && [item, repair, back].map(\.isRollbackDeployment) == [false, false, true])
        #expect([item, repair, back].map(\.deploymentKey) == ["k", AutonomyBacklogRun.incidentItemKey(id), "rollback:n"])
    }

    @Test func onlyAnItemThatTheUserConfirmedIsClaimed() async throws {
        try await withLedger { ledger, _ in
            let fix = entry("Fix", .ready), edited = entry("Fix", .ready, details: "new")
            #expect(try await ledger.claimBacklogRun(run(fix)) == .notConfirmed)
            for (status, provenance) in [(AutonomyBacklogStatus.ready, AutonomyBacklogProvenance.groomerReady), (.ready, .fileTag), (.deferred, .userUI), (.needsDecision, .userCoordinatorTurn)] {
                try await ledger.upsertBacklogWorkItem(item(fix, status, provenance))
                #expect(try await ledger.claimBacklogRun(run(fix)) == .notConfirmed, "\(status) \(provenance)")
            }
            try await ledger.upsertBacklogWorkItem(item(fix, .ready, .userCoordinatorTurn))
            #expect(try await ledger.claimBacklogRun(run(edited)) == .notConfirmed)
            // The item left its file.
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [], now: now)
            #expect(try await ledger.claimBacklogRun(run(fix)) == .notConfirmed)
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [fix], now: now)
            #expect(try await ledger.claimBacklogRun(run(fix)) == .claimed)
        }
    }

    @Test func onlyTheExactContentThatTheHubWasAskedForKeepsAConfirmation() async throws {
        let old = entry("Fix", .needsDecision), applied = entry("Fix", .ready, details: "text Use A"), drifted = entry("Fix", .ready, details: "other")
        func decided(_ provenance: AutonomyBacklogProvenance) -> AutonomyBacklogWorkItem {
            var row = item(old, .ready, provenance)
            row.userDecision = .init(status: .ready, decidedAt: now, provenance: .userUI, pendingAppliedContentHash: applied.contentHash)
            return row
        }
        try await withLedger { ledger, _ in
            try await ledger.upsertBacklogWorkItem(decided(.fileTag))
            #expect(try await ledger.claimBacklogRun(run(applied)) == .notConfirmed)
            try await ledger.upsertBacklogWorkItem(decided(.userUI))
            #expect(try await ledger.claimBacklogRun(run(drifted)) == .notConfirmed)
            // Before the next look at the file.
            #expect(try await ledger.claimBacklogRun(run(applied)) == .claimed)
        }
        // The tag of the file must agree with the decision, or be missing.
        for (tag, advances) in [(AutonomyBacklogStatus?.none, true), (.ready, true), (.needsDecision, false), (.deferred, false)] {
            try await withLedger { ledger, _ in
                try await ledger.upsertBacklogWorkItem(decided(.userUI))
                try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [entry("Fix", tag, details: "text Use A")], now: now)
                let row = try #require(try await ledger.backlogWorkItem(key: old.itemKey))
                #expect(row.contentHash == (advances ? applied : old).contentHash && (row.userDecision?.pendingAppliedContentHash == nil) == advances, "\(String(describing: tag))")
            }
        }
    }

    @Test func anItemHasOneRunWhateverItsContent() async throws {
        try await withLedger { ledger, file in
            let fix = entry("Fix", .ready), edited = entry("Fix", .ready, details: "new")
            try await ledger.upsertBacklogWorkItem(item(fix, .ready, .userUI))
            var first = run(fix)
            #expect(try await ledger.claimBacklogRun(first) == .claimed)
            #expect(try await ledger.claimBacklogRun(run(fix)) == .alreadyActive)
            try await ledger.upsertBacklogWorkItem(item(edited, .ready, .userUI))
            // No waiting or stopped state frees the item, nor does a state of a newer build.
            for state in AutonomyBacklogExecutionState.allCases where !state.releasesItem && !state.completesContent {
                let old = first.state
                first.state = state
                #expect(try await ledger.updateBacklogRun(first, from: old, now: now))
                #expect(try await ledger.claimBacklogRun(run(edited)) == .alreadyActive, "\(state)")
            }
            sql(file, "UPDATE backlog_executions SET state = 'refining'")
            #expect(try await ledger.claimBacklogRun(run(edited)) == .alreadyActive)
            let unknown = try #require(try await ledger.backlogRun(first.runID))
            #expect(unknown.state == .quarantined && unknown.quarantineReason == .unknown)
            // The index holds without the check before it.
            var db: OpaquePointer?
            #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
            #expect(sqlite3_exec(db, "INSERT INTO backlog_executions SELECT 'other', item_key, project_id, 'h', 0, 'queued', 0, '{}' FROM backlog_executions", nil, nil, nil) == SQLITE_CONSTRAINT)
            sqlite3_close(db)
        }
    }

    @Test func aHandedOffRunFreesItsItemAlsoWithTheIndexOfAnOlderBuild() async throws {
        let state = AutonomyBacklogExecutionState.handedOffToUser
        #expect(state.releasesItem && state.completesContent && !state.isRetryable && !state.holdsLiveSlot && !state.holdsDeploymentLane && !state.isPastPointOfNoReturn)
        try await withLedger { ledger, file in
            let fix = entry("Fix", .ready), edited = entry("Fix", .ready, details: "new")
            try await ledger.upsertBacklogWorkItem(item(fix, .ready, .userUI))
            var first = run(fix)
            #expect(try await ledger.claimBacklogRun(first) == .claimed)
            sql(file, """
                DROP INDEX backlog_executions_item_active_unique;
                CREATE UNIQUE INDEX backlog_executions_item_active_unique ON backlog_executions(item_key) WHERE state NOT IN ('published', 'mergedByUser', 'dismissed', 'superseded')
                """)
            let current = AutonomyLedger(file: file)
            first.state = .handedOffToUser; first.handedOffChatID = "mine"; first.clonePath = "/tmp/clone"
            #expect(try await current.updateBacklogRun(first, from: .queued, now: now))
            #expect(try await current.backlogRun(first.runID)?.handedOffChatID == "mine")
            #expect(try await current.handedOffClonePaths() == ["/tmp/clone"])
            #expect(try await current.activeBacklogRuns().isEmpty)
            #expect(try await current.claimBacklogRun(run(fix)) == .alreadyCompleted)
            try await current.upsertBacklogWorkItem(item(edited, .ready, .userUI))
            #expect(try await current.claimBacklogRun(run(edited)) == .claimed)
            // Opening it again keeps the index, which still allows only one active run.
            #expect(try await AutonomyLedger(file: file).claimBacklogRun(run(edited)) == .alreadyActive)
        }
    }

    @Test func aRunSurvivesARestartAndChangesOnlyFromTheExpectedState() async throws {
        try await withLedger { ledger, file in
            let fix = entry("Fix", .ready)
            try await ledger.upsertBacklogWorkItem(item(fix, .ready, .userUI))
            var stored = run(fix)
            #expect(try await ledger.claimBacklogRun(stored) == .claimed)
            stored.state = .running; stored.clonePath = "/tmp/clone"; stored.branch = "b"; stored.chatID = "chat"; stored.connection = .appClaude
            stored.candidateTree = "tree"; stored.changelogFragmentPath = "changelog.d/e4-a.md"; stored.quarantineReason = .testsFailed; stored.deliveryMode = .fullCycle
            stored.isSupersededContent = true; stored.suppressHostClose = true; stored.cleanQuitRequested = true; stored.expectedPublishedCommit = "c"
            stored.actualChangedFiles = ["a.swift"]; stored.actualTouchedModules = ["AppCore"]; stored.batchID = "batch"; stored.bootNonce = "nonce"
            stored.bundleSHA256 = "sha"; stored.healthyAt = now; stored.soakStartedAt = now; stored.publishedCommit = "p"; stored.failureAttributed = true
            #expect(try await !ledger.updateBacklogRun(stored, from: .preparing, now: now))
            #expect(try await ledger.updateBacklogRun(stored, from: .queued, now: now.addingTimeInterval(5)))
            stored.updatedAt = now.addingTimeInterval(5)
            #expect(try await AutonomyLedger(file: file).backlogRun(stored.runID) == stored)
            #expect(try await AutonomyLedger(file: file).activeBacklogRuns() == [stored])
            #expect(try await ledger.backlogRun(UUID()) == nil)
            // A damaged run still blocks its item, and the user can put it away.
            sql(file, "UPDATE backlog_executions SET run_json = '{'")
            var damaged = try #require(try await ledger.activeBacklogRuns().first)
            #expect(damaged.runID == stored.runID && damaged.itemKey == fix.itemKey && damaged.contentHash == fix.contentHash && damaged.state == .quarantined && damaged.quarantineReason == .unknown)
            damaged.state = .dismissed
            #expect(try await ledger.updateBacklogRun(damaged, from: .quarantined, now: now))
            #expect(try await !ledger.updateBacklogRun(stored, from: .dismissed, now: now))
            #expect(try await ledger.activeBacklogRuns().isEmpty)
        }
    }

    @Test func aFinishedContentNeverRunsAgainEvenAfterTheSweep() async throws {
        for outcome in AutonomyBacklogExecutionState.allCases where outcome.completesContent {
            try await withLedger { ledger, file in
                let fix = entry("Fix", .ready), edited = entry("Fix", .ready, details: "new")
                try await ledger.upsertBacklogWorkItem(item(fix, .ready, .userUI))
                var done = run(fix)
                #expect(try await ledger.claimBacklogRun(done) == .claimed)
                #expect(try await ledger.completedBacklogOutcome(itemKey: fix.itemKey, contentHash: fix.contentHash) == nil)
                done.state = outcome
                #expect(try await ledger.updateBacklogRun(done, from: .queued, now: now))
                #expect(try await ledger.completedBacklogOutcome(itemKey: fix.itemKey, contentHash: fix.contentHash) == outcome)
                if outcome == .publishedClosePending {
                    #expect(try await ledger.claimBacklogRun(run(fix)) == .alreadyActive)
                    done.state = .published
                    #expect(try await ledger.updateBacklogRun(done, from: .publishedClosePending, now: now))
                }
                try await ledger.sweep(now: now.addingTimeInterval(10 * AutonomyLedger.retention))
                let later = AutonomyLedger(file: file)
                #expect(try await later.backlogRun(done.runID) == nil)
                #expect(try await later.claimBacklogRun(run(fix)) == .alreadyCompleted, "\(outcome)")
                // New content that the user confirmed is new work.
                try await later.upsertBacklogWorkItem(item(edited, .ready, .userUI))
                #expect(try await later.claimBacklogRun(run(edited)) == .claimed)
            }
        }
    }

    @Test func aCancelledRunWaitsForTheUsersRetryWithNewAttempts() async throws {
        try await withLedger { ledger, _ in
            let fix = entry("Fix", .ready), edited = entry("Fix", .ready, details: "new")
            try await ledger.upsertBacklogWorkItem(item(fix, .ready, .userUI))
            var first = run(fix)
            #expect(try await ledger.claimBacklogRun(first) == .claimed)
            #expect(try await ledger.recordBacklogAttempt(first, at: now) == 1)
            #expect(try await ledger.recordBacklogAttempt(first, at: now) == 2)
            first.state = .running
            #expect(try await ledger.updateBacklogRun(first, from: .queued, now: now))
            #expect(try await ledger.replaceBacklogRun(first.runID, with: run(fix)) == .notReplaceable)
            first.state = .cancelled
            #expect(try await ledger.updateBacklogRun(first, from: .running, now: now))
            try await ledger.sweep(now: now.addingTimeInterval(10 * AutonomyLedger.retention))
            #expect(try await ledger.claimBacklogRun(run(fix)) == .alreadyActive)
            #expect(try await !AutonomyAntiSpinPolicy.allows(attempts: ledger.backlogAttemptCount(first)))
            // A retry that may not start leaves everything as it is.
            #expect(try await ledger.replaceBacklogRun(first.runID, with: run(edited)) == .notConfirmed)
            #expect(try await ledger.backlogRun(first.runID)?.state == .cancelled)

            let second = run(fix, at: 1)
            #expect(try await ledger.replaceBacklogRun(first.runID, with: second) == .claimed)
            var retried = try #require(try await ledger.backlogRun(second.runID))
            #expect(retried.epoch == 1 && retried.state == .queued)
            #expect(try await ledger.backlogAttemptCount(retried) == 0)
            #expect(try await ledger.backlogAttemptCount(first) == 2)
            #expect(try await ledger.backlogRun(first.runID)?.state == .superseded)
            #expect(try await ledger.activeBacklogRuns().map(\.runID) == [second.runID])
            // Edited and confirmed again: the epoch still grows, so going back to old content brings no old attempts back.
            retried.state = .branchReady; retried.isSupersededContent = true
            #expect(try await ledger.updateBacklogRun(retried, from: .queued, now: now))
            try await ledger.upsertBacklogWorkItem(item(edited, .ready, .userUI))
            let third = run(edited, at: 2)
            #expect(try await ledger.replaceBacklogRun(second.runID, with: third) == .claimed)
            #expect(try await ledger.backlogRun(third.runID)?.epoch == 2)
            #expect(try await ledger.replaceBacklogRun(first.runID, with: run(edited)) == .notReplaceable)
        }
    }

    @Test func attemptsOfAPlanAndOfAnItemStayApart() async throws {
        try await withLedger { ledger, _ in
            let known = run(entry("Fix", .ready))
            try await ledger.recordBacklogAttempt(known, at: now)
            for plan in ["backlog", "backlog/" + known.itemKey] { try await ledger.clearLaunchAttempts(planID: plan) }
            #expect(try await ledger.backlogAttemptCount(known) == 1)
            // Without a run that waits, old attempts go.
            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.retention + 1))
            #expect(try await ledger.backlogAttemptCount(known) == 0)
        }
    }

    @Test func aRenamedItemKeepsItsRunAndWhatItCompleted() async throws {
        let old = entry("Fix [raw] login", .ready), new = entry("Fix login", .ready)
        #expect(old.itemKey != new.itemKey && old.contentHash == new.contentHash)
        try await withLedger { ledger, _ in
            try await ledger.upsertBacklogWorkItem(item(old, .ready, .userUI))
            var known = run(old)
            #expect(try await ledger.claimBacklogRun(known) == .claimed)
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [new], now: now)
            #expect(try await ledger.claimBacklogRun(run(new)) == .alreadyActive)
            // Its worker still has the run with the old key.
            known.state = .mergedByUser
            #expect(try await ledger.updateBacklogRun(known, from: .queued, now: now))
            #expect(try await ledger.claimBacklogRun(run(new)) == .alreadyCompleted)
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [old], now: now)
            #expect(try await ledger.claimBacklogRun(run(old)) == .alreadyCompleted)
        }
    }

    /// The tables, writes and reads of the build before backlog runs (E3.4), as that build has them.
    @Test func aLedgerMovesBetweenThisBuildAndTheOneBeforeBacklogRuns() async throws {
        let oldTables = """
            CREATE TABLE IF NOT EXISTS deployments (boot_nonce TEXT PRIMARY KEY, incident TEXT, batch_id TEXT NOT NULL, tree_sha TEXT NOT NULL,
                bundle_sha256 TEXT NOT NULL, state TEXT NOT NULL, issued REAL NOT NULL, updated REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS launch_attempts (key TEXT PRIMARY KEY, attempts INTEGER NOT NULL, last_attempt REAL NOT NULL);
            CREATE TABLE IF NOT EXISTS backlog_work_items (item_key TEXT PRIMARY KEY, project_id TEXT NOT NULL, source TEXT NOT NULL, section TEXT,
                title TEXT NOT NULL, content_hash TEXT NOT NULL, backlog_status TEXT NOT NULL, status_provenance TEXT NOT NULL, phase TEXT NOT NULL,
                attempt_count INTEGER NOT NULL DEFAULT 0, spec_json TEXT, user_decision_json TEXT, groomed_at REAL, updated_at REAL NOT NULL, orphaned_at REAL);
            """
        func oldDeployment(_ nonce: String, _ issued: Date) -> String {
            """
            INSERT INTO deployments (boot_nonce, incident, batch_id, tree_sha, bundle_sha256, state, issued, updated)
            VALUES ('\(nonce)', NULL, 'batch', 'tree', 'hash', 'restartIssued', \(issued.timeIntervalSince1970), \(issued.timeIntervalSince1970));
            """
        }
        func deployment(_ nonce: String, _ issued: Date, item: String? = nil) -> AutonomyDeployment {
            .init(bootNonce: nonce, incidentID: nil, batchID: "batch", treeSHA: "tree", bundleSHA256: "hash", issued: issued, backlogItemKey: item)
        }
        try await withLedger { ledger, file in
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            sql(file, oldTables + oldDeployment("old", now))
            let fix = entry("Fix", .ready), done = entry("Done", .ready)
            #expect(try await ledger.deployment("old") == deployment("old", now))
            try await ledger.recordDeployment(deployment("new", now.addingTimeInterval(1), item: fix.itemKey))
            for entry in [fix, done] { try await ledger.upsertBacklogWorkItem(item(entry, .ready, .userUI)) }
            let working = run(fix); var finished = run(done)
            for run in [working, finished] { #expect(try await ledger.claimBacklogRun(run) == .claimed) }
            finished.state = .published
            #expect(try await ledger.updateBacklogRun(finished, from: .queued, now: now))
            try await ledger.flush()

            // The older build opens the file, stores and ends a restart, and sweeps.
            sql(file, oldTables + oldDeployment("downgraded", now.addingTimeInterval(2)) + """
                UPDATE deployments SET state = 'healthy', updated = 0 WHERE boot_nonce = 'new' AND state = 'restartIssued';
                SELECT boot_nonce, incident, batch_id, tree_sha, bundle_sha256, state, issued, updated FROM deployments;
                DELETE FROM launch_attempts WHERE last_attempt < 9e9;
                """)
            let again = AutonomyLedger(file: file)
            #expect(try await again.deployments().map(\.bootNonce) == ["downgraded", "new", "old"])
            #expect(try await again.deployments().map(\.backlogItemKey) == [nil, fix.itemKey, nil])
            #expect(try await again.deployment("new")?.state == .healthy)
            #expect(try await again.activeBacklogRuns() == [working])
            #expect(try await again.claimBacklogRun(run(done)) == .alreadyCompleted)
        }
    }

    @Test func aTagInTheFileNeverReplacesADecisionOfTheUser() {
        let entry = entry("Fix", nil)
        func status(_ tag: AutonomyBacklogStatus?, _ known: (AutonomyBacklogStatus, AutonomyBacklogProvenance)? = nil, hash: String? = nil, checked: Bool = false) -> AutonomyBacklogStatus? {
            AutonomyBacklogWorkItem.effectiveStatus(fileTag: tag, fileChecked: checked, currentContentHash: hash ?? entry.contentHash, ledgerItem: known.map { item(entry, $0.0, $0.1) })
        }
        for provenance in [AutonomyBacklogProvenance.userUI, .userCoordinatorTurn] {
            #expect(status(.ready, (.ready, provenance)) == .ready && status(.ready, (.ready, provenance), hash: "edited") == .needsDecision)
            #expect(status(.ready, (.deferred, provenance)) == .needsDecision)
            #expect(status(.needsDecision, (.ready, provenance)) == .ready && status(.needsDecision, (.ready, provenance), hash: "edited") == .needsDecision)
            #expect(status(.raw, (.ready, provenance)) == .ready && status(.raw, (.ready, provenance), hash: "edited") == .raw)
            #expect(status(nil, (.ready, provenance)) == .ready && status(nil, (.ready, provenance), hash: "edited") == nil)
        }
        for provenance in [AutonomyBacklogProvenance.groomerReady, .fileTag] {
            #expect(status(.ready, (.ready, provenance)) == .needsDecision && status(.raw, (.ready, provenance)) == .needsDecision)
            #expect(status(.needsDecision, (.ready, provenance)) == .needsDecision && status(nil, (.ready, provenance)) == nil)
            #expect(status(.raw, (.waitingExternal, provenance)) == .waitingExternal)
        }
        #expect(status(.ready) == .needsDecision && status(.needsDecision) == .needsDecision && status(.raw) == .raw && status(nil) == nil)
        for tag in [AutonomyBacklogStatus.deferred, .waitingExternal] { #expect(status(tag, (.ready, .userUI)) == tag) }
        for tag in AutonomyBacklogStatus.allCases { #expect(status(tag, (.ready, .userUI), checked: true) == nil) }
        #expect(AutonomyBacklogWorkItem.effectiveStatus(fileTag: .ready, fileChecked: false, currentContentHash: nil, ledgerItem: item(entry, .ready, .userUI)) == .ready)
    }

    @Test func backlogKeysMatchThePythonWriter() throws {
        let texts = ["", "Fix login", "  Задача\u{A0}\tОДИН \n два ", "ΟΔΟΣ ΣΑΣ Σ Α.Σ", "İstanbul STRASSE ẞ", "a\u{1C}b\u{2028}c\u{85}d", "e\u{301}É 👩‍💻", "[RAW] x[Needs_Decision]y [ready][deferred]",
                     "[raws] [ſ] [waiting external] [WAITING_EXTERNAL]", "[deferred"]
        let script = """
            import importlib.util, json, sys
            spec = importlib.util.spec_from_file_location("backlog", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
            texts, project = json.load(sys.stdin.buffer)
            print(json.dumps([[m.compute_item_key(project, " Local ", t, t), m.compute_content_hash(t, u), m._length_prefixed_hash([t, u])] for t in texts for u in texts]))
            """
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", "-c", script, repository.appendingPathComponent("ChatDirectoryRuntime/backlog.py").path]
        process.standardInput = input; process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: [texts, project.uuidString]))
        try input.fileHandleForWriting.close()
        let python = try JSONDecoder().decode([[String]].self, from: output.fileHandleForReading.readDataToEndOfFile())
        process.waitUntilExit()
        var index = 0
        try #require(python.count == texts.count * texts.count)
        for first in texts {
            for second in texts {
                #expect(python[index] == [AutonomyBacklogKey.itemKey(projectID: project, source: " Local ", section: first, title: first),
                                          AutonomyBacklogKey.contentHash(title: first, details: second), AutonomyBacklogKey.lengthPrefixedSHA256([first, second])],
                        "\(first.debugDescription) \(second.debugDescription)")
                index += 1
            }
        }
    }

    @Test func autoReadyLightEnforcesEnabledAtDailyCapAndDemotion() async throws {
        try await withLedger { ledger, _ in
            let enabledAt = Date(timeIntervalSince1970: 1_750_000_000)
            let before = enabledAt.addingTimeInterval(-60)
            let after = enabledAt.addingTimeInterval(60)
            let otherProject = UUID()
            let eval = AutonomyBacklogGroomer.Evaluation(
                spec: .init(summary: "Light fix", predictedFiles: ["A.swift"], effort: "light"),
                status: .ready, provenance: .groomerReady, isAutoReadyLightEligible: true
            )

            // Item groomed BEFORE enabledAt must stay `.groomerReady` (never auto-promote) and be refused by claimBacklogRun.
            let pre = entry("Pre-rollout", .raw)
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [pre], now: before)
            #expect(try await ledger.beginBacklogGrooming(itemKey: pre.itemKey, expectedContentHash: pre.contentHash, now: before))
            let preProv = try await ledger.finishBacklogGrooming(itemKey: pre.itemKey, expectedContentHash: pre.contentHash, projectID: project,
                                                                 evaluation: eval, allowAutoReadyLight: true, enabledAt: enabledAt, now: before)
            #expect(preProv == .groomerReady)
            #expect(try await ledger.autoReadyLightDailyCount(projectID: project, now: before) == 0)
            #expect(try await ledger.claimBacklogRun(run(pre), allowAutoReadyLight: true, autoReadyLightEnabledAt: enabledAt) == .notConfirmed)

            // Items 1...5 groomed AFTER enabledAt auto-promote to `.groomerReadyLight`; item 6 hits daily cap and stays `.groomerReady`.
            let batch = (1...6).map { entry("Light \($0)", .raw) }
            try await ledger.reconcileBacklogSnapshot(projectID: project, source: "local", items: [pre] + batch, now: after)
            for (index, itemEntry) in batch.enumerated() {
                #expect(try await ledger.beginBacklogGrooming(itemKey: itemEntry.itemKey, expectedContentHash: itemEntry.contentHash, now: after))
                let prov = try await ledger.finishBacklogGrooming(itemKey: itemEntry.itemKey, expectedContentHash: itemEntry.contentHash, projectID: project,
                                                                  evaluation: eval, allowAutoReadyLight: true, enabledAt: enabledAt, now: after)
                #expect(prov == (index < 5 ? .groomerReadyLight : .groomerReady))
            }
            #expect(try await ledger.autoReadyLightDailyCount(projectID: project, now: after) == 5)

            // Another project has its own 5/day quota.
            let otherEntry = AutonomyBacklogSnapshotEntry(itemKey: AutonomyBacklogKey.itemKey(projectID: otherProject, source: "local", section: nil, title: "Other"),
                                                          section: nil, title: "Other", contentHash: "oh", fileTag: .raw)
            try await ledger.reconcileBacklogSnapshot(projectID: otherProject, source: "local", items: [otherEntry], now: after)
            #expect(try await ledger.beginBacklogGrooming(itemKey: otherEntry.itemKey, expectedContentHash: otherEntry.contentHash, now: after))
            #expect(try await ledger.finishBacklogGrooming(itemKey: otherEntry.itemKey, expectedContentHash: otherEntry.contentHash, projectID: otherProject,
                                                           evaluation: eval, allowAutoReadyLight: true, enabledAt: enabledAt, now: after) == .groomerReadyLight)

            // Rollout gate on claimBacklogRun: kill switch off or newer enabledAt refuses; valid window claims.
            #expect(try await ledger.claimBacklogRun(run(batch[0]), allowAutoReadyLight: false, autoReadyLightEnabledAt: enabledAt) == .notConfirmed)
            #expect(try await ledger.claimBacklogRun(run(batch[0]), allowAutoReadyLight: true, autoReadyLightEnabledAt: after.addingTimeInterval(10)) == .notConfirmed)
            #expect(try await ledger.claimBacklogRun(run(batch[0]), allowAutoReadyLight: true, autoReadyLightEnabledAt: enabledAt) == .claimed)

            // Demoting queued auto-ready item moves it to needs_decision with userUI provenance & groomed phase so it never re-grooms.
            #expect(try await ledger.demoteAutoReadyBacklogItem(itemKey: batch[1].itemKey, expectedContentHash: batch[1].contentHash, now: after))
            let demoted = try #require(try await ledger.backlogWorkItems(projectID: project).first { $0.itemKey == batch[1].itemKey })
            #expect(demoted.backlogStatus == .needsDecision && demoted.statusProvenance == .userUI && demoted.phase == .groomed)
            #expect(try await ledger.beginBacklogGrooming(itemKey: batch[1].itemKey, expectedContentHash: batch[1].contentHash, now: after) == false)
            #expect(try await ledger.claimBacklogRun(run(batch[1]), allowAutoReadyLight: true, autoReadyLightEnabledAt: enabledAt) == .notConfirmed)
        }
    }

    // MARK: Release pool

    @Test func aNewCommitReplacesOnlyWhatNoBatchWorksOn() async throws {
        try await withLedger { ledger, file in
            func entry(_ sha: String, owner: String = "chat:a", at offset: TimeInterval, manual: Bool = false) -> BatchPoolEntry {
                BatchPoolEntry(projectID: project, ownerID: owner, sourceKind: .interactiveChat, pinnedHeadSHA: sha, baseSHA: "base", title: sha, needsManualLive: manual,
                               verifyHint: "Look", createdAt: now.addingTimeInterval(offset))
            }
            let first = entry("1", at: 0), other = entry("1", owner: "chat:b", at: 1), second = entry("2", at: 2), third = entry("3", at: 3)
            #expect(try await ledger.parkBatchPoolEntry(first, now: now) == .parked(first, superseded: []))
            #expect(try await ledger.parkBatchPoolEntry(other, now: now) == .parked(other, superseded: []))
            // The same commit again keeps its place and can only gain the live check.
            guard case .unchanged(let again) = try await ledger.parkBatchPoolEntry(entry("1", at: 9, manual: true), now: now) else { Issue.record("parked twice"); return }
            #expect(again.entryID == first.entryID && again.createdAt == first.createdAt && again.needsManualLive)
            #expect(try await ledger.parkBatchPoolEntry(second, now: now) == .parked(second, superseded: [first.entryID]))
            #expect(try await ledger.updateBatchPoolStatus(second.entryID, from: .ready, to: .building, batchID: "b1", now: now))
            #expect(try await !ledger.updateBatchPoolStatus(second.entryID, from: .ready, to: .failed, now: now))
            #expect(try await ledger.parkBatchPoolEntry(third, now: now) == .parked(third, superseded: []))
            let reopened = AutonomyLedger(file: file)
            #expect(try await reopened.batchPoolEntries(projectID: project).map(\.status) == [.withdrawn, .ready, .building, .ready])
            #expect(try await reopened.batchPoolEntries(projectID: project, statuses: [.ready]) == [other, third])
            let building = try #require(try await reopened.batchPoolEntry(second.entryID))
            #expect(building.batchID == "b1" && building.attempts == 1 && building.verifyHint == "Look")
        }
    }

    @Test func aNewCommitResolvesTheEventsOfTheOwnersEarlierEntries() async throws {
        try await withLedger { ledger, file in
            let shared = BatchPoolEntry.unpublishedEpisodePrefix + "r"
            let reverted = BatchPoolEntry.revertedEpisodePrefix + "r"
            let escalated = BatchPoolEntry.escalatedEpisodePrefix + "e"
            let unrelated = "batch-pool-other:r"
            func park(_ sha: String, _ owner: String) async throws -> BatchPoolEntry {
                let entry = BatchPoolEntry(projectID: project, ownerID: owner, sourceKind: .interactiveChat, pinnedHeadSHA: sha, baseSHA: "base", title: sha, needsManualLive: false, createdAt: now)
                guard case .parked = try await ledger.parkBatchPoolEntry(entry, now: now) else { throw CancellationError() }
                try await ledger.recordOverviewEvent(event(BatchPoolEntry.episodeKey(entry.entryID), .batchFailure, attention: true, at: now))
                return entry
            }
            func open() async throws -> Set<String> { Set(try await ledger.unresolvedAttentionOverviewEvents().map(\.episodeKey)) }
            let failed = try await park("1", "chat:a")
            #expect(try await ledger.updateBatchPoolStatus(failed.entryID, from: .ready, to: .failed, now: now))
            // The name of a failure has the time of the row, so a key must not move it.
            let before = try #require(try await ledger.batchPoolEntry(failed.entryID))
            #expect(before.episodeKeys == nil)
            try await ledger.attachBatchPoolEpisodeKeys([failed.entryID], episodeKeys: [escalated])
            try await ledger.attachBatchPoolEpisodeKeys([failed.entryID, UUID()], episodeKeys: [escalated, "x"])
            try await ledger.recordOverviewEvent(event(escalated, .batchFailure, attention: true, at: now))
            let after = try #require(try await AutonomyLedger(file: file).batchPoolEntry(failed.entryID))
            #expect(after.episodeKeys == [escalated, "x"] && after.updatedAt == before.updatedAt)

            let a = try await park("2", "chat:a"), b = try await park("3", "chat:b")
            // Re-parking by chat:a resolved both failed's entry event and its unshared escalated release event.
            #expect(try await open() == Set([a, b].map { BatchPoolEntry.episodeKey($0.entryID) }))
            for id in [a.entryID, b.entryID] { #expect(try await ledger.updateBatchPoolStatus(id, from: .ready, to: .installedUnpublished, now: now)) }
            try await ledger.attachBatchPoolEpisodeKeys([a.entryID, b.entryID], episodeKeys: [shared, reverted, unrelated])
            for key in [shared, reverted, unrelated] { try await ledger.recordOverviewEvent(event(key, .batchFailure, attention: true, at: now)) }
            // The batch still has an unpublished/reverted entry of the other owner.
            let nextA = try await park("4", "chat:a")
            let left = try await open()
            #expect(left.isSuperset(of: [shared, reverted, unrelated, BatchPoolEntry.episodeKey(b.entryID)]) && !left.contains(BatchPoolEntry.episodeKey(a.entryID)))
            let nextB = try await park("5", "chat:b")
            #expect(try await open() == [unrelated, BatchPoolEntry.episodeKey(nextA.entryID), BatchPoolEntry.episodeKey(nextB.entryID)])
            let detached = try #require(try await ledger.batchPoolEntry(a.entryID))
            #expect(detached.updatedAt == now && detached.episodeKeys == [unrelated])
        }
    }

    @Test func aReleaseIsFoundByItsPinnedCommitAndARevertedOneStaysOut() async throws {
        try await withLedger { ledger, _ in
            func entry(_ sha: String) -> BatchPoolEntry {
                BatchPoolEntry(projectID: project, ownerID: "chat:a", sourceKind: .interactiveChat, pinnedHeadSHA: sha, baseSHA: "base", title: sha, needsManualLive: false, createdAt: now)
            }
            let shipped = entry("1"), reverted = entry("2")
            _ = try await ledger.parkBatchPoolEntry(shipped, now: now)
            #expect(try await !ledger.recordBatchPoolShipped(shipped.entryID, shippedSHA: "main1", now: now))
            #expect(try await !ledger.updateBatchPoolStatus(shipped.entryID, from: .ready, to: .shipped, now: now))
            #expect(try await ledger.updateBatchPoolStatus(shipped.entryID, from: .ready, to: .soak, now: now))
            #expect(try await ledger.recordBatchPoolShipped(shipped.entryID, shippedSHA: "main1", patchID: "p", now: now))
            #expect(try await ledger.batchPoolShippedSHA(projectID: project, pinnedHeadSHA: "1") == "main1")
            guard case .unchanged = try await ledger.parkBatchPoolEntry(entry("1"), now: now) else { Issue.record("released twice"); return }
            _ = try await ledger.parkBatchPoolEntry(reverted, now: now)
            #expect(try await ledger.updateBatchPoolStatus(reverted.entryID, from: .ready, to: .reverted, now: now))
            // Also after the sweep that forgets old releases.
            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.retention + 1))
            #expect(try await ledger.batchPoolEntries(projectID: project).map(\.status) == [.reverted])
            #expect(try await ledger.hasRevertedBreaker(ownerID: "chat:a", pinnedHeadSHA: "2"))
            #expect(try await !ledger.hasRevertedBreaker(ownerID: "chat:b", pinnedHeadSHA: "2"))
            #expect(try await ledger.parkBatchPoolEntry(entry("2"), now: now) == .refusedReverted)
        }
    }

    @Test func poolTextsAreOnePlainShortLine() {
        let entry = BatchPoolEntry(projectID: project, ownerID: "chat:a", sourceKind: .interactiveChat, pinnedHeadSHA: "1", baseSHA: "0", title: " A\n\u{202E}B\u{7}  C ",
                                   needsManualLive: false, verifyHint: String(repeating: "x", count: 900))
        #expect(entry.title == "A B C" && entry.verifyHint?.count == 500)
    }

    @Test func deploymentTimingOfAnOlderBuildGetsTheBatchDefaults() throws {
        let old = try JSONDecoder().decode(AutonomyDeploymentTiming.self, from: Data(#"{"backlogCooldown":600,"postRestartSoak":200}"#.utf8))
        #expect(old == .init(backlogCooldown: 600, postRestartSoak: 200, batchFlushThreshold: 3, batchFlushMaxAgeSeconds: 1800, batchFlushIdleDebounceSeconds: 90))
        let wide = AutonomyDeploymentTiming(backlogCooldown: 600, postRestartSoak: 200, batchFlushThreshold: 0, batchFlushMaxAgeSeconds: 9000, batchFlushIdleDebounceSeconds: 9000)
        #expect(try JSONDecoder().decode(AutonomyDeploymentTiming.self, from: JSONEncoder().encode(wide)) == wide)
        #expect(wide.clamped.batchFlushThreshold == 1 && wide.clamped.batchFlushMaxAgeSeconds == 7200 && wide.clamped.batchFlushIdleDebounceSeconds == 1800)
        func debounce(_ value: TimeInterval) -> TimeInterval { AutonomyDeploymentTiming(backlogCooldown: 600, postRestartSoak: 200, batchFlushIdleDebounceSeconds: value).clamped.batchFlushIdleDebounceSeconds }
        #expect(debounce(-1) == 0 && debounce(0) == 0 && debounce(.nan) == 90)
    }

    private func assistantRun(_ episode: String, _ state: AssistantRunState = .queued) -> AssistantRunRecord {
        .init(episodeKey: episode, projectID: project, mode: .live, trigger: "batch_failure", state: state, createdAt: now)
    }

    @Test func anOlderLedgerGetsTheAssistantTablesAndAnEpisodeHasOneOpenRun() async throws {
        try await withLedger { older, file in
            try await older.record(signal("x", project: project), now: now)
            for table in ["assistant_runs", "assistant_decisions", "assistant_briefing_items"] { sql(file, "DROP TABLE \(table)") }
            let ledger = AutonomyLedger(file: file)
            var run = assistantRun("e")
            #expect(try await ledger.insertAssistantRun(run))
            #expect(try await ledger.open().count == 1)
            #expect(try await !ledger.insertAssistantRun(assistantRun("e")))

            run.state = .acting; run.intentPhase = "before_effect"; run.intentJSON = #"{"action":"park"}"#; run.interruptedAttempts = 1; run.auditChatID = "audit"
            run.updatedAt = now.addingTimeInterval(5)
            #expect(try await !ledger.updateAssistantRun(run, from: .validating, now: run.updatedAt))
            #expect(try await ledger.updateAssistantRun(run, from: .queued, now: run.updatedAt))
            #expect(try await AutonomyLedger(file: file).assistantRun(run.id) == run)
            #expect(try await ledger.openAssistantRuns() == [run])

            run.state = .completed
            #expect(try await ledger.updateAssistantRun(run, from: .acting, now: run.updatedAt))
            #expect(try await ledger.openAssistantRuns().isEmpty)
            #expect(try await ledger.insertAssistantRun(assistantRun("e")))
        }
    }

    @Test func anAssistantDecisionKeepsTheUsersAnswerAndOneRedo() async throws {
        try await withLedger { ledger, _ in
            let decision = AssistantDecisionRecord(runID: UUID(), episodeKey: "e", projectID: project, mode: .live, action: "promote", title: "Title", rationale: "Why",
                                                   itemKey: "item", chatID: "chat", createdAt: now)
            try await ledger.insertAssistantDecision(decision)
            #expect(try await ledger.assistantDecision(decision.id) == decision)
            let later = now.addingTimeInterval(5)
            #expect(try await ledger.recordAssistantFeedback(decision.id, feedback: "redo it", overrideReason: "wrong scope", now: later))
            #expect(try await ledger.setAssistantDecisionOutcome(decision.id, "published", now: later))
            #expect(try await ledger.moveAssistantRedo(decision.id, from: nil, to: "redo_queued", now: later))
            #expect(try await !ledger.moveAssistantRedo(decision.id, from: nil, to: "redo_queued", now: later))
            #expect(try await ledger.moveAssistantRedo(decision.id, from: "redo_queued", to: "redo_running", now: later))
            #expect(try await ledger.dismissAssistantDecision(decision.id, now: later))
            #expect(try await !ledger.dismissAssistantDecision(decision.id, now: later))
            // A repeated insert does not take the answer away.
            try await ledger.insertAssistantDecision(decision)
            let stored = try #require(try await ledger.assistantDecisions(projectID: project).first)
            #expect(stored.userFeedback == "redo it" && stored.overrideReason == "wrong scope" && stored.feedbackAt == later)
            #expect(stored.outcomeStatus == "published" && stored.redoState == "redo_running" && stored.dismissedAt == later && stored.updatedAt == later)
            #expect(try await ledger.assistantDecisions().count == 1)
            #expect(try await ledger.assistantDecisions(projectID: UUID()).isEmpty)
            #expect(try await !ledger.setAssistantDecisionOutcome(UUID(), "published", now: later))
        }
    }

    @Test func aDismissedBriefingItemStaysDismissed() async throws {
        try await withLedger { ledger, _ in
            func item(_ kind: AssistantBriefingItemKind, _ title: String) -> AssistantBriefingItemRecord {
                .init(kind: kind, episodeKey: "e", projectID: project, title: title, detail: "Detail", chatID: "chat", createdAt: now)
            }
            let shipped = item(.shipped, "First")
            try await ledger.saveAssistantBriefingItem(shipped)
            #expect(try await ledger.assistantBriefingItems(projectID: project) == [shipped])
            try await ledger.saveAssistantBriefingItem(item(.fixedBackground, "Fixed"))
            try await ledger.saveAssistantBriefingItem(item(.shipped, "Second"))
            #expect(try await Set(ledger.assistantBriefingItems().map(\.title)) == ["Second", "Fixed"])
            #expect(try await ledger.assistantBriefingItems(projectID: UUID()).isEmpty)
            #expect(try await ledger.dismissAssistantBriefingItem(shipped.id, now: now))
            try await ledger.saveAssistantBriefingItem(item(.shipped, "Third"))
            #expect(try await ledger.assistantBriefingItems().map(\.kind) == [.fixedBackground])
        }
    }

    @Test func sweepKeepsOpenAssistantRunsAndDecisionsLonger() async throws {
        try await withLedger { ledger, file in
            let closed: Set<AssistantRunState> = [.completed, .escalated, .cancelled, .clearedByKillSwitch, .uncertainStop, .expired, .digestMismatch, .dismissed, .approved]
            #expect(Set(AssistantRunState.allCases.filter(\.isClosed)) == closed)
            var runs: [AssistantRunState: UUID] = [:]
            for state in AssistantRunState.allCases {
                let run = assistantRun(state.rawValue, state)
                #expect(try await ledger.insertAssistantRun(run))
                runs[state] = run.id
                // The states of the unique index are fixed text in the schema.
                #expect(try await ledger.insertAssistantRun(assistantRun(state.rawValue)) == state.isClosed, "\(state)")
            }
            var newer = assistantRun("newer")
            try await ledger.insertAssistantRun(newer)
            let decision = AssistantDecisionRecord(episodeKey: "e", projectID: project, mode: .shadow, action: "a", title: "t", createdAt: now)
            try await ledger.insertAssistantDecision(decision)
            for key in ["known", "later"] {
                try await ledger.saveAssistantBriefingItem(.init(kind: .shipped, episodeKey: key, projectID: project, title: key, createdAt: now))
            }
            sql(file, "UPDATE assistant_runs SET state = 'from_newer_build' WHERE id = '\(newer.id.uuidString)'")
            sql(file, "UPDATE assistant_briefing_items SET kind = 'from_newer_build' WHERE episode_key = 'later'")

            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.retention - 1))
            #expect(try await ledger.assistantRun(#require(runs[.completed])) != nil)
            #expect(try await ledger.assistantBriefingItems().count == 2)
            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.retention + 1))
            for (state, id) in runs { #expect(try await (ledger.assistantRun(id) == nil) == closed.contains(state), "\(state)") }
            #expect(try await ledger.assistantBriefingItems().map(\.kind) == [.unknown])

            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.assistantDecisionsRetention - 1))
            #expect(try await ledger.assistantDecision(decision.id) != nil)
            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.assistantDecisionsRetention + 1))
            #expect(try await ledger.assistantDecision(decision.id) == nil)

            #expect(try await ledger.assistantRun(newer.id)?.state == .unknown)
            #expect(try await ledger.openAssistantRuns().contains { $0.id == newer.id })
            newer.state = .cancelled
            #expect(try await !ledger.updateAssistantRun(newer, from: .unknown, now: now))
        }
    }

    // MARK: Assistant ownership and ramp

    @Test func aSharedEpisodeHasOneOwner() async throws {
        try await withLedger { ledger, file in
            let other = AutonomyLedger(file: file)
            #expect(try await ledger.sharedEpisodeOwner("e") == nil)
            #expect(try await ledger.claimSharedEpisode("e", owner: .assistant, now: now))
            #expect(try await !ledger.claimSharedEpisode("e", owner: .assistant, now: now))
            #expect(try await !other.claimSharedEpisode("e", owner: .legacy, now: now))
            try await other.releaseSharedEpisode("e", owner: .legacy)
            #expect(try await other.sharedEpisodeOwner("e") == .assistant)
            try await ledger.releaseSharedEpisode("e", owner: .assistant)
            #expect(try await other.claimSharedEpisode("e", owner: .legacy, now: now))
            #expect(try await ledger.sharedEpisodeOwner("e") == .legacy)

            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.retention))
            #expect(try await ledger.sharedEpisodeOwner("e") == .legacy)
            sql(file, "UPDATE shared_episode_claims SET owner = 'from_newer_build'")
            await #expect(throws: (any Error).self) { try await ledger.sharedEpisodeOwner("e") }
            try await ledger.sweep(now: now.addingTimeInterval(AutonomyLedger.retention + 1))
            #expect(try await ledger.sharedEpisodeOwner("e") == nil)
        }
    }

    @Test func theRampStartsAgainAfterARollbackOrABreaker() async throws {
        try await withLedger { ledger, _ in
            func at(_ seconds: TimeInterval) -> Date { now.addingTimeInterval(seconds) }
            for (nonce, state) in [("good", AutonomyDeploymentState.healthy), ("bad", .rolledBack)] {
                try await ledger.recordDeployment(.init(bootNonce: nonce, incidentID: nil, batchID: "b", treeSHA: "t", bundleSHA256: "h", issued: now))
                #expect(try await ledger.finishDeployment(nonce, state, now: at(state == .healthy ? 50 : 10)))
            }
            try await ledger.recordOverviewEvent(event("routine", .routineFailed, at: at(60)))
            #expect(try await ledger.lastAssistantRampDisqualifierDate(since: now) == at(10))
            #expect(try await ledger.lastAssistantRampDisqualifierDate(since: at(10)) == at(10))
            #expect(try await ledger.lastAssistantRampDisqualifierDate(since: at(11)) == nil)

            try await ledger.recordOverviewEvent(event("breaker", .breakerOpened, at: at(20)))
            #expect(try await ledger.lastAssistantRampDisqualifierDate(since: now) == at(20))
            // The next trip renews the same row; a reset does not count as a trip.
            try await ledger.recordOverviewEvent(event("breaker", .breakerOpened, at: at(30)))
            try await ledger.resolveOverviewEvent(episodeKey: "breaker", now: at(40))
            #expect(try await ledger.lastAssistantRampDisqualifierDate(since: at(25)) == at(30))
        }
    }
}
