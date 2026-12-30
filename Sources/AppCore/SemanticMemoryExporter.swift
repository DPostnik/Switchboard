import Foundation
import CryptoKit
import AgentContract

/// Exports completed Switchboard chat transcripts (`AgentTranscriptSnapshot`) across Claude Code, Codex,
/// and Antigravity into `funes-jsonl` (`.funes.jsonl`) files per isolated scope.
///
/// Design invariants:
/// - Excludes external `~/.claude` / `~/.codex` sessions (MVP locked decision #3).
/// - Redacts credentials via `CodingWorkerRedaction.redact` before writing to disk.
/// - Strips Switchboard-internal wrappers and coordinator notes.
/// - Uses colon-free `session_id` and deterministic `turn_uuid` + dense `seq` per `docs/funes-jsonl.md`.
/// - Writes atomically via a `.tmp` sibling (never `.jsonl`) before renaming into place.
public enum SemanticMemoryExporter {
    public static let maxBlockCharacters = 16_000

    public struct ChatSource: Sendable, Equatable {
        public let chatID: String
        public let projectID: UUID
        public let projectPath: String
        public let scopeDirectory: String
        public let harness: String
        public let updatedAt: Date
        public let transcriptData: Data

        public init(chatID: String, projectID: UUID, projectPath: String, scopeDirectory: String,
                    harness: String, updatedAt: Date, transcriptData: Data) {
            self.chatID = chatID
            self.projectID = projectID
            self.projectPath = projectPath
            self.scopeDirectory = scopeDirectory
            self.harness = harness
            self.updatedAt = updatedAt
            self.transcriptData = transcriptData
        }
    }

    public struct FunesBlock: Codable, Equatable, Sendable {
        public let block_type: String
        public let text: String
        public let tool_name: String?
        public let tool_use_id: String?

        public init(block_type: String, text: String, tool_name: String? = nil, tool_use_id: String? = nil) {
            self.block_type = block_type
            self.text = text
            self.tool_name = tool_name
            self.tool_use_id = tool_use_id
        }
    }

    public struct FunesTurn: Codable, Equatable, Sendable {
        public let format: Int
        public let session_id: String
        public let turn_uuid: String
        public let seq: Int
        public let ts: String
        public let role: String
        public let harness: String
        public let cwd: String?
        public let blocks: [FunesBlock]
    }

    public struct Watermark: Codable, Equatable, Sendable {
        public let scopeDirectory: String
        public let updatedAt: Double
        public let contentHash: String
    }

    public struct ExportSummary: Equatable, Sendable {
        public var exportedScopes: Set<String> = []
        /// Active scopes that still need a successful index run, including ones an earlier run deferred or failed.
        public var pendingScopes: Set<String> = []
        public var exportedChats: Int = 0
        public var skippedChats: Int = 0
        public var removedChats: Int = 0
    }

    /// Normalizes a Switchboard connection / agent label to a valid `funes` harness identifier
    /// (lowercase letters, digits, `-` or `_`).
    public static func normalizedHarness(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("claude") { return "claude" }
        if lower.contains("codex") || lower.contains("openai") { return "codex" }
        if lower.contains("antigravity") || lower.contains("gemini") || lower.contains("acp") { return "antigravity" }
        let cleaned = lower.map { ch -> Character in
            (ch.isASCII && (ch.isLetter || ch.isNumber || ch == "-" || ch == "_")) ? ch : "-"
        }
        let joined = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return joined.isEmpty ? "switchboard" : joined
    }

    /// Colon-free, stable session ID for `funes-jsonl`.
    public static func sanitizedSessionID(_ chatID: String) -> String {
        let cleaned = chatID.replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return "sb-\(cleaned.isEmpty ? "unknown" : cleaned)"
    }

    /// Strips Switchboard-injected system notes and untrusted-data wrapper tags from exported text.
    public static func sanitizeText(_ raw: String) -> String {
        var text = raw
        // Strip Switchboard coordinator notes and untrusted wrapper headers if present.
        let wrapperPrefixes = [
            "[Switchboard: message from the Overview coordinator.",
            "<previous-step-report-",
            "<coding-worker-report-",
        ]
        for prefix in wrapperPrefixes where text.hasPrefix(prefix) {
            if let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
            }
        }
        text = CodingWorkerRedaction.redact(text)
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.count > maxBlockCharacters {
            text = String(text.prefix(maxBlockCharacters)) + "\n[truncated]"
        }
        return text
    }

    /// Converts an `AgentTranscriptSnapshot` into `funes-jsonl` turns.
    public static func buildTurns(
        snapshot: AgentTranscriptSnapshot,
        chatID: String,
        projectPath: String,
        harness: String,
        fallbackDate: Date
    ) -> [FunesTurn] {
        let sessionID = sanitizedSessionID(chatID)
        let normHarness = normalizedHarness(harness)
        let cwd = projectPath.isEmpty ? nil : projectPath
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        iso.timeZone = TimeZone(secondsFromGMT: 0)

        var turns: [FunesTurn] = []
        var seq = 0
        for item in snapshot.items {
            guard item.kind == .user || item.kind == .assistant || item.kind == .tool else { continue }
            let cleaned = sanitizeText(item.text)
            guard !cleaned.isEmpty else { continue }

            let role: String
            let blockType: String
            switch item.kind {
            case .user:
                role = "user"
                blockType = "text"
            case .assistant:
                role = "assistant"
                blockType = "text"
            case .tool:
                role = "tool"
                blockType = "tool_result"
            case .activity:
                continue
            }

            let date = item.presentation?.timing?.completedAt ?? snapshot.capturedAt
            let effectiveDate = date.timeIntervalSince1970 > 0 ? date : fallbackDate
            let ts = iso.string(from: effectiveDate)
            let rawID = item.id.replacingOccurrences(of: ":", with: "-")
            let turnUUID = rawID.isEmpty ? "t-\(seq)" : "t-\(seq)-\(rawID.prefix(48))"
            let block = FunesBlock(block_type: blockType, text: cleaned)
            turns.append(FunesTurn(
                format: 1,
                session_id: sessionID,
                turn_uuid: turnUUID,
                seq: seq,
                ts: ts,
                role: role,
                harness: normHarness,
                cwd: cwd,
                blocks: [block]
            ))
            seq += 1
        }
        return turns
    }

    /// Serializes turns as line-delimited JSON (`.funes.jsonl`).
    public static func encodeJSONL(_ turns: [FunesTurn]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var output = Data()
        for turn in turns {
            output.append(try encoder.encode(turn))
            output.append(0x0A)
        }
        return output
    }

    /// Whether the chat was exported to this scope since its last change, so its transcript need not be read again.
    public static func isCurrent(_ mark: Watermark?, scopeDirectory: String, updatedAt: Date) -> Bool {
        mark?.scopeDirectory == scopeDirectory && mark?.updatedAt == updatedAt.timeIntervalSince1970
    }

    /// Incrementally exports changed chats to their scope's `exports/` directory and removes stale exports
    /// for chats that were deleted or moved to a different scope. `unchanged` maps chats the caller did not read, because
    /// their watermark is current (`isCurrent`), to their scope.
    public static func sync(sources: [ChatSource], unchanged: [String: String] = [:], paths: SemanticMemoryPaths) throws -> ExportSummary {
        let fm = FileManager.default
        try fm.createDirectory(at: paths.root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var watermarks = loadWatermarks(at: paths.watermarksURL)
        var summary = ExportSummary()
        let activeIDs = Set(sources.map(\.chatID)).union(unchanged.keys)
        let decoder = JSONDecoder()

        for source in sources {
            let contentHash = SHA256.hash(data: source.transcriptData).map { String(format: "%02x", $0) }.joined()
            if let existing = watermarks[source.chatID],
               existing.scopeDirectory == source.scopeDirectory,
               existing.contentHash == contentHash {
                watermarks[source.chatID] = Watermark(scopeDirectory: existing.scopeDirectory,
                                                      updatedAt: source.updatedAt.timeIntervalSince1970, contentHash: contentHash)
                summary.skippedChats += 1
                continue
            }
            // If the project moved scopes, remove the old export file so scopes stay strictly isolated.
            if let existing = watermarks[source.chatID], existing.scopeDirectory != source.scopeDirectory {
                let oldFile = paths.exportFile(directoryName: existing.scopeDirectory, chatID: source.chatID)
                try? fm.removeItem(at: oldFile)
            }
            guard let snapshot = try? decoder.decode(AgentTranscriptSnapshot.self, from: source.transcriptData),
                  snapshot.version == AgentTranscriptSnapshot.schemaVersion else {
                summary.skippedChats += 1
                continue
            }
            let turns = buildTurns(
                snapshot: snapshot,
                chatID: source.chatID,
                projectPath: source.projectPath,
                harness: source.harness,
                fallbackDate: source.updatedAt
            )
            guard !turns.isEmpty else {
                summary.skippedChats += 1
                continue
            }
            let jsonlData = try encodeJSONL(turns)
            let exportsDir = paths.exportsDirectory(directoryName: source.scopeDirectory)
            try fm.createDirectory(at: exportsDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let finalURL = paths.exportFile(directoryName: source.scopeDirectory, chatID: source.chatID)
            // Temp name MUST NOT end in `.jsonl` (per funes-jsonl.md).
            let tempURL = exportsDir.appendingPathComponent(".\(UUID().uuidString).tmp")
            try jsonlData.write(to: tempURL, options: .atomic)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
            _ = try fm.replaceItemAt(finalURL, withItemAt: tempURL)
            // Written before the watermark: a watermark alone would hide this export from every later index run.
            try Data(UUID().uuidString.utf8).write(
                to: paths.pendingIndexMarker(directoryName: source.scopeDirectory), options: .atomic)

            watermarks[source.chatID] = Watermark(
                scopeDirectory: source.scopeDirectory,
                updatedAt: source.updatedAt.timeIntervalSince1970,
                contentHash: contentHash
            )
            summary.exportedScopes.insert(source.scopeDirectory)
            summary.exportedChats += 1
        }

        // Remove watermarks & export files for chats no longer present or whose project turned semantic memory off.
        for (chatID, mark) in watermarks where !activeIDs.contains(chatID) {
            let staleURL = paths.exportFile(directoryName: mark.scopeDirectory, chatID: chatID)
            try? fm.removeItem(at: staleURL)
            watermarks.removeValue(forKey: chatID)
            summary.removedChats += 1
        }

        try saveWatermarks(watermarks, at: paths.watermarksURL)
        summary.pendingScopes = Set(sources.map(\.scopeDirectory)).union(unchanged.values).filter { scope in
            fm.fileExists(atPath: paths.pendingIndexMarker(directoryName: scope).path)
                || (fm.fileExists(atPath: paths.exportsDirectory(directoryName: scope).path) && !paths.hasIndex(directoryName: scope))
        }
        return summary
    }

    public static func loadWatermarks(at url: URL) -> [String: Watermark] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: Watermark].self, from: data) else { return [:] }
        return decoded
    }

    public static func saveWatermarks(_ watermarks: [String: Watermark], at url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(watermarks)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
