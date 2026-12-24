import AgentContract
import ContextCore
import ContextTranscript
import SwiftUI

/// The coordinator at the bottom of Overview: its conversation, what it asks the user to decide, and the message field.
struct OverviewCoordinatorView: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var coordinator: OverviewCoordinator
    let pageHeight: CGFloat
    @AppStorage("overviewCoordinatorOpen") private var open = true
    @AppStorage(DictationController.enabledKey) private var dictationEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focused = false
    @State private var fieldHeight: CGFloat = 0
    @State private var dictation = DictationController()
    /// Without an engine it never opens its list.
    @State private var skills = SkillSuggestionController()

    var body: some View {
        let chat = coordinator.chat
        let action = chat.flatMap { chat in model.pending.first { $0.threadID == chat.id } }
        let access = chat.flatMap { model.settingsProposalsByChat[$0.id]?.first }
        let cards = chat.flatMap { model.handoffProposalsByChat[$0.id] } ?? []
        let decides = action != nil || access != nil || !cards.isEmpty
        // A card needs about 480 points with the field; in a low window it takes the conversation's place.
        let conversation = decides ? min(pageHeight * 0.3, pageHeight - .ui(560)) : pageHeight * 0.4
        VStack(spacing: .ui(8)) {
            if chat != nil || coordinator.starting {
                header(chat)
                if open, conversation >= 160 {
                    CoordinatorConversation(model: model, transcript: coordinator.transcript, activity: model.activity, chat: chat, starting: coordinator.starting)
                        .frame(height: conversation)
                }
            }
            if let action {
                ActionView(action: action, model: model).id(action.id)
            } else if let access {
                SettingsProposalCard(model: model, review: access).id(access.id)
            } else if let card = cards.first {
                HandoffProposalCard(model: model, proposal: card, remainingCount: cards.count, opensChat: false).id(card.id)
            }
            field(chat)
        }
        .frame(maxWidth: InterfaceZoom.shared.scaled(TranscriptScrollView.readableWidth))
        .padding(.horizontal, .ui(24)).padding(.top, .ui(8)).padding(.bottom, .ui(14)).frame(maxWidth: .infinity)
        .overlay(alignment: .top) { DeskPalette.border.frame(height: 1) }
        .task(id: chat?.id) { await coordinator.load() }
    }

    private func header(_ chat: Chat?) -> some View {
        HStack(spacing: .ui(6)) {
            Button { withAnimation(DeskMotion.standard(reduceMotion)) { open.toggle() } } label: {
                HStack(spacing: .ui(6)) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.ui(.caption2).weight(.semibold)).frame(width: .ui(12))
                    Text(L10n.text("Координатор", "Coordinator")).font(.ui(.callout).weight(.medium))
                    if let status = status(chat) { Text(status).font(.ui(.callout)).foregroundStyle(DeskPalette.muted) }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).pointingHandCursor().foregroundStyle(DeskPalette.inkSoft)
            .help(open ? L10n.text("Свернуть переписку", "Hide the conversation") : L10n.text("Показать переписку", "Show the conversation"))
            Spacer(minLength: 0)
            if let chat {
                Menu {
                    Button(L10n.text("Открыть на весь экран", "Open full size")) { Task { await model.openChat(chat) } }
                    Button(L10n.text("Начать новый разговор", "Start a new conversation")) { Task { await coordinator.startOver() } }
                        .disabled(!coordinator.canStartOver)
                } label: { Image(systemName: "ellipsis").frame(width: .ui(24), height: .ui(20)).contentShape(Rectangle()) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor()
                    .foregroundStyle(DeskPalette.muted)
                    .help(L10n.text("Открыть на весь экран или начать новый разговор", "Open full size or start a new conversation"))
                    .accessibilityLabel(L10n.text("Действия координатора", "Coordinator actions"))
            }
        }
    }

    private func status(_ chat: Chat?) -> String? {
        guard let chat else { return L10n.text("Запускается…", "Starting…") }
        let queued = model.queuedMessages.count { $0.threadID == chat.id }
        if queued > 0 { return L10n.text("В очереди: \(queued)", "Queued: \(queued)") }
        if model.isBusy(threadID: chat.id) { return L10n.text("Отвечает…", "Replying…") }
        return !open && chat.hasUnreadResponse ? L10n.text("Новый ответ", "New reply") : nil
    }

    private func field(_ chat: Chat?) -> some View {
        let page = model.overviewProject, minimum = InterfaceZoom.shared.scaled(46)
        return VStack(spacing: 0) {
            HStack(alignment: .bottom, spacing: .ui(6)) {
                ComposerEditor(composer: coordinator.composer,
                               placeholder: page.map { L10n.text("Новая задача в \($0.name)…", "New task in \($0.name)…") } ?? L10n.text("Что сделать или что узнать?", "What should be done, or what do you want to know?"),
                               focused: $focused, focusRequest: nil,
                               height: min(max(fieldHeight, minimum), 208), onContentHeight: { fieldHeight = $0 },
                               completion: skills, dictation: dictation,
                               onCancel: page == nil ? nil : { if !coordinator.composer.hasText { model.goBackInOverview() } }) {
                    if dictation.isActive { dictation.stop() } else { send() }
                }
                HStack(spacing: .ui(6)) {
                    ModelChip(model: model, coordinator: coordinator, locked: !coordinator.canChangeModel)
                    if dictationEnabled {
                        DictationControl(controller: dictation, composer: coordinator.composer, project: page?.name, branch: nil)
                    }
                    CoordinatorSend(model: model, coordinator: coordinator, composer: coordinator.composer, chat: chat, reduceMotion: reduceMotion, send: send)
                }.padding(.trailing, .ui(10)).padding(.bottom, .ui(10))
            }
            DictationNotice(controller: dictation)
        }
        .modifier(ComposerChrome(focused: focused))
    }

    private func send() {
        guard coordinator.canSend else { return }
        open = true
        Task { await coordinator.send() }
    }
}

/// Follows the message text's flags, so typing renders only this button.
private struct CoordinatorSend: View {
    let model: DeskModel
    @ObservedObject var coordinator: OverviewCoordinator
    @ObservedObject var composer: ComposerState
    let chat: Chat?
    let reduceMotion: Bool
    let send: () -> Void
    var body: some View {
        SendButton(running: chat.map { model.isBusy(threadID: $0.id) } == true, hasMessage: composer.hasMessage, canSend: coordinator.canSend,
                   reduceMotion: reduceMotion, send: { send() }, stop: { await coordinator.stop() })
    }
}

/// Follows the streamed text, so a reply renders only the conversation.
private struct CoordinatorConversation: View {
    let model: DeskModel
    @ObservedObject var transcript: TranscriptPresentation
    let activity: ChatActivityStore
    let chat: Chat?
    let starting: Bool
    var body: some View {
        let run = chat.map { model.runActivity(threadID: $0.id) }, working = starting || chat.map { model.isBusy(threadID: $0.id) } == true
        NativeTranscript(items: transcript.items, conversationID: chat?.id ?? "coordinator", followOutput: true, isWorking: working,
                         workingStatus: run?.status, workingSince: run?.since, unreadCompletionID: chat?.unreadCompletionID,
                         projectPath: chat.flatMap { model.workingDirectory(forChat: $0.id) }, prefixVersion: transcript.prefixVersion, onReadToEnd: { thread, completion in
            model.markResponseRead(threadID: thread, completionID: completion)
        })
    }
}
