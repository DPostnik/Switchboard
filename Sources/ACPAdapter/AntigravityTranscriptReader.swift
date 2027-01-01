import Foundation
import AgentContract
import AppCore

/// Incremental, read-only tail reader for Antigravity's native `transcript.jsonl`.
///
/// Antigravity 1.5.26 omits several signals from its ACP stream (`usage_update`, `compaction_update`, subagent/task
/// lifecycle updates and `SYSTEM_MESSAGE` completions) while writing them to its own session transcript under the
/// isolated Switchboard home. Reading newly appended lines during an active turn (and while a subagent or
/// background task stays running after a turn, never in otherwise-idle chats) surfaces token usage, context
/// compaction dividers, subagents and background tasks without mutating agent state.
struct AntigravityTranscriptReader: Sendable {
    /// Maximum bytes read in a single poll so a huge burst cannot spike memory.
    static let maxChunkBytes = 2 * 1024 * 1024

    let url: URL
    private let contextWindow: @Sendable (String) -> Int?
    private(set) var offset: UInt64 = 0
    private var totalInput = 0
    private var totalCached = 0
    private var totalOutput = 0
    private var lastModel: String?
    private var pendingCompaction: (step: Int, before: Int?)?
    private var pendingSubagents: [(role: String?, type: String?, prompt: String)] = []
    private var pendingSubagentKills: [(all: Bool, ids: [String])] = []
    private var pendingCommands: [(command: String, summary: String?)] = []
    private(set) var subagents: [AgentSubagent] = []
    private(set) var backgroundTasks: [AgentBackgroundTask] = []
    var hasRunningActivity: Bool {
        subagents.contains { $0.status == .running } || backgroundTasks.contains { $0.status == .running }
    }
    private var lastEmittedSubagents: [AgentSubagent] = []
    private var lastEmittedTasks: [AgentBackgroundTask] = []
    /// Per-subagent read offset and open tool call queue for tailing child `transcript.jsonl` files.
    private var childOffsets: [String: UInt64] = [:]
    private var childPendingCallIDs: [String: [String]] = [:]
    private var childStepCounters: [String: Int] = [:]
    private var childTokens: [String: Int] = [:]
    /// Background task ID -> size of its log at the last poll.
    private(set) var taskLogOffsets: [String: UInt64] = [:]
    /// A growing log moves `lastActivityAt` at most this often, so output does not republish the list on every poll.
    static let taskActivityGranularity: TimeInterval = 30
    static let stepLimit = 150, textLimit = 2000, resultLimit = 800

    init(url: URL, contextWindow: @escaping @Sendable (String) -> Int? = { _ in nil }, startAtEnd: Bool = true) {
        self.url = url
        self.contextWindow = contextWindow
        if startAtEnd, let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value {
            self.offset = size
        }
    }

    /// Marks every still-running subagent and background task as stopped and emits updated snapshots when anything changed.
    /// Used when the worker process stops or disconnects or a turn ends with an uncertain outcome.
    mutating func stopAllRunning(at now: Date = Date()) -> [AgentEvent.Payload] {
        for index in subagents.indices where subagents[index].status == .running {
            subagents[index].status = .stopped
            subagents[index].endedAt = subagents[index].endedAt ?? now
            subagents[index].lastActivityAt = now
            subagents[index].pendingTools.removeAll()
            subagents[index].activity = nil
        }
        for index in backgroundTasks.indices where backgroundTasks[index].status == .running {
            backgroundTasks[index].status = .stopped
            backgroundTasks[index].endedAt = backgroundTasks[index].endedAt ?? now
        }
        var payloads: [AgentEvent.Payload] = []
        if subagents != lastEmittedSubagents {
            lastEmittedSubagents = subagents
            payloads.append(.subagents(subagents))
        }
        if backgroundTasks != lastEmittedTasks {
            lastEmittedTasks = backgroundTasks
            payloads.append(.backgroundTasks(backgroundTasks))
        }
        return payloads
    }

    /// Drops finished subagents/tasks from earlier turns while keeping still-running ones, byte offset and cumulative counters.
    mutating func beginTurn() {
        subagents.removeAll { $0.status != .running }
        let kept = Set(subagents.map(\.id))
        childOffsets = childOffsets.filter { kept.contains($0.key) }
        childPendingCallIDs = childPendingCallIDs.filter { kept.contains($0.key) }
        childStepCounters = childStepCounters.filter { kept.contains($0.key) }
        childTokens = childTokens.filter { kept.contains($0.key) }
        backgroundTasks.removeAll { $0.status != .running }
        let running = Set(backgroundTasks.map(\.id))
        taskLogOffsets = taskLogOffsets.filter { running.contains($0.key) }
        pendingSubagents.removeAll()
        pendingSubagentKills.removeAll()
        pendingCommands.removeAll()
    }

    enum ContextSignal: Sendable, Equatable {
        case entry
        case inputTokens(Int)
        case compaction
    }

    struct PollResult: Sendable {
        var payloads: [AgentEvent.Payload] = []
        /// Compaction items to persist in the turn's history record.
        var historyItems: [TranscriptItem] = []
        /// Ordered transcript signals used to confirm live transcript observation and detect compaction/token drops.
        var contextSignals: [ContextSignal] = []
    }

    /// Reads any newly completed JSONL lines since `offset` and translates them into contract events.
    /// A quiet transcript still gets its running tasks checked: a command writes only to its own log.
    mutating func poll(turnID: String, at now: Date = Date()) -> PollResult {
        var result = readTranscript(turnID: turnID, at: now)
        pollTaskLogs(at: now)
        if backgroundTasks != lastEmittedTasks {
            lastEmittedTasks = backgroundTasks
            result.payloads.append(.backgroundTasks(backgroundTasks))
        }
        return result
    }

    private mutating func pollTaskLogs(at now: Date) {
        for index in backgroundTasks.indices where backgroundTasks[index].status == .running {
            let id = backgroundTasks[index].id
            guard let log = Self.taskLogURL(sessionTranscript: url, taskID: id),
                  let attributes = try? FileManager.default.attributesOfItem(atPath: log.path),
                  let size = (attributes[.size] as? NSNumber)?.uint64Value else { continue }
            backgroundTasks[index].hasProgressTelemetry = true
            guard size != taskLogOffsets[id] ?? 0,
                  now.timeIntervalSince(backgroundTasks[index].lastActivityAt) >= Self.taskActivityGranularity else { continue }
            // Growth inside the granularity stays pending and counts at a later poll.
            taskLogOffsets[id] = size
            backgroundTasks[index].lastActivityAt = now
        }
    }

    private mutating func readTranscript(turnID: String, at now: Date) -> PollResult {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return PollResult() }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        var result = PollResult()
        if fileSize < offset {
            offset = 0 // Truncated or recreated file.
            result.contextSignals.append(.compaction)
        }
        guard fileSize > offset else { return result }
        do { try handle.seek(toOffset: offset) } catch { return result }
        let toRead = Int(min(fileSize - offset, UInt64(Self.maxChunkBytes)))
        guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else { return result }
        // Advance only through the last newline so a half-written trailing line waits for the next poll.
        guard let lastNewline = chunk.lastIndex(of: 0x0A) else { return result }
        let complete = chunk[...lastNewline]
        offset += UInt64(complete.count)

        var latestUsage: (total: TokenCounters, snapshot: UsageSnapshot)?
        let decoder = JSONDecoder()
        var start = complete.startIndex
        while start < complete.endIndex {
            let end = complete[start...].firstIndex(of: 0x0A) ?? complete.endIndex
            let lineData = complete[start..<end]
            start = end < complete.endIndex ? complete.index(after: end) : complete.endIndex
            guard !lineData.isEmpty,
                  let entry = try? decoder.decode(JSONValue.self, from: lineData) else { continue }
            result.contextSignals.append(.entry)
            process(entry, turnID: turnID, at: now, latestUsage: &latestUsage, into: &result)
        }
        if let usage = latestUsage {
            result.payloads.append(.usage(turn: turnID, total: usage.total, snapshot: usage.snapshot))
        }
        pollSubagentTranscripts(at: now)
        if subagents != lastEmittedSubagents {
            lastEmittedSubagents = subagents
            result.payloads.append(.subagents(subagents))
        }
        return result
    }

    private mutating func process(_ entry: JSONValue, turnID: String, at now: Date,
                                  latestUsage: inout (total: TokenCounters, snapshot: UsageSnapshot)?,
                                  into result: inout PollResult) {
        switch entry["type"].string {
        case "PLANNER_RESPONSE":
            let uncached = max(0, entry["input_tokens"].int ?? 0)
            let cached = max(0, entry["cache_read_tokens"].int ?? 0)
            let output = max(0, entry["output_tokens"].int ?? 0)
            if let model = entry["model"].string, !model.isEmpty { lastModel = model }
            let inputTotal = uncached + cached
            if inputTotal > 0 || output > 0 {
                if inputTotal > 0 { result.contextSignals.append(.inputTokens(inputTotal)) }
                totalInput += inputTotal
                totalCached += cached
                totalOutput += output
                if let pending = pendingCompaction {
                    pendingCompaction = nil
                    let item = compactionItem(turnID: turnID, step: pending.step, before: pending.before, after: inputTotal)
                    result.historyItems.append(item)
                    result.payloads.append(.item(item))
                }
                let window = lastModel.flatMap(contextWindow)
                let counters = TokenCounters(input: totalInput, cached: totalCached, output: totalOutput)
                let snapshot = UsageSnapshot(last: inputTotal, window: window, input: inputTotal, cached: cached, output: output,
                                             measuredAt: now, lastRequestAt: now)
                latestUsage = (counters, snapshot)
            }
            for call in entry["tool_calls"].array {
                let name = call["name"].string ?? ""
                // Native Antigravity transcript.jsonl uses `"args"`; accept `"arguments"` as a fallback.
                let args = call["args"] != .null ? call["args"] : call["arguments"]
                if name == "invoke_subagent" {
                    let role = unquote(args["Role"].string)
                    let type = unquote(args["TypeName"].string)
                    let prompt = unquote(args["Prompt"].string) ?? ""
                    pendingSubagents.append((role, type, prompt))
                } else if name == "manage_subagents" {
                    switch unquote(args["Action"].string)?.lowercased() {
                    case "kill_all":
                        pendingSubagentKills.append((all: true, ids: []))
                    case "kill":
                        pendingSubagentKills.append((all: false, ids: stringList(args["ConversationIds"])))
                    default:
                        break
                    }
                } else if name == "run_command" {
                    if let cmd = unquote(args["CommandLine"].string), !cmd.isEmpty {
                        pendingCommands.append((cmd, unquote(args["toolSummary"].string)))
                    }
                }
            }
        case "CHECKPOINT":
            let step = entry["step_index"].int ?? 0
            let uncached = max(0, entry["input_tokens"].int ?? 0)
            let cached = max(0, entry["cache_read_tokens"].int ?? 0)
            let before = (uncached + cached) > 0 ? (uncached + cached) : nil
            pendingCompaction = (step, before)
            result.contextSignals.append(.compaction)
            let item = compactionItem(turnID: turnID, step: step, before: before, after: nil)
            result.historyItems.append(item)
            result.payloads.append(.item(item))
        case "GENERIC":
            guard let content = entry["content"].string, !content.isEmpty else { return }
            parseGenericResult(content, at: now)
        case "SYSTEM_MESSAGE":
            guard let content = entry["content"].string, !content.isEmpty else { return }
            parseSystemMessage(content, at: now)
        default: break
        }
    }

    private func compactionItem(turnID: String, step: Int, before: Int?, after: Int?) -> TranscriptItem {
        var item = TranscriptItem(id: "\(turnID):compaction:checkpoint-\(step)", kind: "compaction",
                                  text: L10n.text("Контекст разговора сжат", "Conversation context compacted"), phase: "completed")
        item.turnID = turnID
        item.compaction = ContextCompaction(before: before, after: after, trigger: "auto")
        return item
    }

    private mutating func parseGenericResult(_ content: String, at now: Date) {
        let body = Self.stripTimestamps(content)
        if body.hasPrefix("Created the following subagent:") {
            let tail = String(body.dropFirst("Created the following subagent:".count))
            if let id = extractJSONField("conversationId", from: tail) {
                let meta = pendingSubagents.isEmpty ? nil : pendingSubagents.removeFirst()
                upsertSubagent(id: id, title: meta?.role ?? L10n.text("Подагент", "Subagent"), type: meta?.type,
                               prompt: meta?.prompt ?? "", status: .running, at: now)
            }
            return
        }
        if body.hasPrefix("You have no active subagent") || body.hasPrefix("No active subagent") {
            stopRunningSubagents(at: now)
            return
        }
        if (body.hasPrefix("You have ") || body.hasPrefix("active subagent(s):")),
           let range = body.range(of: "active subagent(s):"),
           let arrayStart = body[range.upperBound...].firstIndex(of: "["),
           let arrayEnd = body[arrayStart...].lastIndex(of: "]"),
           let data = String(body[arrayStart...arrayEnd]).data(using: .utf8),
           let list = try? JSONDecoder().decode([JSONValue].self, from: data) {
            var listedIDs = Set<String>()
            for item in list {
                guard let id = item["conversationId"].string, !id.isEmpty else { continue }
                listedIDs.insert(id)
                let existing = subagents.first { $0.id == id }?.status
                let status = Self.subagentStatus(from: item["state"].string, known: existing)
                let activityAt = item["lastStepTime"].string.flatMap { try? Date($0, strategy: .iso8601) } ?? now
                upsertSubagent(id: id, title: item["role"].string ?? L10n.text("Подагент", "Subagent"),
                               type: item["type"].string, prompt: "", status: status, at: activityAt, endedAt: now)
            }
            for index in subagents.indices where subagents[index].status == .running && !listedIDs.contains(subagents[index].id) {
                subagents[index].status = .stopped
                subagents[index].endedAt = now
                subagents[index].lastActivityAt = now
            }
            return
        }
        if body.hasPrefix("Successfully killed ") && body.contains("subagent") {
            let request = pendingSubagentKills.isEmpty ? nil : pendingSubagentKills.removeFirst()
            if let request {
                if request.all || request.ids.isEmpty {
                    stopRunningSubagents(at: now)
                } else {
                    stopRunningSubagents(ids: Set(request.ids), at: now)
                }
            } else if let rolesLine = lineValue(after: "Killed roles:", in: body) {
                let roles = Set(rolesLine.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
                var matched = false
                for index in subagents.indices where subagents[index].status == .running && roles.contains(subagents[index].title) {
                    subagents[index].status = .stopped
                    subagents[index].endedAt = now
                    subagents[index].lastActivityAt = now
                    matched = true
                }
                if !matched { stopRunningSubagents(at: now) }
            } else {
                stopRunningSubagents(at: now)
            }
            return
        }
        if body.hasPrefix("Tool is running as a background task with task id:") {
            let rest = body.dropFirst("Tool is running as a background task with task id:".count)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let id = rest.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).first.map(String.init) ?? ""
            if !id.isEmpty {
                let description = lineValue(after: "Task Description:", in: body)
                let meta: (command: String, summary: String?)?
                if let description {
                    if let index = pendingCommands.lastIndex(where: {
                        $0.command == description || $0.command.hasPrefix(description) || description.hasPrefix($0.command)
                    }) {
                        meta = pendingCommands.remove(at: index)
                    } else {
                        meta = nil
                    }
                } else {
                    meta = pendingCommands.isEmpty ? nil : pendingCommands.removeLast()
                }
                let title = meta?.summary ?? meta?.command ?? description ?? L10n.text("Фоновая задача", "Background task")
                upsertTask(id: id, title: title, command: meta?.command, status: .running, report: nil, at: now)
            }
            return
        }
        if body.hasPrefix("Task: ") && body.contains("Status: ") {
            if let id = lineValue(after: "Task: ", in: body), let rawStatus = lineValue(after: "Status: ", in: body) {
                let status: AgentSubagent.Status = switch rawStatus.uppercased() {
                case "RUNNING": .running
                case "COMPLETED", "DONE": .completed
                case "FAILED", "ERROR": .failed
                case "KILLED", "CANCELLED", "STOPPED": .stopped
                default: .running
                }
                upsertTask(id: id, title: id, command: nil, status: status, report: nil, at: now)
            }
        }
    }

    private mutating func stopRunningSubagents(ids: Set<String>? = nil, at now: Date) {
        for index in subagents.indices where subagents[index].status == .running {
            if let ids, !ids.contains(subagents[index].id) { continue }
            subagents[index].status = .stopped
            subagents[index].endedAt = now
            subagents[index].lastActivityAt = now
        }
    }

    private static func subagentStatus(from rawState: String?, known: AgentSubagent.Status?) -> AgentSubagent.Status {
        let fallback = known ?? .running
        guard let state = rawState?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !state.isEmpty else {
            return fallback
        }
        switch state {
        case "running", "working", "active", "pending", "starting": return .running
        case "idle", "waiting", "completed", "done": return .completed
        case "failed", "error": return .failed
        case "killed", "stopped", "cancelled", "canceled": return .stopped
        // After its process restarts, Antigravity still lists the sub-agents that the restart stopped, in this state.
        case "unspecified": return known ?? .stopped
        default: return fallback
        }
    }

    private static func stripTimestamps(_ content: String) -> String {
        var lines = content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)[...]
        while let first = lines.first {
            let trimmed = first.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("Created At:") || trimmed.hasPrefix("Completed At:") {
                lines.removeFirst()
            } else {
                break
            }
        }
        return lines.joined(separator: "\n")
    }

    private mutating func parseSystemMessage(_ content: String, at now: Date) {
        if content.contains("All your subagents and background tasks have been stopped") {
            for index in subagents.indices where subagents[index].status == .running {
                subagents[index].status = .stopped; subagents[index].endedAt = now; subagents[index].lastActivityAt = now
            }
            for index in backgroundTasks.indices where backgroundTasks[index].status == .running {
                backgroundTasks[index].status = .stopped; backgroundTasks[index].endedAt = now
            }
            return
        }
        // `[Message] timestamp=... sender=<id> priority=... content=...`
        let sender = tokenValue(after: "sender=", in: content)
        let body = content.range(of: "content=").map { String(content[$0.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines) } ?? ""
        if let taskRange = body.range(of: "Task id \""),
           let endQuote = body[taskRange.upperBound...].firstIndex(of: "\"") {
            let taskID = String(body[taskRange.upperBound..<endQuote])
            let canceled = body.contains("was canceled") || body.contains("was cancelled") || body.contains("was killed")
            let failed = !canceled && body.contains("Command exited with code ") && !body.contains("Command exited with code 0.")
            let status: AgentSubagent.Status = canceled ? .stopped : (failed ? .failed : .completed)
            let summary = Self.formatTaskReport(body)
            upsertTask(id: taskID, title: taskID, command: nil, status: status, report: summary, at: now)
            return
        }
        if body.hasPrefix("Subagent "), let id = tokenValue(after: "Subagent ", in: body),
           let index = subagents.firstIndex(where: { $0.id == id }) {
            if body.contains(" has gone idle") || body.contains(" has finished") || body.contains(" has completed") {
                if subagents[index].status == .running { subagents[index].status = .completed }
                subagents[index].endedAt = subagents[index].endedAt ?? now
                subagents[index].lastActivityAt = now
                if subagents[index].report == nil, let range = body.range(of: "most recent response:") {
                    let resp = String(body[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !resp.isEmpty { subagents[index].report = Self.clip(resp, Self.textLimit * 4) }
                }
                return
            }
            if body.contains(" has failed") {
                subagents[index].status = .failed
                subagents[index].endedAt = subagents[index].endedAt ?? now
                subagents[index].lastActivityAt = now
                return
            }
            if body.contains(" was killed") || body.contains(" has been stopped") {
                subagents[index].status = .stopped
                subagents[index].endedAt = subagents[index].endedAt ?? now
                subagents[index].lastActivityAt = now
                return
            }
        }
        if let sender, let index = backgroundTasks.firstIndex(where: { $0.id == sender }) {
            let failed = body.contains("Command exited with code ") && !body.contains("Command exited with code 0.")
            backgroundTasks[index].status = failed ? .failed : .completed
            backgroundTasks[index].endedAt = now
            if !body.isEmpty { backgroundTasks[index].report = Self.formatTaskReport(body) }
            return
        }
        if let sender, let index = subagents.firstIndex(where: { $0.id == sender }) {
            subagents[index].status = .completed
            subagents[index].endedAt = now
            subagents[index].lastActivityAt = now
            if !body.isEmpty { subagents[index].report = Self.clip(body, Self.textLimit * 4) }
        }
    }

    private mutating func upsertSubagent(id: String, title: String, type: String?, prompt: String,
                                         status: AgentSubagent.Status, at now: Date, endedAt: Date? = nil) {
        let stopTime = endedAt ?? now
        if let index = subagents.firstIndex(where: { $0.id == id }) {
            subagents[index].status = status
            subagents[index].lastActivityAt = now
            subagents[index].endedAt = status == .running ? nil : (subagents[index].endedAt ?? stopTime)
            if !title.isEmpty, subagents[index].title.isEmpty { subagents[index].title = title }
            if let type, !type.isEmpty, subagents[index].type == nil { subagents[index].type = type }
        } else {
            subagents.append(AgentSubagent(id: id, title: ActivityDetail.oneLine(title, limit: 120), type: type,
                                           prompt: String(prompt.prefix(500)), background: true, depth: 1,
                                           status: status, startedAt: now, endedAt: status == .running ? nil : stopTime,
                                           lastActivityAt: now))
        }
    }

    private mutating func upsertTask(id: String, title: String, command: String?, status: AgentSubagent.Status,
                                     report: String?, at now: Date) {
        if let index = backgroundTasks.firstIndex(where: { $0.id == id }) {
            backgroundTasks[index].status = status
            if status != .running { backgroundTasks[index].endedAt = backgroundTasks[index].endedAt ?? now }
            if let report, !report.isEmpty { backgroundTasks[index].report = report }
        } else {
            let hasLog = Self.taskLogURL(sessionTranscript: url, taskID: id) != nil
            backgroundTasks.append(AgentBackgroundTask(id: id, kind: .shell, title: ActivityDetail.oneLine(title, limit: 120),
                                                       command: command, status: status, report: report,
                                                       startedAt: now, endedAt: status == .running ? nil : now, hasOutput: hasLog))
        }
    }

    /// Resolves `<brain>/<subagentID>/.system_generated/logs/transcript.jsonl` beside this session's transcript.
    static func subagentTranscriptURL(sessionTranscript: URL, subagentID: String) -> URL? {
        guard !subagentID.isEmpty, subagentID != ".", subagentID != "..", !subagentID.contains(".."),
              subagentID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_".contains($0)) }) else { return nil }
        // `sessionTranscript` is `<brain>/<session>/.system_generated/logs/transcript.jsonl`.
        let brainDir = sessionTranscript
            .deletingLastPathComponent() // logs
            .deletingLastPathComponent() // .system_generated
            .deletingLastPathComponent() // <session>
            .deletingLastPathComponent() // <brain>
        let candidate = brainDir
            .appendingPathComponent(subagentID, isDirectory: true)
            .appendingPathComponent(".system_generated", isDirectory: true)
            .appendingPathComponent("logs", isDirectory: true)
            .appendingPathComponent("transcript.jsonl")
            .standardizedFileURL
        guard candidate.path.hasPrefix(brainDir.standardizedFileURL.path + "/") else { return nil }
        return candidate
    }

    private mutating func pollSubagentTranscripts(at now: Date) {
        for index in subagents.indices {
            let id = subagents[index].id
            guard let childURL = Self.subagentTranscriptURL(sessionTranscript: url, subagentID: id),
                  let handle = try? FileHandle(forReadingFrom: childURL) else { continue }
            defer { try? handle.close() }
            let fileSize = (try? handle.seekToEnd()) ?? 0
            var childOffset = childOffsets[id] ?? 0
            if fileSize < childOffset { childOffset = 0 }
            guard fileSize > childOffset else { continue }
            do { try handle.seek(toOffset: childOffset) } catch { continue }
            let toRead = Int(min(fileSize - childOffset, UInt64(Self.maxChunkBytes)))
            guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty,
                  let lastNewline = chunk.lastIndex(of: 0x0A) else { continue }
            let complete = chunk[...lastNewline]
            childOffsets[id] = childOffset + UInt64(complete.count)

            let decoder = JSONDecoder()
            var start = complete.startIndex
            while start < complete.endIndex {
                let end = complete[start...].firstIndex(of: 0x0A) ?? complete.endIndex
                let lineData = complete[start..<end]
                start = end < complete.endIndex ? complete.index(after: end) : complete.endIndex
                guard !lineData.isEmpty,
                      let entry = try? decoder.decode(JSONValue.self, from: lineData) else { continue }
                processChildEntry(entry, for: index, at: now)
            }
        }
    }

    private mutating func processChildEntry(_ entry: JSONValue, for index: Int, at now: Date) {
        let id = subagents[index].id
        let stepIndex = entry["step_index"].int ?? {
            let next = childStepCounters[id, default: 0]
            childStepCounters[id] = next + 1
            return next
        }()
        switch entry["type"].string {
        case "PLANNER_RESPONSE":
            let input = max(0, entry["input_tokens"].int ?? 0) + max(0, entry["cache_read_tokens"].int ?? 0)
            let output = max(0, entry["output_tokens"].int ?? 0)
            if input + output > 0 {
                let total = childTokens[id, default: 0] + input + output
                childTokens[id] = total
                subagents[index].tokens = total
            }
            if let model = entry["model"].string, !model.isEmpty, subagents[index].type == nil {
                subagents[index].type = model
            }
            let text = (entry["response"].string ?? entry["content"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty {
                appendChildStep(.init(id: "s\(stepIndex):text", kind: .text, text: Self.clip(text, Self.textLimit)), to: index)
            }
            for (offset, call) in entry["tool_calls"].array.enumerated() {
                let name = call["name"].string ?? ""
                guard !name.isEmpty else { continue }
                let args = call["args"] != .null ? call["args"] : call["arguments"]
                let callID = "s\(stepIndex):tool:\(offset)"
                let toolCall = childToolCall(id: callID, name: name, args: args)
                let summaryLine = [toolCall.title, toolCall.inputSummary].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ": ")
                appendChildStep(.init(id: callID, kind: .tool, text: Self.clip(summaryLine.isEmpty ? name : summaryLine, 300), toolCall: toolCall), to: index)
                subagents[index].toolUses = (subagents[index].toolUses ?? 0) + 1
                subagents[index].activity = ActivityDetail.oneLine(toolCall.title.isEmpty ? name : toolCall.title, limit: 160)
                if subagents[index].status == .running {
                    subagents[index].pendingTools.append(.init(id: callID, name: toolCall.title.isEmpty ? name : toolCall.title))
                }
                childPendingCallIDs[id, default: []].append(callID)
            }
            subagents[index].lastActivityAt = max(subagents[index].lastActivityAt, now)
        case "GENERIC":
            guard let content = entry["content"].string, !content.isEmpty else { return }
            let body = Self.stripTimestamps(content).trimmingCharacters(in: .whitespacesAndNewlines)
            let isError = body.contains("Command exited with code ") && !body.contains("Command exited with code 0.")
                || body.hasPrefix("Error:") || body.hasPrefix("Failed")
            let callID = childPendingCallIDs[id]?.isEmpty == false ? childPendingCallIDs[id]!.removeFirst() : nil
            if let callID {
                subagents[index].pendingTools.removeAll { $0.id == callID }
                if let stepIdx = subagents[index].steps.firstIndex(where: { $0.id == callID }) {
                    subagents[index].steps[stepIdx].toolCall?.status = isError ? .failed : .completed
                }
                appendChildStep(.init(id: callID + ":result", kind: .result, text: Self.clip(body, Self.resultLimit), isError: isError), to: index)
            } else if !body.isEmpty {
                appendChildStep(.init(id: "s\(stepIndex):result", kind: .result, text: Self.clip(body, Self.resultLimit), isError: isError), to: index)
            }
            if subagents[index].status == .running {
                subagents[index].activity = subagents[index].pendingTools.last?.name
            }
            subagents[index].lastActivityAt = max(subagents[index].lastActivityAt, now)
        default: break
        }
    }

    private mutating func appendChildStep(_ step: AgentSubagent.Step, to index: Int) {
        if let existing = subagents[index].steps.firstIndex(where: { $0.id == step.id }) {
            subagents[index].steps[existing] = step
            return
        }
        subagents[index].steps.append(step)
        let overflow = subagents[index].steps.count - Self.stepLimit
        if overflow > 0 {
            subagents[index].steps.removeFirst(overflow)
            subagents[index].droppedSteps += overflow
        }
    }

    private func childToolCall(id: String, name: String, args: JSONValue) -> AgentToolCall {
        func arg(_ keys: String...) -> String? {
            for key in keys {
                if let value = unquote(args[key].string), !value.isEmpty { return value }
            }
            return nil
        }
        let path = arg("Path", "path", "file_path", "TargetFile", "AbsolutePath", "DirectoryPath")
        let locations = path.map { [AgentToolCall.Location(path: $0)] } ?? []
        switch name {
        case "read_file", "view_file", "view_file_outline", "view_code_item":
            return .init(id: id, kind: .read, status: .inProgress, title: ToolCallText.read(path ?? name), locations: locations)
        case "edit_file", "write_file", "replace_file_content", "multi_replace_file_content", "write_to_file":
            return .init(id: id, kind: .edit, status: .inProgress, title: ToolCallText.edit(path ?? name), locations: locations)
        case "run_command":
            let cmd = arg("CommandLine", "command") ?? ""
            let summary = arg("toolSummary")
            return .init(id: id, kind: .execute, status: .inProgress, title: summary ?? (cmd.isEmpty ? name : cmd),
                         content: cmd.isEmpty ? [] : [.terminal(.init(command: cmd))],
                         inputSummary: summary != nil && !cmd.isEmpty ? cmd : nil)
        case "grep_search", "find_by_name", "list_dir":
            let query = arg("Query", "Pattern", "pattern", "SearchPath") ?? path ?? name
            return .init(id: id, kind: .search, status: .inProgress, title: ToolCallText.search(query), locations: locations)
        case "search_web", "read_url_content":
            let query = arg("query", "Url", "url") ?? name
            return .init(id: id, kind: .fetch, status: .inProgress, title: name == "search_web" ? ToolCallText.webSearch(query) : ToolCallText.fetch(query))
        default:
            let summary = arg("toolSummary", "Prompt", "Message", "Action")
            return .init(id: id, kind: .other, status: .inProgress, title: name, locations: locations,
                         inputSummary: summary.map { ActivityDetail.oneLine($0, limit: 200) })
        }
    }

    private static func clip(_ text: String, _ limit: Int) -> String {
        text.count > limit ? String(text.prefix(limit - 1)) + "…" : text
    }

    /// Resolves `<brain>/<session>/.system_generated/tasks/<taskName>.log` for a task ID (`<session>/<taskName>` or `<taskName>`).
    static func taskLogURL(sessionTranscript: URL, taskID: String) -> URL? {
        let leaf = taskID.split(separator: "/").last.map(String.init) ?? ""
        guard !leaf.isEmpty, leaf != ".", leaf != "..", !leaf.contains(".."),
              leaf.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) else { return nil }
        // `sessionTranscript` is `<brain>/<session>/.system_generated/logs/transcript.jsonl`.
        let tasksDir = sessionTranscript.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("tasks", isDirectory: true)
        let candidate = tasksDir.appendingPathComponent(leaf + ".log").standardizedFileURL
        guard candidate.path.hasPrefix(tasksDir.standardizedFileURL.path + "/") else { return nil }
        return candidate
    }

    /// Reads the tail of a background task's log file on disk (read-only, bounded to `maxBytes`).
    static func readTaskOutput(sessionTranscript: URL, taskID: String, maxBytes: Int = 65_536) -> AgentTaskOutput? {
        guard let logURL = taskLogURL(sessionTranscript: sessionTranscript, taskID: taskID),
              let handle = try? FileHandle(forReadingFrom: logURL) else { return nil }
        defer { try? handle.close() }
        let total = Int((try? handle.seekToEnd()) ?? 0)
        let truncated = total > maxBytes
        if truncated {
            do { try handle.seek(toOffset: UInt64(total - maxBytes)) } catch { return nil }
        } else {
            do { try handle.seek(toOffset: 0) } catch { return nil }
        }
        guard let data = try? handle.readToEnd() else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        return AgentTaskOutput(text: text, totalBytes: total, truncated: truncated)
    }

    /// The final reply after the transcript's last user message, or nil while the last model step still calls tools.
    /// Reads at most the last `maxBytes`. With `since`, a reply written before that date belongs to an earlier turn.
    static func finalAssistantReply(at url: URL, since: Date? = nil, maxBytes: UInt64 = 262_144) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: size - min(size, maxBytes))) != nil,
              let data = try? handle.readToEnd() else { return nil }
        let decoder = JSONDecoder()
        // A line cut by the read limit does not decode and is skipped.
        for line in data.split(separator: 0x0A).reversed() {
            guard let entry = try? decoder.decode(JSONValue.self, from: line) else { continue }
            switch entry["type"].string {
            case "USER_INPUT": return nil
            case "PLANNER_RESPONSE":
                guard entry["tool_calls"].array.isEmpty else { return nil }
                let text = (entry["content"].string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if let since {
                    // Transcript dates may have whole seconds only.
                    guard let created = entry["created_at"].string.flatMap(date), created >= since.addingTimeInterval(-1) else { return nil }
                }
                return text
            default: continue
            }
        }
        return nil
    }
    private static func date(_ text: String) -> Date? {
        (try? Date(text, strategy: .iso8601)) ?? (try? Date(text, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)))
    }

    /// Formats a task completion `SYSTEM_MESSAGE` body concisely (exit code, duration, and first meaningful output line).
    private static func formatTaskReport(_ body: String) -> String {
        let lines = body.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let exitLine = lines.first { $0.hasPrefix("Command exited with code ") }
        let durationLine = lines.first { $0.hasPrefix("Duration:") }
        var parts = [exitLine, durationLine].compactMap { $0 }
        if let outputIndex = lines.firstIndex(of: "Command output:") {
            let tail = lines[(outputIndex + 1)...].filter { !$0.hasPrefix("Log: ") }
            if let last = tail.last { parts.append(last) }
        }
        let joined = parts.isEmpty ? body : parts.joined(separator: " · ")
        return ActivityDetail.oneLine(joined, limit: 200)
    }

    private func unquote(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if raw.hasPrefix("\""), raw.hasSuffix("\""),
           let decoded = try? JSONDecoder().decode(String.self, from: Data(raw.utf8)) { return decoded }
        return raw
    }

    private func stringList(_ value: JSONValue) -> [String] {
        let array = value.array
        if !array.isEmpty {
            return array.compactMap { unquote($0.string) }.filter { !$0.isEmpty }
        }
        if let raw = value.string, let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([String].self, from: data) {
            return decoded.filter { !$0.isEmpty }
        }
        return []
    }

    private func extractJSONField(_ key: String, from text: String) -> String? {
        guard let open = text.firstIndex(of: "{"), let close = text[open...].firstIndex(of: "}"),
              let data = String(text[open...close]).data(using: .utf8),
              let object = try? JSONDecoder().decode(JSONValue.self, from: data) else { return nil }
        return object[key].string
    }

    private func lineValue(after prefix: String, in text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix(prefix) {
            let value = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return nil
    }

    private func tokenValue(after prefix: String, in text: String) -> String? {
        guard let range = text.range(of: prefix) else { return nil }
        let rest = text[range.upperBound...]
        let value = rest.prefix { !$0.isWhitespace && !$0.isNewline }
        return value.isEmpty ? nil : String(value)
    }
}
