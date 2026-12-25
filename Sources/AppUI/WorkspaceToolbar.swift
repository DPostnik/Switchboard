import SwiftUI
import AppCore

/// The buttons at the trailing edge of the window's toolbar: those of the open chat, or the sidebar's search and pages
/// while Overview hides it. They share one toolbar item whose content changes: AppKit lays out the whole toolbar again
/// for every item that comes or goes, which took more than half of a switch between Overview and a chat.
struct WorkspaceToolbarButtons: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(ManagedChromeInventory.self) private var managedChrome: ManagedChromeInventory?
    @State private var showingJob = false

    /// In Chats the sidebar has the buttons of the pages.
    @MainActor static func shown(_ model: WorkspaceModel) -> Bool {
        model.showingPage ? model.mode == .overview : model.selectedProject != nil
    }

    /// The browser menu of a chat, or the profile picker of a new one.
    @MainActor static func showsBrowser(_ model: WorkspaceModel) -> Bool {
        guard !model.showingPage, model.state.browserEnabled == true else { return false }
        if let chat = model.selectedChat { return chat.nativeSession.map { model.isRegistered($0.connection) } ?? false }
        return model.isRegistered(model.currentAgent) && model.selectedProject.map { model.newChatWorkspaces[$0.id] == nil } ?? false
    }

    var body: some View {
        HStack(spacing: 4) {
            if model.showingPage { pageButtons } else { chatButtons }
        }
        .labelStyle(.iconOnly)
        .onChange(of: model.chatID) { showingJob = false }
    }

    /// An open chat has its own buttons here; the Go menu and the command palette open the same pages from it.
    @ViewBuilder private var pageButtons: some View {
        Button { model.navigation.paletteShown = true } label: { Label(L10n.text("Поиск", "Search"), systemImage: "magnifyingglass") }
            .help(L10n.text("Найти чат, проект или команду (⌘K)", "Find a chat, project or command (⌘K)")).pointingHandCursor()
        Button { model.openSchedule() } label: { Label(L10n.text("По расписанию", "Scheduled jobs"), systemImage: "calendar") }
            .help(L10n.text("По расписанию", "Scheduled jobs")).pointingHandCursor()
        Button { model.openArchive() } label: { Label(L10n.text("Архив", "Archive"), systemImage: "archivebox") }
            .help(L10n.text("Архив", "Archive")).pointingHandCursor()
    }

    @ViewBuilder private var chatButtons: some View {
        if let folder = model.selectedWorkingDirectory {
            Button { model.navigation.filesToggle.send() } label: {
                Label(L10n.text("Файлы проекта", "Project files"), systemImage: "folder")
            }
            .pointingHandCursor()
            .help(L10n.text("Файлы проекта (⇧⌘E)", "Project files (⇧⌘E)"))
            .keyboardShortcut("e", modifiers: [.command, .shift])
            OpenTerminalButton(folder: folder)
        }
        if let chat = model.selectedChat {
            if let managedChrome {
                ManagedChromeTabButton(model: model, monitor: managedChrome, chatID: chat.id)
            }
            if Self.showsBrowser(model), let session = chat.nativeSession {
                ChatBrowserControls(session: session, project: model.selectedWorkingDirectory ?? "",
                                    busy: model.isBusy(threadID: chat.id) || model.isChangingChat(chat.id),
                                    ownerName: model.browserProfileOwnerName) { action in
                    try await model.changeBrowserProfile(chatID: chat.id, action: action)
                }
                .id(session.nativeID)
            }
            if !chat.isScheduledRecord { more(chat) }
        } else if Self.showsBrowser(model), let project = model.selectedProject { // A worktree chat starts with its own browser profile.
            NewChatBrowserProfilePicker(project: project.path, connection: model.currentAgent, ownerName: model.browserProfileOwnerName, selection: Binding(
                get: { model.newChatBrowserProfiles[project.id] },
                set: { model.newChatBrowserProfiles[project.id] = $0 }))
                .disabled(model.sending)
        }
    }

    private func more(_ chat: Chat) -> some View {
        let jobActive = model.chat(chat.id)?.job?.isActive == true
        return Menu {
            Button { showingJob = true } label: {
                Label(jobActive ? L10n.text("Задача чата (активна)…", "Chat job (active)…") : L10n.text("Задача чата…", "Chat job…"),
                      systemImage: jobActive ? "flag.fill" : "flag")
            }
        } label: {
            Label(L10n.text("Ещё", "More"), systemImage: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).fixedSize().pointingHandCursor()
        .help(L10n.text("Задача чата", "Chat job"))
        .popover(isPresented: $showingJob, arrowEdge: .bottom) {
            ChatJobPanel(model: model, chatID: chat.id, transcript: model.transcript)
        }
    }
}
