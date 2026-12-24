import Foundation

/// One `archive_chat` or `unarchive_chat` call of the Overview coordinator, written by `ChatDirectoryRuntime/archive.py`.
/// It carries IDs only; the app decides whether the chat may be archived.
public struct ChatArchiveRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maximumFileBytes = 4096
    public var version = currentVersion
    public var id: String
    public var sourceChatID: String
    public var chatID: String
    public var archived: Bool
    /// The user confirmed that the card of the plan's next step may be lost.
    public var allowUnfinishedPlanStep: Bool
    /// Unix time after which the tool no longer waits for the answer.
    public var expiresAt: Double

    public init(id: String, sourceChatID: String, chatID: String, archived: Bool, allowUnfinishedPlanStep: Bool = false, expiresAt: Double) {
        self.id = id; self.sourceChatID = sourceChatID; self.chatID = chatID; self.archived = archived
        self.allowUnfinishedPlanStep = allowUnfinishedPlanStep; self.expiresAt = expiresAt
    }
}

public struct ChatArchiveReply: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case done
        /// The chat already was in the requested state.
        case unchanged
        /// Nothing was done; `message` has the reason.
        case refused
        /// The agent did not confirm the change.
        case failed
    }
    public var version = ChatArchiveRequest.currentVersion
    public var id: String
    public var status: Status
    public var message: String
    public var title: String?
    public var project: String?

    public init(id: String, status: Status, message: String, title: String? = nil, project: String? = nil) {
        self.id = id; self.status = status; self.message = message; self.title = title; self.project = project
    }
}

/// Owner-only folder with the coordinator's archive requests and the app's answers, outside every agent sandbox.
public enum ChatArchiveInbox {
    public static let directoryName = "chat-archive-requests"
    public static var directory: URL { Locations.root.appendingPathComponent(directoryName, isDirectory: true) }
    static let requestSuffix = ".request.json", replySuffix = ".response.json"
    /// The tool removes the answer it reads; an answer nobody waited for goes after this time.
    static let replyRetention: TimeInterval = 3600

    /// Takes the waiting requests. Each file is removed before its request is acted on, so a request never runs twice;
    /// the tool that can still remove its own file knows that nothing was done.
    public static func take(directory: URL = directory, now: Date = Date(), manager: FileManager = .default) -> [ChatArchiveRequest] {
        Perf.recordMainThreadIO("ChatArchiveInbox.take")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return [] }
        var requests: [ChatArchiveRequest] = []
        for file in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let name = file.lastPathComponent
            if name.hasSuffix(replySuffix) {
                if now.timeIntervalSince(values.contentModificationDate ?? now) > replyRetention { try? manager.removeItem(at: file) }
                continue
            }
            guard name.hasSuffix(requestSuffix) else { continue }
            let data = (values.fileSize ?? .max) <= ChatArchiveRequest.maximumFileBytes ? try? Data(contentsOf: file) : nil
            guard (try? manager.removeItem(at: file)) != nil, let data,
                  let request = try? JSONDecoder().decode(ChatArchiveRequest.self, from: data),
                  request.version == ChatArchiveRequest.currentVersion, HandoffProposalInbox.isValidID(request.id),
                  name == request.id + requestSuffix, request.expiresAt > now.timeIntervalSince1970 else { continue }
            requests.append(request)
        }
        return requests
    }

    public static func answer(_ reply: ChatArchiveReply, directory: URL = directory, manager: FileManager = .default) throws {
        guard HandoffProposalInbox.isValidID(reply.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let file = directory.appendingPathComponent(reply.id + replySuffix)
        try JSONEncoder().encode(reply).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
