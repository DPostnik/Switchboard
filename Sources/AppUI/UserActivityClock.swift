import AppKit
import AppCore
import CoreGraphics

/// The last time the user did something in the app, on this Mac (via `CGEventSource` system idle), or from the phone and web
/// clients (commands and 30s focus/typing heartbeats). The launch counts as activity, so a fresh start never looks like a long absence.
@MainActor
final class UserActivityClock {
    /// Events arrive many times a second; a shorter step changes nothing for a wait of minutes.
    static let step: TimeInterval = 5

    private(set) var lastActivityAt: Date
    private let now: () -> Date
    private let systemIdleSeconds: () -> TimeInterval?
    private var monitor: Any?

    init(now: @escaping () -> Date = Date.init, systemIdleSeconds: @escaping () -> TimeInterval? = UserActivityClock.macOSSystemIdleSeconds) {
        self.now = now
        self.systemIdleSeconds = systemIdleSeconds
        lastActivityAt = now()
    }

    nonisolated static func macOSSystemIdleSeconds() -> TimeInterval? {
        guard let anyEvent = CGEventType(rawValue: ~0) else { return nil }
        let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEvent)
        guard seconds.isFinite, seconds >= 0, seconds < 1e12 else { return nil }
        return seconds
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved]) { [weak self] event in
            MainActor.assumeIsolated { self?.recordLocalActivity() }
            return event
        }
    }
    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
    /// User activity in any Switchboard window (including typing in audit chats); never called by system writes.
    func recordLocalActivity() { record(now()) }
    /// A remote clock may run ahead; a time in the future counts as now.
    func recordRemoteActivity(at date: Date) { record(min(date, now())) }
    /// Focus or typing heartbeat from a Web/mobile client.
    func recordRemoteHeartbeat(at date: Date) { recordRemoteActivity(at: date) }

    /// Combines Switchboard UI + remote activity with macOS system idle (`CGEventSource`).
    func effectiveLastActivityAt(at reference: Date? = nil) -> Date {
        let current = reference ?? now()
        guard let idle = systemIdleSeconds(), idle.isFinite, idle >= 0 else { return lastActivityAt }
        let systemActivity = current.addingTimeInterval(-idle)
        return max(lastActivityAt, min(systemActivity, current))
    }

    /// Something by the user within `idleThreshold`, in the app, on this Mac or on a web client.
    func isUserPresent(at reference: Date? = nil, idleThreshold: TimeInterval = AutonomyIdleWindow.daytimeIdle) -> Bool {
        let current = reference ?? now()
        return current.timeIntervalSince(effectiveLastActivityAt(at: current)) < idleThreshold
    }

    /// Jitter-free anchor for `CoordinatorDeliveryGuard` compare-and-send: returns `lastActivityAt` while system idle stays at or above
    /// `threshold`, and jumps to the fresh system activity timestamp as soon as macOS reports input within `threshold`.
    func deliveryGuardActivityAt(at reference: Date? = nil, threshold: TimeInterval = AutonomyIdleWindow.chatTakeoverIdle) -> Date {
        let current = reference ?? now()
        if let idle = systemIdleSeconds(), idle.isFinite, idle >= 0, idle < threshold {
            return max(lastActivityAt, min(current.addingTimeInterval(-idle), current))
        }
        return lastActivityAt
    }

    private func record(_ date: Date) {
        guard date.timeIntervalSince(lastActivityAt) >= Self.step else { return }
        lastActivityAt = date
    }
}
