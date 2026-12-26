import AppCore
import AppTranscript
import SwiftUI

/// Open and quarantined incidents (`AutonomyIncidentIntake`) above the Overview page: all of them, or those of one project.
struct AutonomyIncidentsView: View {
    let model: WorkspaceModel
    let intake: AutonomyIncidentIntake
    var projectID: UUID?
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
            }
        } buttons: {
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

    private func caption(_ incident: AutonomyIncident) -> String {
        var parts = [incident.projectID.flatMap(model.project)?.name ?? "Switchboard", incident.lastSeen.formatted(date: .abbreviated, time: .shortened)]
        if incident.occurrences > 1 { parts.append(L10n.text("повторялось: \(incident.occurrences)", "seen \(incident.occurrences) times")) }
        return parts.joined(separator: " · ")
    }

    static func tag(_ incident: AutonomyIncident) -> OverviewTag {
        if incident.state == .quarantined { return OverviewTag(title: L10n.text("Ждёт решения", "Needs a decision"), tone: .attention) }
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
        case .unknown: ("Неизвестный сбой", "Unknown problem")
        }
        return L10n.text(russian, english, language: language)
    }
}
