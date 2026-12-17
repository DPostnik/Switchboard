import Foundation

/// A task handoff staged by an interactive chat through the app-owned `prepare_handoff` MCP tool (channel 3).
/// Staging never creates a chat, executes code, or grants access; only the user's explicit launch on the card starts the
/// target chat under the target project's own permissions.
public struct HandoffProposal: Codable, Identifiable, Equatable, Sendable {
    public static let currentVersion = 1
    public static let maximumTitleLength = 160
    public static let maximumPromptBytes = 65_536
    public static let maximumFileBytes = 131_072
    public static let maximumPendingPerChat = 10

    public var version: Int
    public var id: String
    public var sourceChatID: String
    public var targetProjectID: UUID
    public var targetProjectName: String
    public var title: String
    public var prompt: String
    public var useWorktree: Bool?
    public var createdAt: Date

    public init(id: String = UUID().uuidString, sourceChatID: String, targetProjectID: UUID, targetProjectName: String,
                title: String, prompt: String, useWorktree: Bool? = nil, createdAt: Date = Date(),
                version: Int = HandoffProposal.currentVersion) {
        self.version = version
        self.id = id
        self.sourceChatID = sourceChatID
        self.targetProjectID = targetProjectID
        self.targetProjectName = targetProjectName
        self.title = title
        self.prompt = prompt
        self.useWorktree = useWorktree
        self.createdAt = createdAt
    }

    public var wantsWorktree: Bool { useWorktree == true }

    /// Builds the first user message for the launched handoff chat, always attaching a `switchboard-chat:<UUID>`
    /// reference to the parent chat so the new agent can look up extra context via `inspect_chat` / `read_messages`.
    public static func resolvedPrompt(prompt: String, sourceChatID: String, sourceChatTitle: String?,
                                      sourceProjectName: String?, language: AppLanguage = L10n.language) -> String {
        let body = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let reference = "switchboard-chat:\(sourceChatID)"
        let title = sourceChatTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = sourceProjectName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let originDetails: String = switch (title, project) {
        case let (t?, p?) where !t.isEmpty && !p.isEmpty:
            L10n.text("из чата «\(t)» (проект: \(p), \(reference))", "from chat “\(t)” (project: \(p), \(reference))", language: language)
        case let (t?, _) where !t.isEmpty:
            L10n.text("из чата «\(t)» (\(reference))", "from chat “\(t)” (\(reference))", language: language)
        case let (_, p?) where !p.isEmpty:
            L10n.text("из проекта \(p) (\(reference))", "from project \(p) (\(reference))", language: language)
        default:
            L10n.text("из чата \(reference)", "from chat \(reference)", language: language)
        }
        let header = L10n.text(
            "Хендофф \(originDetails). Если понадобятся дополнительные детали из родительского чата, используй `inspect_chat` или `read_messages` по этой ссылке.",
            "Handoff \(originDetails). If you need extra context from the parent chat, inspect it with `inspect_chat` or `read_messages` using this reference.",
            language: language
        )
        return header + "\n\n" + body
    }
}

/// Owner-only folder holding staged handoff cards written by `ChatDirectoryRuntime/server.py` (outside every agent sandbox).
public enum HandoffProposalInbox {
    public static let directoryName = "handoff-proposals"
    public static var directory: URL { Locations.root.appendingPathComponent(directoryName, isDirectory: true) }

    public static func isValidID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 80 && !id.hasPrefix(".") && !id.contains("/") && !id.contains("\\") && !id.contains("..")
            && id.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
    }

    public static func load(state: SavedState, directory: URL = directory, manager: FileManager = .default) -> [HandoffProposal] {
        guard let entries = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                                                             options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let activeChats = Dictionary(uniqueKeysWithValues: state.chats.filter { !$0.isArchived && !$0.isScheduledRecord }.map { ($0.id, $0) })
        let projects = Dictionary(uniqueKeysWithValues: state.projects.filter { !$0.isRemoved }.map { ($0.id, $0) })
        var loaded: [HandoffProposal] = []
        for file in entries where file.pathExtension == "json" {
            let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values?.isSymbolicLink != true, values?.isRegularFile == true else { continue }
            let stem = file.deletingPathExtension().lastPathComponent
            guard isValidID(stem) else { try? manager.removeItem(at: file); continue }
            if let size = values?.fileSize, size > HandoffProposal.maximumFileBytes {
                try? manager.removeItem(at: file); continue
            }
            guard let data = try? Data(contentsOf: file), data.count <= HandoffProposal.maximumFileBytes,
                  var proposal = try? decoder.decode(HandoffProposal.self, from: data),
                  proposal.version == HandoffProposal.currentVersion,
                  proposal.id == stem,
                  activeChats[proposal.sourceChatID] != nil,
                  let targetProject = projects[proposal.targetProjectID] else {
                try? manager.removeItem(at: file); continue
            }
            let title = proposal.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let prompt = proposal.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.count <= HandoffProposal.maximumTitleLength,
                  !prompt.isEmpty, prompt.utf8.count <= HandoffProposal.maximumPromptBytes else {
                try? manager.removeItem(at: file); continue
            }
            proposal.title = title
            proposal.prompt = prompt
            proposal.targetProjectName = targetProject.name
            loaded.append(proposal)
        }
        return loaded.sorted { $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt < $1.createdAt }
    }

    @discardableResult
    public static func remove(_ id: String, directory: URL = directory, manager: FileManager = .default) -> Bool {
        guard isValidID(id) else { return false }
        let file = directory.appendingPathComponent(id + ".json")
        let values = try? file.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
        guard values?.isSymbolicLink != true, values?.isRegularFile == true else { return false }
        do { try manager.removeItem(at: file); return true } catch { return false }
    }
}
