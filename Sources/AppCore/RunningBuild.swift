import Foundation

/// Whether the running build contains the app code that is in `main`. Only commits are compared; uncommitted edits are
/// ignored. Nothing here builds, installs or restarts.
public enum RunningBuild {
    /// The inputs of `scripts/build-app.sh`, the same list as `is_app_code` in `scripts/verify-project.py`
    /// (`RunningBuildTests` compares them).
    static let appCodeFolders = ["Sources", "Assets", "BrowserRuntime", "ChatDirectoryRuntime", "FunesRuntime", "MailRuntime", "NonoRuntime",
                                 "SandboxRuntime", "UserChromeExtension", "UserChromeRuntime", "WatchdogRuntime", "Skills",
                                 ".agents/skills/cross-review"]
    static let appCodeFiles: Set<String> = ["Package.swift", "Package.resolved", "VERSION", "app-identity.json",
                                            "ChatDirectoryRuntime/host_locks.py", "ChatDirectoryRuntime/host_resources.py",
                                            "guides/permissions/protected-paths.json", "scripts/app-version.py",
                                            "scripts/app_identity.py", "scripts/build-app.sh",
                                            "scripts/build-icon.sh", "scripts/prepare-nono.py", "scripts/swift-task.py"]

    /// Whether a repo-relative path changes the built app. Docs and tests inside the runtime folders do not.
    public static func isAppCode(_ path: String) -> Bool {
        if appCodeFiles.contains(path) { return true }
        let name = path.split(separator: "/").last ?? ""
        return appCodeFolders.contains { path.hasPrefix($0 + "/") }
            && name != "README.md" && !(name.hasPrefix("test_") && name.hasSuffix(".py")) && !name.hasSuffix(".test.js")
    }

    public enum Comparison: Equatable, Sendable {
        /// The build has uncommitted changes, or git cannot compare its commit with `main`.
        case unknown
        case current
        /// Commits on `main` with app code that the build does not contain, newest first.
        case behind([String])
    }

    /// The commit at the tip of the local `main`, or nil when there is none.
    public static func mainTip(repository: String, runner: GitRunner = GitRunner()) async throws(GitRunner.Failure) -> String? {
        try await line(["rev-parse", "--verify", "--quiet", "refs/heads/main^{commit}"], repository, runner)
    }

    /// The directory that holds the refs, shared by all worktrees of the repository. Absolute; nil outside a repository.
    public static func gitCommonDirectory(repository: String, runner: GitRunner = GitRunner()) async throws(GitRunner.Failure) -> String? {
        try await line(["rev-parse", "--path-format=absolute", "--git-common-dir"], repository, runner)
            .map { URL(fileURLWithPath: $0).standardizedFileURL.path }
    }

    /// Commits reachable from `new` but not from `old`; empty when git cannot tell.
    public static func commits(from old: String, to new: String, repository: String,
                               runner: GitRunner = GitRunner()) async throws(GitRunner.Failure) -> Set<String> {
        guard isCommitID(old), isCommitID(new) else { return [] }
        let result = try await runner.run(["rev-list", "\(old)..\(new)", "--"], in: repository)
        return result.succeeded ? Set(result.text.split(separator: "\n").map(String.init)) : []
    }

    /// A build from the verification queue has a snapshot commit that is not in the history of `main`, so ancestry alone
    /// cannot answer. The build is behind only by files that `main` changed after the common ancestor and that still differ.
    public static func compare(commit: String?, dirty: Bool, tip: String, repository: String,
                               runner: GitRunner = GitRunner()) async throws(GitRunner.Failure) -> Comparison {
        guard let commit, !dirty, isCommitID(commit), isCommitID(tip),
              let base = try await line(["merge-base", commit, tip], repository, runner),
              let tree = try await line(["show", "-s", "--format=%T", commit, "--"], repository, runner) else { return .unknown }
        if base == tip { return .current }
        let quoting = ["-c", "core.quotePath=false"]
        let differing = try await runner.run(quoting + ["diff", "--name-only", "--no-renames", commit, tip, "--"], in: repository)
        guard differing.succeeded else { return .unknown }
        let log = try await runner.run(quoting + ["log", "--first-parent", "--diff-merges=first-parent", "--name-only", "--no-renames",
                                                  "--format=%x01%H %T", "\(base)..\(tip)", "--"], in: repository)
        guard log.succeeded else { return .unknown }
        let missing = missingCommits(log: log.text, buildTree: tree, differing: Set(differing.text.split(separator: "\n").map(String.init)))
        return missing.isEmpty ? .current : .behind(missing)
    }

    /// Whether `base` has everything that the build of `commit` has, so a build of `base` takes nothing away. A snapshot commit of the
    /// queue is never in the history of `main`; there one commit up to `base` must hold the app code that the snapshot changed.
    /// False when git cannot tell.
    public static func isContained(commit: String, in base: String, repository: String, runner: GitRunner = GitRunner()) async -> Bool {
        guard isCommitID(commit), isCommitID(base), let ancestor = try? await line(["merge-base", commit, base], repository, runner),
              let changed = try? await runner.run(["diff", "--name-only", "--no-renames", "-z", ancestor, commit, "--"], in: repository), changed.succeeded else { return false }
        let files = changed.text.split(separator: "\0").map(String.init).filter(isAppCode)
        guard !files.isEmpty else { return true }
        guard let later = try? await runner.run(["rev-list", "--first-parent", "--reverse", "\(ancestor)..\(base)", "--"], in: repository), later.succeeded else { return false }
        // shortcut: the 50 commits after the common ancestor; a snapshot is published on top of its own base, so its commit is among the first.
        for candidate in later.text.split(separator: "\n").prefix(50) {
            guard let same = try? await runner.run(["--literal-pathspecs", "diff", "--quiet", commit, String(candidate), "--"] + files, in: repository) else { return false }
            if same.status == 0 { return true }
        }
        return false
    }

    /// `log`: entries newest first, each "\u{1}<commit> <tree>" and then its files. Reading stops at the commit with the
    /// build's own tree: that commit and everything before it are in the build.
    static func missingCommits(log: String, buildTree: String, differing: Set<String>) -> [String] {
        var missing: [String] = []
        for entry in log.split(separator: "\u{1}") {
            let lines = entry.split(separator: "\n").map(String.init)
            guard let header = lines.first?.split(separator: " "), header.count == 2 else { continue }
            if header[1] == buildTree { break }
            if lines.dropFirst().contains(where: { isAppCode($0) && differing.contains($0) }) { missing.append(String(header[0])) }
        }
        return missing
    }

    private static func line(_ arguments: [String], _ repository: String, _ runner: GitRunner) async throws(GitRunner.Failure) -> String? {
        let result = try await runner.run(arguments, in: repository)
        let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.succeeded && !text.isEmpty ? text : nil
    }
    private static func isCommitID(_ value: String) -> Bool {
        (7...40).contains(value.count) && value.allSatisfy { $0.isASCII && $0.isHexDigit }
    }
}

/// Finds the chat that moved `main` past the running build and wakes it at most once per `main` tip. Persisted, so an app
/// restart neither repeats a wake nor forgets a chat that was still busy.
public struct RunningBuildMemory: Codable, Equatable, Sendable {
    /// A new commit whose chat is not known yet.
    struct Move: Codable, Equatable, Sendable {
        let commit: String
        /// Chats that were working when the commit appeared and could have made it.
        let activeChats: [String]
        /// When the app saw the commit on `main`; nil in memory saved by an older app.
        var observedAt: Date?
    }
    public struct Owner: Codable, Equatable, Sendable {
        public let commit: String
        public let chatID: String
        /// When the app saw the commit on `main`. The commit's own date can be much older, for example after a rebase.
        public let observedAt: Date?
        public init(commit: String, chatID: String, observedAt: Date? = nil) {
            self.commit = commit; self.chatID = chatID; self.observedAt = observedAt
        }
    }
    /// The queue's record of who published a commit.
    public enum Record: Equatable, Sendable { case none, unknownChat, chat(String) }
    public struct ChatFacts: Equatable, Sendable {
        public var isAvailable = true
        /// A turn, background work or a queued message: the chat may still install the build itself.
        public var isWorking = false
        /// The chat waits in the verification queue, holds its slot or has a batch in progress.
        public var isInQueue = false
        /// The last turn was stopped by the user or failed.
        public var isStopped = false
        public var requestedRestart = false
        /// A build that is installed or staged but not running contains the commit, or may contain it.
        public var hasNewerBuild = false
        public init() {}
    }

    var mainTip: String?
    var moves: [Move] = []
    public internal(set) var owners: [Owner] = []
    var woken: [String] = []
    public init() {}

    public var hasMoves: Bool { !moves.isEmpty }
    /// The tip seen last, when `tip` is a new one.
    public func previousTip(before tip: String) -> String? { mainTip == tip ? nil : mainTip }

    /// Records a new tip. `moved`: the commits it added; `behind`: the commits the running build lacks, newest first.
    public mutating func note(tip: String, moved: Set<String>, behind: [String], activeChats: [String], observedAt: Date? = nil) {
        mainTip = tip
        moves.removeAll { !behind.contains($0.commit) }
        owners.removeAll { !behind.contains($0.commit) }
        for commit in behind.reversed() where moved.contains(commit) && !moves.contains(where: { $0.commit == commit }) {
            moves.append(Move(commit: commit, activeChats: activeChats.sorted(), observedAt: observedAt))
        }
    }

    /// A publication record names the chat. Without one the commit went to `main` directly, and only a single working chat
    /// is certain. `queueSettled` is false while a publication may still be writing its record. Returns commits left without a chat.
    public mutating func attribute(queueSettled: Bool, record: (String) -> Record) -> [String] {
        var waiting: [Move] = [], uncertain: [String] = []
        for move in moves {
            let chat: String?
            switch record(move.commit) {
            case .chat(let id): chat = id
            case .unknownChat: chat = nil
            case .none:
                guard queueSettled else { waiting.append(move); continue }
                chat = move.activeChats.count == 1 ? move.activeChats[0] : nil
            }
            guard let chat else { uncertain.append(move.commit); continue }
            owners.removeAll { $0.chatID == chat }
            owners.append(Owner(commit: move.commit, chatID: chat, observedAt: move.observedAt))
        }
        moves = waiting
        return uncertain
    }

    /// Chats to wake now. A returned chat is already marked, so the caller saves this value before it sends anything.
    public mutating func takeWakes(tip: String, canWake: Bool, facts: (Owner) -> ChatFacts) -> [Owner] {
        var kept: [Owner] = [], wakes: [Owner] = []
        for owner in owners {
            let chat = facts(owner), mark = owner.chatID + ":" + tip
            if !chat.isAvailable || chat.requestedRestart || woken.contains(mark) { continue }
            if !canWake || chat.isWorking || chat.isInQueue { kept.append(owner); continue }
            if chat.isStopped { continue }
            if chat.hasNewerBuild { kept.append(owner); continue }
            woken = woken.suffix(99) + [mark]
            wakes.append(owner)
        }
        owners = kept
        return wakes
    }
}
