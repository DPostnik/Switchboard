import AgentContract
import Foundation
import Testing
@testable import ACPAdapter
@testable import AppCore
@testable import ClaudeAdapter
@testable import CodexAdapter

private func frame(_ json: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8)) }

struct BackgroundTaskWatchTests {
    private let now = Date(timeIntervalSince1970: 100_000)
    private func task(_ id: String, started: TimeInterval, quiet: TimeInterval, telemetry: Bool, status: AgentSubagent.Status = .running) -> AgentBackgroundTask {
        AgentBackgroundTask(id: id, kind: .shell, title: id, status: status, startedAt: now.addingTimeInterval(-started),
                            lastActivityAt: now.addingTimeInterval(-quiet), hasProgressTelemetry: telemetry)
    }

    @Test func onlyTasksWithProgressReportsCanStall() {
        let tasks = [task("working", started: 9000, quiet: 1199, telemetry: true), task("hung", started: 9000, quiet: 1200, telemetry: true),
                     task("done", started: 9000, quiet: 9000, telemetry: true, status: .completed),
                     // Codex: silence proves nothing, so there is no stall and only a note after an hour.
                     task("codex", started: 3599, quiet: 3599, telemetry: false), task("codex-long", started: 3600, quiet: 3600, telemetry: false)]
        let found = BackgroundTaskWatch.findings(tasks, now: now)
        #expect(found.map(\.taskID) == ["hung", "codex-long"])
        #expect(found.map(\.level) == [.stalled, .longRunning])
        #expect(BackgroundTaskWatch.findings(tasks, now: now, telemetryQuietLimit: 60).map(\.taskID) == ["working", "hung", "codex-long"])
        // One stall keeps its key while it lasts; new activity makes a new one.
        #expect(BackgroundTaskWatch.findings([tasks[1]], now: now.addingTimeInterval(600))[0].key == found[0].key)
        #expect(BackgroundTaskWatch.findings([task("hung", started: 9000, quiet: 1300, telemetry: true)], now: now)[0].key != found[0].key)
    }

    @Test func sleepDoesNotCountAsSilence() {
        let hung = [task("hung", started: 90_000, quiet: 80_000, telemetry: true)]
        #expect(BackgroundTaskWatch.findings(hung, now: now, awakeSince: now.addingTimeInterval(-1199)).isEmpty)
        #expect(BackgroundTaskWatch.findings(hung, now: now, awakeSince: now.addingTimeInterval(-1200)).count == 1)
    }

    /// task-231: the command hung while the session's own transcript stayed unchanged, so nothing ever looked at its log.
    @Test func anAntigravityTaskIsFollowedByItsLogWhileTheTranscriptIsQuiet() throws {
        let brain = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: brain) }
        let system = brain.appendingPathComponent("sess/.system_generated")
        for folder in ["logs", "tasks"] {
            try FileManager.default.createDirectory(at: system.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        let transcript = system.appendingPathComponent("logs/transcript.jsonl"), log = system.appendingPathComponent("tasks/task-231.log")
        try Data((#"{"step_index":1,"type":"GENERIC","content":"Tool is running as a background task with task id: sess/task-231\n"}"# + "\n").utf8).write(to: transcript)
        var reader = AntigravityTranscriptReader(url: transcript, startAtEnd: false)
        // `#expect` cannot call a mutating method itself.
        func poll(at date: Date) -> AntigravityTranscriptReader.PollResult { reader.poll(turnID: "", at: date) }
        func updates(_ result: AntigravityTranscriptReader.PollResult) -> [AgentBackgroundTask]? {
            result.payloads.compactMap { if case .backgroundTasks(let tasks) = $0 { tasks } else { nil } }.last
        }
        // Without a log nothing shows progress yet.
        let first = try #require(updates(poll(at: now))?.first)
        #expect(first.id == "sess/task-231" && !first.hasProgressTelemetry && first.lastActivityAt == now)

        var output = Data("compiling\n".utf8), last = now
        for step in 1...5 {
            output += Data("line \(step)\n".utf8)
            try output.write(to: log)
            last = now.addingTimeInterval(Double(step) * 900)
            let task = try #require(updates(poll(at: last))?.first)
            #expect(task.hasProgressTelemetry && task.lastActivityAt == last)
            #expect(BackgroundTaskWatch.findings([task], now: last.addingTimeInterval(1100)).isEmpty)
        }
        #expect(reader.taskLogOffsets == ["sess/task-231": UInt64(output.count)])
        // A burst does not republish the list on every poll, and its bytes still count later.
        output += Data("burst\n".utf8); try output.write(to: log)
        #expect(poll(at: last.addingTimeInterval(1)).payloads.isEmpty)
        last = last.addingTimeInterval(40)
        #expect(updates(poll(at: last))?.first?.lastActivityAt == last)
        // Then it hangs.
        #expect(poll(at: last.addingTimeInterval(1500)).payloads.isEmpty)
        #expect(BackgroundTaskWatch.findings(reader.backgroundTasks, now: last.addingTimeInterval(1500)).map(\.level) == [.stalled])
    }

    @Test func claudeTaskEventsAreProgress() throws {
        var tracker = ClaudeBackgroundTaskTracker()
        // `#expect` cannot call a mutating method itself.
        func observe(_ value: JSONValue, now: Date) -> Bool { tracker.observe(value, now: now) }
        #expect(observe(try frame(#"{"type":"system","subtype":"background_tasks_changed","tasks":[{"task_id":"b1","task_type":"local_bash","description":"Build"}]}"#), now: now))
        #expect(!tracker.tasks[0].hasProgressTelemetry)
        #expect(observe(try frame(#"{"type":"system","subtype":"task_started","task_id":"b1","task_type":"local_bash","description":"Build"}"#), now: now))
        #expect(tracker.tasks[0].hasProgressTelemetry)
        let progress = try frame(#"{"type":"system","subtype":"task_progress","task_id":"b1","description":"Compiling"}"#)
        #expect(observe(progress, now: now.addingTimeInterval(100)))
        #expect(tracker.tasks[0].lastActivityAt == now.addingTimeInterval(100))
        // The same text again is still a sign of life, at most every 30 seconds.
        #expect(!observe(progress, now: now.addingTimeInterval(110)))
        #expect(observe(progress, now: now.addingTimeInterval(140)))
        #expect(tracker.tasks[0].lastActivityAt == now.addingTimeInterval(140))
        #expect(observe(try frame(#"{"type":"system","subtype":"task_notification","task_id":"b1","status":"completed"}"#), now: now.addingTimeInterval(200)))
        #expect(tracker.tasks[0].lastActivityAt == now.addingTimeInterval(200) && tracker.tasks[0].status == .completed)
        // A finished task keeps its last activity time.
        _ = observe(progress, now: now.addingTimeInterval(900))
        #expect(tracker.tasks[0].lastActivityAt == now.addingTimeInterval(200))
    }

    @Test func codexTerminalsKeepTheirTimesAcrossPolls() throws {
        let raw = try frame(#"{"itemId":"i","processId":"7","command":"npm run dev"}"#)
        let first = try #require(CodexBackgroundTerminal(raw, previous: [], now: now))
        let later = try #require(CodexBackgroundTerminal(raw, previous: [first], now: now.addingTimeInterval(1800)))
        #expect(later == first && !later.task.hasProgressTelemetry && later.task.lastActivityAt == now)
        #expect(BackgroundTaskWatch.findings([later.task], now: now.addingTimeInterval(1800)).isEmpty)
    }
}
