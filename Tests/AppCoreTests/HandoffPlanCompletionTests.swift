import Foundation
import Testing
@testable import AppCore

@Suite struct HandoffPlanCompletionTests {
    private let projectID = UUID()

    private func makeStep(
        id: String = UUID().uuidString.lowercased(),
        title: String,
        prompt: String = "Implement step",
        status: HandoffPlanStepStatus = .completed,
        summary: String? = "Shipped cleanly.",
        changedFiles: [String]? = nil
    ) -> HandoffPlanStep {
        HandoffPlanStep(
            id: id,
            title: title,
            targetProjectID: projectID,
            targetProjectName: "switchboard",
            prompt: prompt,
            status: status,
            result: status == .completed ? .done : nil,
            summary: summary,
            changedFiles: changedFiles
        )
    }

    @Test func detectsMissingVideoGuideForMultiStepUIFeaturePlan() {
        let plan = HandoffPlan(
            sourceChatID: "regular-chat",
            title: "Direct File & Media Previews",
            steps: [
                makeStep(title: "Slice 1: Backend preview API", changedFiles: ["Sources/DirectRemote/DirectFilePreviewHandler.swift"]),
                makeStep(
                    title: "Slice 2: DirectFileDrawer UI & Lightbox",
                    changedFiles: [
                        "Web/src/components/DirectFileDrawer.tsx",
                        "Web/src/components/MessageImages.tsx",
                        "Web/src/components/DirectFileDrawer.test.tsx",
                    ]
                ),
            ]
        )
        let control = HandoffPlanControl(finishedAt: Date())

        #expect(HandoffPlanCompletion.uiChangedFiles(in: plan) == [
            "Web/src/components/DirectFileDrawer.tsx",
            "Web/src/components/MessageImages.tsx",
        ])
        #expect(HandoffPlanCompletion.looksLikeUIFeature(plan: plan, control: control))
        #expect(HandoffPlanCompletion.needsVideoGuide(plan: plan, control: control, deliverables: []))
    }

    @Test func skipsVideoGuideWhenStepOrDeliverableOrDismissalExists() {
        let step1 = makeStep(title: "Add Settings View", changedFiles: ["Sources/AppUI/DirectRemoteSettingsView.swift"])
        let step2 = makeStep(title: "Add Pair Screen", changedFiles: ["Web/src/components/DirectPairScreen.tsx"])
        let videoStep = makeStep(title: "Feature video guide", prompt: "Use feature-video-guide skill to record demo.")

        let planWithVideoStep = HandoffPlan(sourceChatID: "chat-1", title: "Tailscale Remote UI", steps: [step1, step2, videoStep])
        let control = HandoffPlanControl(finishedAt: Date())
        #expect(HandoffPlanCompletion.hasVideoGuideStep(in: planWithVideoStep, control: control))
        #expect(!HandoffPlanCompletion.needsVideoGuide(plan: planWithVideoStep, control: control, deliverables: []))

        let planWithoutVideoStep = HandoffPlan(sourceChatID: "chat-1", title: "Tailscale Remote UI", steps: [step1, step2])
        let videoDeliverable = HandoffPlanDeliverable(path: "/tmp/demo.mp4", kind: .video)
        #expect(!HandoffPlanCompletion.needsVideoGuide(plan: planWithoutVideoStep, control: control, deliverables: [videoDeliverable]))

        var dismissed = control
        dismissed.videoGuideDismissedAt = Date()
        #expect(!HandoffPlanCompletion.needsVideoGuide(plan: planWithoutVideoStep, control: dismissed, deliverables: []))
    }

    @Test func ignoresNonFeatureBackendAndBugfixPlans() {
        let backendPlan = HandoffPlan(
            sourceChatID: "chat-1",
            title: "Fix backend token accounting and migration tests",
            steps: [
                makeStep(title: "Fix token parser", changedFiles: ["Sources/AppCore/Usage.swift", "Tests/AppCoreTests/UsageTests.swift"]),
                makeStep(title: "Add migration test", changedFiles: ["Tests/AppCoreTests/MigrationTests.swift"]),
            ]
        )
        let control = HandoffPlanControl(finishedAt: Date())
        #expect(!HandoffPlanCompletion.looksLikeUIFeature(plan: backendPlan, control: control))
        #expect(!HandoffPlanCompletion.needsVideoGuide(plan: backendPlan, control: control, deliverables: []))

        let singleStepUI = HandoffPlan(
            sourceChatID: "chat-1",
            title: "Tweak button alignment in Settings View",
            steps: [makeStep(title: "Align button", changedFiles: ["Sources/AppUI/RootSettingsView.swift"])]
        )
        #expect(!HandoffPlanCompletion.looksLikeUIFeature(plan: singleStepUI, control: control))
    }

    @Test func buildsReadableFinalSummaryInEnglishAndRussian() {
        let plan = HandoffPlan(
            sourceChatID: "chat-1",
            title: "Direct File Previews",
            steps: [
                makeStep(title: "Preview API", summary: "Added /files, /file, and /diff endpoints.", changedFiles: ["Sources/AppUI/DirectRemoteSettingsView.swift"]),
                makeStep(title: "File Drawer UI", summary: "Added DirectFileDrawer with diff and media lightbox.", changedFiles: ["Web/src/components/DirectFileDrawer.tsx"]),
            ]
        )
        let control = HandoffPlanControl(finishedAt: Date())

        let en = HandoffPlanCompletion.buildFinalSummary(plan: plan, control: control, deliverables: [], language: .english)
        #expect(en.contains("Completed all 2 of 2 steps."))
        #expect(en.contains("Preview API — Added /files, /file, and /diff endpoints."))
        #expect(en.contains("File Drawer UI — Added DirectFileDrawer with diff and media lightbox."))
        #expect(en.contains("No video guide has been recorded for this UI feature yet."))

        let ru = HandoffPlanCompletion.buildFinalSummary(plan: plan, control: control, deliverables: [], language: .russian)
        #expect(ru.contains("Выполнены все 2 из 2 шагов."))
        #expect(ru.contains("Видеогайд для этой UI-фичи ещё не записан."))
    }

    @Test func buildsSelfContainedVideoGuideStepAndAppendsStaged() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("plan-completion-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let plan = HandoffPlan(
            sourceChatID: "chat-1",
            title: "Direct File Previews",
            steps: [
                makeStep(title: "Preview API", changedFiles: ["Sources/AppUI/DirectRemoteSettingsView.swift"]),
                makeStep(title: "File Drawer UI", changedFiles: ["Web/src/components/DirectFileDrawer.tsx"]),
            ]
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: dir))

        let control = HandoffPlanControl(finishedAt: Date())
        let videoStep = HandoffPlanCompletion.makeVideoGuideStep(
            for: plan,
            control: control,
            projectID: projectID,
            projectName: "switchboard",
            language: .english
        )
        #expect(videoStep.skipVerifyBuild == true)
        #expect(!videoStep.useWorktree)
        #expect(videoStep.prompt.contains("feature-video-guide"))
        #expect(videoStep.prompt.contains("Web/src/components/DirectFileDrawer.tsx"))

        let updated = try HandoffPlanStore.appendStepLocked(planID: plan.id, step: videoStep, status: .staged, directory: dir)
        #expect(updated.steps.count == 3)
        #expect(updated.steps[2].status == .staged)
        #expect(updated.steps[2].proposalID == HandoffPlan.deterministicProposalID(planID: plan.id, stepID: videoStep.id))
        #expect(HandoffPlanCompletion.hasVideoGuideStep(in: updated, control: control))
    }

    @Test func handoffPlanControlRoundTripsFinalSummaryAndVideoGuideDismissal() throws {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let control = HandoffPlanControl(finalSummary: "Shipped DirectFileDrawer.", videoGuideDismissedAt: now)
        let encoded = try JSONEncoder().encode(control)
        let decoded = try JSONDecoder().decode(HandoffPlanControl.self, from: encoded)
        #expect(decoded.finalSummary == "Shipped DirectFileDrawer.")
        #expect(decoded.videoGuideDismissedAt == now)
    }

    @Test func coordinatorGroupResolverIncludesEligibleNonCoordinatorPlans() {
        let now = Date()
        let step = makeStep(id: "s1", title: "UI Step")
        let plan = HandoffPlan(id: "p1", sourceChatID: "regular-chat", title: "Feature Plan", steps: [step])
        var coordinator = Chat(id: "boss", projectID: projectID, title: "Coordinator", model: "m")
        coordinator.coordinator = true
        var stepChat = Chat(id: "a", projectID: projectID, title: "Step 1", model: "m")
        stepChat.handoffPlanRef = HandoffPlanRef(planID: "p1", stepID: "s1")
        stepChat.updated = now.addingTimeInterval(-60)

        var state = SavedState()
        state.chats = [coordinator, stepChat]
        state.handoffPlanControls = ["p1": HandoffPlanControl(stepChatIDs: ["s1": "a"], coordinatorDigestEligible: true)]

        let groups = CoordinatorGroupResolver.groups(state: state, plans: [plan], proposals: [], activity: .init(), now: now)
        #expect(groups.map(\.id) == ["plan:p1"])
        #expect(groups.first?.coordinatorChatID == "boss")
        #expect(groups.first?.isReady == true)

        state.handoffPlanControls?["p1"]?.coordinatorDigestEligible = nil
        #expect(CoordinatorGroupResolver.groups(state: state, plans: [plan], proposals: [], activity: .init(), now: now).isEmpty)
    }
}
