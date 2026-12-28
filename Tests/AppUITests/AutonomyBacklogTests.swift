import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// Decisions of the user about backlog items, through the real `backlog.py`.
@Suite @MainActor struct AutonomyBacklogTests {
    @MainActor private struct Fixture {
        let base: CoordinatorAutomationFixture
        var model: WorkspaceModel { base.model }
        var file: URL { URL(fileURLWithPath: base.project.path).appendingPathComponent("BACKLOG.md") }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("ChatDirectoryRuntime/backlog.py")

        init(_ backlog: String) async throws {
            base = try await CoordinatorAutomationFixture()
            try Data(backlog.utf8).write(to: file)
        }
        func text() throws -> String { try String(contentsOf: file, encoding: .utf8) }
        @discardableResult func update(_ status: AutonomyBacklogStatus?, item: String = "Fix", origin: BacklogStatusUpdateOrigin,
                                       _ change: (inout BacklogUpdateRequest) -> Void = { _ in }) async throws -> BacklogUpdateResult {
            var request = BacklogUpdateRequest(projectID: base.project.id, item: item, status: status)
            change(&request)
            return try await model.updateBacklogItem(request, origin: origin, script: script)
        }
        func ledger() async throws -> [CapabilityDecision] { try await model.capabilityLedger.recent(days: 1).filter { $0.tool == "autonomy_backlog" } }
        func item(_ result: BacklogUpdateResult) async throws -> AutonomyBacklogWorkItem? {
            try await model.autonomyIntake.ledger.backlogWorkItem(key: #require(result.itemKey))
        }
        func effective(_ tag: AutonomyBacklogStatus?, _ result: BacklogUpdateResult, hash: String? = nil) async -> AutonomyBacklogStatus? {
            await model.resolveEffectiveBacklogStatus(projectID: base.project.id, source: result.source, section: result.section, title: result.title,
                                                      fileTag: tag, currentContentHash: hash ?? result.contentHash)
        }
    }

    @Test func aClickMakesAnItemReadyAndIsRemembered() async throws {
        let fixture = try await Fixture("## Work\n- [ ] **Fix** [needs_decision] [light] — text _(added 2026-12-01)_\n")
        let result = try await fixture.update(.ready, origin: .userUI) { $0.expectedContentHash = AutonomyBacklogKey.contentHash(title: "Fix", details: "text") }
        #expect(try fixture.text() == "## Work\n- [ ] **Fix** [ready] [light] — text _(added 2026-12-01)_\n")
        // The app finds the item by the key that Python gave it.
        #expect(result.itemKey == AutonomyBacklogKey.itemKey(projectID: fixture.base.project.id, source: "local", section: "Work", title: "Fix"))
        let item = try #require(try await fixture.item(result))
        #expect(item.backlogStatus == .ready && item.statusProvenance == .userUI && item.userDecision?.status == .ready && item.projectID == fixture.base.project.id)
        #expect(await fixture.effective(.ready, result) == .ready)
        #expect(await fixture.effective(.ready, result, hash: "edited") == .needsDecision)
        let row = try #require(try await fixture.ledger().first)
        #expect(row.source == "autonomy" && row.capability == .writeInProject && row.decision == .allowed && row.reason == "autonomyBacklogStatusUpdated")
        #expect(row.projectID == fixture.base.project.id && row.target == "ready Fix")
        await fixture.base.remove()
    }

    @Test func onlyAMessageOfTheUserInTheCoordinatorChatConfirms() async throws {
        let backlog = "- [ ] **Fix** [needs_decision]\n- [ ] **New** [raw]\n", fixture = try await Fixture(backlog), coordinator = fixture.model.coordinator
        coordinator.registerTrigger(.user, for: "asked", chatID: "boss")
        coordinator.registerTrigger(.appInitiated, for: "continued", chatID: "boss")
        coordinator.registerTrigger(.autonomous(kind: .digest, allowedChatIDs: []), for: "digest", chatID: "boss")
        let unverified: [BacklogStatusUpdateOrigin] = [.background, .userCoordinatorTurn(chatID: "a", messageID: "asked"), .userCoordinatorTurn(chatID: "boss", messageID: "unknown"),
                                                       .userCoordinatorTurn(chatID: "boss", messageID: "continued"), .userCoordinatorTurn(chatID: "boss", messageID: "digest")]
        for origin in unverified {
            for title in ["Fix", "New"] {
                // The script does not exist: the refusal comes before it would run.
                await #expect(throws: ClientFailure.self) {
                    try await fixture.model.updateBacklogItem(.init(projectID: fixture.base.project.id, item: title, status: .ready), origin: origin, script: URL(fileURLWithPath: "/nonexistent.py"))
                }
            }
        }
        #expect(try fixture.text() == backlog)
        let rows = try await fixture.ledger()
        #expect(rows.count == unverified.count * 2 && rows.allSatisfy { $0.reason == "autonomyBacklogPromotionRefused" && $0.decision == .denied && $0.source == "autonomy" && $0.capability == .writeInProject })
        #expect(try await fixture.model.autonomyIntake.ledger.backlogWorkItems(projectID: fixture.base.project.id).isEmpty)

        let result = try await fixture.update(.ready, origin: .userCoordinatorTurn(chatID: "boss", messageID: "asked"))
        #expect(try await fixture.item(result)?.statusProvenance == .userCoordinatorTurn)
        #expect(try await fixture.ledger().contains { $0.decision == .allowed && $0.chatID == "boss" })
        await fixture.base.remove()
    }

    @Test func aBackgroundChangeIsOnlyATagAndEndsAnOlderDecision() async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw]\n")
        try await fixture.update(.ready, origin: .userUI)
        // The user's own remark keeps the decision, a remark of the app does not.
        let own = try await fixture.update(nil, origin: .userUI) { $0.detailsAppend = "mine" }
        #expect(await fixture.effective(.ready, own) == .ready)
        let foreign = try await fixture.update(nil, origin: .background) { $0.detailsAppend = "foreign" }
        #expect(try await fixture.item(foreign)?.statusProvenance == .fileTag)
        #expect(await fixture.effective(.ready, foreign) == .needsDecision)
        // Nor does a remark of the user confirm a tag that somebody else wrote.
        let remark = try await fixture.update(nil, origin: .userUI) { $0.detailsAppend = "late" }
        #expect(await fixture.effective(.ready, remark) == .needsDecision)
        let deferred = try await fixture.update(.deferred, origin: .background)
        #expect(try await fixture.item(deferred)?.statusProvenance == .fileTag)
        #expect(await fixture.effective(.deferred, deferred) == .deferred)
        await fixture.base.remove()
    }

    @Test func aHubInboxGetsANoteWhileTheDecisionCountsAtOnce() async throws {
        let fixture = try await Fixture(""), hub = fixture.base.root.appendingPathComponent("hub")
        try FileManager.default.createDirectory(at: hub.appendingPathComponent("inbox"), withIntermediateDirectories: true)
        let hubFile = hub.appendingPathComponent("BACKLOG.md"), content = "### Shop\n- [ ] **Fix** [needs_decision]\n"
        try Data(content.utf8).write(to: hubFile)
        #expect(fixture.model.updateBacklogHub(.init(hubPath: hub.path, backlogFile: "BACKLOG.md", inboxFolder: "inbox")) == nil)
        let result = try await fixture.update(.ready, origin: .userUI) { $0.source = "hub" }
        let note = hub.appendingPathComponent(try #require(result.noteFile))
        #expect(result.mode == "inbox" && FileManager.default.fileExists(atPath: note.path))
        #expect(try String(contentsOf: hubFile, encoding: .utf8) == content)
        #expect(await fixture.effective(.needsDecision, result) == .ready)
        await fixture.base.remove()
    }

    @Test func aDecisionSurvivesTheHubApplyingItsNoteButNoOtherEdit() async throws {
        let fixture = try await Fixture(""), hub = fixture.base.root.appendingPathComponent("hub"), ledger = fixture.model.autonomyIntake.ledger
        try FileManager.default.createDirectory(at: hub.appendingPathComponent("inbox"), withIntermediateDirectories: true)
        let hubFile = hub.appendingPathComponent("BACKLOG.md"), content = "### Shop\n- [ ] **Fix** [needs_decision] [light] — text _(added 2026-12-01)_\n"
        try Data(content.utf8).write(to: hubFile)
        #expect(fixture.model.updateBacklogHub(.init(hubPath: hub.path, backlogFile: "BACKLOG.md", inboxFolder: "inbox")) == nil)
        let statusOnly = try await fixture.update(.ready, origin: .userUI) { $0.source = "hub" }
        #expect(statusOnly.expectedAppliedContentHash == nil)

        let result = try await fixture.update(.ready, origin: .userUI) { $0.source = "hub"; $0.detailsAppend = "Use A" }
        let applied = AutonomyBacklogKey.contentHash(title: "Fix", details: "text Use A")
        #expect(result.expectedAppliedContentHash == applied && result.contentHash == AutonomyBacklogKey.contentHash(title: "Fix", details: "text"))
        #expect(try String(contentsOf: hubFile, encoding: .utf8) == content)
        #expect(try String(contentsOf: hub.appendingPathComponent(#require(result.noteFile)), encoding: .utf8).contains("verbatim"))
        let decided = try #require(try await fixture.item(result))
        #expect(decided.contentHash == result.contentHash && decided.userDecision?.pendingAppliedContentHash == applied)

        func reconcile(_ details: String) async throws -> AutonomyBacklogWorkItem? {
            let entry = AutonomyBacklogSnapshotEntry(itemKey: decided.itemKey, section: result.section, title: "Fix", contentHash: AutonomyBacklogKey.contentHash(title: "Fix", details: details), fileTag: .ready)
            try await ledger.reconcileBacklogSnapshot(projectID: fixture.base.project.id, source: "hub", items: [entry])
            return try await fixture.item(result)
        }
        #expect(try await reconcile("text Use A and B") == decided)
        #expect(await fixture.effective(.ready, result, hash: AutonomyBacklogKey.contentHash(title: "Fix", details: "text Use A and B")) == .needsDecision)
        #expect(await fixture.effective(.ready, result, hash: applied) == .ready)
        let advanced = try #require(try await reconcile("text Use A"))
        #expect(advanced.contentHash == applied && advanced.statusProvenance == .userUI && advanced.backlogStatus == .ready)
        #expect(advanced.userDecision != nil && advanced.userDecision?.pendingAppliedContentHash == nil)
        await fixture.base.remove()
    }

    @Test func aRefusedUpdateChangesNothing() async throws {
        let backlog = "- [ ] **Fix** [raw]\n- [ ] **Twin** [raw]\n- [ ] **Twin** [raw]\n", fixture = try await Fixture(backlog)
        await #expect(throws: ClientFailure.self) { try await fixture.update(.ready, origin: .userUI) { $0.expectedContentHash = String(repeating: "0", count: 64) } }
        await #expect(throws: ClientFailure.self) { try await fixture.update(.ready, item: "Twin", origin: .userUI) }
        await #expect(throws: ClientFailure.self) { try await fixture.update(.ready, item: "Missing", origin: .userUI) }
        await #expect(throws: ClientFailure.self) { try await fixture.model.updateBacklogItem(.init(projectID: UUID(), item: "Fix", status: .ready), origin: .userUI, script: fixture.script) }
        #expect(try fixture.text() == backlog)
        #expect(try await fixture.ledger().isEmpty)
        #expect(try await fixture.model.autonomyIntake.ledger.backlogWorkItems(projectID: fixture.base.project.id).isEmpty)
        await fixture.base.remove()
    }

    @Test func onlyAConfirmedDecisionLetsTheScriptPromote() {
        let project = Project(path: "/tmp/Shop"), script = URL(fileURLWithPath: "/app/backlog.py"), hub = BacklogHubConfig(hubPath: "/tmp/hub", backlogFile: "b.md", inboxFolder: "inbox")
        let plain = BacklogHostWriter.arguments(script: script, project: project, ownerID: project.id, hub: nil, allowPromotion: false)
        #expect(Array(plain.prefix(4)) == ["-I", "-B", "/app/backlog.py", "--host-update"] && !plain.contains("--allow-promotion") && !plain.contains("--hub-dir"))
        let confirmed = BacklogHostWriter.arguments(script: script, project: project, ownerID: project.id, hub: hub, allowPromotion: true)
        #expect(confirmed.contains("--allow-promotion") && confirmed.contains("--hub-inbox=inbox"))
    }

    // MARK: - Closing

    @Test func theAppClosesALocalItem() async throws {
        let fixture = try await Fixture("## Work\n- [ ] **Fix** [ready] — text\n- [ ] **Next** [raw]\n"), project = fixture.base.project
        let hash = AutonomyBacklogKey.contentHash(title: "Fix", details: "text"), closer = BacklogHostCloser(script: fixture.script)
        let result = try await closer.close(.init(item: "Fix", resolution: "Published abc", expectedContentHash: hash), project: project, ownerID: project.id, hub: nil)
        #expect(result.source == "local" && result.mode == "direct" && result.file == "BACKLOG.md" && result.noteFile == nil && result.contentHash == hash)
        #expect(result.itemKey == AutonomyBacklogKey.itemKey(projectID: project.id, source: "local", section: "Work", title: "Fix"))
        let text = try fixture.text()
        #expect(text.hasPrefix("## Work\n- [x] **Fix** [ready] — text — done ") && text.hasSuffix(": Published abc\n- [ ] **Next** [raw]\n"))
        await fixture.base.remove()
    }

    @Test func aHubInboxGetsACloseNote() async throws {
        let fixture = try await Fixture(""), project = fixture.base.project, hub = fixture.base.root.appendingPathComponent("hub")
        try FileManager.default.createDirectory(at: hub.appendingPathComponent("inbox"), withIntermediateDirectories: true)
        let hubFile = hub.appendingPathComponent("BACKLOG.md"), content = "### \(project.name)\n- [ ] **Fix** [ready]\n"
        try Data(content.utf8).write(to: hubFile)
        let config = BacklogHubConfig(hubPath: hub.path, backlogFile: "BACKLOG.md", inboxFolder: "inbox")
        let result = try await BacklogHostCloser(script: fixture.script).close(.init(item: "Fix", source: "hub"), project: project, ownerID: project.id, hub: config)
        #expect(result.source == "hub" && result.mode == "inbox" && result.file == nil)
        #expect(FileManager.default.fileExists(atPath: hub.appendingPathComponent(try #require(result.noteFile)).path))
        #expect(try String(contentsOf: hubFile, encoding: .utf8) == content)
        await fixture.base.remove()
    }

    @Test func aRefusedCloseChangesNothing() async throws {
        let backlog = "- [ ] **Fix** [ready] — edited\n- [ ] **Twin**\n- [ ] **Twin**\n", fixture = try await Fixture(backlog), project = fixture.base.project
        let seen = AutonomyBacklogKey.contentHash(title: "Fix", details: "text")
        for (code, request) in [("conflict", BacklogCloseRequest(item: "Fix", expectedContentHash: seen)), ("ambiguous", .init(item: "Twin")), ("not_found", .init(item: "Missing"))] {
            let error = await #expect(throws: ClientFailure.self) {
                try await BacklogHostCloser(script: fixture.script).close(request, project: project, ownerID: project.id, hub: nil)
            }
            #expect(error?.localizedDescription == BacklogHostWriter.message(code: code, detail: "").localizedDescription)
        }
        #expect(try fixture.text() == backlog)
        await fixture.base.remove()
    }

    @Test func aCloseNamesItsActionAndOnlyTheGivenFields() throws {
        let project = Project(path: "/tmp/Shop"), hub = BacklogHubConfig(hubPath: "/tmp/hub", backlogFile: "b.md", inboxFolder: "inbox")
        let arguments = BacklogHostCloser.arguments(script: URL(fileURLWithPath: "/app/backlog.py"), project: project, ownerID: project.id, hub: hub)
        #expect(Array(arguments.prefix(4)) == ["-I", "-B", "/app/backlog.py", "--host-close"] && !arguments.contains("--allow-promotion"))
        #expect(arguments.contains(project.id.uuidString.lowercased()) && arguments.contains("--hub-file=b.md") && arguments.contains("--hub-inbox=inbox"))
        func fields(_ request: BacklogCloseRequest) throws -> [String: String] { try JSONDecoder().decode([String: String].self, from: BacklogHostCloser.input(request)) }
        #expect(try fields(.init(item: "Fix")) == ["item": "Fix", "source": "auto"])
        #expect(try fields(.init(item: "Fix", resolution: "Done", expectedContentHash: "h", source: "hub", targetProject: "Shop"))
            == ["item": "Fix", "resolution": "Done", "expected_content_hash": "h", "source": "hub", "project": "Shop"])
    }
}
