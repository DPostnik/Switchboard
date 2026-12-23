import ContextTranscript
import SwiftUI
import ContextCore

struct ArchiveView: View {
    @ObservedObject var model: DeskModel
    @State private var search = ""
    @State private var summary: ArchiveSummaryRecord?
    @State private var confirmingSummaryCancellation = false
    @State private var showingSettings = false
    /// Narrows the list and the search to one project; nil shows every project.
    @State private var projectFilter: UUID?
    /// When true, shows only chats archived automatically by the hourly pass, newest first.
    @State private var autoArchivedOnly = false
    /// Chats whose messages match the search, with a snippet, from the local chat index, and the search they answer.
    @State private var textMatches: (query: String, matches: [String: String]) = ("", [:])
    @State private var matchesRevision = 0
    @State private var cache = ListingCache()
    /// Position of the first chat the list holds; the window of `windowSize` chats moves while scrolling (`page`).
    @State private var windowStart = 0
    /// Set while the window moves and the list scrolls back to the row it showed, so the edge rows do not move it again.
    @State private var shifting = false

    /// Everything the list needs, computed once per render: the archive can hold hundreds of chats,
    /// and the body reruns on every model change.
    struct Listing {
        var chats: [Chat] = []
        /// Active chats matching the search, so a chat that was never archived is still found.
        var active: [Chat] = []
        var projects: [UUID: Project] = [:]
        /// Message snippets of chats found by their text rather than their title or project.
        var snippets: [String: String] = [:]
        /// Archived chats per project, independent of the search.
        var counts: [UUID: Int] = [:]
        var total = 0
        var autoArchivedCount = 0
        /// Archived chats without a summary, across the whole archive.
        var missing = 0
        var shownMissing = false
        var canSummarizeShown = false
    }

    nonisolated static func listing(_ state: SavedState, project filter: UUID?, autoArchivedOnly: Bool = false, search: String, textMatches: [String: String] = [:]) -> Listing {
        var result = Listing()
        // One pass over the chats instead of one per project; positions, so no chat is copied before it matches.
        var archivedByProject: [UUID: [Int]] = [:], activeByProject: [UUID: [Int]] = [:]
        for (position, chat) in state.chats.enumerated() {
            if chat.isArchived {
                archivedByProject[chat.projectID, default: []].append(position)
                if chat.isAutoArchived { result.autoArchivedCount += 1 }
            }
            else if !search.isEmpty, filter == nil || filter == chat.projectID, !chat.isScheduledRecord, chat.chatSearch != true {
                activeByProject[chat.projectID, default: []].append(position)
            }
        }
        for project in state.projects {
            result.projects[project.id] = project
            let archived = archivedByProject[project.id] ?? []
            result.counts[project.id] = archived.count
            result.total += archived.count
            guard filter == nil || filter == project.id else { continue }
            let projectMatches = search.isEmpty || project.name.localizedCaseInsensitiveContains(search)
                || project.path.localizedCaseInsensitiveContains(search)
            func matching(_ positions: [Int], autoOnly: Bool = false) -> [Chat] {
                positions.compactMap { position in
                    let chat = state.chats[position]
                    if autoOnly && !chat.isAutoArchived { return nil }
                    if projectMatches || chat.title.localizedCaseInsensitiveContains(search) { return chat }
                    guard let snippet = textMatches[chat.id] else { return nil }
                    result.snippets[chat.id] = snippet
                    return chat
                }.sorted(by: sidebarOrder)
            }
            result.chats += matching(archived, autoOnly: autoArchivedOnly)
            if !search.isEmpty && !autoArchivedOnly { result.active += matching(activeByProject[project.id] ?? []) }
        }
        if autoArchivedOnly {
            result.chats.sort { a, b in
                let da = a.autoArchivedAt ?? a.updated, db = b.autoArchivedAt ?? b.updated
                return da == db ? a.id < b.id : da > db
            }
        }
        return result
    }

    /// `SavedState.orderedChats`' order: saved sidebar positions, new chats above them, otherwise newest first.
    nonisolated static func sidebarOrder(_ a: Chat, _ b: Chat) -> Bool {
        switch (a.sidebarOrder, b.sidebarOrder) {
        case let (x?, y?) where x != y: return x < y
        case (nil, _?): return true
        case (_?, nil): return false
        default: return a.updated == b.updated ? a.id < b.id : a.updated > b.updated
        }
    }

    /// The last listing and what it was built from; a class, so reusing it during a body run changes no view state.
    private final class ListingCache {
        struct Key: Equatable { let state: Int; let filter: UUID?; let autoArchivedOnly: Bool; let search: String; let matches: Int }
        var key: Key?
        var listing = Listing()
    }

    private func makeListing() -> Listing {
        // Model publications that leave the chats alone (streaming in another chat) reuse the last listing.
        let key = ListingCache.Key(state: model.state.listingFingerprint, filter: projectFilter, autoArchivedOnly: autoArchivedOnly, search: search, matches: matchesRevision)
        if cache.key != key {
            cache.key = key
            cache.listing = Self.listing(model.state, project: projectFilter, autoArchivedOnly: autoArchivedOnly, search: search,
                                         textMatches: search.isEmpty || textMatches.query != search ? [:] : textMatches.matches)
        }
        var result = cache.listing
        // The same chats `queueMissingArchiveSummaries` queues: every archived one, not just the search results.
        result.missing = model.state.chats.count(where: { $0.isArchived && model.supportsSummaries($0) && model.archiveSummaries[$0.id] == nil })
        for chat in result.chats where model.archiveSummaries[chat.id] == nil {
            result.shownMissing = true
            if model.canGenerateSummary(chat) { result.canSummarizeShown = true; break }
        }
        return result
    }

    private static let contentMaxWidth: CGFloat = 920

    var body: some View {
        let viewingChat = model.archiveViewingChat && model.selectedChatIsArchived
        VStack(spacing: 0) {
            if viewingChat {
                chatTopBar
                DeskPalette.border.frame(height: 1)
                ChatView(model: model)
            } else {
                // Built only for the list: while an archived chat is open, the body reruns on every streamed event.
                let listing = makeListing()
                listTopBar(listing)
                DeskPalette.border.frame(height: 1)
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                if listing.chats.isEmpty && listing.active.isEmpty {
                                    EmptyState(icon: "archivebox", title: search.isEmpty ? L10n.text("Архив пуст", "Archive is empty") : L10n.text("Ничего не найдено", "No results"),
                                               text: search.isEmpty ? L10n.text("Архивные чаты всех проектов появятся здесь.", "Archived chats from all projects will appear here.") : L10n.text("Попробуй другие слова или «Найти с агентом»: он учитывает синонимы и даты.", "Try other words or \"Find with agent\": it understands synonyms and dates."))
                                        .padding(.vertical, .ui(48))
                                } else {
                                    let page = Self.page(listing, start: windowStart, size: Self.windowSize, searching: !search.isEmpty)
                                    // `LazyVStack` materializes only visible rows, and it never holds more than `windowSize` chats:
                                    // reaching an edge moves the window by `windowStep` and scrolls back to the row that was at that edge.
                                    if page.hasBefore {
                                        edgeRow { moveWindow(to: page.start - Self.windowStep, anchor: page.entries.first?.id, edge: .top, proxy) }
                                    }
                                    ForEach(page.entries) { entry in
                                        entryView(entry, listing)
                                            .frame(maxWidth: Self.contentMaxWidth, alignment: .leading)
                                            .padding(.horizontal, .ui(20))
                                            .padding(.vertical, .ui(4))
                                            .frame(maxWidth: .infinity)
                                    }
                                    if page.hasAfter {
                                        edgeRow { moveWindow(to: page.start + Self.windowStep, anchor: page.entries.last?.id, edge: .bottom, proxy) }
                                    }
                                }
                            } header: {
                                // Kept inside the same ScrollView as the rows so the search field, project chips,
                                // and chat cards share the exact same horizontal bounds regardless of scrollbar width.
                                VStack(alignment: .leading, spacing: 0) {
                                    HStack(spacing: .ui(8)) {
                                        DeskSearchField(
                                            prompt: projectFilter.flatMap { listing.projects[$0] }.map { L10n.text("Найти чат в проекте \($0.name)", "Find a chat in \($0.name)") }
                                                ?? L10n.text("Найти чат или проект", "Find a chat or project"),
                                            text: $search,
                                            clearable: true
                                        )
                                        if !search.trimmingCharacters(in: .whitespaces).isEmpty {
                                            Button {
                                                Task { await model.startChatSearch(query: search, projectID: projectFilter) }
                                            } label: {
                                                Label(L10n.text("Найти с агентом", "Find with agent"), systemImage: "sparkle.magnifyingglass")
                                            }.buttonStyle(DeskButtonStyle(kind: .wash, compact: true)).disabled(!model.canStartChatSearch)
                                                .help(model.canStartChatSearch
                                                      ? L10n.text("Открыть чат Claude, который ищет по смыслу, синонимам и датам. Использует модель и лимиты аккаунта Claude.",
                                                                  "Open a Claude chat that searches by meaning, synonyms and dates. Uses the model and your Claude allowance.")
                                                      : L10n.text("Подключи Claude, чтобы искать с агентом.", "Connect Claude to search with an agent."))
                                        }
                                    }
                                    .padding(.top, .ui(14))
                                    .padding(.bottom, listing.total > 0 ? .ui(2) : .ui(10))
                                    .task(id: search) {
                                        // Debounced: the index query runs after typing pauses.
                                        let query = search
                                        guard !query.isEmpty else { textMatches = ("", [:]); matchesRevision &+= 1; return }
                                        do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                                        let matches = await model.chatTextMatches(query)
                                        // A newer search replaced this one while it ran: its matches would show under other text.
                                        guard !Task.isCancelled, query == search else { return }
                                        textMatches = (query, matches); matchesRevision &+= 1
                                    }
                                    if listing.total > 0 {
                                        projectChips(listing)
                                    }
                                }
                                .frame(maxWidth: Self.contentMaxWidth)
                                .padding(.horizontal, .ui(20))
                                .frame(maxWidth: .infinity)
                                .background(DeskPalette.canvas)
                            }
                        }
                        .padding(.bottom, .ui(12))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(DeskPalette.canvas)
        // A new search or project starts from the first page again.
        .onChange(of: search) { windowStart = 0 }
        .onChange(of: projectFilter) { windowStart = 0 }
        .onChange(of: autoArchivedOnly) { windowStart = 0 }
        .sheet(item: $summary) { record in
            ArchiveSummaryDetail(record: record) {
                summary = nil
                if let chat = model.state.chats.first(where: { $0.id == record.threadID }) {
                    Task { await model.openChat(chat) }
                }
            }
        }
    }

    private var chatTopBar: some View {
        HStack(spacing: .ui(10)) {
            Button {
                model.archiveViewingChat = false
            } label: {
                Label(L10n.text("К архиву", "Back to archive"), systemImage: "chevron.left")
            }.buttonStyle(DeskButtonStyle(compact: true))
            if let chat = model.selectedChat {
                Text(chat.title)
                    .font(.ui(.headline))
                    .foregroundStyle(DeskPalette.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Label(L10n.text("В архиве", "Archived"), systemImage: "archivebox")
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(DeskPalette.muted)
                    .padding(.horizontal, .ui(8)).padding(.vertical, .ui(3))
                    .background(DeskPalette.subtle, in: Capsule())
                Spacer(minLength: .ui(8))
                Button {
                    Task { await model.setChatArchived(chat.id, archived: false) }
                } label: {
                    Label(L10n.text("Восстановить", "Restore"), systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(DeskButtonStyle(kind: .wash, compact: true))
                .disabled(!model.canDeleteChat(chat.id) || model.isChangingChat(chat.id))
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, .ui(16)).padding(.vertical, .ui(10))
    }

    private func listTopBar(_ listing: Listing) -> some View {
        HStack(spacing: .ui(10)) {
            Button {
                model.closeArchive()
            } label: {
                Label(L10n.text("Вернуться", "Back"), systemImage: "chevron.left")
            }.buttonStyle(DeskButtonStyle(compact: true))
            HStack(spacing: .ui(8)) {
                Text(L10n.text("Архив чатов", "Chat archive"))
                    .font(.ui(.title3).weight(.semibold))
                    .foregroundStyle(DeskPalette.ink)
                Text(Self.chatCount(listing.total))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(DeskPalette.muted)
                    .monospacedDigit()
                    .padding(.horizontal, .ui(8)).padding(.vertical, .ui(3))
                    .background(DeskPalette.subtle, in: Capsule())
            }
            Spacer(minLength: .ui(12))
            if model.hasWaitingArchiveSummaries {
                Button {
                    confirmingSummaryCancellation = true
                } label: {
                    Label(L10n.text("Отменить очередь…", "Cancel queue…"), systemImage: "xmark.circle")
                }
                .buttonStyle(DeskButtonStyle(compact: true))
                .disabled(model.archiveSummaryQueueUpdating)
                .alert(L10n.text("Отменить очередь сводок?", "Cancel the summary queue?"), isPresented: $confirmingSummaryCancellation) {
                    Button(L10n.text("Отменить очередь", "Cancel queue"), role: .destructive) {
                        Task { await model.cancelWaitingArchiveSummaries() }
                    }
                    Button(L10n.text("Оставить очередь", "Keep queue"), role: .cancel) {}
                } message: {
                    Text(L10n.text("Ожидающие задания будут сняты. Начатые завершатся, а готовые сводки сохранятся.",
                                   "Waiting jobs will be cancelled. Active jobs will finish and completed summaries will be kept."))
                }
            } else if listing.missing > 0, listing.shownMissing {
                Button {
                    Task { await model.queueMissingArchiveSummaries() }
                } label: {
                    Label(L10n.text("Итоги (\(listing.missing))", "Summarize (\(listing.missing))"), systemImage: "sparkles")
                }
                .buttonStyle(DeskButtonStyle(kind: .wash, compact: true))
                .disabled(!listing.canSummarizeShown || model.archiveSummaryQueueUpdating)
                .help(Self.summarizeTitle(listing.missing) + ". " + L10n.text("Использует модель и лимиты твоего аккаунта.", "Uses your model and account allowance."))
            }
            archiveSettingsButton
        }
        .padding(.horizontal, .ui(16)).padding(.vertical, .ui(10))
    }

    private var archiveSettingsButton: some View {
        Button {
            showingSettings.toggle()
        } label: {
            HStack(spacing: .ui(6)) {
                Image(systemName: "slider.horizontal.3")
                    .font(.ui(.callout).weight(.medium))
                Text(L10n.text("Настройки", "Settings"))
                    .font(.ui(.callout).weight(.medium))
                if model.state.isAutoArchiveEnabled {
                    Circle()
                        .fill(DeskPalette.positive)
                        .frame(width: .ui(6), height: .ui(6))
                }
            }
            .foregroundStyle(showingSettings ? DeskPalette.accentDeep : DeskPalette.inkSoft)
            .padding(.horizontal, .ui(10))
            .frame(height: .ui(28))
            .background(showingSettings ? DeskPalette.accentWash : DeskPalette.surface,
                        in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: .ui(8), style: .continuous)
                .strokeBorder(showingSettings ? DeskPalette.accent : DeskPalette.border, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
        }
        .buttonStyle(.plain)
        .pointingHandCursor()
        .help(L10n.text("Автоархивация и модель для сводок", "Auto-archive and summary model"))
        .popover(isPresented: $showingSettings, arrowEdge: .bottom) {
            archiveSettingsPopover
        }
    }

    private var archiveSettingsPopover: some View {
        VStack(alignment: .leading, spacing: .ui(14)) {
            VStack(alignment: .leading, spacing: .ui(6)) {
                Toggle(isOn: Binding(
                    get: { model.state.isAutoArchiveEnabled },
                    set: { model.setAutoArchiveEnabled($0) }
                )) {
                    Text(L10n.text("Автоархивация неактивных чатов", "Auto-archive inactive chats"))
                        .font(.ui(.callout).weight(.medium))
                        .foregroundStyle(DeskPalette.ink)
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                HStack(spacing: .ui(8)) {
                    Text(L10n.text("Через", "After"))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.muted)
                    DeskSelect(
                        title: L10n.text("Таймаут автоархивации", "Auto-archive timeout"),
                        selection: Binding(
                            get: { model.state.resolvedAutoArchiveTimeout },
                            set: { model.setAutoArchiveTimeout($0) }
                        ),
                        options: AutoArchiveTimeout.allCases.map { DeskSelectOption(value: $0, title: $0.title()) },
                        fullWidth: true
                    )
                    .disabled(!model.state.isAutoArchiveEnabled)
                }
                Text(L10n.text("Раз в час проверяет неактивные чаты. Пропускает закреплённые, непрочитанные, занятые, с ошибкой, активной задачей, ожидающие действия и твоего ответа. Ждёт ли чат ответа, проверяет выбранная модель сводок или лёгкая модель, примерно через 2 минуты после ответа агента.",
                               "Checks inactive chats every hour. Skips pinned, unread, busy, failed, active-job, and action-waiting chats, and chats waiting for your reply. About 2 minutes after an agent's reply, the chosen summary model or a light model checks whether the chat waits for you."))
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            DeskPalette.border.frame(height: 1)
            VStack(alignment: .leading, spacing: .ui(6)) {
                Text(L10n.text("Модель для сводок", "Archive summary model"))
                    .font(.ui(.callout).weight(.medium))
                    .foregroundStyle(DeskPalette.ink)
                DeskSelect(
                    title: L10n.text("Модель для сводок", "Archive summary model"),
                    selection: Binding(
                        get: { model.state.resolvedArchiveSummaryModel },
                        set: { model.setArchiveSummaryModel($0) }
                    ),
                    options: model.archiveSummaryModelOptions.map { DeskSelectOption(value: $0.choice, title: $0.title) },
                    fullWidth: true
                )
                Text(archiveSummaryModelCaption)
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.ui(16))
        .frame(width: .ui(310))
        .deskPopoverSurface()
    }

    private var archiveSummaryModelCaption: String {
        if let selected = model.state.resolvedArchiveSummaryModel {
            let provider = model.agentName(selected.connection)
            return L10n.text("Выбор действует на следующие сводки. Фрагменты переписки будут отправлены в аккаунт \(provider).",
                             "Applies to upcoming summaries. Conversation excerpts will be sent to your \(provider) account.")
        }
        return L10n.text("Выбор действует на следующие сводки. При выборе конкретной модели фрагменты переписки будут отправлены в аккаунт выбранного провайдера.",
                         "Applies to upcoming summaries. Choosing a specific model sends conversation excerpts to that provider’s account.")
    }

    private func projectChips(_ listing: Listing) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: .ui(6)) {
                ProjectChip(title: L10n.text("Все", "All"), count: listing.total, selected: projectFilter == nil && !autoArchivedOnly) {
                    projectFilter = nil
                    autoArchivedOnly = false
                }
                if listing.autoArchivedCount > 0 || autoArchivedOnly {
                    ProjectChip(title: L10n.text("Автоархив", "Auto-archived"), count: listing.autoArchivedCount, selected: autoArchivedOnly) {
                        autoArchivedOnly.toggle()
                    }
                }
                ForEach(model.state.projects.filter { listing.counts[$0.id, default: 0] > 0 }) { project in
                    ProjectChip(title: project.name, count: listing.counts[project.id, default: 0], selected: projectFilter == project.id) {
                        projectFilter = projectFilter == project.id ? nil : project.id
                    }.help(project.path)
                }
            }
            .padding(.vertical, .ui(10))
        }
    }

    /// The most chats the list holds at once.
    static let windowSize = 100
    /// How far the window moves when the list reaches one of its edges.
    static let windowStep = 50

    private func edgeRow(_ reached: @escaping () -> Void) -> some View {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            .padding(.vertical, .ui(8))
            .onAppear { if !shifting { reached() } }
    }

    private func moveWindow(to start: Int, anchor: Entry.ID?, edge: UnitPoint, _ proxy: ScrollViewProxy) {
        shifting = true
        windowStart = max(0, start)
        // After the rows change, keep the row that was at the edge where it was on screen.
        DispatchQueue.main.async {
            if let anchor { proxy.scrollTo(anchor, anchor: edge) }
            DispatchQueue.main.async { shifting = false }
        }
    }

    /// One row of the archive list: a section title or a chat.
    enum Entry: Identifiable, Equatable {
        case section(String, count: Int)
        case archived(Chat)
        case active(Chat)

        var id: String {
            switch self {
            case let .section(title, _): "section:" + title
            case let .archived(chat): "archived:" + chat.id
            case let .active(chat): "active:" + chat.id
            }
        }
    }

    struct Page: Equatable {
        var entries: [Entry] = []
        /// Position of the first chat, after clamping to the listing.
        var start = 0
        var hasBefore = false
        var hasAfter = false
    }

    /// Up to `size` chats from position `start` of the listing (archived ones first, then active ones), with each
    /// section title while searching when its first chat is in the window. Titles keep the full counts.
    nonisolated static func page(_ listing: Listing, start: Int, size: Int, searching: Bool) -> Page {
        let archivedCount = listing.chats.count, total = archivedCount + listing.active.count
        var page = Page()
        page.start = max(0, min(start, total - size))
        let end = min(total, page.start + size)
        page.hasBefore = page.start > 0
        page.hasAfter = end < total
        if searching, page.start == 0, total > 0 {
            page.entries.append(.section(L10n.text("В архиве", "Archived"), count: archivedCount))
        }
        for position in page.start..<end {
            if position < archivedCount {
                page.entries.append(.archived(listing.chats[position]))
            } else {
                if position == archivedCount {
                    page.entries.append(.section(L10n.text("Не в архиве", "Not archived"), count: listing.active.count))
                }
                page.entries.append(.active(listing.active[position - archivedCount]))
            }
        }
        return page
    }

    @ViewBuilder private func entryView(_ entry: Entry, _ listing: Listing) -> some View {
        switch entry {
        case let .section(title, count):
            HStack(spacing: .ui(6)) {
                Text(title)
                    .font(.ui(.callout).weight(.semibold))
                    .foregroundStyle(DeskPalette.ink)
                Text("\(count)")
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(DeskPalette.muted)
                    .monospacedDigit()
                    .padding(.horizontal, .ui(7)).padding(.vertical, .ui(2))
                    .background(DeskPalette.subtle, in: Capsule())
            }
            .padding(.top, .ui(8)).padding(.bottom, .ui(2))
        case let .archived(chat):
            ArchiveChatRow(content: rowContent(chat, listing, archived: true), actions: rowActions(chat)).equatable()
        case let .active(chat):
            ArchiveChatRow(content: rowContent(chat, listing, archived: false), actions: rowActions(chat)).equatable()
        }
    }

    private func rowContent(_ chat: Chat, _ listing: Listing, archived: Bool) -> ArchiveChatRow.Content {
        let project = listing.projects[chat.projectID]
        let profile = model.profile(chat.nativeSession?.connection)
        return ArchiveChatRow.Content(
            chat: chat, archived: archived,
            brand: profile?.brandMark, systemImage: profile?.systemImage,
            projectName: project?.name, projectPath: project?.path, snippet: listing.snippets[chat.id],
            summary: archived ? model.archiveSummaries[chat.id] : nil, changing: archived && model.isChangingChat(chat.id),
            canRestore: archived && model.canDeleteChat(chat.id),
            canGenerate: archived && !model.archiveSummaryQueueUpdating && model.canGenerateSummary(chat))
    }

    private func rowActions(_ chat: Chat) -> ArchiveChatRow.Actions {
        let model = model
        return ArchiveChatRow.Actions(
            open: { Task { await model.openChat(chat) } },
            showSummary: { summary = $0 },
            retrySummary: { Task { await model.retryArchiveSummary(chat.id) } },
            restore: { Task { await model.setChatArchived(chat.id, archived: false) } })
    }

    nonisolated static func chatCount(_ count: Int, language: AppLanguage = L10n.language) -> String {
        let tens = count % 100, ones = count % 10
        let russian = (11...14).contains(tens) ? "чатов" : ones == 1 ? "чат" : (2...4).contains(ones) ? "чата" : "чатов"
        return L10n.text("\(count) \(russian)", count == 1 ? "1 chat" : "\(count) chats", language: language)
    }

    static func summarizeTitle(_ count: Int) -> String {
        // Genitive after "итоги": 1, 21, 31… take the singular, every other number the plural.
        let singular = count % 10 == 1 && count % 100 != 11
        return L10n.text(singular ? "Подготовить итоги \(count) архивного чата" : "Подготовить итоги \(count) архивных чатов",
                         count == 1 ? "Summarize 1 archived chat" : "Summarize \(count) archived chats")
    }
}

extension SavedState {
    /// Hash of what the archive and the command palette list and order by: projects (name, path, hidden) and chats
    /// (project, title, archive state, sidebar order, last activity, kind). A list built from an equal value can be
    /// reused; hashing about a thousand chats costs a fraction of building the list again.
    var listingFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(projects.count)
        for project in projects {
            hasher.combine(project.id); hasher.combine(project.name); hasher.combine(project.path); hasher.combine(project.isHidden)
        }
        hasher.combine(chats.count)
        for chat in chats {
            hasher.combine(chat.id); hasher.combine(chat.projectID); hasher.combine(chat.title); hasher.combine(chat.isArchived)
            hasher.combine(chat.sidebarOrder); hasher.combine(chat.updated); hasher.combine(chat.isScheduledRecord); hasher.combine(chat.chatSearch); hasher.combine(chat.autoArchivedAt)
        }
        return hasher.finalize()
    }
}

/// One chat in the archive list, rendered from values only: a model publication that changes none of them
/// (streaming in another chat) skips the row.
private struct ArchiveChatRow: View, Equatable {
    struct Content: Equatable {
        let chat: Chat
        /// false: an active chat found by the search; it only opens.
        let archived: Bool
        let brand: AgentBrandMark?
        let systemImage: String?
        let projectName: String?
        let projectPath: String?
        let snippet: String?
        let summary: ArchiveSummaryRecord?
        let changing: Bool
        let canRestore: Bool
        let canGenerate: Bool
    }

    struct Actions {
        let open: () -> Void
        let showSummary: (ArchiveSummaryRecord) -> Void
        let retrySummary: () -> Void
        let restore: () -> Void
    }

    let content: Content
    let actions: Actions
    @State private var hovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool { lhs.content == rhs.content }

    var body: some View {
        let chat = content.chat
        let cardShape = RoundedRectangle(cornerRadius: .ui(12), style: .continuous)
        HStack(alignment: .center, spacing: .ui(14)) {
            Button(action: actions.open) { details }
                .buttonStyle(PointerButtonStyle(base: .plain))
                .disabled(content.changing)
            trailingActions
        }
        .padding(.horizontal, .ui(14))
        .padding(.vertical, .ui(12))
        .background(hovering ? DeskPalette.rowHover : DeskPalette.surface, in: cardShape)
        .overlay(cardShape.strokeBorder(hovering ? DeskPalette.borderStrong : DeskPalette.border, lineWidth: 1))
        .contentShape(cardShape)
        .onHover { hovering = $0 }
        .contextMenu {
            Button(L10n.text("Скопировать ID чата", "Copy chat ID")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ChatReference.link(chat), forType: .string)
            }
            Button(L10n.text("Скопировать ссылку на чат для агента", "Copy chat reference for an agent")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ChatReference.text(chat, projectPath: content.projectPath), forType: .string)
            }
        }
    }

    private var details: some View {
        HStack(alignment: .top, spacing: .ui(11)) {
            AgentMark(brand: content.brand, systemImage: content.systemImage, size: .ui(13), tinted: hovering)
                .foregroundStyle(hovering ? DeskPalette.ink : DeskPalette.muted)
                .frame(width: .ui(28), height: .ui(28))
                .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(content.chat.title)
                    .font(.ui(.body).weight(.medium))
                    .foregroundStyle(DeskPalette.ink)
                    .lineLimit(2)
                if let snippet = content.snippet {
                    HStack(alignment: .top, spacing: .ui(7)) {
                        RoundedRectangle(cornerRadius: 1)
                            .fill(DeskPalette.accent.opacity(0.65))
                            .frame(width: 2)
                        Text(snippet)
                            .font(.ui(.callout))
                            .foregroundStyle(DeskPalette.inkSoft)
                            .lineLimit(2)
                    }
                    .padding(.vertical, .ui(1))
                }
                HStack(spacing: .ui(6)) {
                    if let name = content.projectName {
                        Text(name)
                            .font(.ui(.caption).weight(.medium))
                            .foregroundStyle(DeskPalette.muted)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(content.projectPath ?? name)
                        Text("·")
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.muted.opacity(0.6))
                    }
                    Text(L10n.date(content.chat.updated))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.muted)
                        .monospacedDigit()
                        .lineLimit(1)
                    if !content.archived {
                        Text(L10n.text("Активный", "Active"))
                            .font(.ui(.caption2).weight(.medium))
                            .foregroundStyle(DeskPalette.accentDeep)
                            .padding(.horizontal, .ui(6)).padding(.vertical, .ui(2))
                            .background(DeskPalette.accentWash, in: Capsule())
                    } else if let at = content.chat.autoArchivedAt {
                        Text(L10n.text("Автоархив", "Auto-archived"))
                            .font(.ui(.caption2).weight(.medium))
                            .foregroundStyle(DeskPalette.attention)
                            .padding(.horizontal, .ui(6)).padding(.vertical, .ui(2))
                            .background(DeskPalette.attention.opacity(0.12), in: Capsule())
                            .help(L10n.text("Автоархивирован: ", "Auto-archived: ") + L10n.date(at))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var trailingActions: some View {
        HStack(spacing: .ui(8)) {
            if let record = content.summary {
                summaryControl(record)
            }
            if content.archived {
                Button(action: actions.restore) {
                    Label(L10n.text("Восстановить", "Restore"), systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(DeskButtonStyle(kind: .text, compact: true))
                .disabled(!content.canRestore)
            }
        }
    }

    @ViewBuilder private func summaryControl(_ record: ArchiveSummaryRecord) -> some View {
        switch record.status {
        case .ready:
            Button {
                actions.showSummary(record)
            } label: {
                Label(L10n.text("Итог", "Summary"), systemImage: "doc.text")
            }
            .buttonStyle(DeskButtonStyle(kind: .wash, compact: true))
            .help(record.status.label())
        case .queued, .reading, .generating:
            Label(record.statusLabel(), systemImage: record.status == .queued ? "clock" : "sparkles")
                .font(.ui(.caption).weight(.medium))
                .foregroundStyle(DeskPalette.muted)
                .padding(.horizontal, .ui(9)).padding(.vertical, .ui(5))
                .background(DeskPalette.subtle, in: Capsule())
                .help(record.issue ?? record.statusLabel())
        case .failed, .uncertain, .stale:
            let isError = record.status == .failed
            let retryHelp = record.status == .uncertain
                ? L10n.text("Создать итог заново. Прошлый запрос мог выполниться — новый использует лимиты повторно.",
                            "Generate summary again. The previous request may have completed — a new one uses allowance again.")
                : L10n.text("Создать итог заново", "Generate summary again")
            HStack(spacing: .ui(6)) {
                Text(record.statusLabel())
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(isError ? DeskPalette.problemInk : DeskPalette.attentionInk)
                    .padding(.horizontal, .ui(9)).padding(.vertical, .ui(5))
                    .background(isError ? DeskPalette.problemWash : DeskPalette.attentionWash, in: Capsule())
                    .help(record.issue ?? record.statusLabel())
                Button(action: actions.retrySummary) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(DeskButtonStyle(compact: true))
                .disabled(!content.canGenerate || content.changing)
                .help(retryHelp)
                .accessibilityLabel(L10n.text("Создать итог заново", "Generate summary again"))
            }
        }
    }
}

/// A project filter in the archive: name and archived-chat count, highlighted while selected.
private struct ProjectChip: View {
    let title: String
    let count: Int
    let selected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: .ui(6)) {
                Text(title)
                    .foregroundStyle(selected ? DeskPalette.accentDeep : DeskPalette.inkSoft)
                    .lineLimit(1)
                Text(String(count))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(selected ? DeskPalette.accentDeep.opacity(0.85) : DeskPalette.muted)
                    .monospacedDigit()
            }
            .font(.ui(.callout).weight(selected ? .medium : .regular))
            .padding(.horizontal, .ui(11)).padding(.vertical, .ui(5))
            .background(selected ? DeskPalette.accentWash : hovering ? DeskPalette.rowHover : DeskPalette.surface, in: Capsule())
            .overlay(Capsule().strokeBorder(selected ? DeskPalette.accent : hovering ? DeskPalette.borderStrong : DeskPalette.border, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(PointerButtonStyle(base: .plain))
        .onHover { hovering = $0 }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ArchiveSummaryDetail: View {
    let record: ArchiveSummaryRecord
    let openSource: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: .ui(10)) {
                Label(L10n.text("Краткий итог чата", "Conversation summary"), systemImage: "doc.text")
                    .font(.ui(.title3).weight(.semibold))
                    .foregroundStyle(DeskPalette.ink)
                Spacer()
                Button(action: openSource) {
                    Label(L10n.text("Открыть чат", "Open chat"), systemImage: "arrow.up.right.square")
                }
                .buttonStyle(DeskButtonStyle(kind: .wash, compact: true))
                Button(L10n.text("Готово", "Done")) { dismiss() }
                    .buttonStyle(DeskButtonStyle(compact: true))
            }
            .padding(.horizontal, .ui(22)).padding(.vertical, .ui(16))
            DeskPalette.border.frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: .ui(16)) {
                    if record.omittedDetails {
                        HStack(alignment: .top, spacing: .ui(8)) {
                            Image(systemName: "info.circle")
                                .foregroundStyle(DeskPalette.muted)
                            Text(L10n.text("Длинные результаты инструментов сокращены; вложения не анализировались.", "Long tool results were shortened; attachments were not analyzed."))
                                .font(.ui(.caption))
                                .foregroundStyle(DeskPalette.muted)
                        }
                        .padding(.ui(10))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: .ui(8), style: .continuous))
                    }
                    ForEach(Array(record.parts.enumerated()), id: \.offset) { index, part in
                        if index > 0 {
                            DeskPalette.border.frame(height: 1)
                        }
                        VStack(alignment: .leading, spacing: .ui(12)) {
                            if !part.content.overview.isEmpty {
                                Text(part.content.overview)
                                    .font(.ui(.body))
                                    .foregroundStyle(DeskPalette.ink)
                                    .lineSpacing(3)
                            }
                            ForEach(Array(part.content.activities.enumerated()), id: \.offset) { _, activity in
                                activityCard(activity)
                            }
                        }
                    }
                }
                .padding(.ui(22))
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
            }
        }
        .frame(width: 660, height: 600)
        .deskSheetSurface()
    }

    private func activityCard(_ activity: SummaryActivity) -> some View {
        let shape = RoundedRectangle(cornerRadius: .ui(10), style: .continuous)
        return VStack(alignment: .leading, spacing: .ui(8)) {
            Text(activity.goal)
                .font(.ui(.headline))
                .foregroundStyle(DeskPalette.ink)
            if !activity.outcome.isEmpty {
                Text(activity.outcome)
                    .font(.ui(.callout))
                    .foregroundStyle(DeskPalette.inkSoft)
                    .lineSpacing(2)
            }
            lines(L10n.text("Действия", "Actions"), activity.actions)
            lines(L10n.text("Осталось", "Unfinished"), activity.unfinished)
            lines(L10n.text("Повторяемые шаги", "Reusable steps"), activity.reusableSteps)
            lines(L10n.text("Переменные данные", "Variable inputs"), activity.variableInputs)
            HStack(spacing: .ui(5)) {
                Image(systemName: "quote.opening")
                    .font(.ui(.caption2))
                Text(L10n.text("Ссылок на исходные сообщения: \(activity.evidence.count)", "Source references: \(activity.evidence.count)"))
                    .font(.ui(.caption))
            }
            .foregroundStyle(DeskPalette.muted)
            .padding(.top, .ui(2))
        }
        .padding(.ui(14))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DeskPalette.surface, in: shape)
        .overlay(shape.strokeBorder(DeskPalette.border, lineWidth: 1))
    }

    @ViewBuilder private func lines(_ label: String, _ values: [String]) -> some View {
        if !values.isEmpty {
            VStack(alignment: .leading, spacing: .ui(2)) {
                Text(label)
                    .font(.ui(.caption).weight(.semibold))
                    .foregroundStyle(DeskPalette.muted)
                Text(values.joined(separator: "; "))
                    .font(.ui(.callout))
                    .foregroundStyle(DeskPalette.ink)
            }
        }
    }
}
