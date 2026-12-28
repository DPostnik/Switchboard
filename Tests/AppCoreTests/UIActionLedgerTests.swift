import Foundation
import Testing
@testable import AppCore

@Suite("UIActionLedger")
struct UIActionLedgerTests {
    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ui-action-ledger-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func recordsFlushesAndReadsMacAndWebEvents() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(UIActionLedger.fileName)
        let ledger = UIActionLedger(file: file, flushDelay: .milliseconds(20))
        let projectID = UUID()
        let now = Date()

        await ledger.record(UIActionEvent(
            date: now.addingTimeInterval(-10),
            surface: .mac,
            sessionID: "mac-sess-1",
            screen: UIElementID.screenOverviewProjects,
            elementID: UIElementID.navScreenView,
            action: .screenView,
            category: .navigation,
            projectID: projectID,
            outcome: "from:chat",
            durationMs: 420
        ))
        await ledger.record(UIActionEvent(
            date: now,
            surface: .web,
            sessionID: "web-sess-1",
            screen: UIElementID.screenChat,
            elementID: UIElementID.planStepRetry,
            action: .retry,
            category: .plan,
            frictionSignal: .manualPlanRetry,
            projectID: projectID,
            chatID: "chat-123",
            targetID: "plan-1:step-2",
            durationMs: 1850
        ))

        let count = try await ledger.count()
        #expect(count == 2)

        let recent = try await ledger.recent(days: 1, limit: 10)
        #expect(recent.count == 2)
        #expect(recent[0].surface == .web)
        #expect(recent[0].elementID == UIElementID.planStepRetry)
        #expect(recent[0].frictionSignal == .manualPlanRetry)
        #expect(recent[0].durationMs == 1850)
        #expect(recent[1].surface == .mac)
        #expect(recent[1].screen == UIElementID.screenOverviewProjects)
        #expect(recent[1].projectID == projectID)
    }

    @Test func sanitizesControlCharactersAndCapsLengths() {
        let dirty = "hello\n\tsecret\u{0007}_" + String(repeating: "x", count: 200)
        let event = UIActionEvent(
            surface: .mac,
            sessionID: dirty,
            screen: dirty,
            elementID: dirty,
            action: .click,
            category: .card,
            chatID: dirty,
            targetID: dirty,
            outcome: dirty,
            durationMs: -50
        )
        #expect(!event.sessionID.contains("\n"))
        #expect(event.sessionID.utf8.count <= UIActionEvent.maxTokenBytes)
        #expect(event.screen.utf8.count <= UIActionEvent.maxTokenBytes)
        #expect(event.elementID.utf8.count <= UIActionEvent.maxIdentifierBytes)
        #expect((event.chatID?.utf8.count ?? 0) <= UIActionEvent.maxIdentifierBytes)
        #expect((event.targetID?.utf8.count ?? 0) <= UIActionEvent.maxIdentifierBytes)
        #expect((event.outcome?.utf8.count ?? 0) <= UIActionEvent.maxTokenBytes)
        #expect(event.durationMs == 0)
    }

    @Test func sweepRotatesEventsOlderThanThirtyDays() async throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(UIActionLedger.fileName)
        let ledger = UIActionLedger(file: file)
        let now = Date()

        let expired = UIActionEvent(
            date: now.addingTimeInterval(-(UIActionLedger.rawRetention + 3_600)),
            surface: .mac,
            sessionID: "old-sess",
            screen: UIElementID.screenArchive,
            elementID: UIElementID.navScreenView,
            action: .screenView,
            category: .navigation
        )
        let fresh = UIActionEvent(
            date: now.addingTimeInterval(-3_600),
            surface: .web,
            sessionID: "fresh-sess",
            screen: UIElementID.screenChat,
            elementID: UIElementID.chatSend,
            action: .submit,
            category: .chat
        )
        await ledger.recordBatch([expired, fresh])
        try await ledger.sweep(now: now)

        let remaining = try await ledger.recent(days: 60, limit: 10)
        #expect(remaining.count == 1)
        #expect(remaining[0].sessionID == "fresh-sess")
    }

    @Test func remoteUIActionsCommandValidatesAndMapsToWebEvents() throws {
        let owner = UUID().uuidString.lowercased()
        let device = UUID().uuidString.lowercased()
        let project = UUID().uuidString.lowercased()
        let nowMs = Date().timeIntervalSince1970 * 1000
        let raw = RemoteUIActionEvent(
            ts: nowMs,
            session: "web-sess-42",
            screen: UIElementID.screenOverviewProjects,
            element: UIElementID.overviewAutoReadyCancel,
            action: UIActionKind.cancel.rawValue,
            category: UIActionCategory.autonomy.rawValue,
            friction: UIFrictionSignal.autoReadyCancelled.rawValue,
            project: project,
            target: "item-9",
            durationMs: 900
        )

        let command = try RemoteCommand.uiActions(owner: owner, device: device, project: project, session: "web-sess-42", events: [raw])
        #expect(command.kind == RemoteCommand.controlKind)
        #expect(command.chat == RemoteControl.uiActionsChatPrefix + "web-sess-42")
        let decoded = try command.control()
        #expect(decoded.action == RemoteControl.uiActions)
        #expect(decoded.events?.count == 1)

        let mapped = try #require(decoded.events?.first?.toUIActionEvent())
        #expect(mapped.surface == .web)
        #expect(mapped.elementID == UIElementID.overviewAutoReadyCancel)
        #expect(mapped.frictionSignal == .autoReadyCancelled)
        #expect(mapped.projectID?.uuidString.lowercased() == project)

        // Reject unknown friction signal.
        let invalidFriction = RemoteUIActionEvent(
            ts: nowMs, session: "s", screen: "chat", element: "chat.send",
            action: "submit", category: "chat", friction: "not_a_signal"
        )
        #expect(throws: RemoteFailure.self) {
            _ = try RemoteCommand.uiActions(owner: owner, device: device, project: project, session: "s", events: [invalidFriction])
        }

        // Reject oversized batch.
        let tooMany = Array(repeating: raw, count: RemoteControl.maxUIActionsPerBatch + 1)
        #expect(throws: RemoteFailure.self) {
            _ = try RemoteCommand.uiActions(owner: owner, device: device, project: project, session: "s", events: tooMany)
        }
    }
}
