import AppKit
import Carbon.HIToolbox
import Combine
import AppCore
import AppTranscript
import SwiftUI

/// Keyboard navigation shared by the menu commands, the command palette and the window: whether the palette is open,
/// the sidebar's visible list for the chat shortcuts, and requests for sheets and popovers that `WorkspaceView` owns.
@MainActor final class WorkspaceNavigation: ObservableObject {
    @Published var paletteShown = false
    /// Mirrored by `WorkspaceView`; not published, so the sidebar's own changes re-render nothing else.
    var sidebar = SidebarListing()
    let requests = PassthroughSubject<WorkspaceViewRequest, Never>()
    /// Shows or hides the project's files beside the open chat; `ChatView` owns that panel.
    let filesToggle = PassthroughSubject<Void, Never>()
    /// Shows or hides the open chat's files; `ChatFilesOverlay` owns that panel.
    let chatFilesToggle = PassthroughSubject<Void, Never>()
    /// Files the open chat changed or cited, for the "…" menu; written by `ChatView`.
    @Published var chatFilesCount = 0
    /// Where the window was; Back and Forward.
    @Published var history = WorkspaceNavigationHistory()
    fileprivate var keyMonitor: Any?
    fileprivate var swipeMonitor: Any?
    fileprivate var swipe = SmartSwipeTracker()
    /// The main window, set by `WorkspaceView`; Esc in other windows is theirs.
    weak var window: NSWindow?
}

/// Something only the window can show: the usage popover in the sidebar dock or a project's settings sheet.
enum WorkspaceViewRequest {
    case usage
    case projectSettings(UUID)
}

extension WorkspaceModel {
    /// The Schedule page from the sidebar dock.
    func openScheduledJob(_ id: UUID) {
        guard jobLedger.jobs.contains(where: { $0.id == id }) else { return }
        selectedScheduledJobID = id.uuidString
        openSchedule()
    }

    func openSchedule() {
        showingArchive = false; showingAttention = false; showingJobs = true
    }

    /// True while a page (archive, schedule, Overview) covers the chat.
    var showingPage: Bool { showingArchive || showingJobs || showingAttention }

    /// Cmd+1…9: the N-th most recently updated chat, the order of the command palette's ⌘1…⌘9 hints.
    func openRecentChat(number: Int) {
        let rows = state.recentChats()
        guard number >= 1, rows.indices.contains(number - 1) else { return }
        openChatFromKeyboard(rows[number - 1])
    }

    /// Previous or next chat in sidebar order, wrapping at the ends.
    func openAdjacentChat(offset: Int) {
        let current = showingPage ? nil : chatID
        guard let id = state.adjacentSidebarChat(from: current, offset: offset, listing: navigation.sidebar) else { return }
        openChatFromKeyboard(id)
    }

    private func openChatFromKeyboard(_ id: String) {
        guard let chat = chat(id) else { return }
        navigation.paletteShown = false
        if chatID == id && !showingPage { return }
        Task { await openChat(chat) }
    }

    /// Matches the chat shortcuts by physical key, so they work in any keyboard layout: with Russian input the
    /// bracket keys type "х" and "ъ", which never match the menu's "{" / "}" key equivalents. Handled events are
    /// consumed, so the menu items (kept to show the shortcuts) do not fire a second time.
    func installNavigationKeys() {
        guard navigation.keyMonitor == nil else { return }
        navigation.keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let action = ChatKey.action(keyCode: Int(event.keyCode), modifiers: event.modifierFlags),
                  NSApp.modalWindow == nil, event.window?.attachedSheet == nil else { return event }
            switch action {
            case .escape: return handleEscape(event) ? nil : event
            case .recent(let number): openRecentChat(number: number)
            case .adjacent(let offset): openAdjacentChat(offset: offset)
            case .history(let step):
                if documentTakesHistoryKeys(in: event.window) { return event }
                navigateHistory(step)
            }
            return nil
        }
        navigation.swipeMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty else { return event }
            if let step = navigation.swipe.step(phase: event.phase, deltaX: event.scrollingDeltaX, deltaY: event.scrollingDeltaY,
                                                inverted: event.isDirectionInvertedFromDevice, taken: { self.swipeIsTaken(event) }) {
                navigateHistory(step)
            }
            return event
        }
    }

    /// The panels of the open chat, from the "…" menu and the View menu.
    func toggleChatFiles() { if !showingPage { navigation.chatFilesToggle.send() } }
    func toggleProjectFiles() { if !showingPage { navigation.filesToggle.send() } }
    func openChatTerminal() {
        if !showingPage, let folder = selectedWorkingDirectory { EditorLauncher.openTerminal(folder) }
    }

    /// Cmd+F: the find bar of the focused document preview or of the open chat.
    static func showFind() {
        let window = NSApp.keyWindow ?? NSApp.mainWindow
        if let target = TranscriptScrollView.findTarget(in: window) { target.showFind() } else { NSSound.beep() }
    }
}

/// The Go menu: command palette, the window's modes and pages, previous/next chat and chats by sidebar position. Menu items show the shortcuts.
struct NavigationCommands: View {
    let model: WorkspaceModel
    @ObservedObject var menu: AppMenuState
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button(L10n.text("Палитра команд…", "Command Palette…")) {
            // The palette lives in the main window; after Cmd+W this brings the window back first.
            openWindow(id: "main")
            model.navigation.paletteShown.toggle()
        }
        .keyboardShortcut("k", modifiers: .command).disabled(!menu.ready)
        Divider()
        WorkspaceModeCommands(model: model, menu: menu)
        Divider()
        Button(L10n.text("Назад", "Back")) { step(-1) }.keyboardShortcut("[", modifiers: .command).disabled(!menu.ready)
        Button(L10n.text("Вперёд", "Forward")) { step(1) }.keyboardShortcut("]", modifiers: .command).disabled(!menu.ready)
        Divider()
        // "{" and "}" are what Shift+[ and Shift+] type; AppKit matches the typed character, shown as ⇧⌘[ and ⇧⌘].
        Button(L10n.text("Предыдущий чат", "Previous Chat")) { model.openAdjacentChat(offset: -1) }
            .keyboardShortcut("{", modifiers: .command).disabled(!menu.ready)
        Button(L10n.text("Следующий чат", "Next Chat")) { model.openAdjacentChat(offset: 1) }
            .keyboardShortcut("}", modifiers: .command).disabled(!menu.ready)
        Menu(L10n.text("Недавние чаты", "Recent Chats")) {
            ForEach(1...9, id: \.self) { number in
                Button(L10n.text("Недавний чат \(number)", "Recent Chat \(number)")) { model.openRecentChat(number: number) }
                    .keyboardShortcut(KeyEquivalent(Character(String(number))), modifiers: .command)
            }
        }.disabled(!menu.ready)
    }
    /// The key equivalent also arrives here when a document preview has no history of its own.
    private func step(_ step: Int) {
        if !model.documentTakesHistoryKeys(in: NSApp.keyWindow) { model.navigateHistory(step) }
    }
}

/// Edit menu: Cmd+F searches the conversation (or the focused document preview).
struct FindCommand: View {
    var body: some View {
        Button(L10n.text("Найти…", "Find…")) { WorkspaceModel.showFind() }
            .keyboardShortcut("f", modifiers: .command)
    }
}

/// The navigation shortcuts by physical key: Cmd+1…9 (recent chats), Cmd+Shift+[ / ] (previous / next chat),
/// Cmd+[ / ] (back / forward) and Esc (back in Overview).
enum ChatKey: Equatable {
    case recent(Int)
    case adjacent(Int)
    /// Back (-1) or forward (1) in the window's history.
    case history(Int)
    /// Back in Overview.
    case escape

    private static let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    static func action(keyCode: Int, modifiers: NSEvent.ModifierFlags) -> ChatKey? {
        let flags = modifiers.intersection([.command, .shift, .option, .control])
        if flags == .command, let index = digits.firstIndex(of: keyCode) { return .recent(index + 1) }
        if flags == .command {
            if keyCode == kVK_ANSI_LeftBracket { return .history(-1) }
            if keyCode == kVK_ANSI_RightBracket { return .history(1) }
        }
        if flags.isEmpty, keyCode == kVK_Escape { return .escape }
        if flags == [.command, .shift] {
            if keyCode == kVK_ANSI_LeftBracket { return .adjacent(-1) }
            if keyCode == kVK_ANSI_RightBracket { return .adjacent(1) }
        }
        return nil
    }
}
