import AgentContract
import Combine
import Observation
import Foundation
import Testing
import AppCore
@testable import AppUI

@MainActor private func publicationModel(_ root: URL, store: AppStore) -> WorkspaceModel {
    WorkspaceModel(store: store, summaryResources: nil,
              jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
}

/// Records every coalesced write; `blockNext` holds the next write open until `release()`.
@MainActor private final class WriteLog {
    var snapshots: [SavedState] = []
    var blockNext = false
    private var gate: CheckedContinuation<Void, Never>?
    func record(_ snapshot: SavedState) async {
        snapshots.append(snapshot)
        guard blockNext else { return }
        blockNext = false
        await withCheckedContinuation { gate = $0 }
    }
    func release() { gate?.resume(); gate = nil }
}

@Test @MainActor func persistCoalescesCallsAndQueuesOneFollowUpDuringARunningWrite() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("state.sqlite"))
    let model = publicationModel(root, store: store)
    model.persistDelay = .milliseconds(50)
    let log = WriteLog()
    model.persistWriter = { await log.record($0) }
    // Several calls within the delay: one write of the latest state.
    model.state.model = "one"; model.saveAgentChoice()
    model.state.model = "two"; model.saveAgentChoice()
    model.state.model = "three"; model.saveAgentChoice()
    #expect(model.persistWrites == 0)
    // Under parallel test load the delayed task may run late; wait for it instead of assuming the delay.
    for _ in 0..<500 where model.persistWrites == 0 { try await Task.sleep(for: .milliseconds(10)) }
    try await Task.sleep(for: model.persistDelay * 2)
    #expect(model.persistWrites == 1)
    #expect(log.snapshots.map(\.model) == ["three"])
    // Calls while a write runs: exactly one follow-up, carrying the state as it is at write time.
    log.blockNext = true
    model.state.model = "four"; model.saveAgentChoice()
    for _ in 0..<500 where log.snapshots.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    #expect(log.snapshots.map(\.model) == ["three", "four"])
    model.state.model = "five"; model.saveAgentChoice()
    model.state.model = "six"; model.saveAgentChoice()
    log.release()
    await model.flushPersist()
    #expect(model.persistWrites == 3)
    #expect(log.snapshots.map(\.model) == ["three", "four", "six"])
    try await Task.sleep(for: model.persistDelay * 2)
    #expect(model.persistWrites == 3)
    // The quit path writes at once through the store, without waiting for the delay.
    model.persistWriter = nil
    model.state.model = "flushed"; model.saveAgentChoice()
    await model.flushPersist()
    #expect(model.persistWrites == 4)
    #expect(try await store.load().model == "flushed")
    await model.flushPersist()
    #expect(model.persistWrites == 4)
}

@Test @MainActor func identicalRunStatusUsageAndWaitsDoNotPublish() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = publicationModel(root, store: AppStore(file: root.appendingPathComponent("state.sqlite")))
    let chat = Chat(id: "run", projectID: UUID(), title: "Chat", model: "fixture")
    model.state.chats = [chat]
    let source = try #require(chat.nativeSession)
    // `changes`: the model's publications; `live`: the activity store's; `combined`: what phone sync, notch and Fringe follow.
    var changes = 0, live = 0, combined = 0
    let observers = [model.objectWillChange.sink { changes += 1 }, model.activity.changes.sink { live += 1 },
                     model.changes.sink { combined += 1 }]
    defer { observers.forEach { $0.cancel() } }
    await model.receive(.init(session: source, payload: .started(turn: "turn")))
    #expect(model.isBusy(threadID: chat.id))
    #expect(changes == 1 && live == 0)
    await model.receive(.init(session: source, payload: .started(turn: "turn")))
    #expect(changes == 1 && live == 0)
    // Status lines, usage, background waits and sub-agents change the activity store only.
    await model.receive(.init(session: source, payload: .status(turn: "turn", text: "Thinking")))
    #expect(model.runActivity(threadID: chat.id).status == "Thinking")
    #expect(changes == 1 && live == 1)
    await model.receive(.init(session: source, payload: .status(turn: "turn", text: "Thinking")))
    #expect(live == 1)
    await model.receive(.init(session: source, payload: .status(turn: "turn", text: "Reading")))
    #expect(model.runActivity(threadID: chat.id).status == "Reading")
    #expect(live == 2)
    let usage = UsageSnapshot(measuredAt: Date(timeIntervalSince1970: 10))
    await model.receive(.init(session: source, payload: .usage(turn: nil, total: nil, snapshot: usage)))
    #expect(model.usage[chat.id] == usage && model.activity.usage[chat.id] == usage)
    #expect(live == 3)
    await model.receive(.init(session: source, payload: .usage(turn: nil, total: nil, snapshot: usage)))
    #expect(live == 3)
    await model.receive(.init(session: source, payload: .background(tasks: 0)))
    await model.receive(.init(session: source, payload: .subagents([])))
    #expect(live == 3)
    await model.receive(.init(session: source, payload: .background(tasks: 2)))
    #expect(model.backgroundWaits[chat.id] == 2)
    #expect(live == 4)
    await model.receive(.init(session: source, payload: .background(tasks: 2)))
    #expect(live == 4)
    let agent = AgentSubagent(id: "sub", title: "Explore", type: nil, prompt: "Find the files", background: false, depth: 1,
                              startedAt: Date(timeIntervalSince1970: 20))
    await model.receive(.init(session: source, payload: .subagents([agent])))
    #expect(model.subagents[chat.id] == [agent])
    #expect(live == 5)
    await model.receive(.init(session: source, payload: .subagents([agent])))
    #expect(changes == 1 && live == 5 && combined == 6)
    // The next turn starts without the previous turn's status line.
    await model.receive(.init(session: source, payload: .completed(completion("turn"))))
    #expect(!model.isBusy(threadID: chat.id))
    await model.receive(.init(session: source, payload: .started(turn: "next")))
    #expect(model.isBusy(threadID: chat.id) && model.runActivity(threadID: chat.id).status == nil)
}

private func completion(_ turn: String) -> AgentTurnCompletion {
    .init(id: turn, status: .completed, hasError: false, error: nil,
          history: AgentHistoryTurn(id: turn, items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true))
}

/// The views that show live activity read it through the model in their body. Observation must see those reads, or
/// the views would no longer refresh now that the model does not publish these values.
@Test @MainActor func liveActivityReadsThroughTheModelAreTracked() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = publicationModel(root, store: AppStore(file: root.appendingPathComponent("state.sqlite")))
    let chat = Chat(id: "live", projectID: UUID(), title: "Chat", model: "fixture")
    model.state.chats = [chat]
    model.chatID = chat.id
    let source = try #require(chat.nativeSession)
    await model.receive(.init(session: source, payload: .started(turn: "turn")))
    func tracked(_ read: @escaping @MainActor () -> Void, after change: () async -> Void) async -> Bool {
        let fired = FiredFlag()
        withObservationTracking { read() } onChange: { fired.set() }
        await change()
        return fired.value
    }
    // ChatHistoryView: the working row's status line.
    #expect(await tracked({ _ = model.workingStatus }) {
        await model.receive(.init(session: source, payload: .status(turn: "turn", text: "Reading")))
    })
    #expect(model.workingStatus == "Reading")
    // ChatContextRing: the open chat's usage.
    #expect(await tracked({ _ = model.activity.usage[chat.id] }) {
        await model.receive(.init(session: source, payload: .usage(turn: nil, total: nil, snapshot: UsageSnapshot(last: 5, measuredAt: Date()))))
    })
    // SubagentsBar, SubagentsPanel, SubagentDetail.
    let agent = AgentSubagent(id: "sub", title: "Explore", type: nil, prompt: "", background: true, depth: 1, startedAt: Date())
    #expect(await tracked({ _ = model.subagents[chat.id] }) {
        await model.receive(.init(session: source, payload: .subagents([agent])))
    })
    #expect(await tracked({ _ = model.stalledSubagents[chat.id] }) { model.stalledSubagents[chat.id] = ["sub"] })
    // Sidebar row and chat: the background wait notice of an idle chat.
    await model.receive(.init(session: source, payload: .completed(completion("turn"))))
    #expect(await tracked({ _ = model.backgroundWaitNotice(chat.id) }) {
        await model.receive(.init(session: source, payload: .background(tasks: 1)))
    })
    #expect(model.backgroundWaitNotice(chat.id) != nil)
    // An unchanged value notifies nobody.
    #expect(await tracked({ _ = model.backgroundWaitNotice(chat.id) }) {
        await model.receive(.init(session: source, payload: .background(tasks: 1)))
    } == false)
}

final class FiredFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func set() { lock.withLock { fired = true } }
    var value: Bool { lock.withLock { fired } }
}

@Test func nativeSessionMapAnswersLikeTheChatFilter() {
    let foreign = AgentConnectionID(agent: AgentID(rawValue: "uninstalled"), id: UUID())
    let project = UUID()
    let shared = AgentSessionReference(connection: .originalCodex, nativeID: "shared")
    var first = Chat(id: "first-shared", projectID: project, title: "D1", model: ""); first.nativeSession = shared
    var second = Chat(id: "second-shared", projectID: project, title: "D2", model: ""); second.nativeSession = shared
    var detached = Chat(id: "detached", projectID: project, title: "N", model: ""); detached.nativeSession = nil
    let chats = [Chat(id: "a", projectID: project, title: "A", model: ""),
                 Chat(session: AgentSessionReference(connection: .appClaude, nativeID: "claude-1"), projectID: project, title: "B", model: ""),
                 Chat(session: AgentSessionReference(connection: foreign, nativeID: "a"), projectID: project, title: "C", model: ""),
                 first, second, detached]
    var state = SavedState(); state.chats = chats
    let map = NativeSessionMap(chats: chats)
    let queries: [(String, AgentConnectionID)] = [("a", .originalCodex), ("a", foreign), ("a", .appClaude), ("claude-1", .appClaude),
                                                  ("claude-1", .originalCodex), ("shared", .originalCodex), ("detached", .originalCodex),
                                                  ("missing", .originalCodex)]
    for (nativeID, connection) in queries {
        #expect(map.appID(for: nativeID, connection: connection) == ConversationIdentity.appID(for: nativeID, in: state, connection: connection),
                "\(nativeID) on \(connection)")
    }
    #expect(map.appID(for: "a") == "a")
    #expect(map.appID(for: "a", connection: foreign) == chats[2].id)
    #expect(map.appID(for: "shared") == nil)
    #expect(NativeSessionMap(chats: []).appID(for: "a") == nil)
}

@Test @MainActor func eventsResolveChatsThroughTheMapAfterChatsAreAddedAndRemoved() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = publicationModel(root, store: AppStore(file: root.appendingPathComponent("state.sqlite")))
    let a = Chat(id: "a", projectID: UUID(), title: "A", model: "fixture")
    let b = Chat(id: "b", projectID: a.projectID, title: "B", model: "fixture")
    let sessionA = try #require(a.nativeSession), sessionB = try #require(b.nativeSession)
    model.state.chats = [a]
    await model.receive(.init(session: sessionA, payload: .started(turn: "t")))
    await model.receive(.init(session: sessionB, payload: .started(turn: "t")))
    #expect(model.isBusy(threadID: "a") && !model.isBusy(threadID: "b"))
    model.state.chats.append(b)
    await model.receive(.init(session: sessionB, payload: .started(turn: "t")))
    #expect(model.isBusy(threadID: "b"))
    await model.receive(.init(session: sessionA, payload: .status(turn: "t", text: "one")))
    #expect(model.runActivity(threadID: "a").status == "one")
    model.state.chats.removeAll { $0.id == "a" }
    await model.receive(.init(session: sessionA, payload: .status(turn: "t", text: "two")))
    #expect(model.runActivity(threadID: "a").status == "one")
    // A native session two chats claim resolves to no chat, like the filter did.
    var twin = Chat(id: "twin", projectID: a.projectID, title: "Twin", model: "fixture"); twin.nativeSession = sessionB
    model.state.chats.append(twin)
    await model.receive(.init(session: sessionB, payload: .status(turn: "t", text: "ambiguous")))
    #expect(model.runActivity(threadID: "b").status == nil)
    model.state.chats.removeAll { $0.id == "twin" }
    await model.receive(.init(session: sessionB, payload: .status(turn: "t", text: "clear")))
    #expect(model.runActivity(threadID: "b").status == "clear")
    // Re-keying a chat's native session is a state change too.
    model.state.chats[0].nativeSession = AgentSessionReference(connection: .originalCodex, nativeID: "renamed")
    await model.receive(.init(session: sessionB, payload: .status(turn: "t", text: "stale")))
    #expect(model.runActivity(threadID: "b").status == "clear")
    await model.receive(.init(session: .init(connection: .originalCodex, nativeID: "renamed"), payload: .status(turn: "t", text: "fresh")))
    #expect(model.runActivity(threadID: "b").status == "fresh")
}

@Test @MainActor func remoteTimestampFormatterKeepsTheDefaultISO8601Format() {
    for seconds in [0.0, 1_700_000_000.5, Date().timeIntervalSince1970] {
        let date = Date(timeIntervalSince1970: seconds)
        #expect(WorkspaceModel.remoteTimestampFormatter.string(from: date) == ISO8601DateFormatter().string(from: date))
    }
}

@Test @MainActor func decomposedStoresDoNotFireModelObjectWillChangeAndRemainObserved() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = publicationModel(root, store: AppStore(file: root.appendingPathComponent("state.sqlite")))
    var modelPublishes = 0, combined = 0
    let observers = [model.objectWillChange.sink { modelPublishes += 1 }, model.changes.sink { combined += 1 }]
    defer { observers.forEach { $0.cancel() } }

    func tracked(_ read: @escaping @MainActor () -> Void, after change: () -> Void) -> Bool {
        let fired = FiredFlag()
        withObservationTracking { read() } onChange: { fired.set() }
        change()
        return fired.value
    }

    // HandoffPlanCountdownStore: 1 s ticks never publish WorkspaceModel.objectWillChange.
    let now = Date()
    let countdown = HandoffPlanAutoAdvanceCountdown(
        planID: "plan-1", currentStepID: "step-1", nextStepID: "step-2",
        nextStepPosition: 2, totalSteps: 3, nextStepTitle: "Step 2",
        targetProjectName: "P", proposalID: "prop-1", sourceChatID: "c1",
        creatorChatID: "c0", summary: nil, nextStepNotes: nil,
        config: .init(
            planID: "plan-1", currentStepID: "step-1", nextStepID: "step-2",
            proposalID: "prop-1", targetProjectID: UUID(), agent: .originalCodex,
            roleID: nil, effectiveRoleID: "default", model: nil, effort: nil, openChat: true
        ),
        startedAt: now, fireAt: now.addingTimeInterval(5), remainingSeconds: 5
    )
    #expect(tracked({ _ = model.handoffPlanCountdowns["plan-1"] }) {
        model.handoffPlanCountdowns["plan-1"] = countdown
    })
    #expect(modelPublishes == 0 && combined == 1)
    // Identical write is a no-op.
    #expect(tracked({ _ = model.handoffPlanCountdowns["plan-1"] }) {
        model.handoffPlanCountdowns["plan-1"] = countdown
    } == false)
    #expect(combined == 1)

    // ProposalsStore: handoff proposals / launching IDs / plans do not publish WorkspaceModel.
    let proposal = HandoffProposal(
        id: "hp-1", sourceChatID: "c1", targetProjectID: UUID(),
        targetProjectName: "P", title: "Next", prompt: "Do it",
        useWorktree: false, createdAt: Date()
    )
    #expect(tracked({ _ = model.handoffProposals }) {
        model.handoffProposals = [proposal]
    })
    #expect(tracked({ _ = model.launchingHandoffProposalIDs }) {
        model.launchingHandoffProposalIDs.insert("hp-1")
    })
    #expect(modelPublishes == 0 && combined == 3)

    // WorkspaceAttentionStore: attention ledger, notices, unreadResponseItems, showingAttention.
    #expect(tracked({ _ = model.notices }) {
        model.notices = [AppNotice(threadID: "c1", title: "Done", detail: "P · Chat")]
    })
    #expect(tracked({ _ = model.unreadResponseItems["c1"] }) {
        model.unreadResponseItems["c1"] = "item-1"
    })
    #expect(tracked({ _ = model.showingAttention }) {
        model.showingAttention = true
    })
    #expect(modelPublishes == 0 && combined == 6)

    // JobsStore: jobLedger, schedulerReady, selectedScheduledJobID, showingJobs.
    var ledger = JobLedger()
    ledger.version = 2
    #expect(tracked({ _ = model.jobLedger }) {
        model.jobLedger = ledger
    })
    #expect(tracked({ _ = model.schedulerReady }) {
        model.schedulerReady = true
    })
    #expect(tracked({ _ = model.showingJobs }) {
        model.showingJobs = true
    })
    #expect(modelPublishes == 0 && combined == 9)
}

@Test @MainActor func codingWorkerStepsPublishOnlyTheActivityStore() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = publicationModel(root, store: AppStore(file: root.appendingPathComponent("state.sqlite")))
    var chat = Chat(id: "coder", projectID: UUID(), title: "Chat", model: "fixture")
    chat.archived = true
    chat.codingWorker = CodingWorkerState(id: "worker", goal: "Goal", model: "fixture", effort: "low", maxTurns: 5, timeoutSeconds: 60)
    model.state.chats = [chat]
    model.codingWorkers["coder"] = CodingWorkerRun(id: "worker", projectID: chat.projectID)
    var publications = 0
    let observer = model.objectWillChange.sink { publications += 1 }
    defer { observer.cancel() }
    model.updateCodingWorkerProgress(chatID: "coder", workerID: "worker", progress: .init(turn: 2, activity: "Reading"))
    model.updateCodingWorkerProgress(chatID: "coder", workerID: "older", progress: .init(turn: 9, activity: "Stale"))
    #expect(model.activity.codingWorkerProgress["coder"] == .init(turn: 2, activity: "Reading"))
    #expect(publications == 0)
    model.finishCodingWorker(chatID: "coder", workerID: "worker", result: .init(
        workerID: "worker", status: .completed, model: "fixture", effort: "low", turnsUsed: 3, maxTurns: 5, elapsedSeconds: 1, summary: "Done"))
    #expect(model.activity.codingWorkerProgress.isEmpty)
    #expect(model.state.chats[0].codingWorker?.currentTurn == 3)
}

@Test @MainActor func chatHistoryStateIgnoresUnrelatedModelPublishesAndTracksSelection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = publicationModel(root, store: AppStore(file: root.appendingPathComponent("state.sqlite")))
    let project = Project(path: "/tmp/proj")
    let chat = Chat(id: "c1", projectID: project.id, title: "Chat", model: "")
    model.state.projects = [project]
    model.state.chats = [chat]
    model.projectID = project.id
    model.chatID = chat.id

    func tracked(_ read: @escaping @MainActor () -> Void, after change: () -> Void) -> Bool {
        let fired = FiredFlag()
        withObservationTracking { read() } onChange: { fired.set() }
        change()
        return fired.value
    }

    // Unrelated @Published mutations do not invalidate ChatHistoryState.
    #expect(tracked({
        _ = model.historyState.chatID
        _ = model.historyState.loadingChat
        _ = model.historyState.busy
        _ = model.historyState.unreadCompletionID
    }) {
        model.error = "Transient error"
        model.warning = "Heads up"
        model.draftEffort = "high"
    } == false)

    // Relevant mutations update ChatHistoryState immediately.
    #expect(tracked({ _ = model.historyState.loadingChat }) {
        model.loadingChat = true
    })
    #expect(model.historyState.loadingChat == true)

    #expect(tracked({ _ = model.historyState.unreadCompletionID }) {
        model.state.chats[0].unreadCompletionID = "turn:c1:1"
    })
    #expect(model.historyState.unreadCompletionID == "turn:c1:1")
}

@Test @MainActor func attentionChatsAndNeedsYouCountMemoizeAndInvalidateAccurately() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = publicationModel(root, store: AppStore(file: root.appendingPathComponent("state.sqlite")))
    let project = Project(path: "/tmp/proj")
    var unread = Chat(id: "u1", projectID: project.id, title: "Unread", model: "")
    unread.unreadCompletionID = "turn:u1:1"
    unread.turnCheck = TurnCheck(checkedUpdatedAt: unread.updated, waits: true, summary: "Which option?")
    let calm = Chat(id: "c2", projectID: project.id, title: "Calm", model: "")
    model.state.projects = [project]
    model.state.chats = [unread, calm]

    #expect(model.attentionChats.map(\.chat.id) == ["u1"])
    let firstKey = try #require(model.attentionChatsCache?.key)
    #expect(model.needsYouCount == 1)
    // Repeated reads reuse the memoized cache key.
    #expect(model.attentionChatsCache?.key == firstKey)

    // Adding a handoff proposal invalidates the memo via ProposalsStore.attentionInputsRevision and updates needsYouCount.
    let fired = FiredFlag()
    withObservationTracking { _ = model.needsYouCount } onChange: { fired.set() }
    model.handoffProposals = [
        HandoffProposal(id: "hp-1", sourceChatID: "c2", targetProjectID: project.id,
                        targetProjectName: project.name, title: "Step", prompt: "Go",
                        useWorktree: false, createdAt: Date())
    ]
    #expect(fired.value)
    #expect(model.attentionChats.map(\.chat.id) == ["c2", "u1"])
    #expect(model.needsYouCount == 2)
    #expect(model.attentionChatsCache?.key != firstKey)
}
