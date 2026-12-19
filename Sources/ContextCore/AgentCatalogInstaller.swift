import Foundation
import CryptoKit

/// A pinned binary archive for an app-managed agent CLI.
public struct AgentCatalogBinary: Codable, Hashable, Sendable {
    public var archive: URL
    /// Lowercase hex SHA-256 of the archive; nil skips checksum verification (recorded as `.unverified`).
    public var sha256: String?
    /// Executable relative to the extracted archive (`./antigravity`).
    public var cmd: String
    public var args: [String]
    public var env: [String: String]

    public init(archive: URL, sha256: String? = nil, cmd: String, args: [String] = [], env: [String: String] = [:]) {
        self.archive = archive; self.sha256 = sha256; self.cmd = cmd; self.args = args; self.env = env
    }
}

/// What the installer wrote for one agent, `<agents>/<id>/installed.json`.
public struct AgentInstallRecord: Codable, Hashable, Sendable {
    /// Kept with legacy `.npx` case so pre-2B-2 `installed.json` records still decode cleanly.
    public enum Distribution: String, Codable, Sendable { case npx, binary }
    public enum Checksum: String, Codable, Sendable {
        case verified
        case unverified
        case notApplicable
    }

    public var id: String
    public var name: String
    public var version: String
    public var distribution: Distribution
    /// Pinned archive URL (or legacy npm spec in pre-2B-2 records).
    public var source: String
    /// Absolute path of the agent's executable inside `<agents>/<id>/<version>/`.
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var checksum: Checksum
    public var installedAt: Date
    /// `--version` printed the installed version (the check requires exit 0).
    public var versionConfirmed: Bool
}

/// Typed install failures; none of them is retried automatically.
public enum AgentInstallFailure: LocalizedError, Equatable, Sendable {
    case notInstallable(String)
    case busy(String)
    case notInstalled(String)
    case download(String)
    case tooLarge
    case checksumMismatch
    case unsafeArchive(String)
    case extraction(String)
    case commandMissing(String)
    case versionCheck(String)
    case storage(String)

    public var errorDescription: String? {
        switch self {
        case .notInstallable(let name):
            L10n.text("\(name) нельзя установить на этот Mac.", "\(name) cannot be installed on this Mac.")
        case .busy(let id): L10n.text("Установка \(id) уже идёт.", "\(id) is already being installed.")
        case .notInstalled(let id): L10n.text("\(id) не установлен приложением.", "\(id) is not installed by Switchboard.")
        case .download(let reason): L10n.text("Загрузка не удалась: \(reason)", "Download failed: \(reason)")
        case .tooLarge: L10n.text("Архив слишком большой.", "The archive is too large.")
        case .checksumMismatch:
            L10n.text("Контрольная сумма архива не совпала; установка отменена.", "The archive's checksum does not match; installation refused.")
        case .unsafeArchive(let reason): L10n.text("Небезопасный архив: \(reason)", "Unsafe archive: \(reason)")
        case .extraction(let reason): L10n.text("Не удалось распаковать архив: \(reason)", "Could not extract the archive: \(reason)")
        case .commandMissing(let path): L10n.text("После установки не найдена команда \(path).", "The command \(path) is missing after installation.")
        case .versionCheck(let reason):
            L10n.text("Новая версия не прошла проверку --version (\(reason)); прежняя оставлена.", "The new version failed its --version check (\(reason)); the previous one is kept.")
        case .storage(let reason): L10n.text("Не удалось записать установку: \(reason)", "Could not write the installation: \(reason)")
        }
    }
}

/// Installs pinned binary agent archives into `<agents>/<id>/<version>/` only on explicit user request.
///
/// The archive is downloaded over HTTPS (size cap), verified against its pinned SHA-256 (a mismatch refuses
/// the install), listed and extracted with system `bsdtar` (no absolute paths, no `..`, per-file size limit),
/// and walked to verify symlinks stay inside the staging tree and no special files exist. Everything is staged
/// beside the final folder and swapped into place only after `<command> --version` exits 0 with a throwaway
/// HOME; any previous version stays until then and is removed after `installed.json` is written.
///
/// Legacy `AgentCatalogStore` cache files (`<agents>/catalog.json` from builds before Wave 2B-2) are ignored
/// because `records()` only scans subdirectories containing `installed.json`; leaving `catalog.json` untouched
/// keeps downgrade to older builds safe.
public actor BinaryArchiveInstaller {
    public static let recordName = "installed.json"
    public let directory: URL
    let session: URLSession
    let limits: Limits
    let now: @Sendable () -> Date
    private var busy = Set<String>()

    public struct Limits: Sendable {
        public var download: Int64 = 1 << 30
        public var extracted: Int64 = 2 << 30
        public var files = 200_000
        public var versionTimeout: TimeInterval = 60
        public init() {}
    }

    public init(directory: URL = Locations.agentsHome, configuration: URLSessionConfiguration = .ephemeral,
                limits: Limits = Limits(), now: @escaping @Sendable () -> Date = Date.init) {
        self.directory = directory
        configuration.timeoutIntervalForRequest = 60
        configuration.urlCache = nil; configuration.httpCookieStorage = nil; configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
        self.limits = limits; self.now = now
    }

    // MARK: Validation & records

    public static func isSafeID(_ id: String) -> Bool {
        guard let first = id.first, first.isASCII, first.isLowercase || first.isNumber, id.count <= 64 else { return false }
        return id.allSatisfy { $0.isASCII && ($0.isLowercase || $0.isNumber || "-_.".contains($0)) }
    }

    public static func isSafeVersion(_ version: String) -> Bool {
        guard let first = version.first, first.isASCII, first.isNumber, version.count <= 64, !version.contains("..") else { return false }
        return version.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-+".contains($0)) }
    }

    static func isSafeRelativePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return false }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        return !parts.isEmpty && !parts.contains("..") && parts.contains { $0 != "." }
    }

    nonisolated public static func record(id: String, directory: URL) -> AgentInstallRecord? {
        guard isSafeID(id),
              let data = try? Data(contentsOf: directory.appendingPathComponent(id).appendingPathComponent(recordName)) else { return nil }
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(AgentInstallRecord.self, from: data)
    }

    /// The installed executable of `id` when its record exists and points at an executable file inside its version folder.
    nonisolated public static func installedCommand(id: String, directory: URL) -> URL? {
        guard let record = record(id: id, directory: directory) else { return nil }
        let versionFolder = directory.appendingPathComponent(id).appendingPathComponent(record.version).standardizedFileURL.path + "/"
        let command = URL(fileURLWithPath: record.command).standardizedFileURL
        guard command.path.hasPrefix(versionFolder), FileManager.default.isExecutableFile(atPath: command.path) else { return nil }
        return command
    }

    public func records() -> [AgentInstallRecord] {
        let ids = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return ids.sorted().compactMap { Self.record(id: $0, directory: directory) }
    }

    public func isBusy(_ id: String) -> Bool { busy.contains(id) }

    // MARK: Install & remove

    /// Installs a pinned binary archive, replacing a previous install only after the new one passes `--version`.
    @discardableResult
    public func install(id: String, name: String, version: String, binary: AgentCatalogBinary,
                        checkEnvironment: [String: String] = [:]) async throws -> AgentInstallRecord {
        guard Self.isSafeID(id), Self.isSafeVersion(version) else { throw AgentInstallFailure.notInstallable(name) }
        guard busy.insert(id).inserted else { throw AgentInstallFailure.busy(id) }
        defer { busy.remove(id) }

        let folder = directory.appendingPathComponent(id, isDirectory: true)
        let staging = folder.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw AgentInstallFailure.storage(error.localizedDescription) }
        defer { try? FileManager.default.removeItem(at: staging) }

        let checksum = try await installBinary(binary, into: staging, scratch: folder)
        let stagedCommand = try command(binary.cmd, in: staging)
        let confirmed = try await checkVersion(stagedCommand, version: version, staging: staging, scratch: folder, environment: checkEnvironment)

        let final = folder.appendingPathComponent(version, isDirectory: true)
        let aside = folder.appendingPathComponent(".previous-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        let hadFinal = manager.fileExists(atPath: final.path)
        do {
            if hadFinal { try manager.moveItem(at: final, to: aside) }
            try manager.moveItem(at: staging, to: final)
        } catch {
            if hadFinal, !manager.fileExists(atPath: final.path) { try? manager.moveItem(at: aside, to: final) }
            throw AgentInstallFailure.storage(error.localizedDescription)
        }
        let commandPath = final.appendingPathComponent(String(stagedCommand.path.dropFirst(staging.path.count + 1))).path
        let record = AgentInstallRecord(id: id, name: name, version: version, distribution: .binary, source: binary.archive.absoluteString,
                                        command: commandPath, args: binary.args, env: binary.env, checksum: checksum,
                                        installedAt: Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down)),
                                        versionConfirmed: confirmed)
        do { try write(record, folder: folder) }
        catch {
            try? manager.removeItem(at: final)
            if hadFinal { try? manager.moveItem(at: aside, to: final) }
            throw AgentInstallFailure.storage(error.localizedDescription)
        }
        for entry in (try? manager.contentsOfDirectory(atPath: folder.path)) ?? [] where entry != version && entry != Self.recordName {
            try? manager.removeItem(at: folder.appendingPathComponent(entry))
        }
        return record
    }

    /// Removes the agent's folder (record first, so a partial removal never leaves a record pointing at missing files).
    public func remove(_ id: String) throws {
        guard Self.isSafeID(id), Self.record(id: id, directory: directory) != nil else { throw AgentInstallFailure.notInstalled(id) }
        guard !busy.contains(id) else { throw AgentInstallFailure.busy(id) }
        let folder = directory.appendingPathComponent(id, isDirectory: true)
        do {
            try FileManager.default.removeItem(at: folder.appendingPathComponent(Self.recordName))
            try FileManager.default.removeItem(at: folder)
        } catch { throw AgentInstallFailure.storage(error.localizedDescription) }
    }

    func write(_ record: AgentInstallRecord, folder: URL) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(record).write(to: folder.appendingPathComponent(Self.recordName), options: .atomic)
    }

    // MARK: Binary archive

    func installBinary(_ binary: AgentCatalogBinary, into staging: URL, scratch: URL) async throws -> AgentInstallRecord.Checksum {
        let download = scratch.appendingPathComponent(".download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: download) }
        let digest = try await fetch(binary.archive, to: download)
        if let expected = binary.sha256, expected != digest { throw AgentInstallFailure.checksumMismatch }
        let name = binary.archive.lastPathComponent.lowercased()
        if [".zip", ".tar.gz", ".tgz", ".tar.bz2", ".tbz2", ".tar"].contains(where: name.hasSuffix) {
            try await extract(download, into: staging)
            try validateTree(staging)
        } else {
            let target = staging.appendingPathComponent((binary.cmd as NSString).lastPathComponent)
            do {
                try FileManager.default.moveItem(at: download, to: target)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: target.path)
            } catch { throw AgentInstallFailure.storage(error.localizedDescription) }
        }
        return binary.sha256 == nil ? .unverified : .verified
    }

    func fetch(_ url: URL, to file: URL) async throws -> String {
        guard url.scheme?.lowercased() == "https" else { throw AgentInstallFailure.download("not https") }
        let bytes: URLSession.AsyncBytes, response: URLResponse
        do { (bytes, response) = try await session.bytes(from: url) }
        catch { throw AgentInstallFailure.download(error.localizedDescription) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw AgentInstallFailure.download("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        if http.expectedContentLength > limits.download { throw AgentInstallFailure.tooLarge }
        guard FileManager.default.createFile(atPath: file.path, contents: nil), let handle = try? FileHandle(forWritingTo: file) else {
            throw AgentInstallFailure.storage(file.path)
        }
        defer { try? handle.close() }
        var hasher = SHA256(), buffer = Data(), total: Int64 = 0
        buffer.reserveCapacity(1 << 16)
        do {
            for try await byte in bytes {
                buffer.append(byte)
                if buffer.count == 1 << 16 {
                    total += Int64(buffer.count)
                    if total > limits.download { throw AgentInstallFailure.tooLarge }
                    hasher.update(data: buffer); try handle.write(contentsOf: buffer); buffer.removeAll(keepingCapacity: true)
                }
            }
            total += Int64(buffer.count)
            if total > limits.download { throw AgentInstallFailure.tooLarge }
            hasher.update(data: buffer); try handle.write(contentsOf: buffer)
        } catch let failure as AgentInstallFailure { throw failure }
        catch { throw AgentInstallFailure.download(error.localizedDescription) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func extract(_ archive: URL, into staging: URL) async throws {
        let listing = try await AgentCatalogProcess.run(URL(fileURLWithPath: "/usr/bin/tar"), ["-tf", archive.path],
                                                        environment: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"], directory: staging,
                                                        timeout: 120, scratch: staging.deletingLastPathComponent())
        guard listing.status == 0 else { throw AgentInstallFailure.extraction(listing.tail) }
        let members = listing.output.split(whereSeparator: \.isNewline)
        guard members.count <= limits.files else { throw AgentInstallFailure.unsafeArchive("too many files") }
        for member in members {
            let path = String(member)
            if path.hasPrefix("/") || path.split(separator: "/").contains("..") { throw AgentInstallFailure.unsafeArchive(path) }
        }
        let blocks = String(max(limits.extracted / 512, 1))
        let result = try await AgentCatalogProcess.run(
            URL(fileURLWithPath: "/bin/sh"),
            ["-c", "ulimit -f \"$1\" && shift && exec /usr/bin/tar \"$@\"", "sh", blocks, "-xf", archive.path, "-C", staging.path, "-o"],
            environment: ["PATH": "/usr/bin:/bin", "LC_ALL": "C"], directory: staging, timeout: 600, scratch: staging.deletingLastPathComponent())
        guard result.status == 0 else { throw AgentInstallFailure.extraction(result.tail) }
    }

    func validateTree(_ root: URL) throws {
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey]) else {
            throw AgentInstallFailure.extraction("unreadable")
        }
        var total: Int64 = 0, count = 0
        for case let url as URL in walker {
            count += 1
            if count > limits.files { throw AgentInstallFailure.unsafeArchive("too many files") }
            let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .isDirectoryKey, .fileSizeKey])
            let relative = String(url.path.dropFirst(root.path.count))
            if values?.isSymbolicLink == true {
                guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: url.path), !destination.hasPrefix("/") else {
                    throw AgentInstallFailure.unsafeArchive("link \(relative)")
                }
                let resolved = url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(destination).standardizedFileURL.path
                guard resolved == base || resolved.hasPrefix(base + "/") else { throw AgentInstallFailure.unsafeArchive("link \(relative)") }
                continue
            }
            if values?.isDirectory == true { continue }
            guard values?.isRegularFile == true else { throw AgentInstallFailure.unsafeArchive("special file \(relative)") }
            total += Int64(values?.fileSize ?? 0)
            if total > limits.extracted { throw AgentInstallFailure.tooLarge }
        }
    }

    func command(_ relative: String, in root: URL) throws -> URL {
        guard Self.isSafeRelativePath(relative) else { throw AgentInstallFailure.commandMissing(relative) }
        let url = root.appendingPathComponent(relative).standardizedFileURL
        let base = root.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        var directory: ObjCBool = false
        guard resolved.path.hasPrefix(base), FileManager.default.fileExists(atPath: resolved.path, isDirectory: &directory), !directory.boolValue else {
            throw AgentInstallFailure.commandMissing(relative)
        }
        if !FileManager.default.isExecutableFile(atPath: resolved.path) {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: resolved.path)
        }
        return url
    }

    func checkVersion(_ command: URL, version: String, staging: URL, scratch: URL, environment extra: [String: String]) async throws -> Bool {
        let home = scratch.appendingPathComponent(".check-home-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: home) }
        var environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "HOME": home.path,
                           "TMPDIR": home.path, "LANG": "en_US.UTF-8", "NO_COLOR": "1"]
        environment.merge(extra.mapValues { $0.replacingOccurrences(of: "$CHECK_HOME", with: home.path) }) { _, new in new }
        let result: AgentCatalogProcess.Result
        do {
            result = try await AgentCatalogProcess.run(command, ["--version"], environment: environment, directory: staging,
                                                       timeout: limits.versionTimeout, scratch: scratch)
        } catch AgentCatalogProcess.Failure.timedOut { throw AgentInstallFailure.versionCheck("timed out") }
        catch { throw AgentInstallFailure.versionCheck(error.localizedDescription) }
        guard result.status == 0 else { throw AgentInstallFailure.versionCheck("exit \(result.status): \(result.tail)") }
        return result.output.contains(version)
    }
}

/// Runs a short-lived tool with a deadline, its output in a file (no pipe a surviving child could hold open).
public enum AgentCatalogProcess {
    public enum Failure: Error { case launch(String), timedOut }
    public struct Result: Sendable {
        public let status: Int32
        /// Standard output and standard error together, the last 256 KiB.
        public let output: String
        var tail: String {
            output.split(whereSeparator: \.isNewline).suffix(4).joined(separator: " ").trimmingCharacters(in: .whitespaces).prefix(400).description
        }
    }

    public static func run(_ executable: URL, _ arguments: [String], environment: [String: String], directory: URL,
                           timeout: TimeInterval, scratch: URL) async throws -> Result {
        let log = scratch.appendingPathComponent(".log-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: log.path, contents: nil), let handle = try? FileHandle(forWritingTo: log) else {
            throw Failure.launch(log.path)
        }
        defer { try? handle.close(); try? FileManager.default.removeItem(at: log) }
        let child = Process()
        child.executableURL = executable; child.arguments = arguments; child.environment = environment
        child.currentDirectoryURL = directory
        child.standardInput = FileHandle.nullDevice; child.standardOutput = handle; child.standardError = handle
        do { try child.run() } catch { throw Failure.launch(error.localizedDescription) }
        let deadline = Date().addingTimeInterval(timeout)
        var expired = false
        while child.isRunning {
            if Date() > deadline || Task.isCancelled {
                expired = true; child.terminate()
                try? await Task.sleep(for: .milliseconds(500))
                if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        while child.isRunning { try? await Task.sleep(for: .milliseconds(10)) }
        if expired { throw Failure.timedOut }
        let data = (try? Data(contentsOf: log)) ?? Data()
        return Result(status: child.terminationStatus, output: String(decoding: data.suffix(256 * 1024), as: UTF8.self))
    }
}
