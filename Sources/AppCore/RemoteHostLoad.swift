import Darwin
import Foundation

/// Reads how busy this Mac is. The calls take a while, so they run off the main thread.
public enum HostLoadSampler {
    /// Time of all cores since the start of the Mac. The kernel counts in 32 bits, so each counter wraps.
    public struct CPUTicks: Equatable, Sendable {
        public var user: UInt64, system: UInt64, idle: UInt64, nice: UInt64
        public init(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64) {
            self.user = user; self.system = system; self.idle = idle; self.nice = nice
        }
    }
    public struct Sample: Equatable, Sendable {
        public var at: Date
        public var cpuTicks: CPUTicks?
        public var memoryUsedBytes: UInt64, memoryTotalBytes: UInt64
        public var heavyJobs: Int
        public init(at: Date, cpuTicks: CPUTicks?, memoryUsedBytes: UInt64, memoryTotalBytes: UInt64, heavyJobs: Int) {
            self.at = at; self.cpuTicks = cpuTicks; self.memoryUsedBytes = memoryUsedBytes; self.memoryTotalBytes = memoryTotalBytes; self.heavyJobs = heavyJobs
        }
    }

    /// Kept, because each `mach_host_self()` call adds a reference that the caller must release.
    private static let host = mach_host_self()

    public static func sample() -> Sample? {
        guard let memory = readMemoryBytes() else { return nil }
        let heavyJobs = ProcessTable.heavyJobCount()
        return Sample(at: Date(), cpuTicks: readCPUTicks(), memoryUsedBytes: memory.used, memoryTotalBytes: memory.total, heavyJobs: heavyJobs)
    }

    /// Share of busy time between two readings; nil when no time passed.
    public static func cpuPercent(from old: CPUTicks, to new: CPUTicks) -> Int? {
        func passed(_ counter: KeyPath<CPUTicks, UInt64>) -> UInt64 {
            UInt64(UInt32(truncatingIfNeeded: new[keyPath: counter]) &- UInt32(truncatingIfNeeded: old[keyPath: counter]))
        }
        let busy = passed(\.user) + passed(\.system) + passed(\.nice), total = busy + passed(\.idle)
        guard total > 0 else { return nil }
        return Int((Double(busy) / Double(total) * 100).rounded())
    }

    public static func readCPUTicks() -> CPUTicks? {
        var info = host_cpu_load_info(), count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return nil }
        // Indexes CPU_STATE_USER, CPU_STATE_SYSTEM, CPU_STATE_IDLE and CPU_STATE_NICE.
        let ticks = info.cpu_ticks
        return CPUTicks(user: UInt64(ticks.0), system: UInt64(ticks.1), idle: UInt64(ticks.2), nice: UInt64(ticks.3))
    }

    /// Used memory as Activity Monitor counts it: app memory, wired and compressed, without cached files.
    public static func readMemoryBytes() -> (used: UInt64, total: UInt64)? {
        var info = vm_statistics64(), count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        // The value of `vm_kernel_page_size`, a global variable that Swift 6 does not let other threads read.
        var pageSize = vm_size_t()
        guard result == KERN_SUCCESS, host_page_size(host, &pageSize) == KERN_SUCCESS else { return nil }
        let total = ProcessInfo.processInfo.physicalMemory
        let held = UInt64(info.internal_page_count) + UInt64(info.wire_count) + UInt64(info.compressor_page_count), purgeable = UInt64(info.purgeable_count)
        return (min(held > purgeable ? (held - purgeable) * UInt64(pageSize) : 0, total), total)
    }
}

/// The load of this Mac on the Overview page of the web app. It goes only over the live channel and is never stored.
public struct RemoteHostLoad: Codable, Equatable, Sendable {
    public static let packetKind = "host_load"

    /// Nil until two readings are far enough apart.
    public var cpuPercent: Int?
    public var memoryUsedBytes: UInt64, memoryTotalBytes: UInt64
    public var heavyJobs: Int
    public var buildRunning: Bool
    public var queueCount: Int
    /// ISO 8601.
    public var at: String

    public init(cpuPercent: Int?, memoryUsedBytes: UInt64, memoryTotalBytes: UInt64, heavyJobs: Int, buildRunning: Bool, queueCount: Int, at: String) {
        self.cpuPercent = cpuPercent; self.memoryUsedBytes = memoryUsedBytes; self.memoryTotalBytes = memoryTotalBytes
        self.heavyJobs = heavyJobs; self.buildRunning = buildRunning; self.queueCount = queueCount; self.at = at
    }

    /// The verification queues of all projects together.
    public struct Queue: Equatable, Sendable {
        public private(set) var buildRunning = false, count = 0
        public init() {}
        /// The release slot and the waitlist entries that the user removed no longer count.
        public mutating func add(_ status: VerificationStatus, forceReleasedSlotIDs: Set<String> = [], removedWaitlistIDs: Set<String> = [], now: Date = Date()) {
            count += status.summary(forceReleasedSlotIDs: forceReleasedSlotIDs, removedWaitlistIDs: removedWaitlistIDs).waiting
            let slotBuilds = status.release_slot.map { $0.stage == "building" && !$0.isExpired(at: now) && !forceReleasedSlotIDs.contains($0.slot_id) } ?? false
            buildRunning = buildRunning || slotBuilds || status.active_train.map { Self.buildingTrainStates.contains($0.state) } == true
                || status.batches?.contains { $0.status == "running" } == true || status.tasks.contains { $0.status == "running" }
        }
        private static let buildingTrainStates: Set<String> = ["pre_check", "running", "flake_check", "isolating", "base_health_check", "recombining"]
    }

    public func encodedJSON() -> String? {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }
    public func packet(device: String) -> [String: String] {
        ["kind": Self.packetKind, "device": device, "data": encodedJSON() ?? ""]
    }
}

/// Samples the Mac every few seconds while a web tab is open; both remote hosts have one.
@MainActor public final class HostLoadBroadcaster {
    /// A shorter time between two readings makes the CPU share random.
    static let minimumCPUWindow: TimeInterval = 0.5
    /// A tab that joins gets the last load when it is newer than this.
    static let reuseAge: TimeInterval = 2

    public var sample: @Sendable () -> HostLoadSampler.Sample? = { HostLoadSampler.sample() }
    public var interval: Duration = .seconds(5)
    public var isRunning: Bool { loop != nil }

    private let canSend: @MainActor () -> Bool
    private let queue: @MainActor () -> RemoteHostLoad.Queue
    private let now: @MainActor () -> Date
    private let send: @MainActor (RemoteHostLoad) async -> Void
    private var loop: Task<Void, Never>?
    private var previousCPUTicks: (ticks: HostLoadSampler.CPUTicks, at: Date)?
    private var last: (load: RemoteHostLoad, at: Date)?

    public init(canSend: @escaping @MainActor () -> Bool, queue: @escaping @MainActor () -> RemoteHostLoad.Queue,
                now: @escaping @MainActor () -> Date = { Date() }, send: @escaping @MainActor (RemoteHostLoad) async -> Void) {
        self.canSend = canSend; self.queue = queue; self.now = now; self.send = send
    }

    /// Sends the first load at once; a running loop begins again.
    public func start() {
        loop?.cancel()
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sendNow()
                guard let interval = self?.interval else { return }
                try? await Task.sleep(for: interval)
            }
        }
    }

    public func stop() {
        loop?.cancel(); loop = nil
        previousCPUTicks = nil; last = nil
    }

    /// Returns the load to send to the new tab, or nil when a new one is on the way to every tab.
    public func tabJoined() -> RemoteHostLoad? {
        guard isRunning else { start(); return nil }
        guard let last else { return nil }
        if now().timeIntervalSince(last.at) < Self.reuseAge { return last.load }
        start()
        return nil
    }

    public func sendNow() async {
        guard canSend() else { return }
        let taken = await Task.detached(priority: .utility) { [sample] in sample() }.value
        guard let taken, !Task.isCancelled, canSend() else { return }
        let queue = queue()
        let load = RemoteHostLoad(cpuPercent: cpuPercent(taken), memoryUsedBytes: taken.memoryUsedBytes, memoryTotalBytes: taken.memoryTotalBytes,
                                  heavyJobs: taken.heavyJobs, buildRunning: queue.buildRunning, queueCount: queue.count, at: taken.at.ISO8601Format())
        last = (load, now())
        await send(load)
    }

    private func cpuPercent(_ sample: HostLoadSampler.Sample) -> Int? {
        guard let ticks = sample.cpuTicks else { return nil }
        guard let previous = previousCPUTicks else { previousCPUTicks = (ticks, sample.at); return nil }
        // The older reading stays, so that the window can grow.
        guard sample.at.timeIntervalSince(previous.at) >= Self.minimumCPUWindow else { return nil }
        previousCPUTicks = (ticks, sample.at)
        return HostLoadSampler.cpuPercent(from: previous.ticks, to: ticks)
    }
}
