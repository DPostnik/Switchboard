import Foundation
import os
import ImageIO
import UniformTypeIdentifiers
import AgentContract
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
    private struct Candidate {
        let url: URL
        let id: String
        let name: String
    }
    /// Raw JPEG byte budget shared across all previews in a single message so base64 + JSON metadata stays safely
    /// under Supabase's 530,000-byte `remote_web_images_bounded` constraint even with 16 images.
    static let messageRawBudget = 360_000
    static let maxEncodedImagesJSONBytes = 520_000
    private var cache: [String: Entry] = [:]

    nonisolated static func generatedImagesRoot(for session: AgentSessionReference) -> URL? {
        AgentIntegrationFactory.generatedImagesRoot(for: session)
    }

    func previews(text: String, session: AgentSessionReference?, scope: String? = nil, turn: String? = nil,
                  maxCount: Int? = nil, maxPerImageBytes: Int = 160 * 1024) async -> Result {
        // Every published message passes here on every publication; only slides or a Markdown image line are worth parsing.
        var result = Result()
        let limit = max(1, maxCount ?? (scope == nil ? 4 : 16))
        var candidates: [Candidate] = []
        var seen = Set<String>()
        if let scope, let turn {
            for slide in await RemoteSlideArchive.shared.slides(scope: scope, turn: turn) {
                guard !seen.contains(slide.id) else { continue }
                guard candidates.count < limit else { result.failed = true; break }
                guard let url = await RemoteSlideArchive.shared.original(scope: scope, id: slide.id) else {
                    result.failed = true; continue
                }
                seen.insert(slide.id)
                candidates.append(Candidate(url: url, id: slide.id, name: slide.name))
            }
        }
        if let session, let root = Self.generatedImagesRoot(for: session), text.contains("![") {
            for block in MarkdownBlocks.parse(text) {
                guard case .image(_, let source) = block else { continue }
                guard let resolved = Self.allowedFile(source: source, root: root) else { continue }
                var id = resolved.lastPathComponent
                var name = resolved.deletingPathExtension().lastPathComponent + ".jpg"
                if let scope, let bytes = try? Data(contentsOf: resolved),
                   let slide = try? await RemoteSlideArchive.shared.remember(bytes, name: resolved.lastPathComponent, scope: scope) {
                    id = slide.id; name = slide.name
                }
                guard !seen.contains(id) else { continue }
                guard candidates.count < limit else { result.failed = true; break }
                seen.insert(id)
                candidates.append(Candidate(url: resolved, id: id, name: name))
            }
        }
        guard !candidates.isEmpty else { return result }
        let perImageMaxBytes = max(16 * 1024, min(maxPerImageBytes, Self.messageRawBudget / candidates.count))
        for candidate in candidates {
            guard var image = preview(candidate.url, maxBytes: perImageMaxBytes) else {
                result.failed = true; continue
            }
            image.id = candidate.id
            image.name = candidate.name
            let next = result.images + [image]
            if (try? JSONEncoder().encode(next).count) ?? .max > Self.maxEncodedImagesJSONBytes {
                result.failed = true; break
            }
            result.images = next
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
                    guard var photo = preview(url, maxBytes: 64 * 1024) else { return nil }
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
    nonisolated static func encodePreview(at url: URL, maxBytes: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let attempts: [(Int, [Double])] = maxBytes <= 32 * 1024
            ? [(768, [0.8, 0.6, 0.4]), (512, [0.6, 0.4, 0.25]), (384, [0.5, 0.35, 0.2]), (256, [0.4, 0.2, 0.12]), (192, [0.25, 0.12])]
            : [(1024, [0.8, 0.6, 0.45]), (768, [0.7, 0.55, 0.4]), (512, [0.6, 0.4, 0.25]), (384, [0.4, 0.25, 0.15]), (256, [0.25, 0.12])]
        for (maxPx, qualities) in attempts {
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPx
            ] as CFDictionary) else { return nil }
            for quality in qualities {
                let data = NSMutableData()
                guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
                CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
                if CGImageDestinationFinalize(destination), data.length <= maxBytes {
                    return data as Data
                }
            }
        }
        return nil
    }
    private func preview(_ url: URL, maxBytes: Int) -> RemoteMessageImage? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 40 * 1024 * 1024,
              let modified = values.contentModificationDate else { return nil }
        let cacheKey = "\(url.path)#\(maxBytes)"
        if let entry = cache[cacheKey], entry.modified == modified, entry.size == size { return entry.image }
        guard let encoded = Self.encodePreview(at: url, maxBytes: maxBytes) else { return nil }
        let attachment = RemoteMessageImage(id: url.lastPathComponent, name: url.deletingPathExtension().lastPathComponent + ".jpg",
                                            mimeType: "image/jpeg", data: encoded.base64EncodedString())
        if cache.count >= 128 { cache.removeAll(keepingCapacity: true) }
        cache[cacheKey] = Entry(modified: modified, size: size, image: attachment)
        return attachment
    }
}
