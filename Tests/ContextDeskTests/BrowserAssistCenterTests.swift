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

/// Ticks the monitor `minutes` after the start with the fixture chat's Chrome running.
@MainActor private struct IdleClock {
    let fixture: AssistFixture, start = Date(), key: String
    init(_ fixture: AssistFixture) {
        self.fixture = fixture; key = BrowserProfileStore.key(fixture.chat.nativeSession!)
        fixture.center.start(model: fixture.model)
    }
    func tick(_ minutes: Double, known: Bool = true, call: Double? = nil) {
        fixture.center.limitIdle([key: 1], chats: known ? [key: fixture.chat.id] : [:],
                                 lastCalls: call.map { [key: start.addingTimeInterval($0 * 60)] } ?? [:], now: start.addingTimeInterval(minutes * 60))
    }
    var closes: [String] { fixture.requests.filter { $0.contains("--close-task-tabs") } }
    func expectNoClose() async throws {
        try await Task.sleep(for: .milliseconds(300))
        #expect(closes.isEmpty)
    }
    func expectOneClose() async {
        #expect(await fixture.eventually { closes.count == 1 })
        #expect(closes.first?.contains("--profile-lease " + fixture.grant.generation.uuidString.lowercased()) == true)
    }
}

@Test @MainActor func forgottenBrowserOfAnOrdinaryChatIsClosedOnceAfterTheGracePeriod() async throws {
    let fixture = try AssistFixture(answer: #"{"running": false}"#)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let clock = IdleClock(fixture), id = fixture.chat.id
    fixture.model.runs[id, default: ChatRunState()].running = true
    clock.tick(0); clock.tick(60, call: 59)
    fixture.model.runs[id]?.running = false
    clock.tick(61); clock.tick(61.1)
    try await clock.expectNoClose()
    #expect(fixture.requests.isEmpty)
    // First only a Chrome without pages may quit; the page itself gets the whole grace period.
    clock.tick(61.2); clock.tick(63.9)
    #expect(await fixture.eventually { fixture.requests.count == 1 })
    #expect(fixture.requests.first?.contains("--close-if-idle") == true)
    clock.tick(64)
    await clock.expectOneClose()
    clock.tick(70); clock.tick(200)
    try await Task.sleep(for: .milliseconds(300))
    #expect(fixture.requests.count == 2)
}

@Test @MainActor func everyCallOfARunningSubagentOrBackgroundTaskExtendsItsBrowser() async throws {
    for subagent in [true, false] {
        let fixture = try AssistFixture(answer: #"{"running": false}"#)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let clock = IdleClock(fixture), id = fixture.chat.id, activity = fixture.model.activity
        if subagent {
            activity.replaceSubagents([id: [AgentSubagent(id: "sub", title: "Research", type: nil, prompt: "", background: true, depth: 1, startedAt: Date())]])
        } else {
            activity.replaceBackgroundWaits([id: 1])
        }
        clock.tick(0); clock.tick(2.9)
        for minute in stride(from: 3.0, through: 60, by: 1) { clock.tick(minute, call: minute - 0.5) }
        clock.tick(62.4, call: 59.5)
        try await clock.expectNoClose()
        #expect(fixture.requests.isEmpty)
        clock.tick(62.5, call: 59.5)
        await clock.expectOneClose()
        // A later call opened the browser again.
        clock.tick(80, call: 79); clock.tick(82, call: 79)
        #expect(await fixture.eventually { clock.closes.count == 2 })
    }
}

@Test @MainActor func browserStaysWhileARequestWaitsForTheUser() async throws {
    let fixture = try AssistFixture(answer: #"{"running": false}"#)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let clock = IdleClock(fixture), id = fixture.chat.id
    fixture.model.runs[id, default: ChatRunState()].running = true
    fixture.model.pending = [PendingAction(interaction: AgentInteraction(id: UUID(), session: fixture.chat.nativeSession!, turn: "t",
                                                                 kind: .approval(canAllow: true), reason: nil, details: "rm"), threadID: id)]
    clock.tick(0); clock.tick(60, call: 0)
    try await clock.expectNoClose()
    #expect(fixture.requests.isEmpty)
}

@Test @MainActor func routineChatAndDeletedChatHaveTheSameLimit() async throws {
    for known in [true, false] {
        let fixture = try AssistFixture(answer: #"{"running": false}"#)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let clock = IdleClock(fixture)
        fixture.model.state.chats[0].scheduledRecord = UUID()
        clock.tick(0, known: known); clock.tick(2.9, known: known)
        try await clock.expectNoClose()
        clock.tick(3, known: known)
        await clock.expectOneClose()
    }
}

@Test @MainActor func busyBrowserIsAskedAgain() async throws {
    let fixture = try AssistFixture(answer: #"{"error": "busy", "code": "busy"}"#)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let clock = IdleClock(fixture)
    clock.tick(0); clock.tick(3)
    await clock.expectOneClose()
    #expect(await fixture.eventually { clock.tick(4); return clock.closes.count >= 2 })
}
