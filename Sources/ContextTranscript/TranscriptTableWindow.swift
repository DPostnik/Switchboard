import AppKit
import ContextCore

/// A wide table from an answer in its own window: native columns with horizontal
/// scrolling and resizable widths. Cells show text only; links stay in the chat.
@MainActor final class TranscriptTableWindow: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    static let cellIdentifier = NSUserInterfaceItemIdentifier("TranscriptTableCell")
    private static let regularFont = NSFont.systemFont(ofSize: 13)
    private static let monospacedDigitFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)
    private static var open: [TranscriptTableWindow] = []
    private let rows: [[String]]
    let alignments: [MarkdownTable.Alignment]
    private var window: NSWindow?
    private weak var tableView: NSTableView?
    private weak var scrollView: NSScrollView?
    private var themeObserver: NSObjectProtocol?

    static func show(_ table: MarkdownTable, relativeTo parent: NSWindow?) {
        let controller = TranscriptTableWindow(table)
        open.append(controller)
        controller.present(relativeTo: parent)
    }

    init(_ table: MarkdownTable, computeAlignments: (MarkdownTable) -> [MarkdownTable.Alignment] = { $0.displayAlignments }) {
        // Reuse the spreadsheet text: Markdown marks and link targets removed.
        rows = table.plainRows
        alignments = computeAlignments(table)
    }

    func makeTableView() -> NSTableView {
        let tableView = NSTableView()
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.allowsColumnReordering = false
        tableView.style = .fullWidth
        tableView.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        tableView.usesAutomaticRowHeights = true
        let header = rows.first ?? []
        for (index, title) in header.enumerated() {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(index)"))
            column.title = title
            let longest = rows.reduce(0) { max($0, index < $1.count ? $1[index].count : 0) }
            column.width = min(420, max(80, CGFloat(longest) * 7.5 + 16))
            column.minWidth = 40
            if alignments.indices.contains(index), alignments[index] == .right { column.headerCell.alignment = .right }
            tableView.addTableColumn(column)
        }
        tableView.dataSource = self
        tableView.delegate = self
        return tableView
    }

    private func present(relativeTo parent: NSWindow?) {
        let tableView = makeTableView()
        let scroll = NSScrollView()
        scroll.documentView = tableView
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        let width = min(1200, max(480, tableView.tableColumns.reduce(0) { $0 + $1.width } + 40))
        let height = min(720, max(240, CGFloat(rows.count) * 26 + 60))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = L10n.text("Таблица · \(max(0, rows.count - 1)) \(Self.russianRows(max(0, rows.count - 1)))",
                                 "Table · \(max(0, rows.count - 1)) \(rows.count - 1 == 1 ? "row" : "rows")")
        window.contentView = scroll
        window.isReleasedWhenClosed = false
        window.delegate = self
        if let parent {
            let frame = parent.frame
            window.setFrameOrigin(NSPoint(x: frame.midX - width / 2, y: frame.midY - height / 2))
        } else { window.center() }
        self.window = window
        self.tableView = tableView
        self.scrollView = scroll
        applyTheme()
        themeObserver = NotificationCenter.default.addObserver(forName: AppThemeStore.didChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.applyTheme() }
        }
        window.makeKeyAndOrderFront(nil)
    }

    private func applyTheme() {
        window?.appearance = AppThemeStore.shared.theme.nsAppearance
        window?.backgroundColor = DeskPalette.ns.canvas
        scrollView?.backgroundColor = DeskPalette.ns.canvas
        tableView?.backgroundColor = DeskPalette.ns.canvas
        tableView?.gridColor = DeskPalette.ns.border
        tableView?.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { max(0, rows.count - 1) }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let tableColumn, let column = Int(tableColumn.identifier.rawValue) else { return nil }
        let values = rows[row + 1]
        let field: NSTextField
        if let reused = tableView.makeView(withIdentifier: Self.cellIdentifier, owner: self) as? NSTextField {
            field = reused
        } else {
            field = NSTextField(wrappingLabelWithString: "")
            field.identifier = Self.cellIdentifier
            field.isSelectable = true
        }
        field.stringValue = column < values.count ? values[column] : ""
        field.textColor = DeskPalette.ns.ink
        let alignment: MarkdownTable.Alignment = alignments.indices.contains(column) ? alignments[column] : .left
        switch alignment {
        case .left:
            field.alignment = .left
            field.font = Self.regularFont
        case .center:
            field.alignment = .center
            field.font = Self.regularFont
        case .right:
            field.alignment = .right
            field.font = Self.monospacedDigitFont
        }
        return field
    }

    func windowWillClose(_ notification: Notification) {
        if let themeObserver { NotificationCenter.default.removeObserver(themeObserver); self.themeObserver = nil }
        Self.open.removeAll { $0 === self }
    }

    static func russianRows(_ count: Int) -> String {
        let tens = count % 100, ones = count % 10
        if (11...14).contains(tens) { return "строк" }
        if ones == 1 { return "строка" }
        if (2...4).contains(ones) { return "строки" }
        return "строк"
    }
}
