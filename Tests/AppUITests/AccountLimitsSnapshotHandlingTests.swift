import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// The app's side of `get_account_limits` on the one Claude account of `CoordinatorAutomationFixture`.
@Suite(.serialized) @MainActor struct WorkspaceAccountLimitsSnapshotTests {
    private func stored(_ model: WorkspaceModel) throws -> AccountLimitsSnapshot.ConnectionEntry {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try #require(try decoder.decode(AccountLimitsSnapshot.self, from: Data(contentsOf: model.accountLimitsFile)).connections.first)
    }

    @Test func changesOfTheLimitsReachTheFile() async throws {
        let fixture = try await CoordinatorAutomationFixture(), model = fixture.model
        #expect(model.accountLimitsFile.path.hasPrefix(fixture.root.path))
        await fixture.setQuota(5)
        await model.refreshLimits(fixture.connection)
        try await fixture.eventually { (try? self.stored(model))?.stickyLow == true }
        let low = try stored(model)
        #expect(low.connected && low.providerKind == "claude" && low.buckets.first?.windows.first?.remainingPercent == 5)

        await fixture.agent.setFailConnect(true)
        await model.connect(fixture.connection)
        try await fixture.eventually { (try? self.stored(model))?.connected == false }
        // A reconnect may bring another account: nothing of the old one stays.
        try await fixture.eventually { (try? self.stored(model)).map { $0.buckets.isEmpty && !$0.stickyLow && $0.fetchedAt == nil } == true }
        await fixture.remove()
    }

    @Test func aHungAgentDoesNotHoldTheAnswerAndASecondRequestIsThrottled() async throws {
        let fixture = try await CoordinatorAutomationFixture(), model = fixture.model
        // The refresh of the connection must be over, or the quiet one would leave at once.
        try await fixture.eventually { !model.agentState(fixture.connection).refreshingLimits }
        var now = Date()
        model.coordinatorAutomation.clock = { now }
        model.coordinatorAutomation.limitsTimeout = .milliseconds(100)
        await fixture.agent.setLimitsDelay(.seconds(2))
        let start = ContinuousClock.now
        #expect(await model.refreshAccountLimits(agent: "codex") == .notConnected)
        #expect(await model.refreshAccountLimits(agent: "claude") == .timeout)
        #expect(ContinuousClock.now - start < .seconds(1.5))
        #expect(await model.refreshAccountLimits() == .throttled)

        // The late answer still arrives.
        let late = now.addingTimeInterval(-30)
        await fixture.agent.setLimits(.init(buckets: [], ordinaryUsageAllowed: true, fetchedAt: late))
        await fixture.agent.setLimitsDelay(nil)
        try await fixture.eventually { model.agentState(fixture.connection).limits?.fetchedAt == late }
        model.coordinatorAutomation.limitsTimeout = .seconds(5)
        now += AccountLimitsSharing.throttle
        await fixture.agent.setLimits(.init(buckets: [], ordinaryUsageAllowed: true, fetchedAt: now))
        #expect(await model.refreshAccountLimits() == .refreshed)
        now += AccountLimitsSharing.throttle
        #expect(await model.refreshAccountLimits() == .notUpdated)
        await fixture.remove()
    }

    @Test func aRequestInTheFolderGetsTheFreshFileAndAnAnswer() async throws {
        let fixture = try await CoordinatorAutomationFixture(), model = fixture.model
        try await fixture.eventually { !model.agentState(fixture.connection).refreshingLimits }
        model.startAccountLimitsRefreshWatcher()
        defer { model.accountLimitsSharing.stop() }
        let folder = model.accountLimitsRefreshDirectory
        #expect((try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        let window = LimitWindow(id: "w", remainingPercent: 33, durationMinutes: 300, resetsAt: nil)
        await fixture.agent.setLimits(.init(buckets: [.init(id: "all", name: "All", windows: [window])], ordinaryUsageAllowed: nil, fetchedAt: Date()))
        try JSONEncoder().encode(AccountLimitsRefreshRequest(id: "r1", expiresAt: Date().timeIntervalSince1970 + 60))
            .write(to: folder.appendingPathComponent("r1.request.json"), options: .atomic)
        let answer = folder.appendingPathComponent("r1.response.json")
        try await fixture.eventually { FileManager.default.fileExists(atPath: answer.path) }
        #expect(try JSONDecoder().decode(AccountLimitsRefreshReply.self, from: Data(contentsOf: answer)).status == .refreshed)
        #expect(try stored(model).buckets.first?.windows.first?.remainingPercent == 33)
        await fixture.remove()
    }
}
