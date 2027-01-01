import AppCore
import Foundation

// MARK: - Backups of stopped runs

/// The work of a stopped run outlives its checkout as a ref in the user's repository. A checkout whose git files were attacked, or whose
/// files or history hold links, mode changes or secrets, is never copied: it stays sealed on the disk.
extension AutonomyBacklogExecutor {
    static let backupPrefix = "refs/backup/quarantine-"
    static let backupRetention: TimeInterval = 14 * 86_400, backupSweepInterval: TimeInterval = 86_400
    static func backupRef(_ runID: UUID) -> String { backupPrefix + runID.uuidString.lowercased() }
    static func isSealed(_ run: Run) -> Bool { run.quarantineReason == .cloneTampered || run.quarantineReason == .unsafeFiles }

    private static let emptyTree = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

    /// `HEAD` and the files of the checkout as a tree; nil when a commit after `base` or a file of it must not reach the repository.
    private static func safeWork(in clone: String, base: String) async throws -> (head: String, tree: String)? {
        guard AutonomyBacklogClone.tampering(in: clone) == nil else { return nil }
        let head = try await AutonomyGit.text(["rev-parse", "--verify", "HEAD^{commit}"], in: clone), tree = try await AutonomyGit.snapshot(of: clone, base: base)
        // Only the kind of a file counts here, and that does not depend on the list of the project.
        let kinds = try AutonomyProtectedPaths.universal()
        // The ref keeps every commit, so a secret that a later commit removed counts as well.
        let history = try await AutonomyGit.text(["rev-list", "--parents", base + ".." + head], in: clone).split(separator: "\n").map { line in
            let ids = line.split(separator: " ").map(String.init)
            return (from: ids.count > 1 ? ids[1] : emptyTree, to: ids[0])
        }
        for step in [(from: base, to: tree)] + history {
            guard try await !kinds.violations(from: step.from, to: step.to, in: clone).contains(where: { !$0.isListed }),
                  try await !AutonomyGit.changedFiles(from: step.from, to: step.to, in: clone).contains(where: { ProjectSecretFiles.isSecret(($0 as NSString).lastPathComponent.lowercased()) })
            else { return nil }
            let added = try await AutonomyGit.addedLines(from: step.from, to: step.to, in: clone)
            guard CodingWorkerRedaction.redact(added) == added else { return nil }
        }
        return (head, tree)
    }
    static func holdsOnlySafeWork(_ clone: String, base: String) async -> Bool { ((try? await safeWork(in: clone, base: base)) ?? nil) != nil }

    /// Copies commits and uncommitted edits of a stopped run into `backupRef`. False when the checkout must or has to stay.
    static func backUpQuarantinedClone(_ run: Run, title: String, into repository: String) async -> Bool {
        guard !isSealed(run), let clone = run.clonePath else { return false }
        do {
            guard let work = try await safeWork(in: clone, base: run.workerBaseSHA) else {
                AppLog.lifecycle.notice("Backlog checkout \(run.runID.uuidString.prefix(8), privacy: .public) stays sealed: it holds unsafe files")
                return false
            }
            let identity = await commitIdentity(in: repository)
            var commit = work.head
            if try await AutonomyGit.text(["rev-parse", commit + "^{tree}"], in: clone) != work.tree {
                commit = try await AutonomyGit.text(["commit-tree", "--no-gpg-sign", work.tree, "-p", commit, "-m", "WIP (quarantined): \(title)"], in: clone, environment: identity)
            }
            // A tag, because its date is the one of the backup: the last commit may be older than the retention.
            let tag = "quarantine-backup", ref = backupRef(run.runID)
            _ = try await AutonomyGit.run(["tag", "--no-sign", "-f", "-a", "-m", "Backup of a quarantined run", tag, commit], in: clone, environment: identity)
            _ = try await AutonomyGit.run(AutonomyGit.checkedFetch + ["--", URL(fileURLWithPath: clone).absoluteString, "+refs/tags/\(tag):\(ref)"],
                                          in: repository, environment: ["GIT_ALLOW_PROTOCOL": "file"], timeout: 600)
            return await backupCommit(of: run.runID, in: repository) == commit
        } catch {
            AppLog.lifecycle.error("Backlog checkout \(run.runID.uuidString.prefix(8), privacy: .public) not backed up: \(String(describing: error), privacy: .private)")
            return false
        }
    }
    static func backupCommit(of runID: UUID, in repository: String) async -> String? {
        try? await AutonomyGit.text(["rev-parse", "--verify", "-q", backupRef(runID) + "^{commit}"], in: repository)
    }

    /// Deletes the backups of stopped runs that are older than `retention`, and no other ref. Returns the runs whose backup stays.
    static func sweepBackupRefs(in repository: String, retention: TimeInterval = backupRetention, now: Date = Date()) async -> Set<UUID> {
        guard let list = try? await AutonomyGit.text(["for-each-ref", "--format=%(refname)%00%(creatordate:unix)", "refs/backup"], in: repository) else { return [] }
        var kept: Set<UUID> = []
        for line in list.split(separator: "\n") {
            let fields = line.split(separator: "\0").map(String.init)
            guard fields.count == 2, fields[0].hasPrefix(backupPrefix), let created = TimeInterval(fields[1]) else { continue }
            if now.timeIntervalSince1970 - created >= retention, (try? await AutonomyGit.run(["update-ref", "-d", fields[0]], in: repository)) != nil { continue }
            if let id = UUID(uuidString: String(fields[0].dropFirst(backupPrefix.count))) { kept.insert(id) }
        }
        return kept
    }

    // MARK: Takeover

    /// The user's name for the app's own commits, or the app's when git has none.
    static func commitIdentity(in repository: String) async -> [String: String] {
        await identity(in: repository) ?? ["GIT_AUTHOR_NAME": "Switchboard", "GIT_AUTHOR_EMAIL": "switchboard@local", "GIT_COMMITTER_NAME": "Switchboard", "GIT_COMMITTER_EMAIL": "switchboard@local"]
    }
    /// The branch for the work of a stopped run: its own name, unless that is checked out somewhere or `isTaken`.
    static func takeoverBranch(for run: Run, in repository: String, isTaken: (String) async -> Bool = { _ in false }) async throws -> String {
        let desired = run.branch ?? branch(run.itemKey)
        let folders = GitWorktrees.parseList(String(decoding: try await AutonomyGit.run(["worktree", "list", "--porcelain"], in: repository), as: UTF8.self))
        let checkedOut = Set(folders.compactMap(\.branch).map { $0.hasPrefix("refs/heads/") ? String($0.dropFirst("refs/heads/".count)) : $0 })
        for name in [desired, "\(desired)-fix-\(run.runID.uuidString.prefix(6).lowercased())"] where !checkedOut.contains(name) {
            if await !isTaken(name) { return name }
        }
        return "\(desired)-fix-\(UUID().uuidString.prefix(6).lowercased())"
    }
    /// Puts the backup of a run on a local branch. A branch with other commits is never moved.
    static func restoreBackup(of run: Run, in repository: String) async throws -> (branch: String, commitSHA: String) {
        guard !isSealed(run), let commit = await backupCommit(of: run.runID, in: repository) else { throw ActionFailure.unavailable }
        let name = try await takeoverBranch(for: run, in: repository) { name in
            let known = try? await AutonomyGit.text(["rev-parse", "--verify", "-q", "refs/heads/" + name], in: repository)
            return known != nil && known != commit
        }
        _ = try await AutonomyGit.run(["update-ref", "refs/heads/" + name, commit], in: repository)
        return (name, commit)
    }
}

// MARK: - Proof from the remote

extension AutonomyGit {
    /// File names are names, never patterns.
    static let literalPaths = ["GIT_LITERAL_PATHSPECS": "1"]
    /// Broken objects are refused, and no tag, `FETCH_HEAD` or clean-up is a side effect.
    static let checkedFetch = ["-c", "transfer.fsckObjects=true", "-c", "fetch.fsckObjects=true", "fetch", "-q", "--no-tags", "--no-write-fetch-head", "--no-auto-maintenance"]

    /// The lines that a change adds, without their prefix.
    static func addedLines(from base: String, to tree: String, in repository: String) async throws(AutonomyVerificationFailure) -> String {
        let diff = try await run(["diff", "--text", "--unified=0", "--no-renames", "--no-ext-diff", "--no-textconv", "--no-relative", "--no-color", "--ignore-submodules=none", base, tree, "--"], in: repository)
        var isHunk = false, added: [Substring] = []
        for line in String(decoding: diff, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("diff --git ") { isHunk = false } else if line.hasPrefix("@@ ") { isHunk = true } else if isHunk, line.hasPrefix("+") { added.append(line.dropFirst()) }
        }
        return added.joined(separator: "\n")
    }

    /// Whether one of the latest commits between `base` and `tip` makes the same change to `files` as `tree` does, whatever came after it.
    static func hasSamePatch(from base: String, to tree: String, files: [String], before tip: String, in repository: String) async -> Bool {
        func ids(_ arguments: [String]) async -> Set<Substring> {
            guard let patch = try? await run(arguments + ["--"] + files, in: repository, environment: literalPaths), !patch.isEmpty,
                  let output = try? await text(["patch-id", "--stable"], in: repository, input: patch) else { return [] }
            return Set(output.split(separator: "\n").compactMap { $0.split(separator: " ").first })
        }
        let own = await ids(["diff"] + patchOptions + [base, tree])
        guard !own.isEmpty else { return false }
        return await !own.isDisjoint(with: ids(["log", "--no-merges", "--max-count=200", "--no-show-signature", "--format=commit %H", "-p"] + patchOptions + [base + ".." + tip]))
    }

    /// Makes the objects of a commit that the remote named available here, without a change of any local ref.
    static func fetchRemoteCommit(_ commit: String, known: String, into repository: String) async -> Bool {
        if (try? await run(["cat-file", "-e", commit + "^{commit}"], in: repository)) != nil { return true }
        guard RunningBuild.isCommitID(commit), let address = (try? await remoteAddress(in: repository)) ?? nil else { return false }
        do {
            try await importCommit(commit, from: address, known: known, into: repository)
            return true
        } catch {
            AppLog.lifecycle.error("Remote commit not fetched: \(String(describing: error), privacy: .private)")
            return false
        }
    }
    /// The sign-in never meets the settings of the repository, which an agent can edit (see `remoteMain`): an empty repository that borrows its
    /// objects asks the remote, and the result comes over as files.
    static func importCommit(_ commit: String, from address: String, protocols: String = "https", known: String, into repository: String) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-fetch-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let objects = try await text(["rev-parse", "--path-format=absolute", "--git-path", "objects"], in: repository)
        _ = try await run(["init", "-q", "--bare", "--template="], in: folder.path)
        try Data((objects + "\n").utf8).write(to: folder.appendingPathComponent("objects/info/alternates"))
        // Only what came after this commit is asked for.
        if RunningBuild.isCommitID(known) { _ = try? await run(["update-ref", "refs/heads/known", known], in: folder.path) }
        _ = try await run(ExternalSandboxPlanner.gitKeychainPrepend(helper: ExternalSandboxPlanner.gitCredentialHelper()) + checkedFetch + ["--", address, commit + ":refs/heads/tip"], in: folder.path,
                          environment: remoteMainEnvironment.merging(["GIT_ALLOW_PROTOCOL": protocols]) { _, new in new }, timeout: 120)
        _ = try await run(checkedFetch + ["--", folder.absoluteString, "refs/heads/tip"], in: repository, environment: ["GIT_ALLOW_PROTOCOL": "file"], timeout: 120)
        _ = try await run(["cat-file", "-e", commit + "^{commit}"], in: repository)
    }
}
