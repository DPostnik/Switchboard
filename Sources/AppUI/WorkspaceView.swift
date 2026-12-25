import SwiftUI
import AppKit
import UniformTypeIdentifiers
import AppCore
import AppTranscript

struct WorkspaceView: View {
    @ObservedObject var model: WorkspaceModel
    /// Observed only by the version line; the default is an idle controller for hosts without an app delegate.
    var restart = AppRestartController()
    @State private var search = ""
    /// The search the list applies: the field's text 100 ms after the last key, so typing a word filters once.
    @State private var appliedSearch = ""
    @State private var showsAllSearchResults = false
    /// Chat rows a search shows before "Show all (N)".
    private let searchRowLimit = 50
    @State private var renaming: Chat?
    @State private var renamingProject: Project?
    @State private var deletingProject: Project?
    @State private var newProjectName = ""
    @State private var permissionsProject: Project?
    @State private var deleting: Chat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var dropTargetProjectID: UUID?
    @State private var dropTargetChatID: String?
    /// Sidebar row whose context menu is open; it stays marked until the menu closes.
    @State private var menuRowID: String?
    /// Hover sources per sidebar row: the native row itself, and `#tools` for a project's trailing buttons.
    @State private var rowHover = SidebarHover()
    /// Sidebar row under a held mouse button; it shows the selection fill before the click completes.
    @State private var pressedRowID: String?
    @State private var expandedProjects: Set<UUID> = []
    @State private var collapsedSearchProjects: Set<UUID> = []
    @State private var visibleChatCounts: [UUID: Int] = [:]
    @State private var selection = ChatSelection()
    @State private var archivingSelection = false
    private let chatPageSize = 5
    private var sidebarAnimation: Animation? { AppMotion.standard(reduceMotion) }
    @State private var newTitle = ""
    @State private var showingLimits = false
    @State private var limitsPlacement = PopoverPlacement.fallback
    @State private var limitsAnchor = ScreenFrameProbe()
    @State private var managedChrome = ManagedChromeInventory()
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The sidebar state before a document preview was expanded, restored when it collapses.
    @State private var sidebarBeforeDocument: NavigationSplitViewVisibility?
    /// In steps, so resizing the window does not render the shell for every point.
    @State private var windowWidth: CGFloat = 1120
    /// The conversation is built when it first shows, then kept.
    @State private var chatOpened = false
    @State private var sidebarViewportHeight: CGFloat = 0
    @State private var sidebarContentHeight: CGFloat = 0

    /// Overview always hides the sidebar; `columnVisibility` keeps the user's choice for Chats meanwhile.
    private var sidebarVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(get: { model.mode == .overview ? .detailOnly : columnVisibility },
                // The split view reports its own collapse too, after the mode has changed.
                set: { if model.mode == .chats { columnVisibility = $0 } })
    }

    /// The columns with the window's toolbar; apart from `body`, which the compiler cannot type-check as one expression.
    private var window: some View {
        NavigationSplitView(columnVisibility: sidebarVisibility) {
            // The system toggle lives in the sidebar column (and moves into the detail toolbar when the
            // sidebar is hidden); removing it only on the split view left it next to our own button.
            sidebar.toolbar(removing: .sidebarToggle)
        } detail: {
            SplitColumn { detail }
                .background(AppPalette.canvas)
                .background(WorkspacePageMotion(page: page, sidebar: sidebarVisibility.wrappedValue != .detailOnly, reduceMotion: reduceMotion))
        }
        .onGeometryChange(for: CGFloat.self) { ($0.size.width / 20).rounded(.down) * 20 } action: { windowWidth = $0 }
        // Images open over the whole window, not in the side preview.
        .overlay { ImageViewerOverlay(state: .shared) }
        .toolbar(removing: .sidebarToggle)
        .modifier(GitStatusTracking(model: model))
        .modifier(PullRequestTracking(model: model))
        .environment(managedChrome)
        .task(id: managedChrome.presentedChatID) { await managedChrome.watch() }
        .toolbar {
            // The mode switch stands before the button when there is no sidebar under it, and clears it if the switch extends past a narrow sidebar.
            ToolbarItem(placement: .navigation) {
                HStack(spacing: 0) {
                    if model.mode == .chats { sidebarToggle } else if let back = model.overviewBack { backButton(back) }
                }.padding(.leading, navigationLeadingPadding)
            }.plainItem()
        }
        .tint(AppPalette.accent)
        .background(WindowReader { model.navigation.window = $0 })
        .background(TitlebarModeSwitch(model: model))
        // The hidden sidebar must not keep a selection: its Esc shortcut would still clear it.
        .onChange(of: model.mode) { selection.clear() }
    }

    var body: some View {
        window
        .onChange(of: model.projectID, initial: true) { _, projectID in
            if let projectID { expandedProjects.insert(projectID) }
        }
        .onAppear { model.installNavigationKeys() }
        .task(id: search) {
            if !search.isEmpty {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled else { return }
            }
            applySearch(search)
        }
        .onChange(of: model.chatID) { _, chatID in
            if let ownerID = managedChrome.presentedChatID, ownerID != chatID {
                managedChrome.closePanel()
            }
            revealSelectedChat()
        }
        .onChange(of: model.documentExpanded) { _, expanded in
            if expanded {
                sidebarBeforeDocument = columnVisibility
                columnVisibility = .detailOnly
            } else if let previous = sidebarBeforeDocument {
                columnVisibility = previous
                sidebarBeforeDocument = nil
            }
        }
        .onChange(of: activeChatIDs) { _, ids in
            selection.prune(keeping: ids)
        }
        // The chat shortcuts and the command palette (`ChatNavigation.swift`).
        .onChange(of: sidebarListing, initial: true) { _, listing in model.navigation.sidebar = listing }
        .onReceive(model.navigation.requests, perform: open)
        .sheet(item: $permissionsProject) { project in ProjectSettingsView(model: model, project: project) }
        // A proposal without a valid chat opens by itself, oldest first; it closes only through Apply or Reject, which remove
        // its file. A proposal that names one of this app's chats is a card in that chat instead (`SettingsProposalCard`).
        .sheet(item: Binding(get: { permissionsProject == nil ? model.globalSettingsProposals.first : nil }, set: { _ in })) { review in
            SettingsProposalView(model: model, review: review)
        }
        .alert(L10n.text("Название чата", "Chat title"), isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField(L10n.text("Название", "Title"), text: $newTitle)
            Button(L10n.text("Сохранить", "Save")) { if let chat = renaming { Task { await model.renameChat(chat.id, title: newTitle) } }; renaming = nil }
            Button(L10n.text("Отмена", "Cancel"), role: .cancel) { renaming = nil }
        }
        .alert(L10n.text("Название проекта", "Project name"), isPresented: Binding(get: { renamingProject != nil }, set: { if !$0 { renamingProject = nil } }), presenting: renamingProject) { project in
            TextField(L10n.text("Название", "Name"), text: $newProjectName)
            Button(L10n.text("Сохранить", "Save")) { model.renameProject(project.id, to: newProjectName); renamingProject = nil }
            Button(L10n.text("Отмена", "Cancel"), role: .cancel) { renamingProject = nil }
        } message: { project in
            Text(L10n.text("Меняется только название в списке, папка «\(URL(fileURLWithPath: project.path).lastPathComponent)» остаётся прежней. Пустое название вернёт имя папки.", "Only the name in the list changes; the folder “\(URL(fileURLWithPath: project.path).lastPathComponent)” stays the same. An empty name restores the folder name."))
        }
        .alert(L10n.text("Удалить проект?", "Delete project?"), isPresented: Binding(get: { deletingProject != nil }, set: { if !$0 { deletingProject = nil } }), presenting: deletingProject) { project in
            Button(L10n.text("Удалить", "Delete"), role: .destructive) { Task { await model.deleteProject(project.id) }; deletingProject = nil }
            Button(L10n.text("Отмена", "Cancel"), role: .cancel) { deletingProject = nil }
        } message: { project in
            let count = model.activeChats.filter { $0.projectID == project.id }.count
            Text(L10n.text("«\(project.name)» пропадёт из списка, его чаты (\(count)) уйдут в архив. Файлы в папке не трогаются. Проект вернётся, если восстановить его чат из архива или снова добавить папку.",
                           "\(project.name) leaves the list and its chats (\(count)) go to the archive. Files in the folder are not touched. The project comes back when you restore one of its chats from the archive or add the folder again."))
        }
        .alert(L10n.text("Удалить чат?", "Delete chat?"), isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { chat in
            Button(L10n.text("Удалить", "Delete"), role: .destructive) { Task { await model.deleteChat(chat.id) } }
            Button(L10n.text("Отмена", "Cancel"), role: .cancel) { }
        } message: { chat in
            Text(L10n.text("Чат «\(chat.title)» и его сообщения в очереди будут удалены. Отменить это действие нельзя. Файлы проекта останутся на месте.", "The chat “\(chat.title)” and its queued messages will be deleted. This cannot be undone. Project files will be kept."))
        }
        .modifier(WorktreeRemovalAlert(model: model))
    }
    private var sidebarToggle: some View {
        Button {
            columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly // `WorkspacePageMotion` moves the page.
        } label: {
            Image(systemName: "sidebar.left")
        }
        .buttonStyle(PointerButtonStyle(base: .plain))
        .help(L10n.text("Показать или скрыть боковую панель", "Show or hide sidebar"))
        .accessibilityLabel(L10n.text("Показать или скрыть боковую панель", "Show or hide sidebar"))
    }
    private func backButton(_ back: OverviewBack) -> some View {
        Button { model.goBackInOverview() } label: {
            HStack(spacing: 4) {
                Image(systemName: "chevron.left").font(.system(size: 12, weight: .semibold))
                WidthCap(width: Self.backTitleMaxWidth) { Text(verbatim: back.title).font(.system(size: 13)).lineLimit(1).truncationMode(.tail) }
            }.foregroundStyle(AppPalette.ink).padding(.horizontal, 6).contentShape(Rectangle())
        }
        .buttonStyle(PointerButtonStyle(base: .plain))
        .help(L10n.text("Назад: \(back.title) (Esc)", "Back: \(back.title) (Esc)"))
        .accessibilityLabel(L10n.text("Назад: \(back.title)", "Back: \(back.title)"))
    }
    private func open(_ request: WorkspaceViewRequest) {
        switch request {
        case .usage:
            // The usage popover hangs from the sidebar dock.
            model.showMode(.chats)
            if columnVisibility == .detailOnly { columnVisibility = .all }
            DispatchQueue.main.async { limitsPlacement = limitsAnchor.placement; showingLimits = true }
        case .projectSettings(let id):
            permissionsProject = model.state.projects.first { $0.id == id }
        }
    }
    private var sidebar: some View {
            VStack(spacing: .ui(12)) {
                HStack {
                    Text("Switchboard").font(.ui(.headline))
                    Spacer()
                }.padding(.horizontal, .ui(16)).padding(.top, .ui(16))
                AppSearchField(prompt: L10n.text("Найти проект или чат", "Find a project or chat"), text: $search, clearable: true)
                    .padding(.horizontal, .ui(12))
                ScrollView {
                    // Rendered from values only: a publication that changes neither skips every row (`SidebarSnapshot`).
                    SidebarRowsList(snapshot: model.sidebarSnapshot(sidebarListing), state: sidebarListState) { snapshot, list in
                        // Search results build only the rows on screen; the full list keeps its eager stack.
                        if list.searching {
                            LazyVStack(alignment: .leading, spacing: .ui(4)) { sidebarRows(snapshot, list) }
                        } else {
                            VStack(alignment: .leading, spacing: .ui(4)) { sidebarRows(snapshot, list) }
                        }
                    }.equatable()
                        .padding(.horizontal, .ui(12)).padding(.bottom, .ui(8))
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sidebarContentHeight = $0 }
                        // Overlay scrollers sit in the list's trailing padding and keep the rows' width.
                        .background(OverlayScrollers())
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { sidebarViewportHeight = $0 }
                // The edge line only marks where the list scrolls under the controls below it.
                AppPalette.border.frame(height: 0.5).opacity(sidebarContentHeight > sidebarViewportHeight ? 1 : 0)
                if !selection.isEmpty { selectionBar.transition(AppMotion.slide(from: .bottom, reduceMotion)) }
                sidebarDock
                SidebarVersionLine(restart: restart, monitor: model.verificationObserver.runningBuild).padding(.horizontal, .ui(16)).padding(.bottom, .ui(10))
            }.background(AppPalette.sidebar)
                .animation(sidebarAnimation, value: selection.isEmpty)
                .navigationSplitViewColumnWidth(.ui(285))
                .background(FixedSidebarWidth(width: .ui(285), shown: model.mode == .chats))
    }
    private var sidebarListState: SidebarListState {
        SidebarListState(selection: selection, menuRowID: menuRowID, dropTargetProjectID: dropTargetProjectID,
                         dropTargetChatID: dropTargetChatID, pressedRowID: pressedRowID, searching: !appliedSearch.isEmpty,
                         reduceMotion: reduceMotion, differentiateWithoutColor: differentiateWithoutColor)
    }
    /// The rows read only `snapshot` and `list` (and Observation stores); actions read the current state when they run.
    @ViewBuilder private func sidebarRows(_ snapshot: SidebarSnapshot, _ list: SidebarListState) -> some View {
        if snapshot.hasFavorites {
            Text(L10n.text("Избранное", "Favorites"))
                .sidebarSectionHeader()
            ForEach(snapshot.favorites) { row in
                chatEntry(row, favorite: true, snapshot, list)
            }
            Divider().padding(.vertical, .ui(6))
        }
        projectsHeader(hidden: snapshot.hiddenProjects)
        ForEach(snapshot.projects) { entry in
            projectEntries(entry, snapshot, list)
        }
        if snapshot.hidden > 0 {
            Button {
                showsAllSearchResults = true
            } label: {
                Label(L10n.text("Показать все (\(snapshot.matching))", "Show all (\(snapshot.matching))"), systemImage: "ellipsis")
                    .font(.ui(.callout)).foregroundStyle(.secondary)
                    .padding(.leading, .ui(8)).padding(.vertical, .ui(8))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PointerButtonStyle(base: .plain))
            .help(L10n.text("Ещё найдено чатов: \(snapshot.hidden)", "More matching chats: \(snapshot.hidden)"))
        }
    }
    /// A new search opens every matching project at once: animating hundreds of rows in cost more than the search.
    private func applySearch(_ text: String) {
        guard text != appliedSearch else { return }
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            appliedSearch = text
            showsAllSearchResults = false
            collapsedSearchProjects.removeAll()
        }
    }
    /// "Projects" with the hidden projects menu (while any are hidden) and the add button at its trailing edge.
    private func projectsHeader(hidden: [Project]) -> some View {
        HStack(spacing: 0) {
            Text(L10n.text("Проекты", "Projects")).font(.ui(.caption).weight(.semibold)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            if !hidden.isEmpty {
                SidebarMenuButton(actions: { ProjectMenu.hiddenActions(hidden) { model.showProject($0) } }) {
                    HStack(spacing: .ui(3)) {
                        Image(systemName: "eye.slash")
                        Text("\(hidden.count)").monospacedDigit()
                    }
                    .font(.ui(.caption).weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, .ui(6)).frame(height: .ui(22)).contentShape(Rectangle())
                }
                .fixedSize()
                .help(L10n.text("Скрытые проекты: \(hidden.count). Нажми, чтобы вернуть проект в список",
                                "Hidden projects: \(hidden.count). Click to show a project again"))
                .accessibilityLabel(L10n.text("Скрытые проекты: \(hidden.count)", "Hidden projects: \(hidden.count)"))
            }
            Button { model.openProject() } label: {
                Image(systemName: "plus").font(.ui(.caption).weight(.semibold))
            }
            .buttonStyle(SidebarIconButtonStyle(width: .ui(24), height: .ui(22)))
            .help(L10n.text("Добавить проект…", "Add project…"))
            .accessibilityLabel(L10n.text("Добавить проект…", "Add project…"))
        }
        .padding(.leading, .ui(8)).padding(.trailing, .ui(2)).padding(.top, .ui(4)).padding(.bottom, .ui(2))
    }
    /// Pages and status in one row: schedule, archive, usage, settings, then the account.
    private var sidebarDock: some View {
        let jobs = model.showingJobs && !model.showingArchive
        let agent = model.currentAgent, agentState = model.agentState(agent)
        let account = model.profile(agent)?.accountLine(agentState) ?? agentState.accountLabel
        let versionWarning = EngineCompatibility.warning(name: model.profile(agent)?.productName ?? model.currentAgentName, engine: agentState.descriptor?.engine)
        let status = versionWarning.map { account + "\n" + $0 } ?? account
        return HStack(spacing: .ui(2)) {
            Button { model.openSchedule() } label: {
                Image(systemName: "calendar")
            }
            .buttonStyle(SidebarIconButtonStyle(selected: jobs))
            .help(L10n.text("По расписанию", "Scheduled jobs"))
            .accessibilityLabel(L10n.text("По расписанию", "Scheduled jobs"))
            .accessibilityAddTraits(jobs ? .isSelected : [])
            Button { model.openArchive() } label: {
                Image(systemName: "archivebox")
            }
            .buttonStyle(SidebarIconButtonStyle(selected: model.showingArchive))
            .help(L10n.text("Архив", "Archive"))
            .accessibilityLabel(L10n.text("Архив", "Archive"))
            .accessibilityAddTraits(model.showingArchive ? .isSelected : [])
            Button { limitsPlacement = limitsAnchor.placement; showingLimits = true } label: {
                Image(systemName: "chart.bar")
            }
            .buttonStyle(SidebarIconButtonStyle(selected: showingLimits))
            .background(ScreenFrameReader(probe: limitsAnchor))
            .help(L10n.text("Usage и лимиты", "Usage and limits"))
            .accessibilityLabel(L10n.text("Usage и лимиты", "Usage and limits"))
            .popover(isPresented: $showingLimits, arrowEdge: limitsPlacement.edge) {
                AccountLimitsView(model: model, maxListHeight: limitsPlacement.listHeight)
            }
            SettingsLink { Image(systemName: "gearshape") }
                .buttonStyle(SidebarIconButtonStyle())
                .help(L10n.text("Настройки", "Settings"))
                .accessibilityLabel(L10n.text("Настройки", "Settings"))
            SidebarThemeButton()
            Spacer(minLength: .ui(4))
            HStack(spacing: .ui(5)) {
                agentConnectionIndicator(connected: model.currentAgentConnected, authenticated: model.currentAgentAuthenticated)
                Text(model.currentAgentName).font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(1)
                if versionWarning != nil {
                    Image(systemName: "exclamationmark.triangle.fill").font(.ui(.caption2)).foregroundStyle(AppPalette.attention)
                }
            }
            .padding(.horizontal, .ui(6))
            .help(status)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(status)
        }
        .padding(.horizontal, .ui(10)).padding(.bottom, .ui(4))
    }

    /// Distinguishes connected, sign-in required, and offline states by shape as well as colour.
    @ViewBuilder private func agentConnectionIndicator(connected: Bool, authenticated: Bool) -> some View {
        if !connected {
            if differentiateWithoutColor {
                Image(systemName: "slash.circle").font(.ui(size: 9, weight: .semibold)).foregroundStyle(AppPalette.muted)
            } else {
                Circle().strokeBorder(AppPalette.muted, lineWidth: 1.5).frame(width: .ui(7), height: .ui(7))
            }
        } else if authenticated {
            if differentiateWithoutColor {
                Image(systemName: "checkmark.circle.fill").font(.ui(size: 9)).foregroundStyle(AppPalette.positive)
            } else {
                Circle().fill(AppPalette.positive).frame(width: .ui(7), height: .ui(7))
            }
        } else {
            Image(systemName: "exclamationmark.circle.fill").font(.ui(size: 9)).foregroundStyle(AppPalette.attention)
        }
    }

    @ViewBuilder static func unreadStatusIndicator(differentiateWithoutColor: Bool) -> some View {
        if differentiateWithoutColor {
            Image(systemName: "circle.inset.filled").font(.ui(size: 9)).foregroundStyle(AppPalette.unread)
        } else {
            Circle().fill(AppPalette.unread).frame(width: .ui(7), height: .ui(7))
        }
    }
    private var sidebarListing: SidebarListing {
        SidebarListing(search: appliedSearch, expanded: expandedProjects, collapsedInSearch: collapsedSearchProjects,
                       visibleCounts: visibleChatCounts, pageSize: chatPageSize,
                       searchLimit: showsAllSearchResults ? nil : searchRowLimit)
    }
    private var detail: some View {
            VStack(spacing: 0) {
                if let error = model.error {
                    HStack(alignment: .top) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(AppPalette.problem)
                        Text(error).font(.ui(.callout)).textSelection(.enabled)
                        Spacer()
                        Button { model.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(PointerButtonStyle(base: .plain)).help(L10n.text("Закрыть", "Close"))
                    }.foregroundStyle(AppPalette.problemInk).padding(.ui(12)).background(AppPalette.problemWash, in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, .ui(12)).padding(.top, .ui(8))
                        .transition(AppMotion.slide(from: .top, reduceMotion))
                }
                if let warning = model.warning {
                    HStack(alignment: .top) {
                        Image(systemName: "info.circle.fill").foregroundStyle(AppPalette.attention)
                        Text(warning).font(.ui(.callout)).textSelection(.enabled)
                        Spacer()
                        Button { model.warning = nil } label: { Image(systemName: "xmark") }.buttonStyle(PointerButtonStyle(base: .plain)).help(L10n.text("Закрыть", "Close"))
                    }.foregroundStyle(AppPalette.attentionInk).padding(.ui(12)).background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 10))
                        .padding(.horizontal, .ui(12)).padding(.top, .ui(8))
                        .transition(AppMotion.slide(from: .top, reduceMotion))
                }
                ZStack {
                    // An opened chat stays under the pages: building it again took most of a second for a long conversation.
                    if model.selectedProject != nil, chatOpened || !model.showingPage {
                        ChatView(model: model, covered: model.showingPage)
                            .opacity(model.showingPage ? 0 : 1).disabled(model.showingPage)
                            .allowsHitTesting(!model.showingPage).accessibilityHidden(model.showingPage)
                    }
                    if model.showingArchive {
                        ArchiveView(model: model)
                    } else if model.showingAttention {
                        OverviewView(model: model)
                    } else if model.showingJobs {
                        JobsView(model: model)
                    } else if model.selectedProject == nil {
                        VStack(spacing: 0) {
                            EmptyState(icon: "folder", title: L10n.text("С каким проектом работаем?", "Which project are we working on?"), text: L10n.text("Проект — это папка на компьютере. Добавь свои проекты, и чаты появятся под каждой папкой слева.", "A project is a folder on your computer. Add your projects, and chats will appear under each folder on the left."))
                            Button(L10n.text("Добавить проект…", "Add project…")) { model.openProject() }.buttonStyle(AppButtonStyle()).padding(.bottom, .ui(60))
                        }
                    }
                }
                .onChange(of: model.selectedProject != nil && !model.showingPage, initial: true) { _, open in if open { chatOpened = true } }
                .onChange(of: model.selectedProject == nil) { _, none in if none { chatOpened = false } }
            }.animation(AppMotion.standard(reduceMotion), value: model.error)
                .animation(AppMotion.standard(reduceMotion), value: model.warning)
                .navigationTitle(detailTitle)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) { WorkspaceToolbarButtons(model: model) }.hiddenItem(!WorkspaceToolbarButtons.shown(model))
                }
                .toolbarBackground(AppPalette.canvas, for: .windowToolbar)
                .modifier(ToolbarBreadcrumbTitle(project: detailBreadcrumbProject, title: model.showingAttention ? "" : detailTitle, note: detailBreadcrumbNote,
                                                 maxWidth: titleMaxWidth))
    }
    private var page: WorkspacePage {
        if model.showingArchive { return .archive }
        if model.showingAttention { return model.overviewProject.map { .project($0.id) } ?? .overview }
        return model.showingJobs ? .schedule : .chat
    }
    private var detailTitle: String {
        model.showingArchive ? L10n.text("Архив", "Archive") : model.showingAttention ? L10n.text("Обзор", "Overview") : model.showingJobs ? L10n.text("Расписание", "Schedule") : (model.selectedChat?.title ?? L10n.text("Новый чат", "New chat"))
    }
    /// Leading room in the navigation toolbar item so the sidebar or back button never collides with the mode switch.
    private var navigationLeadingPadding: CGFloat {
        sidebarVisibility.wrappedValue == .detailOnly ? TitlebarModeSwitch.width : max(0, 74 + TitlebarModeSwitch.width - .ui(285))
    }
    /// The room between what stands before the title and the buttons at the trailing edge.
    private var titleMaxWidth: CGFloat {
        let scale = min(InterfaceZoom.shared.scale, 1.25)
        let switchEnd = 90 + TitlebarModeSwitch.width
        let leading = model.mode == .chats ? max(switchEnd, .ui(285)) + 60
            : switchEnd + (model.overviewBack.map { 60 + min(Self.backTitleMaxWidth, ($0.title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width) } ?? 0)
        let chrome = model.chatID.map { managedChrome.tabsByChat[$0]?.isEmpty == false } ?? false
        return max(0, windowWidth - leading - 130 * scale - (WorkspaceToolbarButtons.showsBrowser(model) ? 130 * scale : 0) - (chrome ? 190 * scale : 0))
    }
    private static let backTitleMaxWidth: CGFloat = 160
    private var detailBreadcrumbProject: String? {
        // The Back button already names the project it leads to.
        guard !model.showingPage, let project = model.selectedProject, model.overviewBack != .project(project) else { return nil }
        return project.name
    }
    private var detailBreadcrumbNote: String? {
        guard !model.showingPage else { return nil }
        return model.selectedChat?.startedOnWeb == true ? L10n.text("начат в веб-клиенте", "started in the web client") : nil
    }
    private func adjacentProjectMove(_ project: Project, offset: Int) -> (() -> Void)? {
        let projects = model.state.visibleProjects
        guard let index = projects.firstIndex(where: { $0.id == project.id }),
              projects.indices.contains(index + offset) else { return nil }
        let targetID = projects[index + offset].id
        return { _ = model.moveProject(project.id, to: targetID) }
    }
    /// The "…" menu and the right-click menu of a project row; one list keeps them identical.
    private func projectActions(_ project: Project) -> [SidebarMenuAction] {
        ProjectMenu.actions(path: project.path, hasChats: model.activeChats.contains { $0.projectID == project.id },
                            settings: { permissionsProject = project }, newChat: { startChat(in: project) },
                            rename: { startRenaming(project) },
                            selectAllChats: { selection.select((model.activeChatsByProject[project.id] ?? []).map(\.id)) },
                            remove: { Task { await model.hideProject(project.id) } },
                            moved: { model.chooseMovedProjectFolder(project.id) }, delete: { deletingProject = project },
                            folderMissing: model.projectFolderMissing(project)) + [
            SidebarMenuAction(title: L10n.text("Проверки проекта…", "Project verification…"), systemImage: "checkmark.shield") {
                ProjectVerificationWindow.show(path: project.path, model: model)
            }
        ]
    }
    /// Projects reorder by dragging; VoiceOver gets the same moves as custom actions.
    private func projectReorderActions(_ project: Project) -> [SidebarMenuAction] {
        [(-1, L10n.text("Переместить выше", "Move up")), (1, L10n.text("Переместить ниже", "Move down"))].compactMap { offset, title in
            adjacentProjectMove(project, offset: offset).map { SidebarMenuAction(title: title, perform: $0) }
        }
    }

    @ViewBuilder private func projectEntries(_ entry: SidebarProjectRow, _ snapshot: SidebarSnapshot, _ list: SidebarListState) -> some View {
        let project = entry.project
        let isExpanded = entry.expanded
        let sidebarAnimation = AppMotion.standard(list.reduceMotion)
        let projectRowID = "project:\(project.id)"
        let projectMenuOpen = list.menuRowID == projectRowID
        let projectBase: Color = list.pressedRowID == projectRowID || snapshot.projectID == project.id && snapshot.chatID == nil && !snapshot.pageOpen ? AppPalette.selection
            : projectMenuOpen ? AppPalette.rowHover : Color.clear
        VStack(spacing: 0) {
            SidebarProjectHeaderView(
                model: model,
                entry: entry,
                isSelectedProject: snapshot.projectID == project.id,
                isExpanded: isExpanded,
                projectRowID: projectRowID,
                projectMenuOpen: projectMenuOpen,
                differentiateWithoutColor: list.differentiateWithoutColor,
                sidebarAnimation: sidebarAnimation,
                rowHover: rowHover,
                activate: {
                    withAnimation(sidebarAnimation) {
                        if isExpanded {
                            expandedProjects.remove(project.id)
                            if !appliedSearch.isEmpty { collapsedSearchProjects.insert(project.id) }
                            model.selectProject(project.id)
                        } else {
                            // Reset on opening so collapsing keeps the full content height.
                            visibleChatCounts[project.id] = nil
                            expandedProjects.insert(project.id)
                            collapsedSearchProjects.remove(project.id)
                            model.selectProject(project.id)
                        }
                    }
                },
                move: { sourceID in model.moveProject(sourceID, to: project.id) },
                targeted: { targeted in
                    if targeted { dropTargetProjectID = project.id }
                    else if dropTargetProjectID == project.id { dropTargetProjectID = nil }
                },
                actions: { projectActions(project) },
                reorder: { projectReorderActions(project) },
                menuShown: menuShown(projectRowID),
                hovered: hover(projectRowID),
                pressed: press(projectRowID)
            )
            .frame(height: .ui(32))
            .overlay(alignment: .trailing) {
                SidebarShowOnHover(hover: rowHover, rowID: projectRowID, forceShown: projectMenuOpen,
                                   backdrop: projectBase == .clear ? AppPalette.rowHover : projectBase) {
                    HStack(spacing: .ui(2)) {
                        SidebarMenuButton(actions: { projectActions(project) }, menuShown: menuShown(projectRowID)) {
                            Image(systemName: "ellipsis").frame(width: .ui(26), height: .ui(26)).contentShape(Rectangle())
                        }
                        .fixedSize()
                        .help(L10n.text("Действия проекта", "Project actions"))
                        .accessibilityLabel(L10n.text("Действия проекта: \(project.name)", "Project actions: \(project.name)"))

                        Button { startChat(in: project) } label: {
                            Image(systemName: "square.and.pencil").frame(width: .ui(26), height: .ui(26)).contentShape(Rectangle())
                        }
                        .buttonStyle(PointerButtonStyle(base: .plain))
                        .help(L10n.text("Новый чат в проекте", "New chat in project"))
                        .accessibilityLabel(L10n.text("Новый чат в проекте \(project.name)", "New chat in \(project.name)"))
                    }
                    .padding(.trailing, .ui(4))
                    .onHover(perform: hover(projectRowID + "#tools"))
                }
            }
            .frame(height: .ui(32))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(list.dropTargetProjectID == project.id || projectMenuOpen ? AppPalette.accent : .clear, lineWidth: 2).allowsHitTesting(false))
            .background(SidebarRowBackground(hover: rowHover, rowID: projectRowID, base: projectBase))

            SidebarDisclosure(isExpanded: isExpanded, animation: sidebarAnimation) {
                VStack(alignment: .leading, spacing: .ui(4)) {
                    chatEntries(entry, snapshot, list)
                    if !entry.hasChats {
                        Text(L10n.text("Пока нет чатов", "No chats yet")).font(.ui(.caption)).foregroundStyle(.secondary).padding(.leading, .ui(24))
                    }
                }
            }
        }.animation(sidebarAnimation, value: isExpanded)
    }

    private func startRenaming(_ project: Project) {
        newProjectName = project.name
        renamingProject = project
    }

    private func startChat(in project: Project) {
        search = ""
        applySearch("")
        withAnimation(sidebarAnimation) {
            expandedProjects.insert(project.id)
            collapsedSearchProjects.remove(project.id)
            visibleChatCounts[project.id] = nil
            model.selectProject(project.id)
        }
    }

    @ViewBuilder private func chatEntries(_ entry: SidebarProjectRow, _ snapshot: SidebarSnapshot, _ list: SidebarListState) -> some View {
        let limit = entry.limit, projectID = entry.project.id
        ForEach(entry.rows) { row in
            chatEntry(row, favorite: false, snapshot, list)
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
        // A search's rows past its limit wait behind "Show all" at the end of the list.
        if !list.searching && entry.total > limit {
            Button {
                withAnimation(AppMotion.standard(list.reduceMotion)) {
                    visibleChatCounts[projectID] = limit + chatPageSize
                }
            } label: {
                Label(L10n.text("Показать ещё", "Show more"), systemImage: "ellipsis")
                    .font(.ui(.callout)).foregroundStyle(.secondary)
                    .padding(.leading, .ui(16)).padding(.vertical, .ui(8))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PointerButtonStyle(base: .plain))
            .help(L10n.text("Осталось чатов: \(entry.total - limit)", "More chats: \(entry.total - limit)"))
        }
    }

    private func revealSelectedChat() {
        guard let chat = model.selectedChat, !chat.isArchived else { return }
        expandedProjects.insert(chat.projectID)
        guard let index = model.activeChatsByProject[chat.projectID]?.firstIndex(where: { $0.id == chat.id }) else { return }
        let limit = (index / chatPageSize + 1) * chatPageSize
        visibleChatCounts[chat.projectID] = max(visibleChatCounts[chat.projectID] ?? chatPageSize, limit)
    }

    /// Chat row menu: the chat's own actions, then the agent tools in a submenu. Chats reorder by dragging.
    private func chatActions(_ chat: Chat) -> [SidebarMenuAction] {
        if selection.contains(chat.id) && selection.ids.count > 1 {
            let count = selection.ids.count
            return [
                SidebarMenuAction(title: L10n.text("Архивировать выбранные (\(count))", "Archive selected (\(count))"), enabled: canArchiveSelection) { archiveSelection() },
                SidebarMenuAction(title: L10n.text("Снять выделение", "Deselect all")) { selection.clear() }
            ]
        }
        var actions: [SidebarMenuAction] = []
        if model.runningBrowserChats[chat.id] != nil {
            actions += [SidebarMenuAction(title: L10n.text("Показать браузер этого чата", "Show this chat’s browser")) { model.showBrowser(chatID: chat.id) }, .separator]
        }
        actions += [
            SidebarMenuAction(title: chat.isPinned ? L10n.text("Открепить из избранного", "Unpin from favorites") : L10n.text("Закрепить в избранном", "Pin to favorites")) { model.toggleChatPin(chat.id) },
            SidebarMenuAction(title: L10n.text("Не архивировать автоматически", "Keep from auto-archiving"),
                              state: chat.isProtectedFromAutoArchive ? .on : .off) { model.toggleChatKeepActive(chat.id) },
        ]
        switch model.chatState(chat, model.chatStateContext()) {
        case .waiting(.failed), .waiting(.reply):
            actions += [
                SidebarMenuAction(title: L10n.text("Решено", "Resolved")) { model.clearChatWaiting(chat.id, resolved: true) },
                SidebarMenuAction(title: L10n.text("Неактуально", "Not relevant")) { model.clearChatWaiting(chat.id) }
            ]
        default: break
        }
        actions += [
            SidebarMenuAction(title: L10n.text("Переименовать…", "Rename…")) { renaming = chat; newTitle = chat.title },
            SidebarMenuAction(title: chat.isArchived ? L10n.text("Восстановить из архива", "Restore from archive") : L10n.text("Архивировать", "Archive"),
                              enabled: chat.isArchived ? model.canExplicitlyDeleteChat(chat.id) : model.canArchiveChat(chat.id),
                              help: chat.isArchived ? nil : model.archiveBlockReason(chat.id)) {
                Task {
                    await model.setChatArchived(chat.id, archived: !chat.isArchived)
                }
            },
            SidebarMenuAction(title: L10n.text("Удалить чат…", "Delete chat…"), enabled: model.canExplicitlyDeleteChat(chat.id)) { deleting = chat },
            .separator
        ]
        if let worktree = chat.worktree {
            actions += [
                SidebarMenuAction(title: L10n.text("Открыть worktree в Finder", "Show worktree in Finder"), help: worktree.path) { model.revealWorktree(worktree) },
                SidebarMenuAction(title: L10n.text("Скопировать путь", "Copy path"), help: worktree.path) { copyToPasteboard(worktree.path) },
                .separator
            ]
        }
        let agents = [
            // Typed as `switchboard-chat:<ID>`, so an agent tells a chat ID from session, turn and job IDs.
            SidebarMenuAction(title: L10n.text("Скопировать ID чата", "Copy chat ID")) { copyToPasteboard(ChatReference.link(chat)) },
            SidebarMenuAction(title: L10n.text("Скопировать ссылку на чат для агента", "Copy chat reference for an agent")) {
                copyToPasteboard(ChatReference.text(chat, projectPath: model.state.projects.first { $0.id == chat.projectID }?.path))
            },
        ]
        actions.append(.submenu(L10n.text("Для агентов", "For agents"), agents))
        return actions
    }
    /// Move up/down within the project, offered to VoiceOver as custom actions.
    private func chatReorderActions(_ chat: Chat) -> [SidebarMenuAction] {
        let siblings = model.activeChatsByProject[chat.projectID] ?? []
        guard let index = siblings.firstIndex(where: { $0.id == chat.id }) else { return [] }
        return [(-1, L10n.text("Переместить выше", "Move up")), (1, L10n.text("Переместить ниже", "Move down"))].compactMap { offset, title in
            guard siblings.indices.contains(index + offset) else { return nil }
            let target = siblings[index + offset].id
            return SidebarMenuAction(title: title) { _ = model.moveChat(chat.id, to: target) }
        }
    }
    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(text, forType: .string)
    }

    private func chatEntry(_ row: SidebarChatRow, favorite: Bool, _ snapshot: SidebarSnapshot, _ list: SidebarListState) -> some View {
        let chat = row.chat
        let rowID = (favorite ? "favorite:" : "chat:") + chat.id
        let active = chatSelected(chat, favorite: favorite, snapshot, list)
        return Group {
            if favorite {
                chatLabel(row, favorite: true, active: active, list)
                    .accessibilityHidden(true)
                    .overlay {
                        ChatRow(chat: chat, enabled: !row.changing, activate: {
                            Task { await model.openChat(chat) }
                        }, move: { _ in false }, targeted: { _ in },
                           actions: { chatActions(chat) }, favorite: true, menuShown: menuShown(rowID), hovered: hover(rowID), pressed: press(rowID))
                    }
            } else {
                // Measure and render the same label; the native overlay only handles interaction.
                chatLabel(row, favorite: false, active: active, list)
                    .accessibilityHidden(true) // The overlay exposes the row as one accessible button.
                    .overlay {
                        ChatRow(chat: chat, enabled: !row.changing, activate: {
                            selection.clear()
                            Task { await model.openChat(chat) }
                        }, select: { gesture in
                            switch gesture {
                            case .toggle: selection.toggle(chat.id, current: model.chatID, eligible: activeChatIDs)
                            case .extend: selection.extend(to: chat.id, in: (model.activeChatsByProject[chat.projectID] ?? []).map(\.id), current: model.chatID)
                            }
                        }, move: { model.moveChat($0, to: chat.id) }, targeted: { targeted in
                            if targeted { dropTargetChatID = chat.id }
                            else if dropTargetChatID == chat.id { dropTargetChatID = nil }
                        }, actions: { chatActions(chat) }, reorder: { chatReorderActions(chat) }, menuShown: menuShown(rowID), hovered: hover(rowID), pressed: press(rowID))
                    }
            }
        }
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder((!favorite && list.dropTargetChatID == chat.id) || list.menuRowID == rowID ? AppPalette.accent : .clear, lineWidth: 2).allowsHitTesting(false))
        .background(SidebarRowBackground(hover: rowHover, rowID: rowID,
                                         base: list.pressedRowID == rowID ? AppPalette.selection
                                            : chatBackground(chat, favorite: favorite, highlighted: list.menuRowID == rowID, snapshot, list),
                                         elevated: active))
        .disabled(row.changing)
    }

    private var activeChatIDs: Set<String> {
        Set(model.activeChats.map(\.id))
    }
    private var canArchiveSelection: Bool {
        !archivingSelection && selection.ids.allSatisfy { model.canArchiveChat($0) }
    }
    private func chatBackground(_ chat: Chat, favorite: Bool, highlighted: Bool, _ snapshot: SidebarSnapshot, _ list: SidebarListState) -> Color {
        if !favorite && list.selection.contains(chat.id) { return AppPalette.accentWash }
        return highlighted ? AppPalette.rowHover : .clear
    }
    /// The open chat's row renders as an elevated surface card; a multi-selected row shows its check instead.
    private func chatSelected(_ chat: Chat, favorite: Bool, _ snapshot: SidebarSnapshot, _ list: SidebarListState) -> Bool {
        snapshot.chatID == chat.id && !snapshot.pageOpen && (favorite || !list.selection.contains(chat.id))
    }
    private func menuShown(_ rowID: String) -> (Bool) -> Void {
        { shown in
            if shown { menuRowID = rowID } else if menuRowID == rowID { menuRowID = nil }
        }
    }
    private func hover(_ source: String) -> (Bool) -> Void {
        { inside in
            rowHover.set(source, inside: inside)
        }
    }
    private func press(_ rowID: String) -> (Bool) -> Void {
        { down in
            if down { pressedRowID = rowID } else if pressedRowID == rowID { pressedRowID = nil }
        }
    }
    private func archiveSelection() {
        // Archive in sidebar order so partial failures are predictable.
        let ids = model.state.projects.flatMap { model.state.orderedChats(projectID: $0.id, archived: false) }
            .map(\.id).filter(selection.contains)
        guard !ids.isEmpty, !archivingSelection else { return }
        archivingSelection = true
        Task {
            await model.archiveChats(ids)
            archivingSelection = false
        }
    }
    private var selectionBar: some View {
        let count = selection.ids.count
        return HStack(spacing: .ui(8)) {
            Text(L10n.text("Выбрано: \(count)", "Selected: \(count)")).font(.ui(.callout).weight(.medium))
            Spacer(minLength: 0)
            if archivingSelection { ProgressView().uiSmallSpinner() }
            Button { archiveSelection() } label: {
                Label(L10n.text("В архив", "Archive"), systemImage: "archivebox")
            }.buttonStyle(AppButtonStyle()).disabled(!canArchiveSelection)
                .help(canArchiveSelection ? L10n.text("Архивировать выбранные чаты. Полный вывод инструментов в архиве сокращается до кратких строк и при восстановлении чата не возвращается.", "Archive the selected chats. Full tool output is reduced to one-line summaries in the archive and is not restored when a chat is restored.") : selection.ids.lazy.compactMap { model.archiveBlockReason($0) }.first ?? L10n.text("Дождись завершения работы в выбранных чатах", "Wait until the selected chats are idle"))
            Button { selection.clear() } label: { Image(systemName: "xmark") }
                .buttonStyle(PointerButtonStyle(base: .plain)).keyboardShortcut(.cancelAction).disabled(archivingSelection)
                .help(L10n.text("Снять выделение (Esc)", "Deselect all (Esc)"))
                .accessibilityLabel(L10n.text("Снять выделение", "Deselect all"))
        }
        .padding(.ui(10)).background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, .ui(12))
    }

    private func chatLabel(_ row: SidebarChatRow, favorite: Bool, active: Bool, _ list: SidebarListState) -> some View {
            let chat = row.chat
            return HStack(spacing: .ui(8)) {
                if !favorite && list.selection.contains(chat.id) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(AppPalette.accent)
                        .frame(width: .ui(16))
                        .accessibilityLabel(L10n.text("Выбран", "Selected"))
                } else if chat.isArchived {
                    Image(systemName: "archivebox").foregroundStyle(.secondary)
                } else {
                    // The provider's mark holds the place of the selection check, so selecting a row does not shift its title.
                    let connection = chat.nativeSession?.connection
                    AgentMark(profile: model.profile(connection), size: .ui(12), tinted: active)
                        .foregroundStyle(active ? AppPalette.ink : AppPalette.muted)
                        .frame(width: .ui(16))
                }
                SidebarChatTitleView(
                    chat: chat,
                    favorite: favorite,
                    busy: row.busy,
                    workingDirectory: row.workingDirectory,
                    active: active,
                    projectName: row.projectName,
                    projectPath: row.projectPath,
                    gitStatus: model.gitStatus
                )
                if chat.startedOnWeb {
                    Image(systemName: "safari").font(.ui(.caption2)).foregroundStyle(.secondary)
                        .help(L10n.text("Чат начат в веб-клиенте", "This chat was started in the web client"))
                        .accessibilityLabel(L10n.text("Начат в веб-клиенте", "Started in the web client"))
                }
                if row.browserOpen {
                    Image(systemName: "globe").font(.ui(.caption2)).foregroundStyle(AppPalette.browser)
                        .help(L10n.text("Браузер этого чата открыт. Показать его можно из контекстного меню чата или меню «Браузеры».",
                                        "This chat’s browser is open. Show it from the chat’s context menu or the Browsers menu."))
                        .accessibilityLabel(L10n.text("Браузер открыт", "Browser is open"))
                }
                if chat.isPinned {
                    Image(systemName: "pin.fill").font(.ui(.caption2)).foregroundStyle(.secondary)
                        .accessibilityLabel(L10n.text("В избранном", "In favorites"))
                }
                if chat.isProtectedFromAutoArchive {
                    Image(systemName: "lock.fill").font(.ui(.caption2)).foregroundStyle(.secondary)
                        .help(L10n.text("Защищён от автоархивации", "Protected from auto-archiving"))
                        .accessibilityLabel(L10n.text("Не архивировать автоматически", "Keep from auto-archiving"))
                }
                Spacer(minLength: 0)
                SidebarChatCountdownBadge(store: model.handoffPlanCountdownStore, chatID: chat.id)
                // Amber exclamation: the chat waits for the user or for the app restart. Unread dot: an unread response.
                if row.restartWaiting {
                    Image(systemName: "arrow.clockwise.circle.fill").font(.ui(.caption)).foregroundStyle(AppPalette.attention)
                        .help(L10n.text("Ждёт перезапуска приложения", "Waiting for the app restart"))
                        .accessibilityLabel(L10n.text("Ждёт перезапуска приложения", "Waiting for the app restart"))
                }
                if let waiting = row.waiting {
                    let summary = waiting == .reply ? chat.currentTurnCheck?.summary : nil
                    Image(systemName: waiting.symbol).font(.ui(.caption)).foregroundStyle(waiting.tint)
                        .help([waiting.title, summary].compactMap { $0 }.joined(separator: ": "))
                        .accessibilityLabel(waiting.title)
                } else if let due = chat.limitResume?.continueAt {
                    // An armed continuation replaces the unread dot: the chat continues on its own.
                    let text = LimitResume.armedText(due, now: Date())
                    Image(systemName: "clock").font(.ui(.caption)).foregroundStyle(.secondary).help(text).accessibilityLabel(text)
                } else if chat.hasUnreadResponse {
                    WorkspaceView.unreadStatusIndicator(differentiateWithoutColor: list.differentiateWithoutColor)
                        .help(L10n.text("Непрочитанный ответ", "Unread response"))
                        .accessibilityLabel(L10n.text("Непрочитанный ответ", "Unread response"))
                }
                SidebarChatActivityBadges(chatID: chat.id, busy: row.busy, activity: model.activity)
            }.font(.ui(.callout)).padding(.horizontal, .ui(12)).padding(.vertical, .ui(6))
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
    }

}

/// Keeps content mounted while animating its allocated height, then unmounts collapsed rows
/// once the disclosure animation finishes (and never mounts rows for initially collapsed projects).
private struct SidebarDisclosure<Content: View>: View {
    let isExpanded: Bool
    let animation: Animation?
    @ViewBuilder var content: () -> Content
    @State private var keepsContentMounted: Bool
    @State private var unmountTask: Task<Void, Never>?

    init(isExpanded: Bool, animation: Animation?, @ViewBuilder content: @escaping () -> Content) {
        self.isExpanded = isExpanded
        self.animation = animation
        self.content = content
        _keepsContentMounted = State(initialValue: isExpanded)
    }

    var body: some View {
        SidebarDisclosureLayout(progress: isExpanded ? 1 : 0) {
            if isExpanded || keepsContentMounted {
                content()
            }
        }
        .clipped()
        .opacity(isExpanded ? 1 : 0)
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
        .animation(animation, value: isExpanded)
        .onChange(of: isExpanded) { _, expanded in
            unmountTask?.cancel()
            if expanded {
                keepsContentMounted = true
            } else if animation == nil {
                keepsContentMounted = false
            } else {
                unmountTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(300))
                    guard !Task.isCancelled, !isExpanded else { return }
                    keepsContentMounted = false
                }
            }
        }
        .onDisappear { unmountTask?.cancel() }
    }
}

/// Leaf view for a project header row so `@Observable` reads (`activity`, `gitStatus`, `pullRequests`)
/// are scoped to this header instead of invalidating `SidebarRowsList` and bypassing `.equatable()`.
private struct SidebarProjectHeaderView: View {
    let model: WorkspaceModel
    let entry: SidebarProjectRow
    let isSelectedProject: Bool
    let isExpanded: Bool
    let projectRowID: String
    let projectMenuOpen: Bool
    let differentiateWithoutColor: Bool
    let sidebarAnimation: Animation?
    let rowHover: SidebarHover
    let activate: () -> Void
    let move: (UUID) -> Bool
    let targeted: (Bool) -> Void
    let actions: () -> [SidebarMenuAction]
    let reorder: () -> [SidebarMenuAction]
    let menuShown: (Bool) -> Void
    let hovered: (Bool) -> Void
    let pressed: (Bool) -> Void

    var body: some View {
        let project = entry.project
        let hasRunning = entry.hasRunningAgentActivity(activity: model.activity)
        let hasBackground = entry.hasBackgroundTaskActivity(activity: model.activity)
        let activityDetails: String? = hasRunning
            ? L10n.text("Чаты в работе", "Running chats") + "\n" + entry.runningAgentChatTitles(activity: model.activity).joined(separator: "\n")
            : nil
        let backgroundDetails: String? = hasBackground
            ? L10n.text("Фоновые задачи", "Background tasks") + "\n" + entry.backgroundTaskChatTitles(activity: model.activity).joined(separator: "\n")
            : nil
        let details = [activityDetails, backgroundDetails, entry.missing ? ProjectMenu.folderMissingHelp : nil, model.projectHeaderDetails(project.path)]
            .compactMap { $0 }
        ProjectHeader(project: project, expanded: isExpanded, activate: activate, move: move, targeted: targeted,
                      actions: actions, reorder: reorder, menuShown: menuShown, hovered: hovered, pressed: pressed,
                      details: details.isEmpty ? nil : details.joined(separator: "\n")) {
            HStack(spacing: .ui(9)) {
                Image(systemName: "chevron.right")
                    .font(.ui(.caption).weight(.semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    // This label lives in its own hosting view, so the outer withAnimation does not reach it.
                    .animation(sidebarAnimation, value: isExpanded)
                    .frame(width: .ui(10), height: .ui(16))
                    .foregroundStyle(.secondary)
                Image(systemName: isSelectedProject ? "folder.fill" : "folder")
                ProjectTitleLayout {
                    Text(project.name).fontWeight(.semibold).lineLimit(1)
                    if let git = model.gitStatus.status(for: project.path) {
                        SidebarHideOnHover(hover: rowHover, rowID: projectRowID, forceHidden: projectMenuOpen) {
                            HStack(spacing: .ui(5)) {
                                GitBranchBadge(status: git)
                                if let pr = model.pullRequestStatus(folder: project.path) { PullRequestBadge(status: pr) }
                            }.font(.ui(.caption))
                        }
                    }
                }
                if entry.missing {
                    // The header view owns the tooltip (`details`); the label only draws.
                    Image(systemName: "exclamationmark.triangle.fill").font(.ui(.caption)).foregroundStyle(AppPalette.attention)
                }
                if entry.waiting {
                    Image(systemName: "exclamationmark.circle.fill").font(.ui(.caption)).foregroundStyle(AppPalette.attention)
                        .help(L10n.text("Есть чаты, которые ждут действия или перезапуска", "Chats are waiting for action or a restart"))
                        .accessibilityLabel(L10n.text("Есть чаты, которые ждут действия или перезапуска", "Chats are waiting for action or a restart"))
                } else if entry.unread {
                    WorkspaceView.unreadStatusIndicator(differentiateWithoutColor: differentiateWithoutColor)
                        .help(L10n.text("Есть непрочитанные ответы", "Unread responses"))
                        .accessibilityLabel(L10n.text("Есть непрочитанные ответы", "Unread responses"))
                }
                if hasBackground {
                    Image(systemName: "terminal.fill").font(.ui(.caption)).foregroundStyle(AppPalette.browser)
                        .accessibilityHidden(true)
                }
                if hasRunning {
                    ProgressView().uiSmallSpinner().accessibilityHidden(true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
            .contentShape(Rectangle())
        }
    }
}

/// Leaf view for a chat row's title and git branch chip so `gitStatus` updates only re-render this leaf.
private struct SidebarChatTitleView: View {
    let chat: Chat
    let favorite: Bool
    let busy: Bool
    let workingDirectory: String?
    let active: Bool
    let projectName: String?
    let projectPath: String?
    let gitStatus: GitStatusStore

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(3)) {
            ChatRowTitle(title: chat.title, branch: favorite || busy ? nil
                         : gitStatus.branchChange(for: chat, projectPath: workingDirectory)?.from,
                         worktreeBranch: chat.worktree.map { gitStatus.status(for: $0.workingDirectory)?.displayName ?? WorktreeText.name($0) })
                // Keep font weight constant across active/inactive states so selecting a chat never reflows title wrapping.
                .foregroundStyle(active ? AppPalette.ink : AppPalette.inkSoft)
            if favorite, let name = projectName {
                Text(name).font(.ui(.caption2)).foregroundStyle(.secondary).lineLimit(1)
                    .help(projectPath ?? "")
            }
        }
    }
}

/// Leaf view for a chat row's handoff auto-advance countdown badge; 1 s ticks re-render only affected rows.
private struct SidebarChatCountdownBadge: View {
    let store: HandoffPlanCountdownStore
    let chatID: String

    var body: some View {
        let secs: Int? = store.countdowns.values.reduce(nil) { best, countdown in
            guard countdown.sourceChatID == chatID || countdown.creatorChatID == chatID else { return best }
            return best.map { min($0, countdown.remainingSeconds) } ?? countdown.remainingSeconds
        }
        if let secs {
            HStack(spacing: .ui(3)) {
                Image(systemName: "timer")
                    .font(.ui(.caption2).weight(.semibold))
                Text(L10n.text("\(secs)с", "\(secs)s"))
                    .font(.ui(.caption2).weight(.semibold).monospacedDigit())
            }
            .foregroundStyle(AppPalette.accentDeep)
            .padding(.horizontal, .ui(5))
            .padding(.vertical, .ui(1))
            .background(AppPalette.accentWash, in: Capsule())
            .help(L10n.text("Автозапуск следующего шага плана через \(secs) с",
                            "Auto-launching next plan step in \(secs)s"))
            .accessibilityLabel(L10n.text("Автозапуск шага через \(secs) с",
                                          "Auto-launching step in \(secs)s"))
        }
    }
}

/// Leaf view for a chat row's live activity badges (background tasks, spinner, wait hourglass)
/// so `ChatActivityStore` updates never invalidate `SidebarRowsList`.
private struct SidebarChatActivityBadges: View {
    let chatID: String
    let busy: Bool
    let activity: ChatActivityStore

    var body: some View {
        let backgroundTaskSummary = activity.runningBackgroundTasksSummary(for: chatID)
        let subagentSummary = busy ? nil : activity.runningSubagentsSummary(for: chatID)
        let agentActive = busy || subagentSummary != nil
        if let backgroundTaskSummary {
            let tooltip = agentActive ? backgroundTaskSummary
                : backgroundTaskSummary + " · " + L10n.text("Чат готов к новым сообщениям", "Chat is ready for new messages")
            Image(systemName: "terminal.fill").font(.ui(.caption)).foregroundStyle(AppPalette.browser)
                .help(tooltip).accessibilityLabel(tooltip)
        }
        if busy { ProgressView().uiSmallSpinner() }
        else if let subagentSummary {
            ProgressView().uiSmallSpinner()
                .help(subagentSummary).accessibilityLabel(subagentSummary)
        } else if backgroundTaskSummary == nil, let notice = activity.backgroundWaits[chatID].map(WorkspaceModel.backgroundWaitText) {
            Image(systemName: "hourglass").font(.ui(.caption)).foregroundStyle(.secondary)
                .help(notice).accessibilityLabel(notice)
        }
    }
}

private struct SidebarDisclosureLayout: Layout {
    var progress: CGFloat
    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let size = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: size.width, height: size.height * min(1, max(0, progress)))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        // Always lay out at natural height; only the enclosing viewport shrinks.
        subviews.first?.place(at: bounds.origin, anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}

/// Keeps a column's content from setting the window's height. The split view also measures a column at zero width, where any wrapped
/// text is thousands of points tall; taking that height moved the sidebar, the message field and the scroll edges out of the window.
struct SplitColumn: Layout {
    /// The lowest window.
    private static let minimumHeight: CGFloat = 320
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        CGSize(width: subviews[0].sizeThatFits(proposal).width, height: max(proposal.height ?? 0, Self.minimumHeight))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}
