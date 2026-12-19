import Foundation

/// One fake host for archive downloads: responses by path, every request recorded. No real network.
package final class CatalogHost: @unchecked Sendable {
    package struct Response {
        package var status = 200
        package var headers: [String: String] = [:]
        package var body = Data()
        package var fail = false
        package init(status: Int = 200, headers: [String: String] = [:], body: Data = Data(), fail: Bool = false) {
            self.status = status; self.headers = headers; self.body = body; self.fail = fail
        }
    }
    package let name = UUID().uuidString.lowercased() + ".invalid"
    private let lock = NSLock()
    private var responses: [String: (URLRequest) -> Response] = [:]
    private(set) var requestLog: [URLRequest] = []

    package init() {}
    package func serve(_ path: String, _ handler: @escaping (URLRequest) -> Response) { lock.withLock { responses[path] = handler } }
    package func serve(_ path: String, body: Data, headers: [String: String] = [:]) { serve(path) { _ in Response(headers: headers, body: body) } }
    package func url(_ path: String) -> URL { URL(string: "https://\(name)\(path)")! }
    package var requests: [URLRequest] { lock.withLock { requestLog } }

    package func respond(_ request: URLRequest) -> Response {
        lock.withLock {
            requestLog.append(request)
            return responses[request.url?.path ?? ""]?(request) ?? Response(status: 404)
        }
    }

    package var configuration: URLSessionConfiguration {
        CatalogURLProtocol.hosts.withLock { $0[name] = self }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CatalogURLProtocol.self]
        return configuration
    }
    deinit { CatalogURLProtocol.hosts.withLock { $0[name] = nil } }
}

package final class CatalogLocked<Value>: @unchecked Sendable {
    private let lock = NSLock(); private var value: Value
    package init(_ value: Value) { self.value = value }
    package func withLock<T>(_ body: (inout Value) -> T) -> T { lock.withLock { body(&value) } }
}

package final class CatalogURLProtocol: URLProtocol, @unchecked Sendable {
    package static let hosts = CatalogLocked<[String: CatalogHost]>([:])
    package static func host(_ request: URLRequest) -> CatalogHost? {
        guard let name = request.url?.host else { return nil }
        return hosts.withLock { $0[name] }
    }
    package override class func canInit(with request: URLRequest) -> Bool { host(request) != nil }
    package override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    package override func startLoading() {
        guard let host = Self.host(request) else { client?.urlProtocol(self, didFailWithError: URLError(.cancelled)); return }
        let response = host.respond(request)
        if response.fail { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: response.status, httpVersion: "HTTP/1.1",
                                                             headerFields: response.headers)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: response.body)
        client?.urlProtocolDidFinishLoading(self)
    }
    package override func stopLoading() {}
}

package func catalogTemporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("agent-catalog-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath()
}
