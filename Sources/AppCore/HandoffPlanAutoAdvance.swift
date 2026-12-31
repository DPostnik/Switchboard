import CryptoKit
import Foundation
import AgentContract

/// How an approved step finds its agent. An unknown mode reads as `pinned`; the step digest then no longer matches.
public enum HandoffStepRoutingMode: String, Codable, Equatable, CaseIterable, Sendable, UnknownTolerantEnum {
    /// The approved agent and model only.
    case pinned
    /// Whichever of the approved `allowedRoutes` has quota at launch.
    case autoQuota
    public static var unknownFallback: Self { .pinned }
}

/// One agent and model the user approved for an `autoQuota` step.
public struct HandoffPlanApprovedRoute: Codable, Equatable, Sendable {
    public let agent: AgentConnectionID
    public let model: String?
    public let effort: String?
    public let roleProfileDigest: String
    public init(agent: AgentConnectionID, model: String?, effort: String?, roleProfileDigest: String) {
        self.agent = agent; self.roleProfileDigest = roleProfileDigest
        self.model = HandoffPlanAutoAdvance.normalizedSelection(model)
        self.effort = HandoffPlanAutoAdvance.normalizedSelection(effort)
    }
}

/// Approved per-step snapshot stored in `HandoffPlanControl.approvedSteps` when the user opts into `autoAdvance`.
/// Its `digest` covers only immutable step intent and execution target (excluding runtime fields like `status`,
/// `summary`, `commitSHA`, `nextStepNotes`, and `proposalID`), so it remains stable across 1->2->3...->N transitions.
public struct HandoffPlanApprovedStep: Codable, Equatable, Sendable {
    public var agent: AgentConnectionID
    /// `nil` means inherit the target project's default role; manual card role overrides are never carried across projects.
    public var roleID: String?
    public var effectiveRoleID: String
    /// `nil` means inherit the target project's default model.
    public var model: String?
    /// `nil` means inherit the target project's default reasoning effort.
    public var effort: String?
    /// Canonical sorted `RoleAddOn` raw values; `nil` means inherit the target project's `chatRoleAddOns`.
    public var roleAddOns: [String]?
    /// Explicit user override to disable verify build for the launched step chat (`nil` = default ON / step suggestion).
    public var skipVerifyBuild: Bool?
    /// Content of the approved role (`HandoffPlanAutoAdvance.roleProfileDigest`): a custom role can gain rights under the same ID.
    /// `nil` in steps approved before this field existed; those are checked by role ID only.
    public var roleProfileDigest: String?
    /// `nil` means `.pinned`, as in every step approved before routing existed.
    public var routingMode: HandoffStepRoutingMode?
    /// The project role that `autonomyNoSecrets` narrows in this step.
    public var baseRoleID: String?
    public var allowedRoutes: [HandoffPlanApprovedRoute]?
    public var digest: String

    public init(
        agent: AgentConnectionID,
        roleID: String?,
        effectiveRoleID: String,
        model: String?,
        effort: String?,
        roleAddOns: [String]? = nil,
        skipVerifyBuild: Bool? = nil,
        roleProfileDigest: String? = nil,
        routingMode: HandoffStepRoutingMode? = nil,
        baseRoleID: String? = nil,
        allowedRoutes: [HandoffPlanApprovedRoute]? = nil,
        digest: String
    ) {
        self.agent = agent
        self.roleID = roleID
        self.effectiveRoleID = effectiveRoleID
        self.model = HandoffPlanAutoAdvance.normalizedSelection(model)
        self.effort = HandoffPlanAutoAdvance.normalizedSelection(effort)
        self.roleAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(roleAddOns)
        self.skipVerifyBuild = skipVerifyBuild
        self.roleProfileDigest = roleProfileDigest
        self.routingMode = routingMode
        self.baseRoleID = baseRoleID
        self.allowedRoutes = allowedRoutes
        self.digest = digest
    }

    private enum CodingKeys: String, CodingKey {
        case agent, roleID, effectiveRoleID, model, effort, roleAddOns, skipVerifyBuild, roleProfileDigest
        case routingMode, baseRoleID, allowedRoutes, digest
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agent = try container.decode(AgentConnectionID.self, forKey: .agent)
        roleID = try container.decodeIfPresent(String.self, forKey: .roleID)
        effectiveRoleID = try container.decode(String.self, forKey: .effectiveRoleID)
        model = HandoffPlanAutoAdvance.normalizedSelection(try container.decodeIfPresent(String.self, forKey: .model))
        effort = HandoffPlanAutoAdvance.normalizedSelection(try container.decodeIfPresent(String.self, forKey: .effort))
        roleAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(try container.decodeIfPresent([String].self, forKey: .roleAddOns))
        skipVerifyBuild = try container.decodeIfPresent(Bool.self, forKey: .skipVerifyBuild)
        roleProfileDigest = try container.decodeIfPresent(String.self, forKey: .roleProfileDigest)
        routingMode = try container.decodeIfPresent(HandoffStepRoutingMode.self, forKey: .routingMode)
        baseRoleID = try container.decodeIfPresent(String.self, forKey: .baseRoleID)
        allowedRoutes = try container.decodeIfPresent([HandoffPlanApprovedRoute].self, forKey: .allowedRoutes)
        digest = try container.decode(String.self, forKey: .digest)
    }
}

/// Typed pause reason for opt-in `autoAdvance` circuit breakers, stored in `HandoffPlanControl.pausedReason`
/// and localized in macOS / Web UI.
public enum HandoffPlanPauseReason: String, Codable, Equatable, CaseIterable, Sendable, UnknownTolerantEnum {
    case turnFailed
    case turnStopped
    case limitReached
    case chatBusy
    case pendingApproval
    case settingsProposalOpen
    case restartPending
    case missingProposal
    case proposalMismatch
    case stepDismissed
    case planCancelled
    case planModified
    case roleChanged
    case boundaryCrossing
    case operatorRoleNotAutoLaunched
    case unmergedWorktreeCommits
    case targetUnavailable
    case uncertainLaunch
    case interruptedLaunch
    case appRestarted
    case userActivityInChat
    case userPaused
    case stepNotDone
    case coordinatorPaused
    case coordinatorMandatePaused
    case coordinatorGuardrailBlocked
    /// The step ran without the project's secrets and needed one.
    case narrowAccessBlocked
    /// The plan waits for its predecessor. An older build reads it as `.planModified` and starts nothing.
    case queuedWaiting
    case queuedPredecessorFailed
    case queuedExpired
    case queuedQuotaWait
    case queuedCapacityWait
    /// A background plan gave way to the user's own work in the project; the queue resumes it.
    case yieldedToUser
    /// The chat before the plan made more than one plan, so the app cannot tell which one to wait for.
    case ambiguousPromotedPlans
    /// The previous work is in the release pool and not on `main` yet. An older build reads it as `.planModified` and starts nothing.
    case awaitingBatchPublish

    /// Must satisfy `requiresReapproval`: the unknown reason may be a security change.
    public static var unknownFallback: Self { .planModified }

    /// Security-change pauses require re-opening the read-only step review and re-confirming digests.
    public var requiresReapproval: Bool {
        switch self {
        // After the coordinator's guardrails stopped a plan, only a new approval starts it.
        case .planModified, .proposalMismatch, .roleChanged, .coordinatorGuardrailBlocked, .queuedPredecessorFailed, .queuedExpired, .ambiguousPromotedPlans:
            return true
        default:
            return false
        }
    }

    public var isBoundaryCrossing: Bool {
        self == .boundaryCrossing
    }

    /// Transient pauses can be resumed directly after verifying that saved digests still match.
    public var isTransient: Bool {
        !requiresReapproval && self != .boundaryCrossing && self != .planCancelled && self != .operatorRoleNotAutoLaunched
            && self != .narrowAccessBlocked && self != .queuedWaiting
    }

    /// The plan queue itself may resume these; every other pause waits for the user or the coordinator.
    public var isAutoResumableByQueue: Bool {
        self == .queuedQuotaWait || self == .queuedCapacityWait || self == .yieldedToUser
    }

    /// `HandoffPlanControl.pausedDetail` may explain the pause.
    public var keepsDetail: Bool {
        switch self {
        case .targetUnavailable, .stepNotDone, .coordinatorGuardrailBlocked, .queuedPredecessorFailed, .queuedExpired, .queuedQuotaWait, .queuedCapacityWait,
             .yieldedToUser, .ambiguousPromotedPlans: true
        default: false
        }
    }

    public func localizedDescription(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .turnFailed:
            return L10n.text("Ход завершился с ошибкой.", "The turn ended with an error.", language: language)
        case .turnStopped:
            return L10n.text("Ход был остановлен.", "The turn was stopped.", language: language)
        case .limitReached:
            return L10n.text("Достигнут лимит провайдера.", "Provider usage limit was reached.", language: language)
        case .chatBusy:
            return L10n.text("Чат занят (активный ход, очередь сообщений или фоновая задача).",
                             "The chat is busy (active turn, queued messages, or background task).", language: language)
        case .pendingApproval:
            return L10n.text("В чате открыт запрос подтверждения или вопрос.",
                             "An approval request or question is open in the chat.", language: language)
        case .settingsProposalOpen:
            return L10n.text("В чате открыт запрос на изменение прав проекта.",
                             "A project permissions request is open in the chat.", language: language)
        case .restartPending:
            return L10n.text("Ожидается перезапуск Switchboard.",
                             "A Switchboard restart is pending.", language: language)
        case .missingProposal:
            return L10n.text("Карточка следующего шага не найдена.",
                             "The next step card is missing.", language: language)
        case .proposalMismatch:
            return L10n.text("Карточка шага не совпадает с утверждённым планом.",
                             "The step card does not match the approved plan.", language: language)
        case .stepDismissed:
            return L10n.text("Карточка шага была отклонена.",
                             "The step card was dismissed.", language: language)
        case .planCancelled:
            return L10n.text("План отменён.", "The plan was cancelled.", language: language)
        case .planModified:
            return L10n.text("План или текст шага изменились после подтверждения.",
                             "The plan or step content changed after approval.", language: language)
        case .roleChanged:
            return L10n.text("Роль целевого проекта изменилась после подтверждения.",
                             "The target project role changed after approval.", language: language)
        case .boundaryCrossing:
            return L10n.text("Следующий шаг переходит в другой проект или роль. Проверь и запусти его вручную.",
                             "The next step crosses into a different project or role. Review and launch it manually.", language: language)
        case .operatorRoleNotAutoLaunched:
            return L10n.text("Роль Operator не поддерживается для автозапуска.",
                             "The Operator role cannot be auto-launched.", language: language)
        case .unmergedWorktreeCommits:
            return L10n.text("Коммиты из worktree-ветки предыдущего шага ещё не слиты в текущий HEAD.",
                             "Commits from the previous step's worktree branch are not merged into current HEAD.", language: language)
        case .targetUnavailable:
            return L10n.text("Целевой проект, агент, модель или роль недоступны.",
                             "The target project, agent, model, or role is unavailable.", language: language)
        case .uncertainLaunch:
            return L10n.text("Предыдущий запуск завершился с неопределённым результатом.",
                             "The previous launch ended with an uncertain result.", language: language)
        case .interruptedLaunch:
            return L10n.text("Запуск шага был прерван при закрытии приложения.",
                             "A step launch was interrupted when the app closed.", language: language)
        case .appRestarted:
            return L10n.text("Автозапуск поставлен на паузу после перезапуска приложения.",
                             "Auto-advance was paused after the app restarted.", language: language)
        case .userActivityInChat:
            return L10n.text("Автозапуск остановлен из-за новой активности в чате.",
                             "Auto-advance paused due to new activity in the chat.", language: language)
        case .userPaused:
            return L10n.text("Автозапуск поставлен на паузу пользователем.",
                             "Auto-advance was paused by the user.", language: language)
        case .stepNotDone:
            return L10n.text("Задача предыдущего шага не выполнена.",
                             "The previous step's task was not done.", language: language)
        case .coordinatorPaused:
            return L10n.text("Координатор поставил автозапуск на паузу.",
                             "The coordinator paused auto-advance.", language: language)
        case .coordinatorMandatePaused:
            return L10n.text("Автономия координатора или его право запускать задачи выключены.",
                             "The coordinator's autonomy or its permission to launch tasks is off.", language: language)
        case .coordinatorGuardrailBlocked:
            return L10n.text("Координатор не может запустить следующий шаг: его права выключены, мало квоты, исчерпан бюджет запусков или доступ проекта слишком широкий. Проверь шаги и подтверди автозапуск сам.",
                             "The coordinator cannot launch the next step: its permission is off, quota is low, the launch budget is spent, or the project's access is too wide. Review the steps and confirm auto-advance yourself.", language: language)
        case .narrowAccessBlocked:
            return L10n.text("Шагу нужен ключ, файл .env или внешняя папка, а он работал без секретов. Запусти его вручную с полными правами проекта.",
                             "The step needs a secret, an .env file or an outside folder, but it ran without them. Launch it manually with the project's full access.", language: language)
        case .queuedWaiting:
            return L10n.text("План стоит в очереди и ждёт завершения предыдущей работы.",
                             "The plan is queued and waits for the previous work to end.", language: language)
        case .queuedPredecessorFailed:
            return L10n.text("Предыдущая работа не завершилась успешно. Проверь её и подтверди запуск этого плана заново.",
                             "The previous work did not end well. Check it and approve this plan again.", language: language)
        case .queuedExpired:
            return L10n.text("План слишком долго ждал в очереди. Проверь шаги и подтверди запуск заново.",
                             "The plan waited in the queue too long. Review the steps and approve it again.", language: language)
        case .queuedQuotaWait:
            return L10n.text("План ждёт квоту провайдера и продолжится сам, когда её хватит.",
                             "The plan waits for provider quota and continues by itself when there is enough.", language: language)
        case .queuedCapacityWait:
            return L10n.text("План ждёт свободного места среди автономных задач и продолжится сам.",
                             "The plan waits for a free autonomous task slot and continues by itself.", language: language)
        case .yieldedToUser:
            return L10n.text("План уступил место твоей задаче в этом проекте и продолжится сам после неё.",
                             "The plan gave way to your task in this project and continues by itself after it.", language: language)
        case .ambiguousPromotedPlans:
            return L10n.text("Предыдущий чат создал несколько планов, и неясно, какой из них ждать. Выбери план и поставь этот в очередь заново.",
                             "The previous chat made several plans, and it is unclear which one to wait for. Choose a plan and queue this one again.", language: language)
        case .awaitingBatchPublish:
            return L10n.text("Предыдущая работа ждёт общего выпуска и ещё не попала в main.",
                             "The previous work waits for the common release and is not on main yet.", language: language)
        }
    }
}

/// Pure decision engine and digest helpers for opt-in `/handoff-plan` auto-advance.
public enum HandoffPlanAutoAdvance {
    public struct LaunchConfig: Equatable, Sendable {
        public let planID: String
        public let currentStepID: String
        public let nextStepID: String
        public let proposalID: String
        public let targetProjectID: UUID
        public let agent: AgentConnectionID
        public let roleID: String?
        public let effectiveRoleID: String
        public let model: String?
        public let effort: String?
        public let roleAddOns: [String]?
        public let skipVerifyBuild: Bool
        public let openChat: Bool

        public init(
            planID: String,
            currentStepID: String,
            nextStepID: String,
            proposalID: String,
            targetProjectID: UUID,
            agent: AgentConnectionID,
            roleID: String?,
            effectiveRoleID: String,
            model: String?,
            effort: String?,
            roleAddOns: [String]? = nil,
            skipVerifyBuild: Bool = false,
            openChat: Bool
        ) {
            self.planID = planID
            self.currentStepID = currentStepID
            self.nextStepID = nextStepID
            self.proposalID = proposalID
            self.targetProjectID = targetProjectID
            self.agent = agent
            self.roleID = roleID
            self.effectiveRoleID = effectiveRoleID
            self.model = HandoffPlanAutoAdvance.normalizedSelection(model)
            self.effort = HandoffPlanAutoAdvance.normalizedSelection(effort)
            self.roleAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(roleAddOns)
            self.skipVerifyBuild = skipVerifyBuild
            self.openChat = openChat
        }
    }

    public enum Decision: Equatable, Sendable {
        case noop
        case pause(HandoffPlanPauseReason)
        case startCountdown(proposal: HandoffProposal, nextStep: HandoffPlanStep, config: LaunchConfig)
    }

    public struct Input: Sendable {
        public var plan: HandoffPlan?
        public var currentStepID: String?
        public var control: HandoffPlanControl
        public var turnStatus: AgentExecutionOutcome
        public var hasError: Bool
        public var wasStopped: Bool
        public var hasLimitResume: Bool
        public var isChatIdleForAutoAdvance: Bool
        public var hasPendingApproval: Bool
        public var hasOpenSettingsProposal: Bool
        public var isRestartPending: Bool
        public var isShuttingDown: Bool
        public var alreadyLaunchedStepIDs: Set<String>
        public var matchingProposal: HandoffProposal?
        public var currentEffectiveRoleID: String
        public var currentRoleIsUnrestricted: Bool
        public var nextEffectiveRoleID: String?
        public var nextRoleIsUnrestricted: Bool
        public var nextRoleProfileDigest: String?
        public var targetProjectExists: Bool
        public var targetAgentAvailable: Bool
        public var targetRoleSupported: Bool
        public var hasUnmergedWorktreeCommits: Bool
        /// The project can deliver a plan's branch; without that a `planBranch` plan follows the rules of `perStep`.
        public var supportsPlanBranch: Bool
        /// False also when git could not tell.
        public var isPlanWorktreeClean: Bool
        /// HEAD of the plan's checkout now and when the current step started; nil when the step did not run on the plan's branch.
        public var planHeadSHA: String?
        public var prevStepBaseSHA: String?
        /// The check of the step's last turn found that it waits for the user.
        public var currentTurnWaitsForUser: Bool
        /// Why the coordinator may not launch the next step now; read only while it manages the plan.
        public var coordinatorAutoAdvanceBlockedReason: HandoffPlanPauseReason?

        public init(
            plan: HandoffPlan?,
            currentStepID: String?,
            control: HandoffPlanControl,
            turnStatus: AgentExecutionOutcome = .completed,
            hasError: Bool = false,
            wasStopped: Bool = false,
            hasLimitResume: Bool = false,
            isChatIdleForAutoAdvance: Bool = true,
            hasPendingApproval: Bool = false,
            hasOpenSettingsProposal: Bool = false,
            isRestartPending: Bool = false,
            isShuttingDown: Bool = false,
            alreadyLaunchedStepIDs: Set<String> = [],
            matchingProposal: HandoffProposal? = nil,
            currentEffectiveRoleID: String = AgentRoleID.developer,
            currentRoleIsUnrestricted: Bool = false,
            nextEffectiveRoleID: String? = AgentRoleID.developer,
            nextRoleIsUnrestricted: Bool = false,
            nextRoleProfileDigest: String? = nil,
            targetProjectExists: Bool = true,
            targetAgentAvailable: Bool = true,
            targetRoleSupported: Bool = true,
            hasUnmergedWorktreeCommits: Bool = false,
            supportsPlanBranch: Bool = true,
            isPlanWorktreeClean: Bool = true,
            planHeadSHA: String? = nil,
            prevStepBaseSHA: String? = nil,
            currentTurnWaitsForUser: Bool = false,
            coordinatorAutoAdvanceBlockedReason: HandoffPlanPauseReason? = nil
        ) {
            self.plan = plan
            self.currentStepID = currentStepID
            self.control = control
            self.turnStatus = turnStatus
            self.hasError = hasError
            self.wasStopped = wasStopped
            self.hasLimitResume = hasLimitResume
            self.isChatIdleForAutoAdvance = isChatIdleForAutoAdvance
            self.hasPendingApproval = hasPendingApproval
            self.hasOpenSettingsProposal = hasOpenSettingsProposal
            self.isRestartPending = isRestartPending
            self.isShuttingDown = isShuttingDown
            self.alreadyLaunchedStepIDs = alreadyLaunchedStepIDs
            self.matchingProposal = matchingProposal
            self.currentEffectiveRoleID = currentEffectiveRoleID
            self.currentRoleIsUnrestricted = currentRoleIsUnrestricted
            self.nextEffectiveRoleID = nextEffectiveRoleID
            self.nextRoleIsUnrestricted = nextRoleIsUnrestricted
            self.nextRoleProfileDigest = nextRoleProfileDigest
            self.targetProjectExists = targetProjectExists
            self.targetAgentAvailable = targetAgentAvailable
            self.targetRoleSupported = targetRoleSupported
            self.hasUnmergedWorktreeCommits = hasUnmergedWorktreeCommits
            self.supportsPlanBranch = supportsPlanBranch
            self.isPlanWorktreeClean = isPlanWorktreeClean
            self.planHeadSHA = planHeadSHA
            self.prevStepBaseSHA = prevStepBaseSHA
            self.currentTurnWaitsForUser = currentTurnWaitsForUser
            self.coordinatorAutoAdvanceBlockedReason = coordinatorAutoAdvanceBlockedReason
        }
    }

    // MARK: - Canonical Digests

    /// Trims whitespace and converts empty strings to `nil` so persisted and runtime model/effort selections never diverge.
    public static func normalizedSelection(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Normalizes an optional add-on list into canonical `RoleAddOn.projectDefaultCases` order (deduped), dropping unknown IDs
    /// and chat-only add-ons (SSH), so no proposal, stored plan or auto-advance can carry them.
    /// `nil` stays `nil` (inherit project default); an empty array stays `[]` (explicitly no add-ons).
    public static func normalizedRoleAddOns(_ raw: [String]?) -> [String]? {
        guard let raw else { return nil }
        let valid = Set(raw.compactMap(RoleAddOn.init(rawValue:)))
        return RoleAddOn.projectDefaultCases.filter(valid.contains).map(\.rawValue)
    }

    /// SHA-256 over immutable plan metadata (`title`, `documentPath`, `documentProjectID`, `sharedContext`, ordered `[step.id]`),
    /// plus what the steps need (`required…`) once any step names it, and `deliveryPolicy` once it is `planBranch`, so plans without them keep their digest.
    public static func planImmutableDigest(for plan: HandoffPlan) -> String {
        var fields: [String] = [
            "v1",
            plan.title,
            plan.documentPath ?? "",
            plan.documentProjectID?.uuidString.lowercased() ?? "",
            plan.sharedContext ?? "",
            String(plan.steps.count)
        ]
        fields.append(contentsOf: plan.steps.map { $0.id.lowercased() })
        if plan.steps.contains(where: { $0.requiredKeychainItems != nil || $0.requiredExtraRoots != nil || $0.requiredDevEnvFiles != nil }) {
            fields.append("requirements")
            for step in plan.steps {
                for list in [step.requiredKeychainItems, step.requiredExtraRoots] {
                    fields.append(list.map { String($0.count) } ?? "")
                    fields.append(contentsOf: list ?? [])
                }
                fields.append(step.requiredDevEnvFiles.map { $0 ? "1" : "0" } ?? "")
            }
        }
        if plan.deliveryPolicy == .planBranch {
            fields += ["deliveryPolicy", HandoffPlanDeliveryPolicy.planBranch.rawValue]
        }
        return sha256Hex(fields)
    }

    /// SHA-256 over immutable step intent and target (`stepID`, `title`, `targetProjectID`, `useWorktree`,
    /// `prompt`, `acceptanceCriteria`, `agent`, `roleID`, `effectiveRoleID`, plus optional `model`, `effort`,
    /// `roleAddOns`, and `skipVerifyBuild`).
    /// Preserves `v1` when `model`, `effort`, `roleAddOns`, and `skipVerifyBuild` are unset, `v2` when only
    /// `model`/`effort` are set, `v3` when `roleAddOns` are set, and `v4` when `skipVerifyBuild == true`
    /// so already-approved plans remain valid across upgrades. `v5` covers all fields and the routing ones; a build without
    /// it computes another digest and pauses the plan. An explicit `isReleaseCheckpoint` adds a section to any version.
    public static func stepDigest(
        for step: HandoffPlanStep,
        agent: AgentConnectionID,
        roleID: String?,
        effectiveRoleID: String,
        model: String?,
        effort: String?,
        roleAddOns: [String]? = nil,
        skipVerifyBuild: Bool? = nil,
        routingMode: HandoffStepRoutingMode? = nil,
        baseRoleID: String? = nil,
        allowedRoutes: [HandoffPlanApprovedRoute]? = nil
    ) -> String {
        let normalizedModel = normalizedSelection(model)
        let normalizedEffort = normalizedSelection(effort)
        let normalizedAddOns = normalizedRoleAddOns(roleAddOns)
        let skipsVerifyBuild = skipVerifyBuild == true
        let version: String
        if routingMode == .autoQuota || baseRoleID != nil || allowedRoutes != nil {
            version = "v5"
        } else if skipsVerifyBuild {
            version = "v4"
        } else if normalizedAddOns != nil {
            version = "v3"
        } else if normalizedModel != nil || normalizedEffort != nil {
            version = "v2"
        } else {
            version = "v1"
        }
        var fields: [String] = [
            version,
            step.id.lowercased(),
            step.title,
            step.targetProjectID.uuidString.lowercased(),
            step.useWorktree ? "1" : "0",
            step.prompt,
            step.acceptanceCriteria ?? "",
            agent.agent.rawValue,
            agent.id.uuidString.lowercased(),
            roleID ?? "",
            effectiveRoleID
        ]
        if version != "v1" {
            fields.append(normalizedModel ?? "")
            fields.append(normalizedEffort ?? "")
        }
        if version == "v3" || version == "v4" {
            fields.append(normalizedAddOns?.joined(separator: ",") ?? "")
        }
        if version == "v4" {
            fields.append("1")
        }
        if version == "v5" {
            // Unlike in `v3`, inherited add-ons and an explicit empty list must differ here: the version does not tell them apart.
            fields.append(normalizedAddOns.map { "=" + $0.joined(separator: ",") } ?? "")
            fields.append(skipsVerifyBuild ? "1" : "0")
            fields.append((routingMode ?? .pinned).rawValue)
            fields.append(baseRoleID.map { "=" + $0 } ?? "")
            fields.append(allowedRoutes.map { String($0.count) } ?? "")
            for route in allowedRoutes ?? [] {
                fields += [route.agent.agent.rawValue, route.agent.id.uuidString.lowercased(), route.model ?? "", route.effort ?? "", route.roleProfileDigest]
            }
        }
        if let isReleaseCheckpoint = step.isReleaseCheckpoint {
            fields += ["releaseCheckpoint", isReleaseCheckpoint ? "1" : "0"]
        }
        return sha256Hex(fields)
    }

    /// SHA-256 over the rights a role grants. Titles and summaries are left out: renaming a role changes no rights.
    public static func roleProfileDigest(for role: AgentRole) -> String {
        sha256Hex([role.id, role.acceptsExtraRoots ? "1" : "0", encoded(role.profile)])
    }
    /// The same for a role that narrows the project's own one (`autonomyNoSecrets`): `profile` is the result for the project, so
    /// a change of the base role or of the project's access also changes the digest.
    public static func roleProfileDigest(for role: AgentRole, baseRoleID: String, profile: AgentPermissionProfile) -> String {
        sha256Hex([role.id, "base", baseRoleID, encoded(profile)])
    }
    private static func encoded(_ profile: AgentPermissionProfile) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        // A profile that cannot be encoded never matches an approved one, so the plan pauses instead of launching.
        return (try? encoder.encode(profile)).map { String(decoding: $0, as: UTF8.self) } ?? UUID().uuidString
    }

    /// True when the approved role grants other rights now. Steps approved without a profile digest cannot tell.
    public static func roleProfileDrifted(_ approved: HandoffPlanApprovedStep, current: String?) -> Bool {
        guard let approvedDigest = approved.roleProfileDigest, let current else { return false }
        return approvedDigest != current
    }

    public static func approvedStep(
        for step: HandoffPlanStep,
        agent: AgentConnectionID,
        roleID: String?,
        effectiveRoleID: String,
        model: String?,
        effort: String?,
        roleAddOns: [String]? = nil,
        skipVerifyBuild: Bool? = nil,
        roleProfileDigest: String? = nil,
        routingMode: HandoffStepRoutingMode? = nil,
        baseRoleID: String? = nil,
        allowedRoutes: [HandoffPlanApprovedRoute]? = nil
    ) -> HandoffPlanApprovedStep {
        let normalizedModel = normalizedSelection(model)
        let normalizedEffort = normalizedSelection(effort)
        let normalizedAddOns = normalizedRoleAddOns(roleAddOns)
        let normalizedSkipVerifyBuild: Bool? = skipVerifyBuild == true ? true : nil
        return HandoffPlanApprovedStep(
            agent: agent,
            roleID: roleID,
            effectiveRoleID: effectiveRoleID,
            model: normalizedModel,
            effort: normalizedEffort,
            roleAddOns: normalizedAddOns,
            skipVerifyBuild: normalizedSkipVerifyBuild,
            roleProfileDigest: roleProfileDigest,
            routingMode: routingMode,
            baseRoleID: baseRoleID,
            allowedRoutes: allowedRoutes,
            digest: stepDigest(
                for: step,
                agent: agent,
                roleID: roleID,
                effectiveRoleID: effectiveRoleID,
                model: normalizedModel,
                effort: normalizedEffort,
                roleAddOns: normalizedAddOns,
                skipVerifyBuild: normalizedSkipVerifyBuild,
                routingMode: routingMode,
                baseRoleID: baseRoleID,
                allowedRoutes: allowedRoutes
            )
        )
    }

    /// Byte-for-byte check that a staged proposal file matches the loaded `plan` step snapshot.
    public static func proposalMatchesStep(_ proposal: HandoffProposal, step: HandoffPlanStep, planID: String) -> Bool {
        let planKey = planID.lowercased()
        let stepKey = step.id.lowercased()
        let expectedID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: stepKey)
        let expectedTitle = String(step.title.prefix(HandoffProposal.maximumTitleLength))
        return proposal.id == expectedID
            && proposal.planID?.lowercased() == planKey
            && proposal.stepID?.lowercased() == stepKey
            && proposal.targetProjectID == step.targetProjectID
            && proposal.title == expectedTitle
            && proposal.prompt == step.prompt
            && proposal.wantsWorktree == step.useWorktree
    }

    private static func sha256Hex(_ fields: [String]) -> String {
        var hasher = SHA256()
        for field in fields {
            let utf8 = Data(field.utf8)
            hasher.update(data: Data("\(utf8.count):".utf8))
            hasher.update(data: utf8)
            hasher.update(data: Data([0x0A]))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Pure Decision Table

    public static func evaluate(input: Input) -> Decision {
        guard let plan = input.plan,
              let rawCurrentStepID = input.currentStepID,
              let currentStep = plan.step(id: rawCurrentStepID) else {
            return .noop
        }
        let control = input.control
        guard control.autoAdvanceEnabled, control.pausedReason == nil else {
            return .noop
        }
        if control.cancelledAt != nil {
            return .pause(.planCancelled)
        }

        // Turn failure / stop / limit signals always pause immediately.
        if input.hasLimitResume {
            return .pause(.limitReached)
        }
        if input.wasStopped {
            return .pause(.turnStopped)
        }
        if input.hasError || input.turnStatus != .completed {
            return .pause(.turnFailed)
        }

        // Open approval or settings proposal pauses auto-advance even before step completion.
        if input.hasPendingApproval {
            return .pause(.pendingApproval)
        }
        if input.hasOpenSettingsProposal {
            return .pause(.settingsProposalOpen)
        }

        // Clean turn on a multi-turn step where the agent has not called `complete_handoff_step` yet:
        // keep auto-advance armed without pausing.
        guard currentStep.status == .completed else {
            return .noop
        }

        // Resolve the next pending step; if none, the plan is finished.
        guard let nextStep = plan.nextPendingStep(after: currentStep.id, control: control) else {
            return .noop
        }
        let nextKey = nextStep.id.lowercased()

        // Already evaluated or already launched/launching -> noop (no duplicate triggers).
        if control.evaluatedAutoAdvanceStepIDs.contains(nextKey)
            || control.evaluatedAutoAdvanceStepIDs.contains(nextStep.id)
            || control.stepLaunchStates[nextKey] != nil
            || control.stepLaunchStates[nextStep.id] != nil
            || input.alreadyLaunchedStepIDs.contains(nextKey) {
            return .noop
        }

        if currentStep.result == .notDone {
            return .pause(.stepNotDone)
        }
        if input.currentTurnWaitsForUser {
            return .pause(.pendingApproval)
        }

        // Runtime safety circuit breakers.
        if input.isRestartPending || input.isShuttingDown {
            return .pause(.restartPending)
        }
        if !input.isChatIdleForAutoAdvance {
            return .pause(.chatBusy)
        }
        if control.dismissedStepIDs.contains(nextKey) || control.dismissedStepIDs.contains(nextStep.id) {
            return .pause(.stepDismissed)
        }

        // Target availability.
        guard input.targetProjectExists,
              input.targetAgentAvailable,
              input.targetRoleSupported,
              let nextEffectiveRoleID = input.nextEffectiveRoleID else {
            return .pause(.targetUnavailable)
        }

        // Operator role is never auto-launched (neither from nor into Operator).
        if input.currentEffectiveRoleID == AgentRoleID.fullOperator
            || input.currentRoleIsUnrestricted
            || nextEffectiveRoleID == AgentRoleID.fullOperator
            || input.nextRoleIsUnrestricted {
            return .pause(.operatorRoleNotAutoLaunched)
        }
        if control.coordinatorManagedAutoAdvance == true, let blocked = input.coordinatorAutoAdvanceBlockedReason {
            return .pause(blocked)
        }

        // Plan and per-step digest verification.
        guard control.planImmutableDigest == planImmutableDigest(for: plan) else {
            return .pause(.planModified)
        }
        guard let approved = control.approvedSteps[nextKey] ?? control.approvedSteps[nextStep.id] else {
            return .pause(.planModified)
        }
        if approved.effectiveRoleID != nextEffectiveRoleID || roleProfileDrifted(approved, current: input.nextRoleProfileDigest) {
            return .pause(.roleChanged)
        }
        let expectedStepDigest = stepDigest(
            for: nextStep,
            agent: approved.agent,
            roleID: approved.roleID,
            effectiveRoleID: nextEffectiveRoleID,
            model: approved.model,
            effort: approved.effort,
            roleAddOns: approved.roleAddOns,
            skipVerifyBuild: approved.skipVerifyBuild,
            routingMode: approved.routingMode,
            baseRoleID: approved.baseRoleID,
            allowedRoutes: approved.allowedRoutes
        )
        guard approved.digest == expectedStepDigest else {
            return .pause(.planModified)
        }

        // Staged proposal file presence and byte-for-byte parity with the loaded plan snapshot.
        guard let proposal = input.matchingProposal else {
            return .pause(.missingProposal)
        }
        guard proposalMatchesStep(proposal, step: nextStep, planID: plan.id) else {
            return .pause(.proposalMismatch)
        }

        // Boundary crossing between step k and step k+1: pause when (project, effectiveRole) changes.
        if currentStep.targetProjectID != nextStep.targetProjectID
            || input.currentEffectiveRoleID != nextEffectiveRoleID {
            return .pause(.boundaryCrossing)
        }

        if plan.effectiveDeliveryPolicy == .planBranch, input.supportsPlanBranch {
            // The next step continues on the same branch, so the work must be committed there, not merged.
            let hasNoCommit = input.prevStepBaseSHA != nil && input.planHeadSHA == input.prevStepBaseSHA
            if !input.isPlanWorktreeClean || hasNoCommit { return .pause(.stepNotDone) }
        } else if !nextStep.useWorktree && input.hasUnmergedWorktreeCommits {
            // From worktree: true to worktree: false.
            return .pause(.unmergedWorktreeCommits)
        }

        let config = LaunchConfig(
            planID: plan.id.lowercased(),
            currentStepID: currentStep.id.lowercased(),
            nextStepID: nextKey,
            proposalID: proposal.id,
            targetProjectID: nextStep.targetProjectID,
            agent: approved.agent,
            roleID: approved.roleID,
            effectiveRoleID: nextEffectiveRoleID,
            model: approved.model,
            effort: approved.effort,
            roleAddOns: approved.roleAddOns,
            skipVerifyBuild: approved.skipVerifyBuild == true,
            openChat: control.autoAdvanceOpenChat
        )
        return .startCountdown(proposal: proposal, nextStep: nextStep, config: config)
    }
}
