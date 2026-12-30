import AppCore
import CryptoKit
import Darwin
import Foundation
import SwitchboardShared

/// Read-only files, changes and media of a chat's folder. Every path is checked after links are resolved: the answer never comes from
/// outside the folder, from `.git`, or from a secret file.
public actor DirectFilePreviewHandler {
    /// The last part of `/api/v1/chats/:id/<route>`.
    enum Route: String {
        case files, file, diff
        case mediaToken = "media-token"
    }

    private struct Refusal: Error, Equatable {
        let status: Int
        let code: String
        static let badRequest = Self(status: 400, code: "bad_request")
        static let outsideRoot = Self(status: 403, code: "outside_root")
        static let gitDir = Self(status: 403, code: "git_dir")
        static let secretFile = Self(status: 403, code: "secret_file")
        static let notFound = Self(status: 404, code: "not_found")
        static let tooLarge = Self(status: 413, code: "too_large")
        static let unavailable = Self(status: 503, code: "unavailable")
    }

    static let linkLifetime: TimeInterval = 60
    private static let defaultFileBytes = 512 * 1024, maxFileBytes = 2 * 1024 * 1024
    private static let maxEntries = 2000
    private static let maxDiffBytes = 1024 * 1024, maxDiffFiles = 1000, maxDiffPathBytes = 256 * 1024
    private static let diffTimeout: TimeInterval = 10
    /// A player asks for the rest of a video in one range and continues after a shorter answer.
    private static let maxRangeBytes = 8 * 1024 * 1024
    /// The whole answer is in memory.
    private static let maxWholeMediaBytes = 64 * 1024 * 1024

    /// Folders with keys or app data, which may lie inside the folder of a chat.
    public static var hostFolders: [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [".ssh", ".aws", ".gnupg"].map { home + "/" + $0 }
            + [Locations.root.path, ExternalSandboxLocations.root.path]
    }

    private let closedFolders: [String]
    /// `closedFolders` without links and in lower case, read again for each request.
    private var closed: [String] = []
    private let now: @Sendable () -> Date
    /// A new key for each launch: links live for a minute.
    private let key = SymmetricKey(size: .bits256)

    public init(closedFolders: [String] = DirectFilePreviewHandler.hostFolders, now: @escaping @Sendable () -> Date = { Date() }) {
        self.closedFolders = closedFolders; self.now = now
    }

    /// For a client whose session is already verified.
    func respond(_ route: Route, _ request: DirectHTTPRequest, chat: String, query: [String: String], session: UUID,
                 backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        do {
            let root = try await root(chat, backend)
            switch route {
            case .files: return try DirectRemoteServer.json(list(query["path"], in: root))
            case .file: return try file(request, query, in: root)
            case .diff: return try DirectRemoteServer.json(await diff(in: root))
            case .mediaToken: return try token(chat: chat, path: query["path"], session: session, in: root)
            }
        } catch let refusal as Refusal { return DirectRemoteServer.failure(refusal.status, refusal.code) }
    }

    // MARK: paths

    private struct Place {
        /// Without links.
        let real: String
        /// What the client asked for, relative to the root.
        let path: String
    }

    private func root(_ chat: String, _ backend: (any DirectRemoteBackend)?) async throws(Refusal) -> String {
        guard let backend else { throw .unavailable }
        closed = closedFolders.map { (Self.real($0) ?? $0).lowercased() }
        guard let root = await backend.chatRoot(chat: chat).flatMap(Self.real) else { throw .notFound }
        return root
    }

    private static func real(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
    private static func contains(_ folder: String, _ path: String) -> Bool { path == folder || path.hasPrefix(folder == "/" ? "/" : folder + "/") }

    /// The volume may ignore case, so names compare without it.
    private static func nameRefusal(_ relative: String) -> Refusal? {
        let names = relative.lowercased().split(separator: "/").map(String.init)
        if names.contains(".git") { return .gitDir }
        return names.contains(where: ProjectSecretFiles.isSecret) ? .secretFile : nil
    }

    /// `path` has no links.
    private func refusal(real path: String, in root: String) -> Refusal? {
        guard Self.contains(root, path) else { return .outsideRoot }
        let folded = path.lowercased()
        if closed.contains(where: { Self.contains($0, folded) }) { return .outsideRoot }
        return Self.nameRefusal(String(path.dropFirst(root.count)))
    }

    /// Checks the path as written and again after links are resolved.
    private func resolve(_ path: String?, in root: String) throws(Refusal) -> Place {
        let path = path ?? ""
        guard !DirectRemoteProtocol.hasControlCharacters(path) else { throw .badRequest }
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard !path.hasPrefix("/"), !parts.contains("..") else { throw .outsideRoot }
        let relative = parts.joined(separator: "/"), full = relative.isEmpty ? root : root + "/" + relative
        if let refusal = Self.nameRefusal(relative) { throw refusal }
        // For a missing file the closest folder that exists decides: the answer must not tell which files exist outside the root.
        var existing = full
        while Self.real(existing) == nil, existing != "/" { existing = (existing as NSString).deletingLastPathComponent }
        guard let place = Self.real(existing) else { throw .notFound }
        if let refusal = refusal(real: place, in: root) { throw refusal }
        guard existing == full else { throw .notFound }
        return Place(real: place, path: relative)
    }

    // MARK: files

    private struct OpenFile {
        let descriptor: Int32
        let size: Int
        func close() { Darwin.close(descriptor) }
        /// Fewer bytes only when the file became shorter.
        func read(_ range: Range<Int>) throws -> Data {
            var data = Data(count: range.count), done = 0
            while done < range.count {
                let count = data.withUnsafeMutableBytes { pread(descriptor, $0.baseAddress?.advanced(by: done), range.count - done, off_t(range.lowerBound + done)) }
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw CocoaError(.fileReadUnknown) }
                if count == 0 { break }
                done += count
            }
            return data.prefix(done)
        }
    }

    /// `O_NOFOLLOW_ANY` refuses a link that appeared after the check.
    private static func open(_ place: Place) throws(Refusal) -> OpenFile {
        let descriptor = Darwin.open(place.real, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw .notFound }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { Darwin.close(descriptor); throw .notFound }
        return OpenFile(descriptor: descriptor, size: Int(info.st_size))
    }

    private func list(_ path: String?, in root: String) throws(Refusal) -> DirectFileListResponse {
        let folder = try resolve(path, in: root)
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.real) else { throw .notFound }
        var entries: [DirectFileEntry] = []
        for name in names where !DirectRemoteProtocol.hasControlCharacters(name) {
            guard let real = Self.real(folder.real + "/" + name), Self.nameRefusal(name) == nil, refusal(real: real, in: root) == nil else { continue }
            var info = stat()
            guard lstat(real, &info) == 0 else { continue }
            let kind: DirectFileKind
            switch info.st_mode & S_IFMT {
            case S_IFREG: kind = .file
            case S_IFDIR: kind = .directory
            default: continue
            }
            entries.append(DirectFileEntry(name: name, path: folder.path.isEmpty ? name : folder.path + "/" + name, kind: kind,
                                           size: kind == .file ? Int(info.st_size) : nil, modifiedAt: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))))
        }
        entries.sort { $0.kind == $1.kind ? $0.name.localizedStandardCompare($1.name) == .orderedAscending : $0.kind == .directory }
        return DirectFileListResponse(path: folder.path, entries: Array(entries.prefix(Self.maxEntries)), truncated: entries.count > Self.maxEntries)
    }

    private func file(_ request: DirectHTTPRequest, _ query: [String: String], in root: String) throws -> DirectHTTPResponse {
        var limit = Self.defaultFileBytes
        if let text = query["maxBytes"] {
            guard let value = Int(text), value > 0 else { throw Refusal.badRequest }
            limit = min(value, Self.maxFileBytes)
        }
        let place = try resolve(query["path"], in: root), file = try Self.open(place)
        defer { file.close() }
        let data = try file.read(0..<min(file.size, limit)), truncated = file.size > limit
        let text = Self.text(data, isCut: truncated)
        var response = try DirectRemoteServer.json(DirectFileContentResponse(path: place.path, size: file.size, mediaType: Self.mediaType(place.real),
                                                                             isBinary: text == nil, truncated: truncated, content: text))
        // Of the answer, so another `maxBytes` has another tag.
        let tag = "\"" + DirectHMAC.sha256Hex(response.body) + "\""
        let known = request.headers.values("If-None-Match").flatMap { $0.split(separator: ",") }.map { $0.trimmingCharacters(in: .whitespaces) }
        if known.contains(where: { $0 == "*" || $0 == tag || $0 == "W/" + tag }) {
            response = try DirectHTTPResponse(status: 304, headers: ["Cache-Control": "no-store"])
        }
        try response.headers.add("ETag", tag)
        return response
    }

    /// Nil for a binary file. The limit may cut the last character of a text.
    private static func text(_ data: Data, isCut: Bool) -> String? {
        guard !data.contains(0) else { return nil }
        if let text = String(data: data, encoding: .utf8) { return text }
        guard isCut, let lead = data.suffix(3).lastIndex(where: { (0xC2...0xF4).contains($0) }) else { return nil }
        return String(data: data[..<lead], encoding: .utf8)
    }

    // MARK: changes

    private func diff(in root: String) async throws(Refusal) -> DirectDiffResponse {
        let git = DiffGit(root: root, deadline: Date(timeIntervalSinceNow: Self.diffTimeout), limit: Self.maxDiffBytes)
        // Settings of the repository can name another folder as its working tree.
        let top = try await git.run(["rev-parse", "--show-toplevel"])
        guard top.status == 0, let folder = Self.real(top.text.trimmingCharacters(in: .newlines)) else { throw .notFound }
        guard Self.contains(folder, root) else { throw .outsideRoot }
        let filters = try await git.filterOverrides()

        var base = "HEAD"
        if try await git.run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"]).status != 0 {
            let empty = try await git.run(["hash-object", "-t", "tree", "/dev/null"])
            guard empty.status == 0 else { throw .unavailable }
            base = empty.text.trimmingCharacters(in: .newlines)
        }
        // A changed submodule is compared by its commit only: a look inside would use the submodule's own settings.
        let options = ["diff", "--relative", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-color", "--ignore-submodules=dirty", "--submodule=short"]
        let changes = try await git.run(options + ["--raw", "--numstat", "-z", base, "--"], environment: filters)
        guard changes.isUsable else { throw .unavailable }
        let others = try await git.run(["ls-files", "--others", "--exclude-standard", "-z"])
        guard others.isUsable else { throw .unavailable }

        var files = Self.summaries(changes.records) + others.records.filter { !$0.hasSuffix("/") }.map { DirectDiffFileSummary(path: $0, status: .untracked) }
        files.removeAll { Self.nameRefusal($0.path) == .gitDir }
        for index in files.indices {
            // The file itself may be a link, which git shows as text; its folder decides.
            let folder = ((root + "/" + files[index].path) as NSString).deletingLastPathComponent
            guard let refusal = Self.nameRefusal(files[index].path) ?? refusal(real: folder, in: root) else { continue }
            files[index] = DirectDiffFileSummary(path: files[index].path, status: files[index].status, omitted: refusal.code)
        }

        // Of the whole list: a file after the limit must stay out of the patch too.
        let refused = files.filter { $0.omitted != nil }.map(\.path)
        var truncated = changes.isCut || others.isCut || files.count > Self.maxDiffFiles
        files = Array(files.prefix(Self.maxDiffFiles))
        // The refused files of a cut list are not known.
        guard !changes.isCut else { return DirectDiffResponse(files: files, patch: "", truncated: true) }
        var paths: [String] = [], bytes = 0
        for file in files where file.status != .untracked && file.omitted == nil {
            // Git takes a path for a folder too: a deleted file `a` would bring in `a/.env`.
            guard !refused.contains(where: { $0.hasPrefix(file.path + "/") }) else { continue }
            bytes += file.path.utf8.count + 1
            guard bytes <= Self.maxDiffPathBytes else { truncated = true; break }
            paths.append(file.path)
        }
        // Without paths git would show every file.
        guard !paths.isEmpty else { return DirectDiffResponse(files: files, patch: "", truncated: truncated) }
        let patch = try await git.run(options + ["--patch", "--unified=3", "--src-prefix=a/", "--dst-prefix=b/", base, "--"] + paths,
                                      environment: filters.merging(["GIT_LITERAL_PATHSPECS": "1"]) { _, new in new })
        guard patch.isUsable else { throw .unavailable }
        var data = patch.output
        if patch.isCut { data = data.prefix(through: data.lastIndex(of: UInt8(ascii: "\n")) ?? data.startIndex) }
        return DirectDiffResponse(files: files, patch: String(decoding: data, as: UTF8.self), truncated: truncated || patch.isCut)
    }

    /// Reads `git diff --raw --numstat --no-renames -z`: first `:<old mode> <new mode> <old id> <new id> <status>`, NUL, path, NUL for each
    /// file, then `<added> TAB <removed> TAB <path>`, NUL for each file, with `-` as the counts of a binary file.
    private static func summaries(_ records: [String]) -> [DirectDiffFileSummary] {
        var files: [DirectDiffFileSummary] = [], positions: [String: Int] = [:], index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            if record.hasPrefix(":") {
                guard index < records.count else { break }
                let path = records[index], status: DirectDiffFileStatus
                index += 1
                switch record.last {
                case "A": status = .added
                case "D": status = .deleted
                case "T": status = .typeChanged
                case "U": status = .unmerged
                default: status = .modified
                }
                if let known = positions[path] { files[known].status = .unmerged; continue }
                positions[path] = files.count
                files.append(DirectDiffFileSummary(path: path, status: status))
            } else {
                let fields = record.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard fields.count == 3, let position = positions[String(fields[2])] else { continue }
                files[position].added = Int(fields[0]); files[position].removed = Int(fields[1])
                files[position].isBinary = fields[0] == "-"
            }
        }
        return files
    }

    /// Git for one answer. An agent can write the settings of the repository, so none of them may run a program.
    private struct DiffGit {
        struct Output {
            let status: Int
            let output: Data
            let isCut: Bool
            var isUsable: Bool { status == 0 || isCut }
            var text: String { String(decoding: output, as: UTF8.self) }
            /// Complete ones only.
            var records: [String] { output.split(separator: 0, omittingEmptySubsequences: false).dropLast().map { String(decoding: $0, as: UTF8.self) } }
        }
        let root: String
        let deadline: Date
        let limit: Int

        /// Ends git after `limit` bytes instead of collecting them all.
        private static let script = #"( /usr/bin/git "$@"; echo "exit $?" >&2 ) | /usr/bin/head -c "$LIMIT""#

        func run(_ arguments: [String], environment: [String: String] = [:]) async throws(Refusal) -> Output {
            var settings = AutonomyProtectedPaths.hardenedEnvironment
            // A partial clone would otherwise fetch missing objects with a program from its settings.
            settings["GIT_NO_LAZY_FETCH"] = "1"
            settings["LIMIT"] = String(limit + 1)
            settings.merge(environment) { _, new in new }
            let runner = GitRunner(executable: "/bin/sh", timeout: deadline.timeIntervalSinceNow, environment: settings, passesDirectoryFlag: false)
            let all = AutonomyProtectedPaths.hardenedArguments + ["-c", "diff.*.textconv=", "-c", "core.quotePath=false"] + arguments
            let result: GitRunner.Result
            do { result = try await runner.run(["-c", Self.script, "git"] + all, in: root) } catch { throw .unavailable }
            let status = result.errors.split(separator: "\n").last.flatMap { $0.hasPrefix("exit ") ? Int($0.dropFirst(5)) : nil } ?? -1
            return Output(status: status, output: result.output.prefix(limit), isCut: result.output.count > limit)
        }

        /// `git diff` passes changed files through the `clean` programs of the settings. The names come from the repository, and a name
        /// with `=` would break `-c`, so the replacements go through the environment.
        func filterOverrides() async throws(Refusal) -> [String: String] {
            let found = try await run(["config", "--name-only", "-z", "--get-regexp", #"^filter\."#])
            // 1: no such settings.
            guard !found.isCut, [0, 1].contains(found.status) else { throw .unavailable }
            let drivers = Set(found.records.compactMap { name in name.lastIndex(of: ".").map { String(name[..<$0]) } })
            var settings: [String: String] = [:], count = 0
            for driver in drivers {
                for (name, value) in [("clean", ""), ("process", ""), ("required", "false")] {
                    settings["GIT_CONFIG_KEY_\(count)"] = driver + "." + name
                    settings["GIT_CONFIG_VALUE_\(count)"] = value
                    count += 1
                }
            }
            settings["GIT_CONFIG_COUNT"] = String(count)
            return settings
        }
    }

    // MARK: media

    private func token(chat: String, path: String?, session: UUID, in root: String) throws -> DirectHTTPResponse {
        let place = try resolve(path, in: root)
        try Self.open(place).close()
        let expiry = Int(now().timeIntervalSince1970 + Self.linkLifetime), sid = session.uuidString.lowercased()
        guard let message = Self.message(chat: chat, path: place.path, sid: sid, exp: String(expiry)) else { throw Refusal.badRequest }
        let signature = WebPushCrypto.base64URL(Data(HMAC<SHA256>.authenticationCode(for: message, using: key)))
        let fields = [("chat", chat), ("path", place.path), ("sid", sid), ("exp", String(expiry)), ("sig", signature)]
        let link = DirectRemoteProtocol.mediaSignedPath + "?"
            + fields.map { $0 + "=" + ($1.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") }.joined(separator: "&")
        return try DirectRemoteServer.json(DirectMediaTokenResponse(url: link, expiresAt: Date(timeIntervalSince1970: Double(expiry))))
    }

    private static func message(chat: String, path: String, sid: String, exp: String) -> Data? {
        let fields = ["media", chat, path, sid, exp]
        // A field with the separator could stand for two other fields.
        return fields.contains { $0.contains("\n") } ? nil : Data(fields.joined(separator: "\n").utf8)
    }

    /// `GET /api/v1/media-signed`: an `<img>` or `<video>` cannot send the origin token, so the link itself is the proof.
    func signed(_ request: DirectHTTPRequest, query: [String: String], auth: DirectRemoteAuth, backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        guard let chat = query["chat"], let path = query["path"], let sid = query["sid"], let session = UUID(uuidString: sid),
              let exp = query["exp"], let expiry = Int(exp), let signature = query["sig"].flatMap({ WebPushCrypto.decodeBase64URL($0) }),
              let message = Self.message(chat: chat, path: path, sid: sid, exp: exp),
              HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: message, using: key),
              Double(expiry) > now().timeIntervalSince1970, await auth.isPaired(.web(session)) else { throw DirectRemoteAuthError.unauthorized }
        do {
            // The file may have become a link since the token.
            let place = try resolve(path, in: try await root(chat, backend)), file = try Self.open(place)
            defer { file.close() }
            return try Self.media(file, type: Self.mediaType(place.real), range: request.headers["Range"])
        } catch let refusal as Refusal { return DirectRemoteServer.failure(refusal.status, refusal.code) }
    }

    private static func media(_ file: OpenFile, type: String, range: String?) throws -> DirectHTTPResponse {
        var range = range
        switch DirectByteRange.parse(range, size: file.size) {
        case .full: guard file.size <= maxWholeMediaBytes else { throw Refusal.tooLarge }
        case .partial(let bytes): range = "bytes=\(bytes.lowerBound)-\(min(bytes.upperBound, bytes.lowerBound + maxRangeBytes) - 1)"
        case .unsatisfiable: break
        }
        // Scripts in SVG and HTML would run on the origin of the app.
        let isInline = inlineTypes.contains(type), isMarkup = ["image/svg+xml", "text/html"].contains(type)
        var response = try DirectByteRange.response(range: range, size: file.size, headers: [
            "Content-Type": isInline ? type : isMarkup ? "text/plain; charset=utf-8" : "application/octet-stream"
        ]) { bytes in
            let data = try file.read(bytes)
            guard data.count == bytes.count else { throw CocoaError(.fileReadUnknown) }
            return data
        }
        // Also on a 416.
        for (name, value) in [("Content-Disposition", isInline ? "inline" : "attachment"), ("X-Content-Type-Options", "nosniff"),
                              ("Content-Security-Policy", "default-src 'none'"), ("Cache-Control", "private, no-store")] {
            try response.headers.add(name, value)
        }
        return response
    }

    private static let inlineTypes: Set = ["image/png", "image/jpeg", "image/webp", "image/gif", "image/avif", "video/mp4", "video/webm", "application/pdf"]

    private static func mediaType(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "png": "image/png"
        case "jpg", "jpeg": "image/jpeg"
        case "webp": "image/webp"
        case "gif": "image/gif"
        case "avif": "image/avif"
        case "svg": "image/svg+xml"
        case "mp4", "m4v": "video/mp4"
        case "webm": "video/webm"
        case "pdf": "application/pdf"
        case "html", "htm", "xhtml": "text/html"
        default: "application/octet-stream"
        }
    }
}
