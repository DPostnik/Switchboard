import Foundation

/// One `configure_auto_archive` call, written by `ChatDirectoryRuntime/auto_archive.py`. Without a value it only reads the setting.
public struct AutoArchiveControlRequest: Codable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maximumFileBytes = 4096
    public var version = currentVersion
    public var id: String
    public var sourceChatID: String
    public var enabled: Bool?
    /// `AutoArchiveTimeout.rawValue`.
    public var timeoutMinutes: Int?
    /// Unix time after which the tool no longer waits for the answer.
    public var expiresAt: Double

    public init(id: String, sourceChatID: String, enabled: Bool? = nil, timeoutMinutes: Int? = nil, expiresAt: Double) {
        self.id = id; self.sourceChatID = sourceChatID; self.enabled = enabled; self.timeoutMinutes = timeoutMinutes; self.expiresAt = expiresAt
    }
}

/// The answer always has the setting as it is after the request.
public struct AutoArchiveControlReply: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Sendable {
        case done
        /// The request only read the setting, or the setting already had these values.
        case unchanged
        /// Nothing was done; `message` has the reason.
        case refused
    }
    public var version = AutoArchiveControlRequest.currentVersion
    public var id: String
    public var status: Status
    public var message: String
    public var enabled: Bool
    public var timeoutMinutes: Int
    public var timeoutLabel: String

    public init(id: String, status: Status, message: String, enabled: Bool, timeout: AutoArchiveTimeout) {
        self.id = id; self.status = status; self.message = message; self.enabled = enabled
        timeoutMinutes = timeout.rawValue; timeoutLabel = timeout.title()
    }
}

/// Owner-only folder with the auto-archive requests and the app's answers, outside every agent sandbox.
public enum AutoArchiveControlInbox {
    public static let directoryName = "auto-archive-control-requests"
    public static var directory: URL { Locations.root.appendingPathComponent(directoryName, isDirectory: true) }
    static let requestSuffix = ".request.json", replySuffix = ".response.json"
    /// The tool removes the answer it reads; an answer nobody waited for goes after this time.
    static let replyRetention: TimeInterval = 3600

    /// Takes the waiting requests. Each file is removed before its request is acted on, so a request never runs twice;
    /// the tool that can still remove its own file knows that nothing was done.
    public static func take(directory: URL = directory, now: Date = Date(), manager: FileManager = .default) -> [AutoArchiveControlRequest] {
        Perf.recordMainThreadIO("AutoArchiveControlInbox.take")
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true,
              let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return [] }
        var requests: [AutoArchiveControlRequest] = []
        for file in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            let name = file.lastPathComponent
            if name.hasSuffix(replySuffix) {
                if now.timeIntervalSince(values.contentModificationDate ?? now) > replyRetention { try? manager.removeItem(at: file) }
                continue
            }
            guard name.hasSuffix(requestSuffix) else { continue }
            let data = (values.fileSize ?? .max) <= AutoArchiveControlRequest.maximumFileBytes ? try? Data(contentsOf: file) : nil
            guard (try? manager.removeItem(at: file)) != nil, let data,
                  let request = try? JSONDecoder().decode(AutoArchiveControlRequest.self, from: data),
                  request.version == AutoArchiveControlRequest.currentVersion, HandoffProposalInbox.isValidID(request.id),
                  name == request.id + requestSuffix, request.expiresAt > now.timeIntervalSince1970 else { continue }
            requests.append(request)
        }
        return requests
    }

    public static func answer(_ reply: AutoArchiveControlReply, directory: URL = directory, manager: FileManager = .default) throws {
        guard HandoffProposalInbox.isValidID(reply.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        let file = directory.appendingPathComponent(reply.id + replySuffix)
        try JSONEncoder().encode(reply).write(to: file, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
}
