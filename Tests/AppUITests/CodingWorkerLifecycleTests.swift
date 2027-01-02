import AgentContract
import Combine
import Foundation
import os
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI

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

/// Its process ends only after `release`, like a CLI that takes its time to die.
private actor SlowWorker: CodingWorkerExecuting {
    private(set) var cancelled = false
    private var released = false
    func run(_ input: CodingWorkerExecutionInput, onProgress: @escaping @Sendable (CodingWorkerProgress) -> Void,
             onCapability: @escaping @Sendable (AgentCapabilityRecord) -> Void) async -> CodingWorkerResult {
        CodingWorkerResult(workerID: input.request.id, status: .completed, model: "", effort: "", turnsUsed: 0, maxTurns: 1,
                           elapsedSeconds: 0, summary: "")
    }
    func cancel() async {
        cancelled = true
        while !released { try? await Task.sleep(for: .milliseconds(5)) }
    }
    func release() { released = true }
}

@MainActor private struct WorkerFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("worker-\(UUID().uuidString)", isDirectory: true)
    let agent: PlanModelTestAgent
    let model: WorkspaceModel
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
        model = WorkspaceModel(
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

    func start(runner: (any CodingWorkerExecuting)? = nil) {
        model.state.chats[0].codingWorker = CodingWorkerState(id: workerID, goal: "Refactor", model: "claude-opus-5-6", effort: "medium",
                                                              maxTurns: 25, timeoutSeconds: 1200, activity: "Starting")
        model.codingWorkers[id] = CodingWorkerRun(id: workerID, projectID: chat.projectID, runner: runner ?? worker)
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

@Test(.tags(.critical)) @MainActor func aStoppedWorkerSettlesAtOnceAndDoesNotWakeTheChat() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    CodingWorkerInbox.writeActiveMarker(chatID: id, workerID: fixture.workerID)
    model.updateCodingWorkerProgress(chatID: id, workerID: fixture.workerID, progress: .init(turn: 6, activity: "Running Bash"))
    model.stopCodingWorker(chatID: id)
    let stopped = try #require(fixture.chat.codingWorker)
    #expect(stopped.status == .cancelled && stopped.finishedAt != nil && stopped.wakeDelivered && stopped.interruptedByRestart == nil)
    #expect(stopped.currentTurn == 6 && stopped.error?.isEmpty == false)
    // Its process still runs, so the chat is not done yet.
    #expect(model.activity.codingWorkerProgress[id] == nil && fixture.state == .inProgress(.background))
    let marker = CodingWorkerInbox.chatDirectory(chatID: id).appendingPathComponent(CodingWorkerInbox.activeMarkerName)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    // The process ends later; its late report changes nothing.
    fixture.finish(.cancelled)
    #expect(fixture.chat.codingWorker == stopped && model.queuedMessages.isEmpty)
    let revision = model.runsRevision
    for _ in 0..<200 where await !fixture.worker.cancelled || !model.stoppingWorkers.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    #expect(await fixture.worker.cancelled)
    #expect(fixture.state == .done && model.runsRevision != revision)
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

@Test(.tags(.critical)) @MainActor func aWorkerThatEndsDuringTheQuitWakesTheChatAfterTheNextLaunch() async throws {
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

@Test(.tags(.critical)) @MainActor func aRestartContinuesAnInterruptedWorkerOnce() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    model.updateCodingWorkerProgress(chatID: id, workerID: fixture.workerID, progress: .init(turn: 9, activity: "Running Edit"))
    model.stopAllCodingWorkersForShutdown()
    let interrupted = try #require(fixture.chat.codingWorker)
    #expect(interrupted.interruptedByRestart == true && !interrupted.wakeDelivered && interrupted.currentTurn == 9)
    #expect(!model.hasActiveCodingWorker)
    #expect(interrupted.finishedAt != nil && fixture.chat.restartInterruptedAt == interrupted.finishedAt)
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

@Test(.tags(.critical)) @MainActor func aCrashLeavesNoRunningWorkerAndArchivedChatsStayAsleep() async throws {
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

private let chatDirectoryServer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("ChatDirectoryRuntime/server.py")

@MainActor private extension WorkerFixture {
    /// Its own request inbox: a pass over all chats in another test must not take this test's files.
    func isolateInbox() { model.codingWorkerInboxRoot = root.appendingPathComponent("coding-workers", isDirectory: true) }
    var inbox: URL { CodingWorkerInbox.ensureChatDirectory(chatID: id, root: model.codingWorkerInboxRoot) }
    func writeRequest(_ name: String) throws -> URL {
        let url = inbox.appendingPathComponent("\(name).request.json")
        try JSONEncoder().encode(CodingWorkerRequest(id: name, chatID: id, goal: "Do it")).write(to: url)
        return url
    }
    func remote(_ kind: String, text: String = "", approval: String? = nil) -> RemoteCommand {
        RemoteCommand(owner: UUID().uuidString, device: UUID().uuidString, project: chat.projectID.uuidString, chat: id, kind: kind,
                      text: text, approval: approval)
    }
    func queue(_ text: String) async -> DeliveryOutcome {
        await model.sendOrQueue(text, project: model.state.projects[0], threadID: id, localID: "local-user:" + UUID().uuidString,
                                model: "gemini-4-neon", effort: "medium")
    }
}

@MainActor private func eventually(_ condition: @MainActor () async -> Bool) async throws -> Bool {
    for _ in 0..<500 {
        if await condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

private enum RevocationSite: CaseIterable {
    case projectRoles, chatRole, addOn, phoneConfigure, phoneProposal, proposal, sharedRoots, workerSettings, projectWorker, deleteProject
}

@Test(.tags(.critical), arguments: RevocationSite.allCases)
@MainActor private func everyPermissionChangeStopsTheWorker(_ site: RevocationSite) async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    model.state.projects[0].chatRoleID = AgentRoleID.developer
    // A command may apply only a request that narrows access.
    model.state.projects[0].accessPresets = site == .phoneProposal ? ["node"] : []
    let project = model.state.projects[0]
    model.projectID = project.id
    model.chatID = id
    let proposals = fixture.root.appendingPathComponent("proposals", isDirectory: true)
    try FileManager.default.createDirectory(at: proposals, withIntermediateDirectories: true)
    model.settingsProposalDirectory = proposals
    if site == .proposal || site == .phoneProposal {
        var change = SettingsProposal.Change(project: project.path)
        if site == .phoneProposal { change.removePresets = ["node"] } else { change.addPresets = ["node"] }
        try JSONEncoder().encode(SettingsProposal(chat: id, reason: "Build", changes: [change])).write(to: proposals.appendingPathComponent("p.json"))
        model.refreshSettingsProposals()
    }
    fixture.start()
    switch site {
    case .projectRoles: model.updateProjectRoles(project.id, chatRole: AgentRoleID.reader, jobRole: nil, extraRoots: nil, cookieSites: nil)
    case .chatRole: model.selectRole(AgentRoleID.reader)
    case .addOn: model.toggleAddOn(try #require(RoleAddOn.allCases.first))
    case .phoneConfigure:
        let current = model.remoteSettings(fixture.chat, project: project)
        var command = fixture.remote("configure")
        // A model or effort change alone revokes nothing.
        var options = current.options
        options.effort = "medium"
        command.settings = RemoteSettingsChange(options: options, expected: current.options, expectedProjectAccess: current.projectAccess)
        #expect(try await model.executeRemote(command) == "submitted")
        #expect(model.isCodingWorkerActive(chatID: id))
        command.settings?.expected = model.remoteSettings(fixture.chat, project: project).options
        options.role = AgentRoleID.reader
        options.access = nil
        command.settings?.options = options
        #expect(try await model.executeRemote(command) == "submitted")
    case .phoneProposal:
        let card = try #require(await model.remoteSnapshot(projects: [project.id.uuidString], useCache: false).chats.first?.approvals.first)
        #expect(try await model.executeRemote(fixture.remote("allow", text: RemoteCommand.projectSettingsDecision, approval: card.id)) == "submitted")
    case .proposal: model.applySettingsProposal("p.json")
    case .sharedRoots:
        let shared = fixture.root.appendingPathComponent("shared", isDirectory: true)
        try FileManager.default.createDirectory(at: shared, withIntermediateDirectories: true)
        #expect(model.updateSharedRoots([.init(path: shared.path, writable: false)]) == nil)
    case .workerSettings: model.updateCodingWorkerSettings(CodingWorkerSettings(enabled: false))
    case .projectWorker: model.updateProjectCodingWorker(project.id, CodingWorkerOverride(enabled: false))
    case .deleteProject:
        await model.deleteProject(project.id)
        #expect(fixture.chat.isArchived)
    }
    #expect(!model.isCodingWorkerActive(chatID: id))
    let stopped = try #require(fixture.chat.codingWorker)
    #expect(stopped.status == .cancelled && stopped.error == CodingWorkerStopReason.permissionRevoked.message && stopped.wakeDelivered)
    #expect(!model.queuedMessages.contains { $0.id == stopped.wakeLocalID })
    #expect(try await eventually { await fixture.worker.cancelled && model.stoppingWorkers.isEmpty })
}

@Test(.tags(.critical)) @MainActor func deletingAChatStopsItsWorkerAndWaitsForTheProcess() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    // A scheduled-run record needs no agent to confirm the deletion.
    model.state.chats[0].scheduledRecord = UUID()
    let slow = SlowWorker(), inbox = fixture.inbox
    fixture.start(runner: slow)
    CodingWorkerInbox.writeActiveMarker(chatID: id, workerID: fixture.workerID, root: model.codingWorkerInboxRoot)
    #expect(!model.canDeleteChat(id))
    let deletion = Task { await model.deleteChat(id) }
    #expect(try await eventually { await slow.cancelled })
    try await Task.sleep(for: .milliseconds(50))
    #expect(fixture.model.chat(id)?.codingWorker?.error == CodingWorkerStopReason.chatClosed.message)
    #expect(exists(inbox))
    await slow.release()
    await deletion.value
    #expect(model.chat(id) == nil && !exists(inbox) && model.stoppingWorkers.isEmpty)
}

@Test(.tags(.critical)) @MainActor func aStoppingWorkerHoldsTheChatUntilItsProcessIsGone() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    model.state.codingWorker = CodingWorkerSettings(enabled: false)
    let first = SlowWorker(), second = SlowWorker()
    fixture.start(runner: first)
    model.stopCodingWorker(chatID: id)
    fixture.start(runner: second)
    model.stopCodingWorker(chatID: id, reason: .permissionRevoked)
    #expect(!model.isCodingWorkerActive(chatID: id) && model.stoppingWorkers[id] != nil)

    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(fixture.remote("send", text: "Now")) }
    model.error = nil
    #expect(await fixture.queue("Next").isAcceptedOrQueued)
    #expect(model.error?.isEmpty == false && model.queuedMessages.count == 1)
    await model.sendQueuedMessageNow(model.queuedMessages[0].id)
    let request = try fixture.writeRequest("cw-next")
    model.processCodingWorkerRequests(for: id)
    await model.processCodingWorkerRequestsAsync()
    await first.release()
    // The older stop ended; the newer one still holds the chat.
    #expect(try await eventually { await second.cancelled })
    #expect(model.stoppingWorkers[id] != nil && exists(request) && model.queuedMessages.count == 1)
    #expect(await fixture.agent.submitted.isEmpty)

    await second.release()
    #expect(try await fixture.submittedCount(reaching: 1) == 1)
    #expect(model.stoppingWorkers.isEmpty && model.queuedMessages.isEmpty && !exists(request))
}

@Test(.tags(.critical)) @MainActor func messagesWaitWhileAWorkerRunsAndGoOutWhenItEnds() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    fixture.start()
    CodingWorkerInbox.writeActiveMarker(chatID: id, workerID: "cw-newer", root: model.codingWorkerInboxRoot)
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(fixture.remote("send", text: "Now")) }
    #expect(await fixture.queue("Next").isAcceptedOrQueued)
    model.scheduleQueue(threadID: id)
    await model.sendQueuedMessageNow(model.queuedMessages[0].id)
    try await Task.sleep(for: .milliseconds(80))
    #expect(await fixture.agent.submitted.isEmpty)
    #expect(model.queuedMessages.count == 1 && model.error?.isEmpty == false)

    // A cancelled run wakes nobody, but the waiting message goes out. Another worker's marker stays.
    fixture.finish(.cancelled)
    #expect(fixture.chat.codingWorker?.wakeDelivered == true)
    #expect(!model.queuedMessages.contains { $0.id == fixture.chat.codingWorker?.wakeLocalID })
    #expect(exists(fixture.inbox.appendingPathComponent(CodingWorkerInbox.activeMarkerName)))
    #expect(try await fixture.submittedCount(reaching: 1) == 1)
}

@Test @MainActor func aCancelledWorkerKeepsTheQueuePaused() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    fixture.start()
    #expect(await fixture.queue("Next").isAcceptedOrQueued)
    model.runs[id, default: ChatRunState()].queuePaused = true
    fixture.finish(.cancelled)
    try await Task.sleep(for: .milliseconds(80))
    #expect(model.runs[id]?.queuePaused == true && model.queuedMessages.count == 1)
    #expect(await fixture.agent.submitted.isEmpty)
}

@Test @MainActor func aRequestWaitsForTheEndOfItsTurn() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    model.state.codingWorker = CodingWorkerSettings(enabled: false)
    await model.receive(.init(session: fixture.chat.nativeSession, payload: .started(turn: "t")))
    let request = try fixture.writeRequest("cw-early")
    model.processCodingWorkerRequests(for: id)
    await model.processCodingWorkerRequestsAsync()
    #expect(exists(request) && !model.isCodingWorkerActive(chatID: id))
    await fixture.turn("t")
    #expect(!exists(request))
}

@Test @MainActor func anOversizedRequestWakesItsChatOnceAfterTheTurn() async throws {
    // Offline, so the message stays in the queue.
    let fixture = try await WorkerFixture(connected: false), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    let request = fixture.inbox.appendingPathComponent("cw-big.request.json")
    try Data(repeating: 0x20, count: CodingWorkerRequest.maxRequestBytes + 1).write(to: request)
    model.runs[id, default: ChatRunState()].running = true
    await model.processCodingWorkerRequestsAsync()
    #expect(exists(request) && model.queuedMessages.isEmpty)
    model.runs[id, default: ChatRunState()].running = false
    await model.processCodingWorkerRequestsAsync()
    await model.processCodingWorkerRequestsAsync()
    #expect(!exists(request) && !model.isCodingWorkerActive(chatID: id))
    #expect(model.queuedMessages.map(\.id) == ["coding-worker-oversized:cw-big"])
    #expect(model.queuedMessages.first?.text == CodingWorkerWake.oversizedRequestMessage(byteCount: 65537))
    #expect(model.queuedMessages.first?.text.hasPrefix("Switchboard: the Claude coding worker did not start.") == true)
}

@Test @MainActor func anUnusableSpecPathWakesTheChatWithoutAWorker() async throws {
    // Offline, so the message stays in the queue.
    let fixture = try await WorkerFixture(connected: false), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    model.state.chats[0].roleID = AgentRoleID.developer
    let request = fixture.inbox.appendingPathComponent("cw-spec.request.json")
    try JSONEncoder().encode(CodingWorkerRequest(id: "cw-spec", chatID: id, goal: "Do it", specPath: "docs/missing.md")).write(to: request)
    await model.processCodingWorkerRequestsAsync()
    await model.processCodingWorkerRequestsAsync()
    #expect(!exists(request) && !model.isCodingWorkerActive(chatID: id) && fixture.chat.codingWorker == nil)
    #expect(!exists(fixture.inbox.appendingPathComponent(CodingWorkerInbox.activeMarkerName)))
    #expect(model.queuedMessages.map(\.id) == ["coding-worker-spec:cw-spec"])
    let text = try #require(model.queuedMessages.first?.text)
    #expect(text.contains("did not start") && text.contains("`docs/missing.md` is not an existing regular file"))
}

@Test(.tags(.critical)) @MainActor func aRefusedWorkerDuringPendingRestartQueuesAutoContinuation() async throws {
    // Offline, so the refusal message stays in the queue for inspection.
    let fixture = try await WorkerFixture(connected: false), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    model.state.chats[0].roleID = AgentRoleID.developer
    let delegate = AppDelegate()
    delegate.model = model
    let restart = delegate.restart
    restart.start(delegate: delegate)
    model.registerRestartContinuation = { [weak restart, weak model] chatID in
        guard let model else { return }
        restart?.registerContinuation(chatID: chatID, chats: model.state.chats)
    }
    restart.enqueueRestart()
    #expect(model.restartRequested)

    let request = try fixture.writeRequest("cw-pending-restart")
    await model.processCodingWorkerRequestsAsync()
    #expect(!exists(request) && !model.isCodingWorkerActive(chatID: id) && fixture.chat.codingWorker == nil)
    #expect(model.queuedMessages.map(\.id) == ["coding-worker-restart:cw-pending-restart"])
    #expect(model.queuedMessages.first?.text == CodingWorkerWake.restartPendingRefusedMessage())
    #expect(restart.continuationChatIDs == [id] && model.restartWaitingChatIDs == [id])

    restart.cancel()
    await model.shutdown()
}

@Test @MainActor func aWorktreeChatFollowsItsProjectsWorkerSettingsFromTheFirstTurn() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model
    defer { fixture.remove() }
    fixture.isolateInbox()
    let connection = try #require(fixture.chat.nativeSession?.connection), project = model.state.projects[0]
    let worktree = fixture.root.appendingPathComponent("worktree").path
    func offersWorker() throws -> Bool {
        try #require(model.initialChatDirectoryArguments(
            id: "new", agent: connection, projectPath: worktree, projectID: project.id, projectName: project.name,
            permissions: AgentRoleCatalog.preset(AgentRoleID.developer).profile, roleID: AgentRoleID.developer, script: chatDirectoryServer
        )).contains(ChatDirectory.Flag.codingWorker)
    }
    #expect(try offersWorker())
    model.state.projects[0].codingWorker = CodingWorkerOverride(enabled: false)
    #expect(try !offersWorker())
    model.state.projects[0].codingWorker = nil
    model.newChatSubagentChoices[project.id] = false
    #expect(try !offersWorker())
}

@Test(.tags(.critical)) @MainActor func bootStopsOrphanedWorkersBeforeItMarksTheirChats() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    fixture.start()
    model.codingWorkers = [:]
    CodingWorkerInbox.writeActiveMarker(chatID: id, workerID: fixture.workerID, root: model.codingWorkerInboxRoot)
    let request = try fixture.writeRequest("cw-stale")
    let marker = fixture.inbox.appendingPathComponent(CodingWorkerInbox.activeMarkerName)
    let scans = OSAllocatedUnfairLock(initialState: [Bool]())
    let sweeper = ProcessSweeper(instance: "test", table: {
        scans.withLock { $0.append(FileManager.default.fileExists(atPath: marker.path)) }
        return []
    })
    await model.bootNormalizeInterruptedCodingWorkers(sweeper: sweeper, inboxRoot: model.codingWorkerInboxRoot)
    #expect(scans.withLock { $0 } == [true])
    #expect(!exists(marker) && !exists(request) && fixture.chat.codingWorker?.interruptedByRestart == true)
}

@Test @MainActor func backgroundWorkBlocksArchivingButNotAConfirmedDeletion() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    // The fixture never boots, so blockers are compared with those of the idle chat.
    let idleBlockers = model.restartBlockers
    let session = try #require(fixture.chat.nativeSession)
    let subagent = AgentSubagent(id: "a1", title: "Check", type: nil, prompt: "", background: true, depth: 1, startedAt: Date())
    func isHeld(ru: String, en: String) async {
        #expect(model.archiveBlockReason(id, language: .russian)?.contains(ru) == true)
        #expect(model.archiveBlockReason(id, language: .english)?.contains(en) == true)
        #expect(!model.canArchiveChat(id) && !model.canDeleteChat(id) && model.canExplicitlyDeleteChat(id) && model.restartBlockers != idleBlockers)
        let reason = model.archiveBlockReason(id) ?? "-"
        model.error = nil
        #expect(await model.setChatArchived(id, archived: true) == false)
        #expect(model.error == reason)
        await model.archiveChats([id])
        #expect(!model.isArchived(id) && model.error?.contains(reason) == true)
        model.error = nil
    }
    fixture.start(runner: SlowWorker())
    await isHeld(ru: "кодер", en: "coding worker")
    model.codingWorkers[id] = nil
    model.state.chats[0].codingWorker = nil
    await model.receive(.init(session: session, payload: .background(tasks: 1)), from: session.connection)
    await model.receive(.init(session: session, payload: .subagents([subagent])), from: session.connection)
    await isHeld(ru: "фоновые задачи", en: "Background tasks")
    model.crossReviews[id] = try testCrossReview(chatID: id, root: fixture.root)
    await isHeld(ru: "кросс-ревью", en: "cross-review")

    // The engine still reports while it stops the chat.
    await fixture.agent.setDelete {
        await model.receive(.init(session: session, payload: .background(tasks: 7)), from: session.connection)
        await model.receive(.init(session: session, payload: .interaction(.init(id: UUID(), session: session, turn: nil, kind: .approval(canAllow: true), reason: nil, details: ""))), from: session.connection)
        let ignored = await MainActor.run { model.activity.backgroundWaits[id] == 1 && model.pending.isEmpty }
        #expect(ignored)
        return .success(())
    }
    await model.deleteChat(id)
    #expect(model.chat(id) == nil && model.error == nil && model.crossReviews.isEmpty && model.revokedReviewArguments[id] == nil)
    #expect(!model.activity.hasBackgroundActivity(for: id) && model.pending.isEmpty)
    await model.receive(.init(session: session, payload: .background(tasks: 7)), from: session.connection)
    #expect(!model.anyBusy && model.restartBlockers == idleBlockers, "\(model.restartBlockers) \(idleBlockers)")
}

@Test @MainActor func aWorkerStaysReadableWithItsStepsAfterItEnds() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    let steps: [AgentSubagent.Step] = [.init(id: "t", kind: .text, text: "Reading")]
    model.updateCodingWorkerProgress(chatID: id, workerID: fixture.workerID, progress: .init(turn: 99, activity: "Running Read…", steps: steps))
    let live = try #require(model.codingWorkersForDisplay(chatID: id).first)
    #expect(live.isActive && live.currentTurn == 25 && live.activity == "Running Read…")
    // The stored state changes only when the run ends.
    #expect(fixture.chat.codingWorker?.currentTurn == 0)
    #expect(model.activity.codingWorkerProgress[id]?.steps.isEmpty == true)

    fixture.finish(.failed)
    #expect(model.activity.codingWorkerProgress[id] == nil)
    #expect(model.activity.codingWorkerTimelines[id]?[fixture.workerID]?.steps == steps)
    #expect(model.codingWorkersForDisplay(chatID: id).map(\.displayStatus) == [.failed])
}

@Test(.tags(.critical)) @MainActor func aStoppedWorkerStillGetsItsChangedFiles() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.start()
    model.stopCodingWorker(chatID: id)
    model.finishCodingWorker(chatID: id, workerID: fixture.workerID, result: CodingWorkerResult(
        workerID: fixture.workerID, status: .cancelled, model: "", effort: "", turnsUsed: 4, maxTurns: 25, elapsedSeconds: 9,
        summary: "Late", changedFiles: ["M A.swift"], diffStat: "A.swift | 1 +"))
    let worker = try #require(fixture.chat.codingWorker)
    #expect(worker.changedFiles == ["M A.swift"] && worker.diffStat == "A.swift | 1 +")
    #expect(worker.status == .cancelled && worker.summary == nil && worker.currentTurn == 0 && model.queuedMessages.isEmpty)
}

@Test(.tags(.critical)) @MainActor func severalWorkersSurviveARestart() async throws {
    let fixture = try await WorkerFixture(), model = fixture.model, id = fixture.id
    defer { fixture.remove() }
    fixture.isolateInbox()
    fixture.start()
    fixture.finish()
    model.state.chats[0].beginCodingWorker(CodingWorkerState(id: "second", goal: "Second", model: "m", effort: "low", maxTurns: 5, timeoutSeconds: 60))
    // Records an older build left behind: a running entry in the history and a turn above the limit.
    model.state.chats[0].codingWorkerHistory?.append(CodingWorkerState(id: "stale", goal: "Stale", model: "m", effort: "low", maxTurns: 5, timeoutSeconds: 60))
    model.state.chats[0].codingWorkerHistory?[0].currentTurn = 90
    model.state = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(model.state))
    model.normalizeInterruptedCodingWorkers()
    let workers = model.codingWorkersForDisplay(chatID: id)
    #expect(workers.map(\.id) == ["second", fixture.workerID, "stale"])
    #expect(workers.map(\.displayStatus) == [.stopped, .completed, .stopped])
    #expect(workers.allSatisfy { $0.currentTurn <= $0.maxTurns } && workers[1].summary == "COMPLETED")
}

@Test @MainActor func onlyTheNewestWorkersKeepTheirSteps() {
    let activity = ChatActivityStore()
    let ids = (0..<8).map { "w\($0)" }
    for id in ids {
        activity.setCodingWorkerTimeline(.init(.init(turn: 1, activity: nil, steps: [.init(id: id, kind: .text, text: id)])), for: "chat", worker: id)
    }
    activity.retainCodingWorkerTimelines(ids, for: "chat")
    #expect(Set(activity.codingWorkerTimelines["chat"]?.keys.map { $0 } ?? []) == Set(ids.prefix(ChatActivityStore.maxCodingWorkerTimelines)))
    activity.retainCodingWorkerTimelines([], for: "chat")
    #expect(activity.codingWorkerTimelines["chat"] == nil)
}
