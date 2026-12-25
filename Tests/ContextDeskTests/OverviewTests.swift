import AppKit
import Foundation
import SwiftUI
import Testing
import ContextTranscript
@testable import ContextCore
@testable import ContextDesk

private let exampleFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/overview/overview-v1.json")

@MainActor private struct OverviewFixture {
    let root: URL, model: DeskModel, project: Project, other: Project
    var file: URL { root.appendingPathComponent("project/runtime/overview.json") }

    init(enabled: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        for path in ["project/runtime", "other"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        model = DeskModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil,
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        var project = Project(path: root.appendingPathComponent("project").path)
        project.overview = enabled ? OverviewModule(enabled: true) : nil
        self.project = project
        other = Project(path: root.appendingPathComponent("other").path)
        model.state.projects = [project, other]
    }

    /// The example file with times near now, so nothing in it is old or expired.
    func write(generated: Date = Date(), expires: Date = Date().addingTimeInterval(3 * 24 * 3600)) throws {
        var text = try String(contentsOf: exampleFile, encoding: .utf8)
        text = text.replacingOccurrences(of: "2026-12-23T13:55:00+01:00", with: generated.ISO8601Format())
            .replacingOccurrences(of: "2026-12-26T11:20:00+01:00", with: expires.ISO8601Format())
        try Data(text.utf8).write(to: file, options: .atomic)
    }
    func chat(_ id: String, in project: Project? = nil, _ change: (inout Chat) -> Void = { _ in }) -> Chat {
        var chat = Chat(session: .init(connection: .appClaude, nativeID: id), projectID: (project ?? self.project).id, title: id, model: "claude")
        chat.id = id
        change(&chat)
        return chat
    }
    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
    func addPullRequestAlert(chat: String) async throws {
        let status = PullRequestStatus(number: 7, title: "Fix the header", url: "https://github.test/pull/7", state: .open)
        var state = PullRequestWatchState()
        state.alerts = [PullRequestAlert(kind: .checksFailed, watch: PullRequestWatch(chatID: chat, folder: root.path, status: status), now: Date())]
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(state).write(to: root.appendingPathComponent(PullRequestWatchStore.fileName))
        await model.pullRequests.load()
        try #require(model.pullRequests.openAlerts.count == 1)
    }
    /// A tab the chat's agent parked for the user; no Chrome is involved.
    func park(chat: Chat) throws {
        let browser = root.appendingPathComponent("browser"), profiles = BrowserProfileStore(root: browser)
        let tabs = ParkedTabStore(root: browser).directory, tab = String(repeating: "a", count: 32)
        try FileManager.default.createDirectory(at: tabs, withIntermediateDirectories: true)
        let grant = try profiles.prepareNew(project: project.path, connection: .appClaude)
        try profiles.acknowledge(grant, session: #require(chat.nativeSession))
        let entry: [String: Any] = ["session": tab, "environment": grant.environment.uuidString.lowercased(), "targetId": "T", "site": "jobs.test",
                                    "reason": "Solve the CAPTCHA", "state": "waiting", "parkedAt": Date().timeIntervalSince1970]
        try JSONSerialization.data(withJSONObject: entry).write(to: tabs.appendingPathComponent(tab + ".json"))
        model.browserAssist = BrowserAssistCenter(root: browser, runtime: nil)
        model.browserAssist.start(model: model)
    }
    var sidebar: SidebarSnapshot { model.sidebarSnapshot(SidebarListing(expanded: [project.id, other.id], pageSize: 20)) }
    var rows: Set<String> { Set(sidebar.projects.flatMap(\.rows).map(\.id)) }
}

/// A project script that runs until `finish`.
private actor RunCounter {
    private(set) var count = 0
    private var finished = false, waiting: [CheckedContinuation<Void, Never>] = []
    func run() async -> OverviewActionScript.Outcome {
        count += 1
        if !finished { await withCheckedContinuation { waiting.append($0) } }
        return .succeeded
    }
    func finish() { finished = true; waiting.forEach { $0.resume() }; waiting = [] }
}

@Test @MainActor func projectCardsWaitForTheUserUntilTheyExpireOrTheModuleIsOff() async throws {
    let fixture = try OverviewFixture(), model = fixture.model, center = model.projectOverviews
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let expiry = Date().addingTimeInterval(3600)
    try fixture.write(expires: expiry)
    center.start(model: model)
    #expect(await fixture.eventually { center.snapshots[fixture.project.id]?.cards.count == 3 })
    #expect(model.needsYouCount == 3 && model.overviewWaiting.allSatisfy { $0.project == fixture.project.id })
    #expect(center.snapshots[fixture.project.id]?.nextChange(after: Date()).map { abs($0.timeIntervalSince(expiry)) < 1 } == true)

    await center.refresh(now: expiry.addingTimeInterval(1))
    #expect(center.snapshots[fixture.project.id]?.cards.map(\.id) == ["R-0172", "M-0008"] && model.needsYouCount == 2)
    await center.refresh(now: Date().addingTimeInterval(25 * 3600))
    #expect(center.snapshots[fixture.project.id]?.stale == true)

    // A hidden project keeps its data but asks for nothing.
    _ = model.state.hideProject(fixture.project.id)
    #expect(model.needsYouCount == 0)
    _ = model.state.showProject(fixture.project.id)
    model.updateProjectOverview(fixture.project.id, OverviewModule())
    #expect(await fixture.eventually { center.snapshots.isEmpty })
    #expect(model.needsYouCount == 0 && model.state.projects[0].overview == nil)
}

@Test @MainActor func aReplacedFileIsNoticedAndABrokenOneKeepsTheLastGoodData() async throws {
    let fixture = try OverviewFixture(), center = fixture.model.projectOverviews, id = fixture.project.id
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    center.start(model: fixture.model)
    #expect(await fixture.eventually { center.snapshots[id]?.failure == .missing })
    #expect(center.snapshots[id]?.overview == nil && center.snapshots[id]?.notices(file: "runtime/overview.json").count == 1)

    // The folder watcher reports each of these; the poll runs only every 30 seconds.
    try fixture.write()
    #expect(await fixture.eventually { center.snapshots[id]?.overview != nil })
    #expect(center.snapshots[id]?.failure == nil && center.snapshots[id]?.notices(file: "").isEmpty == true)
    try Data("{".utf8).write(to: fixture.file, options: .atomic)
    #expect(await fixture.eventually { center.snapshots[id]?.failure == .invalid(.notJSON) })
    #expect(center.snapshots[id]?.cards.count == 3)
    try Data(#"{"version": 2, "generated_at": "2026-12-23T13:55:00Z"}"#.utf8).write(to: fixture.file, options: .atomic)
    #expect(await fixture.eventually { center.snapshots[id]?.failure == .invalid(.unsupportedVersion) })
    #expect(center.snapshots[id]?.overview == nil && center.snapshots[id]?.cards.isEmpty == true)
}

@Test @MainActor func routineChatsLeaveTheSidebarOnlyWithTheModuleAndOnlyWhileTheUserStaysOut() throws {
    let fixture = try OverviewFixture(), model = fixture.model, job = UUID()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [
        fixture.chat("ordinary"),
        fixture.chat("routine") { $0.scheduledJobID = job },
        fixture.chat("record") { $0.scheduledRecord = UUID() },
        fixture.chat("pinned") { $0.scheduledJobID = job; $0.pinned = true },
        fixture.chat("joined") { $0.scheduledJobID = job; $0.userJoined = true },
        fixture.chat("elsewhere", in: fixture.other) { $0.scheduledJobID = job },
    ]
    #expect(fixture.rows == ["ordinary", "pinned", "joined", "elsewhere"])
    #expect(fixture.sidebar.favorites.map(\.id) == ["pinned"])
    #expect(model.overviewChats.allSatisfy { $0.state == .done } && Set(model.overviewChats.map(\.id)) == fixture.rows)

    // Hidden from the start of a run, while Overview shows that it works.
    model.runs["routine", default: ChatRunState()].running = true
    #expect(!fixture.rows.contains("routine") && fixture.sidebar.projects.first?.runningChatTitles == [])
    #expect(model.overviewChats.first { $0.id == "routine" }?.state == .inProgress(.running))
    model.runs["routine"]?.running = false

    // A hidden chat that needs the user is on the page and marks its project.
    #expect(fixture.sidebar.projects.first?.waiting == false)
    let index = try #require(model.state.chats.firstIndex { $0.id == "routine" })
    model.state.chats[index].lastTurnFailed = true; model.state.chats[index].unreadCompletionID = "turn:routine:1"
    #expect(model.attentionChats.map(\.chat.id) == ["routine"] && fixture.sidebar.projects.first?.waiting == true)
    #expect(!fixture.rows.contains("routine"))

    model.toggleChatPin("record")
    #expect(fixture.rows.contains("record"))
    model.noteUserJoined("routine"); model.noteUserJoined("ordinary")
    #expect(fixture.rows.contains("routine") && model.chat("ordinary")?.userJoined == nil)
    model.toggleChatPin("record")
    #expect(!fixture.rows.contains("record"))
    model.updateProjectOverview(fixture.project.id, OverviewModule(enabled: false, dataFile: "data/overview.json"))
    #expect(fixture.rows == Set(model.state.chats.map(\.id)) && model.state.projects[0].overview?.dataFile == "data/overview.json")
}

@Test @MainActor func archiveAllDoneLeavesKeptAndUncheckedChats() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.claudeConnected = true
    model.state.chats = [
        fixture.chat("read"),
        fixture.chat("checked") { $0.unreadCompletionID = "c"; $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: false, summary: "Done") },
        fixture.chat("unchecked") { $0.unreadCompletionID = "c" },
        fixture.chat("pinned") { $0.pinned = true },
        fixture.chat("protected") { $0.keepActive = true },
        fixture.chat("asks") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which?") },
        fixture.chat("unseen"),
    ]
    let ids = model.state.chats.map(\.id)
    #expect(model.overviewChats.first { $0.id == "asks" }?.state == .waiting(.reply))
    #expect(Set(model.archivableDoneChats(ids.filter { $0 != "unseen" })) == ["read", "checked"])
}

@Test @MainActor func aTileShowsThreeChatsThatDoNotWaitAndCountsTheRest() throws {
    let fixture = try OverviewFixture(enabled: false), now = Date()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    func entry(_ id: String, _ state: ChatState, age: TimeInterval = 0, unread: Bool = false) -> OverviewChat {
        OverviewChat(chat: fixture.chat(id) { $0.updated = now.addingTimeInterval(-age); $0.unreadCompletionID = unread ? "c" : nil }, state: state)
    }
    let all = [entry("read", .done, age: 60), entry("done", .done, unread: true), entry("queued", .inProgress(.queued)), entry("server", .inProgress(.background)),
               entry("old run", .inProgress(.running), age: 60), entry("run", .inProgress(.running)),
               entry("reply", .waiting(.reply)), entry("approval", .waiting(.approval), age: 60)]
    #expect(OverviewChat.ordered(all).map(\.id) == ["approval", "reply", "run", "old run", "server", "queued", "done", "read"])
    // Answers, read or not, are never in a tile: "Needs you" lists the unread ones.
    let tile = OverviewTile.make(fixture.project, chats: all)
    #expect(tile.rows.map(\.id) == ["run", "old run", "server"] && tile.more == 1 && tile.waiting == 2 && !tile.isQuiet)
    let three = OverviewTile.make(fixture.project, chats: Array(all[1...3]))
    #expect(three.rows.map(\.id) == ["server", "queued"] && three.more == 0 && three.waiting == 0)
    #expect(OverviewTile.make(fixture.project, chats: []).isQuiet && OverviewTile.make(fixture.project, chats: Array(all[0...1])).isQuiet)
    let asks = OverviewTile.make(fixture.project, chats: Array(all.suffix(2)), entries: 1)
    #expect(asks.rows.isEmpty && asks.more == 0 && asks.waiting == 3 && !asks.isQuiet)
    #expect(!OverviewTile.make(fixture.project, chats: [], entries: 1).isQuiet)
}

@Test @MainActor func aRowCountsStepsOnlyWhenTheAgentKeepsAList() throws {
    let fixture = try OverviewFixture(enabled: false), now = Date()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let chat = fixture.chat("run") { $0.updated = now }
    let steps = (1...5).map { TurnProgressStep(title: "Step \($0)", status: $0 <= 3 ? .completed : $0 == 4 ? .inProgress : .pending) }
    var progress = TurnProgressState(turnID: "t", steps: steps, activeToolTitle: "Read file")
    let running = OverviewChat(chat: chat, state: .inProgress(.running))
    #expect(running.status(progress, short: true) == L10n.text("3 из 5", "3 of 5") && progress.currentAction == "Step 4")
    progress.steps = []
    #expect(running.status(progress, short: true) == ChatState.Progress.running.title && progress.currentAction == "Read file")
    #expect(running.status(nil, short: false) == ChatState.Progress.running.title && TurnProgressState(turnID: "t").currentAction == nil)
    #expect(OverviewChat(chat: chat, state: .inProgress(.limit)).status(nil, short: false) == ChatState.Progress.limit.title)
    #expect(OverviewChat(chat: chat, state: .waiting(.failed)).status(nil, short: true) == L10n.text("Проверить ошибку", "Check error"))
    let done = OverviewChat(chat: chat, state: .done)
    #expect(done.status(nil, short: true, now: now) != done.status(nil, short: true, now: now.addingTimeInterval(48 * 3600)))
}

@Test @MainActor func aTileRowSaysWhetherToReadOrToAct() throws {
    let fixture = try OverviewFixture(enabled: false), now = Date()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let labels: [(ChatState.Waiting, String, String)] = [
        (.approval, "Подтвердить", "Approve"), (.question, "Ответить", "Answer"), (.reply, "Ответить", "Answer"),
        (.browser, "Помочь в браузере", "Help in browser"), (.failed, "Проверить ошибку", "Check error"),
        (.important, "Разобрать", "Look into it"), (.pullRequest, "Посмотреть PR", "Check PR"),
    ]
    for (waiting, russian, english) in labels {
        #expect(waiting.shortTitle(language: .russian) == russian && waiting.shortTitle(language: .english) == english)
        let entry = OverviewChat(chat: fixture.chat("asks"), state: .waiting(waiting))
        #expect(entry.status(nil, short: true) == L10n.text(russian, english) && entry.status(nil, short: false) == waiting.title)
    }
    #expect(OverviewChat.readLabel(language: .russian) == "Прочитать" && OverviewChat.readLabel(language: .english) == "Read")
    #expect(OverviewChat.unreadLabel(language: .russian) == "Непрочитанный ответ" && OverviewChat.unreadLabel(language: .english) == "Unread response")

    let time = L10n.shortDate(now, now: now)
    let unread = OverviewChat(chat: fixture.chat("New answer") { $0.updated = now; $0.unreadCompletionID = "c"; $0.recap = "Tests pass." }, state: .done)
    #expect(unread.status(nil, short: true, now: now) == OverviewChat.readLabel() && unread.status(nil, short: false, now: now) == time)
    #expect(unread.statusAccessibilityLabel(nil, short: true, now: now) == "\(OverviewChat.unreadLabel()), \(time)")
    // The project page has its own unread mark.
    #expect(unread.statusAccessibilityLabel(nil, short: false, now: now) == L10n.text("Готово, \(time)", "Done, \(time)"))
    #expect(unread.tileTooltip(now: now) == "New answer\n\(OverviewChat.unreadLabel()) · \(time)\nTests pass.")

    let read = OverviewChat(chat: fixture.chat("Read") { $0.updated = now }, state: .done)
    #expect(read.status(nil, short: true, now: now) == time && read.statusAccessibilityLabel(nil, short: true, now: now) == L10n.text("Готово, \(time)", "Done, \(time)"))
    // The check of the latest turn wins over the recap; without either there is no third line.
    let asks = OverviewChat(chat: fixture.chat("Asks") {
        $0.recap = "Old"; $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which one?")
    }, state: .waiting(.reply))
    #expect(asks.tileTooltip() == "Asks\n\(ChatState.Waiting.reply.title)\nWhich one?")
    #expect(OverviewChat(chat: fixture.chat("Run"), state: .inProgress(.limit)).tileTooltip() == "Run\n\(ChatState.Progress.limit.title)")
    let progress = TurnProgressState(turnID: "t", steps: [.init(title: "Read", status: .inProgress)])
    #expect(OverviewChat(chat: fixture.chat("Run"), state: .inProgress(.running)).statusAccessibilityLabel(progress, short: true)
        == L10n.text("Работает, шаги: 0 из 1", "Working, steps: 0 of 1"))
}

@Test @MainActor func aTileExpandsInPlaceAndStaysExpandedUntilARestart() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, now = Date()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = (1...5).map { number in
        fixture.chat("run \(number)") { $0.updated = now.addingTimeInterval(-Double(number)) }
    }
    for chat in model.state.chats { model.runs[chat.id, default: ChatRunState()].running = true }
    func tile() throws -> OverviewTile { try #require(model.overviewTiles(model.overviewWaiting).first { $0.id == fixture.project.id }) }
    let full = try tile()
    #expect(full.allRows.map(\.id) == (1...5).map { "run \($0)" } && full.rows == Array(full.allRows.prefix(3)) && full.more == 2)
    #expect(OverviewTileView(tile: full, isExpanded: false, model: model) != OverviewTileView(tile: full, isExpanded: true, model: model))

    #expect(model.attentionState.expandedOverviewTileIDs.isEmpty)
    model.openAttention()
    model.attentionState.expandedOverviewTileIDs = [fixture.project.id]
    #expect(model.attentionState.overviewProjectID == nil)
    model.attentionState.enterChats(); model.openAttention()
    #expect(model.attentionState.expandedOverviewTileIDs == [fixture.project.id])
    #expect(DeskAttentionStore().expandedOverviewTileIDs.isEmpty)

    // Finished chats leave the tile, and with three left there is nothing to expand.
    for id in ["run 1", "run 2"] { model.runs[id]?.running = false }
    #expect(try tile().allRows.map(\.id) == ["run 3", "run 4", "run 5"] && tile().more == 0)
}

@Test @MainActor func theTileMenuCopiesTheReferenceAndSettlesOnlyAReply() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, pasteboard = NSPasteboard.withUniqueName()
    defer { try? FileManager.default.removeItem(at: fixture.root); pasteboard.releaseGlobally() }
    model.state.chats = [
        fixture.chat("asks") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which one?") },
        fixture.chat("failed") { $0.lastTurnFailed = true },
    ]
    model.openAttention(); model.coordinator.isExpanded = true
    let chats = model.state.chats, open = model.chatID
    pasteboard.setString("before", forType: .string)
    #expect(ChatReference.copyLink(chats[0], to: pasteboard) && pasteboard.string(forType: .string) == "switchboard-chat:asks")
    #expect(model.state.chats == chats && model.chatID == open && model.showingAttention && model.coordinator.isExpanded)

    func entry(_ id: String) throws -> OverviewChat { try #require(model.overviewChats.first { $0.id == id }) }
    try model.resolveReply(entry("failed"))
    #expect(try entry("failed").state == .waiting(.failed))
    try model.resolveReply(entry("asks"))
    #expect(try entry("asks").state == .done && model.chat("asks")?.resolvedQuestion == "Which one?")
}

@Test @MainActor func anUnreadAnswerIsListedOnlyUnderReadUntilTheUserReadsIt() async throws {
    let fixture = try OverviewFixture(), model = fixture.model, center = model.projectOverviews
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [
        fixture.chat("done", in: fixture.other) { $0.unreadCompletionID = "c" },
        fixture.chat("asks") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which?") },
        fixture.chat("run", in: fixture.other),
    ]
    model.runs["run", default: ChatRunState()].running = true
    func tiles() -> [OverviewTile] { model.overviewTiles(model.overviewWaiting) }
    #expect(tiles().map(\.id) == [fixture.project.id, fixture.other.id] && tiles()[1].rows.map(\.id) == ["run"])
    #expect(model.overviewUnreadDone.map(\.id) == ["done"])
    // The question is counted once and listed only on the other tab.
    #expect(tiles()[0].waiting == 1 && tiles()[0].rows.isEmpty && !tiles()[0].isQuiet)

    // Steps of a running turn reach only the row's status text: neither the page nor a tile reads them.
    let fired = FiredFlag()
    withObservationTracking { _ = tiles(); _ = model.overviewWaiting } onChange: { fired.set() }
    model.activity.setTurnProgress(TurnProgressState(turnID: "t", steps: [.init(title: "Read", status: .inProgress)]), for: "run")
    #expect(!fired.value)

    let index = try #require(model.state.chats.firstIndex { $0.id == "done" })
    model.state.chats[index].unreadCompletionID = nil
    #expect(tiles()[1].rows.map(\.id) == ["run"] && tiles()[1].more == 0 && model.overviewUnreadDone.isEmpty)
    #expect(model.overviewChats.contains { $0.id == "done" && $0.state == .done })
    model.runs["run"]?.running = false
    #expect(tiles()[1].isQuiet)

    // Project cards keep a tile without chats.
    model.state.chats = []
    try fixture.write()
    center.start(model: model)
    #expect(await fixture.eventually { center.snapshots[fixture.project.id]?.cards.count == 3 })
    #expect(tiles()[0].waiting == 3 && tiles()[0].rows.isEmpty && !tiles()[0].isQuiet && tiles()[1].isQuiet)
    _ = model.state.hideProject(fixture.other.id)
    #expect(tiles().map(\.id) == [fixture.project.id])
}

@Test @MainActor func theQueueListsEachChatOnceAndItsCountIsItsRows() async throws {
    let fixture = try OverviewFixture(), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [
        fixture.chat("asks") { $0.unreadCompletionID = "c"; $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which?") },
        fixture.chat("blocked"), fixture.chat("review"), fixture.chat("run"),
        fixture.chat("noticed") { $0.unreadCompletionID = "c" }, fixture.chat("answer", in: fixture.other) { $0.unreadCompletionID = "c" },
    ]
    model.runs["run", default: ChatRunState()].running = true
    model.attention.items = [AttentionItem(kind: .blocker, text: "Renew the token", jobID: nil, jobName: "Search", runID: nil, threadID: "blocked", now: Date())]
    try await fixture.addPullRequestAlert(chat: "review")
    try fixture.write()
    model.projectOverviews.start(model: model)
    #expect(await fixture.eventually { model.projectOverviews.snapshots[fixture.project.id]?.cards.count == 3 })
    #expect(model.chatStateSignals.important == ["blocked"] && model.chatStateSignals.pullRequests == ["review"])
    // Every chat has a notification; only the chat without another row keeps it.
    model.notices = model.state.chats.filter { !["run", "answer"].contains($0.id) }.map { DeskNotice(threadID: $0.id, title: "Notice", detail: "") }
    #expect(model.attentionNotices.map(\.threadID) == ["noticed"])

    let queue = model.overviewWaiting, rows = queue.map { $0.item.id(in: $0.project) }
    #expect(rows.count == 7 && Set(rows).count == rows.count && model.needsYouCount == rows.count)
    #expect(queue.compactMap(\.item.chatID).sorted() == ["asks", "blocked", "noticed", "review"])
    // Neither the "Read" part nor a tile repeats a chat of the queue.
    #expect(model.overviewUnreadDone.map(\.id) == ["answer"])
    #expect(model.overviewTiles(queue).flatMap(\.allRows).map(\.id) == ["run"])
    model.clearAttentionNotices()
    #expect(Set(model.overviewUnreadDone.map(\.id)) == ["answer", "noticed"] && model.needsYouCount == 6)
}

@Test @MainActor func aParkedTabStandsForItsChatsNotification() async throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [fixture.chat("captcha")]
    model.notices = [DeskNotice(threadID: "captcha", title: "Notice", detail: "")]
    #expect(model.attentionNotices.count == 1)
    try fixture.park(chat: model.state.chats[0])
    #expect(await fixture.eventually { model.browserAssist.items.first?.chatID == "captcha" })
    #expect(model.attentionNotices.isEmpty && model.needsYouCount == 1)
}

@Test @MainActor func markReadTakesTheAnswerOffThePageAndOpensNothing() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [fixture.chat("answer") { $0.unreadCompletionID = "c" }, fixture.chat("other") { $0.unreadCompletionID = "d" }]
    model.notices = [DeskNotice(threadID: "answer", title: "Ready", detail: "", completionID: "c"), DeskNotice(threadID: "other", title: "Ready", detail: "", completionID: "d")]
    model.unreadResponseItems["answer"] = "item"
    model.openAttention()
    let open = model.chatID
    model.markOverviewChatRead("answer"); model.markOverviewChatRead("missing")
    #expect(model.overviewUnreadDone.map(\.id) == ["other"] && model.notices.map(\.threadID) == ["other"])
    let chat = try #require(model.chat("answer")), readAt = try #require(chat.readAt)
    #expect(!chat.hasUnreadResponse && model.unreadResponseItems["answer"] == nil && !chat.isArchived)
    #expect(model.chatID == open && model.showingAttention)
    model.markOverviewChatRead("answer")
    #expect(model.chat("answer")?.readAt == readAt)
}

@Test @MainActor func copyingAReferenceConfirmsItAndOpensNothing() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, pasteboard = NSPasteboard.withUniqueName(), feedback = OverviewCopyFeedback()
    defer { try? FileManager.default.removeItem(at: fixture.root); pasteboard.releaseGlobally() }
    model.state.chats = [fixture.chat("one") { $0.unreadCompletionID = "c" }, fixture.chat("two")]
    model.openAttention(); model.attentionState.overviewTab = .needsYou; model.coordinator.isExpanded = true
    let chats = model.state.chats, open = model.chatID
    for chat in chats {
        feedback.copy(chat, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "switchboard-chat:\(chat.id)" && feedback.copiedChatID == chat.id)
    }
    #expect(model.state.chats == chats && model.chatID == open && model.showingAttention && model.coordinator.isExpanded)
    #expect(model.attentionState.overviewTab == .needsYou && model.overviewUnreadDone.map(\.id) == ["one"])
}

@Test @MainActor func aCardOfTheQueueDeliversItsActionOnce() async throws {
    let fixture = try OverviewFixture(), model = fixture.model, runs = RunCounter()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.overviewActions.runScript = { _, _, _ in await runs.run() }
    try fixture.write()
    model.projectOverviews.start(model: model)
    #expect(await fixture.eventually { model.projectOverviews.snapshots[fixture.project.id]?.cards.count == 3 })
    let card = try #require(model.projectOverviews.snapshots[fixture.project.id]?.cards.first { $0.id == "V-1521" })
    let request = OverviewActionRequest(projectID: fixture.project.id, cardID: card.id, actionID: "skip", digest: card.digest, input: nil)
    func submit() async -> OverviewActionRequest.Refusal? {
        do throws(OverviewActionRequest.Refusal) { try await model.overviewActions.submit(request, remote: false, bodyVisible: true); return nil } catch { return error }
    }
    async let one = submit()
    async let two = submit()
    #expect(await [one, two].compactMap { $0 } == [.busy])
    #expect(await submit() == .busy)
    // The locked card stays one row of the queue.
    #expect(model.overviewWaiting.count { $0.item.id(in: $0.project).hasSuffix(":V-1521") } == 1 && model.needsYouCount == 3)
    await runs.finish()
    #expect(await fixture.eventually { model.overviewActions.record(of: card.id, in: fixture.project.id)?.state.isActive != true })
    #expect(await runs.count == 1)
}

@Test func cardTagsSayWhatToDoInBothLanguages() {
    let tags: [(ProjectOverview.Card.Kind, String, String)] = [
        (.reply, "Ответить", "Answer"), (.browserAssist, "Помочь в браузере", "Help in browser"), (.meeting, "Встреча", "Meeting"), (.task, "Задача", "Task"),
    ]
    for (kind, russian, english) in tags { #expect(kind.tag(language: .russian) == russian && kind.tag(language: .english) == english) }
}

@Test @MainActor func aPlanShowsItsCurrentStepAndWhyItDoesNotMove() throws {
    let project = UUID()
    let steps = (1...4).map { HandoffPlanStep(id: "s\($0)", title: "Step \($0)", targetProjectID: project, targetProjectName: "app", prompt: "p", status: $0 == 1 ? .completed : .pending) }
    let plan = HandoffPlan(id: "plan", sourceChatID: "source", title: "Review", steps: steps)
    func progress(_ state: ChatState? = nil, _ change: (inout HandoffPlanControl) -> Void = { _ in }) -> OverviewPlanProgress? {
        var control = HandoffPlanControl(stepChatIDs: ["s2": "chat"])
        change(&control)
        return .make(plan, control: control, chatStates: state.map { ["chat": $0] } ?? [:], hasChat: { $0 == "chat" })
    }
    let running = try #require(progress(.inProgress(.running)))
    #expect(running.currentStepNumber == 2 && running.totalSteps == 4 && running.completedSteps == 1 && running.currentStepTitle == "Step 2")
    #expect(running.health == .running && running.mode == .manual && running.detail == nil && running.nextStep?.number == 3)
    #expect(running.steps.map(\.status) == [.completed, .open(.running), .open(.waiting), .open(.waiting)] && running.steps.map(\.chatID) == [nil, "chat", nil, nil])
    #expect(running.stepLabel == L10n.text("Шаг 2 из 4", "Step 2 of 4"))

    // The chat is active in each of these, which alone does not mean that the step works.
    #expect(progress(.done)?.health == .stopped && progress(.waiting(.reply))?.health == .stopped)
    #expect(progress(.waiting(.failed))?.health == .failed && progress(.inProgress(.limit))?.health == .running)
    #expect(progress()?.health == .waiting)
    #expect(progress { $0.stepLaunchStates["s2"] = .uncertain }?.health == .failed)
    #expect(progress { $0.stepLaunchStates["s2"] = .launching }?.health == .running)

    let automatic = progress(.inProgress(.running)) { $0.autoAdvanceEnabled = true }
    #expect(automatic?.mode == .auto)
    func paused(_ reason: HandoffPlanPauseReason, _ state: ChatState?) -> OverviewPlanProgress? {
        progress(state) { $0.autoAdvanceEnabled = true; $0.pausedReason = reason }
    }
    let byUser = HandoffPlanPauseReason.userPaused.localizedDescription()
    #expect(paused(.userPaused, .done)?.health == .stopped && paused(.userPaused, .done)?.detail == byUser)
    #expect(paused(.userPaused, nil)?.health == .waiting && paused(.userPaused, nil)?.mode == .paused(reason: byUser))
    #expect(paused(.turnFailed, .done)?.health == .failed)
    // The user continued the step by hand.
    #expect(paused(.turnFailed, .inProgress(.running))?.health == .running && paused(.turnFailed, .inProgress(.running))?.detail == nil)

    let skipped = progress { $0.skippedStepIDs = ["s2", "s4"] }
    #expect(skipped?.currentStepNumber == 3 && skipped?.nextStep == nil && skipped?.steps[1].status == .skipped)
    #expect(progress { $0.finishedAt = Date() } == nil && progress { $0.cancelledAt = Date() } == nil)
    #expect(progress { $0.skippedStepIDs = ["s2", "s3", "s4"] } == nil)

    #expect(OverviewPlanProgress.tabLink([], projectName: { _ in "app" }) == nil)
    #expect(OverviewPlanProgress.tabLink([running], projectName: { _ in "app" }) == L10n.text("План: шаг 2 из 4 · app", "Plan: step 2 of 4 · app"))
    #expect(OverviewPlanProgress.tabLink([running, running, running], projectName: { _ in "app" })?.hasSuffix(" · app +2") == true)
}

@Test @MainActor func aProjectWithPlansKeepsItsTileAndPlansFollowTheirCurrentStep() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    func step(_ id: String, in project: Project, _ status: HandoffPlanStepStatus = .pending) -> HandoffPlanStep {
        HandoffPlanStep(id: id, title: id, targetProjectID: project.id, targetProjectName: project.name, prompt: "p", status: status)
    }
    model.handoffPlans = [
        HandoffPlan(id: "one", sourceChatID: "x", title: "One", steps: [step("a", in: fixture.project), step("b", in: fixture.other)]),
        HandoffPlan(id: "two", sourceChatID: "x", title: "Two", steps: [step("c", in: fixture.project)]),
        HandoffPlan(id: "moved", sourceChatID: "x", title: "Moved", steps: [step("d", in: fixture.project, .completed), step("e", in: fixture.other)]),
        HandoffPlan(id: "finished", sourceChatID: "x", title: "Finished", steps: [step("f", in: fixture.other, .completed)]),
    ]
    func tiles() -> [OverviewTile] { model.overviewTiles(model.overviewWaiting) }
    #expect(tiles().map { $0.plans.map(\.id) } == [["one", "two"], ["moved"]])
    #expect(tiles().allSatisfy { !$0.isQuiet && $0.allRows.isEmpty })
    model.mutateHandoffPlanControl(for: "one") { $0.skippedStepIDs = ["a"] }
    #expect(tiles().map { $0.plans.map(\.id) } == [["two"], ["one", "moved"]])

    let tile = tiles()[0]
    #expect(OverviewTileView(tile: tile, isExpanded: false, model: model) != OverviewTileView(tile: tile, isExpanded: false, expandedPlanIDs: ["two"], model: model))
    #expect(DeskAttentionStore().expandedOverviewPlanIDs.isEmpty && DeskAttentionStore().overviewProjectFilter == .visible)

    // A plan waiting to start is not work; a running step is, and its chat decides.
    #expect(model.overviewProjectStatuses.allSatisfy { !$0.isActive })
    model.state.chats = [fixture.chat("run")]
    model.mutateHandoffPlanControl(for: "two") { $0.stepChatIDs = ["c": "run"] }
    #expect(tiles()[0].plans[0].health == .stopped)
    model.runs["run", default: ChatRunState()].running = true
    #expect(tiles()[0].plans[0].health == .running && model.overviewProjectStatuses.first { $0.isActive }?.id == fixture.project.id)
}

@Test @MainActor func projectStatusNamesTheLatestChatAndOpensHiddenProjects() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, now = Date()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.claudeConnected = true
    let empty = Project(path: fixture.root.appendingPathComponent("empty").path)
    var removed = Project(path: fixture.root.appendingPathComponent("removed").path)
    removed.hidden = true; removed.removed = true
    model.state.projects += [empty, removed]
    model.state.chats = [
        fixture.chat("Old work") { $0.updated = now.addingTimeInterval(-300) },
        fixture.chat("Archived work") { $0.archived = true; $0.updated = now.addingTimeInterval(-200) },
        fixture.chat("Coordinator") { $0.updated = now; $0.coordinator = true },
        fixture.chat("Fix the header", in: fixture.other) { $0.updated = now.addingTimeInterval(-100) },
    ]
    _ = model.state.hideProject(fixture.other.id)
    let statuses = model.overviewProjectStatuses
    #expect(statuses.map(\.id) == [fixture.other.id, fixture.project.id, empty.id])
    #expect(statuses.map(\.lastWork) == ["Fix the header", "Archived work", nil] && statuses.map(\.isHidden) == [true, false, false])
    #expect(statuses[1].when(now: now) == L10n.shortDate(now.addingTimeInterval(-200), now: now) && statuses[2].when() == nil)
    func filtered(_ filter: OverviewProjectFilter, _ query: String = "") -> [UUID] { OverviewProjectStatus.filtered(statuses, by: filter, query: query).map(\.id) }
    #expect(filtered(.visible) == [fixture.project.id, empty.id] && filtered(.hidden) == [fixture.other.id] && filtered(.all).count == 3)
    #expect(filtered(.all, " HEADER ") == [fixture.other.id] && filtered(.all, "empty") == [empty.id] && filtered(.visible, "header").isEmpty)

    // A hidden project has a page with its chats, but no tile.
    model.openAttention(); model.attentionState.overviewProjectID = fixture.other.id
    #expect(model.overviewProject?.id == fixture.other.id && model.overviewBack == .overview)
    #expect(model.overviewChats(for: fixture.other).map(\.id) == ["Fix the header"] && model.overviewChats.map(\.id) == ["Old work"])
    #expect(model.archivableDoneChats(["Fix the header"]) == ["Fix the header"])
    model.runs["Fix the header", default: ChatRunState()].running = true
    #expect(model.overviewProjectStatuses.first?.when() == L10n.text("сейчас", "now") && model.archivableDoneChats(["Fix the header"]).isEmpty)
    model.attentionState.overviewProjectID = removed.id
    #expect(model.overviewProject == nil)
}

@Test @MainActor func theCoordinatorStaysBetweenPagesAndLeavesTheNeedsYouTab() async throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [fixture.chat("coordinator") { $0.coordinator = true }]
    model.openAttention(); model.coordinator.isExpanded = true
    await model.coordinator.load()
    model.coordinator.transcript.replace([TranscriptItem(id: "a", kind: "assistant", text: "Ready")])
    _ = NSApplication.shared
    let host = NSHostingView(rootView: OverviewView(model: model))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.contentView = host
    func find<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
        (view as? View) ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }
    func conversation() -> TranscriptScrollView? { host.layoutSubtreeIfNeeded(); return find(TranscriptScrollView.self, in: host) }
    #expect(await fixture.eventually { conversation()?.frame.width == OverviewView.contentWidth })
    let shown = try #require(conversation()), size = shown.frame.size
    model.coordinator.composer.text = "draft"
    // A project's page has no tabs and keeps the same panel at the same size.
    model.attentionState.overviewProjectID = fixture.project.id
    try await Task.sleep(for: .milliseconds(200))
    #expect(conversation() === shown && shown.frame.size == size && model.coordinator.isExpanded)
    model.attentionState.overviewProjectID = nil; model.attentionState.overviewTab = .needsYou
    #expect(await fixture.eventually { conversation() == nil && find(ComposerTextView.self, in: host) == nil })
    model.attentionState.overviewTab = .projects
    #expect(await fixture.eventually { conversation() != nil && find(ComposerTextView.self, in: host)?.string == "draft" })
    #expect(model.coordinator.isExpanded)
}

@Test @MainActor func aRoutineQuestionThatHasACardIsShownOnceAndClosesWithIt() async throws {
    let fixture = try OverviewFixture(), model = fixture.model, center = model.projectOverviews
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    var job = ManagedJob(); job.name = "Morning search"; job.prompt = "Search"; job.projectID = fixture.project.id
    #expect(await model.saveJob(job))
    model.state.chats = [fixture.chat("routine") { $0.scheduledJobID = job.id }]
    try fixture.write()
    center.start(model: model)
    #expect(await fixture.eventually { center.snapshots[fixture.project.id]?.cards.count == 3 })
    var run = JobRun(jobID: job.id, engine: .claude, name: job.name, started: Date()); run.threadID = "routine"
    await model.recordAttention(run, status: .completed, output: "BLOCKER: V-1521 Example company: CAPTCHA\nBLOCKER: Renew the token. The search stops tomorrow.")
    // The card asks about V-1521; only the other message is listed.
    #expect(model.attention.open.count == 2 && model.overviewAttention.map(\.headline.title) == ["Renew the token."] && model.needsYouCount == 4)
    #expect(model.chatStateSignals.important == ["routine"])

    // The card is gone, so its question is settled; the other message stays.
    var text = try String(contentsOf: fixture.file, encoding: .utf8)
    text = text.replacingOccurrences(of: "V-1521", with: "V-1522")
    try Data(text.utf8).write(to: fixture.file, options: .atomic)
    await center.reread()
    #expect(await fixture.eventually { model.attention.open.count == 1 })
    #expect(model.overviewAttention.map(\.headline.title) == ["Renew the token."] && model.attention.resolved.first?.resolvedAutomatically == true)
}

@Test @MainActor func theWebClientGetsTheSamePageAndMayRunOnlyListedRoutines() async throws {
    let fixture = try OverviewFixture(), model = fixture.model, center = model.projectOverviews
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.schedulerReady = true
    var listed = ManagedJob(); listed.name = "Morning search"; listed.prompt = "Search"; listed.projectID = fixture.project.id
    var hidden = listed; hidden.id = UUID(); hidden.name = "Example cleanup"
    var foreign = listed; foreign.id = UUID(); foreign.projectID = fixture.other.id
    for job in [listed, hidden, foreign] { #expect(await model.saveJob(job)) }
    model.state.chats = [
        fixture.chat("asks") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which one?") },
        fixture.chat("routine") { $0.scheduledJobID = listed.id },
        fixture.chat("done", in: fixture.other) { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: false, summary: "Tests pass.") },
    ]
    try fixture.write()
    center.start(model: model)
    #expect(await fixture.eventually { !center.snapshots.isEmpty })

    let shared = Set([fixture.project, fixture.other].map(\.id.uuidString))
    let snapshot = await model.remoteSnapshot(projects: shared)
    let states = Dictionary(uniqueKeysWithValues: snapshot.chats.map { ($0.id, $0.state) })
    #expect(states["asks"] == RemoteChatState(section: "waiting", reason: "reply", summary: "Which one?"))
    #expect(states["routine"] == RemoteChatState(section: "done", routine: true))
    #expect(states["done"] == RemoteChatState(section: "done", summary: "Tests pass."))
    let overview = try #require(snapshot.projects[0].overview)
    #expect(overview.cards?.count == 3 && overview.routines.map(\.name) == ["Morning search"] && overview.routines[0].chat == "routine")
    #expect(snapshot.projects[1].overview == nil && snapshot.projects.allSatisfy { $0.waiting == nil })
    let listedChats = snapshot.chats.filter { $0.state?.section == "waiting" && $0.state?.ownCard != true }.count
    #expect(listedChats + (overview.cards?.count ?? 0) == model.overviewWaiting.count)

    func run(_ job: UUID, in project: Project, _ change: (inout RemoteCommand) -> Void = { _ in }) async throws -> String {
        var command = try RemoteCommand.runJob(owner: "o", device: "d", project: project.id.uuidString, job: job.uuidString)
        change(&command)
        return try await model.executeRemote(command)
    }
    await #expect(throws: RemoteFailure.self) { try await run(hidden.id, in: fixture.project) }
    await #expect(throws: RemoteFailure.self) { try await run(foreign.id, in: fixture.other) }
    await #expect(throws: RemoteFailure.self) { try await run(listed.id, in: fixture.other) }
    await #expect(throws: RemoteFailure.self) { try await run(listed.id, in: fixture.project) { $0.chat = "job:" + hidden.id.uuidString.lowercased() } }
    await #expect(throws: RemoteFailure.self) { try await run(listed.id, in: fixture.project) { $0.text = #"{"action":"delete_job"}"# } }
    #expect(model.jobLedger.runs.isEmpty)
    // No agent is registered here, so the run ends at once and leaves its record.
    #expect(try await run(listed.id, in: fixture.project) == "submitted")
    #expect(await fixture.eventually { model.jobLedger.runs.first?.jobID == listed.id })
    #expect(model.jobLedger.runs.count == 1)
}

/// Renders the page to PNG files for a visual check. Opt-in: SWITCHBOARD_OVERVIEW_CAPTURE=<folder>, and optionally
/// SWITCHBOARD_OVERVIEW_LANGUAGE=ru (one language per run, because the process keeps its first one).
@Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHBOARD_OVERVIEW_CAPTURE"] != nil))
@MainActor func overviewPageCapture() async throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: try #require(environment["SWITCHBOARD_OVERVIEW_CAPTURE"])), language = environment["SWITCHBOARD_OVERVIEW_LANGUAGE"] ?? "en"
    UserDefaults.standard.setVolatileDomain([AppLanguage.preferenceKey: language], forName: UserDefaults.argumentDomain)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let fixture = try OverviewFixture(), model = fixture.model, center = model.projectOverviews
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.claudeConnected = true; model.schedulerReady = true
    var daily = ManagedJob(); daily.name = "Morning search"; daily.projectID = fixture.project.id; daily.enabled = true; daily.nextRun = Date().addingTimeInterval(7200)
    var manual = ManagedJob(); manual.name = "Weekly report"; manual.projectID = fixture.project.id; manual.schedule = JobSchedule(rule: "")
    var run = JobRun(jobID: daily.id, engine: .claude, name: daily.name, started: Date().addingTimeInterval(-3600)); run.status = .completed; run.threadID = "routine"
    model.jobLedger.jobs = [daily, manual]; model.jobLedger.runs = [run]
    model.state.chats = [
        fixture.chat("routine") { $0.scheduledJobID = daily.id },
        fixture.chat("Overview on the web") { $0.lastTurnFailed = true; $0.recap = "Failed to authenticate. Log in again." },
        fixture.chat("Compare two offers") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which offer should I answer first?") },
        fixture.chat("Update the CV template"),
        fixture.chat("Fix the header", in: fixture.other) {
            $0.unreadCompletionID = "c"; $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: false, summary: "The header no longer overlaps the menu. Tests pass.")
        },
    ]
    model.runs["Update the CV template", default: ChatRunState()].running = true
    try fixture.write()
    center.start(model: model)
    #expect(await fixture.eventually { !center.snapshots.isEmpty })
    let captcha = try #require(center.snapshots[fixture.project.id]?.cards.first { $0.id == "V-1521" })
    var unclear = OverviewActionRecord(.init(projectID: fixture.project.id, cardID: captcha.id, actionID: "assist_open", digest: captcha.digest, input: nil), action: captcha.actions[0])
    unclear.state = .notConfirmed; unclear.message = "The handler finished, but the card did not change."; unclear.chatID = "handler"
    model.state.chats.append(fixture.chat("handler") { $0.overviewHandler = true })
    model.state.overviewActions = [unclear]
    for theme in [AppTheme.swissZinc, .midnightSlate] {
        AppThemeStore.shared.set(theme)
        for (name, project, enabled) in [("all", nil, true), ("module-on", fixture.project.id, true), ("module-off", fixture.project.id, false)] as [(String, UUID?, Bool)] {
            model.updateProjectOverview(fixture.project.id, OverviewModule(enabled: enabled))
            await center.refresh()
            model.attentionState.overviewProjectID = project
            try capture(OverviewView(model: model), size: NSSize(width: 820, height: 1700), theme, to: folder.appendingPathComponent("\(name)-\(theme.isDark ? "dark" : "light")-\(language).png"))
        }
        model.updateProjectOverview(fixture.project.id, OverviewModule(enabled: true))
        try capture(ProjectSettingsView(model: model, project: model.state.projects[0], section: .overview), size: NSSize(width: 780, height: 560), theme,
                    to: folder.appendingPathComponent("settings-\(theme.isDark ? "dark" : "light")-\(language).png"))
    }
    // The common page in a 1280x800 window next to the sidebar: six projects, three questions.
    model.updateProjectOverview(fixture.project.id, OverviewModule(enabled: false))
    await center.refresh()
    let names = ["codex-headroom-client", "job-search", "nextjs-sanity-platform", "acedia-desk-v2", "super-wiki", "psy-wiki"]
    let projects = names.map { Project(path: fixture.root.appendingPathComponent($0).path) }
    model.state.projects = projects; model.state.overviewActions = []; model.jobLedger.jobs = []; model.jobLedger.runs = []
    func asks(_ title: String, _ project: Project, _ question: String, _ context: String = "", _ options: [String] = []) -> Chat {
        fixture.chat(title, in: project) {
            $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: question, question: .init(text: question, context: context, options: options))
        }
    }
    model.state.chats = [
        asks("Find what makes the app slow", projects[0], "Start making the app faster?",
             "The agent found what slows the app down and proposes the order of work. It fixes the long chats first.", ["Start with the long chats"]),
        asks("Applications", projects[1], "Which of the two applications should be finished first?",
             "One needs a button and a check that only you can pass, the other needs a code from a letter. Both close on 26 December, so there are three days left for them.",
             ["Open the first application and fill in the form", "Open the second application and wait for the code", "Skip both applications"]),
        asks("Where the project goes next", projects[2], "Where should the trial site live?"),
        asks("Hidden behind the button", projects[3], "Is this one hidden?"),
        fixture.chat("Coordinator design with a long title that does not fit", in: projects[0]), fixture.chat("Fix the header", in: projects[0]),
    ] + (1...3).map { number in fixture.chat("Done \(number)", in: projects[0]) { $0.unreadCompletionID = "c"; $0.recap = "The change is ready." } }
      + (4...5).map { number in fixture.chat("Done \(number)", in: projects[number - 1]) { $0.unreadCompletionID = "c"; $0.updated = Date().addingTimeInterval(-90_000) } }
      + [fixture.chat("Read before", in: projects[0]) { $0.recap = "Nothing to do." }]
    for (age, index) in model.state.chats.indices.prefix(4).enumerated() {
        model.state.chats[index].updated = Date().addingTimeInterval(-60 * Double(age + 1))
        model.state.chats[index].turnCheck?.checkedUpdatedAt = model.state.chats[index].updated
    }
    for id in ["Coordinator design with a long title that does not fit", "Fix the header"] { model.runs[id, default: ChatRunState()].running = true }
    model.activity.setTurnProgress(TurnProgressState(turnID: "t", steps: (1...5).map { .init(title: "Step \($0)", status: $0 <= 3 ? .completed : $0 == 4 ? .inProgress : .pending) }), for: "Fix the header")
    let titles = ["Fix the review findings", "Long threads", "Check the queue after a restart", "Publish"]
    model.handoffPlans = [("p1", 0), ("p2", 2)].map { id, target in
        HandoffPlan(id: id, sourceChatID: "x", title: "Review findings and follow-up work", steps: titles.enumerated().map { index, title in
            HandoffPlanStep(id: "\(id)-\(index)", title: title, targetProjectID: projects[target].id, targetProjectName: index == 3 ? "super-wiki" : names[target], prompt: "p",
                            status: index == 0 ? .completed : .pending)
        })
    }
    model.mutateHandoffPlanControl(for: "p1") { $0.stepChatIDs = ["p1-1": "Fix the header"]; $0.autoAdvanceEnabled = true }
    model.mutateHandoffPlanControl(for: "p2") { $0.stepChatIDs = ["p2-1": "Where the project goes next"]; $0.autoAdvanceEnabled = true; $0.pausedReason = .turnFailed }
    _ = model.state.hideProject(projects[5].id)
    defer { InterfaceZoom.shared.set(1) }
    for (theme, zoom) in [(AppTheme.swissZinc, 1), (.midnightSlate, 1), (.swissZinc, 1.4)] as [(AppTheme, Double)] {
        AppThemeStore.shared.set(theme); InterfaceZoom.shared.set(zoom)
        for (name, project, tab) in [("tiles", nil, .projects), ("tiles-expanded", nil, .projects), ("needs-you", nil, .needsYou), ("project", projects[0].id, .projects)] as [(String, UUID?, OverviewTab)] {
            model.attentionState.overviewProjectID = project; model.attentionState.overviewTab = tab
            model.attentionState.expandedOverviewTileIDs = name == "tiles-expanded" ? [projects[0].id] : []
            model.attentionState.expandedOverviewPlanIDs = name == "tiles-expanded" ? ["p1", "p2"] : []
            model.attentionState.overviewProjectFilter = name == "tiles-expanded" ? .all : .visible
            try capture(OverviewView(model: model), size: NSSize(width: 995, height: name == "tiles-expanded" ? 1500 : 748), theme,
                        to: folder.appendingPathComponent("\(name)-\(theme.isDark ? "dark" : "light")-\(zoom)-\(language).png"))
        }
    }
    // The "Needs you" queue: nothing, only answers to read, and every kind of row, in a narrow and a wide window.
    InterfaceZoom.shared.set(1)
    model.state.projects = [fixture.project] + projects.prefix(2)
    model.updateProjectOverview(fixture.project.id, OverviewModule(enabled: true))
    model.handoffPlans = []; model.runs = [:]
    model.attentionState.overviewProjectID = nil; model.attentionState.overviewTab = .needsYou
    let answers = (1...2).map { number in fixture.chat("Finished work \(number)", in: projects[number - 1]) { $0.unreadCompletionID = "c"; $0.recap = "The change is ready. All tests pass." } }
    let question = asks("Applications", projects[1], "Which application should be finished first?", "Both close on 26 December.", ["The first one", "The second one"])
    let busy = answers + [question, fixture.chat("Failed run", in: projects[0]) { $0.lastTurnFailed = true; $0.recap = "Log in again." },
                          fixture.chat("captcha"), fixture.chat("review", in: projects[0]), fixture.chat("blocked", in: projects[0]), fixture.chat("noticed", in: projects[0])]
    for name in ["empty", "calm", "busy"] {
        model.state.chats = name == "empty" ? [] : name == "calm" ? answers : busy
        try? FileManager.default.removeItem(at: fixture.file)
        if name == "busy" {
            try fixture.write()
            try fixture.park(chat: #require(model.chat("captcha")))
            #expect(await fixture.eventually { !model.browserAssist.items.isEmpty })
            try await fixture.addPullRequestAlert(chat: "review")
            func item(_ kind: AttentionItem.Kind, _ text: String) -> AttentionItem {
                AttentionItem(kind: kind, text: text, jobID: nil, jobName: "Morning search", runID: nil, threadID: "blocked", now: Date())
            }
            var resolved = item(.blocker, "Old blocker"); resolved.resolved = Date()
            model.attention.items = [item(.blocker, "Renew the token. The search stops tomorrow."), item(.runProblem, "The run stopped before the report"),
                                     item(.quotaWait, "The run waits for the weekly limit"), resolved]
            model.notices = [DeskNotice(threadID: "noticed", title: "Chat not continued", detail: "\(names[0]) · noticed")]
        }
        await center.reread()
        for theme in [AppTheme.swissZinc, .midnightSlate] {
            AppThemeStore.shared.set(theme)
            for width in [580, 1120] {
                try capture(OverviewView(model: model), size: NSSize(width: width, height: name == "busy" ? 2100 : 500), theme,
                            to: folder.appendingPathComponent("queue-\(name)-\(width)-\(theme.isDark ? "dark" : "light")-\(language).png"))
            }
        }
    }
    AppThemeStore.shared.set(.defaultTheme)
}

/// The coordinator's panel closed and open below several important messages, in a small and a large window.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHBOARD_OVERVIEW_CAPTURE"] != nil))
@MainActor func overviewCoordinatorCapture() async throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: try #require(environment["SWITCHBOARD_OVERVIEW_CAPTURE"])), language = environment["SWITCHBOARD_OVERVIEW_LANGUAGE"] ?? "en"
    UserDefaults.standard.setVolatileDomain([AppLanguage.preferenceKey: language], forName: UserDefaults.argumentDomain)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, coordinator = model.coordinator
    defer { try? FileManager.default.removeItem(at: fixture.root); AppThemeStore.shared.set(.defaultTheme) }
    var job = ManagedJob(); job.name = "Morning search"; job.projectID = fixture.project.id
    model.jobLedger.jobs = [job]
    model.state.chats = [fixture.chat("report") { $0.scheduledJobID = job.id }, fixture.chat("Fix the header", in: fixture.other), fixture.chat("coordinator") { $0.coordinator = true }]
    func item(_ kind: AttentionItem.Kind, _ text: String, _ detail: String? = nil) -> AttentionItem {
        AttentionItem(kind: kind, text: text, detail: detail, jobID: job.id, jobName: job.name, runID: nil, threadID: "report", now: Date())
    }
    model.attention.items = [
        item(.blocker, "Log in to the job board again. The session ended during the night, so the search read only the public pages. "
             + "The saved filters and the messages from recruiters are missing from this report until you sign in. The next run is tomorrow at nine."),
        item(.runProblem, "The run stopped before the report", "The agent lost its connection twice and did not finish the search."),
        item(.quotaWait, "The run waits for the weekly limit"),
    ]
    await coordinator.load()
    coordinator.transcript.replace([
        TranscriptItem(id: "u1", kind: "user", text: "What needs me today?"),
        TranscriptItem(id: "a1", kind: "assistant", text: "Two things need you:\n\n1. **Job board**: the session ended, so sign in again before tomorrow's run.\n2. **Header**: the change is ready for a look.\n\n"
                       + "Everything else works without you. The weekly limit resets tonight and the waiting run continues by itself, so there is nothing to restart by hand."),
        TranscriptItem(id: "u2", kind: "user", text: "Start the header review"),
        TranscriptItem(id: "a2", kind: "assistant", text: "I prepared a launch card for the review. It starts when you confirm it."),
    ])
    for theme in [AppTheme.swissZinc, .nordicMist, .midnightSlate] {
        AppThemeStore.shared.set(theme)
        for size in [NSSize(width: 820, height: 748), NSSize(width: 1360, height: 860)] {
            for expanded in [false, true] {
                coordinator.isExpanded = expanded
                try capture(OverviewView(model: model), size: size, theme,
                            to: folder.appendingPathComponent("coordinator-\(theme.rawValue)-\(expanded ? "expanded" : "collapsed")-\(Int(size.width))x\(Int(size.height))-\(language).png"))
            }
        }
    }
}

@MainActor private func capture(_ view: some View, size: NSSize, _ theme: AppTheme, to file: URL) throws {
    let host = NSHostingView(rootView: view.environment(\.locale, L10n.locale).preferredColorScheme(theme.colorScheme))
    let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.appearance = theme.nsAppearance; window.contentView = host
    host.frame = NSRect(origin: .zero, size: size)
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    RunLoop.current.run(until: Date().addingTimeInterval(0.5))
    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: file)
}

@Test @MainActor func workersAndReviewsKeepAChatInProgressAndHoldARestart() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = ["coded", "stopping", "reviewed", "idle"].map { fixture.chat($0) }
    func state(_ id: String) -> ChatState? { model.overviewChats.first { $0.id == id }?.state }
    #expect(model.state.chats.allSatisfy { state($0.id) == .done } && !model.hasWorkOutsideArchiveSummaries)

    // None of these changes the saved state, so the cached list must notice them by itself.
    model.crossReviews["reviewed"] = try testCrossReview(chatID: "reviewed", root: fixture.root)
    #expect(state("reviewed") == .inProgress(.background))
    #expect(model.hasWorkOutsideArchiveSummaries && model.anyBusy && !model.readyForRestart)
    #expect(model.restartBlockers.contains(L10n.text("Идёт кросс-ревью: ", "Cross-review running: ") + "reviewed"))
    model.stopCrossReview("reviewed")
    #expect(state("reviewed") == .done && !model.hasWorkOutsideArchiveSummaries)

    model.stoppingWorkers["stopping"] = (UUID(), Task {})
    #expect(state("stopping") == .inProgress(.background))
    model.codingWorkers["coded"] = CodingWorkerRun(id: "worker", projectID: fixture.project.id)
    #expect(state("coded") == .inProgress(.running) && model.chatStateContext().background == ["coded", "stopping"])
    #expect(state("idle") == .done)
    model.codingWorkers = [:]; model.stoppingWorkers = [:]
    #expect(model.chatStateContext().background.isEmpty && state("coded") == .done)
}
