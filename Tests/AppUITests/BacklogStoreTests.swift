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
    func finish() { store.stop(); try? FileManager.default.removeItem(at: root) }
}

@Suite @MainActor struct BacklogStoreTests {
    @Test func theDefaultTimes() {
        let store = BacklogStore()
        #expect(store.debounceInterval == .seconds(2) && store.fallbackPollInterval == .seconds(60) && !store.watcherActive)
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
}
