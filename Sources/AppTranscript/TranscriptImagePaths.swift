import AppKit
import AppCore
import Foundation

extension NSAttributedString.Key {
    /// A thumbnail of an image file named in a user's message; the value is the file URL.
    static let imagePreview = NSAttributedString.Key("AppImagePreview")
}

/// Image files pasted into a user's message as paths show as thumbnails, and large pasted texts (`isAttachedText`) as
/// text chips. A click previews the file in the app (the chip carries the file link), the context menu copies its path.
@MainActor public enum TranscriptImagePaths {
    static let extensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "tiff", "tif", "bmp", "webp"]
    /// Set by the app: shows an image in its viewer. Without it images open in the default app.
    /// The second argument is what the arrows step through.
    public static var openImage: ((URL, [URL]) -> Void)?
    public static func open(_ url: URL) {
        if isImage(url), let openImage { openImage(url, []) } else { NSWorkspace.shared.open(url) }
    }
    /// The file is an image the viewer shows.
    public static func isImage(_ url: URL) -> Bool { url.isFileURL && extensions.contains(url.pathExtension.lowercased()) }
    /// A text file the app itself stored under `dropped-files/`: a large paste or a copied drop. Other text files stay paths.
    static func isAttachedText(_ url: URL) -> Bool {
        url.isFileURL && ["txt", "md"].contains(url.pathExtension.lowercased())
            && url.standardizedFileURL.path.hasPrefix(DroppedFiles.directory.standardizedFileURL.path + "/")
    }

    private static let bracketedText = try? NSRegularExpression(pattern: #"\[(/[^\[\]\n]{1,1024}\.(?:txt|md))\]"#, options: [.caseInsensitive])
    private static let start = try? NSRegularExpression(pattern: #"(?:^|(?<=[\s"'(<\[]))(?:file://|~/|/)"#, options: [.anchorsMatchLines])
    private static let end = try? NSRegularExpression(pattern: #"\.(?:png|jpe?g|gif|heic|tiff?|bmp|webp)(?![\w.])"#, options: [.caseInsensitive])

    /// Absolute, `~/` and `file://` paths of existing image files. A path may hold spaces (macOS screenshots are named
    /// "Screenshot 2026-10-10 at 14.35.30.png") and is followed by other text on the same line; the shortest
    /// existing file wins. A path in square brackets (`[/path/shot.png]`, as the composer writes it) is found with its
    /// brackets and needs no space around it; a path with only one of the brackets is text the user opened, not an image.
    public static func find(in text: String, isFile: (String) -> Bool = { ChatFiles.cachedIsFile($0) }) -> [(range: NSRange, url: URL)] {
        guard text.contains("/"), let start, let end else { return [] }
        let string = text as NSString
        let all = NSRange(location: 0, length: string.length)
        let ends = end.matches(in: text, range: all).map { NSMaxRange($0.range) }
        guard !ends.isEmpty else { return [] }
        var result: [(range: NSRange, url: URL)] = []
        for match in start.matches(in: text, range: all) {
            let from = match.range.location
            if let last = result.last, from < NSMaxRange(last.range) { continue }
            for to in ends where to > from + 1 {
                let range = NSRange(location: from, length: to - from)
                let candidate = string.substring(with: range)
                if candidate.contains("\n") || range.length > 1024 { break }
                guard let url = fileURL(candidate), isFile(url.path) else { continue }
                let opens = from > 0 && string.character(at: from - 1) == 0x5B
                let closes = to < string.length && string.character(at: to) == 0x5D
                if opens != closes { break }
                result.append((opens ? NSRange(location: from - 1, length: range.length + 2) : range, url))
                break
            }
        }
        return result
    }

    /// `![alt](path)` (group 1 starts the image mark, 2 is the alt) or `[title](path)`, with an optional "title" after the path.
    private static let reference = try? NSRegularExpression(
        pattern: #"(!)?\[([^\]\n]*)\]\((<[^>\n]+>|[^)\s]+)(?:\s+"[^"\n]*")?\)"#)

    /// Cheap check before `files(in:options:)`.
    static func mayHaveFiles(_ text: String) -> Bool {
        guard let end, text.contains("/") || text.contains("](") else { return false }
        return end.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// A Markdown target that names an existing image file: absolute, `file://`, or relative to the project or document.
    static func file(_ source: String, options: TranscriptLinks.Options) -> URL? {
        let plain = source.removingPercentEncoding ?? source
        if let file = TranscriptLinks.fileReference(plain, options: options, explicit: true) { return file.url }
        guard source.hasPrefix("file://"), let url = URL(string: source), options.fileExists(url.path) else { return nil }
        return url
    }

    /// The image files a message or document shows or links to, in text order, each once. Fenced code is skipped.
    static func files(in text: String, options: TranscriptLinks.Options) -> [URL] {
        guard mayHaveFiles(text) else { return [] }
        var fence: Substring?
        let prose = text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let mark = line.drop { $0 == " " }.prefix(3)
            guard mark == "```" || mark == "~~~" else { return fence == nil }
            if fence == nil { fence = mark } else if fence == mark { fence = nil }
            return false
        }.joined(separator: "\n")
        var found = find(in: prose, isFile: options.fileExists).map { (location: $0.range.location, url: $0.url) }
        for match in references(in: prose) {
            if let url = file(match.source, options: options), isImage(url) { found.append((match.range.location, url)) }
        }
        var seen = Set<URL>()
        return found.sorted { $0.location < $1.location }.map(\.url.standardizedFileURL).filter { seen.insert($0).inserted }
    }

    /// The images of a chat's messages, in order, each once.
    public static func files(in items: [TranscriptItem], project: String?) -> [URL] {
        let options = TranscriptLinks.Options(chips: true, baseDirectory: project.map { URL(fileURLWithPath: $0, isDirectory: true) })
        var seen = Set<URL>()
        return items.filter { $0.kind == "user" || $0.kind == "assistant" }
            .flatMap { files(in: $0.text, options: options) }.filter { seen.insert($0).inserted }
    }

    private static func references(in text: String) -> [(range: NSRange, isImage: Bool, source: String)] {
        guard text.contains("]("), let reference else { return [] }
        let string = text as NSString
        return reference.matches(in: text, range: NSRange(location: 0, length: string.length)).map { match in
            (match.range, match.range(at: 1).location != NSNotFound,
             string.substring(with: match.range(at: 3)).trimmingCharacters(in: CharacterSet(charactersIn: "<>")))
        }
    }

    /// Text of a paragraph or a table cell with each local `![alt](path)` as a preview; the rest as `TranscriptLinks.render` does.
    static func renderInline(_ text: String, attributes: [NSAttributedString.Key: Any], options: TranscriptLinks.Options,
                             maxWidth: CGFloat) -> NSAttributedString {
        guard text.contains("![") else { return TranscriptLinks.render(text, attributes: attributes, options: options) }
        let string = text as NSString
        let result = NSMutableAttributedString()
        var position = 0
        func prose(to end: Int) {
            guard end > position else { return }
            result.append(TranscriptLinks.render(string.substring(with: NSRange(location: position, length: end - position)),
                                                 attributes: attributes, options: options))
        }
        for match in references(in: text) where match.isImage {
            // Inside inline code the mark is an example, not an image.
            let quoted = string.substring(to: match.range.location).filter { $0 == "`" }.count % 2 == 1
            guard !quoted, let url = file(match.source, options: options), isImage(url),
                  !TranscriptMarkdown.isKnownUnreadableImage(at: url) else { continue }
            prose(to: match.range.location)
            let tile = TranscriptImageTile(url, shape: .cropped(height: 112, maxWidth: maxWidth, more: 0)).text()
            tile.addAttributes(attributes, range: NSRange(location: 0, length: tile.length))
            result.append(tile)
            position = NSMaxRange(match.range)
        }
        prose(to: string.length)
        return result
    }

    /// Everything shown as a chip, in text order: displayable images and bracketed app-owned text files.
    static func findChips(in text: String, isFile: (String) -> Bool = { ChatFiles.cachedIsFile($0) }) -> [(range: NSRange, url: URL)] {
        let images = find(in: text, isFile: isFile).filter { isDisplayable($0.url) }
        guard text.contains("/\(DroppedFiles.directory.lastPathComponent)/"), let bracketedText else { return images }
        let string = text as NSString
        let texts = bracketedText.matches(in: text, range: NSRange(location: 0, length: string.length)).compactMap { match -> (range: NSRange, url: URL)? in
            let url = URL(fileURLWithPath: string.substring(with: match.range(at: 1)))
            return isAttachedText(url) && isFile(url.path) ? (match.range, url) : nil
        }
        return texts.isEmpty ? images : (images + texts).sorted { $0.range.location < $1.range.location }
    }

    /// Chip labels by standardized URL: images and texts are numbered separately, by distinct file in order.
    static func chipLabels(_ urls: [URL]) -> [URL: String] {
        var labels: [URL: String] = [:], images = 0, texts = 0
        for url in urls.map(\.standardizedFileURL) where labels[url] == nil {
            if isImage(url) {
                images += 1
                labels[url] = ComposerImages.label(images)
            } else {
                texts += 1
                labels[url] = ComposerImages.textLabel(texts, bytes: (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
        return labels
    }

    /// One clipboard item with the image's bytes and its file: other apps (messengers, editors) paste the picture, the
    /// composer pastes the original file as a chip instead of saving a copy.
    @discardableResult public static func copyImage(_ url: URL, to pasteboard: NSPasteboard) -> Bool {
        let item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        let ext = url.pathExtension.lowercased()
        if ext == "png", let data = try? Data(contentsOf: url) { item.setData(data, forType: .png) }
        if let tiff = NSImage(contentsOf: url)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        guard item.types.count > 1 else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    /// How the composer writes an image path: in brackets, so it stays one chip next to any text.
    public static func chipText(_ path: String) -> String { "[" + path + "]" }

    static func fileURL(_ candidate: String) -> URL? {
        var path = candidate
        if path.hasPrefix("file://") {
            guard let url = URL(string: path), url.host == nil || url.host == "" || url.host == "localhost" else { return nil }
            path = url.path
        }
        // Terminal drops escape spaces.
        path = path.replacingOccurrences(of: "\\ ", with: " ")
        if path.hasPrefix("~/") { path = FileManager.default.homeDirectoryForCurrentUser.path + path.dropFirst(1) }
        guard path.hasPrefix("/"), extensions.contains((path as NSString).pathExtension.lowercased()) else { return nil }
        return URL(fileURLWithPath: path)
    }

    /// The message text with each image path replaced by a chip in the line ("Image 1" with a small preview, numbered
    /// by distinct image in order) and each attached text by its own chip, as in the composer; the rest renders as `TranscriptLinks.render` does. Paths of files
    /// that cannot be decoded stay text.
    public static func render(_ text: String, attributes: [NSAttributedString.Key: Any],
                              isFile: (String) -> Bool = { ChatFiles.cachedIsFile($0) }) -> NSAttributedString {
        let chips = findChips(in: text, isFile: isFile)
        guard !chips.isEmpty else { return TranscriptLinks.render(text, attributes: attributes) }
        let string = text as NSString
        let result = NSMutableAttributedString()
        let labels = chipLabels(chips.map(\.url))
        var position = 0
        for (range, url) in chips {
            result.append(TranscriptLinks.render(string.substring(with: NSRange(location: position, length: range.location - position)),
                                                 attributes: attributes))
            result.append(chip(url, label: labels[url.standardizedFileURL] ?? "", attributes: attributes))
            position = NSMaxRange(range)
        }
        result.append(TranscriptLinks.render(string.substring(from: position), attributes: attributes))
        return result
    }

    /// The message as `render` lays it out, for sizing a hugging bubble; nil when it has no chip.
    static func measuringText(_ text: String, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString? {
        guard text.contains("/"), !findChips(in: text).isEmpty else { return nil }
        return render(text, attributes: attributes)
    }

    /// Warms the thumbnail off-main if needed and returns true unless an off-main decode already rejected the file.
    public static func isDisplayable(_ url: URL) -> Bool {
        guard isImage(url) else { return false }
        if thumbnail(url) != nil { return true }
        return !TranscriptMarkdown.isKnownUnreadableImage(at: url)
    }

    public static func thumbnail(_ url: URL) -> NSImage? { TranscriptMarkdown.image(at: url) }
    public static func loadThumbnail(_ url: URL, pixels: Int) async -> NSImage? { await TranscriptMarkdown.loadImage(at: url, pixels: pixels) }

    private static func chip(_ url: URL, label: String, attributes: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let size = ComposerImages.chipSize(label)
        let image = NSImage(size: size, flipped: true) { rect in
            MainActor.assumeIsolated { ComposerImages.drawChip(url, label: label, in: rect, selected: false) }
            return true
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        // Centered on the text's middle: half the capital height above the baseline.
        let font = attributes[.font] as? NSFont ?? NSFont.systemFont(ofSize: 14)
        attachment.bounds = NSRect(x: 0, y: (font.capHeight / 2 - size.height / 2).rounded(), width: size.width, height: size.height)
        let result = NSMutableAttributedString(attachment: attachment)
        var style = attributes
        style[.link] = url
        if isImage(url) { style[.imagePreview] = url }
        style[.toolTip] = url.path + "\n" + L10n.text("Нажмите, чтобы открыть; правая кнопка - скопировать путь",
                                                      "Click to open; right-click to copy the path")
        result.addAttributes(style, range: NSRange(location: 0, length: result.length))
        return result
    }
}
