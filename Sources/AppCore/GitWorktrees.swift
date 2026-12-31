import Foundation

/// A chat's own git worktree: a separate checkout of the project's repository on its own branch, so the chat's agent
/// edits, builds and commits without touching the project folder or other chats.
public struct ChatWorktree: Codable, Hashable, Sendable {
    /// Top level of the worktree checkout.
    public var path: String
    /// The branch checked out there when the chat started using it; nil for a detached existing worktree.
    public var branch: String?
    /// The project folder's path inside its repository when the project is a subfolder of it; the chat works in the
    /// same subfolder of the checkout. Nil at the repository's top level.
    public var subfolder: String?
    /// Picked from the repository's existing worktrees instead of created for this chat: its branch is never renamed.
    public var existing: Bool?
    /// The one rename of the branch to the chat title's slug was attempted (done or skipped).
    public var branchSettled: Bool?
    /// The warm slot (`WorktreeSlotPool`) this checkout is, or was before `poolDetached`; nil for a worktree of its own.
    public var poolSlotIndex: Int?
    /// Who holds the slot (`SlotOwnerID`).
    public var poolOwnerID: String?
    /// The slot was given back: `path` may belong to another chat now, and the work is on `branch`.
    public var poolDetached: Bool?
    /// When the work of this checkout was published.
    public var shippedAt: Date?

    public init(path: String, branch: String?, subfolder: String? = nil, existing: Bool? = nil) {
        self.path = path; self.branch = branch; self.subfolder = subfolder; self.existing = existing
    }

    /// The folder the chat works in: the checkout, or the project's subfolder inside it.
    public var workingDirectory: String {
        guard let subfolder, !subfolder.isEmpty else { return path }
        return (path as NSString).appendingPathComponent(subfolder)
    }
}

extension Chat {
    /// The single answer to "which folder does this chat work in": its own worktree when it has one, otherwise the
    /// project folder. Engine cwd and permission roots, checkpoints, git status, file links and file reads all use it.
    public func workingDirectory(in project: Project) -> String {
        worktree?.workingDirectory ?? project.path
    }
}

/// Creates, lists, renames and removes chat worktrees. New worktrees live under `root`
/// (`~/.switchboard/worktrees/<project>/<slug>`, no spaces, so agent shell commands and build tools stay safe), and
/// nothing outside `root` is ever removed. Every git call runs once through `GitRunner`; failures carry git's own
/// message and are never retried. Branches are never deleted.
public struct GitWorktrees: Sendable {
    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(AppIdentity.worktreesDirName, isDirectory: true)
    }
    public static let branchPrefix = AppIdentity.worktreeBranchPrefix
    public static let slugLimit = 40

    public struct Failure: LocalizedError, Equatable, Sendable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    public enum Removal: Equatable, Sendable {
        case removed
        /// Git refused because the worktree has changes; it stays on disk.
        case keptWithChanges(String)
        case refused(String)
    }

    public let root: URL
    let git: GitRunner
    let processorCount: @Sendable () -> Int

    public init(root: URL = GitWorktrees.defaultRoot, git: GitRunner = GitRunner(timeout: 120)) {
        self.root = root.standardizedFileURL
        self.git = git
        self.processorCount = { ProcessInfo.processInfo.activeProcessorCount }
    }

    init(root: URL = GitWorktrees.defaultRoot, git: GitRunner = GitRunner(timeout: 120), processorCount: @escaping @Sendable () -> Int) {
        self.root = root.standardizedFileURL
        self.git = git
        self.processorCount = processorCount
    }

    // MARK: Pool slots

    /// The index in `…/slot-<index>`, the folder name of a warm slot (`WorktreeSlotPool`); nil for any other path.
    public static func poolSlotIndex(for path: String) -> Int? {
        let name = URL(fileURLWithPath: path).lastPathComponent
        guard name.hasPrefix("slot-") else { return nil }
        let digits = name.dropFirst("slot-".count)
        return digits.utf8.allSatisfy { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) } ? Int(digits) : nil
    }
    /// Slots are shared one after another, so they are neither offered as existing worktrees nor removed with a chat.
    public static func isPoolSlot(_ path: String) -> Bool { poolSlotIndex(for: path) != nil }

    // MARK: Names

    /// Lowercase ASCII slug: Cyrillic transliterated, other letters stripped of accents, anything else a hyphen;
    /// at most `limit` characters, cut at a hyphen when one is near. Empty when nothing usable remains.
    public static func slug(_ text: String, limit: Int = slugLimit) -> String {
        let latin = transliterate(text.lowercased()).applyingTransform(.stripDiacritics, reverse: false) ?? text
        var result = ""
        for scalar in latin.unicodeScalars {
            if scalar.isASCII, CharacterSet.alphanumerics.contains(scalar) { result.unicodeScalars.append(scalar) }
            else if !result.isEmpty, !result.hasSuffix("-") { result += "-" }
        }
        result = result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        guard result.count > limit else { return result }
        var cut = String(result.prefix(limit))
        if let hyphen = cut.lastIndex(of: "-"), cut.distance(from: cut.startIndex, to: hyphen) >= limit / 2 {
            cut = String(cut[..<hyphen])
        }
        return cut.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    static let cyrillic: [Character: String] = [
        "а": "a", "б": "b", "в": "v", "г": "g", "д": "d", "е": "e", "ё": "e", "ж": "zh", "з": "z", "и": "i", "й": "y",
        "к": "k", "л": "l", "м": "m", "н": "n", "о": "o", "п": "p", "р": "r", "с": "s", "т": "t", "у": "u", "ф": "f",
        "х": "kh", "ц": "ts", "ч": "ch", "ш": "sh", "щ": "shch", "ъ": "", "ы": "y", "ь": "", "э": "e", "ю": "yu", "я": "ya",
        "і": "i", "ї": "yi", "є": "ye", "ґ": "g", "ў": "u",
    ]

    /// Russian (and Ukrainian/Belarusian) letters to Latin; expects lowercase text, leaves other characters alone.
    public static func transliterate(_ text: String) -> String {
        text.map { cyrillic[$0] ?? String($0) }.joined()
    }

    /// A short unique starting name, `chat-<6 hex>`.
    public static func temporarySlug() -> String {
        "chat-" + String(format: "%06x", UInt32.random(in: 0...0xFFFFFF))
    }

    /// `switchboard/<slug>`, or with `-2`, `-3`… when that branch exists.
    public static func uniqueBranch(_ slug: String, existing: Set<String>) -> String {
        let base = branchPrefix + (slug.isEmpty ? "chat" : slug)
        guard existing.contains(base) else { return base }
        var number = 2
        while existing.contains(base + "-\(number)") { number += 1 }
        return base + "-\(number)"
    }

    /// True for a path strictly inside a project folder under `root` (`root/<project>/<name>…`), after resolving
    /// symlinks and `..`; the root and its project folders themselves are never inside.
    public func contains(_ path: String) -> Bool {
        guard path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return false }
        let base = root.resolvingSymlinksInPath().path
        let target = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        guard target.hasPrefix(base + "/") else { return false }
        return target.dropFirst(base.count + 1).split(separator: "/").count >= 2
    }

    // MARK: Git

    func run(_ arguments: [String], in directory: String) async throws(Failure) -> GitRunner.Result {
        do { return try await git.run(arguments, in: directory) } catch {
            switch error {
            case .timedOut: throw Failure(L10n.text("git не ответил вовремя: git \(arguments.first ?? "")", "git timed out: git \(arguments.first ?? "")"))
            case .launch(let message): throw Failure(message)
            case .abandoned(let pid): throw Failure(L10n.text("git \(arguments.first ?? "") не завершился после остановки (PID \(pid))", "git \(arguments.first ?? "") did not exit after kill (PID \(pid))"))
            }
        }
    }

    static func message(_ result: GitRunner.Result, _ command: String) -> String {
        result.errors.isEmpty ? L10n.text("\(command) завершился с кодом \(result.status)", "\(command) exited with status \(result.status)") : result.errors
    }

    func line(_ result: GitRunner.Result) -> String? {
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.succeeded && !text.isEmpty ? text : nil
    }

    func branches(in directory: String) async throws(Failure) -> Set<String> {
        let result = try await run(["for-each-ref", "--format=%(refname:short)", "refs/heads/"], in: directory)
        guard result.succeeded else { throw Failure(Self.message(result, "git for-each-ref")) }
        return Set(result.text.split(separator: "\n").map(String.init))
    }

    /// The repository's top level and the project's path inside it.
    func location(of projectPath: String) async throws(Failure) -> (top: String, subfolder: String?) {
        guard FileManager.default.fileExists(atPath: projectPath) else {
            throw Failure(L10n.text("Папка проекта не найдена: \(projectPath)", "The project folder was not found: \(projectPath)"))
        }
        let result = try await run(["rev-parse", "--show-toplevel"], in: projectPath)
        guard let top = line(result) else {
            throw Failure(result.succeeded ? L10n.text("Папка проекта не в git-репозитории", "The project folder is not in a git repository")
                                           : Self.message(result, "git rev-parse"))
        }
        let resolvedTop = URL(fileURLWithPath: top).resolvingSymlinksInPath().path
        let resolvedProject = URL(fileURLWithPath: projectPath).standardizedFileURL.resolvingSymlinksInPath().path
        let subfolder = resolvedProject.hasPrefix(resolvedTop + "/") ? String(resolvedProject.dropFirst(resolvedTop.count + 1)) : nil
        return (top, subfolder)
    }

    /// `git worktree add -b switchboard/chat-<hex> <root>/<project>/chat-<hex> <base>` once, where base is `baseRef`
    /// (verified as an existing commit) or the project's current branch (or its commit when HEAD is detached).
    /// Throws git's error; nothing is retried.
    public func create(projectPath: String, baseRef: String? = nil) async throws(Failure) -> ChatWorktree {
        let (top, subfolder) = try await location(of: projectPath)
        let base = try await base(baseRef, in: top)
        let (path, slug) = try freePath(top: top, existing: try await branches(in: top))
        let branch = Self.branchPrefix + slug
        let arguments = await worktreeAddArguments(branch: branch, path: path, base: base, in: top)
        let result = try await run(arguments, in: top)
        guard result.succeeded else { throw Failure(Self.message(result, "git worktree add")) }
        return ChatWorktree(path: path, branch: branch, subfolder: subfolder)
    }

    /// A new worktree on the existing `branch`, with its commits.
    func attach(projectPath: String, branch: String) async throws(Failure) -> ChatWorktree {
        let (top, subfolder) = try await location(of: projectPath)
        let (path, _) = try freePath(top: top, existing: try await branches(in: top))
        let result = try await run(await checkoutWorkers(in: top) + ["worktree", "add", path, branch], in: top)
        guard result.succeeded else { throw Failure(Self.message(result, "git worktree add")) }
        return ChatWorktree(path: path, branch: branch, subfolder: subfolder)
    }

    /// `baseRef` once it is verified as an existing commit, else the current branch or commit of `top`.
    func base(_ baseRef: String?, in top: String) async throws(Failure) -> String {
        if let requested = baseRef?.trimmingCharacters(in: .whitespacesAndNewlines), !requested.isEmpty {
            guard !requested.hasPrefix("-"),
                  line(try await run(["rev-parse", "--verify", "--quiet", "\(requested)^{commit}"], in: top)) != nil else {
                throw Failure(L10n.text("Базовая ветка или коммит для worktree не найдены: \(requested)",
                                        "Base branch or commit for the worktree was not found: \(requested)"))
            }
            return requested
        } else {
            let head = try await run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: top)
            if let branch = line(head) { return branch }
            if let commit = line(try await run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: top)) { return commit }
            throw Failure(L10n.text("В репозитории ещё нет коммитов: worktree не из чего создать", "The repository has no commits yet, so there is nothing to create a worktree from"))
        }
    }

    /// `root/<project>`, the folder of all worktrees of the repository at `top`.
    func projectFolder(top: String) -> URL {
        let name = Self.slug(URL(fileURLWithPath: top).lastPathComponent)
        return root.appendingPathComponent(name.isEmpty ? "project" : name, isDirectory: true)
    }

    /// A free random name in the project's folder, which exists afterwards.
    private func freePath(top: String, existing: Set<String>) throws(Failure) -> (path: String, slug: String) {
        let folder = projectFolder(top: top)
        // A random name that is already taken (a branch or a folder) is replaced before git runs, not retried after.
        var slug = Self.temporarySlug()
        for _ in 0..<16 where existing.contains(Self.branchPrefix + slug) || FileManager.default.fileExists(atPath: folder.appendingPathComponent(slug).path) {
            slug = Self.temporarySlug()
        }
        let path = folder.appendingPathComponent(slug).path
        guard !existing.contains(Self.branchPrefix + slug), !FileManager.default.fileExists(atPath: path) else {
            throw Failure(L10n.text("Не удалось подобрать свободное имя для worktree", "Could not find a free name for the worktree"))
        }
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        catch { throw Failure(error.localizedDescription) }
        return (path, slug)
    }

    /// Builds `git worktree add` arguments. On macOS, enables bounded parallel checkout (`checkout.workers=min(cores, 6)`,
    /// validated -27.6% in Wave 0A-2) only when `checkout.workers` is not configured in the repository/user config;
    /// config errors or timeouts fall back cleanly without `-c`.
    func worktreeAddArguments(branch: String, path: String, base: String, in top: String) async -> [String] {
        await checkoutWorkers(in: top) + ["worktree", "add", "-b", branch, path, base]
    }

    /// The `-c` option before a git command that writes a whole checkout; empty when it does not apply.
    func checkoutWorkers(in top: String) async -> [String] {
        #if os(macOS)
        let workers = min(processorCount(), 6)
        guard workers > 1 else { return [] }
        guard let config = try? await run(["config", "--get", "checkout.workers"], in: top),
              config.status == 1 else { return [] }
        return ["-c", "checkout.workers=\(workers)"]
        #else
        return []
        #endif
    }

    /// Resolves `ref` to its commit SHA inside `projectPath`, returning nil if it does not exist or is invalid.
    public func verifyRef(_ ref: String, in projectPath: String) async -> String? {
        let trimmed = ref.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return nil }
        guard let (top, _) = try? await location(of: projectPath),
              let result = try? await run(["rev-parse", "--verify", "--quiet", "\(trimmed)^{commit}"], in: top) else {
            return nil
        }
        return line(result)
    }

    /// Returns whether `commitOrRef` is an ancestor of `targetRef` (`HEAD` by default) in `projectPath`,
    /// or nil if git cannot evaluate the relationship.
    public func isAncestor(_ commitOrRef: String, of targetRef: String = "HEAD", in projectPath: String) async -> Bool? {
        let trimmed = commitOrRef.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = targetRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("-"), !target.isEmpty, !target.hasPrefix("-") else { return nil }
        guard let (top, _) = try? await location(of: projectPath),
              let result = try? await run(["merge-base", "--is-ancestor", trimmed, target], in: top) else {
            return nil
        }
        if result.status == 0 { return true }
        if result.status == 1 { return false }
        return nil
    }

    /// The repository's other worktrees (`git worktree list --porcelain`), for "existing worktree". The project's
    /// own checkout, bare entries and missing folders are left out.
    public func list(projectPath: String) async throws(Failure) -> [ChatWorktree] {
        let (top, subfolder) = try await location(of: projectPath)
        let result = try await run(["worktree", "list", "--porcelain"], in: top)
        guard result.succeeded else { throw Failure(Self.message(result, "git worktree list")) }
        let own = URL(fileURLWithPath: top).resolvingSymlinksInPath().path
        return Self.parseList(result.text).filter { entry in
            !entry.bare && URL(fileURLWithPath: entry.path).resolvingSymlinksInPath().path != own
                && FileManager.default.fileExists(atPath: entry.path)
        }.map { ChatWorktree(path: $0.path, branch: $0.branch, subfolder: subfolder, existing: true) }
    }

    public struct ListEntry: Equatable, Sendable {
        public var path: String
        public var branch: String?
        public var bare = false
    }

    /// Parses `git worktree list --porcelain`: blank-line separated records of `worktree`, `HEAD`, `branch refs/heads/…`,
    /// `detached`, `bare`, `locked`, `prunable` lines.
    public static func parseList(_ text: String) -> [ListEntry] {
        var entries: [ListEntry] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("worktree ") { entries.append(ListEntry(path: String(line.dropFirst("worktree ".count)))) }
            else if line.hasPrefix("branch "), !entries.isEmpty {
                let ref = line.dropFirst("branch ".count)
                entries[entries.count - 1].branch = ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : String(ref)
            } else if line == "bare", !entries.isEmpty { entries[entries.count - 1].bare = true }
        }
        return entries
    }

    /// The one rename of an app-created branch to `switchboard/<title slug>` (`git branch -m` inside the worktree).
    /// Skipped when the worktree was picked rather than created, is already settled, is on another branch now, the
    /// branch has an upstream, or the worktree has unresolved conflicts. Always returns the worktree marked settled;
    /// `problem` carries git's error when the rename itself failed.
    public func settleBranch(_ worktree: ChatWorktree, title: String) async -> (worktree: ChatWorktree, problem: String?) {
        var settled = worktree
        settled.branchSettled = true
        guard worktree.existing != true, worktree.branchSettled != true, let branch = worktree.branch,
              branch.hasPrefix(Self.branchPrefix), FileManager.default.fileExists(atPath: worktree.path) else { return (settled, nil) }
        let slug = Self.slug(title)
        guard !slug.isEmpty else { return (settled, nil) }
        do {
            guard line(try await run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: worktree.path)) == branch,
                  line(try await run(["for-each-ref", "--format=%(upstream)", "refs/heads/" + branch], in: worktree.path)) == nil
            else { return (settled, nil) }
            let status = try await run(["status", "--porcelain=v2", "-z"], in: worktree.path)
            guard status.succeeded else { return (settled, Self.message(status, "git status")) }
            let unmerged = status.output.split(separator: 0).contains { $0.first == UInt8(ascii: "u") && $0.dropFirst().first == UInt8(ascii: " ") }
            guard !unmerged else { return (settled, nil) }
            let target = Self.uniqueBranch(slug, existing: try await branches(in: worktree.path).subtracting([branch]))
            guard target != branch else { return (settled, nil) }
            let result = try await run(["branch", "-m", branch, target], in: worktree.path)
            guard result.succeeded else { return (settled, Self.message(result, "git branch -m")) }
            settled.branch = target
            return (settled, nil)
        } catch {
            return (settled, error.message)
        }
    }

    /// `git worktree remove <path>` once, without `--force`: a worktree with changes stays. Paths outside `root` are
    /// refused before git runs. The branch is kept.
    public func remove(_ worktree: ChatWorktree, projectPath: String) async -> Removal {
        guard !Self.isPoolSlot(worktree.path) else {
            return .refused(L10n.text("Тёплый слот \(worktree.path) общий для чатов и не удаляется",
                                      "The warm slot \(worktree.path) is shared between chats and is not removed"))
        }
        guard contains(worktree.path) else {
            return .refused(L10n.text("Удаляются только worktree приложения в \(root.path); \(worktree.path) оставлен",
                                      "Only the app's own worktrees in \(root.path) are removed; \(worktree.path) was kept"))
        }
        let directory = FileManager.default.fileExists(atPath: projectPath) ? projectPath : worktree.path
        do {
            let result = try await run(["worktree", "remove", worktree.path], in: directory)
            if result.succeeded { return .removed }
            let text = Self.message(result, "git worktree remove")
            if text.contains("modified or untracked files") || text.contains("use --force") {
                return .keptWithChanges(text)
            }
            return .refused(text)
        } catch {
            return .refused(error.message)
        }
    }
}
