import AppCore
import AppTranscript
import SwiftUI

/// The buttons of a project card, the form of an action that needs text or a choice, and the state of a started action.
struct ProjectOverviewCardActions: View {
    @ObservedObject var model: WorkspaceModel
    let card: ProjectOverview.Card
    let project: UUID
    /// The body is on screen now.
    let bodyVisible: Bool

    @State private var editing: ProjectOverview.Action?
    @State private var confirming: ProjectOverview.Action?
    @State private var input = ""
    /// The card as it was when the user opened the form or the question; a later version needs a new look.
    @State private var seen = ""
    @State private var refusal: String?
    @State private var sending = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var record: OverviewActionRecord? { model.overviewActions.record(of: card.id, in: project) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let record { status(record) }
            if record?.state.locksCard != true {
                if let editing { form(editing) } else { buttons }
            }
            if let refusal {
                Text(verbatim: refusal).font(.ui(.caption)).foregroundStyle(AppPalette.problemInk).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.top, 4)
        .animation(AppMotion.standard(reduceMotion), value: editing?.id)
        .confirmationDialog(Text(verbatim: confirming?.label ?? ""), isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
                            presenting: confirming) { action in
            Button(role: action.style == .destructive ? .destructive : nil) { submit(action) } label: { Text(verbatim: action.label) }
            Button(L10n.text("Отмена", "Cancel"), role: .cancel) {}
        } message: { _ in Text(verbatim: card.title) }
    }

    private var buttons: some View {
        HStack(spacing: 8) {
            ForEach(card.actions) { action in
                let blocker = blocker(action)
                Button { start(action) } label: {
                    Text(verbatim: action.label).foregroundStyle(blocker != nil || sending ? AppPalette.muted
                        : action.style == .destructive ? AppPalette.problemInk : action.style == .primary ? AppPalette.primaryActionForeground : AppPalette.ink)
                }
                .buttonStyle(AppButtonStyle(kind: action.style == .primary ? .primary : .secondary, compact: true))
                .disabled(blocker != nil || sending)
                .help(Text(verbatim: blocker ?? action.label))
            }
        }
    }

    @ViewBuilder private func form(_ action: ProjectOverview.Action) -> some View {
        switch action.input {
        case .choice(let options, _):
            Picker(selection: $input) {
                ForEach(options) { Text(verbatim: $0.label).tag($0.id) }
            } label: { Text(verbatim: action.label) }
            .pickerStyle(.radioGroup).labelsHidden().pointingHandCursor().accessibilityLabel(Text(verbatim: action.label))
        default:
            TextEditor(text: $input).font(.ui(.body)).scrollContentBackground(.hidden)
                .frame(minHeight: .ui(110), maxHeight: .ui(260)).padding(8)
                .background(AppPalette.surface, in: RoundedRectangle(cornerRadius: 10))
                .accessibilityLabel(Text(verbatim: action.label))
        }
        HStack(spacing: 8) {
            Button { if action.confirm { confirming = action } else { submit(action) } } label: { Text(verbatim: action.label) }
                .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).disabled(sending || !isFilled(action))
            Button(L10n.text("Отмена", "Cancel")) {
                withAnimation(AppMotion.standard(reduceMotion)) { editing = nil; refusal = nil }
            }.buttonStyle(AppButtonStyle(kind: .text, compact: true)).disabled(sending)
        }
    }

    @ViewBuilder private func status(_ record: OverviewActionRecord) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if record.state.isActive { ProgressView().controlSize(.small) } else {
                Image(systemName: "exclamationmark.triangle.fill").font(.ui(.caption)).foregroundStyle(record.state == .failed ? AppPalette.problem : AppPalette.attention)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: record.state.title + ": " + record.label).font(.ui(.callout).weight(.medium)).foregroundStyle(AppPalette.ink)
                if let message = record.message {
                    Text(verbatim: message).font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        let chat = record.chatID.flatMap(model.chat)
        if chat != nil || record.state == .waiting || record.state == .notConfirmed {
            HStack(spacing: 8) {
                if let chat {
                    Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }.buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink)
                }
                if record.state == .waiting {
                    Button(L10n.text("Отменить", "Cancel")) { model.overviewActions.unlock(record.id) }.buttonStyle(AppButtonStyle(kind: .text, compact: true))
                }
                if record.state == .notConfirmed {
                    Button(L10n.text("Проверил, разблокировать", "Checked, unlock")) {
                        model.recordUIAction(elementID: UIElementID.overviewCardUnlock, action: .click, category: .card,
                                             projectID: project, targetID: card.id)
                        model.overviewActions.unlock(record.id)
                    }
                        .buttonStyle(AppButtonStyle(kind: .text, compact: true))
                        .help(L10n.text("Кнопки карточки снова заработают. Нажимай их, только если действие не выполнено.",
                                        "The card's buttons work again. Use them only if the action was not done."))
                }
            }
        }
    }

    private func blocker(_ action: ProjectOverview.Action) -> String? {
        guard let handler = action.handler else { return OverviewActionRequest.Refusal.unknownAction.message }
        if handler == .script, model.project(project)?.overview?.actionScript == "" { return OverviewActionRequest.Refusal.noScript.message }
        // An action with a text field shows the whole body in that field.
        if card.usesBody(action), !action.showsBody, !bodyVisible { return OverviewActionRequest.Refusal.bodyHidden.message }
        return nil
    }

    private func start(_ action: ProjectOverview.Action) {
        refusal = nil; seen = card.digest
        switch action.input {
        case .text(let prefillsBody, _): input = prefillsBody ? card.body ?? "" : ""; withAnimation(AppMotion.standard(reduceMotion)) { editing = action }
        case .choice: input = ""; withAnimation(AppMotion.standard(reduceMotion)) { editing = action }
        case nil: if action.confirm { confirming = action } else { submit(action) }
        }
    }

    private func isFilled(_ action: ProjectOverview.Action) -> Bool {
        switch action.input {
        case .text(_, let required), .choice(_, let required): !required || !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case nil: true
        }
    }

    private func submit(_ action: ProjectOverview.Action) {
        guard !sending else { return }
        sending = true
        var value: String?
        if case .text = action.input { value = input } else if action.input != nil, !input.isEmpty { value = input }
        let request = OverviewActionRequest(projectID: project, cardID: card.id, actionID: action.id, digest: seen, input: value)
        Task {
            defer { sending = false }
            do throws(OverviewActionRequest.Refusal) {
                try await model.overviewActions.submit(request, remote: false, bodyVisible: bodyVisible || action.showsBody)
                model.recordUIAction(elementID: UIElementID.overviewCardAction, action: .submit, category: .card,
                                     projectID: project, targetID: "\(card.id):\(action.id)", outcome: "ok")
                withAnimation(AppMotion.standard(reduceMotion)) { editing = nil; refusal = nil }
            } catch {
                model.recordUIAction(elementID: UIElementID.overviewCardAction, action: .submit, category: .card,
                                     projectID: project, targetID: "\(card.id):\(action.id)", outcome: "refused")
                refusal = error.message
                // The user reads the new card now; the text in the form stays. `card` is still the one of the click.
                if error == .cardChanged { seen = model.projectOverviews.snapshots[project]?.cards.first { $0.id == card.id }?.digest ?? card.digest }
            }
        }
    }
}

extension ProjectOverview.Action {
    /// The form itself shows the card's whole body.
    var showsBody: Bool { if case .text(prefillsBody: true, _) = input { true } else { false } }
}

extension OverviewActionRecord.State {
    var title: String {
        switch self {
        case .waiting: L10n.text("Ждёт своей очереди", "Waiting for its turn")
        case .running: L10n.text("Выполняется", "In progress")
        case .failed: L10n.text("Не выполнено", "Not done")
        case .notConfirmed: L10n.text("Не подтверждено", "Not confirmed")
        }
    }
}
