import AgentContract
import AppKit
import AppCore
import AppTranscript
import SwiftUI

/// The coordinator at the bottom of Overview: its conversation, what it asks the user to decide, and the message field.
struct OverviewCoordinatorView: View {
    @ObservedObject var model: WorkspaceModel
    @ObservedObject var coordinator: OverviewCoordinator
    let pageHeight: CGFloat
    /// Height left below Overview's top chrome (a category's header); defaults to `pageHeight` when standalone.
    var availableHeight: CGFloat? = nil
    let contentWidth: CGFloat
    @AppStorage(DictationController.enabledKey) private var dictationEnabled = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var focused = false
    @State private var fileDropTargeted = false
    @StateObject private var dropWatchdog = DropTargetWatchdog()
    @State private var fieldHeight: CGFloat = 0
    @State private var composerHeight: CGFloat = 0
    @State private var headerHeight: CGFloat = 0
    @State private var cardHeight: CGFloat = 0
    @State private var dictation = DictationController()
    /// Without an engine it never opens its list.
    @State private var skills = SkillSuggestionController()
    @State private var panelArea = ViewReference()
    @State private var toggleArea = ViewReference()

    var body: some View {
        let chat = coordinator.chat
        let action = chat.flatMap { chat in model.pending.first { $0.threadID == chat.id } }
        let access = chat.flatMap { model.settingsProposalsByChat[$0.id]?.first }
        let cards = chat.flatMap { model.handoffProposalsByChat[$0.id] } ?? []
        let blocked = model.narrowBlockedHandoffPlans.first
        let stopped = model.queueBlockedHandoffPlans.first
        let decides = action != nil || access != nil || !cards.isEmpty || blocked != nil || stopped != nil
        let room = availableHeight ?? pageHeight
        let targetHeight = min(pageHeight * 0.8, room)
        let showsHeader = chat != nil || coordinator.starting
        let measuredHeader = showsHeader ? (headerHeight > 0 ? headerHeight : .ui(24)) : 0
        let measuredComposer = composerHeight > 0 ? composerHeight : (shownFieldHeight + .ui(40))
        // Outer padding (.ui(8) top + .ui(14) bottom) + header + its stack gap + composer.
        let baseChrome = .ui(22) + (showsHeader ? measuredHeader + .ui(8) : 0) + measuredComposer
        let queueHeight = QueuePanel.estimatedHeight(count: chat.map { model.queue(for: $0.id).count } ?? 0)
        // Reserve room for a decision card when both a card and queued messages are shown.
        let queueBudget = max(0, room - baseChrome - (decides ? .ui(120) + .ui(8) : 0) - .ui(8))
        let cappedQueue = queueHeight > 0 ? min(queueHeight, queueBudget) : 0
        let queueSlot = cappedQueue > 0 ? cappedQueue + .ui(8) : 0
        // What the header, the field and the queue leave; a taller card scrolls, so the field stays in a low window.
        let maxCardHeight = pageHeight > 0 ? max(0, room - baseChrome - queueSlot - .ui(8)) : 520
        let effectiveCardHeight = decides ? min(cardHeight > 0 ? cardHeight : .ui(200), maxCardHeight) : 0
        let cardSlot = decides ? effectiveCardHeight + .ui(8) : 0
        // The open panel takes up to 80% of the page (Daniil, 2026-12-24), bounded by the room below Overview's top chrome.
        // A longer message or a decision card takes its lines from the conversation before touching the composer.
        let conversationBudget = targetHeight - baseChrome - cardSlot - queueSlot - .ui(8)
        let conversation = max(0, decides ? min(pageHeight * 0.3, conversationBudget) : conversationBudget)
        let expanded = coordinator.isExpanded
        VStack(spacing: .ui(8)) {
            if showsHeader {
                header(chat, decides: decides)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                if conversation >= 120 {
                    CoordinatorConversation(model: model, transcript: coordinator.transcript, activity: model.activity, chat: chat, starting: coordinator.starting,
                                            expanded: expanded)
                        // The text keeps its size while the outer frame moves, so the animation never lays it out again.
                        .frame(height: conversation, alignment: .bottom)
                        .modifier(RevealedHeight(height: expanded ? conversation : 0))
                        // Slower than `AppMotion.standard`: the panel crosses most of the page (Daniil, 2026-12-24).
                        .animation(AppMotion.standard(reduceMotion, response: 0.55), value: expanded)
                        .allowsHitTesting(expanded).accessibilityHidden(!expanded)
                }
            }
            // An empty group would still take the stack's spacing.
            if decides {
                BoundedVerticalScroll(maxHeight: maxCardHeight) {
                    if let action {
                        ActionView(action: action, model: model).id(action.id)
                    } else if let access {
                        SettingsProposalCard(model: model, review: access).id(access.id)
                    } else if let card = cards.first {
                        HandoffProposalCard(model: model, proposal: card, remainingCount: cards.count).id(card.id)
                    } else if let blocked {
                        NarrowAccessBlockedCard(model: model, plan: blocked).id(blocked.id)
                            .padding(.ui(12)).background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 10))
                    } else if let stopped {
                        QueuedPlanCard(model: model, plan: stopped).id(stopped.id)
                            .padding(.ui(12)).background(AppPalette.attentionWash, in: RoundedRectangle(cornerRadius: 10))
                    }
                }.onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0 }
            }
            // Outside the conversation, so a waiting message stays visible in a closed panel and under a card.
            if let chat, cappedQueue > 0 {
                QueuePanel(model: model, columnWidth: contentWidth, fileDrop: fileDrop, threadID: chat.id, horizontalPadding: 0,
                           onFocusComposer: coordinator.focusComposer)
                    .frame(minHeight: min(QueuePanel.estimatedHeight(count: 1), cappedQueue), maxHeight: cappedQueue, alignment: .top)
            }
            field(chat)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { composerHeight = $0 }
        }
        .frame(maxWidth: contentWidth)
        .padding(.horizontal, .ui(24)).padding(.top, .ui(8)).padding(.bottom, .ui(14)).frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .top) { AppPalette.borderStrong.frame(height: 1) }
        // A strip of constant size: a blurred shadow would be drawn again in every frame of the movement and reach the sidebar.
        .overlay(alignment: .top) {
            // Darker than `AppPalette.shadow` (Daniil, 2026-12-24).
            let shadow = Color(nsColor: AppPalette.ns.shadow.withAlphaComponent(AppPalette.isDark ? 0.75 : 0.16))
            LinearGradient(stops: [.init(color: shadow.opacity(0), location: 0), .init(color: shadow.opacity(0.3), location: 0.55), .init(color: shadow, location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .frame(height: .ui(18)).offset(y: -.ui(18)).allowsHitTesting(false).accessibilityHidden(true)
        }
        .background(CoordinatorPanelEvents(panel: panelArea, toggle: toggleArea, covered: { isCovered },
                                           setExpanded: { coordinator.isExpanded = $0 }, openings: { coordinator.openings },
                                           escapeCollapses: { coordinator.isExpanded && !dictation.isActive && !skills.isActive }))
        .background(AppPalette.sidebar)
        .onDrop(of: [.fileURL], delegate: fileDrop)
        .overlay { FileDropHighlight(shown: fileDropTargeted) }
        .modifier(DropTargetRecovery(targeted: $fileDropTargeted, watchdog: dropWatchdog) { coordinator.focusComposer() })
        .onDisappear { coordinator.dropFocusRequest() }
        .onChange(of: focused) { if focused { coordinator.isExpanded = true } }
        .onChange(of: expanded) {
            // Focus the user has already moved elsewhere stays there.
            if !expanded, let panel = panelArea.view as? CoordinatorPanelEvents.PanelView, let window = panel.window,
               let field = window.firstResponder as? ComposerTextView, panel.holds(field) { window.makeFirstResponder(nil) }
        }
        .task(id: chat?.id) { await coordinator.load() }
    }

    private var isCovered: Bool { model.navigation.paletteShown || ImageViewerState.shared.current != nil }
    private var fileDrop: ChatFileDrop { ChatFileDrop(enabled: !isCovered, targeted: $fileDropTargeted) { coordinator.addDroppedFiles($0) } }

    private func header(_ chat: Chat?, decides: Bool) -> some View {
        let open = coordinator.isExpanded
        return HStack(spacing: .ui(6)) {
            Button { coordinator.isExpanded.toggle() } label: {
                HStack(spacing: .ui(6)) {
                    Image(systemName: open ? "chevron.down" : "chevron.right").font(.ui(.caption2).weight(.semibold)).frame(width: .ui(12))
                    Text(L10n.text("Координатор", "Coordinator")).font(.ui(.callout).weight(.medium))
                    if let status = status(chat, decides: decides) { Text(status).font(.ui(.callout)).foregroundStyle(AppPalette.muted) }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).pointingHandCursor().foregroundStyle(AppPalette.inkSoft).background(ViewAnchor(reference: toggleArea))
            .help(open ? L10n.text("Свернуть переписку", "Hide the conversation") : L10n.text("Показать переписку", "Show the conversation"))
            Spacer(minLength: 0)
            if model.state.isCoordinatorAutonomyEnabled, let pause = model.coordinatorAutonomyPause {
                Label(pause, systemImage: "pause.circle").font(.ui(.caption)).foregroundStyle(AppPalette.attentionInk).lineLimit(1).help(pause)
            }
            Toggle(L10n.text("Автономия", "Autonomy"), isOn: Binding(get: { model.state.isCoordinatorAutonomyEnabled },
                                                                     set: { model.setCoordinatorAutonomyEnabled($0) }))
                .toggleStyle(.switch).controlSize(.mini).font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize().pointingHandCursor()
                .help(CoordinatorAutonomySettings.summary)
            if model.state.isCoordinatorAutonomyEnabled {
                Toggle(CoordinatorAutonomySettings.launchTitle, isOn: Binding(get: { model.state.isCoordinatorLaunchMandateEnabled },
                                                                              set: { model.setCoordinatorLaunchMandateEnabled($0) }))
                    .toggleStyle(.switch).controlSize(.mini).font(.ui(.caption)).foregroundStyle(AppPalette.muted).fixedSize().pointingHandCursor()
                    .help(CoordinatorAutonomySettings.launchSummary)
                CoordinatorAccessModeSelect(model: model, showsTitle: true).fixedSize()
            }
            if let actions = model.state.coordinatorActions, !actions.isEmpty { CoordinatorActionsButton(model: model, actions: actions) }
            if chat != nil {
                Menu {
                    Button(L10n.text("Начать новый разговор", "Start a new conversation")) { Task { await coordinator.startOver() } }
                        .disabled(!coordinator.canStartOver)
                } label: { Image(systemName: "ellipsis").frame(width: .ui(24), height: .ui(20)).contentShape(Rectangle()) }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().pointingHandCursor()
                    .foregroundStyle(AppPalette.muted)
                    .help(L10n.text("Начать новый разговор", "Start a new conversation"))
                    .accessibilityLabel(L10n.text("Действия координатора", "Coordinator actions"))
            }
        }
    }

    private func status(_ chat: Chat?, decides: Bool) -> String? {
        guard let chat else { return L10n.text("Запускается…", "Starting…") }
        if decides, !coordinator.isExpanded { return L10n.text("Нужно решение", "Needs decision") }
        let queued = model.queuedMessages.count { $0.threadID == chat.id }
        if queued > 0 { return L10n.text("В очереди: \(queued)", "Queued: \(queued)") }
        if model.isBusy(threadID: chat.id) { return L10n.text("Отвечает…", "Replying…") }
        return !coordinator.isExpanded && chat.hasUnreadResponse ? L10n.text("Новый ответ", "New reply") : nil
    }

    private var shownFieldHeight: CGFloat { min(max(fieldHeight, InterfaceZoom.shared.scaled(46)), 208) }

    private func field(_ chat: Chat?) -> some View {
        let page = model.overviewProject
        return VStack(spacing: 0) {
            ComposerEditor(composer: coordinator.composer,
                           placeholder: page.map { L10n.text("Новая задача в \($0.name)…", "New task in \($0.name)…") } ?? L10n.text("Что сделать или что узнать?", "What should be done, or what do you want to know?"),
                           focused: $focused, focusRequest: coordinator.composerFocusRequest,
                           height: shownFieldHeight, onContentHeight: { fieldHeight = $0 },
                           completion: skills, dictation: dictation,
                           onCancel: {
                               if coordinator.isExpanded { coordinator.isExpanded = false }
                               else if page != nil, !coordinator.composer.hasText { model.goBackInOverview() }
                           }) {
                if dictation.isActive { dictation.stop() } else { send() }
            }
            DictationNotice(controller: dictation)
            HStack(spacing: .ui(6)) {
                Spacer(minLength: .ui(8))
                ModelChip(model: model, coordinator: coordinator, locked: !coordinator.canChangeModel)
                if dictationEnabled {
                    DictationControl(controller: dictation, composer: coordinator.composer, project: page?.name, branch: nil)
                }
                CoordinatorSend(model: model, coordinator: coordinator, composer: coordinator.composer, chat: chat, reduceMotion: reduceMotion, send: send)
            }.padding(.horizontal, .ui(8)).padding(.bottom, .ui(8))
        }
        .modifier(ComposerChrome(focused: focused))
    }

    private func send() {
        guard coordinator.canSend else { return }
        coordinator.isExpanded = true
        Task { await coordinator.send() }
    }
}

/// What the coordinator did to other chats, newest first, with Undo where the action can still be taken back.
private struct CoordinatorActionsButton: View {
    let model: WorkspaceModel
    let actions: [CoordinatorActionRecord]
    @State private var shown = false
    /// The action whose Undo waits for the chat's agent.
    @State private var undoing: String?

    var body: some View {
        Button { shown.toggle() } label: {
            Image(systemName: "clock.arrow.circlepath").frame(width: .ui(24), height: .ui(20)).contentShape(Rectangle())
        }
        .buttonStyle(.plain).pointingHandCursor().foregroundStyle(AppPalette.muted)
        .help(L10n.text("Действия координатора в чатах", "What the coordinator did in chats"))
        .accessibilityLabel(L10n.text("Действия координатора в чатах", "What the coordinator did in chats"))
        .popover(isPresented: $shown, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: .ui(8)) {
                Text(L10n.text("Действия", "Actions")).font(.ui(.headline))
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: .ui(10)) {
                        ForEach(actions.reversed()) { action in row(action) }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.frame(height: min(.ui(380), CGFloat(actions.count) * .ui(76)))
            }.padding(.ui(14)).frame(width: .ui(400))
        }
    }

    private func row(_ action: CoordinatorActionRecord) -> some View {
        HStack(alignment: .top, spacing: .ui(8)) {
            VStack(alignment: .leading, spacing: .ui(2)) {
                Text(verbatim: action.title() + ": " + action.chatTitle).font(.ui(.callout).weight(.medium)).lineLimit(1)
                if !action.summary.isEmpty { Text(verbatim: action.summary).font(.ui(.caption)).lineLimit(2) }
                if !action.reason.isEmpty { Text(L10n.text("Причина: ", "Reason: ") + action.reason).font(.ui(.caption)).foregroundStyle(AppPalette.muted).lineLimit(2) }
                Text(verbatim: [action.status(), action.source(), action.projectName,
                                action.createdAt.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: L10n.language.locale))]
                    .compactMap { $0 }.joined(separator: " · ")).font(.ui(.caption2)).foregroundStyle(AppPalette.muted).lineLimit(1)
            }
            Spacer(minLength: 0)
            if model.canUndoCoordinatorAction(action) {
                Button(L10n.text("Отменить", "Undo")) {
                    undoing = action.id
                    Task { await model.undoCoordinatorAction(action.id); undoing = nil }
                }.controlSize(.small).disabled(undoing != nil)
            }
        }
    }
}

/// Animates the height in the layout itself, so the page above moves with the panel in every frame.
/// An animated `frame` moves only the panel: the page takes its final size at once.
private struct RevealedHeight: ViewModifier, Animatable {
    var height: CGFloat
    nonisolated var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }
    func body(content: Content) -> some View { content.frame(height: max(0, height), alignment: .bottom).clipped() }
}

/// Follows the message text's flags, so typing renders only this button.
private struct CoordinatorSend: View {
    let model: WorkspaceModel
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
    let model: WorkspaceModel
    @ObservedObject var transcript: TranscriptPresentation
    let activity: ChatActivityStore
    let chat: Chat?
    let starting: Bool
    let expanded: Bool
    var body: some View {
        let run = chat.map { model.runActivity(threadID: $0.id) }, working = starting || chat.map { model.isBusy(threadID: $0.id) } == true
        NativeTranscript(items: transcript.items, conversationID: chat?.id ?? "coordinator", followOutput: true, isWorking: working,
                         workingStatus: run?.status, workingSince: run?.since, unreadCompletionID: expanded ? chat?.unreadCompletionID : nil,
                         projectPath: chat.flatMap { model.workingDirectory(forChat: $0.id) }, prefixVersion: transcript.prefixVersion, fillsWidth: true, onReadToEnd: { thread, completion in
            model.markResponseRead(threadID: thread, completionID: completion)
        })
    }
}

/// What a click or Esc does to the panel. Points and areas are in window coordinates.
enum CoordinatorPanelFocus {
    /// Nil leaves the panel as it is: the title bar, the panel's own arrow, something open above the page, or a context menu of the page.
    static func expanded(afterClickAt point: CGPoint, panel: CGRect, toggle: CGRect?, content: CGRect, covered: Bool, opensMenu: Bool) -> Bool? {
        guard !covered, content.contains(point), toggle?.contains(point) != true else { return nil }
        return panel.contains(point) ? true : opensMenu ? nil : false
    }
    /// An edited text and a search bar have their own Esc.
    static func escapeCollapses(expanded: Bool, covered: Bool, editingText: Bool) -> Bool { expanded && !covered && !editingText }
}

/// An AppKit view that marks where a SwiftUI view is in the window.
@MainActor private final class ViewReference { weak var view: NSView? }

private struct ViewAnchor: NSViewRepresentable {
    let reference: ViewReference
    func makeNSView(context: Context) -> NSView { let view = NSView(); reference.view = view; return view }
    func updateNSView(_ view: NSView, context: Context) {}
}

/// Watches the window's clicks, focus and Esc while the panel is on screen. Clicks always go on to what is under them.
private struct CoordinatorPanelEvents: NSViewRepresentable {
    let panel: ViewReference
    let toggle: ViewReference
    let covered: () -> Bool
    let setExpanded: (Bool) -> Void
    let openings: () -> Int
    let escapeCollapses: () -> Bool

    final class PanelView: NSView {
        var events: CoordinatorPanelEvents?
        /// Only the main thread changes it; `deinit` reads it when nobody else can.
        private nonisolated(unsafe) var monitor: Any?
        private var focus: NSKeyValueObservation?
        private var clickTask: Task<Void, Never>?

        deinit {
            if let monitor { NSEvent.removeMonitor(monitor) }
            clickTask?.cancel()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            clickTask?.cancel(); clickTask = nil
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            focus = nil
            guard let window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
                guard let self, let window = self.window, event.window === window else { return event }
                if event.type == .keyDown { return collapses(event, in: window) ? nil : event }
                clicked(event, in: window)
                return event
            }
            // Tab into the message field; the editor reports its focus only with the first typed character.
            focus = window.observe(\.firstResponder) { [weak self] window, _ in
                MainActor.assumeIsolated {
                    guard NSApp.currentEvent?.type == .keyDown, let self, let field = window.firstResponder as? ComposerTextView,
                          self.holds(field) else { return }
                    // SwiftUI may be updating its views now.
                    Task { self.events?.setExpanded(true) }
                }
            }
        }

        private var frameInWindow: CGRect { convert(bounds, to: nil) }
        /// The view lies behind the panel, so the field is never its descendant.
        func holds(_ field: NSView) -> Bool { frameInWindow.contains(field.convert(field.visibleRect, to: nil)) }

        private func isCovered(_ window: NSWindow) -> Bool {
            window.attachedSheet != nil || events?.covered() == true
                || window.childWindows?.contains { $0.isVisible && $0.className.contains("Popover") } == true
        }

        private func clicked(_ event: NSEvent, in window: NSWindow) {
            guard let expanded = CoordinatorPanelFocus.expanded(afterClickAt: event.locationInWindow, panel: frameInWindow,
                                                                toggle: events?.toggle.view.map { $0.convert($0.bounds, to: nil) },
                                                                content: window.contentLayoutRect, covered: isCovered(window),
                                                                opensMenu: event.type == .rightMouseDown || event.modifierFlags.contains(.control)) else { return }
            clickTask?.cancel()
            let openings = events?.openings()
            clickTask = Task { [weak self] in
                // Moving the page under a pressed button would lose its click.
                while !Task.isCancelled, NSEvent.pressedMouseButtons != 0 { try? await Task.sleep(for: .milliseconds(10)) }
                // The clicked button may have opened the panel itself.
                guard !Task.isCancelled, let events = self?.events, events.openings() == openings else { return }
                events.setExpanded(expanded)
            }
        }

        private func collapses(_ event: NSEvent, in window: NSWindow) -> Bool {
            guard event.keyCode == 53, !event.isARepeat, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty,
                  let events else { return false }
            let text = window.firstResponder as? NSTextView
            guard CoordinatorPanelFocus.escapeCollapses(expanded: events.escapeCollapses(), covered: isCovered(window),
                                                        editingText: text?.isEditable == true || text?.enclosingScrollView?.isFindBarVisible == true)
            else { return false }
            events.setExpanded(false)
            return true
        }
    }

    func makeNSView(context: Context) -> PanelView { let view = PanelView(); panel.view = view; return view }
    func updateNSView(_ view: PanelView, context: Context) { view.events = self }
}
