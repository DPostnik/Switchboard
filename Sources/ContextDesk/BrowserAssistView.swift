import SwiftUI
import ContextTranscript
import ContextCore

/// A tab in "Needs you" that an agent parked for the user: a CAPTCHA, a sign-in or another step only a person can do.
struct BrowserAssistRow: View {
    @ObservedObject var model: DeskModel
    let item: BrowserAssistCenter.Item

    var body: some View {
        let chat = item.chatID.flatMap(model.chat), hasAgent = model.parkedTabHasAgent(item), uncertain = item.tab.state == ParkedTab.closeUncertain
        OverviewActionRow {
            VStack(alignment: .leading, spacing: .ui(4)) {
                OverviewRowHeader(tag: OverviewTag(title: ChatState.Waiting.browser.shortTitle, tone: item.done ? .neutral : .attention),
                                  caption: [item.tab.site, chat?.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "), chat: chat)
                Text(verbatim: item.tab.reason).font(.ui(.body).weight(.semibold)).foregroundStyle(DeskPalette.ink).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                soft(status(item, hasAgent: hasAgent, uncertain: uncertain))
                if !uncertain, model.parkedTabAgentIsOffline(item) {
                    soft(L10n.text("Агент этого чата ещё не подключён или не вошёл в аккаунт. Он продолжит после «Готово», когда подключится.",
                                   "This chat’s agent is not connected or signed in yet. After Done, it continues once it is connected."))
                }
            }
        } buttons: {
            Button(L10n.text("Показать браузер", "Show browser")) { Task { await model.browserAssist.show(item.id) } }
                .buttonStyle(DeskButtonStyle(kind: item.done ? .secondary : .primary, compact: true)).foregroundStyle(DeskPalette.ink).fixedSize()
            if !uncertain, !item.done {
                if hasAgent {
                    Button(L10n.text("Готово", "Done")) { Task { await model.browserAssist.finish(item.id) } }
                        .buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink).fixedSize()
                } else {
                    Button(L10n.text("Закрыть вкладку", "Close tab")) { model.browserAssist.closeNow(item.id) }
                        .buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink).fixedSize()
                }
            }
            if let chat {
                Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
                    .buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink).fixedSize()
            }
        }
        .accessibilityLabel(item.tab.reason)
        .overviewChatMenu(chat)
    }

    private func soft(_ text: String) -> some View {
        Text(text).font(.ui(.callout)).foregroundStyle(DeskPalette.inkSoft).fixedSize(horizontal: false, vertical: true)
    }

    private func status(_ item: BrowserAssistCenter.Item, hasAgent: Bool, uncertain: Bool) -> String {
        let time = item.deadline.formatted(date: .omitted, time: .shortened)
        if uncertain {
            return L10n.text("Закрытие вкладки не подтверждено. Повтора не будет: проверь окно и закрой Chrome через Cmd+Q.",
                             "Closing the tab was not confirmed. It will not be repeated: check the window and quit Chrome with Cmd+Q.")
        }
        if item.done {
            return L10n.text("Готово. Агент заберёт вкладку; иначе она закроется в \(time).", "Done. The agent takes the tab back; otherwise it closes at \(time).")
        }
        if !hasAgent {
            return L10n.text("Запуск уже завершён, агент эту вкладку не продолжит. Она закроется в \(time).",
                             "The run has ended, so no agent will continue this tab. It closes at \(time).")
        }
        return L10n.text("Сделай это в браузере и нажми «Готово». Без твоей активности вкладка закроется в \(time).",
                         "Do this in the browser, then press Done. Without your activity the tab closes at \(time).")
    }
}
