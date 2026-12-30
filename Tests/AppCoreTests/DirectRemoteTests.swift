import AppCore
import BridgeCore
import Darwin
import DirectRemote
import Foundation
import Network
import SwitchboardShared
import Testing
import TestSupport

@Suite struct DirectRemoteTests {
    private final class Log: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        var entries: [String] { lock.withLock { stored } }
        func add(_ entry: String) { lock.withLock { stored.append(entry) } }
    }

    @Test func shutdownRunsEachHandlerOnceNewestFirst() {
        let lifecycle = DirectRemoteLifecycle(), log = Log()
        lifecycle.onShutdown { log.add("server") }
        lifecycle.onShutdown { log.add("serve child") }
        #expect(log.entries.isEmpty)
        lifecycle.shutdown()
        lifecycle.shutdown()
        #expect(log.entries == ["serve child", "server"])
        // A start that loses the race with quitting is stopped at once.
        lifecycle.onShutdown { log.add("late") }
        #expect(log.entries.last == "late")
    }

    /// `scripts/direct-pair-code.sh` writes and reads these exact keys.
    @Test func adminMessagesMatchThePairingScript() throws {
        let request = try JSONDecoder().decode(DirectAdminRequest.self, from: Data(#"{"action":"mint_pair_code"}"#.utf8))
        #expect(request.action == DirectAdminRequest.mintPairCode)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(DirectAdminResponse(pairCode: "ABCD1234")), as: UTF8.self) == #"{"ok":true,"pairCode":"ABCD1234"}"#)
        #expect(String(decoding: try encoder.encode(DirectAdminResponse(error: "disabled")), as: UTF8.self) == #"{"error":"disabled","ok":false}"#)
    }

    @Test func theBridgeSpeaksTheSharedProtocolVersion() {
        #expect(BridgeVersionInfo(version: "1.0.0", build: "1").protocolVersion == DirectRemoteProtocol.protocolVersion)
    }

    // MARK: HTTP codec

    private func parse(_ text: String) throws -> DirectHTTPRequest? {
        var parser = DirectHTTPRequestParser()
        parser.append(Data(text.utf8))
        return try parser.next()
    }

    @Test func requestsArriveInPiecesAndBackToBack() throws {
        var parser = DirectHTTPRequestParser()
        let text = "POST /a?b=1 HTTP/1.1\r\nHost: h\r\ncontent-length: 3\r\n\r\nabcGET /next HTTP/1.1\r\nHost: h\r\n\r\nrest"
        var requests: [DirectHTTPRequest] = []
        for byte in Data(text.utf8) {
            parser.append(Data([byte]))
            while let request = try parser.next() { requests.append(request) }
        }
        #expect(requests.map(\.target) == ["/a?b=1", "/next"])
        #expect(requests.first?.path == "/a")
        #expect(requests.first?.body == Data("abc".utf8))
        #expect(parser.takeRemaining() == Data("rest".utf8))
    }

    @Test func headerAndBodySizesAreBounded() throws {
        #expect(DirectHTTPLimits.idleTimeout == 30)
        let start = "GET / HTTP/1.1\r\nHost: h\r\nX: "
        let fits = start + String(repeating: "a", count: DirectHTTPLimits.maxHeaderBytes - start.utf8.count - 4) + "\r\n\r\n"
        #expect(try parse(fits) != nil)
        #expect(throws: DirectHTTPError.headersTooLarge) { try parse(start + "a" + fits.dropFirst(start.count)) }
        #expect(throws: DirectHTTPError.headersTooLarge) { try parse(start + String(repeating: "a", count: 20_000)) }
        // The declared length is refused before the body arrives.
        func post(_ path: String, _ length: Int) throws -> DirectHTTPRequest? { try parse("POST \(path) HTTP/1.1\r\nHost: h\r\nContent-Length: \(length)\r\n\r\n") }
        let json = 2 * 1024 * 1024, attachment = 4 * 1024 * 1024
        #expect(try post("/api/v1/pair", json) == nil)
        #expect(throws: DirectHTTPError.bodyTooLarge) { try post("/api/v1/pair", json + 1) }
        #expect(try post("/api/v1/attachments/x/chunks/0", attachment) == nil)
        #expect(throws: DirectHTTPError.bodyTooLarge) { try post("/api/v1/attachments/x/chunks/0", attachment + 1) }
        #expect(DirectHTTPError.headersTooLarge.status == 431)
        #expect(DirectHTTPError.bodyTooLarge.status == 413)
    }

    @Test(arguments: [
        "Host: h\r\nContent-Length: 3\r\nTransfer-Encoding: chunked", "Host: h\r\nContent-Length: 3\r\nContent-Length: 3",
        "Host: h\r\nContent-Length: 3, 3", "Host: h\r\nContent-Length: +3", "Host: h\r\nContent-Length: -1", "Host: h\r\nContent-Length:",
        "Host: h\r\nTransfer-Encoding: chunked", "Host: h\r\nX : 1", "Host: h\r\n folded: 1", "Host: h\r\nX: a\nY: b", "Host: h\r\nX: a\rb",
        "Host: h\r\nX: a\0b", "Host: h\r\nHost: other", "X: no host", "Host: h\r\nno colon"
    ])
    func ambiguousHeadersAreRefused(_ headers: String) {
        #expect(throws: DirectHTTPError.self) { try parse("POST / HTTP/1.1\r\n\(headers)\r\n\r\nabc") }
    }

    @Test(arguments: ["GET /", "GET  / HTTP/1.1", "GET / HTTP/1.1 x", "GET http://h/ HTTP/1.1", "G(T / HTTP/1.1", "GET /é HTTP/1.1", "GET / HTTP/1.0", ""])
    func malformedRequestLinesAreRefused(_ line: String) {
        #expect(throws: DirectHTTPError.self) { try parse("\(line)\r\nHost: h\r\n\r\n") }
    }

    @Test func responsesCannotSplitHeaders() throws {
        #expect(throws: DirectHTTPError.malformed) { try DirectHTTPResponse(status: 200, headers: ["X": "a\r\nSet-Cookie: b"]) }
        #expect(throws: DirectHTTPError.malformed) { try DirectHTTPResponse(status: 200, headers: ["X\r\nY": "a"]) }
        let response = try DirectHTTPResponse(status: 404, headers: ["X": "1"], body: Data("no".utf8))
        #expect(String(decoding: response.serialized(), as: UTF8.self) == "HTTP/1.1 404 Not Found\r\nX: 1\r\nContent-Length: 2\r\n\r\nno")
        #expect(String(decoding: response.serialized(includeBody: false), as: UTF8.self).hasSuffix("Content-Length: 2\r\n\r\n"))
    }

    @Test func byteRanges() throws {
        let cases: [(String?, DirectByteRange)] = [
            (nil, .full), ("bytes=0-3", .partial(0..<4)), ("bytes=4-", .partial(4..<10)), ("bytes=-3", .partial(7..<10)), ("bytes=-99", .partial(0..<10)),
            ("bytes=8-99999999999999999999999", .partial(8..<10)), ("bytes=9-9", .partial(9..<10)), ("bytes=10-", .unsatisfiable), ("bytes=-0", .unsatisfiable),
            ("bytes=5-2", .full), ("bytes=0-1,3-4", .full), ("items=0-1", .full), ("bytes=a-b", .full), ("bytes=-", .full)
        ]
        for (header, expected) in cases { #expect(DirectByteRange.parse(header, size: 10) == expected, "\(header ?? "none")") }
        let data = Data("0123456789".utf8)
        let partial = try DirectByteRange.response(range: "bytes=2-4", size: 10, headers: ["X": "1"]) { data[$0] }
        #expect(partial.status == 206 && partial.body == Data("234".utf8))
        #expect(partial.headers["Content-Range"] == "bytes 2-4/10" && partial.headers["Accept-Ranges"] == "bytes")
        let refused = try DirectByteRange.response(range: "bytes=10-", size: 10, headers: [:]) { data[$0] }
        #expect(refused.status == 416 && refused.body.isEmpty && refused.headers["Content-Range"] == "bytes */10")
    }

    @Test func cookies() throws {
        var headers = DirectHTTPHeaders()
        try headers.add("Cookie", "xsb_direct_session=no; sb_direct_session=a=b")
        try headers.add("cookie", "other=1")
        #expect(DirectCookies.value("sb_direct_session", in: headers) == "a=b")
        #expect(DirectCookies.value("other", in: headers) == "1")
        #expect(DirectCookies.value("missing", in: headers) == nil)
        #expect(try DirectCookies.setCookie("n", value: "v", maxAge: 5) == "n=v; Max-Age=5; HttpOnly; Secure; SameSite=Strict; Path=/")
        #expect(throws: DirectHTTPError.malformed) { try DirectCookies.setCookie("n", value: "v; Domain=x", maxAge: 5) }
    }

    // MARK: WebSocket codec

    @Test func webSocketAcceptMatchesTheRFCExample() {
        #expect(DirectWebSocket.accept(key: "dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
        #expect(DirectWebSocket.isValidKey("dGhlIHNhbXBsZSBub25jZQ=="))
        #expect(!DirectWebSocket.isValidKey("c2hvcnQ="))
    }

    @Test(arguments: [0, 1, 125, 126, 65535, 65536, 256 * 1024])
    func framesSurviveBothDirections(_ size: Int) throws {
        let frame = DirectWSFrame(opcode: .binary, payload: Data((0..<size).map { UInt8(truncatingIfNeeded: $0) }))
        for mask in [nil, [1, 2, 3, 4]] as [[UInt8]?] {
            var decoder = DirectWSFrameDecoder(maxFrameBytes: 256 * 1024, expectsMask: mask != nil)
            let bytes = frame.encoded(mask: mask)
            decoder.append(bytes.dropLast())
            #expect(size == 0 && mask == nil ? true : try decoder.next() == nil)
            decoder.append(bytes.suffix(1))
            #expect(try decoder.next() == frame)
            #expect(try decoder.next() == nil)
        }
    }

    private func closeCode(_ frames: [Data], limits: DirectWSLimits = .control) -> UInt16? {
        var assembler = DirectWSMessageAssembler(limits: limits, expectsMask: true)
        do {
            for frame in frames {
                assembler.append(frame)
                while try assembler.next() != nil {}
            }
            return nil
        } catch { return (error as? DirectWSError)?.closeCode }
    }
    private func masked(_ opcode: DirectWSOpcode, _ payload: Data, fin: Bool = true) -> Data {
        DirectWSFrame(fin: fin, opcode: opcode, payload: payload).encoded(mask: [9, 8, 7, 6])
    }

    @Test func webSocketSizeLimits() {
        let frame = Data(count: 256 * 1024)
        #expect(closeCode([masked(.binary, frame)]) == nil)
        // The length alone is enough to refuse.
        #expect(closeCode([masked(.binary, frame + Data([0])).prefix(14)]) == 1009)
        let parts = [masked(.binary, frame, fin: false)] + (0..<15).map { _ in masked(.continuation, frame, fin: false) }
        #expect(closeCode(parts + [masked(.continuation, Data())]) == nil)
        #expect(closeCode(parts + [masked(.continuation, Data([1]))]) == 1009)
        #expect(closeCode([masked(.binary, Data(count: 64 * 1024))], limits: .tunnel) == nil)
        #expect(closeCode([masked(.binary, Data(count: 64 * 1024 + 1))], limits: .tunnel) == 1009)
    }

    @Test func webSocketProtocolErrors() throws {
        #expect(closeCode([DirectWSFrame(opcode: .text, payload: Data("a".utf8)).encoded()]) == 1002, "unmasked client frame")
        #expect(closeCode([Data([0xC1, 0x80, 0, 0, 0, 0])]) == 1002, "reserved bit")
        #expect(closeCode([Data([0x83, 0x80, 0, 0, 0, 0])]) == 1002, "unknown opcode")
        #expect(closeCode([masked(.ping, Data(), fin: false)]) == 1002, "fragmented control frame")
        #expect(closeCode([masked(.continuation, Data())]) == 1002, "continuation of nothing")
        #expect(closeCode([masked(.text, Data(), fin: false), masked(.text, Data())]) == 1002, "message inside a message")
        #expect(closeCode([Data([0x82, 0xFE, 0, 5, 0, 0, 0, 0])]) == 1002, "length not in the shortest form")
        #expect(closeCode([masked(.text, Data([0xFF]))]) == 1007)
        var assembler = DirectWSMessageAssembler(limits: .control, expectsMask: true)
        for data in [masked(.text, Data("при".utf8.prefix(3)), fin: false), masked(.ping, Data([7])), masked(.continuation, Data("при".utf8.dropFirst(3))),
                     DirectWSFrame.close(4001).encoded(mask: [0, 0, 0, 0])] { assembler.append(data) }
        #expect(try assembler.next() == .ping(Data([7])))
        #expect(try assembler.next() == .text("при"))
        #expect(try assembler.next() == .close(4001))
    }

    // MARK: signatures

    @Test func signaturesCoverEveryField() {
        let key = Data(repeating: 7, count: 32), body = Data("{}".utf8)
        let signature = DirectHMAC.requestSignature(key: key, method: "POST", pathAndQuery: "/a?b", hostOrigin: "https://h", timestamp: "10", nonce: "n", body: body)
        func verify(_ method: String = "POST", _ path: String = "/a?b", _ host: String = "https://h", _ time: String = "10", _ nonce: String = "n",
                    _ body: Data = Data("{}".utf8), key: Data = Data(repeating: 7, count: 32)) -> Bool {
            DirectHMAC.verifyRequest(signature, key: key, method: method, pathAndQuery: path, hostOrigin: host, timestamp: time, nonce: nonce, body: body)
        }
        #expect(verify())
        #expect(![verify("GET"), verify("POST", "/a"), verify("POST", "/a?b", "https://x"), verify("POST", "/a?b", "https://h", "11"),
                  verify("POST", "/a?b", "https://h", "10", "m"), verify("POST", "/a?b", "https://h", "10", "n", Data()),
                  verify(key: Data(repeating: 8, count: 32))].contains(true))
        // The same joined text with a moved separator.
        let shifted = DirectHMAC.requestSignature(key: key, method: "GET", pathAndQuery: "/a|b", hostOrigin: "c", timestamp: "10", nonce: "n", body: body)
        #expect(!DirectHMAC.verifyRequest(shifted, key: key, method: "GET", pathAndQuery: "/a", hostOrigin: "b|c", timestamp: "10", nonce: "n", body: body))
        let server = DirectHMAC.serverSignature(key: key, nonce: "n", status: 200, environmentId: "e")
        #expect(DirectHMAC.verifyServer(server, key: key, nonce: "n", status: 200, environmentId: "e"))
        #expect(!DirectHMAC.verifyServer(server, key: key, nonce: "n", status: 401, environmentId: "e"))
        #expect(!DirectHMAC.verifyServer("zz" + server.dropFirst(2), key: key, nonce: "n", status: 200, environmentId: "e"))
    }

    // MARK: pairing and storage

    private final class Vault: @unchecked Sendable {
        private let lock = NSLock()
        private var data: Data?
        private var refuses = false
        var stored: Data? { lock.withLock { data } }
        func set(_ value: Data?) { lock.withLock { data = value } }
        func refuse(_ value: Bool) { lock.withLock { refuses = value } }
        var storage: RemoteSessionStorage {
            RemoteSessionStorage(read: { _ in self.stored }, write: { value, _ in
                try self.lock.withLock {
                    if self.refuses { throw CocoaError(.fileWriteUnknown) }
                    self.data = value
                }
            })
        }
    }
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value = Date(timeIntervalSince1970: 1_800_000_000)
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value += seconds } }
    }

    @Test(.tags(.critical)) func pairingCodesAreSingleUseAndExpire() async throws {
        let clock = Clock(), auth = DirectRemoteAuth(storage: Vault().storage, now: { clock.now })
        await #expect(throws: DirectRemoteAuthError.unauthorized) { try await auth.pairWeb(code: "00000000", deviceName: "x") }
        let first = await auth.mintPairingCode()
        #expect(first.code.wholeMatch(of: /[0-9A-HJKMNP-TV-Z]{8}/) != nil)
        #expect(first.expiresAt == clock.now + 300)
        _ = try await auth.pairWeb(code: first.code.prefix(4).lowercased() + "-" + first.code.suffix(4), deviceName: "x")
        await #expect(throws: DirectRemoteAuthError.unauthorized) { try await auth.pairWeb(code: first.code, deviceName: "x") }
        let late = await auth.mintPairingCode(lifetime: 60)
        clock.advance(60)
        await #expect(throws: DirectRemoteAuthError.unauthorized) { try await auth.pairWeb(code: late.code, deviceName: "x") }
        // Letters read as digits: try codes until one has both.
        var ambiguous = await auth.mintPairingCode().code
        while !(ambiguous.contains("0") && ambiguous.contains("1")) { ambiguous = await auth.mintPairingCode().code }
        _ = try await auth.pairBridge(code: ambiguous.replacingOccurrences(of: "0", with: "o").replacingOccurrences(of: "1", with: "L"), deviceName: "x")
    }

    @Test(.tags(.critical)) func wrongGuessesBurnOnlyTheActiveCode() async throws {
        let auth = DirectRemoteAuth(storage: Vault().storage)
        func guessWrong(_ times: Int) async { for _ in 0..<times { _ = try? await auth.pairWeb(code: "UUUUUUUU", deviceName: "x") } }
        await guessWrong(20) // No active code: nothing to burn.
        let survives = await auth.mintPairingCode()
        await guessWrong(4)
        _ = try await auth.pairWeb(code: survives.code, deviceName: "x")
        let burned = await auth.mintPairingCode()
        await guessWrong(5)
        await #expect(throws: DirectRemoteAuthError.unauthorized) { try await auth.pairWeb(code: burned.code, deviceName: "x") }
        _ = try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: "x")
    }

    @Test(.tags(.critical)) func pairingsSurviveARestartWithoutPlainSecrets() async throws {
        let vault = Vault(), auth = DirectRemoteAuth(storage: vault.storage)
        let web = try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: " Saf\u{0}ari\n")
        let text = String(decoding: try #require(vault.stored), as: UTF8.self)
        #expect(!text.contains(web.sessionToken) && !text.contains(web.originToken))
        let next = DirectRemoteAuth(storage: vault.storage)
        let environment = try await auth.environmentId()
        #expect(try await next.environmentId() == environment)
        #expect(try await next.verifyWebRequest(sessionToken: web.sessionToken, originToken: web.originToken).deviceName == "Safari")
        let other = try await next.pairWeb(code: await next.mintPairingCode().code, deviceName: "Chrome")
        // Two valid secrets of different sessions are not one sign-in.
        for (cookie, origin) in [(web.sessionToken, other.originToken), (web.sessionToken, nil), (nil, web.originToken)] as [(String?, String?)] {
            await #expect(throws: DirectRemoteAuthError.unauthorized) { try await next.verifyWebRequest(sessionToken: cookie, originToken: origin) }
        }
    }

    @Test(.tags(.critical)) func storageFailuresNeitherPairNorForget() async throws {
        let vault = Vault(), auth = DirectRemoteAuth(storage: vault.storage)
        let environment = try await auth.environmentId()
        vault.refuse(true)
        await #expect(throws: CocoaError.self) { try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: "x") }
        #expect(try await auth.summaries().isEmpty)
        vault.refuse(false)
        let web = try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: "x")
        vault.refuse(true)
        // Access ends now, and the caller learns that the Keychain still has the session.
        await #expect(throws: CocoaError.self) { try await auth.revokeSession(web.sessionId) }
        await #expect(throws: DirectRemoteAuthError.unauthorized) { try await auth.verifyWebRequest(sessionToken: web.sessionToken, originToken: web.originToken) }
        #expect(try await auth.environmentId() == environment)
        let broken = Vault()
        broken.set(Data("{".utf8))
        let unreadable = DirectRemoteAuth(storage: broken.storage)
        await #expect(throws: DirectRemoteAuthError.corruptState) { try await unreadable.environmentId() }
        #expect(broken.stored == Data("{".utf8))
        try await unreadable.revokeAll()
        _ = try await unreadable.environmentId()
    }

    // MARK: bridge requests

    private struct BridgeSigner {
        var id: UUID
        var key: Data
        var origin = DirectRemoteTests.origin
        func headers(_ method: String, _ target: String, body: Data = Data(), nonce: String = UUID().uuidString, time: Date = Date()) -> [(String, String)] {
            let timestamp = String(Int(time.timeIntervalSince1970))
            return [(DirectRemoteProtocol.bridgeIDHeader, id.uuidString), (DirectRemoteProtocol.timestampHeader, timestamp), (DirectRemoteProtocol.nonceHeader, nonce),
                    (DirectRemoteProtocol.signatureHeader, DirectHMAC.requestSignature(key: key, method: method, pathAndQuery: target, hostOrigin: origin,
                                                                                       timestamp: timestamp, nonce: nonce, body: body))]
        }
        func upgradeHeaders(_ target: String, webSocketKey: String) -> [(String, String)] {
            let timestamp = String(Int(Date().timeIntervalSince1970))
            return [(DirectRemoteProtocol.bridgeIDHeader, id.uuidString), (DirectRemoteProtocol.timestampHeader, timestamp),
                    (DirectRemoteProtocol.signatureHeader, DirectHMAC.upgradeSignature(key: key, pathAndQuery: target, hostOrigin: origin,
                                                                                       timestamp: timestamp, webSocketKey: webSocketKey))]
        }
    }
    private func pairedBridge(_ auth: DirectRemoteAuth, mintedBy: UUID? = nil) async throws -> BridgeSigner {
        let bridge = try await auth.pairBridge(code: await auth.mintPairingCode(mintedBy: mintedBy).code, deviceName: "MacBook")
        let base64 = bridge.bridgeAuthKey.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/") + "="
        return BridgeSigner(id: bridge.bridgeId, key: try #require(Data(base64Encoded: base64)))
    }
    private func request(_ method: String, _ target: String, _ headers: [(String, String)], body: Data = Data()) throws -> DirectHTTPRequest {
        var fields = DirectHTTPHeaders()
        for (name, value) in headers { try fields.add(name, value) }
        return DirectHTTPRequest(method: method, target: target, headers: fields, body: body)
    }

    @Test(.tags(.critical)) func bridgeRequestsAreBoundToTimeContentAndOneUse() async throws {
        let clock = Clock(), auth = DirectRemoteAuth(storage: Vault().storage, now: { clock.now }), bridge = try await pairedBridge(auth)
        func isAccepted(_ request: DirectHTTPRequest, origin: String = Self.origin) async -> Bool {
            (try? await auth.verifyBridgeRequest(request, hostOrigin: origin)) != nil
        }
        let body = Data("{}".utf8)
        let good = try request("POST", "/api/v1/x?y=1", bridge.headers("POST", "/api/v1/x?y=1", body: body, time: clock.now), body: body)
        var tampered = good
        tampered.body = Data("[]".utf8)
        #expect(await !isAccepted(tampered))
        tampered = good; tampered.target = "/api/v1/x?y=2"
        #expect(await !isAccepted(tampered))
        #expect(await !isAccepted(good, origin: "https://relay.example"))
        #expect(await isAccepted(good))
        #expect(await !isAccepted(good), "replay")
        clock.advance(31)
        #expect(await !isAccepted(good), "replay after the window")
        for drift in [-31.0, 31] {
            #expect(await !isAccepted(try request("GET", "/", bridge.headers("GET", "/", time: clock.now + drift))))
        }
        for drift in [-30.0, 30] {
            #expect(await isAccepted(try request("GET", "/", bridge.headers("GET", "/", time: clock.now + drift))))
        }
        // The nonce of a request from the future stays known for as long as its timestamp is accepted.
        let early = try request("GET", "/", bridge.headers("GET", "/", time: clock.now + 30))
        #expect(await isAccepted(early))
        clock.advance(59)
        #expect(await !isAccepted(early))
        let grant = try await auth.verifyBridgeRequest(request("GET", "/", bridge.headers("GET", "/", nonce: "nonce-0123456789", time: clock.now)), hostOrigin: Self.origin)
        let environment = try await auth.environmentId()
        #expect(DirectHMAC.verifyServer(grant.serverSignature(status: 200), key: bridge.key, nonce: "nonce-0123456789", status: 200, environmentId: environment))
    }

    // MARK: server

    private static let origin = "https://studio.test.ts.net:8443"

    /// A raw client: `URLSession` hides the headers and frames these tests are about.
    private final class Client: @unchecked Sendable {
        let connection: NWConnection
        private var buffer = Data()
        init(_ port: UInt16) throws {
            connection = NWConnection(host: "127.0.0.1", port: try #require(NWEndpoint.Port(rawValue: port)), using: .tcp)
            connection.start(queue: .global())
        }
        deinit { connection.cancel() }

        func send(_ data: Data) { connection.send(content: data, completion: .idempotent) }
        /// False at the end of the stream, an error or after 10 s.
        private func fill() async -> Bool {
            let timer = Task { [connection] in if (try? await Task.sleep(for: .seconds(10))) != nil { connection.cancel() } }
            defer { timer.cancel() }
            let data: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, _, _ in continuation.resume(returning: data) }
            }
            guard let data, !data.isEmpty else { return false }
            buffer.append(data)
            return true
        }

        struct Response {
            var status: Int
            var headers: [String: String]
            var body: Data
            func decoded<T: Decodable>(_ type: T.Type) throws -> T { try DirectRemoteProtocol.decoder().decode(type, from: body) }
        }
        func request(_ method: String, _ target: String, host: String = "studio.test.ts.net:8443", _ headers: [(String, String)] = [], body: Data = Data()) async throws -> Response {
            var text = "\(method) \(target) HTTP/1.1\r\nHost: \(host)\r\n"
            for (name, value) in headers { text += "\(name): \(value)\r\n" }
            if !body.isEmpty { text += "Content-Length: \(body.count)\r\n" }
            send(Data((text + "\r\n").utf8) + body)
            return try await response(hasBody: method != "HEAD")
        }
        func response(hasBody: Bool = true) async throws -> Response {
            while buffer.firstRange(of: Data("\r\n\r\n".utf8)) == nil { try #require(await fill(), "no response") }
            let end = try #require(buffer.firstRange(of: Data("\r\n\r\n".utf8)))
            var lines = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            buffer = Data(buffer[end.upperBound...])
            let status = try #require(Int(lines.removeFirst().split(separator: " ")[1]))
            let headers = Dictionary(lines.compactMap { line in line.firstIndex(of: ":").map { (line[..<$0].lowercased(), String(line[line.index($0, offsetBy: 2)...])) } }) { first, _ in first }
            let length = hasBody && status != 101 ? Int(headers["content-length"] ?? "0") ?? 0 : 0
            while buffer.count < length { try #require(await fill(), "short body") }
            defer { buffer = Data(buffer.dropFirst(length)) }
            return Response(status: status, headers: headers, body: Data(buffer.prefix(length)))
        }

        static let webSocketKey = "dGhlIHNhbXBsZSBub25jZQ=="
        func upgrade(_ headers: [(String, String)], key: String = Client.webSocketKey) async throws -> Response {
            try await request("GET", "/api/v1/events", [("Upgrade", "websocket"), ("Connection", "keep-alive, Upgrade"), ("Sec-WebSocket-Version", "13"), ("Sec-WebSocket-Key", key)] + headers)
        }
        func sendFrame(_ opcode: DirectWSOpcode, _ payload: Data) { send(DirectWSFrame(opcode: opcode, payload: payload).encoded(mask: [1, 2, 3, 4])) }
        func hello(_ originToken: String) throws { sendFrame(.text, try JSONEncoder().encode(DirectEventsHello(originToken: originToken))) }
        /// The next event that is not a ping; nil at the end of the stream.
        func event() async throws -> DirectWSEvent? {
            while true {
                var assembler = DirectWSMessageAssembler(limits: .control, expectsMask: false)
                assembler.append(buffer)
                if let event = try assembler.next() {
                    // Server frames in these tests are short: two header bytes and the payload.
                    buffer = Data(buffer.dropFirst(2 + Int(buffer[buffer.startIndex + 1])))
                    if case .ping = event { continue }
                    return event
                }
                guard await fill() else { return nil }
            }
        }
    }

    private struct Rig {
        let auth: DirectRemoteAuth
        let server: DirectRemoteServer
        let lifecycle: DirectRemoteLifecycle
        let port: UInt16
        func client() throws -> Client { try Client(port) }
        func pairedWeb() async throws -> (id: UUID, cookie: (String, String), origin: (String, String), originToken: String) {
            let web = try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: "Safari")
            return (web.sessionId, ("Cookie", "sb_direct_session=\(web.sessionToken)"), (DirectRemoteProtocol.originTokenHeader, web.originToken), web.originToken)
        }
    }
    private func rig(webDist: URL? = nil, hello: Duration = .seconds(5), idle: Duration = .seconds(30)) async throws -> Rig {
        var timing = DirectRemoteServer.Timing()
        timing.hello = hello
        timing.idle = idle
        let auth = DirectRemoteAuth(storage: Vault().storage), lifecycle = DirectRemoteLifecycle()
        let server = DirectRemoteServer(auth: auth, webDist: DirectWebDist(root: webDist ?? URL(fileURLWithPath: "/nonexistent")), timing: timing, lifecycle: lifecycle)
        let port = try await server.start()
        await server.setPublicOrigin(Self.origin)
        return Rig(auth: auth, server: server, lifecycle: lifecycle, port: port)
    }
    private static let browserOrigin = ("Origin", origin)
    private static let json = ("Content-Type", "application/json")

    @Test(.tags(.critical)) func theCookieAloneOpensNothing() async throws {
        let rig = try await rig(), web = try await rig.pairedWeb(), other = try await rig.pairedWeb()
        let client = try rig.client(), environment = try await rig.auth.environmentId()
        let endpoints = [("GET", "/api/v1/bootstrap"), ("GET", "/api/v1/sessions"), ("DELETE", "/api/v1/sessions/\(web.id)"), ("POST", "/api/v1/pair/mint-code")]
        for (method, path) in endpoints {
            for headers in [[], [web.cookie], [web.origin], [web.cookie, other.origin]] {
                let response = try await client.request(method, path, headers)
                #expect(response.status == 401, "\(method) \(path)")
                #expect(try response.decoded(DirectErrorResponse.self).errorCode == "unauthorized")
            }
            #expect(try await client.request(method, path, host: "relay.example", [web.cookie, web.origin]).status == 421)
        }
        let sessions = try await client.request("GET", "/api/v1/sessions", [web.cookie, web.origin]).decoded(DirectSessionsResponse.self).sessions
        #expect(sessions.map(\.id) == [web.id, other.id] && sessions.map(\.current) == [true, false])
        let bootstrap = try await client.request("GET", "/api/v1/bootstrap", [web.cookie, web.origin]).decoded(DirectBootstrapResponse.self)
        #expect(bootstrap.bridgeState == .offline)
        #expect(bootstrap.directOwner == "direct:" + environment)
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func aBrowserPairsAndMintsACodeForABridge() async throws {
        let rig = try await rig(), client = try rig.client()
        func pair(_ code: String, _ kind: DirectClientKind, _ headers: [(String, String)] = [Self.json]) async throws -> Client.Response {
            try await client.request("POST", "/api/v1/pair", headers, body: JSONEncoder().encode(DirectPairRequest(code: code, kind: kind, deviceName: "Mac")))
        }
        #expect(try await pair("ABCDEFGH", .web).status == 401)
        let code = await rig.auth.mintPairingCode().code
        // Another site can neither use nor burn the code.
        for _ in 0..<6 {
            #expect(try await pair("00000000", .web, [("Content-Type", "text/plain")]).status == 415)
            #expect(try await pair("00000000", .web, [Self.json, ("Origin", "https://evil.example")]).status == 403)
        }
        let paired = try await pair(code, .web, [Self.json, Self.browserOrigin])
        let cookie = try #require(paired.headers["set-cookie"])
        #expect(paired.status == 200 && cookie.hasPrefix("sb_direct_session=") && cookie.hasSuffix("; HttpOnly; Secure; SameSite=Strict; Path=/"))
        let secret = String(cookie.dropFirst("sb_direct_session=".count).prefix { $0 != ";" })
        #expect(!String(decoding: paired.body, as: UTF8.self).contains(secret))
        let signIn = [("Cookie", "sb_direct_session=\(secret)"), (DirectRemoteProtocol.originTokenHeader, try #require(paired.decoded(DirectPairResponse.self).originToken))]
        let minted = try await client.request("POST", "/api/v1/pair/mint-code", signIn).decoded(DirectMintCodeResponse.self)
        #expect((50...60).contains(minted.expiresAt.timeIntervalSinceNow))
        let bridge = try await pair(minted.pairCode, .bridge)
        let answer = try bridge.decoded(DirectPairResponse.self)
        #expect(bridge.headers["set-cookie"] == nil && answer.originToken == nil && answer.bridgeAuthKey?.count == 43)
        // The bridge serves the browser that made its code.
        let id = try #require(answer.bridgeId), session = try #require(try paired.decoded(DirectPairResponse.self).sessionId)
        #expect(try await rig.auth.bridgeState(webSession: session, onlineBridges: [id]) == .online)
        #expect(try await rig.auth.bridgeState(webSession: UUID(), onlineBridges: [id]) == .unlinked)
        #expect(try await client.request("DELETE", "/api/v1/sessions/\(id)", signIn).status == 204)
        #expect(try await client.request("DELETE", "/api/v1/sessions/\(id)", signIn).status == 404)
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func theBridgeAndTheServerProveTheKeyToEachOther() async throws {
        let rig = try await rig(), bridge = try await pairedBridge(rig.auth), client = try rig.client(), environment = try await rig.auth.environmentId()
        let headers = bridge.headers("GET", "/api/v1/bootstrap", nonce: "nonce-0123456789")
        let response = try await client.request("GET", "/api/v1/bootstrap", headers)
        #expect(response.status == 200)
        #expect(DirectHMAC.verifyServer(response.headers["x-switchboard-server-sig"] ?? "", key: bridge.key, nonce: "nonce-0123456789", status: 200, environmentId: environment))
        let replay = try await client.request("GET", "/api/v1/bootstrap", headers)
        #expect(replay.status == 401 && replay.headers["x-switchboard-server-sig"] == nil)

        let events = try rig.client(), upgradeHeaders = bridge.upgradeHeaders("/api/v1/events", webSocketKey: Client.webSocketKey)
        let upgrade = try await events.upgrade(upgradeHeaders)
        #expect(upgrade.status == 101 && upgrade.headers["sec-websocket-accept"] == DirectWebSocket.accept(key: Client.webSocketKey))
        #expect(DirectHMAC.verifyServer(upgrade.headers["x-switchboard-server-sig"] ?? "", key: bridge.key, nonce: Client.webSocketKey, status: 101, environmentId: environment))
        guard case .text(let ack) = try await events.event() else { Issue.record("no hello_ack"); return }
        #expect(try JSONDecoder().decode(DirectEventsMessage.self, from: Data(ack.utf8)) == DirectEventsMessage(type: "hello_ack", environmentId: environment))
        #expect(rig.server.onlineBridges == [bridge.id])
        #expect(try await rig.client().upgrade(upgradeHeaders).status == 401, "replayed upgrade")
        #expect(try await rig.client().upgrade(bridge.upgradeHeaders("/api/v1/events", webSocketKey: Client.webSocketKey), key: "AAAAAAAAAAAAAAAAAAAAAA==").status == 401, "signature of another key")
        try await rig.auth.revokeBridge(bridge.id)
        #expect(try await events.event() == .close(4001))
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func browserEventsNeedTheOriginToken() async throws {
        let rig = try await rig(hello: .milliseconds(300)), web = try await rig.pairedWeb(), other = try await rig.pairedWeb()
        #expect(try await rig.client().upgrade([Self.browserOrigin]).status == 401)
        #expect(try await rig.client().upgrade([web.cookie, ("Origin", "https://studio.test.ts.net")]).status == 401, "another port of this host")
        #expect(try await rig.client().upgrade([web.cookie]).status == 401)
        let silent = try rig.client()
        #expect(try await silent.upgrade([web.cookie, Self.browserOrigin]).status == 101)
        try rig.server.broadcast(["type": "early"])
        #expect(try await silent.event() == .close(4001), "nothing arrives before hello")
        for payload in [try JSONEncoder().encode(DirectEventsHello(originToken: other.originToken)), Data("{}".utf8)] {
            let client = try rig.client()
            _ = try await client.upgrade([web.cookie, Self.browserOrigin])
            client.sendFrame(.text, payload)
            #expect(try await client.event() == .close(4001))
        }
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func revocationAndShutdownCloseLiveSockets() async throws {
        let rig = try await rig(), web = try await rig.pairedWeb(), other = try await rig.pairedWeb()
        func connect(_ session: (id: UUID, cookie: (String, String), origin: (String, String), originToken: String)) async throws -> Client {
            let client = try rig.client()
            #expect(try await client.upgrade([session.cookie, Self.browserOrigin]).status == 101)
            try client.hello(session.originToken)
            guard case .text = try await client.event() else { Issue.record("no hello_ack"); return client }
            return client
        }
        let revoked = try await connect(web), large = try await connect(other), kept = try await connect(other)
        #expect(try await rig.client().request("DELETE", "/api/v1/sessions/\(web.id)", [other.cookie, other.origin]).status == 204)
        #expect(try await revoked.event() == .close(4001))
        large.sendFrame(.binary, Data(count: 256 * 1024 + 1))
        #expect(try await large.event() == .close(1009))
        try rig.server.broadcast(["type": "news"])
        #expect(try await kept.event() == .text(#"{"type":"news"}"#))
        kept.sendFrame(.ping, Data([5]))
        #expect(try await kept.event() == .pong)
        rig.lifecycle.shutdown()
        #expect(try await kept.event() == .close(1012))
        await #expect(throws: (any Error).self) { try await rig.server.start() }

        let second = try await self.rig(), session = try await second.pairedWeb(), last = try second.client()
        _ = try await last.upgrade([session.cookie, Self.browserOrigin])
        try last.hello(session.originToken)
        _ = try await last.event()
        await second.server.stop()
        #expect(try await last.event() == .close(1001))
    }

    // MARK: content

    private actor FakeBackend: DirectRemoteBackend {
        let device = UUID().uuidString.lowercased(), project = UUID().uuidString
        let original: URL?
        private(set) var stored: [RemoteCommand] = []
        private(set) var events: [String] = []
        init(original: URL? = nil) { self.original = original }

        func snapshot() -> DirectRemoteEnvelope? {
            DirectRemoteEnvelope(device: RemoteDevice(id: device, owner: "o", snapshot: RemoteSnapshot(projects: [], chats: [])), sshHost: "studio", sshUser: "me",
                                 sshHostPublicKey: nil, projects: [project: DirectProjectMeta(projectRoot: "/p")], chats: ["c": DirectChatMeta(cwd: "/p/w")])
        }
        func changes(since: Int64) -> DirectSnapshotDelta? {
            var history = DirectSnapshotHistory(start: 4)
            _ = history.record(RemoteSnapshot(projects: [], chats: []))
            return history.delta(since: since, device: device, owner: "o")
        }
        func commands() -> [RemoteCommand] { stored.reversed() }
        func command(_ id: String) -> RemoteCommand? { stored.first { $0.id == id } }
        func submit(_ command: RemoteCommand) -> DirectCommandReceipt {
            guard (try? command.validate()) != nil else { return .invalid }
            guard !stored.contains(where: { $0.id == command.id }) else { return .duplicate }
            stored.append(command)
            return .accepted(command)
        }
        func messages(chat: String) -> [RemoteWebMessage]? {
            guard chat == "web:a/b" else { return nil }
            return (1...3).map { number in
                var message = RemoteWebMessage(id: "m\(number)", seq: number, role: "user", fullText: "text")
                message.updated = "2026-12-30T10:00:0\(number).000Z"
                return message
            }
        }
        func activity() -> [String: String] { ["c": "2026-12-30T10:00:00Z"] }
        func original(chat: String, image: String) -> URL? { chat == "web:a/b" && image == "x.png" ? original : nil }
        func connected(_ peer: DirectEventsPeer) { events.append("connected") }
        func disconnected(_ peer: DirectEventsPeer) { events.append("disconnected") }
        func receive(_ packet: DirectEventsPacket, from peer: DirectEventsPeer) { events.append(packet.type + ":" + (packet.payload["kind"] ?? "")); last = peer }
        private(set) var last: DirectEventsPeer?
    }

    @Test(.tags(.critical)) func contentNeedsBothSecrets() async throws {
        let rig = try await rig(), web = try await rig.pairedWeb(), client = try rig.client(), id = UUID().uuidString
        await rig.server.setBackend(FakeBackend())
        let endpoints = [("GET", "/api/v1/snapshot"), ("GET", "/api/v1/changes?since=1"), ("GET", "/api/v1/commands"), ("GET", "/api/v1/commands/\(id)"),
                         ("POST", "/api/v1/commands"), ("GET", "/api/v1/chats/activity"), ("GET", "/api/v1/chats/web%3Aa%2Fb/messages"),
                         ("POST", "/api/v1/attachments/\(id)/chunks/0"), ("POST", "/api/v1/attachments/\(id)/commit"), ("GET", "/api/v1/attachments/\(id)/token")]
        for (method, path) in endpoints {
            for headers in [[], [web.cookie], [web.origin]] {
                #expect(try await client.request(method, path, headers).status == 401, "\(method) \(path)")
            }
        }
        #expect(try await client.request("GET", "/api/v1/attachments-signed?id=\(id)", [web.cookie, web.origin]).status == 401)
        #expect(try await client.request("GET", "/api/v1/unknown", [web.cookie, web.origin]).status == 404)
        await rig.server.setBackend(nil)
        #expect(try await client.request("GET", "/api/v1/snapshot", [web.cookie, web.origin]).status == 503)
        await rig.server.stop()
    }

    @Test func contentRoutesAnswerLikeTheCloud() async throws {
        let rig = try await rig(), web = try await rig.pairedWeb(), client = try rig.client(), backend = FakeBackend()
        await rig.server.setBackend(backend)
        let auth = [web.cookie, web.origin]
        func get(_ path: String) async throws -> Client.Response { try await client.request("GET", "/api/v1/" + path, auth) }
        let envelope = try await get("snapshot").decoded(DirectRemoteEnvelope.self)
        #expect(envelope.chats["c"]?.cwd == "/p/w" && envelope.projects.values.first?.projectRoot == "/p" && envelope.sshHost == "studio")
        #expect(try await get("changes?since=4").decoded(RemoteSnapshotDelta.self).device.revision == 5)
        #expect(try await String(decoding: get("changes?since=5").body, as: UTF8.self) == "null")
        #expect(try await get("changes?since=x").status == 400)
        #expect(try await get("chats/activity").decoded([String: String].self) == ["c": "2026-12-30T10:00:00Z"])

        let command = RemoteCommand(owner: "o", device: backend.device, project: backend.project, chat: "c", kind: "send", text: "Привет"), body = try JSONEncoder().encode(command)
        #expect(try await get("commands/\(command.id)").status == 404)
        #expect(try await client.request("POST", "/api/v1/commands", auth, body: body).status == 201)
        #expect(try await client.request("POST", "/api/v1/commands", auth, body: body).status == 409)
        #expect(try await client.request("POST", "/api/v1/commands", auth, body: Data("{}".utf8)).status == 400)
        #expect(try await get("commands/\(command.id)").decoded(RemoteCommand.self).text == "Привет")
        #expect(try await get("commands").decoded([RemoteCommand].self).map(\.id) == [command.id])
        #expect(try await client.request("DELETE", "/api/v1/commands", auth).status == 405)

        let chat = "chats/web%3Aa%2Fb/messages"
        func ids(_ query: String) async throws -> [String] { try await get(chat + query).decoded([RemoteWebMessage].self).map(\.id) }
        #expect(try await ids("") == ["m1", "m2", "m3"])
        #expect(try await ids("?since=2026-12-30T10:00:02Z") == ["m2", "m3"])
        #expect(try await ids("?ids=m1,m3") == ["m1", "m3"])
        #expect(try await get(chat + "?mode=index").decoded([DirectMessageStub].self).last == DirectMessageStub(id: "m3", updated: "2026-12-30T10:00:03.000Z"))
        #expect(try await get(chat + "?mode=probe").decoded(DirectMessagesProbe.self) == DirectMessagesProbe(count: 3, maxUpdated: "2026-12-30T10:00:03.000Z"))
        #expect(try await get(chat + "?since=yesterday").status == 400)
        #expect(try await get("chats/other/messages").status == 404)
        await rig.server.stop()
    }

    @Test func snapshotRevisionsNameTheChangedChats() {
        func chat(_ id: String, _ title: String) -> RemoteChat { RemoteChat(id: id, project: "p", title: title, running: false, messages: [], approvals: [], turn: nil) }
        var history = DirectSnapshotHistory(start: 10)
        #expect(history.delta(since: 0, device: "d", owner: "o") == nil)
        let snapshots = [[chat("a", "1"), chat("b", "1")], [chat("a", "1"), chat("b", "1")], [chat("b", "2"), chat("a", "1")]]
        let changed = snapshots.map { history.record(RemoteSnapshot(projects: [], chats: $0)) }
        #expect(changed == [true, false, true])
        let delta = history.delta(since: 11, device: "d", owner: "o")
        #expect(delta?.chats.map(\.id) == ["b"] && delta?.order == ["b", "a"] && delta?.device.revision == 12)
        #expect(delta?.device.snapshot.chats.isEmpty == true)
        #expect(history.delta(since: 3, device: "d", owner: "o")?.chats.count == 2, "A client of an earlier run gets every chat")
        #expect(history.delta(since: 12, device: "d", owner: "o") == nil)
    }

    @Test(.tags(.critical)) func uploadsAreCheckedAndServedByShortLinks() async throws {
        let folder = try temporaryFolder(), clock = Clock()
        defer { try? FileManager.default.removeItem(at: folder) }
        let auth = DirectRemoteAuth(storage: Vault().storage), uploads = DirectAttachmentsHandler(root: folder.appendingPathComponent("uploads"), now: { clock.now })
        let server = DirectRemoteServer(auth: auth, webDist: DirectWebDist(root: folder), attachments: uploads, lifecycle: DirectRemoteLifecycle())
        let port = try await server.start(), client = try Client(port)
        await server.setPublicOrigin(Self.origin)
        let picture = folder.appendingPathComponent("x.png")
        try Data("original".utf8).write(to: picture)
        await server.setBackend(FakeBackend(original: picture))
        let web = try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: "Safari")
        let headers = [("Cookie", "sb_direct_session=\(web.sessionToken)"), (DirectRemoteProtocol.originTokenHeader, web.originToken)]
        let id = UUID(), base = "/api/v1/attachments/\(id.uuidString)"
        func post(_ path: String, _ body: Data) async throws -> Int { try await client.request("POST", base + path, headers, body: body).status }

        let size = RemoteAttachmentManifest.chunkSize, content = Data(repeating: 7, count: size) + Data("tail".utf8)
        func commit(_ name: String? = nil, hash: String? = nil, count: Int? = nil) throws -> Data {
            try JSONEncoder().encode(DirectAttachmentCommit(filename: name, mediaType: RemoteAttachmentManifest.anyFileType, byteCount: count ?? content.count, sha256: hash ?? DirectHMAC.sha256Hex(content)))
        }
        #expect(try await post("/commit", commit("a.bin")) == 400, "no chunks")
        #expect(try await post("/chunks/name", Data("отчёт.bin".utf8)) == 204)
        #expect(try await post("/chunks/0", Data("wrong".utf8)) == 204)
        #expect(try await post("/chunks/0", content.prefix(size)) == 204, "The same index replaces its bytes")
        #expect(try await post("/commit", commit()) == 400, "The last chunk is missing")
        #expect(try await post("/chunks/1", content.suffix(4)) == 204)
        for index in ["-1", "32", "01", "x", "..%2Fx"] { #expect(try await post("/chunks/" + index, Data([1])) == 400, "\(index)") }
        #expect(try await post("/commit", commit(hash: String(repeating: "0", count: 64))) == 400)
        #expect(try await post("/commit", commit("../escape")) == 400)
        await #expect(throws: RemoteFailure.self) { try await uploads.deliver(id, to: folder) }
        #expect(try await post("/commit", commit()) == 200)
        #expect(try await post("/commit", commit()) == 200, "A repeated commit is the same upload")
        #expect(try await post("/commit", commit("other.bin")) == 409)
        #expect(try await uploads.deliver(id, to: folder).sha256 == DirectHMAC.sha256Hex(content))
        #expect(try Data(contentsOf: folder.appendingPathComponent(id.uuidString.lowercased() + "/отчёт.bin")) == content)

        func link(_ path: String) async throws -> String { try await client.request("GET", path, headers).decoded(DirectAttachmentToken.self).url }
        let url = try await link(base + "/token"), part = try await client.request("GET", url, [("Range", "bytes=\(size)-")])
        #expect(part.status == 206 && part.body == Data("tail".utf8) && part.headers["x-content-type-options"] == "nosniff")
        #expect(part.headers["content-security-policy"] == "default-src 'none'" && part.headers["content-disposition"] == "attachment")
        #expect(try await client.request("GET", url).body == content)
        let original = try await link("/api/v1/attachments/x.png/token?chat=web%3Aa%2Fb"), image = try await client.request("GET", original)
        #expect(image.headers["content-type"] == "image/png" && image.body == Data("original".utf8))
        #expect(try await link("/api/v1/attachments/any/token?chat=web%3Aa%2Fb&image=x.png").contains("id=x%2Epng"))
        #expect(try await client.request("GET", "/api/v1/attachments/x.png/token?chat=other", headers).status == 404)
        #expect(try await client.request("GET", original.replacingOccurrences(of: "id=x", with: "id=y")).status == 401)
        clock.advance(61)
        #expect(try await client.request("GET", url).status == 401, "expired")
        let last = try await link(base + "/token")
        _ = try await auth.revokeSession(web.sessionId)
        #expect(try await client.request("GET", last).status == 401, "The session ended")
        await server.stop()
    }

    @Test(.tags(.critical)) func packetsReachTheBackendAndOnlyTheirTab() async throws {
        let rig = try await rig(), web = try await rig.pairedWeb(), backend = FakeBackend(), first = try rig.client(), second = try rig.client()
        await rig.server.setBackend(backend)
        for client in [first, second] {
            _ = try await client.upgrade([web.cookie, Self.browserOrigin])
            try client.hello(web.originToken)
            guard case .text = try await client.event() else { Issue.record("no hello_ack"); return }
        }
        for (type, kind) in [("live", "watch"), ("changed", "x"), ("voice", "start")] {
            first.sendFrame(.text, try JSONEncoder().encode(DirectEventsPacket(type: type, payload: ["kind": kind])))
        }
        #expect(await eventually { await backend.events == ["connected", "connected", "live:watch", "voice:start"] })
        let peer = try #require(await backend.last)
        #expect(peer.session == web.id)
        rig.server.send(DirectEventsPacket(type: "live", payload: ["a": "1"]), to: [peer.connection])
        rig.server.send(DirectEventsPacket(type: "changed", payload: ["b": "2"]), to: nil)
        #expect(try await first.event() == .text(#"{"payload":{"a":"1"},"type":"live"}"#))
        for client in [first, second] { #expect(try await client.event() == .text(#"{"payload":{"b":"2"},"type":"changed"}"#)) }
        first.connection.cancel()
        #expect(await eventually { await backend.events.last == "disconnected" })
        await rig.server.stop()
    }

    @Test func badRequestsGetAnAnswerAndAClosedConnection() async throws {
        let rig = try await rig()
        for (text, status) in [("GET / HTTP/1.1\r\nHost: h\r\nX: " + String(repeating: "a", count: 17_000), 431),
                               ("POST /api/v1/pair HTTP/1.1\r\nHost: h\r\nContent-Length: 2097153\r\n\r\n", 413),
                               ("POST / HTTP/1.1\r\nHost: h\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n", 400)] {
            let client = try rig.client()
            client.send(Data(text.utf8))
            let response = try await client.response()
            #expect(response.status == status && response.headers["connection"] == "close")
        }
        let client = try rig.client()
        let environment = try await client.request("GET", DirectRemoteServer.environmentPath, host: "anything")
        let expected = try await rig.auth.environmentId()
        #expect(try environment.decoded(DirectRemoteEnvironmentInfo.self).environmentId == expected)
        #expect(try await client.request("GET", "/api/v1/unknown").status == 404)
        #expect(try await client.request("GET", "/api/v1/pair").status == 405)
        await rig.server.stop()
    }

    @Test func onlySilentConnectionsTimeOut() async throws {
        let rig = try await rig(idle: .milliseconds(600)), web = try await rig.pairedWeb(), silent = try rig.client(), live = try rig.client()
        _ = try await live.upgrade([web.cookie, Self.browserOrigin])
        try live.hello(web.originToken)
        _ = try await live.event()
        silent.send(Data("GET / HTTP/1.1\r\n".utf8))
        // A browser answers the server's pings by itself; this client answers in its place.
        for _ in 0..<10 {
            live.sendFrame(.pong, Data())
            try await Task.sleep(for: .milliseconds(100))
        }
        live.sendFrame(.ping, Data())
        #expect(try await live.event() == .pong)
        #expect(try await silent.event() == nil)
        await rig.server.stop()
    }

    // MARK: web app

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("direct-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    @Test func webDistIsServedFromItsFolderOnly() async throws {
        let base = try temporaryFolder(), web = base.appendingPathComponent("WebDist")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: web.appendingPathComponent("assets"), withIntermediateDirectories: true)
        try Data("<!doctype html><html><head lang=\"en\"><script>1</script></head></html>".utf8).write(to: web.appendingPathComponent("index.html"))
        try Data("0123456789".utf8).write(to: web.appendingPathComponent("assets/app-1.js"))
        try JSONEncoder().encode(DirectWebBuildInfo(commit: "c", protocolVersion: 1, webSourceHash: "hash")).write(to: web.appendingPathComponent("web-build-info.json"))
        try Data("secret".utf8).write(to: base.appendingPathComponent("secret.js"))
        for name in ["link.js", "assets/link.js"] {
            try FileManager.default.createSymbolicLink(at: web.appendingPathComponent(name), withDestinationURL: base.appendingPathComponent("secret.js"))
        }
        try FileManager.default.createSymbolicLink(at: web.appendingPathComponent("up"), withDestinationURL: base)

        let rig = try await rig(webDist: web), client = try rig.client(), environment = try await rig.auth.environmentId()
        for path in ["/", "/index.html?x=1"] {
            let index = try await client.request("GET", path)
            #expect(index.status == 200 && index.headers["cache-control"] == "no-store")
            #expect(String(decoding: index.body, as: UTF8.self).contains("<head lang=\"en\"><meta name=\"switchboard-direct\" content=\"\(environment)\"><script>"))
        }
        let asset = try await client.request("GET", "/assets/app-1.js")
        #expect(asset.status == 200 && asset.body.count == 10 && asset.headers["cache-control"] == "public, max-age=31536000, immutable")
        #expect(asset.headers["content-type"] == "text/javascript; charset=utf-8")
        let part = try await client.request("GET", "/assets/app-1.js", [("Range", "bytes=-3")])
        #expect(part.status == 206 && part.body == Data("789".utf8) && part.headers["content-range"] == "bytes 7-9/10")
        #expect(try await client.request("GET", "/assets/app-1.js", [("Range", "bytes=10-")]).status == 416)
        let head = try await client.request("HEAD", "/assets/app-1.js")
        #expect(head.body.isEmpty && head.headers["content-length"] == "10")
        for path in ["/link.js", "/assets/link.js", "/up/secret.js", "/../secret.js", "/%2e%2e/secret.js", "/assets/..%2f..%2fsecret.js", "//index.html", "/assets", "/missing.js", "/%00"] {
            #expect(try await client.request("GET", path).status == 404, "\(path)")
        }
        #expect(DirectWebDist(root: web).status() == .ok)
        #expect(DirectWebDist(root: web, expectedSourceHash: "hash").status() == .ok)
        #expect(DirectWebDist(root: web, expectedSourceHash: "newer").status() == .stale)
        #expect(DirectWebDist(root: web.appendingPathComponent("up")).status() == .missing)
        await rig.server.stop()
    }

    @Test func aMissingWebAppShowsAStatusPageInBothLanguages() async throws {
        let rig = try await rig(), client = try rig.client(), page = try await client.request("GET", "/"), html = String(decoding: page.body, as: UTF8.self)
        let environment = try await rig.auth.environmentId()
        #expect(page.status == 503 && page.headers["cache-control"] == "no-store")
        #expect(html.contains("<meta name=\"switchboard-direct\" content=\"\(environment)\">"))
        #expect(html.contains("lang=\"ru\"") && html.contains("Веб-приложение не собрано") && html.contains("The web app is not built"))
        #expect(DirectWebDist(root: URL(fileURLWithPath: "/nonexistent")).status() == .missing)
        await rig.server.stop()
    }

    // MARK: admin socket

    @Test(.tags(.critical)) func theAdminSocketMintsCodes() async throws {
        // A socket path holds 103 bytes; the temporary folder of a sandboxed run is longer.
        let folder = URL(fileURLWithPath: "/tmp/sb-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent(DirectRemoteProtocol.adminSocketName)
        let auth = DirectRemoteAuth(storage: Vault().storage), log = Log()
        let server = DirectAdminSocketServer(url: url) { log.entries.isEmpty ? await auth.mintPairingCode().code : nil }
        try server.start()
        var info = stat()
        #expect(lstat(url.path, &info) == 0 && info.st_mode & 0o777 == 0o600 && info.st_mode & S_IFMT == S_IFSOCK)
        @Sendable func ask(_ line: String) async throws -> DirectAdminResponse {
            let connection = NWConnection(to: .unix(path: url.path), using: .tcp)
            defer { connection.cancel() }
            connection.start(queue: .global())
            connection.send(content: Data(line.utf8), completion: .idempotent)
            let data: Data? = await withCheckedContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in continuation.resume(returning: data) }
            }
            return try JSONDecoder().decode(DirectAdminResponse.self, from: try #require(data))
        }
        let code = try #require(try await ask("{\"action\":\"mint_pair_code\"}\n").pairCode)
        _ = try await auth.pairWeb(code: code, deviceName: "x")
        #expect(try await ask("{\"action\":\"erase\"}\n") == DirectAdminResponse(error: "unknown_action"))
        #expect(try await ask("hi\n") == DirectAdminResponse(error: "invalid_request"))
        log.add("off")
        #expect(try await ask("{\"action\":\"mint_pair_code\"}\n") == DirectAdminResponse(error: "disabled"))
        server.stop()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        try Data("keep".utf8).write(to: url)
        #expect(throws: POSIXError.self) { try server.start() }
        #expect(try Data(contentsOf: url) == Data("keep".utf8))
    }

    // MARK: Tailscale

    private static let mapping = #"{"TCP":{"443":{"HTTPS":true}},"Web":{"studio.test.ts.net:443":{"Handlers":{"/":{"Proxy":"http://127.0.0.1:3000"}}}}}"#

    @Test func serveStatusReadsSavedAndForegroundMappings() throws {
        let empty = try #require(TailscaleServeStatus(output: "{}\n"))
        #expect(empty.targets.isEmpty && empty.funnelPorts.isEmpty)
        let saved = try #require(TailscaleServeStatus(output: "Warning: x\n" + Self.mapping))
        #expect(saved.targets == [443: ["http://127.0.0.1:3000"]])
        let foreground = try #require(TailscaleServeStatus(output: #"{"Foreground":{"id1":\#(Self.mapping),"id2":{"TCP":{"22":{"TCPForward":"h:22"}},"AllowFunnel":{"studio.test.ts.net:8443":true,"studio.test.ts.net:8444":false}}}}"#))
        #expect(foreground.targets == [443: ["http://127.0.0.1:3000"], 22: ["h:22"]])
        #expect(foreground.funnelPorts == [8443])
        #expect(TailscaleServeStatus(output: "not json") == nil)
        let status = try #require(TailscaleStatus(output: #"{"BackendState":"Running","Self":{"DNSName":"Studio.test.ts.net."},"CertDomains":null}"#))
        #expect(status.dnsName == "studio.test.ts.net" && status.certDomains.isEmpty)
    }

    private final class FakeServe: TailscaleServeProcess, @unchecked Sendable {
        let supervisorPID: Int32 = 0
        let output: String
        let log: Log
        init(output: String, log: Log) { self.output = output; self.log = log }
        func servePID() async -> Int32? { nil }
        func stop() { log.add("stop") }
        func waitUntilExit(timeout: Duration) async -> Bool { true }
    }
    private final class ExitBox: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable () -> Void)?
        func set(_ value: @escaping @Sendable () -> Void) { lock.withLock { handler = value } }
        func fire() { lock.withLock { handler }?() }
    }

    /// Offline: the log holds each serve command and stop.
    private func manager(serve: @escaping @Sendable () -> String = { "{}" }, certificates: String = #"["studio.test.ts.net"]"#, backend: String = "Running",
                         answer: String? = "env", output: String = "", cli: String? = "/cli", ownsPort: Bool = true, log: Log, exit: ExitBox = ExitBox(),
                         lifecycle: DirectRemoteLifecycle = DirectRemoteLifecycle(), pidFile: URL) -> TailscaleServeManager {
        TailscaleServeManager(environment: .init(
            cliPath: { cli },
            run: { _, arguments in
                arguments.first == "status" ? (0, #"{"BackendState":"\#(backend)","Self":{"DNSName":"studio.test.ts.net."},"CertDomains":\#(certificates)}"#) : (0, serve())
            },
            spawnServe: { command, onExit in log.add(command.dropFirst().joined(separator: " ")); exit.set(onExit); return FakeServe(output: output, log: log) },
            fetchEnvironmentID: { url, timeout in
                #expect(url.path == "/.well-known/switchboard/environment" && timeout == 10)
                guard let answer else { throw URLError(.timedOut) }
                return answer
            },
            ownsPort: { _ in ownsPort },
            sleep: { delay in if delay >= .seconds(1) { try await Task.sleep(for: .seconds(3600)) } }
        ), pidFile: pidFile, lifecycle: lifecycle)
    }

    @Test(.tags(.critical)) func serveStartsOnlyOnAFreePrivatePort() async throws {
        let folder = try temporaryFolder(), log = Log(), funnel = #"{"Foreground":{"a":{"AllowFunnel":{"studio.test.ts.net:443":true}}}}"#
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("pid.json")
        #expect(await manager(serve: { Self.mapping }, log: log, pidFile: file).start(backendPort: 5, environmentId: "env") == .conflict(port: 443, alternatives: [8443, 8444]))
        let busy = #"{"TCP":{"8443":{"HTTPS":true}},"Foreground":{"a":\#(Self.mapping)}}"#
        #expect(await manager(serve: { busy }, log: log, pidFile: file).start(backendPort: 5, environmentId: "env") == .conflict(port: 443, alternatives: [8444]))
        #expect(await manager(serve: { funnel }, log: log, pidFile: file).start(backendPort: 5, environmentId: "env") == .funnelBlocked(port: 443))
        #expect(await manager(serve: { "?" }, log: log, pidFile: file).start(backendPort: 5, environmentId: "env") == .unavailable(.notRunning, activationURL: nil))
        #expect(await manager(backend: "NeedsLogin", log: log, pidFile: file).start(backendPort: 5, environmentId: "env") == .unavailable(.notRunning, activationURL: nil))
        #expect(await manager(cli: nil, log: log, pidFile: file).start(backendPort: 5, environmentId: "env") == .unavailable(.cliMissing, activationURL: nil))
        #expect(await manager(ownsPort: false, log: log, pidFile: file).start(backendPort: 5, environmentId: "env") == .unavailable(.backendPortNotOwned, activationURL: nil))
        #expect(log.entries.isEmpty, "none of these may publish the port")
        guard case .degraded = await manager(answer: "another", log: log, pidFile: file).start(backendPort: 5, environmentId: "env") else { Issue.record("wrong id accepted"); return }

        let alternative = Log(), lifecycle = DirectRemoteLifecycle()
        let chosen = manager(serve: { Self.mapping }, log: alternative, lifecycle: lifecycle, pidFile: file)
        guard case .running(let endpoint) = await chosen.start(backendPort: 5, environmentId: "env", httpsPort: 8443) else { Issue.record("not running"); return }
        #expect(endpoint.origin == "https://studio.test.ts.net:8443" && endpoint.sshHost == "studio.test.ts.net")
        #expect(alternative.entries == ["serve --https=8443 http://127.0.0.1:5"])
        var info = stat()
        #expect(lstat(file.path, &info) == 0 && info.st_mode & 0o777 == 0o600)
        lifecycle.shutdown()
        #expect(alternative.entries.last == "stop")
    }

    @Test func missingCertificatesReportTheActivationPage() async throws {
        let folder = try temporaryFolder(), log = Log()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = manager(certificates: "null", output: "Serve is not enabled on your tailnet.\nTo enable, visit:\n\n\thttps://login.tailscale.com/f/serve?node=n1\n",
                              log: log, pidFile: folder.appendingPathComponent("pid.json"))
        #expect(await manager.start(backendPort: 5, environmentId: "env") == .unavailable(.httpsDisabled, activationURL: URL(string: "https://login.tailscale.com/f/serve?node=n1")))
        #expect(log.entries.last == "stop")
        await manager.stop()
        #expect(await manager.state == .stopped)
    }

    /// Waits for a state that arrives through the manager's own tasks.
    private func eventually(_ condition: @Sendable () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func aRunningServeIsRestartedAndStopsWhenFunnelAppears() async throws {
        let folder = try temporaryFolder(), log = Log(), funnel = Log(), exit = ExitBox()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manager = manager(serve: { funnel.entries.isEmpty ? "{}" : #"{"AllowFunnel":{"studio.test.ts.net:443":true}}"# }, log: log, exit: exit, pidFile: folder.appendingPathComponent("pid.json"))
        await manager.start(backendPort: 5, environmentId: "env")
        exit.fire()
        #expect(await eventually { log.entries.count { $0.hasPrefix("serve") } == 2 })
        #expect(await eventually { if case .running = await manager.state { true } else { false } })
        funnel.add("on")
        #expect(await eventually { await manager.recheck(); return await manager.state == .funnelBlocked(port: 443) })
        #expect(log.entries.last == "stop")
    }

    // MARK: processes

    private func isGone(_ pid: Int32) async -> Bool { await eventually { DirectProcessIdentity(pid: pid) == nil } }

    @Test(.tags(.critical)) func killingTheParentEndsTheServeProcess() async throws {
        let parentScript = """
        import subprocess, sys, time
        p = subprocess.Popen(sys.argv[1:], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
        print(p.pid, p.stdout.readline().split()[1], flush=True)
        time.sleep(60)
        """
        let supervisor = TailscaleServeSupervisor.invocation(["/bin/sleep", "60"]), parent = Process(), output = Pipe()
        parent.executableURL = URL(fileURLWithPath: fixturePython)
        parent.arguments = ["-B", "-c", parentScript, supervisor.executable] + supervisor.arguments
        parent.standardOutput = output
        try parent.run()
        defer { if parent.isRunning { kill(parent.processIdentifier, SIGKILL) } }
        let pids = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        try #require(pids.count == 2)
        #expect(pids.allSatisfy { DirectProcessIdentity(pid: $0) != nil })
        kill(parent.processIdentifier, SIGKILL)
        #expect(await isGone(pids[1]), "serve")
        #expect(await isGone(pids[0]), "supervisor")
    }

    @Test(.tags(.critical)) func aServeThatOutlivedItsSupervisorIsEndedAtTheNextStart() async throws {
        let folder = try temporaryFolder(), file = folder.appendingPathComponent(DirectServePIDFile.fileName)
        defer { try? FileManager.default.removeItem(at: folder) }
        let stopped = try TailscaleServeManager.Environment.live.spawnServe(["/bin/sleep", "60"], {})
        let stoppedPID = try #require(await stopped.servePID())
        stopped.stop()
        #expect(await stopped.waitUntilExit(timeout: .seconds(5)))
        #expect(await isGone(stoppedPID))

        let process = try TailscaleServeManager.Environment.live.spawnServe(["/bin/sleep", "60"], {})
        let pid = try #require(await process.servePID()), serve = try #require(DirectProcessIdentity(pid: pid))
        defer { kill(pid, SIGKILL) }
        kill(process.supervisorPID, SIGKILL)
        #expect(await process.waitUntilExit(timeout: .seconds(5)))
        // The same PID with another start time is a stranger's process.
        var stranger = serve
        stranger.startedAtMicroseconds -= 1
        try DirectServePIDFile(supervisor: nil, serve: stranger, httpsPort: 443).write(to: file)
        #expect(await !DirectServePIDFile.reconcile(at: file))
        #expect(serve.isRunning)
        try DirectServePIDFile(supervisor: nil, serve: serve, httpsPort: 443).write(to: file)
        #expect(await DirectServePIDFile.reconcile(at: file))
        #expect(!serve.isRunning && !FileManager.default.fileExists(atPath: file.path))
    }

    @Test func theSSHHostKeyLosesItsComment() throws {
        let folder = try temporaryFolder(), file = folder.appendingPathComponent("key.pub")
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5 root@studio\n".utf8).write(to: file)
        #expect(TailscaleServeManager.sshHostPublicKey(at: file.path) == "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5")
        try Data("ssh-rsa AAAA x".utf8).write(to: file)
        #expect(TailscaleServeManager.sshHostPublicKey(at: file.path) == nil)
        #expect(TailscaleServeManager.sshHostPublicKey(at: folder.path) == nil)
    }
}
