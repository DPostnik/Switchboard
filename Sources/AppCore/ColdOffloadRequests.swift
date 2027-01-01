import Foundation

/// One `cold_offload` call, written by `ChatDirectoryRuntime/cold_offload.py`.
public struct ColdOffloadControlRequest: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable {
        case status, run, cancel
        case resetSkipped = "reset_skipped"
    }
    public static let currentVersion = 1
    public static let maximumFileBytes = 4096
    public var version = currentVersion
    public var id: String
    public var sourceChatID: String
    public var action: Action
    /// Only for `resetSkipped`: also the chats that wait for their next automatic attempt.
    public var includePendingRetries: Bool?
    /// Unix time after which the tool no longer waits for the answer.
    public var expiresAt: Double

    public init(id: String, sourceChatID: String, action: Action, includePendingRetries: Bool? = nil, expiresAt: Double) {
        self.id = id; self.sourceChatID = sourceChatID; self.action = action; self.includePendingRetries = includePendingRetries; self.expiresAt = expiresAt
    }
}

/// The answer always has the state of the offload after the request.
public struct ColdOffloadControlReply: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case done
        /// The request only read the state, or there was nothing to start or stop.
        case unchanged
        /// Nothing was done; `message` has the reason.
        case refused
    }
    public var version = ColdOffloadControlRequest.currentVersion
    public var id: String
    public var status: Status
    public var message: String
    public var coldOffload: RemoteColdOffloadStatus

    public init(id: String, status: Status, message: String, coldOffload: RemoteColdOffloadStatus) {
        self.id = id; self.status = status; self.message = message; self.coldOffload = coldOffload
    }
}

/// Owner-only folder with the cold-offload requests and the app's answers, outside every agent sandbox.
public enum ColdOffloadControlInbox {
    public static let directoryName = "cold-offload-control-requests"
    public static var directory: URL { Locations.root.appendingPathComponent(directoryName, isDirectory: true) }
    static let requestSuffix = ".request.json", replySuffix = ".response.json"
    /// The tool removes the answer it reads; an answer nobody waited for goes after this time.
    static let replyRetention: TimeInterval = 3600

    /// Takes the waiting requests. Each file is removed before its request is acted on, so a request never runs twice;
    /// the tool that can still remove its own file knows that nothing was done.
    public static func take(directory: URL = directory, now: Date = Date(), manager: FileManager = .default) -> [ColdOffloadControlRequest] {
        Perf.recordMainThreadIO("ColdOffloadControlInbox.take")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
              let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return [] }
        var requests: [ColdOffloadControlRequest] = []
        for file in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let name = file.lastPathComponent
            if name.hasSuffix(replySuffix) {
                if now.timeIntervalSince(values.contentModificationDate ?? now) > replyRetention { try? manager.removeItem(at: file) }
                continue
            }
            guard name.hasSuffix(requestSuffix) else { continue }
            let data = (values.fileSize ?? .max) <= ColdOffloadControlRequest.maximumFileBytes ? try? Data(contentsOf: file) : nil
            guard (try? manager.removeItem(at: file)) != nil, let data,
                  let request = try? JSONDecoder().decode(ColdOffloadControlRequest.self, from: data),
                  request.version == ColdOffloadControlRequest.currentVersion, HandoffProposalInbox.isValidID(request.id),
                  name == request.id + requestSuffix, request.expiresAt > now.timeIntervalSince1970 else { continue }
            requests.append(request)
        }
        return requests
    }

    public static func answer(_ reply: ColdOffloadControlReply, directory: URL = directory, manager: FileManager = .default) throws {
        guard HandoffProposalInbox.isValidID(reply.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let file = directory.appendingPathComponent(reply.id + replySuffix)
        try JSONEncoder().encode(reply).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
