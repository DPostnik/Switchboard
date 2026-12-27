import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@MainActor @Suite struct UserActivityClockTests {
    private final class Time { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    @Test func activityMovesTheClockInStepsAndNeverBackOrAhead() {
        let time = Time(), start = time.now
        let clock = UserActivityClock(now: { time.now }, systemIdleSeconds: { nil })
        #expect(clock.lastActivityAt == start)
        time.now = start.addingTimeInterval(4.9); clock.recordLocalActivity()
        #expect(clock.lastActivityAt == start)
        time.now = start.addingTimeInterval(5); clock.recordLocalActivity()
        #expect(clock.lastActivityAt == time.now)
        time.now = start.addingTimeInterval(60)
        clock.recordRemoteActivity(at: start.addingTimeInterval(30))
        #expect(clock.lastActivityAt == start.addingTimeInterval(30))
        clock.recordRemoteActivity(at: start)
        #expect(clock.lastActivityAt == start.addingTimeInterval(30))
        clock.recordRemoteActivity(at: start.addingTimeInterval(9999))
        #expect(clock.lastActivityAt == time.now)
    }

    @Test func combinesSystemIdleAndWebHeartbeatForFiveMinuteTakeoverWindow() {
        let time = Time(), start = time.now
        var systemIdle: TimeInterval? = 600
        let clock = UserActivityClock(now: { time.now }, systemIdleSeconds: { systemIdle })
        let window = AutonomyIdleWindow()

        time.now = start.addingTimeInterval(400)
        // Both UI and system are idle >= 300s -> takeover window is open.
        #expect(window.isChatTakeoverOpen(now: time.now, lastActivityAt: clock.effectiveLastActivityAt()))
        #expect(clock.deliveryGuardActivityAt() == start)

        // macOS system reports keyboard/mouse input 20s ago -> takeover window closes and CAS anchor shifts.
        systemIdle = 20
        #expect(!window.isChatTakeoverOpen(now: time.now, lastActivityAt: clock.effectiveLastActivityAt()))
        #expect(clock.deliveryGuardActivityAt() == time.now.addingTimeInterval(-20))

        // System goes idle again, but Web heartbeat arrives -> still closed for 5 min.
        systemIdle = 500
        clock.recordRemoteHeartbeat(at: time.now)
        #expect(!window.isChatTakeoverOpen(now: time.now, lastActivityAt: clock.effectiveLastActivityAt()))
        time.now = time.now.addingTimeInterval(300)
        #expect(window.isChatTakeoverOpen(now: time.now, lastActivityAt: clock.effectiveLastActivityAt()))
    }
}
