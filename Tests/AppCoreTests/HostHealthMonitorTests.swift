import Foundation
import Testing
@testable import AppCore

private let testMac = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"

@Test func detectorCountsOnlyRecentSyspolicydIpsFiles() throws {
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("host-health-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let fixtureFile = tempDir.appendingPathComponent("last-fixture.txt")
    try "/var/folders/xx/T/codex-test-1/codex\n".write(to: fixtureFile, atomically: true, encoding: .utf8)

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func touch(_ name: String, ageSeconds: TimeInterval) throws {
        let url = tempDir.appendingPathComponent(name)
        try Data("{}".utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-ageSeconds)], ofItemAtPath: url.path)
    }

    // Two recent crashes + one older than 1 hour + unrelated crash reports stay below threshold 3.
    try touch("syspolicyd-2026-12-28-150500.ips", ageSeconds: 300)
    try touch("syspolicyd-2026-12-28-151000.ips", ageSeconds: 120)
    try touch("syspolicyd-2026-12-28-130000.ips", ageSeconds: 3700)
    try touch("Google Chrome-2026-12-28-151100.ips", ageSeconds: 60)
    try touch("syspolicyd-2026-12-28-151200.diag", ageSeconds: 30)

    let detector = SyspolicydCrashDetector(reportsDirectory: tempDir, lastFixtureFile: fixtureFile)
    #expect(detector.recentCrashes(now: now).count == 2)
    #expect(detector.evaluate(now: now) == nil)

    // Third recent crash triggers the alert and names the last launched fixture.
    try touch("syspolicyd-2026-12-28-151500.ips", ageSeconds: 10)
    let alert = try #require(detector.evaluate(now: now))
    #expect(alert.crashCount == 3)
    #expect(alert.threshold == 3)
    #expect(alert.latestReportName == "syspolicyd-2026-12-28-151500.ips")
    #expect(alert.lastFixture == "codex-test-1/codex")
    #expect(alert.title(language: .english).contains("3"))
    #expect(alert.title(language: .russian).contains("3"))
    #expect(alert.body(language: .english).contains("codex-test-1/codex"))
    #expect(alert.body(language: .russian).contains("codex-test-1/codex"))
}

@Test func detectorFormatsFixtureDisplayAndHandlesMissingFile() {
    #expect(SyspolicydCrashDetector.formatFixtureDisplay("") == nil)
    #expect(SyspolicydCrashDetector.formatFixtureDisplay("   \n\t ") == nil)
    #expect(
        SyspolicydCrashDetector.formatFixtureDisplay("/var/folders/xx/T/tmp123/build/Switchboard.app/Contents/MacOS/Switchboard\n")
            == "Contents/MacOS/Switchboard"
    )
    #expect(
        SyspolicydCrashDetector.formatFixtureDisplay("/var/folders/xx/T/fixture-run/claude")
            == "fixture-run/claude"
    )
    #expect(HostHealthAlert.localizedBody(fixture: nil, language: .english).contains("No recent fixture"))
    #expect(HostHealthAlert.localizedBody(fixture: nil, language: .russian).contains("не записана"))
}

@Test func trackerDeduplicatesEpisodeAndReArmsAfterClear() {
    var tracker = HostHealthAlertTracker()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let alert3 = HostHealthAlert(crashCount: 3, latestCrashAt: now, latestReportName: "syspolicyd-1.ips", lastFixture: "run/codex")
    let alert4 = HostHealthAlert(crashCount: 4, latestCrashAt: now.addingTimeInterval(60), latestReportName: "syspolicyd-2.ips", lastFixture: "run/codex")

    let first = tracker.update(with: alert3)
    #expect(first == alert3)
    #expect(tracker.activeAlert == alert3)
    // Subsequent crashes during the same active episode update state without re-notifying.
    let second = tracker.update(with: alert4)
    #expect(second == nil)
    #expect(tracker.activeAlert == alert4)
    // Clearing resets the episode so a future crash loop notifies again.
    let cleared = tracker.update(with: nil)
    #expect(cleared == nil)
    #expect(tracker.activeAlert == nil)
    let rearmed = tracker.update(with: alert3)
    #expect(rearmed == alert3)
}

@Test func hostHealthPushMarkerOutboxAndWebPushPayload() throws {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let eventID = "host-health:syspolicyd:1800000000"

    let marker = PushMarker(kind: .hostHealth, device: testMac, chat: nil, event: eventID)
    let parsed = PushMarker(userInfo: [PushMarker.key: marker.dictionary])
    #expect(parsed == marker)
    #expect(PushMarker(userInfo: [PushMarker.key: ["k": "hostHealth", "d": testMac]]) == nil)

    // Outbox releases hostHealth immediately even while user is present at the Mac.
    var outbox = PushOutbox(onlyWhileAway: true)
    let event = PushEvent(
        id: eventID,
        subject: .hostHealth(crashes: 4, fixture: "Contents/MacOS/Switchboard"),
        chat: nil,
        project: "Switchboard",
        created: now
    )
    let posted = outbox.post(event, now: now)
    #expect(posted)
    let due = outbox.due(now: now, away: false)
    #expect(due.map(\.id) == [eventID])

    // WebPush payload includes the fixture name in both RU and EN even when detail is off.
    for (locale, expectedTitle, expectedBody) in [
        ("en", "syspolicyd crash loop (4 in 1h)", "Contents/MacOS/Switchboard"),
        ("ru", "Сбой syspolicyd (4 за час)", "Contents/MacOS/Switchboard"),
    ] {
        let sub = RemoteWebPushSubscription(
            id: "11111111-2222-3333-4444-555555555555",
            endpoint: "https://push.example.com/sub/1",
            p256dh: String(repeating: "A", count: 87),
            auth: String(repeating: "B", count: 22),
            locale: locale
        )
        let request = WebPushRequest.alert(event: event, subscription: sub, mac: testMac, badge: 1, detail: false)
        #expect(request.urgency == "high")
        #expect(request.ttl == 3600)
        let json = try #require(try JSONSerialization.jsonObject(with: request.payload) as? [String: Any])
        #expect(json["title"] as? String == expectedTitle)
        #expect((json["body"] as? String)?.contains(expectedBody) == true)
    }
}
