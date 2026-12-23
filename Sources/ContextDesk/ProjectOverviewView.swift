import AppKit
import ContextCore
import ContextTranscript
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

/// A project's action card: its text, its link, its dates and its actions. All text is the project's own data, shown plain.
struct ProjectOverviewCardRow: View {
    struct Entry: Identifiable {
        let card: ProjectOverview.Card
        let project: UUID?
        let projectName: String?
        /// Card IDs are unique only inside their project's file.
        var id: String { (project?.uuidString ?? "") + ":" + card.id }
    }
    @ObservedObject var model: DeskModel
    let entry: Entry
    /// Nil until the user shows or hides the text.
    @State private var showsBody: Bool?

    var body: some View {
        let card = entry.card
        // A button that uses the text without showing it in its own form needs the text on screen.
        let showingBody = showsBody ?? card.actions.contains { card.usesBody($0) && !$0.showsBody }
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: symbol(card.kind)).font(.ui(.title3)).foregroundStyle(AttentionPalette.accent).frame(width: .ui(22))
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: card.title).font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let summary = card.summary, !summary.isEmpty {
                    Text(verbatim: summary).font(.ui(.callout)).foregroundStyle(DeskPalette.inkSoft).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let body = card.body, !body.isEmpty {
                    if showingBody {
                        Text(verbatim: body).font(.ui(.callout)).foregroundStyle(DeskPalette.ink).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(12)
                            .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10))
                    }
                    Button(showingBody ? L10n.text("Скрыть текст", "Hide text") : L10n.text("Показать текст", "Show text")) { showsBody = !showingBody }
                        .buttonStyle(DeskButtonStyle(kind: .text, compact: true)).padding(.leading, -6)
                }
                HStack(spacing: 10) {
                    Text(verbatim: details(card)).font(.ui(.caption)).foregroundStyle(.secondary)
                    if let url = card.url { OverviewLink(url: url) }
                }
                if let project = entry.project, !card.actions.isEmpty {
                    ProjectOverviewCardActions(model: model, card: card, project: project, bodyVisible: showingBody)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(DeskPalette.attentionWash, in: RoundedRectangle(cornerRadius: 14))
    }

    private func details(_ card: ProjectOverview.Card) -> String {
        [entry.projectName, card.createdAt.map(L10n.date),
         card.expiresAt.map { L10n.text("до ", "until ") + L10n.date($0) }].compactMap { $0 }.joined(separator: " · ")
    }

    private func symbol(_ kind: ProjectOverview.Card.Kind) -> String {
        switch kind {
        case .reply: "arrowshape.turn.up.left.fill"
        case .browserAssist: "globe"
        case .meeting: "calendar"
        case .task: "checklist"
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
        .buttonStyle(PointerButtonStyle(base: .plain)).foregroundStyle(DeskPalette.accentDeep)
        .help(Text(verbatim: url.absoluteString))
    }
}

/// The blocks of a project with the Overview module below "Waiting for you": metrics, recent events and routines.
/// The first two come from its data file; the app fills the routines from its own job store.
struct ProjectOverviewBlocks: View {
    @ObservedObject var model: DeskModel
    let project: Project
    let overview: ProjectOverview?

    var body: some View {
        if let metrics = overview?.metrics { metricsBlock(metrics) }
        if let events = overview?.events, !events.isEmpty { eventsBlock(events) }
        routinesBlock
    }

    private func block(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: title).font(.ui(.title3).weight(.semibold)).foregroundStyle(DeskPalette.ink).accessibilityAddTraits(.isHeader)
            content()
                .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: 14))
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
                        Text(verbatim: row.element.label).foregroundStyle(DeskPalette.inkSoft).frame(maxWidth: .infinity, alignment: .leading)
                        ForEach(Array(row.element.values.enumerated()), id: \.offset) {
                            Text(verbatim: $0.element.formatted(.number.locale(L10n.locale))).fontWeight(.medium).monospacedDigit().foregroundStyle(DeskPalette.ink)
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
                            Text(verbatim: event.text).font(.ui(.callout)).foregroundStyle(DeskPalette.ink).textSelection(.enabled)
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
        switch tone { case .neutral: DeskPalette.muted; case .good: DeskPalette.positive; case .problem: DeskPalette.problem }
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
            Image(systemName: "hand.tap").font(.ui(.caption)).foregroundStyle(DeskPalette.muted).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(L10n.text("Обработчик карточек", "Card handler")).font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink)
                Text((model.isBusy(threadID: chat.id) ? L10n.text("работает", "working") : L10n.text("ждёт действий", "idle")) + " · " + L10n.date(chat.updated))
                    .font(.ui(.caption)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }.buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink)
        }
    }

    private func routine(_ job: ManagedJob, _ index: RoutineRunIndex) -> some View {
        let blocker = index.runBlocker(job, schedulerReady: model.schedulerReady)?.text
        let run = index.shownRun(of: job.id)
        let chat = model.latestRunChat(of: job.id)
        return HStack(alignment: .center, spacing: 10) {
            Circle().fill(index.dotColor(for: job)).frame(width: .ui(7), height: .ui(7)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: job.name).font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink).lineLimit(1)
                Text([run.map { $0.status.title + " · " + L10n.date($0.finished ?? $0.started) } ?? L10n.text("Запусков не было", "No runs yet"),
                      nextRun(job)].joined(separator: " · "))
                    .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L10n.text("Открыть чат", "Open chat")) { if let chat { Task { await model.openChat(chat) } } }
                .buttonStyle(DeskButtonStyle(compact: true)).disabled(chat == nil).foregroundStyle(chat == nil ? DeskPalette.muted : DeskPalette.ink)
                .help(chat == nil ? L10n.text("У этой рутины нет чата", "This routine has no chat") : L10n.text("Открыть чат последнего запуска", "Open the chat of the latest run"))
            Button { Task { await model.launchJob(job.id) } } label: { Label(L10n.text("Запустить", "Run now"), systemImage: "play.fill") }
                .buttonStyle(DeskButtonStyle(compact: true)).disabled(blocker != nil).foregroundStyle(blocker != nil ? DeskPalette.muted : DeskPalette.ink)
                .help(blocker ?? L10n.text("Запустить сейчас, не дожидаясь расписания", "Run now without waiting for the schedule"))
        }
    }

    private func nextRun(_ job: ManagedJob) -> String {
        if job.isManual { return L10n.text("вручную", "manual") }
        guard job.enabled else { return L10n.text("на паузе", "paused") }
        return job.nextRun.map { L10n.text("следующий: ", "next: ") + L10n.date($0) } ?? L10n.text("следующего запуска нет", "no next run")
    }
}

/// One line about a project's verification queue: what builds, how many wait and what needs a check in the app.
struct BuildQueueStrip: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var observer: VerificationQueueObserver
    let project: Project
    let showsProject: Bool

    /// The chosen project shows its queue even when it is idle; the common page lists only queues with work.
    static func projects(model: DeskModel, only selected: Project?) -> [Project] {
        model.state.visibleProjects.filter { project in
            guard selected == nil || selected?.id == project.id, let summary = summary(model.verificationObserver.snapshots[project.path]) else { return false }
            return selected != nil || !summary.isIdle || restartPending(project, model: model)
        }
    }

    private static func summary(_ snapshot: ProjectVerificationSnapshot?) -> VerificationStatus.Summary? {
        snapshot.flatMap { $0.status?.summary(forceReleasedSlotIDs: $0.forceReleasedSlotIDs, removedWaitlistIDs: $0.removedWaitlistIDs) }
    }
    private static func restartPending(_ project: Project, model: DeskModel) -> Bool {
        model.restartRequested && model.verificationObserver.runningBuild.hostProject(in: model)?.id == project.id
    }

    var body: some View {
        Button { ProjectVerificationWindow.show(path: project.path, model: model) } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "hammer.fill").font(.ui(size: 11, weight: .semibold)).foregroundStyle(DeskPalette.accent).frame(width: 12)
                VStack(alignment: .leading, spacing: 3) {
                    Text([L10n.text("Очередь сборки", "Build queue"), showsProject ? project.name : nil].compactMap { $0 }.joined(separator: " · "))
                        .font(.ui(.body).weight(.medium)).foregroundStyle(DeskPalette.ink)
                    Text(verbatim: line).font(.ui(.caption)).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.ui(.caption).weight(.semibold)).foregroundStyle(.tertiary)
            }.accessibilityElement(children: .combine)
        }
        .buttonStyle(OverviewCardStyle(wash: DeskPalette.accentWash))
        .help(L10n.text("Открыть очередь проверок", "Open the verification queue"))
    }

    private var line: String {
        guard let summary = Self.summary(observer.snapshots[project.path]) else { return "" }
        var parts: [String] = []
        if let current = summary.current { parts.append("\(current.stage): \(current.title)") }
        if summary.waiting > 0 { parts.append(L10n.text("ждут: \(summary.waiting)", "waiting: \(summary.waiting)")) }
        if summary.needsLiveCheck > 0 { parts.append(L10n.text("нужна проверка в приложении: \(summary.needsLiveCheck)", "need a check in the app: \(summary.needsLiveCheck)")) }
        if Self.restartPending(project, model: model) { parts.append(L10n.text("ждёт перезапуска приложения", "waiting for the app restart")) }
        return parts.isEmpty ? L10n.text("Свободна", "Free") : parts.joined(separator: " · ")
    }
}
