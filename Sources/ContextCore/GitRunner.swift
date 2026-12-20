import Darwin
import Foundation
import os

/// Tracks child processes that did not exit within the bounded `SIGKILL` grace window (for example,
/// stuck in uninterruptible I/O on a stalled mount). Per-repo tracking skips new background probes
/// until the PID is reaped, and a global cap (`maxAbandoned = 8`) bounds leaked processes across both
/// background and interactive commands.
public final class GitAbandonedTracker: @unchecked Sendable {
    public static let defaultMaxAbandoned = 8
    public static let shared = GitAbandonedTracker(maxAbandoned: defaultMaxAbandoned)

    private static let reaperQueue = DispatchQueue(label: "local.daniil.switchboard.git-abandoned-reaper", qos: .utility)

    private struct Entry {
        let pid: Int32
        let repoKey: String
        var reaper: DispatchSourceProcess?
    }

    private struct State {
        var entries: [Int32: Entry] = [:]
        var byRepo: [String: Set<Int32>] = [:]
    }

    public let maxAbandoned: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(maxAbandoned: Int = defaultMaxAbandoned) {
        self.maxAbandoned = max(1, maxAbandoned)
    }

    public static func normalizeRepo(_ directory: String) -> String {
        URL(fileURLWithPath: directory).standardizedFileURL.path
    }

    /// Records an abandoned process for `directory`. When `monitorExit` is true, attaches a background
    /// process source to reap the child and clear its entry once the kernel eventually terminates it.
    public func record(pid: Int32, directory: String, monitorExit: Bool = true) {
        let key = Self.normalizeRepo(directory)
        let source: DispatchSourceProcess?
        if monitorExit, pid > 0 {
            let procSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: Self.reaperQueue)
            procSource.setEventHandler { [weak self] in
                self?.reapAbandoned(pid: pid, retryMs: 1)
            }
            source = procSource
        } else {
            source = nil
        }
        state.withLock { s in
            s.entries[pid]?.reaper?.cancel()
            s.entries[pid] = Entry(pid: pid, repoKey: key, reaper: source)
            s.byRepo[key, default: []].insert(pid)
        }
        if let source {
            source.resume()
            // Re-check immediately in case the process exited before the kqueue filter attached.
            Self.reaperQueue.async { [weak self] in
                var status: Int32 = 0
                let reaped = waitpid(pid, &status, WNOHANG)
                if reaped == pid || (reaped == -1 && errno == ECHILD) {
                    self?.markReaped(pid: pid)
                }
            }
        }
    }

    private func reapAbandoned(pid: Int32, retryMs: Int) {
        var status: Int32 = 0
        let reaped = waitpid(pid, &status, WNOHANG)
        if reaped == pid || (reaped == -1 && errno == ECHILD) {
            markReaped(pid: pid)
            return
        }
        let stillTracked = state.withLock { $0.entries[pid] != nil }
        guard stillTracked else { return }
        let nextRetry = min(retryMs * 2, 20)
        Self.reaperQueue.asyncAfter(deadline: .now() + .milliseconds(retryMs)) { [weak self] in
            self?.reapAbandoned(pid: pid, retryMs: nextRetry)
        }
    }

    /// Marks `pid` as reaped and removes it from both per-repo and global tracking.
    public func markReaped(pid: Int32) {
        let source: DispatchSourceProcess? = state.withLock { s in
            guard let entry = s.entries.removeValue(forKey: pid) else { return nil }
            if var set = s.byRepo[entry.repoKey] {
                set.remove(pid)
                if set.isEmpty { s.byRepo.removeValue(forKey: entry.repoKey) } else { s.byRepo[entry.repoKey] = set }
            }
            return entry.reaper
        }
        source?.cancel()
    }

    public func hasAbandoned(for directory: String) -> Bool {
        let key = Self.normalizeRepo(directory)
        return state.withLock { !($0.byRepo[key]?.isEmpty ?? true) }
    }

    public var abandonedCount: Int {
        state.withLock { $0.entries.count }
    }

    public var isAtGlobalLimit: Bool {
        state.withLock { $0.entries.count >= maxAbandoned }
    }

    /// True when a background probe for `directory` is allowed to launch.
    public func canStartBackgroundProbe(for directory: String) -> Bool {
        let key = Self.normalizeRepo(directory)
        return state.withLock { s in
            s.entries.count < maxAbandoned && (s.byRepo[key]?.isEmpty ?? true)
        }
    }
}

/// Runs read-mostly `git` commands for the app's own features (branch status, checkpoints, turn diffs).
/// Never prompts: no terminal, no askpass, no optional index locks, so it cannot block or race an agent's git.
/// Each call runs once; a timeout, launch failure, or abandoned child is reported, never retried.
public struct GitRunner: Sendable {
    public struct Result: Equatable, Sendable {
        public var status: Int32
        public var output: Data
        public var errors: String

        public var succeeded: Bool { status == 0 }
        public var text: String { String(decoding: output, as: UTF8.self) }
    }

    public enum Failure: Error, Equatable, Sendable {
        case launch(String)
        case timedOut
        /// Child process did not exit within the bounded `SIGKILL` wait window and was left tracked.
        case abandoned(pid: Int32)
    }

    public var executable: String
    public var timeout: TimeInterval
    /// Extra environment, for example `GIT_INDEX_FILE` for a private index.
    public var environment: [String: String]

    /// True for git (`-C directory`); other tools such as `gh` run with `directory` as their working directory.
    public var passesDirectoryFlag: Bool

    /// Shared or test-injected abandoned-process tracker.
    package var abandonedTracker: GitAbandonedTracker = .shared
    /// Grace period between `SIGTERM` and `SIGKILL` to the child's process group.
    package var termGrace: Duration = .milliseconds(200)
    /// Bounded wait after `SIGKILL` before marking the child `.abandoned(pid:)`.
    package var killWait: Duration = .milliseconds(500)
    /// Test seam: when returning true for a timed-out PID, cleans up the test child and surfaces `.abandoned(pid:)`.
    package var simulateAbandoned: (@Sendable (Int32) -> Bool)? = nil

    public init(executable: String = "/usr/bin/git", timeout: TimeInterval = 10, environment: [String: String] = [:],
                passesDirectoryFlag: Bool = true) {
        self.executable = executable; self.timeout = timeout; self.environment = environment
        self.passesDirectoryFlag = passesDirectoryFlag
    }

    /// The GitHub CLI (`gh`) with the same guarantees: no prompts, no colour, no update notice, `directory` as cwd.
    /// Nil when `gh` is not installed. It uses the user's own `gh` sign-in.
    public static func gitHub(timeout: TimeInterval = 30, searchPaths: [String] = GitRunner.gitHubSearchPaths) -> GitRunner? {
        guard let path = searchPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        return GitRunner(executable: path, timeout: timeout,
                         environment: ["GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "NO_COLOR": "1",
                                       "GH_PAGER": "cat", "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"],
                         passesDirectoryFlag: false)
    }

    public static let gitHubSearchPaths = ["/opt/homebrew/bin/gh", "/usr/local/bin/gh",
                                           FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/gh").path]

    private static let controlQueue = DispatchQueue(label: "local.daniil.switchboard.git-runner.control", qos: .utility, attributes: .concurrent)
    private static let stdinQueue = DispatchQueue(label: "local.daniil.switchboard.git-runner.stdin", qos: .utility, attributes: .concurrent)

    /// `git -C directory arguments...` (or the tool in `directory`); `input` is written to stdin.
    public func run(_ arguments: [String], in directory: String, input: Data? = nil) async throws(Failure) -> Result {
        if Task.isCancelled { throw .timedOut }

        var stdoutPipe: [Int32] = [-1, -1]
        var stderrPipe: [Int32] = [-1, -1]
        var stdinPipe: [Int32] = [-1, -1]

        func closeIfOpen(_ fd: inout Int32) {
            if fd >= 0 { Darwin.close(fd); fd = -1 }
        }

        guard pipe(&stdoutPipe) == 0 else {
            throw .launch(String(cString: strerror(errno)))
        }
        guard pipe(&stderrPipe) == 0 else {
            closeIfOpen(&stdoutPipe[0]); closeIfOpen(&stdoutPipe[1])
            throw .launch(String(cString: strerror(errno)))
        }
        if input != nil {
            guard pipe(&stdinPipe) == 0 else {
                closeIfOpen(&stdoutPipe[0]); closeIfOpen(&stdoutPipe[1])
                closeIfOpen(&stderrPipe[0]); closeIfOpen(&stderrPipe[1])
                throw .launch(String(cString: strerror(errno)))
            }
        }

        // Prevent parent-side pipe fds from leaking into unrelated concurrent spawns.
        for fd in [stdoutPipe[0], stdoutPipe[1], stderrPipe[0], stderrPipe[1], stdinPipe[0], stdinPipe[1]] where fd >= 0 {
            _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addchdir_np(&fileActions, directory)
        posix_spawn_file_actions_adddup2(&fileActions, stdoutPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderrPipe[1], STDERR_FILENO)
        if input != nil {
            posix_spawn_file_actions_adddup2(&fileActions, stdinPipe[0], STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // Separate process group (pgid == pid) so killpg terminates both the child and any grandchildren.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [executable] + (passesDirectoryFlag ? ["-C", directory] + arguments : arguments)
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "CLAUDECODE")
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_OPTIONAL_LOCKS"] = "0"
        environment["GIT_ASKPASS"] = "/usr/bin/false"
        environment["SSH_ASKPASS"] = "/usr/bin/false"
        environment["LC_ALL"] = "C"
        environment.merge(self.environment) { _, new in new }
        let envStrings = environment.map { "\($0.key)=\($0.value)" }

        var argv: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var envp: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in argv { free(ptr) }
            for ptr in envp { free(ptr) }
        }

        var pid: pid_t = 0
        let spawnRC = posix_spawn(&pid, executable, &fileActions, &attr, &argv, &envp)

        // Close child-side fds in the parent unconditionally.
        closeIfOpen(&stdoutPipe[1])
        closeIfOpen(&stderrPipe[1])
        closeIfOpen(&stdinPipe[0])

        guard spawnRC == 0, pid > 0 else {
            closeIfOpen(&stdoutPipe[0])
            closeIfOpen(&stderrPipe[0])
            closeIfOpen(&stdinPipe[1])
            throw .launch(String(cString: strerror(spawnRC)))
        }

        // Attach non-blocking pipe readers and process exit monitor immediately after launch.
        let outputs = NonBlockingPipeCollector(fd: stdoutPipe[0])
        let errors = NonBlockingPipeCollector(fd: stderrPipe[0])
        let exitMonitor = ProcessExitMonitor(pid: pid)

        if let input {
            let stdinWrite = stdinPipe[1]
            _ = fcntl(stdinWrite, F_SETNOSIGPIPE, 1)
            Self.stdinQueue.async {
                defer { Darwin.close(stdinWrite) }
                input.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { return }
                    var offset = 0
                    while offset < rawBuffer.count {
                        let written = Darwin.write(stdinWrite, base.advanced(by: offset), rawBuffer.count - offset)
                        if written > 0 {
                            offset += written
                        } else if written < 0 && errno == EINTR {
                            continue
                        } else {
                            break
                        }
                    }
                }
            }
        }

        enum RaceOutcome: Sendable {
            case completed(status: Int32, output: Data, errors: Data)
            case timedOutOrCancelled
        }

        let gate = SingleResumeGate<RaceOutcome>()
        let effectiveTimeout = max(timeout, 0.05)

        let timer = DispatchSource.makeTimerSource(queue: Self.controlQueue)
        timer.schedule(deadline: .now() + effectiveTimeout)
        timer.setEventHandler { gate.resolve(.timedOutOrCancelled) }
        timer.resume()
        defer { timer.cancel() }

        let completionTask = Task {
            let status = await exitMonitor.wait()
            async let out = outputs.finish()
            async let err = errors.finish()
            gate.resolve(.completed(status: status, output: await out, errors: await err))
        }

        let outcome = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            gate.resolve(.timedOutOrCancelled)
        }

        switch outcome {
        case .completed(let status, let data, let message):
            return Result(status: status, output: data,
                          errors: String(decoding: message, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        case .timedOutOrCancelled:
            completionTask.cancel()
            if let simulateAbandoned, simulateAbandoned(pid) {
                // Cleanly terminate the real test child so unit tests never leak OS processes,
                // while exercising the exact `.abandoned(pid:)` tracking & error path.
                _ = killpg(pid, SIGKILL)
                _ = await exitMonitor.wait(for: .milliseconds(200))
                exitMonitor.stopMonitoring()
                outputs.cancel()
                errors.cancel()
                abandonedTracker.record(pid: pid, directory: directory, monitorExit: false)
                throw .abandoned(pid: pid)
            }

            // Escalate SIGTERM -> termGrace (200 ms) -> SIGKILL -> killWait (500 ms) to the whole process group.
            _ = killpg(pid, SIGTERM)
            if await exitMonitor.wait(for: termGrace) == nil {
                _ = killpg(pid, SIGKILL)
                _ = await exitMonitor.wait(for: killWait)
            }
            outputs.cancel()
            errors.cancel()

            if !exitMonitor.hasExited {
                exitMonitor.stopMonitoring()
                abandonedTracker.record(pid: pid, directory: directory, monitorExit: true)
                throw .abandoned(pid: pid)
            }
            throw .timedOut
        }
    }
}

/// Lock-protected single-resume continuation gate. Guarantees the continuation is resumed at most once
/// across concurrent exit, timeout, and cancellation callbacks.
private final class SingleResumeGate<Value: Sendable>: @unchecked Sendable {
    private struct State {
        var value: Value?
        var continuation: CheckedContinuation<Value, Never>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func resolve(_ value: Value) {
        let continuation: CheckedContinuation<Value, Never>? = state.withLock { s in
            guard s.value == nil else { return nil }
            s.value = value
            let waiting = s.continuation
            s.continuation = nil
            return waiting
        }
        continuation?.resume(returning: value)
    }

    func wait() async -> Value {
        await withCheckedContinuation { continuation in
            let ready: Value? = state.withLock { s in
                if let value = s.value { return value }
                s.continuation = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// Non-blocking `O_NONBLOCK` + `DispatchSource.makeReadSource` pipe collector.
/// Owns `fd` and closes it strictly inside the dispatch source's cancel handler.
private final class NonBlockingPipeCollector: @unchecked Sendable {
    private static let ioQueue = DispatchQueue(label: "local.daniil.switchboard.git-runner.pipe", qos: .utility, attributes: .concurrent)

    private struct State {
        var data = Data()
        var waiter: CheckedContinuation<Data, Never>?
        var done = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let source: DispatchSourceRead

    init(fd: Int32) {
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: Self.ioQueue)
        self.source = readSource

        readSource.setEventHandler { [weak self] in
            guard let self else { readSource.cancel(); return }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count > 0 {
                    let chunk = Data(bytes: &buffer, count: count)
                    self.state.withLock { $0.data.append(chunk) }
                } else if count == 0 {
                    readSource.cancel()
                    return
                } else {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { return }
                    readSource.cancel()
                    return
                }
            }
        }

        readSource.setCancelHandler { [weak self] in
            Darwin.close(fd)
            guard let self else { return }
            let result: (CheckedContinuation<Data, Never>?, Data) = self.state.withLock { s in
                s.done = true
                let waiting = s.waiter
                s.waiter = nil
                return (waiting, s.data)
            }
            result.0?.resume(returning: result.1)
        }

        readSource.resume()
    }

    func cancel() {
        source.cancel()
    }

    func finish() async -> Data {
        await withCheckedContinuation { continuation in
            let ready: Data? = state.withLock { s in
                if s.done { return s.data }
                s.waiter = continuation
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }
}

/// Event-driven child process exit monitor backed by `DispatchSource.makeProcessSource` and non-blocking `waitpid`.
private final class ProcessExitMonitor: @unchecked Sendable {
    private static let queue = DispatchQueue(label: "local.daniil.switchboard.git-runner.exit", qos: .utility)

    private struct State {
        var status: Int32?
        var waiters: [CheckedContinuation<Int32, Never>] = []
        var stopped = false
    }

    private let pid: Int32
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let source: DispatchSourceProcess

    init(pid: Int32) {
        self.pid = pid
        let procSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: Self.queue)
        self.source = procSource
        procSource.setEventHandler { [weak self] in
            self?.handleExitEvent(retryMs: 1)
        }
        procSource.resume()
        // Check immediately in case the child exited before the kqueue filter attached.
        tryReap()
    }

    /// XNU posts `NOTE_EXIT` in `exit1()` slightly before `p_stat` transitions to `SZOMB`,
    /// so `waitpid(WNOHANG)` can return `0` on the first callback under load. Retry with a
    /// brief bounded backoff on `Self.queue` until reaped or monitoring stops.
    private func handleExitEvent(retryMs: Int) {
        if tryReap() { return }
        let stillWaiting = state.withLock { $0.status == nil && !$0.stopped }
        guard stillWaiting else { return }
        let nextRetry = min(retryMs * 2, 10)
        Self.queue.asyncAfter(deadline: .now() + .milliseconds(retryMs)) { [weak self] in
            self?.handleExitEvent(retryMs: nextRetry)
        }
    }

    var hasExited: Bool {
        state.withLock { $0.status != nil }
    }

    func stopMonitoring() {
        let toCancel: (Bool, [CheckedContinuation<Int32, Never>]) = state.withLock { s in
            guard !s.stopped else { return (false, []) }
            s.stopped = true
            let waiting = s.waiters
            s.waiters.removeAll()
            return (true, waiting)
        }
        if toCancel.0 { source.cancel() }
        for continuation in toCancel.1 { continuation.resume(returning: -1) }
    }

    func wait() async -> Int32 {
        tryReap()
        return await withCheckedContinuation { continuation in
            let ready: Int32? = state.withLock { s in
                if let status = s.status { return status }
                if s.stopped { return -1 }
                s.waiters.append(continuation)
                return nil
            }
            if let ready { continuation.resume(returning: ready) }
        }
    }

    /// Waits at most `duration` for the process to exit; returns exit status or `nil` if still running.
    func wait(for duration: Duration) async -> Int32? {
        tryReap()
        if let status = state.withLock({ $0.status }) { return status }
        let gate = SingleResumeGate<Int32?>()
        let timer = DispatchSource.makeTimerSource(queue: Self.queue)
        let nanos = max(1_000_000, Int64(duration.components.seconds) * 1_000_000_000 + duration.components.attoseconds / 1_000_000_000)
        timer.schedule(deadline: .now() + .nanoseconds(Int(min(nanos, Int64(Int.max)))))
        timer.setEventHandler { gate.resolve(nil) }
        timer.resume()
        defer { timer.cancel() }

        let task = Task {
            let status = await self.wait()
            gate.resolve(status)
        }
        let result = await gate.wait()
        task.cancel()
        return result
    }

    @discardableResult
    private func tryReap() -> Bool {
        let waitersToResume: (Int32, [CheckedContinuation<Int32, Never>])? = state.withLock { s in
            guard s.status == nil, !s.stopped else { return nil }
            var rawStatus: Int32 = 0
            let reaped = waitpid(pid, &rawStatus, WNOHANG)
            guard reaped == pid || (reaped == -1 && errno == ECHILD) else { return nil }
            let code: Int32
            if reaped == pid {
                let signal = rawStatus & 0x7f
                if signal == 0 {
                    code = (rawStatus >> 8) & 0xff
                } else {
                    code = 128 + signal
                }
            } else {
                code = -1
            }
            s.status = code
            s.stopped = true
            let waiting = s.waiters
            s.waiters.removeAll()
            return (code, waiting)
        }
        if let (code, waiters) = waitersToResume {
            source.cancel()
            for continuation in waiters { continuation.resume(returning: code) }
            return true
        }
        return state.withLock { $0.status != nil }
    }
}
