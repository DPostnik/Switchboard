import Foundation
import CryptoKit
import CSQLite
import AgentContract
import os

/// App-owned metadata, readable snapshots and portable work. Engines retain native execution state and credentials.
///
/// One SQLite connection lives for the actor's lifetime (WAL, busy timeout, one-time identity migration).
/// The decoded `app` state and the four most recently used transcripts are cached; `PRAGMA data_version`
/// detects commits by other connections and drops the caches. Items recorded by `recordTranscriptItem`
/// are merged in memory and written about a second later, but a chat that keeps recording is written at most once
/// every `flushInterval` (10 s): a long turn no longer rewrites its whole blob every second. Up to ~10 s of items can
/// be lost on a crash; the turn-end history refresh restores them from the agent. `flushTranscript(conversationID:)`
/// and `flushTranscripts()` write at once (chat switch, archive, deactivation, sleep, quit).
public actor AppStore {
    private let file: URL
    private static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "app-store")
    private static let transcriptCacheLimit = 4
    /// Wait after the first item recorded into a clean chat.
    private let flushDelay: Duration
    /// Minimum time between two scheduled writes of one chat while it keeps recording (a cap, not reset per item).
    private let flushInterval: Duration
    /// Maximum time between dirty writes and a passive WAL checkpoint (time-bounds `synchronous=NORMAL`).
    private let checkpointInterval: Duration

    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Owns the SQLite handle and its prepared statements; finalizes every statement strictly before closing.
    private final class Connection: @unchecked Sendable {
        let db: OpaquePointer
        private var statements: [String: OpaquePointer] = [:]
        init(_ db: OpaquePointer) { self.db = db }
        func statement(_ sql: String, failure: ClientFailure) throws -> OpaquePointer {
            if let cached = statements[sql] { return cached }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw failure }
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
    private var connection: Connection?
    /// `PRAGMA data_version` observed when the caches were last known to match the file.
    private var dataVersion: Int64?

    private struct ChatMeta {
        var session: AgentSessionReference?
        var archived: Bool
    }
    private struct CachedApp {
        var bytes: Data?
        var state: SavedState?
        var chatMeta: [String: ChatMeta]
        /// `insertion_seq` of each row of the `chats` table; empty before version 3.
        var chatSequence: [String: Int64]
        /// A database without an `app` row starts at version 3.
        var usesChatTable: Bool { (state?.identityVersion ?? 3) == 3 }
        init(bytes: Data?, state: SavedState?, chatSequence: [String: Int64] = [:]) {
            self.bytes = bytes
            self.state = state
            self.chatSequence = chatSequence
            if let state {
                var meta: [String: ChatMeta] = [:]
                meta.reserveCapacity(state.chats.count)
                for chat in state.chats {
                    meta[chat.id] = ChatMeta(session: chat.nativeSession, archived: chat.isArchived)
                }
                self.chatMeta = meta
            } else {
                self.chatMeta = [:]
            }
        }
    }
    private var app: CachedApp?

    private struct TranscriptEntry {
        var snapshot: AgentTranscriptSnapshot
        /// Pre-encoded `.sortedKeys` JSON bytes of `snapshot.items` from the last `materialized(_:)`,
        /// spliced into the stored blob to avoid encoding `items` twice; cleared after write.
        var itemsJSON: Data?
        /// Merged item list kept while recorded items are pending (dropped after their write, so a written entry holds one
        /// copy); `snapshotStale` marks a snapshot older than it.
        var items: [TranscriptItem]?
        var snapshotStale = false
        /// True while the snapshot (after materializing) has not been written.
        var dirty = false
        var capturedAt: Date
    }
    /// Small record next to each transcript blob; lets identical writes and late backfills be skipped without decoding the blob.
    private struct TranscriptStamp: Codable, Equatable {
        var revision: String
        var completeness: AgentTranscriptSnapshot.Completeness
        var capturedAt: Date
        /// True when no activity in the blob still carries a body (`ActivityRetention`); nil on stamps written before the rule.
        var reduced: Bool?
        init(_ snapshot: AgentTranscriptSnapshot) {
            revision = snapshot.revision; completeness = snapshot.completeness; capturedAt = snapshot.capturedAt
            reduced = ActivityRetention.isReduced(snapshot)
        }
        func matches(_ snapshot: AgentTranscriptSnapshot) -> Bool {
            revision == snapshot.revision && completeness == snapshot.completeness
        }
    }
    private var transcripts: [String: TranscriptEntry] = [:]
    /// Least recently used first.
    private var transcriptOrder: [String] = []
    private var stamps: [String: TranscriptStamp] = [:]
    private var flushTasks: [String: Task<Void, Never>] = [:]
    /// When each chat's transcript was last written; the next scheduled flush waits until `flushInterval` after it.
    private var lastFlush: [String: ContinuousClock.Instant] = [:]
    /// Bumped on every transcript write or delete so readers can skip re-decoding unchanged transcripts.
    private var transcriptRevisions: [String: Int] = [:]
    /// Number of transcript blobs written to the file; exposed for tests.
    var transcriptWriteCount = 0
    /// Usage rows arrive with every token report of a streaming turn; they are written together after `usageDelay`.
    private let usageDelay: Duration
    private var pendingUsage: [String: Data] = [:]
    /// Bytes of each usage row as last written by this instance; a report that changes nothing is not written again.
    private var writtenUsage: [String: Data] = [:]
    private var usageFlushTask: Task<Void, Never>?
    /// Sorted keys: JSONEncoder's key order is not stable between calls, and app state and usage rows skip a write when
    /// the new bytes equal the stored ones.
    private static let stableEncoder: JSONEncoder = { let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys; return encoder }()
    /// Number of usage write transactions; exposed for tests.
    var usageWriteCount = 0
    /// Number of archive summary write transactions; exposed for tests.
    var archiveSummaryWriteCount = 0
    /// Committed writes of the `app` row and of the rows of the `chats` table; the migration to version 3 does not count.
    public private(set) var appSettingsWriteCount = 0
    public private(set) var chatRowUpsertCount = 0
    public private(set) var chatRowDeleteCount = 0
    private var walDirty = false
    private var checkpointTask: Task<Void, Never>?
    /// Number of passive WAL checkpoints executed; exposed for tests.
    var checkpointCount = 0

    public init(file: URL) { self.init(file: file, flushDelay: .seconds(1), flushInterval: .seconds(10)) }
    private let availableSpace: @Sendable (URL) -> Int64?
    private let now: @Sendable () -> Date
    /// Tests shorten the delays and replace the free disk space and the clock.
    init(file: URL, flushDelay: Duration = .seconds(1), flushInterval: Duration = .seconds(10), usageDelay: Duration = .seconds(2),
         checkpointInterval: Duration = .seconds(60), availableSpace: @escaping @Sendable (URL) -> Int64? = AppStore.freeBytes,
         now: @escaping @Sendable () -> Date = { Date() }) {
        self.file = file; self.flushDelay = flushDelay; self.flushInterval = flushInterval
        self.usageDelay = usageDelay; self.checkpointInterval = checkpointInterval
        self.availableSpace = availableSpace; self.now = now
    }
    deinit {
        for task in flushTasks.values { task.cancel() }
        usageFlushTask?.cancel()
        checkpointTask?.cancel()
    }
    public func transcriptRevision(conversationID: String) -> Int { transcriptRevisions[conversationID, default: 0] }

    // MARK: Connection

    private func withDatabase<T>(_ operation: (Connection) throws -> T) throws -> T {
        let conn = try openIfNeeded()
        try validateCaches(conn)
        do { return try operation(conn) } catch {
            if Self.needsReopen(sqlite3_errcode(conn.db)) { closeConnection() }
            throw error
        }
    }

    private func openIfNeeded() throws -> Connection {
        if let connection { return connection }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        var handle: OpaquePointer?
        guard sqlite3_open(file.path, &handle) == SQLITE_OK, let db = handle else {
            if let handle { sqlite3_close(handle) }
            throw ClientFailure(L10n.text("Не удалось открыть хранилище", "Could not open storage"))
        }
        let conn = Connection(db)
        sqlite3_busy_timeout(db, 5000)
        // WAL + NORMAL + 16 MiB cache + 32 MiB WAL cap (Decisions #2 & #7; no mmap_size).
        sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA temp_store=MEMORY", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA cache_size=-16000", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA journal_size_limit=33554432", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA wal_autocheckpoint=1000", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA checkpoint_fullfsync=OFF", nil, nil, nil)
        Perf.logSQLitePragmas(name: "AppStore", db: db)
        guard sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS state (key TEXT PRIMARY KEY, value BLOB NOT NULL)", nil, nil, nil) == SQLITE_OK else {
            throw ClientFailure(L10n.text("Не удалось подготовить хранилище", "Could not prepare storage"))
        }
        app = nil; stamps = [:]; dropCleanTranscripts()
        try migrateIdentities(conn)
        dataVersion = try Self.dataVersion(conn)
        connection = conn
        return conn
    }

    private func closeConnection() {
        checkpointTask?.cancel(); checkpointTask = nil; walDirty = false
        connection = nil; dataVersion = nil; app = nil; stamps = [:]
        dropCleanTranscripts()
    }

    private static func needsReopen(_ code: Int32) -> Bool {
        [SQLITE_MISUSE, SQLITE_IOERR, SQLITE_CORRUPT, SQLITE_NOTADB, SQLITE_CANTOPEN].contains(code & 0xff)
    }

    /// Commits by any other connection (another store instance or process) invalidate everything cached from the file.
    private func validateCaches(_ conn: Connection) throws {
        let version = try Self.dataVersion(conn)
        guard version != dataVersion else { return }
        dataVersion = version
        app = nil; stamps = [:]
        dropCleanTranscripts()
    }

    private static func dataVersion(_ conn: Connection) throws -> Int64 {
        let stmt = try conn.statement("PRAGMA data_version", failure: ClientFailure(L10n.text("Ошибка чтения", "Could not read data")))
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw ClientFailure(L10n.text("Ошибка чтения", "Could not read data"))
        }
        return sqlite3_column_int64(stmt, 0)
    }

    private func bytes(conn: Connection, key: String) throws -> Data? {
        let stmt = try conn.statement("SELECT value FROM state WHERE key=?", failure: ConversationIdentity.invalidStorage)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        _ = key.withCString { sqlite3_bind_text(stmt, 1, $0, -1, Self.sqliteTransient) }
        let result = sqlite3_step(stmt)
        if result == SQLITE_DONE { return nil }
        guard result == SQLITE_ROW, let data = sqlite3_column_blob(stmt, 0) else { throw ConversationIdentity.invalidStorage }
        return Data(bytes: data, count: Int(sqlite3_column_bytes(stmt, 0)))
    }

    private func transaction<T>(_ conn: Connection, begin: String = "BEGIN IMMEDIATE", failure: ClientFailure, _ body: () throws -> T) throws -> T {
        guard sqlite3_exec(conn.db, begin, nil, nil, nil) == SQLITE_OK else { throw failure }
        do {
            let result = try body()
            guard sqlite3_exec(conn.db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw failure }
            return result
        } catch {
            // The rollback resets the error code that `withDatabase` would look at.
            let isBroken = Self.needsReopen(sqlite3_errcode(conn.db))
            sqlite3_exec(conn.db, "ROLLBACK", nil, nil, nil)
            if isBroken { closeConnection() }
            throw error
        }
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
        guard walDirty, let conn = connection else { return }
        var logFrames: Int32 = 0, checkpointedFrames: Int32 = 0
        let rc = sqlite3_wal_checkpoint_v2(conn.db, nil, SQLITE_CHECKPOINT_PASSIVE, &logFrames, &checkpointedFrames)
        if rc == SQLITE_OK {
            checkpointCount += 1
            if logFrames <= 0 || checkpointedFrames >= logFrames {
                walDirty = false
            } else {
                markWALDirty()
            }
        }
    }

    /// Test seam: reads an in-process PRAGMA value from the live connection.
    func pragmaText(_ name: String) throws -> String? {
        try withDatabase { conn in
            var stmt: OpaquePointer?; defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(conn.db, "PRAGMA " + name, -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW,
                  let text = sqlite3_column_text(stmt, 0) else { return nil }
            return String(cString: text)
        }
    }

    /// Test seam: reports whether the connection currently holds an open SQLite transaction.
    func hasOpenTransaction() throws -> Bool {
        try withDatabase { conn in sqlite3_txn_state(conn.db, nil) != SQLITE_TXN_NONE }
    }

    // MARK: App state

    /// Copy of the file made before this build could overwrite values of a newer one; handed out once.
    private var downgradeBackup: URL?
    public func consumeDowngradeBackup() -> URL? {
        defer { downgradeBackup = nil }
        return downgradeBackup
    }

    private struct StoredApp {
        var bytes: Data
        var state: SavedState
        var chatSequence: [String: Int64] = [:]
    }

    /// Reads the `app` row and, from version 3, the `chats` table in one snapshot. Nil when nothing is stored.
    private func readApp(_ conn: Connection) throws -> StoredApp? {
        guard sqlite3_get_autocommit(conn.db) != 0 else { return try decodeApp(conn) }
        return try transaction(conn, begin: "BEGIN", failure: ConversationIdentity.invalidStorage) { try decodeApp(conn) }
    }

    /// Every read of the app state goes through here, so no write can precede the backup: a failed backup fails the read,
    /// and writes need a successful read first.
    private func decodeApp(_ conn: Connection) throws -> StoredApp? {
        guard let data = try bytes(conn: conn, key: "app") else { return nil }
        let report = DowngradeReport(), decoder = JSONDecoder()
        decoder.userInfo[SavedState.downgradeReportKey] = report
        var stored = StoredApp(bytes: data, state: try decoder.decode(SavedState.self, from: data))
        if stored.state.identityVersion == 3 {
            (stored.state.chats, stored.chatSequence) = try readChats(conn, decoder: decoder)
        }
        if report.isLossy { downgradeBackup = try backUpBeforeDowngrade() }
        return stored
    }

    private func readChats(_ conn: Connection, decoder: JSONDecoder) throws -> ([Chat], [String: Int64]) {
        let stmt = try conn.statement("SELECT id, insertion_seq, payload FROM chats ORDER BY insertion_seq ASC", failure: ConversationIdentity.invalidStorage)
        defer { sqlite3_reset(stmt) }
        var chats: [Chat] = [], sequence: [String: Int64] = [:]
        var result = sqlite3_step(stmt)
        while result == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0), let payload = sqlite3_column_blob(stmt, 2) else { throw ConversationIdentity.invalidStorage }
            let chat = try decoder.decode(Chat.self, from: Data(bytes: payload, count: Int(sqlite3_column_bytes(stmt, 2))))
            guard chat.id == String(cString: id) else { throw ConversationIdentity.invalidStorage }
            chats.append(chat)
            sequence[chat.id] = sqlite3_column_int64(stmt, 1)
            result = sqlite3_step(stmt)
        }
        guard result == SQLITE_DONE else { throw ConversationIdentity.invalidStorage }
        return (chats, sequence)
    }

    /// The backup API includes commits that are still in the WAL. It reads through its own connection because the store's
    /// may hold a write transaction here, which the API refuses. An earlier backup is replaced only by a complete new one.
    private func backUpBeforeDowngrade() throws -> URL {
        let target = file.appendingPathExtension("pre-downgrade-backup")
        let partial = target.appendingPathExtension(UUID().uuidString)
        var source: OpaquePointer?, copy: OpaquePointer?
        var copied = false
        if sqlite3_open_v2(file.path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
           sqlite3_open(partial.path, &copy) == SQLITE_OK {
            sqlite3_busy_timeout(source, 5000)
            if let backup = sqlite3_backup_init(copy, "main", source, "main") {
                let step = sqlite3_backup_step(backup, -1)
                copied = sqlite3_backup_finish(backup) == SQLITE_OK && step == SQLITE_DONE
            }
        }
        sqlite3_close(source)
        copied = sqlite3_close(copy) == SQLITE_OK && copied
        guard copied, rename(partial.path, target.path) == 0 else {
            try? FileManager.default.removeItem(at: partial)
            throw ClientFailure(L10n.text(
                "Данные сохранила более новая версия Switchboard, а сделать их копию не удалось. Чтобы ничего не потерять, данные не открыты. Освободи место на диске и перезапусти приложение.",
                "A newer version of Switchboard saved this data, and it could not be backed up. The data was not opened, so nothing is lost. Free up disk space and restart the app."))
        }
        return target
    }

    static let freeBytes: @Sendable (URL) -> Int64? = { folder in
        ((try? FileManager.default.attributesOfFileSystem(forPath: folder.path))?[.systemFreeSize] as? NSNumber)?.int64Value
    }

    /// Copies the database to `destination` before a restart that may be rolled back. The caller writes pending items first.
    /// The copy is complete or absent: it gets its name only after every page is written.
    public func backupForRestart(to destination: URL, timeout: Duration = .seconds(10), minimumFreeBytes: Int64? = nil,
                                 availableSpace: (@Sendable (URL) -> Int64?)? = nil) throws {
        let clock = ContinuousClock(), deadline = clock.now + timeout, manager = FileManager.default
        let folder = destination.deletingLastPathComponent()
        let timedOut = ClientFailure(L10n.text("Копия данных перед перезапуском не готова за отведённое время",
                                               "The data backup before the restart took too long"))
        let failed = ClientFailure(L10n.text("Не удалось сделать копию данных перед перезапуском", "Could not back up the data before the restart"))
        try withDatabase { conn in
            try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            func size(_ path: String) -> Int64 { ((try? manager.attributesOfItem(atPath: path))?[.size] as? NSNumber)?.int64Value ?? 0 }
            let required = max(3 * (size(file.path) + size(file.path + "-wal")) + 512 * 1024 * 1024, minimumFreeBytes ?? 0)
            let free = (availableSpace ?? self.availableSpace)(folder)
            guard let free, free >= required else {
                throw ClientFailure(L10n.text("Мало места на диске для копии данных перед перезапуском",
                                              "Not enough disk space to back up the data before the restart"))
            }
            // Another reader may block the checkpoint; the copy includes the write-ahead log either way.
            sqlite3_busy_timeout(conn.db, 1000)
            sqlite3_exec(conn.db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
            sqlite3_busy_timeout(conn.db, 5000)

            try Self.copyPages(of: conn.db, to: destination, deadline: deadline, timedOut: timedOut, failed: failed)
        }
    }

    /// Copies a database that others may be writing, commits in its write-ahead log included. It reads through its own
    /// read-only connection; the copy is complete or absent, and an older file at `destination` is replaced only by a complete one.
    public static func backupSQLiteFile(from source: URL, to destination: URL, timeout: Duration = .seconds(30)) throws {
        let deadline = ContinuousClock().now + timeout
        let failed = ClientFailure(L10n.text("Не удалось сделать копию базы \(source.lastPathComponent)", "Could not back up the database \(source.lastPathComponent)"))
        let timedOut = ClientFailure(L10n.text("Копия базы \(source.lastPathComponent) не готова за отведённое время",
                                               "The backup of the database \(source.lastPathComponent) took too long"))
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(source.path, &handle, SQLITE_OPEN_READONLY, nil)
        defer { sqlite3_close(handle) }
        guard opened == SQLITE_OK, let db = handle else { throw failed }
        sqlite3_busy_timeout(db, 5000)
        // One read transaction for the whole copy: otherwise every commit of the app starts the copy again.
        guard sqlite3_exec(db, "BEGIN; SELECT count(*) FROM sqlite_master", nil, nil, nil) == SQLITE_OK else { throw failed }
        try copyPages(of: db, to: destination, deadline: deadline, timedOut: timedOut, failed: failed)
    }

    private static func copyPages(of source: OpaquePointer, to destination: URL, deadline: ContinuousClock.Instant,
                                  timedOut: ClientFailure, failed: ClientFailure) throws {
        let clock = ContinuousClock(), manager = FileManager.default
        let partial = destination.appendingPathExtension("partial-" + UUID().uuidString)
        var finished = false
        defer {
            if !finished { for suffix in ["", "-journal", "-wal", "-shm"] { try? manager.removeItem(atPath: partial.path + suffix) } }
        }
        guard manager.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw failed }
        var handle: OpaquePointer?
        let opened = sqlite3_open(partial.path, &handle)
        var copyIsOpen = true
        defer { if copyIsOpen { sqlite3_close(handle) } }
        guard opened == SQLITE_OK, let copy = handle, let backup = sqlite3_backup_init(copy, "main", source, "main") else { throw failed }
        var step = SQLITE_OK
        while step != SQLITE_DONE {
            guard clock.now < deadline else { sqlite3_backup_finish(backup); throw timedOut }
            step = sqlite3_backup_step(backup, 1024)
            switch step {
            case SQLITE_OK, SQLITE_DONE: break
            case SQLITE_BUSY, SQLITE_LOCKED: usleep(10_000)
            default: sqlite3_backup_finish(backup); throw failed
            }
        }
        let copied = sqlite3_backup_finish(backup) == SQLITE_OK
        copyIsOpen = false
        guard sqlite3_close(copy) == SQLITE_OK, copied else { throw failed }
        guard clock.now < deadline else { throw timedOut }
        guard rename(partial.path, destination.path) == 0 else { throw failed }
        finished = true
    }

    /// Copy of the database as it was before the chats moved into their own table.
    public nonisolated var preV3BackupURL: URL { file.appendingPathExtension("pre-v3") }
    public static let preV3BackupMaxAge: TimeInterval = 14 * 24 * 3600

    /// Deletes the copy made before version 3 once it is `maxAge` old or a remote backup of the version 3 database is
    /// verified. Returns true when it was deleted.
    @discardableResult
    public func cleanupPreV3BackupIfEligible(verifiedRemoteBackup: Bool = false, maxAge: TimeInterval = AppStore.preV3BackupMaxAge) -> Bool {
        guard FileManager.default.fileExists(atPath: preV3BackupURL.path),
              let cached = try? withDatabase({ try cachedApp($0) }) else { return false }
        return removePreV3Backup(storedVersion: cached.state?.identityVersion, verifiedRemoteBackup: verifiedRemoteBackup, maxAge: maxAge)
    }
    private func removePreV3Backup(storedVersion: Int?, verifiedRemoteBackup: Bool = false, maxAge: TimeInterval = AppStore.preV3BackupMaxAge) -> Bool {
        let manager = FileManager.default
        guard storedVersion == 3,
              let made = (try? manager.attributesOfItem(atPath: preV3BackupURL.path))?[.modificationDate] as? Date,
              verifiedRemoteBackup || now().timeIntervalSince(made) >= maxAge else { return false }
        do { try manager.removeItem(at: preV3BackupURL) } catch {
            Self.log.error("Could not delete the pre-v3 copy: \(error.localizedDescription, privacy: .public)")
            return false
        }
        return true
    }

    /// The write-ahead log can grow to the size of the database during the migration, next to the copy itself.
    private func backUpBeforeVersion3(_ conn: Connection) throws {
        let required = 2 * databaseFileBytes() + 256 * 1024 * 1024
        guard let free = availableSpace(file.deletingLastPathComponent()), free >= required else {
            throw ClientFailure(L10n.text(
                "Мало места на диске для обновления хранилища чатов. Данные не изменены. Освободи место и перезапусти приложение.",
                "Not enough disk space to update the chat storage. The data was not changed. Free up disk space and restart the app."))
        }
        try Self.copyPages(of: conn.db, to: preV3BackupURL, deadline: ContinuousClock().now + .seconds(120),
            timedOut: ClientFailure(L10n.text("Копия данных перед обновлением хранилища не готова за отведённое время. Данные не изменены.",
                                              "The data backup before the storage update took too long. The data was not changed.")),
            failed: ClientFailure(L10n.text("Не удалось сделать копию данных перед обновлением хранилища. Данные не изменены.",
                                            "Could not back up the data before the storage update. The data was not changed.")))
    }

    /// Never called for a database that is already at version 3: its missing table is damage, not an empty chat list.
    private func createChatTable(_ conn: Connection) throws {
        guard sqlite3_exec(conn.db, """
            CREATE TABLE IF NOT EXISTS chats (id TEXT PRIMARY KEY, insertion_seq INTEGER NOT NULL, payload BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_chats_seq ON chats(insertion_seq);
            """, nil, nil, nil) == SQLITE_OK else {
            throw ClientFailure(L10n.text("Не удалось подготовить хранилище", "Could not prepare storage"))
        }
    }

    /// Brings the database to version 3, where the chats have their own table. All old IDs become app IDs without renaming.
    /// Existing job JSON references therefore remain valid throughout the SQLite transaction, including a crash.
    /// Runs once per connection and seeds the state cache.
    private func migrateIdentities(_ conn: Connection) throws {
        guard let existing = try readApp(conn) else {
            try createChatTable(conn)
            app = CachedApp(bytes: nil, state: nil)
            return
        }
        // Refuses an unsupported or damaged state before anything is written.
        let state = try ConversationIdentity.migrated(existing.state)
        if state.identityVersion == 3 {
            app = CachedApp(bytes: existing.bytes, state: state, chatSequence: existing.chatSequence)
            _ = removePreV3Backup(storedVersion: 3)
            return
        }
        try backUpBeforeVersion3(conn)
        app = try transaction(conn, failure: ConversationIdentity.invalidStorage) {
            // Re-read after acquiring the write lock; another process may have migrated.
            guard let current = try readApp(conn) else { throw ConversationIdentity.invalidStorage }
            var migrated = try ConversationIdentity.migrated(current.state)
            if migrated.identityVersion == 3 { return CachedApp(bytes: current.bytes, state: migrated, chatSequence: current.chatSequence) }
            if (current.state.identityVersion ?? 1) < 2 { try settleArchiveSummaries(conn) }
            migrated.identityVersion = 3
            try createChatTable(conn)
            // Rows left by a version 3 database whose `app` row an older build replaced are not part of this state.
            guard sqlite3_exec(conn.db, "DELETE FROM chats", nil, nil, nil) == SQLITE_OK else { throw ConversationIdentity.invalidStorage }
            var sequence: [String: Int64] = [:]
            for (index, chat) in migrated.chats.enumerated() {
                sequence[chat.id] = Int64(index + 1)
                try putChatRow(conn, chat, sequence: Int64(index + 1))
            }
            var row = migrated
            row.chats = []
            let bytes = try Self.stableEncoder.encode(row)
            try putRaw(conn, key: "app", bytes: bytes)
            return CachedApp(bytes: bytes, state: migrated, chatSequence: sequence)
        }
    }
    /// Summary work that a build before version 2 left unfinished does not continue.
    private func settleArchiveSummaries(_ conn: Connection) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(conn.db, "SELECT key,value FROM state WHERE key LIKE 'archiveSummary:%'", -1, &statement, nil) == SQLITE_OK else { throw ConversationIdentity.invalidStorage }
        var summaries: [(String, ArchiveSummaryRecord)] = []
        defer { sqlite3_finalize(statement) }
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            guard let key = sqlite3_column_text(statement, 0), let bytes = sqlite3_column_blob(statement, 1) else { throw ConversationIdentity.invalidStorage }
            var record = try JSONDecoder().decode(ArchiveSummaryRecord.self,
                from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 1))))
            let storageKey = String(cString: key)
            guard storageKey == "archiveSummary:" + record.threadID else { throw ConversationIdentity.invalidStorage }
            if record.status == .generating { record.status = .uncertain }
            else if record.status == .queued || record.status == .reading { record.status = .stale }
            summaries.append((storageKey, record))
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw ConversationIdentity.invalidStorage }
        for (key, record) in summaries { try putRaw(conn, key: key, bytes: JSONEncoder().encode(record)) }
    }

    private func cachedApp(_ conn: Connection) throws -> CachedApp {
        if let app { return app }
        let loaded: CachedApp
        if let stored = try readApp(conn) {
            loaded = CachedApp(bytes: stored.bytes, state: try ConversationIdentity.migrated(stored.state), chatSequence: stored.chatSequence)
        } else { loaded = CachedApp(bytes: nil, state: nil) }
        app = loaded
        return loaded
    }

    /// `state` with the version of the open database, and its `app` row. A database of version 3 keeps the chats in their
    /// own table; one that another build put back to version 2 stays there until the next open migrates it.
    private func appRow(_ conn: Connection, _ state: SavedState) throws -> (state: SavedState, bytes: Data) {
        var state = state
        let usesChatTable = try cachedApp(conn).usesChatTable
        state.identityVersion = usesChatTable ? 3 : 2
        var row = state
        if usesChatTable { row.chats = [] }
        return (state, try Self.stableEncoder.encode(row))
    }

    private struct ChatRowChanges {
        var upserts: [(chat: Chat, sequence: Int64)] = []
        var deletes: [String] = []
        /// `insertion_seq` of every chat after the write.
        var sequence: [String: Int64] = [:]
        var isEmpty: Bool { upserts.isEmpty && deletes.isEmpty }
    }
    /// Rows of the `chats` table that differ from the stored ones. A kept chat keeps its number, a new one gets the next.
    private static func chatRowChanges(from cached: CachedApp, to chats: [Chat]) -> ChatRowChanges {
        let stored = Dictionary((cached.state?.chats ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var changes = ChatRowChanges(), last = cached.chatSequence.values.max() ?? 0
        for chat in chats {
            let sequence: Int64
            if let kept = cached.chatSequence[chat.id] { sequence = kept } else { last += 1; sequence = last }
            changes.sequence[chat.id] = sequence
            if stored[chat.id] != chat { changes.upserts.append((chat, sequence)) }
        }
        changes.deletes = cached.chatSequence.keys.filter { changes.sequence[$0] == nil }
        return changes
    }

    private struct AppWriteResult {
        var cached: CachedApp
        var wroteApp = true
        var chatUpserts = 0
        var chatDeletes = 0
    }
    /// Call it only after the commit: a rolled back write changes neither the cache nor the counters.
    private func apply(_ result: AppWriteResult) {
        app = result.cached
        if result.wroteApp { appSettingsWriteCount += 1 }
        chatRowUpsertCount += result.chatUpserts
        chatRowDeleteCount += result.chatDeletes
    }
    /// Identity check against the stored state, then the write. Call it inside a write transaction, before its other
    /// writes; the caller passes the result to `apply` after the commit.
    private func putApp(_ conn: Connection, _ prepared: (state: SavedState, bytes: Data)) throws -> AppWriteResult {
        // Another connection may have committed before the write lock was taken.
        try validateCaches(conn)
        let cached = try cachedApp(conn)
        let row = cached.usesChatTable == (prepared.state.identityVersion == 3) ? prepared : try appRow(conn, prepared.state)
        let previous = cached.chatMeta
        if !previous.isEmpty {
            for chat in row.state.chats {
                if let existing = previous[chat.id] {
                    // Only a wakeup log gets its engine session later (`save(_:movingTranscriptOf:to:)`).
                    guard existing.session == chat.nativeSession || chat.isWakeupAudit else { throw ConversationIdentity.invalidStorage }
                }
            }
        }
        guard cached.usesChatTable else {
            try putRaw(conn, key: "app", bytes: row.bytes)
            return AppWriteResult(cached: CachedApp(bytes: row.bytes, state: row.state))
        }
        let wroteApp = cached.bytes != row.bytes
        if wroteApp { try putRaw(conn, key: "app", bytes: row.bytes) }
        let changes = Self.chatRowChanges(from: cached, to: row.state.chats)
        for id in changes.deletes { try deleteChatRow(conn, id) }
        for (chat, sequence) in changes.upserts { try putChatRow(conn, chat, sequence: sequence) }
        return AppWriteResult(cached: CachedApp(bytes: row.bytes, state: row.state, chatSequence: changes.sequence),
                              wroteApp: wroteApp, chatUpserts: changes.upserts.count, chatDeletes: changes.deletes.count)
    }

    private func checkIdentity(_ conn: Connection, conversationID: String, source: AgentSessionReference) throws {
        guard let meta = try cachedApp(conn).chatMeta[conversationID], meta.session == source else {
            throw ConversationIdentity.invalidStorage
        }
    }

    public func load() throws -> SavedState {
        try withDatabase { conn in try cachedApp(conn).state ?? SavedState() }
    }
    public func save(_ state: SavedState) throws {
        var timing = Perf.Phases()
        let migrated = try ConversationIdentity.migrated(state)
        let count = try withDatabase { conn in
            let row = try appRow(conn, migrated), cached = try cachedApp(conn)
            timing.mark("encode")
            if cached.bytes == row.bytes, !cached.usesChatTable || Self.chatRowChanges(from: cached, to: row.state.chats).isEmpty { return row.bytes.count }
            let written = try transaction(conn, failure: ClientFailure(L10n.text("Не удалось сохранить состояние", "Could not save state"))) {
                try putApp(conn, row)
            }
            apply(written)
            return row.bytes.count
        }
        timing.mark("write")
        timing.log("state.save bytes=\(count)")
    }
    /// Saves a state in which the chat has another engine session, together with the chat's transcript under that session: a
    /// transcript of any other one is refused.
    public func save(_ state: SavedState, movingTranscriptOf id: String, to source: AgentSessionReference) throws {
        let migrated = try ConversationIdentity.migrated(state)
        try withDatabase { conn in
            let row = try appRow(conn, migrated)
            let moved = try transcriptEntry(conn, id).map { _ in
                let old = try materialized(id).snapshot
                return AgentTranscriptSnapshot(conversation: old.conversation, source: source, revision: old.revision, capturedAt: old.capturedAt,
                                               completeness: old.completeness, items: old.items)
            }
            let written = try transaction(conn, failure: ClientFailure(L10n.text("Не удалось сохранить историю чата", "Could not save the chat history"))) {
                let saved = try putApp(conn, row)
                guard let moved else { return saved }
                try putRaw(conn, key: "transcript:" + id, bytes: TranscriptBlobCodec.encode(JSONEncoder().encode(moved)))
                try putRaw(conn, key: "transcript-revision:" + id, bytes: JSONEncoder().encode(TranscriptStamp(moved)))
                return saved
            }
            apply(written)
            guard let moved else { return }
            cancelFlush(id)
            stamps[id] = TranscriptStamp(moved)
            try insertEntry(conn, id, TranscriptEntry(snapshot: moved, capturedAt: moved.capturedAt))
            transcriptRevisions[id, default: 0] += 1
        }
    }
    public func saveDeletingChat(_ state: SavedState, threadID: String, handoffID: UUID? = nil) throws {
        let migrated = try ConversationIdentity.migrated(state)
        let dropHandoff = handoffID.flatMap { id in
            migrated.chats.contains(where: { $0.handoffOrigin?.id == id }) ? nil : "handoff:" + id.uuidString
        }
        try withDatabase { conn in
            let row = try appRow(conn, migrated)
            guard sqlite3_exec(conn.db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
                throw ClientFailure(L10n.text("Не удалось начать удаление чата", "Could not begin deleting the chat"))
            }
            do {
                let saved = try putApp(conn, row)
                let stmt = try conn.statement(
                    "DELETE FROM state WHERE key=? OR key=? OR key=? OR key=? OR key=? OR key=? OR key=? OR key=? OR key=?",
                    failure: ClientFailure(L10n.text("Не удалось удалить метрики чата", "Could not delete chat metrics"))
                )
                defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
                let key = "usage:" + threadID
                _ = key.withCString { sqlite3_bind_text(stmt, 1, $0, -1, Self.sqliteTransient) }
                _ = ("timing:" + threadID).withCString { sqlite3_bind_text(stmt, 2, $0, -1, Self.sqliteTransient) }
                _ = ("archiveSummary:" + threadID).withCString { sqlite3_bind_text(stmt, 3, $0, -1, Self.sqliteTransient) }
                _ = ("transcript:" + threadID).withCString { sqlite3_bind_text(stmt, 4, $0, -1, Self.sqliteTransient) }
                _ = ("transcript-revision:" + threadID).withCString { sqlite3_bind_text(stmt, 5, $0, -1, Self.sqliteTransient) }
                _ = ("turnChanges:" + threadID).withCString { sqlite3_bind_text(stmt, 6, $0, -1, Self.sqliteTransient) }
                _ = ("coordinatorSent:" + threadID).withCString { sqlite3_bind_text(stmt, 8, $0, -1, Self.sqliteTransient) }
                _ = ("coordinatorDigests:" + threadID).withCString { sqlite3_bind_text(stmt, 9, $0, -1, Self.sqliteTransient) }
                if let dropHandoff {
                    _ = dropHandoff.withCString { sqlite3_bind_text(stmt, 7, $0, -1, Self.sqliteTransient) }
                } else {
                    sqlite3_bind_null(stmt, 7)
                }
                guard sqlite3_step(stmt) == SQLITE_DONE,
                      sqlite3_exec(conn.db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                    throw ClientFailure(L10n.text("Не удалось сохранить удаление чата", "Could not save the chat deletion"))
                }
                apply(saved)
                // Pending items and usage of a deleted chat are dropped with it.
                dropTranscript(threadID)
                pendingUsage[threadID] = nil; writtenUsage[threadID] = nil
                transcriptRevisions[threadID, default: 0] += 1
            } catch {
                sqlite3_exec(conn.db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }
    /// Coalesced: rows of every chat are written in one transaction `usageDelay` (2 s) after the first pending report, and
    /// a report identical to the row already written is skipped. `flushTranscripts()` (deactivation, sleep, quit) writes
    /// pending rows at once; a crash loses at most the last ~2 s of usage figures.
    public func saveUsage(threadID: String, snapshot: UsageSnapshot) throws {
        let bytes = try Self.stableEncoder.encode(snapshot)
        if pendingUsage[threadID] == nil, writtenUsage[threadID] == bytes { return }
        pendingUsage[threadID] = bytes
        guard usageFlushTask == nil else { return }
        usageFlushTask = Task { [weak self, usageDelay] in
            try? await Task.sleep(for: usageDelay)
            guard !Task.isCancelled else { return }
            await self?.flushUsage()
        }
    }
    /// Writes pending usage rows now. Failures are logged; the rows stay pending for the next flush.
    public func flushUsage() {
        usageFlushTask?.cancel(); usageFlushTask = nil
        let rows = pendingUsage.filter { writtenUsage[$0.key] != $0.value }
        guard !rows.isEmpty else { pendingUsage = [:]; return }
        do {
            try withDatabase { db in
                try transaction(db, failure: ClientFailure(L10n.text("Ошибка сохранения метрик", "Could not save metrics"))) {
                    for (id, bytes) in rows { try putRaw(db, key: "usage:" + id, bytes: bytes) }
                }
            }
            for (id, bytes) in rows { writtenUsage[id] = bytes }
            pendingUsage = [:]
            usageWriteCount += 1
        } catch {
            Self.log.error("Usage flush failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    public func loadArchiveSummaries() throws -> [String: ArchiveSummaryRecord] {
        try withDatabase { conn in
            // Binary range scan uses the PRIMARY KEY B-tree instead of full-table scanning transcript blobs (SQLite `LIKE` is case-insensitive).
            let stmt = try conn.statement(
                "SELECT value FROM state WHERE key >= 'archiveSummary:' AND key < 'archiveSummary;'",
                failure: ClientFailure(L10n.text("Не удалось прочитать итоги", "Could not read summaries"))
            )
            defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
            var result: [String: ArchiveSummaryRecord] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let bytes = sqlite3_column_blob(stmt, 0) else { continue }
                let value = try JSONDecoder().decode(ArchiveSummaryRecord.self,
                    from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
                result[value.threadID] = value
            }
            return result
        }
    }

    public func saveArchiveSummary(_ record: ArchiveSummaryRecord) throws {
        try put(key: "archiveSummary:" + record.threadID, bytes: JSONEncoder().encode(record))
        archiveSummaryWriteCount += 1
    }

    public func saveArchiveSummaries(_ records: [ArchiveSummaryRecord]) throws {
        try withDatabase { db in
            let failure = ClientFailure(L10n.text("Не удалось сохранить сводки архива", "Could not save archive summaries"))
            try transaction(db, failure: failure) {
                let encoder = JSONEncoder()
                for record in records {
                    try putRaw(db, key: "archiveSummary:" + record.threadID, bytes: encoder.encode(record))
                }
            }
        }
        archiveSummaryWriteCount += 1
    }

    /// The archive flag and durable pending work must commit together.
    public func saveArchivingChat(_ state: SavedState, summary: ArchiveSummaryRecord?) throws {
        try saveArchivingChats(state, summaries: summary.map { [$0] } ?? [])
    }
    public func saveArchivingChats(_ state: SavedState, summaries: [ArchiveSummaryRecord]) throws {
        let migrated = try ConversationIdentity.migrated(state)
        try withDatabase { db in
            let row = try appRow(db, migrated)
            let failure = ClientFailure(L10n.text("Не удалось сохранить архив", "Could not save archive"))
            let written = try transaction(db, failure: failure) {
                let saved = try putApp(db, row)
                for summary in summaries { try putRaw(db, key: "archiveSummary:" + summary.threadID, bytes: JSONEncoder().encode(summary)) }
                return saved
            }
            apply(written)
            // An archived chat records nothing more: its pending items are written now, not at the next interval.
            for chat in migrated.chats where chat.isArchived && transcripts[chat.id]?.dirty == true {
                do { try flushEntry(db, chat.id); cancelFlush(chat.id) }
                catch { Self.log.error("Transcript flush failed for \(chat.id, privacy: .public): \(error.localizedDescription, privacy: .public)") }
            }
        }
    }
    public func loadUsage() throws -> [String: UsageSnapshot] {
        flushUsage()
        return try withDatabase { conn in
            let stmt = try conn.statement(
                "SELECT key,value FROM state WHERE key >= 'usage:' AND key < 'usage;'",
                failure: ClientFailure(L10n.text("Ошибка чтения метрик", "Could not read metrics"))
            )
            defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
            var values: [String: UsageSnapshot] = [:]
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let key = sqlite3_column_text(stmt, 0), let bytes = sqlite3_column_blob(stmt, 1) {
                    let id = String(cString: key).dropFirst(6)
                    values[String(id)] = try JSONDecoder().decode(UsageSnapshot.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 1))))
                }
            }
            return values
        }
    }
    public func saveTiming(threadID: String, turnID: String, timing: ResponseTiming) throws {
        try withDatabase { conn in
            var timings: [String: ResponseTiming]
            if let data = try bytes(conn: conn, key: "timing:" + threadID) {
                timings = try JSONDecoder().decode([String: ResponseTiming].self, from: data)
            } else {
                timings = [:]
            }
            var stored = timing
            // Keep split `turnChanges:<id>` out of `timing:<id>` while preserving legacy embedded changes.
            if stored.changes != nil, try turnChanges(conn, threadID)[turnID] != nil {
                stored.changes = nil
            }
            timings[turnID] = stored
            try putRaw(conn, key: "timing:" + threadID, bytes: JSONEncoder().encode(timings))
        }
    }
    /// Timings with each turn's checkpoint changes attached; a turn with changes but no timing gets none.
    public func loadTimings(threadID: String) throws -> [String: ResponseTiming] {
        try withDatabase { conn in
            guard let data = try bytes(conn: conn, key: "timing:" + threadID) else { return [:] }
            var timings = try JSONDecoder().decode([String: ResponseTiming].self, from: data)
            for (turn, changes) in try turnChanges(conn, threadID) where timings[turn] != nil { timings[turn]?.changes = changes }
            return timings
        }
    }
    /// Kept apart from timings: the checkpoint finishes after the turn, and a late token update rewrites the timing.
    public func saveTurnChanges(threadID: String, turnID: String, changes: TurnChanges) throws {
        try withDatabase { conn in
            var all = try turnChanges(conn, threadID)
            all[turnID] = changes
            try putRaw(conn, key: "turnChanges:" + threadID, bytes: JSONEncoder().encode(all))
        }
    }
    private func turnChanges(_ conn: Connection, _ threadID: String) throws -> [String: TurnChanges] {
        guard let data = try bytes(conn: conn, key: "turnChanges:" + threadID) else { return [:] }
        return (try? JSONDecoder().decode([String: TurnChanges].self, from: data)) ?? [:]
    }

    // MARK: Coordinator messages

    /// Messages the coordinator sent to the chat, oldest first.
    public func loadCoordinatorSent(threadID: String) throws -> [CoordinatorSentMessageRecord] {
        try withDatabase { conn in try coordinatorSent(conn, threadID) }
    }
    /// Adds the record, or replaces the one of the same message.
    public func recordCoordinatorSent(_ record: CoordinatorSentMessageRecord, threadID: String) throws {
        try withDatabase { conn in
            var all = try coordinatorSent(conn, threadID).filter { $0.localID != record.localID }
            all.append(record)
            try putCoordinatorSent(conn, all.suffix(CoordinatorSentMessageRecord.chatLimit), threadID)
        }
    }
    public func patchCoordinatorSentTurnID(threadID: String, localID: String, turnID: String) throws {
        try withDatabase { conn in
            var all = try coordinatorSent(conn, threadID)
            guard let index = all.lastIndex(where: { $0.localID == localID }), all[index].turnID != turnID else { return }
            all[index].turnID = turnID
            try putCoordinatorSent(conn, all[...], threadID)
        }
    }
    /// Forgets a message that was definitely not sent; the user's own message with the same text must not match it.
    public func removeCoordinatorSent(threadID: String, localID: String) throws {
        try withDatabase { conn in
            let all = try coordinatorSent(conn, threadID), kept = all.filter { $0.localID != localID }
            if kept.count != all.count { try putCoordinatorSent(conn, kept[...], threadID) }
        }
    }
    private func coordinatorSent(_ conn: Connection, _ threadID: String) throws -> [CoordinatorSentMessageRecord] {
        guard let data = try bytes(conn: conn, key: "coordinatorSent:" + threadID) else { return [] }
        return try JSONDecoder().decode([CoordinatorSentMessageRecord].self, from: data)
    }
    private func putCoordinatorSent(_ conn: Connection, _ records: ArraySlice<CoordinatorSentMessageRecord>, _ threadID: String) throws {
        try putRaw(conn, key: "coordinatorSent:" + threadID, bytes: JSONEncoder().encode(Array(records)))
    }

    // MARK: Coordinator digests

    /// Digests shown in the coordinator's conversation, oldest first.
    public func coordinatorDigests(for coordinatorChatID: String) throws -> [AnchoredCoordinatorDigest] {
        try withDatabase { conn in
            guard let data = try bytes(conn: conn, key: "coordinatorDigests:" + coordinatorChatID) else { return [] }
            return try JSONDecoder().decode([AnchoredCoordinatorDigest].self, from: data)
        }
    }
    /// The outbox and the conversation's digests must commit together, or a digest would be lost or shown twice.
    /// `digests` replaces the stored list.
    public func saveCoordinatorDigestDelivery(state: SavedState, coordinatorChatID: String, digests: [AnchoredCoordinatorDigest]) throws {
        let migrated = try ConversationIdentity.migrated(state)
        let stored = try JSONEncoder().encode(Array(digests.suffix(AnchoredCoordinatorDigest.chatLimit)))
        try withDatabase { conn in
            let row = try appRow(conn, migrated)
            let written = try transaction(conn, failure: ClientFailure(L10n.text("Не удалось сохранить сводку координатора", "Could not save the coordinator digest"))) {
                let saved = try putApp(conn, row)
                try putRaw(conn, key: "coordinatorDigests:" + coordinatorChatID, bytes: stored)
                return saved
            }
            apply(written)
        }
    }

    // MARK: Transcripts

    /// A late backfill must not overwrite a newer captured revision. Identical content (same revision and
    /// completeness as the stored stamp) is not rewritten; a full snapshot replaces pending recorded items.
    /// An archived chat whose stored transcript was reduced stays reduced: a history refresh (opening the archived
    /// chat) brings the engine's full bodies back, and they are reduced again before the write.
    public func saveTranscript(_ snapshot: AgentTranscriptSnapshot) throws {
        guard snapshot.version == AgentTranscriptSnapshot.schemaVersion else { throw ConversationIdentity.invalidStorage }
        let id = snapshot.conversation.value
        try withDatabase { conn in
            try checkIdentity(conn, conversationID: id, source: snapshot.source)
            if let entry = transcripts[id] {
                guard entry.snapshot.source == snapshot.source else { throw ConversationIdentity.invalidStorage }
                if entry.capturedAt > snapshot.capturedAt { return }
            } else if let stamp = try storedStamp(conn, id) {
                // The stored blob passed the same identity check when it was written, so its source matches.
                if stamp.capturedAt > snapshot.capturedAt { return }
            } else if let previous = try transcriptEntry(conn, id) {
                guard previous.snapshot.source == snapshot.source else { throw ConversationIdentity.invalidStorage }
                if previous.capturedAt > snapshot.capturedAt { return }
            }
            var snapshot = try carryingCompactions(conn, snapshot)
            if try storedStamp(conn, id)?.reduced == true, try isArchived(conn, id) { snapshot = try ActivityRetention.reduce(snapshot) }
            _ = try writeTranscript(conn, snapshot)
            cancelFlush(id)
            try insertEntry(conn, id, TranscriptEntry(snapshot: snapshot, capturedAt: snapshot.capturedAt))
            transcriptRevisions[id, default: 0] += 1
        }
    }
    public func loadTranscript(conversationID: String) throws -> AgentTranscriptSnapshot? {
        try withDatabase { conn in
            guard let entry = try transcriptEntry(conn, conversationID) else { return nil }
            try checkIdentity(conn, conversationID: conversationID, source: entry.snapshot.source)
            return try materialized(conversationID).snapshot
        }
    }
    /// All transcript items, from the cache or decoded from the file without entering the cache; nil when none are stored.
    public func loadTranscriptItems(conversationID id: String) throws -> [TranscriptItem]? {
        try withDatabase { conn in
            if let entry = transcripts[id] {
                try checkIdentity(conn, conversationID: id, source: entry.snapshot.source)
                return entry.items ?? LocalHistory.items(entry.snapshot)
            }
            guard let data = try transcriptJSON(conn, id) else { return nil }
            let snapshot = try JSONDecoder().decode(AgentTranscriptSnapshot.self, from: data)
            guard snapshot.version == AgentTranscriptSnapshot.schemaVersion, snapshot.conversation.value == id else { throw ConversationIdentity.invalidStorage }
            try checkIdentity(conn, conversationID: id, source: snapshot.source)
            return LocalHistory.items(snapshot)
        }
    }
    /// The last `limit` user and assistant messages (id, kind, text, turn, author and timing only), for the phone. A cached
    /// transcript answers from memory; otherwise only the needed fields are decoded from the blob and nothing is cached, so
    /// publishing 20 chats neither keeps their transcripts nor evicts the open chat's.
    public func recentMessages(conversationID id: String, limit: Int) throws -> [TranscriptItem] {
        try recentMessagesAndPlan(conversationID: id, limit: limit).messages
    }
    /// `recentMessages` plus the chat's latest plan with its turn, its compaction markers, its message count and the
    /// summaries of the latest turns, read in the same pass.
    public func recentMessagesAndPlan(conversationID id: String, limit: Int) throws
        -> (messages: [TranscriptItem], plan: (plan: AgentPlan, turnID: String?)?, compactions: [RemoteCompactionMarker],
            totalMessages: Int, turnSummaries: [RemoteTurnSummary]) {
        try withDatabase { conn in
            let items: [TranscriptItem]
            if let entry = transcripts[id] {
                try checkIdentity(conn, conversationID: id, source: entry.snapshot.source)
                items = entry.items ?? LocalHistory.items(entry.snapshot)
            } else {
                guard let data = try transcriptJSON(conn, id) else { return ([], nil, [], 0, []) }
                let light = try JSONDecoder().decode(MessagesOnly.self, from: data)
                guard light.version == AgentTranscriptSnapshot.schemaVersion, light.conversation.value == id else { throw ConversationIdentity.invalidStorage }
                try checkIdentity(conn, conversationID: id, source: light.source)
                items = light.items.map(\.transcriptItem)
            }
            let messages = items.filter(RemoteTurnHistory.isMessage)
            let recent = messages.suffix(limit).map { message in
                // Stored text as it is (the initializer would strip an interrupted-turn note from user text).
                var item = TranscriptItem(id: message.id, kind: message.kind, text: "", timing: message.timing, origin: message.origin, createdAt: message.createdAt)
                item.text = message.text; item.turnID = message.turnID
                return item
            }
            return (recent, AgentPlan.latest(in: items), RemoteCompactionMarker.extract(from: items), messages.count,
                    RemoteTurnHistory.summaries(in: items, lastMessages: min(limit, RemoteTurnSummary.chatLimit)))
        }
    }
    private struct MessagesOnly: Decodable {
        struct Item: Decodable {
            /// Set when the key is there; the bodies of the call are not decoded.
            struct Presence: Decodable { init(from decoder: any Decoder) {} }
            struct Presentation: Decodable {
                let kind: String; let turnID: String?; let origin: MessageOrigin?; let plan: AgentPlan?; let phase: String?; let compaction: ContextCompaction?
                let timing: ResponseTiming?; let createdAt: Date?; let tool: String?; let reduced: Bool?; let seconds: Double?; let toolCall: Presence?
            }
            let id: String
            let kind: String
            let text: String
            let presentation: Presentation?
            /// The decoded fields only; a structured call is an empty placeholder.
            var transcriptItem: TranscriptItem {
                var item = TranscriptItem(id: id, kind: presentation?.kind ?? kind, text: "", phase: presentation?.phase, timing: presentation?.timing, createdAt: presentation?.createdAt)
                item.text = text; item.origin = presentation?.origin; item.turnID = presentation?.turnID
                item.plan = presentation?.plan; item.compaction = presentation?.compaction
                item.tool = presentation?.tool; item.reduced = presentation?.reduced; item.seconds = presentation?.seconds
                if presentation?.toolCall != nil { item.toolCall = AgentToolCall(id: id, kind: .other, status: .completed, title: "") }
                return item
            }
        }
        let version: Int
        let conversation: ConversationID
        let source: AgentSessionReference
        let items: [Item]
    }
    /// Transcripts as JSON, not decoded further, for the chat search index, which checks identity itself; pending items are written first.
    public func transcriptBlobs(conversationIDs: [String]) throws -> [String: Data] {
        try withDatabase { conn in
            for id in conversationIDs where transcripts[id]?.dirty == true { try flushEntry(conn, id); cancelFlush(id) }
            var result: [String: Data] = [:]
            for id in conversationIDs { result[id] = try transcriptJSON(conn, id) }
            return result
        }
    }
    /// Merges the item into the cached transcript and schedules its write (one pending flush per chat, see `scheduleFlush`).
    /// An item identical to the one already merged changes nothing: no revision, no write.
    public func recordTranscriptItem(_ item: TranscriptItem, conversationID: String, source: AgentSessionReference) throws {
        try withDatabase { conn in
            try checkIdentity(conn, conversationID: conversationID, source: source)
            var entry = try transcriptEntry(conn, conversationID)
                ?? TranscriptEntry(snapshot: try LocalHistory.snapshot(conversation: ConversationID(conversationID), source: source, items: []),
                                   capturedAt: .distantPast)
            guard entry.snapshot.source == source else { throw ConversationIdentity.invalidStorage }
            let now = Date()
            if entry.capturedAt > now { return }
            var items = entry.items ?? LocalHistory.items(entry.snapshot)
            let capped = ActivityRetention.cap(item)
            // Cheap check before any re-encode: engines repeat finished items, which would only re-hash the same snapshot.
            if let index = items.firstIndex(where: { $0.id == capped.id }) {
                var merged = [items[index]]
                TranscriptItem.merge(capped, into: &merged)
                if merged == [items[index]] { return }
            }
            TranscriptItem.merge(capped, into: &items)
            entry.items = items; entry.itemsJSON = nil; entry.snapshotStale = true; entry.dirty = true; entry.capturedAt = now
            try insertEntry(conn, conversationID, entry)
            transcriptRevisions[conversationID, default: 0] += 1
            scheduleFlush(conversationID)
        }
    }
    /// Writes the chat's pending recorded items now (a chat switch); nothing when none are pending.
    public func flushTranscript(conversationID id: String) async {
        guard transcripts[id]?.dirty == true else { return }
        cancelFlush(id)
        do { try withDatabase { conn in try flushEntry(conn, id) } }
        catch { Self.log.error("Transcript flush failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)") }
    }
    /// Writes every pending recorded item and usage row now, then runs a passive WAL checkpoint when dirty.
    /// Failures are logged; unwritten items stay pending for the next flush.
    public func flushTranscripts() async {
        flushUsage()
        let dirty = transcripts.filter { $0.value.dirty }.map(\.key)
        for id in dirty {
            cancelFlush(id)
            do { try withDatabase { conn in try flushEntry(conn, id) } }
            catch { Self.log.error("Transcript flush failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)") }
        }
        checkpointIfDirty()
    }

    /// The first item into a clean chat is written after `flushDelay`; while the chat keeps recording, the next write
    /// waits until `flushInterval` after the previous one, so a streaming turn costs one blob rewrite per interval.
    private func scheduleFlush(_ id: String) {
        guard flushTasks[id] == nil else { return }
        var delay = flushDelay
        if let last = lastFlush[id] { delay = max(delay, flushInterval - (ContinuousClock.now - last)) }
        flushTasks[id] = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            await self?.flushScheduled(id)
        }
    }
    private func flushScheduled(_ id: String) {
        flushTasks[id] = nil
        guard transcripts[id]?.dirty == true else { return }
        do { try withDatabase { conn in try flushEntry(conn, id) } }
        catch { Self.log.error("Transcript flush failed for \(id, privacy: .public): \(error.localizedDescription, privacy: .public)") }
    }
    private func cancelFlush(_ id: String) {
        flushTasks[id]?.cancel(); flushTasks[id] = nil
    }

    /// A history refresh replaces the stored transcript, but Codex history returns compaction items without the sizes
    /// recorded live; they are kept from the stored items. The stored blob is read only when such an item lacks them.
    private func carryingCompactions(_ conn: Connection, _ snapshot: AgentTranscriptSnapshot) throws -> AgentTranscriptSnapshot {
        guard snapshot.items.contains(where: { $0.presentation?.kind == "compaction" && $0.presentation?.compaction == nil }),
              let previous = try transcriptEntry(conn, snapshot.conversation.value) else { return snapshot }
        var items = LocalHistory.items(snapshot)
        guard ContextCompaction.carry(from: previous.items ?? LocalHistory.items(previous.snapshot), into: &items) else { return snapshot }
        return try LocalHistory.snapshot(conversation: snapshot.conversation, source: snapshot.source, items: items,
                                         completeness: snapshot.completeness, capturedAt: snapshot.capturedAt)
    }
    /// The stored transcript as JSON, whichever form it has in the file.
    private func transcriptJSON(_ conn: Connection, _ id: String) throws -> Data? {
        try bytes(conn: conn, key: "transcript:" + id).map { try TranscriptBlobCodec.decode($0) }
    }
    /// Cached entry, or the decoded blob inserted into the cache; nil when no transcript is stored.
    private func transcriptEntry(_ conn: Connection, _ id: String) throws -> TranscriptEntry? {
        if let entry = transcripts[id] { touch(id); return entry }
        guard let data = try transcriptJSON(conn, id) else { return nil }
        let decoded = try JSONDecoder().decode(AgentTranscriptSnapshot.self, from: data)
        guard decoded.version == AgentTranscriptSnapshot.schemaVersion, decoded.conversation.value == id else {
            throw ConversationIdentity.invalidStorage
        }
        let snapshot = Self.sharingTexts(decoded)
        let entry = TranscriptEntry(snapshot: snapshot, capturedAt: snapshot.capturedAt)
        try insertEntry(conn, id, entry)
        return entry
    }
    /// Every stored item carries its text twice (`text` and `presentation.text`); decoding gives each its own buffer.
    /// Equal texts share one buffer in the cache (a decoded 1000-message transcript: 18 MB -> 10 MB); the value and its
    /// encoding are unchanged.
    static func sharingTexts(_ snapshot: AgentTranscriptSnapshot) -> AgentTranscriptSnapshot {
        let items = snapshot.items.map { item -> AgentTranscriptItem in
            guard var presentation = item.presentation, presentation.text == item.text else { return item }
            presentation.text = item.text
            return AgentTranscriptItem(id: item.id, kind: item.kind, text: item.text, presentation: presentation)
        }
        return AgentTranscriptSnapshot(conversation: snapshot.conversation, source: snapshot.source, revision: snapshot.revision,
                                       capturedAt: snapshot.capturedAt, completeness: snapshot.completeness, items: items)
    }
    private func materialized(_ id: String) throws -> (snapshot: AgentTranscriptSnapshot, itemsJSON: Data?) {
        guard var entry = transcripts[id] else { throw ConversationIdentity.invalidStorage }
        if entry.snapshotStale, let items = entry.items {
            let built = try LocalHistory.snapshotWithItemsJSON(conversation: ConversationID(id), source: entry.snapshot.source,
                                                               items: items, capturedAt: entry.capturedAt)
            entry.snapshot = built.snapshot
            entry.itemsJSON = built.itemsJSON
            entry.snapshotStale = false
            transcripts[id] = entry
        }
        return (entry.snapshot, entry.itemsJSON)
    }
    private func flushEntry(_ conn: Connection, _ id: String) throws {
        guard transcripts[id]?.dirty == true else { return }
        let perfSpan = Perf.span("store.flush", id: id); var blobBytes: Int?; defer { perfSpan.end(blobBytes.map { "\($0) bytes" } ?? "unchanged") }
        let (snapshot, itemsJSON) = try materialized(id)
        blobBytes = try writeTranscript(conn, snapshot, itemsJSON: itemsJSON)
        // Written and current: the snapshot alone holds the transcript; the next recorded item rebuilds the list.
        transcripts[id]?.dirty = false; transcripts[id]?.items = nil; transcripts[id]?.itemsJSON = nil
        lastFlush[id] = .now
    }
    /// Blob and stamp commit together. Returns the stored blob size, or nil when the stored content already matches.
    @discardableResult
    private func writeTranscript(_ conn: Connection, _ snapshot: AgentTranscriptSnapshot, itemsJSON: Data? = nil) throws -> Int? {
        let id = snapshot.conversation.value
        let stamp = TranscriptStamp(snapshot)
        if let stored = try storedStamp(conn, id), stored.matches(snapshot) {
            // Keep the capturedAt rule exact: a newer capture of the same content still wins over a later backfill.
            // A stamp from before the retention rule learns whether the content is reduced.
            if snapshot.capturedAt > stored.capturedAt || stored.reduced != stamp.reduced {
                try putRaw(conn, key: "transcript-revision:" + id, bytes: JSONEncoder().encode(stamp))
                stamps[id] = stamp
            }
            return nil
        }
        let bytes: Data
        if let itemsJSON {
            bytes = try LocalHistory.encodeSnapshot(snapshot, itemsJSON: itemsJSON)
        } else {
            bytes = try JSONEncoder().encode(snapshot)
        }
        let stored = TranscriptBlobCodec.encode(bytes)
        let stampBytes = try JSONEncoder().encode(stamp)
        try transaction(conn, failure: ClientFailure(L10n.text("Не удалось сохранить историю чата", "Could not save the chat history"))) {
            try putRaw(conn, key: "transcript:" + id, bytes: stored)
            try putRaw(conn, key: "transcript-revision:" + id, bytes: stampBytes)
        }
        stamps[id] = stamp
        transcriptWriteCount += 1
        return stored.count
    }
    private func isArchived(_ conn: Connection, _ id: String) throws -> Bool {
        try cachedApp(conn).chatMeta[id]?.archived == true
    }

    // MARK: Retention

    /// Rewrites an archived chat's stored transcript with its tool bodies reduced to headline and metadata
    /// (`ActivityRetention.reduce`). Returns the size of its JSON before and after, or nil when nothing is stored or the stored
    /// stamp already says the blob is reduced (the cheap check the launch cleanup relies on). A blob without bodies
    /// only gets its stamp updated, so the next pass skips the decode.
    public func reduceTranscript(conversationID id: String) throws -> (before: Int, after: Int)? {
        try withDatabase { conn in
            if try storedStamp(conn, id)?.reduced == true { return nil }
            guard let entry = try transcriptEntry(conn, id) else { return nil }
            try checkIdentity(conn, conversationID: id, source: entry.snapshot.source)
            if entry.dirty { try flushEntry(conn, id); cancelFlush(id) }
            let snapshot = try materialized(id).snapshot
            let before = try transcriptJSON(conn, id)?.count ?? 0
            let reduced = try ActivityRetention.reduce(snapshot)
            // Same revision: no bodies to drop; the stamp alone was refreshed.
            guard try writeTranscript(conn, reduced) != nil else { return nil }
            let after = try transcriptJSON(conn, id)?.count ?? 0
            try insertEntry(conn, id, TranscriptEntry(snapshot: reduced, capturedAt: reduced.capturedAt))
            transcriptRevisions[id, default: 0] += 1
            return (before, after)
        }
    }

    /// Rewrites a transcript stored as plain JSON in the compressed form; its content, stamp and revision stay the same.
    /// Returns the stored sizes, or nil when nothing was rewritten: no transcript, already compressed (only the first byte
    /// is fetched), or too small or incompressible. A blob of an unknown format fails and stays as it is.
    public func compressTranscriptIfUncompressed(conversationID id: String) throws -> (before: Int, after: Int)? {
        try withDatabase { conn in
            if transcripts[id]?.dirty == true { try flushEntry(conn, id); cancelFlush(id) }
            guard try isTranscriptUncompressed(conn, id) else { return nil }
            // Read inside the write transaction: another connection cannot replace the blob in between.
            let sizes: (before: Int, after: Int)? = try transaction(conn, failure: ClientFailure(L10n.text("Не удалось сохранить историю чата", "Could not save the chat history"))) {
                let key = "transcript:" + id
                guard let plain = try bytes(conn: conn, key: key), plain.first != TranscriptBlobCodec.deflateMarker else { return nil }
                let packed = TranscriptBlobCodec.encode(try TranscriptBlobCodec.decode(plain))
                guard packed.count < plain.count else { return nil }
                try putRaw(conn, key: key, bytes: packed)
                return (plain.count, packed.count)
            }
            if sizes != nil { transcriptWriteCount += 1 }
            return sizes
        }
    }
    /// False when no transcript is stored.
    private func isTranscriptUncompressed(_ conn: Connection, _ id: String) throws -> Bool {
        let stmt = try conn.statement("SELECT substr(value, 1, 1) FROM state WHERE key = ?", failure: ConversationIdentity.invalidStorage)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        _ = ("transcript:" + id).withCString { sqlite3_bind_text(stmt, 1, $0, -1, Self.sqliteTransient) }
        let result = sqlite3_step(stmt)
        if result == SQLITE_DONE { return false }
        guard result == SQLITE_ROW else { throw ConversationIdentity.invalidStorage }
        return sqlite3_column_blob(stmt, 0)?.load(as: UInt8.self) != TranscriptBlobCodec.deflateMarker
    }

    /// Size of the database on disk: the main file plus its write-ahead log.
    public func databaseFileBytes() -> Int64 {
        ["", "-wal"].reduce(0) { total, suffix in
            let attributes = try? FileManager.default.attributesOfItem(atPath: file.path + suffix)
            return total + ((attributes?[.size] as? NSNumber)?.int64Value ?? 0)
        }
    }

    /// Share of the file held by free pages (`PRAGMA freelist_count` over `PRAGMA page_count`).
    public func freeSpaceFraction() throws -> Double {
        try withDatabase { conn in
            let free = try Self.pragma(conn.db, "freelist_count"), pages = try Self.pragma(conn.db, "page_count")
            return pages > 0 ? Double(free) / Double(pages) : 0
        }
    }

    /// `VACUUM` when more than `threshold` of the file is free, then truncates the write-ahead log. The caller decides
    /// when the app is idle; the work runs on this actor, off the main actor. Returns true when the file was rebuilt.
    public func vacuumIfFragmented(threshold: Double = 0.25) throws -> Bool {
        guard try freeSpaceFraction() > threshold else { return false }
        try withDatabase { conn in
            guard sqlite3_exec(conn.db, "VACUUM", nil, nil, nil) == SQLITE_OK else {
                throw ClientFailure(L10n.text("Не удалось сжать хранилище", "Could not compact storage"))
            }
            sqlite3_exec(conn.db, "PRAGMA wal_checkpoint(TRUNCATE)", nil, nil, nil)
            walDirty = false; checkpointTask?.cancel(); checkpointTask = nil
        }
        return true
    }

    private static func pragma(_ db: OpaquePointer, _ name: String) throws -> Int64 {
        var statement: OpaquePointer?; defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, "PRAGMA " + name, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else {
            throw ClientFailure(L10n.text("Ошибка чтения", "Could not read data"))
        }
        return sqlite3_column_int64(statement, 0)
    }
    private func storedStamp(_ conn: Connection, _ id: String) throws -> TranscriptStamp? {
        if let stamp = stamps[id] { return stamp }
        guard let data = try bytes(conn: conn, key: "transcript-revision:" + id),
              let stamp = try? JSONDecoder().decode(TranscriptStamp.self, from: data) else { return nil }
        stamps[id] = stamp
        return stamp
    }
    private func touch(_ id: String) {
        transcriptOrder.removeAll { $0 == id }; transcriptOrder.append(id)
    }
    /// Inserts as most recently used; evicts the least recently used entries beyond the limit, writing pending items first.
    private func insertEntry(_ conn: Connection, _ id: String, _ entry: TranscriptEntry) throws {
        transcripts[id] = entry; touch(id)
        while transcripts.count > Self.transcriptCacheLimit, let victim = transcriptOrder.first, victim != id {
            try flushEntry(conn, victim)
            cancelFlush(victim)
            transcripts[victim] = nil; transcriptOrder.removeFirst()
        }
    }
    private func dropTranscript(_ id: String) {
        cancelFlush(id)
        transcripts[id] = nil; stamps[id] = nil; lastFlush[id] = nil
        transcriptOrder.removeAll { $0 == id }
    }
    /// Memory pressure: drops every cached transcript except `kept` (the open chat); entries with pending items stay
    /// until their write. A dropped transcript is re-read from the file on demand.
    public func releaseCachedTranscripts(keeping kept: String?) {
        for (id, entry) in transcripts where id != kept && !entry.dirty { transcripts[id] = nil }
        transcriptOrder.removeAll { transcripts[$0] == nil }
    }
    /// Test seam: transcripts held in the cache.
    var cachedTranscriptCount: Int { transcripts.count }
    /// Pending items survive a cache reset; everything else is re-read from the file on demand.
    private func dropCleanTranscripts() {
        for (id, entry) in transcripts where !entry.dirty { transcripts[id] = nil }
        transcriptOrder.removeAll { transcripts[$0] == nil }
    }

    // MARK: Rows

    private func put(key: String, bytes: Data) throws {
        try withDatabase { conn in try putRaw(conn, key: key, bytes: bytes) }
    }
    private func putRaw(_ conn: Connection, key: String, bytes: Data) throws {
        let stmt = try conn.statement(
            "INSERT INTO state(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            failure: ClientFailure(L10n.text("Ошибка сохранения", "Could not save data"))
        )
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        _ = key.withCString { sqlite3_bind_text(stmt, 1, $0, -1, Self.sqliteTransient) }
        _ = bytes.withUnsafeBytes { sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), Self.sqliteTransient) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw ClientFailure(L10n.text("Не удалось сохранить состояние", "Could not save state")) }
        markWALDirty()
    }
    private func putChatRow(_ conn: Connection, _ chat: Chat, sequence: Int64) throws {
        let failure = ClientFailure(L10n.text("Не удалось сохранить состояние", "Could not save state"))
        let payload = try Self.stableEncoder.encode(chat)
        let stmt = try conn.statement(
            "INSERT INTO chats(id,insertion_seq,payload) VALUES(?,?,?) ON CONFLICT(id) DO UPDATE SET payload=excluded.payload", failure: failure)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        _ = chat.id.withCString { sqlite3_bind_text(stmt, 1, $0, -1, Self.sqliteTransient) }
        sqlite3_bind_int64(stmt, 2, sequence)
        _ = payload.withUnsafeBytes { sqlite3_bind_blob(stmt, 3, $0.baseAddress, Int32($0.count), Self.sqliteTransient) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure }
        markWALDirty()
    }
    private func deleteChatRow(_ conn: Connection, _ id: String) throws {
        let failure = ClientFailure(L10n.text("Не удалось сохранить состояние", "Could not save state"))
        let stmt = try conn.statement("DELETE FROM chats WHERE id=?", failure: failure)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        _ = id.withCString { sqlite3_bind_text(stmt, 1, $0, -1, Self.sqliteTransient) }
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw failure }
        markWALDirty()
    }
}

extension CoordinatorSentMessageRecord {
    public static func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
