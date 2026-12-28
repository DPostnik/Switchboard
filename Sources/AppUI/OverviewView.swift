import SwiftUI
import AppTranscript
import AppCore

/// The Overview page. The common page has two tabs (`OverviewTab`): one tile per project (`OverviewTile`), and one queue of
/// what needs the user by project with the unread answers and the last hour's work below it. The page of a project (`attentionState.overviewProjectID`)
/// lists what needs the user, all its chats, its plans and builds, and the blocks of its Overview module (`ProjectOverviewBlocks`).
/// Important messages stay until the user marks them resolved. The coordinator chat stays at the bottom of every page.
/// The layout is `docs/mockups/window-final.html`.
struct OverviewView: View {
    @ObservedObject var model: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingDone = false
    @State private var showingAutonomyEvents = false
    @State private var height: CGFloat = 0
    @State private var topChromeHeight: CGFloat = 0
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
        OverviewPaneLayout {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    if let tab {
                        OverviewTabBar(selected: tab, working: model.overviewChats.count { $0.state == .inProgress(.running) }, waiting: everything.count, unread: model.overviewUnreadDone.count) {
                            model.attentionState.overviewTab = $0
                        }
                    }
                    if !showsPlanArchive { AutonomyIncidentsView(model: model, intake: model.autonomyIntake, projectID: project?.id) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topChromeHeight = $0 }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .clipped()

            ScrollView {
                VStack(alignment: .leading, spacing: .ui(16)) {
                    if !showsPlanArchive { AutonomyDecisionsView(model: model, grooming: model.autonomyBacklogGrooming, executor: model.autonomyBacklogExecutor, projectID: project?.id) }
                    if !showsPlanArchive { AutonomyBacklogRunsView(model: model, executor: model.autonomyBacklogExecutor, projectID: project?.id) }
                    if let project, showsPlanArchive { planArchivePage(project) }
                    else if let project { projectPage(project) }
                    else if tab == .needsYou { needsYouTab(everything) }
                    else { projectsTab(everything) }
                    if !showsPlanArchive { OverviewAutonomyEventsSection(model: model, intake: model.autonomyIntake, projectID: project?.id, isExpanded: $showingAutonomyEvents) }
                }.frame(maxWidth: Self.contentWidth, alignment: .leading).padding(.horizontal, .ui(24)).padding(.top, .ui(16)).padding(.bottom, model.coordinator.home != nil ? .ui(84) : .ui(24))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(OverlayScrollers())
            }
            .id(PageID(project: project?.id, planArchive: showsPlanArchive, tab: tab))

            // Outside the scroll view, so the panel keeps its state between the pages.
            VStack(spacing: 0) {
                if model.coordinator.home != nil {
                    OverviewCoordinatorView(model: model, coordinator: model.coordinator, pageHeight: height,
                                            availableHeight: max(0, height - topChromeHeight), contentWidth: Self.contentWidth)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .background(AppPalette.canvas)
        .sheet(item: $closingPlans) { OverviewClosePlansSheet(model: model, plans: $0.plans) }
    }

    // MARK: Projects tab

    private func projectsTab(_ waiting: [OverviewWaitingGroup.Entry]) -> some View {
        let tiles = model.overviewTiles(waiting).filter { !$0.isQuiet }
        return VStack(alignment: .leading, spacing: .ui(16)) {
            OverviewModuleNotices(notices: model.overviewModuleNotices(nil))
            VStack(alignment: .leading, spacing: .ui(8)) {
                pageHeader(L10n.text("В работе", "In progress"))
                if tiles.isEmpty {
                    Text(L10n.text("Сейчас ничего не в работе.", "Nothing is in progress right now.")).font(.ui(.callout)).foregroundStyle(AppPalette.muted)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: .ui(270)), spacing: .ui(10), alignment: .top)], spacing: .ui(10)) {
                        ForEach(tiles) {
                            OverviewTileView(tile: $0, isExpanded: model.attentionState.expandedOverviewTileIDs.contains($0.id), model: model).equatable()
                        }
                    }
                    .animation(AppMotion.standard(reduceMotion), value: model.attentionState.expandedOverviewTileIDs)
                }
            }
        }
    }

    // MARK: Project page

    private func projectPage(_ project: Project) -> some View {
        // The rows count down to the archive. The snapshot is compared by value, so a minute without changes renders nothing.
        TimelineView(.everyMinute) { _ in
            OverviewProjectPageContent(snapshot: model.projectPageSnapshot(project), model: model) {
                waitingSection(model.overviewWaiting.filter { $0.project == project.id }, project: project)
            }.equatable()
        }
    }

    private func planArchivePage(_ project: Project) -> some View {
        OverviewPlanArchivePage(project: project, plans: model.overviewArchivedPlans(for: project.id), day: Calendar.current.startOfDay(for: Date()), model: model) {
            closingPlans = OverviewPlanClosing(plans: $0)
        }.equatable()
    }

    // MARK: Needs you

    private func needsYouTab(_ entries: [OverviewWaitingGroup.Entry]) -> some View {
        let unread = model.overviewUnreadDone
        return VStack(alignment: .leading, spacing: .ui(20)) {
            if entries.isEmpty, unread.isEmpty { calm }
            else if entries.isEmpty {
                Text(L10n.text("Сейчас действий от тебя не требуется.", "No actions needed right now.")).font(.ui(.callout)).foregroundStyle(AppPalette.muted)
            }
            ForEach(OverviewWaitingGroup.grouped(entries, projects: model.state.projects.filter { !$0.isRemoved })) { group in
                VStack(alignment: .leading, spacing: .ui(2)) {
                    groupHeader(group)
                    queue(group.entries, project: group.project)
                }
            }
            noticeActions(entries)
            if !unread.isEmpty {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    pageHeader(OverviewChat.readLabel(), count: unread.count)
                    LazyVStack(alignment: .leading, spacing: 0) { ForEach(unread) { readRow($0) } }
                        .padding(.ui(6)).background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            OverviewDoneSection(model: model, isExpanded: $showingDone)
        }
        .animation(AppMotion.standard(reduceMotion), value: showingDone)
    }

    @ViewBuilder private func groupHeader(_ group: OverviewWaitingGroup) -> some View {
        if let project = group.project {
            Button { model.openOverviewProject(project.id) } label: {
                HStack(spacing: .ui(4)) {
                    pageHeader(group.title)
                    Image(systemName: "chevron.right").font(.ui(size: 9, weight: .semibold)).foregroundStyle(AppPalette.muted).accessibilityHidden(true)
                }.contentShape(Rectangle())
            }
            .buttonStyle(PointerButtonStyle(base: .plain)).help(project.path)
            .accessibilityHint(L10n.text("Открыть страницу проекта", "Open the project page"))
        } else { pageHeader(group.title) }
    }

    private func waitingSection(_ entries: [OverviewWaitingGroup.Entry], project: Project) -> some View {
        VStack(alignment: .leading, spacing: .ui(2)) {
            pageHeader(L10n.text("Нужно от тебя", "Needs you"), count: entries.count)
            queue(entries, project: project)
            noticeActions(entries)
        }
    }

    /// One row per entry with hairlines between them. Rows under a project's heading do not name it.
    private func queue(_ entries: [OverviewWaitingGroup.Entry], project: Project?) -> some View {
        let rows = entries.map { (id: $0.item.id(in: $0.project), entry: $0) }, last = rows.last?.id
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(rows, id: \.id) { row in
                let entry = row.entry
                switch entry.item {
                case .card(let card):
                    ProjectOverviewCardRow(model: model, card: card, project: entry.project, projectName: project == nil ? entry.project.flatMap(model.project)?.name : nil)
                case .browser(let item): BrowserAssistRow(model: model, item: item)
                case .chat(let chat, let waiting): OverviewQuestionRow(model: model, chat: chat, waiting: waiting, showsProjectName: project == nil)
                case .pullRequest(let alert): PullRequestAlertRow(model: model, alert: alert)
                case .important(let item): importantRow(item)
                case .autonomyEvent(let event): autonomyEventRow(event, showsProjectName: project == nil)
                case .notice(let notice): noticeRow(notice)
                }
                if row.id != last { Divider() }
            }
        }
    }

    /// Once per page: "Clear" takes the notifications of every project.
    @ViewBuilder private func noticeActions(_ entries: [OverviewWaitingGroup.Entry]) -> some View {
        if entries.contains(where: { if case .notice = $0.item { true } else { false } }) {
            WrapLayout(spacing: .ui(8)) {
                Button(L10n.text("Очистить уведомления", "Clear notifications")) { model.clearAttentionNotices() }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
                if !model.notificationsAllowed { enableNotifications }
            }.padding(.leading, .ui(-6))
        }
    }

    private func pageHeader(_ title: String, count: Int) -> some View { pageHeader(title, note: "\(count)") }

    private func pageHeader(_ title: String, note: String? = nil) -> some View { OverviewPageHeader(title: title, note: note) }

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
        let chat = entry.chat, summary = chat.currentTurnCheck?.summary ?? chat.recap ?? ""
        return HStack(spacing: .ui(6)) {
            Button { Task { await model.openChat(chat) } } label: {
                HStack(spacing: .ui(9)) {
                    OverviewStateIcon(entry: entry)
                    VStack(alignment: .leading, spacing: .ui(1)) {
                        HStack(spacing: .ui(6)) {
                            Text(verbatim: [model.project(chat.projectID)?.name, summary.isEmpty ? nil : chat.title].compactMap(\.self).joined(separator: " · "))
                                .font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(1)
                            if chat.isLaunchedByCoordinator { CoordinatorOriginBadge(compact: true) }
                        }
                        Text(verbatim: summary.isEmpty ? chat.title : summary).font(.ui(.body)).foregroundStyle(AppPalette.ink)
                            .lineLimit(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                }.accessibilityElement(children: .combine)
            }
            .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).help(entry.tileTooltip())
            Button(L10n.text("Прочитано", "Mark read")) { model.markOverviewChatRead(chat.id) }
                .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
        }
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
                OverviewRowHeader(tag: OverviewTag(title: title, tone: tone), caption: meta(item), chat: chat)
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
            Button(L10n.text("Решено", "Resolved")) { Task { await model.resolveAttention(item.id) } }
                .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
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

    /// Something the app could not do without the user.
    private func autonomyEventRow(_ event: OverviewAutonomyEvent, showsProjectName: Bool) -> some View {
        let chat = event.chatID.flatMap(model.chat)
        let deliverables = model.handoffPlanDeliverables(forPlanID: event.planID)
        let projectPath = event.projectID.flatMap(model.project)?.path
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: event.tag, caption: event.caption(project: showsProjectName ? event.projectID.flatMap(model.project)?.name : nil), chat: chat)
                Text(verbatim: event.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = event.detail, !detail.isEmpty {
                    Text(verbatim: detail).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled).lineLimit(4)
                        .frame(maxWidth: .ui(680), alignment: .leading).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: detail))
                }
                if !deliverables.isEmpty {
                    PlanDeliverablesStrip(deliverables: deliverables, projectPath: projectPath)
                        .padding(.top, .ui(2))
                }
            }
        } buttons: {
            Button(event.kind == .deliverables ? L10n.text("Готово", "Done") : L10n.text("Решено", "Resolved")) { model.autonomyIntake.resolveOverviewEvent(id: event.id) }
                .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
            if let chat {
                Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            }
        }
        .accessibilityLabel(event.title)
        .overviewChatMenu(chat)
    }

    private func meta(_ item: AttentionItem) -> String {
        var parts = [item.jobName, L10n.text("впервые ", "first ") + item.created.formatted(date: .abbreviated, time: .shortened)]
        if item.occurrences > 1 {
            parts.append(L10n.text("повторялось: \(item.occurrences), последний раз ", "seen \(item.occurrences) times, last ")
                         + item.lastSeen.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }
}

private struct OverviewPageHeader: View {
    let title: String
    let note: String?

    var body: some View {
        Text(verbatim: [title, note].compactMap(\.self).joined(separator: " · "))
            .font(.ui(.callout).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.muted).lineLimit(1).accessibilityAddTraits(.isHeader)
    }
}

/// A small capsule with a count or a step.
struct OverviewChip: View {
    let text: String
    var body: some View {
        Text(text).font(.ui(.caption).weight(.medium)).monospacedDigit().foregroundStyle(AppPalette.inkSoft).lineLimit(1).fixedSize()
            .padding(.horizontal, .ui(8)).padding(.vertical, .ui(1)).background(AppPalette.surface, in: Capsule())
    }
}

/// Reveals or collapses a section below its header, clipped to its own animated bounds so content never paints over a transparent header.
struct OverviewDisclosureBody<Content: View>: View {
    let isExpanded: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isExpanded {
                content()
                    .transition(AppMotion.slide(from: .top, reduceMotion))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipped()
        .animation(AppMotion.standard(reduceMotion), value: isExpanded)
    }
}

/// A line that shows its content below it on a click. `trailing` lies beside the button, so it can hold another one.
struct OverviewFold<Label: View, Trailing: View, Content: View>: View {
    let isExpanded: Bool
    var help = ""
    let toggle: () -> Void
    @ViewBuilder let label: Label
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: .ui(4)) {
                Button { withAnimation(AppMotion.standard(reduceMotion)) { toggle() } } label: {
                    HStack(spacing: .ui(8)) {
                        Image(systemName: "chevron.right").font(.ui(size: 9, weight: .semibold)).foregroundStyle(AppPalette.muted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0)).frame(width: .ui(10)).accessibilityHidden(true)
                        label
                        Spacer(minLength: 0)
                    }.accessibilityElement(children: .combine)
                }
                .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).help(help)
                .accessibilityValue(isExpanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
                trailing
            }
            OverviewDisclosureBody(isExpanded: isExpanded, content: content)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .animation(AppMotion.standard(reduceMotion), value: isExpanded)
    }
}

/// What the user settled within the last hour. It follows the clock, so old lines leave without another change.
private struct OverviewDoneSection: View {
    @ObservedObject var model: WorkspaceModel
    @Binding var isExpanded: Bool

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let now = Date(), entries = model.overviewRecentDone(now: now)
            if !entries.isEmpty {
                OverviewFold(isExpanded: isExpanded) { isExpanded.toggle() } label: {
                    Text(L10n.text("Сделано за последний час · \(entries.count)", "Done in the last hour · \(entries.count)"))
                        .font(.ui(.callout)).monospacedDigit().foregroundStyle(AppPalette.inkSoft).lineLimit(1)
                    Text(L10n.text("старше часа убирается само", "older than an hour clears automatically"))
                        .font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(1)
                } trailing: {} content: {
                    VStack(alignment: .leading, spacing: 0) { ForEach(entries) { row($0, now: now) } }.padding(.leading, .ui(18))
                }
            }
        }
    }

    @ViewBuilder private func row(_ entry: OverviewDoneEntry, now: Date) -> some View {
        let chat = entry.chatID.flatMap(model.chat)
        let text = Text(verbatim: [entry.projectID.flatMap(model.project)?.name, entry.title, entry.timeAgo(now: now)].compactMap(\.self).joined(separator: " · "))
            .font(.ui(.callout)).monospacedDigit().foregroundStyle(AppPalette.muted).lineLimit(1)
        Group {
            if let chat {
                Button { Task { await model.openChat(chat) } } label: { text }
                    .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).accessibilityHint(L10n.text("Открыть чат", "Open chat"))
            } else {
                text.padding(.horizontal, .ui(8)).padding(.vertical, .ui(5))
            }
        }
        .help(entry.title)
        .contextMenu {
            if let chat { Button(OverviewCopyLabel.action) { OverviewCopyFeedback.shared.copy(chat) } }
            if let id = entry.attentionID { Button(L10n.text("Вернуть", "Reopen")) { Task { await model.reopenAttention(id) } } }
        }
    }
}

/// The latest things the app did or could not do without the user (`AutonomyIncidentIntake.overviewEvents`), those of one project on its page.
private struct OverviewAutonomyEventsSection: View {
    @ObservedObject var model: WorkspaceModel
    let intake: AutonomyIncidentIntake
    let projectID: UUID?
    @Binding var isExpanded: Bool

    var body: some View {
        let events = intake.overviewEvents.filter { projectID == nil || $0.projectID == projectID }
        if !events.isEmpty {
            OverviewFold(isExpanded: isExpanded) { isExpanded.toggle() } label: {
                Text(L10n.text("События автономии · \(events.count)", "Autonomy events · \(events.count)"))
                    .font(.ui(.callout)).monospacedDigit().foregroundStyle(AppPalette.inkSoft).lineLimit(1)
            } trailing: {} content: {
                LazyVStack(alignment: .leading, spacing: 0) { ForEach(events) { row($0) } }.padding(.leading, .ui(18))
            }
        }
    }

    @ViewBuilder private func row(_ event: OverviewAutonomyEvent) -> some View {
        let chat = event.chatID.flatMap(model.chat)
        let deliverables = model.handoffPlanDeliverables(forPlanID: event.planID)
        let projectPath = event.projectID.flatMap(model.project)?.path
        let content = VStack(alignment: .leading, spacing: .ui(2)) {
            HStack(spacing: .ui(6)) {
                event.tag
                Text(verbatim: event.caption(project: projectID == nil ? event.projectID.flatMap(model.project)?.name : nil))
                    .font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.muted).lineLimit(1)
            }
            Text(verbatim: event.title).font(.ui(.callout)).foregroundStyle(AppPalette.ink).lineLimit(2).multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        VStack(alignment: .leading, spacing: .ui(4)) {
            Group {
                if let chat {
                    Button { Task { await model.openChat(chat) } } label: { content }
                        .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).accessibilityHint(L10n.text("Открыть чат", "Open chat"))
                } else {
                    content.padding(.horizontal, .ui(8)).padding(.vertical, .ui(5))
                }
            }
            .help(Text(verbatim: event.detail ?? event.title))
            .overviewChatMenu(chat)
            if !deliverables.isEmpty {
                PlanDeliverablesStrip(deliverables: deliverables, projectPath: projectPath, compact: true)
                    .padding(.leading, .ui(8))
                    .padding(.bottom, .ui(4))
            }
        }
    }
}

extension OverviewAutonomyEvent {
    var tag: OverviewTag {
        if resolvedAt != nil { return OverviewTag(title: L10n.text("Решено", "Resolved"), tone: .neutral) }
        if kind == .deliverables { return OverviewTag(title: L10n.text("Материалы", "Deliverables"), tone: .attention) }
        return switch tone {
        case .critical: OverviewTag(title: L10n.text("Критично", "Critical"), tone: .problem)
        case .warning: OverviewTag(title: isOpen ? L10n.text("Ждёт решения", "Needs a decision") : L10n.text("Внимание", "Warning"), tone: .attention)
        case .success: OverviewTag(title: L10n.text("Готово", "Done"), tone: .neutral)
        case .info: OverviewTag(title: L10n.text("Событие", "Event"), tone: .neutral)
        }
    }
    func caption(project: String?) -> String {
        [project, updatedAt.formatted(date: .abbreviated, time: .shortened),
         occurrences > 1 ? L10n.text("повторялось: \(occurrences)", "seen \(occurrences) times") : nil].compactMap(\.self).joined(separator: " · ")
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
/// Every chat is a direct child of the lazy stack: only the rows on screen exist. The stack has no spacing,
/// so each child brings the space above itself.
private struct OverviewProjectPageContent<Waiting: View>: View, Equatable {
    let snapshot: ProjectPageSnapshot
    let model: WorkspaceModel
    @ViewBuilder let waiting: () -> Waiting
    // `OverviewView` gives each project's page its own identity, so both start anew on another page.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingAllDone = false
    @State private var showingQueue = false
    private static var doneLimit: Int { 10 }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.snapshot == rhs.snapshot && lhs.model === rhs.model
    }

    var body: some View {
        let project = snapshot.project
        LazyVStack(alignment: .leading, spacing: 0) {
            header(project)
            if !snapshot.notices.isEmpty { OverviewModuleNotices(notices: snapshot.notices).padding(.top, .ui(16)) }
            if snapshot.showsWaiting { OverviewLiveSection(model: model, content: waiting).padding(.top, .ui(16)) }
            chats
            OverviewPlansAndBuilds(observer: model.verificationObserver, model: model, project: project, plans: snapshot.activePlans, showingQueue: $showingQueue)
            if snapshot.archivedPlanCount > 0 { planArchiveLink(project) }
            if project.hasOverviewModule {
                VStack(alignment: .leading, spacing: .ui(24)) { ProjectOverviewBlocks(model: model, project: project, overview: snapshot.overview) }.padding(.top, .ui(24))
            }
        }
        .animation(AppMotion.standard(reduceMotion), value: showingAllDone)
        .animation(AppMotion.standard(reduceMotion), value: showingQueue)
    }

    private func header(_ project: Project) -> some View {
        HStack(spacing: .ui(8)) {
            Text(verbatim: project.name).font(.ui(.title2).weight(.semibold)).foregroundStyle(AppPalette.ink).lineLimit(1)
                .help(project.path).accessibilityAddTraits(.isHeader)
            Spacer(minLength: .ui(8))
            Button { model.selectProject(project.id); model.focusComposer() } label: {
                Label(L10n.text("Новый чат", "New chat"), systemImage: "square.and.pencil")
            }.buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
        }
    }

    private func planArchiveLink(_ project: Project) -> some View {
        Button { model.openOverviewPlanArchive(for: project.id) } label: {
            HStack(spacing: .ui(6)) {
                Text(L10n.text("Архив планов (\(snapshot.archivedPlanCount))", "Plan archive (\(snapshot.archivedPlanCount))")).font(.ui(.caption)).monospacedDigit()
                Image(systemName: "chevron.right").font(.ui(size: 9, weight: .semibold)).accessibilityHidden(true)
            }.foregroundStyle(AppPalette.muted).contentShape(Rectangle())
        }
        .buttonStyle(PointerButtonStyle(base: .plain)).padding(.leading, .ui(8)).padding(.top, .ui(14))
        .help(L10n.text("Выполненные, закрытые, заменённые и старые планы", "Completed, closed, replaced and stale plans"))
    }

    @ViewBuilder private var chats: some View {
        let rows = snapshot.chats, done = rows.count { $0.entry.state == .done }
        // Done chats are the last ones.
        let shown = showingAllDone ? rows[...] : rows.prefix(rows.count - done + Self.doneLimit), first = shown.first?.id, last = shown.last?.id
        OverviewPageHeader(title: L10n.text("Чаты", "Chats"), note: rows.isEmpty ? nil : "\(rows.count)").padding(.top, .ui(20)).padding(.bottom, .ui(8))
        if rows.isEmpty {
            Text(L10n.text("В этом проекте нет активных чатов.", "This project has no active chats.")).font(.ui(.callout)).foregroundStyle(AppPalette.muted)
        }
        ForEach(shown) {
            chatRow($0, isFirst: $0.id == first, isLast: $0.id == last)
                .transition(AppMotion.slide(from: .top, reduceMotion))
        }
        if done > Self.doneLimit {
            Button(showingAllDone ? L10n.text("Показать меньше", "Show less") : L10n.text("Показать все готовые (\(done))", "Show all done (\(done))")) {
                withAnimation(AppMotion.standard(reduceMotion)) { showingAllDone.toggle() }
            }.buttonStyle(AppButtonStyle(kind: .text, compact: true)).padding(.top, .ui(6))
        }
    }

    /// Each row draws its own part of the card, so the rows stay lazy.
    private func chatRow(_ row: ProjectPageSnapshot.ChatRow, isFirst: Bool, isLast: Bool) -> some View {
        let top: CGFloat = isFirst ? 12 : 0, bottom: CGFloat = isLast ? 12 : 0
        return OverviewProjectChatRow(row: row, day: snapshot.day, model: model).equatable()
            .padding(.horizontal, .ui(6)).padding(.top, isFirst ? .ui(6) : 0).padding(.bottom, isLast ? .ui(6) : 0)
            .background(AppPalette.subtle, in: UnevenRoundedRectangle(topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom, topTrailingRadius: top))
    }
}

/// A project's plans in progress and its build queue as lines of one card; nothing without both.
private struct OverviewPlansAndBuilds: View {
    @ObservedObject var observer: VerificationQueueObserver
    let model: WorkspaceModel
    let project: Project
    let plans: [OverviewPlanProgress]
    @Binding var showingQueue: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let queue = observer.snapshots[project.path].flatMap(BuildQueueOverview.init)
        let expandedPlanIDs = model.attentionState.expandedOverviewPlanIDs
        if !plans.isEmpty || queue != nil {
            VStack(alignment: .leading, spacing: .ui(8)) {
                OverviewPageHeader(title: L10n.text("План и сборки", "Plan and builds"), note: nil)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(plans) { OverviewCompactPlanRow(plan: $0, projectName: project.name, isExpanded: expandedPlanIDs.contains($0.id), model: model).equatable() }
                    if let queue { BuildQueueFoldRow(model: model, project: project, queue: queue, isExpanded: $showingQueue) }
                }
                .padding(.ui(6)).background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 12))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .animation(AppMotion.standard(reduceMotion), value: expandedPlanIDs)
                .animation(AppMotion.standard(reduceMotion), value: showingQueue)
            }.padding(.top, .ui(20))
        }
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
        .animation(AppMotion.standard(reduceMotion), value: expanded)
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
        case .old(let plan): OverviewPlanLine(old: plan, projectName: project.name, isExpanded: isExpanded, model: model)
        }
    }
}

/// A chat on its project's page, one line high.
private struct OverviewProjectChatRow: View, Equatable {
    let row: ProjectPageSnapshot.ChatRow
    /// A new day turns the time of a done chat into a date.
    let day: Date
    let model: WorkspaceModel
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.row == rhs.row && lhs.day == rhs.day && lhs.model === rhs.model }

    var body: some View {
        let entry = row.entry, chat = entry.chat
        OverviewChatRowButton(chat: chat, style: OverviewCardStyle(wash: .clear, compact: true),
                              help: [chat.title, row.detail].compactMap(\.self).joined(separator: "\n")) { Task { await model.openChat(chat) } } content: {
            OverviewStateIcon(entry: entry)
            Text(verbatim: chat.title).font(.ui(.body)).foregroundStyle(AppPalette.ink).lineLimit(1)
            if chat.isLaunchedByCoordinator { CoordinatorOriginBadge(compact: true) }
        } status: {
            OverviewChatStatus(entry: entry, activity: model.activity, note: row.autoArchiveNote)
        }
        .overviewChatMenu(chat) {
            if entry.state == .waiting(.reply) { Button(L10n.text("Решено", "Resolved")) { model.resolveReply(entry) } }
            if entry.state == .done {
                Button(L10n.text("Архивировать", "Archive")) { Task { await model.archiveChats([chat.id]) } }.disabled(!row.canArchive)
                if let reason = row.archiveBlockReason { Text(verbatim: reason) }
            }
        }
    }
}

/// The two tabs of the common page.
private struct OverviewTabBar: View {
    let selected: OverviewTab
    let working: Int
    let waiting: Int
    /// Answers to read, shown only while nothing waits.
    let unread: Int
    let select: (OverviewTab) -> Void

    var body: some View {
        HStack(spacing: .ui(4)) {
            tab(.projects, L10n.text("Проекты", "Projects"),
                label: working > 0 ? L10n.text("Проекты, чатов в работе: \(working)", "Projects, chats working: \(working)") : nil) {
                if working > 0 {
                    let isOne = working % 10 == 1 && working % 100 != 11
                    Text(L10n.text(isOne ? "\(working) работает" : "\(working) работают", "\(working) working"))
                        .font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.positive).lineLimit(1)
                }
            }
            tab(.needsYou, L10n.text("Нужно от тебя", "Needs you"),
                label: waiting > 0 ? L10n.text("Нужно от тебя: \(waiting)", "Needs you: \(waiting)")
                    : unread > 0 ? L10n.text("Нужно от тебя, прочитать: \(unread)", "Needs you, to read: \(unread)") : nil) {
                if waiting > 0 { OverviewCountBadge(count: waiting) }
                else if unread > 0 { OverviewChip(text: "\(unread)") }
            }
        }
        // The titles line up with the page; only the selected tab's fill sticks out.
        .padding(.horizontal, .ui(-12)).frame(maxWidth: OverviewView.contentWidth, alignment: .leading)
        .padding(.horizontal, .ui(24)).padding(.top, .ui(8)).frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain).accessibilityLabel(L10n.text("Разделы Обзора", "Overview sections"))
    }

    private func tab(_ value: OverviewTab, _ title: String, label: String?, @ViewBuilder badge: () -> some View) -> some View {
        let isSelected = value == selected
        return Button { select(value) } label: {
            HStack(spacing: .ui(6)) {
                Text(title).font(.ui(.body).weight(.medium)).foregroundStyle(isSelected ? AppPalette.ink : AppPalette.muted).lineLimit(1)
                badge()
            }
            .padding(.horizontal, .ui(12)).padding(.vertical, .ui(6))
            .background(isSelected ? AppPalette.subtle : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(PointerButtonStyle(base: .plain)).fixedSize()
        .accessibilityLabel(label ?? title).accessibilityAddTraits(isSelected ? .isSelected : [])
    }

}

/// How many things wait for the user.
private struct OverviewCountBadge: View {
    let count: Int
    var body: some View {
        Text(verbatim: "\(count)").font(.ui(.caption2).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.attentionBadgeText)
            .padding(.horizontal, .ui(6)).padding(.vertical, .ui(1)).background(AppPalette.attention, in: Capsule())
            .accessibilityLabel(L10n.text("Нужно от тебя: \(count)", "Needs you: \(count)"))
    }
}

/// A project on the "Projects" tab. Compared by value, so publications of the model that do not change the tile skip it.
struct OverviewTileView: View, Equatable {
    let tile: OverviewTile
    let isExpanded: Bool
    let model: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.tile == rhs.tile && lhs.isExpanded == rhs.isExpanded && lhs.model === rhs.model }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { model.openOverviewProject(tile.id) } label: {
                HStack(spacing: .ui(8)) {
                    Text(verbatim: tile.project.name).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).lineLimit(1)
                    if let chip = tile.planChip { OverviewChip(text: chip).help(tile.plans.map(\.title).joined(separator: "\n")) }
                    Spacer(minLength: 0)
                    if tile.waiting > 0 { OverviewCountBadge(count: tile.waiting) }
                }.accessibilityElement(children: .combine)
            }
            .buttonStyle(OverviewCardStyle(wash: .clear, compact: true)).help(tile.project.path)
            .accessibilityHint(L10n.text("Открыть страницу проекта", "Open the project page"))
            ForEach(tile.rows) { row($0) }
            if tile.allRows.count > tile.rows.count {
                OverviewDisclosureBody(isExpanded: isExpanded) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(tile.allRows.dropFirst(tile.rows.count)) { row($0) }
                    }
                }
            }
            if tile.rows.isEmpty, tile.waiting > 0 {
                Text(L10n.text("Вопросы и сообщения — на вкладке «Нужно от тебя».", "Questions and messages are on the Needs you tab."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.muted).padding(.horizontal, .ui(8)).padding(.bottom, .ui(5))
            }
            if tile.more > 0 {
                Button(isExpanded ? L10n.text("Свернуть", "Show less") : L10n.text("Ещё \(tile.more)", "\(tile.more) more")) {
                    withAnimation(AppMotion.standard(reduceMotion)) { _ = model.attentionState.expandedOverviewTileIDs.formSymmetricDifference([tile.id]) }
                }
                .buttonStyle(PointerButtonStyle(base: .plain)).font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                .padding(.leading, .ui(30)).padding(.vertical, .ui(4))
                .accessibilityValue(isExpanded ? L10n.text("Развёрнуто", "Expanded") : L10n.text("Свёрнуто", "Collapsed"))
            }
        }
        .padding(.ui(6)).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 12))
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .animation(AppMotion.standard(reduceMotion), value: isExpanded)
        .accessibilityElement(children: .contain)
    }

    private func row(_ entry: OverviewChat) -> some View {
        OverviewChatRowButton(chat: entry.chat, style: OverviewCardStyle(wash: .clear, compact: true), help: entry.tileTooltip()) {
            Task { await model.openChat(entry.chat) }
        } content: {
            OverviewStateIcon(entry: entry)
            Text(entry.chat.title).font(.ui(.body)).foregroundStyle(entry.state == .inProgress(.queued) ? AppPalette.inkSoft : AppPalette.ink).lineLimit(1)
            if entry.chat.isLaunchedByCoordinator { CoordinatorOriginBadge(compact: true) }
        } status: {
            OverviewChatStatus(entry: entry, activity: model.activity)
        }
        .overviewChatMenu(entry.chat)
    }
}

/// A handoff plan on its project's page: one line with where it stands, and on a click all its steps.
private struct OverviewCompactPlanRow: View, Equatable {
    let plan: OverviewPlanProgress
    let projectName: String
    let isExpanded: Bool
    let model: WorkspaceModel
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.plan == rhs.plan && lhs.projectName == rhs.projectName && lhs.isExpanded == rhs.isExpanded && lhs.model === rhs.model
    }

    var body: some View {
        OverviewFold(isExpanded: isExpanded, help: help) { model.attentionState.expandedOverviewPlanIDs.formSymmetricDifference([plan.id]) } label: {
            Text(verbatim: plan.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).lineLimit(1)
            OverviewChip(text: plan.stepLabel)
            Text(status.title).font(.ui(.callout)).foregroundStyle(status.ink).lineLimit(1).fixedSize()
        } trailing: {} content: {
            VStack(alignment: .leading, spacing: 0) {
                if let detail {
                    Text(verbatim: detail).font(.ui(.caption)).foregroundStyle(plan.health == .failed ? AppPalette.problemInk : AppPalette.inkSoft)
                        .lineLimit(3).fixedSize(horizontal: false, vertical: true).help(detail).padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
                }
                ForEach(plan.steps) { OverviewPlanStepRow(step: $0, projectName: projectName, isCurrent: $0.number == plan.currentStepNumber, model: model) }
                if model.handoffPlanControl(for: plan.id).queueState != nil,
                   let handoffPlan = model.handoffPlan(id: plan.id) {
                    QueuedPlanCard(model: model, plan: handoffPlan)
                        .padding(.ui(8))
                        .background(model.handoffPlanControl(for: plan.id).pausedReason == .queuedWaiting ? AppPalette.subtle : AppPalette.attentionWash,
                                    in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
                }
                if plan.canClose { OverviewClosePlanButton(id: plan.id, model: model).padding(.vertical, .ui(2)) }
            }.padding(.leading, .ui(18))
        }
    }

    /// What stops the plan comes before how it moves on.
    private var status: (title: String, ink: Color) {
        switch (plan.health, plan.mode) {
        case (.failed, _): (plan.health.title, AppPalette.problemInk)
        case (.waitingForUser, _): (L10n.text("Нужно от тебя", "Needs you"), AppPalette.attentionInk)
        case (_, .paused): (plan.mode.title, AppPalette.attentionInk)
        case (_, .queued): (plan.mode.title, AppPalette.accentDeep)
        case (.stopped, _): (plan.health.title, AppPalette.attentionInk)
        case (_, .auto): (plan.mode.title, AppPalette.positive)
        case (_, .manual): (plan.health.title, AppPalette.muted)
        }
    }

    private var detail: String? {
        switch plan.mode {
        case .paused(let reason), .queued(let reason): plan.detail ?? reason
        case .manual, .auto: plan.detail
        }
    }

    private var help: String {
        [plan.title, "\(plan.currentStepNumber). \(plan.currentStepTitle)",
         plan.nextStep.map { L10n.text("Дальше: \($0.number). \($0.title)", "Next: \($0.number). \($0.title)") }].compactMap(\.self).joined(separator: "\n")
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
        VStack(alignment: .leading, spacing: .ui(2)) {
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
            if !step.deliverables.isEmpty {
                let projectPath = step.chatID.flatMap(model.chat).flatMap { model.project($0.projectID)?.path }
                PlanDeliverablesStrip(deliverables: step.deliverables, projectPath: projectPath, compact: true)
                    .padding(.leading, .ui(30))
                    .padding(.bottom, .ui(4))
            }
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
    let deliverables: [HandoffPlanDeliverable]
    let projectPath: String?
    let projectName: String?
    let action: Action
    let isExpanded: Bool
    let model: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(completed plan: OverviewCompletedPlan, projectName: String?, isExpanded: Bool, model: WorkspaceModel) {
        id = plan.id; title = plan.title; summary = plan.summary(); steps = plan.steps
        deliverables = plan.deliverables; projectPath = model.project(plan.projectID)?.path
        symbol = plan.hasIssues ? "exclamationmark.circle" : "checkmark.circle"
        action = .none
        self.projectName = projectName; self.isExpanded = isExpanded; self.model = model
    }
    init(old plan: OverviewPlanProgress, projectName: String?, isExpanded: Bool, model: WorkspaceModel) {
        id = plan.id; title = plan.title; summary = plan.summary(project: nil); steps = plan.steps
        deliverables = []; projectPath = model.project(plan.targetProjectID)?.path
        symbol = plan.closedAt == nil ? "clock" : "archivebox"
        action = plan.closedAt != nil ? .restore : plan.canClose ? .close : .none
        self.projectName = projectName; self.isExpanded = isExpanded; self.model = model
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.summary == rhs.summary && lhs.symbol == rhs.symbol && lhs.steps == rhs.steps
            && lhs.deliverables == rhs.deliverables && lhs.projectPath == rhs.projectPath
            && lhs.projectName == rhs.projectName && lhs.action == rhs.action && lhs.isExpanded == rhs.isExpanded && lhs.model === rhs.model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: .ui(8)) {
                Button { withAnimation(AppMotion.standard(reduceMotion)) { model.attentionState.expandedOverviewPlanIDs.formSymmetricDifference([id]) } } label: {
                    HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                        Image(systemName: "chevron.right").font(.ui(size: 9, weight: .semibold)).rotationEffect(.degrees(isExpanded ? 90 : 0)).frame(width: .ui(10)).accessibilityHidden(true)
                        Image(systemName: symbol).font(.ui(size: 11)).accessibilityHidden(true)
                        HStack(alignment: .firstTextBaseline, spacing: .ui(8)) {
                            titleText
                            summaryText
                            if !deliverables.isEmpty {
                                OverviewChip(text: L10n.text("материалы: \(deliverables.count)", "deliverables: \(deliverables.count)"))
                            }
                        }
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
            OverviewDisclosureBody(isExpanded: isExpanded) {
                VStack(alignment: .leading, spacing: .ui(4)) {
                    if !deliverables.isEmpty {
                        PlanDeliverablesStrip(deliverables: deliverables, projectPath: projectPath)
                            .padding(.horizontal, .ui(8))
                            .padding(.vertical, .ui(4))
                    }
                    VStack(alignment: .leading, spacing: 0) { ForEach(steps) { OverviewPlanStepRow(step: $0, projectName: projectName, model: model) } }
                }
                .padding(.top, .ui(2)).padding(.leading, .ui(16))
            }
        }
        .animation(AppMotion.standard(reduceMotion), value: isExpanded)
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

/// The state as a dot, a spinner or a symbol; the row's status text names the state for VoiceOver.
private struct OverviewStateIcon: View {
    let entry: OverviewChat
    var body: some View {
        Group {
            switch entry.state {
            case .waiting(let waiting): dot(waiting.tint)
            case .inProgress(.running): ProgressView().progressViewStyle(AppSpinnerProgressViewStyle(diameter: .ui(11)))
            case .inProgress(.queued): Image(systemName: "clock").foregroundStyle(AppPalette.muted)
            case .inProgress: Image(systemName: "hourglass").foregroundStyle(AppPalette.muted)
            case .done:
                if entry.isUnreadDone { dot(AppPalette.unread) } else { Image(systemName: "checkmark").foregroundStyle(AppPalette.muted) }
            }
        }
        .font(.ui(size: 11, weight: .semibold)).frame(width: .ui(14), height: .ui(16)).accessibilityHidden(true)
    }
    private func dot(_ color: Color) -> some View { Circle().fill(color).frame(width: .ui(8), height: .ui(8)) }
}

/// The right side of a chat's row. It reads the running turn's steps itself, so a step renders only this text, not the page.
private struct OverviewChatStatus: View {
    let entry: OverviewChat
    let activity: ChatActivityStore
    /// Shown instead of the state.
    var note: String?

    var body: some View {
        let progress = entry.state == .inProgress(.running) ? activity.turnProgress[entry.id] : nil
        Text(note ?? entry.status(progress, short: true)).font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.muted).lineLimit(1).fixedSize()
            .accessibilityLabel(note ?? entry.statusAccessibilityLabel(progress, short: true))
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
        let tiles = model.overviewTiles(model.overviewWaiting).filter { query.isEmpty || $0.project.name.localizedCaseInsensitiveContains(query) }
        let active = tiles.filter { !$0.isQuiet }, quiet = tiles.filter(\.isQuiet)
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
                        ForEach(active) { project($0) }
                    }
                    if !quiet.isEmpty {
                        Text(L10n.text("Остальные", "Other")).sidebarSectionHeader()
                        ForEach(quiet) { project($0, muted: true) }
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

    private func project(_ tile: OverviewTile, muted: Bool = false) -> some View {
        let shown = model.showingAttention ? model.overviewProject?.id : model.showingPage ? nil : model.projectID
        return row(tile.project.name, muted: muted, selected: shown == tile.id, waiting: tile.waiting,
                   working: tile.allRows.contains { $0.state == .inProgress(.running) }, unread: tile.allRows.contains(where: \.isUnreadDone)) { model.openOverviewProject(tile.id) }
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
                    OverviewCountBadge(count: waiting)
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
