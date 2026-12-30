import Foundation
import SQLite3
import Testing
import TestSupport
import AgentContract
@testable import AppCore
@_spi(NativeProtocol) @testable import CodexAdapter
@testable import AppUI

@Test func localHistoryRevisionsPreservePresentationAndLegacySnapshots() throws {
    let session = AgentSessionReference(connection: .originalCodex, nativeID: "native")
    var item = TranscriptItem(id: "reply", kind: "assistant", text: "Привет / Hello", phase: "final_answer",
                              timing: ResponseTiming(startedAt: nil, completedAt: Date(timeIntervalSince1970: 100)))
    item.turnID = "turn"
    let first = try LocalHistory.snapshot(conversation: ConversationID("app"), source: session, items: [item])
    let second = try LocalHistory.snapshot(conversation: ConversationID("app"), source: session, items: [item])
    #expect(first.revision == second.revision)
    #expect(LocalHistory.items(try JSONDecoder().decode(AgentTranscriptSnapshot.self, from: JSONEncoder().encode(first))) == [item])
    item.text += " changed"
    #expect(try LocalHistory.snapshot(conversation: ConversationID("app"), source: session, items: [item]).revision != first.revision)
    let legacy = try JSONDecoder().decode(AgentTranscriptItem.self, from: Data(#"{"id":"old","kind":"user","text":"Original"}"#.utf8))
    #expect(legacy.presentation == nil && legacy.text == "Original")
    for language in AppLanguage.allCases {
        #expect(!LocalHistory.notice(nil, language: language).isEmpty)
        #expect(!LocalHistory.notice(first, language: language).isEmpty)
    }
    #expect(LocalHistory.notice(first, language: .english).contains("incomplete"))
    #expect(LocalHistory.notice(first, language: .russian).contains("неполная"))
}

@Test func localHistoryDoesNotClaimUnknownOrActiveItemsAreComplete() throws {
    let variants = [
        #"{"id":"t","status":"completed","items":[{"id":"i","type":"futureTool"}]}"#,
        #"{"id":"t","status":"inProgress","items":[{"id":"i","type":"agentMessage","text":"Working"}]}"#,
        #"{"id":"t","status":"completed","items":[{"id":"i","type":"userMessage","content":[{"type":"image","url":"fixture"}]}]}"#,
        #"{"id":"t","status":"completed"}"#
    ]
    for json in variants {
        let turn = AgentHistoryTurn(try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)))
        #expect(!turn.isComplete)
        let snapshot = try LocalHistory.snapshot(conversation: ConversationID("app"),
            source: .init(connection: .originalCodex, nativeID: "native"), turns: [turn])
        #expect(snapshot.completeness == .partial)
    }
}

@Test @MainActor func itemEventsPersistWithoutSelectingOrResumingTheirChat() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let model = WorkspaceModel(store: store, summaryResources: nil)
    let chat = Chat(id: "background", projectID: UUID(), title: "Background", model: "fixture")
    model.state.chats = [chat]
    try await store.save(model.state)
    let source = try #require(chat.nativeSession)
    await model.receive(.init(session: source, payload: .item(.init(id: "a", kind: "assistant", text: "Saved in background"))))
    #expect(model.chatID == nil && model.items.isEmpty && model.pending.isEmpty)
    #expect(try await store.loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Saved in background"])
    let foreign = AgentSessionReference(connection: AgentConnectionID(agent: .claudeCode, id: UUID()), nativeID: source.nativeID)
    await model.receive(.init(session: foreign, payload: .item(.init(id: "a", kind: "assistant", text: "Wrong connection"))))
    #expect(try await store.loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Saved in background"])
}

@Test @MainActor func localHistorySurvivesUnavailableEngineAndRejectsLateBackfill() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: "/fixture")
    let session = AgentSessionReference(connection: AgentConnectionID(agent: .claudeCode, id: UUID()), nativeID: "native")
    let chat = Chat(session: session, projectID: project.id, title: "Saved", model: "unavailable")
    var state = SavedState(); state.projects = [project]; state.chats = [chat]
    try await store.save(state)
    let old = try LocalHistory.snapshot(conversation: ConversationID(chat.id), source: session,
        items: [TranscriptItem(id: "first", kind: "user", text: "Original")], capturedAt: Date(timeIntervalSince1970: 1))
    try await store.saveTranscript(old)
    try await store.recordTranscriptItem(TranscriptItem(id: "reply", kind: "assistant", text: "Saved answer"), conversationID: chat.id, source: session)
    try await store.saveTranscript(old)
    let model = WorkspaceModel(store: store, summaryResources: nil)
    model.state = try await store.load()
    await model.openChat(chat)
    #expect(model.items.map(\.text) == ["Original", "Saved answer"])
    #expect(model.localHistoryNotice != nil && !model.loadingChat)
    #expect(!model.canSend && model.queuePaused && model.pending.isEmpty)
    model.newChat()
    #expect(model.localHistoryNotice == nil && model.items.isEmpty)
}

@Test @MainActor func backgroundHistoryReadsOnlyAndPersistsUnselectedChats() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json,sys
    calls=[]
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method']; p=m.get('params',{}); result={}
        if method=='test/calls': result=calls
        else: calls.append(method)
        if method=='initialize': result={'userAgent':'codex/0.160.0 fixture'}
        if method=='thread/read': result={'thread':{'id':p['threadId'],'turns':[{'id':'t','status':'completed','items':[{'id':'a','type':'agentMessage','text':'Saved by backfill'}]}]}}
        print(json.dumps({'id':m['id'],'result':result}),flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let wire = CodexConnection()
    let integration = CodexIntegration(client: CodexClient(transport: wire))
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let model = WorkspaceModel(connection: integration, store: store, summaryResources: nil)
    _ = try await model.connection.start(.init(executable: executable, home: root))
    model.connected = true
    let project = Project(path: root.path)
    let chat = Chat(id: "old", projectID: project.id, title: "Saved", model: "fixture")
    var archived = Chat(id: "archived", projectID: project.id, title: "Archived", model: "fixture")
    archived.archived = true
    model.state.projects = [project]; model.state.chats = [chat, archived]
    try await store.save(model.state)
    await model.backfillHistory([chat, archived])
    #expect(model.chatID == nil && model.items.isEmpty)
    let snapshot = try #require(try await store.loadTranscript(conversationID: chat.id))
    #expect(snapshot.completeness == .complete && snapshot.items.map(\.text) == ["Saved by backfill"])
    // Archived chats are not read at connect: one history read, and no stored transcript for the archived one.
    #expect(try await store.loadTranscript(conversationID: archived.id) == nil)
    let calls = try await wire.request("test/calls").array.compactMap(\.string)
    #expect(calls == ["initialize", "thread/read"])
    await model.connection.stop(); model.connected = false
    await model.openChat(chat)
    #expect(model.items.map(\.text) == ["Saved by backfill"])
    #expect(model.localHistoryNotice != nil)
}

@Test @MainActor func remoteSnapshotReusesStoredHistoryUntilTranscriptChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: "/fixture")
    let session = AgentSessionReference(connection: AgentConnectionID(agent: .claudeCode, id: UUID()), nativeID: "native")
    let chat = Chat(session: session, projectID: project.id, title: "Remote", model: "model")
    var state = SavedState(); state.projects = [project]; state.chats = [chat]
    try await store.save(state)
    let first = try LocalHistory.snapshot(conversation: ConversationID(chat.id), source: session,
        items: [TranscriptItem(id: "first", kind: "user", text: "Hello")], capturedAt: Date(timeIntervalSince1970: 10))
    try await store.saveTranscript(first)
    let model = WorkspaceModel(store: store, summaryResources: nil)
    model.state = try await store.load()
    let projects: Set = [project.id.uuidString]
    #expect(await model.remoteSnapshot(projects: projects).chats.first?.messages.map(\.text) == ["Hello"])
    let revision = await store.transcriptRevision(conversationID: chat.id)
    // A stale snapshot is ignored by the store and must not invalidate cached history.
    try await store.saveTranscript(LocalHistory.snapshot(conversation: ConversationID(chat.id), source: session,
        items: [], capturedAt: Date(timeIntervalSince1970: 1)))
    #expect(await store.transcriptRevision(conversationID: chat.id) == revision)
    try await store.recordTranscriptItem(TranscriptItem(id: "reply", kind: "assistant", text: "Answer"), conversationID: chat.id, source: session)
    #expect(await store.transcriptRevision(conversationID: chat.id) == revision + 1)
    #expect(await model.remoteSnapshot(projects: projects).chats.first?.messages.map(\.text) == ["Hello", "Answer"])
}

@Test @MainActor func reopeningUnchangedIdleChatSkipsRedundantEngineHistoryAndResyncsAfterEvent() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json,sys
    calls=[]
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method']; p=m.get('params',{}); result={}
        if method=='test/calls': result=calls
        else: calls.append(method)
        if method=='initialize': result={'userAgent':'codex/0.160.0 fixture'}
        if method=='thread/read': result={'thread':{'id':p['threadId'],'turns':[{'id':'t','status':'completed','items':[{'id':'a','type':'agentMessage','text':'Synced answer'}]}]}}
        print(json.dumps({'id':m['id'],'result':result}),flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let wire = CodexConnection()
    let integration = CodexIntegration(client: CodexClient(transport: wire))
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let model = WorkspaceModel(connection: integration, store: store, summaryResources: nil)
    _ = try await model.connection.start(.init(executable: executable, home: root))
    model.connected = true
    let project = Project(path: root.path)
    let chat = Chat(id: "warm", projectID: project.id, title: "Warm", model: "fixture")
    model.state.projects = [project]; model.state.chats = [chat]
    try await store.save(model.state)

    // First open reads engine history once.
    await model.openChat(chat)
    #expect(model.items.map(\.text) == ["Synced answer"])
    #expect(model.localHistoryNotice == nil)
    var reads = try await wire.request("test/calls").array.compactMap(\.string).filter { $0 == "thread/read" }
    #expect(reads.count == 1)

    // Switching away and back to the unchanged idle chat reuses the warm cache and skips engine history.
    model.newChat()
    await model.openChat(chat)
    #expect(model.items.map(\.text) == ["Synced answer"])
    #expect(!model.loadingChat)
    reads = try await wire.request("test/calls").array.compactMap(\.string).filter { $0 == "thread/read" }
    #expect(reads.count == 1)

    // Receiving a new event invalidates the sync mark, so the next open refreshes from the engine.
    let source = try #require(chat.nativeSession)
    await model.receive(.init(session: source, payload: .item(.init(id: "b", kind: "assistant", text: "New item"))))
    model.newChat()
    await model.openChat(chat)
    reads = try await wire.request("test/calls").array.compactMap(\.string).filter { $0 == "thread/read" }
    #expect(reads.count == 2)
    await model.connection.stop()
}

@Test func saveTimingWritesRawRowAndRoundTripsLegacyAndSplitTurnChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("timing-2c-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let dbURL = root.appendingPathComponent("metadata.sqlite")
    let store = AppStore(file: dbURL)

    let splitChanges = TurnChanges(repository: "/repo", start: "aaa", end: "bbb", files: 1, added: 4, removed: 1)
    let legacyChanges = TurnChanges(repository: "/repo", start: "ccc", end: "ddd", files: 1, added: 10, removed: 0)

    // 1. Split turn: timing saved without changes, then turnChanges saved separately, then timing re-saved with merged changes.
    let splitTiming = ResponseTiming(startedAt: Date(timeIntervalSince1970: 100), completedAt: Date(timeIntervalSince1970: 105), tokens: nil)
    try await store.saveTiming(threadID: "t1", turnID: "split-turn", timing: splitTiming)
    try await store.saveTurnChanges(threadID: "t1", turnID: "split-turn", changes: splitChanges)
    var loaded = try await store.loadTimings(threadID: "t1")
    #expect(loaded["split-turn"]?.changes == splitChanges)

    // Re-saving the loaded timing (as late token updates do) must NOT duplicate split turnChanges into raw `timing:t1`.
    var updated = try #require(loaded["split-turn"])
    updated.tokens = ResponseTokens(counts: TokenCounters(input: 100, cached: 20, output: 50), isPartial: false)
    try await store.saveTiming(threadID: "t1", turnID: "split-turn", timing: updated)

    // 2. Legacy turn: changes embedded in timing without a split `turnChanges:t1` entry must round-trip intact.
    var legacyTiming = ResponseTiming(startedAt: Date(timeIntervalSince1970: 200), completedAt: Date(timeIntervalSince1970: 210), tokens: nil)
    legacyTiming.changes = legacyChanges
    try await store.saveTiming(threadID: "t1", turnID: "legacy-turn", timing: legacyTiming)

    // Verify both round-trip through loadTimings.
    loaded = try await store.loadTimings(threadID: "t1")
    #expect(loaded["split-turn"]?.changes == splitChanges)
    #expect(loaded["split-turn"]?.tokens?.counts.output == 50)
    #expect(loaded["legacy-turn"]?.changes == legacyChanges)

    // Inspect raw `timing:t1` row in SQLite: split-turn has nil changes, legacy-turn preserves its embedded changes.
    var db: OpaquePointer?
    #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    var stmt: OpaquePointer?
    #expect(sqlite3_prepare_v2(db, "SELECT value FROM state WHERE key = 'timing:t1'", -1, &stmt, nil) == SQLITE_OK)
    defer { sqlite3_finalize(stmt) }
    #expect(sqlite3_step(stmt) == SQLITE_ROW)
    let rawData = Data(bytes: try #require(sqlite3_column_blob(stmt, 0)), count: Int(sqlite3_column_bytes(stmt, 0)))
    let rawTimings = try JSONDecoder().decode([String: ResponseTiming].self, from: rawData)
    #expect(rawTimings["split-turn"]?.changes == nil)
    #expect(rawTimings["legacy-turn"]?.changes == legacyChanges)
}

@Test @MainActor func saveUsageGateSkipsUnchangedSnapshot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("usage-gate-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let model = WorkspaceModel(store: store, summaryResources: nil, jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let project = Project(path: root.path)
    let chat = Chat(session: .init(connection: .originalCodex, nativeID: "u-1"), projectID: project.id, title: "Usage", model: "m")
    var saved = SavedState(); saved.projects = [project]; saved.chats = [chat]
    model.state = saved
    let source = try #require(chat.nativeSession)
    let snap = UsageSnapshot(last: 700, window: 128_000, input: 500, cached: 100, output: 200, measuredAt: Date(timeIntervalSince1970: 1_700_000_000))

    await model.receive(.init(session: source, payload: .usage(turn: nil, total: nil, snapshot: snap)))
    await store.flushUsage()
    let writesAfterFirst = await store.usageWriteCount
    #expect(writesAfterFirst == 1)

    // Identical usage snapshot is gated on WorkspaceModel and triggers zero additional AppStore writes.
    await model.receive(.init(session: source, payload: .usage(turn: nil, total: nil, snapshot: snap)))
    await store.flushUsage()
    #expect(await store.usageWriteCount == writesAfterFirst)
    await model.shutdown()
}

@Test func transcriptTimestampsSurviveMergeHistoryReloadAndBlobDecode() throws {
    let t0 = Date(timeIntervalSince1970: 1_767_000_000)
    let t1 = t0.addingTimeInterval(12)
    let t2 = t0.addingTimeInterval(45)
    let t3 = t0.addingTimeInterval(90)

    // Merging preserves earliest createdAt on local-user replacement and same-id updates.
    var items: [TranscriptItem] = [
        TranscriptItem(id: "local-user:1", kind: "user", text: "Deploy fix", createdAt: t0)
    ]
    var echoed = TranscriptItem(id: "u-1", kind: "user", text: "Deploy fix", createdAt: t1)
    echoed.turnID = "turn-1"
    TranscriptItem.merge(echoed, into: &items)
    #expect(items.count == 1)
    #expect(items[0].id == "u-1")
    #expect(items[0].createdAt == t0)

    var stage1 = TranscriptItem(id: "a-stage-1", kind: "assistant", text: "Checking build", createdAt: t1)
    stage1.turnID = "turn-1"
    var stage2 = TranscriptItem(id: "a-stage-2", kind: "assistant", text: "Running tests", createdAt: t2)
    stage2.turnID = "turn-1"
    var finalReply = TranscriptItem(id: "a-final", kind: "assistant", text: "Done",
                                    timing: ResponseTiming(startedAt: t0, completedAt: t3), createdAt: t3)
    finalReply.turnID = "turn-1"
    items.append(contentsOf: [stage1, stage2, finalReply])

    // Reloading from engine history (which has no createdAt) carries every message's timestamp from previous items.
    let engineTurn = AgentHistoryTurn(
        id: "turn-1",
        items: [
            TranscriptItem(id: "u-1", kind: "user", text: "Deploy fix"),
            TranscriptItem(id: "a-stage-1", kind: "assistant", text: "Checking build"),
            TranscriptItem(id: "a-stage-2", kind: "assistant", text: "Running tests"),
            TranscriptItem(id: "a-final", kind: "assistant", text: "Done"),
        ],
        startedAt: nil, completedAt: nil, duration: nil, isComplete: true
    )
    let carried = LocalHistory.applyTimestamps(to: [engineTurn], previous: items, timings: ["turn-1": ResponseTiming(startedAt: t0, completedAt: t3)])
    #expect(carried[0].items.map(\.createdAt) == [t0, t1, t2, t3])

    // Lightweight blob decoding preserves createdAt and timing for non-open chats.
    let source = AgentSessionReference(connection: .originalCodex, nativeID: "ts-1")
    let (snapshot, itemsJSON) = try LocalHistory.snapshotWithItemsJSON(conversation: ConversationID("chat-ts"), source: source, items: items)
    let blob = try LocalHistory.encodeSnapshot(snapshot, itemsJSON: itemsJSON)
    let decoded = try #require(LocalHistory.recentMessagesAndPlan(from: blob, conversationID: "chat-ts", limit: 20))
    #expect(decoded.messages.map(\.createdAt) == [t0, t1, t2, t3])
    #expect(decoded.messages.last?.timing?.completedAt == t3)
}
