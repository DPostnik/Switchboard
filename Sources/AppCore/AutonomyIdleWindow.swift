import Foundation

/// When the app may restart itself for its own fix. At night (01:00-08:00 local time) as soon as no work blocks a restart;
/// during the day also only after the user has been away for a while.
public struct AutonomyIdleWindow: Sendable {
    public static let nightHours = 1..<8
    public static let daytimeIdle: TimeInterval = 600
    /// How long the user must be away (Mac system idle, Switchboard UI, and Web heartbeat) before idle chat takeover may act.
    public static let chatTakeoverIdle: TimeInterval = 300

    public let calendar: Calendar
    public init(calendar: Calendar = .current) { self.calendar = calendar }

    public func isNight(_ now: Date) -> Bool { Self.nightHours.contains(calendar.component(.hour, from: now)) }
    public func isOpen(now: Date = Date(), lastActivityAt: Date, readyForRestart: Bool) -> Bool {
        readyForRestart && (isNight(now) || now.timeIntervalSince(lastActivityAt) >= Self.daytimeIdle)
    }
    /// True when the user has been inactive for at least `chatTakeoverIdle` (5 min), day or night.
    public func isChatTakeoverOpen(now: Date = Date(), lastActivityAt: Date) -> Bool {
        now.timeIntervalSince(lastActivityAt) >= Self.chatTakeoverIdle
    }
}
