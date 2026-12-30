import Foundation
import Testing
import AgentContract
import TestSupport
@testable import AppCore

@Suite struct RemoteTurnHistoryTests {
    private let secret = "sk-" + String(repeating: "aB3", count: 14)

    private func item(_ id: String, _ kind: String, _ text: String, _ change: (inout TranscriptItem) -> Void = { _ in }) -> TranscriptItem {
        var item = TranscriptItem(id: id, kind: kind, text: text)
        change(&item)
        return item
    }
    private func decode<Value: Decodable>(_ type: Value.Type, _ json: String) throws -> Value {
        #expect(json.utf8.count <= 32_768)
        return try JSONDecoder().decode(type, from: Data(json.utf8))
    }
    private func detail(_ items: [TranscriptItem], _ turn: String, _ section: RemoteTurnDetail.Section, step: String? = nil, offset: Int = 0) throws -> RemoteTurnDetail {
        try decode(RemoteTurnDetail.self, RemoteTurnHistory.detail(items, turn: turn, section: section, step: step, offset: offset).encodedJSON())
    }
    /// Follows `nextOffset` to the end.
    private func pages(_ items: [TranscriptItem], _ turn: String, _ section: RemoteTurnDetail.Section, step: String? = nil) throws -> [RemoteTurnDetail] {
        var result = [try detail(items, turn, section, step: step)]
        while let next = result.last?.nextOffset, result.count < 200 {
            try #require(next > result.last?.offset ?? 0)
            result.append(try detail(items, turn, section, step: step, offset: next))
        }
        return result
    }

    @Test func claudeTurnFoldsCallsAndServesEverySection() throws {
        let edit = AgentToolCall(id: "edit", kind: .edit, status: .completed, title: "Edit App.swift",
                                 locations: [.init(path: "/Users/me/work/app/Sources/App.swift", line: 7)],
                                 content: [.diff(.init(path: "/Users/me/work/app/Sources/App.swift", oldText: "OLD_SIDE", newText: "NEW_SIDE")), .text("Saved")])
        let plan = AgentPlan(entries: [.init(content: "Build", status: .completed), .init(content: "Use " + secret, status: .inProgress)], explanation: "Why " + secret)
        let items = [
            item("u1", "user", "Go"),
            item("k1", "thinking", "First thought") { $0.seconds = 2.4 }, item("k2", "thinking", " \n"),
            item("bash", "activity", "Bash\n{\"command\":\"swift test\\nswift build\",\"description\":\"Run\"}"),
            item("bash:result", "activity", "Exit code 1\n\nCommand output:\nboom\n") { $0.exitCode = 1; $0.seconds = 3.6 },
            item("a1", "assistant", "Working"),
            item("k3", "thinking", "Second thought") { $0.seconds = 1.2 },
            item("edit", "activity", "Edit") { $0.toolCall = edit },
            item("edit:result", "activity", "@@ -1 +1 @@\n-OLD_SIDE\n+NEW_SIDE"),
            item("old", "activity", "Read\n{\"file_path\":\"/tmp/a.txt\"}"),
            plan.transcriptItem(turn: "t1"),
            item("a2", "assistant", "Done"),
            item("u2", "user", "Next"), item("wait", "activity", "Bash\n{\"command\":\"sleep 9\"}"),
        ]
        let summaries = RemoteTurnHistory.summaries(in: items, lastMessages: 20)
        #expect(summaries == [
            RemoteTurnSummary(id: "a1", actions: 3, thinking: true, thinkingSeconds: 4, planDone: 1, planTotal: 2),
            RemoteTurnSummary(id: "u2", after: true, actions: 1),
        ])
        #expect(RemoteTurnHistory.summaries(in: items, lastMessages: 1).map(\.id) == ["u2"])
        // The turn of the oldest shown message counts whole.
        #expect(RemoteTurnHistory.summaries(in: items, lastMessages: 2) == summaries)
        #expect(RemoteTurnHistory.summaries(in: [item("k", "thinking", "x")], lastMessages: 4) == [RemoteTurnSummary(id: "leading", thinking: true)])
        #expect(RemoteTurnHistory.summaries(in: [], lastMessages: 4).isEmpty)

        let thinking = try detail(items, "a1", .thinking)
        #expect(thinking.text == "First thought\n\nSecond thought" && thinking.nextOffset == nil && thinking.thinkingSeconds == 4)
        // Any message of the turn names it.
        #expect(try detail(items, "u1", .thinking) == thinking)

        let steps = try #require(try detail(items, "a1", .actions).steps)
        #expect(steps.map(\.id) == ["bash", "edit", "old"])
        #expect(steps[0].command == "swift test …" && steps[0].exitCode == 1 && steps[0].failed == true && steps[0].status == "failed" && steps[0].seconds == 4)
        #expect(steps[1].title == "Edit App.swift" && steps[1].locations == ["…/Sources/App.swift:7"] && steps[1].status == "completed" && steps[1].hasDetail == true)
        #expect(steps[2].title == "Read · /tmp/a.txt" && steps[2].command == nil)

        let bash = try detail(items, "a1", .step, step: "bash")
        #expect(bash.command == "swift test\nswift build" && bash.text == "boom" && bash.exitCode == 1 && bash.failed == true && bash.seconds == 4)
        let edited = RemoteTurnHistory.detail(items, turn: "a1", section: .step, step: "edit").encodedJSON()
        #expect(!edited.contains("_SIDE") && !edited.contains("/Users/me"))
        #expect(try decode(RemoteTurnDetail.self, edited).text == "Saved")

        let shown = try #require(try detail(items, "a1", .plan).plan)
        #expect(shown.steps.map(\.title) == ["Build", "Use [REDACTED]"] && shown.explanation == "Why [REDACTED]" && shown.turnID == "t1")
        #expect(try detail(items, "u2", .plan).notFound == true && detail(items, "u2", .thinking).notFound == true)
        #expect(try detail(items, "u2", .step, step: "bash").notFound == true && detail(items, "gone", .actions).notFound == true)
    }

    @Test func codexAndAntigravityTurnsUseTheirOwnShapes() throws {
        let codex = [
            item("k", "thinking", "**Plan the change**\n\nRead first"),
            item("cmd", "activity", "rg -n foo") { $0.tool = ActivityDetail.codexCommandTool },
            item("cmd:result", "activity", "a.swift:1:foo\n") { $0.exitCode = 0; $0.seconds = 0.2 },
            item("a", "assistant", "Found"),
        ]
        #expect(try detail(codex, "leading", .thinking).text == "**Plan the change**\n\nRead first")
        let found = try detail(codex, "a", .step, step: "cmd")
        #expect(found.command == "rg -n foo" && found.text == "a.swift:1:foo" && found.exitCode == 0 && found.failed == nil && found.status == "completed" && found.seconds == nil)

        let fetch = AgentToolCall(id: "web", kind: .fetch, status: .completed, title: "Fetch page", content: [.text("Body")], inputSummary: "https://example.com")
        let agy = [
            item("u", "user", "Go"), item("k", "thinking", "Hmm"),
            item("run", "activity", "ls -la") { $0.tool = ActivityDetail.acpCommandTool; $0.toolCall = AgentToolCall(id: "run", kind: .execute, status: .rejected, title: "List files") },
            item("ran", "activity", "false") { $0.tool = ActivityDetail.acpCommandTool },
            item("ran:result", "activity", "Command exited with code 2.\nbad"),
            item("web", "activity", "Fetch") { $0.toolCall = fetch }, item("web:result", "activity", "Body"),
            item("a", "assistant", "Done"),
        ]
        let steps = try #require(try detail(agy, "a", .actions).steps)
        #expect(steps.map(\.id) == ["run", "ran", "web"] && steps.map(\.status) == ["rejected", "failed", "completed"])
        #expect(steps[0].title == "List files" && steps[0].command == "ls -la" && steps[1].exitCode == 2)
        #expect(try detail(agy, "a", .step, step: "ran").text == "bad")
        let page = try detail(agy, "a", .step, step: "web")
        #expect(page.text == "Body" && page.inputSummary == "https://example.com" && page.command == nil)
    }

    @Test func archivedAndCappedBodiesAreMarked() throws {
        let items = [item("k", "thinking", "Start\n" + String(repeating: "x", count: 20_000)), item("c", "activity", "Bash\n{\"command\":\"ls\"}"),
                     item("c:result", "activity", "first\n" + String(repeating: "y\n", count: 10_000)), item("a", "assistant", "Done")]
        let capped = items.map(ActivityRetention.cap), reduced = ActivityRetention.reduce(items)
        #expect(try detail(capped, "a", .thinking).capped == true && detail(capped, "a", .step, step: "c").capped == true)
        let thinking = try detail(reduced, "a", .thinking), step = try detail(reduced, "a", .step, step: "c")
        #expect(thinking.archived == true && thinking.capped == nil && thinking.text?.hasPrefix("Start") == true && thinking.text?.contains("#activity") == false)
        #expect(step.archived == true && step.command == "ls" && step.text?.contains("#activity") == false)
    }

    @Test func textPagesJoinToTheWholeRedactedTextWithinOnePacket() throws {
        // The secret lies across the end of the first page; control characters take six bytes each in JSON.
        let filler = String(repeating: "a", count: RemoteTurnDetail.pageChars - 10)
        let text = filler + " " + secret + " " + String(repeating: "\u{1}", count: 12_000) + String(repeating: "👩‍👩‍👧é\n", count: 3_000) + "end"
        let items = [item("k", "thinking", text), item("c", "activity", "cat x") { $0.tool = ActivityDetail.codexCommandTool },
                     item("c:result", "activity", text) { $0.exitCode = 0 }, item("a", "assistant", "Done")]
        for (section, step) in [(RemoteTurnDetail.Section.thinking, nil), (.step, "c")] as [(RemoteTurnDetail.Section, String?)] {
            let pages = try pages(items, "a", section, step: step), joined = pages.compactMap(\.text).joined()
            #expect(pages.count > 3 && joined.unicodeScalars.count == pages[0].totalChars)
            #expect(joined.unicodeScalars.elementsEqual(CodingWorkerRedaction.redact(text).unicodeScalars))
            #expect(!joined.contains("aB3") && joined.contains(CodingWorkerRedaction.placeholder))
        }
        #expect(try detail(items, "a", .thinking, offset: 10_000_000).text?.isEmpty == true)
    }

    @Test func actionsPageWithinOnePacketAndRedactBeforeCutting() throws {
        let hostile = String(repeating: "\u{1}", count: 500), padding = String(repeating: "b", count: RemoteTurnHistory.lineLimit - 12)
        var items = (0..<95).map { index in
            item("s\(index)", "activity", padding + " " + secret + hostile) {
                $0.tool = ActivityDetail.acpCommandTool
                $0.toolCall = AgentToolCall(id: "s\(index)", kind: .execute, status: .completed, title: hostile + secret,
                                            locations: (0..<20).map { .init(path: "/x/" + hostile + "/f\($0)") }, badge: hostile)
            }
        }
        items.append(item("a", "assistant", "Done"))
        let all = try pages(items, "a", .actions)
        #expect(all.count > 3 && all.flatMap { $0.steps ?? [] }.map(\.id) == (0..<95).map { "s\($0)" } && all.allSatisfy { $0.totalSteps == 95 })
        #expect(all.flatMap { $0.steps ?? [] }.allSatisfy { $0.command?.contains("sk-") == false && $0.locations?.count == RemoteTurnHistory.rowLocations })

        let huge = [item("c", "activity", String(repeating: "\u{1}", count: 60_000)) { $0.tool = ActivityDetail.codexCommandTool }, item("a", "assistant", "Done")]
        let step = try detail(huge, "a", .step, step: "c")
        #expect(step.capped == true && step.command?.isEmpty == false && step.unavailable == nil)
    }

    @Test func historyPagesBackThroughEveryMessageWithinOnePacket() throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var items = [item("k", "thinking", "Before the first message")]
        for turn in 0..<60 {
            let at = start.addingTimeInterval(Double(turn) * 100)
            items += [item("u\(turn)", "user", "Question") { $0.turnID = "t\(turn)" }, item("c\(turn)", "activity", "note"),
                      item("a\(turn)", "assistant", String(repeating: "Long answer. ", count: turn == 30 ? 5_000 : 200)) {
                          $0.turnID = "t\(turn)"; $0.timing = ResponseTiming(startedAt: at, completedAt: at.addingTimeInterval(61.9))
                      },
                      item("z\(turn)", "compaction", "")]
        }
        var pages: [RemoteChatHistoryPage] = [], cursor: String?
        repeat {
            pages.insert(try decode(RemoteChatHistoryPage.self, RemoteChatHistoryPage(items: items, before: cursor).encodedJSON()), at: 0)
            cursor = pages[0].before
        } while cursor != nil && pages.count < 200
        let messages = pages.flatMap(\.messages)
        #expect(messages.map(\.id) == items.filter(RemoteTurnHistory.isMessage).map(\.id) && pages.allSatisfy { $0.total == 120 })
        #expect(messages.filter { $0.truncated == true }.map(\.id) == ["a30"])
        #expect(messages[2].at == "2027-01-15T08:01:40Z" && messages[2].duration == nil && messages[3].at == "2027-01-15T08:02:41Z" && messages[3].duration == 61)
        // Every turn and compaction comes once, with the message it is placed at.
        #expect(pages.flatMap { $0.turnSummaries ?? [] }.map(\.id) == ["leading"] + (0..<60).map { "a\($0)" })
        #expect(pages.flatMap { $0.compactions ?? [] }.map(\.id) == (0..<60).map { "z\($0)" })

        let unknown = RemoteChatHistoryPage(items: items, before: "gone")
        #expect(unknown.messages.isEmpty && unknown.before == nil && unknown.turnSummaries == nil && unknown.total == 120)
        let hostile = RemoteChatHistoryPage(items: [item("big", "assistant", String(repeating: "\u{1}", count: 50_000))])
        let cut = try decode(RemoteChatHistoryPage.self, hostile.encodedJSON())
        #expect(cut.messages.first?.truncated == true && cut.unavailable == nil)
    }

    @Test func userMessageOfTheRunningTurnTakesItsStart() {
        let since = Date(timeIntervalSince1970: 1_800_000_000)
        let items = [item("a0", "assistant", "Old"), item("u", "user", "Go")]
        #expect(RemoteTurnHistory.messageTimes(items).map(\.at) == [nil, nil])
        #expect(RemoteTurnHistory.messageTimes(items, running: true, runningSince: since).map(\.at) == [nil, since])
    }
}
