import Foundation
import Testing
import AgentContract
import ContextCore
@testable import ACPAdapter
@testable import ClaudeAdapter

struct SubagentTimelineTests {
    @Test func pairsParallelToolsGroupsConsecutiveCallsAndSplitsOnMessages() {
        let readCall = AgentToolCall(id: "t1", kind: .read, status: .completed, title: "Read Models.swift",
                                     locations: [.init(path: "/repo/Sources/Models.swift", line: 12)])
        let bashCall = AgentToolCall(id: "t2", kind: .execute, status: .failed, title: "swift test",
                                     content: [.terminal(.init(command: "swift test"))])
        let editCall = AgentToolCall(id: "t3", kind: .edit, status: .inProgress, title: "Edit Models.swift",
                                     content: [.diff(.init(path: "/repo/Sources/Models.swift", oldText: "a", newText: "b"))])
        let agent = AgentSubagent(
            id: "sub-1", title: "Worker", type: "general-purpose", prompt: "Fix bug", background: true, depth: 1,
            status: .running, startedAt: Date(timeIntervalSince1970: 100),
            steps: [
                .init(id: "t1", kind: .tool, text: "Read: Models.swift", toolCall: readCall),
                .init(id: "t2", kind: .tool, text: "Bash: swift test", toolCall: bashCall),
                .init(id: "t1:result", kind: .result, text: "file contents"),
                .init(id: "t2:result", kind: .result, text: "exit code 1", isError: true),
                .init(id: "m1", kind: .text, text: "Found the failure, patching now."),
                .init(id: "t3", kind: .tool, text: "Edit: Models.swift", toolCall: editCall),
            ],
            pendingTools: [.init(id: "t3", name: "Edit")]
        )

        let blocks = SubagentTimeline.blocks(for: agent)
        #expect(blocks.count == 3)
        guard case .toolGroup(_, let firstGroup) = blocks[0],
              case .message(_, let message) = blocks[1],
              case .toolGroup(_, let secondGroup) = blocks[2] else {
            Issue.record("Unexpected timeline block structure: \(blocks)")
            return
        }
        #expect(firstGroup.count == 2)
        #expect(firstGroup[0].kind == .read && firstGroup[0].status == .completed && firstGroup[0].resultText == "file contents")
        #expect(firstGroup[1].kind == .execute && firstGroup[1].status == .failed && firstGroup[1].resultText == "exit code 1")
        #expect(message == "Found the failure, patching now.")
        #expect(secondGroup.count == 1)
        #expect(secondGroup[0].kind == .edit && secondGroup[0].status == .running && secondGroup[0].diffs.count == 1)
    }

    @Test func stepsOfAnEndedRunShowNoRunningTool() {
        let steps: [AgentSubagent.Step] = [.init(id: "t1", kind: .tool, text: "Bash: make", toolCall: AgentToolCall(
            id: "t1", kind: .execute, status: .inProgress, title: "make"))]
        func status(_ isRunning: Bool) -> SubagentTimeline.ToolStatus? {
            guard case .toolGroup(_, let calls)? = SubagentTimeline.blocks(steps: steps, isRunning: isRunning, pendingToolIDs: ["t1"]).first
            else { return nil }
            return calls.first?.status
        }
        #expect(status(true) == .running && status(false) == .completed)
        #expect(SubagentTimeline.blocks(steps: [], isRunning: false, pendingToolIDs: []).isEmpty)
    }

    @Test func legacyPlainToolStepsInferKindAndPreserveOrphanResults() {
        let agent = AgentSubagent(
            id: "sub-2", title: "Legacy", type: nil, prompt: "", background: false, depth: 1,
            status: .completed, startedAt: Date(timeIntervalSince1970: 100),
            steps: [
                .init(id: "dropped:result", kind: .result, text: "stray error", isError: true),
                .init(id: "c1", kind: .tool, text: "Grep: SubagentsPanel"),
                .init(id: "c1:result", kind: .result, text: "SubagentsView.swift:130"),
            ]
        )

        let blocks = SubagentTimeline.blocks(for: agent)
        #expect(blocks.count == 2)
        guard case .orphanResult(_, let orphanText, let orphanErr) = blocks[0],
              case .toolGroup(_, let calls) = blocks[1] else {
            Issue.record("Unexpected blocks: \(blocks)")
            return
        }
        #expect(orphanText == "stray error" && orphanErr)
        #expect(calls.count == 1)
        #expect(calls[0].kind == .search && calls[0].status == .completed && calls[0].resultText == "SubagentsView.swift:130")
    }

    @Test func claudeSubagentStepsCarryStructuredToolCalls() throws {
        var tracker = ClaudeSubagentTracker()
        let start = Date(timeIntervalSince1970: 1000)
        for json in [
            #"{"type":"system","subtype":"task_started","task_id":"a1","tool_use_id":"call-a","description":"Inspect","subagent_type":"Explore","is_backgrounded":true,"task_type":"local_agent","prompt":"Check files"}"#,
            #"{"type":"assistant","parent_tool_use_id":"call-a","message":{"id":"m1","content":[{"type":"tool_use","id":"read-1","name":"Read","input":{"file_path":"/repo/Sources/App.swift","offset":10}}]}}"#,
            #"{"type":"user","parent_tool_use_id":"call-a","message":{"content":[{"type":"tool_result","tool_use_id":"read-1","content":"import SwiftUI"}]}}"#,
        ] {
            let value = try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))
            _ = tracker.observe(value, now: start)
        }
        let step = try #require(tracker.agents.first?.steps.first)
        #expect(step.toolCall?.kind == .read)
        #expect(step.toolCall?.status == .completed)
        #expect(step.toolCall?.locations.first?.path == "/repo/Sources/App.swift")
        #expect(step.toolCall?.locations.first?.line == 10)
    }

    @Test func antigravityReaderTailsChildSubagentTranscriptIntoSteps() throws {
        let brain = FileManager.default.temporaryDirectory.appendingPathComponent("ag-child-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: brain) }
        let parentLogs = brain.appendingPathComponent("parent-1/.system_generated/logs", isDirectory: true)
        let childLogs = brain.appendingPathComponent("child-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: parentLogs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: childLogs, withIntermediateDirectories: true)

        let parentFile = parentLogs.appendingPathComponent("transcript.jsonl")
        let childFile = childLogs.appendingPathComponent("transcript.jsonl")
        let parentLines = [
            #"{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","tool_calls":[{"name":"invoke_subagent","args":{"Role":"\"Researcher\"","TypeName":"\"research\"","Prompt":"\"Inspect UI\""}}]}"#,
            #"{"step_index":2,"type":"GENERIC","content":"Created the following subagent:\n{\"conversationId\":\"child-1\"}"}"#,
            #"{"step_index":3,"type":"SYSTEM_MESSAGE","content":"[Message] timestamp=2026-12-11T15:00:02Z sender=child-1 priority=HIGH content=## Overview\n\n- First bullet\n- Second bullet"}"#,
        ].joined(separator: "\n") + "\n"
        let childLines = [
            #"{"step_index":1,"type":"PLANNER_RESPONSE","model":"gemini-4-neon","input_tokens":500,"cache_read_tokens":200,"output_tokens":100,"response":"Checking SubagentsView.","tool_calls":[{"name":"read_file","args":{"Path":"\"/repo/Sources/SubagentsView.swift\""}}]}"#,
            #"{"step_index":2,"type":"GENERIC","content":"Created At: 2026-12-11T15:00:00+01:00\nCompleted At: 2026-12-11T15:00:01+01:00\nShowing lines 1-20\nstruct SubagentsPanel {}"}"#,
        ].joined(separator: "\n") + "\n"
        try parentLines.write(to: parentFile, atomically: true, encoding: .utf8)
        try childLines.write(to: childFile, atomically: true, encoding: .utf8)

        var reader = AntigravityTranscriptReader(url: parentFile, startAtEnd: false)
        _ = reader.poll(turnID: "turn-1")

        #expect(reader.subagents.count == 1)
        let sub = try #require(reader.subagents.first)
        #expect(sub.id == "child-1")
        #expect(sub.toolUses == 1)
        #expect(sub.tokens == 800)
        #expect(sub.steps.count == 3)
        #expect(sub.steps[0].kind == .text && sub.steps[0].text == "Checking SubagentsView.")
        #expect(sub.steps[1].kind == .tool && sub.steps[1].toolCall?.kind == .read && sub.steps[1].toolCall?.status == .completed)
        #expect(sub.steps[2].kind == .result && sub.steps[2].text.contains("struct SubagentsPanel"))
        #expect(sub.report == "## Overview\n\n- First bullet\n- Second bullet")
        #expect(AntigravityTranscriptReader.subagentTranscriptURL(sessionTranscript: parentFile, subagentID: "../escape") == nil)
    }

    @Test func acpTurnAndClaudeThinkingAppendInLinearTime() {
        let start = Date(timeIntervalSince1970: 1_000)
        var thinking = ClaudeThinkingCapture(turn: "turn-1")
        thinking.start(message: "msg-1", index: 0, at: start)
        for i in 0..<2_000 {
            _ = thinking.delta("chunk-\(i) ", index: 0, at: start)
        }
        let stopped = thinking.stop(index: 0, at: start.addingTimeInterval(1))
        #expect(stopped?.text.hasPrefix("chunk-0 chunk-1 ") == true)
        #expect(stopped?.text.hasSuffix("chunk-1999 ") == true)

        var turn = ACPTurn(id: "turn-1", cwd: "/tmp", prompt: ACPTurn.userItem(turn: "turn-1", text: "hi"), attended: true, startedAt: start)
        for i in 0..<2_000 {
            _ = turn.apply("agent_thought_chunk", .object(["content": .object(["type": .string("text"), "text": .string("t\(i) ")])]), at: start)
        }
        for i in 0..<2_000 {
            _ = turn.apply("agent_message_chunk", .object(["content": .object(["type": .string("text"), "text": .string("m\(i) ")])]), at: start)
        }
        _ = turn.close(at: start.addingTimeInterval(1))
        let thought = turn.items.first { $0.kind == ActivityDetail.thinkingKind }
        let assistant = turn.items.first { $0.kind == "assistant" }
        #expect(thought?.text.hasPrefix("t0 t1 ") == true && thought?.text.hasSuffix("t1999 ") == true)
        #expect(assistant?.text.hasPrefix("m0 m1 ") == true && assistant?.text.hasSuffix("m1999 ") == true)
    }
}
