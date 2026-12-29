import AgentContract
import AppCore
import AppTranscript
import SwiftUI

/// Texts and actions of incidents (`AutonomyIncidentIntake`) for `AutonomyDecisionsModalView`. Overview has no list of incidents:
/// those that wait for the user are decisions, and the app works on the others by itself (Daniil, 2026-12-28).
@MainActor enum AutonomyIncidentsView {
    /// The plan that this incident paused and that the user may continue now. The decisions modal uses it too.
    static func resumablePlanID(_ incident: AutonomyIncident, in model: WorkspaceModel) -> String? {
        guard incident.kind == .unexpectedRestart, let planID = WorkspaceModel.unexpectedRestartPlanID(from: incident.code) else { return nil }
        let control = model.handoffPlanControl(for: planID)
        return control.autoAdvanceEnabled && !control.isWithdrawn && control.finishedAt == nil && control.pausedReason?.isTransient == true ? planID : nil
    }

    /// Throws why the plan stays paused.
    static func resumePlan(_ planID: String, in model: WorkspaceModel) throws {
        guard model.resumeHandoffPlanAutoAdvance(planID: planID) else {
            throw ClientFailure(model.handoffPlanControl(for: planID).pausedReason?.localizedDescription()
                ?? L10n.text("План сейчас нельзя продолжить.", "The plan cannot be resumed now."))
        }
        Task { await model.continueHandoffPlanAfterWait(planID) }
    }

    static func stateLabel(_ state: AutonomyIncidentState, soakDuration: TimeInterval = AutonomyFixRun.soak, language: AppLanguage = L10n.language) -> String? {
        let minutes = max(1, Int((soakDuration / 60).rounded()))
        return switch state {
        case .triaging: L10n.text("выясняю причину", "finding the cause", language: language)
        case .fixing: L10n.text("готовлю исправление", "preparing a fix", language: language)
        case .verifying: L10n.text("проверяю в песочнице", "verifying in sandbox", language: language)
        case .evaluating: L10n.text("независимая проверка", "independent evaluation", language: language)
        case .awaitingWindow: L10n.text("жду окно перезапуска", "waiting for restart window", language: language)
        case .installing: L10n.text("ставлю сборку", "installing build", language: language)
        case .restartIssued: L10n.text("перезапускаю приложение", "restarting app", language: language)
        case .postRestartSoak: L10n.text("контрольное наблюдение (\(minutes) мин)", "post-restart soak (\(minutes) min)", language: language)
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

    static func tag(_ incident: AutonomyIncident, language: AppLanguage = L10n.language) -> OverviewTag {
        if incident.state == .quarantined { return OverviewTag(title: L10n.text("Ждёт решения", "Needs a decision", language: language), tone: .attention) }
        if incident.state == .installedUnpublished { return OverviewTag(title: L10n.text("Не опубликовано", "Unpublished", language: language), tone: .attention) }
        if incident.state == .postRestartSoak { return OverviewTag(title: L10n.text("Наблюдение", "Soaking", language: language), tone: .neutral) }
        return switch incident.severity {
        case .p0: OverviewTag(title: L10n.text("Критично", "Critical", language: language), tone: .problem)
        case .p1: OverviewTag(title: L10n.text("Ошибка", "Error", language: language), tone: .problem)
        case .p2: OverviewTag(title: L10n.text("Сбой", "Problem", language: language), tone: .attention)
        case .info: OverviewTag(title: L10n.text("К сведению", "For information", language: language), tone: .neutral)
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
