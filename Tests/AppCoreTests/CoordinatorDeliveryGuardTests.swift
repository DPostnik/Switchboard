import Foundation
import Testing
@testable import AppCore

struct CoordinatorDeliveryGuardTests {
    private typealias Guard = CoordinatorDeliveryGuard
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var expected: Guard.Expectation { .init(lastTurnID: "t1", userActivityAt: now.addingTimeInterval(-3600)) }

    private func decide(scope: Guard.Scope = .coordinatorAndPlans, _ change: (inout Guard.ChatFacts) -> Void = { _ in }) -> Guard.Decision {
        var chat = Guard.ChatFacts(current: expected)
        chat.isCoordinatorOrPlanWork = true
        change(&chat)
        return Guard.decide(chat, expected: expected, scope: scope, now: now)
    }

    @Test func aQuietChatInScopeGetsTheMessage() {
        #expect(decide() == .allow)
        #expect(decide { $0.isCoordinatorOrPlanWork = false; $0.isInAutonomousProject = true } == .blocked(.outOfScope))
        #expect(decide(scope: .allAutonomousProjects) { $0.isCoordinatorOrPlanWork = false; $0.isInAutonomousProject = true } == .allow)
        #expect(decide(scope: .allAutonomousProjects) { $0.isCoordinatorOrPlanWork = false } == .blocked(.outOfScope))
    }

    @Test func theUsersCardChoiceAndFreshDraftBlock() {
        #expect(decide { $0.hasBlockingCard = true } == .blocked(.blockingCard))
        #expect(decide { $0.isOptedOut = true } == .blocked(.optedOut))
        for (age, decision) in [(0.0, Guard.Decision.blocked(.freshDraft)), (1799, .blocked(.freshDraft)), (1800, .allow), (86_400, .allow)] {
            #expect(decide { $0.draftUpdatedAt = now.addingTimeInterval(-age) } == decision, "\(age)")
        }
    }

    @Test func aChatThatMovedOnDefersTheMessage() {
        #expect(decide { $0.current.lastTurnID = "t2" } == .deferred(.turnChanged))
        #expect(decide { $0.current.lastTurnID = nil } == .deferred(.turnChanged))
        #expect(decide { $0.current.userActivityAt = now } == .deferred(.userActive))
        #expect(decide { $0.current.userActivityAt = nil } == .deferred(.userActive))
        // What the user must answer counts before what changed.
        #expect(decide { $0.hasBlockingCard = true; $0.current.lastTurnID = "t2" } == .blocked(.blockingCard))
    }

    @Test func theOptOutIsOptionalInAStoredChat() throws {
        var chat = Chat(id: "c", projectID: UUID(), title: "T", model: "m")
        #expect(!chat.isCoordinatorTakeoverOptedOut)
        #expect(try !JSONDecoder().decode(Chat.self, from: JSONEncoder().encode(chat)).isCoordinatorTakeoverOptedOut)
        chat.coordinatorTakeoverOptOut = true
        #expect(try JSONDecoder().decode(Chat.self, from: JSONEncoder().encode(chat)).isCoordinatorTakeoverOptedOut)
    }
}
