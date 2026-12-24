import SwiftUI
import ContextCore

/// The buttons at the trailing edge of the window's toolbar: those of the open chat, or the sidebar's search and pages
/// while Overview hides it. They share one toolbar item whose content changes: AppKit lays out the whole toolbar again
/// for every item that comes or goes, which took more than half of a switch between Overview and a chat.
struct DeskToolbarButtons: View {
    @ObservedObject var model: DeskModel
    @Environment(ManagedChromeInventory.self) private var managedChrome: ManagedChromeInventory?

    /// In Chats the sidebar has the buttons of the pages.
    @MainActor static func shown(_ model: DeskModel) -> Bool {
        model.showingPage ? model.mode == .overview : model.selectedProject != nil
    }

    var body: some View {
        HStack(spacing: 4) {
            if model.showingPage { pageButtons } else { chatButtons }
        }
        .labelStyle(.iconOnly)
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

    /// Only what this chat has; its folder, browser and settings are in the "⋯" menu.
    @ViewBuilder private var chatButtons: some View {
        if let chat = model.selectedChat {
            if let managedChrome {
                ManagedChromeTabButton(model: model, monitor: managedChrome, chatID: chat.id)
            }
            ChatPlanButton(model: model, chat: chat)
            ChatFilesButton(files: model.chatFiles, chatID: chat.id)
        }
        ChatMoreMenu(model: model, chat: model.selectedChat)
            .id(model.selectedChat.map { $0.nativeSession?.nativeID ?? $0.id })
    }
}

/// The "⋯" menu of the open or the new chat.
private struct ChatMoreMenu: View {
    @ObservedObject var model: DeskModel
    let chat: Chat?
    @State private var showingJob = false
    @State private var browser = ChatBrowserControl()
    @State private var profiles: Result<[BrowserProfile], Error> = .success([])

    private var browserSession: AgentSessionReference? {
        guard model.state.browserEnabled == true, let session = chat?.nativeSession, model.isRegistered(session.connection) else { return nil }
        return session
    }
    /// The project of a new chat that can choose its browser profile; a worktree chat starts with its own.
    private var newChatProject: Project? {
        guard chat == nil, model.state.browserEnabled == true, model.isRegistered(model.currentAgent), let project = model.selectedProject,
              model.newChatWorkspaces[project.id] == nil else { return nil }
        return project
    }
    private struct ProfileScope: Equatable { let project: String?, connection: AgentConnectionID }

    var body: some View {
        Menu {
            if let folder = model.selectedWorkingDirectory {
                Button { model.navigation.filesToggle.send() } label: { Label(L10n.text("Файлы проекта", "Project files"), systemImage: "folder") }
                OpenTerminalMenu(folder: folder)
            }
            if let session = browserSession, let chat {
                ChatBrowserMenu(control: browser, session: session, busy: model.isBusy(threadID: chat.id) || model.isChangingChat(chat.id))
            } else if let project = newChatProject {
                NewChatBrowserProfileMenu(profiles: profiles, ownerName: model.browserProfileOwnerName, reload: loadProfiles, selection: Binding(
                    get: { model.newChatBrowserProfiles[project.id] },
                    set: { model.newChatBrowserProfiles[project.id] = $0 }))
                    .disabled(model.sending)
            }
            if let git = model.gitStatus.status(for: model.selectedWorkingDirectory) {
                Label([L10n.text("Ветка: \(git.displayName)", "Branch: \(git.displayName)"), GitBranchText.aheadBehind(git)].filter { !$0.isEmpty }.joined(separator: " "),
                      systemImage: GitBranchText.symbol)
            }
            if let chat, !chat.isScheduledRecord {
                let jobActive = chat.job?.isActive == true
                Divider()
                Button { showingJob = true } label: {
                    Label(jobActive ? L10n.text("Задача чата (активна)…", "Chat job (active)…") : L10n.text("Задача чата…", "Chat job…"),
                          systemImage: jobActive ? "flag.fill" : "flag")
                }
            }
            if let notice = model.localHistoryNotice {
                Divider()
                Text(notice)
            }
        } label: {
            Image(systemName: "ellipsis").accessibilityLabel(L10n.text("Ещё", "More"))
        }
        .labelStyle(.titleAndIcon)
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().pointingHandCursor()
        .help(L10n.text("Файлы проекта, терминал, браузер и задача чата", "Project files, terminal, browser and chat job"))
        .popover(isPresented: $showingJob, arrowEdge: .bottom) {
            if let chat { ChatJobPanel(model: model, chatID: chat.id, transcript: model.transcript) }
        }
        .modifier(ChatBrowserPresentation(control: browser, session: browserSession, project: model.selectedWorkingDirectory ?? "",
                                          ownerName: model.browserProfileOwnerName) { action in
            if let chat { try await model.changeBrowserProfile(chatID: chat.id, action: action) }
        })
        .onChange(of: ProfileScope(project: newChatProject?.path, connection: model.currentAgent), initial: true) { loadProfiles() }
    }

    private func loadProfiles() {
        guard let project = newChatProject else { return }
        profiles = NewChatBrowserProfileMenu.load(project: project.path, connection: model.currentAgent)
    }
}
