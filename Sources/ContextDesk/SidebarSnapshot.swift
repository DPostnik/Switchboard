import Foundation
import SwiftUI
import ContextCore

/// What a sidebar chat row shows from the model besides the chat itself.
struct SidebarChatRow: Equatable, Identifiable {
    let chat: Chat
    var id: String { chat.id }
    let busy: Bool
    /// What the chat needs from the user (`ChatState`).
    let waiting: ChatState.Waiting?
    let restartWaiting: Bool
    let browserOpen: Bool
    /// Being deleted, archived or reconfigured: the row is disabled.
    let changing: Bool
    /// Favorites name their project.
    let projectName: String?
    let projectPath: String?
}

/// Minimal chat identity carried by `SidebarProjectRow` so the project header can track live background
/// activity from `ChatActivityStore` without rebuilding `SidebarSnapshot`.
struct SidebarProjectChat: Equatable {
    let id: String
    let title: String
}

/// A project of the sidebar list with its shown chat rows.
struct SidebarProjectRow: Equatable, Identifiable {
    let project: Project
    var id: UUID { project.id }
    let expanded: Bool
    /// Rows under the header (`SidebarSection.limit`) and the project's chats in the list; the rest waits behind "Show more".
    let limit: Int
    let total: Int
    let rows: [SidebarChatRow]
    /// Chats behind the "Done" line and the rows shown under it; none while it is closed.
    let doneTotal: Int
    let doneRows: [SidebarChatRow]
    let hasChats: Bool
    let runningChatTitles: [String]
    let runningChatIDs: Set<String>
    let projectChats: [SidebarProjectChat]
    /// A chat waits for an action or for the app restart (amber dot).
    let waiting: Bool
    let unread: Bool
    /// The project's folder is gone (`DeskModel.projectFolderMissing`).
    let missing: Bool

    /// Titles of chats in this project whose agent is actively working (main turn or running sub-agents).
    @MainActor func runningAgentChatTitles(activity: ChatActivityStore) -> [String] {
        projectChats.filter { runningChatIDs.contains($0.id) || activity.hasRunningSubagents(for: $0.id) }.map(\.title)
    }

    /// Allocation-free check for whether any chat in this project has a running turn or sub-agent.
    @MainActor func hasRunningAgentActivity(activity: ChatActivityStore) -> Bool {
        projectChats.contains(where: { runningChatIDs.contains($0.id) || activity.hasRunningSubagents(for: $0.id) })
    }

    /// Titles of chats in this project running background tasks (dev servers, shell commands, watchers).
    @MainActor func backgroundTaskChatTitles(activity: ChatActivityStore) -> [String] {
        projectChats.filter { activity.hasBackgroundTaskActivity(for: $0.id) }.map(\.title)
    }

    /// Allocation-free check for whether any chat in this project has a running background task.
    @MainActor func hasBackgroundTaskActivity(activity: ChatActivityStore) -> Bool {
        projectChats.contains(where: { activity.hasBackgroundTaskActivity(for: $0.id) })
    }

    /// Titles of chats in this project that have any active work (agent turns, sub-agents, or background tasks).
    @MainActor func activeChatTitles(activity: ChatActivityStore) -> [String] {
        projectChats.filter { runningChatIDs.contains($0.id) || activity.hasBackgroundActivity(for: $0.id) }.map(\.title)
    }
}

/// Everything the sidebar's project and chat list reads from the model, as values. `DeskView` builds it on each
/// publication and the list renders only from it (`SidebarRowsList`), so a publication that changes none of it, such as a
/// chat being opened elsewhere in the window or the composer's state, skips the whole list instead of re-rendering every
/// row and project header. Git, pull request and background wait badges come from Observation stores the rows read
/// directly; they refresh the rows on their own.
struct SidebarSnapshot: Equatable {
    var hasFavorites = false
    var favorites: [SidebarChatRow] = []
    var projects: [SidebarProjectRow] = []
    var matching = 0
    var hidden = 0
    /// Projects the user hid from the list; the button next to "Projects" shows them again.
    var hiddenProjects: [Project] = []
    var chatID: String?
    var projectID: UUID?
    /// The schedule, Overview or archive page is open: no chat or project row is selected.
    var pageOpen = false
}

/// The list's own interaction state from `DeskView`, compared with the snapshot.
struct SidebarListState: Equatable {
    var selection = ChatSelection()
    var menuRowID: String?
    var dropTargetProjectID: UUID?
    var dropTargetChatID: String?
    var pressedRowID: String?
    var searching = false
    var reduceMotion = false
    var differentiateWithoutColor = false
}

/// Renders `content` only when the snapshot or the list state changed; the content closure must read nothing else that
/// `ObservableObject`s publish (Observation stores are fine: their reads are tracked by this view).
struct SidebarRowsList<Content: View>: View, Equatable {
    let snapshot: SidebarSnapshot
    let state: SidebarListState
    @ViewBuilder let content: (SidebarSnapshot, SidebarListState) -> Content
    var body: some View { content(snapshot, state) }
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.snapshot == rhs.snapshot && lhs.state == rhs.state }
}

struct SidebarSnapshotMemoKey: Equatable {
    let listing: SidebarListing
    let stateRevision: UInt64
    let pendingRevision: UInt64
    let runsRevision: UInt64
    let proposalsRevision: UInt64
    let signals: ChatStateSignals
    let sidebarInputsRevision: UInt64
    let chatID: String?
    let projectID: UUID?
    let pageOpen: Bool
}

extension DeskModel {
    /// Instrumentation counter incremented each time `sidebarSnapshot(_:)` constructs a `SidebarChatRow`.
    /// Used by `SidebarSnapshotTests` to track unaffected-row recomputations against the 0A-2 baseline.
    static var sidebarRowBuildCount = 0

    func sidebarSnapshot(_ listing: SidebarListing) -> SidebarSnapshot {
        let pageOpen = showingJobs || showingAttention || showingArchive
        let signals = chatStateSignals
        let key = SidebarSnapshotMemoKey(
            listing: listing,
            stateRevision: stateRevision,
            pendingRevision: pendingRevision,
            runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision,
            signals: signals,
            sidebarInputsRevision: sidebarInputsRevision,
            chatID: chatID,
            projectID: projectID,
            pageOpen: pageOpen
        )
        if let cached = sidebarSnapshotCache, cached.key == key {
            return cached.value
        }
        let context = chatStateContext(), restartWaiting = signals.restart
        func waiting(_ chat: Chat) -> ChatState.Waiting? {
            if case .waiting(let waiting) = chatState(chat, context) { waiting } else { nil }
        }
        func row(_ chat: Chat, favorite: Bool) -> SidebarChatRow {
            Self.sidebarRowBuildCount += 1
            let project = favorite ? project(chat.projectID) : nil
            return SidebarChatRow(chat: chat, busy: isBusy(threadID: chat.id), waiting: waiting(chat),
                                  restartWaiting: restartWaiting.contains(chat.id), browserOpen: runningBrowserChats[chat.id] != nil,
                                  changing: isChangingChat(chat.id), projectName: project?.name, projectPath: project?.path)
        }
        var snapshot = SidebarSnapshot()
        let pinned = state.visiblePinnedChats
        snapshot.hasFavorites = !pinned.isEmpty
        snapshot.favorites = pinned.filter { state.sidebarShowsFavorite($0, search: listing.search) }.map { row($0, favorite: true) }
        let listed = sidebarSections(listing)
        snapshot.matching = listed.matching; snapshot.hidden = listed.hidden
        let byProject = activeChatsByProject
        // A hidden routine chat still raises its project's mark when it needs the user.
        let hiddenWaiting = Set(state.chats.lazy.filter { !$0.isArchived && self.state.sidebarHides($0) && waiting($0) != nil }.map(\.projectID))
        snapshot.projects = listed.sections.map { section in
            let chats = byProject[section.project.id] ?? []
            let busyChats = chats.filter { isBusy(threadID: $0.id) }
            return SidebarProjectRow(project: section.project, expanded: section.expanded, limit: section.limit, total: section.chats.count,
                                     rows: section.chats.prefix(section.limit).map { row($0, favorite: false) },
                                     doneTotal: section.done.count,
                                     doneRows: section.done.prefix(listing.doneCounts[section.project.id] ?? 0).map { row($0, favorite: false) },
                                     hasChats: !chats.isEmpty,
                                     runningChatTitles: busyChats.map(\.title),
                                     runningChatIDs: Set(busyChats.map(\.id)),
                                     projectChats: chats.map { SidebarProjectChat(id: $0.id, title: $0.title) },
                                     waiting: hiddenWaiting.contains(section.project.id) || chats.contains { waiting($0) != nil || restartWaiting.contains($0.id) },
                                     unread: chats.contains(where: \.hasUnreadResponse), missing: projectFolderMissing(section.project))
        }
        snapshot.hiddenProjects = state.hiddenProjects
        snapshot.chatID = chatID; snapshot.projectID = projectID
        snapshot.pageOpen = pageOpen
        // Re-read `sidebarInputsRevision` after `projectFolderMissing` may have populated `projectFolderCache`.
        let finalKey = SidebarSnapshotMemoKey(
            listing: listing,
            stateRevision: stateRevision,
            pendingRevision: pendingRevision,
            runsRevision: runsRevision,
            proposalsRevision: proposalsStore.attentionInputsRevision,
            signals: signals,
            sidebarInputsRevision: sidebarInputsRevision,
            chatID: chatID,
            projectID: projectID,
            pageOpen: pageOpen
        )
        sidebarSnapshotCache = (finalKey, snapshot)
        return snapshot
    }

    /// The idle chat's background wait line (`backgroundWaitNotice`) from a known busy flag.
    static func backgroundWaitText(_ count: Int) -> String {
        L10n.text("Агент ждёт фоновые задачи (\(count)) и продолжит сам, когда они завершатся. Писать можно как обычно.",
                  "The agent is waiting for background tasks (\(count)) and will continue on its own when they finish. You can still write as usual.")
    }
}
