import Foundation
import AgentContract

/// Scans a session's dedicated output directory for direct, regular, non-symlink generated image files
/// and builds transcript items / turn attachments shared across Codex and ACP adapters.
/// Never scans subdirectories or project files.
public enum GeneratedImageScanner {
    public static let extensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]

    public static func scan(directory: URL) -> [(url: URL, modified: Date)] {
        let folder = directory.standardizedFileURL
        guard folder.resolvingSymlinksInPath() == folder,
              let files = try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else { return [] }
        return files.compactMap { url -> (url: URL, modified: Date)? in
            guard extensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate else { return nil }
            return (url: url, modified: modified)
        }.sorted { $0.modified == $1.modified ? $0.url.path < $1.url.path : $0.modified < $1.modified }
    }

    public static func item(for url: URL, turn: String?) -> TranscriptItem {
        // URL encoding keeps spaces, parentheses and other Markdown punctuation in a file name unambiguous.
        let label = L10n.text("Созданное изображение", "Generated image")
        var item = TranscriptItem(id: "generated-image:" + url.lastPathComponent, kind: "assistant",
                                  text: "![\(label)](<\(url.absoluteString)>)", phase: "commentary")
        item.turnID = turn
        item.showsAuthor = false
        item.showsCopyControl = false
        return item
    }

    /// Reconciles session generated images into completed turns whose `[startedAt, completedAt]` window matches,
    /// skipping any image already persisted in the turns.
    public static func attach(images: [(url: URL, modified: Date)], to turns: [AgentHistoryTurn]) -> [AgentHistoryTurn] {
        guard !images.isEmpty else { return turns }
        var alreadyAttached = Set(turns.flatMap(\.items).map(\.id))
        return turns.enumerated().map { index, turn in
            guard let timing = turn.timing(fallback: nil), let start = timing.startedAt else { return turn }
            let end = timing.completedAt
            let nextStart = index + 1 < turns.count ? turns[index + 1].timing(fallback: nil)?.startedAt : nil
            let upper = min(end.timeIntervalSince1970 + 1, nextStart?.timeIntervalSince1970 ?? .infinity)
            let additions = images.compactMap { image -> TranscriptItem? in
                let time = image.modified.timeIntervalSince1970
                guard time >= start.timeIntervalSince1970 && time < upper else { return nil }
                let item = Self.item(for: image.url, turn: turn.id)
                guard alreadyAttached.insert(item.id).inserted else { return nil }
                return item
            }
            guard !additions.isEmpty else { return turn }
            return turn.replacingItems(turn.items + additions)
        }
    }
}
