import CryptoKit
import Foundation
import os

public struct ColdSessionFailure: Error, Equatable, Sendable, LocalizedError {
    public let code: ColdSessionErrorCode
    public init(_ code: ColdSessionErrorCode) { self.code = code }
    init(_ error: any Error) { code = ColdSessionErrorCode(error) }
    public var errorDescription: String? { code.text }
}

extension ColdSessionErrorCode {
    init(_ error: any Error) {
        self = switch error {
        case let error as ColdSessionFailure: error.code
        case is CancellationError: .cancelled
        case SQLiteBackupError.tooLarge: .tooLarge
        case SQLiteBackupError.archive, SQLiteBackupError.decryption: .archiveDamaged
        case SQLiteBackupError.keyMissing, SQLiteBackupError.keyInvalid: .keyMissing
        case let error as AgentOperationFailure:
            switch error.rejection {
            case .invalidInput: .sessionBusy
            case .unsupported: .unsupportedAgent
            default: .failed
            }
        default: BackupRemoteErrorCode(error).flatMap { Self(rawValue: $0.rawValue) } ?? .failed
        }
    }
    public var text: String {
        switch self {
        case .tooLarge: L10n.text("Сессия больше 512 МБ и остаётся на Mac.", "The session is larger than 512 MB and stays on the Mac.")
        case .keyExportRequired: L10n.text("Сначала экспортируй ключ восстановления в настройках бэкапов.", "Export the recovery key in the backup settings first.")
        case .unsupportedProvider: L10n.text("Старые сессии выгружаются только в Google Drive.", "Old sessions are offloaded only to Google Drive.")
        case .unsupportedAgent: L10n.text("Этот агент не поддерживает выгрузку сессий.", "This agent does not support session offloading.")
        case .sessionBusy: L10n.text("Сессия чата сейчас используется.", "The chat's session is in use.")
        case .sessionMissing: L10n.text("На Mac нет файлов этой сессии.", "The files of this session are not on the Mac.")
        case .remoteMissing: L10n.text("Архив сессии не найден в Google Drive.", "The session archive was not found in Google Drive.")
        case .archiveDamaged: L10n.text("Архив сессии повреждён.", "The session archive is damaged.")
        case .keyMissing: L10n.text("В Связке ключей нет ключа этого архива.", "The Keychain does not have the key of this archive.")
        case .cancelled: L10n.text("Операция отменена.", "The operation was cancelled.")
        case .failed: L10n.text("Не удалось обработать файлы сессии.", "Could not process the session files.")
        case .authRequired, .network, .quotaExceeded, .rcloneNotInstalled, .checksumMismatch, .keychainUnavailable:
            BackupRemoteErrorCode(rawValue: rawValue)?.text ?? rawValue
        }
    }
}

/// Moves the raw CLI files of old chats to Google Drive and back. The app's own history stays on the Mac.
///
/// Local files are removed only after the upload is verified, its place is saved with `Commit` and the user has the recovery
/// key. The archive in Drive stays after a restore, and a deleted chat's archive goes to the trash, so a rollback of the
/// database finds it again by its name.
public actor ColdSessionOffloadManager {
    /// Saves the new record of a chat. It must be durable when it returns.
    public typealias Commit = @Sendable (_ chatID: String, _ ref: ColdSessionRef) async throws -> Void

    private static let day: TimeInterval = 24 * 3600
    private static let retryDelays = [1 * day, 3 * day, 7 * day]
    private static let absenceLifetime: TimeInterval = 600
    private static let stagingPrefix = "staging-"
    private static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "sqlite-backup")
    /// The hashing, compression and encryption block a thread for seconds.
    private static let queue = DispatchQueue(label: "switchboard.cold-sessions", qos: .utility)

    private let dataRoot: URL, keychain: SQLiteBackupKeychain, rcloneExecutables: [URL]
    private let noProgressTimeout: TimeInterval, lookupTimeout: TimeInterval
    private var offloads: [String: Task<ColdSessionRef, Error>] = [:]
    private var restores: [String: Task<Bool, Error>] = [:]
    /// Finished offloads and restores; a changed number means that an earlier list of chats is stale.
    private var finished = 0
    /// Archives that Drive did not have -> when to ask again.
    private var absent: [String: Date] = [:]

    /// `dataRoot` is on the volume of the engine homes. Tests replace the rest.
    public init(dataRoot: URL, keychain: SQLiteBackupKeychain = .live, rcloneExecutables: [URL] = RcloneGoogleDriveTransport.homebrewPaths,
                noProgressTimeout: TimeInterval = 30, lookupTimeout: TimeInterval = 10) {
        self.dataRoot = dataRoot; self.keychain = keychain; self.rcloneExecutables = rcloneExecutables
        self.noProgressTimeout = noProgressTimeout; self.lookupTimeout = lookupTimeout
    }

    // MARK: selection

    /// The same name for the same chat and session, so an archive is found without its record.
    public static func remoteName(chatID: String, session: AgentSessionReference) -> String {
        func safe(_ text: String) -> String { String(text.map { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) ? $0 : "-" }) }
        return "sessions/" + safe(chatID) + "__" + safe(session.nativeID) + ".tar.gz.enc"
    }
    /// The record of the chat's current session.
    private static func record(of chat: Chat) -> ColdSessionRef? {
        guard let session = chat.nativeSession, let ref = chat.coldSessionRef, ref.remoteName == remoteName(chatID: chat.id, session: session) else { return nil }
        return ref
    }

    /// Chats to offload, the oldest first. `inUse` holds the chats that the app itself works with: a running or sending turn, a
    /// change, an archive summary in progress, a step of an active handoff plan.
    public static func candidates(in chats: [Chat], queued: [QueuedMessage], runs: [JobRun], inUse: Set<String>,
                                  inactivityDays: Int = SQLiteBackupConfig.defaultColdOffloadInactivityDays, now: Date = Date()) -> [Chat] {
        let held = inUse.union(queued.map(\.threadID)).union(runs.filter { $0.status.blocksDuplicate }.compactMap(\.threadID))
        let limit = now.addingTimeInterval(-Double(inactivityDays) * day)
        return chats.filter { !held.contains($0.id) && isInactive($0, since: limit, now: now) }.sorted { $0.updated < $1.updated }
    }
    private static func isInactive(_ chat: Chat, since limit: Date, now: Date) -> Bool {
        guard chat.nativeSession != nil, max(chat.updated, chat.restoredAt ?? .distantPast) < limit,
              !chat.isPinned, !chat.isProtectedFromAutoArchive, !chat.isCoordinator, !chat.isOverviewHandler, !chat.isScheduledRecord,
              chat.scheduledJobID == nil, !chat.isWakeupAudit, !chat.hasNoEngineSession, !chat.isBatchIntegrator, chat.turnInFlightID == nil,
              chat.allCodingWorkers.allSatisfy(\.status.isTerminal), chat.crossReview.map({ [.completed, .failed].contains($0.status) }) ?? true else { return false }
        guard let ref = record(of: chat) else { return true }
        return ref.state == .hot && ref.skippedReason == nil && ref.nextRetryAt.map { $0 <= now } ?? true
    }

    // MARK: offload

    /// Archives the session, uploads it and removes the local files. A failure after the start is saved with its retry time.
    @discardableResult
    public func offload(_ chat: Chat, client: AgentClient, config: SQLiteBackupConfig, now: Date = Date(), commit: @escaping Commit) async throws -> ColdSessionRef {
        guard offloads[chat.id] == nil, restores[chat.id] == nil else { throw ColdSessionFailure(.sessionBusy) }
        let task = Task { try await performOffload(chat, client: client, config: config, now: now, commit: commit) }
        offloads[chat.id] = task
        defer { offloads[chat.id] = nil; finished += 1 }
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }
    /// Stops an offload and waits for its end. Returns the record when the local files were already gone.
    @discardableResult
    public func cancelOffload(_ chatID: String) async -> ColdSessionRef? {
        guard let task = offloads[chatID] else { return nil }
        task.cancel()
        return try? await task.value
    }

    private func performOffload(_ chat: Chat, client: AgentClient, config raw: SQLiteBackupConfig, now: Date, commit: @escaping Commit) async throws -> ColdSessionRef {
        // Until the first commit a failure is about the settings or the agent, not about this chat, so it is not saved.
        let session: AgentSessionReference, key: SymmetricKey, drive: RcloneGoogleDriveTransport, plan: AgentSessionOffloadPlan
        do {
            guard raw.remoteProvider == .googleDrive else { throw ColdSessionFailure(.unsupportedProvider) }
            let config = try raw.validated()
            key = try await exportedKey(config)
            guard let native = chat.nativeSession, let found = try await client.sessionOffloadPlan(native) else { throw ColdSessionFailure(.unsupportedAgent) }
            guard found.hasSentHistory, found.isResumable else { throw ColdSessionFailure(.sessionMissing) }
            session = native; plan = found
            drive = try transport(config)
        } catch { throw ColdSessionFailure(error) }

        let name = Self.remoteName(chatID: chat.id, session: session), failures = Self.record(of: chat)?.failureCount ?? 0
        var ref = ColdSessionRef(state: .offloading, remoteName: name)
        ref.failureCount = failures
        // True while the transcript may be gone: the saved record with its object ID then stays for `reconcile`.
        var isUndecided = false
        do {
            try await save(ref, of: chat, commit)
            try await withStaging { folder in
                let archive = folder.appendingPathComponent("session.enc"), files = plan.files.map { (path: $0.archivePath, url: $0.url) }
                let summary = try await Self.work { checkpoint in
                    try SessionArchive.create(at: archive, files: files, chatID: chat.id, nativeSessionID: session.nativeID, key: key, checkpoint: checkpoint)
                }
                // rclone replaces one object with the name. The local files are complete, so any of several may stay.
                for _ in try await drive.listObjects(prefix: name).dropFirst() { try await drive.trashObject(name) }
                try await drive.putFile(archive, key: name)
                ref.state = .verifyingUpload; ref.keyID = SQLiteBackupCrypto.keyID(for: key); ref.sha256 = summary.sha256
                ref.compressedBytes = summary.compressedBytes; ref.originalBytes = summary.originalBytes
                try await save(ref, of: chat, commit)
                guard let id = try await drive.verifyFile(name, matches: archive).id else { throw ColdSessionFailure(.checksumMismatch) }
                ref.remoteObjectID = id
                try await save(ref, of: chat, commit)
            }
            guard try await SQLiteBackupCrypto.keyID(for: exportedKey(raw)) == ref.keyID else { throw ColdSessionFailure(.keyExportRequired) }
            try Task.checkCancellation()
            isUndecided = true
            do { try await client.removeOffloadedSessionFiles(session, paths: plan.files) } catch {
                // A refusal removed nothing. After any other failure the transcript tells.
                if ColdSessionErrorCode(error) == .sessionBusy { isUndecided = false; throw error }
                guard let left = try? await client.sessionOffloadPlan(session) else { throw error }
                isUndecided = !left.isResumable
                if left.isResumable { throw error }
            }
            ref.state = .cold; ref.offloadedAt = now; ref.failureCount = 0
            try await save(ref, of: chat, commit)
            return ref
        } catch {
            let failure = ColdSessionFailure(error)
            Self.log.error("Offload failed: \(failure.code.rawValue, privacy: .public)")
            guard !isUndecided else { throw failure }
            if failure.code == .checksumMismatch { try? await drive.trashObject(name) }
            var hot = ColdSessionRef(state: .hot, remoteName: name)
            hot.failureCount = failures
            switch failure.code {
            case .cancelled, .sessionBusy, .keyExportRequired, .keyMissing, .keychainUnavailable: break
            case .tooLarge: hot.skippedReason = .tooLarge
            default:
                hot.failureCount += 1
                hot.nextRetryAt = now.addingTimeInterval(Self.retryDelays[min(hot.failureCount, Self.retryDelays.count) - 1])
                if hot.failureCount >= Self.retryDelays.count { hot.skippedReason = failure.code }
            }
            try? await save(hot, of: chat, commit) // The files are here; `reconcile` repeats it.
            throw failure
        }
    }

    /// The key in the Keychain, if it is the one that the user has exported.
    private func exportedKey(_ config: SQLiteBackupConfig) async throws -> SymmetricKey {
        guard let key = try await keychain.encryptionKey(), config.keyExportConfirmedKeyID == SQLiteBackupCrypto.keyID(for: key) else {
            throw ColdSessionFailure(.keyExportRequired)
        }
        return key
    }

    // MARK: restore

    /// Call before every resume. Stops a running offload and brings the files back if they are not on the Mac; true when it
    /// did. A session without a record is looked up in Drive only if it has history, and a failed lookup is left to the resume.
    @discardableResult
    public func ensureHotSession(_ chat: Chat, client: AgentClient, config: SQLiteBackupConfig, now: Date = Date(), commit: @escaping Commit) async throws -> Bool {
        if let running = restores[chat.id] { return try await running.value }
        let task = Task {
            var chat = chat
            if let cold = await cancelOffload(chat.id) { chat.coldSessionRef = cold }
            return try await performRestore(chat, client: client, config: config, now: now, commit: commit)
        }
        restores[chat.id] = task
        defer { restores[chat.id] = nil; finished += 1 }
        return try await task.value
    }

    private func performRestore(_ chat: Chat, client: AgentClient, config raw: SQLiteBackupConfig, now: Date, commit: @escaping Commit) async throws -> Bool {
        guard let session = chat.nativeSession else { return false }
        let name = Self.remoteName(chatID: chat.id, session: session), known = Self.record(of: chat)
        let isAway = known.map { [.cold, .restoring].contains($0.state) || $0.state == .verifyingUpload && $0.remoteObjectID != nil } ?? false
        do {
            guard let plan = try await client.sessionOffloadPlan(session) else { return false }
            if plan.isResumable {
                if var ref = known, ref.state != .hot {
                    ref.state = .hot
                    try? await save(ref, of: chat, commit) // `reconcile` repeats it.
                }
                return false
            }
            guard isAway || plan.hasSentHistory else { return false }
        } catch {
            let failure = ColdSessionFailure(error)
            // A session in use has its files.
            if isAway, failure.code != .sessionBusy { throw failure }
            return false
        }

        let drive: RcloneGoogleDriveTransport, archives: [BackupRemoteObject], key: SymmetricKey
        if isAway {
            do {
                // The provider of the settings does not matter: the archive is in Drive.
                drive = try transport(raw.validated())
                archives = try await Self.archives(named: name, in: drive)
            } catch { throw ColdSessionFailure(error) }
            guard !archives.isEmpty else { throw ColdSessionFailure(.remoteMissing) }
        } else {
            if let retry = absent[name], now < retry { return false }
            guard let config = try? raw.validated(), RcloneGoogleDriveTransport.isConfigured(remoteName: config.rcloneRemoteName, dataRoot: dataRoot),
                  let lookup = try? transport(config, metadataTimeout: lookupTimeout),
                  let found = try? await Self.archives(named: name, in: lookup) else { return false }
            guard !found.isEmpty else {
                absent[name] = now.addingTimeInterval(Self.absenceLifetime)
                return false
            }
            drive = lookup; archives = found
        }

        var ref = known ?? ColdSessionRef(state: .cold, remoteName: name)
        do {
            guard let stored = try await keychain.encryptionKey() else { throw ColdSessionFailure(.keyMissing) }
            key = stored
            ref.state = .restoring; ref.keyID = ref.keyID ?? SQLiteBackupCrypto.keyID(for: key)
            try await save(ref, of: chat, commit)
        } catch { throw ColdSessionFailure(error) }
        do {
            ref.remoteObjectID = try await download(archives, of: chat.id, session: session, from: drive, key: key, client: client).id
        } catch {
            let failure = ColdSessionFailure(error)
            Self.log.error("Restore failed: \(failure.code.rawValue, privacy: .public)")
            ref.state = .cold
            try? await save(ref, of: chat, commit) // `reconcile` repeats it.
            throw failure
        }
        ref.state = .hot
        try? await save(ref, of: chat, commit) // The files are back; `reconcile` repeats it.
        return true
    }

    /// The archives with the name, the newest first and those in the trash last.
    private static func archives(named name: String, in drive: RcloneGoogleDriveTransport) async throws -> [BackupRemoteObject] {
        func newestFirst(_ objects: [BackupRemoteObject]) -> [BackupRemoteObject] {
            objects.filter { $0.key == name }.sorted { ($0.modTime ?? .distantPast) > ($1.modTime ?? .distantPast) }
        }
        async let trash = drive.listTrashedObjects(prefix: name)
        let live = try await newestFirst(drive.listObjects(prefix: name))
        do { return try await live + newestFirst(trash) } catch {
            guard !live.isEmpty else { throw error }
            return live
        }
    }

    /// Restores the first sound archive and returns it. Its hash may differ from `ColdSessionRef.sha256` after a rollback of the
    /// database; the encryption and the manifest prove that it belongs to this chat.
    private func download(_ archives: [BackupRemoteObject], of chatID: String, session: AgentSessionReference, from drive: RcloneGoogleDriveTransport,
                          key: SymmetricKey, client: AgentClient) async throws -> BackupRemoteObject {
        var damage: any Error = ColdSessionFailure(.remoteMissing)
        for object in archives {
            do {
                try await withStaging { folder in
                    let archive = folder.appendingPathComponent("session.enc"), unpacked = folder.appendingPathComponent("files", isDirectory: true)
                    try await drive.getFile(object, to: archive)
                    try await Self.work { checkpoint in
                        try FileManager.default.createDirectory(at: unpacked, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
                        let manifest = try SessionArchive.extract(archive, to: unpacked, key: key, checkpoint: checkpoint)
                        guard manifest.chatID == chatID, manifest.nativeSessionID == session.nativeID else { throw ColdSessionFailure(.archiveDamaged) }
                    }
                    try await client.restoreOffloadedSession(session, from: unpacked)
                }
                return object
            } catch {
                guard [.archiveDamaged, .checksumMismatch, .keyMissing].contains(ColdSessionErrorCode(error)) else { throw error }
                damage = error
            }
        }
        throw damage
    }

    // MARK: reconciliation

    /// The first pass settles what the previous run of the app left; the later ones find operations that ended without a result.
    /// Runs until its task is cancelled. Without a `client` the state of the local files is unknown.
    public func keepReconciled(every interval: Duration = .seconds(300), chats: @Sendable () async -> [Chat], client: @Sendable () async -> AgentClient?,
                               config: @Sendable () async -> SQLiteBackupConfig, commit: @escaping Commit) async {
        while !Task.isCancelled {
            await reconcile(chats: chats, client: client(), commit: commit)
            await retryPendingTrash(config: config(), keeping: chats())
            try? await Task.sleep(for: interval)
        }
    }

    func reconcile(chats: @Sendable () async -> [Chat], client: AgentClient?, commit: @escaping Commit) async {
        if offloads.isEmpty, restores.isEmpty { removeStaging() }
        let seen = finished
        for chat in await chats() {
            guard let session = chat.nativeSession, var ref = Self.record(of: chat), ref.state != .hot else { continue }
            var isResumable: Bool?
            do { isResumable = try await client?.sessionOffloadPlan(session)?.isResumable } catch {
                if ColdSessionErrorCode(error) == .sessionBusy { isResumable = true }
            }
            guard finished == seen else { return }
            let state = Self.settled(ref, isResumable: isResumable)
            guard state != ref.state, offloads[chat.id] == nil, restores[chat.id] == nil else { continue }
            ref.state = state
            do { try await save(ref, of: chat, commit) } catch { Self.log.error("Reconciled state not saved") }
        }
    }
    /// The state of a session that no operation works on. The local files decide; nil means that they are unknown.
    static func settled(_ ref: ColdSessionRef, isResumable: Bool?) -> ColdSessionState {
        if isResumable == true { return .hot }
        return switch ref.state {
        case .hot, .offloading: .hot
        case .restoring, .cold: .cold
        // The files are removed only after the object ID is saved.
        case .verifyingUpload: ref.remoteObjectID == nil ? .hot : isResumable == false ? .cold : .verifyingUpload
        }
    }

    // MARK: deleted chats

    private var folder: URL { dataRoot.appendingPathComponent("cold-sessions", isDirectory: true) }
    private var pendingTrashFile: URL { folder.appendingPathComponent("pending-trash.json") }
    var pendingTrash: [String] { (try? JSONDecoder().decode([String].self, from: Data(contentsOf: pendingTrashFile))) ?? [] }
    private func setPendingTrash(_ names: [String]) {
        do {
            try prepareFolder()
            try JSONEncoder().encode(names).write(to: pendingTrashFile, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pendingTrashFile.path)
        } catch { Self.log.error("Pending trash not saved") }
    }

    /// Moves the archive of a deleted chat to the trash of Drive, now or as soon as Drive answers.
    public func trashSession(of chat: Chat, config: SQLiteBackupConfig) async {
        let wasOffloading = offloads[chat.id] != nil
        await cancelOffload(chat.id)
        _ = await restores[chat.id]?.result
        guard let name = chat.coldSessionRef?.remoteName ?? (wasOffloading ? chat.nativeSession.map { Self.remoteName(chatID: chat.id, session: $0) } : nil),
              !name.isEmpty else { return }
        setPendingTrash(pendingTrash.filter { $0 != name } + [name])
        await trash([name], config: config)
    }
    /// `chats` are all current ones: a rollback of the database can bring a deleted chat back, and it needs its archive.
    func retryPendingTrash(config: SQLiteBackupConfig, keeping chats: [Chat]) async {
        let pending = pendingTrash
        guard !pending.isEmpty else { return }
        let kept = Set(chats.compactMap { $0.coldSessionRef?.remoteName } + chats.compactMap { chat in chat.nativeSession.map { Self.remoteName(chatID: chat.id, session: $0) } })
        let names = pending.filter { !kept.contains($0) }
        if names != pending { setPendingTrash(names) }
        await trash(names, config: config)
    }
    private func trash(_ names: [String], config: SQLiteBackupConfig) async {
        guard let config = try? config.validated(), let drive = try? transport(config) else { return }
        for name in names {
            do {
                for object in try await drive.listObjects(prefix: name) where object.key == name { try await drive.trashObject(name) }
            } catch {
                Self.log.error("Archive not trashed: \(ColdSessionErrorCode(error).rawValue, privacy: .public)")
                return
            }
            setPendingTrash(pendingTrash.filter { $0 != name })
        }
    }

    // MARK: helpers

    private func transport(_ config: SQLiteBackupConfig, metadataTimeout: TimeInterval = 60) throws -> RcloneGoogleDriveTransport {
        try RcloneGoogleDriveTransport(config: config, dataRoot: dataRoot, executables: rcloneExecutables, metadataTimeout: metadataTimeout,
                                       transferTimeout: 900, noProgressTimeout: noProgressTimeout)
    }
    /// In its own task: a cancelled offload must still save where the session is.
    private func save(_ ref: ColdSessionRef, of chat: Chat, _ commit: @escaping Commit) async throws {
        try await Task { try await commit(chat.id, ref) }.value
    }
    private func prepareFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    private func removeStaging() {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where name.hasPrefix(Self.stagingPrefix) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
        }
    }
    private func withStaging<T>(_ body: (URL) async throws -> T) async throws -> T {
        try prepareFolder()
        let staging = folder.appendingPathComponent(Self.stagingPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        return try await body(staging)
    }
    /// `checkpoint` throws after a cancellation of the calling task.
    private static func work<T: Sendable>(_ body: @escaping @Sendable (_ checkpoint: () throws -> Void) throws -> T) async throws -> T {
        let isCancelled = OSAllocatedUnfairLock(initialState: false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    continuation.resume(with: Result { try body { if isCancelled.withLock({ $0 }) { throw CancellationError() } } })
                }
            }
        } onCancel: { isCancelled.withLock { $0 = true } }
    }
}
