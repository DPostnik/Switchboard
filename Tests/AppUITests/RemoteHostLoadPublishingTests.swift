import DirectRemote
import Foundation
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI

/// Readings one after another: each takes 100 ticks per second, 25 of them busy.
private final class FakeLoad: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds = 0.0, readings = 0
    static let start = Date(timeIntervalSince1970: 1_798_700_000)
    var date: Date { lock.withLock { Self.start.addingTimeInterval(seconds) } }
    var count: Int { lock.withLock { readings } }
    func advance(_ value: Double) { lock.withLock { seconds += value } }
    func sample() -> HostLoadSampler.Sample {
        lock.withLock {
            readings += 1
            let ticks = UInt64(seconds * 100)
            return .init(at: Self.start.addingTimeInterval(seconds), cpuTicks: .init(user: ticks / 4, system: 0, idle: ticks - ticks / 4, nice: 0),
                         memoryUsedBytes: 42, memoryTotalBytes: 64, heavyJobs: 3)
        }
    }
}

@MainActor private func eventually(_ location: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async {
    for _ in 0..<1000 { if condition() { return }; try? await Task.sleep(for: .milliseconds(5)) }
    Issue.record("Not reached", sourceLocation: location)
}

private func decode(_ packets: [[String: String]]) throws -> [RemoteHostLoad] {
    try packets.map { try JSONDecoder().decode(RemoteHostLoad.self, from: Data(($0["data"] ?? "").utf8)) }
}

@MainActor private final class HostLoadBench {
    static let owner = "11111111-1111-1111-1111-111111111111"
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("remote-host-load-" + UUID().uuidString)
    let model: WorkspaceModel, host: MobileRemoteHost, channel: RemoteRealtime
    let device = UUID().uuidString.lowercased(), hostName = UUID().uuidString.lowercased() + ".invalid"
    let socket = ScriptedRemoteSocket(), load = FakeLoad()

    init() async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
        host = model.mobileRemote
        let socket = socket, load = load
        channel = RemoteRealtime(role: "mac", device: device, credentials: {
            RemoteRealtimeCredentials(url: URL(string: "wss://example.invalid")!, owner: Self.owner, token: "test")
        }, ready: {}, factory: { _ in socket }, monitorNetwork: false)
        host.sampleHostLoad = { load.sample() }
        host.hostLoad.interval = .seconds(3600)
        host.attachForTesting(model: model, api: try pushAPI(PushRecorder(), host: hostName), device: device, realtime: channel, now: { load.date })
        channel.start()
        await eventually { self.channel.canSendPackets }
    }
    func close() {
        channel.stop(); PushURLProtocol.registry.set(hostName, nil)
        try? FileManager.default.removeItem(at: folder)
    }
    func present(_ tabs: [String]) async throws {
        let state = Dictionary(uniqueKeysWithValues: tabs.map { ("phone:" + $0, ["metas": [["role": "phone", "device": $0, "phx_ref": $0, "live": "1"]]]) })
        try socket.push(event: "presence_state", payload: state, topic: "realtime:remote:" + Self.owner)
        await eventually { self.channel.presence.livePhones == Set(tabs) }
    }
    var packets: [[String: String]] {
        socket.sent.compactMap { ($0["payload"] as? [String: Any])?["payload"] as? [String: String] }.filter { $0["kind"] == "host_load" }
    }
}

@MainActor struct RemoteHostLoadPublishingTests {
    @Test func theLoadGoesOutOnlyWhileALiveTabIsOpen() async throws {
        let bench = try await HostLoadBench()
        defer { bench.close() }
        await bench.host.sendHostLoadNow()
        #expect(bench.packets.isEmpty && bench.load.count == 0 && !bench.host.hostLoad.isRunning)

        try await bench.present(["a"])
        await eventually { bench.packets.count == 1 }
        #expect(bench.packets[0]["device"] == bench.device)
        #expect(try decode(bench.packets) == [RemoteHostLoad(cpuPercent: nil, memoryUsedBytes: 42, memoryTotalBytes: 64, heavyJobs: 3,
                                                            buildRunning: false, queueCount: 0, at: FakeLoad.start.ISO8601Format())])
        try await bench.present([])
        #expect(!bench.host.hostLoad.isRunning)
        await bench.host.sendHostLoadNow()
        #expect(bench.packets.count == 1)
    }

    @Test func theLoopRepeats() async throws {
        let bench = try await HostLoadBench()
        defer { bench.close() }
        bench.host.hostLoad.interval = .milliseconds(5)
        try await bench.present(["a"])
        await eventually { bench.packets.count >= 3 }
    }

    @Test func theCPUShareNeedsHalfASecond() async throws {
        let bench = try await HostLoadBench()
        defer { bench.close() }
        try await bench.present(["a"])
        await eventually { bench.packets.count == 1 }
        bench.load.advance(0.4)
        await bench.host.sendHostLoadNow()
        bench.load.advance(0.4)
        await bench.host.sendHostLoadNow()
        #expect(try decode(bench.packets).map(\.cpuPercent) == [nil, nil, 25])
    }

    @Test func aSecondTabGetsTheRecentLoadWithoutANewReading() async throws {
        let bench = try await HostLoadBench()
        defer { bench.close() }
        try await bench.present(["a"])
        await eventually { bench.packets.count == 1 }
        bench.load.advance(1.9)
        try await bench.present(["a", "b"])
        await eventually { bench.packets.count == 2 }
        let loads = try decode(bench.packets)
        #expect(bench.load.count == 1 && loads[0] == loads[1])
        // An old load is not worth repeating.
        bench.load.advance(0.2)
        try await bench.present(["a", "b", "c"])
        await eventually { bench.packets.count == 3 }
        #expect(bench.load.count == 2)
        #expect(try decode(bench.packets).last?.cpuPercent == 25)
    }

    @Test func sleepAndTurningOffStopTheLoop() async throws {
        for stop in [{ $0.systemWillSleep() }, { await $0.disable() }] as [@MainActor (MobileRemoteHost) async -> Void] {
            let bench = try await HostLoadBench()
            defer { bench.close() }
            try await bench.present(["a"])
            await eventually { bench.packets.count == 1 }
            await stop(bench.host)
            #expect(!bench.host.hostLoad.isRunning)
            await bench.host.sendHostLoadNow()
            #expect(bench.packets.count == 1 && bench.load.count == 1)
        }
    }

    @Test func aDirectTabGetsTheLoadUntilItLeaves() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("direct-host-load-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")))
        let (events, sent) = AsyncStream<(DirectEventsPacket, Set<UUID>?)>.makeStream()
        let content = DirectRemoteContent(model: model, device: "mac", folder: folder, attachments: DirectAttachmentsHandler(root: folder.appendingPathComponent("uploads")),
                                          sshTarget: { .init() }, send: { sent.yield(($0, $1)) })
        var iterator = events.filter { $0.0.payload["kind"] == "host_load" }.makeAsyncIterator()
        let load = FakeLoad()
        content.hostLoad.sample = { load.sample() }
        content.hostLoad.interval = .seconds(3600)
        let first = DirectEventsPeer(session: UUID(), connection: UUID()), second = DirectEventsPeer(session: UUID(), connection: UUID())

        await content.connected(first)
        let opening = try #require(await iterator.next())
        #expect(opening.0.type == DirectEventsPacket.live && opening.0.payload["device"] == "mac" && opening.1 == [first.connection])
        #expect(try decode([opening.0.payload]).first?.heavyJobs == 3)
        await content.connected(second)
        let repeated = try #require(await iterator.next())
        #expect(repeated.1 == [second.connection] && load.count == 1)
        #expect(try decode([repeated.0.payload]) == decode([opening.0.payload]))

        await content.disconnected(first)
        #expect(content.hostLoad.isRunning)
        await content.disconnected(second)
        #expect(!content.hostLoad.isRunning)
        await content.connected(first)
        #expect(content.hostLoad.isRunning)
        content.announceStop(.sleep)
        #expect(!content.hostLoad.isRunning)
        content.didWake()
        #expect(content.hostLoad.isRunning)
        content.stop()
        #expect(!content.hostLoad.isRunning)
    }
}
