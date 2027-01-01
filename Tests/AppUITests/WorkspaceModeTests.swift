import AgentContract
import AppKit
import Foundation
import QuartzCore
import SwiftUI
import Testing
import AppTranscript
@testable import AppCore
@testable import AppUI

@MainActor private struct ModeFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model: WorkspaceModel, first: Project, second: Project

    init() {
        model = WorkspaceModel(agents: [], store: AppStore(file: root.appendingPathComponent("state.sqlite")),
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
    /// The next step's card while another chat works in the same folder.
    func showHandoffWithWarning() async throws {
        model.handoffProposalDirectory = root.appendingPathComponent("proposals")
        var busy = chat("busy", first); busy.title = "Launch handoff card navigation"
        model.state.chats.append(busy)
        model.runs["busy"] = ChatRunState(running: true)
        try HandoffProposalInbox.write(HandoffProposal(id: "card", sourceChatID: "a", targetProjectID: first.id, targetProjectName: "first",
                                                       title: "Next", prompt: "Do it"), directory: model.handoffProposalDirectory)
        await model.refreshHandoffProposalsAsync()
        #expect(model.currentHandoffProposal != nil)
        #expect(model.handoffParallelEditConflict(projectID: first.id, sourceChatID: "a", useWorktree: false) != nil)
    }
}

@Test(arguments: [true, false]) @MainActor func theWindowStartsInOverviewWhenThereAreProjects(hasProject: Bool) async throws {
    let fixture = ModeFixture(); defer { fixture.remove() }
    let store = AppStore(file: fixture.root.appendingPathComponent("boot.sqlite"))
    var state = SavedState(); state.projects = hasProject ? [fixture.first] : []
    try await store.save(state)
    let model = WorkspaceModel(agents: [], store: store, capabilityLedger: CapabilityLedger(file: fixture.root.appendingPathComponent("boot-ledger.sqlite")),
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
    #expect(model.mode == .overview && model.showingAttention && model.attentionState.overviewTab == .home)
    model.openAttention(tab: .category(.questions))
    #expect(model.attentionState.overviewTab == .category(.questions))
    // Back from a chat returns to the tab the user left.
    await model.focusAction(threadID: "b"); model.goBackInOverview()
    #expect(model.showingAttention && model.attentionState.overviewTab == .category(.questions))
}

@Test @MainActor func backFromACategoryLeadsToTheTilesItWasOpenedFrom() async {
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    model.openAttention(tab: .category(.attention))
    #expect(model.overviewBack == .overview)
    model.goBackInOverview()
    #expect(model.showingAttention && model.attentionState.overviewTab == .home && model.overviewBack == nil)
    model.openOverviewProject(fixture.first.id, tab: .category(.attention))
    #expect(model.overviewBack == .project(fixture.first))
    model.goBackInOverview()
    #expect(model.overviewProject == fixture.first && model.attentionState.overviewTab == .home && model.overviewBack == .overview)
    model.attentionState.overviewTab = .backlog
    #expect(model.currentLocation == .overviewProject(fixture.first.id, .backlog) && model.overviewBack == .project(fixture.first))
    model.goBackInOverview()
    #expect(model.overviewProject == fixture.first && model.attentionState.overviewTab == .home)
    // Neither another project nor the common page takes the category over.
    model.attentionState.overviewTab = .category(.done)
    model.openOverviewProject(fixture.first.id)
    #expect(model.attentionState.overviewTab == .home)
    model.attentionState.overviewTab = .category(.done)
    model.openAttention()
    #expect(model.overviewProject == nil && model.attentionState.overviewTab == .home)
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
    window.contentView = NSHostingView(rootView: WorkspaceView(model: model))
    window.orderBack(nil); defer { window.orderOut(nil) }
    // The chat's field; the coordinator on the page has its own.
    model.coordinator.composer.text = "To the coordinator"
    func editor() -> ComposerTextView? {
        func find(_ view: NSView) -> ComposerTextView? {
            (view as? ComposerTextView).flatMap { $0.string == model.coordinator.composer.text ? nil : $0 } ?? view.subviews.lazy.compactMap(find).first
        }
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

/// Collapsing an expanded document preview (Markdown or Quick Look media) must not leave a transparent
/// NSViewRepresentable host over the chat blocking clicks to the composer and transcript.
@Test @MainActor func collapsingExpandedPreviewLeavesChatInteractive() async throws {
    _ = NSApplication.shared
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
    let markdown = fixture.root.appendingPathComponent("note.md")
    try "# Hello\n\nBody".write(to: markdown, atomically: true, encoding: .utf8)
    let quickLook = fixture.root.appendingPathComponent("clip.txt")
    try "Quick Look body".write(to: quickLook, atomically: true, encoding: .utf8)

    try await model.store.save(model.state)
    try await model.store.recordTranscriptItem(TranscriptItem(id: "a1", kind: "assistant", text: "Files ready"),
                                               conversationID: "a", source: .init(connection: .appClaude, nativeID: "a"))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: WorkspaceView(model: model))
    host.sceneBridgingOptions = .all
    window.contentView = host
    window.orderBack(nil); defer { window.orderOut(nil) }
    model.coordinator.composer.text = "Coord"

    func findEditor() -> ComposerTextView? {
        func find(_ view: NSView) -> ComposerTextView? {
            (view as? ComposerTextView).flatMap { $0.string == model.coordinator.composer.text ? nil : $0 } ?? view.subviews.lazy.compactMap(find).first
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return window.contentView.flatMap(find)
    }
    func findTranscript() -> TranscriptScrollView? {
        func find(_ view: NSView) -> TranscriptScrollView? {
            if let tr = view as? TranscriptScrollView, !tr.isDocument, tr.onOpenFile != nil { return tr }
            return view.subviews.lazy.compactMap(find).first
        }
        window.contentView?.layoutSubtreeIfNeeded()
        return window.contentView.flatMap(find)
    }
    func assertChatInteractive(_ label: String) throws {
        window.contentView?.layoutSubtreeIfNeeded()
        let ed = try #require(findEditor(), "\(label): no editor")
        let edHit = host.hitTest(ed.convert(NSPoint(x: ed.bounds.midX, y: ed.bounds.midY), to: nil))
        #expect(ed.isEditable, "\(label): editor not editable")
        #expect(edHit === ed || edHit?.isDescendant(of: ed) == true, "\(label): editor hit was \(String(describing: edHit))")
        let tr = try #require(findTranscript(), "\(label): no transcript")
        let trHit = host.hitTest(tr.convert(NSPoint(x: tr.bounds.midX, y: tr.bounds.midY), to: nil))
        #expect(trHit === tr || trHit?.isDescendant(of: tr) == true, "\(label): transcript hit was \(String(describing: trHit))")
    }

    await fixture.open("a")
    #expect(await fixture.eventually { findEditor()?.isEditable == true && findTranscript() != nil })
    try assertChatInteractive("before-preview")

    let expandKey = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
                                                  windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                                  isARepeat: false, keyCode: 36))
    let escKey = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                               windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                               isARepeat: false, keyCode: 53))

    func pressUntil(_ event: NSEvent, _ condition: () -> Bool) async -> Bool {
        for _ in 0..<60 {
            if condition() { return true }
            _ = window.performKeyEquivalent(with: event)
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    for (label, url) in [("markdown", markdown), ("quicklook", quickLook)] {
        let tr = try #require(findTranscript(), "\(label): no transcript to open preview")
        tr.onOpenFile?(url, nil)
        #expect(await pressUntil(expandKey) { model.documentExpanded }, "\(label): did not expand")
        try await Task.sleep(for: .milliseconds(250))
        #expect(await pressUntil(escKey) { !model.documentExpanded }, "\(label): did not collapse")
        try await Task.sleep(for: .milliseconds(250))
        _ = window.performKeyEquivalent(with: escKey)
        try await Task.sleep(for: .milliseconds(250))
        try assertChatInteractive("after-\(label)")
    }
}

/// In the middle of the window the switch was under the screen's notch; it stands after the window buttons in both modes. Both
/// modes show the left column; only an expanded document hides it.
@Test @MainActor func theSwitchStaysByTheWindowButtonsAndTheSidebarComesBack() async throws {
    _ = NSApplication.shared
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    await fixture.open("a"); model.showMode(.chats)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 700), styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
                          backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: WorkspaceView(model: model).transaction { $0.disablesAnimations = true })
    host.sceneBridgingOptions = .all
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
    #expect(try #require(switchFrame()).width <= TitlebarModeSwitch.width)
    for _ in 0..<2 {
        model.showMode(.overview)
        #expect(await fixture.eventually { sidebarShown() == true })
        #expect(atTheStart())
        model.showMode(.chats)
        #expect(await fixture.eventually { sidebarShown() == true })
        #expect(atTheStart())
    }
    window.setContentSize(NSSize(width: 900, height: 620))
    #expect(atTheStart())
    model.documentExpanded = true
    #expect(await fixture.eventually { sidebarShown() == false })
    #expect(atTheStart())
    model.documentExpanded = false
    #expect(await fixture.eventually { sidebarShown() == true })
    #expect(atTheStart())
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
@Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHBOARD_OVERVIEW_CAPTURE"] != nil))
@MainActor func workspaceModeCapture() async throws {
    let environment = ProcessInfo.processInfo.environment
    let folder = URL(fileURLWithPath: try #require(environment["SWITCHBOARD_OVERVIEW_CAPTURE"])), language = environment["SWITCHBOARD_OVERVIEW_LANGUAGE"] ?? "en"
    UserDefaults.standard.setVolatileDomain([AppLanguage.preferenceKey: language], forName: UserDefaults.argumentDomain)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    _ = NSApplication.shared
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove(); InterfaceZoom.shared.set(1); AppThemeStore.shared.set(.defaultTheme) }
    model.state.chats[0].title = "A chat with a very long title that never fits into the toolbar of a small window next to the mode switch"
    model.state.chats[0].turnCheck = TurnCheck(checkedUpdatedAt: model.state.chats[0].updated, waits: true, summary: "Which one?")
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 720), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: WorkspaceView(model: model).environment(\.locale, L10n.locale).modifier(InterfaceZoomed()).frame(minWidth: 900, minHeight: 620))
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
    var coordinator = fixture.chat("coordinator", fixture.first)
    coordinator.coordinator = true
    var saved = model.state; saved.chats.append(coordinator)
    try await model.store.save(saved)
    for item in [TranscriptItem(id: "u", kind: "user", text: "Fix the login in second and tell me what is going on"),
                 TranscriptItem(id: "a", kind: "assistant", text: "I prepared a card for **second**.\n\n- Waiting for you: one question in \"Chat a\".\n- Running: nothing.\n- Done: the cart fix, checked and committed.")] {
        try await model.store.recordTranscriptItem(item, conversationID: coordinator.id, source: .init(connection: .appClaude, nativeID: coordinator.id))
    }
    model.state = saved
    try await shot("2c-coordinator")
    model.attentionState.overviewProjectID = nil
    model.handoffProposals = [HandoffProposal(sourceChatID: coordinator.id, targetProjectID: fixture.second.id, targetProjectName: "second",
                                              title: "Fix the login", prompt: "The login form refuses a correct password. Find the cause, fix it and check the form in the browser.")]
    try await shot("2d-coordinator-card")
    window.setContentSize(NSSize(width: 900, height: 620)); try await shot("2e-coordinator-card-small")
    window.setContentSize(NSSize(width: 1120, height: 720)); model.handoffProposals = []
    model.openSchedule(); try await shot("2b-schedule"); state("schedule")
    await fixture.open("a")
    try await shot("3-chat"); state("chat")
    window.setContentSize(NSSize(width: 900, height: 620))
    try await shot("4-chat-small"); state("chat small")
    model.showMode(.chats)
    try await shot("5-chats-small"); state("chats small")
    #expect(sidebarShown() == true && abs((sidebarWidth() ?? 0) - 285) <= 10, "\(String(describing: sidebarWidth()))")
    window.setContentSize(NSSize(width: 1120, height: 720))
    try await shot("6-chats"); state("chats")
    #expect(window.toolbar?.visibleItems?.count == window.toolbar?.items.count)
    await fixture.open("b"); model.showMode(.overview); try await shot("6b-tiles")
    model.showMode(.chats); try await Task.sleep(for: .milliseconds(700))
    model.documentExpanded = true
    try await Task.sleep(for: .milliseconds(700)); #expect(sidebarShown() == false)
    model.showMode(.overview); try await Task.sleep(for: .milliseconds(700)); #expect(sidebarShown() == false)
    model.documentExpanded = false; try await Task.sleep(for: .milliseconds(700)); #expect(sidebarShown() == true)
    model.showMode(.chats); try await Task.sleep(for: .milliseconds(700)); #expect(sidebarShown() == true)
    model.showMode(.overview); model.openAttention()
    AppThemeStore.shared.set(.midnightSlate); window.appearance = AppTheme.midnightSlate.nsAppearance; InterfaceZoom.shared.set(1.4)
    try await shot("7-tiles-dark-zoom"); state("zoom")
    model.showMode(.chats)
    try await shot("8-chats-dark-zoom"); state("chats zoom")
}

/// The line above the composer shows only what is active, in one row of a constant height.
@Test @MainActor func theActivityStripIsOneLineAndDisappearsWhenIdle() async {
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    #expect(ChatActivityStrip.segments(busy: false, work: false, servers: 0).isEmpty)
    #expect(ChatActivityStrip.segments(busy: true, work: false, servers: 2) == [.turn, .servers])
    func height(width: CGFloat) -> CGFloat {
        let strip = ChatActivityStrip(model: model, chatID: "a", serverLabel: nil, folder: nil, columnWidth: 720, serversOverride: [])
        return NSHostingController(rootView: strip).sizeThatFits(in: CGSize(width: width, height: 1000)).height
    }
    #expect(height(width: 800) == 0)
    model.runs["a"] = ChatRunState(running: true)
    let shown = height(width: 800)
    #expect(shown > 0 && shown <= .ui(44) && height(width: 420) == shown)
}

private let longLine = String(repeating: "A long line about /Users/example/project/file.swift. ", count: 30)

/// What can take room from the conversation. Add a new card of the chat here.
private enum ChatCard: String, CaseIterable, Sendable {
    case handoffWithWarning, approval, approvalWithCoordinatorNote, accessRequest, errorAndWarning, highContextNudge, everythingAtOnce, handoffWithWarningAndFiles
    case coldSessionBanner, coldSessionErrorBanner

    @MainActor func show(in fixture: ModeFixture) async throws {
        let model = fixture.model
        switch self {
        case .handoffWithWarning: try await fixture.showHandoffWithWarning()
        case .approval:
            model.pending = [PendingAction(interaction: AgentInteraction(id: UUID(), session: .init(connection: .appClaude, nativeID: "a"), turn: "t",
                                                                         kind: .approval(canAllow: true), reason: longLine, details: longLine,
                                                                         command: longLine, workingDirectory: "/tmp"), threadID: "a")]
        case .approvalWithCoordinatorNote:
            try await Self.approval.show(in: fixture)
            model.coordinatorAccess.banners[try #require(model.pending.first?.id)] = CoordinatorAccessBanner(kind: .suggestDeny, reason: longLine)
        case .accessRequest:
            var change = SettingsProposal.Change(project: fixture.first.path); change.addCommands = ["zsh payload.sh"]
            let review = SettingsProposalReview(id: "access.json", proposal: SettingsProposal(chat: "a", reason: longLine, changes: [change]), state: model.state)
            model.settingsProposals = [review]
            model.settingsProposalBoundaryNotes = [review.id: [SettingsProposalBoundaryNote(projectID: fixture.first.id, command: "zsh payload.sh",
                                                                                            provider: "Claude", effect: .leavesBoundary(set: nil))]]
            #expect(model.currentSettingsProposal != nil)
        case .errorAndWarning: model.error = longLine; model.warning = longLine
        case .highContextNudge:
            let index = try #require(model.state.chats.firstIndex(where: { $0.id == "a" }))
            model.state.chats[index].nativeSession = .init(connection: AgentConnectionID(agent: .antigravity, id: UUID()), nativeID: "a")
            var worker = CodingWorkerState(id: "cw-nudge", goal: "Task", model: "claude-opus-5-6", effort: "medium", maxTurns: 45, timeoutSeconds: 1200)
            worker.status = .completed
            model.state.chats[index].codingWorker = worker
            model.activity.replaceUsage(["a": UsageSnapshot(last: HighContextNudgePolicy.contextThresholdTokens, window: 1_000_000)])
            #expect(HighContextNudgePolicy.shouldShow(
                agent: model.state.chats[index].nativeSession?.connection.agent,
                isCoordinator: model.state.chats[index].isCoordinator,
                isScheduled: model.state.chats[index].isScheduledRecord || model.state.chats[index].scheduledJobID != nil,
                isArchived: model.state.chats[index].isArchived,
                isWorking: false,
                lastContextTokens: model.activity.usage["a"]?.last,
                workers: model.state.chats[index].allCodingWorkers,
                isDismissed: model.dismissedHighContextChatIDs.contains("a")
            ))
        case .everythingAtOnce:
            for card in [Self.handoffWithWarning, .approval, .errorAndWarning, .highContextNudge] { try await card.show(in: fixture) }
            model.state.queuedMessages = (0..<3).map {
                QueuedMessage(id: "q\($0)", threadID: "a", projectID: fixture.first.id, text: longLine, model: "claude", effort: "")
            }
        case .handoffWithWarningAndFiles:
            try await fixture.showHandoffWithWarning()
            model.navigation.filesToggle.send()
        case .coldSessionBanner:
            let index = try #require(model.state.chats.firstIndex(where: { $0.id == "a" }))
            model.state.chats[index].coldSessionRef = ColdSessionRef(state: .cold, remoteName: "sessions/a")
            #expect(model.coldSessionNotice(for: model.state.chats[index]) == .cold)
        case .coldSessionErrorBanner:
            try await Self.coldSessionBanner.show(in: fixture)
            model.coldRestoreErrors = ["a": .quotaExceeded]
        }
    }
}

/// Whatever stands above the message field, the conversation scrolls to its end and the field stays in the window. A split view, and an
/// inspector inside it, measure their content at zero width, where a wrapped text is thousands of points tall; the chat took that height
/// and its lower part left the window (Daniil, 2026-12-20 and 2026-12-25).
/// One window at a time: several at once hold the main thread past the deadlines of other tests.
@Test(.serialized, arguments: ChatCard.allCases) @MainActor
private func noCardPushesTheChatOutOfTheWindow(card: ChatCard) async throws {
    _ = NSApplication.shared
    let fixture = ModeFixture(), model = fixture.model; defer { fixture.remove() }
    try await model.store.save(model.state)
    for index in 0..<12 {
        try await model.store.recordTranscriptItem(TranscriptItem(id: "m\(index)", kind: "assistant", text: longLine),
                                                   conversationID: "a", source: .init(connection: .appClaude, nativeID: "a"))
    }
    await fixture.open("a"); model.showMode(.chats)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1300, height: 850),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    let host = NSHostingView(rootView: WorkspaceView(model: model).transaction { $0.disablesAnimations = true })
    host.sceneBridgingOptions = .all
    window.contentView = host
    // Disable SwiftUI animations and keep the layout window offscreen with explicit run-loop / CA flushes:
    // animated `.inspector` expansion runs a ~450 ms NSSplitViewController display-link animation that stalls
    // once the display sleeps under a locked screen (CGSSessionScreenIsLocked=Yes).
    func flushLayout() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        CATransaction.flush()
        window.layoutIfNeeded()
        host.layoutSubtreeIfNeeded()
    }
    func find<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool) -> T? {
        if let hit = view as? T, matches(hit) { return hit }
        for child in view.subviews {
            if let hit = find(type, in: child, where: matches) { return hit }
        }
        return nil
    }
    func transcript() -> TranscriptScrollView? { find(TranscriptScrollView.self, in: host) { !$0.isDocument && $0.onOpenFile != nil } }
    func field() -> ComposerTextView? { find(ComposerTextView.self, in: host) { $0.isEditable } }
    #expect(await fixture.eventually { flushLayout(); return transcript() != nil && field() != nil })
    try await card.show(in: fixture)
    for height: CGFloat in [850, 620] {
        window.setContentSize(NSSize(width: 1300, height: height))
        for _ in 0..<25 { flushLayout(); try await Task.sleep(for: .milliseconds(10)) }
        let text = try #require(transcript()), composer = try #require(field())
        if card == .handoffWithWarningAndFiles {
            // About 1010 points without the panel, 490 beside it.
            #expect(await fixture.eventually { flushLayout(); return text.frame.width < 600 }, "the files panel is not open: \(text.frame.width)")
        }

        let visible = host.bounds
        let textFrame = text.convert(text.bounds, to: host), fieldFrame = composer.convert(composer.bounds, to: host)
        #expect(host.frame.height <= height + 1, "\(card) \(height)")
        #expect(visible.contains(fieldFrame), "\(card) \(height): field \(fieldFrame) in \(visible)")
        #expect(visible.insetBy(dx: -1, dy: -1).contains(textFrame), "\(card) \(height): conversation \(textFrame) in \(visible)")
        #expect(textFrame.height >= 60, "\(card) \(height): conversation \(textFrame)")
        // The text is laid out as it comes into view, so its end moves while scrolling to it.
        #expect(await fixture.eventually {
            text.transcript.scroll(NSPoint(x: 0, y: text.transcript.frame.maxY)); flushLayout()
            return text.contentView.bounds.maxY >= text.transcript.frame.maxY - 1
        }, "\(card) \(height): \(text.contentView.bounds) of \(text.transcript.frame)")
    }
}
