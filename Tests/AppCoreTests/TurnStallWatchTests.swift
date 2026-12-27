import Foundation
import Testing
import AgentContract
@testable import ACPAdapter
@testable import AppCore

struct TurnStallWatchTests {
    let start = Date(timeIntervalSince1970: 100_000)

    private func turn() -> TurnActivityTracker { TurnActivityTracker(turnID: "t", startedAt: start) }
    private func call(_ title: String, _ kind: AgentToolCall.Kind, _ status: AgentToolCall.Status = .inProgress, bytes: Int? = nil) -> TranscriptItem {
        var item = TranscriptItem(id: "c", kind: "activity", text: title)
        item.toolCall = AgentToolCall(id: "c", kind: kind, status: status, title: title)
        item.toolCall?.inputBytes = bytes
        return item
    }
    private func stall(_ turn: TurnActivityTracker, after seconds: TimeInterval, awakeSince: Date? = nil, otherWork: Bool = false) -> TurnStallState? {
        TurnStallWatch.evaluate(turn, now: start.addingTimeInterval(seconds), awakeSince: awakeSince, hasOtherWork: otherWork)
    }

    @Test func silentTurnIsStuckAfterItsLimit() {
        #expect(stall(turn(), after: 179) == nil)
        #expect(stall(turn(), after: 180)?.reason == .silentThinking)
        #expect(stall(turn(), after: 9_000, otherWork: true) == nil)
        // After the Mac slept the silence counts from the wake-up.
        #expect(stall(turn(), after: 9_000, awakeSince: start.addingTimeInterval(8_900)) == nil)
        #expect(stall(turn(), after: 9_080, awakeSince: start.addingTimeInterval(8_900))?.since == start)
    }

    @Test func workBesideTheTurnDefersSilenceWithoutBeingAnEvent() {
        var turn = turn()
        #expect(turn.lastEventAt == start)
        turn.deferSilence(at: start.addingTimeInterval(100))
        #expect(turn.lastActivityAt == start.addingTimeInterval(100) && turn.lastEventAt == start)
        #expect(stall(turn, after: 279) == nil && stall(turn, after: 280) != nil)
        turn.observeDelta(at: start.addingTimeInterval(150))
        #expect(turn.lastActivityAt == start.addingTimeInterval(150) && turn.lastEventAt == start.addingTimeInterval(150))
        turn.touch(at: start.addingTimeInterval(120))
        #expect(turn.lastActivityAt == start.addingTimeInterval(150) && turn.lastEventAt == start.addingTimeInterval(150))
    }

    @Test func silenceAfterAToolNamesTheTool() {
        var turn = turn()
        turn.observe(call("Read a.swift", .read), at: start)
        turn.observe(TranscriptItem(id: ActivityDetail.resultID(of: "c"), kind: "activity", text: "ok"), at: start.addingTimeInterval(5))
        #expect(stall(turn, after: 184) == nil)
        let found = stall(turn, after: 185)
        #expect(found?.reason == .silentAfterTool && found?.toolName == "Read a.swift")
        turn.observeDelta(at: start.addingTimeInterval(200))
        #expect(stall(turn, after: 380)?.reason == .silentThinking)
    }

    @Test func onlyShortToolCallsCanBeStuck() {
        var read = turn()
        read.observe(call("Read a.swift", .read), at: start)
        #expect(stall(read, after: 599) == nil)
        #expect(stall(read, after: 600)?.reason == .silentToolCall)
        for (title, kind) in [("swift build", AgentToolCall.Kind.execute), ("switchboard · run_coding_worker", .other), ("Review the diff", .think),
                              ("verify-project", .other), ("mcp__xcode__test", .other)] {
            var long = turn()
            long.observe(call(title, kind), at: start)
            #expect(stall(long, after: 50_000) == nil, "\(title)")
            // Its arguments arriving slowly is not a stall either: some agents run a call without leaving `pending`.
            long.observe(call(title, kind, .pending, bytes: 5_000), at: start)
            #expect(stall(long, after: 50_000) == nil, "\(title)")
        }
        var asks = turn()
        asks.observe(call("Write a", .edit, .awaitingApproval), at: start)
        #expect(stall(asks, after: 50_000) == nil)
        #expect(!TurnStallWatch.isExemptLongRunningTool(AgentToolCall(id: "x", kind: .other, status: .pending, title: "latest_news")))
    }

    @Test func aStepIsMeasuredFromCumulativeReports() {
        func counters(_ output: Int, input: Int = 500_000) -> TokenCounters { .init(input: input, cached: 0, output: output) }
        var long = turn()
        // Codex and Claude: a long session's cumulative output is far above the limit; its steps are not.
        long.observeUsage(previous: nil, total: counters(900_000), snapshot: .init(last: 90_000, output: 900_000), at: start)
        long.observeUsage(previous: counters(900_000), total: counters(901_000), snapshot: .init(last: 90_000, output: 901_000), at: start)
        #expect(long.latestStepOutputTokens == 1_000)
        #expect(stall(long, after: 1) == nil)
        long.observeUsage(previous: counters(901_000), total: counters(966_535), snapshot: .init(last: 90_000, output: 966_535), at: start)
        #expect(stall(long, after: 1) == nil)
        long.observeUsage(previous: counters(966_535), total: counters(1_032_071), snapshot: .init(last: 90_000, output: 1_032_071), at: start)
        // A later small step does not hide it.
        long.observeUsage(previous: counters(1_032_071), total: counters(1_032_081), snapshot: .init(last: 90_000, output: 1_032_081), at: start)
        let found = stall(long, after: 1)
        #expect(found?.reason == .runawayOutput && found?.outputTokens == 65_536)
        #expect(found.map(TurnStallWatch.shouldAutoStop) == true)
        // Antigravity reports the step's own output, also in its first report.
        var first = turn(), later = turn()
        first.observeUsage(previous: nil, total: counters(70_000, input: 30_000), snapshot: .init(last: 30_000, output: 70_000), at: start)
        later.observeUsage(previous: counters(1, input: 1), total: counters(80_000), snapshot: .init(last: 30_000, output: 40), at: start)
        #expect(first.latestStepOutputTokens == 70_000 && later.latestStepOutputTokens == 40)
    }

    @Test func theWatchdogRunsAfterTwelveSilentMinutes() {
        func runs(_ turn: TurnActivityTracker, after seconds: TimeInterval, awakeSince: Date? = nil, otherWork: Bool = false) -> Bool {
            TurnStallWatch.shouldRunWatchdog(turn, now: start.addingTimeInterval(seconds), awakeSince: awakeSince, hasOtherWork: otherWork)
        }
        #expect(!runs(turn(), after: 719) && runs(turn(), after: 720))
        #expect(!runs(turn(), after: 9_000, otherWork: true))
        let awake = start.addingTimeInterval(8_900)
        #expect(!runs(turn(), after: 9_619, awakeSince: awake) && runs(turn(), after: 9_620, awakeSince: awake))
        var asks = turn(), shell = turn()
        asks.observe(call("Write a", .edit, .awaitingApproval), at: start)
        #expect(!runs(asks, after: 9_000))
        // A long command is checked too: its process may be gone.
        shell.observe(call("swift build", .execute), at: start)
        #expect(runs(shell, after: 720))
    }

    @Test(.tags(.critical)) func theWatchdogEndsOnlyATurnWhoseProcessIsGone() {
        func action(_ turn: TurnActivityTracker, _ state: AgentTurnWatchdogProbe.ProcessState, reply: String? = nil, fallback: String? = nil) -> TurnWatchdogAction {
            TurnStallWatch.watchdogAction(turn: turn, probe: .init(processState: state, finalAssistantReply: reply), fallbackAssistantReply: fallback)
        }
        var shell = turn()
        shell.observe(call("swift build", .execute), at: start)
        #expect(action(turn(), .gone, reply: " Done\n", fallback: "Other") == .reconcileCompleted(reply: "Done"))
        #expect(action(turn(), .gone, reply: " \n", fallback: "Stored") == .reconcileCompleted(reply: "Stored"))
        #expect(action(turn(), .gone) == .failAndAlert && action(shell, .gone, fallback: " ") == .failAndAlert)
        for state in [AgentTurnWatchdogProbe.ProcessState.alive, .unknown] {
            #expect(action(shell, state) == .wait)
            #expect(action(turn(), state, reply: "Done", fallback: "Done") == .alertStalled)
        }
    }

    @Test func onlyTheTextThatEndsATurnIsItsFinalReply() {
        let note = TranscriptItem(id: "a", kind: "assistant", text: "Reading the file"), reply = TranscriptItem(id: "b", kind: "assistant", text: "Done")
        let read = call("Read a.swift", .read, .completed)
        #expect(AgentTurnWatchdogProbe.finalReply(in: [note, read, reply]) == "Done")
        #expect(AgentTurnWatchdogProbe.finalReply(in: [note, read]) == nil)
        #expect(AgentTurnWatchdogProbe.finalReply(in: [reply, TranscriptItem(id: "u", kind: "user", text: "More")]) == nil)
        #expect(AgentTurnWatchdogProbe.finalReply(in: [TranscriptItem(id: "c", kind: "assistant", text: "Checking", phase: "commentary")]) == nil)
    }

    @Test func theNativeTranscriptGivesOnlyTheCurrentFinalReply() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("watchdog-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let input = #"{"type":"USER_INPUT","created_at":"2026-12-10T11:00:00Z","content":"Go"}"#
        let tool = #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-10T11:00:01Z","content":"Reading","tool_calls":[{"name":"view_file","args":{}}]}"#
        let final = #"{"type":"PLANNER_RESPONSE","created_at":"2026-12-10T11:00:05Z","content":"All done."}"#
        func reply(_ lines: [String], since: Date? = nil, maxBytes: UInt64 = 262_144) throws -> String? {
            try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
            return AntigravityTranscriptReader.finalAssistantReply(at: url, since: since, maxBytes: maxBytes)
        }
        #expect(try reply([input, tool, final]) == "All done.")
        #expect(try reply([input, tool]) == nil)
        #expect(try reply([input, final, tool]) == nil)
        #expect(try reply([input, final, input]) == nil)
        // The tail starts inside an earlier line.
        #expect(try reply([input, tool, final], maxBytes: UInt64(final.utf8.count + 10)) == "All done.")
        // An earlier turn's reply is not this turn's.
        let written = try Date("2026-12-10T11:00:05Z", strategy: .iso8601)
        #expect(try reply([input, final], since: written.addingTimeInterval(0.5)) == "All done.")
        #expect(try reply([input, final], since: written.addingTimeInterval(60)) == nil)
    }

    @Test func silenceNeverStopsATurnByItself() {
        for reason in [TurnStallReason.silentThinking, .silentAfterTool, .silentToolCall, .toolArgumentGeneration] {
            #expect(!TurnStallWatch.shouldAutoStop(.init(turnID: "t", reason: reason, since: start, toolName: nil, argumentBytes: nil, outputTokens: nil)))
        }
    }

    /// Feeds a fake ACP argument stream through the adapter into the tracker.
    private func stream(chunks: Int, size: Int, field: String, tracker: inout TurnActivityTracker) throws -> (turn: ACPTurn, statuses: [String], emitted: Int) {
        var acp = ACPTurn(id: "t", cwd: "/tmp", prompt: ACPTurn.userItem(turn: "t", text: "go"), attended: true, startedAt: start)
        var statuses: [String] = [], emitted = 0, whole = ""
        var updates: [JSONValue] = [.object(["toolCallId": .string("w"), "title": .string("Write big.json"), "kind": .string("edit"),
                                             "status": .string("pending"), "rawInput": .object([:])])]
        for index in 0..<chunks {
            let text = (index == 0 ? #"{"content":""# : "") + String(repeating: "x", count: size) + (index == chunks - 1 ? #""}"# : "")
            whole += text
            updates.append(.object(["toolCallId": .string("w"), field: .string(field == "rawInput" ? whole : text)]))
        }
        for (index, update) in updates.enumerated() {
            let now = start.addingTimeInterval(Double(index) * 0.1)
            let payloads = acp.apply(index == 0 ? "tool_call" : "tool_call_update", update, at: now)
            for payload in try #require(payloads) {
                if case .item(let item) = payload { tracker.observe(item, at: now); emitted += 1 }
                if case .status(_, let text?) = payload { statuses.append(text) }
            }
        }
        return (acp, statuses, emitted)
    }

    @Test(arguments: ["rawInput", "rawInputDelta", "inputDelta", "argumentsDelta"])
    func largeToolArgumentsAreVisibleWhileTheyStream(field: String) throws {
        var tracker = turn()
        let (streamed, statuses, emitted) = try stream(chunks: 80, size: 1_024, field: field, tracker: &tracker)
        var acp = streamed
        let argument = try #require(tracker.activeToolArgument)
        #expect(try #require(argument.bytes) > 65_536 && argument.toolName == "Write big.json")
        #expect(statuses.last?.contains("Write big.json") == true && statuses.last?.contains("7") == true)
        #expect(emitted < 40) // Chunks within 0.25 s share one item.
        #expect(stall(tracker, after: 10) == nil)
        let found = stall(tracker, after: 8 + 121)
        #expect(found?.reason == .toolArgumentGeneration && found.map(TurnStallWatch.shouldAutoStop) == false)

        // Once the call runs, its input is whole and no longer counts as generation.
        let running = acp.apply("tool_call_update", .object(["toolCallId": .string("w"), "status": .string("in_progress")]), at: start.addingTimeInterval(9))
        for case .item(let item) in try #require(running) {
            #expect(item.toolCall?.inputBytes == nil)
            tracker.observe(item, at: start.addingTimeInterval(9))
        }
        #expect(tracker.activeToolArgument == nil && tracker.largestPendingArgBytes == 0)
        if field != "rawInput" { #expect(acp.tool("w")?.rawInput?["content"].string?.count == 80 * 1_024) }
    }

    @Test func aRunawayArgumentStreamIsStoppedButAWholeLargeInputIsNot() throws {
        var tracker = turn()
        _ = try stream(chunks: 140, size: 1_024, field: "rawInputDelta", tracker: &tracker)
        let found = try #require(stall(tracker, after: 15))
        #expect(found.reason == .runawayOutput && TurnStallWatch.shouldAutoStop(found) && found.toolName == "Write big.json")
        var whole = turn()
        whole.observe(call("Write big.json", .edit, .pending, bytes: 200_000), at: start)
        #expect(stall(whole, after: 15) == nil)
    }

    @Test func toolArgumentSizeIsNotStored() throws {
        let item = try #require(call("Write", .edit, .pending, bytes: 5_000).toolCall)
        let stored = try JSONEncoder().encode(item)
        #expect(!String(decoding: stored, as: UTF8.self).contains("inputBytes"))
        #expect(try JSONDecoder().decode(AgentToolCall.self, from: stored).inputBytes == nil)
    }

    @Test func turnStallTextsExistInBothLanguages() {
        func state(_ reason: TurnStallReason, bytes: Int? = nil, tokens: Int? = nil) -> TurnStallState {
            .init(turnID: "t", reason: reason, since: start, toolName: "Write a", argumentBytes: bytes, outputTokens: tokens)
        }
        let now = start.addingTimeInterval(185)
        func ru(_ state: TurnStallState) -> String { state.headline(now: now, language: .russian) }
        func en(_ state: TurnStallState) -> String { state.headline(now: now, language: .english) }
        #expect(ru(state(.silentThinking)).hasPrefix("Нет активности с ") && ru(state(.silentThinking)).hasSuffix("(3 мин 5 с): модель не отвечает"))
        #expect(en(state(.silentThinking)).hasPrefix("No activity since ") && en(state(.silentThinking)).hasSuffix("(3m 5s): the model is not responding"))
        #expect(ru(state(.silentAfterTool)).hasSuffix("модель не ответила после «Write a»") && en(state(.silentAfterTool)).hasSuffix("has not replied after “Write a”"))
        #expect(ru(state(.silentToolCall)).hasSuffix("вызов «Write a» не вернул результат") && en(state(.silentToolCall)).hasSuffix("the call “Write a” has not returned a result"))
        #expect(ru(state(.toolArgumentGeneration, bytes: 49_152)).hasSuffix("перестали поступать (48 КБ)")
                && en(state(.toolArgumentGeneration, bytes: 49_152)).hasSuffix("stopped arriving (48 KB)"))
        #expect(ru(state(.runawayOutput, bytes: 131_072)).hasSuffix("128 КБ аргументов для «Write a»") && en(state(.runawayOutput, tokens: 70_000)).hasSuffix("70000 tokens in one step"))
        #expect(state(.runawayOutput, tokens: 70_000).autoStopNotice(language: .russian).contains("Лимит: 65536 токенов за один шаг. Запрос не повторён."))
        #expect(state(.runawayOutput, bytes: 140_000).autoStopNotice(language: .english).contains("Limit: 128 KB of arguments in one call. The request was not repeated."))
        let argument = ToolArgumentProgress(callID: "c", toolName: "Write a", bytes: 5_120, startedAt: start)
        #expect(argument.formattedLabel(now: now, language: .russian) == "Готовит аргументы: Write a · 5 КБ · 3 мин 5 с")
        #expect(argument.formattedLabel(now: now, language: .english) == "Preparing arguments: Write a · 5 KB · 3m 5s")
        #expect(ToolArgumentProgress(callID: "c", toolName: "Write a", bytes: nil, startedAt: start).formattedLabel(now: now, language: .english) == "Preparing arguments: Write a · 3m 5s")
    }
}
