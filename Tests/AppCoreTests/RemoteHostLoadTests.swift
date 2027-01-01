import Foundation
import Testing
@testable import AppCore

struct RemoteHostLoadTests {
    private typealias Ticks = HostLoadSampler.CPUTicks

    @Test func cpuShareComesFromTheTimeBetweenTwoReadings() {
        let start = Ticks(user: 100, system: 50, idle: 1000, nice: 10)
        #expect(HostLoadSampler.cpuPercent(from: start, to: start) == nil)
        #expect(HostLoadSampler.cpuPercent(from: start, to: Ticks(user: 140, system: 70, idle: 1030, nice: 20)) == 70)
        #expect(HostLoadSampler.cpuPercent(from: start, to: Ticks(user: 101, system: 50, idle: 1002, nice: 10)) == 33)
        #expect(HostLoadSampler.cpuPercent(from: start, to: Ticks(user: 102, system: 50, idle: 1001, nice: 10)) == 67)
        #expect(HostLoadSampler.cpuPercent(from: start, to: Ticks(user: 100, system: 50, idle: 1100, nice: 10)) == 0)
        #expect(HostLoadSampler.cpuPercent(from: start, to: Ticks(user: 200, system: 50, idle: 1000, nice: 10)) == 100)
    }

    @Test func aCounterThatWrappedStillGivesTheShare() {
        let top = UInt64(UInt32.max)
        #expect(HostLoadSampler.cpuPercent(from: Ticks(user: 0, system: 0, idle: top - 9, nice: 0), to: Ticks(user: 20, system: 0, idle: 70, nice: 0)) == 20)
    }

    @Test func theMacReportsItsOwnMemoryAndTicks() throws {
        let memory = try #require(HostLoadSampler.readMemoryBytes())
        #expect(memory.total == ProcessInfo.processInfo.physicalMemory)
        #expect(memory.used > 0 && memory.used <= memory.total)
        let ticks = try #require(HostLoadSampler.readCPUTicks())
        #expect(ticks.user > 0 && ticks.idle > 0)
    }

    private func status(_ body: String) throws -> VerificationStatus {
        try VerificationStatus.decode(Data(#"{"schemaVersion":1,\#(body)}"#.utf8))
    }

    @Test func queuesOfAllProjectsAddUp() throws {
        let now = Date(timeIntervalSince1970: 1000)
        let waiting = try status(#""tasks":[{"id":"a","status":"queued"},{"id":"b","status":"published"}],"waitlist":[{"id":"w1","kind":"live","requester":{},"title":"W","queued_at":1,"attempts":0,"status":"waiting"},{"id":"w2","kind":"live","requester":{},"title":"W","queued_at":1,"attempts":0,"status":"waiting"}]"#)
        let running = try status(#""tasks":[{"id":"c","status":"running"},{"id":"d","status":"planned"}]"#)
        var queue = RemoteHostLoad.Queue()
        queue.add(waiting, removedWaitlistIDs: ["w2"], now: now)
        #expect(!queue.buildRunning && queue.count == 2)
        queue.add(running, now: now)
        #expect(queue.buildRunning && queue.count == 3)
    }

    @Test func onlyWorkThatBuildsCountsAsABuild() throws {
        let now = Date(timeIntervalSince1970: 1000)
        func builds(_ body: String, released: Set<String> = []) throws -> Bool {
            var queue = RemoteHostLoad.Queue()
            queue.add(try status(#""tasks":[],"# + body), forceReleasedSlotIDs: released, now: now)
            return queue.buildRunning
        }
        func slot(_ stage: String, expires: Int = 2000) -> String {
            #""release_slot":{"slot_id":"s","generation":1,"holder_title":"T","stage":"\#(stage)","acquired_at":1,"stage_updated_at":1,"expires_at":\#(expires)}"#
        }
        func train(_ state: String) -> String { #""active_train":{"id":"t","state":"\#(state)","base_head_sha":"x","task_ids":[]}"# }
        #expect(try builds(slot("building")))
        #expect(try !builds(slot("building"), released: ["s"]))
        #expect(try !builds(slot("building", expires: 999)))
        #expect(try !builds(slot("awaiting_restart")))
        #expect(try builds(train("running")) && builds(train("recombining")))
        #expect(try !builds(train("published")) && !builds(train("awaiting_install")))
        #expect(try builds(#""batches":[{"id":"b","status":"running","created_at":1}]"#))
        #expect(try !builds(#""batches":[{"id":"b","status":"verified","created_at":1}]"#))
    }

    @Test func thePacketCarriesTheLoadAsJSON() throws {
        var load = RemoteHostLoad(cpuPercent: 70, memoryUsedBytes: 42, memoryTotalBytes: 64, heavyJobs: 1, buildRunning: true, queueCount: 2, at: "2026-12-31T10:00:00Z")
        let packet = load.packet(device: "mac")
        #expect(packet["kind"] == "host_load" && packet["device"] == "mac" && packet.count == 3)
        #expect(try JSONDecoder().decode(RemoteHostLoad.self, from: Data(#require(packet["data"]).utf8)) == load)
        load.cpuPercent = nil
        #expect(try #require(load.encodedJSON()).contains("cpuPercent") == false)
    }
}
