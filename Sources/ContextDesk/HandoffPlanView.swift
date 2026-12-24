import SwiftUI
import AgentContract
import ContextCore
import ContextTranscript

/// The toolbar button for the chat's handoff plan ("Step 3 of 6") or its handoff links. Its popover lists the steps and the
/// chats before and after this one.
struct ChatPlanButton: View {
    @ObservedObject var model: DeskModel
    let chat: Chat
    @State private var showing = false

    var body: some View {
        let plans = model.handoffPlans(forChat: chat)
        if !plans.isEmpty || chat.handoffParentChatID != nil || chat.handoffOrigin != nil || !model.handoffChildChats(for: chat.id).isEmpty {
            // The plan that still moves speaks for the button; without one, the first.
            let plan = plans.first { model.handoffPlanControl(for: $0.id).cancelledAt == nil && !$0.isFinished(control: model.handoffPlanControl(for: $0.id)) } ?? plans.first
            let needsLook = plans.contains { Self.needsLook($0, model) }
            Button { showing.toggle() } label: {
                HStack(spacing: 4) {
                    if needsLook { Image(systemName: "exclamationmark.circle.fill") }
                    Text(plan.map { Self.title($0, chat: chat, model) } ?? L10n.text("Хендофф", "Handoff")).monospacedDigit().fixedSize()
                }
                .foregroundStyle(needsLook ? DeskPalette.attention : DeskPalette.ink)
            }
            .pointingHandCursor()
            .help(plan?.title ?? L10n.text("Связанные чаты", "Linked chats"))
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                ChatPlanPopover(model: model, chat: chat) { showing = false }
            }
            .onChange(of: chat.id) { showing = false }
        }
    }

    /// A paused plan or a step with an uncertain launch does not go on without the user.
    static func needsLook(_ plan: HandoffPlan, _ model: DeskModel) -> Bool {
        let control = model.handoffPlanControl(for: plan.id)
        guard control.cancelledAt == nil, !plan.isFinished(control: control) else { return false }
        return control.autoAdvanceEnabled && control.pausedReason != nil
            || plan.steps.contains { plan.effectiveStatus(for: $0, control: control, activeChatIDs: model.planChatIDs) == .uncertain }
    }

    static func title(_ plan: HandoffPlan, chat: Chat, _ model: DeskModel) -> String {
        let control = model.handoffPlanControl(for: plan.id), total = plan.steps.count
        if let countdown = model.handoffPlanCountdowns[plan.id.lowercased()] {
            return L10n.text("Шаг \(countdown.nextStepPosition) через \(countdown.remainingSeconds) с", "Step \(countdown.nextStepPosition) in \(countdown.remainingSeconds)s")
        }
        if control.cancelledAt != nil { return L10n.text("План отменён", "Plan cancelled") }
        if let ref = chat.handoffPlanRef, ref.planID.lowercased() == plan.id.lowercased(), let index = plan.stepIndex(id: ref.stepID) {
            return L10n.text("Шаг \(index + 1) из \(total)", "Step \(index + 1) of \(total)")
        }
        // The chat that wrote the plan is not one of its steps.
        return L10n.text("План: \(plan.completedCount(control: control)) из \(total)", "Plan: \(plan.completedCount(control: control)) of \(total)")
    }
}

private extension DeskModel {
    var planChatIDs: Set<String> { Set(state.chats.lazy.filter { !$0.isArchived && !$0.isScheduledRecord }.map(\.id)) }
}

struct ChatPlanPopover: View {
    @ObservedObject var model: DeskModel
    let chat: Chat
    let close: () -> Void
    /// The plan whose settings and results replace the list.
    @State private var details: HandoffPlan?

    var body: some View {
        if let details {
            HandoffPlanPopover(model: model, plan: details, chat: chat)
        } else {
            let plans = model.handoffPlans(forChat: chat)
            let stepChats = Set(plans.flatMap { plan in plan.steps.compactMap { stepChatID($0, model.handoffPlanControl(for: plan.id)) } })
            let next = model.handoffChildChats(for: chat.id).filter { !stepChats.contains($0.id) }
            ScrollView {
                VStack(alignment: .leading, spacing: .ui(2)) {
                    ForEach(plans) { steps($0) }
                    if let parentID = chat.handoffParentChatID, !stepChats.contains(parentID) {
                        caption(L10n.text("Начат из чата", "Started from"))
                        if let parent = model.handoffParentChat(for: chat) { link(parent, symbol: "arrow.turn.up.left") } else { note("switchboard-chat:\(parentID)") }
                    }
                    if let origin = chat.handoffOrigin {
                        caption(L10n.text("Контекст из чата", "Context from chat"))
                        note(origin.conversation.value)
                    }
                    if !next.isEmpty {
                        caption(L10n.text("Продолжение", "Continues in"))
                        ForEach(next) { link($0, symbol: "arrow.right") }
                    }
                }
                .padding(.ui(10))
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(width: .ui(340)).frame(maxHeight: 460).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func stepChatID(_ step: HandoffPlanStep, _ control: HandoffPlanControl) -> String? {
        control.stepChatIDs[step.id.lowercased()] ?? step.completedByChatID
    }

    @ViewBuilder private func steps(_ plan: HandoffPlan) -> some View {
        let control = model.handoffPlanControl(for: plan.id), active = model.planChatIDs
        Text(plan.title).font(.ui(.callout).weight(.semibold)).foregroundStyle(DeskPalette.ink)
            .fixedSize(horizontal: false, vertical: true).padding(.horizontal, .ui(8)).padding(.vertical, .ui(6))
        if let countdown = model.handoffPlanCountdowns[plan.id.lowercased()] {
            HStack(spacing: .ui(8)) {
                Text(L10n.text("Шаг \(countdown.nextStepPosition) через \(countdown.remainingSeconds) с", "Step \(countdown.nextStepPosition) in \(countdown.remainingSeconds)s"))
                    .font(.ui(.callout).monospacedDigit()).foregroundStyle(DeskPalette.ink)
                Spacer(minLength: 0)
                Button(L10n.text("Пауза", "Pause")) { model.pauseHandoffPlanAutoAdvance(planID: countdown.planID, reason: .userPaused) }
                    .buttonStyle(DeskButtonStyle())
            }
            .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
        } else if control.cancelledAt == nil, !plan.isFinished(control: control), control.autoAdvanceEnabled, let paused = control.pausedReason {
            Text(paused.localizedDescription()).font(.ui(.caption)).foregroundStyle(DeskPalette.attentionInk)
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, .ui(8)).padding(.bottom, .ui(4))
        }
        ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
            let status = plan.effectiveStatus(for: step, control: control, activeChatIDs: active)
            let stepChat = stepChatID(step, control).flatMap { id in model.state.chats.first { $0.id == id } }
            let current = stepChat?.id == chat.id
            row(symbol: symbol(status), tint: status == .uncertain ? DeskPalette.attention : DeskPalette.muted,
                title: "\(index + 1). \(step.title)", note: current ? L10n.text("этот чат", "this chat") : nil,
                open: current ? nil : stepChat, dimmed: stepChat == nil)
                .help("\(step.targetProjectName) · \(HandoffPlanPopover.statusLabel(status))")
        }
        Button { details = plan } label: {
            Text(L10n.text("План подробно…", "Plan details…")).font(.ui(.callout)).foregroundStyle(DeskPalette.accentDeep)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, .ui(8)).padding(.vertical, .ui(6)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).pointingHandCursor()
    }

    private func link(_ target: Chat, symbol: String) -> some View {
        let project = target.projectID == chat.projectID ? nil : model.project(target.projectID)?.name
        return row(symbol: symbol, tint: DeskPalette.muted, title: [project, target.title].compactMap { $0 }.joined(separator: ": "), note: nil, open: target)
    }

    @ViewBuilder private func row(symbol: String, tint: Color, title: String, note: String?, open target: Chat?, dimmed: Bool = false) -> some View {
        let label = HStack(alignment: .firstTextBaseline, spacing: .ui(8)) {
            Image(systemName: symbol).font(.ui(.caption)).foregroundStyle(tint).frame(width: .ui(14))
            Text(title).lineLimit(2).foregroundStyle(dimmed ? DeskPalette.muted : DeskPalette.ink)
            Spacer(minLength: 0)
            if let note { Text(note).font(.ui(.caption)).foregroundStyle(DeskPalette.muted).fixedSize() }
        }
        .font(.ui(.callout)).padding(.horizontal, .ui(8)).padding(.vertical, .ui(5)).contentShape(Rectangle())
        if let target {
            Button { close(); Task { await model.openChat(target) } } label: { label }.buttonStyle(ChatPlanRowStyle())
        } else {
            label.accessibilityElement(children: .combine)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text).font(.ui(.caption)).foregroundStyle(DeskPalette.muted).padding(.horizontal, .ui(8)).padding(.top, .ui(10)).padding(.bottom, .ui(2))
    }
    private func note(_ text: String) -> some View {
        Text(text).font(.ui(.caption)).foregroundStyle(DeskPalette.muted).textSelection(.enabled).padding(.horizontal, .ui(8))
    }

    private func symbol(_ status: HandoffPlanEffectiveStepStatus) -> String {
        switch status {
        case .completed: "checkmark"
        case .running, .launching, .preparing: "play.fill"
        case .staged: "arrow.up.right"
        case .uncertain: "exclamationmark.triangle.fill"
        case .skipped: "forward"
        case .cancelled: "xmark"
        case .pending: "circle"
        }
    }
}

private struct ChatPlanRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Row(configuration: configuration) }
    private struct Row: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false
        var body: some View {
            configuration.label
                .background(hovering || configuration.isPressed ? DeskPalette.rowHover : .clear, in: RoundedRectangle(cornerRadius: 7))
                .onHover { hovering = $0 }.pointingHandCursor()
        }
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
                        .toggleStyle(.switch).pointingHandCursor()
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

                    let verifyBuildSteps = remainingSteps.filter { model.projectSupportsVerifyBuild($0.targetProjectID) }
                    if !verifyBuildSteps.isEmpty {
                        let allSkipVerify = verifyBuildSteps.allSatisfy {
                            model.resolvedHandoffStepConfig(for: $0, control: control).skipVerifyBuild
                        }
                        Toggle(isOn: Binding(
                            get: { allSkipVerify },
                            set: { skip in
                                for step in verifyBuildSteps {
                                    model.updatePendingHandoffPlanStepConfig(
                                        planID: plan.id,
                                        stepID: step.id,
                                        skipVerifyBuild: skip,
                                        updateSkipVerifyBuild: true
                                    )
                                }
                            }
                        )) {
                            Label(L10n.text("Без verify build для оставшихся шагов", "Skip verify build for remaining steps"),
                                  systemImage: "hammer")
                                .font(.ui(.caption))
                                .foregroundStyle(DeskPalette.inkSoft)
                        }
                        .toggleStyle(.checkbox).pointingHandCursor()
                        .controlSize(.small)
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
                        let approvedList = remainingSteps.compactMap { step in
                            control.approvedSteps[step.id.lowercased()] ?? control.approvedSteps[step.id]
                        }
                        if let firstApproved = approvedList.first {
                            let allSame = approvedList.allSatisfy {
                                $0.agent == firstApproved.agent
                                    && $0.model == firstApproved.model
                                    && $0.effort == firstApproved.effort
                                    && $0.roleAddOns == firstApproved.roleAddOns
                            }
                            if allSame {
                                let targetProjectID = remainingSteps.first?.targetProjectID
                                let modelLabel = firstApproved.model.map { model.handoffModelTitle($0, for: firstApproved.agent) }
                                    ?? L10n.text("По умолчанию (", "Default (") + model.handoffModelTitle(model.resolvedDefaultModel(firstApproved.agent, project: targetProjectID), for: firstApproved.agent) + ")"
                                let effortLabel: String? = {
                                    if let e = firstApproved.effort {
                                        return model.handoffEffortTitle(e, for: firstApproved.agent)
                                    }
                                    let opts = model.handoffEffortOptions(for: firstApproved.agent, model: firstApproved.model, project: targetProjectID)
                                    guard !opts.isEmpty else { return nil }
                                    return model.handoffEffortTitle(model.resolvedDefaultEffort(firstApproved.agent, project: targetProjectID), for: firstApproved.agent)
                                }()
                                let addOnLabels = (firstApproved.roleAddOns ?? []).compactMap(RoleAddOn.init(rawValue:)).map { $0.title }
                                let summary = ([model.agentName(firstApproved.agent), modelLabel, effortLabel].compactMap { $0 } + addOnLabels).joined(separator: " · ")
                                Text(L10n.text("Модель: ", "Model: ") + summary)
                                    .font(.ui(.caption).weight(.medium))
                                    .foregroundStyle(DeskPalette.inkSoft)
                            } else {
                                Text(L10n.text("Параметры шагов: настроены по шагам", "Step settings: configured per step"))
                                    .font(.ui(.caption).weight(.medium))
                                    .foregroundStyle(DeskPalette.inkSoft)
                            }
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
                        let resolvedConfig = model.resolvedHandoffStepConfig(for: step, control: control)
                        let concrete = model.resolveValidatedHandoffModelAndEffort(
                            agent: resolvedConfig.agent,
                            model: resolvedConfig.model,
                            effort: resolvedConfig.effort,
                            project: step.targetProjectID
                        )
                        let stepModelLabel = model.handoffModelTitle(concrete.model, for: resolvedConfig.agent)
                        let stepEffortLabel = concrete.effort.isEmpty ? nil : model.handoffEffortTitle(concrete.effort, for: resolvedConfig.agent)

                        VStack(alignment: .leading, spacing: .ui(4)) {
                            HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                                Text("\(index + 1). \(step.title)")
                                    .font(.ui(.callout).weight(.medium))
                                    .foregroundStyle(DeskPalette.ink)
                                Spacer(minLength: 0)
                                Text(Self.statusLabel(status))
                                    .font(.ui(.caption2).weight(.medium))
                                    .foregroundStyle(DeskPalette.muted)
                            }
                            HStack(spacing: .ui(6)) {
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
                                if status != .pending || cancelled {
                                    if !stepModelLabel.isEmpty {
                                        Text(stepEffortLabel.map { "\(stepModelLabel) (\($0))" } ?? stepModelLabel)
                                            .font(.ui(.caption2))
                                            .foregroundStyle(DeskPalette.muted)
                                            .lineLimit(1)
                                    }
                                    ForEach(RoleAddOn.allCases.filter { resolvedConfig.effectiveRoleAddOns.contains($0) }) { addOn in
                                        Label(addOn.title, systemImage: addOn.symbol)
                                            .font(.ui(.caption2))
                                            .foregroundStyle(DeskPalette.accentDeep)
                                            .padding(.horizontal, .ui(5))
                                            .padding(.vertical, .ui(1))
                                            .background(DeskPalette.accentWash, in: Capsule())
                                    }
                                }
                                if let sha = step.commitSHA, !sha.isEmpty {
                                    Text(sha)
                                        .font(.ui(.caption2).monospaced())
                                        .foregroundStyle(DeskPalette.muted)
                                }
                            }
                            if !cancelled && status == .pending {
                                HandoffPlanStepInlineControls(
                                    model: model,
                                    planID: plan.id,
                                    step: step,
                                    resolved: resolvedConfig
                                )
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

    static func statusLabel(_ status: HandoffPlanEffectiveStepStatus) -> String {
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

/// Compact inline per-step model, reasoning effort, and add-on controls for a `pending` step in `HandoffPlanPopover`.
private struct HandoffPlanStepInlineControls: View {
    @ObservedObject var model: DeskModel
    let planID: String
    let step: HandoffPlanStep
    let resolved: ResolvedHandoffStepConfig

    var body: some View {
        let modelOpts = model.handoffModelOptions(for: resolved.agent)
        let defaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(resolved.agent, project: step.targetProjectID), for: resolved.agent)
        let modelSelectOptions: [DeskSelectOption<String>] = [
            DeskSelectOption(
                value: "",
                title: defaultModelName.isEmpty
                    ? L10n.text("По умолчанию", "Default")
                    : L10n.text("По умолч. (\(defaultModelName))", "Default (\(defaultModelName))")
            )
        ] + modelOpts.map { DeskSelectOption(value: $0.id, title: $0.title) }

        let effortOpts = model.handoffEffortOptions(for: resolved.agent, model: resolved.model, project: step.targetProjectID)
        let defaultEffortName = model.handoffEffortTitle(
            model.resolveValidatedHandoffModelAndEffort(
                agent: resolved.agent,
                model: resolved.model,
                effort: nil,
                project: step.targetProjectID
            ).effort,
            for: resolved.agent
        )
        let effortSelectOptions: [DeskSelectOption<String>] = [
            DeskSelectOption(
                value: "",
                title: defaultEffortName.isEmpty
                    ? L10n.text("По умолчанию", "Default")
                    : L10n.text("По умолч. (\(defaultEffortName))", "Default (\(defaultEffortName))")
            )
        ] + effortOpts.map { DeskSelectOption(value: $0.id, title: $0.title) }

        VStack(alignment: .leading, spacing: .ui(4)) {
            HStack(spacing: .ui(6)) {
                DeskSelect(
                    title: L10n.text("Модель", "Model"),
                    selection: Binding(
                        get: { resolved.model ?? "" },
                        set: { next in
                            model.updatePendingHandoffPlanStepConfig(
                                planID: planID,
                                stepID: step.id,
                                model: next.isEmpty ? nil : next,
                                updateModel: true
                            )
                        }
                    ),
                    options: modelSelectOptions
                )
                if !effortOpts.isEmpty {
                    DeskSelect(
                        title: L10n.text("Рассуждение", "Reasoning"),
                        selection: Binding(
                            get: { resolved.effort ?? "" },
                            set: { next in
                                model.updatePendingHandoffPlanStepConfig(
                                    planID: planID,
                                    stepID: step.id,
                                    effort: next.isEmpty ? nil : next,
                                    updateEffort: true
                                )
                            }
                        ),
                        options: effortSelectOptions
                    )
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: .ui(10)) {
                ForEach(RoleAddOn.allCases) { addOn in
                    Toggle(isOn: Binding(
                        get: { resolved.effectiveRoleAddOns.contains(addOn) },
                        set: { enabled in
                            var next = resolved.effectiveRoleAddOns
                            if enabled { next.insert(addOn) } else { next.remove(addOn) }
                            let canonical = RoleAddOn.allCases.filter(next.contains).map(\.rawValue)
                            model.updatePendingHandoffPlanStepConfig(
                                planID: planID,
                                stepID: step.id,
                                roleAddOns: canonical,
                                updateRoleAddOns: true
                            )
                        }
                    )) {
                        Label(addOn.title, systemImage: addOn.symbol)
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.inkSoft)
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .controlSize(.small)
                }
                if model.projectSupportsVerifyBuild(step.targetProjectID) {
                    Toggle(isOn: Binding(
                        get: { resolved.skipVerifyBuild },
                        set: { skip in
                            model.updatePendingHandoffPlanStepConfig(
                                planID: planID,
                                stepID: step.id,
                                skipVerifyBuild: skip,
                                updateSkipVerifyBuild: true
                            )
                        }
                    )) {
                        Label(L10n.text("Без verify build", "Skip verify build"), systemImage: "hammer")
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.inkSoft)
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .controlSize(.small)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.top, .ui(2))
    }
}

private struct HandoffPlanStepReviewDraft: Equatable {
    var model: String
    var effort: String
    var roleAddOns: Set<RoleAddOn>
    var hasExplicitAddOns: Bool
    var skipVerifyBuild: Bool
}

/// Read-only review sheet required on macOS before opting into `autoAdvance` or re-approving after
/// `planModified`, `proposalMismatch`, or `roleChanged`. Shows full prompts, acceptance criteria,
/// target project, agent, effective role, per-step model/effort/add-ons, and worktree setting for every remaining step.
private struct HandoffPlanAutoAdvanceReviewSheet: View {
    @ObservedObject var model: DeskModel
    let plan: HandoffPlan
    let chat: Chat
    let isReapproving: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var selectedAgent: AgentConnectionID
    @State private var selectedModel: String
    @State private var selectedEffort: String
    @State private var stepDrafts: [String: HandoffPlanStepReviewDraft]
    @State private var openChatAfterAutoLaunch: Bool

    init(model: DeskModel, plan: HandoffPlan, chat: Chat, isReapproving: Bool) {
        self.model = model
        self.plan = plan
        self.chat = chat
        self.isReapproving = isReapproving
        let control = model.handoffPlanControl(for: plan.id)
        let remaining = model.remainingStepsForAutoAdvanceReview(plan: plan)
        let firstProjectID = remaining.first?.targetProjectID ?? chat.projectID
        let firstResolved = remaining.first.map { model.resolvedHandoffStepConfig(for: $0, control: control) }
        let initialAgent = firstResolved?.agent ?? model.defaultHandoffAgent()

        let fallbackModel: String
        let fallbackEffort: String
        if let firstResolved, (firstResolved.model != nil || firstResolved.effort != nil || firstResolved.hasManualModelOverride || firstResolved.hasManualEffortOverride) {
            fallbackModel = firstResolved.model ?? ""
            fallbackEffort = firstResolved.effort ?? ""
        } else if chat.nativeSession?.connection == initialAgent {
            let modelOpts = model.handoffModelOptions(for: initialAgent)
            let chatModel = HandoffPlanAutoAdvance.normalizedSelection(chat.model)
            let validChatModel = chatModel.flatMap { candidate in modelOpts.contains(where: { $0.id == candidate }) ? candidate : nil }
            fallbackModel = validChatModel ?? ""
            let effectiveModel = validChatModel ?? model.resolvedDefaultModel(initialAgent, project: firstProjectID)
            let allowedEfforts = model.allowedHandoffEfforts(for: initialAgent, modelID: effectiveModel)
            let chatEffort = HandoffPlanAutoAdvance.normalizedSelection(chat.effort)
            fallbackEffort = chatEffort.flatMap { allowedEfforts.contains($0) ? $0 : nil } ?? ""
        } else {
            fallbackModel = ""
            fallbackEffort = ""
        }

        var drafts: [String: HandoffPlanStepReviewDraft] = [:]
        for step in remaining {
            let key = step.id.lowercased()
            let resolved = model.resolvedHandoffStepConfig(for: step, control: control, fallbackAgent: initialAgent)
            let hasStepPreference = resolved.hasManualModelOverride
                || resolved.hasManualEffortOverride
                || control.approvedSteps[key] != nil
                || step.model != nil
                || step.effort != nil
            drafts[key] = HandoffPlanStepReviewDraft(
                model: hasStepPreference ? (resolved.model ?? "") : fallbackModel,
                effort: hasStepPreference ? (resolved.effort ?? "") : fallbackEffort,
                roleAddOns: resolved.effectiveRoleAddOns,
                hasExplicitAddOns: resolved.roleAddOns != nil,
                skipVerifyBuild: resolved.skipVerifyBuild
            )
        }

        _selectedAgent = State(initialValue: initialAgent)
        _selectedModel = State(initialValue: fallbackModel)
        _selectedEffort = State(initialValue: fallbackEffort)
        _stepDrafts = State(initialValue: drafts)
        _openChatAfterAutoLaunch = State(initialValue: control.autoAdvanceOpenChat)
    }

    private func reconcileSelection(projectID: UUID?, remaining: [HandoffPlanStep]) {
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
        for step in remaining {
            let key = step.id.lowercased()
            guard var draft = stepDrafts[key] else { continue }
            if !draft.model.isEmpty && !modelOpts.contains(where: { $0.id == draft.model }) {
                draft.model = ""
            }
            let stepEffortOpts = model.handoffEffortOptions(
                for: selectedAgent,
                model: draft.model.isEmpty ? nil : draft.model,
                project: step.targetProjectID
            )
            if !draft.effort.isEmpty && !stepEffortOpts.contains(where: { $0.id == draft.effort }) {
                draft.effort = ""
            }
            stepDrafts[key] = draft
        }
    }

    private func applyModelToAll(_ newModel: String, remaining: [HandoffPlanStep]) {
        for step in remaining {
            let key = step.id.lowercased()
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(model: "", effort: "", roleAddOns: [], hasExplicitAddOns: false, skipVerifyBuild: false)
            draft.model = newModel
            let opts = model.handoffEffortOptions(for: selectedAgent, model: newModel.isEmpty ? nil : newModel, project: step.targetProjectID)
            if !draft.effort.isEmpty && !opts.contains(where: { $0.id == draft.effort }) {
                draft.effort = ""
            }
            stepDrafts[key] = draft
        }
    }

    private func applyEffortToAll(_ newEffort: String, remaining: [HandoffPlanStep]) {
        for step in remaining {
            let key = step.id.lowercased()
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(model: "", effort: "", roleAddOns: [], hasExplicitAddOns: false, skipVerifyBuild: false)
            let opts = model.handoffEffortOptions(for: selectedAgent, model: draft.model.isEmpty ? nil : draft.model, project: step.targetProjectID)
            if newEffort.isEmpty || opts.contains(where: { $0.id == newEffort }) {
                draft.effort = newEffort
                stepDrafts[key] = draft
            }
        }
    }

    private func applyAddOnToAll(_ addOn: RoleAddOn, enabled: Bool, remaining: [HandoffPlanStep]) {
        for step in remaining {
            let key = step.id.lowercased()
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(model: "", effort: "", roleAddOns: [], hasExplicitAddOns: true, skipVerifyBuild: false)
            if enabled { draft.roleAddOns.insert(addOn) } else { draft.roleAddOns.remove(addOn) }
            draft.hasExplicitAddOns = true
            stepDrafts[key] = draft
        }
    }

    private func applySkipVerifyBuildToAll(_ skip: Bool, remaining: [HandoffPlanStep]) {
        for step in remaining where model.projectSupportsVerifyBuild(step.targetProjectID) {
            let key = step.id.lowercased()
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(model: "", effort: "", roleAddOns: [], hasExplicitAddOns: false, skipVerifyBuild: skip)
            draft.skipVerifyBuild = skip
            stepDrafts[key] = draft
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
                "Проверь промпты, проекты, роли, модели, рассуждение и доступы всех оставшихся шагов. Настройки ниже можно задать для всех шагов сразу или по отдельности для каждого шага.",
                "Review the prompts, projects, roles, models, reasoning, and add-ons of all remaining steps. You can apply defaults to all steps below or customize each step individually."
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
                        title: L10n.text("Модель (всем)", "Model (all)"),
                        selection: Binding(
                            get: { selectedModel },
                            set: { next in
                                selectedModel = next
                                applyModelToAll(next, remaining: remaining)
                            }
                        ),
                        options: modelSelectOptions
                    )
                    if !effortOpts.isEmpty {
                        DeskSelect(
                            title: L10n.text("Рассуждение (всем)", "Reasoning (all)"),
                            selection: Binding(
                                get: { selectedEffort },
                                set: { next in
                                    selectedEffort = next
                                    applyEffortToAll(next, remaining: remaining)
                                }
                            ),
                            options: effortSelectOptions
                        )
                    }
                    Spacer(minLength: 0)
                }
                HStack(spacing: .ui(12)) {
                    ForEach(RoleAddOn.allCases) { addOn in
                        let allEnabled = !remaining.isEmpty && remaining.allSatisfy { step in
                            stepDrafts[step.id.lowercased()]?.roleAddOns.contains(addOn) == true
                        }
                        Toggle(isOn: Binding(
                            get: { allEnabled },
                            set: { enabled in applyAddOnToAll(addOn, enabled: enabled, remaining: remaining) }
                        )) {
                            Label(addOn.title + L10n.text(" (всем)", " (all)"), systemImage: addOn.symbol)
                                .font(.ui(.caption))
                                .foregroundStyle(DeskPalette.ink)
                        }
                        .toggleStyle(.checkbox).pointingHandCursor()
                    }
                    let verifyBuildSteps = remaining.filter { model.projectSupportsVerifyBuild($0.targetProjectID) }
                    if !verifyBuildSteps.isEmpty {
                        let allSkipVerify = verifyBuildSteps.allSatisfy { step in
                            stepDrafts[step.id.lowercased()]?.skipVerifyBuild == true
                        }
                        Toggle(isOn: Binding(
                            get: { allSkipVerify },
                            set: { skip in applySkipVerifyBuildToAll(skip, remaining: remaining) }
                        )) {
                            Label(L10n.text("Без verify build (всем)", "Skip verify build (all)"), systemImage: "hammer")
                                .font(.ui(.caption))
                                .foregroundStyle(DeskPalette.ink)
                        }
                        .toggleStyle(.checkbox).pointingHandCursor()
                    }
                    Spacer(minLength: 0)
                    Toggle(L10n.text("Открывать чат после автозапуска", "Open chat after auto-launch"), isOn: $openChatAfterAutoLaunch)
                        .toggleStyle(.checkbox).pointingHandCursor()
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.ink)
                }
            }
            .onChange(of: selectedAgent) { _, _ in
                reconcileSelection(projectID: firstProjectID, remaining: remaining)
            }
            .onChange(of: selectedModel) { _, _ in
                reconcileSelection(projectID: firstProjectID, remaining: remaining)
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
                        let stepKey = step.id.lowercased()
                        let position = (plan.stepIndex(id: step.id) ?? 0) + 1
                        let targetProject = model.state.projects.first { $0.id == step.targetProjectID && !$0.isRemoved }
                        let effectiveRole = targetProject?.chatRole(model.roleCatalog)
                        let isOperator = effectiveRole?.id == AgentRoleID.fullOperator || effectiveRole?.profile.effective.isUnrestricted == true
                        let draft = stepDrafts[stepKey] ?? HandoffPlanStepReviewDraft(
                            model: selectedModel,
                            effort: selectedEffort,
                            roleAddOns: targetProject.map(DeskModel.projectAddOns) ?? [],
                            hasExplicitAddOns: false,
                            skipVerifyBuild: false
                        )
                        let stepDefaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(selectedAgent, project: step.targetProjectID), for: selectedAgent)
                        let stepModelSelectOptions: [DeskSelectOption<String>] = [
                            DeskSelectOption(
                                value: "",
                                title: stepDefaultModelName.isEmpty
                                    ? L10n.text("По умолчанию", "Default")
                                    : L10n.text("По умолч. (\(stepDefaultModelName))", "Default (\(stepDefaultModelName))")
                            )
                        ] + modelOpts.map { DeskSelectOption(value: $0.id, title: $0.title) }
                        let stepEffortOpts = model.handoffEffortOptions(
                            for: selectedAgent,
                            model: draft.model.isEmpty ? nil : draft.model,
                            project: step.targetProjectID
                        )
                        let stepDefaultEffortName = model.handoffEffortTitle(
                            model.resolveValidatedHandoffModelAndEffort(
                                agent: selectedAgent,
                                model: draft.model.isEmpty ? nil : draft.model,
                                effort: nil,
                                project: step.targetProjectID
                            ).effort,
                            for: selectedAgent
                        )
                        let stepEffortSelectOptions: [DeskSelectOption<String>] = [
                            DeskSelectOption(
                                value: "",
                                title: stepDefaultEffortName.isEmpty
                                    ? L10n.text("По умолчанию", "Default")
                                    : L10n.text("По умолч. (\(stepDefaultEffortName))", "Default (\(stepDefaultEffortName))")
                            )
                        ] + stepEffortOpts.map { DeskSelectOption(value: $0.id, title: $0.title) }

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
                                Text(L10n.text("Роль: ", "Role: ") + (effectiveRole?.title ?? L10n.text("неизвестна", "unknown")))
                                    .foregroundStyle(isOperator ? DeskPalette.attentionInk : DeskPalette.muted)
                            }
                            .font(.ui(.caption))
                            .foregroundStyle(DeskPalette.muted)

                            HStack(spacing: .ui(8)) {
                                DeskSelect(
                                    title: L10n.text("Модель", "Model"),
                                    selection: Binding(
                                        get: { draft.model },
                                        set: { next in
                                            var updated = draft
                                            updated.model = next
                                            let nextEfforts = model.handoffEffortOptions(
                                                for: selectedAgent,
                                                model: next.isEmpty ? nil : next,
                                                project: step.targetProjectID
                                            )
                                            if !updated.effort.isEmpty && !nextEfforts.contains(where: { $0.id == updated.effort }) {
                                                updated.effort = ""
                                            }
                                            stepDrafts[stepKey] = updated
                                        }
                                    ),
                                    options: stepModelSelectOptions
                                )
                                if !stepEffortOpts.isEmpty {
                                    DeskSelect(
                                        title: L10n.text("Рассуждение", "Reasoning"),
                                        selection: Binding(
                                            get: { draft.effort },
                                            set: { next in
                                                var updated = draft
                                                updated.effort = next
                                                stepDrafts[stepKey] = updated
                                            }
                                        ),
                                        options: stepEffortSelectOptions
                                    )
                                }
                                Spacer(minLength: 0)
                            }

                            HStack(spacing: .ui(10)) {
                                ForEach(RoleAddOn.allCases) { addOn in
                                    Toggle(isOn: Binding(
                                        get: { draft.roleAddOns.contains(addOn) },
                                        set: { enabled in
                                            var updated = draft
                                            if enabled { updated.roleAddOns.insert(addOn) } else { updated.roleAddOns.remove(addOn) }
                                            updated.hasExplicitAddOns = true
                                            stepDrafts[stepKey] = updated
                                        }
                                    )) {
                                        Label(addOn.title, systemImage: addOn.symbol)
                                            .font(.ui(.caption))
                                            .foregroundStyle(DeskPalette.inkSoft)
                                    }
                                    .toggleStyle(.checkbox).pointingHandCursor()
                                    .controlSize(.small)
                                }
                                if model.projectSupportsVerifyBuild(step.targetProjectID) {
                                    Toggle(isOn: Binding(
                                        get: { draft.skipVerifyBuild },
                                        set: { skip in
                                            var updated = draft
                                            updated.skipVerifyBuild = skip
                                            stepDrafts[stepKey] = updated
                                        }
                                    )) {
                                        Label(L10n.text("Без verify build", "Skip verify build"), systemImage: "hammer")
                                            .font(.ui(.caption))
                                            .foregroundStyle(DeskPalette.inkSoft)
                                    }
                                    .toggleStyle(.checkbox).pointingHandCursor()
                                    .controlSize(.small)
                                }
                                Spacer(minLength: 0)
                            }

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
            .frame(maxHeight: 380)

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
                    var perStep: [String: HandoffPlanStepSelectionInput] = [:]
                    for step in remaining {
                        let key = step.id.lowercased()
                        if let draft = stepDrafts[key] {
                            let canonicalAddOns: [String]? = draft.hasExplicitAddOns
                                ? RoleAddOn.allCases.filter(draft.roleAddOns.contains).map(\.rawValue)
                                : nil
                            perStep[key] = HandoffPlanStepSelectionInput(
                                agent: selectedAgent,
                                model: draft.model.isEmpty ? nil : draft.model,
                                effort: draft.effort.isEmpty ? nil : draft.effort,
                                roleAddOns: canonicalAddOns,
                                skipVerifyBuild: model.projectSupportsVerifyBuild(step.targetProjectID) ? draft.skipVerifyBuild : nil
                            )
                        }
                    }
                    let failure: HandoffPlanPauseReason?
                    if isReapproving {
                        failure = model.reapproveAndResumeHandoffPlanAutoAdvance(
                            planID: plan.id,
                            agent: selectedAgent,
                            model: chosenModel,
                            effort: chosenEffort,
                            stepSelections: perStep,
                            openChat: openChatAfterAutoLaunch,
                            currentChatID: chat.id
                        )
                    } else {
                        failure = model.enableHandoffPlanAutoAdvance(
                            planID: plan.id,
                            agent: selectedAgent,
                            model: chosenModel,
                            effort: chosenEffort,
                            stepSelections: perStep,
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
        .frame(width: 620)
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
    @State private var selectedAgent: AgentConnectionID
    @State private var selectedModel: String
    @State private var selectedEffort: String
    @State private var selectedAddOns: Set<RoleAddOn>
    @State private var didChangeConfig: Bool = false

    init(model: DeskModel, plan: HandoffPlan, step: HandoffPlanStep) {
        self.model = model
        self.plan = plan
        self.step = step
        let control = model.handoffPlanControl(for: plan.id)
        let resolved = model.resolvedHandoffStepConfig(for: step, control: control)
        _title = State(initialValue: step.title)
        _targetProjectID = State(initialValue: step.targetProjectID)
        _prompt = State(initialValue: step.prompt)
        _acceptanceCriteria = State(initialValue: step.acceptanceCriteria ?? "")
        _useWorktree = State(initialValue: step.useWorktree)
        _selectedAgent = State(initialValue: resolved.agent)
        _selectedModel = State(initialValue: resolved.model ?? "")
        _selectedEffort = State(initialValue: resolved.effort ?? "")
        _selectedAddOns = State(initialValue: resolved.effectiveRoleAddOns)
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

        let modelOpts = model.handoffModelOptions(for: selectedAgent)
        let defaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(selectedAgent, project: targetProjectID), for: selectedAgent)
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
            project: targetProjectID
        )
        let defaultEffortName = model.handoffEffortTitle(
            model.resolveValidatedHandoffModelAndEffort(
                agent: selectedAgent,
                model: selectedModel.isEmpty ? nil : selectedModel,
                effort: nil,
                project: targetProjectID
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
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .font(.ui(.callout))
                    .foregroundStyle(DeskPalette.ink)
                Spacer(minLength: 0)
            }

            HStack(spacing: .ui(10)) {
                DeskSelect(
                    title: L10n.text("Модель", "Model"),
                    selection: Binding(
                        get: { selectedModel },
                        set: { next in
                            selectedModel = next
                            didChangeConfig = true
                            let nextEfforts = model.handoffEffortOptions(for: selectedAgent, model: next.isEmpty ? nil : next, project: targetProjectID)
                            if !selectedEffort.isEmpty && !nextEfforts.contains(where: { $0.id == selectedEffort }) {
                                selectedEffort = ""
                            }
                        }
                    ),
                    options: modelSelectOptions
                )
                if !effortOpts.isEmpty {
                    DeskSelect(
                        title: L10n.text("Рассуждение", "Reasoning"),
                        selection: Binding(
                            get: { selectedEffort },
                            set: { next in
                                selectedEffort = next
                                didChangeConfig = true
                            }
                        ),
                        options: effortSelectOptions
                    )
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: .ui(12)) {
                ForEach(RoleAddOn.allCases) { addOn in
                    Toggle(isOn: Binding(
                        get: { selectedAddOns.contains(addOn) },
                        set: { enabled in
                            if enabled { selectedAddOns.insert(addOn) } else { selectedAddOns.remove(addOn) }
                            didChangeConfig = true
                        }
                    )) {
                        Label(addOn.title, systemImage: addOn.symbol)
                            .font(.ui(.callout))
                            .foregroundStyle(DeskPalette.ink)
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                }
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
                        if didChangeConfig {
                            let canonicalAddOns = RoleAddOn.allCases.filter(selectedAddOns.contains).map(\.rawValue)
                            _ = model.updatePendingHandoffPlanStepConfig(
                                planID: plan.id,
                                stepID: step.id,
                                model: selectedModel.isEmpty ? nil : selectedModel,
                                updateModel: true,
                                effort: selectedEffort.isEmpty ? nil : selectedEffort,
                                updateEffort: true,
                                roleAddOns: canonicalAddOns,
                                updateRoleAddOns: true
                            )
                        }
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
