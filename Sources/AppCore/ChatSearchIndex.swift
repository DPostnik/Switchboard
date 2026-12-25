import Foundation
import CSQLite
import AgentContract
import os

/// Local full-text index of chat dialogue (plan `docs/agent-chat-search-plan.md`): user and assistant text only,
/// no tool output. The app keeps it current from saved transcripts; the archive search and the chat-search MCP
/// tools read it. Owner-only file in the app folder; deleting it only costs a rebuild.
public actor ChatSearchIndex {
    public static let fileName = "chat-index.sqlite"
    /// Bump to rebuild every chat after a schema or extraction change.
    static let schemaVersion = "4"
    /// Longer messages (pasted logs) are cut; the start carries the meaning.
    public static let messageLimit = 20_000

    /// What the index stores about a chat besides its messages.
    public struct ChatInfo: Sendable, Equatable {
        public var id: String
        public var projectID: String
        public var project: String
        public var projectPath: String
        public var title: String
        public var agent: String
        public var archived: Bool
        public var updated: Date
        /// Overview and goals of the archive summary, when one is ready.
        public var summary: String
        public var session: AgentSessionReference?
        public init(id: String, projectID: String, project: String, projectPath: String, title: String, agent: String,
                    archived: Bool, updated: Date, summary: String = "", session: AgentSessionReference?) {
            self.id = id; self.projectID = projectID; self.project = project; self.projectPath = projectPath; self.title = title
            self.agent = agent; self.archived = archived; self.updated = updated; self.summary = summary; self.session = session
        }
    }

    public struct Hit: Sendable, Equatable {
        public var chatID: String
        public var snippet: String
    }

    /// Chats whose messages must be read again, chats with changed metadata only, and chats to drop.
    public struct Plan: Sendable, Equatable {
        public var content: [String] = []
        public var metadata: [String] = []
        public var removed: [String] = []
        public var isEmpty: Bool { content.isEmpty && metadata.isEmpty && removed.isEmpty }
    }

    /// Owns one SQLite handle and its cached statements; finalizes every statement strictly before closing.
    private final class Connection {
        let db: OpaquePointer
        private var statements: [String: OpaquePointer] = [:]
        init(db: OpaquePointer) { self.db = db }
        func statement(_ sql: String) throws -> OpaquePointer {
            if let cached = statements[sql] { return cached }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw ChatSearchIndex.failure }
            statements[sql] = stmt
            return stmt
        }
        func finalizeAll() {
            for stmt in statements.values { sqlite3_finalize(stmt) }
            statements.removeAll()
        }
        deinit {
            finalizeAll()
            sqlite3_close(db)
        }
    }

    private let file: URL
    private let checkpointInterval: Duration
    /// Opened on first use and kept for the actor's lifetime; dropped after a failed call so the next call reopens.
    private var connection: Connection?
    private var walDirty = false
    private var checkpointTask: Task<Void, Never>?
    /// Number of passive WAL checkpoints executed; exposed for tests.
    var checkpointCount = 0
    /// Searches run on their own read-only connection, so a query never waits behind `index()` (WAL lets it read
    /// the last commit while a write is in progress).
    private let reader: Reader
    /// The newest search per scope; an older one still running in that scope stops at its next progress check.
    private let generations = OSAllocatedUnfairLock(initialState: [String: UInt64]())
    public init(file: URL) { self.init(file: file, checkpointInterval: .seconds(60)) }
    init(file: URL, checkpointInterval: Duration) {
        self.file = file; self.checkpointInterval = checkpointInterval; reader = Reader(file: file)
    }
    deinit { checkpointTask?.cancel() }

    public func plan(_ chats: [ChatInfo]) throws -> Plan {
        try withDatabase { conn in
            var stored: [String: (content: Double, updated: Double, info: ChatInfo)] = [:]
            try Self.cachedQuery(conn, "SELECT id, project_id, project, project_path, title, agent, archived, updated, summary, content_updated FROM chats") { row in
                let info = ChatInfo(id: row.text(0), projectID: row.text(1), project: row.text(2), projectPath: row.text(3), title: row.text(4),
                                    agent: row.text(5), archived: row.int(6) != 0, updated: Date(timeIntervalSince1970: row.double(7)),
                                    summary: row.text(8), session: nil)
                stored[info.id] = (row.double(9), row.double(7), info)
            }
            var plan = Plan()
            for chat in chats {
                guard let old = stored.removeValue(forKey: chat.id) else { plan.content.append(chat.id); continue }
                // Times are compared as the stored seconds: `Date(timeIntervalSince1970:)` does not round-trip about half of all values.
                let updated = chat.updated.timeIntervalSince1970
                var comparable = chat; comparable.session = nil; comparable.updated = old.info.updated
                if old.content != updated { plan.content.append(chat.id) }
                else if old.updated != updated || old.info != comparable { plan.metadata.append(chat.id) }
            }
            plan.removed = stored.keys.sorted()
            return plan
        }
    }

    /// Brings the messages of each chat in line with its saved transcript blob. A missing or foreign blob indexes the
    /// title only. A transcript that only grew since the last run keeps its stored rows and adds the new messages;
    /// any other change (an edited, removed or reordered message) replaces all of them.
    public func index(_ chats: [(info: ChatInfo, transcript: Data?)]) throws {
        let decoder = JSONDecoder()
        let prepared = chats.map { chat in (chat.info, Self.messages(chat.transcript, info: chat.info, decoder: decoder)) }
        try withDatabase { conn in
            try Self.transaction(conn.db) {
                for (info, messages) in prepared {
                    var stored: (count: Int, digest: String)?
                    try Self.cachedQuery(conn, "SELECT chats.message_count, message_digests.digest FROM chats JOIN message_digests ON message_digests.chat_id = chats.id WHERE chats.id=?",
                                         [info.id]) { stored = ($0.int(0), $0.text(1)) }
                    let digests = Self.digests(messages, prefix: stored?.count ?? 0)
                    if let stored, stored.count <= messages.count, digests.prefix == stored.digest {
                        try Self.deleteMessages(conn, id: info.id, below: 0)
                        try Self.cachedStep(conn, "DELETE FROM chats WHERE id=?", [info.id])
                        try Self.insertChat(conn, info, messages: messages, from: stored.count)
                    } else {
                        try Self.removeRows(conn, id: info.id)
                        try Self.insertChat(conn, info, messages: messages, from: 0)
                    }
                    try Self.cachedStep(conn, "INSERT OR REPLACE INTO message_digests (chat_id, digest) VALUES (?,?)", [info.id, digests.all])
                }
            }
            try Self.reclaimFreePages(conn)
            markWALDirty()
        }
    }

    public func updateMetadata(_ chats: [ChatInfo]) throws {
        try withDatabase { conn in
            try Self.transaction(conn.db) {
                for info in chats {
                    try Self.cachedStep(conn, "UPDATE chats SET project_id=?, project=?, project_path=?, title=?, agent=?, archived=?, updated=?, summary=? WHERE id=?",
                                        [info.projectID, info.project, info.projectPath, info.title, info.agent, info.archived ? 1 : 0,
                                         info.updated.timeIntervalSince1970, info.summary, info.id])
                    try Self.deleteMessages(conn, id: info.id, below: 0)
                    try Self.insertMessages(conn, chatID: info.id, Self.headerRows(info))
                }
            }
            markWALDirty()
        }
    }

    public func remove(_ ids: [String]) throws {
        try withDatabase { conn in
            try Self.transaction(conn.db) { for id in ids { try Self.removeRows(conn, id: id) } }
            try Self.reclaimFreePages(conn)
            markWALDirty()
        }
    }

    /// Best match per chat, best chats first. Every word must occur, each as a word prefix. When every word has at
    /// most two characters, the newest matching messages come first instead: ranking thousands of matches costs
    /// more than it tells. A search whose task is cancelled, or which a newer search in the same `scope` replaces,
    /// stops early and throws `CancellationError`.
    public nonisolated func search(_ text: String, limit: Int = 300, scope: String? = nil) async throws -> [Hit] {
        try await search(text, limit: limit, interrupt: interrupt(scope: scope))
    }

    /// A stop signal for a new search; it also fires once a later search in the same scope begins.
    nonisolated func interrupt(scope: String?) -> Interrupt {
        guard let scope else { return Interrupt { false } }
        let generation = generations.withLock { $0[scope, default: 0] += 1; return $0[scope]! }
        return Interrupt { [generations] in generations.withLock { $0[scope] } != generation }
    }

    nonisolated func search(_ text: String, limit: Int, interrupt: Interrupt) async throws -> [Hit] {
        guard let match = Self.matchQuery(text) else { return [] }
        let perfSpan = Perf.span("search.index", id: "\(text.count) chars"); defer { perfSpan.end() }
        let terms = Self.terms(text)
        return try await withTaskCancellationHandler {
            try await reader.search(match: match, recent: terms.allSatisfy { $0.count <= 2 }, terms: terms, limit: limit, interrupt: interrupt)
        } onCancel: { interrupt.cancel() }
    }

    /// Searchable words as `matchQuery` keeps them.
    static func terms(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { $0.replacingOccurrences(of: "\"", with: "") }
            .filter { $0.contains { $0.isLetter || $0.isNumber } }
    }

    /// Set once a search should stop; SQLite's progress handler reads it between virtual machine steps.
    final class Interrupt: Sendable {
        private let cancelled = OSAllocatedUnfairLock(initialState: false)
        private let superseded: @Sendable () -> Bool
        init(superseded: @escaping @Sendable () -> Bool) { self.superseded = superseded }
        func cancel() { cancelled.withLock { $0 = true } }
        var isSet: Bool { cancelled.withLock { $0 } || superseded() }
    }

    /// Owns the read-only search connection. Opened on first use; a missing file means the index is not built yet.
    private actor Reader {
        let file: URL
        private var connection: Connection?
        init(file: URL) { self.file = file }

        func search(match: String, recent: Bool, terms: [String], limit: Int, interrupt: Interrupt) throws -> [Hit] {
            guard !interrupt.isSet, !Task.isCancelled else { throw CancellationError() }
            guard FileManager.default.fileExists(atPath: file.path) else { return [] }
            let connection = try connection ?? open()
            let db = connection.db
            let context = Unmanaged.passUnretained(interrupt).toOpaque()
            sqlite3_progress_handler(db, 1000, { context in
                Unmanaged<Interrupt>.fromOpaque(context!).takeUnretainedValue().isSet ? 1 : 0
            }, context)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            do {
                return try withExtendedLifetime(interrupt) {
                    // Rank without snippets, keep the best row per chat, then read only those rows' text by rowid:
                    // FTS5's snippet() over every ranked row was most of the time.
                    var best: [(row: Int, chat: String)] = [], seen: Set<String> = []
                    let order = recent ? "rowid DESC" : "bm25(messages)"
                    // Stops reading once `limit` chats are found; newest-first rows then never reach the rest.
                    try ChatSearchIndex.cachedQueryWhile(connection, "SELECT rowid, chat_id FROM messages WHERE messages MATCH ? ORDER BY \(order) LIMIT 3000", [match]) { row in
                        let id = row.text(1)
                        if seen.insert(id).inserted { best.append((row.int(0), id)) }
                        return best.count < limit
                    }
                    guard !best.isEmpty else { return [] }
                    var texts: [Int: String] = [:]
                    try ChatSearchIndex.query(db, "SELECT rowid, text FROM messages WHERE rowid IN (\(best.map { String($0.row) }.joined(separator: ",")))") { row in
                        texts[row.int(0)] = row.text(1)
                    }
                    if interrupt.isSet { throw CancellationError() }
                    return best.map { Hit(chatID: $0.chat, snippet: ChatSearchIndex.snippet(texts[$0.row] ?? "", terms: terms)) }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if interrupt.isSet || sqlite3_errcode(db) == SQLITE_INTERRUPT { throw CancellationError() }
                self.connection = nil
                throw error
            }
        }

        func rows(_ sql: String) throws -> [[String]] {
            let connection = try connection ?? open()
            var rows: [[String]] = []
            try ChatSearchIndex.query(connection.db, sql) { row in rows.append((0..<row.count).map(row.text)) }
            return rows
        }

        func hasOpenTransaction() -> Bool {
            guard let connection else { return false }
            return sqlite3_txn_state(connection.db, nil) != SQLITE_TXN_NONE
        }

        private func open() throws -> Connection {
            var db: OpaquePointer?
            guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
                if let db { sqlite3_close(db) }
                throw ChatSearchIndex.failure
            }
            let connection = Connection(db: db)
            sqlite3_busy_timeout(db, 5000)
            // Read-only connection: apply only read-compatible PRAGMAs (no write PRAGMAs or mmap_size).
            try ChatSearchIndex.exec(db, "PRAGMA temp_store=MEMORY")
            try ChatSearchIndex.exec(db, "PRAGMA cache_size=-16000")
            Perf.logSQLitePragmas(name: "ChatSearchIndex.reader", db: db)
            self.connection = connection
            return connection
        }
    }

    /// About `tokens` words of `text` around the first word that starts with a query term, with `…` where text was
    /// left out: the window FTS5's `snippet()` would choose for a single match. Line breaks become spaces.
    static func snippet(_ text: String, terms: [String], tokens: Int = 12) -> String {
        // Searched and walked as NSString in UTF-16 offsets: `String.range(of:options:)` with these options is
        // several times slower on a late match in a long message, and a copy would cost every row its length.
        let units = text as NSString
        let length = units.length
        func isToken(_ offset: Int) -> Bool {
            let unit = units.character(at: offset)
            if unit < 0x80 { return (48...57).contains(unit) || (65...90).contains(unit) || (97...122).contains(unit) }
            // Surrogate halves count as separators: emoji are, and letters outside the BMP are rare.
            guard let scalar = Unicode.Scalar(unit) else { return false }
            switch scalar.properties.generalCategory {
            case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
                 .decimalNumber, .letterNumber, .otherNumber, .privateUse, .nonspacingMark, .spacingMark: return true
            default: return false
            }
        }
        // The earliest occurrence of a term at the start of a word.
        var hit: Int?
        for term in terms where !term.isEmpty {
            var from = 0
            let upper = hit ?? length
            while from < upper {
                let range = units.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: NSRange(location: from, length: upper - from))
                guard range.location != NSNotFound else { break }
                if range.location == 0 || !isToken(range.location - 1) { hit = range.location; break }
                from = range.location + 1
            }
        }
        var start = hit ?? 0
        // Move to the start of a word if the text begins with separators.
        while start < length, !isToken(start) { start += 1 }
        guard start < length else { return text.replacingOccurrences(of: "\n", with: " ") }
        // Word starts before the hit (nearest first), one more than a window can use, so a cut is visible.
        var before: [Int] = []
        var cursor = start
        while before.count < tokens, cursor > 0 {
            var index = cursor - 1
            while index > 0, !isToken(index) { index -= 1 }
            guard isToken(index) else { break }
            while index > 0, isToken(index - 1) { index -= 1 }
            before.append(index); cursor = index
        }
        // Word ends from the hit on, again one more than needed.
        var ends: [Int] = []
        cursor = start
        while ends.count <= tokens, cursor < length {
            while cursor < length, !isToken(cursor) { cursor += 1 }
            guard cursor < length else { break }
            while cursor < length, isToken(cursor) { cursor += 1 }
            ends.append(cursor)
        }
        // FTS5 centres a single hit, then shifts the window back when the text ends sooner.
        let lead = min(before.count, max((tokens - 1) / 2, tokens - ends.count))
        let taken = min(tokens - lead, ends.count)
        let from = lead > 0 ? before[lead - 1] : start
        let to = ends[taken - 1]
        let cutBefore = before.count > lead, cutAfter = ends.count > taken
        let body = units.substring(with: NSRange(location: from, length: to - from)).replacingOccurrences(of: "\n", with: " ")
        return (cutBefore ? "…" : "") + body + (cutAfter ? "…" : "")
    }

    /// Text columns of every row of `sql`; tests read query plans, pragmas and counts through it.
    func rows(_ sql: String) throws -> [[String]] {
        try withDatabase { conn in
            var rows: [[String]] = []
            try Self.query(conn.db, sql) { row in rows.append((0..<row.count).map(row.text)) }
            return rows
        }
    }

    /// Test seam: reads PRAGMAs/rows from the read-only `Reader` connection.
    func readerRows(_ sql: String) async throws -> [[String]] {
        try await reader.rows(sql)
    }

    /// Test seam: reports whether the writer connection currently holds an open transaction.
    func writerHasOpenTransaction() -> Bool {
        guard let connection else { return false }
        return sqlite3_txn_state(connection.db, nil) != SQLITE_TXN_NONE
    }

    /// Test seam: reports whether the read-only `Reader` connection currently holds an open transaction.
    func readerHasOpenTransaction() async -> Bool {
        await reader.hasOpenTransaction()
    }

    private func markWALDirty() {
        walDirty = true
        guard checkpointTask == nil else { return }
        checkpointTask = Task { [weak self, checkpointInterval] in
            try? await Task.sleep(for: checkpointInterval)
            guard !Task.isCancelled else { return }
            await self?.checkpointIfDirty()
        }
    }

    /// Runs a non-blocking passive WAL checkpoint when writes have occurred since the last checkpoint.
    public func checkpointIfDirty() {
        checkpointTask?.cancel(); checkpointTask = nil
        guard walDirty, let connection else { return }
        var logFrames: Int32 = 0, checkpointedFrames: Int32 = 0
        let rc = sqlite3_wal_checkpoint_v2(connection.db, nil, SQLITE_CHECKPOINT_PASSIVE, &logFrames, &checkpointedFrames)
        if rc == SQLITE_OK {
            checkpointCount += 1
            if logFrames <= 0 || checkpointedFrames >= logFrames {
                walDirty = false
            } else {
                markWALDirty()
            }
        }
    }

    /// FTS5 query for free text: each word becomes a quoted prefix term, all required. Nil when nothing is searchable.
    public static func matchQuery(_ text: String) -> String? {
        let words = terms(text)
        return words.isEmpty ? nil : words.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    // MARK: Extraction

    /// Only the fields the index needs; decoding skips presentation detail and tool output.
    private struct LightSnapshot: Decodable {
        struct Item: Decodable {
            struct Presentation: Decodable { let timing: ResponseTiming?; let origin: MessageOrigin? }
            let kind: AgentTranscriptItem.Kind
            let text: String
            let presentation: Presentation?
        }
        let version: Int
        let conversation: ConversationID
        let source: AgentSessionReference
        let items: [Item]
    }

    struct Message: Equatable { var role: String; var text: String; var date: Date?; var origin: MessageOrigin? = nil }

    static func messages(_ data: Data?, info: ChatInfo, decoder: JSONDecoder) -> [Message] {
        guard let data, let snapshot = try? decoder.decode(LightSnapshot.self, from: data),
              snapshot.version == AgentTranscriptSnapshot.schemaVersion, snapshot.conversation.value == info.id,
              snapshot.source == info.session else { return [] }
        return snapshot.items.compactMap { item in
            guard item.kind == .user || item.kind == .assistant else { return nil }
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return Message(role: item.kind.rawValue, text: text.count > messageLimit ? String(text.prefix(messageLimit)) : text,
                           date: item.presentation?.timing?.completedAt, origin: item.presentation?.origin)
        }
    }

    // MARK: Storage

    /// One searchable row of `messages`; header rows carry negative positions.
    private struct MessageRow { var position: Int; var role: String; var date: Double?; var text: String; var origin: String? = nil }

    /// `chat_id` is unindexed in the FTS5 table, so deletes go through the rowids recorded in `message_rows`
    /// instead of scanning every message. Positions below `?` select the rows: 0 for the header only.
    static let deleteMessagesSQL = "DELETE FROM messages WHERE rowid IN (SELECT row FROM message_rows WHERE chat_id=? AND position<?)"
    private static let deleteRecordsSQL = "DELETE FROM message_rows WHERE chat_id=? AND position<?"

    /// Writes the chat's row, its header rows and its messages from position `from` on; earlier ones are already stored.
    private static func insertChat(_ conn: Connection, _ info: ChatInfo, messages: [Message], from: Int) throws {
        let first = messages.first { $0.role == "user" }.map { String($0.text.prefix(300)) } ?? ""
        // 0 when no message carries a time; date filters then rely on the last activity alone.
        let started = messages.lazy.compactMap(\.date).first?.timeIntervalSince1970 ?? 0
        try cachedStep(conn, """
            INSERT INTO chats (id, project_id, project, project_path, title, agent, archived, updated, summary, content_updated, started, message_count, first_request)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
            """, [info.id, info.projectID, info.project, info.projectPath, info.title, info.agent, info.archived ? 1 : 0,
                  info.updated.timeIntervalSince1970, info.summary, info.updated.timeIntervalSince1970, started, messages.count, first])
        let rows = messages.enumerated().dropFirst(from).map { position, message in
            MessageRow(position: position, role: message.role, date: message.date?.timeIntervalSince1970, text: message.text,
                       origin: message.origin?.rawValue)
        }
        try insertMessages(conn, chatID: info.id, headerRows(info) + rows)
    }

    /// Title and summary are searchable rows with negative positions, so a title match ranks with the text.
    private static func headerRows(_ info: ChatInfo) -> [MessageRow] {
        var rows = [MessageRow(position: -1, role: "title", date: nil, text: info.title)]
        if !info.summary.isEmpty { rows.append(MessageRow(position: -2, role: "summary", date: nil, text: info.summary)) }
        return rows
    }

    /// Every inserted message records its rowid, which later deletes look up by chat.
    private static func insertMessages(_ conn: Connection, chatID: String, _ rows: [MessageRow]) throws {
        let insert = try conn.statement("INSERT INTO messages (chat_id, position, role, date, text, origin) VALUES (?,?,?,?,?,?)")
        let record = try conn.statement("INSERT INTO message_rows (chat_id, row, position) VALUES (?,?,?)")
        defer {
            sqlite3_reset(insert); sqlite3_clear_bindings(insert)
            sqlite3_reset(record); sqlite3_clear_bindings(record)
        }
        for row in rows {
            try step(insert, [chatID, row.position, row.role, row.date, row.text, row.origin])
            try step(record, [chatID, Int(sqlite3_last_insert_rowid(conn.db)), row.position])
        }
    }

    private static func deleteMessages(_ conn: Connection, id: String, below position: Int) throws {
        try cachedStep(conn, deleteMessagesSQL, [id, position])
        try cachedStep(conn, deleteRecordsSQL, [id, position])
    }

    private static func removeRows(_ conn: Connection, id: String) throws {
        try deleteMessages(conn, id: id, below: Int.max)
        try cachedStep(conn, "DELETE FROM chats WHERE id=?", [id])
        try cachedStep(conn, "DELETE FROM message_digests WHERE chat_id=?", [id])
    }

    /// FNV-1a over role, origin, text and time of the first `prefix` messages and of all of them: an equal prefix digest
    /// means the stored messages are still the transcript's first ones.
    static func digests(_ messages: [Message], prefix: Int) -> (prefix: String, all: String) {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ byte: UInt8) { hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3 }
        var atPrefix = prefix == 0 ? String(hash, radix: 16) : ""
        for (offset, message) in messages.enumerated() {
            for byte in message.role.utf8 { mix(byte) }
            mix(0x1f)
            for byte in (message.origin?.rawValue ?? "").utf8 { mix(byte) }
            mix(0x1f)
            for byte in message.text.utf8 { mix(byte) }
            mix(0x1f)
            if let date = message.date {
                var bits = date.timeIntervalSince1970.bitPattern
                for _ in 0..<8 { mix(UInt8(truncatingIfNeeded: bits)); bits >>= 8 }
            } else { mix(0xff) }
            mix(0x1e)
            if offset + 1 == prefix { atPrefix = String(hash, radix: 16) }
        }
        return (atPrefix, String(hash, radix: 16))
    }

    /// Returns free pages to the file system once deletes have left a megabyte of them (the file uses incremental
    /// auto-vacuum since schema 3).
    private static func reclaimFreePages(_ conn: Connection) throws {
        var free = 0
        try cachedQuery(conn, "PRAGMA freelist_count") { free = $0.int(0) }
        if free >= 256 { try exec(conn.db, "PRAGMA incremental_vacuum") }
    }

    /// Runs `operation` on the actor's connection, opening it on the first call. A failed call drops the handle,
    /// so a broken connection is replaced on the next call instead of being reused.
    private func withDatabase<T>(_ operation: (Connection) throws -> T) throws -> T {
        let connection = try connection ?? open()
        do { return try operation(connection) }
        catch {
            checkpointTask?.cancel(); checkpointTask = nil; walDirty = false
            self.connection = nil
            throw error
        }
    }

    private func open() throws -> Connection {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var db: OpaquePointer?
        guard sqlite3_open(file.path, &db) == SQLITE_OK, let db else { if let db { sqlite3_close(db) }; throw Self.failure }
        let connection = Connection(db: db)
        sqlite3_busy_timeout(db, 5000)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        // Readers in other processes (the chat tools) keep working while this process writes.
        // Write PRAGMAs strictly on writer (Decisions #2 & #7; no mmap_size).
        try Self.exec(db, "PRAGMA journal_mode=WAL")
        try Self.exec(db, "PRAGMA synchronous=NORMAL")
        try Self.exec(db, "PRAGMA temp_store=MEMORY")
        try Self.exec(db, "PRAGMA cache_size=-16000")
        try Self.exec(db, "PRAGMA journal_size_limit=33554432")
        try Self.exec(db, "PRAGMA wal_autocheckpoint=1000")
        try Self.exec(db, "PRAGMA checkpoint_fullfsync=OFF")
        Perf.logSQLitePragmas(name: "ChatSearchIndex.writer", db: db)
        var version: String?
        if (try? Self.query(db, "SELECT value FROM meta WHERE key='schema'", [], { version = $0.text(0) })) == nil || version != Self.schemaVersion {
            let drop = """
                DROP TABLE IF EXISTS message_digests; DROP TABLE IF EXISTS message_rows; DROP TABLE IF EXISTS messages;
                DROP TABLE IF EXISTS chats; DROP TABLE IF EXISTS meta;
                """
            var vacuum = 0
            try Self.query(db, "PRAGMA auto_vacuum") { vacuum = $0.int(0) }
            if vacuum != 2 {
                // Incremental auto-vacuum takes effect through VACUUM, which also drops the old file's free pages.
                try Self.transaction(db) { try Self.exec(db, drop) }
                try Self.exec(db, "PRAGMA auto_vacuum=INCREMENTAL")
                try Self.exec(db, "VACUUM")
            }
            // One transaction, so a reader on another connection sees either the old tables or the new ones.
            try Self.transaction(db) { try Self.exec(db, drop + """
                CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
                CREATE TABLE chats (id TEXT PRIMARY KEY, project_id TEXT NOT NULL, project TEXT NOT NULL, project_path TEXT NOT NULL,
                    title TEXT NOT NULL, agent TEXT NOT NULL, archived INTEGER NOT NULL, updated REAL NOT NULL, summary TEXT NOT NULL,
                    content_updated REAL NOT NULL, started REAL NOT NULL, message_count INTEGER NOT NULL, first_request TEXT NOT NULL);
                CREATE VIRTUAL TABLE messages USING fts5(chat_id UNINDEXED, position UNINDEXED, role UNINDEXED, date UNINDEXED, text, origin UNINDEXED,
                    tokenize='unicode61 remove_diacritics 2');
                CREATE TABLE message_rows (chat_id TEXT NOT NULL, row INTEGER NOT NULL, position INTEGER NOT NULL);
                CREATE INDEX message_rows_chat ON message_rows (chat_id);
                CREATE TABLE message_digests (chat_id TEXT PRIMARY KEY, digest TEXT NOT NULL);
                INSERT INTO meta (key, value) VALUES ('schema', '\(Self.schemaVersion)');
                """) }
        }
        self.connection = connection
        return connection
    }

    static let failure = ClientFailure(L10n.text("Не удалось открыть индекс поиска по чатам", "Could not open the chat search index"))

    private static func exec(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    private static func transaction(_ db: OpaquePointer, _ body: () throws -> Void) throws {
        try exec(db, "BEGIN IMMEDIATE")
        do { try body(); try exec(db, "COMMIT") } catch { try? exec(db, "ROLLBACK"); throw error }
    }

    private struct Row {
        let statement: OpaquePointer
        var count: Int32 { sqlite3_column_count(statement) }
        func text(_ column: Int32) -> String { sqlite3_column_text(statement, column).map { String(cString: $0) } ?? "" }
        func double(_ column: Int32) -> Double { sqlite3_column_double(statement, column) }
        func int(_ column: Int32) -> Int { Int(sqlite3_column_int64(statement, column)) }
    }

    private static func prepare(_ db: OpaquePointer, _ sql: String, _ body: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw failure }
        try body(statement)
    }

    private static func bind(_ statement: OpaquePointer, _ values: [Any?]) {
        sqlite3_reset(statement); sqlite3_clear_bindings(statement)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case let value as String: _ = value.withCString { sqlite3_bind_text(statement, index, $0, -1, transient) }
            case let value as Int: sqlite3_bind_int64(statement, index, Int64(value))
            case let value as Double: sqlite3_bind_double(statement, index, value)
            default: sqlite3_bind_null(statement, index)
            }
        }
    }

    private static func step(_ statement: OpaquePointer, _ values: [Any?]) throws {
        bind(statement, values)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw failure }
    }

    private static func cachedStep(_ conn: Connection, _ sql: String, _ values: [Any?]) throws {
        let statement = try conn.statement(sql)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        try step(statement, values)
    }

    private static func cachedQuery(_ conn: Connection, _ sql: String, _ values: [Any?] = [], _ each: (Row) -> Void) throws {
        try cachedQueryWhile(conn, sql, values) { each($0); return true }
    }

    /// Steps a cached statement until rows end or `each` returns false; always resets and clears bindings on exit
    /// so no read transaction remains open between calls.
    private static func cachedQueryWhile(_ conn: Connection, _ sql: String, _ values: [Any?], _ each: (Row) -> Bool) throws {
        let statement = try conn.statement(sql)
        defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
        bind(statement, values)
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return }
            guard result == SQLITE_ROW else { throw failure }
            guard each(Row(statement: statement)) else { return }
        }
    }

    private static func query(_ db: OpaquePointer, _ sql: String, _ values: [Any?] = [], _ each: (Row) -> Void) throws {
        try queryWhile(db, sql, values) { each($0); return true }
    }

    /// Steps until the rows end or `each` returns false.
    private static func queryWhile(_ db: OpaquePointer, _ sql: String, _ values: [Any?], _ each: (Row) -> Bool) throws {
        try prepare(db, sql) { statement in
            defer { sqlite3_reset(statement); sqlite3_clear_bindings(statement) }
            bind(statement, values)
            while true {
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return }
                guard result == SQLITE_ROW else { throw failure }
                guard each(Row(statement: statement)) else { return }
            }
        }
    }
}
