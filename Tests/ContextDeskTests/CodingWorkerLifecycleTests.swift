import AgentContract
import Combine
import Foundation
import Testing
@testable import ContextCore
@testable import ContextDesk

/// Records the stop; the tests report the outcome through `finishCodingWorker` themselves.
private actor IdleWorker: CodingWorkerExecuting {
    private(set) var cancelled = false
    func run(_ input: CodingWorkerExecutionInput, onProgress: @escaping @Sendable (CodingWorkerProgress) -> Void,
             onCapability: @escaping @Sendable (AgentCapabilityRecord) -> Void) async -> CodingWorkerResult {
        CodingWorkerResult(workerID: input.request.id, status: .completed, model: "", effort: "", turnsUsed: 0, maxTurns: 1,
                           elapsedSeconds: 0, summary: "")
    }
    func cancel() async { cancelled = true }
}

@MainActor private struct WorkerFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("worker-\(UUID().uuidString)", isDirectory: true)
    let agent: PlanModelTestAgent
    let model: DeskModel
    let worker = IdleWorker()
    /// Unique per test: the request inbox is shared by the whole test run.
    let id: String
    let workerID = "cw-" + UUID().uuidString.lowercased()
    var chat: Chat { model.chat(id)! }
    var state: ChatState { model.chatState(chat, model.chatStateContext()) }

    init(connected: Bool = true) async throws {
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        let connection = profile.connection
        agent = PlanModelTestAgent(connection: connection, models: [
            AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium"])])
        let home = root.appendingPathComponent("antigravity")
        let project = Project(path: root.appendingPathComponent("Repo").path)
        try FileManager.default.createDirectory(atPath: project.path, withIntermediateDirectories: true)
        let chat = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Work", model: "gemini-4-neon")
        id = chat.id
        model = DeskModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.turnCheckDelay = .seconds(30)
        model.state.projects = [project]
        model.state.chats = [chat]
        if connected { await model.connect(connection) } else { await agent.setFailConnect(true) }
    }

    func start() {
        model.state.chats[0].codingWorker = CodingWorkerState(id: workerID, goal: "Refactor", model: "claude-opus-5-6", effort: "medium",
                                                              maxTurns: 25, timeoutSeconds: 1200, activity: "Starting")
        model.codingWorkers[id] = CodingWorkerRun(id: workerID, projectID: chat.projectID, runner: worker)
    }
    func finish(_ status: CodingWorkerStatus = .completed) {
        model.finishCodingWorker(chatID: id, workerID: workerID, result: CodingWorkerResult(
            workerID: workerID, status: status, model: "claude-opus-5-6", effort: "medium", turnsUsed: 4, maxTurns: 25,
            elapsedSeconds: 9, summary: "COMPLETED"))
    }
    func turn(_ turn: String, status: AgentExecutionOutcome = .completed) async {
        await model.receive(.init(session: chat.nativeSession, payload: .started(turn: turn)))
        await model.receive(.init(session: chat.nativeSession, payload: .completed(.init(id: turn, status: status, hasError: status == .failed,
            error: nil, history: AgentHistoryTurn(id: turn, items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
    }
    func submittedCount(reaching count: Int) async throws -> Int {
        for _ in 0..<300 where await agent.submitted.count < count { try await Task.sleep(for: .milliseconds(10)) }
        return await agent.submitted.count
    }
    func remove() {
        model.stopTurnChecks()
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: CodingWorkerInbox.chatDirectory(chatID: id))
    }
}

@Test @MainActor func aChatWorksEverywhereWhileItsCodingWorkerRuns() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    #expect(fixture.state == .done && model.canDeleteChat(id) && model.isChatIdleForAutoAdvance(id))
    let later = Date().addingTimeInterval(30 * 24 * 3600)
    #expect(model.autoArchiveCandidates(now: later) == [id])

    fixture.start()
    model.updateCodingWorkerProgress(chatID: id, workerID: fixture.workerID, progress: .init(turn: 3, activity: "Running Edit"))
    #expect(fixture.state == .inProgress(.running))
    #expect(!model.isBusy(threadID: id))
    #expect(!model.canDeleteChat(id) && model.autoArchiveCandidates(now: later).isEmpty)
    #expect(!model.isChatIdleForAutoAdvance(id) && !model.needsTurnCheck(id))
    #expect(model.anyBusy && !model.readyForRestart)
    #expect(model.restartBlockers.contains(L10n.text("Работает кодер: ", "Coding worker running: ") + "Work"))

    let live = model.runActivity(threadID: id)
    #expect(live.status?.hasSuffix("Running Edit") == true && live.since == fixture.chat.codingWorker?.startedAt)
    let fringe = FringeSnapshotSource.snapshot(model: model)
    #expect(fringe.working == [id] && fringe.chats.first?.activity == live.status)
    let row = model.sidebarSnapshot(SidebarListing()).projects.first
    #expect(row?.runningChatIDs == [id])
    let remote = try #require(await model.remoteSnapshot(projects: [fixture.chat.projectID.uuidString], useCache: false).chats.first)
    #expect(remote.running && remote.canInterrupt == true && remote.activity == live.status && remote.runningSince != nil)
}

@Test @MainActor func onlyTheStartAndEndOfACodingWorkerPublishTheModel() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    var changes = 0
    let observer = model.objectWillChange.sink { changes += 1 }
    defer { observer.cancel() }
    let revision = model.runsRevision
    for turn in 1...5 {
        model.updateCodingWorkerProgress(chatID: id, workerID: fixture.workerID, progress: .init(turn: turn, activity: "Step \(turn)"))
    }
    #expect(changes == 0 && model.runsRevision == revision)
    // Same key, new value: nothing to redraw.
    model.codingWorkers[id] = CodingWorkerRun(id: fixture.workerID, projectID: fixture.chat.projectID, runner: fixture.worker)
    #expect(changes == 0 && model.runsRevision == revision)
    model.codingWorkers[id] = nil
    #expect(changes == 1 && model.runsRevision == revision &+ 1)
}

@Test @MainActor func aTurnThatDelegatesAnnouncesNothingUntilTheWorkIsDone() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    await fixture.turn("delegates")
    #expect(!fixture.chat.hasUnreadResponse && model.notices.isEmpty && model.turnCheckTimers.isEmpty)
    #expect(fixture.state == .inProgress(.running))

    // A failed turn is reported even while the worker runs.
    await fixture.turn("fails", status: .failed)
    #expect(fixture.chat.hasUnreadResponse && model.notices.count == 1)
}

@Test @MainActor func aRefusedWorkerRequestStillAnnouncesTheTurn() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    model.state.codingWorker = CodingWorkerSettings(enabled: false)
    let request = CodingWorkerInbox.ensureChatDirectory(chatID: id).appendingPathComponent("cw-refused.request.json")
    try JSONEncoder().encode(CodingWorkerRequest(id: "cw-refused", chatID: id, goal: "Do it")).write(to: request)
    #expect(CodingWorkerInbox.hasPendingRequest(chatID: id))
    await fixture.turn("refused")
    #expect(!model.isCodingWorkerActive(chatID: id) && !CodingWorkerInbox.hasPendingRequest(chatID: id))
    #expect(fixture.chat.hasUnreadResponse && model.notices.count == 1 && model.turnCheckTimers.count == 1)
}

@Test(arguments: [CodingWorkerStatus.completed, .blocked, .maxTurns, .timedOut, .rateLimited, .authError, .failed])
@MainActor func everyWorkerOutcomeWakesTheChatOnce(_ status: CodingWorkerStatus) async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    fixture.finish(status)
    #expect(!model.isCodingWorkerActive(chatID: id) && model.activity.codingWorkerProgress[id] == nil)
    #expect(fixture.chat.codingWorker?.status == status && fixture.chat.codingWorker?.wakeDelivered == true)
    // Fringe must not announce the chat as finished before the wakeup starts its turn.
    #expect(FringeSnapshotSource.snapshot(model: model).working == [id])
    fixture.finish(status)
    #expect(try await fixture.submittedCount(reaching: 1) == 1)
    #expect(model.queuedMessages.isEmpty)
}

@Test @MainActor func aStoppedWorkerSettlesAtOnceAndDoesNotWakeTheChat() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    CodingWorkerInbox.writeActiveMarker(chatID: id, workerID: fixture.workerID)
    model.updateCodingWorkerProgress(chatID: id, workerID: fixture.workerID, progress: .init(turn: 6, activity: "Running Bash"))
    model.stopCodingWorker(chatID: id)
    let stopped = try #require(fixture.chat.codingWorker)
    #expect(stopped.status == .cancelled && stopped.finishedAt != nil && stopped.wakeDelivered && stopped.interruptedByRestart == nil)
    #expect(stopped.currentTurn == 6 && stopped.error?.isEmpty == false)
    #expect(model.activity.codingWorkerProgress[id] == nil && fixture.state == .done)
    let marker = CodingWorkerInbox.chatDirectory(chatID: id).appendingPathComponent(CodingWorkerInbox.activeMarkerName)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    // The process ends later; its late report changes nothing.
    fixture.finish(.cancelled)
    #expect(fixture.chat.codingWorker == stopped && model.queuedMessages.isEmpty)
    for _ in 0..<200 where await !fixture.worker.cancelled { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await fixture.worker.cancelled)
}

@Test @MainActor func aWakeupThatCannotBeSentAsksForAttention() async throws {
    // The agent cannot connect: the wakeup waits in the paused queue.
    let offline = try await WorkerFixture(connected: false)
    defer { offline.remove() }
    offline.start()
    offline.finish()
    for _ in 0..<300 where offline.chat.lastTurnFailed != true { try await Task.sleep(for: .milliseconds(10)) }
    #expect(offline.state == .waiting(.failed) && offline.chat.hasUnreadResponse && offline.chat.recap?.isEmpty == false)
    #expect(offline.model.queuedMessages.count == 1 && !offline.model.hasDeliverableQueue && offline.model.notices.count == 1)

    // The chat's agent is not registered any more: nothing can be queued.
    let gone = try await WorkerFixture()
    defer { gone.remove() }
    gone.start()
    gone.model.state.chats[0].nativeSession = nil
    gone.finish()
    #expect(gone.chat.lastTurnFailed == true && gone.chat.hasUnreadResponse)
    #expect(gone.model.queuedMessages.isEmpty && gone.model.notices.count == 1)
}

@Test @MainActor func aWorkerThatEndsDuringTheQuitWakesTheChatAfterTheNextLaunch() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model
    defer { fixture.remove() }
    fixture.start()
    model.shuttingDown = true
    fixture.finish()
    #expect(model.queuedMessages.map(\.heldForRestart) == [true])
    model.shuttingDown = false
    model.releaseQueueHeldForRestart()
    #expect(try await fixture.submittedCount(reaching: 1) == 1)
}

@Test @MainActor func aRestartContinuesAnInterruptedWorkerOnce() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    model.updateCodingWorkerProgress(chatID: id, workerID: fixture.workerID, progress: .init(turn: 9, activity: "Running Edit"))
    model.stopAllCodingWorkersForShutdown()
    let interrupted = try #require(fixture.chat.codingWorker)
    #expect(interrupted.interruptedByRestart == true && !interrupted.wakeDelivered && interrupted.currentTurn == 9)
    #expect(!model.hasActiveCodingWorker)
    // The process reports while the app quits; the interruption stands.
    fixture.finish(.cancelled)
    #expect(fixture.chat.codingWorker == interrupted)

    model.continueInterruptedCodingWorkersAfterRestart()
    #expect(fixture.chat.codingWorker?.wakeDelivered == true)
    #expect(model.queuedMessages.first?.text.contains("interrupted_by_restart") == true)
    model.continueInterruptedCodingWorkersAfterRestart()
    #expect(try await fixture.submittedCount(reaching: 1) == 1)
    #expect(model.queuedMessages.isEmpty)
}

@Test @MainActor func aCrashLeavesNoRunningWorkerAndArchivedChatsStayAsleep() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    model.codingWorkers = [:]
    CodingWorkerInbox.writeActiveMarker(chatID: id, workerID: fixture.workerID)
    model.normalizeInterruptedCodingWorkers()
    #expect(fixture.chat.codingWorker?.status == .cancelled && fixture.chat.codingWorker?.interruptedByRestart == true)
    let marker = CodingWorkerInbox.chatDirectory(chatID: id).appendingPathComponent(CodingWorkerInbox.activeMarkerName)
    #expect(!FileManager.default.fileExists(atPath: marker.path))

    model.state.chats[0].archived = true
    model.continueInterruptedCodingWorkersAfterRestart()
    #expect(fixture.chat.codingWorker?.wakeDelivered == false && model.queuedMessages.isEmpty)
}
