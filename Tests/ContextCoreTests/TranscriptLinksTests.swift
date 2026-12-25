import AppKit
import Testing
@testable import ContextTranscript

@Test @MainActor func transcriptMarkdownLinksRenderTitlesAndPreserveCode() {
    let result = TranscriptLinks.render("[Сайт](https://example.com/a?q=a%26b)\n[Файл](</tmp/My File.swift:12>)\n`[код](https://example.com)`", attributes: [:])
    #expect(result.string == "Сайт\nФайл\n[код](https://example.com)")
    let site = result.attribute(.link, at: 0, effectiveRange: nil) as? URL
    #expect(site?.absoluteString == "https://example.com/a?q=a%26b")
    let file = result.attribute(.link, at: 5, effectiveRange: nil) as? URL
    #expect(file?.path == "/tmp/My File.swift")
    #expect(result.attribute(.link, at: 10, effectiveRange: nil) == nil)
}

@Test @MainActor func fileChipsInCodeShareOneFontForTheirThinSpace() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chips-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    for index in 0..<40 { try Data().write(to: folder.appendingPathComponent("File\(index).swift")) }
    let text = (0..<40).map { "См. `\(folder.path)/File\($0).swift:\($0 + 1)` и [ссылку](\(folder.path)/File\($0).swift)." }.joined(separator: "\n")
    let rendered = TranscriptLinks.render(text, attributes: [.font: NSFont.systemFont(ofSize: 14)],
                                          options: TranscriptLinks.Options(chips: true, baseDirectory: folder))
    // In a text system, as in the transcript: fonts are fixed for characters their font lacks.
    let storage = NSTextStorage(attributedString: rendered)
    let manager = NSLayoutManager(); storage.addLayoutManager(manager)
    let container = NSTextContainer(size: NSSize(width: 600, height: 1e7)); manager.addTextContainer(container)
    manager.ensureLayout(for: container)
    storage.fixAttributes(in: NSRange(location: 0, length: storage.length))
    var fonts = Set<ObjectIdentifier>(), spaces = 0
    let string = storage.string as NSString
    storage.enumerateAttribute(.font, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
        guard let font = value as? NSFont else { return }
        fonts.insert(ObjectIdentifier(font))
        if string.substring(with: range).contains("\u{202F}") { spaces += 1 }
    }
    #expect(spaces >= 40)
    // A few shared fonts (prose, code, the narrow space's proportional system font), not one per chip.
    #expect(fonts.count < 8)
    // The chip's narrow no-break space stays narrow (< 3 pt, not a monospace cell) and the font draws U+202F itself.
    let chip = string.range(of: "\u{FFFC}\u{202F}")
    try #require(chip.location != NSNotFound)
    let spaceFont = try #require(storage.attribute(.font, at: chip.location + 1, effectiveRange: nil) as? NSFont)
    var glyph = CGGlyph(0), character = UniChar(0x202F)
    #expect(CTFontGetGlyphsForCharacters(spaceFont as CTFont, &character, &glyph, 1))
    #expect(NSAttributedString(string: "\u{202F}", attributes: [.font: spaceFont]).size().width < 3)
}

@Test @MainActor func fileChipIconsFillRetinaBitmapStayAttachedToNameAndShowFolderIcon() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chip-visual-\(UUID().uuidString)", isDirectory: true)
    let nested = folder.appendingPathComponent(".local", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    let wiki = folder.appendingPathComponent("wiki", isDirectory: true)
    try FileManager.default.createDirectory(at: wiki, withIntermediateDirectories: true)
    let file = wiki.appendingPathComponent("log.md")
    try Data().write(to: file)
    defer { try? FileManager.default.removeItem(at: folder) }

    // 2x rasterized chip icon must draw across the full 28x28 bitmap, not just the bottom-left 14x14 quadrant.
    let icon = TranscriptLinks.fileIcon(file)
    let raster = try #require(TranscriptLinks.render("`wiki/log.md`", attributes: [.font: NSFont.systemFont(ofSize: 14)],
                                                     options: TranscriptLinks.Options(chips: true, baseDirectory: folder))
        .attribute(.attachment, at: 0, effectiveRange: nil) as? NSTextAttachment)
    let retina = try #require(raster.image?.representations.compactMap { $0 as? NSBitmapImageRep }.first { $0.pixelsWide == 28 })
    var maxX = -1, minY = retina.pixelsHigh
    for y in 0..<retina.pixelsHigh {
        for x in 0..<retina.pixelsWide where (retina.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.05 {
            maxX = max(maxX, x); minY = min(minY, y)
        }
    }
    #expect(maxX >= 18)
    #expect(minY <= 8)

    // Directory URLs must not share the generic extensionless file icon.
    #expect(TranscriptLinks.fileIcon(nested) !== TranscriptLinks.fileIcon(folder.appendingPathComponent("Makefile")))
    #expect(icon !== TranscriptLinks.fileIcon(nested))

    // Wrapping must not orphan the chip icon on the previous line from its filename.
    let rendered = TranscriptLinks.render("и правки `wiki/log.md`, `wiki/log.md`", attributes: [.font: NSFont.systemFont(ofSize: 14)],
                                          options: TranscriptLinks.Options(chips: true, baseDirectory: folder))
    let storage = NSTextStorage(attributedString: rendered)
    let manager = NSLayoutManager(); storage.addLayoutManager(manager)
    let container = NSTextContainer(size: NSSize(width: 195, height: 400)); manager.addTextContainer(container)
    manager.ensureLayout(for: container)
    manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { _, _, _, glyphs, _ in
        let text = (storage.string as NSString).substring(with: manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil))
        #expect(!text.hasSuffix("\u{FFFC}\u{202F}"))
        #expect(!text.hasSuffix("\u{FFFC}"))
    }
}

@Test @MainActor func transcriptLinkSchemesAndBareURLs() {
    for value in ["javascript:alert(1)", "data:text/html,hi", "contextdesk-action:injected", "ssh://host", "file://remote/tmp/file"] {
        #expect(TranscriptLinks.destination(value) == nil)
    }
    #expect(TranscriptLinks.destination("file:///tmp/test.txt")?.isFileURL == true)
    #expect(TranscriptLinks.destination("/tmp/test.swift:10:2")?.path == "/tmp/test.swift")
    let rendered = TranscriptLinks.render("Открой https://example.com", attributes: [:])
    #expect(rendered.attribute(.link, at: 7, effectiveRange: nil) as? URL == URL(string: "https://example.com"))
}

@Test @MainActor func absolutePathsKeepTheirAnchorAndDropTheLine() throws {
    let anchored = try #require(TranscriptLinks.destination("/tmp/Мой отчёт.html:12:3#раздел 2"))
    #expect(anchored.path == "/tmp/Мой отчёт.html")
    #expect(anchored.fragment(percentEncoded: false) == "раздел 2")
    // The link survives the round trip a click makes through its string form.
    #expect(TranscriptLinks.destination(anchored.absoluteString) == anchored)
    // `#` inside a folder or an existing file's name is not an anchor.
    #expect(TranscriptLinks.destination("/src/C#/page.html:4")?.path == "/src/C#/page.html")
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("note-\(UUID().uuidString)#1.md")
    try Data().write(to: file)
    defer { try? FileManager.default.removeItem(at: file) }
    #expect(TranscriptLinks.destination(file.path)?.path == file.path)
}

@Test @MainActor func pathsWithSpacesAndAnchorsBecomeFileLinks() throws {
    let base = URL(fileURLWithPath: "/repo", isDirectory: true)
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let existing: Set<String> = ["/repo/my docs/page.html", home + "/my page.html", "/repo/docs/page.html"]
    var options = TranscriptLinks.Options(chips: true, baseDirectory: base)
    options.fileExists = { existing.contains($0) }
    #expect(TranscriptLinks.fileReference("my docs/page.html:3#top", options: options, explicit: true)?.url.path == "/repo/my docs/page.html")
    #expect(TranscriptLinks.fileReference("my docs/page.html", options: options) == nil)
    #expect(TranscriptLinks.fileReference("~/my page.html", options: options)?.url.path == home + "/my page.html")

    let plain = TranscriptLinks.render("See docs/page.html:7#part-2.", attributes: [:], options: options)
    #expect(plain.string.hasSuffix("docs/page.html:7#part-2."))
    let index = (plain.string as NSString).range(of: "page.html").location
    #expect((plain.attribute(.link, at: index, effectiveRange: nil) as? URL)?.fragment == "part-2")

    // The chat's file list finds the same files.
    let cited = ChatFiles.textReferences("[a](<my docs/page.html:3#top>) and [b](docs/page.html:7#part-2)", baseDirectory: base,
                                         isFile: { existing.contains($0) })
    #expect(cited.map(\.path) == ["/repo/my docs/page.html", "/repo/docs/page.html"])
    #expect(cited.map(\.line) == [3, 7])
}

@Test @MainActor func longBareURLsRenderInFullWithChips() throws {
    let urlString = "https://github.com/acedia-studio/acedia-desk-v2/pull/1?tab=files&diff=unified#discussion_r123"
    let rendered = TranscriptLinks.render("PR: \(urlString)", attributes: [:], options: TranscriptLinks.Options(chips: true))
    #expect(rendered.string == "PR: \(urlString)")
    #expect(!rendered.string.contains("…"))
    let link = try #require(rendered.attribute(.link, at: 4, effectiveRange: nil) as? URL)
    #expect(link.absoluteString == urlString)
}

@Test @MainActor func pastedImagePathsBecomeThumbnailsWithFileLinks() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("images-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 300, bitsPerSample: 8, samplesPerPixel: 4,
                                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    let shot = folder.appendingPathComponent("Screenshot 2026-10-10 at 14.35.30.png")
    try png.write(to: shot)
    try Data("text".utf8).write(to: folder.appendingPathComponent("notes.txt"))

    // Spaces in the name, text after the path on the same line, `file://` and missing files.
    let text = "почему не работает \(shot.path) выделение\n\(shot.absoluteString)\n\(folder.path)/missing.png \(folder.path)/notes.txt"
    let found = TranscriptImagePaths.find(in: text)
    #expect(found.map(\.url.path) == [shot.path, shot.path])
    #expect((text as NSString).substring(with: found[0].range) == shot.path)
    #expect(TranscriptImagePaths.find(in: "/tmp/a.png.swift and a/b.png").isEmpty)

    let rendered = TranscriptImagePaths.render("почему не работает \(shot.path) выделение", attributes: [.font: NSFont.systemFont(ofSize: 14)])
    // A chip in the line, as in the composer, in place of the path.
    #expect(rendered.string == "почему не работает \u{FFFC} выделение")
    let attachment = try #require(rendered.attribute(.attachment, at: 19, effectiveRange: nil) as? NSTextAttachment)
    #expect(attachment.bounds.height == 18)
    #expect(attachment.bounds.width > 40 && attachment.bounds.width < 100)
    #expect((rendered.attribute(.link, at: 19, effectiveRange: nil) as? URL)?.path == shot.path)
    #expect(TranscriptImagePaths.render(shot.path, attributes: [:]).string == "\u{FFFC}")
}
