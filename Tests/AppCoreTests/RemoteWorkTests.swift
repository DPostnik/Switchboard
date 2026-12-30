import Foundation
import Testing
import AgentContract
@testable import AppCore

@Test func remoteWorkCompactionAppliesRetentionOrderingAndLimits() {
    let formatter = ISO8601DateFormatter()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let agents: [AgentSubagent] = [
        AgentSubagent(id: "old-done", title: "Expired", type: nil, prompt: "", background: false, depth: 1, status: .completed,
                      startedAt: now.addingTimeInterval(-3600), endedAt: now.addingTimeInterval(-RemoteSubagent.finishedRetention - 60)),
        AgentSubagent(id: "recent-done", title: "Recent done", type: "research", prompt: "", background: false, depth: 1, status: .completed,
                      startedAt: now.addingTimeInterval(-600), endedAt: now.addingTimeInterval(-120)),
        AgentSubagent(id: "run-late", title: String(repeating: "a", count: 200), type: String(repeating: "t", count: 80), prompt: "", background: true, depth: 1, status: .running,
                      activity: String(repeating: "x", count: 200), startedAt: now.addingTimeInterval(-30), toolUses: 3, tokens: 1200,
                      pendingTools: (0..<6).map { .init(id: "p\($0)", name: "tool_\($0)") }),
        AgentSubagent(id: "run-early", title: "Running first", type: nil, prompt: "", background: false, depth: 1, status: .running,
                      startedAt: now.addingTimeInterval(-90)),
    ]

    let compact = RemoteSubagent.compact(agents, stalled: ["run-early"], now: now, formatDate: formatter.string(from:))
    #expect(compact.map(\.id) == ["run-early", "run-late", "recent-done"])
    #expect(compact[0].stalled == true)
    #expect(compact[1].title.count == RemoteSubagent.titleLimit)
    #expect(compact[1].type?.count == RemoteSubagent.typeLimit)
    #expect(compact[1].activity?.count == RemoteSubagent.activityLimit)
    #expect(compact[1].pendingTools?.count == RemoteSubagent.pendingToolLimit)
    #expect(compact[1].background == true)

    var progressed = compact[1]
    progressed.activity = "Reading another file"
    progressed.toolUses = 9
    progressed.tokens = 5000
    progressed.pendingTools = ["Read"]
    #expect(compact[1].sameLifecycle(as: progressed))

    var finished = progressed
    finished.status = "completed"
    finished.endedAt = formatter.string(from: now)
    #expect(!compact[1].sameLifecycle(as: finished))
}

@Test func remoteBackgroundTaskCompactionAppliesRetentionAndLifecycleComparison() {
    let formatter = ISO8601DateFormatter()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let tasks: [AgentBackgroundTask] = [
        AgentBackgroundTask(id: "expired", kind: .shell, title: "Old build", command: "swift build", status: .completed,
                            startedAt: now.addingTimeInterval(-4000), endedAt: now.addingTimeInterval(-RemoteBackgroundTask.finishedRetention - 10)),
        AgentBackgroundTask(id: "running", kind: .shell, title: "Tests", command: String(repeating: "c", count: 300), status: .running,
                            activity: "Running 12/40", startedAt: now.addingTimeInterval(-45)),
        AgentBackgroundTask(id: "done", kind: .monitor, title: "Watcher", status: .failed,
                            startedAt: now.addingTimeInterval(-300), endedAt: now.addingTimeInterval(-60)),
    ]

    let compact = RemoteBackgroundTask.compact(tasks, stalled: ["running"], now: now, formatDate: formatter.string(from:))
    #expect(compact.map(\.id) == ["running", "done"])
    #expect(compact[0].stalled == true)
    #expect(compact[0].command?.count == RemoteBackgroundTask.commandLimit)
    #expect(compact[0].hasOutput == true)

    var progressed = compact[0]
    progressed.activity = "Running 25/40"
    #expect(compact[0].sameLifecycle(as: progressed))

    var unstalled = progressed
    unstalled.stalled = nil
    #expect(!compact[0].sameLifecycle(as: unstalled))
}

@Test func remoteWorkDetailEnforcesByteLimitForLargeSubagentAndTaskOutput() {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let steps = (0..<80).map { index in
        AgentSubagent.Step(id: "s\(index)", kind: .text, text: String(repeating: "Step \(index) output text. ", count: 40))
    }
    let hugeAgent = AgentSubagent(
        id: "sub-big",
        title: "Large sub-agent",
        type: "general-purpose",
        prompt: String(repeating: "Prompt line.\n", count: 500),
        background: false,
        depth: 1,
        status: .completed,
        startedAt: now.addingTimeInterval(-120),
        endedAt: now,
        report: String(repeating: "Report line.\n", count: 1000),
        steps: steps,
        droppedSteps: 5
    )

    let subDetail = RemoteWorkDetail.forSubagent(hugeAgent)
    let subEncoded = subDetail.encodedJSON()
    #expect(subEncoded.utf8.count <= RemoteWorkDetail.maxEncodedBytes)
    #expect(subDetail.truncated == true)
    #expect((subDetail.droppedSteps ?? 0) >= 5)

    let hugeTask = AgentBackgroundTask(
        id: "task-big",
        kind: .shell,
        title: "Long log",
        command: String(repeating: "echo hi && ", count: 400),
        status: .running,
        startedAt: now.addingTimeInterval(-60)
    )
    let output = AgentTaskOutput(text: String(repeating: "log line 0123456789\n", count: 2500), totalBytes: 50_000, truncated: false)
    let taskDetail = RemoteWorkDetail.forBackgroundTask(hugeTask, output: output, outputError: nil)
    let taskEncoded = taskDetail.encodedJSON()
    #expect(taskEncoded.utf8.count <= RemoteWorkDetail.maxEncodedBytes)
    #expect(taskDetail.outputTruncated == true)
    #expect(taskDetail.truncated == true)
}

@Test func remoteSkillsListFitsOneLivePacket() throws {
    func skills(_ count: Int, name: String = "skill", description: String) -> [SkillInfo] {
        (0..<count).map { SkillInfo(name: "\(name)-\($0)", description: description, path: "/private/\($0)", origin: .project) }
    }
    let small = RemoteSkillsList(skills(2, description: String(repeating: "d", count: 500)), syntax: .slash)
    #expect(small.truncated == nil)
    #expect(small.skills[0].name == "project:skill-0" && small.skills[0].invocation == "/project:skill-0 " && small.skills[0].origin == "project")
    #expect(small.skills[0].description.count == RemoteSkillItem.descriptionLimit)
    #expect(!small.encodedJSON().contains("/private/"))
    #expect(RemoteSkillsList(skills(1, description: ""), syntax: .dollar).skills[0].invocation == "$skill-0 ")

    let many = RemoteSkillsList(skills(130, description: "short"), syntax: .slash)
    #expect(many.skills.count == RemoteSkillsList.maxSkills && many.truncated == true)

    let heavy = RemoteSkillsList(skills(100, description: String(repeating: "\u{1}", count: 160)), syntax: .slash).encodedJSON()
    #expect(heavy.utf8.count <= RemoteSkillsList.maxEncodedBytes)
    let decoded = try JSONDecoder().decode(RemoteSkillsList.self, from: Data(heavy.utf8))
    #expect(decoded.truncated == true && !decoded.skills.isEmpty && decoded.skills.count < 100)
}
