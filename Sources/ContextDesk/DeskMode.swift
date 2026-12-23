import AppKit
import ContextCore
import SwiftUI

/// The main window's mode. Overview hides the sidebar and opens chats, the schedule and the archive in place of its
/// tiles; Chats is the sidebar with the open chat. `DeskAttentionStore` keeps the mode and what belongs to it.
enum DeskMode: Hashable { case overview, chats }

/// What stood in place of the tiles when the user left Overview; it opens again on return.
enum OverviewPlace: Equatable {
    /// Without a chat ID, the new chat of the project.
    case chat(String?, project: UUID?)
    case schedule, archive
}

/// Where Back leads in Overview.
enum OverviewBack: Equatable {
    case overview, project(Project), archive

    var title: String {
        switch self {
        case .overview: L10n.text("Обзор", "Overview")
        case .project(let project): project.name
        case .archive: L10n.text("Архив", "Archive")
        }
    }
}

extension DeskModel {
    var mode: DeskMode { attentionState.mode }
    /// The project whose page Overview shows or goes back to.
    var overviewProject: Project? { state.visibleProjects.first { $0.id == attentionState.overviewProjectID } }

    /// Chats keeps the open chat or page; Overview opens where the user left it. Overview chosen again shows all projects.
    /// Not animated: every frame would lay out the conversation at another width. `DeskPageMotion` softens the change.
    func showMode(_ target: DeskMode) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { changeMode(to: target) }
    }

    private func changeMode(to target: DeskMode) {
        switch (target, mode) {
        case (.chats, .chats): break
        case (.chats, .overview):
            attentionState.enterChats(leaving: showingAttention ? nil : showingArchive ? .archive : showingJobs ? .schedule : .chat(chatID, project: projectID))
        case (.overview, .overview): openAttention()
        case (.overview, .chats): returnToOverview(attentionState.enterOverview())
        }
    }

    private func returnToOverview(_ place: OverviewPlace?) {
        switch place {
        case .schedule: openSchedule()
        case .archive: openArchive()
        case .chat(let id?, _):
            guard let chat = chat(id), !chat.isArchived else { openAttention(keepingProject: true); return }
            showingArchive = false; showingJobs = false
            if chatID != id { Task { await openChat(chat) } }
        case .chat(nil, let project?) where state.visibleProjects.contains { $0.id == project }:
            selectProject(project)
        case .chat, nil: openAttention(keepingProject: true)
        }
    }

    /// Nil in Chats and on the page of all projects.
    var overviewBack: OverviewBack? {
        guard mode == .overview else { return nil }
        if showingAttention { return overviewProject == nil ? nil : .overview }
        if showingArchive, archiveViewingChat, selectedChatIsArchived { return .archive }
        return overviewProject.map(OverviewBack.project) ?? .overview
    }

    func goBackInOverview() {
        switch overviewBack {
        case .overview: openAttention()
        case .project: openAttention(keepingProject: true)
        case .archive: archiveViewingChat = false
        case nil: break
        }
    }

    /// Esc goes back unless a document fills the window or the open chat has a typed message.
    var escapeGoesBack: Bool { overviewBack != nil && !documentExpanded && (showingPage || !composer.hasText) }

    /// Esc outside the composer (`ChatView` handles its own). True when the key was used.
    func handleEscape(_ event: NSEvent) -> Bool {
        guard !event.isARepeat, escapeGoesBack, let window = event.window, window === navigation.window,
              !navigation.paletteShown, ImageViewerState.shared.current == nil else { return false }
        // An edited text and a search bar have their own Esc.
        if let text = window.firstResponder as? NSTextView,
           text.isEditable || text.enclosingScrollView?.isFindBarVisible == true { return false }
        // So does a button with the Esc shortcut, such as Close of the files panel.
        if !window.performKeyEquivalent(with: event) { goBackInOverview() }
        return true
    }
}

/// "Overview | Chats" in the middle of the title bar, with the number of entries that wait for the user.
/// A leaf view, so a change of that number renders only the switch.
struct DeskModeSwitch: View {
    @ObservedObject var model: DeskModel
    /// The chosen mode while the window is still in the old one.
    @State private var chosen: DeskMode?
    var body: some View {
        let count = model.needsYouCount
        DeskSegmentedControl(
            title: L10n.text("Режим окна", "Window mode"),
            selection: Binding(get: { chosen ?? model.mode }, set: { target in
                chosen = target
                // The thumb starts to move first; the window's layout then holds the main thread.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { model.showMode(target); chosen = nil }
            }),
            options: [
                DeskSelectOption(value: .overview, title: L10n.text("Обзор", "Overview"), badge: count,
                                 help: L10n.text("Что ждёт тебя, что в работе и что готово (⌃⌘1)", "What waits for you, what is in progress and what is done (⌃⌘1)"),
                                 accessibilityLabel: count > 0 ? L10n.text("Обзор, ждёт тебя: \(count)", "Overview, waiting for you: \(count)") : nil),
                DeskSelectOption(value: .chats, title: L10n.text("Чаты", "Chats"),
                                 help: L10n.text("Боковая панель и открытый чат (⌃⌘2)", "The sidebar and the open chat (⌃⌘2)")),
            ],
            inToolbar: true
        ).fixedSize().transaction { $0.animation = nil }
    }
}

/// The Go menu's modes and pages, so they open from both modes.
struct DeskModeCommands: View {
    let model: DeskModel
    @ObservedObject var menu: AppMenuState
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Group {
            // Cmd+digit opens recent chats; Cmd+[ is Back of a document preview.
            Button(L10n.text("Обзор", "Overview")) { show { model.showMode(.overview) } }.keyboardShortcut("1", modifiers: [.command, .control])
            Button(L10n.text("Чаты", "Chats")) { show { model.showMode(.chats) } }.keyboardShortcut("2", modifiers: [.command, .control])
            Button(L10n.text("Назад в обзоре", "Back in Overview")) { show { model.goBackInOverview() } }.keyboardShortcut(.leftArrow, modifiers: [.command, .control])
            Divider()
            Button(L10n.text("Расписание", "Schedule")) { show { model.openSchedule() } }
            Button(L10n.text("Архив", "Archive")) { show { model.openArchive() } }
        }.disabled(!menu.ready)
    }
    /// After Cmd+W the window comes back first.
    private func show(_ change: () -> Void) { openWindow(id: "main"); change() }
}
