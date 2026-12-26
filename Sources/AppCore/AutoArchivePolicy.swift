import Foundation

/// Inactivity delay before a chat becomes eligible for auto-archiving; the raw value is in minutes.
public enum AutoArchiveTimeout: Int, Codable, CaseIterable, Hashable, Sendable {
    case twentyMinutes = 20
    case oneHour = 60
    case fourHours = 240
    case oneDay = 1440
    case threeDays = 4320

    public static let defaultTimeout: AutoArchiveTimeout = .twentyMinutes

    /// `SavedState.autoArchiveTimeoutHours` of builds that stored whole hours.
    public init?(legacyHours: Int) {
        switch legacyHours {
        case 1: self = .oneHour
        case 4: self = .fourHours
        case 24: self = .oneDay
        case 72: self = .threeDays
        default: return nil
        }
    }

    /// Nil for a timeout older builds do not know.
    public var legacyHours: Int? { self == .twentyMinutes ? nil : rawValue / 60 }

    public var interval: TimeInterval { TimeInterval(rawValue * 60) }

    public func title(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .twentyMinutes: L10n.text("20 мин", "20m", language: language)
        case .oneHour: L10n.text("1 ч", "1h", language: language)
        case .fourHours: L10n.text("4 ч", "4h", language: language)
        case .oneDay: L10n.text("24 ч", "24h", language: language)
        case .threeDays: L10n.text("3 дн", "3d", language: language)
        }
    }
}

extension SavedState {
    /// Moves the former 1-hour default to 20 minutes once. Longer timeouts and later explicit choices stay as they are.
    @discardableResult public mutating func applyAutoArchive20MinDefault() -> Bool {
        guard autoArchive20MinDefaultApplied != true else { return false }
        if autoArchiveTimeoutMinutes == nil, autoArchiveTimeoutHours == nil || autoArchiveTimeoutHours == 1 {
            autoArchiveTimeoutMinutes = AutoArchiveTimeout.twentyMinutes.rawValue
            autoArchiveTimeoutHours = nil
        }
        autoArchive20MinDefaultApplied = true
        return true
    }
}
