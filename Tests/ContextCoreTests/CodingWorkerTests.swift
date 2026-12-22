import Foundation
import Testing
import AgentContract
import ContextCore
import ClaudeAdapter

@Test func codingWorkerSettingsDefaultsClampingAndProjectOverride() {
    let state = SavedState()
    let defaults = state.resolvedCodingWorker
    #expect(defaults.enabled == true)
    #expect(defaults.model == "claude-opus-5-6")
    #expect(defaults.effort == "medium")
    #expect(defaults.maxTurns == 25)
    #expect(defaults.timeoutSeconds == 600)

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

@Test func codingWorkerContextInjectedForAntigravityAndUpdatesCacheDigest() {
    for language in [AppLanguage.russian, .english] {
        let on = AgentModelContext.instructions(
            model: "gemini-4-neon",
            provider: .antigravity,
            codingWorkerTarget: "claude-opus-5-6 (effort: medium)",
            language: language
        )
        #expect(on.contains("run_coding_worker"))
        #expect(on.contains("claude-opus-5-6 (effort: medium)"))

        let subagentsOff = AgentModelContext.instructions(
            model: "gemini-4-neon",
            provider: .antigravity,
            useSubagents: false,
            codingWorkerTarget: "claude-opus-5-6 (effort: medium)",
            language: language
        )
        #expect(!subagentsOff.contains("run_coding_worker"))

        let codex = AgentModelContext.instructions(
            model: "gpt-6.2-sol",
            provider: .codex,
            codingWorkerTarget: "claude-opus-5-6 (effort: medium)",
            language: language
        )
        #expect(!codex.contains("run_coding_worker"))
    }

    var cache = AgentModelContextCache<String>()
    let first = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, codingWorkerTarget: nil, language: .english)
    #expect(first.block != nil)
    cache.complete("s1")
    let same = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, codingWorkerTarget: nil, language: .english)
    #expect(same.block == nil)
    let enabled = cache.prepare(session: "s1", model: "gemini-4-neon", provider: .antigravity, codingWorkerTarget: "claude-opus-5-6 (effort: medium)", language: .english)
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
    let wake = CodingWorkerWake.message(for: timedOut, nonce: "abcdef012345", language: .english)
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
    let rateWake = CodingWorkerWake.message(for: rateLimited, nonce: "112233445566", language: .english)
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
        #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"run_coding_worker","arguments":{"goal":"Implement X","files":["Sources/X.swift"],"max_turns":15}}}"#,
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"run_coding_worker","arguments":{"goal":"Duplicate run"}}}"#,
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"run_coding_worker","arguments":{"goal":"Bad","extra":1}}}"#,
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
    #expect(lines.count == 4)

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
}
