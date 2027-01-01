import AgentContract
import AppCore
import AppKit
import AppTranscript
import SwiftUI

/// Where the user is in the review. Decided entries leave the live list, so the order they were first seen in is kept here.
struct AutonomyDecisionQueue: Equatable {
    private(set) var order: [String] = []
    /// Decided or skipped in this review.
    private(set) var passed: Set<String> = []
    private(set) var currentID: String?
    /// From 1.
    var position: Int { currentID.flatMap(order.firstIndex).map { $0 + 1 } ?? order.count }

    /// New entries join at the end, so nothing jumps in front of what the user reads.
    /// Obsolete entries that were neither decided nor skipped here leave `order` so the progress stays accurate.
    mutating func update(live: [String]) {
        let liveSet = Set(live)
        order.removeAll { !liveSet.contains($0) && !passed.contains($0) && $0 != currentID }
        order += live.filter { !order.contains($0) }
        if currentID.map({ !liveSet.contains($0) }) ?? true { advance(live) }
    }
    /// Does nothing when the review has already moved on.
    mutating func pass(_ id: String, live: [String]) {
        passed.insert(id)
        if currentID == id { advance(live) }
    }
    /// Moves to the live neighbour without deciding anything; stays at both ends.
    mutating func step(_ offset: Int, live: [String]) {
        let shown = order.filter(live.contains)
        guard let index = currentID.flatMap(shown.firstIndex), shown.indices.contains(index + offset) else { return }
        currentID = shown[index + offset]
    }
    private mutating func advance(_ live: [String]) {
        let start = currentID.flatMap(order.firstIndex).map { $0 + 1 } ?? 0
        currentID = (order[start...] + order[..<start]).first { live.contains($0) && !passed.contains($0) }
    }
}

/// The review of everything that waits for the user, one decision at a time. Texts of the backlog, of incidents and of models are
/// untrusted: they get inline formatting at most, and never a link.
struct AutonomyDecisionsModalView: View {
    let model: WorkspaceModel
    @ObservedObject var grooming: AutonomyBacklogGroomingRuntime
    let intake: AutonomyIncidentIntake
    var projectID: UUID?
    @Environment(\.dismiss) private var dismiss
    @State private var queue = AutonomyDecisionQueue()
    /// The option picked for each question, by `answerKey`; without one, the recommendation counts.
    @State private var answers: [String: [Int: Int]] = [:]
    @State private var errors: [String: String] = [:]
    /// What happened to the item that was just handed to the coordinator; it has left the review.
    @State private var notice: String?
    @State private var busy: Set<String> = []
    @State private var questions: [String: String] = [:]
    /// Messages sent to the coordinator from here, by entry.
    @State private var asked: [String: [AutonomyDecisionDiscussion.Question]] = [:]
    @State private var sending = false
    @FocusState private var questionFocused: Bool
    private static let maximumDots = 12

    var body: some View {
        let items = model.autonomyDecisionItems(projectID: projectID)
        let live = items.map(\.id)
        VStack(spacing: 0) {
            if let item = items.first(where: { $0.id == queue.currentID }) {
                topBar { pills(item) }
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: .ui(16)) {
                        switch item {
                        case .backlog(let entry, _): backlogBody(entry)
                        case .incident(let incident): incidentBody(incident)
                        }
                        if let sent = asked[item.id] {
                            AutonomyDecisionDiscussion(transcript: model.coordinator.transcript, questions: sent, openCoordinator: openCoordinator)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.ui(20))
                    .background(OverlayScrollers())
                }
                .id(item.id)
                Divider()
                VStack(alignment: .leading, spacing: .ui(10)) {
                    noticeBanner
                    if let error = errors[item.id] {
                        Text(verbatim: error).font(.ui(.caption)).foregroundStyle(AppPalette.problemInk).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    questionBar(item)
                    footer(item, live: live)
                }
                .padding(.horizontal, .ui(20)).padding(.vertical, .ui(14))
            } else {
                topBar { EmptyView() }
                Divider()
                noticeBanner.padding(.horizontal, .ui(20)).padding(.top, .ui(14))
                finished(remaining: items.count)
            }
        }
        .frame(minWidth: 560, idealWidth: 680, maxWidth: .infinity, minHeight: 460, idealHeight: 580, maxHeight: .infinity)
        .background(DecisionsModalDismissMonitor { dismiss() })
        .onChange(of: live, initial: true) { _, live in queue.update(live: live) }
        .task(id: projectID) { await model.reconcileBacklogDecisionCards(projectID: projectID) }
    }

    @ViewBuilder private var noticeBanner: some View {
        if let notice {
            Text(verbatim: notice).font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, .ui(12)).padding(.vertical, .ui(8))
                .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: Top bar

    private func topBar(@ViewBuilder leading: () -> some View) -> some View {
        HStack(alignment: .center, spacing: .ui(12)) {
            WrapLayout(spacing: .ui(6)) { leading() }.frame(maxWidth: .infinity, alignment: .leading)
            if queue.currentID != nil {
                VStack(alignment: .trailing, spacing: .ui(4)) {
                    Text(verbatim: Self.progressTitle(queue.position, of: queue.order.count)).font(.ui(.caption).weight(.medium)).monospacedDigit()
                        .foregroundStyle(AppPalette.muted)
                    if (2...Self.maximumDots).contains(queue.order.count) { dots }
                }.fixedSize()
            }
            Button { dismiss() } label: { Image(systemName: "xmark").font(.ui(.callout).weight(.semibold)).foregroundStyle(AppPalette.muted) }
                .buttonStyle(AppButtonStyle(kind: .text, compact: true)).keyboardShortcut(.cancelAction)
                .help(L10n.text("Закрыть", "Close")).accessibilityLabel(L10n.text("Закрыть", "Close"))
        }
        .padding(.leading, .ui(20)).padding(.trailing, .ui(12)).padding(.vertical, .ui(12))
    }

    private var dots: some View {
        HStack(spacing: .ui(4)) {
            ForEach(queue.order, id: \.self) { id in
                Circle().fill(id == queue.currentID ? AppPalette.accent : queue.passed.contains(id) ? AppPalette.muted : AppPalette.borderStrong)
                    .frame(width: .ui(6), height: .ui(6))
            }
        }.accessibilityHidden(true)
    }

    static func progressTitle(_ position: Int, of count: Int, language: AppLanguage = L10n.language) -> String {
        L10n.text("Решение \(position) из \(count)", "Decision \(position) of \(count)", language: language)
    }

    @ViewBuilder private func pills(_ item: AutonomyDecisionItem) -> some View {
        switch item {
        case .backlog(let entry, let isReady):
            pill(entry.projectName)
            if let effort = entry.spec?.effort ?? entry.item.effort { pill(AutonomyDecisionsView.effortTitle(effort)) }
            OverviewTag(title: isReady ? L10n.text("Готово к запуску", "Ready to launch") : L10n.text("Бэклог", "Backlog"), tone: isReady ? .neutral : .attention)
        case .incident(let incident):
            pill(projectName(incident))
            AutonomyIncidentsView.tag(incident)
            pill(incident.kind == .unexpectedRestart ? L10n.text("Неожиданный перезапуск", "Unexpected restart") : L10n.text("Инцидент", "Incident"))
        }
    }

    /// Unlike `OverviewChip`, a long name is cut instead of pushing the others away.
    private func pill(_ text: String, systemImage: String? = nil, ink: Color = AppPalette.inkSoft, fill: Color = AppPalette.subtle) -> some View {
        HStack(spacing: .ui(4)) {
            if let systemImage { Image(systemName: systemImage).font(.ui(.caption2)) }
            Text(verbatim: text).font(.ui(.caption).weight(.medium)).lineLimit(1).truncationMode(.middle)
        }
        .foregroundStyle(ink)
        .padding(.horizontal, .ui(8)).padding(.vertical, .ui(2)).background(fill, in: Capsule()).help(Text(verbatim: text))
    }

    private func projectName(_ incident: AutonomyIncident) -> String { incident.projectID.flatMap(model.project)?.name ?? "Switchboard" }

    // MARK: Backlog

    @ViewBuilder private func backlogBody(_ entry: AutonomyBacklogDecisionEntry) -> some View {
        let place = [entry.item.section, entry.item.file].compactMap(\.self).joined(separator: " · ")
        VStack(alignment: .leading, spacing: .ui(4)) {
            title(entry.item.title)
            if !place.isEmpty { Text(verbatim: place).font(.ui(.caption)).foregroundStyle(AppPalette.muted).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
        }
        let details = entry.item.details ?? ""
        if let summary = entry.spec?.summary, !summary.isEmpty {
            formatted(summary)
            if !details.isEmpty, details != summary {
                DisclosureGroup(L10n.text("Исходное описание", "Original details")) {
                    formatted(details).foregroundStyle(AppPalette.inkSoft).padding(.top, .ui(6))
                }.font(.ui(.callout)).disclosureGroupStyle(PointerDisclosureStyle())
            }
        } else if !details.isEmpty {
            formatted(details)
        }
        ForEach(Array((entry.spec?.decisionQuestions ?? []).enumerated()), id: \.offset) { index, question in
            questionCard(question, selected: Self.selectedOption(question, answer: answers[Self.answerKey(entry)]?[index])) {
                answers[Self.answerKey(entry), default: [:]][index] = $0
            }
        }
        let badges = AutonomyDecisionsView.badges(entry), files = entry.spec?.predictedFiles ?? []
        let protectedSet = Set(entry.protectedFiles)
        if !badges.isEmpty || !files.isEmpty {
            VStack(alignment: .leading, spacing: .ui(6)) {
                if !badges.isEmpty {
                    WrapLayout(spacing: .ui(6)) { ForEach(badges, id: \.self) { pill($0, ink: AppPalette.attentionInk, fill: AppPalette.attentionWash) } }
                }
                if !files.isEmpty {
                    Text(L10n.text("Файлы", "Files")).font(.ui(.caption).weight(.semibold)).foregroundStyle(AppPalette.muted)
                    WrapLayout(spacing: .ui(6)) {
                        ForEach(files, id: \.self) { file in
                            if protectedSet.contains(file) {
                                pill(file, systemImage: "lock.fill", ink: AppPalette.attentionInk, fill: AppPalette.attentionWash)
                                    .help(L10n.text("Защищённый файл: автономный агент не может менять его без пользователя.",
                                                    "Protected file: an autonomous agent cannot change it without the user."))
                            } else {
                                pill(file)
                            }
                        }
                    }
                }
            }
        }
    }

    private func questionCard(_ question: AutonomyDecisionQuestion, selected: Int?, select: @escaping (Int) -> Void) -> some View {
        let recommended = Self.recommendedOption(question)
        return VStack(alignment: .leading, spacing: .ui(8)) {
            formatted(question.question).fontWeight(.semibold)
            ForEach(Array(question.options.enumerated()), id: \.offset) { index, option in
                let isSelected = index == selected, shape = RoundedRectangle(cornerRadius: 10)
                Button { select(index) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: .ui(10)) {
                        Image(systemName: isSelected ? "largecircle.fill.circle" : "circle").foregroundStyle(isSelected ? AppPalette.accentDeep : AppPalette.muted)
                        Text(Self.inlineMarkdown(option)).font(.ui(.body)).foregroundStyle(AppPalette.ink).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        if index == recommended {
                            Text(L10n.text("Рекомендовано", "Recommended")).font(.ui(.caption).weight(.semibold)).foregroundStyle(AppPalette.accentDeep).lineLimit(1).fixedSize()
                        }
                    }
                    .padding(.horizontal, .ui(12)).padding(.vertical, .ui(9))
                    .background(isSelected ? AppPalette.accentWash : AppPalette.subtle, in: shape)
                    .overlay(shape.strokeBorder(isSelected ? AppPalette.accent : AppPalette.border))
                    .contentShape(shape)
                }
                .buttonStyle(PointerButtonStyle(base: .plain)).accessibilityAddTraits(isSelected ? .isSelected : [])
            }
            // An advice that names none of the options is text of its own.
            if recommended == nil, let recommendation = question.recommendation, !recommendation.isEmpty {
                formatted(L10n.text("Рекомендация: ", "Recommendation: ") + recommendation).foregroundStyle(AppPalette.inkSoft)
            }
        }
    }

    /// Another content of the item may ask other questions.
    private static func answerKey(_ entry: AutonomyBacklogDecisionEntry) -> String { entry.id + entry.item.contentHash }

    static func recommendedOption(_ question: AutonomyDecisionQuestion) -> Int? {
        func key(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        return question.recommendation.flatMap { recommendation in question.options.firstIndex { key($0) == key(recommendation) } }
    }
    static func selectedOption(_ question: AutonomyDecisionQuestion, answer: Int?) -> Int? {
        answer.flatMap { question.options.indices.contains($0) ? $0 : nil } ?? recommendedOption(question)
    }

    /// What goes into the backlog item with `ready`; nil without a chosen option. The limits keep five answers under the 4,000 bytes of `backlog.py`.
    static func decisionNote(_ questions: [AutonomyDecisionQuestion], answers: [Int: Int], language: AppLanguage = L10n.language) -> String? {
        let chosen = questions.enumerated().compactMap { index, question in
            selectedOption(question, answer: answers[index]).map { "\(question.question.prefix(150)) → \(question.options[$0].prefix(150))" }
        }
        return chosen.isEmpty ? nil : L10n.text("Решение: ", "Decision: ", language: language) + chosen.joined(separator: "; ")
    }

    // MARK: Incident

    @ViewBuilder private func incidentBody(_ incident: AutonomyIncident) -> some View {
        VStack(alignment: .leading, spacing: .ui(4)) {
            title(AutonomyIncidentsView.title(incident.kind))
            Text(verbatim: incidentCaption(incident)).font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize(horizontal: false, vertical: true)
        }
        formatted(incident.detail ?? incident.code)
        if let planID = WorkspaceModel.unexpectedRestartPlanID(from: incident.code) {
            let reason = model.handoffPlanControl(for: planID).pausedReason
            card(L10n.text("План", "Plan")) {
                Text(verbatim: model.handoffPlan(id: planID)?.title ?? planID).font(.ui(.body).weight(.medium)).foregroundStyle(AppPalette.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: reason?.localizedDescription() ?? L10n.text("План сейчас не на паузе.", "The plan is not paused now."))
                    .font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).fixedSize(horizontal: false, vertical: true)
            }
        }
        if let outcome = incident.diagnosis?.outcome {
            card(L10n.text("Диагноз", "Diagnosis")) { formatted(AutonomyIncidentsView.diagnosisText(outcome)) }
        }
    }

    private func incidentCaption(_ incident: AutonomyIncident) -> String {
        var parts = [incident.lastSeen.formatted(date: .abbreviated, time: .shortened)]
        if incident.occurrences > 1 { parts.append(L10n.text("повторялось: \(incident.occurrences)", "seen \(incident.occurrences) times")) }
        if let state = AutonomyIncidentsView.stateLabel(incident.state) { parts.append(state) }
        return parts.joined(separator: " · ")
    }

    private func card(_ heading: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            Text(verbatim: heading).font(.ui(.caption).weight(.semibold)).foregroundStyle(AppPalette.muted)
            content()
        }
        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.ui(12))
        .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: Text

    private func title(_ text: String) -> some View {
        Text(Self.inlineMarkdown(text)).font(.ui(.title2).weight(.bold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }
    private func formatted(_ text: String) -> some View {
        Text(Self.inlineMarkdown(text)).font(.ui(.body)).lineSpacing(.ui(3)).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Bold, italics, code and list bullets of an untrusted text. Links and images lose their targets, HTML stays visible as text,
    /// and a text that cannot be parsed is shown as it is.
    static func inlineMarkdown(_ text: String) -> AttributedString {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let body = line.drop { $0 == " " || $0 == "\t" }
            guard body.hasPrefix("- ") || body.hasPrefix("* ") else { return String(line) }
            return line[..<body.startIndex] + "• " + body.dropFirst(2)
        }
        guard var result = try? AttributedString(markdown: lines.joined(separator: "\n"), options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else {
            return AttributedString(text)
        }
        result.link = nil
        result.imageURL = nil
        return result
    }

    // MARK: Questions to the coordinator

    private func questionBar(_ item: AutonomyDecisionItem) -> some View {
        let text = Binding { questions[item.id] ?? "" } set: { questions[item.id] = $0 }
        let isEmpty = text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(spacing: .ui(8)) {
            TextField(L10n.text("Задай уточняющий вопрос или поправь решение…", "Ask a clarifying question or tweak this decision..."), text: text, axis: .vertical)
                .textFieldStyle(.plain).font(.ui(.body)).lineLimit(1...3).focused($questionFocused).onSubmit { ask(text.wrappedValue, item) }
            Button { ask(text.wrappedValue, item) } label: {
                if sending { ProgressView().uiSmallSpinner() } else {
                    Image(systemName: "arrow.up.circle.fill").font(.ui(.title2)).foregroundStyle(isEmpty ? AppPalette.muted : AppPalette.accentDeep)
                }
            }
            .buttonStyle(PointerButtonStyle(base: .plain)).disabled(sending || isEmpty)
            .help(L10n.text("Спросить координатора", "Ask the coordinator")).accessibilityLabel(L10n.text("Спросить координатора", "Ask the coordinator"))
        }
        .padding(.horizontal, .ui(12)).padding(.vertical, .ui(8)).modifier(AppFieldChrome(focused: questionFocused))
    }

    private func ask(_ question: String, _ item: AutonomyDecisionItem) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sending, !question.isEmpty else { return }
        let subject: String, project: String, context: [String]
        switch item {
        case .backlog(let entry, _):
            subject = entry.item.title; project = entry.projectName
            context = [entry.spec?.summary ?? entry.item.details ?? ""]
                + (entry.spec?.decisionQuestions ?? []).map { AutonomyDecisionsView.questionText($0, language: AutonomyBacklogGroomer.decisionLanguage) }
        case .incident(let incident):
            subject = AutonomyIncidentsView.title(incident.kind); project = projectName(incident)
            context = [incident.code, incident.detail ?? "", incident.diagnosis.map { AutonomyIncidentsView.diagnosisText($0.outcome) } ?? ""]
        }
        sending = true; errors[item.id] = nil
        Task {
            defer { sending = false }
            if let id = await model.coordinator.sendDecisionQuestion(question, subject: subject, projectName: project, context: context) {
                asked[item.id, default: []].append(.init(id: id, text: question))
                // The user may already be writing the next one.
                if questions[item.id]?.trimmingCharacters(in: .whitespacesAndNewlines) == question { questions[item.id] = nil }
            } else {
                errors[item.id] = L10n.text("Вопрос не отправлен: координатор сейчас недоступен.", "The question was not sent: the coordinator is unavailable now.")
            }
        }
    }

    private func openCoordinator() {
        dismiss()
        model.coordinator.open()
        model.coordinator.focusComposer()
    }

    // MARK: Footer

    private func footer(_ item: AutonomyDecisionItem, live: [String]) -> some View {
        HStack(alignment: .bottom, spacing: .ui(12)) {
            WrapLayout(spacing: .ui(4)) {
                Button(L10n.text("Пропустить пока", "Skip for later")) { queue.pass(item.id, live: live) }
                    .buttonStyle(AppButtonStyle(kind: .text, compact: true))
                switch item {
                case .backlog(let entry, _):
                    Button(L10n.text("Закрыть задачу", "Close item")) { apply(.close(resolution: nil), to: entry, item) }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
                        .help(L10n.text("Задача закроется в бэклоге и не запустится.", "The item is closed in the backlog and does not start."))
                    Button(L10n.text("Отложить", "Defer")) { apply(.deferItem, to: entry, item) }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
                    Button(L10n.text("Ждёт других", "Waiting external")) { apply(.waitingExternal, to: entry, item) }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
                        .help(L10n.text("Задача ждёт не тебя. Здесь она больше не появится.", "The item waits for someone else and leaves this list."))
                case .incident(let incident):
                    Button(L10n.text("Скрыть", "Dismiss")) { intake.dismiss(incident.id); queue.pass(item.id, live: live) }
                        .buttonStyle(AppButtonStyle(kind: .text, compact: true))
                        .help(L10n.text("Закрыть запись. Если сбой повторится, появится новая.", "Close this entry. If the problem happens again, a new one appears."))
                    if let chat = incident.chatID.flatMap(model.chat) {
                        Button(L10n.text("Открыть чат", "Open chat")) { dismiss(); Task { await model.openChat(chat) } }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: .ui(8)) { primaryActions(item) }.fixedSize()
        }
        .disabled(busy.contains(item.id))
    }

    @ViewBuilder private func primaryActions(_ item: AutonomyDecisionItem) -> some View {
        switch item {
        case .backlog(let entry, _) where outcome(entry) != .ready:
            primary(Self.outcomeTitle(outcome(entry))) { apply(outcome(entry), to: entry, item) }
                .help(L10n.text("Выполнит выбранный вариант. Задача не запустится.", "Does what you picked. The item does not start."))
        case .backlog(let entry, _) where entry.protection == .confirmedProtected:
            primary(L10n.text("Запустить через координатора", "Run via Coordinator")) { runViaCoordinator(entry, item) }
                .help(L10n.text("Задача меняет защищённые файлы, поэтому сама она не запустится. Координатор получит её и подготовит запуск.",
                                "The item changes protected files, so it does not start by itself. The coordinator gets it and prepares the launch."))
        case .backlog(let entry, _):
            primary(Self.outcomeTitle(.ready)) { apply(.ready, to: entry, item) }
                .help(AutonomyDecisionsView.readyHelp(model.project(entry.projectID)?.resolvedAutonomyMode ?? .off))
        case .incident(let incident):
            if incident.state == .installedUnpublished, let repair = model.autonomyBacklogExecutor.repairRun(incident.id) {
                Button(L10n.text("Откатить на прошлую сборку", "Revert to previous build")) { run(item) { try await model.autonomyBacklogExecutor.revertToPreviousBuild(repair.runID) } }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink)
                primary(L10n.text("Повторить публикацию", "Retry publish")) { run(item) { try await model.autonomyBacklogExecutor.retryUnpublishedPublish(repair.runID) } }
            } else if let planID = AutonomyIncidentsView.resumablePlanID(incident, in: model) {
                primary(L10n.text("Продолжить план", "Resume plan")) { run(item) { try AutonomyIncidentsView.resumePlan(planID, in: model) } }
            } else {
                primary(L10n.text("Спросить координатора", "Ask Coordinator")) {
                    let typed = (questions[item.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let fallback = L10n.text("Что произошло и что мне сделать?", "What happened, and what should I do?", language: AutonomyBacklogGroomer.decisionLanguage)
                    ask(typed.isEmpty ? fallback : typed, item)
                }.disabled(sending)
            }
        }
    }

    private func primary(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).buttonStyle(AppButtonStyle(kind: .primary, compact: true)).keyboardShortcut(.return, modifiers: .command)
    }

    private func runViaCoordinator(_ entry: AutonomyBacklogDecisionEntry, _ item: AutonomyDecisionItem) {
        let note = Self.decisionNote(entry.spec?.decisionQuestions ?? [], answers: answers[Self.answerKey(entry)] ?? [:])
        run(item) { notice = Self.handoverNotice(isQueued: try await model.runBacklogItemViaCoordinator(entry, note: note)) }
    }
    static func handoverNotice(isQueued: Bool, language: AppLanguage = L10n.language) -> String {
        isQueued ? L10n.text("Координатор занят. Задача в очереди и уйдёт к нему после текущего ответа.", "The coordinator is busy. The item is queued and goes out after the current reply.", language: language)
            : L10n.text("Задача передана координатору.", "The item was handed to the coordinator.", language: language)
    }

    /// What the picked options do. Keep the wiki/backlog.md decision marker in English.
    private func note(_ entry: AutonomyBacklogDecisionEntry) -> String? {
        Self.decisionNote(entry.spec?.decisionQuestions ?? [], answers: answers[Self.answerKey(entry)] ?? [:], language: .english)
    }
    private func outcome(_ entry: AutonomyBacklogDecisionEntry) -> AutonomyDecisionOutcome {
        AutonomyDecisionOutcome(entry.spec?.decisionQuestions ?? [], answers: answers[Self.answerKey(entry)] ?? [:], note: note(entry))
    }
    static func outcomeTitle(_ outcome: AutonomyDecisionOutcome, language: AppLanguage = L10n.language) -> String {
        switch outcome {
        case .ready: L10n.text("Одобрить и дальше →", "Approve & Next →", language: language)
        case .close: L10n.text("Закрыть задачу и дальше →", "Close Item & Next →", language: language)
        case .deferItem: L10n.text("Отложить и дальше →", "Defer & Next →", language: language)
        case .waitingExternal: L10n.text("Ждёт других, дальше →", "Waiting External & Next →", language: language)
        }
    }

    private func apply(_ outcome: AutonomyDecisionOutcome, to entry: AutonomyBacklogDecisionEntry, _ item: AutonomyDecisionItem) {
        let note = note(entry)
        run(item) {
            do { try await model.applyBacklogDecision(entry, outcome, detailsAppend: note) } catch {
                // Most likely the file has changed, so the review shows an old state.
                model.reconcileAutonomyBacklogGrooming()
                throw error
            }
        }
    }

    private func run(_ item: AutonomyDecisionItem, _ action: @escaping () async throws -> Void) {
        guard busy.insert(item.id).inserted else { return }
        errors[item.id] = nil; notice = nil
        Task {
            defer { busy.remove(item.id) }
            do {
                try await action()
                queue.pass(item.id, live: model.autonomyDecisionItems(projectID: projectID).map(\.id))
            } catch { errors[item.id] = error.localizedDescription }
        }
    }

    private func finished(remaining: Int) -> some View {
        VStack(spacing: .ui(10)) {
            Image(systemName: "checkmark.circle").font(.system(size: .ui(34))).foregroundStyle(AppPalette.positive).accessibilityHidden(true)
            Text(L10n.text("Разбор закончен", "Review finished")).font(.ui(.title3).weight(.semibold)).foregroundStyle(AppPalette.ink)
            if remaining > 0 {
                Text(L10n.text("Ещё ждут решения: \(remaining)", "Still waiting: \(remaining)")).font(.ui(.callout)).monospacedDigit().foregroundStyle(AppPalette.muted)
            }
            Button(L10n.text("Закрыть", "Close")) { dismiss() }.buttonStyle(AppButtonStyle(kind: .primary)).keyboardShortcut(.defaultAction)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The user's questions about one decision and the coordinator's latest words on each.
struct AutonomyDecisionDiscussion: View {
    struct Question: Identifiable, Equatable {
        /// The ID of its message in the coordinator chat.
        let id: String
        let text: String
    }
    @ObservedObject var transcript: TranscriptPresentation
    let questions: [Question]
    let openCoordinator: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: .ui(8)) {
            HStack {
                Text(L10n.text("Обсуждение с координатором", "Discussion with the coordinator")).font(.ui(.caption).weight(.semibold)).foregroundStyle(AppPalette.muted)
                Spacer()
                Button(L10n.text("Открыть в координаторе", "Open in Coordinator"), action: openCoordinator).buttonStyle(AppButtonStyle(kind: .text, compact: true))
            }
            ForEach(questions) { question in
                Text(verbatim: question.text).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
                if let reply = Self.reply(to: question.id, in: transcript.items) {
                    Text(AutonomyDecisionsModalView.inlineMarkdown(reply)).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).lineLimit(12)
                } else {
                    Text(L10n.text("Ждём ответа…", "Waiting for a reply…")).font(.ui(.callout)).foregroundStyle(AppPalette.muted)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.ui(12))
        .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 10))
    }

    /// The last assistant message before the next message of the user.
    static func reply(to id: String, in items: [TranscriptItem]) -> String? {
        guard let start = items.lastIndex(where: { $0.id == id }) else { return nil }
        return items[(start + 1)...].prefix { $0.kind != "user" }.last { $0.kind == "assistant" && !$0.text.isEmpty }?.text
    }
}

/// Dismissal rules for `AutonomyDecisionsModalView`: Escape and clicking on the dimmed parent window backdrop.
enum AutonomyDecisionsModalDismiss {
    static let escapeKeyCode: UInt16 = 53

    /// Escape closes the modal unless a child sheet/popover or active IME composition owns it.
    static func shouldDismissOnKeyDown(keyCode: UInt16, isRepeat: Bool, modifiers: NSEvent.ModifierFlags,
                                       inModalOrParent: Bool, covered: Bool, hasMarkedText: Bool) -> Bool {
        keyCode == escapeKeyCode && !isRepeat && modifiers.intersection([.command, .option, .control, .shift]).isEmpty
            && inModalOrParent && !covered && !hasMarkedText
    }

    /// A left-click on the dimmed parent window outside the modal sheet dismisses it,
    /// unless a child sheet or popover is open on top of the modal.
    static func shouldDismissOnBackdropClick(isParentWindow: Bool, locationInParent: CGPoint,
                                             parentContentRect: CGRect, covered: Bool) -> Bool {
        isParentWindow && !covered && parentContentRect.contains(locationInParent)
    }
}

/// Watches Escape and clicks on the parent window backdrop while the Decisions sheet is open.
private struct DecisionsModalDismissMonitor: NSViewRepresentable {
    let onDismiss: () -> Void

    final class MonitorView: NSView {
        var onDismiss: (() -> Void)?
        /// Only the main thread changes it; `deinit` reads it when nobody else can.
        private nonisolated(unsafe) var monitor: Any?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
                guard let self, let window = self.window else { return event }
                if self.shouldDismiss(event, modalWindow: window) {
                    self.onDismiss?()
                    return nil
                }
                return event
            }
        }

        private func isCovered(_ window: NSWindow) -> Bool {
            window.attachedSheet != nil
                || window.childWindows?.contains { $0.isVisible && $0.className.contains("Popover") } == true
        }

        private func shouldDismiss(_ event: NSEvent, modalWindow: NSWindow) -> Bool {
            let parent = modalWindow.sheetParent
            let covered = isCovered(modalWindow)
            switch event.type {
            case .keyDown:
                let inModalOrParent = event.window === modalWindow || (parent != nil && event.window === parent)
                let hasMarkedText = (modalWindow.firstResponder as? NSTextView)?.hasMarkedText() == true
                return AutonomyDecisionsModalDismiss.shouldDismissOnKeyDown(
                    keyCode: event.keyCode, isRepeat: event.isARepeat, modifiers: event.modifierFlags,
                    inModalOrParent: inModalOrParent, covered: covered, hasMarkedText: hasMarkedText
                )
            case .leftMouseDown:
                guard let parent else { return false }
                return AutonomyDecisionsModalDismiss.shouldDismissOnBackdropClick(
                    isParentWindow: event.window === parent, locationInParent: event.locationInWindow,
                    parentContentRect: parent.contentLayoutRect, covered: covered
                )
            default:
                return false
            }
        }
    }

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.onDismiss = onDismiss
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onDismiss = onDismiss
    }
}
