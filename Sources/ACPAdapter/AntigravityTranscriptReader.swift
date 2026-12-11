import Foundation
import AgentContract
import ContextCore

/// Incremental, read-only tail reader for Antigravity's native `transcript.jsonl`.
///
/// Antigravity 1.5.26 omits several signals from its ACP stream (`usage_update`, `compaction_update`, subagent/task
/// lifecycle updates and `SYSTEM_MESSAGE` completions) while writing them to its own session transcript under the
/// isolated Switchboard home. Reading newly appended lines during an active turn (never in idle) surfaces token usage,
/// context compaction dividers, subagents and background tasks without polling loops or mutating agent state.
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
    private var lastEmittedSubagents: [AgentSubagent] = []
    private var lastEmittedTasks: [AgentBackgroundTask] = []

    init(url: URL, contextWindow: @escaping @Sendable (String) -> Int? = { _ in nil }, startAtEnd: Bool = true) {
        self.url = url
        self.contextWindow = contextWindow
        if startAtEnd, let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.uint64Value {
            self.offset = size
        }
    }

    /// Drops finished subagents/tasks from earlier turns while keeping still-running ones, byte offset and cumulative counters.
    mutating func beginTurn() {
        subagents.removeAll { $0.status != .running }
        backgroundTasks.removeAll { $0.status != .running }
        pendingSubagents.removeAll()
        pendingSubagentKills.removeAll()
        pendingCommands.removeAll()
    }

    struct PollResult: Sendable {
        var payloads: [AgentEvent.Payload] = []
        /// Compaction items to persist in the turn's history record.
        var historyItems: [TranscriptItem] = []
    }

    /// Reads any newly completed JSONL lines since `offset` and translates them into contract events.
    mutating func poll(turnID: String, at now: Date = Date()) -> PollResult {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return PollResult() }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        if fileSize < offset { offset = 0 } // Truncated or recreated file.
        guard fileSize > offset else { return PollResult() }
        do { try handle.seek(toOffset: offset) } catch { return PollResult() }
        let toRead = Int(min(fileSize - offset, UInt64(Self.maxChunkBytes)))
        guard let chunk = try? handle.read(upToCount: toRead), !chunk.isEmpty else { return PollResult() }
        // Advance only through the last newline so a half-written trailing line waits for the next poll.
        guard let lastNewline = chunk.lastIndex(of: 0x0A) else { return PollResult() }
        let complete = chunk[...lastNewline]
        offset += UInt64(complete.count)

        var result = PollResult()
        var latestUsage: (total: TokenCounters, snapshot: UsageSnapshot)?
        var start = complete.startIndex
        while start < complete.endIndex {
            let end = complete[start...].firstIndex(of: 0x0A) ?? complete.endIndex
            let lineData = complete[start..<end]
            start = end < complete.endIndex ? complete.index(after: end) : complete.endIndex
            guard !lineData.isEmpty,
                  let entry = try? JSONDecoder().decode(JSONValue.self, from: Data(lineData)) else { continue }
            process(entry, turnID: turnID, at: now, latestUsage: &latestUsage, into: &result)
        }
        if let usage = latestUsage {
            result.payloads.append(.usage(turn: turnID, total: usage.total, snapshot: usage.snapshot))
        }
        if subagents != lastEmittedSubagents {
            lastEmittedSubagents = subagents
            result.payloads.append(.subagents(subagents))
        }
        if backgroundTasks != lastEmittedTasks {
            lastEmittedTasks = backgroundTasks
            result.payloads.append(.backgroundTasks(backgroundTasks))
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
                let status = Self.subagentStatus(from: item["state"].string, fallback: existing ?? .running)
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
                let meta = pendingCommands.isEmpty ? nil : pendingCommands.removeFirst()
                let title = meta?.summary ?? meta?.command ?? L10n.text("Фоновая задача", "Background task")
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

    private static func subagentStatus(from rawState: String?, fallback: AgentSubagent.Status) -> AgentSubagent.Status {
        guard let state = rawState?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !state.isEmpty else {
            return fallback
        }
        switch state {
        case "running", "working", "active", "pending", "starting": return .running
        case "idle", "waiting", "completed", "done": return .completed
        case "failed", "error": return .failed
        case "killed", "stopped", "cancelled", "canceled": return .stopped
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
                    if !resp.isEmpty { subagents[index].report = ActivityDetail.oneLine(resp, limit: 240) }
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
            if !body.isEmpty { subagents[index].report = ActivityDetail.oneLine(body, limit: 240) }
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
