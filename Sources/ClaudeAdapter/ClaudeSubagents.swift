import Foundation
import ContextCore
import AgentContract

/// Follows one CLI session's sub-agents from its stream-json frames: `system/task_*` lifecycle events
/// and the sub-agents' own messages (`parent_tool_use_id` = the Agent tool call that started them).
struct ClaudeSubagentTracker {
    static let stepLimit = 150, textLimit = 2000, resultLimit = 800, agentLimit = 24
    /// Frames without visible content (streamed output, tool progress) move `lastActivityAt` at most this often,
    /// so token streaming does not republish the list.
    static let activityGranularity: TimeInterval = 30
    private(set) var agents: [AgentSubagent] = []
    /// Agent tool call ID -> task ID.
    private var calls: [String: String] = [:]
    /// Every sub-agent this CLI session started, including ones cleared from the list: `SendMessage` may resume a finished one.
    private(set) var startedIDs: Set<String> = []
    /// Sub-agents seen in a `background_tasks_changed` level; leaving it ends them.
    private var leveled: Set<String> = []

    /// Returns true when the list changed.
    mutating func observe(_ value: JSONValue, now: Date = Date()) -> Bool {
        switch value["type"].string {
        case "system": return system(value, now: now)
        case "assistant":
            guard let index = index(call: value["parent_tool_use_id"].string) else { return false }
            var changed = false
            for part in value["message"]["content"].array {
                switch part["type"].string {
                case "text":
                    guard let text = part["text"].string, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                    append(.init(id: (value["message"]["id"].string ?? UUID().uuidString) + ":text", kind: .text, text: Self.clip(text, Self.textLimit)), to: index)
                    changed = true
                case "tool_use":
                    let name = part["name"].string ?? "", call = part["id"].string ?? UUID().uuidString
                    let structured = ClaudeToolCalls.toolCall(id: call, name: name, input: part["input"])
                    append(.init(id: call, kind: .tool, text: Self.toolLine(name, input: part["input"]), toolCall: structured), to: index)
                    if !agents[index].pendingTools.contains(where: { $0.id == call }) {
                        agents[index].pendingTools.append(.init(id: call, name: name, timeout: Self.timeout(part["input"])))
                    }
                    changed = true
                default: break
                }
            }
            return touch(index, now: now, changed: changed)
        case "user":
            guard let index = index(call: value["parent_tool_use_id"].string) else { return false }
            var changed = false
            for part in value["message"]["content"].array where part["type"].string == "tool_result" {
                let callID = part["tool_use_id"].string
                let isError = part["is_error"].bool == true
                let text = ClaudeIntegration.toolResultText(part["content"])
                if let callID, let stepIdx = agents[index].steps.firstIndex(where: { $0.id == callID }) {
                    agents[index].steps[stepIdx].toolCall?.status = isError ? .failed : .completed
                }
                append(.init(id: (callID ?? UUID().uuidString) + ":result", kind: .result,
                             text: Self.clip(text, Self.resultLimit), isError: isError), to: index)
                agents[index].pendingTools.removeAll { $0.id == callID }
                changed = true
            }
            return touch(index, now: now, changed: changed)
        default:
            // Streamed output, tool progress and API retries of a sub-agent show that it is alive.
            guard let index = index(call: value["parent_tool_use_id"].string) else { return false }
            return touch(index, now: now, changed: false)
        }
    }
    /// Records activity; without other changes only once per `activityGranularity`. Returns true when the list changed.
    private mutating func touch(_ index: Int, now: Date, changed: Bool) -> Bool {
        guard agents[index].status == .running else { return changed }
        guard changed || now.timeIntervalSince(agents[index].lastActivityAt) >= Self.activityGranularity else { return false }
        agents[index].lastActivityAt = max(agents[index].lastActivityAt, now)
        return true
    }
    var runningIDs: [String] { agents.filter { $0.status == .running }.map(\.id) }
    var runningBackgroundIDs: [String] { agents.filter { $0.status == .running && $0.background }.map(\.id) }
    /// The CLI is gone: sub-agents still running will not report anymore.
    mutating func stopRunning(now: Date = Date()) -> Bool {
        leveled.removeAll()
        var changed = false
        for index in agents.indices where agents[index].status == .running {
            agents[index].status = .stopped; agents[index].endedAt = now; agents[index].activity = nil; agents[index].pendingTools = []; changed = true
        }
        return changed
    }
    /// The CLI confirmed a user stop of this sub-agent. Returns true when the list changed.
    mutating func stop(_ id: String, now: Date = Date()) -> Bool {
        guard let index = agents.firstIndex(where: { $0.id == id && $0.status == .running }) else { return false }
        finish(index, status: .stopped, now: now)
        return true
    }
    /// A new user message starts a fresh delegation round; running sub-agents and those in `keeping` (they wait for their
    /// own background commands and resume when these finish) stay visible.
    mutating func clearFinished(keeping: Set<String> = []) -> Bool {
        let before = agents.count
        agents.removeAll { $0.status != .running && !keeping.contains($0.id) }
        calls = calls.filter { call in agents.contains { $0.id == call.value } }
        return agents.count != before
    }

    private mutating func system(_ value: JSONValue, now: Date) -> Bool {
        if value["subtype"].string == "background_tasks_changed" {
            let live = Set(value["tasks"].array.compactMap { entry -> String? in
                guard entry["task_type"].string == "local_agent" || entry["subagent_type"].string != nil else { return nil }
                return entry["task_id"].string
            })
            var changed = false
            for index in agents.indices where agents[index].status == .running && leveled.contains(agents[index].id) && !live.contains(agents[index].id) {
                finish(index, status: .completed, now: now)
                changed = true
            }
            leveled = live
            return changed
        }
        guard let task = value["task_id"].string else { return false }
        switch value["subtype"].string {
        case "task_started":
            guard value["task_type"].string == "local_agent" || value["subagent_type"].string != nil else { return false }
            if let call = value["tool_use_id"].string { calls[call] = task }
            startedIDs.insert(task)
            if let index = agents.firstIndex(where: { $0.id == task }) {
                // A background sub-agent resumes when its own background work finishes.
                agents[index].status = .running; agents[index].endedAt = nil; agents[index].activity = nil
                agents[index].pendingTools = []; agents[index].lastActivityAt = now
                return true
            }
            agents.append(.init(id: task, title: Self.clip(Self.line(value["description"].string ?? ""), 200), type: value["subagent_type"].string,
                                prompt: Self.clip(value["prompt"].string ?? "", Self.textLimit * 4), background: value["is_backgrounded"].bool == true,
                                depth: max(1, value["spawn_depth"].int ?? 1), startedAt: now))
            if agents.count > Self.agentLimit, let oldest = agents.firstIndex(where: { $0.status != .running }) { agents.remove(at: oldest) }
            return true
        case "task_progress":
            guard let index = agents.firstIndex(where: { $0.id == task }) else { return false }
            if let text = value["description"].string.map(Self.line), !text.isEmpty { agents[index].activity = Self.clip(text, 200) }
            usage(value["usage"], index: index)
            if agents[index].status == .running { agents[index].lastActivityAt = max(agents[index].lastActivityAt, now) }
            return true
        case "task_updated":
            guard let index = agents.firstIndex(where: { $0.id == task }) else { return false }
            let patch = value["patch"]
            var changed = false
            if patch["is_backgrounded"].bool == true, !agents[index].background {
                agents[index].background = true
                changed = true
            }
            if let status = Self.status(patch["status"].string) {
                finish(index, status: status, now: now)
                changed = true
            }
            return changed
        case "task_notification":
            guard let index = agents.firstIndex(where: { $0.id == task }) else { return false }
            finish(index, status: Self.status(value["status"].string) ?? .completed, now: now)
            if let summary = value["summary"].string, !summary.isEmpty { agents[index].report = Self.clip(summary, Self.textLimit * 4) }
            usage(value["usage"], index: index)
            return true
        default: return false
        }
    }
    private mutating func finish(_ index: Int, status: AgentSubagent.Status, now: Date) {
        agents[index].status = status; agents[index].activity = nil; agents[index].pendingTools = []
        if agents[index].endedAt == nil { agents[index].endedAt = now }
    }
    private mutating func usage(_ usage: JSONValue, index: Int) {
        if let tools = usage["tool_uses"].int { agents[index].toolUses = tools }
        if let tokens = usage["total_tokens"].int { agents[index].tokens = tokens }
    }
    private mutating func append(_ step: AgentSubagent.Step, to index: Int) {
        if let existing = agents[index].steps.firstIndex(where: { $0.id == step.id }) { agents[index].steps[existing] = step; return }
        agents[index].steps.append(step)
        let overflow = agents[index].steps.count - Self.stepLimit
        if overflow > 0 { agents[index].steps.removeFirst(overflow); agents[index].droppedSteps += overflow }
    }
    private func index(call: String?) -> Int? {
        guard let call, let task = calls[call] else { return nil }
        return agents.firstIndex { $0.id == task }
    }
    static func status(_ raw: String?) -> AgentSubagent.Status? {
        switch raw {
        case "completed": .completed
        case "failed", "error": .failed
        case "killed", "stopped", "cancelled", "canceled", "aborted": .stopped
        default: nil
        }
    }
    /// A tool call's own time limit in seconds: `timeout` (Bash) or `timeout_ms`, both in milliseconds.
    static func timeout(_ input: JSONValue) -> TimeInterval? {
        guard let milliseconds = input["timeout"].int ?? input["timeout_ms"].int, milliseconds > 0 else { return nil }
        return TimeInterval(milliseconds) / 1000
    }
    /// One line for a tool call: its name and the most telling input field.
    static func toolLine(_ name: String, input: JSONValue) -> String {
        for key in ["description", "command", "file_path", "path", "pattern", "url", "query", "prompt", "expression"] {
            if let text = input[key].string.map(line), !text.isEmpty { return name + ": " + clip(text, 300) }
        }
        let rest = input.object.isEmpty ? "" : clip(line(input.display), 300)
        return rest.isEmpty ? name : name + ": " + rest
    }
    static func line(_ text: String) -> String {
        text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }
    static func clip(_ text: String, _ limit: Int) -> String { text.count > limit ? String(text.prefix(limit - 1)) + "…" : text }
}
