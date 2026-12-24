import AppKit
import Testing
import ContextCore
@testable import ContextTranscript

@Test func minimapEntriesCollapseAssistantTurnAndSkipChrome() {
    var commentary = TranscriptItem(id: "a1", kind: "assistant", text: "Checking files…", phase: "commentary")
    commentary.agentName = "Claude"
    var finalAnswer = TranscriptItem(id: "a2", kind: "assistant", text: "## Summary\n- Fixed the bug cleanly.", phase: "final_answer")
    finalAnswer.agentName = "Claude"
    let items: [TranscriptItem] = [
        TranscriptItem(id: "u1", kind: "user", text: "Fix the scroll bug"),
        commentary,
        TranscriptItem(id: "act1", kind: "activity", text: "read_file"),
        finalAnswer,
        TranscriptItem(id: "chg1", kind: TranscriptChangesCard.itemKind, text: ""),
        TranscriptItem(id: "u2", kind: "user", text: "Add tests too"),
        TranscriptItem(id: "load", kind: "loading", text: "Running tests"),
    ]

    let entries = TranscriptMinimapLayout.entries(from: items, language: .english)
    #expect(entries.count == 3)
    #expect(entries[0].id == "u1")
    #expect(entries[0].isUser)
    #expect(entries[0].speaker == "You")
    #expect(entries[0].rowRange == 0...0)

    #expect(entries[1].id == "a2")
    #expect(!entries[1].isUser)
    #expect(entries[1].speaker == "Claude")
    #expect(entries[1].preview == "Summary Fixed the bug cleanly.")
    #expect(entries[1].rowRange == 1...4)

    #expect(entries[2].id == "u2")
    #expect(entries[2].isUser)
    #expect(entries[2].rowRange == 5...5)
}

@Test func minimapBucketingCapsLongChatsCleanly() {
    let items = (0..<150).map { i in
        TranscriptItem(id: "m-\(i)", kind: i % 2 == 0 ? "user" : "assistant", text: "Message \(i)")
    }
    let entries = TranscriptMinimapLayout.entries(from: items, language: .english)
    #expect(entries.count == 150)

    // Fewer than 2 entries or maxTicks < 2 yields no ticks.
    #expect(TranscriptMinimapLayout.ticks(from: Array(entries.prefix(1)), maxTicks: 60).isEmpty)
    #expect(TranscriptMinimapLayout.ticks(from: entries, maxTicks: 1).isEmpty)

    // Unbucketed when count <= maxTicks.
    let small = TranscriptMinimapLayout.ticks(from: Array(entries.prefix(12)), maxTicks: 60)
    #expect(small.count == 12)
    #expect(small.allSatisfy { !$0.isBucketed })
    #expect(small[0].targetID == "m-0")
    #expect(small[11].targetID == "m-11")

    // Bucketed when count > maxTicks: contiguous, non-overlapping, full coverage.
    let bucketed = TranscriptMinimapLayout.ticks(from: entries, maxTicks: 30)
    #expect(bucketed.count == 30)
    #expect(bucketed.allSatisfy { $0.isBucketed })
    #expect(bucketed.first?.entryRange.lowerBound == 0)
    #expect(bucketed.last?.entryRange.upperBound == 149)
    #expect(bucketed.last?.targetID == "m-149")
    for i in 1..<bucketed.count {
        #expect(bucketed[i].entryRange.lowerBound == bucketed[i - 1].entryRange.upperBound + 1)
        #expect(bucketed[i].rowRange.lowerBound == bucketed[i - 1].rowRange.upperBound + 1)
    }
}

@Test func minimapVisibleTickRangeAndHitGeometry() {
    let entries = (0..<6).map { i in
        TranscriptMinimapEntry(
            id: "m-\(i)",
            isUser: i % 2 == 0,
            speaker: i % 2 == 0 ? "You" : "Codex",
            preview: "Body \(i)",
            rowRange: (i * 2)...(i * 2 + 1),
            ordinal: i + 1
        )
    }
    let ticks = TranscriptMinimapLayout.ticks(from: entries, maxTicks: 60)
    #expect(TranscriptMinimapLayout.visibleTickRange(in: ticks, visibleRows: 3...6) == 1...3)
    #expect(TranscriptMinimapLayout.visibleTickRange(in: ticks, visibleRows: 20...25) == 5...5)
    #expect(TranscriptMinimapLayout.visibleTickRange(in: ticks, visibleRows: nil) == nil)

    // Hit testing: inside bounds vs clamped.
    let pad = TranscriptMinimapLayout.verticalPadding
    let slot = TranscriptMinimapLayout.slotHeight
    #expect(TranscriptMinimapLayout.tickIndex(atY: pad + 1, tickCount: 6, clamp: false) == 0)
    #expect(TranscriptMinimapLayout.tickIndex(atY: pad + slot * 2.5, tickCount: 6, clamp: false) == 2)
    #expect(TranscriptMinimapLayout.tickIndex(atY: 0, tickCount: 6, clamp: false) == nil)
    #expect(TranscriptMinimapLayout.tickIndex(atY: 0, tickCount: 6, clamp: true) == 0)
    #expect(TranscriptMinimapLayout.tickIndex(atY: 999, tickCount: 6, clamp: true) == 5)
}

@Test func minimapLocalizationAndPreviewFormatting() {
    let longMarkdown = "```swift\nlet x = 1\n```\n### Heading\n> Quote line\n- Bullet item " + String(repeating: "word ", count: 30)
    let preview = TranscriptMinimapLayout.previewText(longMarkdown, limit: 48)
    #expect(preview.hasPrefix("Heading Quote line Bullet item"))
    #expect(preview.count <= 48)
    #expect(preview.hasSuffix("…"))

    #expect(TranscriptMinimapLayout.previewText("```\nlet x = 1\n\n  let   y\n```\n") == "let x = 1 let y")
    #expect(TranscriptMinimapLayout.previewText(" \r\n\n") == "")
    #expect(TranscriptMinimapLayout.previewText("One\r\n\r\n* two\tthree\u{2028}four") == "One two three four")
    // The text after the shown part changes nothing.
    let start = String(repeating: "word ", count: 40)
    #expect(TranscriptMinimapLayout.previewText(start) == TranscriptMinimapLayout.previewText(start + "\n" + String(repeating: "tail\n", count: 5_000)))

    // Prose behind a code block is found within 64 more lines or 4,096 characters once the code fills the preview.
    func behindCode(lines: Int, width: Int) -> String {
        "```\n" + String(repeating: "x", count: 97) + "\n" + String(repeating: String(repeating: "y", count: width) + "\n", count: lines) + "```\nProse"
    }
    #expect(TranscriptMinimapLayout.previewText(behindCode(lines: 60, width: 10)) == "Prose")
    #expect(TranscriptMinimapLayout.previewText(behindCode(lines: 64, width: 10)).hasPrefix("xxx"))
    #expect(TranscriptMinimapLayout.previewText(behindCode(lines: 1, width: 4_000)) == "Prose")
    #expect(TranscriptMinimapLayout.previewText(behindCode(lines: 1, width: 5_000)).hasPrefix("xxx"))

    let single = TranscriptMinimapTick(
        index: 1, targetID: "a1", isUser: false, isBucketed: false,
        speaker: "Codex", preview: "Done", rowRange: 1...1, entryRange: 1...1
    )
    let ruSingle = TranscriptMinimapLayout.accessibilityLabel(for: single, totalEntries: 5, language: .russian)
    let enSingle = TranscriptMinimapLayout.accessibilityLabel(for: single, totalEntries: 5, language: .english)
    #expect(ruSingle == "Сообщение 2 из 5 · Codex: Done")
    #expect(enSingle == "Message 2 of 5 · Codex: Done")

    let bucket = TranscriptMinimapTick(
        index: 2, targetID: "u4", isUser: true, isBucketed: true,
        speaker: "Ты", preview: "", rowRange: 4...7, entryRange: 3...5
    )
    let ruBucket = TranscriptMinimapLayout.accessibilityLabel(for: bucket, totalEntries: 40, language: .russian)
    let enBucket = TranscriptMinimapLayout.accessibilityLabel(for: bucket, totalEntries: 40, language: .english)
    #expect(ruBucket.contains("Сообщения 4–6 из 40"))
    #expect(ruBucket.contains("Изображение"))
    #expect(enBucket.contains("Messages 4–6 of 40"))
    #expect(enBucket.contains("Image"))
    #expect(TranscriptMinimapLayout.counterText(for: bucket, totalEntries: 40) == "4–6 / 40")
}

@Test @MainActor func transcriptScrollViewMinimapHighlightsAndJumpsToMessage() {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
    var items: [TranscriptItem] = []
    for i in 0..<12 {
        items.append(TranscriptItem(id: "u-\(i)", kind: "user", text: "User prompt number \(i)"))
        items.append(TranscriptItem(
            id: "a-\(i)",
            kind: "assistant",
            text: String(repeating: "Assistant response paragraph for turn \(i).\n\n", count: 8)
        ))
    }
    view.update(items: items, conversationID: "minimap-chat", followOutput: true)
    view.layoutSubtreeIfNeeded()

    #expect(!view.minimap.isHidden)
    #expect(view.minimap.ticks.count == 24)
    #expect(view.minimap.visibleRange != nil)
    #expect(view.minimap.visibleRange?.upperBound == 23)

    // Jump to the first message (may even live in historyBacklog for large chats) and verify viewport & highlight move.
    let jumped = view.jumpToMessage(itemID: "u-0", animated: false)
    #expect(jumped)
    #expect(view.contentView.bounds.minY < 60)
    #expect(view.minimap.visibleRange?.lowerBound == 0)

    // Document preview mode hides the minimap.
    let doc = TranscriptScrollView()
    doc.isDocument = true
    doc.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
    doc.update(items: Array(items.prefix(4)), conversationID: "doc-preview", followOutput: false)
    doc.layoutSubtreeIfNeeded()
    #expect(doc.minimap.isHidden)
}

@Test @MainActor func minimapPreviewStaysOpenAndCurrentWhileAnAnswerStreams() throws {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 900, height: 500)
    var items = [TranscriptItem(id: "u", kind: "user", text: "Question"), TranscriptItem(id: "a", kind: "assistant", text: "First")]
    view.update(items: items, conversationID: "stream", followOutput: true)
    view.layoutSubtreeIfNeeded()
    // Hover the answer's mark the way the pointer does.
    let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
    window.contentView = view
    view.layoutSubtreeIfNeeded()
    let point = view.minimap.convert(NSPoint(x: 5, y: TranscriptMinimapLayout.tickCenterY(index: 1)), to: nil)
    view.minimap.mouseMoved(with: try #require(NSEvent.mouseEvent(with: .mouseMoved, location: point, modifierFlags: [], timestamp: 0,
                                                                  windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)))
    #expect(view.minimap.hoveredIndex == 1)
    items[1].text = "First words"
    view.update(items: items, conversationID: "stream", followOutput: true)
    view.layoutSubtreeIfNeeded()
    #expect(view.minimap.hoveredIndex == 1)
    #expect(view.minimapPreview.subviews.contains { ($0 as? NSTextField)?.stringValue == "First words" })
}
