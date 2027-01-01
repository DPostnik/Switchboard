import AppCore
import AppTranscript
import SwiftUI

/// The Backlog page of Overview: every open item of all projects, or of the project it was opened from, as cards with filters.
/// `OverviewView` scrolls it and gives each project's page its own identity, so the filters start anew there.
struct BacklogCardsView: View {
    @ObservedObject private var model: WorkspaceModel
    @ObservedObject private var store: BacklogStore
    @State private var filter: BacklogCardsFilter
    @State private var pageIndex = 0
    /// By the card's ID.
    @State private var errors: [String: String] = [:]

    init(model: WorkspaceModel, projectID: UUID?) {
        self.model = model; store = model.backlogStore
        var filter = BacklogCardsFilter()
        filter.projectID = projectID
        _filter = State(initialValue: filter)
    }

    var body: some View {
        let cards = filter.apply(store.cards), size = RemoteBacklogCardsPage.pageSize
        let pageCount = max(1, (cards.count + size - 1) / size), page = min(pageIndex, pageCount - 1)
        VStack(alignment: .leading, spacing: .ui(12)) {
            AppSearchField(prompt: L10n.text("Поиск по задачам", "Search items"), text: $filter.query, clearable: true)
            filters
            Text(L10n.text("Найдено: \(cards.count)", "Found: \(cards.count)")).font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.muted)
            if cards.isEmpty {
                Text(store.cards.isEmpty ? L10n.text("В бэклоге нет открытых задач.", "The backlog has no open items.")
                    : L10n.text("Под эти фильтры ничего не подходит.", "Nothing matches these filters."))
                    .font(.ui(.callout)).foregroundStyle(AppPalette.muted)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: .ui(300)), spacing: .ui(10), alignment: .top)], alignment: .leading, spacing: .ui(10)) {
                ForEach(cards.dropFirst(page * size).prefix(size), id: \.key) { card in
                    BacklogCardTile(card: card, isBusy: store.acting.contains(card.item.itemKey), error: errors[card.key]) { act($0, on: card) }
                }
            }
            if pageCount > 1 {
                HStack(spacing: .ui(10)) {
                    Button(L10n.text("Назад", "Previous")) { pageIndex = page - 1 }.buttonStyle(AppButtonStyle(compact: true)).disabled(page == 0)
                    Text(L10n.text("\(page + 1) из \(pageCount)", "\(page + 1) of \(pageCount)")).font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.muted)
                    Button(L10n.text("Дальше", "Next")) { pageIndex = page + 1 }.buttonStyle(AppButtonStyle(compact: true)).disabled(page == pageCount - 1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: filter) { pageIndex = 0 }
    }

    private var filters: some View {
        let listed = Set(store.cards.map(\.projectID)).union([filter.projectID].compactMap(\.self))
        let projects = model.state.projects.filter { !$0.isRemoved && listed.contains($0.id) }
        return WrapLayout(spacing: .ui(8)) {
            AppSelect(title: L10n.text("Статус", "Status"), selection: $filter.status, options: options(Self.title), showsTitle: true)
            AppSelect(title: L10n.text("Проект", "Project"), selection: $filter.projectID,
                      options: [AppSelectOption(value: nil, title: L10n.text("Все", "All"))] + projects.map { AppSelectOption(value: $0.id, title: $0.name) }, showsTitle: true)
            AppSelect(title: L10n.text("Зона", "Zone"), selection: $filter.zone, options: options { $0 == .all ? Self.allTitle : BacklogCardTile.zoneTitle($0.rawValue) }, showsTitle: true)
            AppSelect(title: L10n.text("Объём", "Effort"), selection: $filter.effort,
                      options: options { $0 == .all ? Self.allTitle : AutonomyDecisionsView.effortTitle($0.rawValue) }, showsTitle: true)
            AppSelect(title: L10n.text("Источник", "Origin"), selection: $filter.origin,
                      options: options { $0 == .all ? Self.allTitle : BacklogCardTile.originTitle(isHub: $0 == .hub) }, showsTitle: true)
            AppSelect(title: L10n.text("Порядок", "Sort"), selection: $filter.sort, options: options(Self.title), showsTitle: true)
        }
    }

    private func options<Value: CaseIterable & Hashable>(_ title: (Value) -> String) -> [AppSelectOption<Value>] {
        Value.allCases.map { AppSelectOption(value: $0, title: title($0)) }
    }
    private static var allTitle: String { L10n.text("Все", "All") }
    private static func title(_ status: BacklogCardsFilter.Status) -> String {
        switch status {
        case .active: L10n.text("Без отложенных", "Not deferred")
        case .all: allTitle
        case .untagged: BacklogCardTile.statusTitle(nil)
        case .raw, .needsDecision, .waitingExternal, .ready, .deferred: BacklogCardTile.statusTitle(AutonomyBacklogStatus(rawValue: status.rawValue))
        }
    }
    private static func title(_ sort: BacklogCardsFilter.Sort) -> String {
        switch sort {
        case .priority: L10n.text("По важности", "Priority")
        case .addedDesc: L10n.text("Сначала новые", "Newest first")
        case .file: L10n.text("Как в файле", "As in the file")
        }
    }

    private func act(_ action: RemoteBacklogCardEntry.Action, on card: BacklogCard) {
        errors[card.key] = nil
        Task {
            do {
                try await model.performBacklogCardAction(projectID: card.projectID, cardID: card.id, contentHash: card.item.contentHash, action)
                if action == .askCoordinator { model.coordinator.open() }
            } catch {
                errors[card.key] = error.localizedDescription
            }
        }
    }
}

private extension BacklogCard {
    /// `id` is unique only in its project.
    var key: String { projectID.uuidString + id }
}

private struct BacklogCardTile: View {
    let card: BacklogCard
    let isBusy: Bool
    let error: String?
    let act: (RemoteBacklogCardEntry.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            WrapLayout(spacing: .ui(6)) {
                OverviewTag(title: Self.statusTitle(card.effectiveStatus), tone: card.effectiveStatus == .needsDecision ? .attention : .neutral)
                if card.pendingInbox {
                    OverviewTag(title: L10n.text("Ждёт хаб", "Waits for the hub"))
                        .help(L10n.text("Изменение лежит во входящих хаба и ещё не применено.", "The change lies in the hub inbox and is not applied yet."))
                }
            }
            Text(verbatim: card.item.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).lineLimit(3).textSelection(.enabled).help(card.item.title)
            Text(verbatim: [card.projectName, card.item.section, card.item.file].compactMap(\.self).joined(separator: " · "))
                .font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(1).truncationMode(.middle)
            if let summary = card.summary, !summary.isEmpty {
                Text(verbatim: summary).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).lineLimit(4).textSelection(.enabled)
            }
            WrapLayout(spacing: .ui(6)) { ForEach(chips, id: \.self) { OverviewChip(text: $0) } }
            if card.needsAnswer, card.effectiveStatus != .ready {
                Text(L10n.text("У задачи есть вопросы: ответь на них в «Решениях», чтобы одобрить её.", "The item has questions: answer them in Decisions to approve it."))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let error {
                Text(verbatim: error).font(.ui(.caption)).foregroundStyle(AppPalette.problemInk).fixedSize(horizontal: false, vertical: true)
            }
            WrapLayout(spacing: .ui(6)) {
                ForEach(card.actions, id: \.self) { action in
                    Button(Self.title(action)) { act(action) }.buttonStyle(AppButtonStyle(kind: action == .approveReady ? .primary : .text, compact: true))
                }
                if isBusy { ProgressView().controlSize(.small).accessibilityLabel(L10n.text("Выполняется", "In progress")) }
            }.disabled(isBusy)
        }
        .padding(.ui(14)).frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppPalette.border))
        .accessibilityElement(children: .contain).accessibilityLabel(Text(verbatim: card.item.title))
    }

    private var chips: [String] {
        let phase = card.executionPhase.map { code in
            AutonomyBacklogExecutionState(rawValue: code).map { AutonomyBacklogRunsView.stateTitle($0) } ?? L10n.text("В пуле выпуска", "In the release pool")
        }
        return [card.zoneCode.map(Self.zoneTitle), card.effortCode.map { AutonomyDecisionsView.effortTitle($0) }, Self.originTitle(isHub: card.isHub), card.added, phase].compactMap(\.self)
    }

    static func statusTitle(_ status: AutonomyBacklogStatus?) -> String {
        switch status {
        case .raw: L10n.text("Не разобрано", "Raw")
        case .needsDecision: L10n.text("Нужно решение", "Needs a decision")
        case .waitingExternal: L10n.text("Ждёт других", "Waiting external")
        case .ready: L10n.text("Одобрено", "Ready")
        case .deferred: L10n.text("Отложено", "Deferred")
        case nil: L10n.text("Без статуса", "No status")
        }
    }
    static func zoneTitle(_ code: String) -> String {
        switch AutonomyPathZone(rawValue: code) {
        case .green: L10n.text("Зелёная зона", "Green zone")
        case .yellow: L10n.text("Жёлтая зона", "Yellow zone")
        case .red: L10n.text("Красная зона", "Red zone")
        case nil: code
        }
    }
    static func originTitle(isHub: Bool) -> String { isHub ? L10n.text("Хаб", "Hub") : L10n.text("Файл проекта", "Project file") }
    private static func title(_ action: RemoteBacklogCardEntry.Action) -> String {
        switch action {
        case .approveReady: L10n.text("Одобрить", "Approve")
        case .defer: L10n.text("Отложить", "Defer")
        case .waitingExternal: L10n.text("Ждёт других", "Waiting external")
        case .closeDuplicate: L10n.text("Закрыть как дубль", "Close as duplicate")
        case .askCoordinator: L10n.text("Спросить координатора", "Ask the coordinator")
        }
    }
}
