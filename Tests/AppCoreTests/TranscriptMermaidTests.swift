import AppKit
import Testing
import WebKit
import AppCore
@testable import AppTranscript

@Suite("Mermaid transcript rendering", .serialized)
struct TranscriptMermaidTests {
    @Test func detectsMermaidCodeBlockAndSkipsDrawnTable() {
        let blocks = MarkdownBlocks.parse("""
        ```mermaid
        stateDiagram-v2
          [*] --> Idle
          Idle --> Running
        ```
        """)
        guard case .code(let code)? = blocks.first else {
            Issue.record("Expected code block")
            return
        }
        #expect(code.isMermaid)
        #expect(code.closed)
        #expect(code.drawnTable == nil)

        let upper = MarkdownCode(language: "MERMAID", text: "graph TD\nA-->B", closed: true)
        #expect(upper.isMermaid)
        #expect(!MarkdownCode(language: "swift", text: "let x = 1", closed: true).isMermaid)
    }

    @MainActor @Test func bundledScriptAndSecurityContract() throws {
        let url = try #require(MermaidRenderer.bundledScriptURL())
        #expect(FileManager.default.fileExists(atPath: url.path))
        let html = MermaidRenderer.renderHostHTML()
        #expect(html.contains("default-src 'none'"))
        #expect(html.contains("securityLevel: 'strict'"))
        #expect(html.contains("suppressErrorRendering: true"))

        let lightJSON = MermaidRenderer.themeVariablesJSON(for: .swissZinc)
        let darkJSON = MermaidRenderer.themeVariablesJSON(for: .midnightSlate)
        #expect(lightJSON.contains("\"darkMode\":false"))
        #expect(darkJSON.contains("\"darkMode\":true"))
    }

    @MainActor @Test func streamingShowsRawCodeAndDefersDiagram() {
        MermaidRenderer.shared.clearCache()
        let source = "flowchart LR\n  A --> B"
        let view = TranscriptScrollView()
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 600)

        // While streaming (isWorking: true), raw code is shown and diagram is deferred.
        view.update(
            items: [TranscriptItem(id: "m1", kind: "assistant", text: "```mermaid\n\(source)\n```")],
            conversationID: "mermaid-stream",
            followOutput: false,
            isWorking: true
        )
        view.layoutSubtreeIfNeeded()
        #expect(view.transcript.string.contains("A --> B"))
        #expect(view.mermaidDeferred.contains("m1"))

        // Unclosed fence also shows raw code even when not working.
        view.update(
            items: [TranscriptItem(id: "m2", kind: "assistant", text: "```mermaid\nflowchart LR\n  A -->")],
            conversationID: "mermaid-unclosed",
            followOutput: false,
            isWorking: false
        )
        view.layoutSubtreeIfNeeded()
        #expect(view.transcript.string.contains("flowchart LR"))
        #expect(!view.transcript.string.contains("Rendering diagram"))
    }

    @MainActor @Test func renderedDiagramSupportsToggleCopyAndExpand() throws {
        MermaidRenderer.shared.clearCache()
        let source = "sequenceDiagram\n  User->>App: Open\n  App-->>User: Diagram"
        let pasteboard = NSPasteboard.withUniqueName()
        let view = TranscriptScrollView(pasteboard: pasteboard)
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
        view.layoutSubtreeIfNeeded()

        // Seed a rendered diagram image into the cache for the view's width bucket.
        let image = NSImage(size: NSSize(width: 320, height: 180))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSBezierPath(rect: NSRect(x: 0, y: 0, width: 320, height: 180)).fill()
        image.unlockFocus()
        let expectedWidth = max(200, view.transcript.textContainer!.containerSize.width - 10 - TranscriptMarkdown.cardPadding + (-4 - TranscriptMarkdown.cardPadding) - 2)
        MermaidRenderer.shared.seedCacheForTesting(
            source: source,
            theme: view.theme,
            maxWidth: expectedWidth,
            result: .rendered(image: image, svg: "<svg></svg>", size: NSSize(width: 320, height: 180))
        )

        view.update(
            items: [TranscriptItem(id: "m-ok", kind: "assistant", text: "```mermaid\n\(source)\n```")],
            conversationID: "mermaid-rendered",
            followOutput: false,
            isWorking: false
        )
        view.layoutSubtreeIfNeeded()

        let storage = try #require(view.transcript.textStorage)
        var foundExpand = false
        var toggleLocation: Int?
        var copyLocation: Int?
        var hasAttachment = false
        storage.enumerateAttributes(in: NSRange(location: 0, length: storage.length)) { attrs, range, _ in
            if attrs[.attachment] is NSTextAttachment { hasAttachment = true }
            if let link = attrs[.link] as? String {
                if link == "app-mermaid-open" { foundExpand = true }
                if link.hasPrefix("app-toggle:") { toggleLocation = range.location }
                if link == "app-block-copy" { copyLocation = range.location }
            }
        }
        #expect(hasAttachment)
        #expect(foundExpand)
        #expect(!view.transcript.string.contains("User->>App"))

        // Copy copies the raw Mermaid source.
        let copyAt = try #require(copyLocation)
        _ = view.textView(view.transcript, clickedOnLink: "app-block-copy", at: copyAt)
        #expect(pasteboard.string(forType: .string) == source)

        // Toggling source switches to raw code and keeps the toggle link to return to diagram.
        let toggleAt = try #require(toggleLocation)
        let toggleLink = try #require(storage.attribute(.link, at: toggleAt, effectiveRange: nil) as? String)
        _ = view.textView(view.transcript, clickedOnLink: toggleLink, at: toggleAt)
        #expect(view.transcript.string.contains("User->>App"))
    }

    @MainActor @Test func syntaxErrorShowsNoticeAndRawCode() {
        MermaidRenderer.shared.clearCache()
        let badSource = "flowchart TD\n  A -->"
        let view = TranscriptScrollView()
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
        view.layoutSubtreeIfNeeded()

        let expectedWidth = max(200, view.transcript.textContainer!.containerSize.width - 10 - TranscriptMarkdown.cardPadding + (-4 - TranscriptMarkdown.cardPadding) - 2)
        MermaidRenderer.shared.seedCacheForTesting(
            source: badSource,
            theme: view.theme,
            maxWidth: expectedWidth,
            result: .failed("Syntax error in text")
        )

        view.update(
            items: [TranscriptItem(id: "m-err", kind: "assistant", text: "```mermaid\n\(badSource)\n```")],
            conversationID: "mermaid-error",
            followOutput: false,
            isWorking: false
        )
        view.layoutSubtreeIfNeeded()

        let text = view.transcript.string
        #expect(text.contains("Syntax error in text"))
        #expect(text.contains("flowchart TD"))
    }

    /// A click on a drawn diagram and on its "Expand" link both open the viewer window with that diagram's source.
    @MainActor @Test func clickOnDiagramOpensViewer() throws {
        let previousReveal = TranscriptMermaidWindow.reveal
        TranscriptMermaidWindow.reveal = { _ in }
        defer {
            TranscriptMermaidWindow.reveal = previousReveal
            TranscriptMermaidWindow.open.forEach { $0.window?.close() }
        }
        MermaidRenderer.shared.clearCache()
        let source = "stateDiagram-v2\n  [*] --> Idle"
        let view = TranscriptScrollView(pasteboard: .withUniqueName())
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 600)
        let host = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        host.isReleasedWhenClosed = false
        host.contentView = view
        view.layoutSubtreeIfNeeded()
        let image = NSImage(size: NSSize(width: 320, height: 180), flipped: false) { NSColor.systemBlue.setFill(); $0.fill(); return true }
        let width = max(200, view.transcript.textContainer!.containerSize.width - 10 - TranscriptMarkdown.cardPadding + (-4 - TranscriptMarkdown.cardPadding) - 2)
        MermaidRenderer.shared.seedCacheForTesting(source: source, theme: view.theme, maxWidth: width,
                                                   result: .rendered(image: image, svg: "<svg></svg>", size: image.size))
        view.update(items: [TranscriptItem(id: "m-click", kind: "assistant", text: "```mermaid\n\(source)\n```")],
                    conversationID: "mermaid-click", followOutput: false, isWorking: false)
        view.layoutSubtreeIfNeeded()

        let storage = try #require(view.transcript.textStorage)
        var picture: Int?, expand: Int?
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { link, range, _ in
            guard link as? String == "app-mermaid-open" else { return }
            if storage.attribute(.attachment, at: range.location, effectiveRange: nil) == nil { expand = range.location } else { picture = range.location }
        }

        let manager = try #require(view.transcript.layoutManager), container = try #require(view.transcript.textContainer)
        let glyph = manager.glyphIndexForCharacter(at: try #require(picture))
        let rect = manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: container)
        let origin = view.transcript.textContainerOrigin
        let point = view.transcript.convert(NSPoint(x: rect.midX + origin.x, y: rect.midY + origin.y), to: nil)
        view.transcript.mouseDown(with: try #require(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0, windowNumber: host.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        #expect(TranscriptMermaidWindow.open.map(\.source) == [source])

        _ = view.textView(view.transcript, clickedOnLink: "app-mermaid-open", at: try #require(expand))
        #expect(TranscriptMermaidWindow.open.map(\.source) == [source, source])
    }

    /// The real renderer and web view: the diagram is visible, zoom scales it, and every edge can be scrolled to.
    @MainActor @Test(.timeLimit(.minutes(1)), arguments: [
        "stateDiagram-v2\n  direction LR\n  [*] --> Active\n  Active --> Idle: no activity\n  Idle --> Deleted: 15 days\n  Deleted --> [*]",
        // Mermaid sizes a gantt chart as "100%" of its container.
        "gantt\n  dateFormat YYYY-MM-DD\n  section A\n  One :a1, 2026-01-01, 5d\n  Two :after a1, 5d",
    ]) func viewerDrawsDiagramZoomsAndPans(source: String) async throws {
        let previousReveal = TranscriptMermaidWindow.reveal
        TranscriptMermaidWindow.reveal = { _ in }
        defer { TranscriptMermaidWindow.reveal = previousReveal }
        TranscriptMermaidWindow.show(source, relativeTo: nil)
        let viewer = try #require(TranscriptMermaidWindow.open.last)
        defer { viewer.window?.close() }
        let content = try #require(viewer.window?.contentView), web = try #require(viewer.webView)
        content.layoutSubtreeIfNeeded()

        /// Left, top, right and bottom of the diagram, then the size of the visible area.
        func frame(scrollTo end: Bool = false) async throws -> [Double]? {
            try await web.evaluateJavaScript("""
            (() => {
              const svg = document.querySelector('#canvas svg');
              if (!svg) return null;
              const page = document.scrollingElement;
              page.scrollTo(\(end) ? page.scrollWidth : 0, \(end) ? page.scrollHeight : 0);
              const r = svg.getBoundingClientRect();
              return [r.left, r.top, r.right, r.bottom, innerWidth, innerHeight];
            })()
            """) as? [Double]
        }
        func press(_ title: String) throws {
            try #require(buttons(content).first { $0.title == title }).performClick(nil)
        }

        var loaded: [Double]?
        for _ in 0..<400 where loaded == nil {
            loaded = try await frame()
            if loaded == nil { try await Task.sleep(for: .milliseconds(25)) }
        }
        let initial = try #require(loaded, "The viewer stayed empty")
        #expect(!web.isHidden)
        #expect(initial[2] - initial[0] > 100)
        #expect(try colorCount(try await web.takeSnapshot(configuration: nil)) > 3, "The viewer shows only its background")
        // The picture in the answer comes from the same render, now cached.
        guard case .rendered(let inline, _, _) = await MermaidRenderer.shared.render(source: source, theme: AppThemeStore.shared.theme, maxWidth: 1200) else {
            Issue.record("Expected a rendered diagram")
            return
        }
        #expect(try colorCount(inline) > 3, "The picture in the answer is blank")

        for _ in 0..<12 { try press("+") }
        let start = try #require(try await frame()), end = try #require(try await frame(scrollTo: true))
        #expect(abs((start[2] - start[0]) - 4 * (initial[2] - initial[0])) < 4)
        #expect(start[0] >= 0 && start[1] >= 0)
        #expect(start[2] > start[4])
        #expect(end[2] <= end[4] && end[3] <= end[5])

        try press(L10n.text("По размеру", "Fit"))
        var fitted = end
        for _ in 0..<80 where fitted[2] - fitted[0] > fitted[4] {
            try await Task.sleep(for: .milliseconds(25))
            fitted = try #require(try await frame())
        }
        #expect(fitted[0] >= 0 && fitted[1] >= 0 && fitted[2] <= fitted[4] && fitted[3] <= fitted[5])
    }

    private func colorCount(_ image: NSImage) throws -> Int {
        let bitmap = try #require(image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0) })
        var colors: Set<String> = []
        for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
            for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
                if let color = bitmap.colorAt(x: x, y: y) { colors.insert(color.description) }
            }
        }
        return colors.count
    }

    @MainActor private func buttons(_ view: NSView) -> [NSButton] {
        view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? buttons($0) }
    }
}
