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
