import Foundation
import UserNotifications
import AgentContract
import AppCore

/// Active 5-second auto-advance countdown shown simultaneously in `HandoffProposalCard`, `HandoffPlanBar`
/// (step chat and creator chat), the sidebar chat row badge, and a macOS system notification.
struct HandoffPlanAutoAdvanceCountdown: Equatable, Identifiable {
    var id: String { proposalID }
    let planID: String
    let currentStepID: String
    let nextStepID: String
    let nextStepPosition: Int
    let totalSteps: Int
    let nextStepTitle: String
    let targetProjectName: String
    let proposalID: String
    let sourceChatID: String
    let creatorChatID: String
    let summary: String?
    let nextStepNotes: String?
    let config: HandoffPlanAutoAdvance.LaunchConfig
    let startedAt: Date
    let fireAt: Date
    var remainingSeconds: Int
}

struct HandoffSelectionOption: Identifiable, Equatable {
    let id: String
    let title: String
}

struct HandoffPlanStepSelectionInput: Equatable {
    var agent: AgentConnectionID?
    var model: String?
    var effort: String?
    /// Canonical `RoleAddOn` raw values; `nil` inherits the target project's `chatRoleAddOns`.
    var roleAddOns: [String]?
    /// Explicit verify-build opt-out (`true` = disabled, `false` = enabled, `nil` = inherit).
    var skipVerifyBuild: Bool?
}

struct ResolvedHandoffStepConfig: Equatable {
    let agent: AgentConnectionID
    let model: String?
    let effort: String?
    /// Explicit user-configured add-ons (`nil` = inherit project default).
    let roleAddOns: [String]?
    let effectiveRoleAddOns: Set<RoleAddOn>
    /// Effective verify-build opt-out (`true` only when target project supports verify build).
    let skipVerifyBuild: Bool
    let hasManualModelOverride: Bool
    let hasManualEffortOverride: Bool
    /// Why the step's default provider, suggested model or effort cannot run; nil after an approval or a manual choice.
    var issue: HandoffSuggestedSelectionIssue? = nil
}

/// Why a handoff's default provider, or the model or effort an agent suggested for it, cannot run. The card shows it and blocks Launch.
enum HandoffSuggestedSelectionIssue: Equatable {
    case unknownModel(model: String)
    case providerNotInstalled(agentName: String)
    case providerNotConnected(agentName: String)
    case modelUnavailable(model: String, agentName: String)
    case unsupportedEffort(effort: String, model: String, supported: [String])

    /// Shared with the handoff tools (`selection_issue_code`) and Switchboard Web.
    var code: String {
        switch self {
        case .unknownModel: "unknownModel"
        case .providerNotInstalled: "providerNotInstalled"
        case .providerNotConnected: "providerNotConnected"
        case .modelUnavailable: "modelUnavailable"
        case .unsupportedEffort: "unsupportedEffort"
        }
    }

    var localizedDescription: String {
        switch self {
        case .unknownModel(let model):
            return L10n.text("Неизвестная модель «\(model)». Выбери модель вручную.",
                             "Unknown model \"\(model)\". Choose a model yourself.")
        case .providerNotInstalled(let agentName):
            return L10n.text("\(agentName) не установлен на этом Mac. Установи его или выбери другого агента.",
                             "\(agentName) is not installed on this Mac. Install it or choose another agent.")
        case .providerNotConnected(let agentName):
            return L10n.text("\(agentName) не подключён или в нём не выполнен вход. Подключи его или выбери другого агента.",
                             "\(agentName) is not connected or not signed in. Connect it or choose another agent.")
        case .modelUnavailable(let model, let agentName):
            return L10n.text("Модель \(model) недоступна в \(agentName). Выбери другую модель.",
                             "\(model) is not available in \(agentName). Choose another model.")
        case .unsupportedEffort(let effort, let model, let supported):
            let list = supported.joined(separator: ", ")
            let target = model.isEmpty ? L10n.text("модели по умолчанию", "the default model") : model
            return supported.isEmpty
                ? L10n.text("Уровень рассуждения «\(effort)» недоступен для \(target).",
                            "Reasoning effort \"\(effort)\" is not available for \(target).")
                : L10n.text("Уровень рассуждения «\(effort)» недоступен для \(target). Доступны: \(list).",
                            "Reasoning effort \"\(effort)\" is not available for \(target). Available: \(list).")
        }
    }
}

/// Agent, model and effort a handoff starts with. `nil` model or effort means the target project's default.
struct ResolvedHandoffSelection: Equatable {
    var agent: AgentConnectionID
    var model: String?
    var effort: String?
    var issue: HandoffSuggestedSelectionIssue?
    /// False when nobody named a model or effort and the values are remembered from the source chat.
    var isSuggested: Bool
}

enum HandoffModelSelectionFailure: Error, Equatable {
    case invalidFormat
    case modelUnavailable(agentName: String)
    case effortUnavailable
    case modelsNotLoaded(agentName: String)

    var localizedDescription: String {
        switch self {
        case .invalidFormat:
            return L10n.text("Некорректные параметры модели или уровня рассуждения.",
                             "Invalid model or reasoning effort parameters.")
        case .modelUnavailable(let agentName):
            return L10n.text("Выбранная модель недоступна для агента \(agentName).",
                             "The selected model is not available for \(agentName).")
        case .effortUnavailable:
            return L10n.text("Выбранный уровень рассуждения недоступен для этой модели.",
                             "The selected reasoning effort is not available for this model.")
        case .modelsNotLoaded(let agentName):
            return L10n.text("Список моделей агента \(agentName) ещё не загружен.",
                             "The model list for \(agentName) is not loaded yet.")
        }
    }
}

enum HandoffModelValidationOutcome: Equatable {
    case valid(model: String?, effort: String?)
    case deferredToSession(model: String?, effort: String?)
    case invalid(HandoffModelSelectionFailure)
}

/// App-owned lifecycle, reconciliation, recovery, and fallback controls for multi-step `/handoff-plan` workflows.
/// In Stages 1a/1b, `plan.json` is written only by `ChatDirectoryRuntime/server.py` (except 30-day retention under
/// `flock`); Swift owns `SavedState.handoffPlanControls` and deterministic proposal cards in `handoff-proposals/`.
@MainActor extension WorkspaceModel {
    func handoffPlanControl(for planID: String) -> HandoffPlanControl {
        let key = planID.lowercased()
        return state.handoffPlanControls?[key] ?? state.handoffPlanControls?[planID] ?? HandoffPlanControl()
    }

    func mutateHandoffPlanControl(for planID: String, _ body: (inout HandoffPlanControl) -> Void) {
        let key = planID.lowercased()
        var controls = state.handoffPlanControls ?? [:]
        var control = controls[key] ?? controls.removeValue(forKey: planID) ?? HandoffPlanControl()
        body(&control)
        controls[key] = control
        state.handoffPlanControls = controls
    }

    /// Plans whose auto-advance is active (or paused only because a restart is pending); `PlannedRestartIntent` carries them over a restart.
    func activeAutoAdvancePlanIDsForPlannedRestart() -> [String] {
        (state.handoffPlanControls ?? [:]).filter { Self.isAutoAdvanceActive($0.value) }.map { $0.key.lowercased() }.sorted()
    }
    private static func isAutoAdvanceActive(_ control: HandoffPlanControl) -> Bool {
        control.autoAdvanceEnabled
            && (control.pausedReason == nil || control.pausedReason == .restartPending)
            && !control.isWithdrawn
            && control.finishedAt == nil
    }

    private static let unexpectedRestartCodePrefix = "plan.unexpected_restart."
    static func unexpectedRestartIncidentCode(planID: String) -> String { unexpectedRestartCodePrefix + planID.lowercased() }
    static func unexpectedRestartPlanID(from code: String) -> String? {
        guard code.hasPrefix(unexpectedRestartCodePrefix) else { return nil }
        return HandoffPlan.normalizedUUID(String(code.dropFirst(unexpectedRestartCodePrefix.count)))
    }

    /// Consumes the single-use `RestartContinuation` and `PlannedRestartIntent` files strictly before handoff-plan launch
    /// recovery, so a planned restart keeps `autoAdvance` of the plans that were active when it began.
    @discardableResult
    func recoverHandoffPlansForBoot(
        continuationURL: URL = RestartContinuation.file,
        intentURL: URL = PlannedRestartIntent.file,
        now: Date = Date()
    ) -> [String] {
        let continuations = RestartContinuation.take(from: continuationURL, now: now)
        let intent = PlannedRestartIntent.take(from: intentURL, now: now)
        // The restart was planned, but the watchdog brought the previous build back. Reports keep whole seconds.
        let isRolledBack = intent.flatMap { intent in
            autonomyWatchdog.watchdog.report().map { TimeInterval($0.timestamp) >= intent.recordedAt.timeIntervalSince1970.rounded(.down) }
        } ?? false
        pendingPlannedRestartAutoAdvancePlans = recoverHandoffPlanLaunchStatesOnLaunch(
            plannedRestartChatIDs: Set(continuations), restartIntent: intent, isRolledBack: isRolledBack, now: now
        )
        return continuations
    }

    /// Pauses any surviving planned-restart plans whose requester chat was not positively queued by `continueAfterRestart`.
    func pauseUnqueuedPlannedRestartAutoAdvancePlans(queuedChatIDs: Set<String> = []) {
        guard !pendingPlannedRestartAutoAdvancePlans.isEmpty else { return }
        let pending = pendingPlannedRestartAutoAdvancePlans
        pendingPlannedRestartAutoAdvancePlans = [:]
        let queuedLower = Set(queuedChatIDs.map { $0.lowercased() })
        var pausedAny = false
        for (planKey, requesterChatID) in pending {
            guard !queuedLower.contains(requesterChatID.lowercased()) else { continue }
            let control = handoffPlanControl(for: planKey)
            if control.autoAdvanceEnabled && control.pausedReason == nil && control.cancelledAt == nil && control.finishedAt == nil {
                pauseHandoffPlanAutoAdvance(planID: planKey, reason: .appRestarted)
                AppLog.lifecycle.notice("Handoff plan \(planKey, privacy: .public) auto-advance paused (.appRestarted): restart continuation was not queued for chat \(requesterChatID, privacy: .public)")
                pausedAny = true
            }
        }
        if pausedAny {
            mobileRemote.requestPublication(immediate: true)
        }
    }

    /// Startup recovery: `.preparing` never created a session and resets safely to nil;
    /// `.launching` may have created a session before a crash and becomes `.uncertain` with `interruptedLaunch`;
    /// active `autoAdvance` plans without an existing pause survive a planned restart when `restartIntent` lists them and
    /// their approval still matches between two clean steps (`planQueue` goes on with them), or when the plan's first remaining uncompleted step chat is in `plannedRestartChatIDs`;
    /// otherwise they pause with `appRestarted`. Without any sign of a planned end, each plan paused here gets an incident.
    /// Returns the surviving plans whose own chat asked for the restart: they still need its continuation message.
    /// A queued plan and a wait for quota or a slot keep their pause; `AutonomyPlanQueueReconciler.start` settles a claim left here.
    @discardableResult
    func recoverHandoffPlanLaunchStatesOnLaunch(plannedRestartChatIDs: Set<String>, restartIntent: PlannedRestartIntent? = nil,
                                                isRolledBack: Bool = false, now: Date = Date()) -> [String: String] {
        guard var controls = state.handoffPlanControls, !controls.isEmpty else { return [:] }
        let normalizedRestartChatIDs = Set(plannedRestartChatIDs.map { $0.lowercased() })
        var survivingPlanRequesters: [String: String] = [:]
        let planned = restartIntent.flatMap { intent in
            intent.kind == .plannedRestart && !isRolledBack && now.timeIntervalSince(intent.recordedAt) <= PlannedRestartIntent.maximumAge ? intent : nil
        }
        let intendedPlanIDs = Set((planned?.activeAutoAdvancePlanIDs ?? []).map { $0.lowercased() })
        let endedUnexpectedly = restartIntent == nil && normalizedRestartChatIDs.isEmpty
        var interruptedPlans: [(planKey: String, reason: HandoffPlanPauseReason)] = []

        if !normalizedRestartChatIDs.isEmpty {
            let activeChats = activeChats.filter { !$0.isScheduledRecord }
            for chat in activeChats where normalizedRestartChatIDs.contains(chat.id.lowercased()) {
                guard let ref = chat.handoffPlanRef else { continue }
                let planKey = ref.planID.lowercased()
                let stepKey = ref.stepID.lowercased()
                guard let control = controls[planKey] ?? controls[ref.planID],
                      control.autoAdvanceEnabled,
                      control.pausedReason == nil || control.pausedReason == .restartPending,
                      control.cancelledAt == nil,
                      control.finishedAt == nil else {
                    continue
                }
                guard let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
                      let stepIndex = plan.stepIndex(id: stepKey) else {
                    continue
                }
                let step = plan.steps[stepIndex]
                // All earlier steps must already be completed or skipped so an out-of-order manual launch cannot survive.
                let earlierAllDone = plan.steps[..<stepIndex].allSatisfy { earlier in
                    let earlierKey = earlier.id.lowercased()
                    return earlier.status == .completed
                        || control.manualStepCompletions[earlierKey] != nil
                        || control.manualStepCompletions[earlier.id] != nil
                        || control.skippedStepIDs.contains(earlierKey)
                        || control.skippedStepIDs.contains(earlier.id)
                }
                guard earlierAllDone else { continue }

                // The requesting step must be the currently active, uncompleted, launched step matching this exact chat.
                let stepCompleted = step.status == .completed
                    || control.manualStepCompletions[stepKey] != nil
                    || control.manualStepCompletions[step.id] != nil
                let stepSkipped = control.skippedStepIDs.contains(stepKey) || control.skippedStepIDs.contains(step.id)
                let launchState = control.stepLaunchStates[stepKey] ?? control.stepLaunchStates[step.id]
                let recordedChatID = control.stepChatIDs[stepKey] ?? control.stepChatIDs[step.id]
                guard !stepCompleted,
                      !stepSkipped,
                      launchState == .launched,
                      recordedChatID?.lowercased() == chat.id.lowercased() else {
                    continue
                }

                // No later step may already have launch state, a recorded chat, or an active (non-archived) chat.
                let hasLaterActivity = plan.steps[(stepIndex + 1)...].contains { later in
                    let laterKey = later.id.lowercased()
                    if control.stepLaunchStates[laterKey] != nil || control.stepLaunchStates[later.id] != nil {
                        return true
                    }
                    if control.stepChatIDs[laterKey] != nil || control.stepChatIDs[later.id] != nil {
                        return true
                    }
                    let laterRef = HandoffPlanRef(planID: planKey, stepID: laterKey)
                    return activeChats.contains { $0.handoffPlanRef == laterRef }
                }
                guard !hasLaterActivity else { continue }

                survivingPlanRequesters[planKey] = chat.id
            }
        }

        var changed = false
        for (planID, var control) in controls {
            let planKey = planID.lowercased()
            let wasActive = Self.isAutoAdvanceActive(control)
            var hadInterruptedLaunch = false
            for (stepID, launchState) in control.stepLaunchStates {
                switch launchState {
                case .preparing:
                    control.stepLaunchStates.removeValue(forKey: stepID)
                    changed = true
                case .launching:
                    control.stepLaunchStates[stepID] = .uncertain
                    hadInterruptedLaunch = true
                    changed = true
                case .launched, .uncertain:
                    break
                }
            }
            if hadInterruptedLaunch {
                survivingPlanRequesters.removeValue(forKey: planKey)
                if control.pausedReason != .interruptedLaunch {
                    control.pausedReason = .interruptedLaunch
                    changed = true
                }
            } else if control.autoAdvanceEnabled,
                      control.pausedReason == nil || control.pausedReason == .restartPending,
                      control.cancelledAt == nil,
                      control.finishedAt == nil {
                if intendedPlanIDs.contains(planKey) {
                    if let drift = plannedRestartDrift(planKey: planKey, control: control) {
                        control.pausedReason = drift.reason
                        control.pausedDetail = drift.reason.keepsDetail ? drift.detail : nil
                        survivingPlanRequesters.removeValue(forKey: planKey)
                        changed = true
                        AppLog.lifecycle.notice("Handoff plan \(planKey, privacy: .public) auto-advance paused (\(drift.reason.rawValue, privacy: .public)): it changed during the planned restart")
                    } else if !isAtCleanStepBoundary(planKey: planKey, control: control) {
                        control.pausedReason = .appRestarted
                        survivingPlanRequesters.removeValue(forKey: planKey)
                        changed = true
                        AppLog.lifecycle.notice("Handoff plan \(planKey, privacy: .public) auto-advance paused (.appRestarted): a step failed or its launch is uncertain")
                    } else {
                        if control.pausedReason == .restartPending {
                            control.pausedReason = nil
                            control.pausedDetail = nil
                            changed = true
                        }
                        if survivingPlanRequesters[planKey] == nil {
                            survivingPlanRequesters[planKey] = activeChats.first {
                                !$0.isScheduledRecord && $0.handoffPlanRef?.planID.lowercased() == planKey && normalizedRestartChatIDs.contains($0.id.lowercased())
                            }?.id
                        }
                        // A chat that asked for the restart goes on by its own message.
                        if survivingPlanRequesters[planKey] == nil { planQueue.resumeAfterRestart(planKey) }
                        AppLog.lifecycle.notice("Handoff plan \(planKey, privacy: .public) auto-advance survived planned restart")
                    }
                } else if let requesterChatID = survivingPlanRequesters[planKey] {
                    if control.pausedReason == .restartPending {
                        control.pausedReason = nil
                        control.pausedDetail = nil
                        changed = true
                    }
                    AppLog.lifecycle.notice("Handoff plan \(planKey, privacy: .public) auto-advance survived planned restart via chat \(requesterChatID, privacy: .public)")
                } else {
                    control.pausedReason = .appRestarted
                    changed = true
                }
            } else {
                survivingPlanRequesters.removeValue(forKey: planKey)
            }
            controls[planID] = control
            if endedUnexpectedly, wasActive, let reason = control.pausedReason { interruptedPlans.append((planKey, reason)) }
        }
        if changed {
            state.handoffPlanControls = controls
            persist()
        }
        for plan in interruptedPlans { reportUnexpectedRestart(planKey: plan.planKey, reason: plan.reason) }
        return survivingPlanRequesters
    }

    /// No step has an uncertain launch, and no active step's current chat ended its last turn with an error or an unknown result.
    /// Skipped steps, manually completed steps, and archived/replaced chats of earlier attempts do not block a clean restart.
    private func isAtCleanStepBoundary(planKey: String, control: HandoffPlanControl) -> Bool {
        guard !control.stepLaunchStates.values.contains(where: { $0 == .launching || $0 == .uncertain }) else {
            return false
        }
        if let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory) {
            for step in plan.steps {
                let stepKey = step.id.lowercased()
                if control.skippedStepIDs.contains(stepKey) || control.skippedStepIDs.contains(step.id) { continue }
                if control.manualStepCompletions[stepKey] != nil || control.manualStepCompletions[step.id] != nil { continue }
                guard let chat = stepChat(step, of: plan), !chat.isWakeupAudit else { continue }
                if chat.lastTurnFailed == true || chat.lastTurnOutcome == .failed || chat.lastTurnOutcome == .uncertain {
                    return false
                }
            }
            return true
        }
        return !state.chats.contains { chat in
            !chat.isArchived && chat.handoffPlanRef?.planID.lowercased() == planKey && !chat.isWakeupAudit
                && (chat.lastTurnFailed == true || chat.lastTurnOutcome == .failed || chat.lastTurnOutcome == .uncertain)
        }
    }

    private func plannedRestartDrift(planKey: String, control: HandoffPlanControl) -> (reason: HandoffPlanPauseReason, detail: String?)? {
        guard let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory) else { return (.planModified, nil) }
        return approvedHandoffPlanDrift(plan: plan, control: control)
    }

    /// Without autonomy in the project, only the plan's ID is recorded.
    private func reportUnexpectedRestart(planKey: String, reason: HandoffPlanPauseReason) {
        let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory)
        // `finishedAt` may be missing although the last step reported its end.
        guard plan?.isFinished(control: handoffPlanControl(for: planKey)) != true else { return }
        let code = Self.unexpectedRestartIncidentCode(planID: planKey)
        let next = plan.flatMap { remainingStepsForAutoAdvanceReview(plan: $0).first }
        // The step that ran, or the last one before it that did.
        let activeChatID = plan.flatMap { plan -> String? in
            let end = next.flatMap { plan.stepIndex(id: $0.id) } ?? plan.steps.count - 1
            return plan.steps[...end].reversed().lazy.compactMap { self.stepChat($0, of: plan)?.id }.first
        }
        AppLog.lifecycle.warning("Handoff plan \(planKey, privacy: .public) auto-advance paused (\(reason.rawValue, privacy: .public)): the app ended unexpectedly")
        let recorded = autonomyIntake.collect(.unexpectedRestart, .p1, code: code, chatID: activeChatID, projectID: next?.targetProjectID) {
            L10n.text("Switchboard неожиданно завершился, автозапуск плана «\(plan?.title ?? planKey)» на паузе. ",
                      "Switchboard ended unexpectedly, and auto-advance of the plan \"\(plan?.title ?? planKey)\" is paused. ") + reason.localizedDescription()
        }
        if !recorded { autonomyIntake.collect(.unexpectedRestart, .p1, code: code) }
    }

    private func resolveUnexpectedRestartIncidents(planKey: String) {
        let code = Self.unexpectedRestartIncidentCode(planID: planKey)
        Task { [autonomyIntake] in
            _ = await autonomyIntake.commit { ledger in
                for incident in try await ledger.open() where incident.kind == .unexpectedRestart && incident.code == code {
                    try await ledger.transition(incident.id, to: .resolved, reason: "plan resumed")
                }
            }
        }
    }

    /// The incident says that a plan is paused, but the plan has finished, was withdrawn or replaced, or is not paused any more.
    func isObsoleteRestartIncident(_ incident: AutonomyIncident) -> Bool {
        guard incident.kind == .unexpectedRestart, let planID = Self.unexpectedRestartPlanID(from: incident.code) else { return false }
        let control = handoffPlanControl(for: planID)
        guard control.autoAdvanceEnabled, control.pausedReason != nil, !control.isWithdrawn, control.finishedAt == nil else { return true }
        guard let plan = handoffPlan(id: planID) else { return false }
        return plan.isFinished(control: control) || plan.unhandledReplacement(control: control) != nil
    }

    /// Runs after each change of the plan files and of the incidents. Before the plans are loaded nothing is known about them.
    func resolveObsoleteRestartIncidents() {
        guard handoffPlansLoaded else { return }
        let obsolete = autonomyIntake.incidents.filter { isObsoleteRestartIncident($0) && !autonomyIntake.hasRepairRun($0.id) }
        guard !obsolete.isEmpty else { return }
        for incident in obsolete { autonomyIntake.mirrorIncidentState(incident.id, to: .resolved, reason: "plan is over or not paused") }
        mobileRemote.requestPublication(immediate: true)
    }

    // MARK: - Model & Reasoning Effort Options and Validation

    /// Single effort filter shared by macOS pickers, remote snapshot publishers, and launch/remote validators.
    func allowedHandoffEfforts(for agent: AgentConnectionID, modelID: String) -> [String] {
        if let catalog = modelCatalog(agent) {
            return catalog.efforts.map(\.id).filter { $0 != "max" && catalog.isDispatchableEffort($0) }
        }
        let hidden = profile(agent)?.hiddenComposerEfforts ?? []
        if knownSessionHandoffModels(for: agent).contains(modelID) {
            return (AgentIntegrationFactory.planReview.provider(agent)?.fallbackEfforts ?? []).filter { !hidden.contains($0) }
        }
        guard let info = agentState(agent).models.first(where: { $0.id == modelID }) else { return [] }
        return info.efforts.filter { !hidden.contains($0) }
    }

    func handoffModelOptions(for agent: AgentConnectionID) -> [HandoffSelectionOption] {
        if let catalog = modelCatalog(agent) {
            return catalog.runnable.map { HandoffSelectionOption(id: $0.id, title: $0.menuTitle) }
        }
        let known = knownSessionHandoffModels(for: agent)
        if !known.isEmpty { return known.map { HandoffSelectionOption(id: $0, title: handoffModelTitle($0, for: agent)) } }
        return selectableModels(for: agent).map { HandoffSelectionOption(id: $0.id, title: $0.displayName) }
    }

    /// Models of an agent that lists them only inside a session, while no session has reported them; empty otherwise.
    private func knownSessionHandoffModels(for agent: AgentConnectionID) -> [String] {
        guard traits(agent).contains(.sessionModels), agentState(agent).models.isEmpty,
              let provider = AgentIntegrationFactory.planReview.provider(agent) else { return [] }
        let hidden = profile(agent)?.hiddenModels ?? []
        let ids = Set(provider.aliases.values).union(provider.titles.keys).union([profile(agent)?.sessionDefault?.model].compactMap { $0 })
        return ids.filter { !hidden.contains($0) }.sorted()
    }

    /// `options` plus the selected value when it is not listed, so a picker shows an unavailable suggestion instead of a blank.
    func handoffOptions(_ options: [HandoffSelectionOption], keeping selected: String, title: String) -> [HandoffSelectionOption] {
        guard !selected.isEmpty, !options.contains(where: { $0.id == selected }) else { return options }
        return options + [HandoffSelectionOption(id: selected, title: title + L10n.text(" (недоступно)", " (unavailable)"))]
    }

    // MARK: - Suggested model and effort

    func handoffProviderName(_ agent: AgentConnectionID) -> String {
        profile(agent)?.name ?? AgentIntegrationFactory.planReview.provider(agent)?.name ?? agent.agent.rawValue
    }

    /// Splits `<model>:<effort>` and normalizes the effort; an explicit effort wins over the suffix.
    static func normalizedHandoffSuggestion(model rawModel: String?, effort rawEffort: String?) -> (model: String?, effort: String?) {
        var model = HandoffPlanAutoAdvance.normalizedSelection(rawModel)
        var effort = HandoffPlanAutoAdvance.normalizedSelection(rawEffort)
        if let token = model, let colon = token.lastIndex(of: ":") {
            model = HandoffPlanAutoAdvance.normalizedSelection(String(token[..<colon]))
            effort = effort ?? HandoffPlanAutoAdvance.normalizedSelection(String(token[token.index(after: colon)...]))
        }
        return (model, effort.map { PlanReview.normalizeEffort($0) ?? $0.lowercased() })
    }

    /// `allowsConnectOnLaunch`: an agent that connects on demand may stay disconnected and an unloaded model list is not an
    /// error, because the launch connects, loads and validates again.
    func handoffSelectionIssue(agent: AgentConnectionID, model: String?, effort: String?, project: UUID?,
                               contextModel: String? = nil, allowsConnectOnLaunch: Bool = false) -> HandoffSuggestedSelectionIssue? {
        let name = handoffProviderName(agent), state = agentState(agent)
        guard isRegistered(agent), state.installed else { return .providerNotInstalled(agentName: name) }
        if !(state.connected && state.authenticated) {
            guard allowsConnectOnLaunch, !traits(agent).contains(.connectsAtLaunch) else { return .providerNotConnected(agentName: name) }
        }
        if allowsConnectOnLaunch, modelCatalog(agent) == nil, state.models.isEmpty { return nil }
        if let model, !handoffModelOptions(for: agent).contains(where: { $0.id == model }) {
            return .modelUnavailable(model: model, agentName: name)
        }
        if let effort {
            let effectiveModel = model ?? contextModel ?? resolvedDefaultModel(agent, project: project)
            let supported = allowedHandoffEfforts(for: agent, modelID: effectiveModel)
            if !supported.contains(effort) { return .unsupportedEffort(effort: effort, model: effectiveModel, supported: supported) }
        }
        return nil
    }

    /// Resolves a model named by the user (ID or alias) to its provider. An invalid value stays in the result with its issue.
    func resolveSuggestedHandoffSelection(model rawModel: String?, effort rawEffort: String?, project: UUID?,
                                          fallbackAgent: AgentConnectionID? = nil, contextModel: String? = nil,
                                          allowsConnectOnLaunch: Bool = false) -> ResolvedHandoffSelection {
        let (token, effort) = Self.normalizedHandoffSuggestion(model: rawModel, effort: rawEffort)
        let fallback = fallbackAgent ?? defaultHandoffAgent(for: project)
        guard let token else {
            let issue = handoffSelectionIssue(agent: fallback, model: nil, effort: effort, project: project,
                                              contextModel: contextModel, allowsConnectOnLaunch: allowsConnectOnLaunch)
            return ResolvedHandoffSelection(agent: fallback, model: nil, effort: effort, issue: issue, isSuggested: effort != nil)
        }
        let directory = AgentIntegrationFactory.planReview
        let models: (AgentConnectionID) -> [AgentModelInfo] = { agent in
            self.handoffModelOptions(for: agent).map { AgentModelInfo(id: $0.id, displayName: $0.title) }
        }
        if let match = directory.matchModel(token, preferredProvider: nil, allowPrefixFallback: false, models: models) {
            let issue = handoffSelectionIssue(agent: match.connection, model: match.model, effort: effort, project: project,
                                              allowsConnectOnLaunch: allowsConnectOnLaunch)
            return ResolvedHandoffSelection(agent: match.connection, model: match.model, effort: effort, issue: issue, isSuggested: true)
        }
        // Agents outside `planReview` (such as custom or test connections) still match their own listed model IDs.
        let loweredToken = token.lowercased()
        for candidate in [fallback] + agentIDs.filter({ $0 != fallback }) {
            if let exact = handoffModelOptions(for: candidate).first(where: { $0.id.lowercased() == loweredToken }) {
                let issue = handoffSelectionIssue(agent: candidate, model: exact.id, effort: effort, project: project,
                                                  allowsConnectOnLaunch: allowsConnectOnLaunch)
                return ResolvedHandoffSelection(agent: candidate, model: exact.id, effort: effort, issue: issue, isSuggested: true)
            }
        }
        // The prefix still names the provider, whose own problem explains why the model is not listed.
        if let guess = directory.matchModel(token, preferredProvider: nil, models: models) {
            let issue = handoffSelectionIssue(agent: guess.connection, model: nil, effort: nil, project: project,
                                              allowsConnectOnLaunch: allowsConnectOnLaunch) ?? .unknownModel(model: token)
            return ResolvedHandoffSelection(agent: guess.connection, model: guess.model, effort: effort, issue: issue, isSuggested: true)
        }
        return ResolvedHandoffSelection(agent: fallback, model: token, effort: effort, issue: .unknownModel(model: token), isSuggested: true)
    }

    /// Model and effort an unnamed handoff keeps from its source chat when that chat runs on `agent`. The Overview
    /// coordinator's own settings say nothing about the task, so they are never kept.
    func rememberedHandoffSelection(from sourceChat: Chat?, agent: AgentConnectionID, project: UUID?) -> (model: String?, effort: String?) {
        guard let sourceChat, !sourceChat.isCoordinator, sourceChat.nativeSession?.connection == agent else { return (nil, nil) }
        let model = HandoffPlanAutoAdvance.normalizedSelection(sourceChat.model).flatMap { candidate in
            handoffModelOptions(for: agent).contains(where: { $0.id == candidate }) ? candidate : nil
        }
        let efforts = allowedHandoffEfforts(for: agent, modelID: model ?? resolvedDefaultModel(agent, project: project))
        let effort = HandoffPlanAutoAdvance.normalizedSelection(sourceChat.effort).flatMap { efforts.contains($0) ? $0 : nil }
        return (model, effort)
    }

    /// Selection a handoff card starts with: approval or manual override of the plan step, then the named model or effort,
    /// then the default provider with `rememberedHandoffSelection`.
    func resolvedHandoffProposalSelection(for proposal: HandoffProposal, project: UUID? = nil,
                                          fallbackAgent: AgentConnectionID? = nil) -> ResolvedHandoffSelection {
        let projectID = project ?? proposal.targetProjectID
        var agent = fallbackAgent ?? defaultHandoffAgent(for: projectID)
        if let planID = proposal.planID, let stepID = proposal.stepID {
            let control = handoffPlanControl(for: planID), stepKey = stepID.lowercased()
            // The card can load before its plan; the proposal carries the same suggestion.
            var step = handoffPlan(id: planID)?.step(id: stepID)
                ?? HandoffPlanStep(id: stepID, title: proposal.title, targetProjectID: projectID,
                                   targetProjectName: proposal.targetProjectName, prompt: proposal.prompt,
                                   model: proposal.model, effort: proposal.effort)
            step.targetProjectID = projectID
            let resolved = resolvedHandoffStepConfig(for: step, control: control, fallbackAgent: agent)
            let namesSelection = HandoffPlanAutoAdvance.normalizedSelection(step.model) != nil
                || HandoffPlanAutoAdvance.normalizedSelection(step.effort) != nil
            if resolved.model != nil || resolved.effort != nil || (resolved.issue != nil && namesSelection)
                || resolved.hasManualModelOverride || resolved.hasManualEffortOverride
                || (control.approvedSteps[stepKey] ?? control.approvedSteps[stepID]) != nil {
                return ResolvedHandoffSelection(agent: resolved.agent, model: resolved.model, effort: resolved.effort,
                                                issue: resolved.issue, isSuggested: true)
            }
            agent = resolved.agent
        } else if HandoffPlanAutoAdvance.normalizedSelection(proposal.model) != nil {
            return resolveSuggestedHandoffSelection(model: proposal.model, effort: proposal.effort, project: projectID, fallbackAgent: agent)
        }
        let remembered = rememberedHandoffSelection(from: chat(proposal.sourceChatID), agent: agent, project: projectID)
        guard !proposal.isPlanStep, HandoffPlanAutoAdvance.normalizedSelection(proposal.effort) != nil else {
            return ResolvedHandoffSelection(agent: agent, model: remembered.model, effort: remembered.effort,
                                            issue: handoffSelectionIssue(agent: agent, model: nil, effort: nil, project: projectID),
                                            isSuggested: false)
        }
        var suggested = resolveSuggestedHandoffSelection(model: nil, effort: proposal.effort, project: projectID,
                                                         fallbackAgent: agent, contextModel: remembered.model)
        suggested.model = remembered.model
        return suggested
    }

    func handoffEffortOptions(for agent: AgentConnectionID, model: String?, project: UUID?) -> [HandoffSelectionOption] {
        let normalizedModel = HandoffPlanAutoAdvance.normalizedSelection(model)
        let effectiveModel = normalizedModel ?? resolvedDefaultModel(agent, project: project)
        let ids = allowedHandoffEfforts(for: agent, modelID: effectiveModel)
        return ids.map { HandoffSelectionOption(id: $0, title: handoffEffortTitle($0, for: agent)) }
    }

    func handoffModelTitle(_ id: String, for agent: AgentConnectionID) -> String {
        if let catalog = modelCatalog(agent) { return catalog.title(id) }
        if id.isEmpty { return L10n.text("Авто", "Auto") }
        return agentState(agent).models.first { $0.id == id }?.displayName
            ?? AgentIntegrationFactory.planReview.title(of: id) ?? id
    }

    func handoffEffortTitle(_ id: String, for agent: AgentConnectionID) -> String {
        if id.isEmpty { return L10n.text("Авто", "Auto") }
        if let title = modelCatalog(agent)?.effortTitle(id) { return title }
        switch id.lowercased() {
        case "none": return L10n.text("Без рассуждения", "None")
        case "minimal": return L10n.text("Минимальное", "Minimal")
        case "low": return L10n.text("Низкое", "Low")
        case "medium": return L10n.text("Среднее", "Medium")
        case "high": return L10n.text("Высокое", "High")
        case "xhigh": return L10n.text("Очень высокое", "Very high")
        case "max": return L10n.text("Максимальное", "Max")
        default: return id
        }
    }

    /// Validates an optional `(model, effort)` selection for `(agent, project)` without ever silently downgrading
    /// an explicit selection to a default.
    func validateHandoffModelSelection(
        agent: AgentConnectionID,
        model: String?,
        effort: String?,
        project: UUID?,
        allowDeferredSessionDiscovery: Bool = false,
        acceptsKnownSessionModels: Bool = false
    ) -> HandoffModelValidationOutcome {
        if let rawModel = model, rawModel.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return .invalid(.invalidFormat)
        }
        if let rawEffort = effort, rawEffort.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return .invalid(.invalidFormat)
        }
        let normalizedModel = HandoffPlanAutoAdvance.normalizedSelection(model)
        let normalizedEffort = HandoffPlanAutoAdvance.normalizedSelection(effort)
        if let m = normalizedModel, m.utf8.count > RemoteCommand.modelBytes {
            return .invalid(.invalidFormat)
        }
        if let e = normalizedEffort, e.utf8.count > RemoteCommand.effortBytes {
            return .invalid(.invalidFormat)
        }
        if normalizedModel == nil && normalizedEffort == nil {
            return .valid(model: nil, effort: nil)
        }
        if let catalog = modelCatalog(agent) {
            if let m = normalizedModel, !catalog.runnable.contains(where: { $0.id == m }) {
                return .invalid(.modelUnavailable(agentName: agentName(agent)))
            }
            if let e = normalizedEffort {
                let effectiveModel = normalizedModel ?? resolvedDefaultModel(agent, project: project)
                guard allowedHandoffEfforts(for: agent, modelID: effectiveModel).contains(e) else {
                    return .invalid(.effortUnavailable)
                }
            }
            return .valid(model: normalizedModel, effort: normalizedEffort)
        }
        let available = agentState(agent).models
        if available.isEmpty {
            if allowDeferredSessionDiscovery && traits(agent).contains(.sessionModels) {
                return .deferredToSession(model: normalizedModel, effort: normalizedEffort)
            }
            if acceptsKnownSessionModels {
                let effectiveModel = normalizedModel ?? resolvedDefaultModel(agent, project: project)
                if knownSessionHandoffModels(for: agent).contains(effectiveModel),
                   normalizedEffort.map({ allowedHandoffEfforts(for: agent, modelID: effectiveModel).contains($0) }) ?? true {
                    return .valid(model: normalizedModel, effort: normalizedEffort)
                }
            }
            return .invalid(.modelsNotLoaded(agentName: agentName(agent)))
        }
        if let m = normalizedModel, !available.contains(where: { $0.id == m }) {
            return .invalid(.modelUnavailable(agentName: agentName(agent)))
        }
        if let e = normalizedEffort {
            let effectiveModel = normalizedModel ?? resolvedDefaultModel(agent, project: project)
            guard !effectiveModel.isEmpty,
                  allowedHandoffEfforts(for: agent, modelID: effectiveModel).contains(e) else {
                return .invalid(.effortUnavailable)
            }
        }
        return .valid(model: normalizedModel, effort: normalizedEffort)
    }

    /// Resolves concrete model and effort to send to an agent after `validateHandoffModelSelection` succeeded.
    func resolveValidatedHandoffModelAndEffort(
        agent: AgentConnectionID,
        model: String?,
        effort: String?,
        project: UUID
    ) -> (model: String, effort: String) {
        let normalizedModel = HandoffPlanAutoAdvance.normalizedSelection(model)
        let normalizedEffort = HandoffPlanAutoAdvance.normalizedSelection(effort)
        let resolvedModel = normalizedModel ?? resolvedDefaultModel(agent, project: project)
        if let explicitEffort = normalizedEffort {
            return (resolvedModel, explicitEffort)
        }
        if normalizedModel != nil {
            let allowed = allowedHandoffEfforts(for: agent, modelID: resolvedModel)
            if allowed.isEmpty {
                return (resolvedModel, modelCatalog(agent) != nil ? resolvedDefaultEffort(agent, project: project) : "")
            }
            let projectDefault = resolvedDefaultEffort(agent, project: project)
            if allowed.contains(projectDefault) {
                return (resolvedModel, projectDefault)
            }
            if let modelDefault = agentState(agent).models.first(where: { $0.id == resolvedModel })?.defaultEffort,
               allowed.contains(modelDefault) {
                return (resolvedModel, modelDefault)
            }
            return (resolvedModel, allowed.first ?? "")
        }
        return (resolvedModel, resolvedDefaultEffort(agent, project: project))
    }

    /// Resolves effective per-step configuration with strict precedence:
    /// UI manual override (`control.stepOverrides`) > `control.approvedSteps` > `step.model`/`step.effort` from `plan.json` > default.
    /// The suggested model also picks the agent; a suggestion that cannot run stays in the result with its `issue`.
    func resolvedHandoffStepConfig(
        for step: HandoffPlanStep,
        control: HandoffPlanControl,
        fallbackAgent: AgentConnectionID? = nil,
        allowsConnectOnLaunch: Bool = false
    ) -> ResolvedHandoffStepConfig {
        let stepKey = step.id.lowercased()
        let override = control.stepOverrides[stepKey] ?? control.stepOverrides[step.id]
        let approved = control.approvedSteps[stepKey] ?? control.approvedSteps[step.id]
        let suggestion = resolveSuggestedHandoffSelection(model: step.model, effort: step.effort, project: step.targetProjectID,
                                                          fallbackAgent: fallbackAgent, allowsConnectOnLaunch: allowsConnectOnLaunch)
        let agent = override?.agent ?? approved?.agent ?? suggestion.agent
        let targetProject = state.projects.first { $0.id == step.targetProjectID && !$0.isRemoved }
        let hasModelOverride = override?.hasModelOverride == true
        let hasEffortOverride = override?.hasEffortOverride == true
        // A model belongs to its provider: another agent chosen by hand or approved never inherits it.
        let keepsSuggestion = approved == nil && agent == suggestion.agent

        let resolvedModel: String?
        if hasModelOverride {
            resolvedModel = override?.model
        } else if let approved {
            resolvedModel = approved.model
        } else {
            resolvedModel = keepsSuggestion ? suggestion.model : nil
        }

        let resolvedEffort: String?
        if hasEffortOverride {
            resolvedEffort = override?.effort
        } else if let approved {
            resolvedEffort = approved.effort
        } else if keepsSuggestion, hasModelOverride, let suggestedEffort = suggestion.effort {
            // The user replaced the model; the suggested effort stays only when the new model has it.
            let effectiveModel = resolvedModel ?? resolvedDefaultModel(agent, project: step.targetProjectID)
            resolvedEffort = allowedHandoffEfforts(for: agent, modelID: effectiveModel).contains(suggestedEffort) ? suggestedEffort : nil
        } else {
            resolvedEffort = keepsSuggestion ? suggestion.effort : nil
        }

        let issue: HandoffSuggestedSelectionIssue?
        if !keepsSuggestion || hasModelOverride {
            issue = nil
        } else if hasEffortOverride {
            issue = resolveSuggestedHandoffSelection(
                model: Self.normalizedHandoffSuggestion(model: step.model, effort: nil).model, effort: override?.effort,
                project: step.targetProjectID, fallbackAgent: fallbackAgent, allowsConnectOnLaunch: allowsConnectOnLaunch).issue
        } else {
            issue = suggestion.issue
        }

        // A step approved without the project's secrets has no add-ons only in that narrowed role.
        let explicitAddOns = override?.roleAddOns ?? (approved?.baseRoleID == nil ? approved?.roleAddOns : nil)
        let effectiveAddOns: Set<RoleAddOn> = explicitAddOns.map { Set($0.compactMap(RoleAddOn.init(rawValue:))) }
            ?? targetProject.map(Self.projectAddOns) ?? []
        let supportsVerifyBuild = targetProject.map { ChatDirectory.supportsVerifyBuild(projectPath: $0.path) } ?? false
        let rawSkipVerifyBuild: Bool
        if let overrideSkip = override?.skipVerifyBuild {
            rawSkipVerifyBuild = overrideSkip
        } else if let approved {
            rawSkipVerifyBuild = approved.skipVerifyBuild == true
        } else {
            rawSkipVerifyBuild = step.skipVerifyBuild == true
        }
        let effectiveSkipVerifyBuild = supportsVerifyBuild && rawSkipVerifyBuild

        return ResolvedHandoffStepConfig(
            agent: agent,
            model: resolvedModel,
            effort: resolvedEffort,
            roleAddOns: explicitAddOns,
            effectiveRoleAddOns: effectiveAddOns,
            skipVerifyBuild: effectiveSkipVerifyBuild,
            hasManualModelOverride: hasModelOverride,
            hasManualEffortOverride: hasEffortOverride,
            issue: issue
        )
    }

    /// Updates a `pending` (or `staged` unlaunched) step's model, reasoning effort, and/or user-chosen add-ons.
    /// Persists in `HandoffPlanControl.stepOverrides` across restarts even when `autoAdvance` is disabled;
    /// when `autoAdvance` is enabled, re-binds `approvedSteps[stepKey]` and its `stepDigest`, or pauses the plan when the role changed.
    @discardableResult
    func updatePendingHandoffPlanStepConfig(
        planID: String,
        stepID: String,
        agent: AgentConnectionID? = nil,
        model: String? = nil,
        updateModel: Bool = false,
        effort: String? = nil,
        updateEffort: Bool = false,
        roleAddOns: [String]? = nil,
        updateRoleAddOns: Bool = false,
        skipVerifyBuild: Bool? = nil,
        updateSkipVerifyBuild: Bool = false,
        reportUIError: Bool = true
    ) -> Bool {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        guard let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory)
                ?? handoffPlan(id: planKey),
              let step = plan.step(id: stepKey) else {
            return false
        }
        let existingControl = handoffPlanControl(for: planKey)
        guard !existingControl.isWithdrawn else { return false }
        let activeChatIDs = Set(activeChats.filter { !$0.isScheduledRecord }.map(\.id))
        let status = plan.effectiveStatus(for: step, control: existingControl, activeChatIDs: activeChatIDs)
        guard status == .pending || status == .staged else { return false }
        guard let targetProject = state.projects.first(where: { $0.id == step.targetProjectID && !$0.isRemoved }) else {
            if reportUIError { self.error = HandoffPlanPauseReason.targetUnavailable.localizedDescription() }
            return false
        }

        let currentResolved = resolvedHandoffStepConfig(for: step, control: existingControl)
        var override = existingControl.stepOverrides[stepKey] ?? existingControl.stepOverrides[step.id] ?? HandoffPlanStepOverride()
        if let agent {
            override.agent = agent
        }
        let effectiveAgent = override.agent ?? currentResolved.agent

        var nextModel = currentResolved.model
        var nextEffort = currentResolved.effort
        if effectiveAgent != currentResolved.agent {
            // Another agent does not have the previous agent's model.
            if !updateModel { override.hasModelOverride = true; override.model = nil; nextModel = nil }
            if !updateEffort { override.hasEffortOverride = true; override.effort = nil; nextEffort = nil }
        }
        if updateModel {
            override.agent = effectiveAgent
            let normalizedModel = HandoffPlanAutoAdvance.normalizedSelection(model)
            override.hasModelOverride = true
            override.model = normalizedModel
            nextModel = normalizedModel
        }
        if updateEffort {
            let normalizedEffort = HandoffPlanAutoAdvance.normalizedSelection(effort)
            override.hasEffortOverride = true
            override.effort = normalizedEffort
            nextEffort = normalizedEffort
        }
        if updateModel && !updateEffort, let eff = nextEffort {
            let effectiveModel = nextModel ?? resolvedDefaultModel(effectiveAgent, project: targetProject.id)
            if !allowedHandoffEfforts(for: effectiveAgent, modelID: effectiveModel).contains(eff) {
                override.hasEffortOverride = true
                override.effort = nil
                nextEffort = nil
            }
        }
        if updateRoleAddOns {
            override.roleAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(roleAddOns)
        }
        let finalRoleAddOns = updateRoleAddOns ? override.roleAddOns : currentResolved.roleAddOns
        let supportsVerifyBuild = ChatDirectory.supportsVerifyBuild(projectPath: targetProject.path)
        if updateSkipVerifyBuild {
            override.skipVerifyBuild = supportsVerifyBuild ? skipVerifyBuild : nil
        }
        let finalSkipVerifyBuild: Bool = {
            guard supportsVerifyBuild else { return false }
            if updateSkipVerifyBuild {
                return skipVerifyBuild ?? (step.skipVerifyBuild == true)
            }
            return currentResolved.skipVerifyBuild
        }()

        if updateModel || updateEffort || agent != nil {
            switch validateHandoffModelSelection(agent: effectiveAgent, model: nextModel, effort: nextEffort, project: targetProject.id,
                                                 acceptsKnownSessionModels: true) {
            case .valid(let validModel, let validEffort):
                nextModel = validModel
                nextEffort = validEffort
                if override.hasModelOverride { override.model = validModel }
                if override.hasEffortOverride { override.effort = validEffort }
            case .deferredToSession:
                if reportUIError {
                    self.error = HandoffModelSelectionFailure.modelsNotLoaded(agentName: agentName(effectiveAgent)).localizedDescription
                }
                return false
            case .invalid(let failure):
                if reportUIError { self.error = failure.localizedDescription }
                return false
            }
        }

        // Changing a model or add-on must not also approve a role the user has not reviewed: a changed role pauses the plan
        // and keeps the old signature.
        let existingApproved = existingControl.approvedSteps[stepKey] ?? existingControl.approvedSteps[step.id]
        var pauseReason: HandoffPlanPauseReason?
        var signedRole: HandoffStepRole?
        if existingControl.autoAdvanceEnabled {
            if let existingApproved {
                let role = handoffStepRole(existingApproved.roleID, in: targetProject, roleAddOns: existingApproved.roleAddOns)
                if role.isUnrestricted {
                    pauseReason = .operatorRoleNotAutoLaunched
                } else if role.drifted(from: existingApproved) {
                    pauseReason = .roleChanged
                } else {
                    signedRole = role
                }
            } else {
                pauseReason = .planModified
            }
        }
        mutateHandoffPlanControl(for: planKey) { control in
            if override.isEmpty {
                control.stepOverrides.removeValue(forKey: stepKey)
            } else {
                control.stepOverrides[stepKey] = override
            }
            if let signedRole {
                control.approvedSteps[stepKey] = HandoffPlanAutoAdvance.approvedStep(
                    for: step,
                    agent: effectiveAgent,
                    roleID: existingApproved?.roleID,
                    effectiveRoleID: signedRole.role.id,
                    model: nextModel,
                    effort: nextEffort,
                    roleAddOns: signedRole.baseRoleID == nil ? finalRoleAddOns : [],
                    skipVerifyBuild: finalSkipVerifyBuild ? true : nil,
                    roleProfileDigest: signedRole.profileDigest,
                    routingMode: existingApproved?.routingMode,
                    baseRoleID: signedRole.baseRoleID,
                    allowedRoutes: existingApproved?.allowedRoutes
                )
            }
        }
        if let pauseReason { pauseHandoffPlanAutoAdvance(planID: planKey, reason: pauseReason) }
        persist()
        mobileRemote.requestPublication(immediate: true)
        return true
    }

    private struct HandoffPlanReconciliationActions {
        var removeIDs: [String] = []
        var writeProposals: [HandoffProposal] = []
    }

    func refreshHandoffPlansAsync() async {
        let snapshot = state
        let projects = snapshot.projects
        let plansDir = handoffPlansDirectory
        let proposalsDir = handoffProposalDirectory
        let (loaded, currentProposals) = await Task.detached(priority: .utility) {
            let plans = HandoffPlanStore.loadAll(projects: projects, directory: plansDir)
            let proposals = HandoffProposalInbox.load(state: snapshot, directory: proposalsDir)
            return (plans, proposals)
        }.value
        let plansChanged = !handoffPlansLoaded || loaded != handoffPlans
        handoffPlansLoaded = true
        if loaded != handoffPlans {
            handoffPlans = loaded
        }
        closeReplacedHandoffPlans(loaded)
        resolveObsoleteRestartIncidents()
        if plansChanged { markCoordinatorDigestPlans(loaded) }
        logHandoffPlanStates()
        await autoArchiveCompletedPlanChats()
        let actions = planHandoffPlanReconciliation(plans: loaded, currentProposals: currentProposals)
        guard !actions.removeIDs.isEmpty || !actions.writeProposals.isEmpty else { return }
        let changed = await Task.detached(priority: .utility) {
            var didChange = false
            for id in actions.removeIDs {
                if HandoffProposalInbox.remove(id, directory: proposalsDir) { didChange = true }
            }
            for proposal in actions.writeProposals {
                if (try? HandoffProposalInbox.write(proposal, directory: proposalsDir)) != nil { didChange = true }
            }
            return didChange
        }.value
        if changed {
            await refreshHandoffProposalsAsync()
        }
    }

    func refreshHandoffPlans() {
        applyHandoffPlans(HandoffPlanStore.loadAll(projects: state.projects, directory: handoffPlansDirectory))
    }

    private func applyHandoffPlans(_ loaded: [HandoffPlan]) {
        let changed = !handoffPlansLoaded || loaded != handoffPlans
        handoffPlansLoaded = true
        if loaded != handoffPlans {
            handoffPlans = loaded
        }
        closeReplacedHandoffPlans(loaded)
        resolveObsoleteRestartIncidents()
        if changed { markCoordinatorDigestPlans(loaded) }
        logHandoffPlanStates()
        reconcileHandoffPlanProposals(plans: loaded)
    }

    /// Plans made since this launch get a digest when they finish; an earlier plan never gets a late one.
    private func markCoordinatorDigestPlans(_ plans: [HandoffPlan]) {
        // Plan files keep whole seconds.
        for plan in plans where plan.createdAt.addingTimeInterval(1) >= launchedAt
            && handoffPlanControl(for: plan.id).coordinatorDigestEligible == nil {
            mutateHandoffPlanControl(for: plan.id) { $0.coordinatorDigestEligible = true }
            persist()
        }
        reconcileCoordinatorDigests()
    }

    /// Dismisses the missing video-guide prompt for a completed UI feature plan.
    func dismissPlanVideoGuide(planID: String) {
        mutateHandoffPlanControl(for: planID) { $0.videoGuideDismissedAt = Date() }
        persist()
        mobileRemote.requestPublication(immediate: true)
    }

    /// Appends a final `feature-video-guide` step to a finished UI feature plan, stages its card, and launches it.
    @discardableResult
    func appendAndLaunchVideoGuideStep(forPlanID planID: String) async -> Bool {
        let planKey = planID.lowercased()
        guard let plan = handoffPlan(id: planKey) else { return false }
        let control = handoffPlanControl(for: planKey)
        guard !control.isWithdrawn,
              !HandoffPlanCompletion.hasVideoGuideStep(in: plan, control: control),
              plan.steps.count < HandoffPlan.maximumSteps else {
            return false
        }
        let validProjects = plan.steps.map(\.targetProjectID).filter { project($0)?.isRemoved == false }
        let counts = Dictionary(validProjects.map { ($0, 1) }, uniquingKeysWith: +)
        let most = counts.values.max()
        let primaryID = validProjects.last { counts[$0] == most } ?? plan.steps.first?.targetProjectID
        guard let primaryID, let targetProject = project(primaryID), !targetProject.isRemoved else { return false }

        let newStep = HandoffPlanCompletion.makeVideoGuideStep(
            for: plan,
            control: control,
            projectID: targetProject.id,
            projectName: targetProject.name
        )
        let updatedPlan: HandoffPlan
        do {
            updatedPlan = try HandoffPlanStore.appendStepLocked(
                planID: plan.id,
                step: newStep,
                status: .staged,
                directory: handoffPlansDirectory
            )
        } catch {
            AppLog.lifecycle.warning("Failed to append video guide step to plan \(planKey, privacy: .public): \(String(describing: error), privacy: .public)")
            return false
        }

        let detID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: newStep.id)
        let activeByID = Dictionary(uniqueKeysWithValues: activeChats.filter { !$0.isScheduledRecord }.map { ($0.id, $0) })
        let hostChatID = preferredStagingChatID(for: updatedPlan, beforeIndex: updatedPlan.steps.count - 1, activeChats: activeByID)
            ?? plan.sourceChatID
        let proposal = HandoffProposal(
            id: detID,
            sourceChatID: hostChatID,
            targetProjectID: targetProject.id,
            targetProjectName: targetProject.name,
            title: String(newStep.title.prefix(HandoffProposal.maximumTitleLength)),
            prompt: newStep.prompt,
            useWorktree: false,
            createdAt: Date(),
            planID: planKey,
            stepID: newStep.id,
            stepPosition: updatedPlan.steps.count,
            totalSteps: updatedPlan.steps.count
        )
        _ = try? HandoffProposalInbox.write(proposal, directory: handoffProposalDirectory)

        mutateHandoffPlanControl(for: planKey) { current in
            current.finishedAt = nil
            current.deliverablesSurfacedAt = nil
            current.videoGuideDismissedAt = nil
            current.finalSummary = nil
        }
        persist()
        await refreshHandoffPlansAsync()
        await refreshHandoffProposalsAsync()

        let resolvedConfig = resolvedHandoffStepConfig(for: newStep, control: handoffPlanControl(for: planKey))
        _ = await launchHandoffProposal(
            proposal.id,
            projectID: targetProject.id,
            agent: resolvedConfig.agent,
            model: resolvedConfig.model,
            effort: resolvedConfig.effort,
            roleAddOns: resolvedConfig.roleAddOns,
            skipVerifyBuild: true,
            title: proposal.title,
            prompt: proposal.prompt,
            useWorktree: false,
            openAfterLaunch: true
        )
        return true
    }

    /// Deterministic reconciliation planner using a single proposal list and a `Set<String>` of active IDs.
    /// 1. Marks orphaned plan-step proposal files for removal (launched/launching/uncertain/cancelled/skipped/dismissed).
    /// 2. Stages missing deterministic proposal files for `staged` steps (e.g. after a crash between plan and card write).
    private func planHandoffPlanReconciliation(
        plans: [HandoffPlan],
        currentProposals: [HandoffProposal]
    ) -> HandoffPlanReconciliationActions {
        let plansByID = Dictionary(uniqueKeysWithValues: plans.map { ($0.id.lowercased(), $0) })
        let activeChats = Dictionary(uniqueKeysWithValues: activeChats.filter { !$0.isScheduledRecord }.map { ($0.id, $0) })
        let launchedRefs: Set<HandoffPlanRef> = Set(state.chats.compactMap(\.handoffPlanRef))
        var activeProposalIDs: Set<String> = Set(currentProposals.map(\.id))
        var actions = HandoffPlanReconciliationActions()

        // 1. Clean up orphaned plan-step proposals.
        for proposal in currentProposals where proposal.isPlanStep {
            guard let planID = proposal.planID?.lowercased(), let stepID = proposal.stepID?.lowercased() else { continue }
            guard let plan = plansByID[planID], let step = plan.step(id: stepID) else {
                actions.removeIDs.append(proposal.id)
                activeProposalIDs.remove(proposal.id)
                continue
            }
            let control = handoffPlanControl(for: planID)
            let launchState = control.stepLaunchStates[stepID]
            let alreadyLaunched = launchedRefs.contains(HandoffPlanRef(planID: planID, stepID: stepID))
                || launchState == .launching || launchState == .launched || launchState == .uncertain
            let invalidated = control.isWithdrawn
                || control.dismissedStepIDs.contains(stepID)
                || control.skippedStepIDs.contains(stepID)
                || step.status == .completed
                || control.manualStepCompletions[stepID] != nil
                || alreadyLaunched
            if invalidated {
                actions.removeIDs.append(proposal.id)
                activeProposalIDs.remove(proposal.id)
            }
        }

        // 2. Restore missing deterministic card for any staged, unlaunched, undismissed step.
        for plan in plans {
            let planID = plan.id.lowercased()
            let control = handoffPlanControl(for: planID)
            guard !control.isWithdrawn else { continue }
            for (index, step) in plan.steps.enumerated() {
                let stepID = step.id.lowercased()
                guard step.status == .staged else { continue }
                guard !control.dismissedStepIDs.contains(stepID),
                      !control.skippedStepIDs.contains(stepID),
                      control.manualStepCompletions[stepID] == nil,
                      control.stepLaunchStates[stepID] == nil,
                      !launchedRefs.contains(HandoffPlanRef(planID: planID, stepID: stepID)) else { continue }
                let detID = HandoffPlan.deterministicProposalID(planID: planID, stepID: stepID)
                guard !activeProposalIDs.contains(detID) else { continue }
                guard let hostChatID = preferredStagingChatID(for: plan, beforeIndex: index, activeChats: activeChats) else { continue }
                let proposal = HandoffProposal(
                    id: detID,
                    sourceChatID: hostChatID,
                    targetProjectID: step.targetProjectID,
                    targetProjectName: step.targetProjectName,
                    title: String(step.title.prefix(HandoffProposal.maximumTitleLength)),
                    prompt: step.prompt,
                    useWorktree: step.useWorktree,
                    createdAt: plan.updatedAt,
                    planID: planID,
                    stepID: stepID,
                    stepPosition: index + 1,
                    totalSteps: plan.steps.count,
                    model: step.model,
                    effort: step.effort
                )
                actions.writeProposals.append(proposal)
                activeProposalIDs.insert(detID)
            }
        }

        return actions
    }

    /// Synchronous reconciliation pass used by synchronous `refreshHandoffPlans()`.
    func reconcileHandoffPlanProposals(plans: [HandoffPlan]) {
        let currentProposals = HandoffProposalInbox.load(state: state, directory: handoffProposalDirectory)
        let actions = planHandoffPlanReconciliation(plans: plans, currentProposals: currentProposals)
        var proposalsChanged = false
        for id in actions.removeIDs {
            if HandoffProposalInbox.remove(id, directory: handoffProposalDirectory) { proposalsChanged = true }
        }
        for proposal in actions.writeProposals {
            if (try? HandoffProposalInbox.write(proposal, directory: handoffProposalDirectory)) != nil { proposalsChanged = true }
        }
        if proposalsChanged {
            refreshHandoffProposals()
        }
    }

    private func preferredStagingChatID(for plan: HandoffPlan, beforeIndex index: Int, activeChats: [String: Chat]) -> String? {
        if index > 0 {
            let previous = plan.steps[index - 1]
            if let completedBy = previous.completedByChatID, activeChats[completedBy] != nil {
                return completedBy
            }
            let control = handoffPlanControl(for: plan.id)
            if let prevChatID = control.stepChatIDs[previous.id.lowercased()], activeChats[prevChatID] != nil {
                return prevChatID
            }
        }
        if activeChats[plan.sourceChatID] != nil {
            return plan.sourceChatID
        }
        return nil
    }

    func handoffPlan(id: String) -> HandoffPlan? {
        let key = id.lowercased()
        return handoffPlans.first { $0.id.lowercased() == key }
    }

    /// Plans visible in `chat`: the plan this chat executes (`handoffPlanRef`), plus plans created from this chat (`sourceChatID`).
    func handoffPlans(forChat chat: Chat) -> [HandoffPlan] {
        var result: [HandoffPlan] = []
        if let ref = chat.handoffPlanRef, let plan = handoffPlan(id: ref.planID) {
            result.append(plan)
        }
        for plan in handoffPlans where plan.sourceChatID == chat.id {
            if !result.contains(where: { $0.id == plan.id }) {
                result.append(plan)
            }
        }
        return result
    }

    /// True when an unfinished handoff plan still needs `chat`, so archiving leaves it: its step is not finished, or no
    /// later step has a chat yet and the next step starts from this one.
    func isChatInActiveHandoffPlan(_ chat: Chat) -> Bool {
        guard let ref = chat.handoffPlanRef, let plan = handoffPlan(id: ref.planID) else { return false }
        let control = handoffPlanControl(for: plan.id)
        guard control.closedAt == nil, !plan.isFinished(control: control) else { return false }
        guard let index = plan.stepIndex(id: ref.stepID) else { return true }
        let status = plan.effectiveStatus(for: plan.steps[index], control: control, activeChatIDs: [])
        guard status == .completed || status == .skipped else { return true }
        return !plan.steps[(index + 1)...].contains { control.stepChatIDs[$0.id.lowercased()] != nil || control.stepChatIDs[$0.id] != nil }
    }

    /// Also covers the chat that created an unfinished plan: the plan's cards and progress return to it.
    func isChatProtectedByActiveHandoffPlan(_ chat: Chat) -> Bool {
        isChatInActiveHandoffPlan(chat) || handoffPlans.contains { plan in
            guard plan.sourceChatID == chat.id else { return false }
            let control = handoffPlanControl(for: plan.id)
            return control.closedAt == nil && !plan.isFinished(control: control)
        }
    }

    /// Steps whose verify-build switch still has an effect: `updatePendingHandoffPlanStepConfig` accepts only these.
    func verifyBuildEditableSteps(in plan: HandoffPlan) -> [HandoffPlanStep] {
        let control = handoffPlanControl(for: plan.id)
        let activeChatIDs = Set(activeChats.filter { !$0.isScheduledRecord }.map(\.id))
        return plan.steps.filter { step in
            let status = plan.effectiveStatus(for: step, control: control, activeChatIDs: activeChatIDs)
            return (status == .pending || status == .staged) && projectSupportsVerifyBuild(step.targetProjectID)
        }
    }

    func dismissHandoffPlanStep(planID: String, stepID: String) {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        recordUIAction(elementID: UIElementID.planStepDismiss, action: .dismiss, category: .plan,
                       frictionSignal: .cardDismissed, targetID: "\(planKey):\(stepKey)")
        cancelHandoffPlanCountdown(planID: planKey, stepID: stepKey)
        let detID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: stepKey)
        HandoffProposalInbox.remove(detID, directory: handoffProposalDirectory)
        mutateHandoffPlanControl(for: planKey) { control in
            control.dismissedStepIDs.insert(stepKey)
            if control.autoAdvanceEnabled && control.pausedReason == nil {
                control.pausedReason = .stepDismissed
            }
        }
        persist()
        refreshHandoffProposals()
    }

    @discardableResult
    func restoreHandoffPlanStep(planID: String, stepID: String, sourceChatID: String? = nil) -> Bool {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        guard let plan = handoffPlan(id: planKey) ?? HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              let index = plan.stepIndex(id: stepKey) else { return false }
        let step = plan.steps[index]
        let control = handoffPlanControl(for: planKey)
        guard !control.isWithdrawn,
              control.stepLaunchStates[stepKey] == nil,
              !state.chats.contains(where: { $0.handoffPlanRef == HandoffPlanRef(planID: planKey, stepID: stepKey) }) else {
            return false
        }
        let activeChats = Dictionary(uniqueKeysWithValues: activeChats.filter { !$0.isScheduledRecord }.map { ($0.id, $0) })
        let hostChatID = (sourceChatID.flatMap { activeChats[$0] != nil ? $0 : nil })
            ?? preferredStagingChatID(for: plan, beforeIndex: index, activeChats: activeChats)
        guard let hostChatID else { return false }

        acceptedCoordinatorProposals.insert(planKey)
        mutateHandoffPlanControl(for: planKey) { $0.dismissedStepIDs.remove(stepKey) }
        persist()

        let proposal = HandoffProposal(
            id: HandoffPlan.deterministicProposalID(planID: planKey, stepID: stepKey),
            sourceChatID: hostChatID,
            targetProjectID: step.targetProjectID,
            targetProjectName: step.targetProjectName,
            title: String(step.title.prefix(HandoffProposal.maximumTitleLength)),
            prompt: step.prompt,
            useWorktree: step.useWorktree,
            createdAt: Date(),
            planID: planKey,
            stepID: stepKey,
            stepPosition: index + 1,
            totalSteps: plan.steps.count,
            model: step.model,
            effort: step.effort
        )
        do {
            try HandoffProposalInbox.write(proposal, directory: handoffProposalDirectory)
            refreshHandoffProposals()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func cancelHandoffPlan(_ planID: String) {
        let planKey = planID.lowercased()
        cancelHandoffPlanCountdown(planID: planKey)
        mutateHandoffPlanControl(for: planKey) { control in
            control.leaveQueue()
            control.cancelledAt = Date()
            control.autoAdvanceEnabled = false
            control.pausedReason = .planCancelled
        }
        withdrawHandoffPlanProposals(planKey)
        persist()
        refreshHandoffProposals()
        reconcileCoordinatorDigests()
        refreshDockBadge()
        planQueue.reconcile()
        Task { [weak self] in await self?.releasePlanWarmSlot(ifEnded: planKey) }
    }

    /// Removes the plan's cards that were not launched.
    private func withdrawHandoffPlanProposals(_ planKey: String) {
        for proposal in handoffProposals where proposal.planID?.lowercased() == planKey {
            HandoffProposalInbox.remove(proposal.id, directory: handoffProposalDirectory)
        }
        for step in handoffPlan(id: planKey)?.steps ?? [] {
            let detID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: step.id)
            HandoffProposalInbox.remove(detID, directory: handoffProposalDirectory)
        }
    }

    /// False for a finished or closed plan, and while a step works or waits for the user.
    func canCloseHandoffPlan(_ planID: String) -> Bool {
        let planKey = planID.lowercased()
        return overviewUnfinishedPlans().first { $0.id.lowercased() == planKey }?.canClose == true
    }

    /// Hides an unfinished plan and withdraws its cards; its file, chats and history stay. `restoreHandoffPlan` undoes it.
    @discardableResult
    func closeHandoffPlan(_ planID: String) -> Bool { !closeHandoffPlans([planID]).isEmpty }

    /// Closes the plans that can still be closed and returns their IDs; each one is checked again here.
    @discardableResult
    func closeHandoffPlans(_ planIDs: [String]) -> [String] {
        let wanted = Set(planIDs.map { $0.lowercased() })
        let closable = overviewUnfinishedPlans().filter { $0.canClose && wanted.contains($0.id.lowercased()) }.map { $0.id.lowercased() }
        guard !closable.isEmpty else { return [] }
        for planKey in closable {
            cancelHandoffPlanCountdown(planID: planKey)
            mutateHandoffPlanControl(for: planKey) { control in
                control.leaveQueue()
                control.closedAt = Date()
                control.autoAdvanceEnabled = false
                control.pausedReason = nil
            }
            withdrawHandoffPlanProposals(planKey)
        }
        persist()
        refreshHandoffProposals()
        logHandoffPlanStates()
        mobileRemote.requestPublication(immediate: true)
        refreshDockBadge()
        planQueue.reconcile()
        Task { [weak self] in for planKey in closable { await self?.releasePlanWarmSlot(ifEnded: planKey) } }
        return closable
    }

    /// Closes each plan that an agent replaced since the last refresh; `restoreHandoffPlan` undoes it like any other closing.
    private func closeReplacedHandoffPlans(_ plans: [HandoffPlan]) {
        var closed: [String] = []
        for plan in plans {
            let planKey = plan.id.lowercased()
            guard let replacedAt = plan.unhandledReplacement(control: handoffPlanControl(for: planKey)) else { continue }
            cancelHandoffPlanCountdown(planID: planKey)
            mutateHandoffPlanControl(for: planKey) { control in
                control.leaveQueue()
                control.closedAt = control.closedAt ?? replacedAt
                control.replacedAt = replacedAt
                control.autoAdvanceEnabled = false
                control.pausedReason = nil
            }
            withdrawHandoffPlanProposals(planKey)
            closed.append(planKey)
        }
        guard !closed.isEmpty else { return }
        persist()
        refreshHandoffProposals()
        mobileRemote.requestPublication(immediate: true)
        refreshDockBadge()
        planQueue.reconcile()
        Task { [weak self] in for planKey in closed { await self?.releasePlanWarmSlot(ifEnded: planKey) } }
    }

    /// Returns a closed plan and its staged card. Auto-advance stays off until the user approves the steps again.
    @discardableResult
    func restoreHandoffPlan(_ planID: String) -> Bool {
        let planKey = planID.lowercased()
        guard handoffPlanControl(for: planKey).closedAt != nil else { return false }
        acceptedCoordinatorProposals.insert(planKey)
        mutateHandoffPlanControl(for: planKey) { $0.closedAt = nil }
        persist()
        reconcileHandoffPlanProposals(plans: handoffPlans)
        logHandoffPlanStates()
        mobileRemote.requestPublication(immediate: true)
        planQueue.reconcile()
        return true
    }

    /// Logs each plan whose state changed since the last call, so the app log shows which plans are active, old or closed.
    private func logHandoffPlanStates() {
        // A completed plan costs a whole Overview card, and only its plan or control changes its line.
        let controls = state.handoffPlanControls
        let completed: [String]
        if let known = proposalsStore.loggedCompletedPlans, known.plans == handoffPlans, known.controls == controls {
            completed = known.lines
        } else {
            completed = completedHandoffPlanLogLines()
            proposalsStore.loggedCompletedPlans = (handoffPlans, controls, completed)
        }
        let lines = handoffPlanLogLines(completed: completed)
        for line in lines where !proposalsStore.loggedHandoffPlanLines.contains(line) { AppLog.ui.notice("\(line, privacy: .public)") }
        proposalsStore.loggedHandoffPlanLines = Set(lines)
    }

    /// Manual fallback: marks `currentStepID` completed in `SavedState.handoffPlanControls.manualStepCompletions`
    /// (without mutating `plan.json`) and stages the deterministic card for the next pending step.
    /// Works both from the step chat and from the creator chat even when the step chat is archived or deleted.
    @discardableResult
    func stageNextHandoffPlanStep(planID: String, currentStepID: String, summary: String? = nil, sourceChatID: String? = nil) -> HandoffProposal? {
        let planKey = planID.lowercased()
        let stepKey = currentStepID.lowercased()
        guard let plan = handoffPlan(id: planKey) ?? HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              plan.step(id: stepKey) != nil else { return nil }
        let existingControl = handoffPlanControl(for: planKey)
        guard !existingControl.isWithdrawn else { return nil }

        mutateHandoffPlanControl(for: planKey) { control in
            if control.manualStepCompletions[stepKey] == nil {
                control.manualStepCompletions[stepKey] = HandoffPlanManualCompletion(summary: summary, completedAt: Date())
            }
        }
        let updatedControl = handoffPlanControl(for: planKey)
        guard let nextStep = plan.nextPendingStep(after: stepKey, control: updatedControl),
              let nextIndex = plan.stepIndex(id: nextStep.id) else {
            mutateHandoffPlanControl(for: planKey) {
                $0.finishedAt = $0.finishedAt ?? Date()
                $0.leaveQueue()
            }
            persist()
            refreshHandoffProposals()
            reconcileCoordinatorDigests()
            Task { [weak self] in
                _ = await self?.autoArchiveCompletedPlanChats(planID: planKey)
                await self?.releasePlanWarmSlot(ifEnded: planKey)
            }
            return nil
        }
        let nextKey = nextStep.id.lowercased()
        guard updatedControl.stepLaunchStates[nextKey] == nil,
              !state.chats.contains(where: { $0.handoffPlanRef == HandoffPlanRef(planID: planKey, stepID: nextKey) }) else {
            persist()
            refreshHandoffProposals()
            return nil
        }
        let activeChats = Dictionary(uniqueKeysWithValues: activeChats.filter { !$0.isScheduledRecord }.map { ($0.id, $0) })
        let hostChatID = (sourceChatID.flatMap { activeChats[$0] != nil ? $0 : nil })
            ?? (activeChats[plan.sourceChatID] != nil ? plan.sourceChatID : nil)
            ?? preferredStagingChatID(for: plan, beforeIndex: nextIndex, activeChats: activeChats)
        guard let hostChatID else {
            persist()
            return nil
        }
        mutateHandoffPlanControl(for: planKey) { $0.dismissedStepIDs.remove(nextKey) }
        persist()

        let proposal = HandoffProposal(
            id: HandoffPlan.deterministicProposalID(planID: planKey, stepID: nextKey),
            sourceChatID: hostChatID,
            targetProjectID: nextStep.targetProjectID,
            targetProjectName: nextStep.targetProjectName,
            title: String(nextStep.title.prefix(HandoffProposal.maximumTitleLength)),
            prompt: nextStep.prompt,
            useWorktree: nextStep.useWorktree,
            createdAt: Date(),
            planID: planKey,
            stepID: nextKey,
            stepPosition: nextIndex + 1,
            totalSteps: plan.steps.count,
            model: nextStep.model,
            effort: nextStep.effort
        )
        do {
            try HandoffProposalInbox.write(proposal, directory: handoffProposalDirectory)
            refreshHandoffProposals()
            return proposal
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Edits a `pending` step in `plan.json` under the shared `flock` (`<planID>.lock`).
    /// When `autoAdvance` is enabled, pauses it with `.planModified` so the user re-confirms updated digests.
    @discardableResult
    func editPendingHandoffPlanStep(
        planID: String,
        stepID: String,
        title: String,
        prompt: String,
        acceptanceCriteria: String?,
        targetProjectID: UUID,
        useWorktree: Bool
    ) -> Bool {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        guard let plan = handoffPlan(id: planKey) ?? HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              let step = plan.step(id: stepKey) else { return false }
        let control = handoffPlanControl(for: planKey)
        let activeChatIDs = Set(activeChats.filter { !$0.isScheduledRecord }.map(\.id))
        guard !control.isWithdrawn,
              plan.effectiveStatus(for: step, control: control, activeChatIDs: activeChatIDs) == .pending,
              let targetProject = state.projects.first(where: { $0.id == targetProjectID && !$0.isRemoved }) else {
            return false
        }
        do {
            let updated = try HandoffPlanStore.updatePendingStepLocked(
                planID: planKey,
                stepID: stepKey,
                title: title,
                prompt: prompt,
                acceptanceCriteria: acceptanceCriteria,
                targetProjectID: targetProject.id,
                targetProjectName: targetProject.name,
                useWorktree: useWorktree,
                directory: handoffPlansDirectory
            )
            replaceHandoffPlan(updated)
            if control.autoAdvanceEnabled {
                cancelHandoffPlanCountdown(planID: planKey)
                mutateHandoffPlanControl(for: planKey) { current in
                    current.pausedReason = .planModified
                    current.approvedSteps.removeValue(forKey: stepKey)
                }
                persist()
            }
            return true
        } catch {
            self.error = L10n.text(
                "Не удалось сохранить изменения шага плана.",
                "Could not save changes to the plan step."
            )
            return false
        }
    }

    /// Shows a plan that was just written without reading all plans again.
    func replaceHandoffPlan(_ plan: HandoffPlan) {
        if let index = handoffPlans.firstIndex(where: { $0.id.lowercased() == plan.id.lowercased() }) { handoffPlans[index] = plan } else { refreshHandoffPlans() }
    }

    /// Sets how the plan delivers its work in `plan.json` under the shared `flock`. The policy is part of the approved plan, so a
    /// change pauses auto-advance with `.planModified`. False when nothing was saved or the plan cannot use one branch.
    @discardableResult
    func setHandoffPlanDeliveryPolicy(planID: String, policy: HandoffPlanDeliveryPolicy) -> Bool {
        let planKey = planID.lowercased(), control = handoffPlanControl(for: planKey)
        guard var plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              !control.isWithdrawn, !plan.isFinished(control: control) else { return false }
        let digest = HandoffPlanAutoAdvance.planImmutableDigest(for: plan)
        plan.deliveryPolicy = policy
        guard plan.effectiveDeliveryPolicy == policy else { return false }
        do {
            let updated = try HandoffPlanStore.updateDeliveryPolicyLocked(planID: planKey, policy: policy, directory: handoffPlansDirectory)
            replaceHandoffPlan(updated)
            if control.autoAdvanceEnabled, HandoffPlanAutoAdvance.planImmutableDigest(for: updated) != digest {
                pauseHandoffPlanAutoAdvance(planID: planKey, reason: .planModified)
            }
            mobileRemote.requestPublication(immediate: true)
            return true
        } catch {
            self.error = L10n.text("Не удалось сохранить способ доставки плана.", "Could not save how the plan delivers its work.")
            return false
        }
    }

    /// Marks or unmarks a `pending` step as skipped in `SavedState.handoffPlanControls.skippedStepIDs`.
    /// When `autoAdvance` is enabled, pauses it with `.planModified` so the user re-confirms remaining steps.
    @discardableResult
    func setHandoffPlanStepSkipped(planID: String, stepID: String, skipped: Bool) -> Bool {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        guard let plan = handoffPlan(id: planKey) ?? HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              let step = plan.step(id: stepKey) else { return false }
        let control = handoffPlanControl(for: planKey)
        guard !control.isWithdrawn else { return false }
        let activeChatIDs = Set(activeChats.filter { !$0.isScheduledRecord }.map(\.id))
        let status = plan.effectiveStatus(for: step, control: control, activeChatIDs: activeChatIDs)
        if skipped {
            guard status == .pending else { return false }
        } else {
            guard status == .skipped else { return false }
        }
        mutateHandoffPlanControl(for: planKey) { current in
            if skipped {
                current.skippedStepIDs.insert(stepKey)
                current.approvedSteps.removeValue(forKey: stepKey)
            } else {
                current.skippedStepIDs.remove(stepKey)
                current.skippedStepIDs.remove(step.id)
            }
            if current.autoAdvanceEnabled {
                current.pausedReason = .planModified
            }
        }
        if control.autoAdvanceEnabled {
            cancelHandoffPlanCountdown(planID: planKey)
        }
        let isFinished = skipped && plan.isFinished(control: handoffPlanControl(for: planKey))
        if isFinished { mutateHandoffPlanControl(for: planKey) { $0.leaveQueue() } }
        persist()
        refreshHandoffPlans()
        if isFinished {
            Task { [weak self] in
                _ = await self?.autoArchiveCompletedPlanChats(planID: planKey)
                await self?.releasePlanWarmSlot(ifEnded: planKey)
            }
        }
        return true
    }

    /// UI recovery for `.uncertain` step when no chat was recorded: clears `.uncertain -> nil` and restages the step card.
    @discardableResult
    func resetAndRestageUncertainHandoffPlanStep(planID: String, stepID: String, sourceChatID: String? = nil) -> Bool {
        let planKey = planID.lowercased()
        let stepKey = stepID.lowercased()
        let control = handoffPlanControl(for: planKey)
        guard !control.isWithdrawn,
              control.stepLaunchStates[stepKey] == .uncertain,
              control.stepChatIDs[stepKey] == nil,
              !state.chats.contains(where: { $0.handoffPlanRef == HandoffPlanRef(planID: planKey, stepID: stepKey) }) else {
            return false
        }
        mutateHandoffPlanControl(for: planKey) {
            $0.stepLaunchStates.removeValue(forKey: stepKey)
            $0.dismissedStepIDs.remove(stepKey)
        }
        persist()
        return restoreHandoffPlanStep(planID: planKey, stepID: stepKey, sourceChatID: sourceChatID)
    }

    /// 30-day retention sweep: removes expired completed/cancelled plan files under `flock`, then prunes `SavedState`.
    func sweepExpiredHandoffPlans(now: Date = Date()) async {
        let controls = state.handoffPlanControls ?? [:]
        let chats = state.chats
        let directory = handoffPlansDirectory
        let removed = await Task.detached(priority: .utility) {
            HandoffPlanStore.sweepExpiredPlans(controls: controls, activeChats: chats, now: now, directory: directory)
        }.value
        guard !removed.isEmpty else { return }
        if var current = state.handoffPlanControls {
            for id in removed {
                current.removeValue(forKey: id)
            }
            state.handoffPlanControls = current
            persist()
        }
        await refreshHandoffPlansAsync()
    }

    /// Resolves the previous completed step's worktree branch (if it targeted the same project) and checks
    /// whether its commits are already merged into the target project's `HEAD`. Steps on the plan's branch need no merge between them.
    func previousWorktreeInfoForPlanStep(
        plan: HandoffPlan,
        stepID: String,
        targetProject: Project
    ) async -> (branch: String?, commitRef: String?, unmergedIntoHead: Bool, awaitsRelease: Bool) {
        guard let index = plan.stepIndex(id: stepID), index > 0 else { return (nil, nil, false, false) }
        let control = handoffPlanControl(for: plan.id)
        for prevIndex in stride(from: index - 1, through: 0, by: -1) {
            let prev = plan.steps[prevIndex]
            let prevKey = prev.id.lowercased()
            let completed = prev.status == .completed || control.manualStepCompletions[prevKey] != nil
            guard completed else { continue }
            guard prev.targetProjectID == targetProject.id else { return (nil, nil, false, false) }
            let prevChatID = control.stepChatIDs[prevKey] ?? prev.completedByChatID
            let prevChat = prevChatID.flatMap { id in chat(id) }
            let branch = prevChat?.worktree?.branch
            let ref = prev.commitSHA ?? branch
            guard let branch, !branch.isEmpty else { return (nil, prev.commitSHA, false, false) }
            let engine = worktrees
            let projectPath = targetProject.path
            let checkRef = ref ?? branch
            let isMerged = await Task.detached(priority: .utility) {
                await engine.isAncestor(checkRef, of: "HEAD", in: projectPath)
            }.value
            guard isMerged == false, !usesPlanBranch(plan) else { return (branch, checkRef, false, false) }
            // The release pool publishes a commit under another hash.
            let delivery = await batchPoolDelivery(of: checkRef, projectID: targetProject.id, path: projectPath)
            return (branch, checkRef, delivery != .shipped, delivery == .waiting)
        }
        return (nil, nil, false, false)
    }

    // MARK: - Opt-in Auto-Advance, Countdown & Resume State Machine (Stage 1b)

    static let handoffPlanCountdownNoticePrefix = "handoff-plan-countdown:"
    static func handoffPlanCountdownNoticeID(planID: String, stepID: String) -> String {
        handoffPlanCountdownNoticePrefix + planID.lowercased() + ":" + stepID.lowercased()
    }

    /// Strict idle check for auto-advance: covers active turns, coding workers, in-flight delivery, background tasks/sub-agents, and queued messages.
    func isChatIdleForAutoAdvance(_ threadID: String) -> Bool {
        !isBusy(threadID: threadID)
            && !isCodingWorkerActive(chatID: threadID)
            && runs[threadID]?.sending != true
            && !backgroundWorkChatIDs.contains(threadID)
            && !queuedMessages.contains(where: { $0.threadID == threadID })
    }

    /// Resolves the effective `AgentRole` for a chat (explicit chat role or its project's default role).
    func effectiveRole(for chat: Chat) -> AgentRole {
        if let roleID = chat.roleID, let explicit = roleCatalog.role(roleID) {
            return explicit
        }
        if let project = project(chat.projectID) {
            return project.chatRole(roleCatalog)
        }
        return roleCatalog.role(AgentRoleID.developer) ?? AgentRoleCatalog.presets[0]
    }

    func handoffPlanCountdown(forProposalID proposalID: String) -> HandoffPlanAutoAdvanceCountdown? {
        handoffPlanCountdowns.values.first { $0.proposalID == proposalID }
    }

    func handoffPlanCountdown(forChatID chatID: String) -> HandoffPlanAutoAdvanceCountdown? {
        handoffPlanCountdowns.values.first { $0.sourceChatID == chatID || $0.creatorChatID == chatID }
    }

    /// Steps of `plan` that have not been completed or skipped yet (shown in the read-only review sheet before enabling auto-advance).
    func remainingStepsForAutoAdvanceReview(plan: HandoffPlan) -> [HandoffPlanStep] {
        let control = handoffPlanControl(for: plan.id)
        return plan.steps.filter { step in
            let key = step.id.lowercased()
            let completed = step.status == .completed
                || control.manualStepCompletions[key] != nil
                || control.manualStepCompletions[step.id] != nil
            let skipped = control.skippedStepIDs.contains(key) || control.skippedStepIDs.contains(step.id)
            return !completed && !skipped
        }
    }

    /// Checks whether enabling auto-advance on `plan` is blocked by an `Operator` role (in the current chat or any remaining step).
    func operatorBlockerForAutoAdvance(plan: HandoffPlan, currentChatID: String?) -> Bool {
        if let currentChatID,
           let currentChat = chat(currentChatID) {
            let role = effectiveRole(for: currentChat)
            if role.id == AgentRoleID.fullOperator || role.profile.effective.isUnrestricted {
                return true
            }
        }
        for step in remainingStepsForAutoAdvanceReview(plan: plan) {
            guard let project = state.projects.first(where: { $0.id == step.targetProjectID && !$0.isRemoved }) else { continue }
            let role = project.chatRole(roleCatalog)
            if role.id == AgentRoleID.fullOperator || role.profile.effective.isUnrestricted {
                return true
            }
        }
        return false
    }

    /// Enables opt-in `autoAdvance` after the user reviews all remaining steps on macOS or Web.
    /// Does not start an immediate countdown for an already-staged card; takes effect on the next step transition.
    @discardableResult
    func enableHandoffPlanAutoAdvance(
        planID: String,
        agent: AgentConnectionID,
        model: String?,
        effort: String?,
        roleAddOns: [String]? = nil,
        stepSelections: [String: HandoffPlanStepSelectionInput] = [:],
        openChat: Bool,
        currentChatID: String? = nil,
        reportUIError: Bool = true,
        coordinatorManaged: Bool = false,
        noSecretsStepIDs: Set<String> = []
    ) -> HandoffPlanPauseReason? {
        let planKey = planID.lowercased()
        guard let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory)
                ?? handoffPlan(id: planKey) else {
            return .targetUnavailable
        }
        let existingControl = handoffPlanControl(for: planKey)
        guard !existingControl.isWithdrawn else { return .planCancelled }
        if operatorBlockerForAutoAdvance(plan: plan, currentChatID: currentChatID) {
            if reportUIError {
                self.error = HandoffPlanPauseReason.operatorRoleNotAutoLaunched.localizedDescription()
            }
            return .operatorRoleNotAutoLaunched
        }
        let remaining = remainingStepsForAutoAdvanceReview(plan: plan)
        var approved: [String: HandoffPlanApprovedStep] = [:]
        var updatedOverrides = existingControl.stepOverrides
        let normalizedPlanAddOns = HandoffPlanAutoAdvance.normalizedRoleAddOns(roleAddOns)
        for step in remaining {
            let stepKey = step.id.lowercased()
            guard let targetProject = state.projects.first(where: { $0.id == step.targetProjectID && !$0.isRemoved }) else {
                if reportUIError {
                    self.error = HandoffPlanPauseReason.targetUnavailable.localizedDescription()
                }
                return .targetUnavailable
            }
            let narrowed = noSecretsStepIDs.contains(stepKey)
            let effectiveRole = handoffStepRole(narrowed ? AgentRoleID.autonomyNoSecrets : nil, in: targetProject, roleAddOns: narrowed ? [] : nil)
            if effectiveRole.isUnrestricted {
                if reportUIError {
                    self.error = HandoffPlanPauseReason.operatorRoleNotAutoLaunched.localizedDescription()
                }
                return .operatorRoleNotAutoLaunched
            }
            let perStep = stepSelections[stepKey] ?? stepSelections[step.id]
            // Without a choice for this step or the whole plan, the step keeps the model named in the plan.
            var suggested: ResolvedHandoffStepConfig?
            if perStep == nil, model == nil, effort == nil, step.model != nil || step.effort != nil {
                var unapproved = existingControl
                unapproved.approvedSteps = [:]
                suggested = resolvedHandoffStepConfig(for: step, control: unapproved, fallbackAgent: agent, allowsConnectOnLaunch: true)
            }
            if let issue = suggested?.issue {
                if reportUIError { self.error = issue.localizedDescription }
                return .targetUnavailable
            }
            let stepAgent = perStep?.agent ?? suggested?.agent ?? agent
            let stepModel = perStep != nil ? perStep?.model : suggested?.model ?? model
            let stepEffort = perStep != nil ? perStep?.effort : suggested?.effort ?? effort
            let stepAddOns = perStep != nil
                ? HandoffPlanAutoAdvance.normalizedRoleAddOns(perStep?.roleAddOns)
                : normalizedPlanAddOns
            let supportsVerifyBuild = ChatDirectory.supportsVerifyBuild(projectPath: targetProject.path)
            let resolvedExisting = resolvedHandoffStepConfig(for: step, control: existingControl, fallbackAgent: stepAgent)
            let stepSkipVerifyBuild: Bool = supportsVerifyBuild && (perStep?.skipVerifyBuild ?? resolvedExisting.skipVerifyBuild)
            switch validateHandoffModelSelection(agent: stepAgent, model: stepModel, effort: stepEffort, project: targetProject.id,
                                                 acceptsKnownSessionModels: true) {
            case .valid(let validModel, let validEffort):
                approved[stepKey] = HandoffPlanAutoAdvance.approvedStep(
                    for: step,
                    agent: stepAgent,
                    roleID: narrowed ? effectiveRole.role.id : nil,
                    effectiveRoleID: effectiveRole.role.id,
                    model: validModel,
                    effort: validEffort,
                    roleAddOns: narrowed ? [] : stepAddOns,
                    skipVerifyBuild: stepSkipVerifyBuild ? true : nil,
                    roleProfileDigest: effectiveRole.profileDigest,
                    baseRoleID: effectiveRole.baseRoleID
                )
                if perStep != nil || stepAddOns != nil || stepSkipVerifyBuild {
                    updatedOverrides[stepKey] = HandoffPlanStepOverride(
                        agent: stepAgent,
                        hasModelOverride: true,
                        model: validModel,
                        hasEffortOverride: true,
                        effort: validEffort,
                        roleAddOns: stepAddOns,
                        skipVerifyBuild: supportsVerifyBuild ? (perStep?.skipVerifyBuild ?? (stepSkipVerifyBuild ? true : nil)) : nil
                    )
                }
            case .deferredToSession:
                if reportUIError {
                    self.error = HandoffModelSelectionFailure.modelsNotLoaded(agentName: agentName(stepAgent)).localizedDescription
                }
                return .targetUnavailable
            case .invalid(let failure):
                if reportUIError {
                    self.error = failure.localizedDescription
                }
                return .targetUnavailable
            }
        }
        let planDigest = HandoffPlanAutoAdvance.planImmutableDigest(for: plan)
        mutateHandoffPlanControl(for: planKey) { control in
            // A new approval is not a place in the queue; the coordinator puts the plan back when it renews one.
            control.leaveQueue()
            control.autoAdvanceEnabled = true
            control.coordinatorManagedAutoAdvance = coordinatorManaged ? true : nil
            if !coordinatorManaged { control.userPriority = true }
            control.autoAdvanceOpenChat = openChat
            control.planImmutableDigest = planDigest
            control.approvedSteps = approved
            control.stepOverrides = updatedOverrides
            control.pausedReason = nil
        }
        persist()
        mobileRemote.requestPublication(immediate: true)
        // The user looked at the steps, so the app may try each of them again.
        if !coordinatorManaged { Task { [ledger = autonomyIntake.ledger] in try? await ledger.clearLaunchAttempts(planID: planKey) } }
        return nil
    }

    func disableHandoffPlanAutoAdvance(planID: String) {
        let planKey = planID.lowercased()
        cancelHandoffPlanCountdown(planID: planKey)
        mutateHandoffPlanControl(for: planKey) { control in
            control.leaveQueue()
            control.autoAdvanceEnabled = false
            control.coordinatorManagedAutoAdvance = nil
            // Turning auto-advance off and on again must not lift this stop; the user's launch or approval does.
            if control.pausedReason != .narrowAccessBlocked { control.pausedReason = nil }
        }
        persist()
        refreshDockBadge()
        planQueue.reconcile()
    }

    /// `detail` says what exactly is unavailable, refused or awaited; kept only for reasons with `keepsDetail`. A pause by a person
    /// also takes the plan out of the queue, and any pause but a wait for quota or a slot ends such a wait. `resumeAfter` is when
    /// the quota comes back, if known.
    func pauseHandoffPlanAutoAdvance(planID: String, reason: HandoffPlanPauseReason, detail: String? = nil, resumeAfter: Date? = nil) {
        let planKey = planID.lowercased()
        cancelHandoffPlanCountdown(planID: planKey)
        mutateHandoffPlanControl(for: planKey) { control in
            if reason == .userPaused || reason == .coordinatorPaused { control.leaveQueue() }
            control.pausedReason = reason
            control.awaitingBatchPublishSince = reason == .awaitingBatchPublish ? control.awaitingBatchPublishSince ?? coordinatorAutomation.clock() : nil
            control.pausedDetail = reason.keepsDetail ? detail : nil
            if reason.isAutoResumableByQueue {
                let now = coordinatorAutomation.clock()
                control.transientWaitSince = control.transientWaitSince ?? now
                control.resumeAfter = reason == .queuedQuotaWait ? resumeAfter ?? now.addingTimeInterval(AutonomyLaunchGate.quotaRetry) : nil
                if reason != .queuedQuotaWait { control.quotaUnknownSince = nil }
            } else {
                control.clearTransientWait()
            }
        }
        persist()
        if !reason.isAutoResumableByQueue {
            refreshDockBadge()
            planQueue.reconcile()
            if reason == .userPaused || reason == .coordinatorPaused { mobileRemote.requestPublication(immediate: true) }
        }
    }

    /// Resumes a transiently paused plan after verifying that the plan and remaining step digests have not drifted.
    /// Returns `false` if re-approval is required (or if digests drifted, in which case `pausedReason` transitions to `.planModified`/`.roleChanged`).
    /// A queued plan returns to its place in the queue and never starts here. `afterWait` is the queue's own resume, which keeps
    /// the start of the wait and continues the plan itself.
    @discardableResult
    func resumeHandoffPlanAutoAdvance(planID: String, afterWait: Bool = false) -> Bool {
        let planKey = planID.lowercased()
        let control = handoffPlanControl(for: planKey)
        guard control.autoAdvanceEnabled,
              !control.isWithdrawn,
              let reason = control.pausedReason,
              reason.isTransient else {
            return false
        }
        // Without its mandate the plan would only pause again; the user can confirm the steps as their own.
        let isQueued = control.queueState == .waiting
        if control.coordinatorManagedAutoAdvance == true, !state.coordinatorMayLaunch {
            guard !isQueued else { return false }
            pauseHandoffPlanAutoAdvance(planID: planKey, reason: .coordinatorGuardrailBlocked)
            return false
        }
        guard let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory) else {
            pauseHandoffPlanAutoAdvance(planID: planKey, reason: .planModified)
            return false
        }
        if let drift = approvedHandoffPlanDrift(plan: plan, control: control) {
            pauseHandoffPlanAutoAdvance(planID: planKey, reason: drift.reason, detail: drift.detail)
            return false
        }
        mutateHandoffPlanControl(for: planKey) {
            $0.pausedReason = isQueued ? .queuedWaiting : nil
            if !afterWait {
                $0.clearTransientWait()
                // The user wants this plan now, beside the work it gave way to.
                if reason == .yieldedToUser { $0.userPriority = true }
            }
            // The user has just confirmed the plan, so its time in the queue starts anew.
            if isQueued, !reason.isAutoResumableByQueue { $0.queuedEligibleSince = nil }
        }
        persist()
        resolveUnexpectedRestartIncidents(planKey: planKey)
        if isQueued { planQueue.reconcile() } else if reason.isAutoResumableByQueue, !afterWait { Task { await continueHandoffPlanAfterWait(planKey) } }
        return true
    }

    /// Checks whether the plan or any remaining approved step (or its role/target project) drifted since approval.
    func approvedHandoffPlanDrift(plan: HandoffPlan, control: HandoffPlanControl) -> (reason: HandoffPlanPauseReason, detail: String?)? {
        guard control.planImmutableDigest == HandoffPlanAutoAdvance.planImmutableDigest(for: plan) else {
            return (.planModified, nil)
        }
        for step in remainingStepsForAutoAdvanceReview(plan: plan) {
            let stepKey = step.id.lowercased()
            guard let approved = control.approvedSteps[stepKey] ?? control.approvedSteps[step.id] else {
                return (.planModified, nil)
            }
            guard let project = state.projects.first(where: { $0.id == step.targetProjectID && !$0.isRemoved }) else {
                return (.targetUnavailable, Self.handoffTargetProjectMissing(step.targetProjectName))
            }
            let effectiveRole = handoffStepRole(approved.roleID, in: project, roleAddOns: approved.roleAddOns)
            if effectiveRole.isUnrestricted {
                return (.operatorRoleNotAutoLaunched, nil)
            }
            if effectiveRole.drifted(from: approved) {
                return (.roleChanged, nil)
            }
            let expectedDigest = HandoffPlanAutoAdvance.stepDigest(
                for: step,
                agent: approved.agent,
                roleID: approved.roleID,
                effectiveRoleID: effectiveRole.role.id,
                model: approved.model,
                effort: approved.effort,
                roleAddOns: approved.roleAddOns,
                skipVerifyBuild: approved.skipVerifyBuild,
                routingMode: approved.routingMode,
                baseRoleID: effectiveRole.baseRoleID,
                allowedRoutes: approved.allowedRoutes
            )
            guard approved.digest == expectedDigest else {
                return (.planModified, nil)
            }
        }
        return nil
    }

    /// The step before the pause has already ended, so no later turn would start the next one.
    func continueHandoffPlanAfterWait(_ planID: String) async {
        let planKey = planID.lowercased()
        guard let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              let next = remainingStepsForAutoAdvanceReview(plan: plan).first, let index = plan.stepIndex(id: next.id),
              let previous = plan.steps[..<index].last(where: { stepChat($0, of: plan)?.handoffPlanRef?.planID.lowercased() == planKey }),
              let chat = stepChat(previous, of: plan) else { return }
        mutateHandoffPlanControl(for: planKey) { $0.evaluatedAutoAdvanceStepIDs.remove(next.id.lowercased()) }
        await evaluateHandoffPlanAutoAdvanceAfterTurn(threadID: chat.id, status: chat.lastTurnOutcome ?? .completed, hasError: chat.lastTurnFailed == true, wasStopped: false)
    }

    private struct StalledAutoAdvanceCandidate {
        let planKey: String
        let previousStep: HandoffPlanStep
        let nextStep: HandoffPlanStep
        let chat: Chat
    }

    /// Identifies an active `autoAdvance` plan whose previous step already completed and staged the next unlaunched step,
    /// while the step chat is now idle without an active countdown (e.g. missed turn-end event or server disconnect/restart).
    private func stalledAutoAdvanceCandidate(for plan: HandoffPlan, allowCoordinatorManaged: Bool = true) -> StalledAutoAdvanceCandidate? {
        guard !shuttingDown, !restartRequested, restartWaitingChatIDs.isEmpty,
              !autonomyDeployment.isDrainingForAutonomousRestart else { return nil }
        let planKey = plan.id.lowercased()
        let control = handoffPlanControl(for: planKey)
        guard control.autoAdvanceEnabled,
              control.pausedReason == nil,
              !control.isWithdrawn,
              control.finishedAt == nil,
              control.queueState == nil,
              handoffPlanCountdowns[planKey] == nil,
              pendingPlannedRestartAutoAdvancePlans[planKey] == nil,
              !handoffPlanCountdownStore.recoveringAutoAdvancePlanIDs.contains(planKey) else {
            return nil
        }
        if !allowCoordinatorManaged, control.coordinatorManagedAutoAdvance == true {
            return nil
        }
        guard let nextStep = remainingStepsForAutoAdvanceReview(plan: plan).first else { return nil }
        let nextKey = nextStep.id.lowercased()
        guard nextStep.status == .staged else { return nil }
        guard !control.dismissedStepIDs.contains(nextKey),
              !control.dismissedStepIDs.contains(nextStep.id),
              !control.evaluatedAutoAdvanceStepIDs.contains(nextKey),
              !control.evaluatedAutoAdvanceStepIDs.contains(nextStep.id),
              control.stepLaunchStates[nextKey] == nil,
              control.stepLaunchStates[nextStep.id] == nil,
              !isStartedStep(nextStep, of: plan) else {
            return nil
        }
        let detID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: nextKey)
        guard handoffProposals.contains(where: { $0.id == detID }) else { return nil }
        guard let nextIndex = plan.stepIndex(id: nextStep.id), nextIndex > 0 else { return nil }
        guard let previous = plan.steps[..<nextIndex].last(where: {
            $0.status == .completed && stepChat($0, of: plan)?.handoffPlanRef?.planID.lowercased() == planKey
        }),
        let chat = stepChat(previous, of: plan) else { return nil }
        guard plan.nextPendingStep(after: previous.id, control: control)?.id.lowercased() == nextKey else { return nil }
        guard isChatIdleForAutoAdvance(chat.id) else { return nil }

        // If the target provider is installed and connects at launch (e.g. a shared engine server
        // mid-restart), defer recovery until it reconnects instead of pausing with `.targetUnavailable`.
        let approved = control.approvedSteps[nextKey] ?? control.approvedSteps[nextStep.id]
        let targetAgent = approved?.agent ?? defaultHandoffAgent(for: nextStep.targetProjectID)
        let agentStateValue = agentState(targetAgent)
        let agentReachable = (agentStateValue.connected && agentStateValue.authenticated)
            || (!traits(targetAgent).contains(.connectsAtLaunch) && client(targetAgent) != nil)
        if agentStateValue.installed && traits(targetAgent).contains(.connectsAtLaunch) && !agentReachable {
            return nil
        }
        return StalledAutoAdvanceCandidate(planKey: planKey, previousStep: previous, nextStep: nextStep, chat: chat)
    }

    func hasRecoverableStalledAutoAdvancePlan(allowCoordinatorManaged: Bool = true) -> Bool {
        handoffPlans.contains { stalledAutoAdvanceCandidate(for: $0, allowCoordinatorManaged: allowCoordinatorManaged) != nil }
    }

    /// Recovers active `autoAdvance` plans whose previous step already completed (`complete_handoff_step`)
    /// and staged the next unlaunched step, but whose live turn-end event was missed or interrupted by a
    /// server disconnect/restart.
    func recoverStalledHandoffPlanAutoAdvance(allowCoordinatorManaged: Bool = true) async {
        let candidates = handoffPlans.compactMap { stalledAutoAdvanceCandidate(for: $0, allowCoordinatorManaged: allowCoordinatorManaged) }
        guard !candidates.isEmpty else { return }
        for candidate in candidates {
            guard let freshPlan = handoffPlan(id: candidate.planKey),
                  let current = stalledAutoAdvanceCandidate(for: freshPlan, allowCoordinatorManaged: allowCoordinatorManaged) else {
                continue
            }
            handoffPlanCountdownStore.recoveringAutoAdvancePlanIDs.insert(current.planKey)
            defer { handoffPlanCountdownStore.recoveringAutoAdvancePlanIDs.remove(current.planKey) }

            let completedAfterLastRecordedTurn = current.previousStep.completedAt.map { $0 > current.chat.updated } ?? false
            let status: AgentExecutionOutcome = completedAfterLastRecordedTurn ? .completed : (current.chat.lastTurnOutcome ?? .completed)
            let hasError = completedAfterLastRecordedTurn ? false : (current.chat.lastTurnFailed == true)
            AppLog.lifecycle.notice(
                "Recovering stalled auto-advance for handoff plan \(current.planKey, privacy: .public) step \(current.nextStep.id.lowercased(), privacy: .public) from idle chat \(current.chat.id, privacy: .public)"
            )
            await evaluateHandoffPlanAutoAdvanceAfterTurn(
                threadID: current.chat.id,
                status: status,
                hasError: hasError,
                wasStopped: false
            )
        }
    }

    /// Re-approves remaining steps after a security-change pause (`planModified`, `proposalMismatch`, `roleChanged`) and resumes `autoAdvance`.
    @discardableResult
    func reapproveAndResumeHandoffPlanAutoAdvance(
        planID: String,
        agent: AgentConnectionID,
        model: String?,
        effort: String?,
        roleAddOns: [String]? = nil,
        stepSelections: [String: HandoffPlanStepSelectionInput] = [:],
        openChat: Bool,
        currentChatID: String? = nil,
        reportUIError: Bool = true
    ) -> HandoffPlanPauseReason? {
        enableHandoffPlanAutoAdvance(
            planID: planID,
            agent: agent,
            model: model,
            effort: effort,
            roleAddOns: roleAddOns,
            stepSelections: stepSelections,
            openChat: openChat,
            currentChatID: currentChatID,
            reportUIError: reportUIError
        )
    }

    static func handoffTargetProjectMissing(_ name: String) -> String {
        L10n.text("Проект «\(name)» не найден.", "Project \"\(name)\" was not found.")
    }

    func handoffRoleUnsupported(_ agent: AgentConnectionID) -> String {
        L10n.text("Выбранная роль не поддерживается агентом \(handoffProviderName(agent)).",
                  "The selected role is not supported by \(handoffProviderName(agent)).")
    }

    /// Post-`finishActiveTurn` hook: sequentially refreshes proposals and plans from disk, then evaluates the pure
    /// `HandoffPlanAutoAdvance.evaluate(input:)` decision table.
    func evaluateHandoffPlanAutoAdvanceAfterTurn(
        threadID: String,
        status: AgentExecutionOutcome,
        hasError: Bool,
        wasStopped: Bool,
        turnID: String? = nil
    ) async {
        // The turn may have ended the plan that a queued one waits for.
        defer { planQueue.reconcile() }
        await refreshHandoffProposalsAsync()
        await refreshHandoffPlansAsync()

        await pausePlanAfterNarrowDenial(chatID: threadID, turnID: turnID)
        guard let chat = chat(threadID),
              let ref = chat.handoffPlanRef else { return }
        let planKey = ref.planID.lowercased()
        await autoArchiveCompletedPlanChats(planID: planKey)
        await releasePlanWarmSlot(ifEnded: planKey)
        let control = handoffPlanControl(for: planKey)
        guard control.autoAdvanceEnabled, control.pausedReason == nil else { return }

        let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory)
            ?? handoffPlan(id: planKey)
        let currentRole = effectiveRole(for: chat)
        let nextStep = plan?.nextPendingStep(after: ref.stepID, control: control)

        var targetProjectExists = false
        var targetAgentAvailable = false
        var targetRoleSupported = false
        var nextEffectiveRoleID: String?
        var nextRoleIsUnrestricted = false
        var nextRoleProfileDigest: String?
        var matchingProposal: HandoffProposal?
        var hasUnmergedWorktreeCommits = false, awaitsRelease = false
        var unavailableDetail: String?

        if let plan, let nextStep {
            let nextKey = nextStep.id.lowercased()
            let detID = HandoffPlan.deterministicProposalID(planID: plan.id, stepID: nextKey)
            matchingProposal = handoffProposals.first { $0.id == detID }

            if let targetProject = state.projects.first(where: { $0.id == nextStep.targetProjectID && !$0.isRemoved }) {
                targetProjectExists = true
                let approved = control.approvedSteps[nextKey] ?? control.approvedSteps[nextStep.id]
                let nextRole = handoffStepRole(approved?.roleID, in: targetProject, roleAddOns: approved?.roleAddOns)
                nextEffectiveRoleID = nextRole.role.id
                nextRoleIsUnrestricted = nextRole.isUnrestricted
                nextRoleProfileDigest = nextRole.profileDigest

                let targetAgent = approved?.agent ?? defaultHandoffAgent(for: targetProject.id)
                let agentStateValue = agentState(targetAgent)
                let agentReachable = (agentStateValue.connected && agentStateValue.authenticated)
                    || (!traits(targetAgent).contains(.connectsAtLaunch) && client(targetAgent) != nil)
                let issue = handoffSelectionIssue(agent: targetAgent, model: approved?.model, effort: approved?.effort,
                                                  project: targetProject.id, allowsConnectOnLaunch: true)
                targetAgentAvailable = agentReachable && issue == nil
                unavailableDetail = issue?.localizedDescription
                if let support = agentStateValue.descriptor?.permissions {
                    targetRoleSupported = support.unmet(nextRole.profile).isEmpty
                } else {
                    targetRoleSupported = true
                }
                if !targetRoleSupported, unavailableDetail == nil { unavailableDetail = handoffRoleUnsupported(targetAgent) }

                if !nextStep.useWorktree {
                    let prevInfo = await previousWorktreeInfoForPlanStep(plan: plan, stepID: nextStep.id, targetProject: targetProject)
                    hasUnmergedWorktreeCommits = prevInfo.unmergedIntoHead
                    awaitsRelease = prevInfo.awaitsRelease
                }
            } else {
                unavailableDetail = Self.handoffTargetProjectMissing(nextStep.targetProjectName)
            }
        }

        let supportsPlanBranch = plan.map(usesPlanBranch) == true
        let prevStepBaseSHA = control.stepBaseSHAs[ref.stepID.lowercased()]
        var planCheckout: GitStatus?
        // Without a recorded start the step did not run on the plan's branch, for example before the policy changed.
        if supportsPlanBranch, prevStepBaseSHA != nil, nextStep != nil, let path = chat.worktree?.path {
            planCheckout = try? await Task.detached(priority: .utility) { try await GitStatus.read(at: path) }.value
        }
        let isPlanWorktreeClean = !supportsPlanBranch || prevStepBaseSHA == nil || planCheckout?.hasChanges == false

        let alreadyLaunched = Set(state.chats.compactMap { candidate -> String? in
            guard candidate.handoffPlanRef?.planID.lowercased() == planKey else { return nil }
            return candidate.handoffPlanRef?.stepID.lowercased()
        })

        guard handoffPlanControl(for: planKey).autoAdvanceEnabled, handoffPlanControl(for: planKey).pausedReason == nil else { return }

        var input = HandoffPlanAutoAdvance.Input(
            plan: plan,
            currentStepID: ref.stepID,
            control: handoffPlanControl(for: planKey),
            turnStatus: status,
            hasError: hasError,
            wasStopped: wasStopped,
            hasLimitResume: chat.limitResume != nil,
            isChatIdleForAutoAdvance: isChatIdleForAutoAdvance(threadID),
            hasPendingApproval: pending.contains { $0.threadID == threadID },
            hasOpenSettingsProposal: settingsProposalsByChat[threadID] != nil,
            isRestartPending: restartRequested || !restartWaitingChatIDs.isEmpty,
            isShuttingDown: shuttingDown,
            alreadyLaunchedStepIDs: alreadyLaunched,
            matchingProposal: matchingProposal,
            currentEffectiveRoleID: currentRole.id,
            currentRoleIsUnrestricted: currentRole.profile.effective.isUnrestricted,
            nextEffectiveRoleID: nextEffectiveRoleID,
            nextRoleIsUnrestricted: nextRoleIsUnrestricted,
            nextRoleProfileDigest: nextRoleProfileDigest,
            targetProjectExists: targetProjectExists,
            targetAgentAvailable: targetAgentAvailable,
            targetRoleSupported: targetRoleSupported,
            hasUnmergedWorktreeCommits: hasUnmergedWorktreeCommits,
            supportsPlanBranch: supportsPlanBranch,
            isPlanWorktreeClean: isPlanWorktreeClean,
            planHeadSHA: planCheckout?.commit,
            prevStepBaseSHA: prevStepBaseSHA,
            currentTurnWaitsForUser: self.chat(threadID)?.currentTurnCheck?.waits == true
        )
        var action = HandoffPlanAutoAdvance.evaluate(input: input)
        // Only for a step that would start now: a refusal of the gate is recorded, and the check may wait for fresh limits.
        if case .startCountdown(_, let nextStep, _) = action, input.control.coordinatorManagedAutoAdvance == true, let plan {
            let block = await coordinatorAutoAdvanceBlock(plan: plan, step: nextStep)
            let latest = handoffPlanControl(for: planKey)
            guard latest.autoAdvanceEnabled, latest.pausedReason == nil else { return }
            input.control = latest
            input.isChatIdleForAutoAdvance = isChatIdleForAutoAdvance(threadID)
            input.isRestartPending = restartRequested || !restartWaitingChatIDs.isEmpty
            input.isShuttingDown = shuttingDown
            input.coordinatorAutoAdvanceBlockedReason = block?.reason
            if let detail = block?.detail { unavailableDetail = detail }
            action = HandoffPlanAutoAdvance.evaluate(input: input)
        }

        switch action {
        case .noop:
            return
        case .pause(let found):
            let reason = found == .unmergedWorktreeCommits && awaitsRelease ? .awaitingBatchPublish : found
            var detail = reason == .stepNotDone ? nil : unavailableDetail
            if reason == .stepNotDone, plan?.step(id: ref.stepID)?.result != .notDone {
                detail = isPlanWorktreeClean
                    ? L10n.text("Предыдущий шаг не добавил ни одного коммита в ветку плана. Проверь его и запусти следующий шаг вручную.",
                                "The previous step added no commit to the plan's branch. Check it and launch the next step manually.")
                    : L10n.text("В рабочей копии плана остались незакоммиченные изменения предыдущего шага.",
                                "The previous step left uncommitted changes in the plan's working copy.")
            }
            pauseHandoffPlanAutoAdvance(planID: planKey, reason: reason, detail: detail)
            if reason == .coordinatorGuardrailBlocked || reason == .coordinatorMandatePaused || reason.isAutoResumableByQueue, let plan, let nextStep {
                recordManagedAdvance(nil, plan: plan, step: nextStep)
            }
        case .startCountdown(let proposal, let nextStep, let config):
            guard let plan, let currentStep = plan.step(id: ref.stepID) else { return }
            startHandoffPlanCountdown(plan: plan, currentStep: currentStep, nextStep: nextStep, proposal: proposal, config: config)
        }
    }

    // MARK: - Steps without the project's secrets

    /// The refusal that shows that a chat without the project's secrets needed one: reading the Keychain with `security`, an
    /// `.env*` file, or a project folder that the role closed. Other paths outside the project (`~/.config`, caches, `/tmp`)
    /// are ordinary probes.
    nonisolated static func narrowAccessDenial(_ decisions: [CapabilityDecision], project: Project, workingDirectory: String) -> CapabilityDecision? {
        /// Links resolved as far as the path exists.
        func canonical(_ path: String) -> String {
            var url = URL(fileURLWithPath: SharedRoots.canonical(path)), missing: [String] = []
            while url.path != "/", !FileManager.default.fileExists(atPath: url.path) {
                missing.insert(url.lastPathComponent, at: 0)
                url.deleteLastPathComponent()
            }
            return missing.reduce(url.resolvingSymlinksInPath()) { $0.appendingPathComponent($1) }.path
        }
        let closed = AgentRole.strippedExtraRoots(for: project).map { canonical($0.path) }
        return decisions.first { decision in
            guard decision.decision == .denied || decision.decision == .hookDenied else { return false }
            switch decision.reason {
            case "secretEnvFile": return true
            case "denyList":
                return decision.tool == "security"
                    || decision.target?.range(of: #"(^|[\s;&|(`"'/])security\s+((find|dump|unlock|show|list|delete|add|set)-|export\s|import\s)"#, options: .regularExpression) != nil
            case "outsideBoundary":
                guard let target = decision.target, !target.isEmpty else { return false }
                let path = canonical(target.hasPrefix("/") || target.hasPrefix("~") ? target : workingDirectory + "/" + target)
                return closed.contains { path == $0 || path.hasPrefix($0 + "/") }
            default: return false
            }
        }
    }

    /// Stops the plan of a chat that ran without the project's secrets and was refused one in this turn.
    private func pausePlanAfterNarrowDenial(chatID: String, turnID: String?) async {
        guard let chat = chat(chatID), chat.roleID == AgentRoleID.autonomyNoSecrets, let ref = chat.handoffPlanRef,
              let project = project(chat.projectID) else { return }
        let decisions: [CapabilityDecision]
        do { decisions = try await capabilityLedger.decisions(chatID: chatID, turn: turnID) } catch {
            AppLog.lifecycle.error("Refusals of chat \(chatID, privacy: .public) are unreadable: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard let denial = Self.narrowAccessDenial(decisions, project: project, workingDirectory: workingDirectory(forChat: chatID) ?? project.path) else { return }
        let control = handoffPlanControl(for: ref.planID)
        // A pause that already needs a new approval is stricter.
        guard self.chat(chatID)?.handoffPlanRef == ref, !control.isWithdrawn, control.finishedAt == nil,
              control.pausedReason != .narrowAccessBlocked, control.pausedReason?.requiresReapproval != true,
              handoffPlan(id: ref.planID)?.isFinished(control: control) != true else { return }
        pauseHandoffPlanAutoAdvance(planID: ref.planID, reason: .narrowAccessBlocked)
        mobileRemote.requestPublication(immediate: true)
        let record = AgentCapabilityRecord(tool: "autonomy_launch", capability: .other,
                                           target: "\(denial.reason ?? "") \(ref.planID.lowercased()):\(ref.stepID.lowercased())", decision: .denied, turn: turnID,
                                           requestID: UUID().uuidString, source: "autonomy", reason: AgentCapabilityRecord.Reason.autonomyNarrowAccessBlocked)
        await capabilityLedger.record(CapabilityDecision(chatID: chatID, runID: nil, projectID: project.id, roleID: AgentRoleID.autonomyNoSecrets,
                                                         agent: denial.agent, record: record, audit: false))
    }

    /// Open plans that wait for the user after `narrowAccessBlocked`.
    var narrowBlockedHandoffPlans: [HandoffPlan] {
        handoffPlans.filter { plan in
            let control = handoffPlanControl(for: plan.id)
            return control.pausedReason == .narrowAccessBlocked && !control.isWithdrawn && control.finishedAt == nil && !plan.isFinished(control: control)
        }
    }

    /// The user's click on "Launch manually with full access": starts the first unfinished step in the project's own role. A chat
    /// that tried it without the secrets stays, but no longer belongs to the plan.
    @discardableResult
    func launchNarrowBlockedStepManually(planID: String) async -> Chat? {
        let planKey = planID.lowercased()
        guard handoffPlanControl(for: planKey).pausedReason == .narrowAccessBlocked,
              let plan = HandoffPlanStore.load(id: planKey, projects: state.projects, directory: handoffPlansDirectory),
              let step = remainingStepsForAutoAdvanceReview(plan: plan).first else { return nil }
        recordUIAction(elementID: UIElementID.planStepRetry, action: .retry, category: .plan,
                       frictionSignal: .manualPlanRetry, projectID: step.targetProjectID, targetID: "\(planKey):\(step.id.lowercased())")
        let stepKey = step.id.lowercased(), ref = HandoffPlanRef(planID: planKey, stepID: stepKey)
        let config = resolvedHandoffStepConfig(for: step, control: handoffPlanControl(for: planKey), allowsConnectOnLaunch: true)
        if let issue = config.issue { error = issue.localizedDescription; return nil }
        let earlier = state.chats.firstIndex { $0.handoffPlanRef == ref }
        let sourceChatID = earlier.flatMap { state.chats[$0].handoffParentChatID }
        if let earlier {
            let chat = state.chats[earlier]
            guard chat.roleID == AgentRoleID.autonomyNoSecrets, isChatIdleForAutoAdvance(chat.id) else {
                error = L10n.text("Чат этого шага ещё работает. Останови его и повтори запуск.", "The chat of this step is still working. Stop it and launch again.")
                return nil
            }
            state.chats[earlier].handoffPlanRef = nil
            mutateHandoffPlanControl(for: planKey) {
                $0.stepLaunchStates.removeValue(forKey: stepKey)
                $0.stepChatIDs.removeValue(forKey: stepKey)
            }
            persist()
        }
        return await launchHandoffStepManually(planKey: planKey, step: step, config: config, sourceChatID: sourceChatID)
    }

    /// Starts a step at the user's click, in the project's own role, and opens its chat.
    func launchHandoffStepManually(planKey: String, step: HandoffPlanStep, config: ResolvedHandoffStepConfig, sourceChatID: String?) async -> Chat? {
        let stepKey = step.id.lowercased(), cardID = HandoffPlan.deterministicProposalID(planID: planKey, stepID: stepKey)
        let isRetry = handoffPlanControl(for: planKey).stepLaunchStates[stepKey] == .uncertain || handoffPlanControl(for: planKey).pausedReason != nil
        recordUIAction(elementID: isRetry ? UIElementID.planStepRetry : UIElementID.planStepLaunch,
                       action: isRetry ? .retry : .click, category: .plan,
                       frictionSignal: isRetry ? .manualPlanRetry : nil,
                       projectID: step.targetProjectID, chatID: sourceChatID, targetID: "\(planKey):\(stepKey)")
        if !handoffProposals.contains(where: { $0.id == cardID }) { restoreHandoffPlanStep(planID: planKey, stepID: stepKey, sourceChatID: sourceChatID) }
        return await launchHandoffProposal(
            cardID, projectID: step.targetProjectID, agent: config.agent, model: config.model, effort: config.effort, roleAddOns: config.roleAddOns,
            skipVerifyBuild: config.skipVerifyBuild, title: String(step.title.prefix(HandoffProposal.maximumTitleLength)), prompt: step.prompt,
            useWorktree: step.useWorktree, openAfterLaunch: true)
    }

    func startHandoffPlanCountdown(
        plan: HandoffPlan,
        currentStep: HandoffPlanStep,
        nextStep: HandoffPlanStep,
        proposal: HandoffProposal,
        config: HandoffPlanAutoAdvance.LaunchConfig
    ) {
        let planKey = plan.id.lowercased()
        let nextKey = nextStep.id.lowercased()
        cancelHandoffPlanCountdown(planID: planKey)

        mutateHandoffPlanControl(for: planKey) { control in
            control.evaluatedAutoAdvanceStepIDs.insert(nextKey)
        }
        persist()

        let duration = max(0.05, handoffPlanCountdownDuration)
        let now = Date()
        let fireAt = now.addingTimeInterval(duration)
        let initialSeconds = max(1, Int(ceil(duration)))
        let nextPos = (plan.stepIndex(id: nextKey) ?? 0) + 1
        let summary = currentStep.summary ?? handoffPlanControl(for: planKey).manualStepCompletions[currentStep.id.lowercased()]?.summary
        let countdown = HandoffPlanAutoAdvanceCountdown(
            planID: planKey,
            currentStepID: currentStep.id.lowercased(),
            nextStepID: nextKey,
            nextStepPosition: nextPos,
            totalSteps: plan.steps.count,
            nextStepTitle: nextStep.title,
            targetProjectName: nextStep.targetProjectName,
            proposalID: proposal.id,
            sourceChatID: proposal.sourceChatID,
            creatorChatID: plan.sourceChatID,
            summary: summary,
            nextStepNotes: currentStep.nextStepNotes,
            config: config,
            startedAt: now,
            fireAt: fireAt,
            remainingSeconds: initialSeconds
        )
        handoffPlanCountdowns[planKey] = countdown
        mobileRemote.requestPublication(immediate: true)

        let noticeID = Self.handoffPlanCountdownNoticeID(planID: planKey, stepID: nextKey)
        var bodyParts = ["\(nextStep.targetProjectName) · \(nextStep.title)"]
        if let summary, !summary.isEmpty {
            bodyParts.append(String(summary.prefix(120)))
        } else if let notes = currentStep.nextStepNotes, !notes.isEmpty {
            bodyParts.append(String(notes.prefix(120)))
        }
        postNotice(
            threadID: proposal.sourceChatID,
            title: L10n.text(
                "Автозапуск шага \(nextPos)/\(plan.steps.count) через \(initialSeconds) с",
                "Auto-launching step \(nextPos)/\(plan.steps.count) in \(initialSeconds)s"
            ),
            identifier: noticeID,
            actionID: noticeID,
            body: bodyParts.joined(separator: " — ")
        )

        handoffPlanCountdownTasks[planKey] = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                let remaining = fireAt.timeIntervalSinceNow
                if remaining <= 0 { break }
                let whole = max(1, Int(ceil(remaining)))
                if var active = self.handoffPlanCountdowns[planKey], active.remainingSeconds != whole {
                    active.remainingSeconds = whole
                    self.handoffPlanCountdowns[planKey] = active
                }
                let stepSleep = min(1.0, remaining)
                try? await Task.sleep(nanoseconds: UInt64(max(10_000_000, stepSleep * 1_000_000_000)))
                if Task.isCancelled { return }
                if self.shuttingDown || self.restartRequested || !self.restartWaitingChatIDs.isEmpty {
                    self.pauseHandoffPlanAutoAdvance(planID: planKey, reason: .restartPending)
                    return
                }
                if !self.isChatIdleForAutoAdvance(proposal.sourceChatID) {
                    self.pauseHandoffPlanAutoAdvance(planID: planKey, reason: .chatBusy)
                    return
                }
            }
            guard !Task.isCancelled, let fired = self.handoffPlanCountdowns.removeValue(forKey: planKey) else { return }
            self.handoffPlanCountdownTasks.removeValue(forKey: planKey)
            self.removeHandoffPlanCountdownNotice(planID: planKey, stepID: fired.nextStepID)

            guard !self.shuttingDown, !self.restartRequested, self.restartWaitingChatIDs.isEmpty else {
                self.pauseHandoffPlanAutoAdvance(planID: planKey, reason: .restartPending)
                return
            }
            guard self.isChatIdleForAutoAdvance(fired.sourceChatID) else {
                self.pauseHandoffPlanAutoAdvance(planID: planKey, reason: .chatBusy)
                return
            }
            // The check of the finished turn may have come during the countdown.
            guard self.chat(fired.sourceChatID)?.currentTurnCheck?.waits != true else {
                self.pauseHandoffPlanAutoAdvance(planID: planKey, reason: .pendingApproval)
                return
            }
            let managed = self.handoffPlanControl(for: planKey).coordinatorManagedAutoAdvance == true
            if managed {
                let block = await self.coordinatorAutoAdvanceBlock(plan: plan, step: nextStep)
                let latest = self.handoffPlanControl(for: planKey)
                guard latest.autoAdvanceEnabled, latest.pausedReason == nil, !latest.isWithdrawn else { return }
                guard self.isChatIdleForAutoAdvance(fired.sourceChatID) else {
                    self.pauseHandoffPlanAutoAdvance(planID: planKey, reason: .chatBusy)
                    return
                }
                if let block {
                    self.pauseHandoffPlanAutoAdvance(planID: planKey, reason: block.reason, detail: block.detail)
                    self.recordManagedAdvance(nil, plan: plan, step: nextStep)
                    return
                }
            }
            let outcome = await self.launchHandoffProposalOutcome(
                fired.proposalID,
                projectID: fired.config.targetProjectID,
                agent: fired.config.agent,
                roleID: fired.config.roleID,
                model: fired.config.model,
                effort: fired.config.effort,
                roleAddOns: fired.config.roleAddOns,
                skipVerifyBuild: fired.config.skipVerifyBuild,
                title: String(fired.nextStepTitle.prefix(HandoffProposal.maximumTitleLength)),
                prompt: proposal.prompt,
                useWorktree: nextStep.useWorktree,
                openAfterLaunch: fired.config.openChat,
                markWebVisible: false,
                isAutoAdvance: true,
                launchedByCoordinator: managed
            )
            if managed { self.recordManagedAdvance(outcome, plan: plan, step: nextStep) }
        }
    }

    func cancelHandoffPlanCountdown(planID: String, stepID: String? = nil) {
        let planKey = planID.lowercased()
        if let stepID,
           let active = handoffPlanCountdowns[planKey],
           active.nextStepID != stepID.lowercased() {
            return
        }
        handoffPlanCountdownTasks.removeValue(forKey: planKey)?.cancel()
        if let removed = handoffPlanCountdowns.removeValue(forKey: planKey) {
            removeHandoffPlanCountdownNotice(planID: planKey, stepID: removed.nextStepID)
            mobileRemote.requestPublication(immediate: true)
        }
    }

    func pauseActiveHandoffPlanCountdowns(reason: HandoffPlanPauseReason) {
        let activePlanIDs = Array(handoffPlanCountdowns.keys)
        for planID in activePlanIDs {
            pauseHandoffPlanAutoAdvance(planID: planID, reason: reason)
        }
    }

    func noteUserActivityInChatForHandoffPlan(_ chatID: String) {
        let affected = handoffPlanCountdowns.values
            .filter { $0.sourceChatID == chatID }
            .map(\.planID)
        for planID in affected {
            pauseHandoffPlanAutoAdvance(planID: planID, reason: .userActivityInChat)
        }
    }

    /// Builds the optional `RemoteHandoffPlan` snapshot payload for Switchboard Web / Mobile. `projects` are the shared ones.
    func remoteHandoffPlan(for chat: Chat, projects: Set<String>? = nil) -> RemoteHandoffPlan? {
        let plans = handoffPlans(forChat: chat)
        // A closed plan must not hide another plan of the chat.
        guard let plan = plans.first(where: { handoffPlanControl(for: $0.id).closedAt == nil }) ?? plans.first else { return nil }
        return remoteHandoffPlan(plan, chatID: chat.id, projects: projects ?? state.remoteProjectIDs, compact: false)
    }

    /// Whether a step works in one of `projects`, or a chat of the plan belongs to one of them.
    func isHandoffPlanShared(_ plan: HandoffPlan, projects: Set<String>) -> Bool {
        plan.steps.contains { projects.contains($0.targetProjectID.uuidString) }
            || ([plan.sourceChatID] + handoffPlanControl(for: plan.id).stepChatIDs.values).contains { remoteChatID($0, shared: projects) != nil }
    }

    /// Unfinished plans of the shared projects for `RemoteProject.activePlans`, the newest first. A plan whose current step works in
    /// a project that is not shared goes to `fallback`.
    func remoteActivePlans(projects: Set<String>, fallback: UUID?) -> [UUID: [RemoteHandoffPlan]] {
        var listed = Set<String>(), result: [UUID: [RemoteHandoffPlan]] = [:]
        for progress in overviewUnfinishedPlans() where progress.closedAt == nil {
            guard listed.count < RemoteHandoffPlan.snapshotLimit else { break }
            guard let plan = handoffPlan(id: progress.id), isHandoffPlanShared(plan, projects: projects),
                  let owner = projects.contains(progress.targetProjectID.uuidString) ? progress.targetProjectID : fallback,
                  listed.insert(plan.id.lowercased()).inserted else { continue }
            result[owner, default: []].append(remoteHandoffPlan(plan, chatID: nil, projects: projects, compact: true))
        }
        return result
    }

    /// Report of the step before the one in `proposal`: that of its countdown, else of the last completed step.
    func previousHandoffStepReport(for proposal: HandoffProposal) -> (summary: String?, notes: String?) {
        guard let planID = proposal.planID, let stepID = proposal.stepID, let plan = handoffPlan(id: planID), let index = plan.stepIndex(id: stepID) else { return (nil, nil) }
        if let countdown = handoffPlanCountdown(forProposalID: proposal.id) { return (countdown.summary, countdown.nextStepNotes) }
        let control = handoffPlanControl(for: planID)
        guard let step = plan.steps[..<index].last(where: { plan.effectiveStatus(for: $0, control: control, activeChatIDs: []) == .completed }) else { return (nil, nil) }
        return (step.summary ?? control.manualStepCompletions[step.id.lowercased()]?.summary, step.nextStepNotes)
    }

    /// `compact` is the copy for the project list: without prompts and countdown, and with short texts.
    private func remoteHandoffPlan(_ plan: HandoffPlan, chatID: String?, projects: Set<String>, compact: Bool) -> RemoteHandoffPlan {
        func text(_ value: String?) -> String? { compact ? value.map { String($0.prefix(RemoteHandoffPlan.compactTextLimit)) } : value }
        let planKey = plan.id.lowercased()
        let control = handoffPlanControl(for: planKey)
        let activeChatIDs = Set(activeChats.filter { !$0.isScheduledRecord }.map(\.id))
        let cancelled = control.cancelledAt != nil
        let closed = control.closedAt != nil
        let finished = closed || plan.isFinished(control: control)
        let operatorBlocked = operatorBlockerForAutoAdvance(plan: plan, currentChatID: chatID)
        let planDigest = HandoffPlanAutoAdvance.planImmutableDigest(for: plan)

        let remoteCountdown: RemoteHandoffPlanCountdown? = compact ? nil : handoffPlanCountdowns[planKey].map { countdown in
            RemoteHandoffPlanCountdown(
                planID: countdown.planID,
                nextStepID: countdown.nextStepID,
                nextStepPosition: countdown.nextStepPosition,
                totalSteps: countdown.totalSteps,
                nextStepTitle: countdown.nextStepTitle,
                targetProjectName: countdown.targetProjectName,
                proposalID: countdown.proposalID,
                remainingSeconds: countdown.remainingSeconds,
                fireAt: Self.remoteTimestampFormatter.string(from: countdown.fireAt),
                summary: countdown.summary,
                nextStepNotes: countdown.nextStepNotes
            )
        }

        let steps = plan.steps.enumerated().map { index, step -> RemoteHandoffPlanStep in
            let stepKey = step.id.lowercased()
            let status = plan.effectiveStatus(for: step, control: control, activeChatIDs: activeChatIDs)
            let stepChatID = control.stepChatIDs[stepKey] ?? step.completedByChatID
            let summary = step.summary ?? control.manualStepCompletions[stepKey]?.summary
            let targetProject = state.projects.first { $0.id == step.targetProjectID && !$0.isRemoved }
            let role = targetProject?.chatRole(roleCatalog)
            let isOp = role.map { $0.id == AgentRoleID.fullOperator || $0.profile.effective.isUnrestricted } ?? false
            let hasNextPending = plan.nextPendingStep(after: step.id, control: control) != nil
            let canStageNext = !control.isWithdrawn && status != .completed && status != .skipped && status != .pending && hasNextPending
            let resolvedConfig = resolvedHandoffStepConfig(for: step, control: control)
            let stepAgentTag = profile(resolvedConfig.agent)?.remoteAgent
            let stepSupportsVerify = targetProject.map { ChatDirectory.supportsVerifyBuild(projectPath: $0.path) } ?? false
            return RemoteHandoffPlanStep(
                id: stepKey,
                position: index + 1,
                title: step.title,
                targetProjectID: step.targetProjectID.uuidString,
                targetProjectName: step.targetProjectName,
                prompt: compact ? "" : step.prompt,
                acceptanceCriteria: text(step.acceptanceCriteria),
                useWorktree: step.useWorktree ? true : nil,
                status: status.rawValue,
                result: status == .completed ? step.result?.rawValue : nil,
                chatID: stepChatID,
                summary: text(summary),
                commitSHA: step.commitSHA,
                effectiveRoleID: role?.id,
                effectiveRoleName: role?.title,
                isOperatorRole: isOp ? true : nil,
                canStageNext: canStageNext ? true : nil,
                isDismissed: control.dismissedStepIDs.contains(stepKey) ? true : nil,
                agent: stepAgentTag,
                suggestedModel: step.model,
                suggestedEffort: step.effort,
                model: resolvedConfig.model,
                effort: resolvedConfig.effort,
                hasModelOverride: resolvedConfig.hasManualModelOverride ? true : nil,
                hasEffortOverride: resolvedConfig.hasManualEffortOverride ? true : nil,
                roleAddOns: resolvedConfig.roleAddOns,
                effectiveRoleAddOns: Self.remoteAddOnIDs(resolvedConfig.effectiveRoleAddOns),
                skipVerifyBuild: resolvedConfig.skipVerifyBuild ? true : nil,
                supportsVerifyBuild: stepSupportsVerify ? true : nil,
                selectionIssue: resolvedConfig.issue?.code,
                nextStepNotes: text(step.nextStepNotes)
            )
        }

        let firstRemaining = remainingStepsForAutoAdvanceReview(plan: plan).first
        let firstRemainingApproved: HandoffPlanApprovedStep? = firstRemaining.flatMap { step in
            control.approvedSteps[step.id.lowercased()] ?? control.approvedSteps[step.id]
        }
        let autoAgentTag = firstRemainingApproved.flatMap { profile($0.agent)?.remoteAgent }
            ?? profile(defaultHandoffAgent(for: firstRemaining?.targetProjectID))?.remoteAgent
        let progress = overviewUnfinishedPlans().first { $0.id.lowercased() == planKey }
        let onPlanBranch = usesPlanBranch(plan)
        let targetProject = progress?.targetProjectID ?? (firstRemaining ?? plan.steps.last)?.targetProjectID
        let predecessor = control.queueState == nil ? nil : (
            control.queuedAfterPlanID.flatMap(handoffPlan(id:)).flatMap { isHandoffPlanShared($0, projects: projects) ? $0.title : nil }
                ?? remoteChatID(control.queuedAfterChatID, shared: projects).flatMap(self.chat)?.title
        )
        return RemoteHandoffPlan(
            id: planKey,
            title: plan.title,
            sourceChatID: plan.sourceChatID,
            documentPath: plan.documentPath,
            completedCount: plan.completedCount(control: control),
            totalSteps: plan.steps.count,
            cancelled: cancelled ? true : nil,
            finished: finished ? true : nil,
            closed: closed ? true : nil,
            autoAdvanceEnabled: control.autoAdvanceEnabled && !closed ? true : nil,
            autoAdvanceOpenChat: control.autoAdvanceOpenChat ? true : nil,
            autoAdvanceAgent: autoAgentTag,
            autoAdvanceModel: firstRemainingApproved?.model,
            autoAdvanceEffort: firstRemainingApproved?.effort,
            pausedReason: finished ? nil : control.pausedReason?.rawValue,
            pausedDetail: finished ? nil : control.pausedDetail,
            pausedRequiresReapproval: !finished && control.pausedReason?.requiresReapproval == true ? true : nil,
            pausedIsTransient: !finished && control.pausedReason?.isTransient == true ? true : nil,
            operatorBlocked: operatorBlocked ? true : nil,
            planImmutableDigest: planDigest,
            countdown: remoteCountdown,
            steps: steps,
            projectID: targetProject?.uuidString,
            queueState: control.queueState?.rawValue,
            queuedAfterPlanID: control.queueState == nil ? nil : control.queuedAfterPlanID?.lowercased(),
            queuedAfterPlanTitle: predecessor,
            canClose: progress?.canClose == true ? true : nil,
            deliveryPolicy: onPlanBranch ? RemoteHandoffPlanDeliveryPolicy.planBranch : RemoteHandoffPlanDeliveryPolicy.perStep,
            planBranch: onPlanBranch ? plan.planBranch : nil,
            canToggleDeliveryPolicy: canChoosePlanBranch(plan) ? true : nil
        )
    }

    private func removeHandoffPlanCountdownNotice(planID: String, stepID: String) {
        let noticeID = Self.handoffPlanCountdownNoticeID(planID: planID, stepID: stepID)
        notices.removeAll { $0.actionID == noticeID }
        if Bundle.main.bundleURL.pathExtension == "app" {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [noticeID])
        }
    }
}
