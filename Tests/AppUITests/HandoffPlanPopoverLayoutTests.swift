import AgentContract
import AppKit
import AppCore
import SwiftUI
import Testing
@testable import AppUI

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
        let model = WorkspaceModel(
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

    private struct Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-bar-layout-\(UUID().uuidString)")
        let model: WorkspaceModel
        let project: Project
        let coordinator: Chat, launcher: Chat, stepChat: Chat
        let plan: HandoffPlan

        @MainActor init(planBranch: Bool = false) throws {
            let project = Project(path: root.appendingPathComponent("switchboard").path)
            self.project = project
            model = WorkspaceModel(agents: [], store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
                              capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                              summaryHome: root.appendingPathComponent("claude"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
            let planID = UUID().uuidString.lowercased()
            let steps = (1...12).map { number in
                HandoffPlanStep(title: "\(number)/12 Фоновые задачи при удалении, архиве и восстановлении очень длинных чатов проекта",
                                targetProjectID: project.id, targetProjectName: project.name, prompt: "Step", status: number < 3 ? .completed : .pending)
            }
            var coordinator = Chat(id: "coordinator", projectID: project.id, title: "Координатор обзора с длинным названием чата для проверки", model: "m")
            coordinator.coordinator = true
            var stepChat = Chat(id: "step-3", projectID: project.id, title: "Step 3", model: "m")
            stepChat.handoffParentChatID = "launcher"
            stepChat.handoffPlanRef = HandoffPlanRef(planID: planID, stepID: steps[2].id)
            self.coordinator = coordinator
            self.stepChat = stepChat
            launcher = Chat(id: "launcher", projectID: project.id, title: "Launcher", model: "m")
            plan = HandoffPlan(id: planID, sourceChatID: coordinator.id, title: "Исправление находок ревью Switchboard (21–24 дек, 12 шагов) и проверка",
                               steps: steps, deliveryPolicy: planBranch ? .planBranch : nil)
            if planBranch {
                let scripts = URL(fileURLWithPath: project.path).appendingPathComponent("scripts")
                try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
                try Data().write(to: scripts.appendingPathComponent("verify-project.py"))
            }
            model.state.projects = [project]
            model.state.chats = [coordinator, launcher, stepChat]
            model.handoffPlans = [plan]
            model.state.handoffPlanControls = [planID: HandoffPlanControl(stepChatIDs: [steps[2].id.lowercased(): stepChat.id], autoAdvanceEnabled: true)]
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }

    private func host(_ view: some View, width: CGFloat, height: CGFloat = 200) -> (NSHostingView<AnyView>, NSWindow) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: AnyView(view.environment(\.locale, L10n.locale).modifier(InterfaceZoomed())))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        return (host, window)
    }

    private func scrollViews(in view: NSView) -> [NSScrollView] {
        ((view as? NSScrollView).map { [$0] } ?? []) + view.subviews.flatMap(scrollViews)
    }

    private func snapshot(_ host: NSView, _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["SWITCHBOARD_LAYOUT_SNAPSHOT_DIR"] else { return }
        let folder = URL(fileURLWithPath: dir)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("\(name)-\(L10n.language.rawValue).png"))
    }

    @Test func stepChatPopoverShowsItsParentsWithoutClipping() throws {
        let fixture = try Fixture()
        defer { InterfaceZoom.shared.set(1); fixture.remove() }
        #expect(fixture.plan.parentChatIDs(for: fixture.stepChat) == ["coordinator", "launcher"])
        var launchedByCreator = fixture.stepChat
        launchedByCreator.handoffParentChatID = "coordinator"
        #expect(fixture.plan.parentChatIDs(for: launchedByCreator) == ["coordinator"])
        #expect(fixture.plan.parentChatIDs(for: fixture.coordinator).isEmpty)
        #expect(fixture.model.handoffChatLabel(fixture.launcher) == "switchboard: Launcher")

        for zoom in [1.0, 1.3] as [CGFloat] {
            InterfaceZoom.shared.set(zoom)
            func fitting(_ chat: Chat) throws -> CGSize {
                let (host, window) = host(HandoffPlanPopover(model: fixture.model, plan: fixture.plan, chat: chat), width: 440, height: 700)
                defer { window.orderOut(nil) }
                try snapshot(host, "popover-\(chat.id)-\(Double(zoom))")
                for scroll in scrollViews(in: host) {
                    guard let document = scroll.documentView, scroll.contentView.bounds.width > 0 else { continue }
                    #expect(document.frame.width <= scroll.contentView.bounds.width + 1)
                }
                return host.fittingSize
            }
            let both = try fitting(fixture.stepChat), one = try fitting(launchedByCreator), none = try fitting(fixture.coordinator)
            #expect(both.width <= 440.5 && one.width <= 440.5)
            #expect(both.height > one.height && one.height > none.height)
            // A deleted parent keeps its reference.
            var orphan = fixture.stepChat
            orphan.handoffParentChatID = UUID().uuidString + UUID().uuidString
            #expect(try fitting(orphan).width <= 440.5)
        }
    }

    @Test func planBranchToggleFitsAndLeavesWithAClosedPlan() throws {
        let fixture = try Fixture(planBranch: true), model = fixture.model, plan = fixture.plan
        defer { InterfaceZoom.shared.set(1); fixture.remove() }
        #expect(model.canChoosePlanBranch(plan))
        for zoom in [1.0, 1.3] as [CGFloat] {
            InterfaceZoom.shared.set(zoom)
            let (host, window) = host(HandoffPlanPopover(model: model, plan: plan, chat: fixture.coordinator), width: 440, height: 700)
            defer { window.orderOut(nil) }
            try snapshot(host, "popover-plan-branch-\(Double(zoom))")
            #expect(host.fittingSize.width <= 440.5)
        }
        var single = plan
        single.steps = [plan.steps[2]]
        #expect(!model.canChoosePlanBranch(single))
        model.state.handoffPlanControls = [plan.id: HandoffPlanControl(cancelledAt: Date())]
        #expect(!model.canChoosePlanBranch(plan))
    }

    @Test func theStripNamesTheStepAtWork() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let plan = fixture.plan, steps = plan.steps.map { $0.id.lowercased() }
        func index(_ chat: Chat, _ control: HandoffPlanControl, active: Set<String> = []) -> Int? {
            plan.highlightedStepIndex(chat: chat, control: control, activeChatIDs: active)
        }
        #expect(index(fixture.stepChat, HandoffPlanControl(stepLaunchStates: [steps[5]: .launching])) == 2)
        #expect(index(fixture.coordinator, HandoffPlanControl(stepLaunchStates: [steps[3]: .uncertain, steps[5]: .launching])) == 5)
        #expect(index(fixture.coordinator, HandoffPlanControl(stepChatIDs: [steps[6]: "x"], stepLaunchStates: [steps[3]: .uncertain]), active: ["x"]) == 6)
        #expect(index(fixture.coordinator, HandoffPlanControl(stepLaunchStates: [steps[4]: .uncertain])) == 4)
        #expect(index(fixture.coordinator, HandoffPlanControl()) == 2)
        #expect(index(fixture.coordinator, HandoffPlanControl(cancelledAt: Date())) == nil)
    }

    @Test(arguments: [560, 960] as [CGFloat], [false, true]) func planBarIsOneLineWithoutScrolling(width: CGFloat, planBranch: Bool) throws {
        let fixture = try Fixture(planBranch: planBranch)
        #expect(fixture.model.usesPlanBranch(fixture.plan) == planBranch)
        defer { InterfaceZoom.shared.set(1); fixture.remove() }
        for zoom in [1.0, 1.3] as [CGFloat] {
            InterfaceZoom.shared.set(zoom)
            for countdown in [false, true] {
                let current = fixture.plan.steps[2].id, next = fixture.plan.steps[3].id
                fixture.model.handoffPlanCountdowns = countdown ? [fixture.plan.id.lowercased(): HandoffPlanAutoAdvanceCountdown(
                    planID: fixture.plan.id, currentStepID: current, nextStepID: next, nextStepPosition: 4, totalSteps: 12, nextStepTitle: "4",
                    targetProjectName: "switchboard", proposalID: "p", sourceChatID: "step-3", creatorChatID: "coordinator", summary: nil, nextStepNotes: nil,
                    config: .init(planID: fixture.plan.id, currentStepID: current, nextStepID: next, proposalID: "p", targetProjectID: fixture.project.id,
                                  agent: .appClaude, roleID: nil, effectiveRoleID: "coder", model: nil, effort: nil, openChat: false),
                    startedAt: Date(), fireAt: Date().addingTimeInterval(5), remainingSeconds: 5)] : [:]
                let bar = HandoffPlanBar(model: fixture.model, chat: fixture.stepChat)
                let (host, window) = host(bar.frame(maxHeight: .infinity, alignment: .top), width: width, height: 60)
                defer { window.orderOut(nil) }
                try snapshot(host, "plan-bar-\(Int(width))-\(Double(zoom))-\(countdown)-\(planBranch)")
                #expect(scrollViews(in: host).isEmpty)
                let size = NSHostingController(rootView: bar.modifier(InterfaceZoomed())).sizeThatFits(in: CGSize(width: width, height: 1000))
                #expect(size.width <= width + 0.5, "\(Double(size.width)) at \(Double(zoom))")
                #expect(size.height > 0 && size.height <= 40 * zoom, "\(Double(size.height)) at \(Double(zoom))")
            }
        }
    }

    @Test func navigationBarHidesPlanLinksAndDoesNotScroll() throws {
        let fixture = try Fixture(); defer { fixture.remove() }
        let model = fixture.model
        func size(_ chat: Chat) -> CGSize {
            NSHostingController(rootView: HandoffNavigationBar(model: model, chat: chat)).sizeThatFits(in: CGSize(width: 560, height: 1000))
        }
        // The parent and the plan's own chats are in the popover.
        model.state.chats[2].handoffParentChatID = "coordinator"
        #expect(HandoffNavigationBar.links(model: model, chat: fixture.stepChat) == (nil, []))
        #expect(HandoffNavigationBar.links(model: model, chat: fixture.coordinator) == (nil, []))
        #expect(size(fixture.stepChat).height == 0)

        var standalone = Chat(id: "standalone", projectID: fixture.project.id, title: "Отдельный хендофф", model: "m")
        standalone.handoffParentChatID = "coordinator"
        model.state.chats.append(standalone)
        for count in [1, 3] {
            model.state.chats.removeAll { $0.handoffParentChatID == "standalone" }
            for number in 1...count {
                var child = Chat(id: "child-\(number)", projectID: fixture.project.id,
                                 title: "Дочерний хендофф с очень длинным русским названием, которое не помещается в строку", model: "m")
                child.handoffParentChatID = "standalone"
                model.state.chats.append(child)
            }
            let links = HandoffNavigationBar.links(model: model, chat: standalone)
            #expect(links.parentID == "coordinator" && links.children.count == count)
            let (host, window) = host(HandoffNavigationBar(model: model, chat: standalone), width: 560, height: 60)
            defer { window.orderOut(nil) }
            try snapshot(host, "navigation-bar-\(count)")
            #expect(scrollViews(in: host).isEmpty)
            #expect(size(standalone).width <= 560.5 && (1...40).contains(size(standalone).height))
        }
        // A handoff outside the plan stays reachable from the step chat.
        model.state.chats[model.state.chats.count - 1].handoffParentChatID = fixture.stepChat.id
        let links = HandoffNavigationBar.links(model: model, chat: fixture.stepChat)
        #expect(links.parentID == nil && links.children.map(\.id) == ["child-3"])
    }
}
