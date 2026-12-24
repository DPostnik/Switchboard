import AgentContract
import AppKit
import ContextCore
import SwiftUI
import Testing
@testable import ContextDesk

@Suite(.serialized) @MainActor
struct HandoffPlanPopoverLayoutTests {
    @Test func popoverContentFitsWithinVisibleWidthAcrossStatesAndScale() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("handoff-popover-layout-\(UUID().uuidString)")
        let projectDir = root.appendingPathComponent("switchboard", isDirectory: true)
        let scriptsDir = projectDir.appendingPathComponent("scripts", isDirectory: true)
        try FileManager.default.createDirectory(at: scriptsDir, withIntermediateDirectories: true)
        try Data("#!/usr/bin/env python3\n".utf8).write(to: scriptsDir.appendingPathComponent("verify-project.py"))
        defer {
            InterfaceZoom.shared.set(1)
            try? FileManager.default.removeItem(at: root)
        }

        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        let longModelID = "gemini-very-long-experimental-reasoning-model-preview-2026"
        let agent = PlanModelTestAgent(connection: profile.connection, models: [
            AgentModelInfo(id: longModelID, displayName: "Very Long Experimental Reasoning Model Preview 2026", defaultEffort: "medium", efforts: ["low", "medium", "high"]),
            AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini Neon", defaultEffort: "medium", efforts: ["medium", "high"]),
        ])
        let home = root.appendingPathComponent("antigravity")
        let project = Project(path: projectDir.path)
        let model = DeskModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil,
            summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json"))
        )
        model.state.projects = [project]
        model.state.defaultConnection = profile.connection
        await model.connect(profile.connection)

        let sourceChat = Chat(id: "source-chat", projectID: project.id, title: "Planner", model: longModelID)
        let runningChat = Chat(id: "step-1-chat", projectID: project.id, title: "Step 1", model: longModelID)
        model.state.chats = [sourceChat, runningChat]

        let steps = [
            HandoffPlanStep(title: "1/7 Очередь верификации и RunningBuildMonitor (H14, H15, M22)",
                            targetProjectID: project.id, targetProjectName: project.name, prompt: "Step 1", status: .staged),
            HandoffPlanStep(title: "2/7 Безопасность nono и ClaudeCodingWorker (H1, H2, H7–H9, M1, M12)",
                            targetProjectID: project.id, targetProjectName: project.name, prompt: "Step 2",
                            model: longModelID, effort: "medium", status: .pending),
            HandoffPlanStep(title: "3/7 Карточки Overview, Координатор и их тесты (H4, L7b, startOver, M2, M3, M6, M15, M16, M19, L1, L5, L8)",
                            targetProjectID: project.id, targetProjectName: project.name, prompt: "Step 3", status: .pending),
            HandoffPlanStep(title: "4/7 Завершённый шаг с длинным заголовком и worktree",
                            targetProjectID: project.id, targetProjectName: project.name, prompt: "Step 4", useWorktree: true,
                            status: .completed, summary: "Done cleanly.", commitSHA: "44a09363"),
            HandoffPlanStep(title: "5/7 Пропущенный шаг плана",
                            targetProjectID: project.id, targetProjectName: project.name, prompt: "Step 5", status: .pending),
        ]
        let plan = HandoffPlan(
            sourceChatID: sourceChat.id,
            title: "Исправление находок ревью Switchboard (21–24 дек, 7 шагов)",
            documentPath: "docs/research/fix-plan-2026-12-21-24.md",
            steps: steps
        )
        model.state.handoffPlanControls = [
            plan.id: HandoffPlanControl(
                stepChatIDs: [steps[0].id.lowercased(): runningChat.id],
                skippedStepIDs: [steps[4].id.lowercased()]
            )
        ]

        _ = NSApplication.shared
        for zoom in [1.0, 1.3] as [CGFloat] {
            InterfaceZoom.shared.set(zoom)
            let popover = HandoffPlanPopover(model: model, plan: plan, chat: sourceChat)
                .environment(\.locale, L10n.locale)
                .modifier(InterfaceZoomed())
            let host = NSHostingView(rootView: popover)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: 540), styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.orderBack(nil)
            defer { window.orderOut(nil) }

            for _ in 0..<20 {
                host.layoutSubtreeIfNeeded()
                if host.fittingSize.height > 100 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            host.layoutSubtreeIfNeeded()

            let fitting = host.fittingSize
            #expect(fitting.width <= 440.5, "popover fitting width \(Double(fitting.width)) exceeded 440 at zoom \(Double(zoom))")

            func allViews(in view: NSView) -> [NSView] {
                [view] + view.subviews.flatMap { allViews(in: $0) }
            }
            let descendants = allViews(in: host)
            let scrollViews = descendants.compactMap { $0 as? NSScrollView }
            #expect(!scrollViews.isEmpty, "expected ScrollView in HandoffPlanPopover")
            for scroll in scrollViews {
                guard let document = scroll.documentView, scroll.contentView.bounds.width > 0 else { continue }
                #expect(document.frame.width <= scroll.contentView.bounds.width + 1,
                        "scroll document width \(Double(document.frame.width)) exceeded viewport \(Double(scroll.contentView.bounds.width)) at zoom \(Double(zoom))")
            }
            for view in descendants where !view.isHidden && view.bounds.width > 0 && view.bounds.height > 0 {
                let rect = view.convert(view.bounds, to: host)
                #expect(rect.minX >= -0.5, "subview \(String(describing: type(of: view))) clipped on left (minX=\(Double(rect.minX))) at zoom \(Double(zoom))")
                #expect(rect.maxX <= 440.5, "subview \(String(describing: type(of: view))) clipped on right (maxX=\(Double(rect.maxX))) at zoom \(Double(zoom))")
            }

            if let dir = ProcessInfo.processInfo.environment["SWITCHBOARD_LAYOUT_SNAPSHOT_DIR"] {
                let folder = URL(fileURLWithPath: dir)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let size = CGSize(width: 440, height: min(max(fitting.height, 420), 620))
                window.setContentSize(size)
                host.layoutSubtreeIfNeeded()
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds),
                   let png = { host.cacheDisplay(in: host.bounds, to: bitmap); return bitmap.representation(using: .png, properties: [:]) }() {
                    let zoomLabel = String(format: "%.1f", zoom)
                    try png.write(to: folder.appendingPathComponent("handoff-popover-\(L10n.language.rawValue)-zoom-\(zoomLabel).png"))
                }
            }
        }
    }
}
