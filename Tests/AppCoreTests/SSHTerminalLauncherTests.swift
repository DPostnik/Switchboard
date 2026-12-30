@testable import BridgeCore
import Foundation
import SwitchboardShared
import Testing
import TestSupport

@Suite struct SSHTerminalLauncherTests {
    /// Records what would leave the process.
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var runs: [[String]] = [], opened: [(file: URL, application: URL, text: String, mode: Int)] = []
        var commands: [[String]] { lock.withLock { runs } }
        var files: [(file: URL, application: URL, text: String, mode: Int)] { lock.withLock { opened } }
        func run(_ command: [String]) { lock.withLock { runs.append(command) } }
        func open(_ file: URL, _ application: URL) {
            let text = (try? String(contentsOf: file, encoding: .utf8)) ?? "", mode = SSHTerminalLauncherTests.mode(file)
            lock.withLock { opened.append((file, application, text, mode)) }
        }
    }
    /// A folder with a space, like the real one.
    private struct Rig: ~Copyable {
        let folder = FileManager.default.temporaryDirectory.appending(path: "SSH Launcher \(UUID().uuidString)"), calls = Calls()
        var knownHosts: URL { folder.appending(path: "Bridge Data/known_hosts") }
        var scripts: URL { folder.appending(path: "scripts") }
        deinit { try? FileManager.default.removeItem(at: folder) }

        func launcher(ssh: SSHProcessResult = SSHProcessResult(exitCode: 0), opens: Bool = true, installed: Set<BridgeTerminalApp> = Set(BridgeTerminalApp.allCases)) -> SSHTerminalLauncher {
            SSHTerminalLauncher(knownHosts: knownHosts, scripts: scripts, system: .init(
                applicationURL: { id in installed.contains { $0.bundleIdentifier == id } ? URL(fileURLWithPath: "/Applications/\(id).app") : nil },
                openFile: { [calls] file, application in calls.open(file, application); return opens },
                run: { [calls] executable, arguments, _ in
                    calls.run([executable] + arguments)
                    return executable == "/usr/bin/ssh" ? ssh : SSHProcessResult(exitCode: opens ? 0 : 1)
                }))
        }
    }
    private static func mode(_ file: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int) ?? 0
    }
    /// The public part of a throwaway key.
    private static let key = "ssh-ed25519 " + (Data([0, 0, 0, 11]) + Data("ssh-ed25519".utf8) + Data([0, 0, 0, 32]) + Data(repeating: 7, count: 32)).base64EncodedString()
    private static func ssh(host: String = "Studio.ts.net", user: String = "me", key: String? = key + " root@studio") -> DirectSSHTarget {
        DirectSSHTarget(host: host, user: user, hostPublicKey: key)
    }
    private static func target(_ cwd: String = "/tmp") -> DirectBridgeTerminalTarget { DirectBridgeTerminalTarget(ssh: ssh(), cwd: cwd) }

    /// Runs a real program and returns its output.
    private static func output(_ executable: String, _ arguments: [String], environment: [String: String]? = nil) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: command

    @Test(.tags(.critical), arguments: ["/bin/sh", "/bin/bash", "/bin/zsh"])
    func everyLoginShellEntersTheFolder(_ shell: String) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        for name in ["with space", "it's \"quoted\"", "$(touch pwned) `id` ; & | * \\", "-n", "Проект"] {
            let cwd = folder.appending(path: name)
            try FileManager.default.createDirectory(at: cwd, withIntermediateDirectories: true)
            // `/bin/pwd` stands for the login shell that the command starts at the end; it fails on `-l`, so a script takes its place.
            let command = try SSHTerminalLauncher.remoteCommand(cwd: cwd.path).replacingOccurrences(of: #"exec "${SHELL:-/bin/zsh}" -l"#, with: "/bin/pwd -P")
            let printed = try Self.output(shell, ["-c", command]).trimmingCharacters(in: .newlines)
            #expect(URL(fileURLWithPath: printed).resolvingSymlinksInPath().path == cwd.resolvingSymlinksInPath().path, "\(shell): \(name)")
        }
    }

    /// Fish knows only `\'` and `\\` between single quotes, so without them it reads the text as every other shell does.
    @Test func theRemoteCommandIsSafeInFish() throws {
        let command = try SSHTerminalLauncher.remoteCommand(cwd: "/a 'b' \\c")
        #expect(command == #"/bin/sh -c 'cd -- "$(printf %s L2EgJ2InIFxj | base64 -d)" && exec "${SHELL:-/bin/zsh}" -l'"#)
        #expect(command.filter { $0 == "'" }.count == 2 && !command.contains("\\"))
    }

    /// The text reaches the line editor of zsh unchanged and does not run.
    @Test(.tags(.critical)) func aCommandWaitsAtThePrompt() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "it's \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let text = "touch ran; echo 'it''s' \"$HOME\" \\\n\t&& ls"
        let remote = try SSHTerminalLauncher.remoteCommand(cwd: folder.path, command: text)
        #expect(remote.filter { $0 == "'" }.count == 2 && !remote.contains("\\"))
        // Its own session: with a terminal of the test run, zsh would read from that one.
        let program = """
        import subprocess, sys
        text = b'read -rz line; print -r -- "CMD<$line>"; print -r -- "PWD<$PWD>"\\nexit\\n'
        subprocess.run(["/bin/sh", "-c", sys.argv[1]], input=text, start_new_session=True)
        """
        func run(_ shell: String) throws -> String {
            try Self.output("/usr/bin/python3", ["-I", "-c", program, remote], environment: ["HOME": folder.path, "PATH": "/usr/bin:/bin", "TERM": "dumb", "SHELL": shell])
        }
        let printed = try run("/bin/zsh")
        #expect(printed.contains("CMD<\(text)>"))
        #expect(printed.contains("PWD<") && printed.contains(folder.lastPathComponent))
        #expect(try run("/bin/bash").contains(text))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: "ran").path))
        #expect(throws: SSHTerminalError.invalidTarget) { try SSHTerminalLauncher.remoteCommand(cwd: "/tmp", command: "ls\u{1B}[2J") }
    }

    @Test(.tags(.critical)) func valuesThatCouldChangeTheCommandAreRefused() async throws {
        for cwd in ["/a\nb", "/a\r\nb", "/a\0b", "/a\u{7F}", "/a\u{1B}[2J", "relative", ""] {
            #expect(throws: SSHTerminalError.invalidTarget) { try SSHTerminalLauncher.remoteCommand(cwd: cwd) }
        }
        let rig = Rig(), launcher = rig.launcher()
        for ssh in [Self.ssh(host: "-oProxyCommand=x"), Self.ssh(host: "a b"), Self.ssh(host: "a\nb"), Self.ssh(host: "a,*"), Self.ssh(host: ""), Self.ssh(user: "-l"),
                    Self.ssh(user: "a\u{7}"), Self.ssh(user: ""), Self.ssh(key: Self.key + "\nevil ssh-ed25519 AAAA")] {
            #expect(await launcher.open(DirectBridgeTerminalTarget(ssh: ssh, cwd: "/tmp"), in: .terminal) == .denied)
        }
        #expect(rig.calls.commands.isEmpty && rig.calls.files.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: rig.knownHosts.path))
    }

    /// The installed SSH reads the options as they are meant, also with the space in the path.
    @Test(.tags(.critical)) func sshTrustsOnlyTheManagedFile() throws {
        let rig = Rig(), launcher = rig.launcher()
        let settings = try Self.output("/usr/bin/ssh", ["-F", "/dev/null", "-G"] + launcher.sshOptions(Self.ssh()) + ["--", "Studio.ts.net"]).components(separatedBy: "\n")
        #expect(settings.contains("userknownhostsfile \(rig.knownHosts.path)"))
        #expect(settings.contains("globalknownhostsfile /dev/null"))
        #expect(settings.contains("stricthostkeychecking true"))
        #expect(settings.contains("hostkeyalias studio.ts.net"))
    }

    // MARK: known_hosts

    @Test(.tags(.critical)) func theAdvertisedKeyIsTheOnlyEntry() throws {
        let rig = Rig(), launcher = rig.launcher()
        try launcher.writeKnownHosts(Self.ssh(host: "old.ts.net"))
        try launcher.writeKnownHosts(Self.ssh())
        #expect(try String(contentsOf: rig.knownHosts, encoding: .utf8) == "studio.ts.net \(Self.key)\n")
        #expect(Self.mode(rig.knownHosts) == 0o600 && Self.mode(rig.knownHosts.deletingLastPathComponent()) == 0o700)
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.knownHosts.deletingLastPathComponent().path) == ["known_hosts"])
        #expect(try Self.output("/usr/bin/ssh-keygen", ["-F", "studio.ts.net", "-f", rig.knownHosts.path]).contains(Self.key))
    }

    @Test(.tags(.critical)) func withoutAUsableKeyNothingConnects() async {
        for key in [nil, "", "ssh-ed25519", "ssh-ed25519 !!!", "ssh-rsa " + Self.key.split(separator: " ")[1]] {
            let rig = Rig()
            #expect(await rig.launcher().open(DirectBridgeTerminalTarget(ssh: Self.ssh(key: key), cwd: "/tmp"), in: .terminal) == .sshFailed(.hostKeyUnknown))
            #expect(rig.calls.commands.isEmpty && rig.calls.files.isEmpty)
        }
    }

    // MARK: preflight

    @Test(arguments: [
        (SSHProcessResult(exitCode: 0), DirectSSHPreflightStatus.ok),
        (SSHProcessResult(exitCode: 255, errorText: "ssh: connect to host studio port 22: Connection refused"), .connectionRefused),
        (SSHProcessResult(exitCode: 255, errorText: "No ED25519 host key is known for studio and you have requested strict checking.\nHost key verification failed."), .hostKeyUnknown),
        (SSHProcessResult(exitCode: 255, errorText: "me@studio: Permission denied (publickey,password)."), .authFailed),
        (SSHProcessResult(exitCode: 255, errorText: "ssh: connect to host studio port 22: Operation timed out"), .timeout),
        (SSHProcessResult(exitCode: 15, isTimedOut: true), .timeout),
        (SSHProcessResult(exitCode: 255, errorText: "ssh: Could not resolve hostname studio"), .error)
    ])
    func preflightCodes(_ result: SSHProcessResult, _ expected: DirectSSHPreflightStatus) async {
        let rig = Rig(), launcher = rig.launcher(ssh: result)
        #expect(await launcher.preflight(Self.ssh()) == expected)
        #expect(await launcher.open(Self.target(), in: .terminal) == (expected == .ok ? .opened : .sshFailed(expected)))
        #expect(rig.calls.files.isEmpty == (expected != .ok))
        #expect(rig.calls.commands.first?.contains("BatchMode=yes") == true)
    }

    @Test func realProcessesReportErrorsAndEndInTime() async {
        let run = SSHTerminalLauncher.System.live.run
        #expect(await run("/bin/sh", ["-c", "echo no >&2; exit 3"], .seconds(10)) == SSHProcessResult(exitCode: 3, errorText: "no\n"))
        let start = ContinuousClock.now
        #expect(await run("/bin/sleep", ["30"], .milliseconds(200)).isTimedOut)
        #expect(ContinuousClock.now - start < .seconds(15))
        #expect(await run("/nonexistent", [], .seconds(1)).exitCode == -1)
    }

    // MARK: terminals

    @Test(.tags(.critical), arguments: BridgeTerminalApp.allCases)
    func eachTerminalStartsTheScript(_ terminal: BridgeTerminalApp) async throws {
        let rig = Rig()
        #expect(await rig.launcher().open(Self.target("/p/it's"), in: terminal) == .opened)
        let application = "/Applications/\(terminal.bundleIdentifier).app"
        #expect(!rig.calls.commands.joined().contains { $0.contains("osascript") })
        let file: URL
        if terminal == .ghostty {
            let command = try #require(rig.calls.commands.last)
            #expect(command.dropLast() == ["/usr/bin/open", "-na", application, "--args", "-e", "/bin/sh"])
            file = URL(fileURLWithPath: try #require(command.last))
            #expect(rig.calls.files.isEmpty)
        } else {
            let call = try #require(rig.calls.files.first)
            #expect(call.application.path == application && call.mode == 0o700)
            file = call.file
        }
        #expect(file.pathExtension == "command" && Self.mode(file) == 0o700)

        // The script removes itself and passes the remote command on as one argument.
        let text = try String(contentsOf: file, encoding: .utf8)
        try text.replacingOccurrences(of: "exec /usr/bin/ssh ", with: "printf '%s\\n' ").write(to: file, atomically: false, encoding: .utf8)
        let arguments = try Self.output("/bin/sh", [file.path]).split(separator: "\n").map(String.init)
        #expect(arguments.suffix(6) == ["-t", "-l", "me", "--", "Studio.ts.net", try SSHTerminalLauncher.remoteCommand(cwd: "/p/it's")])
        #expect(arguments.contains("StrictHostKeyChecking=yes"))
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aTerminalThatDoesNotStartLeavesNoScript() async throws {
        let rig = Rig()
        #expect(await rig.launcher(installed: []).open(Self.target(), in: .warp) == .appNotFound)
        #expect(rig.calls.commands.isEmpty)
        for terminal in [BridgeTerminalApp.iterm, .ghostty] {
            #expect(await rig.launcher(opens: false).open(Self.target(), in: terminal) == .appNotFound)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: rig.scripts.path).isEmpty)
        #expect(rig.launcher(installed: [.warp]).installed == [.warp])
    }
}
