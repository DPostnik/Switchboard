import Foundation
import Testing
@testable import ContextCore

@Test func parkedTabDeadlineFollowsActivityUpToTheHardLimit() {
    let parked = Date(timeIntervalSince1970: 1_000_000)
    func minutes(_ value: Double) -> Date { parked.addingTimeInterval(value * 60) }
    #expect(BrowserWaitLimit.deadline(since: parked) == minutes(10))
    #expect(BrowserWaitLimit.deadline(since: parked, lastActivity: minutes(7)) == minutes(17))
    #expect(BrowserWaitLimit.deadline(since: parked, lastActivity: minutes(29)) == minutes(30))
    // Done at the last minute still leaves the agent time to take the tab back.
    #expect(BrowserWaitLimit.deadline(since: parked, lastActivity: minutes(29), done: minutes(29)) == minutes(39))

    let tab = ParkedTab(session: String(repeating: "a", count: 32), environment: UUID(), site: "jobs.test", reason: "CAPTCHA", parkedAt: parked)
    var clock = ParkedTabClock(tab: tab)
    clock.refresh(tab: tab, activity: minutes(7))
    clock.refresh(tab: tab, activity: minutes(5))  // An older sample never shortens the wait.
    #expect(clock.deadlineAt == minutes(17))
}

@Test func parkedTabStoreReadsRuntimeFilesAndSkipsEndedOrDamagedOnes() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ParkedTabStore(root: root)
    #expect(store.load().isEmpty)
    try FileManager.default.createDirectory(at: store.directory, withIntermediateDirectories: true)
    func write(_ character: Character, state: String, name: String? = nil) throws {
        let session = String(repeating: character, count: 32)
        // The format `BrowserRuntime/assist.py` writes: lowercase environment, times in Unix seconds, unknown extra keys.
        let json = #"{"session":"\#(session)","environment":"a0000000-0000-4000-8000-00000000000a","targetId":"T","site":"jobs.test","reason":"CAPTCHA","state":"\#(state)","parkedAt":1000.5,"updatedAt":1001}"#
        try Data(json.utf8).write(to: store.directory.appendingPathComponent((name ?? session) + ".json"))
    }
    try write("a", state: "waiting"); try write("b", state: "close_uncertain")
    try write("c", state: "resumed"); try write("d", state: "expired")
    try write("e", state: "waiting", name: String(repeating: "f", count: 32))
    try Data("{".utf8).write(to: store.directory.appendingPathComponent(String(repeating: "0", count: 32) + ".json"))
    let loaded = store.load()
    #expect(loaded.map(\.tab.state) == ["waiting", "close_uncertain"] || loaded.map(\.tab.state) == ["close_uncertain", "waiting"])
    let tab = try #require(loaded.first { $0.tab.state == "waiting" }).tab
    #expect(tab.parkedAt == Date(timeIntervalSince1970: 1000.5))

    var clock = ParkedTabClock(tab: tab)
    clock.doneAt = Date(timeIntervalSince1970: 1200); clock.refresh(tab: tab)
    try store.save(clock, session: tab.session)
    #expect(store.load().first { $0.tab == tab }?.clock == clock)
    let raw = try JSONSerialization.jsonObject(with: Data(contentsOf: store.directory.appendingPathComponent(tab.session + ".app.json"))) as? [String: Any]
    #expect(raw?["doneAt"] as? Double == 1200 && raw?["deadlineAt"] as? Double == 1800)
}

@Test func chatBrowserDeadlineNeverClosesAPageUnderAPersonWhoIsTyping() {
    let ended = Date(timeIntervalSince1970: 1_000_000)
    func minutes(_ value: Double) -> Date { ended.addingTimeInterval(value * 60) }
    func deadline(_ activity: Date?) -> Date { BrowserWaitLimit.chatDeadline(since: ended, lastActivity: activity, limit: BrowserWaitLimit.grace) }
    #expect(deadline(nil) == minutes(3))
    #expect(deadline(minutes(1)) == minutes(11))
    #expect(deadline(minutes(55)) == minutes(65))
}
