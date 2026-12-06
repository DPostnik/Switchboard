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

    static let chunkSize = 4 * 1024 * 1024
    static let types = ["aac": "audio/aac", "m4a": "audio/mp4", "mp3": "audio/mpeg",
                        "png": "image/png", "webp": "image/webp", "jpg": "image/jpeg", "jpeg": "image/jpeg"]

    static func validName(_ name: String, type: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 255, !name.hasPrefix("."),
              name.rangeOfCharacter(from: .controlCharacters) == nil,
              !name.contains("/"), !name.contains("\\") else { return false }
        return types[(name as NSString).pathExtension.lowercased()] == type
    }

    static func matches(_ bytes: Data, type: String) -> Bool {
        let b = Array(bytes.prefix(12))
        guard b.count == 12 else { return false }
        switch type {
        case "audio/mp4": return b[4..<8].elementsEqual("ftyp".utf8)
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
    public func attachmentSchemaReady() async -> Bool {
        (try? await request("rest/v1/rpc/remote_attachment_version", method: "POST", body: Data("{}".utf8))) == Data("1".utf8)
    }

    /// Caller verifies the local chat and project, and owns the private destination.
    public func receiveAttachment(_ id: UUID, ordinal: Int, command: RemoteCommand, directory: URL) async throws {
        let key = id.uuidString.lowercased()
        let rows = try JSONDecoder().decode([RemoteAttachmentManifest].self,
            from: await request("rest/v1/remote_attachments?id=eq." + key))
        guard let row = rows.first, row.id == id, row.owner == UUID(uuidString: command.owner),
              row.device == UUID(uuidString: command.device), row.project == command.project,
              row.chat == command.chat, row.command_id == UUID(uuidString: command.id),
              row.direction == "upload", row.state == "ready", row.ordinal == ordinal,
              (1...1073741824).contains(row.byte_count) else { throw RemoteFailure.invalidCommand }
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
                  start != 0 || RemoteAttachmentManifest.matches(bytes, type: row.media_type) else { throw RemoteFailure.invalidCommand }
            hash.update(data: bytes)
            try output.write(contentsOf: bytes)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == row.sha256 else { throw RemoteFailure.invalidCommand }
        try output.synchronize()
        try fm.moveItem(at: staging, to: directory.appendingPathComponent(key))
        let receipt = try await request("rest/v1/remote_attachments?id=eq." + key + "&state=eq.ready&select=id",
            method: "PATCH", body: Data(#"{"state":"received"}"#.utf8), prefer: "return=representation")
        guard try JSONDecoder().decode([[String: UUID]].self, from: receipt).first?["id"] == id else { throw RemoteFailure.invalidCommand }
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
        let id = UUID()
        let key = id.uuidString.lowercased()
        let record: [String: Any] = ["id": key, "device": command.device, "project": command.project, "chat": command.chat,
                                      "command_id": command.id, "ordinal": 0, "direction": "upload", "media_type": type,
                                      "byte_count": size, "sha256": hash]
        _ = try await request("rest/v1/remote_attachments", method: "POST", body: JSONSerialization.data(withJSONObject: record))
        let prefix = "storage/v1/object/remote-attachments/" + key + "/"
        _ = try await request(prefix + "name", method: "POST", body: Data(name.utf8), contentType: "application/octet-stream")
        for start in stride(from: 0, to: size, by: RemoteAttachmentManifest.chunkSize) {
            _ = try await request(prefix + String(start / RemoteAttachmentManifest.chunkSize), method: "POST",
                body: bytes.subdata(in: start..<min(size, start + RemoteAttachmentManifest.chunkSize)), contentType: "application/octet-stream")
        }
        let result = try await request("rest/v1/remote_attachments?id=eq." + key + "&select=id", method: "PATCH",
            body: Data(#"{"state":"ready"}"#.utf8), prefer: "return=representation")
        guard try JSONDecoder().decode([[String: UUID]].self, from: result).first?["id"] == id else { throw RemoteFailure.invalidCommand }
        var bound = command
        bound.attachment_ids = [id]
        return bound
    }
}
#endif
