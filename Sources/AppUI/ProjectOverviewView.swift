import AppKit
import AppCore
import AppTranscript
import SwiftUI

extension ProjectOverviewSnapshot {
    /// What the user should know about the data itself; `file` is the path from the project settings.
    func notices(file: String) -> [String] {
        var notices: [String] = []
        if let failure {
            let kept = overview == nil ? "" : L10n.text(" Показаны последние хорошие данные.", " The last good data is shown.")
            notices.append(failure.message(file: file) + kept)
        }
        guard let overview else { return notices }
        if stale {
            notices.append(L10n.text("Данные устарели: проект обновил их \(L10n.date(overview.generatedAt)).",
                                     "Data is out of date: the project updated it on \(L10n.date(overview.generatedAt))."))
        }
        if overview.skippedCards > 0 {
            notices.append(L10n.text("Не удалось прочитать карточек: \(overview.skippedCards).",
                                     overview.skippedCards == 1 ? "1 card could not be read." : "\(overview.skippedCards) cards could not be read."))
        }
        if overview.skippedEvents > 0 {
            notices.append(L10n.text("Не удалось прочитать событий: \(overview.skippedEvents).",
                                     overview.skippedEvents == 1 ? "1 event could not be read." : "\(overview.skippedEvents) events could not be read."))
        }
        if overview.metricsInvalid { notices.append(L10n.text("Не удалось прочитать блок показателей.", "The metrics block could not be read.")) }
        return notices
    }
}

extension ProjectOverviewFile.Failure {
    func message(file: String) -> String {
        switch self {
        case .badPath: L10n.text("Путь к файлу данных должен вести внутрь проекта: \(file).", "The data file path must stay inside the project: \(file).")
        case .missing: L10n.text("Файл данных не найден: \(file).", "Data file not found: \(file).")
        case .notReadable: L10n.text("Файл данных нельзя прочитать: \(file). Ссылки и папки не подходят.", "The data file cannot be read: \(file). Links and folders are not accepted.")
        case .tooLarge: L10n.text("Файл данных больше 256 КБ: \(file).", "The data file is larger than 256 KB: \(file).")
        case .invalid(.unsupportedVersion): L10n.text("Формат данных не поддерживается этой версией Switchboard.", "This version of Switchboard does not support the data format.")
        case .invalid(.notJSON): L10n.text("Файл данных повреждён: \(file).", "The data file is damaged: \(file).")
        case .invalid(.missingField(let field)): L10n.text("В файле данных нет верного поля \(field).", "The data file has no valid \(field) field.")
        }
    }
}

/// A project's action card in "Needs you": its text, its link, its dates and its actions. All text is the project's own data, shown plain.
struct ProjectOverviewCardRow: View {
    @ObservedObject var model: WorkspaceModel
    let card: ProjectOverview.Card
    let project: UUID?
    let projectName: String?
    /// Nil until the user shows or hides the text.
    @State private var showsBody: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // A button that uses the text without showing it in its own form needs the text on screen.
        let showingBody = showsBody ?? card.actions.contains { card.usesBody($0) && !$0.showsBody }
        let handler = project.flatMap { model.overviewActions.record(of: card.id, in: $0)?.chatID }.flatMap(model.chat)
        // Not an `OverviewActionRow`: it builds its content twice, and the form of an action keeps the user's text.
        VStack(alignment: .leading, spacing: .ui(4)) {
            OverviewRowHeader(tag: OverviewTag(title: card.kind.tag), caption: details, chat: handler)
            Text(verbatim: card.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if let summary = card.summary, !summary.isEmpty {
                Text(verbatim: summary).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let body = card.body, !body.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    OverviewDisclosureBody(isExpanded: showingBody) {
                        Text(verbatim: body).font(.ui(.callout)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.ui(12))
                            .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 10))
                            .padding(.bottom, .ui(4))
                    }
                    Button(showingBody ? L10n.text("Скрыть текст", "Hide text") : L10n.text("Показать текст", "Show text")) {
                        withAnimation(AppMotion.standard(reduceMotion)) { showsBody = !showingBody }
                    }
                    .buttonStyle(AppButtonStyle(kind: .text, compact: true)).padding(.leading, .ui(-6))
                }
            }
            if let url = card.url { OverviewLink(url: url) }
            if let project, !card.actions.isEmpty {
                ProjectOverviewCardActions(model: model, card: card, project: project, bodyVisible: showingBody)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, .ui(12))
        .accessibilityElement(children: .contain).accessibilityLabel(card.title)
        .overviewChatMenu(handler)
    }

    private var details: String {
        [projectName, card.createdAt.map(L10n.date),
         card.expiresAt.map { L10n.text("до ", "until ") + L10n.date($0) }].compactMap { $0 }.joined(separator: " · ")
    }
}

extension ProjectOverview.Card.Kind {
    /// What the user has to do.
    var tag: String { tag(language: L10n.language) }
    func tag(language: AppLanguage) -> String {
        switch self {
        case .reply: ChatState.Waiting.reply.shortTitle(language: language)
        case .browserAssist: ChatState.Waiting.browser.shortTitle(language: language)
        case .meeting: L10n.text("Встреча", "Meeting", language: language)
        case .task: L10n.text("Задача", "Task", language: language)
        }
    }
}

/// The site is part of the label, so the user sees where a project's link leads.
private struct OverviewLink: View {
    let url: URL
    var body: some View {
        Button { NSWorkspace.shared.open(url) } label: {
            Label { Text(verbatim: url.host() ?? "") } icon: { Image(systemName: "arrow.up.right.square") }.font(.ui(.caption))
        }
        .buttonStyle(PointerButtonStyle(base: .plain)).foregroundStyle(AppPalette.accentDeep)
        .help(Text(verbatim: url.absoluteString))
    }
}

/// The blocks of a project with the Overview module below "Waiting for you": metrics, recent events and routines.
/// The first two come from its data file; the app fills the routines from its own job store.
struct ProjectOverviewBlocks: View {
    @ObservedObject var model: WorkspaceModel
    let project: Project
    let overview: ProjectOverview?

    var body: some View {
        if let metrics = overview?.metrics { metricsBlock(metrics) }
        if let events = overview?.events, !events.isEmpty { eventsBlock(events) }
        routinesBlock
    }

    private func block(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: title).font(.ui(.title3).weight(.semibold)).foregroundStyle(AppPalette.ink).accessibilityAddTraits(.isHeader)
            content()
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func metricsBlock(_ metrics: ProjectOverview.Metrics) -> some View {
        block(metrics.title.flatMap { $0.isEmpty ? nil : $0 } ?? L10n.text("Показатели", "Metrics")) {
            Grid(alignment: .trailing, horizontalSpacing: 20, verticalSpacing: 8) {
                GridRow {
                    Color.clear.frame(height: 1).gridColumnAlignment(.leading)
                    ForEach(Array(metrics.columns.enumerated()), id: \.offset) { Text(verbatim: $0.element) }
                }.font(.ui(.caption)).foregroundStyle(.secondary)
                ForEach(Array(metrics.rows.enumerated()), id: \.offset) { row in
                    GridRow {
                        Text(verbatim: row.element.label).foregroundStyle(AppPalette.inkSoft).frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(Array(row.element.values.enumerated()), id: \.offset) {
                            Text(verbatim: $0.element.formatted(.number.locale(L10n.locale))).fontWeight(.medium).monospacedDigit().foregroundStyle(AppPalette.ink)
                        }
                    }.font(.ui(.callout))
                }
            }
        }
    }

    private func eventsBlock(_ events: [ProjectOverview.Event]) -> some View {
        block(L10n.text("Последние события", "Recent events")) {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(events) { event in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: symbol(event.tone)).font(.ui(size: 11, weight: .semibold)).foregroundStyle(tint(event.tone)).frame(width: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: event.text).font(.ui(.callout)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 10) {
                                Text(L10n.date(event.at)).font(.ui(.caption)).foregroundStyle(.secondary)
                                if let url = event.url { OverviewLink(url: url) }
                            }
                        }
                    }
                }
            }
        }
    }

    private func symbol(_ tone: ProjectOverview.Event.Tone) -> String {
        switch tone { case .neutral: "circle.fill"; case .good: "checkmark"; case .problem: "exclamationmark.triangle.fill" }
    }
    private func tint(_ tone: ProjectOverview.Event.Tone) -> Color {
        switch tone { case .neutral: AppPalette.muted; case .good: AppPalette.positive; case .problem: AppPalette.problem }
    }

    private var routinesBlock: some View {
        let jobs = model.overviewJobs(of: project.id, overview)
        let index = RoutineRunIndex(runs: model.jobLedger.runs, selectedJobID: nil)
        return block(L10n.text("Рутины", "Routines")) {
            if jobs.isEmpty {
                Text(L10n.text("В этом проекте нет рутин.", "This project has no routines.")).font(.ui(.callout)).foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 12) { ForEach(jobs) { routine($0, index) } }
            }
            if let handler = model.overviewActions.handlerChat(of: project.id) { handlerRow(handler) }
        }
    }

    /// The hidden chat that carries out card actions; this row is the way to it.
    private func handlerRow(_ chat: Chat) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "hand.tap").font(.ui(.caption)).foregroundStyle(AppPalette.muted).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("Обработчик карточек", "Card handler")).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
                Text((model.isBusy(threadID: chat.id) ? L10n.text("работает", "working") : L10n.text("ждёт действий", "idle")) + " · " + L10n.date(chat.updated))
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            OverviewCopyReferenceButton(chat: chat)
            Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }.buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink)
        }
        .contentShape(Rectangle()).overviewChatMenu(chat)
    }

    private func routine(_ job: ManagedJob, _ index: RoutineRunIndex) -> some View {
        let blocker = index.runBlocker(job, schedulerReady: model.schedulerReady)?.text
        let run = index.shownRun(of: job.id)
        let chat = model.latestRunChat(of: job.id)
        return HStack(alignment: .center, spacing: 10) {
            Circle().fill(index.dotColor(for: job)).frame(width: .ui(7), height: .ui(7)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: job.name).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink).lineLimit(1)
                Text([run.map { $0.status.title + " · " + L10n.date($0.finished ?? $0.started) } ?? L10n.text("Запусков не было", "No runs yet"),
                      nextRun(job)].joined(separator: " · "))
                    .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if let chat { OverviewCopyReferenceButton(chat: chat) }
            Button(L10n.text("Открыть чат", "Open chat")) { if let chat { Task { await model.openChat(chat) } } }
                .buttonStyle(AppButtonStyle(compact: true)).disabled(chat == nil).foregroundStyle(chat == nil ? AppPalette.muted : AppPalette.ink)
                .help(chat == nil ? L10n.text("У этой рутины нет чата", "This routine has no chat") : L10n.text("Открыть чат последнего запуска", "Open the chat of the latest run"))
            Button { Task { await model.launchJob(job.id) } } label: { Label(L10n.text("Запустить", "Run now"), systemImage: "play.fill") }
                .buttonStyle(AppButtonStyle(compact: true)).disabled(blocker != nil).foregroundStyle(blocker != nil ? AppPalette.muted : AppPalette.ink)
                .help(blocker ?? L10n.text("Запустить сейчас, не дожидаясь расписания", "Run now without waiting for the schedule"))
        }
        .contentShape(Rectangle()).overviewChatMenu(chat)
    }

    private func nextRun(_ job: ManagedJob) -> String {
        if job.isManual { return L10n.text("вручную", "manual") }
        guard job.enabled else { return L10n.text("на паузе", "paused") }
        return job.nextRun.map { L10n.text("следующий: ", "next: ") + L10n.date($0) } ?? L10n.text("следующего запуска нет", "no next run")
    }
}

/// A project's verification queue for its page: a short status and one line per entry.
struct BuildQueueOverview: Equatable {
    struct Line: Identifiable, Equatable {
        let id: String
        let text: String
    }
    let chip: String
    let lines: [Line]

    /// Nil until the queue's status has been read.
    init?(_ snapshot: ProjectVerificationSnapshot) {
        guard let status = snapshot.status else { return nil }
        let summary = status.summary(forceReleasedSlotIDs: snapshot.forceReleasedSlotIDs, removedWaitlistIDs: snapshot.removedWaitlistIDs)
        let tasks = status.activeQueueTasks(forceReleasedSlotIDs: snapshot.forceReleasedSlotIDs, limit: status.tasks.count)
        var parts: [String] = [], lines: [Line] = []
        if let current = summary.current {
            parts.append(L10n.text("1 идёт", "1 running"))
            lines.append(Line(id: "current", text: L10n.text("Идёт: \(current.title) · \(current.stage)", "Running: \(current.title) · \(current.stage)")))
        }
        if summary.waiting > 0 { parts.append(L10n.text(summary.waiting == 1 ? "1 ждёт" : "\(summary.waiting) ждут", "\(summary.waiting) waiting")) }
        if summary.needsLiveCheck > 0 { parts.append(L10n.text("\(summary.needsLiveCheck) на проверке", "\(summary.needsLiveCheck) to check")) }
        for task in tasks where !VerificationStatus.isActiveTaskStatus(task.status) {
            let title = task.title ?? task.id
            lines.append(Line(id: "task:\(task.id)", text: L10n.text("Нужна проверка в приложении: \(title)", "Needs a check in the app: \(title)")))
        }
        let waiting = tasks.filter { VerificationStatus.isActiveTaskStatus($0.status) && $0.status != "running" }.map { ("task:\($0.id)", $0.title ?? $0.id) }
            + (status.waitlist ?? []).filter { !snapshot.removedWaitlistIDs.contains($0.id) }.map { ("waitlist:\($0.id)", $0.title) }
        lines += waiting.map { id, title in Line(id: id, text: L10n.text("Ждёт: \(title)", "Waiting: \(title)")) }
        chip = parts.isEmpty ? L10n.text("свободна", "free") : parts.joined(separator: " · ")
        self.lines = lines
    }
}

/// The verification queue as one line that lists its entries on a click.
struct BuildQueueFoldRow: View {
    @ObservedObject var model: WorkspaceModel
    let project: Project
    let queue: BuildQueueOverview
    @Binding var isExpanded: Bool

    var body: some View {
        OverviewFold(isExpanded: isExpanded, help: L10n.text("Показать очередь сборок", "Show the build queue")) { isExpanded.toggle() } label: {
            Text(L10n.text("Очередь сборок", "Build queue")).font(.ui(.body)).foregroundStyle(AppPalette.ink).lineLimit(1)
            OverviewChip(text: queue.chip)
        } trailing: {
            Button { ProjectVerificationWindow.show(path: project.path, model: model) } label: { Image(systemName: "macwindow").font(.ui(size: 12)) }
                .buttonStyle(SidebarIconButtonStyle(width: .ui(28), height: .ui(26)))
                .help(L10n.text("Открыть очередь проверок", "Open the verification queue")).accessibilityLabel(L10n.text("Открыть очередь проверок", "Open the verification queue"))
        } content: {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(queue.lines) { line($0.text) }
                if model.restartRequested, model.verificationObserver.runningBuild.hostProject(in: model)?.id == project.id {
                    line(L10n.text("Ждёт перезапуска приложения", "Waiting for the app restart"))
                } else if queue.lines.isEmpty {
                    line(L10n.text("Сейчас сборок нет", "No builds right now"))
                }
            }.padding(.leading, .ui(18))
        }
    }

    private func line(_ text: String) -> some View {
        Text(verbatim: text).font(.ui(.callout)).foregroundStyle(AppPalette.muted).lineLimit(1).help(text)
            .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
    }
}
