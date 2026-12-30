import AppCore
import DirectRemote
import Foundation
import SwitchboardShared
import Testing
import TestSupport

/// Files, changes and media of a chat's folder, through a real server.
@Suite struct DirectFilePreviewTests {
    private final class Box<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        var value: Value { lock.withLock { stored } }
        func update(_ change: (inout Value) -> Void) { lock.withLock { change(&stored) } }
    }

    private struct Backend: DirectRemoteBackend {
        let root: String
        func chatRoot(chat: String) -> String? { ["c", "d"].contains(chat) ? root : nil }

        func snapshot() -> DirectRemoteEnvelope? { nil }
        func changes(since: Int64) -> DirectSnapshotDelta? { nil }
        func commands() -> [RemoteCommand] { [] }
        func command(_ id: String) -> RemoteCommand? { nil }
        func submit(_ command: RemoteCommand) -> DirectCommandReceipt { .invalid }
        func messages(chat: String) -> [RemoteWebMessage]? { nil }
        func activity() -> [String: String] { [:] }
        func original(chat: String, image: String) -> URL? { nil }
        func connected(_ peer: DirectEventsPeer) {}
        func disconnected(_ peer: DirectEventsPeer) {}
        func receive(_ packet: DirectEventsPacket, from peer: DirectEventsPeer) {}
    }

    private struct Answer {
        let status: Int, body: Data, response: HTTPURLResponse
        func header(_ name: String) -> String? { response.value(forHTTPHeaderField: name) }
        func decoded<Value: Decodable>(_ type: Value.Type) throws -> Value {
            #expect(status == 200)
            return try DirectRemoteProtocol.decoder().decode(type, from: body)
        }
        /// The status and the error code.
        var refusal: String { "\(status) \((try? DirectRemoteProtocol.decoder().decode(DirectErrorResponse.self, from: body).errorCode) ?? "-")" }
    }

    private final class Rig: Sendable {
        let auth: DirectRemoteAuth, server: DirectRemoteServer, port: UInt16, folder: URL, root: URL
        let session: UUID, cookie: String, originToken: String
        let clock = Box(Date())

        init() async throws {
            let stored = Box<Data?>(nil)
            auth = DirectRemoteAuth(storage: RemoteSessionStorage(read: { _ in stored.value }, write: { data, _ in stored.update { $0 = data } }))
            folder = FileManager.default.temporaryDirectory.appending(path: "DirectFilePreviewTests-\(UUID().uuidString)")
            root = folder.appending(path: "work tree")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            server = DirectRemoteServer(auth: auth, webDist: DirectWebDist(root: URL(fileURLWithPath: "/nonexistent")),
                                        files: DirectFilePreviewHandler(closedFolders: [root.path + "/keys"], now: { [clock] in clock.value }), lifecycle: DirectRemoteLifecycle())
            port = try await server.start()
            await server.setPublicOrigin("https://127.0.0.1:\(port)")
            await server.setBackend(Backend(root: root.path))
            let web = try await auth.pairWeb(code: await auth.mintPairingCode().code, deviceName: "Mac")
            session = web.sessionId; cookie = "sb_direct_session=\(web.sessionToken)"; originToken = web.originToken
        }
        deinit { try? FileManager.default.removeItem(at: folder) }

        func write(_ path: String, _ data: Data) throws {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        func write(_ path: String, _ text: String) throws { try write(path, Data(text.utf8)) }
        func link(_ path: String, to target: String) throws {
            try FileManager.default.createSymbolicLink(atPath: root.path + "/" + path, withDestinationPath: target)
        }
        @discardableResult func git(_ arguments: String...) async throws -> String {
            let result = try await GitRunner(timeout: 30, environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"])
                .run(["-c", "user.name=T", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"] + arguments, in: root.path)
            try #require(result.succeeded, "\(arguments): \(result.errors)")
            return result.text
        }

        /// Without credentials: only what `headers` has.
        func raw(_ target: String, method: String = "GET", headers: [String: String] = [:]) async throws -> Answer {
            var request = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)\(target)")))
            request.httpMethod = method
            request.httpShouldHandleCookies = false
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            let session = URLSession(configuration: .ephemeral)
            defer { session.invalidateAndCancel() }
            let (data, response) = try await session.data(for: request)
            let http = try #require(response as? HTTPURLResponse)
            return Answer(status: http.statusCode, body: data, response: http)
        }
        func get(_ route: String, _ path: String? = nil, chat: String = "c", extra: String = "", headers: [String: String] = [:]) async throws -> Answer {
            let query = path.map { "?path=" + ($0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") } ?? ""
            return try await raw("/api/v1/chats/\(chat)/\(route)\(query)\(extra)",
                                 headers: headers.merging(["Cookie": cookie, DirectRemoteProtocol.originTokenHeader: originToken]) { new, _ in new })
        }
        func link(_ path: String) async throws -> String { try await get("media-token", path).decoded(DirectMediaTokenResponse.self).url }
    }

    // MARK: access

    @Test(.tags(.critical), arguments: ["files", "file?path=a.txt", "diff", "media-token?path=a.txt"])
    func everyRouteNeedsBothSecrets(_ route: String) async throws {
        let rig = try await Rig(), target = "/api/v1/chats/c/" + route
        try rig.write("a.txt", "a")
        #expect(try await rig.raw(target).refusal == "401 unauthorized")
        #expect(try await rig.raw(target, headers: ["Cookie": rig.cookie]).refusal == "401 unauthorized")
        #expect(try await rig.raw(target, headers: [DirectRemoteProtocol.originTokenHeader: rig.originToken]).refusal == "401 unauthorized")
        #expect(try await rig.raw(target, method: "POST", headers: ["Cookie": rig.cookie]).status == 405)
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func pathsStayInsideTheFolder() async throws {
        let rig = try await Rig()
        try Data("outside".utf8).write(to: rig.folder.appending(path: "outside.txt"))
        // A neighbour whose name starts with the name of the root.
        try FileManager.default.createDirectory(at: rig.folder.appending(path: "work tree 2"), withIntermediateDirectories: true)
        try rig.write(".git/config", "[core]")
        for name in [".env", ".env.local", "sub/.env.production", ".env.example", ".env.sample", ".env.template"] { try rig.write(name, "A=1") }
        try rig.write("keys/id", "key")
        try rig.write("src/a.txt", "a")
        try rig.link("escape", to: rig.folder.path + "/outside.txt")
        try rig.link("parent", to: "..")
        try rig.link("settings", to: ".env")
        try rig.link("repository", to: ".git")
        try rig.link("inside", to: "src/a.txt")

        let refusals = [
            "../outside.txt": "403 outside_root", "src/../../outside.txt": "403 outside_root", "../work tree 2": "403 outside_root",
            "/etc/hosts": "403 outside_root", "escape": "403 outside_root", "parent/outside.txt": "403 outside_root", "parent/missing": "403 outside_root",
            "keys/id": "403 outside_root", "KEYS/id": "403 outside_root",
            ".git/config": "403 git_dir", ".GIT/config": "403 git_dir", "repository/config": "403 git_dir", ".git/missing": "403 git_dir",
            ".env": "403 secret_file", ".ENV": "403 secret_file", ".env.local": "403 secret_file", "sub/.env.production": "403 secret_file",
            "settings": "403 secret_file", ".env.missing": "403 secret_file",
            "missing": "404 not_found", "src": "404 not_found", "": "404 not_found", "a\nb": "400 bad_request", "a\0": "400 bad_request"
        ]
        for (path, expected) in refusals {
            #expect(try await rig.get("file", path).refusal == expected, "file \(path)")
            #expect(try await rig.get("media-token", path).refusal == expected, "media-token \(path)")
        }
        for path in ["..", "parent", "keys"] { #expect(try await rig.get("files", path).refusal == "403 outside_root", "\(path)") }
        #expect(try await rig.get("files", ".git").refusal == "403 git_dir")
        #expect(try await rig.get("files", "src/a.txt").refusal == "404 not_found")
        #expect(try await rig.get("file", "src/a.txt", chat: "other").refusal == "404 not_found")
        for path in [".env.example", ".env.sample", ".env.template", "inside", "./src//a.txt"] { #expect(try await rig.get("file", path).status == 200, "\(path)") }

        let list = try await rig.get("files").decoded(DirectFileListResponse.self)
        #expect(list.path.isEmpty && !list.truncated)
        #expect(list.entries.map(\.name) == ["src", "sub", ".env.example", ".env.sample", ".env.template", "inside"])
        #expect(list.entries.last?.kind == .file && list.entries.last?.size == 1 && list.entries.first?.size == nil)
        #expect(try await rig.get("files", "src").decoded(DirectFileListResponse.self).entries.map(\.path) == ["src/a.txt"])
        #expect(try await rig.get("files", "sub").decoded(DirectFileListResponse.self).entries.isEmpty)
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func keysAndAppDataAreClosedByDefault() {
        let folders = DirectFilePreviewHandler.hostFolders, home = FileManager.default.homeDirectoryForCurrentUser.path
        for folder in [home + "/.ssh", home + "/.aws", home + "/.gnupg", Locations.root.path, ExternalSandboxLocations.root.path] { #expect(folders.contains(folder)) }
    }

    // MARK: files

    @Test func fileContents() async throws {
        let rig = try await Rig(), long = String(repeating: "a", count: 512 * 1024) + "end"
        try rig.write("a.txt", "жa")
        try rig.write("long.txt", long)
        try rig.write("nul.dat", Data([65, 0, 66]))
        try rig.write("latin.txt", Data([0x63, 0x61, 0x66, 0xE9]))
        try rig.write("empty", "")

        let first = try await rig.get("file", "a.txt"), tag = try #require(first.header("ETag"))
        #expect(try first.decoded(DirectFileContentResponse.self)
            == DirectFileContentResponse(path: "a.txt", size: 3, mediaType: "application/octet-stream", isBinary: false, truncated: false, content: "жa"))
        for known in [tag, "W/" + tag, "\"x\", " + tag, "*"] {
            let same = try await rig.get("file", "a.txt", headers: ["If-None-Match": known])
            #expect(same.status == 304 && same.body.isEmpty && same.header("ETag") == tag, "\(known)")
        }
        try rig.write("a.txt", "жb")
        let changed = try await rig.get("file", "a.txt", headers: ["If-None-Match": tag])
        #expect(changed.status == 200 && changed.header("ETag") != tag)

        let cut = try await rig.get("file", "long.txt").decoded(DirectFileContentResponse.self)
        #expect(cut.truncated && cut.size == long.utf8.count && cut.content?.utf8.count == 512 * 1024)
        #expect(try await rig.get("file", "long.txt", extra: "&maxBytes=600000").decoded(DirectFileContentResponse.self).content == long)
        // The limit falls inside the first character.
        let half = try await rig.get("file", "a.txt", extra: "&maxBytes=1").decoded(DirectFileContentResponse.self)
        #expect(half.content?.isEmpty == true && half.truncated && !half.isBinary)
        for name in ["nul.dat", "latin.txt"] {
            let file = try await rig.get("file", name).decoded(DirectFileContentResponse.self)
            #expect(file.isBinary && file.content == nil, "\(name)")
        }
        #expect(try await rig.get("file", "empty").decoded(DirectFileContentResponse.self).content?.isEmpty == true)
        for limit in ["0", "-1", "x"] { #expect(try await rig.get("file", "a.txt", extra: "&maxBytes=\(limit)").refusal == "400 bad_request") }
        await rig.server.stop()
    }

    // MARK: changes

    @Test(.tags(.critical)) func changesLeaveOutSecretsAndRunNoPrograms() async throws {
        let rig = try await Rig()
        #expect(try await rig.get("diff").refusal == "404 not_found")
        try await rig.git("init", "-q")
        try rig.write("a.txt", "old\n")
        try rig.write("gone", "gone\n")
        try rig.write(".env", "TOKEN=old-secret\n")
        try rig.write(".env.example", "TOKEN=\n")
        try rig.write("image.bin", Data([0, 1]))
        try rig.write(".gitattributes", "a.txt filter=a=b diff=show\n")
        try await rig.git("add", "-A", "-f")

        // Before the first commit everything is new.
        let unborn = try await rig.get("diff").decoded(DirectDiffResponse.self)
        #expect(unborn.files.allSatisfy { $0.status == .added } && unborn.patch.contains("+old") && !unborn.patch.contains("secret"))
        try await rig.git("commit", "-qm", "base")
        #expect(try await rig.get("diff").decoded(DirectDiffResponse.self) == DirectDiffResponse(files: [], patch: "", truncated: false))

        let marker = rig.folder.path + "/ran", program = "touch '\(marker)'; cat"
        for name in ["filter.a=b.clean", "filter.a=b.process", "diff.show.textconv", "diff.show.command", "diff.external", "core.fsmonitor"] {
            try await rig.git("config", name, program)
        }
        try await rig.git("config", "filter.a=b.required", "true")
        try rig.write("a.txt", "new line\n")
        try rig.write(".env", "TOKEN=new-secret\n")
        try rig.write(".env.example", "TOKEN=x\n")
        try rig.write("image.bin", Data([0, 2]))
        try rig.write("untracked.txt", "u\n")
        try rig.write(".env.local", "TOKEN=local-secret\n")
        // The deleted file is now a folder with a secret file, which its path would also match.
        try FileManager.default.removeItem(at: rig.root.appending(path: "gone"))
        try rig.write("gone/.env", "TOKEN=nested-secret\n")
        try await rig.git("-c", "core.fsmonitor=false", "add", "-f", "gone/.env")
        try? FileManager.default.removeItem(atPath: marker)

        let diff = try await rig.get("diff").decoded(DirectDiffResponse.self)
        let files = Dictionary(uniqueKeysWithValues: diff.files.map { ($0.path, $0) })
        #expect(files["a.txt"] == DirectDiffFileSummary(path: "a.txt", status: .modified, added: 1, removed: 1))
        #expect(files["image.bin"]?.isBinary == true)
        #expect(files["gone"]?.status == .deleted)
        #expect(files["untracked.txt"]?.status == .untracked)
        for (path, status) in [(".env", DirectDiffFileStatus.modified), ("gone/.env", .added), (".env.local", .untracked)] {
            #expect(files[path] == DirectDiffFileSummary(path: path, status: status, omitted: "secret_file"), "\(path)")
        }
        #expect(diff.patch.contains("--- a/a.txt\n+++ b/a.txt\n") && diff.patch.contains("-old\n+new line\n") && diff.patch.contains("+TOKEN=x"))
        #expect(!diff.patch.contains("secret") && !diff.truncated)
        #expect(!FileManager.default.fileExists(atPath: marker), "A program from the repository's settings ran")

        try rig.write("a.txt", String(repeating: "long line\n", count: 200_000))
        let cut = try await rig.get("diff").decoded(DirectDiffResponse.self)
        #expect(cut.truncated && cut.patch.utf8.count <= 1024 * 1024 && cut.patch.hasSuffix("\n"))

        // The settings show a folder outside the chat as the working tree.
        try await rig.git("config", "core.worktree", rig.folder.path + "/other")
        try FileManager.default.createDirectory(at: rig.folder.appending(path: "other"), withIntermediateDirectories: true)
        #expect(try await rig.get("diff").status != 200)
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func aSecretAfterTheListLimitStaysOutOfThePatch() async throws {
        let rig = try await Rig()
        try await rig.git("init", "-q")
        try rig.write("gone", "gone\n")
        try await rig.git("add", "-A")
        try await rig.git("commit", "-qm", "base")
        try FileManager.default.removeItem(at: rig.root.appending(path: "gone"))
        // Git sorts these between `gone` and `gone/.env`.
        for index in 0..<1000 { try rig.write("gone-\(index)", "x\n") }
        try rig.write("gone/.env", "TOKEN=nested-secret\n")
        try await rig.git("add", "-A", "-f")
        let diff = try await rig.get("diff").decoded(DirectDiffResponse.self)
        #expect(diff.files.count == 1000 && diff.truncated && diff.files.first?.path == "gone" && !diff.files.contains { $0.path == "gone/.env" })
        #expect(diff.patch.contains("b/gone-0\n") && !diff.patch.contains("secret"))
        await rig.server.stop()
    }

    // MARK: media

    @Test(.tags(.critical)) func signedLinksAreBoundToOneFileAndSession() async throws {
        let rig = try await Rig()
        try rig.write("a b.png", "image")
        try rig.write("b.png", "other")
        try rig.write(".env", "A=1")
        let token = try await rig.get("media-token", "a b.png").decoded(DirectMediaTokenResponse.self), link = token.url
        #expect(link.hasPrefix(DirectRemoteProtocol.mediaSignedPath + "?"))
        #expect(abs(token.expiresAt.timeIntervalSince(rig.clock.value) - 60) <= 1)
        #expect(try await rig.raw(link).body == Data("image".utf8))
        #expect(try await rig.raw(link, method: "POST").status == 405)

        func changed(_ name: String, _ value: String) throws -> String {
            var parts = try #require(URLComponents(string: link))
            parts.queryItems = parts.queryItems?.map { $0.name == name ? URLQueryItem(name: name, value: value) : $0 }
            return try #require(parts.string)
        }
        for (name, value) in [("path", "b.png"), ("path", ".env"), ("chat", "d"), ("sid", UUID().uuidString.lowercased()), ("exp", "99999999999"), ("sig", "AAAA"), ("sig", "")] {
            #expect(try await rig.raw(try changed(name, value)).refusal == "401 unauthorized", "\(name)")
        }
        #expect(try await rig.raw(DirectRemoteProtocol.mediaSignedPath).refusal == "401 unauthorized")

        // The file changes into a link after the token.
        let file = rig.root.appending(path: "a b.png")
        try Data("outside".utf8).write(to: rig.folder.appending(path: "outside.png"))
        for (target, expected) in [("../outside.png", "403 outside_root"), (".env", "403 secret_file")] {
            try FileManager.default.removeItem(at: file)
            try rig.link("a b.png", to: target)
            #expect(try await rig.raw(link).refusal == expected)
        }
        try FileManager.default.removeItem(at: file)
        #expect(try await rig.raw(link).refusal == "404 not_found")
        try rig.write("a b.png", "image")
        #expect(try await rig.raw(link).status == 200)

        rig.clock.update { $0 += 61 }
        #expect(try await rig.raw(link).refusal == "401 unauthorized")
        let fresh = try await rig.link("a b.png")
        #expect(try await rig.raw(fresh).status == 200)
        try await rig.auth.revokeSession(rig.session)
        #expect(try await rig.raw(fresh).refusal == "401 unauthorized")
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func onlySafeTypesOpenInline() async throws {
        let rig = try await Rig()
        let inline = ["png": "image/png", "jpg": "image/jpeg", "JPEG": "image/jpeg", "webp": "image/webp", "gif": "image/gif", "avif": "image/avif",
                      "mp4": "video/mp4", "webm": "video/webm", "pdf": "application/pdf"]
        let attached = ["svg": "text/plain; charset=utf-8", "html": "text/plain; charset=utf-8", "htm": "text/plain; charset=utf-8",
                        "js": "application/octet-stream", "xml": "application/octet-stream", "bin": "application/octet-stream"]
        for (types, disposition) in [(inline, "inline"), (attached, "attachment")] {
            for (suffix, type) in types {
                try rig.write("file." + suffix, "<svg onload=alert(1)>")
                let answer = try await rig.raw(try await rig.link("file." + suffix))
                #expect(answer.status == 200 && answer.header("Content-Type") == type && answer.header("Content-Disposition") == disposition, "\(suffix)")
                Self.expectSafeHeaders(answer)
            }
        }
        // The name of the target counts, not the name of the link.
        try rig.link("picture.png", to: "file.html")
        #expect(try await rig.raw(try await rig.link("picture.png")).header("Content-Disposition") == "attachment")
        await rig.server.stop()
    }

    private static func expectSafeHeaders(_ answer: Answer) {
        #expect(answer.header("X-Content-Type-Options") == "nosniff")
        #expect(answer.header("Content-Security-Policy") == "default-src 'none'")
        #expect(answer.header("Cache-Control") == "private, no-store")
    }

    @Test func videosArriveInRanges() async throws {
        let rig = try await Rig(), size = 9 * 1024 * 1024, bytes = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try rig.write("a.mp4", bytes)
        let link = try await rig.link("a.mp4")
        let full = try await rig.raw(link)
        #expect(full.status == 200 && full.body == bytes && full.header("Accept-Ranges") == "bytes")

        let part = try await rig.raw(link, headers: ["Range": "bytes=10-19"])
        #expect(part.status == 206 && part.body == bytes[10..<20] && part.header("Content-Range") == "bytes 10-19/\(size)" && part.header("Content-Type") == "video/mp4")
        Self.expectSafeHeaders(part)
        // A long range is shortened; the player asks for the rest.
        let limit = 8 * 1024 * 1024, start = try await rig.raw(link, headers: ["Range": "bytes=0-"])
        #expect(start.status == 206 && start.body == bytes.prefix(limit) && start.header("Content-Range") == "bytes 0-\(limit - 1)/\(size)")
        let past = try await rig.raw(link, headers: ["Range": "bytes=\(size)-"])
        #expect(past.status == 416 && past.header("Content-Range") == "bytes */\(size)")
        Self.expectSafeHeaders(past)

        // Too large for one answer, but ranges work. The file is sparse.
        let large = try FileHandle(forWritingTo: rig.root.appending(path: "a.mp4"))
        try large.truncate(atOffset: 65 * 1024 * 1024)
        try large.close()
        #expect(try await rig.raw(link).refusal == "413 too_large")
        #expect(try await rig.raw(link, headers: ["Range": "bytes=0-1"]).body == bytes.prefix(2))
        await rig.server.stop()
    }
}
