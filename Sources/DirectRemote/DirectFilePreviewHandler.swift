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
        case htmlToken = "html-token"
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
    /// A page loads its images and scripts after it opens, and the reader may reload it.
    static let htmlLinkLifetime: TimeInterval = 300
    /// The player asks for more of the video while the reader watches and seeks.
    static let videoGuideLinkLifetime: TimeInterval = 300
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
    /// A new key for each launch: links live for minutes.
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
            case .htmlToken: return try htmlToken(chat: chat, path: query["path"], session: session, in: root)
            }
        } catch let refusal as Refusal { return DirectRemoteServer.failure(refusal.status, refusal.code) }
    }

    // MARK: paths

    private struct Place {
        /// Without links.
        let real: String
        /// What the client asked for, relative to the root also when the client sent an absolute path.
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
    /// For a path inside `folder`; empty for the folder itself.
    private static func relative(_ path: String, to folder: String) -> String { String(path.dropFirst(folder.count).drop { $0 == "/" }) }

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

    /// Checks the path as written and again after links are resolved. An absolute path or one from `~/` must lead into the root too.
    private func resolve(_ path: String?, in root: String) throws(Refusal) -> Place {
        var path = path ?? ""
        if path.hasPrefix("~/") { path = FileManager.default.homeDirectoryForCurrentUser.path + path.dropFirst() }
        guard !DirectRemoteProtocol.hasControlCharacters(path) else { throw .badRequest }
        let parts = path.split(separator: "/").filter { $0 != "." }
        guard !parts.contains("..") else { throw .outsideRoot }
        let joined = parts.joined(separator: "/"), full: String
        /// Nil for an absolute path that enters the root through a link from outside.
        let relative: String?
        if path.hasPrefix("/") {
            full = "/" + joined
            // The root may be written through links, such as `/tmp` for `/private/tmp`.
            relative = (0...parts.count).first { Self.real("/" + parts.prefix($0).joined(separator: "/")) == root }
                .map { parts.dropFirst($0).joined(separator: "/") }
        } else {
            full = joined.isEmpty ? root : root + "/" + joined
            relative = joined
        }
        if let refusal = relative.flatMap(Self.nameRefusal) { throw refusal }
        // For a missing file the closest folder that exists decides: the answer must not tell which files exist outside the root.
        var existing = full
        while Self.real(existing) == nil, existing != "/" { existing = (existing as NSString).deletingLastPathComponent }
        guard let place = Self.real(existing) else { throw .notFound }
        if let refusal = refusal(real: place, in: root) { throw refusal }
        guard existing == full else { throw .notFound }
        return Place(real: place, path: relative ?? Self.relative(place, to: root))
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
            return try Self.media(file, path: place.real, range: request.headers["Range"])
        } catch let refusal as Refusal { return DirectRemoteServer.failure(refusal.status, refusal.code) }
    }

    private static func media(_ file: OpenFile, path: String, range: String?) throws -> DirectHTTPResponse {
        // Scripts in SVG and HTML would run on the origin of the app; only `signedHTML` shows them as pages, in a sandbox.
        let type = mediaType(path), isInline = inlineTypes.contains(type), isMarkup = ["image/svg+xml", "text/html"].contains(type)
        return try answer(file, range: range, type: isInline ? type : isMarkup ? "text/plain; charset=utf-8" : "application/octet-stream",
                          disposition: isInline ? "inline" : attachment((path as NSString).lastPathComponent), policy: "default-src 'none'")
    }

    // MARK: video guides

    /// A video guide lies in the data folder of the app, which is closed for `resolve`. Here the ID can name one plain `.mp4` of one folder only.
    private static func videoGuide(_ id: String, _ backend: (any DirectRemoteBackend)?) async throws(Refusal) -> OpenFile {
        guard let name = AssistantVideoGuidePolicy.fileName(id: id) else { throw .badRequest }
        guard let backend else { throw .unavailable }
        guard let folder = await backend.assistantVideoGuidesRoot() as NSString?, let parent = real(folder.deletingLastPathComponent) else { throw .notFound }
        // Only the links above the folder are resolved: `open` refuses one in its place.
        let path = parent + "/" + folder.lastPathComponent + "/" + name, file = try open(Place(real: path, path: name))
        guard file.size <= AssistantVideoGuidePolicy.maximumBytes else { file.close(); throw .tooLarge }
        return file
    }

    /// Another first field and number of fields than `message`, whose links have the same key.
    private static func videoGuideMessage(id: String, sid: String, exp: String) -> Data { Data(["assistant-video", id, sid, exp].joined(separator: "\n").utf8) }

    /// For a client whose session is already verified.
    func videoGuideToken(id: String, session: UUID, backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        do { try await Self.videoGuide(id, backend).close() } catch let refusal as Refusal { return DirectRemoteServer.failure(refusal.status, refusal.code) }
        let expiry = Int(now().timeIntervalSince1970 + Self.videoGuideLinkLifetime), sid = session.uuidString.lowercased()
        let signature = WebPushCrypto.base64URL(Data(HMAC<SHA256>.authenticationCode(for: Self.videoGuideMessage(id: id, sid: sid, exp: String(expiry)), using: key)))
        // Every field is safe in a query as it is.
        return try DirectRemoteServer.json(DirectMediaTokenResponse(url: "\(DirectRemoteProtocol.assistantVideoSignedPath)?id=\(id)&sid=\(sid)&exp=\(expiry)&sig=\(signature)",
                                                                    expiresAt: Date(timeIntervalSince1970: Double(expiry))))
    }

    /// `GET /api/v1/assistant/video-signed`, like `signed`.
    func signedVideoGuide(_ request: DirectHTTPRequest, query: [String: String], auth: DirectRemoteAuth, backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        guard let id = query["id"], AssistantVideoGuidePolicy.fileName(id: id) != nil, let sid = query["sid"], let session = UUID(uuidString: sid),
              let exp = query["exp"], let expiry = Int(exp), let signature = query["sig"].flatMap({ WebPushCrypto.decodeBase64URL($0) }),
              HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: Self.videoGuideMessage(id: id, sid: sid, exp: exp), using: key),
              Double(expiry) > now().timeIntervalSince1970, await auth.isPaired(.web(session)) else { throw DirectRemoteAuthError.unauthorized }
        do {
            let file = try await Self.videoGuide(id, backend)
            defer { file.close() }
            return try Self.answer(file, range: request.headers["Range"], type: "video/mp4", disposition: "inline", policy: "default-src 'none'")
        } catch let refusal as Refusal { return DirectRemoteServer.failure(refusal.status, refusal.code) }
    }

    /// RFC 6266: an ASCII name for old clients and the exact one in UTF-8.
    private static func attachment(_ name: String) -> String {
        // Names on disk often have accents as separate characters, which other systems show badly.
        let name = name.precomposedStringWithCanonicalMapping
        var plain = ""
        for scalar in name.unicodeScalars where scalar.value >= 0x20 && scalar.value != 0x7F && !"\"\\/".unicodeScalars.contains(scalar) {
            plain.unicodeScalars.append(scalar.isASCII ? scalar : "_")
        }
        return "attachment; filename=\"\(plain.isEmpty ? "download" : plain)\"; filename*=UTF-8''\(percentEncoded(name))"
    }

    /// All but the unreserved characters of RFC 3986, which are safe in RFC 5987 too.
    private static func percentEncoded(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? ""
    }

    private static func answer(_ file: OpenFile, range: String?, type: String, disposition: String, policy: String) throws -> DirectHTTPResponse {
        var range = range
        switch DirectByteRange.parse(range, size: file.size) {
        case .full: guard file.size <= maxWholeMediaBytes else { throw Refusal.tooLarge }
        case .partial(let bytes): range = "bytes=\(bytes.lowerBound)-\(min(bytes.upperBound, bytes.lowerBound + maxRangeBytes) - 1)"
        case .unsatisfiable: break
        }
        var response = try DirectByteRange.response(range: range, size: file.size, headers: ["Content-Type": type]) { bytes in
            let data = try file.read(bytes)
            guard data.count == bytes.count else { throw CocoaError(.fileReadUnknown) }
            return data
        }
        // Also on a 416.
        for (name, value) in [("Content-Disposition", disposition), ("X-Content-Type-Options", "nosniff"),
                              ("Content-Security-Policy", policy), ("Cache-Control", "private, no-store")] {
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

    // MARK: HTML pages

    /// The link opens the page and every readable file of its folder, so the page finds its CSS, scripts and images by relative paths.
    private func htmlToken(chat: String, path: String?, session: UUID, in root: String) throws -> DirectHTTPResponse {
        let place = try resolve(path, in: root)
        try Self.open(place).close()
        guard Self.pageType(place.real) == Self.htmlType else { throw Refusal.badRequest }
        // The folder of the file itself: a link to a page in another folder would not find its neighbours.
        let real = place.real as NSString, name = real.lastPathComponent, folder = Self.relative(real.deletingLastPathComponent, to: root)
        let expiry = Int(now().timeIntervalSince1970 + Self.htmlLinkLifetime)
        let fields = ["html", chat, folder, session.uuidString.lowercased(), String(expiry)]
        // A field with the separator could stand for two other fields.
        guard !(fields + [name]).contains(where: DirectRemoteProtocol.hasControlCharacters) else { throw Refusal.badRequest }
        let payload = Data(fields.joined(separator: "\n").utf8)
        let token = WebPushCrypto.base64URL(payload) + "." + WebPushCrypto.base64URL(Data(HMAC<SHA256>.authenticationCode(for: payload, using: key)))
        return try DirectRemoteServer.json(DirectMediaTokenResponse(url: "\(DirectRemoteProtocol.htmlSignedPath)/\(token)/\(Self.percentEncoded(name))",
                                                                    expiresAt: Date(timeIntervalSince1970: Double(expiry))))
    }

    /// `GET /api/v1/html-signed/<token>/<file>`. A page of the project is not trusted: the sandbox without `allow-same-origin` gives it an
    /// origin of its own, away from the cookie, storage and API of the app. `'self'` would match nothing there.
    func signedHTML(_ request: DirectHTTPRequest, auth: DirectRemoteAuth, backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        let parts = request.path.dropFirst(DirectRemoteProtocol.htmlSignedPath.count + 1).split(separator: "/", omittingEmptySubsequences: false)
        let token = parts[0].split(separator: ".", omittingEmptySubsequences: false).map { WebPushCrypto.decodeBase64URL(String($0)) }
        guard token.count == 2, let payload = token[0], let signature = token[1],
              HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: payload, using: key) else { throw DirectRemoteAuthError.unauthorized }
        let fields = String(decoding: payload, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        // The key also signs media links.
        guard fields.count == 5, fields[0] == "html", let session = UUID(uuidString: fields[3]), let expiry = Int(fields[4]),
              Double(expiry) > now().timeIntervalSince1970, await auth.isPaired(.web(session)) else { throw DirectRemoteAuthError.unauthorized }
        do {
            let path = try Self.decoded(parts.dropFirst())
            // `./` keeps a folder with the name `~` a relative path.
            let folder = try resolve("./" + fields[2], in: try await root(fields[1], backend))
            // The folder of the page is the root here, so links to the rest of the project are refused too.
            let place = try resolve("./" + path, in: folder.real), file = try Self.open(place)
            defer { file.close() }
            let type = Self.pageType(place.real), policy: String
            switch type {
            case Self.htmlType: policy = "sandbox allow-scripts allow-forms allow-popups; connect-src 'none'"
            case "image/svg+xml": policy = "sandbox"
            default: policy = "default-src 'none'"
            }
            var response = try Self.answer(file, range: request.headers["Range"], type: type, disposition: "inline", policy: policy)
            // The address has the token.
            try response.headers.add("Referrer-Policy", "no-referrer")
            return response
        } catch let refusal as Refusal { return DirectRemoteServer.failure(refusal.status, refusal.code) }
    }

    private static func decoded(_ parts: ArraySlice<Substring>) throws(Refusal) -> String {
        var names: [String] = []
        for part in parts {
            // An encoded slash would hide a part of the path.
            guard let name = String(part).removingPercentEncoding, !name.isEmpty, !name.utf8.contains(UInt8(ascii: "/")),
                  !DirectRemoteProtocol.hasControlCharacters(name) else { throw .badRequest }
            guard name != ".." else { throw .outsideRoot }
            names.append(name)
        }
        guard !names.isEmpty else { throw .badRequest }
        return names.joined(separator: "/")
    }

    private static let htmlType = "text/html; charset=utf-8"

    private static func pageType(_ path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "html", "htm": htmlType
        // `mediaType` calls it HTML, which must not leave here without the sandbox.
        case "xhtml": "application/octet-stream"
        case "css": "text/css; charset=utf-8"
        case "js", "mjs": "text/javascript; charset=utf-8"
        case "json": "application/json; charset=utf-8"
        case "woff2": "font/woff2"
        case "woff": "font/woff"
        case "ttf": "font/ttf"
        case "otf": "font/otf"
        case "ico": "image/x-icon"
        default: mediaType(path)
        }
    }
}
