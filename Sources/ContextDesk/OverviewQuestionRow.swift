import AgentContract
import ContextCore
import ContextTranscript
import SwiftUI

/// A row of "Needs you": text and its buttons on one line, or the buttons below when they would leave the text too little room.
struct OverviewActionRow<Content: View, Buttons: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let buttons: Buttons

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: .ui(28)) {
                content.frame(minWidth: .ui(400), idealWidth: .ui(400), maxWidth: .infinity, alignment: .leading)
                HStack(spacing: .ui(6)) { buttons }.fixedSize()
            }
            VStack(alignment: .leading, spacing: .ui(10)) {
                content.frame(maxWidth: .infinity, alignment: .leading)
                WrapLayout(spacing: .ui(6)) { buttons }
            }
        }
        .padding(.vertical, .ui(12))
        .accessibilityElement(children: .contain)
    }
}

/// A chat in "Needs you" that asks or failed: what to decide, what happened, and the replies the agent offered.
/// Every text comes from a chat, so it is shown as plain text without links or markup.
struct OverviewQuestionRow: View {
    @ObservedObject var model: DeskModel
    let chat: Chat
    let waiting: ChatState.Waiting
    @State private var sending = false

    var body: some View {
        let check = waiting == .reply ? chat.currentTurnCheck : nil
        OverviewActionRow { text(check) } buttons: { buttons(check) }
            .accessibilityLabel(check?.question?.text ?? chat.title)
    }

    private func text(_ check: TurnCheck?) -> some View {
        VStack(alignment: .leading, spacing: .ui(4)) {
            HStack(spacing: .ui(6)) {
                Image(systemName: waiting.symbol).font(.ui(size: 11, weight: .semibold)).foregroundStyle(waiting.tint).accessibilityHidden(true)
                Text(verbatim: [model.project(chat.projectID)?.name, chat.title].compactMap { $0 }.joined(separator: " · "))
                    .font(.ui(.caption)).foregroundStyle(DeskPalette.muted).lineLimit(1)
                if waiting == .failed { Text(waiting.title).font(.ui(.caption).weight(.semibold)).foregroundStyle(waiting.ink).fixedSize() }
            }
            if let question = check?.question {
                Text(verbatim: question.text).font(.ui(.body).weight(.semibold)).foregroundStyle(DeskPalette.ink).fixedSize(horizontal: false, vertical: true)
                if !question.context.isEmpty { soft(question.context) }
            } else if let line = model.attentionDetail(chat) {
                Text(verbatim: line).font(.ui(.body)).foregroundStyle(DeskPalette.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if let reply = check?.reply {
                Text(verbatim: L10n.text("Неизвестно, дошёл ли ответ «\(reply)». Открой чат и проверь: Switchboard его не повторит.",
                                         "It is unknown whether the answer “\(reply)” arrived. Open the chat and check: Switchboard will not repeat it."))
                    .font(.ui(.callout)).foregroundStyle(DeskPalette.attentionInk).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func soft(_ text: String) -> some View {
        Text(verbatim: text).font(.ui(.callout)).foregroundStyle(DeskPalette.inkSoft).frame(maxWidth: .ui(680), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func buttons(_ check: TurnCheck?) -> some View {
        if let check, check.reply == nil, let question = check.question {
            ForEach(Array(question.options.enumerated()), id: \.element) { index, option in
                Button {
                    // Before the task starts, so a double click sends once.
                    guard !sending else { return }
                    sending = true
                    Task { await model.answerQuestion(chat.id, option: option, checkedAt: check.checkedUpdatedAt); sending = false }
                } label: { Text(verbatim: option) }
                    .buttonStyle(DeskButtonStyle(kind: index == 0 ? .primary : .secondary, compact: true)).foregroundStyle(DeskPalette.ink)
                    .disabled(sending)
                    .help(L10n.text("Отправить этот текст в чат", "Send this text to the chat"))
                    .accessibilityHint(L10n.text("Отправляет этот текст в чат", "Sends this text to the chat"))
            }
        }
        Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
            .buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink).fixedSize()
        Button(L10n.text("Решено", "Resolved")) { model.clearChatWaiting(chat.id, resolved: true) }
            .buttonStyle(DeskButtonStyle(compact: true)).foregroundStyle(DeskPalette.ink).fixedSize().disabled(sending)
            .help(L10n.text("Дело сделано: убрать из списка. Повтор этого же вопроса не вернёт карточку, новый вопрос появится.",
                            "It is done: remove from the list. The same question repeated does not bring the card back, a new question does."))
        Button(L10n.text("Неактуально", "Not relevant")) { model.clearChatWaiting(chat.id) }
            .buttonStyle(DeskButtonStyle(kind: .text, compact: true)).fixedSize().disabled(sending)
            .help(L10n.text("Убрать из списка до следующего ответа в этом чате. Сам чат не изменится.",
                            "Remove from the list until the next reply in this chat. The chat itself does not change."))
    }
}
