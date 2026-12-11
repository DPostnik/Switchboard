import ContextTranscript
import SwiftUI
import ContextCore

struct ActionView: View {
    let action: PendingAction
    @ObservedObject var model: DeskModel
    @State private var answers: [String: String] = [:]
    @State private var validation: String?
    @State private var submitting = false
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label { Text(action.title).foregroundStyle(DeskPalette.ink).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "exclamationmark.diamond.fill").foregroundStyle(DeskPalette.attention) }
                .font(.ui(.headline))
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if let explanation = model.permissionExplanation(for: action) {
                Text(explanation).font(.ui(.caption)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            switch action.interaction.kind {
            case .questions(let fields):
                scrollableBody { questionFields(fields, onSubmit: { submitAnswers(fields) }) }
                answerButton(fields)
            case .form(let message, let fields):
                scrollableBody {
                    Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    questionFields(fields, onSubmit: { submitAnswers(fields) })
                }
                HStack(spacing: 8) {
                    answerButton(fields)
                    declineButton
                }
            case .link(let message, let url):
                Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                Link(L10n.text("Открыть страницу инструмента", "Open tool page"), destination: url).pointingHandCursor()
                HStack(spacing: 8) {
                    Button(L10n.text("Действие выполнено", "Action completed")) { submit(.completed) }.buttonStyle(DeskButtonStyle(kind: .primary))
                    declineButton
                }
            case .unsupported(let message):
                Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                unsupportedMessage
                declineButton
            case .approval(let canAllow):
                if let reason = action.interaction.reason {
                    Text(reason).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                DisclosureGroup(L10n.text("Детали запроса", "Request details")) {
                    ScrollView { Text(action.interaction.details).font(.ui(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 160).padding(.horizontal, 10).padding(.vertical, 6)
                        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.border))
                }.disclosureGroupStyle(PointerDisclosureStyle())
                if !canAllow { unsupportedMessage }
                HStack {
                    declineButton
                    if canAllow {
                        if action.interaction.canAllowTurn {
                            Button(L10n.text("Разрешить до конца хода", "Allow for this turn")) { submit(.allowTurn) }.buttonStyle(DeskButtonStyle())
                                .help(L10n.text("Этот и следующие запросы того же инструмента в этом ходе", "This and later requests of the same tool in this turn"))
                        }
                        if action.interaction.canAllowChat {
                            Button(L10n.text("Разрешить в этом чате", "Allow in this chat")) { submit(.allowChat) }.buttonStyle(DeskButtonStyle())
                                .help(action.interaction.command != nil
                                      ? L10n.text("Разрешить эту команду на текущую сессию Codex. Границы повторного разрешения определяет Codex; постоянное правило проекта не создаётся.",
                                                  "Allow this command for the current Codex session. Codex controls reuse of the approval; no permanent project rule is created.")
                                      : L10n.text("Этот и следующие вызовы инструментов этого браузера в этом чате, пока Switchboard не перезапустится",
                                                  "This and later calls to this browser's tools in this chat until Switchboard restarts"))
                        }
                        Button(L10n.text("Разрешить один раз", "Allow once")) { submit(.allowOnce) }
                            .buttonStyle(DeskButtonStyle(kind: .primary))
                    }
                }
            }
            if let validation {
                Text(validation).font(.ui(.caption)).foregroundStyle(DeskPalette.problem)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .textFieldStyle(.roundedBorder).controlSize(.large).padding(16)
        .background(DeskPalette.attentionWash, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(DeskPalette.attentionBorder))
        .disabled(submitting)
    }
    private func scrollableBody<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let stack = VStack(alignment: .leading, spacing: 10) { content() }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        return ViewThatFits(in: .vertical) {
            stack
            ScrollView(.vertical) { stack }
                .frame(maxHeight: 280)
        }
    }
    private var unsupportedMessage: some View {
        Text(L10n.text("Этот запрос нельзя подтвердить в приложении. Его можно отклонить и продолжить разговор.", "This request cannot be approved in the app. You can decline it and continue the conversation."))
            .font(.ui(.caption)).fixedSize(horizontal: false, vertical: true)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
    private var declineButton: some View { Button(L10n.text("Отклонить", "Decline")) { submit(.deny) }.buttonStyle(DeskButtonStyle()) }
    private func questionFields(_ fields: [AgentInteraction.Field], onSubmit: @escaping () -> Void) -> some View {
        ForEach(fields) { field in
            Text(field.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            // Each option is a row: the label is the answer, the description explains it, the preview opens for the selected row.
            ForEach(Array(field.options.enumerated()), id: \.offset) { _, option in
                optionRow(option, selected: answers[field.id] == option.label) { answers[field.id] = option.label }
            }
            // Return submits the answers like the button instead of leaving the card silently open.
            Group {
                if field.secret { SecureField(L10n.text("Твой ответ", "Your answer"), text: binding(field.id)) }
                else { TextField(L10n.text("Твой ответ", "Your answer"), text: binding(field.id)) }
            }.onSubmit(onSubmit)
        }
    }
    @ViewBuilder private func optionRow(_ option: AgentInteraction.Field.Option, selected: Bool, select: @escaping () -> Void) -> some View {
        Button(action: select) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle").foregroundStyle(selected ? DeskPalette.accent : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(option.label).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                    if let description = option.description {
                        Text(description).font(.ui(.caption)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 6).padding(.horizontal, 10)
            .background(selected ? DeskPalette.accentWash : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }.buttonStyle(PointerButtonStyle(base: .plain))
        if selected, let preview = option.preview {
            ScrollView {
                Text(preview).font(.ui(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 160).padding(8)
                .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.border))
        }
    }
    private func answerButton(_ fields: [AgentInteraction.Field]) -> some View {
        Button(L10n.text("Ответить", "Submit answer")) { submitAnswers(fields) }
            .buttonStyle(DeskButtonStyle(kind: .primary))
    }
    private func submitAnswers(_ fields: [AgentInteraction.Field]) {
        guard !submitting else { return }
        guard fields.allSatisfy({ !$0.required || !(answers[$0.id] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else {
            validation = L10n.text("Заполни обязательные поля", "Fill in the required fields"); return
        }
        submit(.answers(answers))
    }
    private func binding(_ id: String) -> Binding<String> { Binding(get: { answers[id] ?? "" }, set: { answers[id] = $0 }) }
    private func submit(_ value: AgentInteractionResponse) {
        submitting = true; validation = nil
        Task {
            if let failure = await model.answer(action, result: value) { validation = failure }
            submitting = false
        }
    }
}
