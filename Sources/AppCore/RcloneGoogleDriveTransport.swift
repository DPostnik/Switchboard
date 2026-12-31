import CryptoKit
import Darwin
import Foundation

/// Google Drive through the `rclone` of Homebrew. It runs in the host app, outside every agent sandbox, and uses only the
/// app-owned `<dataRoot>/rclone.conf`: the user's own rclone settings are never read or changed.
public struct RcloneGoogleDriveTransport: BackupRemoteTransport {
    public static let configFileName = "rclone.conf"
    public static let homebrewPaths = ["/opt/homebrew/bin/rclone", "/usr/local/bin/rclone"].map { URL(fileURLWithPath: $0) }
    /// `rclone` exit codes for a missing folder and a missing file.
    private static let notFound: Set<Int32> = [3, 4]

    private let executable: URL, configFile: URL, root: String
    private let metadataTimeout: TimeInterval, transferTimeout: TimeInterval

    /// `config` must be validated. Tests replace `executables` and the timeouts.
    public init(config: SQLiteBackupConfig, dataRoot: URL, executables: [URL] = homebrewPaths,
                metadataTimeout: TimeInterval = 180, transferTimeout: TimeInterval = 3600) throws {
        executable = try Self.installed(executables)
        configFile = dataRoot.appendingPathComponent(Self.configFileName)
        root = config.rcloneRemoteName + ":" + config.googleDriveRootPath
        self.metadataTimeout = metadataTimeout; self.transferTimeout = transferTimeout
    }

    public static func isInstalled(executables: [URL] = homebrewPaths) -> Bool { (try? installed(executables)) != nil }
    private static func installed(_ executables: [URL]) throws -> URL {
        guard let executable = executables.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw SQLiteBackupError.remote(.rcloneNotInstalled)
        }
        return executable
    }

    /// True when the app-owned settings have the remote. It does not prove that the sign-in is still valid.
    public static func isConfigured(remoteName: String, dataRoot: URL) -> Bool {
        guard let text = try? String(contentsOf: dataRoot.appendingPathComponent(configFileName), encoding: .utf8) else { return false }
        return section(remoteName, in: text) != nil
    }
    /// The values of one remote, or nil without it.
    private static func section(_ remoteName: String, in text: String) -> [String: String]? {
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let start = lines.firstIndex(of: "[\(remoteName)]") else { return nil }
        var values: [String: String] = [:]
        for line in lines[(start + 1)...].prefix(while: { !$0.hasPrefix("[") }) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 { values[parts[0]] = parts[1] }
        }
        return values
    }

    // MARK: sign-in

    /// Signs in to Google in the browser and saves the remote in the app-owned settings. A failure or a cancellation leaves
    /// the previous sign-in. Without a new client ID the saved one stays, because rclone writes the remote anew.
    public static func connectInteractive(remoteName: String, dataRoot: URL, clientID: String = "", clientSecret: String = "",
                                          executables: [URL] = homebrewPaths, timeout: TimeInterval = 600) async throws {
        let executable = try installed(executables), configFile = dataRoot.appendingPathComponent(configFileName)
        let previous = try openConfigFile(configFile).readToEnd() ?? Data()
        var client = [clientID, clientSecret].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        if client == ["", ""], let saved = section(remoteName, in: String(decoding: previous, as: UTF8.self)) {
            client = ["client_id", "client_secret"].map { saved[$0] ?? "" }
        }
        var arguments = ["config", "create", remoteName, "drive", "scope=drive", "config_is_local=true"]
        // rclone 1.76 asks before it uses its shared client ID. The default answer ends without a sign-in and with exit code 0.
        if client[0].isEmpty { arguments.append("config_shared_client_id=true") }
        arguments += zip(["client_id", "client_secret"], client).filter { !$1.isEmpty }.map { $0 + "=" + $1 }
        do {
            _ = try await run(arguments, executable: executable, configFile: configFile, timeout: timeout)
            let text = String(decoding: try openConfigFile(configFile).readToEnd() ?? Data(), as: UTF8.self)
            guard isConfigured(remoteName: remoteName, dataRoot: dataRoot), section(remoteName, in: text)?["token"]?.isEmpty == false else {
                throw SQLiteBackupError.remote(.authRequired)
            }
        } catch {
            if let file = try? openConfigFile(configFile) {
                try file.truncate(atOffset: 0)
                try file.write(contentsOf: previous)
            }
            throw error
        }
    }

    // MARK: operations

    private struct Entry: Decodable {
        let path: String, size: Int64, isDirectory: Bool, hashes: [String: String]?
        enum CodingKeys: String, CodingKey { case path = "Path", size = "Size", isDirectory = "IsDir", hashes = "Hashes" }
        /// The case of the hash names differs between rclone versions.
        var md5: String? { hashes?.first { $0.key.lowercased() == "md5" }?.value.lowercased() }
    }

    /// Files directly in the folder `prefix`; a folder that does not exist yet is empty.
    public func listObjects(prefix: String) async throws -> [BackupRemoteObject] {
        guard prefix.hasSuffix("/") else { throw SQLiteBackupError.response }
        let folder = try remotePath(String(prefix.dropLast()))
        guard let output = try await run(["lsjson", folder, "--hash", "--files-only"], timeout: metadataTimeout, missingAllowed: true) else { return [] }
        return try Self.decode([Entry].self, output).map { entry in
            guard !entry.isDirectory, !entry.path.isEmpty, !entry.path.contains("/") else { throw SQLiteBackupError.response }
            return BackupRemoteObject(key: prefix + entry.path, size: entry.size, md5: entry.md5)
        }
    }
    public func putObject(_ data: Data, key: String) async throws {
        let target = try remotePath(key)
        try await Self.withScratch { folder in
            let file = folder.appendingPathComponent("upload")
            try data.write(to: file)
            _ = try await run(["copyto", "--checksum", file.path, target], timeout: transferTimeout)
        }
    }
    public func getObject(_ key: String) async throws -> Data {
        let source = try remotePath(key)
        return try await Self.withScratch { folder in
            let file = folder.appendingPathComponent("download")
            _ = try await run(["copyto", "--checksum", source, file.path], timeout: transferTimeout)
            return try Data(contentsOf: file)
        }
    }
    /// The explicit flag wins over `use_trash` in the settings file, so a delete is never permanent.
    public func trashObject(_ key: String) async throws {
        _ = try await run(["deletefile", remotePath(key), "--drive-use-trash=true"], timeout: metadataTimeout)
    }
    /// A missing object or a missing checksum counts as a mismatch.
    public func verifyObject(_ key: String, matches data: Data) async throws {
        guard let output = try await run(["lsjson", remotePath(key), "--hash", "--files-only", "--stat"], timeout: metadataTimeout, missingAllowed: true) else {
            throw SQLiteBackupError.remote(.checksumMismatch)
        }
        let entry = try Self.decode(Entry.self, output)
        let digest = Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard !entry.isDirectory, entry.size == Int64(data.count), entry.md5 == digest else { throw SQLiteBackupError.remote(.checksumMismatch) }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ output: Data) throws -> T {
        do { return try JSONDecoder().decode(type, from: output) } catch { throw SQLiteBackupError.response }
    }
    private func remotePath(_ key: String) throws -> String {
        let parts = key.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !["", ".", ".."].contains($0) }), !key.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) else {
            throw SQLiteBackupError.response
        }
        return root + "/" + key
    }

    // MARK: process

    private func run(_ arguments: [String], timeout: TimeInterval, missingAllowed: Bool = false) async throws -> Data? {
        try await Self.run(arguments, executable: executable, configFile: configFile, timeout: timeout, missingAllowed: missingAllowed)
    }
    /// Standard output, or nil when the object is missing and `missingAllowed`.
    private static func run(_ arguments: [String], executable: URL, configFile: URL, timeout: TimeInterval, missingAllowed: Bool = false) async throws -> Data? {
        try Task.checkCancellation()
        try openConfigFile(configFile).close()
        return try await withScratch { folder in
            // Files instead of pipes: a full pipe would block rclone.
            let files = ["out", "err"].map { folder.appendingPathComponent($0) }
            for file in files { try Data().write(to: file) }
            let handles = try files.map { try FileHandle(forWritingTo: $0) }
            defer { for handle in handles { try? handle.close() } }
            let child = Process()
            child.executableURL = executable
            child.arguments = arguments + ["--config", configFile.path, "--ask-password=false", "--contimeout", "30s", "--timeout", "60s"]
            // Nothing is inherited: a stray `RCLONE_*` variable could change the settings file or turn off the trash.
            child.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(),
                                 "RCLONE_CONFIG": configFile.path]
            child.currentDirectoryURL = folder
            child.standardInput = FileHandle.nullDevice; child.standardOutput = handles[0]; child.standardError = handles[1]
            do { try child.run() } catch { throw SQLiteBackupError.remote(.rcloneNotInstalled) }
            let deadline = ContinuousClock.now + .seconds(timeout)
            while child.isRunning {
                guard !Task.isCancelled, ContinuousClock.now < deadline else {
                    await stop(child)
                    try Task.checkCancellation()
                    throw SQLiteBackupError.remote(.network)
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            let status = child.terminationStatus
            guard status != 0 else { return try Data(contentsOf: files[0]) }
            let message = String(decoding: try Data(contentsOf: files[1]).suffix(64 * 1024), as: UTF8.self)
            if let code = errorCode(status: status, message: message) { throw SQLiteBackupError.remote(code) }
            if missingAllowed, notFound.contains(status) { return nil }
            // Only the exit code: the message may hold paths or account names.
            throw SQLiteBackupError.rclone(status)
        }
    }

    /// Ends the child and waits for it. A detached task, because sleeping returns at once in a cancelled one.
    private static func stop(_ child: Process) async {
        await Task.detached {
            child.terminate()
            for _ in 0..<80 where child.isRunning { try? await Task.sleep(for: .milliseconds(25)) }
            if child.isRunning { kill(child.processIdentifier, SIGKILL) }
            while child.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
        }.value
    }

    /// Creates the private settings file, or closes it to others. A link could lead to the user's own rclone settings.
    private static func openConfigFile(_ configFile: URL) throws -> FileHandle {
        let descriptor = open(configFile.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw SQLiteBackupError.remote(.authRequired) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, fchmod(descriptor, 0o600) == 0 else {
            throw SQLiteBackupError.remote(.authRequired)
        }
        return file
    }

    private static func withScratch<T>(_ body: (URL) async throws -> T) async throws -> T {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("switchboard-rclone-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        return try await body(folder)
    }

    /// Nil for a failure of an unknown kind. The network comes before the sign-in: offline, a token refresh fails too.
    static func errorCode(status: Int32, message: String) -> BackupRemoteErrorCode? {
        let text = message.lowercased()
        func has(_ parts: String...) -> Bool { parts.contains { text.contains($0) } }
        if has("corrupted on transfer", "hashes differ", "hash differ", "sizes differ") { return .checksumMismatch }
        if has("quotaexceeded", "quota exceeded", "ratelimitexceeded", "uploadlimitexceeded", "dailylimitexceeded") { return .quotaExceeded }
        if has("no such host", "dial tcp", "i/o timeout", "connection refused", "connection reset", "network is unreachable",
               "tls handshake timeout", "deadline exceeded", "unexpected eof") { return .network }
        if has("didn't find section in config file", "invalid_grant", "invalid_client", "unauthorized_client", "deleted_client", "fetch token", "token expired", "empty token",
               "failed to configure token", "error 401", "autherror", "invalid credentials", "insufficientpermissions") { return .authRequired }
        return status == 5 ? .network : nil
    }
}
