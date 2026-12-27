import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@MainActor private extension CoordinatorAutomationFixture {
    /// A turn of chat "a" that has been silent for `silence`; the regular check finds it.
    func stall(_ turn: String = "stuck", silence: TimeInterval = 200, call: AgentToolCall.Status? = nil, bytes: Int? = nil) {
        model.runs["a"] = ChatRunState(running: true, turnID: turn, queuePaused: false)
        model.beginTurnStallWatch(chatID: "a", turnID: turn, now: Date().addingTimeInterval(-silence))
        if let call {
            var item = TranscriptItem(id: "c", kind: "activity", text: "Read"); item.turnID = turn
            item.toolCall = AgentToolCall(id: "c", kind: .read, status: call, title: "Read")
            item.toolCall?.inputBytes = bytes
            model.observeTurnActivityItem(item, chatID: "a", now: Date().addingTimeInterval(-silence))
        }
        check()
    }
    func check() {
        model.turnStallClock.lastCheck = Date()
        model.checkStalledTurns()
    }
    func end(_ status: AgentExecutionOutcome = .cancelled, turn: String = "stuck", hasError: Bool = false) {
        model.finishActiveTurn(threadID: "a", turnID: turn, status: status, hasError: hasError)
    }
    func waitForStop(_ count: Int = 1) async throws {
        for _ in 0..<500 where await agent.cancelled.count < count { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await agent.cancelled.count == count)
    }
    func waitForRecovery() async throws { try await eventually { self.model.coordinatorAutomation.recovering.isEmpty } }
    var log: [CoordinatorActionRecord] { model.state.coordinatorActions ?? [] }
    var waiting: ChatState? { model.chat("a").map { model.chatState($0, model.chatStateContext()) } }
}

@Suite @MainActor struct CoordinatorEventRouterTests {
    private typealias Fixture = CoordinatorAutomationFixture

    @Test func aSilentTurnIsStoppedAndContinuedOnce() async throws {
        let fixture = try await Fixture(), model = fixture.model
        fixture.stall()
        // Autonomy is off by default.
        #expect(model.activity.turnStalls["a"]?.reason == .silentThinking && model.coordinatorAutomation.recovering.isEmpty)
        model.state.coordinatorAutonomyEnabled = true
        fixture.check()
        try await fixture.waitForStop()
        #expect(model.queuePauseOwner(threadID: "a") == .coordinator)
        fixture.end()
        try await fixture.waitForRecovery()
        let sent = await fixture.agent.submitted
        #expect(sent.count == 1 && sent.first?.prompt.contains(WorkspaceModel.coordinatorContinueText) == true)
        #expect(sent.first?.prompt.contains(CoordinatorMessageNote.text) == true && !model.isQueuePaused(threadID: "a"))
        #expect(fixture.log.map(\.kind) == [.continueChat] && fixture.log.first?.mode == .autonomous && fixture.log.first?.outcome == .done)

        // The next stuck turn waits for the cooldown, which is saved.
        let next = try #require(model.runs["a"]?.turnID)
        model.endTurnStallWatch(chatID: "a")
        fixture.stall(next)
        #expect(model.activity.turnStalls["a"] != nil && model.coordinatorAutomation.recovering.isEmpty)
        #expect(model.state.coordinatorAntiLoop?.consecutiveAutoCount["a"] == 1)
        model.noteCoordinatorUserTurn("a")
        #expect(model.state.coordinatorAntiLoop?.consecutiveAutoCount["a"] == nil)
        await fixture.remove()
    }

    @Test func toolCallsAndRunawayOutputStayWithTheUser() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.state.coordinatorAutonomyEnabled = true
        fixture.stall("call", silence: 700, call: .inProgress)
        #expect(model.activity.turnStalls["a"]?.reason == .silentToolCall && model.coordinatorAutomation.recovering.isEmpty)
        model.endTurnStallWatch(chatID: "a")
        fixture.stall("args", call: .pending, bytes: 100)
        #expect(model.activity.turnStalls["a"]?.reason == .toolArgumentGeneration && model.coordinatorAutomation.recovering.isEmpty)
        let runaway = TurnStallState(turnID: "args", reason: .runawayOutput, since: Date(), toolName: nil, argumentBytes: nil, outputTokens: 1)
        model.recoverStalledTurn("a", stall: runaway, now: Date())
        #expect(model.coordinatorAutomation.recovering.isEmpty && model.state.coordinatorWakeupBudget == nil)
        #expect(await fixture.agent.cancelled.isEmpty)
        await fixture.remove()
    }

    @Test func everyGuardLeavesTheTurnAlone() async throws {
        let guards: [(String, @MainActor (Fixture) async throws -> Void)] = [
            ("low quota", { await $0.setQuota(9) }),
            ("unknown quota", { await $0.setQuota(80, age: 3600) }),
            ("operator", { try $0.change("a") { $0.roleID = AgentRoleID.fullOperator } }),
            ("no boundary", { $0.model.coordinatorAutomation.boundaryOverride = { _ in false } }),
            ("spent budget", {
                var budget = CoordinatorWakeupBudget()
                for _ in 0..<4 { _ = budget.consume(.stallRecovery, now: Date()) }
                $0.model.state.coordinatorWakeupBudget = budget
            }),
            ("two actions in a row", {
                var loop = CoordinatorAntiLoopState()
                for _ in 0..<2 { loop.recordAction(chatID: "a", now: Date().addingTimeInterval(-3600)) }
                $0.model.state.coordinatorAntiLoop = loop
            }),
            ("progress before the stop", { fixture in
                // Runs before the recovery's own task: both are on the main actor.
                fixture.model.coordinatorAutomation.boundaryOverride = { _ in Issue.record("not checked again"); return true }
                Task { fixture.model.observeTurnActivityDelta(turnID: "stuck", chatID: "a") }
            })
        ]
        for (name, arrange) in guards {
            let fixture = try await Fixture(), model = fixture.model
            model.state.coordinatorAutonomyEnabled = true
            try await arrange(fixture)
            fixture.stall()
            try await fixture.waitForRecovery()
            #expect(await fixture.agent.cancelled.isEmpty, "\(name)")
            #expect(fixture.log.isEmpty && model.queuePauseOwner(threadID: "a") == nil, "\(name)")
            await fixture.remove()
        }
        // A spent recovery budget leaves the digests their own.
        var budget = CoordinatorWakeupBudget()
        for _ in 0..<4 { _ = budget.consume(.stallRecovery, now: Date()) }
        #expect(!budget.allows(.stallRecovery, now: Date()) && budget.allows(.digests, now: Date()))
    }

    @Test(arguments: [AgentExecutionOutcome.failed, .uncertain, .completed])
    func aStopWithoutACleanCancelWaitsForTheUser(status: AgentExecutionOutcome) async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.state.coordinatorAutonomyEnabled = true
        fixture.stall()
        try await fixture.waitForStop()
        fixture.end(status, hasError: status == .failed)
        try await fixture.waitForRecovery()
        #expect(await fixture.agent.submitted.isEmpty)
        #expect(fixture.waiting == .waiting(.coordinatorPaused) && model.attentionChats.map(\.chat.id) == ["a"])
        #expect(fixture.log.map(\.outcome) == [.failed] && model.state.coordinatorAntiLoop?.consecutiveAutoFailures["a"] == 1)
        model.clearChatWaiting("a")
        #expect(model.attentionChats.isEmpty && model.queuePauseOwner(threadID: "a") == .user)
        await fixture.remove()
    }

    @Test func switchingAutonomyOffKeepsTheStoppedChatForTheUser() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.state.coordinatorAutonomyEnabled = true
        fixture.stall()
        try await fixture.waitForStop()
        // Even when it is on again before the turn ends.
        model.setCoordinatorAutonomyEnabled(false); model.setCoordinatorAutonomyEnabled(true); model.setCoordinatorAutonomyEnabled(false)
        fixture.end()
        try await fixture.waitForRecovery()
        #expect(await fixture.agent.submitted.isEmpty)
        #expect(fixture.waiting == .waiting(.coordinatorPaused))

        // The user's own message to the coordinator still stops and continues chats.
        model.coordinator.composer.text = "Continue chat a"
        await model.coordinator.send()
        _ = model.chatControlAccess()
        let now = Date().timeIntervalSince1970
        let reply = await model.answerChatControl(CoordinatorChatControlRequest(
            id: UUID().uuidString, token: model.chatControlToken?.value ?? "", sourceChatID: "boss", action: .continueChat, chatID: "a", text: nil,
            interruptIfBusy: nil, model: nil, effort: nil, reason: "Asked", createdAt: now, expiresAt: now + 60))
        #expect(reply.status == .done && fixture.waiting == .inProgress(.running) && fixture.log.last?.mode == .userRequested)
        await fixture.remove()
    }

    @Test func anOrphanedPauseIsShownAfterARestartAndEndsWithAUserMessage() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.state.queuePauseOwners = ["a": .coordinator]
        #expect(model.runs["a"] == nil && fixture.waiting == .waiting(.coordinatorPaused))
        try fixture.change("a") { $0.turnInFlightID = "unknown" }
        #expect(fixture.waiting != .waiting(.coordinatorPaused))
        try fixture.change("a") { $0.turnInFlightID = nil }
        _ = await model.sendOrQueue("Go on", project: fixture.project, threadID: "a", localID: "local-user:1", model: "claude-opus-5-6", effort: "high")
        #expect(model.queuePauseOwner(threadID: "a") == nil && fixture.waiting == .inProgress(.running))
        #expect(ChatState.Waiting.failed < .coordinatorPaused && ChatState.Waiting.coordinatorPaused < .reply)
        await fixture.remove()
    }

    @Test func groupActivityBlocksTheSameChatsAsTheBlockingCard() async throws {
        let fixture = try await Fixture(), model = fixture.model
        func blocked() -> Set<String> { model.coordinatorGroupActivity().blocked }
        func byCard() -> Set<String> { Set(model.state.chats.map(\.id).filter(model.chatHasBlockingCard)) }
        #expect(blocked().isEmpty && byCard().isEmpty)
        let session = try #require(model.chat("b")?.nativeSession)
        model.pending = [PendingAction(interaction: AgentInteraction(id: UUID(), session: session, turn: "t", kind: .approval(canAllow: true),
                                                                     reason: nil, details: ""), threadID: "b")]
        let review = SettingsProposalReview(id: "p.json", proposal: .init(chat: "a", changes: []), state: model.state)
        model.settingsProposals = [review]
        #expect(blocked() == ["a", "b"] && byCard() == ["a", "b"])
        #expect(model.hasSettingsProposal(for: "a") && !model.hasSettingsProposal(for: "b") && !model.hasSettingsProposal(for: "unknown"))
        try fixture.change("a") { $0.archived = true }
        #expect(blocked() == ["b"] && byCard() == ["b"])
        model.pending = []; model.settingsProposals = []
        await fixture.remove()
    }
}
