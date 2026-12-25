import AppKit
import Testing
import ContextCore
@testable import ContextTranscript

@MainActor private func renderedView(_ text: String, width: CGFloat = 760, height: CGFloat = 900, project: String? = nil,
                                     pasteboard: NSPasteboard? = nil) -> TranscriptScrollView {
    let view = pasteboard.map { TranscriptScrollView(pasteboard: $0) } ?? TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: width, height: height)
    view.update(items: [TranscriptItem(id: "answer", kind: "assistant", text: text)], conversationID: "markdown",
                followOutput: false, projectPath: project)
    view.layoutSubtreeIfNeeded()
    return view
}

@MainActor private func location(of text: String, in view: TranscriptScrollView) -> Int {
    (view.transcript.string as NSString).range(of: text).location
}

@MainActor private func links(in view: TranscriptScrollView, prefix: String) -> [(Int, String)] {
    let storage = view.transcript.textStorage!
    var result: [(Int, String)] = []
    storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        if let value = value as? String, value.hasPrefix(prefix) { result.append((range.location, value)) }
    }
    return result
}

@MainActor private func writeRender(_ view: TranscriptScrollView, name: String) throws {
    guard let directory = ProcessInfo.processInfo.environment["SWITCHBOARD_MARKDOWN_RENDER_DIR"] else { return }
    view.drawsBackground = true
    view.backgroundColor = .textBackgroundColor
    let manager = try #require(view.transcript.layoutManager)
    manager.ensureLayout(for: try #require(view.transcript.textContainer))
    view.frame.size.height = min(4000, view.transcript.frame.height + 10)
    view.layoutSubtreeIfNeeded()
    let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
    view.cacheDisplay(in: view.bounds, to: bitmap)
    try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
}

private let sampleAnswer = """
# План работ

Короткое вступление с **жирным**, *курсивом*, ~~зачёркнутым~~, ==выделенным== текстом и `inline code`.
Ссылка на [документацию](https://developer.apple.com/documentation/appkit) и сноска[^1].

## Шаги

1. Подготовить окружение
2. Собрать проект
   - проверить `swift build`
   - [x] тесты зелёные
   - [ ] обновить документацию
10. Десятый пункт

---

> [!WARNING]
> Не запускайте миграцию без резервной копии.

> [!TIP] Подсказка
> Используйте `--filter` для выборочных тестов.

```swift
import AppKit

/// Пример
struct Card: View {
    let title = "Hello" // comment
    var count = 42
}
```

```console
$ swift build
Compiling ContextDesk
$ swift test
```

```diff
@@ -1,3 +1,3 @@
 unchanged
-removed line
+added line
```

| Сервис | Запросов | Доля |
| --- | --- | --- |
| API | 1 200 | 54% |
| Web | 980 | 44% |
| CLI | 40 | 2% |

> Готовый текст письма.
>
> С уважением,
> Даниил

<details>
<summary>Подробности</summary>

Скрытый текст.
</details>

[^1]: Текст сноски.
"""

@Test @MainActor func answerMarkdownRendersBlocksWithoutMarkup() throws {
    let view = renderedView(sampleAnswer)
    let string = view.transcript.string
    for markup in ["# План", "## Шаги", "**жирным**", "~~зач", "==выдел", "[^1]", "> [!WARNING]", "```", "| --- |", "<details>", "- [x]"] {
        #expect(!string.contains(markup), "Markup leaked: \(markup)")
    }
    for text in ["План работ", "Шаги", "жирным", "выделенным", "Подготовить окружение", "Десятый пункт", "Внимание",
                 "Подсказка", "import AppKit", "swift build", "added line", "Сервис", "Готовый текст письма.", "Подробности", "Текст сноски."] {
        #expect(string.contains(text), "Missing: \(text)")
    }
    #expect(!string.contains("Скрытый текст."))
    let storage = try #require(view.transcript.textStorage)
    let heading = location(of: "План работ", in: view)
    #expect((storage.attribute(.font, at: heading, effectiveRange: nil) as? NSFont)?.pointSize == 21)
    let bold = location(of: "жирным", in: view)
    #expect((storage.attribute(.font, at: bold, effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits.contains(.bold) == true)
    #expect(storage.attribute(.strikethroughStyle, at: location(of: "зачёркнутым", in: view), effectiveRange: nil) != nil)
    #expect(storage.attribute(.textHighlight, at: location(of: "выделенным", in: view), effectiveRange: nil) != nil)
    #expect(storage.attribute(.backgroundColor, at: location(of: "выделенным", in: view), effectiveRange: nil) == nil)
    // Keywords are colored, numbers right-aligned in tables.
    let keyword = location(of: "struct", in: view)
    #expect(storage.attribute(.foregroundColor, at: keyword, effectiveRange: nil) as? NSColor == TranscriptMarkdown.color(.keyword))
    let number = location(of: "1 200", in: view)
    #expect((storage.attribute(.paragraphStyle, at: number, effectiveRange: nil) as? NSParagraphStyle)?.alignment == .right)
    // Ten-line code blocks would be numbered; this six-line one is not.
    var numbers = 0
    storage.enumerateAttribute(.codeLineNumber, in: NSRange(location: 0, length: storage.length)) { value, _, _ in if value != nil { numbers += 1 } }
    #expect(numbers == 0)
    for width: CGFloat in [760, 380] {
        view.frame.size.width = width
        view.layoutSubtreeIfNeeded()
        let manager = try #require(view.transcript.layoutManager)
        let container = try #require(view.transcript.textContainer)
        manager.ensureLayout(for: container)
        #expect(manager.usedRect(for: container).maxX <= container.containerSize.width + 1)
        try writeRender(view, name: "markdown-\(Int(width))")
    }
}

@Test @MainActor func codeTableAndSectionControlsCopyTheirOwnSource() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let view = renderedView(sampleAnswer, pasteboard: pasteboard)
    let storage = try #require(view.transcript.textStorage)
    var controls: [(Int, String)] = []
    storage.enumerateAttribute(.blockCopy, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        if let text = value as? String { controls.append((range.location, text)) }
    }
    let texts = controls.map(\.1)
    #expect(texts.contains("import AppKit\n\n/// Пример\nstruct Card: View {\n    let title = \"Hello\" // comment\n    var count = 42\n}"))
    #expect(texts.contains("swift build\nswift test"))
    var sectionCount = 0
    storage.enumerateAttribute(.sectionCopyIndex, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
        if value is Int { sectionCount += 1 }
    }
    #expect(sectionCount > 0)
    var copiedSections: [String] = []
    for nth in 0..<sectionCount {
        var locations: [Int] = []
        storage.enumerateAttribute(.sectionCopyIndex, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            if value is Int { locations.append(range.location) }
        }
        _ = view.textView(view.transcript, clickedOnLink: "contextdesk-block-copy", at: locations[nth])
        if let text = pasteboard.string(forType: .string) { copiedSections.append(text) }
    }
    #expect(copiedSections.contains { $0.hasPrefix("## Шаги\n\n1. Подготовить") && $0.contains("10. Десятый пункт") })
    // Re-locate after copy feedback shifted character offsets.
    var updatedControls: [(Int, String)] = []
    storage.enumerateAttribute(.blockCopy, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        if let text = value as? String { updatedControls.append((range.location, text)) }
    }
    let console = try #require(updatedControls.first { $0.1 == "swift build\nswift test" })
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-block-copy", at: console.0)
    #expect(pasteboard.string(forType: .string) == "swift build\nswift test")
    #expect(view.transcript.string.contains(L10n.text("Скопировано", "Copied")))

    let tsv = try #require(links(in: view, prefix: "contextdesk-table:tsv").first)
    _ = view.textView(view.transcript, clickedOnLink: tsv.1, at: tsv.0)
    #expect(pasteboard.string(forType: .string) == "Сервис\tЗапросов\tДоля\nAPI\t1 200\t54%\nWeb\t980\t44%\nCLI\t40\t2%")
    let markdown = try #require(links(in: view, prefix: "contextdesk-table:md").first)
    _ = view.textView(view.transcript, clickedOnLink: markdown.1, at: markdown.0)
    #expect(pasteboard.string(forType: .string)?.hasPrefix("| Сервис | Запросов | Доля |\n| --- | --- | --- |") == true)
    // The whole-message copy still copies the original source.
    _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:answer", at: 0)
    #expect(pasteboard.string(forType: .string) == sampleAnswer)
}

@Test @MainActor func longCodeCollapsesWithNumbersAndDetailsExpand() throws {
    let code = (1...40).map { "line \($0)" }.joined(separator: "\n")
    let view = renderedView("```python\n\(code)\n```\n\n<details><summary>More</summary>\nHidden body\n</details>")
    let storage = try #require(view.transcript.textStorage)
    #expect(view.transcript.string.contains("line 20"))
    #expect(!view.transcript.string.contains("line 21"))
    #expect(view.transcript.string.contains(L10n.text("Показать ещё 20 строк", "Show 20 more lines")))
    var numbers: [Int] = []
    storage.enumerateAttribute(.codeLineNumber, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
        if let value = value as? Int { numbers.append(value) }
    }
    #expect(numbers == Array(1...20))
    let toggles = links(in: view, prefix: "contextdesk-toggle:")
    #expect(toggles.count == 2)
    _ = view.textView(view.transcript, clickedOnLink: toggles[0].1, at: toggles[0].0)
    #expect(view.transcript.string.contains("line 40"))
    #expect(view.transcript.string.contains(L10n.text("Свернуть", "Collapse")))
    let details = try #require(links(in: view, prefix: "contextdesk-toggle:").last)
    _ = view.textView(view.transcript, clickedOnLink: details.1, at: details.0)
    #expect(view.transcript.string.contains("Hidden body"))
    // Copy keeps all 40 lines even while collapsed.
    var copied: String?
    storage.enumerateAttribute(.blockCopy, in: NSRange(location: 0, length: storage.length)) { value, _, _ in copied = copied ?? value as? String }
    #expect(copied == code)
}

@Test @MainActor func fileReferencesBecomeChipsOnlyWhenTheFileExists() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("md-links-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("Sources/View.swift")
    try "let x = 1".write(to: file, atomically: true, encoding: .utf8)
    let text = "Правка в Sources/View.swift:12 и `Sources/View.swift`, нет файла Sources/Missing.swift, "
        + "ссылка [\(file.path):3](\(file.path):3) и сайт https://example.com/very/long/path/that/keeps/going/and/going/on"
    let view = renderedView(text, project: directory.path)
    let storage = try #require(view.transcript.textStorage)
    var fileLinks: [(String, URL)] = []
    storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        guard let url = value as? URL, url.isFileURL else { return }
        fileLinks.append(((storage.string as NSString).substring(with: range), url))
    }
    #expect(fileLinks.count == 3)
    #expect(fileLinks.allSatisfy { $0.1.standardizedFileURL.path == file.standardizedFileURL.path })
    #expect(fileLinks.contains { $0.0.hasSuffix("Sources/View.swift:12") })
    #expect(fileLinks.contains { $0.0.hasSuffix("View.swift:3") && !$0.0.contains("/") })
    #expect(!view.transcript.string.contains(directory.path))
    #expect(storage.attribute(.link, at: location(of: "Missing.swift", in: view), effectiveRange: nil) == nil)
    // A long bare URL stays complete in the rendered text and opens the full address.
    let fullURL = "https://example.com/very/long/path/that/keeps/going/and/going/on"
    let site = location(of: fullURL, in: view)
    try #require(site != NSNotFound)
    #expect(!view.transcript.string.contains("example.com/very/long/…"))
    #expect((storage.attribute(.link, at: site, effectiveRange: nil) as? URL)?.absoluteString == fullURL)
    // Without a project, relative paths stay text.
    let plain = renderedView("Sources/View.swift:12")
    #expect(plain.transcript.textStorage?.attribute(.link, at: 0, effectiveRange: nil) == nil)
    try writeRender(view, name: "markdown-links")
}

@Test @MainActor func linkContextMenuOffersOpenCopyAndReveal() throws {
    let view = renderedView("Docs: [Apple](https://apple.com) and [file](/tmp)")
    let storage = try #require(view.transcript.textStorage)
    let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    let web = try #require(view.textView(view.transcript, menu: NSMenu(), for: event, at: location(of: "Apple", in: view)))
    #expect(web.items.map(\.title).prefix(2) == [L10n.text("Открыть ссылку", "Open Link"), L10n.text("Скопировать ссылку", "Copy Link")])
    let fileIndex = location(of: "file", in: view)
    #expect((storage.attribute(.link, at: fileIndex, effectiveRange: nil) as? URL)?.isFileURL == true)
    let file = try #require(view.textView(view.transcript, menu: NSMenu(), for: event, at: fileIndex))
    #expect(file.items.map(\.title).contains(L10n.text("Показать в Finder", "Show in Finder")))
    let text = try #require(view.textView(view.transcript, menu: NSMenu(), for: event, at: location(of: "Docs", in: view)))
    #expect(text.items.isEmpty)
}

@Test @MainActor func fileLinkMenuCopiesRelativeAndAbsolutePaths() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("md-paths-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("Sources/View.swift")
    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
    try "struct View {}".write(to: file, atomically: true, encoding: .utf8)
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let view = renderedView("См. Sources/View.swift:12 и [tmp](/tmp)", project: directory.path, pasteboard: pasteboard)
    let event = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    func run(_ menu: NSMenu, _ title: String) throws -> String? {
        let item = try #require(menu.items.first { $0.title == title })
        _ = (item.target as AnyObject?)?.perform(item.action, with: item)
        return pasteboard.string(forType: .string)
    }
    let relativeTitle = L10n.text("Скопировать относительный путь", "Copy Relative Path")
    let absoluteTitle = L10n.text("Скопировать абсолютный путь", "Copy Absolute Path")
    let menu = try #require(view.textView(view.transcript, menu: NSMenu(), for: event, at: location(of: "View.swift", in: view)))
    #expect(try run(menu, relativeTitle) == "Sources/View.swift")
    #expect(try run(menu, absoluteTitle).map { URL(fileURLWithPath: $0).standardizedFileURL.path } == file.standardizedFileURL.path)
    // Files outside the project offer only the absolute path.
    let outside = try #require(view.textView(view.transcript, menu: NSMenu(), for: event, at: location(of: "tmp", in: view)))
    #expect(!outside.items.contains { $0.title == relativeTitle })
    #expect(try run(outside, absoluteTitle) == "/tmp")
    #expect(TranscriptScrollView.relativePath("/a/b", project: "/a/b") == nil)
    #expect(TranscriptScrollView.relativePath("/a/bc/d", project: "/a/b") == nil)
    #expect(TranscriptScrollView.relativePath("/a/b/c/d.swift", project: "/a/b/") == "c/d.swift")
}

@Test @MainActor func manyWebLinksAddACollapsedSourcesList() throws {
    let text = "См. [один](https://a.example/1), [два](https://b.example/2), https://c.example/3 и снова [один](https://a.example/1).\n```\nhttps://code.example\n```"
    #expect(TranscriptMarkdown.webSources(in: text).map(\.url.host) == ["a.example", "b.example", "c.example"])
    let view = renderedView(text)
    let title = L10n.text("Источники · 3", "Sources · 3")
    #expect(view.transcript.string.contains(title))
    #expect(!view.transcript.string.contains("b.example —"))
    let toggle = try #require(links(in: view, prefix: "contextdesk-toggle:").last)
    _ = view.textView(view.transcript, clickedOnLink: toggle.1, at: toggle.0)
    #expect(view.transcript.string.contains("b.example — два"))
    #expect(!renderedView("Одна [ссылка](https://a.example)").transcript.string.contains(title))
}

@Test @MainActor func streamingAnswerGetsItsSourcesWhenItStopsGrowing() {
    let text = "См. [один](https://a.example/1), [два](https://b.example/2) и https://c.example/3."
    let title = L10n.text("Источники · 3", "Sources · 3")
    #expect(TranscriptMarkdown.mayHaveSources(text))
    #expect(!TranscriptMarkdown.mayHaveSources("Только https://a.example и www.b.example"))
    let view = TranscriptScrollView()
    let question = TranscriptItem(id: "q", kind: "user", text: "Найди")
    var items = [question, TranscriptItem(id: "a", kind: "assistant", text: text)]
    view.update(items: items, conversationID: "s", followOutput: true, isWorking: true)
    #expect(!view.transcript.string.contains(title))
    // A tool call follows: the answer above no longer grows and shows its sources.
    items.append(TranscriptItem(id: "t", kind: "activity", text: "Read file"))
    view.update(items: items, conversationID: "s", followOutput: true, isWorking: true)
    #expect(view.transcript.string.contains(title))
    // A streamed final answer gets them when the turn finishes.
    items.append(TranscriptItem(id: "b", kind: "assistant", text: text.replacingOccurrences(of: ".example", with: ".test"), phase: "final_answer"))
    view.update(items: items, conversationID: "s", followOutput: true, isWorking: true)
    #expect(view.transcript.string.components(separatedBy: title).count == 2)
    view.update(items: items, conversationID: "s", followOutput: true, isWorking: false)
    #expect(view.transcript.string.components(separatedBy: title).count == 3)
}

@Test @MainActor func longUserMessageTakesTheFullBubbleWidthWithoutMeasuring() {
    func inset(lines: Int) -> CGFloat {
        let text = Array(repeating: "Короткая строка", count: lines).joined(separator: "\n")
        return TranscriptScrollView.outgoingInset(TranscriptItem(id: "u", kind: "user", text: text), width: 600)
    }
    // Short lines hug their text; a long message of the same lines takes 78% of the column.
    #expect(inset(lines: 3) > 600 * 0.22 + 100)
    #expect(abs(inset(lines: 1_000) - 600 * 0.22) < 0.5)
}

@Test @MainActor func messageControlsAndInsetsAreMeasuredOnce() {
    let user = TranscriptItem(id: "u", kind: "user", text: "Короткий вопрос")
    let inset = TranscriptScrollView.outgoingInset(user, width: 600)
    #expect(TranscriptScrollView.outgoingInset(user, width: 600) == inset)
    #expect(TranscriptScrollView.outgoingInset(user, width: 400) != inset)
    let image = TranscriptScrollView.controlImage("doc.on.doc", size: 13, color: DeskPalette.ns.muted, description: "Copy")
    #expect(image != nil)
    #expect(TranscriptScrollView.controlImage("doc.on.doc", size: 13, color: DeskPalette.ns.muted, description: "Copy") === image)
    let chip = TranscriptLinks.chipIcon(URL(fileURLWithPath: "/tmp/a.swift"))
    #expect(chip.size == NSSize(width: 14, height: 14))
    #expect(chip.representations.count == 2 && chip.representations.allSatisfy { $0 is NSBitmapImageRep })
}

@Test func webSourcesReuseParsedBlocksAndRepeatTheSameAnswer() {
    // CRLF text, a code block, a trailing slash, a bare URL and a non-web scheme.
    let text = "Intro [doc](https://docs.example/guide/) and https://docs.example/guide again.\r\n\r\n" +
        "[ftp](ftp://files.example/x) [same](https://docs.example/guide)\r\n" +
        "```\nhttps://code.example/literal\n```\r\nTail https://tail.example/path?q=1."
    let direct = TranscriptMarkdown.webSources(in: text)
    #expect(direct.map(\.url.absoluteString) == ["https://docs.example/guide/", "https://tail.example/path?q=1"])
    #expect(direct.map(\.title) == ["doc", nil])
    // The renderer passes its own nodes and lines; the answer is the same, also when served from the cache.
    let shared = TranscriptMarkdown.webSources(in: text, nodes: MarkdownBlocks.nodes(text), lines: MarkdownBlocks.lines(text))
    #expect(shared.map(\.url) == direct.map(\.url) && shared.map(\.title) == direct.map(\.title))
    let again = TranscriptMarkdown.webSources(in: text)
    #expect(again.map(\.url) == direct.map(\.url) && again.map(\.title) == direct.map(\.title))
    // A different text (the next streaming tick) is not confused with the cached one.
    let grown = TranscriptMarkdown.webSources(in: text + " https://more.example")
    #expect(grown.map(\.url.host) == ["docs.example", "tail.example", "more.example"])
    #expect(TranscriptMarkdown.webSources(in: "").isEmpty)
    #expect(TranscriptMarkdown.webSources(in: "```\nhttps://only.example\n```").isEmpty)
}

/// Headings, code, tables, lists, links, images and enough web links for a sources list.
private let cacheFixture = sampleAnswer + """


### Иллюстрации

![Удалённая схема](https://example.com/diagram.png)

![Локальный файл](missing-chart.png)

См. [один](https://a.example/1), [два](https://b.example/2) и https://c.example/3 для деталей.

| Колонка A | Колонка B |
| --- | --- |
| https://d.example/4 | `код` |

Заключительный абзац с [ссылкой](https://e.example/5).
"""

/// Text and attributes of every run; attachments, tables and object addresses are normalized because a
/// fresh render creates new attachment, cell and style objects.
@MainActor private func renderSignature(_ view: TranscriptScrollView) -> [String] {
    let storage = view.transcript.textStorage!
    var runs: [String] = []
    storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attributes, range, _ in
        let text = (storage.string as NSString).substring(with: range)
        let described = attributes.keys.sorted { $0.rawValue < $1.rawValue }.map { key -> String in
            let value: String
            switch attributes[key]! {
            case let attachment as NSTextAttachment:
                value = "attachment(\(attachment.bounds), \(attachment.image?.size ?? .zero), cell: \(attachment.attachmentCell != nil))"
            case let box as TableBox:
                value = "table(\(box.table.rows))"
            default:
                value = String(describing: attributes[key]!)
            }
            return key.rawValue + "=" + value.replacingOccurrences(of: #"0x[0-9a-fA-F]+"#, with: "0x", options: .regularExpression)
        }
        runs.append(text + "|" + described.joined(separator: ";"))
    }
    return runs
}

/// Feeds the fixture as a growing answer, the way a streamed reply arrives, and returns the view.
@MainActor private func streamedView(_ text: String, cached: Bool, step: Int = 3) -> TranscriptScrollView {
    let view = TranscriptScrollView()
    view.renderCache.isEnabled = cached
    view.frame = NSRect(x: 0, y: 0, width: 760, height: 900)
    // The column width settles before the first tick, as in a window.
    view.layoutSubtreeIfNeeded()
    let lines = text.components(separatedBy: "\n")
    var cut = step
    while cut < lines.count {
        view.update(items: [TranscriptItem(id: "answer", kind: "assistant", text: lines.prefix(cut).joined(separator: "\n"))],
                    conversationID: "markdown", followOutput: false)
        cut += step
    }
    view.update(items: [TranscriptItem(id: "answer", kind: "assistant", text: text)], conversationID: "markdown", followOutput: false)
    view.layoutSubtreeIfNeeded()
    return view
}

@Test @MainActor func streamedAnswerRendersTheSameWithAndWithoutTheBlockCache() throws {
    let cached = streamedView(cacheFixture, cached: true)
    let uncached = streamedView(cacheFixture, cached: false)
    let oneShot = renderedView(cacheFixture)
    #expect(cached.renderCache.hits > 0)
    #expect(uncached.renderCache.hits == 0)
    let sources = TranscriptMarkdown.webSources(in: cacheFixture).count
    #expect(sources >= TranscriptMarkdown.sourcesThreshold)
    #expect(cached.transcript.string.contains(L10n.text("Источники · \(sources)", "Sources · \(sources)")))
    #expect(renderSignature(cached) == renderSignature(uncached))
    #expect(renderSignature(cached) == renderSignature(oneShot))
    // Toggles and copy feedback change one block; the others come from the cache and still match a fresh render.
    for view in [cached, uncached] {
        for toggle in links(in: view, prefix: "contextdesk-toggle:") {
            _ = view.textView(view.transcript, clickedOnLink: toggle.1, at: toggle.0)
        }
    }
    #expect(cached.transcript.string.contains("Скрытый текст."))
    #expect(cached.transcript.string.contains("b.example — два"))
    #expect(renderSignature(cached) == renderSignature(uncached))
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let copying = streamedView(cacheFixture, cached: true)
    let plain = streamedView(cacheFixture, cached: false)
    for view in [copying, plain] {
        let control = try #require(links(in: view, prefix: "contextdesk-table:tsv").first)
        _ = view.textView(view.transcript, clickedOnLink: control.1, at: control.0)
    }
    #expect(copying.transcript.string.contains(L10n.text("Скопировано", "Copied")))
    #expect(renderSignature(copying) == renderSignature(plain))
}

@Test @MainActor func blockCacheServesUnchangedBlocksAndIsDroppedOnSwitchFinishAndStyleChanges() throws {
    let view = streamedView(cacheFixture, cached: true)
    let blocks = MarkdownBlocks.nodes(cacheFixture)
    let images = blocks.filter { if case .image = $0.block { return true }; return false }.count
    #expect(view.renderCache.itemCount == 1)
    // The scroller that appeared during streaming narrowed the column; one re-render settles the entries at that width.
    let details = try #require(links(in: view, prefix: "contextdesk-toggle:answer#d").first)
    _ = view.textView(view.transcript, clickedOnLink: details.1, at: details.0)
    // Closing the details block renders that block again; every other block but the images is a hit.
    let hits = view.renderCache.hits, misses = view.renderCache.misses
    _ = view.textView(view.transcript, clickedOnLink: details.1, at: details.0)
    #expect(view.renderCache.hits - hits == blocks.count - 1 - images)
    #expect(view.renderCache.misses - misses == 1 + images)
    // A finished turn renders the (changed) answer from scratch instead of serving its blocks from the cache.
    let item = TranscriptItem(id: "answer", kind: "assistant", text: cacheFixture)
    view.update(items: [item], conversationID: "markdown", followOutput: false, isWorking: true)
    let before = view.renderCache.misses
    view.update(items: [TranscriptItem(id: "answer", kind: "assistant", text: cacheFixture, phase: "final_answer")],
                conversationID: "markdown", followOutput: false, isWorking: false)
    #expect(view.renderCache.misses - before == blocks.count)
    #expect(view.renderCache.itemCount == 1)
    // Zoom and appearance changes invalidate the styles; a conversation switch drops the items.
    let generation = view.renderCache.styleGeneration
    view.zoom = 1.25
    #expect(view.renderCache.styleGeneration == generation + 1)
    #expect(view.renderCache.itemCount == 0)
    _ = view.textView(view.transcript, clickedOnLink: details.1, at: details.0)
    #expect(view.renderCache.itemCount == 1)
    view.viewDidChangeEffectiveAppearance()
    #expect(view.renderCache.styleGeneration == generation + 2)
    #expect(view.renderCache.itemCount == 0)
    _ = view.textView(view.transcript, clickedOnLink: details.1, at: details.0)
    #expect(view.renderCache.itemCount == 1)
    view.update(items: [TranscriptItem(id: "u", kind: "user", text: "Привет")], conversationID: "other", followOutput: false)
    #expect(view.renderCache.itemCount == 0)
}

@Test @MainActor func blockCacheKeepsAtMostSixtyFourItems() {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 760, height: 900)
    // No headings: a heading's entry also depends on the section it opens, which grows with the text.
    let items = (0..<70).map { TranscriptItem(id: "m\($0)", kind: "assistant", text: "Абзац \($0).\n\n- пункт \($0)") }
    view.update(items: items, conversationID: "many", followOutput: false)
    #expect(view.renderCache.itemCount == TranscriptRenderCache.itemLimit)
    // The oldest items were evicted; the two unchanged blocks of the grown newest one are served from the cache.
    let hits = view.renderCache.hits
    view.update(items: items.dropLast() + [TranscriptItem(id: "m69", kind: "assistant", text: "Абзац 69.\n\n- пункт 69\n\nЕщё.")],
                conversationID: "many", followOutput: false)
    #expect(view.renderCache.hits - hits == 2)
    #expect(view.renderCache.itemCount == TranscriptRenderCache.itemLimit)
}

@Test @MainActor func localImagesEmbedAndRemoteImagesStayLinks() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("md-image-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let image = NSImage(size: NSSize(width: 1200, height: 600), flipped: false) { rect in
        NSColor.systemBlue.setFill(); rect.fill(); return true
    }
    let tiff = try #require(image.tiffRepresentation)
    let png = try #require(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
    let chartURL = directory.appendingPathComponent("chart.png")
    try png.write(to: chartURL)
    _ = await TranscriptMarkdown.loadImage(at: chartURL)
    let view = renderedView("![График](chart.png)\n\n![Remote](https://example.com/x.png)", project: directory.path)
    let storage = try #require(view.transcript.textStorage)
    var sizes: [NSSize] = []
    storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
        if let attachment = value as? NSTextAttachment, attachment.image?.size.width ?? 0 > 100 { sizes.append(attachment.bounds.size) }
    }
    #expect(sizes.count == 1)
    #expect((sizes.first?.width ?? 0) <= 520)
    #expect(view.transcript.string.contains("График"))
    let remote = location(of: "Remote", in: view)
    #expect((storage.attribute(.link, at: remote, effectiveRange: nil) as? URL)?.absoluteString == "https://example.com/x.png")
}

@Test @MainActor func quoteCopySharesTheFirstLineWhenItFits() throws {
    let long = String(repeating: "Длинная первая строка письма ", count: 6)
    let view = renderedView("> Короткая строка.\n>\n> Вторая.\n\n> \(long)\n> Дальше.", width: 760)
    let storage = try #require(view.transcript.textStorage)
    var controls: [Int] = []
    storage.enumerateAttribute(NSAttributedString.Key("ContextDeskQuoteCopy"), in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        if value != nil { controls.append(range.location) }
    }
    try #require(controls.count == 2)
    let string = storage.string as NSString
    // Short first line: the control ends the same paragraph as the text.
    #expect(string.substring(with: string.paragraphRange(for: NSRange(location: controls[0], length: 0))).hasPrefix("Короткая строка."))
    // Long first line: the control keeps its own row above the text.
    #expect(!string.substring(with: string.paragraphRange(for: NSRange(location: controls[1], length: 0))).contains("Длинная"))
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    let copying = renderedView("> Короткая строка.\n>\n> Вторая.", pasteboard: pasteboard)
    var control = 0
    copying.transcript.textStorage!.enumerateAttribute(NSAttributedString.Key("ContextDeskQuoteCopy"),
                                                       in: NSRange(location: 0, length: copying.transcript.textStorage!.length)) { value, range, stop in
        if value != nil { control = range.location; stop.pointee = true }
    }
    _ = copying.textView(copying.transcript, clickedOnLink: "contextdesk-quote-copy", at: control)
    #expect(pasteboard.string(forType: .string) == "Короткая строка.\n\nВторая.")
    for width: CGFloat in [760, 380] {
        view.frame.size.width = width
        view.layoutSubtreeIfNeeded()
        let manager = try #require(view.transcript.layoutManager)
        let container = try #require(view.transcript.textContainer)
        manager.ensureLayout(for: container)
        #expect(manager.usedRect(for: container).maxX <= container.containerSize.width + 1)
        try writeRender(view, name: "quote-\(Int(width))")
    }
}

@MainActor private func attachmentSignature(_ view: TranscriptScrollView) -> [String] {
    guard let storage = view.transcript.textStorage else { return [] }
    var result: [String] = []
    storage.enumerateAttribute(.attachment, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        guard let attachment = value as? NSTextAttachment else { return }
        let b = attachment.bounds
        let hasImage = attachment.image != nil || attachment.attachmentCell != nil
        result.append("\(range.location):\(range.length):\(Int(b.width.rounded()))x\(Int(b.height.rounded())):\(hasImage)")
    }
    return result
}

@MainActor private func cardRangesSignature(_ view: TranscriptScrollView) -> [String] {
    guard let storage = view.transcript.textStorage,
          let manager = view.transcript.layoutManager as? BubbleLayoutManager else { return [] }
    let keys: [NSAttributedString.Key] = [.codeCard, .calloutCard, .messageBubble]
    var result: [String] = []
    for key in keys {
        storage.enumerateAttribute(key, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard value != nil else { return }
            let full = manager.cardRange(key, at: range.location, in: storage)
            result.append("\(key.rawValue)@\(range.location)=\(full.location):\(full.length)")
        }
    }
    return result
}

@Test @MainActor func incrementalBlockStreamingMatchesFreshRenderAcrossAllPrefixes() throws {
    let corpus = """
    # Architecture Overview

    Intro paragraph with **bold**, `inlineCode`, and a link to [docs](https://example.com/a).

    ## Step One: Data Flow

    1. First ordered step
    2. Second ordered step
    3. Third ordered step

    ```swift
    struct Streamer {
        let count: Int
        func next() -> Int { count + 1 }
    }
    ```

    > [!NOTE]
    > Callout body with details.

    ### Sub-section: Metrics Table

    | Metric | Before | After |
    | --- | ---: | ---: |
    | Tick | 12 ms | 2 ms |
    | Copy | 8 ms | 0.5 ms |

    ---

    <details><summary>Extra details</summary>
    Hidden section body.
    </details>

    Final closing paragraph after all blocks.
    """
    let userItem = TranscriptItem(id: "u1", kind: "user", text: "Explain the architecture")
    let positions = TranscriptReadingPositions()
    let incremental = TranscriptScrollView(positions: positions)
    incremental.incrementalTranscriptOverride = true
    incremental.frame = NSRect(x: 0, y: 0, width: 760, height: 400)
    incremental.layoutSubtreeIfNeeded()

    // Stream line-by-line while working (`isWorking: true`, including the working row).
    let lines = corpus.components(separatedBy: "\n")
    var savedSelection: NSRange?
    var savedSelectedText: String?
    for cut in 1...lines.count {
        let prefix = lines.prefix(cut).joined(separator: "\n")
        let answer = TranscriptItem(id: "a1", kind: "assistant", text: prefix)
        incremental.update(items: [userItem, answer], conversationID: "prop-stream", followOutput: false, isWorking: true)
        if cut == 5 {
            // Select text inside the first paragraph (block 1) and verify it survives later incremental deltas.
            let ns = incremental.transcript.string as NSString
            let found = ns.range(of: "Intro paragraph")
            try #require(found.location != NSNotFound)
            incremental.transcript.setSelectedRange(found)
            savedSelection = found
            savedSelectedText = ns.substring(with: found)
        } else if let expected = savedSelection, let expectedText = savedSelectedText {
            let current = incremental.transcript.selectedRange()
            #expect(current == expected)
            #expect((incremental.transcript.string as NSString).substring(with: current) == expectedText)
        }
        // Check full equivalence against a fresh non-incremental render at every 4th line and at the end.
        if cut % 4 == 0 || cut == lines.count {
            let fresh = TranscriptScrollView()
            fresh.incrementalTranscriptOverride = false
            fresh.renderCache.isEnabled = false
            fresh.frame = NSRect(x: 0, y: 0, width: 760, height: 400)
            fresh.layoutSubtreeIfNeeded()
            fresh.update(items: [userItem, answer], conversationID: "prop-stream", followOutput: false, isWorking: true)
            #expect(renderSignature(incremental) == renderSignature(fresh))
            #expect(cardRangesSignature(incremental) == cardRangesSignature(fresh))
            #expect(attachmentSignature(incremental) == attachmentSignature(fresh))
            // Transcript search equivalence on both early and newly streamed text.
            let incNS = incremental.transcript.string as NSString
            let freshNS = fresh.transcript.string as NSString
            #expect(incNS.range(of: "Architecture Overview") == freshNS.range(of: "Architecture Overview"))
            if prefix.contains("Metrics Table") {
                #expect(incNS.range(of: "Metrics Table") == freshNS.range(of: "Metrics Table"))
            }
        }
    }
    #expect(incremental.incrementalEditCount > 0)
    #expect(incremental.renderCache.hits > 0)
    // Reading position remains recorded and valid for the conversation.
    #expect(positions.values["prop-stream"] != nil)

    // Character-chunk streaming (25-char chunks) across mid-word/mid-fence boundaries.
    let chunked = TranscriptScrollView()
    chunked.incrementalTranscriptOverride = true
    chunked.frame = NSRect(x: 0, y: 0, width: 760, height: 400)
    chunked.layoutSubtreeIfNeeded()
    let scalars = Array(corpus)
    var pos = 25
    while pos < scalars.count {
        let prefix = String(scalars[0..<pos])
        chunked.update(items: [userItem, TranscriptItem(id: "a1", kind: "assistant", text: prefix)],
                       conversationID: "prop-chunks", followOutput: false, isWorking: true)
        pos += 25
    }
    chunked.update(items: [userItem, TranscriptItem(id: "a1", kind: "assistant", text: corpus)],
                   conversationID: "prop-chunks", followOutput: false, isWorking: false)
    let freshFinal = TranscriptScrollView()
    freshFinal.incrementalTranscriptOverride = false
    freshFinal.renderCache.isEnabled = false
    freshFinal.frame = NSRect(x: 0, y: 0, width: 760, height: 400)
    freshFinal.layoutSubtreeIfNeeded()
    freshFinal.update(items: [userItem, TranscriptItem(id: "a1", kind: "assistant", text: corpus)],
                      conversationID: "prop-chunks", followOutput: false, isWorking: false)
    #expect(chunked.incrementalEditCount > 0)
    #expect(renderSignature(chunked) == renderSignature(freshFinal))
    #expect(cardRangesSignature(chunked) == cardRangesSignature(freshFinal))
    #expect(attachmentSignature(chunked) == attachmentSignature(freshFinal))
}

@Test @MainActor func openHeadingsStayCachedWhileStreamingSectionContent() {
    let view = TranscriptScrollView()
    view.incrementalTranscriptOverride = true
    view.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
    view.layoutSubtreeIfNeeded()
    var text = "# Top Heading\n\n## Section Heading\n\nFirst paragraph.\n\nSecond paragraph"
    view.update(items: [TranscriptItem(id: "a", kind: "assistant", text: text)],
                conversationID: "headings", followOutput: false, isWorking: true)
    let missesBefore = view.renderCache.misses
    let editsBefore = view.incrementalEditCount
    for tick in 1...10 {
        text += " word\(tick)"
        view.update(items: [TranscriptItem(id: "a", kind: "assistant", text: text)],
                    conversationID: "headings", followOutput: false, isWorking: true)
    }
    // Only the single growing tail paragraph should miss on each tick (10 misses total), never the open headings.
    #expect(view.renderCache.misses - missesBefore == 10)
    #expect(view.incrementalEditCount - editsBefore == 10)
}

@Test @MainActor func incrementalTranscriptFeatureFlagDefaultsTrueAndAllowsRollback() {
    let key = TranscriptScrollView.incrementalTranscriptKey
    let prior = UserDefaults.standard.object(forKey: key)
    defer {
        if let prior { UserDefaults.standard.set(prior, forKey: key) }
        else { UserDefaults.standard.removeObject(forKey: key) }
    }
    UserDefaults.standard.removeObject(forKey: key)
    let defaultView = TranscriptScrollView()
    defaultView.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
    defaultView.layoutSubtreeIfNeeded()
    #expect(defaultView.isIncrementalTranscriptEnabled == true)
    defaultView.update(items: [TranscriptItem(id: "a", kind: "assistant", text: "# H\n\nPara 1\n\nPara 2")],
                       conversationID: "flag", followOutput: false, isWorking: true)
    defaultView.update(items: [TranscriptItem(id: "a", kind: "assistant", text: "# H\n\nPara 1\n\nPara 2 more")],
                       conversationID: "flag", followOutput: false, isWorking: true)
    #expect(defaultView.incrementalEditCount == 1)

    UserDefaults.standard.set(false, forKey: key)
    let rollbackView = TranscriptScrollView()
    rollbackView.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
    rollbackView.layoutSubtreeIfNeeded()
    #expect(rollbackView.isIncrementalTranscriptEnabled == false)
    rollbackView.update(items: [TranscriptItem(id: "a", kind: "assistant", text: "# H\n\nPara 1\n\nPara 2")],
                        conversationID: "flag", followOutput: false, isWorking: true)
    rollbackView.update(items: [TranscriptItem(id: "a", kind: "assistant", text: "# H\n\nPara 1\n\nPara 2 more")],
                        conversationID: "flag", followOutput: false, isWorking: true)
    #expect(rollbackView.incrementalEditCount == 0)
    #expect(renderSignature(defaultView) == renderSignature(rollbackView))
}

@Test @MainActor func doubleEqualsInComparisonsAndCodeStayLiteralWhileBoundedHighlightsStayInsideBubble() throws {
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    let comparisons = "when autoAdvanceEnabled==true, pause .planModified if approvedSteps[stepKey]==nil and confirm autoAdvanceEnabled==false; also a==1, b==2, foo()==true, bar()==false, x == 1 && y == 2, a===b, ===="
    let codeSample = "Inline `autoAdvanceEnabled==true` and `==not highlighted==`.\n\n```swift\nlet ok = ==still literal==\n```"

    // Both user and assistant messages keep comparisons and code verbatim, and copying returns the exact typed text.
    for kind in ["user", "assistant"] {
        let view = TranscriptScrollView(pasteboard: pasteboard)
        view.frame = NSRect(x: 0, y: 0, width: 520, height: 600)
        view.update(items: [
            TranscriptItem(id: "m1", kind: kind, text: comparisons),
            TranscriptItem(id: "m2", kind: kind, text: codeSample),
        ], conversationID: "eq-\(kind)", followOutput: false)
        view.layoutSubtreeIfNeeded()

        let storage = try #require(view.transcript.textStorage)
        let rendered = view.transcript.string
        #expect(rendered.contains(comparisons), "Missing literal comparisons in \(kind) message")
        #expect(rendered.contains("autoAdvanceEnabled==true"))
        #expect(rendered.contains("approvedSteps[stepKey]==nil"))
        #expect(rendered.contains("autoAdvanceEnabled==false"))
        #expect(rendered.contains("==not highlighted=="))
        #expect(rendered.contains("let ok = ==still literal=="))

        var highlightCount = 0
        storage.enumerateAttribute(.textHighlight, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
            if value != nil { highlightCount += 1 }
        }
        #expect(highlightCount == 0, "Unexpected highlight in \(kind) message")

        // Copy button returns exact typed text; displayed text for selection/Cmd+C also matches typed text.
        _ = view.textView(view.transcript, clickedOnLink: "contextdesk-copy:m1", at: 0)
        #expect(pasteboard.string(forType: .string) == comparisons)
    }

    // Real ==highlight== with clear boundaries works, strips markers, avoids .backgroundColor collision with find bar,
    // and stays strictly inside a user bubble across wrapped lines.
    let highlightedPhrase = "first highlighted part that wraps cleanly across a narrow user bubble onto the next line"
    let userText = "Check ==\(highlightedPhrase)== and (==note==) right after autoAdvanceEnabled==true."
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
    view.update(items: [TranscriptItem(id: "u", kind: "user", text: userText)],
                conversationID: "eq-bubble", followOutput: false)
    view.layoutSubtreeIfNeeded()

    let storage = try #require(view.transcript.textStorage)
    let text = view.transcript.string as NSString
    let phraseRange = text.range(of: highlightedPhrase)
    try #require(phraseRange.location != NSNotFound)
    #expect(!view.transcript.string.contains("==\(highlightedPhrase)=="))
    #expect(view.transcript.string.contains("autoAdvanceEnabled==true"))
    #expect(storage.attribute(.textHighlight, at: phraseRange.location, effectiveRange: nil) != nil)
    #expect(storage.attribute(.backgroundColor, at: phraseRange.location, effectiveRange: nil) == nil)
    let noteRange = text.range(of: "note")
    try #require(noteRange.location != NSNotFound)
    #expect(storage.attribute(.textHighlight, at: noteRange.location, effectiveRange: nil) != nil)

    // Verify the highlight wraps across at least 2 lines and never paints to the left of the user bubble.
    let manager = try #require(view.transcript.layoutManager)
    let container = try #require(view.transcript.textContainer)
    manager.ensureLayout(for: container)
    let glyphs = manager.glyphRange(forCharacterRange: phraseRange, actualCharacterRange: nil)
    var lineRects: [NSRect] = []
    manager.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, _, _ in lineRects.append(rect) }
    #expect(lineRects.count >= 2)

    let inset = try #require(storage.attribute(.outgoingBubble, at: phraseRange.location, effectiveRange: nil) as? CGFloat)
    #expect(inset > 40)
    let origin = view.transcript.textContainerOrigin
    let bitmap = try #require(view.transcript.bitmapImageRepForCachingDisplay(in: view.transcript.bounds))
    view.transcript.cacheDisplay(in: view.transcript.bounds, to: bitmap)
    let scale = CGFloat(bitmap.pixelsWide) / max(1, view.transcript.bounds.width)
    let outsideX = Int(((origin.x + inset * 0.5) * scale).rounded())
    for lineRect in lineRects {
        let midY = Int(((origin.y + lineRect.midY) * scale).rounded())
        let outsideColor = try #require(bitmap.colorAt(x: outsideX, y: midY)?.usingColorSpace(.deviceRGB))
        #expect(outsideColor.alphaComponent < 0.02, "Highlight painted outside user bubble at x=\(outsideX), y=\(midY)")
    }
}
