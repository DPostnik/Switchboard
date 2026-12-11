import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Testing
import ACPAdapter
import AgentContract
import ContextCore
@testable import ContextDesk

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
