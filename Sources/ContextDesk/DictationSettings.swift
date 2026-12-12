import ContextCore
import SwiftUI

/// Settings: voice input through the speech service of Claude Code.
struct DictationSettings: View {
    @State private var checking = false
    @State private var result: String?
    @AppStorage(DictationController.enabledKey) private var enabled = true
    @AppStorage(DictationController.languageKey) private var language = "ru"
    var body: some View {
        DeskSettingsCard(L10n.text("Голосовой ввод", "Voice input")) {
            Toggle(L10n.text("Кнопка диктовки в поле сообщения", "Dictation button in the message field"), isOn: $enabled)
                .toggleStyle(.switch)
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
            Text(L10n.text("Кнопка с микрофоном начинает диктовку, повторное нажатие, Enter или Esc останавливает её; ещё один Esc удаляет надиктованный текст. Слова появляются в поле сообщения; сообщение не отправляется само. Диктовка использует сервис распознавания речи Anthropic, тот же, что у команды /voice в Claude Code. Switchboard подключается к нему напрямую со входом в Claude из профиля приложения. Правила Anthropic не описывают такое использование сторонними приложениями, поэтому риск для аккаунта остаётся.",
                           "The microphone button starts dictation; pressing it again, Return or Esc stops it; one more Esc removes the dictated text. The words appear in the message field; the message is not sent by itself. Dictation uses Anthropic's speech recognition service, the one behind /voice in Claude Code. Switchboard connects to it directly with the Claude sign-in of the app profile. Anthropic's rules do not cover this use by third-party apps, so a risk to the account remains."))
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
            Text(result ?? L10n.text("Проверка открывает одно соединение без звука и показывает ответ сервиса.",
                                      "The check opens one connection without audio and shows the service's answer."))
                .font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}
