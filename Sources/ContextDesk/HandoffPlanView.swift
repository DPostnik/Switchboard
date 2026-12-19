import SwiftUI
import AgentContract
import ContextCore
import ContextTranscript

/// Top strip shown in both step chats (`chat.handoffPlanRef != nil`) and creator chats (`plan.sourceChatID == chat.id`),
/// displaying clickable step chips, plan progress, and a popover for Cancel, Restore, `.uncertain` recovery, and manual fallback.
struct HandoffPlanBar: View {
    @ObservedObject var model: DeskModel
    let chat: Chat

    @State private var openPopoverPlanID: String?

    var body: some View {
        let plans = model.handoffPlans(forChat: chat)
        if !plans.isEmpty {
            VStack(alignment: .leading, spacing: .ui(4)) {
                ForEach(plans) { plan in
                    HandoffPlanRow(
                        model: model,
                        plan: plan,
                        chat: chat,
                        isPopoverPresented: Binding(
                            get: { openPopoverPlanID == plan.id },
                            set: { openPopoverPlanID = $0 ? plan.id : nil }
                        )
                    )
                }
            }
            .padding(.horizontal, .ui(24))
            .padding(.vertical, .ui(4))
        }
    }
}

private struct HandoffPlanRow: View {
    @ObservedObject var model: DeskModel
    let plan: HandoffPlan
    let chat: Chat
    @Binding var isPopoverPresented: Bool

    var body: some View {
        let control = model.handoffPlanControl(for: plan.id)
        let activeChatIDs = Set(model.state.chats.filter { !$0.isArchived && !$0.isScheduledRecord }.map(\.id))
        let completed = plan.completedCount(control: control)
        let cancelled = control.cancelledAt != nil
        let finished = plan.isFinished(control: control)
        let countdown = model.handoffPlanCountdowns[plan.id.lowercased()]

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: .ui(6)) {
                Button {
                    isPopoverPresented.toggle()
                } label: {
                    HStack(spacing: .ui(5)) {
                        Image(systemName: cancelled ? "xmark.circle" : "list.number")
                            .font(.ui(.caption2).weight(.semibold))
                            .foregroundStyle(cancelled ? DeskPalette.muted : DeskPalette.accentDeep)
                        Text(plan.title)
                            .font(.ui(.caption).weight(.semibold))
                            .foregroundStyle(DeskPalette.ink)
                            .lineLimit(1)
                        Text(cancelled
                             ? L10n.text("отменён", "cancelled")
                             : "\(completed)/\(plan.steps.count)")
                            .font(.ui(.caption2).weight(.medium))
                            .foregroundStyle(cancelled ? DeskPalette.muted : DeskPalette.accentDeep)
                            .padding(.horizontal, .ui(5))
                            .padding(.vertical, .ui(1))
                            .background(cancelled ? DeskPalette.subtle : DeskPalette.accentWash, in: Capsule())
                        if !cancelled && !finished && control.autoAdvanceEnabled {
                            if let paused = control.pausedReason {
                                Text(L10n.text("Пауза", "Paused"))
                                    .font(.ui(.caption2).weight(.medium))
                                    .foregroundStyle(DeskPalette.attentionInk)
                                    .padding(.horizontal, .ui(5))
                                    .padding(.vertical, .ui(1))
                                    .background(DeskPalette.attentionWash, in: Capsule())
                                    .help(paused.localizedDescription())
                            } else {
                                Text(L10n.text("Авто", "Auto"))
                                    .font(.ui(.caption2).weight(.medium))
                                    .foregroundStyle(DeskPalette.positive)
                                    .padding(.horizontal, .ui(5))
                                    .padding(.vertical, .ui(1))
                                    .background(DeskPalette.subtle, in: Capsule())
                            }
                        }
                    }
                    .padding(.horizontal, .ui(8))
                    .padding(.vertical, .ui(3))
                    .background(DeskPalette.subtle, in: Capsule())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help(L10n.text("Открыть детали плана хендоффов", "Open handoff plan details"))
                .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
                    HandoffPlanPopover(model: model, plan: plan, chat: chat)
                }

                if let countdown {
                    HStack(spacing: .ui(6)) {
                        Image(systemName: "timer")
                            .font(.ui(.caption2).weight(.semibold))
                            .foregroundStyle(DeskPalette.accentDeep)
                        Text(L10n.text(
                            "Шаг \(countdown.nextStepPosition) через \(countdown.remainingSeconds) с",
                            "Step \(countdown.nextStepPosition) in \(countdown.remainingSeconds)s"
                        ))
                        .font(.ui(.caption).weight(.semibold).monospacedDigit())
                        .foregroundStyle(DeskPalette.ink)
                        Button(L10n.text("Пауза", "Pause")) {
                            model.pauseHandoffPlanAutoAdvance(planID: countdown.planID, reason: .userPaused)
                        }
                        .buttonStyle(.plain)
                        .font(.ui(.caption2).weight(.semibold))
                        .foregroundStyle(DeskPalette.accentDeep)
                        .pointingHandCursor()
                    }
                    .padding(.horizontal, .ui(8))
                    .padding(.vertical, .ui(3))
                    .background(DeskPalette.accentWash, in: Capsule())
                    .overlay(Capsule().strokeBorder(DeskPalette.accent, lineWidth: 1))
                    .help(countdownTooltip(countdown))
                }

                ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
                    let status = plan.effectiveStatus(for: step, control: control, activeChatIDs: activeChatIDs)
                    let stepChatID = control.stepChatIDs[step.id.lowercased()] ?? step.completedByChatID
                    let stepChat = stepChatID.flatMap { id in model.state.chats.first(where: { $0.id == id }) }
                    let isCurrent = chat.handoffPlanRef?.planID.lowercased() == plan.id.lowercased()
                        && chat.handoffPlanRef?.stepID.lowercased() == step.id.lowercased()

                    Button {
                        if let stepChat {
                            Task { await model.openChat(stepChat) }
                        } else {
                            isPopoverPresented = true
                        }
                    } label: {
                        HStack(spacing: .ui(4)) {
                            Image(systemName: stepIcon(status))
                                .font(.ui(.caption2))
                                .foregroundStyle(stepColor(status))
                            Text("\(index + 1). \(step.title)")
                                .font(.ui(.caption).weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? DeskPalette.ink : DeskPalette.inkSoft)
                                .lineLimit(1)
                                .frame(maxWidth: 160, alignment: .leading)
                        }
                        .padding(.horizontal, .ui(7))
                        .padding(.vertical, .ui(3))
                        .background(isCurrent ? DeskPalette.accentWash : DeskPalette.subtle, in: Capsule())
                        .overlay(
                            Capsule().strokeBorder(isCurrent ? DeskPalette.accent : Color.clear, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .pointingHandCursor()
                    .help(stepTooltip(index: index + 1, step: step, status: status, hasChat: stepChat != nil))
                }
            }
        }
    }

    private func stepIcon(_ status: HandoffPlanEffectiveStepStatus) -> String {
        switch status {
        case .completed: "checkmark.circle.fill"
        case .running, .launching, .preparing: "play.circle.fill"
        case .staged: "arrow.up.right.circle.fill"
        case .uncertain: "exclamationmark.triangle.fill"
        case .skipped: "forward.circle"
        case .cancelled: "xmark.circle"
        case .pending: "circle"
        }
    }

    private func stepColor(_ status: HandoffPlanEffectiveStepStatus) -> Color {
        switch status {
        case .completed: DeskPalette.positive
        case .running, .launching, .preparing: DeskPalette.accent
        case .staged: DeskPalette.accentDeep
        case .uncertain: DeskPalette.attention
        case .skipped, .cancelled, .pending: DeskPalette.muted
        }
    }

    private func stepTooltip(index: Int, step: HandoffPlanStep, status: HandoffPlanEffectiveStepStatus, hasChat: Bool) -> String {
        let base = "\(index). \(step.title) (\(step.targetProjectName))"
        if hasChat {
            return base + L10n.text(" — открыть чат шага", " — open step chat")
        }
        return base + " · \(status.rawValue)"
    }

    private func countdownTooltip(_ countdown: HandoffPlanAutoAdvanceCountdown) -> String {
        var parts = ["\(countdown.targetProjectName) · \(countdown.nextStepTitle)"]
        if let summary = countdown.summary, !summary.isEmpty {
            parts.append(summary)
        }
        if let notes = countdown.nextStepNotes, !notes.isEmpty {
            parts.append(notes)
        }
        return parts.joined(separator: "\n")
    }
}

private struct HandoffPlanPopover: View {
    @ObservedObject var model: DeskModel
    let plan: HandoffPlan
    let chat: Chat

    @State private var confirmCancel = false
    @State private var resetStepTarget: HandoffPlanStep?
    @State private var editingStepTarget: HandoffPlanStep?
    @State private var showAutoAdvanceReview = false
    @State private var isReapproving = false

    var body: some View {
        let control = model.handoffPlanControl(for: plan.id)
        let activeChatIDs = Set(model.state.chats.filter { !$0.isArchived && !$0.isScheduledRecord }.map(\.id))
        let cancelled = control.cancelledAt != nil
        let finished = plan.isFinished(control: control)
        let remainingSteps = model.remainingStepsForAutoAdvanceReview(plan: plan)
        let operatorBlocked = model.operatorBlockerForAutoAdvance(plan: plan, currentChatID: chat.id)

        VStack(alignment: .leading, spacing: .ui(10)) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: .ui(2)) {
                    Text(plan.title)
                        .font(.ui(.headline))
                        .foregroundStyle(DeskPalette.ink)
                    if let docPath = plan.documentPath, !docPath.isEmpty {
                        Text(L10n.text("Спецификация: ", "Spec: ") + docPath)
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.muted)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: .ui(8))
                if !cancelled && !finished {
                    Button(L10n.text("Отменить план", "Cancel plan")) {
                        confirmCancel = true
                    }
                    .buttonStyle(DeskButtonStyle())
                }
            }

            if cancelled {
                Text(L10n.text("План отменён. Оставшиеся шаги не будут выставляться.",
                               "This plan was cancelled. Remaining steps will not be staged."))
                    .font(.ui(.caption))
                    .foregroundStyle(DeskPalette.muted)
            } else if !finished && !remainingSteps.isEmpty {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    HStack(spacing: .ui(8)) {
                        Toggle(isOn: Binding(
                            get: { control.autoAdvanceEnabled },
                            set: { newValue in
                                if newValue {
                                    isReapproving = false
                                    showAutoAdvanceReview = true
                                } else {
                                    model.disableHandoffPlanAutoAdvance(planID: plan.id)
                                }
                            }
                        )) {
                            Text(L10n.text("Автозапуск следующих шагов", "Auto-advance next steps"))
                                .font(.ui(.callout).weight(.medium))
                                .foregroundStyle(DeskPalette.ink)
                        }
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .disabled(!control.autoAdvanceEnabled && operatorBlocked)
                        Spacer(minLength: 0)
                        if control.autoAdvanceEnabled && control.pausedReason == nil {
                            Button(L10n.text("Пауза", "Pause")) {
                                model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .userPaused)
                            }
                            .buttonStyle(DeskButtonStyle())
                        }
                    }

                    if operatorBlocked && !control.autoAdvanceEnabled {
                        Text(HandoffPlanPauseReason.operatorRoleNotAutoLaunched.localizedDescription())
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.attentionInk)
                    } else if control.autoAdvanceEnabled, let reason = control.pausedReason {
                        VStack(alignment: .leading, spacing: .ui(6)) {
                            HStack(spacing: .ui(6)) {
                                Image(systemName: "pause.circle.fill")
                                    .foregroundStyle(DeskPalette.attention)
                                Text(reason.localizedDescription())
                                    .font(.ui(.caption))
                                    .foregroundStyle(DeskPalette.attentionInk)
                            }
                            if reason.requiresReapproval {
                                Button(L10n.text("Подтвердить и возобновить", "Confirm & resume")) {
                                    isReapproving = true
                                    showAutoAdvanceReview = true
                                }
                                .buttonStyle(DeskButtonStyle(kind: .primary))
                            } else if reason.isTransient {
                                HStack(spacing: .ui(6)) {
                                    Button(L10n.text("Возобновить автозапуск", "Resume auto-advance")) {
                                        if !model.resumeHandoffPlanAutoAdvance(planID: plan.id) {
                                            let updated = model.handoffPlanControl(for: plan.id)
                                            if updated.pausedReason?.requiresReapproval == true {
                                                isReapproving = true
                                                showAutoAdvanceReview = true
                                            }
                                        }
                                    }
                                    .buttonStyle(DeskButtonStyle(kind: .primary))
                                    if reason == .targetUnavailable {
                                        Button(L10n.text("Изменить и возобновить", "Change & resume")) {
                                            isReapproving = true
                                            showAutoAdvanceReview = true
                                        }
                                        .buttonStyle(DeskButtonStyle())
                                    }
                                }
                            }
                        }
                        .padding(.ui(8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DeskPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
                    } else if control.autoAdvanceEnabled {
                        let activeApproved = remainingSteps.first.flatMap { step in
                            control.approvedSteps[step.id.lowercased()] ?? control.approvedSteps[step.id]
                        }
                        if let activeApproved {
                            let targetProjectID = remainingSteps.first?.targetProjectID
                            let modelLabel = activeApproved.model.map { model.handoffModelTitle($0, for: activeApproved.agent) }
                                ?? L10n.text("По умолчанию (", "Default (") + model.handoffModelTitle(model.resolvedDefaultModel(activeApproved.agent, project: targetProjectID), for: activeApproved.agent) + ")"
                            let effortLabel: String? = {
                                if let e = activeApproved.effort {
                                    return model.handoffEffortTitle(e, for: activeApproved.agent)
                                }
                                let opts = model.handoffEffortOptions(for: activeApproved.agent, model: activeApproved.model, project: targetProjectID)
                                guard !opts.isEmpty else { return nil }
                                return model.handoffEffortTitle(model.resolvedDefaultEffort(activeApproved.agent, project: targetProjectID), for: activeApproved.agent)
                            }()
                            let summary = [model.agentName(activeApproved.agent), modelLabel, effortLabel].compactMap { $0 }.joined(separator: " · ")
                            Text(L10n.text("Модель: ", "Model: ") + summary)
                                .font(.ui(.caption).weight(.medium))
                                .foregroundStyle(DeskPalette.inkSoft)
                        }
                        Text(L10n.text(
                            "После чистого завершения шага начнётся 5-секундный отсчёт перед запуском следующего шага в том же проекте и роли.",
                            "After a clean step completion, a 5-second countdown will launch the next step in the same project and role."
                        ))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.muted)
                    }
                }
                .padding(.ui(8))
                .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
            }

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
                        let stepKey = step.id.lowercased()
                        let status = plan.effectiveStatus(for: step, control: control, activeChatIDs: activeChatIDs)
                        let stepChatID = control.stepChatIDs[stepKey] ?? step.completedByChatID
                        let stepChat = stepChatID.flatMap { id in model.state.chats.first(where: { $0.id == id }) }
                        let isDismissed = control.dismissedStepIDs.contains(stepKey)
                        let hasNextPending = plan.nextPendingStep(after: step.id, control: control) != nil
                        let canManualFallback = !cancelled && status != .completed && status != .skipped && status != .pending && hasNextPending

                        VStack(alignment: .leading, spacing: .ui(4)) {
                            HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                                Text("\(index + 1). \(step.title)")
                                    .font(.ui(.callout).weight(.medium))
                                    .foregroundStyle(DeskPalette.ink)
                                Spacer(minLength: 0)
                                Text(statusLabel(status))
                                    .font(.ui(.caption2).weight(.medium))
                                    .foregroundStyle(DeskPalette.muted)
                            }
                            HStack(spacing: .ui(8)) {
                                Text(step.targetProjectName)
                                    .font(.ui(.caption))
                                    .foregroundStyle(DeskPalette.muted)
                                if step.useWorktree {
                                    Text("worktree")
                                        .font(.ui(.caption2))
                                        .foregroundStyle(DeskPalette.accentDeep)
                                        .padding(.horizontal, .ui(5))
                                        .padding(.vertical, .ui(1))
                                        .background(DeskPalette.accentWash, in: Capsule())
                                }
                                if let sha = step.commitSHA, !sha.isEmpty {
                                    Text(sha)
                                        .font(.ui(.caption2).monospaced())
                                        .foregroundStyle(DeskPalette.muted)
                                }
                            }
                            if let summary = step.summary ?? control.manualStepCompletions[stepKey]?.summary, !summary.isEmpty {
                                Text(summary)
                                    .font(.ui(.caption))
                                    .foregroundStyle(DeskPalette.inkSoft)
                                    .lineLimit(3)
                            }

                            HStack(spacing: .ui(6)) {
                                if let stepChat {
                                    Button(status == .uncertain
                                           ? L10n.text("Открыть чат / отправить повторно", "Open chat / resend")
                                           : L10n.text("Открыть чат", "Open chat")) {
                                        Task { await model.openChat(stepChat) }
                                    }
                                    .buttonStyle(DeskButtonStyle())
                                } else if status == .uncertain {
                                    Button(L10n.text("Сбросить и перевыставить шаг", "Reset & restage step")) {
                                        resetStepTarget = step
                                    }
                                    .buttonStyle(DeskButtonStyle())
                                }
                                if !cancelled && isDismissed && status == .staged {
                                    Button(L10n.text("Восстановить карточку шага", "Restore step card")) {
                                        model.restoreHandoffPlanStep(planID: plan.id, stepID: step.id, sourceChatID: chat.id)
                                    }
                                    .buttonStyle(DeskButtonStyle())
                                }
                                if canManualFallback {
                                    Button(L10n.text("Подготовить шаг \(index + 2)", "Stage step \(index + 2)")) {
                                        model.stageNextHandoffPlanStep(planID: plan.id, currentStepID: step.id, sourceChatID: chat.id)
                                    }
                                    .buttonStyle(DeskButtonStyle())
                                }
                                if !cancelled && status == .pending {
                                    Button(L10n.text("Редактировать", "Edit")) {
                                        editingStepTarget = step
                                    }
                                    .buttonStyle(DeskButtonStyle())
                                    Button(L10n.text("Пропустить", "Skip")) {
                                        model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step.id, skipped: true)
                                    }
                                    .buttonStyle(DeskButtonStyle())
                                } else if !cancelled && status == .skipped {
                                    Button(L10n.text("Вернуть шаг", "Unskip")) {
                                        model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step.id, skipped: false)
                                    }
                                    .buttonStyle(DeskButtonStyle())
                                }
                            }
                        }
                        .padding(.ui(8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.border, lineWidth: 1))
                    }
                }
            }
            .frame(maxHeight: 340)
        }
        .padding(14)
        .frame(width: 440)
        .alert(L10n.text("Отменить план хендоффов?", "Cancel handoff plan?"), isPresented: $confirmCancel) {
            Button(L10n.text("Отменить план", "Cancel plan"), role: .destructive) {
                model.cancelHandoffPlan(plan.id)
            }
            Button(L10n.text("Назад", "Back"), role: .cancel) {}
        } message: {
            Text(L10n.text("Незапущенные карточки этого плана будут удалены. Уже открытые чаты останутся.",
                           "Unlaunched cards for this plan will be removed. Already opened chats will remain."))
        }
        .alert(
            L10n.text("Сбросить и перевыставить шаг?", "Reset and restage step?"),
            isPresented: Binding(
                get: { resetStepTarget != nil },
                set: { if !$0 { resetStepTarget = nil } }
            )
        ) {
            Button(L10n.text("Сбросить и перевыставить", "Reset & restage"), role: .destructive) {
                if let target = resetStepTarget {
                    model.resetAndRestageUncertainHandoffPlanStep(planID: plan.id, stepID: target.id, sourceChatID: chat.id)
                }
                resetStepTarget = nil
            }
            Button(L10n.text("Отмена", "Cancel"), role: .cancel) {
                resetStepTarget = nil
            }
        } message: {
            Text(L10n.text("Предыдущий запуск этого шага прервался без сохранённого чата. Сбросить статус и показать карточку шага заново?",
                           "The previous launch of this step was interrupted without a saved chat. Reset its status and show the step card again?"))
        }
        .sheet(isPresented: $showAutoAdvanceReview) {
            HandoffPlanAutoAdvanceReviewSheet(
                model: model,
                plan: plan,
                chat: chat,
                isReapproving: isReapproving
            )
        }
        .sheet(item: $editingStepTarget) { step in
            HandoffPlanStepEditSheet(model: model, plan: plan, step: step)
        }
    }

    private func statusLabel(_ status: HandoffPlanEffectiveStepStatus) -> String {
        switch status {
        case .completed: L10n.text("Готов", "Done")
        case .running: L10n.text("В работе", "Running")
        case .launching: L10n.text("Запускается", "Launching")
        case .preparing: L10n.text("Подготовка", "Preparing")
        case .staged: L10n.text("Готов к запуску", "Ready to launch")
        case .uncertain: L10n.text("Неопределён", "Uncertain")
        case .skipped: L10n.text("Пропущен", "Skipped")
        case .cancelled: L10n.text("Отменён", "Cancelled")
        case .pending: L10n.text("Ожидает", "Pending")
        }
    }
}

/// Read-only review sheet required on macOS before opting into `autoAdvance` or re-approving after
/// `planModified`, `proposalMismatch`, or `roleChanged`. Shows full prompts, acceptance criteria,
/// target project, agent, effective role, and worktree setting for every remaining step.
private struct HandoffPlanAutoAdvanceReviewSheet: View {
    @ObservedObject var model: DeskModel
    let plan: HandoffPlan
    let chat: Chat
    let isReapproving: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var selectedAgent: AgentConnectionID
    @State private var selectedModel: String
    @State private var selectedEffort: String
    @State private var openChatAfterAutoLaunch: Bool

    init(model: DeskModel, plan: HandoffPlan, chat: Chat, isReapproving: Bool) {
        self.model = model
        self.plan = plan
        self.chat = chat
        self.isReapproving = isReapproving
        let control = model.handoffPlanControl(for: plan.id)
        let remaining = model.remainingStepsForAutoAdvanceReview(plan: plan)
        let firstProjectID = remaining.first?.targetProjectID ?? chat.projectID
        let existingApproved = remaining.first.flatMap { step in
            control.approvedSteps[step.id.lowercased()] ?? control.approvedSteps[step.id]
        }
        let initialAgent = existingApproved?.agent ?? model.defaultHandoffAgent()
        let initialModel: String
        let initialEffort: String
        if let existingApproved {
            initialModel = existingApproved.model ?? ""
            initialEffort = existingApproved.effort ?? ""
        } else if chat.nativeSession?.connection == initialAgent {
            let modelOpts = model.handoffModelOptions(for: initialAgent)
            let chatModel = HandoffPlanAutoAdvance.normalizedSelection(chat.model)
            let validChatModel = chatModel.flatMap { candidate in modelOpts.contains(where: { $0.id == candidate }) ? candidate : nil }
            initialModel = validChatModel ?? ""
            let effectiveModel = validChatModel ?? model.resolvedDefaultModel(initialAgent, project: firstProjectID)
            let allowedEfforts = model.allowedHandoffEfforts(for: initialAgent, modelID: effectiveModel)
            let chatEffort = HandoffPlanAutoAdvance.normalizedSelection(chat.effort)
            initialEffort = chatEffort.flatMap { allowedEfforts.contains($0) ? $0 : nil } ?? ""
        } else {
            initialModel = ""
            initialEffort = ""
        }
        _selectedAgent = State(initialValue: initialAgent)
        _selectedModel = State(initialValue: initialModel)
        _selectedEffort = State(initialValue: initialEffort)
        _openChatAfterAutoLaunch = State(initialValue: control.autoAdvanceOpenChat)
    }

    private func reconcileSelection(projectID: UUID?) {
        let modelOpts = model.handoffModelOptions(for: selectedAgent)
        if !selectedModel.isEmpty && !modelOpts.contains(where: { $0.id == selectedModel }) {
            selectedModel = ""
        }
        let effortOpts = model.handoffEffortOptions(
            for: selectedAgent,
            model: selectedModel.isEmpty ? nil : selectedModel,
            project: projectID
        )
        if !selectedEffort.isEmpty && !effortOpts.contains(where: { $0.id == selectedEffort }) {
            selectedEffort = ""
        }
    }

    var body: some View {
        let remaining = model.remainingStepsForAutoAdvanceReview(plan: plan)
        let operatorBlocked = model.operatorBlockerForAutoAdvance(plan: plan, currentChatID: chat.id)
        let firstProjectID = remaining.first?.targetProjectID ?? chat.projectID
        let modelOpts = model.handoffModelOptions(for: selectedAgent)
        let defaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(selectedAgent, project: firstProjectID), for: selectedAgent)
        let modelSelectOptions: [DeskSelectOption<String>] = [
            DeskSelectOption(
                value: "",
                title: defaultModelName.isEmpty
                    ? L10n.text("По умолчанию проекта", "Project default")
                    : L10n.text("По умолчанию (\(defaultModelName))", "Default (\(defaultModelName))")
            )
        ] + modelOpts.map { DeskSelectOption(value: $0.id, title: $0.title) }
        let effortOpts = model.handoffEffortOptions(
            for: selectedAgent,
            model: selectedModel.isEmpty ? nil : selectedModel,
            project: firstProjectID
        )
        let defaultEffortName = model.handoffEffortTitle(
            model.resolveValidatedHandoffModelAndEffort(
                agent: selectedAgent,
                model: selectedModel.isEmpty ? nil : selectedModel,
                effort: nil,
                project: firstProjectID
            ).effort,
            for: selectedAgent
        )
        let effortSelectOptions: [DeskSelectOption<String>] = [
            DeskSelectOption(
                value: "",
                title: defaultEffortName.isEmpty
                    ? L10n.text("По умолчанию", "Default")
                    : L10n.text("По умолчанию (\(defaultEffortName))", "Default (\(defaultEffortName))")
            )
        ] + effortOpts.map { DeskSelectOption(value: $0.id, title: $0.title) }

        VStack(alignment: .leading, spacing: .ui(12)) {
            Text(isReapproving
                 ? L10n.text("Подтвердить обновлённые шаги плана", "Confirm updated plan steps")
                 : L10n.text("Просмотр шагов перед автозапуском", "Review steps before enabling auto-advance"))
                .font(.ui(.headline))
                .foregroundStyle(DeskPalette.ink)

            Text(L10n.text(
                "Проверь промпты, проекты, роли и ветки всех оставшихся шагов. Уже выставленная карточка запускается вручную; автозапуск начнёт действовать со следующего перехода и остановится при смене проекта или роли.",
                "Review the prompts, projects, roles, and worktrees of all remaining steps. Any already staged card still launches manually; auto-advance begins on the next transition and pauses on project or role changes."
            ))
            .font(.ui(.caption))
            .foregroundStyle(DeskPalette.muted)

            VStack(alignment: .leading, spacing: .ui(8)) {
                HStack(spacing: .ui(10)) {
                    DeskSelect(
                        title: L10n.text("Агент", "Agent"),
                        selection: $selectedAgent,
                        options: model.selectableAgentIDs.map { DeskSelectOption(value: $0, title: model.agentName($0)) }
                    )
                    DeskSelect(
                        title: L10n.text("Модель", "Model"),
                        selection: $selectedModel,
                        options: modelSelectOptions
                    )
                    if !effortOpts.isEmpty {
                        DeskSelect(
                            title: L10n.text("Рассуждение", "Reasoning"),
                            selection: $selectedEffort,
                            options: effortSelectOptions
                        )
                    }
                    Spacer(minLength: 0)
                }
                Toggle(L10n.text("Открывать чат после автозапуска", "Open chat after auto-launch"), isOn: $openChatAfterAutoLaunch)
                    .toggleStyle(.checkbox)
                    .font(.ui(.callout))
                    .foregroundStyle(DeskPalette.ink)
            }
            .onChange(of: selectedAgent) { _, _ in
                reconcileSelection(projectID: firstProjectID)
            }
            .onChange(of: selectedModel) { _, _ in
                reconcileSelection(projectID: firstProjectID)
            }

            if operatorBlocked {
                HStack(spacing: .ui(6)) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(DeskPalette.attention)
                    Text(HandoffPlanPauseReason.operatorRoleNotAutoLaunched.localizedDescription())
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.attentionInk)
                }
                .padding(.ui(8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(DeskPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
            }

            ScrollView {
                VStack(alignment: .leading, spacing: .ui(10)) {
                    ForEach(remaining) { step in
                        let position = (plan.stepIndex(id: step.id) ?? 0) + 1
                        let targetProject = model.state.projects.first { $0.id == step.targetProjectID && !$0.isRemoved }
                        let effectiveRole = targetProject?.chatRole(model.roleCatalog)
                        let isOperator = effectiveRole?.id == AgentRoleID.fullOperator || effectiveRole?.profile.effective.isUnrestricted == true
                        let resolvedForStep = model.resolveValidatedHandoffModelAndEffort(
                            agent: selectedAgent,
                            model: selectedModel.isEmpty ? nil : selectedModel,
                            effort: selectedEffort.isEmpty ? nil : selectedEffort,
                            project: step.targetProjectID
                        )
                        let stepModelTitle = model.handoffModelTitle(resolvedForStep.model, for: selectedAgent)
                        let stepEffortTitle = resolvedForStep.effort.isEmpty ? nil : model.handoffEffortTitle(resolvedForStep.effort, for: selectedAgent)

                        VStack(alignment: .leading, spacing: .ui(6)) {
                            HStack(spacing: .ui(6)) {
                                Text("\(position). \(step.title)")
                                    .font(.ui(.callout).weight(.semibold))
                                    .foregroundStyle(DeskPalette.ink)
                                Spacer(minLength: 0)
                                if step.useWorktree {
                                    Text("worktree")
                                        .font(.ui(.caption2))
                                        .foregroundStyle(DeskPalette.accentDeep)
                                        .padding(.horizontal, .ui(5))
                                        .padding(.vertical, .ui(1))
                                        .background(DeskPalette.accentWash, in: Capsule())
                                }
                            }
                            HStack(spacing: .ui(8)) {
                                Text(L10n.text("Проект: ", "Project: ") + step.targetProjectName)
                                Text("·")
                                Text(L10n.text("Агент: ", "Agent: ") + model.agentName(selectedAgent))
                                Text("·")
                                Text(L10n.text("Модель: ", "Model: ") + (stepEffortTitle.map { "\(stepModelTitle) (\($0))" } ?? stepModelTitle))
                                Text("·")
                                Text(L10n.text("Роль: ", "Role: ") + (effectiveRole?.title ?? L10n.text("неизвестна", "unknown")))
                                    .foregroundStyle(isOperator ? DeskPalette.attentionInk : DeskPalette.muted)
                            }
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.muted)

                            Text(step.prompt)
                                .font(.ui(.caption))
                                .foregroundStyle(DeskPalette.inkSoft)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.ui(6))
                                .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: 6))

                            if let criteria = step.acceptanceCriteria, !criteria.isEmpty {
                                Text(L10n.text("Критерии приёмки: ", "Acceptance criteria: ") + criteria)
                                    .font(.ui(.caption))
                                    .foregroundStyle(DeskPalette.muted)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.ui(10))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.border, lineWidth: 1))
                    }
                }
            }
            .frame(maxHeight: 360)

            HStack {
                Spacer(minLength: 0)
                Button(L10n.text("Отмена", "Cancel")) {
                    dismiss()
                }
                .buttonStyle(DeskButtonStyle())

                Button(isReapproving
                       ? L10n.text("Подтвердить и возобновить", "Confirm & resume")
                       : L10n.text("Включить автозапуск", "Enable auto-advance")) {
                    let chosenModel = selectedModel.isEmpty ? nil : selectedModel
                    let chosenEffort = selectedEffort.isEmpty ? nil : selectedEffort
                    let failure: HandoffPlanPauseReason?
                    if isReapproving {
                        failure = model.reapproveAndResumeHandoffPlanAutoAdvance(
                            planID: plan.id,
                            agent: selectedAgent,
                            model: chosenModel,
                            effort: chosenEffort,
                            openChat: openChatAfterAutoLaunch,
                            currentChatID: chat.id
                        )
                    } else {
                        failure = model.enableHandoffPlanAutoAdvance(
                            planID: plan.id,
                            agent: selectedAgent,
                            model: chosenModel,
                            effort: chosenEffort,
                            openChat: openChatAfterAutoLaunch,
                            currentChatID: chat.id
                        )
                    }
                    if failure == nil {
                        dismiss()
                    }
                }
                .buttonStyle(DeskButtonStyle(kind: .primary))
                .disabled(operatorBlocked || remaining.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 580)
    }
}

/// Sheet for editing a `pending` step in `plan.json` under the shared `flock` (`<planID>.lock`).
private struct HandoffPlanStepEditSheet: View {
    @ObservedObject var model: DeskModel
    let plan: HandoffPlan
    let step: HandoffPlanStep

    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var targetProjectID: UUID
    @State private var prompt: String
    @State private var acceptanceCriteria: String
    @State private var useWorktree: Bool

    init(model: DeskModel, plan: HandoffPlan, step: HandoffPlanStep) {
        self.model = model
        self.plan = plan
        self.step = step
        _title = State(initialValue: step.title)
        _targetProjectID = State(initialValue: step.targetProjectID)
        _prompt = State(initialValue: step.prompt)
        _acceptanceCriteria = State(initialValue: step.acceptanceCriteria ?? "")
        _useWorktree = State(initialValue: step.useWorktree)
    }

    var body: some View {
        let projects = model.state.projects.filter { !$0.isRemoved }
        let titleValid = HandoffPlan.sanitizeSingleLine(title, maxBytes: HandoffPlan.maximumTitleBytes) != nil
        let promptValid = HandoffPlan.sanitizeMultiLine(prompt, maxBytes: HandoffPlan.maximumPromptBytes) != nil
        let trimmedCriteria = acceptanceCriteria.trimmingCharacters(in: .whitespacesAndNewlines)
        let criteriaValid = trimmedCriteria.isEmpty
            || HandoffPlan.sanitizeMultiLine(acceptanceCriteria, maxBytes: HandoffPlan.maximumAcceptanceCriteriaBytes) != nil
        let projectValid = projects.contains { $0.id == targetProjectID }
        let canSave = titleValid && promptValid && criteriaValid && projectValid

        VStack(alignment: .leading, spacing: .ui(12)) {
            Text(L10n.text("Редактировать шаг плана", "Edit plan step"))
                .font(.ui(.headline))
                .foregroundStyle(DeskPalette.ink)

            if model.handoffPlanControl(for: plan.id).autoAdvanceEnabled {
                Text(L10n.text(
                    "После сохранения автозапуск встанет на паузу до повторного подтверждения обновлённых шагов.",
                    "After saving, auto-advance will pause until you re-confirm the updated steps."
                ))
                .font(.ui(.caption))
                .foregroundStyle(DeskPalette.attentionInk)
            }

            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(L10n.text("Название шага", "Step title"))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(DeskPalette.muted)
                TextField(L10n.text("Краткое название шага", "Short step title"), text: $title)
                    .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: .ui(12)) {
                DeskSelect(
                    title: L10n.text("Проект", "Project"),
                    selection: $targetProjectID,
                    options: projects.map { DeskSelectOption(value: $0.id, title: $0.name) }
                )
                Toggle(L10n.text("Отдельная ветка (worktree)", "Separate branch (worktree)"), isOn: $useWorktree)
                    .toggleStyle(.checkbox)
                    .font(.ui(.callout))
                    .foregroundStyle(DeskPalette.ink)
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(L10n.text("Промпт шага", "Step prompt"))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(DeskPalette.muted)
                TextEditor(text: $prompt)
                    .font(.ui(.caption).monospaced())
                    .frame(height: 150)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DeskPalette.border, lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(L10n.text("Критерии приёмки (необязательно)", "Acceptance criteria (optional)"))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(DeskPalette.muted)
                TextEditor(text: $acceptanceCriteria)
                    .font(.ui(.caption))
                    .frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DeskPalette.border, lineWidth: 1))
            }

            if !titleValid || !promptValid || !criteriaValid {
                Text(L10n.text(
                    "Проверь заполнение полей и лимиты длины (без управляющих символов).",
                    "Check required fields and UTF-8 length limits (no control characters)."
                ))
                .font(.ui(.caption))
                .foregroundStyle(DeskPalette.attentionInk)
            }

            HStack {
                Spacer(minLength: 0)
                Button(L10n.text("Отмена", "Cancel")) {
                    dismiss()
                }
                .buttonStyle(DeskButtonStyle())

                Button(L10n.text("Сохранить", "Save")) {
                    let saved = model.editPendingHandoffPlanStep(
                        planID: plan.id,
                        stepID: step.id,
                        title: title,
                        prompt: prompt,
                        acceptanceCriteria: trimmedCriteria.isEmpty ? nil : acceptanceCriteria,
                        targetProjectID: targetProjectID,
                        useWorktree: useWorktree
                    )
                    if saved {
                        dismiss()
                    }
                }
                .buttonStyle(DeskButtonStyle(kind: .primary))
                .disabled(!canSave)
            }
        }
        .padding(16)
        .frame(width: 540)
    }
}
