import CryptoKit
import Foundation
import Testing
import AppCore

private actor StubWebPushTransport: WebPushTransport {
    var requests: [URLRequest] = []
    let status: Int
    let retryAfter: TimeInterval?
    init(status: Int = 201, retryAfter: TimeInterval? = nil) {
        self.status = status
        self.retryAfter = retryAfter
    }
    func send(_ request: URLRequest) async throws -> (status: Int, retryAfter: TimeInterval?, body: Data) {
        requests.append(request)
        return (status, retryAfter, Data())
    }
    func recorded() -> [URLRequest] { requests }
}

private func makeTestSubscription(
    endpoint: String = "https://web.push.apple.com/QHSampleEndpointToken1234567890",
    locale: String = "ru"
) -> (RemoteWebPushSubscription, P256.KeyAgreement.PrivateKey, Data) {
    let uaPrivate = P256.KeyAgreement.PrivateKey()
    let auth = Data((0..<16).map { UInt8($0 + 1) })
    let sub = RemoteWebPushSubscription(
        id: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
        endpoint: endpoint,
        p256dh: WebPushCrypto.base64URL(uaPrivate.publicKey.x963Representation),
        auth: WebPushCrypto.base64URL(auth),
        locale: locale
    )
    return (sub, uaPrivate, auth)
}

@Test func webPushEncryptsAndDecryptsAccordingToRFC8291() throws {
    let (_, uaPrivate, authSecret) = makeTestSubscription()
    let uaPublicBytes = uaPrivate.publicKey.x963Representation
    let payload = Data(#"{"title":"Ответ готов","body":"Switchboard","url":"/#/chat/abc"}"#.utf8)

    let body = try WebPushCrypto.encrypt(payload: payload, userPublicKey: uaPublicBytes, authSecret: authSecret)

    // RFC 8188 header: 16-byte salt + 4-byte rs + 1-byte idlen (65) + 65-byte ephemeral pubkey
    #expect(body.count > 86 + 16)
    let salt = body.subdata(in: 0..<16)
    let idLen = body[20]
    #expect(idLen == 65)
    let asPublicBytes = body.subdata(in: 21..<86)
    let ciphertextAndTag = body.subdata(in: 86..<body.count)

    // Decrypt as the user agent (browser) per RFC 8291 §3.3
    let asPublic = try P256.KeyAgreement.PublicKey(x963Representation: asPublicBytes)
    let sharedSecret = try uaPrivate.sharedSecretFromKeyAgreement(with: asPublic)
    var keyInfo = Data("WebPush: info\0".utf8)
    keyInfo.append(uaPublicBytes)
    keyInfo.append(asPublicBytes)
    let ikm = sharedSecret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: authSecret, sharedInfo: keyInfo, outputByteCount: 32)
    let cek = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: aes128gcm\0".utf8), outputByteCount: 16)
    let nonceKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: Data("Content-Encoding: nonce\0".utf8), outputByteCount: 12)
    let nonce = try AES.GCM.Nonce(data: nonceKey.withUnsafeBytes { Data($0) })
    let tagStart = ciphertextAndTag.count - 16
    let sealedBox = try AES.GCM.SealedBox(
        nonce: nonce,
        ciphertext: ciphertextAndTag.subdata(in: 0..<tagStart),
        tag: ciphertextAndTag.subdata(in: tagStart..<ciphertextAndTag.count)
    )
    let decrypted = try AES.GCM.open(sealedBox, using: cek)
    #expect(decrypted.last == 0x02)
    #expect(decrypted.dropLast() == payload)
}

@Test func webPushVAPIDHeaderSignsValidES256JWT() throws {
    let credentials = WebPushCredentials.generate()
    let endpoint = URL(string: "https://web.push.apple.com/QHSampleEndpointToken1234567890")!
    let now = Date(timeIntervalSince1970: 1_765_000_000)

    let header = try WebPushCrypto.vapidAuthorization(endpoint: endpoint, credentials: credentials, now: now)
    #expect(header.hasPrefix("vapid t="))
    let parts = header.dropFirst("vapid ".count).split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    #expect(parts.count == 2)
    let jwt = String(parts[0].dropFirst("t=".count))
    let keyParam = String(parts[1].dropFirst("k=".count))
    #expect(keyParam == credentials.publicKeyBase64URL)

    let jwtParts = jwt.split(separator: ".")
    #expect(jwtParts.count == 3)
    let claimsData = try #require(WebPushCrypto.decodeBase64URL(String(jwtParts[1])))
    let claims = try #require(JSONSerialization.jsonObject(with: claimsData) as? [String: Any])
    #expect(claims["aud"] as? String == "https://web.push.apple.com")
    #expect(claims["sub"] as? String == WebPushCredentials.defaultSubject)
    #expect(claims["exp"] as? Int == Int(now.timeIntervalSince1970) + 12 * 3600)

    let sigData = try #require(WebPushCrypto.decodeBase64URL(String(jwtParts[2])))
    let signature = try P256.Signing.ECDSASignature(rawRepresentation: sigData)
    let pubKeyData = try #require(WebPushCrypto.decodeBase64URL(keyParam))
    let pubKey = try P256.Signing.PublicKey(x963Representation: pubKeyData)
    let signingInput = Data("\(jwtParts[0]).\(jwtParts[1])".utf8)
    #expect(pubKey.isValidSignature(signature, for: signingInput))
}

@Test func webPushSubscriptionValidationRejectsUnsafeEndpoints() {
    let (valid, _, _) = makeTestSubscription()
    #expect((try? valid.validate()) != nil)

    for badEndpoint in [
        "http://web.push.apple.com/token123456789012345",
        "https://localhost/push/token123456789012345",
        "https://127.0.0.1/push/token123456789012345",
        "https://macbook.local/push/token123456789012345",
    ] {
        let (bad, _, _) = makeTestSubscription(endpoint: badEndpoint)
        #expect((try? bad.validate()) == nil)
    }
}

@Test func webPushClientSendsEncryptedRequestAndMapsStatuses() async {
    let credentials = WebPushCredentials.generate()
    let (sub, _, _) = makeTestSubscription()
    let event = PushEvent(id: "ev-1", subject: .turnReady, chat: "chat/1", project: "Switchboard", created: Date())
    let req = WebPushRequest.alert(event: event, subscription: sub, mac: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb", badge: 2, detail: false)

    let okTransport = StubWebPushTransport(status: 201)
    let okClient = WebPushClient(credentials: credentials, transport: okTransport)
    let okOutcome = await okClient.send(req, subscription: sub)
    #expect(okOutcome == .delivered)
    let sent = await okTransport.recorded()
    #expect(sent.count == 1)
    #expect(sent[0].value(forHTTPHeaderField: "Content-Encoding") == "aes128gcm")
    #expect(sent[0].value(forHTTPHeaderField: "Authorization")?.hasPrefix("vapid t=") == true)
    #expect(sent[0].value(forHTTPHeaderField: "TTL") == "900")

    let goneClient = WebPushClient(credentials: credentials, transport: StubWebPushTransport(status: 410))
    #expect(await goneClient.send(req, subscription: sub) == .subscriptionGone)

    let retryClient = WebPushClient(credentials: credentials, transport: StubWebPushTransport(status: 429, retryAfter: 120))
    #expect(await retryClient.send(req, subscription: sub) == .retry(120))

    let authClient = WebPushClient(credentials: credentials, transport: StubWebPushTransport(status: 401))
    #expect(await authClient.send(req, subscription: sub) == .credentials("HTTP 401"))
}

@Test func manualLivePushIsUrgentAndOpensTheStartPage() throws {
    let event = PushEvent(id: "batch-pool-live:" + UUID().uuidString, subject: .manualLiveRequired(count: 2), chat: nil, project: "Switchboard", created: Date())
    for (locale, title, body) in [
        ("ru", "Проверь изменения в новой сборке", "Switchboard: ждут проверки и публикации: 2."),
        ("en", "Check the changes in the new build", "Switchboard: changes that wait for your check and publication: 2."),
    ] {
        let request = WebPushRequest.alert(event: event, subscription: makeTestSubscription(locale: locale).0, mac: UUID().uuidString, badge: 1, detail: false)
        #expect(request.urgency == "high" && request.ttl == 3600)
        let json = try #require(try JSONSerialization.jsonObject(with: request.payload) as? [String: Any])
        #expect(json["title"] as? String == title && json["body"] as? String == body && json["url"] as? String == "/")
        #expect(PushMarker(userInfo: json)?.event == event.id)
    }
}
