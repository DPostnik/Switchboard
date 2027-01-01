import AppCore
import AppTranscript
import SwiftUI

// MARK: Tiles

/// The start of the Overview page or of a project's page: a tile for each category with something in it. What needs the user comes first.
struct OverviewHomeTiles: View {
    @ObservedObject private var model: WorkspaceModel
    @ObservedObject private var grooming: AutonomyBacklogGroomingRuntime
    @ObservedObject private var executor: AutonomyBacklogExecutor
    @ObservedObject private var backlog: BacklogStore
    private let projectID: UUID?
    @State private var reviewing = false

    init(model: WorkspaceModel, projectID: UUID? = nil) {
        self.model = model; backlog = model.backlogStore; grooming = model.autonomyBacklogGrooming; executor = model.autonomyBacklogExecutor; self.projectID = projectID
    }

    var body: some View {
        // What is done leaves by the clock.
        TimelineView(.everyMinute) { _ in
            let categories = model.overviewCategories(projectID: projectID), waiting = categories.shown(needsUser: true), quiet = categories.shown(needsUser: false)
            let backlogCards = backlog.cards.filter { projectID == nil || $0.projectID == projectID }
            VStack(alignment: .leading, spacing: .ui(20)) {
                if waiting.isEmpty { calm } else {
                    OverviewTileGrid(minimum: 220) { ForEach(waiting, id: \.self) { tile($0, categories) } }
                }
                if !quiet.isEmpty || !backlogCards.isEmpty {
                    VStack(alignment: .leading, spacing: .ui(8)) {
                        OverviewPageHeader(title: L10n.text("Сейчас", "Now"))
                        OverviewTileGrid(minimum: 180) {
                            ForEach(quiet, id: \.self) { tile($0, categories) }
                            if !backlogCards.isEmpty { backlogTile(backlogCards) }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $reviewing) { AutonomyDecisionsModalView(model: model, grooming: grooming, intake: model.autonomyIntake, projectID: projectID).appSheetSurface() }
        .onAppear { if !executor.runs.isEmpty { executor.reconcile() } }
    }

    private func tile(_ category: OverviewCategory, _ categories: OverviewCategories) -> some View {
        let subtitle = category == .decisions ? AutonomyDecisionsView.triggerSubtitle(backlog: categories.backlogDecisions, incidents: categories.incidentDecisions)
            : projectID == nil ? OverviewCategories.breakdown(categories.shares(category)) { model.overviewProjectName($0) } : ""
        return OverviewCategoryTile(count: categories.count(category), title: category.title(), subtitle: subtitle, muted: !category.needsUser,
                                    help: category == .decisions ? AutonomyDecisionsView.triggerTitle(categories.count(category)) : nil) {
            if category == .decisions { reviewing = true } else { model.attentionState.overviewTab = .category(category) }
        }
    }

    private func backlogTile(_ cards: [BacklogCard]) -> some View {
        let decisions = cards.count { $0.effectiveStatus == .needsDecision }
        return OverviewCategoryTile(count: BacklogCardsFilter().apply(cards).count, title: L10n.text("Бэклог", "Backlog"),
                                    subtitle: decisions > 0 ? L10n.text("ждут решения: \(decisions)", "need a decision: \(decisions)") : "", muted: true,
                                    help: L10n.text("Открытые задачи бэклога, кроме отложенных", "Open backlog items, without deferred ones")) {
            model.attentionState.overviewTab = .backlog
        }
    }

    private var calm: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            HStack(spacing: .ui(8)) {
                Image(systemName: "checkmark.seal").accessibilityHidden(true)
                Text(L10n.text("Сейчас ничего не ждёт тебя", "Nothing needs you right now"))
            }.font(.ui(.body)).foregroundStyle(AppPalette.muted)
            if !model.notificationsAllowed { OverviewEnableNotifications(model: model) }
        }
    }
}

private extension WorkspaceModel {
    func overviewProjectName(_ id: UUID?) -> String { id.flatMap(project)?.name ?? L10n.text("Другое", "Other") }
}

private struct OverviewTileGrid<Content: View>: View {
    let minimum: CGFloat
    @ViewBuilder let content: Content
    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: .ui(minimum)), spacing: .ui(10), alignment: .top)], alignment: .leading, spacing: .ui(10)) { content }
    }
}

private struct OverviewCategoryTile: View {
    let count: Int
    let title: String
    let subtitle: String
    var muted = false
    var help: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: .ui(2)) {
                Text(verbatim: "\(count)").font(.ui(size: muted ? 20 : 30, weight: .semibold)).monospacedDigit().foregroundStyle(muted ? AppPalette.inkSoft : AppPalette.ink)
                Text(verbatim: title).font(.ui(muted ? .callout : .body).weight(.semibold)).foregroundStyle(muted ? AppPalette.muted : AppPalette.ink).lineLimit(1)
                if !subtitle.isEmpty {
                    Text(verbatim: subtitle).font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.muted).lineLimit(1).truncationMode(.tail)
                }
            }.accessibilityElement(children: .combine)
        }
        .buttonStyle(OverviewCardStyle()).help([help ?? title, subtitle].filter { !$0.isEmpty }.joined(separator: "\n"))
    }
}

private struct OverviewEnableNotifications: View {
    @ObservedObject var model: WorkspaceModel
    var body: some View {
        HStack(spacing: 8) {
            Text(model.notificationStatus).font(.ui(.caption)).foregroundStyle(.secondary)
            Button(L10n.text("Включить уведомления macOS", "Enable macOS notifications")) { Task { await model.enableNotifications() } }
                .buttonStyle(AppButtonStyle(kind: .text, compact: true))
        }
    }
}

// MARK: Category page

/// Stays above the scrolling page: the way back to the tiles, and the category with its count.
struct OverviewCategoryHeader: View {
    @ObservedObject private var model: WorkspaceModel
    @ObservedObject private var grooming: AutonomyBacklogGroomingRuntime
    @ObservedObject private var executor: AutonomyBacklogExecutor
    private let category: OverviewCategory
    private let project: Project?

    init(model: WorkspaceModel, category: OverviewCategory, project: Project?) {
        self.model = model; grooming = model.autonomyBacklogGrooming; executor = model.autonomyBacklogExecutor
        self.category = category; self.project = project
    }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            OverviewBackHeader(model: model, title: "\(category.title()) · \(model.overviewCategories(projectID: project?.id).count(category))", project: project)
        }
    }
}

/// The way back to the tiles and the name of the page.
struct OverviewBackHeader: View {
    let model: WorkspaceModel
    let title: String
    let project: Project?

    var body: some View {
        let back = project?.name ?? L10n.text("Обзор", "Overview")
        HStack(spacing: .ui(10)) {
            Button { model.goBackInOverview() } label: {
                HStack(spacing: .ui(4)) {
                    Image(systemName: "chevron.left").font(.ui(size: 10, weight: .semibold)).accessibilityHidden(true)
                    Text(verbatim: back).lineLimit(1)
                }
            }
            .buttonStyle(AppButtonStyle(kind: .text, compact: true)).padding(.leading, .ui(-6))
            .accessibilityLabel(L10n.text("Назад: \(back)", "Back: \(back)"))
            Text(verbatim: title).font(.ui(.title3).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.ink).lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: OverviewView.contentWidth, alignment: .leading).padding(.horizontal, .ui(24)).padding(.top, .ui(10))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The items of one category, of all projects or one: at most `OverviewCategoryLayout.pageLimit` cards. More of them are reviewed one by one.
struct OverviewCategoryPage: View {
    @ObservedObject private var model: WorkspaceModel
    @ObservedObject private var grooming: AutonomyBacklogGroomingRuntime
    @ObservedObject private var executor: AutonomyBacklogExecutor
    private let category: OverviewCategory
    private let projectID: UUID?
    @State private var mergingAll = false
    @State private var mergeAllError: String?
    @State private var reviewing = false
    @State private var pageIndex = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(model: WorkspaceModel, category: OverviewCategory, projectID: UUID?) {
        self.model = model; grooming = model.autonomyBacklogGrooming; executor = model.autonomyBacklogExecutor
        self.category = category; self.projectID = projectID
    }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let categories = model.overviewCategories(projectID: projectID), items = categories.items(category)
            VStack(alignment: .leading, spacing: .ui(12)) {
                if categories.count(category) == 0 {
                    Text(L10n.text("Здесь пусто.", "Nothing here.")).font(.ui(.callout)).foregroundStyle(AppPalette.muted)
                }
                if category == .notices { noticeActions(items) }
                if category == .merge { mergeAllAction(items) }
                if category == .working { projectTiles }
                switch category {
                case .decisions: if categories.count(category) > 0 { deckCard(categories.count(category)) }
                case .done: donePage(items)
                default:
                    if OverviewCategoryLayout.needsDeck(items.count) {
                        deckCard(items.count)
                        if projectID == nil { shares(OverviewCategories.shares(items.map(\.projectID))) }
                    } else { cards(items) }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }
        // Outside the condition above: the sheet stays while the items leave.
        .sheet(isPresented: $reviewing) {
            if category == .decisions { AutonomyDecisionsModalView(model: model, grooming: grooming, intake: model.autonomyIntake, projectID: projectID).appSheetSurface() }
            else { OverviewDeckSheet(model: model, category: category, projectID: projectID).appSheetSurface() }
        }
        .onAppear { if !executor.runs.isEmpty { executor.reconcile() } }
    }

    private func cards(_ items: [OverviewCategoryItem]) -> some View {
        ForEach(items) { item in
            OverviewCategoryRow(model: model, item: item, projectID: projectID).padding(.horizontal, .ui(14))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppPalette.border))
        }
    }

    private func deckCard(_ count: Int) -> some View {
        HStack(spacing: .ui(12)) {
            VStack(alignment: .leading, spacing: .ui(2)) {
                Text(L10n.text("Разобрать по одной · \(count)", "Review one by one · \(count)")).font(.ui(.body).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.ink)
                Text(L10n.text("Откроется окно с одной карточкой за раз.", "Opens a window with one card at a time.")).font(.ui(.caption)).foregroundStyle(AppPalette.muted)
            }.frame(maxWidth: .infinity, alignment: .leading).accessibilityElement(children: .combine)
            Button(L10n.text("Начать", "Start")) { reviewing = true }.buttonStyle(AppButtonStyle(kind: .primary)).fixedSize()
        }
        .padding(.ui(14)).background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 12))
    }

    /// Items of no project are only in the deck: they have no page of their own.
    @ViewBuilder private func shares(_ shares: [OverviewCategories.Share]) -> some View {
        if shares.count > 1 {
            OverviewTileGrid(minimum: 180) {
                ForEach(shares.filter { $0.projectID.flatMap(model.project) != nil }, id: \.projectID) { share in
                    OverviewCategoryTile(count: share.count, title: model.overviewProjectName(share.projectID), subtitle: "", muted: true) {
                        if let project = share.projectID { model.openOverviewProject(project, tab: .category(category)) }
                    }
                }
            }
        }
    }

    @ViewBuilder private var projectTiles: some View {
        let tiles = model.overviewTiles(model.overviewWaiting).filter { !$0.isQuiet && (projectID == nil || $0.id == projectID) }
        if !tiles.isEmpty {
            OverviewTileGrid(minimum: 270) {
                ForEach(tiles) { OverviewTileView(tile: $0, isExpanded: model.attentionState.expandedOverviewTileIDs.contains($0.id), model: model).equatable() }
            }
            .animation(AppMotion.standard(reduceMotion), value: model.attentionState.expandedOverviewTileIDs)
        }
    }

    @ViewBuilder private func donePage(_ items: [OverviewCategoryItem]) -> some View {
        let page = OverviewCategoryLayout.page(items, pageIndex)
        cards(page.items)
        if page.count > 1 {
            HStack(spacing: .ui(10)) {
                Button(L10n.text("Назад", "Previous")) { pageIndex = page.index - 1 }.buttonStyle(AppButtonStyle(compact: true)).disabled(page.index == 0)
                Text(L10n.text("\(page.index + 1) из \(page.count)", "\(page.index + 1) of \(page.count)")).font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.muted)
                Button(L10n.text("Дальше", "Next")) { pageIndex = page.index + 1 }.buttonStyle(AppButtonStyle(compact: true)).disabled(page.index == page.count - 1)
            }
        }
    }

    /// Delivers, one after another, every ready branch whose own button asks nothing first (Daniil, 2026-12-28).
    @ViewBuilder private func mergeAllAction(_ items: [OverviewCategoryItem]) -> some View {
        let branches = items.compactMap { item -> AutonomyBacklogExecutor.ReadyBranch? in if case .run(.ready(let branch)) = item { branch } else { nil } }
        let deliverable = AutonomyBacklogRunsView.batchDeliverable(branches, executor: executor)
        if deliverable.count > 1 || mergingAll || mergeAllError != nil {
            VStack(alignment: .leading, spacing: .ui(4)) {
                HStack(spacing: .ui(10)) {
                    Button(L10n.text("Влить все готовые (\(deliverable.count))", "Deliver all ready (\(deliverable.count))")) { mergeAll(deliverable) }
                        .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(mergingAll || deliverable.isEmpty).fixedSize()
                    if mergingAll { ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Выполняется", "In progress")) }
                    Text(L10n.text("Ветки, которым нужен твой ответ, остаются в списке.", "Branches that need your answer stay in the list."))
                        .font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize(horizontal: false, vertical: true)
                }
                if let mergeAllError {
                    Text(verbatim: mergeAllError).font(.ui(.caption)).foregroundStyle(AppPalette.problemInk).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func mergeAll(_ branches: [AutonomyBacklogExecutor.ReadyBranch]) {
        guard !mergingAll else { return }
        mergingAll = true; mergeAllError = nil
        Task {
            var failures: [String] = []
            for branch in branches {
                do { try await AutonomyBacklogRunsView.deliver(branch, confirmed: false, executor: executor) }
                catch { failures.append(branch.title + ": " + error.localizedDescription) }
            }
            mergeAllError = failures.isEmpty ? nil : failures.joined(separator: "\n")
            mergingAll = false
        }
    }

    /// "Clear" takes the notifications of every project.
    private func noticeActions(_ items: [OverviewCategoryItem]) -> some View {
        let hasNotices = items.contains { if case .waiting = $0 { true } else { false } }
        let unread = items.compactMap { item -> String? in
            switch item {
            case .unread(let entry): entry.id
            case .waiting(let entry): entry.item.chatID.flatMap(model.chat).flatMap { $0.hasUnreadResponse ? $0.id : nil }
            default: nil
            }
        }
        return WrapLayout(spacing: .ui(8)) {
            if hasNotices {
                Button(L10n.text("Очистить уведомления", "Clear notifications")) { model.clearAttentionNotices() }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
            }
            if !unread.isEmpty {
                Button(L10n.text("Прочитать все", "Mark all read")) { unread.forEach(model.markOverviewChatRead) }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
            }
            if !model.notificationsAllowed { OverviewEnableNotifications(model: model) }
        }.padding(.leading, .ui(-6))
    }
}

// MARK: Deck

/// The items of a category one at a time, in a stable order while they are settled and leave.
struct OverviewDeckSheet: View {
    @ObservedObject private var model: WorkspaceModel
    @ObservedObject private var grooming: AutonomyBacklogGroomingRuntime
    @ObservedObject private var executor: AutonomyBacklogExecutor
    private let category: OverviewCategory
    private let projectID: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var queue = AutonomyDecisionQueue()

    init(model: WorkspaceModel, category: OverviewCategory, projectID: UUID?) {
        self.model = model; grooming = model.autonomyBacklogGrooming; executor = model.autonomyBacklogExecutor
        self.category = category; self.projectID = projectID
    }

    var body: some View {
        let items = model.overviewCategories(projectID: projectID).items(category), live = items.map(\.id)
        let shown = queue.order.filter(live.contains), index = queue.currentID.flatMap(shown.firstIndex)
        VStack(spacing: 0) {
            HStack(spacing: .ui(12)) {
                Text(verbatim: category.title()).font(.ui(.title3).weight(.semibold)).foregroundStyle(AppPalette.ink).lineLimit(1).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if let index {
                    Text(L10n.text("\(index + 1) из \(shown.count)", "\(index + 1) of \(shown.count)")).font(.ui(.caption).weight(.medium)).monospacedDigit().foregroundStyle(AppPalette.muted)
                }
                Button { dismiss() } label: { Image(systemName: "xmark").font(.ui(.callout).weight(.semibold)).foregroundStyle(AppPalette.muted) }
                    .buttonStyle(AppButtonStyle(kind: .text, compact: true)).keyboardShortcut(.cancelAction)
                    .help(L10n.text("Закрыть", "Close")).accessibilityLabel(L10n.text("Закрыть", "Close"))
            }.padding(.leading, .ui(20)).padding(.trailing, .ui(12)).padding(.vertical, .ui(12))
            Divider()
            if let index, let item = items.first(where: { $0.id == queue.currentID }) {
                ScrollView {
                    OverviewCategoryRow(model: model, item: item, projectID: projectID)
                        .environment(\.overviewActionRowStacked, true)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, .ui(20)).padding(.vertical, .ui(8)).background(OverlayScrollers())
                }.id(item.id)
                Divider()
                HStack(spacing: .ui(8)) {
                    Button(L10n.text("Назад", "Previous")) { queue.step(-1, live: live) }.buttonStyle(AppButtonStyle(compact: true)).disabled(index == 0).help("←")
                    Spacer(minLength: 0)
                    Button(L10n.text("Дальше", "Next")) { queue.step(1, live: live) }.buttonStyle(AppButtonStyle(compact: true)).disabled(index == shown.count - 1).help("→")
                }
                .padding(.horizontal, .ui(20)).padding(.vertical, .ui(14))
                .background(OverviewDeckArrowKeys { queue.step($0, live: live) })
            } else {
                VStack(spacing: .ui(10)) {
                    Image(systemName: "checkmark.circle").font(.system(size: .ui(34))).foregroundStyle(AppPalette.positive).accessibilityHidden(true)
                    Text(L10n.text("Готово", "All done")).font(.ui(.title3).weight(.semibold)).foregroundStyle(AppPalette.ink)
                    Button(L10n.text("Закрыть", "Close")) { dismiss() }.buttonStyle(AppButtonStyle(kind: .primary)).keyboardShortcut(.defaultAction)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // A fixed width: the window of a sheet follows its content's ideal size, so a width that depends on the row would
        // resize the window while the row lays itself out again.
        .frame(width: .ui(680)).frame(minHeight: 340, idealHeight: 440, maxHeight: .infinity)
        .onChange(of: live, initial: true) { _, live in queue.update(live: live) }
        // A button of the item opened a chat or another page.
        .onChange(of: model.currentLocation) { dismiss() }
    }
}

/// ← and → without a modifier. As shortcuts of the buttons they would also take the keys from the form of a card.
private struct OverviewDeckArrowKeys: NSViewRepresentable {
    let step: (Int) -> Void

    final class MonitorView: NSView {
        var step: ((Int) -> Void)?
        /// Only the main thread changes it; `deinit` reads it when nobody else can.
        private nonisolated(unsafe) var monitor: Any?

        deinit { if let monitor { NSEvent.removeMonitor(monitor) } }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.attachedSheet == nil,
                      event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                      (window.firstResponder as? NSTextView)?.isEditable != true,
                      let offset = [123: -1, 124: 1][Int(event.keyCode)] else { return event }
                self.step?(offset)
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> MonitorView { MonitorView() }
    func updateNSView(_ view: MonitorView, context: Context) { view.step = step }
}

// MARK: Rows

/// The cloud backup cannot go on without the user.
private struct OverviewBackupAlertRow: View {
    let model: WorkspaceModel
    let code: BackupRemoteErrorCode
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: OverviewTag(title: L10n.text("Резервные копии", "Backups"), tone: .problem), caption: "Google Drive", chat: nil)
                Text(verbatim: code.text).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.text("Облачные копии не обновляются, пока проблема не решена.", "Cloud backups do not update until this is fixed."))
                    .font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Button(L10n.text("Открыть настройки копий", "Open backup settings")) {
                model.pendingSettingsTarget = AppSettingsTarget(tab: .advanced, advancedPanel: .system, anchor: "advanced.backups")
                openSettings()
            }
            .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
        }
        .accessibilityLabel(code.text)
    }
}

private struct OverviewColdRestoreAlertRow: View {
    let model: WorkspaceModel
    let chatID: String, title: String, code: ColdSessionErrorCode
    /// Nil on the project's own page.
    let projectName: String?

    var body: some View {
        OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: OverviewTag(title: L10n.text("Сессия чата", "Chat session"), tone: .problem),
                                  caption: [projectName, title].compactMap(\.self).joined(separator: " · "), chat: nil)
                Text(verbatim: code.text).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(L10n.text("Сообщения чата ждут, пока сессия не вернётся из Google Drive.", "The chat's messages wait until its session is back from Google Drive."))
                    .font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
        } buttons: {
            Button(L10n.text("Повторить", "Retry")) { Task { await model.retryColdRestore(chatID: chatID) } }
                .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
        }
        .accessibilityLabel(title + ". " + code.text)
    }
}

/// One item on a card or in the deck, with everything the user can do about it.
struct OverviewCategoryRow: View {
    @ObservedObject var model: WorkspaceModel
    let item: OverviewCategoryItem
    /// Nil on the common page, where a row names its project.
    let projectID: UUID?
    /// The publication of checked changes that this row started, and what became of it.
    @State private var isPublishing = false
    @State private var publishOutcome: String?

    var body: some View {
        switch item {
        case .waiting(let entry): waitingRow(entry)
        case .unread(let chat): readRow(chat).padding(.vertical, .ui(6))
        case .run(let run): AutonomyBacklogRunsView(model: model, executor: model.autonomyBacklogExecutor, item: run, projectID: projectID)
        case .duplicate(let warning): AutonomyDuplicateTitleRow(warning: warning)
        case .autoReady(let entry): AutonomyAutoReadyRow(model: model, executor: model.autonomyBacklogExecutor, entry: entry)
        case .done(let entry): doneRow(entry, now: Date()).padding(.vertical, .ui(6))
        case .event(let event): settledEventRow(event).padding(.vertical, .ui(6))
        case .backupAlert(let code): OverviewBackupAlertRow(model: model, code: code)
        case .coldRestoreAlert(let chatID, let project, let title, let code):
            OverviewColdRestoreAlertRow(model: model, chatID: chatID, title: title, code: code, projectName: projectID == nil ? model.project(project)?.name : nil)
        }
    }

    @ViewBuilder private func waitingRow(_ entry: OverviewWaitingGroup.Entry) -> some View {
        switch entry.item {
        case .card(let card):
            ProjectOverviewCardRow(model: model, card: card, project: entry.project, projectName: projectID == nil ? entry.project.flatMap(model.project)?.name : nil)
        case .browser(let item): BrowserAssistRow(model: model, item: item)
        case .chat(let chat, let waiting): OverviewQuestionRow(model: model, chat: chat, waiting: waiting, showsProjectName: projectID == nil)
        case .pullRequest(let alert): PullRequestAlertRow(model: model, alert: alert)
        case .important(let item): importantRow(item)
        case .autonomyEvent(let event): autonomyEventRow(event)
        case .notice(let notice): noticeRow(notice)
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
                if chat.hasUnreadResponse {
                    Button(L10n.text("Прочитано", "Mark read")) { model.markOverviewChatRead(chat.id) }.buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                }
            }
        }
        .accessibilityLabel(notice.title)
        .overviewChatMenu(chat)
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
    private func autonomyEventRow(_ event: OverviewAutonomyEvent) -> some View {
        let chat = event.chatID.flatMap(model.chat)
        let deliverables = model.handoffPlanDeliverables(forPlanID: event.planID)
        let projectPath = event.projectID.flatMap(model.project)?.path
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: event.tag, caption: event.caption(project: projectID == nil ? event.projectID.flatMap(model.project)?.name : nil), chat: chat)
                Text(verbatim: event.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = event.detail, !detail.isEmpty {
                    Text(verbatim: detail).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled).lineLimit(4)
                        .frame(maxWidth: .ui(680), alignment: .leading).fixedSize(horizontal: false, vertical: true).help(Text(verbatim: detail))
                }
                if let publishOutcome {
                    Text(verbatim: publishOutcome).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft).lineLimit(2).help(publishOutcome)
                }
                if let planID = event.planID, model.handoffPlanNeedsVideoGuide(forPlanID: planID) {
                WrapLayout(spacing: .ui(6)) {
                    Button(L10n.text("Записать видеогайд", "Record video guide")) {
                        Task { _ = await model.appendAndLaunchVideoGuideStep(forPlanID: planID) }
                    }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
                    Button(L10n.text("Не нужен", "Not needed")) {
                        model.dismissPlanVideoGuide(planID: planID)
                    }
                    .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                }
                .padding(.leading, .ui(8))
                .padding(.bottom, .ui(4))
            }
            if !deliverables.isEmpty {
                    PlanDeliverablesStrip(deliverables: deliverables, projectPath: projectPath)
                        .padding(.top, .ui(2))
                }
            }
        } buttons: {
            if model.batchReleases.awaitsManualLive(event) {
                // The digest of the drawn row, so a batch that took its place is refused.
                let digest = model.batchReleases.manualLiveConfirmDigest()
                publishButton {
                    guard let digest else { return ReleasePoolText.outcome(BatchReleaseCoordinator.ManualLiveConfirmResult.unavailable) }
                    return ReleasePoolText.outcome(await model.batchReleases.confirmManualLive(expectedDigest: digest))
                }
            } else if let info = model.batchReleases.unpublishedActionInfo(for: event) {
                publishButton { ReleasePoolText.outcome(await model.batchReleases.publishUnpublished(info)) }
                Button(L10n.text("Решено", "Resolved")) { model.resolveAutonomyOverviewEvent(event) }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize().disabled(isPublishing)
            } else {
                Button(event.kind == .deliverables ? L10n.text("Готово", "Done") : L10n.text("Решено", "Resolved")) { model.resolveAutonomyOverviewEvent(event) }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
            }
            if let planID = event.planID, model.handoffPlanNeedsVideoGuide(forPlanID: planID) {
                Button(L10n.text("Записать видеогайд", "Record video guide")) {
                    Task { _ = await model.appendAndLaunchVideoGuideStep(forPlanID: planID) }
                }
                .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            }
            if let chat {
                Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            }
        }
        .accessibilityLabel(event.title)
        .overviewChatMenu(chat)
    }

    private func publishButton(_ action: @escaping () async -> String) -> some View {
        Button(ReleasePoolText.publishChecked) {
            guard !isPublishing else { return }
            isPublishing = true; publishOutcome = nil
            Task { publishOutcome = await action(); isPublishing = false }
        }
        .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize().disabled(isPublishing)
    }

    private func meta(_ item: AttentionItem) -> String {
        var parts = [item.jobName, L10n.text("впервые ", "first ") + item.created.formatted(date: .abbreviated, time: .shortened)]
        if item.occurrences > 1 {
            parts.append(L10n.text("повторялось: \(item.occurrences), последний раз ", "seen \(item.occurrences) times, last ")
                         + item.lastSeen.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }

    /// What the user settled within the last hour.
    @ViewBuilder private func doneRow(_ entry: OverviewDoneEntry, now: Date) -> some View {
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

    /// What the app did or could not do, and nobody has to act on any more.
    @ViewBuilder private func settledEventRow(_ event: OverviewAutonomyEvent) -> some View {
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
            if let planID = event.planID, model.handoffPlanNeedsVideoGuide(forPlanID: planID) {
                WrapLayout(spacing: .ui(6)) {
                    Button(L10n.text("Записать видеогайд", "Record video guide")) {
                        Task { _ = await model.appendAndLaunchVideoGuideStep(forPlanID: planID) }
                    }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
                    Button(L10n.text("Не нужен", "Not needed")) {
                        model.dismissPlanVideoGuide(planID: planID)
                    }
                    .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                }
                .padding(.leading, .ui(8))
                .padding(.bottom, .ui(4))
            }
            if !deliverables.isEmpty {
                PlanDeliverablesStrip(
                    deliverables: deliverables,
                    projectPath: projectPath,
                    compact: true,
                    onDismiss: event.kind == .deliverables ? { model.dismissDeliverablesEvents([event]) } : nil
                )
                    .padding(.leading, .ui(8))
                    .padding(.bottom, .ui(4))
            } else if event.kind == .deliverables {
                Button(L10n.text("Скрыть", "Dismiss")) { model.dismissDeliverablesEvents([event]) }
                    .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                    .padding(.leading, .ui(8))
                    .padding(.bottom, .ui(4))
            }
        }
    }
}
