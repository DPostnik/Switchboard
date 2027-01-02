import Foundation
import SQLite3
import Testing
import TestSupport
import AgentContract
@testable import ClaudeAdapter
@testable import AppCore
@testable import AppUI

private let directoryServer = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("ChatDirectoryRuntime/server.py")

/// Runs the server once with the given JSON-RPC lines and returns its replies by id.
private func serve(_ requests: [[String: Any]], snapshot: URL, chat: String) throws -> [Int: [String: Any]] {
    try serve(requests, arguments: ["--snapshot", snapshot.path, "--chat", chat])
}
private func serve(_ requests: [[String: Any]], arguments: [String]) throws -> [Int: [String: Any]] {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", directoryServer.path] + arguments
    let input = Pipe(), output = Pipe()
    process.standardInput = input; process.standardOutput = output
    try process.run()
    for request in requests { input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: request) + Data("\n".utf8)) }
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    var replies: [Int: [String: Any]] = [:]
    for line in String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n") {
        if let reply = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let id = reply["id"] as? Int { replies[id] = reply }
    }
    return replies
}
private func text(_ reply: [String: Any]?) -> [String: Any] {
    let content = ((reply?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    return (try? JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any]) ?? [:]
}

@Test func chatDirectoryServerListsAndReadsTheSnapshot() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent(ChatDirectory.fileName)
    let old = Date(timeIntervalSince1970: 1_000), new = Date(timeIntervalSince1970: 2_000)
    try ChatDirectory.write(.init(generatedAt: Date(), chats: [
        .init(id: "master", title: "Master", project: "wiki", agent: "Claude", state: "idle", detail: nil, activity: nil, updated: new, messages: []),
        .init(id: "a", title: "Mail", project: "super-wiki", agent: "Claude", state: "unread", detail: "Done.", activity: nil, updated: new,
              messages: (1...10).map { .init(role: $0.isMultiple(of: 2) ? "assistant" : "user", text: "m\($0)") }),
        .init(id: "b", title: "Batch", project: "super-wiki", agent: "Codex", state: "needs-approval", detail: "Action required: Bash", activity: nil, updated: old, messages: []),
        .init(id: "c", title: "Build", project: "switchboard", agent: "Codex", state: "working", detail: nil, activity: "Bash", updated: new, messages: []),
    ]), to: file)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    let replies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]],
        ["jsonrpc": "2.0", "method": "notifications/initialized"],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/list"],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "list_chats", "arguments": [:]]],
        ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "list_chats", "arguments": ["filter": "all", "project": "SWITCH"]]],
        ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "read_chat", "arguments": ["chat_id": "a", "last_n": 3]]],
        ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "read_chat", "arguments": ["chat_id": "missing"]]],
        ["jsonrpc": "2.0", "id": 7, "method": "resources/write"],
    ], snapshot: file, chat: "master")
    #expect(((replies[2]?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["list_chats", "read_chat"])
    // Waiting chats only, most urgent first; the calling chat is left out.
    #expect((text(replies[3])["chats"] as? [[String: Any]])?.compactMap { $0["id"] as? String } == ["b", "a"])
    #expect((text(replies[4])["chats"] as? [[String: Any]])?.compactMap { $0["id"] as? String } == ["c"])
    #expect((text(replies[5])["messages"] as? [[String: Any]])?.compactMap { $0["text"] as? String } == ["m8", "m9", "m10"])
    #expect((replies[6]?["result"] as? [String: Any])?["isError"] as? Bool == true)
    #expect(replies[7]?["error"] != nil && replies.count == 7)
}

@Test func chatDirectoryIsAttachedOnlyWhenGiven() throws {
    let base = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: AgentRoleCatalog.preset(AgentRoleID.editor).profile, model: "", effort: nil)
    #expect(!base.joined(separator: " ").contains(ChatDirectory.serverName))
    let args = try ClaudeIntegration.arguments(id: UUID().uuidString, resumed: false, permissions: AgentRoleCatalog.preset(AgentRoleID.editor).profile,
                                               model: "", effort: nil, chatDirectory: ["/x/server.py", "--snapshot", "/x/s.json", "--chat", "c1"])
    let config = try #require(args.firstIndex(of: "--mcp-config").map { args[$0 + 1] })
    #expect(config.contains(#""switchboard_chats":{"args":["-I","/x/server.py","--snapshot","/x/s.json","--chat","c1"]"#))
    #expect(args.contains("mcp__switchboard_chats") && !args.contains("--safe-mode"))
    #expect(ClaudeLaunchPolicy(AgentRoleCatalog.preset(AgentRoleID.reader).profile, scheduled: false, userChromeEnabled: false)
        .permits(tool: "mcp__switchboard_chats__list_chats"))
    #expect(ChatDirectory.Message(role: "user", text: String(repeating: "x", count: 2000)).text.count == ChatDirectory.messageLimit + 1)
}

@Test @MainActor func chatDirectorySnapshotExistsForActiveChatsAndAllRolesCanRead() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    let master = Chat(session: .init(connection: .appClaude, nativeID: "m"), projectID: project.id, title: "Master", model: "claude")
    var other = Chat(session: .init(connection: .originalCodex, nativeID: "o"), projectID: project.id, title: "Other", model: "codex")
    other.unreadCompletionID = "turn:o:1"; other.recap = "Batch sent."
    model.state.projects = [project]; model.state.chats = [master, other]
    try? FileManager.default.removeItem(at: model.chatDirectoryFile)
    await model.refreshChatDirectory()
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    let snapshot = try decoder.decode(ChatDirectory.Snapshot.self, from: Data(contentsOf: model.chatDirectoryFile))
    let entry = try #require(snapshot.chats.first { $0.id == other.id })
    #expect(entry.state == "unread" && entry.detail == "Batch sent." && entry.agent == "Codex")
    let full = try #require(model.chatDirectoryArguments(for: master.id, script: directoryServer))
    #expect(full.contains("--diagnostics-project") && full.contains("--root") && full.contains("--snapshot") && full.contains("--index") && !full.contains("--references"))
    model.state.chats[0].roleID = AgentRoleID.reader
    let readerArgs = try #require(model.chatDirectoryArguments(for: master.id, script: directoryServer))
    #expect(!readerArgs.contains("--diagnostics-project") && readerArgs.contains("--root") && readerArgs.contains("--snapshot") && readerArgs.contains("--index"))
    model.state.chats[0].archived = true; model.state.chats[1].archived = true
    await model.refreshChatDirectory()
    #expect(!FileManager.default.fileExists(atPath: model.chatDirectoryFile.path))
}

/// A `metadata.sqlite` with the app's `state` table holding the given JSON values.
private func writeState(_ rows: [String: Any], to url: URL) throws {
    var db: OpaquePointer?
    #expect(sqlite3_open(url.path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    #expect(sqlite3_exec(db, "CREATE TABLE state (key TEXT PRIMARY KEY, value TEXT NOT NULL)", nil, nil, nil) == SQLITE_OK)
    for (key, value) in rows {
        var statement: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO state VALUES (?, ?)", -1, &statement, nil)
        let json = String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, key, -1, transient); sqlite3_bind_text(statement, 2, json, -1, transient)
        #expect(sqlite3_step(statement) == SQLITE_DONE)
        sqlite3_finalize(statement)
    }
}

@Test func inspectChatResolvesAnyIDAndKeepsToReferencedChats() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = UUID().uuidString, caller = UUID().uuidString, session = UUID().uuidString, turn = UUID().uuidString, project = UUID().uuidString
    let web = WebChats.prefix + UUID().uuidString.lowercased()
    try writeState([
        "app": ["projects": [["id": project, "name": "switchboard", "path": "/p"]],
                "chats": [["id": target, "title": "Files", "projectID": project, "updated": 815_741_411,
                           "nativeSession": ["nativeID": session, "connection": ["agent": "claude-code", "id": "c"]]],
                          ["id": caller, "title": "Caller", "projectID": project],
                          ["id": web, "title": "Web", "projectID": project]]],
        "timing:" + target: [turn: ["startedAt": 815_741_411, "completedAt": 815_741_495, "tokens": ["counts": ["output": 5]]]],
    ], to: root.appendingPathComponent("metadata.sqlite"))
    let folder = root.appendingPathComponent("claude/projects/-p")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let lines: [[String: Any]] = [
        ["type": "user", "timestamp": "2026-11-07T10:50:11Z", "message": ["role": "user", "content": "Build it"]],
        ["type": "assistant", "timestamp": "2026-11-07T10:51:32Z", "message": ["content": [
            ["type": "thinking", "thinking": "hidden"], ["type": "tool_use", "id": "t1", "name": "Bash", "input": ["command": "zsh build.sh"]]]]],
        ["type": "user", "timestamp": "2026-11-07T10:51:33Z", "message": ["content": [["type": "tool_result", "tool_use_id": "t1", "is_error": true, "content": "denied"]]]],
        ["type": "assistant", "isSidechain": true, "timestamp": "2026-11-07T10:51:34Z", "message": ["content": [["type": "text", "text": "sub-agent"]]]],
        ["type": "user", "timestamp": "2026-11-07T10:51:35Z", "message": ["content": "<task-notification>\n<status>failed</status>\n<summary>Build failed</summary>\n</task-notification>"]],
    ]
    try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        .write(to: folder.appendingPathComponent(session + ".jsonl"), atomically: true, encoding: .utf8)
    ChatEventLog.append(chat: target, kind: "turn", text: "Turn \(turn) finished: completed", root: root)
    ChatEventLog.append(chat: session, kind: "process", text: "Process terminated (chat ended): pid 1", root: root)
    #expect(ChatEventLog.flushSync(timeout: 1.0))
    let references = try #require(ChatReferences.file(chat: caller, root: root))
    func call(_ id: String, events: Int = 10, before: Int = 0) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "inspect_chat", "arguments": ["id": id, "events": events, "before": before]]]
    }
    let limited = ["--chat", caller, "--root", root.path, "--references", references.path]
    let refused = try serve([["jsonrpc": "2.0", "id": 1, "method": "tools/list"], call("switchboard-chat:" + target)], arguments: limited)
    // Without a snapshot or index only inspect_chat is offered, and only for chats the user named in the caller.
    #expect(((refused[1]?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["inspect_chat"])
    #expect((refused[2]?["result"] as? [String: Any])?["isError"] as? Bool == true)
    try ChatReferences.record([target], chat: caller, root: root)
    let byChat = text(try serve([call("switchboard-chat:" + target.lowercased())], arguments: limited)[2])
    #expect(byChat["chat_id"] as? String == target && byChat["matched_as"] as? String == "chat" && byChat["agent_session_id"] as? String == session)
    #expect((byChat["transcript_file"] as? String)?.hasSuffix(session + ".jsonl") == true)
    #expect((byChat["turns"] as? [[String: Any]])?.first?["seconds"] as? Int == 84)
    #expect((byChat["app_events"] as? [[String: Any]])?.compactMap { $0["kind"] as? String } == ["turn", "process"])
    let events = try #require(byChat["transcript_events"] as? [[String: Any]])
    #expect(events.compactMap { $0["kind"] as? String } == ["user", "tool_call", "tool_result", "task_notification"])
    #expect(events[2]["error"] as? Bool == true && events[3]["status"] as? String == "failed")
    #expect(text(try serve([call(session, events: 1)], arguments: limited)[2])["matched_as"] as? String == "agent session")
    let byTurn = text(try serve([call(turn, events: 2)], arguments: limited)[2])
    #expect(byTurn["matched_as"] as? String == "turn" && (byTurn["transcript_events"] as? [[String: Any]])?.count == 2)
    let paged = text(try serve([call(target, events: 1, before: 1)], arguments: limited)[2])
    #expect((paged["transcript_events"] as? [[String: Any]])?.first?["kind"] as? String == "tool_result")
    // A chat with access to all chats needs no reference.
    let open = try serve([call(target)], arguments: ["--chat", UUID().uuidString, "--root", root.path])
    #expect(text(open[2])["chat_id"] as? String == target)
    // A web client chat keeps its `web:` prefix in the ID.
    let webChat = try serve([call("switchboard-chat:" + web)], arguments: ["--chat", UUID().uuidString, "--root", root.path])
    #expect(text(webChat[2])["chat_id"] as? String == web)
}

@Test func chatReferencesAndEventsStayInTheirFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = "5985D481-7071-4F2B-AC10-84D4259F8979"
    #expect(ChatReferences.identifiers(in: "see switchboard-chat:\(id) and \(id.lowercased()), not 5985D481") == [id.lowercased()])
    #expect(ChatReferences.file(chat: "../x", root: root) == nil && ChatEventLog.file(chat: "a/b", root: root) == nil)
    #expect(try ChatReferences.record(["a", "b", "own"], chat: "own", root: root) == ["a", "b"])
    #expect(try ChatReferences.record(["b", "c"], chat: "own", root: root) == ["a", "b", "c"])
    let file = try #require(ChatReferences.file(chat: "own", root: root))
    #expect(try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600)
    for index in 0..<600 { ChatEventLog.append(chat: "own", kind: "turn", text: "event \(index) " + String(repeating: "x", count: 200), root: root) }
    let events = ChatEventLog.events(chat: "own", root: root)
    #expect(events.count <= 600 && events.count >= ChatEventLog.keep && events.last?.text.hasPrefix("event 599") == true)
    let log = try #require(ChatEventLog.file(chat: "own", root: root))
    #expect(try FileManager.default.attributesOfItem(atPath: log.path)[.posixPermissions] as? Int == 0o600)
    #expect((try FileManager.default.attributesOfItem(atPath: log.path)[.size] as? Int ?? 0) <= ChatEventLog.trimBytes + 1024)
    ChatReferences.remove(chat: "own", root: root); ChatEventLog.remove(chat: "own", root: root)
    #expect(ChatReferences.load(chat: "own", root: root).isEmpty && ChatEventLog.events(chat: "own", root: root).isEmpty)
}

@Test(arguments: [AgentConnectionID.appClaude, .originalCodex]) @MainActor func allChatsGetFullReadAccessWithoutPerChatPermission(connection: AgentConnectionID) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    let caller = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Caller", model: "claude")
    let other = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Other", model: "claude")
    model.state.projects = [project]; model.state.chats = [caller, other]
    defer { ChatReferences.remove(chat: caller.id) }
    ChatReferences.remove(chat: caller.id)
    let base = try #require(model.chatDirectoryArguments(for: caller.id, script: directoryServer))
    #expect(base.contains("--diagnostics-project") && base.contains("--root") && base.contains("--snapshot") && base.contains("--index") && !base.contains("--references"))
    model.noteChatReferences(chatID: caller.id, text: "Why did " + UUID().uuidString + " and our own " + caller.id + " stop?")
    #expect(model.chatDirectoryArguments(for: caller.id, script: directoryServer) == base)
    // Naming another chat does not change the tool scope (no worker restart needed).
    model.noteChatReferences(chatID: caller.id, text: "session " + (other.nativeSession?.nativeID ?? ""))
    #expect(ChatReferences.load(chat: caller.id) == [other.id])
    var web = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Web", model: "claude")
    web.id = WebChats.prefix + UUID().uuidString.lowercased()
    model.state.chats.append(web)
    #expect(web.startedOnWeb && !other.startedOnWeb)
    model.noteChatReferences(chatID: caller.id, text: "switchboard-chat:" + web.id)
    #expect(ChatReferences.load(chat: caller.id) == [other.id, web.id])
    var mobile = web
    mobile.id = "mobile:" + UUID().uuidString.lowercased(); mobile.nativeSession = nil
    model.state.chats.append(mobile)
    model.noteChatReferences(chatID: caller.id, text: "switchboard-chat:" + mobile.id)
    #expect(ChatReferences.load(chat: caller.id) == [other.id, web.id, mobile.id])
    #expect(model.chatDirectoryArguments(for: caller.id, script: directoryServer) == base)
}

@Test func inspectChatReturnsFullMessagesUpToMessageCharsWhileKeepingToolNoiseShort() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let target = UUID().uuidString, session = UUID().uuidString, project = UUID().uuidString
    try writeState([
        "app": ["projects": [["id": project, "name": "switchboard", "path": "/p"]],
                "chats": [["id": target, "title": "Review", "projectID": project, "updated": 815_741_411,
                           "nativeSession": ["nativeID": session, "connection": ["agent": "claude-code", "id": "c"]]]]],
    ], to: root.appendingPathComponent("metadata.sqlite"))
    let folder = root.appendingPathComponent("claude/projects/-p")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let longReply = "Heading\n\n" + String(repeating: "a", count: 5500) + "\nTAIL_MARKER"
    let longTool = String(repeating: "t", count: 900)
    let lines: [[String: Any]] = [
        ["type": "user", "timestamp": "2026-11-07T10:50:11Z", "message": ["role": "user", "content": [["type": "tool_result", "tool_use_id": "t1", "content": longTool]]]],
        ["type": "assistant", "timestamp": "2026-11-07T10:51:32Z", "message": ["content": [["type": "text", "text": longReply]]]],
    ]
    try lines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        .write(to: folder.appendingPathComponent(session + ".jsonl"), atomically: true, encoding: .utf8)
    let args = ["--chat", UUID().uuidString, "--root", root.path]
    let replies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "inspect_chat", "arguments": ["id": "switchboard-chat:" + target]]],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "inspect_chat", "arguments": ["id": "switchboard-chat:" + target, "message_chars": 10000]]],
    ], arguments: args)
    let defaultEvents = try #require(text(replies[1])["transcript_events"] as? [[String: Any]])
    #expect((defaultEvents[0]["text"] as? String)?.count == 401)
    #expect(defaultEvents[1]["truncated"] as? Bool == true && defaultEvents[1]["total_chars"] as? Int == longReply.count)
    #expect((defaultEvents[1]["text"] as? String)?.hasPrefix("Heading\n\n") == true)
    let fullEvents = try #require(text(replies[2])["transcript_events"] as? [[String: Any]])
    #expect((fullEvents[0]["text"] as? String)?.count == 401)
    #expect(fullEvents[1]["truncated"] == nil && (fullEvents[1]["text"] as? String) == longReply)
}

@Test func projectDiagnosticsRejectsExtraArgumentsAndHasNoChatAccess() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let replies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "project_diagnostics", "arguments": ["operation": "load"]]],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "project_diagnostics", "arguments": ["operation": "load", "project": "/"]]],
        ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "inspect_chat", "arguments": ["id": UUID().uuidString]]],
        ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "project_diagnostics", "arguments": ["operation": "shell"]]],
        ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "project_diagnostics", "arguments": ["operation": "preflight"]]],
        ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "project_diagnostics", "arguments": ["operation": "all"]]],
    ], arguments: ["--diagnostics-project", root.path])
    #expect(((replies[1]?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } == ["project_diagnostics"])
    #expect(text(replies[2])["cores"] as? Int != nil)
    for id in [3, 4, 5] { #expect((replies[id]?["result"] as? [String: Any])?["isError"] as? Bool == true) }
    let preflight = text(replies[6])
    #expect(preflight["operation"] as? String == "preflight")
    #expect((preflight["load"] as? [String: Any])?["cores"] as? Int != nil)
    if preflight["complete"] as? Bool == true {
        #expect((preflight["heavy_tasks"] as? [String: Any])?["total"] as? Int != nil)
    } else {
        // Under an external OS sandbox `/bin/ps` is refused; `load` still succeeds while `heavy_tasks` isolates the error.
        #expect(preflight["complete"] as? Bool == false)
        #expect((preflight["heavy_tasks"] as? [String: Any])?["error"] as? String != nil)
    }
    let all = text(replies[7])
    #expect(all["operation"] as? String == "all")
    #expect((all["load"] as? [String: Any])?["cores"] as? Int != nil)
    if all["complete"] as? Bool == true {
        #expect((all["app"] as? [String: Any])?["applications"] != nil)
    } else {
        #expect(all["complete"] as? Bool == false)
        #expect((all["app"] as? [String: Any])?["error"] as? String != nil || (all["heavy_tasks"] as? [String: Any])?["error"] as? String != nil)
    }
}

@Test(arguments: [AgentConnectionID.appClaude, .originalCodex, AgentIntegrationFactory.antigravityProfile.connection],
      [AgentRoleID.autonomyFixWorker, AgentRoleID.autonomyVideoGuideWorker]) @MainActor
func theFixWorkerControlsNeitherTheAppNorOtherChats(connection: AgentConnectionID, workerRole: String) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    var chat = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Fix", model: "")
    chat.roleID = workerRole
    model.state.projects = [project]; model.state.chats = [chat]
    defer { ChatReferences.remove(chat: chat.id) }
    let role = chat.resolvedRole(in: project, catalog: model.roleCatalog)
    let forbidden = [ChatDirectory.Flag.handoffInbox, ChatDirectory.Flag.handoffPlans, ChatDirectory.Flag.crossReviewInbox, ChatDirectory.Flag.codingWorker, ChatDirectory.Flag.appState,
                     ChatDirectory.Flag.scheduleControl, ChatDirectory.Flag.chatArchive, ChatDirectory.Flag.autoArchiveControl, ChatDirectory.Flag.coldOffloadControl, ChatDirectory.Flag.chatControl, ChatDirectory.Flag.batchPool]
    let sent = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
    for coordinator in [false, true] {
        let reserved = try #require(model.initialChatDirectoryArguments(id: chat.id, agent: connection, projectPath: root.path, permissions: role.profile(for: project),
                                                                        roleID: role.id, coordinator: coordinator, script: directoryServer))
        #expect(coordinator || reserved == sent)
        for flag in forbidden { #expect(!reserved.contains(flag), "\(flag)") }
    }
    for flag in forbidden { #expect(!sent.contains(flag), "\(flag)") }
    #expect(sent.contains(ChatDirectory.Flag.backlogAllowWrites) == (workerRole == AgentRoleID.autonomyFixWorker))
    #expect(model.memoryGrant(for: chat.id) == nil && model.initialMemoryGrant(project: project, roleID: workerRole) == nil)
    #expect(sent.contains(ChatDirectory.Flag.diagnosticsProject))
}

/// The integrator of a batch parks its result and controls nothing else.
@Test(arguments: [AgentConnectionID.appClaude, .originalCodex, AgentIntegrationFactory.antigravityProfile.connection]) @MainActor
func theBatchIntegratorOnlyParksItsResult(connection: AgentConnectionID) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data().write(to: root.appendingPathComponent("scripts/verify-project.py"))
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil), host = try fakeHostApp(in: root)
    model.hostBundle = (host.bundle, host.executable)
    var project = Project(path: root.path); project.chatRoleID = AgentRoleID.developer
    var chat = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Conflict", model: "")
    chat.roleID = AgentRoleID.autonomyBatchIntegrator; chat.batchIntegratorBatchID = "batch"
    model.state.projects = [project]; model.state.chats = [chat]
    defer { ChatReferences.remove(chat: chat.id) }
    typealias Flag = ChatDirectory.Flag
    let forbidden = [Flag.handoffInbox, Flag.handoffPlans, Flag.crossReviewInbox, Flag.planReview, Flag.chatArchive, Flag.chatControl, Flag.codingWorker,
                     Flag.appState, Flag.scheduleControl, Flag.backlogAllowWrites, Flag.autonomySelfCheck, Flag.autoArchiveControl, Flag.coldOffloadControl]
    let role = chat.resolvedRole(in: project, catalog: model.roleCatalog)
    func reserved(scheduled: Bool = false, coordinator: Bool = false) throws -> [String] {
        try #require(model.initialChatDirectoryArguments(id: chat.id, agent: connection, projectPath: root.path, projectID: project.id, projectName: project.name,
                                                         permissions: role.profile(for: project), roleID: role.id, scheduled: scheduled, coordinator: coordinator, script: directoryServer))
    }
    let sent = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
    #expect(try reserved() == sent)
    #expect(sent.contains(Flag.batchPool) && sent.contains(Flag.noRestart) && ChatDirectory.Capabilities.from(serverArguments: sent).batchPool)
    for flag in forbidden { #expect(!sent.contains(flag), "\(flag)") }
    #expect(try !reserved(scheduled: true).contains(Flag.batchPool) && !reserved(coordinator: true).contains(Flag.batchPool))
    #expect(!ChatDirectory.batchPoolAllowed(roleID: AgentRoleID.autonomyFixWorker, coordinator: false) && !ChatDirectory.autonomySelfCheckAllowed(roleID: role.id, coordinator: false))
    // A chat with the mark but a wider role still controls nothing.
    model.state.chats[0].roleID = AgentRoleID.fullOperator
    let wider = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
    #expect(wider.contains(Flag.noRestart))
    for flag in forbidden { #expect(!wider.contains(flag), "\(flag)") }
}

/// Either the worker's role or the item of the chat is enough, also when the chat has a wider role.
@Test(arguments: [AgentConnectionID.appClaude, .originalCodex, AgentIntegrationFactory.antigravityProfile.connection],
      [AgentRoleID.autonomyBacklogWorker, AgentRoleID.autonomyBacklogWorkerOffline, nil]) @MainActor
func theBacklogWorkerControlsNothingAndOnlyReadsTheBacklog(connection: AgentConnectionID, workerRole: String?) throws {
    let byRole = workerRole != nil
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("scripts"), withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("scripts/verify-project.py"))
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let host = try fakeHostApp(in: root)
    model.hostBundle = (host.bundle, host.executable)
    var project = Project(path: root.path)
    project.chatRoleID = AgentRoleID.developer
    var chat = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Item", model: "")
    chat.roleID = workerRole ?? AgentRoleID.fullOperator
    chat.autonomyBacklogItemKey = byRole ? nil : "item"
    var plain = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Plain", model: "")
    plain.roleID = AgentRoleID.fullOperator
    model.state.projects = [project]; model.state.chats = [chat, plain]
    defer { ChatReferences.remove(chat: chat.id); ChatReferences.remove(chat: plain.id) }

    typealias Flag = ChatDirectory.Flag
    let forbidden = [Flag.handoffInbox, Flag.handoffPlans, Flag.crossReviewInbox, Flag.planReview, Flag.chatArchive, Flag.chatControl, Flag.chatControlToken, Flag.codingWorker,
                     Flag.appState, Flag.scheduleControl, Flag.backlogAllowWrites, Flag.autonomySelfCheck, Flag.autoArchiveControl, Flag.coldOffloadControl, Flag.batchPool]
    let role = chat.resolvedRole(in: project, catalog: model.roleCatalog), permissions = role.profile(for: project, catalog: model.roleCatalog)
    func reserved(coordinator: Bool) throws -> [String] {
        try #require(model.initialChatDirectoryArguments(id: chat.id, agent: connection, projectPath: root.path, projectID: project.id, projectName: project.name, permissions: permissions,
                                                         roleID: role.id, coordinator: coordinator, autonomousBacklog: !byRole, script: directoryServer))
    }
    let sent = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
    #expect(try reserved(coordinator: false) == sent)
    for arguments in [sent, try reserved(coordinator: false), try reserved(coordinator: true)] {
        for flag in forbidden { #expect(!arguments.contains(flag), "\(flag)") }
        #expect(arguments.contains(Flag.noRestart) && arguments.contains(Flag.backlogProject) && arguments.contains(Flag.diagnosticsProject))
    }
    // The same rights without the mark have all of it, so the checks above prove something.
    let usual = try #require(model.chatDirectoryArguments(for: plain.id, script: directoryServer))
    for flag in [Flag.handoffInbox, Flag.handoffPlans, Flag.appState, Flag.scheduleControl, Flag.backlogAllowWrites, Flag.autonomySelfCheck, Flag.autoArchiveControl, Flag.coldOffloadControl, Flag.batchPool] { #expect(usual.contains(flag), "\(flag)") }
    #expect(!usual.contains(Flag.noRestart) && !usual.contains(Flag.poolNoRestart))
}

@Test @MainActor
func switchboardLinkedWorktreePoolChatGetsPoolNoRestart() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let worktree = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: worktree, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: worktree)
    }
    let gitDir = root.appendingPathComponent(".git/worktrees/slot-0")
    try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
    try Data("gitdir: \(gitDir.path)\n".utf8).write(to: worktree.appendingPathComponent(".git"))
    try Data("\(worktree.appendingPathComponent(".git").path)\n".utf8).write(to: gitDir.appendingPathComponent("gitdir"))
    try Data("../..\n".utf8).write(to: gitDir.appendingPathComponent("commondir"))
    let worktreeScripts = worktree.appendingPathComponent("scripts")
    try FileManager.default.createDirectory(at: worktreeScripts, withIntermediateDirectories: true)
    try Data("#!/usr/bin/env python3\n".utf8).write(to: worktreeScripts.appendingPathComponent("verify-project.py"))

    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let host = try fakeHostApp(in: root)
    model.hostBundle = (host.bundle, host.executable)
    var project = Project(path: root.path)
    project.chatRoleID = AgentRoleID.developer
    var chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Pool", model: "")
    chat.roleID = AgentRoleID.developer
    chat.worktree = ChatWorktree(path: worktree.path, branch: "switchboard/slot-0")
    model.state.projects = [project]; model.state.chats = [chat]
    defer { ChatReferences.remove(chat: chat.id) }

    typealias Flag = ChatDirectory.Flag
    let role = chat.resolvedRole(in: project, catalog: model.roleCatalog)
    let permissions = role.profile(for: project, catalog: model.roleCatalog)
    let reserved = try #require(model.initialChatDirectoryArguments(id: chat.id, agent: .appClaude, projectPath: worktree.path, projectID: project.id, projectName: project.name, permissions: permissions, roleID: role.id, script: directoryServer))
    let sent = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
    #expect(reserved == sent)
    #expect(sent.contains(Flag.poolNoRestart))
    #expect(!sent.contains(Flag.noRestart))
    #expect(sent.contains(Flag.batchPool))
    #expect(sent.contains(Flag.autonomySelfCheck))
}

@Test(arguments: [AgentConnectionID.appClaude, .originalCodex]) @MainActor
func reservedChatToolScopeMatchesItsFirstSend(connection: AgentConnectionID) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    var project = Project(path: root.path)
    project.chatRoleID = AgentRoleID.developer
    let other = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Other", model: "")
    var caller = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "New", model: "")
    caller.inheritsProjectAccess = true
    model.state.projects = [project]; model.state.chats = [other]
    defer { ChatReferences.remove(chat: caller.id) }
    let resolvedRole = caller.resolvedRole(in: project, catalog: model.roleCatalog)
    let permissions = resolvedRole.profile(for: project, addOns: caller.resolvedAddOns(in: project), sharedRoots: model.sharedRoots)
    model.noteChatReferences(chatID: caller.id, text: "Inspect switchboard-chat:" + other.id)
    let initial = try #require(model.initialChatDirectoryArguments(id: caller.id, agent: connection, projectPath: root.path, permissions: permissions, roleID: resolvedRole.id, script: directoryServer))
    model.state.chats.append(caller)
    #expect(initial == model.chatDirectoryArguments(for: caller.id, script: directoryServer))
    #expect(initial.contains("--snapshot") && initial.contains("--index") && initial.contains("--root") && !initial.contains("--references"))
    #expect(initial.contains(ChatDirectory.Flag.appState))

    #expect(!initial.contains(ChatDirectory.Flag.coordinator) && !initial.contains(ChatDirectory.Flag.maxObservationBytes))

    // The coordinator gets short defaults and the byte ceiling from the start; a scheduled run never does.
    var coordinator = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Coordinator", model: "")
    coordinator.inheritsProjectAccess = true; coordinator.coordinator = true
    model.state.chats.append(coordinator)
    let coordinatorArguments = try #require(model.chatDirectoryArguments(for: coordinator.id, script: directoryServer))
    #expect(coordinatorArguments.contains(ChatDirectory.Flag.appState) && coordinatorArguments.contains(ChatDirectory.Flag.backlogAllowWrites))
    #expect(!coordinatorArguments.contains(ChatDirectory.Flag.diagnosticsProject) && !coordinatorArguments.contains(ChatDirectory.Flag.scheduleControl))
    #expect(Array(coordinatorArguments.suffix(3)) == [ChatDirectory.Flag.coordinator, ChatDirectory.Flag.maxObservationBytes, "12000"])
    // A Reader has no diagnostics, so a scheduled run gets no server at all.
    #expect(model.chatDirectoryArguments(for: coordinator.id, scheduled: true, script: directoryServer) == nil)
    for scheduled in [false, true] {
        let reserved = try #require(model.initialChatDirectoryArguments(id: coordinator.id, agent: connection, projectPath: root.path, permissions: permissions,
                                                                        roleID: resolvedRole.id, scheduled: scheduled, coordinator: true, script: directoryServer))
        #expect(reserved.contains(ChatDirectory.Flag.coordinator) == !scheduled && reserved.contains(ChatDirectory.Flag.maxObservationBytes) == !scheduled)
    }

    // Editor chat also matches initial vs first-send scope and never receives --app-state.
    var editorChat = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Editor", model: "")
    editorChat.roleID = AgentRoleID.editor
    editorChat.inheritsProjectAccess = false
    let editorRole = editorChat.resolvedRole(in: project, catalog: model.roleCatalog)
    let editorPermissions = editorRole.profile(for: project, addOns: editorChat.resolvedAddOns(in: project), sharedRoots: model.sharedRoots)
    let initialEditor = try #require(model.initialChatDirectoryArguments(id: editorChat.id, agent: connection, projectPath: root.path, permissions: editorPermissions, roleID: editorRole.id, script: directoryServer))
    model.state.chats.append(editorChat)
    #expect(initialEditor == model.chatDirectoryArguments(for: editorChat.id, script: directoryServer))
    #expect(!initialEditor.contains(ChatDirectory.Flag.appState))
}

/// A fake running app: `<project>/build/Switchboard.app` with an executable fixture.
private func fakeHostApp(in project: URL) throws -> (bundle: URL, executable: URL) {
    let bundle = project.appendingPathComponent("build/Switchboard.app")
    let executable = bundle.appendingPathComponent("Contents/MacOS/Switchboard")
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    return (bundle, executable)
}
private func toolNames(_ reply: [String: Any]?) -> [String] {
    ((reply?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
}
private func isError(_ reply: [String: Any]?) -> Bool { (reply?["result"] as? [String: Any])?["isError"] as? Bool == true }

@Test func hostApplicationNeedsTheAppBundleInsideTheProject() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project")
    let (bundle, executable) = try fakeHostApp(in: project)
    let host = try #require(ChatDirectory.hostApplication(bundle: bundle, executable: executable, project: project.path))
    #expect(host.executable == bundle.standardizedFileURL.appendingPathComponent("Contents/MacOS/Switchboard").path)
    #expect(host.subsystem == "local.daniil.switchboard" && host.arguments.first == "--host-app")
    // Outside the project, a sibling folder with the same prefix, the root itself, not an app, no executable,
    // an executable outside the bundle: none of them is the host.
    #expect(ChatDirectory.hostApplication(bundle: bundle, executable: executable, project: root.appendingPathComponent("other").path) == nil)
    #expect(ChatDirectory.hostApplication(bundle: bundle, executable: executable, project: project.path + "-sibling") == nil)
    #expect(ChatDirectory.hostApplication(bundle: bundle, executable: executable, project: bundle.path) == nil)
    #expect(ChatDirectory.hostApplication(bundle: bundle, executable: executable, project: "/") == nil)
    #expect(ChatDirectory.hostApplication(bundle: project, executable: executable, project: root.path) == nil)
    #expect(ChatDirectory.hostApplication(bundle: bundle, executable: nil, project: project.path) == nil)
    #expect(ChatDirectory.hostApplication(bundle: bundle, executable: URL(fileURLWithPath: "/bin/sh"), project: project.path) == nil)
    #expect(ChatDirectory.hostApplication(bundle: Bundle.main.bundleURL, executable: Bundle.main.executableURL, project: project.path) == nil)
    // Only the app's arguments carry the host; without a diagnostics project nothing is passed.
    let arguments = ChatDirectory.serverArguments(script: "/s.py", snapshot: nil, chat: "c", diagnosticsProject: project.path, host: host)
    #expect(arguments.suffix(4) == ["--host-app", host.executable, "--log-subsystem", "local.daniil.switchboard"])
    let scheduled = ChatDirectory.serverArguments(script: "/s.py", snapshot: nil, chat: "c", diagnosticsProject: project.path, host: host, noRestart: true)
    #expect(scheduled == arguments + ["--no-restart"])
    let log = ChatDirectory.Capabilities.from(serverArguments: scheduled), both = ChatDirectory.Capabilities.from(serverArguments: arguments)
    #expect(log.hostLog && !log.hostRestart && !log.hostTools && both.hostLog && both.hostRestart)
    let sheet = try #require(AntigravityToolGuidance.antigravityChatDirectory(log))
    #expect(sheet.contains("app_log") && !sheet.contains("request_app_restart"))
    #expect(!ChatDirectory.serverArguments(script: "/s.py", snapshot: nil, chat: "c", root: "/r", host: host).contains("--host-app"))
}

@Test @MainActor func hostToolsReachOnlyChatsOfTheRunningAppsProject() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path), elsewhere = Project(path: root.appendingPathComponent("plugins").path)
    try FileManager.default.createDirectory(atPath: elsewhere.path, withIntermediateDirectories: true)
    let chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "App", model: "claude")
    let other = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: elsewhere.id, title: "Other", model: "claude")
    model.state.projects = [project, elsewhere]; model.state.chats = [chat, other]
    defer { ChatReferences.remove(chat: chat.id) }
    // The test runner is not an app bundle: no host tools.
    #expect(try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer)).contains("--host-app") == false)
    let (bundle, executable) = try fakeHostApp(in: root)
    model.hostBundle = (bundle: bundle, executable: Optional(executable))
    let arguments = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
    #expect(arguments.contains("--host-app") && arguments.contains("--log-subsystem") && arguments.contains(AppLog.subsystem))
    #expect(Array(arguments.drop(while: { $0 != "--chat" }).prefix(2)) == ["--chat", chat.id])
    #expect(ChatDirectory.logSubsystem == AppLog.subsystem)
    // Another project gets project_diagnostics without the host tools; a role without a shell gets neither.
    let otherArguments = try #require(model.chatDirectoryArguments(for: other.id, script: directoryServer))
    #expect(otherArguments.contains("--diagnostics-project") && !otherArguments.contains("--host-app"))
    model.state.chats[0].roleID = AgentRoleID.reader
    let readerArgs = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
    #expect(!readerArgs.contains("--diagnostics-project") && !readerArgs.contains("--host-app"))
    model.state.chats[0].roleID = nil
    // Host tools stay beside the chat directory tools.
    #expect(try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer)).contains("--host-app"))
}

@Test @MainActor func onlyInteractiveWritersOfTheRunningAppsProjectGetTheAutonomySelfCheck() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let own = root.appendingPathComponent("own"), foreign = root.appendingPathComponent("foreign")
    try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: true)
    let host = try fakeHostApp(in: own)
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    model.hostBundle = (host.bundle, host.executable)
    let project = Project(path: own.path), other = Project(path: foreign.path)
    let chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Chat", model: "")
    model.state.projects = [project, other]; model.state.chats = [chat]
    defer { ChatReferences.remove(chat: chat.id) }
    let flag = ChatDirectory.Flag.autonomySelfCheck
    /// The same answer before the first message and with every later one.
    func offered(_ role: String, in target: Project, scheduled: Bool = false) throws -> Bool {
        model.state.chats[0].projectID = target.id; model.state.chats[0].roleID = role
        let resolved = try #require(model.roleCatalog.role(role))
        let sent = model.chatDirectoryArguments(for: chat.id, scheduled: scheduled, script: directoryServer) ?? []
        let reserved = model.initialChatDirectoryArguments(id: chat.id, agent: .appClaude, projectPath: target.path, projectID: target.id, permissions: resolved.profile(for: target, catalog: model.roleCatalog),
                                                           roleID: role, scheduled: scheduled, script: directoryServer) ?? []
        #expect(sent.contains(flag) == reserved.contains(flag), "\(role)")
        #expect(ChatDirectory.Capabilities.from(serverArguments: sent).autonomySelfCheck == sent.contains(flag), "\(role)")
        return sent.contains(flag)
    }
    for role in [AgentRoleID.developer, AgentRoleID.fullOperator] {
        #expect(try offered(role, in: project), "\(role)")
        #expect(try !offered(role, in: other) && !offered(role, in: project, scheduled: true), "\(role)")
    }
    for role in [AgentRoleID.reader, AgentRoleID.editor, AgentRoleID.routineOperator] { #expect(try !offered(role, in: project), "\(role)") }
    let developer = try #require(model.roleCatalog.role(AgentRoleID.developer)).profile(for: project)
    let coordinator = try #require(model.initialChatDirectoryArguments(id: "c", agent: .appClaude, projectPath: project.path, projectID: project.id, permissions: developer,
                                                                       roleID: AgentRoleID.developer, coordinator: true, script: directoryServer))
    #expect(coordinator.contains("--host-app") && !coordinator.contains(flag))
    // The arguments themselves refuse every other combination too.
    let application = try #require(ChatDirectory.hostApplication(bundle: host.bundle, executable: host.executable, project: own.path))
    func arguments(host: ChatDirectory.HostApplication?, noRestart: Bool = false, references: String? = nil, coordinator: Bool = false) -> [String] {
        ChatDirectory.serverArguments(script: "/s.py", snapshot: nil, chat: "c", references: references, diagnosticsProject: own.path, host: host, noRestart: noRestart,
                                      coordinator: coordinator, autonomySelfCheckDir: "/check")
    }
    #expect(arguments(host: application).contains(flag))
    for refused in [arguments(host: nil), arguments(host: application, noRestart: true), arguments(host: application, references: "/r"), arguments(host: application, coordinator: true)] {
        #expect(!refused.contains(flag) && !ChatDirectory.Capabilities.from(serverArguments: refused + [flag, "/check"]).autonomySelfCheck)
    }
}

@Test func appLogAndRestartToolsNeedAValidHostAndTypedArguments() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("project"), outside = root.appendingPathComponent("outside")
    let (_, executable) = try fakeHostApp(in: project)
    let (_, foreign) = try fakeHostApp(in: outside)
    let list: [[String: Any]] = [["jsonrpc": "2.0", "id": 1, "method": "tools/list"]]
    let valid = ["--diagnostics-project", project.path, "--host-app", executable.path, "--log-subsystem", "local.daniil.switchboard"]
    #expect(toolNames(try serve(list, arguments: valid)[1]) == ["project_diagnostics", "app_log", "request_app_restart"])
    // Each invalid launch keeps project_diagnostics and drops the host tools.
    for arguments in [
        ["--diagnostics-project", project.path, "--host-app", foreign.path, "--log-subsystem", "local.daniil.switchboard"],
        ["--diagnostics-project", project.path, "--host-app", executable.path, "--log-subsystem", "local.daniil.switchboard\" OR 1"],
        ["--diagnostics-project", project.path, "--host-app", executable.path, "--log-subsystem", "Local Switchboard"],
        ["--diagnostics-project", project.path, "--host-app", executable.path],
        ["--diagnostics-project", project.path, "--host-app", "/bin/sh", "--log-subsystem", "local.daniil.switchboard"],
        ["--diagnostics-project", project.path, "--host-app", project.path + "/build/../build/Switchboard.app/Contents/MacOS/Switchboard",
         "--log-subsystem", "local.daniil.switchboard"],
        ["--diagnostics-project", project.path, "--host-app", project.appendingPathComponent("build/Switchboard.app/Contents/MacOS/Missing").path,
         "--log-subsystem", "local.daniil.switchboard"],
    ] {
        #expect(toolNames(try serve(list, arguments: arguments)[1]) == ["project_diagnostics"])
    }
    // Without a diagnostics project the host arguments offer nothing.
    #expect(toolNames(try serve(list, arguments: Array(valid.dropFirst(2)) + ["--chat", "c"])[1]).isEmpty)
    // Invalid calls fail before anything runs: extra keys, wrong types, values out of range, unknown enums, restart arguments.
    func call(_ id: Int, _ name: String, _ arguments: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "method": "tools/call", "params": ["name": name, "arguments": arguments] as [String: Any]]
    }
    let rejected = try serve([
        call(1, "app_log", ["minutes": 5, "predicate": "1 == 1"] as [String: Any]), call(2, "app_log", ["minutes": 0]), call(3, "app_log", ["minutes": 61]),
        call(4, "app_log", ["minutes": "5"]), call(5, "app_log", ["limit": 301]), call(6, "app_log", ["limit": 0]),
        call(7, "app_log", ["category": "model"]), call(8, "app_log", ["level": "error"]), call(9, "app_log", ["minutes": 5.5]),
        call(10, "app_log", ["minutes": true]), call(11, "app_log", ["category": "lifecycle\" OR 1"]), call(12, "app_log", ["command": "log show"]),
        call(13, "request_app_restart", ["force": true]), call(14, "request_app_restart", ["chat": "other"]), call(15, "app_log", "minutes=5"),
    ], arguments: valid + ["--chat", "c"])
    for id in 1...15 { #expect(isError(rejected[id]), "call \(id)") }
    // Without a valid host the tools are unknown.
    let absent = try serve([call(1, "app_log", [:]), call(2, "request_app_restart", [:])], arguments: ["--diagnostics-project", project.path])
    #expect(isError(absent[1]) && isError(absent[2]))
}

/// `app_log` accepts exactly the app's log categories; this fails when the Python list and the Swift loggers drift.
@Test func appLogCategoriesMatchTheSources() throws {
    let checkout = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let server = try String(contentsOf: directoryServer, encoding: .utf8)
    let block = try #require(server.range(of: #"LOG_CATEGORIES = \[[^\]]*\]"#, options: .regularExpression).map { String(server[$0]) })
    let quoted = try NSRegularExpression(pattern: #""([^"]+)""#)
    let python = Set(quoted.matches(in: block, range: NSRange(block.startIndex..., in: block)).compactMap { Range($0.range(at: 1), in: block).map { String(block[$0]) } })
    let logger = try NSRegularExpression(pattern: #"Logger\(subsystem: ([^,]+), category: "([^"]+)"\)"#)
    var swift = Set<String>()
    let files = FileManager.default.enumerator(at: checkout.appendingPathComponent("Sources"), includingPropertiesForKeys: nil)
    while let file = files?.nextObject() as? URL {
        guard file.pathExtension == "swift" else { continue }
        let source = try String(contentsOf: file, encoding: .utf8)
        for match in logger.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let subsystem = Range(match.range(at: 1), in: source), let category = Range(match.range(at: 2), in: source) else { continue }
            #expect(["\"local.daniil.switchboard\"", "subsystem", "AppLog.subsystem", "AppIdentity.logSubsystem"].contains(String(source[subsystem])), "\(file.lastPathComponent)")
            swift.insert(String(source[category]))
        }
    }
    #expect(swift.count > 10)
    #expect(python == swift)
}

@Test func claudeCommandInstructionsNameOnlyTheAttachedHostTools() {
    for (log, restart) in [(true, true), (true, false), (false, false)] {
        let text = ClaudeIntegration.sandboxCommandInstructions(trusted: ["swift build"], hostLog: log, hostRestart: restart)
        #expect(text.contains("`app_log`") == log && text.contains("log show") == log)
        #expect(text.contains("`request_app_restart`") == restart && text.contains("request-app-restart.sh") == restart)
        #expect(text.contains("running Switchboard app") == (log || restart) && !text.hasSuffix("\n"))
    }
}

@Test func inspectChatReadsAntigravityTranscriptAndFallsBackToSavedSnapshot() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let agChat = UUID().uuidString, agSession = UUID().uuidString.uppercased()
    let geminiChat = UUID().uuidString, geminiSession = UUID().uuidString.lowercased()
    let project = UUID().uuidString
    try writeState([
        "app": ["projects": [["id": project, "name": "super-wiki", "path": "/p"]],
                "chats": [
                    ["id": agChat, "title": "Mail clean", "projectID": project, "updated": 815_741_411,
                     "nativeSession": ["nativeID": agSession, "connection": ["agent": "antigravity", "id": "ag"]]],
                    ["id": geminiChat, "title": "Gemini", "projectID": project, "updated": 815_741_412,
                     "nativeSession": ["nativeID": geminiSession, "connection": ["agent": "gemini-cli", "id": "g"]]],
                ]],
        "transcript:" + geminiChat: [
            "items": [
                ["id": "u1", "kind": "user", "text": "Check status", "presentation": ["id": "u1", "kind": "user", "text": "Check status", "timing": ["startedAt": 815_741_400]]],
                ["id": "c1", "kind": "activity", "text": "git status", "presentation": ["id": "c1", "kind": "activity", "text": "git status", "tool": "Bash"]],
                ["id": "c1:result", "kind": "activity", "text": "exit 1", "presentation": ["id": "c1:result", "kind": "activity", "text": "exit 1", "exitCode": 1]],
                ["id": "a1", "kind": "assistant", "text": "Done.", "presentation": ["id": "a1", "kind": "assistant", "text": "Done.", "timing": ["completedAt": 815_741_412]]],
            ],
        ],
    ], to: root.appendingPathComponent("metadata.sqlite"))
    let logDir = root.appendingPathComponent("antigravity/.gemini/antigravity-cli/brain/\(agSession.lowercased())/.system_generated/logs")
    try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    let agLines: [[String: Any]] = [
        ["type": "USER_INPUT", "created_at": "2026-12-10T11:00:00Z", "content": "<USER_REQUEST>\nClean inbox\n</USER_REQUEST>\n<ADDITIONAL_METADATA>ignored</ADDITIONAL_METADATA>"],
        ["type": "PLANNER_RESPONSE", "created_at": "2026-12-10T11:00:01Z", "thinking": "hidden",
         "tool_calls": [["name": "browser_open", "args": ["url": "https://mail.google.com"]]]],
        ["type": "GENERIC", "created_at": "2026-12-10T11:00:03Z", "status": "DONE", "content": "Opened Gmail"],
        ["type": "ERROR_MESSAGE", "created_at": "2026-12-10T11:00:04Z", "error": "HTTP 503"],
        ["type": "PLANNER_RESPONSE", "created_at": "2026-12-10T11:00:05Z", "content": "Cleaned 5 messages."],
    ]
    try agLines.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }.joined(separator: "\n")
        .write(to: logDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)
    func call(_ id: String, events: Int = 20, before: Int = 0) -> [String: Any] {
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "inspect_chat", "arguments": ["id": id, "events": events, "before": before]]]
    }
    let open = ["--chat", UUID().uuidString, "--root", root.path]
    let agReply = text(try serve([call("switchboard-chat:" + agChat)], arguments: open)[2])
    #expect((agReply["transcript_file"] as? String)?.hasSuffix("/\(agSession.lowercased())/.system_generated/logs/transcript.jsonl") == true)
    let agEvents = try #require(agReply["transcript_events"] as? [[String: Any]])
    #expect(agEvents.compactMap { $0["kind"] as? String } == ["user", "tool_call", "tool_result", "error", "assistant"])
    #expect(agEvents[0]["text"] as? String == "Clean inbox")
    #expect(agEvents[1]["tool"] as? String == "browser_open")
    #expect(agEvents[4]["text"] as? String == "Cleaned 5 messages.")
    let paged = text(try serve([call(agChat, events: 2, before: 1)], arguments: open)[2])
    #expect((paged["transcript_events"] as? [[String: Any]])?.compactMap { $0["kind"] as? String } == ["tool_result", "error"])
    let geminiReply = text(try serve([call(geminiChat)], arguments: open)[2])
    #expect(geminiReply["transcript_file"] is NSNull)
    #expect((geminiReply["note"] as? String)?.contains("saved transcript snapshot") == true)
    let geminiEvents = try #require(geminiReply["transcript_events"] as? [[String: Any]])
    #expect(geminiEvents.compactMap { $0["kind"] as? String } == ["user", "tool_call", "tool_result", "assistant"])
    #expect(geminiEvents[2]["error"] as? Bool == true)
}

@Test func hostApplicationRecognizesVerifiedGitWorktreeAndRejectsForgedDotGit() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? fm.removeItem(at: root) }
    let mainRepo = root.appendingPathComponent("main-repo")
    let worktree = root.appendingPathComponent("wt-feature")
    let forged = root.appendingPathComponent("forged-project")
    let worktreeGitDir = mainRepo.appendingPathComponent(".git/worktrees/wt-feature")
    for dir in [worktreeGitDir, worktree, forged] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    let (bundle, executable) = try fakeHostApp(in: mainRepo)
    // Valid bidirectional git worktree: `<worktree>/.git` -> `<main>/.git/worktrees/wt-feature`, and back-pointer `gitdir` -> `<worktree>/.git`.
    let worktreeDotGit = worktree.appendingPathComponent(".git")
    try Data("gitdir: \(worktreeGitDir.path)\n".utf8).write(to: worktreeDotGit)
    try Data("\(worktreeDotGit.path)\n".utf8).write(to: worktreeGitDir.appendingPathComponent("gitdir"))
    try Data("../..\n".utf8).write(to: worktreeGitDir.appendingPathComponent("commondir"))
    let host = try #require(ChatDirectory.hostApplication(bundle: bundle, executable: executable, project: worktree.path))
    #expect(host.executable == bundle.standardizedFileURL.appendingPathComponent("Contents/MacOS/Switchboard").path)
    // Python server.py enforces the same bidirectional worktree check.
    let list: [[String: Any]] = [["jsonrpc": "2.0", "id": 1, "method": "tools/list"]]
    let validArgs = ["--diagnostics-project", worktree.path, "--host-app", executable.path, "--log-subsystem", "local.daniil.switchboard"]
    #expect(toolNames(try serve(list, arguments: validArgs)[1]) == ["project_diagnostics", "app_log", "request_app_restart"])
    // Forged `.git` pointing into mainRepo without a matching back-pointer is refused by both Swift and Python.
    try Data("gitdir: \(worktreeGitDir.path)\n".utf8).write(to: forged.appendingPathComponent(".git"))
    #expect(ChatDirectory.hostApplication(bundle: bundle, executable: executable, project: forged.path) == nil)
    let forgedArgs = ["--diagnostics-project", forged.path, "--host-app", executable.path, "--log-subsystem", "local.daniil.switchboard"]
    #expect(toolNames(try serve(list, arguments: forgedArgs)[1]) == ["project_diagnostics"])
}

private actor HandoffTestAgent: AgentIntegration {
    nonisolated let events: AsyncStream<AgentEvent>
    private let sink: AsyncStream<AgentEvent>.Continuation
    let connection: AgentConnectionID
    private let context: AgentContext
    private(set) var prepared: [AgentExecutionRequest] = []
    private(set) var submitted: [AgentExecutionRequest] = []

    init(connection: AgentConnectionID) {
        self.connection = connection
        self.context = AgentContext(connection: connection, accountRevision: UUID())
        (events, sink) = AsyncStream.makeStream()
    }

    private var descriptorValue: AgentDescriptor {
        AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: [.interactiveSessions],
                        permissions: AgentPermissionSupport(roleProfiles: true), routes: [.direct])
    }

    func connect(_ configuration: AgentConnectionConfiguration) async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func descriptor() async -> AgentResult<AgentDescriptor> { .success(descriptorValue) }
    func disconnect() async {}
    func observe(sessions: [AgentSessionReference]) async {}
    func account() async -> AgentResult<AgentAccountInfo> { .success(.init(authenticated: true, plan: nil)) }
    func authenticate(_ action: AgentAuthenticationAction) async -> AgentResult<AgentAuthenticationStep> { .rejected(.unsupported(.authenticationManagement)) }
    func models() async -> AgentResult<[AgentModelInfo]> { .success([.init(id: "handoff-model", displayName: "Handoff Model", efforts: ["medium"])]) }
    func limits() async -> AgentResult<AccountLimits> { .rejected(.unsupported(.accountLimits)) }
    func configure(_ tools: AgentToolConfiguration, context: AgentContext) async -> AgentResult<Void> { .rejected(.unsupported(.toolRegistration)) }
    func prepare(_ request: AgentExecutionRequest) async -> AgentResult<AgentSessionReference> {
        prepared.append(request)
        return .success(.init(connection: connection, nativeID: "native-\(prepared.count)"))
    }
    func submit(_ request: AgentExecutionRequest) async -> AgentResult<AgentExecutionHandle> {
        submitted.append(request)
        return .success(.init(context: context, requestID: request.id, session: request.session, turnID: "turn-\(submitted.count)"))
    }
    func cancel(_ execution: AgentExecutionHandle) async -> AgentResult<AgentCancellation> { .unavailable }
    func answer(_ id: UUID, session: AgentSessionReference, context: AgentContext, response: AgentInteractionResponse) async -> AgentResult<Void> { .unavailable }
    func rejectInteraction(_ id: UUID) async {}
    func history(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<[AgentHistoryTurn]> { .success([]) }
    func summarySource(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<AgentSummarySource> { .unavailable }
    func rename(_ session: AgentSessionReference, title: String, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func setArchived(_ archived: Bool, session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func delete(_ session: AgentSessionReference, context: AgentContext) async -> AgentResult<Void> { .unavailable }
    func generate(_ request: AgentGenerationRequest, environment: AgentGenerationEnvironment,
                  willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentGenerationOutput> { .unavailable }
    func cancelGeneration(_ id: UUID) async {}
}

@Test func handoffToolsListProjectsStageCardsAndEnforceBoundaries() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let snapshotFile = root.appendingPathComponent(ChatDirectory.fileName)
    let inbox = root.appendingPathComponent(HandoffProposalInbox.directoryName, isDirectory: true)
    let p1 = Project(path: root.appendingPathComponent("super-wiki").path)
    let p2 = Project(path: root.appendingPathComponent("switchboard").path)
    let sourceChat = Chat(session: .init(connection: .appClaude, nativeID: "src"), projectID: p1.id, title: "Research", model: "claude")
    try ChatDirectory.write(.init(generatedAt: Date(), chats: [
        .init(id: sourceChat.id, title: sourceChat.title, project: p1.name, agent: "Claude", state: "working", detail: nil, activity: nil, updated: Date(), messages: []),
    ], projects: [
        .init(id: p1.id.uuidString, name: p1.name),
        .init(id: p2.id.uuidString, name: p2.name),
    ]), to: snapshotFile)

    let args = ["--snapshot", snapshotFile.path, "--chat", sourceChat.id, "--handoff-inbox", inbox.path]
    let replies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "list_projects", "arguments": [:]]],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": "SWITCHBOARD", "title": "Fix handoff flow", "prompt": "Implement cross-project handoff cards.", "worktree": true
        ]]],
        ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": p1.id.uuidString, "title": "Follow-up in same repo", "prompt": "Split task 2."
        ]]],
        ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": "/etc", "title": "Raw path", "prompt": "Should fail."
        ]]],
        ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": "switchboard", "title": "   ", "prompt": "Missing title."
        ]]],
    ], arguments: args)

    #expect(toolNames(replies[1]) == ["list_chats", "read_chat", "list_projects", "prepare_handoff"])
    let listed = (text(replies[2])["projects"] as? [[String: Any]])?.compactMap { $0["name"] as? String }
    #expect(listed == [p1.name, p2.name])
    let staged = text(replies[3])
    #expect(staged["prepared"] as? Bool == true && staged["target_project"] as? String == p2.name && staged["worktree"] as? Bool == true)
    #expect(staged["parent_chat_reference"] as? String == "switchboard-chat:" + sourceChat.id)
    #expect((text(replies[4])["prepared"] as? Bool) == true)
    #expect((replies[5]?["result"] as? [String: Any])?["isError"] as? Bool == true)
    #expect((replies[6]?["result"] as? [String: Any])?["isError"] as? Bool == true)

    // HandoffProposalInbox validates, loads in order, drops invalid/traversal removals, and cleans archived authors.
    var state = SavedState()
    state.projects = [p1, p2]
    state.chats = [sourceChat]
    let loaded = HandoffProposalInbox.load(state: state, directory: inbox)
    #expect(loaded.count == 2)
    #expect(loaded[0].targetProjectID == p2.id && loaded[0].wantsWorktree && loaded[0].title == "Fix handoff flow")
    #expect(loaded[1].targetProjectID == p1.id && !loaded[1].wantsWorktree)
    #expect(!HandoffProposalInbox.remove("../" + loaded[0].id, directory: inbox))
    #expect(HandoffProposalInbox.load(state: state, directory: inbox).count == 2)

    // Both RU and EN resolved prompts always include the parent `switchboard-chat:<UUID>` link and `inspect_chat`.
    let ruPrompt = HandoffProposal.resolvedPrompt(prompt: "Do X", sourceChatID: sourceChat.id, sourceChatTitle: "Research", sourceProjectName: "super-wiki", language: .russian)
    let enPrompt = HandoffProposal.resolvedPrompt(prompt: "Do X", sourceChatID: sourceChat.id, sourceChatTitle: "Research", sourceProjectName: "super-wiki", language: .english)
    for body in [ruPrompt, enPrompt] {
        #expect(body.contains("switchboard-chat:" + sourceChat.id) && body.contains("inspect_chat") && body.hasSuffix("\n\nDo X"))
    }

    // Archiving the source chat drops its stale staged handoffs cleanly.
    state.chats[0].archived = true
    #expect(HandoffProposalInbox.load(state: state, directory: inbox).isEmpty)
}

@Test @MainActor func workspaceModelLaunchesAndDismissesStagedHandoffCardsWithParentReference() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let projectA = root.appendingPathComponent("super-wiki")
    let projectB = root.appendingPathComponent("switchboard")
    for dir in [projectA, projectB] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
    defer { try? fm.removeItem(at: root) }

    let connection = AgentIntegrationFactory.claudeProfile.connection
    let agent = HandoffTestAgent(connection: connection)
    let registration = AgentRegistration(profile: AgentIntegrationFactory.claudeProfile, integration: agent,
                                         home: root.appendingPathComponent("claude"),
                                         generationHome: root.appendingPathComponent("claude"),
                                         generationExecutable: nil)
    let model = WorkspaceModel(agents: [registration],
                          store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                          summaryResources: nil,
                          summaryHome: root.appendingPathComponent("claude"),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    try fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    model.handoffProposalDirectory = inbox
    await model.connect(connection)

    let pA = Project(path: projectA.path)
    var pB = Project(path: projectB.path)
    pB.chatRoleID = AgentRoleID.editor
    pB.hidden = true
    var pRemoved = Project(path: root.appendingPathComponent("deleted-project").path)
    pRemoved.hidden = true; pRemoved.removed = true
    var sourceChat = Chat(session: .init(connection: connection, nativeID: "parent-native"), projectID: pA.id, title: "Super-wiki research", model: "handoff-model")
    sourceChat.roleID = AgentRoleID.developer
    var searchChat = Chat(session: .init(connection: connection, nativeID: "search-native"), projectID: pA.id, title: "Search", model: "handoff-model")
    searchChat.chatSearch = true
    model.state.projects = [pA, pB, pRemoved]
    model.state.chats = [sourceChat, searchChat]
    model.projectID = pA.id
    model.chatID = sourceChat.id

    // Regular interactive chats receive --handoff-inbox; chat-search chats do not.
    let regularArgs = try #require(model.chatDirectoryArguments(for: sourceChat.id, script: directoryServer))
    #expect(regularArgs.contains("--handoff-inbox") && regularArgs.contains(inbox.path))
    let searchArgs = try #require(model.chatDirectoryArguments(for: searchChat.id, script: directoryServer))
    #expect(!searchArgs.contains("--handoff-inbox"))

    // Stage two handoffs via server.py backed by metadata.sqlite: hidden projects are included, removed projects are excluded.
    try writeState([
        "app": ["projects": [
            ["id": pA.id.uuidString, "name": pA.name, "path": pA.path],
            ["id": pB.id.uuidString, "name": pB.name, "path": pB.path, "hidden": true],
            ["id": pRemoved.id.uuidString, "name": pRemoved.name, "path": pRemoved.path, "hidden": true, "removed": true],
        ]]
    ], to: root.appendingPathComponent("metadata.sqlite"))
    let replies = try serve([
        ["jsonrpc": "2.0", "id": 0, "method": "tools/call", "params": ["name": "list_projects", "arguments": [:]]],
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": pB.name, "title": "Fix bug in switchboard", "prompt": "Investigate and fix the handoff bug."
        ]]],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": pA.name, "title": "Dismissed task", "prompt": "Will be dismissed."
        ]]],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": pRemoved.name, "title": "Removed", "prompt": "Should fail."
        ]]],
    ], arguments: ["--root", root.path, "--chat", sourceChat.id, "--handoff-inbox", inbox.path])
    let listedProjects = try #require(text(replies[0])["projects"] as? [[String: Any]])
    #expect(listedProjects.compactMap { $0["name"] as? String } == [pA.name, pB.name])
    #expect(listedProjects[1]["hidden"] as? Bool == true)
    #expect((replies[3]?["result"] as? [String: Any])?["isError"] as? Bool == true)
    let firstID = try #require(text(replies[1])["proposal_id"] as? String)
    let secondID = try #require(text(replies[2])["proposal_id"] as? String)

    model.refreshHandoffProposals()
    #expect(model.currentHandoffProposals.count == 2)
    #expect(model.attentionChats.contains { $0.chat.id == sourceChat.id && $0.waiting == .approval })
    #expect(model.attentionDetail(sourceChat)?.contains("Fix bug in switchboard") == true)

    // Dismiss the second card without creating a chat.
    model.dismissHandoffProposal(secondID)
    #expect(model.currentHandoffProposals.map(\.id) == [firstID])

    // Launch the first card: uses target project's default role (Editor, not source's Developer), sets handoffParentChatID,
    // includes `switchboard-chat:<parentID>` in the delivered prompt, and consumes the staged file so it cannot launch twice.
    let launched = try #require(await model.launchHandoffProposal(
        firstID, projectID: pB.id, agent: connection, roleID: nil,
        title: "Fix bug in switchboard", prompt: "Investigate and fix the handoff bug.",
        useWorktree: false, openAfterLaunch: true
    ))
    #expect(launched.projectID == pB.id)
    #expect(model.state.projects.first { $0.id == pB.id }?.isHidden == false)
    #expect(launched.title == "Fix bug in switchboard")
    #expect(launched.handoffParentChatID == sourceChat.id)
    #expect(launched.inheritsProjectAccess == true)
    #expect(model.handoffParentChat(for: launched)?.id == sourceChat.id)
    #expect(model.handoffChildChats(for: sourceChat.id).map(\.id) == [launched.id])
    #expect(model.chatID == launched.id)
    #expect(model.handoffProposals.isEmpty)

    let prepared = await agent.prepared
    let submitted = await agent.submitted
    let expectedProfile = try #require(AgentRoleCatalog().role(AgentRoleID.editor)?.profile(for: pB, addOns: [], sharedRoots: []))
    #expect(prepared.count == 1 && prepared[0].projectPath == pB.path)
    #expect(prepared[0].permissions == .profile(expectedProfile, root: pB.path))
    #expect(submitted.count == 1)
    #expect(submitted[0].prompt.contains("switchboard-chat:" + sourceChat.id))
    #expect(submitted[0].prompt.contains("Investigate and fix the handoff bug."))

    // Re-launching the consumed proposal ID is a no-op.
    let repeatLaunch = await model.launchHandoffProposal(
        firstID, projectID: pB.id, agent: connection, roleID: nil,
        title: "Repeat", prompt: "Should not run", useWorktree: false, openAfterLaunch: false
    )
    #expect(repeatLaunch == nil)
    #expect((await agent.prepared).count == 1)
}

@MainActor
@Test func handoffPlanCrossLanguageSQLitePythonContractAndEdgeCases() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)

    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let pA = Project(path: root.appendingPathComponent("alpha").path)
    let pB = Project(path: root.appendingPathComponent("beta").path)
    let sourceChat = Chat(id: "source-plan-chat", projectID: pA.id, title: "Planner", model: "m")
    var state = SavedState()
    state.projects = [pA, pB]
    state.chats = [sourceChat]
    try await store.save(state)

    // 1. Fail-closed without --root: tools/list must not expose plan tools.
    let noRootReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
    ], arguments: ["--chat", sourceChat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    let noRootTools = ((noRootReplies[1]?["result"] as? [String: Any])?["tools"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
    #expect(!noRootTools.contains("create_handoff_plan"))
    #expect(!noRootTools.contains("complete_handoff_step"))

    // 2. Create a 2-step cross-project plan from Swift-persisted metadata.sqlite.
    let createReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Cross-project Plan",
            "document_path": "docs/spec.md",
            "shared_context": "Keep API stable.",
            "steps": [
                ["project": pA.name, "title": "Step 1", "prompt": "Build core", "worktree": true],
                ["project": pB.name, "title": "Step 2", "prompt": "Wire UI", "worktree": false, "acceptance_criteria": "UI renders"],
            ],
        ]]],
    ], arguments: ["--root", root.path, "--chat", sourceChat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    let created = text(createReplies[1])
    let planID = try #require(created["plan_id"] as? String)
    let step1ID = try #require(created["first_step_id"] as? String)
    let proposal1ID = try #require(created["proposal_id"] as? String)
    #expect(proposal1ID == HandoffPlan.deterministicProposalID(planID: planID, stepID: step1ID))

    let loadedPlan = try #require(HandoffPlanStore.load(id: planID, projects: [pA, pB], directory: plansDir))
    #expect(loadedPlan.steps.count == 2)
    #expect(loadedPlan.documentProjectID == pA.id)
    let step2ID = loadedPlan.steps[1].id

    // A document that only one target project has belongs to that project; the folder name selects the project too.
    let betaDocs = root.appendingPathComponent("beta/docs")
    try FileManager.default.createDirectory(at: betaDocs, withIntermediateDirectories: true)
    try Data("spec".utf8).write(to: betaDocs.appendingPathComponent("beta-spec.md"))
    let documentReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Target document", "document_path": "docs/beta-spec.md",
            "steps": [["project": pB.path, "title": "Step 1", "prompt": "Read the spec"]],
        ]]],
    ], arguments: ["--root", root.path, "--chat", sourceChat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    let documentPlanID = try #require(text(documentReplies[1])["plan_id"] as? String)
    let documentPlan = try #require(HandoffPlanStore.load(id: documentPlanID, projects: [pA, pB], directory: plansDir))
    #expect(documentPlan.documentProjectID == pB.id && documentPlan.documentProjectName == pB.name)
    HandoffProposalInbox.remove(HandoffPlan.deterministicProposalID(planID: documentPlanID, stepID: documentPlan.steps[0].id), directory: inbox)
    try FileManager.default.removeItem(at: plansDir.appendingPathComponent("\(documentPlanID).json"))

    // 3. Swift persists step1Chat with handoffPlanRef into metadata.sqlite -> Python completes step 1.
    var step1Chat = Chat(id: "step1-chat", projectID: pA.id, title: "Step 1", model: "m")
    step1Chat.handoffPlanRef = HandoffPlanRef(planID: planID, stepID: step1ID)
    state.chats.append(step1Chat)
    state.handoffPlanControls = [
        planID: HandoffPlanControl(stepChatIDs: [step1ID: step1Chat.id], stepLaunchStates: [step1ID: .launched])
    ]
    try await store.save(state)

    // Wrong plan_id fails closed.
    let wrongPlanReply = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": [
            "summary": "Done", "plan_id": UUID().uuidString.lowercased()
        ]]],
    ], arguments: ["--root", root.path, "--chat", step1Chat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    #expect((wrongPlanReply[1]?["result"] as? [String: Any])?["isError"] as? Bool == true)

    // An unknown result is refused and leaves the step open.
    for result: Any in ["failed", "", true, NSNull(), ["done"]] {
        let reply = try serve([
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": ["summary": "Done", "result": result]]],
        ], arguments: ["--root", root.path, "--chat", step1Chat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
        #expect((reply[1]?["result"] as? [String: Any])?["isError"] as? Bool == true)
    }
    #expect(HandoffPlanStore.load(id: planID, projects: [pA, pB], directory: plansDir)?.steps[0].status == .staged)

    // Complete step 1 -> stages step 2 card.
    let completeReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": [
            "summary": "Core implemented", "commit_sha": "abcdef1", "next_step_notes": "Use new API"
        ]]],
    ], arguments: ["--root", root.path, "--chat", step1Chat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    let comp = text(completeReplies[1])
    #expect(comp["completed"] as? Bool == true)
    #expect(comp["next_step_staged"] as? Bool == true)
    #expect(comp["result"] as? String == "done")
    #expect(HandoffPlanStore.load(id: planID, projects: [pA, pB], directory: plansDir)?.steps[0].result == .done)
    let det2 = HandoffPlan.deterministicProposalID(planID: planID, stepID: step2ID)
    #expect(comp["next_proposal_id"] as? String == det2)
    #expect(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("\(det2).json").path))

    // 4. Crash recovery: remove step 2 card while step 1 is already completed, repeat call restores it.
    HandoffProposalInbox.remove(det2, directory: inbox)
    #expect(!FileManager.default.fileExists(atPath: inbox.appendingPathComponent("\(det2).json").path))
    let recoverReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": [
            "summary": "Core implemented"
        ]]],
    ], arguments: ["--root", root.path, "--chat", step1Chat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    #expect(text(recoverReplies[1])["already_completed"] as? Bool == true)
    #expect(text(recoverReplies[1])["next_step_staged"] as? Bool == true)
    #expect(FileManager.default.fileExists(atPath: inbox.appendingPathComponent("\(det2).json").path))

    // 5. Dismiss step 2 -> repeat complete_handoff_step does NOT resurrect the card.
    HandoffProposalInbox.remove(det2, directory: inbox)
    state.handoffPlanControls?[planID]?.dismissedStepIDs.insert(step2ID)
    try await store.save(state)
    let dismissedReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": [
            "summary": "Core implemented"
        ]]],
    ], arguments: ["--root", root.path, "--chat", step1Chat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    #expect(text(dismissedReplies[1])["next_step_dismissed"] as? Bool == true)
    #expect(text(dismissedReplies[1])["next_step_staged"] as? Bool == false)
    #expect(!FileManager.default.fileExists(atPath: inbox.appendingPathComponent("\(det2).json").path))

    // An explicit result is stored, and a repeat call reports the stored one.
    var step2Chat = Chat(id: "step2-chat", projectID: pB.id, title: "Step 2", model: "m")
    step2Chat.handoffPlanRef = HandoffPlanRef(planID: planID, stepID: step2ID)
    state.chats.append(step2Chat)
    try await store.save(state)
    for result in ["not_done", "done"] {
        let replies = try serve([
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": ["summary": "No access", "result": result]]],
        ], arguments: ["--root", root.path, "--chat", step2Chat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
        #expect(text(replies[1])["completed"] as? Bool == true && text(replies[1])["result"] as? String == "not_done")
        #expect(HandoffPlanStore.load(id: planID, projects: [pA, pB], directory: plansDir)?.steps[1].result == .notDone)
    }

    // 6. Cancelled plan fails closed on complete_handoff_step.
    state.handoffPlanControls?[planID]?.cancelledAt = Date()
    try await store.save(state)
    let cancelledReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": [
            "summary": "Should fail"
        ]]],
    ], arguments: ["--root", root.path, "--chat", step1Chat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    #expect((cancelledReplies[1]?["result"] as? [String: Any])?["isError"] as? Bool == true)

    // 7. Pending 10-card limit blocks create_handoff_plan BEFORE writing any new plan file.
    let existingPlansBefore = try FileManager.default.contentsOfDirectory(at: plansDir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }.count
    for i in 0..<10 {
        let dummy = HandoffProposal(id: "dummy-\(i)", sourceChatID: sourceChat.id, targetProjectID: pA.id, targetProjectName: pA.name, title: "D\(i)", prompt: "P")
        try HandoffProposalInbox.write(dummy, directory: inbox)
    }
    let overLimitReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Blocked Plan",
            "steps": [["project": pA.name, "title": "S1", "prompt": "Do"]]
        ]]],
    ], arguments: ["--root", root.path, "--chat", sourceChat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
    #expect((overLimitReplies[1]?["result"] as? [String: Any])?["isError"] as? Bool == true)
    let existingPlansAfter = try FileManager.default.contentsOfDirectory(at: plansDir, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }.count
    #expect(existingPlansBefore == existingPlansAfter)

    // 8. steps_json flat string input + diagnostic null-element error on steps.
    for i in 0..<10 {
        HandoffProposalInbox.remove("dummy-\(i)", directory: inbox)
    }
    let stepsJSONPayload = try JSONSerialization.data(withJSONObject: [
        ["project": pA.name, "title": "JSON Step 1", "prompt": "Build via steps_json", "worktree": false, "acceptance_criteria": "Tests pass"],
        ["project": pB.name, "title": "JSON Step 2", "prompt": "Verify via steps_json", "worktree": true],
    ])
    let stepsJSONString = try #require(String(data: stepsJSONPayload, encoding: .utf8))
    let stepsJSONReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Flat JSON Plan",
            "steps_json": stepsJSONString,
        ]]],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Null Steps Plan",
            "steps": [NSNull()],
        ]]],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Both Steps Plan",
            "steps": [["project": pA.name, "title": "S1", "prompt": "Do"]],
            "steps_json": stepsJSONString,
        ]]],
        ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Missing Steps Plan",
        ]]],
        ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Bad JSON Plan",
            "steps_json": "{not-valid-json",
        ]]],
        ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Non-Array JSON Plan",
            "steps_json": "{\"project\":\"\(pA.name)\"}",
        ]]],
        ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Extra Field JSON Plan",
            "steps_json": "[{\"project\":\"\(pA.name)\",\"title\":\"S1\",\"prompt\":\"Do\",\"auto_advance\":true}]",
        ]]],
        ["jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Model Effort Plan",
            "steps_json": "[{\"project\":\"\(pA.name)\",\"title\":\"S1\",\"prompt\":\"Do 1\",\"model\":\"gemini-4-neon\",\"effort\":\"high\"},{\"project\":\"\(pB.name)\",\"title\":\"S2\",\"prompt\":\"Do 2\",\"effort\":\"low\"}]",
        ]]],
        ["jsonrpc": "2.0", "id": 9, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Forbidden AddOns Plan",
            "steps_json": "[{\"project\":\"\(pA.name)\",\"title\":\"S1\",\"prompt\":\"Do\",\"role_add_ons\":[\"mail\"]}]",
        ]]],
        ["jsonrpc": "2.0", "id": 10, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Control Char Effort Plan",
            "steps_json": "[{\"project\":\"\(pA.name)\",\"title\":\"S1\",\"prompt\":\"Do\",\"effort\":\"high\\nlow\"}]",
        ]]],
    ], arguments: ["--root", root.path, "--chat", sourceChat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])

    let jsonCreated = text(stepsJSONReplies[1])
    let jsonPlanID = try #require(jsonCreated["plan_id"] as? String)
    #expect(jsonCreated["step_count"] as? Int == 2)
    let loadedJSONPlan = try #require(HandoffPlanStore.load(id: jsonPlanID, projects: [pA, pB], directory: plansDir))
    #expect(loadedJSONPlan.title == "Flat JSON Plan")
    #expect(loadedJSONPlan.steps.map(\.title) == ["JSON Step 1", "JSON Step 2"])
    #expect(loadedJSONPlan.steps[0].acceptanceCriteria == "Tests pass")
    #expect(loadedJSONPlan.steps[1].useWorktree == true)

    let modelEffortCreated = text(stepsJSONReplies[8])
    let modelEffortPlanID = try #require(modelEffortCreated["plan_id"] as? String)
    let loadedModelEffortPlan = try #require(HandoffPlanStore.load(id: modelEffortPlanID, projects: [pA, pB], directory: plansDir))
    #expect(loadedModelEffortPlan.steps[0].model == "gemini-4-neon")
    #expect(loadedModelEffortPlan.steps[0].effort == "high")
    #expect(loadedModelEffortPlan.steps[1].model == nil)
    #expect(loadedModelEffortPlan.steps[1].effort == "low")

    let nullStepResult = try #require(stepsJSONReplies[2]?["result"] as? [String: Any])
    #expect(nullStepResult["isError"] as? Bool == true)
    let nullStepMsg = ((nullStepResult["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
    #expect(nullStepMsg.contains("got null"))
    #expect(nullStepMsg.contains("steps_json"))

    for id in [3, 4, 5, 6, 7, 9, 10] {
        #expect((stepsJSONReplies[id]?["result"] as? [String: Any])?["isError"] as? Bool == true)
    }
}

@Test func swiftAndPythonConcurrentFlockPreservesBothUpdates() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("hp-flock-race-\(UUID().uuidString)", isDirectory: true)
    let inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let pA = Project(path: root.appendingPathComponent("Alpha").path)
    let sourceChat = Chat(id: "creator", projectID: pA.id, title: "Creator", model: "m")
    let step1 = HandoffPlanStep(title: "Step 1", targetProjectID: pA.id, targetProjectName: pA.name, prompt: "Do 1", status: .staged)
    let step2 = HandoffPlanStep(title: "Step 2", targetProjectID: pA.id, targetProjectName: pA.name, prompt: "Do 2", status: .pending)
    let step3 = HandoffPlanStep(title: "Step 3", targetProjectID: pA.id, targetProjectName: pA.name, prompt: "Do 3", status: .pending)
    let plan = HandoffPlan(sourceChatID: sourceChat.id, title: "Concurrent Flock Plan", steps: [step1, step2, step3])

    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(plan).write(to: HandoffPlanStore.planURL(id: plan.id, directory: plansDir))

    var step1Chat = Chat(id: "step1-chat", projectID: pA.id, title: "Step 1", model: "m")
    step1Chat.handoffPlanRef = HandoffPlanRef(planID: plan.id, stepID: step1.id)
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    var state = SavedState()
    state.projects = [pA]
    state.chats = [sourceChat, step1Chat]
    state.handoffPlanControls = [
        plan.id: HandoffPlanControl(stepChatIDs: [step1.id: step1Chat.id], stepLaunchStates: [step1.id: .launched])
    ]
    try await store.save(state)

    // Run Python complete_handoff_step(step 1) and Swift updatePendingStepLocked(step 3) concurrently under the same <planID>.lock.
    let pythonTask = Task.detached { () throws -> (completed: Bool, staged: Bool) in
        let replies = try serve([
            ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "complete_handoff_step", "arguments": [
                "summary": "Step 1 done from Python", "commit_sha": "1234567", "next_step_notes": "Carry on"
            ]]],
        ], arguments: ["--root", root.path, "--chat", step1Chat.id, "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path])
        let comp = text(replies[1])
        return (comp["completed"] as? Bool == true, comp["next_step_staged"] as? Bool == true)
    }
    let swiftTask = Task.detached { () throws -> HandoffPlan in
        try HandoffPlanStore.updatePendingStepLocked(
            planID: plan.id,
            stepID: step3.id,
            title: "Step 3 Edited From Swift",
            prompt: "Updated prompt under flock",
            acceptanceCriteria: "No lost writes",
            targetProjectID: pA.id,
            targetProjectName: pA.name,
            useWorktree: true,
            directory: plansDir
        )
    }

    let pythonOutcome = try await pythonTask.value
    _ = try await swiftTask.value

    #expect(pythonOutcome.completed == true)
    #expect(pythonOutcome.staged == true)

    let finalPlan = try #require(HandoffPlanStore.load(id: plan.id, projects: [pA], directory: plansDir))
    #expect(finalPlan.steps[0].status == .completed)
    #expect(finalPlan.steps[0].summary == "Step 1 done from Python")
    #expect(finalPlan.steps[1].status == .staged)
    #expect(finalPlan.steps[2].status == .pending)
    #expect(finalPlan.steps[2].title == "Step 3 Edited From Swift")
    #expect(finalPlan.steps[2].prompt == "Updated prompt under flock")
    #expect(finalPlan.steps[2].useWorktree == true)
}

@Test func backlogToolsReadAndWriteLocalAndCentralHubWithInboxProtocol() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("backlog-mcp-\(UUID().uuidString)", isDirectory: true)
    let projectDir = root.appendingPathComponent("workspace-repo", isDirectory: true)
    let hubDir = root.appendingPathComponent("super-wiki", isDirectory: true)
    try FileManager.default.createDirectory(at: projectDir.appendingPathComponent("docs"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: hubDir.appendingPathComponent("wiki"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: hubDir.appendingPathComponent("inbox/super-wiki"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let localDoc = projectDir.appendingPathComponent("docs/backlog.md")
    try Data("""
    # Local Backlog
    - [ ] **Local parser polish** [ready] [light] — tighten edge cases _(added 2026-12-18)_
    - [x] **Done local item** [ready]
    """.utf8).write(to: localDoc)

    let hubDoc = hubDir.appendingPathComponent("wiki/backlog.md")
    try Data("""
    # Бэклог проектов и идей

    ## По проектам

    ### fringe ([[projects/fringe]])
    - [ ] **Fix unread counter** [ready] — badge lags _(добавлено 2026-12-11)_

    ### switchboard
    - [ ] **Audit sidebar contrast** [ready] — dark mode spinner _(добавлено 2026-12-18)_
    - [ ] **Web polish** [raw] — overall visual pass _(добавлено 2026-12-12)_
    """.utf8).write(to: hubDoc)

    let pendingNote = hubDir.appendingPathComponent("inbox/super-wiki/2026-12-18-backlog-extra.md")
    try Data("""
    ---
    from: switchboard
    to: super-wiki
    kind: task
    created: 2026-12-18
    status: open
    mode: send
    ---

    # Добавить задачу в backlog.md
    - [ ] **Pending inbox task** [ready]
    """.utf8).write(to: pendingNote)

    let baseArgs = [
        "--chat", "chat-1",
        "--backlog-project", projectDir.path,
        "--backlog-project-name", "switchboard",
        "--backlog-hub", hubDir.path,
        "--backlog-hub-file", "wiki/backlog.md",
        "--backlog-hub-inbox", "inbox",
    ]

    // 1. Read-only mode (no --backlog-allow-writes): list_backlog works, writes are rejected fail-closed.
    let roReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/list"],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "list_backlog", "arguments": ["status": "ready"]]],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "add_backlog_item", "arguments": ["title": "Should fail"]]],
        ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "list_backlog", "arguments": ["project": "fringe", "source": "hub"]]],
    ], arguments: baseArgs)

    let roTools = ((roReplies[1]?["result"] as? [String: Any])?["tools"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    #expect(roTools == ["list_backlog"])

    let listed = text(roReplies[2])
    #expect(listed["untrusted_data"] as? Bool == true)
    let localSection = try #require(listed["local"] as? [String: Any])
    #expect(localSection["found"] as? Bool == true)
    #expect(localSection["open_count"] as? Int == 1)
    #expect(localSection["completed_count"] as? Int == 1)

    let hubSection = try #require(listed["hub"] as? [String: Any])
    #expect(hubSection["write_mode"] as? String == "inbox")
    #expect(hubSection["matched_sections"] as? [String] == ["switchboard"])
    #expect(hubSection["open_count"] as? Int == 1) // status=ready filters out [raw]
    let hubNotes = try #require(hubSection["pending_inbox_notes"] as? [[String: Any]])
    #expect(hubNotes.count == 1)
    #expect(hubNotes[0]["file"] as? String == "2026-12-18-backlog-extra.md")

    #expect((roReplies[3]?["result"] as? [String: Any])?["isError"] as? Bool == true)

    let fringeListed = text(roReplies[4])
    let fringeHub = try #require(fringeListed["hub"] as? [String: Any])
    #expect(fringeHub["matched_sections"] as? [String] == ["fringe"])
    #expect(fringeHub["open_count"] as? Int == 1)

    // The coordinator lists short rows and reads one item in full.
    let coordinatorReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "list_backlog", "arguments": ["source": "hub"]]],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "list_backlog", "arguments": ["item": "audit sidebar contrast"]]],
    ], arguments: baseArgs + [ChatDirectory.Flag.coordinator, ChatDirectory.Flag.maxObservationBytes, String(ChatDirectory.coordinatorObservationBudgetBytes)])
    let shortItems = try #require((text(coordinatorReplies[1])["hub"] as? [String: Any])?["items"] as? [[String: Any]])
    #expect(shortItems.map { $0["excerpt"] as? String } == ["dark mode spinner", "overall visual pass"] && shortItems.allSatisfy { $0["details"] == nil })
    let fullItems = try #require((text(coordinatorReplies[2])["hub"] as? [String: Any])?["items"] as? [[String: Any]])
    #expect(fullItems.map { $0["details"] as? String } == ["dark mode spinner"])

    // 2. Read-write mode: add to local (direct), add & close in hub (inbox notes), close local item (direct).
    let rwArgs = baseArgs + ["--backlog-allow-writes"]
    let rwReplies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "add_backlog_item", "arguments": [
            "title": "New local task", "details": "Verify local write", "status": "ready", "source": "local"
        ]]],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "add_backlog_item", "arguments": [
            "title": "Добавить авто-тест", "details": "Через inbox", "status": "raw", "source": "hub"
        ]]],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "close_backlog_item", "arguments": [
            "item": "Audit sidebar contrast", "resolution": "Fixed in 480d8f45", "source": "hub"
        ]]],
        ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "close_backlog_item", "arguments": [
            "item": "Local parser polish", "resolution": "Shipped", "source": "local"
        ]]],
        ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "add_backlog_item", "arguments": [
            "title": "Bad field", "path": "/etc/passwd"
        ]]],
    ], arguments: rwArgs)

    let addedLocal = text(rwReplies[1])
    #expect(addedLocal["added"] as? Bool == true)
    #expect(addedLocal["mode"] as? String == "direct")
    #expect(addedLocal["file"] as? String == "docs/backlog.md")

    let addedHub = text(rwReplies[2])
    #expect(addedHub["added"] as? Bool == true)
    #expect(addedHub["mode"] as? String == "inbox")
    let addNoteRel = try #require(addedHub["note_file"] as? String)
    #expect(addNoteRel.hasPrefix("inbox/super-wiki/"))
    let addNoteText = try String(contentsOf: hubDir.appendingPathComponent(addNoteRel), encoding: .utf8)
    #expect(addNoteText.contains("mode: send"))
    #expect(addNoteText.contains("from: switchboard"))
    #expect(addNoteText.contains("### switchboard"))

    let closedHub = text(rwReplies[3])
    #expect(closedHub["closed"] as? Bool == true)
    #expect(closedHub["mode"] as? String == "inbox")
    let closeNoteRel = try #require(closedHub["note_file"] as? String)
    let closeNoteText = try String(contentsOf: hubDir.appendingPathComponent(closeNoteRel), encoding: .utf8)
    #expect(closeNoteText.contains("Audit sidebar contrast"))
    #expect(closeNoteText.contains("480d8f45"))
    // Hub wiki/backlog.md must stay untouched in inbox mode!
    let untouchedHub = try String(contentsOf: hubDoc, encoding: .utf8)
    #expect(untouchedHub.contains("- [ ] **Audit sidebar contrast**"))

    let closedLocal = text(rwReplies[4])
    #expect(closedLocal["closed"] as? Bool == true)
    #expect(closedLocal["mode"] as? String == "direct")
    let updatedLocal = try String(contentsOf: localDoc, encoding: .utf8)
    #expect(updatedLocal.contains("- [x] **Local parser polish**"))
    #expect(updatedLocal.contains("- [ ] **New local task**"))

    // Extra/unknown field `path` must be rejected fail-closed.
    #expect((rwReplies[5]?["result"] as? [String: Any])?["isError"] as? Bool == true)
}

@MainActor
@Test func workspaceModelWiresBacklogHubAndRoleWriteGatingIntoChatDirectoryArguments() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("desk-backlog-\(UUID().uuidString)", isDirectory: true)
    let projectDir = root.appendingPathComponent("demo-repo", isDirectory: true)
    let hubDir = root.appendingPathComponent("wiki-hub", isDirectory: true)
    let fakeScript = root.appendingPathComponent("server.py")
    try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: hubDir.appendingPathComponent("wiki"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: hubDir.appendingPathComponent("inbox"), withIntermediateDirectories: true)
    try Data("#!/usr/bin/env python3\n".utf8).write(to: fakeScript)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let model = WorkspaceModel(store: store, summaryResources: nil)
    var project = Project(path: projectDir.path)
    project.name = "switchboard"
    model.state.projects = [project]

    // Invalid hub path is refused without saving.
    #expect(model.updateBacklogHub(.init(hubPath: "relative/hub", backlogFile: "BACKLOG.md")) != nil)
    #expect(model.backlogHub == nil)

    // Valid hub saves canonical config.
    let detected = BacklogHub.detectDefaults(for: hubDir.path)
    #expect(model.updateBacklogHub(detected) == nil)
    #expect(model.backlogHub == detected)

    // Reader chat gets read-only backlog args; Developer gets --backlog-allow-writes; chatSearch gets none.
    var readerChat = Chat(session: AgentSessionReference(connection: .originalCodex, nativeID: "r1"), projectID: project.id, title: "R", model: "m")
    readerChat.roleID = AgentRoleID.reader
    var devChat = Chat(session: AgentSessionReference(connection: .originalCodex, nativeID: "d1"), projectID: project.id, title: "D", model: "m")
    devChat.roleID = AgentRoleID.developer
    var searchChat = Chat(session: AgentSessionReference(connection: .originalCodex, nativeID: "s1"), projectID: project.id, title: "S", model: "m")
    searchChat.chatSearch = true
    model.state.chats = [readerChat, devChat, searchChat]

    let readerArgs = try #require(model.chatDirectoryArguments(for: readerChat.id, script: fakeScript))
    let readerCaps = ChatDirectory.Capabilities.from(serverArguments: readerArgs)
    #expect(readerCaps.backlogRead == true)
    #expect(readerCaps.backlogWrite == false)
    #expect(readerArgs.contains("--backlog-hub"))

    let devArgs = try #require(model.chatDirectoryArguments(for: devChat.id, script: fakeScript))
    let devCaps = ChatDirectory.Capabilities.from(serverArguments: devArgs)
    #expect(devCaps.backlogRead == true)
    #expect(devCaps.backlogWrite == true)

    let searchArgs = try #require(model.chatDirectoryArguments(for: searchChat.id, script: fakeScript))
    let searchCaps = ChatDirectory.Capabilities.from(serverArguments: searchArgs)
    #expect(searchCaps.backlogRead == false)
    #expect(searchCaps.backlogWrite == false)
}

@Test @MainActor func appStateFlagGatingAcrossRolesModesAndWorkerReplacement() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let projectDir = root.appendingPathComponent("proj")
    try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let customRole = AgentRole(
        id: "custom-dev",
        titleRU: "Свой",
        titleEN: "Custom",
        summaryRU: "Кастомная роль",
        summaryEN: "Custom role",
        profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile,
        builtin: false
    )
    model.state.roles = AgentRoleCatalog(custom: [customRole])
    var project = Project(path: projectDir.path)
    project.name = "proj"
    model.state.projects = [project]

    // 1. Direct helper allowlist: strictly Developer and Operator only.
    #expect(ChatDirectory.appStateAllowed(roleID: AgentRoleID.developer) == true)
    #expect(ChatDirectory.appStateAllowed(roleID: AgentRoleID.fullOperator) == true)
    for excluded in [AgentRoleID.reader, AgentRoleID.editor, AgentRoleID.routineOperator, "custom-dev", "", nil] as [String?] {
        #expect(ChatDirectory.appStateAllowed(roleID: excluded) == false, "Expected \(String(describing: excluded)) excluded")
    }
    // The coordinator is a Reader that keeps state reads and backlog writes, and nothing else of the wider roles.
    let reader = AgentRoleCatalog.preset(AgentRoleID.reader).profile
    #expect(ChatDirectory.appStateAllowed(roleID: AgentRoleID.reader, coordinator: true))
    #expect(BacklogHub.allowsWrites(reader, coordinator: true) && !BacklogHub.allowsWrites(reader))
    #expect(!ChatDirectory.codingWorkerAllowed(roleID: AgentRoleID.reader) && !ChatDirectory.scheduleWriteAllowed(roleID: AgentRoleID.reader))

    // 2. Interactive chats across all roles and modes.
    for connection in [AgentConnectionID.appClaude, .originalCodex, AgentIntegrationFactory.antigravityProfile.connection] {
        var chat = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "T", model: "m")
        chat.inheritsProjectAccess = false
        model.state.chats = [chat]

        for (roleID, expected) in [
            (AgentRoleID.developer, true),
            (AgentRoleID.fullOperator, true),
            (AgentRoleID.reader, false),
            (AgentRoleID.editor, false),
            (AgentRoleID.routineOperator, false),
            ("custom-dev", false),
        ] {
            model.state.chats[0].roleID = roleID
            let args = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
            #expect(args.contains(ChatDirectory.Flag.appState) == expected, "\(connection) role=\(roleID)")
            #expect(ChatDirectory.Capabilities.from(serverArguments: args).appState == expected)
        }

        // Scheduled run excludes --app-state, handoff, and backlog even for Developer/Operator, and matches initial args.
        model.state.chats[0].roleID = AgentRoleID.developer
        let devRole = model.state.chats[0].resolvedRole(in: project, catalog: model.roleCatalog)
        let devPerms = devRole.profile(for: project, sharedRoots: model.sharedRoots)
        let schedInit = try #require(model.initialChatDirectoryArguments(
            id: chat.id, agent: connection, projectPath: projectDir.path, projectName: project.name,
            permissions: devPerms, roleID: devRole.id, scheduled: true, script: directoryServer
        ))
        let schedSend = try #require(model.chatDirectoryArguments(for: chat.id, scheduled: true, script: directoryServer))
        #expect(schedInit == schedSend)
        #expect(!schedSend.contains(ChatDirectory.Flag.appState))
        #expect(!schedSend.contains(ChatDirectory.Flag.handoffInbox))
        #expect(!schedSend.contains(ChatDirectory.Flag.handoffPlans))
        #expect(!schedSend.contains(ChatDirectory.Flag.backlogProject))

        // Chat-search excludes --app-state even when Developer.
        model.state.chats[0].chatSearch = true
        let searchArgs = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
        #expect(!searchArgs.contains(ChatDirectory.Flag.appState))
        model.state.chats[0].chatSearch = false

        // Role switch between Editor and Developer mutates chatDirectoryArguments (triggers worker replacement, invariant 10).
        model.state.chats[0].roleID = AgentRoleID.editor
        let editorArgs = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
        model.state.chats[0].roleID = AgentRoleID.developer
        let devArgs = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
        #expect(editorArgs != devArgs)
        #expect(!editorArgs.contains(ChatDirectory.Flag.appState) && devArgs.contains(ChatDirectory.Flag.appState))
    }

    // `propose_settings_change` comes with the app-state tools, writes to the chat's own folder and survives an ID that is no folder name.
    model.settingsProposalDirectory = root.appendingPathComponent("settings-proposals")
    let developer = AgentRoleCatalog.preset(AgentRoleID.developer)
    for (id, roleID, coordinator) in [("web:" + UUID().uuidString, AgentRoleID.developer, false), (UUID().uuidString, AgentRoleID.reader, true), ("plain", AgentRoleID.reader, false)] {
        let args = try #require(model.initialChatDirectoryArguments(id: id, agent: .appClaude, projectPath: projectDir.path, projectName: project.name,
                                                                    permissions: developer.profile(for: project), roleID: roleID, coordinator: coordinator, script: directoryServer))
        guard id != "plain" else { #expect(!args.contains(ChatDirectory.Flag.settingsProposalsDir)); continue }
        #expect(ChatDirectory.Capabilities.from(serverArguments: args).settingsProposals)
        let folder = args[try #require(args.firstIndex(of: ChatDirectory.Flag.settingsProposalsDir)) + 1]
        #expect(SettingsProposalInbox.ensureChatFolder(forChatID: id, directory: model.settingsProposalDirectory)?.path == folder)
        let reply = try serve([["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "propose_settings_change", "arguments": [
            "reason": "Build", "changes": [["project": project.path, "add_commands": ["make \(id)"], "remove_ssh_targets": [["host": "h.example", "user": "u"]]]]]]]],
            arguments: ["--root", root.path, "--chat", id, "--app-state", ChatDirectory.Flag.settingsProposalsDir, folder])
        #expect(text(reply[1])["status"] as? String == "proposed")
        let review = try #require(SettingsProposalInbox.load(state: model.state, directory: model.settingsProposalDirectory).first { $0.chat == id })
        #expect(review.projects.first?.addCommands == ["make \(id)"] && review.reason == "Build")
    }
    let similar = ["a:b", "a.b"].compactMap { SettingsProposalInbox.ensureChatFolder(forChatID: $0, directory: model.settingsProposalDirectory)?.lastPathComponent }
    #expect(Set(similar).count == 2 && similar.allSatisfy(SettingsProposalInbox.isFolderName))
    #expect(SettingsProposalInbox.ensureChatFolder(forChatID: String(repeating: "é", count: 101), directory: model.settingsProposalDirectory) == nil)

    // 3. --references and diagnostics-only (root == nil) never carry --app-state.
    let refArgs = ChatDirectory.serverArguments(script: directoryServer.path, snapshot: nil, chat: "c1", root: root.path, references: "/tmp/refs.json", appState: true)
    #expect(!refArgs.contains(ChatDirectory.Flag.appState))
    #expect(ChatDirectory.Capabilities.from(serverArguments: refArgs).appState == false)
    let diagOnly = ChatDirectory.serverArguments(script: directoryServer.path, snapshot: nil, chat: "c1", diagnosticsProject: projectDir.path, appState: true)
    #expect(!diagOnly.contains(ChatDirectory.Flag.appState))
    #expect(ChatDirectory.Capabilities.from(serverArguments: diagOnly).appState == false)
}

@Test func swiftToPythonAppStateContractAndRoleResolutionParity() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let now = Date()
    let customRole = AgentRole(
        id: "custom-qa",
        titleRU: "QA-инженер",
        titleEN: "QA Engineer",
        summaryRU: "Тестирование",
        summaryEN: "Testing",
        profile: AgentRoleCatalog.preset(AgentRoleID.developer).profile,
        builtin: false
    )
    let catalog = AgentRoleCatalog(custom: [customRole])

    var project = Project(path: root.appendingPathComponent("vacancy-prepare").path)
    project.name = "vacancy-prepare"
    project.chatRoleID = AgentRoleID.developer
    project.jobRoleID = AgentRoleID.editor
    project.chatRoleAddOns = [RoleAddOn.mail.rawValue]
    project.accessPresets = ["swift"]
    project.keychainItems = [AgentPermissionProfile.KeychainItem(service: "vacancy-api", account: "bot")]
    project.proxyCredentials = [AgentPermissionProfile.ProxyCredential(
        name: "corp-proxy",
        upstream: "https://user:s3cr3tpass@proxy.example.com:8443/api",
        keychainService: "corp-proxy-svc",
        envVar: "HTTPS_PROXY"
    )]
    project.sshTargets = [AgentPermissionProfile.SSHTarget(
        host: "build.example.com",
        user: "deploy",
        keyName: "secret_deploy_ed25519",
        port: 2222
    )]
    project.grantOrigins = [
        "preset:swift": GrantOrigin(addedAt: now, source: "proposal", chatID: nil, reason: "Build"),
    ]

    var chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Scheduled Contract Chat", model: "claude-sonnet-4-6")
    chat.roleID = customRole.id
    chat.inheritsProjectAccess = false
    chat.effort = "high"

    var state = SavedState()
    state.projects = [project]
    state.chats = [chat]
    state.roles = catalog
    state.sharedRoots = [AgentPermissionProfile.Root(path: "/Users/test/shared", writable: false)]
    state.mailAccount = MailAccountConfig(enabled: true, preset: .fastmail, email: "secret-mail@example.com")

    let timing = ResponseTiming(
        startedAt: now.addingTimeInterval(-45),
        completedAt: now.addingTimeInterval(-5),
        durationSeconds: 40,
        tokens: ResponseTokens(counts: TokenCounters(input: 1200, cached: 300, output: 400), isPartial: false)
    )
    let usage = UsageSnapshot(last: 1600, window: 200_000, input: 1200, cached: 300, output: 400, measuredAt: now)

    let encoder = JSONEncoder()
    let appData = try encoder.encode(state)
    let timingData = try encoder.encode(["turn-1": timing])
    let usageData = try encoder.encode(usage)

    var db: OpaquePointer?
    #expect(sqlite3_open(root.appendingPathComponent("metadata.sqlite").path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    #expect(sqlite3_exec(db, "CREATE TABLE state (key TEXT PRIMARY KEY, value BLOB NOT NULL)", nil, nil, nil) == SQLITE_OK)
    for (key, payload) in [
        ("app", appData),
        ("timing:\(chat.id)", timingData),
        ("usage:\(chat.id)", usageData),
    ] {
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO state VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK)
        key.withCString { _ = sqlite3_bind_text(stmt, 1, $0, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        _ = payload.withUnsafeBytes { buf in
            sqlite3_bind_blob(stmt, 2, buf.baseAddress, Int32(buf.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)
    }

    var job = ManagedJob()
    job.name = "vacancy-prepare-daily"
    job.prompt = "Check vacancies"
    job.engine = .claude
    job.projectID = project.id
    job.enabled = true
    job.roleID = AgentRoleID.developer // exceeds project.jobRoleID (.editor) -> Swift and Python must both clamp to .editor!
    job.browserSessionImport = try ChromeSessionImportPolicy(profile: "Default", site: "hh.ru")
    job.allowRemoteConnectors = true

    let run = JobRun(
        id: UUID(),
        jobID: job.id,
        engine: .claude,
        name: job.name,
        started: now.addingTimeInterval(-60),
        finished: now.addingTimeInterval(-5),
        status: .completed,
        threadID: chat.id,
        turnID: "turn-1",
        output: "Done"
    )
    var ledger = JobLedger()
    ledger.jobs = [job]
    ledger.runs = [run]
    try encoder.encode(ledger).write(to: root.appendingPathComponent("scheduled-jobs.json"))

    // Verify Swift's own role resolution before comparing against Python's output.
    let swiftChatRole = chat.resolvedRole(in: project, catalog: catalog)
    let swiftJobRole = job.role(project: project, catalog: catalog)
    #expect(swiftChatRole.id == customRole.id)
    #expect(swiftJobRole.id == AgentRoleID.editor)

    let replies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "get_project_settings", "arguments": ["include_origins": true]]],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "get_scheduled_job", "arguments": ["id": job.id.uuidString]]],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "inspect_chat", "arguments": ["id": chat.id]]],
        ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "usage_summary", "arguments": ["chat_id": chat.id]]],
    ], arguments: ["--root", root.path, "--chat", "own", "--app-state"])

    // 1. get_project_settings decodes Swift Project/SavedState cleanly, strips proxy userinfo, excludes mailAccount and SSH keyName.
    let rawSettingsText = ((replies[1]?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
    #expect(!rawSettingsText.contains("mailAccount") && !rawSettingsText.contains("secret-mail@example.com") && !rawSettingsText.contains("s3cr3tpass") && !rawSettingsText.contains("secret_deploy_ed25519"))
    let settings = text(replies[1])
    let projObj = try #require((settings["projects"] as? [[String: Any]])?.first)
    #expect(projObj["project_id"] as? String == project.id.uuidString)
    #expect(projObj["chat_role"] as? String == AgentRoleID.developer)
    #expect(projObj["job_role"] as? String == AgentRoleID.editor)
    let keychainItems = try #require(projObj["keychain_items"] as? [[String: Any]])
    #expect(keychainItems.first?["service"] as? String == "vacancy-api")
    #expect(keychainItems.first?["account"] as? String == "bot")
    let proxyCreds = try #require(projObj["proxy_credentials"] as? [[String: Any]])
    #expect(proxyCreds.first?["upstream"] as? String == "https://proxy.example.com:8443/api")
    #expect(proxyCreds.first?["env_var"] as? String == "HTTPS_PROXY")
    let sshTargets = try #require(projObj["ssh_targets"] as? [[String: Any]])
    #expect(sshTargets.first?["user"] as? String == "deploy")
    #expect(sshTargets.first?["host"] as? String == "build.example.com")
    #expect(sshTargets.first?["port"] as? Int == 2222)
    #expect(sshTargets.first?["keyName"] == nil && sshTargets.first?["key_name"] == nil)

    // 2. get_scheduled_job decodes Swift JobLedger, clamps role identically to Swift, preserves browserSessionImport and threadID.
    let jobResp = text(replies[2])
    let jobObj = try #require(jobResp["job"] as? [String: Any])
    #expect(jobObj["role_id"] as? String == swiftJobRole.id)
    #expect(jobObj["role_clamped"] as? Bool == true)
    #expect(jobObj["allow_remote_connectors"] as? Bool == true)
    let bsi = try #require(jobObj["browser_session_import"] as? [String: Any])
    #expect(bsi["profile"] as? String == "Default" && bsi["site"] as? String == "hh.ru")
    let runObj = try #require((jobResp["runs"] as? [[String: Any]])?.first)
    #expect(runObj["chat_id"] as? String == chat.id)

    // 3. inspect_chat matches Swift custom role resolution, scheduled_job link, and UsageSnapshot decoding.
    let insp = text(replies[3])
    #expect((insp["role"] as? [String: Any])?["id"] as? String == swiftChatRole.id)
    #expect((insp["scheduled_job"] as? [String: Any])?["job_id"] as? String == job.id.uuidString)
    #expect((insp["usage"] as? [String: Any])?["input"] as? Int == 1200)
    #expect((insp["usage"] as? [String: Any])?["output"] as? Int == 400)

    // 4. usage_summary decodes Swift ResponseTiming cleanly.
    let usageResp = text(replies[4])
    let totals = try #require(usageResp["totals"] as? [String: Any])
    #expect(totals["turns"] as? Int == 1)
    #expect(totals["input_tokens"] as? Int == 1200)
    #expect(totals["cached_tokens"] as? Int == 300)
    #expect(totals["output_tokens"] as? Int == 400)
}

@Test @MainActor func refreshChatDirectoryUsesRecentMessagesSkipsUnchangedAndMatchesPythonChats() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("chatdir-2c-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: root.path)
    let caller = Chat(session: .init(connection: .appClaude, nativeID: "caller-s"), projectID: project.id, title: "Caller", model: "claude")
    let target = Chat(session: .init(connection: .originalCodex, nativeID: "target-s"), projectID: project.id, title: "Target Chat", model: "codex")
    var state = SavedState(); state.projects = [project]; state.chats = [caller, target]
    try await store.save(state)
    let source = try #require(target.nativeSession)
    var transcriptItems: [TranscriptItem] = []
    for index in 1...10 {
        transcriptItems.append(TranscriptItem(id: "u-\(index)", kind: "user", text: "User message \(index)"))
        transcriptItems.append(TranscriptItem(id: "t-\(index)", kind: "tool", text: "Bash ls"))
        transcriptItems.append(TranscriptItem(id: "a-\(index)", kind: "assistant", text: "Assistant reply \(index)"))
    }
    try await store.saveTranscript(try LocalHistory.snapshot(conversation: ConversationID(target.id), source: source, items: transcriptItems))

    let model = WorkspaceModel(store: store, summaryResources: nil)
    model.state = state
    let snapshotFile = root.appendingPathComponent(ChatDirectory.fileName)

    await model.refreshChatDirectory(now: Date(timeIntervalSince1970: 1_700_000_000), file: snapshotFile)
    #expect(await ChatDirectory.flush(timeout: 1.0))
    let firstAttrs = try FileManager.default.attributesOfItem(atPath: snapshotFile.path)
    let firstInode = firstAttrs[.systemFileNumber] as? NSNumber

    // Second refresh with identical state skips rewriting the file (same inode).
    await model.refreshChatDirectory(now: Date(timeIntervalSince1970: 1_700_000_060), file: snapshotFile)
    let secondAttrs = try FileManager.default.attributesOfItem(atPath: snapshotFile.path)
    #expect((secondAttrs[.systemFileNumber] as? NSNumber) == firstInode)

    // Golden-output check against ChatDirectoryRuntime/chats.py (`list_chats` + `read_chat`).
    let replies = try serve([
        ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]],
        ["jsonrpc": "2.0", "method": "notifications/initialized"],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "list_chats", "arguments": ["filter": "all"]]],
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "read_chat", "arguments": ["chat_id": target.id, "last_n": 8]]],
    ], snapshot: snapshotFile, chat: caller.id)
    let listed = try #require(text(replies[2])["chats"] as? [[String: Any]])
    #expect(listed.count == 1 && listed[0]["id"] as? String == target.id && listed[0]["title"] as? String == "Target Chat")
    let read = text(replies[3])
    let readMessages = try #require(read["messages"] as? [[String: Any]])
    #expect(readMessages.count == ChatDirectory.messageCount)
    #expect(readMessages.map { $0["role"] as? String } == ["user", "assistant", "user", "assistant", "user", "assistant", "user", "assistant"])
    #expect(readMessages.first?["text"] as? String == "User message 7")
    #expect(readMessages.last?["text"] as? String == "Assistant reply 10")
}

@Test @MainActor func chatEventLogAppendsOffMainFlushesBoundedAndRecoversFromCorruptLine() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("eventlog-2c-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let chat = "recovery-chat"
    ChatEventLog.append(chat: chat, kind: "turn", text: "first", root: root)
    #expect(await ChatEventLog.flush(timeout: 1.0))
    let logFile = try #require(ChatEventLog.file(chat: chat, root: root))
    // Simulate a torn/corrupt line left by an abrupt power loss.
    let handle = try FileHandle(forWritingTo: logFile)
    _ = try handle.seekToEnd()
    try handle.write(contentsOf: Data("{corrupt-json-line\n".utf8))
    try handle.close()
    // Recovery: subsequent append + flush succeeds and events() skips the corrupt line while keeping valid entries.
    ChatEventLog.append(chat: chat, kind: "turn", text: "recovered", root: root)
    #expect(await ChatEventLog.flush(timeout: 1.0))
    let events = ChatEventLog.events(chat: chat, root: root)
    #expect(events.map(\.text) == ["first", "recovered"])
}

@Test @MainActor func scheduleWriteFlagIsLimitedToInteractiveOperatorChats() async throws {
    #expect(ChatDirectory.scheduleWriteAllowed(roleID: AgentRoleID.fullOperator))
    for role in [AgentRoleID.reader, AgentRoleID.editor, AgentRoleID.developer, AgentRoleID.routineOperator, "custom-role", nil] {
        #expect(!ChatDirectory.scheduleWriteAllowed(roleID: role))
    }

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("chatdir-sched-write-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let script = directoryServer
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    var opChat = Chat(session: .init(connection: .appClaude, nativeID: "op-1"), projectID: project.id, title: "Op", model: "claude")
    opChat.roleID = AgentRoleID.fullOperator
    var devChat = Chat(session: .init(connection: .appClaude, nativeID: "dev-1"), projectID: project.id, title: "Dev", model: "claude")
    devChat.roleID = AgentRoleID.developer
    var searchChat = Chat(session: .init(connection: .appClaude, nativeID: "search-1"), projectID: project.id, title: "Search", model: "claude")
    searchChat.roleID = AgentRoleID.fullOperator
    searchChat.chatSearch = true
    model.state.projects = [project]
    model.state.chats = [opChat, devChat, searchChat]

    let opArgs = try #require(model.chatDirectoryArguments(for: opChat.id, scheduled: false, script: script))
    #expect(opArgs.contains(ChatDirectory.Flag.appState))
    #expect(opArgs.contains(ChatDirectory.Flag.scheduleControl))
    #expect(ChatDirectory.Capabilities.from(serverArguments: opArgs).scheduleWrite)

    let opScheduledArgs = try #require(model.chatDirectoryArguments(for: opChat.id, scheduled: true, script: script))
    #expect(!opScheduledArgs.contains(ChatDirectory.Flag.scheduleControl))
    #expect(!ChatDirectory.Capabilities.from(serverArguments: opScheduledArgs).scheduleWrite)

    let devArgs = try #require(model.chatDirectoryArguments(for: devChat.id, scheduled: false, script: script))
    #expect(devArgs.contains(ChatDirectory.Flag.appState))
    #expect(!devArgs.contains(ChatDirectory.Flag.scheduleControl))
    #expect(!ChatDirectory.Capabilities.from(serverArguments: devArgs).scheduleWrite)

    let searchArgs = try #require(model.chatDirectoryArguments(for: searchChat.id, scheduled: false, script: script))
    #expect(!searchArgs.contains(ChatDirectory.Flag.scheduleControl))

    let opProfile = try #require(model.roleCatalog.role(AgentRoleID.fullOperator)).profile(for: project, addOns: [], sharedRoots: [])
    let initOp = try #require(model.initialChatDirectoryArguments(id: "init-op", agent: .originalCodex, projectPath: project.path,
                                                                  permissions: opProfile, roleID: AgentRoleID.fullOperator, scheduled: false, script: script))
    #expect(initOp.contains(ChatDirectory.Flag.scheduleControl))
    let initDev = try #require(model.initialChatDirectoryArguments(id: "init-dev", agent: .originalCodex, projectPath: project.path,
                                                                   permissions: opProfile, roleID: AgentRoleID.developer, scheduled: false, script: script))
    #expect(!initDev.contains(ChatDirectory.Flag.scheduleControl))
}

@MainActor
@Test func handoffToolsResolveAliasesReportSelectionAndFlagIssues() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-mcp-model-\(UUID().uuidString)")
    let inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
    let plansDir = root.appendingPathComponent("handoff-plans", isDirectory: true)
    let snapshotFile = root.appendingPathComponent("chat-directory.json")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: plansDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let store = AppStore(file: root.appendingPathComponent("metadata.sqlite"))
    let project = Project(path: root.appendingPathComponent("switchboard").path)
    var sourceChat = Chat(session: .init(connection: .appClaude, nativeID: "coord-mcp"), projectID: project.id, title: "Coordinator", model: "claude-opus-5-6")
    sourceChat.effort = "medium"
    var state = SavedState()
    state.projects = [project]
    state.chats = [sourceChat]
    try await store.save(state)

    let providers: [ChatDirectory.HandoffProvider] = [
        .init(id: "claude-code", name: "Claude", names: ["claude", "anthropic"], aliases: ["opus": "claude-opus-5-6"], modelPrefix: nil,
              installed: true, connected: true,
              models: [.init(id: "claude-opus-5-6", title: "Claude Opus 5.6", efforts: ["low", "medium", "high", "xhigh"])]),
        .init(id: "antigravity", name: "Antigravity", names: ["antigravity", "gemini", "google"], aliases: ["neon": "gemini-4-neon"], modelPrefix: "gemini-",
              installed: true, connected: true,
              models: [.init(id: "gemini-4-neon", title: "Gemini 4 Neon", efforts: ["low", "medium", "high", "xhigh"])]),
        .init(id: "codex", name: "Codex", names: ["codex", "openai", "gpt"], aliases: ["sol": "gpt-6.2-sol"], modelPrefix: "gpt-",
              installed: true, connected: false,
              models: [.init(id: "gpt-6.2-sol", title: "GPT-6.2 Sol", efforts: ["low", "medium", "high"])]),
    ]
    let snapshot = ChatDirectory.Snapshot(
        generatedAt: Date(),
        chats: [],
        projects: [.init(id: project.id.uuidString, name: project.name,
                         defaultModels: ["claude-code": "claude-opus-5-6", "antigravity": "gemini-4-neon"],
                         defaultEfforts: ["claude-code": "medium", "antigravity": "medium"])],
        handoffProviders: providers,
        defaultHandoffProvider: "claude-code"
    )
    try ChatDirectory.write(snapshot, to: snapshotFile)

    let args = ["--root", root.path, "--snapshot", snapshotFile.path, "--chat", sourceChat.id,
                "--handoff-inbox", inbox.path, "--handoff-plans", plansDir.path]
    let replies = try serve([
        // 1. Alias `neon` + `high` switches provider to Antigravity and writes model/effort to proposal JSON.
        ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": project.name, "title": "Neon review", "prompt": "Review on neon", "model": "neon", "effort": "high"
        ]]],
        // 2. No model given -> reports source chat's remembered model/effort.
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": project.name, "title": "Default task", "prompt": "Use default"
        ]]],
        // 3. Unknown model -> still stages card and reports selection_issue_code == unknownModel.
        ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": project.name, "title": "Unknown model", "prompt": "Test unknown", "model": "mystery-model"
        ]]],
        // 4. Disconnected provider (`sol` -> Codex connected=false) -> reports providerNotConnected.
        ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": project.name, "title": "Codex offline", "prompt": "Test offline", "model": "sol", "effort": "high"
        ]]],
        // 5. Unsupported effort -> reports unsupportedEffort.
        ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": project.name, "title": "Bad effort", "prompt": "Test bad effort", "model": "neon", "effort": "turbo"
        ]]],
        // 6. Control character in model is rejected as tool error.
        ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": ["name": "prepare_handoff", "arguments": [
            "project": project.name, "title": "Corrupt", "prompt": "Bad", "model": "neon\nhigh"
        ]]],
        // 7. Multi-step plan with different models returns per-step selections and copies model/effort to Step 1 proposal.
        ["jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": ["name": "create_handoff_plan", "arguments": [
            "title": "Mixed plan",
            "steps": [
                ["project": project.name, "title": "S1", "prompt": "Review", "model": "neon", "effort": "high"],
                ["project": project.name, "title": "S2", "prompt": "Fix", "model": "opus", "effort": "medium"],
            ]
        ]]],
    ], arguments: args)

    let r1 = text(replies[1])
    #expect(r1["provider"] as? String == "Antigravity")
    #expect(r1["provider_id"] as? String == "antigravity")
    #expect(r1["model"] as? String == "gemini-4-neon")
    #expect(r1["effort"] as? String == "high")
    #expect(r1["selection_issue"] == nil)

    let r2 = text(replies[2])
    #expect(r2["provider"] as? String == "Claude")
    #expect(r2["model"] as? String == "claude-opus-5-6")
    #expect(r2["effort"] as? String == "medium")
    #expect(r2["selection_issue"] == nil)

    let r3 = text(replies[3])
    #expect(r3["prepared"] as? Bool == true)
    #expect(r3["selection_issue_code"] as? String == "unknownModel")
    #expect((r3["selection_issue"] as? String)?.isEmpty == false)

    let r4 = text(replies[4])
    #expect(r4["prepared"] as? Bool == true)
    #expect(r4["provider"] as? String == "Codex")
    #expect(r4["selection_issue_code"] as? String == "providerNotConnected")

    let r5 = text(replies[5])
    #expect(r5["prepared"] as? Bool == true)
    #expect(r5["selection_issue_code"] as? String == "unsupportedEffort")

    #expect((replies[6]?["result"] as? [String: Any])?["isError"] as? Bool == true)

    let r7 = text(replies[7])
    #expect(r7["provider"] as? String == "Antigravity")
    #expect(r7["model"] as? String == "gemini-4-neon")
    #expect(r7["effort"] as? String == "high")
    let planSteps = try #require(r7["steps"] as? [[String: Any]])
    #expect(planSteps.count == 2)
    #expect(planSteps[0]["provider"] as? String == "Antigravity" && planSteps[0]["model"] as? String == "gemini-4-neon")
    #expect(planSteps[1]["provider"] as? String == "Claude" && planSteps[1]["model"] as? String == "claude-opus-5-6")

    // Verify Step 1 proposal JSON on disk carries model & effort.
    let step1PropID = try #require(r7["proposal_id"] as? String)
    let loadedProposals = HandoffProposalInbox.load(state: state, directory: inbox)
    let step1Prop = try #require(loadedProposals.first { $0.id == step1PropID })
    #expect(step1Prop.model == "neon" && step1Prop.effort == "high")

    // Unnamed handoffs: both ordinary chats and the coordinator resolve from target project / app default, never `source_chat`.
    #expect(r2["selection_source"] as? String == "app_default")
    func unnamed(_ extra: [String] = [], coordinator: Bool = false, projectDefault: String? = nil,
                 sourceEffort: String = "xhigh", effort: String? = nil) async throws -> [String: Any] {
        for item in (try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? [] where item.pathExtension == "json" {
            try? FileManager.default.removeItem(at: item)
        }
        var state = state, snapshot = snapshot
        state.chats[0].coordinator = coordinator ? true : nil
        state.chats[0].effort = sourceEffort
        try await store.save(state)
        snapshot.projects?[0].defaultProvider = projectDefault
        snapshot.projects?[0].defaultModels?["codex"] = "gpt-6.2-sol"
        snapshot.projects?[0].defaultEfforts?["antigravity"] = "medium"
        try ChatDirectory.write(snapshot, to: snapshotFile)
        var arguments: [String: Any] = ["project": project.name, "title": "Unnamed", "prompt": "Do it"]
        if let effort { arguments["effort"] = effort }
        return text(try serve([["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                "params": ["name": "prepare_handoff", "arguments": arguments]]], arguments: args + extra)[1])
    }
    // Ordinary non-coordinator chat on `xhigh` does not leak `xhigh` into unnamed handoffs or plans.
    for reply in [try await unnamed(coordinator: false), try await unnamed(coordinator: true), try await unnamed(["--coordinator"])] {
        #expect(reply["provider_id"] as? String == "claude-code")
        #expect(reply["effort"] as? String == "medium")
        #expect(reply["selection_source"] as? String == "app_default")
    }
    let projectReply = try await unnamed(coordinator: false, projectDefault: "antigravity")
    #expect(projectReply["provider_id"] as? String == "antigravity")
    #expect(projectReply["model"] as? String == "gemini-4-neon")
    #expect(projectReply["effort"] as? String == "medium")
    #expect(projectReply["selection_source"] as? String == "project_default")
    #expect(projectReply["selection_issue"] == nil)
    // Effort-only override on top of the resolved project default model.
    let effortOnly = try await unnamed(coordinator: false, projectDefault: "antigravity", effort: "low")
    #expect(effortOnly["provider_id"] as? String == "antigravity")
    #expect(effortOnly["model"] as? String == "gemini-4-neon")
    #expect(effortOnly["effort"] as? String == "low")
    #expect(effortOnly["selection_source"] as? String == "requested")
    #expect(effortOnly["selection_issue"] == nil)
    // Plan created from an ordinary `xhigh` chat: empty step uses project default (`medium`), effort-only step overrides effort only.
    let xhighPlanReply = text(try serve([[
        "jsonrpc": "2.0", "id": 1, "method": "tools/call",
        "params": ["name": "create_handoff_plan", "arguments": [
            "title": "XHigh source plan",
            "steps": [
                ["project": project.name, "title": "Default step", "prompt": "Standard work"],
                ["project": project.name, "title": "Mechanical step", "prompt": "Run script", "effort": "low"],
            ]
        ]]
    ]], arguments: args)[1])
    let xhighPlanSteps = try #require(xhighPlanReply["steps"] as? [[String: Any]])
    #expect(xhighPlanSteps.count == 2)
    #expect(xhighPlanSteps[0]["provider_id"] as? String == "antigravity")
    #expect(xhighPlanSteps[0]["model"] as? String == "gemini-4-neon")
    #expect(xhighPlanSteps[0]["effort"] as? String == "medium")
    #expect(xhighPlanSteps[0]["selection_source"] as? String == "project_default")
    #expect(xhighPlanSteps[1]["provider_id"] as? String == "antigravity")
    #expect(xhighPlanSteps[1]["model"] as? String == "gemini-4-neon")
    #expect(xhighPlanSteps[1]["effort"] as? String == "low")
    #expect(xhighPlanSteps[1]["selection_source"] as? String == "requested")
    // A disconnected default keeps its place and reports why it cannot run.
    let offline = try await unnamed(coordinator: false, projectDefault: "codex")
    #expect(offline["provider_id"] as? String == "codex")
    #expect(offline["model"] as? String == "gpt-6.2-sol")
    #expect(offline["selection_issue_code"] as? String == "providerNotConnected")
}

@MainActor
@Test func theSnapshotNamesProjectAndAppDefaultProvidersWhateverChatIsOpen() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let plain = Project(path: root.appendingPathComponent("plain").path)
    var saved = Project(path: root.appendingPathComponent("saved").path)
    saved.chatModels = [AgentID.claudeCode.rawValue: ModelChoice(model: "claude-opus-5-6")]
    let open = Chat(session: .init(connection: .appClaude, nativeID: "open"), projectID: plain.id, title: "Open", model: "")
    model.state.projects = [plain, saved]
    model.state.chats = [open]
    model.state.defaultConnection = .originalCodex
    model.chatID = open.id
    let file = root.appendingPathComponent(ChatDirectory.fileName)
    await model.refreshChatDirectory(file: file)
    let snapshot = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(snapshot["defaultHandoffProvider"] as? String == AgentID.codex.rawValue)
    let projects = try #require(snapshot["projects"] as? [[String: Any]])
    #expect(projects.first { $0["id"] as? String == plain.id.uuidString }?["defaultProvider"] == nil)
    #expect(projects.first { $0["id"] as? String == saved.id.uuidString }?["defaultProvider"] as? String == AgentID.claudeCode.rawValue)
}

@Test(arguments: [AgentConnectionID.appClaude, .originalCodex, AgentIntegrationFactory.antigravityProfile.connection]) @MainActor
func scheduledRunsGetDiagnosticsAndTheLogOnly(connection: AgentConnectionID) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    var chat = Chat(session: .init(connection: connection, nativeID: UUID().uuidString), projectID: project.id, title: "Job", model: "")
    chat.roleID = AgentRoleID.routineOperator
    model.state.projects = [project]; model.state.chats = [chat]
    let (bundle, executable) = try fakeHostApp(in: root)
    model.hostBundle = (bundle: bundle, executable: Optional(executable))
    func initial(_ role: String, scheduled: Bool) -> [String]? {
        model.initialChatDirectoryArguments(id: chat.id, agent: connection, projectPath: root.path, projectID: project.id, projectName: project.name,
                                            permissions: AgentRoleCatalog.preset(role).profile(for: project), roleID: role, scheduled: scheduled, script: directoryServer)
    }
    let send = try #require(model.chatDirectoryArguments(for: chat.id, scheduled: true, script: directoryServer))
    #expect(initial(AgentRoleID.routineOperator, scheduled: true) == send)
    #expect(["--diagnostics-project", "--host-app", "--no-restart"].allSatisfy(send.contains))
    #expect(!["--snapshot", "--index", "--root"].contains(where: send.contains))
    #expect(ChatDirectory.Capabilities.from(serverArguments: send) == .init(diagnostics: true, hostLog: true))
    // The arguments are part of the launch scope, so a change between the two kinds replaces the worker.
    let interactive = try #require(model.chatDirectoryArguments(for: chat.id, script: directoryServer))
    #expect(interactive != send && !interactive.contains("--no-restart") && ["--snapshot", "--index", "--root"].allSatisfy(interactive.contains))
    // A role without a shell has no diagnostics, so nothing is left for a scheduled run.
    model.state.chats[0].roleID = AgentRoleID.reader
    #expect(model.chatDirectoryArguments(for: chat.id, scheduled: true, script: directoryServer) == nil && initial(AgentRoleID.reader, scheduled: true) == nil)
    #expect(model.chatDirectoryArguments(for: chat.id, script: directoryServer) != nil)
}

/// A source chat with the handoff tools of `server.py` over a real `metadata.sqlite`.
private struct ReplaceFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("handoff-replace-\(UUID().uuidString)", isDirectory: true)
    let inbox: URL, plans: URL, project: Project
    var state = SavedState()

    init() async throws {
        inbox = root.appendingPathComponent("handoff-proposals", isDirectory: true)
        plans = root.appendingPathComponent("handoff-plans", isDirectory: true)
        for folder in [inbox, plans] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        project = Project(path: root.appendingPathComponent("alpha").path)
        state.projects = [project]
        state.chats = ["source", "other", "step"].map { Chat(id: $0, projectID: project.id, title: $0, model: "m") }
        try await save()
    }
    func save() async throws { try await AppStore(file: root.appendingPathComponent("metadata.sqlite")).save(state) }
    func call(_ name: String, _ arguments: [String: Any], chat: String = "source") throws -> [String: Any]? {
        try serve([["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]],
                  arguments: ["--root", root.path, "--chat", chat, "--handoff-inbox", inbox.path, "--handoff-plans", plans.path])[1]
    }
    func card(_ title: String, replaces: String? = nil, chat: String = "source", project name: String? = nil) throws -> [String: Any]? {
        var arguments: [String: Any] = ["project": name ?? project.name, "title": title, "prompt": "Do it"]
        arguments["replaces"] = replaces
        return try call("prepare_handoff", arguments, chat: chat)
    }
    func plan(_ title: String, steps: Int = 2, replaces: String? = nil, project name: String? = nil) throws -> [String: Any]? {
        var arguments: [String: Any] = ["title": title, "steps": (1...steps).map { ["project": name ?? project.name, "title": "\(title) \($0)", "prompt": "Do \($0)"] }]
        arguments["replaces"] = replaces
        return try call("create_handoff_plan", arguments)
    }
    func openCards() -> [HandoffProposal] { HandoffProposalInbox.load(state: state, directory: inbox) }
    func stored(_ id: String) -> HandoffPlan? { HandoffPlanStore.load(id: id, directory: plans) }
    func files() throws -> [String: Data] {
        var result: [String: Data] = [:]
        for folder in [inbox, plans] {
            for file in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) where file.pathExtension == "json" {
                result[file.lastPathComponent] = try Data(contentsOf: file)
            }
        }
        return result
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}
private func failure(_ reply: [String: Any]?) -> String {
    guard isError(reply) else { return "" }
    return ((reply?["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
}

@Test func replacingACardWithdrawsItAndFreesItsPlaceInTheLimit() async throws {
    let fixture = try await ReplaceFixture(); defer { fixture.remove() }
    let first = try #require(text(try fixture.card("First"))["proposal_id"] as? String)
    for index in 2...10 { #expect(!isError(try fixture.card("Card \(index)"))) }
    #expect(failure(try fixture.card("One too many")).contains("Too many pending"))

    let reply = text(try fixture.card("Corrected", replaces: first)), second = try #require(reply["proposal_id"] as? String)
    let replaced = try #require(reply["replaced"] as? [String: Any])
    #expect(replaced["id"] as? String == first && replaced["kind"] as? String == "card" && replaced["title"] as? String == "First")
    #expect(replaced["status"] as? String == "replaced" && replaced["withdrawn_proposal_ids"] as? [String] == [first])
    let open = try #require(reply["open_cards"] as? [[String: Any]]), ids = open.compactMap { $0["proposal_id"] as? String }
    #expect(ids.count == 10 && ids.contains(second) && !ids.contains(first))
    #expect(open.allSatisfy { $0["kind"] as? String == "card" && $0["target_project"] as? String == fixture.project.name })

    let cards = fixture.openCards(), card = try #require(cards.first { $0.id == second })
    #expect(cards.count == 10 && !cards.contains { $0.id == first })
    #expect(card.replacesID == first && card.replacementCaption(language: .russian) == "Заменена: First" && card.replacementCaption(language: .english) == "Replaced: First")
    // The replaced file stays for 30 days.
    let old = fixture.inbox.appendingPathComponent(first + ".json")
    let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: old)) as? [String: Any])
    #expect(json["replacedByID"] as? String == second && json["replacedAt"] != nil)
    _ = HandoffProposalInbox.load(state: fixture.state, directory: fixture.inbox, now: Date().addingTimeInterval(31 * 86_400))
    #expect(!FileManager.default.fileExists(atPath: old.path) && fixture.openCards().count == 10)
}

@Test func plansAndCardsReplaceEachOther() async throws {
    let fixture = try await ReplaceFixture(); defer { fixture.remove() }
    let card = try #require(text(try fixture.card("Card"))["proposal_id"] as? String)
    let first = text(try fixture.plan("First", replaces: card)), firstID = try #require(first["plan_id"] as? String)
    let open = try #require(first["open_cards"] as? [[String: Any]])
    #expect(open.count == 1 && open[0]["plan_id"] as? String == firstID && open[0]["kind"] as? String == "plan")
    #expect(open[0]["step_position"] as? Int == 1 && open[0]["total_steps"] as? Int == 2)

    // The step card's ID names its plan.
    let stepCard = try #require(first["proposal_id"] as? String)
    let second = text(try fixture.plan("Second", replaces: stepCard)), secondID = try #require(second["plan_id"] as? String)
    let replaced = try #require(second["replaced"] as? [String: Any])
    #expect(replaced["plan_id"] as? String == firstID && replaced["kind"] as? String == "plan" && replaced["withdrawn_proposal_ids"] as? [String] == [stepCard])
    #expect(fixture.stored(firstID)?.replacedByID == secondID && fixture.stored(firstID)?.steps.count == 2)
    #expect(fixture.openCards().map(\.planID) == [secondID] && fixture.openCards()[0].replacementCaption(language: .russian) == "Заменён план: First")

    let last = text(try fixture.card("Last", replaces: secondID)), lastID = try #require(last["proposal_id"] as? String)
    #expect(fixture.stored(secondID)?.replacedByID == lastID && fixture.openCards().map(\.id) == [lastID])
    // Replaced plans do not use up the limit of active plans.
    var previous = lastID
    for index in 1...12 { previous = try #require(text(try fixture.plan("Again \(index)", steps: 1, replaces: previous))["plan_id"] as? String) }
    #expect(!isError(try fixture.plan("Another")))
}

@Test func aPartlyRunPlanIsReplacedOnlyWhenNoStepIsOpen() async throws {
    var fixture = try await ReplaceFixture(); defer { fixture.remove() }
    let created = text(try fixture.plan("Partly", steps: 3)), planID = try #require(created["plan_id"] as? String)
    let steps = try #require(fixture.stored(planID)?.steps), firstCard = try #require(created["proposal_id"] as? String)
    let stepChat = try #require(fixture.state.chats.firstIndex { $0.id == "step" })

    // Each sign of a launch is enough for a refusal, and nothing is written.
    let before = try fixture.files()
    for state in [HandoffPlanStepLaunchState.preparing, .launching, .launched, .uncertain] {
        fixture.state.handoffPlanControls = [planID: HandoffPlanControl(stepLaunchStates: [steps[0].id: state])]
        try await fixture.save()
        #expect(failure(try fixture.plan("New", replaces: planID)).contains("step 1"))
    }
    fixture.state.handoffPlanControls = [planID: HandoffPlanControl(stepChatIDs: [steps[0].id: "step"])]
    try await fixture.save()
    #expect(failure(try fixture.card("New", replaces: planID)).contains("step 1"))
    fixture.state.handoffPlanControls = nil
    fixture.state.chats[stepChat].handoffPlanRef = HandoffPlanRef(planID: planID, stepID: steps[0].id)
    try await fixture.save()
    #expect(failure(try fixture.card("New", replaces: planID)).contains("step 1"))
    #expect(try fixture.files() == before)

    // Step 1 is finished; the card of step 2 waits in the step's chat.
    fixture.state.handoffPlanControls = [planID: HandoffPlanControl(stepChatIDs: [steps[0].id: "step"], stepLaunchStates: [steps[0].id: .launched])]
    try await fixture.save()
    let stepCard = try #require(text(try fixture.call("complete_handoff_step", ["summary": "Done"], chat: "step"))["next_proposal_id"] as? String)
    HandoffProposalInbox.remove(firstCard, directory: fixture.inbox)
    #expect(failure(try fixture.plan("New", replaces: firstCard)).contains("already launched or finished"))
    #expect(failure(try fixture.card("New", replaces: stepCard, chat: "step")).contains("another chat"))
    let reply = text(try fixture.plan("New", replaces: planID)), newID = try #require(reply["plan_id"] as? String)
    #expect((reply["replaced"] as? [String: Any])?["withdrawn_proposal_ids"] as? [String] == [stepCard])
    let old = try #require(fixture.stored(planID))
    #expect(old.replacedByID == newID && old.steps[0].summary == "Done" && fixture.openCards().map(\.planID) == [newID])
    // A repeated completion must not bring the withdrawn card back.
    #expect(text(try fixture.call("complete_handoff_step", ["summary": "Done"], chat: "step"))["next_step_staged"] as? Bool == false)
    #expect(fixture.openCards().map(\.planID) == [newID])

    // The app handled the replacement: a closed plan is refused, a restored one may be replaced again.
    var control = try #require(fixture.state.handoffPlanControls?[planID])
    control.replacedAt = old.replacedAt; control.closedAt = old.replacedAt
    fixture.state.handoffPlanControls = [planID: control]
    try await fixture.save()
    #expect(failure(try fixture.plan("Newer", replaces: planID)).contains("already replaced by \(newID)"))
    control.closedAt = nil
    fixture.state.handoffPlanControls = [planID: control]
    try await fixture.save()
    #expect(!isError(try fixture.plan("Newer", replaces: planID)))
}

@Test func refusedReplacementsChangeNothing() async throws {
    var fixture = try await ReplaceFixture(); defer { fixture.remove() }
    let foreign = try #require(text(try fixture.card("Foreign", chat: "other"))["proposal_id"] as? String)
    let old = try #require(text(try fixture.card("Old"))["proposal_id"] as? String)
    #expect(!isError(try fixture.card("New", replaces: old)))
    var plans: [String] = []
    for title in ["Cancelled", "Closed", "Finished"] { plans.append(try #require(text(try fixture.plan(title, steps: 1))["plan_id"] as? String)) }
    let finishedStep = try #require(fixture.stored(plans[2])?.steps[0].id)
    fixture.state.handoffPlanControls = [
        plans[0]: HandoffPlanControl(cancelledAt: Date()), plans[1]: HandoffPlanControl(closedAt: Date()),
        plans[2]: HandoffPlanControl(manualStepCompletions: [finishedStep: .init()]),
    ]
    try await fixture.save()
    let before = try fixture.files()
    for (target, reason) in [(foreign, "another chat"), (old, "already replaced"), ("1-missing", "no such"), ("../" + foreign, "no such"),
                             (UUID().uuidString, "no such"), ("hp-000000000000-000000000000", "no such"),
                             (plans[0], "cancelled"), (plans[1], "closed"), (plans[2], "finished")] {
        #expect(failure(try fixture.card("X", replaces: target)).contains(reason), "\(target)")
        #expect(failure(try fixture.plan("X", replaces: target)).contains(reason), "\(target)")
    }
    #expect(try fixture.files() == before)
}

@Test func aFailedCreationKeepsTheOldCardAndPlan() async throws {
    let fixture = try await ReplaceFixture(), manager = FileManager.default; defer { fixture.remove() }
    let card = try #require(text(try fixture.card("Card"))["proposal_id"] as? String)
    let plan = try #require(text(try fixture.plan("Plan"))["plan_id"] as? String)
    let before = try fixture.files()
    for target in [card, plan] {
        #expect(isError(try fixture.card("New", replaces: target, project: "nowhere")))
        #expect(isError(try fixture.plan("New", replaces: target, project: "nowhere")))
    }
    #expect(try fixture.files() == before)
    // The new plan file is written, its card is not.
    try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: fixture.inbox.path)
    let blocked = try fixture.plan("New", replaces: plan)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fixture.inbox.path)
    #expect(isError(blocked))
    #expect(try fixture.files() == before)
    // The new files are written, the old one cannot be marked.
    for (target, file) in [(card, fixture.inbox.appendingPathComponent(card + ".json")), (plan, HandoffPlanStore.planURL(id: plan, directory: fixture.plans))] {
        try manager.setAttributes([.immutable: true], ofItemAtPath: file.path)
        let replies = try [fixture.card("New", replaces: target), fixture.plan("New", replaces: target)]
        try manager.setAttributes([.immutable: false], ofItemAtPath: file.path)
        #expect(replies.allSatisfy { isError($0) })
        #expect(try fixture.files() == before)
    }
}
