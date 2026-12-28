import AppCore
import AppKit
import Foundation
import Testing
@testable import AppTranscript
@testable import AppUI

/// Chat images: which files a message counts, their previews in the text, what a click opens, and the viewer's keys.
@MainActor private struct ImageFolder {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("gallery-\(UUID().uuidString)")
    init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
    func image(_ name: String, width: Int = 320, height: Int = 200) throws -> URL {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                                bytesPerRow: 0, bitsPerPixel: 0))
        let file = url.appendingPathComponent(name).standardizedFileURL
        try #require(rep.representation(using: .png, properties: [:])).write(to: file)
        return file
    }
    func remove() { try? FileManager.default.removeItem(at: url) }
    func chat(_ texts: [String], document: Bool = false) -> TranscriptScrollView {
        let view = TranscriptScrollView()
        view.isDocument = document
        view.frame = NSRect(x: 0, y: 0, width: 760, height: 900)
        view.update(items: texts.enumerated().map { TranscriptItem(id: "m\($0.offset)", kind: "assistant", text: $0.element) },
                    conversationID: "gallery", followOutput: false, projectPath: url.path)
        view.layoutSubtreeIfNeeded()
        return view
    }
}

@MainActor private func tiles(_ view: TranscriptScrollView) -> [TranscriptImageTile] {
    let storage = view.transcript.textStorage!
    var result: [TranscriptImageTile] = []
    storage.enumerateAttribute(.imageTile, in: NSRange(location: 0, length: storage.length)) { value, _, _ in
        if let tile = value as? TranscriptImageTile { result.append(tile) }
    }
    return result
}

@Test @MainActor func messageImagesAreCollectedInOrderWithoutFencedCode() throws {
    let folder = try ImageFolder(); defer { folder.remove() }
    let a = try folder.image("a.png"), b = try folder.image("b c.png"), c = try folder.image("c.png"), code = try folder.image("code.png")
    let text = """
    | Phone | Desktop |
    | --- | --- |
    | ![One](a.png) | [two](\(b.absoluteString)) |

    ```
    \(code.path)
    ```
    Again a.png: ![One](./a.png), bare \(c.path) and ![gone](missing.png)
    """
    let options = TranscriptLinks.Options(chips: true, baseDirectory: folder.url)
    #expect(TranscriptImagePaths.files(in: text, options: options) == [a, b, c])
    #expect(TranscriptImagePaths.files(in: "No images here / at all", options: options).isEmpty)
}

@Test @MainActor func previewRowsStopAtTwo() {
    #expect(TranscriptImageStrip.rows([100, 100, 100], available: 400) == [3])
    #expect(TranscriptImageStrip.rows(Array(repeating: 100, count: 9), available: 212) == [2, 2])
    // One wider than the column still gets its row.
    #expect(TranscriptImageStrip.rows([500, 100], available: 200) == [1, 1])
}

@Test @MainActor func linkedImagesGetPreviewsUnderTheAnswerAndShownOnesDoNot() async throws {
    let folder = try ImageFolder(); defer { folder.remove() }
    let files = try (0..<25).map { try folder.image(String(format: "%02d.png", $0)) }
    for file in files { _ = await TranscriptMarkdown.loadImage(at: file) }
    let view = folder.chat([files.map { "- [\($0.lastPathComponent)](\($0.absoluteString))" }.joined(separator: "\n")])
    let shown = tiles(view)
    guard case let .cropped(_, _, more)? = shown.last?.shape else { Issue.record("No preview strip"); return }
    #expect(shown.count + more - 1 == 25)
    #expect(view.transcript.string.contains("25"))

    let embedded = folder.chat(["![First](00.png)\n\n![Second](01.png)"])
    #expect(tiles(embedded).count == 2)
    // A document shows its images in place and gets no strip.
    #expect(tiles(folder.chat(["[a](00.png) and [b](01.png)"], document: true)).isEmpty)
    #expect(tiles(folder.chat(["| A | B |\n| --- | --- |\n| ![x](00.png) | ![y](01.png) |"], document: true)).count == 2)
}

@Test @MainActor func aPlaceholderTakesTheImagesProportionsOnceItIsDecoded() async throws {
    let folder = try ImageFolder(); defer { folder.remove() }
    _ = try folder.image("tall.png", width: 100, height: 300)
    let view = folder.chat(["![Tall](tall.png)"])
    #expect(tiles(view).first?.isSized == false)
    for _ in 0..<100 where tiles(view).first?.isSized != true { try await Task.sleep(for: .milliseconds(50)) }
    let tile = try #require(tiles(view).first)
    #expect(tile.isSized)
    #expect(tile.size.height > tile.size.width)
}

@Test @MainActor func arrowsStepThroughTheMessageOrTheChatForASingleImage() throws {
    let folder = try ImageFolder(); defer { folder.remove() }
    let files = try ["a.png", "b.png", "c.png"].map { try folder.image($0) }
    let view = folder.chat(["[a](a.png) [b](b.png)", "[c](c.png)"])
    let text = view.transcript.string as NSString
    #expect(view.gallery(at: 0) == Array(files.prefix(2)))
    #expect(view.gallery(at: text.length - 3) == files)

    var opened: (URL, [URL])?
    let before = TranscriptImagePaths.openImage
    TranscriptImagePaths.openImage = { opened = ($0, $1) }
    defer { TranscriptImagePaths.openImage = before }
    _ = view.textView(view.transcript, clickedOnLink: files[1], at: 0)
    #expect(opened?.0 == files[1])
    #expect(opened?.1 == Array(files.prefix(2)))
}

@Test @MainActor func previewsOfLargeScreenshotsStayCachedTogether() async throws {
    let folder = try ImageFolder(); defer { folder.remove() }
    let files = try (0..<8).map { try folder.image("large-\($0).png", width: 2560, height: 1600) }
    for file in files { _ = await TranscriptMarkdown.loadImage(at: file, pixels: 400) }
    #expect(files.allSatisfy { TranscriptMarkdown.image(at: $0, pixels: 400) != nil })
}

/// Each decode redraws the image, and a redraw looks it up again: images that evict each other flicker without end.
@Test @MainActor func largeImagesOnScreenSettleInsteadOfFlickering() async throws {
    let folder = try ImageFolder(); defer { folder.remove() }
    let files = try (0..<6).map { try folder.image("shown-\($0).png", width: 2560, height: 1600) }
    for file in files { _ = await TranscriptMarkdown.loadImage(at: file) }
    let paths = Set(files.map(\.path))
    var redraws = 0, missing = 0
    let observer = NotificationCenter.default.addObserver(forName: TranscriptMarkdown.didLoadImageNotification, object: nil, queue: nil) { note in
        let path = (note.object as? URL)?.path
        MainActor.assumeIsolated { if let path, paths.contains(path) { redraws += 1 } }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    // Longer than the time after which a cached image's file is checked again.
    for _ in 0..<25 {
        missing += files.count { TranscriptMarkdown.image(at: $0) == nil }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(missing == 0)
    #expect(redraws == 0)
}

@Test func tallPreviewsKeepTheTopOfTheImage() async {
    let crop = await TranscriptImageTile.crop(NSSize(width: 100, height: 400), to: NSSize(width: 50, height: 50))
    #expect(crop == NSRect(x: 0, y: 300, width: 100, height: 100))
}

@Test @MainActor func viewerKeysStepAndSelect() throws {
    #expect(ImageViewerCommand.from(keyCode: 124, modifiers: []) == .step(1))
    #expect(ImageViewerCommand.from(keyCode: 119, modifiers: []) == .last)
    #expect(ImageViewerCommand.from(keyCode: 8, modifiers: .command) == .copyImage)
    #expect(ImageViewerCommand.from(keyCode: 8, modifiers: []) == nil)
    #expect(ImageViewerCommand.from(keyCode: 123, modifiers: .shift) == .pan(-1, 0))
    // Caps Lock and the arrow keys' own flags do not matter.
    #expect(ImageViewerCommand.from(keyCode: 123, modifiers: [.capsLock, .function, .numericPad]) == .step(-1))

    let files = ["/a.png", "/b.png", "/c.png"].map { URL(fileURLWithPath: $0) }
    let viewer = ImageViewerState()
    viewer.show(files[1], gallery: files)
    viewer.perform(.last)
    #expect(viewer.index == 2)
    viewer.perform(.step(1))
    #expect(viewer.index == 0)
    viewer.select(7)
    #expect(viewer.index == 0)
    viewer.perform(.close)
    #expect(viewer.current == nil)
}
