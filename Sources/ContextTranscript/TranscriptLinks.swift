import AppKit
import ContextCore
import Foundation
import UniformTypeIdentifiers

extension NSAttributedString.Key {
    /// Rounded background behind inline code and link chips; value is `TranscriptLinks.Chip`.
    static let inlineChip = NSAttributedString.Key("ContextDeskInlineChip")
    /// Highlighted prose (`==highlight==`), drawn per line fragment inside the message bubble.
    static let textHighlight = NSAttributedString.Key("ContextDeskTextHighlight")
    /// Line number of a file reference such as `View.swift:42`.
    static let fileLine = NSAttributedString.Key("ContextDeskFileLine")
}

/// Link parsing produces data only; opening is handled exclusively by a user click.
@MainActor public enum TranscriptLinks {
    enum Chip: Int { case code, file, chat }

    /// `switchboard-chat:<chat id>` links, written by the chat-search agent, open that chat in the app.
    public static let chatScheme = ChatLink.scheme
    /// Set by the app; without it chat links stay plain text.
    public static var openChat: ((String) -> Void)?
    /// Set by the app: opens the diff viewer for a turn's changes (chat ID, changes, repository-relative file to select);
    /// without it the changes card is hidden.
    public static var openTurnChanges: ((String?, TurnChanges, String?) -> Void)?

    /// How agent text is decorated in the transcript. Defaults keep the literal text.
    public struct Options {
        /// File links get an icon and a compact name.
        public var chips = false
        /// Relative paths in prose and inline code resolve against this directory.
        public var baseDirectory: URL?
        public var fileExists: @MainActor (String) -> Bool = { TranscriptLinks.cachedFileExists($0) }
        /// The document being shown, if any: `[[wiki links]]` resolve from it.
        public var source: URL?
        public init(chips: Bool = false, baseDirectory: URL? = nil, source: URL? = nil) {
            self.chips = chips; self.baseDirectory = baseDirectory; self.source = source
        }

        /// Vault lookup for `[[page]]`; the index is built only when a wiki link appears.
        func resolveWiki(_ target: String) -> URL? {
            guard let anchor = source ?? baseDirectory.map({ $0.appendingPathComponent(".", isDirectory: true) }) else { return nil }
            return WikiIndex.shared(for: anchor)?.resolve(target, from: source)
        }
    }

    public static func destination(_ value: String) -> URL? {
        if value.hasPrefix("/") {
            // Source references may include a line and optional column suffix, then a `#anchor`.
            let path = withoutLineSuffix(value)
            // `#` is also legal in names: `/src/C#/a.swift` has no anchor, nor does an existing `/notes/a#1.md`.
            guard let hash = value.lastIndex(of: "#"), !value[hash...].contains("/"), !cachedFileExists(path) else {
                return URL(fileURLWithPath: path)
            }
            return withAnchor(URL(fileURLWithPath: withoutLineSuffix(String(value[..<hash]))), String(value[value.index(after: hash)...]))
        }
        guard let url = URL(string: value), let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https": return url.host?.isEmpty == false ? url : nil
        case "mailto": return url
        case chatScheme: return openChat != nil && ChatLink.parseID(value) != nil ? url : nil
        case "file": return url.host == nil || url.host == "" || url.host == "localhost" ? url : nil
        default: return nil
        }
    }

    private static func withoutLineSuffix(_ value: String) -> String {
        String(value.dropLast(lineSuffix(value)?.count ?? 0))
    }

    /// `:line` or `:line:column` of a source reference, if present.
    static func lineSuffix(_ value: String) -> String? {
        value.range(of: #":\d+(?::\d+)?$"#, options: .regularExpression).map { String(value[$0]) }
    }

    /// An existing file named by an absolute or project-relative path, with an optional `:line` suffix.
    /// `explicit` marks a Markdown link target, where a bare file name is clearly meant as a path.
    static func fileReference(_ text: String, options: Options, explicit: Bool = false) -> (url: URL, line: String?)? {
        var path = text.trimmingCharacters(in: .whitespaces)
        guard !path.isEmpty, !path.contains(" ") || explicit || path.hasPrefix("/") || path.hasPrefix("~/"), !path.contains("://") else { return nil }
        var anchor: String?
        if let hash = path.firstIndex(of: "#"), hash != path.startIndex {
            anchor = String(path[path.index(after: hash)...])
            path = String(path[..<hash])
        }
        let line = lineSuffix(path)
        if let line { path.removeLast(line.count) }
        if path.hasPrefix("~/") { path = FileManager.default.homeDirectoryForCurrentUser.path + path.dropFirst(1) }
        let url: URL
        if path.hasPrefix("/") { url = URL(fileURLWithPath: path) }
        else if let base = options.baseDirectory, path.contains("/") || line != nil || explicit {
            let directory = base.hasDirectoryPath ? base : URL(fileURLWithPath: base.path, isDirectory: true)
            url = URL(fileURLWithPath: path, relativeTo: directory).standardizedFileURL
        } else { return nil }
        guard url.path.count > 1, options.fileExists(url.path) else { return nil }
        return (withAnchor(url, anchor), line)
    }

    /// A file URL carrying a heading anchor as its fragment.
    static func withAnchor(_ url: URL, _ anchor: String?) -> URL {
        guard let anchor, !anchor.isEmpty,
              let encoded = (anchor.removingPercentEncoding ?? anchor).addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
              let anchored = URL(string: url.absoluteString + "#" + encoded) else { return url }
        return anchored
    }

    /// GitHub-style heading slug, used to match `#anchor` links in either spelling.
    public static func slug(_ text: String) -> String {
        let decoded = (text.removingPercentEncoding ?? text).lowercased()
        var result = ""
        for character in decoded {
            if character.isLetter || character.isNumber || character == "_" || character == "-" { result.append(character) }
            else if character == " " { result.append("-") }
        }
        return result
    }

    private static let inlineHTML: [(NSRegularExpression?, String)] = [
        (try? NSRegularExpression(pattern: #"<!--.*?-->"#, options: [.dotMatchesLineSeparators]), ""),
        (try? NSRegularExpression(pattern: #"<br\s*/?>"#, options: [.caseInsensitive]), "\n"),
        (try? NSRegularExpression(pattern: #"<(b|strong)>(.+?)</\1>"#, options: [.caseInsensitive]), "**$2**"),
        (try? NSRegularExpression(pattern: #"<(i|em)>(.+?)</\1>"#, options: [.caseInsensitive]), "*$2*"),
        (try? NSRegularExpression(pattern: #"<code>(.+?)</code>"#, options: [.caseInsensitive]), "`$1`"),
    ]
    private static let wikiLink = try? NSRegularExpression(pattern: #"!?\[\[([^\[\]\n]+?)\]\]"#)

    /// Simple inline HTML and `[[wiki links]]` become Markdown before parsing; other HTML stays literal text.
    static func prepare(_ text: String) -> String {
        var text = text
        if text.contains("<") {
            for (expression, template) in inlineHTML {
                guard let expression else { continue }
                text = expression.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: template)
            }
        }
        guard text.contains("[["), let wikiLink else { return text }
        let source = text as NSString
        let result = NSMutableString(string: text)
        for match in wikiLink.matches(in: text, range: NSRange(location: 0, length: source.length)).reversed() {
            // Leave links inside inline code literal.
            let before = source.substring(to: match.range.location)
            if before.filter({ $0 == "`" }).count % 2 == 1 { continue }
            let inner = source.substring(with: match.range(at: 1)).replacingOccurrences(of: "\\|", with: "|")
            let parts = WikiIndex.parse(inner)
            var title = parts.alias ?? (parts.target.isEmpty ? (parts.anchor ?? inner) : parts.target)
            if parts.alias == nil, let anchor = parts.anchor, !parts.target.isEmpty { title += " › " + anchor }
            title = title.replacingOccurrences(of: "[", with: "\\[").replacingOccurrences(of: "]", with: "\\]")
            guard let encoded = inner.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { continue }
            result.replaceCharacters(in: match.range, with: "[\(title)](contextdesk-wiki:\(encoded))")
        }
        return result as String
    }

    /// Code spans, HTML tags and autolinks, and whole Markdown links come first, so an address inside them never becomes `url`.
    private static let bareURL = try? NSRegularExpression(pattern: #"""
        \\[\\`\[\]<] | (?<!`)(`++)(?s:.*?)(?<!`)\1(?!`) | <[a-z/!][^<>]*+>
        | \[(?:\\.|[^\[\]\\]|\[[^\[\]]*+\])*+\]\((?:\\.|<[^<>\n]*+>|[^()<\\]|\([^()]*+\))*+\)
        | (?<![\w])(?<url>https?://(?:(?!\*\*)[^\s<>"`|\\«»“”„])++)
        """#, options: [.caseInsensitive, .allowCommentsAndWhitespace])

    /// Wraps bare web addresses in `<…>`, which fixes where they end: Foundation's own detection takes a closing `]` into the link.
    static func protectBareURLs(_ text: String) -> String {
        guard text.contains("://"), let bareURL else { return text }
        let result = NSMutableString(string: text)
        for match in bareURL.matches(in: text, range: NSRange(location: 0, length: result.length)).reversed() {
            let range = match.range(withName: "url")
            guard range.location != NSNotFound else { continue }
            var url = result.substring(with: range)[...]
            while let last = url.last {
                let opening: Character? = last == ")" ? "(" : last == "]" ? "[" : nil
                if let opening {
                    guard url.count(where: { $0 == last }) > url.count(where: { $0 == opening }) else { break }
                } else if !".,;:!?*_~'\"…".contains(last) { break }
                url.removeLast()
            }
            guard !url.hasSuffix("://") else { continue }
            result.replaceCharacters(in: NSRange(location: range.location, length: url.utf16.count), with: "<\(url)>")
        }
        return result as String
    }

    public static func render(_ text: String, attributes: [NSAttributedString.Key: Any], options: Options = Options()) -> NSAttributedString {
        let text = prepare(text)
        // Plain prose needs no Markdown parser; it is the bulk of long documents.
        if !text.contains(where: { "*_`[]<>~\\!&=".contains($0) }), !text.contains("://"), !text.contains("www."), !text.contains("@") {
            let chunk = NSMutableAttributedString(string: text, attributes: attributes)
            if options.chips, text.contains("/"), text.contains(".") { linkPlainPaths(in: chunk, options: options) }
            linkChatReferences(in: chunk, options: options)
            return chunk
        }
        guard let markdown = try? AttributedString(markdown: protectBareURLs(text), options: .init(
            interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
        )) else { return NSAttributedString(string: text, attributes: attributes) }
        let result = NSMutableAttributedString()
        let baseFont = attributes[.font] as? NSFont ?? NSFont.systemFont(ofSize: 14)
        for run in markdown.runs {
            let content = String(markdown[run.range].characters)
            var style = attributes
            let intent = run.inlinePresentationIntent ?? []
            let isCode = intent.contains(.code)
            var font = baseFont
            if intent.contains(.stronglyEmphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if intent.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            style[.font] = font
            if intent.contains(.strikethrough) { style[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if isCode {
                style[.font] = NSFont.monospacedSystemFont(ofSize: max(10, baseFont.pointSize - 1.5), weight: .regular)
                if options.chips { style[.inlineChip] = Chip.code.rawValue }
            }
            if !isCode, let target = run.link, target.scheme == "contextdesk-wiki" {
                let inner = String(target.absoluteString.dropFirst("contextdesk-wiki:".count)).removingPercentEncoding ?? ""
                let parts = WikiIndex.parse(inner)
                if let url = parts.target.isEmpty ? options.source : options.resolveWiki(parts.target) {
                    result.append(link(content, url: withAnchor(url, parts.anchor), line: nil, style: style, options: options, keepText: true))
                } else {
                    // A page that does not exist (yet) stays readable but quiet.
                    style[.foregroundColor] = DeskPalette.ns.muted
                    style[.underlineStyle] = NSUnderlineStyle.single.rawValue | NSUnderlineStyle.patternDot.rawValue
                    style[.toolTip] = L10n.text("Страница не найдена: \(parts.target)", "Page not found: \(parts.target)")
                    result.append(NSAttributedString(string: content, attributes: style))
                }
                continue
            }
            if !isCode, let target = run.link, target.scheme == nil, target.relativeString.hasPrefix("#") {
                style[.link] = "contextdesk-anchor:" + slug(String(target.relativeString.dropFirst()))
                style[.foregroundColor] = DeskPalette.ns.accentDeep
                style[.toolTip] = L10n.text("Перейти к разделу", "Go to section")
                result.append(NSAttributedString(string: content, attributes: style))
                continue
            }
            if !isCode, let target = run.link {
                let raw = target.scheme == nil ? (target.relativeString.removingPercentEncoding ?? target.relativeString) : target.absoluteString
                let file = options.chips && target.scheme == nil ? fileReference(raw, options: options, explicit: true) : nil
                if let url = file?.url ?? destination(raw) {
                    result.append(link(content, url: url, line: file?.line ?? lineSuffix(raw), style: style, options: options))
                    continue
                }
            }
            if isCode, options.chips, let file = fileReference(content, options: options) {
                // Paths in inline code are the most common way agents cite files.
                result.append(link(content, url: file.url, line: file.line, style: style, options: options, keepText: true))
                continue
            }
            let chunk = NSMutableAttributedString(string: content, attributes: style)
            // Cheap checks first: most runs hold no URL, path, highlight or footnote.
            if !isCode, let detector = Self.detector,
               content.contains("://") || content.contains("www.") || content.contains("@") {
                let range = NSRange(location: 0, length: chunk.length)
                for match in detector.matches(in: content, range: range).reversed() {
                    guard let target = match.url, let url = destination(target.absoluteString) else { continue }
                    let shown = (content as NSString).substring(with: match.range)
                    chunk.replaceCharacters(in: match.range, with: link(shown, url: url, line: nil, style: style, options: options))
                }
            }
            // After the detector: its ranges are positions in the text before a chip icon is inserted.
            linkChatReferences(in: chunk, options: options)
            if !isCode {
                if options.chips, content.contains("/"), content.contains(".") { linkPlainPaths(in: chunk, options: options) }
                if content.contains("==") || content.contains("[^") { decorate(chunk) }
            }
            result.append(chunk)
        }
        return result
    }

    private static func link(_ text: String, url: URL, line: String?, style: [NSAttributedString.Key: Any],
                             options: Options, keepText: Bool = false) -> NSAttributedString {
        var style = style
        let isChat = url.scheme?.lowercased() == chatScheme
        style[.link] = url
        style[.toolTip] = url.isFileURL ? url.path + (line ?? "") : isChat ? L10n.text("Открыть чат", "Open the chat") : url.absoluteString
        style[.foregroundColor] = DeskPalette.ns.accentDeep
        // Marked in every message, the user's own included: the icon tells a chat from a site or a file.
        if isChat {
            style[.inlineChip] = Chip.chat.rawValue
            let attachment = NSTextAttachment()
            if let icon = chatIcon(DeskPalette.ns.accentDeep) {
                attachment.image = icon
                attachment.bounds = NSRect(x: 0, y: -2.5, width: icon.size.width, height: icon.size.height)
            }
            return iconChip(attachment, title: text, style: style)
        }
        guard options.chips else {
            style[.underlineStyle] = NSUnderlineStyle.single.rawValue
            style[.underlineColor] = DeskPalette.ns.accentDeep.withAlphaComponent(0.35)
            return NSAttributedString(string: text, attributes: style)
        }
        let result = NSMutableAttributedString()
        if url.isFileURL {
            style[.inlineChip] = Chip.file.rawValue
            if let line, let number = Int(line.dropFirst().split(separator: ":").first ?? "") { style[.fileLine] = number }
            let attachment = NSTextAttachment()
            attachment.image = chipIcon(url)
            attachment.bounds = NSRect(x: 0, y: -2.5, width: 14, height: 14)
            // A full path as the visible text is shortened to the file name; written titles stay.
            var title = text
            if !keepText, text.hasPrefix("/") || text == url.path || text.hasSuffix(url.lastPathComponent + (line ?? "")) && text.contains("/") {
                title = url.lastPathComponent
            }
            if let line, !title.hasSuffix(line), !title.contains(line + "#") { title += line }
            result.append(iconChip(attachment, title: title, style: style))
        } else {
            style[.underlineStyle] = NSUnderlineStyle.single.rawValue
            style[.underlineColor] = DeskPalette.ns.accentDeep.withAlphaComponent(0.35)
            result.append(NSAttributedString(string: text, attributes: style))
        }
        return result
    }

    /// Copied chat references (`switchboard-chat:<ID>`) in prose and inline code become links.
    private static func linkChatReferences(in chunk: NSMutableAttributedString, options: Options) {
        let string = chunk.string
        guard string.range(of: chatScheme + ":", options: .caseInsensitive) != nil else { return }
        for match in ChatLink.reference.matches(in: string, range: NSRange(location: 0, length: chunk.length)).reversed() {
            let text = (string as NSString).substring(with: match.range)
            guard let url = destination(text) else { continue }
            let style = chunk.attributes(at: match.range.location, effectiveRange: nil)
            chunk.replaceCharacters(in: match.range, with: link(text, url: url, line: nil, style: style, options: options))
        }
    }

    private static func iconChip(_ attachment: NSTextAttachment, title: String, style: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let result = NSMutableAttributedString(attachment: attachment)
        result.append(NSAttributedString(string: "\u{202F}" + title, attributes: style))
        result.addAttributes(style, range: NSRange(location: 0, length: 1))
        if let font = style[.font] as? NSFont { result.addAttribute(.font, value: thinSpaceFont(for: font), range: NSRange(location: 1, length: 1)) }
        return result
    }

    private static func chatIcon(_ color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: "bubble.left.and.bubble.right.fill", accessibilityDescription: L10n.text("Чат", "Chat"))?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .medium).applying(.init(paletteColors: [color])))
    }

    /// Plain-text paths such as `Sources/App/View.swift:42` become file links when the file exists.
    private static func linkPlainPaths(in chunk: NSMutableAttributedString, options: Options) {
        let pattern = #"(?<![\w/.@:-])(?:~?/)?(?:[\w.@-]+/)+[\w@-][\w.@-]*\.[A-Za-z0-9]{1,10}(?::\d+(?::\d+)?)?(?:#[\w%-]+(?:\.[\w%-]+)*)?"#
        guard let expression = Self.plainPath(pattern) else { return }
        let string = chunk.string
        for match in expression.matches(in: string, range: NSRange(location: 0, length: chunk.length)).reversed() {
            guard chunk.attribute(.link, at: match.range.location, effectiveRange: nil) == nil else { continue }
            let text = (string as NSString).substring(with: match.range)
            guard let file = fileReference(text, options: options) else { continue }
            let style = chunk.attributes(at: match.range.location, effectiveRange: nil)
            chunk.replaceCharacters(in: match.range, with: link(text, url: file.url, line: file.line, style: style, options: options, keepText: true))
        }
    }

    /// The proportional system font draws the narrow no-break space after a chip's icon: SF Mono lacks U+202F,
    /// its monospace fallback (`Menlo-Regular`) makes the gap a full character wide, and leaving substitution to
    /// text layout allocates a fallback font cache per chip.
    static func thinSpaceFont(for font: NSFont) -> NSFont {
        NSFont.systemFont(ofSize: font.pointSize)
    }

    private static func iconKey(_ url: URL) -> String {
        if url.hasDirectoryPath { return "/" }
        let ext = url.pathExtension.lowercased()
        if ext.isEmpty {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return "/"
            }
        }
        return ext
    }

    /// Icons by file type, cached: per-file icon lookups cost ~20 ms each and dominated long documents.
    private static var icons: [String: NSImage] = [:]
    public static func fileIcon(_ url: URL) -> NSImage {
        let key = iconKey(url)
        if let icon = icons[key] { return icon }
        let type = key == "/" ? UTType.folder : UTType(filenameExtension: key)
        let icon = (type.map { NSWorkspace.shared.icon(for: $0) } ?? NSWorkspace.shared.icon(for: .data))
            .copy() as! NSImage
        icon.size = NSSize(width: 14, height: 14)
        icons[key] = icon
        return icon
    }

    /// The 14 pt chip icon of a file type as plain bitmaps (`rasterized`), cached.
    private static var chipIcons: [String: NSImage] = [:]
    static func chipIcon(_ url: URL) -> NSImage {
        let key = iconKey(url)
        if let icon = chipIcons[key] { return icon }
        let icon = rasterized(fileIcon(url))
        chipIcons[key] = icon
        return icon
    }

    /// The icon as plain 1x and 2x bitmaps: a system icon holds many representations, and choosing one on every
    /// draw was about a quarter of the transcript's drawing time while scrolling.
    static func rasterized(_ image: NSImage) -> NSImage {
        let size = image.size
        let result = NSImage(size: size)
        for scale in [1, 2] as [CGFloat] {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return image }
            // Set point size before creating the graphics context so 2x bitmaps scale the draw transform to 2x.
            bitmap.size = size
            guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else { return image }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.imageInterpolation = .high
            image.draw(in: NSRect(origin: .zero, size: size), from: .zero, operation: .copy, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            result.addRepresentation(bitmap)
        }
        return result
    }

    /// Long documents cite the same files many times; existence is cached for a few seconds.
    private static var existence: [String: (Bool, Date)] = [:]
    static func cachedFileExists(_ path: String) -> Bool {
        let now = Date()
        if let (exists, checked) = existence[path], now.timeIntervalSince(checked) < 5 { return exists }
        let exists = FileManager.default.fileExists(atPath: path)
        if existence.count > 4096 { existence.removeAll() }
        existence[path] = (exists, now)
        return exists
    }

    // Built once: creating detectors per text run dominated rendering of long documents.
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let highlightExpression = try? NSRegularExpression(
        pattern: #"(?:^|(?<=[\s(\[{"'«„“‘]))==(?![=\s])(.+?)(?<![=\s])==(?=$|[\s.,;:!?)\]}"'»“”’—–])"#
    )
    private static let footnoteExpression = try? NSRegularExpression(pattern: #"\[\^([^\]\s]+)\]"#)
    private static var plainPathExpression: NSRegularExpression?
    private static func plainPath(_ pattern: String) -> NSRegularExpression? {
        if plainPathExpression == nil { plainPathExpression = try? NSRegularExpression(pattern: pattern) }
        return plainPathExpression
    }

    /// `==highlight==` and footnote references `[^1]`, outside code and links.
    private static func decorate(_ chunk: NSMutableAttributedString) {
        let highlight = Self.highlightExpression
        for match in highlight?.matches(in: chunk.string, range: NSRange(location: 0, length: chunk.length)).reversed() ?? [] {
            guard chunk.attribute(.link, at: match.range.location, effectiveRange: nil) == nil else { continue }
            let inner = chunk.attributedSubstring(from: match.range(at: 1)).mutableCopy() as! NSMutableAttributedString
            inner.addAttribute(.textHighlight, value: true, range: NSRange(location: 0, length: inner.length))
            chunk.replaceCharacters(in: match.range, with: inner)
        }
        let footnote = Self.footnoteExpression
        for match in footnote?.matches(in: chunk.string, range: NSRange(location: 0, length: chunk.length)).reversed() ?? [] {
            guard chunk.attribute(.link, at: match.range.location, effectiveRange: nil) == nil else { continue }
            var style = chunk.attributes(at: match.range.location, effectiveRange: nil)
            style[.font] = NSFont.systemFont(ofSize: 10, weight: .semibold)
            style[.baselineOffset] = 5
            style[.foregroundColor] = DeskPalette.ns.accentDeep
            chunk.replaceCharacters(in: match.range, with: NSAttributedString(string: (chunk.string as NSString).substring(with: match.range(at: 1)), attributes: style))
        }
    }
}
