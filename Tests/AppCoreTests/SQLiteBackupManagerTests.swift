import CryptoKit
import CSQLite
import Foundation
import Testing
@testable import AppCore

struct SQLiteBackupManagerTests {
    // MARK: fixtures

    /// Keychain in memory; the tests never touch the login Keychain.
    private final class Vault: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SQLiteBackupKeychain.Account: Data]
        init(_ items: [SQLiteBackupKeychain.Account: Data] = [:]) { self.items = items }
        subscript(_ account: SQLiteBackupKeychain.Account) -> Data? {
            get { lock.withLock { items[account] } }
            set { lock.withLock { items[account] = newValue } }
        }
        var keychain: SQLiteBackupKeychain {
            .init(storage: .init(read: { self[$0] }, write: { self[$1] = $0 }, exists: { self[$0] != nil }))
        }
        static var withCredentials: Vault { Vault([.accessKeyID: Data("AKIDTEST".utf8), .secretAccessKey: Data("top-secret-value".utf8)]) }
    }

    private func withFolder(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("sqlite-backup-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await body(root)
    }
    private func open(_ file: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        try #require(sqlite3_open(file.path, &db) == SQLITE_OK)
        return try #require(db)
    }
    private func run(_ db: OpaquePointer, _ sql: String) throws { try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(sql)") }
    private func text(_ file: URL, _ sql: String) throws -> String {
        let db = try open(file)
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        try #require(sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK && sqlite3_step(statement) == SQLITE_ROW)
        return String(cString: try #require(sqlite3_column_text(statement, 0)))
    }
    private func makeDatabase(_ folder: URL, _ name: String = "metadata.sqlite") throws {
        let db = try open(folder.appendingPathComponent(name))
        defer { sqlite3_close(db) }
        try run(db, "CREATE TABLE t (v TEXT); INSERT INTO t VALUES ('\(name)')")
    }
    private func date(_ text: String) throws -> Date { try #require(ISO8601DateFormatter().date(from: text)) }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func remoteConfig(_ host: String) -> SQLiteBackupConfig {
        SQLiteBackupConfig(remoteEnabled: true, endpoint: "https://" + host, bucket: "backups")
    }

    // MARK: snapshot and restore

    @Test func aBackupUnderAnActiveWriterKeepsEveryCommittedRow() async throws {
        try await withFolder { root in
            var writers: [OpaquePointer] = []
            defer { writers.forEach { sqlite3_close($0) } }
            for name in SQLiteBackupArchive.knownDatabaseNames {
                let db = try open(root.appendingPathComponent(name))
                writers.append(db)
                try run(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE t (v INTEGER)")
                for value in 0..<200 { try run(db, "INSERT INTO t VALUES (\(value))") }
                // An open write transaction: its row is not committed and must not appear.
                try run(db, "BEGIN IMMEDIATE; INSERT INTO t VALUES (999)")
                let wal = try FileManager.default.attributesOfItem(atPath: root.path + "/" + name + "-wal")[.size] as? Int
                #expect((wal ?? 0) > 0)
            }
            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault().keychain, appVersion: "1.2.3")
            let status = try await manager.runBackup(config: .default, now: date("2026-12-28T03:00:00Z"))
            #expect(status.localCount == 1 && status.lastBackupTier == .daily && status.remoteStatus == .disabled && !status.running)
            #expect((status.lastCompressedBytes ?? 0) > 0)
            for writer in writers { try run(writer, "COMMIT") }

            let name = "switchboard-backup-daily-2026-12-28T030000Z.tar.gz"
            #expect(names(manager.backupsDirectory) == ["status.json", name])
            #expect(try FileManager.default.attributesOfItem(atPath: manager.backupsDirectory.path)[.posixPermissions] as? Int == 0o700)
            #expect(try FileManager.default.attributesOfItem(atPath: manager.backupsDirectory.path + "/" + name)[.posixPermissions] as? Int == 0o600)

            let target = root.appendingPathComponent("restored", isDirectory: true)
            let manifest = try await manager.restore(archiveURL: manager.backupsDirectory.appendingPathComponent(name), to: target)
            #expect(manifest.appVersion == "1.2.3" && manifest.createdAt == "2026-12-28T03:00:00Z" && manifest.databases.count == SQLiteBackupArchive.backupDatabaseNames.count)
            #expect(names(target) == SQLiteBackupArchive.backupDatabaseNames.sorted())
            #expect(!names(target).contains(ChatSearchIndex.fileName))
            for name in SQLiteBackupArchive.backupDatabaseNames {
                #expect(try text(target.appendingPathComponent(name), "PRAGMA integrity_check") == "ok")
                #expect(try text(target.appendingPathComponent(name), "SELECT count(*) || ':' || max(v) FROM t") == "200:199")
            }
            // A second restore would replace databases that something may use.
            await #expect(throws: SQLiteBackupError.destinationNotEmpty("metadata.sqlite")) {
                try await manager.restore(archiveURL: manager.backupsDirectory.appendingPathComponent(name), to: target)
            }
        }
    }

    @Test func legacyArchiveWithChatIndexRemainsRestorable() async throws {
        try await withFolder { root in
            for name in SQLiteBackupArchive.knownDatabaseNames {
                try makeDatabase(root, name)
            }
            let archive = root.appendingPathComponent("legacy.tar.gz")
            let databases = SQLiteBackupArchive.knownDatabaseNames.map { root.appendingPathComponent($0) }
            try SQLiteBackupArchive.create(at: archive, databases: databases, createdAt: date("2026-12-28T03:00:00Z"), tier: .daily, appVersion: "1.0.0")

            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault().keychain, appVersion: "1.2.3")
            let target = root.appendingPathComponent("restored", isDirectory: true)
            let manifest = try await manager.restore(archiveURL: archive, to: target)
            #expect(manifest.databases.map(\.name).sorted() == SQLiteBackupArchive.knownDatabaseNames.sorted())
            #expect(names(target) == SQLiteBackupArchive.knownDatabaseNames.sorted())
            for name in SQLiteBackupArchive.knownDatabaseNames {
                #expect(try text(target.appendingPathComponent(name), "PRAGMA integrity_check") == "ok")
                #expect(try text(target.appendingPathComponent(name), "SELECT v FROM t") == name)
            }
        }
    }

    @Test func restoreRefusesStaleChatIndexInTargetFolder() async throws {
        try await withFolder { root in
            try makeDatabase(root, "metadata.sqlite")
            try makeDatabase(root, ChatSearchIndex.fileName)
            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault().keychain, appVersion: "1.2.3")
            try await manager.runBackup(config: .default, now: date("2026-12-28T03:00:00Z"))
            let archive = manager.backupsDirectory.appendingPathComponent("switchboard-backup-daily-2026-12-28T030000Z.tar.gz")

            let target = root.appendingPathComponent("restored", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            try makeDatabase(target, ChatSearchIndex.fileName)

            await #expect(throws: SQLiteBackupError.destinationNotEmpty(ChatSearchIndex.fileName)) {
                try await manager.restore(archiveURL: archive, to: target)
            }
            #expect(names(target) == [ChatSearchIndex.fileName])
        }
    }

    @Test func chatSearchIndexRebuildsCleanlyAfterRestoreWithoutIndex() async throws {
        try await withFolder { root in
            try makeDatabase(root, "metadata.sqlite")
            try makeDatabase(root, ChatSearchIndex.fileName)
            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault().keychain, appVersion: "1.2.3")
            try await manager.runBackup(config: .default, now: date("2026-12-28T03:00:00Z"))
            let archive = manager.backupsDirectory.appendingPathComponent("switchboard-backup-daily-2026-12-28T030000Z.tar.gz")

            let target = root.appendingPathComponent("restored", isDirectory: true)
            let manifest = try await manager.restore(archiveURL: archive, to: target)
            #expect(manifest.databases.map(\.name) == ["metadata.sqlite"])
            #expect(!names(target).contains(ChatSearchIndex.fileName))

            let indexURL = target.appendingPathComponent(ChatSearchIndex.fileName)
            let index = ChatSearchIndex(file: indexURL)
            let chat = ChatSearchIndex.ChatInfo(
                id: "chat-1", projectID: "proj-1", project: "Switchboard", projectPath: "/tmp/switchboard",
                title: "Restored chat", agent: "claude", archived: false, updated: try date("2026-12-28T03:00:00Z"),
                summary: "Summary", session: nil
            )
            let initialPlan = try await index.plan([chat])
            #expect(initialPlan.content == ["chat-1"] && initialPlan.metadata.isEmpty && initialPlan.removed.isEmpty)

            try await index.index([(info: chat, transcript: nil)])
            let rebuiltPlan = try await index.plan([chat])
            #expect(rebuiltPlan.isEmpty)
            #expect(FileManager.default.fileExists(atPath: indexURL.path))
            #expect(try text(indexURL, "PRAGMA integrity_check") == "ok")
        }
    }

    @Test func missingDatabasesAreSkippedUnlessAllAreMissing() async throws {
        try await withFolder { root in
            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault().keychain, appVersion: "1")
            await #expect(throws: SQLiteBackupError.noDatabases) { try await manager.runBackup(config: .default) }
            #expect(await manager.status(config: .default).lastError == SQLiteBackupError.noDatabases.localizedDescription)
            #expect(names(manager.backupsDirectory) == ["status.json"])
            try makeDatabase(root)
            let now = try date("2026-12-28T03:00:00Z")
            try await manager.runBackup(config: .default, now: now)
            // A new process reads the same status.
            let restarted = await SQLiteBackupManager(dataRoot: root, keychain: Vault().keychain, appVersion: "1").status(config: .default)
            #expect(restarted.lastBackupAt == now && restarted.lastError == nil && restarted.localCount == 1)
        }
    }

    @Test func aFailedCopyLeavesNothing() async throws {
        try await withFolder { root in
            let source = root.appendingPathComponent("source.sqlite"), target = root.appendingPathComponent("copy.sqlite")
            #expect(throws: ClientFailure.self) { try AppStore.backupSQLiteFile(from: source, to: target) }
            #expect(names(root) == [])
            try makeDatabase(root, "source.sqlite")
            #expect(throws: ClientFailure.self) { try AppStore.backupSQLiteFile(from: source, to: target, timeout: .zero) }
            #expect(names(root) == ["source.sqlite"])
        }
    }

    @Test func damagedAndForeignArchivesAreRefused() async throws {
        try await withFolder { root in
            try makeDatabase(root)
            let database = root.appendingPathComponent("metadata.sqlite"), archive = root.appendingPathComponent("a.tar.gz")
            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault().keychain, appVersion: "1")
            func refuses(_ expected: SQLiteBackupError, _ label: Comment) async {
                let target = root.appendingPathComponent("out-" + UUID().uuidString, isDirectory: true)
                await #expect(throws: expected, label) { try await manager.restore(archiveURL: archive, to: target) }
                #expect(names(target) == [], label)
            }
            func manifest(sha256: String, size: Int) throws -> Data {
                try JSONEncoder().encode(SQLiteBackupManifest(createdAt: "", tier: .daily, appVersion: "", databases: [.init(name: "metadata.sqlite", sizeBytes: Int64(size), sha256: sha256)]))
            }
            for name in ["../evil.sqlite", "/tmp/metadata.sqlite", "sub/metadata.sqlite", "other.sqlite"] {
                try SQLiteBackupArchive.write([(name, .data(Data("x".utf8)))], to: archive, modified: Date())
                await refuses(.archive("unexpected entry"), "\(name)")
            }
            #expect(!FileManager.default.fileExists(atPath: root.path + "/evil.sqlite"))

            let content = try Data(contentsOf: database), digest = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
            try SQLiteBackupArchive.write([("manifest.json", .data(manifest(sha256: String(repeating: "0", count: 64), size: content.count))), ("metadata.sqlite", .file(database))], to: archive, modified: Date())
            await refuses(.database("metadata.sqlite"), "checksum")
            try SQLiteBackupArchive.write([("manifest.json", .data(manifest(sha256: digest, size: content.count)))], to: archive, modified: Date())
            await refuses(.archive("databases"), "missing database")

            // Matching checksums do not make a broken database acceptable.
            let garbage = Data("not a database".utf8), garbageDigest = SHA256.hash(data: garbage).map { String(format: "%02x", $0) }.joined()
            try SQLiteBackupArchive.write([("manifest.json", .data(manifest(sha256: garbageDigest, size: garbage.count))), ("metadata.sqlite", .data(garbage))], to: archive, modified: Date())
            await refuses(.database("metadata.sqlite"), "integrity")

            try SQLiteBackupArchive.create(at: archive, databases: [database], createdAt: Date(), tier: .daily, appVersion: "1")
            let good = try Data(contentsOf: archive)
            var bad = good
            bad[bad.count - 8] ^= 0xFF
            try bad.write(to: archive)
            await refuses(.archive("gzip checksum"), "crc")
            try good.write(to: archive)
            try await manager.restore(archiveURL: archive, to: root.appendingPathComponent("good", isDirectory: true))
        }
    }

    @Test func theArchiveIsAStandardGzipChecksum() {
        var crc = CRC32()
        crc.update(Data("123456789".utf8))
        #expect(crc.value == 0xCBF4_3926)
        var split = CRC32()
        split.update(Data("1234".utf8)); split.update(Data("56789".utf8))
        #expect(split.value == 0xCBF4_3926)
    }

    // MARK: encryption

    @Test func encryptionRefusesAnyOtherKeyOrChangedByte() throws {
        let key = SQLiteBackupCrypto.generateKey(), text = Data("backup".utf8)
        let sealed = try SQLiteBackupCrypto.seal(text, key: key)
        #expect(sealed.prefix(4) == Data("SWB1".utf8) && sealed.count == 4 + 12 + text.count + 16)
        #expect(try SQLiteBackupCrypto.open(sealed, key: key) == text)
        #expect(throws: SQLiteBackupError.decryption) { try SQLiteBackupCrypto.open(sealed, key: SQLiteBackupCrypto.generateKey()) }
        for index in [0, 5, 17, sealed.count - 1] {
            var changed = sealed
            changed[index] ^= 1
            #expect(throws: SQLiteBackupError.decryption, "byte \(index)") { try SQLiteBackupCrypto.open(changed, key: key) }
        }
        // The header is authenticated data, not only a prefix.
        let foreign = try #require(try AES.GCM.seal(text, using: key, authenticating: Data("SWB2".utf8)).combined)
        #expect(throws: SQLiteBackupError.decryption) { try SQLiteBackupCrypto.open(SQLiteBackupCrypto.magic + foreign, key: key) }
        #expect(throws: SQLiteBackupError.keyInvalid) { try SQLiteBackupCrypto.key(Data(count: 16)) }
    }

    @Test func aLockedKeychainNeverReplacesTheKey() async throws {
        let written = Vault()
        let keychain = SQLiteBackupKeychain(storage: .init(read: { _ in throw SQLiteBackupError.keychain(-25308) }, write: { written[$1] = $0 }, exists: { _ in true }))
        await #expect(throws: SQLiteBackupError.keychain(-25308)) { try await keychain.encryptionKeyCreatingIfMissing() }
        #expect(written[.encryptionKey] == nil)
    }

    // MARK: retention and schedule

    @Test func sixteenDaysKeepFiveDailyAndTwoWeeklyInBothPlaces() async throws {
        try await withFolder { root in
            try makeDatabase(root)
            let server = S3Server(), host = server.start()
            defer { S3Server.stop(host) }
            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault.withCredentials.keychain, session: S3Server.session, appVersion: "1")
            let start = try date("2026-12-01T03:00:00Z") // Tuesday; Sundays are 6 and 13 December.
            for day in 0..<16 {
                let status = try await manager.runBackup(config: remoteConfig(host), now: start.addingTimeInterval(Double(day) * 86_400))
                #expect(status.lastError == nil && status.remoteStatus == .ok)
            }
            let expected = ["daily-2026-12-11", "daily-2026-12-12", "daily-2026-12-14", "daily-2026-12-15", "daily-2026-12-16", "weekly-2026-12-06", "weekly-2026-12-13"]
                .map { "switchboard-backup-\($0)T030000Z.tar.gz" }
            #expect(names(manager.backupsDirectory).filter { $0 != "status.json" } == expected)
            #expect(server.objects.keys.sorted() == expected.map { "switchboard-backups/" + $0 + ".enc" })
            let status = await manager.status(config: remoteConfig(host))
            #expect(status.localCount == 7 && status.remoteCount == 7)
        }
    }

    @Test func aMissedSundayPromotesTheNextBackup() throws {
        func name(_ tier: SQLiteBackupTier, _ day: String) throws -> String { SQLiteBackupRetention.fileName(tier: tier, date: try date(day + "T03:00:00Z")) }
        func tier(_ day: String, _ existing: [String]) throws -> SQLiteBackupTier { SQLiteBackupRetention.tier(now: try date(day + "T03:00:00Z"), existing: existing) }
        #expect(try tier("2026-12-06", []) == .weekly)
        #expect(try tier("2026-12-07", []) == .daily)
        // Tuesday to Saturday, the Mac was off on Sunday.
        let week = try (1...5).map { try name(.daily, "2026-12-0\($0)") }
        #expect(try tier("2026-12-07", week) == .weekly)
        #expect(try tier("2026-12-05", week) == .daily)
        #expect(try tier("2026-12-14", [name(.weekly, "2026-12-06")]) == .weekly)
        #expect(try tier("2026-12-12", [name(.weekly, "2026-12-06")]) == .daily)
    }

    @Test func rotationIgnoresForeignFiles() throws {
        let day = try date("2026-12-07T03:00:00Z")
        let own = (0..<7).map { SQLiteBackupRetention.fileName(tier: .daily, date: day.addingTimeInterval(Double($0) * 86_400)) }
        let foreign = ["notes.txt", "switchboard-backup-daily-2026-13-01T030000Z.tar.gz", "switchboard-backup-monthly-2026-12-01T030000Z.tar.gz", "sub/" + own[0]]
        #expect(Set(SQLiteBackupRetention.prunable(foreign + own.shuffled())) == Set(own.prefix(2)))
        #expect(SQLiteBackupRetention.parse(own[0] + ".enc")?.date == day)
    }

    @Test func aSleptThroughNightIsCaughtUp() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        func due(_ last: String?, _ now: String) throws -> Bool {
            SQLiteBackupSchedule.isDue(last: try last.map(date), now: try date(now), hour: 3, calendar: calendar)
        }
        #expect(try due(nil, "2026-12-07T12:00:00Z"))
        #expect(try !due("2026-12-07T03:05:00Z", "2026-12-07T23:00:00Z"))
        #expect(try !due("2026-12-07T03:05:00Z", "2026-12-08T02:59:00Z"))
        #expect(try due("2026-12-07T03:05:00Z", "2026-12-08T03:01:00Z"))
        #expect(try due("2026-12-07T14:00:00Z", "2026-12-08T09:00:00Z"))
    }

    @Test func anInterruptedOrFailedCloudUploadIsRetriedAfterLocalBackup() throws {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let config = SQLiteBackupConfig(localEnabled: true, remoteEnabled: true, nightlyHour: 3, remoteProvider: .googleDrive)
        let now = try date("2026-12-08T09:00:00Z")
        var status = SQLiteBackupStatus(config: config)
        status.lastBackupAt = try date("2026-12-08T03:03:53Z")
        status.lastRemoteUploadAt = try date("2026-12-07T14:35:07Z")
        status.remoteStatus = .error
        // Interrupted upload (nil error code) and transient network failures are retried.
        #expect(SQLiteBackupSchedule.isDue(status: status, config: config, now: now, calendar: calendar))
        status.lastErrorCode = .network
        #expect(SQLiteBackupSchedule.isDue(status: status, config: config, now: now, calendar: calendar))
        // User-actionable errors and unconfigured remotes wait instead of rotating local archives.
        for code in [BackupRemoteErrorCode.authRequired, .quotaExceeded, .rcloneNotInstalled] {
            status.lastErrorCode = code
            #expect(!SQLiteBackupSchedule.isDue(status: status, config: config, now: now, calendar: calendar))
        }
        status.lastErrorCode = nil
        status.remoteStatus = .notConfigured
        #expect(!SQLiteBackupSchedule.isDue(status: status, config: config, now: now, calendar: calendar))
        // Once the cloud upload succeeds after the nightly hour, neither local nor cloud is due.
        status.remoteStatus = .ok
        status.lastRemoteUploadAt = try date("2026-12-08T03:05:00Z")
        #expect(!SQLiteBackupSchedule.isDue(status: status, config: config, now: now, calendar: calendar))
    }

    // MARK: S3

    /// Examples of "Signature Calculations for the Authorization Header" in the AWS S3 API reference.
    @Test func signaturesMatchTheExamplesOfAWS() throws {
        let signer = S3SigV4Signer(credentials: .init(accessKeyID: "AKIAIOSFODNN7EXAMPLE", secretAccessKey: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"), region: "us-east-1")
        let date = try date("2013-05-24T00:00:00Z"), empty = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let headers = ["host": "examplebucket.s3.amazonaws.com", "x-amz-content-sha256": empty, "x-amz-date": "20130524T000000Z"]
        let credential = "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/us-east-1/s3/aws4_request,"
        #expect(S3SigV4Signer.timestamp(date) == "20130524T000000Z")
        #expect(signer.authorization(method: "GET", path: "/test.txt", query: "", headers: headers.merging(["Range": "bytes=0-9"]) { $1 }, payloadSHA256: empty, date: date)
            == credential + "SignedHeaders=host;range;x-amz-content-sha256;x-amz-date,Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41")
        #expect(signer.authorization(method: "GET", path: "/", query: S3SigV4Signer.canonicalQuery([("prefix", "J"), ("max-keys", "2")]), headers: headers, payloadSHA256: empty, date: date)
            == credential + "SignedHeaders=host;x-amz-content-sha256;x-amz-date,Signature=34b48302e7b5fa45bde8084f4b7868a86f0a534bc59db6670ed5711ef69dc6f7")
        #expect(S3SigV4Signer.encode("a b/ü+~", keepingSlash: true) == "a%20b/%C3%BC%2B~" && S3SigV4Signer.encode("a/b=") == "a%2Fb%3D")
    }

    @Test func anUploadIsEncryptedRotatedAndRestoredFromTheBucket() async throws {
        try await withFolder { root in
            try makeDatabase(root)
            let server = S3Server(pageSize: 2), host = server.start()
            defer { S3Server.stop(host) }
            for day in 1...5 { server.objects["switchboard-backups/switchboard-backup-daily-2026-12-0\(day)T030000Z.tar.gz.enc"] = Data("old".utf8) }
            server.objects["switchboard-backups/keep.txt"] = Data("mine".utf8)
            let vault = Vault.withCredentials, config = remoteConfig(host)
            let manager = SQLiteBackupManager(dataRoot: root, keychain: vault.keychain, session: S3Server.session, appVersion: "1")
            let status = try await manager.runBackup(config: config, now: date("2026-12-07T03:00:00Z"), forceTier: .daily)
            #expect(status.remoteStatus == .ok && status.remoteCount == 5 && status.lastError == nil && status.encryptionKeyConfigured)
            #expect(vault[.encryptionKey]?.count == 32)

            let key = "switchboard-backups/switchboard-backup-daily-2026-12-07T030000Z.tar.gz.enc"
            #expect(server.objects[key]?.prefix(4) == Data("SWB1".utf8))
            #expect(server.objects["switchboard-backups/switchboard-backup-daily-2026-12-01T030000Z.tar.gz.enc"] == nil && server.objects.count == 6)
            #expect(server.objects["switchboard-backups/keep.txt"] != nil)
            let requests = server.requests
            #expect(requests.filter { $0.method == "GET" }.count == 4) // Seven keys, two per page.
            #expect(requests.map(\.method).firstIndex(of: "PUT")! < requests.map(\.method).firstIndex(of: "DELETE")!)
            #expect(requests.allSatisfy { $0.authorization.hasPrefix("AWS4-HMAC-SHA256 Credential=AKIDTEST/") && $0.authorization.contains("/auto/s3/aws4_request,SignedHeaders=host;x-amz-content-sha256;x-amz-date,") })

            let target = root.appendingPathComponent("restored", isDirectory: true)
            try await manager.restoreRemote(key: key, config: config, to: target)
            #expect(try text(target.appendingPathComponent("metadata.sqlite"), "SELECT v FROM t") == "metadata.sqlite")
            #expect(names(target) == ["metadata.sqlite"])
            await #expect(throws: SQLiteBackupError.decryption) {
                try await manager.restoreRemote(key: key, config: config, to: root.appendingPathComponent("other"), encryptionKey: SQLiteBackupCrypto.generateKey())
            }
        }
    }

    @Test func aRefusedUploadKeepsTheLocalBackupAndLeaksNothing() async throws {
        try await withFolder { root in
            try makeDatabase(root)
            let server = S3Server(), host = server.start()
            defer { S3Server.stop(host) }
            server.failure = (403, "<Error><Code>SignatureDoesNotMatch</Code><AWSAccessKeyId>AKIDTEST</AWSAccessKeyId></Error>")
            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault.withCredentials.keychain, session: S3Server.session, appVersion: "1")
            let status = try await manager.runBackup(config: remoteConfig(host))
            #expect(status.localCount == 1 && status.lastBackupAt != nil && status.remoteStatus == .error && status.lastRemoteUploadAt == nil)
            #expect(status.lastError == SQLiteBackupError.http(403, code: "SignatureDoesNotMatch").localizedDescription)
            let stored = try String(contentsOf: manager.backupsDirectory.appendingPathComponent("status.json"), encoding: .utf8)
            #expect(!stored.contains("AKIDTEST") && !stored.contains("top-secret-value"))
            // Without a local copy the same failure is an error.
            var remoteOnly = remoteConfig(host); remoteOnly.localEnabled = false
            await #expect(throws: SQLiteBackupError.http(403, code: "SignatureDoesNotMatch")) { try await manager.runBackup(config: remoteOnly) }
            // Results of one bucket say nothing about another.
            var other = remoteConfig(host); other.bucket = "another"
            #expect(await manager.status(config: other).remoteStatus == .ok)
        }
    }

    @Test func withoutCredentialsOnlyTheLocalBackupRuns() async throws {
        try await withFolder { root in
            try makeDatabase(root)
            let manager = SQLiteBackupManager(dataRoot: root, keychain: Vault().keychain, session: S3Server.session, appVersion: "1")
            let status = try await manager.runBackup(config: remoteConfig("none.example.com"))
            #expect(status.localCount == 1 && status.remoteStatus == .notConfigured && status.lastError == nil && !status.encryptionKeyConfigured)
        }
    }

    // MARK: Google Drive

    private func driveManager(_ root: URL, _ fake: FakeRclone, _ vault: Vault) -> SQLiteBackupManager {
        SQLiteBackupManager(dataRoot: root, keychain: vault.keychain, rcloneExecutables: [fake.executable], appVersion: "1")
    }
    private func archive(_ day: String) -> String { "switchboard-backup-daily-\(day)T030000Z.tar.gz.enc" }
    private static var withKey: Vault { Vault([.encryptionKey: Data(repeating: 7, count: 32)]) }

    @Test func driveKeepsFourteenDaysAndNeverTouchesSessions() async throws {
        try await withFolder { root in
            try makeDatabase(root)
            let fake = try FakeRclone(in: root), vault = Self.withKey, manager = driveManager(root, fake, vault)
            try Data("[switchboard-gdrive]\n".utf8).write(to: root.appendingPathComponent("rclone.conf"))
            for day in ["2026-12-01", "2026-12-13", "2026-12-14", "2026-12-20"] { try fake.add("Switchboard/backups/" + archive(day)) }
            try fake.add("Switchboard/backups/keep.txt")
            try fake.add("Switchboard/sessions/" + archive("2026-01-01"))
            let config = SQLiteBackupConfig(remoteEnabled: true), now = try date("2026-12-28T03:00:00Z")
            let status = try await manager.runBackup(config: config, now: now, forceTier: .daily)
            #expect(status.lastError == nil && status.lastErrorCode == nil && status.remoteStatus == .ok && status.remoteCount == 3 && status.lastRemoteUploadAt == now)
            #expect(fake.names("Switchboard/backups") == ["keep.txt"] + ["2026-12-14", "2026-12-20", "2026-12-28"].map(archive))
            #expect(fake.trashed == ["2026-12-01", "2026-12-13"].map(archive))
            #expect(fake.names("Switchboard/sessions") == [archive("2026-01-01")])

            let target = root.appendingPathComponent("restored", isDirectory: true)
            try await manager.restoreRemote(key: "backups/" + archive("2026-12-28"), config: config, to: target)
            #expect(names(target) == ["metadata.sqlite"])
            // Results of one storage say nothing about another.
            #expect(await manager.status(config: remoteConfig("a.example.com")).lastRemoteUploadAt == nil)
        }
    }

    @Test func anUnverifiedUploadRemovesNothing() async throws {
        try await withFolder { root in
            try makeDatabase(root)
            let fake = try FakeRclone(in: root)
            try fake.add("Switchboard/backups/" + archive("2026-01-01"))
            try fake.set("corrupt")
            let status = try await driveManager(root, fake, Self.withKey).runBackup(config: SQLiteBackupConfig(remoteEnabled: true), now: date("2026-12-28T03:00:00Z"))
            #expect(status.lastErrorCode == .checksumMismatch && status.localCount == 1 && status.lastRemoteUploadAt == nil)
            #expect(fake.trashed == [] && fake.names("Switchboard/backups").contains(archive("2026-01-01")))
        }
    }

    @Test func rotationByAgeKeepsTheNewestArchive() throws {
        let now = try date("2026-12-28T03:00:00Z"), old = ["2026-01-01", "2026-01-03", "2026-01-02"].map(archive)
        #expect(SQLiteBackupRetention.prunableByAge(old + ["notes.txt", "sessions/" + old[0]], now: now, retentionDays: 14) == [old[2], old[0]])
        #expect(SQLiteBackupRetention.prunableByAge([old[0]], now: now, retentionDays: 14) == [])
        #expect(SQLiteBackupRetention.prunableByAge([], now: now, retentionDays: 14) == [])
        // Exactly fourteen days is not older.
        #expect(SQLiteBackupRetention.prunableByAge(["2026-12-28", "2026-12-14", "2026-12-13"].map(archive), now: now, retentionDays: 14) == [archive("2026-12-13")])
    }

    @Test func driveFailuresKeepTheLocalBackupAndHaveACode() async throws {
        try await withFolder { root in
            try makeDatabase(root)
            let config = SQLiteBackupConfig(remoteEnabled: true)
            let missing = SQLiteBackupManager(dataRoot: root, keychain: Self.withKey.keychain, rcloneExecutables: [], appVersion: "1")
            var status = try await missing.runBackup(config: config, now: date("2026-12-28T03:00:00Z"))
            #expect(status.localCount == 1 && status.lastErrorCode == .rcloneNotInstalled && status.remoteStatus == .notConfigured)
            var remoteOnly = config; remoteOnly.localEnabled = false
            await #expect(throws: SQLiteBackupError.remote(.rcloneNotInstalled)) { try await missing.runBackup(config: remoteOnly) }
            // Uploads that are off need no rclone at all.
            status = try await missing.runBackup(config: .stored(in: root.appendingPathComponent("empty")), now: date("2026-12-29T03:00:00Z"))
            #expect(status.lastError == nil && status.lastErrorCode == nil && status.remoteStatus == .disabled && status.localCount == 2)

            let fake = try FakeRclone(in: root)
            try fake.set("fail", "1 didn't find section in config file")
            status = try await driveManager(root, fake, Self.withKey).runBackup(config: config, now: date("2026-12-30T03:00:00Z"))
            #expect(status.lastErrorCode == .authRequired && status.remoteStatus == .notConfigured && status.localCount == 3)

            let locked = SQLiteBackupKeychain(storage: .init(read: { _ in throw SQLiteBackupError.keychain(-25308) }, write: { _, _ in }, exists: { _ in true }))
            status = try await SQLiteBackupManager(dataRoot: root, keychain: locked, rcloneExecutables: [fake.executable], appVersion: "1")
                .runBackup(config: config, now: date("2026-12-31T03:00:00Z"))
            #expect(status.lastErrorCode == .keychainUnavailable && status.localCount == 4)
        }
    }

    @Test func aLostKeyIsNotReplacedWhileDataNeedsIt() async throws {
        let refusal = SQLiteBackupError.keyRecreationRefused.localizedDescription
        func result(_ config: SQLiteBackupConfig = SQLiteBackupConfig(remoteEnabled: true), _ prepare: (URL, FakeRclone) throws -> Void) async throws -> (error: String?, hasKey: Bool) {
            var result: (String?, Bool) = (nil, false)
            try await withFolder { root in
                let fake = try FakeRclone(in: root), vault = Vault.withCredentials
                try prepare(root, fake)
                let status = try await driveManager(root, fake, vault).runBackup(config: config)
                #expect(status.localCount == 1)
                result = (status.lastError, vault[.encryptionKey] != nil)
            }
            return result
        }
        func state(_ root: URL, _ sql: String) throws {
            let db = try open(root.appendingPathComponent("metadata.sqlite"))
            defer { sqlite3_close(db) }
            try run(db, "CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB); CREATE TABLE chats (id TEXT PRIMARY KEY, insertion_seq INTEGER, payload BLOB); " + sql)
        }
        let cold = #"{"id":"a","coldSessionRef":{"keyID":"k"}}"#

        // A first run makes the key; chats without an encrypted session do not matter.
        let fresh = try await result { root, fake in
            try fake.add("Switchboard/backups/keep.txt")
            try state(root, #"INSERT INTO state VALUES ('app', CAST('{"chats":[{"id":"a"}]}' AS BLOB)); INSERT INTO chats VALUES ('b', 1, CAST('{"id":"b","coldSessionRef":{}}' AS BLOB))"#)
        }
        #expect(fresh.error == nil && fresh.hasKey)

        let confirmed = try await result(SQLiteBackupConfig(remoteEnabled: true, keyExportConfirmedKeyID: "k")) { root, _ in try makeDatabase(root) }
        #expect(confirmed.error == refusal && !confirmed.hasKey)
        let row = try await result { root, _ in try state(root, "INSERT INTO chats VALUES ('a', 1, CAST('\(cold)' AS BLOB))") }
        #expect(row.error == refusal && !row.hasKey)
        let list = try await result { root, _ in try state(root, "INSERT INTO state VALUES ('app', CAST('{\"chats\":[\(cold)]}' AS BLOB))") }
        #expect(list.error == refusal && !list.hasKey)
        // A state that cannot be read may hide such a chat.
        let damaged = try await result { root, _ in try state(root, "INSERT INTO state VALUES ('app', CAST('{' AS BLOB))") }
        #expect(damaged.error != nil && !damaged.hasKey)
        let uploaded = try await result { root, fake in try makeDatabase(root); try fake.add("Switchboard/backups/" + archive("2026-12-20")) }
        #expect(uploaded.error == refusal && !uploaded.hasKey)
    }

    @Test func aKeyIDIsStableAndNamesOneKey() throws {
        let key = try SQLiteBackupCrypto.key(Data(count: 32))
        #expect(SQLiteBackupCrypto.keyID(for: key) == "66687aadf862bd77")
        #expect(try SQLiteBackupCrypto.keyID(for: SQLiteBackupCrypto.key(Data(repeating: 1, count: 32))) != SQLiteBackupCrypto.keyID(for: key))
    }

    @Test func theProviderFollowsOldSettingsAndDriveNeedsNoBucket() throws {
        func decoded(_ json: String) throws -> SQLiteBackupConfig { try JSONDecoder().decode(SQLiteBackupConfig.self, from: Data(json.utf8)) }
        #expect(try decoded(#"{"endpoint":"https://a.example.com","bucket":"abc"}"#).remoteProvider == .s3)
        let fresh = try decoded("{}")
        #expect(fresh.remoteProvider == .googleDrive && fresh.rcloneRemoteName == "switchboard-gdrive" && fresh.googleDriveRootPath == "Switchboard")
        #expect(fresh.remoteRetentionDays == 14 && fresh.keyExportConfirmedKeyID == nil)
        let custom = SQLiteBackupConfig(remoteEnabled: true, rcloneRemoteName: "mine", googleDriveRootPath: "/My Mac/Switchboard/", remoteRetentionDays: 30, keyExportConfirmedKeyID: "k")
        #expect(try JSONDecoder().decode(SQLiteBackupConfig.self, from: JSONEncoder().encode(custom)) == custom)
        #expect(try custom.validated().googleDriveRootPath == "My Mac/Switchboard")
        #expect(throws: SQLiteBackupConfig.ValidationError.endpoint) { try SQLiteBackupConfig(remoteEnabled: true, remoteProvider: .s3).validated() }
        for name in ["a:b", "-a", "a,b=c", "a b"] {
            #expect(throws: SQLiteBackupConfig.ValidationError.rcloneRemoteName, "\(name)") { try SQLiteBackupConfig(rcloneRemoteName: name).validated() }
        }
        for path in ["..", "a/../b", "a//b", "a:b"] {
            #expect(throws: SQLiteBackupConfig.ValidationError.googleDriveRootPath, "\(path)") { try SQLiteBackupConfig(googleDriveRootPath: path).validated() }
        }
        #expect(throws: SQLiteBackupConfig.ValidationError.remoteRetentionDays) { try SQLiteBackupConfig(remoteRetentionDays: 0).validated() }
    }

    @Test func theWebSettingsKeepWhatOnlyTheMacKnows() throws {
        let drive = SQLiteBackupConfig(remoteEnabled: true, rcloneRemoteName: "mine", googleDriveRootPath: "Mac", remoteRetentionDays: 30, keyExportConfirmedKeyID: "k")
        var payload = RemoteBackupConfig(drive)
        #expect(try payload.validated().remoteProvider == .googleDrive)
        payload.googleDriveRootPath = "/Other/"; payload.remoteRetentionDays = 7
        var expected = drive; expected.googleDriveRootPath = "Other"; expected.remoteRetentionDays = 7
        #expect(try payload.validated(merging: drive) == expected)
        #expect(!String(decoding: try JSONEncoder().encode(payload), as: UTF8.self).contains("keyExport"))
        payload.remoteRetentionDays = 0
        #expect(throws: RemoteFailure.self) { try payload.validated(merging: drive) }

        // An older client sends no Google Drive fields.
        var old = try JSONDecoder().decode(RemoteBackupConfig.self, from: Data(#"{"localEnabled":true,"remoteEnabled":true,"endpoint":"","bucket":"","region":"auto","prefix":"switchboard-backups/","nightlyHour":5}"#.utf8))
        expected = drive; expected.nightlyHour = 5
        #expect(try old.validated(merging: drive) == expected)
        #expect(throws: RemoteFailure.self) { try old.validated() }
        old.endpoint = "https://a.example.com"; old.bucket = "abc"
        let s3 = try old.validated(merging: drive)
        #expect(s3.remoteProvider == .s3 && s3.keyExportConfirmedKeyID == "k" && s3.rcloneRemoteName == "mine")
    }

    @Test func aConnectionTestUpdatesTheStatus() async throws {
        try await withFolder { root in
            let fake = try FakeRclone(in: root), manager = driveManager(root, fake, Vault()), config = SQLiteBackupConfig(remoteEnabled: true)
            try fake.set("fail", "1 couldn't fetch token: invalid_grant")
            await #expect(throws: SQLiteBackupError.remote(.authRequired)) { try await manager.testConnection(config: config) }
            try Data("[switchboard-gdrive]\n".utf8).write(to: root.appendingPathComponent("rclone.conf"))
            var status = await manager.status(config: config)
            #expect(status.lastErrorCode == .authRequired && status.lastError != nil && status.remoteStatus == .error)
            // An error of one storage says nothing about another.
            #expect(await manager.status(config: remoteConfig("a.example.com")).lastErrorCode == nil)
            try fake.clear("fail")
            status = try await manager.testConnection(config: config)
            #expect(status.lastErrorCode == nil && status.lastError == nil && status.remoteStatus == .ok && fake.names("Switchboard/backups") == [])
            // Before uploads are turned on.
            #expect(try await manager.testConnection(config: .default).remoteStatus == .disabled)
            await #expect(throws: SQLiteBackupConfig.ValidationError.endpoint) { try await manager.testConnection(config: SQLiteBackupConfig(remoteProvider: .s3)) }
        }
    }

    @Test func theStatusTellsAboutDriveAndTheExportedKey() async throws {
        try await withFolder { root in
            let fake = try FakeRclone(in: root), vault = Vault(), manager = driveManager(root, fake, vault)
            var config = SQLiteBackupConfig(remoteEnabled: true, remoteRetentionDays: 30)
            var status = await manager.status(config: config)
            #expect(status.rcloneInstalled == true && status.googleDriveConfigured == false && status.keyExportConfirmed == false && status.remoteRetentionDays == 30)

            // A key is not made beside archives that need a lost one.
            try fake.add("Switchboard/backups/" + archive("2026-12-20"))
            await #expect(throws: SQLiteBackupError.keyRecreationRefused) { try await manager.exportEncryptionKeyForConfirmation(config: config) }
            #expect(vault[.encryptionKey] == nil)
            vault[.encryptionKey] = Data(repeating: 7, count: 32)
            let key = try await manager.exportEncryptionKeyForConfirmation(config: config)
            #expect(Data(base64Encoded: key.base64) == Data(repeating: 7, count: 32))
            config.keyExportConfirmedKeyID = key.keyID
            #expect(await manager.status(config: config).keyExportConfirmed == true)
            vault[.encryptionKey] = Data(repeating: 8, count: 32)
            status = await manager.status(config: config)
            #expect(status.keyExportConfirmed == false)
            let sent = String(decoding: try JSONEncoder().encode(RemoteBackupStatus(status) { _ in "" }), as: UTF8.self)
            #expect(sent.contains("keyExportConfirmed") && !sent.contains(key.keyID) && !sent.contains("KeyID") && !sent.contains(key.base64))

            let missing = SQLiteBackupManager(dataRoot: root, keychain: vault.keychain, rcloneExecutables: [], appVersion: "1")
            status = await missing.status(config: config)
            #expect(status.rcloneInstalled == false && status.lastErrorCode == .rcloneNotInstalled && status.lastError != nil)
            config.remoteEnabled = false
            #expect(await missing.status(config: config).lastErrorCode == nil)
            _ = try? await missing.testConnection(config: config)
            // rclone is there now: the old result does not count.
            #expect(await manager.status(config: config).lastErrorCode == nil)
        }
    }

    @Test func anOldStatusFileIsStillRead() throws {
        let old = #"{"running":false,"localEnabled":true,"remoteEnabled":true,"endpoint":"","bucket":"","region":"auto","prefix":"p/","nightlyHour":3,"credentialsConfigured":false,"encryptionKeyConfigured":false,"localCount":1,"remoteStatus":"ok"}"#
        let status = try JSONDecoder().decode(SQLiteBackupStatus.self, from: Data(old.utf8))
        #expect(status.localCount == 1 && status.rcloneInstalled == nil && status.keyExportConfirmed == nil)
    }

    // MARK: settings, Keychain and commands

    @Test func backupKeychainItemsAreNeverGranted() {
        for service in ["Switchboard.SQLiteBackup", "Switchboard.SQLiteBackup.v1", SQLiteBackupKeychain.service] {
            #expect(KeychainItemRule.checked(.init(service: service)) == .failure(.reserved), "\(service)")
        }
    }

    @Test func settingsAreNormalizedAndSurviveMissingFields() throws {
        let config = try SQLiteBackupConfig(remoteEnabled: true, endpoint: " https://acc.r2.cloudflarestorage.com/ ", bucket: "my-bucket", region: "", prefix: "/mac").validated()
        #expect(config.endpoint == "https://acc.r2.cloudflarestorage.com" && config.region == "auto" && config.prefix == "mac/")
        #expect(try JSONDecoder().decode(SQLiteBackupConfig.self, from: Data(#"{"bucket":"b"}"#.utf8)) == SQLiteBackupConfig(bucket: "b"))
    }

    @Test func theCommandLineReadsTheSavedSettings() async throws {
        try await withFolder { root in
            #expect(try SQLiteBackupConfig.stored(in: root) == .default)
            let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
            var state = try await store.load()
            state.sqliteBackup = SQLiteBackupConfig(localEnabled: false, nightlyHour: 5)
            try await store.save(state)
            #expect(try SQLiteBackupConfig.stored(in: root) == state.sqliteBackup)
        }
    }

    @Test func remoteBackupCommandsAreValidated() throws {
        let owner = UUID().uuidString, device = UUID().uuidString, project = UUID().uuidString
        let now = try RemoteCommand.runBackupNow(owner: owner, device: device, project: project)
        try now.validate()
        #expect(try now.chat == "backup:now" && now.control().action == "run_backup_now")
        var misplaced = now; misplaced.chat = "backup:config"
        #expect(throws: RemoteFailure.self) { try misplaced.validate() }

        let valid = RemoteBackupConfig(SQLiteBackupConfig(remoteEnabled: true, endpoint: "https://acc.r2.cloudflarestorage.com", bucket: "switchboard"))
        let configure = try RemoteCommand.configureBackup(owner: owner, device: device, project: project, config: valid)
        try configure.validate()
        #expect(try configure.chat == "backup:config" && configure.control().backupConfig == valid)

        let changes: [(String, (inout RemoteBackupConfig) -> Void)] = [
            ("http", { $0.endpoint = "http://acc.r2.cloudflarestorage.com" }), ("user", { $0.endpoint = "https://a:b@acc.example.com" }),
            ("query", { $0.endpoint = "https://acc.example.com?x=1" }), ("path", { $0.endpoint = "https://acc.example.com/bucket" }),
            ("no endpoint", { $0.endpoint = "" }), ("bucket case", { $0.bucket = "Bad_Bucket" }), ("short bucket", { $0.bucket = "ab" }),
            ("prefix", { $0.prefix = "../up" }), ("region", { $0.region = "us east" }), ("hour", { $0.nightlyHour = 24 }),
        ]
        for (label, change) in changes {
            var config = valid
            change(&config)
            #expect(throws: RemoteFailure.self, "\(label)") { try RemoteCommand.configureBackup(owner: owner, device: device, project: project, config: config) }
            // The Mac checks a hand-made command too.
            var forged = configure
            forged.text = String(decoding: try JSONEncoder().encode(RemoteControl(action: RemoteControl.configureBackup, backupConfig: config)), as: UTF8.self)
            #expect(throws: RemoteFailure.self, "\(label)") { try forged.validate() }
        }
    }
}

/// One bucket in memory behind `URLProtocol`, found by its host so parallel tests do not meet.
private final class S3Server: @unchecked Sendable {
    struct Request { let method: String, authorization: String }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var servers: [String: S3Server] = [:]
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [S3Protocol.self]
        return URLSession(configuration: configuration)
    }()
    static func find(_ host: String?) -> S3Server? { lock.withLock { host.flatMap { servers[$0] } } }
    static func stop(_ host: String) { lock.withLock { servers[host] = nil } }

    private let lock = NSLock(), pageSize: Int
    private var storedObjects: [String: Data] = [:], storedRequests: [Request] = []
    var failure: (Int, String)?
    var objects: [String: Data] {
        get { lock.withLock { storedObjects } }
        set { lock.withLock { storedObjects = newValue } }
    }
    var requests: [Request] { lock.withLock { storedRequests } }
    init(pageSize: Int = 1000) { self.pageSize = pageSize }
    func start() -> String {
        let host = UUID().uuidString.lowercased() + ".example.com"
        Self.lock.withLock { Self.servers[host] = self }
        return host
    }

    func answer(_ request: URLRequest, body: Data) -> (Int, Data) {
        lock.withLock {
            let method = request.httpMethod ?? ""
            storedRequests.append(Request(method: method, authorization: request.value(forHTTPHeaderField: "Authorization") ?? ""))
            if let failure { return (failure.0, Data(failure.1.utf8)) }
            guard let parts = request.url.flatMap({ URLComponents(url: $0, resolvingAgainstBaseURL: false) }), parts.path.hasPrefix("/backups"),
                  request.value(forHTTPHeaderField: "x-amz-content-sha256") == SHA256.hash(data: body).map({ String(format: "%02x", $0) }).joined() else { return (400, Data()) }
            let key = String(parts.path.dropFirst("/backups/".count))
            switch method {
            case "PUT": storedObjects[key] = body; return (200, Data())
            case "DELETE": storedObjects[key] = nil; return (204, Data())
            case "GET" where !key.isEmpty: return storedObjects[key].map { (200, $0) } ?? (404, Data())
            default:
                func query(_ name: String) -> String? { parts.queryItems?.first { $0.name == name }?.value }
                let keys = storedObjects.keys.filter { $0.hasPrefix(query("prefix") ?? "") }.sorted()
                // The token has characters that must be encoded.
                let start = query("continuation-token").flatMap { Int($0.dropFirst("a+/=".count)) } ?? 0, end = min(start + pageSize, keys.count)
                let contents = keys[start..<end].map { "<Contents><Key>\($0)</Key></Contents>" }.joined()
                let more = end < keys.count ? "<IsTruncated>true</IsTruncated><NextContinuationToken>a+/=\(end)</NextContinuationToken>" : "<IsTruncated>false</IsTruncated>"
                return (200, Data("<?xml version=\"1.0\"?><ListBucketResult xmlns=\"http://s3.amazonaws.com/doc/2006-03-01/\">\(more)\(contents)</ListBucketResult>".utf8))
            }
        }
    }
}

private final class S3Protocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let server = S3Server.find(request.url?.host), let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost)); return
        }
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
        }
        let (status, data) = server.answer(request, body: body)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
