import AppCore
import CryptoKit
import Darwin
import Foundation
import SwitchboardShared

/// Files a browser uploads in chunks, and short-lived download links for them and for the originals of a chat.
/// An upload stays here until `sweep`, so a repeated request of an interrupted upload finds it.
public actor DirectAttachmentsHandler {
    static let pathPrefix = DirectHTTPLimits.attachmentPathPrefix
    static let signedPath = "/api/v1/attachments-signed"
    static let linkLifetime: TimeInterval = 60
    private static let uploadLifetime: TimeInterval = 24 * 60 * 60
    private static let maxChunks = RemoteAttachmentManifest.maximumAnyFileBytes / RemoteAttachmentManifest.chunkSize
    private static let nameChunk = "name", manifestName = "manifest.json", fileFolder = "file"

    /// `manifest.json` of a finished upload, and the answer to its commit.
    struct Manifest: Codable, Equatable {
        var id: String
        var filename: String
        var mediaType: String
        var byteCount: Int
        var sha256: String
    }

    private let root: URL
    private let now: @Sendable () -> Date
    /// A new key for each launch: links live for a minute.
    private let key = SymmetricKey(size: .bits256)

    public init(root: URL = Locations.root.appendingPathComponent("direct-uploads", isDirectory: true), now: @escaping @Sendable () -> Date = { Date() }) {
        self.root = root; self.now = now
    }

    // MARK: uploads

    /// `path` is the part after `/api/v1/attachments/`, for a client whose session is already verified.
    func upload(_ request: DirectHTTPRequest, path: [String]) throws -> DirectHTTPResponse {
        guard let id = UUID(uuidString: path[0])?.uuidString.lowercased() else { return DirectRemoteServer.failure(404, "not_found") }
        if path.count == 3, path[1] == "chunks" { return try storeChunk(request.body, id: id, index: path[2]) }
        guard path.count == 2, path[1] == "commit" else { return DirectRemoteServer.failure(404, "not_found") }
        guard let commit = try? DirectRemoteProtocol.decoder().decode(DirectAttachmentCommit.self, from: request.body) else { return DirectRemoteServer.failure(400, "bad_request") }
        return try finish(commit, id: id)
    }

    private func folder(_ id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    /// The same index replaces its earlier bytes: the commit checks the whole file.
    private func storeChunk(_ body: Data, id: String, index: String) throws -> DirectHTTPResponse {
        let isName = index == Self.nameChunk
        guard isName || Int(index).map({ (0..<Self.maxChunks).contains($0) && String($0) == index }) == true else { return DirectRemoteServer.failure(400, "bad_chunk") }
        guard !body.isEmpty, body.count <= (isName ? 255 : RemoteAttachmentManifest.chunkSize) else { return DirectRemoteServer.failure(400, "bad_chunk") }
        if index == "0" { sweep() }
        // A repeat after the commit, whose answer was lost.
        if manifest(id) == nil {
            try FileManager.default.createDirectory(at: folder(id), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try body.write(to: folder(id).appendingPathComponent(index), options: .atomic)
        }
        return try DirectHTTPResponse(status: 204, headers: ["Cache-Control": "no-store"])
    }

    private func finish(_ commit: DirectAttachmentCommit, id: String) throws -> DirectHTTPResponse {
        let folder = folder(id), files = FileManager.default
        if let done = manifest(id) {
            let isSame = done.sha256 == commit.sha256 && done.byteCount == commit.byteCount && done.mediaType == commit.mediaType
                && (commit.filename ?? done.filename) == done.filename
            return isSame ? try DirectRemoteServer.json(done) : DirectRemoteServer.failure(409, "already_committed")
        }
        let name = commit.filename ?? (try? Data(contentsOf: folder.appendingPathComponent(Self.nameChunk))).flatMap { String(data: $0, encoding: .utf8) }
        guard let name, RemoteAttachmentManifest.validName(name, type: commit.mediaType),
              (1...RemoteAttachmentManifest.maximumAnyFileBytes).contains(commit.byteCount) else { return DirectRemoteServer.failure(400, "bad_attachment") }
        let staging = folder.appendingPathComponent("stage-" + UUID().uuidString, isDirectory: true)
        guard files.fileExists(atPath: folder.path) else { return DirectRemoteServer.failure(400, "missing_chunk") }
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? files.removeItem(at: staging) }
        let file = staging.appendingPathComponent(name)
        guard files.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var hash = SHA256(), chunks: [URL] = []
        for start in stride(from: 0, to: commit.byteCount, by: RemoteAttachmentManifest.chunkSize) {
            let chunk = folder.appendingPathComponent(String(chunks.count))
            guard let bytes = try? Data(contentsOf: chunk) else { return DirectRemoteServer.failure(400, "missing_chunk") }
            guard bytes.count == min(RemoteAttachmentManifest.chunkSize, commit.byteCount - start) else { return DirectRemoteServer.failure(400, "size_mismatch") }
            if start == 0, commit.mediaType != RemoteAttachmentManifest.anyFileType, !RemoteAttachmentManifest.matches(bytes, type: commit.mediaType) {
                return DirectRemoteServer.failure(400, "type_mismatch")
            }
            hash.update(data: bytes)
            try output.write(contentsOf: bytes)
            chunks.append(chunk)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == commit.sha256 else { return DirectRemoteServer.failure(400, "hash_mismatch") }
        try output.synchronize()
        let done = Manifest(id: id, filename: name, mediaType: commit.mediaType, byteCount: commit.byteCount, sha256: commit.sha256)
        let target = folder.appendingPathComponent(Self.fileFolder, isDirectory: true)
        // Left by a commit that ended before its manifest.
        if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
        try files.moveItem(at: staging, to: target)
        // The manifest is what makes the upload complete.
        try JSONEncoder().encode(done).write(to: folder.appendingPathComponent(Self.manifestName), options: .atomic)
        for chunk in chunks { try? files.removeItem(at: chunk) }
        return try DirectRemoteServer.json(done)
    }

    private func manifest(_ id: String) -> Manifest? {
        (try? Data(contentsOf: folder(id).appendingPathComponent(Self.manifestName))).flatMap { try? JSONDecoder().decode(Manifest.self, from: $0) }
    }
    private func file(_ manifest: Manifest) -> URL {
        folder(manifest.id).appendingPathComponent(Self.fileFolder, isDirectory: true).appendingPathComponent(manifest.filename)
    }

    /// Puts a finished upload into the folder of a command as `<attachment id>/<file name>`, like an attachment from the cloud.
    public func deliver(_ id: UUID, to directory: URL) throws -> (mediaType: String, sha256: String) {
        guard let manifest = manifest(id.uuidString.lowercased()) else { throw RemoteFailure.invalidCommand }
        // An APFS clone takes no extra space.
        try FileManager.default.copyItem(at: file(manifest).deletingLastPathComponent(), to: directory.appendingPathComponent(manifest.id, isDirectory: true))
        return (manifest.mediaType, manifest.sha256)
    }

    /// Removes uploads whose folder did not change for a day.
    private func sweep() {
        let folders = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            guard let modified = try? folder.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  -modified.timeIntervalSinceNow > Self.uploadLifetime else { continue }
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: links

    /// `chat` is set for an original of a chat; an upload has only its ID.
    private struct Resource {
        let id: String
        let chat: String?
    }

    private func locate(_ resource: Resource, _ backend: (any DirectRemoteBackend)?) async -> (file: URL, mediaType: String)? {
        if let chat = resource.chat {
            guard let file = await backend?.original(chat: chat, image: resource.id) else { return nil }
            let type = file.pathExtension.lowercased()
            return (file, RemoteAttachmentManifest.types[type] ?? RemoteAttachmentManifest.videoTypes[type] ?? RemoteAttachmentManifest.anyFileType)
        }
        guard let id = UUID(uuidString: resource.id), let manifest = manifest(id.uuidString.lowercased()) else { return nil }
        return (file(manifest), manifest.mediaType)
    }

    /// `GET /api/v1/attachments/:id/token`, where the ID is an upload, or with `?chat=` an original of that chat. `?image=` replaces the ID.
    func token(id: String, query: [String: String], session: UUID, backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        let resource = Resource(id: query["image"] ?? id, chat: query["chat"])
        guard await locate(resource, backend) != nil else { return DirectRemoteServer.failure(404, "not_found") }
        let expiry = Int(now().timeIntervalSince1970 + Self.linkLifetime), sid = session.uuidString.lowercased()
        guard let message = Self.message(resource, sid: sid, exp: String(expiry)) else { return DirectRemoteServer.failure(400, "bad_request") }
        let signature = WebPushCrypto.base64URL(Data(HMAC<SHA256>.authenticationCode(for: message, using: key)))
        var fields = [("id", resource.id), ("sid", sid), ("exp", String(expiry)), ("sig", signature)]
        if let chat = resource.chat { fields.append(("chat", chat)) }
        let link = Self.signedPath + "?" + fields.map { $0 + "=" + ($1.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "") }.joined(separator: "&")
        return try DirectRemoteServer.json(DirectAttachmentToken(url: link, expiresAt: Date(timeIntervalSince1970: Double(expiry))))
    }

    private static func message(_ resource: Resource, sid: String, exp: String) -> Data? {
        let fields = [resource.id, resource.chat == nil ? "upload" : "original", resource.chat ?? "", sid, exp]
        // A field with the separator could stand for two other fields.
        return fields.contains { $0.contains("\n") } ? nil : Data(fields.joined(separator: "\n").utf8)
    }

    /// `GET /api/v1/attachments-signed`: an `<img>` or `<video>` cannot send the origin token, so the link itself is the proof.
    func signed(_ request: DirectHTTPRequest, query: [String: String], auth: DirectRemoteAuth, backend: (any DirectRemoteBackend)?) async throws -> DirectHTTPResponse {
        guard let id = query["id"], let sid = query["sid"], let session = UUID(uuidString: sid), let exp = query["exp"], let expiry = Int(exp),
              let signature = query["sig"].flatMap({ WebPushCrypto.decodeBase64URL($0) }) else { throw DirectRemoteAuthError.unauthorized }
        let resource = Resource(id: id, chat: query["chat"])
        guard let message = Self.message(resource, sid: sid, exp: exp), HMAC<SHA256>.isValidAuthenticationCode(signature, authenticating: message, using: key),
              Double(expiry) > now().timeIntervalSince1970, await auth.isPaired(.web(session)) else { throw DirectRemoteAuthError.unauthorized }
        guard let found = await locate(resource, backend), let handle = try? FileHandle(forReadingFrom: found.file) else { return DirectRemoteServer.failure(404, "not_found") }
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        return try DirectByteRange.response(range: request.headers["Range"], size: size, headers: [
            "Content-Type": found.mediaType, "Cache-Control": "private, no-store", "X-Content-Type-Options": "nosniff",
            "Content-Security-Policy": "default-src 'none'",
            "Content-Disposition": found.mediaType == RemoteAttachmentManifest.anyFileType ? "attachment" : "inline"
        ]) { range in
            try handle.seek(toOffset: UInt64(range.lowerBound))
            let data = try handle.read(upToCount: range.count) ?? Data()
            guard data.count == range.count else { throw CocoaError(.fileReadUnknown) }
            return data
        }
    }
}
