import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ContextCore
import ContextTranscript

/// Reads the dropped file URLs from the drag pasteboard while the drop is still on. Item providers resolve
/// after the drag ends, and a screenshot thumbnail deletes its temporary file by then, so the first drop was lost.
struct ChatFileDrop: DropDelegate {
    let enabled: Bool
    @Binding var targeted: Bool
    let add: ([URL]) -> Void
    func validateDrop(info: DropInfo) -> Bool { enabled && info.hasItemsConforming(to: [.fileURL]) }
    func dropEntered(info: DropInfo) { targeted = true }
    func dropExited(info: DropInfo) { targeted = false }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        // Re-arm the highlight: the watchdog may have cleared it while the drag is still on.
        if !targeted { targeted = true }
        return DropProposal(operation: enabled ? .copy : .forbidden)
    }
    func performDrop(info: DropInfo) -> Bool {
        targeted = false
        guard enabled else { return false }
        let pasteboard = NSPasteboard(name: .drag)
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            add(urls)
            return true
        }
        // Fallback for sources that only answer through item providers; keeps the drop order.
        let providers = info.itemProviders(for: [.fileURL])
        guard !providers.isEmpty else { return false }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                let url: URL? = await withCheckedContinuation { done in
                    _ = provider.loadObject(ofClass: URL.self) { url, _ in done.resume(returning: url) }
                }
                if let url { urls.append(url) }
            }
            add(urls)
        }
        return true
    }
}

/// Clears a drop highlight that outlived its drag. AppKit skips `dropExited` and `performDrop` when the drag source
/// cancels over the view (a screenshot thumbnail that is dismissed mid-drag), which left the overlay on the chat and
/// the composer unreachable. The watchdog clears the highlight once the mouse button is up or the user acts again.
@MainActor
final class DropTargetWatchdog: ObservableObject {
    private var monitor: Any?
    private var poll: Task<Void, Never>?
    /// `clear` runs once the drag ended without a drop callback; the caller hides the highlight and restores focus.
    func start(clear: @escaping @MainActor () -> Void) {
        stop()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .scrollWheel]) { event in
            Task { @MainActor in clear() }
            return event
        }
        poll = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled else { return }
                if NSEvent.pressedMouseButtons & 1 == 0 { clear(); return }
            }
        }
    }
    func stop() {
        poll?.cancel(); poll = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }
}

/// Runs the watchdog while the drop highlight is on; kept out of the chat body so the type checker stays fast.
private struct DropTargetRecovery: ViewModifier {
    @Binding var targeted: Bool
    let watchdog: DropTargetWatchdog
    let recovered: () -> Void
    func body(content: Content) -> some View {
        content
            .onChange(of: targeted) { _, on in
                guard on else { watchdog.stop(); return }
                watchdog.start {
                    guard targeted else { return }
                    targeted = false
                    recovered()
                }
            }
            .onDisappear { watchdog.stop() }
    }
}

/// One motion vocabulary for the shell: a critically damped spring (no overshoot without a flick behind it),
/// and opacity-only changes under Reduce Motion.
enum DeskMotion {
    static func standard(_ reduceMotion: Bool, response: Double = 0.32) -> Animation? {
        reduceMotion ? nil : .spring(response: response, dampingFraction: 1)
    }
    /// Enters and leaves along the same edge; a plain fade under Reduce Motion.
    static func slide(from edge: Edge, _ reduceMotion: Bool) -> AnyTransition {
        reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
    }
}

/// Shell buttons. `secondary`: tonal fill; `primary`: the one main action, moss; `wash`: moss wash for "New chat";
/// `text`: a tertiary text-only action in deep moss.
struct DeskButtonStyle: ButtonStyle {
    enum Kind { case secondary, primary, wash, text }
    var kind: Kind = .secondary
    var compact: Bool = false
    func makeBody(configuration: Configuration) -> some View { StyledBody(configuration: configuration, kind: kind, compact: compact) }

    private struct StyledBody: View {
        let configuration: ButtonStyleConfiguration
        let kind: Kind
        let compact: Bool
        @Environment(\.isEnabled) private var isEnabled
        @State private var hovering = false

        var body: some View {
            let radius: CGFloat = compact ? 8 : 10
            Group {
                // Secondary keeps the foreground its caller sets.
                if let foreground { configuration.label.foregroundStyle(foreground) } else { configuration.label }
            }.font(.ui(.callout).weight(.medium))
                .padding(.horizontal, .ui(kind == .text ? (compact ? 6 : 8) : (compact ? 11 : 14)))
                .padding(.vertical, .ui(compact ? 6 : 10))
                .background(fill(radius: radius))
                .contentShape(RoundedRectangle(cornerRadius: radius))
                .onHover { hovering = $0 }
                .pointingHandCursor()
        }
        private var hovered: Bool { hovering && isEnabled }
        private var foreground: Color? {
            switch kind {
            case .secondary: nil
            case .primary: isEnabled ? DeskPalette.primaryActionForeground : .secondary
            case .wash, .text: isEnabled ? DeskPalette.accentDeep : .secondary
            }
        }
        private func fill(radius: CGFloat) -> some View {
            let shape = RoundedRectangle(cornerRadius: radius)
            let (base, tone, amount): (Color, Color, Double) = switch kind {
            case .secondary: (configuration.isPressed ? DeskPalette.selection : hovered ? DeskPalette.rowHover : DeskPalette.subtle, .clear, 0)
            case .primary: isEnabled ? (DeskPalette.primaryAction, DeskPalette.primaryActionHover, configuration.isPressed ? 1 : hovered ? 0.65 : 0) : (DeskPalette.selection, .clear, 0)
            case .wash: (DeskPalette.accentWash, DeskPalette.accent, configuration.isPressed ? 0.16 : hovered ? 0.08 : 0)
            case .text: (configuration.isPressed ? DeskPalette.selection : hovered ? DeskPalette.subtle : .clear, .clear, 0)
            }
            return shape.fill(base).overlay(shape.fill(tone.opacity(amount)))
        }
    }
}

/// Search field of the sidebar and lists: tonal fill without a stroke; focused, it turns to canvas with a moss ring.
struct DeskSearchField: View {
    let prompt: String
    @Binding var text: String
    var clearable = false
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: .ui(8)) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text).textFieldStyle(.plain).focused($focused)
            if clearable && !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(PointerButtonStyle(base: .plain)).help(L10n.text("Очистить поиск", "Clear search"))
            }
        }.padding(.ui(10)).modifier(DeskFieldChrome(focused: focused))
    }
}

/// Fill and focus ring shared by the shell's text fields: subtle at rest, canvas plus a 3 pt moss ring outside the edge when focused.
struct DeskFieldChrome: ViewModifier {
    let focused: Bool
    var cornerRadius: CGFloat = 10
    func body(content: Content) -> some View {
        content
            .background(focused ? DeskPalette.canvas : DeskPalette.subtle, in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius + 1.5).stroke(DeskPalette.focusBorder, lineWidth: 3).padding(-1.5)
                .opacity(focused ? 1 : 0).allowsHitTesting(false))
    }
}

extension View {
    /// "Favorites" and similar titles above the sidebar groups.
    func sidebarSectionHeader() -> some View {
        font(.ui(.caption).weight(.semibold)).foregroundStyle(.secondary)
            .padding(.horizontal, .ui(8)).padding(.top, .ui(8)).padding(.bottom, .ui(4))
    }
}

/// The composer's round send/stop control: it gives under the pointer on press.
struct RoundControlStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { StyledBody(configuration: configuration) }

    private struct StyledBody: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor

        var body: some View {
            configuration.label
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1)
                .opacity(configuration.isPressed ? 0.85 : 1)
                .animation(.snappy(duration: 0.12), value: configuration.isPressed)
                .contentShape(Circle())
                .pointingHandCursor()
        }
    }
}

/// Sidebar icon buttons (the bottom dock, "+" beside Projects): a hover tint, and the selection fill while their page is open.
struct SidebarIconButtonStyle: ButtonStyle {
    var selected = false
    var width: CGFloat = .ui(34)
    var height: CGFloat = .ui(30)
    func makeBody(configuration: Configuration) -> some View { StyledBody(configuration: configuration, style: self) }

    private struct StyledBody: View {
        let configuration: ButtonStyleConfiguration
        let style: SidebarIconButtonStyle
        @State private var hovering = false

        var body: some View {
            configuration.label
                .font(.ui(size: 14))
                .foregroundStyle(style.selected ? DeskPalette.ink : DeskPalette.inkSoft)
                .frame(width: style.width, height: style.height)
                .background(style.selected || configuration.isPressed ? DeskPalette.selection : hovering ? DeskPalette.rowHover : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .onHover { hovering = $0 }
                .pointingHandCursor()
        }
    }
}

/// The "Needs you" row: an amber wash while anything waits, otherwise a plain sidebar item.
struct NeedsYouRowStyle: ButtonStyle {
    let active: Bool
    let selected: Bool
    func makeBody(configuration: Configuration) -> some View { StyledBody(configuration: configuration, active: active, selected: selected) }

    private struct StyledBody: View {
        let configuration: ButtonStyleConfiguration
        let active: Bool
        let selected: Bool
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: 10)
            configuration.label
                .padding(.horizontal, .ui(8)).padding(.vertical, .ui(8))
                .background(fill(shape))
                .contentShape(shape)
                .onHover { hovering = $0 }
                .pointingHandCursor()
        }
        @ViewBuilder private func fill(_ shape: RoundedRectangle) -> some View {
            if active {
                shape.fill(DeskPalette.attentionWash)
                    .overlay(shape.fill(DeskPalette.attention.opacity(configuration.isPressed ? 0.18 : selected ? 0.14 : hovering ? 0.08 : 0)))
                    .overlay(shape.strokeBorder(DeskPalette.attentionBorder, lineWidth: 1))
            } else {
                shape.fill(selected || configuration.isPressed ? DeskPalette.selection : hovering ? DeskPalette.rowHover : .clear)
            }
        }
    }
}

struct ChatView: View {
    @ObservedObject var model: DeskModel
    @Environment(ManagedChromeInventory.self) private var managedChrome: ManagedChromeInventory?
    @State private var composerFocused = false
    @State private var composerHeight: CGFloat = 22
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var showingJob = false
    @State private var fileDropTargeted = false
    @StateObject private var dropWatchdog = DropTargetWatchdog()
    /// Files opened from answers in the preview pane, with back/forward history.
    @StateObject private var preview = DocumentPreviewSession()
    /// The chat folder's file tree in the same side panel; a file picked there opens in the preview above it.
    @StateObject private var files = ProjectFilesModel()
    @State private var showingFiles = false
    /// The side panel's shown state, applied one change per slide: AppKit leaves an empty column behind when the panel
    /// is hidden while it is still sliding in (a quick double click on the files button).
    @State private var inspectorShown = false
    @State private var inspectorChangedAt = Date.distantPast
    @State private var inspectorSettle: Task<Void, Never>?
    /// Files the open chat changed or cited, in a column on the chat's right; it appears once the chat has any.
    /// Held without observing it: only `ChatFilesOverlay` redraws when the lists change, not the whole chat.
    @State private var chatFiles = ChatFilesModel()
    /// The composer's `/` skill list, held without observing it like `chatFiles`: only its menu redraws as it changes.
    @State private var skillSuggestions = SkillSuggestionController()
    @AppStorage(DictationController.enabledKey) private var dictationEnabled = true
    @State private var dictation = DictationController()
    /// Composer column: matches the transcript's readable column width (scaled with interface zoom), as in T3 Code.
    private var columnWidth: CGFloat { InterfaceZoom.shared.scaled(TranscriptScrollView.readableWidth) }
    /// T3 Code uses `min-h-[round(up,calc(2lh+--spacing(2)),1px)]` (~46 pt for 14 pt text) and `max-h-52` (208 pt).
    private var composerMinHeight: CGFloat { InterfaceZoom.shared.scaled(46) }
    /// The composer grows and shrinks smoothly; past its cap the height no longer changes, so nothing animates.
    private func resizeComposer(_ height: CGFloat) {
        let minHeight = composerMinHeight
        let visible = { (h: CGFloat) in min(max(h, minHeight), 208) }
        guard !reduceMotion, visible(height) != visible(composerHeight) else { composerHeight = height; return }
        withAnimation(.easeOut(duration: 0.16)) { composerHeight = height }
    }
    private struct FileScope: Equatable {
        let chatID: String?
        let projectID: UUID?
        let directory: String?
    }

    private var fileScope: FileScope {
        FileScope(chatID: model.chatID, projectID: model.projectID, directory: model.selectedWorkingDirectory)
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.currentAgentAuthenticated {
                HStack {
                    Text(model.profile(model.currentAgent)?.signInPrompt() ?? "").font(.ui(.callout))
                    Spacer()
                    Button(model.currentAgentConnected ? L10n.text("Войти", "Sign in") : L10n.text("Подключиться", "Connect")) { Task { await model.loginCurrentAgent() } }
                        .buttonStyle(DeskButtonStyle()).disabled(model.anyAgentConnecting)
                    // A per-chat engine signs in in a terminal; the app learns the result when asked.
                    if !model.traits(model.currentAgent).contains(.sharedEngine) && model.currentAgentConnected {
                        Button(L10n.text("Проверить вход", "Check sign-in")) { Task { await model.refreshAccount(model.currentAgent) } }
                    }
                }.padding()
            }
            if let chat = model.selectedChat {
                HandoffPlanBar(model: model, chat: chat)
                HandoffNavigationBar(model: model, chat: chat)
            }
            if let notice = model.localHistoryNotice {
                Text(notice).font(.ui(.caption)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, .ui(24)).padding(.vertical, .ui(8))
            }
            if let origin = model.selectedChat?.handoffOrigin {
                HStack {
                    Text(L10n.text("Контекст из чата", "Context from chat") + ": " + origin.conversation.value)
                        .font(.ui(.caption)).foregroundStyle(.secondary).textSelection(.enabled)
                }.padding(.horizontal, .ui(24))
            }
            ChatHistoryView(model: model, transcript: model.transcript, onOpenFile: openPreview)
            if let action = model.currentAction {
                ActionView(action: action, model: model).id(action.id)
                    .task(id: "\(action.id):\(model.loadingChat)") {
                        if NSApplication.shared.isActive { model.markActionRead(action) }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                        model.markActionRead(action)
                    }
                    // Same column as the composer it sits on, and it arrives from the composer's side.
                    .frame(minWidth: 0, maxWidth: columnWidth).padding(.horizontal, .ui(24))
                    .transition(DeskMotion.slide(from: .bottom, reduceMotion))
            }
            if let review = model.currentSettingsProposal {
                SettingsProposalCard(model: model, review: review).id(review.id)
                    .frame(minWidth: 0, maxWidth: columnWidth).padding(.horizontal, .ui(24))
                    .transition(DeskMotion.slide(from: .bottom, reduceMotion))
            }
            if let proposal = model.currentHandoffProposal {
                HandoffProposalCard(model: model, proposal: proposal, remainingCount: model.currentHandoffProposals.count)
                    .id(proposal.id)
                    .frame(minWidth: 0, maxWidth: columnWidth).padding(.horizontal, .ui(24))
                    .transition(DeskMotion.slide(from: .bottom, reduceMotion))
            }
            if let chat = model.selectedChat, chat.isScheduledRecord, !model.selectedChatIsArchived {
                Label(DeskModel.scheduledRecordFollowUpNotice, systemImage: "clock.arrow.circlepath")
                    .font(.ui(.callout)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, .ui(24)).padding(.vertical, .ui(8))
            }
            if let chat = model.selectedChat { CrossReviewBar(model: model, chatID: chat.id, columnWidth: columnWidth) }
            if let chat = model.selectedChat { CodingWorkerBar(model: model, chatID: chat.id, columnWidth: columnWidth) }
            if let chat = model.selectedChat { TurnProgressBar(model: model, chatID: chat.id, columnWidth: columnWidth) }
            if let chat = model.selectedChat { SubagentsBar(model: model, chatID: chat.id, columnWidth: columnWidth) }
            if let chat = model.selectedChat {
                ChatServersBar(label: chat.nativeSession?.nativeID, folder: model.selectedWorkingDirectory, columnWidth: columnWidth)
            }
            if let chat = model.selectedChat, let notice = model.backgroundWaitNotice(chat.id) {
                HStack(alignment: .firstTextBaseline, spacing: .ui(12)) {
                    Label(notice, systemImage: "hourglass").foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if model.canStopBackgroundTasks(chat.id) {
                        Button { Task { await model.stopBackgroundTasks(threadID: chat.id) } } label: {
                            Label(L10n.text("Остановить фоновые задачи", "Stop background tasks"), systemImage: "stop.circle")
                        }
                        .controlSize(.small).fixedSize()
                        .disabled(model.stoppingTasks.contains(DeskModel.stopKey(threadID: chat.id, task: nil)))
                        .help(L10n.text("Остановить все фоновые задачи и подагентов этого чата. Чат останется открытым.",
                                        "Stop all background tasks and sub-agents of this chat. The chat stays open."))
                    }
                }
                .font(.ui(.callout))
                .frame(maxWidth: columnWidth, alignment: .leading).padding(.horizontal, .ui(24)).padding(.vertical, .ui(8))
            }
            if let chat = model.selectedChat { LimitResumeBar(model: model, chat: chat, columnWidth: columnWidth) }
            if model.selectedChatIsArchived, let chat = model.selectedChat {
                HStack {
                    Label(L10n.text("Чат в архиве. Полный вывод инструментов сокращён до кратких строк и после восстановления не возвращается.", "This chat is archived. Full tool output was reduced to one-line summaries and does not come back when the chat is restored."), systemImage: "archivebox")
                    Spacer()
                    Button(L10n.text("Восстановить", "Restore")) { Task { await model.setChatArchived(chat.id, archived: false) } }
                        .buttonStyle(DeskButtonStyle(kind: .text)).disabled(!model.canDeleteChat(chat.id))
                }.frame(maxWidth: columnWidth).padding(.horizontal, .ui(24)).padding(.vertical, .ui(12))
            }
            QueuePanel(model: model, columnWidth: columnWidth,
                       fileDrop: ChatFileDrop(enabled: !model.selectedChatIsArchived, targeted: $fileDropTargeted) { model.addDroppedFiles($0) })
            BranchChangeBanner(model: model, width: columnWidth)
            if !model.selectedChatIsArchived {
            VStack(spacing: 0) {
                ComposerEditor(composer: model.composer,
                               placeholder: model.selectedChat?.isScheduledRecord == true ? L10n.text("Ответить в новом чате…", "Reply in a new chat…") : L10n.text("Напиши сообщение…", "Write a message…"),
                               focused: $composerFocused, focusRequest: model.composerFocusRequest,
                               height: min(max(composerHeight, composerMinHeight), 208), onContentHeight: resizeComposer,
                               completion: skillSuggestions, dictation: dictation) {
                    // While dictating, Return only stops it: the last words are still arriving.
                    if dictation.isActive { dictation.stop() } else { Task { await model.send() } }
                }
                DictationNotice(controller: dictation)
                if !model.roleRefusal.isEmpty {
                    Label(model.roleRefusalNotice, systemImage: "exclamationmark.triangle.fill")
                        .font(.ui(.caption)).foregroundStyle(DeskPalette.problem)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16).padding(.bottom, 6)
                }
                HStack(spacing: .ui(6)) {
                    if model.roleSelection != nil || !model.currentAddOns.isEmpty {
                        OverriddenRoleChip(model: model)
                    }
                    if model.currentProjectSupportsVerifyBuild && model.currentChatSkipsVerifyBuild {
                        skipVerifyBuildChip
                    }
                    Spacer(minLength: .ui(8))
                    ModelChip(model: model)
                    if dictationEnabled {
                        DictationControl(controller: dictation, composer: model.composer, project: model.selectedProject?.name,
                                         branch: model.gitStatus.status(for: model.selectedWorkingDirectory)?.branch)
                    }
                    SendControl(model: model, composer: model.composer, reduceMotion: reduceMotion)
                }.padding(.horizontal, .ui(8)).padding(.bottom, .ui(8))
            }.background(RoundedRectangle(cornerRadius: 16).fill(DeskPalette.surface)
                    .shadow(color: DeskPalette.isDark ? .clear : DeskPalette.shadow, radius: 2, y: 1))
                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(DeskPalette.borderStrong, lineWidth: 1)
                    .opacity(composerFocused ? 0 : 1).allowsHitTesting(false))
                .overlay(RoundedRectangle(cornerRadius: 16.75).stroke(DeskPalette.focusBorder, lineWidth: 1.5).padding(-0.75)
                    .opacity(composerFocused ? 1 : 0).allowsHitTesting(false))
                // Rises above the composer's top edge, over the transcript.
                .overlay(alignment: .topLeading) {
                    SkillSuggestionMenu(controller: skillSuggestions)
                        .padding(.horizontal, .ui(8))
                        .alignmentGuide(.top) { $0[.bottom] + 6 }
                }
                .frame(maxWidth: columnWidth).padding(.horizontal, .ui(24))
            composerContextBar
            }
        }
        .animation(DeskMotion.standard(reduceMotion), value: model.currentAction?.id)
        .animation(DeskMotion.standard(reduceMotion), value: model.currentSettingsProposal?.id)
        .animation(DeskMotion.standard(reduceMotion), value: model.currentHandoffProposal?.id)
        .overlay(alignment: .topTrailing) {
            ChatFilesOverlay(files: chatFiles, model: model, open: openPreview,
                             addToMessage: { model.addDroppedFiles([$0]) })
        }
        .background(DeskPalette.canvas)
        // The whole chat accepts dropped files, such as a screenshot thumbnail, and adds their paths to the draft.
        .onDrop(of: [.fileURL], delegate: ChatFileDrop(enabled: !model.selectedChatIsArchived, targeted: $fileDropTargeted) { model.addDroppedFiles($0) })
        .overlay {
            ZStack {
            if fileDropTargeted && !model.selectedChatIsArchived {
                RoundedRectangle(cornerRadius: 16).fill(DeskPalette.subtle.opacity(0.6))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(DeskPalette.accent, style: StrokeStyle(lineWidth: 2, dash: [8, 6])))
                    .overlay(Label(L10n.text("Отпусти, чтобы добавить путь к файлу в сообщение", "Drop to add the file path to the message"), systemImage: "photo.badge.plus")
                        .font(.ui(.title3).weight(.medium)).foregroundStyle(.secondary))
                    .padding(12).allowsHitTesting(false)
                    .transition(.opacity)
            }
            }.animation(.snappy(duration: 0.15), value: fileDropTargeted)
        }
        .modifier(DropTargetRecovery(targeted: $fileDropTargeted, watchdog: dropWatchdog) { model.focusComposer() })
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if model.selectedWorkingDirectory != nil {
                    Button { toggleFiles() } label: {
                        Label(L10n.text("Файлы проекта", "Project files"), systemImage: "folder")
                    }
                    .pointingHandCursor()
                    .help(L10n.text("Файлы проекта (⇧⌘E)", "Project files (⇧⌘E)"))
                    .keyboardShortcut("e", modifiers: [.command, .shift])
                }
                if let folder = model.selectedWorkingDirectory {
                    OpenTerminalButton(folder: folder)
                }
                if let chat = model.selectedChat {
                    if let managedChrome {
                        ManagedChromeTabButton(model: model, monitor: managedChrome, chatID: chat.id)
                    }
                    if model.state.browserEnabled == true, let session = chat.nativeSession, model.isRegistered(session.connection) {
                        ChatBrowserControls(session: session, project: model.selectedWorkingDirectory ?? "",
                                            busy: model.isBusy(threadID: chat.id) || model.isChangingChat(chat.id),
                                            ownerName: model.browserProfileOwnerName) { action in
                            try await model.changeBrowserProfile(chatID: chat.id, action: action)
                        }
                            .id(session.nativeID)
                    }
                    if !chat.isScheduledRecord {
                        let job = model.state.chats.first { $0.id == chat.id }?.job
                        let jobActive = job?.isActive == true
                        Menu {
                            Button { showingJob = true } label: {
                                Label(jobActive ? L10n.text("Задача чата (активна)…", "Chat job (active)…")
                                                : L10n.text("Задача чата…", "Chat job…"),
                                      systemImage: jobActive ? "flag.fill" : "flag")
                            }
                        } label: {
                            Label(L10n.text("Ещё", "More"), systemImage: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton).fixedSize().pointingHandCursor()
                        .help(L10n.text("Задача чата", "Chat job"))
                        .popover(isPresented: $showingJob, arrowEdge: .bottom) {
                            ChatJobPanel(model: model, chatID: chat.id, transcript: model.transcript)
                        }
                    }
                } else if model.state.browserEnabled == true, model.isRegistered(model.currentAgent), let project = model.selectedProject,
                          model.newChatWorkspaces[project.id] == nil { // A worktree chat starts with its own browser profile.
                    NewChatBrowserProfilePicker(project: project.path, connection: model.currentAgent, ownerName: model.browserProfileOwnerName, selection: Binding(
                        get: { model.newChatBrowserProfiles[project.id] },
                        set: { model.newChatBrowserProfiles[project.id] = $0 }))
                        .disabled(model.sending)
                }
            }
        }
        // Expanding moves the preview out of the inspector, so hiding the inspector then must not close it.
        .inspector(isPresented: Binding(get: { inspectorShown },
                                        set: { shown in
                                            AppLog.ui.info("inspector set by SwiftUI: \(shown), wanted \(wantsInspector)")
                                            inspectorSettle?.cancel()
                                            inspectorShown = shown; inspectorChangedAt = .now
                                            if !shown && !preview.expanded { preview.close(); showingFiles = false }
                                            // A late write-back of an earlier slide must not override a newer wish.
                                            syncInspector()
                                        })) {
            Group {
                if let current = preview.current, !preview.expanded {
                    DocumentPreviewView(session: preview, model: current, onQuote: quoteIntoDraft,
                                        onShowFiles: showingFiles ? { preview.close() } : nil)
                        .id(current.id)
                } else if showingFiles {
                    ProjectFilesView(files: files, open: { openPreview($0, line: nil) },
                                     addToMessage: { model.addDroppedFiles([$0]) }, close: { showingFiles = false })
                }
            }
            .inspectorColumnWidth(520)
        }
        .onChange(of: wantsInspector, initial: true) { _, _ in syncInspector() }
        .onChange(of: fileScope) { _, _ in
            showingFiles = false
            preview.close()
            files.expanded = []
            files.selection = nil
            files.query = ""
        }
        .task(id: showingFiles ? model.selectedWorkingDirectory : nil) {
            if showingFiles { await files.load(model.selectedWorkingDirectory, force: true) }
        }
        // The column appears by itself once the chat has files, so its lists follow the transcript; the update is
        // throttled and parses only changed messages.
        .onChange(of: model.chatID, initial: true) { _, _ in refreshChatFiles(immediately: true) }
        .onChange(of: model.chatID) { _, _ in skillSuggestions.reset(); dictation.cancel(); showingJob = false }
        .onChange(of: model.currentAgent, initial: true) { _, agent in
            skillSuggestions.setEngine(SkillSuggestions.syntax(for: agent.agent))
        }
        // Project skills follow the chat's working folder; a new chat's draft uses the selected project's folder.
        .onChange(of: model.selectedWorkingDirectory, initial: true) { _, path in skillSuggestions.setProject(path) }
        .onReceive(model.transcript.$items) { _ in refreshChatFiles() }
        .overlay {
            ZStack {
                if preview.expanded, let current = preview.current {
                    // Grows out of the inspector's side and returns there; only scale and opacity animate, never the frame.
                    DocumentPreviewView(session: preview, model: current, onQuote: quoteIntoDraft)
                        .id(current.id)
                        .background(DeskPalette.canvas)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98, anchor: .trailing)))
                }
            }.animation(DeskMotion.standard(reduceMotion, response: 0.28) ?? .easeOut(duration: 0.12), value: preview.expanded)
        }
        .onChange(of: preview.expanded) { _, expanded in model.documentExpanded = expanded }
        .onDisappear { model.documentExpanded = false }
    }

    private var skipVerifyBuildChip: some View {
        Button {
            model.setCurrentChatSkipsVerifyBuild(false)
        } label: {
            HStack(spacing: .ui(4)) {
                Image(systemName: "hammer")
                    .font(.system(size: .ui(10), weight: .semibold))
                Text(L10n.text("Без verify build", "No verify build"))
                    .font(.ui(.caption).weight(.medium))
                Image(systemName: "xmark")
                    .font(.system(size: .ui(8), weight: .bold))
                    .opacity(0.75)
            }
            .foregroundStyle(DeskPalette.attentionInk)
            .padding(.horizontal, .ui(8)).padding(.vertical, .ui(4))
            .background(Capsule().fill(DeskPalette.attentionWash))
            .overlay(Capsule().strokeBorder(DeskPalette.attention.opacity(0.45), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
        .disabled(model.busy || model.sending)
        .pointingHandCursor()
        .help(L10n.text("Verify build отключён для этого чата. Нажми, чтобы снова включить.",
                        "Verify build is disabled for this chat. Click to re-enable."))
    }

    /// Quiet context bar under the composer card: workspace (new chats), default role, route note, context usage, branch and PR.
    private var composerContextBar: some View {
        HStack(spacing: .ui(8)) {
            HStack(spacing: .ui(6)) {
                if model.chatID == nil, let project = model.selectedProject, model.gitStatus.status(for: project.path) != nil {
                    NewChatWorkspaceChip(model: model, project: project)
                }
                if model.roleSelection == nil && model.currentAddOns.isEmpty {
                    QuietFooterMenu(title: model.projectRoleTitle,
                                    systemImage: model.accessMode == .fullAccess ? "lock.open" : "lock") {
                        ChatRoleMenuContent(model: model)
                    }
                    .disabled(model.busy || model.sending)
                    .help(ChatRoleHelp.text(for: model,
                                            suffix: L10n.text("Роль по умолчанию для этого проекта; нажми, чтобы изменить для чата.",
                                                              "Default role for this project; click to override for this chat.")))
                }
            }
            Spacer(minLength: .ui(4))
            HStack(spacing: .ui(6)) {
                if model.chatID != nil {
                    ChatContextRing(activity: model.activity, chatID: model.chatID, agentName: model.currentAgentName,
                                    onCompact: model.canCompactCurrentChat ? { Task { await model.compactCurrentChat() } } : nil)
                }
                ComposerPullRequestChip(model: model)
            }
        }
        .padding(.horizontal, .ui(8))
        .frame(maxWidth: columnWidth)
        .padding(.horizontal, .ui(24)).padding(.top, .ui(8)).padding(.bottom, .ui(8))
    }

    /// Images go to the viewer over the window (with the chat's other images), other files to the side preview.
    private func openPreview(_ url: URL, line: Int?) {
        if TranscriptImagePaths.isImage(url) {
            ImageViewerState.shared.show(url, gallery: ImageViewerState.gallery(model.transcript.displayItems(project: model.projectID, chat: model.chatID)))
        } else {
            preview.open(url, line: line)
        }
    }

    /// Shows the file tree (closing a file opened beside it) or hides the panel when the tree is already up.
    private func toggleFiles() {
        if showingFiles && preview.current == nil { showingFiles = false; return }
        preview.close()
        showingFiles = true
    }

    private var wantsInspector: Bool { (preview.current != nil || showingFiles) && !preview.expanded }

    /// Shows or hides the side panel to match `wantsInspector`. A change that comes while the panel still slides
    /// waits for the slide to end, and only the latest wish is applied then.
    private func syncInspector() {
        inspectorSettle?.cancel(); inspectorSettle = nil
        let wanted = wantsInspector
        guard wanted != inspectorShown else { return }
        let wait = inspectorChangedAt.addingTimeInterval(0.45).timeIntervalSinceNow
        AppLog.ui.info("inspector wanted \(wanted), wait \(max(wait, 0), format: .fixed(precision: 2)) s")
        guard wait > 0 else { inspectorShown = wanted; inspectorChangedAt = .now; return }
        inspectorSettle = Task { @MainActor in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            syncInspector()
        }
    }

    private func refreshChatFiles(immediately: Bool = false) {
        chatFiles.update(chatID: model.chatID, items: model.transcript.items, projectPath: model.selectedWorkingDirectory,
                         engine: model.turnCheckpoints.engine, immediately: immediately)
    }

    /// A fragment selected in the preview goes into the draft with its file and lines; nothing is sent.
    private func quoteIntoDraft(_ url: URL, text: String, lines: ClosedRange<Int>?) {
        let path = TranscriptScrollView.relativePath(url.path, project: model.selectedWorkingDirectory) ?? url.path
        model.composer.text = DocumentQuote.draft(path: path, lines: lines, text: text, appendingTo: model.composer.text)
        // The composer is hidden behind an expanded preview.
        preview.expanded = false
        model.focusComposer()
    }
}

/// Only this subtree observes streamed text; the composer/sidebar/settings do not.
/// Decoupled from `DeskModel.objectWillChange`: observes `transcript` and narrow `@Observable` stores
/// (`historyState`, `activity`, `attentionState`), so unrelated `@Published` writes do not re-render the transcript.
struct ChatHistoryView: View {
    let model: DeskModel
    @ObservedObject var transcript: TranscriptPresentation
    var onOpenFile: ((URL, Int?) -> Void)? = nil
    var body: some View {
        // The transcript view stays while a chat loads or a new chat is empty: it keeps recently shown chats rendered,
        // so switching back to one swaps its text in instead of rendering it again.
        let history = model.historyState
        let sourceItems = transcript.items
        let renderedItems = transcript.displayItems(project: history.projectID, chat: history.chatID)
        let covered = history.loadingChat || renderedItems.isEmpty
        let workingStatus = history.busy ? model.activity.statuses[history.runKey] : nil
        let unreadResponseItemID = history.chatID.flatMap { model.attentionState.unreadResponseItems[$0] }
        ZStack {
            // Always following: the transcript itself stops while the reader is scrolled up and resumes at the end.
            NativeTranscript(items: renderedItems, conversationID: history.chatID, followOutput: true,
                             isWorking: history.busy, workingStatus: workingStatus, workingSince: history.workingSince, unreadCompletionID: history.unreadCompletionID,
                             unreadResponseItemID: unreadResponseItemID,
                             projectPath: history.workingDirectory, isLoading: history.loadingChat, prefixVersion: transcript.prefixVersion, onOpenFile: onOpenFile) { threadID, completionID in
                guard transcript.items == sourceItems else { return }
                model.markResponseRead(threadID: threadID, completionID: completionID)
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(covered ? 0 : 1)
                .allowsHitTesting(!covered)
                .accessibilityHidden(covered)
            if history.loadingChat {
                ChatLoadingIndicator()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if renderedItems.isEmpty {
                emptyState(chatID: history.chatID, projectName: history.projectName, isArchived: history.chatIsArchived)
            }
        }
    }
    private func emptyState(chatID: String?, projectName: String, isArchived: Bool) -> some View {
        VStack {
            EmptyState(icon: "bubble.left.and.bubble.right", title: L10n.text("Чем помочь с проектом?", "How can I help with your project?"), text: chatID == nil ? L10n.text("Первое сообщение создаст новый чат в папке «\(projectName)»", "Your first message will create a new chat in “\(projectName)”") : L10n.text("Чат в папке «\(projectName)»", "Chat in “\(projectName)”"))
            if !isArchived {
                HStack {
                    suggestion(L10n.text("Объясни проект", "Explain the project"), prompt: L10n.text("Объясни структуру этого проекта и как его запустить.", "Explain this project’s structure and how to run it."))
                    suggestion(L10n.text("Найди проблемы", "Find problems"), prompt: L10n.text("Проверь проект и расскажи о найденных проблемах.", "Review the project and describe any problems you find."))
                }.padding(.bottom, 24)
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    private func suggestion(_ title: String, prompt: String) -> some View {
        Button(title) { model.composer.text = prompt }.buttonStyle(DeskButtonStyle())
    }
}

/// The editor with its placeholder. Only this view and the two buttons below follow the composer's
/// state; the chat view itself does not, so a keystroke renders nothing above the composer.
private struct ComposerEditor: View {
    @ObservedObject var composer: ComposerState
    let placeholder: String
    @Binding var focused: Bool
    let focusRequest: UUID?
    let height: CGFloat
    let onContentHeight: (CGFloat) -> Void
    let completion: SkillSuggestionController
    let dictation: DictationController
    let onSubmit: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Images named in the draft, numbered like their chips in the text.
            ComposerAttachmentsBar(composer: composer)
            ZStack(alignment: .topLeading) {
                if !composer.hasText {
                    Text(placeholder).font(.ui(size: 14)).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.top, 16).allowsHitTesting(false)
                }
                // NSTextContainer adds 5 pt lineFragmentPadding and 2 pt vertical textContainerInset,
                // so 11 / 14 / 6 aligns text to T3 Code's exact `px-4 pt-4 pb-2` (16 / 16 / 8 pt).
                MessageComposer(state: composer, focused: $focused, focusRequest: focusRequest, onContentHeight: onContentHeight,
                                completion: completion, dictation: dictation.text, onSubmit: onSubmit)
                    .frame(height: height).padding(.horizontal, 11).padding(.top, 14).padding(.bottom, 6)
                    .accessibilityLabel(L10n.text("Сообщение", "Message"))
            }
        }
        .animation(.easeOut(duration: 0.15), value: composer.images)
    }
}

/// One round control: stop while a response runs and nothing is typed, otherwise send or queue.
/// A single button, so the symbol morphs in place instead of one control replacing another.
/// It observes the composer's flags, not its text: only the first typed character and a cleared draft render it.
private struct SendControl: View {
    @ObservedObject var model: DeskModel
    @ObservedObject var composer: ComposerState
    let reduceMotion: Bool
    var body: some View {
        let stops = model.busy && !composer.hasMessage
        Button { Task { if stops { await model.interrupt() } else { await model.send() } } } label: {
            Image(systemName: stops ? "stop.fill" : "arrow.up")
                .font(stops ? .ui(size: 11) : .ui(size: 14, weight: .semibold))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: .ui(32), height: .ui(32))
                .foregroundStyle(stops || model.canSend ? DeskPalette.primaryActionForeground : Color.secondary)
                .background(stops || model.canSend ? DeskPalette.primaryAction : DeskPalette.selection, in: Circle())
        }.buttonStyle(RoundControlStyle())
            .keyboardShortcut(stops ? nil : KeyboardShortcut(.return, modifiers: .command))
            .disabled(!stops && !model.canSend)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: stops)
            .animation(.easeOut(duration: 0.12), value: model.canSend)
            .help(stops ? L10n.text("Остановить ответ", "Stop response") : model.busy ? L10n.text("Добавить в очередь · Enter. Shift+Enter — новая строка", "Add to queue · Enter. Shift+Enter for a new line") : L10n.text("Отправить · Enter. Shift+Enter — новая строка", "Send · Enter. Shift+Enter for a new line"))
            .accessibilityLabel(stops ? L10n.text("Остановить ответ", "Stop response") : L10n.text("Отправить сообщение", "Send message"))
    }
}

struct MessageRow: View {
    let item: TranscriptItem
    @State private var copied = false
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            if item.kind == "user" { Spacer(minLength: 70) }
            else { Image(systemName: "sparkle").font(.ui(.title3)).padding(.top, 4).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 10) {
                Text(item.kind == "user" ? L10n.text("Ты", "You") : (item.speakerName)).font(.ui(.caption).weight(.semibold)).foregroundStyle(.secondary)
                MessageText(text: item.text)
                Button {
                    NSPasteboard.general.clearContents(); NSPasteboard.general.setString(item.text, forType: .string)
                    copied = true
                } label: { Label(copied ? L10n.text("Скопировано", "Copied") : L10n.text("Копировать", "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc").font(.ui(.caption2)) }
                    .buttonStyle(PointerButtonStyle(base: .plain)).foregroundStyle(.secondary)
            }.padding(item.kind == "user" ? 16 : 0)
                .background(item.kind == "user" ? Color(nsColor: DeskPalette.outgoingBubble) : .clear, in: RoundedRectangle(cornerRadius: 16))
            if item.kind != "user" { Spacer(minLength: 0) }
        }
    }
}

struct UsageDetail: View {
    let usage: UsageSnapshot?
    var agentName = TranscriptItem.legacyAgentName
    var onCompact: (() -> Void)? = nil
    /// Until the window is reported, the occupied size alone is still a measurement.
    static func footer(_ usage: UsageSnapshot?, language: AppLanguage = L10n.language) -> String {
        if let percent = ContextRing.percent(usage) { return L10n.text("Контекст ≈\(percent)", "Context ≈\(percent)", language: language) }
        if let last = usage?.last {
            let value = tokens(last)
            return L10n.text("Контекст (токены): \(value)", "Context: \(value) tokens", language: language)
        }
        return L10n.text("Контекст: нет данных", "Context: no data", language: language)
    }
    /// Footer badge: minutes left in the prompt cache, or that it has expired.
    static func cacheBadge(_ state: PromptCacheState, language: AppLanguage = L10n.language) -> String {
        switch state {
        case .warm(let remaining), .expiring(let remaining):
            let minutes = max(1, Int((remaining / 60).rounded(.up)))
            return L10n.text("Кэш: \(minutes) мин", "Cache: \(minutes) min", language: language)
        case .cold: return L10n.text("Кэш остыл", "Cache expired", language: language)
        }
    }
    static var cacheHelp: String {
        L10n.text("Кэш промпта живёт ограниченное время после последнего запроса. Пока он тёплый, следующее сообщение перечитывает разговор дёшево. После истечения следующее сообщение заново оплачивает весь контекст: для длинного чата дешевле начать новый или сделать передачу.",
                  "The prompt cache lasts a limited time after the last request. While it is warm, the next message re-reads the conversation cheaply. After it expires, the next message pays for the whole context again: for a long chat, a new chat or a handoff costs less.")
    }
    static func cacheLifetime(_ ttl: TimeInterval, language: AppLanguage = L10n.language) -> String {
        ttl >= 3600 ? L10n.text("\(Int(ttl / 3600)) ч", "\(Int(ttl / 3600)) h", language: language)
                    : L10n.text("\(Int(ttl / 60)) мин", "\(Int(ttl / 60)) min", language: language)
    }
    /// Exact token count grouped by thousands with a no-break space in both languages: 1 000 000.
    static func tokens(_ value: Int) -> String {
        let digits = Array(String(value.magnitude))
        var text = ""
        for (index, digit) in digits.enumerated() {
            if index > 0, (digits.count - index) % 3 == 0 { text.append("\u{a0}") }
            text.append(digit)
        }
        return value < 0 ? "-" + text : text
    }
    /// Cache row value in one unit: "42 of 60 min", or that it has expired.
    static func cacheRemaining(_ state: PromptCacheState, ttl: TimeInterval, language: AppLanguage = L10n.language) -> String {
        switch state {
        case .warm(let remaining), .expiring(let remaining):
            let minutes = max(1, Int((remaining / 60).rounded(.up)))
            let total = max(minutes, Int((ttl / 60).rounded()))
            return L10n.text("\(minutes) из \(total) мин", "\(minutes) of \(total) min", language: language)
        case .cold: return L10n.text("Остыл", "Expired", language: language)
        }
    }
    /// Time only for today, otherwise the short date as well.
    static func time(_ date: Date, now: Date = Date()) -> String {
        let style: Date.FormatStyle = Calendar.current.isDate(date, inSameDayAs: now)
            ? .dateTime.hour().minute() : .dateTime.day().month(.abbreviated).hour().minute()
        return date.formatted(style.locale(L10n.locale))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(L10n.text("Контекст и токены", "Context and tokens")).font(.ui(.headline))
                Spacer()
                if let fraction = usage?.contextFraction {
                    Text(fraction.formatted(.percent.precision(.fractionLength(0)).locale(L10n.locale)))
                        .font(.ui(.headline)).monospacedDigit()
                        .foregroundStyle(fraction >= ContextRing.highFraction ? DeskPalette.attention : .primary)
                }
            }
            if let usage {
                if let fraction = usage.contextFraction {
                    ProgressView(value: fraction)
                        .tint(fraction >= ContextRing.highFraction ? DeskPalette.attention : DeskPalette.accent)
                }
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                    row(L10n.text("Занято", "In use"), usage.last)
                    row(L10n.text("Окно", "Window"), usage.window)
                    section(L10n.text("За разговор", "This conversation"))
                    row(L10n.text("Вход", "Input"), usage.input)
                    row(cachedLabel(usage), usage.cached, indented: true)
                    row(L10n.text("Выход", "Output"), usage.output)
                    if let ttl = usage.cacheTTL, let state = usage.cacheState() {
                        section(L10n.text("Кэш промпта", "Prompt cache"))
                        GridRow {
                            Text(L10n.text("Осталось", "Left")).foregroundStyle(.secondary)
                            Text(Self.cacheRemaining(state, ttl: ttl)).monospacedDigit().gridColumnAlignment(.trailing)
                                .foregroundStyle(state.needsAttention ? DeskPalette.attention : .primary)
                        }
                    }
                }
                Text(L10n.text("Обновлено в \(Self.time(usage.measuredAt))", "Updated at \(Self.time(usage.measuredAt))"))
                    .font(.ui(.caption)).foregroundStyle(.secondary)
                if let onCompact {
                    Button(action: onCompact) {
                        Label(L10n.text("Сжать контекст", "Compact context"), systemImage: "arrow.down.right.and.arrow.up.left")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(DeskButtonStyle(kind: ContextRing.shouldSuggestCompact(usage) ? .wash : .secondary, compact: true))
                    .pointingHandCursor()
                }
            } else { Text(L10n.text("Показатели появятся после ответа \(agentName).", "Metrics will appear after \(agentName) responds.")) }
            Text(L10n.text("Процент — оценка, а не порог сжатия. Кэш входит во вход. Это не расход лимита подписки.", "The percentage is an estimate, not the compaction threshold. Cached tokens are part of input. This is not subscription usage."))
                .font(.ui(.caption)).foregroundStyle(.tertiary)
        }
    }

    private func cachedLabel(_ usage: UsageSnapshot) -> String {
        let label = L10n.text("из кэша", "cached")
        guard let input = usage.input, let cached = usage.cached, input > 0 else { return label }
        let share = (Double(cached) / Double(input)).formatted(.percent.precision(.fractionLength(0)).locale(L10n.locale))
        return "\(label) · \(share)"
    }

    private func row(_ label: String, _ value: Int?, indented: Bool = false) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).padding(.leading, indented ? 12 : 0)
            Text(value.map(Self.tokens) ?? "—").monospacedDigit().gridColumnAlignment(.trailing)
        }
    }

    private func section(_ title: String) -> some View {
        GridRow {
            Text(title.uppercased()).font(.ui(.caption).weight(.semibold)).foregroundStyle(.tertiary)
                .padding(.top, 8).gridCellColumns(2)
        }
    }
}

struct MessageText: View {
    let text: String
    var body: some View {
        let blocks = text.components(separatedBy: "```")
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                if index % 2 == 1 {
                    ScrollView(.horizontal) { Text(block).font(.ui(.callout, design: .monospaced)).textSelection(.enabled).padding(12) }
                        .background(DeskPalette.subtle, in: RoundedRectangle(cornerRadius: 8))
                } else {
                    Text((try? AttributedString(markdown: block, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(block))
                        .textSelection(.enabled).lineSpacing(4)
                }
            }
        }.environment(\.openURL, OpenURLAction { url in
            guard ["https", "http"].contains(url.scheme?.lowercased() ?? "") else { return .discarded }
            return .systemAction
        })
    }
}

struct EmptyState: View {
    var icon: String; var title: String; var text: String
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.ui(size: 32, weight: .light)).foregroundStyle(.secondary)
            Text(title).font(.ui(.title2).weight(.medium))
            Text(text).font(.ui(.callout)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
