import Foundation
import Testing
import AgentContract
@testable import AppCore
@testable import ClaudeAdapter
import TestSupport

@Test func codingWorkerSettingsDefaultsClampingAndProjectOverride() {
    let state = SavedState()
    let defaults = state.resolvedCodingWorker
    #expect(defaults.enabled == true)
    #expect(defaults.model == "claude-opus-5-6")
    #expect(defaults.effort == "medium")
    #expect(defaults.maxTurns == 45 && CodingWorkerSettings.maxMaxTurns == 60)
    #expect(defaults.timeoutSeconds == 1200)
    #expect(CodingWorkerSettings(timeoutSeconds: 9999).clamped.timeoutSeconds == 1800)

    let extreme = CodingWorkerSettings(enabled: true, model: "  ", effort: "", maxTurns: 999, timeoutSeconds: 5).clamped
    #expect(extreme.model == CodingWorkerSettings.defaultModel)
    #expect(extreme.effort == CodingWorkerSettings.defaultEffort)
    #expect(extreme.maxTurns == CodingWorkerSettings.maxMaxTurns)
    #expect(extreme.timeoutSeconds == CodingWorkerSettings.minTimeoutSeconds)

    let inherited = CodingWorkerOverride().resolved(against: defaults)
    #expect(inherited == defaults)

    let disabled = CodingWorkerOverride(enabled: false).resolved(against: defaults)
    #expect(disabled.enabled == false)
    #expect(disabled.model == defaults.model)

    let custom = CodingWorkerOverride(enabled: true, model: "claude-sonnet-5-6", effort: "high").resolved(against: defaults)
    #expect(custom.enabled == true)
    #expect(custom.model == "claude-sonnet-5-6")
    #expect(custom.effort == "high")
}

@Test func codingWorkerSettingsMatchTheChatDirectoryServer() throws {
    // `scripts/test-chat-directory-state.py` resolves the same cases with `ChatDirectoryRuntime/projects.py`.
    struct Parity: Decodable {
        struct Case: Decodable {
            let name: String, global: CodingWorkerSettings?, override: CodingWorkerOverride?, expected: CodingWorkerSettings
        }
        let cases: [Case]
    }
    let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/coding-worker-settings-parity.json")
    let cases = try JSONDecoder().decode(Parity.self, from: Data(contentsOf: file)).cases
    #expect(cases.count > 10)
    for item in cases {
        var state = SavedState()
        state.codingWorker = item.global
        let resolved = item.override?.resolved(against: state.resolvedCodingWorker) ?? state.resolvedCodingWorker
        #expect(resolved == item.expected, "\(item.name)")
    }
}

@Test func codingWorkerEffortRisesAtMostOneLevelAboveTheSetting() {
    #expect(CodingWorkerSettings.effortLevels == ClaudeEffort.allCases.map(\.rawValue))
    let cases: [(requested: String?, base: String, effort: String, clampedFrom: String?)] = [
        (nil, "medium", "medium", nil), (" \n", "high", "high", nil), ("low|medium|high", "medium", "medium", nil),
        ("low", "medium", "low", nil), ("high", "medium", "high", nil), ("xhigh", "medium", "high", "xhigh"), ("max", "medium", "high", "max"),
        ("max", "low", "medium", "max"), ("max", "xhigh", "max", nil), ("max", "max", "max", nil), ("low", "max", "low", nil),
        (nil, "", "medium", nil), (nil, "turbo", "medium", nil), ("max", "turbo", "high", "max"), (" high ", " medium ", "high", nil),
    ]
    for item in cases {
        let resolved = CodingWorkerSettings.resolveEffort(requested: item.requested, base: item.base)
        #expect(resolved.effort == item.effort && resolved.clampedFrom == item.clampedFrom, "\(item) gave \(resolved)")
    }
}

@Test func codingWorkerTimeoutGrowsWithEffortAndTurns() {
    func timeout(_ base: Int, requested: Int? = nil, effort: String = "medium", turns: Int = 45, configuredTurns: Int = 45) -> Int {
        CodingWorkerRequest(id: "cw", chatID: "c", goal: "G", timeoutSeconds: requested)
            .resolvedTimeoutSeconds(default: base, effectiveEffort: effort, effectiveMaxTurns: turns, configuredDefaultMaxTurns: configuredTurns)
    }
    #expect(timeout(1200) == 1200 && timeout(1200, effort: "low") == 1200 && timeout(1200, effort: "turbo") == 1200)
    // Also when `high` is the project's own level: the resolved effort counts, not the request.
    let own = CodingWorkerSettings.resolveEffort(requested: nil, base: "high").effort
    #expect(timeout(1200, effort: own) == 1800 && timeout(600, effort: "high") == 900 && timeout(600, effort: "max") == 900)
    #expect(timeout(1500, effort: "high") == 1800 && timeout(601, effort: "xhigh") == 902)
    // More turns than both the built-in and the configured default; both reasons together count once.
    #expect(timeout(600, turns: 46) == 900 && timeout(600, turns: 60, configuredTurns: 60) == 600)
    #expect(timeout(600, turns: 45, configuredTurns: 20) == 600 && timeout(600, effort: "high", turns: 60) == 900)
    // An explicit value wins and is only clamped.
    #expect(timeout(600, requested: 700, effort: "max", turns: 60) == 700)
    #expect(timeout(600, requested: 5, effort: "high") == 60 && timeout(600, requested: 9999) == 1800)
    #expect(CodingWorkerRequest(id: "cw", chatID: "c", goal: "G").resolvedTimeoutSeconds(default: 1200) == 1200)
}

@Test func codingWorkerContextInjectedForAntigravityAndUpdatesCacheDigest() {
    let on = AgentModelContext.instructions(
        model: "gemini-4-neon",
        provider: .antigravity,
        codingWorkerTarget: "claude-opus-5-6 (effort: medium)"
    )
    #expect(on.contains("run_coding_worker"))
    #expect(on.contains("claude-opus-5-6 (effort: medium)"))

    let subagentsOff = AgentModelContext.instructions(
        model: "gemini-4-neon",
        provider: .antigravity,
        useSubagents: false,
        codingWorkerTarget: "claude-opus-5-6 (effort: medium)"
    )
    #expect(!subagentsOff.contains("run_coding_worker"))

    let codex = AgentModelContext.instructions(
        model: "gpt-6.2-sol",
        provider: .codex,
        codingWorkerTarget: "claude-opus-5-6 (effort: medium)"
    )
    #expect(!codex.contains("run_coding_worker"))

    var cache = AgentModelContextCache<String>()
    let first = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, codingWorkerTarget: nil)
    #expect(first.block != nil)
    cache.complete("s1")
    let same = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, codingWorkerTarget: nil)
    #expect(same.block == nil)
    let enabled = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, codingWorkerTarget: "claude-opus-5-6 (effort: medium)")
    #expect(enabled.block != nil)
    #expect(enabled.block?.contains("run_coding_worker") == true)
}

@Test func codingWorkerRoleGateAndCapabilitiesParsing() {
    #expect(ChatDirectory.codingWorkerAllowed(roleID: AgentRoleID.developer) == true)
    #expect(ChatDirectory.codingWorkerAllowed(roleID: AgentRoleID.fullOperator) == true)
    #expect(ChatDirectory.codingWorkerAllowed(roleID: AgentRoleID.reader) == false)
    #expect(ChatDirectory.codingWorkerAllowed(roleID: AgentRoleID.editor) == false)
    #expect(ChatDirectory.codingWorkerAllowed(roleID: AgentRoleID.routineOperator) == false)
    #expect(ChatDirectory.codingWorkerAllowed(roleID: "custom-role") == false)
    #expect(ChatDirectory.codingWorkerAllowed(roleID: nil) == false)

    let args = ChatDirectory.serverArguments(
        script: "/tmp/server.py",
        snapshot: nil,
        chat: "chat-1",
        codingWorkerDir: "/tmp/cw"
    )
    let caps = ChatDirectory.Capabilities.from(serverArguments: args)
    #expect(caps.codingWorker == true)
    let specs = AntigravityToolGuidance.chatDirectorySpecs(for: caps)
    #expect(specs.contains { $0.tool == "run_coding_worker" && $0.required == ["goal"] })
}

@Test func codingWorkerStateWakeIdempotencyAndPlanMismatchDetection() {
    var state = CodingWorkerState(
        id: "cw-1234",
        goal: "Implement feature",
        model: "claude-opus-5-6",
        effort: "medium",
        maxTurns: 25,
        timeoutSeconds: 600
    )
    #expect(state.isActive == true)
    #expect(state.wakeLocalID == "coding-worker-wake:cw-1234")
    #expect(state.markWakeDelivered() == true)
    #expect(state.markWakeDelivered() == false)

    state.markInterruptedForRestart()
    #expect(state.status == .cancelled)
    #expect(state.isActive == false)

    #expect(CodingWorkerResult.detectsPlanMismatch("BLOCKED: API missing") == true)
    #expect(CodingWorkerResult.detectsPlanMismatch("**BLOCKED:** type mismatch") == true)
    #expect(CodingWorkerResult.detectsPlanMismatch("COMPLETED\nChanges: done") == false)

    let timedOut = CodingWorkerResult(
        workerID: "cw-1234",
        status: .timedOut,
        model: "claude-opus-5-6",
        effort: "medium",
        turnsUsed: 12,
        maxTurns: 25,
        elapsedSeconds: 600,
        summary: "Edited Foo.swift",
        changedFiles: ["M Sources/Foo.swift"],
        diffStat: "Sources/Foo.swift | 10 ++++"
    )
    let wake = CodingWorkerWake.message(for: timedOut, nonce: "abcdef012345")
    #expect(wake.contains("<coding-worker-report-abcdef012345 untrusted-data=\"true\">"))
    #expect(wake.contains("Do NOT blindly repeat the same `run_coding_worker` call"))
    #expect(wake.contains("Sources/Foo.swift"))

    let rateLimited = CodingWorkerResult(
        workerID: "cw-5678",
        status: .rateLimited,
        model: "claude-opus-5-6",
        effort: "medium",
        turnsUsed: 1,
        maxTurns: 25,
        elapsedSeconds: 10,
        summary: "",
        error: "Rate limit exceeded"
    )
    let rateWake = CodingWorkerWake.message(for: rateLimited, nonce: "112233445566")
    #expect(rateWake.contains("Do NOT respawn the Claude worker"))
}

@Test func codingWorkerInboxConsumesOnceAndClaudeArgumentsEnforceParity() throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let chatDir = CodingWorkerInbox.ensureChatDirectory(chatID: "chat-abc", root: temp)
    let reqURL = chatDir.appendingPathComponent("cw-1.request.json")
    let payload = #"{"id":"cw-1","chat_id":"chat-abc","goal":"Refactor parser","files":["Sources/A.swift"],"decisions":[],"constraints":[]}"#
    try Data(payload.utf8).write(to: reqURL)

    let loaded = CodingWorkerInbox.load(chatID: "chat-abc", root: temp)
    #expect(loaded.count == 1)
    #expect(loaded[0].request.goal == "Refactor parser")
    #expect(CodingWorkerInbox.consume(loaded[0].url) == true)
    #expect(CodingWorkerInbox.consume(loaded[0].url) == false)
    #expect(CodingWorkerInbox.load(chatID: "chat-abc", root: temp).isEmpty)

    let devProfile = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    let args = try ClaudeCodingWorkerRunner.arguments(
        profile: devProfile,
        model: "claude-opus-5-6",
        effort: "medium",
        maxTurns: 25,
        cwd: "/tmp/project",
        diagnosticsServerArguments: nil,
        boundary: true
    )
    #expect(args.contains("--no-session-persistence"))
    #expect(args.contains("--max-turns"))
    if let idx = args.firstIndex(of: "--max-turns") {
        #expect(args[idx + 1] == "25")
    }
    #expect(args.contains("--model"))
    #expect(args.contains("claude-opus-5-6"))
    #expect(args.contains("--effort"))
    #expect(args.contains("medium"))
    #expect(!args.contains("--coding-worker"))
    if let toolsIdx = args.firstIndex(of: "--tools") {
        #expect(!args[toolsIdx + 1].contains("AskUserQuestion"))
    }
}

@Test func chatDirectoryServerExposesAndGuardsRunCodingWorker() throws {
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let script = repoRoot.appendingPathComponent("ChatDirectoryRuntime/server.py")
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-mcp-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)

    let requests = [
        #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#,
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run_coding_worker","arguments":{"goal":"Implement X","files":["Sources/X.swift"],"max_turns":15,"timeout_seconds":1800}}}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run_coding_worker","arguments":{"goal":"Duplicate run"}}}"#,
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"run_coding_worker","arguments":{"goal":"Bad","extra":1}}}"#,
        #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"run_coding_worker","arguments":{"goal":"Too long","timeout_seconds":1801}}}"#,
    ].joined(separator: "\n") + "\n"

    let process = Process()
    let stdin = Pipe()
    let stdout = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", script.path, "--chat", "chat-test", "--coding-worker", temp.path]
    process.standardInput = stdin
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    try process.run()
    try stdin.fileHandleForWriting.write(contentsOf: Data(requests.utf8))
    try stdin.fileHandleForWriting.close()
    process.waitUntilExit()
    #expect(process.terminationStatus == 0)

    let output = String(decoding: stdout.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let lines = output.split(whereSeparator: \.isNewline).map(String.init)
    #expect(lines.count == 5)

    let listReply = try JSONDecoder().decode(JSONValue.self, from: Data(lines[0].utf8))
    let toolNames = listReply["result"]["tools"].array.compactMap { $0["name"].string }
    #expect(toolNames.contains("run_coding_worker"))

    let call1 = try JSONDecoder().decode(JSONValue.self, from: Data(lines[1].utf8))
    #expect(call1["result"]["isError"].bool != true)
    let call1Text = call1["result"]["content"].array.first?["text"].string ?? ""
    #expect(call1Text.contains("\"status\": \"started\"") || call1Text.contains("\"status\":\"started\""))
    #expect(call1Text.contains("\"wakeup\": true") || call1Text.contains("\"wakeup\":true"))

    let call2 = try JSONDecoder().decode(JSONValue.self, from: Data(lines[2].utf8))
    #expect(call2["result"]["isError"].bool == true)

    let call3 = try JSONDecoder().decode(JSONValue.self, from: Data(lines[3].utf8))
    #expect(call3["result"]["isError"].bool == true)

    let call4 = try JSONDecoder().decode(JSONValue.self, from: Data(lines[4].utf8))
    #expect(call4["result"]["isError"].bool == true)
    #expect(call4["result"]["content"].array.first?["text"].string?.contains("between 60 and 1800") == true)
}

@Test func codingWorkerServerLimitsMatchTheAppAndNameTheItem() throws {
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ChatDirectoryRuntime/server.py")
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-limits-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let spec = CodingWorkerRequest.maxSpecItemChars, command = CodingWorkerRequest.maxCommandChars
    #expect(spec == 6000 && command == 1000 && CodingWorkerRequest.maxItemChars == 500)
    func text(_ count: Int) -> JSONValue { .string(String(repeating: "x", count: count)) }
    let calls: [[String: JSONValue]] = [
        ["decisions": .array([text(spec + 1)])],
        ["constraints": .array([text(1), text(spec + 1)])],
        ["files": .array([text(501)])],
        ["verification_command": text(command + 1)],
        ["max_turns": .number(61)],
        ["decisions": .array([text(spec)]), "constraints": .array([text(spec)]), "verification_command": text(command), "max_turns": .number(60)],
    ]
    var requests = [JSONValue.object(["jsonrpc": .string("2.0"), "id": .number(0), "method": .string("tools/list")])]
    for (index, call) in calls.enumerated() {
        requests.append(.object([
            "jsonrpc": .string("2.0"), "id": .number(Double(index + 1)), "method": .string("tools/call"),
            "params": .object(["name": .string("run_coding_worker"), "arguments": .object(call.merging(["goal": .string("G")]) { own, _ in own })]),
        ]))
    }
    let process = Process(), stdin = Pipe(), stdout = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", script.path, "--chat", "chat-test", "--coding-worker", temp.path]
    process.standardInput = stdin; process.standardOutput = stdout; process.standardError = FileHandle.nullDevice
    try process.run()
    for request in requests { try stdin.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request) + Data("\n".utf8)) }
    try stdin.fileHandleForWriting.close()
    let replies = try stdout.fileHandleForReading.readDataToEndOfFile().split(separator: UInt8(ascii: "\n"))
        .map { try JSONDecoder().decode(JSONValue.self, from: Data($0)) }
    process.waitUntilExit()
    try #require(replies.count == requests.count)

    let tool = try #require(replies[0]["result"]["tools"].array.first { $0["name"].string == "run_coding_worker" })
    let schema = tool["inputSchema"]["properties"]
    #expect(schema["goal"]["maxLength"].int == CodingWorkerRequest.maxGoalChars)
    for (field, limit) in [("files", CodingWorkerRequest.maxItemChars), ("decisions", spec), ("constraints", spec)] {
        #expect(schema[field]["maxItems"].int == CodingWorkerRequest.maxListCount && schema[field]["items"]["maxLength"].int == limit)
    }
    #expect(schema["verification_command"]["maxLength"].int == command)
    #expect(schema["spec"]["maxLength"].int == CodingWorkerRequest.maxSpecChars && CodingWorkerRequest.maxSpecChars == 16_000)
    #expect(schema["spec_path"]["maxLength"].int == CodingWorkerRequest.maxSpecPathChars && CodingWorkerRequest.maxSpecPathChars == 500)
    #expect(schema["max_turns"]["maximum"].int == CodingWorkerSettings.maxMaxTurns)

    let expected = [
        "decisions[0] exceeds 6000 characters (got 6001). Move long text to `spec` or to a workspace file named by `spec_path`.",
        "constraints[1] exceeds 6000 characters (got 6001)",
        "files[0] exceeds 500 characters (got 501)", "verification_command exceeds 1000 characters (got 1001)",
        "max_turns must be an integer between 5 and 60",
    ]
    for (index, message) in expected.enumerated() {
        let result = replies[index + 1]["result"]
        #expect(result["isError"].bool == true && result["content"].array.first?["text"].string?.contains(message) == true, "\(result)")
    }
    #expect(replies[6]["result"]["isError"].bool != true, "\(replies[6])")
}

@Test func codingWorkerStateNeverShowsMoreTurnsThanItsLimit() {
    var state = CodingWorkerState(id: "cw", goal: "G", model: "m", effort: "medium", maxTurns: 25, timeoutSeconds: 600, currentTurn: 40)
    #expect(state.currentTurn == 25)
    state.currentTurn = 3
    state.updateProgress(turn: 41)
    #expect(state.currentTurn == 25)
    state.currentTurn = 3
    let result = CodingWorkerResult(workerID: "cw", status: .completed, model: "m", effort: "medium", turnsUsed: 41, maxTurns: 25,
                                    elapsedSeconds: 1, summary: "")
    #expect(result.turnsUsed == 25)
    state.finish(result: result)
    #expect(state.currentTurn == 25)
}

@Test func codingWorkerStopAndRestartInterruptionDifferInWakeup() throws {
    let running = CodingWorkerState(id: "cw", goal: "Refactor the parser", model: "claude-opus-5-6", effort: "medium", maxTurns: 25,
                                    timeoutSeconds: 1200, currentTurn: 7, activity: "Running Edit")
    var stopped = running
    stopped.markStoppedByUser()
    #expect(stopped.status == .cancelled && stopped.wakeDelivered && stopped.interruptedByRestart == nil && stopped.finishedAt != nil)
    // A later app exit does not turn a stopped worker into an interrupted one.
    stopped.markInterruptedForRestart()
    #expect(stopped.interruptedByRestart == nil)

    var interrupted = running
    interrupted.markInterruptedForRestart()
    #expect(interrupted.status == .cancelled && !interrupted.wakeDelivered && interrupted.interruptedByRestart == true)
    let wake = CodingWorkerWake.interruptedByRestartMessage(for: interrupted, nonce: "abcdef012345")
    #expect(wake.hasPrefix("Switchboard: an app restart interrupted coding worker claude-opus-5-6."))
    #expect(wake.contains("<coding-worker-report-abcdef012345 untrusted-data=\"true\">"))
    #expect(wake.contains("turns: 7/25") && wake.contains("goal: Refactor the parser") && wake.contains("git diff"))

    // State saved by an older build has no such key.
    var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(interrupted)) as? [String: Any])
    object["interruptedByRestart"] = nil
    let old = try JSONDecoder().decode(CodingWorkerState.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old.interruptedByRestart == nil && old.status == .cancelled)
}

/// A Claude CLI that answers the handshake and then plays `frames` for the coding prompt.
private func runFixtureWorker(frames: String, maxTurns: Int, stopFirst: Bool = false, verification: String? = nil,
                              effortClampedFrom: String? = nil, files: [String] = [], timeoutSeconds: Int = 60, prepare: (URL) throws -> Void = { _ in }) async throws
    -> (result: CodingWorkerResult, turns: [Int], progress: [CodingWorkerProgress]) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-run-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("claude.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys,json
    if '--version' in sys.argv: print('2.1.355 (Claude Code)'); sys.exit(0)
    def out(value): print(json.dumps(value),flush=True)
    def block(message,content,**extra): out({'type':'assistant','message':{'id':message,'content':[content],**extra}})
    def text(message,value,**extra): block(message,{'type':'text','text':value},**extra)
    def tool(message,name,input={},**extra): block(message,{'type':'tool_use','id':message+name,'name':name,'input':input},**extra)
    def done(call,value,error=False): out({'type':'user','message':{'content':[{'type':'tool_result','tool_use_id':call,'content':value,'is_error':error}]}})
    for line in sys.stdin:
        value=json.loads(line)
        if value['type']=='control_request':
            out({'type':'control_response','response':{'subtype':'success','request_id':value['request_id'],'response':{}}})
        elif value['type']=='user':
    \#(frames.split(separator: "\n").map { "        " + $0 }.joined(separator: "\n"))
    """#.utf8).write(to: binary)
    try installFixtureExecutable(at: binary)
    try prepare(root)
    let seen = ProgressLog()
    let runner = ClaudeCodingWorkerRunner()
    if stopFirst { await runner.cancel() }
    let result = await runner.run(
        CodingWorkerExecutionInput(request: CodingWorkerRequest(id: "cw-run", chatID: "chat", goal: "Do it", files: files, verificationCommand: verification), model: "claude-opus-5-6",
                                   effort: "medium", effortClampedFrom: effortClampedFrom, maxTurns: maxTurns, timeoutSeconds: timeoutSeconds, cwd: root.path,
                                   profile: AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile, chatID: "chat",
                                   home: root.appendingPathComponent("home"), executableOverride: binary),
        onProgress: { seen.append($0) })
    return (result, seen.values.map(\.turn), seen.values)
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var progress: [CodingWorkerProgress] = []
    func append(_ value: CodingWorkerProgress) { lock.withLock { progress.append(value) } }
    var values: [CodingWorkerProgress] { lock.withLock { progress } }
}

@Test func codingWorkerCountsAMultiBlockMessageAsOneTurn() async throws {
    let run = try await runFixtureWorker(frames: """
    text('m1','Reading')
    tool('m1','Read')
    tool('m1','Grep')
    tool('m2','Edit')
    text('m3','COMPLETED')
    out({'type':'result','subtype':'success','is_error':False,'num_turns':3,'result':'COMPLETED'})
    """, maxTurns: 5)
    #expect(run.result.status == .completed, "\(run.result.error ?? "")")
    #expect(run.result.turnsUsed == 3 && run.result.rawTurnsUsed == 3 && run.result.hitTurnCap == false)
    #expect(run.turns == [1, 1, 1, 2, 3])
}

@Test func codingWorkerStopsAtMaxTurnsEvenWhenTheCLIDoesNot() async throws {
    // The fixture never sends a result, so only the local limit can end the run before its timeout.
    let run = try await runFixtureWorker(frames: """
    tool('m1','Read')
    tool('m2','Edit')
    text('m2','Second')
    text('notice','Limit is near',model='<synthetic>')
    text('m3','Third')
    """, maxTurns: 2)
    #expect(run.result.status == .maxTurns, "\(run.result.error ?? "")")
    #expect(run.result.turnsUsed == 2 && run.result.maxTurns == 2)
    #expect(run.result.rawTurnsUsed == 3 && run.result.hitTurnCap == true)
    #expect(run.turns.max() == 2)
    #expect(!run.result.summary.contains("Third"))
}

@Test func codingWorkerClampsTheReportedTurnCount() async throws {
    let run = try await runFixtureWorker(frames: """
    tool('m1','Read')
    out({'type':'result','subtype':'error_max_turns','is_error':True,'num_turns':6})
    """, maxTurns: 5)
    #expect(run.result.status == .maxTurns && run.result.turnsUsed == 5)
    #expect(run.result.rawTurnsUsed == 6 && run.result.hitTurnCap == true)
}

@Test func codingWorkerTurnCapIgnoresAFullRunAndSubagentTurns() async throws {
    // The last allowed turn is not over the limit.
    let full = try await runFixtureWorker(frames: """
    tool('m1','Read')
    text('m2','COMPLETED')
    out({'type':'result','subtype':'success','is_error':False,'num_turns':2,'result':'COMPLETED'})
    """, maxTurns: 2)
    #expect(full.result.status == .completed && full.result.rawTurnsUsed == 2 && full.result.hitTurnCap == false)

    // With a sub-agent in the run, only the worker's own messages count.
    let delegated = try await runFixtureWorker(frames: """
    tool('m1','Task')
    out({'type':'assistant','parent_tool_use_id':'m1Task','message':{'id':'s1','content':[{'type':'text','text':'Sub'}]}})
    text('m2','COMPLETED')
    out({'type':'result','subtype':'success','is_error':False,'num_turns':9,'result':'COMPLETED'})
    """, maxTurns: 5)
    #expect(delegated.result.status == .completed && delegated.result.rawTurnsUsed == 2 && delegated.result.hitTurnCap == false)

    // The CLI counted turns that sent no message.
    let quiet = try await runFixtureWorker(frames: """
    text('m1','COMPLETED')
    out({'type':'result','subtype':'success','is_error':False,'num_turns':7,'result':'COMPLETED'})
    """, maxTurns: 5)
    #expect(quiet.result.status == .completed && quiet.result.rawTurnsUsed == 7 && quiet.result.hitTurnCap == true)

    let lost = try await runFixtureWorker(frames: """
    tool('m1','Read')
    sys.exit(0)
    """, maxTurns: 5)
    #expect(lost.result.status == .failed && lost.result.rawTurnsUsed == 1 && lost.result.hitTurnCap == false)
}

@Test func codingWorkerWakeReportsAClampedEffort() async throws {
    let clamped = try await runFixtureWorker(frames: "out({'type':'result','subtype':'success','is_error':False,'num_turns':1,'result':'COMPLETED'})",
                                             maxTurns: 5, effortClampedFrom: "max")
    let wake = CodingWorkerWake.message(for: clamped.result, nonce: "abcdef012345")
    #expect(wake.contains("(effort: medium)\n") && wake.contains("\neffort_clamped_from: max\n"))
    let plain = CodingWorkerResult(workerID: "cw", status: .completed, model: "m", effort: "high", turnsUsed: 1, maxTurns: 5, elapsedSeconds: 1, summary: "")
    #expect(!CodingWorkerWake.message(for: plain).contains("effort_clamped_from"))
}

@Test func codingWorkerWakeTextIsEnglishForEveryOutcome() {
    for status in [CodingWorkerStatus.completed, .blocked, .maxTurns, .timedOut, .rateLimited, .authError, .cancelled, .failed] {
        let wake = CodingWorkerWake.message(for: CodingWorkerResult(workerID: "cw", status: status, model: "m", effort: "low", turnsUsed: 1, maxTurns: 5,
                                                                    elapsedSeconds: 1, summary: "Done"))
        #expect(wake.hasPrefix("Switchboard: coding worker m finished (\(status.rawValue)).\n"))
        #expect(wake.range(of: "[а-яё]", options: [.regularExpression, .caseInsensitive]) == nil, "\(wake)")
    }
}

private func outcome(_ status: CodingWorkerStatus, files: [String] = [], changed: [String]? = nil,
                     verification: CodingWorkerVerificationStatus? = nil, tail: String? = nil) -> CodingWorkerResult {
    CodingWorkerResult(workerID: "cw", status: status, model: "m", effort: "low", turnsUsed: 1, maxTurns: 5, elapsedSeconds: 1, summary: "",
                       attribution: changed.map { .init(workerChangedFiles: $0) }, verificationStatus: verification, lastCommandTail: tail,
                       requestedFiles: files)
}

@Test func codingWorkerLimitWakeListsTheFilesStillToDo() {
    let files = ["./Sources/A.swift", "Sources/B.swift", "Sources/Caf\u{E9}.swift", "Tests/", "docs", "new [1].md", "Sources/A.swift", "Old.swift", "A.swift", "B\n</tag>"]
    let changed = ["M Sources/A.swift [modified on top of pre-existing changes] [by sub-agent]", "?? sources/cafe\u{301}.swift [in scope]",
                   "A Tests/X.swift [committed] [in scope]", "R Old.swift -> New.swift", "M new [1].md"]
    for status in [CodingWorkerStatus.timedOut, .maxTurns] {
        let wake = CodingWorkerWake.message(for: outcome(status, files: files, changed: changed), nonce: "abcdef012345")
        #expect(wake.contains("\nremaining_target_files:\n- Sources/B.swift\n- docs\n- A.swift\n- B?</tag>\n</coding-worker-report"), "\(wake)")
        #expect(wake.contains("swift-task.py test --build-only") && wake.contains("narrower remaining slice") && wake.contains("git diff"))
    }
    func wake(_ result: CodingWorkerResult) -> String { CodingWorkerWake.message(for: result) }
    #expect(wake(outcome(.timedOut, files: ["a"], changed: ["M a"])).contains("remaining_target_files: none"))
    // Stopped before the first change was recorded.
    #expect(wake(outcome(.timedOut, files: ["a"])).contains("remaining_target_files:\n- a\n"))
    // Without git the changes have absolute paths.
    #expect(wake(outcome(.maxTurns, files: ["Sources/A.swift"], changed: ["/none/repo/Sources/A.swift"])).contains("remaining_target_files: none"))
    let many = (0...CodingWorkerAttribution.maxListed).map { "M f\($0)" }
    #expect(wake(outcome(.maxTurns, files: ["f80", "z"], changed: many)).contains("remaining_target_files: unknown ("))
    #expect(!wake(outcome(.maxTurns)).contains("\nremaining_target_files:"))
    #expect(!wake(outcome(.failed, files: ["a"])).contains("remaining_target_files"))
}

@Test func codingWorkerFailureWakeNamesTheCompileCheckOnlyForBuildAndTestFailures() {
    func hints(_ result: CodingWorkerResult) -> Bool { CodingWorkerWake.message(for: result).contains("--build-only") }
    #expect(hints(outcome(.failed, verification: .failed)))
    for tail in ["$ make\n/r/A.swift:3:9: error: cannot find 'x' in scope", "$ swift build\nerror: emit-module command failed with exit code 1",
                 "$ swift test\n✘ Test a() failed after 0.1 seconds", "$ xcodebuild\n** TEST FAILED **"] {
        #expect(hints(outcome(.failed, tail: tail)), "\(tail)")
        #expect(!hints(outcome(.authError, verification: .failed, tail: tail)) && !hints(outcome(.rateLimited, verification: .failed, tail: tail)))
    }
    #expect(!hints(outcome(.failed)) && !hints(outcome(.failed, verification: .passed, tail: "$ rg x\nExit code 1")))
    #expect(!hints(outcome(.failed, tail: "$ git checkout x\nerror: pathspec 'x' did not match any file(s) known to git")))
    #expect(CodingWorkerWake.message(for: outcome(.authError)).contains("git diff"))
    let refused = CodingWorkerWake.restartPendingRefusedMessage()
    #expect(refused.hasPrefix("Switchboard: the Claude coding worker did not start.") && refused.contains("restart is pending"))
    #expect(refused.contains("queued to continue automatically after the restart") && !refused.contains("request_app_restart"))
}

private let refreshRequest = "out({'type':'control_request','request_id':'oauth','request':{'subtype':'oauth_token_refresh'}})\n"

@Test func codingWorkerRefusedTokenRefreshIsAnAuthErrorBelowTheOtherStops() async throws {
    let failed = "out({'type':'result','subtype':'error_during_execution','is_error':True,'num_turns':1,'errors':['Request failed']})"
    let auth = try await runFixtureWorker(frames: refreshRequest + failed, maxTurns: 5, files: ["a.swift"])
    #expect(auth.result.status == .authError && auth.result.requestedFiles == ["a.swift"], "\(auth.result.error ?? "")")
    #expect(try await runFixtureWorker(frames: refreshRequest + "sys.exit(1)", maxTurns: 5).result.status == .authError)
    #expect(try await runFixtureWorker(frames: failed, maxTurns: 5).result.status == .failed)

    let limited = "out({'type':'rate_limit_event','rate_limit_info':{'status':'rejected'}})\n"
    #expect(try await runFixtureWorker(frames: refreshRequest + limited + failed, maxTurns: 5).result.status == .rateLimited)
    let capped = "out({'type':'result','subtype':'error_max_turns','is_error':True,'num_turns':6})"
    #expect(try await runFixtureWorker(frames: refreshRequest + limited + capped, maxTurns: 5).result.status == .maxTurns)
    let recovered = "out({'type':'result','subtype':'success','is_error':False,'num_turns':1,'result':'COMPLETED'})"
    let completed = try await runFixtureWorker(frames: refreshRequest + recovered, maxTurns: 5, files: ["a.swift"])
    #expect(completed.result.status == .completed && completed.result.requestedFiles == ["a.swift"])
}

@Test func codingWorkerTimeoutKillsTheWholeProcessTreeAndOutranksTheAuthError() async throws {
    let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-tree-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: pidFile) }
    // The CLI and a command in its own session both ignore SIGTERM, so only SIGKILL ends them.
    let run = try await runFixtureWorker(frames: refreshRequest + """
    import os,signal,subprocess,time
    signal.signal(signal.SIGTERM,signal.SIG_IGN)
    child=subprocess.Popen([sys.executable,'-c','import signal,time; signal.signal(signal.SIGTERM,signal.SIG_IGN); time.sleep(120)'],start_new_session=True)
    open(\(pidFile.path.debugDescription),'w').write(str(os.getpid())+' '+str(child.pid))
    time.sleep(120)
    """, maxTurns: 5, timeoutSeconds: 6)
    #expect(run.result.status == .timedOut, "\(run.result.error ?? "")")
    let pids = try String(contentsOf: pidFile, encoding: .utf8).split(separator: " ").compactMap { Int32($0) }
    try #require(pids.count == 2)
    var alive = pids
    for _ in 0..<100 where !alive.isEmpty {
        alive = alive.filter { kill($0, 0) == 0 }
        if !alive.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
    }
    for pid in alive { kill(pid, SIGKILL) }
    #expect(alive.isEmpty)
}

@Test func codingWorkerReportsTheTokensOfTheRun() async throws {
    // Usage repeats per block and grows in the deltas; the sub-agent's call runs in its own context.
    let calls = """
    def event(value,**extra): out({'type':'stream_event','event':value,**extra})
    def usage(new,read,output): return {'input_tokens':new,'cache_read_input_tokens':read,'output_tokens':output}
    event({'type':'message_start','message':{'id':'m1','usage':usage(100,0,1)}})
    tool('m1','Read',usage=usage(100,0,1))
    event({'type':'message_delta','usage':{'output_tokens':20}})
    event({'type':'message_start','message':{'id':'s1','usage':usage(9000,0,9)}},parent_tool_use_id='m1Read')
    out({'type':'assistant','parent_tool_use_id':'m1Read','message':{'id':'s1','content':[],'usage':usage(9000,0,9)}})
    text('m2','COMPLETED',usage=usage(10,100,5))

    """
    let completed = try await runFixtureWorker(frames: calls + """
    out({'type':'result','subtype':'success','is_error':False,'num_turns':2,'result':'COMPLETED','usage':usage(115,100,30)})
    """, maxTurns: 5)
    #expect(completed.result.status == .completed, "\(completed.result.error ?? "")")
    #expect(completed.result.tokens == TokenCounters(input: 215, cached: 100, output: 30))

    // No result frame arrives, so the observed calls are the total; the call over the limit was still made.
    let limited = try await runFixtureWorker(frames: calls + "text('m3','Third',usage=usage(1,200,2))", maxTurns: 2)
    #expect(limited.result.status == .maxTurns, "\(limited.result.error ?? "")")
    #expect(limited.result.tokens == TokenCounters(input: 411, cached: 300, output: 27))

    let silent = try await runFixtureWorker(frames: "out({'type':'result','subtype':'success','is_error':False,'num_turns':1,'result':'COMPLETED'})", maxTurns: 5)
    #expect(silent.result.status == .completed && silent.result.tokens == nil)
}

@Test func codingWorkerStateKeepsTokensOfFinishedAndStoppedRuns() throws {
    let tokens = TokenCounters(input: 215, cached: 100, output: 30)
    func result(_ status: CodingWorkerStatus, tokens: TokenCounters?) -> CodingWorkerResult {
        .init(workerID: "cw", status: status, model: "m", effort: "medium", turnsUsed: 2, maxTurns: 5, elapsedSeconds: 1, summary: "", tokens: tokens)
    }
    let running = CodingWorkerState(id: "cw", goal: "G", model: "m", effort: "medium", maxTurns: 5, timeoutSeconds: 60)
    var finished = running
    finished.finish(result: result(.completed, tokens: tokens))
    #expect(finished.tokens == tokens)

    var stopped = running
    stopped.markStoppedByUser()
    stopped.recordChanges(of: result(.cancelled, tokens: tokens))
    #expect(stopped.tokens == tokens && stopped.status == .cancelled)
    stopped.recordChanges(of: result(.cancelled, tokens: nil))
    #expect(stopped.tokens == tokens)

    let data = try JSONEncoder().encode(finished)
    #expect(try JSONDecoder().decode(CodingWorkerState.self, from: data) == finished)
    // State saved by an older build has no such key.
    var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    #expect(object.removeValue(forKey: "tokens") != nil)
    let old = try JSONDecoder().decode(CodingWorkerState.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old.tokens == nil && old.status == .completed)
}

@Test func codingWorkerStoppedBeforeItsProcessStartsRunsNothing() async throws {
    let run = try await runFixtureWorker(frames: "text('m1','Never')", maxTurns: 5, stopFirst: true)
    #expect(run.result.status == .cancelled && run.turns.isEmpty && run.result.summary.isEmpty)
}

private final class CapabilityLog: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [AgentCapabilityRecord] = []
    func append(_ record: AgentCapabilityRecord) { lock.withLock { records.append(record) } }
    var values: [AgentCapabilityRecord] { lock.withLock { records } }
}

private func runControlFixtureWorker(
    profile: AgentPermissionProfile,
    script: String
) async throws -> (result: CodingWorkerResult, log: [String: JSONValue], capabilities: [AgentCapabilityRecord]) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-ctrl-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("claude.py")
    let recordFile = root.appendingPathComponent("recorded.json")
    try Data(#"""
    #!\#(fixturePython)
    import sys, json
    if '--version' in sys.argv:
        print('2.1.355 (Claude Code)')
        sys.exit(0)
    recorded = {}
    def out(value): print(json.dumps(value), flush=True)
    def read_msg():
        line = sys.stdin.readline()
        return json.loads(line) if line else None
    def ask_control(req_id, request):
        out({'type': 'control_request', 'request_id': req_id, 'request': request})
        reply = read_msg()
        return reply['response']['response'] if reply else None
    while True:
        msg = read_msg()
        if not msg:
            break
        if msg.get('type') == 'control_request' and msg.get('request', {}).get('subtype') == 'initialize':
            recorded['initialize_hooks'] = msg['request'].get('hooks')
            out({'type': 'control_response', 'response': {'subtype': 'success', 'request_id': msg['request_id'], 'response': {}}})
        elif msg.get('type') == 'user':
    \#(script.split(separator: "\n").map { "        " + $0 }.joined(separator: "\n"))
            with open(\#(recordFile.path.debugDescription), 'w') as f:
                json.dump(recorded, f)
            out({'type': 'result', 'subtype': 'success', 'is_error': False, 'num_turns': 1, 'result': 'COMPLETED'})
            break
    """#.utf8).write(to: binary)
    try installFixtureExecutable(at: binary)
    let caps = CapabilityLog()
    let runner = ClaudeCodingWorkerRunner()
    let result = await runner.run(
        CodingWorkerExecutionInput(
            request: CodingWorkerRequest(id: "cw-ctrl", chatID: "chat", goal: "Check control policy"),
            model: "claude-opus-5-6",
            effort: "medium",
            maxTurns: 5,
            timeoutSeconds: 60,
            cwd: root.path,
            profile: profile,
            chatID: "chat",
            home: root.appendingPathComponent("home"),
            executableOverride: binary
        ),
        onCapability: { caps.append($0) }
    )
    let logData = (try? Data(contentsOf: recordFile)) ?? Data("{}".utf8)
    let log = (try? JSONDecoder().decode(JSONValue.self, from: logData).object) ?? [:]
    return (result, log, caps.values)
}

@Test func codingWorkerEnforcesSendMessageHookApprovedProjectMCPAndDisallowsAskUserQuestion() async throws {
    // 1. Arguments always pass `--disallowedTools AskUserQuestion` (both Developer and Operator).
    for roleID in [AgentRoleID.developer, AgentRoleID.fullOperator] {
        let args = try ClaudeCodingWorkerRunner.arguments(
            profile: AgentRoleCatalog.preset(roleID).profile,
            model: "claude-opus-5-6",
            effort: "medium",
            maxTurns: 10,
            cwd: "/tmp/project"
        )
        let idx = try #require(args.firstIndex(of: "--disallowedTools"), "Missing --disallowedTools for \(roleID)")
        #expect(args[idx + 1] == "AskUserQuestion")
    }

    // 2. Developer profile: initialize hooks include switchboard-send, sendCallback enforces own subagent,
    //    approved project MCP allowed, unapproved & prefix-collision MCP denied, unattached app MCP denied.
    var devProfile = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    devProfile.mcpServers = ["approved-srv": "abc"]
    let devRun = try await runControlFixtureWorker(profile: devProfile, script: """
    recorded['send_foreign'] = ask_control('r1', {
        'subtype': 'hook_callback',
        'callback_id': 'switchboard-send',
        'input': {'hook_event_name': 'PreToolUse', 'tool_input': {'to': 'other-session'}}
    })
    out({'type': 'system', 'subtype': 'task_started', 'task_id': 'sub-42', 'task_type': 'local_agent', 'tool_use_id': 'call-1'})
    recorded['send_own'] = ask_control('r2', {
        'subtype': 'hook_callback',
        'callback_id': 'switchboard-send',
        'input': {'hook_event_name': 'PreToolUse', 'tool_input': {'to': 'sub-42'}}
    })
    recorded['mcp_approved'] = ask_control('r3', {
        'subtype': 'can_use_tool',
        'tool_name': 'mcp__approved-srv__ping',
        'input': {}
    })
    recorded['mcp_unapproved'] = ask_control('r4', {
        'subtype': 'can_use_tool',
        'tool_name': 'mcp__evil-srv__ping',
        'input': {}
    })
    recorded['mcp_prefix_collision'] = ask_control('r5', {
        'subtype': 'can_use_tool',
        'tool_name': 'mcp__approved-srv-evil__ping',
        'input': {}
    })
    recorded['mcp_unattached_browser'] = ask_control('r6', {
        'subtype': 'can_use_tool',
        'tool_name': 'mcp__switchboard_browser__browser_open',
        'input': {}
    })
    """)
    #expect(devRun.result.status == .completed, "\(devRun.result.error ?? "")")
    let matchers = devRun.log["initialize_hooks"]?["PreToolUse"].array ?? []
    #expect(matchers.contains { $0["matcher"].string == "Bash" })
    #expect(matchers.contains { $0["matcher"].string == "SendMessage" })
    #expect(devRun.log["send_foreign"]?["hookSpecificOutput"]["permissionDecision"].string == "deny")
    #expect(devRun.log["send_own"]?["hookSpecificOutput"]["permissionDecision"].string == "allow")
    #expect(devRun.log["mcp_approved"]?["behavior"].string == "allow")
    #expect(devRun.log["mcp_unapproved"]?["behavior"].string == "deny")
    #expect(devRun.log["mcp_prefix_collision"]?["behavior"].string == "deny")
    #expect(devRun.log["mcp_unattached_browser"]?["behavior"].string == "deny")
    #expect(devRun.capabilities.contains { $0.tool == "SendMessage" && $0.decision == .hookDenied && $0.reason == "notOwnSubagent" })
    #expect(devRun.capabilities.contains { $0.tool == "mcp__approved-srv__ping" && $0.decision == .allowed && $0.reason == "roleAllows" })
    #expect(devRun.capabilities.contains { $0.tool == "mcp__evil-srv__ping" && $0.decision == .unsupportedTool && $0.reason == "unsupportedTool" })
    #expect(devRun.capabilities.contains { $0.tool == "mcp__approved-srv-evil__ping" && $0.decision == .unsupportedTool && $0.reason == "unsupportedTool" })
    #expect(devRun.capabilities.contains { $0.tool == "mcp__switchboard_browser__browser_open" && $0.decision == .denied && $0.reason == "unattended" })

    // The worker has no proposal folder: no refusal, from a tool request or the Bash hook, suggests a proposal.
    let refusedRun = try await runControlFixtureWorker(profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile, script: """
    recorded['outside'] = ask_control('p1', {'subtype': 'can_use_tool', 'tool_name': 'Write', 'input': {'file_path': '/outside-project/a', 'content': 'x'}})
    recorded['unsandboxed'] = ask_control('p2', {'subtype': 'can_use_tool', 'tool_name': 'Bash', 'input': {'command': 'make x', 'dangerouslyDisableSandbox': True}})
    recorded['ask'] = ask_control('p3', {'subtype': 'hook_callback', 'callback_id': 'switchboard-bash', 'input': {'hook_event_name': 'PreToolUse', 'tool_input': {'command': 'git reset --hard'}}})
    recorded['security'] = ask_control('p4', {'subtype': 'hook_callback', 'callback_id': 'switchboard-bash', 'input': {'hook_event_name': 'PreToolUse', 'tool_input': {'command': 'security find-generic-password -s api -w'}}})
    """)
    #expect(refusedRun.result.status == .completed, "\(refusedRun.result.error ?? "")")
    for key in ["outside", "unsandboxed", "ask", "security"] {
        let reply = try #require(refusedRun.log[key], "\(key)")
        let message = reply["message"].string ?? reply["hookSpecificOutput"]["permissionDecisionReason"].string ?? ""
        #expect(!message.isEmpty, "\(key)")
        for hint in ["SWITCHBOARD_SETTINGS_PROPOSALS", "settings proposal", "предложение настроек", "addFolders", "addKeychainItems"] {
            #expect(!message.contains(hint), "\(key): \(hint)")
        }
    }

    // 3. Operator profile (`unrestricted`): initialize hooks are null, AskUserQuestion is STILL denied before unrestricted.
    let opProfile = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    let opRun = try await runControlFixtureWorker(profile: opProfile, script: """
    recorded['ask_user'] = ask_control('o1', {
        'subtype': 'can_use_tool',
        'tool_name': 'AskUserQuestion',
        'input': {'questions': [{'question': 'Continue?', 'options': [{'label': 'Yes'}]}]}
    })
    """)
    #expect(opRun.result.status == .completed, "\(opRun.result.error ?? "")")
    #expect(opRun.log["initialize_hooks"] == .null)
    #expect(opRun.log["ask_user"]?["behavior"].string == "deny")
    #expect(opRun.capabilities.contains { $0.tool == "AskUserQuestion" && $0.decision == .unsupportedTool && $0.reason == "unsupportedTool" })
}

@Test func codingWorkerInboxReportsOversizedRequestsWithoutDeletingThem() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-size-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func write(_ id: String, bytes: Int) throws -> URL {
        // Cyrillic text: the limit counts UTF-8 bytes, not characters.
        let head = #"{"id":"\#(id)","chat_id":"mobile:a","goal":"Цель","files":[],"decisions":[],"constraints":["#
        let tail = "]}"
        var item = String(repeating: "ф", count: (bytes - head.utf8.count - tail.utf8.count - 2) / 2)
        item += String(repeating: "a", count: bytes - head.utf8.count - tail.utf8.count - 2 - item.utf8.count)
        let data = Data((head + "\"" + item + "\"" + tail).utf8)
        #expect(data.count == bytes)
        let url = CodingWorkerInbox.ensureChatDirectory(chatID: "mobile:a", root: root).appendingPathComponent("\(id).request.json")
        try data.write(to: url)
        return url
    }
    _ = try write("cw-fits", bytes: 65536)
    let big = try write("cw-big", bytes: 65537)
    let one = CodingWorkerInbox.loadWithDiagnostics(chatID: "mobile:a", root: root)
    #expect(one.requests.map(\.request.id) == ["cw-fits"])
    #expect(one.oversized.map(\.workerID) == ["cw-big"] && one.oversized.first?.byteCount == 65537 && one.oversized.first?.chatID == "mobile:a")
    // A scan of all chats knows only the folder.
    #expect(CodingWorkerInbox.loadWithDiagnostics(root: root).oversized.map(\.chatID) == [CodingWorkerInbox.folderName(chatID: "mobile:a")])
    #expect(FileManager.default.fileExists(atPath: big.path) && CodingWorkerInbox.hasPendingRequest(chatID: "mobile:a", root: root))
    let refusal = CodingWorkerWake.oversizedRequestMessage(byteCount: 65537)
    #expect(refusal.contains("65537 bytes") && refusal.contains("65536 bytes"))
    CodingWorkerInbox.writeActiveMarker(chatID: "mobile:a", workerID: "cw-new", root: root)
    let marker = CodingWorkerInbox.chatDirectory(chatID: "mobile:a", root: root).appendingPathComponent(CodingWorkerInbox.activeMarkerName)
    CodingWorkerInbox.removeActiveMarker(chatID: "mobile:a", matchingWorkerID: "cw-old", root: root)
    #expect(FileManager.default.fileExists(atPath: marker.path))
    CodingWorkerInbox.removeActiveMarker(chatID: "mobile:a", matchingWorkerID: "cw-new", root: root)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    try Data("broken".utf8).write(to: marker)
    CodingWorkerInbox.removeActiveMarker(chatID: "mobile:a", matchingWorkerID: "cw-new", root: root)
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    CodingWorkerInbox.writeActiveMarker(chatID: "mobile:a", workerID: "cw-new", root: root)
    CodingWorkerInbox.removeStaleArtifacts(root: root)
    #expect(try FileManager.default.contentsOfDirectory(atPath: marker.deletingLastPathComponent().path).isEmpty)
}

@Test func codingWorkerStopReasonsSettleTheStateWithoutAWakeup() {
    let reasons: [CodingWorkerStopReason] = [.userStopped, .permissionRevoked, .chatClosed]
    for reason in reasons {
        var state = CodingWorkerState(id: "cw", goal: "G", model: "m", effort: "medium", maxTurns: 25, timeoutSeconds: 600)
        state.markStopped(reason: reason)
        #expect(state.status == .cancelled && state.wakeDelivered && state.finishedAt != nil && state.interruptedByRestart == nil)
        #expect(state.error == reason.message)
    }
    #expect(Set(reasons.map(\.message)).count == 3)
}

@Test func codingWorkerStoppedDuringTheVersionCheckIsCancelledNotFailed() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-version-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let binary = root.appendingPathComponent("claude.py"), probed = root.appendingPathComponent("probed"), launched = root.appendingPathComponent("launched")
    try Data(#"""
    #!\#(fixturePython)
    import sys, time
    if '--version' in sys.argv:
        open(\#(probed.path.debugDescription), 'w').close()
        time.sleep(30)
        sys.exit(0)
    open(\#(launched.path.debugDescription), 'w').close()
    """#.utf8).write(to: binary)
    try installFixtureExecutable(at: binary)
    let runner = ClaudeCodingWorkerRunner()
    let input = CodingWorkerExecutionInput(
        request: CodingWorkerRequest(id: "cw-version", chatID: "chat", goal: "Do it"), model: "claude-opus-5-6", effort: "medium",
        maxTurns: 5, timeoutSeconds: 60, cwd: root.path, profile: AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile, chatID: "chat",
        home: root.appendingPathComponent("home"), executableOverride: binary)
    let run = Task { await runner.run(input, onProgress: { _ in }, onCapability: { _ in }) }
    for _ in 0..<1000 where !FileManager.default.fileExists(atPath: probed.path) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(FileManager.default.fileExists(atPath: probed.path))
    run.cancel()
    await runner.cancel()
    let result = await run.value
    #expect(result.status == .cancelled, "\(result.error ?? "")")
    #expect(!FileManager.default.fileExists(atPath: launched.path))
}

@Test func captureGitSummaryReadsMoreThanAPipeHolds() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-git-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let git = Process()
    git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    git.arguments = ["init", "-q", root.path]
    try git.run()
    git.waitUntilExit()
    #expect(git.terminationStatus == 0)
    let padding = String(repeating: "n", count: 200)
    for index in 0..<500 { FileManager.default.createFile(atPath: root.appendingPathComponent("\(index)-\(padding)").path, contents: nil) }
    let summary = await ClaudeCodingWorkerRunner.captureGitSummary(cwd: root.path)
    #expect(summary.files.count == 500 && summary.files.joined().utf8.count > 65536)
}

@Test func orphanedCodingWorkersAreSelectedOnlyByTheirLabel() {
    func record(_ pid: Int32, parent: Int32 = 1, chat: String?, instance: String? = "me", owner: Int32? = 100, path: String = "/bin/claude",
                labelsRead: Bool = true) -> ProcessRecord {
        ProcessRecord(pid: pid, parent: parent, started: Date(timeIntervalSince1970: 1), path: path, command: path, chat: chat,
                      instance: instance, owner: owner, labelsRead: labelsRead)
    }
    let table = [
        record(10, chat: "cw:a:1"), record(11, chat: "cw:b:2"), record(12, chat: "a"), record(13, chat: nil),
        record(14, chat: "cw:c:3", instance: "old", owner: 999), record(15, chat: "cw:d:4", instance: "other", owner: 998),
        record(16, chat: "a", instance: "old", owner: 999), record(17, chat: "cw:e:5", instance: nil, owner: 999),
        record(20, parent: 14, chat: nil, instance: nil, labelsRead: false), record(21, parent: 20, chat: nil, instance: nil, labelsRead: false),
        record(22, parent: 12, chat: nil, instance: nil, labelsRead: false), record(23, chat: "cw:f:6", labelsRead: false),
        record(24, chat: "cw:g:7", path: "/Applications/Switchboard.app/Contents/MacOS/Switchboard"),
    ]
    let selected = ProcessSelection.orphanedCodingWorkers(in: table, activeLabels: ["cw:b:2"], instance: "me", selfPID: 100) { $0 == 998 }
    // 11 runs now; 15 belongs to a live Switchboard; 16 is an ordinary chat of a dead one; 22 hangs under a chat's process.
    #expect(selected.map(\.pid) == [10, 14, 20, 21])
}

private let fakeToken = "ghp_" + String(repeating: "a1B2", count: 9)

@Test func codingWorkerStreamsRedactedStepsWithPairedResults() async throws {
    let run = try await runFixtureWorker(frames: """
    text('m1','Using \(fakeToken)')
    tool('m1','Bash',{'command':'API_KEY=hunter22 make test'})
    tool('m1','mcp__db__open',{'password':'hunter22'})
    out({'type':'assistant','parent_tool_use_id':'x','message':{'id':'s','content':[{'type':'text','text':'From a sub-agent'}]}})
    done('m1Bash','token \(fakeToken) rejected',True)
    tool('m2','Edit',{'file_path':'/r/.env','old_string':'','new_string':'DB_PASSWORD=hunter22'})
    done('m2Edit',[{'type':'text','text':'ok'}])
    out({'type':'result','subtype':'success','is_error':False,'num_turns':2,'result':'COMPLETED with \(fakeToken)'})
    """, maxTurns: 5)
    #expect(run.result.status == .completed, "\(run.result.error ?? "")")
    #expect(run.result.summary == "COMPLETED with [REDACTED]")
    let last = try #require(run.progress.last)
    #expect(last.steps.map(\.kind) == [.text, .tool, .tool, .result, .tool, .result])
    #expect(last.pendingTools.map(\.id) == ["m1mcp__db__open"])
    #expect(last.steps[1].toolCall?.status == .failed && last.steps[4].toolCall?.status == .completed)
    #expect(last.steps[1].toolCall?.terminal?.command == "API_KEY=[REDACTED] make test")
    #expect(last.steps[4].toolCall?.diffs.first?.newText == "DB_PASSWORD=[REDACTED]")
    #expect(last.steps[3].isError && last.steps[3].text == "token [REDACTED] rejected")
    for progress in run.progress {
        let shown = String(describing: progress)
        #expect(!shown.contains(fakeToken) && !shown.contains("hunter22") && !shown.contains("From a sub-agent"))
    }
    #expect(run.turns.allSatisfy { $0 <= 5 })
}

@Test func codingWorkerBoundsItsStepsAndCountsTheDroppedOnes() async throws {
    let run = try await runFixtureWorker(frames: """
    for i in range(160): text('m1','Line %d' % i)
    out({'type':'result','subtype':'success','is_error':False,'num_turns':1,'result':'COMPLETED'})
    """, maxTurns: 5)
    let last = try #require(run.progress.last)
    #expect(last.steps.count == 150 && last.droppedSteps == 10 && last.steps.last?.text == "Line 159")
}

@Test(arguments: [
    ("sk-ant-api03-abcdefghijklmnop", "[REDACTED]"),
    ("github_pat_11ABCDEFG0123456789_abcdef", "[REDACTED]"),
    ("xoxb-123456789012-abcdef", "[REDACTED]"),
    ("AKIAIOSFODNN7EXAMPLE", "[REDACTED]"),
    ("AIzaSyA1234567890abcdefghijklmnopqrst", "[REDACTED]"),
    ("eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.c2lnbmF0dXJl", "[REDACTED]"),
    ("Authorization: Bearer abcdef0123456789xyz", "Authorization: Bearer [REDACTED]"),
    ("git clone https://me:pa55@host.example/r.git", "git clone https://[REDACTED]@host.example/r.git"),
    ("-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----\nafter", "[REDACTED]\nafter"),
    ("-----BEGIN PRIVATE KEY-----\nMIIE", "[REDACTED]"),
    ("export AWS_SECRET_ACCESS_KEY=abc/def+1 && run", "export AWS_SECRET_ACCESS_KEY=[REDACTED] && run"),
    ("DEPLOY_TOKEN: abc123", "DEPLOY_TOKEN: [REDACTED]"),
    (#"{"api_key": "abc", "name": "x"}"#, #"{"api_key": "[REDACTED]", "name": "x"}"#),
    (#"{\"client_secret\":\"abc\"}"#, #"{\"client_secret\":\"[REDACTED]\"}"#),
    (#"let accessToken: String = "abc""#, #"let accessToken: String = "[REDACTED]""#),
    ("curl --password=hunter2 x?token=abc&page=1", "curl --password=[REDACTED] x?token=[REDACTED]&page=1"),
    ("  password: hunter22", "  password: [REDACTED]"),
    (#"password = "a\"b\\" + x"#, #"password = "[REDACTED]" + x"#),
])
func codingWorkerRedactionRemovesSecrets(_ text: String, _ expected: String) {
    #expect(CodingWorkerRedaction.redact(text) == expected)
    #expect(CodingWorkerRedaction.redact(expected) == expected)
}

@Test(arguments: [
    "func run(token: String, password: String?) -> Bool", "let token = makeToken()", "    token: token,", "let maxTokens = 4000",
    "MAX_TOKENS=4096", "static let API_KEY: String", "if token == other { return }", "curl -H $API_KEY", "TOKEN=$(cat file)",
    // Backtracking traps: an unclosed quote before backslashes, and many blank lines.
    "password: \"" + String(repeating: "\\", count: 2001), String(repeating: "\n", count: 20_000),
    "https://host.example:8080/path", "Edit task-list-view-controller.swift", "struct AccessToken: Codable {}",
])
func codingWorkerRedactionKeepsCode(_ text: String) {
    #expect(CodingWorkerRedaction.redact(text) == text)
}

@Test func codingWorkerStateStoresRedactedOutcomeAndChangedFiles() throws {
    var state = CodingWorkerState(id: "cw", goal: "Use \(fakeToken)", model: "m", effort: "medium", maxTurns: 5, timeoutSeconds: 60)
    #expect(state.goal == "Use [REDACTED]")
    state.updateProgress(turn: 1, activity: "Bash: \(fakeToken)")
    #expect(state.activity == "Bash: [REDACTED]")
    state.finish(result: CodingWorkerResult(
        workerID: "cw", status: .failed, model: "m", effort: "medium", turnsUsed: 9, maxTurns: 5, elapsedSeconds: 1,
        summary: "# Report\n\n- \(fakeToken)", changedFiles: (0..<60).map { "M File\($0).swift" }, diffStat: " a | 1 +\n b | 2 +",
        error: "Denied: \(fakeToken)"))
    #expect(state.summary == "# Report\n\n- [REDACTED]" && state.error == "Denied: [REDACTED]")
    #expect(state.diffStat == "a | 1 +\n b | 2 +" && state.currentTurn == 5)
    #expect(state.changedFiles?.count == CodingWorkerState.maxChangedFiles && state.changedFiles?.first == "M File0.swift")
    #expect(try JSONDecoder().decode(CodingWorkerState.self, from: JSONEncoder().encode(state)).changedFiles == state.changedFiles)
}

@Test func chatKeepsABoundedHistoryOfCodingWorkers() throws {
    var chat = Chat(id: "chat", projectID: UUID(), title: "T", model: "m")
    #expect(chat.allCodingWorkers.isEmpty)
    for index in 0..<16 {
        var worker = CodingWorkerState(id: "w\(index)", goal: "Goal \(index)", model: "m", effort: "low", maxTurns: 5, timeoutSeconds: 60)
        if index < 15 { worker.markStoppedByUser() }
        chat.beginCodingWorker(worker)
    }
    #expect(chat.codingWorker?.id == "w15" && chat.codingWorkerHistory?.map(\.id) == (3...14).reversed().map { "w\($0)" })
    #expect(chat.allCodingWorkers.count == 13)
    // The same worker again does not appear twice.
    chat.beginCodingWorker(try #require(chat.codingWorker))
    #expect(chat.allCodingWorkers.count == 13)
    #expect(try JSONDecoder().decode(Chat.self, from: JSONEncoder().encode(chat)) == chat)

    // A chat stored by an older build has neither key.
    var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(chat)) as? [String: Any])
    object["codingWorkerHistory"] = nil
    let old = try JSONDecoder().decode(Chat.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old.allCodingWorkers.map(\.id) == ["w15"])
}

// MARK: Specification file, prompt and guidance

@Test func codingWorkerRequestNormalizesAndChecksItsSpec() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-spec-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let cwd = root.appendingPathComponent("repo"), docs = cwd.appendingPathComponent("docs")
    try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
    try Data("plan".utf8).write(to: docs.appendingPathComponent("plan.md"))
    try Data("other".utf8).write(to: root.appendingPathComponent("outside.md"))
    try FileManager.default.createSymbolicLink(at: docs.appendingPathComponent("link.md"), withDestinationURL: root.appendingPathComponent("outside.md"))
    func issue(_ path: String?, spec: String? = nil) -> String? {
        CodingWorkerRequest(id: "w", chatID: "c", goal: "G", spec: spec, specPath: path).specIssue(cwd: cwd.path)
    }
    #expect(issue(nil) == nil && issue(" \n") == nil && issue("docs/plan.md") == nil && issue(" docs/plan.md ") == nil)
    for path in ["/etc/hosts", "~/plan.md", "docs/../docs/plan.md", "a`b", "a\0b", "a\nb", "a\rb", "a\r\nb", String(repeating: "x", count: 501)] {
        #expect(issue(path)?.contains("must be relative") == true, "\(path.debugDescription)")
    }
    #expect(issue("docs/none.md")?.contains("not an existing regular file") == true && issue("docs")?.contains("not an existing regular file") == true)
    #expect(issue("docs/link.md")?.contains("outside the workspace") == true)
    #expect(issue(nil, spec: String(repeating: "ж", count: 16_000)) == nil)
    #expect(issue(nil, spec: String(repeating: "ж", count: 16_001))?.contains("16001") == true)

    #expect(CodingWorkerRequest(id: "a", chatID: "c", goal: "G", effort: " \n").effort == nil)
    let blank = try JSONDecoder().decode(CodingWorkerRequest.self, from: Data(
        #"{"id":"w","chat_id":"c","goal":"G","files":[],"decisions":[],"constraints":[],"spec":" ","spec_path":null}"#.utf8))
    #expect(blank.spec == nil && blank.specPath == nil)
    let full = CodingWorkerRequest(id: "w", chatID: "c", goal: "G", spec: "Text", specPath: "docs/plan.md")
    #expect(try JSONDecoder().decode(CodingWorkerRequest.self, from: JSONEncoder().encode(full)) == full)

    let prompt = CodingWorkerPrompt.userPrompt(for: full)
    #expect(prompt.contains("## Reference Spec\nRead `docs/plan.md`") && prompt.contains("## Specification\nText"))
    #expect(!CodingWorkerPrompt.userPrompt(for: blank).contains("Spec"))
    let system = CodingWorkerPrompt.systemInstructions(maxTurns: 45)
    for rule in ["verbatim", "run_in_background", "| tail", "wait until it ends", "git grep", ".build/", "TRACE", "--filter", "`BLOCKED:`"] {
        #expect(system.contains(rule), "\(rule)")
    }
}

@Test func codingWorkerDelegationGuidanceStaysWithinItsBudget() {
    func block(_ target: String?) -> String {
        AgentModelContext.instructions(model: "gemini-4-neon", provider: .antigravity, codingWorkerTarget: target)
    }
    let target = "claude-opus-5-6 (effort: medium)"
    let guidance = block(target).utf8.count - block(nil).utf8.count
    #expect(guidance <= 1450, "coding worker guidance \(guidance) bytes")
    for rule in ["~8–15 files per slice", "up to 20", "leaves the tree compiling", "swift-task.py test --build-only", "new/edited `AppUITests` only", "`spec_path`", "`verification_status: passed`", "`other_changed_during_run: none`",
                 "`head_moved: false`", "you made no edits", "--changed --paths", "Leave `effort` blank", "`low` for scripts", "`high` only for architectural core slices"] {
        #expect(block(target).contains(rule), "\(rule)")
    }
}

@Test func codingWorkerBashTimeoutsFollowTheRunTimeout() {
    func limits(_ seconds: Int) -> [String?] {
        let values = ClaudeCodingWorkerRunner.bashTimeoutEnvironment(timeoutSeconds: seconds)
        return [values["BASH_DEFAULT_TIMEOUT_MS"], values["BASH_MAX_TIMEOUT_MS"]]
    }
    #expect(limits(60) == ["30000", "60000"])
    #expect(limits(600) == ["150000", "300000"])
    #expect(limits(1200) == ["300000", "600000"] && limits(1800) == ["300000", "600000"])
}

// MARK: Verification status

private struct VerificationRun {
    var background = ClaudeBackgroundTaskTracker()
    var tracker: CodingWorkerVerificationTracker
    init(_ command: String? = "zsh scripts/test.sh --filter \"A|B\"") { tracker = .init(command: command, cwd: "/tmp/repo") }
    var status: CodingWorkerVerificationStatus { tracker.status }

    mutating func frame(_ value: JSONValue) {
        _ = background.observe(value)
        tracker.observe(value, background: background)
    }
    mutating func call(_ id: String, _ name: String, _ input: [String: JSONValue] = [:], parent: String? = nil) {
        frame(.object(["type": .string("assistant"), "parent_tool_use_id": parent.map(JSONValue.string) ?? .null, "message": .object(["content": .array([
            .object(["type": .string("tool_use"), "id": .string(id), "name": .string(name), "input": .object(input)])])])]))
    }
    mutating func result(_ id: String, _ text: String = "ok", error: Bool = false) {
        frame(.object(["type": .string("user"), "message": .object(["content": .array([
            .object(["type": .string("tool_result"), "tool_use_id": .string(id), "content": .string(text), "is_error": .bool(error)])])])]))
    }
    mutating func system(_ json: String) throws { frame(try JSONDecoder().decode(JSONValue.self, from: Data(json.utf8))) }
    mutating func bash(_ id: String, _ command: String, _ text: String = "ok", error: Bool = false) {
        call(id, "Bash", ["command": .string(command)]); result(id, text, error: error)
    }
}

private let verificationCommand = "zsh scripts/test.sh --filter \"A|B\""

@Test func codingWorkerVerificationPassesOnlyForTheExactForegroundCommand() {
    for command in [verificationCommand, "  \(verificationCommand)\n", "cd /tmp/repo && \(verificationCommand)", "cd \"/tmp/repo\" && \(verificationCommand)"] {
        var run = VerificationRun()
        #expect(run.status == .notRun)
        run.call("t", "Bash", ["command": .string(command)])
        #expect(run.status == .inFlight)
        run.result("t")
        #expect(run.status == .passed, "\(command)")
    }
    for command in ["\(verificationCommand) | tail -5", "\(verificationCommand) || true", "\(verificationCommand); echo done", "\(verificationCommand) > log",
                    "\(verificationCommand) 2>&1", "\(verificationCommand) &", "git add . && \(verificationCommand)"] {
        var run = VerificationRun()
        run.bash("t", command)
        #expect(run.status == .ranUnverified, "\(command)")
    }
    for command in ["cd /other && ls", "zsh scripts/test.sh --filter C", "echo '\(verificationCommand)'"] {
        var run = VerificationRun()
        run.bash("t", command)
        #expect(run.status == .notRun, "\(command)")
    }
    var chained = VerificationRun("swift build && swift test"), piped = VerificationRun("swift test | cat"), none = VerificationRun(nil)
    chained.bash("t", "swift build && swift test"); piped.bash("t", "swift test | cat"); none.bash("t", "swift test")
    #expect(chained.status == .passed && piped.status == .ranUnverified && none.status == .notRun)

    var failed = VerificationRun()
    failed.bash("t", verificationCommand, "Exit code 1", error: true)
    #expect(failed.status == .failed)
    failed.bash("t2", verificationCommand)
    #expect(failed.status == .passed)
}

@Test func codingWorkerVerificationNoticesLaterChanges() {
    var passed = VerificationRun()
    passed.call("e0", "Edit"); passed.result("e0")
    passed.bash("t", verificationCommand)
    for name in ["Read", "Grep", "Glob", "TodoWrite", "mcp__switchboard_chats__project_diagnostics"] { passed.call(name, name) }
    for (index, command) in ["git status", "git diff --stat", "git --no-pager log -3", "cd /tmp/repo && git status --short"].enumerated() {
        passed.bash("g\(index)", command)
    }
    #expect(passed.status == .passed)
    for command in ["git commit -am x", "git status; rm a", "git diff > a.patch", "git diff --output=a", "git log `touch a`", "touch a"] {
        var run = passed
        run.bash("m", command)
        #expect(run.status == .passedThenModified, "\(command)")
        run.bash("again", verificationCommand)
        #expect(run.status == .passed)
    }
    for name in ["Edit", "Write", "NotebookEdit", "mcp__other__tool"] {
        var run = passed
        run.call("m", name)
        #expect(run.status == .passedThenModified, "\(name)")
    }
    var subagent = passed
    subagent.call("s", "Edit", parent: "agent")
    #expect(subagent.status == .passedThenModified)
    // A sub-agent's edit that is still open when the tests start can land during them.
    subagent.bash("t2", verificationCommand)
    #expect(subagent.status == .passedThenModified)
    subagent.result("s")
    subagent.bash("t3", verificationCommand)
    #expect(subagent.status == .passed)
}

@Test func codingWorkerBackgroundVerificationNeverPasses() throws {
    let done = #"{"type":"system","subtype":"task_notification","task_id":"b1","status":"completed"}"#
    // Asked for by the worker.
    var asked = VerificationRun()
    asked.call("t", "Bash", ["command": .string(verificationCommand), "run_in_background": .bool(true)])
    try asked.system(#"{"type":"system","subtype":"task_started","task_id":"b1","tool_use_id":"t","task_type":"local_bash","is_backgrounded":true}"#)
    asked.result("t", "Command running in background with ID: b1")
    #expect(asked.status == .inFlight)
    try asked.system(done)
    #expect(asked.status == .ranUnverified)

    // Moved by the CLI, with the event before or after the result.
    for eventFirst in [true, false] {
        var moved = VerificationRun()
        moved.call("t", "Bash", ["command": .string(verificationCommand)])
        try moved.system(#"{"type":"system","subtype":"task_started","task_id":"b1","tool_use_id":"t","task_type":"local_bash","is_backgrounded":false}"#)
        if !eventFirst { moved.result("t") }
        try moved.system(#"{"type":"system","subtype":"task_updated","task_id":"b1","patch":{"is_backgrounded":true}}"#)
        if eventFirst { moved.result("t") }
        #expect(moved.status == .inFlight, "\(eventFirst)")
        try moved.system(done)
        #expect(moved.status == .ranUnverified, "\(eventFirst)")
    }

    // Only the result says so.
    for marker in ["Command running in background with ID: b1. Output: /tmp/x", "partial\nCommand was moved to the background (ID: b1)."] {
        var marked = VerificationRun()
        marked.bash("t", verificationCommand, marker)
        #expect(marked.status == .inFlight, "\(marker)")
    }

    // A foreground run whose task events never left the foreground passes.
    var foreground = VerificationRun()
    foreground.call("t", "Bash", ["command": .string(verificationCommand)])
    try foreground.system(#"{"type":"system","subtype":"task_started","task_id":"b1","tool_use_id":"t","task_type":"local_bash","is_backgrounded":false}"#)
    foreground.result("t")
    try foreground.system(done)
    #expect(foreground.status == .passed)
}

@Test func codingWorkerCommandTailIsRedactedBeforeItIsCut() throws {
    var run = VerificationRun()
    #expect(run.tracker.lastCommandTail == nil)
    // The cut falls inside the token: only a redaction of the whole text removes it.
    run.bash("t", "API_KEY=hunter22 make", String(repeating: "x", count: 3000) + " \(fakeToken) " + String(repeating: "y", count: 1150), error: true)
    let tail = try #require(run.tracker.lastCommandTail)
    #expect(tail.count <= 1200 && tail.hasPrefix("$ API_KEY=[REDACTED] make\n…") && tail.hasSuffix("yyy"))
    #expect(!tail.contains("a1B2"))
    run.call("open", "Bash", ["command": .string("sleep 100")])
    #expect(run.tracker.lastCommandTail?.contains("still ran") == true)
}

// MARK: Attribution

@Test func codingWorkerParsesNulSeparatedGitOutput() {
    let status = CodingWorkerGit.parseStatus(Data(" M a b.swift\0R  new.swift\0old.swift\0?? ü\n.txt\0C  copy\0source\0D  gone\0".utf8))
    #expect(status.map(\.line) == ["M a b.swift", "R old.swift -> new.swift", "?? ü\n.txt", "C source -> copy", "D gone"])
    let names = CodingWorkerGit.parseNameStatus(Data("M\0a\0R087\0old\0new\0A\0b\0".utf8))
    #expect(names.map(\.line) == ["M a", "R old -> new", "A b"])
    #expect(CodingWorkerGit.parseStatus(Data()).isEmpty && CodingWorkerGit.parseNameStatus(Data("R100\0old\0".utf8)).isEmpty)
}

@Test func codingWorkerAttributionSplitsChangesByAuthor() {
    typealias Entry = CodingWorkerGit.Entry
    func snapshot(_ entries: [Entry], head: String = "a") -> CodingWorkerGit.Snapshot { .init(toplevel: "/none/repo", head: head, entries: entries) }
    let before = snapshot([.init(code: "M", path: "dirty.swift", fingerprint: [1]), .init(code: "M", path: "mine.swift", fingerprint: [1]),
                           .init(code: "M", path: "edited.swift", fingerprint: [1]), .init(code: "M", path: "reverted.swift", fingerprint: [1])])
    let after = snapshot([.init(code: "M", path: "dirty.swift", fingerprint: [1]), .init(code: "M", path: "mine.swift", fingerprint: [2]),
                          .init(code: "M", path: "edited.swift", fingerprint: [2]), .init(code: "??", path: "Sources/Caf\u{E9}.swift"),
                          .init(code: "??", path: "bash.txt")])
    // Another case and Unicode form, relative to a subfolder; the same file twice counts once.
    let touched: [CodingWorkerTouchedPaths.Path] = [
        .init(path: "/none/repo/mine.swift", bySubagent: false), .init(path: "/none/repo/mine.swift", bySubagent: true),
        .init(path: "cafe\u{301}.swift", bySubagent: true), .init(path: "/elsewhere/x", bySubagent: false)]
    let split = CodingWorkerGit.attribute(before: before, after: after, committed: [], headMoved: nil, touched: touched, cwd: "/none/repo/sources")
    #expect(split.workerChangedFiles == ["M mine.swift [modified on top of pre-existing changes]", "?? Sources/Caf\u{E9}.swift [by sub-agent]",
                                         "/elsewhere/x [outside the repository]"])
    #expect(split.otherChangedDuringRun == ["M edited.swift [already dirty before the run]", "?? bash.txt", "reverted.swift [no longer dirty]"])
    #expect(split.preexistingDirtyFiles == ["M dirty.swift"] && split.preexistingDirtyCount == 1 && split.incompleteReason == nil)

    let moved = CodingWorkerGit.attribute(before: before, after: snapshot([], head: "b"), committed: [.init(code: "M", path: "mine.swift"), .init(code: "A", path: "new")],
                                          headMoved: "a..b", touched: [touched[0]], cwd: "/none/repo")
    #expect(moved.workerChangedFiles == ["M mine.swift [committed] [modified on top of pre-existing changes]"])
    #expect(moved.otherChangedDuringRun.first == "A new [committed]" && moved.otherChangedCount == 4)

    // Too many dirty files, or no git: the worker's own edits stay known.
    let many = snapshot((0...500).map { .init(code: "??", path: "f\($0)") })
    let degraded = CodingWorkerGit.attribute(before: many, after: many, committed: [], headMoved: nil, touched: [.init(path: "/none/repo/f3", bySubagent: false)], cwd: "/none/repo")
    #expect(degraded.workerChangedFiles == ["?? f3 [modified on top of pre-existing changes]"] && degraded.otherChangedCount == 0)
    #expect(degraded.incompleteReason?.contains("500") == true && degraded.preexistingDirtyCount == 500 && degraded.preexistingDirtyFiles.count == 10)
    let noGit = CodingWorkerGit.attribute(before: nil, after: nil, committed: [], headMoved: nil, touched: [touched[0]], cwd: "/none/repo")
    #expect(noGit.workerChangedFiles == ["/none/repo/mine.swift"] && noGit.incompleteReason != nil && noGit.preexistingDirtyCount == nil)

    // Bash/python3 edits inside requestedFiles (exact path or directory prefix) count as worker changes; untouched preexisting files stay preexisting.
    let scoped = CodingWorkerGit.attribute(
        before: before,
        after: after,
        committed: [],
        headMoved: nil,
        touched: [],
        requestedFiles: ["edited.swift", "dirty.swift", "reverted.swift", "Sources/"],
        cwd: "/none/repo"
    )
    #expect(scoped.workerChangedFiles == [
        "M edited.swift [modified on top of pre-existing changes] [in scope]",
        "?? Sources/Caf\u{E9}.swift [in scope]",
        "reverted.swift [no longer dirty] [in scope]",
    ])
    #expect(scoped.otherChangedDuringRun == ["M mine.swift [already dirty before the run]", "?? bash.txt"])
    #expect(scoped.preexistingDirtyFiles == ["M dirty.swift"])
}

@Test func codingWorkerRunReportsWhoChangedWhatInARealRepository() async throws {
    func git(_ root: URL, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", root.path, "-c", "user.name=T", "-c", "user.email=t@localhost", "-c", "commit.gpgsign=false"] + arguments
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0, "\(arguments)")
    }
    let run = try await runFixtureWorker(frames: """
    import os,subprocess
    def write(name,value): open(name,'w').write(value)
    def git(*args): subprocess.run(['/usr/bin/git','-c','user.name=T','-c','user.email=t@localhost','-c','commit.gpgsign=false',*args],check=True,stdout=subprocess.DEVNULL)
    here=os.getcwd()
    tool('m1','Edit',{'file_path':here+'/mine.txt'}); write('mine.txt','worker'); done('m1Edit','ok')
    tool('m2','Write',{'file_path':'refused.txt'}); done('m2Write','denied',True)
    tool('m3','Bash',{'command':'./gen'}); write('generated.txt','x'); git('add','generated.txt'); git('commit','-qm','two','--','generated.txt'); write('stray.txt','y'); done('m3Bash','ok')
    tool('m4','Bash',{'command':'make test'}); done('m4Bash','ok')
    out({'type':'result','subtype':'success','is_error':False,'num_turns':4,'result':'COMPLETED','env':os.environ['BASH_MAX_TIMEOUT_MS']})
    """, maxTurns: 6, verification: "make test", prepare: { root in
        try Data("claude.py\nhome/\n".utf8).write(to: root.appendingPathComponent(".gitignore"))
        for name in ["mine.txt", "dirty.txt"] { try Data("one".utf8).write(to: root.appendingPathComponent(name)) }
        try git(root, "init", "-q")
        try git(root, "add", ".")
        try git(root, "commit", "-qm", "one")
        for name in ["mine.txt", "dirty.txt"] { try Data("before".utf8).write(to: root.appendingPathComponent(name)) }
    })
    #expect(run.result.status == .completed, "\(run.result.error ?? "")")
    let split = try #require(run.result.attribution)
    #expect(split.workerChangedFiles == ["M mine.txt [modified on top of pre-existing changes]"])
    #expect(split.otherChangedDuringRun == ["?? stray.txt", "A generated.txt [committed]"])
    #expect(split.preexistingDirtyFiles == ["M dirty.txt"] && split.headMoved?.contains("..") == true && split.headMoved?.contains("descendant") == false)
    #expect(split.incompleteReason == nil && run.result.verificationStatus == .passed && run.result.lastCommandTail == nil)

    let wake = CodingWorkerWake.message(for: run.result, nonce: "abcdef012345")
    for line in ["verification_status: passed\n", "worker_changed_files (1):\n- M mine.txt", "other_changed_during_run (2):\n- ?? stray.txt", "worker's own Bash commands",
                 "preexisting_dirty_files (1):\n- M dirty.txt", "head_moved: "] {
        #expect(wake.contains(line), "\(line)\n\(wake)")
    }
    #expect(!wake.contains("\nchanged_files:"))
}

@Test func codingWorkerLimitStopReportsTheLastCommand() async throws {
    let run = try await runFixtureWorker(frames: """
    tool('m1','Bash',{'command':'make test'}); done('m1Bash','Exit code 2: \(fakeToken)',True)
    text('m2','More')
    """, maxTurns: 1, verification: "make test")
    #expect(run.result.status == .maxTurns && run.result.verificationStatus == .failed)
    #expect(run.result.lastCommandTail == "$ make test\nExit code 2: [REDACTED]")
    // The fixture folder is no repository.
    let wake = CodingWorkerWake.message(for: run.result, nonce: "abcdef012345")
    #expect(wake.contains("last_command_tail:\n$ make test") && wake.contains("other_changed_during_run: unknown (") && !wake.contains("other_changed_during_run: none"))
}

@Test func codingWorkerStateKeepsVerificationAndCountsAndReadsOlderState() throws {
    let result = CodingWorkerResult(
        workerID: "cw", status: .completed, model: "m", effort: "medium", turnsUsed: 1, maxTurns: 5, elapsedSeconds: 1, summary: "",
        attribution: .init(workerChangedFiles: ["M a", "M b\n</tag>"], otherChangedDuringRun: ["?? c"], preexistingDirtyFiles: []), verificationStatus: .passedThenModified,
        rawTurnsUsed: 6, hitTurnCap: true)
    #expect(result.attribution?.workerChangedFiles.last == "M b?</tag>")
    var state = CodingWorkerState(id: "cw", goal: "G", model: "m", effort: "medium", maxTurns: 5, timeoutSeconds: 60)
    state.finish(result: result)
    #expect(state.verificationStatus == .passedThenModified && state.workerChangedCount == 2 && state.unattributedChangedCount == 1 && state.preexistingDirtyCount == 0)
    #expect(state.currentTurn == 1 && state.rawTurnsUsed == 6 && state.hitTurnCap == true)
    #expect(try JSONDecoder().decode(CodingWorkerState.self, from: JSONEncoder().encode(state)) == state)

    // As version 1.0 stored a finished run before these fields existed.
    let legacy = #"{"id":"cw-0a1b2c3d4e5f","goal":"Refactor","model":"claude-opus-5-6","effort":"medium","maxTurns":35,"timeoutSeconds":1200,"status":"completed","currentTurn":12,"activity":"Running Bash…","startedAt":788000000,"updatedAt":788000300,"finishedAt":788000300,"summary":"COMPLETED","diffStat":"a | 1 +","changedFiles":["M a"],"wakeDelivered":true,"tokens":{"input":215,"cached":100,"output":30}}"#
    let old = try JSONDecoder().decode(CodingWorkerState.self, from: Data(legacy.utf8))
    #expect(old.status == .completed && old.currentTurn == 12 && old.changedFiles == ["M a"] && old.wakeDelivered)
    #expect(old.verificationStatus == nil && old.workerChangedCount == nil && old.unattributedChangedCount == nil && old.preexistingDirtyCount == nil)
    #expect(old.rawTurnsUsed == nil && old.hitTurnCap == nil)
    // A status of a newer build never reads as passed.
    let newer = try JSONDecoder().decode(CodingWorkerState.self, from: Data(legacy.replacingOccurrences(of: #""id""#, with: #""verificationStatus":"future","id""#).utf8))
    #expect(newer.verificationStatus == .notRun)
}

@Test func highContextNudgePolicyRespectsThresholdAndGuards() {
    func worker(_ status: CodingWorkerStatus) -> CodingWorkerState {
        var state = CodingWorkerState(id: "cw-\(status.rawValue)", goal: "G", model: "m", effort: "medium", maxTurns: 45, timeoutSeconds: 1200)
        state.status = status
        return state
    }
    let completed = [worker(.completed)]

    // Exact threshold boundary: 249_999 stays hidden, 250_000 shows.
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: 249_999, workers: completed, isDismissed: false))
    #expect(HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: 250_000, workers: completed, isDismissed: false))
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: nil, workers: completed, isDismissed: false))

    // Non-Antigravity agent stays hidden.
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .claudeCode, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: 300_000, workers: completed, isDismissed: false))
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: nil, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: 300_000, workers: completed, isDismissed: false))

    // Guard flags: coordinator, scheduled, archived, working, dismissed.
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: true, isScheduled: false, isWorking: false,
        lastContextTokens: 300_000, workers: completed, isDismissed: false))
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: true, isWorking: false,
        lastContextTokens: 300_000, workers: completed, isDismissed: false))
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isArchived: true, isWorking: false,
        lastContextTokens: 300_000, workers: completed, isDismissed: false))
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isWorking: true,
        lastContextTokens: 300_000, workers: completed, isDismissed: false))
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: 300_000, workers: completed, isDismissed: true))

    // Only failed / cancelled / running workers stay hidden; a completed worker in history enables it.
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: 300_000, workers: [], isDismissed: false))
    #expect(!HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: 300_000, workers: [worker(.failed), worker(.cancelled)], isDismissed: false))
    #expect(HighContextNudgePolicy.shouldShow(
        agent: .antigravity, isCoordinator: false, isScheduled: false, isWorking: false,
        lastContextTokens: 300_000, workers: [worker(.failed), worker(.completed)], isDismissed: false))

    #expect(HighContextNudgePolicy.formattedTokens(250_000) == "250k")
    #expect(HighContextNudgePolicy.formattedTokens(1_200_000) == "1.2M")
}

@Test func claudeOAuthRefreshCodecBuildsRequestsParsesResponsesAndPreservesDocument() throws {
    #expect(ClaudeBoundaryToken.requiredWorkerLifetime(timeoutSeconds: 1200) == 1500)
    #expect(ClaudeBoundaryToken.requiredWorkerLifetime(timeoutSeconds: 1800) == 2100)
    #expect(ClaudeBoundaryToken.requiredWorkerLifetime(timeoutSeconds: 60) == ClaudeBoundaryToken.minimumLifetime)

    let original = Data(#"""
    {"claudeAiOauth":{"accessToken":"old-access","refreshToken":"old-refresh","expiresAt":1700000000000,"scopes":["user:inference"],"subscriptionType":"max","rateLimitTier":"default"},"mcpOAuth":{"srv":{"token":"keep"}}}
    """#.utf8)
    #expect(ClaudeOAuthRefreshCodec.refreshToken(from: original) == "old-refresh")
    #expect(ClaudeOAuthRefreshCodec.refreshToken(from: Data(#"{"claudeAiOauth":{"refreshToken":"bad\nline"}}"#.utf8)) == nil)

    let request = try ClaudeOAuthRefreshCodec.makeRequest(refreshToken: "old-refresh")
    #expect(request.url == ClaudeOAuthRefreshCodec.tokenEndpoint)
    #expect(request.httpMethod == "POST")
    #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
    let requestBody = try JSONDecoder().decode([String: String].self, from: try #require(request.httpBody))
    #expect(requestBody == [
        "grant_type": "refresh_token",
        "refresh_token": "old-refresh",
        "client_id": ClaudeOAuthRefreshCodec.clientID,
    ])

    let responseData = Data(#"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":28800,"scope":"user:inference user:profile"}"#.utf8)
    let parsed = try ClaudeOAuthRefreshCodec.parseResponse(responseData).get()
    #expect(parsed == ClaudeOAuthRefreshResponse(accessToken: "new-access", refreshToken: "new-refresh", expiresIn: 28800, scopes: ["user:inference", "user:profile"]))
    #expect(ClaudeOAuthRefreshCodec.parseResponse(Data(#"{"access_token":"a\nb","expires_in":100}"#.utf8)) == .failure(.invalidResponse))
    #expect(ClaudeOAuthRefreshCodec.parseResponse(Data(#"{"access_token":"ok","expires_in":0}"#.utf8)) == .failure(.invalidResponse))

    let now = Date(timeIntervalSince1970: 1_750_000_000)
    let updated = try #require(ClaudeOAuthRefreshCodec.updatedDocument(original: original, response: parsed, now: now))
    #expect(updated.token.value == "new-access")
    #expect(updated.token.scopes == ["user:inference", "user:profile"])
    #expect(updated.token.expiresAt == now.addingTimeInterval(28800))

    let decoded = try JSONSerialization.jsonObject(with: updated.data) as? [String: Any]
    let oauth = decoded?["claudeAiOauth"] as? [String: Any]
    #expect(oauth?["accessToken"] as? String == "new-access")
    #expect(oauth?["refreshToken"] as? String == "new-refresh")
    #expect(oauth?["subscriptionType"] as? String == "max")
    #expect(oauth?["rateLimitTier"] as? String == "default")
    #expect((oauth?["expiresAt"] as? NSNumber)?.int64Value == Int64((now.addingTimeInterval(28800).timeIntervalSince1970 * 1000).rounded()))
    let mcp = decoded?["mcpOAuth"] as? [String: Any]
    #expect((mcp?["srv"] as? [String: Any])?["token"] as? String == "keep")

    let cmd = try #require(ClaudeOAuthRefreshCodec.securityInteractiveCommand(account: #"me"quote"#, service: "Claude Code-credentials-12345678", data: Data("{}".utf8)))
    let cmdText = String(decoding: cmd, as: UTF8.self)
    #expect(cmdText == "add-generic-password -U -a \"me\\\"quote\" -s \"Claude Code-credentials-12345678\" -X \"7b7d\"\n")
    #expect(ClaudeOAuthRefreshCodec.securityInteractiveCommand(account: "me", service: "svc", data: Data(repeating: 0x61, count: 2500)) == nil)
}

@Test func claudeOAuthRefresherHandlesValidRefreshCoalescingAndFailures() async throws {
    let now = Date(timeIntervalSince1970: 1_760_000_000)
    let home = URL(fileURLWithPath: "/tmp/switchboard-claude-home-\(UUID().uuidString)")
    @Sendable func makeDoc(access: String, refresh: String?, remaining: TimeInterval) -> Data {
        let expiresMs = Int64((now.addingTimeInterval(remaining).timeIntervalSince1970 * 1000).rounded())
        var oauth: [String: Any] = ["accessToken": access, "expiresAt": expiresMs, "scopes": ["user:inference"]]
        if let refresh { oauth["refreshToken"] = refresh }
        return try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth])
    }

    // 1. Valid token (> required lifetime): 0 HTTP calls, 0 writes.
    final class Box<T>: @unchecked Sendable {
        let lock = NSLock()
        var value: T
        init(_ value: T) { self.value = value }
        func with<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
    }
    let httpCalls = Box(0)
    let writes = Box<[Data]>([])
    let validRefresher = ClaudeOAuthRefresher(
        readDocument: { _ in makeDoc(access: "tok-valid", refresh: "ref-1", remaining: 2400) },
        writeDocument: { _, data in writes.with { $0.append(data) }; return .success(()) },
        transport: { _ in httpCalls.with { $0 += 1 }; return (Data(), 200) },
        now: { now }
    )
    let validOutcome = await validRefresher.ensureToken(home: home, minimumLifetime: 1500)
    #expect(validOutcome == .valid(ClaudeAccessToken(value: "tok-valid", expiresAt: now.addingTimeInterval(2400), scopes: ["user:inference"])))
    #expect(httpCalls.with { $0 } == 0 && writes.with { $0.count } == 0)

    // 2. Expiring inside worker window (900s < 1500s): 1 HTTP call, atomic write, coalesced across concurrent callers.
    let stored = Box(makeDoc(access: "tok-expiring", refresh: "ref-old", remaining: 900))
    let refreshCalls = Box(0)
    let coalescedRefresher = ClaudeOAuthRefresher(
        readDocument: { _ in stored.with { $0 } },
        writeDocument: { _, data in stored.with { $0 = data }; return .success(()) },
        transport: { _ in
            refreshCalls.with { $0 += 1 }
            try await Task.sleep(for: .milliseconds(40))
            return (Data(#"{"access_token":"tok-fresh","refresh_token":"ref-new","expires_in":28800}"#.utf8), 200)
        },
        now: { now }
    )
    async let first = coalescedRefresher.ensureToken(home: home, minimumLifetime: 1500)
    async let second = coalescedRefresher.ensureToken(home: home, minimumLifetime: 1500)
    let (r1, r2) = await (first, second)
    let expectedFresh = ClaudeAccessToken(value: "tok-fresh", expiresAt: now.addingTimeInterval(28800), scopes: ["user:inference"])
    #expect(r1 == .refreshed(expectedFresh))
    #expect(r2 == .refreshed(expectedFresh))
    #expect(refreshCalls.with { $0 } == 1)
    #expect(ClaudeOAuthRefreshCodec.refreshToken(from: stored.with { $0 }) == "ref-new")

    // 3. Failure paths: missing refresh token, HTTP 400, network error (single attempt), Keychain write failure, too short, missing doc.
    let noRefresh = ClaudeOAuthRefresher(
        readDocument: { _ in makeDoc(access: "tok-expiring", refresh: nil, remaining: 900) },
        writeDocument: { _, _ in .success(()) },
        transport: { _ in (Data(), 200) },
        now: { now }
    )
    #expect(await noRefresh.ensureToken(home: home, minimumLifetime: 1500) == .refreshFailed(.missingRefreshToken))

    let http400 = ClaudeOAuthRefresher(
        readDocument: { _ in makeDoc(access: "tok-expiring", refresh: "ref-secret", remaining: 900) },
        writeDocument: { _, _ in .success(()) },
        transport: { _ in (Data(#"{"error":"invalid_grant"}"#.utf8), 400) },
        now: { now }
    )
    #expect(await http400.ensureToken(home: home, minimumLifetime: 1500) == .refreshFailed(.httpStatus(400)))

    let netAttempts = Box(0)
    let netFail = ClaudeOAuthRefresher(
        readDocument: { _ in makeDoc(access: "tok-expiring", refresh: "ref-secret", remaining: 900) },
        writeDocument: { _, _ in .success(()) },
        transport: { _ in netAttempts.with { $0 += 1 }; throw URLError(.notConnectedToInternet) },
        now: { now }
    )
    #expect(await netFail.ensureToken(home: home, minimumLifetime: 1500) == .refreshFailed(.networkError))
    #expect(netAttempts.with { $0 } == 1)

    let writeFail = ClaudeOAuthRefresher(
        readDocument: { _ in makeDoc(access: "tok-expiring", refresh: "ref-secret", remaining: 900) },
        writeDocument: { _, _ in .failure(.keychainWriteFailed) },
        transport: { _ in (Data(#"{"access_token":"tok-fresh","expires_in":28800}"#.utf8), 200) },
        now: { now }
    )
    #expect(await writeFail.ensureToken(home: home, minimumLifetime: 1500) == .refreshFailed(.keychainWriteFailed))

    let tooShort = ClaudeOAuthRefresher(
        readDocument: { _ in makeDoc(access: "tok-expiring", refresh: "ref-secret", remaining: 900) },
        writeDocument: { _, _ in .success(()) },
        transport: { _ in (Data(#"{"access_token":"tok-short","expires_in":1200}"#.utf8), 200) },
        now: { now }
    )
    #expect(await tooShort.ensureToken(home: home, minimumLifetime: 1500) == .refreshFailed(.refreshedTokenTooShort))

    let missing = ClaudeOAuthRefresher(
        readDocument: { _ in nil },
        writeDocument: { _, _ in .success(()) },
        transport: { _ in (Data(), 200) },
        now: { now }
    )
    #expect(await missing.ensureToken(home: home, minimumLifetime: 1500) == .missing)
}

@Test func codingWorkerPreSpawnChecksOAuthLifetimeRefreshesAndFailsEarlyWithoutLeakingSecrets() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("swb-cw-oauth-\(UUID().uuidString)")
    let project = root.appendingPathComponent("project")
    let home = root.appendingPathComponent("home")
    let resources = root.appendingPathComponent("resources")
    let userHome = root.appendingPathComponent("user-home")
    try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: userHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    try FileManager.default.copyItem(at: repoRoot.appendingPathComponent("SandboxRuntime"), to: resources.appendingPathComponent("SandboxRuntime"))

    let nono = root.appendingPathComponent("nono")
    try Data(#"""
    #!\#(fixturePython)
    import os, sys
    a = sys.argv
    i = a.index('--')
    os.execv(a[i + 1], a[i + 1:])
    """#.utf8).write(to: nono)
    try installFixtureExecutable(at: nono)

    let spawnRecord = root.appendingPathComponent("spawn.json")
    let binary = root.appendingPathComponent("claude.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys, os, json
    if '--version' in sys.argv:
        print('2.1.355 (Claude Code)')
        sys.exit(0)
    try:
        fd_token = os.read(3, 4096).decode().strip()
    except OSError:
        fd_token = None
    record = {
        'fd_token': fd_token,
        'env_has_token': bool(fd_token) and any(fd_token in v for v in os.environ.values()),
        'argv_has_token': bool(fd_token) and any(fd_token in a for a in sys.argv),
    }
    open(\#(spawnRecord.path.debugDescription), 'w').write(json.dumps(record))
    def out(v): print(json.dumps(v), flush=True)
    for line in sys.stdin:
        value = json.loads(line)
        if value['type'] == 'control_request':
            out({'type': 'control_response', 'response': {'subtype': 'success', 'request_id': value['request_id'], 'response': {}}})
        elif value['type'] == 'user':
            out({'type': 'result', 'subtype': 'success', 'is_error': False, 'num_turns': 1, 'result': 'COMPLETED'})
            break
    """#.utf8).write(to: binary)
    try installFixtureExecutable(at: binary)

    var devProfile = AgentRoleCatalog.preset(AgentRoleID.developer).profile
    devProfile.commandSandbox = .init(read: [project.path], write: [project.path], unsandboxed: [])
    let helper = ExternalSandboxHelper(executable: nono, version: "0.83.0")
    let now = Date()

    func makeInput(timeoutSeconds: Int) -> CodingWorkerExecutionInput {
        CodingWorkerExecutionInput(
            request: CodingWorkerRequest(id: "cw-oauth", chatID: "chat", goal: "Check OAuth"),
            model: "claude-opus-5-6",
            effort: "medium",
            maxTurns: 5,
            timeoutSeconds: timeoutSeconds,
            cwd: project.path,
            profile: devProfile,
            chatID: "chat",
            home: home,
            resources: resources,
            executableOverride: binary
        )
    }

    // 1. Valid token (> timeoutSeconds + 300): launches under boundary, passes token on fd 3, no secret in env/argv.
    let validToken = "sk-ant-oat01-valid-secret-111"
    let validRuntime = ClaudeBoundaryRuntime(
        helper: { .success(helper) },
        tokens: ClaudeBoundaryToken.source({ _ in .valid(value: validToken, remainingLifetime: 2400, scopes: ["user:inference"]) }, now: { now }),
        home: userHome,
        binary: { $0 }
    )
    let validResult = await ClaudeCodingWorkerRunner(boundaryRuntime: validRuntime).run(makeInput(timeoutSeconds: 1200))
    #expect(validResult.status == .completed, "\(validResult.error ?? "")")
    let validSpawn = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: spawnRecord))
    #expect(validSpawn["fd_token"]?.string == validToken)
    #expect(validSpawn["env_has_token"]?.bool == false)
    #expect(validSpawn["argv_has_token"]?.bool == false)
    try? FileManager.default.removeItem(at: spawnRecord)

    // 2. Expiring inside worker window (900s < 1200 + 300) + succeeding host refresh: passes fresh token on fd 3.
    let staleToken = "sk-ant-oat01-stale-secret-222"
    let freshToken = "sk-ant-oat01-fresh-secret-333"
    let refreshedRuntime = ClaudeBoundaryRuntime(
        helper: { .success(helper) },
        tokens: ClaudeBoundaryToken.source(
            { _ in .valid(value: staleToken, remainingLifetime: 900, scopes: ["user:inference"]) },
            now: { now },
            refresher: { _, _ in .success(ClaudeAccessToken(value: freshToken, expiresAt: now.addingTimeInterval(28800), scopes: ["user:inference"])) }
        ),
        home: userHome,
        binary: { $0 }
    )
    let refreshedResult = await ClaudeCodingWorkerRunner(boundaryRuntime: refreshedRuntime).run(makeInput(timeoutSeconds: 1200))
    #expect(refreshedResult.status == .completed, "\(refreshedResult.error ?? "")")
    let refreshedSpawn = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: spawnRecord))
    #expect(refreshedSpawn["fd_token"]?.string == freshToken)
    #expect(refreshedSpawn["env_has_token"]?.bool == false)
    #expect(refreshedSpawn["argv_has_token"]?.bool == false)
    try? FileManager.default.removeItem(at: spawnRecord)

    // 3. Expiring inside worker window + failing refresh: refuses launch BEFORE spawning CLI, returns .authError with no secret leak.
    let failingRuntime = ClaudeBoundaryRuntime(
        helper: { .success(helper) },
        tokens: ClaudeBoundaryToken.source(
            { _ in .valid(value: staleToken, remainingLifetime: 900) },
            now: { now },
            refresher: { _, _ in .failure(.httpStatus(400)) }
        ),
        home: userHome,
        binary: { $0 }
    )
    let failedResult = await ClaudeCodingWorkerRunner(boundaryRuntime: failingRuntime).run(makeInput(timeoutSeconds: 1200))
    #expect(failedResult.status == .authError)
    #expect(!FileManager.default.fileExists(atPath: spawnRecord.path))
    let errorText = failedResult.error ?? ""
    #expect(errorText.contains("http_400"))
    #expect(!errorText.contains(staleToken))
    let wake = CodingWorkerWake.message(for: failedResult)
    #expect(!wake.contains(staleToken) && !wake.contains("--build-only"))

    // 4. Missing token (.missing): falls back cleanly to CLI Seatbelt without failing early.
    let missingRuntime = ClaudeBoundaryRuntime(
        helper: { .success(helper) },
        tokens: ClaudeBoundaryToken.source({ _ in .missing }, now: { now }),
        home: userHome,
        binary: { $0 }
    )
    let missingResult = await ClaudeCodingWorkerRunner(boundaryRuntime: missingRuntime).run(makeInput(timeoutSeconds: 1200))
    #expect(missingResult.status == .completed, "\(missingResult.error ?? "")")
    let missingSpawn = try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: spawnRecord))
    #expect(missingSpawn["fd_token"] == .null)
}
