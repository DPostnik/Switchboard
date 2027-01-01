import AgentContract
import AppCore
import AppKit
import SwiftUI
import Testing
@testable import AppUI

@Suite(.serialized) @MainActor
struct HandoffPlanCompletionUITests {
    private func makeModel(root: URL) async throws -> (WorkspaceModel, Project, AgentConnectionID) {
        let projectDir = root.appendingPathComponent("switchboard", isDirectory: true)
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        let agent = PlanModelTestAgent(connection: profile.connection, models: [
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
        model.handoffPlansDirectory = root.appendingPathComponent("handoff-plans", isDirectory: true)
        model.handoffProposalDirectory = root.appendingPathComponent("handoff-proposals", isDirectory: true)
        model.state.projects = [project]
        model.state.defaultConnection = profile.connection
        await model.connect(profile.connection)
        return (model, project, profile.connection)
    }

    @Test func finishedNonCoordinatorUIFeaturePlanSurfacesSummaryAndVideoGuideActions() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("plan-completion-ui-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        let (model, project, _) = try await makeModel(root: root)
        let sourceChat = Chat(id: "regular-chat", projectID: project.id, title: "Feature discussion", model: "gemini-4-neon")
        let step1Chat = Chat(id: "step-1-chat", projectID: project.id, title: "Step 1", model: "gemini-4-neon")
        let step2Chat = Chat(id: "step-2-chat", projectID: project.id, title: "Step 2", model: "gemini-4-neon")
        model.state.chats = [sourceChat, step1Chat, step2Chat]

        let now = Date()
        let steps = [
            HandoffPlanStep(
                title: "Direct File Preview API",
                targetProjectID: project.id,
                targetProjectName: project.name,
                prompt: "Implement preview API",
                status: .completed,
                result: .done,
                summary: "Added /files, /file, and /diff endpoints.",
                changedFiles: ["Sources/DirectRemote/DirectFilePreviewHandler.swift"],
                completedAt: now,
                completedByChatID: step1Chat.id
            ),
            HandoffPlanStep(
                title: "DirectFileDrawer UI & Lightbox",
                targetProjectID: project.id,
                targetProjectName: project.name,
                prompt: "Implement file drawer UI",
                status: .completed,
                result: .done,
                summary: "Added DirectFileDrawer and video lightbox.",
                changedFiles: [
                    "Web/src/components/DirectFileDrawer.tsx",
                    "Web/src/components/MessageImages.tsx",
                ],
                completedAt: now,
                completedByChatID: step2Chat.id
            ),
        ]
        let plan = HandoffPlan(sourceChatID: sourceChat.id, title: "Direct File & Media Previews", steps: steps, createdAt: now, updatedAt: now)
        try FileManager.default.createDirectory(at: model.handoffPlansDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory))

        model.handoffPlans = [plan]
        model.state.handoffPlanControls = [
            plan.id: HandoffPlanControl(
                stepChatIDs: [steps[0].id: step1Chat.id, steps[1].id: step2Chat.id],
                finishedAt: now
            )
        ]

        await model.collectAndSurfacePlanDeliverables(for: plan, now: now)

        let control = model.handoffPlanControl(for: plan.id)
        let summary = try #require(control.finalSummary)
        #expect(summary.contains("Direct File Preview API"))
        #expect(summary.contains("DirectFileDrawer UI & Lightbox"))
        #expect(model.handoffPlanNeedsVideoGuide(for: plan))

        let overviewCompleted = try #require(OverviewCompletedPlan.make(
            plan,
            control: control,
            chatStates: [:],
            activeChatIDs: [],
            chat: model.chat,
            projectPath: { model.project($0)?.path },
            hasProject: { model.project($0)?.isRemoved == false }
        ))
        #expect(overviewCompleted.finalSummary == summary)
        #expect(overviewCompleted.needsVideoGuide)

        // A later pass keeps the stored summary, also when it tells about the plan again.
        #expect(control.deliverablesSurfacedAt == now)
        let later = now.addingTimeInterval(60)
        model.mutateHandoffPlanControl(for: plan.id) { $0.finalSummary = "Stored summary" }
        await model.collectAndSurfacePlanDeliverables(for: plan, now: later)
        #expect(model.handoffPlanControl(for: plan.id).finalSummary == "Stored summary")
        #expect(model.handoffPlanControl(for: plan.id).deliverablesSurfacedAt == now)
        model.mutateHandoffPlanControl(for: plan.id) { $0.deliverablesSurfacedAt = nil }
        await model.collectAndSurfacePlanDeliverables(for: plan, now: later)
        #expect(model.handoffPlanControl(for: plan.id).finalSummary == "Stored summary")
        #expect(model.handoffPlanControl(for: plan.id).deliverablesSurfacedAt == later)
        #expect(model.autonomyIntake.overviewEvents.contains { $0.planID == plan.id && $0.detail == "Stored summary" })

        model.dismissPlanVideoGuide(planID: plan.id)
        #expect(!model.handoffPlanNeedsVideoGuide(for: plan))
        #expect(model.handoffPlanControl(for: plan.id).videoGuideDismissedAt != nil)

        // Reset dismissal and test appending a video guide step.
        model.mutateHandoffPlanControl(for: plan.id) { $0.videoGuideDismissedAt = nil }
        let appended = await model.appendAndLaunchVideoGuideStep(forPlanID: plan.id)
        #expect(appended)
        let reloaded = try #require(HandoffPlanStore.load(id: plan.id, projects: model.state.projects, directory: model.handoffPlansDirectory))
        #expect(reloaded.steps.count == 3)
        #expect(HandoffPlanCompletion.hasVideoGuideStep(in: reloaded))
        #expect(model.handoffPlanControl(for: plan.id).finishedAt == nil)
        #expect(!model.handoffPlanNeedsVideoGuide(for: reloaded))
    }

    @Test func finishedPlanPopoverFitsWithin440ptWidthWithSummaryAndVideoGuidePrompt() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("plan-completion-popover-\(UUID().uuidString)")
        defer {
            InterfaceZoom.shared.set(1)
            try? FileManager.default.removeItem(at: root)
        }

        let (model, project, _) = try await makeModel(root: root)
        let sourceChat = Chat(id: "source-chat", projectID: project.id, title: "Planner", model: "gemini-4-neon")
        model.state.chats = [sourceChat]

        let now = Date()
        let plan = HandoffPlan(
            sourceChatID: sourceChat.id,
            title: "Direct File & Media Previews",
            steps: [
                HandoffPlanStep(
                    title: "Preview API",
                    targetProjectID: project.id,
                    targetProjectName: project.name,
                    prompt: "Implement API",
                    status: .completed,
                    result: .done,
                    summary: "Added preview endpoints.",
                    changedFiles: ["Sources/AppUI/DirectRemoteSettingsView.swift"],
                    completedAt: now
                ),
                HandoffPlanStep(
                    title: "File Drawer UI",
                    targetProjectID: project.id,
                    targetProjectName: project.name,
                    prompt: "Implement UI",
                    status: .completed,
                    result: .done,
                    summary: "Added DirectFileDrawer with diff and media lightbox.",
                    changedFiles: ["Web/src/components/DirectFileDrawer.tsx"],
                    completedAt: now
                ),
            ]
        )
        model.handoffPlans = [plan]
        model.state.handoffPlanControls = [
            plan.id: HandoffPlanControl(
                finishedAt: now,
                finalSummary: HandoffPlanCompletion.buildFinalSummary(plan: plan, control: HandoffPlanControl(finishedAt: now), deliverables: [])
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
            #expect(host.fittingSize.width <= 440.5, "finished popover fitting width \(Double(host.fittingSize.width)) exceeded 440 at zoom \(Double(zoom))")
        }
    }
}
