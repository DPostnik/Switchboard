import AgentContract
import Foundation

/// What the Overview coordinator did to another chat, for the user's list of actions with Undo.
public struct CoordinatorActionRecord: Codable, Hashable, Identifiable, Sendable {
    public static let limit = 200

    public enum Kind: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
        case sendMessage, stop, continueChat, setModel, archive, unarchive, accessAllowOnce, accessManualDeny
        case launchHandoff, launchPlan, advancePlan, pausePlan, resumePlan, enablePlanAutoAdvance, disablePlanAutoAdvance, appendPlanStep, updatePlanStep
        case queuePlan, dequeuePlan
        case other
        public static var unknownFallback: Self { .other }
    }
    /// Derived by the app from what started the coordinator's turn, never from the agent's words.
    public enum Mode: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
        case userRequested, autonomous
        public static var unknownFallback: Self { .autonomous }
    }
    public enum Outcome: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
        case done, queued, failed, uncertain
        public static var unknownFallback: Self { .uncertain }
    }
    public enum UndoKind: String, Codable, Hashable, Sendable, UnknownTolerantEnum {
        case restoreModel, unarchive, archive, cancelQueuedMessage, disablePlanAutoAdvance, unavailable
        public static var unknownFallback: Self { .unavailable }
    }
    public struct ModelSetting: Codable, Hashable, Sendable {
        public var model: String
        public var effort: String?
        public init(model: String, effort: String?) { self.model = model; self.effort = effort }
    }
    public struct Undo: Codable, Hashable, Sendable {
        public var kind: UndoKind
        /// `restoreModel`: the setting before the action, and the one it made. A later change by the user is not undone.
        public var previous: ModelSetting?
        public var applied: ModelSetting?
        /// `cancelQueuedMessage`.
        public var messageID: String?
        /// `disablePlanAutoAdvance`.
        public var planID: String?

        public static func restoreModel(_ previous: ModelSetting, applied: ModelSetting) -> Self { .init(kind: .restoreModel, previous: previous, applied: applied) }
        public static func cancelQueuedMessage(_ id: String) -> Self { .init(kind: .cancelQueuedMessage, messageID: id) }
        public static func disablePlanAutoAdvance(_ planID: String) -> Self { .init(kind: .disablePlanAutoAdvance, planID: planID) }
        public static let unarchive = Self(kind: .unarchive), archive = Self(kind: .archive)
    }

    public var id: String
    public var kind: Kind
    public var mode: Mode
    public var outcome: Outcome
    public var chatID: String
    public var chatTitle: String
    public var projectName: String?
    /// The start of the message, or the model change.
    public var summary: String
    /// The agent's words.
    public var reason: String
    public var createdAt: Date
    public var undo: Undo?
    public var undoneAt: Date?

    public init(id: String, kind: Kind, mode: Mode, outcome: Outcome, chatID: String, chatTitle: String, projectName: String?,
                summary: String = "", reason: String = "", createdAt: Date = Date(), undo: Undo? = nil) {
        self.id = id; self.kind = kind; self.mode = mode; self.outcome = outcome; self.chatID = chatID
        self.chatTitle = chatTitle; self.projectName = projectName
        self.summary = CodingWorkerRedaction.redact(summary).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200).description
        self.reason = CodingWorkerRedaction.redact(reason).split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(200).description
        self.createdAt = createdAt; self.undo = undo
    }

    public func title(language: AppLanguage = L10n.language) -> String {
        switch kind {
        case .sendMessage: L10n.text("Сообщение", "Message", language: language)
        case .stop: L10n.text("Остановка", "Stop", language: language)
        case .continueChat: L10n.text("Продолжение", "Continue", language: language)
        case .setModel: L10n.text("Смена модели", "Model change", language: language)
        case .archive: L10n.text("Архивирование", "Archive", language: language)
        case .unarchive: L10n.text("Возврат из архива", "Unarchive", language: language)
        case .accessAllowOnce: L10n.text("Разрешение один раз", "Allowed once", language: language)
        case .accessManualDeny: L10n.text("Отказ в разрешении", "Declined request", language: language)
        case .launchHandoff: L10n.text("Запуск карточки", "Card launch", language: language)
        case .launchPlan: L10n.text("Запуск плана", "Plan launch", language: language)
        case .advancePlan: L10n.text("Следующий шаг плана", "Next plan step", language: language)
        case .pausePlan: L10n.text("Пауза плана", "Plan pause", language: language)
        case .resumePlan: L10n.text("Возобновление плана", "Plan resume", language: language)
        case .enablePlanAutoAdvance: L10n.text("Автозапуск включён", "Auto-advance on", language: language)
        case .disablePlanAutoAdvance: L10n.text("Автозапуск выключен", "Auto-advance off", language: language)
        case .appendPlanStep: L10n.text("Новый шаг плана", "New plan step", language: language)
        case .updatePlanStep: L10n.text("Изменение шага плана", "Plan step change", language: language)
        case .queuePlan: L10n.text("План в очереди", "Plan queued", language: language)
        case .dequeuePlan: L10n.text("План снят с очереди", "Plan removed from queue", language: language)
        case .other: L10n.text("Действие", "Action", language: language)
        }
    }
    public func status(language: AppLanguage = L10n.language) -> String {
        if undoneAt != nil { return L10n.text("Отменено", "Undone", language: language) }
        return switch outcome {
        case .done: L10n.text("Выполнено", "Done", language: language)
        case .queued: L10n.text("Поставлено в очередь", "Queued", language: language)
        case .failed: L10n.text("Не выполнено", "Not done", language: language)
        case .uncertain: L10n.text("Исход неизвестен", "Outcome unknown", language: language)
        }
    }
    public func source(language: AppLanguage = L10n.language) -> String {
        switch mode {
        case .userRequested: L10n.text("По твоей просьбе", "At your request", language: language)
        case .autonomous: L10n.text("Самостоятельно", "On its own", language: language)
        }
    }
}

public extension SavedState {
    mutating func logCoordinatorAction(_ record: CoordinatorActionRecord) {
        coordinatorActions = Array(((coordinatorActions ?? []) + [record]).suffix(CoordinatorActionRecord.limit))
    }
}
