import Foundation
import Testing
import TestSupport
import CSQLite
import AgentContract
@testable import ContextCore

private func withRawDatabase<T>(_ file: URL, _ body: (OpaquePointer) throws -> T) throws -> T {
    var handle: OpaquePointer?
    #expect(sqlite3_open(file.path, &handle) == SQLITE_OK)
    let db = try #require(handle)
    defer { sqlite3_close(db) }
    return try body(db)
}
private func rawText(_ db: OpaquePointer, _ sql: String) throws -> String? {
    var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
    #expect(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
    guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
    return String(cString: text)
}
private func rawBlob(_ db: OpaquePointer, _ key: String) throws -> Data? {
    var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
    #expect(sqlite3_prepare_v2(db, "SELECT value FROM state WHERE key=?", -1, &statement, nil) == SQLITE_OK)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    _ = key.withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) }
    guard sqlite3_step(statement) == SQLITE_ROW, let pointer = sqlite3_column_blob(statement, 0) else { return nil }
    return Data(bytes: pointer, count: Int(sqlite3_column_bytes(statement, 0)))
}
private func temporaryStoreFile() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("metadata.sqlite")
}
private func savedChat(_ store: AppStore, id: String = "chat") async throws -> (Chat, AgentSessionReference) {
    let chat = Chat(id: id, projectID: UUID(), title: "Title", model: "model")
    var state = try await store.load(); state.chats.append(chat)
    try await store.save(state)
    return (chat, try #require(chat.nativeSession))
}

@Test(.tags(.critical)) func recordedItemsAreReadableBeforeTheFlushAndByAnotherInstanceAfterIt() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    // The default first delay (1 s) with a 1 s interval: the scheduled flush below waits about 1 s instead of 10 s.
    let store = AppStore(file: file, flushDelay: .seconds(1), flushInterval: .seconds(1))
    let (chat, source) = try await savedChat(store)
    try await store.recordTranscriptItem(TranscriptItem(id: "a", kind: "user", text: "Hello"), conversationID: chat.id, source: source)
    try await store.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "Answer"), conversationID: chat.id, source: source)
    // (b) The recording instance serves the merged items at once; the blob is not on disk yet.
    #expect(try await store.loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Hello", "Answer"])
    #expect(try withRawDatabase(file) { try rawBlob($0, "transcript:" + chat.id) } == nil)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id) == nil)
    #expect(await store.transcriptWriteCount == 0)
    // (a) One write covers both items; a fresh instance reads the same snapshot.
    await store.flushTranscripts()
    #expect(await store.transcriptWriteCount == 1)
    let restored = try #require(try await AppStore(file: file).loadTranscript(conversationID: chat.id))
    #expect(restored.items.map(\.text) == ["Hello", "Answer"] && restored.completeness == .partial)
    #expect(try await store.loadTranscript(conversationID: chat.id) == restored)
    #expect(try withRawDatabase(file) { try rawBlob($0, "transcript-revision:" + chat.id) } != nil)
    // The scheduled flush writes without an explicit call (`flushInterval` after the previous write; a loaded test run
    // may delay the task).
    try await store.recordTranscriptItem(TranscriptItem(id: "c", kind: "assistant", text: "Later"), conversationID: chat.id, source: source)
    let deadline = Date().addingTimeInterval(25)
    while await store.transcriptWriteCount < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(100)) }
    #expect(await store.transcriptWriteCount == 2)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Hello", "Answer", "Later"])
}

@Test func recordingChatsAreWrittenAtMostOncePerIntervalAndAtOnceOnRequest() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .milliseconds(50), flushInterval: .seconds(30))
    let (chat, source) = try await savedChat(store)
    func waitForWrites(_ count: Int) async throws {
        let deadline = Date().addingTimeInterval(15)
        while await store.transcriptWriteCount < count, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    }
    // The first item into a clean chat is written after the short delay.
    try await store.recordTranscriptItem(TranscriptItem(id: "a", kind: "user", text: "Hello"), conversationID: chat.id, source: source)
    try await waitForWrites(1)
    #expect(await store.transcriptWriteCount == 1)
    // Further items wait for the interval (a cap from the previous write, not reset per item).
    for index in 0..<5 {
        try await store.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "Part \(index)"), conversationID: chat.id, source: source)
        try await Task.sleep(for: .milliseconds(60))
    }
    #expect(await store.transcriptWriteCount == 1)
    #expect(try await store.loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Hello", "Part 4"])
    // A chat switch writes the pending items at once; a second request has nothing left to write.
    await store.flushTranscript(conversationID: chat.id)
    await store.flushTranscript(conversationID: chat.id)
    #expect(await store.transcriptWriteCount == 2)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Hello", "Part 4"])
    // A repeated identical item changes nothing: no revision bump, no pending write.
    let revision = await store.transcriptRevision(conversationID: chat.id)
    try await store.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "Part 4"), conversationID: chat.id, source: source)
    #expect(await store.transcriptRevision(conversationID: chat.id) == revision)
    await store.flushTranscripts()
    #expect(await store.transcriptWriteCount == 2)
    // Quit flushes whatever is still pending, inside the interval.
    try await store.recordTranscriptItem(TranscriptItem(id: "c", kind: "assistant", text: "Last"), conversationID: chat.id, source: source)
    await store.flushTranscripts()
    #expect(await store.transcriptWriteCount == 3)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Hello", "Part 4", "Last"])
}

@Test func aFinishedTurnCostsOneWriteWhetherOrNotItsHistoryRefreshSaves() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let (chat, source) = try await savedChat(store)
    // Refresh saved: the engine's history replaces the pending items, and the turn-end flush has nothing left.
    try await store.recordTranscriptItem(TranscriptItem(id: "a", kind: "assistant", text: "Live"), conversationID: chat.id, source: source)
    let history = try LocalHistory.snapshot(conversation: chat.conversationID, source: source,
                                            items: [TranscriptItem(id: "a", kind: "assistant", text: "Final")], capturedAt: Date())
    try await store.saveTranscript(history)
    await store.flushTranscript(conversationID: chat.id)
    #expect(await store.transcriptWriteCount == 1)
    // Refresh skipped (busy, scheduled record) or failed: the turn-end flush writes the pending items at once.
    try await store.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "Next"), conversationID: chat.id, source: source)
    await store.flushTranscript(conversationID: chat.id)
    #expect(await store.transcriptWriteCount == 2)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Final", "Next"])
}

@Test(.tags(.critical)) func archivingWritesTheChatsPendingItems() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let (chat, source) = try await savedChat(store)
    let (other, otherSource) = try await savedChat(store, id: "other")
    try await store.recordTranscriptItem(TranscriptItem(id: "a", kind: "assistant", text: "Archived"), conversationID: chat.id, source: source)
    try await store.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "Open"), conversationID: other.id, source: otherSource)
    var state = try await store.load()
    state.chats[try #require(state.chats.firstIndex { $0.id == chat.id })].archived = true
    try await store.saveArchivingChat(state, summary: nil)
    #expect(await store.transcriptWriteCount == 1)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Archived"])
    #expect(try await AppStore(file: file).loadTranscript(conversationID: other.id) == nil)
}

@Test func identicalTranscriptSavesDoNotRewriteTheBlob() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file)
    let (chat, source) = try await savedChat(store)
    let items = [TranscriptItem(id: "a", kind: "user", text: "Hello"), TranscriptItem(id: "b", kind: "assistant", text: "Answer")]
    let first = try LocalHistory.snapshot(conversation: chat.conversationID, source: source, items: items, capturedAt: Date(timeIntervalSince1970: 100))
    try await store.saveTranscript(first)
    #expect(await store.transcriptWriteCount == 1)
    let blob = try #require(try withRawDatabase(file) { try rawBlob($0, "transcript:" + chat.id) })
    let identical = try LocalHistory.snapshot(conversation: chat.conversationID, source: source, items: items, capturedAt: Date(timeIntervalSince1970: 200))
    try await store.saveTranscript(identical)
    #expect(await store.transcriptWriteCount == 1)
    #expect(try withRawDatabase(file) { try rawBlob($0, "transcript:" + chat.id) } == blob)
    // A fresh instance without a cache skips the identical write too, without decoding the blob.
    let other = AppStore(file: file)
    try await other.saveTranscript(identical)
    #expect(await other.transcriptWriteCount == 0)
    // The later capture still protects against a backfill from between the two captures.
    let late = try LocalHistory.snapshot(conversation: chat.conversationID, source: source, items: [items[0]], capturedAt: Date(timeIntervalSince1970: 150))
    try await other.saveTranscript(late)
    #expect(await other.transcriptWriteCount == 0)
    #expect(try await other.loadTranscript(conversationID: chat.id)?.items.count == 2)
    // Same items with a different completeness is a real change.
    let complete = try LocalHistory.snapshot(conversation: chat.conversationID, source: source, items: items, completeness: .complete, capturedAt: Date(timeIntervalSince1970: 300))
    try await store.saveTranscript(complete)
    #expect(await store.transcriptWriteCount == 2)
    #expect(try withRawDatabase(file) { try rawBlob($0, "transcript:" + chat.id) } != blob)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id)?.completeness == .complete)
}

@Test(.tags(.critical)) func storeUsesWriteAheadLoggingAndOneConnection() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file)
    _ = try await savedChat(store)
    #expect(try withRawDatabase(file) { try rawText($0, "PRAGMA journal_mode") } == "wal")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.deletingLastPathComponent().path)
    #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
    // Repeated calls reuse the connection: the app state is served from the cache and identical saves are skipped.
    for _ in 0..<3 { _ = try await store.load() }
    try await store.save(try await store.load())
    #expect(try await store.load().chats.map(\.id) == ["chat"])
}

@Test(.tags(.critical)) func cachedStateFollowsCommitsFromOtherConnections() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let first = AppStore(file: file), second = AppStore(file: file)
    let (chat, source) = try await savedChat(first)
    #expect(try await second.load().chats.map(\.id) == [chat.id])
    let (other, _) = try await savedChat(second, id: "other")
    #expect(try await first.load().chats.map(\.id) == [chat.id, other.id])
    // The identity check uses fresh state after the other instance deleted the chat.
    var state = try await second.load(); state.chats.removeAll { $0.id == chat.id }
    try await second.saveDeletingChat(state, threadID: chat.id)
    await #expect(throws: ClientFailure.self) {
        try await first.recordTranscriptItem(TranscriptItem(id: "a", kind: "user", text: "Gone"), conversationID: chat.id, source: source)
    }
    #expect(try await first.load().chats.map(\.id) == [other.id])
}

@Test(.tags(.critical)) func fullSnapshotsAndDeletionsSupersedePendingItems() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file)
    let (chat, source) = try await savedChat(store)
    try await store.recordTranscriptItem(TranscriptItem(id: "a", kind: "assistant", text: "Pending"), conversationID: chat.id, source: source)
    let revision = await store.transcriptRevision(conversationID: chat.id)
    let full = try LocalHistory.snapshot(conversation: chat.conversationID, source: source,
        items: [TranscriptItem(id: "u", kind: "user", text: "From history")], completeness: .complete, capturedAt: Date().addingTimeInterval(1))
    try await store.saveTranscript(full)
    #expect(await store.transcriptRevision(conversationID: chat.id) == revision + 1)
    #expect(try await store.loadTranscript(conversationID: chat.id) == full)
    await store.flushTranscripts()
    #expect(await store.transcriptWriteCount == 1)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id) == full)
    // Items recorded for a chat that is then deleted never reach the file.
    let (second, secondSource) = try await savedChat(store, id: "second")
    try await store.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "Dropped"), conversationID: second.id, source: secondSource)
    var state = try await store.load(); state.chats.removeAll { $0.id == second.id }
    try await store.saveDeletingChat(state, threadID: second.id)
    await store.flushTranscripts()
    #expect(await store.transcriptWriteCount == 1)
    #expect(try await store.loadTranscript(conversationID: second.id) == nil)
    #expect(try withRawDatabase(file) { try rawBlob($0, "transcript:" + second.id) } == nil)
    // Blobs handed to the search index include pending items.
    let (third, thirdSource) = try await savedChat(store, id: "third")
    try await store.recordTranscriptItem(TranscriptItem(id: "c", kind: "assistant", text: "Indexed"), conversationID: third.id, source: thirdSource)
    let blobs = try await store.transcriptBlobs(conversationIDs: [third.id])
    let indexed = try JSONDecoder().decode(AgentTranscriptSnapshot.self, from: try #require(blobs[third.id]))
    #expect(indexed.items.map(\.text) == ["Indexed"])
    #expect(await store.transcriptWriteCount == 2)
}

@Test(.tags(.critical)) func transcriptCacheEvictsLeastRecentlyUsedEntriesAfterWritingPendingItems() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file)
    var sources: [String: AgentSessionReference] = [:]
    for index in 0..<6 {
        let (chat, source) = try await savedChat(store, id: "chat-\(index)")
        sources[chat.id] = source
    }
    for (id, source) in sources.sorted(by: { $0.key < $1.key }) {
        try await store.recordTranscriptItem(TranscriptItem(id: "a", kind: "assistant", text: "Text " + id), conversationID: id, source: source)
    }
    // Two entries left the cache of four; their pending items were written on eviction.
    #expect(await store.transcriptWriteCount == 2)
    let reader = AppStore(file: file)
    #expect(try await reader.loadTranscript(conversationID: "chat-0")?.items.map(\.text) == ["Text chat-0"])
    #expect(try await reader.loadTranscript(conversationID: "chat-1")?.items.map(\.text) == ["Text chat-1"])
    #expect(try await reader.loadTranscript(conversationID: "chat-5") == nil)
    for id in sources.keys {
        #expect(try await store.loadTranscript(conversationID: id)?.items.map(\.text) == ["Text " + id])
    }
    await store.flushTranscripts()
    #expect(await store.transcriptWriteCount == 6)
    for id in sources.keys {
        #expect(try await AppStore(file: file).loadTranscript(conversationID: id)?.items.map(\.text) == ["Text " + id])
    }
}

@Test(.tags(.critical)) func memoryPressureReleasesCachedTranscriptsButKeepsTheOpenChatAndPendingItems() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    var sources: [String: AgentSessionReference] = [:]
    for index in 0..<3 {
        let (chat, source) = try await savedChat(store, id: "chat-\(index)")
        sources[chat.id] = source
        try await store.saveTranscript(LocalHistory.snapshot(conversation: chat.conversationID, source: source,
            items: [TranscriptItem(id: "a", kind: "user", text: "Stored " + chat.id)]))
    }
    try await store.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "Pending"), conversationID: "chat-2",
                                         source: try #require(sources["chat-2"]))
    #expect(await store.cachedTranscriptCount == 3)
    await store.releaseCachedTranscripts(keeping: "chat-0")
    // chat-1 is dropped; the open chat and the chat with a pending item stay.
    #expect(await store.cachedTranscriptCount == 2)
    #expect(try await store.loadTranscript(conversationID: "chat-1")?.items.map(\.text) == ["Stored chat-1"])
    #expect(try await store.loadTranscript(conversationID: "chat-2")?.items.map(\.text) == ["Stored chat-2", "Pending"])
    await store.flushTranscripts()
    #expect(try await AppStore(file: file).loadTranscript(conversationID: "chat-2")?.items.map(\.text) == ["Stored chat-2", "Pending"])
}

@Test func decodedTranscriptsShareEqualTextsWithoutChangingTheirValue() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let (chat, source) = try await savedChat(store)
    var tool = TranscriptItem(id: "t", kind: "activity", text: "Bash ls"); tool.exitCode = 0
    let snapshot = try LocalHistory.snapshot(conversation: chat.conversationID, source: source,
        items: [TranscriptItem(id: "u", kind: "user", text: "Question"), tool, TranscriptItem(id: "a", kind: "assistant", text: "Answer")])
    // Sorted keys: the encoder's key order is not stable between calls.
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    let data = try encoder.encode(snapshot)
    let shared = AppStore.sharingTexts(try JSONDecoder().decode(AgentTranscriptSnapshot.self, from: data))
    #expect(shared == snapshot)
    #expect(try encoder.encode(shared) == data)
    // A fresh instance decodes the stored blob, serves it unchanged and records into it after a write dropped the item list.
    try await store.saveTranscript(snapshot)
    let reader = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    #expect(try await reader.loadTranscript(conversationID: chat.id) == snapshot)
    try await reader.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "More"), conversationID: chat.id, source: source)
    await reader.flushTranscripts()
    try await reader.recordTranscriptItem(TranscriptItem(id: "c", kind: "assistant", text: "Last"), conversationID: chat.id, source: source)
    await reader.flushTranscripts()
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id)?.items.map(\.text) == ["Question", "Bash ls", "Answer", "More", "Last"])
}

@Test func recentMessagesMatchTheFullTranscriptWithoutCachingIt() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let (chat, source) = try await savedChat(store)
    var items: [TranscriptItem] = []
    for index in 0..<30 {
        items.append(TranscriptItem(id: "u\(index)", kind: "user", text: "Question \(index)"))
        items.append(TranscriptItem(id: "t\(index)", kind: "activity", text: "Bash ls \(index)"))
        items.append(TranscriptItem(id: "a\(index)", kind: "assistant", text: "Answer \(index)"))
    }
    try await store.saveTranscript(LocalHistory.snapshot(conversation: chat.conversationID, source: source, items: items))
    func expected(_ store: AppStore) async throws -> [TranscriptItem] {
        let full = try await store.loadTranscript(conversationID: chat.id).map(LocalHistory.items) ?? []
        return Array(full.filter { ["user", "assistant"].contains($0.kind) }.suffix(20)).map {
            var item = TranscriptItem(id: $0.id, kind: $0.kind, text: ""); item.text = $0.text; return item
        }
    }
    // From the cache, including a pending item.
    try await store.recordTranscriptItem(TranscriptItem(id: "late", kind: "assistant", text: "Late"), conversationID: chat.id, source: source)
    let cached = try await store.recentMessages(conversationID: chat.id, limit: 20)
    let fromStore = try await expected(store)
    #expect(cached.count == 20 && cached.last?.text == "Late" && cached == fromStore)
    await store.flushTranscripts()
    // From the file: the same messages, and the transcript is not cached.
    let reader = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let light = try await reader.recentMessages(conversationID: chat.id, limit: 20)
    #expect(await reader.cachedTranscriptCount == 0)
    #expect(light == cached)
    let fromReader = try await expected(reader)
    #expect(light == fromReader)
    #expect(try await reader.recentMessages(conversationID: "missing", limit: 20).isEmpty)
}

@Test func usageRowsAreCoalescedAndWrittenOnFlush() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30), usageDelay: .milliseconds(200))
    _ = try await savedChat(store)
    // A streaming turn reports usage many times: one transaction after the delay carries the last value of each chat.
    let began = ContinuousClock.now
    for index in 0..<20 {
        try await store.saveUsage(threadID: "a", snapshot: UsageSnapshot(output: index, measuredAt: Date(timeIntervalSince1970: Double(index))))
        try await store.saveUsage(threadID: "b", snapshot: UsageSnapshot(output: -index, measuredAt: Date(timeIntervalSince1970: Double(index))))
    }
    let early = await store.usageWriteCount
    // On a loaded Mac the 40 reports can take longer than the delay; then the rows are split over more writes, and the
    // exact count is checked only for a run that reported everything within the delay.
    let reportedInTime = ContinuousClock.now - began < .milliseconds(200)
    if reportedInTime { #expect(early == 0) }
    // The scheduled write happens without an explicit call.
    let deadline = Date().addingTimeInterval(15)
    while await store.usageWriteCount < 1, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(await store.usageWriteCount >= 1)
    await store.flushUsage()
    let writes = await store.usageWriteCount
    if reportedInTime { #expect(writes == 1) }
    let written = try await AppStore(file: file).loadUsage()
    #expect(written["a"]?.output == 19 && written["b"]?.output == -19)
    // A report identical to the written row is not written again.
    try await store.saveUsage(threadID: "a", snapshot: UsageSnapshot(output: 19, measuredAt: Date(timeIntervalSince1970: 19)))
    await store.flushUsage()
    #expect(await store.usageWriteCount == writes)
    // Quit (flushTranscripts) writes what is pending without waiting for the delay.
    try await store.saveUsage(threadID: "a", snapshot: UsageSnapshot(output: 20, measuredAt: Date(timeIntervalSince1970: 20)))
    await store.flushTranscripts()
    #expect(await store.usageWriteCount == writes + 1)
    #expect(try await AppStore(file: file).loadUsage()["a"]?.output == 20)
}

@Test func usageAndArchiveSummaryLoadsUsePrimaryKeyIndexRangeScan() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    _ = try await savedChat(store, id: "c1")
    try await store.saveUsage(threadID: "c1", snapshot: UsageSnapshot(output: 7, measuredAt: Date(timeIntervalSince1970: 7)))
    await store.flushUsage()
    var summary = ArchiveSummaryRecord(threadID: "c1", projectID: UUID())
    summary.status = .ready
    try await store.saveArchiveSummary(summary)
    #expect(try await store.loadUsage()["c1"]?.output == 7)
    #expect(try await store.loadArchiveSummaries()["c1"]?.status == .ready)
    let plans = try withRawDatabase(file) { db -> [String] in
        var result: [String] = []
        for sql in [
            "EXPLAIN QUERY PLAN SELECT value FROM state WHERE key >= 'archiveSummary:' AND key < 'archiveSummary;'",
            "EXPLAIN QUERY PLAN SELECT key,value FROM state WHERE key >= 'usage:' AND key < 'usage;'",
        ] {
            var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
            #expect(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
            while sqlite3_step(statement) == SQLITE_ROW {
                if let detail = sqlite3_column_text(statement, 3) { result.append(String(cString: detail)) }
            }
        }
        return result
    }
    #expect(plans.count == 2)
    #expect(plans.allSatisfy { $0.contains("SEARCH state USING") && !$0.contains("SCAN state") })
}

@Test(.tags(.critical)) func legacyHandoffAndPortableRoutineRowsSurviveLoadAndDecodeCompat() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let project = Project(path: "/tmp/p")
    let origin = HandoffProvenance(conversation: ConversationID("src"),
                                   session: .init(connection: .originalCodex, nativeID: "src-native"),
                                   revision: "r1", capturedAt: Date(timeIntervalSince1970: 1_700_000_000))
    var chat = Chat(id: "h1", projectID: project.id, title: "T", model: "model")
    chat.handoffOrigin = origin
    var state = SavedState(); state.projects = [project]; state.chats = [chat]
    try await store.save(state)

    // Existing legacy `handoff:*` and `portableRoutines:v1` rows remain intact in SQLite for safe downgrade.
    var db: OpaquePointer?
    #expect(sqlite3_open(file.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let insertSQL = "INSERT OR REPLACE INTO state(key, value) VALUES (?, ?)"
    var stmt: OpaquePointer?
    #expect(sqlite3_prepare_v2(db, insertSQL, -1, &stmt, nil) == SQLITE_OK)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    for (key, payload) in [("handoff:" + origin.id.uuidString, #"{"version":1,"goal":"Legacy"}"#),
                           ("portableRoutines:v1", #"[{"id":"00000000-0000-0000-0000-000000000001","name":"Legacy"}]"#)] {
        sqlite3_reset(stmt); sqlite3_clear_bindings(stmt)
        _ = key.withCString { sqlite3_bind_text(stmt, 1, $0, -1, transient) }
        let bytes = Array(payload.utf8)
        _ = sqlite3_bind_blob(stmt, 2, bytes, Int32(bytes.count), transient)
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
    }
    sqlite3_finalize(stmt)

    let loaded = try await store.load()
    #expect(loaded.chats.first?.handoffOrigin == origin)

    // Legacy `ManagedJob.routine` JSON decodes and round-trips losslessly.
    let jobJSON = #"{"id":"11111111-1111-1111-1111-111111111111","name":"Legacy","prompt":"Do work","engine":"codex","model":"m","effort":"medium","route":"direct","schedule":{"rule":"FREQ=HOURLY;INTERVAL=1","timeZone":"UTC"},"enabled":false,"sourceDisabled":false,"routine":{"definition":{"name":"Old"},"input":"x","language":"en"}}"#
    let decodedJob = try JSONDecoder().decode(ManagedJob.self, from: Data(jobJSON.utf8))
    #expect(decodedJob.routine?["definition"]["name"].string == "Old")
    let reencoded = try JSONDecoder().decode(ManagedJob.self, from: JSONEncoder().encode(decodedJob))
    #expect(reencoded.routine == decodedJob.routine)
}

@Test(.tags(.critical)) func appStoreAppliesConfiguredPragmasAndLeavesNoOpenTransactions() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30), checkpointInterval: .milliseconds(50))
    let (chat, source) = try await savedChat(store, id: "pragma-chat")

    // In-process PRAGMA read-back on the live writer connection.
    #expect(try await store.pragmaText("journal_mode")?.lowercased() == "wal")
    #expect(try await store.pragmaText("synchronous") == "1")
    #expect(try await store.pragmaText("temp_store") == "2")
    #expect(try await store.pragmaText("cache_size") == "-16000")
    #expect(try await store.pragmaText("journal_size_limit") == "33554432")
    #expect(try await store.pragmaText("wal_autocheckpoint") == "1000")
    #expect(try await store.pragmaText("checkpoint_fullfsync") == "0")
    #expect(try await store.pragmaText("mmap_size") == "0")

    // Cached statements leave zero open transactions after every operation.
    try await store.recordTranscriptItem(TranscriptItem(id: "m1", kind: "user", text: "Hello PRAGMA"), conversationID: chat.id, source: source)
    #expect(try await store.hasOpenTransaction() == false)
    await store.flushTranscripts()
    #expect(try await store.hasOpenTransaction() == false)
    _ = try await store.loadTranscript(conversationID: chat.id)
    #expect(try await store.hasOpenTransaction() == false)
    _ = try await store.recentMessages(conversationID: chat.id, limit: 10)
    #expect(try await store.hasOpenTransaction() == false)
    _ = try await store.loadUsage()
    #expect(try await store.hasOpenTransaction() == false)
    _ = try await store.loadArchiveSummaries()
    #expect(try await store.hasOpenTransaction() == false)

    // Periodic passive WAL checkpoint fires after dirty writes.
    var state = try await store.load()
    state.chats[0].title = "Updated Title"
    try await store.save(state)
    let before = await store.checkpointCount
    let deadline = Date().addingTimeInterval(5)
    while await store.checkpointCount <= before, Date() < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(await store.checkpointCount > before)
}

@Test func cachedDataVersionDetectsExternalCommitsAndSingleEncodeMatchesRevision() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let first = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let second = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let (chat, source) = try await savedChat(first, id: "shared-chat")

    // External writer updates app state; first instance's cached PRAGMA data_version invalidates chatMeta/app caches.
    var state = try await second.load()
    state.chats[0].archived = true
    try await second.save(state)
    let reloaded = try await first.load()
    #expect(reloaded.chats.first?.isArchived == true)

    // Single-encode itemsJSON splice produces byte-identical revision and exact round-trip.
    let items = [
        TranscriptItem(id: "u1", kind: "user", text: "Привет, мир"),
        TranscriptItem(id: "a1", kind: "assistant", text: "Hello, world", phase: "final_answer",
                       timing: ResponseTiming(startedAt: nil, completedAt: Date(timeIntervalSince1970: 1_700_000_000)))
    ]
    let capturedAt = Date(timeIntervalSince1970: 1_700_000_005)
    let baseline = try LocalHistory.snapshot(conversation: chat.conversationID, source: source, items: items, capturedAt: capturedAt)
    let (built, itemsJSON) = try LocalHistory.snapshotWithItemsJSON(conversation: chat.conversationID, source: source, items: items, capturedAt: capturedAt)
    #expect(built.revision == baseline.revision)
    #expect(built == baseline)
    let spliced = try LocalHistory.encodeSnapshot(built, itemsJSON: itemsJSON)
    let decoded = try JSONDecoder().decode(AgentTranscriptSnapshot.self, from: spliced)
    #expect(decoded == baseline)
    #expect(decoded.revision == baseline.revision)

    // End-to-end through AppStore.recordTranscriptItem + flushTranscripts + reload on second instance.
    for item in items {
        try await first.recordTranscriptItem(item, conversationID: chat.id, source: source)
    }
    await first.flushTranscripts()
    let fromSecond = try #require(try await second.loadTranscript(conversationID: chat.id))
    #expect(fromSecond.revision == baseline.revision)
    #expect(fromSecond.items == baseline.items)
}
