import SwiftUI
import ContextTranscript
import ContextCore

/// The Overview page: what waits for the user, what is in progress and what is done, for all projects or for one.
/// A project with the Overview module also shows the blocks from its data file and its routines (`ProjectOverviewBlocks`).
/// Important messages stay until the user marks them resolved; empty sections are hidden.
struct OverviewView: View {
    @ObservedObject var model: DeskModel
    @State private var showingResolved = false
    @State private var showingAllDone = false
    @State private var archiving = false
    private static let doneLimit = 10

    var body: some View {
        let projects = model.state.visibleProjects
        let project = projects.first { $0.id == model.attentionState.overviewProjectID }
        let everything = model.overviewWaiting
        let waiting = everything.filter { project == nil || $0.project == project?.id }
        let chats = model.overviewChats.filter { project == nil || $0.chat.projectID == project?.id }
        ScrollView {
            VStack(alignment: .leading, spacing: 32) {
                VStack(alignment: .leading, spacing: 14) {
                    Label(L10n.text("Обзор", "Overview"), systemImage: "tray.full")
                        .font(.ui(.title2).weight(.semibold)).foregroundStyle(DeskPalette.ink)
                    chips(projects, selected: project, waiting: everything)
                }
                moduleNotices(project)
                waitingSection(waiting, project: project)
                if let project, project.hasOverviewModule {
                    ProjectOverviewBlocks(model: model, project: project, overview: model.projectOverviews.snapshots[project.id]?.overview)
                }
                progressSection(chats.filter { $0.progress != nil }, project: project)
                doneSection(chats.filter { $0.progress == nil }.map(\.chat), project: project)
            }.padding(24).frame(maxWidth: 760, alignment: .leading).frame(maxWidth: .infinity)
        }
        .background(DeskPalette.canvas)
        .onChange(of: project?.id) { showingAllDone = false }
    }

    private func chips(_ projects: [Project], selected: Project?, waiting: [(project: UUID?, item: OverviewWaitingItem)]) -> some View {
        let counts = waiting.reduce(into: [UUID: Int]()) { counts, entry in if let id = entry.project { counts[id, default: 0] += 1 } }
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: .ui(6)) {
                ProjectChip(title: L10n.text("Все", "All"), count: waiting.count, selected: selected == nil) { model.attentionState.overviewProjectID = nil }
                ForEach(projects) { project in
                    ProjectChip(title: project.name, count: counts[project.id, default: 0], selected: selected?.id == project.id) {
                        model.attentionState.overviewProjectID = project.id
                    }.help(project.path)
                }
            }.padding(1)
        }
    }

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

    // MARK: Waiting for you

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
        return VStack(alignment: .leading, spacing: 20) {
            pageHeader(L10n.text("Ждёт тебя", "Waiting for you"), count: entries.count)
            if entries.isEmpty { calm }
            if !browser.isEmpty { BrowserAssistSection(model: model, items: browser) }
            if !cards.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    sectionHeader(L10n.text("Карточки проекта", "Project cards"), count: cards.count)
                    ForEach(cards) { ProjectOverviewCardRow(model: model, entry: $0) }
                }
            }
            if !chats.isEmpty { waitingChats(chats, showsProject: project == nil) }
            if !pullRequests.isEmpty { PullRequestAlertsSection(model: model, alerts: pullRequests) }
            if !important.isEmpty || !resolved.isEmpty { importantSection(open: important, resolved: resolved) }
            if !notices.isEmpty { notificationsSection(notices) }
        }
    }

    // MARK: In progress

    @ViewBuilder private func progressSection(_ chats: [OverviewChat], project: Project?) -> some View {
        let strips = BuildQueueStrip.projects(model: model, only: project)
        if !chats.isEmpty || !strips.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                pageHeader(L10n.text("В работе", "In progress"), count: chats.count)
                ForEach(strips) { BuildQueueStrip(model: model, observer: model.verificationObserver, project: $0, showsProject: project == nil) }
                ForEach(chats) { entry in
                    chatButton(entry.chat) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Image(systemName: "circle.dotted").font(.ui(size: 11, weight: .semibold)).foregroundStyle(DeskPalette.accent).frame(width: 12)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(entry.chat.title).font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                                Text([entry.progress?.title, project == nil ? model.project(entry.chat.projectID)?.name : nil].compactMap { $0 }.joined(separator: " · "))
                                    .font(.ui(.caption)).foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 0)
                        }
                    }
                }
            }
        }
    }

    // MARK: Done

    @ViewBuilder private func doneSection(_ chats: [Chat], project: Project?) -> some View {
        if !chats.isEmpty {
            let archivable = model.archivableDoneChats(chats.map(\.id))
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    pageHeader(L10n.text("Готово", "Done"), count: chats.count)
                    Spacer()
                    Button(L10n.text("Архивировать готовое (\(archivable.count))", "Archive all done (\(archivable.count))")) {
                        archiving = true
                        Task { await model.archiveDoneChats(archivable); archiving = false }
                    }
                    .buttonStyle(DeskButtonStyle(compact: true)).disabled(archivable.isEmpty || archiving).foregroundStyle(archivable.isEmpty || archiving ? DeskPalette.muted : DeskPalette.ink)
                    .help(L10n.text("Кроме закреплённых, защищённых от архива, чатов незаконченного плана и новых ответов, которые ещё не проверены на вопрос к тебе. Полный вывод инструментов в архиве сокращается и не возвращается.",
                                    "Except pinned and protected chats, chats of an unfinished plan and new answers not yet checked for a question to you. Full tool output is reduced in the archive and is not restored."))
                }
                ForEach(showingAllDone ? chats[...] : chats.prefix(Self.doneLimit)) { chat in
                    doneRow(chat, showsProject: project == nil)
                }
                if chats.count > Self.doneLimit {
                    Button(showingAllDone ? L10n.text("Показать меньше", "Show less") : L10n.text("Показать все (\(chats.count))", "Show all (\(chats.count))")) {
                        showingAllDone.toggle()
                    }.buttonStyle(DeskButtonStyle(kind: .text, compact: true))
                }
            }
        }
    }

    private func doneRow(_ chat: Chat, showsProject: Bool) -> some View {
        chatButton(chat) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "checkmark").font(.ui(size: 11, weight: .semibold)).foregroundStyle(DeskPalette.positive).frame(width: 12)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(chat.title).font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                        if chat.hasUnreadResponse {
                            Circle().fill(DeskPalette.unread).frame(width: .ui(7), height: .ui(7))
                                .accessibilityLabel(L10n.text("Непрочитанный ответ", "Unread response"))
                        }
                    }
                    Text([showsProject ? model.project(chat.projectID)?.name : nil, L10n.date(chat.updated)].compactMap { $0 }.joined(separator: " · "))
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                    if let line = chat.currentTurnCheck?.summary ?? chat.recap {
                        Text(line).font(.ui(.callout)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: .ui(44))
            }
        }
        .overlay(alignment: .trailing) {
            Button { Task { await model.archiveChats([chat.id]) } } label: { Image(systemName: "archivebox") }
                .buttonStyle(SidebarIconButtonStyle())
                .disabled(!model.canDeleteChat(chat.id))
                .help(L10n.text("Архивировать", "Archive")).accessibilityLabel(L10n.text("Архивировать: \(chat.title)", "Archive: \(chat.title)"))
                .padding(.trailing, 10)
        }
    }

    private func chatButton(_ chat: Chat, @ViewBuilder label: () -> some View) -> some View {
        Button { Task { await model.openChat(chat) } } label: { label().accessibilityElement(children: .combine) }
            .buttonStyle(OverviewCardStyle())
            .help(L10n.text("Открыть чат", "Open chat"))
    }

    // MARK: Pieces

    private func pageHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.ui(.title3).weight(.semibold)).foregroundStyle(DeskPalette.ink)
            Text("\(count)").font(.ui(.callout)).foregroundStyle(.secondary).monospacedDigit()
        }
        .accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
    }

    private var calm: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal").foregroundStyle(.secondary)
                Text(L10n.text("Сейчас ничего не ждёт тебя", "Nothing needs you right now")).font(.ui(.body).weight(.medium))
            }
            Text(L10n.text("Здесь появятся чаты, которые ждут ответа или одобрения, карточки проектов, важные сообщения рутин и уведомления.",
                           "Chats waiting for an answer or approval, project cards, important messages from routines and notifications appear here."))
                .font(.ui(.callout)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !model.notificationsAllowed { enableNotifications }
        }.padding(.vertical, 4)
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.ui(.headline)).foregroundStyle(DeskPalette.ink)
            Text("\(count)").font(.ui(.callout)).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    private func waitingChats(_ waiting: [(chat: Chat, waiting: ChatState.Waiting)], showsProject: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionHeader(L10n.text("Чаты", "Chats"), count: waiting.count)
            ForEach(waiting, id: \.chat.id) { entry in
                chatButton(entry.chat) { waitingRow(entry.chat, entry.waiting, showsProject: showsProject) }
            }
        }
    }

    private func waitingRow(_ chat: Chat, _ waiting: ChatState.Waiting, showsProject: Bool) -> some View {
        let project = showsProject ? model.project(chat.projectID)?.name : nil
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: waiting.symbol)
                .font(.ui(size: 11, weight: .semibold))
                .foregroundStyle(waiting.tint)
                .frame(width: 12)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
            VStack(alignment: .leading, spacing: 3) {
                Text(chat.title).font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                Text([waiting.title, project].compactMap { $0 }.joined(separator: " · "))
                    .font(.ui(.caption).weight(.semibold)).foregroundStyle(waiting == .failed ? DeskPalette.problemInk : DeskPalette.attentionInk)
                if let detail = model.attentionDetail(chat) {
                    Text(detail).font(.ui(.callout)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.ui(.caption).weight(.semibold)).foregroundStyle(.tertiary)
        }
    }

    private func importantSection(open: [AttentionItem], resolved: [AttentionItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                sectionHeader(L10n.text("Важное", "Important"), count: open.count)
                Text(L10n.text("Блокеры из отчётов заданий по расписанию и неудачные запуски. Сообщение остаётся здесь, пока ты не отметишь его решённым. Неудачный запуск закрывается сам после следующего успешного запуска того же задания.",
                               "Blockers from scheduled task reports and failed runs. A message stays here until you mark it resolved. A failed run clears itself after the next successful run of the same task."))
                    .font(.ui(.callout)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if open.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.seal").foregroundStyle(.secondary)
                    Text(L10n.text("Нерешённых проблем нет", "No unresolved problems")).foregroundStyle(.secondary)
                }.padding(.vertical, 4)
            }
            ForEach(open) { item in card(item) }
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
                if showingResolved { ForEach(resolved) { item in card(item) } }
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

    private func card(_ item: AttentionItem) -> some View {
        let tint = item.kind == .blocker ? AttentionPalette.accent : AttentionPalette.problem
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: item.kind == .quotaWait ? "hourglass" : item.kind == .blocker ? "exclamationmark.triangle.fill" : "xmark.octagon.fill")
                .font(.ui(.title3)).foregroundStyle(item.isOpen ? tint : .secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text(item.kind == .quotaWait ? L10n.text("Ожидание лимита", "Waiting for quota") : item.kind == .blocker ? L10n.text("Блокер", "Blocker") : L10n.text("Проблема запуска", "Run problem"))
                    .font(.ui(.caption).weight(.semibold)).foregroundStyle(item.isOpen ? tint : .secondary)
                Text(item.text).font(.ui(.body).weight(.medium)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if let detail = item.detail {
                    Text(detail).font(.ui(.callout)).foregroundStyle(.secondary).textSelection(.enabled).lineLimit(6)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text(meta(item)).font(.ui(.caption)).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    if item.isOpen {
                        Button { Task { await model.resolveAttention(item.id) } } label: {
                            Label(L10n.text("Решено", "Resolved"), systemImage: "checkmark")
                        }.buttonStyle(DeskButtonStyle(kind: .primary))
                    } else {
                        Button { Task { await model.reopenAttention(item.id) } } label: {
                            Label(L10n.text("Вернуть", "Reopen"), systemImage: "arrow.uturn.backward")
                        }.buttonStyle(DeskButtonStyle())
                    }
                    if let jobID = item.jobID, model.jobLedger.jobs.contains(where: { $0.id == jobID }) {
                        Button { model.openScheduledJob(jobID) } label: {
                            Label(L10n.text("Открыть задание", "Open task"), systemImage: "calendar")
                        }.buttonStyle(DeskButtonStyle())
                    }
                    if let thread = item.threadID, let chat = model.state.chats.first(where: { $0.id == thread }) {
                        Button { Task { await model.openChat(chat) } } label: {
                            Label(L10n.text("Открыть отчёт", "Open report"), systemImage: "bubble.left")
                        }.buttonStyle(DeskButtonStyle())
                    }
                }.padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(!item.isOpen ? DeskPalette.subtle : item.kind == .blocker ? DeskPalette.attentionWash : DeskPalette.problemWash,
                    in: RoundedRectangle(cornerRadius: 14))
    }

    private func meta(_ item: AttentionItem) -> String {
        var parts = [item.jobName, L10n.text("впервые ", "first ") + item.created.formatted(date: .abbreviated, time: .shortened)]
        if item.occurrences > 1 {
            parts.append(L10n.text("повторялось: \(item.occurrences), последний раз ", "seen \(item.occurrences) times, last ")
                         + item.lastSeen.formatted(date: .abbreviated, time: .shortened))
        }
        if let resolved = item.resolved {
            parts.append((item.resolvedAutomatically ? L10n.text("закрыто успешным запуском ", "cleared by a successful run ") : L10n.text("решено ", "resolved "))
                         + resolved.formatted(date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }
}

/// A clickable card on the Overview page: a tonal fill that deepens under the pointer and on press.
struct OverviewCardStyle: ButtonStyle {
    var wash = DeskPalette.subtle
    func makeBody(configuration: Configuration) -> some View { StyledBody(configuration: configuration, wash: wash) }

    private struct StyledBody: View {
        let configuration: ButtonStyleConfiguration
        let wash: Color
        @State private var hovering = false
        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 12)
            configuration.label
                .padding(.horizontal, 14).padding(.vertical, 12)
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
