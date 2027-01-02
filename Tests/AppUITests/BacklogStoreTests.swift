import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// The store over real files, and the real `backlog.py` where a test reads the format.
@MainActor private final class Fixture {
    static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../ChatDirectoryRuntime/backlog.py").standardizedFileURL
    let root: URL, model: WorkspaceModel
    var reads = 0
    var store: BacklogStore { model.backlogStore }
    var ledger: AutonomyLedger { model.autonomyIntake.ledger }
    var project: Project { model.state.projects[0] }
    var folder: URL { URL(fileURLWithPath: project.path) }

    init(createsProject: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("backlog-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("meta.sqlite")), capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("cap.sqlite")),
                               summaryResources: nil, jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.worktrees = GitWorktrees(root: root.appendingPathComponent("worktrees"))
        model.state.projects = [Project(path: root.appendingPathComponent("Shop").path)]
        model.state.browserEnabled = false
        if createsProject { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store.script = Self.script
        store.debounceInterval = .milliseconds(100)
        // A test that wants the poll sets its own time.
        store.fallbackPollInterval = .seconds(3600)
    }
    /// Counts the reads; the titles are the lines of `BACKLOG.md`.
    func countReads() {
        store.listOverride = { [weak self] project in
            self?.reads += 1
            let text = (try? String(contentsOfFile: project.path + "/BACKLOG.md", encoding: .utf8)) ?? ""
            return BacklogHostSnapshot(items: text.split(separator: "\n").map { .init(source: "local", title: String($0), readiness: "raw", itemKey: String($0), contentHash: String($0)) })
        }
    }
    func write(_ text: String, atomically: Bool = false) throws {
        let file = folder.appendingPathComponent("BACKLOG.md")
        try text.write(to: file, atomically: atomically, encoding: .utf8)
    }
    func eventually(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        for _ in 0..<1000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Not reached; cards: \(store.cards.map(\.item.title))", sourceLocation: sourceLocation)
    }
    /// A hub with the notes that are already in its inbox.
    func createHub(_ backlog: String, notes: [String: String] = [:]) throws -> URL {
        let hub = root.appendingPathComponent("hub")
        for folder in ["wiki", "inbox/hub"] { try FileManager.default.createDirectory(at: hub.appendingPathComponent(folder), withIntermediateDirectories: true) }
        try Data(backlog.utf8).write(to: hub.appendingPathComponent("wiki/backlog.md"))
        for (name, text) in notes { try Data(text.utf8).write(to: hub.appendingPathComponent("inbox/hub/" + name)) }
        model.state.backlogHub = BacklogHubConfig(hubPath: hub.path, backlogFile: "wiki/backlog.md", inboxFolder: "inbox")
        store.inboxDebounceInterval = .milliseconds(100)
        return hub
    }
    func inboxEvent() async throws -> OverviewAutonomyEvent? {
        await model.autonomyIntake.settle()
        return try await ledger.overviewEvent(episodeKey: BacklogStore.inboxEpisodeKey)
    }
    func finish() { store.stop(); try? FileManager.default.removeItem(at: root) }
}

@Suite @MainActor struct BacklogStoreTests {
    @Test func theDefaultTimes() {
        let store = BacklogStore()
        #expect(store.debounceInterval == .seconds(2) && store.fallbackPollInterval == .seconds(60) && !store.watcherActive)
        #expect(store.inboxDebounceInterval == .seconds(5) && store.inboxReconcileReport == nil)
        #expect(store.reconcilerScript?.lastPathComponent == "backlog_inbox_reconciler.py")
    }

    @Test func anEditIsReadOnceAfterTheDebounce() async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        try fixture.write("A\n")
        fixture.countReads()
        store.start(model: fixture.model)
        #expect(store.watcherActive)
        try await fixture.eventually { store.cards.map(\.item.title) == ["A"] }

        // In place, several times in a row.
        let before = fixture.reads
        for text in ["A\nB\n", "A\nB\nC\n", "A\nB\nC\nD\n"] { try fixture.write(text) }
        try await fixture.eventually { store.cards.count == 4 }
        #expect(fixture.reads == before + 1)
        // A replaced file is followed too, more than once.
        try fixture.write("E\n", atomically: true)
        try await fixture.eventually { store.cards.map(\.item.title) == ["E"] }
        try fixture.write("F\n", atomically: true)
        try await fixture.eventually { store.cards.map(\.item.title) == ["F"] }

        // Another file of the folder is no reason to read.
        let reads = fixture.reads
        try Data("x".utf8).write(to: fixture.folder.appendingPathComponent("other.txt"))
        try await Task.sleep(for: .milliseconds(400))
        #expect(fixture.reads == reads)

        store.stop()
        try fixture.write("G\n")
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.reads == reads && !store.watcherActive)
    }

    @Test func aFolderThatCannotBeFollowedIsPolledUntilItIsBack() async throws {
        let fixture = try Fixture(createsProject: false), store = fixture.store
        defer { fixture.finish() }
        fixture.countReads()
        store.fallbackPollInterval = .milliseconds(50)
        store.start(model: fixture.model)
        #expect(!store.watcherActive)
        try await fixture.eventually { fixture.reads >= 3 }
        try FileManager.default.createDirectory(at: fixture.folder, withIntermediateDirectories: true)
        try fixture.write("A\n")
        try await fixture.eventually { store.watcherActive && store.cards.map(\.item.title) == ["A"] }
        // Followed again, so the poll is quiet.
        try await Task.sleep(for: .milliseconds(200))
        let reads = fixture.reads
        try await Task.sleep(for: .milliseconds(300))
        #expect(fixture.reads == reads)
    }

    @Test func anUnavailableHubIsPolledAndItsInboxIsFollowed() async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        let hub = fixture.root.appendingPathComponent("hub"), config = BacklogHubConfig(hubPath: hub.path, backlogFile: "wiki/backlog.md", inboxFolder: "inbox")
        fixture.model.state.backlogHub = config
        try #require(fixture.model.backlogHub != nil)
        fixture.countReads()
        store.fallbackPollInterval = .milliseconds(50)
        store.start(model: fixture.model)
        #expect(!store.watcherActive)
        try await fixture.eventually { fixture.reads >= 3 }
        for folder in ["wiki", "inbox/hub"] { try FileManager.default.createDirectory(at: hub.appendingPathComponent(folder), withIntermediateDirectories: true) }
        try Data("## Shop\n".utf8).write(to: hub.appendingPathComponent("wiki/backlog.md"))
        try await fixture.eventually { store.watcherActive }
        try await Task.sleep(for: .milliseconds(300))
        for path in ["inbox/hub/note.md", "wiki/backlog.md"] {
            let reads = fixture.reads
            try Data("# note\n".utf8).write(to: hub.appendingPathComponent(path))
            try await fixture.eventually { fixture.reads > reads }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    private static func updateNote(_ title: String, status: String) -> String {
        """
        ---
        from: Shop
        to: hub
        status: open
        mode: send
        ---

        # Обновить задачу в `wiki/backlog.md`: \(title)

        - **Что изменить:** обновить пункт «\(title)» в секции `### Shop` файла `wiki/backlog.md`.
        - **Новый статус:** `[\(status)]`

        """
    }

    @Test func inboxNotesAreAppliedAndTheOthersBecomeOneCard() async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        let hub = try fixture.createHub("### Shop\n- [ ] **One** [raw] — a\n- [ ] **Two** [raw] — b\n",
                                        notes: ["one.md": Self.updateNote("One", status: "deferred"), "two.md": Self.updateNote("Two", status: "ready")])
        store.reconcilerScript = Fixture.script.deletingLastPathComponent().appendingPathComponent("backlog_inbox_reconciler.py")
        store.start(model: fixture.model)
        // What lay in the inbox before the start is applied too.
        try await fixture.eventually { store.cards.map(\.item.readiness) == ["deferred", "raw"] && store.inboxReconcileReport?.promotionRequested.map(\.file) == ["two.md"] }
        #expect(FileManager.default.fileExists(atPath: hub.path + "/inbox/done/one.md") && FileManager.default.fileExists(atPath: hub.path + "/inbox/hub/two.md"))
        // The moved note is a change of the inbox, so the script runs again; the card does not count that.
        try await Task.sleep(for: .milliseconds(800))
        let event = try #require(try await fixture.inboxEvent())
        #expect(event.kind == .userDecision && event.tone == .warning && event.needsAttention && event.projectID == nil && event.resolvedAt == nil && event.occurrences == 1)
        #expect(event.detail?.contains("two.md") == true && event.detail?.contains("one.md") == false && event.detail?.contains("Two") == false)

        try FileManager.default.removeItem(at: hub.appendingPathComponent("inbox/hub/two.md"))
        try await fixture.eventually { store.inboxReconcileReport?.needsAttention == false }
        #expect(try await fixture.inboxEvent()?.resolvedAt != nil)
    }

    @Test func aReadyDecisionOfTheUserReachesTheHubFile() async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        let hub = try fixture.createHub("### Shop\n- [ ] **One** [needs_decision] — a\n- [ ] **Two** [needs_decision] — b\n",
                                        notes: ["two.md": Self.updateNote("Two", status: "ready")])
        store.reconcilerScript = Fixture.script.deletingLastPathComponent().appendingPathComponent("backlog_inbox_reconciler.py")
        store.start(model: fixture.model)
        try await fixture.eventually { store.inboxReconcileReport?.promotionRequested.map(\.file) == ["two.md"] }
        let result = try await fixture.model.updateBacklogItem(.init(projectID: fixture.project.id, item: "One", status: .ready, detailsAppend: "Use A", source: "hub"),
                                                               origin: .userUI, script: Fixture.script)
        #expect(result.mode == "inbox")
        let file = hub.appendingPathComponent("wiki/backlog.md")
        try await fixture.eventually { (try? String(contentsOf: file, encoding: .utf8)) == "### Shop\n- [ ] **One** [ready] — a Use A\n- [ ] **Two** [needs_decision] — b\n" }
        // The note that only asks for it still waits, and the decision still counts for the new text.
        try await fixture.eventually { store.cards.first { $0.item.title == "One" }?.effectiveStatus == .ready && store.inboxReconcileReport?.promotionRequested.map(\.file) == ["two.md"] }
    }

    @Test func theWebArchivesInboxNotesOneByOne() async throws {
        let fixture = try Fixture(), store = fixture.store, model = fixture.model, project = fixture.project.id.uuidString
        defer { fixture.finish() }
        let secret = "sk-" + String(repeating: "a1", count: 12)
        let hub = try fixture.createHub("### Shop\n- [x] **One** [raw] — a\n",
                                        notes: ["one.md": Self.updateNote("One", status: "deferred"), "two.md": "---\nstatus: open\nmode: stop\n---\n\n# Stop \(secret)\n"])
        store.reconcilerScript = Fixture.script.deletingLastPathComponent().appendingPathComponent("backlog_inbox_reconciler.py")
        store.start(model: model)
        try await fixture.eventually { store.inboxReconcileReport?.problems.count == 2 }
        #expect(try await fixture.inboxEvent()?.detail?.contains(L10n.text("меняют уже закрытую задачу", "change an already closed item") + ": 1") == true)
        func notes() async -> [RemoteBacklogInboxNote]? {
            await model.remoteSnapshot(projects: [project], useCache: false).projects.first?.autonomyEvents?.compactMap(\.inboxNotes).first
        }
        let shown = try #require(await notes())
        #expect(shown.map(\.file) == ["one.md", "two.md"] && shown.map(\.reason) == ["target_already_closed", "unsupported_mode"] && shown[0].title == "One")
        #expect(shown[1].preview?.hasPrefix("# Stop") == true && shown[1].preview?.contains(secret) == false)

        func archive(_ file: String, in project: String = project) async throws -> String {
            try await model.executeRemote(.archiveInboxNote(owner: "o", device: "d", project: project, file: file))
        }
        for file in ["", "../one.md", "other.md", ".one.md"] { await #expect(throws: RemoteFailure.self) { try await archive(file) } }
        await #expect(throws: RemoteFailure.self) { try await archive("one.md", in: UUID().uuidString) }
        #expect(try await archive("one.md") == "submitted")
        #expect(FileManager.default.fileExists(atPath: hub.path + "/inbox/done/one.md"))
        try await fixture.eventually { store.inboxReconcileReport?.problems.map(\.file) == ["two.md"] }
        #expect(try await archive("two.md") == "submitted")
        try await fixture.eventually { store.inboxReconcileReport?.needsAttention == false }
        #expect(try await fixture.inboxEvent()?.resolvedAt != nil)
        #expect(await notes() == nil)
    }

    @Test func aFailedArchiveIsReportedAndChecksNothing() async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        _ = try fixture.createHub("A\n")
        var archived: [String] = [], runs = 0
        store.reconcileOverride = { _ in runs += 1; return BacklogInboxReconcileReport() }
        store.archiveOverride = { _, file in archived.append(file); throw ClientFailure("no") }
        await #expect(throws: ClientFailure.self) { try await store.archiveInboxNote(file: "a/b.md", model: fixture.model) }
        #expect(archived.isEmpty)
        await #expect(throws: ClientFailure.self) { try await store.archiveInboxNote(file: "b.md", model: fixture.model) }
        #expect(archived == ["b.md"] && runs == 0)
        store.archiveOverride = { _, file in archived.append(file) }
        try await store.archiveInboxNote(file: "b.md", model: fixture.model)
        #expect(archived.count == 2 && runs == 1)
    }

    @Test func onlyTheNameOfAVisibleMarkdownFileIsAnInboxNote() {
        for name in ["a.md", "2026-12-31-backlog-close-задача.md", "A.MD", "-a b.md"] { #expect(RemoteControl.isInboxNoteFile(name), "\(name)") }
        for name in ["", "md", ".md", ".a.md", "a.txt", "a/b.md", "/a.md", "../a.md", "a..md", "a\\b.md", "a\n.md", "a\0.md", String(repeating: "a", count: 260) + ".md"] {
            #expect(!RemoteControl.isInboxNoteFile(name), "\(name)")
        }
    }

    @Test func theReconcilersOwnWriteIsReadOnce() async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        let file = try fixture.createHub("A\n").appendingPathComponent("wiki/backlog.md")
        fixture.countReads()
        var runs = 0, readsBefore = 0
        store.reconcileOverride = { [weak fixture] _ in
            while (fixture?.reads ?? 0) == 0 { try await Task.sleep(for: .milliseconds(10)) }
            runs += 1
            readsBefore = fixture?.reads ?? 0
            try Data("B\n".utf8).write(to: file, options: .atomic)
            // Longer than the debounce of the file, so the watcher reports the write before the answer.
            try await Task.sleep(for: .milliseconds(300))
            return BacklogInboxReconcileReport(unprocessable: [.init(file: "x.md", reason: "unmatched")], changed: true)
        }
        store.start(model: fixture.model)
        try await fixture.eventually { store.inboxReconcileReport != nil && fixture.reads >= readsBefore + 1 }
        try await Task.sleep(for: .milliseconds(600))
        #expect(runs == 1 && fixture.reads == readsBefore + 1)

        // Somebody else's edit is read, and it may help the note that is left.
        let reads = fixture.reads
        try Data("C\n".utf8).write(to: file)
        try await fixture.eventually { fixture.reads > reads && runs == 2 }
    }

    @Test func aNoteThatComesDuringARunGetsItsOwnRunAfterIt() async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        let hub = try fixture.createHub("A\n")
        fixture.countReads()
        var runs = 0, active = 0, overlapped = false
        store.reconcileOverride = { _ in
            runs += 1; active += 1
            if active > 1 { overlapped = true }
            if runs == 1 { try Data("x".utf8).write(to: hub.appendingPathComponent("inbox/hub/new.md")) }
            try await Task.sleep(for: .milliseconds(400))
            active -= 1
            return BacklogInboxReconcileReport()
        }
        store.start(model: fixture.model)
        try await fixture.eventually { runs == 2 && active == 0 }
        try await Task.sleep(for: .milliseconds(600))
        #expect(runs == 2 && !overlapped)
        #expect(try await fixture.inboxEvent() == nil)
    }

    /// No file changes here, so only the stored decision can cause the second run.
    @Test(arguments: [Duration.zero, .milliseconds(400)]) func aDecisionStoredDuringARunGetsARunAfterIt(rest: Duration) async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        _ = try fixture.createHub("A\n")
        fixture.countReads()
        var started = 0, active = 0, overlapped = false
        store.reconcileOverride = { [weak fixture] _ in
            started += 1; active += 1
            if active > 1 { overlapped = true }
            if started == 1, let fixture { fixture.store.inboxDecisionWasStored(fixture.model) }
            // Shorter and longer than the debounce of the inbox.
            try await Task.sleep(for: rest)
            active -= 1
            return BacklogInboxReconcileReport()
        }
        store.start(model: fixture.model)
        try await fixture.eventually { started == 2 && active == 0 }
        try await Task.sleep(for: .milliseconds(600))
        #expect(started == 2 && !overlapped)
    }

    /// `scripts/run-python-checks.py` does not list these tests, so they run here.
    @Test func thePythonTestsOfTheReconcilerPass() async throws {
        let folder = Fixture.script.deletingLastPathComponent()
        let runner = GitRunner(executable: SwitchboardMCPServers.pythonExecutable, timeout: 120, passesDirectoryFlag: false)
        let result = try await runner.run(["-B", folder.appendingPathComponent("test_backlog_inbox_reconciler.py").path], in: folder.path)
        print("test_backlog_inbox_reconciler.py: \(result.errors.suffix(200))")
        #expect(result.succeeded && result.errors.contains("Ran "), "\(result.errors)")
    }

    @Test func theInboxCardHasCountsAndSafeNames() {
        let problems = (1...6).map { BacklogInboxReconcileReport.Problem(file: "n\($0)\n<b>.md", reason: $0 == 1 ? "unsupported_mode" : "unmatched", title: "Secret title", detail: "Secret detail") }
        let detail = BacklogInboxReconcileReport(unprocessable: problems, promotionRequested: [.init(file: "p.md", reason: "promotion_refused")], lintOK: false).attentionDetail
        let lines = detail.split(separator: "\n")
        #expect(lines.count == 5 && lines[0].hasSuffix(": 1") && lines[1].hasSuffix(": 5") && lines[2].hasSuffix(": 1"))
        #expect(lines[4].contains("p.md, n1__b_.md, n2__b_.md, n3__b_.md, n4__b_.md") && !detail.contains("n5") && !detail.contains("Secret"))
    }

    @Test func theDateComesFromTheFileAndCountsAsAChange() async throws {
        let fixture = try Fixture(), store = fixture.store
        defer { fixture.finish() }
        try fixture.write("- [ ] **Dated** [raw] — text _(added 2026-12-30)_\n- [ ] **Undated** [raw] — text\n")
        await store.refreshAll(model: fixture.model)
        #expect(store.cards.map(\.added) == ["2026-12-30", nil] && store.cards.map(\.item.added) == ["2026-12-30", nil])
        let item = BacklogHostItem(source: "local", title: "T", readiness: "raw", itemKey: "k", contentHash: "h")
        var dated = item
        dated.added = "2026-12-30"
        #expect(BacklogHostSnapshot(items: [item]).hash != BacklogHostSnapshot(items: [dated]).hash)
    }

    @Test func aCardJoinsTheFileAndTheLedger() async throws {
        let fixture = try Fixture(), store = fixture.store, project = fixture.project
        defer { fixture.finish() }
        var closing = BacklogHostItem(source: "hub", title: "Closing", details: "text", readiness: "needs_decision", itemKey: "b", contentHash: "b1")
        closing.pendingClose = true
        let known = BacklogHostItem(source: "local", title: "Known", details: "text", readiness: "needs_decision", itemKey: "a", contentHash: "a1", added: "2026-12-30")
        let edited = BacklogHostItem(source: "local", title: "Edited", details: "new text", readiness: "ready", effort: "heavy", itemKey: "c", contentHash: "c2")
        store.listOverride = { _ in BacklogHostSnapshot(items: [known, closing, edited, edited]) }
        fixture.model.autonomyBacklogGrooming.protectedPathsOverride = { try AutonomyProtectedPaths.universal(extraPatterns: []) }
        for (key, hash) in [("a", "a1"), ("c", "c1")] {
            try await fixture.ledger.upsertBacklogWorkItem(.init(itemKey: key, projectID: project.id, source: "local", section: nil, title: key, contentHash: hash, backlogStatus: .ready, statusProvenance: .userUI,
                                                                 spec: .init(summary: "Summary", predictedFiles: ["AGENTS.md"], effort: "light"), updatedAt: Date()))
        }
        await store.refreshAll(model: fixture.model)
        #expect(store.cards.map(\.id) == ["a", "b", "c", "c#2"])
        let card = try #require(store.cards.first)
        #expect(card == BacklogCard(id: "a", projectID: project.id, projectName: project.name, item: known, effectiveStatus: .ready, added: "2026-12-30", zoneCode: "red", effortCode: "light",
                                    executionPhase: nil, originCode: "userUI", pendingInbox: false, summary: "Summary"))
        #expect(store.cards[1].pendingInbox && store.cards[1].effectiveStatus == .needsDecision && store.cards[1].originCode == nil && store.cards[1].zoneCode == nil)
        // What the ledger knows is about other content.
        #expect(store.cards[2].effectiveStatus == .needsDecision && store.cards[2].summary == "new text" && store.cards[2].effortCode == "heavy" && store.cards[2].originCode == nil)
    }

    private func card(_ title: String, tag: String? = nil, status: AutonomyBacklogStatus? = nil, added: String? = nil, zone: String? = nil, effort: String? = nil, phase: String? = nil,
                      hub: Bool = false, pending: Bool = false, project: UUID = UUID(), summary: String? = nil, needsAnswer: Bool = false) -> BacklogCard {
        BacklogCard(id: title, projectID: project, projectName: "Shop", item: .init(source: hub ? "hub" : "local", title: title, readiness: tag, file: "BACKLOG.md", itemKey: title, contentHash: "h"),
                    effectiveStatus: status, added: added, zoneCode: zone, effortCode: effort, executionPhase: phase, originCode: nil, pendingInbox: pending, summary: summary, needsAnswer: needsAnswer)
    }

    @Test func theFiltersSearchAndSort() {
        let project = UUID()
        let cards = [card("Later", status: .deferred, added: "2026-12-31"), card("Plain", added: "2026-12-01", zone: "green", summary: "Needle"), card("Raw", status: .raw, effort: "light", hub: true),
                     card("Go", status: .ready, added: "2026-12-30", zone: "red", project: project), card("Ask", status: .needsDecision, effort: "heavy"), card("Ask 2", status: .needsDecision)]
        func titles(_ change: (inout BacklogCardsFilter) -> Void) -> [String] {
            var filter = BacklogCardsFilter()
            change(&filter)
            return filter.apply(cards).map(\.item.title)
        }
        #expect(titles { _ in } == ["Ask", "Ask 2", "Go", "Raw", "Plain"])
        #expect(titles { $0.status = .all; $0.sort = .file } == cards.map(\.item.title))
        #expect(titles { $0.status = .all; $0.sort = .addedDesc } == ["Later", "Go", "Plain", "Raw", "Ask", "Ask 2"])
        #expect(titles { $0.status = .deferred } == ["Later"] && titles { $0.status = .untagged } == ["Plain"] && titles { $0.status = .needsDecision } == ["Ask", "Ask 2"])
        #expect(titles { $0.zone = .red } == ["Go"] && titles { $0.effort = .heavy } == ["Ask"] && titles { $0.projectID = project } == ["Go"])
        #expect(titles { $0.origin = .hub } == ["Raw"] && !titles { $0.origin = .local }.contains("Raw"))
        #expect(titles { $0.query = " needle " } == ["Plain"] && titles { $0.query = "shop" }.count == 5 && titles { $0.query = "nothing" }.isEmpty)
    }

    @Test func aCardOffersOnlyWhatFitsIt() {
        #expect(card("A", status: .raw).actions == [.approveReady, .defer, .waitingExternal, .closeDuplicate, .askCoordinator])
        #expect(card("A", status: .ready).actions == [.defer, .waitingExternal, .closeDuplicate, .askCoordinator])
        #expect(card("A", status: .deferred, zone: "red").actions == [.waitingExternal, .closeDuplicate, .askCoordinator])
        #expect(!card("A", status: .needsDecision, needsAnswer: true).actions.contains(.approveReady))
        for held in [card("A", phase: "running"), card("A", phase: "waiting_for_queue"), card("A", pending: true)] { #expect(held.actions == [.askCoordinator]) }
        #expect(card("A", phase: "dismissed").actions.contains(.approveReady))
    }

    @Test func aHubChangeWaitsForTheHubAtOnce() async throws {
        let fixture = try Fixture(), store = fixture.store, model = fixture.model, project = fixture.project
        defer { fixture.finish() }
        model.autonomyBacklogGrooming.script = Fixture.script
        let text = "# Hub\n\n### Shop\n\n- [ ] **Later** [raw] — text\n- [ ] **Twin** [needs_decision] — text\n"
        let hub = try fixture.createHub(text), inbox = hub.appendingPathComponent("inbox/hub")
        await store.refreshAll(model: model)
        func shown(_ title: String) throws -> BacklogCard { try #require(store.cards.first { $0.item.title == title }) }
        #expect(store.cards.map(\.pendingInbox) == [false, false])
        let old = try shown("Later")
        try await model.performBacklogCardAction(projectID: project.id, cardID: old.id, contentHash: old.item.contentHash, .defer)
        let twin = try shown("Twin")
        try await model.performBacklogCardAction(projectID: project.id, cardID: twin.id, contentHash: twin.item.contentHash, .closeDuplicate)
        #expect(store.cards.map(\.pendingInbox) == [true, true] && store.acting.isEmpty)
        #expect(try shown("Later").actions == [.askCoordinator])
        // A second click has nothing to do, and only notes were written.
        await #expect(throws: ClientFailure.self) { try await model.performBacklogCardAction(projectID: project.id, cardID: old.id, contentHash: old.item.contentHash, .defer) }
        #expect(try String(contentsOf: hub.appendingPathComponent("wiki/backlog.md"), encoding: .utf8) == text)
        let notes = try FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)
        let bodies = try notes.map { try String(contentsOf: $0, encoding: .utf8) }
        #expect(notes.count == 2 && bodies.contains { $0.contains("Duplicate") } && !bodies.contains { $0.contains("[ready]") })
        // It survives a read, and ends with the notes.
        await store.refreshAll(model: model)
        #expect(store.cards.map(\.pendingInbox) == [true, true])
        for note in notes { try FileManager.default.removeItem(at: note) }
        await store.refreshAll(model: model)
        #expect(store.cards.map(\.pendingInbox) == [false, false])
    }

    @Test func theWebActsOnWhatItSees() async throws {
        let fixture = try Fixture(), store = fixture.store, model = fixture.model, project = fixture.project
        defer { fixture.finish() }
        model.autonomyBacklogGrooming.script = Fixture.script
        try fixture.write("- [ ] **Go** [raw] — text\n- [ ] **Twin** [raw] — text\n- [ ] **Wait** [raw] — text\n")
        await store.refreshAll(model: model)
        func click(_ title: String, _ action: RemoteBacklogCardEntry.Action, digest: String? = nil, in owner: UUID? = nil) async throws -> String {
            let card = try #require(store.cards.first { $0.item.title == title })
            return try await model.executeRemote(.backlogCardAction(owner: "o", device: "d", project: (owner ?? project.id).uuidString, card: card.id, action: action, digest: digest ?? card.item.contentHash))
        }
        await #expect(throws: RemoteFailure.self) { try await click("Go", .approveReady, in: UUID()) }
        await #expect(throws: RemoteFailure.self) { try await click("Go", .approveReady, digest: "old") }
        #expect(try await click("Go", .approveReady) == "submitted")
        #expect(try await click("Twin", .closeDuplicate) == "submitted")
        #expect(try await click("Wait", .waitingExternal) == "submitted")
        let text = try String(contentsOf: fixture.folder.appendingPathComponent("BACKLOG.md"), encoding: .utf8)
        #expect(text.contains("- [ ] **Go** [ready]") && text.contains("- [x] **Twin** [raw]") && text.contains("Duplicate") && text.contains("- [ ] **Wait** [waiting_external]"))
        #expect(store.cards.map(\.effectiveStatus) == [.ready, .waitingExternal] && store.cards.allSatisfy { !$0.pendingInbox })
        #expect(model.autonomyBacklogExecutor.runs.isEmpty)
    }
}
