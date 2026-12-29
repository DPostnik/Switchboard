@_spi(NativeProtocol) import CodexAdapter
import AgentContract
import Foundation
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI

@Test(.tags(.critical)) @MainActor func queueWaitsForCompletionAndPriorityWaitsForInterruption() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let executable = folder.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys, json
    import os, pathlib
    calls = pathlib.Path(os.environ['CODEX_HOME']) / 'calls.jsonl'
    def record(m):
        with calls.open('a') as log: log.write(json.dumps(m) + '\n')
    def recorded():
        return [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
    turns = 0
    for line in sys.stdin:
        m = json.loads(line)
        if 'id' not in m: continue
        method = m['method']
        result = {'userAgent': 'codex/0.160.0 fixture'}
        if method == 'turn/start':
            turns += 1
            result = {'turn': {'id': 'v' + str(turns)}}
        if method == 'test/requests': result = recorded()
        else: record(m)
        print(json.dumps({'id': m['id'], 'result': result}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    model.state.defaultRoute = .direct
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id; model.chatID = "t"
    model.state.chats = [Chat(id: "t", projectID: project.id, title: "Fixture", model: "")]
    model.connected = true; model.authenticated = true
    model.draft = "First"
    await model.send()
    model.draft = "Second"
    await model.send()
    model.draft = "Third"
    await model.send()
    #expect(model.items.map(\.text) == ["First"])
    #expect(model.visibleQueue.map(\.text) == ["Second", "Third"])
    var requests = try await connection.request("test/requests").array
    #expect(requests.filter { $0["method"].string == "turn/start" }.count == 1)
    #expect(!requests.contains { $0["method"].string == "turn/steer" })

    await model.sendQueuedMessageNow(try #require(model.visibleQueue.last?.id))
    requests = try await connection.request("test/requests").array
    #expect(requests.filter { $0["method"].string == "turn/interrupt" }.count == 1)
    #expect(requests.filter { $0["method"].string == "turn/start" }.count == 1)
    model.finishActiveTurn(threadID: "other", turnID: "v1", status: .completed, hasError: false)
    #expect(model.busy)
    model.finishActiveTurn(threadID: "t", turnID: "v1", status: .cancelled, hasError: false)
    for _ in 0..<100 {
        if model.busy && !model.sending { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.items.map(\.text) == ["First", "Third"])
    #expect(model.visibleQueue.map(\.text) == ["Second"])
    model.finishActiveTurn(threadID: "t", turnID: "v2", status: .completed, hasError: false)
    for _ in 0..<100 {
        if model.busy && !model.sending { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.items.map(\.text) == ["First", "Third", "Second"])
    #expect(model.visibleQueue.isEmpty)
    // Only the message that interrupted the turn tells the agent to finish the interrupted task; the transcript hides the note.
    requests = try await connection.request("test/requests").array
    let sent = try requests.filter { $0["method"].string == "turn/start" }.map(codexTurnUserText)
    try #require(sent.count == 3)
    #expect(sent[0] == "First" && sent[2] == "Second")
    #expect(sent[1].hasPrefix("Third\n\n[Switchboard: ") && InterruptedTurnNote.stripped(sent[1]) == "Third")
    #expect(TranscriptItem(id: "u", kind: "user", text: sent[1]).text == "Third")
    #expect(InterruptedTurnNote.stripped("Third [Switchboard: other]") == "Third [Switchboard: other]")
    model.draft = "Keep for later"
    await model.send()
    await model.interrupt()
    model.finishActiveTurn(threadID: "t", turnID: "v3", status: .cancelled, hasError: false)
    #expect(model.queuePaused)
    #expect(model.visibleQueue.map(\.text) == ["Keep for later"])
    try await store.save(model.state)
    let restored = try await store.load()
    #expect(restored.queuedMessages == model.state.queuedMessages)
    #expect(WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder).queuePaused)
    await model.sendQueuedMessageNow(try #require(model.visibleQueue.first?.id))
    for _ in 0..<100 {
        if model.busy && !model.sending { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    // After a plain Stop the next message carries no note.
    requests = try await connection.request("test/requests").array
    let resumed = try #require(requests.last { $0["method"].string == "turn/start" })
    #expect(try codexTurnUserText(resumed) == "Keep for later")
    model.draft = "Wait after failure"
    await model.send()
    model.finishActiveTurn(threadID: "t", turnID: "v4", status: .failed, hasError: true)
    #expect(model.queuePaused)
    #expect(model.visibleQueue.map(\.text) == ["Wait after failure"])
    await connection.stop()
}

private func parallelChatFixture() throws -> (URL, URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let executable = folder.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys, json, threading
    import os, pathlib
    calls = pathlib.Path(os.environ['CODEX_HOME']) / 'calls.jsonl'
    def record(m):
        with calls.open('a') as log: log.write(json.dumps(m) + '\n')
    def recorded():
        return [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
    counts = {}
    lock = threading.Lock()
    def emit(m, result):
        with lock:
            print(json.dumps({'id': m['id'], 'result': result}), flush=True)
    for line in sys.stdin:
        m = json.loads(line)
        if 'id' not in m: continue
        method = m['method']
        result = {'userAgent': 'codex/0.160.0 fixture'}
        if method == 'test/requests': result = recorded()
        else: record(m)
        if method == 'thread/start': result = {'thread': {'id': 'new-thread'}}
        if method in ['thread/archive', 'thread/unarchive']:
            thread = m['params']['threadId']
            if thread in ['missing-rollout', 'wrong-rollout']:
                target = thread if thread == 'missing-rollout' else 'another-thread'
                msg = ('no archived rollout found for thread id ' if method == 'thread/unarchive' and thread == 'missing-rollout'
                       else 'no rollout found for thread id ') + target
                print(json.dumps({'id': m['id'], 'error': {'code': -32600, 'message': msg}}), flush=True)
                continue
            if thread == 'failed-archive':
                with lock:
                    print(json.dumps({'id': m['id'], 'error': {'code': -32000, 'message': 'Archive rejected'}}), flush=True)
            else:
                threading.Timer(0.15, emit, args=(m, result)).start()
            continue
        if method == 'thread/delete':
            thread = m['params']['threadId']
            if thread == 'lost-delete': sys.exit(0)
            if thread in ['missing-rollout', 'wrong-rollout']:
                target = thread if thread == 'missing-rollout' else 'another-thread'
                print(json.dumps({'id': m['id'], 'error': {'code': -32600, 'message': 'no rollout found for thread id ' + target}}), flush=True)
                continue
            if m['params']['threadId'] == 'failed-delete':
                with lock:
                    print(json.dumps({'id': m['id'], 'error': {'code': -32000, 'message': 'Deletion rejected'}}), flush=True)
            else:
                threading.Timer(0.15, emit, args=(m, result)).start()
            continue
        if method == 'turn/start':
            thread = m['params']['threadId']
            counts[thread] = counts.get(thread, 0) + 1
            result = {'turn': {'id': thread + '-' + str(counts[thread])}}
            if m['params']['input'][0]['text'] == 'slow':
                threading.Timer(0.3, emit, args=(m, result)).start()
                continue
        emit(m, result)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    return (folder, executable)
}

@Test(.tags(.critical)) @MainActor func parallelChatsKeepStopsQueuesAndNewProjectsIndependent() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: AppStore(file: folder.appendingPathComponent("state.sqlite")),
                          summaryExecutable: executable, summaryHome: folder)
    let a = Project(path: folder.appendingPathComponent("a").path)
    let b = Project(path: folder.appendingPathComponent("b").path)
    model.state.projects = [a, b]
    model.state.chats = [Chat(id: "a", projectID: a.id, title: "A", model: ""), Chat(id: "b", projectID: b.id, title: "B", model: "")]
    model.state.defaultRoute = .direct
    model.connected = true; model.authenticated = true
    model.projectID = a.id; model.chatID = "a"; model.draft = "slow"
    let first = Task { await model.send() }
    for _ in 0..<100 {
        if model.sending { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(model.sending)
    model.selectProject(b.id)
    model.chatID = "b"; model.draft = "B first"
    #expect(model.canSend)
    await model.send()
    #expect(model.isBusy(threadID: "a"))
    #expect(model.isBusy(threadID: "b"))
    await first.value
    model.draft = "B queued"; await model.send()
    model.selectProject(a.id); model.chatID = "a"
    model.draft = "A queued"; await model.send()
    await model.interrupt()
    model.selectProject(b.id); model.chatID = "b"
    model.finishActiveTurn(threadID: "a", turnID: "a-1", status: .cancelled, hasError: false)
    #expect(model.busy)
    #expect(!model.queuePaused)
    model.finishActiveTurn(threadID: "b", turnID: "b-1", status: .completed, hasError: false)
    for _ in 0..<100 {
        if model.busy && !model.sending { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(model.visibleQueue.isEmpty)
    #expect(model.queuedMessages.map(\.text) == ["A queued"])
    #expect(model.isBusy(threadID: "b"))
    let requests = try await connection.request("test/requests").array
    #expect(requests.filter { $0["method"].string == "turn/interrupt" }.map { $0["params"]["threadId"].string } == ["a"])
    let starts = requests.filter { $0["method"].string == "turn/start" }
    // Independent workers may reach turn/start in either order; each chat keeps its own order.
    #expect(starts.compactMap { $0["params"]["threadId"].string }.sorted() == ["a", "b", "b"])
    #expect(try starts.filter { $0["params"]["threadId"].string == "b" }
        .map(codexTurnUserText) == ["B first", "B queued"])

    // Clicking the same project leaves its existing chat and preserves a new draft.
    model.selectProject(b.id)
    #expect(model.chatID == nil)
    #expect(!model.busy)
    #expect(model.anyBusy)
    model.draft = "New conversation"
    model.selectProject(b.id)
    #expect(model.draft == "New conversation")
    #expect(model.canSend)
    await model.send()
    #expect(model.chatID == model.state.chats.last?.id)
    #expect(model.chatID != "new-thread")
    #expect(model.state.chats.last?.nativeSession?.nativeID == "new-thread")
    #expect(model.state.chats.last?.projectID == b.id)
    #expect(model.queuedMessages.map(\.text) == ["A queued"])
    let after = try await connection.request("test/requests").array
    #expect(after.filter { $0["method"].string == "thread/start" }.count == 1)
    #expect(after.last { $0["method"].string == "turn/start" }?["params"]["threadId"].string == "new-thread")
    await connection.stop()
}

@Test(.tags(.critical)) @MainActor func stopBeforeStartAcknowledgmentStaysWithOriginalChat() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: AppStore(file: folder.appendingPathComponent("state.sqlite")),
                          summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.chats = ["a", "b"].map { Chat(id: $0, projectID: project.id, title: $0, model: "") }
    model.state.defaultRoute = .direct; model.connected = true; model.authenticated = true
    model.chatID = "a"; model.draft = "slow"
    let first = Task { await model.send() }
    for _ in 0..<100 {
        if model.sending { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    await model.interrupt()
    model.chatID = "b"; model.draft = "B first"
    await model.send()
    await first.value
    let requests = try await connection.request("test/requests").array
    #expect(requests.filter { $0["method"].string == "turn/interrupt" }.map { $0["params"]["threadId"].string } == ["a"])
    model.finishActiveTurn(threadID: "a", turnID: "a-1", status: .cancelled, hasError: false)
    #expect(model.busy)
    #expect(model.isBusy(threadID: "b"))
    await connection.stop()
}

@Test(.tags(.critical)) @MainActor func deletionRemovesOnlyConfirmedIdleChatAndPersistsCleanup() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.defaultRoute = .direct; model.connected = true; model.authenticated = true
    model.state.chats = ["a", "b", "failed-delete"].map { Chat(id: $0, projectID: project.id, title: $0, model: "") }
    model.chatID = "b"; model.draft = "Keep working"
    await model.send()
    #expect(!model.canDeleteChat("b"))
    await model.deleteChat("b")
    #expect(model.isBusy(threadID: "b"))
    model.state.queuedMessages = ["a", "b", "failed-delete"].map {
        QueuedMessage(id: "q-" + $0, threadID: $0, projectID: project.id, text: $0, model: "", effort: "")
    }
    let snapshot = UsageSnapshot()
    for id in ["a", "b"] {
        model.usage[id] = snapshot
        try await store.saveUsage(threadID: id, snapshot: snapshot)
    }
    try await store.save(model.state)
    model.chatID = "a"
    let deleting = Task { await model.deleteChat("a") }
    for _ in 0..<100 {
        if model.deletingChatIDs.contains("a") { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(model.deletingChatIDs.contains("a"))
    model.draft = "Cannot send during deletion"
    #expect(!model.canSend)
    model.resumeQueue()
    await model.sendQueuedMessageNow("q-a")
    await deleting.value
    #expect(model.chatID == nil)
    #expect(model.projectID == project.id)
    #expect(model.items.isEmpty)
    #expect(model.state.chats.map(\.id) == ["b", "failed-delete"])
    #expect(model.queuedMessages.map(\.threadID) == ["b", "failed-delete"])
    #expect(model.usage["a"] == nil)
    #expect(model.isBusy(threadID: "b"))
    let saved = try await store.load()
    #expect(saved.chats.map(\.id) == ["b", "failed-delete"])
    #expect(saved.queuedMessages?.map(\.threadID) == ["b", "failed-delete"])
    let usage = try await store.loadUsage()
    #expect(usage["a"] == nil)
    #expect(usage["b"] == snapshot)

    model.chatID = "failed-delete"
    await model.deleteChat("failed-delete")
    #expect(model.chatID == "failed-delete")
    #expect(model.state.chats.contains { $0.id == "failed-delete" })
    #expect(model.visibleQueue.map(\.id) == ["q-failed-delete"])
    #expect(model.queuePaused)
    #expect(model.error?.contains("Deletion rejected") == true)
    let requests = try await connection.request("test/requests").array
    #expect(requests.filter { $0["method"].string == "thread/delete" }.map { $0["params"]["threadId"].string } == ["a", "failed-delete"])
    #expect(requests.filter { $0["method"].string == "turn/start" }.map { $0["params"]["threadId"].string } == ["b"])
    await connection.stop()
}

@Test(.tags(.critical)) @MainActor func archiveAndRestorePreserveQueueAndRespectServerFailures() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.defaultRoute = .direct; model.connected = true; model.authenticated = true
    model.state.chats = ["a", "b", "failed-archive"].map { Chat(id: $0, projectID: project.id, title: $0, model: "") }
    model.chatID = "b"; model.draft = "Working"
    await model.send()
    await model.setChatArchived("b", archived: true)
    #expect(!model.isArchived("b"))
    #expect(model.isBusy(threadID: "b"))
    model.chatID = "a"
    model.state.queuedMessages = [QueuedMessage(id: "q-a", threadID: "a", projectID: project.id, text: "Saved draft", model: "", effort: "")]
    let snapshot = UsageSnapshot()
    model.usage["a"] = snapshot
    try await store.saveUsage(threadID: "a", snapshot: snapshot)
    let archive = Task { await model.setChatArchived("a", archived: true) }
    for _ in 0..<100 {
        if model.archivingChatIDs.contains("a") { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(model.archivingChatIDs.contains("a"))
    model.draft = "Do not send"
    #expect(!model.canSend)
    #expect(!model.canDeleteChat("a"))
    await model.deleteChat("a")
    await archive.value
    // Restore is intentionally unavailable while the archive summary owns the thread.
    await model.summaryTask?.value
    #expect(model.selectedChatIsArchived)
    #expect(model.showingArchive && !model.archiveViewingChat)
    #expect(!model.chats.contains { $0.id == "a" })
    #expect(model.visibleQueue.map(\.id) == ["q-a"])
    #expect(model.queuePaused)
    #expect(try await store.load().chats.first { $0.id == "a" }?.isArchived == true)
    #expect(try await store.loadUsage()["a"] == snapshot)
    model.resumeQueue()
    await model.sendQueuedMessageNow("q-a")
    // Without a message nothing leaves the archive; a typed one restores the chat (`ArchiveNavigationTests`).
    model.draft = ""
    await model.send()
    #expect(model.visibleQueue.count == 1)
    #expect(!model.canSend)
    await model.setChatArchived("a", archived: false)
    #expect(!model.selectedChatIsArchived)
    #expect(model.queuePaused)
    #expect(model.visibleQueue.count == 1)
    model.draft = "Can send again"
    #expect(model.canSend)
    #expect(try await store.load().chats.first { $0.id == "a" }?.isArchived == false)
    await model.setChatArchived("failed-archive", archived: true)
    #expect(!model.isArchived("failed-archive"))
    #expect(model.error?.contains("Archive rejected") == true)
    model.state.chats[2].archived = true
    await model.setChatArchived("failed-archive", archived: false)
    #expect(model.isArchived("failed-archive"))
    #expect(model.isBusy(threadID: "b"))
    let requests = try await connection.request("test/requests").array
    #expect(requests.filter { $0["method"].string == "thread/archive" }.map { $0["params"]["threadId"].string } == ["a", "failed-archive"])
    #expect(requests.filter { $0["method"].string == "thread/unarchive" }.map { $0["params"]["threadId"].string } == ["a", "failed-archive"])
    #expect(!requests.contains { $0["method"].string == "thread/delete" })
    #expect(requests.filter { $0["method"].string == "turn/start" }.count == 1)
    let legacy = Data(#"{"id":"legacy","projectID":"00000000-0000-0000-0000-000000000001","title":"Old","model":"","updated":0}"#.utf8)
    #expect(try JSONDecoder().decode(Chat.self, from: legacy).isArchived == false)
    await connection.stop()
}

@Test @MainActor func bulkArchiveSkipsBusyChatsAndReportsFailuresOnce() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.defaultRoute = .direct; model.connected = true; model.authenticated = true
    model.state.chats = ["a", "b", "c", "failed-archive"].map { Chat(id: $0, projectID: project.id, title: $0, model: "") }
    model.chatID = "b"; model.draft = "Working"
    await model.send()
    model.chatID = "a"
    await model.archiveChats(["a", "b", "failed-archive", "c"])
    await model.summaryTask?.value
    #expect(model.isArchived("a") && model.isArchived("c"))
    #expect(!model.isArchived("b") && !model.isArchived("failed-archive"))
    #expect(model.isBusy(threadID: "b"))
    // The open chat was archived: the workspace stays in the project instead of jumping to the archive.
    #expect(model.chatID == nil && !model.showingArchive)
    #expect(model.error?.contains("2") == true)
    #expect(model.error?.contains("Archive rejected") == true)
    let saved = try await store.load().chats
    #expect(saved.filter(\.isArchived).map(\.id).sorted() == ["a", "c"])
    let requests = try await connection.request("test/requests").array
    #expect(Set(requests.filter { $0["method"].string == "thread/archive" }.compactMap { $0["params"]["threadId"].string }) == Set(["a", "failed-archive", "c"]))
    await connection.stop()
}

@Test @MainActor func archivingUnusedCodexWebChatSucceedsOnMissingRolloutAndFailsClosedOnMismatch() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.defaultRoute = .direct; model.connected = true; model.authenticated = true
    var unusedWeb = Chat(id: "web:unused-1", projectID: project.id, title: "New chat", model: "")
    unusedWeb.nativeSession = .init(connection: .originalCodex, nativeID: "missing-rollout")
    var mismatched = Chat(id: "web:mismatch-1", projectID: project.id, title: "New chat", model: "")
    mismatched.nativeSession = .init(connection: .originalCodex, nativeID: "wrong-rollout")
    model.state.chats = [unusedWeb, mismatched]
    #expect(await model.setChatArchived(unusedWeb.id, archived: true))
    #expect(model.isArchived(unusedWeb.id))
    #expect(await model.setChatArchived(unusedWeb.id, archived: false))
    #expect(!model.isArchived(unusedWeb.id))
    #expect(!(await model.setChatArchived(mismatched.id, archived: true)))
    #expect(!model.isArchived(mismatched.id))
    #expect(model.error?.contains("no rollout found for thread id another-thread") == true)
    await connection.stop()
}

@Test @MainActor func autoArchiveArchivesStaleChatsAndRespectsKeepActiveAndActiveWork() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.defaultRoute = .direct; model.connected = true; model.authenticated = true
    let now = Date()
    let twoHoursAgo = now.addingTimeInterval(-7200)
    let tenMinAgo = now.addingTimeInterval(-600)
    var stale = Chat(id: "stale", projectID: project.id, title: "Stale", model: ""); stale.updated = twoHoursAgo
    var unreadChat = Chat(id: "unread", projectID: project.id, title: "Unread", model: "")
    unreadChat.updated = twoHoursAgo; unreadChat.unreadCompletionID = "turn:unread:1"
    var pinnedChat = Chat(id: "pinned", projectID: project.id, title: "Pinned", model: "")
    pinnedChat.updated = twoHoursAgo; pinnedChat.pinned = true
    var activeJobChat = Chat(id: "active-job", projectID: project.id, title: "Active job", model: "")
    activeJobChat.updated = twoHoursAgo; activeJobChat.job = ChatJob(doneWhen: "Finish plan")
    var failedChat = Chat(id: "failed", projectID: project.id, title: "Failed", model: "")
    failedChat.updated = twoHoursAgo; failedChat.lastTurnFailed = true
    var unfinishedChat = Chat(id: "unfinished", projectID: project.id, title: "Unfinished", model: "")
    unfinishedChat.updated = twoHoursAgo
    var unarmedLimit = Chat(id: "unarmed-limit", projectID: project.id, title: "Unarmed limit", model: "")
    unarmedLimit.updated = twoHoursAgo; unarmedLimit.limitResume = LimitResume(resetsAt: now.addingTimeInterval(600))
    var armedLimit = Chat(id: "armed-limit", projectID: project.id, title: "Armed limit", model: "")
    armedLimit.updated = twoHoursAgo; armedLimit.limitResume = LimitResume(resetsAt: now.addingTimeInterval(600), continueAt: now.addingTimeInterval(660))
    var protectedChat = Chat(id: "protected", projectID: project.id, title: "Protected", model: ""); protectedChat.updated = twoHoursAgo
    var fresh = Chat(id: "fresh", projectID: project.id, title: "Fresh", model: ""); fresh.updated = tenMinAgo
    var justStale = Chat(id: "just-stale", projectID: project.id, title: "Just stale", model: ""); justStale.updated = now.addingTimeInterval(-21 * 60)
    var busyChat = Chat(id: "busy", projectID: project.id, title: "Busy", model: ""); busyChat.updated = twoHoursAgo
    var typingChat = Chat(id: "typing", projectID: project.id, title: "Typing", model: ""); typingChat.updated = twoHoursAgo
    var queuedChat = Chat(id: "queued", projectID: project.id, title: "Queued", model: ""); queuedChat.updated = twoHoursAgo
    var attentionChat = Chat(id: "attention", projectID: project.id, title: "Attention", model: ""); attentionChat.updated = twoHoursAgo
    model.state.chats = [stale, unreadChat, pinnedChat, activeJobChat, failedChat, unfinishedChat, unarmedLimit, armedLimit, protectedChat, fresh, busyChat, typingChat, queuedChat, attentionChat, justStale]
    var triageCalls: [String] = []
    model.turnTriageOverride = { chat in
        triageCalls.append(chat.id)
        if chat.id == "unfinished" {
            return .init(decision: .waiting, summary: "Waiting for plan option choice")
        }
        return .init(decision: .done, summary: "Finished")
    }
    model.toggleChatKeepActive(protectedChat.id)
    #expect(model.state.chats.first { $0.id == protectedChat.id }?.isProtectedFromAutoArchive == true)
    let blocker = AttentionItem(kind: .blocker, text: "Reply to recruiter", jobID: nil, jobName: "Gmail", runID: nil, threadID: attentionChat.id, now: twoHoursAgo)
    model.attention.items = [blocker]
    model.chatID = busyChat.id; model.draft = "slow"
    await model.send()
    model.chatID = typingChat.id; model.draft = "unsent draft"
    model.state.queuedMessages = [QueuedMessage(id: "q1", threadID: queuedChat.id, projectID: project.id, text: "Later", model: "", effort: "")]
    let archived = await model.runAutoArchivePass(now: now)
    #expect(archived == ["stale", "unarmed-limit", "just-stale"])
    #expect(model.isArchived("stale"))
    #expect(model.state.chats.first { $0.id == "stale" }?.isAutoArchived == true)
    #expect(model.isArchived("unarmed-limit"))
    #expect(!model.isArchived("unread"))
    #expect(!model.isArchived("pinned"))
    #expect(!model.isArchived("active-job"))
    #expect(!model.isArchived("failed"))
    #expect(!model.isArchived("unfinished"))
    #expect(model.state.chats.first { $0.id == "unfinished" }?.currentTurnCheck?.summary == "Waiting for plan option choice")
    #expect(!model.isArchived("armed-limit"))
    #expect(!model.isArchived("protected"))
    #expect(!model.isArchived("fresh"))
    #expect(!model.isArchived("busy"))
    #expect(!model.isArchived("typing"))
    #expect(!model.isArchived("queued"))
    #expect(!model.isArchived("attention"))
    // Restoring an auto-archived chat clears its autoArchivedAt marker.
    #expect(await model.setChatArchived("stale", archived: false))
    #expect(model.state.chats.first { $0.id == "stale" }?.autoArchivedAt == nil)
    // A held chat is not re-triaged on subsequent passes until updated or cleared.
    let callsBeforeSecondPass = triageCalls.filter { $0 == "unfinished" }.count
    #expect(callsBeforeSecondPass == 1)
    // Resolving the open important message makes the stale chat eligible on the next pass; raising timeout to 4h defers it.
    let resolved = model.attention.resolve(blocker.id, now: now)
    #expect(resolved)
    model.setAutoArchiveTimeout(.fourHours)
    #expect(!model.autoArchiveCandidates(now: now).contains("attention"))
    #expect(model.state.autoArchiveTimeoutMinutes == 240 && model.state.autoArchiveTimeoutHours == 4)
    model.setAutoArchiveTimeout(.twentyMinutes)
    #expect(model.state.autoArchiveTimeoutMinutes == 20 && model.state.autoArchiveTimeoutHours == nil)
    model.setAutoArchiveTimeout(.oneHour)
    let archivedAfterResolve = await model.runAutoArchivePass(now: now)
    #expect(archivedAfterResolve.contains("attention"))
    #expect(model.isArchived("attention"))
    #expect(triageCalls.filter { $0 == "unfinished" }.count == 1)
    // "No reply needed" settles the chat, and the next pass archives it without asking the model again.
    model.clearChatWaiting("unfinished")
    #expect(model.state.chats.first { $0.id == "unfinished" }?.currentTurnCheck?.waits == false)
    #expect(await model.runAutoArchivePass(now: now) == ["unfinished"])
    #expect(triageCalls.filter { $0 == "unfinished" }.count == 1)
    // Turning the setting off skips even stale, unprotected chats.
    model.setAutoArchiveEnabled(false)
    model.toggleChatKeepActive(protectedChat.id)
    #expect(await model.runAutoArchivePass(now: now).isEmpty)
    #expect(!model.isArchived("protected"))
    await connection.stop()
}

@Test @MainActor func autoArchiveScheduledChatsRespectWaitUntilReadAndTriage() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.defaultRoute = .direct; model.connected = true; model.authenticated = true
    let now = Date()
    let twoHoursAgo = now.addingTimeInterval(-7200)

    var bgJob = ManagedJob(); bgJob.name = "Background push"; bgJob.projectID = project.id
    var readJob = ManagedJob(); readJob.name = "Morning search"; readJob.projectID = project.id; readJob.keepChatsActive = true
    model.jobLedger.jobs = [bgJob, readJob]

    var bgUnread = Chat(id: "bg-unread", projectID: project.id, title: bgJob.name, model: "")
    bgUnread.updated = twoHoursAgo; bgUnread.unreadCompletionID = "turn:bg-unread:1"
    var readUnread = Chat(id: "read-unread", projectID: project.id, title: readJob.name, model: "")
    readUnread.updated = twoHoursAgo; readUnread.unreadCompletionID = "turn:read-unread:1"
    var readDone = Chat(id: "read-done", projectID: project.id, title: readJob.name, model: "")
    readDone.updated = twoHoursAgo
    var readNeedsUser = Chat(id: "read-needs-user", projectID: project.id, title: readJob.name, model: "")
    readNeedsUser.updated = twoHoursAgo

    model.state.chats = [bgUnread, readUnread, readDone, readNeedsUser]
    model.jobLedger.runs = [
        JobRun(jobID: bgJob.id, engine: .codex, name: bgJob.name, started: twoHoursAgo, finished: twoHoursAgo, status: .completed, threadID: bgUnread.id),
        JobRun(jobID: readJob.id, engine: .codex, name: readJob.name, started: twoHoursAgo, finished: twoHoursAgo, status: .completed, threadID: readUnread.id),
        JobRun(jobID: readJob.id, engine: .codex, name: readJob.name, started: twoHoursAgo, finished: twoHoursAgo, status: .completed, threadID: readDone.id),
        JobRun(jobID: readJob.id, engine: .codex, name: readJob.name, started: twoHoursAgo, finished: twoHoursAgo, status: .completed, threadID: readNeedsUser.id),
    ]
    model.turnTriageOverride = { chat in
        if chat.id == "read-needs-user" {
            return .init(decision: .waiting, summary: "Needs user answer")
        }
        return .init(decision: .done, summary: "Nothing needed from user")
    }

    let archived = await model.runAutoArchivePass(now: now)
    #expect(archived == ["bg-unread", "read-done"])
    #expect(model.isArchived("bg-unread"))
    #expect(!model.isArchived("read-unread"))
    #expect(model.isArchived("read-done"))
    #expect(!model.isArchived("read-needs-user"))
    #expect(model.state.chats.first { $0.id == "read-needs-user" }?.currentTurnCheck?.summary == "Needs user answer")

    // Once the unread wait-until-read chat is read, the next pass archives it when nothing is needed.
    if let index = model.state.chats.firstIndex(where: { $0.id == "read-unread" }) {
        model.state.chats[index].unreadCompletionID = nil
    }
    let archivedAfterRead = await model.runAutoArchivePass(now: now)
    #expect(archivedAfterRead == ["read-unread"])
    #expect(model.isArchived("read-unread"))
    await connection.stop()
}

@Test @MainActor func turnTriageTargetsResolveCatalogAndFallBackAcrossProviders() async {
    let model = WorkspaceModel(summaryResources: nil)
    let codex = AgentIntegrationFactory.codexProfile.connection
    let claude = AgentIntegrationFactory.claudeProfile.connection
    model.agentStates[codex]?.connected = true
    model.agentStates[codex]?.authenticated = true
    model.agentStates[codex]?.models = [
        AgentModelInfo(id: "gpt-6-luna", displayName: "GPT-6 Luna", isDefault: true, efforts: ["low", "medium"])
    ]
    model.agentStates[claude]?.connected = true
    model.agentStates[claude]?.authenticated = true
    model.state.defaultRoute = .direct
    model.state.archiveSummariesUseCodex = true
    model.state.model = "gpt-6-luna"
    model.state.claudeModel = "claude-opus-5-5"

    var antigravityChat = Chat(
        id: "ag-chat",
        projectID: UUID(),
        title: "Antigravity task",
        model: "gemini-4-neon"
    )
    antigravityChat.nativeSession = AgentSessionReference(connection: AgentIntegrationFactory.antigravityProfile.connection, nativeID: "native-1")
    let targets = model.turnTriageTargets(for: antigravityChat)
    // Legacy archiveSummariesUseCodex resolves stale CodexModelDefaults.model against live Codex catalog, then falls back to Claude.
    #expect(targets.count == 2)
    #expect(targets[0] == WorkspaceModel.TurnTriageTarget(connection: codex, model: "gpt-6-luna", route: .direct))
    #expect(targets[1].connection == claude)
    #expect(targets[1].model == "haiku")

    // When the primary provider fails, triage falls back to the next ready provider.
    let closedExcerpt = TurnTriage.Excerpt(
        title: "Done",
        messages: [.init(role: "user", text: "Add item"), .init(role: "assistant", text: "Added to backlog.")]
    )
    var attempted: [AgentConnectionID] = []
    let recovered = await model.runTurnTriageTargets(chatID: antigravityChat.id, excerpt: closedExcerpt, targets: targets) { target in
        attempted.append(target.connection)
        if target.connection == codex {
            throw ClientFailure("Summary turn ended without a result (status=failed: usageLimitExceeded)")
        }
        return TurnTriage.Outcome(decision: .done, summary: "Completed")
    }
    #expect(attempted == [codex, claude])
    #expect(recovered == TurnTriage.Outcome(decision: .done, summary: "Completed"))

    // A request that reached a provider is the turn's only call; the heuristic answers instead of the next provider.
    attempted = []
    let afterDelivery = await model.runTurnTriageTargets(chatID: antigravityChat.id, excerpt: closedExcerpt, targets: targets) { target in
        attempted.append(target.connection)
        throw AgentOperationFailure(rejection: nil, failure: .init(delivery: .confirmed, diagnostic: "usageLimitExceeded"))
    }
    #expect(attempted == [codex])
    #expect(afterDelivery == TurnTriage.Outcome(decision: .done, summary: "Added to backlog."))

    // Without any provider the heuristic decides in both directions.
    let allFailedClosed = await model.runTurnTriageTargets(chatID: antigravityChat.id, excerpt: closedExcerpt, targets: targets) { _ in
        throw ClientFailure("Unavailable")
    }
    #expect(allFailedClosed.decision == .done)

    let questionExcerpt = TurnTriage.Excerpt(
        title: "Question",
        messages: [.init(role: "user", text: "Plan"), .init(role: "assistant", text: "Which option do you prefer?")]
    )
    let allFailedOpen = await model.runTurnTriageTargets(chatID: antigravityChat.id, excerpt: questionExcerpt, targets: targets) { _ in
        throw ClientFailure("Unavailable")
    }
    #expect(allFailedOpen.decision == .waiting)
}

@Test(.tags(.critical)) @MainActor func messagesSentWhileTheAppQuitsAreHeldAndReleasedOnTheNextLaunch() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let executable = folder.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys, json, time
    import os, pathlib
    calls = pathlib.Path(os.environ['CODEX_HOME']) / 'calls.jsonl'
    def record(m):
        with calls.open('a') as log: log.write(json.dumps(m) + '\n')
    def recorded():
        return [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
    turns = 0
    failure = pathlib.Path(os.environ['CODEX_HOME']) / 'fail-next'
    for line in sys.stdin:
        m = json.loads(line)
        if 'id' not in m: continue
        method = m['method']
        result = {'userAgent': 'codex/0.160.0 fixture'}
        if method == 'test/fail':
            failure.touch()
        elif method == 'turn/start':
            record(m)
            if failure.exists():
                failure.unlink()
                time.sleep(0.4)  # the app quits under this send
                print(json.dumps({'id': m['id'], 'error': {'code': -32000, 'message': 'connection closed'}}), flush=True)
                continue
            turns += 1
            result = {'turn': {'id': 'v' + str(turns)}}
        if method == 'test/requests': result = recorded()
        elif method != 'turn/start': record(m)
        print(json.dumps({'id': m['id'], 'result': result}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    model.state.defaultRoute = .direct
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id; model.chatID = "t"
    model.state.chats = [Chat(id: "t", projectID: project.id, title: "Fixture", model: "")]
    model.connected = true; model.authenticated = true
    func turnStarts() async throws -> Int {
        try await connection.request("test/requests").array.filter { $0["method"].string == "turn/start" }.count
    }

    // A send already in flight when the quit starts fails under the closing connection and is held: nothing was delivered.
    _ = try await connection.request("test/fail")
    model.draft = "In flight"
    let inFlight = Task { await model.send() }
    for _ in 0..<200 where !model.sending { await Task.yield() }
    #expect(model.sending && model.busy)
    model.shuttingDown = true
    await inFlight.value
    #expect(model.queuedMessages.map(\.text) == ["In flight"])
    #expect(model.queuedMessages.first?.heldForRestart == true)
    #expect(model.items.isEmpty && !model.busy && !model.sending && model.error == nil)
    #expect(model.queuePaused && !model.hasDeliverableQueue)
    #expect(try await turnStarts() == 1)

    // A send after the quit started goes straight to the held queue, after the earlier one; nothing reaches the engine.
    model.draft = "Typed during the quit"
    await model.send()
    #expect(model.items.isEmpty)
    #expect(model.queuedMessages.map(\.text) == ["In flight", "Typed during the quit"])
    #expect(model.queuedMessages.allSatisfy { $0.heldForRestart == true })
    #expect(model.queuePaused && !model.hasDeliverableQueue)
    #expect(try await turnStarts() == 1)
    // A new chat cannot be created during the quit: the text stays in the composer.
    model.chatID = nil
    model.draft = "New chat"
    await model.send()
    #expect(model.draft == "New chat" && model.queuedMessages.count == 2)
    model.chatID = "t"; model.draft = ""
    await model.flushPersist()
    #expect(try await store.load().queuedMessages?.map(\.text) == ["In flight", "Typed during the quit"])

    // The next launch releases the held messages of connected chats; the queue then drains in order.
    let relaunched = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    relaunched.state = try await store.load()
    relaunched.projectID = project.id; relaunched.chatID = "t"
    relaunched.connected = true; relaunched.authenticated = true
    relaunched.releaseQueueHeldForRestart()
    #expect(relaunched.queuedMessages.allSatisfy { $0.heldForRestart == nil })
    for _ in 0..<300 {
        if relaunched.queuedMessages.isEmpty, !relaunched.sending { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(relaunched.items.map(\.text) == ["In flight\n\nTyped during the quit"])
    #expect(relaunched.queuedMessages.isEmpty)
    #expect(try await turnStarts() == 2)

    // A disconnected chat keeps its held message in the paused queue, no longer marked.
    var offline = try await store.load()
    offline.queuedMessages = [QueuedMessage(id: "held", threadID: "t", projectID: project.id, text: "Later", model: "", effort: "")]
    offline.queuedMessages?[0].heldForRestart = true
    let disconnected = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    disconnected.state = offline
    disconnected.projectID = project.id; disconnected.chatID = "t"
    disconnected.releaseQueueHeldForRestart()
    #expect(disconnected.queuedMessages.map(\.text) == ["Later"] && disconnected.queuedMessages[0].heldForRestart == nil)
    #expect(disconnected.queuePaused && !disconnected.hasDeliverableQueue)
    #expect(try await turnStarts() == 2)
    await connection.stop()
}

@Test func queueMovesStayWithinTheChatAndNeverPassClaimedMessages() {
    let project = UUID()
    func message(_ id: String, _ thread: String) -> QueuedMessage { QueuedMessage(id: id, threadID: thread, projectID: project, text: id, model: "", effort: "") }
    let queue = [message("a1", "a"), message("b1", "b"), message("a2", "a"), message("a3", "a"), message("b2", "b")]
    // Other chats' messages keep their slots; the position is clamped to the chat's queue.
    #expect(queue.movingQueued("a3", toChatPosition: 0)?.map(\.id) == ["a3", "b1", "a1", "a2", "b2"])
    #expect(queue.movingQueued("a1", toChatPosition: 9)?.map(\.id) == ["a2", "b1", "a3", "a1", "b2"])
    #expect(queue.movingQueued("b2", toChatPosition: 0, pinned: ["a1"])?.map(\.id) == ["a1", "b2", "a2", "a3", "b1"])
    #expect(queue.movingQueued("a1", toChatPosition: 0) == nil)
    #expect(queue.movingQueued("missing", toChatPosition: 0) == nil)
    // A claimed message neither moves nor lets another message pass it.
    #expect(queue.movingQueued("a1", toChatPosition: 1, pinned: ["a1"]) == nil)
    #expect(queue.movingQueued("a3", toChatPosition: 0, pinned: ["a1"]) == nil)
    #expect(queue.movingQueued("a3", toChatPosition: 1, pinned: ["a1"])?.map(\.id) == ["a1", "b1", "a3", "a2", "b2"])
}

@Test(.tags(.critical)) func legacyQueuedMessagesDecodeWithoutTheNewerFields() throws {
    let legacy = Data(#"[{"id":"q1","threadID":"t","projectID":"00000000-0000-0000-0000-000000000001","text":"Old","model":"gpt","effort":"medium"},{"id":"q2","threadID":"t","projectID":"00000000-0000-0000-0000-000000000001","text":"Held","model":"gpt","effort":"high","heldForRestart":true}]"#.utf8)
    let queue = try JSONDecoder().decode([QueuedMessage].self, from: legacy)
    #expect(queue.map(\.text) == ["Old", "Held"])
    #expect(queue[0].heldForRestart == nil && queue[1].heldForRestart == true)
    #expect(queue.movingQueued("q2", toChatPosition: 0)?.map(\.id) == ["q2", "q1"])
}

@MainActor private func queueModel(_ folder: URL, _ executable: URL, _ fixtureClient: CodexClient, chats: [String] = ["t"]) -> (WorkspaceModel, AppStore) {
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: store, summaryExecutable: executable, summaryHome: folder)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id; model.chatID = chats[0]
    model.state.chats = chats.map { Chat(id: $0, projectID: project.id, title: $0, model: "") }
    model.state.defaultRoute = .direct; model.connected = true; model.authenticated = true
    return (model, store)
}

/// Texts of the chat's `turn/start` requests once there are `count` of them and the chat is no longer sending.
@MainActor private func sentTexts(_ connection: CodexConnection, _ model: WorkspaceModel, count: Int, thread: String = "t") async throws -> [String] {
    var sent: [String] = []
    for _ in 0..<300 {
        sent = try await connection.request("test/requests").array.filter { $0["method"].string == "turn/start" && $0["params"]["threadId"].string == thread }
            .map(codexTurnUserText)
        if sent.count >= count && !model.sending { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    return sent
}

@Test(.tags(.critical)) @MainActor func editedAndReorderedQueueIsPersistedAndDeliveredInTheNewOrder() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let (model, store) = queueModel(folder, executable, fixtureClient, chats: ["t", "o"])
    model.draft = "First"; await model.send()
    for text in ["Second", "Third", "Fourth"] { model.draft = text; await model.send() }
    let projectID = try #require(model.state.projects.first?.id)
    // Another chat's queued message sits between them and keeps its slot.
    model.state.queuedMessages?.insert(QueuedMessage(id: "other", threadID: "o", projectID: projectID, text: "Other", model: "", effort: ""), at: 1)
    let ids = model.visibleQueue.map(\.id)
    let second = ids[0], fourth = ids[2]
    if let index = model.state.queuedMessages?.firstIndex(where: { $0.id == second }) {
        model.state.queuedMessages?[index].model = "custom-model"; model.state.queuedMessages?[index].effort = "high"
    }

    // Edit in place: only the text changes; the ID, place, model and effort stay. A blank text keeps the editor open.
    #expect(model.beginQueueEdit(second))
    model.queueEdit?.draft.text = "  \n"
    #expect(model.saveQueueEdit() == .unchanged && model.queueEdit != nil)
    model.queueEdit?.draft.text = "Second, edited\n/tmp/shot.png"
    #expect(model.saveQueueEdit() == .applied && model.queueEdit == nil)
    let edited = try #require(model.visibleQueue.first)
    #expect(edited.id == second && edited.text == "Second, edited\n/tmp/shot.png" && edited.model == "custom-model" && edited.effort == "high")
    #expect(model.error == nil)

    // Reorder by a step and by a drop onto another message's place; the other chat keeps its slot.
    #expect(model.moveQueuedMessage(fourth, by: -1) == .applied)
    #expect(model.moveQueuedMessage(fourth, onto: second) == .applied)
    #expect(model.moveQueuedMessage(fourth, by: -1) == .unchanged)
    #expect(!model.canMoveQueuedMessage(fourth, by: -1) && model.canMoveQueuedMessage(fourth, by: 1))
    #expect(model.visibleQueue.map(\.text) == ["Fourth", "Second, edited\n/tmp/shot.png", "Third"])
    #expect(model.queuedMessages.map(\.threadID) == ["t", "o", "t", "t"])
    await model.flushPersist()
    #expect(try await store.load().queuedMessages == model.state.queuedMessages)

    // Delivery follows the new order with the edited text; different model/effort items stay in separate turns.
    for turn in 1...3 {
        #expect(try await sentTexts(connection, model, count: turn).count == turn)
        model.finishActiveTurn(threadID: "t", turnID: "t-\(turn)", status: .completed, hasError: false)
    }
    #expect(try await sentTexts(connection, model, count: 4) == ["First", "Fourth", "Second, edited\n/tmp/shot.png", "Third"])
    #expect(model.queuedMessages.map(\.id) == ["other"])
    #expect(try await sentTexts(connection, model, count: 0, thread: "o").isEmpty)
    await connection.stop()
}

@Test(.tags(.critical)) @MainActor func claimedQueuedMessagesRefuseEditsAndMoves() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let (model, _) = queueModel(folder, executable, fixtureClient)
    model.draft = "First"; await model.send()
    for text in ["A", "B", "C"] { model.draft = text; await model.send() }
    let ids = model.visibleQueue.map(\.id)
    let (a, b, c) = (ids[0], ids[1], ids[2])

    // "Interrupt and send" claims C: it heads the queue and waits for the interruption.
    await model.sendQueuedMessageNow(c)
    #expect(model.visibleQueue.map(\.id) == [c, a, b])
    #expect(model.queuedMessageIsClaimed(c) && !model.queuedMessageIsClaimed(a))
    #expect(!model.beginQueueEdit(c) && model.queueEdit == nil)
    #expect(model.editQueuedMessage(c, text: "C, edited", threadID: "t") == .claimed)
    #expect(model.visibleQueue.first?.text == "C")
    // The refused text is not lost: it goes to the empty composer with a notice.
    #expect(model.draft == "C, edited" && model.error != nil)
    model.draft = ""; model.error = nil
    #expect(model.moveQueuedMessage(c, by: 1) == .claimed)
    #expect(model.moveQueuedMessage(a, by: -1) == .claimed)
    #expect(model.moveQueuedMessage(b, onto: c) == .claimed)
    #expect(!model.canMoveQueuedMessage(a, by: -1))
    // Behind the claimed message the queue still edits and reorders.
    #expect(model.moveQueuedMessage(b, by: -1) == .applied)
    #expect(model.editQueuedMessage(a, text: "A, edited", threadID: "t") == .applied)
    #expect(model.visibleQueue.map(\.text) == ["C", "B", "A, edited"])

    // The interruption finished: C goes out next, so it stays claimed until the drain takes it.
    model.finishActiveTurn(threadID: "t", turnID: "t-1", status: .cancelled, hasError: false)
    #expect(model.queuedMessageIsClaimed(c))
    #expect(model.moveQueuedMessage(b, by: -1) == .claimed)
    let sent = try await sentTexts(connection, model, count: 2)
    try #require(sent.count == 2)
    #expect(sent[0] == "First")
    #expect(sent[1].hasPrefix("C\n\n[Switchboard: ") && InterruptedTurnNote.stripped(sent[1]) == "C")
    // Once sent, it is gone: an edit is refused, and nothing is sent again.
    #expect(model.editQueuedMessage(c, text: "Late", threadID: "t") == .gone)
    #expect(model.error != nil && model.draft == "Late")
    #expect(model.moveQueuedMessage(c, by: 1) == .gone)
    try await Task.sleep(for: .milliseconds(100))
    #expect(try await sentTexts(connection, model, count: 2) == sent)
    #expect(model.visibleQueue.map(\.text) == ["B", "A, edited"])
    await connection.stop()
}

@Test(.tags(.critical)) @MainActor func queueEditRacingTheDrainIsDeliveredOrRefusedNeverLostOrResent() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let (model, store) = queueModel(folder, executable, fixtureClient)
    model.draft = "First"; await model.send()
    model.draft = "Next"; await model.send()

    // The turn ends and the drain is scheduled, but the save lands first: the edited text goes out.
    #expect(model.beginQueueEdit(try #require(model.visibleQueue.first?.id)))
    model.queueEdit?.draft.text = "Next, edited"
    model.finishActiveTurn(threadID: "t", turnID: "t-1", status: .completed, hasError: false)
    #expect(model.saveQueueEdit() == .applied)
    #expect(try await sentTexts(connection, model, count: 2) == ["First", "Next, edited"])

    // The drain takes the message while it is still open in the editor: the earlier text goes out once,
    // the editor closes, and the edit is refused with a notice; its text waits in the composer.
    model.draft = "Later"; await model.send()
    let later = try #require(model.visibleQueue.first?.id)
    #expect(model.beginQueueEdit(later))
    model.queueEdit?.draft.text = "Later, edited"
    model.finishActiveTurn(threadID: "t", turnID: "t-2", status: .completed, hasError: false)
    #expect(try await sentTexts(connection, model, count: 3) == ["First", "Next, edited", "Later"])
    #expect(model.queueEdit == nil && model.visibleQueue.isEmpty)
    #expect(model.error != nil && model.draft == "Later, edited")
    #expect(model.saveQueueEdit() == .unchanged)
    #expect(model.editQueuedMessage(later, text: "Later, edited", threadID: "t") == .gone)
    try await Task.sleep(for: .milliseconds(100))
    #expect(try await sentTexts(connection, model, count: 3) == ["First", "Next, edited", "Later"])
    await model.flushPersist()
    #expect(try await store.load().queuedMessages?.isEmpty != false)

    // An unchanged editor closed by the drain says nothing.
    model.draft = ""; model.error = nil
    model.draft = "Quiet"; await model.send()
    #expect(model.beginQueueEdit(try #require(model.visibleQueue.first?.id)))
    model.finishActiveTurn(threadID: "t", turnID: "t-3", status: .completed, hasError: false)
    #expect(try await sentTexts(connection, model, count: 4).last == "Quiet")
    #expect(model.queueEdit == nil && model.error == nil && model.draft == "")
    await connection.stop()
}

@Test(.tags(.critical)) @MainActor func deletingMissingCodexRolloutRemovesLocalChatButKeepsUncertainFailures() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let wire = CodexConnection()
    // Use one captured transport for both the adapter and dispatch assertions.
    let captured = CodexClient(transport: wire)
    try await captured.start(executable: executable, home: folder)
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(connection: CodexIntegration(client: captured), store: store)
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    model.connected = true; model.authenticated = true
    let ids = ["missing-rollout", "wrong-rollout", "lost-delete"]
    model.state.chats = ids.map { Chat(id: $0, projectID: project.id, title: $0, model: "") }
    model.state.queuedMessages = ids.map { QueuedMessage(id: "q-" + $0, threadID: $0, projectID: project.id, text: "keep", model: "", effort: "") }
    try await store.save(model.state)
    for id in ids {
        model.chatID = id
        await model.deleteChat(id)
        let shouldRemain = id != "missing-rollout"
        #expect(model.state.chats.contains { $0.id == id } == shouldRemain)
        #expect(model.queuedMessages.contains { $0.threadID == id } == shouldRemain)
        let saved = try await store.load()
        #expect(saved.chats.contains { $0.id == id } == shouldRemain)
        if shouldRemain { #expect(model.queuePaused && model.error != nil) }
    }
    let calls = try String(contentsOf: folder.appendingPathComponent("calls.jsonl"), encoding: .utf8)
        .split(separator: "\n").map { try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    #expect(calls.filter { $0["method"].string == "thread/delete" }.map { $0["params"]["threadId"].string } == ids)
    await wire.stop()
}

@Test(.tags(.critical)) @MainActor func coordinatorMessagesGoOutAloneAndAttributed() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let (model, store) = queueModel(folder, executable, fixtureClient)
    let projectID = try #require(model.state.projects.first?.id)
    func message(_ id: String, _ origin: MessageOrigin?) -> QueuedMessage {
        QueuedMessage(id: "local-user:" + id, threadID: "t", projectID: projectID, text: id, model: "", effort: "",
                      origin: origin, coordinatorActionID: origin == .coordinator ? "action-" + id : nil)
    }
    model.state.queuedMessages = [message("U1", nil), message("U2", .user), message("C1", .coordinator), message("C2", .coordinator),
                                  message("S1", .system), message("S2", .system), message("U3", nil)]
    model.resumeQueue(threadID: "t")
    for turn in 1...5 {
        #expect(try await sentTexts(connection, model, count: turn).count == turn)
        #expect(model.chat("t")?.turnInFlightID == "t-\(turn)" && model.queuePauseOwner(threadID: "t") == nil)
        model.finishActiveTurn(threadID: "t", turnID: "t-\(turn)", status: .completed, hasError: false)
        #expect(model.chat("t")?.turnInFlightID == nil && model.chat("t")?.lastTurnOutcome == .completed)
    }
    let sent = try await sentTexts(connection, model, count: 6)
    #expect(sent.map(SwitchboardNotes.stripped) == ["U1\n\nU2", "C1", "C2", "S1", "S2", "U3"])
    #expect(sent.map(CoordinatorMessageNote.contains) == [false, true, true, false, false, false])
    #expect(model.items.map(\.origin) == [nil, .coordinator, .coordinator, .system, .system, nil])
    let records = try await store.loadCoordinatorSent(threadID: "t")
    #expect(records.map(\.localID) == ["local-user:C1", "local-user:C2"] && records.map(\.turnID) == ["t-2", "t-3"])
    #expect(records.map(\.textSHA256) == ["C1", "C2"].map(CoordinatorSentMessageRecord.sha256))
    #expect(records.map(\.coordinatorActionID) == ["action-C1", "action-C2"])
    await connection.stop()
}

@Test(.tags(.critical)) @MainActor func editingACoordinatorMessageMakesItTheUsers() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")), summaryResources: nil)
    let project = Project(path: folder.path)
    model.state.projects = [project]
    model.state.chats = [Chat(id: "t", projectID: project.id, title: "t", model: "")]
    model.state.queuedMessages = [QueuedMessage(id: "q", threadID: "t", projectID: project.id, text: "Run it", model: "", effort: "",
                                                origin: .coordinator, coordinatorActionID: "a")]
    #expect(model.editQueuedMessage("q", text: "Run it", threadID: "t") == .unchanged)
    #expect(model.queuedMessages.first?.origin == .coordinator)
    #expect(model.editQueuedMessage("q", text: "Run it now", threadID: "t") == .applied)
    #expect(model.queuedMessages.first?.origin == .user && model.queuedMessages.first?.coordinatorActionID == nil)
}

@Test(.tags(.critical)) @MainActor func queuePausesRememberTheirOwner() async throws {
    let (folder, executable) = try parallelChatFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let (model, store) = queueModel(folder, executable, fixtureClient)
    #expect(model.queuePauseOwner(threadID: "t") == .user) // Nothing recorded, as after a restart of an older build.
    model.draft = "First"; await model.send()
    await model.interruptThread("t", pauseOwner: .coordinator)
    model.finishActiveTurn(threadID: "t", turnID: "t-1", status: .cancelled, hasError: false)
    #expect(model.queuePauseOwner(threadID: "t") == .coordinator && model.chat("t")?.lastTurnOutcome == .cancelled)
    await model.flushPersist()
    #expect(try await store.load().queuePauseOwners == ["t": .coordinator])

    model.draft = "Second"; await model.send()
    model.draft = "Waiting"; await model.send()
    #expect(model.queuePauseOwner(threadID: "t") == nil)
    model.finishActiveTurn(threadID: "t", turnID: "t-2", status: .failed, hasError: true)
    #expect(model.queuePauseOwner(threadID: "t") == .appError)
    // The user's pause of waiting messages is never taken over.
    model.pauseQueue("t", owner: .user)
    await model.interruptThread("t", pauseOwner: .coordinator)
    #expect(model.queuePauseOwner(threadID: "t") == .user)
    model.releaseQueue("t")
    #expect(model.state.queuePauseOwners == nil)
    await connection.stop()
}

@Test(.tags(.critical)) @MainActor func onlyADefiniteRejectionClearsTheTurnInFlight() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let executable = folder.appendingPathComponent("engine.py")
    // Every turn/start is answered with an error after the engine had the message: its outcome is unknown.
    try Data(#"""
    #!\#(fixturePython)
    import sys, json
    for line in sys.stdin:
        m = json.loads(line)
        if 'id' not in m: continue
        if m['method'] == 'turn/start':
            print(json.dumps({'id': m['id'], 'error': {'code': -32000, 'message': 'connection closed'}}), flush=True)
            continue
        print(json.dumps({'id': m['id'], 'result': {'userAgent': 'codex/0.160.0 fixture'}}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let connection = CodexConnection()
    let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: folder)
    let (model, store) = queueModel(folder, executable, fixtureClient)
    let project = try #require(model.state.projects.first)
    let outcome = await model.deliver(text: "Try", project: project, threadID: "t", localID: "local-user:x", selectedModel: "", selectedEffort: "",
                                      origin: .coordinator)
    let records = try await store.loadCoordinatorSent(threadID: "t")
    if outcome == .rejected {
        #expect(model.chat("t")?.turnInFlightID == nil && records.isEmpty)
    } else {
        #expect(outcome == .unknown)
        #expect(model.chat("t")?.turnInFlightID == "local-user:x" && records.map(\.localID) == ["local-user:x"])
        // The mark was on disk before the send, so a crash here reads as unknown too.
        #expect(try await store.load().chats.first?.turnInFlightID == "local-user:x")
    }
    #expect(model.queuePauseOwner(threadID: "t") == .appError)
    // The coordinator's text never lands in the user's composer.
    #expect(!model.composer.hasText)

    // A message that cannot leave the app keeps the earlier unknown turn and forgets its own record.
    model.state.chats[0].turnInFlightID = "earlier"
    await connection.stop()
    model.state.chats[0].worktree = nil
    let missing = Project(path: folder.appendingPathComponent("gone").path)
    #expect(await model.deliver(text: "/cross-review --resume", project: missing, threadID: "t", localID: "local-user:y",
                                selectedModel: "", selectedEffort: "", origin: .coordinator) == .rejected)
    #expect(model.chat("t")?.turnInFlightID == "earlier")
    #expect(try await !store.loadCoordinatorSent(threadID: "t").contains { $0.localID == "local-user:y" })
}

/// A chat of a scripted agent; nothing starts a process.
@MainActor private func waitingFixture(queue texts: [String] = ["Waiting"]) throws -> (model: WorkspaceModel, agent: PlanModelTestAgent, folder: URL) {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("queue-wait-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var profile = AgentIntegrationFactory.claudeProfile
    profile.installation = nil
    let agent = PlanModelTestAgent(connection: profile.connection, models: [])
    let model = WorkspaceModel(agents: [AgentRegistration(profile: profile, integration: agent, home: folder, generationHome: folder, generationExecutable: nil)],
                               store: AppStore(file: folder.appendingPathComponent("state.sqlite")),
                               capabilityLedger: CapabilityLedger(file: folder.appendingPathComponent("ledger.sqlite")),
                               summaryResources: nil, summaryHome: folder, jobStore: JobStore(file: folder.appendingPathComponent("jobs.json")))
    let project = Project(path: folder.path)
    model.state.projects = [project]; model.projectID = project.id
    var chat = Chat(session: AgentSessionReference(connection: profile.connection, nativeID: "native"), projectID: project.id, title: "Fixture", model: "")
    chat.id = "t"; chat.route = .direct
    model.state.chats = [chat]
    model.state.queuedMessages = texts.enumerated().map { QueuedMessage(id: "local-user:q\($0.offset)", threadID: "t", projectID: project.id, text: $0.element, model: "", effort: "") }
    return (model, agent, folder)
}
@MainActor private func eventually(_ condition: () async -> Bool) async throws -> Bool {
    for _ in 0..<300 {
        if await condition() { return true }
        try await Task.sleep(for: .milliseconds(10))
    }
    return false
}

@Test(.tags(.critical)) @MainActor func everyStuckQueueNamesItsReason() async throws {
    let (model, _, folder) = try waitingFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = try #require(model.connectionOfChat("t"))
    func reason() -> QueueWaitReasonCode? { model.queueWaitReason(for: "t") }
    #expect(reason() == .queuePaused)
    model.runs["t"] = ChatRunState(queuePaused: false)
    #expect(reason() == .agentOffline)
    model.agentStates[connection]?.connecting = true
    #expect(reason() == .agentConnecting)
    model.agentStates[connection]?.connecting = false; model.agentStates[connection]?.connected = true
    #expect(reason() == .authRequired)
    model.agentStates[connection]?.authenticated = true
    #expect(reason() == .queueWaiting)
    for run in [ChatRunState(running: true, queuePaused: false), ChatRunState(sending: true, queuePaused: false), ChatRunState(priorityMessageID: "local-user:q0")] {
        model.runs["t"] = run
        #expect(reason() == nil)
    }
    model.runs["t"] = ChatRunState(queuePaused: false)
    model.state.queuedMessages?[0].projectID = UUID()
    #expect(reason() == .missingProject)
    model.state.chats[0].archived = true
    #expect(reason() == .chatNotAcceptingMessages)
    model.configuringRemoteChats.insert("t")
    #expect(reason() == .isChangingChat)
    model.state.chats[0].nativeSession = nil
    #expect(reason() == .chatUnavailable)
    model.state.chats[0].worktree = ChatWorktree(path: folder.appendingPathComponent("gone").path, branch: nil)
    #expect(reason() == .worktreeMissing)
    model.state.chats[0].worktree = nil; model.state.queuedMessages = nil
    #expect(reason() == nil)
    for code in QueueWaitReasonCode.allCases {
        #expect(code.localizedTitle(language: .russian) != code.localizedTitle(language: .english))
        #expect(code.localizedHint(language: .russian) != code.localizedHint(language: .english))
        #expect(PushSubject.queueWaiting(reason: code).title(language: .english) == code.localizedTitle(language: .english))
    }
}

@Test(.tags(.critical)) @MainActor func connectingWakesOnlyQueuesThatWaitedForTheAgent() async throws {
    let (model, agent, folder) = try waitingFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = try #require(model.connectionOfChat("t"))
    // Paused, and then with a turn of unknown outcome: neither moves by itself.
    await model.connect(connection)
    model.state.chats[0].turnInFlightID = "lost"
    model.runs["t"] = ChatRunState(queuePaused: false)
    await model.connect(connection)
    #expect(model.isQueuePaused(threadID: "t") && model.queuePauseOwner(threadID: "t") == .appError)
    try await Task.sleep(for: .milliseconds(50))
    #expect(await agent.submitted.isEmpty && model.queuedMessages.count == 1)

    model.state.chats[0].turnInFlightID = nil
    model.releaseQueue("t")
    await model.connect(connection)
    #expect(try await eventually { await agent.submitted.count == 1 })
    #expect(model.queuedMessages.isEmpty)
}

@Test(.tags(.critical)) @MainActor func aConnectHeldBackByATurnRunsWhenTheTurnEnds() async throws {
    let (model, _, folder) = try waitingFixture(queue: [])
    defer { try? FileManager.default.removeItem(at: folder) }
    let connection = try #require(model.connectionOfChat("t"))
    model.runs["t"] = ChatRunState(running: true, turnID: "v1")
    await model.connect(connection)
    #expect(!model.agentState(connection).connected && model.pendingConnectIDs == [connection])
    model.finishActiveTurn(threadID: "t", turnID: "v1", status: .completed, hasError: false)
    #expect(try await eventually { model.agentState(connection).connected })
    #expect(model.pendingConnectIDs.isEmpty)
}

@Test @MainActor func aStuckQueueAlertsOncePerStretch() async throws {
    let (model, _, folder) = try waitingFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    model.queueWaitAlertDelay = .milliseconds(20)
    let title = QueueWaitReasonCode.agentOffline.localizedTitle()
    func alerts() -> Int { model.notices.count { $0.title == title } }
    model.releaseQueue("t")
    model.scheduleQueue(threadID: "t")
    #expect(try await eventually { alerts() == 1 })
    model.scheduleQueue(threadID: "t")
    try await Task.sleep(for: .milliseconds(80))
    #expect(alerts() == 1)
    let message = try #require(model.queuedMessages.first)
    model.clearQueue(threadID: "t")
    #expect(model.queuedMessages.isEmpty && model.queueWaitStates.isEmpty)
    model.state.queuedMessages = [message]
    model.scheduleQueue(threadID: "t")
    #expect(try await eventually { alerts() == 2 })
}

@Test @MainActor func retryingAnOfflineQueueConnectsAndSends() async throws {
    let (model, agent, folder) = try waitingFixture()
    defer { try? FileManager.default.removeItem(at: folder) }
    await model.retryQueue(threadID: "t")
    #expect(try await eventually { await agent.submitted.count == 1 })
    #expect(model.queuedMessages.isEmpty)
}

@Test(.tags(.critical)) @MainActor func aMissingWorktreeKeepsTheTextAndSendsNothing() async throws {
    let (model, agent, folder) = try waitingFixture(queue: ["First", "Second"])
    defer { try? FileManager.default.removeItem(at: folder) }
    await model.connect(try #require(model.connectionOfChat("t")))
    let gone = folder.appendingPathComponent("gone").path
    model.state.chats[0].worktree = ChatWorktree(path: gone, branch: nil)
    model.chatID = "t"
    model.resumeQueue(threadID: "t")
    #expect(try await eventually { model.chat("t")?.isWorktreeMissing == true })
    #expect(model.queuedMessages.isEmpty && model.draft == "First\n\nSecond" && model.lastDeliveryErrorCode["t"] == "worktreeMissing")
    model.draft = "Third"
    await model.send()
    await model.send()
    #expect(model.draft == "Third" && model.worktreeMissingClearedText["t"] == "First\n\nSecond\n\nThird")
    let project = try #require(model.state.projects.first)
    #expect(await model.sendOrQueue("Coordinator", project: project, threadID: "t", localID: "local-user:c", model: "", effort: "", origin: .coordinator) == .rejected)
    #expect(model.draft == "Third")
    #expect(await agent.submitted.isEmpty && model.chat("t")?.worktree?.path == gone)
    await model.flushPersist()
    #expect(try await model.store.load().worktreeMissingClearedText?["t"]?.hasPrefix("First\n\nSecond") == true)

    #expect(await model.startNewChatFromMissingWorktree("t", message: "Third").isAcceptedOrQueued)
    let started = try #require(model.state.chats.first { $0.id != "t" })
    #expect(started.worktree == nil && model.chat("t")?.worktree?.path == gone && model.worktreeMissingClearedText["t"] == nil)
    #expect(await agent.submitted.count == 1)

    await agent.setArchive { _ in .unavailable }
    #expect(await model.setChatArchived("t", archived: true) && model.isArchived("t"))
}
