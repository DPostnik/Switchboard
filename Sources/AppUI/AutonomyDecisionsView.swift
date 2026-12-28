import AppCore
import AppTranscript
import SwiftUI

/// One entry of the queue that the user goes through in `AutonomyDecisionsModalView`.
enum AutonomyDecisionItem: Identifiable, Equatable {
    case incident(AutonomyIncident)
    /// `isReady`: the groomer left nothing to decide but the start itself.
    case backlog(AutonomyBacklogDecisionEntry, isReady: Bool)

    var id: String {
        switch self {
        case .incident(let incident): "incident:" + incident.id.uuidString
        case .backlog(let entry, _): "backlog:" + entry.id
        }
    }
    var isIncident: Bool { if case .incident = self { true } else { false } }

    /// Incidents that wait for the user; the app works on the others by itself.
    static func isDecisionIncident(_ incident: AutonomyIncident) -> Bool {
        incident.kind == .unexpectedRestart || incident.state == .quarantined || incident.state == .installedUnpublished
    }

    /// Plans paused by a crash first, then the other incidents, then the backlog. Nil `projectID`: all projects.
    @MainActor static func decisionItems(grooming: AutonomyBacklogGroomingRuntime, intake: AutonomyIncidentIntake, projectID: UUID?) -> [AutonomyDecisionItem] {
        let incidents = intake.incidents.filter { (projectID == nil || $0.projectID == projectID) && isDecisionIncident($0) }
        func backlog(_ entries: [AutonomyBacklogDecisionEntry], isReady: Bool) -> [AutonomyDecisionItem] {
            entries.filter { projectID == nil || $0.projectID == projectID }.map { .backlog($0, isReady: isReady) }
        }
        return (incidents.filter { $0.kind == .unexpectedRestart } + incidents.filter { $0.kind != .unexpectedRestart }).map { .incident($0) }
            + backlog(grooming.decisions, isReady: false) + backlog(grooming.groomerReady, isReady: true)
    }
}

/// What waits for the user at the top of the Overview page, for all projects or one: a single banner that opens the review
/// (`AutonomyDecisionsModalView`), and below it the auto-ready items and duplicate titles. Texts of the backlog are shown as plain text.
struct AutonomyDecisionsView: View {
    let model: WorkspaceModel
    @ObservedObject var grooming: AutonomyBacklogGroomingRuntime
    @ObservedObject var executor: AutonomyBacklogExecutor
    let intake: AutonomyIncidentIntake
    var projectID: UUID?
    @State private var errors: [String: String] = [:]
    @State private var busy: Set<String> = []
    @State private var isReviewing = false
    static var maxHeight: CGFloat { .ui(320) }

    init(model: WorkspaceModel, grooming: AutonomyBacklogGroomingRuntime, executor: AutonomyBacklogExecutor? = nil, intake: AutonomyIncidentIntake? = nil, projectID: UUID? = nil) {
        self.model = model; self.grooming = grooming; self.executor = executor ?? model.autonomyBacklogExecutor
        self.intake = intake ?? model.autonomyIntake; self.projectID = projectID
    }

    var body: some View {
        let items = AutonomyDecisionItem.decisionItems(grooming: grooming, intake: intake, projectID: projectID)
        let autoReady = model.autoReadyOverviewItems(projectID: projectID)
        let duplicates = grooming.duplicateWarnings.filter { projectID == nil || $0.projectID == projectID }
        // The sheet belongs to this view, so the view stays while the last decision leaves the list.
        if !items.isEmpty || !autoReady.isEmpty || !duplicates.isEmpty || isReviewing {
            BoundedVerticalScroll(maxHeight: Self.maxHeight) {
                VStack(alignment: .leading, spacing: .ui(12)) {
                    if !items.isEmpty { trigger(items) }
                    if !autoReady.isEmpty {
                        section(Self.autoReadyTitle(), autoReady, content: autoReadyRow)
                    }
                    if !duplicates.isEmpty { section(Self.duplicateTitle(), duplicates, content: duplicateRow) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .sheet(isPresented: $isReviewing) {
                AutonomyDecisionsModalView(model: model, grooming: grooming, intake: intake, projectID: projectID).appSheetSurface()
            }
        }
    }

    private func trigger(_ items: [AutonomyDecisionItem]) -> some View {
        let incidents = items.count(where: \.isIncident), title = Self.triggerTitle(items.count)
        let subtitle = Self.triggerSubtitle(backlog: items.count - incidents, incidents: incidents)
        return HStack(spacing: .ui(10)) {
            Image(systemName: incidents > 0 ? "exclamationmark.triangle.fill" : "checklist").font(.ui(.body))
                .foregroundStyle(incidents > 0 ? AppPalette.problemInk : AppPalette.attentionInk).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: .ui(1)) {
                Text(verbatim: title).font(.ui(.body).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.ink).lineLimit(1)
                Text(verbatim: subtitle).font(.ui(.caption)).monospacedDigit().foregroundStyle(AppPalette.muted).lineLimit(1).truncationMode(.tail)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            Button(L10n.text("Открыть разбор →", "Start Focus Review →")) { isReviewing = true }
                .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).lineLimit(1).fixedSize()
        }
        .padding(.horizontal, .ui(14)).padding(.vertical, .ui(8))
        .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(AppPalette.border))
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .onTapGesture { isReviewing = true }
    }

    static func triggerTitle(_ count: Int, language: AppLanguage = L10n.language) -> String {
        L10n.text("Ждут решения: \(count)", count == 1 ? "1 Decision waiting" : "\(count) Decisions waiting", language: language)
    }

    static func triggerSubtitle(backlog: Int, incidents: Int, language: AppLanguage = L10n.language) -> String {
        var parts: [String] = []
        if incidents > 0 { parts.append(L10n.text("Сбои: \(incidents)", "Incidents: \(incidents)", language: language)) }
        if backlog > 0 { parts.append(L10n.text("Бэклог: \(backlog)", "Backlog: \(backlog)", language: language)) }
        return parts.joined(separator: " · ")
    }

    static func autoReadyTitle(language: AppLanguage = L10n.language) -> String {
        L10n.text("Авто-ready", "Auto-ready", language: language)
    }

    static func autoReadyPhaseTitle(_ phase: AutonomyAutoReadyEntry.Phase, language: AppLanguage = L10n.language) -> String {
        switch phase {
        case .queued: L10n.text("В очереди", "Queued", language: language)
        case .running: L10n.text("Выполняется", "Running", language: language)
        case .finished: L10n.text("Готово", "Finished", language: language)
        }
    }

    static func autoReadyCancelHelp(_ phase: AutonomyAutoReadyEntry.Phase, language: AppLanguage = L10n.language) -> String {
        switch phase {
        case .queued: L10n.text("Вернёт задачу в «Нужно решение».", "Returns the item to Needs a decision.", language: language)
        case .running: L10n.text("Остановит выполнение и вернёт задачу в «Нужно решение».", "Stops the run and returns the item to Needs a decision.", language: language)
        case .finished: L10n.text("Переведёт готовую ветку в ручной ревью без автопубликации.", "Moves the finished branch to manual review without auto-deploy.", language: language)
        }
    }

    static func duplicateTitle(language: AppLanguage = L10n.language) -> String {
        L10n.text("Дубликат заголовка в бэклоге — переименуй для однозначности", "Duplicate backlog title — rename to disambiguate", language: language)
    }

    private func section<Item: Identifiable>(_ title: String, _ items: [Item], @ViewBuilder content: @escaping (Item) -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: title + " · \(items.count)").font(.ui(.callout).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.muted)
                .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            ForEach(items) { item in
                content(item)
                if item.id != items.last?.id { Divider() }
            }
        }
    }

    static func readyHelp(_ mode: ProjectAutonomyMode, language: AppLanguage = L10n.language) -> String {
        mode >= .branchOnly
            ? L10n.text("Задача получит статус `ready` и встанет в очередь: агент сам выполнит её в отдельной ветке.",
                        "The item gets the status `ready` and joins the queue: an agent does it by itself on an isolated branch.", language: language)
            : L10n.text("Задача получит статус `ready`. Запуска не будет.", "The item gets the status `ready`. Nothing starts.", language: language)
    }

    private func autoReadyRow(_ entry: AutonomyAutoReadyEntry) -> some View {
        let isBusy = busy.contains(entry.id)
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(
                    tag: OverviewTag(title: Self.autoReadyPhaseTitle(entry.phase), tone: entry.phase == .running ? .attention : .neutral),
                    caption: [entry.projectName, entry.branch].compactMap(\.self).joined(separator: " · "),
                    chat: nil
                )
                Text(verbatim: entry.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let summary = entry.summary, !summary.isEmpty {
                    Text(verbatim: summary).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                if let error = errors[entry.id] {
                    Text(verbatim: error).font(.ui(.caption)).foregroundStyle(AppPalette.problemInk).fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            if let chatID = entry.chatID, let chat = model.chat(chatID) {
                Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                    .buttonStyle(AppButtonStyle(compact: true)).fixedSize()
            }
            if entry.canCancel {
                Button(L10n.text("Отменить", "Cancel")) { cancelAutoReady(entry) }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).disabled(isBusy).fixedSize()
                    .help(Self.autoReadyCancelHelp(entry.phase))
            }
        }
        .accessibilityLabel(Text(verbatim: entry.title))
    }

    private func cancelAutoReady(_ entry: AutonomyAutoReadyEntry) {
        guard busy.insert(entry.id).inserted else { return }
        errors[entry.id] = nil
        Task {
            defer { busy.remove(entry.id) }
            do { try await executor.cancelAutoReady(itemKey: entry.id) } catch {
                errors[entry.id] = error.localizedDescription
            }
        }
    }

    private func duplicateRow(_ warning: AutonomyBacklogDuplicateWarning) -> some View {
        VStack(alignment: .leading, spacing: .ui(2)) {
            Text(verbatim: warning.title + (warning.count > 1 ? " × \(warning.count)" : "")).font(.ui(.body)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: [warning.projectName, warning.place].filter { !$0.isEmpty }.joined(separator: " · ")).font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(1)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, .ui(8)).accessibilityElement(children: .combine)
    }

    static func reply(_ entry: AutonomyBacklogDecisionEntry, in coordinator: OverviewCoordinator) {
        coordinator.prefillBacklogDecisionReply(projectName: entry.projectName, title: entry.item.title, questions: entry.spec?.decisionQuestions.map(\.question) ?? [])
    }

    static func questionText(_ question: AutonomyDecisionQuestion, language: AppLanguage = L10n.language) -> String {
        var lines = ["• " + question.question]
        if !question.options.isEmpty { lines.append(L10n.text("Варианты: ", "Options: ", language: language) + question.options.joined(separator: " / ")) }
        if let recommendation = question.recommendation { lines.append(L10n.text("Рекомендация: ", "Recommendation: ", language: language) + recommendation) }
        return lines.joined(separator: "\n")
    }

    /// Why the app did not call the item ready by itself.
    static func badges(_ entry: AutonomyBacklogDecisionEntry, language: AppLanguage = L10n.language) -> [String] {
        var badges: [String] = []
        if entry.isUnconfirmedReady { badges.append(L10n.text("[ready] в файле не подтверждён тобой", "[ready] in the file, not confirmed by you", language: language)) }
        switch entry.protection {
        case .confirmedProtected: badges.append(L10n.text("Защищённые файлы", "Protected files", language: language))
        case .suspectedFromText: badges.append(L10n.text("Возможно, защищённые файлы", "Possibly protected files", language: language))
        case .clear: break
        }
        guard let spec = entry.spec else { return badges }
        badges += spec.keychainHints.map { "Keychain: " + $0.service }
        if spec.requiresDevEnvFiles { badges.append(L10n.text("Нужны файлы .env*", "Needs .env* files", language: language)) }
        return badges
    }

    static func effortTitle(_ effort: String, language: AppLanguage = L10n.language) -> String {
        switch effort {
        case "light": L10n.text("Небольшая", "Light", language: language)
        case "medium": L10n.text("Средняя", "Medium", language: language)
        case "heavy": L10n.text("Большая", "Heavy", language: language)
        default: effort
        }
    }
}
