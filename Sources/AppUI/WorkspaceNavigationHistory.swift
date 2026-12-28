import AppKit
import AppCore
import AppTranscript
import Quartz
import SwiftUI

/// One place the window can show; Back and Forward return to it.
enum WorkspaceLocation: Hashable {
    case overview(OverviewTab)
    case overviewProject(UUID, OverviewTab = .home)
    case overviewPlanArchive(UUID)
    case schedule(String?)
    case archive
    case chat(String, WorkspaceMode)
    case newChat(UUID, WorkspaceMode)
}

/// The visited places with the current one, as in a browser: a new place drops everything ahead of it.
struct WorkspaceNavigationHistory: Equatable {
    static let limit = 100
    private(set) var entries: [WorkspaceLocation] = []
    private(set) var index = -1

    var current: WorkspaceLocation? { entries.indices.contains(index) ? entries[index] : nil }

    /// Recording the current place again changes nothing, so a place restored by `move` is not added twice.
    mutating func record(_ location: WorkspaceLocation) {
        guard location != current else { return }
        // The Schedule page selects its first job by itself.
        if current == .schedule(nil), case .schedule = location { entries[index] = location; return }
        entries.removeSubrange((index + 1)...)
        entries.append(location)
        entries.removeFirst(max(0, entries.count - Self.limit))
        index = entries.count - 1
    }

    /// The nearest place in the direction of `step` that still exists and differs from the current one.
    func target(_ step: Int, isAvailable: (WorkspaceLocation) -> Bool) -> Int? {
        var next = index + step
        while entries.indices.contains(next) {
            if entries[next] != current, isAvailable(entries[next]) { return next }
            next += step
        }
        return nil
    }

    mutating func move(_ step: Int, isAvailable: (WorkspaceLocation) -> Bool) -> WorkspaceLocation? {
        guard let next = target(step, isAvailable: isAvailable) else { return nil }
        index = next
        return current
    }
}

extension WorkspaceModel {
    var currentLocation: WorkspaceLocation? {
        if showingAttention {
            guard let project = overviewProject else { return .overview(attentionState.overviewTab) }
            return attentionState.overviewShowingPlanArchive ? .overviewPlanArchive(project.id) : .overviewProject(project.id, attentionState.overviewTab)
        }
        if showingArchive, !(archiveViewingChat && selectedChatIsArchived) { return .archive }
        if showingJobs { return .schedule(selectedScheduledJobID) }
        return chatID.map { .chat($0, mode) } ?? projectID.map { .newChat($0, mode) }
    }

    /// `WorkspaceView` calls it for every change of `currentLocation`, after all parts of one transition are in place.
    func recordLocation() {
        guard let location = currentLocation, navigation.history.current != location else { return }
        let previous = navigation.history.current
        navigation.history.record(location)
        recordLocationChangeUIAction(previous: previous, next: location)
    }

    var canGoBack: Bool { navigation.history.target(-1, isAvailable: isAvailable) != nil }
    var canGoForward: Bool { navigation.history.target(1, isAvailable: isAvailable) != nil }
    func goBack() { navigateHistory(-1) }
    func goForward() { navigateHistory(1) }

    func navigateHistory(_ step: Int) {
        guard let location = navigation.history.move(step, isAvailable: isAvailable) else { return }
        recordHistoryNavigationUIAction(step: step)
        navigation.paletteShown = false
        restore(location)
    }

    private func isAvailable(_ location: WorkspaceLocation) -> Bool {
        func exists(_ project: UUID) -> Bool { state.projects.contains { $0.id == project && !$0.isRemoved } }
        switch location {
        case .overview, .archive, .schedule(nil): return true
        case .schedule(let job?): return jobLedger.jobs.contains { $0.id.uuidString == job }
        case .overviewProject(let project, _), .overviewPlanArchive(let project), .newChat(let project, _): return exists(project)
        case .chat(let id, _): return chat(id) != nil && !isChangingChat(id)
        }
    }

    private func restore(_ location: WorkspaceLocation) {
        switch location {
        case .overview(let tab): openAttention(tab: tab)
        case .overviewProject(let project, let tab): openOverviewProject(project, tab: tab)
        case .overviewPlanArchive(let project): openOverviewPlanArchive(for: project)
        case .schedule(let job): selectedScheduledJobID = job; openSchedule()
        case .archive: openArchive()
        case .newChat(let project, let mode): enter(mode); selectProject(project)
        case .chat(let id, let mode):
            guard let chat = chat(id) else { return }
            // The mode changes together with the chat: a render between them would record the old chat in the new mode.
            Task { enter(mode); await openChat(chat) }
        }
    }

    private func enter(_ target: WorkspaceMode) {
        switch target {
        case .chats: attentionState.enterChats()
        // Only the Overview page enters Overview; the place that opens next replaces the page.
        case .overview: if mode != .overview { showingAttention = true }
        }
    }

    /// Cmd+[ and Cmd+] belong to a document preview that fills the window or holds the keyboard.
    func documentTakesHistoryKeys(in window: NSWindow?) -> Bool {
        if documentExpanded { return true }
        var view = window?.firstResponder as? NSView
        while let current = view {
            if (current as? TranscriptScrollView)?.isDocument == true || current is QLPreviewView { return true }
            view = current.superview
        }
        return false
    }

    /// Whether a two-finger swipe that starts here belongs to something else than the window's history.
    func swipeIsTaken(_ event: NSEvent) -> Bool {
        guard let window = event.window, window === navigation.window, window.attachedSheet == nil, NSApp.modalWindow == nil,
              !navigation.paletteShown, !documentExpanded, ImageViewerState.shared.current == nil,
              let content = window.contentView else { return true }
        let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        return SmartSwipeTracker.scrollsHorizontally(content.hitTest(point))
    }
}

/// Turns one two-finger trackpad gesture into at most one step of the history: fingers to the right go back (-1), to the left forward (1).
struct SmartSwipeTracker {
    static let threshold: CGFloat = 70
    private var x: CGFloat = 0, y: CGFloat = 0
    private var tracking = false

    /// `inverted` is `isDirectionInvertedFromDevice`: with natural scrolling the deltas follow the fingers.
    mutating func step(phase: NSEvent.Phase, deltaX: CGFloat, deltaY: CGFloat, inverted: Bool, taken: () -> Bool) -> Int? {
        if phase.contains(.began) { x = 0; y = 0; tracking = !taken() }
        guard tracking else { return nil }
        if !phase.isDisjoint(with: [.ended, .cancelled]) { tracking = false; return nil }
        x += inverted ? deltaX : -deltaX
        y += abs(deltaY)
        // A vertical scroll stays one to its end, whatever sideways drift it has.
        guard y <= max(abs(x), 20) else { tracking = false; return nil }
        guard abs(x) >= Self.threshold else { return nil }
        tracking = false
        return x > 0 ? -1 : 1
    }

    @MainActor static func scrollsHorizontally(_ hit: NSView?) -> Bool {
        var view = hit
        while let current = view {
            if let scroll = current as? NSScrollView, let document = scroll.documentView,
               document.frame.width > scroll.contentView.bounds.width + 1 { return true }
            view = current.superview
        }
        return false
    }
}

/// ‹ › before the page's name.
struct HistoryArrows: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var navigation: WorkspaceNavigation

    var body: some View {
        HStack(spacing: 0) {
            arrow("chevron.left", L10n.text("Назад", "Back"), key: "⌘[", enabled: model.canGoBack) { model.goBack() }
            arrow("chevron.right", L10n.text("Вперёд", "Forward"), key: "⌘]", enabled: model.canGoForward) { model.goForward() }
        }
    }

    private func arrow(_ symbol: String, _ title: String, key: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 13, weight: .semibold)).foregroundStyle(AppPalette.inkSoft)
                .opacity(enabled ? 1 : 0.3).frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .buttonStyle(PointerButtonStyle(base: .plain)).disabled(!enabled)
        .help("\(title) (\(key))").accessibilityLabel(title)
    }
}
