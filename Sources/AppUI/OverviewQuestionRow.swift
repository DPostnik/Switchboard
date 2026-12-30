import AgentContract
import AppKit
import AppCore
import AppTranscript
import SwiftUI

/// A row of "Needs you": text and its buttons on one line, or the buttons below when they would leave the text too little room.
/// With `overviewActionRowStacked` the buttons are always below: a sheet sizes its window from its content's ideal size, and
/// `ViewThatFits` there, around rows that keep `@State`, makes a layout cycle that freezes the app (Overview deck, 2026-12-28).
struct OverviewActionRow<Content: View, Buttons: View>: View {
    @ViewBuilder let content: Content
    @ViewBuilder let buttons: Buttons
    @Environment(\.overviewActionRowStacked) private var stacked

    var body: some View {
        Group {
            if stacked { stackedLayout }
            else {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: .ui(28)) {
                        content.frame(minWidth: .ui(400), idealWidth: .ui(400), maxWidth: .infinity, alignment: .leading)
                        HStack(spacing: .ui(6)) { buttons }.fixedSize()
                    }
                    stackedLayout
                }
            }
        }
        .padding(.vertical, .ui(12))
        .accessibilityElement(children: .contain)
    }

    private var stackedLayout: some View {
        VStack(alignment: .leading, spacing: .ui(10)) {
            content.frame(maxWidth: .infinity, alignment: .leading)
            WrapLayout(spacing: .ui(6)) { buttons }
        }
    }
}

extension EnvironmentValues {
    /// `OverviewActionRow` puts its buttons below the text without measuring both layouts.
    @Entry var overviewActionRowStacked = false
}

/// What the user has to do in a row of "Needs you", as a small pill.
struct OverviewTag: View {
    enum Tone { case attention, problem, neutral }
    let title: String
    var tone = Tone.attention

    var body: some View {
        let (ink, fill) = switch tone {
        case .attention: (AppPalette.attentionInk, AppPalette.attentionWash)
        case .problem: (AppPalette.problemInk, AppPalette.problemWash)
        case .neutral: (AppPalette.muted, AppPalette.subtle)
        }
        Text(title).font(.ui(.caption).weight(.semibold)).foregroundStyle(ink).lineLimit(1).fixedSize()
            .padding(.horizontal, .ui(7)).padding(.vertical, .ui(1)).background(fill, in: Capsule())
    }
}

/// The first line of a row of "Needs you": the tag, where it comes from, and the copy button of its chat.
struct OverviewRowHeader: View {
    let tag: OverviewTag
    let caption: String
    let chat: Chat?

    var body: some View {
        HStack(spacing: .ui(6)) {
            tag
            Text(verbatim: caption).font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(1).help(Text(verbatim: caption))
            if let chat { OverviewCopyReferenceButton(chat: chat) }
        }
    }
}

/// The chat whose reference was copied last. One for the page, so the menu and the button of a row show the same confirmation.
@MainActor @Observable final class OverviewCopyFeedback {
    static let shared = OverviewCopyFeedback()
    private(set) var copiedChatID: String?
    @ObservationIgnored private var reset: Task<Void, Never>?

    func copy(_ chat: Chat, to pasteboard: NSPasteboard = .general) {
        guard ChatReference.copyLink(chat, to: pasteboard) else { return }
        copiedChatID = chat.id
        AccessibilityNotification.Announcement(OverviewCopyLabel.copied).post()
        reset?.cancel()
        reset = Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copiedChatID = nil }
        }
    }
}

struct OverviewCopyLabel: View {
    static var action: String { L10n.text("Скопировать ссылку на чат", "Copy chat reference") }
    static var copied: String { L10n.text("Скопировано", "Copied") }
    let isCopied: Bool

    var body: some View {
        HStack(spacing: .ui(4)) {
            Image(systemName: isCopied ? "checkmark" : "link").font(.ui(size: 11, weight: .medium)).frame(width: .ui(16), height: .ui(16))
            if isCopied { Text(Self.copied).font(.ui(.caption)) }
        }.foregroundStyle(AppPalette.muted).fixedSize()
    }
}

/// Copies `switchboard-chat:<ID>`. Place it beside or over a row's button, never inside its label: a click here must not open the chat.
struct OverviewCopyReferenceButton: View {
    let chat: Chat

    var body: some View {
        let isCopied = OverviewCopyFeedback.shared.copiedChatID == chat.id
        Button { OverviewCopyFeedback.shared.copy(chat) } label: { OverviewCopyLabel(isCopied: isCopied).contentShape(Rectangle()) }
            .buttonStyle(PointerButtonStyle(base: .plain)).help(OverviewCopyLabel.action)
            .accessibilityLabel(isCopied ? OverviewCopyLabel.copied : "\(OverviewCopyLabel.action): \(chat.title)")
    }
}

extension View {
    /// The right-click menu of a row that stands for a chat; a row without one has no menu.
    @ViewBuilder func overviewChatMenu<Actions: View>(_ chat: Chat?, @ViewBuilder actions: () -> Actions = { EmptyView() }) -> some View {
        if let chat {
            let actions = actions()
            contextMenu {
                Button(OverviewCopyLabel.action) { OverviewCopyFeedback.shared.copy(chat) }
                actions
            }
        } else { self }
    }
}

/// A row that opens its chat. Under the pointer its status gives way to the copy button, which lies over the row's button.
/// The row always keeps room for that button, so the pointer changes no size or position.
struct OverviewChatRowButton<Content: View, Status: View>: View {
    let chat: Chat
    let style: OverviewCardStyle
    var alignment = VerticalAlignment.center
    /// Room at the right edge for another button that lies over the row.
    var trailing: CGFloat = 0
    /// Not private, so a test can compare the row under the pointer with the row at rest.
    @State var hovering = false
    let help: String
    let open: () -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let status: Status

    var body: some View {
        let isCopied = OverviewCopyFeedback.shared.copiedChatID == chat.id, showsCopy = hovering || isCopied
        Button(action: open) {
            HStack(alignment: alignment, spacing: .ui(8)) {
                content
                Spacer(minLength: 0)
                ZStack(alignment: .trailing) {
                    HStack(spacing: .ui(8)) { status }.opacity(showsCopy ? 0 : 1)
                    OverviewCopyLabel(isCopied: false).hidden()
                    if isCopied { OverviewCopyLabel(isCopied: true).hidden() }
                }
            }.padding(.trailing, trailing).accessibilityElement(children: .combine)
        }
        .buttonStyle(style).help(help)
        .accessibilityAction(named: OverviewCopyLabel.action) { OverviewCopyFeedback.shared.copy(chat) }
        .overlay(alignment: .trailing) {
            OverviewCopyReferenceButton(chat: chat).padding(.trailing, trailing + .ui(style.compact ? 8 : 14))
                .opacity(showsCopy ? 1 : 0).allowsHitTesting(showsCopy).disabled(!showsCopy).accessibilityHidden(!showsCopy)
        }
        .onHover { hovering = $0 }
    }
}

/// A chat in "Needs you": what to decide, what happened, and the replies the agent offered.
/// Every text comes from a chat, so it is shown as plain text without links or markup.
struct OverviewQuestionRow: View {
    @ObservedObject var model: WorkspaceModel
    let chat: Chat
    let waiting: ChatState.Waiting
    /// Off under a project's own heading.
    var showsProjectName = true
    @State private var sending = false

    var body: some View {
        let check = waiting == .reply ? chat.currentTurnCheck : nil
        OverviewActionRow { text(check) } buttons: { buttons(check) }
            .accessibilityLabel(check?.question?.text ?? chat.title)
            .overviewChatMenu(chat) {
                if canSettle { settleActions }
            }
    }

    private static var resolvedHelp: String {
        L10n.text("Дело сделано: убрать из списка. Повтор этого же вопроса не вернёт карточку, новый вопрос появится.",
                  "It is done: remove from the list. The same question repeated does not bring the card back, a new question does.")
    }

    /// An open request is settled only by its answer in the chat.
    private var canSettle: Bool { waiting == .reply || waiting == .failed || waiting == .coordinatorPaused }

    @ViewBuilder private var settleActions: some View {
        Button(L10n.text("Решено", "Resolved")) { resolve() }.disabled(sending)
            .help(Self.resolvedHelp)
        Button(L10n.text("Неактуально", "Not relevant")) { model.clearChatWaiting(chat.id) }.disabled(sending)
            .help(L10n.text("Убрать из списка до следующего ответа в этом чате. Сам чат не изменится.",
                            "Remove from the list until the next reply in this chat. The chat itself does not change."))
    }

    private func text(_ check: TurnCheck?) -> some View {
        VStack(alignment: .leading, spacing: .ui(4)) {
            OverviewRowHeader(tag: OverviewTag(title: waiting.shortTitle, tone: waiting == .failed ? .problem : .attention),
                              caption: [showsProjectName ? model.project(chat.projectID)?.name : nil, chat.title].compactMap { $0 }.joined(separator: " · "), chat: chat)
            if let question = check?.question {
                Text(verbatim: question.text).font(.ui(.body).weight(.semibold)).foregroundStyle(AppPalette.ink).fixedSize(horizontal: false, vertical: true)
                if !question.context.isEmpty { soft(question.context) }
            } else {
                Text(verbatim: model.attentionDetail(chat) ?? waiting.title).font(.ui(.body)).foregroundStyle(AppPalette.ink).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if let action = model.pending.first(where: { $0.threadID == chat.id }), let banner = model.coordinatorAccess.banners[action.id] {
                Text(verbatim: banner.text()).font(.ui(.callout)).foregroundStyle(AppPalette.attentionInk).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            if let reply = check?.reply {
                Text(verbatim: L10n.text("Неизвестно, дошёл ли ответ «\(reply)». Открой чат и проверь: Switchboard его не повторит.",
                                         "It is unknown whether the answer “\(reply)” arrived. Open the chat and check: Switchboard will not repeat it."))
                    .font(.ui(.callout)).foregroundStyle(AppPalette.attentionInk).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func soft(_ text: String) -> some View {
        Text(verbatim: text).font(.ui(.callout)).foregroundStyle(AppPalette.inkSoft).frame(maxWidth: .ui(680), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func resolve() { model.clearChatWaiting(chat.id, resolved: true) }

    @ViewBuilder private func buttons(_ check: TurnCheck?) -> some View {
        let options = check?.reply == nil ? check?.question?.options ?? [] : []
        if let check {
            ForEach(Array(options.enumerated()), id: \.element) { index, option in
                Button {
                    // Before the task starts, so a double click sends once.
                    guard !sending else { return }
                    sending = true
                    Task { await model.answerQuestion(chat.id, option: option, checkedAt: check.checkedUpdatedAt); sending = false }
                } label: { Text(verbatim: option) }
                    .buttonStyle(AppButtonStyle(kind: index == 0 ? .primary : .secondary, compact: true)).foregroundStyle(AppPalette.ink)
                    .disabled(sending)
                    .help(L10n.text("Отправить этот текст в чат", "Send this text to the chat"))
                    .accessibilityHint(L10n.text("Отправляет этот текст в чат", "Sends this text to the chat"))
            }
        }
        if model.canContinueStoppedChat(chat.id), options.isEmpty {
            Button {
                guard !sending else { return }
                sending = true
                Task { _ = await model.continueStoppedChat(chat.id); sending = false }
            } label: {
                Label(L10n.text("Продолжить", "Continue"), systemImage: "play.fill")
            }
            .buttonStyle(AppButtonStyle(kind: .primary, compact: true)).fixedSize()
            .disabled(sending || !model.canSendContinueStoppedChat(chat.id))
            .help(L10n.text("Продолжить с того места, где агент остановился", "Continue from where the agent stopped"))
        }
        Button(L10n.text("Открыть чат", "Open chat")) { Task { await model.openChat(chat) } }
            .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize()
        if canSettle, options.isEmpty {
            Button(L10n.text("Решено", "Resolved")) { resolve() }
                .buttonStyle(AppButtonStyle(compact: true)).foregroundStyle(AppPalette.ink).fixedSize().disabled(sending)
                .help(Self.resolvedHelp)
        } else if canSettle {
            Menu { settleActions } label: { Image(systemName: "ellipsis").frame(width: .ui(24), height: .ui(24)).contentShape(Rectangle()) }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor().foregroundStyle(AppPalette.muted)
                .help(L10n.text("Убрать из списка", "Remove from the list")).accessibilityLabel(L10n.text("Другие действия", "More actions"))
        }
    }
}
