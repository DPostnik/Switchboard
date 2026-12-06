import Foundation
import CryptoKit
import AgentContract
import ContextCore

enum RemoteAttachmentInbox {
    static let root = Locations.root.appendingPathComponent("remote-inbox", isDirectory: true)

    static func folder(project: UUID, chat: String) -> URL {
        let digest = SHA256.hash(data: Data((project.uuidString + "/" + chat).utf8))
        return root.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined(), isDirectory: true)
    }

    static func access(_ profile: AgentPermissionProfile, project: UUID, chat: String?) -> AgentPermissionProfile {
        guard let chat, case .project(let roots) = profile.filesystem else { return profile }
        let path = folder(project: project, chat: chat)
        guard FileManager.default.fileExists(atPath: path.path),
              path.standardizedFileURL.path == path.resolvingSymlinksInPath().standardizedFileURL.path else { return profile }
        var result = profile
        result.filesystem = .project(extraRoots: roots + [.init(path: path.path, writable: false)])
        result.commandSandbox?.read.append(path.path)
        return result
    }

    static func receive(_ command: RemoteCommand, api: RemoteAPI) async throws -> RemoteCommand {
        guard let ids = command.attachment_ids, let project = UUID(uuidString: command.project) else { throw RemoteFailure.invalidCommand }
        let folder = folder(project: project, chat: command.chat)
        let destination = folder.appendingPathComponent(command.id.lowercased(), isDirectory: true)
        guard destination.standardizedFileURL.path == destination.resolvingSymlinksInPath().standardizedFileURL.path else { throw RemoteFailure.invalidCommand }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for (index, id) in ids.enumerated() {
            try await api.receiveAttachment(id, ordinal: index, command: command, directory: destination)
        }
        var local = command
        local.attachment_ids = nil
        local.text += "\n\n" + L10n.text("Вложения для этого сообщения находятся в папке ", "The attachments for this message are in ") + destination.path
        return local
    }

    /// Keep a one-hour grace period after the last active turn. Sweep at start
    /// and on the model's idle cleanup cadence, including abandoned downloads.
    static func sweep(active: Set<String>) throws {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path), root.standardizedFileURL.path == root.resolvingSymlinksInPath().standardizedFileURL.path else { return }
        for folder in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            guard folder.lastPathComponent.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
                  !active.contains(folder.path), folder.path == folder.resolvingSymlinksInPath().path else { continue }
            for job in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey]) {
                guard UUID(uuidString: job.lastPathComponent) != nil,
                      let modified = try job.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      modified.timeIntervalSinceNow < -3600 else { continue }
                try fm.removeItem(at: job)
            }
        }
    }
}
