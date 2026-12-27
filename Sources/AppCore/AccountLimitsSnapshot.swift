import AgentContract
import Foundation

/// The limits of every registered connection for `get_account_limits` (`ChatDirectoryRuntime/limits.py`). A file of its own:
/// only chats with `--app-state` get the tool, while every chat reads `chat-directory.json`.
/// It never holds an email, an account label, an account ID or a token.
public struct AccountLimitsSnapshot: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let fileName = "account-limits.json"

    public struct Window: Codable, Equatable, Sendable {
        public var id: String
        public var remainingPercent: Int?
        public var durationMinutes: Int?
        public var resetsAt: Date?
        enum CodingKeys: String, CodingKey {
            case id, remainingPercent = "remaining_percent", durationMinutes = "duration_minutes", resetsAt = "resets_at"
        }
    }
    public struct Bucket: Codable, Equatable, Sendable {
        public var id: String
        public var name: String
        public var windows: [Window]
    }
    /// A window that was below the floor when it was last seen (`CoordinatorStickyLow`).
    public struct StickyWindow: Codable, Equatable, Sendable {
        public var bucketID: String
        public var bucketName: String
        public var window: String
        public var remainingPercent: Int
        public var resetsAt: Date?
        enum CodingKeys: String, CodingKey {
            case bucketID = "bucket_id", bucketName = "bucket_name", window, remainingPercent = "remaining_percent", resetsAt = "resets_at"
        }
    }
    public struct ConnectionEntry: Codable, Equatable, Sendable {
        /// The app's own ID of the connection, not an account ID.
        public var connectionID: String
        public var providerKind: String
        /// Connected and signed in.
        public var connected: Bool
        public var usedByAutonomy: Bool
        public var fetchedAt: Date?
        public var stickyLow: Bool
        public var stickyLowWindows: [StickyWindow]
        public var ordinaryUsageAllowed: Bool?
        public var buckets: [Bucket]
        enum CodingKeys: String, CodingKey {
            case connectionID = "connection_id", providerKind = "provider_kind", connected, usedByAutonomy = "used_by_autonomy", fetchedAt = "fetched_at"
            case stickyLow = "sticky_low", stickyLowWindows = "sticky_low_windows", ordinaryUsageAllowed = "ordinary_usage_allowed", buckets
        }

        public init(_ connection: AgentConnectionID, connected: Bool, limits: AccountLimits?, stickyLows: [CoordinatorStickyLow], now: Date) {
            let lows = stickyLows.filter { $0.isActive(now: now) }
            connectionID = connection.id.uuidString
            providerKind = AccountLimitsSnapshot.providerKind(connection.agent)
            self.connected = connected
            usedByAutonomy = AutonomyQuotaRouter.defaultOrder.contains(connection.agent)
            fetchedAt = limits?.fetchedAt
            stickyLow = !lows.isEmpty
            stickyLowWindows = lows.map {
                .init(bucketID: $0.bucketID, bucketName: $0.bucketName, window: $0.window, remainingPercent: $0.remainingPercent, resetsAt: $0.resetsAt)
            }
            ordinaryUsageAllowed = limits?.ordinaryUsageAllowed
            buckets = (limits?.buckets ?? []).map { bucket in
                .init(id: bucket.id, name: bucket.name, windows: bucket.windows.map {
                    .init(id: $0.id, remainingPercent: $0.remainingPercent, durationMinutes: $0.durationMinutes, resetsAt: $0.resetsAt)
                })
            }
        }
    }

    public var version = currentVersion
    public var generatedAt: Date
    public var autonomyQuotaFloorPercent = CoordinatorQuotaFloor.minimumRemainingPercent
    public var connections: [ConnectionEntry]
    enum CodingKeys: String, CodingKey {
        case version, generatedAt = "generated_at", autonomyQuotaFloorPercent = "autonomy_quota_floor_percent", connections
    }

    public init(generatedAt: Date, connections: [ConnectionEntry]) { self.generatedAt = generatedAt; self.connections = connections }

    /// `claude`, `codex` or `antigravity`, the names the tool filters by; any other agent keeps its own ID.
    public static func providerKind(_ agent: AgentID) -> String { agent == .claudeCode ? "claude" : agent.rawValue }

    private static let queue = DispatchQueue(label: AppIdentity.bundleID + ".account-limits", qos: .utility)
    /// Writes off the main thread, in the order of the calls; `done` runs after the write.
    public static func enqueueWrite(_ snapshot: Self, to url: URL, done: @escaping @Sendable ((any Error)?) -> Void) {
        queue.async {
            do { try ChatDirectory.writeOwnerOnly(snapshot, to: url); done(nil) } catch { done(error) }
        }
    }
}

/// One `get_account_limits` call with `refresh: true`.
public struct AccountLimitsRefreshRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maximumFileBytes = 4096
    public var version = currentVersion
    public var id: String
    /// `AccountLimitsSnapshot.providerKind`; nil means every connection.
    public var agent: String?
    /// Unix time after which the tool no longer waits for the answer.
    public var expiresAt: Double
    public init(id: String, agent: String? = nil, expiresAt: Double) { self.id = id; self.agent = agent; self.expiresAt = expiresAt }
}

public struct AccountLimitsRefreshReply: Codable, Equatable, Sendable {
    /// `limits.py` knows the same values.
    public enum Status: String, Codable, Sendable {
        case refreshed
        /// Asked less than a minute ago.
        case throttled
        /// At least one agent did not answer in time; a later answer still updates the snapshot.
        case timeout
        /// The agents answered without new limits.
        case notUpdated = "not_updated"
        /// No connected and signed-in agent matches.
        case notConnected = "not_connected"
    }
    public var version = AccountLimitsRefreshRequest.currentVersion
    public var id: String
    public var status: Status
    public init(id: String, status: Status) { self.id = id; self.status = status }
}

/// Owner-only folder with the refresh requests and the app's answers, outside every agent sandbox.
public enum AccountLimitsRefreshInbox {
    public static let directoryName = "account-limits-refresh"
    static let requestSuffix = ".request.json", replySuffix = ".response.json"
    /// The tool removes the answer it reads; an answer nobody waited for goes after this time.
    static let replyRetention: TimeInterval = 3600

    /// Takes the waiting requests. Each file is removed before its request is acted on, so a request never runs twice.
    public static func take(directory: URL, now: Date = Date(), manager: FileManager = .default) -> [AccountLimitsRefreshRequest] {
        Perf.recordMainThreadIO("AccountLimitsRefreshInbox.take")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return [] }
        var requests: [AccountLimitsRefreshRequest] = []
        for file in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let name = file.lastPathComponent
            if name.hasSuffix(replySuffix) {
                if now.timeIntervalSince(values.contentModificationDate ?? now) > replyRetention { try? manager.removeItem(at: file) }
                continue
            }
            guard name.hasSuffix(requestSuffix) else { continue }
            let data = (values.fileSize ?? .max) <= AccountLimitsRefreshRequest.maximumFileBytes ? try? Data(contentsOf: file) : nil
            guard (try? manager.removeItem(at: file)) != nil, let data,
                  let request = try? JSONDecoder().decode(AccountLimitsRefreshRequest.self, from: data),
                  request.version == AccountLimitsRefreshRequest.currentVersion, HandoffProposalInbox.isValidID(request.id),
                  name == request.id + requestSuffix, request.expiresAt > now.timeIntervalSince1970 else { continue }
            requests.append(request)
        }
        return requests
    }

    public static func answer(_ reply: AccountLimitsRefreshReply, directory: URL) throws {
        guard HandoffProposalInbox.isValidID(reply.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        try ChatDirectory.writeOwnerOnly(reply, to: directory.appendingPathComponent(reply.id + replySuffix))
    }
}
