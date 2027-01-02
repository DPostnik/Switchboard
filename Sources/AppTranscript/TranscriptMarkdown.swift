import AppKit
import AppCore

extension NSAttributedString.Key {
    /// Paragraph style a block chose for itself; message styling restores it after applying the base style.
    static let blockParagraphStyle = NSAttributedString.Key("AppBlockParagraphStyle")
    /// Distance from the trailing edge of the column to a right-aligned tab stop (controls on block headers).
    static let rightTabInset = NSAttributedString.Key("AppRightTabInset")
    static let codeCard = NSAttributedString.Key("AppCodeCard")
    static let codeLineNumber = NSAttributedString.Key("AppCodeLineNumber")
    static let diffLine = NSAttributedString.Key("AppDiffLine")
    static let calloutCard = NSAttributedString.Key("AppCalloutCard")
    static let horizontalRule = NSAttributedString.Key("AppHorizontalRule")
    static let blockCopy = NSAttributedString.Key("AppBlockCopy")
    /// Top-level block index of a heading whose Markdown section is computed lazily on click.
    static let sectionCopyIndex = NSAttributedString.Key("AppSectionCopyIndex")
    static let tableData = NSAttributedString.Key("AppTableData")
    /// Slug of a heading, the target of `#anchor` links.
    static let headingSlug = NSAttributedString.Key("AppHeadingSlug")
}

final class TableBox: NSObject {
    let table: MarkdownTable
    init(_ table: MarkdownTable) { self.table = table }
}

/// Renders one assistant answer as native text blocks. All controls are links
/// handled by the transcript view; nothing is fetched or executed while rendering.
@MainActor struct TranscriptMarkdown {
    static let codeCollapseThreshold = 30
    static let codeCollapsedLines = 20
    static let lineNumberThreshold = 10
    static let sourcesThreshold = 3
    static let cardPadding: CGFloat = 14
    static let gutter: CGFloat = 30

    let view: TranscriptScrollView
    let item: TranscriptItem
    let options: TranscriptLinks.Options
    let width: CGFloat
    private var copyIndex = 0
    private var blockCounter = 0
    private let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: AppPalette.ns.ink]

    init(view: TranscriptScrollView, item: TranscriptItem, options: TranscriptLinks.Options, width: CGFloat) {
        self.view = view; self.item = item; self.options = options; self.width = width
    }

    struct RenderedBlockSpan {
        var dependencies: TranscriptRenderCache.Dependencies
        /// UTF-16 offset from the start of the item's rendered attributed string.
        var offset: Int
        /// UTF-16 length of this block before trailing-newline normalization.
        var length: Int
        var copyCount: Int
        var blockCount: Int
        var expanded: Set<String>
        var feedback: Bool?
        var cacheable: Bool
    }

    struct RenderSummary {
        var blocks: [RenderedBlockSpan]
        /// Previews of linked images or a sources list follow the blocks.
        var hasFooter: Bool
    }

    /// Top-level blocks come from the view's render cache when nothing they depend on changed; a streamed
    /// answer then renders only its growing last block and new blocks on every tick.
    @discardableResult
    mutating func render(into result: NSMutableAttributedString) -> RenderSummary {
        let lines = MarkdownBlocks.lines(item.text)
        let nodes = MarkdownBlocks.nodes(from: lines)
        let start = result.length
        let spans = renderRange(nodes: nodes, range: 0..<nodes.count, baseOffset: 0,
                                initialBodyStarted: !isAtBodyStart(result), into: result)
        view.renderCache.trim(item: item.id, blockCount: nodes.count)
        // A streaming answer gets its image previews and sources when it finishes: scanning the growing text every tick was wasted work.
        var hasFooter = false
        if !view.isDocument {
            if view.streamingItemID != item.id {
                view.footerDeferred.remove(item.id)
                let beforeFooter = result.length
                appendImages(into: result, from: start)
                appendSources(into: result, nodes: nodes, lines: lines)
                hasFooter = result.length > beforeFooter
            } else if Self.mayHaveFooter(item.text) { view.footerDeferred.insert(item.id) }
        }
        return RenderSummary(blocks: spans, hasFooter: hasFooter)
    }

    /// Renders top-level blocks from `startIndex` onward into `result` for incremental `NSTextStorage` updates.
    mutating func renderTail(nodes: [MarkdownNode], from startIndex: Int, baseOffset: Int,
                             initialCopyIndex: Int, initialBlockCounter: Int, bodyAlreadyStarted: Bool,
                             into result: NSMutableAttributedString) -> [RenderedBlockSpan] {
        copyIndex = initialCopyIndex
        blockCounter = initialBlockCounter
        let spans = renderRange(nodes: nodes, range: startIndex..<nodes.count, baseOffset: baseOffset,
                                initialBodyStarted: bodyAlreadyStarted, into: result)
        view.renderCache.trim(item: item.id, blockCount: nodes.count)
        return spans
    }

    private mutating func renderRange(nodes: [MarkdownNode], range: Range<Int>, baseOffset: Int,
                                      initialBodyStarted: Bool, into result: NSMutableAttributedString) -> [RenderedBlockSpan] {
        let cache = view.renderCache
        var spans: [RenderedBlockSpan] = []
        spans.reserveCapacity(range.count)
        var bodyStarted = initialBodyStarted
        for index in range {
            let node = nodes[index]
            let start = result.length
            let sectionCopyIndex: Int?
            if case .heading = node.block { sectionCopyIndex = index } else { sectionCopyIndex = nil }
            let next = index + 1 < nodes.count ? nodes[index + 1].block : nil
            let nextIsListItem = Self.isListItem(next)
            let first = !bodyStarted
            let dependencies = TranscriptRenderCache.Dependencies(
                block: node.block, first: first, nextIsListItem: nextIsListItem, width: width,
                copyIndex: copyIndex, blockCounter: blockCounter,
                baseDirectory: options.baseDirectory?.path, source: options.source?.path)
            let copyStart = copyIndex, blockStart = blockCounter
            var cacheable = Self.isCacheable(node.block)
            if let entry = cache.entry(item: item.id, block: index, dependencies: dependencies),
               entry.expanded == Self.expandedKeys(in: view, itemID: item.id, from: blockCounter, count: entry.blockCount),
               entry.feedback == Self.copyFeedback(in: view, itemID: item.id, from: copyIndex, count: entry.copyCount) {
                result.append(entry.text)
                copyIndex += entry.copyCount; blockCounter += entry.blockCount
                cache.hits += 1
                spans.append(RenderedBlockSpan(
                    dependencies: dependencies, offset: baseOffset + start, length: result.length - start,
                    copyCount: entry.copyCount, blockCount: entry.blockCount,
                    expanded: entry.expanded, feedback: entry.feedback, cacheable: cacheable))
            } else {
                renderBlock(node.block, next: next, into: result, indent: 0, tail: -4,
                            sectionCopyIndex: sectionCopyIndex, firstOverride: first)
                cache.misses += 1
                // A tile is replaced when its image is decoded; a cached block would bring the placeholder back.
                result.enumerateAttribute(.imageTile, in: NSRange(location: start, length: result.length - start)) { tile, _, stop in
                    if tile != nil { cacheable = false; stop.pointee = true }
                }
                let copyCount = copyIndex - copyStart
                let blockCount = blockCounter - blockStart
                let expanded = Self.expandedKeys(in: view, itemID: item.id, from: blockStart, count: blockCount)
                let feedback = Self.copyFeedback(in: view, itemID: item.id, from: copyStart, count: copyCount)
                if cache.isEnabled, cacheable {
                    let text = result.attributedSubstring(from: NSRange(location: start, length: result.length - start))
                    cache.store(TranscriptRenderCache.Entry(
                        dependencies: dependencies, text: text, copyCount: copyCount, blockCount: blockCount,
                        expanded: expanded, feedback: feedback), item: item.id, block: index)
                }
                spans.append(RenderedBlockSpan(
                    dependencies: dependencies, offset: baseOffset + start, length: result.length - start,
                    copyCount: copyCount, blockCount: blockCount,
                    expanded: expanded, feedback: feedback, cacheable: cacheable))
            }
            if result.length > start { bodyStarted = true }
        }
        return spans
    }

    static func isListItem(_ block: MarkdownBlock?) -> Bool {
        if case .listItem = block { return true }
        return false
    }

    /// Images and Mermaid diagrams are resolved asynchronously or on disk, so they are never cached in `TranscriptRenderCache`.
    static func isCacheable(_ block: MarkdownBlock) -> Bool {
        switch block {
        case .image: return false
        case .code(let code) where code.isMermaid: return false
        default: return true
        }
    }

    /// The open blocks of this item whose keys were numbered from `start`; nested blocks consume numbers too.
    static func expandedKeys(in view: TranscriptScrollView, itemID: String, from start: Int, count: Int) -> Set<String> {
        guard count > 0 else { return [] }
        let prefix = itemID + "#"
        return view.expandedBlocks.filter { key in
            guard key.hasPrefix(prefix), let number = Int(key.dropFirst(prefix.count).dropFirst()) else { return false }
            return number >= start && number < start + count
        }
    }

    /// Copy feedback shown on one of the `count` controls numbered from `start`.
    static func copyFeedback(in view: TranscriptScrollView, itemID: String, from start: Int, count: Int) -> Bool? {
        guard count > 0, let feedback = view.copyFeedback, feedback.id == itemID, let block = feedback.block,
              block >= start, block < start + count else { return nil }
        return feedback.succeeded
    }

    // MARK: Blocks

    private mutating func renderBlocks(_ source: String, into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat) {
        let blocks = MarkdownBlocks.parse(source)
        for (index, block) in blocks.enumerated() {
            renderBlock(block, next: index + 1 < blocks.count ? blocks[index + 1] : nil, into: result,
                        indent: indent, tail: tail, sectionCopyIndex: nil, firstOverride: nil)
        }
    }

    private mutating func renderBlock(_ block: MarkdownBlock, next: MarkdownBlock?, into result: NSMutableAttributedString,
                                      indent: CGFloat, tail: CGFloat, sectionCopyIndex: Int?, firstOverride: Bool?) {
        let first = firstOverride ?? isAtBodyStart(result)
        switch block {
        case .paragraph(let text):
            append(inline(text), to: result, style: paragraph(indent, tail), after: 10)
        case .heading(let level, let text):
            renderHeading(level: level, text: text, into: result, indent: indent, tail: tail, sectionCopyIndex: sectionCopyIndex, first: first)
        case .listItem(let listItem):
            renderListItem(listItem, isLast: { if case .listItem = next { return false }; return true }(),
                           into: result, indent: indent, tail: tail)
        case .code(let code):
            renderCode(code, into: result, indent: indent, tail: tail)
        case .quote(let text):
            renderQuote(text, into: result, indent: indent, tail: tail)
        case .callout(let callout):
            renderCallout(callout, into: result, indent: indent, tail: tail)
        case .table(let table):
            renderTable(table, into: result, indent: indent, tail: tail)
        case .rule:
            let style = paragraph(indent, tail) { $0.minimumLineHeight = 18; $0.maximumLineHeight = 18; $0.lineSpacing = 0 }
            let range = append(NSAttributedString(string: "\u{00A0}", attributes: [.font: NSFont.systemFont(ofSize: 6)]),
                               to: result, style: style, after: 10, before: 2)
            result.addAttribute(.horizontalRule, value: true, range: range)
        case .image(let alt, let source):
            renderImage(alt: alt, source: source, into: result, indent: indent, tail: tail)
        case .details(let summary, let detailsBody):
            let key = nextKey("d")
            let open = view.expandedBlocks.contains(key)
            let title = summary.isEmpty ? L10n.text("Подробнее", "Details") : summary
            let line = NSMutableAttributedString(string: (open ? "▾ " : "▸ "), attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: AppPalette.ns.muted
            ])
            line.append(inline(title, font: NSFont.systemFont(ofSize: 14, weight: .medium)))
            line.addAttributes([.link: "app-toggle:" + key], range: NSRange(location: 0, length: line.length))
            append(line, to: result, style: paragraph(indent, tail), after: open ? 6 : 10)
            if open {
                renderBlocks(detailsBody, into: result, indent: indent + 16, tail: tail)
            }
        case .properties(let properties):
            renderProperties(properties, into: result, indent: indent, tail: tail)
        case .footnote(let label, let text):
            let line = NSMutableAttributedString(string: label, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .semibold), .baselineOffset: 4, .foregroundColor: AppPalette.ns.accentDeep
            ])
            line.append(NSAttributedString(string: " "))
            line.append(inline(text, font: NSFont.systemFont(ofSize: 12), color: AppPalette.ns.muted))
            append(line, to: result, style: paragraph(indent, tail) { $0.lineSpacing = 2 }, after: 4)
        }
    }

    private func isAtBodyStart(_ result: NSAttributedString) -> Bool {
        // Headings at the very top of an answer need no extra space above them.
        guard result.length > 0 else { return true }
        return result.attribute(.responseHeader, at: result.length - 1, effectiveRange: nil) != nil
    }

    private mutating func renderHeading(level: Int, text: String, into result: NSMutableAttributedString,
                                        indent: CGFloat, tail: CGFloat, sectionCopyIndex: Int?, first: Bool) {
        let sizes: [CGFloat] = [21, 18, 15.5, 14, 14, 14]
        let font = NSFont.systemFont(ofSize: sizes[min(level, 6) - 1], weight: level <= 1 ? .bold : .semibold)
        let line = NSMutableAttributedString(attributedString: inline(text, font: font,
                                                                      color: level >= 4 ? AppPalette.ns.muted : .labelColor))
        // Always shown, like a table's copy buttons: tied to the pointer, it blinked as sections moved under a still
        // pointer while scrolling. Section source is resolved lazily on click so streaming under a heading keeps it cached.
        if let sectionIndex = sectionCopyIndex {
            let index = copyIndex; copyIndex += 1
            let feedback = view.copyFeedback.flatMap { $0.id == item.id && $0.block == index ? $0.succeeded : nil }
            line.append(NSAttributedString(string: "  ", attributes: [.font: font]))
            line.append(view.copyControl(feedback: feedback,
                                         description: L10n.text("Скопировать раздел в Markdown", "Copy this section as Markdown"),
                                         attributes: [.link: "app-block-copy", .sectionCopyIndex: sectionIndex, .quoteIndex: index]))
        }
        let before: CGFloat = first ? 2 : [18, 16, 12, 10, 10, 10][min(level, 6) - 1]
        let range = append(line, to: result, style: paragraph(indent, tail) { $0.lineSpacing = 2 }, after: level <= 2 ? 8 : 6, before: before)
        result.addAttribute(.headingSlug, value: TranscriptLinks.slug(TranscriptLinks.render(text, attributes: [:]).string),
                            range: NSRange(location: range.location, length: 1))
    }

    private mutating func renderListItem(_ listItem: MarkdownListItem, isLast: Bool, into result: NSMutableAttributedString,
                                         indent: CGFloat, tail: CGFloat) {
        let level = indent + CGFloat(listItem.depth) * 20
        let markerWidth: CGFloat
        let line = NSMutableAttributedString()
        if let checked = listItem.checked {
            markerWidth = 22
            let attachment = NSTextAttachment()
            attachment.image = NSImage(systemSymbolName: checked ? "checkmark.square.fill" : "square",
                                       accessibilityDescription: checked ? L10n.text("Выполнено", "Done") : L10n.text("Не выполнено", "Not done"))?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .regular)
                    .applying(.init(hierarchicalColor: checked ? AppPalette.ns.accent : AppPalette.ns.muted)))
            attachment.bounds = NSRect(x: 0, y: -2.5, width: 15, height: 15)
            line.append(NSAttributedString(attachment: attachment))
        } else {
            switch listItem.marker {
            case .bullet:
                markerWidth = 18
                let bullets = ["•", "◦", "▪︎"]
                line.append(NSAttributedString(string: bullets[listItem.depth % bullets.count], attributes: [
                    .font: NSFont.systemFont(ofSize: 14), .foregroundColor: AppPalette.ns.muted
                ]))
            case .ordered(let number):
                markerWidth = number >= 100 ? 36 : number >= 10 ? 28 : 22
                line.append(NSAttributedString(string: "\(number).", attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 14, weight: .regular), .foregroundColor: AppPalette.ns.muted
                ]))
            }
        }
        line.append(NSAttributedString(string: "\t", attributes: body))
        line.append(inline(listItem.text, color: listItem.checked == true ? AppPalette.ns.muted : .labelColor))
        let textIndent = level + markerWidth
        let style = paragraph(level, tail) {
            $0.headIndent = textIndent
            $0.tabStops = [NSTextTab(textAlignment: .left, location: textIndent)]
            $0.defaultTabInterval = 0
        }
        let continuation = paragraph(textIndent, tail)
        append(line, to: result, style: style, after: isLast ? 10 : 4, continuation: continuation)
    }

    private mutating func renderCode(_ code: MarkdownCode, into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat) {
        // Mermaid diagrams render visually once streaming finishes; while streaming or on syntax error they show raw code.
        // Both views consume the same toggle key and copy index so later blocks keep theirs when toggled.
        var mermaidKey: String?
        var mermaidError: String?
        if code.isMermaid {
            let key = nextKey("m")
            let isStreaming = !code.closed || view.streamingItemID == item.id
            if isStreaming {
                if view.streamingItemID == item.id { view.mermaidDeferred.insert(item.id) }
            } else {
                let showSource = view.expandedBlocks.contains(key)
                let diagramWidth = max(200, width - 10 - (indent + Self.cardPadding) + (tail - Self.cardPadding) - 2)
                let cached = MermaidRenderer.shared.cachedResult(for: code.text, theme: view.theme, maxWidth: diagramWidth)
                switch cached {
                case .rendered(let image, _, let size) where !showSource:
                    renderMermaidCard(code: code, image: image, imageSize: size, toggleKey: key,
                                      into: result, indent: indent, tail: tail)
                    return
                case nil where !showSource:
                    let targetID = item.id
                    let targetView = view
                    MermaidRenderer.shared.requestRender(source: code.text, theme: view.theme, maxWidth: diagramWidth) { _ in
                        targetView.rerenderItem(id: targetID)
                    }
                    renderMermaidPendingCard(code: code, toggleKey: key, into: result, indent: indent, tail: tail)
                    return
                case .failed(let error):
                    mermaidError = error
                default:
                    mermaidKey = key
                }
            }
        }
        // A table drawn with characters reads as a native table; its original text is one click away.
        // Both views take the same keys and copy indices, so later blocks keep theirs when the view switches.
        var tableKey: String?
        if let table = code.drawnTable {
            let key = nextKey("g")
            guard view.expandedBlocks.contains(key) else {
                renderTable(table, into: result, indent: indent, tail: tail, sourceKey: key)
                return
            }
            tableKey = key
        }
        let key = nextKey("c")
        let index = copyIndex; copyIndex += 1
        let start = result.length
        let pad = Self.cardPadding
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        var lines = code.text.components(separatedBy: "\n")
        if lines.last == "", lines.count > 1, !code.closed { lines.removeLast() }
        let collapsible = !view.isDocument && lines.count > Self.codeCollapseThreshold
        let expanded = view.expandedBlocks.contains(key)
        let shown = collapsible && !expanded ? Array(lines.prefix(Self.codeCollapsedLines)) : lines
        let numbered = lines.count >= Self.lineNumberThreshold && !code.isDiff && !code.isDrawing
        let bodyIndent = indent + pad + (numbered ? Self.gutter : 0)

        // Drawings are not wrapped: the type shrinks to the column width, down to a readable minimum.
        // A drawing wider than that wraps like other code and offers its own window.
        var bodyFont = mono, wrapping = NSLineBreakMode.byCharWrapping, tooWide = false
        if code.isDrawing {
            let available = width - 10 - bodyIndent + (tail - pad) - 2
            let needed = shown.map { ($0 as NSString).size(withAttributes: [.font: mono]).width }.max() ?? 0
            if needed > available, available > 0 {
                let size = (mono.pointSize * available / needed * 4).rounded(.down) / 4
                if size >= Self.drawingMinimumFontSize {
                    bodyFont = NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
                } else {
                    bodyFont = NSFont.monospacedSystemFont(ofSize: Self.drawingMinimumFontSize, weight: .regular)
                    tooWide = true
                }
            }
            if !tooWide { wrapping = .byClipping }
        }

        // Header: language on the left, copy on the right.
        let header = NSMutableAttributedString(string: code.language ?? L10n.text("код", "code"), attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: AppPalette.ns.muted
        ])
        let headerLink: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: AppPalette.ns.accentDeep]
        if let mermaidKey {
            header.append(NSAttributedString(string: "   ", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
            header.append(NSAttributedString(string: L10n.text("Диаграмма", "Diagram"), attributes: headerLink.merging([
                .link: "app-toggle:" + mermaidKey,
                .toolTip: L10n.text("Показать визуальную диаграмму Mermaid", "Show rendered Mermaid diagram")
            ]) { $1 }))
            header.append(NSAttributedString(string: "   ", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
            header.append(NSAttributedString(string: L10n.text("Открыть", "Expand"), attributes: headerLink.merging([
                .link: "app-mermaid-open", .blockCopy: code.text,
                .toolTip: L10n.text("Открыть диаграмму в отдельном окне с масштабированием", "Open diagram in a separate zoomable window")
            ]) { $1 }))
        }
        if let tableKey {
            header.append(NSAttributedString(string: "   ", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
            header.append(NSAttributedString(string: L10n.text("Показать таблицей", "Show as table"), attributes: headerLink.merging([
                .link: "app-toggle:" + tableKey,
                .toolTip: L10n.text("Показать эти данные настоящей таблицей", "Show this data as a real table")
            ]) { $1 }))
        }
        if tooWide {
            header.append(NSAttributedString(string: "   ", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
            header.append(NSAttributedString(string: L10n.text("Открыть без переноса", "Open unwrapped"), attributes: headerLink.merging([
                .link: "app-code-open", .blockCopy: code.text,
                .toolTip: L10n.text("Рисунок шире колонки: открыть его в отдельном окне без переноса строк",
                                    "The drawing is wider than the column: open it in a separate window without line wrapping")
            ]) { $1 }))
        }
        header.append(NSAttributedString(string: "\t", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
        let copyText = code.copyText
        let feedback = view.copyFeedback.flatMap { $0.id == item.id && $0.block == index ? $0.succeeded : nil }
        let commandsOnly = copyText != code.text
        if code.isShell, !copyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            header.append(view.terminalControl(attributes: [.link: "app-code-terminal", .blockCopy: copyText, .quoteIndex: index]))
            header.append(NSAttributedString(string: "    ", attributes: [.font: NSFont.systemFont(ofSize: 11)]))
        }
        header.append(view.copyControl(
            feedback: feedback,
            description: commandsOnly ? L10n.text("Скопировать команды без приглашения и вывода", "Copy the commands without prompts or output")
                                      : L10n.text("Скопировать код", "Copy the code"),
            label: commandsOnly ? L10n.text("Копировать команды", "Copy commands") : L10n.text("Копировать", "Copy"),
            tint: AppPalette.ns.accentDeep, attributes: [.link: "app-block-copy", .blockCopy: copyText, .quoteIndex: index]))
        let headerRange = append(header, to: result, style: paragraph(indent + pad, tail - pad) {
            $0.lineSpacing = 0; $0.minimumLineHeight = 22
        }, after: 8, before: 6)
        result.addAttribute(.rightTabInset, value: -(tail - pad), range: headerRange)

        if let mermaidError {
            let notice = NSMutableAttributedString()
            let icon = NSTextAttachment()
            icon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold).applying(.init(hierarchicalColor: AppPalette.ns.problemInk)))
            icon.bounds = NSRect(x: 0, y: -2, width: 13, height: 13)
            notice.append(NSAttributedString(attachment: icon))
            notice.append(NSAttributedString(
                string: " " + L10n.text("Ошибка диаграммы Mermaid: ", "Mermaid diagram error: ") + mermaidError,
                attributes: [.font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: AppPalette.ns.problemInk]
            ))
            append(notice, to: result, style: paragraph(indent + pad, tail - pad) { $0.lineSpacing = 2 }, after: 8)
        }

        // Body: highlighted, optionally numbered, diff lines tinted.
        let text = shown.joined(separator: "\n")
        let codeText = NSMutableAttributedString(string: text, attributes: [.font: bodyFont, .foregroundColor: AppPalette.ns.ink])
        if code.isDiff {
            var location = 0
            for line in shown {
                let length = (line as NSString).length
                let range = NSRange(location: location, length: length)
                if line.hasPrefix("+"), !line.hasPrefix("+++") {
                    codeText.addAttributes([.diffLine: "+", .foregroundColor: AppPalette.ns.diffAddText], range: range)
                } else if line.hasPrefix("-"), !line.hasPrefix("---") {
                    codeText.addAttributes([.diffLine: "-", .foregroundColor: AppPalette.ns.diffDelText], range: range)
                } else if line.hasPrefix("@@") {
                    codeText.addAttribute(.foregroundColor, value: Syntax.keyword, range: range)
                } else if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
                    codeText.addAttribute(.foregroundColor, value: AppPalette.ns.muted, range: range)
                }
                location += length + 1
            }
        } else {
            for token in SyntaxHighlighter.tokens(in: text, language: code.language) where NSMaxRange(token.range) <= codeText.length {
                codeText.addAttribute(.foregroundColor, value: Self.color(token.kind), range: token.range)
                if token.kind == .comment, let italic = Syntax.commentFont { codeText.addAttribute(.font, value: italic, range: token.range) }
            }
        }
        if numbered {
            var location = 0
            for (number, line) in shown.enumerated() {
                let length = (line as NSString).length
                // Empty lines carry the number on their newline.
                if location < codeText.length || number == 0 {
                    codeText.addAttribute(.codeLineNumber, value: number + 1,
                                          range: NSRange(location: min(location, max(0, codeText.length - 1)), length: codeText.length > 0 ? 1 : 0))
                }
                location += length + 1
            }
        }
        if codeText.length == 0 { codeText.append(NSAttributedString(string: " ", attributes: [.font: mono])) }
        append(codeText, to: result, style: paragraph(bodyIndent, tail - pad) {
            // Box drawing joins line to line only without extra leading.
            $0.lineSpacing = code.isDrawing ? 0 : 2; $0.lineBreakMode = wrapping
        }, after: collapsible ? 4 : 0)

        if collapsible {
            let hidden = lines.count - shown.count
            let title = expanded ? L10n.text("Свернуть", "Collapse")
                                 : L10n.text("Показать ещё \(hidden) \(Self.russianLines(hidden))", "Show \(hidden) more \(hidden == 1 ? "line" : "lines")")
            let toggle = NSAttributedString(string: (expanded ? "▴ " : "▾ ") + title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: AppPalette.ns.accentDeep,
                .link: "app-toggle:" + key
            ])
            append(toggle, to: result, style: paragraph(indent + pad, tail - pad) { $0.lineSpacing = 0 }, after: 0)
        }
        result.addAttribute(.codeCard, value: key, range: NSRange(location: start, length: result.length - start))
        appendSpacer(to: result, height: 20)
    }

    private mutating func renderMermaidCard(code: MarkdownCode, image: NSImage, imageSize: NSSize, toggleKey: String,
                                            into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat) {
        let cardKey = nextKey("c")
        let index = copyIndex; copyIndex += 1
        let start = result.length
        let pad = Self.cardPadding
        appendMermaidHeader(code: code, toggleKey: toggleKey, copyIndex: index, canExpand: true,
                            into: result, indent: indent, tail: tail)

        let maxWidth = max(160, width - 10 - (indent + pad) + (tail - pad) - 2)
        let maxHeight: CGFloat = 520
        let natural = imageSize.width > 0 && imageSize.height > 0 ? imageSize : image.size
        let scale = min(1, maxWidth / max(1, natural.width), maxHeight / max(1, natural.height))
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = NSRect(x: 0, y: 0, width: (natural.width * scale).rounded(), height: (natural.height * scale).rounded())
        let bodyLine = NSMutableAttributedString(attachment: attachment)
        bodyLine.addAttributes([
            .link: "app-mermaid-open",
            .blockCopy: code.text,
            .toolTip: L10n.text("Нажмите, чтобы увеличить диаграмму", "Click to expand diagram")
        ], range: NSRange(location: 0, length: bodyLine.length))
        append(bodyLine, to: result, style: paragraph(indent + pad, tail - pad) { $0.lineSpacing = 0 }, after: 4)
        result.addAttribute(.codeCard, value: cardKey, range: NSRange(location: start, length: result.length - start))
        appendSpacer(to: result, height: 20)
    }

    private mutating func renderMermaidPendingCard(code: MarkdownCode, toggleKey: String,
                                                   into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat) {
        let cardKey = nextKey("c")
        let index = copyIndex; copyIndex += 1
        let start = result.length
        let pad = Self.cardPadding
        appendMermaidHeader(code: code, toggleKey: toggleKey, copyIndex: index, canExpand: false,
                            into: result, indent: indent, tail: tail)
        let pending = NSAttributedString(string: L10n.text("Отрисовка диаграммы…", "Rendering diagram…"), attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: AppPalette.ns.muted
        ])
        append(pending, to: result, style: paragraph(indent + pad, tail - pad) { $0.lineSpacing = 2 }, after: 4)
        result.addAttribute(.codeCard, value: cardKey, range: NSRange(location: start, length: result.length - start))
        appendSpacer(to: result, height: 20)
    }

    private mutating func appendMermaidHeader(code: MarkdownCode, toggleKey: String, copyIndex index: Int, canExpand: Bool,
                                              into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat) {
        let pad = Self.cardPadding
        let small = NSFont.systemFont(ofSize: 11, weight: .medium)
        let headerLink: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: AppPalette.ns.accentDeep]
        let header = NSMutableAttributedString(string: "mermaid", attributes: [.font: small, .foregroundColor: AppPalette.ns.muted])
        header.append(NSAttributedString(string: "   ", attributes: [.font: small]))
        header.append(NSAttributedString(string: L10n.text("Исходник", "Source"), attributes: headerLink.merging([
            .link: "app-toggle:" + toggleKey,
            .toolTip: L10n.text("Показать исходный код Mermaid", "Show Mermaid source code")
        ]) { $1 }))
        if canExpand {
            header.append(NSAttributedString(string: "   ", attributes: [.font: small]))
            header.append(NSAttributedString(string: L10n.text("Открыть", "Expand"), attributes: headerLink.merging([
                .link: "app-mermaid-open", .blockCopy: code.text,
                .toolTip: L10n.text("Открыть диаграмму в отдельном окне с масштабированием", "Open diagram in a separate zoomable window")
            ]) { $1 }))
        }
        header.append(NSAttributedString(string: "\t", attributes: [.font: small]))
        let feedback = view.copyFeedback.flatMap { $0.id == item.id && $0.block == index ? $0.succeeded : nil }
        header.append(view.copyControl(
            feedback: feedback,
            description: L10n.text("Скопировать код Mermaid", "Copy Mermaid source"),
            label: L10n.text("Копировать", "Copy"),
            tint: AppPalette.ns.accentDeep,
            attributes: [.link: "app-block-copy", .blockCopy: code.text, .quoteIndex: index]
        ))
        let headerRange = append(header, to: result, style: paragraph(indent + pad, tail - pad) {
            $0.lineSpacing = 0; $0.minimumLineHeight = 22
        }, after: 8, before: 6)
        result.addAttribute(.rightTabInset, value: -(tail - pad), range: headerRange)
    }

    private mutating func renderQuote(_ text: String, into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat) {
        let index = copyIndex; copyIndex += 1
        let start = result.length
        let pad: CGFloat = 16
        // The pasteboard gets the visible text without Markdown marks or link targets.
        let plain = TranscriptLinks.render(text, attributes: [:]).string
        let feedback = view.copyFeedback.flatMap { $0.id == item.id && $0.block == index ? $0.succeeded : nil }
        let controlAttributes: [NSAttributedString.Key: Any] = [.link: "app-quote-copy", .quoteCopy: plain, .quoteIndex: index]
        let control = NSMutableAttributedString(attributedString: view.copyControl(
            feedback: feedback, description: L10n.text("Скопировать текст блока", "Copy the block text"),
            label: L10n.text("Копировать", "Copy"), attributes: controlAttributes))
        var body = NSMutableAttributedString()
        renderBlocks(text, into: body, indent: indent + pad, tail: tail - pad)
        // Quoted prose is a shade quieter than the answer; links and other colours stay.
        body.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: body.length)) { value, range, _ in
            if value as? NSColor == .labelColor { body.addAttribute(.foregroundColor, value: AppPalette.ns.inkSoft, range: range) }
        }
        // The control sits at the trailing edge of the first line when that line leaves room for it;
        // otherwise it gets its own row above the text so it never overlaps the text.
        let string = body.string as NSString
        let first = string.paragraphRange(for: NSRange(location: 0, length: 0))
        let content = NSRange(location: first.location, length: max(0, first.length - 1))
        let available = width - 10 - (indent + pad) + (tail - pad)
        let lineWidth = body.attributedSubstring(from: content).size().width
        if body.length > 0, !string.substring(with: content).contains("\t"),
           lineWidth + control.size().width + 24 <= available,
           let style = (body.attribute(.blockParagraphStyle, at: first.location, effectiveRange: nil) as? NSParagraphStyle)?
               .mutableCopy() as? NSMutableParagraphStyle {
            let font = content.length > 0 ? body.attribute(.font, at: content.location, effectiveRange: nil) ?? self.body[.font]! : self.body[.font]!
            let inline = NSMutableAttributedString(string: "\t", attributes: [.font: font])
            inline.append(control)
            body.insert(inline, at: NSMaxRange(content))
            let line = NSRange(location: first.location, length: first.length + inline.length)
            body.addAttributes([.paragraphStyle: style, .blockParagraphStyle: style, .rightTabInset: -(tail - pad)], range: line)
            // Spacing before a paragraph is outside the card's drawn area; a short spacer row pads the top.
            let spacer = paragraph(indent + pad, tail - pad) { $0.minimumLineHeight = 12; $0.maximumLineHeight = 12; $0.lineSpacing = 0; $0.paragraphSpacingBefore = 8 }
            body.insert(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 4),
                                                                      .paragraphStyle: spacer, .blockParagraphStyle: spacer]), at: 0)
        } else {
            // Keep the control paragraph aligned as one unit, including its newline.
            control.append(NSAttributedString(string: "\n", attributes: controlAttributes))
            let spacer = paragraph(indent + pad, tail - pad) { $0.minimumLineHeight = 8; $0.maximumLineHeight = 8; $0.lineSpacing = 0; $0.paragraphSpacingBefore = 8 }
            let header = NSMutableAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 4),
                                                                              .paragraphStyle: spacer, .blockParagraphStyle: spacer])
            append(control, to: header, style: paragraph(indent + pad, tail - pad) {
                $0.alignment = .right; $0.lineSpacing = 0
            }, after: 2)
            header.append(body)
            body = header
        }
        result.append(body)
        trimTrailingSpacing(result, from: start, to: 0)
        result.addAttribute(.quoteCard, value: index, range: NSRange(location: start, length: result.length - start))
        appendSpacer(to: result, height: 20)
    }

    private mutating func renderCallout(_ callout: MarkdownCallout, into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat) {
        let key = nextKey("n")
        let start = result.length
        let pad: CGFloat = 16
        // Spacing before a paragraph is outside the card's drawn area; a short spacer row pads the top.
        let topSpacer = paragraph(indent + pad, tail - pad) {
            $0.minimumLineHeight = 10; $0.maximumLineHeight = 10; $0.lineSpacing = 0; $0.paragraphSpacingBefore = 6
        }
        result.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 4), .paragraphStyle: topSpacer, .blockParagraphStyle: topSpacer
        ]))
        let (symbol, color, title) = Self.calloutStyle(callout.kind)
        let line = NSMutableAttributedString()
        let attachment = NSTextAttachment()
        attachment.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold).applying(.init(hierarchicalColor: color)))
        attachment.bounds = NSRect(x: 0, y: -2.5, width: 15, height: 15)
        line.append(NSAttributedString(attachment: attachment))
        line.append(NSAttributedString(string: "  ", attributes: body))
        // The icon keeps the kind's hue; the title uses its darker ink so it reads on the wash.
        let titleColor: NSColor = switch callout.kind {
        case .warning, .action: AppPalette.ns.attentionInk
        case .caution: AppPalette.ns.problemInk
        case .important: color
        default: AppPalette.ns.accentDeep
        }
        line.append(inline(callout.title ?? title, font: NSFont.systemFont(ofSize: 13, weight: .semibold), color: titleColor))
        append(line, to: result, style: paragraph(indent + pad, tail - pad) { $0.lineSpacing = 0 }, after: 6)
        renderBlocks(callout.body, into: result, indent: indent + pad, tail: tail - pad)
        trimTrailingSpacing(result, from: start, to: 0)
        result.addAttribute(.calloutCard, value: callout.kind.rawValue + "|" + key, range: NSRange(location: start, length: result.length - start))
        appendSpacer(to: result, height: 24)
    }

    /// Front matter as a quiet two-column card; tags read as `#tag`.
    private mutating func renderProperties(_ properties: [MarkdownProperty], into result: NSMutableAttributedString,
                                           indent: CGFloat, tail: CGFloat) {
        let key = nextKey("p")
        let start = result.length
        let pad = Self.cardPadding
        let nameWidth = min(160, max(70, properties.map { ($0.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12)]).width }.max() ?? 0) + 16)
        let spacer = paragraph(indent + pad, tail - pad) { $0.minimumLineHeight = 8; $0.maximumLineHeight = 8; $0.lineSpacing = 0 }
        result.append(NSAttributedString(string: "\n", attributes: [.font: NSFont.systemFont(ofSize: 4), .paragraphStyle: spacer, .blockParagraphStyle: spacer]))
        for (number, property) in properties.enumerated() {
            let line = NSMutableAttributedString(string: property.name + "\t", attributes: [
                .font: NSFont.systemFont(ofSize: 12), .foregroundColor: AppPalette.ns.muted
            ])
            let isTags = ["tags", "tag", "aliases"].contains(property.name.lowercased())
            if property.values.isEmpty {
                line.append(NSAttributedString(string: "—", attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: AppPalette.ns.muted]))
            }
            for (offset, value) in property.values.enumerated() {
                if offset > 0 { line.append(NSAttributedString(string: isTags ? "  " : ", ", attributes: [.font: NSFont.systemFont(ofSize: 13)])) }
                if isTags {
                    line.append(NSAttributedString(string: (property.name.lowercased() == "aliases" ? "" : "#") + value.trimmingCharacters(in: CharacterSet(charactersIn: "#")), attributes: [
                        .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: AppPalette.ns.accentDeep,
                        .inlineChip: TranscriptLinks.Chip.file.rawValue
                    ]))
                } else {
                    line.append(inline(value, font: NSFont.systemFont(ofSize: 13)))
                }
            }
            append(line, to: result, style: paragraph(indent + pad, tail - pad) {
                $0.headIndent = indent + pad + nameWidth
                $0.tabStops = [NSTextTab(textAlignment: .left, location: indent + pad + nameWidth)]
                $0.lineSpacing = 2
            }, after: number == properties.count - 1 ? 0 : 3)
        }
        result.addAttribute(.codeCard, value: key, range: NSRange(location: start, length: result.length - start))
        appendSpacer(to: result, height: 20)
    }

    static let tableRowLimit = 100
    static let drawingMinimumFontSize: CGFloat = 8.5

    /// `sourceKey`: the table was drawn in a code block, and this toggle shows that text again.
    private mutating func renderTable(_ table: MarkdownTable, into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat,
                                      sourceKey: String? = nil) {
        let tableKey = nextKey("t")
        let index = copyIndex; copyIndex += 1
        let feedback = view.copyFeedback.flatMap { $0.id == item.id && $0.block == index ? $0.succeeded : nil }
        let small = NSFont.systemFont(ofSize: 11, weight: .medium)
        let toolbar = NSMutableAttributedString()
        let box = TableBox(table)
        func action(_ symbol: String, _ title: String, _ link: String, tooltip: String) {
            if toolbar.length > 0 { toolbar.append(NSAttributedString(string: "   ", attributes: [.font: small])) }
            let attachment = NSTextAttachment()
            attachment.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10, weight: .medium).applying(.init(paletteColors: [AppPalette.ns.muted])))
            attachment.bounds = NSRect(x: 0, y: -1.5, width: 12, height: 12)
            let part = NSMutableAttributedString(attachment: attachment)
            part.append(NSAttributedString(string: " " + title, attributes: [.font: small, .foregroundColor: AppPalette.ns.muted]))
            part.addAttributes([.link: link, .tableData: box, .quoteIndex: index, .toolTip: tooltip], range: NSRange(location: 0, length: part.length))
            toolbar.append(part)
        }
        do {
            if let sourceKey {
                action("text.alignleft", L10n.text("Как текст", "As text"), "app-toggle:" + sourceKey,
                       tooltip: L10n.text("Показать исходный текст таблицы, как его написал агент", "Show the table's original text as the agent wrote it"))
            }
            action("doc.on.doc", "Markdown", "app-table:md", tooltip: L10n.text("Скопировать таблицу в Markdown", "Copy the table as Markdown"))
            action("tablecells", "TSV", "app-table:tsv",
                   tooltip: L10n.text("Скопировать для Numbers и Excel (значения через табуляцию)", "Copy for Numbers and Excel (tab-separated values)"))
            action("arrow.up.left.and.arrow.down.right", L10n.text("Открыть", "Open"), "app-table:open",
                   tooltip: L10n.text("Открыть таблицу в отдельном окне с прокруткой", "Open the table in a separate scrollable window"))
        }
        if let feedback {
            toolbar.insert(NSAttributedString(string: (feedback ? "✓ " + L10n.text("Скопировано", "Copied") : L10n.text("Не удалось скопировать", "Could not copy")) + "   ",
                                              attributes: [.font: small, .foregroundColor: feedback ? AppPalette.ns.accent : AppPalette.ns.problem]), at: 0)
        }
        append(toolbar, to: result, style: paragraph(indent, tail) { $0.alignment = .right; $0.lineSpacing = 0 }, after: 4, before: 4)
        let start = result.length
        // Very long tables show their first rows until expanded; copy and the window keep every row.
        let limited = table.rows.count > Self.tableRowLimit + 1 && !view.expandedBlocks.contains(tableKey)
        let shown = limited ? MarkdownTable(rows: Array(table.rows.prefix(Self.tableRowLimit + 1)), alignments: table.alignments) : table
        result.append(TranscriptTables.render(shown, attributes: body, options: options,
                                              imageWidth: max(48, width / CGFloat(max(1, table.alignments.count)) - 20)))
        if table.rows.count > Self.tableRowLimit + 1 {
            let total = table.rows.count - 1
            let title = limited ? L10n.text("Показать все \(total) \(Self.russianLines(total))", "Show all \(total) rows")
                                : L10n.text("Свернуть до \(Self.tableRowLimit) строк", "Collapse to \(Self.tableRowLimit) rows")
            append(NSAttributedString(string: (limited ? "▾ " : "▴ ") + title, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: AppPalette.ns.accentDeep,
                .link: "app-toggle:" + tableKey
            ]), to: result, style: paragraph(indent, tail) { $0.lineSpacing = 0 }, after: 0, before: 6)
        }
        // Table paragraphs keep their own styles; keep a gap after the table.
        if result.length > start { appendSpacer(to: result, height: 8) }
    }

    private mutating func renderImage(alt: String, source: String, into result: NSMutableAttributedString, indent: CGFloat, tail: CGFloat) {
        let url = source.hasPrefix("http://") || source.hasPrefix("https://") ? TranscriptLinks.destination(source)
            : TranscriptImagePaths.file(source, options: options)
        if let url, url.isFileURL, !Self.isKnownUnreadableImage(at: url) || Self.image(at: url) != nil {
            let tile = TranscriptImageTile(url, shape: .whole(maxWidth: min(520, max(120, width + tail - indent - 8)), maxHeight: 420))
            append(tile.text(), to: result, style: paragraph(indent, tail) { $0.lineSpacing = 0 }, after: alt.isEmpty ? 10 : 2, before: 4)
            if !alt.isEmpty {
                append(NSAttributedString(string: alt, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: AppPalette.ns.muted]),
                       to: result, style: paragraph(indent, tail), after: 10)
            }
            return
        }
        // Remote images are never downloaded; they stay a link the user can open.
        let line = NSMutableAttributedString()
        let attachment = NSTextAttachment()
        attachment.image = NSImage(systemSymbolName: "photo", accessibilityDescription: L10n.text("Изображение", "Image"))?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .regular).applying(.init(paletteColors: [AppPalette.ns.muted])))
        attachment.bounds = NSRect(x: 0, y: -2, width: 15, height: 13)
        line.append(NSAttributedString(attachment: attachment))
        let title = alt.isEmpty ? (url?.lastPathComponent ?? source) : alt
        var style = body
        if let url { style[.link] = url; style[.foregroundColor] = AppPalette.ns.accentDeep; style[.toolTip] = url.absoluteString }
        else { style[.foregroundColor] = AppPalette.ns.muted; style[.toolTip] = L10n.text("Изображение не найдено: ", "Image not found: ") + source }
        line.append(NSAttributedString(string: " " + title, attributes: style))
        append(line, to: result, style: paragraph(indent, tail), after: 10)
    }

    /// Previews of the image files an answer links to but does not show itself (`start` is where the answer begins).
    private func appendImages(into result: NSMutableAttributedString, from start: Int) {
        guard TranscriptImagePaths.mayHaveFiles(item.text) else { return }
        var shown = Set<URL>()
        result.enumerateAttribute(.imagePreview, in: NSRange(location: start, length: result.length - start)) { value, _, _ in
            if let url = value as? URL { shown.insert(url.standardizedFileURL) }
        }
        let files = TranscriptImagePaths.files(in: item.text, options: options)
            .filter { !shown.contains($0) && !Self.isKnownUnreadableImage(at: $0) }
        guard let first = files.first else { return }
        let available = max(120, width - 16)
        if files.count == 1 {
            append(TranscriptImageTile(first, shape: .whole(maxWidth: min(360, available), maxHeight: 240)).text(), to: result,
                   style: paragraph(0, -4) { $0.lineSpacing = 0 }, after: 10, before: 4)
            return
        }
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let header = NSMutableAttributedString(string: L10n.text("Изображения: \(files.count)", "Images: \(files.count)") + "   ",
                                               attributes: [.font: font, .foregroundColor: AppPalette.ns.muted])
        header.append(NSAttributedString(string: L10n.text("Смотреть все", "View all"), attributes: [
            .font: font, .foregroundColor: AppPalette.ns.accentDeep, .link: "app-gallery:" + item.id
        ]))
        append(header, to: result, style: paragraph(0, -4) { $0.lineSpacing = 0 }, after: 6, before: 6)
        append(TranscriptImageStrip.render(files, available: available), to: result,
               style: paragraph(0, 0) { $0.lineSpacing = TranscriptImageStrip.gap; $0.lineBreakMode = .byCharWrapping }, after: 8)
    }

    /// Cheap check for text that may get image previews or a sources list when it stops growing.
    static func mayHaveFooter(_ text: String) -> Bool { mayHaveSources(text) || TranscriptImagePaths.mayHaveFiles(text) }

    /// A collapsed list of the web pages an answer links to.
    private mutating func appendSources(into result: NSMutableAttributedString, nodes: [MarkdownNode], lines: [String]) {
        // Every source has a scheme or starts with www.; fewer such marks than the threshold cannot make a list,
        // and most answers skip the link detector entirely.
        guard Self.mayHaveSources(item.text) else { return }
        let sources = Self.webSources(in: item.text, nodes: nodes, lines: lines)
        guard sources.count >= Self.sourcesThreshold else { return }
        let key = item.id + "#sources"
        let open = view.expandedBlocks.contains(key)
        let title = (open ? "▾ " : "▸ ") + L10n.text("Источники · \(sources.count)", "Sources · \(sources.count)")
        append(NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: AppPalette.ns.muted,
            .link: "app-toggle:" + key
        ]), to: result, style: paragraph(0, -4) { $0.lineSpacing = 0 }, after: open ? 4 : 6, before: 4)
        guard open else { return }
        for (number, source) in sources.enumerated() {
            let line = NSMutableAttributedString(string: "\(number + 1).\t", attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular), .foregroundColor: AppPalette.ns.muted
            ])
            let host = source.url.host?.replacingOccurrences(of: #"^www\."#, with: "", options: .regularExpression) ?? source.url.absoluteString
            line.append(NSAttributedString(string: host, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: AppPalette.ns.accentDeep,
                .link: source.url, .toolTip: source.url.absoluteString
            ]))
            if let title = source.title, title != host, title != source.url.absoluteString {
                line.append(NSAttributedString(string: " — " + title, attributes: [
                    .font: NSFont.systemFont(ofSize: 12), .foregroundColor: AppPalette.ns.muted
                ]))
            }
            append(line, to: result, style: paragraph(4, -4) {
                $0.headIndent = 28; $0.tabStops = [NSTextTab(textAlignment: .left, location: 28)]; $0.lineSpacing = 1
            }, after: number == sources.count - 1 ? 6 : 2)
        }
    }

    /// At least `sourcesThreshold` occurrences of "://" or "www." in the text.
    static func mayHaveSources(_ text: String) -> Bool {
        var count = 0
        for marker in ["://", "www."] {
            var rest = text[...]
            while let found = rest.range(of: marker) {
                count += 1
                if count >= sourcesThreshold { return true }
                rest = rest[found.upperBound...]
            }
        }
        return false
    }

    /// Web pages the answer links to, in order of first appearance. Parses the Markdown once more;
    /// the renderer passes its own nodes and lines to the other overload instead.
    nonisolated static func webSources(in text: String) -> [(url: URL, title: String?)] {
        if let cached = WebSourceScan.cached(text) { return cached }
        return webSources(in: text, nodes: MarkdownBlocks.nodes(text), lines: MarkdownBlocks.lines(text))
    }

    /// `nodes` and `lines` must come from `MarkdownBlocks.nodes(text)` and `MarkdownBlocks.lines(text)`.
    /// The result is memoized by the exact text: a message re-renders many times (every streaming tick, each
    /// toggle, the re-render when a turn finishes) and the link detector is the expensive part.
    nonisolated static func webSources(in text: String, nodes: [MarkdownNode], lines: [String]) -> [(url: URL, title: String?)] {
        if let cached = WebSourceScan.cached(text) { return cached }
        var result: [(url: URL, title: String?)] = []
        var seen = Set<String>()
        func add(_ url: URL, _ title: String?) {
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https", url.host != nil else { return }
            var key = url.absoluteString
            if key.hasSuffix("/") { key.removeLast() }
            if seen.insert(key).inserted { result.append((url, title)) }
        }
        // Code blocks are literal and are not sources.
        let prose = nodes.compactMap { node -> String? in
            if case .code = node.block { return nil }
            guard node.lines.lowerBound >= 0, node.lines.upperBound <= lines.count else { return nil }
            return lines[node.lines].joined(separator: "\n")
        }.joined(separator: "\n")
        let ns = prose as NSString
        var linked = Set<Int>()
        if let markdownLink = WebSourceScan.markdownLink {
            for match in markdownLink.matches(in: prose, range: NSRange(location: 0, length: ns.length)) {
                if let url = URL(string: ns.substring(with: match.range(at: 2))) { add(url, ns.substring(with: match.range(at: 1))) }
                for offset in 0..<match.range.length { linked.insert(match.range.location + offset) }
            }
        }
        if let detector = WebSourceScan.detector {
            for match in detector.matches(in: prose, range: NSRange(location: 0, length: ns.length)) where !linked.contains(match.range.location) {
                if let url = match.url { add(url, nil) }
            }
        }
        WebSourceScan.remember(text, result)
        return result
    }

    // MARK: Helpers

    private mutating func nextKey(_ kind: String) -> String {
        defer { blockCounter += 1 }
        return "\(item.id)#\(kind)\(blockCounter)"
    }

    private func inline(_ text: String, font: NSFont = .systemFont(ofSize: 14), color: NSColor = AppPalette.ns.ink) -> NSAttributedString {
        TranscriptImagePaths.renderInline(text, attributes: [.font: font, .foregroundColor: color], options: options, maxWidth: max(120, width - 40))
    }

    private func paragraph(_ indent: CGFloat, _ tail: CGFloat, _ configure: (NSMutableParagraphStyle) -> Void = { _ in }) -> NSMutableParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.lineSpacing = 4
        style.lineBreakMode = .byWordWrapping
        style.firstLineHeadIndent = indent; style.headIndent = indent; style.tailIndent = tail
        configure(style)
        return style
    }

    /// Appends a block, ending it with a newline. The first paragraph gets `before`, the last gets `after`.
    @discardableResult
    private func append(_ text: NSAttributedString, to result: NSMutableAttributedString, style: NSParagraphStyle,
                        after: CGFloat, before: CGFloat = 0, continuation: NSParagraphStyle? = nil) -> NSRange {
        let block = NSMutableAttributedString(attributedString: text)
        if !block.string.hasSuffix("\n") {
            let font = block.length > 0 ? block.attribute(.font, at: block.length - 1, effectiveRange: nil) ?? body[.font]! : body[.font]!
            block.append(NSAttributedString(string: "\n", attributes: [.font: font]))
        }
        let string = block.string as NSString
        var paragraphs: [NSRange] = []
        string.enumerateSubstrings(in: NSRange(location: 0, length: string.length), options: [.byParagraphs, .substringNotRequired]) { _, _, enclosing, _ in
            paragraphs.append(enclosing)
        }
        for (index, range) in paragraphs.enumerated() {
            let paragraphStyle = ((index == 0 ? style : continuation ?? style).mutableCopy() as! NSMutableParagraphStyle)
            paragraphStyle.paragraphSpacingBefore = index == 0 ? before : 0
            paragraphStyle.paragraphSpacing = index == paragraphs.count - 1 ? after : (continuation == nil ? style.paragraphSpacing : 0)
            block.addAttributes([.paragraphStyle: paragraphStyle, .blockParagraphStyle: paragraphStyle], range: range)
        }
        let start = result.length
        result.append(block)
        return NSRange(location: start, length: block.length)
    }

    private func appendSpacer(to result: NSMutableAttributedString, height: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.minimumLineHeight = height; style.maximumLineHeight = height
        result.append(NSAttributedString(string: "\n", attributes: [
            .font: NSFont.systemFont(ofSize: 4), .paragraphStyle: style, .blockParagraphStyle: style
        ]))
    }

    /// The last paragraph inside a card sets the card's bottom padding.
    private func trimTrailingSpacing(_ result: NSMutableAttributedString, from start: Int, to spacing: CGFloat) {
        guard result.length > start else { return }
        let last = (result.string as NSString).paragraphRange(for: NSRange(location: result.length - 1, length: 0))
        guard let style = (result.attribute(.blockParagraphStyle, at: last.location, effectiveRange: nil) as? NSParagraphStyle)?
            .mutableCopy() as? NSMutableParagraphStyle else { return }
        style.paragraphSpacing = spacing
        result.addAttributes([.paragraphStyle: style, .blockParagraphStyle: style], range: last)
    }

    /// Adaptive syntax colours from the active theme.
    enum Syntax {
        nonisolated static var keyword: NSColor { AppPalette.ns.syntaxKeyword }
        nonisolated static var type: NSColor { AppPalette.ns.syntaxType }
        nonisolated static var comment: NSColor { AppPalette.ns.syntaxComment }
        /// Fonts are immutable; the value is built once.
        nonisolated(unsafe) static let commentFont: NSFont? = {
            let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            let italic = NSFontManager.shared.convert(mono, toHaveTrait: .italicFontMask)
            return italic.fontDescriptor.symbolicTraits.contains(.italic) ? italic : nil
        }()
    }

    static func color(_ kind: SyntaxHighlighter.Kind) -> NSColor {
        switch kind {
        case .keyword: AppPalette.ns.syntaxKeyword
        case .string: AppPalette.ns.syntaxString
        case .comment: AppPalette.ns.syntaxComment
        case .number: AppPalette.ns.syntaxNumber
        case .type: AppPalette.ns.syntaxType
        case .key: AppPalette.ns.syntaxType
        case .variable: AppPalette.ns.syntaxVariable
        case .attribute: AppPalette.ns.syntaxAttribute
        }
    }

    static func calloutStyle(_ kind: MarkdownCallout.Kind) -> (String, NSColor, String) {
        switch kind {
        case .note: ("info.circle.fill", AppPalette.ns.accent, L10n.text("Заметка", "Note"))
        case .tip: ("lightbulb.fill", AppPalette.ns.accent, L10n.text("Совет", "Tip"))
        case .important: ("exclamationmark.bubble.fill", Syntax.keyword, L10n.text("Важно", "Important"))
        case .warning: ("exclamationmark.triangle.fill", AppPalette.ns.attention, L10n.text("Внимание", "Warning"))
        case .caution: ("xmark.octagon.fill", AppPalette.ns.problem, L10n.text("Осторожно", "Caution"))
        case .action: ("hand.raised.fill", AppPalette.ns.attention, L10n.text("Нужен ваш ответ", "Your answer is needed"))
        }
    }

    static func russianLines(_ count: Int) -> String {
        let tens = count % 100, ones = count % 10
        if (11...14).contains(tens) { return "строк" }
        if ones == 1 { return "строку" }
        if (2...4).contains(ones) { return "строки" }
        return "строк"
    }

    nonisolated(unsafe) private static let images = NSCache<NSString, NSImage>()
    nonisolated private static let imageQueue = DispatchQueue(label: AppIdentity.bundleID + ".transcript-image", qos: .userInitiated)
    nonisolated private static let imageLock = NSLock()
    /// Posted on `@MainActor` when an off-main image decode finishes populating the cache.
    public nonisolated static let didLoadImageNotification = Notification.Name(AppIdentity.bundleID + ".transcript-image-loaded")
    /// Short TTL cache of file modification times so `drawChip` and streaming renders do not stat the same path on every frame.
    nonisolated(unsafe) private static var imageModCache: [String: (modified: TimeInterval, checkedAt: ContinuousClock.Instant)] = [:]
    nonisolated(unsafe) private static var inFlightImages: Set<String> = []
    nonisolated(unsafe) private static var unreadableImages: Set<String> = []
    /// Sizes in points of the images decoded so far: text laid out again keeps its place while a bitmap is decoded anew.
    nonisolated(unsafe) private static var imageSizes: [String: NSSize] = [:]
    nonisolated private static let imageModTTL: Duration = .seconds(2)
    /// Memory pressure (`TranscriptCaches.release`).
    static func releaseImages() {
        images.removeAllObjects()
        imageLock.withLock {
            imageModCache.removeAll()
            inFlightImages.removeAll()
            unreadableImages.removeAll()
        }
    }

    /// True if an off-main decode attempt has already confirmed the file cannot be decoded as an image.
    static func isKnownUnreadableImage(at url: URL) -> Bool {
        imageLock.withLock { unreadableImages.contains(url.path) }
    }

    static func imageSize(at url: URL) -> NSSize? { imageLock.withLock { imageSizes[url.path] } }

    /// Decodes and caches the image off the main actor on the dedicated serial `DispatchQueue`.
    public nonisolated static func loadImage(at url: URL, pixels: Int = imagePixels) async -> NSImage? {
        await withCheckedContinuation { continuation in
            imageQueue.async {
                let decoded = decodeAndCacheOffMain(at: url, pixels: pixels)
                continuation.resume(returning: decoded)
            }
        }
    }

    /// Non-blocking cache lookup on `@MainActor`. On a cache miss or expired mtime TTL, schedules an off-main decode
    /// on `imageQueue` and posts `didLoadImageNotification` once ready so `@MainActor` never performs disk I/O.
    static func image(at url: URL, pixels: Int = imagePixels) -> NSImage? {
        let path = url.path, flight = "\(path)#\(pixels)"
        let now = ContinuousClock.now
        let (cached, needsLoad): (NSImage?, Bool) = imageLock.withLock {
            if let entry = imageModCache[path] {
                let key = "\(flight)#\(entry.modified)" as NSString
                let hit = images.object(forKey: key)
                let fresh = entry.checkedAt.duration(to: now) < imageModTTL
                if hit != nil && fresh { return (hit, false) }
                let schedule = inFlightImages.insert(flight).inserted
                return (hit, schedule)
            }
            let schedule = inFlightImages.insert(flight).inserted
            return (nil, schedule)
        }
        if needsLoad {
            imageQueue.async {
                let wasUnreadable = imageLock.withLock { unreadableImages.contains(path) }
                let decoded = decodeAndCacheOffMain(at: url, pixels: pixels)
                imageLock.withLock { _ = inFlightImages.remove(flight) }
                // An unchanged image is no news: redrawing it would check the file again, without end.
                // A first failure is news too: the placeholder becomes a link.
                if decoded == nil ? !wasUnreadable : decoded !== cached {
                    DispatchQueue.main.async {
                        NotificationCenter.default.post(name: didLoadImageNotification, object: url)
                    }
                }
            }
        }
        return cached
    }

    private nonisolated static func decodeAndCacheOffMain(at url: URL, pixels limit: Int) -> NSImage? {
        let path = url.path
        let now = ContinuousClock.now
        let modified: TimeInterval
        let cachedEntry: (modified: TimeInterval, checkedAt: ContinuousClock.Instant)? = imageLock.withLock { imageModCache[path] }
        if let entry = cachedEntry, entry.checkedAt.duration(to: now) < imageModTTL {
            modified = entry.modified
        } else {
            Perf.recordMainThreadIO("TranscriptMarkdown.image")
            modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            imageLock.withLock {
                if imageModCache.count > 256 { imageModCache.removeAll(keepingCapacity: true) }
                imageModCache[path] = (modified, now)
            }
        }
        let key = "\(path)#\(limit)#\(modified)" as NSString
        if let cached = images.object(forKey: key) { return cached }
        guard ["png", "jpg", "jpeg", "gif", "heic", "tiff", "tif", "bmp", "webp", "pdf"].contains(url.pathExtension.lowercased()),
              let (image, pixels) = downsampled(url, limit: limit) ?? NSImage(contentsOf: url).map({ image in
                  (image, image.representations.map { $0.pixelsWide * $0.pixelsHigh }.max() ?? 0) }),
              image.size.width > 0, image.size.height > 0 else {
            imageLock.withLock { _ = unreadableImages.insert(path) }
            return nil
        }
        imageLock.withLock {
            unreadableImages.remove(path)
            if imageSizes.count > 4096 { imageSizes.removeAll() }
            imageSizes[path] = image.size
        }
        images.totalCostLimit = imageCacheBytes
        // A PDF has no pixels of its own. A downsampled bitmap keeps the original size in points, which is not what it costs.
        images.setObject(image, forKey: key, cost: (pixels > 0 ? pixels : Int(image.size.width * image.size.height)) * 4)
        return image
    }
    /// Decoded bitmap bytes the image cache keeps; older images are re-read from their files.
    nonisolated static let imageCacheBytes = 64 << 20
    /// Raster images are decoded at most at this many pixels on the long side: twice the widest inline image (520 pt).
    nonisolated static let imagePixels = 1040
    /// A raster image larger than `limit` pixels as a thumbnail of that size with the original point size (so the layout
    /// is unchanged), with its pixel count; nil for PDFs, small images and unreadable files, which load as they are.
    nonisolated static func downsampled(_ url: URL, limit: Int = imagePixels) -> (image: NSImage, pixels: Int)? {
        guard url.pathExtension.lowercased() != "pdf", let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              max(width, height) > limit,
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: limit] as CFDictionary),
              thumbnail.width > 0, thumbnail.height > 0 else { return nil }
        // Points as NSImage(contentsOf:) gives them (pixels at the file's DPI); the thumbnail is already oriented.
        let dpi = (properties[kCGImagePropertyDPIWidth as String] as? Double).flatMap { $0 > 0 ? $0 : nil } ?? 72
        let scale = Double(max(width, height)) * 72 / dpi / Double(max(thumbnail.width, thumbnail.height))
        return (NSImage(cgImage: thumbnail, size: NSSize(width: Double(thumbnail.width) * scale, height: Double(thumbnail.height) * scale)),
                thumbnail.width * thumbnail.height)
    }
}

/// Shared state of `TranscriptMarkdown.webSources`: the matchers are built once (creating an `NSDataDetector`
/// per call dominated streaming re-renders) and the last results are kept by exact text. `webSources` is
/// `nonisolated`, so the cache is guarded by a lock.
private enum WebSourceScan {
    typealias Sources = [(url: URL, title: String?)]

    nonisolated(unsafe) static let markdownLink = try? NSRegularExpression(pattern: #"(?<!!)\[([^\]]+)\]\((https?://[^)\s]+)\)"#)
    nonisolated(unsafe) static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Most recent entry last. A streamed answer misses on every tick (its text grows), so the cache serves the
    /// re-renders of unchanged messages: toggles, the finish re-render, scrolling.
    static let capacity = 8
    private static let lock = NSLock()
    nonisolated(unsafe) private static var entries: [(text: String, sources: Sources)] = []

    static func cached(_ text: String) -> Sources? {
        lock.lock(); defer { lock.unlock() }
        guard let index = entries.lastIndex(where: { $0.text == text }) else { return nil }
        let entry = entries.remove(at: index)
        entries.append(entry)
        return entry.sources
    }

    static func remember(_ text: String, _ sources: Sources) {
        lock.lock(); defer { lock.unlock() }
        entries.removeAll { $0.text == text }
        entries.append((text, sources))
        if entries.count > capacity { entries.removeFirst(entries.count - capacity) }
    }
}

/// Rendered top-level blocks of answers, owned by a transcript view. A streaming update re-renders the whole
/// last message every 75 ms; with the cache only the block that grew and the blocks after it are rendered again.
/// An entry is reused when the parsed block and everything else its rendering read are unchanged: its position
/// in the answer (the counters that number controls and toggles), the column width, the link options, the
/// section it opens, the open state of its toggles and the copy feedback on its controls. The view drops the
/// cache when the conversation switches, a turn finishes or a style change (zoom, appearance) arrives.
@MainActor final class TranscriptRenderCache {
    struct Dependencies: Equatable {
        var block: MarkdownBlock
        /// First block of the body: a heading there gets no space above.
        var first: Bool
        /// A list item knows whether it closes its list.
        var nextIsListItem: Bool
        var width: CGFloat
        var copyIndex: Int
        var blockCounter: Int
        var baseDirectory: String?
        var source: String?
    }

    struct Entry {
        var dependencies: Dependencies
        var text: NSAttributedString
        /// Copy controls and toggle keys the block consumed, including those of nested blocks.
        var copyCount: Int
        var blockCount: Int
        /// Open toggles of this block at render time.
        var expanded: Set<String>
        /// Copy feedback shown on one of this block's controls at render time.
        var feedback: Bool?
    }

    /// Items kept, least recently rendered first out.
    static let itemLimit = 64
    var isEnabled = true
    var hits = 0
    var misses = 0
    /// Bumped by every style invalidation; tests check that zoom and appearance changes drop the cache.
    private(set) var styleGeneration = 0
    private var items: [String: [Int: Entry]] = [:]
    private var order: [String] = []

    var itemCount: Int { items.count }

    func entry(item: String, block index: Int, dependencies: Dependencies) -> Entry? {
        guard isEnabled, let entry = items[item]?[index], entry.dependencies == dependencies else { return nil }
        return entry
    }

    func store(_ entry: Entry, item: String, block index: Int) {
        guard isEnabled else { return }
        items[item, default: [:]][index] = entry
        touch(item)
    }

    /// Drops the entries past the current block count of an item (a block merged into its predecessor).
    func trim(item: String, blockCount: Int) {
        guard var entries = items[item] else { return }
        let stale = entries.keys.filter { $0 >= blockCount }
        guard !stale.isEmpty else { return }
        for key in stale { entries.removeValue(forKey: key) }
        if entries.isEmpty { items.removeValue(forKey: item); order.removeAll { $0 == item } } else { items[item] = entries }
    }

    func removeAll() {
        items.removeAll(); order.removeAll()
    }

    /// Fonts, colors blended at render time and tab stops depend on the style; every entry is stale.
    func invalidateStyles() {
        styleGeneration += 1
        removeAll()
    }

    private func touch(_ item: String) {
        if order.last == item { return }
        order.removeAll { $0 == item }
        order.append(item)
        while order.count > Self.itemLimit, let oldest = order.first {
            order.removeFirst()
            items.removeValue(forKey: oldest)
        }
    }
}
