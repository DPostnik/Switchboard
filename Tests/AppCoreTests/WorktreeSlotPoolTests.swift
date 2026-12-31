import CryptoKit
import Foundation
import Testing
@testable import AppCore

/// A repository like Switchboard's (`Web/package-lock.json`, ignored build output) with its own worktree root and registry.
private struct SlotSandbox {
    let folder: URL, repo: URL
    let git = GitRunner(environment: ["GIT_AUTHOR_NAME": "Test", "GIT_AUTHOR_EMAIL": "test@example.com", "GIT_COMMITTER_NAME": "Test", "GIT_COMMITTER_EMAIL": "test@example.com"])
    var stateRoot: URL { folder.appendingPathComponent("state") }
    var pool: WorktreeSlotPool { pool(freeDiskGB: 500) }

    func pool(freeDiskGB: Int?) -> WorktreeSlotPool {
        WorktreeSlotPool(worktrees: GitWorktrees(root: folder.appendingPathComponent("root"), git: git), stateRoot: stateRoot, freeDiskGB: { _ in freeDiskGB })
    }

    static func with(_ body: (SlotSandbox) async throws -> Void) async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("slots-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let real = realpath(base.path, nil)
        defer { free(real) }
        let folder = URL(fileURLWithPath: real.map { String(cString: $0) } ?? base.path)
        let sandbox = SlotSandbox(folder: folder, repo: folder.appendingPathComponent("Repo"))
        try sandbox.write("one\n", "Sources/a.txt")
        try sandbox.write("lock 1", "Web/package-lock.json")
        try sandbox.write(".build/\n.swiftpm/\nnode_modules/\n*.log\n", ".gitignore")
        try await sandbox.run("init", "-q", "-b", "main")
        try await sandbox.commit("initial")
        try await body(sandbox)
    }

    func write(_ text: String, _ path: String, in directory: String? = nil) throws {
        let url = URL(fileURLWithPath: directory ?? repo.path).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
    func read(_ path: String, in directory: String) -> String? { try? String(contentsOfFile: directory + "/" + path, encoding: .utf8) }
    @discardableResult func run(_ arguments: String..., in directory: String? = nil) async throws -> String {
        let result = try await git.run(["-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null"] + arguments, in: directory ?? repo.path)
        #expect(result.succeeded, "git \(arguments.joined(separator: " ")): \(result.errors)")
        return result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    func commit(_ message: String, in directory: String? = nil) async throws {
        try await run("add", "-A", in: directory)
        try await run("commit", "-q", "-m", message, in: directory)
    }
    func acquire(_ owner: String, slots: Int = 2, preferred: Int? = nil) async throws -> ChatWorktree {
        try await pool.acquire(projectPath: repo.path, ownerID: owner, preferredSlotIndex: preferred, maxSlots: slots, minFreeDiskGB: 30)
    }
    func reacquire(_ owner: String, _ branch: String, preferred: Int?, slots: Int = 2) async throws -> (worktree: ChatWorktree, pathChanged: Bool) {
        try await pool.reacquire(projectPath: repo.path, ownerID: owner, branch: branch, preferredSlotIndex: preferred, maxSlots: slots, minFreeDiskGB: 30)
    }
    func release(_ owner: String, onlyIfClean: Bool = false) async throws -> WorktreeSlotPool.Release? {
        try await pool.release(projectPath: repo.path, ownerID: owner, onlyIfClean: onlyIfClean)
    }
    func owners() async throws -> [String] { try await pool.leases(projectPath: repo.path).map { "\($0.slotIndex) \($0.ownerID)" } }
}

@Suite struct WorktreeSlotPoolTests {
    @Test func slotPathsAreRecognizedAndNeverRemoved() async throws {
        #expect(["/r/p/slot-0", "/r/p/slot-12/", "slot-3"].map(GitWorktrees.poolSlotIndex) == [0, 12, 3])
        for path in ["/r/p/slot-", "/r/p/slot--1", "/r/p/slot-+1", "/r/p/slot-1a", "/r/p/slot-1/Web", "/r/p/chat-1", "/r/p/slot-٣"] { #expect(!GitWorktrees.isPoolSlot(path), "\(path)") }
        try await SlotSandbox.with { sandbox in
            let slot = try await sandbox.acquire(SlotOwnerID.chat("a"))
            guard case .refused = await sandbox.pool.worktrees.remove(slot, projectPath: sandbox.repo.path) else { Issue.record("removed"); return }
            #expect(FileManager.default.fileExists(atPath: slot.path))
        }
    }

    @Test func aReleasedSlotStaysWarmForTheNextOwner() async throws {
        try await SlotSandbox.with { sandbox in
            let first = try await sandbox.acquire("chat:a"), branch = try #require(first.branch)
            #expect(first.path == sandbox.folder.path + "/root/repo/slot-0" && first.poolSlotIndex == 0 && first.poolOwnerID == "chat:a" && first.poolDetached == nil)
            #expect(branch.hasPrefix("switchboard/chat-"))
            #expect(try await sandbox.run("symbolic-ref", "--short", "HEAD", in: first.path) == branch)
            // An owner has one slot, and another owner gets another one.
            #expect(try await sandbox.acquire("chat:a").path == first.path)
            #expect(try await sandbox.acquire("chat:b").poolSlotIndex == 1)

            for path in [".build/out/x", ".swiftpm/x", "Web/node_modules/x", "debug.log"] { try sandbox.write("kept", path, in: first.path) }
            let release = try #require(try await sandbox.release("chat:a"))
            #expect(release.slotIndex == 0 && release.rescueRef == nil && release.branch?.hasPrefix("switchboard/chat-") == true)
            #expect(try await sandbox.git.run(["symbolic-ref", "-q", "HEAD"], in: first.path).succeeded == false)
            #expect(try await sandbox.release("chat:a") == nil)

            try sandbox.write("two\n", "Sources/a.txt")
            try await sandbox.commit("second")
            let next = try await sandbox.acquire("chat:c")
            #expect(next.path == first.path && sandbox.read("Sources/a.txt", in: next.path) == "two\n")
            for path in [".build/out/x", ".swiftpm/x", "Web/node_modules/x"] { #expect(sandbox.read(path, in: next.path) == "kept", "\(path)") }
            #expect(sandbox.read("debug.log", in: next.path) == nil)
            #expect(try await sandbox.owners() == ["0 chat:c", "1 chat:b"])
            // Private to the user.
            for name in ["slot-owners.json", "slot-owners.lock"] {
                let mode = try FileManager.default.attributesOfItem(atPath: sandbox.stateRoot.path + "/" + name)[.posixPermissions] as? Int
                #expect(mode == 0o600)
            }
        }
    }

    @Test func parallelOwnersNeverShareASlot() async throws {
        try await SlotSandbox.with { sandbox in
            let paths = try await withThrowingTaskGroup(of: String.self) { group in
                for owner in 0..<3 { group.addTask { try await sandbox.acquire("chat:\(owner)", slots: 3).path } }
                return try await group.reduce(into: Set<String>()) { $0.insert($1) }
            }
            #expect(paths.count == 3 && paths.allSatisfy(GitWorktrees.isPoolSlot))
        }
    }

    @Test func aFullDiskAndABadBaseTakeNoSlot() async throws {
        try await SlotSandbox.with { sandbox async throws in
            let full = sandbox.pool(freeDiskGB: 29), path = sandbox.repo.path
            await #expect(throws: GitWorktrees.Failure.self) { try await full.acquire(projectPath: path, ownerID: "chat:a", maxSlots: 2, minFreeDiskGB: 30) }
            await #expect(throws: GitWorktrees.Failure.self) { try await full.reacquire(projectPath: path, ownerID: "chat:a", branch: "main", preferredSlotIndex: 0, maxSlots: 2, minFreeDiskGB: 30) }
            await #expect(throws: GitWorktrees.Failure.self) { try await sandbox.pool.acquire(projectPath: path, ownerID: "chat:a", baseRef: "missing", maxSlots: 2, minFreeDiskGB: 30) }
            // Git refuses after the slot was reserved: `main` is checked out in the project.
            await #expect(throws: GitWorktrees.Failure.self) { try await sandbox.reacquire("chat:a", "main", preferred: 0) }
            #expect(try await sandbox.owners().isEmpty)
            #expect(try await sandbox.pool(freeDiskGB: nil).acquire(projectPath: path, ownerID: "chat:a", maxSlots: 2, minFreeDiskGB: 30).poolSlotIndex == 0)
        }
    }

    @Test func withoutAFreeSlotTheChatGetsAWorktreeOfItsOwn() async throws {
        try await SlotSandbox.with { sandbox in
            let first = try await sandbox.acquire("chat:a", slots: 1), branch = try #require(first.branch)
            let own = try await sandbox.acquire("chat:b", slots: 1)
            #expect(own.poolSlotIndex == nil && own.poolOwnerID == nil && !GitWorktrees.isPoolSlot(own.path) && FileManager.default.fileExists(atPath: own.path))

            _ = try await sandbox.release("chat:a")
            _ = try await sandbox.acquire("chat:c", slots: 1)
            let back = try await sandbox.reacquire("chat:a", branch, preferred: 0, slots: 1)
            #expect(back.pathChanged && back.worktree.poolSlotIndex == nil && back.worktree.branch == branch)
            #expect(try await sandbox.run("symbolic-ref", "--short", "HEAD", in: back.worktree.path) == branch)
        }
    }

    @Test func anotherRepositoryOfTheSameNameIsPassedOver() async throws {
        try await SlotSandbox.with { sandbox in
            _ = try await sandbox.acquire("chat:a")
            _ = try await sandbox.release("chat:a")
            let other = sandbox.folder.appendingPathComponent("other/Repo").path
            try sandbox.write("x", "file", in: other)
            try await sandbox.run("init", "-q", "-b", "main", in: other)
            try await sandbox.commit("initial", in: other)
            let slot = try await sandbox.pool.acquire(projectPath: other, ownerID: "chat:b", maxSlots: 2, minFreeDiskGB: 30)
            #expect(slot.poolSlotIndex == 1 && sandbox.read("file", in: slot.path) == "x")
        }
    }

    @Test func uncommittedWorkGoesToARescueRef() async throws {
        try await SlotSandbox.with { sandbox in
            let slot = try await sandbox.acquire("chat:a/b:c"), branch = try #require(slot.branch)
            try sandbox.write("staged", "staged.txt", in: slot.path)
            try await sandbox.run("add", "staged.txt", in: slot.path)
            try sandbox.write("changed\n", "Sources/a.txt", in: slot.path)
            try sandbox.write("new", "untracked.txt", in: slot.path)
            try sandbox.write("big", ".build/out/x", in: slot.path)
            let tip = try await sandbox.run("rev-parse", branch)
            #expect(try await sandbox.release("chat:a/b:c", onlyIfClean: true) == nil)
            #expect(try await sandbox.owners() == ["0 chat:a/b:c"] && sandbox.read("untracked.txt", in: slot.path) == "new")

            let ref = try #require(try await sandbox.release("chat:a/b:c")?.rescueRef)
            #expect(ref.wholeMatch(of: #/refs/switchboard/rescue/chat-a-b-c-\d+/#) != nil)
            #expect(try await sandbox.run("diff", "--name-only", branch, ref).split(separator: "\n") == ["Sources/a.txt", "staged.txt", "untracked.txt"])
            #expect(try await sandbox.run("show", ref + ":Sources/a.txt") == "changed")
            #expect(try await sandbox.run("rev-parse", branch) == tip)
            #expect(try await sandbox.run("rev-parse", ref + "^") == tip)
            #expect(try await sandbox.run("status", "--porcelain", in: slot.path).isEmpty && sandbox.read(".build/out/x", in: slot.path) == "big")

            // A slot that somebody changed while it was free is not lost either.
            try sandbox.write("late", "late.txt", in: slot.path)
            _ = try await sandbox.acquire("chat:next")
            let late = try await sandbox.run("for-each-ref", "--format=%(refname)", "refs/switchboard/rescue/chat-next-*")
            #expect(try await sandbox.run("show", late + ":late.txt") == "late")
            #expect(WorktreeSlotPool.refComponent("plan:..x y") == "plan---x-y")
        }
    }

    @Test func commitsOfADetachedHeadAndAnOpenRebaseSurviveTheRelease() async throws {
        try await SlotSandbox.with { sandbox in
            let slot = try await sandbox.acquire("chat:a"), branch = try #require(slot.branch)
            try sandbox.write("mine\n", "Sources/a.txt", in: slot.path)
            try await sandbox.commit("mine", in: slot.path)
            try sandbox.write("theirs\n", "Sources/a.txt")
            try await sandbox.commit("theirs")
            #expect(try await sandbox.git.run(["rebase", "main"], in: slot.path).succeeded == false)
            let release = try #require(try await sandbox.release("chat:a"))
            #expect(release.branch == nil && release.rescueRef != nil)
            // The branch is free for any slot, with its commit.
            _ = try await sandbox.acquire("chat:b")
            let back = try await sandbox.reacquire("chat:a", branch, preferred: 0)
            #expect(back.pathChanged && back.worktree.poolSlotIndex == 1 && sandbox.read("Sources/a.txt", in: back.worktree.path) == "mine\n")

            try await sandbox.run("checkout", "-q", "--detach", in: back.worktree.path)
            try sandbox.write("loose", "loose.txt", in: back.worktree.path)
            try await sandbox.commit("loose", in: back.worktree.path)
            let ref = try #require(try await sandbox.release("chat:a")?.rescueRef)
            #expect(try await sandbox.run("show", ref + ":loose.txt") == "loose")
        }
    }

    @Test func aReacquiredSlotKeepsTheCommitsAndItsPlaceWhenFree() async throws {
        try await SlotSandbox.with { sandbox in
            _ = try await sandbox.acquire("chat:other")
            let slot = try await sandbox.acquire("chat:a"), branch = try #require(slot.branch)
            try sandbox.write("work", "work.txt", in: slot.path)
            try await sandbox.commit("work", in: slot.path)
            _ = try await sandbox.release("chat:a")
            _ = try await sandbox.release("chat:other")
            let same = try await sandbox.reacquire("chat:a", branch, preferred: 1)
            #expect(!same.pathChanged && same.worktree.path == slot.path && same.worktree.poolDetached == nil && sandbox.read("work.txt", in: slot.path) == "work")

            _ = try await sandbox.release("chat:a")
            #expect(try await sandbox.acquire("chat:b", preferred: 1).poolSlotIndex == 1)
            let moved = try await sandbox.reacquire("chat:a", branch, preferred: 1)
            #expect(moved.pathChanged && moved.worktree.poolSlotIndex == 0 && sandbox.read("work.txt", in: moved.worktree.path) == "work")

            // A slot folder that was deleted: the lease ends, and git lets the branch go.
            try FileManager.default.removeItem(atPath: moved.worktree.path)
            #expect(try await sandbox.release("chat:a") == .init(slotIndex: 0))
            #expect(try await sandbox.reacquire("chat:a", branch, preferred: 0).worktree.path == moved.worktree.path)
        }
    }

    @Test func webPackagesAreClonedOncePerLockfile() async throws {
        try await SlotSandbox.with { sandbox in
            let stamp = "Web/node_modules/" + WorktreeSlotPool.stampName
            let without = try await sandbox.acquire("chat:none")
            #expect(sandbox.read(stamp, in: without.path) == nil)
            try sandbox.write("v1", "Web/node_modules/pkg/index.js")
            let slot = try await sandbox.acquire("chat:a")
            let digest = SHA256.hash(data: Data("lock 1".utf8)).map { String(format: "%02x", $0) }.joined()
            #expect(sandbox.read("Web/node_modules/pkg/index.js", in: slot.path) == "v1" && sandbox.read(stamp, in: slot.path) == digest)

            // The same lockfile keeps the packages; a new one replaces them.
            try sandbox.write("local", "Web/node_modules/local.js", in: slot.path)
            _ = try await sandbox.acquire("chat:a")
            #expect(sandbox.read("Web/node_modules/local.js", in: slot.path) == "local")
            // The project's lockfile is not the committed one yet, so its packages do not fit the slot.
            try sandbox.write("lock 2", "Web/package-lock.json")
            try sandbox.write("v2", "Web/node_modules/pkg/index.js")
            _ = try await sandbox.acquire("chat:a")
            #expect(sandbox.read("Web/node_modules/pkg/index.js", in: slot.path) == "v1")
            try await sandbox.commit("lock 2")
            _ = try await sandbox.acquire("chat:a")
            #expect(sandbox.read("Web/node_modules/pkg/index.js", in: slot.path) == "v2" && sandbox.read("Web/node_modules/local.js", in: slot.path) == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: slot.path + "/Web").sorted() == ["node_modules", "package-lock.json"])
        }
    }

    @Test func brokenBuildOutputIsDeletedOncePerCheckout() async throws {
        try await SlotSandbox.with { sandbox in
            let slot = try await sandbox.acquire("chat:a"), pool = sandbox.pool, broken = "error: unable to attach DB: error: accessing build database \"build.db\": disk I/O error"
            func fill() throws { for path in [".build/out/x", ".build/build.db", ".build/checkouts/x"] { try sandbox.write("x", path, in: slot.path) } }
            try fill()
            #expect(try pool.autoCleanBuildOutIfNeeded(slotPath: slot.path, errorOutput: "a.swift:1:1: error: cannot find 'x' in scope\nllbuild finished") == false)
            #expect(try pool.autoCleanBuildOutIfNeeded(slotPath: sandbox.repo.path, errorOutput: broken) == false)
            #expect(try pool.autoCleanBuildOutIfNeeded(slotPath: slot.path, errorOutput: broken))
            #expect(try FileManager.default.contentsOfDirectory(atPath: slot.path + "/.build") == ["checkouts"])
            try fill()
            #expect(try pool.autoCleanBuildOutIfNeeded(slotPath: slot.path, errorOutput: broken) == false)
            _ = try await sandbox.acquire("chat:a")
            #expect(try pool.autoCleanBuildOutIfNeeded(slotPath: slot.path, errorOutput: "error: invalid manifest"))
        }
    }

    @Test func aPlanKeepsItsSlotAndAPendingSlotIsHandedOver() async throws {
        try await SlotSandbox.with { sandbox in
            let slot = try await sandbox.acquire(SlotOwnerID.plan("p"))
            #expect(try await sandbox.release(SlotOwnerID.chat("p")) == nil)
            #expect(try await sandbox.owners() == ["0 plan:p"])
            #expect(SlotOwnerID.chatID(of: "chat:x") == "x" && SlotOwnerID.chatID(of: "plan:x") == nil)
            #expect(throws: GitWorktrees.Failure.self) { try sandbox.pool.transfer(slotPath: slot.path, from: "chat:x", to: "chat:y") }
            try sandbox.pool.transfer(slotPath: slot.path, from: "plan:p", to: "chat:y")
            #expect(try await sandbox.owners() == ["0 chat:y"])
        }
    }

    @Test func aPublishedSlotIsIdleAfterTwentyMinutes() async throws {
        try await SlotSandbox.with { sandbox in
            _ = try await sandbox.acquire("chat:a")
            let pool = sandbox.pool, path = sandbox.repo.path, shipped = Date().addingTimeInterval(5)
            func eligible(after seconds: TimeInterval) async throws -> [String] {
                try await pool.eligibleIdleShippedReleases(projectPath: path, now: shipped.addingTimeInterval(seconds)).map(\.ownerID)
            }
            #expect(try await eligible(after: 9_999).isEmpty)
            // Published before this chat had the slot.
            try await pool.markShipped(projectPath: path, ownerID: "chat:a", at: shipped.addingTimeInterval(-3600))
            #expect(try await eligible(after: 9_999).isEmpty)
            try await pool.markShipped(projectPath: path, ownerID: "chat:a", at: shipped)
            #expect(try await eligible(after: 1199).isEmpty)
            #expect(try await eligible(after: 1200) == ["chat:a"])
        }
    }

    @Test func aDamagedRegistryHandsOutNothing() async throws {
        try await SlotSandbox.with { sandbox in
            _ = try await sandbox.acquire("chat:a")
            let file = sandbox.stateRoot.appendingPathComponent("slot-owners.json")
            try Data("{".utf8).write(to: file)
            await #expect(throws: GitWorktrees.Failure.self) { try await sandbox.acquire("chat:b") }
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: sandbox.folder.appendingPathComponent("elsewhere"))
            await #expect(throws: (any Error).self) { try await sandbox.acquire("chat:b") }
        }
    }
}
