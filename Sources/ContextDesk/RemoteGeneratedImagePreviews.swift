import Foundation
import os
import ImageIO
import UniformTypeIdentifiers
import ContextCore

/// Previews for generated images and host-received photos belonging to the published chat.
/// Image decoding runs on the actor executor, not on the main application thread.
actor RemoteGeneratedImagePreviews {
    struct Result: Sendable {
        var images: [RemoteMessageImage] = []
        var failed = false
    }
    private struct Entry {
        var modified: Date
        var size: Int
        var image: RemoteMessageImage
    }
    private var cache: [String: Entry] = [:]
    func previews(text: String, session: String?, scope: String? = nil, turn: String? = nil) async -> Result {
        // Every published message passes here on every publication; only a Markdown image line is worth parsing.
        var result = Result()
        if let scope, let turn {
            for slide in await RemoteSlideArchive.shared.slides(scope: scope, turn: turn) {
                guard let url = await RemoteSlideArchive.shared.original(scope: scope, id: slide.id), var image = preview(url) else { continue }
                image.id = slide.id; image.name = slide.name
                result.images.append(image)
            }
        }
        guard let session, UUID(uuidString: session) != nil, text.contains("![") else { return result }
        let root = Locations.codexHome.appendingPathComponent("generated_images").appendingPathComponent(session).standardizedFileURL
        for block in MarkdownBlocks.parse(text) {
            guard case .image(_, let source) = block else { continue }
            guard let resolved = Self.allowedFile(source: source, root: root) else { continue }
            guard result.images.count < (scope == nil ? 4 : 16) else { result.failed = true; break }
            guard var image = preview(resolved) else { result.failed = true; continue }
            if let scope, let bytes = try? Data(contentsOf: resolved), let slide = try? await RemoteSlideArchive.shared.remember(bytes, name: resolved.lastPathComponent, scope: scope) {
                image.id = slide.id; image.name = slide.name
            }
            if !result.images.contains(where: { $0.id == image.id }) { result.images.append(image) }
        }
        return result
    }
    nonisolated static func historyFolder(project: UUID, chat: String) -> URL {
        Locations.root.appendingPathComponent("remote-photo-previews")
            .appendingPathComponent(RemoteSlideArchive.key(project.uuidString + "/" + chat))
    }

    /// The history copy contains bounded JPEGs only. Transfer files expire independently.
    func received(text: String, project: UUID, chat: String, originals: Bool) -> Result {
        guard text.contains("/remote-inbox/") || text.contains("/mobile-photos/") else { return Result() }
        let history = Self.historyFolder(project: project, chat: chat)
        let inbox = RemoteAttachmentInbox.folder(project: project, chat: chat)
        var images: [RemoteMessageImage] = []
        func append(key: String, sources: () -> [URL]) {
            guard images.count < RemotePhoto.maximumCount else { return }
            let record = history.appendingPathComponent(RemoteSlideArchive.key(key) + ".json")
            let batch: [RemoteMessageImage]
            if let data = try? Data(contentsOf: record),
               let saved = try? JSONDecoder().decode([RemoteMessageImage].self, from: data) {
                batch = saved
            } else {
                batch = sources().prefix(RemotePhoto.maximumCount).compactMap { url in
                    guard var photo = preview(url) else { return nil }
                    let opaque = RemoteSlideArchive.key(url.path)
                    photo.id = "preview-" + opaque
                    photo.name = "preview.jpg"
                    return photo
                }
                guard !batch.isEmpty else { return }
                do {
                    try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true,
                                                           attributes: [.posixPermissions: 0o700])
                    try JSONEncoder().encode(batch).write(to: record, options: .atomic)
                } catch { AppLog.remote.error("Could not save received photo preview") }
            }
            for photo in batch where images.count < RemotePhoto.maximumCount && !images.contains(where: { $0.id == photo.id }) {
                images.append(photo)
            }
        }
        if originals {
            for folder in RemoteAttachmentInbox.receiptFolders(text, inbox: inbox) {
                append(key: folder.path) { RemoteAttachmentInbox.imageFiles(in: folder) }
            }
        }
        let root = Locations.root.appendingPathComponent("mobile-photos")
        for line in text.components(separatedBy: "\n") where line.hasPrefix(root.path + "/") {
            let file = URL(fileURLWithPath: line)
            let folder = file.deletingLastPathComponent()
            guard file.pathExtension == "jpg", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                  UUID(uuidString: folder.lastPathComponent) != nil,
                  line == root.appendingPathComponent(folder.lastPathComponent).appendingPathComponent(file.lastPathComponent).path else { continue }
            append(key: line) {
                guard file.path == file.resolvingSymlinksInPath().path,
                      MobilePhotoRetention.belongsToChat(chat, folder: folder) else { return [] }
                return [file]
            }
        }
        return Result(images: images)
    }

    nonisolated static func allowedFile(source: String, root: URL) -> URL? {
        let lexicalRoot = root.standardizedFileURL
        guard lexicalRoot.path == lexicalRoot.resolvingSymlinksInPath().path else { return nil }
        let url: URL
        if source.hasPrefix("file://"), let file = URL(string: source), file.isFileURL,
           file.host == nil || file.host == "" || file.host == "localhost" { url = file }
        else if source.hasPrefix("/") { url = URL(fileURLWithPath: source.removingPercentEncoding ?? source) }
        else { return nil }
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path == url.standardizedFileURL.path,
              url.standardizedFileURL.deletingLastPathComponent().path == lexicalRoot.path,
              resolved.deletingLastPathComponent().path == lexicalRoot.path else { return nil }
        return resolved
    }
    private func preview(_ url: URL) -> RemoteMessageImage? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 40 * 1024 * 1024,
              let modified = values.contentModificationDate else { return nil }
        if let entry = cache[url.path], entry.modified == modified, entry.size == size { return entry.image }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 768
              ] as CFDictionary) else { return nil }
        for quality in [0.8, 0.6, 0.4, 0.2, 0.1] {
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(destination), data.length <= 22 * 1024 else { continue }
            let attachment = RemoteMessageImage(id: url.lastPathComponent, name: url.deletingPathExtension().lastPathComponent + ".jpg",
                                                mimeType: "image/jpeg", data: (data as Data).base64EncodedString())
            if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
            cache[url.path] = Entry(modified: modified, size: size, image: attachment)
            return attachment
        }
        return nil
    }
}
