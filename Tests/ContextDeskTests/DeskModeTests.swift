import AppKit
import Foundation
import SwiftUI
import Testing
import ContextTranscript
@testable import ContextCore
@testable import ContextDesk

@MainActor private struct ModeFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model: DeskModel, first: Project, second: Project

    init() {
        model = DeskModel(agents: [], store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                          summaryHome: root.appendingPathComponent("codex"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        first = Project(path: root.appendingPathComponent("first").path); second = Project(path: root.appendingPathComponent("second").path)
        model.state.projects = [first, second]
        model.state.chats = [chat("a", first), chat("b", second)]
        model.projectID = first.id
        model.openAttention()
    }
    func chat(_ id: String, _ project: Project) -> Chat {
        var chat = Chat(session: .init(connection: .appClaude, nativeID: id), projectID: project.id, title: "Chat " + id, model: "claude")
        chat.id = id
        return chat
    }
    func open(_ id: String) async { await model.openChat(model.state.chats.first { $0.id == id }!) }
    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test(arguments: [true, false]) @MainActor func theWindowStartsInOverviewWhenThereAreProjects(hasProject: Bool) async throws {
    let fixture = ModeFixture(); defer { fixture.remove() }
    let store = AppStore(file: fixture.root.appendingPathComponent("boot.sqlite"))
    var state = SavedState(); state.projects = hasProject ? [fixture.first] : []
    try await store.save(state)
    let model = DeskModel(agents: [], store: store, capabilityLedger: CapabilityLedger(file: fixture.root.appendingPathComponent("boot-ledger.sqlite")),
                          summaryResources: nil, summaryHome: fixture.root.appendingPathComponent("codex"),
                          jobStore: JobStore(file: fixture.root.appendingPathComponent("boot-jobs.json")))
    await model.boot()
    #expect(model.mode == (hasProject ? .overview : .chats) && model.showingAttention == hasProject)
    await model.awaitBootReadiness(); await model.launchConnectTask?.value
    await model.shutdown()
}

@Test @MainActor func backLeadsFromAChatToTheProjectAndThenToAllProjects() async {
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    #expect(model.overviewBack == nil)
    // From the tiles a chat goes back to the tiles.
    await fixture.open("a")
    #expect(model.mode == .overview && !model.showingAttention && model.overviewBack == .overview)
    model.goBackInOverview()
    #expect(model.showingAttention && model.overviewBack == nil)
    // From a project's page it goes back to that page first; a new chat does the same.
    model.attentionState.overviewProjectID = fixture.first.id
    await fixture.open("a")
    #expect(model.overviewBack == .project(fixture.first))
    model.newChat()
    #expect(model.overviewBack == .project(fixture.first))
    model.goBackInOverview()
    #expect(model.showingAttention && model.overviewProject == fixture.first && model.overviewBack == .overview)
    model.goBackInOverview()
    #expect(model.showingAttention && model.overviewProject == nil && model.overviewBack == nil)
    // The schedule and the archive open in place too, and an archived chat goes back to the archive.
    model.openSchedule()
    #expect(model.mode == .overview && model.overviewBack == .overview)
    model.state.chats[1].archived = true
    await fixture.open("b")
    #expect(model.overviewBack == .archive)
    model.goBackInOverview()
    #expect(model.showingArchive && model.overviewBack == .overview)
    model.closeArchive()
    #expect(model.showingAttention && !model.showingArchive)
}

@Test @MainActor func switchingModesKeepsTheChatAndOverviewAlwaysOpensTheTiles() async {
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    model.attentionState.overviewProjectID = fixture.first.id
    await fixture.open("a")
    model.showMode(.chats)
    #expect(model.mode == .chats && model.chatID == "a" && !model.showingPage && model.overviewBack == nil)
    // The chat left in Overview does not come back instead of the tiles; Chats keeps its own.
    await fixture.open("b")
    #expect(model.mode == .chats)
    model.showMode(.overview)
    #expect(model.mode == .overview && model.showingAttention && model.overviewProject == nil && model.overviewBack == nil)
    model.showMode(.chats)
    #expect(model.chatID == "b" && !model.showingPage)
    model.openSchedule()
    model.showMode(.overview)
    #expect(model.showingAttention && !model.showingJobs)
    await fixture.open("a")
    // Overview chosen in Overview shows all projects.
    model.showMode(.overview)
    #expect(model.showingAttention && model.overviewProject == nil)
    // A chat deleted meanwhile is not opened.
    await fixture.open("a")
    model.showMode(.chats)
    model.state.chats.removeAll { $0.id == "a" }
    model.showMode(.overview)
    #expect(model.showingAttention)
}

@Test @MainActor func aNotificationOpensItsChatInTheCurrentMode() async {
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    await model.focusAction(threadID: "b")
    #expect(model.mode == .overview && model.chatID == "b" && !model.showingPage && model.overviewBack == .overview)
    model.showMode(.chats)
    await model.focusAction(threadID: "a")
    #expect(model.mode == .chats && model.chatID == "a" && !model.showingPage)
    // An important message lives on the Overview page.
    model.openAttention()
    #expect(model.mode == .overview && model.showingAttention)
}

@Test @MainActor func draftsSurviveEveryTransition() async {
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.open("a"); model.composer.text = "for a"
    model.goBackInOverview()
    await fixture.open("b"); model.composer.text = "for b"
    model.showMode(.chats)
    #expect(model.composer.text == "for b")
    await fixture.open("a")
    #expect(model.composer.text == "for a")
    model.showMode(.overview)
    await fixture.open("b")
    #expect(model.composer.text == "for b")
    // The new chat of a project keeps its text as well.
    model.goBackInOverview(); model.selectProject(fixture.first.id); model.composer.text = "new"
    model.showMode(.chats); await fixture.open("a")
    model.showMode(.overview); model.selectProject(fixture.first.id)
    #expect(model.chatID == nil && model.projectID == fixture.first.id && model.composer.text == "new")
}

@Test @MainActor func deletingTheOpenChatKeepsOverviewOnItsPage() async {
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    for id in ["a", "b"] {
        if let index = model.state.chats.firstIndex(where: { $0.id == id }) { model.state.chats[index].scheduledRecord = UUID() }
    }
    model.attentionState.overviewProjectID = fixture.first.id
    await fixture.open("a")
    await model.deleteChat("a")
    #expect(model.chatID == nil && model.showingAttention && model.overviewProject == fixture.first)
    // The schedule stays open when the chat behind it goes away.
    await fixture.open("b"); model.openSchedule()
    await model.deleteChat("b")
    #expect(model.chatID == nil && model.showingJobs && !model.showingAttention)
}

@Test @MainActor func escapeGoesBackOnlyWhenNothingElseWaitsForIt() async throws {
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
    window.contentView?.addSubview(editor)
    model.navigation.window = window
    func escape(in window: NSWindow) throws -> Bool {
        model.handleEscape(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                                         context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)))
    }
    await fixture.open("a")
    model.composer.text = "typed"
    #expect(try !escape(in: window))
    model.composer.text = ""
    window.makeFirstResponder(editor)
    #expect(try !escape(in: window)) // An edited text has its own Esc.
    window.makeFirstResponder(nil)
    model.navigation.paletteShown = true
    #expect(try !escape(in: window))
    model.navigation.paletteShown = false; model.documentExpanded = true
    #expect(try !escape(in: window))
    model.documentExpanded = false
    let other = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    other.isReleasedWhenClosed = false
    #expect(try !escape(in: other))
    // A button with the Esc shortcut wins and is pressed once.
    let close = NSButton(title: "Close", target: nil, action: nil); close.keyEquivalent = "\u{1b}"
    window.contentView?.addSubview(close)
    #expect(try escape(in: window) && !model.showingAttention)
    close.removeFromSuperview()
    #expect(try escape(in: window) && model.showingAttention)
    #expect(try !escape(in: window)) // Nothing is above all projects.
    await fixture.open("a"); model.showMode(.chats)
    #expect(try !escape(in: window))
}

/// Building a long conversation again made every return to it slow, so it stays behind the page, without the keyboard.
@Test @MainActor func aChatBehindAPageIsKeptButTakesNoInput() async throws {
    _ = NSApplication.shared
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: DeskView(model: model))
    window.orderBack(nil); defer { window.orderOut(nil) }
    func editor() -> ComposerTextView? {
        func find(_ view: NSView) -> ComposerTextView? { (view as? ComposerTextView) ?? view.subviews.lazy.compactMap(find).first }
        window.contentView?.layoutSubtreeIfNeeded()
        return window.contentView.flatMap(find)
    }
    #expect(await !eventuallyShown { editor() != nil }) // Overview at launch does not build a conversation nobody opened.
    await fixture.open("a")
    #expect(await fixture.eventually { editor()?.isEditable == true })
    let opened = try #require(editor())
    window.makeFirstResponder(opened)
    model.goBackInOverview()
    #expect(await fixture.eventually { !opened.isEditable && window.firstResponder !== opened })
    #expect(editor() === opened)
    await fixture.open("a")
    #expect(await fixture.eventually { opened.isEditable })
    #expect(editor() === opened)

    func eventuallyShown(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<20 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return condition()
    }
}

/// In the middle of the window the switch was under the screen's notch; it stands after the window buttons in both modes. A sidebar
/// shown at launch did not come back from Overview, because its own collapse was saved as the user's choice.
@Test @MainActor func theSwitchStaysByTheWindowButtonsAndTheSidebarComesBack() async throws {
    _ = NSApplication.shared
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.open("a"); model.showMode(.chats)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: DeskView(model: model)); host.sceneBridgingOptions = .all
    window.contentView = host
    window.orderBack(nil); defer { window.orderOut(nil) }
    func find<T: NSView>(_ type: T.Type, in view: NSView?) -> T? { view.flatMap { root in (root as? T) ?? root.subviews.lazy.compactMap { find(type, in: $0) }.first } }
    func sidebarShown() -> Bool? { (find(NSSplitView.self, in: window.contentView)?.delegate as? NSSplitViewController)?.splitViewItems.first.map { !$0.isCollapsed } }
    func switchFrame() -> CGRect? {
        window.contentView?.superview?.layoutSubtreeIfNeeded()
        return find(TitlebarModeSwitch.SwitchHost.self, in: window.contentView?.superview).map { $0.convert($0.bounds, to: nil) }
    }
    func atTheStart() -> Bool {
        guard let frame = switchFrame(), let last = window.standardWindowButton(.zoomButton) else { return false }
        return abs(frame.minX - last.convert(last.bounds, to: nil).maxX - TitlebarModeSwitch.gap) <= 1 && frame.width > 0
    }
    #expect(await fixture.eventually { sidebarShown() == true && atTheStart() })
    // It fits over the sidebar and into the room the toolbar keeps for it.
    #expect(try #require(switchFrame()).maxX < 285 && #require(switchFrame()).width <= TitlebarModeSwitch.width)
    for _ in 0..<2 {
        model.showMode(.overview)
        #expect(await fixture.eventually { sidebarShown() == false })
        #expect(atTheStart())
        model.showMode(.chats)
        #expect(await fixture.eventually { sidebarShown() == true })
        #expect(atTheStart())
    }
}

/// A SwiftUI animation of the thumb stood still while the choice laid out the window.
@Test @MainActor func theThumbMovesInCoreAnimation() {
    func thumb(at x: CGFloat, animated: Bool = true) -> SlidingThumb {
        SlidingThumb(frame: CGRect(x: x, y: 0, width: 80, height: 30), radius: 6, fill: .white, border: .gray, shadow: .black, animated: animated)
    }
    let view = SlidingThumb.ThumbView()
    view.show(thumb(at: 0)); #expect(view.thumb.animationKeys() == nil) // Appears in place.
    view.show(thumb(at: 0)); #expect(view.thumb.animationKeys() == nil)
    view.show(thumb(at: 90)); #expect(view.thumb.animationKeys() == ["slide"] && view.thumb.frame.minX == 90)
    view.thumb.removeAllAnimations()
    view.show(thumb(at: 0, animated: false)); #expect(view.thumb.animationKeys() == nil && view.thumb.frame.minX == 0)
}

/// The whole window with its toolbar: SWITCHBOARD_OVERVIEW_CAPTURE=<folder> SWITCHBOARD_OVERVIEW_LANGUAGE=ru|en.
/// The sidebar must keep the user's choice of Chats across Overview.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHBOARD_OVERVIEW_CAPTURE"] != nil))
@MainActor func deskModeCapture() async throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: try #require(environment["SWITCHBOARD_OVERVIEW_CAPTURE"])), language = environment["SWITCHBOARD_OVERVIEW_LANGUAGE"] ?? "en"
    UserDefaults.standard.setVolatileDomain([AppLanguage.preferenceKey: language], forName: UserDefaults.argumentDomain)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove(); InterfaceZoom.shared.set(1); AppThemeStore.shared.set(.defaultTheme) }
    model.state.chats[0].title = "A chat with a very long title that never fits into the toolbar of a small window next to the mode switch"
    model.state.chats[0].turnCheck = TurnCheck(checkedUpdatedAt: model.state.chats[0].updated, waits: true, summary: "Which one?")
    // A plan step with changed files, a working chat, and older done chats behind the "Done" line.
    let plansDir = fixture.root.appendingPathComponent("plans", isDirectory: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    let steps = ["Send results", "Browser waits apart", "One chat status", "Overview page"].enumerated().map { index, title in
        HandoffPlanStep(title: title, targetProjectID: fixture.first.id, targetProjectName: fixture.first.name, prompt: "Do it", status: index < 2 ? .completed : .pending)
    }
    let plan = HandoffPlan(sourceChatID: "source", title: "Overview: one page", steps: steps)
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))
    model.handoffPlansDirectory = plansDir; model.refreshHandoffPlans()
    model.state.chats[0].handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: steps[2].id)
    model.state.handoffPlanControls = [plan.id: HandoffPlanControl(stepChatIDs: [steps[2].id: "a", steps[0].id: "done1"])]
    for (id, title) in [("work", "Find what slows the app down"), ("unread", "An answer nobody has read yet"), ("done1", "Send results"), ("done2", "Old notes"), ("done3", "Older notes")] {
        var chat = fixture.chat(id, fixture.first); chat.title = title
        if id.hasPrefix("done") { chat.updated = Date().addingTimeInterval(-86_400) }
        if id == "unread" { chat.unreadCompletionID = "turn" }
        if id == "work" { chat.limitResume = LimitResume(resetsAt: nil, continueAt: Date().addingTimeInterval(3600)) }
        model.state.chats.append(chat)
    }
    func showFiles() throws {
        try FileManager.default.createDirectory(atPath: fixture.first.path + "/Sources", withIntermediateDirectories: true)
        try "x".write(toFile: fixture.first.path + "/Sources/App.swift", atomically: true, encoding: .utf8)
        model.items = [TranscriptItem(id: "u", kind: "user", text: "Look at `Sources/App.swift`"), TranscriptItem(id: "a", kind: "assistant", text: "Done, see `Sources/App.swift`.")]
    }
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: DeskView(model: model).environment(\.locale, L10n.locale).modifier(InterfaceZoomed()).frame(minWidth: 900, minHeight: 620))
    host.sceneBridgingOptions = .all
    window.contentView = host
    window.orderBack(nil); defer { window.orderOut(nil) }
    func shot(_ name: String) async throws {
        try await Task.sleep(for: .milliseconds(900))
        let frame = try #require(window.contentView?.superview)
        frame.layoutSubtreeIfNeeded(); frame.displayIfNeeded()
        let bitmap = try #require(frame.bitmapImageRepForCachingDisplay(in: frame.bounds))
        frame.cacheDisplay(in: frame.bounds, to: bitmap)
        try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("mode-\(name)-\(language).png"))
        // The sidebar's glass does not draw into the window's picture, so its rows get their own.
        func documents(_ view: NSView) -> [NSView] { ((view as? NSScrollView)?.documentView).map { [$0] } ?? view.subviews.flatMap(documents) }
        func split(_ view: NSView) -> NSSplitView? { (view as? NSSplitView) ?? view.subviews.lazy.compactMap(split).first }
        guard sidebarShown() == true, let list = split(frame)?.arrangedSubviews.first.flatMap({ documents($0).first }), !list.bounds.isEmpty,
              let rows = list.bitmapImageRepForCachingDisplay(in: list.bounds) else { return }
        list.cacheDisplay(in: list.bounds, to: rows)
        try rows.representation(using: .png, properties: [:])?.write(to: folder.appendingPathComponent("mode-\(name)-sidebar-\(language).png"))
    }
    func sidebarShown() -> Bool? {
        func split(_ view: NSView) -> NSSplitView? { (view as? NSSplitView) ?? view.subviews.lazy.compactMap(split).first }
        return window.contentView.flatMap(split).flatMap { ($0.delegate as? NSSplitViewController)?.splitViewItems.first?.isCollapsed }.map { !$0 }
    }
    func sidebarWidth() -> CGFloat? {
        func split(_ view: NSView) -> NSSplitView? { (view as? NSSplitView) ?? view.subviews.lazy.compactMap(split).first }
        return window.contentView.flatMap(split)?.arrangedSubviews.first?.frame.width
    }
    func state(_ step: String) { print("MODE", step, "sidebar:", sidebarShown().map(String.init) ?? "?", "toolbar:", window.toolbar?.visibleItems?.count ?? -1, "of", window.toolbar?.items.count ?? -1) }
    try await shot("1-tiles"); state("tiles")
    model.attentionState.overviewProjectID = fixture.first.id
    try await shot("2-project"); state("project")
    model.openSchedule(); try await shot("2b-schedule"); state("schedule")
    await fixture.open("a")
    try await shot("3-chat"); state("chat")
    window.setContentSize(NSSize(width: 900, height: 620))
    try await shot("4-chat-small"); state("chat small")
    model.showMode(.chats)
    try await shot("5-chats-small"); state("chats small")
    #expect(sidebarShown() == true && abs((sidebarWidth() ?? 0) - 285) <= 10, "\(String(describing: sidebarWidth()))")
    window.setContentSize(NSSize(width: 1120, height: 720))
    try showFiles()
    try await shot("6-chats"); state("chats")
    model.chatFiles.togglePanel(); try await shot("6a-files"); model.chatFiles.togglePanel()
    let popover = NSHostingView(rootView: ChatPlanPopover(model: model, chat: model.selectedChat!, close: {}).background(DeskPalette.canvas))
    popover.frame = NSRect(origin: .zero, size: popover.fittingSize); popover.layoutSubtreeIfNeeded()
    let bitmap = try #require(popover.bitmapImageRepForCachingDisplay(in: popover.bounds))
    popover.cacheDisplay(in: popover.bounds, to: bitmap)
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: folder.appendingPathComponent("mode-6c-plan-\(language).png"))
    #expect(window.toolbar?.visibleItems?.count == window.toolbar?.items.count)
    await fixture.open("b"); model.showMode(.overview); try await shot("6b-tiles")
    model.showMode(.chats); try await Task.sleep(for: .milliseconds(700))
    model.documentExpanded = true
    try await Task.sleep(for: .milliseconds(700)); #expect(sidebarShown() == false)
    model.showMode(.overview); try await Task.sleep(for: .milliseconds(700)); #expect(sidebarShown() == false)
    model.documentExpanded = false; try await Task.sleep(for: .milliseconds(700)); #expect(sidebarShown() == false)
    model.showMode(.chats); try await Task.sleep(for: .milliseconds(700)); #expect(sidebarShown() == true)
    model.showMode(.overview); model.openAttention()
    AppThemeStore.shared.set(.midnightSlate); window.appearance = AppTheme.midnightSlate.nsAppearance; InterfaceZoom.shared.set(1.4)
    try await shot("7-tiles-dark-zoom"); state("zoom")
    model.showMode(.chats)
    try await shot("8-chats-dark-zoom"); state("chats zoom")
}
