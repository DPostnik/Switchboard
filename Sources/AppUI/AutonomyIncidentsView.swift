import AgentContract
import AppCore
import AppTranscript
import SwiftUI

/// Open and quarantined incidents (`AutonomyIncidentIntake`) above the Overview page: all of them, or those of one project.
struct AutonomyIncidentsView: View {
    let model: WorkspaceModel
    let intake: AutonomyIncidentIntake
    var projectID: UUID?
    @State private var actionError: [UUID: String] = [:]
    @State private var busyIncidents: Set<UUID> = []
    static var maxHeight: CGFloat { .ui(190) }

    var body: some View {
        let incidents = intake.incidents.filter { projectID == nil || $0.projectID == projectID }
        if !incidents.isEmpty {
            BoundedVerticalScroll(maxHeight: Self.maxHeight) {
                VStack(alignment: .leading, spacing: 0) {
                    Text(verbatim: L10n.text("Сбои, замеченные Switchboard", "Problems Switchboard noticed") + " · \(incidents.count)")
                        .font(.ui(.callout).weight(.semibold)).monospacedDigit().foregroundStyle(AppPalette.muted).accessibilityAddTraits(.isHeader)
                    ForEach(incidents) { incident in
                        row(incident)
                        if incident.id != incidents.last?.id { Divider() }
                    }
                }
                .frame(maxWidth: OverviewView.contentWidth, alignment: .leading).padding(.horizontal, .ui(24)).padding(.top, .ui(12))
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func row(_ incident: AutonomyIncident) -> some View {
        let chat = incident.chatID.flatMap(model.chat), title = Self.title(incident.kind)
        return OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: Self.tag(incident), caption: caption(incident), chat: chat)
                Text(verbatim: title).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).fixedSize(horizontal: false, vertical: true)
                Text(verbatim: incident.detail ?? incident.code).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).textSelection(.enabled)
                    .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                if let outcome = incident.diagnosis?.outcome {
                    Text(verbatim: Self.diagnosisText(outcome)).font(.ui(.callout)).foregroundStyle(AppPalette.ink).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let error = actionError[incident.id] {
                    Text(verbatim: error).font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } buttons: {
            if incident.state == .installedUnpublished {
                Button(L10n.text("Повторить публикацию", "Retry publish")) {
                    runIncidentAction(incident.id) { try await model.autonomyEngine.retryUnpublishedPublish(incident.id) }
                }
                .buttonStyle(AppButtonStyle(compact: true)).disabled(busyIncidents.contains(incident.id)).fixedSize()
                Button(L10n.text("Откатить на прошлую сборку", "Revert to previous build")) {
                    runIncidentAction(incident.id) { try await model.autonomyEngine.revertToPreviousBuild(incident.id) }
                }
                .buttonStyle(AppButtonStyle(compact: true)).disabled(busyIncidents.contains(incident.id)).fixedSize()
            }
            if let planID = Self.resumablePlanID(incident, in: model) {
                Button(L10n.text("Продолжить план", "Resume plan")) { resumePlan(planID, incident: incident.id) }
                    .buttonStyle(AppButtonStyle(compact: true)).fixedSize()
            }
            if let chat {
                Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                    .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
            }
            Button(L10n.text("Скрыть", "Dismiss")) { intake.dismiss(incident.id) }
                .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                .help(L10n.text("Закрыть запись. Если сбой повторится, появится новая.", "Close this entry. If the problem happens again, a new one appears."))
        }
        .accessibilityLabel(title)
    }

    /// The plan that this incident paused and that the user may continue now. The decisions modal uses it too.
    static func resumablePlanID(_ incident: AutonomyIncident, in model: WorkspaceModel) -> String? {
        guard incident.kind == .unexpectedRestart, let planID = WorkspaceModel.unexpectedRestartPlanID(from: incident.code) else { return nil }
        let control = model.handoffPlanControl(for: planID)
        return control.autoAdvanceEnabled && !control.isWithdrawn && control.finishedAt == nil && control.pausedReason?.isTransient == true ? planID : nil
    }

    private func resumePlan(_ planID: String, incident id: UUID) {
        actionError[id] = nil
        do { try Self.resumePlan(planID, in: model) } catch { actionError[id] = error.localizedDescription }
    }

    /// Throws why the plan stays paused.
    static func resumePlan(_ planID: String, in model: WorkspaceModel) throws {
        guard model.resumeHandoffPlanAutoAdvance(planID: planID) else {
            throw ClientFailure(model.handoffPlanControl(for: planID).pausedReason?.localizedDescription()
                ?? L10n.text("План сейчас нельзя продолжить.", "The plan cannot be resumed now."))
        }
        Task { await model.continueHandoffPlanAfterWait(planID) }
    }

    private func runIncidentAction(_ id: UUID, _ action: @escaping () async throws -> Void) {
        guard !busyIncidents.contains(id) else { return }
        busyIncidents.insert(id)
        actionError[id] = nil
        Task {
            defer { busyIncidents.remove(id) }
            do { try await action() } catch { actionError[id] = error.localizedDescription }
        }
    }

    private func caption(_ incident: AutonomyIncident) -> String {
        var parts = [incident.projectID.flatMap(model.project)?.name ?? "Switchboard", incident.lastSeen.formatted(date: .abbreviated, time: .shortened)]
        if incident.occurrences > 1 { parts.append(L10n.text("повторялось: \(incident.occurrences)", "seen \(incident.occurrences) times")) }
        if let stateLabel = Self.stateLabel(incident.state) { parts.append(stateLabel) }
        if let diagnosis = incident.diagnosis {
            parts.append(L10n.text("диагноз: ", "diagnosed by ") + LocalHistory.agentName(for: AgentID(rawValue: diagnosis.agent)) + ", " + diagnosis.model)
        }
        return parts.joined(separator: " · ")
    }

    static func stateLabel(_ state: AutonomyIncidentState, language: AppLanguage = L10n.language) -> String? {
        switch state {
        case .triaging: L10n.text("выясняю причину", "finding the cause", language: language)
        case .fixing: L10n.text("готовлю исправление", "preparing a fix", language: language)
        case .verifying: L10n.text("проверяю в песочнице", "verifying in sandbox", language: language)
        case .evaluating: L10n.text("независимая проверка", "independent evaluation", language: language)
        case .awaitingWindow: L10n.text("жду окно перезапуска", "waiting for restart window", language: language)
        case .installing: L10n.text("ставлю сборку", "installing build", language: language)
        case .restartIssued: L10n.text("перезапускаю приложение", "restarting app", language: language)
        case .postRestartSoak: L10n.text("контрольное наблюдение (10 мин)", "post-restart soak (10 min)", language: language)
        case .publishing: L10n.text("публикую изменения", "publishing changes", language: language)
        case .installedUnpublished: L10n.text("установлено, не опубликовано", "installed, not published", language: language)
        case .detected, .quarantined, .resolved, .ignored: nil
        }
    }

    /// The likely cause, what the diagnosis suggests, and its advice, each on a line. The texts are a model's and shown as plain text.
    static func diagnosisText(_ outcome: AgentIncidentDiagnosis, language: AppLanguage = L10n.language) -> String {
        var lines = [L10n.text("Вероятная причина: ", "Likely cause: ", language: language) + outcome.rootCause,
                     L10n.text("Вывод: ", "Conclusion: ", language: language) + title(outcome.action, language: language)
                        + (outcome.closeTail ? L10n.text("; основная работа уже сделана", "; the main work is already done", language: language) : "")]
        if !outcome.targetFiles.isEmpty { lines.append(L10n.text("Файлы: ", "Files: ", language: language) + outcome.targetFiles.joined(separator: ", ")) }
        if !outcome.regressionTestPlan.isEmpty { lines.append(L10n.text("Проверка: ", "Test: ", language: language) + outcome.regressionTestPlan) }
        if !outcome.recommendedUserAction.isEmpty { lines.append(L10n.text("Что сделать: ", "What to do: ", language: language) + outcome.recommendedUserAction) }
        return lines.joined(separator: "\n")
    }

    static func title(_ action: AgentIncidentDiagnosis.Action, language: AppLanguage = L10n.language) -> String {
        switch action {
        case .fix: L10n.text("нужно исправление", "needs a fix", language: language)
        case .retrySameWorkspace: L10n.text("можно повторить в той же папке", "can be tried again in the same folder", language: language)
        case .needsCodeContext: L10n.text("не хватило данных о коде", "not enough code to decide", language: language)
        case .quarantine: L10n.text("решать тебе", "you need to decide", language: language)
        case .ignoreTransient: L10n.text("разовый сбой, чинить нечего", "a one-time problem, nothing to repair", language: language)
        }
    }

    static func tag(_ incident: AutonomyIncident) -> OverviewTag {
        if incident.state == .quarantined { return OverviewTag(title: L10n.text("Ждёт решения", "Needs a decision"), tone: .attention) }
        if incident.state == .installedUnpublished { return OverviewTag(title: L10n.text("Не опубликовано", "Unpublished"), tone: .attention) }
        if incident.state == .postRestartSoak { return OverviewTag(title: L10n.text("Наблюдение", "Soaking"), tone: .neutral) }
        return switch incident.severity {
        case .p0: OverviewTag(title: L10n.text("Критично", "Critical"), tone: .problem)
        case .p1: OverviewTag(title: L10n.text("Ошибка", "Error"), tone: .problem)
        case .p2: OverviewTag(title: L10n.text("Сбой", "Problem"), tone: .attention)
        case .info: OverviewTag(title: L10n.text("К сведению", "For information"), tone: .neutral)
        }
    }

    static func title(_ kind: AutonomyIncidentKind, language: AppLanguage = L10n.language) -> String {
        let (russian, english) = switch kind {
        case .restartRecovery: ("Чат задержал перезапуск приложения", "A chat held up the app restart")
        case .backgroundTaskStalled: ("Фоновая задача перестала подавать признаки работы", "A background task stopped showing progress")
        case .backgroundTaskLongRunning: ("Фоновая задача идёт больше часа", "A background task has been running for over an hour")
        case .turnStalled: ("Ход агента завис", "An agent turn is stuck")
        case .turnFailed: ("Ход агента завершился ошибкой", "An agent turn failed")
        case .scheduledJobFailed: ("Задание по расписанию не выполнено", "A scheduled task failed")
        case .capabilityDenialLoop: ("Агент повторяет запрещённое действие", "An agent keeps repeating a denied action")
        case .verificationFailed: ("Проверка сборки не прошла", "Build verification failed")
        case .diagnosticError: ("Внутренняя ошибка Switchboard", "Internal Switchboard error")
        case .diagnosticWarningBurst: ("Повторяющееся предупреждение Switchboard", "Repeated Switchboard warning")
        case .unexpectedRestart: ("План на паузе после неожиданного перезапуска", "A plan is paused after an unexpected restart")
        case .unknown: ("Неизвестный сбой", "Unknown problem")
        }
        return L10n.text(russian, english, language: language)
    }
}
