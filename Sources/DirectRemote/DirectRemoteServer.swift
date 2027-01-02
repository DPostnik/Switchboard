import AppCore
import Darwin
import Foundation
import Network
import SwitchboardShared

// The Direct Tailscale server: plain HTTP/1.1 on an ephemeral loopback port, published by `TailscaleServeManager`. Any local
// process can reach the port, so every `/api` answer depends on the credentials in `DirectRemoteAuth`, never on the peer.

public enum DirectRemoteServerError: Error, Equatable, Sendable {
    case bindFailed
    /// `libproc` does not show the port as ours.
    case portNotOwned
}

public actor DirectRemoteServer {
    public struct Timing: Sendable {
        public var idle: Duration = .seconds(DirectHTTPLimits.idleTimeout)
        /// How long a browser may take to send `hello` after the upgrade.
        public var hello: Duration = .seconds(5)
        /// How long a closing connection waits for the peer, so the last bytes are not lost to a reset.
        public var closeGrace: Duration = .seconds(2)
        /// How long a browser waits for its bridge to open something.
        public var bridgeAck: Duration = .seconds(3)
        public init() {}
    }

    public static let environmentPath = "/.well-known/switchboard/environment"
    private static let sessionsPrefix = "/api/v1/sessions/"
    /// 400 days, the longest a browser keeps a cookie.
    private static let cookieLifetime = 400 * 24 * 60 * 60

    private let auth: DirectRemoteAuth
    private let webDist: DirectWebDist
    private let timing: Timing
    private let hub = DirectEventsHub()
    private let attachments: DirectAttachmentsHandler
    private let previews: PreviewTunnelHandler
    private let files: DirectFilePreviewHandler
    private let relay: BridgeRelayHandler
    private var publicOrigin: String?
    private var backend: (any DirectRemoteBackend)?

    /// `bridgeArchive` is the signed bridge app inside this app. `lifecycle` closes the server when the app quits.
    public init(auth: DirectRemoteAuth, webDist: DirectWebDist = DirectWebDist(), attachments: DirectAttachmentsHandler = DirectAttachmentsHandler(),
                previews: PreviewTunnelHandler = PreviewTunnelHandler(), files: DirectFilePreviewHandler = DirectFilePreviewHandler(),
                bridgeArchive: URL? = Bundle.main.url(forResource: "SwitchboardBridge", withExtension: "zip"),
                timing: Timing = Timing(), lifecycle: DirectRemoteLifecycle = .shared) {
        self.auth = auth; self.webDist = webDist; self.attachments = attachments; self.previews = previews; self.files = files; self.timing = timing
        relay = BridgeRelayHandler(auth: auth, archive: bridgeArchive, ackTimeout: timing.bridgeAck) { [hub] in hub.send($0, to: $1) }
        lifecycle.onShutdown { [hub] in hub.shutdown() }
    }

    /// `DirectServeEndpoint.origin`. Until it is set, and for any other `Host`, the API answers 421: a request relayed through
    /// another host name must not verify.
    public func setPublicOrigin(_ origin: String?) { publicOrigin = origin }

    /// The app's content. Without it the content routes answer 503.
    public func setBackend(_ backend: (any DirectRemoteBackend)?) { self.backend = backend }

    /// Listens on `127.0.0.1` and returns the port.
    public func start() async throws -> UInt16 {
        await auth.setRevocationHandler { [hub, previews] client in
            hub.close(client, code: DirectWSCloseCode.unauthorized)
            if case .bridge(let id) = client { await previews.end(id) }
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            Task { await self.serve(connection) }
        }
        let ready = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready: listener?.stateUpdateHandler = nil; continuation.resume(returning: true)
                case .failed, .cancelled, .waiting: listener?.stateUpdateHandler = nil; continuation.resume(returning: false)
                default: break
                }
            }
            listener.start(queue: NWConnection.directRemoteQueue)
        }
        guard ready, let port = listener.port?.rawValue else { listener.cancel(); throw DirectRemoteServerError.bindFailed }
        guard AgentServers.listeningPorts(getpid()).contains(port) else { listener.cancel(); throw DirectRemoteServerError.portNotOwned }
        await previews.setOwnPort(port)
        guard hub.open(listener) else { throw DirectRemoteServerError.bindFailed }
        return port
    }

    /// Clients see 1012 before a restart and 1001 when the user turns Direct Tailscale off.
    public func stop(restarting: Bool = false) async {
        await previews.endAll()
        hub.closeAll(code: restarting ? DirectWSCloseCode.serviceRestart : DirectWSCloseCode.goingAway)
    }

    public nonisolated var onlineBridges: Set<UUID> { hub.onlineBridges }

    /// Sends to every signed-in client.
    public nonisolated func broadcast(_ message: some Encodable & Sendable) throws {
        hub.broadcast(String(decoding: try DirectRemoteProtocol.encoder().encode(message), as: UTF8.self))
    }

    /// Sends to these connections, or with nil to every signed-in browser. Packets leave in call order.
    public nonisolated func send(_ packet: DirectEventsPacket, to connections: Set<UUID>?) {
        guard let data = try? DirectRemoteProtocol.encoder().encode(packet) else { return }
        hub.send(String(decoding: data, as: UTF8.self), connections: connections)
    }

    // MARK: connections

    private nonisolated func serve(_ connection: NWConnection) async {
        guard hub.add(connection) else { connection.cancel(); return }
        defer { hub.remove(connection); connection.cancel() }
        connection.start(queue: NWConnection.directRemoteQueue)
        var parser = DirectHTTPRequestParser()
        do {
            while true {
                guard let request = try await nextRequest(connection, &parser) else { return }
                if request.path == "/api/v1/events", request.method == "GET", request.headers.contains("Upgrade", token: "websocket") {
                    try await serveEvents(connection, request, early: parser.takeRemaining())
                    return
                }
                if request.path == DirectRemoteProtocol.previewTunnelPath {
                    try await serveTunnel(connection, request, early: parser.takeRemaining())
                    return
                }
                let response = await respond(to: request)
                try await connection.sendAll(response.serialized(includeBody: request.method != "HEAD"), timeout: timing.idle)
                if request.headers.contains("Connection", token: "close") { return }
            }
        } catch let error as DirectHTTPError {
            var response = Self.failure(error.status, error.code)
            try? response.headers.add("Connection", "close")
            guard (try? await connection.sendAll(response.serialized(), timeout: timing.idle, isLast: true)) != nil else { return }
            await connection.drain(for: timing.closeGrace)
        } catch {
            // The peer left or stayed silent for too long; there is nobody to answer.
            return
        }
    }

    private nonisolated func nextRequest(_ connection: NWConnection, _ parser: inout DirectHTTPRequestParser) async throws -> DirectHTTPRequest? {
        while true {
            if let request = try parser.next() { return request }
            guard let data = try await connection.receiveSome(timeout: timing.idle) else { return nil }
            parser.append(data)
        }
    }

    // MARK: routes

    func respond(to request: DirectHTTPRequest) async -> DirectHTTPResponse {
        do {
            if request.path == Self.environmentPath {
                guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
                return try Self.json(DirectRemoteEnvironmentInfo(environmentId: await auth.environmentId(), webBuildId: webDist.buildInfo()?.webSourceHash))
            }
            guard request.path == "/api" || request.path.hasPrefix("/api/") else {
                guard ["GET", "HEAD"].contains(request.method) else { return Self.methodNotAllowed("GET, HEAD") }
                return try webDist.response(path: request.path, range: request.headers["Range"], environmentId: await auth.environmentId())
            }
            guard let origin = publicOrigin, Self.origin(of: request) == origin else { return Self.failure(421, "wrong_host") }
            return try await respondToAPI(request, origin: origin)
        } catch DirectRemoteAuthError.unauthorized {
            return Self.failure(401, "unauthorized")
        } catch {
            // A Keychain or file error; the code tells the client to try later without details of this Mac.
            return Self.failure(500, "internal_error")
        }
    }

    private func respondToAPI(_ request: DirectHTTPRequest, origin: String) async throws -> DirectHTTPResponse {
        switch request.path {
        case "/api/v1/pair":
            guard request.method == "POST" else { return Self.methodNotAllowed("POST") }
            return try await pair(request, origin: origin)
        case "/api/v1/pair/mint-code":
            guard request.method == "POST" else { return Self.methodNotAllowed("POST") }
            let session = try await webSession(request)
            let code = await auth.mintPairingCode(lifetime: DirectRemoteAuth.mintedCodeLifetime, mintedBy: session.id)
            return try Self.json(DirectMintCodeResponse(pairCode: code.code, expiresAt: code.expiresAt))
        case "/api/v1/sessions":
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            let session = try await webSession(request)
            return try Self.json(DirectSessionsResponse(sessions: await auth.summaries(current: session.id)))
        case "/api/v1/bootstrap":
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            return try await bootstrap(request, origin: origin)
        case "/api/v1/events":
            return try Self.upgradeRequired()
        case DirectRemoteProtocol.previewEnsurePath, DirectRemoteProtocol.previewApprovePath, DirectRemoteProtocol.stopDevServerPath:
            guard request.method == "POST" else { return Self.methodNotAllowed("POST") }
            return try await preview(request, origin: origin)
        case DirectRemoteProtocol.bridgeLinkPath, DirectRemoteProtocol.bridgeOpenPath:
            guard request.method == "POST" else { return Self.methodNotAllowed("POST") }
            let session = try await webSession(request).id
            return request.path == DirectRemoteProtocol.bridgeLinkPath ? try await relay.link(request, session: session, onlineBridges: hub.onlineBridges)
                : try await relay.open(request, session: session, backend: backend)
        case DirectRemoteProtocol.bridgeDownloadPath:
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            _ = try await webSession(request)
            return try relay.download()
        case DirectRemoteProtocol.bridgeTerminalTargetPath:
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            let grant = try await auth.verifyBridgeRequest(request, hostOrigin: origin)
            return try Self.signed(await relay.terminalTarget(chat: Self.query(request)["chat"], backend: backend), by: grant)
        case DirectRemoteProtocol.foldersPath:
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            _ = try await webSession(request)
            let query = Self.query(request), forProject = !DirectRemoteProtocol.folderModesWithProjects.contains(query["mode"] ?? "")
            return try Self.answer(await backend?.listFolders(path: query["path"], allowExistingProjects: !forProject))
        case DirectRemoteProtocol.confirmActionPath:
            guard request.method == "POST" else { return Self.methodNotAllowed("POST") }
            let session = try await webSession(request).id
            guard let body = try? DirectRemoteProtocol.decoder().decode(DirectConfirmRequest.self, from: request.body) else { return Self.failure(400, "bad_request") }
            return try Self.answer(await backend?.confirmDangerousAction(body, sessionID: session))
        case DirectRemoteProtocol.executeActionPath:
            guard request.method == "POST" else { return Self.methodNotAllowed("POST") }
            let session = try await webSession(request).id
            guard let body = try? DirectRemoteProtocol.decoder().decode(DirectExecuteActionRequest.self, from: request.body) else { return Self.failure(400, "bad_request") }
            return try Self.answer(await backend?.executeDangerousAction(body, sessionID: session))
        case let path where path.hasPrefix(Self.sessionsPrefix):
            guard request.method == "DELETE" else { return Self.methodNotAllowed("DELETE") }
            return try await deleteSession(request)
        case DirectAttachmentsHandler.signedPath:
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            return try await attachments.signed(request, query: Self.query(request), auth: auth, backend: backend)
        case DirectRemoteProtocol.mediaSignedPath:
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            return try await files.signed(request, query: Self.query(request), auth: auth, backend: backend)
        case DirectRemoteProtocol.assistantVideoSignedPath:
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            return try await files.signedVideoGuide(request, query: Self.query(request), auth: auth, backend: backend)
        case let path where path.hasPrefix(DirectRemoteProtocol.htmlSignedPath + "/"):
            guard request.method == "GET" else { return Self.methodNotAllowed("GET") }
            return try await files.signedHTML(request, auth: auth, backend: backend)
        default:
            return try await content(request)
        }
    }

    // MARK: content

    private func content(_ request: DirectHTTPRequest) async throws -> DirectHTTPResponse {
        // Split before decoding: a chat ID may contain an encoded slash.
        let parts = request.path.dropFirst("/api/v1/".count).split(separator: "/", omittingEmptySubsequences: false).map { String($0).removingPercentEncoding ?? "" }
        guard request.path.hasPrefix("/api/v1/"), !parts.contains("") else { return Self.failure(404, "not_found") }
        let query = Self.query(request), isGet = request.method == "GET"
        if parts[0] == "attachments", parts.count > 2 {
            let path = Array(parts.dropFirst()), isToken = path.count == 2 && path[1] == "token"
            guard request.method == (isToken ? "GET" : "POST") else { return Self.methodNotAllowed(isToken ? "GET" : "POST") }
            let session = try await webSession(request)
            return isToken ? try await attachments.token(id: path[0], query: query, session: session.id, backend: backend)
                : try await attachments.upload(request, path: path)
        }
        if parts[0] == "chats", parts.count == 3, let route = DirectFilePreviewHandler.Route(rawValue: parts[2]) {
            guard isGet else { return Self.methodNotAllowed("GET") }
            let session = try await webSession(request)
            return try await files.respond(route, request, chat: parts[1], query: query, session: session.id, backend: backend)
        }
        if parts.count == 4, parts[3] == "token", request.path.hasPrefix(DirectRemoteProtocol.assistantVideoGuidesPath + "/") {
            guard isGet else { return Self.methodNotAllowed("GET") }
            let session = try await webSession(request)
            return try await files.videoGuideToken(id: parts[2], session: session.id, backend: backend)
        }
        let isSubmit = parts == ["commands"] && request.method == "POST"
        switch (parts[0], parts.count) {
        case ("snapshot", 1), ("changes", 1), ("commands", 2), ("chats", 2) where parts[1] == "activity", ("chats", 3) where parts[2] == "messages":
            guard isGet else { return Self.methodNotAllowed("GET") }
        case ("commands", 1):
            guard isGet || isSubmit else { return Self.methodNotAllowed("GET, POST") }
        default: return Self.failure(404, "not_found")
        }
        _ = try await webSession(request)
        guard let backend else { return Self.failure(503, "unavailable") }
        switch parts[0] {
        case "snapshot":
            guard let envelope = await backend.snapshot() else { return Self.failure(503, "unavailable") }
            return try Self.json(envelope)
        case "changes":
            guard let since = query["since"].flatMap(Int64.init) else { return Self.failure(400, "bad_request") }
            return try Self.json(await backend.changes(since: since))
        case "commands":
            if isSubmit { return try await submit(request, to: backend) }
            guard parts.count == 2 else { return try Self.json(await backend.commands()) }
            guard let command = await backend.command(parts[1]) else { return Self.failure(404, "not_found") }
            return try Self.json(command)
        default:
            return parts.count == 2 ? try Self.json(await backend.activity()) : try await messages(of: parts[1], query, from: backend)
        }
    }

    private func submit(_ request: DirectHTTPRequest, to backend: any DirectRemoteBackend) async throws -> DirectHTTPResponse {
        guard let command = try? DirectRemoteProtocol.decoder().decode(RemoteCommand.self, from: request.body) else { return Self.failure(400, "invalid_command") }
        switch try await backend.submit(command) {
        case .accepted(let stored):
            var response = try Self.json(stored)
            response.status = 201
            return response
        case .duplicate: return Self.failure(409, "duplicate")
        case .invalid: return Self.failure(400, "invalid_command")
        }
    }

    private func messages(of chat: String, _ query: [String: String], from backend: any DirectRemoteBackend) async throws -> DirectHTTPResponse {
        guard ["index", "probe", nil].contains(query["mode"]) else { return Self.failure(400, "bad_request") }
        var since: String?
        if let text = query["since"] {
            guard let date = DirectTimestamp.date(text) else { return Self.failure(400, "bad_request") }
            since = DirectTimestamp.string(date)
        }
        guard var messages = await backend.messages(chat: chat) else { return Self.failure(404, "not_found") }
        if query["mode"] == "probe" { return try Self.json(DirectMessagesProbe(count: messages.count, maxUpdated: messages.compactMap(\.updated).max())) }
        if query["mode"] == "index" { return try Self.json(messages.map { DirectMessageStub(id: $0.id, updated: $0.updated) }) }
        if let ids = query["ids"].map({ Set($0.split(separator: ",").map(String.init)) }) { messages.removeAll { !ids.contains($0.id) } }
        // Equal timestamps compare as text; the client gets the last ones again rather than miss a message of the same moment.
        if let since { messages.removeAll { ($0.updated ?? since) < since } }
        return try Self.json(messages)
    }

    private static func query(_ request: DirectHTTPRequest) -> [String: String] {
        let items = URLComponents(string: request.target)?.queryItems ?? []
        return Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { first, _ in first })
    }

    private func webSession(_ request: DirectHTTPRequest) async throws -> DirectWebSession {
        try await auth.verifyWebRequest(sessionToken: DirectCookies.value(DirectRemoteProtocol.sessionCookieName, in: request.headers),
                                        originToken: request.headers[DirectRemoteProtocol.originTokenHeader])
    }

    private func pair(_ request: DirectHTTPRequest, origin: String) async throws -> DirectHTTPResponse {
        // Another site can send a form or plain text without a preflight and use up the guesses of a code; JSON it cannot.
        guard request.headers["Content-Type"]?.lowercased().hasPrefix("application/json") == true else { return Self.failure(415, "json_required") }
        if let sender = request.headers["Origin"], sender != origin { return Self.failure(403, "wrong_origin") }
        guard let body = try? DirectRemoteProtocol.decoder().decode(DirectPairRequest.self, from: request.body) else { return Self.failure(400, "bad_request") }
        switch body.kind {
        case .web:
            let credentials = try await auth.pairWeb(code: body.code, deviceName: body.deviceName)
            var response = try Self.json(DirectPairResponse(environmentId: await auth.environmentId(), sessionId: credentials.sessionId, originToken: credentials.originToken))
            try response.headers.add("Set-Cookie", DirectCookies.setCookie(DirectRemoteProtocol.sessionCookieName, value: credentials.sessionToken, maxAge: Self.cookieLifetime))
            return response
        case .bridge:
            let bridge = try await auth.pairBridge(code: body.code, deviceName: body.deviceName)
            return try Self.json(DirectPairResponse(environmentId: await auth.environmentId(), bridgeId: bridge.bridgeId, bridgeAuthKey: bridge.bridgeAuthKey))
        }
    }

    private func bootstrap(_ request: DirectHTTPRequest, origin: String) async throws -> DirectHTTPResponse {
        let environmentId = try await auth.environmentId(), build = webDist.buildInfo()?.webSourceHash
        guard request.headers[DirectRemoteProtocol.bridgeIDHeader] != nil else {
            let session = try await webSession(request)
            let online = hub.onlineBridges, state = try await auth.bridgeState(webSession: session.id, onlineBridges: online)
            let bridges = try await auth.bridgeSummaries(webSession: session.id, onlineBridges: online)
            return try Self.json(DirectBootstrapResponse(environmentId: environmentId, webBuildId: build, bridgeState: state, bridges: bridges))
        }
        let grant = try await auth.verifyBridgeRequest(request, hostOrigin: origin)
        return try Self.signed(Self.json(DirectBootstrapResponse(environmentId: environmentId, webBuildId: build, bridgeState: .online)), by: grant)
    }

    private func deleteSession(_ request: DirectHTTPRequest) async throws -> DirectHTTPResponse {
        let session = try await webSession(request)
        guard let id = UUID(uuidString: String(request.path.dropFirst(Self.sessionsPrefix.count))) else { return Self.failure(404, "not_found") }
        var removed = try await auth.revokeSession(id)
        if !removed { removed = try await auth.revokeBridge(id) }
        guard removed else { return Self.failure(404, "not_found") }
        var response = try DirectHTTPResponse(status: 204, headers: ["Cache-Control": "no-store"])
        if id == session.id {
            try response.headers.add("Set-Cookie", DirectCookies.setCookie(DirectRemoteProtocol.sessionCookieName, value: "", maxAge: 0))
        }
        return response
    }

    // MARK: previews

    private func preview(_ request: DirectHTTPRequest, origin: String) async throws -> DirectHTTPResponse {
        let decoder = DirectRemoteProtocol.decoder()
        guard request.headers[DirectRemoteProtocol.bridgeIDHeader] != nil else {
            // Only the bridge opens ports, so only its user confirms them.
            guard request.path == DirectRemoteProtocol.stopDevServerPath else { return Self.failure(403, "bridge_only") }
            _ = try await webSession(request)
            return try await stopDevServer(request)
        }
        let grant = try await auth.verifyBridgeRequest(request, hostOrigin: origin), response: DirectHTTPResponse
        switch request.path {
        case DirectRemoteProtocol.previewEnsurePath:
            if let body = try? decoder.decode(DirectPreviewEnsureRequest.self, from: request.body) {
                let status = await previews.ensure(body.port, bridge: grant.bridgeId, backend: backend)
                response = try Self.json(DirectPreviewEnsureResponse(port: body.port, status: status))
            } else { response = Self.failure(400, "bad_request") }
        case DirectRemoteProtocol.previewApprovePath:
            if let body = try? decoder.decode(DirectPreviewApprovePortRequest.self, from: request.body) {
                let status = await previews.approve(body.port, bridge: grant.bridgeId)
                response = try Self.json(DirectPreviewApprovePortResponse(port: body.port, status: status))
            } else { response = Self.failure(400, "bad_request") }
        default: response = try await stopDevServer(request)
        }
        return try Self.signed(response, by: grant)
    }

    private func stopDevServer(_ request: DirectHTTPRequest) async throws -> DirectHTTPResponse {
        guard let body = try? DirectRemoteProtocol.decoder().decode(DirectStopDevServerRequest.self, from: request.body) else { return Self.failure(400, "bad_request") }
        guard await backend?.stopDevServer(chat: body.chatId, pid: body.pid) == true else { return Self.failure(404, "not_found") }
        return try DirectHTTPResponse(status: 204, headers: ["Cache-Control": "no-store"])
    }

    private enum TunnelAdmission {
        case refused(DirectHTTPResponse)
        case open(PreviewTunnelStream, DirectHTTPResponse)
    }

    private func admitTunnel(_ connection: NWConnection, _ request: DirectHTTPRequest) async throws -> TunnelAdmission {
        // A browser's credentials never open a tunnel, not even next to a valid signature.
        guard request.headers[DirectRemoteProtocol.bridgeIDHeader] != nil, request.headers[DirectRemoteProtocol.originTokenHeader] == nil,
              DirectCookies.value(DirectRemoteProtocol.sessionCookieName, in: request.headers) == nil else { return .refused(Self.failure(403, "bridge_only")) }
        guard let origin = publicOrigin, Self.origin(of: request) == origin else { return .refused(Self.failure(421, "wrong_host")) }
        guard request.method == "GET", request.headers.contains("Upgrade", token: "websocket") else { return .refused(try Self.upgradeRequired()) }
        let accepted = try Self.upgradeResponse(to: request)
        let grant = try await auth.verifyBridgeUpgrade(request, hostOrigin: origin)
        guard let port = Self.query(request)["port"].flatMap(UInt16.init) else { return .refused(try Self.signed(Self.failure(400, "bad_request"), by: grant)) }
        let stream: PreviewTunnelStream
        do { stream = try await previews.open(port, bridge: grant.bridgeId, client: connection, backend: backend) } catch {
            var response = Self.failure(error.status, error.rawValue)
            try response.headers.add(DirectRemoteProtocol.tunnelPortRefusedHeader, "1")
            return .refused(try Self.signed(response, by: grant))
        }
        // From here a revocation finds the stream; one that came earlier is visible now.
        guard await auth.isPaired(.bridge(grant.bridgeId)) else {
            await previews.finish(stream)
            throw DirectRemoteAuthError.unauthorized
        }
        return .open(stream, try Self.signed(accepted, by: grant))
    }

    private nonisolated func serveTunnel(_ connection: NWConnection, _ request: DirectHTTPRequest, early: Data) async throws {
        var refusal: DirectHTTPResponse
        do {
            switch try await admitTunnel(connection, request) {
            case .refused(let response): refusal = response
            case .open(let stream, let response):
                if (try? await connection.sendAll(response.serialized(), timeout: timing.idle)) != nil {
                    await stream.run(early: early, idle: timing.idle, closeGrace: timing.closeGrace)
                }
                await previews.finish(stream)
                return
            }
        } catch let error where !(error is DirectHTTPError) { refusal = Self.refusal(error) }
        try refusal.headers.add("Connection", "close")
        try await connection.sendAll(refusal.serialized(), timeout: timing.idle, isLast: true)
        await connection.drain(for: timing.closeGrace)
    }

    // MARK: events

    private struct EventsAdmission {
        /// A browser is only half signed in until `hello`.
        let client: DirectClientID
        let response: DirectHTTPResponse
    }

    private func admitEvents(_ request: DirectHTTPRequest) async throws -> EventsAdmission {
        guard let origin = publicOrigin, Self.origin(of: request) == origin else { throw DirectHTTPError.malformed }
        let response = try Self.upgradeResponse(to: request)
        if request.headers[DirectRemoteProtocol.bridgeIDHeader] != nil {
            let grant = try await auth.verifyBridgeUpgrade(request, hostOrigin: origin)
            return EventsAdmission(client: .bridge(grant.bridgeId), response: try Self.signed(response, by: grant))
        }
        let session = try await auth.verifyWebUpgrade(sessionToken: DirectCookies.value(DirectRemoteProtocol.sessionCookieName, in: request.headers),
                                                      origin: request.headers["Origin"], expectedOrigin: origin)
        return EventsAdmission(client: .web(session), response: response)
    }

    private nonisolated func serveEvents(_ connection: NWConnection, _ request: DirectHTTPRequest, early: Data) async throws {
        let admission: EventsAdmission
        do { admission = try await admitEvents(request) } catch let error where !(error is DirectHTTPError) {
            let response = Self.refusal(error)
            try await connection.sendAll(response.serialized(), timeout: timing.idle, isLast: true)
            await connection.drain(for: timing.closeGrace)
            return
        }
        try await connection.sendAll(admission.response.serialized(), timeout: timing.idle)
        let socket = DirectEventsSocket(connection, client: admission.client, closeGrace: timing.closeGrace)
        // From here a revocation finds the socket; one that came earlier is visible in the check after it.
        hub.add(socket)
        defer { hub.remove(socket) }
        var helloTimer: Task<Void, Never>?
        if case .bridge = admission.client {
            try await signIn(socket)
            if socket.isSignedIn { await backend?.bridgeConnected(socket.id) }
        } else {
            helloTimer = Task { [hello = timing.hello] in
                guard (try? await Task.sleep(for: hello)) != nil, !socket.isSignedIn else { return }
                socket.close(DirectWSCloseCode.unauthorized)
            }
        }
        // Browsers cannot send pings; an answered ping keeps the idle timer from ending a quiet connection.
        let pings = Task { [interval = timing.idle / 3] in
            while (try? await Task.sleep(for: interval)) != nil { socket.send(DirectWSFrame(opcode: .ping, payload: Data())) }
        }
        defer { helloTimer?.cancel(); pings.cancel() }
        await readEvents(socket, early: early)
        hub.remove(socket)
        switch admission.client {
        case .web: if let peer = socket.peer { await backend?.disconnected(peer) }
        case .bridge(let id):
            if !hub.onlineBridges.contains(id) { await relay.disconnected(id) }
            await backend?.bridgeDisconnected(socket.id)
        }
    }

    private nonisolated func readEvents(_ socket: DirectEventsSocket, early: Data) async {
        var assembler = DirectWSMessageAssembler(limits: .control, expectsMask: true)
        assembler.append(early)
        do {
            while true {
                while let event = try assembler.next(), !socket.isClosing {
                    switch event {
                    case .ping(let payload): socket.send(DirectWSFrame(opcode: .pong, payload: payload))
                    case .pong: break
                    case .close(let code):
                        socket.close(code ?? DirectWSCloseCode.normal)
                    case .text(let text) where !socket.isSignedIn:
                        guard case .web(let session) = socket.client,
                              let hello = try? DirectRemoteProtocol.decoder().decode(DirectEventsHello.self, from: Data(text.utf8)),
                              hello.type == DirectEventsHello.messageType,
                              await auth.verifyHello(sessionId: session, originToken: hello.originToken) else {
                            socket.close(DirectWSCloseCode.unauthorized)
                            break
                        }
                        try await signIn(socket)
                        if socket.isSignedIn { await relay.connected(session) }
                        if let peer = socket.peer { await backend?.connected(peer) }
                    case .binary where !socket.isSignedIn: socket.close(DirectWSCloseCode.unauthorized)
                    case .text(let text):
                        guard let packet = try? DirectRemoteProtocol.decoder().decode(DirectEventsPacket.self, from: Data(text.utf8)) else { break }
                        if case .bridge(let id) = socket.client { await relay.receive(packet, from: id) }
                        guard let peer = socket.peer, [DirectEventsPacket.live, DirectEventsPacket.voice].contains(packet.type) else { break }
                        await backend?.receive(packet, from: peer)
                    case .binary: break
                    }
                }
                if socket.isClosing { await socket.connection.drain(for: timing.closeGrace); return }
                guard let data = try await socket.connection.receiveSome(timeout: timing.idle) else { return }
                if !socket.isClosing { assembler.append(data) }
            }
        } catch let error as DirectWSError {
            socket.close(error.closeCode)
            await socket.connection.drain(for: timing.closeGrace)
        } catch {
            // Disconnected or silent.
            return
        }
    }

    private nonisolated func signIn(_ socket: DirectEventsSocket) async throws {
        let message = DirectEventsMessage(type: DirectEventsMessage.helloAck, environmentId: try await auth.environmentId())
        let text = String(decoding: try DirectRemoteProtocol.encoder().encode(message), as: UTF8.self)
        guard await auth.isPaired(socket.client) else { socket.close(DirectWSCloseCode.unauthorized); return }
        socket.signIn(ack: DirectWSFrame(opcode: .text, payload: Data(text.utf8)))
    }

    // MARK: answers

    private static func upgradeRequired() throws -> DirectHTTPResponse {
        var response = failure(426, "upgrade_required")
        try response.headers.add("Upgrade", "websocket")
        return response
    }
    /// The 101 for a complete WebSocket handshake.
    private static func upgradeResponse(to request: DirectHTTPRequest) throws -> DirectHTTPResponse {
        guard request.headers.contains("Connection", token: "upgrade"), request.headers["Sec-WebSocket-Version"] == "13",
              let key = request.headers["Sec-WebSocket-Key"], DirectWebSocket.isValidKey(key) else { throw DirectHTTPError.malformed }
        return try DirectHTTPResponse(status: 101, headers: [
            "Upgrade": "websocket", "Connection": "Upgrade", "Sec-WebSocket-Accept": DirectWebSocket.accept(key: key)
        ])
    }
    private static func signed(_ response: DirectHTTPResponse, by grant: DirectBridgeGrant) throws -> DirectHTTPResponse {
        var response = response
        try response.headers.add(DirectRemoteProtocol.serverSignatureHeader, grant.serverSignature(status: response.status))
        return response
    }
    /// The answer to a failed sign-in of a WebSocket.
    private static func refusal(_ error: any Error) -> DirectHTTPResponse {
        error as? DirectRemoteAuthError == .unauthorized ? failure(401, "unauthorized") : failure(500, "internal_error")
    }

    /// The origin the client dialed. `tailscale serve` passes `Host` on unchanged and always ends TLS itself.
    private static func origin(of request: DirectHTTPRequest) -> String {
        let host = (request.headers["Host"] ?? "").lowercased()
        return "https://" + (host.hasSuffix(":443") ? String(host.dropLast(4)) : host)
    }

    static func json(_ value: some Encodable) throws -> DirectHTTPResponse {
        try DirectHTTPResponse(status: 200, headers: jsonHeaders, body: DirectRemoteProtocol.encoder().encode(value))
    }
    private static var jsonHeaders: KeyValuePairs<String, String> {
        ["Content-Type": "application/json", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff"]
    }

    /// Nil when there is no backend.
    private static func answer(_ result: Result<some Encodable, DirectActionError>?) throws -> DirectHTTPResponse {
        switch result ?? .failure(.unavailable) {
        case .success(let value): try json(value)
        case .failure(let error): failure(error.status, error.errorCode, message: error.message)
        }
    }

    static func failure(_ status: Int, _ code: String, message: String? = nil) -> DirectHTTPResponse {
        guard var response = try? json(DirectErrorResponse(errorCode: code, message: message)) else { preconditionFailure("A constant response is valid") }
        response.status = status
        return response
    }
    private static func methodNotAllowed(_ allowed: String) -> DirectHTTPResponse {
        var response = failure(405, "method_not_allowed")
        try? response.headers.add("Allow", allowed)
        return response
    }
}

/// The `updated` field of messages: UTC with milliseconds, so equal lengths compare as text.
public enum DirectTimestamp {
    private static let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    public static func string(_ date: Date) -> String { date.formatted(style) }
    public static func date(_ text: String) -> Date? { (try? style.parse(text)) ?? (try? Date.ISO8601FormatStyle().parse(text)) }
}

// MARK: sockets

extension NWConnection {
    /// Serial, so the callbacks of one connection keep their order; they only resume waiting tasks.
    static let directRemoteQueue = DispatchQueue(label: "switchboard.direct-remote")

    /// The next bytes, or nil at the end of the stream. Silence longer than `timeout` cancels the connection.
    func receiveSome(timeout: Duration?) async throws -> Data? {
        let timer = timeout.map(cancelTimer)
        defer { timer?.cancel() }
        return try await withCheckedThrowingContinuation { continuation in
            receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { data, _, isComplete, error in
                if let data, !data.isEmpty { continuation.resume(returning: data) }
                else if let error { continuation.resume(throwing: error) }
                else if isComplete { continuation.resume(returning: nil) }
                else { continuation.resume(returning: Data()) }
            }
        }
    }

    /// `isLast` ends our direction of the stream; the peer can still send. The timeout holds for each part, so a large file may take longer.
    func sendAll(_ data: Data, timeout: Duration, isLast: Bool = false) async throws {
        var rest = data[...]
        repeat {
            let part = rest.prefix(256 * 1024)
            rest = rest.dropFirst(part.count)
            try await sendPart(part, timeout: timeout, isLast: isLast && rest.isEmpty)
        } while !rest.isEmpty
    }

    private func sendPart(_ data: Data, timeout: Duration, isLast: Bool) async throws {
        let timer = cancelTimer(timeout)
        defer { timer.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            send(content: data, contentContext: isLast ? .finalMessage : .defaultMessage, isComplete: isLast, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Reads and drops what the peer still sends: closing with unread bytes resets the connection and can destroy our last answer.
    func drain(for limit: Duration) async {
        let timer = cancelTimer(limit)
        defer { timer.cancel() }
        while let data = try? await receiveSome(timeout: limit), !data.isEmpty {}
    }

    func cancelTimer(_ delay: Duration) -> Task<Void, Never> {
        Task { if (try? await Task.sleep(for: delay)) != nil { self.cancel() } }
    }
}

/// One upgraded connection. Frames are written in call order.
private final class DirectEventsSocket: Sendable {
    /// A client that does not read must not grow the app's memory.
    private static let maxQueuedBytes = 8 * 1024 * 1024
    private struct State {
        var isSignedIn = false, isClosing = false
        var queuedBytes = 0
    }
    let connection: NWConnection
    let client: DirectClientID
    /// One for each connection: the tabs of a browser share its session.
    let id = UUID()
    /// Nil for a bridge.
    var peer: DirectEventsPeer? {
        guard case .web(let session) = client else { return nil }
        return DirectEventsPeer(session: session, connection: id)
    }
    private let closeGrace: Duration
    private let state = LockedValue(State())

    init(_ connection: NWConnection, client: DirectClientID, closeGrace: Duration) {
        self.connection = connection; self.client = client; self.closeGrace = closeGrace
    }

    var isSignedIn: Bool { state.withLock { $0.isSignedIn } }
    var isClosing: Bool { state.withLock { $0.isClosing } }

    /// The acknowledgement leaves before any broadcast can.
    func signIn(ack: DirectWSFrame) {
        state.withLock {
            guard !$0.isClosing else { return }
            write(ack.encoded(), &$0)
            $0.isSignedIn = true
        }
    }

    func send(_ frame: DirectWSFrame, signedInOnly: Bool = false) {
        state.withLock {
            guard !$0.isClosing, $0.isSignedIn || !signedInOnly else { return }
            write(frame.encoded(), &$0)
        }
    }

    /// The reader ends when the peer closes too, at the latest after the grace time.
    func close(_ code: UInt16, sent: @escaping @Sendable () -> Void = {}) {
        let isFirst = state.withLock {
            guard !$0.isClosing else { return false }
            $0.isClosing = true
            return true
        }
        guard isFirst else { sent(); return }
        connection.send(content: DirectWSFrame.close(code).encoded(), completion: .contentProcessed { _ in sent() })
        Task { [connection, closeGrace] in
            try? await Task.sleep(for: closeGrace)
            connection.cancel()
        }
    }

    private func write(_ data: Data, _ state: inout State) {
        state.queuedBytes += data.count
        guard state.queuedBytes <= Self.maxQueuedBytes else { state.isClosing = true; connection.cancel(); return }
        connection.send(content: data, completion: .contentProcessed { [weak self] _ in
            self?.state.withLock { $0.queuedBytes -= data.count }
        })
    }
}

/// Every open connection. A lock instead of an actor: quitting the app must close them synchronously.
private final class DirectEventsHub: Sendable {
    private struct State {
        var listener: NWListener?
        var connections: [ObjectIdentifier: NWConnection] = [:]
        var sockets: [ObjectIdentifier: DirectEventsSocket] = [:]
        var isShutDown = false
    }
    private let state = LockedValue(State())

    /// Replaces the listener; false after shutdown.
    func open(_ listener: NWListener) -> Bool {
        let (accepted, previous) = state.withLock { state -> (Bool, NWListener?) in
            guard !state.isShutDown else { return (false, listener) }
            defer { state.listener = listener }
            return (true, state.listener)
        }
        previous?.cancel()
        return accepted
    }

    func add(_ connection: NWConnection) -> Bool {
        state.withLock {
            guard !$0.isShutDown else { return false }
            $0.connections[ObjectIdentifier(connection)] = connection
            return true
        }
    }
    func remove(_ connection: NWConnection) { state.withLock { $0.connections[ObjectIdentifier(connection)] = nil } }
    func add(_ socket: DirectEventsSocket) { state.withLock { $0.sockets[ObjectIdentifier(socket)] = socket } }
    func remove(_ socket: DirectEventsSocket) { state.withLock { $0.sockets[ObjectIdentifier(socket)] = nil } }

    var onlineBridges: Set<UUID> {
        Set(sockets.compactMap { socket in
            guard case .bridge(let id) = socket.client, socket.isSignedIn, !socket.isClosing else { return nil }
            return id
        })
    }
    private var sockets: [DirectEventsSocket] { state.withLock { Array($0.sockets.values) } }

    func broadcast(_ text: String) {
        let frame = DirectWSFrame(opcode: .text, payload: Data(text.utf8))
        for socket in sockets { socket.send(frame, signedInOnly: true) }
    }

    func send(_ text: String, connections: Set<UUID>?) {
        let frame = DirectWSFrame(opcode: .text, payload: Data(text.utf8))
        for socket in sockets where connections?.contains(socket.id) ?? (socket.peer != nil) { socket.send(frame, signedInOnly: true) }
    }

    /// To every signed-in connection of one client; false when it has none.
    func send(_ packet: DirectEventsPacket, to client: DirectClientID) -> Bool {
        guard let data = try? DirectRemoteProtocol.encoder().encode(packet) else { return false }
        let targets = sockets.filter { $0.client == client && $0.isSignedIn && !$0.isClosing }
        for socket in targets { socket.send(DirectWSFrame(opcode: .text, payload: data), signedInOnly: true) }
        return !targets.isEmpty
    }

    func close(_ client: DirectClientID, code: UInt16) {
        for socket in sockets where socket.client == client { socket.close(code) }
    }

    /// Stops listening, tells every WebSocket why and drops the plain HTTP connections.
    func closeAll(code: UInt16, sent: DispatchGroup? = nil) {
        let (listener, connections, sockets) = state.withLock { state in
            defer { state.listener = nil }
            return (state.listener, Array(state.connections.values), Array(state.sockets.values))
        }
        listener?.cancel()
        let upgraded = Set(sockets.map { ObjectIdentifier($0.connection) })
        for connection in connections where !upgraded.contains(ObjectIdentifier(connection)) { connection.cancel() }
        for socket in sockets {
            sent?.enter()
            socket.close(code) { sent?.leave() }
        }
    }

    /// At app exit: a quit and a staged restart look the same here, so clients are told to come back. Waits only for the close frames to leave.
    func shutdown() {
        state.withLock { $0.isShutDown = true }
        let sent = DispatchGroup()
        closeAll(code: DirectWSCloseCode.serviceRestart, sent: sent)
        _ = sent.wait(timeout: .now() + .milliseconds(300))
    }
}

final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<Result>(_ body: (inout Value) throws -> Result) rethrows -> Result {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

// MARK: web app

/// The bundled web app. Only the copy inside the signed app is served; a folder agents can write to would run their script with the user's session.
public struct DirectWebDist: Sendable {
    private static let infoName = "web-build-info.json"
    private let root: String?
    private let expectedSourceHash: String?

    /// `expectedSourceHash` is the hash of the current web sources, when the caller knows it.
    public init(expectedSourceHash: String? = nil) {
        var folder = Bundle.main.resourceURL?.appendingPathComponent("WebDist", isDirectory: true)
        #if DEBUG
        if let path = ProcessInfo.processInfo.environment["SWITCHBOARD_WEB_DIST"], !path.isEmpty { folder = URL(fileURLWithPath: path, isDirectory: true) }
        #endif
        self.init(folder: folder, expectedSourceHash: expectedSourceHash)
    }
    #if DEBUG
    /// A folder of a test.
    public init(root: URL, expectedSourceHash: String? = nil) { self.init(folder: root, expectedSourceHash: expectedSourceHash) }
    #endif
    private init(folder: URL?, expectedSourceHash: String?) {
        self.expectedSourceHash = expectedSourceHash
        var info = stat()
        // The folder itself must not be a link; links above it, such as /var, are resolved once.
        if let folder, lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, let real = realpath(folder.path, nil) {
            root = String(cString: real)
            free(real)
        } else {
            root = nil
        }
    }

    public func status() -> DirectWebDistStatus {
        guard let file = open("index.html") else { return .missing }
        file.close()
        guard let expectedSourceHash else { return .ok }
        return buildInfo()?.webSourceHash == expectedSourceHash ? .ok : .stale
    }

    public func buildInfo() -> DirectWebBuildInfo? {
        guard let file = open(Self.infoName) else { return nil }
        defer { file.close() }
        return (try? file.read(0..<file.size)).flatMap { try? JSONDecoder().decode(DirectWebBuildInfo.self, from: $0) }
    }

    func response(path: String, range: String?, environmentId: String) throws -> DirectHTTPResponse {
        guard let decoded = path.removingPercentEncoding else { return DirectRemoteServer.failure(400, "bad_request") }
        if decoded == "/" || decoded == "/index.html" { return try index(environmentId) }
        guard let file = open(String(decoded.dropFirst())) else { return DirectRemoteServer.failure(404, "not_found") }
        defer { file.close() }
        let isHashed = decoded.hasPrefix("/assets/")
        return try DirectByteRange.response(range: range, size: file.size, headers: [
            "Content-Type": Self.contentType(decoded), "X-Content-Type-Options": "nosniff",
            "Cache-Control": isHashed ? "public, max-age=31536000, immutable" : "no-cache"
        ], read: file.read)
    }

    private func index(_ environmentId: String) throws -> DirectHTTPResponse {
        var status = 503, html = Self.fallbackPage
        if let file = open("index.html") {
            defer { file.close() }
            status = 200
            html = String(decoding: try file.read(0..<file.size), as: UTF8.self)
        }
        let meta = "<meta name=\"\(DirectRemoteProtocol.directMetaName)\" content=\"\(environmentId)\">"
        // Right after the opening tag: scripts in `<head>` already see it.
        let head = html.range(of: "<head[^>]*>", options: [.regularExpression, .caseInsensitive])
        html.insert(contentsOf: meta, at: head?.upperBound ?? html.startIndex)
        return try DirectHTTPResponse(status: status, headers: [
            "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store", "X-Content-Type-Options": "nosniff", "X-Frame-Options": "DENY"
        ], body: Data(html.utf8))
    }

    private struct File {
        let descriptor: Int32
        let size: Int
        func close() { Darwin.close(descriptor) }
        func read(_ range: Range<Int>) throws -> Data {
            var bytes = [UInt8](repeating: 0, count: range.count), done = 0
            while done < bytes.count {
                let count = bytes.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress?.advanced(by: done), range.count - done, off_t(range.lowerBound + done)) }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw CocoaError(.fileReadUnknown) }
                done += count
            }
            return Data(bytes)
        }
    }

    /// A regular file inside the folder. `O_NOFOLLOW_ANY` refuses a link in any part of the path, also one that appears during the call.
    private func open(_ relative: String) -> File? {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard let root, !relative.utf8.contains(0), parts.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") }) else { return nil }
        let descriptor = Darwin.open(root + "/" + relative, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { Darwin.close(descriptor); return nil }
        return File(descriptor: descriptor, size: Int(info.st_size))
    }

    private static func contentType(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "css": "text/css; charset=utf-8"
        case "html": "text/html; charset=utf-8"
        case "json", "map": "application/json"
        case "webmanifest": "application/manifest+json"
        case "svg": "image/svg+xml"
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "ico": "image/x-icon"
        case "woff2": "font/woff2"
        case "wasm": "application/wasm"
        case "txt": "text/plain; charset=utf-8"
        default: "application/octet-stream"
        }
    }

    /// Both languages: the browser of another device does not share the app's language.
    private static var fallbackPage: String {
        let sections = AppLanguage.allCases.map { language in
            let title = L10n.text("Веб-приложение не собрано", "The web app is not built", language: language)
            let text = L10n.text("Switchboard работает, но в этой сборке нет веб-приложения. Собери Web и установи Switchboard на Mac Studio заново.",
                                 "Switchboard is running, but this build has no web app. Build Web and install Switchboard on the Mac Studio again.", language: language)
            return "<section lang=\"\(language.rawValue)\"><h1>\(title)</h1><p>\(text)</p></section>"
        }
        return """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">\
        <title>Switchboard</title><style>:root{color-scheme:light dark}body{font:16px/1.5 system-ui;max-width:36rem;margin:10vh auto;padding:0 1rem}h1{font-size:1.25rem}</style>\
        </head><body>\(sections.joined())</body></html>
        """
    }
}
