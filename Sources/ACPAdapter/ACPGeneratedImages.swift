import Foundation
import AgentContract
import ContextCore

/// Session-scoped generated images saved by an ACP agent (such as Antigravity's `image-generator` subagent
/// writing into `<home>/.gemini/antigravity-cli/brain/<sessionID>/`). Only direct regular, non-symlink image files
/// inside the session's own directory are surfaced; subdirectories (such as `scratch/` or `.system_generated/`) and
/// project files are never scanned here.
extension ACPIntegration {
    func generatedImages(sessionID: String) -> [(url: URL, modified: Date)] {
        guard let home, let resolve = profile.generatedImagesDirectory,
              let folder = resolve(home, sessionID)?.standardizedFileURL,
              folder.resolvingSymlinksInPath() == folder,
              let files = try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              ) else { return [] }
        let extensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif"]
        return files.compactMap { url -> (url: URL, modified: Date)? in
            guard extensions.contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let modified = values.contentModificationDate else { return nil }
            return (url: url, modified: modified)
        }.sorted { $0.modified == $1.modified ? $0.url.path < $1.url.path : $0.modified < $1.modified }
    }

    static func generatedImageItem(_ url: URL, turn: String?) -> TranscriptItem {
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
    /// skipping any image already persisted in the session record.
    func attachGeneratedImages(to turns: [AgentHistoryTurn], sessionID: String) -> [AgentHistoryTurn] {
        let images = generatedImages(sessionID: sessionID)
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
                let item = Self.generatedImageItem(image.url, turn: turn.id)
                guard alreadyAttached.insert(item.id).inserted else { return nil }
                return item
            }
            guard !additions.isEmpty else { return turn }
            return turn.replacingItems(turn.items + additions)
        }
    }
}
