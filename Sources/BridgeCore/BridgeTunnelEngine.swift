import CryptoKit
import Foundation
import Network
import os
import Security
import SwitchboardShared

// The bridge's side of the Direct Tailscale connection: signs every request, checks the server's proof on every answer and carries
// local TCP connections to dev servers of the Mac Studio.

// MARK: pairing

/// The address of the Mac Studio as `tailscale serve` publishes it.
public struct BridgeServerAddress: Codable, Equatable, Sendable {
    public let host: String
    public let port: UInt16

    /// `mac.example.ts.net`, with an optional port, or a whole `https://` link.
    public init?(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: text.contains("://") ? text : "https://" + text), parts.scheme?.lowercased() == "https",
              parts.user == nil, parts.password == nil, let host = parts.host?.lowercased(), !host.isEmpty,
              host.utf8.allSatisfy({ "abcdefghijklmnopqrstuvwxyz0123456789-.".utf8.contains($0) }),
              let port = UInt16(exactly: parts.port ?? 443), port > 0 else { return nil }
        self.host = host; self.port = port
    }

    /// The value of `Host`; both ends sign `origin`, which is made from it.
    var authority: String { port == 443 ? host : "\(host):\(port)" }
    public var origin: String { "https://" + authority }
}

/// The result of pairing. `bridgeAuthKey` signs; it is never sent.
public struct BridgePairing: Codable, Equatable, Sendable {
    public var address: BridgeServerAddress
    public var environmentId: String
    public var bridgeId: UUID
    public var bridgeAuthKey: Data

    public init(address: BridgeServerAddress, environmentId: String, bridgeId: UUID, bridgeAuthKey: Data) {
        self.address = address; self.environmentId = environmentId; self.bridgeId = bridgeId; self.bridgeAuthKey = bridgeAuthKey
    }
}

/// Where the pairing is kept; tests replace the Keychain.
public struct BridgePairingStore: Sendable {
    /// `AppIdentity.keychainBridgeService`, which this module cannot link.
    public static let keychainService = "Switchboard.Bridge.v1"
    var read: @Sendable () throws -> BridgePairing?
    var write: @Sendable (BridgePairing?) throws -> Void

    public init(read: @escaping @Sendable () throws -> BridgePairing?, write: @escaping @Sendable (BridgePairing?) throws -> Void) {
        self.read = read; self.write = write
    }

    public static let keychain: Self = {
        let item: @Sendable () -> [String: Any] = {
            [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: keychainService, kSecAttrAccount as String: "pairing"]
        }
        return Self(read: {
            var query = item(), result: CFTypeRef?
            query[kSecReturnData as String] = true
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data else { throw BridgeKeychainError(status: status) }
            return try JSONDecoder().decode(BridgePairing.self, from: data)
        }, write: { pairing in
            var status: OSStatus
            if let pairing {
                let data = try JSONEncoder().encode(pairing)
                status = SecItemUpdate(item() as CFDictionary, [kSecValueData as String: data] as CFDictionary)
                if status == errSecItemNotFound {
                    var new = item()
                    new[kSecValueData as String] = data
                    new[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                    status = SecItemAdd(new as CFDictionary, nil)
                }
            } else {
                status = SecItemDelete(item() as CFDictionary)
                if status == errSecItemNotFound { status = errSecSuccess }
            }
            guard status == errSecSuccess else { throw BridgeKeychainError(status: status) }
        })
    }()

    private static let queue = DispatchQueue(label: "switchboard.bridge.keychain")
    /// The Keychain can wait for a password dialog.
    fileprivate static func run<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }
}

public struct BridgeKeychainError: Error, Equatable, Sendable { public let status: OSStatus }

// MARK: state

public enum BridgeConnectionState: Equatable, Sendable {
    case unpaired, connecting, connected, reconnecting
    /// The answer has no valid proof of the pairing key: something else may stand at the address.
    case challengeFailed
    /// The server refuses the pairing, or this Mac's clock is wrong.
    case authRevoked
    case updateRequired(DirectVersionStatus)
}

public struct BridgeStatus: Equatable, Sendable {
    public var state = BridgeConnectionState.unpaired
    public var server: BridgeServerAddress?
    public var mappings: [DirectBridgePortMapping] = []
    /// The last refusal by remote port, until a tunnel to it opens.
    public var refusals: [UInt16: DirectTunnelRefusal] = [:]
    public init() {}
}

public enum BridgeEvent: Equatable, Sendable {
    case status(BridgeStatus)
    /// Sent once when the state begins; automatic retries that fail again stay silent.
    case challengeFailed
    /// A browser of this Mac asks to open something; `acknowledge` answers it.
    case open(DirectBridgeOpenCommand)
}

public enum BridgePairError: Error, Equatable, Sendable {
    case wrongCode, unreachable
    case updateRequired(DirectVersionStatus)
    case storage
}

public enum BridgeOpenResult: Equatable, Sendable {
    /// `isNoticeDue`: tell the user, once, that another program holds the port.
    case opened(DirectBridgePortMapping, isNoticeDue: Bool)
    /// No agent started this server; `approvePreview` after the user confirms.
    case approvalRequired
    case denied, failed
}

public enum BridgeTransport: Sendable {
    case tls
    /// Without TLS and `tailscale serve`, for tests on one Mac. It dials only 127.0.0.1, so nothing leaves the Mac in the clear.
    case loopback(port: UInt16)
}

enum BridgeFailure: Error, Equatable {
    case lost, challengeFailed
    /// Proven when it came through a connection whose server had shown its proof.
    case revoked(isProven: Bool)
    case updateRequired(DirectVersionStatus)
}

public struct BridgeTiming: Sendable {
    public var handshake: Duration = .seconds(10)
    public var pairing: Duration = .seconds(30)
    public var ping: Duration = .seconds(15)
    public var pong: Duration = .seconds(8)
    /// The server pings every 10 s; a longer silence is a dead connection.
    public var idle: Duration = .seconds(DirectHTTPLimits.idleTimeout)
    /// How long a side that does not read may hold up the other one.
    public var stall: Duration = .seconds(30)
    public var challengeRetry: Duration = .seconds(60)
    public var minBackoff: Duration = .seconds(1)
    public var maxBackoff: Duration = .seconds(30)
    public init() {}
}

// MARK: engine

public actor BridgeTunnelEngine {
    public struct Configuration: Sendable {
        public var transport = BridgeTransport.tls
        public var deviceName: String
        public var version = BridgeVersionInfo.current()
        public var ports = PortConflictResolver.Settings()
        public var timing = BridgeTiming()
        public init(deviceName: String) { self.deviceName = deviceName }
    }

    private let configuration: Configuration
    private let store: BridgePairingStore
    private let verifier: LocalSocketOwnerVerifier
    private let eventsContinuation: AsyncStream<BridgeEvent>.Continuation
    /// For one reader.
    public nonisolated let events: AsyncStream<BridgeEvent>
    public private(set) var status = BridgeStatus() {
        didSet { if status != oldValue { eventsContinuation.yield(.status(status)) } }
    }

    private var client: BridgeClient?
    private var resolver: PortConflictResolver?
    private var connection: Task<Void, Never>?
    private var pause: Task<Void, Never>?
    private var mappingChanges: Task<Void, Never>?
    private var control: BridgeChannel?
    private var tunnels: [UUID: Task<Void, Never>] = [:]
    /// A tunnel got an answer without a valid proof.
    private var isTunnelChallengeFailed = false
    private var isChallengeReported = false
    private var lastReceived = ContinuousClock.now

    public init(configuration: Configuration, store: BridgePairingStore = .keychain, verifier: LocalSocketOwnerVerifier = LocalSocketOwnerVerifier()) {
        self.configuration = configuration; self.store = store; self.verifier = verifier
        (events, eventsContinuation) = AsyncStream.makeStream()
    }

    // MARK: control

    /// Connects with the stored pairing, if there is one.
    public func start() async throws {
        guard client == nil else { return }
        let store = store
        guard let pairing = try await BridgePairingStore.run({ try store.read() }), client == nil else { return }
        begin(pairing)
    }

    /// Replaces an earlier pairing only after the new one works.
    public func pair(address: BridgeServerAddress, code: String) async throws(BridgePairError) {
        let pairing = try await requestPairing(address, code)
        let store = store
        do { try await BridgePairingStore.run { try store.write(pairing) } } catch { throw .storage }
        await stop()
        begin(pairing)
    }

    /// Removes the pairing from this Mac. The Mac Studio keeps its record until the user revokes it there.
    public func forget() async throws {
        await stop()
        let store = store
        try await BridgePairingStore.run { try store.write(nil) }
    }

    /// Closes the ports, the tunnels and the connection.
    public func stop() async {
        let running = [connection, mappingChanges].compactMap { $0 } + tunnels.values, resolver = resolver
        client = nil; self.resolver = nil; connection = nil; mappingChanges = nil; tunnels = [:]
        pause?.cancel()
        running.forEach { $0.cancel() }
        await resolver?.closeAll()
        for task in running { await task.value }
        if client == nil { status = BridgeStatus() }
    }

    /// The user's Retry, or a network that is back. Does nothing while connected.
    public func retry(byUser: Bool = true) {
        if byUser { isChallengeReported = false }
        if let pause { pause.cancel(); return }
        switch status.state {
        case .authRevoked where byUser, .updateRequired where byUser: if let client { connect(client) }
        default: break
        }
    }

    /// After sleep the old connection may look open for a long time.
    public func wake() {
        control?.cancel()
        retry(byUser: false)
    }

    private func begin(_ pairing: BridgePairing) {
        let client = BridgeClient(pairing: pairing, transport: configuration.transport, timing: configuration.timing)
        let resolver = PortConflictResolver(environmentId: pairing.environmentId, settings: configuration.ports) { [weak self] local, pair, port in
            Task { if let self { await self.accept(local, pair, port) } else { local.close() } }
        }
        self.client = client; self.resolver = resolver
        isChallengeReported = false
        status = BridgeStatus()
        status.server = pairing.address
        mappingChanges = Task { [weak self] in
            for await mappings in resolver.changes { await self?.publish(mappings) }
        }
        connect(client)
    }

    private func requestPairing(_ address: BridgeServerAddress, _ code: String) async throws(BridgePairError) -> BridgePairing {
        let response: DirectHTTPResponse
        do {
            var headers = DirectHTTPHeaders()
            try headers.add("Host", address.authority)
            try headers.add("Content-Type", "application/json")
            try headers.add("Connection", "close")
            let body = try DirectRemoteProtocol.encoder().encode(DirectPairRequest(code: code, kind: .bridge, deviceName: configuration.deviceName))
            let request = DirectHTTPRequest(method: "POST", target: "/api/v1/pair", headers: headers, body: body)
            let channel = BridgeChannel(address, configuration.transport, stall: configuration.timing.stall)
            defer { channel.cancel() }
            (response, _) = try await channel.exchange(request, timeout: configuration.timing.pairing)
        } catch { throw .unreachable }
        guard response.status == 200 else { throw response.status == 401 ? .wrongCode : .unreachable }
        // Read alone first: another version may have changed the rest.
        guard let version = try? JSONDecoder().decode(ServerVersion.self, from: response.body) else { throw .unreachable }
        if let mismatch = version.mismatch(with: configuration.version.protocolVersion) { throw .updateRequired(mismatch) }
        guard let answer = try? DirectRemoteProtocol.decoder().decode(DirectPairResponse.self, from: response.body), let id = answer.bridgeId,
              let key = answer.bridgeAuthKey.flatMap(Self.key) else { throw .unreachable }
        return BridgePairing(address: address, environmentId: answer.environmentId, bridgeId: id, bridgeAuthKey: key)
    }

    private static func key(base64URL text: String) -> Data? {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let key = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
        return key?.count == SHA256.byteCount ? key : nil
    }

    // MARK: connection

    private func connect(_ client: BridgeClient) {
        connection = Task { await self.stayConnected(client) }
    }

    private func stayConnected(_ client: BridgeClient) async {
        var attempt = 0
        while !Task.isCancelled {
            status.state = attempt == 0 ? .connecting : status.state == .challengeFailed ? .connecting : .reconnecting
            let failure: BridgeFailure
            do { try await session(client); failure = .lost } catch { failure = error as? BridgeFailure ?? .lost }
            guard !Task.isCancelled else { return }
            if status.state == .connected { attempt = 0 }
            attempt += 1
            switch failure {
            case .lost:
                // The ports stay: a restart of the Mac Studio's app must not break open pages.
                status.state = .reconnecting
                await wait(backoff(attempt))
            case .challengeFailed:
                await release()
                guard !Task.isCancelled else { return }
                status.state = .challengeFailed
                if !isChallengeReported { isChallengeReported = true; eventsContinuation.yield(.challengeFailed) }
                await wait(configuration.timing.challengeRetry)
            case .revoked(let isProven):
                await release()
                // A plain 401 has no proof and also comes when a clock is wrong, so it must not destroy the pairing.
                if isProven { let store = store; try? await BridgePairingStore.run { try store.write(nil) } }
                guard !Task.isCancelled else { return }
                status.state = .authRevoked
                return
            case .updateRequired(let version):
                await release()
                guard !Task.isCancelled else { return }
                status.state = .updateRequired(version)
                return
            }
        }
    }

    /// The server is not trusted any more: nothing may go to it.
    private func release() async {
        tunnels.values.forEach { $0.cancel() }
        await resolver?.closeAll()
    }

    private func backoff(_ attempt: Int) -> Duration {
        let timing = configuration.timing
        return min(timing.maxBackoff, timing.minBackoff * (1 << min(attempt - 1, 10))) * Double.random(in: 0.5...1)
    }

    /// `retry` ends the wait early.
    private func wait(_ duration: Duration) async {
        let sleep = Task { _ = try? await Task.sleep(for: duration) }
        pause = sleep
        await withTaskCancellationHandler { await sleep.value } onCancel: { sleep.cancel() }
        pause = nil
    }

    /// One connection, from the version check to its end.
    private func session(_ client: BridgeClient) async throws {
        let bootstrap = try await client.request("GET", "/api/v1/bootstrap")
        guard bootstrap.status == 200, let version = try? JSONDecoder().decode(ServerVersion.self, from: bootstrap.body) else { throw BridgeFailure.lost }
        if let mismatch = version.mismatch(with: configuration.version.protocolVersion) { throw BridgeFailure.updateRequired(mismatch) }

        let (channel, response, early) = try await client.upgrade("/api/v1/events")
        defer { channel.cancel(); control = nil }
        guard response.status == 101 else { throw BridgeFailure.lost }
        control = channel
        isTunnelChallengeFailed = false
        lastReceived = .now
        let helloTimer = channel.cancelTimer(configuration.timing.handshake)
        let pings = Task { await self.keepAlive(channel) }
        defer { helloTimer.cancel(); pings.cancel() }
        var assembler = DirectWSMessageAssembler(limits: .control, expectsMask: false)
        assembler.append(early)
        while true {
            while let event = try assembler.next() {
                switch event {
                case .ping(let payload): channel.offer(.pong, payload)
                case .pong, .binary: break
                case .close(let code): throw code == DirectWSCloseCode.unauthorized ? BridgeFailure.revoked(isProven: true) : BridgeFailure.lost
                case .text(let text):
                    if status.state == .connected { await receive(text); continue }
                    guard let hello = try? DirectRemoteProtocol.decoder().decode(DirectEventsMessage.self, from: Data(text.utf8)),
                          hello.type == DirectEventsMessage.helloAck, hello.environmentId == client.pairing.environmentId else { throw BridgeFailure.lost }
                    helloTimer.cancel()
                    isChallengeReported = false
                    status.state = .connected
                    await sendMappings()
                }
            }
            let data = try? await channel.receive(timeout: configuration.timing.idle)
            if isTunnelChallengeFailed { throw BridgeFailure.challengeFailed }
            guard let data else { throw BridgeFailure.lost }
            lastReceived = .now
            assembler.append(data)
        }
    }

    private func keepAlive(_ channel: BridgeChannel) async {
        while (try? await Task.sleep(for: configuration.timing.ping)) != nil {
            let sent = ContinuousClock.now
            channel.offer(.ping, Data())
            guard (try? await Task.sleep(for: configuration.timing.pong)) != nil else { return }
            if lastReceived < sent { channel.cancel(); return }
        }
    }

    private func receive(_ text: String) async {
        let decoder = DirectRemoteProtocol.decoder()
        guard let packet = try? decoder.decode(DirectEventsPacket.self, from: Data(text.utf8)), let data = packet.payload["data"].map({ Data($0.utf8) }) else { return }
        switch packet.type {
        case DirectEventsPacket.serversUpdated:
            guard let payload = try? decoder.decode(DirectServersUpdatedPayload.self, from: data) else { return }
            await resolver?.update(payload.servers)
        case DirectEventsPacket.bridgeOpen:
            guard let command = try? decoder.decode(DirectBridgeOpenCommand.self, from: data) else { return }
            eventsContinuation.yield(.open(command))
        default: return
        }
    }

    /// The answer to `BridgeEvent.open`. Without a connection it is dropped: the browser has its own time limit.
    public func acknowledge(_ ack: DirectBridgeOpenAck) {
        guard status.state == .connected, let control, let packet = Self.packet(DirectEventsPacket.bridgeOpenAck, ack) else { return }
        control.offer(.text, packet)
    }

    private static func packet(_ type: String, _ payload: some Encodable) -> Data? {
        let encoder = DirectRemoteProtocol.encoder()
        return (try? encoder.encode(payload)).flatMap { try? encoder.encode(DirectEventsPacket(type: type, payload: ["data": String(decoding: $0, as: UTF8.self)])) }
    }

    private func publish(_ mappings: [DirectBridgePortMapping]) async {
        guard client != nil else { return }
        status.mappings = mappings
        let ports = Set(mappings.map(\.remotePort))
        status.refusals = status.refusals.filter { ports.contains($0.key) }
        await sendMappings()
    }

    private func sendMappings() async {
        guard status.state == .connected, let control, let client else { return }
        let payload = DirectBridgeTunnelsPayload(bridgeDeviceId: client.pairing.bridgeId, deviceName: configuration.deviceName, mappings: status.mappings)
        guard let packet = Self.packet(DirectEventsPacket.bridgeTunnels, payload) else { return }
        // A server that does not read ends the connection, and the next one starts with the mappings.
        try? await control.write(DirectWSFrame(opcode: .text, payload: packet))
    }

    /// Where a terminal for this chat starts; nil when the Mac Studio does not share the chat or does not answer.
    /// A link can start the bridge, so this does not wait for the events connection.
    public func terminalTarget(chat: String) async -> DirectBridgeTerminalTarget? {
        var query = URLComponents()
        query.path = DirectRemoteProtocol.bridgeTerminalTargetPath
        query.queryItems = [URLQueryItem(name: "chat", value: chat)]
        guard let client, let target = query.string else { return nil }
        do {
            let response = try await client.request("GET", target)
            return response.status == 200 ? try DirectRemoteProtocol.decoder().decode(DirectBridgeTerminalTarget.self, from: response.body) : nil
        } catch {
            if error as? BridgeFailure == .challengeFailed { reportChallenge(client) }
            return nil
        }
    }

    // MARK: ports

    /// The user opens a port of the Mac Studio.
    public func openPreview(_ port: UInt16) async -> BridgeOpenResult {
        guard let resolver else { return .failed }
        if status.refusals[port] == nil, await resolver.isForwarding(port) { return await open(port, resolver) }
        let answer = await post(DirectRemoteProtocol.previewEnsurePath, DirectPreviewEnsureRequest(port: port), DirectPreviewEnsureResponse.self)
        return await finish(port, answer?.status, resolver)
    }

    /// Only after the user confirmed this port.
    public func approvePreview(_ port: UInt16) async -> BridgeOpenResult {
        guard let resolver else { return .failed }
        let answer = await post(DirectRemoteProtocol.previewApprovePath, DirectPreviewApprovePortRequest(port: port), DirectPreviewApprovePortResponse.self)
        return await finish(port, answer?.status, resolver)
    }

    /// "Release Port P (Use Fallback)".
    public func setReleased(_ port: UInt16, _ isReleased: Bool) async { await resolver?.setReleased(port, isReleased) }
    public func stopForwarding(_ port: UInt16) async { await resolver?.stop(port) }

    private func finish(_ port: UInt16, _ answer: DirectPreviewPortStatus?, _ resolver: PortConflictResolver) async -> BridgeOpenResult {
        switch answer {
        case .ready:
            status.refusals[port] = nil
            return await open(port, resolver)
        case .approvalRequired: return .approvalRequired
        case .denied: return .denied
        case nil: return .failed
        }
    }

    private func open(_ port: UInt16, _ resolver: PortConflictResolver) async -> BridgeOpenResult {
        // The connection may have ended while the server answered.
        guard self.resolver === resolver, status.state == .connected else { return .failed }
        let (mapping, isNoticeDue) = await resolver.open(port)
        return mapping.localPort == 0 ? .failed : .opened(mapping, isNoticeDue: isNoticeDue)
    }

    private func post<Answer: Decodable>(_ path: String, _ body: some Encodable, _ type: Answer.Type) async -> Answer? {
        guard status.state == .connected, let client, let body = try? DirectRemoteProtocol.encoder().encode(body) else { return nil }
        do {
            let response = try await client.request("POST", path, body: body)
            return response.status == 200 ? try DirectRemoteProtocol.decoder().decode(type, from: response.body) : nil
        } catch {
            if error as? BridgeFailure == .challengeFailed { reportChallenge(client) }
            return nil
        }
    }

    /// Ends the connection; its reader turns the flag into the state.
    private func reportChallenge(_ source: BridgeClient) {
        guard client?.pairing == source.pairing, let control else { return }
        isTunnelChallengeFailed = true
        control.cancel()
    }

    // MARK: tunnels

    private func accept(_ local: LocalStream, _ pair: LocalSocketPair, _ port: UInt16) {
        guard let client else { local.close(); return }
        let id = UUID()
        tunnels[id] = Task { [verifier] in
            defer { local.close(); self.tunnels[id] = nil }
            guard await verifier.isAllowed(pair), !Task.isCancelled else { return }
            do {
                let (channel, response, early) = try await client.upgrade(DirectRemoteProtocol.previewTunnelPath + "?port=\(port)")
                defer { channel.cancel() }
                guard response.status == 101 else {
                    if response.headers[DirectRemoteProtocol.tunnelPortRefusedHeader] == "1", !Task.isCancelled,
                       let answer = try? DirectRemoteProtocol.decoder().decode(DirectErrorResponse.self, from: response.body) {
                        self.status.refusals[port] = DirectTunnelRefusal(rawValue: answer.errorCode)
                    }
                    return
                }
                self.status.refusals[port] = nil
                await BridgeTunnel(local: local, remote: channel, timing: client.timing).run(early: early)
            } catch {
                if error as? BridgeFailure == .challengeFailed { self.reportChallenge(client) }
            }
        }
    }
}

/// The part of a pairing or bootstrap answer that every protocol version has.
private struct ServerVersion: Decodable {
    var protocolVersion: Int
    /// The server's own opinion, when it has one.
    var versionStatus: String?

    func mismatch(with own: Int) -> DirectVersionStatus? {
        if let status = versionStatus.flatMap(DirectVersionStatus.init), status != .ok { return status }
        return protocolVersion == own ? nil : protocolVersion > own ? .bridgeTooOld : .serverTooOld
    }
}

// MARK: requests

/// Signed requests of one pairing. Every answer it returns has a valid proof of the server.
struct BridgeClient: Sendable {
    let pairing: BridgePairing
    let transport: BridgeTransport
    let timing: BridgeTiming

    func request(_ method: String, _ target: String, body: Data = Data()) async throws -> DirectHTTPResponse {
        let nonce = UUID().uuidString, time = Self.timestamp
        var headers = try signedHeaders(time, DirectHMAC.requestSignature(
            key: pairing.bridgeAuthKey, method: method, pathAndQuery: target, hostOrigin: pairing.address.origin, timestamp: time, nonce: nonce, body: body))
        try headers.add(DirectRemoteProtocol.nonceHeader, nonce)
        try headers.add("Connection", "close")
        if !body.isEmpty { try headers.add("Content-Type", "application/json") }
        let channel = BridgeChannel(pairing.address, transport, stall: timing.stall)
        defer { channel.cancel() }
        let (response, _) = try await channel.exchange(DirectHTTPRequest(method: method, target: target, headers: headers, body: body), timeout: timing.handshake)
        return try verified(response, nonce: nonce)
    }

    /// The caller cancels the channel. After a 101 the rest of the stream, starting with `early`, is WebSocket frames.
    func upgrade(_ target: String) async throws -> (channel: BridgeChannel, response: DirectHTTPResponse, early: Data) {
        let key = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(), time = Self.timestamp
        var headers = try signedHeaders(time, DirectHMAC.upgradeSignature(
            key: pairing.bridgeAuthKey, pathAndQuery: target, hostOrigin: pairing.address.origin, timestamp: time, webSocketKey: key))
        for (name, value) in [("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Version", "13"), ("Sec-WebSocket-Key", key)] {
            try headers.add(name, value)
        }
        let channel = BridgeChannel(pairing.address, transport, stall: timing.stall)
        do {
            let (response, early) = try await channel.exchange(DirectHTTPRequest(method: "GET", target: target, headers: headers), timeout: timing.handshake)
            let answer = try verified(response, nonce: key)
            if answer.status == 101, answer.headers["Sec-WebSocket-Accept"] != DirectWebSocket.accept(key: key) { throw BridgeFailure.lost }
            return (channel, answer, early)
        } catch {
            channel.cancel()
            throw error
        }
    }

    private static var timestamp: String { String(Int(Date().timeIntervalSince1970)) }

    private func signedHeaders(_ time: String, _ signature: String) throws -> DirectHTTPHeaders {
        var headers = DirectHTTPHeaders()
        try headers.add("Host", pairing.address.authority)
        try headers.add(DirectRemoteProtocol.bridgeIDHeader, pairing.bridgeId.uuidString)
        try headers.add(DirectRemoteProtocol.timestampHeader, time)
        try headers.add(DirectRemoteProtocol.signatureHeader, signature)
        return headers
    }

    /// Refusals before the sign-in and errors of `tailscale serve` have no proof; they never count as an answer.
    func verified(_ response: DirectHTTPResponse, nonce: String) throws -> DirectHTTPResponse {
        if let proof = response.headers[DirectRemoteProtocol.serverSignatureHeader] {
            guard DirectHMAC.verifyServer(proof, key: pairing.bridgeAuthKey, nonce: nonce, status: response.status,
                                          environmentId: pairing.environmentId) else { throw BridgeFailure.challengeFailed }
            return response
        }
        switch response.status {
        case 101, 200..<300: throw BridgeFailure.challengeFailed
        case 401, 403: throw BridgeFailure.revoked(isProven: false)
        default: throw BridgeFailure.lost
        }
    }
}

// MARK: sockets

/// A connection to the server. Cancelling the task that uses it cancels it too.
final class BridgeChannel: Sendable {
    private static let queue = DispatchQueue(label: "switchboard.bridge.network")
    private static let maxQueuedBytes = 1024 * 1024
    private struct State {
        var queuedBytes = 0
        var error: NWError?
        /// Continues when no more than `limit` bytes are queued.
        var waiter: (limit: Int, continuation: CheckedContinuation<Void, any Error>)?
    }
    private let connection: NWConnection
    private let stall: Duration
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    init(_ address: BridgeServerAddress, _ transport: BridgeTransport, stall: Duration) {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        switch transport {
        case .tls:
            connection = NWConnection(host: .init(address.host), port: .init(integerLiteral: address.port), using: NWParameters(tls: NWProtocolTLS.Options(), tcp: tcp))
        case .loopback(let port):
            connection = NWConnection(host: .ipv4(.loopback), port: .init(integerLiteral: port), using: NWParameters(tls: nil, tcp: tcp))
        }
        self.stall = stall
    }
    deinit { connection.cancel() }

    func cancel() { connection.cancel() }
    func cancelTimer(_ delay: Duration) -> Task<Void, Never> {
        Task { [connection] in if (try? await Task.sleep(for: delay)) != nil { connection.cancel() } }
    }

    /// Connects, sends the request and reads the answer. `rest` is what came after it.
    func exchange(_ request: DirectHTTPRequest, timeout: Duration) async throws -> (response: DirectHTTPResponse, rest: Data) {
        let timer = cancelTimer(timeout)
        defer { timer.cancel() }
        try await open()
        try await send(request.serialized(), limit: Self.maxQueuedBytes)
        var parser = DirectHTTPResponseParser()
        while true {
            if let response = try parser.next() { return (response, parser.takeRemaining()) }
            guard let data = try await receive(timeout: timeout) else { throw BridgeFailure.lost }
            parser.append(data)
        }
    }

    private func open() async throws {
        let (states, continuation) = AsyncStream<NWConnection.State>.makeStream()
        connection.stateUpdateHandler = { continuation.yield($0) }
        defer { connection.stateUpdateHandler = nil }
        connection.start(queue: Self.queue)
        for await state in states {
            switch state {
            case .ready: return
            // The caller tries again later; waiting here would hide that the Mac Studio is away.
            case .waiting, .failed, .cancelled: throw BridgeFailure.lost
            default: continue
            }
        }
        throw CancellationError()
    }

    /// At most 64 KiB, or nil at the end of the stream. A longer silence than `timeout` cancels the connection.
    func receive(timeout: Duration) async throws -> Data? {
        let timer = cancelTimer(timeout)
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                    if let data, !data.isEmpty { continuation.resume(returning: data) }
                    else if let error { continuation.resume(throwing: error) }
                    else { continuation.resume(returning: isComplete ? nil : Data()) }
                }
            }
        } onCancel: { connection.cancel() }
    }

    /// Frames leave in call order. Returns when at most 1 MiB waits; if that takes longer than `stall`, the connection ends.
    func write(_ frame: DirectWSFrame) async throws { try await send(Self.masked(frame), limit: Self.maxQueuedBytes) }
    /// The same, but returns when nothing waits.
    func writeLast(_ frame: DirectWSFrame) async throws { try await send(Self.masked(frame), limit: 0) }

    /// For pings, pongs and other short answers: does not wait, and is dropped while the server is behind.
    func offer(_ opcode: DirectWSOpcode, _ payload: Data) {
        if state.withLock({ $0.queuedBytes < Self.maxQueuedBytes }) { enqueue(Self.masked(DirectWSFrame(opcode: opcode, payload: payload))) }
    }

    private static func masked(_ frame: DirectWSFrame) -> Data { frame.encoded(mask: (0..<4).map { _ in UInt8.random(in: 0...255) }) }

    private func enqueue(_ data: Data) {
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

    /// One caller at a time.
    private func send(_ data: Data, limit: Int) async throws {
        enqueue(data)
        let timer = cancelTimer(stall)
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                state.withLock {
                    if let error = $0.error { continuation.resume(throwing: error) }
                    else if $0.queuedBytes <= limit { continuation.resume() }
                    else { $0.waiter = (limit, continuation) }
                }
            }
        } onCancel: { connection.cancel() }
    }
}

/// An accepted local connection.
final class LocalStream: Sendable {
    /// The limit of a tunnel frame.
    private static let maxRead = 64 * 1024
    private struct State {
        /// Never more than one read operation.
        var buffer = Data()
        /// Bytes the running operation has delivered; nil when none runs.
        var delivered: Int?
        var isEnded = false
        var waiter: CheckedContinuation<Data?, Never>?
    }
    private let io: DispatchIO
    private let queue = DispatchQueue(label: "switchboard.bridge.local")
    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    /// Takes over the descriptor.
    init(_ descriptor: Int32) {
        var on: Int32 = 1
        let size = socklen_t(MemoryLayout<Int32>.size)
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        // Without this a browser that closes its connection would end the bridge.
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
        setsockopt(descriptor, IPPROTO_TCP, TCP_NODELAY, &on, size)
        io = DispatchIO(type: .stream, fileDescriptor: descriptor, queue: queue) { _ in Darwin.close(descriptor) }
        io.setLimit(lowWater: 1)
    }

    func close() { io.close(flags: .stop) }

    /// The next bytes, or nil at the end. Nothing is read ahead of the caller, so a slow tunnel slows the local program down.
    func read() async -> Data? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let mustStart = state.withLock { state -> Bool in
                    if !state.buffer.isEmpty {
                        continuation.resume(returning: state.buffer)
                        state.buffer = Data()
                        return false
                    }
                    if state.isEnded { continuation.resume(returning: nil); return false }
                    state.waiter = continuation
                    guard state.delivered == nil else { return false }
                    state.delivered = 0
                    return true
                }
                if mustStart { startRead() }
            }
        } onCancel: { close() }
    }

    private func startRead() {
        io.read(offset: 0, length: Self.maxRead, queue: queue) { [self] isDone, data, error in
            let data = data.map { Data($0) } ?? Data()
            state.withLock { state in
                state.buffer.append(data)
                let delivered = (state.delivered ?? 0) + data.count
                state.delivered = isDone ? nil : delivered
                // An operation that ends before its length met the end of the stream.
                if isDone, error != 0 || delivered < Self.maxRead { state.isEnded = true }
                guard let waiter = state.waiter, !state.buffer.isEmpty || state.isEnded else { return }
                state.waiter = nil
                waiter.resume(returning: state.buffer.isEmpty ? nil : state.buffer)
                state.buffer = Data()
            }
        }
    }

    /// Returns when the kernel has all bytes. A program that does not read for `stall` loses the connection.
    func write(_ data: Data, stall: Duration) async throws {
        let timer = Task { if (try? await Task.sleep(for: stall)) != nil { self.close() } }
        defer { timer.cancel() }
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                io.write(offset: 0, data: bytes, queue: queue) { isDone, _, error in
                    guard isDone else { return }
                    if error == 0 { continuation.resume() } else { continuation.resume(throwing: POSIXError(.init(rawValue: error) ?? .EIO)) }
                }
            }
        } onCancel: { close() }
    }
}

/// Copies bytes both ways until one side ends.
private struct BridgeTunnel: Sendable {
    private enum End { case local, remote }
    let local: LocalStream
    let remote: BridgeChannel
    let timing: BridgeTiming

    func run(early: Data) async {
        await withTaskGroup(of: End.self) { group in
            group.addTask { await copyToRemote(); return .local }
            group.addTask { await copyToLocal(early); return .remote }
            if await group.next() == .local {
                // The server still passes the last bytes on; leaving at once could destroy them.
                let timer = remote.cancelTimer(.seconds(2))
                _ = await group.next()
                timer.cancel()
            }
            // Ends both sockets, and with them the other copy.
            group.cancelAll()
        }
    }

    private func copyToRemote() async {
        do {
            while let data = await local.read() { try await remote.write(DirectWSFrame(opcode: .binary, payload: data)) }
            guard !Task.isCancelled else { return }
            // The tunnel has no half-closed state.
            try await remote.writeLast(.close(DirectWSCloseCode.normal))
        } catch {
            // The server is gone; the other direction ends by itself.
            return
        }
    }

    private func copyToLocal(_ early: Data) async {
        var assembler = DirectWSMessageAssembler(limits: .tunnel, expectsMask: false)
        assembler.append(early)
        do {
            while true {
                while let event = try assembler.next() {
                    switch event {
                    case .binary(let data): if !data.isEmpty { try await local.write(data, stall: timing.stall) }
                    case .ping(let payload): remote.offer(.pong, payload)
                    case .pong: break
                    case .close: return
                    case .text: throw DirectWSError(closeCode: DirectWSCloseCode.protocolError)
                    }
                }
                guard let data = try await remote.receive(timeout: timing.idle) else { return }
                assembler.append(data)
            }
        } catch let error as DirectWSError {
            remote.offer(.close, DirectWSFrame.close(error.closeCode).payload)
        } catch {
            // Either side is gone.
            return
        }
    }
}
