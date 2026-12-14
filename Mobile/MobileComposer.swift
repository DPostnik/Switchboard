import SwiftUI
import PhotosUI
import ImageIO
import UniformTypeIdentifiers

/// The message composer of one chat, styled as a unified elevated card matching Switchboard on Mac and Web:
/// photo/attachment strip, multi-line field, and a compact bottom bar with attachment, role/model chips, mic, and send.
struct MobileComposer: View {
    @ObservedObject var model: MobileModel
    let device: RemoteDevice
    let chat: RemoteChat
    let project: RemoteProject?
    var writing: FocusState<Bool>.Binding
    let openSettings: () -> Void
    /// Called after a successful send, e.g. to follow the transcript to the bottom.
    let sent: () -> Void
    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var original: URL?
    @State private var choosingFile = false
    @State private var fileError: String?
    @State private var loadingPhotos = false
    @State private var photoError: String?
    @ScaledMetric(relativeTo: .body) private var iconDiameter: CGFloat = 32
    /// The clipboard holds an image the user has not pasted here yet (a screenshot after "Copy and Delete").
    @State private var clipboardHasImage = false
    @State private var pastedChangeCount = -1
    @Environment(\.mobilePalette) private var palette

    private var key: MobileChatKey { MobileChatKey(device: device.id, chat: chat.id) }
    private var draftKey: String { device.id + ":" + chat.id }
    private var draft: Binding<String> {
        Binding(get: { model.drafts[draftKey] ?? "" }, set: { model.drafts[draftKey] = $0 })
    }
    private var photos: [RemotePhoto] { model.photoDrafts[draftKey] ?? [] }
    private var hasContent: Bool { !draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !photos.isEmpty || original != nil }
    private var canAddPhotos: Bool {
        !loadingPhotos && photos.count < RemotePhoto.maximumCount && chat.supportsPhotos == true && chat.readOnly != true && !model.isBlocked(key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if loadingPhotos { ProgressView(L10n.text("Подготовка фото…", "Preparing photos…")).font(.caption).foregroundStyle(palette.muted) }
            if let photoError { Text(photoError).font(.caption).foregroundStyle(palette.problem) }
            if let fileError { Text(fileError).font(.caption).foregroundStyle(palette.problem) }
            if chat.readOnly == true {
                Label(RemoteChat.readOnlyNotice, systemImage: "clock.arrow.circlepath")
                    .font(.footnote).foregroundStyle(palette.muted).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 10)
                    .background(palette.subtle, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                    .accessibilityIdentifier("read-only-notice")
            } else {
                if clipboardHasImage && canAddPhotos {
                    // The system Paste button reads the clipboard without the "Allow Paste" prompt.
                    HStack(spacing: 8) {
                        Label(L10n.text("Фото в буфере обмена", "Photo on the clipboard"), systemImage: "photo.on.rectangle")
                            .font(.caption).foregroundStyle(palette.muted)
                        Spacer(minLength: 4)
                        PasteButton(supportedContentTypes: [.image]) { providers in
                            Task { @MainActor in
                                pastedChangeCount = UIPasteboard.general.changeCount; clipboardHasImage = false
                                await addPhotos(from: providers)
                            }
                        }
                        .labelStyle(.titleAndIcon).buttonBorderShape(.capsule).controlSize(.small)
                        .accessibilityIdentifier("paste-photo")
                    }
                    .padding(.horizontal, 4)
                }
                if chat.running && hasContent && chat.canQueue == true && chat.canInterrupt == true && !model.isBlocked(key) {
                    Text(L10n.text("Удерживай «В очередь», чтобы прервать и отправить.", "Hold Queue to interrupt and send."))
                        .font(.caption).foregroundStyle(palette.muted).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                        .accessibilityHidden(true)
                }
                if model.voiceKey == key, !model.voicePartial.isEmpty {
                    Text(model.voicePartial)
                        .font(.footnote)
                        .foregroundStyle(palette.inkSoft)
                        .padding(.horizontal, 4)
                }

                // Unified T3-style composer card
                VStack(alignment: .leading, spacing: 6) {
                    if !photos.isEmpty { photoStrip }
                    if let original {
                        HStack(spacing: 6) {
                            Image(systemName: "doc.fill").imageScale(.small).foregroundStyle(palette.accentDeep)
                            Text(original.lastPathComponent).font(.caption.weight(.medium)).foregroundStyle(palette.ink).lineLimit(1)
                            Button { self.original = nil } label: {
                                Image(systemName: "xmark.circle.fill").foregroundStyle(palette.muted)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("Убрать файл", "Remove file"))
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(palette.subtle, in: Capsule())
                        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
                        .padding(.horizontal, 12).padding(.top, 8)
                    }

                    TextField(L10n.text("Сообщение…", "Message…"), text: draft, axis: .vertical)
                        .lineLimit(1...6)
                        .focused(writing)
                        .foregroundStyle(palette.ink)
                        .padding(.horizontal, 14)
                        .padding(.top, photos.isEmpty && original == nil ? 12 : 4)
                        .padding(.bottom, 2)
                        .frame(minHeight: 40)
                        .accessibilityIdentifier("message-input")

                    HStack(alignment: .center, spacing: 2) {
                        PhotosPicker(selection: $photoSelection, maxSelectionCount: max(1, RemotePhoto.maximumCount - photos.count), matching: .images) {
                            Image(systemName: "plus").font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.muted)
                                .frame(width: iconDiameter, height: iconDiameter)
                                .background(palette.subtle, in: Circle())
                                .frame(minWidth: 40, minHeight: 40).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L10n.text("Добавить фото", "Add photos")).accessibilityIdentifier("add-photos")
                        .disabled(loadingPhotos || photos.count >= RemotePhoto.maximumCount || chat.supportsPhotos != true)

                        if project?.attachmentVersion == 1 {
                            Button { choosingFile = true } label: {
                                Image(systemName: "paperclip").font(.subheadline.weight(.medium))
                                    .foregroundStyle(palette.muted)
                                    .frame(width: iconDiameter, height: iconDiameter)
                                    .background(palette.subtle, in: Circle())
                                    .frame(minWidth: 38, minHeight: 40).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(L10n.text("Выбрать из Файлов", "Choose from Files"))
                            .accessibilityHint(L10n.text("Прикрепить оригинал изображения или аудиозапись", "Attach an original image or audio recording"))
                        }

                        MobileComposerChips(model: model, deviceID: device.id, chat: chat, project: project, openSettings: openSettings)

                        Spacer(minLength: 2)

                        Button {
                            Task { await model.toggleVoice(device: device, chat: chat) }
                        } label: {
                            Image(systemName: model.voiceKey == key ? "stop.fill" : "mic")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(model.voiceKey == key ? Color.white : palette.muted)
                                .frame(width: iconDiameter, height: iconDiameter)
                                .background(model.voiceKey == key ? palette.problem : Color.clear, in: Circle())
                                .frame(minWidth: 38, minHeight: 40).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(model.voiceKey == key ? L10n.text("Остановить диктовку", "Stop dictation") : L10n.text("Диктовать", "Dictate"))
                        .disabled(!model.onlineMacs.contains(key.device))

                        if model.voiceKey != key {
                            MobileComposerAction(model: model, device: device, chat: chat, canSend: model.voiceKey == nil && !loadingPhotos && hasContent, send: submit(kind:))
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(writing.wrappedValue ? palette.accentRing : palette.borderStrong, lineWidth: 1))
                .shadow(color: palette.isDark ? .clear : palette.shadow, radius: 4, y: 1)
                .disabled(model.isBlocked(key))
                .fileImporter(isPresented: $choosingFile, allowedContentTypes: ["aac", "m4a", "mp3", "jpg", "png", "webp"].compactMap { UTType(filenameExtension: $0) }) { result in
                    do { original = try result.get(); fileError = nil }
                    catch { fileError = L10n.text("Не удалось открыть файл.", "Could not open the file.") }
                }
            }
        }
        .onDisappear { if model.voiceKey == key { model.cancelVoice() } }
        .onChange(of: key) { old, _ in if model.voiceKey == old { model.cancelVoice() } }
        .task(id: photoSelection) { await preparePhotos() }
        // Images dropped on the chat screen (`MobileChatView`) are prepared here like picked photos.
        .onChange(of: model.photoDrops[draftKey]?.count ?? 0, initial: true) { _, count in
            guard count > 0, let providers = model.photoDrops.removeValue(forKey: draftKey) else { return }
            Task { await addPhotos(from: providers) }
        }
        .onAppear(perform: refreshClipboard)
        .onReceive(NotificationCenter.default.publisher(for: UIPasteboard.changedNotification)) { _ in refreshClipboard() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in refreshClipboard() }
    }

    /// `hasImages` only detects the type; it reads nothing and shows no prompt.
    private func refreshClipboard() {
        let pasteboard = UIPasteboard.general
        clipboardHasImage = pasteboard.hasImages && pasteboard.changeCount != pastedChangeCount
    }

    /// Images from a drop or the Paste button, prepared like picked photos, up to the photo limit.
    private func addPhotos(from providers: [NSItemProvider]) async {
        let images = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) }
        guard !images.isEmpty else { return }
        loadingPhotos = true; photoError = nil
        defer { loadingPhotos = false }
        do {
            var prepared: [RemotePhoto] = []
            for provider in images.prefix(max(0, RemotePhoto.maximumCount - photos.count)) {
                let data: Data = try await withCheckedThrowingContinuation { continuation in
                    _ = provider.loadDataRepresentation(for: .image) { data, error in
                        if let data { continuation.resume(returning: data) } else { continuation.resume(throwing: error ?? RemoteFailure.invalidPhoto) }
                    }
                }
                prepared.append(try Self.preparePhoto(data))
            }
            guard !prepared.isEmpty, photos.count + prepared.count <= RemotePhoto.maximumCount else { throw RemoteFailure.invalidPhoto }
            model.photoDrafts[draftKey, default: []].append(contentsOf: prepared)
        } catch { photoError = error.localizedDescription }
    }

    private var photoStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(photos) { photo in
                    if let image = UIImage(data: photo.data) {
                        Image(uiImage: image).resizable().scaledToFill().frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
                            .overlay(alignment: .topTrailing) {
                                Button { model.photoDrafts[draftKey]?.removeAll { $0.id == photo.id } } label: {
                                    Image(systemName: "xmark.circle.fill").symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.75))
                                }
                                .padding(2)
                                .accessibilityLabel(L10n.text("Удалить фото", "Remove photo"))
                            }
                            .accessibilityElement(children: .contain)
                            .accessibilityLabel(L10n.text("Фото", "Photo"))
                    }
                }
            }.padding(.horizontal, 12).padding(.top, 10)
        }
        .scrollIndicators(.hidden)
        .frame(height: 68)
        .disabled(model.isBlocked(key) || loadingPhotos)
    }

    /// `send`, or for a working chat `queue` / `interrupt`; the draft clears only after the command is stored.
    private func submit(kind: String) {
        let text = draft.wrappedValue
        let attachment = project?.attachmentVersion == 1 ? original : nil
        let submittedPhotos = photos
        Task {
            if await model.send(device: device, chat: chat, kind: kind, text: text, photos: submittedPhotos, original: attachment) {
                original = nil
                if draft.wrappedValue == text { draft.wrappedValue = ""; writing.wrappedValue = false }
                model.photoDrafts[draftKey]?.removeAll { photo in submittedPhotos.contains { $0.id == photo.id } }
                sent()
            }
        }
    }

    private func preparePhotos() async {
        guard !photoSelection.isEmpty else { return }
        loadingPhotos = true; photoError = nil
        defer { loadingPhotos = false }
        do {
            var prepared: [RemotePhoto] = []
            for item in photoSelection {
                guard let data = try await item.loadTransferable(type: Data.self) else { throw RemoteFailure.invalidPhoto }
                try Task.checkCancellation()
                prepared.append(try Self.preparePhoto(data))
            }
            try Task.checkCancellation()
            guard photos.count + prepared.count <= RemotePhoto.maximumCount else { throw RemoteFailure.invalidPhoto }
            model.photoDrafts[draftKey, default: []].append(contentsOf: prepared)
            photoSelection = []
        } catch is CancellationError { }
        catch { photoError = error.localizedDescription; photoSelection = [] }
    }

    static func preparePhoto(_ data: Data) throws -> RemotePhoto {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 2048
              ] as CFDictionary) else { throw RemoteFailure.invalidPhoto }
        let image = UIImage(cgImage: thumbnail)
        for quality in [0.85, 0.65, 0.45, 0.25] {
            if let jpeg = image.jpegData(compressionQuality: quality), jpeg.count <= RemotePhoto.maximumBytes {
                let photo = RemotePhoto(data: jpeg); try photo.validate(); return photo
            }
        }
        throw RemoteFailure.invalidPhoto
    }
}

/// Per-chat choices inside the composer bar. Each chip opens Chat settings.
struct MobileComposerChips: View {
    @ObservedObject var model: MobileModel
    let deviceID: String
    let chat: RemoteChat
    let project: RemoteProject?
    let openSettings: () -> Void

    var body: some View {
        if let settings = chat.settings {
            let access = settings.options.access ?? settings.projectAccess
            let modelName = project?.models?.first { $0.id == settings.options.model }?.name ?? settings.options.model
            let provider = chat.providerKind(in: project)
            ScrollView(.horizontal) {
                HStack(spacing: 6) {
                    if let roles = settings.roles, !roles.isEmpty {
                        // As on the desktop: the role's name, then one symbol per add-on that is on.
                        let roleID = settings.options.role ?? settings.projectRole
                        let name = roles.first { $0.id == roleID }?.name ?? L10n.text("Роль", "Role")
                        let addOns = (settings.addOns ?? []).filter { (settings.options.addOns ?? []).contains($0.id) }
                        Button(action: openSettings) {
                            ComposerChip(icon: access == .fullAccess ? "lock.open" : "lock", text: name, badges: addOns.map { $0.symbol ?? "puzzlepiece.extension" })
                        }
                        .accessibilityLabel(([L10n.text("Роль: ", "Role: ") + name] + addOns.map(\.name)).joined(separator: ", "))
                        .accessibilityIdentifier("chat-role-chip")
                    } else {
                        Button(action: openSettings) {
                            ComposerChip(icon: access == .fullAccess ? "lock.open" : "lock", text: access.title)
                        }.accessibilityLabel(L10n.text("Доступ: ", "Access: ") + access.title).accessibilityIdentifier("chat-access-chip")
                    }
                    Button(action: openSettings) {
                        ComposerChip(icon: "cpu", provider: provider, text: modelName.isEmpty ? L10n.text("Модель", "Model") : modelName)
                    }.accessibilityLabel(L10n.text("Настройки чата", "Chat settings") + ": " + modelName).accessibilityIdentifier("chat-settings")
                    if model.pendingSettings(device: deviceID, chat: chat.id) {
                        ProgressView().controlSize(.mini)
                            .accessibilityLabel(L10n.text("Настройки ожидают Mac", "Settings waiting for Mac"))
                    }
                }
                .buttonStyle(.plain)
            }
            .scrollIndicators(.hidden)
        }
    }
}

struct ComposerChip: View {
    let icon: String
    var provider: MobileProviderKind? = nil
    let text: String
    /// Small symbols after the text, such as the role's add-ons.
    var badges: [String] = []
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        HStack(spacing: 4) {
            if let provider {
                MobileProviderIcon(provider: provider, size: 11, tinted: true)
            } else {
                Image(systemName: icon).imageScale(.small).accessibilityHidden(true)
            }
            Text(text)
            ForEach(badges, id: \.self) { Image(systemName: $0).imageScale(.small).accessibilityHidden(true) }
        }
        .font(.caption.weight(.medium)).lineLimit(1)
        .padding(.horizontal, 9).padding(.vertical, 5)
        .background(palette.subtle, in: Capsule())
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 0.75))
        .foregroundStyle(palette.inkSoft)
        .contentShape(Capsule())
    }
}

/// The trailing control: Send when idle. While the agent works: Stop for an empty draft; with a draft, Queue
/// (tap) and Interrupt and send and Stop (long press), each only when the Mac offers it for this chat.
struct MobileComposerAction: View {
    @ObservedObject var model: MobileModel
    let device: RemoteDevice
    let chat: RemoteChat
    let canSend: Bool
    let send: (String) -> Void
    @ScaledMetric(relativeTo: .body) private var size: CGFloat = 32
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        let key = MobileChatKey(device: device.id, chat: chat.id)
        let enabled = canSend && !model.pendingSettings(device: device.id, chat: chat.id)
        Group {
            if model.isSending(key) {
                ProgressView().tint(palette.accentDeep).frame(width: size, height: size)
            } else if chat.running && enabled && chat.canQueue == true {
                Menu { busyActions } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "text.line.last.and.arrowtriangle.forward").imageScale(.small)
                        Text(L10n.text("В очередь", "Queue")).lineLimit(1)
                    }
                    .font(.caption.weight(.semibold)).foregroundStyle(palette.primaryActionForeground)
                    .padding(.horizontal, 11).frame(minHeight: size)
                    .background(palette.primaryAction, in: Capsule())
                } primaryAction: { send("queue") }
                .accessibilityLabel(L10n.text("Добавить в очередь", "Add to queue"))
                .accessibilityHint(chat.canInterrupt == true ? L10n.text("Удерживай, чтобы прервать и отправить или остановить агента", "Hold to interrupt and send or to stop the agent") : "")
                .accessibilityIdentifier("queue-message")
            } else if chat.running && enabled && chat.canInterrupt == true {
                Menu { busyActions } label: {
                    Image(systemName: "bolt.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.white)
                        .frame(width: size, height: size)
                        .background(palette.attention, in: Circle())
                }
                .accessibilityLabel(L10n.text("Действия с работающим чатом", "Working chat actions")).accessibilityIdentifier("busy-actions")
            } else if chat.running {
                Button { Task { _ = await model.send(device: device, chat: chat, kind: "stop") } } label: {
                    Image(systemName: "stop.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(Color.white)
                        .frame(width: size, height: size)
                        .background(palette.problem, in: Circle())
                }
                .accessibilityLabel(L10n.text("Остановить", "Stop")).accessibilityIdentifier("stop-agent")
            } else {
                Button { send("send") } label: {
                    Image(systemName: "arrow.up")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(enabled ? palette.primaryActionForeground : palette.muted)
                        .frame(width: size, height: size)
                        .background(enabled ? palette.primaryAction : palette.subtle, in: Circle())
                }
                .disabled(!enabled)
                .accessibilityLabel(L10n.text("Отправить", "Send")).accessibilityIdentifier("send-message")
            }
        }
        .buttonStyle(.plain)
        .frame(minWidth: 40, minHeight: 40)
    }
    @ViewBuilder private var busyActions: some View {
        if chat.canInterrupt == true {
            Button { send("interrupt") } label: {
                Label(L10n.text("Прервать и отправить", "Interrupt and send"), systemImage: "bolt.fill")
            }.accessibilityIdentifier("interrupt-and-send")
        }
        if chat.canQueue == true {
            Button { send("queue") } label: {
                Label(L10n.text("Добавить в очередь", "Add to queue"), systemImage: "text.line.last.and.arrowtriangle.forward")
            }
        }
        Divider()
        Button(role: .destructive) { Task { _ = await model.send(device: device, chat: chat, kind: "stop") } } label: {
            Label(L10n.text("Остановить агента", "Stop the agent"), systemImage: "stop.circle")
        }.accessibilityIdentifier("stop-agent-menu")
    }
}

struct MobileOriginalPicker: View {
    @Binding var file: URL?
    @State private var choosing = false
    @State private var error: String?
    @Environment(\.mobilePalette) private var palette
    var body: some View {
        VStack(alignment: .leading) {
            Button { choosing = true } label: {
                Label(L10n.text("Выбрать из Файлов", "Choose from Files"), systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .accessibilityHint(L10n.text("Прикрепить оригинал изображения или аудиозапись", "Attach an original image or audio recording"))
            if let file {
                Button { self.file = nil } label: { Label(file.lastPathComponent, systemImage: "xmark.circle") }
            }
            if let error { Text(error).font(.caption).foregroundStyle(palette.problem) }
        }.fileImporter(isPresented: $choosing, allowedContentTypes: ["aac","m4a","mp3","jpg","png","webp"].compactMap { UTType(filenameExtension: $0) }) { result in
            do { file = try result.get(); error = nil }
            catch { self.error = L10n.text("Не удалось открыть файл.", "Could not open the file.") }
        }
    }
}
