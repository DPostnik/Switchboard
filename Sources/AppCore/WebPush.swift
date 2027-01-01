import CryptoKit
import Foundation
import Security

// Mac-side Web Push sender: VAPID (RFC 8292) + aes128gcm payload encryption (RFC 8291 / RFC 8188).
// Never log or expose the private key, JWT, auth secret, or subscription endpoints.

/// VAPID P-256 signing keypair owned by the Mac. Descriptions never include key material.
public struct WebPushCredentials: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public static let defaultSubject = "https://switchboard.daniilpostnik.com"
    public let subject: String
    public let rawRepresentation: Data
    /// Uncompressed 65-byte P-256 public key (0x04 || X || Y) encoded as base64url for `applicationServerKey` and VAPID `k`.
    public let publicKeyBase64URL: String

    public init(rawRepresentation: Data, subject: String = Self.defaultSubject) throws {
        let key = try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation)
        self.subject = subject
        self.rawRepresentation = key.rawRepresentation
        self.publicKeyBase64URL = WebPushCrypto.base64URL(key.publicKey.x963Representation)
    }

    public static func generate(subject: String = Self.defaultSubject) -> WebPushCredentials {
        let key = P256.Signing.PrivateKey()
        return try! WebPushCredentials(rawRepresentation: key.rawRepresentation, subject: subject)
    }

    var key: P256.Signing.PrivateKey { get throws { try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation) } }
    public var description: String { "WebPushCredentials(subject: \(subject))" }
    public var debugDescription: String { description }
}

/// RFC 8291 (`aes128gcm`) encryption and RFC 8292 (VAPID) signing using CryptoKit.
public enum WebPushCrypto {
    public enum Failure: Error, Equatable, Sendable {
        case invalidPublicKey
        case invalidAuthSecret
        case invalidSalt
        case invalidEndpoint
        case randomFailed
    }

    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func decodeBase64URL(_ text: String) -> Data? {
        var base64 = text
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        return Data(base64Encoded: base64)
    }

    /// Encrypts `payload` according to RFC 8291 (`aes128gcm`) and returns the full HTTP body (RFC 8188 header + ciphertext + tag).
    public static func encrypt(
        payload: Data,
        userPublicKey: Data,
        authSecret: Data,
        salt: Data? = nil,
        ephemeralKey: P256.KeyAgreement.PrivateKey? = nil,
        recordSize: UInt32 = 4096
    ) throws -> Data {
        guard userPublicKey.count == 65, userPublicKey.first == 0x04,
              let uaPublic = try? P256.KeyAgreement.PublicKey(x963Representation: userPublicKey) else {
            throw Failure.invalidPublicKey
        }
        guard authSecret.count == 16 else { throw Failure.invalidAuthSecret }

        let saltBytes: Data
        if let salt {
            guard salt.count == 16 else { throw Failure.invalidSalt }
            saltBytes = salt
        } else {
            var bytes = [UInt8](repeating: 0, count: 16)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw Failure.randomFailed
            }
            saltBytes = Data(bytes)
        }

        let asPrivate = ephemeralKey ?? P256.KeyAgreement.PrivateKey()
        let asPublicBytes = asPrivate.publicKey.x963Representation // 65 bytes
        let sharedSecret = try asPrivate.sharedSecretFromKeyAgreement(with: uaPublic)

        // RFC 8291 §3.3:
        // PRK_key = HKDF-Extract(auth_secret, ecdh_secret)
        // key_info = "WebPush: info\0" || ua_public || as_public
        // IKM = HKDF-Expand(PRK_key, key_info, 32)
        var keyInfo = Data("WebPush: info\0".utf8)
        keyInfo.append(userPublicKey)
        keyInfo.append(asPublicBytes)
        let ikm = sharedSecret.hkdfDerivedSymmetricKey(
            using: SHA256.self,
            salt: authSecret,
            sharedInfo: keyInfo,
            outputByteCount: 32
        )

        // PRK = HKDF-Extract(salt, IKM)
        // CEK = HKDF-Expand(PRK, "Content-Encoding: aes128gcm\0", 16)
        // NONCE = HKDF-Expand(PRK, "Content-Encoding: nonce\0", 12)
        let cek = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: saltBytes,
            info: Data("Content-Encoding: aes128gcm\0".utf8),
            outputByteCount: 16
        )
        let nonceKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: saltBytes,
            info: Data("Content-Encoding: nonce\0".utf8),
            outputByteCount: 12
        )
        let nonceData = nonceKey.withUnsafeBytes { Data($0) }
        let nonce = try AES.GCM.Nonce(data: nonceData)

        // RFC 8188 §2: plaintext || 0x02 (final record delimiter, no extra padding)
        var padded = payload
        padded.append(0x02)
        let sealed = try AES.GCM.seal(padded, using: cek, nonce: nonce)

        // RFC 8188 §2.1 header: salt (16) || rs (4 BE) || idlen (1 = 65) || keyid (65) || ciphertext || tag (16)
        var body = Data()
        body.reserveCapacity(16 + 4 + 1 + asPublicBytes.count + sealed.ciphertext.count + sealed.tag.count)
        body.append(saltBytes)
        var rsBE = recordSize.bigEndian
        withUnsafeBytes(of: &rsBE) { body.append(contentsOf: $0) }
        body.append(UInt8(asPublicBytes.count))
        body.append(asPublicBytes)
        body.append(sealed.ciphertext)
        body.append(sealed.tag)
        return body
    }

    /// RFC 8292 `Authorization: vapid t=<jwt>, k=<publicKey>` header for `endpoint`'s origin.
    public static func vapidAuthorization(endpoint: URL, credentials: WebPushCredentials, now: Date = Date()) throws -> String {
        guard let scheme = endpoint.scheme?.lowercased(), scheme == "https",
              let host = endpoint.host?.lowercased(), !host.isEmpty else {
            throw Failure.invalidEndpoint
        }
        let origin = if let port = endpoint.port, port != 443 { "\(scheme)://\(host):\(port)" } else { "\(scheme)://\(host)" }
        let exp = Int(now.addingTimeInterval(12 * 3600).timeIntervalSince1970)
        let header = #"{"alg":"ES256","typ":"JWT"}"#
        let claimsObj: [String: Any] = ["aud": origin, "exp": exp, "sub": credentials.subject]
        let claims = try JSONSerialization.data(withJSONObject: claimsObj, options: [.sortedKeys, .withoutEscapingSlashes])
        let input = base64URL(Data(header.utf8)) + "." + base64URL(claims)
        let signature = try credentials.key.signature(for: Data(input.utf8))
        let jwt = input + "." + base64URL(signature.rawRepresentation)
        return "vapid t=\(jwt), k=\(credentials.publicKeyBase64URL)"
    }
}

/// One Web Push alert payload and delivery metadata (plaintext JSON <= 3800 bytes so aes128gcm stays under 4096 bytes).
public struct WebPushRequest: Sendable, Equatable {
    public static let payloadLimit = 3800
    public static let detailLimit = 300
    public var ttl: Int
    public var urgency: String
    public var topic: String?
    public var payload: Data

    public static func alert(
        event: PushEvent,
        subscription: RemoteWebPushSubscription,
        mac: String,
        badge: Int?,
        detail: Bool
    ) -> WebPushRequest {
        let language = subscription.language
        var title = Self.clip(event.subject.title(language: language), 200)
        var body = Self.clip(event.project, 200)
        if case .hostHealth(_, let fixture) = event.subject {
            body = Self.clip(HostHealthAlert.localizedBody(fixture: fixture, language: language), detailLimit)
        } else if case .directRemoteAlert(let code) = event.subject {
            body = Self.clip(code.localizedBody(language: language), detailLimit)
        } else if case .manualLiveRequired(let count) = event.subject {
            let project = Self.clip(event.project, 120)
            body = L10n.text("\(project): ждут проверки и публикации: \(count).", "\(project): changes that wait for your check and publication: \(count).", language: language)
        } else if detail {
            var parts: [String] = []
            if let chatTitle = event.chatTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !chatTitle.isEmpty {
                parts.append(Self.clip(event.project, 80) + " · " + Self.clip(chatTitle, 120))
            } else {
                parts.append(Self.clip(event.project, 120))
            }
            if let text = event.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                parts.append(Self.clip(text, detailLimit))
            }
            body = parts.joined(separator: "\n")
        }
        let marker = PushMarker(kind: event.kind, device: mac, chat: event.chat, event: event.id)
        let url: String = if let chat = event.chat,
                             let encoded = chat.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
            "/#/chat/" + encoded
        } else {
            "/"
        }
        let tag: String? = switch event.kind {
        case .turn: event.chat.map { "turn:" + $0 }
        case .action, .attention, .hostHealth: event.id
        case .test: "switchboard:test"
        case .withdraw: nil
        }

        func encode() -> Data {
            var dict: [String: Any] = [
                "title": title,
                "body": body,
                "url": url,
                PushMarker.key: marker.dictionary,
            ]
            if let tag { dict["tag"] = tag }
            if let badge { dict["badge"] = max(0, badge) }
            return Self.json(dict)
        }

        var data = encode()
        while data.count > payloadLimit {
            let excess = data.count - payloadLimit + 3
            if body.count > 1 { body = Self.shorten(body, by: excess) }
            else if title.count > 1 { title = Self.shorten(title, by: excess) }
            else { break }
            data = encode()
        }

        let topic: String? = switch event.kind {
        case .turn: event.chat.map { shortTopic("turn:\($0)") }
        case .action, .attention, .hostHealth: shortTopic(event.id)
        case .test, .withdraw: nil
        }
        let ttl = event.lifetime > 0 ? Int(event.lifetime) : 60
        let urgency = (event.kind == .action || event.kind == .hostHealth || event.kind == .test) ? "high" : "normal"
        return WebPushRequest(ttl: ttl, urgency: urgency, topic: topic, payload: data)
    }

    /// RFC 8030 §5.4 Topic header: at most 32 URL-safe base64 characters.
    static func shortTopic(_ value: String) -> String {
        let digest = Data(SHA256.hash(data: Data(value.utf8)).prefix(24))
        return WebPushCrypto.base64URL(digest) // 24 bytes -> 32 base64url chars
    }

    static func json(_ value: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    }

    static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    static func shorten(_ text: String, by count: Int) -> String {
        let keep = max(0, text.count - count - 1)
        return keep == 0 ? "…" : String(text.prefix(keep)) + "…"
    }
}

public enum WebPushOutcome: Sendable, Equatable {
    case delivered
    case subscriptionGone
    case credentials(String)
    case retry(TimeInterval)
    case unreachable
    case rejected(String)
}

public protocol WebPushTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (status: Int, retryAfter: TimeInterval?, body: Data)
}

public struct WebPushSessionTransport: WebPushTransport {
    private let session: URLSession
    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        session = URLSession(configuration: config)
    }
    public func send(_ request: URLRequest) async throws -> (status: Int, retryAfter: TimeInterval?, body: Data) {
        let (data, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        let retry = http?.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
        return (http?.statusCode ?? 0, retry, data)
    }
}

/// Sends encrypted Web Push messages to browser push endpoints with VAPID authentication.
public actor WebPushClient {
    private let credentials: WebPushCredentials
    private let clock: @Sendable () -> Date
    private let transport: any WebPushTransport

    public init(
        credentials: WebPushCredentials,
        clock: @escaping @Sendable () -> Date = { Date() },
        transport: any WebPushTransport = WebPushSessionTransport()
    ) {
        self.credentials = credentials
        self.clock = clock
        self.transport = transport
    }

    public func send(_ request: WebPushRequest, subscription: RemoteWebPushSubscription) async -> WebPushOutcome {
        do { try subscription.validate() } catch { return .rejected("InvalidSubscription") }
        guard let url = URL(string: subscription.endpoint),
              let uaPublic = WebPushCrypto.decodeBase64URL(subscription.p256dh),
              let authSecret = WebPushCrypto.decodeBase64URL(subscription.auth) else {
            return .rejected("InvalidSubscription")
        }
        let encrypted: Data
        let authorization: String
        do {
            encrypted = try WebPushCrypto.encrypt(payload: request.payload, userPublicKey: uaPublic, authSecret: authSecret)
            authorization = try WebPushCrypto.vapidAuthorization(endpoint: url, credentials: credentials, now: clock())
        } catch {
            return .rejected("EncryptionFailed")
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.httpBody = encrypted
        urlRequest.timeoutInterval = 20
        urlRequest.setValue("aes128gcm", forHTTPHeaderField: "Content-Encoding")
        urlRequest.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(String(max(0, request.ttl)), forHTTPHeaderField: "TTL")
        urlRequest.setValue(request.urgency, forHTTPHeaderField: "Urgency")
        urlRequest.setValue(authorization, forHTTPHeaderField: "Authorization")
        if let topic = request.topic {
            urlRequest.setValue(topic, forHTTPHeaderField: "Topic")
        }

        let response: (status: Int, retryAfter: TimeInterval?, body: Data)
        do {
            response = try await transport.send(urlRequest)
        } catch {
            return .unreachable
        }

        switch response.status {
        case 200, 201, 202:
            return .delivered
        case 404, 410:
            return .subscriptionGone
        case 401, 403:
            return .credentials("HTTP \(response.status)")
        case 429:
            return .retry(max(60, response.retryAfter ?? 60))
        case 500...599:
            return .retry(max(20, response.retryAfter ?? 20))
        default:
            return .rejected("HTTP \(response.status)")
        }
    }
}
