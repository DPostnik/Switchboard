import AgentContract
import AppKit
import AppCore
import AppTranscript
import SwiftUI

/// What a key does in the viewer. Key codes, not characters: the shortcuts work in every keyboard layout.
enum ImageViewerCommand: Equatable {
    case close, step(Int), first, last, zoomIn, zoomOut, fit, actualSize, pan(CGFloat, CGFloat), copyImage, copyPath, reveal, open

    static func from(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> ImageViewerCommand? {
        let flags = modifiers.intersection([.command, .control, .option, .shift])
        switch (keyCode, flags) {
        case (53, []), (49, []), (13, .command): return .close // Esc, Space, ⌘W
        case (123, []), (126, []), (116, []): return .step(-1) // ← ↑ Page Up
        case (124, []), (125, []), (121, []): return .step(1) // → ↓ Page Down
        case (115, []), (123, .command): return .first // Home, ⌘←
        case (119, []), (124, .command): return .last // End, ⌘→
        case (24, []), (24, .shift), (24, .command), (24, [.command, .shift]), (69, []), (69, .command): return .zoomIn // + and =
        case (27, []), (27, .command), (78, []), (78, .command): return .zoomOut
        case (29, []), (29, .command), (82, []), (82, .command): return .fit // 0
        case (18, []), (83, []): return .actualSize // 1
        case (123, .shift): return .pan(-1, 0)
        case (124, .shift): return .pan(1, 0)
        case (126, .shift): return .pan(0, -1)
        case (125, .shift): return .pan(0, 1)
        case (8, .command): return .copyImage // ⌘C
        case (8, [.command, .option]): return .copyPath
        case (15, .command): return .reveal // ⌘R
        case (31, .command): return .open // ⌘O
        default: return nil
        }
    }
}

/// Images open in a viewer over the window instead of the side preview: fitted to the window, zoomed with a pinch,
/// a double-click or the keyboard, dragged with the mouse while zoomed. The arrows and the filmstrip step through the gallery.
@MainActor final class ImageViewerState: ObservableObject {
    static let shared = ImageViewerState()
    @Published private(set) var images: [URL] = []
    @Published private(set) var index = 0
    /// Percent of the actual size: at 100 one image pixel takes one screen pixel.
    @Published private(set) var zoom = 100
    @Published private(set) var fitted = true
    @Published private(set) var copied: ImageViewerCommand?
    fileprivate weak var zoomView: ImageZoomView?
    /// Had the keyboard before the viewer took it.
    private weak var returnFocus: NSView?
    private var copiedReset: Task<Void, Never>?
    var current: URL? { images.indices.contains(index) ? images[index] : nil }

    /// Shows `url`; `gallery` lets the arrows step through the others.
    func show(_ url: URL, gallery: [URL] = []) {
        var list = gallery.map(\.standardizedFileURL)
        let target = url.standardizedFileURL
        if !list.contains(target) { list = [target] }
        if current == nil { returnFocus = NSApp?.keyWindow?.firstResponder as? NSView }
        images = list
        index = list.firstIndex(of: target) ?? 0
        installKeys()
    }
    func step(_ delta: Int) {
        guard images.count > 1 else { return }
        index = (index + delta + images.count) % images.count
    }
    func select(_ position: Int) { if images.indices.contains(position) { index = position } }
    func close() {
        images = []; index = 0; copied = nil
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let returnFocus, let window = returnFocus.window { window.makeFirstResponder(returnFocus) }
        returnFocus = nil
    }

    func perform(_ command: ImageViewerCommand) {
        guard let url = current else { return }
        switch command {
        case .close: close()
        case .step(let delta): step(delta)
        case .first: select(0)
        case .last: select(images.count - 1)
        case .zoomIn: zoomView?.zoom(by: 1.25)
        case .zoomOut: zoomView?.zoom(by: 0.8)
        case .fit: zoomView?.fit()
        case .actualSize: zoomView?.showActualSize()
        case .pan(let x, let y): zoomView?.pan(x: x, y: y)
        case .copyImage: if TranscriptImagePaths.copyImage(url, to: .general) { confirmCopy(command) } else { NSSound.beep() }
        case .copyPath:
            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(url.path, forType: .string)
            confirmCopy(command)
        case .reveal: NSWorkspace.shared.activateFileViewerSelecting([url])
        case .open: NSWorkspace.shared.open(url)
        }
    }

    private func confirmCopy(_ command: ImageViewerCommand) {
        copied = command
        copiedReset?.cancel()
        copiedReset = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            self?.copied = nil
        }
    }

    fileprivate func zoomChanged(percent: Int, fitted: Bool) {
        if zoom != percent { zoom = percent }
        if self.fitted != fitted { self.fitted = fitted }
    }

    /// The keys reach the viewer wherever keyboard focus is (the composer or the transcript keep it when an image opens
    /// from them); the text under the viewer gets none of them.
    private var keyMonitor: Any?
    private func installKeys() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let key = event.keyCode, flags = event.modifierFlags, window = event.window.map(ObjectIdentifier.init)
            let used = MainActor.assumeIsolated { () -> Bool in
                guard let self, self.current != nil, window == self.zoomView?.window.map(ObjectIdentifier.init) else { return false }
                // Tab moves between the buttons, and with full keyboard access Space presses the focused one.
                if key == 48 || key == 49 && NSApp.isFullKeyboardAccessEnabled { return false }
                if let command = ImageViewerCommand.from(keyCode: key, modifiers: flags) { self.perform(command); return true }
                return flags.intersection([.command, .control]).isEmpty
            }
            return used ? nil : event
        }
    }

    /// The images of a chat's messages, in order, each once.
    static func gallery(_ items: [TranscriptItem], project: String? = nil) -> [URL] {
        TranscriptImagePaths.files(in: items, project: project)
    }

    /// The images of the latest message that has any.
    static func latest(_ items: [TranscriptItem], project: String?) -> [URL] {
        items.lazy.reversed().map { gallery([$0], project: project) }.first { !$0.isEmpty } ?? []
    }
}

extension WorkspaceModel {
    /// ⌘Y: opens the latest images of the chat on screen, closes the viewer when it is open.
    func toggleChatImages() {
        let viewer = ImageViewerState.shared
        guard viewer.current == nil else { return viewer.close() }
        let chat = mode == .overview ? coordinator.chat?.id : chatID
        let items = mode == .overview ? coordinator.transcript.items : transcript.displayItems(project: projectID, chat: chatID)
        let images = ImageViewerState.latest(items, project: chat.flatMap { workingDirectory(forChat: $0) })
        if let first = images.first { viewer.show(first, gallery: images) } else { NSSound.beep() }
    }
}

struct ImageViewerOverlay: View {
    @ObservedObject var state: ImageViewerState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if let url = state.current {
                Color.black.opacity(0.9).ignoresSafeArea()
                    .onTapGesture { state.close() }
                VStack(spacing: 0) {
                    toolbar(url)
                    ZoomableImage(url: url, state: state)
                        .id(url)
                        .overlay { if state.images.count > 1 { arrows } }
                    if state.images.count > 1 { ImageFilmstrip(state: state) }
                }
                .foregroundStyle(.white)
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: state.current == nil)
    }

    private func toolbar(_ url: URL) -> some View {
        HStack(spacing: 4) {
            Text(url.lastPathComponent).font(.ui(.headline)).lineLimit(1).truncationMode(.middle).help(url.path)
            if state.images.count > 1 {
                Text(verbatim: "\(state.index + 1) / \(state.images.count)").font(.ui(.callout)).monospacedDigit().opacity(0.7)
                    .fixedSize().padding(.leading, 6)
            }
            Spacer(minLength: 12)
            HStack(spacing: 0) {
                button("minus", L10n.text("Уменьшить (−)", "Zoom out (−)"), .zoomOut)
                Text(verbatim: "\(state.zoom)%").font(.ui(.callout)).monospacedDigit().frame(width: 50)
                button("plus", L10n.text("Увеличить (+)", "Zoom in (+)"), .zoomIn)
            }.background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            HStack(spacing: 0) {
                size(L10n.text("Вписать", "Fit"), L10n.text("Вписать в окно (0)", "Fit to window (0)"), .fit, selected: state.fitted)
                size("1:1", L10n.text("Точный размер (1)", "Actual size (1)"), .actualSize, selected: !state.fitted && state.zoom == 100)
            }.background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8)).padding(.leading, 4)
            divider
            button(state.copied == .copyImage ? "checkmark" : "doc.on.doc", L10n.text("Скопировать изображение (⌘C)", "Copy image (⌘C)"), .copyImage)
            button(state.copied == .copyPath ? "checkmark" : "link", L10n.text("Скопировать путь (⌥⌘C)", "Copy path (⌥⌘C)"), .copyPath)
            button("folder", L10n.text("Показать в Finder (⌘R)", "Show in Finder (⌘R)"), .reveal)
            button("arrow.up.forward.app", L10n.text("Открыть в программе по умолчанию (⌘O)", "Open in default app (⌘O)"), .open)
            divider
            button("xmark", L10n.text("Закрыть (Esc)", "Close (Esc)"), .close)
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private var divider: some View { Color.white.opacity(0.25).frame(width: 1, height: 18).padding(.horizontal, 6) }

    private var arrows: some View {
        HStack {
            arrow("chevron.left", L10n.text("Предыдущее (←)", "Previous (←)"), -1)
            Spacer()
            arrow("chevron.right", L10n.text("Следующее (→)", "Next (→)"), 1)
        }.padding(.horizontal, 14)
    }

    private func arrow(_ symbol: String, _ help: String, _ delta: Int) -> some View {
        Button { state.perform(.step(delta)) } label: {
            Image(systemName: symbol).font(.system(size: 17, weight: .medium)).frame(width: 42, height: 42)
                .background(Color(white: 0.17).opacity(0.92), in: Circle()).overlay(Circle().stroke(.white.opacity(0.2)))
                .contentShape(Circle())
        }.buttonStyle(PointerButtonStyle(base: .plain)).help(help).accessibilityLabel(help)
    }

    private func size(_ title: String, _ help: String, _ command: ImageViewerCommand, selected: Bool) -> some View {
        Button { state.perform(command) } label: {
            Text(title).font(.ui(.callout)).fixedSize().padding(.horizontal, 10).frame(height: 28)
                .background(.white.opacity(selected ? 0.24 : 0), in: RoundedRectangle(cornerRadius: 8)).contentShape(Rectangle())
        }.buttonStyle(PointerButtonStyle(base: .plain)).help(help).accessibilityLabel(help).accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func button(_ symbol: String, _ help: String, _ command: ImageViewerCommand) -> some View {
        Button { state.perform(command) } label: {
            Image(systemName: symbol).font(.system(size: 14, weight: .medium)).frame(width: 28, height: 28).contentShape(Rectangle())
        }.buttonStyle(PointerButtonStyle(base: .plain)).help(help).accessibilityLabel(help)
    }
}

/// The gallery's previews under the image; the current one stays in view.
private struct ImageFilmstrip: View {
    @ObservedObject var state: ImageViewerState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(Array(state.images.enumerated()), id: \.element) { position, url in
                        let current = position == state.index
                        Button { state.select(position) } label: { FilmstripPreview(url: url) }
                            .buttonStyle(PointerButtonStyle(base: .plain))
                            .opacity(current ? 1 : 0.55)
                            .padding(3)
                            .overlay { if current { RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 2.5) } }
                            .help(url.lastPathComponent).accessibilityLabel(url.lastPathComponent)
                            .accessibilityAddTraits(current ? .isSelected : [])
                    }
                }.padding(.horizontal, 16)
            }
            .defaultScrollAnchor(.center)
            .frame(height: 76)
            .onAppear { reveal(scroll) }
            .onChange(of: state.current) { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { reveal(scroll) } }
        }
    }

    private func reveal(_ scroll: ScrollViewProxy) { if let url = state.current { scroll.scrollTo(url, anchor: .center) } }
}

private struct FilmstripPreview: View {
    let url: URL
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color.white.opacity(0.12)
            if let image { Image(nsImage: image).resizable().interpolation(.high).scaledToFill() }
        }
        .frame(width: 60, height: 46, alignment: .top).clipShape(RoundedRectangle(cornerRadius: 5)).contentShape(Rectangle())
        .task(id: url) { image = await TranscriptImagePaths.loadThumbnail(url, pixels: 200) }
    }
}

/// The image in a magnifying scroll view; it takes keyboard focus while shown.
private struct ZoomableImage: NSViewRepresentable {
    let url: URL
    let state: ImageViewerState

    func makeNSView(context: Context) -> ImageZoomView {
        let view = ImageZoomView(image: NSImage(contentsOf: url))
        view.onClose = { [state] in state.close() }
        view.onZoom = { [state] in state.zoomChanged(percent: $0, fitted: $1) }
        state.zoomView = view
        return view
    }
    func updateNSView(_ view: ImageZoomView, context: Context) {}
}

/// Dragging a zoomed image: sizes and origins are in the image's flipped coordinates, `drag` is the pointer's movement
/// in window points (up is positive).
enum ImageZoomPan {
    /// Whether the image exceeds the visible area on some axis; half a point absorbs the rounding of a fitted image.
    static func canPan(content: CGSize, visible: CGSize) -> Bool {
        content.width > visible.width + 0.5 || content.height > visible.height + 0.5
    }

    /// The visible area's origin that keeps the grabbed point under the pointer, within the image; an axis on which the
    /// image fits keeps its origin.
    static func origin(from start: CGPoint, drag: CGSize, magnification: CGFloat, content: CGSize, visible: CGSize) -> CGPoint {
        guard magnification > 0 else { return start }
        func axis(_ start: CGFloat, _ delta: CGFloat, _ content: CGFloat, _ visible: CGFloat) -> CGFloat {
            content > visible ? min(max(0, start + delta / magnification), content - visible) : start
        }
        return CGPoint(x: axis(start.x, -drag.width, content.width, visible.width),
                       y: axis(start.y, drag.height, content.height, visible.height))
    }
}

fileprivate final class ImageZoomView: NSScrollView {
    var onClose: (() -> Void)?
    var onZoom: ((Int, Bool) -> Void)?
    private var reported: (Int, Bool)?
    /// Follows the window's size until the user zooms.
    private var fitted = true {
        // A fitted image has nothing to scroll: legacy scrollers must not take room from it and change the fit.
        didSet { if fitted != oldValue { hasVerticalScroller = !fitted; hasHorizontalScroller = !fitted } }
    }
    private let imageSize: NSSize
    private let canvas: ImageCanvas
    /// Where the pointer and the visible area were when the current drag began.
    private var pan: (pointer: NSPoint, origin: NSPoint)?

    init(image: NSImage?) {
        // An unreadable file leaves room for the message.
        imageSize = image.flatMap { $0.size.width > 0 && $0.size.height > 0 ? $0.size : nil } ?? NSSize(width: 320, height: 40)
        canvas = ImageCanvas(image: image)
        super.init(frame: .zero)
        let clip = CenteringClipView()
        clip.drawsBackground = false
        clip.onBackgroundClick = { [weak self] in self?.onClose?() }
        contentView = clip
        canvas.frame = NSRect(origin: .zero, size: imageSize)
        canvas.onDoubleClick = { [weak self] point in self?.toggleZoom(at: point) }
        canvas.dragCursor = { [weak self] in
            guard let self else { return nil }
            return self.pan != nil ? .closedHand : self.canPan ? .openHand : nil
        }
        canvas.onDragBegan = { [weak self] point in self?.beginPan(at: point) ?? false }
        canvas.onDragMoved = { [weak self] point in self?.movePan(to: point) }
        canvas.onDragEnded = { [weak self] in self?.endPan() }
        documentView = canvas
        drawsBackground = false
        autohidesScrollers = true
        scrollerStyle = .overlay // Legacy scrollers leave a white corner on the dark backdrop.
        allowsMagnification = true
        minMagnification = 0.02; maxMagnification = 16
        setAccessibilityLabel(L10n.text("Изображение", "Image"))
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var acceptsFirstResponder: Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in if let self { self.window?.makeFirstResponder(self) } }
    }

    private var fitMagnification: CGFloat {
        let area = bounds.size
        guard area.width > 0, area.height > 0 else { return 1 }
        return max(minMagnification, min(1, area.width / imageSize.width, area.height / imageSize.height))
    }
    override func layout() {
        super.layout()
        if fitted, abs(magnification - fitMagnification) > 0.0005 { magnification = fitMagnification }
        refreshCursor()
    }
    func fit() { fitted = true; magnification = fitMagnification; refreshCursor() }
    func zoom(by factor: CGFloat) { zoom(to: magnification * factor) }
    func showActualSize() { zoom(to: actualMagnification) }
    private func zoom(to value: CGFloat) {
        fitted = false
        let center = NSPoint(x: contentView.bounds.midX, y: contentView.bounds.midY)
        setMagnification(min(maxMagnification, max(minMagnification, value)), centeredAt: center)
        refreshCursor()
    }
    /// One image pixel per screen pixel.
    private var actualMagnification: CGFloat {
        guard let pixels = canvas.image?.representations.map(\.pixelsWide).max(), pixels > 0 else { return 1 }
        return CGFloat(pixels) / (window?.backingScaleFactor ?? 2) / imageSize.width
    }
    /// Moves the visible area by a part of itself; `x` and `y` are -1, 0 or 1.
    func pan(x: CGFloat, y: CGFloat) {
        guard canPan else { return }
        let visible = contentView.bounds.size, step = CGFloat(0.2)
        let drag = CGSize(width: -x * visible.width * step * magnification, height: y * visible.height * step * magnification)
        contentView.scroll(to: ImageZoomPan.origin(from: contentView.bounds.origin, drag: drag, magnification: magnification,
                                                   content: canvas.frame.size, visible: visible))
        reflectScrolledClipView(contentView)
    }
    /// Fitted and smaller than actual size → actual size at the clicked point; otherwise back to fitted.
    private func toggleZoom(at point: NSPoint) {
        if fitted && fitMagnification < actualMagnification * 0.999 { fitted = false; setMagnification(actualMagnification, centeredAt: point); refreshCursor() } else { fit() }
    }
    override func magnify(with event: NSEvent) { fitted = false; super.magnify(with: event); refreshCursor() }
    override func smartMagnify(with event: NSEvent) {
        toggleZoom(at: documentView?.convert(event.locationInWindow, from: nil) ?? .zero)
    }

    private var canPan: Bool { ImageZoomPan.canPan(content: canvas.frame.size, visible: contentView.bounds.size) }
    private func refreshCursor() {
        window?.invalidateCursorRects(for: canvas)
        let shown = (Int((magnification / actualMagnification * 100).rounded()), fitted)
        guard window != nil, reported == nil || reported! != shown else { return }
        reported = shown
        // Layout runs inside a SwiftUI update, which must not publish.
        DispatchQueue.main.async { [weak self] in self?.onZoom?(shown.0, shown.1) }
    }
    private func beginPan(at point: NSPoint) -> Bool {
        guard canPan else { return false }
        pan = (point, contentView.bounds.origin)
        NSCursor.closedHand.set()
        refreshCursor()
        return true
    }
    private func movePan(to point: NSPoint) {
        guard let pan else { return }
        let drag = CGSize(width: point.x - pan.pointer.x, height: point.y - pan.pointer.y)
        contentView.scroll(to: ImageZoomPan.origin(from: pan.origin, drag: drag, magnification: magnification,
                                                   content: canvas.frame.size, visible: contentView.bounds.size))
        reflectScrolledClipView(contentView)
        NSCursor.closedHand.set()
    }
    private func endPan() {
        guard pan != nil else { return }
        pan = nil
        // The cursor rects apply on the next pointer movement; released outside the image, they restore the arrow.
        NSCursor.openHand.set()
        refreshCursor()
    }

    override func cancelOperation(_ sender: Any?) { onClose?() }
}

/// Keeps a smaller image in the middle of the viewer; a click beside the image closes it.
private final class CenteringClipView: NSClipView {
    var onBackgroundClick: (() -> Void)?
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        if rect.width > document.frame.width { rect.origin.x = (document.frame.width - rect.width) / 2 }
        if rect.height > document.frame.height { rect.origin.y = (document.frame.height - rect.height) / 2 }
        return rect
    }
    override func mouseDown(with event: NSEvent) {
        guard event.clickCount == 1, let document = documentView,
              !document.frame.contains(convert(event.locationInWindow, from: nil)) else { return super.mouseDown(with: event) }
        onBackgroundClick?()
    }
}

private final class ImageCanvas: NSView {
    let image: NSImage?
    var onDoubleClick: ((NSPoint) -> Void)?
    /// Drag points are in window coordinates; `onDragBegan` returns false when there is nothing to pan.
    var onDragBegan: ((NSPoint) -> Bool)?
    var onDragMoved: ((NSPoint) -> Void)?
    var onDragEnded: (() -> Void)?
    var dragCursor: (() -> NSCursor?)?
    init(image: NSImage?) { self.image = image; super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let image else {
            let text = L10n.text("Не удалось открыть изображение", "Could not open the image") as NSString
            text.draw(at: NSPoint(x: 8, y: 8), withAttributes: [.foregroundColor: NSColor.white, .font: NSFont.systemFont(ofSize: 13)])
            return
        }
        NSGraphicsContext.current?.imageInterpolation = .high
        image.draw(in: bounds, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDoubleClick?(convert(event.locationInWindow, from: nil)) }
        else if onDragBegan?(event.locationInWindow) != true { super.mouseDown(with: event) }
    }
    override func mouseDragged(with event: NSEvent) { onDragMoved?(event.locationInWindow) }
    override func mouseUp(with event: NSEvent) { onDragEnded?() }
    override func resetCursorRects() {
        if let cursor = dragCursor?() { addCursorRect(visibleRect, cursor: cursor) }
    }
}
