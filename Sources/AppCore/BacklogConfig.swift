import Foundation
import AgentContract

/// User-configured central backlog repository/hub (Settings → Advanced → Backlog).
/// Never modified by agents; passed to `ChatDirectoryRuntime/server.py` outside the sandbox (Channel 3).
public struct BacklogHubConfig: Codable, Hashable, Sendable {
    /// Canonical absolute path to the central backlog repository or folder.
    public var hubPath: String
    /// Relative path inside `hubPath` to the main backlog Markdown file (e.g. `wiki/backlog.md` or `BACKLOG.md`).
    public var backlogFile: String
    /// Optional relative path inside `hubPath` to the cross-repo inbox folder (e.g. `inbox`).
    /// When set and present, cross-project writes create `mode: send` notes instead of editing `backlogFile` directly.
    public var inboxFolder: String?

    public init(hubPath: String, backlogFile: String = BacklogHub.defaultBacklogFile, inboxFolder: String? = nil) {
        self.hubPath = hubPath
        self.backlogFile = backlogFile
        self.inboxFolder = inboxFolder
    }
}

/// Validation, defaults and role checks for app-owned backlog tools (`list_backlog`, `add_backlog_item`, `close_backlog_item`).
public enum BacklogHub {
    public static let defaultBacklogFile = "BACKLOG.md"
    /// Fixed allowlist of relative local backlog files auto-discovered inside a chat's project root.
    public static let localCandidates: [String] = [
        "BACKLOG.md", "backlog.md", "docs/backlog.md", "docs/BACKLOG.md",
        "TODO.md", "todo.md", "docs/TODO.md", "docs/todo.md",
    ]
    /// Ordered candidates checked when the user selects a central hub folder in Settings.
    public static let hubFileCandidates: [String] = [
        "wiki/backlog.md", "BACKLOG.md", "docs/backlog.md", "backlog.md",
    ]

    public enum Refusal: Error, Equatable, Sendable {
        case hubPath(SharedRoots.Refusal)
        case invalidBacklogFile
        case invalidInboxFolder

        public func message(_ path: String, language: AppLanguage = L10n.language) -> String {
            switch self {
            case .hubPath(let reason):
                return reason.message(path, language: language)
            case .invalidBacklogFile:
                return L10n.text(
                    "Укажи относительный путь к файлу бэклога внутри папки хаба (без `..`, начального `/` и скрытых служебных каталогов).",
                    "Enter a relative path to the backlog file inside the hub folder (no `..`, leading `/`, or reserved folders).",
                    language: language
                )
            case .invalidInboxFolder:
                return L10n.text(
                    "Путь к папке inbox должен быть относительным внутри папки хаба (без `..`, начального `/` и `.git`). Оставь пустым для прямой записи.",
                    "The inbox folder path must be relative inside the hub folder (no `..`, leading `/`, or `.git`). Leave blank for direct edits.",
                    language: language
                )
            }
        }
    }

    /// Validates and canonicalizes a hub configuration; rejects unsafe roots and escaping relative paths.
    public static func validate(_ config: BacklogHubConfig, home: String = NSHomeDirectory(),
                                dataRoots: [String]? = nil) -> Result<BacklogHubConfig, Refusal> {
        let canonicalHub = SharedRoots.canonical(config.hubPath, home: home)
        if let rootRefusal = SharedRoots.refusal(canonicalHub, home: home, dataRoots: dataRoots) {
            return .failure(.hubPath(rootRefusal))
        }
        guard let normalizedFile = sanitizeRelativePath(config.backlogFile, allowEmpty: false, requireFile: true) else {
            return .failure(.invalidBacklogFile)
        }
        let normalizedInbox: String?
        if let rawInbox = config.inboxFolder {
            let trimmed = rawInbox.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                normalizedInbox = nil
            } else if let clean = sanitizeRelativePath(trimmed, allowEmpty: false, requireFile: false) {
                normalizedInbox = clean
            } else {
                return .failure(.invalidInboxFolder)
            }
        } else {
            normalizedInbox = nil
        }
        return .success(BacklogHubConfig(hubPath: canonicalHub, backlogFile: normalizedFile, inboxFolder: normalizedInbox))
    }

    /// Returns the canonical config when valid, or nil if absent or refused.
    public static func usable(_ config: BacklogHubConfig?, home: String = NSHomeDirectory(),
                              dataRoots: [String]? = nil) -> BacklogHubConfig? {
        guard let config else { return nil }
        if case .success(let valid) = validate(config, home: home, dataRoots: dataRoots) { return valid }
        return nil
    }

    /// Detects sensible default `backlogFile` and `inboxFolder` for a user-chosen hub folder.
    public static func detectDefaults(for hubPath: String, home: String = NSHomeDirectory(),
                                      manager: FileManager = .default) -> BacklogHubConfig {
        let canonicalHub = SharedRoots.canonical(hubPath, home: home)
        let root = URL(fileURLWithPath: canonicalHub, isDirectory: true)
        var detectedFile = defaultBacklogFile
        for candidate in hubFileCandidates {
            var isDir: ObjCBool = false
            let url = root.appendingPathComponent(candidate)
            if manager.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue {
                detectedFile = candidate
                break
            }
        }
        var isInboxDir: ObjCBool = false
        let inboxURL = root.appendingPathComponent("inbox", isDirectory: true)
        let detectedInbox = manager.fileExists(atPath: inboxURL.path, isDirectory: &isInboxDir) && isInboxDir.boolValue ? "inbox" : nil
        return BacklogHubConfig(hubPath: canonicalHub, backlogFile: detectedFile, inboxFolder: detectedInbox)
    }

    /// Whether a role may call `add_backlog_item` and `close_backlog_item`. Read-only roles (`Reader`) only get
    /// `list_backlog`, except the Overview coordinator: it records ideas through these tools and has no file writes.
    public static func allowsWrites(_ profile: AgentPermissionProfile, coordinator: Bool = false) -> Bool {
        if coordinator { return true }
        return switch profile.effective.filesystem {
        case .readOnly: false
        case .project, .unrestricted: true
        }
    }

    /// Validates a clean, slash-separated relative path confined inside the hub folder.
    static func sanitizeRelativePath(_ raw: String, allowEmpty: Bool, requireFile: Bool) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return allowEmpty ? "" : nil }
        guard trimmed.utf8.count <= 240,
              !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~"),
              !trimmed.contains("\\"), !trimmed.contains("\0"),
              !trimmed.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.isEmpty else { return nil }
        var clean: [String] = []
        for segment in segments {
            guard !segment.isEmpty, segment != ".", segment != "..",
                  segment != ".git", !segment.hasPrefix(".env") else { return nil }
            clean.append(segment)
        }
        let joined = clean.joined(separator: "/")
        if requireFile {
            let lower = clean.last!.lowercased()
            guard lower.hasSuffix(".md") || lower.hasSuffix(".txt") else { return nil }
        }
        return joined
    }
}
