import Foundation
import Testing
@testable import AppCore
@testable import AppUI

private func state(_ set: (inout ChatState.Facts) -> Void) -> ChatState {
    var facts = ChatState.Facts(); set(&facts)
    return ChatState.of(facts)
}

@Test func chatStateCoversEveryRuleOfTheSectionTable() {
    #expect(state { _ in } == .done)
    // Each fact alone.
    #expect(state { $0.approval = true } == .waiting(.approval))
    #expect(state { $0.question = true } == .waiting(.question))
    #expect(state { $0.browser = true } == .waiting(.browser))
    #expect(state { $0.failed = true } == .waiting(.failed))
    #expect(state { $0.asks = true } == .waiting(.reply))
    #expect(state { $0.important = true } == .waiting(.important))
    #expect(state { $0.pullRequest = true } == .waiting(.pullRequest))
    #expect(state { $0.running = true } == .inProgress(.running))
    #expect(state { $0.limit = true } == .inProgress(.limit))
    #expect(state { $0.restart = true } == .inProgress(.restart))
    #expect(state { $0.queued = true } == .inProgress(.queued))
    #expect(state { $0.background = true } == .inProgress(.background))
}

@Test func chatStateOrdersWhatTheUserMustDo() {
    #expect(state { $0.approval = true; $0.question = true; $0.running = true; $0.failed = true } == .waiting(.approval))
    #expect(state { $0.question = true; $0.running = true } == .waiting(.question))
    #expect(state { $0.browser = true; $0.running = true } == .waiting(.browser))
    // A running chat with an old result waits for nobody yet.
    #expect(state { $0.running = true; $0.failed = true; $0.asks = true; $0.important = true } == .inProgress(.running))
    // It continues by itself after the limit resets; without that, a failure waits even with a paused queue.
    #expect(state { $0.limit = true; $0.failed = true } == .inProgress(.limit))
    #expect(state { $0.failed = true; $0.queued = true } == .waiting(.failed))
    #expect(state { $0.queued = true; $0.asks = true } == .inProgress(.queued))
    // A dev server that keeps running does not hide the question.
    #expect(state { $0.asks = true; $0.background = true } == .waiting(.reply))
    #expect(state { $0.asks = true; $0.important = true } == .waiting(.reply))
    #expect(ChatState.Waiting.approval < .question && ChatState.Waiting.failed < .reply)
}

@Test func chatDirectoryKeepsItsStateNames() {
    #expect(ChatDirectory.state(.waiting(.approval), unread: false) == "needs-approval")
    #expect(ChatDirectory.state(.waiting(.reply), unread: true) == "needs-answer")
    #expect(ChatDirectory.state(.waiting(.failed), unread: false) == "failed")
    #expect(ChatDirectory.state(.inProgress(.running), unread: true) == "working")
    #expect(ChatDirectory.state(.done, unread: true) == "unread" && ChatDirectory.state(.done, unread: false) == "idle")
}

@Test func chatsSavedBeforeTurnChecksStillLoad() throws {
    var chat = Chat(id: "old", projectID: UUID(), title: "Old", model: "")
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(chat)) as? [String: Any])
    #expect(json["turnCheck"] == nil)
    // The "Unfinished" mark of older builds is ignored: the chat is checked again.
    json["autoArchiveHold"] = ["checkedUpdatedAt": json["updated"], "reason": "Which option?"]
    #expect(try JSONDecoder().decode(Chat.self, from: JSONSerialization.data(withJSONObject: json)).currentTurnCheck == nil)
    // A stored check survives a save and lasts until a later turn.
    chat.turnCheck = TurnCheck(checkedUpdatedAt: chat.updated, waits: false, summary: "Fixed.")
    var loaded = try JSONDecoder().decode(Chat.self, from: JSONEncoder().encode(chat))
    #expect(loaded.currentTurnCheck == chat.turnCheck)
    loaded.updated = loaded.updated.addingTimeInterval(1)
    #expect(loaded.currentTurnCheck == nil)

    // A check saved before questions existed still reads; one that waits is made again.
    let old = Data(#"{"checkedUpdatedAt":1000,"waits":true,"summary":"Which option?"}"#.utf8)
    let check = try JSONDecoder().decode(TurnCheck.self, from: old)
    #expect(check.summary == "Which option?" && check.question == nil && check.reply == nil && check.isOutdated)
    var asking = TurnCheck(checkedUpdatedAt: chat.updated, waits: true, summary: "S", question: .init(text: "Q?", context: "C", options: ["A"]))
    asking.reply = "A"
    #expect(try JSONDecoder().decode(TurnCheck.self, from: JSONEncoder().encode(asking)) == asking && !asking.isOutdated)
    // Newer rules check a waiting chat again, but never offer an answered question a second time.
    asking.version = TurnTriage.version - 1
    #expect(!asking.isOutdated)
    asking.reply = nil
    #expect(asking.isOutdated)
}

@Test func turnTriageWithoutAModelTakesTheQuestionOrTheStartOfTheWholeAnswer() throws {
    let long = "Fixed the crash. Tests pass.\n\n" + String(repeating: "Detail line.\n", count: 400)
    let turn = AgentHistoryTurn(id: "t", items: [TranscriptItem(id: "u", kind: "user", text: "Fix it"), TranscriptItem(id: "a", kind: "assistant", text: long)],
                                startedAt: nil, completedAt: nil, duration: nil, isComplete: true)
    let excerpt = TurnTriage.excerpt(title: "Fix", turns: [turn])
    let last = try #require(excerpt.messages.last?.text)
    // The model gets the start and the tail of a long answer within the limit.
    #expect(last.count == TurnTriage.maximumMessageChars && last.hasPrefix("Fixed the crash.") && last.hasSuffix("Detail line."))
    #expect(TurnTriage.heuristic(excerpt, answer: long) == .init(decision: .done, summary: "Fixed the crash. Tests pass."))
    let asking = TurnTriage.Excerpt(title: "Plan", messages: [.init(role: "assistant", text: "Two options.\n\nWhich one do you want?")])
    #expect(TurnTriage.heuristic(asking) == .init(decision: .waiting, summary: "Which one do you want?"))
}

@Test func turnRecapTakesTheQuestionOrTheFirstSentences() {
    #expect(TurnRecap.make("") == nil && TurnRecap.make("```\nlet x = 1\n```") == nil)
    #expect(TurnRecap.make("**Готово.** Сборка прошла, тесты зелёные. Дальше этап 2.\n\n- деталь") == "Готово. Сборка прошла, тесты зелёные.")
    // Version numbers and lower-case continuations do not end a sentence.
    #expect(TurnRecap.make("Pinned CLI is 2.1.292 now. Next step is the badge, e.g. for Claude chats. Then commit.")
            == "Pinned CLI is 2.1.292 now. Next step is the badge, e.g. for Claude chats.")
    // An answer that asks something is summed up by its question; code and tables are skipped.
    let asking = "Plan is ready in `docs/plan.md`.\n\n| a | b |\n|---|---|\n```swift\nlet q = \"?\"\n```\n1. Option one\n2. Option two\n\nWhich option do you want?"
    #expect(TurnRecap.make(asking) == "Which option do you want?")
    #expect(TurnRecap.make("See [the plan](docs/plan.md) for details.") == "See the plan for details.")
    let long = String(repeating: "word ", count: 80)
    let recap = TurnRecap.make(long)
    #expect(recap?.count == TurnRecap.limit && recap?.hasSuffix("…") == true)
}

@Test @MainActor func finishedTurnsLeaveARecapAndJoinTheNeedsYouList() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    let first = Chat(session: .init(connection: .appClaude, nativeID: "one"), projectID: project.id, title: "One", model: "claude")
    let second = Chat(session: .init(connection: .appClaude, nativeID: "two"), projectID: project.id, title: "Two", model: "claude")
    model.state.projects = [project]; model.state.chats = [first, second]; model.projectID = project.id
    #expect(model.attentionChats.isEmpty)
    func finish(_ chat: Chat, turn: String, answer: String?, failed: Bool) async {
        await model.receive(.init(session: chat.nativeSession, payload: .started(turn: turn)))
        if let answer {
            var item = TranscriptItem(id: "assistant:" + turn, kind: "assistant", text: answer); item.turnID = turn
            await model.receive(.init(session: chat.nativeSession, payload: .item(item)))
        }
        await model.receive(.init(session: chat.nativeSession, payload: .completed(.init(id: turn, status: failed ? .failed : .completed, hasError: failed,
            error: failed ? "Claude connection closed. Not retried." : nil,
            history: AgentHistoryTurn(id: turn, items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
    }
    await finish(first, turn: "t1", answer: "Done. The badge works.\n\nDetails follow.", failed: false)
    await finish(second, turn: "t2", answer: "Partial answer", failed: true)
    let one = try #require(model.state.chats.first { $0.id == first.id })
    let two = try #require(model.state.chats.first { $0.id == second.id })
    #expect(one.recap == "Done. The badge works." && one.lastTurnFailed == nil)
    #expect(two.recap == "Claude connection closed. Not retried." && two.lastTurnFailed == true)
    // Only the failed result waits; a finished one that asks nothing is done although nobody read it.
    #expect(model.attentionChats.map(\.chat.id) == [second.id])
    #expect(model.attentionChats.map(\.waiting) == [.failed])
    #expect(model.attentionDetail(one) == "Done. The badge works.")
    // Each completed chat has a notice too, but it is neither listed nor counted.
    #expect(model.notices.count == 2)
    #expect(model.attentionNotices.isEmpty)
    #expect(model.needsYouCount == 1)
    model.notices.append(AppNotice(threadID: "other", title: "Standalone", detail: ""))
    #expect(model.attentionNotices.map(\.threadID) == ["other"])
    #expect(model.needsYouCount == 2)
    // Replayed completion must not add another notification or badge entry.
    await finish(first, turn: "t1", answer: "Done.", failed: false)
    #expect(model.notices.count == 3)
    #expect(model.needsYouCount == 2)
    // A failed ordinary chat waits even after it was read.
    if let index = model.state.chats.firstIndex(where: { $0.id == second.id }) { model.state.chats[index].unreadCompletionID = nil }
    #expect(model.attentionChats.map(\.chat.id) == [second.id])
    // A successful next turn clears the failure.
    await finish(second, turn: "t3", answer: "Fixed now.", failed: false)
    #expect(model.state.chats.first { $0.id == second.id }?.lastTurnFailed == nil)
    #expect(model.attentionChats.isEmpty)
}

@Test @MainActor func archivedAndClearedNotificationsDoNotReturnAfterRestart() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("store.sqlite"))
    let visible = Project(path: root.appendingPathComponent("visible").path)
    var hidden = Project(path: root.appendingPathComponent("hidden").path)
    hidden.hidden = true

    var activeUnread = Chat(session: .init(connection: .appClaude, nativeID: "active-unread"), projectID: visible.id, title: "Active", model: "claude")
    activeUnread.unreadCompletionID = "turn:\(activeUnread.id):1"
    activeUnread.turnCheck = TurnCheck(checkedUpdatedAt: activeUnread.updated, waits: true, summary: "Which option?")

    var archivedUnread = Chat(id: "archived-unread", projectID: visible.id, title: "Archived", model: "claude")
    archivedUnread.archived = true
    archivedUnread.unreadCompletionID = "turn:archived-unread:1"

    var hiddenUnread = Chat(id: "hidden-unread", projectID: hidden.id, title: "Hidden", model: "claude")
    hiddenUnread.unreadCompletionID = "turn:hidden-unread:1"

    var armedUnread = Chat(id: "armed-unread", projectID: visible.id, title: "Armed", model: "claude")
    armedUnread.unreadCompletionID = "turn:armed-unread:1"
    armedUnread.limitResume = LimitResume(resetsAt: Date().addingTimeInterval(600), continueAt: Date().addingTimeInterval(660))

    var toArchive = Chat(id: "to-archive", projectID: visible.id, title: "Scheduled", model: "claude")
    toArchive.scheduledRecord = UUID()
    toArchive.unreadCompletionID = "turn:to-archive:1"
    toArchive.turnCheck = TurnCheck(checkedUpdatedAt: toArchive.updated, waits: true, summary: "Which option?")

    let activeRead = Chat(id: "active-read", projectID: visible.id, title: "Read", model: "claude")

    var initial = SavedState()
    initial.projects = [visible, hidden]
    initial.chats = [activeUnread, archivedUnread, hiddenUnread, armedUnread, toArchive, activeRead]
    try await store.save(initial)

    let model = WorkspaceModel(store: store, summaryResources: nil)
    model.state = try await store.load()
    model.restoreUnreadNoticesOnLaunch()

    // Stale unread flags on already-archived chats are cleared on launch; archived/hidden/armed chats never appear in Notifications.
    #expect(model.state.chats.first { $0.id == archivedUnread.id }?.hasUnreadResponse == false)
    #expect(model.attentionChats.map(\.chat.id).sorted() == [activeUnread.id, toArchive.id].sorted())
    #expect(model.attentionNotices.isEmpty)
    #expect(model.needsYouCount == 2)

    // Archiving an unread chat clears its unread state and notices so it never leaks into Notifications or returns on restart.
    await model.archiveChats([toArchive.id])
    #expect(model.state.chats.first { $0.id == toArchive.id }?.isArchived == true)
    #expect(model.state.chats.first { $0.id == toArchive.id }?.hasUnreadResponse == false)
    #expect(model.notices.allSatisfy { $0.threadID != toArchive.id })
    #expect(model.attentionNotices.isEmpty)
    #expect(model.needsYouCount == 1)

    // A running chat's old completion notice does not leak into Notifications.
    await model.receive(.init(session: activeUnread.nativeSession, payload: .started(turn: "t2")))
    #expect(model.isBusy(threadID: activeUnread.id))
    #expect(model.attentionNotices.isEmpty)
    await model.receive(.init(session: activeUnread.nativeSession, payload: .completed(.init(id: "t2", status: .completed, hasError: false, error: nil,
        history: AgentHistoryTurn(id: "t2", items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
    #expect(!model.isBusy(threadID: activeUnread.id))
    #expect(model.attentionNotices.isEmpty)
    // The new turn made the old check stale; its own check says the chat waits again.
    #expect(model.attentionChats.isEmpty)
    let index = try #require(model.state.chats.firstIndex { $0.id == activeUnread.id })
    model.state.chats[index].turnCheck = TurnCheck(checkedUpdatedAt: model.state.chats[index].updated, waits: true, summary: "And now?")

    // Clearing Notifications removes only visible attentionNotices and keeps waiting chats intact.
    model.notices.append(AppNotice(threadID: "standalone", title: "Standalone", detail: ""))
    model.notices.append(AppNotice(threadID: activeRead.id, title: "Action", detail: "", actionID: "stale-action"))
    #expect(model.attentionNotices.count == 2)
    model.clearAttentionNotices()
    #expect(model.attentionNotices.isEmpty)
    #expect(model.attentionChats.map(\.chat.id) == [activeUnread.id])
    #expect(Set(model.notices.map(\.threadID)) == [activeUnread.id])

    // Simulate a full app restart from SQLite.
    await model.flushPersist()
    let restarted = WorkspaceModel(store: store, summaryResources: nil)
    restarted.state = try await store.load()
    restarted.restoreUnreadNoticesOnLaunch()
    #expect(restarted.state.chats.first { $0.id == archivedUnread.id }?.hasUnreadResponse == false)
    #expect(restarted.state.chats.first { $0.id == toArchive.id }?.hasUnreadResponse == false)
    #expect(restarted.attentionNotices.isEmpty)
    #expect(restarted.attentionChats.map(\.chat.id) == [activeUnread.id])
    #expect(restarted.needsYouCount == 1)
}

@Test @MainActor func scheduledChatAttentionClearsAfterCleanFollowUpAndRead() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("store.sqlite"))
    let jobStore = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = WorkspaceModel(store: store, summaryResources: nil, jobStore: jobStore)
    let project = Project(path: root.path)
    var job = ManagedJob(); job.name = "Job Search"; job.prompt = "Run"; job.projectID = project.id
    #expect(await model.saveJob(job))
    var chat = Chat(session: .init(connection: .appClaude, nativeID: "job-chat"), projectID: project.id, title: job.name, model: "claude")
    chat.scheduledJobID = job.id
    model.state.projects = [project]; model.state.chats = [chat]; model.projectID = project.id

    func finishTurn(_ turn: String, answer: String, failed: Bool = false) async {
        await model.receive(.init(session: chat.nativeSession, payload: .started(turn: turn)))
        var item = TranscriptItem(id: "assistant:" + turn, kind: "assistant", text: answer); item.turnID = turn
        await model.receive(.init(session: chat.nativeSession, payload: .item(item)))
        await model.receive(.init(session: chat.nativeSession, payload: .completed(.init(
            id: turn, status: failed ? .failed : .completed, hasError: failed,
            error: failed ? "Turn failed" : nil,
            history: AgentHistoryTurn(id: turn, items: [item], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
    }

    // Turn 1 (scheduled run) emits a blocker. Reading Turn 1 without joining must keep it open.
    await finishTurn("t1", answer: "BLOCKER: V-1539 check bot challenge")
    var run = JobRun(jobID: job.id, engine: .claude, name: job.name, started: Date().addingTimeInterval(-60))
    run.finished = Date().addingTimeInterval(-30)
    run.threadID = chat.id
    await model.recordAttention(run, status: .completed, output: "BLOCKER: V-1539 check bot challenge")
    #expect(model.overviewAttention.count == 1)
    #expect(model.chatState(model.chat(chat.id)!, model.chatStateContext()) == .waiting(.important))
    model.markOverviewChatRead(chat.id)
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.overviewAttention.count == 1)
    #expect(model.chatState(model.chat(chat.id)!, model.chatStateContext()) == .waiting(.important))

    // User joins and runs follow-up Turn 2, which still reports a blocker -> stays highlighted even after reading.
    model.noteUserJoined(chat.id)
    await finishTurn("t2", answer: "Still blocked.\n\nBLOCKER: Allow taking open Chrome tab")
    model.markOverviewChatRead(chat.id)
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.overviewAttention.count == 1)
    #expect(model.chatState(model.chat(chat.id)!, model.chatStateContext()) == .waiting(.important))

    // Follow-up Turn 3 completes cleanly with no blocker: stays flagged while unread, clears once user reads it.
    await finishTurn("t3", answer: "Submitted and closed the action card. Nothing else needed.")
    #expect(model.chat(chat.id)?.hasUnreadResponse == true)
    #expect(model.overviewAttention.count == 1)
    model.markOverviewChatRead(chat.id)
    for _ in 0..<40 where !model.overviewAttention.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
    #expect(model.overviewAttention.isEmpty)
    #expect(model.attention.resolved.first?.resolvedAutomatically == true)
    #expect(model.chatState(model.chat(chat.id)!, model.chatStateContext()) == .done)
    #expect(model.needsYouCount == 0)
}

@Test @MainActor func reviewedChatAttentionStaysOpenWhenPendingQuestionExistsAndClearsAfterRestartOrManualResolve() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("store.sqlite"))
    let jobStore = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = WorkspaceModel(store: store, summaryResources: nil, jobStore: jobStore)
    let project = Project(path: root.path)
    var job = ManagedJob(); job.name = "Job Search"; job.prompt = "Run"; job.projectID = project.id
    #expect(await model.saveJob(job))
    var chat = Chat(session: .init(connection: .appClaude, nativeID: "job-chat-2"), projectID: project.id, title: job.name, model: "claude")
    chat.scheduledJobID = job.id
    chat.userJoined = true
    model.state.projects = [project]; model.state.chats = [chat]; model.projectID = project.id
    try await store.save(model.state)

    var run = JobRun(jobID: job.id, engine: .claude, name: job.name, started: Date().addingTimeInterval(-120))
    run.finished = Date().addingTimeInterval(-60)
    run.threadID = chat.id
    await model.recordAttention(run, status: .completed, output: "BLOCKER: Resolve item A")
    #expect(model.overviewAttention.count == 1)

    // Clean follow-up turn, but a pending question is still open -> reading must NOT clear the attention item.
    await model.receive(.init(session: chat.nativeSession, payload: .started(turn: "t2")))
    var cleanItem = TranscriptItem(id: "assistant:t2", kind: "assistant", text: "Done with item A."); cleanItem.turnID = "t2"
    await model.receive(.init(session: chat.nativeSession, payload: .item(cleanItem)))
    await model.receive(.init(session: chat.nativeSession, payload: .completed(.init(
        id: "t2", status: .completed, hasError: false, error: nil,
        history: AgentHistoryTurn(id: "t2", items: [cleanItem], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
    model.pending = [PendingAction(interaction: .init(id: UUID(), session: chat.nativeSession!, turn: "t2", kind: .questions([]), reason: "Confirm", details: ""), threadID: chat.id)]
    model.markOverviewChatRead(chat.id)
    try await Task.sleep(for: .milliseconds(50))
    #expect(model.overviewAttention.count == 1)

    // Simulate restart (no in-memory clearance) with no pending question and clean stored transcript -> reading clears it.
    model.pending = []
    model.attentionState.followUpAttentionClearance.removeAll()
    if let index = model.state.chats.firstIndex(where: { $0.id == chat.id }) {
        model.state.chats[index].unreadCompletionID = "turn:\(chat.id):t2"
        model.state.chats[index].updated = Date()
    }
    model.markOverviewChatRead(chat.id)
    for _ in 0..<40 where !model.overviewAttention.isEmpty { try await Task.sleep(for: .milliseconds(25)) }
    #expect(model.overviewAttention.isEmpty)

    // Manual sidebar resolution clears .waiting(.important) with resolvedAutomatically == false.
    var run2 = JobRun(jobID: job.id, engine: .claude, name: job.name, started: Date())
    run2.finished = Date()
    run2.threadID = chat.id
    await model.recordAttention(run2, status: .completed, output: "BLOCKER: Manual item")
    #expect(model.chatState(model.chat(chat.id)!, model.chatStateContext()) == .waiting(.important))
    #expect(await model.resolveChatAttention(chat.id))
    #expect(model.overviewAttention.isEmpty)
    #expect(model.attention.resolved.first?.resolvedAutomatically == false)
    #expect(model.chatState(model.chat(chat.id)!, model.chatStateContext()) == .done)
}
