import CryptoKit
import Foundation
import Testing
import ContextCore
@testable import ContextDesk

private actor PushCenterTransport: APNsTransport {
    var requests: [URLRequest] = []
    let status: Int
    let body: String
    init(status: Int = 200, body: String = "{}") { self.status = status; self.body = body }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/2", headerFields: [:])!)
    }
    var count: Int { requests.count }
}

@MainActor private func pushCenterFixture(_ transport: PushCenterTransport) throws -> (MobilePushCenter, RemoteAPI, RemotePushDevice) {
    let center = MobilePushCenter()
    let pem = P256.Signing.PrivateKey().pemRepresentation
    center.readKey = { Data(pem.utf8) }
    center.supportsPush = { _ in true }
    center.makeSender = { APNsClient(credentials: $0, transport: transport) }
    let row = RemotePushDevice(id: UUID().uuidString, token: String(repeating: "ab", count: 32),
        environment: "development", topic: "com.contextdesk.mobile", locale: "en")
    center.fetchDevices = { _ in [row] }
    center.away = { true }
    let api = try RemoteAPI(url: "https://push.invalid", key: "sb_publishable_fixture",
                           storage: .init(read: { _ in nil }, write: { _, _ in }))
    return (center, api, row)
}
private func pushCenterEvent() -> PushEvent {
    PushEvent(id: UUID().uuidString, subject: .approval, chat: "chat", project: "project", created: Date())
}

@Test @MainActor func pushCenterDisabledAndFilteredEventsNeverReachTransport() async throws {
    let transport = PushCenterTransport()
    let (center, api, _) = try pushCenterFixture(transport)
    center.valid = { _ in true }
    center.post(pushCenterEvent())
    #expect(await transport.count == 0)
    await center.enable(api: api, mac: UUID().uuidString, keyID: "ABCDEFGHIJ", teamID: "ABCDEFGHIJ")
    center.valid = { _ in false }
    center.post(pushCenterEvent())
    await center.waitForCurrentDelivery()
    #expect(await transport.count == 0)
    center.reset()
}

@Test @MainActor func pushCenterDeletesGoneTokenWithTimestampGuard() async throws {
    let transport = PushCenterTransport(status: 410, body: #"{"reason":"Unregistered","timestamp":1000000}"#)
    let (center, api, row) = try pushCenterFixture(transport)
    var removed: (RemotePushDevice, Date)?
    center.deleteDevice = { _, device, since in removed = (device, since) }
    center.valid = { _ in true }
    await center.enable(api: api, mac: UUID().uuidString, keyID: "ABCDEFGHIJ", teamID: "ABCDEFGHIJ")
    center.post(pushCenterEvent()); await center.waitForCurrentDelivery()
    #expect(removed?.0 == row)
    #expect(removed?.1 == Date(timeIntervalSince1970: 1000))
    center.reset()
}

@Test @MainActor func pushCenterCredentialErrorStopsFurtherSends() async throws {
    let transport = PushCenterTransport(status: 403, body: #"{"reason":"InvalidProviderToken"}"#)
    let (center, api, _) = try pushCenterFixture(transport)
    center.valid = { _ in true }
    await center.enable(api: api, mac: UUID().uuidString, keyID: "ABCDEFGHIJ", teamID: "ABCDEFGHIJ")
    center.post(pushCenterEvent()); await center.waitForCurrentDelivery()
    #expect(center.status.contains("InvalidProviderToken"))
    // Toggling access with the same rejected key must not resume sends.
    await center.enable(api: api, mac: UUID().uuidString, keyID: "ABCDEFGHIJ", teamID: "ABCDEFGHIJ")
    center.post(pushCenterEvent()); await center.waitForCurrentDelivery()
    #expect(await transport.count == 1)
    center.reset()
}

private actor PushCenterWebTransport: WebPushTransport {
    var count = 0
    let status: Int
    init(status: Int = 201) { self.status = status }
    func send(_ request: URLRequest) async throws -> (status: Int, retryAfter: TimeInterval?, body: Data) {
        count += 1
        return (status, nil, Data())
    }
}

@Test @MainActor func pushCenterWorksWithWebPushOnlyWithoutAPNsKey() async throws {
    let transport = PushCenterWebTransport(status: 410)
    let center = MobilePushCenter()
    var savedKey: Data?
    var publishedPublicKey: String?
    var deletedSub: RemoteWebPushSubscription?
    center.readKey = { nil }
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
    await center.enable(api: api, mac: UUID().uuidString, keyID: "", teamID: "")
    #expect(center.webPushReady == true)
    #expect(savedKey != nil)
    #expect(publishedPublicKey != nil)

    center.post(pushCenterEvent())
    await center.waitForCurrentDelivery()
    #expect(await transport.count == 1)
    #expect(deletedSub == sub)
    center.reset()
}
