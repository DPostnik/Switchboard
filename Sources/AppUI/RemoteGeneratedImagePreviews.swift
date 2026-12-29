import Foundation
import os
import ImageIO
import UniformTypeIdentifiers
import AgentContract
import AppCore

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
        var refs: [String] = []
    }
    /// Raw JPEG byte budget shared across all previews in a single message so base64 + JSON metadata stays safely
    /// under Supabase's 530,000-byte `remote_web_images_bounded` constraint even with 16 images.
    static let messageRawBudget = 360_000
    static let maxEncodedImagesJSONBytes = 520_000
    static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "gif", "heic", "tiff", "tif", "bmp", "webp"]
    private static let markdownRefRegex = try? NSRegularExpression(
        pattern: #"(!)?\[([^\]\n]*)\]\((<[^>\n]+>|[^)\s]+)(?:\s+"[^"\n]*")?\)"#)
    private static let pathStartRegex = try? NSRegularExpression(
        pattern: #"(?:^|(?<=[\s"'(<\[]))(?:file://|~/|/)"#, options: [.anchorsMatchLines])
    private static let pathEndRegex = try? NSRegularExpression(
        pattern: #"\.(?:png|jpe?g|gif|heic|tiff?|bmp|webp)(?![\w.])"#, options: [.caseInsensitive])
    private var cache: [String: Entry] = [:]

    nonisolated static func generatedImagesRoot(for session: AgentSessionReference) -> URL? {
        AgentIntegrationFactory.generatedImagesRoot(for: session)
    }

    func previews(text: String, session: AgentSessionReference?, scope: String? = nil, turn: String? = nil,
                  allowedRoots: [URL] = [], baseDirectory: URL? = nil,
                  maxCount: Int? = nil, maxPerImageBytes: Int = 160 * 1024) async -> Result {
        // Every published message passes here on every publication; only slides or local image references are worth parsing.
        var result = Result()
        let limit = max(1, maxCount ?? (scope == nil ? 4 : 16))
        var candidates: [Candidate] = []
        var indexByID: [String: Int] = [:]
        var indexByPath: [String: Int] = [:]
        if let scope, let turn {
            for slide in await RemoteSlideArchive.shared.slides(scope: scope, turn: turn) {
                guard indexByID[slide.id] == nil else { continue }
                guard candidates.count < limit else { result.failed = true; break }
                guard let url = await RemoteSlideArchive.shared.original(scope: scope, id: slide.id) else {
                    result.failed = true; continue
                }
                indexByID[slide.id] = candidates.count
                indexByPath[url.path] = candidates.count
                candidates.append(Candidate(url: url, id: slide.id, name: slide.name))
            }
        }
        let sessionRoot = session.flatMap { Self.generatedImagesRoot(for: $0) }
        if sessionRoot != nil || !allowedRoots.isEmpty {
            let extracted = Self.extractImageReferences(in: text)
            for item in extracted {
                let resolved = sessionRoot.flatMap { Self.allowedFile(source: item.source, root: $0) }
                    ?? Self.allowedLocalFile(source: item.source, roots: allowedRoots, baseDirectory: baseDirectory)
                guard let resolved else { continue }
                let ref = item.isMarkdown ? RemoteMessageImage.refHash(item.source) : nil
                if let existing = indexByPath[resolved.path] {
                    if let ref, !candidates[existing].refs.contains(ref) { candidates[existing].refs.append(ref) }
                    continue
                }
                var id = RemoteSlideArchive.key(resolved.path)
                var name = resolved.lastPathComponent
                if let scope, let bytes = try? Data(contentsOf: resolved),
                   let slide = try? await RemoteSlideArchive.shared.remember(bytes, name: resolved.lastPathComponent, scope: scope) {
                    id = slide.id; name = slide.name
                }
                if let existing = indexByID[id] {
                    indexByPath[resolved.path] = existing
                    if let ref, !candidates[existing].refs.contains(ref) { candidates[existing].refs.append(ref) }
                    continue
                }
                guard candidates.count < limit else { result.failed = true; break }
                let pos = candidates.count
                indexByID[id] = pos
                indexByPath[resolved.path] = pos
                candidates.append(Candidate(url: resolved, id: id, name: name, refs: ref.map { [$0] } ?? []))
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
            image.refs = candidate.refs.isEmpty ? nil : candidate.refs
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
    func received(text: String, project: UUID, chat: String, originals: Bool,
                  allowedRoots: [URL] = [], baseDirectory: URL? = nil,
                  maxCount: Int = RemotePhoto.maximumCount, maxPerImageBytes: Int = 64 * 1024) -> Result {
        let hasRemotePhotos = text.contains("/remote-inbox/") || text.contains("/mobile-photos/")
        let hasLocalCandidates = !allowedRoots.isEmpty && Self.mayHaveImagePath(text)
        guard hasRemotePhotos || hasLocalCandidates else { return Result() }
        let history = Self.historyFolder(project: project, chat: chat)
        let inbox = RemoteAttachmentInbox.folder(project: project, chat: chat)
        var images: [RemoteMessageImage] = []
        var failed = false
        let limit = max(1, maxCount)
        func append(key: String, sources: () -> [URL]) {
            guard images.count < limit else { return }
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
            for photo in batch where images.count < limit && !images.contains(where: { $0.id == photo.id }) {
                images.append(photo)
            }
        }
        if hasRemotePhotos {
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
        }
        if hasLocalCandidates {
            let extracted = Self.extractImageReferences(in: text)
            var localCandidates: [Candidate] = []
            var indexByPath: [String: Int] = [:]
            for item in extracted {
                guard let resolved = Self.allowedLocalFile(source: item.source, roots: allowedRoots, baseDirectory: baseDirectory) else { continue }
                if resolved.path.contains("/remote-inbox/") || resolved.path.contains("/mobile-photos/") { continue }
                let ref = item.isMarkdown ? RemoteMessageImage.refHash(item.source) : nil
                if let existing = indexByPath[resolved.path] {
                    if let ref, !localCandidates[existing].refs.contains(ref) { localCandidates[existing].refs.append(ref) }
                    continue
                }
                let id = "local-" + RemoteSlideArchive.key(resolved.path)
                if images.contains(where: { $0.id == id }) { continue }
                guard images.count + localCandidates.count < limit else { failed = true; break }
                indexByPath[resolved.path] = localCandidates.count
                localCandidates.append(Candidate(url: resolved, id: id, name: resolved.lastPathComponent, refs: ref.map { [$0] } ?? []))
            }
            if !localCandidates.isEmpty {
                let perImageMaxBytes = max(16 * 1024, min(maxPerImageBytes, Self.messageRawBudget / max(1, images.count + localCandidates.count)))
                for candidate in localCandidates {
                    guard var photo = preview(candidate.url, maxBytes: perImageMaxBytes) else { failed = true; continue }
                    photo.id = candidate.id
                    photo.name = candidate.name
                    photo.refs = candidate.refs.isEmpty ? nil : candidate.refs
                    let next = images + [photo]
                    if (try? JSONEncoder().encode(next).count) ?? .max > Self.maxEncodedImagesJSONBytes {
                        failed = true; break
                    }
                    images = next
                }
            }
        }
        return Result(images: images, failed: failed)
    }

    nonisolated static func mayHaveImagePath(_ text: String) -> Bool {
        guard text.contains("/") || text.contains("]("), let pathEndRegex else { return false }
        return pathEndRegex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil
    }

    /// Extracts Markdown image/link targets and bare/bracketed local image paths in text order, skipping fenced and inline code.
    nonisolated static func extractImageReferences(in text: String) -> [(source: String, isMarkdown: Bool)] {
        guard mayHaveImagePath(text) else { return [] }
        var fence: Substring?
        let prose = text.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            let mark = line.drop { $0 == " " }.prefix(3)
            guard mark == "```" || mark == "~~~" else { return fence == nil }
            if fence == nil { fence = mark } else if fence == mark { fence = nil }
            return false
        }.joined(separator: "\n")
        let ns = prose as NSString
        let all = NSRange(location: 0, length: ns.length)
        var found: [(range: NSRange, source: String, isMarkdown: Bool)] = []
        if prose.contains("]("), let markdownRefRegex {
            for match in markdownRefRegex.matches(in: prose, range: all) {
                let quoted = ns.substring(to: match.range.location).filter { $0 == "`" }.count % 2 == 1
                guard !quoted else { continue }
                let raw = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                guard !raw.isEmpty else { continue }
                found.append((match.range, raw, true))
            }
        }
        if prose.contains("/"), let pathStartRegex, let pathEndRegex {
            let ends = pathEndRegex.matches(in: prose, range: all).map { NSMaxRange($0.range) }
            if !ends.isEmpty {
                var lastEnd = 0
                for match in pathStartRegex.matches(in: prose, range: all) {
                    let from = match.range.location
                    if from < lastEnd { continue }
                    if found.contains(where: { NSLocationInRange(from, $0.range) }) { continue }
                    let quoted = ns.substring(to: from).filter { $0 == "`" }.count % 2 == 1
                    guard !quoted else { continue }
                    for to in ends where to > from + 1 {
                        let range = NSRange(location: from, length: to - from)
                        let candidate = ns.substring(with: range)
                        if candidate.contains("\n") || range.length > 1024 { break }
                        let opens = from > 0 && ns.character(at: from - 1) == 0x5B
                        let closes = to < ns.length && ns.character(at: to) == 0x5D
                        if opens != closes { break }
                        found.append((range, candidate, false))
                        lastEnd = to
                        break
                    }
                }
            }
        }
        return found.sorted { $0.range.location < $1.range.location }.map { ($0.source, $0.isMarkdown) }
    }

    /// Resolves a local image target (absolute, `~/`, `file://`, or relative to `baseDirectory`) if and only if
    /// it is a regular image file strictly inside one of `roots` with no symlink escape.
    nonisolated static func allowedLocalFile(source: String, roots: [URL], baseDirectory: URL? = nil) -> URL? {
        guard !roots.isEmpty else { return nil }
        var raw = source.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix("<"), raw.hasSuffix(">"), raw.count >= 2 {
            raw = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !raw.isEmpty else { return nil }
        let url: URL
        if raw.hasPrefix("file://") {
            let encoded = raw.replacingOccurrences(of: " ", with: "%20")
            guard let file = URL(string: raw) ?? URL(string: encoded), file.isFileURL,
                  file.host == nil || file.host == "" || file.host == "localhost" else { return nil }
            url = file
        } else if raw.contains("://") || raw.lowercased().hasPrefix("data:") {
            return nil
        } else {
            var path = (raw.removingPercentEncoding ?? raw).replacingOccurrences(of: "\\ ", with: " ")
            if path.hasPrefix("~/") {
                path = FileManager.default.homeDirectoryForCurrentUser.path + path.dropFirst(1)
            }
            if path.hasPrefix("/") {
                url = URL(fileURLWithPath: path)
            } else if let baseDirectory {
                url = baseDirectory.appendingPathComponent(path)
            } else {
                return nil
            }
        }
        let lexical = url.standardizedFileURL
        guard imageExtensions.contains(lexical.pathExtension.lowercased()) else { return nil }
        guard let values = try? lexical.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isSymbolicLink != true, values.isRegularFile == true else { return nil }
        let resolved = lexical.resolvingSymlinksInPath()
        for root in roots {
            let lexicalRoot = root.standardizedFileURL
            let resolvedRoot = lexicalRoot.resolvingSymlinksInPath()
            let resolvedPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
            guard resolved.path.hasPrefix(resolvedPrefix) else { continue }
            let lexicalPrefix = lexicalRoot.path.hasSuffix("/") ? lexicalRoot.path : lexicalRoot.path + "/"
            let relative: String
            if lexical.path.hasPrefix(lexicalPrefix) {
                relative = String(lexical.path.dropFirst(lexicalPrefix.count))
            } else if lexical.path.hasPrefix(resolvedPrefix) {
                relative = String(lexical.path.dropFirst(resolvedPrefix.count))
            } else {
                continue
            }
            guard resolved.path == resolvedRoot.appendingPathComponent(relative).standardizedFileURL.path else { continue }
            return resolved
        }
        return nil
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
