import AgentContract
import CryptoKit
import Darwin
import Foundation

/// How a restart into a self-made build ended.
public enum AutonomyDeploymentState: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
    case restartIssued, healthy, cleanQuit, rolledBack, aborted, unknown
    public static var unknownFallback: Self { .unknown }
}

/// One restart into a self-made build. The boot nonce names its files in the watchdog folder.
public struct AutonomyDeployment: Hashable, Sendable {
    public let bootNonce: String
    public let incidentID: UUID?
    /// The backlog item whose build this is; nil for a self-repair.
    public let backlogItemKey: String?
    public let batchID: String
    public let treeSHA: String
    public let bundleSHA256: String
    public var state: AutonomyDeploymentState
    public let issued: Date
    public var updated: Date
    /// The start of the Mac and its awake time when the restart began; nil in rows of older builds.
    public let bootSessionID: String?
    public let issuedUptime: TimeInterval?
    public init(bootNonce: String, incidentID: UUID?, batchID: String, treeSHA: String, bundleSHA256: String,
                state: AutonomyDeploymentState = .restartIssued, issued: Date, updated: Date? = nil, backlogItemKey: String? = nil,
                bootSessionID: String? = nil, issuedUptime: TimeInterval? = nil) {
        self.bootNonce = bootNonce; self.incidentID = incidentID; self.batchID = batchID; self.treeSHA = treeSHA
        self.bundleSHA256 = bundleSHA256; self.state = state; self.issued = issued; self.updated = updated ?? issued
        self.backlogItemKey = backlogItemKey; self.bootSessionID = bootSessionID; self.issuedUptime = issuedUptime
    }

    /// Only the way into a build names what it holds.
    public var isBacklogDeployment: Bool { backlogItemKey != nil && incidentID == nil }
    public var isIncidentDeployment: Bool { incidentID != nil && backlogItemKey == nil }
    public var isForwardDeployment: Bool { backlogItemKey != nil || incidentID != nil }
    public var isRollbackDeployment: Bool { !isForwardDeployment }
    /// What the restart was for: the item, the incident, or the way back itself.
    public var deploymentKey: String { incidentID.map(AutonomyBacklogRun.incidentItemKey) ?? backlogItemKey ?? "rollback:" + bootNonce }

    /// The watchdog needs two attempts of 45 s and 120 s for the old app, so after this awake time it is lost.
    public static let recoveryLimit: TimeInterval = 900
    /// Whether the watchdog of this restart can no longer be at work: the Mac started again, or its time is over.
    public func isOverdue(now: Date, bootSessionID current: String?, uptime: TimeInterval) -> Bool {
        if let bootSessionID, let current, bootSessionID != current { return true }
        guard let issuedUptime else { return now.timeIntervalSince(issued) > Self.recoveryLimit }
        return uptime - issuedUptime > Self.recoveryLimit
    }
}

/// The app's side of `WatchdogRuntime/switchboard-watchdog.sh`, which installs a staged build after the app exits and
/// takes it back when it does not start. File names and JSON keys are shared with the script.
public struct AutonomyWatchdog: Sendable {
    public static let scriptName = "switchboard-watchdog.sh"
    public static let protocolVersion = 1

    public enum Failure: LocalizedError, Equatable, Sendable {
        case scriptMissing, scriptChanged, scriptUnsafe, invalidNonce, launch, unreadableBundle, bundleChanged, signature, snapshot
        public var errorDescription: String? {
            switch self {
            case .scriptMissing: L10n.text("Watchdog не установлен", "The watchdog is not installed")
            case .scriptChanged: L10n.text("Файл Watchdog изменился после установки. Установи его заново.", "The watchdog file changed after installation. Install it again.")
            case .scriptUnsafe: L10n.text("У файла Watchdog неверный владелец или права. Установи его заново.", "The watchdog file has the wrong owner or permissions. Install it again.")
            case .invalidNonce: L10n.text("Неверный идентификатор перезапуска", "Invalid restart identifier")
            case .launch: L10n.text("Не удалось запустить Watchdog", "Could not start the watchdog")
            case .unreadableBundle: L10n.text("Не удалось прочитать новую сборку", "Could not read the new build")
            case .bundleChanged: L10n.text("Новая сборка изменилась после проверки", "The new build changed after its verification")
            case .signature: L10n.text("Не удалось проверить подпись новой сборки", "Could not verify the signature of the new build")
            case .snapshot: L10n.text("Не удалось сохранить данные перед перезапуском", "Could not save the data before the restart")
            }
        }
    }

    public let folder: URL
    public init(folder: URL = Locations.root.appendingPathComponent("watchdog", isDirectory: true)) { self.folder = folder }

    public var installedScript: URL { folder.appendingPathComponent(Self.scriptName) }
    public var reportFile: URL { folder.appendingPathComponent("rollback-report.json") }
    public func runScript(_ nonce: String) -> URL { folder.appendingPathComponent("run-\(nonce).sh") }
    public func journal(_ nonce: String) -> URL { folder.appendingPathComponent("journal-\(nonce).json") }
    public func snapshot(_ nonce: String) -> URL { folder.appendingPathComponent("snapshot-\(nonce)", isDirectory: true) }
    public func pendingBundle(_ nonce: String) -> URL { folder.appendingPathComponent("pending/\(nonce)/\(AppIdentity.bundleName)", isDirectory: true) }

    /// The script accepts the same characters.
    /// The label of the launchd job of a restart.
    public static func job(_ nonce: String) -> String { "\(AppIdentity.bundleID).watchdog.\(nonce)" }
    /// Changes with every start of the Mac.
    public static func bootSessionID() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
        return String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
    static func isValid(nonce: String) -> Bool {
        (1...64).contains(nonce.utf8.count) && nonce.utf8.allSatisfy { ($0 | 0x20 >= 97 && $0 | 0x20 <= 122) || (48...57).contains($0) || $0 == 45 }
    }
    private func prepareFolder() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }

    // MARK: - Script

    /// Copies the bundled script and returns its SHA-256. Only for the user's own click: the stored hash is what `launch` trusts.
    public func install(from bundled: URL? = Bundle.main.resourceURL?.appendingPathComponent(scriptName)) throws -> String {
        guard let bundled, let data = try? Data(contentsOf: bundled), !data.isEmpty else { throw Failure.scriptMissing }
        try prepareFolder()
        let partial = folder.appendingPathComponent(".install-" + UUID().uuidString)
        defer { unlink(partial.path) }
        try Self.create(partial, data, mode: 0o500)
        guard rename(partial.path, installedScript.path) == 0 else { throw Failure.scriptUnsafe }
        return Self.hex(SHA256.hash(data: data))
    }

    /// Checks the installed script and copies the checked bytes to a file of this restart. Hash and copy use the bytes of one
    /// open file, so a change of the installed script after the check has no effect.
    func prepareRun(_ nonce: String, expectedSHA256: String) throws -> URL {
        guard Self.isValid(nonce: nonce) else { throw Failure.invalidNonce }
        let data = try checkedScript(expectedSHA256: expectedSHA256), run = runScript(nonce)
        try Self.create(run, data, mode: 0o500)
        return run
    }
    /// The bytes of the installed script. Fails unless they are what the user installed, with the owner and mode of `install`.
    @discardableResult public func checkedScript(expectedSHA256: String) throws -> Data {
        let descriptor = open(installedScript.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw errno == ENOENT ? Failure.scriptMissing : Failure.scriptUnsafe }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_uid == getuid(), info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o7777 == 0o500 else {
            throw Failure.scriptUnsafe
        }
        guard let data = try file.readToEnd(), Self.hex(SHA256.hash(data: data)) == expectedSHA256 else { throw Failure.scriptChanged }
        return data
    }
    /// SHA-256 of the script that this build would install; nil outside the app bundle.
    public static func bundledSHA256(_ bundled: URL? = Bundle.main.resourceURL?.appendingPathComponent(scriptName)) -> String? {
        bundled.flatMap { try? Data(contentsOf: $0) }.map { hex(SHA256.hash(data: $0)) }
    }

    public struct Request: Sendable {
        public var bootNonce: String
        public var oldPID: Int32
        public var bundle: URL
        public var backupBundle: URL
        public var quarantineFolder: URL
        public var dataFolder: URL
        public var bundleSHA256: String
        public var signature: CodeSignature
        /// The staged bundle and the snapshot have fixed places in the watchdog folder.
        public init(bootNonce: String, oldPID: Int32 = getpid(), bundle: URL, backupBundle: URL, quarantineFolder: URL, dataFolder: URL = Locations.root,
                    bundleSHA256: String, signature: CodeSignature) {
            self.bootNonce = bootNonce; self.oldPID = oldPID; self.bundle = bundle; self.backupBundle = backupBundle
            self.quarantineFolder = quarantineFolder; self.dataFolder = dataFolder; self.bundleSHA256 = bundleSHA256; self.signature = signature
        }
    }

    func arguments(_ request: Request) -> [String] {
        ["--protocol-version", String(Self.protocolVersion), "--boot-nonce", request.bootNonce, "--old-pid", String(request.oldPID),
         "--bundle", request.bundle.path, "--backup-bundle", request.backupBundle.path, "--pending-bundle", pendingBundle(request.bootNonce).path,
         "--snapshot-dir", snapshot(request.bootNonce).path, "--watchdog-dir", folder.path, "--data-dir", request.dataFolder.path,
         "--expected-bundle-sha256", request.bundleSHA256, "--expected-team-id", request.signature.teamID,
         "--expected-cdhash", request.signature.cdHash, "--quarantine-dir", request.quarantineFolder.path]
    }

    /// Hands the restart to launchd, so the watchdog outlives this app. `launcher` gets the arguments of `launchctl`.
    public func launch(_ request: Request, expectedSHA256: String, launcher: ([String]) throws -> Void = Self.launchctl) throws {
        let run = try prepareRun(request.bootNonce, expectedSHA256: expectedSHA256)
        do {
            try launcher(["submit", "-l", Self.job(request.bootNonce), "--", "/bin/sh", run.path] + arguments(request))
        } catch { unlink(run.path); throw error }
    }
    /// Fails also when `launchctl` hangs for a minute.
    public static func launchctl(_ arguments: [String]) throws {
        let process = Process(), ended = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in ended.signal() }
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl"); process.arguments = arguments
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { throw Failure.launch }
        guard ended.wait(timeout: .now() + 60) == .success else { process.terminate(); throw Failure.launch }
        guard process.terminationStatus == 0 else { throw Failure.launch }
    }

    // MARK: - Staged build

    /// One hash over every file, folder and link of the bundle, their names and execute permission. The script computes the
    /// same value: `<kind> NUL <path> NUL <file hash or link target> NUL` for each entry, sorted by the bytes of the path.
    public static func bundleSHA256(at bundle: URL) throws -> String {
        var entries: [(path: [UInt8], kind: UInt8, value: [UInt8])] = []
        guard let root = strdup(bundle.path) else { throw Failure.unreadableBundle }
        defer { free(root) }
        var roots: [UnsafeMutablePointer<CChar>?] = [root, nil]
        guard let tree = fts_open(&roots, FTS_PHYSICAL | FTS_NOCHDIR, nil) else { throw Failure.unreadableBundle }
        defer { fts_close(tree) }
        let prefix = strlen(root) + 1
        errno = 0
        while let entry = fts_read(tree) {
            let info = Int32(entry.pointee.fts_info), full = entry.pointee.fts_path!
            if entry.pointee.fts_level == 0 {
                guard info == FTS_D || info == FTS_DP else { throw Failure.unreadableBundle }
                errno = 0; continue
            }
            // The bytes on disk, because Foundation may change the Unicode form of a name.
            let path = Array(UnsafeRawBufferPointer(start: full, count: strlen(full)).dropFirst(prefix))
            switch info {
            case FTS_DP: break
            case FTS_D: entries.append((path, UInt8(ascii: "d"), []))
            case FTS_F:
                let executable = entry.pointee.fts_statp.pointee.st_mode & 0o111 != 0
                entries.append((path, UInt8(ascii: executable ? "x" : "f"), Array(try fileSHA256(full).utf8)))
            case FTS_SL, FTS_SLNONE:
                var target = [UInt8](repeating: 0, count: Int(MAXPATHLEN))
                let count = readlink(full, &target, target.count)
                guard count >= 0 else { throw Failure.unreadableBundle }
                entries.append((path, UInt8(ascii: "l"), Array(target.prefix(count))))
            default: throw Failure.unreadableBundle
            }
            errno = 0
        }
        guard errno == 0 else { throw Failure.unreadableBundle }
        var total = SHA256()
        for entry in entries.sorted(by: { $0.path.lexicographicallyPrecedes($1.path) }) {
            total.update(data: [entry.kind, 0] + entry.path + [0] + entry.value + [0])
        }
        return hex(total.finalize())
    }
    private static func fileSHA256(_ path: UnsafePointer<CChar>) throws -> String {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Failure.unreadableBundle }
        defer { close(descriptor) }
        var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count == 0 { return hex(hash.finalize()) }
            guard count > 0 else { throw Failure.unreadableBundle }
            buffer.withUnsafeBytes { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: $0[..<count])) }
        }
    }

    public struct CodeSignature: Hashable, Sendable {
        public let teamID: String
        public let cdHash: String
        public init(teamID: String, cdHash: String) { self.teamID = teamID; self.cdHash = cdHash }
        /// Reads the output of `codesign -dvvv`; nil for an ad-hoc signature, which has no team.
        public init?(codesignOutput: String) {
            func value(_ key: String) -> String? {
                let values = codesignOutput.split(whereSeparator: \.isNewline).filter { $0.hasPrefix(key + "=") }
                return values.count == 1 ? String(values[0].dropFirst(key.count + 1)) : nil
            }
            guard let team = value("TeamIdentifier"), !team.isEmpty, team != "not set",
                  let hash = value("CDHash"), hash.count == 40, hash.allSatisfy(\.isHexDigit) else { return nil }
            self.init(teamID: team, cdHash: hash)
        }
    }
    /// Verifies the whole bundle, then reads who signed it.
    public static func codeSignature(of bundle: URL) async throws -> CodeSignature {
        let codesign = GitRunner(executable: "/usr/bin/codesign", timeout: 60, passesDirectoryFlag: false)
        guard try await codesign.run(["--verify", "--deep", "--strict", bundle.path], in: "/").succeeded,
              let signature = CodeSignature(codesignOutput: try await codesign.run(["-dvvv", bundle.path], in: "/").errors) else { throw Failure.signature }
        return signature
    }

    /// Deletes what a restart that never started left behind.
    public func discard(_ nonce: String) {
        guard Self.isValid(nonce: nonce) else { return }
        for url in [pendingBundle(nonce).deletingLastPathComponent(), snapshot(nonce)] { try? FileManager.default.removeItem(at: url) }
    }

    /// Gives a staged build that was not installed to a new restart, because every restart has its own nonce and files.
    public func restage(_ nonce: String, as new: String) -> Bool {
        guard Self.isValid(nonce: nonce), Self.isValid(nonce: new) else { return false }
        return rename(pendingBundle(nonce).deletingLastPathComponent().path, pendingBundle(new).deletingLastPathComponent().path) == 0
    }
    public func discardPending(_ nonce: String) {
        guard Self.isValid(nonce: nonce) else { return }
        try? FileManager.default.removeItem(at: pendingBundle(nonce).deletingLastPathComponent())
    }

    // MARK: - Snapshot

    /// Files next to the database that belong to the same moment. The script restores the same names.
    static let stateFiles = ["scheduled-jobs.json", "verification-host-state.json"]
    private struct Completion: Codable {
        let bootNonce: String, created: Date, files: [String]
        enum CodingKeys: String, CodingKey { case bootNonce = "boot_nonce", created, files }
    }

    /// Saves the app's state while the app still runs. The script accepts only a snapshot with `complete.json`, written last;
    /// a failed one is removed.
    @discardableResult public func takeSnapshot(_ nonce: String, store: AppStore, dataFolder: URL = Locations.root, now: Date = Date()) async throws -> URL {
        guard Self.isValid(nonce: nonce) else { throw Failure.invalidNonce }
        try prepareFolder()
        let target = snapshot(nonce)
        guard mkdir(target.path, 0o700) == 0 else { throw Failure.snapshot }
        do {
            try await store.backupForRestart(to: target.appendingPathComponent("metadata.sqlite"))
            var files = ["metadata.sqlite"]
            for name in Self.stateFiles {
                let source = dataFolder.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: source.path) else { continue }
                try Self.create(target.appendingPathComponent(name), Data(contentsOf: source), mode: 0o600)
                files.append(name)
            }
            try Self.create(target.appendingPathComponent("complete.json"), JSONEncoder().encode(Completion(bootNonce: nonce, created: now, files: files)), mode: 0o600)
            return target
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
    }

    // MARK: - Signs of life

    /// The start that this process is, from the arguments the script passes.
    public struct Boot: Hashable, Sendable {
        public let nonce: String
        public let attempt: Int
        public init?(arguments: [String] = CommandLine.arguments) {
            func value(_ flag: String) -> String? {
                arguments.firstIndex(of: flag).flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
            }
            guard let nonce = value("--watchdog-boot-nonce"), AutonomyWatchdog.isValid(nonce: nonce),
                  let attempt = value("--watchdog-attempt").flatMap(Int.init), (1...2).contains(attempt) else { return nil }
            self.nonce = nonce; self.attempt = attempt
        }
    }
    public func markStarted(_ boot: Boot) throws {
        try mark("boot-pid-\(boot.nonce)-attempt-\(boot.attempt)", Data(String(getpid()).utf8))
    }
    /// Call only after the app's own checks passed; the script then keeps the new build.
    public func markHealthy(_ boot: Boot) throws {
        try mark("health-\(boot.nonce)-attempt-\(boot.attempt).json", JSONEncoder().encode(["pid": getpid()]))
    }
    /// The user quit the app before it was healthy, which is not a failed start.
    public func markCleanQuit(_ boot: Boot) throws { try mark("clean-quit-\(boot.nonce)", Data()) }
    /// Takes a restart back. The script reads the mark before it swaps the bundles.
    public func cancel(_ nonce: String) throws {
        guard Self.isValid(nonce: nonce) else { throw Failure.invalidNonce }
        try mark("cancel-\(nonce)", Data())
    }
    /// Stores the end of a restart whose script is gone. Without a journal there is nothing to end.
    public func finishJournal(_ nonce: String, phase: String) throws {
        guard Self.isValid(nonce: nonce) else { throw Failure.invalidNonce }
        guard let data = try? Self.read(journal(nonce), limit: 64 * 1024), var values = try? JSONDecoder().decode([String: JSONValue].self, from: data) else { return }
        values["phase"] = .string(phase)
        try mark("journal-\(nonce).json", JSONEncoder().encode(values))
    }
    private func mark(_ name: String, _ data: Data) throws {
        let partial = folder.appendingPathComponent(".mark-" + UUID().uuidString), target = folder.appendingPathComponent(name)
        defer { unlink(partial.path) }
        try Self.create(partial, data, mode: 0o600)
        guard rename(partial.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }

    /// The last step the script stored for this restart; nil when it never began.
    public func phase(_ nonce: String) -> String? { Self.phase(at: journal(nonce)) }
    private static func phase(at journal: URL) -> String? {
        (try? read(journal, limit: 64 * 1024)).flatMap { try? JSONDecoder().decode([String: JSONValue].self, from: $0) }?["phase"]?.string
    }

    // MARK: - Rollback report

    public struct RollbackReport: Codable, Hashable, Sendable {
        public enum Reason: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
            case crashLoop = "crash_loop", handshakeTimeout = "handshake_timeout"
            case oldPIDTimeout = "old_pid_timeout", pendingIntegrityMismatch = "pending_integrity_mismatch"
            case swapFailed = "swap_failed", swapInterrupted = "swap_interrupted", interrupted
            case unconfirmedExit = "unconfirmed_exit", rollbackFailed = "rollback_failed", unknown
            public static var unknownFallback: Self { .unknown }
            /// The new build ran and failed; for the other reasons it never started or its end is not proven.
            public var isFailedStart: Bool { self == .crashLoop || self == .handshakeTimeout }
        }
        public let reason: Reason
        public let bootNonce: String
        public let failedStateDir: String?
        /// Seconds since 1970.
        public let timestamp: Int
        /// Name of the crash report, without its folder.
        public let ips: String?
        enum CodingKeys: String, CodingKey { case reason, bootNonce = "boot_nonce", failedStateDir = "failed_state_dir", timestamp, ips }
    }
    /// Stays until `removeReport`, so a crash before the caller stored the result loses nothing.
    public func report() -> RollbackReport? {
        (try? Self.read(reportFile, limit: 64 * 1024)).flatMap { try? JSONDecoder().decode(RollbackReport.self, from: $0) }
    }
    public func removeReport() { unlink(reportFile.path) }

    public static let crashReportBytes = 256 * 1024
    /// The start of the crash report without secrets; nil when the name or the file is not a crash report of this app.
    public static func crashReport(named name: String, in folder: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)) -> String? {
        guard name.hasPrefix(AppIdentity.executableName), name.hasSuffix(".ips"), !name.contains("/"), !name.contains("\0"),
              var data = try? read(folder.appendingPathComponent(name), limit: crashReportBytes) else { return nil }
        // A secret cut in half would no longer look like one, so the last, partial line goes.
        if data.count == crashReportBytes { data = data.prefix(through: data.lastIndex(of: UInt8(ascii: "\n")) ?? data.startIndex) }
        return CodingWorkerRedaction.redact(String(decoding: data, as: UTF8.self))
    }

    // MARK: - Retention

    public static let retention: TimeInterval = 7 * 86_400
    static let finishedPhases: Set<String> = ["healthy", "clean_quit", "rolled_back", "aborted"]

    /// Deletes what old restarts left: all but the 2 latest snapshots and the 3 latest replaced builds, failed builds and
    /// failed states, and everything older than 7 days. Restarts in `keeping` and those without a final phase stay whole.
    public func sweep(replaced: URL, quarantined: URL, keeping: Set<String> = [], now: Date = Date()) {
        let manager = FileManager.default
        func items(_ folder: URL, _ prefix: String, _ suffix: String = "") -> [(url: URL, nonce: String, changed: Date)] {
            ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).compactMap { name in
                guard name.hasPrefix(prefix), name.hasSuffix(suffix), name.count > prefix.count + suffix.count else { return nil }
                let nonce = String(name.dropFirst(prefix.count).dropLast(suffix.count)), url = folder.appendingPathComponent(name)
                var info = stat()
                // Other tools keep their own builds in these folders; only a UUID marks one of the watchdog's.
                guard UUID(uuidString: String(nonce.prefix(36))) != nil, lstat(url.path, &info) == 0 else { return nil }
                // A move keeps the modification date of a bundle but sets its change date.
                return (url, nonce, Date(timeIntervalSince1970: Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1e9))
            }.sorted { $0.changed > $1.changed }
        }
        let unfinished = items(folder, "journal-", ".json").filter { !Self.finishedPhases.contains(Self.phase(at: $0.url) ?? "") }
        let kept = keeping.union(unfinished.map(\.nonce)), cutoff = now.addingTimeInterval(-Self.retention)
        func trim(_ items: [(url: URL, nonce: String, changed: Date)], limit: Int = .max) {
            for (index, item) in items.enumerated() where index >= limit || item.changed < cutoff {
                // Markers end in "-attempt-<N>" after the nonce.
                if !kept.contains(String(item.nonce.prefix(36))) { try? manager.removeItem(at: item.url) }
            }
        }
        trim(items(folder, "snapshot-"), limit: 2)
        trim(items(folder, "failed-state-"), limit: 3)
        trim(items(replaced, AppIdentity.executableName + "-", ".app"), limit: 3)
        trim(items(quarantined, AppIdentity.executableName + "-", ".app"), limit: 3)
        trim(items(folder.appendingPathComponent("pending"), ""))
        for (prefix, suffix) in [("journal-", ".json"), ("run-", ".sh"), ("boot-pid-", ""), ("health-", ".json"), ("clean-quit-", ""), ("cancel-", "")] {
            trim(items(folder, prefix, suffix))
        }
    }

    // MARK: - Files

    /// Creates a file that must not exist yet and writes it through to the disk.
    private static func create(_ file: URL, _ data: Data, mode: mode_t) throws {
        let descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            guard fchmod(descriptor, mode) == 0 else { throw POSIXError(.EIO) }
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch { unlink(file.path); throw error }
    }
    /// Up to `limit` bytes of a regular file; a link or a pipe fails.
    private static func read(_ file: URL, limit: Int) throws -> Data {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoSuchFile) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw CocoaError(.fileReadUnknown) }
        return try handle.read(upToCount: limit) ?? Data()
    }
    private static func hex(_ digest: SHA256.Digest) -> String { digest.map { String(format: "%02x", $0) }.joined() }
}
