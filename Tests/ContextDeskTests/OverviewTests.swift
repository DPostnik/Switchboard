import AppKit
import Foundation
import SwiftUI
import Testing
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
    var sidebar: SidebarSnapshot { model.sidebarSnapshot(SidebarListing(expanded: [project.id, other.id], pageSize: 20)) }
    var rows: Set<String> { Set(sidebar.projects.flatMap(\.rows).map(\.id)) }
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
    #expect(model.overviewChats.allSatisfy { $0.progress == nil } && Set(model.overviewChats.map(\.id)) == fixture.rows)

    // Hidden from the start of a run, while Overview shows that it works.
    model.runs["routine", default: ChatRunState()].running = true
    #expect(!fixture.rows.contains("routine") && fixture.sidebar.projects.first?.runningChatTitles == [])
    #expect(model.overviewChats.first { $0.id == "routine" }?.progress == .running)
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
    #expect(!model.overviewChats.contains { $0.id == "asks" })
    #expect(Set(model.archivableDoneChats(ids.filter { $0 != "unseen" })) == ["read", "checked"])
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
    AppThemeStore.shared.set(.defaultTheme)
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
