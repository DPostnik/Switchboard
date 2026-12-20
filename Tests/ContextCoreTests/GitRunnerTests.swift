import Darwin
import Foundation
import Testing
import TestSupport
@testable import ContextCore

@Test func gitRunnerReportsOutputStatusAndInput() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let git = GitRunner()
    #expect(try await git.run(["init", "-q", "-b", "main"], in: root.path).succeeded)
    let branch = try await git.run(["symbolic-ref", "--short", "HEAD"], in: root.path)
    #expect(branch.succeeded && branch.text == "main\n")
    // stdin reaches git; a large output drains without stalling.
    let blob = Data(String(repeating: "x", count: 300_000).utf8)
    let hash = try await git.run(["hash-object", "-w", "--stdin"], in: root.path, input: blob)
    #expect(hash.succeeded && hash.text.count == 41)
    let back = try await git.run(["cat-file", "-p", hash.text.trimmingCharacters(in: .whitespacesAndNewlines)], in: root.path)
    #expect(back.output == blob)
    let failed = try await git.run(["rev-parse", "--verify", "missing-ref"], in: root.path)
    #expect(!failed.succeeded && !failed.errors.isEmpty)
    await #expect(throws: GitRunner.Failure.self) {
        try await GitRunner(executable: "/nonexistent/git").run(["status"], in: root.path)
    }
}

@Test func gitHubRunnerUsesTheFolderAsWorkingDirectory() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    #expect(GitRunner.gitHub(searchPaths: ["/nonexistent/gh"]) == nil)
    // A stand-in tool: /bin/pwd shows the working directory and receives no "-C" flag.
    let tool = try #require(GitRunner.gitHub(searchPaths: ["/bin/pwd"]))
    let result = try await tool.run([], in: root.path)
    #expect(result.succeeded && result.text.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix(root.lastPathComponent))
}

private func makeFixtureScript(in root: URL, name: String, body: String) throws -> URL {
    let url = root.appendingPathComponent(name)
    try "#!\(fixturePython)\n\(body)\n".write(to: url, atomically: true, encoding: .utf8)
    try installFixtureExecutable(at: url)
    return url
}

@Test func gitRunnerTimeoutCancelLargeOutputAndGrandchildKillpg() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // 1. >1 MB stdout + stderr drains cleanly via non-blocking DispatchSource without stalling.
    let bigScript = try makeFixtureScript(in: root, name: "big-output", body: """
    import sys
    sys.stdout.write("A" * 1_500_000)
    sys.stdout.flush()
    sys.stderr.write("E" * 64_000)
    sys.stderr.flush()
    """)
    let bigRunner = GitRunner(executable: bigScript.path, timeout: 10, passesDirectoryFlag: false)
    let bigResult = try await bigRunner.run([], in: root.path)
    #expect(bigResult.succeeded)
    #expect(bigResult.output.count == 1_500_000)
    #expect(bigResult.errors.count == 64_000)

    // 2. Timeout terminates a sleeping child promptly.
    let sleepScript = try makeFixtureScript(in: root, name: "sleeper", body: """
    import time
    time.sleep(30)
    """)
    let timeoutRunner = GitRunner(executable: sleepScript.path, timeout: 0.25, passesDirectoryFlag: false)
    let t0 = Date()
    await #expect(throws: GitRunner.Failure.timedOut) {
        try await timeoutRunner.run([], in: root.path)
    }
    #expect(Date().timeIntervalSince(t0) < 3.0)

    // 3. Task cancellation terminates the child promptly without hanging.
    let cancelRunner = GitRunner(executable: sleepScript.path, timeout: 30, passesDirectoryFlag: false)
    let cancelStart = Date()
    let cancelTask = Task {
        try await cancelRunner.run([], in: root.path)
    }
    try await Task.sleep(for: .milliseconds(150))
    cancelTask.cancel()
    await #expect(throws: GitRunner.Failure.timedOut) {
        _ = try await cancelTask.value
    }
    #expect(Date().timeIntervalSince(cancelStart) < 3.0)

    // 4. Grandchild holding stdout pipe open is killed via killpg when parent times out.
    let pidFile = root.appendingPathComponent("grandchild.pid")
    let grandchildScript = try makeFixtureScript(in: root, name: "grandchild-pipe", body: """
    import os, subprocess, sys, time
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
    with open(\(String(reflecting: pidFile.path)), "w") as f:
        f.write(str(child.pid))
    sys.stdout.write("started\\n")
    sys.stdout.flush()
    time.sleep(60)
    """)
    let grandchildRunner = GitRunner(executable: grandchildScript.path, timeout: 0.4, passesDirectoryFlag: false)
    let gcStart = Date()
    await #expect(throws: GitRunner.Failure.timedOut) {
        try await grandchildRunner.run([], in: root.path)
    }
    #expect(Date().timeIntervalSince(gcStart) < 3.0)
    if let pidText = try? String(contentsOf: pidFile, encoding: .utf8),
       let grandchildPID = Int32(pidText.trimmingCharacters(in: .whitespacesAndNewlines)) {
        // Allow kernel a brief moment to complete process teardown after killpg.
        try await Task.sleep(for: .milliseconds(100))
        let alive = (kill(grandchildPID, 0) == 0)
        #expect(!alive)
    } else {
        Issue.record("Expected grandchild PID file to be written")
    }
}

@Test func gitRunnerAbandonedSeamTrackerAndMutatingCallers() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let sleepScript = try makeFixtureScript(in: root, name: "hang-git", body: """
    import time
    time.sleep(30)
    """)

    let tracker = GitAbandonedTracker(maxAbandoned: 8)
    var runner = GitRunner(executable: sleepScript.path, timeout: 0.15, passesDirectoryFlag: false)
    runner.abandonedTracker = tracker
    runner.simulateAbandoned = { _ in true }

    // 1. Direct GitRunner.run surfaces .abandoned(pid:) and records it in the tracker.
    var capturedPID: Int32 = 0
    do {
        _ = try await runner.run([], in: root.path)
        Issue.record("Expected .abandoned failure")
    } catch let failure as GitRunner.Failure {
        if case .abandoned(let pid) = failure {
            capturedPID = pid
            #expect(pid > 0)
        } else {
            Issue.record("Unexpected failure: \(failure)")
        }
    }
    #expect(tracker.hasAbandoned(for: root.path))
    #expect(tracker.abandonedCount == 1)
    #expect(!tracker.canStartBackgroundProbe(for: root.path))

    // 2. Mutating/interactive callers surface explicit abandoned errors (never silently succeed).
    let switchError = await GitStatus.switchBranch("main", at: root.path, runner: runner)
    #expect(switchError?.contains("PID") == true)

    let worktrees = GitWorktrees(root: root.appendingPathComponent("wt"), git: runner)
    do {
        _ = try await worktrees.list(projectPath: root.path)
        Issue.record("Expected GitWorktrees.Failure on abandoned git")
    } catch {
        #expect(error.message.contains("PID"))
    }

    let checkpoints = GitCheckpoints(git: runner)
    do {
        _ = try await checkpoints.snapshot(root: root.path, chatID: "chat-1", previous: nil)
        Issue.record("Expected GitCheckpoints.Failure on abandoned git")
    } catch {
        #expect(error.localizedDescription.contains("PID"))
    }

    // 3. Global maxAbandoned = 8 cap blocks background probes on unrelated healthy repos until reaped.
    let syntheticTracker = GitAbandonedTracker(maxAbandoned: 8)
    for i in 1...8 {
        syntheticTracker.record(pid: Int32(900_000 + i), directory: root.appendingPathComponent("repo-\(i)").path, monitorExit: false)
    }
    #expect(syntheticTracker.isAtGlobalLimit)
    let healthyPath = root.appendingPathComponent("healthy").path
    #expect(!syntheticTracker.canStartBackgroundProbe(for: healthyPath))

    // Reap one PID to drop below 8 and verify background probes resume for healthy repos.
    syntheticTracker.markReaped(pid: 900_001)
    #expect(!syntheticTracker.isAtGlobalLimit)
    #expect(syntheticTracker.canStartBackgroundProbe(for: healthyPath))
    #expect(!syntheticTracker.canStartBackgroundProbe(for: root.appendingPathComponent("repo-2").path))
    tracker.markReaped(pid: capturedPID)
}

@Test func asyncConcurrencyLimiterEnforcesCapAndCancelsQueuedWaitersWithoutLeak() async throws {
    let limiter = AsyncConcurrencyLimiter(limit: 2)
    #expect(limiter.availablePermits == 2)

    // Occupy both permits.
    try await limiter.acquire()
    try await limiter.acquire()
    #expect(limiter.availablePermits == 0)

    // Queue 3 waiters and cancel 2 of them while queued.
    let waiter1 = Task { try await limiter.acquire() }
    let waiter2 = Task { try await limiter.acquire() }
    let waiter3 = Task {
        try await limiter.withPermit {
            return 42
        }
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(limiter.waiterCount == 3)

    waiter1.cancel()
    waiter2.cancel()
    await #expect(throws: CancellationError.self) { try await waiter1.value }
    await #expect(throws: CancellationError.self) { try await waiter2.value }
    #expect(limiter.waiterCount == 1)

    // Release one permit: waiter3 gets it, finishes, and releases it back.
    limiter.release()
    #expect(try await waiter3.value == 42)
    limiter.release()

    // No permit leaked: both permits are available again.
    #expect(limiter.availablePermits == 2)
    #expect(limiter.waiterCount == 0)
}
