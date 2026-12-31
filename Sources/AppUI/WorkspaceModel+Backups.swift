import AppCore
import CryptoKit
import Darwin
import Foundation

/// Nightly database backups and their remote controls. The engine is `SQLiteBackupManager`.
extension WorkspaceModel {
    private static let backupCheckInterval: Duration = .seconds(300)
    /// A failed backup is not tried again at every check.
    private static let backupRetryDelay: TimeInterval = 3600

    var currentBackupConfig: SQLiteBackupConfig { state.sqliteBackup ?? .default }

    var backupDataRoot: URL { jobStore.file.deletingLastPathComponent() }

    func makeSQLiteBackupManager() -> SQLiteBackupManager {
        SQLiteBackupManager(dataRoot: backupDataRoot, appVersion: AppVersion.current.label) { [weak self] status in
            Task { @MainActor in self?.showBackupStatus(status) }
        }
    }
    private func showBackupStatus(_ status: SQLiteBackupStatus) {
        // Every write of a published property publishes a remote snapshot.
        if sqliteBackupStatus != status { sqliteBackupStatus = status }
    }

    /// Called by `boot()` of the app only: tests and helper commands never back up the user's data.
    func startSQLiteBackups() {
        guard sqliteBackupLoop == nil else { return }
        sqliteBackupLoop = Task { [weak self] in
            await self?.refreshBackupStatusNow()
            var lastAttempt: Date?
            while !Task.isCancelled {
                do { try await Task.sleep(for: Self.backupCheckInterval) } catch { return }
                guard let self else { return }
                await refreshBackupStatusNow()
                let now = Date(), config = currentBackupConfig
                guard config.localEnabled || config.remoteEnabled, let status = sqliteBackupStatus, !status.running,
                      lastAttempt.map({ now.timeIntervalSince($0) >= Self.backupRetryDelay }) ?? true,
                      SQLiteBackupSchedule.isDue(last: status.lastBackupAt, now: now, hour: config.nightlyHour) else { continue }
                lastAttempt = now
                await vacuumStoreIfIdle()
                // Stopped during the compaction: `stopSQLiteBackups` had no backup to cancel yet.
                guard !Task.isCancelled else { return }
                await backUpDatabases()
                guard !Task.isCancelled else { return }
                await runColdOffloadBatch(manual: false)
            }
        }
    }
    func stopSQLiteBackups() async {
        guard let loop = sqliteBackupLoop else { return }
        loop.cancel(); sqliteBackupLoop = nil
        await sqliteBackupManager.cancel()
    }

    func refreshBackupStatusNow() async { showBackupStatus(await sqliteBackupManager.status(config: currentBackupConfig)) }

    private func backUpDatabases() async {
        do {
            let status = try await sqliteBackupManager.runBackup(config: currentBackupConfig, preSnapshotFlush: { [weak self] in await self?.flushForBackup() })
            showBackupStatus(status)
            AppLog.lifecycle.notice("Database backup finished: \(status.lastBackupTier?.rawValue ?? "-", privacy: .public), cloud \(status.remoteStatus.rawValue, privacy: .public)")
            // `.ok` after a run: the storage lists the new archive.
            if status.remoteStatus == .ok { await store.cleanupPreV3BackupIfEligible(verifiedRemoteBackup: true) }
        } catch { await refreshBackupStatusNow() }
    }
    /// Items that wait in memory go into the backup too.
    private func flushForBackup() async {
        await flushPersist()
        await store.flushTranscripts()
        await store.flushUsage()
        await capabilityLedger.flush()
        await autonomyIntake.flush()
    }

    // MARK: Settings on this Mac

    /// A cloud backup problem that waits for the user.
    var backupAttentionCode: BackupRemoteErrorCode? {
        guard let status = sqliteBackupStatus, status.remoteEnabled, let code = status.lastErrorCode,
              [.authRequired, .quotaExceeded, .rcloneNotInstalled].contains(code) else { return nil }
        return code
    }
    func updateBackupConfig(_ change: (inout SQLiteBackupConfig) -> Void) async throws {
        var config = currentBackupConfig
        change(&config)
        state.sqliteBackup = try config.validated()
        try await store.save(state)
        await refreshBackupStatusNow()
    }
    /// The status has the result, also of a failure.
    func runBackupNow() async {
        guard !shuttingDown, currentBackupConfig.localEnabled || currentBackupConfig.remoteEnabled else { return }
        await backUpDatabases()
    }
    func testBackupConnection() async throws {
        showBackupStatus(try await sqliteBackupManager.testConnection(config: currentBackupConfig))
        if currentBackupConfig.remoteProvider == .googleDrive { resumeAllColdRestores() }
    }
    /// Waits for the sign-in in the browser, then checks the storage, which also clears an old `auth_required`.
    func connectGoogleDrive(clientID: String, clientSecret: String) async throws {
        do {
            try await RcloneGoogleDriveTransport.connectInteractive(remoteName: currentBackupConfig.validated().rcloneRemoteName, dataRoot: backupDataRoot,
                                                                    clientID: clientID, clientSecret: clientSecret)
        } catch {
            await refreshBackupStatusNow()
            throw error
        }
        try await testBackupConnection()
    }
    /// For the user of this Mac only: never give the result to a log, an agent or the web client.
    func exportBackupRecoveryKey() async throws -> (base64: String, keyID: String) {
        let key = try await sqliteBackupManager.exportEncryptionKeyForConfirmation(config: currentBackupConfig)
        await refreshBackupStatusNow()
        return key
    }
    /// Call it only after the user has saved or copied the key.
    func confirmBackupKeyExported(keyID: String) async throws { try await updateBackupConfig { $0.keyExportConfirmedKeyID = keyID } }

    // MARK: Remote client

    func remoteBackupStatus() -> RemoteBackupStatus? {
        guard let sqliteBackupStatus else { return nil }
        var status = RemoteBackupStatus(sqliteBackupStatus, canControl: true, timestamp: Self.remoteTimestampFormatter.string(from:))
        status.coldOffload = coldOffloadStatus
        return status
    }
    /// Starts the backup and returns; the snapshot shows its progress and result.
    func runRemoteBackupNow() throws {
        guard !shuttingDown, currentBackupConfig.localEnabled || currentBackupConfig.remoteEnabled else { throw RemoteFailure.invalidCommand }
        AppLog.remote.notice("Remote client starts a database backup")
        Task { await runBackupNow() }
    }
    /// Starts the run and returns, like the backup.
    func runRemoteColdOffloadNow() throws {
        guard !shuttingDown, coldOffloadBatch == nil, canOffloadColdSessions else { throw RemoteFailure.invalidCommand }
        AppLog.remote.notice("Remote client starts an offload of old sessions")
        Task { await runColdOffloadBatch(manual: true) }
    }
    func configureRemoteBackup(_ config: RemoteBackupConfig) async throws {
        let merged = try config.validated(merging: state.sqliteBackup)
        guard !merged.coldOffloadEnabled || currentBackupConfig.coldOffloadEnabled || canOffloadColdSessions(with: merged) else { throw RemoteFailure.invalidCommand }
        try await updateBackupConfig { $0 = merged }
    }
}

/// `Switchboard --backup-…`: helper commands for the Terminal that work without the app window.
enum BackupCommand {
    private static let prefix = "--backup-"
    private static let usage = """
    usage: --backup-now [--data-root PATH]
           --backup-set-credentials
           --backup-clear-credentials
           --backup-restore ARCHIVE --to FOLDER [--key-base64 KEY]
           --backup-export-key
    """
    private struct Usage: Error {}

    /// False when the arguments ask for something else; otherwise the process ends here.
    @MainActor static func run(arguments: [String]) async -> Bool {
        guard let command = arguments.dropFirst().first, command.hasPrefix(prefix) else { return false }
        do { exit(try await perform(command, Array(arguments.dropFirst(2)))) } catch is Usage {
            write(usage, to: .standardError)
            exit(2)
        } catch {
            write(error.localizedDescription, to: .standardError)
            exit(1)
        }
    }

    private static func perform(_ command: String, _ arguments: [String]) async throws -> Int32 {
        let keychain = SQLiteBackupKeychain.live
        switch command {
        case "--backup-now":
            let options = try options(arguments, allowed: ["--data-root"])
            let root = options["--data-root"].map(folder) ?? Locations.root
            let status = try await manager(root).runBackup(config: .stored(in: root))
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            write(String(decoding: try encoder.encode(status), as: UTF8.self), to: .standardOutput)
            return status.lastError == nil ? 0 : 1
        case "--backup-set-credentials":
            guard arguments.isEmpty else { throw Usage() }
            let id = input("Access Key ID: "), secret = input("Secret Access Key: ", hidden: true)
            try await keychain.setCredentials(accessKeyID: id, secretAccessKey: secret)
            write(L10n.text("Ключи доступа сохранены в Связке ключей.", "The access keys are saved in the Keychain."), to: .standardOutput)
        case "--backup-clear-credentials":
            guard arguments.isEmpty else { throw Usage() }
            try await keychain.clearCredentials()
            write(L10n.text("Ключи доступа удалены из Связки ключей.", "The access keys are removed from the Keychain."), to: .standardOutput)
        case "--backup-restore":
            guard let archive = arguments.first, !archive.hasPrefix("--") else { throw Usage() }
            let options = try options(Array(arguments.dropFirst()), allowed: ["--to", "--key-base64"])
            guard let target = options["--to"] else { throw Usage() }
            let key = try options["--key-base64"].map { text in
                guard let data = Data(base64Encoded: text) else { throw SQLiteBackupError.keyInvalid }
                return try SQLiteBackupCrypto.key(data)
            }
            let manifest = try await manager(Locations.root).restore(archiveURL: URL(fileURLWithPath: archive), to: folder(target), encryptionKey: key)
            write(L10n.text("Восстановлено: ", "Restored: ") + manifest.databases.map(\.name).joined(separator: ", "), to: .standardOutput)
        case "--backup-export-key":
            guard arguments.isEmpty else { throw Usage() }
            // The key is for the user only, and a command of an agent has no terminal.
            guard isatty(STDIN_FILENO) == 1 else {
                throw ClientFailure(L10n.text("Экспорт ключа работает только в окне Терминала.", "The key export works only in a Terminal window."))
            }
            guard let key = try await keychain.encryptionKey() else { throw SQLiteBackupError.keyMissing }
            write(key.withUnsafeBytes { Data($0) }.base64EncodedString(), to: .standardOutput)
        default: throw Usage()
        }
        return 0
    }

    private static func manager(_ root: URL) -> SQLiteBackupManager { SQLiteBackupManager(dataRoot: root, appVersion: AppVersion.current.label) }
    private static func folder(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
    private static func options(_ arguments: [String], allowed: Set<String>) throws -> [String: String] {
        guard arguments.count.isMultiple(of: 2) else { throw Usage() }
        var result: [String: String] = [:]
        for index in stride(from: 0, to: arguments.count, by: 2) {
            guard allowed.contains(arguments[index]), result.updateValue(arguments[index + 1], forKey: arguments[index]) == nil else { throw Usage() }
        }
        return result
    }
    /// One line of the Terminal, or of standard input when it is a pipe.
    private static func input(_ prompt: String, hidden: Bool = false) -> String {
        guard isatty(STDIN_FILENO) == 1 else { return readLine() ?? "" }
        if hidden { return getpass(prompt).map { String(cString: $0) } ?? "" }
        FileHandle.standardError.write(Data(prompt.utf8))
        return readLine() ?? ""
    }
    private static func write(_ text: String, to handle: FileHandle) { handle.write(Data((text + "\n").utf8)) }
}
