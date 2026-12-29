import Foundation
import Testing
@testable import AppCore

@Suite struct AutonomyIdleWindowTests {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Warsaw")!
        return calendar
    }()
    private func at(_ hour: Int, _ minute: Int = 0, _ second: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: hour, minute: minute, second: second))!
    }
    private func isOpen(_ now: Date, idle: TimeInterval, ready: Bool = true) -> Bool {
        AutonomyIdleWindow(calendar: calendar).isOpen(now: now, lastActivityAt: now.addingTimeInterval(-idle), readyForRestart: ready)
    }

    @Test func theDayNeedsTenQuietMinutes() {
        for now in [at(8), at(14), at(23, 59, 59), at(0), at(0, 59, 59)] {
            #expect(!isOpen(now, idle: 0) && !isOpen(now, idle: 599) && isOpen(now, idle: 600), "\(now)")
        }
        // A clock set back must not look like an absence.
        #expect(!isOpen(at(14), idle: -3600))
    }

    @Test func theNightNeedsOnlyAReadyApp() {
        for now in [at(1), at(4), at(7, 59, 59)] { #expect(isOpen(now, idle: 0), "\(now)") }
    }

    @Test func workAlwaysBlocks() {
        #expect(!isOpen(at(14), idle: 86_400, ready: false) && !isOpen(at(3), idle: 86_400, ready: false))
    }

    @Test func nightWindowClosesWhenNotReadyForRestart() {
        let now = at(3)
        let window = AutonomyIdleWindow(calendar: calendar)
        #expect(window.isNight(now))
        #expect(!window.isOpen(now: now, lastActivityAt: now, readyForRestart: false))
    }

    @Test func theCalendarDecidesTheLocalHour() {
        var utc = calendar; utc.timeZone = TimeZone(identifier: "UTC")!
        // 01:30 in Warsaw is 00:30 UTC.
        #expect(AutonomyIdleWindow(calendar: calendar).isNight(at(1, 30)) && !AutonomyIdleWindow(calendar: utc).isNight(at(1, 30)))
    }
}
