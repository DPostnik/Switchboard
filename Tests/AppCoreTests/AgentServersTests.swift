import Darwin
import Foundation
import Testing
import AppCore
import DirectRemote
import SwitchboardShared
import TestSupport

private func record(_ pid: Int32, parent: Int32 = 500, chat: String? = nil, instance: String? = "me",
                    command: String = "node server.js", path: String = "/usr/local/bin/node") -> ProcessRecord {
    ProcessRecord(pid: pid, parent: parent, started: Date(timeIntervalSince1970: Double(pid)), path: path, command: command,
                  chat: chat, instance: instance)
}

@Test func agentServersAreListeningProcessesOfThisInstanceButNotTheAgentCLI() {
    let servers = AgentServers.select([
        (record(10, chat: "s1"), [5173, 24678, 5173], "/p"),
        (record(11, chat: "s1"), [3000], "/p"),
        (record(12, chat: "s1"), [], "/p"),                               // not listening
        (record(13, chat: "s1", instance: "other"), [8080], "/p"),        // another Switchboard
        (record(14, parent: 99, chat: "s1"), [9000], "/p"),               // the CLI itself, a child of the app
        (record(15, chat: "s1", path: "/A/Google Chrome for Testing.app/Contents/MacOS/x"), [9222], "/p"),
    ], instance: "me", selfPID: 99)
    #expect(servers.map(\.record.pid) == [11, 10])
    #expect(servers[1].ports == [5173, 24678])
    #expect(servers[0].url.absoluteString == "http://localhost:3000")
}

@Test func chatServersMatchTheSessionLabelOrUnlabelledOnesInTheChatFolder() {
    let all = [AgentServer(record: record(1, chat: "s1"), ports: [3000], directory: "/elsewhere"),
               AgentServer(record: record(2, chat: "s2"), ports: [3001], directory: "/p"),
               AgentServer(record: record(3), ports: [3002], directory: "/p/web"),
               AgentServer(record: record(4), ports: [3003], directory: "/pp")]
    #expect(AgentServers.servers(all, chat: "s1", folder: "/p").map(\.port) == [3000, 3002])
    #expect(AgentServers.servers(all, chat: nil, folder: "/p").map(\.port) == [3002])
    #expect(AgentServers.servers(all, chat: "s3", folder: nil).isEmpty)
}

@Test func stoppingAServerTakesItsDescendants() {
    let table = [record(1, parent: 0), record(2, parent: 1), record(3, parent: 2), record(4, parent: 1), record(5, parent: 9)]
    #expect(Set(AgentServers.tree(of: table[1], in: table).map(\.pid)) == [2, 3])
    #expect(Set(AgentServers.tree(of: table[0], in: table).map(\.pid)) == [1, 2, 3, 4])
}

@Test func serverNamesShowTheScriptOfAnInterpreter() {
    #expect(AgentServers.name(command: "node /p/node_modules/.bin/next dev", path: "") == "next")
    #expect(AgentServers.name(command: "/opt/homebrew/bin/node --inspect /p/node_modules/vite/bin/vite.js", path: "") == "vite")
    #expect(AgentServers.name(command: "python3.12 -m http.server 8000", path: "") == "http.server")
    #expect(AgentServers.name(command: "/usr/local/bin/caddy run", path: "") == "caddy")
    #expect(AgentServers.name(command: "", path: "/usr/bin/ruby") == "ruby")
}

// MARK: endpoints

/// A listening socket of this process; port 0 takes a free one.
private func listen(_ family: Int32, _ address: String, port: UInt16 = 0) throws -> (fd: Int32, port: UInt16) {
    let fd = socket(family, SOCK_STREAM, 0)
    try #require(fd >= 0)
    var on: Int32 = 1, storage = sockaddr_storage(), length = socklen_t(0)
    setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &on, socklen_t(MemoryLayout<Int32>.size))
    let bound = withUnsafeMutablePointer(to: &storage) { pointer in
        if family == AF_INET {
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_family = sa_family_t(AF_INET); $0.pointee.sin_port = port.bigEndian; inet_pton(AF_INET, address, &$0.pointee.sin_addr) }
            length = socklen_t(MemoryLayout<sockaddr_in>.size)
        } else {
            pointer.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_family = sa_family_t(AF_INET6); $0.pointee.sin6_port = port.bigEndian; inet_pton(AF_INET6, address, &$0.pointee.sin6_addr) }
            length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        }
        return pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
            bind(fd, address, length) == 0 && Darwin.listen(fd, 1) == 0 && getsockname(fd, address, &length) == 0
        }
    }
    guard bound else { close(fd); throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    // The port is at the same place in both address types.
    let port = withUnsafeBytes(of: &storage) { UInt16(bigEndian: $0.loadUnaligned(fromByteOffset: 2, as: UInt16.self)) }
    return (fd, port)
}

@Test func endpointsNameTheAddressesAProcessListensOn() throws {
    for (family, address, kind) in [(AF_INET, "127.0.0.1", DirectListeningAddressKind.ipv4Loopback), (AF_INET, "0.0.0.0", .ipv4Any),
                                    (AF_INET6, "::1", .ipv6Loopback), (AF_INET6, "::", .ipv6Any)] {
        let socket = try listen(family, address)
        defer { close(socket.fd) }
        #expect(AgentServers.listeningEndpoints(getpid()).contains(ListeningEndpoint(port: socket.port, addressKind: kind)), "\(address)")
        #expect(AgentServers.listeningPorts(getpid()).contains(socket.port))
        #expect(AgentServers.listeners(on: socket.port).map(\.pid).contains(getpid()))
    }
}

@Test(.tags(.critical)) func controlPortsOfThisMacAreSensitive() {
    #expect(AgentServers.isSensitive(record(99), selfPID: 99))
    #expect(AgentServers.isSensitive(record(10, path: "/A/Switchboard.app/Contents/Helpers/nono"), selfPID: 99))
    #expect(AgentServers.isSensitive(record(10, path: "/A/Google Chrome for Testing.app/Contents/MacOS/x"), selfPID: 99))
    #expect(AgentServers.isSensitive(record(10, command: "chrome --remote-debugging-port=4000"), selfPID: 99))
    #expect(!AgentServers.isSensitive(record(10), selfPID: 99))
}

/// The scan runs every 3 s while a MacBook is connected; above 50 ms the monitor slows down to 5 s.
@Test func hostScanBenchmark() {
    let clock = ContinuousClock()
    let times = (0..<5).map { _ in clock.measure { _ = AgentServers.current() } }.sorted()
    print("Agent server scan: median \(times[2]), slowest \(times[4])")
    #expect(times[2] < .milliseconds(500), "Far above the 50 ms budget, with room for a busy host")
}

// MARK: stability

private struct Scans {
    var tracker = AgentServersStabilityTracker()
    var now = ContinuousClock.now
    /// One scan `seconds` after the previous one.
    mutating func scan(after seconds: Double, _ servers: (pid: Int32, chat: String, ports: [UInt16])...) {
        now += .seconds(seconds)
        tracker.update(servers.map { .init(chat: $0.chat, server: AgentServer(record: record($0.pid, chat: $0.chat), ports: $0.ports), isLabelled: true) }, at: now)
    }
    var stable: [UInt16] { tracker.entries.filter(\.isStable).map(\.endpoint.port) }
    var listed: [UInt16] { tracker.entries.map(\.endpoint.port) }
}

@Test func aNewPortIsForwardedAfterTwoScans() {
    var scans = Scans()
    scans.scan(after: 0, (1, "a", [3000, 9222, 9223, 9229, 9230]))
    #expect(scans.listed == [3000, 9222, 9223, 9229, 9230] && scans.stable.isEmpty)
    scans.scan(after: 0.1, (1, "a", [3000]))
    #expect(scans.stable.isEmpty, "A forced scan right after a scheduled one confirms nothing")
    scans.scan(after: 2.9, (1, "a", [3000, 9229]))
    scans.scan(after: 3, (1, "a", [3000, 9229]))
    #expect(scans.stable == [3000], "Debugger ports never")
    scans.scan(after: 3, (1, "a", [3000, 4000]))
    scans.scan(after: 3, (1, "a", [3000]))
    #expect(scans.listed == [3000], "A port seen once leaves at once")
}

@Test func aRestartedServerKeepsItsPort() {
    var scans = Scans()
    scans.scan(after: 0, (1, "a", [3000]), (2, "b", [4000]))
    scans.scan(after: 3, (1, "a", [3000]), (2, "b", [4000]))
    scans.scan(after: 3, (2, "b", [4000]))
    #expect(scans.stable == [3000, 4000])
    scans.scan(after: 5, (7, "a", [3000]), (2, "b", [4000]))
    #expect(scans.stable == [3000, 4000])
    #expect(scans.tracker.entries.first?.source.server.record.pid == 7)
    scans.scan(after: 3, (2, "b", [4000]))
    scans.scan(after: 5.9, (2, "b", [4000]))
    #expect(scans.listed == [3000, 4000])
    scans.scan(after: 0.1, (2, "b", [4000]))
    #expect(scans.listed == [4000])
    // The same port in another chat is another server.
    scans.scan(after: 1, (3, "c", [4000]))
    #expect(scans.tracker.entries.map(\.source.chat) == ["b", "c"] && scans.tracker.entries.map(\.isStable) == [true, false])
}

@Test func scansSpeedUpAfterADropAndSlowDownWhenExpensive() {
    var scans = Scans()
    func interval(_ later: Double = 0, scan: Duration = .milliseconds(5)) -> Duration { scans.tracker.interval(at: scans.now + .seconds(later), scan: scan) }
    scans.scan(after: 0, (1, "a", [3000]))
    scans.scan(after: 3, (1, "a", [3000]))
    #expect(interval() == .seconds(3))
    scans.scan(after: 3)
    #expect(interval() == .seconds(1) && interval(14.9) == .seconds(1) && interval(15) == .seconds(3))
    #expect(interval(scan: .milliseconds(51)) == .seconds(5))
}

@Test func theListForClientsHasOneEntryPerChatAndProcess() throws {
    var tracker = AgentServersStabilityTracker()
    let start = ContinuousClock.now
    let endpoints = [ListeningEndpoint(port: 3000, addressKind: .ipv4Loopback), ListeningEndpoint(port: 3000, addressKind: .ipv6Any),
                     ListeningEndpoint(port: 3001, addressKind: .specific), ListeningEndpoint(port: 5000, addressKind: .ipv4Any)]
    let found = [AgentServersStabilityTracker.Attributed(chat: "a", server: AgentServer(record: record(1, command: "node vite.js"), endpoints: endpoints), isLabelled: false)]
    tracker.update(found, at: start)
    tracker.update(found, at: start + .seconds(3))
    let server = try #require(DirectDevServer.list(tracker).first)
    #expect(server == DirectDevServer(chatId: "a", pid: 1, name: "vite", ports: [
        DirectDevServerPort(port: 3000, addressKind: .ipv6Any, autoForward: true),
        DirectDevServerPort(port: 3001, addressKind: .specific, autoForward: false),
        DirectDevServerPort(port: 5000, addressKind: .ipv4Any, autoForward: false)
    ], confidence: .cwd))
    let json = String(decoding: try DirectRemoteProtocol.encoder().encode(DirectServersUpdatedPayload(servers: [server])), as: UTF8.self)
    #expect(json.hasPrefix(#"{"servers":[{"chatId":"a","confidence":"cwd","name":"vite","pid":1,"ports":[{"addressKind":"ipv6_any","autoForward":true,"port":3000}"#))
}
