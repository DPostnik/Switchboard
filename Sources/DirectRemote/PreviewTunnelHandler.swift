import AppCore
import Foundation
import Network
import SwitchboardShared

// Raw TCP to a dev server of this Mac inside binary WebSocket frames. The server lets only bridges in, after their signature was
// checked: a browser page that runs foreign script must not reach the loopback services of this Mac.

/// Decides which ports a bridge may reach and holds its open streams.
public actor PreviewTunnelHandler {
    public struct Timing: Sendable {
        /// For each of the two loopback addresses.
        public var dial: Duration = .seconds(3)
        /// How long a side that does not read may hold up the other one.
        public var stall: Duration = .seconds(30)
        public init() {}
    }

    /// System services, debuggers and the browser of the agents. A confirmation does not open them.
    private static let deniedPorts: Set<UInt16> = AgentServersStabilityTracker.debuggerPorts.union([5000, 5900, 7000])
    static func isDeniedNumber(_ port: UInt16) -> Bool { port < 1024 || deniedPorts.contains(port) }

    private let listeners: @Sendable (UInt16) -> [ProcessRecord]
    private let maxStreams: Int
    private let timing: Timing
    private var ownPort: UInt16?
    /// Ports the user confirmed on the bridge, until it is revoked or the server stops.
    private var approved: [UUID: Set<UInt16>] = [:]
    private var streams: [UUID: [ObjectIdentifier: PreviewTunnelStream]] = [:]

    /// `listeners` finds the processes behind a port; `maxStreams` holds for each bridge.
    public init(listeners: @escaping @Sendable (UInt16) -> [ProcessRecord] = { AgentServers.listeners(on: $0) }, maxStreams: Int = 64, timing: Timing = Timing()) {
        self.listeners = listeners; self.maxStreams = maxStreams; self.timing = timing
    }

    func setOwnPort(_ port: UInt16) { ownPort = port }

    // MARK: ports

    /// Looks for new servers first: one that an agent started a moment ago needs no confirmation.
    func ensure(_ port: UInt16, bridge: UUID, backend: (any DirectRemoteBackend)?) async -> DirectPreviewPortStatus {
        if await isDenied(port) { return .denied }
        if approved[bridge]?.contains(port) == true { return .ready }
        return await Self.isAgentServer(port, await backend?.devServers(refresh: true)) ? .ready : .approvalRequired
    }

    func approve(_ port: UInt16, bridge: UUID) async -> DirectPreviewPortStatus {
        if await isDenied(port) { return .denied }
        approved[bridge, default: []].insert(port)
        return .ready
    }

    private static func isAgentServer(_ port: UInt16, _ servers: [DirectDevServer]?) -> Bool {
        servers?.contains { $0.ports.contains { $0.port == port } } == true
    }

    private func isDenied(_ port: UInt16) async -> Bool {
        if Self.isDeniedNumber(port) || port == ownPort { return true }
        let listeners = listeners
        return await Task.detached { listeners(port).contains { AgentServers.isSensitive($0) } }.value
    }

    // MARK: streams

    /// Connects to the port before the client gets its 101. The caller ends every opened stream with `finish`.
    func open(_ port: UInt16, bridge: UUID, client: NWConnection, backend: (any DirectRemoteBackend)?) async throws(DirectTunnelRefusal) -> PreviewTunnelStream {
        guard streams[bridge, default: [:]].count < maxStreams else { throw .tunnelLimit }
        let stream = PreviewTunnelStream(client: client, bridge: bridge, stall: timing.stall)
        // Counted from here, so parallel requests cannot pass the limit together.
        streams[bridge, default: [:]][ObjectIdentifier(stream)] = stream
        do throws(DirectTunnelRefusal) {
            if await isDenied(port) { throw .portDenied }
            if approved[bridge]?.contains(port) != true {
                guard await Self.isAgentServer(port, await backend?.devServers(refresh: false)) else { throw .approvalRequired }
            }
            guard let upstream = await dial(port), stream.attach(upstream) else { throw .portRefused }
            return stream
        } catch {
            finish(stream)
            throw error
        }
    }

    func finish(_ stream: PreviewTunnelStream) {
        stream.endUpstream()
        streams[stream.bridge]?[ObjectIdentifier(stream)] = nil
    }

    /// The bridge was revoked.
    func end(_ bridge: UUID) {
        approved[bridge] = nil
        for stream in (streams.removeValue(forKey: bridge) ?? [:]).values { stream.abort(DirectWSCloseCode.unauthorized) }
    }

    /// The server stops.
    func endAll() {
        approved = [:]
        let open = streams.values.flatMap(\.values)
        streams = [:]
        for stream in open { stream.abort(DirectWSCloseCode.goingAway) }
    }

    /// Dev servers listen on `127.0.0.1`, on `::1` or on both.
    private func dial(_ port: UInt16) async -> NWConnection? {
        for host in [NWEndpoint.Host.ipv4(.loopback), .ipv6(.loopback)] {
            let options = NWProtocolTCP.Options()
            options.noDelay = true
            let parameters = NWParameters(tls: nil, tcp: options)
            parameters.preferNoProxies = true
            let connection = NWConnection(host: host, port: NWEndpoint.Port(integerLiteral: port), using: parameters)
            let timer = connection.cancelTimer(timing.dial)
            defer { timer.cancel() }
            let error = await withCheckedContinuation { (continuation: CheckedContinuation<NWError?, Never>) in
                connection.stateUpdateHandler = { [weak connection] state in
                    let result: NWError?
                    switch state {
                    case .ready: result = nil
                    // A refused connection waits for a better network, which loopback never gets.
                    case .waiting(let error), .failed(let error): result = error
                    case .cancelled: result = .posix(.ETIMEDOUT)
                    default: return
                    }
                    connection?.stateUpdateHandler = nil
                    continuation.resume(returning: result)
                }
                connection.start(queue: NWConnection.directRemoteQueue)
            }
            guard let error else { return connection }
            connection.cancel()
            guard error == .posix(.ECONNREFUSED) else { return nil }
        }
        return nil
    }
}

/// One tunnel: the WebSocket of the bridge and the TCP connection to the dev server.
final class PreviewTunnelStream: Sendable {
    private struct State {
        var upstream: NWConnection?
        var isUpgraded = false, isClosed = false
    }
    let bridge: UUID
    private let client: NWConnection
    private let toClient: TunnelWriter
    private let stall: Duration
    private let state = LockedValue(State())

    init(client: NWConnection, bridge: UUID, stall: Duration) {
        self.client = client; self.bridge = bridge; self.stall = stall
        toClient = TunnelWriter(client, stall: stall)
    }

    /// False when the bridge was revoked during the dial.
    func attach(_ upstream: NWConnection) -> Bool {
        let isOpen = state.withLock {
            guard !$0.isClosed else { return false }
            $0.upstream = upstream
            return true
        }
        if !isOpen { upstream.cancel() }
        return isOpen
    }

    func endUpstream() { state.withLock { $0.upstream }?.cancel() }

    /// Ends both sides now. A client that is already a WebSocket learns why, if it still reads.
    func abort(_ code: UInt16) {
        endUpstream()
        guard close(code, sent: { [client] in client.cancel() }) else { client.cancel(); return }
        _ = client.cancelTimer(.seconds(1))
    }

    /// Sends the close frame once; false when there is nobody to send it to.
    @discardableResult private func close(_ code: UInt16, sent: @escaping @Sendable () -> Void = {}) -> Bool {
        let isFirst = state.withLock {
            defer { $0.isClosed = true }
            return $0.isUpgraded && !$0.isClosed
        }
        if isFirst { client.send(content: DirectWSFrame.close(code).encoded(), completion: .contentProcessed { _ in sent() }) }
        return isFirst
    }

    /// Copies both ways until one side ends. `idle` is how long the bridge may leave pings unanswered.
    func run(early: Data, idle: Duration, closeGrace: Duration) async {
        let upstream = state.withLock { state -> NWConnection? in
            state.isUpgraded = true
            return state.isClosed ? nil : state.upstream
        }
        guard let upstream else { client.cancel(); return }
        await withTaskGroup(of: UInt16.self) { group in
            group.addTask { await self.copyToClient(from: upstream) }
            group.addTask { await self.copyToServer(upstream, early: early, idle: idle) }
            group.addTask {
                while (try? await Task.sleep(for: idle / 3)) != nil { self.toClient.offer(DirectWSFrame(opcode: .ping, payload: Data()).encoded()) }
                return DirectWSCloseCode.normal
            }
            let code = await group.next() ?? DirectWSCloseCode.normal
            upstream.cancel()
            close(code)
            let timer = client.cancelTimer(closeGrace)
            group.cancelAll()
            await group.waitForAll()
            await client.drain(for: closeGrace)
            timer.cancel()
        }
    }

    private func copyToClient(from upstream: NWConnection) async -> UInt16 {
        do {
            // `receiveSome` returns at most 64 KiB, the limit of a tunnel frame.
            while let data = try await upstream.receiveSome(timeout: nil) {
                if !data.isEmpty { try await toClient.write(DirectWSFrame(opcode: .binary, payload: data).encoded()) }
            }
            // The grace time after the close frame is too short for what a slow bridge still has to read.
            try await toClient.flush()
        } catch {
            // Either side is gone, or the bridge does not read.
            return DirectWSCloseCode.goingAway
        }
        return DirectWSCloseCode.normal
    }

    private func copyToServer(_ upstream: NWConnection, early: Data, idle: Duration) async -> UInt16 {
        let toServer = TunnelWriter(upstream, stall: stall)
        var assembler = DirectWSMessageAssembler(limits: .tunnel, expectsMask: true)
        assembler.append(early)
        do {
            while true {
                while let event = try assembler.next() {
                    switch event {
                    case .binary(let data): if !data.isEmpty { try await toServer.write(data) }
                    case .ping(let payload): toClient.offer(DirectWSFrame(opcode: .pong, payload: payload).encoded())
                    case .pong: break
                    case .close(let code):
                        // The browser may have sent its last bytes just before.
                        try await toServer.flush()
                        return code ?? DirectWSCloseCode.normal
                    case .text: return DirectWSCloseCode.protocolError
                    }
                }
                guard let data = try await client.receiveSome(timeout: idle) else { return DirectWSCloseCode.normal }
                assembler.append(data)
            }
        } catch let error as DirectWSError {
            return error.closeCode
        } catch {
            return DirectWSCloseCode.goingAway
        }
    }
}

/// Sends in call order and holds the writer back while the receiver does not keep up.
private final class TunnelWriter: Sendable {
    private static let maxQueuedBytes = 1024 * 1024
    private struct State {
        var queuedBytes = 0
        var error: NWError?
        /// Continues when no more than `limit` bytes are queued.
        var waiter: (limit: Int, continuation: CheckedContinuation<Void, any Error>)?
    }
    private let connection: NWConnection
    private let stall: Duration
    private let state = LockedValue(State())

    init(_ connection: NWConnection, stall: Duration) { self.connection = connection; self.stall = stall }

    /// Returns when at most 1 MiB waits. If that takes longer than `stall`, the connection ends.
    func write(_ data: Data) async throws {
        send(data)
        try await wait(limit: Self.maxQueuedBytes)
    }
    func flush() async throws { try await wait(limit: 0) }

    /// For pings and pongs: dropped while the receiver is behind.
    func offer(_ data: Data) {
        if state.withLock({ $0.queuedBytes < Self.maxQueuedBytes }) { send(data) }
    }

    private func send(_ data: Data) {
        state.withLock { $0.queuedBytes += data.count }
        connection.send(content: data, completion: .contentProcessed { [state] error in
            state.withLock {
                $0.queuedBytes -= data.count
                $0.error = $0.error ?? error
                guard let waiter = $0.waiter, $0.error != nil || $0.queuedBytes <= waiter.limit else { return }
                $0.waiter = nil
                if let error = $0.error { waiter.continuation.resume(throwing: error) } else { waiter.continuation.resume() }
            }
        })
    }

    /// One caller at a time: each direction has its own task.
    private func wait(limit: Int) async throws {
        let timer = connection.cancelTimer(stall)
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            state.withLock {
                if let error = $0.error { continuation.resume(throwing: error) }
                else if $0.queuedBytes <= limit { continuation.resume() }
                else { $0.waiter = (limit, continuation) }
            }
        }
    }
}
