import SwiftUI
import AppTranscript
import AppCore

/// The Overview page. The common page and the page of a project (`attentionState.overviewProjectID`) start with one tile per category
/// (`OverviewHomeTiles`); a tile opens the page of its category (`OverviewCategoryPage`), and `OverviewTab` says which one is shown. The page
/// of a project also lists its chats, its plans and builds, and the blocks of its Overview module (`ProjectOverviewBlocks`).
/// Important messages stay until the user marks them resolved. The coordinator chat stays at the bottom of every page.
/// The layout is `docs/mockups/overview-pages-decks-2026-12-28.html`.
struct OverviewView: View {
    @ObservedObject var model: WorkspaceModel
    @State private var height: CGFloat = 0
    @State private var topChromeHeight: CGFloat = 0
    /// The plans the closing sheet lists, as they were when it opened.
    @State private var closingPlans: OverviewPlanClosing?
    /// Every page and the coordinator share their edges.
    static var contentWidth: CGFloat { .ui(1080) }

    /// What the page scrolls: each starts at its top.
    private struct PageID: Hashable { let project: UUID?, planArchive: Bool, tab: OverviewTab }

    var body: some View {
        let project = model.overviewProject
        let showsPlanArchive = project != nil && model.attentionState.overviewShowingPlanArchive
        let tab = showsPlanArchive ? .home : model.attentionState.overviewTab
        OverviewPaneLayout {
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    if case .category(let category) = tab { OverviewCategoryHeader(model: model, category: category, project: project) }
                    else if tab == .backlog { OverviewBackHeader(model: model, title: L10n.text("Бэклог", "Backlog"), project: project) }
                }
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { topChromeHeight = $0 }
            }
            .frame(maxHeight: .infinity, alignment: .top)
            .clipped()

            ScrollView {
                VStack(alignment: .leading, spacing: .ui(16)) {
                    if let project, showsPlanArchive { planArchivePage(project) }
                    else if case .category(let category) = tab {
                        if category == .done { clearDeliverables(project) }
                        OverviewCategoryPage(model: model, category: category, projectID: project?.id)
                    }
                    else if tab == .backlog { BacklogCardsView(model: model, projectID: project?.id) }
                    else if let project { projectPage(project) }
                    else {
                        OverviewModuleNotices(notices: model.overviewModuleNotices(nil))
                        OverviewHomeTiles(model: model)
                    }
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

    @ViewBuilder private func clearDeliverables(_ project: Project?) -> some View {
        let events = model.autonomyIntake.overviewEvents.filter { $0.kind == .deliverables && (project == nil || $0.projectID == project?.id) }
        if !events.isEmpty {
            Button(L10n.text("Скрыть все материалы (\(events.count))", "Clear all deliverables (\(events.count))")) {
                model.dismissDeliverablesEvents(events)
                if project == nil { model.autonomyIntake.dismissDeliverablesOverviewEvents() }
            }
            .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
            .help(L10n.text("Убрать материалы планов из Обзора. Файлы останутся на диске.", "Remove plan deliverables from Overview. The files stay on disk."))
        }
    }

    // MARK: Project page

    private func projectPage(_ project: Project) -> some View {
        // The rows count down to the archive. The snapshot is compared by value, so a minute without changes renders nothing.
        TimelineView(.everyMinute) { _ in
            OverviewProjectPageContent(snapshot: model.projectPageSnapshot(project), model: model).equatable()
        }
    }

    private func planArchivePage(_ project: Project) -> some View {
        OverviewPlanArchivePage(project: project, plans: model.overviewArchivedPlans(for: project.id), day: Calendar.current.startOfDay(for: Date()), model: model) {
            closingPlans = OverviewPlanClosing(plans: $0)
        }.equatable()
    }
}

struct OverviewPageHeader: View {
    let title: String
    var note: String?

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

extension OverviewAutonomyEvent {
    var tag: OverviewTag {
        if resolvedAt != nil { return OverviewTag(title: L10n.text("Решено", "Resolved"), tone: .neutral) }
        if kind == .deliverables { return OverviewTag(title: L10n.text("Материалы", "Deliverables"), tone: .neutral) }
        if kind == .manualLiveRequired { return OverviewTag(title: L10n.text("Нужна проверка", "Check required"), tone: .attention) }
        if kind == .batchFailure { return OverviewTag(title: L10n.text("Сбой выпуска", "Release failed"), tone: tone == .critical ? .problem : .attention) }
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

/// A project's page. Compared by value, so publications of the model that do not change the page skip it.
/// Every chat is a direct child of the lazy stack: only the rows on screen exist. The stack has no spacing,
/// so each child brings the space above itself.
private struct OverviewProjectPageContent: View, Equatable {
    let snapshot: ProjectPageSnapshot
    let model: WorkspaceModel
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
            // Follows the model by itself.
            OverviewHomeTiles(model: model, projectID: project.id).padding(.top, .ui(16))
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

/// How many things wait for the user.
private struct OverviewCountBadge: View {
    let count: Int
    var body: some View {
        Text(verbatim: "\(count)").font(.ui(.caption2).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.attentionBadgeText)
            .padding(.horizontal, .ui(6)).padding(.vertical, .ui(1)).background(AppPalette.attention, in: Capsule())
            .accessibilityLabel(L10n.text("Нужно от тебя: \(count)", "Needs you: \(count)"))
    }
}

/// A project on the "In progress" page. Compared by value, so publications of the model that do not change the tile skip it.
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
                Text(L10n.text("Вопросы и сообщения — на странице проекта.", "Questions and messages are on the project page."))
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
    let finalSummary: String?
    let needsVideoGuide: Bool
    let projectPath: String?
    let projectName: String?
    let action: Action
    let isExpanded: Bool
    let model: WorkspaceModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(completed plan: OverviewCompletedPlan, projectName: String?, isExpanded: Bool, model: WorkspaceModel) {
        id = plan.id; title = plan.title; summary = plan.summary(); steps = plan.steps
        deliverables = plan.deliverables; finalSummary = plan.finalSummary; needsVideoGuide = plan.needsVideoGuide
        projectPath = model.project(plan.projectID)?.path
        symbol = plan.hasIssues ? "exclamationmark.circle" : "checkmark.circle"
        action = .none
        self.projectName = projectName; self.isExpanded = isExpanded; self.model = model
    }
    init(old plan: OverviewPlanProgress, projectName: String?, isExpanded: Bool, model: WorkspaceModel) {
        id = plan.id; title = plan.title; summary = plan.summary(project: nil); steps = plan.steps
        deliverables = []; finalSummary = nil; needsVideoGuide = false
        projectPath = model.project(plan.targetProjectID)?.path
        symbol = plan.closedAt == nil ? "clock" : "archivebox"
        action = plan.closedAt != nil ? .restore : plan.canClose ? .close : .none
        self.projectName = projectName; self.isExpanded = isExpanded; self.model = model
    }

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.summary == rhs.summary && lhs.symbol == rhs.symbol && lhs.steps == rhs.steps
            && lhs.deliverables == rhs.deliverables && lhs.finalSummary == rhs.finalSummary && lhs.needsVideoGuide == rhs.needsVideoGuide
            && lhs.projectPath == rhs.projectPath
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
                            if needsVideoGuide {
                                OverviewChip(text: L10n.text("нет видеогайда", "no video guide"))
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
                    if let finalSummary, !finalSummary.isEmpty {
                        Text(verbatim: finalSummary)
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.inkSoft)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, .ui(8))
                            .padding(.vertical, .ui(6))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 6))
                    }
                    if needsVideoGuide {
                        WrapLayout(spacing: .ui(6)) {
                            Button(L10n.text("Записать видеогайд", "Record video guide")) {
                                Task { _ = await model.appendAndLaunchVideoGuideStep(forPlanID: id) }
                            }
                            .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
                            Button(L10n.text("Не нужен", "Not needed")) {
                                model.dismissPlanVideoGuide(planID: id)
                            }
                            .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                        }
                        .padding(.horizontal, .ui(8))
                        .padding(.vertical, .ui(2))
                    }
                    if !deliverables.isEmpty {
                        PlanDeliverablesStrip(deliverables: deliverables, projectPath: projectPath, onDismiss: { model.dismissPlanDeliverables(planID: id) })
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
struct OverviewStateIcon: View {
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
                            waiting: model.needsYouCount) { model.openAttention(tab: .home) }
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
