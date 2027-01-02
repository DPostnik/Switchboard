import Foundation
import Testing
import TestSupport
@testable import AppCore
@testable import ACPAdapter

private let repoRoot = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .deletingLastPathComponent()
    .deletingLastPathComponent()

private func fetchLiveTools(script: URL, arguments: [String]) throws -> [[String: Any]] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", script.path] + arguments
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
    input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: request) + Data("\n".utf8))
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
        if let reply = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
           let result = reply["result"] as? [String: Any],
           let tools = result["tools"] as? [[String: Any]] {
            return tools
        }
    }
    return []
}

private func assertBidirectionalMatch(liveTools: [[String: Any]], specs: [AntigravityToolGuidance.ToolSpec],
                                      rendered: String, allKnownTools: [String]) throws {
    let liveNames = liveTools.compactMap { $0["name"] as? String }
    let specNames = specs.map(\.tool)
    #expect(liveNames == specNames)

    let liveByName = Dictionary(uniqueKeysWithValues: liveTools.compactMap { tool -> (String, [String: Any])? in
        guard let name = tool["name"] as? String else { return nil }
        return (name, tool)
    })

    for spec in specs {
        let tool = try #require(liveByName[spec.tool], "Missing live tool \(spec.tool)")
        let schema = try #require(tool["inputSchema"] as? [String: Any])
        let liveRequired = Set((schema["required"] as? [String]) ?? [])
        #expect(liveRequired == Set(spec.required), "Required mismatch for \(spec.tool)")

        let props = (schema["properties"] as? [String: [String: Any]]) ?? [:]
        var liveEnums: [String: [String]] = [:]
        for (propName, propDef) in props {
            if let values = propDef["enum"] as? [String] {
                liveEnums[propName] = values
            }
        }
        #expect(liveEnums == spec.enums, "Enum mismatch for \(spec.tool)")

        #expect(rendered.contains(spec.tool), "Sheet missing \(spec.tool)")
    }

    let enabled = Set(specNames)
    for absent in allKnownTools where !enabled.contains(absent) {
        #expect(!rendered.contains(absent), "Sheet leaked disabled tool \(absent)")
    }
}

@Test func antigravityToolGuidanceMeetsLengthBudgetsAndOptionalParameterCoverage() throws {
    let requiredOptionals = [
        "limit", "since", "until", "project", "project_id", "agent", "offset", "archived", "scheduled",
        "events", "before", "kinds", "query", "message_chars", "tool_chars", "include_diagnostics", "view", "item",
        "start", "count", "max_chars", "category", "level", "minutes", "worktree", "steps_json", "reviewer", "effort",
        "source", "status", "details", "resolution", "replaces",
        "include_recent_runs", "prompt_max_chars", "include_hidden", "include_origins", "include_app",
        "group_by", "sort_by", "include_claude_subagents", "mode", "only_non_allowed", "reason",
    ]
    var withoutAppState = ChatDirectory.Capabilities.all
    withoutAppState.appState = false
    withoutAppState.scheduleWrite = false
    withoutAppState.codingWorker = false
    withoutAppState.chatArchive = false
    withoutAppState.autoArchiveControl = false
    withoutAppState.coldOffloadControl = false
    withoutAppState.chatControl = false
    withoutAppState.autonomySelfCheck = false
    withoutAppState.batchPool = false
    withoutAppState.settingsProposals = false
    #expect(AntigravityToolGuidance.antigravityChatDirectory(.init()) == nil)

    let baseChats = try #require(AntigravityToolGuidance.antigravityChatDirectory(withoutAppState))
    #expect(baseChats.count <= 2240, "switchboard_chats sheet without appState length \(baseChats.count) > 2240")
    #expect(!baseChats.contains("list_scheduled_jobs") && !baseChats.contains("query_capability_ledger"))
    #expect(!baseChats.contains("create_scheduled_job") && !baseChats.contains("update_scheduled_job"))
    #expect(!baseChats.contains(#""scheduled":"#))

    let chats = try #require(AntigravityToolGuidance.antigravityChatDirectory(.all))
    // Only the coordinator gets the archive and chat-control tools (including Stage D plan controls); every other chat keeps the lower ceiling.
    #expect(chats.count <= 5950, "switchboard_chats sheet .all length \(chats.count) > 5950")
    var ordinary = ChatDirectory.Capabilities.all
    ordinary.chatArchive = false
    ordinary.chatControl = false
    let ordinaryCount = try #require(AntigravityToolGuidance.antigravityChatDirectory(ordinary)).count
    #expect(ordinaryCount <= 4520, "switchboard_chats sheet of an ordinary chat length \(ordinaryCount) > 4520")
    for param in requiredOptionals {
        #expect(chats.contains(param), "switchboard_chats sheet missing optional param \(param)")
    }

    let mailRO = AntigravityToolGuidance.antigravityMail(.init(allowWrites: false))
    let mailRW = AntigravityToolGuidance.antigravityMail(.init(allowWrites: true))
    #expect(mailRO.count <= 600, "switchboard_mail RO length \(mailRO.count) > 600")
    #expect(mailRW.count <= 600, "switchboard_mail RW length \(mailRW.count) > 600")
    #expect(!mailRO.contains("mail_draft") && !mailRO.contains("mail_send"))
    #expect(mailRW.contains("mail_draft") && mailRW.contains("mail_send"))

    #expect(chats.contains("via call_mcp_tool") && chats.contains(#""spec":"","spec_path":"""#))
    // Blank, not a `low|medium|…` list: the model copied such a list as the value.
    let worker = try #require(AntigravityToolGuidance.chatDirectorySpecs(for: .all).first { $0.tool == "run_coding_worker" })
    #expect(worker.shape.contains(#""effort":"","#) && worker.enums == ["effort": ["low", "medium", "high", "xhigh", "max"]])
    #expect(chats.contains("Cheat-sheet") && mailRW.contains("Mail `switchboard_mail`"))
}

@Test func settingsProposalToolReplacesTheFileRouteOnlyWhereItIsAttached() {
    var fileRoute = ChatDirectory.Capabilities.all
    fileRoute.settingsProposals = false
    for compact in [false, true] {
        let typed = AgentAutonomy.instructions(.init(chatDirectory: .all, compactToolGuidance: compact))
        #expect(typed.contains("call `propose_settings_change` once") && !typed.contains("write one access request (settings proposal)"))
        let file = AgentAutonomy.instructions(.init(chatDirectory: fileRoute, compactToolGuidance: compact))
        #expect(!file.contains("propose_settings_change") && file.contains("`$SWITCHBOARD_SETTINGS_PROPOSALS` is set, write one access request"))
    }
}

@Test func researchSubagentNoteIsSentOnlyWithAShellUnderTheBoundary() {
    let note = AntigravityToolGuidance.antigravityResearchSubagent()
    #expect(note.contains("`research`") && note.contains("`invoke_subagent`") && note.contains(#"TypeName="self""#) && note.contains("read-only"))
    #expect(note.count <= 260)
    for (boundary, shell) in [(true, true), (true, false), (false, true)] {
        let prompt = ACPIntegration.systemPromptAppend(.init(boundary: boundary, shellEnabled: shell, browserAttached: false, userChromeAttached: false))
        #expect(prompt.contains(note) == (boundary && shell))
    }
}

@Test func chatDirectoryCheatSheetMatchesLiveServerBidirectionally() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Fake host app inside project so ChatDirectoryRuntime/server.py enables app_log + request_app_restart.
    let executable = root.appendingPathComponent("build/Switchboard.app/Contents/MacOS/Switchboard")
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
    try installFixtureExecutable(at: executable)

    let planReviewDir = root.appendingPathComponent("plan-review")
    try FileManager.default.createDirectory(at: planReviewDir, withIntermediateDirectories: true)

    let script = repoRoot.appendingPathComponent("ChatDirectoryRuntime/server.py")
    let host = ChatDirectory.HostApplication(executable: executable.path, subsystem: ChatDirectory.logSubsystem)
    let allKnown = AntigravityToolGuidance.chatDirectorySpecs(for: .all).map(\.tool)
        + AntigravityToolGuidance.chatDirectorySpecs(for: .init(assistantInvestigator: true)).map(\.tool)
    let investigator = root.appendingPathComponent("investigator")
    try HostGitReadOnlyMailbox.writeScope(.init(projectID: UUID(), projectName: "demo"), to: investigator)
    let investigatorArguments = ChatDirectory.assistantInvestigatorArguments(
        script: script.path, investigatorDir: investigator.path, snapshot: root.appendingPathComponent("snap.json").path,
        index: root.appendingPathComponent("idx.sqlite").path, root: root.path, projectPath: root.path, projectName: "demo", host: host)
    let investigatorCapabilities = ChatDirectory.Capabilities(coreChats: true, search: true, inspect: true, diagnostics: true, hostLog: true,
                                                              backlogRead: true, assistantInvestigator: true)
    // The server's command line has no flag for a tool that writes.
    #expect(Set(investigatorArguments.filter { $0.hasPrefix("--") }) == [
        "--snapshot", "--chat", "--index", "--root", "--diagnostics-project", "--language", "--host-app", "--log-subsystem", "--no-restart",
        "--backlog-project", "--backlog-project-name", "--assistant-investigator", "--max-observation-bytes"])
    #expect(!ChatDirectory.Capabilities.all.assistantInvestigator)

    let cases: [(name: String, args: [String], expected: ChatDirectory.Capabilities)] = [
        (
            "diagnostics-only",
            ChatDirectory.serverArguments(script: script.path, snapshot: nil, chat: "c1", diagnosticsProject: root.path),
            ChatDirectory.Capabilities(diagnostics: true)
        ),
        (
            "core-search-inspect",
            ChatDirectory.serverArguments(script: script.path, snapshot: root.appendingPathComponent("snap.json").path,
                                          chat: "c1", index: root.appendingPathComponent("idx.sqlite").path,
                                          root: root.path),
            ChatDirectory.Capabilities(coreChats: true, search: true, inspect: true)
        ),
        (
            "host-handoff",
            ChatDirectory.serverArguments(script: script.path, snapshot: root.appendingPathComponent("snap.json").path,
                                          chat: "c1", diagnosticsProject: root.path, host: host,
                                          handoffInbox: root.appendingPathComponent("inbox").path),
            ChatDirectory.Capabilities(coreChats: true, diagnostics: true, hostTools: true, handoff: true)
        ),
        (
            "backlog-read-only",
            ChatDirectory.serverArguments(script: script.path, snapshot: nil, chat: "c1",
                                          backlog: .init(projectPath: root.path, projectName: "demo", allowWrites: false)),
            ChatDirectory.Capabilities(backlogRead: true)
        ),
        (
            "core-search-inspect-references-suppresses-app-state",
            ChatDirectory.serverArguments(script: script.path, snapshot: root.appendingPathComponent("snap.json").path,
                                          chat: "c1", index: root.appendingPathComponent("idx.sqlite").path,
                                          root: root.path, references: root.appendingPathComponent("refs.json").path,
                                          appState: true,
                                          scheduleControl: root.appendingPathComponent("schedule-control").path),
            ChatDirectory.Capabilities(coreChats: true, search: true, inspect: true, appState: false, scheduleWrite: false)
        ),
        (
            "all-enabled-without-app-state",
            ChatDirectory.serverArguments(script: script.path, snapshot: root.appendingPathComponent("snap.json").path,
                                          chat: "c1", index: root.appendingPathComponent("idx.sqlite").path,
                                          root: root.path, diagnosticsProject: root.path, host: host,
                                          handoffInbox: root.appendingPathComponent("inbox").path,
                                          handoffPlans: root.appendingPathComponent("plans").path,
                                          crossReviewInbox: root.appendingPathComponent("cross-review-requests").path,
                                          backlog: .init(projectPath: root.path, projectName: "demo", allowWrites: true),
                                          appState: false,
                                          scheduleControl: root.appendingPathComponent("schedule-control").path,
                                          autoArchiveControlDir: root.appendingPathComponent("auto-archive-control").path,
                                          coldOffloadControlDir: root.appendingPathComponent("cold-offload-control").path,
                                          settingsProposalsDir: root.appendingPathComponent("settings-proposals").path)
                + [ChatDirectory.Flag.planReview, planReviewDir.path],
            ChatDirectory.Capabilities(coreChats: true, search: true, inspect: true,
                                       diagnostics: true, hostTools: true,
                                       handoff: true, handoffPlan: true, crossReviewStart: true,
                                       planReview: true,
                                       backlogRead: true, backlogWrite: true, appState: false, scheduleWrite: false)
        ),
        (
            "all-enabled",
            ChatDirectory.serverArguments(script: script.path, snapshot: root.appendingPathComponent("snap.json").path,
                                          chat: "c1", index: root.appendingPathComponent("idx.sqlite").path,
                                          root: root.path, diagnosticsProject: root.path, host: host,
                                          handoffInbox: root.appendingPathComponent("inbox").path,
                                          handoffPlans: root.appendingPathComponent("plans").path,
                                          crossReviewInbox: root.appendingPathComponent("cross-review-requests").path,
                                          backlog: .init(projectPath: root.path, projectName: "demo", allowWrites: true),
                                          appState: true,
                                          scheduleControl: root.appendingPathComponent("schedule-control").path,
                                          codingWorkerDir: root.appendingPathComponent("coding-worker").path,
                                          chatArchiveDir: root.appendingPathComponent("chat-archive").path,
                                          autoArchiveControlDir: root.appendingPathComponent("auto-archive-control").path,
                                          coldOffloadControlDir: root.appendingPathComponent("cold-offload-control").path,
                                          chatControl: (root.appendingPathComponent("control").path, root.appendingPathComponent("control/.token").path),
                                          autonomySelfCheckDir: root.appendingPathComponent("autonomy-self-check").path,
                                          batchPoolDir: root.appendingPathComponent("batch-pool").path,
                                          settingsProposalsDir: root.appendingPathComponent("settings-proposals").path)
                + [ChatDirectory.Flag.planReview, planReviewDir.path],
            .all
        ),
        (
            "pool-no-restart-keeps-the-self-check",
            ChatDirectory.serverArguments(script: script.path, snapshot: nil, chat: "c1", diagnosticsProject: root.path, host: host, poolNoRestart: true,
                                          autonomySelfCheckDir: root.appendingPathComponent("autonomy-self-check").path,
                                          batchPoolDir: root.appendingPathComponent("batch-pool").path),
            ChatDirectory.Capabilities(diagnostics: true, hostLog: true, autonomySelfCheck: true, batchPool: true)
        ),
        (
            "coordinator-state",
            ChatDirectory.serverArguments(script: script.path, snapshot: root.appendingPathComponent("snap.json").path, chat: "c1", root: root.path,
                                          appState: true,
                                          chatControl: (root.appendingPathComponent("control").path, root.appendingPathComponent("control/.token").path),
                                          coordinator: true),
            ChatDirectory.Capabilities(coreChats: true, inspect: true, appState: true, chatControl: true, coordinator: true)
        ),
        (
            "coordinator-without-app-state",
            ChatDirectory.serverArguments(script: script.path, snapshot: root.appendingPathComponent("snap.json").path, chat: "c1", root: root.path,
                                          coordinator: true),
            ChatDirectory.Capabilities(coreChats: true, inspect: true, coordinator: true)
        ),
        ("assistant-investigator", investigatorArguments, investigatorCapabilities),
        (
            "assistant-investigator-ignores-every-write-flag",
            ChatDirectory.serverArguments(script: script.path, snapshot: root.appendingPathComponent("snap.json").path,
                                          chat: "c1", index: root.appendingPathComponent("idx.sqlite").path,
                                          root: root.path, diagnosticsProject: root.path, host: host,
                                          handoffInbox: root.appendingPathComponent("inbox").path,
                                          handoffPlans: root.appendingPathComponent("plans").path,
                                          crossReviewInbox: root.appendingPathComponent("cross-review-requests").path,
                                          backlog: .init(projectPath: root.path, projectName: "demo", allowWrites: true),
                                          appState: true,
                                          scheduleControl: root.appendingPathComponent("schedule-control").path,
                                          codingWorkerDir: root.appendingPathComponent("coding-worker").path,
                                          chatArchiveDir: root.appendingPathComponent("chat-archive").path,
                                          autoArchiveControlDir: root.appendingPathComponent("auto-archive-control").path,
                                          chatControl: (root.appendingPathComponent("control").path, root.appendingPathComponent("control/.token").path),
                                          coordinator: true,
                                          autonomySelfCheckDir: root.appendingPathComponent("autonomy-self-check").path,
                                          batchPoolDir: root.appendingPathComponent("batch-pool").path,
                                          assistantInvestigatorDir: investigator.path)
                + [ChatDirectory.Flag.planReview, planReviewDir.path],
            investigatorCapabilities
        ),
    ]

    for testCase in cases {
        let derived = ChatDirectory.Capabilities.from(serverArguments: testCase.args)
        #expect(derived == testCase.expected, "Capabilities derivation failed for \(testCase.name)")

        let cliArgs = Array(testCase.args.dropFirst()) // drop script path
        let liveTools = try fetchLiveTools(script: script, arguments: cliArgs)
        let specs = AntigravityToolGuidance.chatDirectorySpecs(for: derived)
        let sheet = try #require(AntigravityToolGuidance.antigravityChatDirectory(derived))
        try assertBidirectionalMatch(liveTools: liveTools, specs: specs, rendered: sheet, allKnownTools: allKnown)

        let listing = liveTools.first { $0["name"] as? String == "list_chats" }?["inputSchema"] as? [String: Any]
        let offersState = (listing?["properties"] as? [String: Any])?["include_coordinator_state"] != nil
        #expect(offersState == (testCase.name == "coordinator-state") && sheet.contains("include_coordinator_state") == offersState, "\(testCase.name)")
    }
}

@Test func mailCheatSheetMatchesLiveServerBidirectionally() throws {
    let script = repoRoot.appendingPathComponent("MailRuntime/server.py")
    let allKnown = AntigravityToolGuidance.mailSpecs(for: .init(allowWrites: true)).map(\.tool)

    for allowWrites in [false, true] {
        var cliArgs = ["--socket", "/tmp/unused.sock", "--capability-file", "/tmp/unused.cap"]
        if allowWrites { cliArgs.append("--allow-writes") }
        let liveTools = try fetchLiveTools(script: script, arguments: cliArgs)
        let cap = AntigravityToolGuidance.MailCapability(allowWrites: allowWrites)
        let specs = AntigravityToolGuidance.mailSpecs(for: cap)
        let sheet = AntigravityToolGuidance.antigravityMail(cap)
        try assertBidirectionalMatch(liveTools: liveTools, specs: specs, rendered: sheet, allKnownTools: allKnown)
    }
}

@Test func memoryCheatSheetMatchesLiveServerBidirectionally() throws {
    let script = repoRoot.appendingPathComponent("FunesRuntime/server.py")
    let liveTools = try fetchLiveTools(script: script, arguments: ["--bin", "/tmp/unused", "--funes-home", "/tmp/unused-scope",
                                                                   "--hf-home", "/tmp/unused-hf", "--scope", "personal"])
    let specs = AntigravityToolGuidance.memorySpecs, sheet = AntigravityToolGuidance.antigravityMemory()
    try assertBidirectionalMatch(liveTools: liveTools, specs: specs, rendered: sheet, allKnownTools: specs.map(\.tool))
    #expect(sheet.count <= 420, "switchboard_memory sheet length \(sheet.count) > 420")
    // The server refuses unknown arguments, so every argument in a shape must exist in the live schema.
    for spec in specs {
        let tool = try #require(liveTools.first { $0["name"] as? String == spec.tool })
        let properties = try #require((tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        let json = spec.shape.dropFirst(spec.tool.count + 2).replacingOccurrences(of: "*\"", with: "\"")
        let shape = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(Set(shape.keys).isSubset(of: Set(properties.keys)), "\(spec.tool)")
    }
}

@Test func handoffPlanToolsRejectAutoAdvanceAndExtraFields() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let script = repoRoot.appendingPathComponent("ChatDirectoryRuntime/server.py")
    let args = [
        "--root", root.path,
        "--chat", "c1",
        "--handoff-inbox", root.appendingPathComponent("inbox").path,
        "--handoff-plans", root.appendingPathComponent("plans").path,
    ]
    let liveTools = try fetchLiveTools(script: script, arguments: args)
    let byName = Dictionary(uniqueKeysWithValues: liveTools.compactMap { t -> (String, [String: Any])? in
        guard let name = t["name"] as? String else { return nil }
        return (name, t)
    })
    for toolName in ["create_handoff_plan", "complete_handoff_step"] {
        let tool = try #require(byName[toolName])
        let schema = try #require(tool["inputSchema"] as? [String: Any])
        #expect(schema["additionalProperties"] as? Bool == false)
        let props = try #require(schema["properties"] as? [String: Any])
        #expect(props["auto_advance"] == nil)
        #expect(props["autoAdvance"] == nil)
        if toolName == "complete_handoff_step" {
            #expect((props["result"] as? [String: Any])?["enum"] as? [String] == ["done", "not_done"])
            #expect(schema["required"] as? [String] == ["summary"])
        }
    }

    // Also verify runtime rejection of `auto_advance` on both tools.
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", script.path] + args
    let input = Pipe(), output = Pipe()
    process.standardInput = input
    process.standardOutput = output
    try process.run()
    let calls: [[String: Any]] = [
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Plan", "auto_advance": true,
            "steps": [["project": "p", "title": "S1", "prompt": "Do"]]
        ]]],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": [
            "summary": "Done", "auto_advance": true
        ]]],
    ]
    for call in calls {
        input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: call) + Data("\n".utf8))
    }
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
    #expect(lines.count == 2)
    for line in lines {
        let reply = try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        let result = try #require(reply["result"] as? [String: Any])
        #expect(result["isError"] as? Bool == true)
    }
}
