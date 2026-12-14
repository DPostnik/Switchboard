import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// One chat: the scrolling transcript, with `MobileChatDock` (notices, approvals, composer) pinned below.
struct MobileChatView: View {
    @ObservedObject var model: MobileModel
    let deviceID: String
    let chatID: String
    @FocusState private var writing: Bool
    @State private var transfer: RemoteTransferState?
    @State private var following = true
    @State private var atBottom = true
    @State private var jumpRequest = 0
    @State private var showingChatSettings = false
    @State private var openedFile: OpenedFile?
    /// Height of the whole chat screen above the keyboard; bounds the cards pinned in the dock.
    @State private var screenHeight: CGFloat = 700
    @State private var dropTargeted = false
    /// Messages on screen; "Show earlier messages" adds a page from the chat's full messages.
    @State private var shown = MobileChatView.page
    private static let page = 20
    @StateObject private var scrollController = TranscriptScrollController()
    @Environment(\.mobilePalette) private var palette
    private let themeStore = MobileThemeStore.shared
    private var draftKey: String { deviceID + ":" + chatID }

    var body: some View {
        let pinnedScheme: ColorScheme? = themeStore.preference.fixedTheme.map { $0.isDark ? .dark : .light }
        if let device = model.devices.first(where: { $0.id == deviceID }), let chat = device.snapshot.chats.first(where: { $0.id == chatID }) {
            let project = device.snapshot.projects.first { $0.id == chat.project }
            VStack(spacing: 0) {
                if !(model.connectionState == .connected && model.onlineMacs.contains(device.id.lowercased())) {
                    VStack(alignment: .leading, spacing: 0) {
                        ConnectionStatus(model: model, device: device)
                        MacUnreachableNotice(model: model, device: device)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(palette.surface)
                    .overlay(alignment: .bottom) { Divider().overlay(palette.border) }
                }
                if project?.attachmentVersion == 1, let transfer {
                    transferBanner(transfer)
                }
                transcript(device: device, chat: chat, project: project)
            }
            .task(id: deviceID + chatID + String(project?.attachmentVersion ?? 0)) {
                transfer = nil
                guard project?.attachmentVersion == 1, let api = model.api else { return }
                while !Task.isCancelled {
                    if let rows = try? await api.uploadStates(device: deviceID, chat: chatID) { transfer = rows.first }
                    do { try await Task.sleep(for: .seconds(10)) } catch { return }
                }
            }
            .onAppear { model.setOpenPushChat(MobileChatKey(device: deviceID, chat: chatID)) }
            // Also when the Mac starts to publish this chat's full text while it is open.
            .task(id: chat.webMessages != nil) { model.openFull(MobileChatKey(device: deviceID, chat: chatID)) }
            .onDisappear {
                model.closeFull(MobileChatKey(device: deviceID, chat: chatID))
                if model.openPushChat == MobileChatKey(device: deviceID, chat: chatID) { model.setOpenPushChat(nil) }
            }
            .background(palette.canvas.ignoresSafeArea())
            .toolbarBackground(palette.canvas, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                MobileChatDock(model: model, device: device, chat: chat, project: project, writing: $writing,
                               cardLimit: max(150, screenHeight * 0.36),
                               openSettings: { showingChatSettings = true }, sent: { jumpRequest += 1 })
            }
            // An image dragged anywhere onto the chat (the screenshot thumbnail from the screen corner) joins the draft's
            // photos. The message field's own text view takes only text, so the whole screen is the target.
            .onDrop(of: [.image], isTargeted: $dropTargeted) { providers in
                guard chat.supportsPhotos == true, chat.readOnly != true else { return false }
                model.photoDrops[draftKey, default: []].append(contentsOf: providers)
                return true
            }
            .overlay {
                if dropTargeted && chat.supportsPhotos == true && chat.readOnly != true {
                    RoundedRectangle(cornerRadius: 16, style: .continuous).fill(palette.accentWash)
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(palette.accentDeep, style: StrokeStyle(lineWidth: 2, dash: [8, 6])))
                        .overlay(Label(L10n.text("Отпусти, чтобы добавить фото", "Drop to add the photo"), systemImage: "photo.badge.plus")
                            .font(.headline).foregroundStyle(palette.accentDeep))
                        .padding(8).allowsHitTesting(false)
                }
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { screenHeight = $0 }
            .navigationTitle(chat.title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text(chat.title)
                            .font(.headline)
                            .foregroundStyle(palette.ink)
                            .lineLimit(1)
                        let agentTitle = chat.agentTitle(in: project)
                        let provider = chat.providerKind(in: project)
                        if project?.name != nil || agentTitle != nil {
                            HStack(spacing: 4) {
                                if let projectName = project?.name {
                                    Text(projectName).lineLimit(1)
                                }
                                if project?.name != nil && agentTitle != nil {
                                    Text("·")
                                }
                                if let provider {
                                    MobileProviderIcon(provider: provider, size: 10, tinted: true)
                                }
                                if let agentTitle {
                                    Text(agentTitle).lineLimit(1)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(palette.muted)
                        }
                    }.accessibilityElement(children: .combine).accessibilityAddTraits(.isHeader)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    if writing {
                        Button { writing = false } label: { Image(systemName: "keyboard.chevron.compact.down") }
                            .accessibilityLabel(L10n.text("Скрыть клавиатуру", "Hide keyboard"))
                    }
                }
            }
            .sheet(isPresented: $showingChatSettings) {
                if let settings = chat.settings {
                    MobileChatSettingsView(model: model, deviceID: deviceID, chatID: chatID, expected: settings, options: settings.options,
                                           granted: project?.settings?.addOns?.map(\.id))
                        .environment(\.mobilePalette, palette)
                        .tint(palette.accent)
                        .preferredColorScheme(pinnedScheme)
                }
            }
            .sheet(item: $openedFile) { file in
                MobileFileView(model: model, device: device, chat: chat, path: file.path)
                    .environment(\.mobilePalette, palette)
                    .tint(palette.accent)
                    .preferredColorScheme(pinnedScheme)
            }
            #if targetEnvironment(simulator)
            .onAppear {
                // Visual checks: `-preview-file docs/plan.md` opens the viewer with synthetic content;
                // `-preview-chat-settings` opens Chat settings.
                let arguments = ProcessInfo.processInfo.arguments
                if let index = arguments.firstIndex(of: "-preview-file"), index + 1 < arguments.count { openedFile = OpenedFile(path: arguments[index + 1]) }
                if arguments.contains("-preview-chat-settings") { showingChatSettings = true }
            }
            #endif
        } else if let command = model.commands.first(where: { $0.device == deviceID && $0.chat == chatID && $0.createsChat })
                    ?? model.receipt(MobileChatKey(device: deviceID, chat: chatID)).flatMap({ $0.createsChat ? $0 : nil }) {
            MobileNewChatPending(model: model, command: command)
        } else {
            ContentUnavailableView(L10n.text("Чат недоступен", "Chat unavailable"), systemImage: "bubble.left",
                description: Text(L10n.text("Проверь выбранные проекты на Mac.", "Check the selected projects on your Mac.")))
                .background(palette.canvas)
        }
    }

    @ViewBuilder private func transferBanner(_ transfer: RemoteTransferState) -> some View {
        let info: (text: String, icon: String, isError: Bool)? =
            transfer.state == "failed" ? (L10n.text("Передача не удалась.", "Transfer failed."), "exclamationmark.triangle", true)
            : (transfer.state != "received" && transfer.expired) ? (L10n.text("Срок загрузки истёк.", "Upload expired."), "clock.badge.exclamationmark", true)
            : transfer.state == "ready" ? (L10n.text("Файл сохранён на сервере. Можно закрыть приложение.", "File stored on the server. You can close the app."), "checkmark.icloud", false)
            : nil
        if let info {
            Label(info.text, systemImage: info.icon)
                .font(.footnote)
                .foregroundStyle(info.isError ? palette.problemInk : palette.inkSoft)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 16).padding(.vertical, 8)
                .background(info.isError ? palette.problemWash : palette.subtle)
                .overlay(alignment: .bottom) { Divider().overlay(palette.border) }
        }
    }

    private func transcript(device: RemoteDevice, chat snapshot: RemoteChat, project: RemoteProject?) -> some View {
        let all = snapshot.transcript(full: model.fullMessages[MobileChatKey(device: deviceID, chat: chatID)])
        let chat = { var value = snapshot; value.messages = Array(all.suffix(shown)); return value }()
        let lastCommand = model.commands.first { $0.chat == chatID && $0.device == deviceID && $0.kind != "file" }
        let draft = Binding(get: { model.drafts[draftKey] ?? "" }, set: { model.drafts[draftKey] = $0 })
        return GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        if all.count > shown {
                            Button {
                                let first = chat.messages.first?.id
                                following = false; shown += Self.page
                                // The added messages push the content down: stay at the message that was first.
                                DispatchQueue.main.async { if let first { proxy.scrollTo(first, anchor: .top) } }
                            } label: {
                                Text(L10n.text("Показать более ранние сообщения", "Show earlier messages"))
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(palette.accentDeep)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(palette.subtle, in: Capsule())
                                    .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
                            }
                            .buttonStyle(.plain)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 10)
                            .accessibilityIdentifier("show-earlier")
                        } else {
                            Text(L10n.text("Последние сообщения · полная история на Mac", "Recent messages · full history on Mac"))
                                .font(.caption).foregroundStyle(palette.muted.opacity(0.85)).frame(maxWidth: .infinity).padding(.top, 10)
                        }
                        if chat.messages.isEmpty {
                            ContentUnavailableView(L10n.text("Пока нет сообщений", "No messages yet"), systemImage: "bubble.left.and.bubble.right",
                                description: Text(L10n.text("Напиши первое сообщение — агент ответит здесь.", "Write the first message; the agent answers here.")))
                                .padding(.top, 40)
                        }
                        let lastUser = chat.messages.last { $0.role == "user" }?.id
                        let answerEnds = chat.answerEnds
                        ForEach(chat.messages) { message in
                            MessageBubble(message: message, showsActions: answerEnds.contains(message.id),
                                          openFile: project?.canReadFiles == true ? { openedFile = OpenedFile(path: $0) } : nil)
                                .id(message.id)
                                .environment(\.quoteSelection, QuoteSelectionAction { selection in
                                    draft.wrappedValue = QuoteSelectionAction.appending(selection, to: draft.wrappedValue)
                                    writing = true
                                })
                            ForEach(message.images ?? []) { image in
                                MobileOriginalSlide(image: image) {
                                    guard let api = model.api else { throw RemoteFailure.signedOut }
                                    let id = try await model.requestFile(device: device, chat: chat, path: "original:" + image.id)
                                    return try await api.downloadOriginal(command: id, device: device.id, project: chat.project, chat: chat.id, image: image.id)
                                }
                            }
                            if message.id == lastUser, let status = sendStatus(lastCommand, chat: chat) {
                                Text(status).font(.caption).foregroundStyle(palette.muted)
                                    .frame(maxWidth: .infinity, alignment: .trailing).padding(.top, -14)
                                    .accessibilityIdentifier("send-status")
                            }
                        }
                        ForEach(chat.audioJobs ?? []) { job in
                            HStack(spacing: 6) {
                                Image(systemName: "waveform").imageScale(.small).foregroundStyle(palette.accentDeep)
                                Text(job.label + " · " + (job.path ?? String(job.id.prefix(12))))
                                    .font(.caption)
                                    .foregroundStyle(palette.inkSoft)
                                    .textSelection(.enabled)
                            }
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(palette.subtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                        }
                        if lastUser == nil, let status = sendStatus(lastCommand, chat: chat) {
                            Text(status).font(.caption).foregroundStyle(palette.muted).frame(maxWidth: .infinity, alignment: .trailing)
                                .accessibilityIdentifier("send-status")
                        }
                        // Queued messages waiting for the Mac are listed above the composer; their outcome shows here.
                        if let command = lastCommand, !["send", "create"].contains(command.kind), command.approval == nil,
                           !(["queue", "interrupt"].contains(command.kind) && ["pending", "claimed"].contains(command.status)) {
                            Text(command.kind == "configure" && command.status == "submitted" ? L10n.text("Настройки сохранены", "Settings saved") : MobileText.command(command.status, kind: command.kind))
                                .font(.caption).foregroundStyle(palette.muted).frame(maxWidth: .infinity, alignment: .trailing)
                                .accessibilityIdentifier("command-status")
                        }
                        Color.clear.frame(height: 1).id("tail")
                            .background(GeometryReader { geometry in
                                Color.clear.preference(key: TranscriptBottomKey.self, value: geometry.frame(in: .named("transcript")).maxY)
                            })
                    }.padding(.horizontal, 16).padding(.bottom, 12)
                        .frame(width: viewport.size.width)
                        .background(TranscriptScrollProbe(controller: scrollController))
                        .background(GeometryReader { geometry in
                            Color.clear.preference(key: TranscriptHeightKey.self, value: geometry.size.height)
                        })
                }
                .coordinateSpace(name: "transcript")
                .accessibilityIdentifier("conversation-scroll")
                .defaultScrollAnchor(.bottom)
                .scrollDismissesKeyboard(.interactively)
                .simultaneousGesture(DragGesture().onChanged { _ in following = false })
                .onPreferenceChange(TranscriptBottomKey.self) { bottom in
                    atBottom = bottom <= viewport.size.height + 24 && bottom >= 0
                    if atBottom { following = true }
                }
                .onPreferenceChange(TranscriptHeightKey.self) { _ in
                    if following { proxy.scrollTo("tail", anchor: .bottom) }
                }
                .onChange(of: viewport.size.height) { _, _ in
                    if following { proxy.scrollTo("tail", anchor: .bottom) }
                }
                .onChange(of: jumpRequest) { _, _ in
                    following = true
                    proxy.scrollTo("tail", anchor: .bottom)
                }
                .overlay(alignment: .bottomTrailing) {
                    if !atBottom {
                        Button {
                            following = true
                            if !scrollController.jumpToBottom() { proxy.scrollTo("tail", anchor: .bottom) }
                        } label: {
                            Image(systemName: "arrow.down")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.ink)
                                .frame(width: 42, height: 42)
                                .background(palette.surface, in: Circle())
                                .overlay(Circle().strokeBorder(palette.borderStrong, lineWidth: 1))
                                .shadow(color: palette.shadow, radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                        .padding(16).accessibilityLabel(L10n.text("К последнему сообщению", "Jump to latest message"))
                        .accessibilityIdentifier("jump-to-latest")
                    }
                }
            }
        }
    }

    /// Status of the last message sent from the phone, shown under it until the agent takes over.
    private func sendStatus(_ command: RemoteCommand?, chat: RemoteChat) -> String? {
        guard let command, ["send", "create"].contains(command.kind) else { return nil }
        if command.status == "submitted" && (chat.running || chat.messages.last?.role != "user") { return nil }
        return MobileText.command(command.status)
    }
}

/// A chat created from the phone that the Mac has not published yet.
struct MobileNewChatPending: View {
    @ObservedObject var model: MobileModel
    let command: RemoteCommand
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        let receipt = model.receipt(MobileChatKey(command))
        ScrollView {
            VStack(spacing: 14) {
                if receipt == nil && ["pending", "claimed", "submitted"].contains(command.status) { ProgressView().tint(palette.accentDeep) }
                else { Image(systemName: "bubble.left.and.text.bubble.right").font(.largeTitle).foregroundStyle(palette.muted).accessibilityHidden(true) }
                Text(L10n.text("Новый чат", "New chat")).font(.title2.weight(.semibold)).foregroundStyle(palette.ink)
                Text(receipt == nil ? MobileText.command(command.status) : L10n.text("Доставка не подтверждена", "Delivery unconfirmed"))
                    .foregroundStyle(palette.muted).accessibilityIdentifier("new-chat-status")
                if !command.text.isEmpty {
                    Text(command.text).font(.callout).foregroundStyle(palette.ink).padding(14).frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.outgoingBubble, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(palette.bubbleBorder, lineWidth: 1))
                }
                if receipt.map({ !model.isUndelivered($0) }) ?? true {
                    Text(L10n.text("Чат откроется после обновления с Mac. Команда не отправляется повторно.", "The chat opens when your Mac publishes it. The command is not sent again."))
                        .font(.footnote).foregroundStyle(palette.muted).multilineTextAlignment(.center)
                }
                MobileDeliveryNotice(model: model, key: MobileChatKey(command), receipt: receipt)
            }
            .padding(24).frame(maxWidth: .infinity)
        }
        .background(palette.canvas)
        .navigationTitle(L10n.text("Новый чат", "New chat")).navigationBarTitleDisplayMode(.inline)
    }
}

private struct TranscriptScrollProbe: UIViewRepresentable {
    let controller: TranscriptScrollController
    func makeUIView(context: Context) -> Probe {
        let view = Probe(); view.controller = controller; view.isUserInteractionEnabled = false
        return view
    }
    func updateUIView(_ view: Probe, context: Context) { view.attach() }
    final class Probe: UIView {
        weak var controller: TranscriptScrollController?
        override func didMoveToWindow() { super.didMoveToWindow(); attach() }
        override func layoutSubviews() { super.layoutSubviews(); attach() }
        func attach() {
            var ancestor = superview
            while let view = ancestor {
                if let scroll = view as? UIScrollView { controller?.scrollView = scroll; return }
                ancestor = view.superview
            }
        }
    }
}

private struct TranscriptBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
private struct TranscriptHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct OpenedFile: Identifiable {
    let id = UUID()
    let path: String
}

struct MessageBubble: View {
    let message: RemoteMessage
    /// Copy, Share and Links under the message: only the end of the agent's reply, not its progress notes.
    var showsActions = true
    /// Set when the Mac can send project files; otherwise path chips copy the path.
    var openFile: ((String) -> Void)?
    @State private var copiedPath = false
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        if message.role == "user" {
            // The user's words stay literal, like on the Mac.
            HStack(alignment: .top) {
                Spacer(minLength: 48)
                VStack(alignment: .trailing, spacing: 5) {
                    // Long press selects a fragment; the selection menu copies, shares or quotes it.
                    SelectableText(text: MarkdownInline.uiKit(plain: message.text, color: palette.uiInk),
                                   detectsLinks: true, hugsText: true, linkColor: palette.uiAccentDeep)
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(palette.outgoingBubble, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(palette.bubbleBorder, lineWidth: 1))
                        .accessibilityIdentifier("message-text-" + message.id)
                    CopyControl(title: L10n.text("Копировать", "Copy"), text: message.text,
                                identifier: "copy-message-" + message.id)
                        .foregroundStyle(palette.muted)
                }
            }.accessibilityElement(children: .contain).accessibilityIdentifier("message-" + message.id)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                MarkdownMessageView(text: message.text, identifier: "message-text-" + message.id)
                if message.truncated == true {
                    Label(L10n.text("Сокращено · полный текст на Mac", "Shortened · full text on Mac"), systemImage: "scissors")
                        .font(.caption).foregroundStyle(palette.muted).accessibilityIdentifier("message-truncated-" + message.id)
                }
                if showsActions { HStack(spacing: 18) {
                    CopyControl(title: L10n.text("Копировать ответ", "Copy answer"), text: message.text, identifier: "copy-message-" + message.id)
                    ShareLink(item: message.text) { Label(L10n.text("Поделиться", "Share"), systemImage: "square.and.arrow.up").font(.caption.weight(.medium)) }
                    let links = Self.links(in: message.text)
                    if !links.isEmpty {
                        Menu { linkMenu(links) } label: { Label(L10n.text("Ссылки", "Links"), systemImage: "link").font(.caption.weight(.medium)) }
                            .accessibilityIdentifier("message-links-" + message.id)
                    }
                    if copiedPath { Text(L10n.text("Путь скопирован", "Path copied")).font(.caption) }
                }.labelStyle(.iconOnly).foregroundStyle(palette.muted).buttonStyle(.borderless).padding(.top, 2) }
                else if copiedPath { Text(L10n.text("Путь скопирован", "Path copied")).font(.caption).foregroundStyle(palette.muted) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .environment(\.openURL, OpenURLAction { url in
                // The file lives on the Mac: open it through the Mac when it can send files, otherwise copy the path.
                guard let path = MarkdownInline.copiedValue(url) ?? MarkdownInline.filePath(url) else { return .systemAction }
                if let openFile { openFile(path); return .handled }
                UIPasteboard.general.string = path
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                copiedPath = true
                Task { try? await Task.sleep(for: .seconds(1.5)); copiedPath = false }
                return .handled
            })
            .accessibilityElement(children: .contain).accessibilityIdentifier("message-" + message.id)
        }
    }
    // The answer itself has no long-press menu: long press selects text instead.
    @ViewBuilder private func linkMenu(_ links: [URL]) -> some View {
        Menu {
            ForEach(links, id: \.self) { url in
                Link(destination: url) { Label(MarkdownInline.shortened(url), systemImage: "safari") }
            }
        } label: { Label(L10n.text("Открыть ссылку", "Open link"), systemImage: "safari") }
        Menu {
            ForEach(links, id: \.self) { url in
                Button(MarkdownInline.shortened(url)) { UIPasteboard.general.url = url }
            }
        } label: { Label(L10n.text("Копировать ссылку", "Copy link"), systemImage: "link.badge.plus") }
    }
    static func links(in text: String) -> [URL] {
        guard text.contains("http"), let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var result: [URL] = []
        for match in detector.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            if let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""), !result.contains(url) { result.append(url) }
            if result.count == 8 { break }
        }
        return result
    }
}

private struct SlideDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let bytes: Data
    init(_ bytes: Data) { self.bytes = bytes }
    init(configuration: ReadConfiguration) throws { bytes = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: bytes) }
}

private struct MobileOriginalSlide: View {
    let image: RemoteMessageImage
    let download: () async throws -> Data
    @State private var document: SlideDocument?
    @State private var saving = false
    @State private var waiting = false
    @State private var failed = false
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let data = Data(base64Encoded: image.data), let photo = UIImage(data: data) {
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                    .accessibilityLabel(image.name)
            }
            if image.id.range(of: #"^[0-9a-f]{64}\.(png|jpe?g|webp)$"#, options: .regularExpression) != nil {
                HStack(spacing: 8) {
                    Button {
                        Task {
                            waiting = true; failed = false
                            defer { waiting = false }
                            do { document = SlideDocument(try await download()); saving = true }
                            catch { failed = true }
                        }
                    } label: {
                        Label(image.name, systemImage: "square.and.arrow.down")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.inkSoft)
                            .lineLimit(1)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(palette.subtle, in: Capsule())
                            .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                    .disabled(waiting)
                    if waiting { ProgressView().controlSize(.small) }
                }
                if failed {
                    Text(L10n.text("Не удалось скачать оригинал.", "Could not download the original."))
                        .font(.caption)
                        .foregroundStyle(palette.problem)
                }
            }
        }.fileExporter(isPresented: $saving, document: document, contentType: UTType(filenameExtension: (image.name as NSString).pathExtension) ?? .data,
                       defaultFilename: image.name) { _ in document = nil }
    }
}

private extension RemoteAudioJob {
    var label: String {
        switch stage {
        case "received": L10n.text("Принято на Mac", "Received on Mac")
        case "prepared": L10n.text("Подготовлено", "Prepared")
        case "request-started": L10n.text("Запрос расшифровки начат", "Transcription requested")
        case "response-saved": L10n.text("Ответ сохранён", "Response saved")
        case "markdown-written": L10n.text("Текст сохранён", "Markdown written")
        case "encrypted": L10n.text("Зашифровано", "Encrypted")
        case "committed": L10n.text("Коммит создан", "Committed")
        case "pushed": L10n.text("Отправлено в репозиторий", "Pushed")
        case "rename-started": L10n.text("Исправление даты", "Correcting date")
        default: L10n.text("Обработка", "Processing")
        }
    }
}
