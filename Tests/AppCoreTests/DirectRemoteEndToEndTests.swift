import AppCore
import BridgeCore
import DirectRemote
import Foundation
import Network
import SwitchboardShared
import Testing
import TestSupport

/// The real server and the real bridge on one Mac. The dev server holds its port on the same loopback, so every port is a conflict.
@Suite struct DirectRemoteEndToEndTests {
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { lock.withLock { stored } }
        func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    private actor Backend: DirectRemoteBackend {
        private var ports: [UInt16] = []
        private var bridges: Set<UUID> = []
        private(set) var connects = 0
        private var server: DirectRemoteServer?

        func attach(_ server: DirectRemoteServer) { self.server = server }
        func list(_ ports: UInt16...) { self.ports = ports; publish(to: bridges) }
        private func publish(to connections: Set<UUID>) {
            guard let data = try? DirectRemoteProtocol.encoder().encode(DirectServersUpdatedPayload(servers: devServers(refresh: false))) else { return }
            server?.send(DirectEventsPacket(type: DirectEventsPacket.serversUpdated, payload: ["data": String(decoding: data, as: UTF8.self)]), to: connections)
        }
        func bridgeConnected(_ connection: UUID) { connects += 1; bridges.insert(connection); publish(to: [connection]) }
        func bridgeDisconnected(_ connection: UUID) { bridges.remove(connection) }
        func devServers(refresh: Bool) -> [DirectDevServer] {
            ports.map { DirectDevServer(chatId: "c", pid: 42, name: "vite", ports: [DirectDevServerPort(port: $0, addressKind: .ipv4Loopback, autoForward: true)], confidence: .env) }
        }

        func snapshot() -> DirectRemoteEnvelope? { nil }
        func changes(since: Int64) -> DirectSnapshotDelta? { nil }
        func commands() -> [RemoteCommand] { [] }
        func command(_ id: String) -> RemoteCommand? { nil }
        func submit(_ command: RemoteCommand) -> DirectCommandReceipt { .invalid }
        func messages(chat: String) -> [RemoteWebMessage]? { nil }
        func activity() -> [String: String] { [:] }
        func original(chat: String, image: String) -> URL? { nil }
        func connected(_ peer: DirectEventsPeer) {}
        func disconnected(_ peer: DirectEventsPeer) {}
        func receive(_ packet: DirectEventsPacket, from peer: DirectEventsPeer) {}
    }

    /// Answers pages and speaks a WebSocket on `/hmr`, as Vite and Next.js do.
    private final class DevServer: Sendable {
        static let page = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let port: UInt16
        let requests = Box<[DirectHTTPRequest]>([])
        private let listener: NWListener
        private let connections = Box<[NWConnection]>([])

        init() async throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionHandler = { [connections, requests] connection in
                connections.update { $0.append(connection) }
                connection.start(queue: .global())
                Task { try? await Self.serve(connection, requests) }
            }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                listener.stateUpdateHandler = { [weak listener] state in
                    guard state == .ready else { return }
                    listener?.stateUpdateHandler = nil
                    continuation.resume()
                }
                listener.start(queue: .global())
            }
            port = try #require(listener.port?.rawValue)
        }
        deinit { stop() }
        func stop() {
            listener.cancel()
            connections.value.forEach { $0.cancel() }
        }

        private static func receive(_ connection: NWConnection) async throws -> Data {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, error in
                    if let data, !data.isEmpty { continuation.resume(returning: data) } else { continuation.resume(throwing: error ?? .posix(.ECONNRESET)) }
                }
            }
        }
        private static func serve(_ connection: NWConnection, _ requests: Box<[DirectHTTPRequest]>) async throws {
            var parser = DirectHTTPRequestParser()
            while true {
                guard let request = try parser.next() else { parser.append(try await receive(connection)); continue }
                requests.update { $0.append(request) }
                guard request.path == "/hmr" else {
                    let body = request.method == "POST" ? request.body : page
                    connection.send(content: try DirectHTTPResponse(status: 200, headers: ["Content-Type": "application/octet-stream"], body: body).serialized(), completion: .idempotent)
                    continue
                }
                let key = try #require(request.headers["Sec-WebSocket-Key"])
                connection.send(content: try DirectHTTPResponse(status: 101, headers: [
                    "Upgrade": "websocket", "Connection": "Upgrade", "Sec-WebSocket-Accept": DirectWebSocket.accept(key: key)
                ]).serialized() + DirectWSFrame(opcode: .text, payload: Data("connected".utf8)).encoded(), completion: .idempotent)
                var frames = DirectWSMessageAssembler(limits: .control, expectsMask: true)
                frames.append(parser.takeRemaining())
                while true {
                    while let event = try frames.next() {
                        guard case .text(let text) = event else { continue }
                        connection.send(content: DirectWSFrame(opcode: .text, payload: Data("update \(text)".utf8)).encoded(), completion: .idempotent)
                    }
                    frames.append(try await receive(connection))
                }
            }
        }
    }

    private struct Rig {
        let auth: DirectRemoteAuth, server: DirectRemoteServer, backend = Backend(), port: UInt16, address: BridgeServerAddress
        let pairing = Box<BridgePairing?>(nil), suite = "DirectRemoteEndToEndTests." + UUID().uuidString

        init(maxStreams: Int = 64) async throws {
            let stored = Box<Data?>(nil)
            auth = DirectRemoteAuth(storage: RemoteSessionStorage(read: { _ in stored.value }, write: { data, _ in stored.update { $0 = data } }))
            // The dev servers run in this process, which the real inspector refuses as Switchboard itself.
            server = DirectRemoteServer(auth: auth, webDist: DirectWebDist(root: URL(fileURLWithPath: "/nonexistent")),
                                        previews: PreviewTunnelHandler(listeners: { _ in [] }, maxStreams: maxStreams), lifecycle: DirectRemoteLifecycle())
            port = try await server.start()
            address = try #require(BridgeServerAddress("studio.test.ts.net:8443"))
            await server.setPublicOrigin(address.origin)
            await server.setBackend(backend)
            await backend.attach(server)
        }

        func engine(protocolVersion: Int = DirectRemoteProtocol.protocolVersion, uid: uid_t = getuid()) -> BridgeTunnelEngine {
            var configuration = BridgeTunnelEngine.Configuration(deviceName: "MacBook")
            configuration.transport = .loopback(port: port)
            configuration.version = BridgeVersionInfo(version: "1", build: "1", protocolVersion: protocolVersion)
            configuration.ports.fallbackBase = UInt16.random(in: 15_000..<30_000)
            configuration.ports.grace = .milliseconds(200)
            configuration.ports.defaultsSuite = suite
            configuration.timing.minBackoff = .milliseconds(50)
            configuration.timing.challengeRetry = .milliseconds(100)
            return BridgeTunnelEngine(configuration: configuration, store: BridgePairingStore(read: { [pairing] in pairing.value }, write: { [pairing] new in pairing.update { $0 = new } }),
                                      verifier: LocalSocketOwnerVerifier(uid: uid))
        }
        func pairedEngine(uid: uid_t = getuid()) async throws -> BridgeTunnelEngine {
            let engine = engine(uid: uid)
            try await engine.pair(address: address, code: await auth.mintPairingCode().code)
            #expect(await DirectRemoteEndToEndTests.eventually { await engine.status.state == .connected })
            return engine
        }
        /// The local port that stands for the dev server.
        func forward(_ dev: DevServer, _ engine: BridgeTunnelEngine) async throws -> UInt16 {
            await backend.list(dev.port)
            #expect(await DirectRemoteEndToEndTests.eventually { await engine.status.mappings.first?.status == .fallback })
            let mapping = try #require(await engine.status.mappings.first)
            #expect(mapping.remotePort == dev.port && mapping.localPort != dev.port && mapping.conflictOwner == .sameUser && mapping.conflictPid == getpid())
            return mapping.localPort
        }
        func finish(_ engine: BridgeTunnelEngine) async {
            await engine.stop()
            await server.stop()
            UserDefaults.standard.removePersistentDomain(forName: suite)
        }
    }

    private static func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 { if await condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return false
    }
    private static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        return URLSession(configuration: configuration)
    }
    private static func url(_ scheme: String, _ port: UInt16, _ path: String = "/") throws -> URL { try #require(URL(string: "\(scheme)://localhost:\(port)\(path)")) }

    // MARK: previews

    @Test(.tags(.critical)) func pagesAndHotReloadPassThroughAReplacementPort() async throws {
        let rig = try await Rig(), dev = try await DevServer(), engine = try await rig.pairedEngine(), session = Self.session()
        let local = try await rig.forward(dev, engine)

        let (page, _) = try await session.data(from: try Self.url("http", local, "/a?b=c"))
        #expect(page == DevServer.page)
        #expect(dev.requests.value.last?.target == "/a?b=c" && dev.requests.value.last?.headers["Host"] == "localhost:\(local)")
        var upload = URLRequest(url: try Self.url("http", local, "/upload"))
        upload.httpMethod = "POST"
        #expect(try await session.upload(for: upload, from: DevServer.page).0 == DevServer.page)

        let socket = session.webSocketTask(with: try Self.url("ws", local, "/hmr"))
        socket.resume()
        guard case .string("connected") = try await socket.receive() else { Issue.record("no HMR greeting"); return }
        for text in ["1", "2"] {
            try await socket.send(.string(text))
            guard case .string("update " + text) = try await socket.receive() else { Issue.record("no HMR update"); return }
        }

        // The dev server ends, then the list loses it, then the local port closes.
        dev.stop()
        await #expect(throws: (any Error).self) { try await socket.receive() }
        await rig.backend.list()
        #expect(await Self.eventually { await engine.status.mappings.isEmpty })
        await #expect(throws: (any Error).self) { try await Self.session().data(from: try Self.url("http", local)) }
        await rig.finish(engine)
    }

    @Test(.tags(.critical)) func aForeignUserReachesNothing() async throws {
        let rig = try await Rig(), dev = try await DevServer(), engine = try await rig.pairedEngine(uid: getuid() + 1)
        let local = try await rig.forward(dev, engine)
        await #expect(throws: (any Error).self) { try await Self.session().data(from: try Self.url("http", local)) }
        #expect(dev.requests.value.isEmpty)
        await rig.finish(engine)
    }

    @Test(.tags(.critical)) func aPortNoAgentOpenedNeedsAConfirmation() async throws {
        let rig = try await Rig(), dev = try await DevServer(), engine = try await rig.pairedEngine()
        #expect(await engine.openPreview(dev.port) == .approvalRequired)
        #expect(await engine.status.mappings.isEmpty)
        guard case .opened(let mapping, isNoticeDue: true) = await engine.approvePreview(dev.port) else { Issue.record("not opened"); return }
        #expect(try await Self.session().data(from: try Self.url("http", mapping.localPort)).0 == DevServer.page)
        #expect(await engine.openPreview(dev.port) == .opened(mapping, isNoticeDue: false))
        #expect(await engine.openPreview(22) == .denied)
        await rig.finish(engine)
    }

    @Test func refusalsAreShownUntilATunnelOpens() async throws {
        let rig = try await Rig(maxStreams: 1), dev = try await DevServer(), engine = try await rig.pairedEngine(), session = Self.session()
        let local = try await rig.forward(dev, engine), socket = session.webSocketTask(with: try Self.url("ws", local, "/hmr"))
        socket.resume()
        _ = try await socket.receive()
        await #expect(throws: (any Error).self) { try await Self.session().data(from: try Self.url("http", local)) }
        #expect(await Self.eventually { await engine.status.refusals == [dev.port: .tunnelLimit] })
        socket.cancel()
        #expect(await Self.eventually { (try? await Self.session().data(from: try Self.url("http", local)).0) == DevServer.page })
        #expect(await engine.status.refusals.isEmpty)
        dev.stop()
        #expect(await Self.eventually {
            _ = try? await Self.session().data(from: try Self.url("http", local))
            return await engine.status.refusals == [dev.port: .portRefused]
        })
        await rig.finish(engine)
    }

    // MARK: trust

    @Test(.tags(.critical)) func revocationClosesThePortsAndForgetsTheKey() async throws {
        let rig = try await Rig(), dev = try await DevServer(), engine = try await rig.pairedEngine(), local = try await rig.forward(dev, engine)
        try await rig.auth.revokeBridge(try #require(rig.pairing.value).bridgeId)
        #expect(await Self.eventually { let status = await engine.status; return status.state == .authRevoked && status.mappings.isEmpty })
        #expect(rig.pairing.value == nil)
        await #expect(throws: (any Error).self) { try await Self.session().data(from: try Self.url("http", local)) }
        await rig.finish(engine)
    }

    @Test(.tags(.critical)) func aRefusalWithoutAProofKeepsTheKey() async throws {
        let rig = try await Rig(), engine = rig.engine()
        rig.pairing.update { $0 = BridgePairing(address: rig.address, environmentId: "e", bridgeId: UUID(), bridgeAuthKey: Data(count: 32)) }
        try await engine.start()
        #expect(await Self.eventually { await engine.status.state == .authRevoked })
        #expect(rig.pairing.value != nil)
        await rig.finish(engine)
    }

    @Test(.tags(.critical)) func aServerWithoutAValidProofIsReportedOnce() async throws {
        let rig = try await Rig(), first = try await rig.pairedEngine()
        await first.stop()
        // The key is right, but the proof is for another Mac Studio.
        rig.pairing.update { $0?.environmentId = "other" }
        let engine = rig.engine(), alerts = Box(0), rounds = Box(0)
        let reader = Task {
            for await event in engine.events {
                if event == .challengeFailed { alerts.update { $0 += 1 } }
                if case .status(let status) = event, status.state == .challengeFailed { rounds.update { $0 += 1 } }
            }
        }
        try await engine.start()
        #expect(await Self.eventually { rounds.value >= 3 })
        #expect(alerts.value == 1)
        reader.cancel()
        await rig.finish(engine)
    }

    @Test func pairingErrorsHaveCodes() async throws {
        let rig = try await Rig(), engine = rig.engine()
        await #expect(throws: BridgePairError.wrongCode) { try await engine.pair(address: rig.address, code: "00000000") }
        for (version, expected) in [(0, DirectVersionStatus.bridgeTooOld), (2, .serverTooOld)] {
            let code = await rig.auth.mintPairingCode().code
            await #expect(throws: BridgePairError.updateRequired(expected)) { try await rig.engine(protocolVersion: version).pair(address: rig.address, code: code) }
        }
        #expect(rig.pairing.value == nil)

        // The same after an update of one side.
        let paired = try await rig.pairedEngine()
        await paired.stop()
        let old = rig.engine(protocolVersion: 0)
        try await old.start()
        #expect(await Self.eventually { await old.status.state == .updateRequired(.bridgeTooOld) })
        await old.stop()
        await rig.finish(engine)
    }

    @Test func portsSurviveALostConnection() async throws {
        let rig = try await Rig(), dev = try await DevServer(), engine = try await rig.pairedEngine(), local = try await rig.forward(dev, engine)
        await engine.wake()
        #expect(await Self.eventually { await rig.backend.connects == 2 })
        #expect(await Self.eventually { await engine.status.state == .connected })
        #expect(await engine.status.mappings.first?.localPort == local)
        #expect(try await Self.session().data(from: try Self.url("http", local)).0 == DevServer.page)

        await rig.server.stop(restarting: true)
        #expect(await Self.eventually { await engine.status.state == .reconnecting })
        #expect(await engine.status.mappings.first?.localPort == local, "Open pages keep their port")
        await rig.finish(engine)
    }
}
