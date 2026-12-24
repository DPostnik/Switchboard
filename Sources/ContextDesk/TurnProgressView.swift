import AppKit
import SwiftUI
import AgentContract
import ContextCore
import ContextTranscript

/// Compact composer-aligned strip showing the running turn's Russian/English progress summary and checklist.
/// Reads `model.activity.turnProgress` directly so periodic updates render only this strip, not the chat or sidebar.
struct TurnProgressBar: View {
    @ObservedObject var model: DeskModel
    let chatID: String
    let columnWidth: CGFloat
    @State private var showing = false
    @State private var edge = CompactPopoverPlacement.fallback.edge
    @State private var panelHeight: CGFloat = TurnProgressPanel.preferredHeight
    @State private var anchor = ScreenFrameProbe()
    @State private var themeStore = AppThemeStore.shared

    var body: some View {
        let _ = themeStore.theme
        if model.isBusy(threadID: chatID), let progress = model.activity.turnProgress[chatID] {
            HStack(spacing: .ui(8)) {
                Button { openPanel() } label: {
                    HStack(spacing: .ui(6)) {
                        if progress.isRefreshing {
                            ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                        } else {
                            Image(systemName: progress.latest != nil ? "sparkles" : "list.bullet.clipboard")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(progress.lastError != nil && progress.latest == nil ? DeskPalette.attention : DeskPalette.accentDeep)
                        }
                        Text(headline(for: progress))
                            .foregroundStyle(progress.latest != nil ? DeskPalette.inkSoft : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PointerButtonStyle(base: .plain))

                if !progress.steps.isEmpty {
                    Text("\(progress.completedStepCount)/\(progress.steps.count)")
                        .font(.ui(.caption).monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, .ui(6)).padding(.vertical, .ui(2))
                        .background(DeskPalette.subtle, in: Capsule())
                        .fixedSize()
                }

                if let updated = progress.latest?.generatedAt {
                    Text(updated.formatted(date: .omitted, time: .shortened))
                        .font(.ui(.caption).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .fixedSize()
                } else {
                    TimelineView(.periodic(from: progress.startedAt, by: 1)) { context in
                        let elapsed = max(0, Int(context.date.timeIntervalSince(progress.startedAt)))
                        Text(ResponseTiming.duration(elapsed))
                            .font(.ui(.caption).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }

                Button { model.refreshTurnProgress(chatID: chatID, manual: true) } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(progress.isRefreshing ? Color.secondary.opacity(0.5) : DeskPalette.inkSoft)
                        .frame(width: 22, height: 20)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PointerButtonStyle(base: .plain))
                .disabled(progress.isRefreshing)
                .help(L10n.text("Обновить AI-сводку хода", "Refresh AI turn progress summary"))
                .accessibilityLabel(L10n.text("Обновить AI-сводку хода", "Refresh AI turn progress"))

                Button { openPanel() } label: {
                    HStack(spacing: .ui(3)) {
                        Text(L10n.text("Показать", "Show")).fontWeight(.medium)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    }
                    .fixedSize()
                    .foregroundStyle(DeskPalette.accentDeep)
                }
                .buttonStyle(PointerButtonStyle(base: .plain))
            }
            .font(.ui(.callout))
            .padding(.horizontal, .ui(10)).padding(.vertical, .ui(6))
            .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(DeskPalette.border, lineWidth: 1))
            .help(L10n.text("Открыть промежуточную сводку хода на русском", "Open live turn progress summary"))
            .background(ScreenFrameReader(probe: anchor))
            .popover(isPresented: $showing, arrowEdge: edge) {
                TurnProgressPanel(model: model, chatID: chatID, height: panelHeight)
                    .deskPopoverSurface(background: DeskPalette.canvas)
            }
            .frame(maxWidth: columnWidth, alignment: .leading)
            .padding(.horizontal, .ui(24)).padding(.vertical, .ui(4))
        }
    }

    private func openPanel() {
        let placement = anchor.compactPlacement
        edge = placement.edge
        panelHeight = TurnProgressPanel.height(for: placement)
        showing = true
    }

    private func headline(for progress: TurnProgressState) -> String {
        if progress.isRefreshing, progress.latest?.currentStep.isEmpty != false {
            return L10n.text("Готовит AI-сводку хода…", "Preparing AI progress summary…")
        }
        if let action = progress.currentAction { return action }
        if let error = progress.lastError, !error.isEmpty {
            return L10n.text("Сводка недоступна — нажми «Обновить»", "Summary unavailable — click Refresh")
        }
        if model.turnProgressAutoSummaryEnabled() {
            return L10n.text("Ход выполняется · сводка обновится автоматически", "Turn in progress · summary updates automatically")
        }
        return L10n.text("Ход выполняется · нажми ↻ для AI-сводки", "Turn in progress · click ↻ for AI summary")
    }

    static func freshnessLabel(since date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        if seconds < 15 { return L10n.text("только что", "just now") }
        if seconds < 60 { return L10n.text("\(seconds) с назад", "\(seconds)s ago") }
        let minutes = seconds / 60
        return L10n.text("\(minutes) мин назад", "\(minutes)m ago")
    }
}

/// Says since when and on what the running turn is stuck, with Stop and Retry; before that, how large the tool
/// arguments the model is writing have grown, with Stop.
struct TurnStallBanner: View {
    @ObservedObject var model: DeskModel
    let chatID: String
    let columnWidth: CGFloat
    @State private var themeStore = AppThemeStore.shared

    var body: some View {
        let _ = themeStore.theme
        let stall = model.activity.turnStalls[chatID], argument = model.activity.toolArgumentProgress[chatID]
        if model.isBusy(threadID: chatID), stall != nil || argument != nil {
            HStack(spacing: .ui(8)) {
                if stall != nil {
                    Image(systemName: "exclamationmark.circle").foregroundStyle(DeskPalette.attention)
                } else {
                    ProgressView().controlSize(.mini).frame(width: 12, height: 12)
                }
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(stall?.headline(now: context.date) ?? argument?.formattedLabel(now: context.date) ?? "")
                        .foregroundStyle(stall != nil ? DeskPalette.attentionInk : DeskPalette.inkSoft)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button(L10n.text("Остановить", "Stop")) { Task { await model.interruptThread(chatID) } }
                    .help(L10n.text("Остановить ход. Запрос не будет отправлен снова.", "Stop the turn. The request is not sent again."))
                if stall != nil {
                    Button(L10n.text("Повторить", "Retry")) { Task { await model.retryStuckTurn(chatID) } }
                        .disabled(model.priorityMessageID != nil)
                        .help(L10n.text("Остановить ход и отправить тот же запрос ещё раз.", "Stop the turn and send the same request again."))
                }
            }
            .controlSize(.small)
            .font(.ui(.callout))
            .padding(.horizontal, .ui(10)).padding(.vertical, .ui(6))
            .background(stall != nil ? DeskPalette.attentionWash : DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(stall != nil ? DeskPalette.attentionBorder : DeskPalette.border, lineWidth: 1))
            .frame(maxWidth: columnWidth, alignment: .leading)
            .padding(.horizontal, .ui(24)).padding(.vertical, .ui(4))
        }
    }
}

/// Popover showing the structured live progress digest: current step, completed milestones, checklist, and minute-by-minute history.
struct TurnProgressPanel: View {
    static let width: CGFloat = 560
    static let preferredHeight: CGFloat = 540

    static func height(for placement: CompactPopoverPlacement) -> CGFloat {
        min(preferredHeight, max(CompactPopoverPlacement.minimumHeight, placement.maxHeight))
    }

    @ObservedObject var model: DeskModel
    let chatID: String
    var height: CGFloat = TurnProgressPanel.preferredHeight
    @State private var showHistory = false
    @State private var themeStore = AppThemeStore.shared

    var body: some View {
        let _ = themeStore.theme
        let progress = model.activity.turnProgress[chatID]
        let connection = model.connectionOfChat(chatID)
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: .ui(8)) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(DeskPalette.accentDeep)
                Text(L10n.text("Ход работы", "Turn progress"))
                    .font(.ui(.headline))
                    .foregroundStyle(DeskPalette.ink)
                if let modelID = progress?.latest?.model {
                    Text(model.turnProgressModelTitle(modelID, connection: connection))
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, .ui(6)).padding(.vertical, .ui(2))
                        .background(DeskPalette.subtle, in: Capsule())
                }
                Spacer(minLength: 0)
                if let progress {
                    Button { model.refreshTurnProgress(chatID: chatID, manual: true) } label: {
                        HStack(spacing: .ui(4)) {
                            if progress.isRefreshing {
                                ProgressView().controlSize(.mini).frame(width: 11, height: 11)
                            } else {
                                Image(systemName: "arrow.clockwise").font(.system(size: 11, weight: .medium))
                            }
                            Text(L10n.text("Обновить", "Refresh"))
                        }
                        .font(.ui(.caption).weight(.medium))
                        .foregroundStyle(DeskPalette.accentDeep)
                    }
                    .buttonStyle(PointerButtonStyle(base: .plain))
                    .disabled(progress.isRefreshing)
                }
            }
            .padding(.horizontal, .ui(16)).padding(.vertical, .ui(12))

            Divider().overlay(DeskPalette.border)

            if let progress {
                ScrollView {
                    VStack(alignment: .leading, spacing: .ui(12)) {
                        if let latest = progress.latest {
                            sectionCard(title: L10n.text("Сейчас делает", "Currently doing")) {
                                Text(latest.currentStep)
                                    .font(.ui(.body))
                                    .foregroundStyle(DeskPalette.ink)
                                    .textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let next = latest.nextStep, !next.isEmpty {
                                    HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                                        Text(L10n.text("Дальше:", "Next:"))
                                            .font(.ui(.caption).weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        Text(next)
                                            .font(.ui(.caption))
                                            .foregroundStyle(DeskPalette.inkSoft)
                                            .textSelection(.enabled)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .padding(.top, .ui(2))
                                }
                                Text(L10n.text("Обновлено на \(ResponseTiming.duration(latest.elapsedSeconds)) хода",
                                               "Updated at \(ResponseTiming.duration(latest.elapsedSeconds)) into turn"))
                                    .font(.ui(.caption))
                                    .foregroundStyle(.secondary)
                            }

                            if !latest.done.isEmpty {
                                sectionCard(title: L10n.text("Что уже сделано", "Completed so far")) {
                                    VStack(alignment: .leading, spacing: .ui(6)) {
                                        ForEach(Array(latest.done.enumerated()), id: \.offset) { _, item in
                                            HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 11))
                                                    .foregroundStyle(DeskPalette.accent)
                                                Text(item)
                                                    .font(.ui(.callout))
                                                    .foregroundStyle(DeskPalette.inkSoft)
                                                    .textSelection(.enabled)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                        }
                                    }
                                }
                            }
                        } else {
                            if let tool = progress.activeToolTitle, !tool.isEmpty {
                                sectionCard(title: L10n.text("Последнее действие", "Latest activity")) {
                                    Text(tool)
                                        .font(.ui(.callout))
                                        .foregroundStyle(DeskPalette.ink)
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            sectionCard(title: L10n.text("AI-сводка хода", "AI summary")) {
                                HStack(spacing: .ui(8)) {
                                    if progress.isRefreshing {
                                        ProgressView().controlSize(.small)
                                        Text(L10n.text("Собирает AI-сводку по ходу работы…", "Building AI progress summary…"))
                                            .font(.ui(.callout)).foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    } else if model.turnProgressAutoSummaryEnabled() {
                                        Text(L10n.text("Автоматическая AI-сводка появляется раз в минуту на долгих ходах. Можно нажать «Обновить» прямо сейчас.",
                                                       "Automatic AI summaries run once per minute during long turns. You can also click Refresh now."))
                                            .font(.ui(.callout)).foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    } else {
                                        Text(L10n.text("Автоматическая AI-сводка отключена для экономии токенов. Нажми «Обновить» для сводки по запросу или включи авто-сводку в Настройках → Основные.",
                                                       "Automatic AI summaries are off to save tokens. Click Refresh for an on-demand summary, or enable auto-summary in Settings → General."))
                                            .font(.ui(.callout)).foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                        }

                        if !progress.steps.isEmpty {
                            sectionCard(title: L10n.text("Шаги (\(progress.completedStepCount)/\(progress.steps.count))",
                                                         "Steps (\(progress.completedStepCount)/\(progress.steps.count))")) {
                                VStack(alignment: .leading, spacing: .ui(5)) {
                                    ForEach(Array(progress.steps.enumerated()), id: \.offset) { _, step in
                                        HStack(alignment: .firstTextBaseline, spacing: .ui(6)) {
                                            stepIcon(step.status)
                                            Text(step.title)
                                                .font(.ui(.callout).weight(step.status == .inProgress ? .medium : .regular))
                                                .foregroundStyle(step.status == .completed ? .secondary : DeskPalette.inkSoft)
                                                .strikethrough(step.status == .completed)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                    }
                                }
                            }
                        }

                        if progress.history.count > 1 {
                            VStack(alignment: .leading, spacing: .ui(8)) {
                                Button { showHistory.toggle() } label: {
                                    HStack(spacing: .ui(4)) {
                                        Image(systemName: showHistory ? "chevron.down" : "chevron.right")
                                            .font(.system(size: 10, weight: .semibold))
                                        Text(L10n.text("Срезы по ходу (\(progress.history.count))", "Checkpoints (\(progress.history.count))"))
                                            .font(.ui(.caption).weight(.semibold))
                                    }
                                    .foregroundStyle(.secondary)
                                }
                                .buttonStyle(PointerButtonStyle(base: .plain))

                                if showHistory {
                                    VStack(alignment: .leading, spacing: .ui(6)) {
                                        ForEach(Array(progress.history.reversed())) { entry in
                                            HStack(alignment: .firstTextBaseline, spacing: .ui(8)) {
                                                Text(ResponseTiming.duration(entry.elapsedSeconds))
                                                    .font(.ui(.caption).monospacedDigit().weight(.medium))
                                                    .foregroundStyle(.secondary)
                                                    .frame(width: 52, alignment: .leading)
                                                Text(entry.currentStep)
                                                    .font(.ui(.caption))
                                                    .foregroundStyle(DeskPalette.inkSoft)
                                                    .textSelection(.enabled)
                                                    .fixedSize(horizontal: false, vertical: true)
                                            }
                                            .padding(.horizontal, .ui(10)).padding(.vertical, .ui(6))
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(DeskPalette.border, lineWidth: 1))
                                        }
                                    }
                                }
                            }
                        }

                        if let error = progress.lastError, !error.isEmpty {
                            Text(L10n.text("Последнее обновление не удалось: ", "Last refresh failed: ") + error)
                                .font(.ui(.caption))
                                .foregroundStyle(DeskPalette.problem)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.ui(16))
                    .background(OverlayScrollers())
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                Text(L10n.text("Активного хода нет.", "No active turn."))
                    .font(.ui(.callout))
                    .foregroundStyle(.secondary)
                    .padding(.ui(16))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        // Explicit height from frame 1: SwiftUI ScrollView inside NSPopover otherwise collapses to minHeight
        // and resizes downward on macOS 26 when live updates arrive or sections expand.
        .frame(width: Self.width, height: height, alignment: .topLeading)
    }

    @ViewBuilder
    private func sectionCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: .ui(6)) {
            Text(title)
                .font(.ui(.caption).weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
        .padding(.ui(12))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(DeskPalette.borderStrong, lineWidth: 1))
    }

    @ViewBuilder
    private func stepIcon(_ status: AgentPlan.Entry.Status) -> some View {
        switch status {
        case .completed:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(DeskPalette.accent)
        case .inProgress:
            Image(systemName: "circle.lefthalf.filled").font(.system(size: 11)).foregroundStyle(DeskPalette.attention)
        case .pending:
            Image(systemName: "circle").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

/// Settings toggle for opt-in periodic automatic AI turn progress summaries (off by default to avoid background token spend).
struct TurnProgressSettings: View {
    @AppStorage(TurnProgress.autoSummaryPreferenceKey) private var autoSummaryEnabled = false

    var body: some View {
        DeskSettingsCard(L10n.text("Сводка долгих ходов", "Long-turn progress summary")) {
            Toggle(
                L10n.text("Автоматическая AI-сводка каждые 60 с (Antigravity)",
                          "Automatic AI summary every 60s (Antigravity)"),
                isOn: $autoSummaryEnabled
            ).pointingHandCursor()
            Text(L10n.text(
                "Когда выключено, панель прогресса работает с нулевым расходом токенов (шаги, активный инструмент и таймер), а AI-сводку можно запросить вручную кнопкой ↻.",
                "When off, the progress bar uses zero tokens (steps, active tool, and timer), and you can still request an AI summary manually with ↻."
            ))
            .font(.ui(.caption))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}
