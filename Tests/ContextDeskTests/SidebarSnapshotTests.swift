import AgentContract
import Foundation
import Testing
import ContextCore
@testable import ContextDesk

/// The sidebar list renders only from `SidebarSnapshot` (`SidebarRowsList`), so every model value a row shows must be in
/// it, and publications that change none of them must leave it equal.
@MainActor @Test func sidebarSnapshotCarriesEveryRowValueAndIgnoresUnrelatedChanges() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = DeskModel()
    let a = Project(path: "/tmp/a"), b = Project(path: "/tmp/b")
    var pinned = Chat(id: "pinned", projectID: b.id, title: "Pinned", model: ""); pinned.pinned = true
    var unread = Chat(id: "unread", projectID: b.id, title: "Unread", model: ""); unread.unreadCompletionID = "turn:unread:t"
    model.state.projects = [a, b]
    model.state.chats = [Chat(id: "one", projectID: a.id, title: "One", model: ""), Chat(id: "two", projectID: a.id, title: "Two", model: ""),
                         pinned, unread]
    let listing = SidebarListing(expanded: [a.id, b.id])
    func snapshot() -> SidebarSnapshot { model.sidebarSnapshot(listing) }
    func row(_ id: String) -> SidebarChatRow? { snapshot().projects.flatMap(\.rows).first { $0.chat.id == id } }
    func project(_ id: UUID) -> SidebarProjectRow? { snapshot().projects.first { $0.id == id } }

    #expect(snapshot().hasFavorites && snapshot().favorites.map(\.id) == ["pinned"])
    #expect(snapshot().favorites.first?.projectName == b.name && snapshot().favorites.first?.projectPath == b.path)
    #expect(row("one")?.busy == false)
    #expect(project(b.id)?.unread == true && project(a.id)?.unread == false && project(a.id)?.hasChats == true)

    // Unrelated publications: the snapshot stays equal, so the list is not rendered again.
    let before = snapshot()
    model.error = "Something failed"; model.loadingChat = true; model.usage["one"] = UsageSnapshot(last: 3, measuredAt: Date())
    model.draftEffort = "high"; model.composer.text = "typing"
    #expect(snapshot() == before)

    // Each row value follows its source.
    let session = try #require(model.state.chats[0].nativeSession)
    await model.receive(.init(session: session, payload: .started(turn: "t")))
    #expect(row("one")?.busy == true && snapshot() != before)
    #expect(project(a.id)?.runningChatTitles == ["One"])
    #expect(project(b.id)?.runningChatTitles == [])
    let filtered = model.sidebarSnapshot(SidebarListing(search: "Two", collapsedInSearch: [a.id], pageSize: 1))
    #expect(filtered.projects.first?.expanded == false)
    #expect(filtered.projects.first?.rows.map(\.id) == ["two"])
    #expect(filtered.projects.first?.runningChatTitles == ["One"])
    model.pending.append(PendingAction(interaction: AgentInteraction(id: UUID(), session: session, turn: "t", kind: .approval(canAllow: true),
                                                                     reason: "Run", details: "ls", canAllowTurn: false), threadID: "one"))
    #expect(row("one")?.waiting == .approval && project(a.id)?.waiting == true)
    model.pending.removeAll()
    model.restartWaitingChatIDs = ["two"]
    #expect(row("two")?.restartWaiting == true && project(a.id)?.waiting == true)
    model.runningBrowserChats = ["two": 42]
    #expect(row("two")?.browserOpen == true)
    model.configuringBrowserChats = ["two"]
    #expect(row("two")?.changing == true)
    model.state.chats[1].title = "Renamed"
    #expect(row("two")?.chat.title == "Renamed")
    model.chatID = "two"; model.projectID = a.id
    #expect(snapshot().chatID == "two" && snapshot().projectID == a.id && !snapshot().pageOpen)
    model.showingJobs = true
    #expect(snapshot().pageOpen)
    // The listing decides expansion and the rows under each project.
    let collapsed = model.sidebarSnapshot(SidebarListing(expanded: [b.id], pageSize: 1))
    #expect(collapsed.projects.first { $0.id == a.id }?.expanded == false)
    #expect(collapsed.projects.first { $0.id == a.id }.map { ($0.limit, $0.total, $0.rows.count) } ?? (0, 0, 0) == (1, 2, 1))
    await model.receive(.init(session: session, payload: .completed(.init(id: "t", status: .completed, hasError: false, error: nil,
        history: AgentHistoryTurn(id: "t", items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
    #expect(project(a.id)?.runningChatTitles == [])
}

/// Only chats that need nothing and were left alone fold into "Done".
@MainActor @Test func theDoneLineTakesOnlyReadQuietChats() {
    let model = DeskModel()
    let project = Project(path: "/tmp/done"), now = Date()
    model.state.projects = [project]
    model.state.chats = ["asks", "unread", "open", "recent", "old1", "old2"].map { id in
        var chat = Chat(id: id, projectID: project.id, title: id, model: "")
        chat.updated = id == "recent" ? now : now.addingTimeInterval(-7200)
        if id == "asks" { chat.turnCheck = TurnCheck(checkedUpdatedAt: chat.updated, waits: true, summary: "Which one?") }
        if id == "unread" { chat.unreadCompletionID = "turn" }
        return chat
    }
    model.projectID = project.id; model.chatID = "open"
    var listing = SidebarListing(expanded: [project.id], pageSize: 10, doneBefore: DeskView.doneBefore(now))
    func row() -> SidebarProjectRow { model.sidebarSnapshot(listing).projects[0] }
    #expect(Set(row().rows.map(\.id)) == ["asks", "unread", "open", "recent"] && row().doneTotal == 2 && row().doneRows.isEmpty)
    // In an opened line the chat the user clicks stays in place.
    listing.doneCounts = [project.id: 10]
    #expect(Set(row().doneRows.map(\.id)) == ["open", "old1", "old2"])
    #expect(DeskView.doneBefore(now) <= now.addingTimeInterval(-900) && DeskView.doneBefore(now) > now.addingTimeInterval(-1200))
}

@MainActor @Test func sidebarTracksIdleChatSubagentsAndBackgroundTasks() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = DeskModel()
    let project = Project(path: "/tmp/switchboard")
    let chat = Chat(id: "ag-chat", projectID: project.id, title: "Repository Access Issue Investigation", model: "")
    let other = Chat(id: "other-chat", projectID: project.id, title: "Other", model: "")
    model.state.projects = [project]
    model.state.chats = [chat, other]

    let session = try #require(chat.nativeSession)
    let collapsed = SidebarListing(search: "Other", expanded: [], collapsedInSearch: [project.id], pageSize: 1)
    let before = model.sidebarSnapshot(collapsed)
    let projectBefore = try #require(before.projects.first)
    #expect(projectBefore.activeChatTitles(activity: model.activity) == [])
    #expect(model.activity.runningBackgroundSummary(for: chat.id) == nil)
    #expect(model.backgroundWorkChatIDs.isEmpty)

    // Antigravity background task running while main turn is idle:
    // SidebarSnapshot stays equal (Observation updates the view directly), while project & chat activity separate
    // background tasks from active agent runs so the chat stays ready for new messages.
    let taskStart = Date(timeIntervalSince1970: 1_700_000_000)
    let runningTask = AgentBackgroundTask(id: "task-1", kind: .shell, title: "python3 scripts/verify-project.py run", status: .running, startedAt: taskStart)
    await model.receive(.init(session: session, payload: .backgroundTasks([runningTask])))
    let duringTask = model.sidebarSnapshot(collapsed)
    #expect(duringTask == before)
    let projectDuringTask = try #require(duringTask.projects.first)
    #expect(projectDuringTask.activeChatTitles(activity: model.activity) == [chat.title])
    #expect(projectDuringTask.runningAgentChatTitles(activity: model.activity) == [])
    #expect(projectDuringTask.backgroundTaskChatTitles(activity: model.activity) == [chat.title])
    #expect(model.activity.activeBackgroundCount(for: chat.id) == 1)
    #expect(model.activity.runningBackgroundTasksSummary(for: chat.id)?.isEmpty == false)
    #expect(model.activity.runningSubagentsSummary(for: chat.id) == nil)
    #expect(model.backgroundWorkChatIDs == [chat.id])

    let notchDuringTask = FringeSnapshotSource.snapshot(model: model)
    #expect(!notchDuringTask.working.contains(chat.id))
    let notchChat = try #require(notchDuringTask.ordered.first(where: { $0.id == chat.id }))
    #expect(notchChat.phase == .background)
    #expect(notchChat.since == taskStart)
    #expect(notchDuringTask.backgroundTasks[chat.id]?.map(\.id) == ["task-1"])

    // Add a running sub-agent alongside the background task: now the agent itself is actively working.
    let agentStart = taskStart.addingTimeInterval(-10)
    let runningAgent = AgentSubagent(id: "sub-1", title: "Researcher", type: "research", prompt: "Inspect", background: true, depth: 1, status: .running, startedAt: agentStart)
    await model.receive(.init(session: session, payload: .subagents([runningAgent])))
    #expect(model.activity.activeBackgroundCount(for: chat.id) == 2)
    #expect(model.activity.earliestRunningBackgroundStart(for: chat.id) == agentStart)
    #expect(projectDuringTask.runningAgentChatTitles(activity: model.activity) == [chat.title])
    #expect(projectDuringTask.backgroundTaskChatTitles(activity: model.activity) == [chat.title])
    let notchWithSubagent = FringeSnapshotSource.snapshot(model: model)
    #expect(notchWithSubagent.working.contains(chat.id))
    #expect(notchWithSubagent.ordered.first(where: { $0.id == chat.id })?.phase == .working)

    // Both complete -> activity clears cleanly.
    var doneTask = runningTask; doneTask.status = .completed; doneTask.endedAt = Date()
    var doneAgent = runningAgent; doneAgent.status = .completed; doneAgent.endedAt = Date()
    await model.receive(.init(session: session, payload: .backgroundTasks([doneTask])))
    // Sub-agent alone (idle main turn, background task finished): project header shows agent spinner only.
    #expect(projectDuringTask.runningAgentChatTitles(activity: model.activity) == [chat.title])
    #expect(projectDuringTask.backgroundTaskChatTitles(activity: model.activity) == [])
    #expect(model.activity.runningSubagentsSummary(for: chat.id)?.isEmpty == false)
    #expect(model.activity.runningBackgroundTasksSummary(for: chat.id) == nil)
    await model.receive(.init(session: session, payload: .subagents([doneAgent])))
    #expect(projectDuringTask.activeChatTitles(activity: model.activity) == [])
    #expect(projectDuringTask.runningAgentChatTitles(activity: model.activity) == [])
    #expect(projectDuringTask.backgroundTaskChatTitles(activity: model.activity) == [])
    #expect(model.activity.runningBackgroundSummary(for: chat.id) == nil)
    #expect(model.backgroundWorkChatIDs.isEmpty)
    #expect(!FringeSnapshotSource.snapshot(model: model).working.contains(chat.id))
    #expect(FringeSnapshotSource.snapshot(model: model).ordered.isEmpty)

    // Active Antigravity turn alongside a running background task (case 79C030E4): both chat row and
    // expanded/collapsed project headers report both the running turn and the background task.
    let expanded = SidebarListing(expanded: [project.id])
    await model.receive(.init(session: session, payload: .started(turn: "turn-bg")))
    await model.receive(.init(session: session, payload: .backgroundTasks([runningTask])))
    let activeExpanded = model.sidebarSnapshot(expanded)
    let activeProject = try #require(activeExpanded.projects.first)
    let activeRow = try #require(activeProject.rows.first { $0.id == chat.id })
    #expect(activeRow.busy == true)
    #expect(activeProject.runningAgentChatTitles(activity: model.activity) == [chat.title])
    #expect(activeProject.backgroundTaskChatTitles(activity: model.activity) == [chat.title])
    #expect(model.activity.runningBackgroundTasksSummary(for: chat.id)?.isEmpty == false)
    await model.receive(.init(session: session, payload: .completed(.init(
        id: "turn-bg", status: .completed, hasError: false, error: nil,
        history: AgentHistoryTurn(id: "turn-bg", items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
    await model.receive(.init(session: session, payload: .backgroundTasks([doneTask])))
    let clearedProject = try #require(model.sidebarSnapshot(expanded).projects.first)
    #expect(clearedProject.runningAgentChatTitles(activity: model.activity) == [])
    #expect(clearedProject.backgroundTaskChatTitles(activity: model.activity) == [])
}

@MainActor @Test func sidebarRowBuildCounterBaseline() async throws {
    let model = DeskModel()
    let projects = (0..<10).map { Project(path: "/tmp/proj-\($0)") }
    var chats: [Chat] = []
    for p in 0..<10 {
        for c in 0..<5 {
            chats.append(Chat(id: "p\(p)-c\(c)", projectID: projects[p].id, title: "Chat \(p)-\(c)", model: ""))
        }
    }
    model.state.projects = projects
    model.state.chats = chats
    let listing = SidebarListing(expanded: Set(projects.map(\.id)), pageSize: 10)

    DeskModel.sidebarRowBuildCount = 0
    for i in 0..<20 {
        model.usage["p0-c0"] = UsageSnapshot(last: i, measuredAt: Date())
        _ = model.sidebarSnapshot(listing)
    }
    let builds = DeskModel.sidebarRowBuildCount
    // Wave 3C-2 memoization: initial snapshot builds 50 rows; 19 subsequent unrelated usage updates build 0 rows
    // (vs 0A-2/2D baseline of 1,000 row builds — 20x reduction, 0 redundant rebuilds).
    #expect(builds == 50)

    // A relevant mutation invalidates the memo and rebuilds once.
    model.state.chats[0].title = "Updated"
    let updated = model.sidebarSnapshot(listing)
    #expect(updated.projects.first?.rows.first(where: { $0.id == "p0-c0" })?.chat.title == "Updated")
    #expect(DeskModel.sidebarRowBuildCount == 100)
    // Calling again with no further changes hits the cache again.
    _ = model.sidebarSnapshot(listing)
    #expect(DeskModel.sidebarRowBuildCount == 100)
}
