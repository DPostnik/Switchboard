import Darwin
import Foundation

// What a shipped feature brought: a short text made without a model, and an optional video guide. The video stays on this Mac and is played
// only over the Direct connection; snapshots carry its ID alone.

// MARK: - Recap

public enum AssistantFeatureRecap {
    public static let maximumBullets = 3, maximumLength = 160

    /// The top-level list items of the changelog text, else the changed files, else the title.
    public static func bullets(changelog: String?, changedFiles: [String] = [], title: String, language: AppLanguage = L10n.language) -> [String] {
        var result: [String] = []
        for line in (changelog ?? "").split(whereSeparator: \.isNewline) where line.hasPrefix("- ") || line.hasPrefix("* ") {
            guard let text = clean(String(line.dropFirst(2))), !result.contains(text) else { continue }
            result.append(text)
            if result.count == maximumBullets { return result }
        }
        guard result.isEmpty else { return result }
        if let title = clean(title) { result.append(title) }
        if !changedFiles.isEmpty {
            let areas = Set(changedFiles.map { $0.split(separator: "/").dropLast().prefix(2).joined(separator: "/") }).subtracting([""]).sorted().prefix(3).joined(separator: ", ")
            let text = L10n.text("Изменено файлов: \(changedFiles.count)", "Files changed: \(changedFiles.count)", language: language) + (areas.isEmpty ? "" : " (\(areas))")
            if let text = clean(text) { result.append(text) }
        }
        return result
    }

    /// The list items that a commit adds, from its patch of the changelog.
    static func addedItems(patch: String) -> String {
        patch.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("+- ") }.map { $0.dropFirst() }.joined(separator: "\n")
    }

    /// Folders of this Mac and embedded data, which must not reach the cloud with a snapshot. Routes such as `/api/v1` stay.
    private static let hostPath = #"(?i)(?:file://|data:[a-z0-9.+-]+/[a-z0-9.+-]+[;,]|(?<![\w.])(?:~/|/(?:Users|Volumes|private|tmp|var|opt|usr|etc|home|Applications|Library)/))[^\s`"'<>)\]]*"#

    /// Nil when nothing is left. Redacted before the cut, so no secret is split into a part that no longer looks like one.
    static func clean(_ text: String) -> String? {
        let text = String(text.prefix(maximumLength * 16))
        let safe = text.replacingOccurrences(of: hostPath, with: "…", options: .regularExpression)
        let result = BatchPoolEntry.displayText(safe, limit: maximumLength)
        return result.isEmpty ? nil : result
    }
}

/// Reads what a published commit says about itself. A commit never changes, so each one is read once.
public actor AssistantFeatureRecapReader {
    public static let shared = AssistantFeatureRecapReader()
    private static let maximumKnown = 200, pause: TimeInterval = 300

    private struct Facts { var changelog = "", files: [String] = [] }
    private var known: [String: Facts] = [:]
    /// A repository where git hung, for example on a disk that is away: the page must not wait for it again with every commit.
    private var paused: [String: Date] = [:]

    public init() {}

    public func bullets(commit: String?, repository: String, text: String?, title: String) async -> [String] {
        guard let commit, RunningBuild.isCommitID(commit) else { return AssistantFeatureRecap.bullets(changelog: text, title: title) }
        let facts = await facts(commit, repository)
        return AssistantFeatureRecap.bullets(changelog: facts.changelog, changedFiles: facts.files, title: title)
    }

    private func facts(_ commit: String, _ repository: String) async -> Facts {
        let key = repository + "\n" + commit
        if let facts = known[key] { return facts }
        if let until = paused[repository], until > Date() { return Facts() }
        var facts = Facts()
        do {
            facts.changelog = AssistantFeatureRecap.addedItems(patch: try await show(commit, ["--unified=0", "--", "CHANGELOG.md", "changelog.d"], repository))
            if facts.changelog.isEmpty {
                facts.files = try await show(commit, ["--name-only", "-z"], repository).split(separator: "\0").map { $0.trimmingCharacters(in: .newlines) }.filter { !$0.isEmpty }
            }
        } catch {
            paused[repository] = Date().addingTimeInterval(Self.pause)
            return Facts()
        }
        if known.count >= Self.maximumKnown { known.removeAll() }
        known[key] = facts
        return facts
    }

    /// Empty for a commit that the repository does not have.
    private func show(_ commit: String, _ arguments: [String], _ repository: String) async throws -> String {
        let git = GitRunner(timeout: 3, environment: AutonomyProtectedPaths.hardenedEnvironment.merging(["GIT_NO_LAZY_FETCH": "1"]) { $1 })
        let result = try await git.run(AutonomyProtectedPaths.hardenedArguments
            + ["show", "--format=", "--first-parent", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", commit] + arguments, in: repository)
        return result.succeeded ? result.text : ""
    }
}

// MARK: - Video

public enum AssistantVideoGuidePolicy {
    public static let maximumPerDay = 2, maximumFiles = 20
    public static let maximumBytes = 30 * 1024 * 1024
    public static let retention: TimeInterval = 30 * 86_400
    public static let directoryName = "assistant-video-guides"

    /// The only file name that an ID from a request can stand for; nil for anything that is not a plain name.
    public static func fileName(id: String) -> String? {
        guard (1...64).contains(id.utf8.count), id.utf8.first != UInt8(ascii: "-"),
              id.utf8.allSatisfy({ (48...57).contains($0) || (97...122).contains($0) || $0 == UInt8(ascii: "-") }) else { return nil }
        return id + ".mp4"
    }
    /// The last 24 hours. A date in the future counts too, so a changed clock opens nothing.
    public static func allowsAnother(published: [Date], now: Date) -> Bool {
        published.count { $0 > now.addingTimeInterval(-86_400) } < maximumPerDay
    }
    /// The newest ones that are neither too old nor too many.
    static func retained(_ artifacts: [AssistantVideoGuideArtifact], now: Date) -> [AssistantVideoGuideArtifact] {
        Array(artifacts.filter { $0.createdAt > now.addingTimeInterval(-retention) }.sorted { ($0.createdAt, $0.id) > ($1.createdAt, $1.id) }.prefix(maximumFiles))
    }
}

public struct AssistantVideoGuideArtifact: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var projectID: UUID
    /// The shipped item of the briefing that the video explains.
    public var episodeKey: String
    public var shippedSHA: String?
    public var byteCount: Int
    public var createdAt: Date

    public func explains(_ item: AssistantBriefingShippedItem) -> Bool {
        projectID.uuidString.caseInsensitiveCompare(item.projectID) == .orderedSame
            && (episodeKey == item.episodeKey || shippedSHA != nil && shippedSHA == item.shippedSHA)
    }
}

/// What `ffprobe -show_entries format=format_name,duration:stream=codec_type,codec_name,pix_fmt -of json` prints.
public struct AssistantVideoGuideProbe: Decodable, Equatable, Sendable {
    struct Format: Decodable, Equatable { var format_name: String?, duration: String? }
    struct Stream: Decodable, Equatable { var codec_type: String?, codec_name: String?, pix_fmt: String? }
    var format: Format?
    var streams: [Stream]?

    public init(json: Data) throws { self = try JSONDecoder().decode(Self.self, from: json) }

    /// An MP4 that every browser plays: one H.264 `yuv420p` picture stream, and nothing else but sound.
    public var isPlayable: Bool {
        guard let format, format.format_name?.split(separator: ",").contains("mp4") == true, let duration = format.duration.flatMap(Double.init), duration.isFinite, duration > 0,
              let streams, streams.allSatisfy({ ["video", "audio"].contains($0.codec_type) }) else { return false }
        let video = streams.filter { $0.codec_type == "video" }
        return video.count == 1 && video[0].codec_name == "h264" && video[0].pix_fmt == "yuv420p"
    }
}

/// Takes the finished video of `AgentRoleID.autonomyVideoGuideWorker` into `<data folder>/assistant-video-guides/`. The worker's folder is not
/// trusted: the file is copied first, and only the copy is checked and kept.
public struct AssistantVideoGuideRunner: Sendable {
    public enum Failure: Error, Equatable, Sendable {
        case dailyLimit, invalidPath, tooLarge, notVideo, probeUnavailable, storage
    }
    /// Gets the path of the copy.
    public typealias Probe = @Sendable (String) async throws -> AssistantVideoGuideProbe

    private struct Manifest: Codable {
        var artifacts: [AssistantVideoGuideArtifact] = []
        /// Apart from `artifacts`: a deleted video still counts for its day.
        var published: [Date] = []
    }
    private static let manifestName = "manifest.json", maximumManifestBytes = 256 * 1024
    /// Files without an entry get this long, because another call may still be writing them.
    private static let orphanAge: TimeInterval = 3600
    /// The manifest is read, changed and written in one piece.
    private static let lock = NSLock()

    private let dataRoot: URL
    private let probe: Probe

    public init(dataRoot: URL, probe: @escaping Probe = AssistantVideoGuideRunner.ffprobe) { self.dataRoot = dataRoot; self.probe = probe }

    public static func directory(dataRoot: URL) -> URL { dataRoot.appendingPathComponent(AssistantVideoGuidePolicy.directoryName, isDirectory: true) }

    /// The skill goes only to the worker that makes the videos. Any other chat would pay for its description in every prompt.
    public static func skillDirectory(for roleID: String?, bundleResourceURL: URL? = Bundle.main.resourceURL) -> URL? {
        guard roleID == AgentRoleID.autonomyVideoGuideWorker else { return nil }
        return bundleResourceURL?.appendingPathComponent("Skills/feature-video-guide", isDirectory: true)
    }

    public func allowsAnother(now: Date = Date()) -> Bool {
        Self.lock.withLock { (try? load()).map { AssistantVideoGuidePolicy.allowsAnother(published: $0.published, now: now) } ?? false }
    }

    /// The videos that can be played now, the newest first. Removes the ones past their time.
    public func artifacts(now: Date = Date()) -> [AssistantVideoGuideArtifact] {
        Self.lock.withLock {
            guard let manifest = try? load(), !manifest.artifacts.isEmpty else { return [] }
            let retained = AssistantVideoGuidePolicy.retained(manifest.artifacts, now: now)
            if retained.count != manifest.artifacts.count { try? removeExpired(manifest, now: now) }
            guard let folder = try? guidesFolder(creates: false) else { return [] }
            return retained.filter { artifact in
                var info = stat()
                guard let name = AssistantVideoGuidePolicy.fileName(id: artifact.id), lstat(folder + "/" + name, &info) == 0 else { return false }
                return info.st_mode & S_IFMT == S_IFREG && info.st_size == artifact.byteCount
            }
        }
    }

    public func prune(now: Date = Date()) throws { try Self.lock.withLock { try removeExpired(try load(), now: now) } }

    /// `output`: the path of the video inside `workDirectory`.
    @discardableResult
    public func publish(output: String, in workDirectory: URL, projectID: UUID, episodeKey: String, shippedSHA: String? = nil,
                        now: Date = Date()) async throws -> AssistantVideoGuideArtifact {
        guard allowsAnother(now: now) else { throw Failure.dailyLimit }
        let data = try Self.video(output, in: workDirectory)
        let id = UUID().uuidString.lowercased(), folder = try guidesFolder(creates: true), copy = folder + "/." + id + ".tmp"
        defer { unlink(copy) }
        try Self.write(data, to: copy)
        guard try await probe(copy).isPlayable else { throw Failure.notVideo }

        let artifact = AssistantVideoGuideArtifact(id: id, projectID: projectID, episodeKey: episodeKey, shippedSHA: shippedSHA, byteCount: data.count, createdAt: now)
        try Self.lock.withLock {
            var manifest = try load()
            // Another video may have been finished during the check.
            guard AssistantVideoGuidePolicy.allowsAnother(published: manifest.published, now: now) else { throw Failure.dailyLimit }
            let file = folder + "/" + id + ".mp4"
            guard rename(copy, file) == 0 else { throw Failure.storage }
            manifest.artifacts.append(artifact)
            manifest.published.append(now)
            do { try removeExpired(manifest, now: now) } catch { unlink(file); throw error }
        }
        return artifact
    }

    // MARK: Files

    /// The real path of the data folder, so that `O_NOFOLLOW_ANY` refuses every link below it, also one in the place of the folder itself.
    private func guidesFolder(creates: Bool) throws(Failure) -> String {
        guard let root = Self.real(dataRoot.path) else { throw .storage }
        let folder = root + "/" + AssistantVideoGuidePolicy.directoryName
        if creates { mkdir(folder, 0o700) }
        var info = stat()
        guard lstat(folder, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw .storage }
        return folder
    }
    private static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func video(_ output: String, in workDirectory: URL) throws(Failure) -> Data {
        let parts = output.split(separator: "/", omittingEmptySubsequences: false)
        guard let root = real(workDirectory.path), output.lowercased().hasSuffix(".mp4"), !output.utf8.contains(0),
              !parts.contains(where: { ["", ".", ".."].contains($0) }) else { throw .invalidPath }
        let data = try read(root + "/" + output, limit: AssistantVideoGuidePolicy.maximumBytes)
        // The first box of an MP4, before any decoder sees the file.
        guard data.count > 12, data[4..<8].elementsEqual("ftyp".utf8) else { throw .notVideo }
        return data
    }

    /// A regular file without links on its path. The size is checked again while reading, because the file may still grow.
    private static func read(_ path: String, limit: Int) throws(Failure) -> Data {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw .invalidPath }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw .invalidPath }
        guard info.st_size <= limit else { throw .tooLarge }
        do {
            let data = try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).read(upToCount: limit + 1) ?? Data()
            guard data.count <= limit else { throw Failure.tooLarge }
            return data
        } catch let failure as Failure { throw failure } catch { throw .storage }
    }

    private static func write(_ data: Data, to path: String) throws(Failure) {
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw .storage }
        defer { close(descriptor) }
        do { try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: data) } catch { throw .storage }
    }

    // MARK: Manifest, only under `lock`

    /// Empty before the first video. An unreadable one throws, because without it the videos of the day are not known.
    private func load() throws(Failure) -> Manifest {
        var info = stat()
        guard lstat(Self.directory(dataRoot: dataRoot).path, &info) == 0 else { return Manifest() }
        let file = try guidesFolder(creates: false) + "/" + Self.manifestName
        guard lstat(file, &info) == 0 else { return Manifest() }
        let data = try Self.read(file, limit: Self.maximumManifestBytes)
        do { return try JSONDecoder().decode(Manifest.self, from: data) } catch { throw .storage }
    }

    /// Writes the manifest without the expired videos first and then deletes their files.
    private func removeExpired(_ manifest: Manifest, now: Date) throws(Failure) {
        var info = stat()
        guard lstat(Self.directory(dataRoot: dataRoot).path, &info) == 0 else { return }
        let folder = try guidesFolder(creates: false), retained = AssistantVideoGuidePolicy.retained(manifest.artifacts, now: now)
        let next = Manifest(artifacts: retained, published: manifest.published.filter { $0 > now.addingTimeInterval(-86_400) })
        let copy = folder + "/." + UUID().uuidString.lowercased() + ".tmp"
        defer { unlink(copy) }
        guard let data = try? JSONEncoder().encode(next) else { throw .storage }
        try Self.write(data, to: copy)
        guard rename(copy, folder + "/" + Self.manifestName) == 0 else { throw .storage }

        let kept = Set(retained.compactMap { AssistantVideoGuidePolicy.fileName(id: $0.id) })
        let expired = Set(manifest.artifacts.compactMap { AssistantVideoGuidePolicy.fileName(id: $0.id) }).subtracting(kept)
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [] where (name.hasSuffix(".mp4") || name.hasSuffix(".tmp")) && !kept.contains(name) {
            guard lstat(folder + "/" + name, &info) == 0, expired.contains(name) || Double(info.st_mtimespec.tv_sec) < now.timeIntervalSince1970 - Self.orphanAge else { continue }
            unlink(folder + "/" + name)
        }
    }

    // MARK: ffprobe

    /// The format is forced and only files are allowed, so a playlist under the name of a video opens nothing else.
    public static let ffprobe: Probe = { path in
        guard let executable = ["/opt/homebrew/bin/ffprobe", "/usr/local/bin/ffprobe"].first(where: FileManager.default.isExecutableFile) else { throw Failure.probeUnavailable }
        let result: GitRunner.Result
        do {
            result = try await GitRunner(executable: executable, timeout: 20, passesDirectoryFlag: false).run(
                ["-v", "error", "-protocol_whitelist", "file", "-f", "mov", "-show_entries", "format=format_name,duration:stream=codec_type,codec_name,pix_fmt", "-of", "json", path], in: "/")
        } catch { throw Failure.probeUnavailable }
        guard result.succeeded, let report = try? AssistantVideoGuideProbe(json: result.output) else { throw Failure.notVideo }
        return report
    }
}
