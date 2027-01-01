import AppKit
import Foundation
import SwiftUI
import Testing
import AppTranscript
@testable import AppCore
@testable import AppUI

private let exampleFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/overview/overview-v1.json")

@MainActor private struct OverviewFixture {
    let root: URL, model: WorkspaceModel, project: Project, other: Project
    var file: URL { root.appendingPathComponent("project/runtime/overview.json") }

    init(enabled: Bool = true) throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        for path in ["project/runtime", "other"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil,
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

@Test @MainActor func aTileShowsFourChatsAndCountsTheRest() throws {
    let fixture = try OverviewFixture(enabled: false), now = Date()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    func entry(_ id: String, _ state: ChatState, age: TimeInterval = 0, unread: Bool = false) -> OverviewChat {
        OverviewChat(chat: fixture.chat(id) { $0.updated = now.addingTimeInterval(-age); $0.unreadCompletionID = unread ? "c" : nil }, state: state)
    }
    let all = [entry("read", .done, age: 60), entry("done", .done, unread: true), entry("queued", .inProgress(.queued)), entry("server", .inProgress(.background)),
               entry("old run", .inProgress(.running), age: 60), entry("run", .inProgress(.running)),
               entry("reply", .waiting(.reply)), entry("approval", .waiting(.approval), age: 60)]
    #expect(OverviewChat.ordered(all).map(\.id) == ["approval", "reply", "run", "old run", "server", "queued", "done", "read"])
    // Only an answer that is already read is not in the tile.
    let tile = OverviewTile.make(fixture.project, chats: all)
    #expect(tile.rows.map(\.id) == ["approval", "reply", "run", "old run"] && tile.more == 3 && tile.waiting == 2 && !tile.isQuiet)
    #expect(tile.allRows.map(\.id).suffix(3) == ["server", "queued", "done"])
    let three = OverviewTile.make(fixture.project, chats: Array(all[1...3]))
    #expect(three.rows.map(\.id) == ["server", "queued", "done"] && three.more == 0 && three.waiting == 0)
    #expect(OverviewTile.make(fixture.project, chats: []).isQuiet && OverviewTile.make(fixture.project, chats: [all[0]]).isQuiet)
    #expect(!OverviewTile.make(fixture.project, chats: Array(all[0...1])).isQuiet)
    let asks = OverviewTile.make(fixture.project, chats: Array(all.suffix(2)), entries: 1)
    #expect(asks.rows.map(\.id) == ["approval", "reply"] && asks.more == 0 && asks.waiting == 3 && !asks.isQuiet)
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
        (.coordinatorPaused, "Продолжить чат", "Continue chat"),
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
    #expect(full.allRows.map(\.id) == (1...5).map { "run \($0)" } && full.rows == Array(full.allRows.prefix(4)) && full.more == 1)
    #expect(OverviewTileView(tile: full, isExpanded: false, model: model) != OverviewTileView(tile: full, isExpanded: true, model: model))

    #expect(model.attentionState.expandedOverviewTileIDs.isEmpty)
    model.openAttention()
    model.attentionState.expandedOverviewTileIDs = [fixture.project.id]
    #expect(model.attentionState.overviewProjectID == nil)
    model.attentionState.enterChats(); model.openAttention()
    #expect(model.attentionState.expandedOverviewTileIDs == [fixture.project.id])
    #expect(WorkspaceAttentionStore().expandedOverviewTileIDs.isEmpty)

    // Finished chats leave the tile, and with four or fewer left there is nothing to expand.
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

@Test @MainActor func anUnreadAnswerIsListedUntilTheUserReadsIt() async throws {
    let fixture = try OverviewFixture(), model = fixture.model, center = model.projectOverviews
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [
        fixture.chat("done", in: fixture.other) { $0.unreadCompletionID = "c" },
        fixture.chat("asks") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which?") },
        fixture.chat("run", in: fixture.other),
    ]
    model.runs["run", default: ChatRunState()].running = true
    func tiles() -> [OverviewTile] { model.overviewTiles(model.overviewWaiting) }
    #expect(tiles().map(\.id) == [fixture.project.id, fixture.other.id] && tiles()[1].rows.map(\.id) == ["run", "done"])
    #expect(model.overviewUnreadDone.map(\.id) == ["done"])
    // The question is counted once, by its own row.
    #expect(tiles()[0].waiting == 1 && tiles()[0].rows.map(\.id) == ["asks"] && !tiles()[0].isQuiet)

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
    model.notices = model.state.chats.filter { !["run", "answer"].contains($0.id) }.map { AppNotice(threadID: $0.id, title: "Notice", detail: "") }
    #expect(model.attentionNotices.map(\.threadID) == ["noticed"])

    let queue = model.overviewWaiting, rows = queue.map { $0.item.id(in: $0.project) }
    #expect(rows.count == 7 && Set(rows).count == rows.count && model.needsYouCount == rows.count)
    #expect(queue.compactMap(\.item.chatID).sorted() == ["asks", "blocked", "noticed", "review"])
    // The "Read" part repeats no chat of the queue; the tiles list every chat with something to do or read, and count the queue.
    #expect(model.overviewUnreadDone.map(\.id) == ["answer"])
    // Every row is on exactly one page, and the tiles count what the pages list.
    let categories = model.overviewCategories(projectID: nil)
    #expect(OverviewCategory.allCases.filter(\.needsUser).map(categories.count) == [4, 0, 2, 0, 2])
    #expect(categories.items(.notices).map(\.id) == ["notice:\(model.attentionNotices[0].id)", "unread:answer"])
    #expect(categories.shares(.notices) == [.init(projectID: fixture.project.id, count: 1), .init(projectID: fixture.other.id, count: 1)])
    #expect(model.overviewCategories(projectID: fixture.other.id).shown(needsUser: true) == [.notices] && categories.count(.working) == 1)
    let tiles = model.overviewTiles(queue)
    #expect(Set(tiles.flatMap(\.allRows).map(\.id)) == Set(model.state.chats.map(\.id)) && tiles.map(\.waiting) == [7, 0])
    model.clearAttentionNotices()
    #expect(Set(model.overviewUnreadDone.map(\.id)) == ["answer", "noticed"] && model.needsYouCount == 6)
}

@Test @MainActor func onlyADecisionWaitsForTheUserAndOperationalEventsInform() async throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, intake = model.autonomyIntake
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [fixture.chat("run")]
    let job = UUID(), project = fixture.project.id
    // Producers of an older build marked these as well.
    for (key, kind) in [("queue:p", .queueBlocked), (WorkspaceModel.breakerEpisodeKey, .breakerOpened), (WorkspaceModel.routineEpisodeKey(job), .routineFailed)] as [(String, OverviewAutonomyEvent.Kind)] {
        _ = await intake.recordOverviewEvent(.init(episodeKey: key, kind: kind, tone: .warning, title: key, projectID: project, chatID: "run", planID: "p", needsAttention: true))
    }
    _ = await intake.recordOverviewEvent(.init(episodeKey: "digest:c", kind: .digest, tone: .success, title: "Finished", projectID: fixture.other.id))
    #expect(intake.overviewEvents.count == 4 && model.needsYouCount == 0 && model.overviewAutonomyDecisions.isEmpty && !model.projectPageSnapshot(fixture.project).showsWaiting)
    #expect(model.overviewCategories(projectID: nil).count(.attention) == 0 && model.overviewCategories(projectID: project).items(.done).isEmpty)
    #expect(model.overviewCategories(projectID: nil).items(.done).count == 1)
    let told = model.coordinatorQueueSnapshot()
    #expect(told.decisions.items.isEmpty && Set(told.recentEvents.items.compactMap(\.status)) == ["queueBlocked", "breakerOpened", "routineFailed", "digest"])

    let asked = try #require(await intake.recordOverviewEvent(.init(episodeKey: "takeover:run", kind: .userDecision, tone: .warning, title: "Decide", projectID: project,
                                                                    chatID: "run", needsAttention: true)))
    #expect(model.overviewAutonomyDecisions.map(\.id) == [asked.id] && model.needsYouCount == 1 && model.projectPageSnapshot(fixture.project).showsWaiting)
    #expect(model.overviewWaiting.map(\.item.chatID) == ["run"] && model.overviewCategories(projectID: nil).count(.attention) == 1)
    #expect(model.coordinatorQueueSnapshot().decisions.items.map(\.status) == ["userDecision"])

    // The message of a failed run still waits; settling it settles the event of its routine.
    let message = AttentionItem(kind: .runProblem, text: "Failed", jobID: job, jobName: "Nightly", runID: nil, threadID: nil, now: Date())
    model.attention = try await model.attentionStore.update { $0.items = [message] }.0
    #expect(model.needsYouCount == 2)
    #expect(await model.resolveAttention(message.id))
    #expect(await fixture.eventually { intake.overviewEvents.first { $0.kind == .routineFailed }?.resolvedAt != nil } && model.needsYouCount == 1)

    intake.resolveOverviewEvent(id: asked.id)
    #expect(await fixture.eventually { model.needsYouCount == 0 })
    #expect(!model.projectPageSnapshot(fixture.project).showsWaiting && !model.overviewCategories(projectID: nil).items(.done).contains { $0.id == "event:\(asked.id)" })
    #expect(model.overviewCategories(projectID: fixture.other.id).items(.done).count == 1)

    for (kind, russian, english) in [(.manualLiveRequired, "Нужна проверка", "Check required"), (.batchFailure, "Сбой выпуска", "Release failed")] as [(OverviewAutonomyEvent.Kind, String, String)] {
        let event = try #require(await intake.recordOverviewEvent(.init(episodeKey: kind.rawValue, kind: kind, tone: .warning, title: "Release", projectID: project, needsAttention: true)))
        #expect(model.needsYouCount == 1 && model.overviewCategories(projectID: nil).count(.attention) == 1 && event.tag.title == L10n.text(russian, english))
        model.resolveAutonomyOverviewEvent(event)
        #expect(await fixture.eventually { model.needsYouCount == 0 })
    }

    model.state.autonomyCircuitBreaker = .init()
    model.state.autonomyCircuitBreaker?.trip()
    model.resetAutonomyCircuitBreaker()
    #expect(await fixture.eventually { intake.overviewEvents.first { $0.kind == .breakerOpened }?.resolvedAt != nil })

    // An incident alone is news for the page too; a write without a change is none.
    await intake.settle()
    var changes = 0
    let watch = model.overviewChanges.sink { changes += 1 }
    defer { watch.cancel() }
    await intake.refresh()
    #expect(changes == 0)
    _ = await intake.commit { try await $0.record(AutonomySignal(kind: .diagnosticError, severity: .p1, code: "x", projectID: project, detail: "Broken")) }
    #expect(intake.incidents.count == 1 && changes > 0)
}

struct OverviewCategoriesTests {
    @Test func aPageHoldsSevenItemsAndMoreNeedADeck() {
        #expect(!OverviewCategoryLayout.needsDeck(0) && !OverviewCategoryLayout.needsDeck(7) && OverviewCategoryLayout.needsDeck(8))
        let items = Array(1...16), first = OverviewCategoryLayout.page(items, 0), last = OverviewCategoryLayout.page(items, 2)
        #expect(first.items == Array(1...7) && first.count == 3 && last.items == [15, 16])
        // The items of the last page have left.
        let left = OverviewCategoryLayout.page(Array(1...7), 2), none = OverviewCategoryLayout.page([Int](), 4)
        #expect(left.index == 0 && left.count == 1 && left.items.count == 7 && none.items.isEmpty && none.index == 0 && none.count == 1)
    }

    @Test func aTileNamesTheThreeLargestShares() {
        let ids = (0..<4).map { _ in UUID() }, names = ["a", "b", "c", "d"]
        func text(_ projects: [UUID?]) -> String {
            OverviewCategories.breakdown(OverviewCategories.shares(projects)) { id in id.flatMap(ids.firstIndex).map { names[$0] } ?? "other" }
        }
        #expect(text([]) == "" && text([ids[0], ids[1], ids[1]]) == "b 2 · a 1" && text([nil, ids[2]]) == "other 1 · c 1")
        #expect(text([ids[0], ids[1], ids[2], ids[3], ids[3]]) == "d 2 · a 1 · b 1 · …")
    }

    @Test func eachCategoryHasItsPlaceAndBothLanguages() {
        let project = UUID(), now = Date()
        func event(_ key: String, _ kind: OverviewAutonomyEvent.Kind, _ tone: OverviewAutonomyEvent.Tone, needsAttention: Bool, age: TimeInterval) -> OverviewAutonomyEvent {
            .init(episodeKey: key, kind: kind, tone: tone, title: key, projectID: project, needsAttention: needsAttention, createdAt: now.addingTimeInterval(-age))
        }
        let events = [event("open", .userDecision, .warning, needsAttention: true, age: 1), event("report", .digest, .success, needsAttention: false, age: 20), event("late", .deliverables, .success, needsAttention: false, age: 5)]
            + OverviewAutonomyEvent.Kind.allCases.filter { $0 != .digest && $0 != .deliverables }.map { event("trouble-\($0)", $0, .warning, needsAttention: false, age: 3) }
        let entry = OverviewDoneEntry(id: "x", projectID: project, chatID: nil, title: "Read", at: now.addingTimeInterval(-10))
        let duplicate = AutonomyBacklogDuplicateWarning(projectID: project, projectName: "a", itemKey: "k", title: "Same", place: "", count: 2)
        let auto = AutonomyAutoReadyEntry(id: "i", projectID: project, projectName: "a", title: "Light", summary: nil, phase: .queued, branch: nil, chatID: nil, canCancel: true, updatedAt: now)
        let categories = OverviewCategories(duplicates: [duplicate], autoReady: [auto], done: [entry], events: events, workingChatProjects: [project, project],
                                            backlogDecisions: 2, incidentDecisions: 1)
        #expect(categories.shown(needsUser: true) == [.decisions, .attention] && categories.shown(needsUser: false) == [.working, .done])
        #expect(categories.count(.decisions) == 3 && categories.count(.working) == 3 && categories.items(.working).count == 1)
        #expect(categories.items(.done).map(\.id) == ["event:\(events[2].id)", "done:x", "event:\(events[1].id)"])
        for category in OverviewCategory.allCases { #expect(category.title(language: .russian) != category.title(language: .english)) }
    }

    /// More than seven items are one deck card, so the page of twenty is lower than the page of seven.
    @Test @MainActor func aFullCategoryShowsNoList() throws {
        let fixture = try OverviewFixture(enabled: false), model = fixture.model
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        _ = NSApplication.shared
        func height(_ count: Int) -> CGFloat {
            model.attention.items = (0..<count).map { AttentionItem(kind: .blocker, text: "Blocker \($0)", jobID: nil, jobName: "Nightly", runID: nil, threadID: nil, now: Date()) }
            let host = NSHostingView(rootView: OverviewCategoryPage(model: model, category: .attention, projectID: nil).frame(width: 900))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let seven = height(7), twenty = height(20)
        #expect(seven > 300 && twenty > 30 && twenty < 120, "\(seven) \(twenty)")
    }
}

@Test @MainActor func aParkedTabStandsForItsChatsNotification() async throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [fixture.chat("captcha")]
    model.notices = [AppNotice(threadID: "captcha", title: "Notice", detail: "")]
    #expect(model.attentionNotices.count == 1)
    try fixture.park(chat: model.state.chats[0])
    #expect(await fixture.eventually { model.browserAssist.items.first?.chatID == "captcha" })
    #expect(model.attentionNotices.isEmpty && model.needsYouCount == 1)
}

@Test @MainActor func markReadTakesTheAnswerOffThePageAndOpensNothing() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [fixture.chat("answer") { $0.unreadCompletionID = "c" }, fixture.chat("other") { $0.unreadCompletionID = "d" }]
    model.notices = [AppNotice(threadID: "answer", title: "Ready", detail: "", completionID: "c"), AppNotice(threadID: "other", title: "Ready", detail: "", completionID: "d")]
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
    let uuid = "8730d1ab-25c4-4835-897b-a22a3cc707a5"
    model.state.chats = [fixture.chat("one") { $0.unreadCompletionID = "c" }, fixture.chat(uuid), fixture.chat("mobile:" + uuid), fixture.chat("web:" + uuid)]
    model.openAttention(); model.attentionState.overviewTab = .category(.questions); model.coordinator.isExpanded = true
    let chats = model.state.chats, open = model.chatID
    for chat in chats {
        feedback.copy(chat, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == "switchboard-chat:\(chat.id)" && feedback.copiedChatID == chat.id)
    }
    #expect(model.state.chats == chats && model.chatID == open && model.showingAttention && model.coordinator.isExpanded)
    #expect(model.attentionState.overviewTab == .category(.questions) && model.overviewUnreadDone.map(\.id) == ["one"])
}

@Test(arguments: ["", "mobile:", "web:"], [true, false]) @MainActor
func aChatLinkOpensOnlyAnExistingChat(prefix: String, fromOverview: Bool) async throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let active = prefix + UUID().uuidString, archived = prefix + UUID().uuidString
    model.state.chats = [fixture.chat("source"), fixture.chat(active), fixture.chat(archived) { $0.archived = true }]
    func start() async throws {
        if fromOverview { model.openAttention(); model.coordinator.isExpanded = true }
        else { await model.openChat(try #require(model.chat("source"))) }
        model.error = nil
    }
    // A link, a bare ID and another letter case name the same chat.
    for raw in [active, "switchboard-chat:" + active, active.lowercased()] {
        try await start()
        model.openChatLink(raw)
        #expect(model.error == nil)
        #expect(await fixture.eventually { model.chatID == active && !model.showingAttention })
        #expect(!model.showingArchive)
    }
    try await start()
    model.openChatLink("switchboard-chat:" + archived)
    #expect(model.error == nil)
    #expect(await fixture.eventually { model.chatID == archived && model.showingArchive })
    #expect(model.isArchived(archived))

    try await start()
    let open = model.chatID, count = model.state.chats.count
    model.openChatLink("switchboard-chat:" + prefix + UUID().uuidString)
    #expect(model.error == L10n.text("Чат не найден. Возможно, он удалён.", "Chat not found. It may have been deleted."))
    #expect(model.chatID == open && model.showingAttention == fromOverview && model.state.chats.count == count)

    model.configuringBrowserChats = [active]
    model.openChatLink(active)
    #expect(model.error == L10n.text("Чат сейчас изменяется. Попробуй ещё раз чуть позже.", "The chat is being changed. Try again in a moment."))
    #expect(model.chatID == open && model.showingAttention == fromOverview)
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
        return .make(plan, control: control, chatStates: state.map { ["chat": $0] } ?? [:],
                     chat: { $0 == "chat" ? Chat(id: $0, projectID: project, title: $0, model: "m") : nil })
    }
    let running = try #require(progress(.inProgress(.running)))
    #expect(running.currentStepNumber == 2 && running.totalSteps == 4 && running.completedSteps == 1 && running.currentStepTitle == "Step 2")
    #expect(running.health == .running && running.mode == .manual && running.detail == nil && running.nextStep?.number == 3)
    #expect(running.steps.map(\.status) == [.completed, .open(.running), .open(.waiting), .open(.waiting)] && running.steps.map(\.chatID) == [nil, "chat", nil, nil])
    #expect(running.stepLabel == L10n.text("Шаг 2 из 4", "Step 2 of 4"))

    // The chat is active in each of these, which alone does not mean that the step works.
    #expect(progress(.done)?.health == .stopped && progress(.waiting(.reply))?.health == .waitingForUser)
    #expect(progress(.waiting(.failed))?.health == .failed && progress(.inProgress(.limit))?.health == .running)
    #expect(progress()?.health == .waiting)
    #expect(progress { $0.stepLaunchStates["s2"] = .uncertain }?.health == .failed)
    #expect(progress { $0.stepLaunchStates["s2"] = .launching }?.health == .running)
    // The launch is not confirmed, but its chat works or asks: the plan must not be closed under it.
    #expect(progress(.inProgress(.running)) { $0.stepLaunchStates["s2"] = .uncertain }?.canClose == false)
    #expect(progress(.waiting(.approval)) { $0.autoAdvanceEnabled = true; $0.pausedReason = .turnFailed }?.health == .waitingForUser)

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

    func chip(_ plans: [OverviewPlanProgress]) -> String? { OverviewTile.make(Project(path: "/tmp/app"), chats: [], plans: plans).planChip }
    #expect(chip([]) == nil && chip([running]) == L10n.text("план 2/4", "plan 2/4"))
    #expect(chip([running, running, running]) == L10n.text("план 2/4 +2", "plan 2/4 +2"))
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
    model.state.chats = [fixture.chat("x")]
    func tiles() -> [OverviewTile] { model.overviewTiles(model.overviewWaiting) }
    #expect(tiles().map { $0.plans.map(\.id) } == [["one", "two"], ["moved"]])
    #expect(tiles().allSatisfy { !$0.isQuiet && $0.allRows.isEmpty })
    model.mutateHandoffPlanControl(for: "one") { $0.skippedStepIDs = ["a"] }
    #expect(tiles().map { $0.plans.map(\.id) } == [["two"], ["one", "moved"]])

    #expect(tiles().map(\.planChip) == [L10n.text("план 1/1", "plan 1/1"), L10n.text("план 2/2 +1", "plan 2/2 +1")])
    #expect(WorkspaceAttentionStore().expandedOverviewPlanIDs.isEmpty)

    // A plan waiting to start is not work; a running step is, and its chat decides.
    #expect(tiles().flatMap(\.plans).allSatisfy { $0.health == .waiting })
    model.state.chats = [fixture.chat("run")]
    model.mutateHandoffPlanControl(for: "two") { $0.stepChatIDs = ["c": "run"] }
    #expect(tiles()[0].plans[0].health == .stopped)
    model.runs["run", default: ChatRunState()].running = true
    #expect(tiles()[0].plans[0].health == .running && tiles()[0].allRows.map(\.id) == ["run"])
}

@Test @MainActor func aStepReportedAsNotDoneIsNotProgress() throws {
    let project = UUID()
    let results: [HandoffPlanStepResult?] = [.notDone, .done, nil]
    let steps = results.enumerated().map { index, result in
        HandoffPlanStep(id: "s\(index)", title: "S", targetProjectID: project, targetProjectName: "app", prompt: "p", status: result == nil ? .pending : .completed, result: result)
    }
    let plan = HandoffPlan(id: "plan", sourceChatID: "source", title: "Review", steps: steps)
    let progress = try #require(OverviewPlanProgress.make(plan, control: HandoffPlanControl(), chatStates: [:], chat: { _ in nil }))
    #expect(progress.completedSteps == 1 && progress.currentStepNumber == 3)
    #expect(progress.steps.map(\.status) == [.completedNotDone, .completed, .open(.waiting)])
}

@Test @MainActor func thePointerMovesNothingInARow() throws {
    let fixture = try OverviewFixture(enabled: false)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    _ = NSApplication.shared
    let chat = fixture.chat("row")
    func frames(hovering: Bool, compact: Bool, status: [String], trailing: CGFloat, width: CGFloat) -> [String: CGRect] {
        var frames: [String: CGRect] = [:]
        func measured(_ name: String, _ view: some View) -> some View {
            view.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frames[name] = $0 }
        }
        let host = NSHostingView(rootView: VStack(alignment: .leading, spacing: 0) {
            measured("row", OverviewChatRowButton(chat: chat, style: OverviewCardStyle(wash: .clear, compact: compact), alignment: compact ? .center : .top,
                                                  trailing: trailing, hovering: hovering, help: "") {} content: {
                measured("title", Text(verbatim: String(repeating: "A long title of a step ", count: 8)).font(.ui(.caption)).lineLimit(compact ? 1 : 2))
            } status: {
                ForEach(status, id: \.self) { text in measured(text, Text(verbatim: text).font(.ui(.caption)).lineLimit(1).fixedSize()) }
            })
            measured("neighbor", Text(verbatim: "Next"))
        }.frame(width: width))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false; window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        return frames
    }
    // A step's row without a status, with a short one, with two, and a project page's row with room for the archive button.
    for (compact, status, trailing) in [(true, [], 0), (true, ["1m"], 0), (true, ["Not done", "another-project"], 0), (false, ["Done yesterday"], 34)] as [(Bool, [String], CGFloat)] {
        for width: CGFloat in [260, 700] {
            let rest = frames(hovering: false, compact: compact, status: status, trailing: trailing, width: width)
            #expect(rest.count == 3 + status.count)
            #expect(frames(hovering: true, compact: compact, status: status, trailing: trailing, width: width) == rest)
            if status.count == 2, let first = rest[status[0]], let second = rest[status[1]] { #expect(first.maxX <= second.minX) }
        }
    }
}

/// Plans in the fixture's own folders, so closing touches no real cards.
@MainActor private func planFixture(_ plans: [HandoffPlan], chats: [Chat] = [], in fixture: OverviewFixture) throws -> WorkspaceModel {
    let model = fixture.model, encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    model.handoffPlansDirectory = fixture.root.appendingPathComponent("handoff-plans")
    model.handoffProposalDirectory = fixture.root.appendingPathComponent("handoff-proposals")
    for folder in [model.handoffPlansDirectory, model.handoffProposalDirectory] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    for plan in plans { try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory)) }
    model.state.chats = chats
    model.refreshHandoffPlans()
    return model
}

@Test @MainActor func completedPlansStayWithTheirProjectAndNameUnfinishedWork() throws {
    let fixture = try OverviewFixture(enabled: false), now = Date(timeIntervalSince1970: 1_798_000_000)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    func plan(_ title: String, _ projects: [Project], daysAgo: Double = 0, summaries: [String?] = [], results: [HandoffPlanStepResult?] = []) -> HandoffPlan {
        let date = now.addingTimeInterval(-daysAgo * 86_400)
        let steps = projects.enumerated().map { index, project in
            HandoffPlanStep(title: "S\(index + 1)", targetProjectID: project.id, targetProjectName: project.name, prompt: "p", status: .completed,
                            result: index < results.count ? results[index] : nil, summary: index < summaries.count ? summaries[index] : nil, completedAt: date)
        }
        return HandoffPlan(sourceChatID: "x", title: title, steps: steps, createdAt: date, updatedAt: date)
    }
    let app = fixture.project, other = fixture.other, gone = Project(path: fixture.root.appendingPathComponent("gone").path)
    let clean = plan("Clean", [app, other, app]), older = plan("Older", [app], daysAgo: 2), tie = plan("Tie", [app, other], daysAgo: 1)
    // Only the reported result counts; the words of a summary never do.
    let notDone = plan("Not done", [app, app, app], daysAgo: 3, summaries: ["The live check is not done", "Шаг не выполнен: старая запись", "Ready"],
                       results: [.done, nil, .notDone])
    let failed = plan("Failed", [app], daysAgo: 4), skipped = plan("Skipped", [app, app], daysAgo: 5), cancelled = plan("Cancelled", [app])
    let deleted = plan("Deleted", [gone], daysAgo: 6)
    let model = try planFixture([clean, older, tie, notDone, failed, skipped, cancelled, deleted],
                                chats: [fixture.chat("broken") { $0.lastTurnFailed = true }], in: fixture)
    model.mutateHandoffPlanControl(for: failed.id) { $0.stepChatIDs = [failed.steps[0].id: "broken"] }
    model.mutateHandoffPlanControl(for: skipped.id) { $0.skippedStepIDs = [skipped.steps[1].id] }
    model.mutateHandoffPlanControl(for: cancelled.id) { $0.cancelledAt = now }

    let completed = model.overviewCompletedPlans
    #expect(completed.map(\.title) == ["Clean", "Tie", "Older", "Not done", "Failed", "Skipped", "Deleted"])
    #expect(completed.map(\.projectID) == [app.id, other.id, app.id, app.id, app.id, app.id, gone.id])
    #expect(completed.map(\.hasIssues) == [false, false, false, true, true, true, false])
    #expect(completed[0].finishedAt == now && completed[0].statusLabel == L10n.text("Выполнен, 3 из 3", "Completed, 3 of 3"))
    #expect(completed[3].steps.map(\.status) == [.completed, .completed, .completedNotDone])
    #expect(completed[3].statusLabel == L10n.text("Завершён не полностью, 2 из 3", "Finished with issues, 2 of 3"))
    #expect(completed[4].steps.map(\.status) == [.completedNotDone] && completed[4].steps[0].chatID == "broken")
    #expect(completed[5].steps.map(\.status) == [.completed, .skipped])
    #expect(notDone.completedCount(control: nil) == 2 && notDone.isFinished(control: nil))
    #expect(HandoffPlanPopover.statusLabel(.completed, .notDone) == L10n.text("Не выполнен", "Not done"))
    #expect([nil, .done].allSatisfy { HandoffPlanPopover.statusLabel(.completed, $0) == L10n.text("Готов", "Done") })
    var member = fixture.chat("member")
    member.handoffPlanRef = HandoffPlanRef(planID: notDone.id, stepID: notDone.steps[2].id)
    let remote = try #require(model.remoteHandoffPlan(for: member))
    #expect(remote.steps.map(\.result) == ["done", nil, "not_done"] && remote.completedCount == 2)

    // A completed plan is no work in progress: only the plan archive of its project has it.
    #expect(model.overviewTiles([]).first { $0.id == other.id }?.isQuiet == true)
    #expect(model.overviewUnfinishedPlans().isEmpty && model.overviewTiles([]).allSatisfy(\.plans.isEmpty))
    let archived = model.overviewArchivedPlans(for: app.id), page = model.projectPageSnapshot(app)
    #expect(archived.map(\.title) == ["Clean", "Older", "Not done", "Failed", "Skipped"] && archived.allSatisfy { $0.isCompleted && !$0.isClosed && !$0.canRestore })
    #expect(archived[0].archivedAt == now && archived[3].steps.map(\.chatID) == ["broken"])
    #expect(page.activePlans.isEmpty && page.archivedPlanCount == 5 && model.overviewArchivedPlans(for: other.id).map(\.title) == ["Tie"])
    #expect(model.handoffPlanLogLines().contains { $0.hasPrefix("Handoff plan \(clean.id.prefix(8)) [\(app.name)] completed 3/3 ") })
}

@Test @MainActor func oldPlansLeaveTheWorkInProgressUnlessTheyRunOrWaitForTheUser() throws {
    let fixture = try OverviewFixture(enabled: false), now = Date(), day: TimeInterval = 86_400
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    func plan(_ title: String, source: String, daysAgo: Double, started: Bool = false) -> HandoffPlan {
        let steps = (1...2).map { HandoffPlanStep(title: "S\($0)", targetProjectID: fixture.project.id, targetProjectName: "p", prompt: "p", status: started && $0 == 1 ? .completed : .pending) }
        let date = now.addingTimeInterval(-daysAgo * day)
        return HandoffPlan(sourceChatID: source, title: title, steps: steps, createdAt: date, updatedAt: date)
    }
    let fresh = plan("Fresh", source: "live", daysAgo: 6), idle = plan("Idle", source: "live", daysAgo: 8)
    let archived = plan("Archived", source: "archived", daysAgo: 1), missing = plan("Missing", source: "none", daysAgo: 1)
    let started = plan("Started", source: "archived", daysAgo: 1, started: true), touched = plan("Touched", source: "none", daysAgo: 30, started: true)
    let running = plan("Running", source: "none", daysAgo: 30, started: true), asking = plan("Asking", source: "none", daysAgo: 30, started: true)
    let old = now.addingTimeInterval(-20 * day)
    let model = try planFixture([fresh, idle, archived, missing, started, touched, running, asking], chats: [
        fixture.chat("live"), fixture.chat("archived") { $0.archived = true }, fixture.chat("touched") { $0.updated = now.addingTimeInterval(-2 * day) },
        fixture.chat("running") { $0.updated = old }, fixture.chat("asking") { $0.updated = old },
    ], in: fixture)
    for (plan, chat) in [(touched, "touched"), (running, "running"), (asking, "asking")] {
        model.mutateHandoffPlanControl(for: plan.id) { $0.stepChatIDs = [plan.steps[1].id: chat] }
    }
    model.runs["running", default: ChatRunState()].running = true
    model.pending = [PendingAction(interaction: AgentInteraction(id: UUID(), session: .init(connection: .appClaude, nativeID: "asking"), turn: "t",
                                                                 kind: .approval(canAllow: true), reason: nil, details: "rm"), threadID: "asking")]

    func plans(_ later: Double = 0) -> [String: OverviewPlanProgress] {
        Dictionary(uniqueKeysWithValues: model.overviewUnfinishedPlans(now: now.addingTimeInterval(later * day)).map { ($0.title, $0) })
    }
    let today = plans()
    #expect(today.compactMapValues(\.staleReason) == ["Idle": .inactiveForWeek, "Archived": .neverLaunchedInArchivedChat, "Missing": .neverLaunchedInArchivedChat])
    #expect(today["Touched"]?.health == .stopped && today["Running"]?.health == .running && today["Asking"]?.health == .waitingForUser)
    #expect(Set(today.values.filter { !$0.canClose }.map(\.title)) == ["Running", "Asking"])
    #expect(Set(model.overviewPlans.map(\.title)) == ["Fresh", "Started", "Touched", "Running", "Asking"])
    // The live source chat does not keep a plan that never started; a working or asking step does.
    #expect(Set(plans(10).values.filter(\.isOld).map(\.title)) == ["Fresh", "Idle", "Archived", "Missing", "Started", "Touched"])

    #expect(!model.closeHandoffPlan(running.id) && !model.closeHandoffPlan(asking.id) && !model.canCloseHandoffPlan(running.id))
    #expect(Set(model.closeHandoffPlans([idle.id, archived.id, running.id, asking.id])) == [idle.id, archived.id])
    #expect(plans().values.filter { $0.closedAt != nil }.count == 2 && plans()["Running"]?.closedAt == nil)
    let lines = model.handoffPlanLogLines()
    #expect(lines.count == 8 && lines.contains { $0.hasPrefix("Handoff plan \(idle.id.prefix(8)) ") && $0.contains(" closed 0/2 ") }
            && lines.contains { $0.contains(" stale:neverLaunchedInArchivedChat 0/2 ") && $0.hasSuffix("Missing") })
}

@Test @MainActor func oldPlansMoveToThePlanArchiveOfTheirProjectAndComeBack() throws {
    let fixture = try OverviewFixture(enabled: false), now = Date(), project = fixture.project
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    func plan(_ title: String, daysAgo: Double, in target: Project? = nil, status: HandoffPlanStepStatus = .pending, replaced: Bool = false) -> HandoffPlan {
        let date = now.addingTimeInterval(-daysAgo * 86_400), target = target ?? project
        let step = HandoffPlanStep(title: "Step of \(title)", targetProjectID: target.id, targetProjectName: target.name, prompt: "p", status: status,
                                   completedAt: status == .completed ? date : nil)
        var plan = HandoffPlan(sourceChatID: "live", title: title, steps: [step], createdAt: date, updatedAt: date)
        if replaced { plan.replacedAt = date; plan.replacedByID = "new" }
        return plan
    }
    let active = plan("Active", daysAgo: 1), stale = plan("Stale", daysAgo: 9), done = plan("Done", daysAgo: 2, status: .completed)
    let replaced = plan("Replaced", daysAgo: 3, replaced: true), elsewhere = plan("Elsewhere", daysAgo: 10, in: fixture.other)
    let model = try planFixture([active, stale, done, replaced, elsewhere], chats: [fixture.chat("live")], in: fixture)
    func archive() -> [OverviewArchivedPlan] { model.overviewArchivedPlans(for: project.id) }
    func page() -> ProjectPageSnapshot { model.projectPageSnapshot(project) }

    #expect(archive().map(\.title) == ["Done", "Replaced", "Stale"] && archive().map(\.isCompleted) == [true, false, false])
    #expect(archive().map(\.isClosed) == [false, true, false] && archive().map(\.canRestore) == [false, true, false])
    #expect(page().activePlans.map(\.title) == ["Active"] && page().archivedPlanCount == 3)
    #expect(model.overviewArchivedPlans(for: fixture.other.id).map(\.title) == ["Elsewhere"])
    // With time the active plan grows old too.
    #expect(model.overviewArchivedPlans(for: project.id, now: now.addingTimeInterval(8 * 86_400)).map(\.title) == ["Active", "Done", "Replaced", "Stale"])

    #expect(model.closeHandoffPlan(active.id))
    #expect(page().activePlans.isEmpty && page().archivedPlanCount == 4 && archive().first?.title == "Active" && archive().first?.canRestore == true)
    #expect(model.restoreHandoffPlan(active.id))
    #expect(page().activePlans.map(\.title) == ["Active"] && page().archivedPlanCount == 3 && !archive().contains { $0.id == active.id })

    func found(_ query: String) -> [String] { archive().filter { $0.matches(query: query) }.map(\.title) }
    #expect(found("  ").count == 3 && found(" STALE ") == ["Stale"] && found("step of rep") == ["Replaced"] && found("Active").isEmpty)
}

@Test @MainActor func backFromThePlanArchiveLeadsToTheProject() async throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, project = fixture.project
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let step = fixture.chat("step"), archived = fixture.chat("archived") { $0.archived = true }
    model.state.chats = [step, archived]
    model.openOverviewProject(project.id)
    #expect(model.showingAttention && model.overviewBack == .overview && !model.attentionState.overviewShowingPlanArchive)
    model.openOverviewPlanArchive(for: project.id)
    #expect(model.showingAttention && model.overviewProject == project && model.overviewBack == .project(project))
    // A step's chat goes back to the plan archive, an archived one through the chat archive.
    await model.openChat(step)
    #expect(!model.showingAttention && model.overviewBack == .planArchive(project))
    model.goBackInOverview()
    #expect(model.showingAttention && model.attentionState.overviewShowingPlanArchive)
    await model.openChat(archived)
    #expect(model.overviewBack == .archive)
    model.goBackInOverview()
    #expect(model.showingArchive && model.overviewBack == .planArchive(project))
    model.goBackInOverview()
    #expect(model.showingAttention && model.overviewBack == .project(project))
    model.goBackInOverview()
    #expect(model.showingAttention && model.overviewProject == project && !model.attentionState.overviewShowingPlanArchive && model.overviewBack == .overview)
    // All projects and another project's page start without the archive.
    model.openOverviewPlanArchive(for: project.id); model.openAttention()
    #expect(model.overviewBack == nil && !model.attentionState.overviewShowingPlanArchive)
    model.openOverviewPlanArchive(for: project.id); model.openOverviewProject(fixture.other.id)
    #expect(model.overviewProject == fixture.other && model.overviewBack == .overview)
}

@Test @MainActor func aClosedPlanWithdrawsItsCardSurvivesARestartAndComesBack() async throws {
    let fixture = try OverviewFixture(enabled: false), source = fixture.chat("source")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let steps = [HandoffPlanStepStatus.staged, .pending].enumerated().map { index, status in
        HandoffPlanStep(title: "S\(index + 1)", targetProjectID: fixture.project.id, targetProjectName: "project", prompt: "p", status: status)
    }
    let plan = HandoffPlan(sourceChatID: source.id, title: "Closable", steps: steps)
    let model = try planFixture([plan], chats: [source], in: fixture), card = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: steps[0].id)
    let file = HandoffPlanStore.planURL(id: plan.id, directory: model.handoffPlansDirectory), saved = try Data(contentsOf: file)
    model.mutateHandoffPlanControl(for: plan.id) { $0.autoAdvanceEnabled = true; $0.pausedReason = .userPaused }
    #expect(model.handoffProposals.map(\.id) == [card] && model.isChatProtectedByActiveHandoffPlan(source))

    #expect(model.closeHandoffPlan(plan.id))
    let control = model.handoffPlanControl(for: plan.id)
    #expect(control.closedAt != nil && control.cancelledAt == nil && !control.autoAdvanceEnabled)
    #expect(try model.handoffProposals.isEmpty && !model.isChatProtectedByActiveHandoffPlan(source) && Data(contentsOf: file) == saved)
    #expect(model.overviewPlans.isEmpty && model.overviewUnfinishedPlans().map(\.isOld) == [true] && !model.canCloseHandoffPlan(plan.id))
    #expect(!model.restoreHandoffPlanStep(planID: plan.id, stepID: steps[0].id) && model.stageNextHandoffPlanStep(planID: plan.id, currentStepID: steps[0].id) == nil)
    let remote = try #require(model.remoteHandoffPlan(for: source))
    #expect(remote.closed == true && remote.finished == true && remote.cancelled == nil && remote.autoAdvanceEnabled == nil && remote.pausedReason == nil)

    await model.flushPersist()
    let reopened = WorkspaceModel(store: AppStore(file: fixture.root.appendingPathComponent("store.sqlite")), summaryResources: nil,
                             jobStore: JobStore(file: fixture.root.appendingPathComponent("jobs.json")))
    reopened.state = try await AppStore(file: fixture.root.appendingPathComponent("store.sqlite")).load()
    reopened.handoffPlansDirectory = model.handoffPlansDirectory; reopened.handoffProposalDirectory = model.handoffProposalDirectory
    reopened.refreshHandoffPlans()
    #expect(reopened.handoffPlanControl(for: plan.id).closedAt != nil && reopened.handoffProposals.isEmpty && reopened.overviewPlans.isEmpty)

    #expect(reopened.restoreHandoffPlan(plan.id) && !reopened.restoreHandoffPlan(plan.id))
    #expect(reopened.handoffProposals.map(\.id) == [card] && reopened.overviewPlans.map(\.id) == [plan.id])
    #expect(!reopened.handoffPlanControl(for: plan.id).autoAdvanceEnabled && reopened.remoteHandoffPlan(for: source)?.closed == nil)
}

@Test @MainActor func aReplacedPlanIsAnOldPlanAlsoAfterARestart() async throws {
    let fixture = try OverviewFixture(enabled: false), source = fixture.chat("source")
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let step = HandoffPlanStep(title: "S1", targetProjectID: fixture.project.id, targetProjectName: "project", prompt: "p", status: .staged)
    var plan = HandoffPlan(sourceChatID: source.id, title: "Outdated", steps: [step])
    plan.replacedAt = Date(timeIntervalSince1970: 1_798_000_000); plan.replacedByID = "new"
    func isReplaced(_ progress: OverviewPlanProgress?) -> Bool {
        progress?.isOld == true && progress?.isReplaced == true && progress?.canClose == false && progress?.closedAt == plan.replacedAt
            && progress?.reason == L10n.text("Заменён", "Replaced")
    }
    // Before the app has handled the replacement.
    #expect(isReplaced(.make(plan, control: HandoffPlanControl(), chatStates: [:], chat: { _ in source })))

    let model = try planFixture([plan], chats: [source], in: fixture)
    #expect(model.overviewPlans.isEmpty && isReplaced(model.overviewUnfinishedPlans().first) && model.handoffProposals.isEmpty)
    #expect(model.handoffPlanLogLines().contains { $0.contains(" replaced 0/1 ") })

    await model.flushPersist()
    let store = AppStore(file: fixture.root.appendingPathComponent("store.sqlite"))
    let reopened = WorkspaceModel(store: store, summaryResources: nil, jobStore: JobStore(file: fixture.root.appendingPathComponent("jobs.json")))
    reopened.state = try await store.load()
    reopened.handoffPlansDirectory = model.handoffPlansDirectory; reopened.handoffProposalDirectory = model.handoffProposalDirectory
    #expect(reopened.handoffPlanControl(for: plan.id).replacedAt == plan.replacedAt)
    reopened.refreshHandoffPlans()
    #expect(isReplaced(reopened.overviewUnfinishedPlans().first) && reopened.handoffProposals.isEmpty)
    #expect(reopened.restoreHandoffPlan(plan.id))
    reopened.refreshHandoffPlans()
    #expect(reopened.overviewPlans.map(\.id) == [plan.id] && reopened.overviewPlans.first?.isReplaced == false && reopened.handoffProposals.count == 1)
}

@Test @MainActor func aHiddenProjectHasAPageButNoTile() throws {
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
    // The projects without work come last in the left column and have no tile in the center.
    let tiles = model.overviewTiles(model.overviewWaiting)
    #expect(tiles.map(\.id) == [fixture.project.id, empty.id] && tiles.allSatisfy { $0.isQuiet && $0.waiting == 0 })

    // A hidden project has a page with its chats, but no tile.
    model.openAttention(); model.attentionState.overviewProjectID = fixture.other.id
    #expect(model.overviewProject?.id == fixture.other.id && model.overviewBack == .overview)
    #expect(model.overviewChats(for: fixture.other).map(\.id) == ["Fix the header"] && model.overviewChats.map(\.id) == ["Old work"])
    #expect(model.archivableDoneChats(["Fix the header"]) == ["Fix the header"])
    model.runs["Fix the header", default: ChatRunState()].running = true
    #expect(model.overviewTiles(model.overviewWaiting).allSatisfy(\.isQuiet) && model.archivableDoneChats(["Fix the header"]).isEmpty)
    model.attentionState.overviewProjectID = removed.id
    #expect(model.overviewProject == nil)
}

@Test @MainActor func theCoordinatorStaysOnEveryPageAndTab() async throws {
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
    // A project's page keeps the same panel at the same size.
    model.attentionState.overviewProjectID = fixture.project.id
    try await Task.sleep(for: .milliseconds(200))
    #expect(conversation() === shown && shown.frame.size == size && model.coordinator.isExpanded)
    model.attentionState.overviewProjectID = nil; model.attentionState.overviewTab = .category(.questions)
    try await Task.sleep(for: .milliseconds(200))
    #expect(conversation() === shown && shown.frame.size == size && find(ComposerTextView.self, in: host)?.string == "draft")
    model.openOverviewPlanArchive(for: fixture.project.id)
    try await Task.sleep(for: .milliseconds(200))
    #expect(conversation() === shown && find(ComposerTextView.self, in: host)?.string == "draft")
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

@Test @MainActor func theWebClientGetsTheSamePageAndRunsRoutinesOnlyInTheirOwnProject() async throws {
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
    // The Routines page lists every routine, also one that Overview hides.
    #expect(snapshot.projects.map { $0.routines?.map(\.name) } == [["Morning search", "Example cleanup"], ["Morning search"]])
    await #expect(throws: RemoteFailure.self) { try await run(foreign.id, in: fixture.project) }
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
    let names = ["workspace-repo", "job-search", "nextjs-sanity-platform", "acedia-desk-v2", "super-wiki", "psy-wiki"]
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
    // The plan archive: a completed, a closed and two stale plans.
    model.handoffPlans += ["p3", "p4", "p5", "p6"].map { id in
        let date = Date().addingTimeInterval(-10 * 86_400)
        return HandoffPlan(id: id, sourceChatID: "x", title: "Earlier work \(id)", steps: titles.enumerated().map { index, title in
            HandoffPlanStep(id: "\(id)-\(index)", title: title, targetProjectID: projects[0].id, targetProjectName: names[0], prompt: "p", status: id == "p3" ? .completed : .pending)
        }, createdAt: date, updatedAt: date)
    }
    model.mutateHandoffPlanControl(for: "p3") { $0.stepChatIDs = ["p3-0": "Read before"] }
    model.mutateHandoffPlanControl(for: "p4") { $0.closedAt = Date() }
    model.mutateHandoffPlanControl(for: "p1") { $0.stepChatIDs = ["p1-1": "Fix the header"]; $0.autoAdvanceEnabled = true }
    model.mutateHandoffPlanControl(for: "p2") { $0.stepChatIDs = ["p2-1": "Where the project goes next"]; $0.autoAdvanceEnabled = true; $0.pausedReason = .turnFailed }
    _ = model.state.hideProject(projects[5].id)
    defer { InterfaceZoom.shared.set(1) }
    for (theme, zoom) in [(AppTheme.swissZinc, 1), (.midnightSlate, 1), (.swissZinc, 1.4)] as [(AppTheme, Double)] {
        AppThemeStore.shared.set(theme); InterfaceZoom.shared.set(zoom)
        for (name, project, tab) in [("home", nil, .home), ("tiles", nil, .category(.working)), ("tiles-expanded", nil, .category(.working)), ("questions", nil, .category(.questions)),
                                     ("project", projects[0].id, .home), ("plan-archive", projects[0].id, .home)] as [(String, UUID?, OverviewTab)] {
            model.attentionState.overviewProjectID = project; model.attentionState.overviewTab = tab
            model.attentionState.overviewShowingPlanArchive = name == "plan-archive"
            model.attentionState.expandedOverviewTileIDs = name == "tiles-expanded" ? [projects[0].id] : []
            model.attentionState.expandedOverviewPlanIDs = name == "project" ? ["p1"] : name == "plan-archive" ? ["p3"] : []
            try capture(OverviewView(model: model), size: NSSize(width: 995, height: name == "tiles-expanded" ? 1500 : 748), theme,
                        to: folder.appendingPathComponent("\(name)-\(theme.isDark ? "dark" : "light")-\(zoom)-\(language).png"))
        }
    }
    // The home page and the pages of its categories: nothing, only answers to read, and every kind of row, in a narrow and a wide window.
    InterfaceZoom.shared.set(1)
    model.state.projects = [fixture.project] + projects.prefix(2)
    model.updateProjectOverview(fixture.project.id, OverviewModule(enabled: true))
    model.handoffPlans = []; model.runs = [:]
    model.attentionState.overviewProjectID = nil; model.attentionState.overviewTab = .category(.questions)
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
            model.notices = [AppNotice(threadID: "noticed", title: "Chat not continued", detail: "\(names[0]) · noticed")]
        }
        await center.reread()
        for theme in [AppTheme.swissZinc, .midnightSlate] {
            AppThemeStore.shared.set(theme)
            for width in [580, 1120] {
                for (page, tab) in [("home", .home), ("questions", .category(.questions)), ("attention", .category(.attention)), ("notices", .category(.notices))] as [(String, OverviewTab)] {
                    model.attentionState.overviewTab = tab
                    try capture(OverviewView(model: model), size: NSSize(width: width, height: name == "busy" ? 1100 : 500), theme,
                                to: folder.appendingPathComponent("queue-\(name)-\(page)-\(width)-\(theme.isDark ? "dark" : "light")-\(language).png"))
                }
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

@Test @MainActor func cachedPlansFollowThePlansTheirControlsAndTheirChats() throws {
    let fixture = try OverviewFixture(enabled: false)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    func plan(_ title: String) -> HandoffPlan {
        HandoffPlan(sourceChatID: "source", title: title, steps: (1...2).map {
            HandoffPlanStep(title: "S\($0)", targetProjectID: fixture.project.id, targetProjectName: "project", prompt: "p")
        })
    }
    let first = plan("First"), second = plan("Second")
    let model = try planFixture([first], chats: [fixture.chat("source"), fixture.chat("step")], in: fixture)
    #expect(model.overviewUnfinishedPlans().map(\.title) == ["First"] && model.overviewCompletedPlans.isEmpty)
    let key = try #require(model.overviewCompletedPlansCache?.key)
    #expect(model.overviewCompletedPlans.isEmpty && model.overviewCompletedPlansCache?.key == key)

    // The plans themselves, without a change of the saved state.
    let revision = model.stateRevision
    model.handoffPlans = [first, second]
    #expect(model.stateRevision == revision && Set(model.overviewUnfinishedPlans().map(\.title)) == ["First", "Second"])
    // The saved control.
    model.mutateHandoffPlanControl(for: first.id) { $0.stepChatIDs = [first.steps[0].id: "step"] }
    func health() -> OverviewPlanHealth? { model.overviewUnfinishedPlans().first { $0.id == first.id }?.health }
    #expect(health() == .stopped)
    // The run of a step's chat.
    model.runs["step", default: ChatRunState()].running = true
    #expect(health() == .running)
    model.runs["step"]?.running = false
    #expect(health() == .stopped)
    model.mutateHandoffPlanControl(for: second.id) { $0.finishedAt = Date() }
    #expect(model.overviewUnfinishedPlans().map(\.title) == ["First"] && model.overviewCompletedPlans.map(\.title) == ["Second"])
    // An exact time is never answered from the cache.
    #expect(model.overviewUnfinishedPlans(now: Date().addingTimeInterval(8 * 86_400)).map(\.staleReason) == [.inactiveForWeek])
    #expect(model.overviewUnfinishedPlans().map(\.staleReason) == [nil])
}

@Test @MainActor func archiveAllDoneKeepsTheSameChatsAsThePlanProtectionOfOneChat() throws {
    let fixture = try OverviewFixture(enabled: false)
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    func plan(_ title: String) -> HandoffPlan {
        HandoffPlan(sourceChatID: "\(title)-source", title: title, steps: (1...3).map {
            HandoffPlanStep(title: "S\($0)", targetProjectID: fixture.project.id, targetProjectName: "project", prompt: "p", status: $0 < 3 ? .completed : .pending)
        })
    }
    let plans = ["open", "closed", "finished"].map(plan)
    let chats = plans.flatMap { plan in
        [fixture.chat("\(plan.title)-source")] + plan.steps.enumerated().map { index, step in
            fixture.chat("\(plan.title)-\(index)") { $0.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: step.id) }
        }
    } + [fixture.chat("plain"), fixture.chat("lost") { $0.handoffPlanRef = HandoffPlanRef(planID: "missing", stepID: "s") }]
    let model = try planFixture(plans, chats: chats, in: fixture)
    model.claudeConnected = true
    // The first step has handed over to the second one; the second is still the start of the third.
    model.mutateHandoffPlanControl(for: plans[0].id) { $0.stepChatIDs = [plans[0].steps[1].id: "open-1"] }
    model.mutateHandoffPlanControl(for: plans[1].id) { $0.closedAt = Date() }
    model.mutateHandoffPlanControl(for: plans[2].id) { $0.skippedStepIDs = [plans[2].steps[2].id] }

    let archivable = Set(model.archivableDoneChats(chats.map(\.id)))
    #expect(archivable == Set(chats.filter { !model.isChatProtectedByActiveHandoffPlan($0) }.map(\.id)))
    #expect(Set(chats.map(\.id)).subtracting(archivable) == ["open-source", "open-1", "open-2"])
}

@Test @MainActor func theProjectPageChangesOnlyWithWhatItShows() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.claudeConnected = true
    model.state.chats = [fixture.chat("shown") { $0.recap = "Before" }, fixture.chat("elsewhere", in: fixture.other)]
    let now = Date()
    func page() -> ProjectPageSnapshot { model.projectPageSnapshot(fixture.project, waiting: model.overviewWaiting, now: now) }
    let initial = page()
    #expect(initial.chats.map(\.id) == ["shown"] && model.archivableDoneChats(["shown"]) == ["shown"] && initial.chats[0].canArchive)
    model.objectWillChange.send()
    model.runs["elsewhere", default: ChatRunState()].running = true
    model.state.chats[1].title = "Renamed"
    #expect(page() == initial)
    model.state.chats[0].recap = "After"
    #expect(page().chats[0].detail == "After" && page() != initial)
    model.runs["shown", default: ChatRunState()].running = true
    #expect(page().chats[0].entry.state == .inProgress(.running) && page().chats[0].autoArchiveNote == nil && model.archivableDoneChats(["shown"]).isEmpty)
}

@Test @MainActor func whatWaitsIsGroupedByProjectWithUnknownOnesLast() {
    let first = Project(path: "/tmp/first"), second = Project(path: "/tmp/second"), idle = Project(path: "/tmp/idle")
    func entry(_ title: String, _ project: UUID?) -> OverviewWaitingGroup.Entry { (project, .notice(AppNotice(threadID: title, title: title, detail: ""))) }
    let entries = [entry("a", nil), entry("b", second.id), entry("c", first.id), entry("d", UUID()), entry("e", second.id)]
    let groups = OverviewWaitingGroup.grouped(entries, projects: [first, idle, second])
    #expect(groups.map(\.title) == ["first", "second", L10n.text("Другое", "Other")] && groups.map(\.project?.id) == [first.id, second.id, nil])
    #expect(groups.map { $0.entries.compactMap(\.item.chatID) } == [["c"], ["b", "e"], ["a", "d"]])
    #expect(OverviewWaitingGroup.grouped([], projects: [first]).isEmpty)
}

@Test @MainActor func doneWorkStaysForOneHourWithTheSettledMessages() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, now = Date()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [fixture.chat("a"), fixture.chat("b", in: fixture.other)]
    func message(_ text: String, _ ago: TimeInterval?, automatically: Bool = false) -> AttentionItem {
        var item = AttentionItem(kind: .runProblem, text: text, jobID: nil, jobName: "Job", runID: nil, threadID: "b", now: now)
        item.resolved = ago.map { now.addingTimeInterval(-$0) }; item.resolvedAutomatically = automatically
        return item
    }
    model.attention.items = [message("open", nil), message("old", 3601), message("mine", 1200), message("auto", 30, automatically: true)]
    model.recordOverviewDone("first", chatID: "a", now: now.addingTimeInterval(-3000))
    model.recordOverviewDone("second", chatID: "b", now: now.addingTimeInterval(-600))
    let recent = model.overviewRecentDone(now: now)
    #expect(recent.map(\.title) == [L10n.text("Закрыто автоматически: auto", "Cleared automatically: auto"), "second", L10n.text("Решено: mine", "Resolved: mine"), "first"])
    #expect(recent.map(\.projectID) == [fixture.other.id, fixture.other.id, fixture.other.id, fixture.project.id])
    #expect(recent.map { $0.attentionID == nil } == [false, true, false, true])
    #expect(recent[0].timeAgo(now: now) == L10n.text("только что", "just now") && recent[1].timeAgo(now: now) == L10n.text("10 мин назад", "10 min ago"))
    // Time alone takes the old lines away, and a new line drops them from memory.
    #expect(model.overviewRecentDone(now: now.addingTimeInterval(601)).map(\.title).contains("first") == false)
    #expect(model.overviewRecentDone(now: now.addingTimeInterval(3000)) .map(\.title) == [recent[0].title, "second"])
    #expect(model.overviewRecentDone(now: now.addingTimeInterval(3631)).isEmpty)
    model.recordOverviewDone("third", chatID: "a", now: now.addingTimeInterval(1000))
    #expect(model.attentionState.recentDone.map(\.title) == ["third", "second"])
}

@Test @MainActor func settlingThingsAddsThemToTheDoneList() async throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.state.chats = [
        fixture.chat("read") { $0.unreadCompletionID = "c" }, fixture.chat("failed") { $0.lastTurnFailed = true },
        fixture.chat("asks") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which?") }, fixture.chat("review"),
    ]
    func titles() -> [String] { model.overviewRecentDone().map(\.title) }
    // Nothing to read, so nothing is done.
    model.markOverviewChatRead("asks")
    #expect(titles().isEmpty)
    model.markOverviewChatRead("read"); model.clearChatWaiting("failed"); model.clearChatWaiting("asks", resolved: true)
    let settled = [L10n.text("Решено: asks", "Resolved: asks"), L10n.text("Неактуально: failed", "Not relevant: failed"), L10n.text("Прочитано: read", "Read: read")]
    #expect(titles() == settled)
    model.clearChatWaiting("asks", resolved: true)
    #expect(titles() == settled)

    try await fixture.addPullRequestAlert(chat: "review")
    let alert = try #require(model.pullRequests.openAlerts.first)
    await model.resolvePullRequestAlert(alert.id); await model.resolvePullRequestAlert(alert.id)
    #expect(titles().first == L10n.text("Решено: PR #7 Fix the header", "Resolved: PR #7 Fix the header") && titles().count == 4)

    let action = PendingAction(interaction: AgentInteraction(id: UUID(), session: .init(connection: .appClaude, nativeID: "review"), turn: "t",
                                                             kind: .approval(canAllow: true), reason: nil, details: "rm"), threadID: "review")
    model.pending = [action]
    let approved = await withCheckedContinuation { continuation in
        model.appApprovalContinuations[action.interaction.id] = continuation
        Task { _ = await model.answer(action, result: .deny) }
    }
    #expect(!approved)
    #expect(titles().first == L10n.text("Отклонено: \(action.title)", "Denied: \(action.title)") && model.overviewRecentDone().first?.chatID == "review")
}

@Test @MainActor func theProjectPageListsItsWaitingChatsAndCountsDownToTheArchive() throws {
    let fixture = try OverviewFixture(enabled: false), model = fixture.model, now = Date()
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    model.claudeConnected = true
    model.setAutoArchiveTimeout(.twentyMinutes)
    model.state.chats = [
        fixture.chat("asks") { $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: true, summary: "Which?") },
        fixture.chat("done") { $0.updated = now.addingTimeInterval(-300) },
        fixture.chat("unread") { $0.unreadCompletionID = "c"; $0.turnCheck = TurnCheck(checkedUpdatedAt: $0.updated, waits: false, summary: "Ready") },
        fixture.chat("pinned") { $0.pinned = true },
    ]
    func page(_ project: Project) -> ProjectPageSnapshot { model.projectPageSnapshot(project, waiting: nil, now: now) }
    func notes() -> [String: String] { page(fixture.project).chats.reduce(into: [:]) { $0[$1.id] = $1.autoArchiveNote } }
    #expect(page(fixture.project).showsWaiting && !page(fixture.other).showsWaiting)
    #expect(notes() == ["done": L10n.text("готов · в архив через 15 мин", "done · archives in 15m")])
    // Reading a chat starts its time anew.
    model.state.chats[1].readAt = now
    #expect(notes()["done"] == L10n.text("готов · в архив через 20 мин", "done · archives in 20m"))
    model.setAutoArchiveEnabled(false)
    #expect(notes().isEmpty)

    typealias Row = ProjectPageSnapshot.ChatRow
    #expect(Row.autoArchiveNote(timeLeft: -60, language: .english) == "done · archives in 1m" && Row.autoArchiveNote(timeLeft: 4 * 3600, language: .russian) == "готов · в архив через 4 ч")
    #expect(Row.autoArchiveNote(timeLeft: 3 * 86_400, language: .english) == "done · archives in 3d")
}

@Test func theBuildQueueLineCountsAndNamesItsEntries() throws {
    func queue(_ json: String, removed: Set<String> = []) throws -> BuildQueueOverview? {
        BuildQueueOverview(ProjectVerificationSnapshot(status: try VerificationStatus.decode(Data(json.utf8)), removedWaitlistIDs: removed))
    }
    let slot = #"{"slot_id":"s","generation":1,"holder_title":"Voice","batch_id":"b","stage":"building","acquired_at":1,"stage_updated_at":1}"#
    let tasks = #"[{"id":"live","title":"Live","status":"awaiting_live","batch_id":"b"},{"id":"q","status":"queued"},{"id":"p","status":"published"}]"#
    let waitlist = ["w1", "w2"].map { #"{"id":"\#($0)","kind":"release","requester":{},"title":"\#($0)","queued_at":1,"attempts":0,"status":"waiting"}"# }.joined(separator: ",")
    let busy = try #require(try queue(#"{"schemaVersion":1,"tasks":\#(tasks),"release_slot":\#(slot),"waitlist":[\#(waitlist)]}"#, removed: ["w2"]))
    #expect(busy.chip == L10n.text("1 идёт · 2 ждут · 1 на проверке", "1 running · 2 waiting · 1 to check"))
    #expect(busy.lines.map(\.id) == ["current", "task:live", "task:q", "waitlist:w1"] && busy.lines[0].text.contains("Voice"))
    let idle = try #require(try queue(#"{"schemaVersion":1,"tasks":[]}"#))
    #expect(idle.chip == L10n.text("свободна", "free") && idle.lines.isEmpty && BuildQueueOverview(ProjectVerificationSnapshot()) == nil)
}

@Test @MainActor func overviewDisclosuresCollapseToZeroAndRespectReduceMotion() {
    #expect(AppMotion.standard(false) != nil)
    #expect(AppMotion.standard(true) == nil)

    func fittingHeight<V: View>(_ view: V) -> CGFloat {
        let host = NSHostingView(rootView: view.frame(width: 400))
        host.layoutSubtreeIfNeeded()
        return host.fittingSize.height
    }

    let collapsed = fittingHeight(OverviewDisclosureBody(isExpanded: false) { Text("Row 1\nRow 2") })
    let expanded = fittingHeight(OverviewDisclosureBody(isExpanded: true) { Text("Row 1\nRow 2") })
    #expect(collapsed == 0 && expanded > 0)

    let foldCollapsed = fittingHeight(OverviewFold(isExpanded: false, toggle: {}) { Text("Header") } trailing: {} content: { Text("Row 1\nRow 2") })
    let foldExpanded = fittingHeight(OverviewFold(isExpanded: true, toggle: {}) { Text("Header") } trailing: {} content: { Text("Row 1\nRow 2") })
    #expect(foldCollapsed > 0 && foldExpanded > foldCollapsed)
}

@Test func aStoppedCloudBackupNeedsAttention() {
    let categories = OverviewCategories(backupAlert: .authRequired)
    #expect(categories.shown(needsUser: true) == [.attention] && categories.items(.attention).map(\.id) == ["backup:auth_required"])
    #expect(OverviewCategories().count(.attention) == 0)
}
