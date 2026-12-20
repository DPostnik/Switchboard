import ContextTranscript
import SwiftUI
import ContextCore

struct ActionView: View {
    let action: PendingAction
    @ObservedObject var model: DeskModel
    @State private var answers: [String: String] = [:]
    /// Fields whose mutually exclusive "Other" custom-answer radio option is active.
    @State private var customSelected: Set<String> = []
    @State private var customDrafts: [String: String] = [:]
    @State private var validation: String?
    @State private var submitting = false
    var body: some View {
        CappedHeightLayout(maxHeight: 440) {
        VStack(alignment: .leading, spacing: 12) {
            // Labels outside a bounded ScrollView must stay height-bounded even under
            // NavigationSplitView's zero-width probes (`ProposedViewSize.zero` and `(0, nil)`),
            // otherwise wrapping at width 0 inflates the whole window and hides the sidebar/composer.
            Label { Text(action.title).foregroundStyle(DeskPalette.ink).lineLimit(2) } icon: { Image(systemName: "exclamationmark.diamond.fill").foregroundStyle(DeskPalette.attention) }
                .font(.ui(.headline))
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if let explanation = model.permissionExplanation(for: action) {
                boundedMessage(explanation, maxHeight: 72, font: .ui(.caption), color: .secondary)
            }
            switch action.interaction.kind {
            case .questions(let fields):
                scrollableBody(maxHeight: 280) { questionFields(fields, onSubmit: { submitAnswers(fields) }) }
                answerButton(fields)
            case .form(let message, let fields):
                scrollableBody(maxHeight: 280) {
                    if !message.isEmpty {
                        Text(message).font(.ui(.callout)).foregroundStyle(DeskPalette.muted)
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    }
                    questionFields(fields, onSubmit: { submitAnswers(fields) })
                }
                HStack(spacing: 8) {
                    answerButton(fields)
                    declineButton
                }
            case .link(let message, let url):
                boundedMessage(message)
                Link(L10n.text("Открыть страницу инструмента", "Open tool page"), destination: url)
                    .lineLimit(1).pointingHandCursor()
                HStack(spacing: 8) {
                    Button(L10n.text("Действие выполнено", "Action completed")) { submit(.completed) }
                        .lineLimit(1).buttonStyle(DeskButtonStyle(kind: .primary))
                    declineButton
                }
            case .unsupported(let message):
                boundedMessage(message)
                unsupportedMessage
                declineButton
            case .approval(let canAllow):
                if let reason = action.interaction.reason, !reason.isEmpty {
                    boundedMessage(reason, maxHeight: 120)
                }
                DisclosureGroup {
                    ScrollView { Text(action.interaction.details).font(.ui(.caption, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                        .frame(maxHeight: 160).padding(.horizontal, 10).padding(.vertical, 6)
                        .background(DeskPalette.surface, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.border))
                } label: {
                    Text(L10n.text("Детали запроса", "Request details")).lineLimit(1)
                }.disclosureGroupStyle(PointerDisclosureStyle())
                if !canAllow { unsupportedMessage }
                HStack {
                    declineButton
                    if canAllow {
                        if action.interaction.canAllowTurn {
                            Button(L10n.text("Разрешить до конца хода", "Allow for this turn")) { submit(.allowTurn) }
                                .lineLimit(1).buttonStyle(DeskButtonStyle())
                                .help(L10n.text("Этот и следующие запросы того же инструмента в этом ходе", "This and later requests of the same tool in this turn"))
                        }
                        if action.interaction.canAllowChat {
                            Button(L10n.text("Разрешить в этом чате", "Allow in this chat")) { submit(.allowChat) }
                                .lineLimit(1).buttonStyle(DeskButtonStyle())
                                .help(action.interaction.command != nil
                                      ? L10n.text("Разрешить эту команду на текущую сессию Codex. Границы повторного разрешения определяет Codex; постоянное правило проекта не создаётся.",
                                                  "Allow this command for the current Codex session. Codex controls reuse of the approval; no permanent project rule is created.")
                                      : L10n.text("Этот и следующие вызовы инструментов этого браузера в этом чате, пока Switchboard не перезапустится",
                                                  "This and later calls to this browser's tools in this chat until Switchboard restarts"))
                        }
                        Button(L10n.text("Разрешить один раз", "Allow once")) { submit(.allowOnce) }
                            .lineLimit(1).buttonStyle(DeskButtonStyle(kind: .primary))
                    }
                }
            }
            if let validation {
                Text(validation).font(.ui(.caption)).foregroundStyle(DeskPalette.problem)
                    .lineLimit(3)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .textFieldStyle(.roundedBorder).controlSize(.large).padding(16)
        .background(DeskPalette.attentionWash, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(DeskPalette.attentionBorder))
        .disabled(submitting)
        }
    }
    private func boundedMessage(_ text: String, maxHeight: CGFloat = 140, font: Font? = nil, color: Color? = nil) -> some View {
        scrollableBody(maxHeight: maxHeight) {
            let label = Text(text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            if let font, let color {
                label.font(font).foregroundStyle(color)
            } else if let font {
                label.font(font)
            } else if let color {
                label.foregroundStyle(color)
            } else {
                label
            }
        }
    }
    private func scrollableBody<Content: View>(maxHeight: CGFloat = 300, @ViewBuilder _ content: () -> Content) -> some View {
        let stack = VStack(alignment: .leading, spacing: 10) { content() }
            .padding(.vertical, 2)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        return CappedHeightLayout(maxHeight: maxHeight) {
            ViewThatFits(in: .vertical) {
                stack
                ScrollView(.vertical) { stack }
                    .frame(maxHeight: maxHeight)
            }
        }
    }
    private var unsupportedMessage: some View {
        Text(L10n.text("Этот запрос нельзя подтвердить в приложении. Его можно отклонить и продолжить разговор.", "This request cannot be approved in the app. You can decline it and continue the conversation."))
            .font(.ui(.caption)).lineLimit(3)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
    private var declineButton: some View { Button(L10n.text("Отклонить", "Decline")) { submit(.deny) }.lineLimit(1).buttonStyle(DeskButtonStyle()) }
    private func questionFields(_ fields: [AgentInteraction.Field], onSubmit: @escaping () -> Void) -> some View {
        ForEach(fields) { field in
            VStack(alignment: .leading, spacing: 6) {
                Text(field.text).font(.ui(.callout).weight(.medium)).foregroundStyle(DeskPalette.ink)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                if field.options.isEmpty {
                    // Plain text / notes field. Return submits the answers like the button instead of leaving the card open.
                    textInput(for: field, text: binding(field.id), onSubmit: onSubmit)
                } else {
                    // Mutually exclusive radio options: `option.label` is displayed, `option.value` is submitted.
                    ForEach(Array(field.options.enumerated()), id: \.offset) { _, option in
                        let selected = !customSelected.contains(field.id) && answers[field.id] == option.value
                        optionRow(option, selected: selected) {
                            customSelected.remove(field.id)
                            answers[field.id] = option.value
                        }
                    }
                    if field.allowsCustomAnswer {
                        let isCustom = customSelected.contains(field.id)
                        Button {
                            customSelected.insert(field.id)
                            answers[field.id] = customDrafts[field.id] ?? ""
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: isCustom ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isCustom ? DeskPalette.accent : Color.secondary)
                                Text(L10n.text("Другой ответ", "Other")).fontWeight(.medium)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 6).padding(.horizontal, 10)
                            .background(isCustom ? DeskPalette.accentWash : .clear, in: RoundedRectangle(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }.buttonStyle(PointerButtonStyle(base: .plain))
                        if isCustom {
                            textInput(for: field, text: Binding(
                                get: { customDrafts[field.id] ?? "" },
                                set: { value in
                                    customDrafts[field.id] = value
                                    customSelected.insert(field.id)
                                    answers[field.id] = value
                                }
                            ), onSubmit: onSubmit)
                            .padding(.leading, 26)
                        }
                    }
                }
            }
        }
    }
    @ViewBuilder private func textInput(for field: AgentInteraction.Field, text: Binding<String>, onSubmit: @escaping () -> Void) -> some View {
        Group {
            if field.secret { SecureField(L10n.text("Твой ответ", "Your answer"), text: text) }
            else { TextField(L10n.text("Твой ответ", "Your answer"), text: text) }
        }.onSubmit(onSubmit)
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
            .lineLimit(1).buttonStyle(DeskButtonStyle(kind: .primary))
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

/// Bounds a view's height to `maxHeight` even when probed with `ProposedViewSize(width: 0, height: nil)`,
/// preventing `ViewThatFits` or wrapped text inside `NavigationSplitView` from inflating the window.
private struct CappedHeightLayout: Layout {
    let maxHeight: CGFloat
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let capped = ProposedViewSize(
            width: proposal.width,
            height: proposal.height.map { min($0, maxHeight) } ?? maxHeight
        )
        let size = child.sizeThatFits(capped)
        return CGSize(width: size.width, height: min(size.height, maxHeight))
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}
