import CryptoKit
import Foundation
import Testing
import ContextCore
@testable import ContextDesk

private actor PushCenterWebTransport: WebPushTransport {
    var count = 0
    let status: Int
    init(status: Int = 201) { self.status = status }
    func send(_ request: URLRequest) async throws -> (status: Int, retryAfter: TimeInterval?, body: Data) {
        count += 1
        return (status, nil, Data())
    }
}

private func pushCenterEvent() -> PushEvent {
    PushEvent(id: UUID().uuidString, subject: .approval, chat: "chat", project: "project", created: Date())
}

@MainActor private func webPushCenterFixture(_ transport: PushCenterWebTransport) throws -> (MobilePushCenter, RemoteAPI, RemoteWebPushSubscription) {
    let center = MobilePushCenter()
    var savedKey: Data?
    center.readWebPushKey = { savedKey }
    center.saveWebPushKey = { savedKey = $0 }
    center.supportsWebPush = { _ in true }
    center.publishWebPushKey = { _, _ in }
    center.makeWebPushSender = { WebPushClient(credentials: $0, transport: transport) }
    let ua = P256.KeyAgreement.PrivateKey()
    let sub = RemoteWebPushSubscription(
        id: UUID().uuidString.lowercased(),
        endpoint: "https://web.push.apple.com/QHSampleEndpointToken1234567890",
        p256dh: WebPushCrypto.base64URL(ua.publicKey.x963Representation),
        auth: WebPushCrypto.base64URL(Data(repeating: 7, count: 16)),
        locale: "ru"
    )
    center.fetchWebSubscriptions = { _ in [sub] }
    center.away = { true }
    let api = try RemoteAPI(url: "https://push.invalid", key: "sb_publishable_fixture",
                           storage: .init(read: { _ in nil }, write: { _, _ in }))
    return (center, api, sub)
}

@Test @MainActor func pushCenterDisabledAndFilteredEventsNeverReachTransport() async throws {
    let transport = PushCenterWebTransport()
    let (center, api, _) = try webPushCenterFixture(transport)
    center.valid = { _ in true }
    center.post(pushCenterEvent())
    #expect(await transport.count == 0)
    await center.enable(api: api, mac: UUID().uuidString)
    center.valid = { _ in false }
    center.post(pushCenterEvent())
    await center.waitForCurrentDelivery()
    #expect(await transport.count == 0)
    center.reset()
}

@Test @MainActor func pushCenterDeliversWebPushAndRemovesGoneSubscriptions() async throws {
    let transport = PushCenterWebTransport(status: 410)
    let center = MobilePushCenter()
    var savedKey: Data?
    var publishedPublicKey: String?
    var deletedSub: RemoteWebPushSubscription?
    center.readWebPushKey = { savedKey }
    center.saveWebPushKey = { savedKey = $0 }
    center.supportsWebPush = { _ in true }
    center.publishWebPushKey = { _, key in publishedPublicKey = key }
    center.makeWebPushSender = { WebPushClient(credentials: $0, transport: transport) }
    let ua = P256.KeyAgreement.PrivateKey()
    let sub = RemoteWebPushSubscription(
        id: UUID().uuidString.lowercased(),
        endpoint: "https://web.push.apple.com/QHSampleEndpointToken1234567890",
        p256dh: WebPushCrypto.base64URL(ua.publicKey.x963Representation),
        auth: WebPushCrypto.base64URL(Data(repeating: 7, count: 16)),
        locale: "ru"
    )
    center.fetchWebSubscriptions = { _ in [sub] }
    center.deleteWebSubscription = { _, item, _ in deletedSub = item }
    center.away = { true }
    center.valid = { _ in true }

    let api = try RemoteAPI(url: "https://push.invalid", key: "sb_publishable_fixture",
                           storage: .init(read: { _ in nil }, write: { _, _ in }))
    await center.enable(api: api, mac: UUID().uuidString)
    #expect(center.webPushReady == true)
    #expect(savedKey != nil)
    #expect(publishedPublicKey != nil)

    center.post(pushCenterEvent())
    await center.waitForCurrentDelivery()
    #expect(await transport.count == 1)
    #expect(deletedSub == sub)
    center.reset()
}
