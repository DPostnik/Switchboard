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
        /// Beside the folder of the chat, like the data folder of the app.
        let videos: String
        func assistantVideoGuidesRoot() -> String? { videos }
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
        let auth: DirectRemoteAuth, server: DirectRemoteServer, port: UInt16, folder: URL, root: URL, videos: URL
        let session: UUID, cookie: String, originToken: String
        let clock = Box(Date())

        init() async throws {
            let stored = Box<Data?>(nil)
            auth = DirectRemoteAuth(storage: RemoteSessionStorage(read: { _ in stored.value }, write: { data, _ in stored.update { $0 = data } }))
            folder = FileManager.default.temporaryDirectory.appending(path: "DirectFilePreviewTests-\(UUID().uuidString)")
            root = folder.appending(path: "work tree")
            videos = folder.appending(path: "assistant-video-guides")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            server = DirectRemoteServer(auth: auth, webDist: DirectWebDist(root: URL(fileURLWithPath: "/nonexistent")),
                                        files: DirectFilePreviewHandler(closedFolders: [root.path + "/keys"], now: { [clock] in clock.value }), lifecycle: DirectRemoteLifecycle())
            port = try await server.start()
            await server.setPublicOrigin("https://127.0.0.1:\(port)")
            await server.setBackend(Backend(root: root.path, videos: videos.path))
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

    // MARK: video guides

    @Test(.tags(.critical)) func videoGuidesPlayOnlyThroughALinkOfThePairedSession() async throws {
        let rig = try await Rig(), id = UUID().uuidString.lowercased(), other = UUID().uuidString.lowercased(), bytes = Data((0..<1000).map { UInt8($0 % 251) })
        try FileManager.default.createDirectory(at: rig.videos, withIntermediateDirectories: true)
        for name in [id, other] { try bytes.write(to: rig.videos.appending(path: name + ".mp4")) }
        let target = "\(DirectRemoteProtocol.assistantVideoGuidesPath)/\(id)/token", secrets = ["Cookie": rig.cookie, DirectRemoteProtocol.originTokenHeader: rig.originToken]
        #expect(try await rig.raw(target).refusal == "401 unauthorized")
        #expect(try await rig.raw(target, headers: ["Cookie": rig.cookie]).refusal == "401 unauthorized")
        #expect(try await rig.raw(target, method: "POST", headers: secrets).status == 405)

        let token = try await rig.raw(target, headers: secrets).decoded(DirectMediaTokenResponse.self), link = token.url
        #expect(link.hasPrefix("/api/v1/assistant/video-signed?id=\(id)&sid=") && abs(token.expiresAt.timeIntervalSince(rig.clock.value) - 300) <= 1)
        let full = try await rig.raw(link)
        #expect(full.status == 200 && full.body == bytes && full.header("Content-Type") == "video/mp4" && full.header("Content-Disposition") == "inline")
        Self.expectSafeHeaders(full)
        let part = try await rig.raw(link, headers: ["Range": "bytes=10-19"])
        #expect(part.status == 206 && part.body == bytes[10..<20] && part.header("Content-Range") == "bytes 10-19/1000")
        #expect(try await rig.raw(link, method: "POST").status == 405)

        func changed(_ name: String, _ value: String) throws -> String {
            var parts = try #require(URLComponents(string: link))
            parts.queryItems = parts.queryItems?.map { $0.name == name ? URLQueryItem(name: name, value: value) : $0 }
            return try #require(parts.string)
        }
        for (name, value) in [("id", other), ("id", "../" + id), ("sid", UUID().uuidString.lowercased()), ("exp", "99999999999"), ("sig", "AAAA"), ("sig", "")] {
            #expect(try await rig.raw(try changed(name, value)).refusal == "401 unauthorized", "\(name)")
        }
        // The signature of one route is no proof for the other.
        #expect(try await rig.raw(link.replacing(DirectRemoteProtocol.assistantVideoSignedPath, with: DirectRemoteProtocol.mediaSignedPath)).refusal == "401 unauthorized")
        rig.clock.update { $0 += 301 }
        #expect(try await rig.raw(link).refusal == "401 unauthorized")
        let fresh = try await rig.raw(target, headers: secrets).decoded(DirectMediaTokenResponse.self).url
        #expect(try await rig.raw(fresh).status == 200)
        try await rig.auth.revokeSession(rig.session)
        #expect(try await rig.raw(fresh).refusal == "401 unauthorized")
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func videoGuidesNeverLeaveTheirFolder() async throws {
        let rig = try await Rig(), files = FileManager.default, secrets = ["Cookie": rig.cookie, DirectRemoteProtocol.originTokenHeader: rig.originToken]
        func token(_ id: String) async throws -> Answer { try await rig.raw("\(DirectRemoteProtocol.assistantVideoGuidesPath)/\(id)/token", headers: secrets) }
        #expect(try await token("a").refusal == "404 not_found")
        try files.createDirectory(at: rig.videos, withIntermediateDirectories: true)
        try Data("outside".utf8).write(to: rig.folder.appending(path: "outside.mp4"))
        try Data("{}".utf8).write(to: rig.videos.appending(path: "manifest.json"))
        try Data("video".utf8).write(to: rig.videos.appending(path: "a.mp4"))
        for id in ["..%2Foutside", "%2E%2E%2Foutside", "a.mp4", "manifest.json", "A", "a%0Ab", "a%00", "-a", String(repeating: "a", count: 65)] {
            #expect(try await token(id).refusal == "400 bad_request", "\(id)")
        }
        #expect(try await token("missing").refusal == "404 not_found")
        try files.createSymbolicLink(atPath: rig.videos.path + "/link.mp4", withDestinationPath: "../outside.mp4")
        try files.createDirectory(at: rig.videos.appending(path: "folder.mp4"), withIntermediateDirectories: true)
        for id in ["link", "folder"] { #expect(try await token(id).refusal == "404 not_found", "\(id)") }

        // The file changes after the token: into a link, and into one that is too large. The large one is sparse.
        let link = try await token("a").decoded(DirectMediaTokenResponse.self).url, video = rig.videos.appending(path: "a.mp4")
        #expect(try await rig.raw(link).body == Data("video".utf8))
        let large = try FileHandle(forWritingTo: video)
        try large.truncate(atOffset: UInt64(AssistantVideoGuidePolicy.maximumBytes))
        #expect(try await rig.raw(link, headers: ["Range": "bytes=0-4"]).body == Data("video".utf8))
        try large.truncate(atOffset: UInt64(AssistantVideoGuidePolicy.maximumBytes) + 1)
        try large.close()
        #expect(try await rig.raw(link, headers: ["Range": "bytes=0-4"]).refusal == "413 too_large")
        #expect(try await token("a").refusal == "413 too_large")
        try files.removeItem(at: video)
        try files.createSymbolicLink(atPath: video.path, withDestinationPath: "../outside.mp4")
        #expect(try await rig.raw(link).refusal == "404 not_found")

        // A link in the place of the folder itself.
        try files.removeItem(at: rig.videos)
        try files.createDirectory(at: rig.folder.appending(path: "elsewhere"), withIntermediateDirectories: true)
        try Data("other".utf8).write(to: rig.folder.appending(path: "elsewhere/a.mp4"))
        try files.createSymbolicLink(atPath: rig.videos.path, withDestinationPath: "elsewhere")
        #expect(try await rig.raw(link).refusal == "404 not_found")
        await rig.server.stop()
    }

    /// The snapshot goes to Supabase too: it may name the video and nothing more.
    @Test(.tags(.critical)) func theSnapshotCarriesNoMediaOfAVideoGuide() throws {
        var item = AssistantBriefingShippedItem(episodeKey: "e", sourceKind: .batchPool, projectID: "p", projectName: "P", title: "T", timestamp: Date())
        func fields(_ item: AssistantBriefingShippedItem) throws -> [String: Any] {
            try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(RemoteAssistantBriefingShippedItem(item) { _ in "now" })) as? [String: Any])
        }
        let plain = Set(try fields(item).keys)
        #expect(plain.isDisjoint(with: ["recapBullets", "hasVideoGuide", "videoGuideID"]))
        let id = UUID().uuidString.lowercased()
        item.recapBullets = AssistantFeatureRecap.bullets(changelog: "- See /Users/me/demo.mp4 and data:video/mp4;base64,AAAA", title: "T"); item.hasVideoGuide = true; item.videoGuideID = id
        let sent = try fields(item)
        #expect(Set(sent.keys).subtracting(plain) == ["recapBullets", "hasVideoGuide", "videoGuideID"])
        #expect(sent["videoGuideID"] as? String == id && sent["hasVideoGuide"] as? Bool == true)
        let text = String(decoding: try JSONSerialization.data(withJSONObject: sent, options: .withoutEscapingSlashes), as: UTF8.self)
        for forbidden in ["http", "supabase", "base64", "data:", ".mp4", "/Users/", "/api/", "assistant-video-guides"] { #expect(!text.lowercased().contains(forbidden.lowercased()), "\(forbidden)") }
        // An answer of an older build has none of the fields.
        var old = sent; for name in ["recapBullets", "hasVideoGuide", "videoGuideID"] { old[name] = nil }
        let decoded = try JSONDecoder().decode(RemoteAssistantBriefingShippedItem.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(decoded.recapBullets == nil && decoded.hasVideoGuide == nil && decoded.videoGuideID == nil)
    }

    // MARK: access

    @Test(.tags(.critical), arguments: ["files", "file?path=a.txt", "diff", "media-token?path=a.txt", "html-token?path=a.html"])
    func everyRouteNeedsBothSecrets(_ route: String) async throws {
        let rig = try await Rig(), target = "/api/v1/chats/c/" + route
        try rig.write("a.txt", "a")
        try rig.write("a.html", "a")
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
            #expect(try await rig.get("html-token", path).refusal == expected, "html-token \(path)")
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

    @Test(.tags(.critical)) func absolutePathsMustLeadIntoTheFolder() async throws {
        let rig = try await Rig(), root = rig.root.path, outside = rig.folder.path
        try Data("outside".utf8).write(to: rig.folder.appending(path: "outside.txt"))
        try FileManager.default.createDirectory(at: rig.folder.appending(path: "work tree 2"), withIntermediateDirectories: true)
        for name in ["src/a.txt", ".env", ".git/config", "keys/id"] { try rig.write(name, "a") }
        try rig.link("escape", to: outside + "/outside.txt")
        try rig.link(".env.local", to: "src/a.txt")
        // Links from outside: to the root and to a file in it.
        try FileManager.default.createSymbolicLink(atPath: outside + "/alias", withDestinationPath: root)
        try FileManager.default.createSymbolicLink(atPath: outside + "/direct", withDestinationPath: root + "/src/a.txt")

        for path in [root + "/src/a.txt", root + "/./src//a.txt", outside + "/alias/src/a.txt", outside + "/direct"] {
            #expect(try await rig.get("file", path).decoded(DirectFileContentResponse.self).path == "src/a.txt", "\(path)")
            #expect(try await rig.raw(try await rig.link(path)).body == Data("a".utf8), "\(path)")
        }
        #expect(try await rig.get("files", root).decoded(DirectFileListResponse.self).path.isEmpty)
        #expect(try await rig.get("files", root + "/src/").decoded(DirectFileListResponse.self).entries.map(\.path) == ["src/a.txt"])

        let refusals = [
            outside + "/outside.txt": "403 outside_root", outside + "/missing": "403 outside_root", outside + "/work tree 2": "403 outside_root",
            outside + "/work tree 2/missing": "403 outside_root", outside: "403 outside_root", "/": "403 outside_root", "/missing/a": "403 outside_root",
            root + "/../outside.txt": "403 outside_root", root + "/src/../src/a.txt": "403 outside_root", root + "/escape": "403 outside_root",
            root + "/keys/id": "403 outside_root", "~/": "403 outside_root", "~/.ssh/id": "403 outside_root", "~/missing": "403 outside_root",
            root + "/.git/config": "403 git_dir", outside + "/alias/.git/missing": "403 git_dir",
            root + "/.env": "403 secret_file", root + "/.env.local": "403 secret_file", root + "/.env.missing": "403 secret_file",
            root + "/missing": "404 not_found", root + "/src/missing/b": "404 not_found", root + "/a\nb": "400 bad_request"
        ]
        for (path, expected) in refusals {
            for route in ["file", "media-token", "html-token"] { #expect(try await rig.get(route, path).refusal == expected, "\(route) \(path)") }
        }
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
        for (types, isInline) in [(inline, true), (attached, false)] {
            for (suffix, type) in types {
                let disposition = isInline ? "inline" : "attachment; filename=\"file.\(suffix)\"; filename*=UTF-8''file.\(suffix)"
                try rig.write("file." + suffix, "<svg onload=alert(1)>")
                let answer = try await rig.raw(try await rig.link("file." + suffix))
                #expect(answer.status == 200 && answer.header("Content-Type") == type && answer.header("Content-Disposition") == disposition, "\(suffix)")
                Self.expectSafeHeaders(answer)
            }
        }
        // The name of the target counts, not the name of the link.
        try rig.link("picture.png", to: "file.html")
        #expect(try await rig.raw(try await rig.link("picture.png")).header("Content-Disposition")
            == "attachment; filename=\"file.html\"; filename*=UTF-8''file.html")
        await rig.server.stop()
    }

    @Test func downloadsKeepTheirName() async throws {
        let rig = try await Rig()
        for (name, expected) in ["report.docx": "filename=\"report.docx\"; filename*=UTF-8''report.docx",
                                 "отчёт 1.docx": "filename=\"_____ 1.docx\"; filename*=UTF-8''%D0%BE%D1%82%D1%87%D1%91%D1%82%201.docx",
                                 "a\"b\\c;'.docx": "filename=\"abc;'.docx\"; filename*=UTF-8''a%22b%5Cc%3B%27.docx"] {
            try rig.write(name, "x")
            #expect(try await rig.raw(try await rig.link(name)).header("Content-Disposition") == "attachment; " + expected, "\(name)")
        }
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

    // MARK: HTML pages

    /// The link of a page and the part before its file name.
    private static func page(_ path: String, _ rig: Rig) async throws -> (link: String, folder: String) {
        let link = try await rig.get("html-token", path).decoded(DirectMediaTokenResponse.self).url
        return (link, String(link[...(try #require(link.lastIndex(of: "/")))]))
    }

    @Test(.tags(.critical)) func pagesOpenInASandboxWithTheirNeighbours() async throws {
        let rig = try await Rig(), sandbox = "sandbox allow-scripts allow-forms allow-popups; connect-src 'none'", none = "default-src 'none'"
        try rig.write("site/my page.html", "<script src=js/app.js></script>")
        let token = try await rig.get("html-token", rig.root.path + "/site/my page.html").decoded(DirectMediaTokenResponse.self)
        #expect(token.url.hasPrefix(DirectRemoteProtocol.htmlSignedPath + "/") && token.url.hasSuffix("/my%20page.html"))
        #expect(abs(token.expiresAt.timeIntervalSince(rig.clock.value) - 300) <= 1)
        #expect(try await rig.raw(token.url).body == Data("<script src=js/app.js></script>".utf8))
        #expect(try await rig.raw(token.url, method: "POST").status == 405)

        let (_, folder) = try await Self.page("site/my page.html", rig)
        let files = [
            "other.HTM": ("text/html; charset=utf-8", sandbox), "my%20page.html": ("text/html; charset=utf-8", sandbox),
            "css/a.css": ("text/css; charset=utf-8", none), "js/app.js": ("text/javascript; charset=utf-8", none), "js/m.mjs": ("text/javascript; charset=utf-8", none),
            "data.json": ("application/json; charset=utf-8", none), "a.svg": ("image/svg+xml", "sandbox"), "img/a.png": ("image/png", none),
            "a.woff2": ("font/woff2", none), "a.ico": ("image/x-icon", none), "a.mp4": ("video/mp4", none),
            "a.xhtml": ("application/octet-stream", none), "a.xml": ("application/octet-stream", none)
        ]
        for (path, (type, policy)) in files {
            if path != "my%20page.html" { try rig.write("site/" + path, "content") }
            for headers in [[:], ["Range": "bytes=0-1"], ["Range": "bytes=999-"]] {
                let answer = try await rig.raw(folder + path, headers: headers)
                #expect(answer.status == (headers.isEmpty ? 200 : headers["Range"] == "bytes=0-1" ? 206 : 416), "\(path)")
                if answer.status != 416 { #expect(answer.header("Content-Type") == type, "\(path)") }
                #expect(answer.header("Content-Security-Policy") == policy, "\(path)")
                for (name, value) in ["Content-Disposition": "inline", "X-Content-Type-Options": "nosniff", "Cache-Control": "private, no-store",
                                      "Referrer-Policy": "no-referrer"] { #expect(answer.header(name) == value, "\(path) \(name)") }
            }
        }

        // Only pages get a link, and the name of the target counts.
        try rig.write("a.txt", "a")
        try rig.link("text.html", to: "a.txt")
        for path in ["a.txt", "text.html", "site/a.svg", "site/a.xhtml"] { #expect(try await rig.get("html-token", path).refusal == "400 bad_request", "\(path)") }
        // The page of a link finds the neighbours of the page itself.
        try rig.link("index.html", to: "site/my page.html")
        let linked = try await Self.page("index.html", rig)
        #expect(try await rig.raw(linked.folder + "css/a.css").status == 200)

        let large = try FileHandle(forWritingTo: rig.root.appending(path: "site/other.HTM"))
        try large.truncate(atOffset: 65 * 1024 * 1024)
        try large.close()
        #expect(try await rig.raw(folder + "other.HTM").refusal == "413 too_large")
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func pagesStayInsideTheirFolder() async throws {
        let rig = try await Rig()
        try Data("outside".utf8).write(to: rig.folder.appending(path: "outside.txt"))
        for name in ["site/index.html", "site/.env", "site/.git/config", "site/a.txt", "site 2/b.txt", "other/b.txt", "index.html", "keys/id", ".git/config", ".env"] {
            try rig.write(name, "x")
        }
        try rig.link("site/sibling", to: "../other/b.txt")
        try rig.link("site/folder", to: "../other")
        try rig.link("site/escape", to: rig.folder.path + "/outside.txt")
        try rig.link("site/settings", to: ".env")
        try rig.link("site/inside", to: "a.txt")
        let (_, site) = try await Self.page("site/index.html", rig), (_, top) = try await Self.page("index.html", rig)
        #expect(try await rig.raw(site + "inside").status == 200)

        let refusals = [
            "sibling": "403 outside_root", "folder/b.txt": "403 outside_root", "folder/missing": "403 outside_root", "escape": "403 outside_root",
            "%2E%2E/other/b.txt": "403 outside_root", "%2E%2E%2Fother%2Fb.txt": "400 bad_request", "%2Fetc%2Fhosts": "400 bad_request",
            ".env": "403 secret_file", "settings": "403 secret_file", "%2Eenv": "403 secret_file", ".git/config": "403 git_dir",
            "missing": "404 not_found", "": "400 bad_request", "a.txt/": "400 bad_request", "/a.txt": "400 bad_request", "a%0Ab": "400 bad_request", "%FF": "400 bad_request"
        ]
        for (path, expected) in refusals { #expect(try await rig.raw(site + path).refusal == expected, "\(path)") }
        for (path, expected) in ["keys/id": "403 outside_root", ".git/config": "403 git_dir", ".env": "403 secret_file", "site/.env": "403 secret_file"] {
            #expect(try await rig.raw(top + path).refusal == expected, "\(path)")
        }

        // The folder changes into a link after the token.
        try FileManager.default.removeItem(at: rig.root.appending(path: "site"))
        try rig.link("site", to: "..")
        #expect(try await rig.raw(site + "outside.txt").refusal == "403 outside_root")
        await rig.server.stop()
    }

    @Test(.tags(.critical)) func pageLinksAreBoundToOneFolderAndSession() async throws {
        let rig = try await Rig()
        try rig.write("site/index.html", "page")
        let (link, folder) = try await Self.page("site/index.html", rig)
        let token = try #require(folder.split(separator: "/").last).split(separator: ".").map(String.init)
        try #require(token.count == 2)
        let fields = String(decoding: try #require(WebPushCrypto.decodeBase64URL(token[0])), as: UTF8.self).components(separatedBy: "\n")
        #expect(Array(fields.prefix(4)) == ["html", "c", "site", rig.session.uuidString.lowercased()])

        func status(_ token: String) async throws -> String { try await rig.raw("\(DirectRemoteProtocol.htmlSignedPath)/\(token)/index.html").refusal }
        for (index, value) in [(0, "media"), (1, "d"), (2, ""), (3, UUID().uuidString.lowercased()), (4, "99999999999")] {
            var changed = fields
            changed[index] = value
            #expect(try await status(WebPushCrypto.base64URL(Data(changed.joined(separator: "\n").utf8)) + "." + token[1]) == "401 unauthorized", "\(value)")
        }
        for bad in [token[0], token[0] + ".", token[0] + ".AAAA", "." + token[1], token.joined(separator: ".") + ".x", "x"] {
            #expect(try await status(bad) == "401 unauthorized", "\(bad)")
        }
        // The signature of a media link has the same key.
        let media = try #require(URLComponents(string: try await rig.link("site/index.html"))?.queryItems)
        let values = ["chat", "path", "sid", "exp"].compactMap { name in media.first { $0.name == name }?.value }
        let signature = try #require(media.first { $0.name == "sig" }?.value)
        #expect(try await status(WebPushCrypto.base64URL(Data((["media"] + values).joined(separator: "\n").utf8)) + "." + signature) == "401 unauthorized")

        #expect(try await rig.raw(link).status == 200)
        rig.clock.update { $0 += 301 }
        #expect(try await rig.raw(link).refusal == "401 unauthorized")
        let fresh = try await Self.page("site/index.html", rig).link
        #expect(try await rig.raw(fresh).status == 200)
        try await rig.auth.revokeSession(rig.session)
        #expect(try await rig.raw(fresh).refusal == "401 unauthorized")
        await rig.server.stop()
    }
}
