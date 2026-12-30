import AppCore
import BridgeCore
import DirectRemote
import Foundation
import SwitchboardShared
import Testing
import TestSupport

/// Real browsers and real bridges at one server.
@Suite struct BridgeRelayTests {
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { lock.withLock { stored } }
        func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    private struct Backend: DirectRemoteBackend {
        let root: String
        var ssh: DirectSSHTarget? = DirectSSHTarget(host: "studio.ts.net", user: "me", hostPublicKey: "ssh-ed25519 AAAA")
        func chatRoot(chat: String) -> String? { chat == "c" ? root : nil }
        func sshTarget() -> DirectSSHTarget? { ssh }

        func snapshot() -> DirectRemoteEnvelope? { nil }
        func changes(since: Int64) -> DirectSnapshotDelta? { nil }
        func commands() -> [RemoteCommand] { [] }
        func command(_ id: String) -> RemoteCommand? { nil }
        func submit(_ command: RemoteCommand) -> DirectCommandReceipt { .invalid }
        func messages(chat: String) -> [RemoteWebMessage]? { nil }
        func activity() -> [String: String] { [:] }
        func original(chat: String, image: String) -> URL? { nil }
        func connected(_ peer: DirectEventsPeer) {}
        func disconnected(_ peer: DirectEventsPeer) {}
        func receive(_ packet: DirectEventsPacket, from peer: DirectEventsPeer) {}
    }

    /// A paired browser with one open tab.
    private struct Browser {
        let id: UUID, port: UInt16, headers: [String: String]
        let packets = Box<[DirectEventsPacket]>([])

        func request(_ method: String, _ path: String, _ body: (any Encodable & Sendable)? = nil, headers: [String: String]? = nil) async throws -> (status: Int, body: Data, response: HTTPURLResponse) {
            var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)\(path)")))
            request.httpMethod = method
            request.httpShouldHandleCookies = false
            request.httpBody = try body.map { try DirectRemoteProtocol.encoder().encode($0) }
            for (name, value) in headers ?? self.headers { request.setValue(value, forHTTPHeaderField: name) }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            return (http.statusCode, data, http)
        }
        func link(_ bridge: UUID) async throws -> Int { try await request("POST", DirectRemoteProtocol.bridgeLinkPath, DirectBridgeLinkRequest(bridgeDeviceId: bridge)).status }
        /// The status of the bridge, or the HTTP status and the error code.
        func open(_ body: DirectBridgeOpenRequest) async throws -> String {
            let answer = try await request("POST", DirectRemoteProtocol.bridgeOpenPath, body), decoder = DirectRemoteProtocol.decoder()
            guard answer.status == 200 else { return "\(answer.status) \(try decoder.decode(DirectErrorResponse.self, from: answer.body).errorCode)" }
            return try decoder.decode(DirectBridgeOpenAck.self, from: answer.body).status.rawValue
        }
        func bootstrap() async throws -> DirectBootstrapResponse {
            try DirectRemoteProtocol.decoder().decode(DirectBootstrapResponse.self, from: try await request("GET", "/api/v1/bootstrap").body)
        }

        func connect(originToken: String) async throws {
            var request = URLRequest(url: try #require(URL(string: "ws://127.0.0.1:\(port)/api/v1/events")))
            request.httpShouldHandleCookies = false
            request.setValue(headers["Cookie"], forHTTPHeaderField: "Cookie")
            request.setValue("https://127.0.0.1:\(port)", forHTTPHeaderField: "Origin")
            let session = URLSession(configuration: .ephemeral), socket = session.webSocketTask(with: request)
            // The open socket keeps the session until the server closes it.
            session.finishTasksAndInvalidate()
            socket.resume()
            try await socket.send(.string(String(decoding: try JSONEncoder().encode(DirectEventsHello(originToken: originToken)), as: UTF8.self)))
            _ = try await socket.receive()
            Task { [packets] in
                while case .string(let text)? = try? await socket.receive() {
                    if let packet = try? JSONDecoder().decode(DirectEventsPacket.self, from: Data(text.utf8)) { packets.update { $0.append(packet) } }
                }
            }
        }
        var tunnels: [DirectBridgeTunnelsPayload] {
            packets.value.filter { $0.type == DirectEventsPacket.bridgeTunnels }.compactMap { packet in
                packet.payload["data"].flatMap { try? DirectRemoteProtocol.decoder().decode(DirectBridgeTunnelsPayload.self, from: Data($0.utf8)) }
            }
        }
    }

    private struct Bridge {
        let id: UUID, engine: BridgeTunnelEngine
        let commands = Box<[DirectBridgeOpenCommand]>([])
        /// Answers every request with this status; nil stays silent.
        let answer = Box<DirectBridgeOpenStatus?>(.opened)
    }

    private final class Rig: Sendable {
        let auth: DirectRemoteAuth, server: DirectRemoteServer, port: UInt16, folder: URL, root: URL

        init(ack: Duration = .seconds(10), archive: URL? = nil) async throws {
            let stored = Box<Data?>(nil)
            auth = DirectRemoteAuth(storage: RemoteSessionStorage(read: { _ in stored.value }, write: { data, _ in stored.update { $0 = data } }))
            var timing = DirectRemoteServer.Timing()
            timing.bridgeAck = ack
            server = DirectRemoteServer(auth: auth, webDist: DirectWebDist(root: URL(fileURLWithPath: "/nonexistent")), bridgeArchive: archive, timing: timing, lifecycle: DirectRemoteLifecycle())
            port = try await server.start()
            await server.setPublicOrigin("https://127.0.0.1:\(port)")
            // The server answers with real paths, and Foundation leaves `/private` out of them.
            let temporary = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
            defer { free(temporary) }
            folder = URL(fileURLWithPath: String(cString: temporary)).appending(path: "BridgeRelayTests-\(UUID().uuidString)")
            root = folder.appending(path: "work tree")
            try FileManager.default.createDirectory(at: root.appending(path: "src"), withIntermediateDirectories: true)
            await server.setBackend(Backend(root: root.path))
        }
        deinit { try? FileManager.default.removeItem(at: folder) }

        func browser(_ name: String) async throws -> Browser {
            let web = try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: name)
            let browser = Browser(id: web.sessionId, port: port, headers: ["Cookie": "sb_direct_session=\(web.sessionToken)", DirectRemoteProtocol.originTokenHeader: web.originToken,
                                                                          "Content-Type": "application/json"])
            try await browser.connect(originToken: web.originToken)
            return browser
        }
        func bridge(_ name: String, for browser: Browser? = nil) async throws -> Bridge {
            let pairing = Box<BridgePairing?>(nil)
            var configuration = BridgeTunnelEngine.Configuration(deviceName: name)
            configuration.transport = .loopback(port: port)
            configuration.ports.defaultsSuite = "BridgeRelayTests"
            let engine = BridgeTunnelEngine(configuration: configuration, store: BridgePairingStore(read: { pairing.value }, write: { new in pairing.update { $0 = new } }))
            let address = try #require(BridgeServerAddress("127.0.0.1:\(port)"))
            try await engine.pair(address: address, code: await auth.mintPairingCode(mintedBy: browser?.id).code)
            #expect(await BridgeRelayTests.eventually { await engine.status.state == .connected })
            let bridge = Bridge(id: try #require(pairing.value).bridgeId, engine: engine)
            Task { [commands = bridge.commands, answer = bridge.answer] in
                for await event in engine.events {
                    guard case .open(let command) = event else { continue }
                    commands.update { $0.append(command) }
                    if let status = answer.value { await engine.acknowledge(DirectBridgeOpenAck(requestId: command.requestId, status: status)) }
                }
            }
            return bridge
        }
        func finish(_ bridges: Bridge...) async {
            for bridge in bridges { await bridge.engine.stop() }
            await server.stop()
        }
    }
    private static func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 { if await condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return false
    }

    // MARK: linking

    @Test(.tags(.critical)) func onlyLinkedBrowsersReachABridge() async throws {
        let rig = try await Rig(), safari = try await rig.browser("Safari"), chrome = try await rig.browser("Chrome"), tablet = try await rig.browser("iPad")
        #expect(try await safari.bootstrap().bridgeState == .offline)
        let bridge = try await rig.bridge("MacBook", for: safari), other = try await rig.bridge("Other Mac")
        #expect(try await safari.bootstrap().bridgeState == .online)
        let seen = try await chrome.bootstrap()
        #expect(seen.bridgeState == .unlinked && seen.bridges == [DirectBridgeSummary(id: bridge.id, deviceName: "MacBook", isLinked: false),
                                                                  DirectBridgeSummary(id: other.id, deviceName: "Other Mac", isLinked: false)])
        #expect(await Self.eventually { safari.tunnels.last?.bridgeDeviceId == bridge.id })

        let preview = DirectBridgeOpenRequest(bridgeDeviceId: bridge.id, kind: .preview, port: 3000)
        #expect(try await chrome.open(preview) == "403 bridge_unlinked")
        #expect(try await chrome.link(bridge.id) == 200)
        #expect(try await chrome.open(preview) == "opened")
        #expect(try await safari.open(preview) == "opened")
        // A browser that comes later gets the ports at once.
        #expect(await Self.eventually { chrome.tunnels.last?.deviceName == "MacBook" })
        #expect(tablet.tunnels.isEmpty && !(safari.tunnels + chrome.tunnels).contains { $0.bridgeDeviceId == other.id })
        #expect(other.commands.value.isEmpty && bridge.commands.value.map(\.port) == [3000, 3000])
        #expect(try await chrome.link(UUID()) == 404)

        try await rig.auth.revokeSession(chrome.id)
        #expect(try await rig.auth.bridge(bridge.id)?.linkedWebSessionIds == [safari.id])
        #expect(try await chrome.link(bridge.id) == 401)
        await bridge.engine.stop()
        #expect(await Self.eventually { !rig.server.onlineBridges.contains(bridge.id) })
        #expect(try await safari.open(preview) == "409 bridge_offline")
        #expect(try await tablet.link(bridge.id) == 409)
        await rig.finish(other)
    }

    @Test(.tags(.critical)) func theRelayNeedsBothSecretsOfABrowser() async throws {
        let rig = try await Rig(), browser = try await rig.browser("Safari")
        for (method, path) in [("POST", DirectRemoteProtocol.bridgeLinkPath), ("POST", DirectRemoteProtocol.bridgeOpenPath), ("GET", DirectRemoteProtocol.bridgeDownloadPath)] {
            for name in ["Cookie", DirectRemoteProtocol.originTokenHeader] {
                #expect(try await browser.request(method, path, headers: browser.headers.filter { $0.key == name }).status == 401, "\(path) with \(name)")
            }
        }
        // Only a bridge learns where a terminal starts.
        #expect(try await browser.request("GET", DirectRemoteProtocol.bridgeTerminalTargetPath + "?chat=c").status == 401)
        #expect(try await browser.request("POST", DirectRemoteProtocol.bridgeOpenPath, ["kind": "shell"]).status == 400)
        await rig.finish()
    }

    // MARK: opening

    @Test(.tags(.critical)) func pathsStayInTheFolderOfTheChat() async throws {
        let rig = try await Rig(), browser = try await rig.browser("Safari"), bridge = try await rig.bridge("MacBook", for: browser)
        let files = FileManager.default, outside = rig.folder.appending(path: "work tree secret")
        try Data().write(to: rig.root.appending(path: "src/a b.ts"))
        try Data().write(to: outside)
        try files.createSymbolicLink(at: rig.root.appending(path: "escape"), withDestinationURL: rig.folder)
        try files.createSymbolicLink(at: rig.root.appending(path: "inside"), withDestinationURL: rig.root.appending(path: "src"))
        func editor(_ path: String?, chat: String = "c", line: Int? = nil) async throws -> String {
            try await browser.open(DirectBridgeOpenRequest(bridgeDeviceId: bridge.id, kind: .editor, chatId: chat, path: path, line: line, editor: .vscode))
        }
        for path in ["..", "../work tree secret", "src/../../work tree secret", outside.path, "/etc/hosts", "escape", "escape/work tree secret", "escape/missing", "/missing"] {
            #expect(try await editor(path) == "403 outside_root", "\(path)")
        }
        #expect(try await editor("missing.ts") == "404 not_found")
        #expect(try await editor("a\u{1}") == "400 bad_request")
        #expect(try await editor("src", line: 0) == "400 bad_request")
        #expect(try await editor("src", chat: "foreign") == "404 not_found")
        #expect(bridge.commands.value.isEmpty, "Nothing refused reaches the bridge")

        #expect(try await editor("inside/a b.ts") == "opened")
        #expect(try await editor(rig.root.path + "/src/a b.ts", line: 7) == "opened")
        #expect(try await editor("src", line: 7) == "opened")
        #expect(try await editor(nil) == "opened")
        let root = rig.root.path
        #expect(bridge.commands.value.map(\.path) == [root + "/src/a b.ts", root + "/src/a b.ts", root + "/src", root])
        #expect(bridge.commands.value.map(\.line) == [1, 7, nil, nil])
        await rig.finish(bridge)
    }

    @Test func requestsNeedTheFieldsOfTheirKind() async throws {
        let rig = try await Rig(), browser = try await rig.browser("Safari"), bridge = try await rig.bridge("MacBook", for: browser), id = bridge.id
        for body in [DirectBridgeOpenRequest(bridgeDeviceId: id, kind: .preview), .init(bridgeDeviceId: id, kind: .preview, port: 0),
                     .init(bridgeDeviceId: id, kind: .preview, port: 3000, path: "@evil.example"), .init(bridgeDeviceId: id, kind: .terminal),
                     .init(bridgeDeviceId: id, kind: .terminal, chatId: "c", path: "src"), .init(bridgeDeviceId: id, kind: .editor, chatId: "c"),
                     .init(bridgeDeviceId: id, kind: .terminal, chatId: "c", command: "ls\u{1B}[2J"), .init(bridgeDeviceId: id, kind: .terminal, chatId: "c", command: " \n"),
                     .init(bridgeDeviceId: id, kind: .terminal, chatId: "c", command: String(repeating: "a", count: 16 * 1024 + 1)),
                     .init(bridgeDeviceId: id, kind: .preview, port: 3000, command: "ls")] {
            #expect(try await browser.open(body) == "400 bad_request")
        }
        #expect(try await browser.open(DirectBridgeOpenRequest(bridgeDeviceId: id, kind: .preview, chatId: "foreign", port: 3000)) == "404 not_found")
        #expect(try await browser.open(DirectBridgeOpenRequest(bridgeDeviceId: id, kind: .preview, port: 3000, path: "/a?b")) == "opened")
        let terminal = DirectBridgeOpenRequest(bridgeDeviceId: id, kind: .terminal, chatId: "c")
        #expect(try await browser.open(terminal) == "opened")
        #expect(bridge.commands.value.map(\.path) == ["/a?b", rig.root.path] && bridge.commands.value.last?.ssh?.host == "studio.ts.net")
        #expect(try await browser.open(.init(bridgeDeviceId: id, kind: .terminal, chatId: "c", command: "cd a\n\tls")) == "opened")
        #expect(bridge.commands.value.map(\.command) == [nil, nil, "cd a\n\tls"])
        // The same place for a `switchboard://terminal` link.
        #expect(await bridge.engine.terminalTarget(chat: "c")?.cwd == rig.root.path)
        #expect(await bridge.engine.terminalTarget(chat: "foreign") == nil)

        await rig.server.setBackend(Backend(root: rig.root.path, ssh: nil))
        #expect(try await browser.open(terminal) == "503 ssh_unavailable")
        await rig.server.setBackend(nil)
        #expect(try await browser.open(terminal) == "503 unavailable")
        await rig.finish(bridge)
    }

    @Test(.tags(.critical)) func eachKindHasItsOwnRateLimit() async throws {
        let rig = try await Rig(), browser = try await rig.browser("Safari"), bridge = try await rig.bridge("MacBook", for: browser)
        let preview = DirectBridgeOpenRequest(bridgeDeviceId: bridge.id, kind: .preview, port: 3000)
        bridge.answer.update { $0 = .approvalRequired }
        for _ in 0..<5 { #expect(try await browser.open(preview) == "approval_required") }
        let refused = try await browser.request("POST", DirectRemoteProtocol.bridgeOpenPath, preview)
        #expect(refused.status == 429 && refused.response.value(forHTTPHeaderField: "Retry-After") == "10")
        #expect(try await browser.open(DirectBridgeOpenRequest(bridgeDeviceId: bridge.id, kind: .terminal, chatId: "c")) == "approval_required")
        #expect(bridge.commands.value.count == 6)
        await rig.finish(bridge)
    }

    @Test(.tags(.critical)) func aSilentOrForeignBridgeEndsInATimeout() async throws {
        #expect(DirectRemoteServer.Timing().bridgeAck == .seconds(3))
        let rig = try await Rig(ack: .seconds(1)), browser = try await rig.browser("Safari")
        let bridge = try await rig.bridge("MacBook", for: browser), other = try await rig.bridge("Other Mac")
        bridge.answer.update { $0 = nil }
        async let result = browser.open(DirectBridgeOpenRequest(bridgeDeviceId: bridge.id, kind: .preview, port: 3000))
        #expect(await Self.eventually { !bridge.commands.value.isEmpty })
        let request = try #require(bridge.commands.value.first).requestId
        await other.engine.acknowledge(DirectBridgeOpenAck(requestId: request, status: .opened))
        #expect(try await result == "timeout")
        // A late answer changes nothing.
        await bridge.engine.acknowledge(DirectBridgeOpenAck(requestId: request, status: .opened))
        #expect(try await browser.bootstrap().bridgeState == .online)
        await rig.finish(bridge, other)
    }

    // MARK: download

    @Test func theBridgeArchiveIsADownload() async throws {
        let archive = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".zip")
        defer { try? FileManager.default.removeItem(at: archive) }
        let rig = try await Rig(archive: archive), browser = try await rig.browser("Safari")
        #expect(try await browser.request("GET", DirectRemoteProtocol.bridgeDownloadPath).status == 404)
        try Data("PK".utf8).write(to: archive)
        let answer = try await browser.request("GET", DirectRemoteProtocol.bridgeDownloadPath)
        #expect(answer.status == 200 && answer.body == Data("PK".utf8))
        #expect(answer.response.value(forHTTPHeaderField: "Content-Type") == "application/zip")
        #expect(answer.response.value(forHTTPHeaderField: "Content-Disposition") == "attachment; filename=\"SwitchboardBridge.zip\"")
        await rig.finish()
    }
}
