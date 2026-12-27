import AppCore
import AppTranscript
import SwiftUI

/// Backlog items that wait for the user (`AutonomyBacklogGroomingRuntime`) at the top of the Overview page: all of them, or
/// those of one project. Texts of the backlog and of the model are shown as plain text.
struct AutonomyDecisionsView: View {
    let model: WorkspaceModel
    @ObservedObject var grooming: AutonomyBacklogGroomingRuntime
    @ObservedObject var executor: AutonomyBacklogExecutor
    var projectID: UUID?
    @State private var errors: [String: String] = [:]
    @State private var busy: Set<String> = []
    static var maxHeight: CGFloat { .ui(320) }

    init(model: WorkspaceModel, grooming: AutonomyBacklogGroomingRuntime, executor: AutonomyBacklogExecutor? = nil, projectID: UUID? = nil) {
        self.model = model; self.grooming = grooming; self.executor = executor ?? model.autonomyBacklogExecutor; self.projectID = projectID
    }

    var body: some View {
        let decisions = grooming.decisions.filter { projectID == nil || $0.projectID == projectID }
        let ready = grooming.groomerReady.filter { projectID == nil || $0.projectID == projectID }
        let autoReady = model.autoReadyOverviewItems(projectID: projectID)
        let duplicates = grooming.duplicateWarnings.filter { projectID == nil || $0.projectID == projectID }
        if !decisions.isEmpty || !ready.isEmpty || !autoReady.isEmpty || !duplicates.isEmpty {
            BoundedVerticalScroll(maxHeight: Self.maxHeight) {
                VStack(alignment: .leading, spacing: .ui(12)) {
                    if !decisions.isEmpty {
                        section(L10n.text("Бэклог ждёт решения", "Backlog needs decisions"), decisions) { row($0, isReady: false) }
                    }
                    if !ready.isEmpty {
                        section(L10n.text("Готово к запуску — подтверди", "Ready to launch — confirm"), ready) { row($0, isReady: true) }
                    }
                    if !autoReady.isEmpty {
                        section(Self.autoReadyTitle(), autoReady, content: autoReadyRow)
                    }
                    if !duplicates.isEmpty { section(Self.duplicateTitle(), duplicates, content: duplicateRow) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }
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

    private func row(_ entry: AutonomyBacklogDecisionEntry, isReady: Bool) -> some View {
        let isBusy = busy.contains(entry.id)
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: isReady ? OverviewTag(title: L10n.text("Готово", "Ready"), tone: .neutral) : OverviewTag(title: L10n.text("Нужно решение", "Needs a decision")),
                                  caption: [entry.projectName, entry.item.section, entry.item.file].compactMap(\.self).joined(separator: " · "), chat: nil)
                Text(verbatim: entry.item.title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let text = entry.spec?.summary ?? entry.item.details {
                    Text(verbatim: text).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled).lineLimit(4).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(Array((entry.spec?.decisionQuestions ?? []).enumerated()), id: \.offset) { _, question in
                    Text(verbatim: Self.questionText(question)).font(.ui(.callout)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let files = entry.spec?.predictedFiles, !files.isEmpty {
                    Text(verbatim: L10n.text("Файлы: ", "Files: ") + files.joined(separator: ", ")).font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                        .textSelection(.enabled).lineLimit(3).fixedSize(horizontal: false, vertical: true)
                }
                let badges = Self.badges(entry), effort = entry.spec?.effort ?? entry.item.effort
                if !badges.isEmpty || effort != nil {
                    WrapLayout(spacing: .ui(6)) {
                        if let effort { OverviewChip(text: Self.effortTitle(effort)) }
                        ForEach(badges, id: \.self) { badge in
                            Text(verbatim: badge).font(.ui(.caption).weight(.medium)).foregroundStyle(AppPalette.attentionInk).lineLimit(1).truncationMode(.middle)
                                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(1)).background(AppPalette.attentionWash, in: Capsule()).help(Text(verbatim: badge))
                        }
                    }
                }
                if let error = errors[entry.id] {
                    Text(verbatim: error).font(.ui(.caption)).foregroundStyle(AppPalette.problemInk).fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            Button(isReady ? L10n.text("Подтвердить", "Confirm Ready") : L10n.text("В работу", "Ready")) { decide(entry, .ready) }
                .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(isBusy).fixedSize()
                .help(Self.readyHelp(model.project(entry.projectID)?.resolvedAutonomyMode ?? .off))
            Button(L10n.text("Отложить", "Defer")) { decide(entry, .deferred) }
                .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).disabled(isBusy).fixedSize()
            Button(L10n.text("Ждёт других", "Waiting external")) { decide(entry, .waitingExternal) }
                .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).disabled(isBusy).fixedSize()
                .help(L10n.text("Задача ждёт не тебя. Здесь она больше не появится.", "The item waits for someone else and leaves this list."))
            Button(L10n.text("Ответить в координаторе", "Reply in Coordinator")) { Self.reply(entry, in: model.coordinator) }
                .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
        }
        .accessibilityLabel(Text(verbatim: entry.item.title))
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

    private func decide(_ entry: AutonomyBacklogDecisionEntry, _ status: AutonomyBacklogStatus) {
        guard busy.insert(entry.id).inserted else { return }
        errors[entry.id] = nil
        Task {
            defer { busy.remove(entry.id) }
            do { try await model.decideBacklogItem(entry, status) } catch {
                errors[entry.id] = error.localizedDescription
                // Most likely the file has changed, so the row shows an old state.
                model.reconcileAutonomyBacklogGrooming()
            }
        }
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
        guard let spec = entry.spec else { return badges }
        if spec.touchesProtectedPaths { badges.append(L10n.text("Защищённые файлы", "Protected files", language: language)) }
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
