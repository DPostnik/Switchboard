import AppCore
@testable import BridgeCore
import Darwin
import Foundation
import SwitchboardShared
import Testing
import TestSupport

@Suite struct BridgeCoreTests {
    /// A TCP socket of this test process.
    private final class Socket: Sendable {
        let descriptor: Int32
        let port: UInt16

        /// Listens on an address such as `0.0.0.0` or `::1`.
        init(listenOn host: String, port: UInt16 = 0) throws {
            (descriptor, self.port) = try Self.open(host, port) { descriptor, address, length in
                bind(descriptor, address, length) == 0 && listen(descriptor, 16) == 0
            }
        }
        init(connectTo host: String, port: UInt16) throws {
            (descriptor, self.port) = try Self.open(host, port) { connect($0, $1, $2) == 0 }
        }
        deinit { close(descriptor) }

        private static func open(_ host: String, _ port: UInt16, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool) throws -> (Int32, UInt16) {
            var hints = addrinfo(), list: UnsafeMutablePointer<addrinfo>?
            hints.ai_socktype = SOCK_STREAM
            hints.ai_flags = AI_NUMERICHOST
            try #require(getaddrinfo(host, String(port), &hints, &list) == 0)
            defer { freeaddrinfo(list) }
            let info = try #require(list?.pointee), descriptor = socket(info.ai_family, SOCK_STREAM, 0)
            guard use(descriptor, info.ai_addr, info.ai_addrlen) else { close(descriptor); throw POSIXError(.EADDRINUSE) }
            var address = sockaddr_in6(), length = socklen_t(MemoryLayout<sockaddr_in6>.size)
            // The port is at the same place in both address types.
            _ = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) } }
            return (descriptor, UInt16(bigEndian: address.sin6_port))
        }
        func accepted() throws -> LocalSocketPair {
            let client = accept(descriptor, nil, nil)
            defer { close(client) }
            return try #require(LocalSocketPair(accepted: client))
        }
    }

    private static func canConnect(_ port: UInt16) -> Bool {
        ["127.0.0.1", "::1"].contains { (try? Socket(connectTo: $0, port: port)) != nil }
    }
    private static func freePort() throws -> UInt16 {
        let listener = try #require(LoopbackListener(port: 0))
        defer { listener.close() }
        return listener.port
    }
    private static func servers(_ ports: [UInt16], autoForward: Bool = true) -> [DirectDevServer] {
        [DirectDevServer(chatId: "c", pid: 1, name: "vite", ports: ports.map { DirectDevServerPort(port: $0, addressKind: .ipv4Loopback, autoForward: autoForward) }, confidence: .env)]
    }
    private static func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<300 { if await condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return false
    }

    /// Settings that keep nothing after the test and use random ports, because suites run at the same time.
    private struct Rig: ~Copyable {
        let suite = "BridgeCoreTests." + UUID().uuidString
        var settings = PortConflictResolver.Settings()
        init(grace: Duration = .seconds(6)) {
            settings.defaultsSuite = suite
            settings.fallbackBase = UInt16.random(in: 15_000..<30_000)
            settings.grace = grace
        }
        deinit { UserDefaults.standard.removePersistentDomain(forName: suite) }
        func resolver(environment: String = "e", owners: (@Sendable () -> [UInt16: pid_t])? = nil) -> PortConflictResolver {
            PortConflictResolver(environmentId: environment, settings: settings, owners: owners ?? { ProcessSockets.loopbackListeners() }, onConnection: { _, _, _ in })
        }
    }

    // MARK: conflicts

    @Test(.tags(.critical)) func aFreePortIsTakenOnBothAddresses() async throws {
        let rig = Rig(), resolver = rig.resolver(), port = try Self.freePort()
        await resolver.update(Self.servers([port]))
        #expect(await resolver.mappings == [DirectBridgePortMapping(remotePort: port, localPort: port, status: .exact)])
        for host in ["127.0.0.1", "::1"] { #expect(throws: Never.self) { try Socket(connectTo: host, port: port) } }
        await resolver.closeAll()
        #expect(!Self.canConnect(port))
    }

    @Test(.tags(.critical), arguments: ["127.0.0.1", "::1", "0.0.0.0", "::"])
    func anOccupiedPortGetsAReplacementAndKeepsItsOwner(_ host: String) async throws {
        let rig = Rig(), resolver = rig.resolver(), foreign = try Socket(listenOn: host)
        await resolver.update(Self.servers([foreign.port]))
        let mapping = try #require(await resolver.mappings.first)
        #expect(mapping.status == .fallback && mapping.localPort != foreign.port && mapping.localPort >= rig.settings.fallbackBase)
        #expect(mapping.conflictOwner == .sameUser && mapping.conflictPid == getpid() && mapping.conflictName?.isEmpty == false)
        #expect(Self.canConnect(mapping.localPort) && Self.canConnect(foreign.port))
        // Silent until the user opens it, and then once.
        #expect(await resolver.open(foreign.port).isNoticeDue)
        #expect(await !resolver.open(foreign.port).isNoticeDue)
        await resolver.closeAll()
    }

    /// Processes of other users are invisible to `libproc`; the connection probe still finds them.
    @Test(.tags(.critical), arguments: ["127.0.0.1", "::1", "0.0.0.0"])
    func anInvisibleOwnerIsAnotherUser(_ host: String) async throws {
        let rig = Rig(), resolver = rig.resolver(owners: { [:] }), foreign = try Socket(listenOn: host)
        await resolver.update(Self.servers([foreign.port]))
        let mapping = try #require(await resolver.mappings.first)
        #expect(mapping.status == .fallback && mapping.conflictOwner == .otherUser && mapping.conflictPid == nil && mapping.conflictName == nil)
        await resolver.closeAll()
    }

    @Test func theReplacementIsStable() async throws {
        let rig = Rig(), foreign = try Socket(listenOn: "127.0.0.1"), base = Int(rig.settings.fallbackBase)
        let expected = UInt16(base + Int(foreign.port) % (65_536 - base))
        // The first choice is taken too, so another one is found and remembered.
        let blocker = try? Socket(listenOn: "127.0.0.1", port: expected)
        var ports: [UInt16] = []
        for _ in 0..<2 {
            let resolver = rig.resolver()
            await resolver.update(Self.servers([foreign.port]))
            ports.append(try #require(await resolver.mappings.first).localPort)
            await resolver.closeAll()
        }
        #expect(ports[0] == ports[1] && ports[0] != expected && ports[0] != 0)
        withExtendedLifetime(blocker) {}
    }

    @Test(.tags(.critical)) func aReleasedPortStaysFreeAfterARestart() async throws {
        let rig = Rig(), port = try Self.freePort(), first = rig.resolver()
        await first.update(Self.servers([port]))
        await first.setReleased(port, true)
        let released = try #require(await first.mappings.first)
        #expect(released.status == .fallback && released.conflictOwner == nil)
        #expect(!Self.canConnect(port) && Self.canConnect(released.localPort))
        #expect(await !first.open(port).isNoticeDue, "The user's own choice is not a conflict")
        await first.closeAll()

        let second = rig.resolver(), other = rig.resolver(environment: "other")
        await second.update(Self.servers([port]))
        #expect(await second.mappings == [released])
        #expect(await !other.isReleased(port))
        await second.setReleased(port, false)
        #expect(await second.mappings.first?.status == .exact)
        #expect(!Self.canConnect(released.localPort))
        await second.closeAll()
    }

    // MARK: lifecycle

    @Test(.tags(.critical)) func portsAboveTheLimitWaitInOrder() async throws {
        let rig = Rig(), resolver = rig.resolver()
        // Held together, so they differ.
        let listeners = (0..<19).compactMap { _ in LoopbackListener(port: 0) }, ports = listeners.map(\.port)
        listeners.forEach { $0.close() }
        try #require(ports.count == 19)
        await resolver.update(Self.servers(ports))
        func queued() async -> Set<UInt16> { Set(await resolver.mappings.filter { $0.status == .capQueued }.map(\.remotePort)) }
        #expect(await queued() == Set(ports[16...]))
        #expect(await resolver.mappings.filter { $0.status == .capQueued }.allSatisfy { $0.localPort == 0 })
        await resolver.stop(ports[3])
        #expect(await queued() == Set(ports[17...]), "The first in the queue takes the place")
        await resolver.update(Self.servers(ports))
        #expect(await !resolver.isForwarding(ports[3]), "A closed port does not come back by itself")
        // A click is not held back.
        #expect(await resolver.open(ports[18]).mapping.localPort != 0)
        #expect(await queued() == [ports[17]])
        await resolver.closeAll()
    }

    @Test(.tags(.critical)) func aLostPortClosesAfterTheGraceTime() async throws {
        let rig = Rig(grace: .milliseconds(300)), resolver = rig.resolver(), port = try Self.freePort(), clicked = try Self.freePort()
        await resolver.update(Self.servers([port]))
        _ = await resolver.open(clicked)
        await resolver.update([])
        #expect(await resolver.isForwarding(port))
        // Not stable yet after a restart, but listed: it keeps its port.
        await resolver.update(Self.servers([port], autoForward: false))
        try await Task.sleep(for: .milliseconds(500))
        #expect(await resolver.isForwarding(port))
        await resolver.update([])
        #expect(await Self.eventually { await !resolver.isForwarding(port) })
        #expect(!Self.canConnect(port))
        #expect(await resolver.isForwarding(clicked), "The list never had this port, so it cannot lose it")
        await resolver.closeAll()
    }

    // MARK: socket owner

    @Test(.tags(.critical), arguments: ["127.0.0.1", "::1"])
    func onlySocketsOfTheUserMatch(_ host: String) throws {
        let verifier = LocalSocketOwnerVerifier(), listener = try Socket(listenOn: host)
        var client: Socket? = try Socket(connectTo: host, port: listener.port)
        let pair = try listener.accepted()
        #expect(verifier.match(pair) == .scanned)
        #expect(verifier.match(pair) == .cached)
        #expect(LocalSocketOwnerVerifier(uid: getuid() + 1).match(pair) == nil)
        #expect(LocalSocketOwnerVerifier(cacheLifetime: .zero).match(pair) == .scanned)
        withExtendedLifetime(client) {}
        client = nil
        #expect(verifier.match(pair) == nil, "A peer that left is refused, although its process is in the cache")
    }

    /// A browser opens many connections; the check must not be felt. The limits are far above the usual time, for a busy Mac.
    @Test func theOwnerCheckIsFast() throws {
        let verifier = LocalSocketOwnerVerifier(), listener = try Socket(listenOn: "127.0.0.1"), clock = ContinuousClock()
        var client: Socket? = try Socket(connectTo: "127.0.0.1", port: listener.port)
        let pair = try listener.accepted()
        func median(_ expected: LocalSocketOwnerVerifier.Match?) -> Duration {
            (0..<15).map { _ in clock.measure { #expect(verifier.match(pair) == expected) } }.sorted()[7]
        }
        #expect(verifier.match(pair) == .scanned)
        let cached = median(.cached)
        withExtendedLifetime(client) {}
        client = nil
        // A refusal has looked at every process, the longest a scan can take.
        let scan = median(nil)
        print("socket owner check: full scan \(scan), cached \(cached)")
        #expect(scan < .milliseconds(250) && cached < .milliseconds(25))
    }

    // MARK: client

    @Test func addressesAreHTTPSOnly() {
        for (text, origin) in [("Mac.tail.ts.net", "https://mac.tail.ts.net"), (" https://mac.ts.net:443/#/pair ", "https://mac.ts.net"), ("mac.ts.net:8443", "https://mac.ts.net:8443")] {
            #expect(BridgeServerAddress(text)?.origin == origin)
        }
        for text in ["", "http://mac.ts.net", "https://user@mac.ts.net", "mac.ts.net:0", "mac.ts.net:70000", "a|b", "mac ts"] {
            #expect(BridgeServerAddress(text) == nil, "\(text)")
        }
        #expect(BridgePairingStore.keychainService == AppIdentity.keychainBridgeService)
    }

    @Test(.tags(.critical)) func onlyProvenAnswersCount() throws {
        let key = Data(repeating: 7, count: 32), address = try #require(BridgeServerAddress("mac.ts.net"))
        let client = BridgeClient(pairing: BridgePairing(address: address, environmentId: "e", bridgeId: UUID(), bridgeAuthKey: key), transport: .tls, timing: BridgeTiming())
        func result(_ status: Int, signed signedStatus: Int? = nil, nonce: String = "n", environment: String = "e") -> BridgeFailure? {
            do {
                var response = try DirectHTTPResponse(status: status)
                if let signedStatus {
                    try response.headers.add(DirectRemoteProtocol.serverSignatureHeader,
                                             DirectHMAC.serverSignature(key: key, nonce: nonce, status: signedStatus, environmentId: environment))
                }
                _ = try client.verified(response, nonce: "n")
                return nil
            } catch { return error as? BridgeFailure }
        }
        #expect(result(200, signed: 200) == nil && result(404, signed: 404) == nil && result(101, signed: 101) == nil)
        #expect(result(200, signed: 404) == .challengeFailed && result(101, signed: 101, nonce: "old") == .challengeFailed)
        #expect(result(200, signed: 200, environment: "other") == .challengeFailed)
        #expect(result(200) == .challengeFailed && result(101) == .challengeFailed)
        #expect(result(401) == .revoked(isProven: false) && result(403) == .revoked(isProven: false))
        #expect(result(404) == .lost && result(429) == .lost && result(502) == .lost)
    }
}
