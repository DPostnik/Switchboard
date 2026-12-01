import ContextCore
import SwiftUI

/// Settings: voice input through the speech service of Claude Code.
struct DictationSettings: View {
    @State private var checking = false
    @State private var result: String?
    var body: some View {
        Section(L10n.text("Голосовой ввод", "Voice input")) {
            Text(L10n.text("Диктовка использует сервис распознавания речи Anthropic, тот же, что у команды /voice в Claude Code. Switchboard подключается к нему напрямую со входом в Claude из профиля приложения. Правила Anthropic не описывают такое использование сторонними приложениями, поэтому риск для аккаунта остаётся.",
                           "Dictation uses Anthropic's speech recognition service, the one behind /voice in Claude Code. Switchboard connects to it directly with the Claude sign-in of the app profile. Anthropic's rules do not cover this use by third-party apps, so a risk to the account remains."))
                .font(.ui(.caption)).foregroundStyle(.secondary)
            Button(checking ? L10n.text("Проверка…", "Checking…") : L10n.text("Проверить соединение", "Check connection")) {
                checking = true; result = nil
                Task {
                    result = await AgentIntegrationFactory.checkDictationConnection()
                    checking = false
                }
            }.disabled(checking)
            Text(result ?? L10n.text("Проверка открывает одно соединение без звука и показывает ответ сервиса.",
                                      "The check opens one connection without audio and shows the service's answer."))
                .font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}
