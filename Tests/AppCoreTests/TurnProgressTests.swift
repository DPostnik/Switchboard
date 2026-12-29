import Foundation
import Testing
import AgentContract
@testable import AppCore

@Test func turnProgressValidationNormalizesCleansAndBoundsOutput() throws {
    let fenced = """
    ```json
    {"current": "  Проверяет\\tлоги\\nадаптера  ", "done": ["Прочитал ACPIntegration", "прочитал acpintegration", "", "Собрал план"], "next": "  Перейдёт к тестам  "}
    ```
    """
    let parsed = try TurnProgress.validate(fenced)
    #expect(parsed.currentStep == "Проверяет логи адаптера")
    #expect(parsed.done == ["Прочитал ACPIntegration", "Собрал план"])
    #expect(parsed.nextStep == "Перейдёт к тестам")

    // Caps done list to maxDoneItems and clips oversized fields cleanly.
    let manyDone = (1...8).map { "\"Step \($0) " + String(repeating: "x", count: 220) + "\"" }.joined(separator: ",")
    let longJSON = "{\"current\":\"" + String(repeating: "a", count: 220) + "\",\"done\":[" + manyDone + "],\"next\":\"\"}"
    let bounded = try TurnProgress.validate(longJSON)
    #expect(bounded.currentStep.count <= TurnProgress.maxCurrentChars)
    #expect(bounded.done.count == TurnProgress.maxDoneItems)
    #expect(bounded.done.allSatisfy { $0.count <= TurnProgress.maxDoneItemChars })
    #expect(bounded.nextStep == nil)

    // Rejects blank current, invalid JSON, and oversized raw responses.
    #expect(throws: Error.self) { _ = try TurnProgress.validate("{\"current\":\"   \",\"done\":[]}") }
    #expect(throws: Error.self) { _ = try TurnProgress.validate("not json at all") }
    #expect(throws: Error.self) { _ = try TurnProgress.validate("{\"current\":\"" + String(repeating: "z", count: 20_000) + "\"}") }
}

@Test func turnProgressBufferTracksActivityBoundsInputAndDetectsChanges() throws {
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    var buffer = TurnProgressBuffer(turnID: "t1", startedAt: start)
    #expect(!buffer.hasMeaningfulActivity)

    var user = TranscriptItem(id: "u1", kind: "user", text: "Оптимизируй обработку длинных ходов Antigravity")
    user.turnID = "t1"
    buffer.observe(user)
    #expect(buffer.userPrompt.contains("Antigravity"))

    // Ignores items belonging to another turn.
    var foreign = TranscriptItem(id: "th-other", kind: ActivityDetail.thinkingKind, text: "foreign thinking")
    foreign.turnID = "t2"
    buffer.observe(foreign)
    #expect(!buffer.hasMeaningfulActivity)

    // Streams thinking chunks and tracks monotonic growth + fingerprint changes.
    var thinking = TranscriptItem(id: "th-1", kind: ActivityDetail.thinkingKind, text: "Analyzing ACPTurn")
    thinking.turnID = "t1"
    buffer.observe(thinking)
    #expect(buffer.hasMeaningfulActivity)
    let fp1 = buffer.fingerprint()

    // Tool call and result update in place.
    var call = TranscriptItem(id: "t1:tool:c1", kind: "activity", text: "Read ACPTurn.swift")
    call.turnID = "t1"
    call.toolCall = AgentToolCall(id: "c1", kind: .read, status: .inProgress, title: "Read ACPTurn.swift")
    buffer.observe(call)
    #expect(buffer.tools.count == 1 && buffer.tools[0].status == "in_progress")
    #expect(buffer.activeToolTitle == "Read ACPTurn.swift")
    #expect(!buffer.progressScopeKey.isEmpty)
    let fp2 = buffer.fingerprint()
    #expect(fp2 != fp1)

    var result = TranscriptItem(id: "t1:tool:c1:result", kind: "activity", text: "ok")
    result.turnID = "t1"
    buffer.observe(result)
    #expect(buffer.tools[0].status == "completed")
    #expect(buffer.activeToolTitle == "Read ACPTurn.swift")
    #expect(buffer.fingerprint() != fp2)

    // Plan updates become steps.
    let plan = AgentPlan(entries: [
        .init(content: "Прочитать адаптер", status: .completed),
        .init(content: "Добавить сводку", status: .inProgress)
    ])
    buffer.observePlan(plan)
    #expect(buffer.steps.map(\.remoteStatus) == ["completed", "in_progress"])

    // Oversized thinking input still builds JSON strictly within maxInputBytes.
    var hugeThinking = TranscriptItem(id: "th-2", kind: ActivityDetail.thinkingKind,
                                      text: String(repeating: "deep reasoning token ", count: 3_000))
    hugeThinking.turnID = "t1"
    buffer.observe(hugeThinking)
    let previous = TurnProgressEntry(currentStep: "Читал адаптер", done: ["Открыл ACPTurn"], nextStep: "План",
                                     generatedAt: start.addingTimeInterval(60), elapsedSeconds: 60, model: "gemini-helium")
    let json = try TurnProgress.buildInput(buffer: buffer, previous: previous, now: start.addingTimeInterval(120))
    #expect(json.utf8.count <= TurnProgress.maxInputBytes)
    #expect(json.contains("\"previousSummary\""))
    #expect(json.contains("\"elapsedSeconds\":120"))
}

@Test func turnProgressContractCapabilitiesRemoteEncodingAndAntigravityGuidance() throws {
    let connection = AgentConnectionID(agent: .antigravity, id: UUID())
    let context = AgentContext(connection: connection, accountRevision: UUID())
    let source = AgentSessionReference(connection: connection, nativeID: "sess-1")
    let request = AgentGenerationRequest(source: source, recipe: .turnProgressV1, historicalInput: "{}",
                                         model: .init(context: context, model: "gemini-helium", effort: "low"),
                                         route: .direct, language: "ru")

    // `.turnProgressV1` requires `.liveProgressSummary` and does not require `.isolatedGeneration`.
    let liveOnly = AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: [.liveProgressSummary],
                                   permissions: .acpPromptPolicy([.network]), routes: [.direct])
    #expect(liveOnly.validate(request) == nil)

    let isolatedOnly = AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: [.isolatedGeneration],
                                       permissions: .acpPromptPolicy([.network]), routes: [.direct])
    #expect(isolatedOnly.validate(request) == .unsupported(.liveProgressSummary))

    // `.chatTitleV1` still requires `.isolatedGeneration`, never `.liveProgressSummary`.
    let titleRequest = AgentGenerationRequest(source: source, recipe: .chatTitleV1, historicalInput: "hello",
                                              model: .init(context: context, model: "gemini-helium"),
                                              route: .direct, language: "ru")
    #expect(liveOnly.validate(titleRequest) == .unsupported(.isolatedGeneration))

    // RemoteTurnProgress bounds history and round-trips inside RemoteChat; queue control recognizes progress-refresh.
    let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
    var state = TurnProgressState(turnID: "turn-9", startedAt: baseDate, steps: [
        .init(title: "Шаг 1", status: .completed),
        .init(title: "Шаг 2", status: .inProgress)
    ], activeToolTitle: "Read TurnProgress.swift")
    for i in 1...10 {
        state.record(TurnProgressEntry(id: "e\(i)", currentStep: "Шаг \(i)", done: ["Готово \(i)"],
                                       nextStep: "Дальше \(i)", generatedAt: baseDate.addingTimeInterval(Double(i * 60)),
                                       elapsedSeconds: i * 60, model: "gemini-helium"),
                     observedDigest: "fp\(i)")
    }
    let formatter = ISO8601DateFormatter()
    let remoteProgress = RemoteTurnProgress(state: state, formatDate: formatter.string(from:))
    #expect(remoteProgress.current == "Шаг 10")
    #expect(remoteProgress.activeTool == "Read TurnProgress.swift")
    #expect(remoteProgress.startedAt == formatter.string(from: baseDate))
    #expect(remoteProgress.history?.count == TurnProgress.maxRemoteHistoryEntries)
    #expect(remoteProgress.steps?.count == 2)

    var chat = RemoteChat(id: "c1", project: "p1", title: "Test", running: true, messages: [], approvals: [], turn: "turn-9")
    chat.progress = remoteProgress
    let decoded = try JSONDecoder().decode(RemoteChat.self, from: JSONEncoder().encode(chat))
    #expect(decoded.progress == remoteProgress)
    #expect(RemoteCommand.isQueueControlText(RemoteCommand.progressRefreshPrefix + "turn-9"))

    // Antigravity receives update_steps guidance; Codex and Claude do not.
    let antigravity = AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity)
    let codex = AgentModelContext.instructions(model: "gpt-6.2-sol", provider: .codex)
    #expect(antigravity.contains("update_steps") && antigravity.contains("user's language"))
    #expect(!codex.contains("update_steps"))
}

@Test func remoteChatPlanBoundsStepsAndStaysOptionalOnTheWire() throws {
    let statuses: [AgentPlan.Entry.Status] = [.pending, .inProgress, .completed, .skipped, .failed]
    let plan = AgentPlan(entries: statuses.map { .init(content: "Step", status: $0) }, explanation: "  Why  ")
    #expect(plan.checklist.hasSuffix("[ ] Step\n[~] Step\n[x] Step\n[-] Step\n[!] Step"))
    #expect(try JSONDecoder().decode(AgentPlan.self, from: JSONEncoder().encode(plan)) == plan)
    let unknown = try JSONDecoder().decode(AgentPlan.self, from: Data(#"{"entries":[{"content":"A","status":"paused"}]}"#.utf8))
    #expect(unknown.entries.map(\.status) == [.pending])

    let remote = try #require(RemoteChatPlan(plan: plan, turnID: "t1"))
    #expect(remote.steps.map(\.status) == ["pending", "in_progress", "completed", "skipped", "failed"])
    #expect(remote.explanation == "Why" && remote.turnID == "t1")

    // Blank steps are dropped before the cap.
    let long = AgentPlan(entries: [.init(content: "  ", status: .pending)]
        + (0..<40).map { .init(content: "\($0) " + String(repeating: "x", count: 300), status: .pending) },
                         explanation: String(repeating: "e", count: 500))
    let bounded = try #require(RemoteChatPlan(plan: long))
    #expect(bounded.steps.count == RemoteChatPlan.maxSteps && bounded.steps[0].title.hasPrefix("0 "))
    #expect(bounded.steps.allSatisfy { $0.title.count == RemoteChatPlan.maxTitleChars })
    #expect(bounded.explanation?.count == RemoteChatPlan.maxExplanationChars)
    #expect(RemoteChatPlan(plan: AgentPlan(entries: [])) == nil)

    var chat = RemoteChat(id: "c1", project: "p1", title: "Test", running: false, messages: [], approvals: [])
    let older = try JSONEncoder().encode(chat)
    #expect(!String(decoding: older, as: UTF8.self).contains("\"plan\""))
    #expect(try JSONDecoder().decode(RemoteChat.self, from: older).plan == nil)
    chat.plan = remote
    #expect(try JSONDecoder().decode(RemoteChat.self, from: JSONEncoder().encode(chat)).plan == remote)
}
