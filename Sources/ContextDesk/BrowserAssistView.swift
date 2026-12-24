import SwiftUI
import ContextTranscript
import ContextCore

/// Tabs that agents parked for the user: a CAPTCHA, a sign-in or another step only a person can do.
struct BrowserAssistSection: View {
    @ObservedObject var model: DeskModel
    let items: [BrowserAssistCenter.Item]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(L10n.text("Помощь в браузере", "Help in the browser")).font(.ui(.headline)).foregroundStyle(DeskPalette.ink)
                Text("\(items.count)").font(.ui(.callout)).foregroundStyle(.secondary).monospacedDigit()
            }
            ForEach(items) { card($0) }
        }
    }

    private func card(_ item: BrowserAssistCenter.Item) -> some View {
        let chat = item.chatID.flatMap { model.chat($0) }
        let hasAgent = model.parkedTabHasAgent(item), uncertain = item.tab.state == ParkedTab.closeUncertain
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: "globe").font(.ui(.title3)).foregroundStyle(AttentionPalette.accent)
            VStack(alignment: .leading, spacing: 6) {
                Text([item.tab.site, chat?.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.ui(.caption).weight(.semibold)).foregroundStyle(AttentionPalette.accent).lineLimit(1)
                Text(verbatim: item.tab.reason).font(.ui(.body).weight(.medium)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Text(status(item, hasAgent: hasAgent, uncertain: uncertain)).font(.ui(.caption)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !uncertain, model.parkedTabAgentIsOffline(item) {
                    Text(L10n.text("Агент этого чата ещё не подключён или не вошёл в аккаунт. Он продолжит после «Готово», когда подключится.",
                                   "This chat’s agent is not connected or signed in yet. After Done, it continues once it is connected."))
                        .font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button { Task { await model.browserAssist.show(item.id) } } label: {
                        Label(L10n.text("Показать браузер", "Show browser"), systemImage: "macwindow")
                    }.buttonStyle(DeskButtonStyle(kind: item.done ? .secondary : .primary))
                    if !uncertain, !item.done {
                        if hasAgent {
                            Button { Task { await model.browserAssist.finish(item.id) } } label: {
                                Label(L10n.text("Готово", "Done"), systemImage: "checkmark")
                            }.buttonStyle(DeskButtonStyle())
                        } else {
                            Button { model.browserAssist.closeNow(item.id) } label: {
                                Label(L10n.text("Закрыть вкладку", "Close tab"), systemImage: "xmark")
                            }.buttonStyle(DeskButtonStyle())
                        }
                    }
                    if let chat {
                        Button { Task { await model.openChat(chat) } } label: {
                            Label(L10n.text("Открыть чат", "Open chat"), systemImage: "bubble.left")
                        }.buttonStyle(DeskButtonStyle())
                    }
                }.padding(.top, 4)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background(DeskPalette.attentionWash, in: RoundedRectangle(cornerRadius: 14))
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
