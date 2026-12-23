import Foundation
import Testing
@testable import ContextCore
@testable import ContextDesk

@MainActor private struct AssistFixture {
    let root: URL, model: DeskModel, center: BrowserAssistCenter, chat: Chat, grant: BrowserProfileGrant
    var requests: [String] { ((try? String(contentsOf: root.appendingPathComponent("requests.log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

    /// `chrome_host.py` is a stand-in that logs its arguments; no Chrome or real runtime is involved.
    init(answer: String) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        let runtime = root.appendingPathComponent("runtime")
        try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
        let script = """
        import sys
        with open('\(root.path)/requests.log', 'a') as log:
            log.write(' '.join(sys.argv[1:]) + '\\n')
        print('''\(answer)''')
        """
        try Data(script.utf8).write(to: runtime.appendingPathComponent("chrome_host.py"))
        model = DeskModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
        let project = Project(path: root.path)
        chat = Chat(session: .init(connection: .appClaude, nativeID: "assist"), projectID: project.id, title: "Routine", model: "claude")
        model.state.projects = [project]; model.state.chats = [chat]
        let profiles = BrowserProfileStore(root: root)
        grant = try profiles.prepareNew(project: root.path, connection: .appClaude)
        try profiles.acknowledge(grant, session: chat.nativeSession!)
        center = BrowserAssistCenter(root: root, runtime: runtime)
        model.browserAssist = center
    }

    func park(_ character: Character, minutesAgo: Double) throws -> String {
        let session = String(repeating: character, count: 32), directory = ParkedTabStore(root: root).directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let entry: [String: Any] = ["session": session, "environment": grant.environment.uuidString.lowercased(), "targetId": "T", "site": "jobs.test",
                                    "reason": "Solve the CAPTCHA", "state": "waiting", "parkedAt": Date().timeIntervalSince1970 - minutesAgo * 60]
        try JSONSerialization.data(withJSONObject: entry).write(to: directory.appendingPathComponent(session + ".json"), options: .atomic)
        return session
    }
    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(50)) }
        return condition()
    }
}

@Test @MainActor func parkedTabShowsOnNeedsYouAndDoneIsWrittenForTheRuntime() async throws {
    let fixture = try AssistFixture(answer: #"{"state": "waiting"}"#)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let session = try fixture.park("a", minutesAgo: 1)
    fixture.center.start(model: fixture.model)
    #expect(await fixture.eventually { fixture.center.items.count == 1 })
    let item = try #require(fixture.center.items.first)
    #expect(item.chatID == fixture.chat.id && !item.done && item.tab.reason == "Solve the CAPTCHA")
    #expect(fixture.model.needsYouCount == 1)

    await fixture.center.finish(session)
    #expect(fixture.center.items.first?.done == true)
    let clock = try #require(ParkedTabStore(root: fixture.root).load().first?.clock)
    let done = try #require(clock.doneAt)
    #expect(abs(clock.deadlineAt.timeIntervalSince(done) - BrowserWaitLimit.idle) < 0.01)
    // Before the limit the helper is only asked whether the tab still exists.
    #expect(await fixture.eventually { !fixture.requests.isEmpty })
    #expect(fixture.requests.allSatisfy { $0.contains("--assist-check " + session) && !$0.contains("--assist-close") })
}

@Test @MainActor func expiredParkedTabIsClosedThroughTheHelperWithTheChatsLease() async throws {
    let fixture = try AssistFixture(answer: #"{"state": "expired", "running": false}"#)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let expired = try fixture.park("a", minutesAgo: 11), fresh = try fixture.park("b", minutesAgo: 1)
    fixture.center.start(model: fixture.model)
    #expect(await fixture.eventually { fixture.requests.contains { $0.contains("--assist-close") } })
    let close = fixture.requests.filter { $0.contains("--assist-close") }
    #expect(close.allSatisfy { $0.contains("--assist-close " + expired) && $0.contains("--profile-lease " + fixture.grant.generation.uuidString.lowercased()) })
    #expect(!close.contains { $0.contains(fresh) })
}

@Test @MainActor func idleRoutineBrowserIsClosedOnceAfterTheLimitAndOrdinaryChatsAreLeftAlone() async throws {
    let fixture = try AssistFixture(answer: #"{"running": false}"#)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let id = fixture.chat.id, start = Date()
    fixture.center.start(model: fixture.model)
    func tick(_ minutes: Double) { fixture.center.limitRoutines([id: 1], now: start.addingTimeInterval(minutes * 60)) }
    tick(0); tick(60)
    fixture.model.state.chats[0].scheduledRecord = UUID()  // From here on it is a routine's chat.
    fixture.model.runs[id, default: ChatRunState()].running = true
    tick(61); tick(120)
    fixture.model.runs[id]?.running = false
    tick(121); tick(130.9)
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.requests.isEmpty)
    tick(131)
    #expect(await fixture.eventually { fixture.requests.count == 1 })
    #expect(fixture.requests.first?.contains("--close-task-tabs") == true)
    tick(140); tick(200)
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.requests.count == 1)
}
