import Compression
import CryptoKit
import CSQLite
import Foundation
import os

// MARK: - Settings and status

public enum SQLiteBackupRemoteProvider: String, Codable, Sendable, CaseIterable { case s3, googleDrive = "google_drive" }

/// Backup settings in `SavedState`. The credentials and the encryption key live only in the Keychain (`SQLiteBackupKeychain`).
public struct SQLiteBackupConfig: Codable, Equatable, Sendable {
    public static let defaultRegion = "auto"
    public static let defaultPrefix = "switchboard-backups/"
    public static let defaultRcloneRemoteName = "switchboard-gdrive"
    public static let defaultGoogleDriveRootPath = "Switchboard"
    public static let defaultRemoteRetentionDays = 14
    /// Folder of the archives under `googleDriveRootPath`; its neighbour `sessions/` is never rotated.
    public static let googleDriveBackupsPrefix = "backups/"
    public static let defaultColdOffloadInactivityDays = 30
    private static let retentionDaysRange = 1...3650
    public static let `default` = SQLiteBackupConfig()

    public var localEnabled: Bool
    public var remoteEnabled: Bool
    /// HTTPS origin of an S3-compatible service, without the bucket.
    public var endpoint: String
    public var bucket: String
    public var region: String
    public var prefix: String
    /// Local hour of the nightly run.
    public var nightlyHour: Int
    public var remoteProvider: SQLiteBackupRemoteProvider
    /// Name of the remote in the app-owned `rclone.conf`.
    public var rcloneRemoteName: String
    public var googleDriveRootPath: String
    /// Age limit of the archives in Google Drive. S3 and the Mac keep a number of archives instead.
    public var remoteRetentionDays: Int
    /// `SQLiteBackupCrypto.keyID` of the key that the user has exported.
    public var keyExportConfirmedKeyID: String?
    /// The nightly run also moves the sessions of old chats to Google Drive (`ColdSessionOffloadManager`).
    public var coldOffloadEnabled: Bool
    /// Days without use after which a chat is old.
    public var coldOffloadInactivityDays: Int

    /// Without `remoteProvider`, an endpoint or a bucket means S3.
    public init(localEnabled: Bool = true, remoteEnabled: Bool = false, endpoint: String = "", bucket: String = "",
                region: String = defaultRegion, prefix: String = defaultPrefix, nightlyHour: Int = 3,
                remoteProvider: SQLiteBackupRemoteProvider? = nil, rcloneRemoteName: String = defaultRcloneRemoteName,
                googleDriveRootPath: String = defaultGoogleDriveRootPath, remoteRetentionDays: Int = defaultRemoteRetentionDays,
                keyExportConfirmedKeyID: String? = nil, coldOffloadEnabled: Bool = false,
                coldOffloadInactivityDays: Int = defaultColdOffloadInactivityDays) {
        self.localEnabled = localEnabled; self.remoteEnabled = remoteEnabled; self.endpoint = endpoint; self.bucket = bucket
        self.region = region; self.prefix = prefix; self.nightlyHour = nightlyHour
        self.remoteProvider = remoteProvider ?? Self.inferredProvider(endpoint: endpoint, bucket: bucket)
        self.rcloneRemoteName = rcloneRemoteName; self.googleDriveRootPath = googleDriveRootPath
        self.remoteRetentionDays = remoteRetentionDays; self.keyExportConfirmedKeyID = keyExportConfirmedKeyID
        self.coldOffloadEnabled = coldOffloadEnabled; self.coldOffloadInactivityDays = coldOffloadInactivityDays
    }
    private static func inferredProvider(endpoint: String, bucket: String) -> SQLiteBackupRemoteProvider {
        endpoint.isEmpty && bucket.isEmpty ? .googleDrive : .s3
    }
    /// A missing key takes its default: one absent field must not make the whole saved state unreadable.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self), base = Self.default
        localEnabled = try values.decodeIfPresent(Bool.self, forKey: .localEnabled) ?? base.localEnabled
        remoteEnabled = try values.decodeIfPresent(Bool.self, forKey: .remoteEnabled) ?? base.remoteEnabled
        endpoint = try values.decodeIfPresent(String.self, forKey: .endpoint) ?? base.endpoint
        bucket = try values.decodeIfPresent(String.self, forKey: .bucket) ?? base.bucket
        region = try values.decodeIfPresent(String.self, forKey: .region) ?? base.region
        prefix = try values.decodeIfPresent(String.self, forKey: .prefix) ?? base.prefix
        nightlyHour = try values.decodeIfPresent(Int.self, forKey: .nightlyHour) ?? base.nightlyHour
        remoteProvider = try values.decodeIfPresent(SQLiteBackupRemoteProvider.self, forKey: .remoteProvider)
            ?? Self.inferredProvider(endpoint: endpoint, bucket: bucket)
        rcloneRemoteName = try values.decodeIfPresent(String.self, forKey: .rcloneRemoteName) ?? base.rcloneRemoteName
        googleDriveRootPath = try values.decodeIfPresent(String.self, forKey: .googleDriveRootPath) ?? base.googleDriveRootPath
        remoteRetentionDays = try values.decodeIfPresent(Int.self, forKey: .remoteRetentionDays) ?? base.remoteRetentionDays
        keyExportConfirmedKeyID = try values.decodeIfPresent(String.self, forKey: .keyExportConfirmedKeyID)
        coldOffloadEnabled = try values.decodeIfPresent(Bool.self, forKey: .coldOffloadEnabled) ?? base.coldOffloadEnabled
        coldOffloadInactivityDays = try values.decodeIfPresent(Int.self, forKey: .coldOffloadInactivityDays) ?? base.coldOffloadInactivityDays
    }

    /// Start of every archive key in the selected storage.
    var remotePrefix: String { remoteProvider == .s3 ? prefix : Self.googleDriveBackupsPrefix }

    public enum ValidationError: Error, Equatable, Sendable, LocalizedError {
        case endpoint, bucket, region, prefix, nightlyHour, rcloneRemoteName, googleDriveRootPath, remoteRetentionDays
        case coldOffloadInactivityDays
        public var errorDescription: String? {
            switch self {
            case .endpoint: L10n.text("Адрес S3/R2 должен быть HTTPS-адресом без пути, параметров и имени пользователя.",
                                      "The S3/R2 endpoint must be an HTTPS origin without a path, query or user name.")
            case .bucket: L10n.text("Имя bucket: 3–63 строчные латинские буквы, цифры, точки или дефисы.",
                                    "Bucket name: 3–63 lowercase letters, digits, dots or hyphens.")
            case .region: L10n.text("Недопустимый регион S3/R2.", "Invalid S3/R2 region.")
            case .prefix: L10n.text("Недопустимый префикс: до 128 символов, без «..».", "Invalid prefix: up to 128 characters, without \"..\".")
            case .nightlyHour: L10n.text("Час ночного дампа должен быть от 0 до 23.", "The hour of the nightly backup must be from 0 to 23.")
            case .rcloneRemoteName: L10n.text("Недопустимое имя подключения rclone: до 64 латинских букв, цифр, точек, дефисов или подчёркиваний.",
                                              "Invalid rclone remote name: up to 64 Latin letters, digits, dots, hyphens or underscores.")
            case .googleDriveRootPath: L10n.text("Недопустимая папка Google Drive: до 128 символов, без «..» и «:».",
                                                 "Invalid Google Drive folder: up to 128 characters, without \"..\" and \":\".")
            case .remoteRetentionDays: L10n.text("Срок хранения в Google Drive должен быть от 1 до 3650 дней.",
                                                 "The Google Drive retention must be from 1 to 3650 days.")
            case .coldOffloadInactivityDays: L10n.text("Срок неактивности чата для выгрузки должен быть от 1 до 3650 дней.",
                                                       "The chat inactivity for offloading must be from 1 to 3650 days.")
            }
        }
    }

    public func normalized() -> Self {
        func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
        var value = self
        value.endpoint = trimmed(endpoint)
        while value.endpoint.hasSuffix("/") { value.endpoint.removeLast() }
        value.bucket = trimmed(bucket)
        value.region = trimmed(region).isEmpty ? Self.defaultRegion : trimmed(region)
        value.prefix = String(trimmed(prefix).drop { $0 == "/" })
        if value.prefix.isEmpty { value.prefix = Self.defaultPrefix }
        if !value.prefix.hasSuffix("/") { value.prefix += "/" }
        value.nightlyHour = min(max(nightlyHour, 0), 23)
        value.rcloneRemoteName = trimmed(rcloneRemoteName).isEmpty ? Self.defaultRcloneRemoteName : trimmed(rcloneRemoteName)
        value.googleDriveRootPath = googleDriveRootPath.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "/")))
        if value.googleDriveRootPath.isEmpty { value.googleDriveRootPath = Self.defaultGoogleDriveRootPath }
        value.remoteRetentionDays = min(max(remoteRetentionDays, Self.retentionDaysRange.lowerBound), Self.retentionDaysRange.upperBound)
        value.coldOffloadInactivityDays = min(max(coldOffloadInactivityDays, Self.retentionDaysRange.lowerBound), Self.retentionDaysRange.upperBound)
        return value
    }

    /// The normalized settings, or why they are refused. An empty endpoint and bucket are allowed while S3 uploads are off.
    public func validated() throws(ValidationError) -> Self {
        guard (0...23).contains(nightlyHour) else { throw .nightlyHour }
        guard Self.retentionDaysRange.contains(remoteRetentionDays) else { throw .remoteRetentionDays }
        guard Self.retentionDaysRange.contains(coldOffloadInactivityDays) else { throw .coldOffloadInactivityDays }
        let value = normalized(), needsS3 = value.remoteEnabled && value.remoteProvider == .s3
        if needsS3 || !value.endpoint.isEmpty {
            guard let parts = URLComponents(string: value.endpoint), parts.scheme?.lowercased() == "https",
                  let host = parts.host, !host.contains("*"), AllowedDomainRule.normalize(host) != nil,
                  parts.port.map({ (1...65_535).contains($0) }) ?? true,
                  parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil, parts.path.isEmpty else { throw .endpoint }
        }
        func lowercaseOrDigit(_ character: Character) -> Bool { character.isASCII && (character.isLowercase || character.isNumber) }
        if needsS3 || !value.bucket.isEmpty {
            guard (3...63).contains(value.bucket.count), !value.bucket.contains(".."),
                  value.bucket.allSatisfy({ lowercaseOrDigit($0) || $0 == "." || $0 == "-" }),
                  let first = value.bucket.first, let last = value.bucket.last, lowercaseOrDigit(first), lowercaseOrDigit(last) else { throw .bucket }
        }
        guard value.region.count <= 32, value.region.allSatisfy({ lowercaseOrDigit($0) || $0 == "-" }) else { throw .region }
        guard value.prefix.count <= 128, !value.prefix.contains(".."), !value.prefix.contains("//"),
              value.prefix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "/-_.".contains($0)) }) else { throw .prefix }
        // Both go into an rclone path: a colon or a comma there selects another remote or its options.
        guard value.rcloneRemoteName.count <= 64, value.rcloneRemoteName.first.map({ $0.isLetter || $0.isNumber }) == true,
              value.rcloneRemoteName.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) else { throw .rcloneRemoteName }
        let folders = value.googleDriveRootPath.split(separator: "/", omittingEmptySubsequences: false)
        guard value.googleDriveRootPath.count <= 128, folders.allSatisfy({ !["", ".", ".."].contains($0) }),
              value.googleDriveRootPath.allSatisfy({ $0.isLetter || $0.isNumber || "/-_. ".contains($0) }) else { throw .googleDriveRootPath }
        return value
    }
}

extension SQLiteBackupConfig {
    /// The settings saved in the data folder. It reads only, so a helper command never changes data under the running app.
    public static func stored(in dataRoot: URL) throws -> Self {
        struct State: Decodable { var sqliteBackup: SQLiteBackupConfig? }
        let file = dataRoot.appendingPathComponent("metadata.sqlite")
        guard FileManager.default.fileExists(atPath: file.path) else { return .default }
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        let failed = ClientFailure(L10n.text("Не удалось прочитать настройки дампов", "Could not read the backup settings"))
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw failed }
        sqlite3_busy_timeout(db, 5000)
        guard sqlite3_prepare_v2(db, "SELECT value FROM state WHERE key = 'app'", -1, &statement, nil) == SQLITE_OK else { throw failed }
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return .default
        case SQLITE_ROW:
            guard let bytes = sqlite3_column_blob(statement, 0) else { throw failed }
            return try JSONDecoder().decode(State.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))).sqliteBackup ?? .default
        default: throw failed
        }
    }
}

public enum SQLiteBackupTier: String, Codable, Sendable, CaseIterable { case daily, weekly }

/// Non-secret state of the backups; also the format of `backups/status.json`.
public struct SQLiteBackupStatus: Codable, Equatable, Sendable {
    public enum Remote: String, Codable, Sendable {
        case disabled, notConfigured = "not_configured", uploading, ok, error
    }
    public var running = false
    public var localEnabled: Bool
    public var remoteEnabled: Bool
    public var endpoint: String
    public var bucket: String
    public var region: String
    public var prefix: String
    public var nightlyHour: Int
    public var credentialsConfigured = false
    public var encryptionKeyConfigured = false
    public var lastBackupAt: Date?
    public var lastBackupTier: SQLiteBackupTier?
    public var lastCompressedBytes: Int64?
    public var localCount = 0
    /// `ok` without `lastRemoteUploadAt` means that uploads are set up and none has run.
    public var remoteStatus = Remote.disabled
    public var lastRemoteUploadAt: Date?
    public var remoteCount: Int?
    public var lastError: String?
    /// Kind of `lastError` when it is known.
    public var lastErrorCode: BackupRemoteErrorCode?
    /// Absent in a status of an older version, which knew only S3.
    public var remoteProvider: SQLiteBackupRemoteProvider?
    public var rcloneRemoteName: String?
    public var googleDriveRootPath: String?
    public var remoteRetentionDays: Int?
    public var rcloneInstalled: Bool?
    public var googleDriveConfigured: Bool?
    /// True when the user has exported the current encryption key. Nil when the Keychain does not tell.
    public var keyExportConfirmed: Bool?

    public init(config: SQLiteBackupConfig) {
        localEnabled = config.localEnabled; remoteEnabled = config.remoteEnabled; endpoint = config.endpoint; bucket = config.bucket
        region = config.region; prefix = config.prefix; nightlyHour = config.nightlyHour
        remoteProvider = config.remoteProvider; rcloneRemoteName = config.rcloneRemoteName; googleDriveRootPath = config.googleDriveRootPath
        remoteRetentionDays = config.remoteRetentionDays
    }

    /// True when both statuses describe the same place in the cloud.
    func hasSameRemote(as other: Self) -> Bool {
        let provider = remoteProvider ?? .s3
        guard provider == other.remoteProvider ?? .s3 else { return false }
        return switch provider {
        case .s3: endpoint == other.endpoint && bucket == other.bucket && prefix == other.prefix
        case .googleDrive: rcloneRemoteName == other.rcloneRemoteName && googleDriveRootPath == other.googleDriveRootPath
        }
    }
}

/// Kinds of failure that a client can explain and act on.
public enum BackupRemoteErrorCode: String, Codable, Sendable, CaseIterable {
    case authRequired = "auth_required", network, quotaExceeded = "quota_exceeded", rcloneNotInstalled = "rclone_not_installed"
    case checksumMismatch = "checksum_mismatch", keychainUnavailable = "keychain_unavailable"

    public init?(_ error: Error) {
        switch error {
        case SQLiteBackupError.remote(let code): self = code
        case SQLiteBackupError.keychain: self = .keychainUnavailable
        case is URLError: self = .network
        default: return nil
        }
    }
    /// Errors that wait for the user instead of automatic retries.
    public var requiresUserAction: Bool { [.authRequired, .quotaExceeded, .rcloneNotInstalled].contains(self) }

    public var text: String {
        switch self {
        case .authRequired: L10n.text("Нужно подключить Google Drive заново.", "Google Drive must be connected again.")
        case .network: L10n.text("Google Drive недоступен: ошибка сети или истекло время ожидания.", "Google Drive is not reachable: network error or timeout.")
        case .quotaExceeded: L10n.text("Превышена квота Google Drive.", "The Google Drive quota is exceeded.")
        case .rcloneNotInstalled: L10n.text("Не найден rclone. Установи его: brew install rclone.", "rclone was not found. Install it: brew install rclone.")
        case .checksumMismatch: L10n.text("Загруженный файл не прошёл проверку контрольной суммы.", "The uploaded file failed its checksum verification.")
        case .keychainUnavailable: L10n.text("Связка ключей недоступна.", "The Keychain is not available.")
        }
    }
}

public enum SQLiteBackupError: Error, Equatable, Sendable, LocalizedError {
    case nothingEnabled, noDatabases, tooLarge
    case archive(String), database(String)
    case keyMissing, keyInvalid, decryption, credentialsMissing, credentialsInvalid, keychain(Int32)
    case destinationNotEmpty(String)
    case http(Int, code: String?), response
    /// An encryption key was used before and is gone; a new one would hide the loss.
    case keyRecreationRefused
    case remote(BackupRemoteErrorCode)
    /// Exit code of a failure that has no `BackupRemoteErrorCode`.
    case rclone(Int32)

    public var errorDescription: String? {
        switch self {
        case .nothingEnabled: L10n.text("Локальные и облачные дампы выключены.", "Local and cloud backups are off.")
        case .noDatabases: L10n.text("Не найдено ни одной базы данных для дампа.", "No database to back up was found.")
        case .tooLarge: L10n.text("База данных слишком велика для архива.", "A database is too large for the archive.")
        case .archive(let detail): L10n.text("Архив повреждён или не является дампом Switchboard (\(detail)).", "The archive is damaged or is not a Switchboard backup (\(detail)).")
        case .database(let name): L10n.text("База \(name) в архиве не прошла проверку.", "The database \(name) in the archive failed its check.")
        case .keyMissing: L10n.text("Нет ключа шифрования дампов.", "The backup encryption key is missing.")
        case .keyInvalid: L10n.text("Ключ шифрования дампов имеет неверный формат.", "The backup encryption key has a wrong format.")
        case .decryption: L10n.text("Не удалось расшифровать дамп: неверный ключ или повреждённый файл.", "Could not decrypt the backup: wrong key or damaged file.")
        case .credentialsMissing: L10n.text("Не заданы ключи доступа S3/R2.", "The S3/R2 access keys are not set.")
        case .credentialsInvalid: L10n.text("Ключи доступа S3/R2 имеют неверный формат.", "The S3/R2 access keys have a wrong format.")
        case .keychain(let code): L10n.text("Связка ключей недоступна (код \(code)).", "The Keychain is not available (code \(code)).")
        case .destinationNotEmpty(let name): L10n.text("В папке назначения уже есть \(name). Выбери другую папку.", "The destination folder already has \(name). Choose another folder.")
        case .http(let status, let code): L10n.text("Хранилище S3/R2 ответило ошибкой \(status)", "The S3/R2 storage answered with error \(status)") + (code.map { " (\($0))" } ?? "")
        case .response: L10n.text("Непонятный ответ облачного хранилища.", "Unexpected response of the cloud storage.")
        case .keyRecreationRefused:
            L10n.text("Ключ шифрования пропал из Связки ключей, но им уже зашифрованы данные. Новый ключ не создан: восстанови прежний.",
                      "The encryption key is missing from the Keychain, but data is already encrypted with it. No new key was created: restore the old one.")
        case .remote(let code): code.text
        case .rclone(let status): L10n.text("rclone завершился с ошибкой (код \(status)).", "rclone failed (code \(status)).")
        }
    }

    /// One short line for the status. Errors of the system are cut to a code: their text may hold paths or addresses.
    static func concise(_ error: Error) -> String {
        let text: String = switch error {
        case let error as SQLiteBackupError: error.localizedDescription
        case let error as SQLiteBackupConfig.ValidationError: error.localizedDescription
        case let error as ClientFailure: error.message
        case is CancellationError: L10n.text("Дамп прерван.", "The backup was interrupted.")
        case let error as URLError: L10n.text("Ошибка сети (\(error.code.rawValue)).", "Network error (\(error.code.rawValue)).")
        default: L10n.text("Ошибка дампа (\((error as NSError).domain) \((error as NSError).code)).", "Backup error (\((error as NSError).domain) \((error as NSError).code)).")
        }
        return String(text.prefix(240))
    }
}

// MARK: - Archive

public struct SQLiteBackupManifest: Codable, Equatable, Sendable {
    public struct Database: Codable, Equatable, Sendable {
        public var name: String
        public var sizeBytes: Int64
        public var sha256: String
    }
    public var schemaVersion = 1
    /// ISO 8601.
    public var createdAt: String
    public var tier: SQLiteBackupTier
    public var appVersion: String
    public var databases: [Database]
}

/// A USTAR archive in one gzip member (RFC 1952) that holds `manifest.json` and the databases. Files are streamed.
public enum SQLiteBackupArchive {
    public static let manifestName = "manifest.json"
    /// Databases written into new backups. `ChatSearchIndex.fileName` is omitted because it is a rebuildable cache.
    public static let backupDatabaseNames = ["metadata.sqlite", "capability-ledger.sqlite", AutonomyLedger.fileName]
    /// All database names accepted when restoring an archive (including legacy archives that contain `chat-index.sqlite`)
    /// and checked for conflicts in the restore target folder.
    public static let knownDatabaseNames = backupDatabaseNames + [ChatSearchIndex.fileName]
    private static let block = 512, chunk = 1 << 20
    private static let manifestLimit = 1 << 20

    enum Content { case data(Data), file(URL) }

    /// `databases` are complete copies, named as in `knownDatabaseNames`.
    static func create(at archive: URL, databases: [URL], createdAt: Date, tier: SQLiteBackupTier, appVersion: String) throws {
        let entries = try databases.map { url in
            let (size, digest) = try measure(url)
            return SQLiteBackupManifest.Database(name: url.lastPathComponent, sizeBytes: size, sha256: digest)
        }
        let manifest = SQLiteBackupManifest(createdAt: ISO8601DateFormatter().string(from: createdAt), tier: tier, appVersion: appVersion, databases: entries)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try write([(manifestName, .data(try encoder.encode(manifest)))] + databases.map { ($0.lastPathComponent, .file($0)) }, to: archive, modified: createdAt)
    }

    static func write(_ entries: [(name: String, content: Content)], to archive: URL, modified: Date) throws {
        let output = try GzipWriter(archive)
        for (name, content) in entries {
            switch content {
            case .data(let data):
                try output.write(try header(name: name, size: Int64(data.count), modified: modified))
                try output.write(data)
                try output.write(padding(Int64(data.count)))
            case .file(let url):
                let input = try FileHandle(forReadingFrom: url)
                defer { try? input.close() }
                let size = Int64(try input.seekToEnd())
                try input.seek(toOffset: 0)
                try output.write(try header(name: name, size: size, modified: modified))
                var written: Int64 = 0
                try chunks(of: input) { written += Int64($0.count); try output.write($0) }
                guard written == size else { throw SQLiteBackupError.database(name) }
                try output.write(padding(size))
            }
        }
        try output.write(Data(count: 2 * block))
        try output.finish()
    }

    /// Unpacks into the empty `folder` and verifies everything. The caller deletes `folder` after a failure.
    static func extract(_ archive: URL, to folder: URL) throws -> SQLiteBackupManifest {
        let input = try GzipReader(archive)
        defer { input.close() }
        var manifestData: Data?, found: [String: (size: Int64, sha256: String)] = [:]
        while true {
            let header = [UInt8](try input.read(block))
            if header.allSatisfy({ $0 == 0 }) { break }
            let (name, size) = try entry(header)
            guard found[name] == nil, name != manifestName || manifestData == nil else { throw SQLiteBackupError.archive("duplicate entry") }
            if name == manifestName {
                guard size <= manifestLimit else { throw SQLiteBackupError.archive("manifest size") }
                manifestData = try input.read(Int(size))
            } else {
                let file = folder.appendingPathComponent(name)
                guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
                let output = try FileHandle(forWritingTo: file)
                defer { try? output.close() }
                var digest = SHA256(), left = size
                while left > 0 {
                    try autoreleasepool {
                        let data = try input.read(Int(min(left, Int64(chunk))))
                        digest.update(data: data); try output.write(contentsOf: data)
                        left -= Int64(data.count)
                    }
                }
                found[name] = (size, hex(digest.finalize()))
            }
            _ = try input.read(padding(size).count)
        }
        try input.finish()
        guard let manifestData, let manifest = try? JSONDecoder().decode(SQLiteBackupManifest.self, from: manifestData),
              manifest.schemaVersion == 1 else { throw SQLiteBackupError.archive("manifest") }
        guard !found.isEmpty, manifest.databases.count == found.count, Set(manifest.databases.map(\.name)) == Set(found.keys) else {
            throw SQLiteBackupError.archive("databases")
        }
        for database in manifest.databases {
            guard let actual = found[database.name], actual.size == database.sizeBytes, actual.sha256 == database.sha256,
                  isIntact(folder.appendingPathComponent(database.name)) else { throw SQLiteBackupError.database(database.name) }
        }
        return manifest
    }

    /// `immutable` leaves no write-ahead log files beside the checked copy.
    static func isIntact(_ file: URL) -> Bool {
        var db: OpaquePointer?, statement: OpaquePointer?
        defer { sqlite3_finalize(statement); sqlite3_close(db) }
        guard sqlite3_open_v2(file.absoluteString + "?immutable=1", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "PRAGMA integrity_check", -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return false }
        return String(cString: text) == "ok"
    }

    // MARK: tar

    private static func header(name: String, size: Int64, modified: Date) throws -> Data {
        guard size < 1 << 33 else { throw SQLiteBackupError.tooLarge }
        var bytes = [UInt8](repeating: 0, count: block)
        func put(_ text: String, at offset: Int) { bytes.replaceSubrange(offset..<offset + text.utf8.count, with: Array(text.utf8)) }
        func octal(_ value: Int64, _ width: Int) -> String {
            let digits = String(value, radix: 8)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        guard name.utf8.count <= 100 else { throw SQLiteBackupError.archive("name") }
        put(name, at: 0)
        put(octal(0o600, 7), at: 100); put(octal(0, 7), at: 108); put(octal(0, 7), at: 116)
        put(octal(size, 11), at: 124); put(octal(max(0, Int64(modified.timeIntervalSince1970)), 11), at: 136)
        put("0", at: 156); put("ustar", at: 257); put("00", at: 263)
        put(octal(Int64(checksum(bytes)), 6), at: 148); bytes[154] = 0; bytes[155] = 0x20
        return Data(bytes)
    }
    /// The checksum field itself counts as spaces.
    private static func checksum(_ header: [UInt8]) -> Int {
        header.enumerated().reduce(0) { $0 + ((148..<156).contains($1.offset) ? 0x20 : Int($1.element)) }
    }
    private static func entry(_ header: [UInt8]) throws -> (name: String, size: Int64) {
        func text(_ range: Range<Int>) -> String { String(decoding: header[range].prefix { $0 != 0 }, as: UTF8.self) }
        func octal(_ range: Range<Int>) -> Int64? { Int64(text(range).trimmingCharacters(in: .whitespaces), radix: 8) }
        guard text(257..<263).hasPrefix("ustar"), octal(148..<156) == Int64(checksum(header)), let size = octal(124..<136), size >= 0 else {
            throw SQLiteBackupError.archive("tar header")
        }
        let name = text(0..<100)
        guard header[156] == 0x30 || header[156] == 0, text(345..<500).isEmpty, name == manifestName || knownDatabaseNames.contains(name) else {
            throw SQLiteBackupError.archive("unexpected entry")
        }
        return (name, size)
    }
    private static func padding(_ size: Int64) -> Data { Data(count: Int((Int64(block) - size % Int64(block)) % Int64(block))) }

    // MARK: files

    static func chunks(of input: FileHandle, _ body: (Data) throws -> Void) throws {
        while try autoreleasepool(invoking: {
            guard let data = try input.read(upToCount: chunk), !data.isEmpty else { return false }
            try body(data); return true
        }) {}
    }
    static func measure(_ file: URL) throws -> (Int64, String) {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var digest = SHA256(), size: Int64 = 0
        try chunks(of: input) { digest.update(data: $0); size += Int64($0.count) }
        return (size, hex(digest.finalize()))
    }
}

func hex(_ bytes: some Sequence<UInt8>) -> String { bytes.map { String(format: "%02x", $0) }.joined() }

/// IEEE CRC-32 of gzip, eight bytes per step: the app is usually a debug build, where a bytewise loop takes too long.
struct CRC32 {
    private static let tables: [UInt32] = {
        var tables = [UInt32](repeating: 0, count: 8 * 256)
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
            tables[index] = value
        }
        for index in 256..<tables.count { tables[index] = (tables[index - 256] >> 8) ^ tables[Int(tables[index - 256] & 0xFF)] }
        return tables
    }()
    private var state: UInt32 = 0xFFFF_FFFF
    var value: UInt32 { ~state }

    mutating func update(_ data: Data) {
        var crc = state
        Self.tables.withUnsafeBufferPointer { table in
            data.withUnsafeBytes { bytes in
                var index = 0
                let count = bytes.count
                while index + 8 <= count {
                    let low = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index, as: UInt32.self)) ^ crc
                    let high = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index + 4, as: UInt32.self))
                    let first = table[1792 + Int(low & 0xFF)] ^ table[1536 + Int((low >> 8) & 0xFF)]
                    let second = table[1280 + Int((low >> 16) & 0xFF)] ^ table[1024 + Int(low >> 24)]
                    let third = table[768 + Int(high & 0xFF)] ^ table[512 + Int((high >> 8) & 0xFF)]
                    let fourth = table[256 + Int((high >> 16) & 0xFF)] ^ table[Int(high >> 24)]
                    crc = first ^ second ^ third ^ fourth
                    index += 8
                }
                while index < count { crc = table[Int((crc ^ UInt32(bytes[index])) & 0xFF)] ^ (crc >> 8); index += 1 }
            }
        }
        state = crc
    }
}

final class GzipWriter {
    private let output: FileHandle, filter: OutputFilter
    private var crc = CRC32(), size: UInt32 = 0

    init(_ file: URL) throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: file)
        self.output = output
        // Deflate, no flags, no time, unknown system.
        try output.write(contentsOf: Data([0x1F, 0x8B, 8, 0, 0, 0, 0, 0, 0, 0xFF]))
        filter = try OutputFilter(.compress, using: .zlib, bufferCapacity: 1 << 16) { data in
            if let data { try output.write(contentsOf: data) }
        }
    }
    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }
        crc.update(data); size &+= UInt32(truncatingIfNeeded: data.count)
        try filter.write(data)
    }
    func finish() throws {
        try filter.finalize()
        try output.write(contentsOf: withUnsafeBytes(of: crc.value.littleEndian) { Data($0) } + withUnsafeBytes(of: size.littleEndian) { Data($0) })
        try output.synchronize()
        try output.close()
    }
}

final class GzipReader {
    private let input: FileHandle, filter: InputFilter<Data>, trailer: Data
    private var crc = CRC32(), size: UInt32 = 0

    init(_ file: URL) throws {
        let input = try FileHandle(forReadingFrom: file)
        self.input = input
        let length = try input.seekToEnd()
        guard length > 18 else { throw SQLiteBackupError.archive("gzip") }
        try input.seek(toOffset: length - 8)
        trailer = try input.read(upToCount: 8) ?? Data()
        try input.seek(toOffset: 0)
        guard let header = try input.read(upToCount: 10), header.prefix(4) == Data([0x1F, 0x8B, 8, 0]) else { throw SQLiteBackupError.archive("gzip") }
        var left = length - 18
        filter = try InputFilter(.decompress, using: .zlib, bufferCapacity: 1 << 16) { count in
            guard left > 0, let data = try input.read(upToCount: Int(min(UInt64(count), left))), !data.isEmpty else { return nil }
            left -= UInt64(data.count)
            return data
        }
    }
    func close() { try? input.close() }

    private func next(_ count: Int) throws -> Data? {
        let data: Data?
        do { data = try filter.readData(ofLength: count) } catch { throw SQLiteBackupError.archive("deflate") }
        guard let data, !data.isEmpty else { return nil }
        crc.update(data); size &+= UInt32(truncatingIfNeeded: data.count)
        return data
    }
    func read(_ count: Int) throws -> Data {
        var result = Data()
        while result.count < count {
            guard let data = try next(count - result.count) else { throw SQLiteBackupError.archive("truncated") }
            result.append(data)
        }
        return result
    }
    /// Reads the rest, which may only be zero blocks, and checks the length and the checksum of everything.
    func finish() throws {
        while let data = try next(1 << 16) {
            guard data.allSatisfy({ $0 == 0 }) else { throw SQLiteBackupError.archive("trailing data") }
        }
        let expected = withUnsafeBytes(of: crc.value.littleEndian) { Data($0) } + withUnsafeBytes(of: size.littleEndian) { Data($0) }
        guard trailer == expected else { throw SQLiteBackupError.archive("gzip checksum") }
    }
}

// MARK: - Encryption and Keychain

/// `SWB1` + nonce (12) + ciphertext + tag (16), AES-256-GCM. The magic is authenticated too.
public enum SQLiteBackupCrypto {
    public static let magic = Data("SWB1".utf8)

    public static func generateKey() -> SymmetricKey { SymmetricKey(size: .bits256) }
    public static func key(_ data: Data) throws -> SymmetricKey {
        guard data.count == 32 else { throw SQLiteBackupError.keyInvalid }
        return SymmetricKey(data: data)
    }
    /// Names a key without revealing it: the first 16 hex digits of its SHA-256.
    public static func keyID(for key: SymmetricKey) -> String { String(hex(key.withUnsafeBytes { SHA256.hash(data: $0) }).prefix(16)) }
    public static func seal(_ plaintext: Data, key: SymmetricKey) throws -> Data {
        guard let combined = try AES.GCM.seal(plaintext, using: key, authenticating: magic).combined else { throw SQLiteBackupError.decryption }
        return magic + combined
    }
    public static func open(_ sealed: Data, key: SymmetricKey) throws -> Data {
        guard sealed.starts(with: magic) else { throw SQLiteBackupError.decryption }
        do { return try AES.GCM.open(AES.GCM.SealedBox(combined: sealed.dropFirst(magic.count)), using: key, authenticating: magic) } catch {
            throw SQLiteBackupError.decryption
        }
    }
}

/// The secrets of the backups. `KeychainItemRule.reserved` keeps them away from every project.
public struct SQLiteBackupKeychain: Sendable {
    public static let service = AppIdentity.keychainBackupService + ".v1"
    public enum Account: String, Sendable, CaseIterable {
        case encryptionKey = "encryption-key", accessKeyID = "s3-access-key-id", secretAccessKey = "s3-secret-access-key"
    }
    /// `read` returns nil only for a missing item; every other failure throws, so a locked Keychain never causes a new key.
    public struct Storage: Sendable {
        public var read: @Sendable (Account) throws -> Data?
        public var write: @Sendable (Data?, Account) throws -> Void
        public var exists: @Sendable (Account) -> Bool
        public init(read: @escaping @Sendable (Account) throws -> Data?, write: @escaping @Sendable (Data?, Account) throws -> Void,
                    exists: @escaping @Sendable (Account) -> Bool) {
            self.read = read; self.write = write; self.exists = exists
        }
        public static let live = Self(
            read: { account in try checked { try RemoteVault.readChecked(account.rawValue, service: service) } },
            write: { data, account in try checked { try RemoteVault.save(data, account: account.rawValue, service: service) } },
            exists: { KeychainPresence.status(service: service, account: $0.rawValue) == errSecSuccess })
        private static func checked<T>(_ work: () throws -> T) throws -> T {
            do { return try work() } catch RemoteFailure.keychain(let status) { throw SQLiteBackupError.keychain(status) }
        }
    }
    public static let live = Self(storage: .live)

    private let storage: Storage
    public init(storage: Storage) { self.storage = storage }

    public func isConfigured(_ accounts: Account...) async -> Bool {
        await KeychainOffMain.run { [storage] in accounts.allSatisfy(storage.exists) }
    }
    public func encryptionKey() async throws -> SymmetricKey? {
        try await KeychainOffMain.run { [storage] in try storage.read(.encryptionKey) }.map(SQLiteBackupCrypto.key)
    }
    /// The stored key, created before the first encrypted backup. `keyInUse` is asked only when the Keychain has no key:
    /// true, or a check that fails, means that no new key is made.
    func encryptionKeyCreatingIfMissing(keyInUse: @Sendable () async throws -> Bool = { false }) async throws -> SymmetricKey {
        if let key = try await encryptionKey() { return key }
        guard try await !keyInUse() else { throw SQLiteBackupError.keyRecreationRefused }
        let fresh = SQLiteBackupCrypto.generateKey().withUnsafeBytes { Data($0) }
        try await KeychainOffMain.run { [storage] in try storage.write(fresh, .encryptionKey) }
        // Only a key that can be read back may encrypt a backup.
        guard let key = try await encryptionKey() else { throw SQLiteBackupError.keyMissing }
        return key
    }
    func credentials() async throws -> S3Credentials? {
        try await KeychainOffMain.run { [storage] in
            guard let id = try storage.read(.accessKeyID), let secret = try storage.read(.secretAccessKey) else { return nil }
            return S3Credentials(accessKeyID: String(decoding: id, as: UTF8.self), secretAccessKey: String(decoding: secret, as: UTF8.self))
        }
    }
    public func setCredentials(accessKeyID: String, secretAccessKey: String) async throws {
        let values = [accessKeyID, secretAccessKey].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard values.allSatisfy({ (1...256).contains($0.utf8.count) && $0.utf8.allSatisfy { (0x21...0x7E).contains($0) } }) else {
            throw SQLiteBackupError.credentialsInvalid
        }
        try await KeychainOffMain.run { [storage] in
            try storage.write(Data(values[0].utf8), .accessKeyID)
            try storage.write(Data(values[1].utf8), .secretAccessKey)
        }
    }
    /// The encryption key stays: without it the uploaded backups are unreadable.
    public func clearCredentials() async throws {
        try await KeychainOffMain.run { [storage] in
            try storage.write(nil, .accessKeyID)
            try storage.write(nil, .secretAccessKey)
        }
    }
}

// MARK: - Remote storage

public struct BackupRemoteObject: Equatable, Sendable {
    /// Full key, prefix included.
    public let key: String
    /// Absent when the listing of the storage does not tell it.
    public var size: Int64?
    public var md5: String?
    /// Names one object where several can have the same key, also in the trash.
    public var id: String?
    public var modTime: Date?
}

/// A place for encrypted archives. Keys are relative to the root of the storage, with `/` between folders.
public protocol BackupRemoteTransport: Sendable {
    func listObjects(prefix: String) async throws -> [BackupRemoteObject]
    func putObject(_ data: Data, key: String) async throws
    func getObject(_ key: String) async throws -> Data
    /// Moves the object to the trash when the storage has one.
    func trashObject(_ key: String) async throws
    /// Throws unless the storage holds the object as `data`.
    func verifyObject(_ key: String, matches data: Data) async throws
    /// The file variants never hold the content in memory where the storage allows it.
    func putFile(_ file: URL, key: String) async throws
    /// Also for an object of `listTrashedObjects`.
    func getFile(_ object: BackupRemoteObject, to file: URL) async throws
    /// The newest object that the storage holds as `file`; throws without one.
    func verifyFile(_ key: String, matches file: URL) async throws -> BackupRemoteObject
    /// Empty when the storage has no trash.
    func listTrashedObjects(prefix: String) async throws -> [BackupRemoteObject]
    /// Writes, checks, reads and removes a small object under `prefix`.
    func testConnection(prefix: String) async throws
}

extension BackupRemoteTransport {
    public func putFile(_ file: URL, key: String) async throws { try await putObject(Data(contentsOf: file, options: .mappedIfSafe), key: key) }
    public func getFile(_ object: BackupRemoteObject, to file: URL) async throws { try await getObject(object.key).write(to: file) }
    public func verifyFile(_ key: String, matches file: URL) async throws -> BackupRemoteObject {
        try await verifyObject(key, matches: Data(contentsOf: file, options: .mappedIfSafe))
        return BackupRemoteObject(key: key)
    }
    public func listTrashedObjects(prefix: String) async throws -> [BackupRemoteObject] { [] }
    public func testConnection(prefix: String) async throws {
        let key = prefix + "connection-test-" + UUID().uuidString, data = Data(key.utf8)
        try await putObject(data, key: key)
        do {
            try await verifyObject(key, matches: data)
            guard try await getObject(key) == data else { throw SQLiteBackupError.remote(.checksumMismatch) }
        } catch {
            try? await trashObject(key)
            throw error
        }
        try await trashObject(key)
    }
}

// MARK: - S3

struct S3Credentials: Sendable { let accessKeyID: String, secretAccessKey: String }

private func utcFormatter(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(identifier: "UTC"); formatter.dateFormat = format
    return formatter
}

/// AWS Signature Version 4 for a request whose payload hash is known.
struct S3SigV4Signer: Sendable {
    let credentials: S3Credentials, region: String
    var service = "s3"

    /// RFC 3986: only unreserved characters stay.
    static func encode(_ text: String, keepingSlash: Bool = false) -> String {
        text.utf8.map { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D, 0x2E, 0x5F, 0x7E: String(UnicodeScalar(byte))
            case 0x2F where keepingSlash: "/"
            default: String(format: "%%%02X", byte)
            }
        }.joined()
    }
    static func canonicalQuery(_ items: [(String, String)]) -> String {
        items.map { (encode($0.0), encode($0.1)) }.sorted { $0 < $1 }.map { $0.0 + "=" + $0.1 }.joined(separator: "&")
    }
    static func timestamp(_ date: Date) -> String { utcFormatter("yyyyMMdd'T'HHmmss'Z'").string(from: date) }

    /// The `Authorization` header. `path` is already encoded; every one of `headers` is signed, so it must hold `host` and `x-amz-date`.
    func authorization(method: String, path: String, query: String, headers: [String: String], payloadSHA256: String, date: Date) -> String {
        let timestamp = Self.timestamp(date), day = String(timestamp.prefix(8))
        let sorted = headers.map { ($0.key.lowercased(), $0.value.trimmingCharacters(in: .whitespaces)) }.sorted { $0.0 < $1.0 }
        let signedHeaders = sorted.map(\.0).joined(separator: ";")
        let request = [method, path, query, sorted.map { $0.0 + ":" + $0.1 + "\n" }.joined(), signedHeaders, payloadSHA256].joined(separator: "\n")
        let scope = [day, region, service, "aws4_request"].joined(separator: "/")
        let text = ["AWS4-HMAC-SHA256", timestamp, scope, hex(SHA256.hash(data: Data(request.utf8)))].joined(separator: "\n")
        let key = [day, region, service, "aws4_request"].reduce(Data(("AWS4" + credentials.secretAccessKey).utf8)) { Self.mac($1, key: $0) }
        return "AWS4-HMAC-SHA256 Credential=\(credentials.accessKeyID)/\(scope),SignedHeaders=\(signedHeaders),Signature=\(hex(Self.mac(text, key: key)))"
    }
    private static func mac(_ text: String, key: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
    }
}

/// Path-style client of one bucket (Cloudflare R2, AWS S3, Railway).
struct S3BackupClient: BackupRemoteTransport {
    private static let maximumPages = 100
    private let endpoint: URLComponents, bucket: String, signer: S3SigV4Signer, session: URLSession

    /// `config` must be validated.
    init(config: SQLiteBackupConfig, credentials: S3Credentials, session: URLSession) throws {
        guard let endpoint = URLComponents(string: config.endpoint) else { throw SQLiteBackupConfig.ValidationError.endpoint }
        self.endpoint = endpoint; bucket = config.bucket; self.session = session
        signer = S3SigV4Signer(credentials: credentials, region: config.region)
    }

    func putObject(_ data: Data, key: String) async throws { _ = try await send("PUT", key: key, body: data) }
    func getObject(_ key: String) async throws -> Data { try await send("GET", key: key) }
    /// S3 has no trash: the object is deleted.
    func trashObject(_ key: String) async throws { _ = try await send("DELETE", key: key) }
    /// The storage checks the signed SHA-256 of an upload itself, so a listed object is a complete one.
    func verifyObject(_ key: String, matches _: Data) async throws {
        guard try await listObjects(prefix: key).contains(where: { $0.key == key }) else { throw SQLiteBackupError.response }
    }
    /// Every object under `prefix` (ListObjectsV2).
    func listObjects(prefix: String) async throws -> [BackupRemoteObject] {
        var keys: [String] = [], token: String?
        for _ in 0..<Self.maximumPages {
            let data = try await send("GET", query: [("list-type", "2"), ("prefix", prefix)] + (token.map { [("continuation-token", $0)] } ?? []))
            let page = try S3ListParser.parse(data)
            keys += page.keys
            guard page.isTruncated else { return keys.map { BackupRemoteObject(key: $0) } }
            guard let next = page.nextToken, next != token else { throw SQLiteBackupError.response }
            token = next
        }
        throw SQLiteBackupError.response
    }

    private func send(_ method: String, key: String? = nil, query: [(String, String)] = [], body: Data = Data()) async throws -> Data {
        let path = "/" + bucket + (key.map { "/" + S3SigV4Signer.encode($0, keepingSlash: true) } ?? "")
        let query = S3SigV4Signer.canonicalQuery(query), date = Date(), digest = hex(SHA256.hash(data: body))
        let port = endpoint.port.flatMap { $0 == 443 ? nil : ":\($0)" } ?? ""
        guard let name = endpoint.host?.lowercased(), let url = URL(string: "https://" + name + port + path + (query.isEmpty ? "" : "?" + query)) else {
            throw SQLiteBackupConfig.ValidationError.endpoint
        }
        var headers = ["host": name + port, "x-amz-content-sha256": digest, "x-amz-date": S3SigV4Signer.timestamp(date)]
        let authorization = signer.authorization(method: method, path: path, query: query, headers: headers, payloadSHA256: digest, date: date)
        headers["host"] = nil // URLSession sets the same value itself.
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        if method == "PUT" {
            request.httpBody = body
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode else { throw SQLiteBackupError.response }
        // Only the error code: the message of S3 may repeat the access key ID.
        guard (200..<300).contains(status) else { throw SQLiteBackupError.http(status, code: S3ListParser.errorCode(data)) }
        return data
    }
}

private final class S3ListParser: NSObject, XMLParserDelegate {
    private var root: String?, path: [String] = [], text = ""
    private var keys: [String] = [], isTruncated = false, nextToken: String?, code: String?

    private static func run(_ data: Data) -> S3ListParser? {
        let parser = XMLParser(data: data), result = S3ListParser()
        parser.delegate = result
        return parser.parse() ? result : nil
    }
    static func parse(_ data: Data) throws -> (keys: [String], isTruncated: Bool, nextToken: String?) {
        guard let result = run(data), result.root == "ListBucketResult" else { throw SQLiteBackupError.response }
        return (result.keys, result.isTruncated, result.nextToken)
    }
    static func errorCode(_ data: Data) -> String? {
        guard let code = run(data)?.code, (1...64).contains(code.count), code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return code
    }
    func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        if root == nil { root = name }
        path.append(name); text = ""
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        switch path.dropFirst().joined(separator: "/") {
        case "Contents/Key": keys.append(text)
        case "IsTruncated": isTruncated = text.trimmingCharacters(in: .whitespacesAndNewlines) == "true"
        case "NextContinuationToken": nextToken = text
        case "Code": code = text
        default: break
        }
        path.removeLast(); text = ""
    }
}

// MARK: - Retention and schedule

/// Grandfather-father-son rotation over file names; other files are never touched.
public enum SQLiteBackupRetention {
    public static let maxDaily = 5, maxWeekly = 2
    static let encryptedSuffix = ".enc"
    private static let namePrefix = "switchboard-backup-", nameSuffix = ".tar.gz", dateFormat = "yyyy-MM-dd'T'HHmmss'Z'"
    private static let day: TimeInterval = 24 * 3600

    struct Archive: Equatable { let name: String, tier: SQLiteBackupTier, date: Date }

    static func fileName(tier: SQLiteBackupTier, date: Date) -> String {
        namePrefix + tier.rawValue + "-" + utcFormatter(dateFormat).string(from: date) + nameSuffix
    }
    static func parse(_ name: String) -> Archive? {
        let plain = name.hasSuffix(encryptedSuffix) ? String(name.dropLast(encryptedSuffix.count)) : name
        guard plain.hasPrefix(namePrefix), plain.hasSuffix(nameSuffix) else { return nil }
        let parts = plain.dropFirst(namePrefix.count).dropLast(nameSuffix.count).split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let tier = SQLiteBackupTier(rawValue: String(parts[0])),
              let date = utcFormatter(dateFormat).date(from: String(parts[1])), fileName(tier: tier, date: date) == plain else { return nil }
        return Archive(name: name, tier: tier, date: date)
    }
    /// Weekly on Sunday (UTC), and also when a Sunday was missed: the last weekly backup is a week old, or there is none
    /// after six days of backups.
    static func tier(now: Date, existing: [String]) -> SQLiteBackupTier {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: "UTC")!
        if calendar.component(.weekday, from: now) == 1 { return .weekly }
        let archives = existing.compactMap(parse)
        if let weekly = archives.filter({ $0.tier == .weekly }).map(\.date).max() {
            return now.timeIntervalSince(weekly) >= 7 * day ? .weekly : .daily
        }
        guard let oldest = archives.map(\.date).min() else { return .daily }
        return now.timeIntervalSince(oldest) >= 6 * day ? .weekly : .daily
    }
    /// Names to delete, oldest beyond the limit of their tier.
    static func prunable(_ names: [String]) -> [String] {
        let archives = names.compactMap(parse).sorted { $0.date > $1.date }
        return archives.filter { $0.tier == .daily }.dropFirst(maxDaily).map(\.name) + archives.filter { $0.tier == .weekly }.dropFirst(maxWeekly).map(\.name)
    }
    /// Names to delete in Google Drive: older than `retentionDays`, but never the newest archive.
    static func prunableByAge(_ names: [String], now: Date, retentionDays: Int) -> [String] {
        let limit = now.addingTimeInterval(-Double(max(retentionDays, 1)) * day)
        return names.compactMap(parse).sorted { $0.date > $1.date }.dropFirst().filter { $0.date < limit }.map(\.name)
    }
}

public enum SQLiteBackupSchedule {
    /// True when the last nightly time has passed without a backup since; a Mac that slept through it catches up.
    public static func isDue(last: Date?, now: Date, hour: Int, calendar: Calendar = .current) -> Bool {
        guard let last else { return true }
        guard let nightly = calendar.nextDate(after: now, matching: DateComponents(hour: hour, minute: 0, second: 0),
                                              matchingPolicy: .nextTime, direction: .backward) else { return false }
        return last < nightly
    }
    /// True when the local backup or a configured cloud upload is overdue since the last nightly time.
    /// User-actionable cloud errors wait for the user instead of rotating local archives on every retry.
    public static func isDue(status: SQLiteBackupStatus, config: SQLiteBackupConfig, now: Date, calendar: Calendar = .current) -> Bool {
        if config.localEnabled, isDue(last: status.lastBackupAt, now: now, hour: config.nightlyHour, calendar: calendar) { return true }
        guard config.remoteEnabled, status.remoteStatus != .disabled, status.remoteStatus != .notConfigured,
              status.lastErrorCode?.requiresUserAction != true else { return false }
        return isDue(last: status.lastRemoteUploadAt, now: now, hour: config.nightlyHour, calendar: calendar)
    }
}

// MARK: - Manager

/// Backs up the databases of the data folder to `backups/` and, encrypted, to Google Drive or an S3-compatible bucket.
public actor SQLiteBackupManager {
    private static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "sqlite-backup")
    private static let stagingPrefix = ".staging-"
    /// The copying, hashing and compression block a thread for seconds.
    private static let queue = DispatchQueue(label: "switchboard.sqlite-backup", qos: .utility)

    public nonisolated let backupsDirectory: URL
    private let dataRoot: URL, keychain: SQLiteBackupKeychain, session: URLSession, appVersion: String, rcloneExecutables: [URL]
    private let onStatus: (@Sendable (SQLiteBackupStatus) -> Void)?
    private var current: Task<SQLiteBackupStatus, Error>?
    private var uploading = false

    /// `onStatus` gets the state while a backup runs. Tests replace `keychain`, `session` and `rcloneExecutables`.
    public init(dataRoot: URL, backupsDirectory: URL? = nil, keychain: SQLiteBackupKeychain = .live, session: URLSession? = nil,
                rcloneExecutables: [URL] = RcloneGoogleDriveTransport.homebrewPaths, appVersion: String, onStatus: (@Sendable (SQLiteBackupStatus) -> Void)? = nil) {
        self.dataRoot = dataRoot
        self.backupsDirectory = backupsDirectory ?? dataRoot.appendingPathComponent("backups", isDirectory: true)
        self.keychain = keychain; self.appVersion = appVersion; self.rcloneExecutables = rcloneExecutables; self.onStatus = onStatus
        self.session = session ?? {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 120
            configuration.timeoutIntervalForResource = 3600
            return URLSession(configuration: configuration)
        }()
    }

    /// Makes one backup; a call during a running one waits for the same result. A failed upload after a complete local
    /// backup is not thrown: the returned status has it.
    @discardableResult
    public func runBackup(config: SQLiteBackupConfig, now: Date = Date(), forceTier: SQLiteBackupTier? = nil,
                          preSnapshotFlush: (@Sendable () async -> Void)? = nil) async throws -> SQLiteBackupStatus {
        if let current { return try await current.value }
        let task = Task { try await perform(config: config, now: now, forceTier: forceTier, flush: preSnapshotFlush) }
        current = task
        return try await task.value
    }
    public func cancel() { current?.cancel() }

    private func perform(config raw: SQLiteBackupConfig, now: Date, forceTier: SQLiteBackupTier?, flush: (@Sendable () async -> Void)?) async throws -> SQLiteBackupStatus {
        var record = storedStatus(raw)
        record.lastError = nil; record.lastErrorCode = nil
        let failure: Error?
        do {
            onStatus?(await status(config: raw))
            try await back(up: raw.validated(), now: now, forceTier: forceTier, flush: flush, record: &record)
            failure = nil
        } catch { failure = error }
        if let failure { record.lastError = SQLiteBackupError.concise(failure); record.lastErrorCode = BackupRemoteErrorCode(failure) }
        if let text = record.lastError { Self.log.error("Backup failed: \(text, privacy: .public)") }
        store(record)
        uploading = false; current = nil
        let result = await status(config: raw)
        onStatus?(result)
        if let failure { throw failure }
        return result
    }

    private func back(up config: SQLiteBackupConfig, now: Date, forceTier: SQLiteBackupTier?, flush: (@Sendable () async -> Void)?,
                      record: inout SQLiteBackupStatus) async throws {
        guard config.localEnabled || config.remoteEnabled else { throw SQLiteBackupError.nothingEnabled }
        await flush?()
        let prefix = config.remotePrefix
        var client: (any BackupRemoteTransport)?, clientFailure: Error?
        if config.remoteEnabled {
            // The cloud must not hold back the local copy.
            do { client = try await makeClient(config) } catch { clientFailure = error }
            if client == nil, !config.localEnabled { throw clientFailure ?? SQLiteBackupError.credentialsMissing }
        }
        let existing = config.localEnabled ? localArchives() : try await client?.listObjects(prefix: prefix).map { String($0.key.dropFirst(prefix.count)) } ?? []
        let tier = forceTier ?? SQLiteBackupRetention.tier(now: now, existing: existing)
        let name = SQLiteBackupRetention.fileName(tier: tier, date: now)

        try prepareFolder()
        let staging = backupsDirectory.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        try Task.checkCancellation()
        var archive = staging.appendingPathComponent(name)
        try await Self.offload { [dataRoot, appVersion, archive] in
            try Self.makeArchive(archive, from: dataRoot, staging: staging, now: now, tier: tier, appVersion: appVersion)
        }
        try Task.checkCancellation()
        let bytes = (try FileManager.default.attributesOfItem(atPath: archive.path)[.size] as? NSNumber)?.int64Value
        func done() { record.lastBackupAt = now; record.lastBackupTier = tier; record.lastCompressedBytes = bytes }

        if config.localEnabled {
            let target = backupsDirectory.appendingPathComponent(name)
            guard rename(archive.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            archive = target
            done()
            for old in SQLiteBackupRetention.prunable(localArchives()) { try FileManager.default.removeItem(at: backupsDirectory.appendingPathComponent(old)) }
        }
        guard config.remoteEnabled else { return }
        do {
            if let clientFailure { throw clientFailure }
            guard let client else { return } // No credentials: the status says so.
            uploading = true
            onStatus?(await status(config: config))
            let key = try await encryptionKey(for: config)
            let sealed = try await Self.offload { [archive] in try SQLiteBackupCrypto.seal(Data(contentsOf: archive, options: .mappedIfSafe), key: key) }
            let object = prefix + name + SQLiteBackupRetention.encryptedSuffix
            try await client.putObject(sealed, key: object)
            // For S3 the listing below is the check.
            if config.remoteProvider == .googleDrive { try await client.verifyObject(object, matches: sealed) }
            record.lastRemoteUploadAt = now; record.remoteStatus = .ok
            if !config.localEnabled { done() }
            let keys = try await client.listObjects(prefix: prefix).map(\.key)
            // Old copies go only after the storage confirms the new one.
            guard keys.contains(object) else { throw SQLiteBackupError.response }
            let names = keys.map { String($0.dropFirst(prefix.count)) }
            let old = switch config.remoteProvider {
            case .s3: SQLiteBackupRetention.prunable(names)
            case .googleDrive: SQLiteBackupRetention.prunableByAge(names, now: now, retentionDays: config.remoteRetentionDays)
            }
            for name in old { try await client.trashObject(prefix + name) }
            record.remoteCount = names.compactMap(SQLiteBackupRetention.parse).count - old.count
        } catch {
            record.remoteStatus = .error
            guard config.localEnabled else { throw error }
            record.lastError = SQLiteBackupError.concise(error); record.lastErrorCode = BackupRemoteErrorCode(error)
        }
    }

    /// The stored key, or a new one when no data needs a lost one. `config` must be validated.
    private func encryptionKey(for config: SQLiteBackupConfig) async throws -> SymmetricKey {
        try await keychain.encryptionKeyCreatingIfMissing { [self] in
            if try config.keyExportConfirmedKeyID != nil || Self.hasColdSessions(in: dataRoot) { return true }
            // shortcut: S3 keeps its behaviour of making a new key beside old archives, until the user asks to change it.
            guard config.remoteProvider == .googleDrive, let client = try await makeClient(config) else { return false }
            let prefix = config.remotePrefix
            return try await client.listObjects(prefix: prefix).contains {
                $0.key.hasSuffix(SQLiteBackupRetention.encryptedSuffix) && SQLiteBackupRetention.parse(String($0.key.dropFirst(prefix.count))) != nil
            }
        }
    }
    /// The recovery key for the user of this Mac. It must never reach a log, an agent or the web client. The caller stores
    /// `keyID` as `keyExportConfirmedKeyID` once the user has the key.
    public func exportEncryptionKeyForConfirmation(config: SQLiteBackupConfig) async throws -> (base64: String, keyID: String) {
        let key = try await encryptionKey(for: config.validated())
        return (key.withUnsafeBytes { Data($0) }.base64EncodedString(), SQLiteBackupCrypto.keyID(for: key))
    }

    /// Writes, checks, reads and removes a small object in the selected storage, also while uploads are off. The status keeps the result.
    @discardableResult
    public func testConnection(config: SQLiteBackupConfig) async throws -> SQLiteBackupStatus {
        let failure: Error?
        do {
            var enabled = config; enabled.remoteEnabled = true
            let validated = try enabled.validated()
            guard let client = try await makeClient(validated) else { throw SQLiteBackupError.credentialsMissing }
            try await client.testConnection(prefix: validated.remotePrefix)
            failure = nil
        } catch { failure = error }
        // The user stopped the check: it says nothing about the storage.
        if let failure, Task.isCancelled || failure is CancellationError { throw failure }
        var record = storedStatus(config)
        record.lastError = failure.map(SQLiteBackupError.concise); record.lastErrorCode = failure.flatMap(BackupRemoteErrorCode.init)
        record.remoteStatus = failure == nil ? .ok : .error
        store(record)
        let result = await status(config: config)
        onStatus?(result)
        if let failure { throw failure }
        return result
    }

    private static func makeArchive(_ archive: URL, from root: URL, staging: URL, now: Date, tier: SQLiteBackupTier, appVersion: String) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var copies: [URL] = []
        for name in SQLiteBackupArchive.backupDatabaseNames {
            let source = root.appendingPathComponent(name)
            guard manager.fileExists(atPath: source.path) else { continue }
            let copy = staging.appendingPathComponent(name)
            try AppStore.backupSQLiteFile(from: source, to: copy)
            copies.append(copy)
        }
        guard !copies.isEmpty else { throw SQLiteBackupError.noDatabases }
        try SQLiteBackupArchive.create(at: archive, databases: copies, createdAt: now, tier: tier, appVersion: appVersion)
    }

    /// True when a chat has its session files only in the cloud, encrypted with a key that `keyID` names.
    static func hasColdSessions(in dataRoot: URL) throws -> Bool {
        let file = dataRoot.appendingPathComponent("metadata.sqlite")
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let failed = SQLiteBackupError.database(file.lastPathComponent)
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw failed }
        sqlite3_busy_timeout(db, 5000)
        func isTrue(_ sql: String) throws -> Bool {
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW else { throw failed }
            return sqlite3_column_int(statement, 0) != 0
        }
        func hasTable(_ name: String) throws -> Bool { try isTrue("SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = '\(name)')") }
        // Chats are rows of their own from version 3 and a list in the `app` row before it.
        if try hasTable("chats"), try isTrue("""
            SELECT EXISTS(SELECT 1 FROM chats WHERE json_extract(CAST(payload AS TEXT), '$.coldSessionRef.keyID') IS NOT NULL)
            """) { return true }
        return try hasTable("state") && isTrue("""
            SELECT EXISTS(SELECT 1 FROM state, json_each(CAST(state.value AS TEXT), '$.chats') AS chat
                          WHERE state.key = 'app' AND json_extract(chat.value, '$.coldSessionRef.keyID') IS NOT NULL)
            """)
    }

    /// Nil without stored S3 credentials.
    private func makeClient(_ config: SQLiteBackupConfig) async throws -> (any BackupRemoteTransport)? {
        if config.remoteProvider == .googleDrive {
            return try RcloneGoogleDriveTransport(config: config, dataRoot: dataRoot, executables: rcloneExecutables)
        }
        guard let credentials = try await keychain.credentials() else { return nil }
        return try S3BackupClient(config: config, credentials: credentials, session: session)
    }

    // MARK: restore

    /// Verifies a plain or encrypted archive and puts its databases into `folder`, which must not have them yet. Without
    /// `encryptionKey` an encrypted archive takes the key of the Keychain.
    @discardableResult
    public func restore(archiveURL: URL, to folder: URL, encryptionKey: SymmetricKey? = nil) async throws -> SQLiteBackupManifest {
        let data = try Data(contentsOf: archiveURL, options: .mappedIfSafe)
        return try await restore(data, plainFile: archiveURL, to: folder, encryptionKey: encryptionKey)
    }
    /// `key` is the full object key, prefix included.
    @discardableResult
    public func restoreRemote(key: String, config: SQLiteBackupConfig, to folder: URL, encryptionKey: SymmetricKey? = nil) async throws -> SQLiteBackupManifest {
        guard let client = try await makeClient(config.validated()) else { throw SQLiteBackupError.credentialsMissing }
        return try await restore(client.getObject(key), plainFile: nil, to: folder, encryptionKey: encryptionKey)
    }
    private func restore(_ data: Data, plainFile: URL?, to folder: URL, encryptionKey: SymmetricKey?) async throws -> SQLiteBackupManifest {
        var key: SymmetricKey?
        if data.starts(with: SQLiteBackupCrypto.magic) {
            key = encryptionKey
            if key == nil { key = try await keychain.encryptionKey() }
            guard key != nil else { throw SQLiteBackupError.keyMissing }
        }
        return try await Self.offload { [key] in
            let manager = FileManager.default
            for name in SQLiteBackupArchive.knownDatabaseNames.flatMap({ [$0, $0 + "-wal", $0 + "-shm", $0 + "-journal"] })
            where manager.fileExists(atPath: folder.appendingPathComponent(name).path) {
                throw SQLiteBackupError.destinationNotEmpty(name)
            }
            let staging = folder.appendingPathComponent(".restore-" + UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            defer { try? manager.removeItem(at: staging) }
            var archive = staging.appendingPathComponent("archive.tar.gz")
            if let key {
                try SQLiteBackupCrypto.open(data, key: key).write(to: archive)
            } else if let plainFile { archive = plainFile } else { try data.write(to: archive) }
            let manifest = try SQLiteBackupArchive.extract(archive, to: staging)
            var moved: [URL] = []
            do {
                for database in manifest.databases {
                    let target = folder.appendingPathComponent(database.name)
                    try manager.moveItem(at: staging.appendingPathComponent(database.name), to: target)
                    moved.append(target)
                }
            } catch {
                for file in moved { try? manager.removeItem(at: file) }
                throw error
            }
            return manifest
        }
    }

    // MARK: status

    private var statusFile: URL { backupsDirectory.appendingPathComponent("status.json") }

    public func status(config: SQLiteBackupConfig) async -> SQLiteBackupStatus {
        let hasCredentials = await keychain.isConfigured(.accessKeyID, .secretAccessKey), hasKey = await keychain.isConfigured(.encryptionKey)
        let hasDrive = RcloneGoogleDriveTransport.isConfigured(remoteName: config.normalized().rcloneRemoteName, dataRoot: dataRoot)
        let hasRclone = RcloneGoogleDriveTransport.isInstalled(executables: rcloneExecutables), hasRemote = config.remoteProvider == .s3 ? hasCredentials : hasDrive
        var isExported: Bool? = false
        if hasKey, let confirmed = config.keyExportConfirmedKeyID {
            isExported = (try? await keychain.encryptionKey()).map { SQLiteBackupCrypto.keyID(for: $0) == confirmed }
        }
        var status = storedStatus(config)
        status.running = current != nil
        status.credentialsConfigured = hasCredentials; status.encryptionKeyConfigured = hasKey
        status.rcloneInstalled = hasRclone; status.googleDriveConfigured = hasDrive; status.keyExportConfirmed = isExported
        status.localCount = localArchives().count
        if !config.remoteEnabled { status.remoteStatus = .disabled }
        else if !hasRemote { status.remoteStatus = .notConfigured }
        else if uploading { status.remoteStatus = .uploading }
        // The disk tells whether rclone is there, not the last run.
        if status.running || (hasRclone && status.lastErrorCode == .rcloneNotInstalled) { status.lastError = nil; status.lastErrorCode = nil }
        if !status.running, !hasRclone, config.remoteEnabled, config.remoteProvider == .googleDrive {
            status.lastError = BackupRemoteErrorCode.rcloneNotInstalled.text; status.lastErrorCode = .rcloneNotInstalled
        }
        return status
    }

    /// The last results with the settings of `config`; results of another bucket do not count.
    private func storedStatus(_ config: SQLiteBackupConfig) -> SQLiteBackupStatus {
        var status = SQLiteBackupStatus(config: config)
        status.remoteStatus = .ok
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: statusFile), let stored = try? decoder.decode(SQLiteBackupStatus.self, from: data) else { return status }
        status.lastBackupAt = stored.lastBackupAt; status.lastBackupTier = stored.lastBackupTier
        status.lastCompressedBytes = stored.lastCompressedBytes
        // A code tells about the storage that the run used.
        if stored.lastErrorCode == nil || stored.hasSameRemote(as: status) { status.lastError = stored.lastError; status.lastErrorCode = stored.lastErrorCode }
        if stored.hasSameRemote(as: status) {
            status.lastRemoteUploadAt = stored.lastRemoteUploadAt; status.remoteCount = stored.remoteCount
            if stored.remoteStatus == .error { status.remoteStatus = .error }
        }
        return status
    }
    private func store(_ status: SQLiteBackupStatus) {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try prepareFolder()
            try encoder.encode(status).write(to: statusFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: statusFile.path)
        } catch { Self.log.error("Backup status not saved: \(SQLiteBackupError.concise(error), privacy: .public)") }
    }

    private func localArchives() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: backupsDirectory.path)) ?? []).filter { SQLiteBackupRetention.parse($0) != nil }
    }
    /// Creates the private folder and removes what a crash left. A younger staging folder may belong to another process.
    private func prepareFolder() throws {
        let manager = FileManager.default
        try manager.createDirectory(at: backupsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: backupsDirectory.path)
        for name in try manager.contentsOfDirectory(atPath: backupsDirectory.path) where name.hasPrefix(Self.stagingPrefix) {
            let folder = backupsDirectory.appendingPathComponent(name)
            if let modified = try? manager.attributesOfItem(atPath: folder.path)[.modificationDate] as? Date, modified.timeIntervalSinceNow < -6 * 3600 {
                try? manager.removeItem(at: folder)
            }
        }
    }

    private static func offload<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }
}
