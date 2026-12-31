import Foundation
import Darwin
import os
import AppCore

/// Ordered, bounded JSONL transport. A dropped/invalid frame closes the stream; no request is replayed.
actor ClaudeWire {
    nonisolated let frames: AsyncStream<JSONValue>
    private let sink: AsyncStream<JSONValue>.Continuation
    private var process: Process?
    private var stdin: Pipe?
    private var stdout: Pipe?
    private var stderr: Pipe?
    private var reader: Task<Void, Never>?
    // Only the in-sandbox token launcher emits the prelude. Keep the stream so a marker or EOF
    // received before the caller starts waiting is observed as well.
    private var boundaryStartup: AsyncThrowingStream<Void, any Error>?
    private var startupSignal: AsyncThrowingStream<Void, any Error>.Continuation?
    private var startupBuffer = Data()
    private var lineBuffer = JSONLineBuffer(maximumLineBytes: 4 * 1024 * 1024)
    private let decoder = JSONDecoder()
    private var pending: [String: CheckedContinuation<JSONValue, any Error>] = [:]
    /// Read-only requests that timed out; their late answers are dropped.
    private var abandoned: Set<String> = []
    private var ended = false
    var isRunning: Bool { !ended && process?.isRunning == true }
    /// Chat label of the launched process; its leftovers are swept when the stream closes.
    private var chatLabel: String?
    /// Under the external boundary the launcher leads one process group (helper, CLI, its tools and sub-agents), and
    /// teardown signals the whole group. `cleanup` stops the relay host and removes the worker folder once the stream ends.
    private var processGroup = false
    private var cleanup: (@Sendable () async -> Void)?
    private var mediatedCommands: Set<String> = []
    private var reaper: Task<Void, Never>?
    init() { let stream = AsyncStream<JSONValue>.makeStream(); frames = stream.stream; sink = stream.continuation }
    /// `firstLine` is written to stdin before any protocol frame (the boundary's token launcher reads it); it is not kept.
    func start(executable: URL, arguments: [String], environment: [String: String], cwd: URL, firstLine: Data? = nil,
               processGroup: Bool = false, mediatedCommands: Set<String> = [], cleanup: (@Sendable () async -> Void)? = nil) throws {
        let child = Process(), input = Pipe(), output = Pipe(), errors = Pipe()
        child.executableURL = executable; child.arguments = arguments; child.environment = environment
        child.currentDirectoryURL = cwd; child.standardInput = input; child.standardOutput = output; child.standardError = errors
        let chunks = AsyncStream<Data>.makeStream()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { chunks.continuation.finish() } else { chunks.continuation.yield(data) }
        }
        errors.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
        let label = environment[ProcessLabels.chatKey]
        if let label { ProcessSweeper.shared.begin(chat: label) }
        do { try child.run() } catch {
            if let label { ProcessSweeper.shared.end(chat: label) }
            output.fileHandleForReading.readabilityHandler = nil; errors.fileHandleForReading.readabilityHandler = nil; throw error
        }
        chatLabel = label
        process = child; stdin = input; stdout = output; stderr = errors
        self.processGroup = processGroup; self.cleanup = cleanup; self.mediatedCommands = mediatedCommands
        if let firstLine {
            let ready = AsyncThrowingStream<Void, any Error>.makeStream()
            boundaryStartup = ready.stream
            startupSignal = ready.continuation
            do { try input.fileHandleForWriting.write(contentsOf: firstLine + Data([10])) }
            catch { close(); throw error }
        }
        reader = Task { [weak self] in
            for await data in chunks.stream { await self?.ingest(data) }
            await self?.closed()
        }
    }
    /// A stalled helper has a separate deadline. Once its launcher is running, Claude gets
    /// the ordinary control-request deadline for its own initialize response.
    func waitForBoundaryStartup(timeout: Duration = .seconds(60)) async throws {
        guard let boundaryStartup else { return }
        let watchdog = Task {
            try await Task.sleep(for: timeout)
            guard let signal = startupSignal else { return }
            signal.finish(throwing: ClientFailure(L10n.text(
                "Истекло время подготовки песочницы для Claude.", "Timed out preparing the sandbox for Claude.")))
            startupSignal = nil
            close()
        }
        defer { watchdog.cancel() }
        for try await _ in boundaryStartup {}
        try Task.checkCancellation()
    }
    func send(_ value: JSONValue) throws {
        guard !ended, process?.isRunning == true, let input = stdin else { throw Self.closedError }
        var bytes = try JSONEncoder().encode(value); bytes.append(10)
        try input.fileHandleForWriting.write(contentsOf: bytes)
    }
    /// Sends a control request. A request left unanswered closes the stream, unless it is a read-only one (`closesOnTimeout`
    /// false): that one only fails, and its late answer is dropped.
    func control(_ request: JSONValue, closesOnTimeout: Bool = true) async throws -> JSONValue {
        let id = UUID().uuidString
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try send(.object(["type": .string("control_request"), "request_id": .string(id), "request": request]))
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(15)); await self?.timeout(id, closes: closesOnTimeout)
                }
            } catch { pending.removeValue(forKey: id)?.resume(throwing: error) }
        }
    }
    private func timeout(_ id: String, closes: Bool) {
        guard let continuation = pending.removeValue(forKey: id) else { return }
        continuation.resume(throwing: ClientFailure(L10n.text("Время ожидания ответа Claude истекло.", "Timed out waiting for Claude to respond.")))
        if closes { close() } else { abandoned.insert(id) }
    }
    private func ingest(_ data: Data) {
        guard !ended else { return }
        var payload = data
        if let signal = startupSignal {
            let marker = ClaudeBoundaryLaunch.readyLine.utf8
            startupBuffer.append(payload)
            guard let newline = startupBuffer.firstIndex(of: 10) else {
                if startupBuffer.count > marker.count { close() }
                return
            }
            guard startupBuffer[..<newline].elementsEqual(marker) else { close(); return }
            let remainderStart = startupBuffer.index(after: newline)
            payload = remainderStart < startupBuffer.endIndex ? Data(startupBuffer[remainderStart...]) : Data()
            startupBuffer = Data()
            startupSignal = nil
            signal.finish()
            if payload.isEmpty { return }
        }
        let lines: [Data]
        do { lines = try lineBuffer.appendStrict(payload) } catch { close(); return }
        for line in lines {
            if line.isEmpty { continue }
            guard let value = try? decoder.decode(JSONValue.self, from: line) else { close(); return }
            if value["type"].string == "control_response", let id = value["response"]["request_id"].string, abandoned.remove(id) != nil { continue }
            if value["type"].string == "control_response", let id = value["response"]["request_id"].string,
               let continuation = pending.removeValue(forKey: id) {
                if value["response"]["subtype"].string == "success" { continuation.resume(returning: value["response"]["response"]) }
                else { continuation.resume(throwing: ClaudeControlRefusal(message: value["response"]["error"].string)) }
            } else { sink.yield(value) }
        }
    }
    /// The CLI stopped commands: the mediated ones among them still run outside its sandbox. Without a boundary there are none.
    func stopAbandonedCommands() {
        guard isRunning, processGroup, let process, !mediatedCommands.isEmpty else { return }
        reaper?.cancel()
        reaper = MediatedCommandReaper.sweep(supervisor: process.processIdentifier, names: mediatedCommands)
    }
    func close() {
        if let process, process.isRunning {
            // Ends the helper, the CLI and every tool and sub-agent it started, not only the launcher: SIGTERM, then SIGKILL.
            ProcessGroupTerminator.terminate(group: process.processIdentifier)
            if !processGroup {
                // This launcher does not have to lead a group, so it is also signalled by itself.
                process.terminate()
                Task { try? await Task.sleep(for: .seconds(1)); if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            }
        }
        closed()
    }
    /// `close`, then wait until the launcher exited (up to the group's SIGKILL grace), so the replaced process holds no
    /// rights when its successor starts.
    func closeAndWait() async {
        close()
        guard let process else { return }
        for _ in 0..<40 where process.isRunning { try? await Task.sleep(for: .milliseconds(100)) }
    }
    private func closed() {
        guard !ended else { return }; ended = true
        reaper?.cancel(); reaper = nil
        startupBuffer = Data()
        lineBuffer = JSONLineBuffer(maximumLineBytes: 4 * 1024 * 1024)
        startupSignal?.finish(throwing: ClientFailure(L10n.text(
            "Песочница завершила работу до запуска Claude.", "The sandbox exited before starting Claude.")))
        startupSignal = nil
        for continuation in pending.values { continuation.resume(throwing: Self.closedError) }; pending.removeAll()
        stdout?.fileHandleForReading.readabilityHandler = nil; stderr?.fileHandleForReading.readabilityHandler = nil
        try? stdin?.fileHandleForWriting.close()
        sink.yield(.object(["type": .string("transport_closed")])); sink.finish()
        if let chatLabel { ProcessSweeper.shared.end(chat: chatLabel); self.chatLabel = nil }
        if let cleanup {
            self.cleanup = nil
            // A launcher that ended on its own may leave members of its group (a background sub-agent's command).
            if processGroup, let process { ProcessGroupTerminator.terminate(group: process.processIdentifier) }
            Task { await cleanup() }
        }
    }
    private static var closedError: ClientFailure {
        ClientFailure(L10n.text("Соединение Claude закрыто. Запрос не повторён.", "Claude connection closed. The request was not retried."))
    }
}

/// The CLI answered a control request with an error; the stream stays open. `message` is CLI output, shown as data.
struct ClaudeControlRefusal: LocalizedError {
    let message: String?
    var errorDescription: String? {
        L10n.text("Claude отклонил запрос", "Claude rejected the request") + (message.map { ": " + $0 } ?? ".")
    }
}

enum ClaudeProfile {
    static func environment(home: URL) -> [String: String] {
        var result: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG", "LC_ALL"] { result[key] = ProcessInfo.processInfo.environment[key] }
        result["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        result["CLAUDE_CONFIG_DIR"] = home.path; result["DISABLE_AUTOUPDATER"] = "1"
        try? SandboxSharedFiles.write { try AgentZshEnvironment.materialize() }
        result.merge(AgentZshEnvironment.environment()) { _, new in new }
        // Instance label for the orphan sweeper; chat launches add the chat label on top.
        result.merge(ProcessLabels.environment()) { _, new in new }
        result[ProcessLabels.agentKindKey] = "claude"
        return result
    }
    /// The profile's CLAUDE.md with the user's global rules (often a symlink to ~/.claude/CLAUDE.md).
    static func instructions(home: URL) -> String? {
        let file = home.appendingPathComponent("CLAUDE.md").resolvingSymlinksInPath()
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true,
              (values.fileSize ?? 0) <= 64 * 1024, let data = try? Data(contentsOf: file) else { return nil }
        let body = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return nil }
        return "User's global instructions (CLAUDE.md):\n\n" + body
    }
    /// The `attribution` object of the profile's settings.json (e.g. empty strings to drop Co-Authored-By).
    static func attribution(home: URL) -> JSONValue? {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("settings.json")), data.count <= 1_048_576,
              let settings = try? JSONDecoder().decode(JSONValue.self, from: data),
              case .object(let attribution) = settings["attribution"] else { return nil }
        let kept = attribution.filter { ["commit", "pr"].contains($0.key) && $0.value.string != nil }
        return kept.isEmpty ? nil : .object(kept)
    }
    private final class CommandExitGate: Sendable {
        private struct State {
            var status: Int32?
            var continuation: CheckedContinuation<Int32, Never>?
        }
        private let state = OSAllocatedUnfairLock(initialState: State())

        func finish(_ status: Int32) {
            let continuation: CheckedContinuation<Int32, Never>? = state.withLock { s in
                guard s.status == nil else { return nil }
                s.status = status
                let c = s.continuation
                s.continuation = nil
                return c
            }
            continuation?.resume(returning: status)
        }

        func wait() async -> Int32 {
            await withCheckedContinuation { continuation in
                let immediate: Int32? = state.withLock { s in
                    if let status = s.status { return status }
                    s.continuation = continuation
                    return nil
                }
                if let immediate { continuation.resume(returning: immediate) }
            }
        }
    }

    static func command(executable: URL, home: URL, arguments: [String], timeout: TimeInterval = 15) async throws -> (Int32, Data) {
        let folder = home.appendingPathComponent("probe-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("output")
        FileManager.default.createFile(atPath: output.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let handle = try FileHandle(forWritingTo: output); defer { try? handle.close() }
        let child = Process(); child.executableURL = executable; child.arguments = arguments
        child.environment = environment(home: home); child.currentDirectoryURL = home
        child.standardInput = FileHandle.nullDevice; child.standardOutput = handle; child.standardError = FileHandle.nullDevice
        let gate = CommandExitGate()
        let aborted = OSAllocatedUnfairLock(initialState: false)
        child.terminationHandler = { process in
            gate.finish(process.terminationStatus)
        }
        try child.run()
        defer {
            child.terminationHandler = nil
            if child.isRunning {
                child.terminate()
                kill(child.processIdentifier, SIGKILL)
            }
        }
        let watchdog = Task.detached {
            let deadline = Date().addingTimeInterval(timeout)
            while !Task.isCancelled && child.isRunning {
                let oversize = ((try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 1_048_576
                if Date() > deadline || oversize {
                    aborted.withLock { $0 = true }
                    child.terminate()
                    try? await Task.sleep(for: .milliseconds(200))
                    if child.isRunning { kill(child.processIdentifier, SIGKILL) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        defer { watchdog.cancel() }
        let status = await withTaskCancellationHandler {
            await gate.wait()
        } onCancel: {
            aborted.withLock { $0 = true }
            if child.isRunning { child.terminate() }
        }
        if Task.isCancelled || aborted.withLock({ $0 }) {
            throw CancellationError()
        }
        return (status, try Data(contentsOf: output))
    }
}
