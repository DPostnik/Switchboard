import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Testing
import ACPAdapter
import AgentContract
import AppCore
@testable import AppUI

@Test func generatedPreviewsRejectOtherSessionsAndSymlinks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let session = root.appendingPathComponent("session")
    try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
    let image = session.appendingPathComponent("preview with spaces.png")
    try Data([1]).write(to: image)
    #expect(RemoteGeneratedImagePreviews.allowedFile(source: image.path, root: session) == image)
    #expect(RemoteGeneratedImagePreviews.allowedFile(source: image.absoluteString, root: session) == image)
    #expect(RemoteGeneratedImagePreviews.allowedFile(source: root.appendingPathComponent("other.png").path, root: session) == nil)
    #expect(RemoteGeneratedImagePreviews.allowedFile(source: "https://example.com/image.png", root: session) == nil)
    let link = root.appendingPathComponent("linked-session")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: session)
    #expect(RemoteGeneratedImagePreviews.allowedFile(source: link.appendingPathComponent(image.lastPathComponent).path, root: link) == nil)
    let outside = root.appendingPathComponent("outside.png")
    try Data([1]).write(to: outside)
    let linkedImage = session.appendingPathComponent("outside.png")
    try FileManager.default.createSymbolicLink(at: linkedImage, withDestinationURL: outside)
    #expect(RemoteGeneratedImagePreviews.allowedFile(source: linkedImage.path, root: session) == nil)
}

@Test func webChunksAccountForGeneratedImageBytes() throws {
    let attachment = RemoteMessageImage(id: "image", name: "image.jpg", mimeType: "image/jpeg", data: String(repeating: "A", count: 600_000))
    var first = RemoteWebMessage(id: "1", seq: 0, role: "assistant", fullText: "Generated")
    first.images = [attachment]
    var second = first
    second.id = "2"; second.seq = 1
    #expect(WebChats.chunks([first, second]).count == 2)
    let decoded = try JSONDecoder().decode(RemoteWebMessage.self, from: JSONEncoder().encode(first))
    #expect(decoded.images == [attachment])
}

@Test func generatedImagesRootResolvesCodexAndAntigravityAndRejectsOthers() {
    let uuid = UUID().uuidString
    let codex = RemoteGeneratedImagePreviews.generatedImagesRoot(for: .init(connection: .originalCodex, nativeID: uuid))
    #expect(codex?.lastPathComponent == uuid)
    #expect(codex?.deletingLastPathComponent().lastPathComponent == "generated_images")

    let antigravity = RemoteGeneratedImagePreviews.generatedImagesRoot(for: .init(connection: AntigravityProfile.connection, nativeID: uuid))
    #expect(antigravity?.lastPathComponent == uuid.lowercased())
    #expect(antigravity?.deletingLastPathComponent().lastPathComponent == "brain")

    #expect(RemoteGeneratedImagePreviews.generatedImagesRoot(for: .init(connection: AntigravityProfile.connection, nativeID: "../" + uuid)) == nil)
    #expect(RemoteGeneratedImagePreviews.generatedImagesRoot(for: .init(connection: .appClaude, nativeID: uuid)) == nil)
}

@Test func detailedImagesAlwaysFitAdaptiveSingleAndSixteenImageBudgets() throws {
    let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // High-entropy 920x1150 RGB image (exceeds 22 KB at 768px even at lowest JPEG quality, like watercolor art).
    let width = 920, height = 1150
    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    for i in stride(from: 0, to: pixels.count, by: 4) {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        pixels[i] = UInt8(truncatingIfNeeded: state >> 32)
        pixels[i + 1] = UInt8(truncatingIfNeeded: state >> 40)
        pixels[i + 2] = UInt8(truncatingIfNeeded: state >> 48)
        pixels[i + 3] = 255
    }
    let data = Data(pixels)
    let provider = try #require(CGDataProvider(data: data as CFData))
    let cgImage = try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let url = dir.appendingPathComponent("detailed.jpg")
    let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(dest, cgImage, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
    #expect(CGImageDestinationFinalize(dest))

    // Single-image web budget (160 KB) succeeds and stays under Web's 300,000-char base64 limit.
    let single = try #require(RemoteGeneratedImagePreviews.encodePreview(at: url, maxBytes: 160 * 1024))
    #expect(single.count <= 160 * 1024)
    #expect(single.base64EncodedString().count <= 300_000)

    // 16-image web budget (22,500 bytes each) succeeds by stepping down pixel dimensions instead of returning nil.
    let small = try #require(RemoteGeneratedImagePreviews.encodePreview(at: url, maxBytes: 22_500))
    #expect(small.count <= 22_500)
    let sixteen = (0..<16).map { i in
        RemoteMessageImage(id: String(repeating: "a", count: 64) + ".jpg", name: "slide-\(i).jpg",
                           mimeType: "image/jpeg", data: small.base64EncodedString())
    }
    let jsonSize = try JSONEncoder().encode(sixteen).count
    #expect(jsonSize <= RemoteGeneratedImagePreviews.maxEncodedImagesJSONBytes)
}

@Test func localMarkdownImagesResolveSafelyInsideAllowedRootsOnly() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let project = root.appendingPathComponent("project")
    let mockups = project.appendingPathComponent("docs/mockups")
    try FileManager.default.createDirectory(at: mockups, withIntermediateDirectories: true)
    let img = mockups.appendingPathComponent("01 overview.png")
    try Data([1, 2, 3]).write(to: img)
    let note = mockups.appendingPathComponent("notes.txt")
    try Data("hi".utf8).write(to: note)

    let outside = root.appendingPathComponent("outside.png")
    try Data([4, 5, 6]).write(to: outside)
    let symlinkToOutside = mockups.appendingPathComponent("escaped.png")
    try FileManager.default.createSymbolicLink(at: symlinkToOutside, withDestinationURL: outside)
    let symlinkDir = project.appendingPathComponent("linked-dir")
    try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: root)

    // Allowed: absolute, file://, relative, percent-encoded, escaped space.
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: img.path, roots: [project], baseDirectory: project) == img)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: img.absoluteString, roots: [project], baseDirectory: project) == img)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: "docs/mockups/01 overview.png", roots: [project], baseDirectory: project) == img)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: "docs/mockups/01%20overview.png", roots: [project], baseDirectory: project) == img)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: "docs/mockups/01\\ overview.png", roots: [project], baseDirectory: project) == img)

    // Rejected: outside roots, symlinks, non-images, remote URLs, traversal.
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: outside.path, roots: [project], baseDirectory: project) == nil)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: "../outside.png", roots: [project], baseDirectory: project) == nil)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: symlinkToOutside.path, roots: [project], baseDirectory: project) == nil)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: symlinkDir.appendingPathComponent("outside.png").path, roots: [project], baseDirectory: project) == nil)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: note.path, roots: [project], baseDirectory: project) == nil)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: "https://example.com/a.png", roots: [project], baseDirectory: project) == nil)
    #expect(RemoteGeneratedImagePreviews.allowedLocalFile(source: "data:image/png;base64,AAAA", roots: [project], baseDirectory: project) == nil)
}

@Test func extractImageReferencesSkipsCodeAndCollectsMarkdownAndBarePaths() {
    let text = """
    Here are two mockups:
    ![Overview](/proj/docs/01-overview.png)
    See also [Sidebar](file:///proj/docs/02-sidebar.png "Sidebar") and [/proj/docs/03.jpg].
    Inline code `![ignored](/proj/docs/ignored.png)` is skipped.
    ```markdown
    ![fenced](/proj/docs/fenced.png)
    ```
    """
    let refs = RemoteGeneratedImagePreviews.extractImageReferences(in: text)
    #expect(refs.map(\.source) == [
        "/proj/docs/01-overview.png",
        "file:///proj/docs/02-sidebar.png",
        "/proj/docs/03.jpg",
    ])
    #expect(refs.map(\.isMarkdown) == [true, true, false])
}

@Test func previewsServesInlineLocalMarkdownImagesWithOpaqueRefHashes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let mockups = root.appendingPathComponent("docs/mockups")
    try FileManager.default.createDirectory(at: mockups, withIntermediateDirectories: true)

    func writePNG(_ name: String) throws -> URL {
        let url = mockups.appendingPathComponent(name)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
                                         space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let cgImage = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        #expect(CGImageDestinationFinalize(dest))
        return url
    }

    let first = try writePNG("01-overview.png")
    let second = try writePNG("02-sidebar.png")
    let text = """
    ![Overview](\(first.path))
    ![Sidebar](\(second.absoluteString))
    [Again](docs/mockups/01-overview.png)
    """
    let actor = RemoteGeneratedImagePreviews()
    let result = await actor.previews(text: text, session: nil, allowedRoots: [root], baseDirectory: root, maxCount: 16)
    #expect(!result.failed)
    #expect(result.images.count == 2)
    #expect(result.images[0].name == "01-overview.png")
    #expect(!result.images[0].id.contains("/"))
    #expect(result.images[0].refs == [
        RemoteMessageImage.refHash(first.path),
        RemoteMessageImage.refHash("docs/mockups/01-overview.png"),
    ])
    #expect(result.images[1].name == "02-sidebar.png")
    #expect(result.images[1].refs == [RemoteMessageImage.refHash(second.absoluteString)])

    // User message with local dropped/project image also produces a bounded preview.
    let userResult = await actor.received(text: "Look at [\(first.path)]", project: UUID(), chat: "c1",
                                          originals: false, allowedRoots: [root], baseDirectory: root)
    #expect(userResult.images.count == 1)
    #expect(userResult.images[0].name == "01-overview.png")
    #expect(!userResult.images[0].id.contains("/"))
}

@Test func refHashNormalizesAndMatchesCrossPlatformVectors() {
    #expect(RemoteMessageImage.refHash("") == "cbf29ce484222325")
    #expect(RemoteMessageImage.refHash("  </a/b%20c.png> ") == RemoteMessageImage.refHash("/a/b c.png"))
}

/// Bytes with a real MP4 header but no playable track, so the poster is the plain frame.
private let videoBytes = Data([0, 0, 0, 24]) + Data("ftypisom".utf8) + Data(repeating: 7, count: 64)

@Test func chatVideosGetAPosterAndAnOpaqueIDThatOnlyTheirChatResolves() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    let project = root.appendingPathComponent("project")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let video = project.appendingPathComponent("demo clip.mp4")
    try videoBytes.write(to: video)
    let outside = root.appendingPathComponent("outside.mp4")
    try videoBytes.write(to: outside)
    let link = project.appendingPathComponent("escaped.mp4")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
    let projectID = UUID(), scope = projectID.uuidString + "/c1"
    let text = "[Demo](<\(video.path)>) [Outside](\(outside.path)) [Escaped](\(link.path))"

    let actor = RemoteGeneratedImagePreviews()
    let result = await actor.previews(text: text, session: nil, scope: scope, allowedRoots: [project], baseDirectory: project, videos: true)
    #expect(!result.failed)
    let item = try #require(result.images.first)
    #expect(result.images.count == 1)
    #expect(item.video == true)
    #expect(item.name == "demo clip.mp4")
    #expect(item.mimeType == "image/jpeg")
    #expect(item.refs == [RemoteMessageImage.refHash(video.path)])
    let kept = try #require(await RemoteSlideArchive.shared.original(scope: scope, id: item.id))
    defer { try? FileManager.default.removeItem(at: kept.deletingLastPathComponent()) }
    #expect(try Data(contentsOf: kept) == videoBytes)
    #expect(await RemoteSlideArchive.shared.original(scope: projectID.uuidString + "/c2", id: item.id) == nil)
    #expect(await RemoteSlideArchive.shared.original(scope: scope, id: video.path) == nil)
    #expect(await RemoteSlideArchive.shared.original(scope: scope, id: "../" + item.id) == nil)

    // The same file in a user message is the same video.
    let sent = await actor.received(text: "Look at \(video.path)", project: projectID, chat: "c1", originals: true,
                                    allowedRoots: [project], baseDirectory: project, videos: true)
    #expect(sent.images.map(\.id) == [item.id])

    // Until the cloud schema takes videos, the link stays text and is not an error.
    let old = await actor.previews(text: text, session: nil, scope: scope, allowedRoots: [project], baseDirectory: project)
    #expect(old.images.isEmpty && !old.failed)
}

@Test func videosThatCannotBeSentGetAnIDNoRequestAccepts() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let scope = UUID().uuidString + "/c1"
    let fake = root.appendingPathComponent("fake.mp4")
    try Data("not a video at all".utf8).write(to: fake)
    let large = root.appendingPathComponent("large.mp4")
    try videoBytes.write(to: large)
    let handle = try FileHandle(forWritingTo: large)
    try handle.truncate(atOffset: UInt64(RemoteAttachmentManifest.maximumOriginalBytes + 1))
    try handle.close()
    let result = await RemoteGeneratedImagePreviews().previews(text: "[a](\(fake.path)) [b](\(large.path))", session: nil, scope: scope,
                                                               allowedRoots: [root], baseDirectory: root, videos: true)
    #expect(result.images.count == 2)
    for item in result.images {
        #expect(item.id.hasPrefix("video-"))
        #expect(await RemoteSlideArchive.shared.original(scope: scope, id: item.id) == nil)
    }
}

@Test func videoContainersAreCheckedByTheirFirstBytes() {
    #expect(RemoteAttachmentManifest.matches(videoBytes, type: "video/mp4"))
    #expect(RemoteAttachmentManifest.matches(Data([0, 0, 0, 8]) + Data("wide".utf8) + Data(count: 8), type: "video/quicktime"))
    #expect(RemoteAttachmentManifest.matches(Data([0x1A, 0x45, 0xDF, 0xA3]) + Data(count: 8), type: "video/webm"))
    #expect(!RemoteAttachmentManifest.matches(Data("<html></html>".utf8), type: "video/mp4"))
    #expect(!RemoteAttachmentManifest.matches(Data("<html></html>".utf8), type: "video/webm"))
}

@Test func phonePhotosInsideASentenceGetPreviewsInTheirOwnChatOnly() async throws {
    let root = Locations.root.appendingPathComponent("mobile-photos")
    let folder = root.appendingPathComponent(UUID().uuidString.lowercased())
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let project = UUID(), chat = "photos-" + UUID().uuidString
    defer {
        try? FileManager.default.removeItem(at: folder)
        for id in [chat, "other"] { try? FileManager.default.removeItem(at: RemoteGeneratedImagePreviews.historyFolder(project: project, chat: id)) }
    }
    try MobilePhotoRetention.register(folder: folder, chat: chat)
    func file() -> URL { folder.appendingPathComponent(UUID().uuidString + ".jpg") }
    let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                         space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    let picture = try #require(context.makeImage())
    let inline = file(), listed = file(), link = file()
    for url in [inline, listed] {
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, picture, nil)
        #expect(CGImageDestinationFinalize(destination))
    }
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: inline)
    let text = "Compare \(inline.path), then \(link.path).\n\nAttached photos (open to process):\n\(listed.path)"
    #expect(RemoteGeneratedImagePreviews.mobilePhotos(in: text, root: root).map(\.path) == [inline, link, listed].map(\.path))
    #expect(RemoteGeneratedImagePreviews.mobilePhotos(in: "\(root.path)/x/\(UUID().uuidString).jpg \(folder.path)/../a.jpg \(folder.path)/retention.json", root: root).isEmpty)

    let previews = RemoteGeneratedImagePreviews()
    #expect(await previews.received(text: text, project: project, chat: chat, originals: false).images.count == 2)
    #expect(await previews.received(text: text, project: project, chat: "other", originals: false).images.isEmpty)
}
