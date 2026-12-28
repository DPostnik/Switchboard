import SwiftUI
import AppCore
import AppTranscript

/// Settings → Advanced → Semantic Memory: global opt-in toggle, one-time SHA-256-pinned `funes`
/// runtime & offline model weights installer, and indexing status.
struct SemanticMemorySettingsView: View {
    @ObservedObject var model: WorkspaceModel

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { model.state.isSemanticMemoryEnabled },
            set: { model.setSemanticMemoryEnabled($0) }
        )
    }

    var body: some View {
        AppSettingsCard(L10n.text("Семантическая память (funes)", "Semantic memory (funes)")) {
            Text(L10n.text(
                "Локальный поиск по смыслу по завершённым чатам Claude Code, Codex и Antigravity без затрат на LLM. По умолчанию выключено. Когда включено, каждый проект хранится в своей изолированной папке; общие скоупы (personal, acedia и др.) задаются в настройках проекта. Координатор Обзора имеет доступ только на чтение к скоупу personal.",
                "Local semantic recall across completed Claude Code, Codex, and Antigravity chats with zero LLM cost. Off by default. When enabled, each project uses its own isolated index; shared scopes (personal, acedia, etc.) are configured per project. The Overview coordinator gets read-only access strictly to the personal scope."
            ))
            .font(.ui(.callout)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)

            Toggle(isOn: enabledBinding) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L10n.text("Включить локальную семантическую память", "Enable local semantic memory"))
                        .font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
                    Text(L10n.text("Предоставляет агентам офлайн-инструмент switchboard_memory (recall/get)",
                                   "Exposes the offline read-only switchboard_memory MCP server (recall/get)"))
                        .font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                }
            }
            .toggleStyle(.switch)

            statusPanel

            HStack(spacing: .ui(8)) {
                if !model.semanticMemoryStatus.binaryInstalled || !model.semanticMemoryStatus.modelsReady {
                    Button(model.semanticMemoryStatus.state == .installing
                           ? L10n.text("Установка…", "Installing…")
                           : L10n.text("Установить бинарник и модели", "Install binary & models")) {
                        model.installSemanticMemoryRuntime()
                    }
                    .buttonStyle(AppButtonStyle(kind: .primary, compact: true))
                    .disabled(model.semanticMemoryStatus.state == .installing)
                }
                if model.state.isSemanticMemoryEnabled && model.semanticMemoryStatus.binaryInstalled && model.semanticMemoryStatus.modelsReady {
                    Button(model.semanticMemoryStatus.state == .indexing
                           ? L10n.text("Индексация…", "Indexing…")
                           : L10n.text("Проиндексировать сейчас", "Index now")) {
                        model.syncSemanticMemoryNow()
                    }
                    .buttonStyle(AppButtonStyle(compact: true))
                    .disabled(model.semanticMemoryStatus.state == .indexing)
                }
                Button(L10n.text("Обновить статус", "Refresh status")) {
                    model.refreshSemanticMemoryStatus()
                }
                .buttonStyle(AppButtonStyle(kind: .text, compact: true))
            }

            Text(L10n.text(
                "Бинарник funes (SHA-256) и веса моделей скачиваются один раз при установке в ~/Library/Application Support/Switchboard/funes/, после чего индексация и поиск работают строго офлайн (HF_HUB_OFFLINE=1) и не запускаются во время сборок или тестов.",
                "The SHA-256-pinned funes binary and model weights download once into ~/Library/Application Support/Switchboard/funes/. Indexing and recall then run strictly offline (HF_HUB_OFFLINE=1) and defer while builds or tests are running."
            ))
            .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { model.refreshSemanticMemoryStatus() }
    }

    private var statusPanel: some View {
        let status = model.semanticMemoryStatus
        return VStack(alignment: .leading, spacing: .ui(6)) {
            HStack(spacing: .ui(8)) {
                Image(systemName: statusIcon(status.state))
                    .foregroundStyle(statusColor(status.state))
                Text(statusTitle(status.state))
                    .font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
                Spacer()
                if status.indexedScopeCount > 0 {
                    Text(L10n.text("Скоупов: \(status.indexedScopeCount)", "Scopes: \(status.indexedScopeCount)"))
                        .font(.ui(.caption)).foregroundStyle(AppPalette.muted)
                }
            }
            HStack(spacing: .ui(14)) {
                Label(
                    status.binaryInstalled
                        ? L10n.text("Бинарник проверен", "Binary verified")
                        : L10n.text("Бинарник не установлен", "Binary not installed"),
                    systemImage: status.binaryInstalled ? "checkmark.circle" : "circle.dashed"
                )
                Label(
                    status.modelsReady
                        ? L10n.text("Модели в кэше (офлайн)", "Models cached (offline)")
                        : L10n.text("Модели не скачаны", "Models not downloaded"),
                    systemImage: status.modelsReady ? "checkmark.circle" : "circle.dashed"
                )
            }
            .font(.ui(.caption)).foregroundStyle(AppPalette.muted)
            if let last = status.lastIndexedAt {
                Text(L10n.text("Последняя индексация: ", "Last indexed: ") + last.formatted(date: .abbreviated, time: .shortened))
                    .font(.ui(.caption)).foregroundStyle(AppPalette.muted)
            }
            if let message = status.message, !message.isEmpty {
                Text(message)
                    .font(.ui(.caption))
                    .foregroundStyle(status.state == .error ? AppPalette.attentionInk : AppPalette.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, .ui(10)).padding(.vertical, .ui(8))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AppPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
    }

    private func statusIcon(_ state: SemanticMemoryRuntimeStatus.State) -> String {
        switch state {
        case .disabled: return "pause.circle"
        case .notInstalled: return "arrow.down.circle"
        case .installing, .indexing: return "arrow.triangle.2.circlepath"
        case .ready: return "checkmark.circle.fill"
        case .deferredBusy: return "clock"
        case .error: return "exclamationmark.triangle"
        }
    }

    private func statusColor(_ state: SemanticMemoryRuntimeStatus.State) -> Color {
        switch state {
        case .ready: return AppPalette.accentDeep
        case .error: return AppPalette.attentionInk
        default: return AppPalette.muted
        }
    }

    private func statusTitle(_ state: SemanticMemoryRuntimeStatus.State) -> String {
        switch state {
        case .disabled: return L10n.text("Выключено", "Off")
        case .notInstalled: return L10n.text("Требуется одноразовая установка", "One-time install required")
        case .installing: return L10n.text("Скачивание и проверка…", "Downloading and verifying…")
        case .ready: return L10n.text("Готово (офлайн)", "Ready (offline)")
        case .indexing: return L10n.text("Фоновая индексация…", "Indexing in background…")
        case .deferredBusy: return L10n.text("Отложено (система занята)", "Deferred (system busy)")
        case .error: return L10n.text("Ошибка", "Error")
        }
    }
}
