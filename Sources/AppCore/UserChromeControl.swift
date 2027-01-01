import Foundation
import Darwin
import CryptoKit
import AgentContract
import os

/// App-side authority for the regular-Chrome extension. Never exports the control secret to an agent.
public actor UserChromeControl {
    public static let shared = UserChromeControl()
    public static let extensionID = "hbhjeiejjmgpjhmmjifnpkdoeehojkmj"
    public static let hostName = AppIdentity.nativeMessagingHost
    public static var directory: URL { Locations.root.appendingPathComponent("user-chrome") }
    public static var extensionDirectory: URL { directory.appendingPathComponent("extension") }
    /// The extension runtime was installed from the app's settings (its control token exists). Pairing is not checked.
    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: directory.appendingPathComponent("control-token").path) }
    private let root: URL
    private let nativeHostsDirectory: URL?
    private var coordinator: Process?
    private static let logger = Logger(subsystem: AppIdentity.logSubsystem, category: "browser")
    private let log: @Sendable (String) -> Void
    public init(root: URL = UserChromeControl.directory) {
        self.init(root: root, nativeHostsDirectory: nil) { Self.logger.notice("\($0, privacy: .public)") }
    }
    init(root: URL, nativeHostsDirectory: URL? = nil, log: @escaping @Sendable (String) -> Void) {
        self.root = root; self.nativeHostsDirectory = nativeHostsDirectory; self.log = log
    }

    public struct Profile: Decodable, Identifiable, Sendable {
        public let id: String
        public let name: String?
        public let connected: Bool
        public let paired: Bool
    }
    public struct Status: Decodable, Sendable {
        public let profiles: [Profile]
        public let enabled: Bool
        public let selectedProfileId: String?
    }
    public struct ManagedTab: Decodable, Identifiable, Equatable, Sendable {
        public let leaseId: String
        public let chatId: String
        public let tabId: Int
        public let title: String?
        public let profileName: String?
        public let operation: String?

        public var id: String { leaseId }
    }

    /// Reads the running coordinator only. An idle app has no reason to start Chrome control.
    public func managedTabs() async throws -> [ManagedTab] {
        guard hasControlToken, hasSocket else { return [] }
        struct Inventory: Decodable { let leases: [ManagedTab] }
        return try JSONDecoder().decode(Inventory.self, from: await controlRequest("list-leases")).leases
    }

    /// A lease ID names one tab acquisition, even if the same tab is later acquired again.
    public func releaseManagedTab(_ id: String) async throws {
        struct Release: Decodable { let released: Bool; let closed: Bool }
        let result = try JSONDecoder().decode(Release.self, from: await controlRequest(
            "release-lease", fields: ["leaseId": id], timeout: 58))
        guard result.released, !result.closed else {
            throw failure("Не удалось подтвердить освобождение вкладки.", "Could not confirm that control of the tab ended.")
        }
    }

    /// Asks a running coordinator to stop if no active tab leases remain; safe no-op when already stopped or busy.
    public func shutdownIfIdle() async {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("coordinator.sock").path) else { return }
        // Local Unix-socket IPC responds in <5 ms when healthy; cap quit stall if the coordinator is wedged.
        let acknowledged = (try? await controlRequest("shutdown-if-idle", timeout: 0.4)) != nil
        log("coordinator_shutdown_requested acknowledged=\(acknowledged)")
        coordinator = nil
    }

    public func install(resources: URL) async throws {
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("runtime/server.py").path),
           (try? await rawStatus()) != nil {
            _ = try await controlRequest("shutdown-if-idle")
            var stopped = false
            for _ in 0..<30 {
                try await Task.sleep(for: .milliseconds(100))
                if (try? await rawStatus()) == nil { stopped = true; break }
            }
            guard stopped else { throw failure("Помощник ещё завершает работу. Обновление не выполнено.", "The helper is still stopping. The update was not applied.") }
            coordinator = nil
        }
        let fm = FileManager.default, root = self.root
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for (source, target) in [("UserChromeRuntime", "runtime"), ("UserChromeExtension", "extension")] {
            let from = resources.appendingPathComponent(source), to = root.appendingPathComponent(target)
            guard fm.fileExists(atPath: from.path) else { throw failure("Компонент расширения отсутствует в сборке.", "The extension component is missing from this build.") }
            let stage = root.appendingPathComponent(target + ".install-" + UUID().uuidString)
            try fm.copyItem(at: from, to: stage)
            if fm.fileExists(atPath: to.path) { _ = try fm.replaceItemAt(to, withItemAt: stage) }
            else { try fm.moveItem(at: stage, to: to) }
        }
        let token = root.appendingPathComponent("control-token")
        if !fm.fileExists(atPath: token.path) {
            try Data((UUID().uuidString + UUID().uuidString).utf8).write(to: token, options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: token.path)
        }
        func quoted(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let launcher = root.appendingPathComponent("native-host")
        let args = ["/usr/bin/python3", "-B", root.appendingPathComponent("runtime/server.py").path,
                    "native", "--state-dir", root.path, "--extension-id", Self.extensionID]
        try Data(("#!/bin/sh\nexec " + args.map(quoted).joined(separator: " ") + " \"$@\"\n").utf8).write(to: launcher, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let hosts = nativeHostsDirectory ?? fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Google/Chrome/NativeMessagingHosts")
        try fm.createDirectory(at: hosts, withIntermediateDirectories: true)
        let manifest: [String: Any] = ["name": Self.hostName, "description": "Switchboard Browser", "path": launcher.path,
                                       "type": "stdio", "allowed_origins": ["chrome-extension://" + Self.extensionID + "/"]]
        try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
            .write(to: hosts.appendingPathComponent(Self.hostName + ".json"), options: .atomic)
    }

    /// Syncs bundled runtime and extension files into `root` when already installed and out of date.
    @discardableResult
    public func syncInstalledComponentsIfNeeded(resources: URL) async throws -> Bool {
        guard hasControlToken else { return false }
        let pairs = [("UserChromeRuntime", "runtime"), ("UserChromeExtension", "extension")]
        let fm = FileManager.default
        guard pairs.allSatisfy({ fm.fileExists(atPath: resources.appendingPathComponent($0.0).path) }) else { return false }
        let upToDate = pairs.allSatisfy { source, target in
            Self.directoryContentsMatch(resources.appendingPathComponent(source), root.appendingPathComponent(target))
        }
        guard !upToDate else { return false }
        try await install(resources: resources)
        log("components_auto_synced")
        return true
    }

    private static func directoryContentsMatch(_ left: URL, _ right: URL) -> Bool {
        guard let leftFiles = regularFiles(in: left), let rightFiles = regularFiles(in: right),
              leftFiles.count == rightFiles.count else { return false }
        for (rel, leftURL) in leftFiles {
            guard let rightURL = rightFiles[rel],
                  let leftData = try? Data(contentsOf: leftURL),
                  let rightData = try? Data(contentsOf: rightURL),
                  leftData == rightData else { return false }
        }
        return true
    }

    private static func regularFiles(in root: URL) -> [String: URL]? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue,
              let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                                             options: [.skipsHiddenFiles]) else { return nil }
        let base = root.standardizedFileURL.path + "/"
        var out: [String: URL] = [:]
        for case let url as URL in enumerator {
            if url.lastPathComponent == "__pycache__" { enumerator.skipDescendants(); continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey]),
                  values.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            guard path.hasPrefix(base) else { continue }
            out[String(path.dropFirst(base.count))] = url
        }
        return out
    }

    /// Starts the coordinator at app launch when Chrome control is on and a profile is paired, so the extension
    /// reconnects without waiting for a chat. When `resources` is provided, also syncs bundled components if needed.
    /// Returns false when there is nothing to start.
    @discardableResult
    public func startIfConfigured(resources: URL? = nil) async throws -> Bool {
        if let resources {
            do { _ = try await syncInstalledComponentsIfNeeded(resources: resources) }
            catch { log("components_auto_sync_failed error=\(error.localizedDescription)") }
        }
        guard hasControlToken,
              let data = try? Data(contentsOf: root.appendingPathComponent("state.json")),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["enabled"] as? Bool == true,
              let profiles = object["profiles"] as? [String: Any], !profiles.isEmpty else { return false }
        try await ensureStarted()
        return true
    }

    public func status() async throws -> Status {
        try await ensureStarted()
    }
    public func selectProfile(_ id: String) async throws {
        _ = try await ensureStarted()
        _ = try await controlRequest("select-profile", fields: ["profileId": id])
    }
    /// Resolves metadata only. Pairing still requires explicit confirmation and revalidates the code.
    public func resolvePairingCode(_ code: String) async throws -> Profile {
        _ = try await ensureStarted()
        return try JSONDecoder().decode(Profile.self, from: await controlRequest(
            "resolve-pairing-code", fields: ["code": code]))
    }
    public func pair(profile: String, code: String) async throws {
        _ = try await ensureStarted()
        _ = try await controlRequest("pair", fields: ["profileId": profile, "code": code])
    }
    public func setEnabled(_ enabled: Bool) async throws {
        guard hasControlToken else { return }
        _ = try await ensureStarted()
        _ = try await controlRequest("set-enabled", fields: ["enabled": enabled])
    }
    public func revoke(chat: String) async throws {
        guard hasControlToken else { return }
        // Avoid booting the coordinator daemon when no coordinator is running and no persisted grant exists for this chat.
        if !hasSocket, !hasPersistedGrant(chat: chat) { return }
        _ = try await ensureStarted()
        _ = try await controlRequest("revoke", fields: ["chatId": chat])
    }

    public func grant(chat: String, projectRoot: String, allowed: Bool) async throws -> AgentUserChromeGrant? {
        guard hasControlToken else { return nil }
        guard allowed else { try await revoke(chat: chat); return nil }
        let current = try await ensureStarted()
        guard current.enabled, let profileID = current.selectedProfileId,
              current.profiles.contains(where: { $0.id == profileID && $0.paired }) else { return nil }
        struct Grant: Decodable { let capability: String; let profileId: String; let chatId: String }
        let result = try JSONDecoder().decode(Grant.self, from: await controlRequest(
            "grant", fields: ["chatId": chat, "profileId": profileID, "projectRoot": projectRoot, "ttl": 3600]))
        guard result.chatId == chat, result.profileId == profileID else { throw failure("Получен неверный доступ к Chrome.", "Invalid Chrome grant received.") }
        let grants = root.appendingPathComponent("client-grants")
        try FileManager.default.createDirectory(at: grants, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let digest = SHA256.hash(data: Data(result.capability.utf8)).map { String(format: "%02x", $0) }.joined()
        let file = grants.appendingPathComponent(digest + ".token")
        try Data(result.capability.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return AgentUserChromeGrant(chatID: chat, profileID: profileID, stateDirectory: root, capabilityFile: file)
    }

    private var hasControlToken: Bool {
        FileManager.default.fileExists(atPath: root.appendingPathComponent("control-token").path)
    }
    private var socketURL: URL { root.appendingPathComponent("coordinator.sock") }
    private var hasSocket: Bool { FileManager.default.fileExists(atPath: socketURL.path) }

    /// Checks whether `state.json` still holds a grant for `chat` when the coordinator is stopped.
    private func hasPersistedGrant(chat: String) -> Bool {
        let stateURL = root.appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: stateURL),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let grants = object["grants"] as? [String: Any] else { return false }
        return grants[chat] != nil
    }

    private func rawStatus(timeout: TimeInterval = 10) async throws -> Status {
        let data = try await sendFrame(["type": "status"], timeout: timeout)
        return try JSONDecoder().decode(Status.self, from: data)
    }

    private func controlRequest(_ command: String, fields: [String: Any] = [:], timeout: TimeInterval = 10) async throws -> Data {
        let tokenURL = root.appendingPathComponent("control-token")
        guard let rawToken = try? String(contentsOf: tokenURL, encoding: .utf8) else {
            throw failure("Команда расширения не подтверждена. Проверь подключение в настройках.", "The extension command was not confirmed. Check the connection in settings.")
        }
        var payload = fields
        payload["type"] = "control"
        payload["controlToken"] = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        payload["command"] = command
        return try await sendFrame(payload, timeout: timeout)
    }

    @discardableResult
    private func ensureStarted() async throws -> Status {
        let script = root.appendingPathComponent("runtime/server.py")
        guard FileManager.default.fileExists(atPath: script.path) else { throw failure("Сначала установи расширение в настройках браузера.", "Install the extension in browser settings first.") }
        if let current = try? await rawStatus() { return current }
        if let running = coordinator, running.isRunning {
            // Another caller (the launch in `startIfConfigured`) has just started it: wait for that start.
            let deadline = ContinuousClock.now + .seconds(2)
            while running.isRunning, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(100))
                if let current = try? await rawStatus(timeout: 1) { return current }
            }
            throw failure("Соединение с расширением ещё не готово.", "The extension connection is not ready yet.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", script.path, "serve", "--state-dir", root.path, "--extension-id", Self.extensionID]
        process.standardInput = FileHandle.nullDevice; process.standardOutput = FileHandle.nullDevice
        let errors = Pipe(), log = self.log
        process.standardError = errors
        process.terminationHandler = { log("coordinator_exited pid=\($0.processIdentifier) status=\($0.terminationStatus)") }
        try process.run(); coordinator = process
        log("coordinator_launched pid=\(process.processIdentifier)")
        Self.forwardLog(from: errors.fileHandleForReading, to: log)
        // Only establish the channel. No browser action is retried.
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(100))
            if let current = try? await rawStatus() { return current }
            guard process.isRunning else { break }
        }
        throw failure("Не удалось запустить соединение с расширением.", "Could not start the extension connection.")
    }

    /// Reads until the coordinator closes its end, off the actor and the cooperative thread pool.
    nonisolated static func forwardLog(from handle: FileHandle, to log: @escaping @Sendable (String) -> Void) {
        DispatchQueue.global(qos: .utility).async {
            defer { try? handle.close() }
            var buffer = JSONLineBuffer(maximumLineBytes: 64 * 1024)
            while true {
                let chunk = handle.availableData
                // The added line break completes a last line that the process did not finish.
                for line in buffer.append(chunk.isEmpty ? Data([10]) : chunk) {
                    if case .complete(let data) = line, let message = coordinatorLogMessage(data) { log(message) }
                }
                if chunk.isEmpty { return }
            }
        }
    }

    /// `event key=value ...` for a coordinator event with known fields only; any other line is passed on as bounded text.
    nonisolated static func coordinatorLogMessage(_ line: Data) -> String? {
        if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any], let event = object["event"] as? String {
            let fields = ["profileId", "profileName", "paired", "revision", "extensionVersion", "reason", "lastDisconnectReason",
                          "method", "profileDirectory", "launched",
                          "droppedLeases", "waitedMs", "connected"]
            return ([event] + fields.compactMap { key in
                guard let value = object[key] else { return nil }
                if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return "\(key)=\(number.boolValue)" }
                return "\(key)=\(value)"
            }).joined(separator: " ")
        }
        let text = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : "coordinator_stderr " + text.prefix(500)
    }

    /// Direct framed IPC over `coordinator.sock` (4-byte LE length + UTF-8 JSON), matching `UserChromeRuntime/server.py`.
    private func sendFrame(_ payload: [String: Any], timeout: TimeInterval = 10) async throws -> Data {
        let socketPath = socketURL.path
        let requestBytes = try JSONSerialization.data(withJSONObject: payload)
        return try await Task.detached {
            let responseBytes = try Self.roundtripUnixSocket(path: socketPath, payload: requestBytes, timeout: timeout)
            guard let envelope = try JSONSerialization.jsonObject(with: responseBytes) as? [String: Any] else {
                throw Self.mapErrorCode("")
            }
            if let error = envelope["error"] as? [String: Any] {
                throw Self.mapErrorCode(error["code"] as? String ?? "")
            }
            guard let result = envelope["result"] else { throw Self.mapErrorCode("") }
            return try JSONSerialization.data(withJSONObject: result)
        }.value
    }

    private static let maximumFrameBytes = 262_144

    nonisolated static func socketTimeout(_ timeout: TimeInterval) -> timeval {
        let clamped = max(0.05, timeout)
        let micros = Int64((clamped * 1_000_000).rounded(.up))
        return timeval(tv_sec: Int(micros / 1_000_000), tv_usec: __darwin_suseconds_t(micros % 1_000_000))
    }

    private nonisolated static func roundtripUnixSocket(path: String, payload: Data, timeout: TimeInterval) throws -> Data {
        guard payload.count > 0, payload.count <= maximumFrameBytes else { throw mapErrorCode("") }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw mapErrorCode("") }
        defer { Darwin.close(fd) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = Self.socketTimeout(timeout)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathUTF8 = Array(path.utf8)
        let maxPath = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathUTF8.count < maxPath else { throw mapErrorCode("") }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (index, byte) in pathUTF8.enumerated() { raw[index] = byte }
            raw[pathUTF8.count] = 0
        }
        let connected = withUnsafePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { throw mapErrorCode("") }

        var frame = Data(capacity: 4 + payload.count)
        var lengthLE = UInt32(payload.count).littleEndian
        withUnsafeBytes(of: &lengthLE) { frame.append(contentsOf: $0) }
        frame.append(payload)
        try writeAll(fd: fd, data: frame)

        let header = try readExact(fd: fd, count: 4)
        let size = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.load(as: UInt32.self))) }
        guard size > 0, size <= maximumFrameBytes else { throw mapErrorCode("") }
        return try readExact(fd: fd, count: size)
    }

    private nonisolated static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 { written += n }
                else if n < 0 && errno == EINTR { continue }
                else { throw mapErrorCode("") }
            }
        }
    }

    private nonisolated static func readExact(fd: Int32, count: Int) throws -> Data {
        var buffer = Data(count: count)
        try buffer.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < count {
                let n = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if n > 0 { offset += n }
                else if n < 0 && errno == EINTR { continue }
                else { throw mapErrorCode("") }
            }
        }
        return buffer
    }

    nonisolated static func mapErrorCode(_ code: String) -> ClientFailure {
        switch code {
        case "pairing_code_ambiguous":
            return ClientFailure(L10n.text("Несколько профилей показывают одинаковый код. Перезагрузи расширение в нужном Chrome и введи новый код.",
                                           "Several profiles show the same code. Reload the extension in the Chrome you want and enter its new code."))
        case "invalid_pairing_code", "pairing_code_mismatch":
            return ClientFailure(L10n.text("Код не найден. Открой расширение в нужном Chrome и скопируй текущий код.", "Code not found. Open the extension in the Chrome you want and copy its current code."))
        case "profile_not_paired":
            return ClientFailure(L10n.text("Сначала свяжи выбранный профиль.", "Pair the selected profile first."))
        case _ where code == "paired_profile_disconnected" || code.hasPrefix("paired_profile_disconnected:"):
            return ClientFailure(L10n.text("Связанный профиль Chrome не подключён. Открой Chrome с этим профилем, проверь, что расширение Switchboard включено на странице chrome://extensions, и нажми «Восстановить связь» в окне расширения.",
                                           "The paired Chrome profile is not connected. Open Chrome with that profile, check that the Switchboard extension is enabled at chrome://extensions, and click Reconnect in the extension popup."))
        case "coordinator_busy":
            return ClientFailure(L10n.text("Расширение занято. Останови управление вкладками перед обновлением.", "The extension is busy. Stop tab control before updating."))
        default:
            return ClientFailure(L10n.text("Команда расширения не подтверждена. Проверь подключение в настройках.", "The extension command was not confirmed. Check the connection in settings."))
        }
    }
    private func failure(_ ru: String, _ en: String) -> ClientFailure { ClientFailure(L10n.text(ru, en)) }
}
