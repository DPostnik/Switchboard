import SwiftUI
import AppTranscript
import AppCore

/// The Overview page. The common page has two tabs (`OverviewTab`): one tile per project (`OverviewTile`), and one queue of
/// what needs the user with the unread answers below it. The page of a project (`attentionState.overviewProjectID`) lists all its chats, the blocks of its
/// Overview module and its routines (`ProjectOverviewBlocks`). Important messages stay until the user marks them resolved.
/// The coordinator chat stays at the bottom of the projects and of a project's page.
struct OverviewView: View {
    @ObservedObject var model: WorkspaceModel
    @State private var showingResolved = false
    @State private var height: CGFloat = 0
    @State private var projectSearch = ""
    /// The plans the closing sheet lists, as they were when it opened.
    @State private var closingPlans: OverviewPlanClosing?
    /// Both tabs, a project's page and the coordinator share their edges.
    static var contentWidth: CGFloat { .ui(1080) }

    /// What the page scrolls: each starts at its top.
    private struct PageID: Hashable { let project: UUID?, planArchive: Bool, tab: OverviewTab? }

    var body: some View {
        let project = model.overviewProject
        let showsPlanArchive = project != nil && model.attentionState.overviewShowingPlanArchive
        let tab = project == nil ? model.attentionState.overviewTab : nil
        let everything = project == nil ? model.overviewWaiting : []
        VStack(spacing: 0) {
            if let tab {
                OverviewTabBar(selected: tab, working: model.overviewChats.count { $0.state == .inProgress(.running) }, waiting: everything.count, unread: model.overviewUnreadDone.count,
                              planLink: tab == .needsYou ? planLink : nil) {
                    model.attentionState.overviewTab = $0
                }
            }
            ScrollView {
                Group {
                    if let project, showsPlanArchive { planArchivePage(project) }
                    else if let project { projectPage(project) }
                    else if tab == .needsYou { needsYouTab(everything) }
                    else { projectsTab(everything) }
                }.frame(maxWidth: Self.contentWidth, alignment: .leading).padding(.horizontal, .ui(24)).padding(.vertical, .ui(16)).frame(maxWidth: .infinity, alignment: .leading)
                .background(OverlayScrollers())
            }
            .id(PageID(project: project?.id, planArchive: showsPlanArchive, tab: tab))
            // Outside the scroll view, so the panel keeps its state between the projects and a project's page.
            if tab != .needsYou, model.coordinator.home != nil {
                OverviewCoordinatorView(model: model, coordinator: model.coordinator, pageHeight: height, contentWidth: Self.contentWidth)
            }
        }
        // The room the window gives, not the content's own height: the panel is a share of it and would grow with itself.
        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .background(AppPalette.canvas)
        .sheet(item: $closingPlans) { OverviewClosePlansSheet(model: model, plans: $0.plans) }
    }

    private var planLink: String? {
        let visible = Set(model.state.visibleProjects.map(\.id))
        return OverviewPlanProgress.tabLink(model.overviewPlans.filter { visible.contains($0.targetProjectID) }) { model.project($0)?.name }
    }

    private func openProject(_ id: UUID) { model.openOverviewProject(id) }

    // MARK: Projects tab

    private func projectsTab(_ waiting: [(project: UUID?, item: OverviewWaitingItem)]) -> some View {
        let tiles = model.overviewTiles(waiting).filter { !$0.isQuiet }, running = model.overviewChats.count { $0.state == .inProgress(.running) }
        return VStack(alignment: .leading, spacing: .ui(22)) {
            OverviewModuleNotices(notices: model.overviewModuleNotices(nil))
            VStack(alignment: .leading, spacing: .ui(8)) {
                pageHeader(L10n.text("Сейчас в работе", "In progress"),
                           note: tiles.isEmpty ? nil : L10n.text("проектов: \(tiles.count) · чатов: \(running)", "projects: \(tiles.count) · chats: \(running)"))
                if tiles.isEmpty {
                    Text(L10n.text("Прямо сейчас фоновые задачи не идут.", "No background tasks are running right now."))
                        .font(.ui(.callout)).foregroundStyle(AppPalette.muted)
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
            oldPlans
        }
    }

    /// Stale and closed plans of all projects, folded, and the button that closes several plans.
    @ViewBuilder private var oldPlans: some View {
        let plans = model.overviewUnfinishedPlans(), old = plans.filter(\.isOld), closable = plans.filter(\.canClose)
        let isShown = model.attentionState.showingOldOverviewPlans
        if !old.isEmpty || closable.count > 1 {
            VStack(alignment: .leading, spacing: .ui(8)) {
                WrapLayout(spacing: .ui(10)) {
                    if !old.isEmpty {
                        Button { model.attentionState.showingOldOverviewPlans.toggle() } label: {
                            Label(L10n.text("Старые планы (\(old.count))", "Old plans (\(old.count))"), systemImage: isShown ? "chevron.down" : "chevron.right")
                        }
                        .buttonStyle(PointerButtonStyle(base: .plain)).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
                        .accessibilityValue(isShown ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
                    }
                    if closable.count > 1 {
                        Button(L10n.text("Закрыть планы…", "Close plans…")) { closingPlans = OverviewPlanClosing(plans: closable) }
                            .buttonStyle(AppButtonStyle(kind: .text, compact: true))
                    }
                }
                if isShown {
                    ForEach(old) { plan in
                        let name = model.project(plan.targetProjectID)?.name
                        OverviewPlanLine(old: plan, summaryProject: name ?? plan.steps.first?.projectName, projectName: name,
                                         isExpanded: model.attentionState.expandedOverviewPlanIDs.contains(plan.id), model: model).equatable()
                    }
                }
            }
        }
    }

    private func projectStatus(_ statuses: [OverviewProjectStatus]) -> some View {
        let shown = OverviewProjectStatus.filtered(statuses, by: model.attentionState.overviewProjectFilter, query: projectSearch)
        return VStack(alignment: .leading, spacing: .ui(8)) {
            WrapLayout(spacing: .ui(10)) {
                pageHeader(L10n.text("Статус по проектам", "Project status"), note: L10n.text("последняя работа", "latest work")).frame(minHeight: .ui(36))
                AppSegmentedControl(
                    title: L10n.text("Какие проекты показать", "Projects to show"),
                    selection: Binding(get: { model.attentionState.overviewProjectFilter }, set: { model.attentionState.overviewProjectFilter = $0 }),
                    options: OverviewProjectFilter.allCases.map { filter in
                        AppSelectOption(value: filter, title: "\(filter.title) (\(statuses.count(where: filter.includes)))")
                    }
                ).fixedSize().frame(minHeight: .ui(36))
                AppSearchField(prompt: L10n.text("Найти проект или работу", "Find a project or work"), text: $projectSearch, clearable: true).frame(width: .ui(240))
            }
            if shown.isEmpty {
                Text(L10n.text("Проекты не найдены.", "No projects found.")).font(.ui(.callout)).foregroundStyle(AppPalette.muted)
            }
            VStack(alignment: .leading, spacing: 0) { ForEach(shown) { statusRow($0) } }.padding(.horizontal, .ui(-8))
        }
    }

    private func statusRow(_ status: OverviewProjectStatus) -> some View {
        Button { openProject(status.id) } label: {
            HStack(spacing: .ui(12)) {
                HStack(spacing: .ui(6)) {
                    Circle().fill(status.isActive ? AppPalette.accent : .clear).frame(width: .ui(6), height: .ui(6)).accessibilityHidden(true)
                    Text(verbatim: status.project.name).font(.ui(.body).weight(.medium)).foregroundStyle(AppPalette.ink).lineLimit(1)
                    if status.isHidden {
                        Text(L10n.text("скрыт", "hidden")).font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize()
                    }
                }.frame(width: .ui(220), alignment: .leading)
                Text(verbatim: status.lastWork ?? L10n.text("Нет чатов", "No chats")).font(.ui(.callout))
                    .foregroundStyle(status.lastWork == nil ? AppPalette.muted : AppPalette.inkSoft).lineLimit(1)
                Spacer(minLength: 0)
                if let when = status.when() {
                    Text(when).font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.muted).fixedSize()
                }
            }.accessibilityElement(children: .combine)
        }
        .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).help(status.tooltip)
        .accessibilityHint(L10n.text("Открыть страницу проекта", "Open the project page"))
    }

    // MARK: Project page

    private func projectPage(_ project: Project) -> some View {
        // Read here, so that opening the resolved messages renders the page again.
        let showingResolved = showingResolved
        return OverviewProjectPageContent(snapshot: model.projectPageSnapshot(project), showingResolved: showingResolved, model: model) {
            waitingSection(model.overviewWaiting.filter { $0.project == project.id && !$0.item.isChat }, project: project)
        }.equatable()
    }

    private func planArchivePage(_ project: Project) -> some View {
        OverviewPlanArchivePage(project: project, plans: model.overviewArchivedPlans(for: project.id), day: Calendar.current.startOfDay(for: Date()), model: model) {
            closingPlans = OverviewPlanClosing(plans: $0)
        }.equatable()
    }

    // MARK: Pieces

    // MARK: Needs you

    private func needsYouTab(_ entries: [(project: UUID?, item: OverviewWaitingItem)]) -> some View {
        let unread = model.overviewUnreadDone
        return VStack(alignment: .leading, spacing: .ui(28)) {
            if entries.isEmpty, unread.isEmpty { calm } else {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    pageHeader(L10n.text("Требуют действия", "Action required"), note: entries.isEmpty ? nil : "\(entries.count)")
                    if entries.isEmpty {
                        Text(L10n.text("Сейчас действий от тебя не требуется.", "No actions needed right now.")).font(.ui(.callout)).foregroundStyle(AppPalette.muted)
                    } else { queue(entries, project: nil) }
                }
            }
            if !unread.isEmpty {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    pageHeader(OverviewChat.readLabel(), count: unread.count)
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Divider()
                        ForEach(unread) { readRow($0); Divider() }
                    }
                }
            }
            resolvedSection(model.attention.resolved)
        }
    }

    /// What a project's page asks for. The list below it names the waiting chats.
    private func waitingSection(_ entries: [(project: UUID?, item: OverviewWaitingItem)], project: Project) -> some View {
        VStack(alignment: .leading, spacing: .ui(14)) {
            if !entries.isEmpty {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    pageHeader(L10n.text("Нужно от тебя", "Needs you"), count: entries.count)
                    queue(entries, project: project)
                }
            }
            resolvedSection(model.attention.resolved.filter { model.projectID(of: $0) == project.id })
        }
    }

    /// One row per entry between hairlines, so the count above is the number of rows.
    private func queue(_ entries: [(project: UUID?, item: OverviewWaitingItem)], project: Project?) -> some View {
        let rows = entries.map { (id: $0.item.id(in: $0.project), entry: $0) }
        return VStack(alignment: .leading, spacing: 0) {
            Divider()
            ForEach(rows, id: \.id) { row in
                let entry = row.entry
                switch entry.item {
                case .card(let card):
                    ProjectOverviewCardRow(model: model, card: card, project: entry.project, projectName: project == nil ? entry.project.flatMap(model.project)?.name : nil)
                case .browser(let item): BrowserAssistRow(model: model, item: item)
                case .chat(let chat, let waiting): OverviewQuestionRow(model: model, chat: chat, waiting: waiting)
                case .pullRequest(let alert): PullRequestAlertRow(model: model, alert: alert)
                case .important(let item): importantRow(item)
                case .notice(let notice): noticeRow(notice)
                }
                Divider()
            }
            if entries.contains(where: { if case .notice = $0.item { true } else { false } }) {
                WrapLayout(spacing: .ui(8)) {
                    Button(L10n.text("Очистить уведомления", "Clear notifications")) { model.clearAttentionNotices() }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
                    if !model.notificationsAllowed { enableNotifications }
                }.padding(.top, .ui(6)).padding(.leading, .ui(-6))
            }
        }
    }

    private func pageHeader(_ title: String, count: Int) -> some View { pageHeader(title, note: "\(count)") }

    private func pageHeader(_ title: String, note: String?) -> some View { OverviewPageHeader(title: title, note: note) }

    private var calm: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            HStack(spacing: .ui(8)) {
                Image(systemName: "checkmark.seal").accessibilityHidden(true)
                Text(L10n.text("Сейчас ничего не ждёт тебя", "Nothing needs you right now"))
            }.font(.ui(.body)).foregroundStyle(AppPalette.muted)
            if !model.notificationsAllowed { enableNotifications }
        }
    }

    private func readRow(_ entry: OverviewChat) -> some View {
        let chat = entry.chat
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: OverviewTag(title: OverviewChat.readLabel(), tone: .neutral),
                                  caption: [model.project(chat.projectID)?.name, L10n.shortDate(chat.updated)].compactMap { $0 }.joined(separator: " · "), chat: chat)
                HStack(spacing: .ui(6)) {
                    Text(verbatim: chat.title).font(.ui(.body).weight(.medium)).foregroundStyle(AppPalette.ink).lineLimit(2)
                    if chat.isLaunchedByCoordinator { CoordinatorOriginBadge() }
                }
                if let summary = chat.currentTurnCheck?.summary ?? chat.recap, !summary.isEmpty {
                    Text(verbatim: summary).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            Button(L10n.text("Открыть", "Open")) { Task { await model.openChat(chat) } }
                .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            Button(L10n.text("Прочитано", "Mark read")) { model.markOverviewChatRead(chat.id) }
                .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
        }
        .accessibilityLabel(chat.title)
        .overviewChatMenu(chat) { Button(L10n.text("Прочитано", "Mark read")) { model.markOverviewChatRead(chat.id) } }
    }

    private func noticeRow(_ notice: AppNotice) -> some View {
        let chat = model.chat(notice.threadID)
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                // With a chat the detail names it; without one it is the message itself.
                OverviewRowHeader(tag: OverviewTag(title: L10n.text("Уведомление", "Notification"), tone: .neutral), caption: chat == nil ? "" : notice.detail, chat: chat)
                Text(verbatim: notice.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).fixedSize(horizontal: false, vertical: true)
                if chat == nil, !notice.detail.isEmpty {
                    Text(verbatim: notice.detail).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            if let chat {
                Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            }
        }
        .accessibilityLabel(notice.title)
        .overviewChatMenu(chat)
    }

    @ViewBuilder private func resolvedSection(_ resolved: [AttentionItem]) -> some View {
        if !resolved.isEmpty {
            VStack(alignment: .leading, spacing: .ui(12)) {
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
                }.font(.ui(.callout).weight(.medium))
                if showingResolved {
                    VStack(alignment: .leading, spacing: 0) {
                        Divider()
                        ForEach(resolved) { importantRow($0); Divider() }
                    }
                }
            }
        }
    }

    private var enableNotifications: some View {
        HStack(spacing: 8) {
            Text(model.notificationStatus).font(.ui(.caption)).foregroundStyle(.secondary)
            Button(L10n.text("Включить уведомления macOS", "Enable macOS notifications")) { Task { await model.enableNotifications() } }
                .buttonStyle(AppButtonStyle(kind: .text, compact: true))
        }
    }

    /// A blocker from a scheduled task's report, or a run that failed or waits.
    private func importantRow(_ item: AttentionItem) -> some View {
        let headline = item.headline, chat = item.threadID.flatMap(model.chat)
        let (title, tone): (String, OverviewTag.Tone) = switch item.kind {
        case .blocker: (L10n.text("Блокер", "Blocker"), .attention)
        case .runProblem: (L10n.text("Проблема запуска", "Run problem"), .problem)
        case .quotaWait: (L10n.text("Ожидание лимита", "Waiting for quota"), .neutral)
        }
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: OverviewTag(title: title, tone: item.isOpen ? tone : .neutral), caption: meta(item), chat: chat)
                    .help(L10n.text("Блокеры из отчётов заданий по расписанию и неудачные запуски. Сообщение остаётся здесь, пока ты не отметишь его решённым. Неудачный запуск закрывается сам после следующего успешного запуска того же задания.",
                                    "Blockers from scheduled task reports and failed runs. A message stays here until you mark it resolved. A failed run clears itself after the next successful run of the same task."))
                Text(verbatim: headline.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = headline.context {
                    Text(verbatim: detail).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled).lineLimit(3)
                        .frame(maxWidth: .ui(680), alignment: .leading).fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            if item.isOpen {
                Button(L10n.text("Решено", "Resolved")) { Task { await model.resolveAttention(item.id) } }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
            } else {
                Button(L10n.text("Вернуть", "Reopen")) { Task { await model.reopenAttention(item.id) } }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            }
            if let jobID = item.jobID, model.jobLedger.jobs.contains(where: { $0.id == jobID }) {
                Button(L10n.text("Открыть задание", "Open task")) { model.openScheduledJob(jobID) }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            }
            if let chat {
                Button(L10n.text("Открыть отчёт", "Open report")) { Task { await model.openChat(chat) } }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            }
        }
        .accessibilityLabel(headline.title)
        .overviewChatMenu(chat)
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

private struct OverviewPageHeader: View {
    let title: String
    let note: String?

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.ui(.title3).weight(.semibold)).foregroundStyle(AppPalette.ink)
            if let note { Text(note).font(.ui(.callout)).foregroundStyle(.secondary).monospacedDigit() }
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }
}

/// Why a project's own data is missing, old or incomplete.
private struct OverviewModuleNotices: View {
    let notices: [String]

    var body: some View {
        if !notices.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(notices, id: \.self) { notice in
                    Label { Text(verbatim: notice).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.triangle") }
                }
            }
            .font(.ui(.callout)).foregroundStyle(AppPalette.attentionInk)
        }
    }
}

/// Follows the model by itself inside a page that is compared by value.
private struct OverviewLiveSection<Content: View>: View {
    @ObservedObject var model: WorkspaceModel
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}

/// A project's page. Compared by value, so publications of the model that do not change the page skip it.
/// Every plan and chat is a direct child of the lazy stack: only the rows on screen exist. The stack has no spacing,
/// so each child brings the space above itself.
private struct OverviewProjectPageContent<Waiting: View>: View, Equatable {
    let snapshot: ProjectPageSnapshot
    let showingResolved: Bool
    let model: WorkspaceModel
    @ViewBuilder let waiting: () -> Waiting
    // `OverviewView` gives each project's page its own identity, so both start anew on another page.
    @State private var showingAllDone = false
    @State private var archiving = false
    private static var doneLimit: Int { 10 }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot == rhs.snapshot && lhs.showingResolved == rhs.showingResolved && lhs.model === rhs.model
    }

    var body: some View {
        let project = snapshot.project
        LazyVStack(alignment: .leading, spacing: 0) {
            header(project)
            OverviewModuleNotices(notices: snapshot.notices).padding(.top, .ui(24))
            if snapshot.showsWaiting { OverviewLiveSection(model: model, content: waiting).padding(.top, .ui(24)) }
            BuildQueueStrip(model: model, observer: model.verificationObserver, project: project).padding(.top, .ui(24))
            plans(project)
            chats
            if project.hasOverviewModule {
                VStack(alignment: .leading, spacing: .ui(24)) { ProjectOverviewBlocks(model: model, project: project, overview: snapshot.overview) }.padding(.top, .ui(24))
            }
        }
    }

    private func header(_ project: Project) -> some View {
        HStack(spacing: .ui(8)) {
            Text(verbatim: project.name).font(.ui(.title2).weight(.semibold)).foregroundStyle(AppPalette.ink).lineLimit(1)
                .help(project.path).accessibilityAddTraits(.isHeader)
            Spacer(minLength: .ui(8))
            archiveDoneButton
            Button { model.selectProject(project.id); model.focusComposer() } label: {
                Label(L10n.text("Новый чат", "New chat"), systemImage: "square.and.pencil")
            }.buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
        }
    }

    @ViewBuilder private var archiveDoneButton: some View {
        if snapshot.chats.contains(where: { $0.entry.state == .done }) {
            let archivable = snapshot.archivable, disabled = archivable.isEmpty || archiving
            Button(L10n.text("Архивировать готовое (\(archivable.count))", "Archive all done (\(archivable.count))")) {
                archiving = true
                Task { await model.archiveDoneChats(archivable); archiving = false }
            }
            .buttonStyle(AppButtonStyle(compact: true)).disabled(disabled).foregroundStyle(disabled ? AppPalette.muted : AppPalette.ink).fixedSize()
            .help(L10n.text("Кроме закреплённых, защищённых от архива, чатов незаконченного плана и новых ответов, которые ещё не проверены на вопрос к тебе. Полный вывод инструментов в архиве сокращается и не возвращается.",
                            "Except pinned and protected chats, chats of an unfinished plan and new answers not yet checked for a question to you. Full tool output is reduced in the archive and is not restored."))
        }
    }

    /// The plans in progress, and one row that opens the archive with all others.
    @ViewBuilder private func plans(_ project: Project) -> some View {
        let active = snapshot.activePlans, archived = snapshot.archivedPlanCount
        if !active.isEmpty {
            OverviewPageHeader(title: L10n.text("Планы", "Plans"), note: "\(active.count)").padding(.top, .ui(24))
            ForEach(active) {
                OverviewPlanBox(plan: $0, projectName: project.name, isExpanded: model.attentionState.expandedOverviewPlanIDs.contains($0.id), model: model)
                    .equatable().padding(.top, .ui(8))
            }
        }
        if archived > 0 {
            Button { model.openOverviewPlanArchive(for: project.id) } label: {
                HStack(spacing: .ui(8)) {
                    Image(systemName: "archivebox").font(.ui(size: 12)).foregroundStyle(AppPalette.muted).accessibilityHidden(true)
                    Text(L10n.text("Архив планов", "Plan archive")).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
                    Text("\(archived)").font(.ui(.caption).weight(.medium)).monospacedDigit().foregroundStyle(AppPalette.muted)
                        .padding(.horizontal, .ui(6)).padding(.vertical, .ui(1)).background(AppPalette.subtle, in: Capsule())
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.ui(size: 9, weight: .semibold)).foregroundStyle(AppPalette.muted).accessibilityHidden(true)
                }.accessibilityElement(children: .combine)
            }
            .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).padding(.horizontal, .ui(-8)).padding(.top, .ui(active.isEmpty ? 24 : 8))
            .help(L10n.text("Выполненные, закрытые, заменённые и старые планы", "Completed, closed, replaced and stale plans"))
        }
    }

    @ViewBuilder private var chats: some View {
        let rows = snapshot.chats, active = rows.filter { $0.entry.state != .done }, done = rows.filter { $0.entry.state == .done }
        OverviewPageHeader(title: L10n.text("Чаты", "Chats"), note: "\(rows.count)").padding(.top, .ui(24)).padding(.bottom, .ui(4))
        if rows.isEmpty {
            Text(L10n.text("В этом проекте нет активных чатов.", "This project has no active chats.")).font(.ui(.callout)).foregroundStyle(.secondary).padding(.top, .ui(2))
        }
        ForEach(active) { chatRow($0) }
        ForEach(showingAllDone ? done[...] : done.prefix(Self.doneLimit)) { chatRow($0) }
        if done.count > Self.doneLimit {
            Button(showingAllDone ? L10n.text("Показать меньше", "Show less") : L10n.text("Показать все готовые (\(done.count))", "Show all done (\(done.count))")) {
                showingAllDone.toggle()
            }.buttonStyle(AppButtonStyle(kind: .text, compact: true)).padding(.top, .ui(6))
        }
    }

    private func chatRow(_ row: ProjectPageSnapshot.ChatRow) -> some View {
        OverviewProjectChatRow(row: row, day: snapshot.day, model: model).equatable()
            .padding(.top, .ui(2)).padding(.horizontal, .ui(-14)) // The rows' icons line up with the headers; only the hover fill sticks out.
    }
}

/// A project's completed, closed, replaced and stale plans. Compared by value and lazy, like the project's page.
private struct OverviewPlanArchivePage: View, Equatable {
    let project: Project
    let plans: [OverviewArchivedPlan]
    /// A new day changes the dates in the rows.
    let day: Date
    let model: WorkspaceModel
    let close: ([OverviewPlanProgress]) -> Void
    @State private var search = ""

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.project == rhs.project && lhs.plans == rhs.plans && lhs.day == rhs.day && lhs.model === rhs.model
    }

    var body: some View {
        let shown = plans.filter { $0.matches(query: search) }, expanded = model.attentionState.expandedOverviewPlanIDs
        LazyVStack(alignment: .leading, spacing: 0) {
            header
            if plans.isEmpty {
                note(L10n.text("В архиве нет планов.", "The plan archive is empty."))
            } else {
                AppSearchField(prompt: L10n.text("Найти план или шаг", "Find a plan or step"), text: $search, clearable: true)
                    .frame(maxWidth: .ui(320)).padding(.top, .ui(12)).padding(.bottom, .ui(4))
                if shown.isEmpty { note(L10n.text("Планы не найдены.", "No plans found.")) }
            }
            ForEach(shown) { line($0, isExpanded: expanded.contains($0.id)).equatable().padding(.top, .ui(8)) }
        }
    }

    private var header: some View {
        let closable = plans.compactMap { if case .old(let plan) = $0, plan.canClose { plan } else { nil } }
        return HStack(spacing: .ui(8)) {
            HStack(alignment: .firstTextBaseline, spacing: .ui(8)) {
                Text(L10n.text("Архив планов", "Plan archive")).font(.ui(.title2).weight(.semibold)).foregroundStyle(AppPalette.ink).fixedSize()
                Text("\(plans.count)").font(.ui(.callout)).monospacedDigit().foregroundStyle(AppPalette.muted).fixedSize()
                Text(verbatim: project.name).font(.ui(.callout)).foregroundStyle(AppPalette.muted).lineLimit(1).help(project.path)
            }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
            Spacer(minLength: .ui(8))
            if closable.count > 1 {
                Button(L10n.text("Закрыть планы…", "Close plans…")) { close(closable) }.buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
            }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.ui(.callout)).foregroundStyle(AppPalette.muted).padding(.top, .ui(12))
    }

    private func line(_ plan: OverviewArchivedPlan, isExpanded: Bool) -> OverviewPlanLine {
        switch plan {
        case .completed(let plan): OverviewPlanLine(completed: plan, projectName: project.name, isExpanded: isExpanded, model: model)
        case .old(let plan): OverviewPlanLine(old: plan, summaryProject: nil, projectName: project.name, isExpanded: isExpanded, model: model)
        }
    }
}

/// A chat on its project's page.
private struct OverviewProjectChatRow: View, Equatable {
    let row: ProjectPageSnapshot.ChatRow
    /// A new day turns the time of a done chat into a date.
    let day: Date
    let model: WorkspaceModel
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.row == rhs.row && lhs.day == rhs.day && lhs.model === rhs.model }

    var body: some View {
        let entry = row.entry, chat = entry.chat, done = entry.state == .done, archiveWidth: CGFloat = .ui(34)
        OverviewChatRowButton(chat: chat, style: OverviewCardStyle(wash: .clear), alignment: .top, trailing: done ? archiveWidth : 0,
                              help: L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } } content: {
            OverviewStateIcon(state: entry.state)
            VStack(alignment: .leading, spacing: .ui(2)) {
                HStack(spacing: .ui(6)) {
                    Text(chat.title).font(.ui(.body).weight(.medium)).foregroundStyle(AppPalette.ink).lineLimit(1)
                    if chat.isLaunchedByCoordinator { CoordinatorOriginBadge() }
                    if chat.hasUnreadResponse {
                        Circle().fill(AppPalette.unread).frame(width: .ui(7), height: .ui(7)).accessibilityLabel(OverviewChat.unreadLabel())
                    }
                }
                if entry.state == .inProgress(.running) {
                    OverviewChatAction(chatID: chat.id, activity: model.activity)
                } else if let line = row.detail {
                    Text(line).font(.ui(.callout)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
        } status: {
            OverviewChatStatus(entry: entry, activity: model.activity, short: false).padding(.top, .ui(2))
        }
        .overlay(alignment: .trailing) {
            if done {
                Button { Task { await model.archiveChats([chat.id]) } } label: { Image(systemName: "archivebox") }
                    .buttonStyle(SidebarIconButtonStyle(width: archiveWidth))
                    .disabled(!row.canArchive)
                    .help(row.archiveBlockReason ?? L10n.text("Архивировать", "Archive")).accessibilityLabel(L10n.text("Архивировать: \(chat.title)", "Archive: \(chat.title)"))
                    .padding(.trailing, .ui(8))
            }
        }
        .overviewChatMenu(chat) {
            if entry.state == .waiting(.reply) { Button(L10n.text("Решено", "Resolved")) { model.resolveReply(entry) } }
        }
    }
}

/// The two tabs of the common page (`docs/mockups/overview-usability-2026-12-24.html`, variant D).
private struct OverviewTabBar: View {
    let selected: OverviewTab
    let working: Int
    let waiting: Int
    /// Answers to read, shown only while nothing waits.
    let unread: Int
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
        .padding(.horizontal, .ui(24)).padding(.top, .ui(8)).frame(maxWidth: .infinity, alignment: .leading)
        .background(alignment: .bottom) { AppPalette.border.frame(height: 1) }
        .accessibilityElement(children: .contain).accessibilityLabel(L10n.text("Разделы Обзора", "Overview sections"))
    }

    private func link(_ text: String) -> some View {
        Button { select(.projects) } label: {
            Text(verbatim: text).font(.ui(.caption).weight(.medium)).monospacedDigit().foregroundStyle(AppPalette.muted).lineLimit(1).contentShape(Rectangle())
        }
        .buttonStyle(PointerButtonStyle(base: .plain)).help(L10n.text("Открыть вкладку «Проекты»", "Open the Projects tab"))
    }

    private var tabs: some View {
        HStack(spacing: .ui(4)) {
            tab(.projects, L10n.text("Проекты", "Projects"),
                label: working > 0 ? L10n.text("Проекты, чатов в работе: \(working)", "Projects, chats working: \(working)") : nil) {
                if working > 0 { pill(L10n.text("\(working) в работе", "\(working) working"), ink: AppPalette.muted, fill: AppPalette.subtle) }
            }
            tab(.needsYou, L10n.text("Ждёт тебя", "Needs you"),
                label: waiting > 0 ? L10n.text("Ждёт тебя: \(waiting)", "Needs you: \(waiting)")
                    : unread > 0 ? L10n.text("Ждёт тебя, прочитать: \(unread)", "Needs you, to read: \(unread)") : nil) {
                if waiting > 0 { pill("\(waiting)", ink: AppPalette.attentionBadgeText, fill: AppPalette.attention) }
                else if unread > 0 { pill("\(unread)", ink: AppPalette.muted, fill: AppPalette.subtle) }
            }
        }
    }

    private func tab(_ value: OverviewTab, _ title: String, label: String?, @ViewBuilder badge: () -> some View) -> some View {
        let isSelected = value == selected
        return Button { select(value) } label: {
            HStack(spacing: .ui(6)) {
                Text(title).font(.ui(.body).weight(isSelected ? .semibold : .medium)).foregroundStyle(isSelected ? AppPalette.ink : AppPalette.muted).lineLimit(1)
                badge()
            }
            .padding(.horizontal, .ui(12)).padding(.top, .ui(7)).padding(.bottom, .ui(9))
            .overlay(alignment: .bottom) { if isSelected { AppPalette.ink.frame(height: 2) } }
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
    let model: WorkspaceModel
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.tile == rhs.tile && lhs.isExpanded == rhs.isExpanded
        && lhs.expandedPlanIDs == rhs.expandedPlanIDs && lhs.model === rhs.model }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: .ui(8)) {
                Button(action: openProject) {
                    HStack(spacing: .ui(4)) {
                        Text(verbatim: tile.project.name).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).lineLimit(1)
                        Image(systemName: "chevron.right").font(.ui(size: 10, weight: .semibold)).foregroundStyle(AppPalette.muted).accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(PointerButtonStyle(base: .plain)).help(tile.project.path)
                .accessibilityHint(L10n.text("Открыть страницу проекта", "Open the project page"))
                Spacer(minLength: 0)
                if tile.waiting > 0 {
                    Button { model.attentionState.overviewTab = .needsYou } label: {
                        Text(L10n.text("Ждёт тебя: \(tile.waiting) →", "Needs you: \(tile.waiting) →")).font(.ui(.caption).weight(.medium)).monospacedDigit()
                            .foregroundStyle(AppPalette.attentionInk).contentShape(Rectangle())
                    }
                    .buttonStyle(PointerButtonStyle(base: .plain)).fixedSize()
                    .help(L10n.text("Открыть вкладку «Ждёт тебя»", "Open the Needs you tab"))
                    .accessibilityLabel(L10n.text("\(tile.project.name), ждёт тебя: \(tile.waiting)", "\(tile.project.name), needs you: \(tile.waiting)"))
                }
            }.padding(.horizontal, .ui(8)).padding(.top, .ui(3)).padding(.bottom, .ui(5))
            ForEach(tile.plans) { plan in
                OverviewPlanBox(plan: plan, projectName: tile.project.name, isExpanded: expandedPlanIDs.contains(plan.id), model: model).equatable()
                    .padding(.horizontal, .ui(2)).padding(.bottom, .ui(6))
            }
            ForEach(isExpanded ? tile.allRows : tile.rows) { row($0) }
            if tile.rows.isEmpty, tile.plans.isEmpty, tile.waiting > 0 {
                Text(L10n.text("Вопросы и сообщения — на вкладке «Ждёт тебя».", "Questions and messages are on the Needs you tab."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.muted).padding(.horizontal, .ui(8)).padding(.bottom, .ui(5))
            }
            if tile.more > 0 {
                Button(isExpanded ? L10n.text("Свернуть", "Show less") : L10n.text("Ещё \(tile.more)", "\(tile.more) more")) {
                    model.attentionState.expandedOverviewTileIDs.formSymmetricDifference([tile.id])
                }
                    .buttonStyle(PointerButtonStyle(base: .plain)).font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                    .padding(.leading, .ui(30)).padding(.vertical, .ui(4))
                    .accessibilityValue(isExpanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
            }
        }
        .padding(.ui(6)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }

    private func openProject() { model.openOverviewProject(tile.id) }

    private func row(_ entry: OverviewChat) -> some View {
        OverviewChatRowButton(chat: entry.chat, style: OverviewCardStyle(wash: .clear, compact: true), help: entry.tileTooltip()) {
            Task { await model.openChat(entry.chat) }
        } content: {
            OverviewStateIcon(state: entry.state)
            Text(entry.chat.title).font(.ui(.body)).foregroundStyle(entry.state == .inProgress(.queued) ? AppPalette.inkSoft : AppPalette.ink).lineLimit(1)
            if entry.chat.isLaunchedByCoordinator { CoordinatorOriginBadge(compact: true) }
        } status: {
            OverviewChatStatus(entry: entry, activity: model.activity, short: true)
        }
        .overviewChatMenu(entry.chat)
    }
}

/// A handoff plan in a project's tile: where it stands, and on a click all its steps.
private struct OverviewPlanBox: View, Equatable {
    let plan: OverviewPlanProgress
    let projectName: String
    let isExpanded: Bool
    let model: WorkspaceModel
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.plan == rhs.plan && lhs.projectName == rhs.projectName && lhs.isExpanded == rhs.isExpanded && lhs.model === rhs.model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(5)) {
            Button { model.attentionState.expandedOverviewPlanIDs.formSymmetricDifference([plan.id]) } label: {
                HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(.ui(size: 9, weight: .semibold))
                        .foregroundStyle(AppPalette.muted).frame(width: .ui(10)).accessibilityHidden(true)
                    Text(L10n.text("План: \(plan.title)", "Plan: \(plan.title)")).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    badge(plan.stepLabel, ink: AppPalette.accentDeep, fill: AppPalette.accentWash)
                }.contentShape(Rectangle()).accessibilityElement(children: .combine)
            }
            .buttonStyle(PointerButtonStyle(base: .plain)).help("\(plan.title)\n\(plan.currentStepNumber). \(plan.currentStepTitle)")
            .accessibilityValue(isExpanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
            ProgressView(value: Double(plan.completedSteps), total: Double(plan.totalSteps)).tint(AppPalette.accent)
                .accessibilityLabel(L10n.text("Готово шагов: \(plan.completedSteps) из \(plan.totalSteps)", "Steps done: \(plan.completedSteps) of \(plan.totalSteps)"))
            WrapLayout(spacing: .ui(4)) {
                switch plan.health {
                case .running, .waiting: badge(plan.health.title, ink: AppPalette.muted, fill: AppPalette.subtle)
                case .waitingForUser, .stopped: badge(plan.health.title, ink: AppPalette.attentionInk, fill: AppPalette.attentionWash)
                case .failed: badge(plan.health.title, ink: AppPalette.problemInk, fill: AppPalette.subtle)
                }
                if case .paused(let reason) = plan.mode {
                    badge(plan.mode.title, ink: AppPalette.attentionInk, fill: AppPalette.attentionWash).help(reason)
                } else {
                    badge(plan.mode.title, ink: AppPalette.muted, fill: AppPalette.subtle)
                        .help(L10n.text("Как запускается следующий шаг", "How the next step starts"))
                }
            }
            if let detail = plan.detail {
                Text(verbatim: detail).font(.ui(.caption)).foregroundStyle(plan.health == .failed ? AppPalette.problemInk : AppPalette.inkSoft)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true).help(detail)
            }
            if let next = plan.nextStep {
                Text(L10n.text("Дальше: \(next.number). \(next.title)", "Next: \(next.number). \(next.title)"))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(1).help(next.title)
            }
            if isExpanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(plan.steps) { OverviewPlanStepRow(step: $0, projectName: projectName, isCurrent: $0.number == plan.currentStepNumber, model: model) }
                }
            }
            if plan.canClose { OverviewClosePlanButton(id: plan.id, model: model) }
        }
        .padding(.ui(8)).frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .accessibilityElement(children: .contain)
    }

    private func badge(_ text: String, ink: Color, fill: Color) -> some View {
        Text(text).font(.ui(.caption).weight(.medium)).monospacedDigit().foregroundStyle(ink).lineLimit(1).fixedSize()
            .padding(.horizontal, .ui(6)).padding(.vertical, .ui(1)).background(fill, in: Capsule())
    }
}

/// A step of a plan; it opens the step's chat when there is one.
private struct OverviewPlanStepRow: View {
    let step: OverviewPlanStep
    /// The project around the row; a step in another one names it.
    let projectName: String?
    var isCurrent = false
    let model: WorkspaceModel

    var body: some View {
        if let chat = step.chatID.flatMap(model.chat) {
            OverviewChatRowButton(chat: chat, style: OverviewCardStyle(wash: .clear, compact: true),
                                  help: "\(step.title)\n\(L10n.text("Открыть чат шага", "Open the step's chat"))") { Task { await model.openChat(chat) } }
                content: { title; if chat.isLaunchedByCoordinator { CoordinatorOriginBadge(compact: true) } } status: { project }
                .accessibilityValue(step.status.title).overviewChatMenu(chat)
        } else {
            HStack(spacing: .ui(8)) { title; Spacer(minLength: 0); project }
                .accessibilityElement(children: .combine).accessibilityValue(step.status.title)
                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(5)).help(step.title)
        }
    }

    @ViewBuilder private var title: some View {
        icon.font(.ui(size: 11, weight: .semibold)).frame(width: .ui(14)).accessibilityHidden(true)
        Text(verbatim: "\(step.number). \(step.title)").font(.ui(.caption).weight(isCurrent ? .semibold : .regular))
            .foregroundStyle(isCurrent ? AppPalette.ink : AppPalette.inkSoft).lineLimit(1)
    }

    @ViewBuilder private var project: some View {
        if step.status == .completedNotDone || step.status == .skipped {
            Text(step.status.title).font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize()
        }
        if let projectName, step.projectName != projectName {
            Text(verbatim: step.projectName).font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(1)
        }
    }

    private var icon: some View {
        switch step.status {
        case .completed: Image(systemName: "checkmark").foregroundStyle(AppPalette.positive)
        case .completedNotDone: Image(systemName: "exclamationmark.circle").foregroundStyle(AppPalette.attention)
        case .skipped: Image(systemName: "forward").foregroundStyle(AppPalette.muted)
        case .open(.running): Image(systemName: "circle.fill").foregroundStyle(AppPalette.accent)
        case .open(.waitingForUser): Image(systemName: "questionmark.circle.fill").foregroundStyle(AppPalette.attention)
        case .open(.waiting): Image(systemName: "circle").foregroundStyle(AppPalette.muted)
        case .open(.stopped): Image(systemName: "pause.circle.fill").foregroundStyle(AppPalette.attention)
        case .open(.failed): Image(systemName: "xmark.octagon.fill").foregroundStyle(AppPalette.problem)
        }
    }
}

private struct OverviewClosePlanButton: View {
    let id: String
    let model: WorkspaceModel
    var body: some View {
        Button(L10n.text("Закрыть план", "Close plan")) { model.closeHandoffPlan(id) }
            .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
            .help(L10n.text("Убрать план из работы и снять его незапущенные карточки. Чаты и история останутся, план можно вернуть.",
                            "Take the plan out of progress and withdraw its unlaunched cards. Chats and history stay, and you can restore the plan."))
    }
}

/// A completed, old or closed plan as a quiet line that lists its steps on a click.
private struct OverviewPlanLine: View, Equatable {
    enum Action { case none, restore, close }
    let id: String
    let title: String
    let summary: String
    let symbol: String
    let steps: [OverviewPlanStep]
    let projectName: String?
    let action: Action
    let isExpanded: Bool
    let model: WorkspaceModel

    init(completed plan: OverviewCompletedPlan, projectName: String?, isExpanded: Bool, model: WorkspaceModel) {
        id = plan.id; title = plan.title; summary = plan.summary(); steps = plan.steps
        symbol = plan.hasIssues ? "exclamationmark.circle" : "checkmark.circle"
        action = .none
        self.projectName = projectName; self.isExpanded = isExpanded; self.model = model
    }
    /// `summaryProject` is nil in the project's own plan archive.
    init(old plan: OverviewPlanProgress, summaryProject: String?, projectName: String?, isExpanded: Bool, model: WorkspaceModel) {
        id = plan.id; title = plan.title; summary = plan.summary(project: summaryProject); steps = plan.steps
        symbol = plan.closedAt == nil ? "clock" : "archivebox"
        action = plan.closedAt != nil ? .restore : plan.canClose ? .close : .none
        self.projectName = projectName; self.isExpanded = isExpanded; self.model = model
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.summary == rhs.summary && lhs.symbol == rhs.symbol && lhs.steps == rhs.steps
            && lhs.projectName == rhs.projectName && lhs.action == rhs.action && lhs.isExpanded == rhs.isExpanded && lhs.model === rhs.model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(2)) {
            HStack(spacing: .ui(8)) {
                Button { model.attentionState.expandedOverviewPlanIDs.formSymmetricDifference([id]) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(.ui(size: 9, weight: .semibold)).frame(width: .ui(10)).accessibilityHidden(true)
                        Image(systemName: symbol).font(.ui(size: 11)).accessibilityHidden(true)
                        HStack(alignment: .firstTextBaseline, spacing: .ui(8)) { titleText; summaryText }
                        Spacer(minLength: 0)
                    }.foregroundStyle(AppPalette.muted).contentShape(Rectangle()).accessibilityElement(children: .combine)
                }
                .buttonStyle(PointerButtonStyle(base: .plain)).help("\(title)\n\(summary)")
                .accessibilityValue(isExpanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
                switch action {
                case .none: EmptyView()
                case .restore:
                    Button(L10n.text("Вернуть", "Restore")) { model.restoreHandoffPlan(id) }.buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                case .close: OverviewClosePlanButton(id: id, model: model)
                }
            }
            if isExpanded {
                VStack(alignment: .leading, spacing: 0) { ForEach(steps) { OverviewPlanStepRow(step: $0, projectName: projectName, model: model) } }.padding(.leading, .ui(16))
            }
        }
    }

    private var titleText: some View {
        Text(L10n.text("План: \(title)", "Plan: \(title)")).font(.ui(.caption).weight(.medium)).foregroundStyle(AppPalette.inkSoft).lineLimit(1)
    }
    private var summaryText: some View { Text(verbatim: summary).font(.ui(.caption)).monospacedDigit().lineLimit(1) }
}

private struct OverviewPlanClosing: Identifiable {
    let id = UUID()
    let plans: [OverviewPlanProgress]
}

/// The list of plans that "Close plans…" closes; the user can leave some out.
private struct OverviewClosePlansSheet: View {
    let model: WorkspaceModel
    let plans: [OverviewPlanProgress]
    @State private var kept: Set<String> = []
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let selected = plans.map(\.id).filter { !kept.contains($0) }
        VStack(alignment: .leading, spacing: .ui(12)) {
            Text(L10n.text("Закрыть планы", "Close plans")).font(.ui(.title3).weight(.semibold)).foregroundStyle(AppPalette.ink).accessibilityAddTraits(.isHeader)
            Text(L10n.text("Незапущенные карточки этих планов будут сняты. Чаты и история останутся, каждый план можно вернуть из архива планов.",
                           "Unlaunched cards of these plans will be withdrawn. Chats and history stay, and you can restore each plan from the plan archive."))
                .font(.ui(.callout)).foregroundStyle(AppPalette.muted).fixedSize(horizontal: false, vertical: true)
            ScrollView {
                VStack(alignment: .leading, spacing: .ui(10)) {
                    ForEach(plans) { plan in
                        Toggle(isOn: Binding(get: { !kept.contains(plan.id) }, set: { if $0 { kept.remove(plan.id) } else { kept.insert(plan.id) } })) {
                            VStack(alignment: .leading, spacing: .ui(2)) {
                                Text(verbatim: plan.title).font(.ui(.body).weight(.medium)).foregroundStyle(AppPalette.ink)
                                Text(verbatim: plan.summary(project: model.project(plan.targetProjectID)?.name ?? plan.steps.first?.projectName))
                                    .font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                            }.fixedSize(horizontal: false, vertical: true)
                        }.toggleStyle(.checkbox).pointingHandCursor()
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: .ui(360))
            HStack(spacing: .ui(8)) {
                Spacer(minLength: 0)
                Button(L10n.text("Отмена", "Cancel")) { dismiss() }.buttonStyle(AppButtonStyle()).keyboardShortcut(.cancelAction)
                Button(L10n.text("Закрыть выбранные (\(selected.count))", "Close selected (\(selected.count))")) { model.closeHandoffPlans(selected); dismiss() }
                    .buttonStyle(AppButtonStyle(kind: .primary)).disabled(selected.isEmpty)
            }
        }
        .padding(.ui(20)).frame(width: .ui(520))
    }
}

/// The state's shape; the row's status text names the state for VoiceOver.
private struct OverviewStateIcon: View {
    let state: ChatState
    var body: some View {
        Group {
            switch state {
            case .waiting(let waiting):
                Image(systemName: waiting.symbol).foregroundStyle(waiting.tint)
            case .inProgress(.running): ProgressView().progressViewStyle(AppSpinnerProgressViewStyle(diameter: .ui(12)))
            case .inProgress(.queued): Image(systemName: "clock").foregroundStyle(AppPalette.muted)
            case .inProgress: Image(systemName: "hourglass").foregroundStyle(AppPalette.muted)
            case .done: Image(systemName: "checkmark").foregroundStyle(AppPalette.muted)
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
    private var ink: Color { if case .waiting(let waiting) = entry.state { waiting.ink } else { AppPalette.muted } }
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
    var wash = AppPalette.subtle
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
                .background(shape.fill(wash).overlay(shape.fill(AppPalette.accentDeep.opacity(configuration.isPressed ? 0.1 : hovering ? 0.05 : 0))))
                .contentShape(shape)
                .onHover { hovering = $0 }
                .pointingHandCursor()
        }
    }
}

/// The left column in Overview: all projects first, then those with something to do or read, then the quiet ones.
struct OverviewSidebarView: View {
    @ObservedObject var model: WorkspaceModel
    @State private var search = ""

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespaces)
        let unread = Set(model.overviewUnreadDone.map(\.chat.projectID))
        let tiles = model.overviewTiles(model.overviewWaiting).filter { query.isEmpty || $0.project.name.localizedCaseInsensitiveContains(query) }
        let active = tiles.filter { !$0.isQuiet || unread.contains($0.id) }, quiet = tiles.filter { $0.isQuiet && !unread.contains($0.id) }
        let chats = query.isEmpty ? [] : model.activeChats.filter { $0.title.localizedCaseInsensitiveContains(query) }.sorted { $0.updated > $1.updated }.prefix(20)
        VStack(spacing: .ui(12)) {
            AppSearchField(prompt: L10n.text("Найти проект или чат", "Find a project or chat"), text: $search, clearable: true)
                .padding(.horizontal, .ui(12)).padding(.top, .ui(8))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: .ui(2)) {
                    if query.isEmpty {
                        row(L10n.text("Все проекты", "All projects"), weight: .semibold, selected: model.showingAttention && model.overviewProject == nil,
                            waiting: model.needsYouCount) { model.openAttention(tab: .projects) }
                    }
                    if !active.isEmpty {
                        Text(L10n.text("В работе", "In progress")).sidebarSectionHeader()
                        ForEach(active) { tile in
                            project(tile, unread: unread.contains(tile.id))
                        }
                    }
                    if !quiet.isEmpty {
                        Text(L10n.text("Остальные", "Other")).sidebarSectionHeader()
                        ForEach(quiet) { project($0, unread: false, muted: true) }
                    }
                    if !chats.isEmpty {
                        Text(L10n.text("Чаты", "Chats")).sidebarSectionHeader()
                        ForEach(chats) { chat in row(chat.title, selected: false) { Task { await model.openChat(chat) } } }
                    }
                    if !query.isEmpty, tiles.isEmpty, chats.isEmpty {
                        Text(L10n.text("Ничего не найдено", "Nothing found")).font(.ui(.callout)).foregroundStyle(.secondary).padding(.horizontal, .ui(8))
                    }
                }
                .padding(.horizontal, .ui(12)).padding(.bottom, .ui(8)).background(OverlayScrollers())
            }
        }
    }

    private func project(_ tile: OverviewTile, unread: Bool, muted: Bool = false) -> some View {
        let shown = model.showingAttention ? model.overviewProject?.id : model.showingPage ? nil : model.projectID
        return row(tile.project.name, muted: muted, selected: shown == tile.id, waiting: tile.waiting,
                   working: tile.allRows.contains { $0.state == .inProgress(.running) }, unread: unread) { model.openOverviewProject(tile.id) }
            .help(tile.project.path)
    }

    /// One mark at the trailing edge: what waits for the user, else work in progress, else an unread answer.
    private func row(_ title: String, weight: Font.Weight = .regular, muted: Bool = false, selected: Bool, waiting: Int = 0, working: Bool = false,
                     unread: Bool = false, open: @escaping () -> Void) -> some View {
        Button(action: open) {
            HStack(spacing: .ui(8)) {
                Text(verbatim: title).font(.ui(.callout).weight(weight)).lineLimit(1).foregroundStyle(muted && !selected ? AppPalette.muted : AppPalette.ink)
                Spacer(minLength: 0)
                if waiting > 0 {
                    Text(verbatim: "\(waiting)").font(.ui(.caption2).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.attentionBadgeText)
                        .padding(.horizontal, .ui(6)).padding(.vertical, .ui(1)).background(AppPalette.attention, in: Capsule())
                        .accessibilityLabel(L10n.text("Ждёт тебя: \(waiting)", "Needs you: \(waiting)"))
                } else if working {
                    ProgressView().uiSmallSpinner().accessibilityLabel(L10n.text("Чаты в работе", "Running chats"))
                } else if unread {
                    Circle().fill(AppPalette.unread).frame(width: .ui(7), height: .ui(7)).accessibilityLabel(L10n.text("Есть непрочитанные ответы", "Unread responses"))
                }
            }
        }
        .buttonStyle(OverviewSidebarRowStyle(selected: selected)).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct OverviewSidebarRowStyle: ButtonStyle {
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { StyledBody(configuration: configuration, selected: selected) }

    private struct StyledBody: View {
        let configuration: ButtonStyleConfiguration
        let selected: Bool
        @State private var hovering = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 10)
            configuration.label
                .padding(.horizontal, .ui(8)).frame(minHeight: .ui(32))
                .background(configuration.isPressed ? AppPalette.selection : selected ? AppPalette.surface : hovering ? AppPalette.rowHover : .clear, in: shape)
                .overlay(shape.strokeBorder(selected ? AppPalette.border : .clear, lineWidth: 1))
                .contentShape(shape).onHover { hovering = $0 }.pointingHandCursor()
        }
    }
}
