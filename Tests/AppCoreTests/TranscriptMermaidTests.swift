import AppKit
import Testing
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
}
