import SwiftUI
import AgentContract
import AppCore
import AppTranscript

/// Top strip shown in both step chats (`chat.handoffPlanRef != nil`) and creator chats (`plan.sourceChatID == chat.id`),
/// one line per plan: progress and the current step. Both open the popover with every step, the parent chat, Cancel, Restore,
/// `.uncertain` recovery, and manual fallback.
struct HandoffPlanBar: View {
    @ObservedObject var model: WorkspaceModel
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
    @ObservedObject var model: WorkspaceModel
    let plan: HandoffPlan
    let chat: Chat
    @Binding var isPopoverPresented: Bool

    var body: some View {
        let control = model.handoffPlanControl(for: plan.id)
        let activeChatIDs = Set(model.activeChats.lazy.filter { !$0.isScheduledRecord }.map(\.id))
        let completed = plan.completedCount(control: control)
        let cancelled = control.cancelledAt != nil, withdrawn = control.isWithdrawn
        let finished = plan.isFinished(control: control)
        let countdown = model.handoffPlanCountdowns[plan.id.lowercased()]

        // Two long names share the room equally; a short one leaves the rest to the other.
        HStack(spacing: .ui(6)) {
            Button {
                isPopoverPresented.toggle()
            } label: {
                HStack(spacing: .ui(5)) {
                    Image(systemName: cancelled ? "xmark.circle" : withdrawn ? "archivebox" : "list.number")
                        .font(.ui(.caption2).weight(.semibold))
                        .foregroundStyle(withdrawn ? AppPalette.muted : AppPalette.accentDeep)
                    Text(plan.title)
                        .font(.ui(.caption).weight(.semibold))
                        .foregroundStyle(AppPalette.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(cancelled
                         ? L10n.text("отменён", "cancelled")
                         : plan.isReplaced(control: control) ? L10n.text("заменён", "replaced")
                         : withdrawn ? L10n.text("закрыт", "closed")
                         : "\(completed)/\(plan.steps.count)")
                        .font(.ui(.caption2).weight(.medium))
                        .foregroundStyle(withdrawn ? AppPalette.muted : AppPalette.accentDeep)
                        .padding(.horizontal, .ui(5))
                        .padding(.vertical, .ui(1))
                        .background(withdrawn ? AppPalette.subtle : AppPalette.accentWash, in: Capsule())
                        .fixedSize()
                    if !withdrawn && model.usesPlanBranch(plan) {
                        Text(HandoffPlanPopover.planBranchTitle)
                            .lineLimit(1)
                            .font(.ui(.caption2).weight(.medium))
                            .foregroundStyle(AppPalette.accentDeep)
                            .padding(.horizontal, .ui(5))
                            .padding(.vertical, .ui(1))
                            .background(AppPalette.accentWash, in: Capsule())
                            // Cut only when a countdown leaves no room for it in a narrow window.
                            .layoutPriority(1)
                            .help(plan.planBranch.map { HandoffPlanPopover.planBranchTitle + ": " + $0 } ?? HandoffPlanPopover.planBranchHint)
                    }
                    if !withdrawn && !finished && (control.autoAdvanceEnabled || control.pausedReason == .narrowAccessBlocked) {
                        if let paused = control.pausedReason, paused == .queuedWaiting {
                            Text(QueuedPlanCard.badge)
                                .font(.ui(.caption2).weight(.medium))
                                .foregroundStyle(AppPalette.accentDeep)
                                .padding(.horizontal, .ui(5))
                                .padding(.vertical, .ui(1))
                                .background(AppPalette.accentWash, in: Capsule())
                                .fixedSize()
                                .help(paused.localizedDescription())
                        } else if let paused = control.pausedReason {
                            Text(L10n.text("Пауза", "Paused"))
                                .font(.ui(.caption2).weight(.medium))
                                .foregroundStyle(AppPalette.attentionInk)
                                .padding(.horizontal, .ui(5))
                                .padding(.vertical, .ui(1))
                                .background(AppPalette.attentionWash, in: Capsule())
                                .fixedSize()
                                .help(paused.localizedDescription())
                        } else {
                            Text(L10n.text("Авто", "Auto"))
                                .font(.ui(.caption2).weight(.medium))
                                .foregroundStyle(AppPalette.positive)
                                .padding(.horizontal, .ui(5))
                                .padding(.vertical, .ui(1))
                                .background(AppPalette.subtle, in: Capsule())
                                .fixedSize()
                        }
                    }
                    Image(systemName: "chevron.down")
                        .font(.ui(.caption2))
                        .foregroundStyle(AppPalette.muted)
                        .fixedSize()
                }
                .padding(.horizontal, .ui(8))
                .padding(.vertical, .ui(3))
                .background(AppPalette.subtle, in: Capsule())
            }
            .buttonStyle(.plain)
            .pointingHandCursor()
            .help(plan.title + "\n" + L10n.text("Открыть детали плана хендоффов", "Open handoff plan details"))
            .popover(isPresented: $isPopoverPresented, arrowEdge: .bottom) {
                HandoffPlanPopover(model: model, plan: plan, chat: chat)
            }

            if chat.isLaunchedByCoordinator, chat.handoffPlanRef?.planID.lowercased() == plan.id.lowercased() { CoordinatorOriginBadge() }

            if let countdown {
                HStack(spacing: .ui(6)) {
                    Image(systemName: "timer")
                        .font(.ui(.caption2).weight(.semibold))
                        .foregroundStyle(AppPalette.accentDeep)
                    Text(L10n.text(
                        "Шаг \(countdown.nextStepPosition) через \(countdown.remainingSeconds) с",
                        "Step \(countdown.nextStepPosition) in \(countdown.remainingSeconds)s"
                    ))
                    .font(.ui(.caption).weight(.semibold).monospacedDigit())
                    .foregroundStyle(AppPalette.ink)
                    Button(L10n.text("Пауза", "Pause")) {
                        model.pauseHandoffPlanAutoAdvance(planID: countdown.planID, reason: .userPaused)
                    }
                    .buttonStyle(.plain)
                    .font(.ui(.caption2).weight(.semibold))
                    .foregroundStyle(AppPalette.accentDeep)
                    .pointingHandCursor()
                }
                .padding(.horizontal, .ui(8))
                .padding(.vertical, .ui(3))
                .background(AppPalette.accentWash, in: Capsule())
                .overlay(Capsule().strokeBorder(AppPalette.accent, lineWidth: 1))
                .fixedSize()
                .help(countdownTooltip(countdown))
            }

            if let index = plan.highlightedStepIndex(chat: chat, control: control, activeChatIDs: activeChatIDs) {
                let step = plan.steps[index]
                let status = plan.effectiveStatus(for: step, control: control, activeChatIDs: activeChatIDs)
                Button {
                    isPopoverPresented.toggle()
                } label: {
                    HStack(spacing: .ui(4)) {
                        Image(systemName: stepIcon(status, step.result))
                            .font(.ui(.caption2))
                            .foregroundStyle(stepColor(status, step.result))
                        Text(L10n.text("Шаг \(index + 1): \(step.title)", "Step \(index + 1): \(step.title)"))
                            .font(.ui(.caption).weight(.medium))
                            .foregroundStyle(AppPalette.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .padding(.horizontal, .ui(8))
                    .padding(.vertical, .ui(3))
                    .background(AppPalette.accentWash, in: Capsule())
                }
                .buttonStyle(.plain)
                .pointingHandCursor()
                .help("\(index + 1). \(step.title) (\(step.targetProjectName)) · \(HandoffPlanPopover.statusLabel(status, step.result))")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stepIcon(_ status: HandoffPlanEffectiveStepStatus, _ result: HandoffPlanStepResult?) -> String {
        switch status {
        case .completed: result == .notDone ? "exclamationmark.circle" : "checkmark.circle.fill"
        case .running, .launching, .preparing: "play.circle.fill"
        case .staged: "arrow.up.right.circle.fill"
        case .uncertain: "exclamationmark.triangle.fill"
        case .skipped: "forward.circle"
        case .cancelled: "xmark.circle"
        case .pending: "circle"
        }
    }

    private func stepColor(_ status: HandoffPlanEffectiveStepStatus, _ result: HandoffPlanStepResult?) -> Color {
        switch status {
        case .completed: result == .notDone ? AppPalette.attention : AppPalette.positive
        case .running, .launching, .preparing: AppPalette.accent
        case .staged: AppPalette.accentDeep
        case .uncertain: AppPalette.attention
        case .skipped, .cancelled, .pending: AppPalette.muted
        }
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

/// The open chat's handoff plan after its title in the toolbar; a click opens the steps and the related chats.
struct ToolbarPlanChip: View {
    @ObservedObject var model: WorkspaceModel
    let chat: Chat
    let width: CGFloat
    /// The toolbar's own zoom, which stops where its fixed height ends.
    let scale: CGFloat
    @State private var showing = false
    @State private var chosenPlanID: String?

    struct Summary: Equatable {
        let progress: String, short: String, title: String
        var status: String?
        var paused = false
    }

    /// The first plan still at work; without one, the chat's own.
    @MainActor static func plan(_ plans: [HandoffPlan], _ model: WorkspaceModel) -> HandoffPlan? {
        plans.first { plan in
            let control = model.handoffPlanControl(for: plan.id)
            return !control.isWithdrawn && control.cancelledAt == nil && !plan.isFinished(control: control)
        } ?? plans.first
    }

    @MainActor static func summary(_ plan: HandoffPlan, chat: Chat, model: WorkspaceModel) -> Summary {
        let control = model.handoffPlanControl(for: plan.id), total = plan.steps.count
        let closed = control.cancelledAt != nil ? L10n.text("План отменён", "Plan cancelled")
            : plan.isReplaced(control: control) ? L10n.text("План заменён", "Plan replaced")
            : control.isWithdrawn ? L10n.text("План закрыт", "Plan closed") : nil
        if let closed { return Summary(progress: closed, short: closed, title: plan.title) }
        let activeChatIDs = Set(model.activeChats.lazy.filter { !$0.isScheduledRecord }.map(\.id))
        guard let index = plan.highlightedStepIndex(chat: chat, control: control, activeChatIDs: activeChatIDs) else {
            let done = plan.completedCount(control: control)
            return Summary(progress: L10n.text("План: \(done) из \(total)", "Plan: \(done) of \(total)"), short: "\(done)/\(total)", title: plan.title)
        }
        var summary = Summary(progress: L10n.text("Шаг \(index + 1) из \(total)", "Step \(index + 1) of \(total)"), short: "\(index + 1)/\(total)", title: plan.steps[index].title)
        if control.autoAdvanceEnabled, !plan.isFinished(control: control) {
            let queued = control.pausedReason == .queuedWaiting
            summary.paused = control.pausedReason != nil && !queued
            summary.status = queued ? QueuedPlanCard.badge : summary.paused ? L10n.text("Пауза", "Paused") : "Auto"
        }
        return summary
    }

    /// The room for the whole text. Without the countdown, whose ticks must not lay out the toolbar.
    @MainActor static func naturalWidth(_ model: WorkspaceModel, _ chat: Chat, scale: CGFloat) -> CGFloat {
        guard let plan = plan(model.handoffPlans(forChat: chat), model) else { return 0 }
        let summary = summary(plan, chat: chat, model: model)
        let text = ([summary.progress, summary.title] + [summary.status].compactMap { $0 }).joined(separator: " · ")
        return ceil((text as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: fontSize(scale), weight: .medium)]).width) + 52 * scale
    }
    private static func fontSize(_ scale: CGFloat) -> CGFloat { (11.5 * scale).rounded() }

    var body: some View {
        let plans = model.handoffPlans(forChat: chat)
        if let plan = Self.plan(plans, model) {
            let summary = Self.summary(plan, chat: chat, model: model)
            let countdown = model.handoffPlanCountdowns[plan.id.lowercased()]
            let roomy = width >= 190 * scale
            Button { showing.toggle() } label: {
                HStack(spacing: 5 * scale) {
                    Image(systemName: "list.number").foregroundStyle(AppPalette.accentDeep)
                    if let countdown {
                        Text(L10n.text("Шаг \(countdown.nextStepPosition) через \(countdown.remainingSeconds) с", "Step \(countdown.nextStepPosition) in \(countdown.remainingSeconds)s"))
                            .monospacedDigit().foregroundStyle(AppPalette.accentDeep).fixedSize()
                    } else {
                        Text(roomy ? summary.progress : summary.short).foregroundStyle(AppPalette.ink).lineLimit(1).layoutPriority(1)
                    }
                    if roomy {
                        Text(verbatim: "· " + summary.title).lineLimit(1).truncationMode(.tail)
                        if countdown == nil, let status = summary.status {
                            Text(verbatim: "· " + status).foregroundStyle(summary.paused ? AppPalette.attentionInk : AppPalette.positive).fixedSize()
                        }
                    }
                }
                .font(.system(size: Self.fontSize(scale), weight: .medium)).foregroundStyle(AppPalette.inkSoft)
                .padding(.horizontal, 10 * scale).padding(.vertical, 3 * scale)
                .background(AppPalette.subtle, in: Capsule()).contentShape(Capsule())
            }
            .buttonStyle(PointerButtonStyle(base: .plain))
            .frame(maxWidth: width, alignment: .leading)
            .help(plan.title + "\n" + ([summary.progress, summary.title] + [summary.status].compactMap { $0 }).joined(separator: " · ") + "\n"
                  + L10n.text("Открыть шаги плана и связанные чаты", "Open the plan’s steps and related chats"))
            .accessibilityLabel(([summary.progress, summary.title] + [summary.status].compactMap { $0 }).joined(separator: ", "))
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                let shown = plans.first { $0.id == chosenPlanID } ?? plan
                VStack(alignment: .leading, spacing: 0) {
                    if plans.count > 1 {
                        AppSelect(title: L10n.text("План", "Plan"), selection: Binding(get: { shown.id }, set: { chosenPlanID = $0 }),
                                  options: plans.map { AppSelectOption(value: $0.id, title: $0.title) }, fullWidth: true)
                            .padding([.horizontal, .top], 14)
                    }
                    HandoffPlanPopover(model: model, plan: shown, chat: chat).id(shown.id)
                }.frame(width: 440)
            }
        }
    }
}

extension HandoffPlan {
    /// The step named in the plan strip: the chat's own step, else the one at work, else one that needs the user, else the next pending one.
    func highlightedStepIndex(chat: Chat, control: HandoffPlanControl, activeChatIDs: Set<String>) -> Int? {
        if let ref = chat.handoffPlanRef, ref.planID.lowercased() == id.lowercased(), let index = stepIndex(id: ref.stepID) {
            return index
        }
        let statuses = steps.map { effectiveStatus(for: $0, control: control, activeChatIDs: activeChatIDs) }
        return statuses.firstIndex { [.running, .launching, .preparing].contains($0) }
            ?? statuses.firstIndex { [.staged, .uncertain].contains($0) }
            ?? statuses.firstIndex(of: .pending)
    }

    /// The plan's creator, then the chat that launched `chat` when it is another one; never `chat` itself.
    func parentChatIDs(for chat: Chat) -> [String] {
        [sourceChatID, chat.handoffParentChatID].compactMap { $0 }.reduce(into: []) { result, id in
            if id.lowercased() != chat.id.lowercased(), !result.contains(where: { $0.lowercased() == id.lowercased() }) { result.append(id) }
        }
    }
}

struct HandoffPlanPopover: View {
    @ObservedObject var model: WorkspaceModel
    let plan: HandoffPlan
    let chat: Chat

    @State private var confirmCancel = false
    @State private var resetStepTarget: HandoffPlanStep?
    @State private var editingStepTarget: HandoffPlanStep?
    @State private var showAutoAdvanceReview = false
    @State private var isReapproving = false

    var body: some View {
        let control = model.handoffPlanControl(for: plan.id)
        let activeChatIDs = Set(model.activeChats.filter { !$0.isScheduledRecord }.map(\.id))
        let cancelled = control.cancelledAt != nil, withdrawn = control.isWithdrawn
        let finished = plan.isFinished(control: control)
        let remainingSteps = model.remainingStepsForAutoAdvanceReview(plan: plan)
        let operatorBlocked = model.operatorBlockerForAutoAdvance(plan: plan, currentChatID: chat.id)
        let parentIDs = plan.parentChatIDs(for: chat)
        let children = HandoffNavigationBar.links(model: model, chat: chat).children
        let currentIndex = plan.highlightedStepIndex(chat: chat, control: control, activeChatIDs: activeChatIDs)
        let planDeliverables = model.handoffPlanDeliverables(for: plan)
        let planFinalSummary = finished && !withdrawn ? model.handoffPlanFinalSummary(for: plan) : nil
        let needsVideoGuide = finished && !withdrawn && model.handoffPlanNeedsVideoGuide(for: plan)
        let planProjectPath = plan.steps.first.flatMap { model.project($0.targetProjectID)?.path }

        VStack(alignment: .leading, spacing: .ui(10)) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: .ui(2)) {
                    Text(plan.title)
                        .font(.ui(.headline))
                        .foregroundStyle(AppPalette.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    if let docPath = plan.documentPath, !docPath.isEmpty {
                        Text(L10n.text("Спецификация: ", "Spec: ") + docPath)
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: .ui(8))
                if !cancelled && withdrawn {
                    Button(L10n.text("Вернуть план", "Restore plan")) { model.restoreHandoffPlan(plan.id) }
                        .buttonStyle(AppButtonStyle())
                        .fixedSize()
                } else if !cancelled && !finished {
                    Button(L10n.text("Отменить план", "Cancel plan")) {
                        confirmCancel = true
                    }
                    .buttonStyle(AppButtonStyle())
                    .fixedSize()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if cancelled {
                Text(L10n.text("План отменён. Оставшиеся шаги не будут выставляться.",
                               "This plan was cancelled. Remaining steps will not be staged."))
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.muted)
            } else if plan.isReplaced(control: control) {
                Text(L10n.text("План заменён новой версией. Его шаги не запускаются, пока ты не вернёшь план.",
                               "This plan was replaced by a newer version. Its steps do not start until you restore it."))
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.muted)
            } else if withdrawn {
                Text(L10n.text("План закрыт. Его шаги не запускаются, пока ты не вернёшь план.",
                               "This plan is closed. Its steps do not start until you restore it."))
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.muted)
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
                                .foregroundStyle(AppPalette.ink)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .toggleStyle(.switch).pointingHandCursor()
                        .controlSize(.small)
                        .disabled(!control.autoAdvanceEnabled && operatorBlocked)
                        Spacer(minLength: 0)
                        if control.autoAdvanceEnabled && control.pausedReason == nil {
                            Button(L10n.text("Пауза", "Pause")) {
                                model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .userPaused)
                            }
                            .buttonStyle(AppButtonStyle())
                            .fixedSize()
                        }
                    }

                    let verifyBuildSteps = model.verifyBuildEditableSteps(in: plan)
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
                                .foregroundStyle(AppPalette.inkSoft)
                        }
                        .toggleStyle(.checkbox).pointingHandCursor()
                        .controlSize(.small)
                    }

                    if control.pausedReason == .narrowAccessBlocked {
                        NarrowAccessBlockedCard(model: model, plan: plan)
                            .padding(.ui(8))
                            .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
                    } else if control.queueState != nil || control.isQuietlyQueued {
                        QueuedPlanCard(model: model, plan: plan)
                            .padding(.ui(8))
                            .background(control.pausedReason == .queuedWaiting ? AppPalette.subtle : AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
                    } else if operatorBlocked && !control.autoAdvanceEnabled {
                        Text(HandoffPlanPauseReason.operatorRoleNotAutoLaunched.localizedDescription())
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.attentionInk)
                    } else if control.autoAdvanceEnabled, let reason = control.pausedReason {
                        VStack(alignment: .leading, spacing: .ui(6)) {
                            HStack(spacing: .ui(6)) {
                                Image(systemName: "pause.circle.fill")
                                    .foregroundStyle(AppPalette.attention)
                                Text(control.pausedDetail ?? reason.localizedDescription())
                                    .font(.ui(.caption))
                                    .foregroundStyle(AppPalette.attentionInk)
                            }
                            if reason.requiresReapproval {
                                Button(L10n.text("Подтвердить и возобновить", "Confirm & resume")) {
                                    isReapproving = true
                                    showAutoAdvanceReview = true
                                }
                                .buttonStyle(AppButtonStyle(kind: .primary))
                            } else if reason.isTransient {
                                WrapLayout(spacing: .ui(6)) {
                                    Button(L10n.text("Возобновить автозапуск", "Resume auto-advance")) {
                                        if !model.resumeHandoffPlanAutoAdvance(planID: plan.id) {
                                            let updated = model.handoffPlanControl(for: plan.id)
                                            if updated.pausedReason?.requiresReapproval == true {
                                                isReapproving = true
                                                showAutoAdvanceReview = true
                                            }
                                        }
                                    }
                                    .buttonStyle(AppButtonStyle(kind: .primary))
                                    if reason == .targetUnavailable {
                                        Button(L10n.text("Изменить и возобновить", "Change & resume")) {
                                            isReapproving = true
                                            showAutoAdvanceReview = true
                                        }
                                        .buttonStyle(AppButtonStyle())
                                    }
                                }
                            }
                        }
                        .padding(.ui(8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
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
                                    .foregroundStyle(AppPalette.inkSoft)
                            } else {
                                Text(L10n.text("Параметры шагов: настроены по шагам", "Step settings: configured per step"))
                                    .font(.ui(.caption).weight(.medium))
                                    .foregroundStyle(AppPalette.inkSoft)
                            }
                        }
                        Text(L10n.text(
                            "После чистого завершения шага начнётся 5-секундный отсчёт перед запуском следующего шага в том же проекте и роли.",
                            "After a clean step completion, a 5-second countdown will launch the next step in the same project and role."
                        ))
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.muted)
                    }
                }
                .padding(.ui(8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
            }

            if model.canChoosePlanBranch(plan) {
                Toggle(isOn: Binding(
                    get: { model.usesPlanBranch(plan) },
                    set: { isOn in model.setHandoffPlanDeliveryPolicy(planID: plan.id, policy: isOn ? .planBranch : .perStep) }
                )) {
                    Label(Self.planBranchTitle, systemImage: "arrow.triangle.branch")
                        .font(.ui(.callout).weight(.medium))
                        .foregroundStyle(AppPalette.ink)
                }
                .toggleStyle(.switch).pointingHandCursor()
                .controlSize(.small)
                .help([plan.planBranch, Self.planBranchHint].compactMap { $0 }.joined(separator: "\n"))
                .padding(.ui(8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
            }

            if let planFinalSummary, !planFinalSummary.isEmpty {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    sectionTitle(L10n.text("Итог плана", "Plan summary"))
                    BoundedVerticalScroll(maxHeight: .ui(150)) {
                        Text(verbatim: planFinalSummary)
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.inkSoft)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.ui(8))
                    .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
                }
            }

            if needsVideoGuide {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    HStack(spacing: .ui(6)) {
                        Image(systemName: "film")
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.attention)
                            .accessibilityHidden(true)
                        Text(HandoffPlanCompletion.missingVideoGuideNote())
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.attentionInk)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    WrapLayout(spacing: .ui(6)) {
                        Button(L10n.text("Записать видеогайд", "Record video guide")) {
                            Task { _ = await model.appendAndLaunchVideoGuideStep(forPlanID: plan.id) }
                        }
                        .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
                        Button(L10n.text("Не нужен", "Not needed")) {
                            model.dismissPlanVideoGuide(planID: plan.id)
                        }
                        .buttonStyle(AppButtonStyle(kind: .text, compact: true)).fixedSize()
                    }
                }
                .padding(.ui(8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
            }

            if !planDeliverables.isEmpty {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    sectionTitle(L10n.text("Материалы плана", "Plan deliverables"))
                    PlanDeliverablesStrip(deliverables: planDeliverables, projectPath: planProjectPath,
                                          onDismiss: { model.dismissPlanDeliverables(planID: plan.id) })
                }
            }

            if !parentIDs.isEmpty || !children.isEmpty {
                VStack(alignment: .leading, spacing: .ui(6)) {
                    sectionTitle(L10n.text("Связанные чаты", "Related chats"))
                    BoundedVerticalScroll(maxHeight: .ui(170)) {
                        VStack(alignment: .leading, spacing: .ui(6)) {
                            ForEach(parentIDs, id: \.self) { id in
                                relatedCard(id, role: id == plan.sourceChatID
                                            ? (model.chat(id)?.isCoordinator == true
                                               ? L10n.text("Координатор · создатель плана", "Coordinator · plan creator")
                                               : L10n.text("Создатель плана", "Plan creator"))
                                            : L10n.text("Запущено из этого чата", "Launched from this chat"))
                            }
                            ForEach(children) { relatedCard($0.id, role: L10n.text("Продолжение вне плана", "Continued outside the plan")) }
                        }
                    }
                }
            }

            Divider()

            HStack(alignment: .firstTextBaseline) {
                sectionTitle(L10n.text("Шаги плана", "Plan steps"))
                Spacer(minLength: .ui(8))
                Text(L10n.text("\(plan.completedCount(control: control)) из \(plan.steps.count) готово",
                               "\(plan.completedCount(control: control)) of \(plan.steps.count) done"))
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.muted)
            }

            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    ForEach(Array(plan.steps.enumerated()), id: \.element.id) { index, step in
                        let stepKey = step.id.lowercased()
                        let status = plan.effectiveStatus(for: step, control: control, activeChatIDs: activeChatIDs)
                        let stepChatID = control.stepChatIDs[stepKey] ?? step.completedByChatID
                        let stepChat = stepChatID.flatMap { id in model.chat(id) }
                        let isDismissed = control.dismissedStepIDs.contains(stepKey)
                        let hasNextPending = plan.nextPendingStep(after: step.id, control: control) != nil
                        let canManualFallback = !withdrawn && status != .completed && status != .skipped && status != .pending && hasNextPending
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
                                    .foregroundStyle(AppPalette.ink)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 0)
                                Text(Self.statusLabel(status, step.result))
                                    .font(.ui(.caption2).weight(.medium))
                                    .foregroundStyle(status == .completed && step.result == .notDone ? AppPalette.attentionInk : AppPalette.muted)
                                    .fixedSize()
                            }
                            WrapLayout(spacing: .ui(6)) {
                                Text(step.targetProjectName)
                                    .font(.ui(.caption))
                                    .foregroundStyle(AppPalette.muted)
                                if step.useWorktree {
                                    Text("worktree")
                                        .font(.ui(.caption2))
                                        .foregroundStyle(AppPalette.accentDeep)
                                        .padding(.horizontal, .ui(5))
                                        .padding(.vertical, .ui(1))
                                        .background(AppPalette.accentWash, in: Capsule())
                                }
                                Text([model.handoffProviderName(resolvedConfig.agent),
                                      stepEffortLabel.map { "\(stepModelLabel) (\($0))" } ?? stepModelLabel]
                                    .filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.ui(.caption2))
                                    .foregroundStyle(AppPalette.muted)
                                    .lineLimit(1)
                                if status != .pending || withdrawn {
                                    ForEach(RoleAddOn.projectDefaultCases.filter { resolvedConfig.effectiveRoleAddOns.contains($0) }) { addOn in
                                        Label(addOn.title, systemImage: addOn.symbol)
                                            .font(.ui(.caption2))
                                            .foregroundStyle(AppPalette.accentDeep)
                                            .padding(.horizontal, .ui(5))
                                            .padding(.vertical, .ui(1))
                                            .background(AppPalette.accentWash, in: Capsule())
                                    }
                                }
                                if let sha = step.commitSHA, !sha.isEmpty {
                                    Text(sha)
                                        .font(.ui(.caption2).monospaced())
                                        .foregroundStyle(AppPalette.muted)
                                }
                            }
                            if !withdrawn && status == .pending {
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
                                    .foregroundStyle(AppPalette.inkSoft)
                                    .lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            let stepDeliverables = model.handoffPlanStepDeliverables(for: step, in: plan)
                            if !stepDeliverables.isEmpty {
                                PlanDeliverablesStrip(
                                    deliverables: stepDeliverables,
                                    projectPath: model.project(step.targetProjectID)?.path,
                                    compact: true
                                )
                            }

                            WrapLayout(spacing: .ui(6)) {
                                if let stepChat {
                                    Button(status == .uncertain
                                           ? L10n.text("Открыть чат / отправить повторно", "Open chat / resend")
                                           : L10n.text("Открыть чат", "Open chat")) {
                                        Task { await model.openChat(stepChat) }
                                    }
                                    .buttonStyle(AppButtonStyle())
                                } else if status == .uncertain && control.closedAt == nil {
                                    Button(L10n.text("Сбросить и перевыставить шаг", "Reset & restage step")) {
                                        resetStepTarget = step
                                    }
                                    .buttonStyle(AppButtonStyle())
                                }
                                if !withdrawn && isDismissed && status == .staged {
                                    Button(L10n.text("Восстановить карточку шага", "Restore step card")) {
                                        model.restoreHandoffPlanStep(planID: plan.id, stepID: step.id, sourceChatID: chat.id)
                                    }
                                    .buttonStyle(AppButtonStyle())
                                }
                                if canManualFallback {
                                    Button(L10n.text("Подготовить шаг \(index + 2)", "Stage step \(index + 2)")) {
                                        model.stageNextHandoffPlanStep(planID: plan.id, currentStepID: step.id, sourceChatID: chat.id)
                                    }
                                    .buttonStyle(AppButtonStyle())
                                }
                                if !withdrawn && status == .pending {
                                    Button(L10n.text("Редактировать", "Edit")) {
                                        editingStepTarget = step
                                    }
                                    .buttonStyle(AppButtonStyle())
                                    Button(L10n.text("Пропустить", "Skip")) {
                                        model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step.id, skipped: true)
                                    }
                                    .buttonStyle(AppButtonStyle())
                                } else if !withdrawn && status == .skipped {
                                    Button(L10n.text("Вернуть шаг", "Unskip")) {
                                        model.setHandoffPlanStepSkipped(planID: plan.id, stepID: step.id, skipped: false)
                                    }
                                    .buttonStyle(AppButtonStyle())
                                }
                            }
                        }
                        .padding(.ui(8))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(index == currentIndex ? AppPalette.accent : AppPalette.border, lineWidth: 1))
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 340)
        }
        .padding(14)
        .frame(width: 440, alignment: .leading)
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

    static var planBranchTitle: String { L10n.text("Ветка плана", "Plan branch") }
    static var planBranchHint: String {
        L10n.text("Все шаги работают в одной ветке. Если автозапуск уже подтверждён, смена режима поставит его на паузу до нового подтверждения.",
                  "All steps work in one branch. If auto-advance is already approved, a change pauses it until you approve the plan again.")
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.ui(.caption).weight(.semibold))
            .foregroundStyle(AppPalette.inkSoft)
            .accessibilityAddTraits(.isHeader)
    }

    private func relatedCard(_ id: String, role: String) -> some View {
        let parent = model.chat(id)
        let label = parent.map(model.handoffChatLabel) ?? "switchboard-chat:\(id)"
        return HStack(spacing: .ui(8)) {
            VStack(alignment: .leading, spacing: .ui(2)) {
                Group {
                    if parent != nil { Text(label) } else { Text(label).textSelection(.enabled) }
                }
                .font(.ui(.callout).weight(.medium))
                .foregroundStyle(parent == nil ? AppPalette.muted : AppPalette.ink)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(label)
                Text(role)
                    .font(.ui(.caption))
                    .foregroundStyle(AppPalette.muted)
            }
            Spacer(minLength: 0)
            if let parent {
                Button(L10n.text("Открыть чат", "Open chat")) {
                    Task { await model.openChat(parent) }
                }
                .buttonStyle(AppButtonStyle())
                .fixedSize()
            }
        }
        .padding(.ui(8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppPalette.border, lineWidth: 1))
    }

    static func statusLabel(_ status: HandoffPlanEffectiveStepStatus, _ result: HandoffPlanStepResult?) -> String {
        switch status {
        case .completed: result == .notDone ? L10n.text("Не выполнен", "Not done") : L10n.text("Готов", "Done")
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
    @ObservedObject var model: WorkspaceModel
    let planID: String
    let step: HandoffPlanStep
    let resolved: ResolvedHandoffStepConfig

    var body: some View {
        let selectedModel = resolved.model ?? ""
        let selectedEffort = resolved.effort ?? ""
        let modelOpts = model.handoffOptions(
            model.handoffModelOptions(for: resolved.agent),
            keeping: selectedModel,
            title: model.handoffModelTitle(selectedModel, for: resolved.agent)
        )
        let defaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(resolved.agent, project: step.targetProjectID), for: resolved.agent)
        let modelSelectOptions: [AppSelectOption<String>] = [
            AppSelectOption(
                value: "",
                title: defaultModelName.isEmpty
                    ? L10n.text("По умолчанию", "Default")
                    : L10n.text("По умолч. (\(defaultModelName))", "Default (\(defaultModelName))")
            )
        ] + modelOpts.map { AppSelectOption(value: $0.id, title: $0.title) }

        let effortOpts = model.handoffOptions(
            model.handoffEffortOptions(for: resolved.agent, model: resolved.model, project: step.targetProjectID),
            keeping: selectedEffort,
            title: model.handoffEffortTitle(selectedEffort, for: resolved.agent)
        )
        let defaultEffortName = model.handoffEffortTitle(
            model.resolveValidatedHandoffModelAndEffort(
                agent: resolved.agent,
                model: resolved.model,
                effort: nil,
                project: step.targetProjectID
            ).effort,
            for: resolved.agent
        )
        let effortSelectOptions: [AppSelectOption<String>] = [
            AppSelectOption(
                value: "",
                title: defaultEffortName.isEmpty
                    ? L10n.text("По умолчанию", "Default")
                    : L10n.text("По умолч. (\(defaultEffortName))", "Default (\(defaultEffortName))")
            )
        ] + effortOpts.map { AppSelectOption(value: $0.id, title: $0.title) }

        VStack(alignment: .leading, spacing: .ui(4)) {
            WrapLayout(spacing: .ui(6)) {
                AppSelect(
                    title: L10n.text("Агент", "Agent"),
                    selection: Binding(
                        get: { resolved.agent },
                        set: { next in
                            model.updatePendingHandoffPlanStepConfig(
                                planID: planID,
                                stepID: step.id,
                                agent: next
                            )
                        }
                    ),
                    options: model.handoffAgentSelectOptions(keeping: resolved.agent)
                )
                AppSelect(
                    title: L10n.text("Модель", "Model"),
                    selection: Binding(
                        get: { selectedModel },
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
                    AppSelect(
                        title: L10n.text("Рассуждение", "Reasoning"),
                        selection: Binding(
                            get: { selectedEffort },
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
            }
            if let issue = resolved.issue {
                HandoffSelectionWarning(model: model, issue: issue, agent: resolved.agent)
            }
            WrapLayout(spacing: .ui(8)) {
                ForEach(RoleAddOn.projectDefaultCases) { addOn in
                    Toggle(isOn: Binding(
                        get: { resolved.effectiveRoleAddOns.contains(addOn) },
                        set: { enabled in
                            var next = resolved.effectiveRoleAddOns
                            if enabled { next.insert(addOn) } else { next.remove(addOn) }
                            let canonical = RoleAddOn.projectDefaultCases.filter(next.contains).map(\.rawValue)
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
                            .foregroundStyle(AppPalette.inkSoft)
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
                            .foregroundStyle(AppPalette.inkSoft)
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .controlSize(.small)
                }
            }
        }
        .padding(.top, .ui(2))
    }
}

private struct HandoffPlanStepReviewDraft: Equatable {
    var agent: AgentConnectionID
    var model: String
    var effort: String
    var userEditedModel: Bool = false
    var roleAddOns: Set<RoleAddOn>
    var hasExplicitAddOns: Bool
    var skipVerifyBuild: Bool
}

/// Read-only review sheet required on macOS before opting into `autoAdvance` or re-approving after
/// `planModified`, `proposalMismatch`, or `roleChanged`. Shows full prompts, acceptance criteria,
/// target project, agent, effective role, per-step model/effort/add-ons, and worktree setting for every remaining step.
private struct HandoffPlanAutoAdvanceReviewSheet: View {
    @ObservedObject var model: WorkspaceModel
    let plan: HandoffPlan
    let chat: Chat
    let isReapproving: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var selectedAgent: AgentConnectionID
    @State private var selectedModel: String
    @State private var selectedEffort: String
    @State private var stepDrafts: [String: HandoffPlanStepReviewDraft]
    @State private var openChatAfterAutoLaunch: Bool

    init(model: WorkspaceModel, plan: HandoffPlan, chat: Chat, isReapproving: Bool) {
        self.model = model
        self.plan = plan
        self.chat = chat
        self.isReapproving = isReapproving
        let control = model.handoffPlanControl(for: plan.id)
        let remaining = model.remainingStepsForAutoAdvanceReview(plan: plan)
        let firstProjectID = remaining.first?.targetProjectID ?? chat.projectID
        let firstResolved = remaining.first.map { model.resolvedHandoffStepConfig(for: $0, control: control) }
        let initialAgent = firstResolved?.agent ?? model.defaultHandoffAgent(for: firstProjectID)

        let fallbackModel: String
        let fallbackEffort: String
        if let firstResolved, (firstResolved.model != nil || firstResolved.effort != nil || firstResolved.hasManualModelOverride || firstResolved.hasManualEffortOverride) {
            fallbackModel = firstResolved.model ?? ""
            fallbackEffort = firstResolved.effort ?? ""
        } else {
            let remembered = model.rememberedHandoffSelection(from: chat, agent: initialAgent, project: firstProjectID)
            fallbackModel = remembered.model ?? ""
            fallbackEffort = remembered.effort ?? ""
        }

        var drafts: [String: HandoffPlanStepReviewDraft] = [:]
        for step in remaining {
            let key = step.id.lowercased()
            let resolved = model.resolvedHandoffStepConfig(for: step, control: control)
            let hasStepPreference = resolved.hasManualModelOverride
                || resolved.hasManualEffortOverride
                || control.approvedSteps[key] != nil
                || step.model != nil
                || step.effort != nil
            let remembered = model.rememberedHandoffSelection(from: chat, agent: resolved.agent, project: step.targetProjectID)
            drafts[key] = HandoffPlanStepReviewDraft(
                agent: resolved.agent,
                model: (hasStepPreference ? resolved.model : remembered.model) ?? "",
                effort: (hasStepPreference ? resolved.effort : remembered.effort) ?? "",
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

    private func reconcileBulkSelection(projectID: UUID?) {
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

    private func applyAgentToAll(_ newAgent: AgentConnectionID, remaining: [HandoffPlanStep]) {
        let modelOpts = model.handoffModelOptions(for: newAgent)
        for step in remaining {
            let key = step.id.lowercased()
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(agent: newAgent, model: "", effort: "", roleAddOns: [], hasExplicitAddOns: false, skipVerifyBuild: false)
            draft.agent = newAgent
            draft.userEditedModel = true
            if !draft.model.isEmpty && !modelOpts.contains(where: { $0.id == draft.model }) {
                draft.model = ""
            }
            let opts = model.handoffEffortOptions(for: newAgent, model: draft.model.isEmpty ? nil : draft.model, project: step.targetProjectID)
            if !draft.effort.isEmpty && !opts.contains(where: { $0.id == draft.effort }) {
                draft.effort = ""
            }
            stepDrafts[key] = draft
        }
    }

    private func applyModelToAll(_ newModel: String, remaining: [HandoffPlanStep]) {
        for step in remaining {
            let key = step.id.lowercased()
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(agent: selectedAgent, model: "", effort: "", roleAddOns: [], hasExplicitAddOns: false, skipVerifyBuild: false)
            draft.agent = selectedAgent
            draft.model = newModel
            draft.userEditedModel = true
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
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(agent: selectedAgent, model: "", effort: "", roleAddOns: [], hasExplicitAddOns: false, skipVerifyBuild: false)
            let opts = model.handoffEffortOptions(for: draft.agent, model: draft.model.isEmpty ? nil : draft.model, project: step.targetProjectID)
            if newEffort.isEmpty || opts.contains(where: { $0.id == newEffort }) {
                draft.effort = newEffort
                draft.userEditedModel = true
                stepDrafts[key] = draft
            }
        }
    }

    private func applyAddOnToAll(_ addOn: RoleAddOn, enabled: Bool, remaining: [HandoffPlanStep]) {
        for step in remaining {
            let key = step.id.lowercased()
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(agent: selectedAgent, model: "", effort: "", roleAddOns: [], hasExplicitAddOns: true, skipVerifyBuild: false)
            if enabled { draft.roleAddOns.insert(addOn) } else { draft.roleAddOns.remove(addOn) }
            draft.hasExplicitAddOns = true
            stepDrafts[key] = draft
        }
    }

    private func applySkipVerifyBuildToAll(_ skip: Bool, remaining: [HandoffPlanStep]) {
        for step in remaining where model.projectSupportsVerifyBuild(step.targetProjectID) {
            let key = step.id.lowercased()
            var draft = stepDrafts[key] ?? HandoffPlanStepReviewDraft(agent: selectedAgent, model: "", effort: "", roleAddOns: [], hasExplicitAddOns: false, skipVerifyBuild: skip)
            draft.skipVerifyBuild = skip
            stepDrafts[key] = draft
        }
    }

    private func stepIssue(for step: HandoffPlanStep, draft: HandoffPlanStepReviewDraft, control: HandoffPlanControl) -> HandoffSuggestedSelectionIssue? {
        if !draft.userEditedModel {
            let resolved = model.resolvedHandoffStepConfig(for: step, control: control)
            if let issue = resolved.issue { return issue }
        }
        guard !draft.model.isEmpty || !draft.effort.isEmpty else {
            return model.handoffSelectionIssue(agent: draft.agent, model: nil, effort: nil, project: step.targetProjectID, allowsConnectOnLaunch: true)
        }
        return model.handoffSelectionIssue(
            agent: draft.agent,
            model: draft.model.isEmpty ? nil : draft.model,
            effort: draft.effort.isEmpty ? nil : draft.effort,
            project: step.targetProjectID,
            allowsConnectOnLaunch: true
        )
    }

    var body: some View {
        let control = model.handoffPlanControl(for: plan.id)
        let remaining = model.remainingStepsForAutoAdvanceReview(plan: plan)
        let operatorBlocked = model.operatorBlockerForAutoAdvance(plan: plan, currentChatID: chat.id)
        let hasSelectionIssue = remaining.contains { step in
            let draft = stepDrafts[step.id.lowercased()] ?? HandoffPlanStepReviewDraft(
                agent: selectedAgent,
                model: selectedModel,
                effort: selectedEffort,
                roleAddOns: [],
                hasExplicitAddOns: false,
                skipVerifyBuild: false
            )
            return stepIssue(for: step, draft: draft, control: control) != nil
        }
        let firstProjectID = remaining.first?.targetProjectID ?? chat.projectID
        let modelOpts = model.handoffModelOptions(for: selectedAgent)
        let defaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(selectedAgent, project: firstProjectID), for: selectedAgent)
        let modelSelectOptions: [AppSelectOption<String>] = [
            AppSelectOption(
                value: "",
                title: defaultModelName.isEmpty
                    ? L10n.text("По умолчанию проекта", "Project default")
                    : L10n.text("По умолчанию (\(defaultModelName))", "Default (\(defaultModelName))")
            )
        ] + modelOpts.map { AppSelectOption(value: $0.id, title: $0.title) }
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
        let effortSelectOptions: [AppSelectOption<String>] = [
            AppSelectOption(
                value: "",
                title: defaultEffortName.isEmpty
                    ? L10n.text("По умолчанию", "Default")
                    : L10n.text("По умолчанию (\(defaultEffortName))", "Default (\(defaultEffortName))")
            )
        ] + effortOpts.map { AppSelectOption(value: $0.id, title: $0.title) }

        VStack(alignment: .leading, spacing: .ui(12)) {
            Text(isReapproving
                 ? L10n.text("Подтвердить обновлённые шаги плана", "Confirm updated plan steps")
                 : L10n.text("Просмотр шагов перед автозапуском", "Review steps before enabling auto-advance"))
                .font(.ui(.headline))
                .foregroundStyle(AppPalette.ink)

            Text(L10n.text(
                "Проверь промпты, проекты, роли, модели, рассуждение и доступы всех оставшихся шагов. Настройки ниже можно задать для всех шагов сразу или по отдельности для каждого шага.",
                "Review the prompts, projects, roles, models, reasoning, and add-ons of all remaining steps. You can apply defaults to all steps below or customize each step individually."
            ))
            .font(.ui(.caption))
            .foregroundStyle(AppPalette.muted)

            VStack(alignment: .leading, spacing: .ui(8)) {
                HStack(spacing: .ui(10)) {
                    AppSelect(
                        title: L10n.text("Агент (всем)", "Agent (all)"),
                        selection: Binding(
                            get: { selectedAgent },
                            set: { next in
                                selectedAgent = next
                                reconcileBulkSelection(projectID: firstProjectID)
                                applyAgentToAll(next, remaining: remaining)
                            }
                        ),
                        options: model.handoffAgentSelectOptions(keeping: selectedAgent)
                    )
                    AppSelect(
                        title: L10n.text("Модель (всем)", "Model (all)"),
                        selection: Binding(
                            get: { selectedModel },
                            set: { next in
                                selectedModel = next
                                reconcileBulkSelection(projectID: firstProjectID)
                                applyModelToAll(next, remaining: remaining)
                            }
                        ),
                        options: modelSelectOptions
                    )
                    if !effortOpts.isEmpty {
                        AppSelect(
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
                    ForEach(RoleAddOn.projectDefaultCases) { addOn in
                        let allEnabled = !remaining.isEmpty && remaining.allSatisfy { step in
                            stepDrafts[step.id.lowercased()]?.roleAddOns.contains(addOn) == true
                        }
                        Toggle(isOn: Binding(
                            get: { allEnabled },
                            set: { enabled in applyAddOnToAll(addOn, enabled: enabled, remaining: remaining) }
                        )) {
                            Label(addOn.title + L10n.text(" (всем)", " (all)"), systemImage: addOn.symbol)
                                .font(.ui(.caption))
                                .foregroundStyle(AppPalette.ink)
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
                                .foregroundStyle(AppPalette.ink)
                        }
                        .toggleStyle(.checkbox).pointingHandCursor()
                    }
                    Spacer(minLength: 0)
                    Toggle(L10n.text("Открывать чат после автозапуска", "Open chat after auto-launch"), isOn: $openChatAfterAutoLaunch)
                        .toggleStyle(.checkbox).pointingHandCursor()
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.ink)
                }
            }
            .onChange(of: selectedAgent) { _, _ in
                reconcileBulkSelection(projectID: firstProjectID)
            }
            .onChange(of: selectedModel) { _, _ in
                reconcileBulkSelection(projectID: firstProjectID)
            }

            if operatorBlocked {
                HStack(spacing: .ui(6)) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(AppPalette.attention)
                    Text(HandoffPlanPauseReason.operatorRoleNotAutoLaunched.localizedDescription())
                        .font(.ui(.caption))
                        .foregroundStyle(AppPalette.attentionInk)
                }
                .padding(.ui(8))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 8))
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
                            agent: selectedAgent,
                            model: selectedModel,
                            effort: selectedEffort,
                            roleAddOns: targetProject.map(WorkspaceModel.projectAddOns) ?? [],
                            hasExplicitAddOns: false,
                            skipVerifyBuild: false
                        )
                        let currentStepIssue = stepIssue(for: step, draft: draft, control: control)
                        let stepModelOpts = model.handoffOptions(
                            model.handoffModelOptions(for: draft.agent),
                            keeping: draft.model,
                            title: model.handoffModelTitle(draft.model, for: draft.agent)
                        )
                        let stepDefaultModelName = model.handoffModelTitle(model.resolvedDefaultModel(draft.agent, project: step.targetProjectID), for: draft.agent)
                        let stepModelSelectOptions: [AppSelectOption<String>] = [
                            AppSelectOption(
                                value: "",
                                title: stepDefaultModelName.isEmpty
                                    ? L10n.text("По умолчанию", "Default")
                                    : L10n.text("По умолч. (\(stepDefaultModelName))", "Default (\(stepDefaultModelName))")
                            )
                        ] + stepModelOpts.map { AppSelectOption(value: $0.id, title: $0.title) }
                        let stepEffortOpts = model.handoffOptions(
                            model.handoffEffortOptions(
                                for: draft.agent,
                                model: draft.model.isEmpty ? nil : draft.model,
                                project: step.targetProjectID
                            ),
                            keeping: draft.effort,
                            title: model.handoffEffortTitle(draft.effort, for: draft.agent)
                        )
                        let stepDefaultEffortName = model.handoffEffortTitle(
                            model.resolveValidatedHandoffModelAndEffort(
                                agent: draft.agent,
                                model: draft.model.isEmpty ? nil : draft.model,
                                effort: nil,
                                project: step.targetProjectID
                            ).effort,
                            for: draft.agent
                        )
                        let stepEffortSelectOptions: [AppSelectOption<String>] = [
                            AppSelectOption(
                                value: "",
                                title: stepDefaultEffortName.isEmpty
                                    ? L10n.text("По умолчанию", "Default")
                                    : L10n.text("По умолч. (\(stepDefaultEffortName))", "Default (\(stepDefaultEffortName))")
                            )
                        ] + stepEffortOpts.map { AppSelectOption(value: $0.id, title: $0.title) }

                        VStack(alignment: .leading, spacing: .ui(6)) {
                            HStack(spacing: .ui(6)) {
                                Text("\(position). \(step.title)")
                                    .font(.ui(.callout).weight(.semibold))
                                    .foregroundStyle(AppPalette.ink)
                                Spacer(minLength: 0)
                                if step.useWorktree {
                                    Text("worktree")
                                        .font(.ui(.caption2))
                                        .foregroundStyle(AppPalette.accentDeep)
                                        .padding(.horizontal, .ui(5))
                                        .padding(.vertical, .ui(1))
                                        .background(AppPalette.accentWash, in: Capsule())
                                }
                            }
                            HStack(spacing: .ui(8)) {
                                Text(L10n.text("Проект: ", "Project: ") + step.targetProjectName)
                                Text("·")
                                Text(L10n.text("Агент: ", "Agent: ") + model.handoffProviderName(draft.agent))
                                Text("·")
                                Text(L10n.text("Роль: ", "Role: ") + (effectiveRole?.title ?? L10n.text("неизвестна", "unknown")))
                                    .foregroundStyle(isOperator ? AppPalette.attentionInk : AppPalette.muted)
                            }
                            .font(.ui(.caption))
                            .foregroundStyle(AppPalette.muted)

                            HStack(spacing: .ui(8)) {
                                AppSelect(
                                    title: L10n.text("Агент", "Agent"),
                                    selection: Binding(
                                        get: { draft.agent },
                                        set: { nextAgent in
                                            var updated = draft
                                            updated.agent = nextAgent
                                            updated.userEditedModel = true
                                            let nextModels = model.handoffModelOptions(for: nextAgent)
                                            if !updated.model.isEmpty && !nextModels.contains(where: { $0.id == updated.model }) {
                                                updated.model = ""
                                            }
                                            let nextEfforts = model.handoffEffortOptions(
                                                for: nextAgent,
                                                model: updated.model.isEmpty ? nil : updated.model,
                                                project: step.targetProjectID
                                            )
                                            if !updated.effort.isEmpty && !nextEfforts.contains(where: { $0.id == updated.effort }) {
                                                updated.effort = ""
                                            }
                                            stepDrafts[stepKey] = updated
                                        }
                                    ),
                                    options: model.handoffAgentSelectOptions(keeping: draft.agent)
                                )
                                AppSelect(
                                    title: L10n.text("Модель", "Model"),
                                    selection: Binding(
                                        get: { draft.model },
                                        set: { next in
                                            var updated = draft
                                            updated.model = next
                                            updated.userEditedModel = true
                                            let nextEfforts = model.handoffEffortOptions(
                                                for: draft.agent,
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
                                    AppSelect(
                                        title: L10n.text("Рассуждение", "Reasoning"),
                                        selection: Binding(
                                            get: { draft.effort },
                                            set: { next in
                                                var updated = draft
                                                updated.effort = next
                                                updated.userEditedModel = true
                                                stepDrafts[stepKey] = updated
                                            }
                                        ),
                                        options: stepEffortSelectOptions
                                    )
                                }
                                Spacer(minLength: 0)
                            }
                            if let currentStepIssue {
                                HandoffSelectionWarning(model: model, issue: currentStepIssue, agent: draft.agent)
                            }

                            HStack(spacing: .ui(10)) {
                                ForEach(RoleAddOn.projectDefaultCases) { addOn in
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
                                            .foregroundStyle(AppPalette.inkSoft)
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
                                            .foregroundStyle(AppPalette.inkSoft)
                                    }
                                    .toggleStyle(.checkbox).pointingHandCursor()
                                    .controlSize(.small)
                                }
                                Spacer(minLength: 0)
                            }

                            Text(step.prompt)
                                .font(.ui(.caption))
                                .foregroundStyle(AppPalette.inkSoft)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.ui(6))
                                .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 6))

                            if let criteria = step.acceptanceCriteria, !criteria.isEmpty {
                                Text(L10n.text("Критерии приёмки: ", "Acceptance criteria: ") + criteria)
                                    .font(.ui(.caption))
                                    .foregroundStyle(AppPalette.muted)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.ui(10))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(AppPalette.border, lineWidth: 1))
                    }
                }
            }
            .frame(maxHeight: 380)

            HStack {
                Spacer(minLength: 0)
                Button(L10n.text("Отмена", "Cancel")) {
                    dismiss()
                }
                .buttonStyle(AppButtonStyle())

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
                                ? RoleAddOn.projectDefaultCases.filter(draft.roleAddOns.contains).map(\.rawValue)
                                : nil
                            perStep[key] = HandoffPlanStepSelectionInput(
                                agent: draft.agent,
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
                .buttonStyle(AppButtonStyle(kind: .primary))
                .disabled(operatorBlocked || remaining.isEmpty || hasSelectionIssue)
            }
        }
        .padding(16)
        .frame(width: 620)
    }
}

/// Sheet for editing a `pending` step in `plan.json` under the shared `flock` (`<planID>.lock`).
private struct HandoffPlanStepEditSheet: View {
    @ObservedObject var model: WorkspaceModel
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

    init(model: WorkspaceModel, plan: HandoffPlan, step: HandoffPlanStep) {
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
        let modelSelectOptions: [AppSelectOption<String>] = [
            AppSelectOption(
                value: "",
                title: defaultModelName.isEmpty
                    ? L10n.text("По умолчанию проекта", "Project default")
                    : L10n.text("По умолчанию (\(defaultModelName))", "Default (\(defaultModelName))")
            )
        ] + modelOpts.map { AppSelectOption(value: $0.id, title: $0.title) }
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
        let effortSelectOptions: [AppSelectOption<String>] = [
            AppSelectOption(
                value: "",
                title: defaultEffortName.isEmpty
                    ? L10n.text("По умолчанию", "Default")
                    : L10n.text("По умолчанию (\(defaultEffortName))", "Default (\(defaultEffortName))")
            )
        ] + effortOpts.map { AppSelectOption(value: $0.id, title: $0.title) }

        VStack(alignment: .leading, spacing: .ui(12)) {
            Text(L10n.text("Редактировать шаг плана", "Edit plan step"))
                .font(.ui(.headline))
                .foregroundStyle(AppPalette.ink)

            if model.handoffPlanControl(for: plan.id).autoAdvanceEnabled {
                Text(L10n.text(
                    "После сохранения автозапуск встанет на паузу до повторного подтверждения обновлённых шагов.",
                    "After saving, auto-advance will pause until you re-confirm the updated steps."
                ))
                .font(.ui(.caption))
                .foregroundStyle(AppPalette.attentionInk)
            }

            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(L10n.text("Название шага", "Step title"))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(AppPalette.muted)
                TextField(L10n.text("Краткое название шага", "Short step title"), text: $title)
                    .textFieldStyle(.roundedBorder)
            }

            HStack(spacing: .ui(12)) {
                AppSelect(
                    title: L10n.text("Проект", "Project"),
                    selection: $targetProjectID,
                    options: projects.map { AppSelectOption(value: $0.id, title: $0.name) }
                )
                Toggle(L10n.text("Отдельная ветка (worktree)", "Separate branch (worktree)"), isOn: $useWorktree)
                    .toggleStyle(.checkbox).pointingHandCursor()
                    .font(.ui(.callout))
                    .foregroundStyle(AppPalette.ink)
                Spacer(minLength: 0)
            }

            HStack(spacing: .ui(10)) {
                AppSelect(
                    title: L10n.text("Агент", "Agent"),
                    selection: Binding(
                        get: { selectedAgent },
                        set: { next in
                            selectedAgent = next
                            didChangeConfig = true
                            let nextModels = model.handoffModelOptions(for: next)
                            if !selectedModel.isEmpty && !nextModels.contains(where: { $0.id == selectedModel }) {
                                selectedModel = ""
                            }
                            let nextEfforts = model.handoffEffortOptions(for: next, model: selectedModel.isEmpty ? nil : selectedModel, project: targetProjectID)
                            if !selectedEffort.isEmpty && !nextEfforts.contains(where: { $0.id == selectedEffort }) {
                                selectedEffort = ""
                            }
                        }
                    ),
                    options: model.handoffAgentSelectOptions(keeping: selectedAgent)
                )
                AppSelect(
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
                    AppSelect(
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
                ForEach(RoleAddOn.projectDefaultCases) { addOn in
                    Toggle(isOn: Binding(
                        get: { selectedAddOns.contains(addOn) },
                        set: { enabled in
                            if enabled { selectedAddOns.insert(addOn) } else { selectedAddOns.remove(addOn) }
                            didChangeConfig = true
                        }
                    )) {
                        Label(addOn.title, systemImage: addOn.symbol)
                            .font(.ui(.callout))
                            .foregroundStyle(AppPalette.ink)
                    }
                    .toggleStyle(.checkbox).pointingHandCursor()
                }
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(L10n.text("Промпт шага", "Step prompt"))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(AppPalette.muted)
                TextEditor(text: $prompt)
                    .font(.ui(.caption).monospaced())
                    .frame(height: 150)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppPalette.border, lineWidth: 1))
            }

            VStack(alignment: .leading, spacing: .ui(4)) {
                Text(L10n.text("Критерии приёмки (необязательно)", "Acceptance criteria (optional)"))
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(AppPalette.muted)
                TextEditor(text: $acceptanceCriteria)
                    .font(.ui(.caption))
                    .frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(AppPalette.border, lineWidth: 1))
            }

            if !titleValid || !promptValid || !criteriaValid {
                Text(L10n.text(
                    "Проверь заполнение полей и лимиты длины (без управляющих символов).",
                    "Check required fields and UTF-8 length limits (no control characters)."
                ))
                .font(.ui(.caption))
                .foregroundStyle(AppPalette.attentionInk)
            }

            HStack {
                Spacer(minLength: 0)
                Button(L10n.text("Отмена", "Cancel")) {
                    dismiss()
                }
                .buttonStyle(AppButtonStyle())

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
                            let canonicalAddOns = RoleAddOn.projectDefaultCases.filter(selectedAddOns.contains).map(\.rawValue)
                            _ = model.updatePendingHandoffPlanStepConfig(
                                planID: plan.id,
                                stepID: step.id,
                                agent: selectedAgent,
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
                .buttonStyle(AppButtonStyle(kind: .primary))
                .disabled(!canSave)
            }
        }
        .padding(16)
        .frame(width: 540)
    }
}

/// A plan in the queue, or one whose next step waits for quota or a slot. A queued plan has no button that starts it by
/// surprise: it leaves the queue, returns to its place, or starts now at the user's own click.
struct QueuedPlanCard: View {
    let model: WorkspaceModel
    let plan: HandoffPlan
    @State private var launching = false

    static var badge: String { L10n.text("В очереди", "Queued") }
    static var dequeueTitle: String { L10n.text("Убрать из очереди", "Remove from queue") }
    static var launchTitle: String { L10n.text("Запустить сейчас вручную", "Launch now manually") }

    var body: some View {
        let control = model.handoffPlanControl(for: plan.id), queued = control.queueState != nil, waits = control.pausedReason == .queuedWaiting
        let ink = waits ? AppPalette.inkSoft : AppPalette.attentionInk
        let previous = control.queuedAfterPlanID.flatMap { id in model.handoffPlans.first { $0.id.caseInsensitiveCompare(id) == .orderedSame } }
        let previousChat = control.queuedAfterChatID.flatMap(model.chat)
        VStack(alignment: .leading, spacing: .ui(6)) {
            Label(waits ? Self.badge : queued ? L10n.text("Очередь остановилась", "The queue has stopped") : L10n.text("План ждёт", "The plan waits"),
                  systemImage: waits ? "clock" : "pause.circle.fill")
                .font(.ui(.callout).weight(.medium)).foregroundStyle(ink)
            Text(verbatim: plan.title).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft).fixedSize(horizontal: false, vertical: true)
            if let reason = control.pausedReason {
                Text(control.pausedDetail ?? reason.localizedDescription()).font(.ui(.caption)).foregroundStyle(ink).fixedSize(horizontal: false, vertical: true)
            }
            if let previous {
                Text(L10n.text("После плана «\(previous.title)»", "After the plan \"\(previous.title)\"")).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let previousChat {
                Text(L10n.text("После чата «\(previousChat.title)»", "After the chat \"\(previousChat.title)\"")).font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            WrapLayout(spacing: .ui(6)) {
                if !waits, control.pausedReason?.isTransient == true {
                    Button(queued ? L10n.text("Вернуть в очередь", "Return to queue") : L10n.text("Повторить сейчас", "Try again now")) {
                        model.resumeHandoffPlanAutoAdvance(planID: plan.id)
                    }.buttonStyle(AppButtonStyle(kind: .primary))
                }
                if queued {
                    Button(Self.dequeueTitle) { model.dequeueHandoffPlan(plan.id) }.buttonStyle(AppButtonStyle())
                    Button(Self.launchTitle) {
                        launching = true
                        Task { await model.launchQueuedHandoffPlanManually(planID: plan.id); launching = false }
                    }.buttonStyle(AppButtonStyle())
                } else {
                    Button(L10n.text("Поставить на паузу", "Pause")) { model.pauseHandoffPlanAutoAdvance(planID: plan.id, reason: .userPaused) }.buttonStyle(AppButtonStyle())
                }
            }.disabled(launching || control.queuedLaunchClaimID != nil)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A plan whose step ran without the project's secrets and needed one. Only the user's click starts it with the project's own rights.
struct NarrowAccessBlockedCard: View {
    let model: WorkspaceModel
    let plan: HandoffPlan
    @State private var launching = false

    static var launchTitle: String { L10n.text("Запустить вручную с полными правами", "Launch manually with full access") }

    var body: some View {
        let step = model.remainingStepsForAutoAdvanceReview(plan: plan).first
        VStack(alignment: .leading, spacing: .ui(6)) {
            Label(L10n.text("Шагу не хватило доступа", "The step needs more access"), systemImage: "lock.circle.fill")
                .font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.attentionInk)
            if let step {
                Text(verbatim: "\(step.targetProjectName) · \(plan.title) · \(step.title)").font(.ui(.caption)).foregroundStyle(AppPalette.inkSoft)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(HandoffPlanPauseReason.narrowAccessBlocked.localizedDescription()).font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk)
                .fixedSize(horizontal: false, vertical: true)
            Button(Self.launchTitle) {
                launching = true
                Task { await model.launchNarrowBlockedStepManually(planID: plan.id); launching = false }
            }
            .buttonStyle(AppButtonStyle(kind: .primary)).disabled(launching || step == nil)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
