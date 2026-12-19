import SwiftUI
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
}

private struct HandoffPlanPopover: View {
    @ObservedObject var model: DeskModel
    let plan: HandoffPlan
    let chat: Chat

    @State private var confirmCancel = false
    @State private var resetStepTarget: HandoffPlanStep?

    var body: some View {
        let control = model.handoffPlanControl(for: plan.id)
        let activeChatIDs = Set(model.state.chats.filter { !$0.isArchived && !$0.isScheduledRecord }.map(\.id))
        let cancelled = control.cancelledAt != nil
        let finished = plan.isFinished(control: control)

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
