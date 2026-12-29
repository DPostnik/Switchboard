import AgentContract
import Foundation
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI

@MainActor private struct StallFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("stall-\(UUID().uuidString)", isDirectory: true)
    let agent: PlanModelTestAgent
    let model: WorkspaceModel
    let id: String
    let session: AgentSessionReference

    init() async throws {
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        agent = PlanModelTestAgent(connection: profile.connection, models: [
            AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium"])])
        await agent.setCancelReply(.success(.requested))
        let project = Project(path: root.appendingPathComponent("Repo").path)
        try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
        session = .init(connection: profile.connection, nativeID: UUID().uuidString)
        let chat = Chat(session: session, projectID: project.id, title: "Work", model: "gemini-4-neon")
        id = chat.id
        model = WorkspaceModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: root, generationHome: root, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root, jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.turnCheckDelay = .seconds(30)
        model.state.projects = [project]
        model.state.chats = [chat]
        // The store records items only for a chat it knows.
        try await model.store.save(model.state)
        await model.connect(profile.connection)
    }
    func remove() {
        model.stopTurnChecks(); model.stopAllTurnStallWatches()
        try? FileManager.default.removeItem(at: root)
    }
    func receive(_ payload: AgentEvent.Payload) async { await model.receive(.init(session: session, payload: payload), from: session.connection) }
    func startTurn(_ turn: String = "stuck", prompt: String? = "Fix the bug") async {
        await receive(.started(turn: turn))
        guard let prompt else { return }
        var item = TranscriptItem(id: "user:" + turn, kind: "user", text: prompt)
        item.turnID = turn
        await receive(.item(item))
    }
    func call(_ title: String, _ kind: AgentToolCall.Kind, _ status: AgentToolCall.Status = .inProgress, bytes: Int? = nil) async {
        var item = TranscriptItem(id: "c", kind: "activity", text: title)
        item.toolCall = AgentToolCall(id: "c", kind: kind, status: status, title: title)
        item.toolCall?.inputBytes = bytes
        await receive(.item(item))
    }
    /// A regular check `seconds` from now.
    @discardableResult func check(after seconds: TimeInterval) -> TurnStallState? {
        let now = Date().addingTimeInterval(seconds)
        model.turnStallClock.lastCheck = now.addingTimeInterval(-TurnStallWatch.checkInterval)
        model.checkStalledTurns(now: now)
        return model.activity.turnStalls[id]
    }
    func end(_ status: AgentExecutionOutcome, turn: String = "stuck") async {
        await receive(.completed(.init(id: turn, status: status, hasError: status == .failed, error: nil,
            history: AgentHistoryTurn(id: turn, items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true))))
    }
    func assistant(_ text: String, turn: String = "stuck") async {
        var item = TranscriptItem(id: "a:" + turn, kind: "assistant", text: text)
        item.turnID = turn
        await receive(.item(item))
    }
    /// A check past the watchdog limit, waited to its end.
    func watchdog(after seconds: TimeInterval = 730) async throws {
        check(after: seconds)
        for _ in 0..<600 where !model.turnStallClock.watchdogInFlight.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(model.turnStallClock.watchdogInFlight.isEmpty)
        await model.autonomyIntake.settle()
    }
    var watchdogIncidents: [AutonomyIncident] { model.autonomyIntake.incidents.filter { $0.code.hasPrefix("turn-watchdog.") } }
    func submitted(reaching count: Int) async throws -> [AgentExecutionRequest] {
        for _ in 0..<300 where await agent.submitted.count < count { try await Task.sleep(for: .milliseconds(10)) }
        return await agent.submitted
    }
}

@MainActor struct TurnStallIntegrationTests {
    @Test func aSilentTurnIsMarkedAndActivityClearsTheMark() async throws {
        let fixture = try await StallFixture(), model = fixture.model
        defer { fixture.remove() }
        await fixture.startTurn()
        #expect(fixture.check(after: 100) == nil)
        #expect(fixture.check(after: 190)?.reason == .silentThinking)
        await fixture.receive(.status(turn: "stuck", text: "Thinking"))
        #expect(model.activity.turnStalls.isEmpty)
        fixture.check(after: 190)
        await fixture.end(.completed)
        #expect(model.activity.turnStalls.isEmpty && !model.checkStalledTurns())
        #expect(await fixture.agent.cancelled.isEmpty)
    }

    @Test func sleepWorkersBackgroundWorkAndLongCallsAreNotStuck() async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        await fixture.startTurn()
        // The check comes hours late: the Mac slept.
        model.checkStalledTurns(now: Date().addingTimeInterval(20_000))
        #expect(model.activity.turnStalls.isEmpty)
        model.turnStallClock.awakeSince = nil

        await fixture.receive(.backgroundTasks([AgentBackgroundTask(id: "b", kind: .shell, title: "build", startedAt: Date())]))
        #expect(fixture.check(after: 5_000) == nil)
        await fixture.receive(.backgroundTasks([]))
        // Silence counts from the end of that work.
        #expect(fixture.check(after: 5_100) == nil)
        #expect(fixture.check(after: 5_200)?.reason == .silentThinking)

        model.codingWorkers[id] = CodingWorkerRun(id: "w", projectID: model.state.projects[0].id, runner: StallTestWorker())
        #expect(fixture.check(after: 9_000) == nil)
        model.codingWorkers[id] = nil

        await fixture.receive(.interaction(AgentInteraction(id: UUID(), session: fixture.session, turn: "stuck", kind: .approval(canAllow: true),
                                                            reason: "Write", details: "", canAllowTurn: false)))
        #expect(fixture.check(after: 15_000) == nil)
        model.pending = []

        await fixture.call("swift test", .execute)
        #expect(fixture.check(after: 90_000) == nil)
        #expect(await fixture.agent.cancelled.isEmpty)
    }

    @Test(.tags(.critical)) func aRunawayArgumentStreamIsStoppedOnceAndNeverRepeated() async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        await fixture.startTurn()
        await fixture.call("Write big", .edit, .pending, bytes: 1_000)
        #expect(model.activity.toolArgumentProgress[id] == nil)
        await fixture.call("Write big", .edit, .pending, bytes: 70_000)
        #expect(model.activity.toolArgumentProgress[id]?.bytes == 70_000)
        #expect(fixture.check(after: 1) == nil)
        await fixture.call("Write big", .edit, .pending, bytes: 131_072)
        #expect(fixture.check(after: 1)?.reason == .runawayOutput)
        #expect(model.warning?.contains("128") == true)
        fixture.check(after: 16)
        for _ in 0..<200 where await fixture.agent.cancelled.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        fixture.check(after: 31)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fixture.agent.cancelled == ["stuck"])
        await fixture.end(.cancelled)
        #expect(model.activity.toolArgumentProgress.isEmpty && model.queuedMessages.isEmpty)
        #expect(await fixture.agent.submitted.isEmpty)
    }

    @Test(.tags(.critical)) func stopEndsAStuckTurnWithoutRepeatingIt() async throws {
        let fixture = try await StallFixture(), model = fixture.model
        defer { fixture.remove() }
        await fixture.startTurn()
        fixture.check(after: 200)
        await model.interruptThread(fixture.id)
        await fixture.end(.cancelled)
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fixture.agent.cancelled == ["stuck"])
        #expect(await fixture.agent.submitted.isEmpty)
        #expect(model.queuedMessages.isEmpty && !model.isBusy(threadID: fixture.id))
    }

    @Test(.tags(.critical)) func retrySendsTheRequestOnceAfterACleanCancel() async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        await fixture.startTurn()
        // Retry works only on a stuck turn.
        await model.retryStuckTurn(id)
        #expect(await fixture.agent.cancelled.isEmpty)
        fixture.check(after: 200)
        await model.retryStuckTurn(id)
        await model.retryStuckTurn(id)
        #expect(await fixture.agent.cancelled == ["stuck"])
        #expect(model.queuedMessages.map(\.text) == ["Fix the bug"] && model.runs[id]?.priorityMessageID == model.queuedMessages.first?.id)
        #expect(await fixture.agent.submitted.isEmpty)
        await fixture.end(.cancelled)
        let sent = try await fixture.submitted(reaching: 1)
        #expect(sent.count == 1 && sent.first?.prompt.contains("Fix the bug") == true)
        #expect(model.queuedMessages.isEmpty)
    }

    @Test(.tags(.critical), arguments: [AgentExecutionOutcome.uncertain, .failed])
    func retryAfterAnUnclearEndWaitsForTheUser(outcome: AgentExecutionOutcome) async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        await fixture.startTurn()
        fixture.check(after: 200)
        await model.retryStuckTurn(id)
        await fixture.end(outcome)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await fixture.agent.submitted.isEmpty)
        #expect(model.queuedMessages.map(\.text) == ["Fix the bug"] && model.runs[id]?.queuePaused == true)
    }

    @Test(.tags(.critical)) func retryQueuesNothingWithoutAnInterruptionOrARequest() async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        await fixture.agent.setCancelReply(.unavailable)
        await fixture.startTurn()
        fixture.check(after: 200)
        await model.retryStuckTurn(id)
        #expect(model.queuedMessages.isEmpty && model.error != nil)
        await fixture.end(.completed)
        // A turn the agent started itself has no request of the user.
        await fixture.startTurn("own", prompt: nil)
        fixture.check(after: 200)
        model.error = nil
        await model.retryStuckTurn(id)
        #expect(model.error != nil && model.queuedMessages.isEmpty)
        #expect(await fixture.agent.cancelled == ["stuck"])
        #expect(await fixture.agent.submitted.isEmpty)
    }

    @Test(.tags(.critical), arguments: [true, false])
    func aFinishedTurnWithoutItsProcessIsCompleted(replyInAppTranscript: Bool) async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        model.state.projects[0].autonomyMode = .groomingOnly
        await fixture.agent.setProbe { _ in .success(.init(processState: .gone, finalAssistantReply: replyInAppTranscript ? nil : "All fixed")) }
        // The history reload after the turn: the adapter knows the reply only when the app received it.
        let known = [TranscriptItem(id: "user:stuck", kind: "user", text: "Fix the bug")]
            + (replyInAppTranscript ? [TranscriptItem(id: "a:stuck", kind: "assistant", text: "All fixed")] : [])
        await fixture.agent.setHistory([AgentHistoryTurn(id: "stuck", items: known, startedAt: nil, completedAt: nil, duration: nil)])
        await fixture.startTurn()
        if replyInAppTranscript { await fixture.assistant("All fixed") }
        try await fixture.watchdog(after: 700)
        #expect(await fixture.agent.probed.isEmpty)
        try await fixture.watchdog()
        #expect(await fixture.agent.probed == ["stuck"])
        #expect(model.runningTurnID(for: id) == nil && !model.isBusy(threadID: id) && model.activity.turnStalls.isEmpty)
        #expect(model.completedTurns[id + ":stuck"]?.status == .completed && model.completedTurns[id + ":stuck"]?.hasError == false)
        #expect(model.chat(id)?.recap == "All fixed" && model.chat(id)?.lastTurnFailed == nil)
        await model.historyRefreshTasks[id]?.value
        #expect(await !fixture.agent.historyReads.isEmpty)
        let replies = try await model.store.recentMessages(conversationID: id, limit: 10).filter { $0.kind == "assistant" }
        #expect(replies.map(\.text) == ["All fixed"] && replies.first?.turnID == "stuck")
        #expect(fixture.watchdogIncidents.isEmpty && model.autonomyIntake.overviewEvents.isEmpty && model.error == nil)
        #expect(await fixture.agent.submitted.isEmpty)
    }

    @Test(.tags(.critical)) func aTurnThatLostItsProcessWithoutAReplyFailsWithAnAlert() async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        model.state.projects[0].autonomyMode = .groomingOnly
        await fixture.agent.setProbe { _ in .success(.init(processState: .gone)) }
        await fixture.startTurn()
        // A progress note before a tool call is not the final reply.
        await fixture.assistant("Reading the file")
        await fixture.call("Read a.swift", .read, .completed)
        try await fixture.watchdog()
        #expect(model.runningTurnID(for: id) == nil && !model.isBusy(threadID: id))
        #expect(model.completedTurns[id + ":stuck"]?.status == .failed && model.chat(id)?.lastTurnFailed == true)
        #expect(fixture.watchdogIncidents.map(\.code) == ["turn-watchdog.process-gone-no-reply"] && fixture.watchdogIncidents.first?.severity == .p1)
        let event = try #require(model.autonomyIntake.unsettledOverviewEvents.first)
        #expect(event.episodeKey == "turn-watchdog:\(id):stuck" && event.tone == .critical && event.chatID == id && model.overviewAutonomyDecisions.isEmpty)
        #expect(model.notices.filter { $0.threadID == id }.count == 1)
        #expect(await fixture.agent.submitted.isEmpty)
    }

    @Test(.tags(.critical)) func aLiveSilentTurnIsKeptAndAlertsOnce() async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        model.state.projects[0].autonomyMode = .groomingOnly
        await fixture.agent.setProbe { _ in .success(.init(processState: .alive)) }
        await fixture.startTurn()
        try await fixture.watchdog()
        // The same turn is checked at most once a minute.
        try await fixture.watchdog(after: 745)
        #expect(await fixture.agent.probed.count == 1)
        try await fixture.watchdog(after: 800)
        #expect(await fixture.agent.probed.count == 2)
        #expect(model.runningTurnID(for: id) == "stuck" && model.activity.turnStalls[id] != nil)
        #expect(fixture.watchdogIncidents.map(\.code) == ["turn-watchdog.stalled-no-reply"] && fixture.watchdogIncidents.first?.severity == .p1)
        #expect(fixture.watchdogIncidents.first?.occurrences == 1)
        let event = try #require(model.autonomyIntake.unsettledOverviewEvents.first)
        #expect(event.episodeKey == "turn-watchdog-stalled:\(id):stuck" && event.tone == .warning && event.occurrences == 1 && model.overviewAutonomyDecisions.isEmpty)
        #expect(model.notices.filter { $0.threadID == id }.count == 1)
        #expect(await fixture.agent.cancelled.isEmpty)
        await fixture.end(.completed)
        await model.autonomyIntake.settle()
        #expect(model.autonomyIntake.unsettledOverviewEvents.isEmpty && model.autonomyIntake.overviewEvents.first?.resolvedAt != nil)
    }

    @Test(.tags(.critical)) func activityDuringTheCheckKeepsTheTurn() async throws {
        let fixture = try await StallFixture(), model = fixture.model, id = fixture.id
        defer { fixture.remove() }
        await fixture.agent.setProbe { _ in
            await fixture.receive(.status(turn: "stuck", text: "Thinking"))
            return .success(.init(processState: .gone))
        }
        await fixture.startTurn()
        try await fixture.watchdog()
        #expect(await fixture.agent.probed == ["stuck"])
        #expect(model.runningTurnID(for: id) == "stuck" && model.error == nil)
    }
}

private actor StallTestWorker: CodingWorkerExecuting {
    func run(_ input: CodingWorkerExecutionInput, onProgress: @escaping @Sendable (CodingWorkerProgress) -> Void,
             onCapability: @escaping @Sendable (AgentCapabilityRecord) -> Void) async -> CodingWorkerResult {
        CodingWorkerResult(workerID: input.request.id, status: .completed, model: "", effort: "", turnsUsed: 0, maxTurns: 1, elapsedSeconds: 0, summary: "")
    }
    func cancel() async {}
}
