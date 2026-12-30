import Darwin
import Foundation
import SwitchboardShared

/// Connects a browser with the bridge on the same MacBook: which browser may use which bridge, the bridge's ports for the browser
/// and the browser's requests to open something on that Mac.
actor BridgeRelayHandler {
    private static let maxOpens = 5
    private static let openWindow: Duration = .seconds(10)
    private static let maxPagePathBytes = 2048

    private struct OpenKey: Hashable { let session: UUID; let kind: DirectBridgeOpenKind }
    private struct PendingOpen {
        let bridge: UUID
        /// Nil: the bridge is not connected.
        let answer: CheckedContinuation<DirectBridgeOpenAck?, Never>
    }

    private let auth: DirectRemoteAuth
    private let archive: URL?
    private let ackTimeout: Duration
    /// False when the client has no connection.
    private let send: @Sendable (DirectEventsPacket, DirectClientID) -> Bool
    /// The last ports of each connected bridge, for browsers that come later.
    private var tunnels: [UUID: DirectEventsPacket] = [:]
    private var pending: [UUID: PendingOpen] = [:]
    private var opens: [OpenKey: [ContinuousClock.Instant]] = [:]

    init(auth: DirectRemoteAuth, archive: URL?, ackTimeout: Duration, send: @escaping @Sendable (DirectEventsPacket, DirectClientID) -> Bool) {
        self.auth = auth; self.archive = archive; self.ackTimeout = ackTimeout; self.send = send
    }

    // MARK: connections

    /// A tab signed in.
    func connected(_ session: UUID) async {
        for (id, packet) in tunnels where (try? await auth.bridge(id))?.linkedWebSessionIds.contains(session) == true { _ = send(packet, .web(session)) }
    }
    /// The last connection of the bridge ended.
    func disconnected(_ bridge: UUID) { tunnels[bridge] = nil }

    /// Packets of one bridge arrive in order.
    func receive(_ packet: DirectEventsPacket, from id: UUID) async {
        guard let data = packet.payload["data"].map({ Data($0.utf8) }) else { return }
        let decoder = DirectRemoteProtocol.decoder()
        switch packet.type {
        case DirectEventsPacket.bridgeTunnels:
            guard var payload = try? decoder.decode(DirectBridgeTunnelsPayload.self, from: data), let bridge = try? await auth.bridge(id) else { return }
            // The signature says who the bridge is, not the message.
            payload.bridgeDeviceId = id; payload.deviceName = bridge.deviceName
            guard let checked = Self.packet(DirectEventsPacket.bridgeTunnels, payload) else { return }
            tunnels[id] = checked
            for session in bridge.linkedWebSessionIds { _ = send(checked, .web(session)) }
        case DirectEventsPacket.bridgeOpenAck:
            guard let ack = try? decoder.decode(DirectBridgeOpenAck.self, from: data), pending[ack.requestId]?.bridge == id else { return }
            finish(ack.requestId, ack)
        default: return
        }
    }

    // MARK: requests

    func link(_ request: DirectHTTPRequest, session: UUID, onlineBridges: Set<UUID>) async throws -> DirectHTTPResponse {
        guard let body = try? DirectRemoteProtocol.decoder().decode(DirectBridgeLinkRequest.self, from: request.body) else { return DirectRemoteServer.failure(400, "bad_request") }
        guard try await auth.bridge(body.bridgeDeviceId) != nil else { return DirectRemoteServer.failure(404, "not_found") }
        guard onlineBridges.contains(body.bridgeDeviceId) else { return Self.offline }
        guard let bridge = try await auth.linkWebSession(session, to: body.bridgeDeviceId) else { return DirectRemoteServer.failure(404, "not_found") }
        if let packet = tunnels[bridge.id] { _ = send(packet, .web(session)) }
        return try DirectRemoteServer.json(DirectBridgeLinkResponse(bridgeDeviceId: bridge.id, deviceName: bridge.deviceName, bridgeState: .online))
    }

    func open(_ request: DirectHTTPRequest, session: UUID, backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        guard let body = try? DirectRemoteProtocol.decoder().decode(DirectBridgeOpenRequest.self, from: request.body) else { return DirectRemoteServer.failure(400, "bad_request") }
        guard try await auth.bridge(body.bridgeDeviceId)?.linkedWebSessionIds.contains(session) == true else {
            return DirectRemoteServer.failure(403, DirectBridgeState.unlinked.rawValue)
        }
        let command: DirectBridgeOpenCommand
        do { command = try await Self.command(body, backend) } catch { return DirectRemoteServer.failure(error.status, error.code) }
        guard takeSlot(OpenKey(session: session, kind: body.kind)) else {
            var response = DirectRemoteServer.failure(429, "rate_limited")
            try response.headers.add("Retry-After", String(Self.openWindow.components.seconds))
            return response
        }
        guard let packet = Self.packet(DirectEventsPacket.bridgeOpen, command), let ack = await deliver(command.requestId, packet, to: body.bridgeDeviceId) else { return Self.offline }
        return try DirectRemoteServer.json(ack)
    }

    func terminalTarget(chat: String?, backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        guard let chat else { return DirectRemoteServer.failure(400, "bad_request") }
        do {
            let (root, ssh) = try await Self.place(chat, backend)
            return try DirectRemoteServer.json(DirectBridgeTerminalTarget(ssh: ssh, cwd: root))
        } catch let error as Refusal { return DirectRemoteServer.failure(error.status, error.code) }
    }

    /// The archive is part of the signed app, so agents cannot replace it.
    nonisolated func download() throws -> DirectHTTPResponse {
        guard let archive, let data = try? Data(contentsOf: archive, options: .mappedIfSafe) else { return DirectRemoteServer.failure(404, "not_found") }
        return try DirectHTTPResponse(status: 200, headers: [
            "Content-Type": "application/zip", "Content-Disposition": "attachment; filename=\"SwitchboardBridge.zip\"",
            "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"
        ], body: data)
    }

    private static var offline: DirectHTTPResponse { DirectRemoteServer.failure(409, DirectBridgeState.offline.rawValue) }

    // MARK: checks

    private struct Refusal: Error {
        let status: Int, code: String
        static let badRequest = Self(status: 400, code: "bad_request"), notFound = Self(status: 404, code: "not_found")
        static let outsideRoot = Self(status: 403, code: "outside_root")
        static let unavailable = Self(status: 503, code: "unavailable"), noSSH = Self(status: 503, code: "ssh_unavailable")
    }

    private static func command(_ body: DirectBridgeOpenRequest, _ backend: (any DirectRemoteBackend)?) async throws(Refusal) -> DirectBridgeOpenCommand {
        guard body.line ?? 1 > 0, body.col ?? 1 > 0, body.col == nil || body.line != nil,
              body.command == nil || body.kind == .terminal else { throw .badRequest }
        switch body.kind {
        case .preview:
            guard let port = body.port, port > 0 else { throw .badRequest }
            if let chat = body.chatId { _ = try await root(chat, backend) }
            if let path = body.path {
                guard path.hasPrefix("/"), path.utf8.count <= maxPagePathBytes, !DirectRemoteProtocol.hasControlCharacters(path) else { throw .badRequest }
            }
            return DirectBridgeOpenCommand(kind: .preview, port: port, path: body.path)
        case .terminal:
            guard let chat = body.chatId, body.path == nil, body.command.map(DirectRemoteProtocol.isTerminalCommand) ?? true else { throw .badRequest }
            let (root, ssh) = try await place(chat, backend)
            return DirectBridgeOpenCommand(kind: .terminal, path: root, ssh: ssh, command: body.command)
        case .editor:
            guard let chat = body.chatId, let editor = body.editor else { throw .badRequest }
            let (root, ssh) = try await place(chat, backend)
            let (path, isFolder) = try contained(body.path, in: root)
            // Editors take a link without a line for a folder.
            return DirectBridgeOpenCommand(kind: .editor, path: path, line: isFolder ? nil : body.line ?? 1, col: isFolder ? nil : body.col, editor: editor, ssh: ssh)
        }
    }

    private static func place(_ chat: String, _ backend: (any DirectRemoteBackend)?) async throws(Refusal) -> (root: String, ssh: DirectSSHTarget) {
        let root = try await root(chat, backend)
        guard let ssh = await backend?.sshTarget() else { throw .noSSH }
        return (root, ssh)
    }
    private static func root(_ chat: String, _ backend: (any DirectRemoteBackend)?) async throws(Refusal) -> String {
        guard let backend else { throw .unavailable }
        guard let root = await backend.chatRoot(chat: chat).flatMap(real) else { throw .notFound }
        return root
    }

    /// Both paths are compared after links and `..` are resolved.
    private static func contained(_ path: String?, in root: String) throws(Refusal) -> (path: String, isFolder: Bool) {
        guard let path, !path.isEmpty else { return (root, true) }
        guard !DirectRemoteProtocol.hasControlCharacters(path) else { throw .badRequest }
        let full = path.hasPrefix("/") ? path : root + "/" + path
        // For a missing file the closest folder that exists decides: the answer must not tell which files exist outside the root.
        var existing = full
        while real(existing) == nil, existing != "/" { existing = (existing as NSString).deletingLastPathComponent }
        guard let place = real(existing), place == root || place.hasPrefix(root + "/") else { throw .outsideRoot }
        guard let target = real(full) else { throw .notFound }
        guard target == root || target.hasPrefix(root + "/") else { throw .outsideRoot }
        var info = stat()
        guard lstat(target, &info) == 0 else { throw .notFound }
        return (target, info.st_mode & S_IFMT == S_IFDIR)
    }
    private static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func takeSlot(_ key: OpenKey) -> Bool {
        let now = ContinuousClock.now
        opens = opens.compactMapValues { times in
            let recent = times.filter { now - $0 < Self.openWindow }
            return recent.isEmpty ? nil : recent
        }
        guard opens[key, default: []].count < Self.maxOpens else { return false }
        opens[key, default: []].append(now)
        return true
    }

    // MARK: delivery

    private func deliver(_ id: UUID, _ packet: DirectEventsPacket, to bridge: UUID) async -> DirectBridgeOpenAck? {
        let timer = Task { [ackTimeout] in
            if (try? await Task.sleep(for: ackTimeout)) != nil { self.finish(id, DirectBridgeOpenAck(requestId: id, status: .timeout)) }
        }
        defer { timer.cancel() }
        return await withCheckedContinuation { continuation in
            pending[id] = PendingOpen(bridge: bridge, answer: continuation)
            if !send(packet, .bridge(bridge)) { finish(id, nil) }
        }
    }
    private func finish(_ id: UUID, _ ack: DirectBridgeOpenAck?) { pending.removeValue(forKey: id)?.answer.resume(returning: ack) }

    private static func packet(_ type: String, _ payload: some Encodable) -> DirectEventsPacket? {
        (try? DirectRemoteProtocol.encoder().encode(payload)).map { DirectEventsPacket(type: type, payload: ["data": String(decoding: $0, as: UTF8.self)]) }
    }
}
