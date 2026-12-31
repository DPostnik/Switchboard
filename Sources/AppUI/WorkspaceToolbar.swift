import SwiftUI
import AppCore
import AppTranscript

/// The trailing edge of the window's toolbar: the user's Chrome tabs while the open chat controls them, and one "…" menu with
/// everything else of the chat. One toolbar item whose content changes: AppKit lays out the whole toolbar again for every item that
/// comes or goes, which took more than half of a switch between Overview and a chat.
struct WorkspaceToolbarButtons: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var navigation: WorkspaceNavigation
    @Environment(ManagedChromeInventory.self) private var managedChrome: ManagedChromeInventory?
    @State private var showingJob = false
    @State private var browser: ChatBrowserState?
    @State private var newChatProfiles = NewChatBrowserProfiles()

    init(model: WorkspaceModel) { self.model = model; navigation = model.navigation }

    /// The pages have their buttons in the left column.
    @MainActor static func shown(_ model: WorkspaceModel) -> Bool { !model.showingPage && model.selectedProject != nil }

    /// The browser menu of a chat, or the profile picker of a new one.
    @MainActor static func showsBrowser(_ model: WorkspaceModel) -> Bool {
        guard !model.showingPage, model.state.browserEnabled == true else { return false }
        if let chat = model.selectedChat { return chat.nativeSession.map { model.isRegistered($0.connection) } ?? false }
        return model.isRegistered(model.currentAgent) && model.selectedProject.map { model.effectiveNewChatWorkspace(for: $0) == .projectFolder } ?? false
    }

    private struct NewChatScope: Equatable { let project: String, connection: AgentConnectionID }
    private var newChatScope: NewChatScope? {
        guard model.selectedChat == nil, Self.showsBrowser(model), let project = model.selectedProject else { return nil }
        return NewChatScope(project: project.path, connection: model.currentAgent)
    }

    var body: some View {
        HStack(spacing: 4) {
            if !model.showingPage, model.selectedProject != nil {
                if let chat = model.selectedChat, let managedChrome {
                    ManagedChromeTabButton(model: model, monitor: managedChrome, chatID: chat.id)
                }
                if let browser, let chat = model.selectedChat {
                    more.modifier(ChatBrowserSheets(state: browser, project: model.selectedWorkingDirectory ?? "", ownerName: model.browserProfileOwnerName) { action in
                        try await model.changeBrowserProfile(chatID: chat.id, action: action)
                    })
                } else { more }
            }
        }
        .padding(.trailing, 8)
        .labelStyle(.iconOnly)
        .onChange(of: model.chatID) { showingJob = false }
        .onChange(of: Self.showsBrowser(model) ? model.selectedChat?.nativeSession : nil, initial: true) { _, session in
            browser = session.map(ChatBrowserState.init)
        }
        .onChange(of: newChatScope, initial: true) { _, scope in
            if let scope { newChatProfiles.load(project: scope.project, connection: scope.connection) }
        }
    }

    private var more: some View {
        Menu {
            Group {
                if let chat = model.selectedChat, navigation.chatFilesCount > 0 {
                    Button { model.toggleChatFiles() } label: {
                        Label(L10n.text("Файлы чата · \(navigation.chatFilesCount)", "Chat files · \(navigation.chatFilesCount)"), systemImage: "doc.on.doc")
                    }.id(chat.id)
                }
                if let folder = model.selectedWorkingDirectory {
                    Button { model.toggleProjectFiles() } label: { Label(L10n.text("Файлы проекта (⇧⌘E)", "Project files (⇧⌘E)"), systemImage: "folder") }
                    OpenTerminalMenu(folder: folder)
                }
                if let chat = model.selectedChat {
                    if let browser { ChatBrowserMenu(state: browser, busy: model.isBusy(threadID: chat.id) || model.isChangingChat(chat.id)) }
                    if !chat.isScheduledRecord, !chat.isWakeupAudit { job(chat) }
                    if !chat.isCoordinator, !chat.isScheduledRecord, !chat.isWakeupAudit {
                        Button { model.toggleChatIdleTakeoverOptOut(chat.id) } label: {
                            Label(L10n.text("Не отвечать за меня", "Don't answer for me"),
                                  systemImage: chat.disableIdleTakeover ? "checkmark.circle.fill" : "hand.raised")
                        }
                    }
                    relatedChats(chat)
                } else if newChatScope != nil, let project = model.selectedProject { // A worktree chat starts with its own browser profile.
                    NewChatBrowserProfileMenu(store: newChatProfiles, ownerName: model.browserProfileOwnerName, selection: Binding(
                        get: { model.newChatBrowserProfiles[project.id] },
                        set: { model.newChatBrowserProfiles[project.id] = $0 }))
                        .disabled(model.sending)
                }
            }.labelStyle(.titleAndIcon)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(AppPalette.inkSoft)
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().pointingHandCursor()
        .help(L10n.text("Файлы, терминал, браузер агента и задача чата", "Files, terminal, agent browser and chat job"))
        .accessibilityLabel(L10n.text("Ещё", "More"))
        .popover(isPresented: $showingJob, arrowEdge: .bottom) {
            if let chat = model.selectedChat { ChatJobPanel(model: model, chatID: chat.id, transcript: model.transcript) }
        }
    }

    private func job(_ chat: Chat) -> some View {
        let active = chat.job?.isActive == true
        return Button { showingJob = true } label: {
            Label(active ? L10n.text("Задача чата (активна)…", "Chat job (active)…") : L10n.text("Задача чата…", "Chat job…"),
                  systemImage: active ? "flag.fill" : "flag")
        }
    }

    /// A chat with a plan shows them in the plan's popover instead.
    @ViewBuilder private func relatedChats(_ chat: Chat) -> some View {
        if model.handoffPlans(forChat: chat).isEmpty, case let links = HandoffNavigationBar.links(model: model, chat: chat), links.parentID != nil || !links.children.isEmpty {
            Menu {
                if let id = links.parentID {
                    if let parent = model.chat(id) { open(parent, L10n.text("Откуда: ", "From: "), "arrow.turn.up.left") }
                    else { Text(verbatim: "switchboard-chat:\(id)") }
                }
                ForEach(links.children) { open($0, L10n.text("Продолжение: ", "Continued in: "), "arrow.turn.down.right") }
            } label: {
                Label(L10n.text("Связанные чаты", "Related chats"), systemImage: "link")
            }
        }
    }
    private func open(_ chat: Chat, _ role: String, _ symbol: String) -> some View {
        Button { Task { await model.openChat(chat) } } label: { Label(role + model.handoffChatLabel(chat), systemImage: symbol) }
    }
}
