import Compression
import Foundation
import Testing
import TestSupport
import CSQLite
import AgentContract
@testable import AppCore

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

// MARK: Compressed transcripts

private func deflated(_ data: Data) throws -> Data {
    var output = Data([TranscriptBlobCodec.deflateMarker])
    let filter = try OutputFilter(.compress, using: .zlib) { if let chunk = $0 { output.append(chunk) } }
    try filter.write(data)
    try filter.finalize()
    return output
}
private func rawPut(_ db: OpaquePointer, _ sql: String, _ id: String, _ value: Data, sequence: Int64? = nil) throws {
    var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
    try #require(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK)
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    _ = id.withCString { sqlite3_bind_text(statement, 1, $0, -1, transient) }
    _ = value.withUnsafeBytes { sqlite3_bind_blob(statement, 2, $0.baseAddress, Int32($0.count), transient) }
    if let sequence { sqlite3_bind_int64(statement, 3, sequence) }
    #expect(sqlite3_step(statement) == SQLITE_DONE)
}
private func putState(_ db: OpaquePointer, _ key: String, _ value: Data) throws {
    try rawPut(db, "INSERT OR REPLACE INTO state(key,value) VALUES(?,?)", key, value)
}

@Test(.tags(.critical)) func transcriptBlobsDecodeBothFormatsAndRefuseEverythingElse() throws {
    let json = Data((#"{"items":["# + String(repeating: #""Привет","#, count: 60_000) + #"""]}"#).utf8)
    #expect(try TranscriptBlobCodec.decode(json) == json)
    #expect(try TranscriptBlobCodec.decode(Data(" \n\t{}".utf8)) == Data(" \n\t{}".utf8))
    let packed = try deflated(json)
    #expect(packed.count < json.count)
    #expect(try TranscriptBlobCodec.decode(packed) == json)
    // A slice keeps the indices of its parent.
    #expect(try TranscriptBlobCodec.decode((Data([9, 9]) + packed).dropFirst(2)) == json)
    let refused: [Data] = [Data(), Data("   ".utf8), Data([0x01]), Data([0x02]) + packed.dropFirst(), Data("[]".utf8), Data("text".utf8),
                           packed.dropLast(), packed.prefix(packed.count / 2), packed + [0], packed + packed, Data([0x01, 0xFF, 0xFF, 0xFF, 0xFF])]
    for blob in refused {
        #expect(throws: ClientFailure.self, "\(blob.count) bytes") { try TranscriptBlobCodec.decode(blob) }
    }
    // The limit counts the decoded bytes: exactly the limit passes.
    #expect(try TranscriptBlobCodec.decode(packed, limit: json.count) == json)
    #expect(throws: ClientFailure.self) { try TranscriptBlobCodec.decode(packed, limit: json.count - 1) }
    #expect(TranscriptBlobCodec.maxDecodedBytes == 128 * 1024 * 1024)
}

@Test(.tags(.critical)) func everyTranscriptReaderAcceptsACompressedBlobAndNoneHidesAnUnknownOne() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let (chat, source) = try await savedChat(store)
    let tool = TranscriptItem(id: "t", kind: "activity", text: "Bash ls\n" + String(repeating: "output\n", count: 500))
    let snapshot = try LocalHistory.snapshot(conversation: chat.conversationID, source: source,
        items: [TranscriptItem(id: "u", kind: "user", text: "Вопрос"), tool, TranscriptItem(id: "a", kind: "assistant", text: "Answer")])
    try await store.saveTranscript(snapshot)
    let stored = try #require(try withRawDatabase(file) { try rawBlob($0, "transcript:" + chat.id) })
    #expect(stored.first == TranscriptBlobCodec.deflateMarker)
    let json = try TranscriptBlobCodec.decode(stored)
    let packed = try deflated(json)
    try withRawDatabase(file) { try putState($0, "transcript:" + chat.id, packed) }

    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id) == snapshot)
    #expect(try await AppStore(file: file).loadTranscriptItems(conversationID: chat.id)?.map(\.id) == ["u", "t", "a"])
    #expect(try await AppStore(file: file).recentMessages(conversationID: chat.id, limit: 5).map(\.text) == ["Вопрос", "Answer"])
    #expect(try await AppStore(file: file).transcriptBlobs(conversationIDs: [chat.id, "missing"]) == [chat.id: json])
    // Both sizes of a reduction are JSON sizes.
    let sizes = try #require(try await AppStore(file: file).reduceTranscript(conversationID: chat.id))
    #expect(sizes.before == json.count && sizes.after < sizes.before)

    for blob in [Data([0x02, 1, 2, 3]), packed.dropLast(4)] {
        try withRawDatabase(file) { try putState($0, "transcript:" + chat.id, blob) }
        let reader = AppStore(file: file)
        await #expect(throws: ClientFailure.self) { try await reader.loadTranscript(conversationID: chat.id) }
        await #expect(throws: ClientFailure.self) { try await reader.loadTranscriptItems(conversationID: chat.id) }
        await #expect(throws: ClientFailure.self) { try await reader.recentMessages(conversationID: chat.id, limit: 5) }
        await #expect(throws: ClientFailure.self) { try await reader.transcriptBlobs(conversationIDs: [chat.id]) }
    }
}

@Test(.tags(.critical)) func transcriptBlobsAreCompressedOnlyWhenThatSavesSpace() throws {
    func json(_ bytes: Int) -> Data { Data(("{\"a\":\"" + String(repeating: "x", count: bytes - 8) + "\"}").utf8) }
    let small = json(TranscriptBlobCodec.minCompressBytes - 1), threshold = json(TranscriptBlobCodec.minCompressBytes)
    #expect(TranscriptBlobCodec.encode(small) == small)
    let packed = TranscriptBlobCodec.encode(threshold)
    #expect(packed.first == TranscriptBlobCodec.deflateMarker && packed.count < threshold.count)
    #expect(try TranscriptBlobCodec.decode(packed) == threshold)
    // Several stream buffers long, and a slice that keeps the indices of its parent.
    let large = Data((#"{"items":["# + (0..<80_000).map { "\"Привет \($0)\"" }.joined(separator: ",") + "]}").utf8)
    #expect(try TranscriptBlobCodec.decode(TranscriptBlobCodec.encode(large)) == large)
    #expect(try TranscriptBlobCodec.decode(TranscriptBlobCodec.encode((Data([9, 9]) + large).dropFirst(2))) == large)
    // Incompressible bytes, and JSON above the decode limit, stay as they are.
    var state: UInt64 = 1
    let noise = Data((0..<4096).map { _ in state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return UInt8(truncatingIfNeeded: state >> 56) })
    #expect(TranscriptBlobCodec.encode(noise) == noise)
    #expect(TranscriptBlobCodec.encode(threshold, limit: threshold.count - 1) == threshold)
}

@Test(.tags(.critical)) func plainTranscriptsAreCompressedInPlaceOnce() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file, flushDelay: .seconds(30), flushInterval: .seconds(30))
    let (chat, source) = try await savedChat(store)
    let key = "transcript:" + chat.id
    func stored() throws -> Data? { try withRawDatabase(file) { try rawBlob($0, key) } }
    #expect(try await store.compressTranscriptIfUncompressed(conversationID: chat.id) == nil)
    let snapshot = try LocalHistory.snapshot(conversation: chat.conversationID, source: source,
        items: [TranscriptItem(id: "a", kind: "assistant", text: String(repeating: "Answer ", count: 500))], capturedAt: Date(timeIntervalSince1970: 100))
    try await store.saveTranscript(snapshot)
    let packed = try #require(try stored()), json = try TranscriptBlobCodec.decode(packed)
    #expect(packed.first == TranscriptBlobCodec.deflateMarker)
    #expect(await store.transcriptWriteCount == 1)
    #expect(try await store.compressTranscriptIfUncompressed(conversationID: chat.id) == nil)
    #expect(await store.transcriptWriteCount == 1)

    // A blob of an older build: rewritten once, with the same content and revision.
    try withRawDatabase(file) { try putState($0, key, json) }
    let revision = await store.transcriptRevision(conversationID: chat.id)
    let sizes = try #require(try await store.compressTranscriptIfUncompressed(conversationID: chat.id))
    #expect(sizes.before == json.count && sizes.after == packed.count)
    #expect(try stored() == packed)
    #expect(await store.transcriptWriteCount == 2)
    #expect(await store.transcriptRevision(conversationID: chat.id) == revision)
    #expect(try await store.compressTranscriptIfUncompressed(conversationID: chat.id) == nil)
    #expect(await store.transcriptWriteCount == 2)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id) == snapshot)

    // Pending items are written first, already compressed.
    try withRawDatabase(file) { try putState($0, key, json) }
    try await store.recordTranscriptItem(TranscriptItem(id: "b", kind: "assistant", text: "Pending"), conversationID: chat.id, source: source)
    #expect(try await store.compressTranscriptIfUncompressed(conversationID: chat.id) == nil)
    #expect(try stored()?.first == TranscriptBlobCodec.deflateMarker)
    #expect(try await AppStore(file: file).loadTranscript(conversationID: chat.id)?.items.map(\.id) == ["a", "b"])

    // A small blob stays plain; an unknown or empty one fails and is not touched.
    let writes = await store.transcriptWriteCount
    let small = Data("{}".utf8)
    try withRawDatabase(file) { try putState($0, key, small) }
    #expect(try await store.compressTranscriptIfUncompressed(conversationID: chat.id) == nil)
    #expect(try stored() == small)
    let unknown = Data([0x02]) + json
    try withRawDatabase(file) { try putState($0, key, unknown) }
    await #expect(throws: ClientFailure.self) { try await store.compressTranscriptIfUncompressed(conversationID: chat.id) }
    #expect(try stored() == unknown)
    #expect(try await store.hasOpenTransaction() == false)
    try withRawDatabase(file) { db in
        #expect(sqlite3_exec(db, "UPDATE state SET value=zeroblob(0) WHERE key='\(key)'", nil, nil, nil) == SQLITE_OK)
    }
    await #expect(throws: ClientFailure.self) { try await store.compressTranscriptIfUncompressed(conversationID: chat.id) }
    #expect(await store.transcriptWriteCount == writes)
}

// MARK: Chat table (version 3)

/// The file as a newer build left it. Sequence numbers have gaps, as after deletions.
private func writeV3(_ file: URL, _ state: SavedState, sequences: [Int64], payload: (Chat) throws -> Data = { try JSONEncoder().encode($0) }) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    var row = state; row.identityVersion = 3; row.chats = []
    try withRawDatabase(file) { db in
        #expect(sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB NOT NULL);
            CREATE TABLE chats (id TEXT PRIMARY KEY, insertion_seq INTEGER NOT NULL, payload BLOB NOT NULL);
            """, nil, nil, nil) == SQLITE_OK)
        try putState(db, "app", JSONEncoder().encode(row))
        for (chat, sequence) in zip(state.chats, sequences) {
            try rawPut(db, "INSERT INTO chats(id,payload,insertion_seq) VALUES(?,?,?)", chat.id, payload(chat), sequence: sequence)
        }
    }
}
private func chatRows(_ file: URL) throws -> [String] {
    try withRawDatabase(file) { db in
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        try #require(sqlite3_prepare_v2(db, "SELECT id || ':' || insertion_seq FROM chats ORDER BY insertion_seq", -1, &statement, nil) == SQLITE_OK)
        var rows: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW { rows.append(String(cString: try #require(sqlite3_column_text(statement, 0)))) }
        return rows
    }
}
private func storedApp(_ file: URL) throws -> SavedState {
    try JSONDecoder().decode(SavedState.self, from: #require(try withRawDatabase(file) { try rawBlob($0, "app") }))
}
private func threeChats() -> SavedState {
    var state = SavedState()
    state.chats = ["a", "b", "c"].map { Chat(id: $0, projectID: UUID(), title: "Title " + $0, model: "model") }
    return state
}

@Test(.tags(.critical)) func aVersion3DatabaseKeepsEditsAdditionsAndDeletionsInItsChatTable() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    // The row order differs from the numbers.
    let fixture = threeChats()
    try writeV3(file, fixture, sequences: [7, 2, 5])
    let store = AppStore(file: file)
    var state = try await store.load()
    #expect(state.identityVersion == 3 && state.chats.map(\.id) == ["b", "c", "a"])
    #expect(Set(state.chats) == Set(fixture.chats))
    #expect(try await store.hasOpenTransaction() == false)

    state.chats[1].title = "Edited"
    state.chats.insert(Chat(id: "new", projectID: UUID(), title: "New", model: "model"), at: 0)
    state.model = "other-model"
    try await store.save(state)
    #expect(try chatRows(file) == ["b:2", "c:5", "a:7", "new:8"])
    state.chats.removeAll { $0.id == "a" }
    try await store.saveDeletingChat(state, threadID: "a")
    #expect(try chatRows(file) == ["b:2", "c:5", "new:8"])

    let raw = try storedApp(file)
    #expect(raw.identityVersion == 3 && raw.chats.isEmpty && raw.model == "other-model")
    let reopened = try await AppStore(file: file).load()
    #expect(reopened.identityVersion == 3 && reopened.model == "other-model")
    #expect(reopened.chats.map(\.title) == ["Title b", "Edited", "New"])
    // The session of a stored chat stays fixed, and a refused save leaves nothing behind.
    var moved = reopened
    moved.chats[0].title = "Lost"
    moved.chats[1].nativeSession = AgentSessionReference(connection: .originalCodex, nativeID: "replacement")
    await #expect(throws: ClientFailure.self) { try await store.save(moved) }
    #expect(try await store.load().chats.map(\.title) == ["New", "Title b", "Edited"])
    #expect(try await AppStore(file: file).load().chats == reopened.chats)
}

@Test(.tags(.critical)) func everyWritePathOfAVersion3DatabaseUpdatesTheChatTable() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    try writeV3(file, threeChats(), sequences: [1, 2, 3])
    let store = AppStore(file: file)
    var state = try await store.load()
    // A caller with a state of version 2 does not turn the database back.
    state.identityVersion = 2
    state.chats[0].archived = true
    var summary = ArchiveSummaryRecord(threadID: "a", projectID: state.chats[0].projectID); summary.status = .ready
    try await store.saveArchivingChat(state, summary: summary)
    state.chats[1].title = "Digest"
    try await store.saveCoordinatorDigestDelivery(state: state, coordinatorChatID: "b", digests: [])
    let kept = String(repeating: "Kept ", count: 200)
    let source = try #require(state.chats[2].nativeSession)
    try await store.saveTranscript(LocalHistory.snapshot(conversation: state.chats[2].conversationID, source: source,
                                                         items: [TranscriptItem(id: "u", kind: "user", text: kept)]))
    state.chats[2].title = "Moved"
    try await store.save(state, movingTranscriptOf: "c", to: source)
    #expect(try withRawDatabase(file) { try rawBlob($0, "transcript:c") }?.first == TranscriptBlobCodec.deflateMarker)

    let reader = AppStore(file: file), reopened = try await reader.load()
    #expect(try chatRows(file) == ["a:1", "b:2", "c:3"])
    #expect(try storedApp(file).identityVersion == 3)
    #expect(try storedApp(file).chats.isEmpty)
    #expect(reopened.chats.map(\.isArchived) == [true, false, false])
    #expect(reopened.chats.map(\.title) == ["Title a", "Digest", "Moved"])
    #expect(try await reader.loadArchiveSummaries()["a"]?.status == .ready)
    #expect(try await reader.loadTranscript(conversationID: "c")?.items.map(\.text) == [kept])
    // Two connections: the second one sees the commit of the first before it numbers a new chat.
    var second = reopened
    second.chats.append(Chat(id: "d", projectID: UUID(), title: "D", model: "model"))
    try await reader.save(second)
    var first = try await store.load()
    first.chats.append(Chat(id: "e", projectID: UUID(), title: "E", model: "model"))
    try await store.save(first)
    #expect(try chatRows(file) == ["a:1", "b:2", "c:3", "d:4", "e:5"])
}

@Test(.tags(.critical)) func aFailedVersion3WriteRollsBackTheAppRowAndTheChats() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    try writeV3(file, threeChats(), sequences: [1, 2, 3])
    try withRawDatabase(file) { db in
        #expect(sqlite3_exec(db, "CREATE TRIGGER fail_chat BEFORE UPDATE ON chats WHEN NEW.id='c' BEGIN SELECT RAISE(ABORT, 'fixture'); END", nil, nil, nil) == SQLITE_OK)
    }
    let store = AppStore(file: file)
    let before = try await store.load()
    var state = before
    state.model = "changed"
    state.chats.remove(at: 0)
    for index in state.chats.indices { state.chats[index].title = "Changed" }
    await #expect(throws: ClientFailure.self) { try await store.save(state) }
    #expect(try chatRows(file) == ["a:1", "b:2", "c:3"])
    for reader in [store, AppStore(file: file)] {
        let kept = try await reader.load()
        #expect(kept.chats == before.chats && kept.model == before.model)
    }
}

@Test(.tags(.critical)) func aLossyChatRowIsBackedUpBeforeTheFirstWriteAndUntouchedRowsKeepTheirValue() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    var fixture = threeChats()
    fixture.chats[0].job = ChatJob(doneWhen: "Checks pass")
    func newer(_ chat: Chat) throws -> Data {
        let text = String(decoding: try JSONEncoder().encode(chat), as: UTF8.self)
        return Data(text.replacingOccurrences(of: #""status":"active""#, with: #""status":"from_newer_build""#).utf8)
    }
    try writeV3(file, fixture, sequences: [1, 2, 3], payload: newer)
    let store = AppStore(file: file)
    var state = try await store.load()
    #expect(state.chats[0].job?.status == .cancelled)
    let backup = try #require(await store.consumeDowngradeBackup())
    #expect(try chatRows(backup) == ["a:1", "b:2", "c:3"])
    func status(_ file: URL) throws -> String? {
        try withRawDatabase(file) { try rawText($0, "SELECT json_extract(CAST(payload AS TEXT), '$.job.status') FROM chats WHERE id='a'") }
    }
    state.chats[1].title = "Edited"
    try await store.save(state)
    #expect(try status(file) == "from_newer_build")
    state.chats[0].title = "Edited too"
    try await store.save(state)
    #expect(try status(file) == "cancelled")
    #expect(try status(backup) == "from_newer_build")
}

@Test(.tags(.critical)) func aVersion3DatabaseWithoutReadableChatsFailsClosed() async throws {
    for damage in ["DROP TABLE chats", "UPDATE chats SET payload=x'02' WHERE id='b'", "UPDATE chats SET id='other' WHERE id='b'"] {
        let file = temporaryStoreFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        try writeV3(file, threeChats(), sequences: [1, 2, 3])
        try withRawDatabase(file) { #expect(sqlite3_exec($0, damage, nil, nil, nil) == SQLITE_OK) }
        let store = AppStore(file: file)
        await #expect(throws: (any Error).self, "\(damage)") { try await store.load() }
        await #expect(throws: (any Error).self, "\(damage)") { try await store.save(SavedState()) }
    }
}

/// The file as a build before version 3 left it.
private func writeV2(_ file: URL, _ state: SavedState) throws {
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    var row = state; row.identityVersion = 2
    try withRawDatabase(file) { db in
        #expect(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE IF NOT EXISTS state (key TEXT PRIMARY KEY, value BLOB NOT NULL)", nil, nil, nil) == SQLITE_OK)
        try putState(db, "app", JSONEncoder().encode(row))
    }
}
private func chatTable(_ file: URL) throws -> String? {
    try withRawDatabase(file) { try rawText($0, "SELECT group_concat(name) FROM (SELECT name FROM sqlite_master WHERE name IN ('chats','idx_chats_seq') ORDER BY name)") }
}

@Test(.tags(.critical)) func aNewDatabaseStartsAtVersion3() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let store = AppStore(file: file)
    var state = threeChats()
    // A caller's state of version 2 does not lower the database.
    #expect(state.identityVersion == 2)
    try await store.save(state)
    #expect(try chatRows(file) == ["a:1", "b:2", "c:3"])
    #expect(try chatTable(file) == "chats,idx_chats_seq")
    state.chats[0].title = "Edited"
    try await store.save(state)
    state.chats.removeLast()
    try await store.saveDeletingChat(state, threadID: "c")
    let raw = try storedApp(file)
    #expect(raw.identityVersion == 3 && raw.chats.isEmpty)
    let reopened = try await AppStore(file: file).load()
    #expect(reopened.identityVersion == 3 && reopened.chats == state.chats)
    #expect(!FileManager.default.fileExists(atPath: store.preV3BackupURL.path))
}

@Test(.tags(.critical)) func aVersion2DatabaseMovesItsChatsIntoTheTableAndKeepsACopy() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    var fixture = threeChats(); fixture.model = "kept-model"
    try writeV2(file, fixture)
    let store = AppStore(file: file), migrated = try await store.load()
    #expect(migrated.identityVersion == 3 && migrated.chats == fixture.chats && migrated.model == "kept-model")
    #expect(try chatRows(file) == ["a:1", "b:2", "c:3"])
    #expect(try chatTable(file) == "chats,idx_chats_seq")
    #expect(try storedApp(file).identityVersion == 3)
    #expect(try storedApp(file).chats.isEmpty)
    #expect(try await store.hasOpenTransaction() == false)

    let copy = store.preV3BackupURL
    #expect(copy.lastPathComponent == "metadata.sqlite.pre-v3")
    #expect((try FileManager.default.attributesOfItem(atPath: copy.path)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
    #expect(try storedApp(copy).identityVersion == 2)
    #expect(try storedApp(copy).chats == fixture.chats)
    #expect(try chatTable(copy) == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).allSatisfy { !$0.contains(".partial-") })
    #expect(try await AppStore(file: file).load().chats == fixture.chats)

    // An older build put version 2 back: rows of the table that it does not know do not return.
    fixture.chats.removeFirst()
    try writeV2(file, fixture)
    #expect(try await AppStore(file: file).load().chats == fixture.chats)
    #expect(try chatRows(file) == ["b:1", "c:2"])
}

@Test(.tags(.critical)) func aMigrationWithoutSpaceOrCopyOrCommitLeavesVersion2Untouched() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    let fixture = threeChats()
    try writeV2(file, fixture)
    func isUntouched() throws -> Bool {
        let stored = try storedApp(file), table = try chatTable(file)
        return stored.identityVersion == 2 && stored.chats == fixture.chats && table == nil
    }
    let full = AppStore(file: file, availableSpace: { _ in 256 * 1024 * 1024 }), copy = full.preV3BackupURL
    await #expect(throws: ClientFailure.self) { try await full.load() }
    await #expect(throws: ClientFailure.self) { try await full.save(SavedState()) }
    await #expect(throws: ClientFailure.self) { try await AppStore(file: file, availableSpace: { _ in nil }).load() }
    #expect(try isUntouched())
    #expect(!FileManager.default.fileExists(atPath: copy.path))

    // A folder with content in place of the copy cannot be replaced.
    try FileManager.default.createDirectory(at: copy.appendingPathComponent("kept"), withIntermediateDirectories: true)
    await #expect(throws: ClientFailure.self) { try await AppStore(file: file).load() }
    #expect(try isUntouched())
    try FileManager.default.removeItem(at: copy)

    // The `app` row is the last write of the transaction.
    try withRawDatabase(file) { db in
        #expect(sqlite3_exec(db, "CREATE TRIGGER fail_app BEFORE UPDATE ON state WHEN NEW.key='app' BEGIN SELECT RAISE(ABORT, 'fixture'); END", nil, nil, nil) == SQLITE_OK)
    }
    await #expect(throws: ClientFailure.self) { try await AppStore(file: file).load() }
    #expect(try isUntouched())
    try withRawDatabase(file) { #expect(sqlite3_exec($0, "DROP TRIGGER fail_app", nil, nil, nil) == SQLITE_OK) }

    // Exactly the required space is enough.
    let bytes = await AppStore(file: file).databaseFileBytes()
    #expect(try await AppStore(file: file, availableSpace: { _ in 2 * bytes + 256 * 1024 * 1024 }).load().identityVersion == 3)
}

@Test(.tags(.critical)) func theCopyBeforeVersion3IsDeletedByAgeOrAfterAVerifiedRemoteBackup() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    try writeV2(file, threeChats())
    let store = AppStore(file: file), copy = store.preV3BackupURL
    func exists() -> Bool { FileManager.default.fileExists(atPath: copy.path) }
    _ = try await store.load()
    #expect(await store.cleanupPreV3BackupIfEligible() == false)
    #expect(exists())
    #expect(await store.cleanupPreV3BackupIfEligible(verifiedRemoteBackup: true))
    #expect(!exists())
    #expect(await store.cleanupPreV3BackupIfEligible(verifiedRemoteBackup: true) == false)

    // Opening a version 3 database deletes only an old copy.
    let made = Date(timeIntervalSince1970: 1_800_000_000)
    func putCopy() throws {
        try Data("copy".utf8).write(to: copy)
        try FileManager.default.setAttributes([.modificationDate: made], ofItemAtPath: copy.path)
    }
    try putCopy()
    _ = try await AppStore(file: file, now: { made + AppStore.preV3BackupMaxAge - 1 }).load()
    #expect(exists())
    _ = try await AppStore(file: file, now: { made + AppStore.preV3BackupMaxAge }).load()
    #expect(!exists())

    // While the database is not at version 3, the copy stays.
    try putCopy()
    try writeV2(file, threeChats())
    #expect(await store.cleanupPreV3BackupIfEligible(verifiedRemoteBackup: true, maxAge: 0) == false)
    #expect(await AppStore(file: file, availableSpace: { _ in 0 }).cleanupPreV3BackupIfEligible(verifiedRemoteBackup: true) == false)
    #expect(exists())
}

@Test(.tags(.critical)) func writeCountersFollowOnlyCommittedChangesOfEachRow() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    try writeV2(file, threeChats())
    let store = AppStore(file: file)
    var expected = [0, 0, 0]
    func expectAdded(_ app: Int, _ upserts: Int, _ deletes: Int, line: Int = #line) async {
        expected = [expected[0] + app, expected[1] + upserts, expected[2] + deletes]
        let counts = [await store.appSettingsWriteCount, await store.chatRowUpsertCount, await store.chatRowDeleteCount]
        #expect(counts == expected, "line \(line)")
    }
    var state = try await store.load()
    await expectAdded(0, 0, 0)
    try await store.save(state)
    await expectAdded(0, 0, 0)
    state.chats[1].title = "Edited"
    try await store.save(state)
    await expectAdded(0, 1, 0)
    state.model = "other-model"
    try await store.save(state)
    await expectAdded(1, 0, 0)
    state.chats[0].archived = true
    try await store.saveArchivingChat(state, summary: nil)
    await expectAdded(0, 1, 0)
    state.chats[1].title = "Digest"
    try await store.saveCoordinatorDigestDelivery(state: state, coordinatorChatID: "b", digests: [])
    await expectAdded(0, 1, 0)
    state.chats[2].title = "Moved"
    try await store.save(state, movingTranscriptOf: "c", to: try #require(state.chats[2].nativeSession))
    await expectAdded(0, 1, 0)

    // A rolled back write counts nothing, whichever statement fails.
    try withRawDatabase(file) { db in
        #expect(sqlite3_exec(db, """
            CREATE TRIGGER fail_chat BEFORE UPDATE ON chats WHEN NEW.id='c' BEGIN SELECT RAISE(ABORT, 'fixture'); END;
            CREATE TRIGGER fail_digest BEFORE INSERT ON state WHEN NEW.key='coordinatorDigests:c' BEGIN SELECT RAISE(ABORT, 'fixture'); END;
            """, nil, nil, nil) == SQLITE_OK)
    }
    var refused = state
    refused.model = "refused"; refused.chats[2].title = "Refused"; refused.chats.removeFirst()
    await #expect(throws: ClientFailure.self) { try await store.save(refused) }
    await #expect(throws: ClientFailure.self) { try await store.saveDeletingChat(refused, threadID: "a") }
    refused = state; refused.chats[0].title = "Refused"
    await #expect(throws: ClientFailure.self) { try await store.saveCoordinatorDigestDelivery(state: refused, coordinatorChatID: "c", digests: []) }
    await expectAdded(0, 0, 0)
    #expect(try await store.load().chats == state.chats)

    // A deletion leaves the neighbours and their numbers alone.
    state.chats.removeAll { $0.id == "a" }
    try await store.saveDeletingChat(state, threadID: "a")
    await expectAdded(0, 0, 1)
    state.chats.removeAll { $0.id == "b" }
    state.chats.append(Chat(id: "d", projectID: UUID(), title: "D", model: "model"))
    try await store.save(state)
    await expectAdded(0, 1, 1)
    #expect(try chatRows(file) == ["c:3", "d:4"])
}

@Test(.tags(.critical)) func twoConnectionsAddingChatsAtOnceLoseNoRows() async throws {
    let file = temporaryStoreFile()
    defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    try writeV2(file, threeChats())
    // Both may start the migration; the second one finds version 3 under the write lock.
    let first = AppStore(file: file), second = AppStore(file: file)
    async let one = first.load(), two = second.load()
    let loaded = try await [one, two]
    #expect(loaded[0].chats == loaded[1].chats && loaded[0].chats.count == 3)
    for index in 0..<10 {
        _ = try await savedChat(index.isMultiple(of: 2) ? first : second, id: "new-\(index)")
    }
    #expect(try chatRows(file) == ["a:1", "b:2", "c:3"] + (0..<10).map { "new-\($0):\($0 + 4)" })
    #expect(await first.chatRowUpsertCount == 5)
    #expect(await second.chatRowUpsertCount == 5)
    #expect(await first.chatRowDeleteCount == 0)
}
