import Foundation
@testable import AppCore

// Shared by MobilePushTests and WebChatTests.
package final class PushRecorder: @unchecked Sendable {
    package let lock = NSLock()
    package var requests: [(method: String, url: String, body: Data?)] = []
    package var status = 200
    package var response = Data("[]".utf8)
    /// Answers by URL instead of `response`.
    package var respond: ((String) -> Data)?
    package init() {}
}

package final class PushRecorderRegistry: @unchecked Sendable {
    package let lock = NSLock()
    package var entries: [String: PushRecorder] = [:]
    package init() {}
    package func get(_ host: String) -> PushRecorder? { lock.withLock { entries[host] } }
    package func set(_ host: String, _ value: PushRecorder?) { lock.withLock { entries[host] = value } }
}

package final class PushURLProtocol: URLProtocol, @unchecked Sendable {
    package static let registry = PushRecorderRegistry()
    package override class func canInit(with request: URLRequest) -> Bool { registry.get(request.url!.host!) != nil }
    package override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    package override func startLoading() {
        guard let recorder = Self.registry.get(request.url!.host!) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled)); return
        }
        var body = request.httpBody
        if body == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data(); var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; data.append(buffer, count: count) }
            body = data
        }
        let (status, data) = recorder.lock.withLock {
            recorder.requests.append((request.httpMethod ?? "", request.url!.absoluteString, body))
            return (recorder.status, recorder.respond?(request.url!.absoluteString) ?? recorder.response)
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    package override func stopLoading() {}
}

package func pushAPI(_ recorder: PushRecorder, host: String) throws -> RemoteAPI {
    PushURLProtocol.registry.set(host, recorder)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [PushURLProtocol.self]
    let session = try JSONSerialization.data(withJSONObject: ["access_token": "a", "refresh_token": "r",
        "expires_at": Date().timeIntervalSince1970 + 3600, "user": ["id": "11111111-1111-1111-1111-111111111111"]])
    return try RemoteAPI(url: "https://" + host, key: "sb_publishable_fixture", transport: URLSession(configuration: configuration),
                         storage: RemoteSessionStorage(read: { _ in session }, write: { _, _ in }))
}
