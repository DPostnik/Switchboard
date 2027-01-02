import CryptoKit
import Darwin
import Foundation
import os

/// Who holds a warm slot. A plan keeps its slot when the chat of one of its steps is archived.
public enum SlotOwnerID {
    public static func chat(_ id: String) -> String { "chat:" + id }
    public static func plan(_ id: String) -> String { "plan:" + id }
    /// Only in the release pool: a run of the backlog has its own checkout and no slot.
    public static func backlog(_ runID: UUID) -> String { "backlog:" + runID.uuidString }
    public static func backlogRunID(of owner: String) -> UUID? { owner.hasPrefix("backlog:") ? UUID(uuidString: String(owner.dropFirst("backlog:".count))) : nil }
    /// The chat of a `chat:` owner; nil for a plan.
    public static func chatID(of owner: String) -> String? { owner.hasPrefix("chat:") ? String(owner.dropFirst("chat:".count)) : nil }
    /// The plan of a `plan:` owner; nil for a chat.
    public static func planID(of owner: String) -> String? { owner.hasPrefix("plan:") ? String(owner.dropFirst("plan:".count)) : nil }
}

/// Linked worktrees with fixed paths, `<worktrees root>/<project>/slot-<n>`, that interactive chats and plans use one after
/// another, so the build output in them stays warm. Autonomous backlog clones never get one: untrusted builds must not share
/// `.build` with the user's chats.
///
/// The registry of owners lives in the app's data folder, outside every agent sandbox. Its file lock is held only while the
/// registry is read and written, never during git; a slot is reserved before git runs, so two owners never share one. A
/// released slot is on a detached HEAD, which lets any other slot check its branch out again.
public struct WorktreeSlotPool: Sendable {
    public static var defaultStateRoot: URL { Locations.root.appendingPathComponent("worktree-slots", isDirectory: true) }
    public static let shippedIdleInterval: TimeInterval = 1200
    static let stampName = ".switchboard-clone-stamp"
    static let rescuePrefix = "refs/switchboard/rescue/"
    /// What a slot keeps between owners.
    private static let cleanArguments = ["clean", "-fdx", "-e", ".build", "-e", ".swiftpm", "-e", "Web/node_modules"]
    private static let log = Logger(subsystem: AppIdentity.logSubsystem, category: "worktrees")

    public struct Lease: Codable, Equatable, Sendable {
        public var ownerID: String
        /// The folder of all slots of the project.
        public var projectFolder: String
        public var slotIndex: Int
        public var acquiredAt: Date
        public var shippedAt: Date?
        /// The build output was already deleted once for this checkout.
        public var buildOutCleaned = false
        public var path: String { projectFolder + "/slot-\(slotIndex)" }
    }

    public struct Release: Equatable, Sendable {
        public var slotIndex: Int
        /// The branch that was checked out; nil for a detached HEAD or a deleted slot.
        public var branch: String?
        /// The commit with the changes that were not committed.
        public var rescueRef: String?
    }

    private struct Registry: Codable, Equatable {
        var version = 1
        /// By the path of the slot.
        var leases: [String: Lease] = [:]
    }

    private struct Site {
        let top: String, subfolder: String?, repository: String, folder: String
    }

    public let worktrees: GitWorktrees
    public let stateRoot: URL
    private let freeDiskGB: @Sendable (URL) -> Int?

    /// Git runs through the `GitRunner` of `worktrees`.
    public init(worktrees: GitWorktrees = GitWorktrees(), stateRoot: URL = WorktreeSlotPool.defaultStateRoot,
                freeDiskGB: @escaping @Sendable (URL) -> Int? = { HostResourceConfig.freeDiskGB(at: $0) }) {
        self.worktrees = worktrees; self.stateRoot = stateRoot; self.freeDiskGB = freeDiskGB
    }

    // MARK: Lifecycle

    /// A slot on `branch` (a new `switchboard/chat-<hex>` by default), which starts at `baseRef` or at the project's current
    /// commit. An owner that already has a slot gets the same one again. With all slots taken it is a worktree of its own.
    public func acquire(projectPath: String, ownerID: String, branch: String? = nil, baseRef: String? = nil,
                        preferredSlotIndex: Int? = nil, maxSlots: Int, minFreeDiskGB: Int) async throws -> ChatWorktree {
        let site = try await site(of: projectPath)
        try checkDisk(minFreeDiskGB)
        // A commit rather than a branch name, so the new branch follows no upstream.
        let base = try await worktrees.base(baseRef, in: site.top)
        let commit = try await output(["rev-parse", "--verify", base + "^{commit}"], in: site.top)
        guard let slot = try await reserve(site, ownerID: ownerID, preferred: preferredSlotIndex, maxSlots: maxSlots) else {
            return try await worktrees.create(projectPath: projectPath, baseRef: baseRef)
        }
        return try await filling(slot, site: site) {
            let name: String
            if let branch { name = branch } else {
                name = GitWorktrees.uniqueBranch(GitWorktrees.temporarySlug(), existing: try await worktrees.branches(in: site.top))
            }
            try await checkOut(slot.lease, site: site, existing: ["checkout", "-B", name, commit, "--"],
                               new: ["worktree", "add", "-B", name, slot.lease.path, commit])
            return worktree(slot.lease, site: site, branch: name)
        }
    }

    /// Puts the existing `branch` with all its commits into a slot again, `preferredSlotIndex` when it is free. `pathChanged`
    /// tells that a session of the previous path has to move.
    public func reacquire(projectPath: String, ownerID: String, branch: String, preferredSlotIndex: Int?, maxSlots: Int,
                          minFreeDiskGB: Int) async throws -> (worktree: ChatWorktree, pathChanged: Bool) {
        let site = try await site(of: projectPath)
        try checkDisk(minFreeDiskGB)
        guard !branch.hasPrefix("-"), try await worktrees.run(["show-ref", "--verify", "--quiet", "refs/heads/" + branch], in: site.top).succeeded else {
            throw GitWorktrees.Failure(L10n.text("Ветка \(branch) этого чата не найдена", "The chat's branch \(branch) was not found"))
        }
        guard let slot = try await reserve(site, ownerID: ownerID, preferred: preferredSlotIndex, maxSlots: maxSlots) else {
            return (try await worktrees.attach(projectPath: projectPath, branch: branch), true)
        }
        let result = try await filling(slot, site: site) {
            try await checkOut(slot.lease, site: site, existing: ["checkout", branch, "--"], new: ["worktree", "add", slot.lease.path, branch])
            return worktree(slot.lease, site: site, branch: branch)
        }
        return (result, slot.lease.slotIndex != preferredSlotIndex)
    }

    /// Gives the owner's slot back. Changes that are not committed, and commits that no ref holds, go to a rescue ref first;
    /// with `onlyIfClean` they keep the slot instead. Nil when nothing was released. After an error the owner still has the slot.
    public func release(projectPath: String, ownerID: String, onlyIfClean: Bool = false, now: Date = Date()) async throws -> Release? {
        let site = try await site(of: projectPath)
        guard let lease = try leases(in: site).first(where: { $0.ownerID == ownerID }) else { return nil }
        var release = Release(slotIndex: lease.slotIndex)
        if Self.exists(lease.path) {
            guard await belongs(lease.path, to: site) else { throw Self.foreign(lease.path) }
            if onlyIfClean {
                guard try await isClean(lease.path) else { return nil }
            }
            release.branch = worktrees.line(try await worktrees.run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: lease.path))
            release.rescueRef = try await rescue(lease.path, ownerID: ownerID, now: now)
            try await git(Self.cleanArguments, in: lease.path)
            try await git(["checkout", "--detach", "HEAD", "--"], in: lease.path)
        } else {
            await forgetMissing(lease.path, site: site)
        }
        try withRegistry { $0.leases[lease.path] = nil }
        return release
    }

    /// Hands a slot that was reserved for a chat to the chat itself. Short enough for the main thread.
    public func transfer(slotPath: String, from: String, to: String) throws {
        try withRegistry { registry in
            guard registry.leases[slotPath]?.ownerID == from else {
                throw GitWorktrees.Failure(L10n.text("Слот \(slotPath) уже занят другим чатом", "The slot \(slotPath) already belongs to another chat"))
            }
            registry.leases[slotPath]?.ownerID = to
        }
    }

    public func leases(projectPath: String) async throws -> [Lease] { try leases(in: await site(of: projectPath)) }

    /// The owner's work was published at `date`; a publication from before the slot was taken does not count.
    public func markShipped(projectPath: String, ownerID: String, at date: Date = Date()) async throws {
        let folder = try await site(of: projectPath).folder
        try withRegistry { registry in
            for (path, lease) in registry.leases where lease.projectFolder == folder && lease.ownerID == ownerID && date >= lease.acquiredAt {
                registry.leases[path]?.shippedAt = max(date, lease.shippedAt ?? date)
            }
        }
    }

    /// Slots whose work was published at least `idleInterval` ago. The caller releases them once their session has stopped.
    public func eligibleIdleShippedReleases(projectPath: String, now: Date = Date(),
                                            idleInterval: TimeInterval = WorktreeSlotPool.shippedIdleInterval) async throws -> [Lease] {
        try await leases(projectPath: projectPath).filter { $0.shippedAt.map { now.timeIntervalSince($0) >= idleInterval } == true }
    }

    /// Deletes the build output after an error of the SwiftPM manifest or of the llbuild database, once per checkout: if the
    /// error comes back, the output was not its cause. True when it was deleted.
    public func autoCleanBuildOutIfNeeded(slotPath: String, errorOutput: String) throws -> Bool {
        let build = slotPath + "/.build"
        // An agent may have put a link there; nothing outside the slot is deleted.
        guard GitWorktrees.isPoolSlot(slotPath), Self.isBrokenBuildState(errorOutput), Self.isFolder(slotPath), Self.isFolder(build) else { return false }
        let isFirst = try withRegistry { registry in
            guard registry.leases[slotPath]?.buildOutCleaned == false else { return false }
            registry.leases[slotPath]?.buildOutCleaned = true
            return true
        }
        guard isFirst else { return false }
        var deleted = false
        for path in [build + "/out", build + "/build.db"] where Self.exists(path) {
            try FileManager.default.removeItem(atPath: path)
            deleted = true
        }
        return deleted
    }

    static func isBrokenBuildState(_ output: String) -> Bool {
        let causes = ["llbuild", "build.db", "build database", "manifest.db", "build manifest", "build description", "invalid manifest"]
        return output.split(whereSeparator: \.isNewline).contains { line in
            let line = line.lowercased()
            return line.contains("error") && causes.contains(where: line.contains)
        }
    }

    // MARK: Slots

    private func worktree(_ lease: Lease, site: Site, branch: String) -> ChatWorktree {
        var worktree = ChatWorktree(path: lease.path, branch: branch, subfolder: site.subfolder)
        worktree.poolSlotIndex = lease.slotIndex; worktree.poolOwnerID = lease.ownerID
        return worktree
    }

    private func site(of projectPath: String) async throws -> Site {
        let (top, subfolder) = try await worktrees.location(of: projectPath)
        let repository = try await output(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: top)
        // The registry is keyed by path, and Foundation spells some paths differently once they exist.
        let folder = worktrees.projectFolder(top: top)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let real = realpath(folder.path, nil) else { throw Self.systemError() }
        defer { free(real) }
        return Site(top: top, subfolder: subfolder, repository: Self.resolved(repository), folder: String(cString: real))
    }

    private func checkDisk(_ minimum: Int) throws {
        guard let free = freeDiskGB(worktrees.root), free < minimum else { return }
        throw GitWorktrees.Failure(L10n.text("Свободно \(free) ГБ, а для рабочей копии нужно не меньше \(minimum) ГБ. Освободи место или выбери «В папке проекта».",
                                             "\(free) GB is free, but a working copy needs at least \(minimum) GB. Free some space or choose “In project folder”."))
    }

    /// Two repositories with the same folder name share the folder of slots; a slot of the other one is passed over.
    private func reserve(_ site: Site, ownerID: String, preferred: Int?, maxSlots: Int) async throws -> (lease: Lease, isNew: Bool)? {
        var foreign: Set<Int> = []
        while true {
            let claim: (lease: Lease, isNew: Bool)? = try withRegistry { registry in
                let taken = registry.leases.values.filter { $0.projectFolder == site.folder }
                let own = taken.first { $0.ownerID == ownerID }
                let free = (0..<max(1, maxSlots)).filter { index in !foreign.contains(index) && !taken.contains { $0.slotIndex == index } }
                guard let index = own?.slotIndex ?? preferred.flatMap({ free.contains($0) ? $0 : nil }) ?? free.first else { return nil }
                let lease = Lease(ownerID: ownerID, projectFolder: site.folder, slotIndex: index, acquiredAt: Date())
                registry.leases[lease.path] = lease
                return (lease, own == nil)
            }
            guard let claim else { return nil }
            if !Self.exists(claim.lease.path) { return claim }
            if await belongs(claim.lease.path, to: site) { return claim }
            guard claim.isNew else { throw Self.foreign(claim.lease.path) }
            try withRegistry { $0.leases[claim.lease.path] = nil }
            foreign.insert(claim.lease.slotIndex)
        }
    }

    /// Frees a newly reserved slot again when `body` fails, without a branch in it.
    private func filling(_ slot: (lease: Lease, isNew: Bool), site: Site, _ body: () async throws -> ChatWorktree) async throws -> ChatWorktree {
        do { return try await body() } catch {
            if slot.isNew {
                if Self.exists(slot.lease.path) { _ = try? await worktrees.run(["checkout", "--detach", "HEAD", "--"], in: slot.lease.path) }
                try? withRegistry { $0.leases[slot.lease.path] = nil }
            }
            throw error
        }
    }

    private func checkOut(_ lease: Lease, site: Site, existing: [String], new: [String]) async throws {
        let workers = await worktrees.checkoutWorkers(in: site.top)
        if Self.exists(lease.path) {
            if let ref = try await rescue(lease.path, ownerID: lease.ownerID, now: Date()) {
                Self.log.notice("Slot \(lease.path, privacy: .public) was not clean; its changes are in \(ref, privacy: .public)")
            }
            try await git(workers + existing, in: lease.path)
        } else {
            await forgetMissing(lease.path, site: site)
            try await git(workers + new, in: site.top)
        }
        try await git(Self.cleanArguments, in: lease.path)
        await Self.cloneWebNodeModules(into: lease.path, from: site.top)
    }

    /// Git still counts the branch of a deleted worktree as checked out. Fails harmlessly for a path that git does not know.
    private func forgetMissing(_ path: String, site: Site) async {
        _ = try? await worktrees.run(["worktree", "remove", path], in: site.top)
    }

    private func belongs(_ path: String, to site: Site) async -> Bool {
        guard Self.isFolder(path), let result = try? await worktrees.run(["rev-parse", "--path-format=absolute", "--git-common-dir", "--show-toplevel"], in: path),
              result.succeeded else { return false }
        let lines = result.text.split(separator: "\n").map(String.init)
        return lines.count == 2 && Self.resolved(lines[0]) == site.repository && Self.resolved(lines[1]) == Self.resolved(path)
    }

    private static func foreign(_ path: String) -> GitWorktrees.Failure {
        .init(L10n.text("Папка слота \(path) больше не worktree этого репозитория", "The slot folder \(path) is no longer a worktree of this repository"))
    }

    // MARK: Rescue

    private func isClean(_ path: String) async throws -> Bool {
        guard try await git(["status", "--porcelain"], in: path).output.isEmpty else { return false }
        return try await isHeadKept(path)
    }

    /// Whether HEAD is on a branch or in the history of a lasting ref; turn checkpoints are deleted with the chat's archiving.
    private func isHeadKept(_ path: String) async throws -> Bool {
        if try await worktrees.run(["symbolic-ref", "--quiet", "HEAD"], in: path).succeeded { return true }
        return try await !git(["for-each-ref", "--count=1", "--contains", "HEAD", "--format=%(refname)",
                              "refs/heads", "refs/remotes", "refs/tags", Self.rescuePrefix], in: path).output.isEmpty
    }

    /// Leaves the slot without changes and without a half-done rebase. Whatever git would forget is on the returned ref;
    /// the branch itself does not move. Ignored files are not kept.
    private func rescue(_ path: String, ownerID: String, now: Date) async throws -> String? {
        let isDirty = try await !git(["status", "--porcelain"], in: path).output.isEmpty
        var ref: String?
        if isDirty {
            ref = try await keep(try await commitOfChanges(path), in: path, ownerID: ownerID, now: now)
        } else if try await !isHeadKept(path) {
            ref = try await keep(try await output(["rev-parse", "HEAD"], in: path), in: path, ownerID: ownerID, now: now)
        }
        // Otherwise git refuses to check the branch out anywhere else. Both fail when nothing is under way.
        for command in ["rebase", "am"] { _ = try await worktrees.run([command, "--quit"], in: path) }
        try await git(["reset", "--hard", "HEAD"], in: path)
        return ref
    }

    private func commitOfChanges(_ path: String) async throws -> String {
        let index = FileManager.default.temporaryDirectory.appendingPathComponent("switchboard-rescue-\(UUID().uuidString).index")
        defer { try? FileManager.default.removeItem(at: index) }
        // The copy keeps the cached file times, so only changed files are read.
        try FileManager.default.copyItem(atPath: try await output(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: path), toPath: index.path)
        var runner = worktrees.git
        runner.environment["GIT_INDEX_FILE"] = index.path
        let staging = GitWorktrees(root: worktrees.root, git: runner)
        let added = try await staging.run(["add", "-A"], in: path)
        guard added.succeeded else { throw GitWorktrees.Failure(GitWorktrees.message(added, "git add")) }
        let written = try await staging.run(["write-tree"], in: path)
        guard let tree = staging.line(written) else { throw GitWorktrees.Failure(GitWorktrees.message(written, "git write-tree")) }
        return try await output(["-c", "user.name=Switchboard", "-c", "user.email=switchboard@localhost",
                                 "commit-tree", tree, "-p", "HEAD", "-m", "Changes rescued from a warm worktree slot"], in: path)
    }

    private func keep(_ commit: String, in path: String, ownerID: String, now: Date) async throws -> String {
        let base = Self.rescuePrefix + Self.refComponent(ownerID) + "-\(Int(now.timeIntervalSince1970))"
        for number in 1...9 {
            let ref = number == 1 ? base : base + "-\(number)"
            // The empty old value makes git refuse an existing ref.
            if try await worktrees.run(["update-ref", ref, commit, ""], in: path).succeeded { return ref }
        }
        throw GitWorktrees.Failure(L10n.text("Не удалось сохранить незакоммиченные изменения из \(path)", "Could not save the uncommitted changes of \(path)"))
    }

    static func refComponent(_ ownerID: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        let text = String(String.UnicodeScalarView(ownerID.unicodeScalars.map { allowed.contains($0) ? $0 : "-" })).replacingOccurrences(of: "..", with: "--")
        return text.hasPrefix(".") ? "-" + text.dropFirst() : text
    }

    // MARK: Web dependencies

    /// Clones the repository's `Web/node_modules` when both lockfiles are equal and the checkout has the packages of another one.
    /// Without them the checkout still works, so a failure is only logged.
    public static func cloneWebNodeModules(into checkout: String, from repository: String) async {
        let web = checkout + "/Web", source = repository + "/Web/node_modules", target = web + "/node_modules"
        guard isFolder(web), isFolder(source), !exists(target) || isFolder(target),
              let lock = digest(web + "/package-lock.json"), lock == digest(repository + "/Web/package-lock.json"),
              (try? String(contentsOfFile: target + "/" + stampName, encoding: .utf8)) != lock else { return }
        let copy = web + "/.node_modules-\(UUID().uuidString)", manager = FileManager.default
        defer { try? manager.removeItem(atPath: copy) }
        do {
            let result = try await GitRunner(executable: "/bin/cp", timeout: 120, passesDirectoryFlag: false).run(["-cR", source, copy], in: web)
            guard result.succeeded else { throw GitWorktrees.Failure(GitWorktrees.message(result, "cp")) }
            try Data(lock.utf8).write(to: URL(fileURLWithPath: copy + "/" + stampName), options: .atomic)
            if exists(target) { try manager.removeItem(atPath: target) }
            try manager.moveItem(atPath: copy, toPath: target)
        } catch {
            log.error("Web packages not cloned into \(checkout, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    private static func digest(_ path: String) -> String? {
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Registry

    private func leases(in site: Site) throws -> [Lease] {
        try withRegistry { $0.leases.values.filter { $0.projectFolder == site.folder }.sorted { $0.slotIndex < $1.slotIndex } }
    }

    /// A damaged registry is an error: read as empty, it would hand out slots that are in use.
    private func withRegistry<Value>(_ body: (inout Registry) throws -> Value) throws -> Value {
        try FileManager.default.createDirectory(at: stateRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let lock = open(stateRoot.appendingPathComponent("slot-owners.lock").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Self.systemError() }
        defer { close(lock) }
        while flock(lock, LOCK_EX) != 0 { guard errno == EINTR else { throw Self.systemError() } }

        let url = stateRoot.appendingPathComponent("slot-owners.json")
        let stored = try Self.read(url)
        var registry = stored
        let value = try body(&registry)
        if registry != stored { try Self.write(registry, to: url) }
        return value
    }

    private static func read(_ url: URL) throws -> Registry {
        let file = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else {
            if errno == ENOENT { return Registry() }
            throw systemError()
        }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        guard HostResourceConfig.isOwnRegularFile(file), let data = try handle.readToEnd(),
              let registry = try? JSONDecoder().decode(Registry.self, from: data), registry.version == Registry().version else {
            throw GitWorktrees.Failure(L10n.text("Реестр слотов повреждён: \(url.path)", "The slot registry is damaged: \(url.path)"))
        }
        return registry
    }

    private static func write(_ registry: Registry, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(registry)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".slot-owners-\(UUID().uuidString).tmp").path
        let file = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw systemError() }
        do {
            let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
            try handle.write(contentsOf: data)
            guard fsync(file) == 0 else { throw systemError() }
            try handle.close()
            guard rename(temporary, url.path) == 0 else { throw systemError() }
        } catch {
            unlink(temporary)
            throw error
        }
    }

    private static func systemError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    // MARK: Helpers

    @discardableResult private func git(_ arguments: [String], in directory: String) async throws -> GitRunner.Result {
        let result = try await worktrees.run(arguments, in: directory)
        guard result.succeeded else {
            throw GitWorktrees.Failure(GitWorktrees.message(result, "git " + (arguments.first { !$0.hasPrefix("-") && !$0.contains("=") } ?? "")))
        }
        return result
    }
    private func output(_ arguments: [String], in directory: String) async throws -> String {
        try await git(arguments, in: directory).text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func resolved(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().path }
    /// Neither follows a link at `path` itself.
    private static func exists(_ path: String) -> Bool { type(of: path) != nil }
    private static func isFolder(_ path: String) -> Bool { type(of: path) == .typeDirectory }
    private static func type(of path: String) -> FileAttributeType? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.type] as? FileAttributeType
    }
}
