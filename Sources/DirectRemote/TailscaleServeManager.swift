import AppCore
import Darwin
import Foundation
import SwitchboardShared

// Publishes the loopback server on the tailnet with a foreground `tailscale serve`. The mapping lives exactly as long as that
// process, and a supervisor ends the process when Switchboard dies, also with SIGKILL. Unix-socket backends answer 501 on the
// macOS app build of Tailscale (1.106.7), so the backend is an ephemeral loopback port.

// MARK: Tailscale answers

/// `tailscale status --json --peers=false`.
public struct TailscaleStatus: Equatable, Sendable {
    public var backendState: String
    /// `Self.DNSName` without the trailing dot.
    public var dnsName: String
    /// Empty while HTTPS certificates are off for the tailnet.
    public var certDomains: [String]

    public init?(output: String) {
        struct Wire: Decodable {
            struct Node: Decodable { var DNSName: String? }
            var BackendState: String
            var `Self`: Node?
            var CertDomains: [String]?
        }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: TailscaleOutput.json(output)) else { return nil }
        backendState = wire.BackendState
        dnsName = (wire.`Self`?.DNSName ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        certDomains = wire.CertDomains ?? []
    }
}

/// `tailscale serve status --json`. Foreground sessions, such as ours, are listed apart from the saved configuration.
public struct TailscaleServeStatus: Equatable, Sendable {
    /// Proxy targets by HTTPS or TCP port; an empty list is a port with another kind of handler.
    public var targets: [Int: Set<String>] = [:]
    public var funnelPorts: Set<Int> = []

    public init?(output: String) {
        struct Handler: Decodable { var Proxy: String? }
        struct Site: Decodable { var Handlers: [String: Handler]? }
        struct Listener: Decodable { var TCPForward: String? }
        struct Config: Decodable {
            var TCP: [String: Listener]?
            var Web: [String: Site]?
            var AllowFunnel: [String: Bool]?
        }
        struct Wire: Decodable { var Foreground: [String: Config]? }
        let data = TailscaleOutput.json(output)
        guard let top = try? JSONDecoder().decode(Config.self, from: data),
              let wire = try? JSONDecoder().decode(Wire.self, from: data) else { return nil }
        for config in [top] + (wire.Foreground ?? [:]).values {
            for (port, listener) in config.TCP ?? [:] {
                guard let port = Int(port) else { return nil }
                targets[port, default: []].formUnion([listener.TCPForward].compactMap { $0 })
            }
            for (host, site) in config.Web ?? [:] {
                guard let port = Self.port(of: host) else { return nil }
                targets[port, default: []].formUnion((site.Handlers ?? [:]).values.compactMap(\.Proxy))
            }
            for (host, allowed) in config.AllowFunnel ?? [:] where allowed {
                guard let port = Self.port(of: host) else { return nil }
                funnelPorts.insert(port)
            }
        }
    }
    private static func port(of host: String) -> Int? { host.split(separator: ":").last.flatMap { Int($0) } }
}

enum TailscaleOutput {
    /// The CLI may print warnings around the document.
    static func json(_ output: String) -> Data {
        guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end else { return Data() }
        return Data(output[start...end].utf8)
    }
    /// The page that turns on Serve or HTTPS for the tailnet, from the text `tailscale serve` prints.
    static func activationURL(_ output: String) -> URL? {
        output.split(whereSeparator: \.isWhitespace).lazy.compactMap { URL(string: String($0)) }
            .first { $0.scheme == "https" && $0.host() == "login.tailscale.com" }
    }
}

// MARK: state

public enum TailscaleUnavailableReason: String, Equatable, Sendable {
    case cliMissing = "tailscale_missing"
    /// Not signed in, turned off or not answering.
    case notRunning = "tailscale_not_running"
    /// HTTPS certificates or Serve are off for the tailnet.
    case httpsDisabled = "tailscale_https_disabled"
    /// Another process listens on the backend port, so publishing it would hand that process the traffic.
    case backendPortNotOwned = "backend_port_not_owned"
}

public struct DirectServeEndpoint: Equatable, Sendable {
    /// `https://host[:port]`, the only origin browsers and bridges use.
    public let origin: String
    public let httpsPort: Int
    public let sshHost: String

    init(dnsName: String, httpsPort: Int) {
        origin = "https://" + dnsName + (httpsPort == 443 ? "" : ":\(httpsPort)")
        self.httpsPort = httpsPort; sshHost = dnsName
    }
}

public enum TailscaleServeState: Equatable, Sendable {
    case stopped
    case starting
    /// Another service uses the port. It is never replaced: the user picks one of `alternatives`.
    case conflict(port: Int, alternatives: [Int])
    /// Funnel would publish the port on the internet.
    case funnelBlocked(port: Int)
    case unavailable(TailscaleUnavailableReason, activationURL: URL?)
    case verifying(DirectServeEndpoint)
    case running(DirectServeEndpoint)
    /// Serve runs or restarts, but the address does not answer with our environment id. The first certificate takes up to 30 s.
    case degraded(DirectServeEndpoint)
}

// MARK: supervised process

/// Keeps `tailscale serve` a child of a small script that waits for the end of its standard input. macOS closes that pipe when
/// Switchboard ends for any reason; the watch on the parent PID covers a pipe end that another child inherited.
public enum TailscaleServeSupervisor {
    static let pidPrefix = "switchboard-serve-pid "
    private static let script = #"""
    import os, select, signal, subprocess, sys
    parent = os.getppid()
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    signal.signal(signal.SIGINT, signal.SIG_IGN)
    child = subprocess.Popen(sys.argv[1:], stdin=subprocess.DEVNULL)
    try:
        print('switchboard-serve-pid %d' % child.pid, flush=True)
        queue = select.kqueue()
        def watch(ident, kind, note=0):
            try:
                queue.control([select.kevent(ident, kind, select.KQ_EV_ADD, note)], 0)
            except ProcessLookupError:
                sys.exit(0)
        watch(0, select.KQ_FILTER_READ)
        watch(child.pid, select.KQ_FILTER_PROC, select.KQ_NOTE_EXIT)
        if parent > 1:
            watch(parent, select.KQ_FILTER_PROC, select.KQ_NOTE_EXIT)
            if os.getppid() != parent:
                sys.exit(0)
        while True:
            event = queue.control(None, 1, None)[0]
            if event.filter == select.KQ_FILTER_PROC or not os.read(0, 4096):
                break
    finally:
        if child.poll() is None:
            child.terminate()
            try:
                child.wait(1)
            except subprocess.TimeoutExpired:
                child.kill()
                child.wait()
    """#

    /// The executable and arguments that run `command` under supervision; standard input must be a pipe from the parent.
    public static func invocation(_ command: [String]) -> (executable: String, arguments: [String]) {
        ("/usr/bin/python3", ["-I", "-B", "-c", script] + command)
    }
}

/// A started `tailscale serve`.
public protocol TailscaleServeProcess: AnyObject, Sendable {
    var supervisorPID: Int32 { get }
    /// Everything printed so far: the activation page or an error.
    var output: String { get }
    /// The PID of `tailscale` itself, nil when it did not start in time.
    func servePID() async -> Int32?
    /// Returns at once; the supervisor ends the child.
    func stop()
    func waitUntilExit(timeout: Duration) async -> Bool
}

final class SupervisedServeProcess: TailscaleServeProcess, @unchecked Sendable {
    private static let maxOutputBytes = 64 * 1024
    private let process = Process()
    private let input = Pipe()
    private let printed = Pipe()
    private let lock = NSLock()
    private var bytes = Data()
    private var isStopped = false

    init(command: [String], environment: [String: String], onExit: @escaping @Sendable () -> Void) throws {
        let invocation = TailscaleServeSupervisor.invocation(command)
        process.executableURL = URL(fileURLWithPath: invocation.executable)
        process.arguments = invocation.arguments
        process.environment = environment
        process.standardInput = input
        process.standardOutput = printed
        process.standardError = printed
        // Another child of the app must not keep the pipe open after the app died.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC)
        printed.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { handle.readabilityHandler = nil; return }
            self.lock.withLock { self.bytes = Data((self.bytes + data).suffix(Self.maxOutputBytes)) }
        }
        process.terminationHandler = { _ in onExit() }
        try process.run()
    }

    var supervisorPID: Int32 { process.processIdentifier }
    var output: String { lock.withLock { String(decoding: bytes, as: UTF8.self) } }

    func servePID() async -> Int32? {
        for _ in 0..<200 {
            for line in output.split(separator: "\n", omittingEmptySubsequences: false).dropLast() where line.hasPrefix(TailscaleServeSupervisor.pidPrefix) {
                return Int32(line.dropFirst(TailscaleServeSupervisor.pidPrefix.count))
            }
            guard process.isRunning, (try? await Task.sleep(for: .milliseconds(25))) != nil else { return nil }
        }
        return nil
    }

    func stop() {
        let closeNow = lock.withLock { defer { isStopped = true }; return !isStopped }
        if closeNow { try? input.fileHandleForWriting.close() }
    }

    func waitUntilExit(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while process.isRunning, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
        return !process.isRunning
    }
}

// MARK: PID file

/// One process, safe against PID reuse: the PID and the start time in microseconds.
public struct DirectProcessIdentity: Codable, Equatable, Sendable {
    public var pid: Int32
    public var startedAtMicroseconds: UInt64

    /// nil when no such process of this user runs.
    public init?(pid: Int32) {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == getuid(),
              info.pbi_status != UInt32(SZOMB) else { return nil }
        self.pid = pid
        startedAtMicroseconds = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }
    public var isRunning: Bool { Self(pid: pid) == self }
}

/// `direct-serve.pid.json`: lets the next start end a serve process that outlived both Switchboard and its supervisor.
public struct DirectServePIDFile: Codable, Equatable, Sendable {
    public static let fileName = "direct-serve.pid.json"
    public var supervisor: DirectProcessIdentity?
    public var serve: DirectProcessIdentity?
    public var httpsPort: Int

    public init(supervisor: DirectProcessIdentity?, serve: DirectProcessIdentity?, httpsPort: Int) {
        self.supervisor = supervisor; self.serve = serve; self.httpsPort = httpsPort
    }

    public func write(to url: URL) throws {
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: temporary.path, contents: try JSONEncoder().encode(self), attributes: [.posixPermissions: 0o600]),
              rename(temporary.path, url.path) == 0 else {
            try? FileManager.default.removeItem(at: temporary)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    /// Ends the recorded processes that still run and removes the file. True when one was running.
    @discardableResult public static func reconcile(at url: URL) async -> Bool {
        guard let data = try? Data(contentsOf: url) else { return false }
        defer { try? FileManager.default.removeItem(at: url) }
        guard let record = try? JSONDecoder().decode(Self.self, from: data) else { return false }
        // The supervisor first: it ends its own child.
        let stale = [record.supervisor, record.serve].compactMap { $0 }.filter(\.isRunning)
        for process in stale {
            for (signal, checks) in [(SIGTERM, 100), (SIGKILL, 50)] where process.isRunning {
                kill(process.pid, signal)
                for _ in 0..<checks where process.isRunning { try? await Task.sleep(for: .milliseconds(20)) }
            }
        }
        return !stale.isEmpty
    }
}

// MARK: manager

public actor TailscaleServeManager {
    /// What the manager needs from outside; tests replace it and stay offline.
    public struct Environment: Sendable {
        /// The path of the `tailscale` command line tool, nil when it is not installed.
        public var cliPath: @Sendable () -> String?
        /// Runs a short command and returns its exit status and output.
        public var run: @Sendable (_ cli: String, _ arguments: [String]) async throws -> (status: Int32, output: String)
        public var spawnServe: @Sendable (_ command: [String], _ onExit: @escaping @Sendable () -> Void) throws -> any TailscaleServeProcess
        /// The environment id that answers at the published address.
        public var fetchEnvironmentID: @Sendable (_ url: URL, _ timeout: TimeInterval) async throws -> String
        public var ownsPort: @Sendable (UInt16) -> Bool
        public var sleep: @Sendable (Duration) async throws -> Void

        public init(cliPath: @escaping @Sendable () -> String?,
                    run: @escaping @Sendable (_ cli: String, _ arguments: [String]) async throws -> (status: Int32, output: String),
                    spawnServe: @escaping @Sendable (_ command: [String], _ onExit: @escaping @Sendable () -> Void) throws -> any TailscaleServeProcess,
                    fetchEnvironmentID: @escaping @Sendable (_ url: URL, _ timeout: TimeInterval) async throws -> String,
                    ownsPort: @escaping @Sendable (UInt16) -> Bool,
                    sleep: @escaping @Sendable (Duration) async throws -> Void) {
            self.cliPath = cliPath; self.run = run; self.spawnServe = spawnServe
            self.fetchEnvironmentID = fetchEnvironmentID; self.ownsPort = ownsPort; self.sleep = sleep
        }
    }

    static let defaultPort = 443, alternativePorts = [8443, 8444]
    private static let verifyTimeout: TimeInterval = 10
    private static let probeInterval: Duration = .seconds(60)
    private static let retryDelays: [Duration] = [.seconds(15), .seconds(30), .seconds(60)]

    private let environment: Environment
    private let pidFile: URL
    private let lifecycle: DirectRemoteLifecycle
    /// The child, reachable from the synchronous shutdown hook.
    private let child = ServeChild()
    private var isHooked = false
    /// Changes at every start and stop, so work that waited across one of them ends.
    private var generation = 0
    private var monitor: Task<Void, Never>?
    private var pause: Task<Void, Never>?
    private var childExited = false
    private var onChange: @Sendable (TailscaleServeState) -> Void = { _ in }

    public private(set) var state: TailscaleServeState = .stopped {
        didSet { if state != oldValue { onChange(state) } }
    }

    public init(environment: Environment = .live, pidFile: URL = Locations.root.appendingPathComponent(DirectServePIDFile.fileName),
                lifecycle: DirectRemoteLifecycle = .shared) {
        self.environment = environment; self.pidFile = pidFile; self.lifecycle = lifecycle
    }

    /// Receives every new state in order.
    public func setChangeHandler(_ handler: @escaping @Sendable (TailscaleServeState) -> Void) { onChange = handler }

    /// Publishes `127.0.0.1:<backendPort>` and returns the first settled state; later changes go to the change handler.
    /// Without `httpsPort` the port is 443, and an occupied 443 is a conflict for the user to resolve.
    @discardableResult public func start(backendPort: UInt16, environmentId: String, httpsPort: Int? = nil) async -> TailscaleServeState {
        await stop()
        generation += 1
        let run = generation
        state = .starting
        if !isHooked {
            isHooked = true
            lifecycle.onShutdown { [child] in child.shutdown() }
        }
        let port = httpsPort ?? Self.defaultPort
        await bringUp(run, backendPort: backendPort, environmentId: environmentId, port: port)
        guard run == generation else { return state }
        monitor = Task { await self.watch(run, backendPort: backendPort, environmentId: environmentId, port: port) }
        return state
    }

    public func stop() async {
        generation += 1
        monitor?.cancel(); monitor = nil
        pause?.cancel(); pause = nil
        await stopChild()
        state = .stopped
    }

    /// Checks now instead of at the next probe, for example after a network change.
    public func recheck() { pause?.cancel() }

    // MARK: start

    private func bringUp(_ run: Int, backendPort: UInt16, environmentId: String, port: Int) async {
        let hadStaleChild = await DirectServePIDFile.reconcile(at: pidFile)
        guard run == generation else { return }
        guard environment.ownsPort(backendPort) else { state = .unavailable(.backendPortNotOwned, activationURL: nil); return }
        guard let cli = environment.cliPath() else { state = .unavailable(.cliMissing, activationURL: nil); return }
        let status = (try? await environment.run(cli, ["status", "--json", "--peers=false"])).flatMap { TailscaleStatus(output: $0.output) }
        var serve = await serveStatus(cli)
        // Tailscale drops the mapping of the process that was just ended a moment later.
        for _ in 0..<8 where hadStaleChild && serve?.targets[port] != nil {
            try? await environment.sleep(.milliseconds(250))
            serve = await serveStatus(cli)
        }
        guard run == generation else { return }
        guard let status, status.backendState == "Running", !status.dnsName.isEmpty, let serve else {
            state = .unavailable(.notRunning, activationURL: nil)
            return
        }
        if serve.funnelPorts.contains(port) { state = .funnelBlocked(port: port); return }
        if serve.targets[port] != nil {
            state = .conflict(port: port, alternatives: ([Self.defaultPort] + Self.alternativePorts).filter {
                serve.targets[$0] == nil && !serve.funnelPorts.contains($0)
            })
            return
        }
        guard let process = await spawn(run, cli: cli, backendPort: backendPort, port: port), run == generation else { return }
        if status.certDomains.isEmpty {
            await reportActivation(run, process)
            return
        }
        let endpoint = DirectServeEndpoint(dnsName: status.dnsName, httpsPort: port)
        state = .verifying(endpoint)
        await verify(run, endpoint, environmentId: environmentId)
    }

    private func spawn(_ run: Int, cli: String, backendPort: UInt16, port: Int) async -> (any TailscaleServeProcess)? {
        childExited = false
        let command = [cli, "serve", "--https=\(port)", "http://127.0.0.1:\(backendPort)"]
        guard let process = try? environment.spawnServe(command, { Task { await self.serveExited(run) } }), child.set(process) else {
            state = .unavailable(.notRunning, activationURL: nil)
            return nil
        }
        // Recorded at once and completed with the PID of `tailscale`, so a crash in between leaves a trace too.
        var record = DirectServePIDFile(supervisor: DirectProcessIdentity(pid: process.supervisorPID), serve: nil, httpsPort: port)
        try? record.write(to: pidFile)
        if let pid = await process.servePID(), run == generation {
            record.serve = DirectProcessIdentity(pid: pid)
            try? record.write(to: pidFile)
        }
        return process
    }

    /// Without certificates `tailscale serve` prints the page that turns them on and waits; nothing is published then.
    private func reportActivation(_ run: Int, _ process: any TailscaleServeProcess) async {
        var url = TailscaleOutput.activationURL(process.output)
        for _ in 0..<20 where url == nil && !childExited && run == generation {
            try? await environment.sleep(.milliseconds(250))
            url = TailscaleOutput.activationURL(process.output)
        }
        guard run == generation else { return }
        await stopChild()
        guard run == generation else { return }
        state = .unavailable(.httpsDisabled, activationURL: url)
    }

    private func serveStatus(_ cli: String) async -> TailscaleServeStatus? {
        guard let result = try? await environment.run(cli, ["serve", "status", "--json"]), result.status == 0 else { return nil }
        return TailscaleServeStatus(output: result.output)
    }

    private func stopChild() async {
        guard let process = child.take() else { return }
        process.stop()
        // A process that does not end keeps its PID file for the next start.
        if await process.waitUntilExit(timeout: .seconds(3)), child.isEmpty { try? FileManager.default.removeItem(at: pidFile) }
    }

    private func serveExited(_ run: Int) {
        guard run == generation else { return }
        childExited = true
        pause?.cancel()
    }

    // MARK: probes

    private func verify(_ run: Int, _ endpoint: DirectServeEndpoint, environmentId: String) async {
        guard let url = URL(string: endpoint.origin + DirectRemoteServer.environmentPath) else { return }
        let answer = try? await environment.fetchEnvironmentID(url, Self.verifyTimeout)
        guard run == generation else { return }
        state = answer == environmentId && !childExited ? .running(endpoint) : .degraded(endpoint)
    }

    private func watch(_ run: Int, backendPort: UInt16, environmentId: String, port: Int) async {
        var failures = 0
        while run == generation {
            let delay: Duration
            switch state {
            case .stopped, .starting, .conflict, .funnelBlocked: return // The user decides; `start` begins again.
            case .unavailable: delay = Self.probeInterval
            case .running: failures = 0; delay = Self.probeInterval
            case .verifying, .degraded:
                delay = Self.retryDelays[min(failures, Self.retryDelays.count - 1)]
                failures += 1
            }
            await wait(delay, unlessExited: isServing)
            guard run == generation else { return }
            switch state {
            case .running(let endpoint), .degraded(let endpoint), .verifying(let endpoint):
                if childExited {
                    // A second exit waits for the retry delay, so a serve that ends at once does not spin.
                    if case .running = state { state = .degraded(endpoint) } else { await wait(delay, unlessExited: false) }
                    guard run == generation else { return }
                    await stopChild()
                    guard run == generation else { return }
                    await bringUp(run, backendPort: backendPort, environmentId: environmentId, port: port)
                } else if let cli = environment.cliPath(), await serveStatus(cli)?.funnelPorts.contains(port) == true, run == generation {
                    await stopChild()
                    if run == generation { state = .funnelBlocked(port: port) }
                } else if run == generation {
                    await verify(run, endpoint, environmentId: environmentId)
                }
            default:
                await bringUp(run, backendPort: backendPort, environmentId: environmentId, port: port)
            }
        }
    }

    private var isServing: Bool {
        switch state {
        case .running, .degraded, .verifying: true
        default: false
        }
    }

    private func wait(_ delay: Duration, unlessExited: Bool) async {
        if unlessExited, childExited { return }
        let sleep = environment.sleep
        let task = Task { _ = try? await sleep(delay) }
        pause = task
        await task.value
        if pause == task { pause = nil }
    }

    // MARK: this Mac

    /// The host key a bridge pins, so the first SSH connection does not ask to trust an unknown key. Only the key type and the key.
    public static func sshHostPublicKey(at path: String = "/etc/ssh/ssh_host_ed25519_key.pub") -> String? {
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        let fields = text.split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2, fields[0] == "ssh-ed25519", Data(base64Encoded: String(fields[1])) != nil else { return nil }
        return fields.prefix(2).joined(separator: " ")
    }
}

/// The running child behind a lock: the shutdown hook cannot wait for the actor.
private final class ServeChild: @unchecked Sendable {
    private let lock = NSLock()
    private var process: (any TailscaleServeProcess)?
    private var isShutDown = false

    var isEmpty: Bool { lock.withLock { process == nil } }

    /// False after shutdown: the process is stopped at once.
    func set(_ new: any TailscaleServeProcess) -> Bool {
        let accepted = lock.withLock {
            if !isShutDown { process = new }
            return !isShutDown
        }
        if !accepted { new.stop() }
        return accepted
    }
    func take() -> (any TailscaleServeProcess)? {
        lock.withLock { defer { process = nil }; return process }
    }
    /// The supervisor ends `tailscale` after the app is gone, so quitting does not wait.
    func shutdown() {
        lock.withLock { isShutDown = true; return process }?.stop()
    }
}

extension TailscaleServeManager.Environment {
    private static let cliCandidates = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale", "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]
    /// Without `TAILSCALE_BE_CLI` the app binary opens its window when it is not started from a terminal.
    private static var cliEnvironment: [String: String] {
        ProcessInfo.processInfo.environment.merging(["TAILSCALE_BE_CLI": "1"]) { $1 }
    }

    public static let live = Self(
        cliPath: { cliCandidates.first(where: FileManager.default.isExecutableFile(atPath:)) },
        run: { cli, arguments in
            let folder = FileManager.default.temporaryDirectory
            let result = try await AgentCatalogProcess.run(URL(fileURLWithPath: cli), arguments, environment: cliEnvironment,
                                                           directory: folder, timeout: 10, scratch: folder)
            return (result.status, result.output)
        },
        spawnServe: { command, onExit in try SupervisedServeProcess(command: command, environment: cliEnvironment, onExit: onExit) },
        fetchEnvironmentID: { url, timeout in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = timeout
            configuration.timeoutIntervalForResource = timeout
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }
            let (data, _) = try await session.data(from: url)
            return try JSONDecoder().decode(DirectRemoteEnvironmentInfo.self, from: data).environmentId
        },
        ownsPort: { AgentServers.listeningPorts(getpid()).contains($0) },
        sleep: { try await Task.sleep(for: $0) })
}
