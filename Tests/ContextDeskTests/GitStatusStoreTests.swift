import Foundation
import Testing
import TestSupport
@testable import ContextCore
@testable import ContextDesk

@MainActor private func eventually(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

private func makeRepository() async throws -> URL {
    let repo = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
    let git = GitRunner()
    for arguments in [["init", "-q", "-b", "main"],
                      ["-c", "user.name=Test", "-c", "user.email=test@example.com", "-c", "commit.gpgsign=false",
                       "commit", "-q", "--allow-empty", "-m", "first"]] {
        #expect(try await git.run(arguments, in: repo.path).succeeded)
    }
    return repo
}

@Test @MainActor func gitStatusStoreFollowsTheGitDirectoryWithoutPolling() async throws {
    let repo = try await makeRepository()
    let plain = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: repo); try? FileManager.default.removeItem(at: plain) }
    let store = GitStatusStore()
    store.debounce = .milliseconds(50)
    store.track([repo.path, plain.path])
    #expect(await eventually { store.status(for: repo.path)?.branch == "main" })
    #expect(store.status(for: plain.path) == nil)

    // A branch switch made outside the app reaches the store through the watched git directory.
    #expect(try await GitRunner().run(["switch", "-q", "-c", "other"], in: repo.path).succeeded)
    #expect(await eventually { store.status(for: repo.path)?.branch == "other" })

    store.track([plain.path])
    #expect(store.status(for: repo.path) == nil)
}

@Test @MainActor func turnStartRecordsTheProjectBranchOnTheChat() async throws {
    let repo = try await makeRepository()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: repo); try? FileManager.default.removeItem(at: root) }
    let model = DeskModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let project = Project(path: repo.path)
    model.state.projects = [project]
    model.state.chats = [Chat(id: "chat", projectID: project.id, title: "Chat", model: "")]
    model.recordTurnBranch(threadID: "chat")
    #expect(await eventually { model.state.chats[0].turnBranch == "main" })

    #expect(try await GitRunner().run(["switch", "-q", "-c", "elsewhere"], in: repo.path).succeeded)
    model.gitStatus.setStatus(try await GitStatus.read(at: repo.path), for: repo.path)
    #expect(model.gitStatus.branchChange(for: model.state.chats[0], projectPath: repo.path) == GitBranchChange(from: "main", to: "elsewhere"))
    #expect(await model.gitStatus.switchBranch(repo.path, to: "main") == nil)
    #expect(try await GitStatus.read(at: repo.path)?.branch == "main")
}

@Test func branchSummaryInBothLanguages() {
    let status = GitStatus(branch: "main", upstream: "origin/main", ahead: 2, behind: 1, changedFiles: 3)
    #expect(GitBranchText.aheadBehind(status) == "↑2 ↓1")
    #expect(GitBranchText.aheadBehind(GitStatus(branch: "main", behind: 4)) == "↓4")
    #expect(GitBranchText.summary(status, language: .english) == "Branch: main\nUpstream: origin/main · ahead 2, behind 1\nUncommitted files: 3")
    #expect(GitBranchText.summary(status, language: .russian).hasPrefix("Ветка: main\n"))
    let change = GitBranchChange(from: "feature", to: "main")
    #expect(GitBranchText.changed(change, language: .english) == "Branch changed: this chat worked on feature, now main")
    #expect(GitBranchText.changed(change, language: .russian) == "Ветка сменилась: чат работал в feature, сейчас main")
    #expect(GitBranchText.switchBack("feature", language: .russian) == "Вернуть feature")
}

@Test func gitWatcherIgnoresObjectsAndTurnCheckpoints() {
    let roots = ["/repo/.git"]
    #expect(GitDirectoryWatcher.isRelevant("/repo/.git/HEAD", roots: roots))
    #expect(GitDirectoryWatcher.isRelevant("/repo/.git/refs/heads/main", roots: roots))
    #expect(!GitDirectoryWatcher.isRelevant("/repo/.git/objects/ab/cdef", roots: roots))
    #expect(!GitDirectoryWatcher.isRelevant("/repo/.git/refs/switchboard/checkpoints/chat/3", roots: roots))
    #expect(GitDirectoryWatcher.isRelevant("/repo/.git/refs/switchboardish", roots: roots))
}

private func makeGitFixture(in root: URL, name: String, body: String) throws -> URL {
    let url = root.appendingPathComponent(name)
    try "#!\(fixturePython)\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: url)
    return url
}

@Test @MainActor func gitStatusStoreCap4BackoffAndNoStarvationWithFourStalledFakes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    var stalledPaths: [String] = []
    for i in 1...4 {
        let dir = root.appendingPathComponent("stalled-\(i)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        stalledPaths.append(dir.path)
    }
    let healthyDir = root.appendingPathComponent("healthy")
    try FileManager.default.createDirectory(at: healthyDir, withIntermediateDirectories: true)
    let logFile = root.appendingPathComponent("calls.log")
    let activeDir = root.appendingPathComponent("active")
    let maxFile = root.appendingPathComponent("max-concurrent.txt")
    try FileManager.default.createDirectory(at: activeDir, withIntermediateDirectories: true)

    // Fake git: stalled-* sleeps 30s (triggering timeout), healthy returns valid porcelain v2 immediately.
    let fakeGit = try makeGitFixture(in: root, name: "fake-git", body: """
    import os, signal, sys, time
    signal.signal(signal.SIGTERM, lambda s, f: sys.exit(143))
    cwd = os.getcwd()
    active_dir = \(String(reflecting: activeDir.path))
    marker = os.path.join(active_dir, str(os.getpid()))
    try:
        with open(marker, "w") as f: f.write(cwd)
        # Count only live PIDs: a timed-out process escalated to SIGKILL cannot run its finally block.
        current = 0
        for name in os.listdir(active_dir):
            try:
                os.kill(int(name), 0)
                current += 1
            except (ProcessLookupError, ValueError):
                pass
            except PermissionError:
                current += 1
        prev = 0
        try:
            with open(\(String(reflecting: maxFile.path))) as f: prev = int(f.read().strip() or "0")
        except FileNotFoundError:
            pass
        if current > prev:
            with open(\(String(reflecting: maxFile.path)), "w") as f: f.write(str(current))
        with open(\(String(reflecting: logFile.path)), "a") as f: f.write(os.path.basename(cwd) + "\\n")
        if os.path.basename(cwd).startswith("stalled-"):
            time.sleep(30)
        else:
            sys.stdout.write("# branch.oid 1234567890abcdef\\x00# branch.head main\\x00")
            sys.stdout.flush()
    finally:
        try: os.unlink(marker)
        except FileNotFoundError: pass
    """)

    let tracker = GitAbandonedTracker(maxAbandoned: 8)
    var runner = GitRunner(executable: fakeGit.path, timeout: 0.6, passesDirectoryFlag: false)
    runner.abandonedTracker = tracker
    let limiter = AsyncConcurrencyLimiter(limit: 4)
    let store = GitStatusStore(runner: runner, watchesFileSystem: false, limiter: limiter, abandonedTracker: tracker)
    store.debounce = .zero
    var clock = Date(timeIntervalSince1970: 1_000_000)
    store.now = { clock }

    // First wave: 4 stalled repos + 1 healthy repo -> healthy completes <= 12 s.
    let wave1Start = Date()
    store.track(stalledPaths + [healthyDir.path])
    #expect(await eventually(12) { store.status(for: healthyDir.path)?.branch == "main" })
    #expect(Date().timeIntervalSince(wave1Start) <= 12.0)

    // Wait for all 4 stalled repos to finish timing out and enter 30s backoff.
    #expect(await eventually(5) { stalledPaths.allSatisfy { store.backoffDeadline(for: $0) != nil } })
    for path in stalledPaths {
        #expect(store.backoffDeadline(for: path) == clock.addingTimeInterval(30))
    }
    #expect(limiter.availablePermits == 4)

    // Verify concurrency never exceeded cap = 4.
    let maxSeen = Int((try? String(contentsOf: maxFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)) ?? "0") ?? 0
    #expect(maxSeen <= 4)

    // Second wave while stalled repos are in backoff: healthy completes <= 2 s without re-launching stalled fakes.
    let callsBefore = ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n").count
    store.setStatus(nil, for: healthyDir.path)
    let wave2Start = Date()
    store.refreshAll()
    #expect(await eventually(2) { store.status(for: healthyDir.path)?.branch == "main" })
    #expect(Date().timeIntervalSince(wave2Start) <= 2.0)
    let callsAfter = ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n")
    let newCalls = callsAfter.dropFirst(callsBefore)
    #expect(newCalls.allSatisfy { $0 == "healthy" })

    // Escalate backoff (30s -> 60s -> 120s) and verify explicit refresh resets it.
    clock = clock.addingTimeInterval(31)
    store.refresh(stalledPaths[0], after: .zero)
    #expect(await eventually(5) { store.backoffDeadline(for: stalledPaths[0]) == clock.addingTimeInterval(60) })
    store.refresh(stalledPaths[0], after: .zero, explicit: true)
    // Explicit refresh clears backoff immediately before the new probe runs.
    #expect(store.backoffDeadline(for: stalledPaths[0]) == nil)
}

@Test @MainActor func gitStatusStoreCurrentStatusJoinsInFlightAndFailsFastOnAbandoned() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let callsFile = root.appendingPathComponent("calls.log")

    let slowGit = try makeGitFixture(in: root, name: "slow-git", body: """
    import sys, time
    with open(\(String(reflecting: callsFile.path)), "a") as f: f.write("call\\n")
    time.sleep(0.3)
    sys.stdout.write("# branch.oid abcdef1234567890\\x00# branch.head feature\\x00")
    sys.stdout.flush()
    """)

    let tracker = GitAbandonedTracker(maxAbandoned: 8)
    var runner = GitRunner(executable: slowGit.path, timeout: 5, passesDirectoryFlag: false)
    runner.abandonedTracker = tracker
    let store = GitStatusStore(runner: runner, watchesFileSystem: false, abandonedTracker: tracker)

    // Two concurrent currentStatus calls join the same in-flight git read (only 1 process spawned).
    async let first = store.currentStatus(root.path)
    async let second = store.currentStatus(root.path)
    let (s1, s2) = await (first, second)
    #expect(s1?.branch == "feature")
    #expect(s2?.branch == "feature")
    let callLines = ((try? String(contentsOf: callsFile, encoding: .utf8)) ?? "").split(separator: "\n")
    #expect(callLines.count == 1)

    // Recording an abandoned PID for the repo causes currentStatus to fail fast without spawning git.
    store.setStatus(GitStatus(branch: "cached"), for: root.path)
    tracker.record(pid: 999_001, directory: root.path, monitorExit: false)
    let t0 = Date()
    let fast = await store.currentStatus(root.path)
    #expect(fast?.branch == "cached")
    #expect(Date().timeIntervalSince(t0) < 0.1)
    let callLinesAfter = ((try? String(contentsOf: callsFile, encoding: .utf8)) ?? "").split(separator: "\n")
    #expect(callLinesAfter.count == 1)
    tracker.markReaped(pid: 999_001)
}
