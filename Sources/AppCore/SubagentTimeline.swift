import Foundation
import AgentContract

/// Structured, UI-ready timeline for one sub-agent's execution history.
///
/// Pairs `.tool` steps with their matching `.result` steps (including parallel tool calls),
/// groups consecutive tool calls into scannable activity cards (Zed ACP / T3 Code style),
/// and preserves assistant messages and unmatched results in chronological order.
public enum SubagentTimeline {
    public enum ToolStatus: String, Sendable, Equatable {
        case running, completed, failed
    }

    public struct ToolEntry: Identifiable, Sendable, Equatable {
        public let id: String
        public let kind: AgentToolCall.Kind
        public let title: String
        public let summary: String?
        public let command: String?
        public let locations: [AgentToolCall.Location]
        public let diffs: [AgentToolCall.Diff]
        public let resultText: String?
        public let status: ToolStatus

        public var hasDetails: Bool {
            (summary?.isEmpty == false)
                || (command?.isEmpty == false && command != title)
                || !diffs.isEmpty
                || resultText != nil
        }

        public init(id: String, kind: AgentToolCall.Kind, title: String, summary: String? = nil, command: String? = nil,
                    locations: [AgentToolCall.Location] = [], diffs: [AgentToolCall.Diff] = [],
                    resultText: String? = nil, status: ToolStatus) {
            self.id = id; self.kind = kind; self.title = title; self.summary = summary; self.command = command
            self.locations = locations; self.diffs = diffs; self.resultText = resultText; self.status = status
        }
    }

    public enum Block: Identifiable, Sendable, Equatable {
        case message(id: String, text: String)
        case toolGroup(id: String, calls: [ToolEntry])
        case orphanResult(id: String, text: String, isError: Bool)

        public var id: String {
            switch self {
            case .message(let id, _), .toolGroup(let id, _), .orphanResult(let id, _, _): id
            }
        }
    }

    /// Builds grouped timeline blocks from a sub-agent's flat step stream.
    public static func blocks(for agent: AgentSubagent) -> [Block] {
        blocks(steps: agent.steps, isRunning: agent.status == .running, pendingToolIDs: Set(agent.pendingTools.map(\.id)))
    }

    /// `pendingToolIDs` are the tool calls that still wait for a result; without `isRunning` no call counts as running.
    public static func blocks(steps: [AgentSubagent.Step], isRunning: Bool, pendingToolIDs: Set<String>) -> [Block] {
        // Index results by their paired tool step ID (`<toolID>:result`).
        var resultsByToolID: [String: AgentSubagent.Step] = [:]
        var toolIDs = Set<String>()
        for step in steps where step.kind == .tool {
            toolIDs.insert(step.id)
        }
        var consumedResultIDs = Set<String>()
        for step in steps where step.kind == .result {
            if step.id.hasSuffix(":result") {
                let baseID = String(step.id.dropLast(":result".count))
                if toolIDs.contains(baseID) {
                    resultsByToolID[baseID] = step
                    consumedResultIDs.insert(step.id)
                }
            }
        }

        var result: [Block] = []
        var currentTools: [ToolEntry] = []

        func flushTools() {
            guard !currentTools.isEmpty else { return }
            result.append(.toolGroup(id: "group:" + currentTools[0].id, calls: currentTools))
            currentTools.removeAll(keepingCapacity: true)
        }

        for step in steps {
            switch step.kind {
            case .text:
                let trimmed = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                flushTools()
                result.append(.message(id: step.id, text: step.text))

            case .tool:
                let paired = resultsByToolID[step.id]
                let entry = makeToolEntry(step: step, pairedResult: paired, isRunning: isRunning, pendingIDs: pendingToolIDs)
                currentTools.append(entry)

            case .result:
                if consumedResultIDs.contains(step.id) { continue }
                flushTools()
                result.append(.orphanResult(id: step.id, text: step.text, isError: step.isError))
            }
        }
        flushTools()
        return result
    }

    private static func makeToolEntry(step: AgentSubagent.Step, pairedResult: AgentSubagent.Step?,
                                      isRunning: Bool, pendingIDs: Set<String>) -> ToolEntry {
        let isPending = isRunning && (
            pendingIDs.contains(step.id)
                || step.id.split(separator: ":").last.map { pendingIDs.contains(String($0)) } == true
                || (pairedResult == nil && step.toolCall?.status == .inProgress)
        )
        let status: ToolStatus
        if pairedResult?.isError == true || step.toolCall?.status == .failed || step.toolCall?.status == .rejected {
            status = .failed
        } else if isPending {
            status = .running
        } else {
            status = .completed
        }

        if let call = step.toolCall {
            let title = call.title.isEmpty ? step.text : call.title
            let command = call.terminal?.command
            let summary = call.inputSummary.flatMap { $0.isEmpty || $0 == title ? nil : $0 }
            return ToolEntry(
                id: step.id,
                kind: call.kind,
                title: title,
                summary: summary,
                command: command,
                locations: call.locations,
                diffs: call.diffs,
                resultText: pairedResult?.text,
                status: status
            )
        }

        let parsed = parseLegacyToolText(step.text)
        return ToolEntry(
            id: step.id,
            kind: parsed.kind,
            title: parsed.title,
            summary: parsed.summary,
            command: parsed.kind == .execute ? parsed.summary : nil,
            locations: [],
            diffs: [],
            resultText: pairedResult?.text,
            status: status
        )
    }

    /// Infers tool kind and readable title from legacy `"ToolName: argument"` strings.
    static func parseLegacyToolText(_ text: String) -> (kind: AgentToolCall.Kind, title: String, summary: String?) {
        guard let colon = text.range(of: ": ") else {
            return (inferKind(text), text, nil)
        }
        let name = String(text[..<colon.lowerBound]).trimmingCharacters(in: .whitespaces)
        let rest = String(text[colon.upperBound...]).trimmingCharacters(in: .whitespaces)
        let kind = inferKind(name)
        switch kind {
        case .read: return (.read, ToolCallText.read(rest), nil)
        case .edit: return (.edit, ToolCallText.edit(rest), nil)
        case .search: return (.search, ToolCallText.search(rest), nil)
        case .execute: return (.execute, rest.isEmpty ? name : rest, nil)
        case .fetch: return (.fetch, name.lowercased().contains("search") ? ToolCallText.webSearch(rest) : ToolCallText.fetch(rest), nil)
        default: return (kind, name, rest.isEmpty ? nil : rest)
        }
    }

    static func inferKind(_ name: String) -> AgentToolCall.Kind {
        switch name.lowercased() {
        case "read", "read_file", "view_file", "notebookread": .read
        case "edit", "multiedit", "write", "notebookedit", "edit_file", "write_file": .edit
        case "delete", "remove": .delete
        case "bash", "powershell", "run_command", "shell": .execute
        case "grep", "glob", "ls", "grep_search", "find_by_name", "list_dir": .search
        case "webfetch", "websearch", "search_web", "read_url_content": .fetch
        case "agent", "task", "todowrite", "invoke_subagent": .think
        case "enterplanmode", "exitplanmode": .switchMode
        default: .other
        }
    }
}
