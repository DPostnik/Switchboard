import Foundation
import os
import AppCore

/// A reply over the line limit. The request is not retried; a reader may fetch the same data in smaller pages.
struct CodexReplyTooLarge: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

/// One process and one ordered JSONL stream. Never retries model turns.
@_spi(NativeProtocol) public actor CodexConnection {
    /// Diagnostic/isolated-runner view. A connection has exactly one event consumer.
    public nonisolated var events: AsyncStream<JSONValue> {
        AsyncStream { continuation in
            let task = Task { [scopedEvents] in
                for await event in scopedEvents { continuation.yield(event.message) }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
    nonisolated let scopedEvents: AsyncStream<CodexWireEvent>
    private let scopedSink: AsyncStream<CodexWireEvent>.Continuation
    private var process: Process?
    /// Process group of a worker under the external boundary; revocation signals the whole group.
    private var boundaryGroup: Int32?
    private var mediatedCommands: Set<String> = []
    private var reaper: Task<Void, Never>?
    /// Last diagnostics of a boundary launch; logged when the process ends, so a refused grant is visible in the app log.
    private let boundaryDiagnostics = OSAllocatedUnfairLock<Data>(initialState: Data())
    private var input: FileHandle?
    private var outputPipe: Pipe?
    private var errorPipe: Pipe?
    private var buffer: JSONLineBuffer
    private let decoder = JSONDecoder()
    private let maximumLineBytes: Int
    private var sequence = 0
    private var generation: UUID
    private let liveGeneration: OSAllocatedUnfairLock<UUID>
    // All provider processes for one account invalidate the same dispatch context.
    private let revision: OSAllocatedUnfairLock<UUID>
    private let preservesAccountRevision: Bool
    var accountEpoch: UUID { revision.withLock { $0 } }
    /// A sibling starts the binary this process runs: the nightly compatibility check may repoint the managed link to a newer
    /// verified release while the app runs, and a worker on another version than its primary is refused.
    func sibling(preservingAccountRevision: Bool = false) -> CodexConnection {
        CodexConnection(revision: revision, preservesAccountRevision: preservingAccountRevision, pinnedBinary: launchedBinary)
    }
    var isRunning: Bool { process?.isRunning == true }
    private struct PendingRequest { let epoch: UUID; let token: UUID; let thread: String?; let turn: String? }
    private var approvalRequests: [JSONValue: PendingRequest] = [:]
    private var seenApprovalIDs = Set<JSONValue>()
    private var pending: [String: CheckedContinuation<JSONValue, any Error>] = [:]
    private var timeouts: [String: Task<Void, Never>] = [:]
    private var reader: Task<Void, Never>?
    /// Routes a notice about a skipped message whose head names no thread; a dedicated worker serves one chat.
    private var lastThreadID: String?
    public private(set) var serverUserAgent: String?
    private(set) var verifiedInstallVersion: String?
    private(set) var activeHome: URL?
    /// The resolved binary the current or last process started; siblings inherit it.
    private(set) var launchedBinary: URL?
    private let pinnedBinary: URL?

    public init(maximumLineBytes: Int = 32 * 1024 * 1024) {
        self.init(maximumLineBytes: maximumLineBytes, revision: OSAllocatedUnfairLock(initialState: UUID()))
    }
    private init(maximumLineBytes: Int = 32 * 1024 * 1024, revision: OSAllocatedUnfairLock<UUID>, preservesAccountRevision: Bool = false,
                 pinnedBinary: URL? = nil) {
        self.revision = revision; self.preservesAccountRevision = preservesAccountRevision; self.pinnedBinary = pinnedBinary
        self.maximumLineBytes = maximumLineBytes; buffer = JSONLineBuffer(maximumLineBytes: maximumLineBytes)
        let initialGeneration = UUID()
        generation = initialGeneration
        liveGeneration = OSAllocatedUnfairLock(initialState: initialGeneration)
        let scoped = AsyncStream<CodexWireEvent>.makeStream()
        scopedEvents = scoped.stream; scopedSink = scoped.continuation
    }

    /// What a provider under the boundary adds to its environment: the plan's own variables and the worker's own settings
    /// proposal folder (`SettingsProposalInbox.instructions`, writable in the plan by `CodexIntegration.boundaryInput`).
    /// Also PATH: the base list Claude gets (`ClaudeProfile.environment`), then the app's other inherited entries once each.
    /// Lookup order only, it grants nothing; nono prepends its mediation shims to the PATH it passes on. A PATH the plan
    /// sets itself wins.
    static func boundaryEnvironment(_ boundary: ExternalSandboxLaunch,
                                    inheritedPath: String? = ProcessInfo.processInfo.environment["PATH"]) -> [String: String] {
        ["PATH": boundaryPath(inherited: inheritedPath)]
            .merging(boundary.plan.environment) { _, new in new }
            .merging(boundary.settingsInbox.map { [SettingsProposalInbox.environmentKey: $0.path] } ?? [:]) { _, new in new }
    }
    static let boundaryBasePath = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]
    static func boundaryPath(inherited: String?) -> String {
        var seen = Set<String>()
        let entries = boundaryBasePath + (inherited ?? "").split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        return entries.filter { seen.insert($0).inserted }.joined(separator: ":")
    }
    /// Config overrides only a worker under the boundary gets. Codex 0.167.0 runs commands as `zsh -lc` by default; a
    /// login zsh runs `path_helper` from `/etc/zprofile`, which puts the system folders before nono's shim folder, so
    /// mediated git, gh, pgrep and security ran unmediated (seen live 2026-11-13). `allow_login_shell=false` makes every
    /// command a non-login `zsh -c` (no login shell snapshot either), so the PATH passed on by nono stays as it is.
    static func boundaryArguments(_ boundary: ExternalSandboxLaunch?) -> [String] {
        boundary == nil ? [] : ["-c", "allow_login_shell=false"]
    }
    /// The binary a process runs. The managed pointer resolves to its current target, or to the sibling's pinned one while
    /// that release is still installed (promotions keep earlier releases). Other launchers may dispatch by their link name.
    static func launchBinary(executable: URL, managed: URL, pinned: URL?) -> URL {
        guard executable.standardizedFileURL == managed.standardizedFileURL else { return executable }
        if let pinned, FileManager.default.isExecutableFile(atPath: pinned.path) { return pinned }
        return executable.resolvingSymlinksInPath()
    }
    public func start(executable: URL, home: URL, extraArguments: [String] = [], boundary: ExternalSandboxLaunch? = nil) async throws {
        guard process == nil else { return }
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        let child = Process(), stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        let token = UUID(); generation = token; liveGeneration.withLock { $0 = token }
        if !preservesAccountRevision { revision.withLock { $0 = UUID() } }
        // Pin the managed pointer for this process. Other launchers may dispatch by their symlink name.
        let binary = Self.launchBinary(executable: executable, managed: Locations.agentsHome.appendingPathComponent("codex/bin/codex"),
                                       pinned: pinnedBinary)
        launchedBinary = binary
        verifiedInstallVersion = CodexVerifiedInstall.version(of: binary, selected: executable)
        // A thread's writer lock belongs to one process. With no unload delay, `CodexClient.release` hands it to another at once.
        let serverArguments = ["app-server", "--listen", "stdio://", "-c", "cli_auth_credentials_store=\"file\"",
                               "-c", "analytics.enabled=false", "-c", "thread_unload_delay_secs=0"] + extraArguments + Self.boundaryArguments(boundary)
        if let boundary {
            // The whole tree (launcher, helper, Codex, its tools) forms one process group under the external boundary.
            let launch = boundary.command(provider: binary, arguments: serverArguments)
            child.executableURL = launch.executable; child.arguments = launch.arguments
        } else {
            child.executableURL = binary; child.arguments = serverArguments
        }
        var environment = ProcessInfo.processInfo.environment
        environment["CODEX_HOME"] = home.path
        if let boundary {
            environment.merge(Self.boundaryEnvironment(boundary)) { _, new in new }
        } else {
            try? SandboxSharedFiles.write { try AgentZshEnvironment.materialize() }
            environment.merge(AgentZshEnvironment.environment(inherited: environment)) { _, new in new }
        }
        // Account login belongs to this app, even when started from a configured shell.
        for key in ["OPENAI_API_KEY", "CODEX_API_KEY", "OPENAI_BASE_URL", "OPENAI_API_BASE", "CODEX_INTERNAL_ORIGINATOR_OVERRIDE"] {
            environment.removeValue(forKey: key)
        }
        // An app-server serves multiple chats, so only the instance label applies (swept at quit and next launch).
        environment.merge(ProcessLabels.environment()) { _, new in new }
        environment[ProcessLabels.agentKindKey] = "codex"
        child.environment = environment
        child.currentDirectoryURL = home
        child.standardInput = stdin; child.standardOutput = stdout; child.standardError = stderr
        let chunks = AsyncStream<Data>.makeStream()
        stdout.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty { chunks.continuation.finish() }
            else { chunks.continuation.yield(data) }
        }
        // Drain diagnostics without storing prompts, credentials or raw server logs. Under the boundary the helper's
        // own refusals arrive here, so a bounded tail is kept for the termination log line.
        let diagnostics = boundaryDiagnostics
        boundaryDiagnostics.withLock { $0 = Data() }
        stderr.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            guard boundary != nil, !data.isEmpty else { return }
            diagnostics.withLock { tail in tail.append(data); if tail.count > 4096 { tail = tail.suffix(4096) } }
        }
        child.terminationHandler = { [weak self] child in
            Task { await self?.terminated(token: token, status: child.terminationStatus) }
        }
        do { try child.run() } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            throw error
        }
        activeHome = home.standardizedFileURL
        boundaryGroup = boundary == nil ? nil : child.processIdentifier
        mediatedCommands = Set(boundary?.plan.commands.map(\.name) ?? [])
        process = child; input = stdin.fileHandleForWriting; outputPipe = stdout; errorPipe = stderr
        reader = Task { [weak self] in
            for await data in chunks.stream { await self?.ingest(data, token: token) }
        }
        do {
            // `context_desk` is a legacy alias: Codex puts this name into its user agent. Step 3 renames it after checking that
            // nothing (threads, rate limits, `serverUserAgent` readers) depends on the old value.
            let initialized = try await request("initialize", params: .object([
                "clientInfo": .object(["name": .string("context_desk"), "title": .string(AppIdentity.displayName), "version": .string("0.1.0")]),
                "capabilities": .object(["experimentalApi": .bool(true)])
            ]))
            serverUserAgent = initialized["userAgent"].string
            try send(.object(["method": .string("initialized"), "params": .object([:])]))
        } catch { stop(); throw error }
    }

    public func request(_ method: String, params: JSONValue = .object([:]), timeout: UInt64 = 30) async throws -> JSONValue {
        guard process?.isRunning == true else { throw ClientFailure(L10n.text("Codex не подключён", "Codex is not connected")) }
        if let expected = CodexDispatchContext.epoch, expected != accountEpoch { throw CodexDispatchRejection.stale }
        if method == "turn/start" || method == "thread/start" { try Task.checkCancellation() }
        sequence += 1; let id = String(sequence)
        return try await withCheckedThrowingContinuation { continuation in
            pending[id] = continuation
            do {
                try send(.object(["id": .string(id), "method": .string(method), "params": params]))
                timeouts[id] = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: timeout * 1_000_000_000) } catch { return }
                    await self?.expired(id, method: method)
                }
            } catch { pending.removeValue(forKey: id)?.resume(throwing: error) }
        }
    }

    func invalidateAccount() { revision.withLock { $0 = UUID() }; approvalRequests.removeAll() }
    nonisolated func isCurrent(_ token: UUID) -> Bool { liveGeneration.withLock { $0 == token } }
    func answer(id: JSONValue, result: JSONValue, generation token: UUID, requestToken: UUID) throws {
        if let expected = CodexDispatchContext.epoch, expected != accountEpoch { throw CodexDispatchRejection.stale }
        guard token == generation, approvalRequests[id]?.epoch == accountEpoch, approvalRequests[id]?.token == requestToken else { throw CodexPendingInteraction.invalidResponse }
        approvalRequests[id] = nil
        try answer(id: id, result: result)
    }
    func rejectUnknown(id: JSONValue, generation token: UUID) throws {
        guard token == generation else { return }
        try rejectUnknown(id: id)
    }
    private func emit(_ value: JSONValue) {
        let method = value["method"].string ?? "", p = value["params"]
        if let thread = p["threadId"].string, !thread.isEmpty { lastThreadID = thread }
        // Names only; the message itself is delivered unchanged.
        CodexProtocolSurface.record(value, userAgent: serverUserAgent)
        var requestToken: UUID?
        if value["id"] != .null {
            let id = value["id"]
            if seenApprovalIDs.insert(id).inserted {
                let token = UUID(); requestToken = token
                approvalRequests[id] = PendingRequest(epoch: accountEpoch, token: token, thread: p["threadId"].string, turn: p["turnId"].string)
            } else { approvalRequests[id] = nil }
        } else if ["account/updated", "account/login/completed", "client/disconnected"].contains(method) {
            // Every app-server announces `account/updated` right after `initialize`. An isolated worker serves the
            // primary process's account, so its start or exit must not invalidate sends that are in flight.
            if !preservesAccountRevision { revision.withLock { $0 = UUID() } }
            approvalRequests.removeAll()
        } else if method == "serverRequest/resolved" {
            let id = p["requestId"]
            if approvalRequests[id]?.thread == p["threadId"].string { approvalRequests[id] = nil }
        } else if method == "turn/completed", p["turn"]["id"].string != nil {
            approvalRequests = approvalRequests.filter { _, request in
                request.thread != p["threadId"].string || request.turn != p["turn"]["id"].string
            }
        }
        scopedSink.yield(CodexWireEvent(generation: generation, message: value, requestToken: requestToken))
    }
    public func answer(id: JSONValue, result: JSONValue) throws {
        approvalRequests[id] = nil
        try send(.object(["id": id, "result": result]))
    }
    public func rejectUnknown(id: JSONValue) throws {
        approvalRequests[id] = nil
        try send(.object(["id": id, "error": .object(["code": .number(-32601), "message": .string("Unsupported client request")])]))
    }
    private func send(_ value: JSONValue) throws {
        guard let input else { throw ClientFailure(L10n.text("Соединение закрыто", "Connection closed")) }
        var bytes = try JSONEncoder().encode(value); bytes.append(10)
        try revision.withLock { [bytes] epoch in
            if let expected = CodexDispatchContext.epoch, expected != epoch { throw CodexDispatchRejection.stale }
            try input.write(contentsOf: bytes)
        }
    }
    private func ingest(_ data: Data, token: UUID) {
        guard token == generation else { return }
        var coalescer = CodexDeltaCoalescer()
        for entry in buffer.append(data) {
            let line: Data
            switch entry {
            case .complete(let complete): line = complete
            case .oversized(let head, let bytes):
                if let flushed = coalescer.flush() { emit(flushed) }
                skipOversized(OversizedLineHead(head), bytes: bytes)
                continue
            }
            guard !line.isEmpty else { continue }
            guard let message = try? decoder.decode(JSONValue.self, from: line) else { continue }
            if message["method"].string != nil {
                if let ready = coalescer.push(message) {
                    for item in ready { emit(item) }
                }
                continue
            }
            if let flushed = coalescer.flush() { emit(flushed) }
            guard let id = message["id"].string, let c = pending.removeValue(forKey: id) else { continue }
            timeouts.removeValue(forKey: id)?.cancel()
            if message["error"] != .null {
                c.resume(throwing: ClientFailure(message["error"]["message"].string ?? L10n.text("Ошибка протокола", "Protocol error")))
            } else { c.resume(returning: message["result"]) }
        }
        if let flushed = coalescer.flush() { emit(flushed) }
    }
    /// One message over the limit (for example a large tool result) is skipped; the process and its turn keep
    /// running. A reply the app waits for fails at once, a server request is declined, and the chat gets a notice.
    private func skipOversized(_ head: OversizedLineHead, bytes: Int) {
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        let limit = ByteCountFormatter.string(fromByteCount: Int64(maximumLineBytes), countStyle: .file)
        if head.method == nil, let id = head.id?.string, let c = pending.removeValue(forKey: id) {
            timeouts.removeValue(forKey: id)?.cancel()
            c.resume(throwing: CodexReplyTooLarge(message: L10n.text("Ответ Codex (\(size)) больше лимита \(limit) и пропущен; запрос не повторён.",
                                                                    "The Codex reply (\(size)) exceeds the \(limit) limit and was skipped; the request was not retried.")))
            return
        }
        if head.method != nil, let id = head.id {
            try? send(.object(["id": id, "error": .object(["code": .number(-32600), "message": .string("Request exceeds the client size limit")])]))
        }
        var params: [String: JSONValue] = ["message": .string(L10n.text(
            "Codex прислал сообщение размером \(size), больше лимита \(limit). Switchboard пропустил его, ход продолжается; результат этого шага может не показаться в чате.",
            "Codex sent a \(size) message, over the \(limit) limit. Switchboard skipped it and the turn continues; the result of this step may be missing from the chat."))]
        if let thread = head.threadID ?? lastThreadID { params["threadId"] = .string(thread) }
        emit(.object(["method": .string("client/error"), "params": .object(params)]))
    }
    private func expired(_ id: String, method: String) {
        timeouts.removeValue(forKey: id)
        pending.removeValue(forKey: id)?.resume(throwing: ClientFailure(L10n.text("Истекло время ожидания \(method). Запрос не повторён автоматически.", "\(method) timed out. The request was not retried automatically.")))
        if method == "turn/start" || method == "turn/steer" {
            stop()
            emit(.object(["method": .string("client/disconnected"), "params": .object([:])]))
        }
    }
    /// Codex stopped commands: the mediated ones among them still run outside its sandbox. Nothing to do without a boundary.
    func stopAbandonedCommands() {
        guard let supervisor = boundaryGroup else { return }
        reaper?.cancel()
        reaper = MediatedCommandReaper.sweep(supervisor: supervisor, names: mediatedCommands)
    }
    private func terminated(token: UUID, status: Int32) {
        guard generation == token else { return }
        if boundaryGroup != nil {
            let tail = boundaryDiagnostics.withLock { String(decoding: $0, as: UTF8.self) }.trimmingCharacters(in: .whitespacesAndNewlines)
            ExternalSandboxLog.logger.error("Boundary worker ended with status \(status, privacy: .public): \(tail.isEmpty ? "no diagnostics" : tail, privacy: .public)")
        }
        cleanUp()
        emit(.object(["method": .string("client/disconnected"), "params": .object(["status": .number(Double(status))])]))
    }
    public func stop() {
        let child = process, group = boundaryGroup
        let nextGeneration = UUID()
        generation = nextGeneration
        liveGeneration.withLock { $0 = nextGeneration }
        if !preservesAccountRevision { revision.withLock { $0 = UUID() } }
        cleanUp()
        if let group {
            // Revocation ends the helper, Codex and every tool process it started, not only the launcher.
            ProcessGroupTerminator.terminate(group: group)
        } else if child?.isRunning == true { child?.terminate() }
    }
    /// `stop`, then wait until the process exited, bounded by the group's SIGKILL grace.
    func stopAndWait() async {
        let child = process
        stop()
        guard let child else { return }
        for _ in 0..<80 where child.isRunning { try? await Task.sleep(for: .milliseconds(50)) }
    }
    private func cleanUp() {
        approvalRequests.removeAll(); seenApprovalIDs.removeAll()
        outputPipe?.fileHandleForReading.readabilityHandler = nil
        errorPipe?.fileHandleForReading.readabilityHandler = nil
        try? input?.close(); input = nil
        reader?.cancel(); reader = nil; buffer = JSONLineBuffer(maximumLineBytes: maximumLineBytes)
        for task in timeouts.values { task.cancel() }; timeouts.removeAll()
        let waiting = pending.values; pending.removeAll()
        for c in waiting { c.resume(throwing: ClientFailure(L10n.text("Соединение с Codex закрыто", "The connection to Codex is closed"))) }
        reaper?.cancel(); reaper = nil
        activeHome = nil; lastThreadID = nil
        process = nil; outputPipe = nil; errorPipe = nil; boundaryGroup = nil
    }
}

struct CodexWireEvent: Sendable { let generation: UUID; let message: JSONValue; var requestToken: UUID? = nil }

/// Coalesces consecutive Codex streaming delta notifications within a single pipe chunk strictly by
/// `(thread, turn, item, kind)`, flushing before any non-delta, different key, EOF, or cancel.
struct CodexDeltaCoalescer: Sendable {
    struct Key: Hashable, Sendable {
        let thread: String
        let turn: String
        let item: String
        let kind: String
    }

    private struct Pending {
        let key: Key
        var envelope: [String: JSONValue]
        var params: [String: JSONValue]
        var text: String
    }

    private var pending: Pending?

    /// Returns any messages ready to emit in order (0, 1, or 2 items).
    mutating func push(_ message: JSONValue) -> [JSONValue]? {
        if let parsed = Self.delta(message) {
            if pending?.key == parsed.key {
                pending!.text.append(parsed.text)
                return nil
            }
            let flushed = flush()
            pending = parsed
            return flushed.map { [$0] }
        }
        if let flushed = flush() {
            return [flushed, message]
        }
        return [message]
    }

    mutating func flush() -> JSONValue? {
        guard var current = pending else { return nil }
        pending = nil
        current.params["delta"] = .string(current.text)
        current.envelope["params"] = .object(current.params)
        return .object(current.envelope)
    }

    private static func delta(_ message: JSONValue) -> Pending? {
        guard case .object(let envelope) = message,
              envelope["id"] == nil || envelope["id"] == .null,
              let method = envelope["method"]?.string,
              case .object(let params) = envelope["params"],
              let thread = params["threadId"]?.string, !thread.isEmpty,
              let item = params["itemId"]?.string, !item.isEmpty,
              let text = params["delta"]?.string else { return nil }
        let kind: String
        switch method {
        case "item/agentMessage/delta":
            kind = "agentMessage"
        case "item/commandExecution/outputDelta":
            kind = "commandOutput"
        case "item/reasoning/summaryTextDelta":
            kind = "reasoningSummary:\(params["summaryIndex"]?.int ?? 0)"
        case "item/reasoning/textDelta":
            kind = "reasoningText:\(params["contentIndex"]?.int ?? 0)"
        default:
            return nil
        }
        let key = Key(thread: thread, turn: params["turnId"]?.string ?? "", item: item, kind: kind)
        return Pending(key: key, envelope: envelope, params: params, text: text)
    }
}
