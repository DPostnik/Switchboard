import AgentContract
import Darwin
import Foundation

/// Decides which approval requests the coordinator may look at at all. Deterministic and fail-closed: a request is `.red`
/// (only the user answers it) unless every check proves the one narrow class. `.yellow` is a permission to triage, never
/// an answer.
///
/// The file system and git are read before the command runs, so a folder another process swaps afterwards is not seen
/// (time of check, time of use). Classify again immediately before answering; the external boundary limits the rest.
public struct CoordinatorApprovalClassifier: Sendable {
    public enum Verdict: Equatable, Sendable {
        case red(RedReason)
        /// `targets` are the canonical absolute paths the command can delete, each inside an allowed root.
        case yellow(YellowClass, targets: [String])
    }
    public enum YellowClass: String, Sendable {
        /// Y1: `rm` of literal paths in the session's temporary folder, a build cache or the Antigravity scratch folder.
        case tempOrBuildCleanup
    }
    public enum RedReason: String, Sendable, CaseIterable {
        case notAllowableApproval, noMetadata, sandboxBypass, unrestrictedRole, notUnderBoundary, notShell, mcpServer
        case askReason, noCommand, commandTooLong, noWorkingDirectory, denyList, network
        /// The command is not a plain `rm` of literal absolute paths.
        case grammar
        case outsideAllowedRoots, symbolicLink, unreadablePath
        /// The target contains, is or lies in a `.git`, or is too large to prove that it does not.
        case nestedRepository
        case gitUnavailable, notIgnored, trackedFiles, foreignWorktree
    }
    /// Folders of the chat, from the app's own state; never from the request.
    public struct Scope: Equatable, Sendable {
        /// The chat's own checkout: its worktree when it has one, otherwise the project folder.
        public let projectOrWorktree: String
        /// Antigravity's dedicated home; used only for an Antigravity session with a UUID.
        public let antigravityHome: String?
        public init(projectOrWorktree: String, antigravityHome: String? = nil) {
            self.projectOrWorktree = projectOrWorktree; self.antigravityHome = antigravityHome
        }
    }

    static let maximumCommandBytes = 8192
    static let cacheFolders: Set<String> = [".build", ".swiftpm", "node_modules", ".next", ".vite"]
    static let removalFlags: Set<String> = ["-r", "-rf", "-fr", "-f", "-R", "-Rf", "-fR"]
    /// A larger tree is left to the user instead of being searched for nested repositories.
    static let maximumScannedEntries = 200_000

    /// Ignores the user's and the system's git configuration and every program a repository's own configuration can name.
    private static let hardening = ["-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null", "-c", "core.sshCommand=false",
                                    "-c", "core.pager=cat", "-c", "credential.helper="]
    private let git = GitRunner(environment: ["GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_OPTIONAL_LOCKS": "0"])

    public init() {}

    public func classify(_ interaction: AgentInteraction, profile: AgentPermissionProfile, scope: Scope) async -> Verdict {
        do throws(Refusal) {
            let (command, metadata) = try Self.precheck(interaction, profile: profile)
            guard let operands = Self.removalOperands(command) else { throw Refusal(.grammar) }
            let roots = Self.allowedRoots(metadata: metadata, session: interaction.session, scope: scope)
            var targets: [String] = []
            for operand in operands {
                guard let (root, components) = Self.match(operand, roots: roots) else { throw Refusal(.outsideAllowedRoots) }
                let target = try Self.checkedPath(anchor: root.anchor, components: root.fixed + components)
                try Self.refuseNestedRepository(anchor: root.anchor, target: target)
                if root.isProject { try await checkRepository(target: target, root: root.anchor) }
                targets.append(target)
            }
            return .yellow(.tempOrBuildCleanup, targets: targets)
        } catch { return .red(error.reason) }
    }

    /// The checks that read no file and run no git. False means red, so the user can be notified without a wait.
    public static func mayBeYellow(_ interaction: AgentInteraction, profile: AgentPermissionProfile) -> Bool {
        guard let request = try? precheck(interaction, profile: profile) else { return false }
        return removalOperands(request.command) != nil
    }

    private struct Refusal: Error {
        let reason: RedReason
        init(_ reason: RedReason) { self.reason = reason }
    }

    // MARK: Request

    private static func precheck(_ interaction: AgentInteraction, profile: AgentPermissionProfile) throws(Refusal)
        -> (command: String, metadata: AgentApprovalMetadata) {
        guard case .approval(canAllow: true) = interaction.kind else { throw Refusal(.notAllowableApproval) }
        guard let metadata = interaction.approvalMetadata else { throw Refusal(.noMetadata) }
        guard metadata.sandboxBypassRequested == false else { throw Refusal(.sandboxBypass) }
        guard !profile.isUnrestricted, !profile.effective.isUnrestricted else { throw Refusal(.unrestrictedRole) }
        guard metadata.executionMode == .externalBoundary else { throw Refusal(.notUnderBoundary) }
        guard metadata.capability == .shell else { throw Refusal(.notShell) }
        guard metadata.mcpServer == nil else { throw Refusal(.mcpServer) }
        guard let askReason = metadata.askReason, ["roleAsk", "askList"].contains(askReason) else { throw Refusal(.askReason) }
        guard let command = metadata.rawCommand, !command.isEmpty else { throw Refusal(.noCommand) }
        guard command.utf8.count <= maximumCommandBytes else { throw Refusal(.commandTooLong) }
        guard let cwd = metadata.authoritativeWorkingDirectory else { throw Refusal(.noWorkingDirectory) }
        switch AgentCommandPolicy.inspectRestriction(command: command, profile: profile, cwd: cwd, boundary: true,
                                                     temporaryRoot: metadata.sessionTemporaryRoot) {
        case .deny: throw Refusal(.denyList)
        case .network: throw Refusal(.network)
        case .ask, .allow: return (command, metadata)
        }
    }

    // MARK: Grammar

    /// The operands of `rm <flags> [--] <path>…`, optionally several joined with `&&`; nil for anything else. Every word is
    /// from a fixed list or a literal absolute path (unquoted, or single/double-quoted for paths with spaces such as
    /// `Application Support`), so bash and zsh read the line identically to this parser.
    ///
    /// A relative path is refused: Claude's shell keeps the folder of an earlier `cd` and Antigravity passes a folder with
    /// each command, so the session's working directory does not prove where the path points.
    static func removalOperands(_ command: String) -> [String]? {
        var operands: [String] = []
        for part in command.components(separatedBy: "&&") {
            guard let tokens = tokenizeSegment(part), !tokens.isEmpty else { return nil }
            var words = tokens[...]
            guard let first = words.popFirst(), !first.quoted, first.text == "rm" else { return nil }
            let flags = words.prefix { !$0.quoted && removalFlags.contains($0.text) }
            guard !flags.isEmpty else { return nil }
            words = words.dropFirst(flags.count)
            if let next = words.first, !next.quoted, next.text == "--" { words.removeFirst() }
            guard !words.isEmpty else { return nil }
            for word in words {
                guard isLiteralAbsolutePath(word.text, allowSpaces: word.quoted) else { return nil }
                operands.append(word.text)
            }
        }
        return operands
    }

    private struct Token {
        let text: String
        let quoted: Bool
    }

    /// Strict ASCII-space tokenizer admitting only unquoted words or whole-word `'...'` / `"..."` literals.
    /// Rejects adjacent quote concatenation (`'a'b`, `a'b'`), empty quotes, tabs, newlines, and unclosed quotes.
    private static func tokenizeSegment(_ segment: String) -> [Token]? {
        let bytes = Array(segment.utf8)
        var index = 0, tokens: [Token] = []
        while index < bytes.count {
            while index < bytes.count, bytes[index] == UInt8(ascii: " ") { index += 1 }
            guard index < bytes.count else { break }
            let byte = bytes[index]
            if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") {
                let quote = byte
                index += 1
                let start = index
                while index < bytes.count, bytes[index] != quote { index += 1 }
                guard index < bytes.count, index > start else { return nil }
                let end = index
                index += 1
                // Require end-of-segment or space after closing quote (no quote concatenation).
                guard index == bytes.count || bytes[index] == UInt8(ascii: " ") else { return nil }
                guard let text = String(bytes: bytes[start..<end], encoding: .utf8) else { return nil }
                tokens.append(Token(text: text, quoted: true))
            } else {
                let start = index
                while index < bytes.count, bytes[index] != UInt8(ascii: " ") {
                    if bytes[index] == UInt8(ascii: "'") || bytes[index] == UInt8(ascii: "\"") { return nil }
                    index += 1
                }
                guard let text = String(bytes: bytes[start..<index], encoding: .utf8) else { return nil }
                tokens.append(Token(text: text, quoted: false))
            }
        }
        return tokens
    }

    private static func isLiteralAbsolutePath(_ word: String, allowSpaces: Bool) -> Bool {
        guard word.hasPrefix("/"), word.utf8.allSatisfy({ byte in
            switch byte {
            case UInt8(ascii: "A")...UInt8(ascii: "Z"), UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"),
                 UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: "/"), UInt8(ascii: "-"): true
            case UInt8(ascii: " "): allowSpaces
            default: false
            }
        }) else { return false }
        // An empty component is a doubled or a trailing slash; `rm link/` would follow the link.
        return word.dropFirst().split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !["", ".", ".."].contains($0) }
    }

    // MARK: Roots

    private struct Root {
        /// The folder as the app knows it, and its real path. Links in the app's own path are resolved once.
        let written: String
        let anchor: String
        /// Folders below the anchor that an agent could replace with a link, so they are checked like the target itself.
        let fixed: [String]
        var isProject = false
    }

    private static func allowedRoots(metadata: AgentApprovalMetadata, session: AgentSessionReference, scope: Scope) -> [Root] {
        var roots: [Root] = []
        if let temporary = metadata.sessionTemporaryRoot {
            let path = temporary as NSString
            if let root = root(path.deletingLastPathComponent, fixed: [path.lastPathComponent]) { roots.append(root) }
        }
        if let project = root(scope.projectOrWorktree, fixed: [], isProject: true) { roots.append(project) }
        if session.connection.agent == .antigravity, UUID(uuidString: session.nativeID) != nil, let home = scope.antigravityHome,
           let scratch = root(home, fixed: [".gemini", "antigravity-cli", "brain", session.nativeID, "scratch"]) { roots.append(scratch) }
        return roots
    }

    private static func root(_ path: String, fixed: [String], isProject: Bool = false) -> Root? {
        guard path.hasPrefix("/"), let real = realPath(path), real != "/", real != realPath(NSHomeDirectory()) else { return nil }
        return Root(written: path, anchor: real, fixed: fixed, isProject: isProject)
    }

    private static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The allowed root an operand lies in and the path components below that root.
    private static func match(_ operand: String, roots: [Root]) -> (Root, [String])? {
        for root in roots {
            for base in [root.written, root.anchor] {
                let prefix = ([base] + root.fixed).joined(separator: "/") + "/"
                guard operand.hasPrefix(prefix) else { continue }
                let components = operand.dropFirst(prefix.count).split(separator: "/").map(String.init)
                guard let first = components.first, !root.isProject || cacheFolders.contains(first) else { continue }
                return (root, components)
            }
        }
        return nil
    }

    // MARK: File system

    /// The target's path when no existing component below `anchor` is a link. Components after a missing one do not exist.
    private static func checkedPath(anchor: String, components: [String]) throws(Refusal) -> String {
        var path = anchor
        for component in components {
            path += "/" + component
            var info = stat()
            if lstat(path, &info) != 0 {
                guard errno == ENOENT else { throw Refusal(.unreadablePath) }
                break
            }
            guard info.st_mode & S_IFMT != S_IFLNK else { throw Refusal(.symbolicLink) }
        }
        return ([anchor] + components).joined(separator: "/")
    }

    private static func isGitEntry(_ name: Substring) -> Bool { name.lowercased() == ".git" }

    /// Refuses a target inside a repository nested below `anchor`, and a target that contains one.
    private static func refuseNestedRepository(anchor: String, target: String) throws(Refusal) {
        var folder = anchor
        for component in target.dropFirst(anchor.count + 1).split(separator: "/") {
            folder += "/" + component
            var info = stat()
            guard !isGitEntry(component), lstat(folder + "/.git", &info) != 0 else { throw Refusal(.nestedRepository) }
            guard errno == ENOENT || errno == ENOTDIR else { throw Refusal(.unreadablePath) }
        }
        var info = stat()
        guard lstat(target, &info) == 0 else { return }
        guard let name = strdup(target) else { throw Refusal(.unreadablePath) }
        defer { free(name) }
        var paths: [UnsafeMutablePointer<CChar>?] = [name, nil]
        guard let tree = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_NOSTAT, nil) else { throw Refusal(.unreadablePath) }
        defer { fts_close(tree) }
        var scanned = 0
        while true {
            errno = 0
            guard let entry = fts_read(tree) else {
                guard errno == 0 else { throw Refusal(.unreadablePath) }
                return
            }
            switch Int32(entry.pointee.fts_info) {
            case FTS_DNR, FTS_ERR, FTS_NS: throw Refusal(.unreadablePath)
            case FTS_DP: continue
            default: break
            }
            scanned += 1
            let path = String(cString: entry.pointee.fts_path)
            guard scanned <= maximumScannedEntries, !isGitEntry(path[(path.lastIndex(of: "/") ?? path.startIndex)...].dropFirst()) else {
                throw Refusal(.nestedRepository)
            }
        }
    }

    // MARK: Git

    private func run(_ arguments: [String], in directory: String) async throws(Refusal) -> GitRunner.Result {
        do { return try await git.run(Self.hardening + arguments, in: directory) } catch { throw Refusal(.gitUnavailable) }
    }

    /// The target is ignored, holds no tracked file and belongs to the chat's own checkout alone. A project outside git
    /// cannot prove that and stays red.
    private func checkRepository(target: String, root: String) async throws(Refusal) {
        let top = try await run(["rev-parse", "--show-toplevel"], in: root)
        guard top.succeeded, let own = Self.realPath(top.text.trimmingCharacters(in: .newlines)) else { throw Refusal(.gitUnavailable) }

        let list = try await run(["worktree", "list", "--porcelain"], in: root)
        guard list.succeeded else { throw Refusal(.gitUnavailable) }
        let worktrees = GitWorktrees.parseList(list.text).map { Self.realPath($0.path) ?? $0.path }
        func contains(_ outer: String, _ inner: String) -> Bool { inner == outer || inner.hasPrefix(outer + "/") }
        // The innermost checkout around the target must be the chat's own, and no checkout may lie inside the target.
        guard worktrees.filter({ contains($0, target) }).max(by: { $0.utf8.count < $1.utf8.count }) == own,
              !worktrees.contains(where: { contains(target, $0) }) else { throw Refusal(.foreignWorktree) }

        // The case-insensitive volume deletes `Node_Modules` for `node_modules`, so the index is searched the same way.
        let tracked = try await run(["--icase-pathspecs", "ls-files", "-z", "--", target], in: root)
        guard tracked.succeeded else { throw Refusal(.gitUnavailable) }
        guard tracked.output.isEmpty else { throw Refusal(.trackedFiles) }

        let ignored = try await run(["check-ignore", "-q", "--", target], in: root)
        switch ignored.status {
        case 0: return
        case 1: throw Refusal(.notIgnored)
        default: throw Refusal(.gitUnavailable)
        }
    }
}
