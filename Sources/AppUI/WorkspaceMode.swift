import AppKit
import AppCore
import SwiftUI

/// The main window's mode. Both have the left column with the same footer: Overview lists the projects there and opens chats, the
/// schedule and the archive in place of its tiles; Chats lists the chats beside the open one. `WorkspaceAttentionStore` keeps the mode and what belongs to it.
enum WorkspaceMode: Hashable { case overview, chats }

/// Where Back leads in Overview.
enum OverviewBack: Equatable {
    case overview, project(Project), planArchive(Project), archive

    var title: String {
        switch self {
        case .overview: L10n.text("Обзор", "Overview")
        case .project(let project): project.name
        case .planArchive: L10n.text("Архив планов", "Plan archive")
        case .archive: L10n.text("Архив", "Archive")
        }
    }
}

extension WorkspaceModel {
    var mode: WorkspaceMode { attentionState.mode }
    /// The project whose page Overview shows or goes back to. "Project status" opens hidden projects too.
    var overviewProject: Project? { state.projects.first { !$0.isRemoved && $0.id == attentionState.overviewProjectID } }

    /// Chats keeps the open chat; Overview always opens the tiles of all projects. Returning to the chat that was open in
    /// Overview before looked as if Overview had stopped working.
    /// Not animated: every frame would lay out the conversation at another width. `WorkspacePageMotion` softens the change.
    func showMode(_ target: WorkspaceMode) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            switch target {
            case .overview: openAttention()
            case .chats: attentionState.enterChats()
            }
        }
    }

    /// A category page leads to the tiles it was opened from.
    private var showsOverviewCategory: Bool { showingAttention && !attentionState.overviewShowingPlanArchive && attentionState.overviewTab != .home }

    /// Nil in Chats and on the tiles of all projects.
    var overviewBack: OverviewBack? {
        guard mode == .overview else { return nil }
        let project = overviewProject, planArchive = attentionState.overviewShowingPlanArchive
        if showsOverviewCategory { return project.map { .project($0) } ?? .overview }
        if showingAttention { return project.map { planArchive ? .project($0) : .overview } }
        if showingArchive, archiveViewingChat, selectedChatIsArchived { return .archive }
        return project.map { planArchive ? .planArchive($0) : .project($0) } ?? .overview
    }

    func goBackInOverview() {
        if showsOverviewCategory { openAttention(keepingProject: true, tab: .home); return }
        switch overviewBack {
        case .overview: openAttention()
        case .project: openAttention(keepingProject: true, keepingPlanArchive: false)
        case .planArchive: openAttention(keepingProject: true)
        case .archive: archiveViewingChat = false
        case nil: break
        }
    }

    /// Esc goes back unless a document fills the window or the open chat has a typed message.
    var escapeGoesBack: Bool { overviewBack != nil && !documentExpanded && (showingPage || !composer.hasText) }

    /// Esc outside the composer (`ChatView` handles its own; the open coordinator collapses first, `OverviewCoordinatorView`). True when the key was used.
    func handleEscape(_ event: NSEvent) -> Bool {
        guard !event.isARepeat, escapeGoesBack, !(showingAttention && coordinator.isExpanded), let window = event.window, window === navigation.window,
              !navigation.paletteShown, ImageViewerState.shared.current == nil else { return false }
        // An edited text and a search bar have their own Esc.
        if let text = window.firstResponder as? NSTextView,
           text.isEditable || text.enclosingScrollView?.isFindBarVisible == true { return false }
        // So does a button with the Esc shortcut, such as Close of the files panel.
        if !window.performKeyEquivalent(with: event) { goBackInOverview() }
        return true
    }
}

/// Overview and Chats as two icons at the start of the title bar, with the number of entries that wait for the user.
/// A leaf view, so a change of that number renders only the switch.
struct WorkspaceModeSwitch: View {
    @ObservedObject var model: WorkspaceModel
    /// The chosen mode while the window is still in the old one.
    @State private var chosen: WorkspaceMode?
    var body: some View {
        let count = model.needsYouCount
        AppSegmentedControl(
            title: L10n.text("Режим окна", "Window mode"),
            selection: Binding(get: { chosen ?? model.mode }, set: { target in
                chosen = target
                // The thumb starts to move first; the window's layout then holds the main thread.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { model.showMode(target); chosen = nil }
            }),
            options: [
                AppSelectOption(value: .overview, title: L10n.text("Обзор", "Overview"), symbol: "square.grid.2x2", badge: count,
                                 help: L10n.text("Обзор: что ждёт тебя, что в работе и что готово (⌃⌘1)", "Overview: what waits for you, what is in progress and what is done (⌃⌘1)"),
                                 accessibilityLabel: count > 0 ? L10n.text("Обзор, ждёт тебя: \(count)", "Overview, waiting for you: \(count)") : nil),
                AppSelectOption(value: .chats, title: L10n.text("Чаты", "Chats"), symbol: "list.bullet",
                                 help: L10n.text("Чаты: список чатов и открытый чат (⌃⌘2)", "Chats: the chat list and the open chat (⌃⌘2)")),
            ],
            inToolbar: true
        ).fixedSize().transaction { $0.animation = nil }
    }
}

/// The Go menu's modes and pages, so they open from both modes.
struct WorkspaceModeCommands: View {
    let model: WorkspaceModel
    @ObservedObject var menu: AppMenuState
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Group {
            // Cmd+digit opens recent chats.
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
