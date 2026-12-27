import Foundation

/// The last check before the app writes in a chat on its own, for the coordinator's wake-ups and its answers while the user is
/// away. It is asked twice: before the text is chosen, and again right before the send with what was expected at the first look.
public enum CoordinatorDeliveryGuard {
    /// A draft this fresh means that the user is writing the answer; an older one was left behind and holds nothing.
    public static let draftFreshness: TimeInterval = 30 * 60

    public enum Scope: String, Codable, Hashable, Sendable, CaseIterable, UnknownTolerantEnum {
        /// Chats that the coordinator started, and the steps of plans.
        case coordinatorAndPlans
        /// Every chat of a project where the app may work without the user.
        case allAutonomousProjects
        public static var unknownFallback: Self { .coordinatorAndPlans }

        func covers(_ chat: ChatFacts) -> Bool {
            chat.isCoordinatorOrPlanWork || self == .allAutonomousProjects && chat.isInAutonomousProject
        }
    }

    /// What the decision to write was based on. A change of either means that the chat has gone on.
    public struct Expectation: Equatable, Sendable {
        public var lastTurnID: String?
        public var userActivityAt: Date?
        public init(lastTurnID: String?, userActivityAt: Date?) { self.lastTurnID = lastTurnID; self.userActivityAt = userActivityAt }
    }

    /// The chat as it is now.
    public struct ChatFacts: Equatable, Sendable {
        /// An approval, a form, a settings proposal or a browser tab waits for the user (`chatHasBlockingCard`).
        public var hasBlockingCard = false
        /// `Chat.coordinatorTakeoverOptOut`.
        public var isOptedOut = false
        public var isCoordinatorOrPlanWork = false
        public var isInAutonomousProject = false
        /// When the unsent text was last changed; nil without one.
        public var draftUpdatedAt: Date?
        public var current: Expectation
        public init(current: Expectation) { self.current = current }
    }

    public enum Reason: String, Equatable, Sendable, CaseIterable { case blockingCard, optedOut, outOfScope, freshDraft, turnChanged, userActive }
    public enum Decision: Equatable, Sendable {
        case allow
        /// Nothing may be sent for this turn as things stand.
        case blocked(Reason)
        /// The chat moved on while the answer was prepared: this answer is dropped, and the chat may be looked at again later.
        case deferred(Reason)
    }

    public static func decide(_ chat: ChatFacts, expected: Expectation, scope: Scope, now: Date) -> Decision {
        if chat.hasBlockingCard { return .blocked(.blockingCard) }
        if chat.isOptedOut { return .blocked(.optedOut) }
        guard scope.covers(chat) else { return .blocked(.outOfScope) }
        if let draft = chat.draftUpdatedAt, now.timeIntervalSince(draft) < draftFreshness { return .blocked(.freshDraft) }
        guard chat.current.lastTurnID == expected.lastTurnID else { return .deferred(.turnChanged) }
        guard chat.current.userActivityAt == expected.userActivityAt else { return .deferred(.userActive) }
        return .allow
    }
}
