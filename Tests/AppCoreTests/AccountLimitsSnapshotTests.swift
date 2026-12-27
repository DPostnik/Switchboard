import AgentContract
@testable import AppCore
import Foundation
import Testing

@Suite struct AccountLimitsSnapshotTests {
    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    private func folder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("limits-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func mode(_ url: URL) throws -> Int? {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue
    }
    private func entry(_ connection: AgentConnectionID = .appClaude) -> AccountLimitsSnapshot.ConnectionEntry {
        let limits = AccountLimits(buckets: [.init(id: "all", name: "All models", windows: [
            .init(id: "5h", remainingPercent: 42, durationMinutes: 300, resetsAt: now.addingTimeInterval(600))])],
            ordinaryUsageAllowed: true, fetchedAt: now)
        return .init(connection, connected: true, limits: limits, stickyLows: [
            .init(bucketID: "all", bucketName: "All models", window: "week", remainingPercent: 5, resetsAt: now.addingTimeInterval(60)),
            .init(bucketID: "all", bucketName: "All models", window: "old", remainingPercent: 1, resetsAt: now.addingTimeInterval(-60))], now: now)
    }

    @Test func fileIsOwnerOnlyReplacedAtomicallyAndHoldsOnlyTheAgreedKeys() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent(AccountLimitsSnapshot.fileName)
        // An older copy with wide permissions must not keep them.
        try Data("{}".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        let failure: (any Error)? = await withCheckedContinuation { continuation in
            AccountLimitsSnapshot.enqueueWrite(.init(generatedAt: now, connections: [entry()]), to: file) { continuation.resume(returning: $0) }
        }
        #expect(failure == nil)
        #expect(try mode(file) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == [AccountLimitsSnapshot.fileName])

        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(Set(json.keys) == ["version", "generated_at", "autonomy_quota_floor_percent", "connections"])
        #expect(json["version"] as? Int == 1 && json["autonomy_quota_floor_percent"] as? Int == CoordinatorQuotaFloor.minimumRemainingPercent)
        let connection = try #require((json["connections"] as? [[String: Any]])?.first)
        #expect(Set(connection.keys) == ["connection_id", "provider_kind", "connected", "used_by_autonomy", "fetched_at", "sticky_low",
                                         "sticky_low_windows", "ordinary_usage_allowed", "buckets"])
        #expect(connection["provider_kind"] as? String == "claude" && connection["sticky_low"] as? Bool == true)
        // The window whose reset passed is gone.
        #expect((connection["sticky_low_windows"] as? [[String: Any]])?.map { $0["window"] as? String } == ["week"])
        let window = try #require(((connection["buckets"] as? [[String: Any]])?.first?["windows"] as? [[String: Any]])?.first)
        #expect(Set(window.keys) == ["id", "remaining_percent", "duration_minutes", "resets_at"])
    }

    @Test func providerKindsAreTheNamesTheToolFiltersBy() {
        #expect(AutonomyQuotaRouter.defaultOrder.map(AccountLimitsSnapshot.providerKind) == ["antigravity", "codex", "claude"])
        let other = AccountLimitsSnapshot.ConnectionEntry(.init(agent: AgentID(rawValue: "gemini"), id: UUID()), connected: false, limits: nil, stickyLows: [], now: now)
        #expect(other.providerKind == "gemini" && !other.usedByAutonomy && !other.stickyLow && other.fetchedAt == nil && other.buckets.isEmpty)
        #expect(entry().usedByAutonomy)
    }

    @Test func inboxTakesEachValidRequestOnceAndAnswersOwnerOnly() throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        func put(_ request: AccountLimitsRefreshRequest, name: String? = nil) throws {
            try JSONEncoder().encode(request).write(to: root.appendingPathComponent((name ?? request.id) + ".request.json"))
        }
        let later = now.timeIntervalSince1970 + 6
        try put(.init(id: "good", agent: "codex", expiresAt: later))
        try put(.init(id: "expired", expiresAt: later - 7))
        try put(.init(id: "other", expiresAt: later), name: "renamed")
        var future = AccountLimitsRefreshRequest(id: "future", expiresAt: later)
        future.version = 2
        try put(future)
        try Data(repeating: 32, count: AccountLimitsRefreshRequest.maximumFileBytes + 1).write(to: root.appendingPathComponent("big.request.json"))
        let target = root.appendingPathComponent("target")
        try JSONEncoder().encode(AccountLimitsRefreshRequest(id: "link", expiresAt: later)).write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("link.request.json"), withDestinationURL: target)

        #expect(AccountLimitsRefreshInbox.take(directory: root, now: now).map(\.id) == ["good"])
        #expect(AccountLimitsRefreshInbox.take(directory: root, now: now).isEmpty)

        try AccountLimitsRefreshInbox.answer(.init(id: "good", status: .notUpdated), directory: root)
        let reply = root.appendingPathComponent("good.response.json")
        #expect(try mode(reply) == 0o600)
        #expect(try String(contentsOf: reply, encoding: .utf8).contains(#""status":"not_updated""#))
        #expect(throws: (any Error).self) { try AccountLimitsRefreshInbox.answer(.init(id: "../x", status: .refreshed), directory: root) }

        _ = AccountLimitsRefreshInbox.take(directory: root, now: Date().addingTimeInterval(AccountLimitsRefreshInbox.replyRetention + 60))
        #expect(!FileManager.default.fileExists(atPath: reply.path))
    }
}
