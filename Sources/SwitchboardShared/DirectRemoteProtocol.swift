import CryptoKit
import Foundation

/// Names both ends of the Direct Tailscale connection use: the Mac Studio server, the MacBook bridge and `Web/`.
public enum DirectRemoteProtocol {
    public static let protocolVersion = 1

    // MARK: Web session
    public static let sessionCookieName = "sb_direct_session"
    public static let originTokenHeader = "X-Switchboard-Origin-Token"
    /// The `<meta>` tag the server adds to `index.html`; its content is the environment id.
    public static let directMetaName = "switchboard-direct"

    // MARK: bridge requests
    public static let bridgeIDHeader = "X-Switchboard-Bridge-Id"
    public static let timestampHeader = "X-Switchboard-Timestamp"
    public static let nonceHeader = "X-Switchboard-Nonce"
    public static let signatureHeader = "X-Switchboard-Sig"
    public static let serverSignatureHeader = "X-Switchboard-Server-Sig"
    /// Sent with a 404 when nothing listens on the requested port of the Mac Studio.
    public static let tunnelPortRefusedHeader = "X-Switchboard-Tunnel-Port-Refused"

    /// The pairing-code socket in the app's data folder; `scripts/direct-pair-code.sh` connects to it.
    public static let adminSocketName = "direct-admin.sock"
}

/// Which Mac answers and which protocol it speaks.
public struct DirectRemoteEnvironmentInfo: Codable, Equatable, Sendable {
    public var environmentId: String
    public var protocolVersion: Int
    public var webBuildId: String?

    public init(environmentId: String, protocolVersion: Int = DirectRemoteProtocol.protocolVersion, webBuildId: String? = nil) {
        self.environmentId = environmentId
        self.protocolVersion = protocolVersion
        self.webBuildId = webBuildId
    }
}

/// One line of JSON sent to the admin socket.
public struct DirectAdminRequest: Codable, Equatable, Sendable {
    public static let mintPairCode = "mint_pair_code"
    /// A plain string: a newer script may send an action this build does not know, and the server answers with an error.
    public var action: String

    public init(action: String) { self.action = action }
}

/// The one-line JSON answer: `pairCode` on success, otherwise a stable `error` code.
public struct DirectAdminResponse: Codable, Equatable, Sendable {
    public var ok: Bool
    public var pairCode: String?
    public var error: String?

    public init(pairCode: String) { ok = true; self.pairCode = pairCode }
    public init(error: String) { ok = false; self.error = error }
}

// MARK: codes

/// Whether a MacBook bridge serves the browser that asks.
public enum DirectBridgeState: String, Codable, CaseIterable, Sendable {
    case online = "bridge_online"
    /// A bridge is connected, but this browser is not linked to it.
    case unlinked = "bridge_unlinked"
    case offline = "bridge_offline"
    case updateRequired = "bridge_update_required"
}

public enum DirectVersionStatus: String, Codable, CaseIterable, Sendable {
    case ok
    case bridgeTooOld = "bridge_too_old"
    case serverTooOld = "server_too_old"
}

/// Problems the Mac Studio reports once when it enters the state.
public enum DirectRemoteAlertCode: String, Codable, CaseIterable, Sendable {
    case tailscaleConflict = "direct_tailscale_conflict"
    case bindFailed = "direct_bind_failed"
    case funnelEnabled = "direct_funnel_enabled"
}

public enum DirectWebDistStatus: String, Codable, CaseIterable, Sendable {
    case ok
    case missing = "web_dist_missing"
    case stale = "web_dist_stale"
}

public enum DirectClientKind: String, Codable, Sendable { case web, bridge }

// MARK: messages

extension DirectRemoteProtocol {
    /// Every message of the `/api/v1` surface: ISO 8601 dates, sorted keys.
    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }
    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

/// `web-build-info.json` of a web build.
public struct DirectWebBuildInfo: Codable, Equatable, Sendable {
    public var commit: String
    public var protocolVersion: Int
    public var webSourceHash: String

    public init(commit: String, protocolVersion: Int, webSourceHash: String) {
        self.commit = commit; self.protocolVersion = protocolVersion; self.webSourceHash = webSourceHash
    }
}

public struct DirectErrorResponse: Codable, Equatable, Sendable {
    public var errorCode: String
    public init(errorCode: String) { self.errorCode = errorCode }
}

public struct DirectPairRequest: Codable, Equatable, Sendable {
    public var code: String
    public var kind: DirectClientKind
    public var deviceName: String

    public init(code: String, kind: DirectClientKind, deviceName: String) {
        self.code = code; self.kind = kind; self.deviceName = deviceName
    }
}

/// A browser gets `sessionId` and `originToken` (its other secret is the cookie), a bridge gets `bridgeId` and `bridgeAuthKey`.
public struct DirectPairResponse: Codable, Equatable, Sendable {
    public var environmentId: String
    public var protocolVersion: Int
    public var sessionId: UUID?
    public var originToken: String?
    public var bridgeId: UUID?
    /// 32 random bytes in base64url. Sent only here; later requests prove the key with `DirectHMAC`.
    public var bridgeAuthKey: String?

    public init(environmentId: String, sessionId: UUID, originToken: String) {
        self.environmentId = environmentId; protocolVersion = DirectRemoteProtocol.protocolVersion
        self.sessionId = sessionId; self.originToken = originToken
    }
    public init(environmentId: String, bridgeId: UUID, bridgeAuthKey: String) {
        self.environmentId = environmentId; protocolVersion = DirectRemoteProtocol.protocolVersion
        self.bridgeId = bridgeId; self.bridgeAuthKey = bridgeAuthKey
    }
}

public struct DirectMintCodeResponse: Codable, Equatable, Sendable {
    public var pairCode: String
    public var expiresAt: Date
    public init(pairCode: String, expiresAt: Date) { self.pairCode = pairCode; self.expiresAt = expiresAt }
}

/// A paired browser or bridge, without its secrets.
public struct DirectSessionSummary: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var kind: DirectClientKind
    public var deviceName: String
    public var createdAt: Date
    public var lastSeenAt: Date
    /// The session that asked.
    public var current: Bool

    public init(id: UUID, kind: DirectClientKind, deviceName: String, createdAt: Date, lastSeenAt: Date, current: Bool) {
        self.id = id; self.kind = kind; self.deviceName = deviceName
        self.createdAt = createdAt; self.lastSeenAt = lastSeenAt; self.current = current
    }
}

public struct DirectSessionsResponse: Codable, Equatable, Sendable {
    public var sessions: [DirectSessionSummary]
    public init(sessions: [DirectSessionSummary]) { self.sessions = sessions }
}

public struct DirectBootstrapResponse: Codable, Equatable, Sendable {
    public var environmentId: String
    public var protocolVersion: Int
    public var webBuildId: String?
    /// The owner key of the browser's transcript cache.
    public var directOwner: String
    public var bridgeState: DirectBridgeState
    public var versionStatus: DirectVersionStatus?

    public init(environmentId: String, webBuildId: String?, bridgeState: DirectBridgeState, versionStatus: DirectVersionStatus? = nil) {
        self.environmentId = environmentId; protocolVersion = DirectRemoteProtocol.protocolVersion
        self.webBuildId = webBuildId; directOwner = "direct:" + environmentId
        self.bridgeState = bridgeState; self.versionStatus = versionStatus
    }
}

/// The first frame of a browser on `/api/v1/events`; the server sends nothing before it.
public struct DirectEventsHello: Codable, Equatable, Sendable {
    public static let messageType = "hello"
    public var type: String
    public var originToken: String
    public init(originToken: String) { type = Self.messageType; self.originToken = originToken }
}

/// A server message on `/api/v1/events`.
public struct DirectEventsMessage: Codable, Equatable, Sendable {
    public static let helloAck = "hello_ack"
    /// A plain string: a newer server may send a type this client does not know, and the client ignores it.
    public var type: String
    public var environmentId: String
    public var protocolVersion: Int

    public init(type: String, environmentId: String) {
        self.type = type; self.environmentId = environmentId; protocolVersion = DirectRemoteProtocol.protocolVersion
    }
}

/// A message in either direction on `/api/v1/events` after the sign-in. The payload has the fields of the Supabase broadcast of the same name.
public struct DirectEventsPacket: Codable, Equatable, Sendable {
    /// Server only: `entity` (`device`, `command` or `web`) and `device`, with `revision`, `id` and `status`, or `chat`.
    public static let changed = "changed"
    /// Live text and state of the watched chat, detail requests and their answers.
    public static let live = "live"
    public static let voice = "voice"
    /// Server only: `status` is `pending`, `restarting` or `none`.
    public static let restart = "restart"
    /// A plain string: the other side ignores a type it does not know.
    public var type: String
    public var payload: [String: String]

    public init(type: String, payload: [String: String]) { self.type = type; self.payload = payload }
}

/// Finishes an upload whose chunks the server has. `filename` may instead have been sent as the chunk `name`.
public struct DirectAttachmentCommit: Codable, Equatable, Sendable {
    public var filename: String?
    public var mediaType: String
    public var byteCount: Int
    public var sha256: String

    public init(filename: String? = nil, mediaType: String, byteCount: Int, sha256: String) {
        self.filename = filename; self.mediaType = mediaType; self.byteCount = byteCount; self.sha256 = sha256
    }
}

public struct DirectAttachmentToken: Codable, Equatable, Sendable {
    /// A path with a query on the same origin.
    public var url: String
    public var expiresAt: Date
    public init(url: String, expiresAt: Date) { self.url = url; self.expiresAt = expiresAt }
}

// MARK: signatures

/// The mutual proof between a bridge and the server. Both ends sign fields joined with `|`; the raw key never travels after pairing.
/// Timestamps are Unix seconds in decimal, `hostOrigin` is `https://host[:port]` without the default port, signatures are lowercase hex.
public enum DirectHMAC {
    public static func sha256Hex(_ data: Data) -> String { hex(SHA256.hash(data: data)) }

    public static func requestSignature(key: Data, method: String, pathAndQuery: String, hostOrigin: String,
                                        timestamp: String, nonce: String, body: Data) -> String {
        sign([method, pathAndQuery, hostOrigin, timestamp, nonce, sha256Hex(body)], key: key)
    }
    public static func verifyRequest(_ signature: String, key: Data, method: String, pathAndQuery: String, hostOrigin: String,
                                     timestamp: String, nonce: String, body: Data) -> Bool {
        verify(signature, [method, pathAndQuery, hostOrigin, timestamp, nonce, sha256Hex(body)], key: key)
    }

    public static func upgradeSignature(key: Data, pathAndQuery: String, hostOrigin: String, timestamp: String, webSocketKey: String) -> String {
        sign(["ws", pathAndQuery, hostOrigin, timestamp, webSocketKey], key: key)
    }
    public static func verifyUpgrade(_ signature: String, key: Data, pathAndQuery: String, hostOrigin: String,
                                     timestamp: String, webSocketKey: String) -> Bool {
        verify(signature, ["ws", pathAndQuery, hostOrigin, timestamp, webSocketKey], key: key)
    }

    /// The server's answer to one request. For a WebSocket upgrade `nonce` is the `Sec-WebSocket-Key` and `status` is 101.
    public static func serverSignature(key: Data, nonce: String, status: Int, environmentId: String) -> String {
        sign(["server", nonce, String(status), environmentId], key: key)
    }
    public static func verifyServer(_ signature: String, key: Data, nonce: String, status: Int, environmentId: String) -> Bool {
        verify(signature, ["server", nonce, String(status), environmentId], key: key)
    }

    private static func sign(_ fields: [String], key: Data) -> String {
        hex(HMAC<SHA256>.authenticationCode(for: Data(fields.joined(separator: "|").utf8), using: SymmetricKey(data: key)))
    }
    /// A field with the separator could stand for two other fields, so it never verifies.
    private static func verify(_ signature: String, _ fields: [String], key: Data) -> Bool {
        guard !fields.contains(where: { $0.contains("|") }), let code = bytes(hex: signature) else { return false }
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(fields.joined(separator: "|").utf8), using: SymmetricKey(data: key))
    }

    private static func hex(_ bytes: some Sequence<UInt8>) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
    private static func bytes(hex: String) -> Data? {
        let digits = Array(hex.utf8)
        guard digits.count == SHA256.byteCount * 2 else { return nil }
        var result = Data()
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = nibble(digits[index]), let low = nibble(digits[index + 1]) else { return nil }
            result.append(high << 4 | low)
        }
        return result
    }
    private static func nibble(_ digit: UInt8) -> UInt8? {
        switch digit {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): digit - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): digit - UInt8(ascii: "a") + 10
        default: nil
        }
    }
}
