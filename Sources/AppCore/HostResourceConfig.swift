import Darwin
import Foundation
import os

/// How much this Mac can do at once. The thresholds, field names and formulas are shared with the Python scripts.
public enum HostHardwareTier: String, Codable, Sendable, Equatable {
    case low, medium, high

    public var defaultWorkers: Int { switch self { case .low: 2; case .medium: 4; case .high: 6 } }
    public var defaultGrooming: Int { self == .high ? 3 : 2 }
    public var defaultHeavy: Int { switch self { case .low: 1; case .medium: 2; case .high: 3 } }
    public var defaultBatchSize: Int { switch self { case .low: 2; case .medium: 3; case .high: 4 } }
    public var defaultMinFreeDiskGB: Int { switch self { case .low: 20; case .medium: 25; case .high: 30 } }
    public var defaultPendingBranchReady: Int { switch self { case .low: 2; case .medium: 4; case .high: 6 } }
    public var defaultVerifySlots: Int { self == .high ? 2 : 1 }
    public var defaultConcurrentReviews: Int { switch self { case .low: 1; case .medium: 2; case .high: 3 } }
    public var defaultWarmWorktreeSlots: Int { switch self { case .low: 1; case .medium: 2; case .high: 4 } }
    var defaultAppBuildSlotWeight: Int { self == .low ? 1 : 2 }

    public var maxWorkers: Int { switch self { case .low: 4; case .medium: 8; case .high: 12 } }
    public var maxGrooming: Int { switch self { case .low: 3; case .medium: 4; case .high: 6 } }
    public var maxVerifySlots: Int { switch self { case .low: 1; case .medium: 2; case .high: 4 } }
    public var maxConcurrentReviews: Int { switch self { case .low: 2; case .medium: 4; case .high: 6 } }
    public var maxWarmWorktreeSlots: Int { switch self { case .low: 2; case .medium: 4; case .high: 6 } }
    public func maxHeavy(cores: Int) -> Int { switch self { case .low: 2; case .medium: 4; case .high: min(6, max(1, cores / 2)) } }
    public func maxTotalThreads(cores: Int) -> Int { self == .low ? cores : cores + 2 }
}

public struct HostHardwareProfile: Sendable, Equatable {
    public let ramGB: Int
    public let cpuCores: Int
    public init(ramGB: Int, cpuCores: Int) { self.ramGB = ramGB; self.cpuCores = max(1, cpuCores) }

    public static func current() -> HostHardwareProfile {
        .init(ramGB: Int(ProcessInfo.processInfo.physicalMemory / 1_073_741_824), cpuCores: ProcessInfo.processInfo.processorCount)
    }
    public var tier: HostHardwareTier {
        if ramGB < 24 { return .low }
        return ramGB >= 48 && cpuCores >= 12 ? .high : .medium
    }
}

public enum HostResourceProfile: String, Codable, Sendable, Equatable {
    case auto
    /// Leaves memory and cores for a language model that runs on the same Mac.
    case macStudioLocalLLM = "mac-studio-local-llm"
}

public enum HostMemoryPressure: String, Codable, Sendable, Equatable {
    case normal, warn, critical, unknown
    /// An unreadable level does not stop work.
    public var allowsHeavyWork: Bool { self == .normal || self == .unknown }
}

public enum HostResourceReadResult: Sendable, Equatable {
    case loaded(HostResourceConfig), missing, invalid(String)
}

/// `host-resources.json`: how many agents, builds and compiler jobs run at once on this Mac.
public struct HostResourceConfig: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1
    public static let maximumFileBytes = 8192

    public var schemaVersion = Self.currentSchemaVersion
    public var profile: HostResourceProfile
    public var maxConcurrentAutonomousWorkers: Int
    public var backlogGroomingConcurrency: Int
    public var maxHeavyJobs: Int
    /// 0 divides the cores between the heavy slots.
    public var buildJobsPerTask: Int
    public var fullAppBuildSlotWeight: Int
    public var liveCpuBusyFactor: Double
    public var maxBatchSize: Int
    public var trainDebounceSeconds: Int
    public var maxPendingBranchReady: Int
    public var minFreeDiskGB: Int
    public var slotWaitTimeoutSeconds: Int
    public var buildTimeoutSeconds: Int
    /// Warm checkouts per project in which autonomous changes are verified side by side.
    public var maxVerifySlots: Int
    /// Independent reviews of finished backlog changes at once; half of the worker slots is the other limit.
    public var maxConcurrentReviews: Int
    /// Warm git worktrees per project that interactive chats and plans take in turn; each keeps about 2.4 GB of build output.
    public var maxWarmWorktreeSlots: Int
    /// ISO 8601.
    public var updatedAt: String?
    public var updatedBy: String?

    private init(tier: HostHardwareTier, profile: HostResourceProfile) {
        self.profile = profile
        maxConcurrentAutonomousWorkers = tier.defaultWorkers; backlogGroomingConcurrency = tier.defaultGrooming
        maxHeavyJobs = tier.defaultHeavy; buildJobsPerTask = 0; fullAppBuildSlotWeight = tier.defaultAppBuildSlotWeight
        liveCpuBusyFactor = 0.75; maxBatchSize = tier.defaultBatchSize; trainDebounceSeconds = 15; maxPendingBranchReady = tier.defaultPendingBranchReady
        minFreeDiskGB = tier.defaultMinFreeDiskGB; slotWaitTimeoutSeconds = 600; buildTimeoutSeconds = 1200
        maxVerifySlots = tier.defaultVerifySlots; maxConcurrentReviews = tier.defaultConcurrentReviews
        maxWarmWorktreeSlots = tier.defaultWarmWorktreeSlots
        if profile == .macStudioLocalLLM {
            maxConcurrentAutonomousWorkers = 5; backlogGroomingConcurrency = 2; maxHeavyJobs = 2; buildJobsPerTask = 6; fullAppBuildSlotWeight = 2; maxBatchSize = 4
        }
    }

    /// The Mac whose defaults fill absent fields. Its presence also makes the decoding strict; the copy in `SavedState` is read
    /// without it, so that a profile of a newer build does not make the whole state unreadable.
    private static let hardwareKey = CodingUserInfoKey(rawValue: "HostResourceConfig.hardware")!

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let hardware = decoder.userInfo[Self.hardwareKey] as? HostHardwareProfile, name = try values.decodeIfPresent(String.self, forKey: .profile)
        let profile = name.flatMap(HostResourceProfile.init)
        if hardware != nil, let name, profile == nil {
            throw DecodingError.dataCorruptedError(forKey: .profile, in: values, debugDescription: "unknown profile \(name.prefix(40))")
        }
        self = Self(tier: hardware?.tier ?? .low, profile: profile ?? .auto)
        func read<Value: Decodable>(_ key: CodingKeys, _ value: inout Value) throws { value = try values.decodeIfPresent(Value.self, forKey: key) ?? value }
        try read(.schemaVersion, &schemaVersion)
        try read(.maxConcurrentAutonomousWorkers, &maxConcurrentAutonomousWorkers); try read(.backlogGroomingConcurrency, &backlogGroomingConcurrency)
        try read(.maxHeavyJobs, &maxHeavyJobs); try read(.buildJobsPerTask, &buildJobsPerTask); try read(.fullAppBuildSlotWeight, &fullAppBuildSlotWeight)
        try read(.liveCpuBusyFactor, &liveCpuBusyFactor); try read(.maxBatchSize, &maxBatchSize); try read(.trainDebounceSeconds, &trainDebounceSeconds)
        try read(.maxPendingBranchReady, &maxPendingBranchReady); try read(.minFreeDiskGB, &minFreeDiskGB)
        try read(.slotWaitTimeoutSeconds, &slotWaitTimeoutSeconds); try read(.buildTimeoutSeconds, &buildTimeoutSeconds)
        try read(.maxVerifySlots, &maxVerifySlots); try read(.maxConcurrentReviews, &maxConcurrentReviews)
        try read(.maxWarmWorktreeSlots, &maxWarmWorktreeSlots)
        updatedAt = try values.decodeIfPresent(String.self, forKey: .updatedAt); updatedBy = try values.decodeIfPresent(String.self, forKey: .updatedBy)
    }

    // MARK: Limits

    public static func defaults(for hardware: HostHardwareProfile, profile: String? = nil) -> HostResourceConfig {
        Self(tier: hardware.tier, profile: profile.flatMap(HostResourceProfile.init) ?? .auto).clamped(for: hardware)
    }

    public func clamped(for hardware: HostHardwareProfile) -> HostResourceConfig {
        func clamp(_ value: Int, _ range: ClosedRange<Int>) -> Int { min(max(value, range.lowerBound), range.upperBound) }
        let tier = hardware.tier
        var result = self
        result.maxConcurrentAutonomousWorkers = clamp(maxConcurrentAutonomousWorkers, 1...tier.maxWorkers)
        result.backlogGroomingConcurrency = clamp(backlogGroomingConcurrency, 1...tier.maxGrooming)
        result.maxHeavyJobs = clamp(maxHeavyJobs, 1...tier.maxHeavy(cores: hardware.cpuCores))
        result.buildJobsPerTask = buildJobsPerTask <= 0 ? 0 : clamp(buildJobsPerTask, 1...result.maxJobsPerHeavySlot(hardware))
        result.fullAppBuildSlotWeight = clamp(fullAppBuildSlotWeight, 1...result.maxHeavyJobs)
        result.liveCpuBusyFactor = liveCpuBusyFactor.isFinite ? min(max(liveCpuBusyFactor, 0.50), 0.95) : 0.75
        result.maxBatchSize = clamp(maxBatchSize, 1...6)
        result.trainDebounceSeconds = clamp(trainDebounceSeconds, 0...120)
        result.maxPendingBranchReady = clamp(maxPendingBranchReady, 1...12)
        result.minFreeDiskGB = clamp(minFreeDiskGB, 10...100)
        result.slotWaitTimeoutSeconds = clamp(slotWaitTimeoutSeconds, 60...1800)
        result.buildTimeoutSeconds = clamp(buildTimeoutSeconds, 120...3600)
        result.maxVerifySlots = clamp(maxVerifySlots, 1...tier.maxVerifySlots)
        result.maxConcurrentReviews = clamp(maxConcurrentReviews, 1...tier.maxConcurrentReviews)
        result.maxWarmWorktreeSlots = clamp(maxWarmWorktreeSlots, 1...tier.maxWarmWorktreeSlots)
        return result
    }

    private func maxJobsPerHeavySlot(_ hardware: HostHardwareProfile) -> Int {
        max(1, min(hardware.cpuCores, hardware.tier.maxTotalThreads(cores: hardware.cpuCores) / max(1, maxHeavyJobs)))
    }

    /// The slots that a task takes; a task heavier than the whole pool takes all of it instead of waiting forever.
    public func effectiveWeight(requested: Int) -> Int { min(max(1, requested), maxHeavyJobs) }

    /// Compiler jobs for a task of `weight` slots. `envOverride` is the caller's own `SWITCHBOARD_BUILD_JOBS`; it cannot pass the share of its slots.
    public func effectiveBuildJobs(weight: Int = 1, hardware: HostHardwareProfile, envOverride: Int? = nil) -> Int {
        let cores = hardware.cpuCores, perSlot = maxJobsPerHeavySlot(hardware), slots = effectiveWeight(requested: weight)
        if let envOverride, envOverride > 0 { return min(envOverride, cores, perSlot * slots) }
        let base = buildJobsPerTask > 0 ? buildJobsPerTask : max(1, min(cores, cores / max(1, maxHeavyJobs)))
        return weight <= 1 ? min(perSlot, base) : min(cores, hardware.tier.maxTotalThreads(cores: cores), base * slots)
    }

    /// The settings that differ, as `name old -> new`; who wrote the file and when does not count.
    public func changes(from old: HostResourceConfig) -> [String] {
        func fields(_ config: Self) -> [String: String] {
            Dictionary(uniqueKeysWithValues: Mirror(reflecting: config).children.compactMap { child in
                guard let label = child.label, !["updatedAt", "updatedBy"].contains(label) else { return nil }
                return (label, (child.value as? HostResourceProfile)?.rawValue ?? "\(child.value)")
            })
        }
        let before = fields(old)
        return fields(self).sorted { $0.key < $1.key }.compactMap { name, value in before[name] == value ? nil : "\(name) \(before[name] ?? "-") -> \(value)" }
    }

    // MARK: File

    private static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "lifecycle")
    private static func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    /// Every sandbox may write to the cache folder, so only a small regular file of this user counts.
    public static func readFile(at url: URL, hardware: HostHardwareProfile) -> HostResourceReadResult {
        let file = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { return errno == ENOENT ? .missing : .invalid(systemError().localizedDescription) }
        defer { close(file) }
        guard isOwnRegularFile(file) else { return .invalid("not a regular file of this user") }
        guard let data = contents(of: file), !data.isEmpty, data.count <= maximumFileBytes else { return .invalid("empty, unreadable or larger than \(maximumFileBytes) bytes") }
        let decoder = JSONDecoder()
        decoder.userInfo[hardwareKey] = hardware
        do {
            let config = try decoder.decode(Self.self, from: data)
            guard config.schemaVersion == currentSchemaVersion else { return .invalid("schemaVersion \(config.schemaVersion)") }
            return .loaded(config.clamped(for: hardware))
        } catch { return .invalid("not valid JSON of this schema") }
    }

    /// Replaces the file as a whole. `writeLockURL` puts writers of all processes in a row, so this may wait: never call it on the main thread.
    public static func writeFile(_ config: HostResourceConfig, at url: URL, writeLockURL: URL, hardware: HostHardwareProfile, updatedBy: String) throws {
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let lock = open(writeLockURL.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw systemError() }
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 { guard errno == EINTR else { throw systemError() } }

        var stored = config.clamped(for: hardware)
        stored.schemaVersion = currentSchemaVersion
        stored.updatedAt = Date().ISO8601Format(); stored.updatedBy = updatedBy
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(stored) + Data("\n".utf8)
        let temporary = folder.appendingPathComponent(".host-resources-\(UUID().uuidString).tmp").path
        let file = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw systemError() }
        do {
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            guard fsync(file) == 0 else { throw systemError() }
            try handle.close()
            let previous = readFile(at: url, hardware: hardware)
            guard rename(temporary, url.path) == 0 else { throw systemError() }
            let changes = if case .loaded(let old) = previous { stored.changes(from: old) } else { ["new file"] }
            if !changes.isEmpty { log.notice("Host resources written by \(updatedBy, privacy: .public): \(changes.joined(separator: ", "), privacy: .public)") }
        } catch {
            unlink(temporary)
            throw error
        }
    }

    static func isOwnRegularFile(_ file: Int32) -> Bool {
        var info = stat()
        return fstat(file, &info) == 0 && info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid()
    }
    /// At most one byte more than the limit, so a longer file is noticed without being read; nil after an error.
    static func contents(of file: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: maximumFileBytes + 1), length = 0
        while length < buffer.count {
            let count = buffer.withUnsafeMutableBytes { pread(file, $0.baseAddress! + length, $0.count - length, off_t(length)) }
            if count < 0 { if errno == EINTR { continue }; return nil }
            if count == 0 { break }
            length += count
        }
        return Data(buffer[..<length])
    }

    // MARK: Live state

    /// Free space of the volume that holds `url`, or will hold it: a folder that does not exist yet counts as its nearest
    /// existing ancestor. Nil when the volume cannot be read.
    public static func freeDiskGB(at url: URL) -> Int? {
        var folder = url.standardizedFileURL, info = statvfs()
        while statvfs(folder.path, &info) != 0 {
            guard errno == ENOENT || errno == ENOTDIR, folder.path != "/" else { return nil }
            folder.deleteLastPathComponent()
        }
        return Int(UInt64(info.f_bavail) * UInt64(info.f_frsize) / 1_073_741_824)
    }

    public static func currentMemoryPressure() -> HostMemoryPressure {
        var level: Int32 = 0, size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return .unknown }
        return switch level { case 1: .normal; case 2: .warn; case 4: .critical; default: .unknown }
    }

    /// The heavy slots in use. Only a shared lock is tried, so a look never takes a slot from a build.
    public static func probeHeavySlots(locksDirectory: URL) -> HeavySlotProbe {
        var occupied = 0, holders: [HeavySlotHolder] = []
        for name in (try? FileManager.default.contentsOfDirectory(atPath: locksDirectory.path))?.sorted() ?? [] where name.hasPrefix("heavy-slot-") && name.hasSuffix(".lock") {
            let file = open(locksDirectory.appendingPathComponent(name).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard file >= 0 else { continue }
            defer { close(file) }
            guard isOwnRegularFile(file) else { continue }
            if flock(file, LOCK_SH | LOCK_NB) == 0 { _ = flock(file, LOCK_UN); continue }
            guard errno == EWOULDBLOCK || errno == EAGAIN else { continue }
            occupied += 1
            if let holder = HeavySlotHolder.read(from: file) { holders.append(holder) }
        }
        return .init(occupiedSlots: occupied, holders: holders)
    }
}

/// What the owner of a lock file wrote into it.
public struct HeavySlotHolder: Codable, Sendable, Equatable {
    /// `SWITCHBOARD_BUILD_TOKEN` of every process of the build.
    public let token: String?
    public let pid: Int32?
    /// `kern.boottime` in seconds; tokens of an earlier start of this Mac name no process.
    public let bootTime: Int64?
    private enum CodingKeys: String, CodingKey { case token, pid, bootTime = "boot_time" }
    public init(token: String?, pid: Int32? = nil, bootTime: Int64? = nil) { self.token = token; self.pid = pid; self.bootTime = bootTime }
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        token = try values.decodeIfPresent(String.self, forKey: .token); pid = try values.decodeIfPresent(Int32.self, forKey: .pid)
        bootTime = try values.decodeIfPresent(Double.self, forKey: .bootTime).flatMap { Int64(exactly: $0.rounded(.down)) }
    }
    static func read(from file: Int32) -> HeavySlotHolder? {
        HostResourceConfig.contents(of: file).flatMap { $0.count <= HostResourceConfig.maximumFileBytes ? try? JSONDecoder().decode(Self.self, from: $0) : nil }
    }
}

public struct HeavySlotProbe: Sendable, Equatable {
    public let occupiedSlots: Int
    /// One for each occupied slot whose owner can be read; a build of weight 2 appears twice.
    public let holders: [HeavySlotHolder]
    public let activeTokens: Set<String>
    public init(occupiedSlots: Int = 0, holders: [HeavySlotHolder] = []) {
        self.occupiedSlots = occupiedSlots; self.holders = holders
        activeTokens = Set(holders.compactMap(\.token).filter { !$0.isEmpty })
    }
    public var holderPIDs: Set<Int32> { Set(holders.compactMap(\.pid)) }
}

// MARK: - Provider

/// The Mac as the app sees it. Tests inject `StaticHostResourceProvider`, so they read neither the real file nor the real hardware.
public protocol HostResourceProvider: Sendable {
    var cachesDirectory: URL { get }
    func hardwareProfile() -> HostHardwareProfile
    func loadConfig() -> HostResourceReadResult
    /// May wait for another writer.
    func saveConfig(_ config: HostResourceConfig, updatedBy: String) throws
    func probeHeavySlots() -> HeavySlotProbe
    func memoryPressure() -> HostMemoryPressure
}
extension HostResourceProvider {
    public var configURL: URL { cachesDirectory.appendingPathComponent("host-resources.json") }
    public var writeLockURL: URL { cachesDirectory.appendingPathComponent("host-resources.write.lock") }
    public var locksDirectory: URL { cachesDirectory.appendingPathComponent("locks", isDirectory: true) }
}

public struct LiveHostResourceProvider: HostResourceProvider {
    public let cachesDirectory: URL
    private let hardware: HostHardwareProfile
    public init(cachesDirectory: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Switchboard", isDirectory: true),
                hardware: HostHardwareProfile = .current()) {
        self.cachesDirectory = cachesDirectory; self.hardware = hardware
    }
    public func hardwareProfile() -> HostHardwareProfile { hardware }
    public func loadConfig() -> HostResourceReadResult { HostResourceConfig.readFile(at: configURL, hardware: hardware) }
    public func saveConfig(_ config: HostResourceConfig, updatedBy: String) throws {
        try HostResourceConfig.writeFile(config, at: configURL, writeLockURL: writeLockURL, hardware: hardware, updatedBy: updatedBy)
    }
    public func probeHeavySlots() -> HeavySlotProbe { HostResourceConfig.probeHeavySlots(locksDirectory: locksDirectory) }
    public func memoryPressure() -> HostMemoryPressure { HostResourceConfig.currentMemoryPressure() }
}

/// Fixed answers and a config in memory; by default the smallest Mac with nothing running.
public final class StaticHostResourceProvider: HostResourceProvider, @unchecked Sendable {
    private struct Values { var config: HostResourceReadResult; var probe: HeavySlotProbe; var pressure: HostMemoryPressure }
    private let lock = NSLock(), hardware: HostHardwareProfile
    private var values: Values
    /// Nothing is ever written there.
    public let cachesDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("static-host-resources", isDirectory: true)

    public init(hardware: HostHardwareProfile = .init(ramGB: 16, cpuCores: 8), config: HostResourceConfig? = nil,
                probe: HeavySlotProbe = .init(), pressure: HostMemoryPressure = .normal) {
        self.hardware = hardware
        values = .init(config: config.map { .loaded($0.clamped(for: hardware)) } ?? .missing, probe: probe, pressure: pressure)
    }
    public var probe: HeavySlotProbe { get { lock.withLock { values.probe } } set { lock.withLock { values.probe = newValue } } }
    public var pressure: HostMemoryPressure { get { lock.withLock { values.pressure } } set { lock.withLock { values.pressure = newValue } } }
    public func hardwareProfile() -> HostHardwareProfile { hardware }
    public func loadConfig() -> HostResourceReadResult { lock.withLock { values.config } }
    public func saveConfig(_ config: HostResourceConfig, updatedBy: String) throws {
        var config = config.clamped(for: hardware)
        config.updatedBy = updatedBy
        lock.withLock { values.config = .loaded(config) }
    }
    public func probeHeavySlots() -> HeavySlotProbe { probe }
    public func memoryPressure() -> HostMemoryPressure { pressure }
}
