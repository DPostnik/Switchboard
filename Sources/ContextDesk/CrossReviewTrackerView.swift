import AppKit
import SwiftUI
import ContextCore
import ContextTranscript

/// Composer-aligned strip showing the chat's persistent `/cross-review` stage tracker.
/// Remains visible across turn interruptions and app restarts until explicitly dismissed.
struct CrossReviewBar: View {
    @ObservedObject var model: DeskModel
    let chatID: String
    let columnWidth: CGFloat
    @State private var showing = false
    @State private var edge = CompactPopoverPlacement.fallback.edge
    @State private var panelHeight: CGFloat = CrossReviewPanel.preferredHeight
    @State private var anchor = ScreenFrameProbe()
    @State private var themeStore = AppThemeStore.shared

    var body: some View {
        let _ = themeStore.theme
        if let review = model.chat(chatID)?.crossReview {
            let busy = model.isBusy(threadID: chatID)
            let reviewActive = model.isCrossReviewActive(chatID: chatID)
            let active = busy || reviewActive
            HStack(spacing: .ui(8)) {
                Button { openPanel() } label: {
                    HStack(spacing: .ui(6)) {
                        statusLeadingIcon(review: review, active: active)
                        Text(headline(for: review))
                            .foregroundStyle(review.status == .failed ? DeskPalette.problem : DeskPalette.inkSoft)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PointerButtonStyle(base: .plain))

                if review.status == .running, let active = review.activeStage?.stage, active.status == .inProgress, let startedAt = active.startedAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let elapsed = max(0, Int(context.date.timeIntervalSince(startedAt)))
                        Text(ResponseTiming.duration(elapsed))
                            .font(.ui(.caption).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }

                if let round = review.rounds.first(where: { $0.number == review.currentRound }) ?? review.rounds.last {
                    stageDots(for: round)
                }

                Text(L10n.text("Р\(review.currentRound)/\(review.totalRounds)", "R\(review.currentRound)/\(review.totalRounds)"))
                    .font(.ui(.caption).monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, .ui(6)).padding(.vertical, .ui(2))
                    .background(DeskPalette.subtle, in: Capsule())
                    .fixedSize()

                if review.isResumable && !active {
                    Button { Task { await model.resumeCrossReview(chatID: chatID) } } label: {
                        HStack(spacing: .ui(3)) {
                            Image(systemName: "play.fill").font(.system(size: 9, weight: .semibold))
                            Text(L10n.text("Продолжить", "Resume")).fontWeight(.medium)
                        }
                        .fixedSize()
                        .foregroundStyle(DeskPalette.accentDeep)
                    }
                    .buttonStyle(PointerButtonStyle(base: .plain))
                    .help(L10n.text("Продолжить кросс-ревью с сохранённого этапа", "Resume cross-review from the saved stage"))
                }

                if review.status == .running && reviewActive && !busy {
                    Button { model.stopActiveCrossReview(chatID: chatID) } label: {
                        HStack(spacing: .ui(3)) {
                            Image(systemName: "stop.fill").font(.system(size: 8, weight: .semibold))
                            Text(L10n.text("Остановить", "Stop")).fontWeight(.medium)
                        }
                        .fixedSize()
                        .foregroundStyle(DeskPalette.problem)
                    }
                    .buttonStyle(PointerButtonStyle(base: .plain))
                    .help(L10n.text("Остановить фоновое ревью и сохранить прогресс", "Stop background review and preserve progress"))
                }

                Button { openPanel() } label: {
                    HStack(spacing: .ui(3)) {
                        Text(L10n.text("Этапы", "Stages")).fontWeight(.medium)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .fixedSize()
                    .foregroundStyle(DeskPalette.accentDeep)
                }
                .buttonStyle(PointerButtonStyle(base: .plain))

                if !(active && review.status == .running) {
                    Button { model.dismissCrossReview(chatID: chatID) } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(PointerButtonStyle(base: .plain))
                    .help(L10n.text("Скрыть трекер кросс-ревью и очистить артефакты", "Dismiss cross-review tracker and clear artifacts"))
                    .accessibilityLabel(L10n.text("Скрыть трекер кросс-ревью", "Dismiss cross-review tracker"))
                }
            }
            .font(.ui(.callout))
            .padding(.horizontal, .ui(10)).padding(.vertical, .ui(6))
            .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(borderColor(for: review), lineWidth: 1))
            .help(L10n.text("Открыть трекер этапов кросс-ревью", "Open cross-review stage tracker"))
            .background(ScreenFrameReader(probe: anchor))
            .popover(isPresented: $showing, arrowEdge: edge) {
                CrossReviewPanel(model: model, chatID: chatID, height: panelHeight)
                    .deskPopoverSurface(background: DeskPalette.canvas)
            }
            .frame(maxWidth: columnWidth, alignment: .leading)
            .padding(.horizontal, .ui(24)).padding(.vertical, .ui(4))
        }
    }

    private func openPanel() {
        let placement = anchor.compactPlacement
        edge = placement.edge
        panelHeight = CrossReviewPanel.height(for: placement)
        showing = true
    }

    @ViewBuilder
    private func statusLeadingIcon(review: CrossReviewState, active: Bool) -> some View {
        switch review.status {
        case .running:
            if active {
                ProgressView().controlSize(.mini).frame(width: 12, height: 12)
            } else {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DeskPalette.attention)
            }
        case .paused:
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DeskPalette.attention)
        case .completed:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DeskPalette.accent)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DeskPalette.problem)
        }
    }

    private func borderColor(for review: CrossReviewState) -> Color {
        switch review.status {
        case .paused: return DeskPalette.attention.opacity(0.45)
        case .failed: return DeskPalette.problem.opacity(0.45)
        default: return DeskPalette.border
        }
    }

    @ViewBuilder
    private func stageDots(for round: CrossReviewRound) -> some View {
        HStack(spacing: .ui(3)) {
            ForEach(round.stages, id: \.kind) { stage in
                Circle()
                    .fill(dotColor(for: stage.status))
                    .frame(width: 6, height: 6)
            }
        }
        .fixedSize()
        .accessibilityHidden(true)
    }

    private func dotColor(for status: CrossReviewStageStatus) -> Color {
        switch status {
        case .completed: return DeskPalette.accent
        case .inProgress: return DeskPalette.accentDeep
        case .interrupted: return DeskPalette.attention
        case .failed: return DeskPalette.problem
        case .pending: return Color.secondary.opacity(0.3)
        }
    }

    private func headline(for review: CrossReviewState) -> String {
        switch review.status {
        case .completed:
            return L10n.text("Кросс-ревью завершено · \(review.completedReviewRounds)/\(review.totalRounds) раундов",
                             "Cross-review completed · \(review.completedReviewRounds)/\(review.totalRounds) rounds")
        case .paused:
            if let active = review.activeStage {
                return L10n.text("Кросс-ревью на паузе · \(Self.stageLabel(active.stage.kind, round: active.round))",
                                 "Cross-review paused · \(Self.stageLabel(active.stage.kind, round: active.round))")
            }
            return L10n.text("Кросс-ревью на паузе", "Cross-review paused")
        case .failed:
            return L10n.text("Ошибка кросс-ревью · раунд \(review.currentRound)",
                             "Cross-review failed · round \(review.currentRound)")
        case .running:
            guard let active = review.activeStage else {
                return L10n.text("Кросс-ревью выполняется…", "Cross-review running…")
            }
            switch active.stage.kind {
            case .draft:
                return active.round == 1
                    ? L10n.text("Кросс-ревью · Автор готовит черновик плана", "Cross-review · Author drafting plan")
                    : L10n.text("Кросс-ревью · Автор дорабатывает план (раунд \(active.round))", "Cross-review · Author revising plan (round \(active.round))")
            case .review:
                let modelName = model.crossReviewModelTitle(active.stage.model ?? review.defaultReviewerModel)
                let effort = (active.stage.effort ?? review.defaultReviewerEffort).capitalized
                return L10n.text("Кросс-ревью · Ревьюер \(modelName) (\(effort))",
                                 "Cross-review · Reviewer \(modelName) (\(effort))")
            case .feedback:
                return L10n.text("Кросс-ревью · Автор разбирает замечания раунда \(active.round)",
                                 "Cross-review · Author triaging round \(active.round) findings")
            }
        }
    }

    static func stageLabel(_ kind: CrossReviewStageKind, round: Int) -> String {
        switch kind {
        case .draft:
            return round == 1
                ? L10n.text("Черновик плана", "Plan draft")
                : L10n.text("Доработка плана", "Plan revision")
        case .review:
            return L10n.text("Изолированное ревью", "Isolated review")
        case .feedback:
            return L10n.text("Разбор фидбэка", "Feedback triage")
        }
    }
}

/// Popover showing the full round-by-round `/cross-review` timeline: Author draft -> Isolated reviewer -> Feedback triage.
struct CrossReviewPanel: View {
    static let width: CGFloat = 580
    static let preferredHeight: CGFloat = 560

    static func height(for placement: CompactPopoverPlacement) -> CGFloat {
        min(preferredHeight, max(CompactPopoverPlacement.minimumHeight, placement.maxHeight))
    }

    @ObservedObject var model: DeskModel
    let chatID: String
    var height: CGFloat = CrossReviewPanel.preferredHeight
    @State private var themeStore = AppThemeStore.shared

    var body: some View {
        let _ = themeStore.theme
        let review = model.chat(chatID)?.crossReview
        let busy = model.isBusy(threadID: chatID)
        let reviewActive = model.isCrossReviewActive(chatID: chatID)
        let active = busy || reviewActive
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: .ui(8)) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeskPalette.accentDeep)
                Text(L10n.text("Кросс-ревью плана", "Plan cross-review"))
                    .font(.ui(.headline))
                    .foregroundStyle(DeskPalette.ink)
                if let review {
                    statusPill(review.status)
                }
                Spacer(minLength: 0)
                if let review {
                    Text(L10n.text("Раунд \(review.currentRound) из \(review.totalRounds)",
                                   "Round \(review.currentRound) of \(review.totalRounds)"))
                        .font(.ui(.caption).monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, .ui(16)).padding(.vertical, .ui(12))

            Divider().overlay(DeskPalette.border)

            if let review {
                ScrollView {
                    VStack(alignment: .leading, spacing: .ui(12)) {
                        if !review.task.isEmpty {
                            VStack(alignment: .leading, spacing: .ui(4)) {
                                Text(L10n.text("Задача", "Task"))
                                    .font(.ui(.caption).weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(review.task)
                                    .font(.ui(.callout))
                                    .foregroundStyle(DeskPalette.inkSoft)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.ui(10))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(DeskPalette.border, lineWidth: 1))
                        }

                        if let reason = review.pauseReason, !reason.isEmpty, review.status == .paused || review.status == .failed {
                            HStack(alignment: .top, spacing: .ui(8)) {
                                Image(systemName: review.status == .failed ? "exclamationmark.triangle.fill" : "pause.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(review.status == .failed ? DeskPalette.problem : DeskPalette.attention)
                                    .padding(.top, 1)
                                Text(reason)
                                    .font(.ui(.callout))
                                    .foregroundStyle(DeskPalette.inkSoft)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.ui(10))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background((review.status == .failed ? DeskPalette.problem : DeskPalette.attention).opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10)
                                .stroke((review.status == .failed ? DeskPalette.problem : DeskPalette.attention).opacity(0.35), lineWidth: 1))
                        }

                        ForEach(review.rounds) { round in
                            roundCard(round: round, review: review)
                        }
                    }
                    .padding(.ui(16))
                    .background(OverlayScrollers())
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                if review.isResumable || (reviewActive && !busy && review.status == .running) || !(active && review.status == .running) {
                    Divider().overlay(DeskPalette.border)
                    HStack(spacing: .ui(10)) {
                        if review.isResumable {
                            Button { Task { await model.resumeCrossReview(chatID: chatID) } } label: {
                                Label(L10n.text("Продолжить с этапа", "Resume from saved stage"), systemImage: "play.fill")
                            }
                            .controlSize(.small)
                            .disabled(active)
                        }
                        if reviewActive && !busy && review.status == .running {
                            Button { model.stopActiveCrossReview(chatID: chatID) } label: {
                                Label(L10n.text("Остановить ревью", "Stop review"), systemImage: "stop.fill")
                            }
                            .controlSize(.small)
                        }
                        Spacer(minLength: 0)
                        if !(active && review.status == .running) {
                            Button { model.dismissCrossReview(chatID: chatID) } label: {
                                Text(L10n.text("Скрыть трекер", "Dismiss tracker"))
                            }
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, .ui(16)).padding(.vertical, .ui(10))
                }
            } else {
                Text(L10n.text("Активного кросс-ревью нет.", "No cross-review state."))
                    .font(.ui(.callout))
                    .foregroundStyle(.secondary)
                    .padding(.ui(16))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        // Explicit height from frame 1: SwiftUI ScrollView inside NSPopover otherwise collapses to minHeight
        // and resizes downward on macOS 26 when stage summaries arrive.
        .frame(width: Self.width, height: height, alignment: .topLeading)
    }

    @ViewBuilder
    private func statusPill(_ status: CrossReviewStatus) -> some View {
        let (label, color): (String, Color) = switch status {
        case .running: (L10n.text("В работе", "Running"), DeskPalette.accentDeep)
        case .paused: (L10n.text("Пауза", "Paused"), DeskPalette.attention)
        case .completed: (L10n.text("Завершено", "Completed"), DeskPalette.accent)
        case .failed: (L10n.text("Ошибка", "Failed"), DeskPalette.problem)
        }
        Text(label)
            .font(.ui(.caption).weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, .ui(7)).padding(.vertical, .ui(2))
            .background(color.opacity(0.12), in: Capsule())
    }

    @ViewBuilder
    private func roundCard(round: CrossReviewRound, review: CrossReviewState) -> some View {
        let reviewerModel = model.crossReviewModelTitle(round.reviewerModel ?? review.defaultReviewerModel)
        let reviewerEffort = (round.reviewerEffort ?? review.defaultReviewerEffort).capitalized
        VStack(alignment: .leading, spacing: .ui(10)) {
            HStack(spacing: .ui(6)) {
                Text(L10n.text("Раунд \(round.number)", "Round \(round.number)"))
                    .font(.ui(.caption).weight(.semibold))
                    .foregroundStyle(DeskPalette.ink)
                Spacer(minLength: 0)
                Text("\(reviewerModel) · \(reviewerEffort)")
                    .font(.ui(.caption).weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, .ui(6)).padding(.vertical, .ui(2))
                    .background(DeskPalette.subtle, in: Capsule())
            }

            stageRow(stage: round.draft, round: round.number, badge: review.authorModel.map { model.crossReviewModelTitle($0) })
            stageRow(stage: round.review, round: round.number, badge: "\(reviewerModel) · \(reviewerEffort)")
            stageRow(stage: round.feedback, round: round.number, badge: review.authorModel.map { model.crossReviewModelTitle($0) })
        }
        .padding(.ui(12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(DeskPalette.borderStrong, lineWidth: 1))
    }

    @ViewBuilder
    private func stageRow(stage: CrossReviewStage, round: Int, badge: String?) -> some View {
        HStack(alignment: .top, spacing: .ui(8)) {
            stageIcon(stage.status)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: .ui(3)) {
                HStack(spacing: .ui(6)) {
                    Text(CrossReviewBar.stageLabel(stage.kind, round: round))
                        .font(.ui(.callout).weight(stage.status == .inProgress ? .semibold : .medium))
                        .foregroundStyle(stage.status == .pending ? .secondary : DeskPalette.ink)
                    if stage.kind == .review, let badge {
                        Text(badge)
                            .font(.ui(.caption))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    stageTiming(stage)
                }
                if let summary = stage.summary, !summary.isEmpty {
                    Text(summary)
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.inkSoft)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let error = stage.error, !error.isEmpty {
                    Text(error)
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.problem)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else if stage.status == .inProgress {
                    Text(inProgressSubtitle(for: stage.kind))
                        .font(.ui(.caption))
                        .foregroundStyle(.secondary)
                } else if stage.status == .interrupted {
                    Text(L10n.text("Прервано — можно продолжить с этого этапа", "Interrupted — ready to resume from this stage"))
                        .font(.ui(.caption))
                        .foregroundStyle(DeskPalette.attention)
                }
            }
        }
    }

    @ViewBuilder
    private func stageTiming(_ stage: CrossReviewStage) -> some View {
        if stage.status == .inProgress, let startedAt = stage.startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(ResponseTiming.duration(max(0, Int(context.date.timeIntervalSince(startedAt)))))
                    .font(.ui(.caption).monospacedDigit())
                    .foregroundStyle(DeskPalette.accentDeep)
            }
        } else if let elapsed = stage.elapsedSeconds() {
            Text(ResponseTiming.duration(elapsed))
                .font(.ui(.caption).monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func stageIcon(_ status: CrossReviewStageStatus) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 12)).foregroundStyle(DeskPalette.accent)
        case .inProgress:
            ProgressView().controlSize(.mini).frame(width: 12, height: 12)
        case .interrupted:
            Image(systemName: "pause.circle.fill").font(.system(size: 12)).foregroundStyle(DeskPalette.attention)
        case .failed:
            Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(DeskPalette.problem)
        case .pending:
            Image(systemName: "circle").font(.system(size: 12)).foregroundStyle(.secondary.opacity(0.5))
        }
    }

    private func inProgressSubtitle(for kind: CrossReviewStageKind) -> String {
        switch kind {
        case .draft:
            return L10n.text("Автор собирает контекст и готовит план…", "Author is gathering context and drafting the plan…")
        case .review:
            return L10n.text("Изолированный ревьюер проверяет план…", "Isolated reviewer is evaluating the plan…")
        case .feedback:
            return L10n.text("Автор разбирает замечания и обновляет план…", "Author is triaging findings and revising the plan…")
        }
    }
}
