import CodexAdapter
import AppKit
import Testing
import SwiftUI
import ContextCore
@testable import ContextTranscript
@testable import ContextDesk

/// Polls until `condition` holds: SwiftUI and other tests share the main actor, so no fixed wait is long enough.
@MainActor private func eventually(within limit: Duration = .seconds(20), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        guard ContinuousClock.now < deadline else { return false }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return true
}

@Test @MainActor func chatControlsDoNotPushTextOutsideNarrowDetail() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = DeskModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")))
    model.authenticated = true
    model.codexModels = [CodexModel(id: "gpt-5.4", displayName: "GPT-5.4")]
    model.state.model = "gpt-5.4"
    model.draft = String(repeating: "Текст сообщения ", count: 100)
    model.items = [TranscriptItem(id: "u", kind: "user", text: model.draft)]
    let host = NSHostingView(rootView: ChatView(model: model))
    func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }
    for width: CGFloat in [840, 560, 680] {
        host.frame = NSRect(x: 0, y: 0, width: width, height: 700)
        host.layoutSubtreeIfNeeded()
        let scrolls = scrollViews(in: host)
        #expect(scrolls.count == 2)
        for scroll in scrolls {
            let rect = scroll.convert(scroll.bounds, to: host)
            #expect(rect.minX >= 0)
            #expect(rect.maxX <= width)
        }
    }
}

/// One point of rounding in the margins wrapped and styled the whole conversation again when the sidebar came or went.
@Test @MainActor func aWideWindowKeepsTheTextColumn() throws {
    let scroll = TranscriptScrollView()
    scroll.update(items: [TranscriptItem(id: "u", kind: "user", text: "Question"), TranscriptItem(id: "a", kind: "assistant", text: "Answer")],
                  conversationID: "column", followOutput: false, isWorking: false)
    let container = try #require(scroll.transcript.textContainer)
    for width: CGFloat in [1200, 907, 1007, 1201] {
        scroll.frame = NSRect(x: 0, y: 0, width: width, height: 500); scroll.layoutSubtreeIfNeeded()
        #expect(container.size.width == TranscriptScrollView.readableWidth)
        #expect(scroll.transcript.textContainerOrigin.x + container.size.width <= width - 24)
    }
    scroll.frame.size.width = 600; scroll.layoutSubtreeIfNeeded()
    #expect(container.size.width == 552)
}

@Test @MainActor func hostedChatTextWrapsInsideViewportAfterResize() throws {
    let longText = String(repeating: "Длинное сообщение без обрезания справа. ", count: 40)
        + String(repeating: "x", count: 2_000)
    let composer = ComposerState(); composer.text = longText
    let host = NSHostingView(rootView: VStack(spacing: 0) {
        NativeTranscript(items: [TranscriptItem(id: "u", kind: "user", text: longText),
                                 TranscriptItem(id: "a", kind: "assistant", text: longText)],
                         conversationID: "width", followOutput: false, isWorking: true)
        MessageComposer(state: composer, focused: .constant(false), onSubmit: {})
            .frame(height: 84).padding(16)
    })
    func scrollViews(in view: NSView) -> [NSScrollView] {
        (view as? NSScrollView).map { [$0] } ?? view.subviews.flatMap { scrollViews(in: $0) }
    }
    for width: CGFloat in [760, 360, 920, 440] {
        host.frame = NSRect(x: 0, y: 0, width: width, height: 550)
        host.layoutSubtreeIfNeeded()
        let scrolls = scrollViews(in: host)
        #expect(scrolls.count == 2)
        for scroll in scrolls {
            let editor = try #require(scroll.documentView as? NSTextView)
            let container = try #require(editor.textContainer)
            let manager = try #require(editor.layoutManager)
            manager.ensureLayout(for: container)
            #expect(scroll.frame.width <= width)
            #expect(abs(editor.frame.width - scroll.contentSize.width) < 1)
            #expect(container.containerSize.width <= scroll.contentSize.width)
            #expect(manager.usedRect(for: container).maxX + editor.textContainerOrigin.x <= scroll.contentSize.width)
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            editor.scrollRangeToVisible(editor.selectedRange())
            #expect(abs(scroll.contentView.bounds.origin.x) < 1)
        }
    }
}

@Test @MainActor func messageBubblesAlignByAuthorAndResize() throws {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 760, height: 550)
    let items = [TranscriptItem(id: "u", kind: "user", text: "Сделай чат понятным, как в мессенджере."),
                 TranscriptItem(id: "a", kind: "assistant", text: "Твои сообщения будут справа, мои — слева.\nМожно выделить текст и скопировать его."),
                 TranscriptItem(id: "tool", kind: "activity", text: "Проверяю вёрстку\nЗапускаю тесты")]
    view.update(items: items, conversationID: "bubbles", followOutput: false, isWorking: true)
    view.layoutSubtreeIfNeeded()
    let storage = try #require(view.transcript.textStorage)
    let user = try #require(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
    let assistantIndex = (storage.string as NSString).range(of: "Твои сообщения").location
    #expect(assistantIndex != NSNotFound)
    let assistant = try #require(storage.attribute(.paragraphStyle, at: assistantIndex, effectiveRange: nil) as? NSParagraphStyle)
    #expect(user.headIndent > assistant.headIndent)
    #expect(assistant.tailIndent == -4)
    // Collapsed actions are a quiet line without a card background; the card appears only when expanded.
    let collapsedActionIndex = (storage.string as NSString).range(of: "Действия Codex").location
    #expect(collapsedActionIndex != NSNotFound)
    #expect(storage.attribute(NSAttributedString.Key("ContextDeskActivityCard"), at: collapsedActionIndex, effectiveRange: nil) == nil)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-action:tool", at: 0)
    let actionIndex = (storage.string as NSString).range(of: "1. Проверяю").location
    #expect(storage.attribute(.foregroundColor, at: actionIndex, effectiveRange: nil) as? NSColor == DeskPalette.ns.accent)
    #expect(storage.attribute(.foregroundColor, at: actionIndex + 3, effectiveRange: nil) as? NSColor == DeskPalette.ns.inkSoft)
    #expect(storage.attribute(NSAttributedString.Key("ContextDeskActivityCard"), at: actionIndex, effectiveRange: nil) as? String == "tool")
    let action = try #require(storage.attribute(.paragraphStyle, at: actionIndex, effectiveRange: nil) as? NSParagraphStyle)
    #expect(action.lineSpacing < assistant.lineSpacing)
    if let path = ProcessInfo.processInfo.environment["SWITCHBOARD_RENDER_PATH"] {
        view.drawsBackground = true
        view.backgroundColor = .windowBackgroundColor
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }
    view.frame.size.width = 460
    view.layoutSubtreeIfNeeded()
    let resized = try #require(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
    #expect(resized.headIndent < user.headIndent)
    #expect(view.transcript.frame.width <= 460)
}

@Test @MainActor func workingIndicatorStaysInTranscriptUntilTurnEnds() {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    let items = [TranscriptItem(id: "local-user:1", kind: "user", text: "Проверь", phase: "Отправляется…"),
                 TranscriptItem(id: "action", kind: "activity", text: "Проверка файлов")]
    view.update(items: items, conversationID: "t", followOutput: true, isWorking: true)
    view.layoutSubtreeIfNeeded()
    #expect(view.transcript.string.contains("Отправляется…"))
    #expect(!view.workingIndicator.isHidden)
    #expect(view.workingIndicator.superview === view.transcript)
    let edits = view.editCount
    view.update(items: items, conversationID: "t", followOutput: true, isWorking: true)
    #expect(view.editCount == edits)
    view.update(items: items, conversationID: "t", followOutput: true, isWorking: false)
    #expect(view.workingIndicator.isHidden)
}

@Test @MainActor func workingRowShowsStatusAndElapsedTurnTime() {
    let start = Date(timeIntervalSince1970: 1_000)
    let row = TranscriptScrollView.workingRow(status: "Inspecting pipeline lock", since: start, now: start.addingTimeInterval(41.7))
    #expect(row.text == "Inspecting pipeline lock")
    #expect(row.phase == ResponseTiming.duration(41))
    #expect(ResponseTiming.duration(41, language: .english) == "41s")
    #expect(ResponseTiming.duration(125, language: .russian) == "2 мин 5 с")
    #expect(TranscriptScrollView.workingRow(status: nil, since: nil).phase == nil)
    #expect(TranscriptScrollView.workingRow(status: nil, since: start.addingTimeInterval(5), now: start).phase == ResponseTiming.duration(0))
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    view.update(items: [TranscriptItem(id: "u", kind: "user", text: "Go")], conversationID: "t", followOutput: true,
                isWorking: true, workingStatus: "Inspecting pipeline lock", workingSince: Date().addingTimeInterval(-3))
    #expect(view.transcript.string.contains("Inspecting pipeline lock  " + ResponseTiming.duration(3)))
}

@Test @MainActor func longTranscriptHasBoundedWidthAndUnchangedUpdatesDoNoWork() {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    var items = (0..<30).map { TranscriptItem(id: "\($0)", kind: "assistant", text: String(repeating: "Строка текста и `код`.\n", count: 100)) }
    items.append(TranscriptItem(id: "code", kind: "assistant", text: "```swift\n" + String(repeating: "x", count: 40_000) + "\n```"))
    view.update(items: items, conversationID: "first", followOutput: true)
    // AppKit applies the document width during layout, not synchronously in update.
    view.layoutSubtreeIfNeeded()
    let edits = view.editCount
    for _ in 0..<100 { view.update(items: items, conversationID: "first", followOutput: true) }
    #expect(view.editCount == edits)
    #expect(view.transcript.frame.width <= view.frame.width)
    #expect(view.transcript.frame.height.isFinite)
    for _ in 0..<50 {
        items[items.count - 1].text += " продолжение"
        view.update(items: items, conversationID: "first", followOutput: false)
    }
    #expect(view.transcript.string.contains(String(repeating: "x", count: 40_000)))
    view.update(items: [TranscriptItem(id: "new", kind: "user", text: "Другой чат")], conversationID: "second", followOutput: true)
    #expect(view.transcript.string == "Другой чат\n\u{FFFC}\n\n")
}

@Test @MainActor func transcriptTextViewChecksNothingInTheBackground() {
    // Read-only text: the global spelling and substitution defaults must not queue background checks.
    let view = TranscriptScrollView()
    let text = view.transcript
    #expect(!text.isContinuousSpellCheckingEnabled)
    #expect(!text.isGrammarCheckingEnabled)
    #expect(!text.isAutomaticSpellingCorrectionEnabled)
    #expect(!text.isAutomaticTextReplacementEnabled)
    #expect(!text.isAutomaticQuoteSubstitutionEnabled)
    #expect(!text.isAutomaticDashSubstitutionEnabled)
    #expect(!text.isAutomaticDataDetectionEnabled)
    #expect(!text.isAutomaticTextCompletionEnabled)
    #expect(!text.isAutomaticLinkDetectionEnabled)
    #expect(text.enabledTextCheckingTypes == 0)
}

@Test @MainActor func cardEdgesFromFirstAndLastLineMatchTheirBoundingRect() throws {
    let view = TranscriptScrollView()
    view.isDocument = true
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    let code = (1...400).map { "let value\($0) = \"строка \($0)\" // comment" }.joined(separator: "\n")
    let text = "Текст\n\n```swift\n" + code + "\n\n\n```\n\n> [!WARNING]\n> Осторожно: длинная строка " + String(repeating: "слово ", count: 80)
        + "\n\n```\nкоротко\n```\n"
    view.update(items: [TranscriptItem(id: "doc", kind: "assistant", text: text)], conversationID: "d", followOutput: false)
    view.layoutSubtreeIfNeeded()
    let manager = try #require(view.transcript.layoutManager as? BubbleLayoutManager)
    let container = try #require(view.transcript.textContainer)
    let storage = try #require(view.transcript.textStorage)
    manager.ensureLayout(for: container)
    var checked = 0
    for key in [NSAttributedString.Key.codeCard, .calloutCard] {
        storage.enumerateAttribute(key, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard value != nil else { return }
            let full = manager.cardRange(key, at: range.location, in: storage)
            #expect(manager.cardRange(key, at: NSMaxRange(full) - 1, in: storage) == full)
            let glyphs = manager.glyphRange(forCharacterRange: full, actualCharacterRange: nil)
            let bounds = manager.boundingRect(forGlyphRange: glyphs, in: container)
            let extent = manager.lineExtent(forGlyphRange: glyphs)
            #expect(abs(extent.top - bounds.minY) < 0.5)
            #expect(abs(extent.bottom - bounds.maxY) < 0.5)
            checked += 1
        }
    }
    #expect(checked >= 3)
}

@Test @MainActor func calloutCardHasBalancedPaddingAndHierarchicalIcons() throws {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 600)
    let text = """
    Вводный абзац.

    > [!NOTE]
    > Текст заметки для проверки геометрии карточки.
    """
    view.update(items: [TranscriptItem(id: "c1", kind: "assistant", text: text)],
                conversationID: "callout-pad", followOutput: false)
    view.layoutSubtreeIfNeeded()
    let manager = try #require(view.transcript.layoutManager as? BubbleLayoutManager)
    let container = try #require(view.transcript.textContainer)
    let storage = try #require(view.transcript.textStorage)
    manager.ensureLayout(for: container)

    var cardRangeFound: NSRange?
    storage.enumerateAttribute(.calloutCard, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
        guard value != nil else { return }
        cardRangeFound = manager.cardRange(.calloutCard, at: range.location, in: storage)
        stop.pointee = true
    }
    let full = try #require(cardRangeFound)
    let cardExtent = manager.lineExtent(forGlyphRange: manager.glyphRange(forCharacterRange: full, actualCharacterRange: nil))
    let cardTop = cardExtent.top - 2
    let cardBottom = cardExtent.bottom + 12

    let ns = storage.string as NSString
    let headerRange = ns.range(of: "Текст заметки")
    let titleRange = ns.range(of: L10n.text("Заметка", "Note"))
    #expect(titleRange.location != NSNotFound)
    #expect(headerRange.location != NSNotFound)
    let titleRect = manager.lineFragmentUsedRect(forGlyphAt: manager.glyphIndexForCharacter(at: titleRange.location), effectiveRange: nil)
    let bodyRect = manager.lineFragmentUsedRect(forGlyphAt: manager.glyphIndexForCharacter(at: headerRange.location), effectiveRange: nil)

    // Symmetric 12pt inner vertical padding (10pt top spacer + 2pt card top overhang == 12pt bottom overhang) and 6pt header->body gap.
    #expect(abs((titleRect.minY - cardTop) - (cardBottom - bodyRect.maxY)) < 1.0)
    #expect((titleRect.minY - cardTop) >= 11.5)
    #expect((bodyRect.minY - titleRect.maxY) >= 5.5)

    // When a callout is the last block, the message footer sits cleanly below the card's bottom edge.
    var footerRangeFound: NSRange?
    storage.enumerateAttribute(.messageCopy, in: NSRange(location: 0, length: storage.length)) { value, range, stop in
        guard value != nil else { return }
        footerRangeFound = range
        stop.pointee = true
    }
    let footerRange = try #require(footerRangeFound)
    let footerRect = manager.lineFragmentUsedRect(forGlyphAt: manager.glyphIndexForCharacter(at: footerRange.location), effectiveRange: nil)
    #expect((footerRect.minY - cardBottom) >= 12.0)

    // All 5 callout icons + checked task checkbox must render hierarchically (never a solid 1-color blob).
    let allKinds = """
    > [!NOTE]
    > Note body

    > [!TIP]
    > Tip body

    > [!IMPORTANT]
    > Important body

    > [!WARNING]
    > Warning body

    > [!CAUTION]
    > Caution body

    - [x] Checked task
    """
    var iconsItem = TranscriptItem(id: "c2", kind: "assistant", text: allKinds)
    iconsItem.showsCopyControl = false
    view.update(items: [iconsItem],
                conversationID: "callout-icons", followOutput: false)
    view.layoutSubtreeIfNeeded()
    let iconsStorage = try #require(view.transcript.textStorage)
    var attachments: [NSImage] = []
    iconsStorage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: iconsStorage.length)) { value, _, _ in
        if let attachment = value as? NSTextAttachment, let image = attachment.image {
            attachments.append(image)
        }
    }
    #expect(attachments.count == 6)

    func pixelCounts(_ image: NSImage) -> (opaque: Int, translucent: Int) {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 30, pixelsHigh: 30, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                   bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        image.draw(in: NSRect(x: 0, y: 0, width: 30, height: 30))
        NSGraphicsContext.restoreGraphicsState()
        var opaque = 0, translucent = 0
        for y in 0..<30 {
            for x in 0..<30 {
                let alpha = rep.colorAt(x: x, y: y)?.alphaComponent ?? 0
                if alpha > 0.85 { opaque += 1 }
                else if alpha > 0.05 && alpha < 0.75 { translucent += 1 }
            }
        }
        return (opaque, translucent)
    }

    for (index, image) in attachments.enumerated() {
        let counts = pixelCounts(image)
        #expect(counts.opaque > 5)
        // Badge icons (note, important, warning, caution, checked task) have a translucent outer shape + opaque inner glyph.
        if index != 1 {
            #expect(counts.translucent > 150)
        }
    }
}

@Test @MainActor func openingALongChatLaysOutOnlyItsEndAndStylesOnce() throws {
    let view = TranscriptScrollView()
    let items = (0..<300).map { index in
        TranscriptItem(id: "m\(index)", kind: index % 2 == 0 ? "user" : "assistant",
                       text: String(repeating: "Строка истории номер \(index) с текстом.\n", count: 12))
    }
    // As in the app: items arrive before the view has its size.
    view.update(items: items, conversationID: "long", followOutput: true)
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    view.layoutSubtreeIfNeeded()
    let manager = try #require(view.transcript.layoutManager)
    let container = try #require(view.transcript.textContainer)
    let storage = try #require(view.transcript.textStorage)
    #expect(manager.hasNonContiguousLayout)
    #expect(view.isAtTranscriptEnd)
    // The end renders first; the older rows follow in parts above it and the reader stays at the end.
    #expect(!view.historyBacklog.isEmpty)
    #expect(view.previous.count < 40)
    #expect(view.transcript.string.contains("номер 299 "))
    #expect(!view.transcript.string.contains("номер 0 "))
    var parts = 0
    while !view.historyBacklog.isEmpty, parts < 1_000 {
        view.renderHistoryChunk(); view.layoutSubtreeIfNeeded(); parts += 1
        #expect(view.isAtTranscriptEnd)
    }
    #expect(view.previous.count == 300)
    #expect(manager.firstUnlaidCharacterIndex() < storage.length / 2)
    let last = manager.glyphRange(forCharacterRange: NSRange(location: storage.length - 1, length: 1), actualCharacterRange: nil)
    let end = manager.boundingRect(forGlyphRange: last, in: container).maxY + view.transcript.textContainerOrigin.y
    #expect(view.transcript.visibleRect.maxY >= end - 2)
    // The same text as rendering the whole chat at once.
    let once = TranscriptScrollView()
    once.frame = view.frame
    once.update(items: items, conversationID: "long", followOutput: true)
    once.renderHistory()
    once.layoutSubtreeIfNeeded()
    #expect(once.transcript.string == view.transcript.string)
    // Styled for the final column once the width is known: user bubbles carry their inset.
    var bubbles = 0
    storage.enumerateAttribute(.outgoingBubble, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
        if value != nil { bubbles += 1 }
    }
    #expect(bubbles == 150)
    let first = try #require(storage.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
    #expect(abs(first.firstLineHeadIndent - (TranscriptScrollView.outgoingInset(items[0], width: container.containerSize.width) + 16)) < 0.5)
}

@Test @MainActor func olderHistoryWaitsWhileTheReaderScrollsAndFindRendersItAll() {
    let view = TranscriptScrollView()
    view.transcript.usesFindBar = true
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    let items = (0..<300).map { TranscriptItem(id: "m\($0)", kind: "assistant", text: String(repeating: "Строка \($0) истории.\n", count: 20)) }
    view.update(items: items, conversationID: "c", followOutput: true)
    view.layoutSubtreeIfNeeded()
    let waiting = view.historyBacklog.count
    #expect(waiting > 0)
    // The reader scrolls up a little, far from the top of what is rendered.
    view.contentView.scroll(to: NSPoint(x: 0, y: view.contentView.bounds.minY - 40))
    view.reflectScrolledClipView(view.contentView)
    view.renderHistoryChunk()
    #expect(view.historyBacklog.count == waiting)
    // Find needs the whole chat at once.
    view.showFind()
    #expect(view.historyBacklog.isEmpty)
    #expect(view.previous.count == 300)
    #expect(view.transcript.string.contains("Строка 0 истории."))
}

@MainActor private final class TranscriptShown: ObservableObject { @Published var shown = true }
private struct TranscriptOrLoading: View {
    @ObservedObject var state: TranscriptShown
    let items: [TranscriptItem]
    var body: some View {
        if state.shown { NativeTranscript(items: items, conversationID: "torn", followOutput: true) } else { Text("…") }
    }
}

@Test @MainActor func removedTranscriptLeavesNoTextBehind() async throws {
    let items = (0..<200).map { TranscriptItem(id: "m\($0)", kind: $0 % 2 == 0 ? "user" : "assistant",
                                               text: "Сообщение `\($0)` " + String(repeating: "текст ", count: 150)) }
    let state = TranscriptShown()
    let host = NSHostingView(rootView: TranscriptOrLoading(state: state, items: items))
    host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
    host.layoutSubtreeIfNeeded()
    func find(_ view: NSView) -> TranscriptScrollView? {
        (view as? TranscriptScrollView) ?? view.subviews.lazy.compactMap(find).first
    }
    weak var view = find(host)
    // Stands in for whatever keeps a closed chat's text stack alive for a while (an autorelease pool, a typesetter).
    let storage = view?.transcript.textStorage
    #expect((storage?.length ?? 0) > 0)
    // The view's own typesetter: AppKit's shared one would keep the last laid-out text alive.
    #expect(view?.transcript.layoutManager?.typesetter !== NSATSTypesetter.shared)
    state.shown = false
    host.layoutSubtreeIfNeeded()
    #expect(await eventually { view == nil })
    // Whatever still holds the text stack for a while holds an empty one.
    #expect((storage?.length ?? 0) == 0)
}

@MainActor private func keptChat(_ name: String, rows: Int = 20) -> [TranscriptItem] {
    (0..<rows).map { TranscriptItem(id: "\(name)\($0)", kind: $0 % 2 == 0 ? "user" : "assistant",
                                    text: "Чат \(name), сообщение \($0). " + String(repeating: "текст ", count: 40)) }
}

@Test @MainActor func switchingBackReusesTheKeptTextAndRendersOnlyWhatChanged() throws {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    let a = keptChat("a"), b = keptChat("b")
    view.update(items: a, conversationID: "a", followOutput: true)
    view.layoutSubtreeIfNeeded()
    let storageA = try #require(view.transcript.textStorage)
    let textA = view.transcript.string
    view.update(items: b, conversationID: "b", followOutput: true)
    view.layoutSubtreeIfNeeded()
    #expect(view.transcript.textStorage !== storageA)
    #expect(view.transcript.string.contains("Чат b, сообщение 19."))
    #expect(view.renderedChats.map(\.id) == ["a"])
    // Back to a: its own storage, nothing rendered, at the end as it was left.
    var renders = view.renderCount
    view.update(items: a, conversationID: "a", followOutput: true)
    view.layoutSubtreeIfNeeded()
    #expect(view.renderCount == renders)
    #expect(view.transcript.textStorage === storageA)
    #expect(view.transcript.string == textA)
    #expect(view.isAtTranscriptEnd)
    #expect(view.renderedChats.map(\.id) == ["b"])
    // b got a message while it was away: only that row renders when it comes back.
    let grown = b + [TranscriptItem(id: "b-new", kind: "user", text: "Новое сообщение в чате b")]
    renders = view.renderCount
    view.update(items: grown, conversationID: "b", followOutput: true)
    view.layoutSubtreeIfNeeded()
    #expect(view.renderCount - renders == 1)
    let once = TranscriptScrollView()
    once.update(items: grown, conversationID: "b", followOutput: true)
    once.renderHistory()
    #expect(view.transcript.string == once.transcript.string)
}

@Test @MainActor func keptChatsAreEvictedByCharactersAndReleaseTheirText() throws {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    let chats = ["a", "b", "c", "d"].map { ($0, keptChat($0)) }
    view.update(items: chats[0].1, conversationID: "a", followOutput: true)
    let length = try #require(view.transcript.textStorage).length
    // Room for the shown chat and two kept ones.
    view.renderedCharacterLimit = length * 3 + length / 2
    var storages: [String: NSTextStorage] = [:]
    for (id, items) in chats {
        view.update(items: items, conversationID: id, followOutput: true)
        storages[id] = view.transcript.textStorage
    }
    #expect(view.renderedChats.map(\.id) == ["b", "c"])
    // The least recently shown chat went first, and its text with it.
    #expect(storages["a"]?.length == 0)
    #expect((storages["b"]?.length ?? 0) > 0)
    // Coming back to it renders it again; coming back to a kept one does not.
    var renders = view.renderCount
    view.update(items: chats[0].1, conversationID: "a", followOutput: true)
    #expect(view.renderCount > renders)
    #expect(view.transcript.string.contains("Чат a, сообщение 19."))
    renders = view.renderCount
    view.update(items: chats[2].1, conversationID: "c", followOutput: true)
    #expect(view.renderCount == renders)
    // A chat longer than the limit alone is not kept.
    view.renderedCharacterLimit = length / 2
    let shown = view.transcript.textStorage
    view.update(items: chats[3].1, conversationID: "d", followOutput: true)
    #expect(view.renderedChats.isEmpty)
    #expect(shown !== view.transcript.textStorage || !view.transcript.string.contains("Чат c"))
    #expect(storages["b"]?.length == 0)
}

@Test @MainActor func closingTheTranscriptReleasesTheKeptChats() throws {
    let view = TranscriptScrollView()
    view.update(items: keptChat("a"), conversationID: "a", followOutput: true)
    let kept = try #require(view.transcript.textStorage)
    view.update(items: keptChat("b"), conversationID: "b", followOutput: true)
    #expect(kept.length > 0)
    view.tearDown()
    #expect(kept.length == 0)
    #expect(view.renderedChats.isEmpty)
    #expect(view.transcript.textStorage?.length == 0)
}

@Test @MainActor func chatWhoseTurnFinishedWhileAwayRendersAgain() {
    let view = TranscriptScrollView()
    var a = keptChat("a")
    view.update(items: a, conversationID: "a", followOutput: true, isWorking: true)
    view.update(items: keptChat("b"), conversationID: "b", followOutput: true)
    a.append(TranscriptItem(id: "a-final", kind: "assistant", text: "Итог", phase: "final_answer"))
    let renders = view.renderCount
    view.update(items: a, conversationID: "a", followOutput: true)
    // File chips and images the answer mentioned may exist by now: rendered anew, as a finished turn is.
    #expect(view.renderCount - renders > 1)
    #expect(!view.renderedChats.contains { $0.id == "a" })
    #expect(view.transcript.string.contains("Итог"))
}

/// The engine's history that replaces the stored transcript after an open usually differs in a row or two.
@Test @MainActor func updateChangingARowInTheMiddleRendersOnlyThatRow() {
    let view = TranscriptScrollView()
    var items = keptChat("m")
    view.update(items: items, conversationID: "m", followOutput: true)
    items[12].text += " Уточнение из истории агента."
    let renders = view.renderCount
    view.update(items: items, conversationID: "m", followOutput: true)
    #expect(view.renderCount - renders == 1)
    let once = TranscriptScrollView()
    once.update(items: items, conversationID: "m", followOutput: true)
    once.renderHistory()
    #expect(view.transcript.string == once.transcript.string)
    #expect(view.previous == once.previous)
}

/// In the app: the loading state covers the transcript instead of replacing it, so the view and its kept chats stay.
@Test @MainActor func chatHistoryKeepsItsTranscriptViewAcrossLoading() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = DeskModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")))
    let host = NSHostingView(rootView: ChatHistoryView(model: model, transcript: model.transcript))
    host.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
    func find(_ view: NSView) -> TranscriptScrollView? {
        (view as? TranscriptScrollView) ?? view.subviews.lazy.compactMap(find).first
    }
    func shows(_ condition: (TranscriptScrollView) -> Bool) async -> Bool {
        await eventually { host.layoutSubtreeIfNeeded(); return find(host).map(condition) ?? false }
    }
    func open(_ id: String, _ items: [TranscriptItem]) async {
        model.loadingChat = true; model.chatID = id; model.items = []
        #expect(await shows { $0.isCovered })
        model.items = items; model.loadingChat = false
        #expect(await shows { !$0.isCovered && $0.conversationID == id })
    }
    await open("a", keptChat("a"))
    let view = try #require(find(host))
    #expect(view.conversationID == "a")
    await open("b", keptChat("b"))
    #expect(find(host) === view)
    #expect(view.conversationID == "b")
    let renders = view.renderCount
    await open("a", keptChat("a"))
    #expect(find(host) === view)
    #expect(view.renderCount == renders)
    #expect(view.transcript.string.contains("Чат a, сообщение 19."))
    #expect(!view.isCovered)
    // A new, empty chat covers the transcript too; it and the kept chats stay.
    model.chatID = nil; model.items = []
    #expect(await shows { $0.isCovered })
    #expect(find(host) === view)
    #expect(view.isCovered)
    // Hidden, not only transparent: AppKit asks a transparent view for its cursors, and the I-beam showed over the page.
    #expect(view.isHidden && view.transcript.visibleRect.isEmpty)
    #expect(view.conversationID == "a")
    // The window may be resized meanwhile; the text follows, so the chat does not come back at the old width.
    host.setFrameSize(NSSize(width: 640, height: 600))
    #expect(await shows { abs($0.transcript.frame.width - $0.contentView.bounds.width) < 1 && $0.frame.width == 640 })
    #expect(view.renderedChats.map(\.id) == ["b"])
    // A chat whose items appear without a loading state still opens from its end.
    model.chatID = "c"
    #expect(await shows { $0.isCovered })
    model.items = keptChat("c", rows: 2_000)
    #expect(await shows { $0.conversationID == "c" && !$0.isHidden })
    #expect(find(host) === view)
    #expect(!view.historyBacklog.isEmpty)
    view.tearDown()
}

@Test @MainActor func reusedEarlierRequestsGroupLikeAFullRegroup() {
    let view = TranscriptScrollView()
    var items: [TranscriptItem] = []
    for turn in 0..<4 {
        items.append(TranscriptItem(id: "u\(turn)", kind: "user", text: "Вопрос \(turn)"))
        items.append(TranscriptItem(id: "t\(turn)", kind: "activity", text: "Read file \(turn)"))
        items.append(TranscriptItem(id: "a\(turn)", kind: "assistant", text: "Ответ \(turn)", phase: "final_answer"))
    }
    var call = TranscriptItem(id: "run", kind: "activity", text: "swift test")
    call.toolCall = AgentToolCall(id: "run", kind: .execute, status: .inProgress, title: "swift test")
    items += [TranscriptItem(id: "u4", kind: "user", text: "Ещё"), call, TranscriptItem(id: "live", kind: "assistant", text: "")]
    func check(_ working: Bool, _ step: String) {
        view.update(items: items, conversationID: "c", followOutput: true, isWorking: working)
        let full = TranscriptScrollView.groupActivities(items, isWorking: working)
        var expected = full.items
        if working { expected.append(view.previous.last!) }
        #expect(view.previous == expected, "\(step)")
        #expect(view.actionGroups == full.groups, "\(step)")
    }
    check(true, "start")
    for chunk in ["Первая", " часть", " ответа"] {
        items[items.count - 1].text += chunk
        check(true, "delta")
    }
    // A new tool call in the running turn, then its status flips.
    var second = TranscriptItem(id: "run2", kind: "activity", text: "git status")
    second.toolCall = AgentToolCall(id: "run2", kind: .execute, status: .inProgress, title: "git status")
    items.insert(second, at: items.count - 1)
    check(true, "new call")
    items[items.count - 2].toolCall?.status = .completed
    check(true, "status flip")
    // A change in an earlier request (a late changes card) is not hidden by the reused rows.
    items[2].timing = ResponseTiming(startedAt: nil, completedAt: Date(timeIntervalSince1970: 10),
                                     changes: TurnChanges(repository: "/repo", start: "a", end: "b", files: 1, added: 2, removed: 0))
    check(true, "earlier change")
    items[items.count - 1].phase = "final_answer"
    check(false, "finished")
    items.append(TranscriptItem(id: "u5", kind: "user", text: "Следующий"))
    check(true, "next request")
}

@Test @MainActor func expandingActionsDoesNotLoseFollowingMessages() {
    let view = TranscriptScrollView()
    let command = String(repeating: "длинная команда ", count: 3_000)
    var items = [TranscriptItem(id: "tool-1", kind: "activity", text: command), TranscriptItem(id: "answer", kind: "assistant", text: "Ответ после команды")]
    view.update(items: items, conversationID: "t", followOutput: false)
    #expect(view.transcript.string.count < 300)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-action:tool-1", at: 0)
    #expect(view.transcript.string.contains(command))
    items[1].text += " и продолжение"
    view.update(items: items, conversationID: "t", followOutput: false)
    #expect(view.transcript.string.contains(command))
    #expect(view.transcript.string.contains("Ответ после команды и продолжение"))
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-action:tool-1", at: 0)
    #expect(!view.transcript.string.contains(command))
    #expect(view.transcript.string.contains("Ответ после команды и продолжение"))
}

@Test @MainActor func activitiesGroupAcrossCommentaryAndCollapseAfterCompletion() {
    let view = TranscriptScrollView()
    let items = [
        TranscriptItem(id: "user", kind: "user", text: "Проверь проект"),
        TranscriptItem(id: "a", kind: "activity", text: "Первая команда"),
        TranscriptItem(id: "comment", kind: "assistant", text: "Проверяю файлы"),
        TranscriptItem(id: "b", kind: "activity", text: "Вторая команда")
    ]
    view.update(items: items, conversationID: "t", followOutput: false, isWorking: true)
    // One status line: the running tool call with the turn timer; the group shows the count.
    #expect(view.transcript.string.contains("Действия Codex · 2"))
    #expect(view.transcript.string.contains("Вторая команда"))
    #expect(!view.transcript.string.contains("Первая команда"))
    #expect(view.transcript.string.contains("Проверяю файлы"))
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-action:a", at: 0)
    #expect(view.transcript.string.contains("1. Первая команда"))
    #expect(view.transcript.string.contains("2. Вторая команда"))
    view.update(items: items, conversationID: "t", followOutput: false, isWorking: false)
    #expect(view.transcript.string.contains("Действия Codex · 2"))
    #expect(!view.transcript.string.contains("Первая команда"))
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-action:a", at: 0)
    #expect(view.transcript.string.contains("Первая команда"))
    let next = items + [TranscriptItem(id: "user2", kind: "user", text: "Ещё запрос"), TranscriptItem(id: "c", kind: "activity", text: "Третья команда")]
    view.update(items: next, conversationID: "t", followOutput: false, isWorking: true)
    #expect(view.transcript.string.contains("Действия Codex · 2"))
    #expect(view.transcript.string.contains("Действия Codex · 1"))
    #expect(view.transcript.string.contains("Третья команда"))
    view.update(items: items, conversationID: "other", followOutput: false)
    #expect(!view.transcript.string.contains("Первая команда"))
}

@Test @MainActor func finishedTurnRerendersOnlyClosingRowsAndTheChangedTail() {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    let items = [
        TranscriptItem(id: "user", kind: "user", text: "Проверь проект"),
        TranscriptItem(id: "a", kind: "activity", text: "Первая команда"),
        TranscriptItem(id: "comment", kind: "assistant", text: "Проверяю файлы", phase: "commentary"),
        TranscriptItem(id: "b", kind: "activity", text: "Вторая команда"),
        TranscriptItem(id: "final", kind: "assistant", text: "Готово", phase: "final_answer")
    ]
    view.update(items: items, conversationID: "t", followOutput: false, isWorking: true)
    view.layoutSubtreeIfNeeded()
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-action:a", at: 0)
    #expect(view.transcript.string.contains("1. Первая команда"))
    let renders = view.renderCount
    view.update(items: items, conversationID: "t", followOutput: false, isWorking: false)
    // The open row closes and the final answer gains its copy control; the user message and the commentary keep their rendering.
    #expect(view.renderCount - renders == 2)
    #expect(!view.transcript.string.contains("Первая команда"))
    #expect(view.transcript.string.contains("Действия Codex · 2"))
    #expect(view.transcript.string.contains("Проверяю файлы"))
    #expect(view.transcript.string.contains("Готово"))
    let next = items + [TranscriptItem(id: "user2", kind: "user", text: "Ещё"),
                        TranscriptItem(id: "final2", kind: "assistant", text: "Второй итог", phase: "final_answer")]
    view.update(items: next, conversationID: "t", followOutput: false, isWorking: true)
    let before = view.renderCount
    view.update(items: next, conversationID: "t", followOutput: false, isWorking: false)
    // Nothing was open: only the final answer, whose copy control appears, is rendered again.
    #expect(view.renderCount - before == 1)
    #expect(view.transcript.string.contains("Второй итог"))
}

@Test @MainActor func activitySummaryRowKeepsToolBodiesOutOfTheTextUntilOpened() throws {
    let body = String(repeating: "{\"output\": \"очень длинный вывод инструмента\"}\n", count: 2_000)
    let items = [TranscriptItem(id: "u", kind: "user", text: "Запусти"),
                 TranscriptItem(id: "t1", kind: "activity", text: "Grep\n" + body),
                 TranscriptItem(id: "t2", kind: "activity", text: "Read\n" + body),
                 TranscriptItem(id: "a", kind: "assistant", text: "Готово")]
    let grouped = TranscriptScrollView.groupActivities(items, isWorking: false)
    let summary = try #require(grouped.items.first { $0.kind == "activity" })
    #expect(summary.phase == "Действия Codex · 2")
    #expect(!summary.text.contains("длинный вывод"))
    #expect(summary.text.utf8.count < 100)
    #expect(grouped.groups["t1"]?.map(\.id) == ["t1", "t2"])
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 500)
    view.update(items: items, conversationID: "t", followOutput: false)
    #expect(view.transcript.string.contains("Действия Codex · 2"))
    #expect(!view.transcript.string.contains("длинный вывод"))
    #expect(view.transcript.string.utf8.count < 200)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-action:t1", at: 0)
    #expect(view.transcript.string.contains("1. Grep\n" + body))
    #expect(view.transcript.string.contains("2. Read\n" + body))
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-action:t1", at: 0)
    #expect(!view.transcript.string.contains("длинный вывод"))
}

@Test @MainActor func composerReturnSubmitsAndShiftReturnInsertsNewline() throws {
    let editor = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 100))
    editor.isRichText = false
    editor.string = "Уточнение"
    editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
    var submissions = 0
    editor.onSubmit = { submissions += 1 }
    func enter(_ modifiers: NSEvent.ModifierFlags = [], repeated: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: repeated, keyCode: 36))
    }
    editor.keyDown(with: try enter())
    #expect(submissions == 1)
    #expect(editor.string == "Уточнение")
    editor.keyDown(with: try enter(.shift))
    #expect(submissions == 1)
    #expect(editor.string == "Уточнение\n")
    editor.keyDown(with: try enter(repeated: true))
    #expect(submissions == 1)
    editor.keyDown(with: try enter(.command))
    #expect(submissions == 2)
}

@Test func responseTimingPersistsAndLocalizes() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let timing = ResponseTiming(startedAt: Date(timeIntervalSince1970: 100), completedAt: Date(timeIntervalSince1970: 167))
    #expect(timing.label(language: .english) == "Worked for 1m 7s")
    #expect(timing.label(language: .russian) == "Работал 1 мин 7 с")
    #expect(ResponseTiming(startedAt: nil, completedAt: Date()).label(language: .english) == "Work finished")
    try await store.saveTiming(threadID: "t", turnID: "one", timing: timing)
    try await store.saveTiming(threadID: "t", turnID: "two", timing: timing)
    let restored = try await AppStore(file: folder.appendingPathComponent("state.sqlite")).loadTimings(threadID: "t")
    #expect(restored.count == 2)
    #expect(restored["one"] == timing)
    #expect(try await store.loadTimings(threadID: "other").isEmpty)
    var entries = [TranscriptItem(id: "c", kind: "assistant", text: "Commentary"), TranscriptItem(id: "a", kind: "assistant", text: "Answer")]
    ResponseTiming.apply(restored["one"], to: &entries)
    #expect(entries[0].timing == nil)
    #expect(entries[1].timing == timing)
    TranscriptItem.merge(TranscriptItem(id: "a", kind: "assistant", text: "Updated answer"), into: &entries)
    #expect(entries[1].timing == timing)
    try await store.saveDeletingChat(SavedState(), threadID: "t")
    #expect(try await store.loadTimings(threadID: "t").isEmpty)
}

@Test @MainActor func timedAnswerRendersWithQuietTimingHeaderAndFullWidth() throws {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 760, height: 400)
    let timing = ResponseTiming(startedAt: Date(timeIntervalSince1970: 100), completedAt: Date(timeIntervalSince1970: 167))
    let expectedStamp = L10n.date(timing.completedAt)
    func footerTimestamps(in storage: NSTextStorage) -> [(range: NSRange, text: String)] {
        var found: [(NSRange, String)] = []
        storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let attachment = value as? NSTextAttachment,
                  let cell = attachment.attachmentCell as? NSTextAttachmentCell,
                  storage.attribute(NSAttributedString.Key("ContextDeskMessageCopy"), at: range.location, effectiveRange: nil) as? Bool == true,
                  storage.attribute(.link, at: range.location, effectiveRange: nil) == nil else { return }
            found.append((range, cell.stringValue))
        }
        return found
    }

    view.update(items: [TranscriptItem(id: "a", kind: "assistant", text: "Готово. Ответ отделён от действий тонкой границей.\n\nDone. The answer has a clear header.", timing: timing)], conversationID: "t", followOutput: false)
    view.layoutSubtreeIfNeeded()
    #expect(view.transcript.string.contains(timing.label() + " ›"))
    #expect(!view.transcript.string.contains("Codex\n"))
    let storage = try #require(view.transcript.textStorage)
    let timingIndex = (storage.string as NSString).range(of: timing.label()).location
    #expect(timingIndex != NSNotFound)
    #expect(storage.attribute(.link, at: timingIndex, effectiveRange: nil) as? String == "contextdesk-metrics:a")
    #expect(storage.attribute(NSAttributedString.Key("ContextDeskMetricsPill"), at: timingIndex, effectiveRange: nil) == nil)
    // Footer row carries the hover-only date+time beside the copy control, without making the timestamp a copy link.
    let stamps = footerTimestamps(in: storage)
    #expect(stamps.count == 1)
    #expect(stamps.first?.text == "  " + expectedStamp)
    if let firstRange = stamps.first?.range {
        #expect(storage.attribute(.toolTip, at: firstRange.location, effectiveRange: nil) as? String == expectedStamp)
    }
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-metrics:a", at: 0)
    #expect(view.transcript.string.contains(timing.label() + " ▾"))
    #expect(view.transcript.string.contains(expectedStamp))

    // Multi-part turn: timing header stays on the first assistant item, while the final answer carries the hover footer timestamp.
    var commentary = TranscriptItem(id: "c", kind: "assistant", text: "Проверяю файлы.", phase: "commentary")
    let tool = TranscriptItem(id: "act", kind: "activity", text: "Read\n{\"file_path\":\"a.swift\"}")
    var finalAnswer = TranscriptItem(id: "f", kind: "assistant", text: "Итоговый ответ.", phase: "final_answer", timing: timing)
    let multi = [TranscriptItem(id: "u", kind: "user", text: "Проверь"), commentary, tool, finalAnswer]
    view.update(items: multi, conversationID: "t-multi", followOutput: false)
    let multiStorage = try #require(view.transcript.textStorage)
    let multiText = view.transcript.string
    #expect(multiText.components(separatedBy: timing.label() + " ›").count == 2)
    let multiStamps = footerTimestamps(in: multiStorage)
    #expect(multiStamps.count == 1)
    #expect(multiStamps.first?.text == "  " + expectedStamp)

    // Active turn: neither copy control nor footer timestamp appears before completion.
    commentary.timing = nil
    finalAnswer.timing = nil
    view.update(items: [TranscriptItem(id: "u", kind: "user", text: "Проверь"), commentary, finalAnswer],
                conversationID: "t-active", followOutput: false, isWorking: true)
    let activeStorage = try #require(view.transcript.textStorage)
    #expect(footerTimestamps(in: activeStorage).isEmpty)
    if let path = ProcessInfo.processInfo.environment["SWITCHBOARD_RENDER_PATH"] {
        view.drawsBackground = true
        view.backgroundColor = .windowBackgroundColor
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".timing.png"))
    }
}

@Test @MainActor func firstUserBubbleTopIsDrawnInABandAboveItsText() throws {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 760, height: 400)
    view.update(items: [TranscriptItem(id: "u", kind: "user", text: "посмотри сегодняшний поиск работы - утренний прогон\nтам было delivery unconfirmed")],
                conversationID: "t", followOutput: false)
    view.layoutSubtreeIfNeeded()
    let text = view.transcript, origin = text.textContainerOrigin
    let width = try #require(text.textContainer).containerSize.width
    // Only the bubble's overhang above the first line: no glyphs lie inside this rect.
    let band = NSRect(x: origin.x + width - 120, y: origin.y - 8, width: 80, height: 6)
    let bitmap = try #require(text.bitmapImageRepForCachingDisplay(in: band))
    text.cacheDisplay(in: band, to: bitmap)
    let color = try #require(bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
    #expect(color.alphaComponent > 0.9)
    let bubble = try #require(DeskPalette.ns.outgoingBubble.usingColorSpace(.deviceRGB))
    #expect(abs(color.redComponent - bubble.redComponent) < 0.03)
}

@Test @MainActor func copyMessageWritesOnlyItsFullSourceTextAndTracksUpdates() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let view = TranscriptScrollView(pasteboard: pasteboard)
    view.frame = NSRect(x: 0, y: 0, width: 600, height: 500)
    let body = "  Полный ответ 👋\n\n**Текст** и [ссылка](https://example.com)\n```swift\nlet n = 1\n```\n"
    var items = [TranscriptItem(id: "u", kind: "user", text: "Мой вопрос"),
                 TranscriptItem(id: "comment", kind: "assistant", text: "Проверяю"),
                 TranscriptItem(id: "tool", kind: "activity", text: "Служебный вывод"),
                 TranscriptItem(id: "answer", kind: "assistant", text: body,
                    timing: ResponseTiming(startedAt: Date(timeIntervalSince1970: 100), completedAt: Date(timeIntervalSince1970: 167)))]
    view.update(items: items, conversationID: "copy", followOutput: false)
    let storage = try #require(view.transcript.textStorage)
    var copyLinks: [String] = []
    storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
        if let value = value as? String, value.hasPrefix("contextdesk-copy:") { copyLinks.append(value) }
    }
    #expect(copyLinks == ["contextdesk-copy:u", "contextdesk-copy:answer"])
    var icons = 0
    storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        // Code blocks carry their own copy control; count message copy icons only (skip footer timestamp attachments).
        guard let attachment = value as? NSTextAttachment,
              storage.attribute(NSAttributedString.Key("ContextDeskMessageCopy"), at: range.location, effectiveRange: nil) != nil,
              (storage.attribute(.link, at: range.location, effectiveRange: nil) as? String)?.hasPrefix("contextdesk-copy:") == true else { return }
        // Message copy icons are drawn by a hover cell; they stay in place and clickable.
        #expect(attachment.image != nil || (attachment.attachmentCell as? NSCell)?.image != nil)
        #expect(storage.attribute(.toolTip, at: range.location, effectiveRange: nil) as? String ==
            L10n.text("Скопировать полный текст сообщения", "Copy the full message text"))
        icons += 1
    }
    #expect(icons == 2)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-metrics:comment", at: 0)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:answer", at: 0)
    #expect(pasteboard.string(forType: .string) == body)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:u", at: 0)
    #expect(pasteboard.string(forType: .string) == "Мой вопрос")
    items[3].text += "Продолжение"
    view.update(items: items, conversationID: "copy", followOutput: false)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:answer", at: 0)
    #expect(pasteboard.string(forType: .string) == body + "Продолжение")
    let changes = pasteboard.changeCount
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:comment", at: 0)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:tool", at: 0)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:unknown", at: 0)
    #expect(pasteboard.changeCount == changes)
    if let path = ProcessInfo.processInfo.environment["SWITCHBOARD_RENDER_PATH"] {
        view.drawsBackground = true; view.backgroundColor = .windowBackgroundColor
        view.layoutSubtreeIfNeeded()
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".copy.png"))
    }
    view.update(items: [], conversationID: "other", followOutput: false)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:answer", at: 0)
    #expect(pasteboard.changeCount == changes)
}

@Test @MainActor func assistantCopyAppearsOnlyOnceAfterFinalResponse() throws {
    let view = TranscriptScrollView()
    var items = [TranscriptItem(id: "c1", kind: "assistant", text: "Начинаю", phase: "commentary"),
                 TranscriptItem(id: "tool", kind: "activity", text: "Проверка"),
                 TranscriptItem(id: "c2", kind: "assistant", text: "Проверяю", phase: "commentary")]
    func copyLinks() throws -> [String] {
        let storage = try #require(view.transcript.textStorage)
        var links: [String] = []
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if let value = value as? String, value.hasPrefix("contextdesk-copy:") { links.append(value) }
        }
        return links
    }
    view.update(items: items, conversationID: "t", followOutput: false, isWorking: true)
    #expect(try copyLinks().isEmpty)
    items.append(TranscriptItem(id: "final", kind: "assistant", text: "Итог", phase: "final_answer"))
    view.update(items: items, conversationID: "t", followOutput: false, isWorking: true)
    #expect(try copyLinks().isEmpty)
    view.update(items: items, conversationID: "t", followOutput: false)
    #expect(try copyLinks() == ["contextdesk-copy:final"])
    items += [TranscriptItem(id: "u", kind: "user", text: "Дальше"),
              TranscriptItem(id: "next", kind: "assistant", text: "Работаю", phase: "commentary")]
    view.update(items: items, conversationID: "t", followOutput: false, isWorking: true)
    #expect(try copyLinks() == ["contextdesk-copy:final", "contextdesk-copy:u"])
    view.update(items: items, conversationID: "t", followOutput: false)
    #expect(try copyLinks() == ["contextdesk-copy:final", "contextdesk-copy:u"])
    view.update(items: [TranscriptItem(id: "old1", kind: "assistant", text: "Старый прогресс"),
                       TranscriptItem(id: "old2", kind: "assistant", text: "Старый итог")], conversationID: "history", followOutput: false)
    #expect(try copyLinks() == ["contextdesk-copy:old2"])
}

@Test @MainActor func copyFeedbackConfirmsSuccessThenResetsWithoutChangingClipboard() async throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let view = TranscriptScrollView(pasteboard: pasteboard)
    view.frame = NSRect(x: 0, y: 0, width: 500, height: 400)
    let items = [TranscriptItem(id: "u", kind: "user", text: "Вопрос"),
                 TranscriptItem(id: "a", kind: "assistant", text: "Ответ")]
    view.update(items: items, conversationID: "t", followOutput: false)
    let copied = L10n.text("Скопировано", "Copied")
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:a", at: 0)
    #expect(view.transcript.string.contains(copied))
    #expect(pasteboard.string(forType: .string) == "Ответ")
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:u", at: 0)
    #expect(view.transcript.string.components(separatedBy: copied).count - 1 == 1)
    #expect(pasteboard.string(forType: .string) == "Вопрос")
    #expect(await eventually { !view.transcript.string.contains(copied) })
    #expect(pasteboard.string(forType: .string) == "Вопрос")
    #expect(view.transcript.string.contains("Ответ"))
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:a", at: 0)
    view.update(items: items, conversationID: "other", followOutput: false)
    #expect(!view.transcript.string.contains(copied))
    #expect(pasteboard.string(forType: .string) == "Ответ")
}

@Test @MainActor func quotedReplyCardsCopyOnlyTheirVisibleText() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let view = TranscriptScrollView(pasteboard: pasteboard)
    view.frame = NSRect(x: 0, y: 0, width: 620, height: 700)
    let source = "Можно ответить так:\n\n> Hi Elina,\n>\n> Спасибо за разговор 👋.\n> Could you please confirm the details before we proceed with the submission?\n>\n> Best regards,\n> Daniil\n\nВторой вариант:\n\n> Короткий ответ.\n\n```text\n> literal code\n```"
    var items = [TranscriptItem(id: "reply", kind: "assistant", text: source)]
    view.update(items: items, conversationID: "quotes", followOutput: false)
    let storage = try #require(view.transcript.textStorage)
    func controls() -> [(Int, String)] {
        var result: [(Int, String)] = []
        // Another chat brings its own storage; the shown one is read each time.
        guard let storage = view.transcript.textStorage else { return result }
        storage.enumerateAttribute(NSAttributedString.Key("ContextDeskQuoteCopy"), in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if let body = value as? String { result.append((range.location, body)) }
        }
        return result
    }
    #expect(controls().count == 2)
    #expect(storage.string.contains("> literal code"))
    #expect(!storage.string.contains("> Hi Elina"))
    #expect(!view.transcript.isEditable && view.transcript.isSelectable)
    let first = try #require(controls().first)
    let icon = try #require(storage.attribute(.attachment, at: first.0, effectiveRange: nil) as? NSTextAttachment)
    #expect(icon.image != nil)
    #expect(icon.bounds.size == NSSize(width: 14, height: 14))
    #expect(storage.attributedSubstring(from: NSRange(location: first.0, length: 12)).string.contains(L10n.text("Копировать", "Copy")))
    #expect(storage.attribute(.toolTip, at: first.0, effectiveRange: nil) as? String ==
            L10n.text("Скопировать текст блока", "Copy the block text"))
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-quote-copy", at: first.0)
    #expect(pasteboard.string(forType: .string) == "Hi Elina,\n\nСпасибо за разговор 👋.\nCould you please confirm the details before we proceed with the submission?\n\nBest regards,\nDaniil")
    #expect(storage.string.contains(L10n.text("Скопировано", "Copied")))
    let second = try #require(controls().last)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-quote-copy", at: second.0)
    #expect(pasteboard.string(forType: .string) == "Короткий ответ.")
    let changeCount = pasteboard.changeCount
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-quote-copy", at: 0)
    #expect(pasteboard.changeCount == changeCount)
    for width in [620.0, 340.0] {
        view.frame.size.width = width
        view.layoutSubtreeIfNeeded()
        let manager = try #require(view.transcript.layoutManager)
        let container = try #require(view.transcript.textContainer)
        manager.ensureLayout(for: container)
        #expect(manager.usedRect(for: container).maxX <= container.containerSize.width + 1)
        if let path = ProcessInfo.processInfo.environment["SWITCHBOARD_RENDER_PATH"] {
            view.drawsBackground = true; view.backgroundColor = .windowBackgroundColor
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + ".quote-\(Int(width)).png"))
        }
    }
    items[0].text = "> Updated reply"
    view.update(items: items, conversationID: "quotes", followOutput: false)
    #expect(controls().count == 1)
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-quote-copy", at: try #require(controls().first).0)
    #expect(pasteboard.string(forType: .string) == "Updated reply")
    view.update(items: [TranscriptItem(id: "u", kind: "user", text: "> user content")], conversationID: "other", followOutput: false)
    #expect(controls().isEmpty)
}

@Test @MainActor func claudeTranscriptPreservesAgentInLiveAndPortableHistory() async {
    let cases: [(AgentConnectionID, String)] = [
        (.appClaude, "Claude"),
        (AgentIntegrationFactory.antigravityProfile.connection, "Antigravity"),
        (AgentConnectionID(agent: AgentID(rawValue: "gemini-cli"), id: UUID()), "Gemini"),
        (AgentConnectionID(agent: AgentID(rawValue: "other"), id: UUID()), "other"),
    ]
    for (connection, expected) in cases {
        let source = AgentSessionReference(connection: connection, nativeID: "fixture")
        let snapshot = AgentTranscriptSnapshot(conversation: ConversationID(expected), source: source,
            revision: "r1", capturedAt: Date(), completeness: .partial,
            items: [.init(id: "assistant", kind: .assistant, text: "\(expected) answer"),
                    .init(id: "tool", kind: .activity, text: "Read file")])
        let items = LocalHistory.items(snapshot)
        #expect(items.allSatisfy { $0.agentName == expected })
        let view = TranscriptScrollView()
        view.update(items: items, conversationID: expected, followOutput: false)
        #expect(view.transcript.string.contains(expected))
        #expect(!view.transcript.string.contains("Codex"))
    }
    // Live items emitted without an explicit agentName (ACP adapters) inherit the connection's name.
    let antigravity = AgentIntegrationFactory.antigravityProfile.connection
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = DeskModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")), summaryResources: nil)
    let session = AgentSessionReference(connection: antigravity, nativeID: "native-1")
    let chat = Chat(session: session, projectID: UUID(), title: "Antigravity", model: "gemini-4-neon")
    model.state.chats = [chat]; model.chatID = chat.id
    let activity = TranscriptItem(id: "t1:tool:1", kind: "activity", text: "ls -la")
    await model.receive(AgentEvent(session: session, payload: .item(activity)), from: antigravity)
    #expect(model.items.last?.agentName == "Antigravity")
    let view = TranscriptScrollView()
    view.update(items: model.items, conversationID: chat.id, followOutput: false)
    #expect(view.transcript.string.contains("Действия Antigravity · 1") || view.transcript.string.contains("Antigravity actions · 1"))
    #expect(!view.transcript.string.contains("Codex"))
}

@Test func runningActivityShowsToolCallsAsReadableLines() {
    #expect(TranscriptScrollView.activityHeadline("Bash\n{\n  \"command\" : \"cd \\/tmp && ls\",\n  \"timeout\" : 5\n}") == "Bash · cd /tmp && ls")
    #expect(TranscriptScrollView.activityHeadline("Read\n{\"file_path\": \"/a/b.swift\"}") == "Read · /a/b.swift")
    #expect(TranscriptScrollView.activityHeadline("TodoWrite\n{\"todos\": []}") == "TodoWrite")
    #expect(TranscriptScrollView.activityHeadline("Вторая команда\nвывод") == "Вторая команда вывод")
    #expect(TranscriptScrollView.activityHeadline(String(repeating: "x", count: 200)).count == 120)
    // Capped (record time) and reduced (archive time) bodies keep the same headline.
    let call = TranscriptItem(id: "w", kind: "activity", text: "Write\n{\"content\": \"\(String(repeating: "x", count: 40_000))\", \"file_path\": \"/a/b.swift\"}")
    let capped = ActivityRetention.cap(call)
    #expect(capped.text.utf8.count < call.text.utf8.count && TranscriptScrollView.activityHeadline(capped.text) == "Write · /a/b.swift")
    let reduced = ActivityRetention.reduce([capped, TranscriptItem(id: "w:result", kind: "activity", text: "File written\nok")])
    #expect(TranscriptScrollView.activityHeadline(reduced[0].text) == "Write · /a/b.swift")
    #expect(TranscriptScrollView.activityHeadline(reduced[1].text) == "File written ok")
    #expect(reduced[1].text == "File written ok\n#activity tool=Write output=15")
}

@Test @MainActor func agentMessagesInOneTurnAreSeparatedByOneBlankLine() {
    let view = TranscriptScrollView()
    view.update(items: [
        TranscriptItem(id: "u", kind: "user", text: "Сделай"),
        TranscriptItem(id: "c1", kind: "assistant", text: "Первая заметка.", phase: "commentary"),
        TranscriptItem(id: "c2", kind: "assistant", text: "Вторая заметка.\n", phase: "commentary"),
        TranscriptItem(id: "f", kind: "assistant", text: "Итог.", phase: "final_answer")
    ], conversationID: "gap", followOutput: false)
    #expect(view.transcript.string.contains("Первая заметка.\n\nВторая заметка.\n\nИтог."))
}

@Test @MainActor func composerHeightFollowsTextAndShrinksWhenCleared() async throws {
    let editor = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
    editor.isRichText = false; editor.font = .systemFont(ofSize: 14)
    editor.isVerticallyResizable = true; editor.textContainer?.widthTracksTextView = true
    var heights: [CGFloat] = []
    editor.onContentHeight = { heights.append($0) }
    // Reports are delivered on the main queue, after AppKit layout.
    editor.string = Array(repeating: "Строка", count: 6).joined(separator: "\n"); editor.reportContentHeight()
    #expect(await eventually { (heights.last ?? 0) > 80 })
    // The frame of a scrolled editor keeps its viewport height; the report must not.
    editor.setFrameSize(NSSize(width: 300, height: 200))
    editor.string = ""; editor.reportContentHeight()
    #expect(await eventually { (heights.last ?? .infinity) < 30 })
}

@Test @MainActor func composerReportsHeightSynchronouslyAfterInsertedText() throws {
    let editor = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 22))
    editor.isRichText = false; editor.font = .systemFont(ofSize: 14)
    editor.isVerticallyResizable = true; editor.textContainer?.widthTracksTextView = true
    var heights: [CGFloat] = []
    editor.onContentHeight = { heights.append($0) }
    // Dictation and paste insert text; the viewport must be able to grow before the next frame.
    editor.insertText(Array(repeating: "Длинная продиктованная строка", count: 8).joined(separator: " "),
                      replacementRange: NSRange(location: 0, length: 0))
    #expect((heights.last ?? 0) > 60)
}

@Test @MainActor func zoomedTranscriptWidthDoesNotOscillateWhileStreaming() throws {
    // Under magnification the autoresizing width (unmagnified clip width) and the
    // document-point width used to reset each other on every pass, an endless layout loop.
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let model = DeskModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")))
    model.authenticated = true
    model.codexModels = [CodexModel(id: "gpt-5.4", displayName: "GPT-5.4")]
    model.state.model = "gpt-5.4"
    model.items = (0..<10).flatMap { index in
        [TranscriptItem(id: "u\(index)", kind: "user", text: "Вопрос \(index)"),
         TranscriptItem(id: "a\(index)", kind: "assistant", text: String(repeating: "Ответ с `кодом`. ", count: 60))]
    }
    let host = NSHostingView(rootView: ChatView(model: model))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 800), styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = host
    func settle() { for _ in 0..<3 { window.layoutIfNeeded(); window.displayIfNeeded() } }
    settle()
    func find(_ view: NSView) -> TranscriptScrollView? { (view as? TranscriptScrollView) ?? view.subviews.lazy.compactMap(find).first }
    let scroll = try #require(find(host))
    let editor = try #require(scroll.documentView)
    InterfaceZoom.shared.set(1.1)
    defer { InterfaceZoom.shared.set(1); UserDefaults.standard.removeObject(forKey: InterfaceZoom.preferenceKey) }
    settle()
    var widths: [CGFloat] = []
    editor.postsFrameChangedNotifications = true
    let token = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: editor, queue: nil) { _ in
        MainActor.assumeIsolated { widths.append(editor.frame.width) }
    }
    defer { NotificationCenter.default.removeObserver(token) }
    for step in 0..<5 {
        model.items.append(TranscriptItem(id: "s\(step)", kind: "assistant", text: String(repeating: "Поток ", count: 30)))
        settle()
    }
    #expect(scroll.magnification == 1.1)
    #expect(abs(editor.frame.width - scroll.contentView.bounds.width) < 0.5)
    #expect(widths.allSatisfy { abs($0 - scroll.contentView.bounds.width) < 0.5 })
}

@Test @MainActor func bareAddressesKeepTheirMarkdownCharacters() throws {
    func links(_ text: String) -> (shown: String, links: [String]) {
        let rendered = TranscriptLinks.render(text, attributes: [:])
        var found: [String] = []
        rendered.enumerateAttribute(.link, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
            if let url = value as? URL { found.append(url.absoluteString) }
        }
        return (rendered.string, found)
    }
    // The address itself, with Markdown characters inside.
    for url in ["https://example.com/_a_/b_c_d", "https://example.com/*a*/b", "https://example.com/~~a~~/b", "http://localhost:8080/__init__.py",
                "https://en.wikipedia.org/wiki/Swift_(programming_language)", "https://example.com/a?x=1&y=_z_#frag"] {
        #expect(links(url) == (url, [url]))
        for tail in [".", ",", ";", ":", "!", "?", ")", "]", ")."] { #expect(links("(см. \(url)\(tail) дальше") == ("(см. \(url)\(tail) дальше", [url])) }
    }
    #expect(links("**https://example.com/a_b** и [https://example.com/c_d]") == ("https://example.com/a_b и [https://example.com/c_d]",
                                                                               ["https://example.com/a_b", "https://example.com/c_d"]))
    // Left as written: code, links and autolinks.
    for text in ["`https://example.com/_a_`", "``a ` https://example.com/_a_``", "```\nhttps://example.com/_a_\n```", "[текст](https://example.com/_a_)",
                 "[https://example.com](https://example.com/b)", "[![x](https://example.com/i.png)](https://example.com/b)",
                 "<https://example.com/_a_>", #"<a href="https://example.com/_a_">"#, "https://", "https://…"] {
        #expect(TranscriptLinks.protectBareURLs(text) == text)
    }
    #expect(links("`https://example.com/_a_`") == ("https://example.com/_a_", []))
    #expect(links("[текст](https://example.com/_a_)") == ("текст", ["https://example.com/_a_"]))
    #expect(links("<https://example.com/_a_>") == ("https://example.com/_a_", ["https://example.com/_a_"]))
}
