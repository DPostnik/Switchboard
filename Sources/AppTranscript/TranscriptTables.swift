import AppKit
import AppCore

extension NSAttributedString.Key {
    static let transcriptTableStyle = NSAttributedString.Key("AppTableStyle")
}

/// Native text blocks keep cells selectable and links interactive in the same
/// text view as prose. No HTML parsing, attachment screenshots or web view.
@MainActor enum TranscriptTables {
    static func render(_ model: MarkdownTable, attributes: [NSAttributedString.Key: Any],
                       options: TranscriptLinks.Options = TranscriptLinks.Options(), imageWidth: CGFloat = 180) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let table = NSTextTable()
        table.numberOfColumns = model.alignments.count
        table.layoutAlgorithm = .fixedLayoutAlgorithm
        table.collapsesBorders = true
        table.hidesEmptyCells = false
        table.setContentWidth(100, type: .percentageValueType)
        let alignments = model.displayAlignments
        // Wide tables: smaller type keeps columns readable in narrow panes.
        let wide = model.alignments.count >= 5
        let size: CGFloat = wide ? 12 : 13.5
        for (rowIndex, row) in model.rows.enumerated() {
            for (column, value) in row.enumerated() {
                let cell = TranscriptTableCell(table: table, startingRow: rowIndex, rowSpan: 1,
                                               startingColumn: column, columnSpan: 1)
                cell.rowCount = model.rows.count
                cell.setContentWidth(100 / CGFloat(table.numberOfColumns), type: .percentageValueType)
                cell.verticalAlignment = .topAlignment
                cell.setWidth(column == 0 ? 0 : 8, type: .absoluteValueType, for: .padding, edge: .minX)
                cell.setWidth(column == table.numberOfColumns - 1 ? 0 : 8, type: .absoluteValueType, for: .padding, edge: .maxX)
                cell.setWidth(6, type: .absoluteValueType, for: .padding, edge: .minY)
                cell.setWidth(6, type: .absoluteValueType, for: .padding, edge: .maxY)
                let style = NSMutableParagraphStyle()
                style.textBlocks = [cell]
                style.lineSpacing = 3
                style.lineBreakMode = .byWordWrapping
                switch alignments[column] {
                case .left: style.alignment = .left
                case .center: style.alignment = .center
                case .right: style.alignment = .right
                }
                var cellAttributes = attributes
                cellAttributes[.font] = NSFont.systemFont(ofSize: rowIndex == 0 ? size - 1 : size, weight: rowIndex == 0 ? .medium : .regular)
                cellAttributes[.foregroundColor] = rowIndex == 0 ? AppPalette.ns.muted : AppPalette.ns.ink
                if alignments[column] == .right, rowIndex > 0 {
                    cellAttributes[.font] = NSFont.monospacedDigitSystemFont(ofSize: size, weight: .regular)
                }
                cellAttributes[.paragraphStyle] = style
                cellAttributes[.transcriptTableStyle] = style
                result.append(TranscriptImagePaths.renderInline(value, attributes: cellAttributes, options: options, maxWidth: imageWidth))
                result.append(NSAttributedString(string: "\n", attributes: cellAttributes))
            }
        }
        return result
    }

    static func restoreStyles(in text: NSMutableAttributedString, range: NSRange) {
        text.enumerateAttribute(.transcriptTableStyle, in: range) { value, cellRange, _ in
            guard let style = value as? NSParagraphStyle else { return }
            text.addAttribute(.paragraphStyle, value: style, range: cellRange)
        }
    }
}

/// Draws light horizontal row separators only — no outer box border and no header background fill.
final class TranscriptTableCell: NSTextTableBlock {
    var rowCount = 0

    override func copy(with zone: NSZone? = nil) -> Any {
        let copy = super.copy(with: zone)
        (copy as? TranscriptTableCell)?.rowCount = rowCount
        return copy
    }

    override func drawBackground(withFrame frameRect: NSRect, in controlView: NSView?, characterRange charRange: NSRange,
                                 layoutManager: NSLayoutManager) {
        let top = startingRow == 0, bottom = startingRow + rowSpan >= rowCount
        guard !bottom else { return }
        let flipped = controlView?.isFlipped ?? true
        NSGraphicsContext.saveGraphicsState()
        (top ? AppPalette.ns.borderStrong : AppPalette.ns.border).setFill()
        NSRect(x: frameRect.minX, y: flipped ? frameRect.maxY - 1 : frameRect.minY, width: frameRect.width, height: 1).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}
