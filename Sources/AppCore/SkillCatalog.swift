import Foundation

/// One skill: a folder with a `SKILL.md` whose front matter gives its name and description.
public struct SkillInfo: Sendable, Equatable, Identifiable {
    /// Where the skill comes from (2026-11-27): the user's skill folders or the chat's project (`ProjectSkills`).
    public enum Origin: String, Sendable, Hashable { case user, project, bundled }

    /// The name the agent knows the skill by: the front matter name for a user skill, the folder name for a project one.
    public var name: String
    public var description: String
    /// The skill's folder.
    public var path: String
    public var origin: Origin
    /// Unique across origins, so a user skill and a project skill with one name are both listed.
    public var id: String { origin.rawValue + ":" + name }
    public init(name: String, description: String, path: String, origin: Origin = .user) {
        self.name = name; self.description = description; self.path = path; self.origin = origin
    }
}

/// The user's skills per engine (2026-11-04), read-only. Claude chats load `~/.claude/skills` and the app profile's
/// `skills/` as plugins (`ClaudeSkills`); Codex chats get `~/.codex/skills` as an extra skill root next to its own
/// home. The composer lists the same folders, so the `/` list shows what the agent can load.
public enum SkillCatalog {
    public static var claudeRoots: [URL] {
        [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/skills", isDirectory: true),
         Locations.claudeHome.appendingPathComponent("skills", isDirectory: true)]
    }
    public static var codexRoots: [URL] {
        [FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/skills", isDirectory: true),
         Locations.codexHome.appendingPathComponent("skills", isDirectory: true)]
    }
    /// Global skills under Switchboard's isolated Antigravity `--gemini-dir` (`Switchboard/antigravity/.gemini/config/skills`).
    public static var antigravityRoots: [URL] {
        [Locations.antigravityHome.appendingPathComponent(".gemini/config/skills", isDirectory: true)]
    }

    /// Skill folders under the user's home that every sandboxed chat reads by default.
    public static let sharedSkillSubpaths = [".agents/skills", ".claude/skills", ".codex/skills"]

    /// Real paths of the shared skill folders, then of the folders their direct links point to. A missing folder, a path
    /// that an earlier root covers, and a target that holds or lies in private state (`isSafe`) are skipped.
    public static func sharedSkillReadRoots(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                            manager: FileManager = .default) -> [String] {
        // The missing tail of a path is kept: a parent of a secret folder that does not exist yet is unsafe too.
        func real(_ path: String) -> String {
            if let resolved = ProjectSkills.realPath(path) { return resolved }
            let parent = (path as NSString).deletingLastPathComponent
            guard !parent.isEmpty, parent != path else { return path }
            return (real(parent) as NSString).appendingPathComponent((path as NSString).lastPathComponent)
        }
        let homes = [home.path] + [".claude", ".codex", ".agents"].map { home.appendingPathComponent($0).path }
        let closed = homes.map(real)
        let privateProviderHomes = [".claude", ".codex"].map { real(home.appendingPathComponent($0).path) }
        let allowedProviderSubtrees = [".claude/skills", ".codex/skills"].map { real(home.appendingPathComponent($0).path) }
        let forbidden = ([ExternalSandboxLocations.root.path, Locations.root.path] + ExternalSandboxPlanner.protectedPaths(home: home)).map(real)
        func isSafe(_ resolved: String) -> Bool {
            resolved.hasPrefix("/") && resolved != "/"
                && !closed.contains { ProjectSkills.within($0, resolved) }
                && (!privateProviderHomes.contains { ProjectSkills.within(resolved, $0) }
                    || allowedProviderSubtrees.contains { ProjectSkills.within(resolved, $0) })
                && !forbidden.contains { ProjectSkills.within(resolved, $0) || ProjectSkills.within($0, resolved) }
        }
        var roots: [String] = []
        func add(_ path: String) {
            var isDirectory: ObjCBool = false
            guard manager.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue,
                  let resolved = ProjectSkills.realPath(path), isSafe(resolved),
                  !roots.contains(where: { ProjectSkills.within(resolved, $0) }) else { return }
            roots.append(resolved)
        }
        let folders = sharedSkillSubpaths.map { home.appendingPathComponent($0, isDirectory: true) }
        for folder in folders { add(folder.path) }
        for folder in folders {
            for entry in ((try? manager.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() {
                let child = folder.appendingPathComponent(entry).path
                if (try? manager.destinationOfSymbolicLink(atPath: child)) != nil { add(child) }
            }
        }
        return roots
    }

    /// Skills under the roots, sorted by name; a name in an earlier root hides the same name in a later one.
    /// A folder without `SKILL.md` or without a name is skipped; symbolic links to skill folders are followed.
    public static func scan(_ roots: [URL]) -> [SkillInfo] {
        let manager = FileManager.default
        var seen = Set<String>(), result: [SkillInfo] = []
        for root in roots {
            guard let entries = try? manager.contentsOfDirectory(atPath: root.path) else { continue }
            for entry in entries.sorted() where !entry.hasPrefix(".") {
                let folder = root.appendingPathComponent(entry, isDirectory: true)
                guard let data = manager.contents(atPath: folder.appendingPathComponent("SKILL.md").path) else { continue }
                let header = frontMatter(String(decoding: data.prefix(64 * 1024), as: UTF8.self))
                let name = header.name ?? ""
                guard !name.isEmpty, seen.insert(name).inserted else { continue }
                result.append(SkillInfo(name: name, description: header.description ?? "", path: folder.path))
            }
        }
        return result.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// `name` and `description` of a `---` front matter block; folded (`>`, `|`) and indented continuation lines
    /// join into one line.
    static func frontMatter(_ text: String) -> (name: String?, description: String?) {
        var lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return (nil, nil) }
        lines.removeFirst()
        var values: [String: String] = [:], key: String?
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            if let first = line.first, first == " " || first == "\t" {
                guard let key else { continue }
                let part = line.trimmingCharacters(in: .whitespaces)
                values[key] = values[key].map { $0.isEmpty ? part : $0 + " " + part } ?? part
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { key = nil; continue }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces)
            var value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if [">", "|", ">-", "|-"].contains(value) { value = "" }
            if value.count >= 2, let quote = value.first, quote == "\"" || quote == "'", value.last == quote {
                value = String(value.dropFirst().dropLast())
            }
            key = name; values[name] = value
        }
        return (values["name"], values["description"])
    }
}
