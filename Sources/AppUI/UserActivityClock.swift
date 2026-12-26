import AppKit

/// The last time the user did something in the app, on this Mac or from the phone and web clients. The launch counts as
/// activity, so a fresh start never looks like a long absence.
@MainActor
final class UserActivityClock {
    /// Events arrive many times a second; a shorter step changes nothing for a wait of minutes.
    static let step: TimeInterval = 5

    private(set) var lastActivityAt: Date
    private let now: () -> Date
    private var monitor: Any?

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
        lastActivityAt = now()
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
    func recordLocalActivity() { record(now()) }
    /// A remote clock may run ahead; a time in the future counts as now.
    func recordRemoteActivity(at date: Date) { record(min(date, now())) }

    private func record(_ date: Date) {
        guard date.timeIntervalSince(lastActivityAt) >= Self.step else { return }
        lastActivityAt = date
    }
}
