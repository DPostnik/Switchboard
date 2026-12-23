import ContextCore
import SwiftUI

/// Settings: voice input through the speech service of Claude Code.
struct DictationSettings: View {
    var expandTrigger: Int = 0
    @State private var checking = false
    @State private var result: String?
    @State private var detailsExpanded = false
    @AppStorage(DictationController.enabledKey) private var enabled = true
    @AppStorage(DictationController.languageKey) private var language = "ru"

    var body: some View {
        DeskSettingsCard(L10n.text("Голосовой ввод", "Voice input")) {
            Toggle(L10n.text("Кнопка диктовки в поле сообщения", "Dictation button in the message field"), isOn: $enabled)
                .toggleStyle(.switch).pointingHandCursor()
            if enabled {
                DeskLabeledSelect(
                    title: L10n.text("Язык диктовки", "Dictation language"),
                    selection: $language,
                    options: AgentIntegrationFactory.dictationLanguages.map { code in
                        DeskSelectOption(
                            value: code,
                            title: (L10n.language.locale.localizedString(forLanguageCode: code) ?? code).capitalized(with: L10n.language.locale)
                        )
                    }
                )
            }
            Text(L10n.text("Нажми микрофон для диктовки; повторное нажатие, Enter или Esc остановят запись (второй Esc очистит текст).",
                           "Click the microphone to dictate; press it again, Return, or Esc to stop (a second Esc clears the text)."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            DisclosureGroup(L10n.text("Подробности и проверка связи", "Details & connection check"), isExpanded: $detailsExpanded) {
                VStack(alignment: .leading, spacing: .ui(8)) {
                    Text(L10n.text("Диктовка использует сервис распознавания речи Anthropic с твоим входом Claude в Switchboard. Правила Anthropic не описывают сторонний доступ, поэтому риск для аккаунта остаётся.",
                                   "Dictation uses Anthropic’s speech service with your Switchboard Claude sign-in. Anthropic’s terms do not cover third-party access, so account risk remains."))
                        .font(.ui(.caption)).foregroundStyle(.secondary)
                    Button(checking ? L10n.text("Проверка…", "Checking…") : L10n.text("Проверить соединение", "Check connection")) {
                        checking = true; result = nil
                        Task {
                            result = await AgentIntegrationFactory.checkDictationConnection()
                            checking = false
                        }
                    }
                    .buttonStyle(DeskButtonStyle(compact: true))
                    .disabled(checking)
                    Text(result ?? L10n.text("Открывает тестовое соединение без звука и показывает ответ сервиса.",
                                              "Opens one test connection without audio and shows the service’s response."))
                        .font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
                }
                .padding(.top, .ui(6))
            }
        }
        .onChange(of: expandTrigger) { _, value in
            if value > 0 { detailsExpanded = true }
        }
    }
}
