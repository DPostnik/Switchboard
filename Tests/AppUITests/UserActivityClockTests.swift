import Foundation
import Testing
@testable import AppUI

@MainActor @Suite struct UserActivityClockTests {
    private final class Time { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    @Test func activityMovesTheClockInStepsAndNeverBackOrAhead() {
        let time = Time(), start = time.now
        let clock = UserActivityClock(now: { time.now })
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
}
