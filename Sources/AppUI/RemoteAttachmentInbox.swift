import Foundation
import CryptoKit
import AgentContract
import AppCore

enum RemoteAttachmentInbox {
    static let root = Locations.root.appendingPathComponent("remote-inbox", isDirectory: true)

    static func folder(project: UUID, chat: String) -> URL {
        let digest = SHA256.hash(data: Data((project.uuidString + "/" + chat).utf8))
        return root.appendingPathComponent(digest.map { String(format: "%02x", $0) }.joined(), isDirectory: true)
    }

    private static let noticeRU = "Вложения для этого сообщения находятся в папке "
    private static let noticeEN = "The attachments for this message are in "

    /// Resolve the host's receipt only inside this chat's inbox. Published messages keep the directory-only notice.
    static func displayText(_ text: String, inbox: URL) -> String {
        let previews = receiptFolders(text, inbox: inbox).flatMap { imageFiles(in: $0) }
        return DroppedFiles.appending(previews, to: text)
    }

    static func receiptFolders(_ text: String, inbox: URL) -> [URL] {
        text.components(separatedBy: "\n").compactMap { line in
            guard let notice = [noticeRU, noticeEN].first(where: { line.hasPrefix($0) }) else { return nil }
            let path = String(line.dropFirst(notice.count))
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            guard UUID(uuidString: folder.lastPathComponent) != nil,
                  path == inbox.appendingPathComponent(folder.lastPathComponent).path else { return nil }
            return folder
        }
    }

    static func imageFiles(in folder: URL) -> [URL] {
        let fm = FileManager.default
        guard folder.path == folder.resolvingSymlinksInPath().path,
              let attachments = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else { return [] }
        var previews: [URL] = []
        for attachment in attachments.sorted(by: { $0.path < $1.path }) {
            guard UUID(uuidString: attachment.lastPathComponent) != nil,
                  attachment.path == attachment.resolvingSymlinksInPath().path,
                  let files = try? fm.contentsOfDirectory(at: attachment, includingPropertiesForKeys: [.isRegularFileKey]),
                  files.count == 1, let file = files.first,
                  DroppedFiles.imageExtensions.contains(file.pathExtension.lowercased()),
                  file.path == file.resolvingSymlinksInPath().path,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            previews.append(file)
        }
        return previews
    }

    static func access(_ profile: AgentPermissionProfile, project: UUID, projectPath: String, chat: String?) -> AgentPermissionProfile {
        guard let chat, case .project(let roots) = profile.filesystem else { return profile }
        let path = folder(project: project, chat: chat)
        guard FileManager.default.fileExists(atPath: path.path),
              path.standardizedFileURL.path == path.resolvingSymlinksInPath().standardizedFileURL.path else { return profile }
        var result = profile
        var granted = roots + [AgentPermissionProfile.Root(path: path.path, writable: false)]
        result.commandSandbox?.read.append(path.path)
        let receipts = receiptFolder(project: project, chat: chat)
        let fm = FileManager.default
        if fm.fileExists(atPath: URL(fileURLWithPath: projectPath).appendingPathComponent("scripts/transcript-job").path),
           let files = try? fm.contentsOfDirectory(at: receipts, includingPropertiesForKeys: nil) {
            for file in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let data = try? Data(contentsOf: file), let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
                      receipt.digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { continue }
                let job = journalRoot(projectPath).appendingPathComponent(receipt.digest)
                guard job.path == job.resolvingSymlinksInPath().path else { continue }
                do { try fm.createDirectory(at: job, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
                catch { continue }
                if !granted.contains(where: { $0.path == job.path }) {
                    granted.append(.init(path: job.path, writable: true))
                    result.commandSandbox?.write.append(job.path)
                }
            }
        }
        result.filesystem = .project(extraRoots: granted)
        return result
    }

    static func receive(_ command: RemoteCommand, api: RemoteAPI) async throws -> RemoteCommand {
        try await receive(command) { id, ordinal, destination in
            let row = try await api.receiveAttachment(id, ordinal: ordinal, command: command, directory: destination)
            return (row.media_type, row.sha256)
        }
    }

    /// `fetch` puts one attachment into the command's folder as `<attachment id>/<file name>`.
    static func receive(_ command: RemoteCommand,
                        fetch: @Sendable (_ id: UUID, _ ordinal: Int, _ destination: URL) async throws -> (mediaType: String, sha256: String)) async throws -> RemoteCommand {
        guard let ids = command.attachment_ids, let project = UUID(uuidString: command.project) else { throw RemoteFailure.invalidCommand }
        let folder = folder(project: project, chat: command.chat)
        let destination = folder.appendingPathComponent(command.id.lowercased(), isDirectory: true)
        guard destination.standardizedFileURL.path == destination.resolvingSymlinksInPath().standardizedFileURL.path else { throw RemoteFailure.invalidCommand }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var jobs: [String] = []
        for (index, id) in ids.enumerated() {
            let row = try await fetch(id, index, destination)
            if row.mediaType.hasPrefix("audio/") {
                jobs.append(row.sha256)
                let receipt = Receipt(digest: row.sha256, command: command.id.lowercased(), attachment: id.uuidString.lowercased())
                let receipts = receiptFolder(project: project, chat: command.chat)
                try FileManager.default.createDirectory(at: receipts, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try JSONEncoder().encode(receipt).write(to: receipts.appendingPathComponent(id.uuidString), options: .atomic)
            }
        }
        var local = command
        local.attachment_ids = nil
        local.text += "\n\n" + L10n.text(noticeRU, noticeEN) + destination.path
        if !jobs.isEmpty {
            local.text += "\n" + L10n.text("Используй client-transcript. ID заданий: ", "Use client-transcript. Job IDs: ") + jobs.joined(separator: ", ")
            local.text += L10n.text(". Запрашивай недостающие данные в чате. Сообщай только статус, ID и путь к зашифрованному файлу.", ". Ask for missing details in chat. Report only status, job ID and encrypted path.")
        }
        return local
    }

    /// A text the web attached inside `command.text` (`Web/src/protocol/pastedText.ts`): the cloud stores no text files.
    private static let pastedText = try? NSRegularExpression(
        pattern: #"\[switchboard-pasted-text v1 name="([^"\n]*+)" bytes=([0-9]{1,7}) sha256=([0-9a-f]{64})\]\n([A-Za-z0-9+/=]*+)\n\[/switchboard-pasted-text\]\n?"#)

    /// Writes the attached texts to the command's inbox folder and names them in the message instead of their data.
    /// Throws before anything is written when a block fails its checks; text that is no complete block stays as typed.
    static func materializePastedTexts(_ command: RemoteCommand) throws -> RemoteCommand {
        guard RemoteCommand.messageKinds.contains(command.kind), let pastedText else { return command }
        let source = command.text as NSString
        let blocks = pastedText.matches(in: command.text, range: NSRange(location: 0, length: source.length))
        guard !blocks.isEmpty else { return command }
        try command.validate()
        guard UUID(uuidString: command.id) != nil, let project = UUID(uuidString: command.project) else { throw RemoteFailure.invalidCommand }
        var files: [(name: String, data: Data)] = []
        for block in blocks {
            let name = source.substring(with: block.range(at: 1))
            guard isSafeName(name), !files.contains(where: { $0.name.lowercased() == name.lowercased() }),
                  let data = Data(base64Encoded: source.substring(with: block.range(at: 4))), !data.isEmpty,
                  data.count == Int(source.substring(with: block.range(at: 2))), String(data: data, encoding: .utf8) != nil,
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == source.substring(with: block.range(at: 3))
            else { throw RemoteFailure.invalidCommand }
            files.append((name, data))
        }
        let destination = folder(project: project, chat: command.chat).appendingPathComponent(command.id.lowercased(), isDirectory: true)
        guard destination.standardizedFileURL.path == destination.resolvingSymlinksInPath().standardizedFileURL.path else { throw RemoteFailure.invalidCommand }
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var paths: [String] = []
        for file in files {
            let url = destination.appendingPathComponent(file.name)
            try file.data.write(to: url, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            paths.append(url.path)
        }
        let text = NSMutableString(string: source)
        for block in blocks.reversed() { text.replaceCharacters(in: block.range, with: "") }
        let typed = (text as String).trimmingCharacters(in: .whitespacesAndNewlines)
        var local = command
        local.text = typed.isEmpty ? "" : typed + "\n\n"
        // `receive` adds the same notice for the command's other attachments, and each notice lists the folder's images again.
        if command.attachment_ids == nil { local.text += L10n.text(noticeRU, noticeEN) + destination.path + "\n" }
        local.text += paths.joined(separator: "\n")
        return local
    }

    private static func isSafeName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 255 && !name.hasPrefix(".") && !name.contains("/")
            && name.lowercased().hasSuffix(".txt") && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private struct Receipt: Codable { let digest: String; let command: String; let attachment: String }
    private static func receiptFolder(project: UUID, chat: String) -> URL {
        Locations.root.appendingPathComponent("remote-audio-jobs").appendingPathComponent(folder(project: project, chat: chat).lastPathComponent)
    }
    private static func journalRoot(_ projectPath: String) -> URL {
        let repo = URL(fileURLWithPath: projectPath).resolvingSymlinksInPath().standardizedFileURL.path
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/state/psy-wiki/" + RemoteSlideArchive.key(repo).prefix(16))
    }
    private static let statusQueue = DispatchQueue(label: AppIdentity.bundleID + ".remote-attachment-inbox", qos: .utility)

    static func loadStatuses(project: UUID, root: String, chat: String) async -> [RemoteAudioJob] {
        await withCheckedContinuation { continuation in
            statusQueue.async {
                continuation.resume(returning: statuses(project: project, root: root, chat: chat))
            }
        }
    }

    static func statuses(project: UUID, root: String, chat: String) -> [RemoteAudioJob] {
        Perf.recordMainThreadIO("RemoteAttachmentInbox.statuses")
        let fm = FileManager.default
        let receipts = receiptFolder(project: project, chat: chat)
        guard let files = try? fm.contentsOfDirectory(at: receipts, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        let journal = journalRoot(root)
        let allowed = Set(["prepared","response-saved","markdown-written","encrypted","committed","pushed","rename-started"])
        var jobs: [RemoteAudioJob] = []
        for url in files.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let data = try? Data(contentsOf: url), let receipt = try? JSONDecoder().decode(Receipt.self, from: data),
                  receipt.digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else { continue }
            let job = journal.appendingPathComponent(receipt.digest)
            var stage = "received"
            var path: String?
            let state = job.appendingPathComponent("state.json")
            if state.path == state.resolvingSymlinksInPath().path,
               let size = try? state.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 8192,
               let bytes = try? Data(contentsOf: state), let record = try? JSONSerialization.jsonObject(with: bytes) as? [String: String],
               let name = record["stage"], allowed.contains(name) {
                stage = name
                if stage == "prepared", fm.fileExists(atPath: job.appendingPathComponent("request-started").path) { stage = "request-started" }
                if stage == "pushed", record["rename_from"] == nil, let saved = record["path"],
                   saved.range(of: #"^clients/[a-z0-9-]+/[0-9]{2}\.[0-9]{2}\.[0-9]{4}(-[a-z0-9-]+)?\.md\.age$"#, options: .regularExpression) != nil {
                    path = saved
                    let incoming = folder(project: project, chat: chat).appendingPathComponent(receipt.command).appendingPathComponent(receipt.attachment)
                    if UUID(uuidString: receipt.command) != nil, UUID(uuidString: receipt.attachment) != nil,
                       incoming.path == incoming.resolvingSymlinksInPath().path { try? fm.removeItem(at: incoming) }
                }
            }
            if !jobs.contains(where: { $0.id == receipt.digest }) { jobs.append(RemoteAudioJob(id: receipt.digest, stage: stage, path: path)) }
        }
        return Array(jobs.suffix(16))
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
