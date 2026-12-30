import AppKit
import Foundation
import SwitchboardShared

public enum BridgeTerminalApp: String, CaseIterable, Sendable {
    case terminal = "com.apple.Terminal"
    case iterm = "com.googlecode.iterm2"
    case ghostty = "com.mitchellh.ghostty"
    case warp = "dev.warp.Warp-Stable"

    public var bundleIdentifier: String { rawValue }
    /// Product names are the same in every language.
    public var name: String {
        switch self {
        case .terminal: "Terminal"
        case .iterm: "iTerm2"
        case .ghostty: "Ghostty"
        case .warp: "Warp"
        }
    }
}

public enum SSHTerminalError: Error, Equatable, Sendable {
    /// A value that could change the command.
    case invalidTarget
    /// The Mac Studio did not send a usable key, so its identity cannot be checked.
    case noHostKey
}

public enum SSHTerminalResult: Equatable, Sendable {
    case opened, appNotFound
    case sshFailed(DirectSSHPreflightStatus)
    case denied
}

public struct SSHProcessResult: Equatable, Sendable {
    public var exitCode: Int32
    public var errorText: String
    public var isTimedOut: Bool
    public init(exitCode: Int32, errorText: String = "", isTimedOut: Bool = false) {
        self.exitCode = exitCode; self.errorText = errorText; self.isTimedOut = isTimedOut
    }
}

/// Opens a terminal of this Mac with an SSH session in a folder of the Mac Studio. It sends no Apple events, so macOS asks for no Automation access.
public struct SSHTerminalLauncher: Sendable {
    /// Everything that leaves this process; tests replace it.
    public struct System: Sendable {
        public var applicationURL: @Sendable (_ bundleIdentifier: String) -> URL?
        /// Opens a file with an app.
        public var openFile: @Sendable (_ file: URL, _ application: URL) async -> Bool
        public var run: @Sendable (_ executable: String, _ arguments: [String], _ timeout: Duration) async -> SSHProcessResult

        public init(applicationURL: @escaping @Sendable (String) -> URL?, openFile: @escaping @Sendable (URL, URL) async -> Bool,
                    run: @escaping @Sendable (String, [String], Duration) async -> SSHProcessResult) {
            self.applicationURL = applicationURL; self.openFile = openFile; self.run = run
        }

        public static let live = Self(
            applicationURL: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) },
            openFile: { file, application in
                (try? await NSWorkspace.shared.open([file], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration())) != nil
            },
            run: SSHTerminalLauncher.runProcess)
    }

    public static let defaultKnownHosts = URL.applicationSupportDirectory.appending(path: "SwitchboardBridge/known_hosts")
    private static let launchTimeout: Duration = .seconds(10)

    private let knownHosts: URL
    private let scripts: URL
    private let system: System

    /// `scripts` holds each start script until the terminal runs it.
    public init(knownHosts: URL = defaultKnownHosts, scripts: URL = FileManager.default.temporaryDirectory.appending(path: "SwitchboardBridge"), system: System = .live) {
        self.knownHosts = knownHosts; self.scripts = scripts; self.system = system
    }

    public var installed: [BridgeTerminalApp] { BridgeTerminalApp.allCases.filter { system.applicationURL($0.bundleIdentifier) != nil } }

    public func open(_ target: DirectBridgeTerminalTarget, in terminal: BridgeTerminalApp, preflightTimeout: Duration = .seconds(10)) async -> SSHTerminalResult {
        guard let application = system.applicationURL(terminal.bundleIdentifier) else { return .appNotFound }
        let text: String
        do { text = try script(target) } catch { return .denied }
        let status = await preflight(target.ssh, timeout: preflightTimeout)
        guard status == .ok else { return .sshFailed(status) }

        let file = scripts.appending(path: "switchboard-\(UUID().uuidString).command")
        do { try Self.write(text, to: file, permissions: 0o700) } catch { return .sshFailed(.error) }
        let isOpened = terminal == .ghostty
            ? await system.run("/usr/bin/open", ["-na", application.path, "--args", "-e", "/bin/sh", file.path], Self.launchTimeout).exitCode == 0
            : await system.openFile(file, application)
        // A terminal that started removes the script itself.
        if !isOpened { try? FileManager.default.removeItem(at: file) }
        return isOpened ? .opened : .appNotFound
    }

    /// Whether SSH signs in without a question.
    public func preflight(_ ssh: DirectSSHTarget, timeout: Duration = .seconds(10)) async -> DirectSSHPreflightStatus {
        let options: [String]
        do {
            try writeKnownHosts(ssh)
            options = try sshOptions(ssh)
        } catch { return error as? SSHTerminalError == .noHostKey ? .hostKeyUnknown : .error }
        let seconds = max(1, timeout.components.seconds)
        let result = await system.run("/usr/bin/ssh", options + ["-T", "-o", "BatchMode=yes", "-o", "ConnectTimeout=\(seconds)", "-l", ssh.user, "--", ssh.host, "true"], timeout)
        return Self.status(result)
    }

    static func status(_ result: SSHProcessResult) -> DirectSSHPreflightStatus {
        if result.isTimedOut { return .timeout }
        if result.exitCode == 0 { return .ok }
        let text = result.errorText.lowercased()
        func has(_ parts: String...) -> Bool { parts.contains(where: text.contains) }
        if has("host key verification failed", "remote host identification has changed", "host key is known") { return .hostKeyUnknown }
        if has("permission denied", "too many authentication failures") { return .authFailed }
        if has("connection refused") { return .connectionRefused }
        if has("timed out") { return .timeout }
        return .error
    }

    // MARK: command

    static func isValid(_ ssh: DirectSSHTarget) -> Bool {
        let hostCharacters = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._:".utf8
        return !ssh.host.isEmpty && !ssh.host.hasPrefix("-") && ssh.host.utf8.allSatisfy(hostCharacters.contains)
            && !ssh.user.isEmpty && !ssh.user.hasPrefix("-") && !DirectRemoteProtocol.hasControlCharacters(ssh.user)
            && !DirectRemoteProtocol.hasControlCharacters(ssh.hostPublicKey ?? "")
    }

    /// Runs in the login shell of the Mac Studio, which may be fish: between the single quotes there is no quote and no backslash,
    /// so every shell passes the text on to `/bin/sh` unchanged.
    static func remoteCommand(cwd: String, command: String? = nil) throws(SSHTerminalError) -> String {
        guard cwd.hasPrefix("/"), !DirectRemoteProtocol.hasControlCharacters(cwd) else { throw .invalidTarget }
        if let command {
            guard DirectRemoteProtocol.isTerminalCommand(command) else { throw .invalidTarget }
            return #"/bin/sh -c 'eval "$(printf %s "# + Data(prefillScript(cwd: cwd, command: command).utf8).base64EncodedString() + #" | base64 -d)"'"#
        }
        return #"/bin/sh -c 'cd -- "$(printf %s "# + Data(cwd.utf8).base64EncodedString() + #" | base64 -d)" && exec "${SHELL:-/bin/zsh}" -l'"#
    }

    /// Leaves the command at the prompt of zsh. Other shells cannot be prefilled, so they show it above the prompt.
    private static func prefillScript(cwd: String, command: String) -> String {
        // `mkdir` fails if the folder exists, so nobody else can prepare it in the shared `/tmp`.
        let directory = "/tmp/" + TerminalPrefill.folderPrefix + UUID().uuidString
        let files = TerminalPrefill.files(command: command, folder: cwd, shell: "/bin/zsh", directory: directory)
            .map { " && printf %s \(Data($0.contents.utf8).base64EncodedString()) | base64 -d > \(quoted($0.path))" }.joined()
        return """
        cd -- \(quoted(cwd)) || exit
        case "${SHELL:-/bin/zsh}" in */zsh)
          if (umask 077 && mkdir \(directory) \(directory)/zdot\(files)); then exec /bin/zsh -f \(directory)/\(TerminalPrefill.launcherName); fi
        esac
        printf '%s\\n' \(quoted(command))
        exec "${SHELL:-/bin/zsh}" -l
        """
    }

    /// Trusts only the key that came over the paired connection. `HostKeyAlias` keeps a `Host` block in the user's SSH settings from
    /// changing the name of the entry, and a shared connection would skip the check.
    func sshOptions(_ ssh: DirectSSHTarget) throws(SSHTerminalError) -> [String] {
        let path = knownHosts.path
        guard Self.isValid(ssh), !DirectRemoteProtocol.hasControlCharacters(path), !path.contains(where: { "\"\\$".contains($0) }) else { throw .invalidTarget }
        // SSH splits the value at spaces outside double quotes and expands `%`.
        let value = "\"" + path.replacingOccurrences(of: "%", with: "%%") + "\""
        return ["UserKnownHostsFile=\(value)", "GlobalKnownHostsFile=/dev/null", "StrictHostKeyChecking=yes", "HostKeyAlias=\(ssh.host.lowercased())", "ControlPath=none"]
            .flatMap { ["-o", $0] }
    }

    func script(_ target: DirectBridgeTerminalTarget) throws(SSHTerminalError) -> String {
        let arguments = try sshOptions(target.ssh) + ["-t", "-l", target.ssh.user, "--", target.ssh.host, Self.remoteCommand(cwd: target.cwd, command: target.command)]
        return """
        #!/bin/sh
        rm -f -- "$0"
        exec /usr/bin/ssh \(arguments.map(Self.quoted).joined(separator: " "))

        """
    }
    private static func quoted(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'" }

    // MARK: files

    /// The bridge has one pairing, so the file has one entry.
    func writeKnownHosts(_ ssh: DirectSSHTarget) throws {
        guard Self.isValid(ssh) else { throw SSHTerminalError.invalidTarget }
        let fields = (ssh.hostPublicKey ?? "").split(separator: " ")
        guard fields.count >= 2, Self.isKey(fields[1], type: fields[0]) else { throw SSHTerminalError.noHostKey }
        let temporary = knownHosts.deletingLastPathComponent().appending(path: ".known_hosts.\(UUID().uuidString)")
        try Self.write("\(ssh.host.lowercased()) \(fields[0]) \(fields[1])\n", to: temporary, permissions: 0o600)
        guard rename(temporary.path, knownHosts.path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(at: temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// The key data starts with the length and the name of its type.
    private static func isKey(_ base64: Substring, type: Substring) -> Bool {
        guard let data = Data(base64Encoded: String(base64)), !type.isEmpty else { return false }
        let length = withUnsafeBytes(of: UInt32(type.utf8.count).bigEndian) { Data($0) }
        return data.count > length.count + type.utf8.count && data.starts(with: length + Data(type.utf8))
    }

    /// Creates a new file in a folder that only this user can open.
    private static func write(_ text: String, to file: URL, permissions: mode_t) throws {
        let folder = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard chmod(folder.path, 0o700) == 0 else { throw POSIXError(.EPERM) }
        let descriptor = Darwin.open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, permissions)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // The process mask may have removed bits.
        guard fchmod(descriptor, permissions) == 0 else { throw POSIXError(.EPERM) }
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    /// Error output goes to a file: a pipe would stay open while a helper that SSH started still lives.
    private static func runProcess(_ executable: String, _ arguments: [String], _ timeout: Duration) async -> SSHProcessResult {
        let log = FileManager.default.temporaryDirectory.appending(path: "switchboard-bridge-\(UUID().uuidString).log")
        defer { try? FileManager.default.removeItem(at: log) }
        guard FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              let output = try? FileHandle(forWritingTo: log) else { return SSHProcessResult(exitCode: -1) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = output
        let (ends, continuation) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { _ in continuation.finish() }
        do { try process.run() } catch { return SSHProcessResult(exitCode: -1, errorText: error.localizedDescription) }
        let timer = Task {
            guard (try? await Task.sleep(for: timeout)) != nil else { return false }
            process.terminate()
            return true
        }
        for await _ in ends {}
        // The caller may be cancelled before the process ends.
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        timer.cancel()
        let isTimedOut = await timer.value && process.terminationReason == .uncaughtSignal
        let text = (try? Data(contentsOf: log)).map { String(decoding: $0.prefix(16 * 1024), as: UTF8.self) } ?? ""
        return SSHProcessResult(exitCode: process.terminationStatus, errorText: text, isTimedOut: isTimedOut)
    }
}
