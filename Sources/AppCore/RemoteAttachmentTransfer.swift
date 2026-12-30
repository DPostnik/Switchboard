import Foundation
import CryptoKit

/// Only immutable command fields select a manifest. Never use a cloud-supplied path.
public struct RemoteAttachmentManifest: Codable, Sendable {
    public var id: UUID
    public var owner: UUID
    public var device: UUID
    public var project: String
    public var chat: String
    public var command_id: UUID
    public var ordinal: Int
    public var direction: String
    public var media_type: String
    public var byte_count: Int
    public var sha256: String
    public var state: String

    public static let chunkSize = 4 * 1024 * 1024
    public static let types = ["aac": "audio/aac", "m4a": "audio/mp4", "mp3": "audio/mpeg",
                        "png": "image/png", "webp": "image/webp", "jpg": "image/jpeg", "jpeg": "image/jpeg"]
    /// Sent by the Mac only; uploads take `types`.
    public static let videoTypes = ["mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "webm": "video/webm"]
    /// Any other upload (`202612300001_remote_any_file.sql`): opaque bytes that the Mac stores and never opens or unpacks.
    public static let anyFileType = "application/octet-stream"
    public static let maximumAnyFileBytes = 128 * 1024 * 1024
    /// Largest file the Mac sends for an `original:` request.
    public static let maximumOriginalBytes = 40 * 1024 * 1024

    public static func validName(_ name: String, type: String) -> Bool {
        // Compared as scalars: a combining mark after "/" or "." makes another `Character` but the same path separator.
        let scalars = name.unicodeScalars
        guard !name.isEmpty, name.utf8.count <= 255, scalars.first != ".",
              !scalars.contains(where: { $0 == "/" || $0 == "\\" || CharacterSet.controlCharacters.contains($0) }) else { return false }
        return type == anyFileType || types[(name as NSString).pathExtension.lowercased()] == type
    }

    public static func matches(_ bytes: Data, type: String) -> Bool {
        let b = Array(bytes.prefix(12))
        guard b.count == 12 else { return false }
        switch type {
        case "audio/mp4", "video/mp4": return b[4..<8].elementsEqual("ftyp".utf8)
        // Older QuickTime files have no `ftyp` atom.
        case "video/quicktime": return ["ftyp", "moov", "mdat", "wide", "free", "skip"].contains { b[4..<8].elementsEqual($0.utf8) }
        case "video/webm": return b.starts(with: [0x1A, 0x45, 0xDF, 0xA3])
        case "audio/aac": return b[0] == 255 && b[1] & 0xF6 == 0xF0
        case "audio/mpeg": return b.starts(with: "ID3".utf8) || (b[0] == 255 && b[1] & 0xE0 == 0xE0 && b[1] & 6 != 0)
        case "image/png": return b.starts(with: [137,80,78,71,13,10,26,10])
        case "image/jpeg": return b.starts(with: [255,216,255])
        case "image/webp": return b.starts(with: "RIFF".utf8) && b[8..<12].elementsEqual("WEBP".utf8)
        default: return false
        }
    }
}

extension RemoteAPI {
    /// 0: no attachments; 1: audio and images; 2: any file (`202612300001_remote_any_file.sql`).
    public func attachmentSchemaVersion() async -> Int {
        guard let data = try? await request("rest/v1/rpc/remote_attachment_version", method: "POST", body: Data("{}".utf8)) else { return 0 }
        return (try? JSONDecoder().decode(Int.self, from: data)) ?? 0
    }
    public func attachmentSchemaReady() async -> Bool { await attachmentSchemaVersion() >= 1 }
    /// Returns false when the cloud schema does not take videos from the Mac (`202612290001_remote_video.sql`).
    public func videoSchemaReady() async -> Bool {
        (try? await request("rest/v1/rpc/remote_video_version", method: "POST", body: Data("{}".utf8))) == Data("1".utf8)
    }

    /// Caller verifies the local chat and project, and owns the private destination.
    public func receiveAttachment(_ id: UUID, ordinal: Int, command: RemoteCommand, directory: URL) async throws -> RemoteAttachmentManifest {
        let key = id.uuidString.lowercased()
        let rows = try JSONDecoder().decode([RemoteAttachmentManifest].self,
            from: await request("rest/v1/remote_attachments?id=eq." + key))
        guard let row = rows.first, row.id == id, row.owner == UUID(uuidString: command.owner),
              row.device == UUID(uuidString: command.device), row.project == command.project,
              row.chat == command.chat, row.command_id == UUID(uuidString: command.id),
              row.direction == "upload", row.state == "ready", row.ordinal == ordinal,
              (1...(row.media_type == RemoteAttachmentManifest.anyFileType ? RemoteAttachmentManifest.maximumAnyFileBytes : 1073741824))
                  .contains(row.byte_count) else { throw RemoteFailure.invalidCommand }
        let prefix = "storage/v1/object/authenticated/remote-attachments/" + key + "/"
        let nameData = try await request(prefix + "name")
        guard let name = String(data: nameData, encoding: .utf8), RemoteAttachmentManifest.validName(name, type: row.media_type) else {
            throw RemoteFailure.invalidCommand
        }
        let fm = FileManager.default
        let staging = directory.appendingPathComponent(".stage-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { if fm.fileExists(atPath: staging.path) { try? fm.removeItem(at: staging) } }
        let file = staging.appendingPathComponent(name)
        guard fm.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
        let output = try FileHandle(forWritingTo: file)
        defer { try? output.close() }
        var hash = SHA256()
        for start in stride(from: 0, to: row.byte_count, by: RemoteAttachmentManifest.chunkSize) {
            let bytes = try await request(prefix + String(start / RemoteAttachmentManifest.chunkSize))
            guard bytes.count == min(RemoteAttachmentManifest.chunkSize, row.byte_count - start),
                  start != 0 || row.media_type == RemoteAttachmentManifest.anyFileType
                      || RemoteAttachmentManifest.matches(bytes, type: row.media_type) else { throw RemoteFailure.invalidCommand }
            hash.update(data: bytes)
            try output.write(contentsOf: bytes)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == row.sha256 else { throw RemoteFailure.invalidCommand }
        try output.synchronize()
        try fm.moveItem(at: staging, to: directory.appendingPathComponent(key))
        let receipt = try await request("rest/v1/remote_attachments?id=eq." + key + "&state=eq.ready&select=id",
            method: "PATCH", body: Data(#"{"state":"received"}"#.utf8), prefer: "return=representation")
        guard try JSONDecoder().decode([[String: UUID]].self, from: receipt).first?["id"] == id else { throw RemoteFailure.invalidCommand }
        return row
    }
}

#if os(iOS)
extension RemoteAPI {
    public func uploadOriginal(_ file: URL, command: RemoteCommand) async throws -> RemoteCommand {
        let scoped = file.startAccessingSecurityScopedResource()
        defer { if scoped { file.stopAccessingSecurityScopedResource() } }
        let name = file.lastPathComponent
        guard let type = RemoteAttachmentManifest.types[file.pathExtension.lowercased()],
              RemoteAttachmentManifest.validName(name, type: type),
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...128 * 1024 * 1024).contains(size) else { throw RemoteFailure.invalidCommand }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        guard bytes.count == size, RemoteAttachmentManifest.matches(bytes, type: type) else { throw RemoteFailure.invalidCommand }
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        var bound = command
        let scope = [command.owner, command.device, command.project, command.createsChat ? "new" : command.chat, command.kind, hash, name]
        let storageKey = "remote.upload." + SHA256.hash(data: try JSONEncoder().encode(scope)).map { String(format: "%02x", $0) }.joined()
        let defaults = UserDefaults.standard
        let id: UUID
        let saved = defaults.dictionary(forKey: storageKey)
        if let saved, let until = saved["until"] as? Date, until > Date(),
           let existing = saved["attachment"] as? String, let value = UUID(uuidString: existing),
           let commandID = saved["command"] as? String, UUID(uuidString: commandID) != nil {
            if command.createsChat { bound.chat = "mobile:" + commandID }
            bound.id = commandID
            id = value
        } else {
            id = UUID()
            defaults.set(["until": Date().addingTimeInterval(86400), "attachment": id.uuidString, "command": command.id], forKey: storageKey)
        }
        let key = id.uuidString.lowercased()
        let rows = try JSONDecoder().decode([RemoteAttachmentManifest].self, from: await request("rest/v1/remote_attachments?id=eq." + key))
        var parts = Set<String>()
        if let row = rows.first {
            guard row.command_id == UUID(uuidString: bound.id), row.device == UUID(uuidString: command.device),
                  row.chat == bound.chat, row.sha256 == hash, row.project == bound.project,
                  ["uploading","ready"].contains(row.state) else { throw RemoteFailure.invalidCommand }
            if row.state == "uploading" {
                struct Part: Decodable { let name: String }
                let body = try JSONSerialization.data(withJSONObject: ["prefix": key, "limit": 300])
                let data = try await request("storage/v1/object/list/remote-attachments", method: "POST", body: body)
                parts = Set(try JSONDecoder().decode([Part].self, from: data).map(\.name))
            }
        }
        if rows.first?.state != "ready" {
            _ = try await stage(bytes, name: name, type: type, hash: hash, direction: "upload", command: bound,
                                id: id, existing: !rows.isEmpty, parts: parts)
        }
        bound.attachment_ids = [id]
        defaults.removeObject(forKey: storageKey)
        return bound
    }
}
#endif

extension RemoteAPI {
    public func publishOriginal(_ file: URL, command: RemoteCommand) async throws {
        let ext = file.pathExtension.lowercased()
        guard let type = RemoteAttachmentManifest.types[ext] ?? RemoteAttachmentManifest.videoTypes[ext] else { throw RemoteFailure.invalidCommand }
        let bytes = try Data(contentsOf: file)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard bytes.count <= RemoteAttachmentManifest.maximumOriginalBytes, RemoteAttachmentManifest.matches(bytes, type: type),
              file.deletingPathExtension().lastPathComponent == hash else { throw RemoteFailure.invalidCommand }
        _ = try await stage(bytes, name: file.lastPathComponent, type: type, hash: hash, direction: "download", command: command)
    }

    private func stage(_ bytes: Data, name: String, type: String, hash: String, direction: String, command: RemoteCommand, id: UUID = UUID(), existing: Bool = false, parts: Set<String> = []) async throws -> UUID {
        let size = bytes.count
        let key = id.uuidString.lowercased()
        let record: [String: Any] = ["id": key, "device": command.device, "project": command.project, "chat": command.chat,
                                      "command_id": command.id, "ordinal": 0, "direction": direction, "media_type": type,
                                      "byte_count": size, "sha256": hash]
        if !existing { _ = try await request("rest/v1/remote_attachments", method: "POST", body: JSONSerialization.data(withJSONObject: record)) }
        let prefix = "storage/v1/object/remote-attachments/" + key + "/"
        if !parts.contains("name") { _ = try await request(prefix + "name", method: "POST", body: Data(name.utf8), contentType: "application/octet-stream") }
        for start in stride(from: 0, to: size, by: RemoteAttachmentManifest.chunkSize) {
            if parts.contains(String(start / RemoteAttachmentManifest.chunkSize)) { continue }
            _ = try await request(prefix + String(start / RemoteAttachmentManifest.chunkSize), method: "POST",
                body: bytes.subdata(in: start..<min(size, start + RemoteAttachmentManifest.chunkSize)), contentType: "application/octet-stream")
        }
        let result = try await request("rest/v1/remote_attachments?id=eq." + key + "&select=id", method: "PATCH",
            body: Data(#"{"state":"ready"}"#.utf8), prefer: "return=representation")
        guard try JSONDecoder().decode([[String: UUID]].self, from: result).first?["id"] == id else { throw RemoteFailure.invalidCommand }
        return id
    }
}

#if os(iOS)
extension RemoteAPI {
    public func downloadOriginal(command: String, device: String, project: String, chat: String, image: String) async throws -> Data {
        guard UUID(uuidString: command) != nil else { throw RemoteFailure.invalidCommand }
        for _ in 0..<80 {
            let path = "rest/v1/remote_attachments?command_id=eq." + command + "&direction=eq.download&state=eq.ready"
            let rows = try JSONDecoder().decode([RemoteAttachmentManifest].self, from: await request(path))
            if let row = rows.first {
                guard row.device == UUID(uuidString: device), row.chat == chat, row.project == project,
                      row.sha256 == image.split(separator: ".").first.map(String.init), (1...40 * 1024 * 1024).contains(row.byte_count) else { throw RemoteFailure.invalidCommand }
                var bytes = Data()
                let prefix = "storage/v1/object/authenticated/remote-attachments/" + row.id.uuidString.lowercased() + "/"
                for start in stride(from: 0, to: row.byte_count, by: RemoteAttachmentManifest.chunkSize) {
                    let part = try await request(prefix + String(start / RemoteAttachmentManifest.chunkSize))
                    guard part.count == min(RemoteAttachmentManifest.chunkSize, row.byte_count - start) else { throw RemoteFailure.invalidCommand }
                    bytes.append(part)
                }
                guard SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == row.sha256 else { throw RemoteFailure.invalidCommand }
                return bytes
            }
            try await Task.sleep(for: .milliseconds(1500))
        }
        throw RemoteFailure.realtimeTimeout
    }
}
#endif

public struct RemoteTransferState: Decodable, Identifiable, Sendable {
    public let id: UUID
    let command_id: UUID
    public var state: String
    public let expires_at: String
    public var expired: Bool {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = formatter.date(from: expires_at) ?? ISO8601DateFormatter().date(from: expires_at)
        return date.map { $0 <= Date() } ?? true
    }
}
extension RemoteAPI {
    public func uploadStates(device: String, chat: String) async throws -> [RemoteTransferState] {
        guard UUID(uuidString: device) != nil,
              let value = chat.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { throw RemoteFailure.invalidCommand }
        var rows = try JSONDecoder().decode([RemoteTransferState].self, from: await request(
            "rest/v1/remote_attachments?select=id,command_id,state,expires_at&direction=eq.upload&order=expires_at.desc&limit=1&device=eq." + device + "&chat=eq." + value))
        if let row = rows.first, row.state == "ready", !row.expired {
            let queued = try await command(id: row.command_id.uuidString.lowercased())
            if queued == nil { rows[0].state = "uploading" }
            else if ["rejected", "uncertain"].contains(queued?.status ?? "") { rows[0].state = "failed" }
        }
        return rows
    }
}
