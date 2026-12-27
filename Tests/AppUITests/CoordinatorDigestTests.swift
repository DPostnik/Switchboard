import AgentContract
import AppKit
import Foundation
import Testing
@testable import AppCore
@testable import AppTranscript
@testable import AppUI

/// A coordinator "boss" and the chats "a" and "b" on one Claude account with enough quota. Autonomy is off.
@MainActor final class CoordinatorAutomationFixture {
    let root: URL
    let agent: PlanModelTestAgent
    let model: WorkspaceModel
    let project: Project
    let connection: AgentConnectionID
    var written: [String] = []

    init(root: URL? = nil, state: SavedState? = nil) async throws {
        self.root = root ?? FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("automation-\(UUID().uuidString)")
        let root = self.root
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Shop"), withIntermediateDirectories: true)
        var profile = AgentIntegrationFactory.claudeProfile
        profile.installation = nil
        connection = profile.connection
        agent = PlanModelTestAgent(connection: connection, models: [])
        await agent.setCancelReply(.success(.requested))
        project = state?.projects.first ?? Project(path: root.appendingPathComponent("Shop").path)
        model = WorkspaceModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: root, generationHome: root, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.handoffPlansDirectory = root.appendingPathComponent("plans")
        model.handoffProposalDirectory = root.appendingPathComponent("proposals")
        model.chatArchiveDirectory = root.appendingPathComponent("archive")
        model.chatControlDirectory = root.appendingPathComponent("control")
        model.chatControlInterruptWait = .seconds(20)
        model.turnCheckDelay = .seconds(60)
        if let state { model.state = state } else {
            model.state.projects = [project]
            model.state.browserEnabled = false
            model.state.chats = [chat("boss") { $0.coordinator = true }, chat("a"), chat("b")]
        }
        // Connecting reads the limits in the background; a late answer must not replace the quota of the test.
        await setQuota(80)
        await model.connect(connection)
        try await eventually { self.model.agentState(self.connection).limits != nil }
        model.handoffPlansLoaded = true; model.handoffProposalsLoaded = true
        model.coordinatorAutomation.boundaryOverride = { _ in true }
        model.coordinatorAutomation.digestOverride = { [weak self] _, input in self?.written.append(input); return "Both chats are done." }
    }
    func remove() async {
        await model.stopCoordinatorAutomation(); model.stopTurnChecks(); model.stopAllTurnStallWatches()
        try? FileManager.default.removeItem(at: root)
    }

    func chat(_ id: String, _ change: (inout Chat) -> Void = { _ in }) -> Chat {
        var chat = Chat(session: .init(connection: connection, nativeID: "native-" + id), projectID: project.id, title: "Chat " + id, model: "claude-opus-5-6")
        chat.id = id; chat.lastTurnOutcome = .completed
        change(&chat)
        return chat
    }
    func change(_ id: String, _ body: (inout Chat) -> Void) throws { body(&model.state.chats[try #require(model.chatIndex(id))]) }
    func setQuota(_ remaining: Int?, age: TimeInterval = 0) async {
        let window = LimitWindow(id: "w", remainingPercent: remaining, durationMinutes: 300, resetsAt: Date().addingTimeInterval(3600))
        let limits = AccountLimits(buckets: [.init(id: "all", name: "All", windows: [window])], ordinaryUsageAllowed: nil, fetchedAt: Date().addingTimeInterval(-age))
        await agent.setLimits(limits)
        model.agentStates[connection]?.limits = limits
    }
    /// Both chats belong to one wave and were checked.
    func finishWave() throws {
        for id in ["a", "b"] {
            try change(id) {
                $0.coordinatorWaveID = "w"; $0.handoffParentChatID = "boss"
                $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: false, summary: "Result " + $0.id)
            }
        }
    }
    /// The digests in Overview, latest first.
    func shownDigests() async throws -> [OverviewAutonomyEvent] { try await model.autonomyIntake.ledger.recentOverviewEvents().filter { $0.kind == .digest } }
    var outbox: [CoordinatorDigestRecord] { model.state.coordinatorDigestOutbox ?? [] }
    /// The digest work has stopped.
    func settle() async throws { try await eventually { self.model.coordinatorAutomation.digestTask == nil } }
    func eventually(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(condition(), sourceLocation: sourceLocation)
    }
}

@Suite @MainActor struct CoordinatorDigestTests {
    private typealias Fixture = CoordinatorAutomationFixture

    @Test func aFinishedWaveGetsOneSilentDigest() async throws {
        let fixture = try await Fixture(), model = fixture.model
        await model.coordinator.load()
        model.reconcileCoordinatorDigests()
        #expect(fixture.outbox.isEmpty)
        try fixture.finishWave()
        model.setCoordinatorAutonomyEnabled(true)
        try await fixture.eventually { fixture.outbox.first?.state == .delivered }
        try await fixture.settle()
        model.reconcileCoordinatorDigests()
        try await fixture.settle()
        #expect(fixture.written.count == 1 && fixture.outbox.count == 1)
        let input = try #require(fixture.written.first)
        #expect(input.contains("Result a") && input.contains("Result b"))
        // It is a line in Overview; the conversation stays the user's own.
        let shown = try await fixture.shownDigests()
        #expect(shown.map(\.detail) == ["Both chats are done."] && shown.first?.occurrences == 1 && shown.first?.needsAttention == false && shown.first?.tone == .success)
        #expect(model.autonomyIntake.overviewEvents == shown && shown.first?.chatID.map { ["a", "b"].contains($0) } == true)
        #expect(model.coordinator.transcript.items.isEmpty)
        #expect(try await model.store.coordinatorDigests(for: "boss").isEmpty)

        #expect(!model.coordinator.isExpanded && model.notices.isEmpty && model.chat("boss")?.unreadCompletionID == nil)
        #expect(await fixture.agent.submitted.isEmpty)
        await fixture.remove()
    }

    @Test func aRestartRepeatsOnlyAnUndeliveredDigestAndKeepsADeliveredOne() async throws {
        let first = try await Fixture()
        try first.finishWave()
        first.model.reconcileCoordinatorDigests()
        #expect(first.outbox.map(\.state) == [.pending])
        // The app quit while the text was written.
        first.model.state.coordinatorDigestOutbox?[0].state = .synthesizing
        first.model.state.coordinatorAutonomyEnabled = true
        let second = try await Fixture(root: first.root, state: first.model.state)
        second.model.reconcileCoordinatorDigests()
        try await second.eventually { second.outbox.first?.state == .delivered }
        try await second.settle()

        let saved = try await AppStore(file: first.root.appendingPathComponent("meta.sqlite")).load()
        #expect(saved.coordinatorDigestOutbox?.first?.state == .delivered)
        let third = try await Fixture(root: first.root, state: saved)
        third.model.reconcileCoordinatorDigests()
        try await third.settle()
        #expect(first.written.isEmpty && second.written.count == 1 && third.written.isEmpty)
        #expect(try await third.shownDigests().map(\.occurrences) == [1])
        await third.model.coordinator.load()
        #expect(third.model.coordinator.transcript.items.isEmpty)
        await second.model.stopCoordinatorAutomation(); await third.model.stopCoordinatorAutomation(); await first.remove()
    }

    /// Digests that older builds put into the conversation stay there.
    @Test func aDigestOfAnOlderBuildIsStillShown() async throws {
        let fixture = try await Fixture(), model = fixture.model
        let old = AnchoredCoordinatorDigest(groupID: "wave:old", text: "Done long ago.", deliveredAt: Date(), after: nil)
        try await model.store.saveCoordinatorDigestDelivery(state: model.state, coordinatorChatID: "boss", digests: [old])
        await model.coordinator.load()
        #expect(model.coordinator.transcript.items.map(\.text) == ["Done long ago."])
        await fixture.remove()
    }

    @Test func lowOrUnknownQuotaAndASpentBudgetDelayTheDigest() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try fixture.finishWave()
        await fixture.setQuota(9)
        model.setCoordinatorAutonomyEnabled(true)
        try await fixture.settle()
        #expect(fixture.outbox.first?.state == .pending && fixture.outbox.first?.deferReason == "lowQuota" && model.coordinatorAutonomyPause != nil)
        await fixture.setQuota(80, age: 3600)
        model.reconcileCoordinatorDigests(); try await fixture.settle()
        #expect(fixture.outbox.first?.deferReason == "unknownLimits")

        await fixture.setQuota(80)
        var budget = CoordinatorWakeupBudget()
        for _ in 0..<12 { _ = budget.consume(.digests, now: Date()) }
        model.state.coordinatorWakeupBudget = budget
        model.reconcileCoordinatorDigests(); try await fixture.settle()
        #expect(fixture.outbox.first?.deferReason == "budget" && fixture.written.isEmpty && model.coordinatorAutonomyPause != nil)

        model.state.coordinatorWakeupBudget = nil
        model.reconcileCoordinatorDigests()
        try await fixture.eventually { fixture.outbox.first?.state == .delivered }
        #expect(fixture.written.count == 1 && model.coordinatorAutonomyPause == nil)
        await fixture.remove()
    }

    @Test func aDigestGoesToTheConversationThatIsCurrentAtDelivery() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try fixture.finishWave()
        model.coordinatorAutomation.digestOverride = { _, _ in
            try fixture.change("boss") { $0.archived = true }
            model.state.chats.append(fixture.chat("next") { $0.coordinator = true })
            return "Done."
        }
        model.setCoordinatorAutonomyEnabled(true)
        try await fixture.eventually { fixture.outbox.first?.state == .delivered }
        try await fixture.settle()
        #expect(fixture.outbox.first?.coordinatorChatID == "next")
        #expect(try await fixture.shownDigests().count == 1)
        await fixture.remove()
    }

    @Test func aChatWithoutACheckSettlesByTimeAndGivesItsRecap() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try fixture.finishWave()
        try fixture.change("a") { $0.turnCheck = nil; $0.recap = "Recap of a"; $0.updated = Date() }
        model.setCoordinatorAutonomyEnabled(true)
        // Nothing else happens after a check that hangs, so the router wakes by itself.
        let wake = try #require(model.coordinatorAutomation.wake?.at)
        #expect(fixture.outbox.isEmpty && wake.timeIntervalSinceNow > 30 && wake.timeIntervalSinceNow <= 35)
        try fixture.change("a") { $0.updated = Date().addingTimeInterval(-CoordinatorGroupResolver.turnCheckTimeout) }
        model.reconcileCoordinatorDigests()
        try await fixture.eventually { fixture.outbox.first?.state == .delivered }
        #expect(fixture.written.first?.contains("Recap of a") == true)
        await fixture.remove()
    }

    @Test func theLastChatOfAGroupIsCheckedSooner() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try fixture.finishWave()
        #expect(!model.isLastOfCoordinatorGroup("a"))
        model.state.coordinatorAutonomyEnabled = true
        #expect(model.isLastOfCoordinatorGroup("a"))
        model.runs["b"] = ChatRunState(running: true, turnID: "t")
        #expect(!model.isLastOfCoordinatorGroup("a") && model.isLastOfCoordinatorGroup("b") && !model.isLastOfCoordinatorGroup("boss"))
        await fixture.remove()
    }

    @Test func aPlanTakesItsChatFromTheWaveAndEarlierChatsGetNothing() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try fixture.finishWave()
        let step = HandoffPlanStep(id: "s1", title: "S", targetProjectID: fixture.project.id, targetProjectName: "Shop", prompt: "P", status: .completed)
        model.handoffPlans = [HandoffPlan(id: "p1", sourceChatID: "boss", title: "Plan", steps: [step])]
        model.state.handoffPlanControls = ["p1": HandoffPlanControl(stepChatIDs: ["s1": "a"], coordinatorDigestEligible: true)]
        try fixture.change("a") { $0.handoffPlanRef = HandoffPlanRef(planID: "p1", stepID: "s1") }
        model.reconcileCoordinatorDigests()
        #expect(fixture.outbox.map(\.groupID) == ["plan:p1"])
        // The user withdraws the plan before the digest is written.
        model.cancelHandoffPlan("p1")
        #expect(fixture.outbox.map(\.state) == [.cancelled])

        model.state.coordinatorDigestOutbox = nil
        model.state.handoffPlanControls = ["p1": HandoffPlanControl(stepChatIDs: ["s1": "a"])]
        try fixture.change("b") { $0.coordinatorWaveID = nil }
        model.setCoordinatorAutonomyEnabled(true)
        try await fixture.settle()
        #expect(fixture.outbox.isEmpty && fixture.written.isEmpty)
        await fixture.remove()
    }

    @Test func cardsOfOneTurnShareAWaveThatSurvivesInTheirFiles() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.coordinator.registerTrigger(.user, for: "local", chatID: "boss")
        model.coordinator.beginTurn(chatID: "boss", localID: "local")
        func card(_ title: String, age: TimeInterval = 0) throws {
            try HandoffProposalInbox.write(HandoffProposal(sourceChatID: "boss", targetProjectID: fixture.project.id, targetProjectName: "Shop", title: title,
                                                           prompt: "P", createdAt: Date().addingTimeInterval(-age)), directory: model.handoffProposalDirectory)
        }
        try card("one"); try card("two"); try card("old", age: 3600)
        model.refreshHandoffProposals()
        let waves = Dictionary(uniqueKeysWithValues: model.handoffProposals.map { ($0.title, $0.coordinatorWaveID) })
        #expect(waves["one"] == "local" && waves["two"] == "local")
        #expect(waves["old"] == model.handoffProposals.first { $0.title == "old" }?.id)
        let stored = HandoffProposalInbox.load(state: model.state, directory: model.handoffProposalDirectory)
        #expect(stored.map(\.coordinatorWaveID) == model.handoffProposals.map(\.coordinatorWaveID))
        await fixture.remove()
    }

    @Test func switchingAutonomyOffStopsADigestInFlight() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try fixture.finishWave()
        var started = false, release = false
        model.coordinatorAutomation.digestOverride = { _, _ in
            started = true
            while !release { await Task.yield(); try? await Task.sleep(for: .milliseconds(5)) }
            return "Late."
        }
        model.setCoordinatorAutonomyEnabled(true)
        try await fixture.eventually { started }
        model.setCoordinatorAutonomyEnabled(false)
        #expect(fixture.outbox.first?.state == .pending && model.coordinatorAutomation.digestTask == nil)
        release = true
        try await Task.sleep(for: .milliseconds(100))
        #expect(fixture.outbox.first?.state == .pending)
        #expect(try await fixture.shownDigests().isEmpty)
        await fixture.remove()
    }

    @Test func theNextUserMessageCarriesTheDigestOnce() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try fixture.finishWave()
        model.setCoordinatorAutonomyEnabled(true)
        try await fixture.eventually { fixture.outbox.first?.state == .delivered }
        try await fixture.settle()
        for (index, text) in ["What is done?", "And now?"].enumerated() {
            model.coordinator.composer.text = text
            await model.coordinator.send()
            #expect(await fixture.agent.submitted.count == index + 1)
            let turn = try #require(model.runs["boss"]?.turnID)
            model.finishActiveTurn(threadID: "boss", turnID: turn, status: .completed, hasError: false)
        }
        let texts = await fixture.agent.submitted.map(\.prompt)
        try #require(texts.count == 2)
        #expect(texts[0].contains(CoordinatorDigestContextNote.start) && texts[0].contains("Both chats are done."))
        #expect(!texts[1].contains(CoordinatorDigestContextNote.start) && fixture.outbox.first?.delivery?.contextSentAt != nil)
        await fixture.remove()
    }
}

@Test @MainActor func aDigestIsALabelledTextThatCanBeCopied() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let view = TranscriptScrollView(pasteboard: pasteboard)
    view.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
    let item = AnchoredCoordinatorDigest(digestID: "d", groupID: "wave:w", text: "Both chats are done.\nOne waits.", deliveredAt: Date(), after: nil).item
    view.update(items: [TranscriptItem(id: "answer", kind: "assistant", text: "Started."), item], conversationID: "boss", followOutput: false)
    let shown = try #require(view.transcript.textStorage).string
    #expect(shown.contains(L10n.text("Сводка", "Digest") + "\n" + item.text) && !shown.contains(AnchoredCoordinatorDigest.itemKind))
    _ = view.textView(view.transcript, clickedOnLink: "app-copy:" + item.id, at: 0)
    #expect(pasteboard.string(forType: .string) == item.text)
}
