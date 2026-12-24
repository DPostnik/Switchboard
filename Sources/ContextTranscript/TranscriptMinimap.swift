import AppKit
import ContextCore

/// One navigable message or assistant response span in the chat minimap.
public struct TranscriptMinimapEntry: Equatable, Sendable {
    public let id: String
    public let isUser: Bool
    public let speaker: String
    public let preview: String
    /// Inclusive row indices in the full grouped transcript (`historyBacklog + previous`).
    public let rowRange: ClosedRange<Int>
    /// 1-based ordinal among navigable entries.
    public let ordinal: Int

    public init(id: String, isUser: Bool, speaker: String, preview: String, rowRange: ClosedRange<Int>, ordinal: Int) {
        self.id = id
        self.isUser = isUser
        self.speaker = speaker
        self.preview = preview
        self.rowRange = rowRange
        self.ordinal = ordinal
    }
}

/// One rendered horizontal tick mark in the minimap, representing either a single entry or a contiguous bucket.
public struct TranscriptMinimapTick: Equatable, Sendable {
    public let index: Int
    public let targetID: String
    public let isUser: Bool
    public let isBucketed: Bool
    public let speaker: String
    public let preview: String
    /// Inclusive row indices covered by this tick in the full grouped transcript.
    public let rowRange: ClosedRange<Int>
    /// Inclusive 0-based indices into the source `entries` array.
    public let entryRange: ClosedRange<Int>

    public init(index: Int, targetID: String, isUser: Bool, isBucketed: Bool, speaker: String, preview: String,
                rowRange: ClosedRange<Int>, entryRange: ClosedRange<Int>) {
        self.index = index
        self.targetID = targetID
        self.isUser = isUser
        self.isBucketed = isBucketed
        self.speaker = speaker
        self.preview = preview
        self.rowRange = rowRange
        self.entryRange = entryRange
    }
}

/// Pure geometry, grouping, bucketing, and visibility mapping for the chat message minimap.
public enum TranscriptMinimapLayout {
    public static let maxTicksCap = 60
    public static let slotHeight: CGFloat = 10
    public static let tickHeight: CGFloat = 2.5
    public static let verticalPadding: CGFloat = 8
    public static let userTickWidth: CGFloat = 14
    public static let assistantTickWidth: CGFloat = 10
    public static let bucketTickWidth: CGFloat = 12
    public static let hoverExtension: CGFloat = 3
    public static let minViewportWidth: CGFloat = 420
    public static let minViewportHeight: CGFloat = 140

    /// Extracts navigable entries from full grouped transcript rows (`historyBacklog + previous`).
    /// Each user message is one entry; each contiguous assistant response segment (commentary, collapsed
    /// tool groups, final answer, changes card) collapses into one assistant entry targeting its final answer.
    /// `preview` lets the transcript, which asks again on every streaming update, reuse previews of unchanged messages.
    public static func entries(from items: some Sequence<TranscriptItem>, language: AppLanguage = L10n.language,
                               preview: (TranscriptItem) -> String = { previewText($0.text) }) -> [TranscriptMinimapEntry] {
        var result: [TranscriptMinimapEntry] = []
        var segmentStart: Int?
        var segmentEnd: Int = -1
        var finalAnswer: TranscriptItem?
        var nonCommentary: TranscriptItem?
        var anyAssistant: TranscriptItem?

        func flushSegment() {
            defer {
                segmentStart = nil
                segmentEnd = -1
                finalAnswer = nil
                nonCommentary = nil
                anyAssistant = nil
            }
            guard let start = segmentStart, segmentEnd >= start,
                  let target = finalAnswer ?? nonCommentary ?? anyAssistant else { return }
            result.append(TranscriptMinimapEntry(
                id: target.id,
                isUser: false,
                speaker: target.speakerName,
                preview: preview(target),
                rowRange: start...segmentEnd,
                ordinal: result.count + 1
            ))
        }

        for (index, item) in items.enumerated() {
            if item.kind == "user" {
                flushSegment()
                result.append(TranscriptMinimapEntry(
                    id: item.id,
                    isUser: true,
                    speaker: L10n.text("Ты", "You", language: language),
                    preview: preview(item),
                    rowRange: index...index,
                    ordinal: result.count + 1
                ))
                continue
            }
            if segmentStart == nil { segmentStart = index }
            segmentEnd = index
            if item.kind == "assistant" {
                let hasText = item.text.contains { !$0.isWhitespace }
                if hasText {
                    if item.phase == "final_answer" { finalAnswer = item }
                    if item.phase != "commentary" { nonCommentary = item }
                }
                if hasText || anyAssistant == nil {
                    anyAssistant = item
                }
            }
        }
        flushSegment()
        return result
    }

    /// Maximum tick count that fits comfortably inside `availableHeight`, capped at `maxTicksCap`.
    public static func maxTicks(forAvailableHeight availableHeight: CGFloat) -> Int {
        let usable = availableHeight - 2 * verticalPadding
        guard usable >= slotHeight * 2 else { return 0 }
        return min(maxTicksCap, max(0, Int((usable / slotHeight).rounded(.down))))
    }

    /// Maps navigable entries into at most `maxTicks` ticks. Returns empty when fewer than 2 entries exist.
    public static func ticks(from entries: [TranscriptMinimapEntry], maxTicks: Int = maxTicksCap) -> [TranscriptMinimapTick] {
        guard entries.count >= 2, maxTicks >= 2 else { return [] }
        if entries.count <= maxTicks {
            return entries.enumerated().map { index, entry in
                TranscriptMinimapTick(
                    index: index,
                    targetID: entry.id,
                    isUser: entry.isUser,
                    isBucketed: false,
                    speaker: entry.speaker,
                    preview: entry.preview,
                    rowRange: entry.rowRange,
                    entryRange: index...index
                )
            }
        }
        let count = entries.count
        var result: [TranscriptMinimapTick] = []
        result.reserveCapacity(maxTicks)
        for bucket in 0..<maxTicks {
            let start = (bucket * count) / maxTicks
            let end = ((bucket + 1) * count) / maxTicks
            guard start < end else { continue }
            let slice = entries[start..<end]
            let representative: TranscriptMinimapEntry
            if bucket == maxTicks - 1 {
                representative = slice.last!
            } else {
                representative = slice.first(where: \.isUser) ?? slice.first!
            }
            let rowRange = slice.first!.rowRange.lowerBound...slice.last!.rowRange.upperBound
            result.append(TranscriptMinimapTick(
                index: result.count,
                targetID: representative.id,
                isUser: representative.isUser,
                isBucketed: true,
                speaker: representative.speaker,
                preview: representative.preview,
                rowRange: rowRange,
                entryRange: start...(end - 1)
            ))
        }
        return result
    }

    /// Returns the inclusive tick range overlapping `visibleRows`. Clamps to the nearest edge if `visibleRows`
    /// lies solely on non-message chrome (such as a compaction divider or loading row) before/after all ticks.
    public static func visibleTickRange(in ticks: [TranscriptMinimapTick], visibleRows: ClosedRange<Int>?) -> ClosedRange<Int>? {
        guard !ticks.isEmpty, let visibleRows else { return nil }
        var firstVisible: Int?
        var lastVisible: Int?
        for (index, tick) in ticks.enumerated() {
            if tick.rowRange.upperBound >= visibleRows.lowerBound && tick.rowRange.lowerBound <= visibleRows.upperBound {
                if firstVisible == nil { firstVisible = index }
                lastVisible = index
            } else if firstVisible != nil {
                break
            }
        }
        if let first = firstVisible, let last = lastVisible { return first...last }
        if visibleRows.upperBound < ticks[0].rowRange.lowerBound { return 0...0 }
        if visibleRows.lowerBound > ticks[ticks.count - 1].rowRange.upperBound {
            let last = ticks.count - 1
            return last...last
        }
        // Visible rows fell into a gap between two adjacent ticks (e.g. a standalone divider): highlight the preceding tick.
        for index in stride(from: ticks.count - 1, through: 0, by: -1) {
            if ticks[index].rowRange.upperBound < visibleRows.lowerBound {
                return index...index
            }
        }
        return 0...0
    }

    /// Maps a local flipped Y coordinate inside the minimap view to a tick index.
    public static func tickIndex(atY y: CGFloat, tickCount: Int, topPadding: CGFloat = verticalPadding,
                                 slotHeight: CGFloat = slotHeight, clamp: Bool) -> Int? {
        guard tickCount > 0, slotHeight > 0 else { return nil }
        let raw = Int(((y - topPadding) / slotHeight).rounded(.down))
        if clamp {
            return min(max(raw, 0), tickCount - 1)
        }
        guard raw >= 0, raw < tickCount else { return nil }
        return raw
    }

    /// Center Y coordinate (in flipped minimap coordinates) of `index`.
    public static func tickCenterY(index: Int, topPadding: CGFloat = verticalPadding, slotHeight: CGFloat = slotHeight) -> CGFloat {
        topPadding + (CGFloat(index) + 0.5) * slotHeight
    }

    /// Total height of the minimap bar for `tickCount` ticks.
    public static func barHeight(tickCount: Int, topPadding: CGFloat = verticalPadding, slotHeight: CGFloat = slotHeight) -> CGFloat {
        guard tickCount > 0 else { return 0 }
        return 2 * topPadding + CGFloat(tickCount) * slotHeight
    }

    private static let fenceScanLines = 64
    private static let fenceScanCharacters = 4_096
    /// Collapses whitespace and strips leading Markdown syntax for compact single-line previews.
    /// Reads only as many lines as the preview shows; behind a code block that already fills it, prose is looked for
    /// in the next `fenceScanLines` lines or `fenceScanCharacters` characters of code only.
    public static func previewText(_ raw: String, limit: Int = 96) -> String {
        var prose = "", codeFallback = ""
        var inFence = false
        var rest = raw[...]
        var linesLeft = fenceScanLines, charactersLeft = fenceScanCharacters
        func append(_ line: String, to text: inout String) {
            guard text.count <= limit else { return }
            if !text.isEmpty { text += " " }
            text += line.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        }
        while !rest.isEmpty, prose.count <= limit {
            let end: String.Index
            if inFence, codeFallback.count > limit {
                guard linesLeft > 0, let newline = rest.prefix(charactersLeft).firstIndex(where: \.isNewline) else { break }
                linesLeft -= 1
                charactersLeft -= rest.distance(from: rest.startIndex, to: newline) + 1
                end = newline
            } else {
                end = rest.firstIndex(where: \.isNewline) ?? rest.endIndex
            }
            var s = rest[..<end].trimmingCharacters(in: .whitespaces)
            rest = rest[end...].dropFirst()
            if s.hasPrefix("```") {
                inFence.toggle()
                continue
            }
            guard !s.isEmpty else { continue }
            if inFence {
                append(s, to: &codeFallback)
                continue
            }
            while let first = s.first, first == "#" || first == ">" {
                s.removeFirst()
                s = s.trimmingCharacters(in: .whitespaces)
            }
            if s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("+ ") {
                s = String(s.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            if !s.isEmpty { append(s, to: &prose) }
        }
        let cleaned = (prose.isEmpty ? codeFallback : prose).trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > limit else { return cleaned }
        let cutoff = cleaned.index(cleaned.startIndex, offsetBy: max(1, limit - 1))
        return String(cleaned[..<cutoff]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    /// Concise header counter for the hover preview pill (e.g. `3 / 12` or `12–14 / 120`).
    public static func counterText(for tick: TranscriptMinimapTick, totalEntries: Int) -> String {
        let start = tick.entryRange.lowerBound + 1
        let end = tick.entryRange.upperBound + 1
        if start == end {
            return "\(start) / \(totalEntries)"
        }
        return "\(start)–\(end) / \(totalEntries)"
    }

    /// Localized accessibility label for one minimap tick button.
    public static func accessibilityLabel(for tick: TranscriptMinimapTick, totalEntries: Int,
                                          language: AppLanguage = L10n.language) -> String {
        let start = tick.entryRange.lowerBound + 1
        let end = tick.entryRange.upperBound + 1
        let position: String
        if start == end {
            position = L10n.text("Сообщение \(start) из \(totalEntries)", "Message \(start) of \(totalEntries)", language: language)
        } else {
            position = L10n.text("Сообщения \(start)–\(end) из \(totalEntries)", "Messages \(start)–\(end) of \(totalEntries)", language: language)
        }
        let body = tick.preview.isEmpty ? L10n.text("Изображение", "Image", language: language) : tick.preview
        return "\(position) · \(tick.speaker): \(body)"
    }
}

/// Vertical column of short horizontal tick marks floating along the transcript's left edge.
/// Visible messages render darker; clicking or dragging jumps directly to that message.
@MainActor final class TranscriptMinimapView: NSView {
    static let viewWidth: CGFloat = 26
    static let tickLeadingInset: CGFloat = 5

    private(set) var ticks: [TranscriptMinimapTick] = []
    private(set) var totalEntries: Int = 0
    private(set) var visibleRange: ClosedRange<Int>?
    private(set) var hoveredIndex: Int?
    private var isDragging = false
    private var draggedIndex: Int?
    private var trackingArea: NSTrackingArea?
    private var accessibilityItems: [NSAccessibilityElement] = []

    var onSelectTick: ((TranscriptMinimapTick, _ animated: Bool) -> Void)?
    var onHoverTick: ((TranscriptMinimapTick?, _ centerY: CGFloat) -> Void)?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(ticks: [TranscriptMinimapTick], totalEntries: Int) {
        guard ticks != self.ticks || totalEntries != self.totalEntries else { return }
        self.ticks = ticks
        self.totalEntries = totalEntries
        if let hovered = hoveredIndex, hovered >= ticks.count {
            hoveredIndex = nil
            onHoverTick?(nil, 0)
        }
        if let range = visibleRange, ticks.isEmpty || range.upperBound >= ticks.count {
            visibleRange = nil
        }
        rebuildAccessibilityChildren()
        needsDisplay = true
    }

    func setVisibleRange(_ range: ClosedRange<Int>?) {
        guard range != visibleRange else { return }
        visibleRange = range
        updateAccessibilityValues()
        needsDisplay = true
    }

    func clearHover() {
        isDragging = false
        draggedIndex = nil
        guard hoveredIndex != nil else { return }
        hoveredIndex = nil
        onHoverTick?(nil, 0)
        needsDisplay = true
    }

    func applyTheme() {
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func resetCursorRects() {
        if !ticks.isEmpty {
            addCursorRect(bounds, cursor: .pointingHand)
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, alphaValue > 0.01, !ticks.isEmpty else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    override func scrollWheel(with event: NSEvent) {
        // Keep trackpad/wheel scrolling seamless even when the pointer rests on the tick column.
        nextResponder?.scrollWheel(with: event)
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        guard !isDragging else { return }
        setHovered(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let local = convert(event.locationInWindow, from: nil)
        guard let index = TranscriptMinimapLayout.tickIndex(atY: local.y, tickCount: ticks.count, clamp: true) else { return }
        isDragging = true
        draggedIndex = index
        setHovered(index)
        onSelectTick?(ticks[index], true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        let local = convert(event.locationInWindow, from: nil)
        guard let index = TranscriptMinimapLayout.tickIndex(atY: local.y, tickCount: ticks.count, clamp: true) else { return }
        setHovered(index)
        guard index != draggedIndex else { return }
        draggedIndex = index
        onSelectTick?(ticks[index], false)
    }

    override func mouseUp(with event: NSEvent) {
        guard isDragging else { return }
        isDragging = false
        draggedIndex = nil
        let local = convert(event.locationInWindow, from: nil)
        if !bounds.contains(local) {
            setHovered(nil)
        }
    }

    private func updateHover(with event: NSEvent) {
        guard !isDragging else { return }
        let local = convert(event.locationInWindow, from: nil)
        let index = TranscriptMinimapLayout.tickIndex(atY: local.y, tickCount: ticks.count, clamp: false)
        setHovered(index)
    }

    private func setHovered(_ index: Int?) {
        guard index != hoveredIndex else { return }
        hoveredIndex = index
        if let index, ticks.indices.contains(index) {
            onHoverTick?(ticks[index], TranscriptMinimapLayout.tickCenterY(index: index))
        } else {
            onHoverTick?(nil, 0)
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !ticks.isEmpty else { return }
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let inactiveColor = DeskPalette.ns.muted.withAlphaComponent(highContrast ? 0.48 : (DeskPalette.ns.isDark ? 0.30 : 0.26))
        let visibleColor = DeskPalette.ns.ink.withAlphaComponent(highContrast ? 0.92 : (DeskPalette.ns.isDark ? 0.80 : 0.68))
        let hoveredColor = DeskPalette.ns.ink
        let height = TranscriptMinimapLayout.tickHeight
        let radius = height / 2

        for (index, tick) in ticks.enumerated() {
            let centerY = TranscriptMinimapLayout.tickCenterY(index: index)
            let isHovered = hoveredIndex == index
            let isVisible = visibleRange?.contains(index) == true
            var width: CGFloat
            if tick.isBucketed {
                width = TranscriptMinimapLayout.bucketTickWidth
            } else {
                width = tick.isUser ? TranscriptMinimapLayout.userTickWidth : TranscriptMinimapLayout.assistantTickWidth
            }
            if isHovered { width += TranscriptMinimapLayout.hoverExtension }
            let rect = NSRect(x: Self.tickLeadingInset, y: (centerY - height / 2).rounded(), width: width, height: height)
            guard rect.intersects(dirtyRect) else { continue }
            let color = isHovered ? hoveredColor : (isVisible ? visibleColor : inactiveColor)
            color.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        }
    }

    // MARK: Accessibility

    override func isAccessibilityElement() -> Bool { false }
    override func accessibilityRole() -> NSAccessibility.Role? { .group }
    override func accessibilityLabel() -> String? { L10n.text("Навигация по сообщениям чата", "Chat message navigation") }
    override func accessibilityChildren() -> [Any]? { accessibilityItems }

    private func rebuildAccessibilityChildren() {
        accessibilityItems = ticks.enumerated().map { index, tick in
            TranscriptMinimapTickElement(parent: self, tick: tick, totalEntries: totalEntries, index: index)
        }
        updateAccessibilityValues()
    }

    private func updateAccessibilityValues() {
        let visibleText = L10n.text("Видно на экране", "Visible on screen")
        for (index, item) in accessibilityItems.enumerated() {
            let isVisible = visibleRange?.contains(index) == true
            item.setAccessibilityValue(isVisible ? visibleText : "")
        }
    }

    func screenFrame(forTick index: Int) -> NSRect {
        let centerY = TranscriptMinimapLayout.tickCenterY(index: index)
        let local = NSRect(x: 0, y: centerY - TranscriptMinimapLayout.slotHeight / 2,
                           width: bounds.width, height: TranscriptMinimapLayout.slotHeight)
        let inWindow = convert(local, to: nil)
        return window?.convertToScreen(inWindow) ?? inWindow
    }

    func activateTick(at index: Int) {
        guard ticks.indices.contains(index) else { return }
        onSelectTick?(ticks[index], true)
    }
}

private final class TranscriptMinimapTickElement: NSAccessibilityElement {
    private weak var owner: TranscriptMinimapView?
    private let tickIndex: Int

    @MainActor init(parent: TranscriptMinimapView, tick: TranscriptMinimapTick, totalEntries: Int, index: Int) {
        self.owner = parent
        self.tickIndex = index
        super.init()
        setAccessibilityParent(parent)
        setAccessibilityRole(.button)
        setAccessibilityLabel(TranscriptMinimapLayout.accessibilityLabel(for: tick, totalEntries: totalEntries))
    }

    override func accessibilityFrame() -> NSRect {
        let owner = self.owner
        let index = self.tickIndex
        return MainActor.assumeIsolated {
            owner?.screenFrame(forTick: index) ?? .zero
        }
    }

    override func accessibilityPerformPress() -> Bool {
        let owner = self.owner
        let index = self.tickIndex
        return MainActor.assumeIsolated {
            guard let owner else { return false }
            owner.activateTick(at: index)
            return true
        }
    }
}

/// Compact floating preview card shown beside the hovered minimap tick.
@MainActor final class TranscriptMinimapPreviewView: NSView {
    static let maxWidth: CGFloat = 240
    private let headerLabel = NSTextField(labelWithString: "")
    private let bodyLabel = NSTextField(wrappingLabelWithString: "")
    private var shown = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 10
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        alphaValue = 0
        isHidden = true

        headerLabel.font = NSFont.systemFont(ofSize: 11, weight: .medium)
        headerLabel.lineBreakMode = .byTruncatingTail
        headerLabel.maximumNumberOfLines = 1

        bodyLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        bodyLabel.lineBreakMode = .byTruncatingTail
        bodyLabel.maximumNumberOfLines = 2
        bodyLabel.preferredMaxLayoutWidth = Self.maxWidth - 20

        addSubview(headerLabel)
        addSubview(bodyLabel)
        applyTheme()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Never captures pointer events so hover tracking stays on the minimap and transcript.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    func applyTheme() {
        layer?.backgroundColor = DeskPalette.ns.surface.cgColor
        layer?.borderWidth = 1
        layer?.borderColor = DeskPalette.ns.borderStrong.cgColor
        layer?.shadowColor = DeskPalette.ns.shadow.withAlphaComponent(1).cgColor
        layer?.shadowOpacity = Float(min(1, DeskPalette.ns.shadow.alphaComponent * 1.8))
        headerLabel.textColor = DeskPalette.ns.muted
        bodyLabel.textColor = DeskPalette.ns.ink
    }

    /// Updates content and returns the desired card size.
    func update(tick: TranscriptMinimapTick, totalEntries: Int) -> NSSize {
        let counter = TranscriptMinimapLayout.counterText(for: tick, totalEntries: totalEntries)
        headerLabel.stringValue = "\(tick.speaker) · \(counter)"
        bodyLabel.stringValue = tick.preview.isEmpty ? L10n.text("Изображение", "Image") : tick.preview

        let padX: CGFloat = 10
        let padY: CGFloat = 7
        let gap: CGFloat = 3
        let maxContentWidth = Self.maxWidth - 2 * padX

        let headerSize = headerLabel.sizeThatFits(NSSize(width: maxContentWidth, height: 18))
        let bodySize = bodyLabel.sizeThatFits(NSSize(width: maxContentWidth, height: 34))
        let contentWidth = min(maxContentWidth, max(headerSize.width, bodySize.width, 96)).rounded(.up)
        let headerHeight = min(16, headerSize.height.rounded(.up))
        let bodyHeight = min(32, bodySize.height.rounded(.up))
        let totalHeight = padY + headerHeight + gap + bodyHeight + padY

        // Non-flipped AppKit coordinates: header at top, body below.
        bodyLabel.frame = NSRect(x: padX, y: padY, width: contentWidth, height: bodyHeight)
        headerLabel.frame = NSRect(x: padX, y: padY + bodyHeight + gap, width: contentWidth, height: headerHeight)
        return NSSize(width: contentWidth + 2 * padX, height: totalHeight)
    }

    func setShown(_ visible: Bool) {
        guard visible != shown else { return }
        shown = visible
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if visible {
            isHidden = false
            if reduceMotion {
                alphaValue = 1
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.10
                    animator().alphaValue = 1
                }
            }
        } else if reduceMotion {
            alphaValue = 0
            isHidden = true
        } else {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.10
                animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, !self.shown else { return }
                    self.isHidden = true
                }
            })
        }
    }
}
