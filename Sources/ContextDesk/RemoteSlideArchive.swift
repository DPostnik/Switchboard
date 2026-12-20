import Foundation
import CryptoKit
import Darwin
import ContextCore
import AgentContract

/// Captures PsyWiki's published slide directory around an interactive turn. The
/// receipt points to immutable host-owned bytes and is scoped to project + chat.
actor RemoteSlideArchive {
    static let shared = RemoteSlideArchive()
    struct Slide: Codable, Sendable {
        let id: String
        let name: String
    }
    private struct Stamp: Equatable { let size: Int; let modified: Date; let inode: UInt64 }
    private struct Start { let root: URL; let files: [String: Stamp]; var exclusive: Bool }
    private struct SlideCacheKey: Hashable { let scope: String; let turn: String }
    private static let ioQueue = DispatchQueue(label: "local.daniil.switchboard.remote-slide-archive", qos: .utility)
    private var slidesCache: [SlideCacheKey: [Slide]] = [:]
    private(set) var revision: UInt64 = 0
    private var running: [String: String] = [:]
    private var starts: [String: Start] = [:]
    private static let types = Set(["png", "jpg", "jpeg", "webp"])
    static func key(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func archive(_ scope: String) -> URL {
        Locations.root.appendingPathComponent("remote-slides").appendingPathComponent(Self.key(scope))
    }
    private func listing(_ root: URL) -> [String: Stamp]? {
        let folder = root.appendingPathComponent("raw/assets")
        guard root.path == root.resolvingSymlinksInPath().path, folder.standardizedFileURL.path == folder.resolvingSymlinksInPath().path else { return nil }
        guard FileManager.default.fileExists(atPath: folder.path) else { return [:] }
        var complete = true
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles],
            errorHandler: { _, _ in complete = false; return false }) else { return nil }
        var files: [String: Stamp] = [:]
        for case let file as URL in walker {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path) else { return nil }
            if attrs[.type] as? FileAttributeType == .typeSymbolicLink || file.lastPathComponent.lowercased() == "clients" { walker.skipDescendants(); continue }
            guard attrs[.type] as? FileAttributeType == .typeRegular, Self.types.contains(file.pathExtension.lowercased()),
                  let size = attrs[.size] as? Int, size > 0, size <= 40 * 1024 * 1024,
                  let date = attrs[.modificationDate] as? Date, let inode = attrs[.systemFileNumber] as? UInt64 else { continue }
            files[String(file.path.dropFirst(root.path.count + 1))] = Stamp(size: size, modified: date, inode: inode)
        }
        return complete ? files : nil
    }
    func begin(chat: String, path: String) {
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let others = starts.keys.filter { $0 != chat && starts[$0]?.root == root }
        for other in others { starts[other]?.exclusive = false }
        starts[chat] = listing(root).map { Start(root: root, files: $0, exclusive: others.isEmpty && !running.contains(where: { $0.key != chat && $0.value == root.path })) }
    }
    func started(chat: String, path: String) {
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        running[chat] = root
        for other in Array(starts.keys) where other != chat && starts[other]?.root.path == root {
            starts[other]?.exclusive = false
            starts[chat]?.exclusive = false
        }
    }
    func finish(chat: String, scope: String, turn: String) async {
        running.removeValue(forKey: chat)
        guard let start = starts.removeValue(forKey: chat), start.exclusive, let end = listing(start.root) else { return }
        let paths = end.keys.filter { start.files[$0] != end[$0] }.sorted()
        let folder = archive(scope)
        var slides: [Slide] = []
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            for path in paths.prefix(16) {
                guard let stamp = end[path], let bytes = Self.read(path, root: start.root, stamp: stamp) else { continue }
                if let slide = try remember(bytes, name: (path as NSString).lastPathComponent, scope: scope) { slides.append(slide) }
            }
            if !slides.isEmpty {
                let existing = await self.slides(scope: scope, turn: turn)
                let merged = Self.mergedSlides(slides + existing)
                try JSONEncoder().encode(merged).write(to: folder.appendingPathComponent(Self.key(turn) + ".json"), options: .atomic)
                slidesCache[SlideCacheKey(scope: scope, turn: turn)] = merged
                revision &+= 1
            }
        } catch { return }
    }
    func captureCheckpoint(_ changes: TurnChanges, scope: String, turn: String, engine: GitCheckpoints) async {
        guard changes.otherChats != true else { return }
        let candidates = (changes.list ?? []).filter {
            !$0.path.hasPrefix("raw/assets/") && Self.types.contains(($0.path as NSString).pathExtension.lowercased())
        }
        var additions: [Slide] = []
        for candidate in candidates.prefix(16) {
            guard let data = try? await engine.imageData(candidate.path, at: changes),
                  let slide = try? remember(data, name: (candidate.path as NSString).lastPathComponent, scope: scope) else { continue }
            additions.append(slide)
        }
        if !additions.isEmpty {
            let existing = await slides(scope: scope, turn: turn)
            let merged = Self.mergedSlides(existing + additions)
            let file = archive(scope).appendingPathComponent(Self.key(turn) + ".json")
            if (try? JSONEncoder().encode(merged).write(to: file, options: .atomic)) != nil {
                slidesCache[SlideCacheKey(scope: scope, turn: turn)] = merged
                revision &+= 1
            }
        }
    }
    private static func mergedSlides(_ list: [Slide]) -> [Slide] {
        var seen = Set<String>()
        return Array(list.sorted { $0.name == $1.name ? $0.id < $1.id : $0.name < $1.name }
            .filter { seen.insert($0.id).inserted }
            .prefix(16))
    }
    private static func read(_ path: String, root: URL, stamp: Stamp) -> Data? {
        var fd = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        let parts = path.split(separator: "/")
        for (index, part) in parts.enumerated() {
            let next = openat(fd, String(part), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | (index == parts.count - 1 ? 0 : O_DIRECTORY))
            guard next >= 0 else { return nil }
            close(fd); fd = next
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1, info.st_ino == stamp.inode, info.st_size == stamp.size else { return nil }
        let data = try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: stamp.size + 1)
        return data?.count == stamp.size ? data : nil
    }
    func remember(_ data: Data, name: String, scope: String) throws -> Slide? {
        let ext = (name as NSString).pathExtension.lowercased()
        guard Self.types.contains(ext), data.count <= 40 * 1024 * 1024 else { return nil }
        let id = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "." + ext
        let folder = archive(scope)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent(id)
        if !FileManager.default.fileExists(atPath: file.path) {
            try data.write(to: file, options: .atomic)
            revision &+= 1
        }
        return Slide(id: id, name: name)
    }
    func slides(scope: String, turn: String) async -> [Slide] {
        let cacheKey = SlideCacheKey(scope: scope, turn: turn)
        if let cached = slidesCache[cacheKey] { return cached }
        let file = archive(scope).appendingPathComponent(Self.key(turn) + ".json")
        let decoded: [Slide] = await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                Perf.recordMainThreadIO("RemoteSlideArchive.slides")
                guard let data = try? Data(contentsOf: file),
                      let list = try? JSONDecoder().decode([Slide].self, from: data) else {
                    continuation.resume(returning: [])
                    return
                }
                continuation.resume(returning: list)
            }
        }
        if slidesCache[cacheKey] == nil {
            if slidesCache.count >= 512 { slidesCache.removeAll(keepingCapacity: true) }
            slidesCache[cacheKey] = decoded
        }
        return slidesCache[cacheKey] ?? decoded
    }
    func invalidateSlidesCache() {
        slidesCache.removeAll()
        revision &+= 1
    }
    func original(scope: String, id: String) -> URL? {
        guard id.range(of: #"^[a-f0-9]{64}\.(png|jpe?g|webp)$"#, options: .regularExpression) != nil else { return nil }
        let file = archive(scope).appendingPathComponent(id)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }
}
