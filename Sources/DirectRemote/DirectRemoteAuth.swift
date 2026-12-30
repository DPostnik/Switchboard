import AppCore
import CryptoKit
import Foundation
import SwitchboardShared

public enum DirectRemoteAuthError: Error, Equatable, Sendable {
    case unauthorized
    /// The stored pairings cannot be read by this build. `revokeAll` starts over.
    case corruptState
}

/// A paired browser. Only hashes of its two secrets are kept.
public struct DirectWebSession: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var deviceName: String
    var sessionTokenHash: Data
    var originTokenHash: Data
    public let createdAt: Date
    public var lastSeenAt: Date
}

/// A paired MacBook bridge. The key itself is kept because an HMAC needs it.
public struct DirectBridge: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var deviceName: String
    var bridgeAuthKey: Data
    public var linkedWebSessionIds: Set<UUID>
    public let createdAt: Date
    public var lastSeenAt: Date
}

public struct DirectWebCredentials: Equatable, Sendable {
    public let sessionId: UUID
    /// Goes only into the `HttpOnly` cookie.
    public let sessionToken: String
    /// Goes only into `localStorage`, which is separate for each port; a cookie is not.
    public let originToken: String
}

public struct DirectPairingCode: Equatable, Sendable {
    public let code: String
    public let expiresAt: Date
}

public enum DirectClientID: Hashable, Sendable {
    case web(UUID), bridge(UUID)
}

/// A verified bridge request, able to sign the answer to exactly that request.
public struct DirectBridgeGrant: Sendable {
    public let bridgeId: UUID
    let nonce: String
    let environmentId: String
    let key: Data

    /// The value of `X-Switchboard-Server-Sig` for this status.
    public func serverSignature(status: Int) -> String {
        DirectHMAC.serverSignature(key: key, nonce: nonce, status: status, environmentId: environmentId)
    }
}

extension RemoteSessionStorage {
    public static let directRemote = Self(
        read: { try RemoteVault.readChecked($0, service: AppIdentity.keychainDirectRemoteService) },
        write: { try RemoteVault.save($0, account: $1, service: AppIdentity.keychainDirectRemoteService) })
}

/// Pairing, sign-in checks and revocation of the Direct Tailscale server. The Keychain is read once; requests use this actor's memory.
public actor DirectRemoteAuth {
    public static let codeLifetime: TimeInterval = 5 * 60
    public static let mintedCodeLifetime: TimeInterval = 60
    static let maxWrongGuesses = 5
    static let clockWindow: TimeInterval = 30
    /// Nonces kept for one bridge, enough for 270 requests a second over the whole window.
    static let maxNonces = 16384
    private static let account = "state"
    /// `lastSeenAt` is for display, so it does not cost a Keychain write for each request.
    private static let lastSeenSaveInterval: TimeInterval = 10 * 60

    private struct State: Codable, Sendable {
        var environmentId = UUID().uuidString.lowercased()
        var sessions: [DirectWebSession] = []
        var bridges: [DirectBridge] = []
    }
    private struct ActiveCode {
        let code: String
        let expiresAt: Date
        let mintedBy: UUID?
        var wrongGuesses = 0
    }

    private let storage: RemoteSessionStorage
    private let now: @Sendable () -> Date
    private var state: State?
    private var loadTask: Task<State, Error>?
    private var lastSave: Task<Void, Error>?
    private var lastSeenSavedAt = Date.distantPast
    private var activeCode: ActiveCode?
    /// Expiry of each nonce, by bridge.
    private var nonces: [UUID: [String: Date]] = [:]
    private var onRevoke: @Sendable (DirectClientID) async -> Void = { _ in }

    public init(storage: RemoteSessionStorage = .directRemote, now: @escaping @Sendable () -> Date = { Date() }) {
        self.storage = storage; self.now = now
    }

    // MARK: state

    /// Identifies this Mac's Switchboard; stays the same when every pairing is revoked.
    public func environmentId() async throws -> String { try await loaded().environmentId }

    private func loaded() async throws -> State {
        if let state { return state }
        let task = loadTask ?? Task {
            let storage = self.storage
            if let data = try await KeychainOffMain.run({ try storage.read(Self.account) }) {
                guard let stored = try? JSONDecoder().decode(State.self, from: data) else { throw DirectRemoteAuthError.corruptState }
                return stored
            }
            let fresh = State()
            let data = try JSONEncoder().encode(fresh)
            try await KeychainOffMain.run { try storage.write(data, Self.account) }
            return fresh
        }
        loadTask = task
        do {
            let value = try await task.value
            // Another caller may have finished the load and changed the state while this one waited.
            if state == nil { state = value }
            loadTask = nil
            return state ?? value
        } catch {
            loadTask = nil
            throw error
        }
    }

    /// Saves in call order; each save writes the state of the moment it runs, so an older state never wins.
    private func save() async throws {
        let previous = lastSave
        let task = Task {
            _ = await previous?.result
            guard let state = self.state else { return }
            let data = try JSONEncoder().encode(state), storage = self.storage
            try await KeychainOffMain.run { try storage.write(data, Self.account) }
        }
        lastSave = task
        try await task.value
    }

    // MARK: pairing codes

    /// A single-use code. It replaces the previous one. A bridge that pairs with a code of a browser is linked to that browser.
    public func mintPairingCode(lifetime: TimeInterval = DirectRemoteAuth.codeLifetime, mintedBy: UUID? = nil) -> DirectPairingCode {
        // `Int.random` uses the system's cryptographic generator.
        let code = String((0..<DirectPairCode.length).map { _ in DirectPairCode.alphabet[Int.random(in: 0..<DirectPairCode.alphabet.count)] })
        let expiresAt = now().addingTimeInterval(lifetime)
        activeCode = ActiveCode(code: code, expiresAt: expiresAt, mintedBy: mintedBy)
        return DirectPairingCode(code: code, expiresAt: expiresAt)
    }

    /// Uses the code up, or counts a wrong guess against it. Without an active code nothing is counted, so nobody can lock pairing.
    private func redeem(_ guess: String) throws -> ActiveCode {
        guard var active = activeCode, active.expiresAt > now() else {
            activeCode = nil
            throw DirectRemoteAuthError.unauthorized
        }
        guard Self.matches(Self.digest(DirectPairCode.normalized(guess)), Self.digest(active.code)) else {
            active.wrongGuesses += 1
            activeCode = active.wrongGuesses >= Self.maxWrongGuesses ? nil : active
            throw DirectRemoteAuthError.unauthorized
        }
        activeCode = nil
        return active
    }

    // MARK: browsers

    public func pairWeb(code: String, deviceName: String) async throws -> DirectWebCredentials {
        _ = try await loaded()
        _ = try redeem(code)
        let credentials = DirectWebCredentials(sessionId: UUID(), sessionToken: Self.secret(), originToken: Self.secret())
        state?.sessions.append(DirectWebSession(id: credentials.sessionId, deviceName: Self.cleanName(deviceName),
                                                sessionTokenHash: Self.digest(credentials.sessionToken),
                                                originTokenHash: Self.digest(credentials.originToken), createdAt: now(), lastSeenAt: now()))
        do { try await save() } catch {
            state?.sessions.removeAll { $0.id == credentials.sessionId }
            throw error
        }
        return credentials
    }

    /// Both secrets of one session. The cookie alone is never enough: the browser sends it to every port of this host.
    public func verifyWebRequest(sessionToken: String?, originToken: String?) async throws -> DirectWebSession {
        let session = try await session(cookie: sessionToken)
        guard let originToken, Self.matches(Self.digest(originToken), session.originTokenHash) else { throw DirectRemoteAuthError.unauthorized }
        touch(.web(session.id))
        return session
    }

    /// The first half of a browser's WebSocket sign-in; a browser cannot add headers there. The socket stays closed to it until `verifyHello`.
    public func verifyWebUpgrade(sessionToken: String?, origin: String?, expectedOrigin: String) async throws -> UUID {
        let session = try await session(cookie: sessionToken)
        guard origin == expectedOrigin else { throw DirectRemoteAuthError.unauthorized }
        return session.id
    }

    public func verifyHello(sessionId: UUID, originToken: String) async -> Bool {
        guard let session = try? await loaded().sessions.first(where: { $0.id == sessionId }),
              Self.matches(Self.digest(originToken), session.originTokenHash) else { return false }
        touch(.web(sessionId))
        return true
    }

    private func session(cookie: String?) async throws -> DirectWebSession {
        guard let cookie else { throw DirectRemoteAuthError.unauthorized }
        let hash = Self.digest(cookie)
        guard let session = try await loaded().sessions.first(where: { Self.matches($0.sessionTokenHash, hash) }) else {
            throw DirectRemoteAuthError.unauthorized
        }
        return session
    }

    // MARK: bridges

    public func pairBridge(code: String, deviceName: String) async throws -> (bridgeId: UUID, bridgeAuthKey: String) {
        _ = try await loaded()
        let mintedBy = try redeem(code).mintedBy
        let id = UUID(), key = Self.randomBytes()
        let linked = state?.sessions.contains { $0.id == mintedBy } == true ? mintedBy : nil
        state?.bridges.append(DirectBridge(id: id, deviceName: Self.cleanName(deviceName), bridgeAuthKey: key,
                                           linkedWebSessionIds: linked.map { [$0] } ?? [], createdAt: now(), lastSeenAt: now()))
        do { try await save() } catch {
            state?.bridges.removeAll { $0.id == id }
            throw error
        }
        return (id, WebPushCrypto.base64URL(key))
    }

    /// Checks the signature headers of a bridge request over exactly what this server received.
    public func verifyBridgeRequest(_ request: DirectHTTPRequest, hostOrigin: String) async throws -> DirectBridgeGrant {
        guard let nonce = request.headers[DirectRemoteProtocol.nonceHeader], (16...128).contains(nonce.utf8.count) else {
            throw DirectRemoteAuthError.unauthorized
        }
        return try await verifyBridge(request, nonce: nonce) { signature, timestamp, key in
            DirectHMAC.verifyRequest(signature, key: key, method: request.method, pathAndQuery: request.target, hostOrigin: hostOrigin,
                                     timestamp: timestamp, nonce: nonce, body: request.body)
        }
    }

    /// The same for a WebSocket upgrade, where `Sec-WebSocket-Key` is the nonce.
    public func verifyBridgeUpgrade(_ request: DirectHTTPRequest, hostOrigin: String) async throws -> DirectBridgeGrant {
        guard let key = request.headers["Sec-WebSocket-Key"], DirectWebSocket.isValidKey(key) else { throw DirectRemoteAuthError.unauthorized }
        return try await verifyBridge(request, nonce: key) { signature, timestamp, authKey in
            DirectHMAC.verifyUpgrade(signature, key: authKey, pathAndQuery: request.target, hostOrigin: hostOrigin,
                                     timestamp: timestamp, webSocketKey: key)
        }
    }

    private func verifyBridge(_ request: DirectHTTPRequest, nonce: String,
                              isValid: (_ signature: String, _ timestamp: String, _ key: Data) -> Bool) async throws -> DirectBridgeGrant {
        let state = try await loaded()
        guard let id = request.headers[DirectRemoteProtocol.bridgeIDHeader].flatMap(UUID.init(uuidString:)),
              let bridge = state.bridges.first(where: { $0.id == id }),
              let timestamp = request.headers[DirectRemoteProtocol.timestampHeader], let seconds = Int64(timestamp),
              abs(Double(seconds) - now().timeIntervalSince1970) <= Self.clockWindow,
              let signature = request.headers[DirectRemoteProtocol.signatureHeader], isValid(signature, timestamp, bridge.bridgeAuthKey),
              useNonce(nonce, of: id, sentAt: Date(timeIntervalSince1970: Double(seconds))) else { throw DirectRemoteAuthError.unauthorized }
        touch(.bridge(id))
        return DirectBridgeGrant(bridgeId: id, nonce: nonce, environmentId: state.environmentId, key: bridge.bridgeAuthKey)
    }

    /// Only a validly signed request gets here, so a stranger cannot fill the cache. A full cache refuses instead of forgetting a nonce.
    private func useNonce(_ nonce: String, of bridge: UUID, sentAt: Date) -> Bool {
        var known = nonces[bridge] ?? [:]
        if known.count >= Self.maxNonces { known = known.filter { $0.value >= now() } }
        guard known[nonce] == nil, known.count < Self.maxNonces else { return false }
        // After this moment the timestamp itself is refused.
        known[nonce] = sentAt.addingTimeInterval(Self.clockWindow + 1)
        nonces[bridge] = known
        return true
    }

    public func bridgeState(webSession: UUID, onlineBridges: Set<UUID>) async throws -> DirectBridgeState {
        let online = try await loaded().bridges.filter { onlineBridges.contains($0.id) }
        if online.isEmpty { return .offline }
        return online.contains { $0.linkedWebSessionIds.contains(webSession) } ? .online : .unlinked
    }

    public func bridge(_ id: UUID) async throws -> DirectBridge? { try await loaded().bridges.first { $0.id == id } }

    public func bridgeSummaries(webSession: UUID, onlineBridges: Set<UUID>) async throws -> [DirectBridgeSummary] {
        try await loaded().bridges.filter { onlineBridges.contains($0.id) }
            .map { DirectBridgeSummary(id: $0.id, deviceName: $0.deviceName, isLinked: $0.linkedWebSessionIds.contains(webSession)) }
    }

    /// Lets one more browser use the bridge; revoking the browser ends it. Nil when either is not paired.
    @discardableResult public func linkWebSession(_ session: UUID, to bridge: UUID) async throws -> DirectBridge? {
        _ = try await loaded()
        guard isPaired(.web(session)), let index = state?.bridges.firstIndex(where: { $0.id == bridge }) else { return nil }
        if state?.bridges[index].linkedWebSessionIds.insert(session).inserted == true {
            do { try await save() } catch {
                if let index = state?.bridges.firstIndex(where: { $0.id == bridge }) { state?.bridges[index].linkedWebSessionIds.remove(session) }
                throw error
            }
        }
        // Either may have been revoked during the save.
        return isPaired(.web(session)) ? state?.bridges.first { $0.id == bridge } : nil
    }

    // MARK: sessions and revocation

    /// Called before `revoke…` returns, so the server closes the client's sockets at once.
    public func setRevocationHandler(_ handler: @escaping @Sendable (DirectClientID) async -> Void) { onRevoke = handler }

    public func summaries(current: UUID? = nil) async throws -> [DirectSessionSummary] {
        let state = try await loaded()
        return state.sessions.map {
            DirectSessionSummary(id: $0.id, kind: .web, deviceName: $0.deviceName, createdAt: $0.createdAt, lastSeenAt: $0.lastSeenAt, current: $0.id == current)
        } + state.bridges.map {
            DirectSessionSummary(id: $0.id, kind: .bridge, deviceName: $0.deviceName, createdAt: $0.createdAt, lastSeenAt: $0.lastSeenAt, current: false)
        }
    }

    public func isPaired(_ client: DirectClientID) -> Bool {
        switch client {
        case .web(let id): state?.sessions.contains { $0.id == id } == true
        case .bridge(let id): state?.bridges.contains { $0.id == id } == true
        }
    }

    /// False when there is no such session. An error means that access ended now but the Keychain still holds the session: the caller must report it.
    @discardableResult public func revokeSession(_ id: UUID) async throws -> Bool { try await revoke(.web(id)) }
    @discardableResult public func revokeBridge(_ id: UUID) async throws -> Bool { try await revoke(.bridge(id)) }

    private func revoke(_ client: DirectClientID) async throws -> Bool {
        _ = try await loaded()
        guard isPaired(client) else { return false }
        forget(client)
        await onRevoke(client)
        try await save()
        return true
    }

    public func revokeAll() async throws {
        do { _ = try await loaded() } catch DirectRemoteAuthError.corruptState { state = State() }
        activeCode = nil
        let clients = (state?.sessions ?? []).map { DirectClientID.web($0.id) } + (state?.bridges ?? []).map { DirectClientID.bridge($0.id) }
        clients.forEach(forget)
        for client in clients { await onRevoke(client) }
        try await save()
    }

    private func forget(_ client: DirectClientID) {
        switch client {
        case .web(let id):
            state?.sessions.removeAll { $0.id == id }
            for index in state?.bridges.indices ?? 0..<0 { state?.bridges[index].linkedWebSessionIds.remove(id) }
        case .bridge(let id):
            state?.bridges.removeAll { $0.id == id }
            nonces[id] = nil
        }
        if case .web(let id) = client, activeCode?.mintedBy == id { activeCode = nil }
    }

    private func touch(_ client: DirectClientID) {
        switch client {
        case .web(let id):
            if let index = state?.sessions.firstIndex(where: { $0.id == id }) { state?.sessions[index].lastSeenAt = now() }
        case .bridge(let id):
            if let index = state?.bridges.firstIndex(where: { $0.id == id }) { state?.bridges[index].lastSeenAt = now() }
        }
        guard now().timeIntervalSince(lastSeenSavedAt) >= Self.lastSeenSaveInterval else { return }
        lastSeenSavedAt = now()
        // A lost display date is not worth failing the request; the next save writes it.
        Task { try? await self.save() }
    }

    // MARK: secrets

    private static func randomBytes() -> Data { SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) } }
    private static func secret() -> String { WebPushCrypto.base64URL(randomBytes()) }
    private static func digest(_ text: String) -> Data { Data(SHA256.hash(data: Data(text.utf8))) }
    /// Compares two digests in constant time.
    private static func matches(_ left: Data, _ right: Data) -> Bool {
        left.count == right.count && zip(left, right).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }
    /// The name comes from the other device and is shown in Settings.
    private static func cleanName(_ name: String) -> String {
        let visible = name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String(String.UnicodeScalarView(visible)).trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
    }
}

// MARK: admin socket

/// `direct-admin.sock`: one JSON line in, one JSON line out, for `scripts/direct-pair-code.sh` over SSH. The app's data folder is
/// closed to agents (PERMISSIONS.md, invariant 4), and only this user can connect.
public final class DirectAdminSocketServer: @unchecked Sendable {
    private static let maxRequestBytes = 4096
    private static let clientTimeout: TimeInterval = 5
    private let url: URL
    /// A new pairing code, or nil while Direct Tailscale is off.
    private let mint: @Sendable () async -> String?
    private let queue = DispatchQueue(label: "switchboard.direct-admin", attributes: .concurrent)
    private let lock = NSLock()
    private var source: DispatchSourceRead?

    public init(url: URL = Locations.root.appendingPathComponent(DirectRemoteProtocol.adminSocketName), mint: @escaping @Sendable () async -> String?) {
        self.url = url; self.mint = mint
    }
    deinit { stop() }

    public func start() throws {
        try lock.withLock {
            guard source == nil else { return }
            let fd = try Self.listen(at: url.path)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in
                let client = accept(fd, nil, nil)
                guard client >= 0 else { return }
                guard let self else { close(client); return }
                self.queue.async { self.serve(client) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            self.source = source
        }
    }

    public func stop() {
        lock.withLock {
            guard let source else { return }
            source.cancel()
            self.source = nil
            unlink(url.path)
        }
    }

    private static func listen(at path: String) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        var info = stat()
        if lstat(path, &info) == 0 {
            // Left by a crash. Anything but a socket is not ours to delete.
            guard info.st_mode & S_IFMT == S_IFSOCK else { throw POSIXError(.EEXIST) }
            unlink(path)
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw lastError() }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        // Nobody can connect before `listen`, so the mode is in place for the first client.
        guard bound == 0, chmod(path, 0o600) == 0, Darwin.listen(fd, 8) == 0 else {
            let error = lastError()
            close(fd)
            throw error
        }
        return fd
    }
    private static func lastError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    private func serve(_ client: Int32) {
        var uid = uid_t(), gid = gid_t(), on: Int32 = 1
        var timeout = timeval(tv_sec: Int(Self.clientTimeout), tv_usec: 0)
        _ = fcntl(client, F_SETFD, FD_CLOEXEC)
        _ = fcntl(client, F_SETFL, 0)
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        guard getpeereid(client, &uid, &gid) == 0, uid == getuid(), let line = Self.readLine(client) else { close(client); return }
        Task {
            let answer = await respond(to: line)
            self.queue.async {
                if let data = try? DirectRemoteProtocol.encoder().encode(answer) { Self.write(data + Data("\n".utf8), to: client) }
                close(client)
            }
        }
    }

    private func respond(to line: Data) async -> DirectAdminResponse {
        guard let request = try? JSONDecoder().decode(DirectAdminRequest.self, from: line) else { return DirectAdminResponse(error: "invalid_request") }
        guard request.action == DirectAdminRequest.mintPairCode else { return DirectAdminResponse(error: "unknown_action") }
        guard let code = await mint() else { return DirectAdminResponse(error: "disabled") }
        return DirectAdminResponse(pairCode: code)
    }

    private static func readLine(_ fd: Int32) -> Data? {
        var line = Data(), chunk = [UInt8](repeating: 0, count: 1024)
        while line.count <= maxRequestBytes {
            let count = read(fd, &chunk, chunk.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return nil }
            line.append(contentsOf: chunk.prefix(count))
            if let end = line.firstIndex(of: UInt8(ascii: "\n")) { return line[..<end] }
        }
        return nil
    }
    private static func write(_ data: Data, to fd: Int32) {
        var rest = [UInt8](data)
        while !rest.isEmpty {
            let count = Darwin.write(fd, rest, rest.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return }
            rest.removeFirst(count)
        }
    }
}
