import Darwin
import Foundation
import Testing
import TestSupport
@testable import AppCore

@Suite struct HostResourceConfigTests {
    private static let low = HostHardwareProfile(ramGB: 16, cpuCores: 8), medium = HostHardwareProfile(ramGB: 32, cpuCores: 10), high = HostHardwareProfile(ramGB: 64, cpuCores: 16)

    /// A folder of its own with the paths of a provider.
    private func withCaches(_ hardware: HostHardwareProfile = high, _ body: (LiveHostResourceProvider) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HostResourceConfigTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("locks"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(LiveHostResourceProvider(cachesDirectory: folder, hardware: hardware))
    }
    private func isInvalid(_ result: HostResourceReadResult) -> Bool { if case .invalid = result { true } else { false } }

    @Test func theTierFollowsMemoryAndCores() {
        let tiers = [(23, 20), (24, 8), (47, 20), (48, 11), (48, 12), (64, 16)].map { HostHardwareProfile(ramGB: $0, cpuCores: $1).tier }
        #expect(tiers == [.low, .medium, .medium, .medium, .high, .high])
    }

    @Test func eachTierHasItsDefaultsAndCeilings() {
        func numbers(_ hardware: HostHardwareProfile, _ profile: String? = nil) -> [Int] {
            let config = HostResourceConfig.defaults(for: hardware, profile: profile)
            return [config.maxConcurrentAutonomousWorkers, config.backlogGroomingConcurrency, config.maxHeavyJobs, config.buildJobsPerTask, config.fullAppBuildSlotWeight, config.maxBatchSize,
                    config.trainDebounceSeconds, config.maxPendingBranchReady, config.minFreeDiskGB, config.slotWaitTimeoutSeconds, config.buildTimeoutSeconds, config.maxVerifySlots, config.maxConcurrentReviews, config.maxWarmWorktreeSlots]
        }
        #expect(numbers(Self.low) == [2, 2, 1, 0, 1, 2, 15, 2, 20, 600, 1200, 1, 1, 1])
        #expect(numbers(Self.medium) == [4, 2, 2, 0, 2, 3, 15, 4, 25, 600, 1200, 1, 2, 2])
        #expect(numbers(Self.high) == [6, 3, 3, 0, 2, 4, 15, 6, 30, 600, 1200, 2, 3, 4])
        #expect(numbers(Self.high, "mac-studio-local-llm") == [5, 2, 2, 6, 2, 4, 15, 6, 30, 600, 1200, 2, 3, 4])
        // The ceilings of a smaller Mac hold for the profile too: 8 threads in 2 slots.
        #expect(numbers(Self.low, "mac-studio-local-llm") == [4, 2, 2, 4, 2, 4, 15, 2, 20, 600, 1200, 1, 1, 1])
        #expect(HostResourceConfig.defaults(for: Self.high).liveCpuBusyFactor == 0.75)

        let tiers = [HostHardwareTier.low, .medium, .high]
        #expect(tiers.map(\.maxWorkers) == [4, 8, 12] && tiers.map(\.maxGrooming) == [3, 4, 6] && tiers.map(\.maxVerifySlots) == [1, 2, 4] && tiers.map(\.maxConcurrentReviews) == [2, 4, 6]
                && tiers.map(\.maxWarmWorktreeSlots) == [2, 4, 6])
        #expect(tiers.map { $0.maxHeavy(cores: 16) } == [2, 4, 6] && HostHardwareTier.high.maxHeavy(cores: 8) == 4)
        #expect(tiers.map { $0.maxTotalThreads(cores: 16) } == [16, 18, 18])
    }

    @Test func everyFieldIsClamped() {
        var config = HostResourceConfig.defaults(for: Self.high)
        func set(_ value: Int, _ factor: Double) {
            config.maxConcurrentAutonomousWorkers = value; config.backlogGroomingConcurrency = value; config.maxHeavyJobs = value; config.buildJobsPerTask = value
            config.fullAppBuildSlotWeight = value; config.maxBatchSize = value; config.trainDebounceSeconds = value; config.maxPendingBranchReady = value; config.minFreeDiskGB = value
            config.slotWaitTimeoutSeconds = value; config.buildTimeoutSeconds = value; config.maxVerifySlots = value; config.maxConcurrentReviews = value; config.maxWarmWorktreeSlots = value; config.liveCpuBusyFactor = factor
            config = config.clamped(for: Self.high)
        }
        func numbers() -> [Int] {
            [config.maxConcurrentAutonomousWorkers, config.backlogGroomingConcurrency, config.maxHeavyJobs, config.buildJobsPerTask, config.fullAppBuildSlotWeight, config.maxBatchSize,
             config.trainDebounceSeconds, config.maxPendingBranchReady, config.minFreeDiskGB, config.slotWaitTimeoutSeconds, config.buildTimeoutSeconds, config.maxVerifySlots, config.maxConcurrentReviews, config.maxWarmWorktreeSlots]
        }
        set(100_000, 7)
        #expect(numbers() == [12, 6, 6, 3, 6, 6, 120, 12, 100, 1800, 3600, 4, 6, 6] && config.liveCpuBusyFactor == 0.95)
        set(-5, 0)
        #expect(numbers() == [1, 1, 1, 0, 1, 1, 0, 1, 10, 60, 120, 1, 1, 1] && config.liveCpuBusyFactor == 0.50)
        for factor in [Double.nan, .infinity] { set(1, factor); #expect(config.liveCpuBusyFactor == 0.75) }
    }

    @Test func compilerJobsStayInTheShareOfTheirSlots() {
        var config = HostResourceConfig.defaults(for: Self.high)
        #expect([-1, 0, 1, 2, 9].map(config.effectiveWeight) == [1, 1, 1, 2, 3])
        // 16 cores in 3 slots, and never more than all cores.
        #expect([1, 2, 3, 9].map { config.effectiveBuildJobs(weight: $0, hardware: Self.high) } == [5, 10, 15, 15])
        config.buildJobsPerTask = 6
        #expect([1, 2, 3].map { config.effectiveBuildJobs(weight: $0, hardware: Self.high) } == [6, 12, 16])
        // `SWITCHBOARD_BUILD_JOBS` of the caller.
        #expect([nil, 0, -3, 2, 64].map { config.effectiveBuildJobs(hardware: Self.high, envOverride: $0) } == [6, 6, 6, 2, 6])
        #expect(config.effectiveBuildJobs(weight: 2, hardware: Self.high, envOverride: 64) == 12)
        #expect(HostResourceConfig.defaults(for: Self.low).effectiveBuildJobs(hardware: Self.low) == 8)
    }

    @Test func aFileIsReadBackClampedAndFillsWhatIsMissing() async throws {
        try await withCaches { provider in
            #expect(provider.loadConfig() == .missing)
            var config = HostResourceConfig.defaults(for: Self.high)
            config.maxHeavyJobs = 99
            try provider.saveConfig(config, updatedBy: "test")
            guard case .loaded(let loaded) = provider.loadConfig() else { Issue.record("not loaded"); return }
            #expect(loaded.maxHeavyJobs == 6 && loaded.updatedBy == "test" && loaded.updatedAt.map { (try? Date($0, strategy: .iso8601)) != nil } == true)
            #expect(loaded.changes(from: .defaults(for: Self.high)) == ["maxHeavyJobs 3 -> 6"])
            // Private, whole, and with nothing left beside it.
            let mode = try FileManager.default.attributesOfItem(atPath: provider.configURL.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
            #expect(try FileManager.default.contentsOfDirectory(atPath: provider.cachesDirectory.path).sorted() == ["host-resources.json", "host-resources.write.lock", "locks"])

            let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: provider.configURL)) as? [String: Any])
            #expect(Set(json.keys) == ["schemaVersion", "profile", "maxConcurrentAutonomousWorkers", "backlogGroomingConcurrency", "maxHeavyJobs", "buildJobsPerTask", "fullAppBuildSlotWeight",
                                       "liveCpuBusyFactor", "maxBatchSize", "trainDebounceSeconds", "maxPendingBranchReady", "minFreeDiskGB", "slotWaitTimeoutSeconds", "buildTimeoutSeconds", "maxVerifySlots", "maxConcurrentReviews", "maxWarmWorktreeSlots",
                                       "updatedAt", "updatedBy"])

            // Agents may write to this folder, so the pauses around a restart are not here.
            #expect(json["backlogCooldown"] == nil && json["postRestartSoak"] == nil)

            try Data(#"{"schemaVersion":1,"profile":"mac-studio-local-llm","maxHeavyJobs":1}"#.utf8).write(to: provider.configURL)
            guard case .loaded(let partial) = provider.loadConfig() else { Issue.record("not loaded"); return }
            #expect(partial.maxHeavyJobs == 1 && partial.fullAppBuildSlotWeight == 1 && partial.maxConcurrentAutonomousWorkers == 5 && partial.maxConcurrentReviews == 3)
        }
    }

    /// Neither build may refuse the file of the other one: an older app after a rollback, and this app after a newer one.
    @Test func unknownFieldsOfAnotherBuildDoNotBreakTheFile() async throws {
        /// How a build without warm slots reads the file: its own fields, each of them optional.
        struct EarlierConfig: Decodable {
            let schemaVersion: Int?, profile: String?, maxHeavyJobs: Int?, minFreeDiskGB: Int?, maxConcurrentReviews: Int?
        }
        try await withCaches { provider in
            var config = HostResourceConfig.defaults(for: Self.high)
            config.maxWarmWorktreeSlots = 5
            try provider.saveConfig(config, updatedBy: "test")
            let earlier = try JSONDecoder().decode(EarlierConfig.self, from: Data(contentsOf: provider.configURL))
            #expect(earlier.schemaVersion == 1 && earlier.profile == "auto" && earlier.maxHeavyJobs == 3 && earlier.minFreeDiskGB == 30 && earlier.maxConcurrentReviews == 3)

            try Data(#"{"schemaVersion":1,"profile":"auto","maxWarmWorktreeSlots":9,"fieldOfANewerBuild":{"a":[1]},"anotherLimit":7}"#.utf8).write(to: provider.configURL)
            guard case .loaded(let loaded) = provider.loadConfig() else { Issue.record("not loaded"); return }
            #expect(loaded.maxWarmWorktreeSlots == 6 && loaded.maxHeavyJobs == 3)
            // A file of an older build gets the default of this Mac.
            try Data(#"{"schemaVersion":1,"profile":"mac-studio-local-llm"}"#.utf8).write(to: provider.configURL)
            guard case .loaded(let old) = provider.loadConfig() else { Issue.record("not loaded"); return }
            #expect(old.maxWarmWorktreeSlots == 4)
        }
    }

    @Test func freeSpaceOfAFolderThatDoesNotExistYetIsThatOfItsVolume() throws {
        let folder = FileManager.default.temporaryDirectory
        let free = try #require(HostResourceConfig.freeDiskGB(at: folder))
        let missing = try #require(HostResourceConfig.freeDiskGB(at: folder.appendingPathComponent("missing-\(UUID().uuidString)/a/b")))
        #expect(free >= 0 && abs(free - missing) <= 5)
    }

    @Test func aWriterWaitsForTheLock() async throws {
        try await withCaches { provider in
            let lock = open(provider.writeLockURL.path, O_RDWR | O_CREAT, 0o600)
            try #require(lock >= 0 && flock(lock, LOCK_EX) == 0)
            let write = Task.detached { try provider.saveConfig(.defaults(for: Self.high), updatedBy: "test") }
            try await Task.sleep(for: .milliseconds(100))
            #expect(provider.loadConfig() == .missing)
            close(lock)
            try await write.value
            #expect(provider.loadConfig() != .missing)
        }
    }

    enum Damage: CaseIterable { case symlink, fifo, folder, empty, large, noJSON, wrongType, newerSchema, unknownProfile }

    @Test(arguments: Damage.allCases) func onlyASmallRegularFileCounts(_ damage: Damage) async throws {
        try await withCaches { provider in
            let url = provider.configURL, valid = #"{"schemaVersion":1,"profile":"auto"}"#
            switch damage {
            case .symlink:
                let target = provider.cachesDirectory.appendingPathComponent("target.json")
                try Data(valid.utf8).write(to: target)
                try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            case .fifo: #expect(mkfifo(url.path, 0o600) == 0)
            case .folder: try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            case .empty: try Data().write(to: url)
            case .large: try Data((valid + String(repeating: " ", count: 8193 - valid.utf8.count)).utf8).write(to: url)
            case .noJSON: try Data("{".utf8).write(to: url)
            case .wrongType: try Data(#"{"schemaVersion":1,"maxHeavyJobs":"3"}"#.utf8).write(to: url)
            case .newerSchema: try Data(#"{"schemaVersion":2}"#.utf8).write(to: url)
            case .unknownProfile: try Data(#"{"schemaVersion":1,"profile":"other"}"#.utf8).write(to: url)
            }
            #expect(isInvalid(provider.loadConfig()))
            if damage == .large {
                try Data((valid + String(repeating: " ", count: 8192 - valid.utf8.count)).utf8).write(to: url)
                #expect(!isInvalid(provider.loadConfig()))
            }
        }
    }

    // MARK: Slots

    @Test func theProbeCountsHeldSlotsAndTakesNone() async throws {
        try await withCaches { provider in
            let locks = provider.locksDirectory
            func file(_ name: String, _ text: String) throws -> Int32 {
                let url = locks.appendingPathComponent(name)
                try Data(text.utf8).write(to: url)
                let descriptor = open(url.path, O_RDWR)
                try #require(descriptor >= 0)
                return descriptor
            }
            let first = try file("heavy-slot-0.lock", #"{"token":"a","pid":7,"boot_time":5,"label":"build"}"#), second = try file("heavy-slot-1.lock", "no json")
            let free = try file("heavy-slot-2.lock", #"{"token":"b"}"#), checkout = try file("checkout-x.lock", #"{"token":"c"}"#)
            defer { for descriptor in [first, second, free, checkout] { close(descriptor) } }
            #expect(mkfifo(locks.appendingPathComponent("heavy-slot-3.lock").path, 0o600) == 0)
            for descriptor in [first, second, checkout] { #expect(flock(descriptor, LOCK_EX | LOCK_NB) == 0) }
            let probe = provider.probeHeavySlots()
            #expect(probe.occupiedSlots == 2 && probe.holders == [.init(token: "a", pid: 7, bootTime: 5)] && probe.activeTokens == ["a"])
            // The look left the free slot free.
            #expect(flock(free, LOCK_EX | LOCK_NB) == 0)
        }
        #expect(HostResourceConfig.probeHeavySlots(locksDirectory: URL(fileURLWithPath: "/nonexistent")) == .init())
    }

    @Test func jobsInASlotAreNotExternal() {
        func process(_ pid: Int32, token: String? = nil) -> ProcessRecord { ProcessRecord(pid: pid, parent: 1, started: Date(), path: "", command: "xcodebuild", buildToken: token) }
        let table = [process(1), process(2, token: "a"), process(3, token: "b")]
        #expect(ProcessTable.externalHeavyJobCount(in: table, excludingTokens: ["a"]) == 2)
        #expect(ProcessTable.externalHeavyJobCount(in: table, excludingTokens: ["a"], holderPIDs: [1]) == 1)
    }

    @Test func aBuildWithoutAnOwnerIsStopped() async throws {
        let boot = try #require(ProcessTable.bootTimeSeconds())
        try await withCaches { provider in
            func start(_ token: String) throws -> Process {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: fixturePython)
                process.arguments = ["-c", "import time; time.sleep(60)"]
                process.environment = [ProcessLabels.buildToken: token]
                try process.run()
                return process
            }
            func lock(_ name: String, _ token: String, boot: Int64) throws -> URL {
                let url = provider.locksDirectory.appendingPathComponent(name)
                try Data(#"{"token":"\#(token)","boot_time":\#(boot)}"#.utf8).write(to: url)
                return url
            }
            let stale = UUID().uuidString, alive = UUID().uuidString, earlier = UUID().uuidString
            let processes = try [stale, alive, earlier].map(start)
            defer { for process in processes where process.isRunning { process.terminate() } }
            let files = [try lock("heavy-slot-0.lock", stale, boot: boot), try lock("heavy-slot-1.lock", alive, boot: boot),
                         try lock("app-build.lock", alive, boot: boot), try lock("checkout-x.lock", earlier, boot: boot - 1000)]
            let holder = open(files[2].path, O_RDWR)
            try #require(holder >= 0 && flock(holder, LOCK_EX) == 0)
            defer { close(holder) }
            // The environment of a process can be read only after its start.
            for _ in 0..<200 where Set(ProcessTable.current().compactMap(\.buildToken)).isDisjoint(with: [stale]) { try await Task.sleep(for: .milliseconds(20)) }

            let outcomes = await ProcessSweeper(instance: "test").sweepStaleBuildTokens(locksDirectory: provider.locksDirectory)
            #expect(outcomes.map(\.record.pid) == [processes[0].processIdentifier])
            #expect(processes[1].isRunning && processes[2].isRunning)
            #expect(try files.map { try Data(contentsOf: $0).isEmpty } == [true, false, false, false])
        }
    }

    // MARK: Saved state

    @Test func theSavedCopySurvivesTheCacheAndANewerBuild() throws {
        var state = SavedState()
        var config = HostResourceConfig.defaults(for: Self.high, profile: "mac-studio-local-llm")
        config.maxHeavyJobs = 1; config.updatedBy = "cli"
        state.lastValidHostResources = config
        let data = try JSONEncoder().encode(state)
        #expect(try JSONDecoder().decode(SavedState.self, from: data).lastValidHostResources == config)
        let newer = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "mac-studio-local-llm", with: "future")
        #expect(try JSONDecoder().decode(SavedState.self, from: Data(newer.utf8)).lastValidHostResources?.profile == .auto)
    }

    @Test func aLargeMacGetsItsWorkersOnce() {
        for saved in [nil, 2] {
            var state = SavedState()
            state.maxConcurrentAutonomousWorkers = saved; state.lastValidHostResources = .defaults(for: Self.low)
            #expect(state.applyHostResourceTierDefault(for: Self.high) && state.maxConcurrentAutonomousWorkers == 6 && state.lastValidHostResources == nil)
            // Two workers chosen later stay.
            state.maxConcurrentAutonomousWorkers = 2
            #expect(!state.applyHostResourceTierDefault(for: Self.high) && state.maxConcurrentAutonomousWorkers == 2)
        }
        var chosen = SavedState()
        chosen.maxConcurrentAutonomousWorkers = 3
        #expect(!chosen.applyHostResourceTierDefault(for: Self.high) && chosen.maxConcurrentAutonomousWorkers == 3 && chosen.hostResourceTierHWorkersDefaultApplied == true)
        for hardware in [Self.low, Self.medium] {
            var state = SavedState()
            state.maxConcurrentAutonomousWorkers = 2
            #expect(!state.applyHostResourceTierDefault(for: hardware) && state.maxConcurrentAutonomousWorkers == 2 && state.hostResourceTierHWorkersDefaultApplied == nil)
        }
    }

    @Test func testsNeverSeeTheRealMac() throws {
        let provider = StaticHostResourceProvider()
        #expect(provider.hardwareProfile().tier == .low && provider.loadConfig() == .missing && provider.probeHeavySlots() == .init() && provider.memoryPressure() == .normal)
        try provider.saveConfig(.defaults(for: Self.high), updatedBy: "test")
        #expect(!FileManager.default.fileExists(atPath: provider.configURL.path) && provider.loadConfig() != .missing)
    }
}
