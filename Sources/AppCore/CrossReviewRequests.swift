import Foundation

/// A direct cross-review launch request written by an interactive chat through the app-owned
/// `start_cross_review` MCP tool (channel 3, user decision 2026-12-21).
/// Switchboard validates the request, removes the file once (Invariant 13), and queues a standard
/// `/cross-review` turn in the calling chat upon clean turn completion.
public struct CrossReviewRequest: Codable, Identifiable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maximumTaskBytes = 4_096
    public static let maximumOptionBytes = 128
    public static let maximumEffortBytes = 32
    public static let maximumFileBytes = 16_384
    public static let queueLocalIDPrefix = "cross-review-request:"

    public var version: Int
    public var id: String
    public var sourceChatID: String
    public var task: String
    public var rounds: Int
    public var reviewer: String?
    public var reviewerEffort: String?
    public var author: String?
    public var authorEffort: String?
    public var resume: Bool?
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        sourceChatID: String,
        task: String = "",
        rounds: Int = 2,
        reviewer: String? = nil,
        reviewerEffort: String? = nil,
        author: String? = nil,
        authorEffort: String? = nil,
        resume: Bool? = nil,
        createdAt: Date = Date(),
        version: Int = CrossReviewRequest.currentVersion
    ) {
        self.version = version
        self.id = id
        self.sourceChatID = sourceChatID
        self.task = task
        self.rounds = (1...3).contains(rounds) ? rounds : 2
        self.reviewer = reviewer
        self.reviewerEffort = reviewerEffort
        self.author = author
        self.authorEffort = authorEffort
        self.resume = resume == true ? true : nil
        self.createdAt = createdAt
    }

    public var wantsResume: Bool { resume == true }

    public var queueLocalID: String { Self.queueLocalIDPrefix + id }

    /// Validates a single-token CLI option value (`reviewer`, `author`, effort) so it cannot inject
    /// extra flags or control characters into a `/cross-review` command.
    public static func sanitizedOption(_ raw: String?, maxBytes: Int) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= maxBytes else { return nil }
        let hasInvalidScalar = trimmed.unicodeScalars.contains { scalar in
            scalar.value < 32 || scalar.value == 127 || CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
        guard !hasInvalidScalar else { return nil }
        return trimmed
    }

    /// Validates a task string (allows tabs and newlines, rejects other ASCII control chars).
    public static func sanitizedTask(_ raw: String) -> String? {
        let hasInvalidControl = raw.unicodeScalars.contains { scalar in
            (scalar.value < 32 && scalar.value != 9 && scalar.value != 10 && scalar.value != 13) || scalar.value == 127
        }
        guard !hasInvalidControl else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= maximumTaskBytes else { return nil }
        return trimmed
    }

    /// Builds the canonical `/cross-review` command string for this request, or `nil` if invalid.
    public func commandText() -> String? {
        Self.commandText(
            task: task,
            rounds: rounds,
            reviewer: reviewer,
            reviewerEffort: reviewerEffort,
            author: author,
            authorEffort: authorEffort,
            resume: wantsResume
        )
    }

    public static func commandText(
        task: String,
        rounds: Int,
        reviewer: String? = nil,
        reviewerEffort: String? = nil,
        author: String? = nil,
        authorEffort: String? = nil,
        resume: Bool = false
    ) -> String? {
        guard (1...3).contains(rounds) else { return nil }
        guard let cleanTask = sanitizedTask(task) else { return nil }
        var parts = ["/cross-review"]
        if resume {
            parts.append("--resume")
        } else {
            parts.append("--rounds=\(rounds)")
        }
        if let rawReviewer = reviewer, !rawReviewer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let clean = sanitizedOption(rawReviewer, maxBytes: maximumOptionBytes) else { return nil }
            parts.append("--reviewer=\(clean)")
        }
        if let rawEffort = reviewerEffort, !rawEffort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let clean = sanitizedOption(rawEffort, maxBytes: maximumEffortBytes),
                  let normalized = PlanReview.normalizeEffort(clean) else { return nil }
            parts.append("--reviewer-effort=\(normalized)")
        }
        if let rawAuthor = author, !rawAuthor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let clean = sanitizedOption(rawAuthor, maxBytes: maximumOptionBytes) else { return nil }
            parts.append("--author=\(clean)")
        }
        if let rawAuthorEffort = authorEffort, !rawAuthorEffort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let clean = sanitizedOption(rawAuthorEffort, maxBytes: maximumEffortBytes),
                  let normalized = PlanReview.normalizeEffort(clean) else { return nil }
            parts.append("--author-effort=\(normalized)")
        }
        if !resume && !cleanTask.isEmpty {
            // `--` prevents a task beginning with `--...` from being parsed as command flags.
            parts.append("--")
            parts.append(cleanTask)
        }
        return parts.joined(separator: " ")
    }
}

/// Owner-only folder holding pending `start_cross_review` requests written by `ChatDirectoryRuntime/server.py`
/// (outside every agent sandbox).
public enum CrossReviewRequestInbox {
    public static let directoryName = "cross-review-requests"
    public static var directory: URL { Locations.root.appendingPathComponent(directoryName, isDirectory: true) }

    public static func isValidID(_ id: String) -> Bool {
        HandoffProposalInbox.isValidID(id)
    }

    public static func load(
        state: SavedState,
        chatID: String? = nil,
        directory: URL = directory,
        manager: FileManager = .default
    ) -> [CrossReviewRequest] {
        Perf.recordMainThreadIO("CrossReviewRequestInbox.load")
        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ), entries.contains(where: { $0.pathExtension == "json" }) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let activeChats = Dictionary(
            uniqueKeysWithValues: state.chats
                .filter { !$0.isArchived && !$0.isScheduledRecord && !$0.isWakeupAudit && !$0.isBatchIntegrator && $0.chatSearch != true }
                .map { ($0.id, $0) }
        )
        var loaded: [CrossReviewRequest] = []
        for file in entries where file.pathExtension == "json" {
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
            let stem = file.deletingPathExtension().lastPathComponent
            guard isValidID(stem) else { try? manager.removeItem(at: file); continue }
            if let size = values?.fileSize, size > CrossReviewRequest.maximumFileBytes {
                try? manager.removeItem(at: file); continue
            }
            guard let data = try? Data(contentsOf: file), data.count <= CrossReviewRequest.maximumFileBytes,
                  var request = try? decoder.decode(CrossReviewRequest.self, from: data),
                  request.version == CrossReviewRequest.currentVersion,
                  request.id == stem,
                  activeChats[request.sourceChatID] != nil,
                  (1...3).contains(request.rounds),
                  let cleanTask = CrossReviewRequest.sanitizedTask(request.task) else {
                try? manager.removeItem(at: file); continue
            }
            if let chatID, request.sourceChatID != chatID { continue }
            let cleanReviewer: String?
            if let raw = request.reviewer, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let valid = CrossReviewRequest.sanitizedOption(raw, maxBytes: CrossReviewRequest.maximumOptionBytes) else {
                    try? manager.removeItem(at: file); continue
                }
                cleanReviewer = valid
            } else {
                cleanReviewer = nil
            }
            let cleanReviewerEffort: String?
            if let raw = request.reviewerEffort, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let valid = CrossReviewRequest.sanitizedOption(raw, maxBytes: CrossReviewRequest.maximumEffortBytes),
                      let normalized = PlanReview.normalizeEffort(valid) else {
                    try? manager.removeItem(at: file); continue
                }
                cleanReviewerEffort = normalized
            } else {
                cleanReviewerEffort = nil
            }
            let cleanAuthor: String?
            if let raw = request.author, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let valid = CrossReviewRequest.sanitizedOption(raw, maxBytes: CrossReviewRequest.maximumOptionBytes) else {
                    try? manager.removeItem(at: file); continue
                }
                cleanAuthor = valid
            } else {
                cleanAuthor = nil
            }
            let cleanAuthorEffort: String?
            if let raw = request.authorEffort, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard let valid = CrossReviewRequest.sanitizedOption(raw, maxBytes: CrossReviewRequest.maximumEffortBytes),
                      let normalized = PlanReview.normalizeEffort(valid) else {
                    try? manager.removeItem(at: file); continue
                }
                cleanAuthorEffort = normalized
            } else {
                cleanAuthorEffort = nil
            }
            request.task = cleanTask
            request.reviewer = cleanReviewer
            request.reviewerEffort = cleanReviewerEffort
            request.author = cleanAuthor
            request.authorEffort = cleanAuthorEffort
            request.resume = request.resume == true ? true : nil
            loaded.append(request)
        }
        return loaded.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
    }

    public static func write(
        _ request: CrossReviewRequest,
        directory: URL = directory,
        manager: FileManager = .default
    ) throws {
        guard isValidID(request.id) else { throw CocoaError(.fileWriteInvalidFileName) }
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(request)
        guard data.count <= CrossReviewRequest.maximumFileBytes else { throw CocoaError(.fileWriteUnknown) }
        let temp = directory.appendingPathComponent(".\(request.id).\(UUID().uuidString).tmp")
        let target = directory.appendingPathComponent(request.id + ".json")
        guard manager.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if let handle = try? FileHandle(forWritingTo: temp) {
            try? handle.synchronize()
            try? handle.close()
        }
        guard rename(temp.path, target.path) == 0 else {
            try? manager.removeItem(at: temp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    @discardableResult
    public static func remove(_ id: String, directory: URL = directory, manager: FileManager = .default) -> Bool {
        guard isValidID(id) else { return false }
        let file = directory.appendingPathComponent(id + ".json")
        let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true else { return false }
        do { try manager.removeItem(at: file); return true } catch { return false }
    }

    /// Removes all pending request files for `chatID` (or every file when `chatID == nil`, e.g. on app launch).
    public static func removeAll(for chatID: String? = nil, directory: URL = directory, manager: FileManager = .default) {
        guard let entries = try? manager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for file in entries where file.pathExtension == "json" {
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
            if let chatID {
                guard let data = try? Data(contentsOf: file),
                      let request = try? decoder.decode(CrossReviewRequest.self, from: data),
                      request.sourceChatID == chatID else { continue }
            }
            try? manager.removeItem(at: file)
        }
    }
}
