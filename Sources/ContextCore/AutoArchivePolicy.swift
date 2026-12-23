import Foundation

/// Inactivity delay before a chat becomes eligible for hourly auto-archiving.
public enum AutoArchiveTimeout: Int, Codable, CaseIterable, Hashable, Sendable {
    case oneHour = 1
    case fourHours = 4
    case oneDay = 24
    case threeDays = 72

    public var interval: TimeInterval { TimeInterval(rawValue * 3600) }

    public func title(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .oneHour: L10n.text("1 ч", "1h", language: language)
        case .fourHours: L10n.text("4 ч", "4h", language: language)
        case .oneDay: L10n.text("24 ч", "24h", language: language)
        case .threeDays: L10n.text("3 дн", "3d", language: language)
        }
    }
}

/// Stored by builds before `TurnCheck`; `Chat.currentTurnCheck` reads it as a check that waits for the user.
public struct AutoArchiveHold: Codable, Hashable, Sendable {
    public var checkedUpdatedAt: Date
    public var reason: String

    public init(checkedUpdatedAt: Date, reason: String) {
        self.checkedUpdatedAt = checkedUpdatedAt
        self.reason = reason
    }
}
