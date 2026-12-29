import Foundation
import Testing
import AppCore
@testable import AppUI

@Suite("UIActionTracking")
struct UIActionTrackingTests {
    @MainActor
    private func makeModel(root: URL, project: Project) async throws -> WorkspaceModel {
        let store = AppStore(file: root.appendingPathComponent("meta.sqlite"))
        let model = WorkspaceModel(
            agents: [],
            store: store,
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("capability.sqlite")),
            uiActionLedger: UIActionLedger(file: root.appendingPathComponent(UIActionLedger.fileName), flushDelay: .milliseconds(10)),
            summaryResources: nil,
            summaryHome: root,
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
        )
        model.state.projects = [project]
        try await store.save(model.state)
        return model
    }

    @Test @MainActor func recordsScreenSwitchesQuickBackAndRepeatedClickFriction() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-tracking-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let project = Project(path: root.path)
        let model = try await makeModel(root: root, project: project)

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        model.recordLocationChangeUIAction(previous: nil, next: .overview(.home), now: t0)
        model.recordLocationChangeUIAction(previous: .overview(.home), next: .overviewProject(project.id), now: t0.addingTimeInterval(2.0))
        // Back within 5 seconds triggers quick_back_navigation friction.
        model.recordHistoryNavigationUIAction(step: -1, now: t0.addingTimeInterval(4.0))
        // Clicking the same element twice within 2.5 seconds triggers repeated_click friction.
        model.recordUIAction(elementID: UIElementID.overviewCardAction, action: .click, category: .card, projectID: project.id, now: t0.addingTimeInterval(10.0))
        model.recordUIAction(elementID: UIElementID.overviewCardAction, action: .click, category: .card, projectID: project.id, now: t0.addingTimeInterval(11.0))

        // Wait briefly for detached record tasks to enqueue, then flush and verify.
        try await Task.sleep(for: .milliseconds(60))
        let events = try await model.uiActionLedger.recent(days: 3650, limit: 20).reversed()
        let list = Array(events)
        #expect(list.count == 5)
        #expect(list[0].screen == UIElementID.screenOverviewProjects)
        #expect(list[1].screen == UIElementID.screenOverviewProject)
        #expect(list[1].outcome == "from:\(UIElementID.screenOverviewProjects)")
        #expect(list[1].durationMs == 2000)
        #expect(list[2].elementID == UIElementID.navBack)
        #expect(list[2].frictionSignal == .quickBackNavigation)
        #expect(list[3].elementID == UIElementID.overviewCardAction)
        #expect(list[3].frictionSignal == nil)
        #expect(list[4].elementID == UIElementID.overviewCardAction)
        #expect(list[4].frictionSignal == .repeatedClick)
    }

    @Test @MainActor func ingestsWebUIActionsControlCommand() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-remote-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let project = Project(path: root.path)
        let model = try await makeModel(root: root, project: project)

        let event = RemoteUIActionEvent(
            ts: Date().timeIntervalSince1970 * 1000,
            session: "web-tab-1",
            screen: UIElementID.screenChat,
            element: UIElementID.planStepRetry,
            action: UIActionKind.retry.rawValue,
            category: UIActionCategory.plan.rawValue,
            friction: UIFrictionSignal.manualPlanRetry.rawValue,
            project: project.id.uuidString,
            target: "plan-a:step-1",
            durationMs: 1200
        )
        let cmd = try RemoteCommand.uiActions(
            owner: UUID().uuidString.lowercased(),
            device: UUID().uuidString.lowercased(),
            project: project.id.uuidString,
            session: "web-tab-1",
            events: [event]
        )
        let result = try await model.executeRemote(cmd)
        #expect(result == "submitted")

        let stored = try await model.uiActionLedger.recent(days: 1, limit: 10)
        #expect(stored.count == 1)
        #expect(stored[0].surface == .web)
        #expect(stored[0].sessionID == "web-tab-1")
        #expect(stored[0].elementID == UIElementID.planStepRetry)
        #expect(stored[0].frictionSignal == .manualPlanRetry)
    }

    @Test func queryUIActionsMCPToolReturnsSummaryEventsAndFlows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-mcp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let ledger = UIActionLedger(file: root.appendingPathComponent(UIActionLedger.fileName))
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        await ledger.recordBatch([
            UIActionEvent(date: t0, surface: .mac, sessionID: "s1", screen: UIElementID.screenOverviewProjects,
                          elementID: UIElementID.navScreenView, action: .screenView, category: .navigation),
            UIActionEvent(date: t0.addingTimeInterval(3), surface: .mac, sessionID: "s1", screen: UIElementID.screenChat,
                          elementID: UIElementID.planStepRetry, action: .retry, category: .plan,
                          frictionSignal: .manualPlanRetry, targetID: "plan-1:step-1", durationMs: 3000),
            UIActionEvent(date: t0.addingTimeInterval(400), surface: .web, sessionID: "s2", screen: UIElementID.screenOverviewProjects,
                          elementID: UIElementID.overviewAutoReadyCancel, action: .cancel, category: .autonomy,
                          frictionSignal: .autoReadyCancelled, durationMs: 500),
        ])
        await ledger.flush()

        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let server = repoRoot.appendingPathComponent("ChatDirectoryRuntime/server.py")

        func callTool(_ args: [String: Any]) throws -> [String: Any] {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [server.path, "--root", root.path, "--app-state"]
            let inPipe = Pipe(), outPipe = Pipe()
            proc.standardInput = inPipe; proc.standardOutput = outPipe
            try proc.run()
            let req: [String: Any] = [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "query_ui_actions", "arguments": args],
            ]
            let data = try JSONSerialization.data(withJSONObject: req)
            inPipe.fileHandleForWriting.write(data)
            inPipe.fileHandleForWriting.write(Data("\n".utf8))
            try inPipe.fileHandleForWriting.close()
            let output = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let envelope = try #require(JSONSerialization.jsonObject(with: output) as? [String: Any])
            let result = try #require(envelope["result"] as? [String: Any])
            let content = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
            return try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        }

        let summary = try callTool(["mode": "summary"])
        #expect(summary["total_events"] as? Int == 3)
        #expect(summary["unique_sessions"] as? Int == 2)
        #expect(summary["friction_events"] as? Int == 2)
        let bySurface = try #require(summary["by_surface"] as? [String: Int])
        #expect(bySurface["mac"] == 2)
        #expect(bySurface["web"] == 1)

        let frictionEvents = try callTool(["mode": "events", "friction_only": true, "surface": "mac"])
        #expect(frictionEvents["total"] as? Int == 1)

        let flows = try callTool(["mode": "flows"])
        #expect(flows["total"] as? Int == 2)
        let flowList = try #require(flows["flows"] as? [[String: Any]])
        let macFlow = try #require(flowList.first { ($0["session_id"] as? String) == "s1" })
        #expect(macFlow["step_count"] as? Int == 2)
        #expect(macFlow["duration_ms"] as? Int == 3000)
    }

    @Test @MainActor func endToEndWebFlowAppearsInQueryUIActionsSummaryEventsAndFlows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ui-web-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let project = Project(path: root.path)
        let model = try await makeModel(root: root, project: project)

        let baseMs = Date().timeIntervalSince1970 * 1000 - 10_000
        let session = "web-flow-session"
        let batch = [
            RemoteUIActionEvent(
                ts: baseMs, session: session, screen: UIElementID.screenOverviewProjects,
                element: UIElementID.navScreenView, action: UIActionKind.screenView.rawValue,
                category: UIActionCategory.navigation.rawValue, project: project.id.uuidString
            ),
            RemoteUIActionEvent(
                ts: baseMs + 1500, session: session, screen: UIElementID.screenOverviewNeedsYou,
                element: UIElementID.navScreenView, action: UIActionKind.screenView.rawValue,
                category: UIActionCategory.navigation.rawValue, project: project.id.uuidString,
                target: "decisions", outcome: "from:overview.projects", durationMs: 1500
            ),
            RemoteUIActionEvent(
                ts: baseMs + 3000, session: session, screen: UIElementID.screenOverviewNeedsYou,
                element: UIElementID.navBack, action: UIActionKind.click.rawValue,
                category: UIActionCategory.navigation.rawValue,
                friction: UIFrictionSignal.quickBackNavigation.rawValue,
                project: project.id.uuidString, outcome: "to_overview", durationMs: 1500
            ),
            RemoteUIActionEvent(
                ts: baseMs + 5000, session: session, screen: UIElementID.screenChat,
                element: UIElementID.chatSend, action: UIActionKind.submit.rawValue,
                category: UIActionCategory.chat.rawValue, project: project.id.uuidString,
                chat: "chat-web-1", durationMs: 2000
            ),
        ]

        let cmd = try RemoteCommand.uiActions(
            owner: UUID().uuidString.lowercased(),
            device: UUID().uuidString.lowercased(),
            project: project.id.uuidString,
            session: session,
            events: batch
        )
        #expect(try await model.executeRemote(cmd) == "submitted")
        await model.uiActionLedger.flush()

        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let server = repoRoot.appendingPathComponent("ChatDirectoryRuntime/server.py")

        func callTool(_ args: [String: Any]) throws -> [String: Any] {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            proc.arguments = [server.path, "--root", root.path, "--app-state"]
            let inPipe = Pipe(), outPipe = Pipe()
            proc.standardInput = inPipe; proc.standardOutput = outPipe
            try proc.run()
            let req: [String: Any] = [
                "jsonrpc": "2.0", "id": 1, "method": "tools/call",
                "params": ["name": "query_ui_actions", "arguments": args],
            ]
            let data = try JSONSerialization.data(withJSONObject: req)
            inPipe.fileHandleForWriting.write(data)
            inPipe.fileHandleForWriting.write(Data("\n".utf8))
            try inPipe.fileHandleForWriting.close()
            let output = outPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            let envelope = try #require(JSONSerialization.jsonObject(with: output) as? [String: Any])
            let result = try #require(envelope["result"] as? [String: Any])
            let content = try #require((result["content"] as? [[String: Any]])?.first?["text"] as? String)
            return try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        }

        let summary = try callTool(["mode": "summary", "surface": "web"])
        #expect(summary["total_events"] as? Int == 4)
        #expect(summary["unique_sessions"] as? Int == 1)
        #expect(summary["friction_events"] as? Int == 1)
        let bySurface = try #require(summary["by_surface"] as? [String: Int])
        #expect(bySurface["web"] == 4)

        let events = try callTool(["mode": "events", "surface": "web"])
        #expect(events["total"] as? Int == 4)
        let eventRows = try #require(events["events"] as? [[String: Any]])
        #expect(eventRows.contains { ($0["element_id"] as? String) == UIElementID.navBack && ($0["friction_signal"] as? String) == "quick_back_navigation" })

        let flows = try callTool(["mode": "flows", "surface": "web"])
        #expect(flows["total"] as? Int == 1)
        let flowList = try #require(flows["flows"] as? [[String: Any]])
        let webFlow = try #require(flowList.first)
        #expect(webFlow["surface"] as? String == "web")
        #expect(webFlow["session_id"] as? String == session)
        #expect(webFlow["step_count"] as? Int == 4)
        let steps = try #require(webFlow["steps"] as? [[String: Any]])
        #expect(steps[1]["outcome"] as? String == "from:overview.projects")
        #expect(steps[2]["friction_signal"] as? String == "quick_back_navigation")
        #expect(steps[3]["element_id"] as? String == UIElementID.chatSend)
    }
}
