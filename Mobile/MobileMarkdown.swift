import SwiftUI
import UIKit

/// Assistant answers on the phone: the desktop's block parser rendered with native controls.
/// Rendering is data only: nothing is fetched (images stay links) and code is never run.
struct MarkdownMessageView: View {
    let text: String
    /// Accessibility identifier of the first block, so UI tests can find the message text.
    var identifier: String?
    var depth = 0
    var secondary = false

    var body: some View {
        let blocks = depth > 3 ? [.paragraph(text)] : MarkdownBlocks.parse(text)
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                MarkdownBlockView(block: block, depth: depth, secondary: secondary)
                    // Consecutive list items read as one list.
                    .padding(.top, index > 0 && block.isListItem && blocks[index - 1].isListItem ? -5 : 0)
                    .identified(index == 0 ? identifier : nil)
            }
        }
    }
}

private extension MarkdownBlock {
    var isListItem: Bool { if case .listItem = self { true } else { false } }
}

extension View {
    @ViewBuilder func identified(_ identifier: String?) -> some View {
        if let identifier { accessibilityIdentifier(identifier) } else { self }
    }
}

struct MarkdownBlockView: View {
    let block: MarkdownBlock
    let depth: Int
    var secondary = false
    @Environment(\.mobilePalette) private var palette

    var body: some View {
        let color: UIColor = secondary ? palette.uiInkSoft : palette.uiInk
        switch block {
        case .paragraph(let text):
            SelectableText(text: MarkdownInline.uiKit(MarkdownInline.render(text, codeBackground: palette.code), color: color),
                           linkColor: palette.uiAccentDeep)
        case .heading(let level, let text):
            SelectableText(text: MarkdownInline.uiKit(MarkdownInline.render(text, codeBackground: palette.code), style: level == 1 ? .title3 : level == 2 ? .headline : .subheadline,
                                                      weight: .semibold, color: color),
                           linkColor: palette.uiAccentDeep)
                .padding(.top, 4)
                .accessibilityAddTraits(.isHeader)
        case .listItem(let item):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let checked = item.checked {
                    Image(systemName: checked ? "checkmark.square.fill" : "square")
                        .foregroundStyle(checked ? palette.accentDeep : palette.muted)
                        .accessibilityLabel(checked ? L10n.text("Выполнено", "Done") : L10n.text("Не выполнено", "Not done"))
                } else if case .ordered(let number) = item.marker {
                    Text("\(number).").monospacedDigit().foregroundStyle(palette.muted)
                } else {
                    Text(item.depth == 0 ? "•" : "◦").foregroundStyle(palette.muted)
                }
                SelectableText(text: MarkdownInline.uiKit(MarkdownInline.render(item.text, codeBackground: palette.code), color: color),
                               linkColor: palette.uiAccentDeep)
            }.padding(.leading, CGFloat(min(item.depth, 4)) * 18)
        case .code(let code):
            CodeCard(code: code)
        case .quote(let text):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5).fill(palette.quoteBar).frame(width: 3)
                VStack(alignment: .leading, spacing: 6) {
                    MarkdownMessageView(text: text, depth: depth + 1, secondary: true).foregroundStyle(palette.inkSoft)
                    CopyControl(title: L10n.text("Копировать", "Copy"), text: text, identifier: "copy-quote")
                        .foregroundStyle(palette.muted)
                }
            }.fixedSize(horizontal: false, vertical: true)
        case .callout(let callout):
            CalloutCard(callout: callout, depth: depth)
        case .table(let table):
            TableCard(table: table)
        case .rule:
            Divider().overlay(palette.stepRule).padding(.vertical, 4)
        case .image(let alt, let source):
            let title = alt.isEmpty ? L10n.text("Изображение", "Image") : alt
            if let url = URL(string: source), ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                // Opening is the user's choice; the phone never fetches agent-chosen images itself.
                Link(destination: url) { Label(title, systemImage: "photo") }.font(.subheadline).foregroundStyle(palette.accentDeep)
            } else {
                Label(title + " · " + L10n.text("файл на Mac", "file on Mac"), systemImage: "photo")
                    .font(.subheadline).foregroundStyle(palette.muted)
            }
        case .details(let summary, let body):
            DetailsBlock(summary: summary, text: body, depth: depth)
        case .footnote(let label, let text):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(label + ".").foregroundStyle(palette.muted)
                Text(MarkdownInline.render(text, codeBackground: palette.code)).foregroundStyle(palette.inkSoft)
            }.font(.caption)
        default:
            // Blocks added to the shared parser later (document metadata) are not part of chat answers.
            EmptyView()
        }
    }
}

private struct DetailsBlock: View {
    let summary: String
    let text: String
    let depth: Int
    @State private var expanded = false
    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            MarkdownMessageView(text: text, depth: depth + 1).padding(.top, 6)
        } label: {
            Text(MarkdownInline.render(summary)).font(.subheadline.weight(.semibold))
        }
    }
}

private struct CalloutCard: View {
    let callout: MarkdownCallout
    let depth: Int
    var body: some View {
        let style = Self.style(callout.kind)
        VStack(alignment: .leading, spacing: 6) {
            Label(callout.title ?? style.title, systemImage: style.icon)
                .font(.subheadline.weight(.semibold)).foregroundStyle(style.color)
            if !callout.body.isEmpty { MarkdownMessageView(text: callout.body, depth: depth + 1) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(style.color.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(style.color.opacity(0.22), lineWidth: 1))
    }
    static func style(_ kind: MarkdownCallout.Kind) -> (title: String, icon: String, color: Color) {
        switch kind {
        case .note: (L10n.text("Заметка", "Note"), "info.circle", .blue)
        case .tip: (L10n.text("Совет", "Tip"), "lightbulb", .green)
        case .important: (L10n.text("Важно", "Important"), "exclamationmark.bubble", .purple)
        case .warning: (L10n.text("Внимание", "Warning"), "exclamationmark.triangle", .orange)
        case .caution: (L10n.text("Осторожно", "Caution"), "xmark.octagon", .red)
        }
    }
}

/// Puts a selected fragment into the open chat's reply field as a quote.
struct QuoteSelectionAction {
    let handler: @MainActor (String) -> Void
    @MainActor func callAsFunction(_ text: String) { handler(text) }

    /// The selection as Markdown quote lines, appended after the current draft.
    static func appending(_ selection: String, to draft: String) -> String {
        let lines = selection.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: .newlines)
        let quote = lines.map { $0.isEmpty ? ">" : "> " + $0 }.joined(separator: "\n")
        let head = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return (head.isEmpty ? "" : head + "\n\n") + quote + "\n\n"
    }
}

private struct QuoteSelectionKey: EnvironmentKey {
    static var defaultValue: QuoteSelectionAction? { nil }
}

extension EnvironmentValues {
    var quoteSelection: QuoteSelectionAction? {
        get { self[QuoteSelectionKey.self] }
        set { self[QuoteSelectionKey.self] = newValue }
    }
}

/// Read-only text with the system selection handles, so a part of a message can be selected.
/// SwiftUI `Text` with `.textSelection` on iOS only copies a whole block.
struct SelectableText: UIViewRepresentable {
    let text: NSAttributedString
    /// Detect web links in literal text (user messages); Markdown links are already attributes.
    var detectsLinks = false
    /// Size to the text instead of the offered width, for bubbles.
    var hugsText = false
    var linkColor: UIColor? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.adjustsFontForContentSizeCategory = true
        view.dataDetectorTypes = detectsLinks ? .link : []
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.delegate = context.coordinator
        if let linkColor { view.linkTextAttributes = [.foregroundColor: linkColor] }
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.openURL = context.environment.openURL
        context.coordinator.quote = context.environment.quoteSelection
        if let linkColor { view.linkTextAttributes = [.foregroundColor: linkColor] }
        // Reassigning equal text would drop the user's selection on every redraw.
        guard context.coordinator.shown != text else { return }
        context.coordinator.shown = text
        view.attributedText = text
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let offered = proposal.width.flatMap { $0.isFinite ? $0 : nil }
        let limit = offered ?? .greatestFiniteMagnitude
        let height = ceil(uiView.sizeThatFits(CGSize(width: limit, height: .greatestFiniteMagnitude)).height)
        if let offered, !hugsText { return CGSize(width: offered, height: height) }
        let used = text.boundingRect(with: CGSize(width: limit, height: .greatestFiniteMagnitude),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).width
        return CGSize(width: min(limit, ceil(used)), height: height)
    }

    @MainActor final class Coordinator: NSObject, UITextViewDelegate {
        var openURL: OpenURLAction?
        var quote: QuoteSelectionAction?
        var shown: NSAttributedString?

        // Links go through the SwiftUI handler, so file paths open through the Mac as before.
        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content, let openURL else { return defaultAction }
            return UIAction { _ in openURL(url) }
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let quote, range.length > 0, NSMaxRange(range) <= textView.attributedText.length else { return nil }
            let selection = textView.attributedText.attributedSubstring(from: range).string
            let action = UIAction(title: L10n.text("Цитировать в ответ", "Quote in reply"), image: UIImage(systemName: "text.quote")) { _ in
                quote(selection)
            }
            // First, so it is not hidden behind the menu's overflow arrow.
            return UIMenu(children: [action] + suggestedActions)
        }
    }
}

/// A copy control that confirms in place.
struct CopyControl: View {
    let title: String
    let text: String
    var identifier: String?
    @State private var copied = false
    var body: some View {
        Button {
            UIPasteboard.general.string = text
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            copied = true
            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
        } label: {
            Label(copied ? L10n.text("Скопировано", "Copied") : title, systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.caption.weight(.medium))
        }.buttonStyle(.borderless).identified(identifier)
    }
}

struct CodeCard: View {
    let code: MarkdownCode
    @State private var expanded = false
    @Environment(\.mobilePalette) private var palette
    static let collapseAbove = 30, collapsedLines = 20, numberedFrom = 10

    var body: some View {
        let lines = MarkdownInline.highlightedLines(code, palette: palette)
        let collapsible = lines.count > Self.collapseAbove
        let shown = collapsible && !expanded ? Array(lines.prefix(Self.collapsedLines)) : lines
        let numbered = lines.count >= Self.numberedFrom
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(code.language.map { $0.lowercased() } ?? L10n.text("код", "code"))
                    .font(.caption.weight(.medium)).foregroundStyle(palette.muted)
                Spacer()
                CopyControl(title: code.isShell && code.copyText != code.text ? L10n.text("Копировать команды", "Copy commands") : L10n.text("Копировать", "Copy"),
                            text: code.copyText, identifier: "copy-code")
                    .foregroundStyle(palette.muted)
            }.padding(.horizontal, 12).padding(.vertical, 7)
            Divider().overlay(palette.stepRule)
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 0) {
                    ForEach(Array(shown.enumerated()), id: \.offset) { index, line in
                        GridRow {
                            if numbered {
                                Text("\(index + 1)").foregroundStyle(palette.muted.opacity(0.75)).gridColumnAlignment(.trailing)
                                    .accessibilityHidden(true)
                            }
                            Text(line.text).foregroundStyle(palette.ink).frame(maxWidth: .infinity, alignment: .leading)
                                .background { Rectangle().fill(line.change.map { $0 ? palette.diffAddWash : palette.diffDelWash } ?? .clear) }
                        }
                    }
                }
                .font(.system(.footnote, design: .monospaced))
                .padding(12)
            }
            if collapsible {
                Divider().overlay(palette.stepRule)
                Button { withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() } } label: {
                    Label(expanded ? L10n.text("Свернуть", "Collapse")
                                   : L10n.text("Показать ещё \(lines.count - Self.collapsedLines) строк", "Show \(lines.count - Self.collapsedLines) more lines"),
                          systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.medium)).foregroundStyle(palette.accentDeep).frame(maxWidth: .infinity).padding(.vertical, 8)
                }.buttonStyle(.borderless).accessibilityIdentifier("toggle-code")
            }
        }
        .background(palette.code, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }
}

struct TableCard: View {
    let table: MarkdownTable
    @Environment(\.mobilePalette) private var palette
    var body: some View {
        let alignments = table.displayAlignments
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(L10n.text("Таблица", "Table")).font(.caption.weight(.medium)).foregroundStyle(palette.muted)
                Spacer()
                Menu {
                    Button("Markdown") { UIPasteboard.general.string = table.markdown }
                    Button(L10n.text("TSV (для таблиц)", "TSV (for spreadsheets)")) { UIPasteboard.general.string = table.tabSeparated }
                } label: {
                    Label(L10n.text("Копировать", "Copy"), systemImage: "doc.on.doc").font(.caption.weight(.medium)).foregroundStyle(palette.muted)
                }.accessibilityIdentifier("copy-table")
            }.padding(.horizontal, 12).padding(.vertical, 7)
            Divider().overlay(palette.stepRule)
            // A narrow table fills the card; a wide one scrolls sideways.
            ViewThatFits(in: .horizontal) {
                grid(alignments).frame(maxWidth: .infinity)
                ScrollView(.horizontal, showsIndicators: false) { grid(alignments) }
            }
        }
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.border, lineWidth: 1))
    }
    private func grid(_ alignments: [MarkdownTable.Alignment]) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(Array(table.rows.enumerated()), id: \.offset) { row, cells in
                GridRow {
                    ForEach(Array(cells.enumerated()), id: \.offset) { column, cell in
                        Text(MarkdownInline.render(cell, codeBackground: palette.code))
                            .font(row == 0 ? .footnote.weight(.semibold) : .footnote).monospacedDigit()
                            .foregroundStyle(row == 0 ? palette.ink : palette.inkSoft)
                            .lineLimit(4)
                            .frame(maxWidth: 260, alignment: Self.alignment(column < alignments.count ? alignments[column] : .left))
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .frame(maxWidth: .infinity, alignment: Self.alignment(column < alignments.count ? alignments[column] : .left))
                            .background { Rectangle().fill(row == 0 ? palette.subtle : .clear) }
                    }
                }
                if row < table.rows.count - 1 {
                    Divider().overlay(row == 0 ? palette.borderStrong : palette.stepRule)
                }
            }
        }
    }
    static func alignment(_ value: MarkdownTable.Alignment) -> Alignment {
        switch value { case .left: .leading; case .center: .center; case .right: .trailing }
    }
}

/// Inline Markdown for one block: emphasis, code chips, links, highlights and footnote marks.
enum MarkdownInline {
    static let copyScheme = "contextdesk-copy"

    static func render(_ source: String, codeBackground: Color = Color(.tertiarySystemFill)) -> AttributedString {
        let prepared = footnoteMarks(source)
        var text = (try? AttributedString(markdown: prepared, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(prepared)
        // Inline code: a monospaced chip; a code span that names a file copies its path on tap.
        for run in text.runs where run.inlinePresentationIntent?.contains(.code) == true {
            let value = String(text[run.range].characters)
            text[run.range].font = .system(.callout, design: .monospaced)
            text[run.range].backgroundColor = codeBackground
            if looksLikePath(value), let url = copyURL(value) { text[run.range].link = url }
        }
        highlightMarks(&text)
        linkBareURLs(&text)
        return text
    }

    /// `render` output for `SelectableText`: SwiftUI fonts and colors do not carry over to UIKit,
    /// so emphasis, code chips, highlights and links are rebuilt from the run attributes.
    static func uiKit(_ text: AttributedString, style: UIFont.TextStyle = .body, weight: UIFont.Weight = .regular,
                      monospaced: Bool = false, color: UIColor = .label) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for run in text.runs {
            let intent = run.inlinePresentationIntent ?? []
            var traits: UIFontDescriptor.SymbolicTraits = []
            if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
            if intent.contains(.emphasized) { traits.insert(.traitItalic) }
            let code = intent.contains(.code)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font(code ? .callout : style, weight: weight, monospaced: monospaced || code, traits: traits),
                .foregroundColor: color,
            ]
            if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let background = run.attributes[AttributeScopes.SwiftUIAttributes.BackgroundColorAttribute.self] {
                attributes[.backgroundColor] = UIColor(background)
            }
            if let link = run.link { attributes[.link] = link }
            result.append(NSAttributedString(string: String(text[run.range].characters), attributes: attributes))
        }
        return result
    }

    /// Literal text (user messages, files, approval details) for `SelectableText`.
    static func uiKit(plain text: String, style: UIFont.TextStyle = .body, monospaced: Bool = false, color: UIColor = .label) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: font(style, monospaced: monospaced), .foregroundColor: color])
    }

    /// A Dynamic Type font: built at the default size, then scaled, so the text view follows size changes.
    private static func font(_ style: UIFont.TextStyle, weight: UIFont.Weight = .regular, monospaced: Bool = false,
                             traits: UIFontDescriptor.SymbolicTraits = []) -> UIFont {
        let size = UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
        var font = monospaced ? UIFont.monospacedSystemFont(ofSize: size, weight: weight) : UIFont.systemFont(ofSize: size, weight: weight)
        if !traits.isEmpty, let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits)) {
            font = UIFont(descriptor: descriptor, size: size)
        }
        return UIFontMetrics(forTextStyle: style).scaledFont(for: font)
    }

    /// One-line text for chat list previews.
    static func plain(_ source: String, limit: Int = 300) -> String {
        var parts: [String] = []
        for block in MarkdownBlocks.parse(String(source.prefix(4000))) {
            switch block {
            case .paragraph(let text), .heading(_, let text), .quote(let text), .footnote(_, let text): parts.append(text)
            case .listItem(let item): parts.append(item.text)
            case .callout(let callout): parts.append(callout.body)
            case .code(let code): parts.append(code.text.components(separatedBy: "\n").first ?? "")
            case .table(let table): parts.append((table.rows.first ?? []).joined(separator: " · "))
            case .image(let alt, _): parts.append(alt)
            case .details(let summary, _): parts.append(summary)
            default: break
            }
            if parts.joined().count > limit { break }
        }
        let line = parts.map { String(render($0).characters) }.joined(separator: " ")
            .replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        return String(line.prefix(limit))
    }

    static func copyURL(_ value: String) -> URL? {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics).flatMap { URL(string: copyScheme + ":" + $0) }
    }
    static func copiedValue(_ url: URL) -> String? {
        guard url.scheme == copyScheme else { return nil }
        return String(url.absoluteString.dropFirst(copyScheme.count + 1)).removingPercentEncoding
    }

    /// A Markdown link to a file (`[plan](docs/plan.md)`, `file:///…`), not to a website.
    static func filePath(_ url: URL) -> String? {
        if url.scheme == "file" { return url.path.isEmpty ? nil : url.path }
        guard url.scheme == nil, url.host == nil else { return nil }
        let value = url.relativeString.removingPercentEncoding ?? url.relativeString
        return looksLikePath(value) ? value : nil
    }
    /// A path-like code span: `Sources/App.swift`, `~/notes.md`, `/tmp/log:12`. URLs are not paths.
    static func looksLikePath(_ value: String) -> Bool {
        guard value.count < 300, !value.contains("://"), !value.contains("\n") else { return false }
        if value.hasPrefix("/") || value.hasPrefix("~/") || value.hasPrefix("./") || value.hasPrefix("../") { return value.count > 2 }
        return value.contains("/") && !value.contains(" ")
            && value.range(of: #"\.[A-Za-z0-9]{1,8}(:\d+)?$"#, options: .regularExpression) != nil
    }

    /// Short link text: host and path, without scheme and `www.`.
    static func shortened(_ url: URL, limit: Int = 40) -> String {
        var value = (url.host ?? url.absoluteString) + url.path
        if value.hasPrefix("www.") { value.removeFirst(4) }
        if value.hasSuffix("/") { value.removeLast() }
        return value.count > limit ? String(value.prefix(limit - 1)) + "…" : value
    }

    private static func footnoteMarks(_ source: String) -> String {
        guard source.contains("[^") else { return source }
        let digits: [Character: Character] = ["0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹"]
        var result = source
        let pattern = try! NSRegularExpression(pattern: #"\[\^([^\]\s]{1,12})\]"#)
        for match in pattern.matches(in: source, range: NSRange(source.startIndex..., in: source)).reversed() {
            guard let whole = Range(match.range, in: result), let label = Range(match.range(at: 1), in: result) else { continue }
            let value = String(result[label])
            let mark = value.allSatisfy(\.isNumber) ? String(value.compactMap { digits[$0] }) : "[" + value + "]"
            result.replaceSubrange(whole, with: mark)
        }
        return result
    }

    private static func highlightMarks(_ text: inout AttributedString) {
        let plain = String(text.characters)
        guard plain.contains("==") else { return }
        let pattern = try! NSRegularExpression(pattern: #"==([^=\n]+)=="#)
        for match in pattern.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)).reversed() {
            guard let whole = range(match.range, in: plain, of: text), let inner = range(match.range(at: 1), in: plain, of: text) else { continue }
            var marked = AttributedString(text[inner])
            marked.backgroundColor = Color.yellow.opacity(0.35)
            text.replaceSubrange(whole, with: marked)
        }
    }

    private static func linkBareURLs(_ text: inout AttributedString) {
        // Autolinked URLs show the address itself; shorten those, keep authored link text.
        for run in text.runs.reversed() {
            guard let url = run.link, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  String(text[run.range].characters) == url.absoluteString else { continue }
            var link = AttributedString(shortened(url))
            link.link = url
            text.replaceSubrange(run.range, with: link)
        }
        let plain = String(text.characters)
        guard plain.contains("http"), let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return }
        for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)).reversed() {
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  let target = range(match.range, in: plain, of: text) else { continue }
            if text[target].runs.contains(where: { $0.link != nil }) { continue }
            var link = AttributedString(shortened(url))
            link.link = url
            text.replaceSubrange(target, with: link)
        }
    }

    private static func range(_ range: NSRange, in plain: String, of text: AttributedString) -> Range<AttributedString.Index>? {
        guard let found = Range(range, in: plain) else { return nil }
        let start = text.characters.index(text.startIndex, offsetBy: plain.distance(from: plain.startIndex, to: found.lowerBound))
        let end = text.characters.index(start, offsetBy: plain.distance(from: found.lowerBound, to: found.upperBound))
        return start..<end
    }

    struct CodeLine { var text: AttributedString; var change: Bool? }

    /// Code split into highlighted lines; diff lines carry their change (true added, false removed).
    static func highlightedLines(_ code: MarkdownCode, palette: MobilePalette = .swissZinc) -> [CodeLine] {
        let lines = code.text.components(separatedBy: "\n")
        var styled = AttributedString(code.text)
        if code.text.utf16.count <= SyntaxHighlighter.limit, !code.isDiff {
            for token in SyntaxHighlighter.tokens(in: code.text, language: code.language) {
                guard let target = range(token.range, in: code.text, of: styled) else { continue }
                styled[target].foregroundColor = color(token.kind, palette: palette)
            }
        }
        var result: [CodeLine] = []
        var cursor = styled.startIndex
        for line in lines {
            let end = styled.characters.index(cursor, offsetBy: line.count)
            var value = AttributedString(styled[cursor..<end])
            if value.characters.isEmpty { value = AttributedString(" ") }
            let change: Bool? = code.isDiff && !line.hasPrefix("+++") && !line.hasPrefix("---")
                ? (line.hasPrefix("+") ? true : line.hasPrefix("-") ? false : nil) : nil
            result.append(CodeLine(text: value, change: change))
            cursor = end < styled.endIndex ? styled.characters.index(after: end) : end
        }
        return result
    }

    private static func color(_ kind: SyntaxHighlighter.Kind, palette: MobilePalette) -> Color {
        switch kind {
        case .keyword: palette.syntaxKeyword
        case .string: palette.syntaxString
        case .comment: palette.syntaxComment
        case .number: palette.syntaxNumber
        case .type: palette.syntaxType
        case .key: palette.accentDeep
        case .variable: palette.syntaxVariable
        case .attribute: palette.syntaxAttribute
        }
    }
}
