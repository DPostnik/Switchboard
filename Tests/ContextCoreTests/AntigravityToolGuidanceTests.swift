import Foundation
import Testing
import TestSupport
@testable import ContextCore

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
                                      renderedRU: String, renderedEN: String, allKnownTools: [String]) throws {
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

        #expect(renderedRU.contains(spec.tool), "RU sheet missing \(spec.tool)")
        #expect(renderedEN.contains(spec.tool), "EN sheet missing \(spec.tool)")
    }

    let enabled = Set(specNames)
    for absent in allKnownTools where !enabled.contains(absent) {
        #expect(!renderedRU.contains(absent), "RU sheet leaked disabled tool \(absent)")
        #expect(!renderedEN.contains(absent), "EN sheet leaked disabled tool \(absent)")
    }
}

@Test func antigravityToolGuidanceMeetsLengthBudgetsAndOptionalParameterCoverage() throws {
    let requiredOptionals = [
        "limit", "since", "until", "project", "project_id", "agent", "offset", "archived", "scheduled",
        "events", "before", "kinds", "query", "message_chars",
        "start", "count", "max_chars", "category", "level", "minutes", "worktree", "steps_json", "reviewer", "effort",
        "source", "status", "details", "resolution",
        "include_recent_runs", "prompt_max_chars", "include_hidden", "include_origins",
        "group_by", "sort_by", "include_claude_subagents", "mode", "only_non_allowed", "reason",
    ]
    var withoutAppState = ChatDirectory.Capabilities.all
    withoutAppState.appState = false
    withoutAppState.scheduleWrite = false
    withoutAppState.codingWorker = false
    withoutAppState.chatArchive = false
    for lang in [AppLanguage.russian, .english] {
        #expect(AntigravityToolGuidance.antigravityChatDirectory(.init(), language: lang) == nil)

        let baseChats = try #require(AntigravityToolGuidance.antigravityChatDirectory(withoutAppState, language: lang))
        #expect(baseChats.count <= 2200, "switchboard_chats sheet without appState (\(lang)) length \(baseChats.count) > 2200")
        #expect(!baseChats.contains("list_scheduled_jobs") && !baseChats.contains("query_capability_ledger"))
        #expect(!baseChats.contains("create_scheduled_job") && !baseChats.contains("update_scheduled_job"))
        #expect(!baseChats.contains(#""scheduled":"#))

        let chats = try #require(AntigravityToolGuidance.antigravityChatDirectory(.all, language: lang))
        // Only the coordinator gets the archive tools; every other chat keeps the lower ceiling.
        #expect(chats.count <= 3950, "switchboard_chats sheet .all (\(lang)) length \(chats.count) > 3950")
        var ordinary = ChatDirectory.Capabilities.all
        ordinary.chatArchive = false
        let ordinaryCount = try #require(AntigravityToolGuidance.antigravityChatDirectory(ordinary, language: lang)).count
        #expect(ordinaryCount <= 3800, "switchboard_chats sheet of an ordinary chat (\(lang)) length \(ordinaryCount) > 3800")
        for param in requiredOptionals {
            #expect(chats.contains(param), "switchboard_chats sheet (\(lang)) missing optional param \(param)")
        }

        let mailRO = AntigravityToolGuidance.antigravityMail(.init(allowWrites: false), language: lang)
        let mailRW = AntigravityToolGuidance.antigravityMail(.init(allowWrites: true), language: lang)
        #expect(mailRO.count <= 600, "switchboard_mail RO (\(lang)) length \(mailRO.count) > 600")
        #expect(mailRW.count <= 600, "switchboard_mail RW (\(lang)) length \(mailRW.count) > 600")
        #expect(!mailRO.contains("mail_draft") && !mailRO.contains("mail_send"))
        #expect(mailRW.contains("mail_draft") && mailRW.contains("mail_send"))

        if lang == .russian {
            #expect(chats.contains("Шпаргалка") && !chats.contains("Cheat-sheet"))
            #expect(mailRW.contains("Почта") && !mailRW.contains("Mail `switchboard_mail`"))
        } else {
            #expect(chats.contains("Cheat-sheet") && !chats.contains("Шпаргалка"))
            #expect(mailRW.contains("Mail `switchboard_mail`") && !mailRW.contains("Почта"))
        }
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
                                          scheduleControl: root.appendingPathComponent("schedule-control").path)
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
                                          chatArchiveDir: root.appendingPathComponent("chat-archive").path)
                + [ChatDirectory.Flag.planReview, planReviewDir.path],
            .all
        ),
    ]

    for testCase in cases {
        let derived = ChatDirectory.Capabilities.from(serverArguments: testCase.args)
        #expect(derived == testCase.expected, "Capabilities derivation failed for \(testCase.name)")

        let cliArgs = Array(testCase.args.dropFirst()) // drop script path
        let liveTools = try fetchLiveTools(script: script, arguments: cliArgs)
        let specs = AntigravityToolGuidance.chatDirectorySpecs(for: derived)
        let ru = try #require(AntigravityToolGuidance.antigravityChatDirectory(derived, language: .russian))
        let en = try #require(AntigravityToolGuidance.antigravityChatDirectory(derived, language: .english))
        try assertBidirectionalMatch(liveTools: liveTools, specs: specs, renderedRU: ru, renderedEN: en, allKnownTools: allKnown)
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
        let ru = AntigravityToolGuidance.antigravityMail(cap, language: .russian)
        let en = AntigravityToolGuidance.antigravityMail(cap, language: .english)
        try assertBidirectionalMatch(liveTools: liveTools, specs: specs, renderedRU: ru, renderedEN: en, allKnownTools: allKnown)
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
