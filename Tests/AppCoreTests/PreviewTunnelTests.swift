import AppCore
@testable import DirectRemote
import Foundation
import Network
import SwitchboardShared
import Testing
import TestSupport

@Suite struct PreviewTunnelTests {
    private static let host = "studio.test.ts.net:8443"

    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { lock.withLock { stored } }
        func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    private actor Backend: DirectRemoteBackend {
        /// Known now, and only after a new scan.
        private var known: [DirectDevServer] = [], new: [DirectDevServer] = []
        private(set) var refreshes = 0
        private(set) var bridges: Set<UUID> = []
        private(set) var stopped: [Int32] = []
        private static func servers(_ ports: [UInt16]) -> [DirectDevServer] {
            [DirectDevServer(chatId: "c", pid: 42, name: "vite", ports: ports.map { DirectDevServerPort(port: $0, addressKind: .ipv4Loopback, autoForward: true) }, confidence: .env)]
        }
        func know(_ ports: UInt16...) { known = Self.servers(ports) }
        func start(_ ports: UInt16...) { new = Self.servers(ports) }

        func devServers(refresh: Bool) -> [DirectDevServer] {
            if refresh { refreshes += 1; known += new; new = [] }
            return known
        }
        func stopDevServer(chat: String, pid: Int32) -> Bool {
            guard chat == "c", pid == 42 else { return false }
            stopped.append(pid)
            return true
        }
        func bridgeConnected(_ connection: UUID) { bridges.insert(connection) }
        func bridgeDisconnected(_ connection: UUID) { bridges.remove(connection) }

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

    /// A dev server that answers with what it gets, or sends without end.
    private final class DevServer: Sendable {
        private let listener: NWListener
        let connections = Box<[NWConnection]>([]), sent = Box(0)
        let port: UInt16

        init(_ address: NWEndpoint.Host = .ipv4(.loopback), floods: Bool = false) async throws {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: address, port: .any)
            let listener = try NWListener(using: parameters)
            self.listener = listener
            listener.newConnectionHandler = { [connections, sent] connection in
                connections.update { $0.append(connection) }
                connection.start(queue: .global())
                if floods { Self.flood(connection, sent) } else { Self.echo(connection) }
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
        private static func echo(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                if let data { connection.send(content: data, completion: .idempotent) }
                if !isComplete, error == nil { echo(connection) }
            }
        }
        private static func flood(_ connection: NWConnection, _ sent: Box<Int>) {
            let data = Data(count: 64 * 1024)
            connection.send(content: data, completion: .contentProcessed { error in
                guard error == nil else { return }
                sent.update { $0 += data.count }
                flood(connection, sent)
            })
        }
    }

    /// The bridge's side, with the codec it will use.
    private final class Client: @unchecked Sendable {
        let connection: NWConnection
        private var parser = DirectHTTPResponseParser()
        private var frames = DirectWSMessageAssembler(limits: .tunnel, expectsMask: false)
        init(_ port: UInt16) throws {
            connection = NWConnection(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)), using: .tcp)
            connection.start(queue: .global())
        }
        deinit { connection.cancel() }

        private func receive() async -> Data? {
            let timer = Task { [connection] in if (try? await Task.sleep(for: .seconds(10))) != nil { connection.cancel() } }
            defer { timer.cancel() }
            let data: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, _ in continuation.resume(returning: data) }
            }
            return data?.isEmpty == false ? data : nil
        }
        func request(_ method: String, _ target: String, _ headers: [(String, String)], body: Data = Data()) async throws -> DirectHTTPResponse {
            var fields = DirectHTTPHeaders()
            for (name, value) in [("Host", PreviewTunnelTests.host)] + headers { try fields.add(name, value) }
            connection.send(content: DirectHTTPRequest(method: method, target: target, headers: fields, body: body).serialized(), completion: .idempotent)
            while true {
                if let response = try parser.next() {
                    if response.status == 101 { frames.append(parser.takeRemaining()) }
                    return response
                }
                parser.append(try #require(await receive(), "no response"))
            }
        }
        func send(_ opcode: DirectWSOpcode, _ payload: Data) {
            connection.send(content: DirectWSFrame(opcode: opcode, payload: payload).encoded(mask: [1, 2, 3, 4]), completion: .idempotent)
        }
        /// The next event except pings; nil at the end of the stream.
        func event() async throws -> DirectWSEvent? {
            while true {
                while let event = try frames.next() { if case .ping = event { continue } else { return event } }
                guard let data = await receive() else { return nil }
                frames.append(data)
            }
        }
        func bytes(_ count: Int) async throws -> Data {
            var result = Data()
            while result.count < count {
                guard case .binary(let data) = try await event() else { Issue.record("The tunnel ended"); break }
                result += data
            }
            return result
        }
    }

    private struct Rig {
        let auth: DirectRemoteAuth, server: DirectRemoteServer, backend: Backend, port: UInt16, bridge: UUID, key: Data

        func signed(_ method: String, _ target: String, body: Data) -> [(String, String)] {
            let time = String(Int(Date().timeIntervalSince1970)), nonce = UUID().uuidString
            return [(DirectRemoteProtocol.bridgeIDHeader, bridge.uuidString), (DirectRemoteProtocol.timestampHeader, time), (DirectRemoteProtocol.nonceHeader, nonce),
                    (DirectRemoteProtocol.signatureHeader, DirectHMAC.requestSignature(key: key, method: method, pathAndQuery: target, hostOrigin: "https://" + PreviewTunnelTests.host,
                                                                                       timestamp: time, nonce: nonce, body: body))]
        }
        func upgradeHeaders(_ target: String, socketKey: String) -> [(String, String)] {
            let time = String(Int(Date().timeIntervalSince1970))
            return PreviewTunnelTests.handshake(socketKey) + [
                (DirectRemoteProtocol.bridgeIDHeader, bridge.uuidString), (DirectRemoteProtocol.timestampHeader, time),
                (DirectRemoteProtocol.signatureHeader, DirectHMAC.upgradeSignature(key: key, pathAndQuery: target, hostOrigin: "https://" + PreviewTunnelTests.host,
                                                                                   timestamp: time, webSocketKey: socketKey))]
        }
        /// Opens a tunnel and checks the server's proof on the answer, a refusal included.
        func tunnel(_ dev: UInt16) async throws -> (client: Client, response: DirectHTTPResponse) {
            let client = try Client(port), key = PreviewTunnelTests.socketKey(), target = DirectRemoteProtocol.previewTunnelPath + "?port=\(dev)"
            let response = try await client.request("GET", target, upgradeHeaders(target, socketKey: key))
            let proof = try #require(response.headers[DirectRemoteProtocol.serverSignatureHeader])
            #expect(DirectHMAC.verifyServer(proof, key: self.key, nonce: key, status: response.status, environmentId: try await auth.environmentId()))
            return (client, response)
        }
        func refusal(_ dev: UInt16) async throws -> String {
            let response = try await tunnel(dev).response
            #expect(response.headers[DirectRemoteProtocol.tunnelPortRefusedHeader] == "1")
            return "\(response.status) " + (try JSONDecoder().decode(DirectErrorResponse.self, from: response.body).errorCode)
        }
        func post(_ path: String, _ body: some Encodable) async throws -> DirectHTTPResponse {
            let data = try JSONEncoder().encode(body)
            return try await Client(port).request("POST", path, signed("POST", path, body: data), body: data)
        }
        func ensure(_ dev: UInt16) async throws -> DirectPreviewPortStatus {
            try JSONDecoder().decode(DirectPreviewEnsureResponse.self, from: await post(DirectRemoteProtocol.previewEnsurePath, DirectPreviewEnsureRequest(port: dev)).body).status
        }
        func approve(_ dev: UInt16) async throws -> DirectPreviewPortStatus {
            try JSONDecoder().decode(DirectPreviewApprovePortResponse.self, from: await post(DirectRemoteProtocol.previewApprovePath, DirectPreviewApprovePortRequest(port: dev)).body).status
        }
    }

    private static func socketKey() -> String { Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString() }
    private static func handshake(_ key: String) -> [(String, String)] {
        [("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Version", "13"), ("Sec-WebSocket-Key", key)]
    }

    /// The dev servers of these tests run in this process, which the real inspector refuses as Switchboard itself.
    private func rig(maxStreams: Int = 64, stall: Duration = .seconds(30), listeners: @escaping @Sendable (UInt16) -> [ProcessRecord] = { _ in [] }) async throws -> Rig {
        let stored = Box<Data?>(nil)
        let auth = DirectRemoteAuth(storage: RemoteSessionStorage(read: { _ in stored.value }, write: { data, _ in stored.update { $0 = data } }))
        var timing = PreviewTunnelHandler.Timing()
        timing.stall = stall
        let previews = PreviewTunnelHandler(listeners: listeners, maxStreams: maxStreams, timing: timing), backend = Backend()
        let server = DirectRemoteServer(auth: auth, webDist: DirectWebDist(root: URL(fileURLWithPath: "/nonexistent")), previews: previews, lifecycle: DirectRemoteLifecycle())
        let port = try await server.start()
        await server.setPublicOrigin("https://" + Self.host)
        await server.setBackend(backend)
        let bridge = try await auth.pairBridge(code: await auth.mintPairingCode().code, deviceName: "MacBook")
        let base64 = bridge.bridgeAuthKey.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        return Rig(auth: auth, server: server, backend: backend, port: port, bridge: bridge.bridgeId, key: try #require(Data(base64Encoded: base64)))
    }
    private func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 { if await condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return false
    }

    // MARK: client codec

    @Test func responsesAreReadLikeTheServerWritesThem() throws {
        var parser = DirectHTTPResponseParser()
        let first = try DirectHTTPResponse(status: 429, headers: ["X-A": "b"], body: Data("abc".utf8)), second = try DirectHTTPResponse(status: 204)
        #expect(String(decoding: first.serialized(), as: UTF8.self).hasPrefix("HTTP/1.1 429 Too Many Requests\r\n"))
        let frame = DirectWSFrame(opcode: .binary, payload: Data([1, 2])).encoded()
        var responses: [DirectHTTPResponse] = []
        for byte in first.serialized() + second.serialized() + (try DirectHTTPResponse(status: 101, headers: ["Content-Length": "9"])).serialized() + frame {
            parser.append(Data([byte]))
            while let response = try parser.next() { responses.append(response) }
        }
        #expect(responses.map(\.status) == [429, 204, 101])
        #expect(responses[0].body == first.body && responses[0].headers["x-a"] == "b" && responses[2].body.isEmpty)
        #expect(parser.takeRemaining() == frame)
    }

    @Test(arguments: ["HTTP/1.1 200 OK\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\n", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n",
                      "HTTP/1.1 200 OK\r\nContent-Length: 99999999\r\n\r\n", "HTTP/1.0 200 OK\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 +20 OK\r\nContent-Length: 0\r\n\r\n", "x\r\n\r\n"])
    func ambiguousResponsesAreRefused(_ text: String) {
        var parser = DirectHTTPResponseParser()
        parser.append(Data(text.utf8))
        #expect(throws: DirectHTTPError.self) { try parser.next() }
    }

    @Test func requestsSurviveTheServersParser() throws {
        for (method, body) in [("GET", ""), ("POST", "{}"), ("POST", "")] {
            var headers = DirectHTTPHeaders(), parser = DirectHTTPRequestParser()
            try headers.add("Host", "h")
            parser.append(DirectHTTPRequest(method: method, target: "/a?b", headers: headers, body: Data(body.utf8)).serialized())
            let parsed = try #require(try parser.next())
            #expect(parsed.method == method && parsed.target == "/a?b" && parsed.body == Data(body.utf8))
            #expect(parsed.headers["Content-Length"] == (method == "GET" ? nil : String(body.count)))
        }
    }

    // MARK: access

    @Test(.tags(.critical)) func onlyABridgeOpensTunnels() async throws {
        let rig = try await rig(), dev = try await DevServer(), target = DirectRemoteProtocol.previewTunnelPath + "?port=\(dev.port)"
        await rig.backend.know(dev.port)
        let web = try await rig.auth.pairWeb(code: await rig.auth.mintPairingCode().code, deviceName: "Safari")
        let cookie = ("Cookie", "sb_direct_session=" + web.sessionToken), origin = (DirectRemoteProtocol.originTokenHeader, web.originToken)
        func open(_ headers: [(String, String)]) async throws -> (Int, String) {
            let response = try await Client(rig.port).request("GET", target, headers)
            return (response.status, try JSONDecoder().decode(DirectErrorResponse.self, from: response.body).errorCode)
        }
        let signed = rig.upgradeHeaders(target, socketKey: Self.socketKey())
        for headers in [[], [cookie], [cookie, origin], signed + [cookie], signed + [origin]] {
            #expect(try await open((headers.isEmpty ? Self.handshake(Self.socketKey()) : []) + headers) == (403, "bridge_only"))
        }
        #expect(dev.connections.value.isEmpty)
        #expect(try await open(signed.map { $0.0 == DirectRemoteProtocol.signatureHeader ? ($0.0, String(repeating: "0", count: 64)) : $0 }) == (401, "unauthorized"))
        // The signature covers the port.
        let other = rig.upgradeHeaders(DirectRemoteProtocol.previewTunnelPath + "?port=1", socketKey: Self.socketKey())
        #expect(try await open(other) == (401, "unauthorized"))
        for path in [DirectRemoteProtocol.previewEnsurePath, DirectRemoteProtocol.previewApprovePath] {
            let body = Data("{\"port\":\(dev.port)}".utf8)
            #expect(try await Client(rig.port).request("POST", path, [cookie, origin], body: body).status == 403)
        }
        #expect(try await Client(rig.port).request("GET", target, signed).status == 101, "Refusals did not use the signature up")
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func unknownPortsNeedAScanOrAConfirmation() async throws {
        let rig = try await rig(), dev = try await DevServer(), manual = try await DevServer()
        #expect(try await rig.refusal(dev.port) == "404 approval_required")
        await rig.backend.start(dev.port)
        #expect(try await rig.ensure(dev.port) == .ready)
        #expect(await rig.backend.refreshes == 1)
        #expect(try await rig.tunnel(dev.port).response.status == 101)

        #expect(try await rig.ensure(manual.port) == .approvalRequired)
        #expect(try await rig.approve(manual.port) == .ready)
        #expect(try await rig.ensure(manual.port) == .ready)
        #expect(try await rig.tunnel(manual.port).response.status == 101)
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func aConfirmationDoesNotOpenDeniedPorts() async throws {
        let dangerous = Box<[UInt16: ProcessRecord]>([:])
        let rig = try await rig(listeners: { port in dangerous.value[port].map { [$0] } ?? [] })
        func process(_ pid: Int32, _ path: String) -> ProcessRecord { ProcessRecord(pid: pid, parent: 1, started: Date(), path: path, command: "") }
        dangerous.update {
            $0 = [40_001: process(getpid(), "/x"), 40_002: process(7, "/A/nono"), 40_003: process(8, "/A/Google Chrome for Testing.app/Contents/MacOS/x")]
        }
        for port in [22, 1023, 5000, 5900, 7000, 9222, 9223, 9229, 9230, 40_001, 40_002, 40_003, rig.port] {
            await rig.backend.know(port)
            #expect(try await rig.ensure(port) == .denied, "\(port)")
            #expect(try await rig.approve(port) == .denied, "\(port)")
            #expect(try await rig.refusal(port) == "404 port_denied", "\(port)")
        }
        await rig.server.stop()
    }

    // MARK: streams

    @Test(.tags(.critical)) func bytesPassBothWaysInBoundedFrames() async throws {
        let rig = try await rig()
        for address in [NWEndpoint.Host.ipv4(.loopback), .ipv6(.loopback)] {
            let dev = try await DevServer(address)
            await rig.backend.know(dev.port)
            let (client, response) = try await rig.tunnel(dev.port)
            #expect(response.status == 101)
            // The client's decoder refuses frames above 64 KiB.
            let data = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
            for start in stride(from: 0, to: data.count, by: 60_000) { client.send(.binary, data[start..<min(start + 60_000, data.count)]) }
            #expect(try await client.bytes(data.count) == data)
            client.send(.ping, Data([5]))
            #expect(try await client.event() == .pong)
            dev.stop()
            guard case .close = try await client.event() else { Issue.record("The tunnel outlived the server"); return }
        }
        await rig.server.stop()
    }

    @Test func aClosedPortIsAPlain404() async throws {
        let rig = try await rig(), dev = try await DevServer()
        dev.stop()
        await rig.backend.know(dev.port)
        #expect(await eventually { !AgentServers.listeningPorts(getpid()).contains(dev.port) })
        #expect(try await rig.refusal(dev.port) == "404 port_refused")
        await rig.server.stop()
    }

    @Test func tooLargeFramesAndTextEndTheTunnel() async throws {
        let rig = try await rig(), dev = try await DevServer()
        await rig.backend.know(dev.port)
        let large = try await rig.tunnel(dev.port).client, text = try await rig.tunnel(dev.port).client
        large.send(.binary, Data(count: 64 * 1024 + 1))
        #expect(try await large.event() == .close(1009))
        text.send(.text, Data("x".utf8))
        #expect(try await text.event() == .close(1002))
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func streamsAreLimitedAndEndWithTheBridge() async throws {
        let rig = try await rig(), dev = try await DevServer()
        await rig.backend.know(dev.port)
        var open: [Client] = []
        for _ in 0..<64 {
            let (client, response) = try await rig.tunnel(dev.port)
            #expect(response.status == 101)
            open.append(client)
        }
        #expect(try await rig.refusal(dev.port) == "429 tunnel_limit")
        open.removeLast().connection.cancel()
        #expect(await eventually { (try? await rig.tunnel(dev.port).response.status) == 101 })

        #expect(try await rig.auth.revokeBridge(rig.bridge))
        for client in open { #expect(try await client.event() == .close(4001)) }
        let target = DirectRemoteProtocol.previewTunnelPath + "?port=\(dev.port)"
        #expect(try await Client(rig.port).request("GET", target, rig.upgradeHeaders(target, socketKey: Self.socketKey())).status == 401)
        await rig.server.stop()
    }

    @Test func aBridgeThatDoesNotReadHoldsTheServerBackAndIsDropped() async throws {
        let rig = try await rig(stall: .seconds(1)), dev = try await DevServer(floods: true)
        await rig.backend.know(dev.port)
        let client = try await rig.tunnel(dev.port).client
        // The stall limit ends the connection, and with it the endless answer.
        #expect(await eventually {
            switch dev.connections.value.first?.state {
            case .failed, .cancelled: true
            default: false
            }
        })
        #expect(dev.sent.value < 32 * 1024 * 1024, "sent \(dev.sent.value)")
        withExtendedLifetime(client) {}
        await rig.server.stop()
    }

    // MARK: dev servers

    @Test func bridgesGetTheServerListAndStopServers() async throws {
        let rig = try await rig(), client = try Client(rig.port), key = Self.socketKey(), path = "/api/v1/events"
        #expect(try await client.request("GET", path, rig.upgradeHeaders(path, socketKey: key)).status == 101)
        guard case .text = try await client.event() else { Issue.record("no hello_ack"); return }
        #expect(await eventually { await rig.backend.bridges.count == 1 })
        rig.server.send(DirectEventsPacket(type: "changed", payload: [:]), to: nil)
        rig.server.send(DirectEventsPacket(type: DirectEventsPacket.serversUpdated, payload: ["data": "x"]), to: await rig.backend.bridges)
        #expect(try await client.event() == .text(#"{"payload":{"data":"x"},"type":"servers.updated"}"#))

        let stop = DirectRemoteProtocol.stopDevServerPath
        #expect(try await rig.post(stop, DirectStopDevServerRequest(chatId: "other", pid: 42)).status == 404)
        #expect(try await rig.post(stop, DirectStopDevServerRequest(chatId: "c", pid: 42)).status == 204)
        let web = try await rig.auth.pairWeb(code: await rig.auth.mintPairingCode().code, deviceName: "Safari")
        let cookie = ("Cookie", "sb_direct_session=" + web.sessionToken), body = Data(#"{"chatId":"c","pid":42}"#.utf8)
        #expect(try await Client(rig.port).request("POST", stop, [cookie], body: body).status == 401)
        #expect(try await Client(rig.port).request("POST", stop, [cookie, (DirectRemoteProtocol.originTokenHeader, web.originToken)], body: body).status == 204)
        #expect(await rig.backend.stopped == [42, 42])
        client.connection.cancel()
        #expect(await eventually { await rig.backend.bridges.isEmpty })
        await rig.server.stop()
    }
}
