import SwiftUI
import ContextTranscript
import ContextCore

/// The Overview page. The common page has two tabs (`OverviewTab`): one tile per project (`OverviewTile`), and what needs
/// the user. The page of a project (`attentionState.overviewProjectID`) lists all its chats, the blocks of its
/// Overview module and its routines (`ProjectOverviewBlocks`). Important messages stay until the user marks them resolved.
/// The coordinator chat stays at the bottom of the projects and of a project's page.
struct OverviewView: View {
    @ObservedObject var model: DeskModel
    @State private var showingResolved = false
    @State private var showingAllDone = false
    @State private var archiving = false
    @State private var height: CGFloat = 0
    @State private var projectSearch = ""
    private static let doneLimit = 10
    /// Both tabs, a project's page and the coordinator share their edges.
    static var contentWidth: CGFloat { .ui(1080) }

    /// What the page scrolls: each starts at its top.
    private struct PageID: Hashable { let project: UUID?, tab: OverviewTab? }

    var body: some View {
        let project = model.overviewProject
        let everything = model.overviewWaiting
        let tab = project == nil ? model.attentionState.overviewTab : nil
        VStack(spacing: 0) {
            if let tab {
                OverviewTabBar(selected: tab, working: model.overviewChats.count { $0.state == .inProgress(.running) }, waiting: everything.count,
                              planLink: tab == .needsYou ? planLink : nil) {
                    model.attentionState.overviewTab = $0
                }
            }
            ScrollView {
                Group {
                    if let project { projectPage(project, waiting: everything.filter { $0.project == project.id }) }
                    else if tab == .needsYou { waitingSection(everything, project: nil) }
                    else { projectsTab(everything) }
                }.frame(maxWidth: Self.contentWidth, alignment: .leading).padding(.horizontal, .ui(24)).padding(.vertical, .ui(16)).frame(maxWidth: .infinity)
                .background(OverlayScrollers())
            }
            .id(PageID(project: project?.id, tab: tab))
            // Outside the scroll view, so the panel keeps its state between the projects and a project's page.
            if tab != .needsYou, model.coordinator.home != nil {
                OverviewCoordinatorView(model: model, coordinator: model.coordinator, pageHeight: height, contentWidth: Self.contentWidth)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .background(DeskPalette.canvas)
        .onChange(of: project?.id) { showingAllDone = false }
    }

    private var planLink: String? {
        let visible = Set(model.state.visibleProjects.map(\.id))
        return OverviewPlanProgress.tabLink(model.overviewPlans.filter { visible.contains($0.targetProjectID) }) { model.project($0)?.name }
    }

    private func openProject(_ id: UUID) { model.attentionState.overviewProjectID = id }

    // MARK: Projects tab

    private func projectsTab(_ waiting: [(project: UUID?, item: OverviewWaitingItem)]) -> some View {
        let tiles = model.overviewTiles(waiting).filter { !$0.isQuiet }, running = model.overviewChats.count { $0.state == .inProgress(.running) }
        return VStack(alignment: .leading, spacing: .ui(22)) {
            moduleNotices(nil)
            VStack(alignment: .leading, spacing: .ui(8)) {
                pageHeader(L10n.text("Сейчас в работе", "In progress"),
                           note: tiles.isEmpty ? nil : L10n.text("проектов: \(tiles.count) · чатов: \(running)", "projects: \(tiles.count) · chats: \(running)"))
                if tiles.isEmpty {
                    Text(L10n.text("Прямо сейчас фоновые задачи не идут.", "No background tasks are running right now."))
                        .font(.ui(.callout)).foregroundStyle(DeskPalette.muted)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: .ui(290)), spacing: .ui(10), alignment: .top)], spacing: .ui(10)) {
                        ForEach(tiles) {
                            OverviewTileView(tile: $0, isExpanded: model.attentionState.expandedOverviewTileIDs.contains($0.id),
                                             expandedPlanIDs: model.attentionState.expandedOverviewPlanIDs.intersection($0.plans.map(\.id)), model: model).equatable()
                        }
                    }
                }
            }
            projectStatus(model.overviewProjectStatuses)
        }
    }

    private func projectStatus(_ statuses: [OverviewProjectStatus]) -> some View {
        let shown = OverviewProjectStatus.filtered(statuses, by: model.attentionState.overviewProjectFilter, query: projectSearch)
        return VStack(alignment: .leading, spacing: .ui(8)) {
            WrapLayout(spacing: .ui(10)) {
                pageHeader(L10n.text("Статус по проектам", "Project status"), note: L10n.text("последняя работа", "latest work")).frame(minHeight: .ui(36))
                DeskSegmentedControl(
                    title: L10n.text("Какие проекты показать", "Projects to show"),
                    selection: Binding(get: { model.attentionState.overviewProjectFilter }, set: { model.attentionState.overviewProjectFilter = $0 }),
                    options: OverviewProjectFilter.allCases.map { filter in
                        DeskSelectOption(value: filter, title: "\(filter.title) (\(statuses.count(where: filter.includes)))")
                    }
                ).fixedSize().frame(minHeight: .ui(36))
                DeskSearchField(prompt: L10n.text("Найти проект или работу", "Find a project or work"), text: $projectSearch, clearable: true).frame(width: .ui(240))
            }
            if shown.isEmpty {
                Text(L10n.text("Проекты не найдены.", "No projects found.")).font(.ui(.callout)).foregroundStyle(DeskPalette.muted)
            }
            VStack(alignment: .leading, spacing: 0) { ForEach(shown) { statusRow($0) } }.padding(.horizontal, .ui(-8))
        }
    }

    private func statusRow(_ status: OverviewProjectStatus) -> some View {
        Button { openProject(status.id) } label: {
            HStack(spacing: .ui(12)) {
                HStack(spacing: .ui(6)) {
                    Circle().fill(status.isActive ? DeskPalette.accent : .clear).frame(width: .ui(6), height: .ui(6)).accessibilityHidden(true)
                    Text(verbatim: status.project.name).font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                    if status.isHidden {
                        Text(L10n.text("скрыт", "hidden")).font(.ui(.caption)).foregroundStyle(DeskPalette.muted).fixedSize()
                    }
                }.frame(width: .ui(220), alignment: .leading)
                Text(verbatim: status.lastWork ?? L10n.text("Нет чатов", "No chats")).font(.ui(.callout))
                    .foregroundStyle(status.lastWork == nil ? DeskPalette.muted : DeskPalette.inkSoft).lineLimit(1)
                Spacer(minLength: 0)
                if let when = status.when() {
                    Text(when).font(.ui(.caption)).monospacedDigit().foregroundStyle(DeskPalette.muted).fixedSize()
                }
            }.accessibilityElement(children: .combine)
        }
        .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).help(status.tooltip)
        .accessibilityHint(L10n.text("Открыть страницу проекта", "Open the project page"))
    }

    // MARK: Project page

    private func projectPage(_ project: Project, waiting: [(project: UUID?, item: OverviewWaitingItem)]) -> some View {
        let chats = OverviewChat.ordered(model.overviewChats(for: project))
        // The list below names the waiting chats, so the section keeps only the cards.
        let cards = waiting.filter { if case .chat = $0.item { false } else { true } }
        return VStack(alignment: .leading, spacing: .ui(24)) {
            HStack(spacing: .ui(8)) {
                Text(verbatim: project.name).font(.ui(.title2).weight(.semibold)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                    .help(project.path).accessibilityAddTraits(.isHeader)
                Spacer(minLength: .ui(8))
                archiveDoneButton(chats)
                Button { model.selectProject(project.id); model.focusComposer() } label: {
                    Label(L10n.text("Новый чат", "New chat"), systemImage: "square.and.pencil")
                }.buttonStyle(DeskButtonStyle(kind: .primary, compact: true)).fixedSize()
            }
            moduleNotices(project)
            if !cards.isEmpty || model.attention.resolved.contains(where: { model.projectID(of: $0) == project.id }) { waitingSection(cards, project: project) }
            BuildQueueStrip(model: model, observer: model.verificationObserver, project: project)
            chatsSection(chats)
            if project.hasOverviewModule {
                ProjectOverviewBlocks(model: model, project: project, overview: model.projectOverviews.snapshots[project.id]?.overview)
            }
        }
    }

    @ViewBuilder private func archiveDoneButton(_ chats: [OverviewChat]) -> some View {
        if chats.contains(where: { $0.state == .done }) {
            let archivable = model.archivableDoneChats(chats.map(\.id)), disabled = archivable.isEmpty || archiving
            Button(L10n.text("Архивировать готовое (\(archivable.count))", "Archive all done (\(archivable.count))")) {
                archiving = true
                Task { await model.archiveDoneChats(archivable); archiving = false }
            }
            .buttonStyle(DeskButtonStyle(compact: true)).disabled(disabled).foregroundStyle(disabled ? DeskPalette.muted : DeskPalette.ink).fixedSize()
            .help(L10n.text("Кроме закреплённых, защищённых от архива, чатов незаконченного плана и новых ответов, которые ещё не проверены на вопрос к тебе. Полный вывод инструментов в архиве сокращается и не возвращается.",
                            "Except pinned and protected chats, chats of an unfinished plan and new answers not yet checked for a question to you. Full tool output is reduced in the archive and is not restored."))
        }
    }

    private func chatsSection(_ chats: [OverviewChat]) -> some View {
        let active = chats.filter { $0.state != .done }, done = chats.filter { $0.state == .done }
        return VStack(alignment: .leading, spacing: .ui(6)) {
            pageHeader(L10n.text("Чаты", "Chats"), count: chats.count)
            if chats.isEmpty {
                Text(L10n.text("В этом проекте нет активных чатов.", "This project has no active chats.")).font(.ui(.callout)).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: .ui(2)) {
                ForEach(active) { chatRow($0) }
                ForEach(showingAllDone ? done[...] : done.prefix(Self.doneLimit)) { chatRow($0) }
            }.padding(.horizontal, .ui(-14)) // The rows' icons line up with the headers; only the hover fill sticks out.
            if done.count > Self.doneLimit {
                Button(showingAllDone ? L10n.text("Показать меньше", "Show less") : L10n.text("Показать все готовые (\(done.count))", "Show all done (\(done.count))")) {
                    showingAllDone.toggle()
                }.buttonStyle(DeskButtonStyle(kind: .text, compact: true))
            }
        }
    }

    private func chatRow(_ entry: OverviewChat) -> some View {
        let chat = entry.chat, done = entry.state == .done, archiveWidth: CGFloat = .ui(34)
        return chatButton(chat, wash: .clear) {
            HStack(alignment: .top, spacing: .ui(10)) {
                OverviewStateIcon(state: entry.state)
                VStack(alignment: .leading, spacing: .ui(2)) {
                    HStack(spacing: .ui(6)) {
                        Text(chat.title).font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                        if chat.hasUnreadResponse {
                            Circle().fill(DeskPalette.unread).frame(width: .ui(7), height: .ui(7))
                                .accessibilityLabel(L10n.text("Непрочитанный ответ", "Unread response"))
                        }
                    }
                    if entry.state == .inProgress(.running) {
                        OverviewChatAction(chatID: chat.id, activity: model.activity)
                    } else if let line = model.attentionDetail(chat) {
                        Text(line).font(.ui(.callout)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: .ui(8))
                OverviewChatStatus(entry: entry, activity: model.activity, short: false).padding(.top, .ui(2))
            }.padding(.trailing, done ? archiveWidth : 0)
        }
        .overlay(alignment: .trailing) {
            if done {
                Button { Task { await model.archiveChats([chat.id]) } } label: { Image(systemName: "archivebox") }
                    .buttonStyle(SidebarIconButtonStyle(width: archiveWidth))
                    .disabled(!model.canArchiveChat(chat.id))
                    .help(model.archiveBlockReason(chat.id) ?? L10n.text("Архивировать", "Archive")).accessibilityLabel(L10n.text("Архивировать: \(chat.title)", "Archive: \(chat.title)"))
                    .padding(.trailing, .ui(8))
            }
        }
    }

    // MARK: Pieces

    /// Why a project's own data is missing, old or incomplete.
    @ViewBuilder private func moduleNotices(_ project: Project?) -> some View {
        let notices = model.overviewModuleProjects.filter { project == nil || $0.id == project?.id }.flatMap { entry in
            (model.projectOverviews.snapshots[entry.id]?.notices(file: entry.overview?.resolvedDataFile ?? "") ?? [])
                .map { project == nil ? "\(entry.name): \($0)" : $0 }
        }
        if !notices.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(notices, id: \.self) { notice in
                    Label { Text(verbatim: notice).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                }
            }
            .font(.ui(.callout)).foregroundStyle(DeskPalette.attentionInk)
        }
    }

    // MARK: Needs you

    private func waitingSection(_ entries: [(project: UUID?, item: OverviewWaitingItem)], project: Project?) -> some View {
        var cards: [ProjectOverviewCardRow.Entry] = [], browser: [BrowserAssistCenter.Item] = [], pullRequests: [PullRequestAlert] = []
        var chats: [(chat: Chat, waiting: ChatState.Waiting)] = [], important: [AttentionItem] = [], notices: [DeskNotice] = []
        for entry in entries {
            switch entry.item {
            case .card(let card):
                cards.append(.init(card: card, project: entry.project, projectName: project == nil ? entry.project.flatMap(model.project)?.name : nil))
            case .browser(let item): browser.append(item)
            case .chat(let chat, let waiting): chats.append((chat, waiting))
            case .pullRequest(let alert): pullRequests.append(alert)
            case .important(let item): important.append(item)
            case .notice(let notice): notices.append(notice)
            }
        }
        let resolved = model.attention.resolved.filter { project == nil || model.projectID(of: $0) == project?.id }
        return VStack(alignment: .leading, spacing: .ui(14)) {
            // The common page's tab already has this title. A project page without entries shows only its resolved messages here.
            if project != nil, !entries.isEmpty { pageHeader(L10n.text("Нужно от тебя", "Needs you"), count: entries.count) }
            if project == nil, entries.isEmpty { calm }
            if !browser.isEmpty { BrowserAssistSection(model: model, items: browser) }
            if !cards.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    sectionHeader(L10n.text("Карточки проекта", "Project cards"), count: cards.count)
                    ForEach(cards) { ProjectOverviewCardRow(model: model, entry: $0) }
                }
            }
            if !chats.isEmpty { waitingChats(chats, titled: chats.count < entries.count) }
            if !pullRequests.isEmpty { PullRequestAlertsSection(model: model, alerts: pullRequests) }
            if !important.isEmpty || !resolved.isEmpty { importantSection(open: important, resolved: resolved) }
            if !notices.isEmpty { notificationsSection(notices) }
        }
    }

    private func chatButton(_ chat: Chat, wash: Color = DeskPalette.subtle, @ViewBuilder label: () -> some View) -> some View {
        Button { Task { await model.openChat(chat) } } label: { label().accessibilityElement(children: .combine) }
            .buttonStyle(OverviewCardStyle(wash: wash))
            .help(L10n.text("Открыть чат", "Open chat"))
    }

    private func pageHeader(_ title: String, count: Int) -> some View { pageHeader(title, note: "\(count)") }

    private func pageHeader(_ title: String, note: String?) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.ui(.title3).weight(.semibold)).foregroundStyle(DeskPalette.ink)
            if let note { Text(note).font(.ui(.callout)).foregroundStyle(.secondary).monospacedDigit() }
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }

    private var calm: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            HStack(spacing: .ui(8)) {
                Image(systemName: "checkmark.seal").accessibilityHidden(true)
                Text(L10n.text("Сейчас ничего не ждёт тебя", "Nothing needs you right now"))
            }.font(.ui(.body)).foregroundStyle(DeskPalette.muted)
            if !model.notificationsAllowed { enableNotifications }
        }
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.ui(.headline)).foregroundStyle(DeskPalette.ink)
            Text("\(count)").font(.ui(.callout)).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    /// Only the "Needs you" tab lists waiting chats, so each row names its project.
    private func waitingChats(_ waiting: [(chat: Chat, waiting: ChatState.Waiting)], titled: Bool) -> some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            if titled { sectionHeader(L10n.text("Чаты", "Chats"), count: waiting.count) }
            // Lines instead of filled cards, so the grey buttons stand out.
            VStack(alignment: .leading, spacing: 0) {
                Divider()
                ForEach(waiting, id: \.chat.id) { entry in
                    switch entry.waiting {
                    case .reply, .failed: OverviewQuestionRow(model: model, chat: entry.chat, waiting: entry.waiting)
                    default: chatButton(entry.chat, wash: .clear) { waitingRow(entry.chat, entry.waiting) }.padding(.horizontal, .ui(-14))
                    }
                    Divider()
                }
            }
        }
    }

    private func waitingRow(_ chat: Chat, _ waiting: ChatState.Waiting) -> some View {
        HStack(alignment: .top, spacing: .ui(10)) {
            OverviewStateIcon(state: .waiting(waiting))
            VStack(alignment: .leading, spacing: .ui(3)) {
                HStack(alignment: .firstTextBaseline, spacing: .ui(10)) {
                    Text(chat.title).font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                    Spacer(minLength: 0)
                    if let project = model.project(chat.projectID)?.name {
                        Text(verbatim: project).font(.ui(.caption)).foregroundStyle(DeskPalette.muted).lineLimit(1)
                    }
                    Text(waiting.title).font(.ui(.caption).weight(.semibold)).foregroundStyle(waiting.ink).fixedSize()
                }
                if let detail = model.attentionDetail(chat) {
                    Text(detail).font(.ui(.callout)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        }
    }

    private func importantSection(open: [AttentionItem], resolved: [AttentionItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !open.isEmpty {
                sectionHeader(L10n.text("Важное", "Important"), count: open.count)
                    .help(L10n.text("Блокеры из отчётов заданий по расписанию и неудачные запуски. Сообщение остаётся здесь, пока ты не отметишь его решённым. Неудачный запуск закрывается сам после следующего успешного запуска того же задания.",
                                    "Blockers from scheduled task reports and failed runs. A message stays here until you mark it resolved. A failed run clears itself after the next successful run of the same task."))
            }
            if !open.isEmpty { importantRows(open) }
            if !resolved.isEmpty {
                HStack {
                    Button { showingResolved.toggle() } label: {
                        Label(L10n.text("Решённые (\(resolved.count))", "Resolved (\(resolved.count))"),
                              systemImage: showingResolved ? "chevron.down" : "chevron.right")
                    }.buttonStyle(PointerButtonStyle(base: .plain))
                    Spacer()
                    if showingResolved {
                        Button(L10n.text("Очистить решённые", "Clear resolved")) { Task { await model.clearResolvedAttention() } }
                            .buttonStyle(PointerButtonStyle(base: .plain)).foregroundStyle(.secondary)
                    }
                }.font(.ui(.callout).weight(.medium)).padding(.top, 4)
                if showingResolved { importantRows(resolved) }
            }
        }
    }

    private func notificationsSection(_ notices: [DeskNotice]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionHeader(L10n.text("Уведомления", "Notifications"), count: notices.count)
                Spacer()
                Button(L10n.text("Очистить", "Clear")) { model.clearAttentionNotices() }.buttonStyle(DeskButtonStyle(kind: .text))
            }
            if !model.notificationsAllowed { enableNotifications }
            ForEach(notices) { notice in
                Button { Task { await model.focusAction(threadID: notice.threadID) } } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "bubble.left.fill").foregroundStyle(DeskPalette.accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(notice.title).font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink)
                            Text(notice.detail).font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(2)
                        }
                        Spacer(minLength: 0)
                    }.accessibilityElement(children: .combine)
                }.buttonStyle(OverviewCardStyle(wash: DeskPalette.accentWash))
            }
        }
    }

    private var enableNotifications: some View {
        HStack(spacing: 8) {
            Text(model.notificationStatus).font(.ui(.caption)).foregroundStyle(.secondary)
            Button(L10n.text("Включить уведомления macOS", "Enable macOS notifications")) { Task { await model.enableNotifications() } }
                .buttonStyle(DeskButtonStyle(kind: .text))
        }
    }

    private func importantRows(_ items: [AttentionItem]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            ForEach(items) { item in
                importantRow(item)
                Divider()
            }
        }
    }

    private func importantRow(_ item: AttentionItem) -> some View {
        let blocker = item.kind == .blocker, headline = item.headline, meta = meta(item)
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                HStack(spacing: .ui(6)) {
                    Image(systemName: item.kind == .quotaWait ? "hourglass" : blocker ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                        .font(.ui(size: 11, weight: .semibold)).accessibilityHidden(true)
                        .foregroundStyle(!item.isOpen ? DeskPalette.muted : blocker ? AttentionPalette.accent : AttentionPalette.problem)
                    Text(item.kind == .quotaWait ? L10n.text("Ожидание лимита", "Waiting for quota") : blocker ? L10n.text("Блокер", "Blocker") : L10n.text("Проблема запуска", "Run problem"))
                        .font(.ui(.caption).weight(.semibold)).fixedSize()
                        .foregroundStyle(!item.isOpen ? DeskPalette.muted : blocker ? DeskPalette.attentionInk : DeskPalette.problemInk)
                    Text(verbatim: meta).font(.ui(.caption)).foregroundStyle(DeskPalette.muted).lineLimit(1).help(meta)
                }
                Text(verbatim: headline.title).font(.ui(.body).weight(.semibold)).foregroundStyle(DeskPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = headline.context {
                    Text(verbatim: detail).font(.ui(.callout)).foregroundStyle(DeskPalette.inkSoft).textSelection(.enabled).lineLimit(3)
                        .frame(maxWidth: .ui(680), alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            if item.isOpen {
                Button(L10n.text("Решено", "Resolved")) { Task { await model.resolveAttention(item.id) } }
                    .buttonStyle(DeskButtonStyle(kind: .primary, compact: true)).fixedSize()
            } else {
                Button(L10n.text("Вернуть", "Reopen")) { Task { await model.reopenAttention(item.id) } }
                    .buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink).fixedSize()
            }
            if let jobID = item.jobID, model.jobLedger.jobs.contains(where: { $0.id == jobID }) {
                Button(L10n.text("Открыть задание", "Open task")) { model.openScheduledJob(jobID) }
                    .buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink).fixedSize()
            }
            if let thread = item.threadID, let chat = model.chat(thread) {
                Button(L10n.text("Открыть отчёт", "Open report")) { Task { await model.openChat(chat) } }
                    .buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink).fixedSize()
            }
        }
        .accessibilityLabel(headline.title)
    }

    private func meta(_ item: AttentionItem) -> String {
        var parts = [item.jobName, L10n.text("впервые ", "first ") + item.created.formatted(date: .abbreviated, time: .shortened)]
        if item.occurrences > 1 {
            parts.append(L10n.text("повторялось: \(item.occurrences), последний раз ", "seen \(item.occurrences) times, last ")
                         + item.lastSeen.formatted(date: .abbreviated, time: .shortened))
        }
        if let resolved = item.resolved {
            parts.append((item.resolvedAutomatically ? L10n.text("закрыто автоматически ", "cleared automatically ") : L10n.text("решено ", "resolved "))
                         + resolved.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }
}

/// The two tabs of the common page (`docs/mockups/overview-usability-2026-12-24.html`, variant D).
private struct OverviewTabBar: View {
    let selected: OverviewTab
    let working: Int
    let waiting: Int
    /// The unfinished plan, for the "Needs you" tab; opens the projects.
    let planLink: String?
    let select: (OverviewTab) -> Void

    var body: some View {
        Group {
            if let planLink {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: .ui(12)) { tabs; Spacer(minLength: 0); link(planLink) }
                    VStack(alignment: .leading, spacing: .ui(2)) { link(planLink).frame(maxWidth: .infinity, alignment: .trailing); tabs }
                }
            } else { tabs }
        }
        .frame(maxWidth: OverviewView.contentWidth, alignment: .leading)
        .padding(.horizontal, .ui(24)).padding(.top, .ui(8)).frame(maxWidth: .infinity)
        .background(alignment: .bottom) { DeskPalette.border.frame(height: 1) }
        .accessibilityElement(children: .contain).accessibilityLabel(L10n.text("Разделы Обзора", "Overview sections"))
    }

    private func link(_ text: String) -> some View {
        Button { select(.projects) } label: {
            Text(verbatim: text).font(.ui(.caption).weight(.medium)).monospacedDigit().foregroundStyle(DeskPalette.muted).lineLimit(1).contentShape(Rectangle())
        }
        .buttonStyle(PointerButtonStyle(base: .plain)).help(L10n.text("Открыть вкладку «Проекты»", "Open the Projects tab"))
    }

    private var tabs: some View {
        HStack(spacing: .ui(4)) {
            tab(.projects, L10n.text("Проекты", "Projects"),
                label: working > 0 ? L10n.text("Проекты, чатов в работе: \(working)", "Projects, chats working: \(working)") : nil) {
                if working > 0 { pill(L10n.text("\(working) в работе", "\(working) working"), ink: DeskPalette.muted, fill: DeskPalette.subtle) }
            }
            tab(.needsYou, L10n.text("Ждёт тебя", "Needs you"),
                label: waiting > 0 ? L10n.text("Ждёт тебя: \(waiting)", "Needs you: \(waiting)") : nil) {
                if waiting > 0 { pill("\(waiting)", ink: DeskPalette.attentionBadgeText, fill: DeskPalette.attention) }
            }
        }
    }

    private func tab(_ value: OverviewTab, _ title: String, label: String?, @ViewBuilder badge: () -> some View) -> some View {
        let isSelected = value == selected
        return Button { select(value) } label: {
            HStack(spacing: .ui(6)) {
                Text(title).font(.ui(.body).weight(isSelected ? .semibold : .medium)).foregroundStyle(isSelected ? DeskPalette.ink : DeskPalette.muted).lineLimit(1)
                badge()
            }
            .padding(.horizontal, .ui(12)).padding(.top, .ui(7)).padding(.bottom, .ui(9))
            .overlay(alignment: .bottom) { if isSelected { DeskPalette.ink.frame(height: 2) } }
            .contentShape(Rectangle())
        }
        .buttonStyle(PointerButtonStyle(base: .plain)).fixedSize()
        .accessibilityLabel(label ?? title).accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func pill(_ text: String, ink: Color, fill: Color) -> some View {
        Text(text).font(.ui(.caption).weight(.semibold)).monospacedDigit().foregroundStyle(ink)
            .padding(.horizontal, .ui(7)).padding(.vertical, .ui(1)).background(fill, in: Capsule())
    }
}

/// A project on the "Projects" tab. Compared by value, so publications of the model that do not change the tile skip it.
struct OverviewTileView: View, Equatable {
    let tile: OverviewTile
    let isExpanded: Bool
    /// The tile's plans that list their steps.
    var expandedPlanIDs: Set<String> = []
    let model: DeskModel
    /// The row that shows "Copied" for a moment.
    @State private var copiedChatID: String?
    @State private var copyReset: Task<Void, Never>?
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.tile == rhs.tile && lhs.isExpanded == rhs.isExpanded
        && lhs.expandedPlanIDs == rhs.expandedPlanIDs && lhs.model === rhs.model }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: .ui(8)) {
                Button(action: openProject) {
                    HStack(spacing: .ui(4)) {
                        Text(verbatim: tile.project.name).font(.ui(.body).weight(.semibold)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                        Image(systemName: "chevron.right").font(.ui(size: 10, weight: .semibold)).foregroundStyle(DeskPalette.muted).accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(PointerButtonStyle(base: .plain)).help(tile.project.path)
                .accessibilityHint(L10n.text("Открыть страницу проекта", "Open the project page"))
                Spacer(minLength: 0)
                if tile.waiting > 0 {
                    Button { model.attentionState.overviewTab = .needsYou } label: {
                        Text(L10n.text("Ждёт тебя: \(tile.waiting) →", "Needs you: \(tile.waiting) →")).font(.ui(.caption).weight(.medium)).monospacedDigit()
                            .foregroundStyle(DeskPalette.attentionInk).contentShape(Rectangle())
                    }
                    .buttonStyle(PointerButtonStyle(base: .plain)).fixedSize()
                    .help(L10n.text("Открыть вкладку «Ждёт тебя»", "Open the Needs you tab"))
                    .accessibilityLabel(L10n.text("\(tile.project.name), ждёт тебя: \(tile.waiting)", "\(tile.project.name), needs you: \(tile.waiting)"))
                }
            }.padding(.horizontal, .ui(8)).padding(.top, .ui(3)).padding(.bottom, .ui(5))
            ForEach(tile.plans) { plan in
                OverviewPlanBox(plan: plan, projectName: tile.project.name, isExpanded: expandedPlanIDs.contains(plan.id), model: model)
                    .padding(.horizontal, .ui(2)).padding(.bottom, .ui(6))
            }
            ForEach(isExpanded ? tile.allRows : tile.rows) { row($0) }
            if tile.rows.isEmpty, tile.plans.isEmpty, tile.waiting > 0 {
                Text(L10n.text("Вопросы и сообщения — на вкладке «Ждёт тебя».", "Questions and messages are on the Needs you tab."))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted).padding(.horizontal, .ui(8)).padding(.bottom, .ui(5))
            }
            if tile.more > 0 {
                Button(isExpanded ? L10n.text("Свернуть", "Show less") : L10n.text("Ещё \(tile.more)", "\(tile.more) more")) {
                    model.attentionState.expandedOverviewTileIDs.formSymmetricDifference([tile.id])
                }
                    .buttonStyle(PointerButtonStyle(base: .plain)).font(.ui(.caption)).foregroundStyle(DeskPalette.muted)
                    .padding(.leading, .ui(30)).padding(.vertical, .ui(4))
                    .accessibilityValue(isExpanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
            }
        }
        .padding(.ui(6)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    private func openProject() { model.attentionState.overviewProjectID = tile.id }

    private func row(_ entry: OverviewChat) -> some View {
        let quiet = (entry.state == .done && !entry.isUnreadDone) || entry.state == .inProgress(.queued)
        return Button { Task { await model.openChat(entry.chat) } } label: {
            HStack(spacing: .ui(8)) {
                OverviewStateIcon(state: entry.state, tile: true, unread: entry.isUnreadDone)
                Text(entry.chat.title).font(.ui(.body)).foregroundStyle(quiet ? DeskPalette.inkSoft : DeskPalette.ink).lineLimit(1)
                Spacer(minLength: 0)
                if copiedChatID == entry.id {
                    HStack(spacing: .ui(4)) {
                        Image(systemName: "checkmark").accessibilityHidden(true)
                        Text(L10n.text("Скопировано", "Copied"))
                    }.font(.ui(.caption)).foregroundStyle(DeskPalette.muted).fixedSize()
                } else {
                    OverviewChatStatus(entry: entry, activity: model.activity, short: true)
                }
            }.accessibilityElement(children: .combine)
        }
        .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).help(entry.tileTooltip())
        .contextMenu {
            Button(L10n.text("Скопировать ссылку на чат", "Copy chat reference")) { copyReference(entry.chat) }
            if entry.state == .waiting(.reply) {
                Button(L10n.text("Решено", "Resolved")) { model.resolveReply(entry) }
            }
        }
    }

    private func copyReference(_ chat: Chat) {
        guard ChatReference.copyLink(chat) else { return }
        copiedChatID = chat.id
        AccessibilityNotification.Announcement(L10n.text("Скопировано", "Copied")).post()
        copyReset?.cancel()
        copyReset = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copiedChatID = nil }
        }
    }
}

/// A handoff plan in a project's tile: where it stands, and on a click all its steps.
private struct OverviewPlanBox: View {
    let plan: OverviewPlanProgress
    let projectName: String
    let isExpanded: Bool
    let model: DeskModel

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(5)) {
            Button { model.attentionState.expandedOverviewPlanIDs.formSymmetricDifference([plan.id]) } label: {
                HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(.ui(size: 9, weight: .semibold))
                        .foregroundStyle(DeskPalette.muted).frame(width: .ui(10)).accessibilityHidden(true)
                    Text(L10n.text("План: \(plan.title)", "Plan: \(plan.title)")).font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    badge(plan.stepLabel, ink: DeskPalette.accentDeep, fill: DeskPalette.accentWash)
                }.contentShape(Rectangle()).accessibilityElement(children: .combine)
            }
            .buttonStyle(PointerButtonStyle(base: .plain)).help("\(plan.title)\n\(plan.currentStepNumber). \(plan.currentStepTitle)")
            .accessibilityValue(isExpanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
            ProgressView(value: Double(plan.completedSteps), total: Double(plan.totalSteps)).tint(DeskPalette.accent)
                .accessibilityLabel(L10n.text("Готово шагов: \(plan.completedSteps) из \(plan.totalSteps)", "Steps done: \(plan.completedSteps) of \(plan.totalSteps)"))
            WrapLayout(spacing: .ui(4)) {
                switch plan.health {
                case .running, .waiting: badge(plan.health.title, ink: DeskPalette.muted, fill: DeskPalette.subtle)
                case .stopped: badge(plan.health.title, ink: DeskPalette.attentionInk, fill: DeskPalette.attentionWash)
                case .failed: badge(plan.health.title, ink: DeskPalette.problemInk, fill: DeskPalette.subtle)
                }
                if case .paused(let reason) = plan.mode {
                    badge(plan.mode.title, ink: DeskPalette.attentionInk, fill: DeskPalette.attentionWash).help(reason)
                } else {
                    badge(plan.mode.title, ink: DeskPalette.muted, fill: DeskPalette.subtle)
                        .help(L10n.text("Как запускается следующий шаг", "How the next step starts"))
                }
            }
            if let detail = plan.detail {
                Text(verbatim: detail).font(.ui(.caption)).foregroundStyle(plan.health == .failed ? DeskPalette.problemInk : DeskPalette.inkSoft)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true).help(detail)
            }
            if let next = plan.nextStep {
                Text(L10n.text("Дальше: \(next.number). \(next.title)", "Next: \(next.number). \(next.title)"))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted).lineLimit(1).help(next.title)
            }
            if isExpanded { VStack(alignment: .leading, spacing: 0) { ForEach(plan.steps) { step($0) } } }
        }
        .padding(.ui(8)).frame(maxWidth: .infinity, alignment: .leading)
        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func step(_ step: OverviewPlanStep) -> some View {
        if let id = step.chatID {
            Button { if let chat = model.chat(id) { Task { await model.openChat(chat) } } } label: { stepLabel(step) }
                .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).help("\(step.title)\n\(L10n.text("Открыть чат шага", "Open the step's chat"))")
        } else {
            stepLabel(step).padding(.horizontal, .ui(8)).padding(.vertical, .ui(5)).help(step.title)
        }
    }

    private func stepLabel(_ step: OverviewPlanStep) -> some View {
        let isCurrent = step.number == plan.currentStepNumber
        return HStack(spacing: .ui(6)) {
            stepIcon(step.status).font(.ui(size: 11, weight: .semibold)).frame(width: .ui(14)).accessibilityHidden(true)
            Text(verbatim: "\(step.number). \(step.title)").font(.ui(.caption).weight(isCurrent ? .semibold : .regular))
                .foregroundStyle(isCurrent ? DeskPalette.ink : DeskPalette.inkSoft).lineLimit(1)
            Spacer(minLength: 0)
            if step.projectName != projectName {
                Text(verbatim: step.projectName).font(.ui(.caption)).foregroundStyle(DeskPalette.muted).lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine).accessibilityValue(step.status.title)
    }

    private func stepIcon(_ status: OverviewPlanStep.Status) -> some View {
        switch status {
        case .completed: Image(systemName: "checkmark").foregroundStyle(DeskPalette.positive)
        case .skipped: Image(systemName: "forward").foregroundStyle(DeskPalette.muted)
        case .open(.running): Image(systemName: "circle.fill").foregroundStyle(DeskPalette.accent)
        case .open(.waiting): Image(systemName: "circle").foregroundStyle(DeskPalette.muted)
        case .open(.stopped): Image(systemName: "pause.circle.fill").foregroundStyle(DeskPalette.attention)
        case .open(.failed): Image(systemName: "xmark.octagon.fill").foregroundStyle(DeskPalette.problem)
        }
    }

    private func badge(_ text: String, ink: Color, fill: Color) -> some View {
        Text(text).font(.ui(.caption).weight(.medium)).monospacedDigit().foregroundStyle(ink).lineLimit(1).fixedSize()
            .padding(.horizontal, .ui(6)).padding(.vertical, .ui(1)).background(fill, in: Capsule())
    }
}

/// The state's shape; the row's status text names the state for VoiceOver.
private struct OverviewStateIcon: View {
    let state: ChatState
    /// A tile has one shape for every action, and its own shape for an answer that only has to be read.
    var tile = false
    var unread = false
    var body: some View {
        Group {
            switch state {
            case .waiting(let waiting):
                Image(systemName: tile && waiting != .failed ? "exclamationmark.circle.fill" : waiting.symbol).foregroundStyle(waiting.tint)
            case .inProgress(.running): ProgressView().progressViewStyle(DeskSpinnerProgressViewStyle(diameter: .ui(12)))
            case .inProgress(.queued): Image(systemName: "clock").foregroundStyle(DeskPalette.muted)
            case .inProgress: Image(systemName: "hourglass").foregroundStyle(DeskPalette.muted)
            case .done: Image(systemName: tile && unread ? "bubble.left" : "checkmark").foregroundStyle(DeskPalette.muted)
            }
        }
        .font(.ui(size: 11, weight: .semibold)).frame(width: .ui(14), height: .ui(16)).accessibilityHidden(true)
    }
}

/// The right side of a chat's row. It reads the running turn's steps itself, so a step renders only this text, not the page.
private struct OverviewChatStatus: View {
    let entry: OverviewChat
    let activity: ChatActivityStore
    let short: Bool

    var body: some View {
        let progress = entry.state == .inProgress(.running) ? activity.turnProgress[entry.id] : nil
        Text(entry.status(progress, short: short)).font(.ui(.caption).weight(short && entry.isWaiting ? .semibold : .regular)).monospacedDigit()
            .foregroundStyle(ink).lineLimit(1).fixedSize()
            .accessibilityLabel(entry.statusAccessibilityLabel(progress, short: short))
    }
    private var ink: Color { if case .waiting(let waiting) = entry.state { waiting.ink } else { DeskPalette.muted } }
}

/// What a running chat does now; a leaf for the same reason.
private struct OverviewChatAction: View {
    let chatID: String
    let activity: ChatActivityStore
    var body: some View {
        if let action = activity.turnProgress[chatID]?.currentAction ?? activity.statuses[chatID] {
            Text(verbatim: action).font(.ui(.callout)).foregroundStyle(.secondary).lineLimit(2)
        }
    }
}

/// Lays its subviews out in lines, like words.
struct WrapLayout: Layout {
    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        place(subviews, width: proposal.width ?? .infinity) { _, _, _ in }
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        _ = place(subviews, width: bounds.width) { view, origin, size in
            view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: ProposedViewSize(size))
        }
    }
    private func place(_ subviews: Subviews, width: CGFloat, _ put: (LayoutSubview, CGPoint, CGSize) -> Void) -> CGSize {
        var x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let ideal = view.sizeThatFits(.unspecified)
            let fitted = ideal.width > width ? view.sizeThatFits(ProposedViewSize(width: width, height: nil)) : ideal
            let size = CGSize(width: min(fitted.width, width), height: fitted.height)
            if x > 0, x + size.width > width { x = 0; y += line + spacing; line = 0 }
            put(view, CGPoint(x: x, y: y), size)
            widest = max(widest, x + size.width); x += size.width + spacing; line = max(line, size.height)
        }
        return CGSize(width: widest, height: y + line)
    }
}

/// A clickable card on the Overview page: a tonal fill that deepens under the pointer and on press.
struct OverviewCardStyle: ButtonStyle {
    var wash = DeskPalette.subtle
    /// A one-line row inside a tile.
    var compact = false
    func makeBody(configuration: Configuration) -> some View { StyledBody(configuration: configuration, wash: wash, compact: compact) }

    private struct StyledBody: View {
        let configuration: ButtonStyleConfiguration
        let wash: Color
        let compact: Bool
        @State private var hovering = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: compact ? 8 : 12)
            configuration.label
                .padding(.horizontal, .ui(compact ? 8 : 14)).padding(.vertical, .ui(compact ? 5 : 10))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(shape.fill(wash).overlay(shape.fill(DeskPalette.accentDeep.opacity(configuration.isPressed ? 0.1 : hovering ? 0.05 : 0))))
                .contentShape(shape)
                .onHover { hovering = $0 }
                .pointingHandCursor()
        }
    }
}

@MainActor enum AttentionPalette {
    static var accent: Color { DeskPalette.attention }
    static var problem: Color { DeskPalette.problem }
}
