import AgentContract
import Foundation
import Testing
@testable import AppCore

/// `#expect` cannot call a mutating method of a value.
private final class Budget {
    var value = AutonomyTriageBudget()
    func consume(_ fingerprint: String, now: Date) -> Bool { value.consume(fingerprint, now: now) }
    func nextAllowed(_ fingerprint: String, now: Date) -> Date { value.nextAllowed(fingerprint, now: now) }
}

@Suite struct AutonomyQuotaRouterTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let antigravity = AgentConnectionID(agent: .antigravity, id: UUID()), codex = AgentConnectionID.originalCodex, claude = AgentConnectionID.appClaude
    private func candidate(_ connection: AgentConnectionID, _ quota: CoordinatorQuotaFloor.Decision = .allowed) -> AutonomyQuotaRouter.Candidate {
        .init(connection: connection, model: "model-" + connection.agent.rawValue, quota: quota)
    }

    @Test func claudeThenAntigravityThenCodexUnlessTheUserReorders() {
        let all = [candidate(claude), candidate(codex), candidate(antigravity)]
        #expect(AutonomyQuotaRouter.select(all).map(\.connection) == [claude, antigravity, codex])
        #expect(AutonomyQuotaRouter.select(all, order: AutonomyQuotaRouter.order(["codex"])).map(\.connection) == [codex, claude, antigravity])
        #expect(AutonomyQuotaRouter.order(nil) == [.claudeCode, .antigravity, .codex])
        #expect(AutonomyQuotaRouter.order(["antigravity", "codex", "claude-code"]) == [.antigravity, .codex, .claudeCode], "A saved order stays")
        #expect(AutonomyQuotaRouter.order(["codex", "codex", "from-newer-build"]) == [.codex, .claudeCode, .antigravity])
    }

    @Test func aProviderBelowTheFloorOrWithUnknownLimitsIsSkipped() {
        let limits = { (remaining: Int) in
            AccountLimits(buckets: [.init(id: "all", name: "All", windows: [.init(id: "w", remainingPercent: remaining, durationMinutes: 300, resetsAt: self.now.addingTimeInterval(60))])],
                          ordinaryUsageAllowed: nil, fetchedAt: self.now)
        }
        func quota(_ remaining: Int) -> CoordinatorQuotaFloor.Decision { CoordinatorQuotaFloor.evaluate(limits(remaining), provider: .claude, model: "m", now: now) }
        #expect(AutonomyQuotaRouter.select([candidate(antigravity, quota(9)), candidate(codex, .unknown), candidate(claude, quota(10))]).map(\.connection) == [claude])
        #expect(AutonomyQuotaRouter.select([candidate(antigravity, quota(9)), candidate(codex, .unknown)]).isEmpty)
        #expect(AutonomyQuotaRouter.select([candidate(antigravity, .unknown), candidate(codex, quota(9)), candidate(claude)], allowUnknown: true).map(\.connection) == [claude, antigravity])
    }

    @Test func anIndependentCheckLeavesOutTheWorkersConnection() {
        #expect(AutonomyQuotaRouter.select([candidate(antigravity), candidate(codex)], excluding: antigravity).map(\.connection) == [codex])
        #expect(AutonomyQuotaRouter.select([candidate(antigravity)], excluding: antigravity).isEmpty)
    }

    @Test func theModelIsAlwaysNamed() {
        #expect(AutonomyQuotaRouter.pin(["gemini-4-neon", "gemini-helium"], offered: ["gemini-helium", "gemini-4-carbon"]) == "gemini-helium")
        #expect(AutonomyQuotaRouter.pin(["gemini-4-neon"], offered: []) == "gemini-4-neon")
        #expect(AutonomyQuotaRouter.pin(["gemini-4-neon"], offered: ["other"]) == nil && AutonomyQuotaRouter.pin([], offered: []) == nil)
        #expect(AutonomyQuotaRouter.select([.init(connection: codex, model: "", quota: .allowed)]).isEmpty)
    }

    @Test func sixAnHourAndTwentyFourADay() {
        let budget = Budget()
        for index in 0..<6 { #expect(budget.consume("a\(index)", now: now.addingTimeInterval(Double(index)))) }
        let full = now.addingTimeInterval(10)
        #expect(!budget.consume("next", now: full) && budget.nextAllowed("next", now: full) == now.addingTimeInterval(3600))
        for hour in 1..<4 { for index in 0..<6 { #expect(budget.consume("\(hour)-\(index)", now: now.addingTimeInterval(Double(hour) * 3700 + Double(index)))) } }
        let spent = now.addingTimeInterval(5 * 3700)
        #expect(!budget.consume("next", now: spent) && budget.nextAllowed("next", now: spent) == now.addingTimeInterval(86_400))
        #expect(budget.consume("next", now: now.addingTimeInterval(86_400)))
    }

    @Test func theSameProblemWaitsLongerEachTime() throws {
        let budget = Budget()
        var at = now
        for pause in [1800.0, 3600, 7200, 14_400, 28_800, 57_600, 86_400, 86_400] {
            #expect(budget.consume("same", now: at))
            #expect(budget.nextAllowed("same", now: at) == at.addingTimeInterval(pause) && budget.nextAllowed("other", now: at) == at)
            #expect(!budget.consume("same", now: at.addingTimeInterval(pause - 1)))
            at += pause
        }
        budget.value = try JSONDecoder().decode(AutonomyTriageBudget.self, from: JSONEncoder().encode(budget.value))
        #expect(budget.nextAllowed("same", now: at.addingTimeInterval(-1)) == at)
        // After a quiet week the problem is new again.
        let later = at.addingTimeInterval(AutonomyTriageBudget.memory)
        #expect(budget.consume("same", now: later) && budget.nextAllowed("same", now: later) == later.addingTimeInterval(1800))
    }
}
