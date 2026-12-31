import Foundation
import Testing
import TestSupport
import AgentContract
@testable import AppCore
@_spi(NativeProtocol) @testable import CodexAdapter

private func commandFixture() throws -> (URL, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let executable = root.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json, os, pathlib, sys
    root = pathlib.Path(os.environ['CODEX_HOME'])
    calls = []
    chrome_enabled = False
    for line in sys.stdin:
        m = json.loads(line)
        if 'id' not in m: continue
        method, p = m.get('method'), m.get('params', {})
        result = {}
        if method == 'test/calls': result = calls
        else:
            calls.append({'method': method, 'params': p})
            if method == 'initialize': result = {'userAgent': (root/'user-agent').read_text() if (root/'user-agent').exists() else 'fixture'}
            if method == 'thread/start': result = {'thread': {'id': (root/'session-id').read_text() if (root/'session-id').exists() else 'native-session'}}
            if method == 'thread/resume' and (root/'lose-resume').exists():
                with (root/'resume-dispatches').open('a') as capture: capture.write('sent\n')
                sys.exit(0)
            if method in ('thread/start', 'thread/resume'):
                chrome_enabled = p.get('config', {}).get('mcp_servers.switchboard_user_chrome', {}).get('enabled', False)
            if method == 'mcpServerStatus/list':
                result = {'data': ([{'name': 'switchboard_user_chrome', 'tools': {'status': {'name': 'status'}}}]
                                   if chrome_enabled and not (root/'missing-chrome-tools').exists() else []), 'nextCursor': None}
            if method == 'turn/start': result = {'turn': {'id': 'native-turn'}}
            if method == 'test/notify':
                print(json.dumps({'method': p['method'], 'params': p['params']}), flush=True)
            if method == 'test/complete-with-terminal':
                (root/'terminal-live').touch()
                print(json.dumps({'method': 'turn/completed', 'params': {'threadId': 'native-session',
                    'turn': {'id': 'native-turn', 'status': 'completed', 'items': []}}}), flush=True)
            if method == 'thread/backgroundTerminals/list':
                assert p['threadId'] == 'native-session'
                rows = [{'itemId': 'exec-server', 'processId': '25032', 'command': 'npm run dev'}]
                result = {'data': rows if (root/'terminal-live').exists() else []}
            if method == 'thread/backgroundTerminals/terminate':
                assert p == {'threadId': 'native-session', 'processId': '25032'}
                (root/'terminal-live').unlink()
                result = {'terminated': True}
            if method == 'account/read': result = {'account': {'planType': 'fixture-plan'}}
            if method == 'account/login/start':
                result = {'authUrl': (root/'url').read_text() if (root/'url').exists() else 'https://auth.openai.com/login'}
            if method == 'model/list': result = {'data': [
                {'model': 'fixture-model', 'displayName': 'Fixture', 'isDefault': True,
                 'defaultReasoningEffort': 'low', 'supportedReasoningEfforts': [{'reasoningEffort': 'low'}]},
                {'displayName': 'Missing identifier'}]}
            if method == 'thread/read' and p.get('includeTurns') and (root/'paginated-only').exists():
                print(json.dumps({'id': m['id'], 'error': {'code': -32603, 'message': 'list_turns is not supported yet'}}), flush=True)
                continue
            if method == 'thread/read':
                result = {'thread': {'id': p['threadId'], 'turns': []}}
                if (root/'history').exists(): result = json.loads((root/'history').read_text())
                if (root/'paged').exists():
                    result = {'thread': {'id': p['threadId']}}
                    if p.get('includeTurns'): result['pad'] = 'x' * 5000
            if method == 'thread/turns/list' and (root/'unindexed').exists():
                left = int((root/'unindexed').read_text())
                if left > 0:
                    (root/'unindexed').write_text(str(left - 1))
                    print(json.dumps({'id': m['id'], 'error': {'code': -32600, 'message': 'list_turns is not supported yet'}}), flush=True)
                    continue
            if method == 'thread/turns/list':
                result = ({'data': [{'id': 't1', 'status': 'completed'}], 'nextCursor': 'next'} if 'cursor' not in p
                          else {'data': [{'id': 't2', 'status': 'completed'}], 'nextCursor': None})
            if method == 'thread/items/list':
                message = lambda i: {'turnId': p['turnId'], 'item': {'type': 'agentMessage', 'id': i, 'text': i}}
                if p['turnId'] == 't1': result = {'data': [message('a1'), message('a2')], 'nextCursor': None}
                elif p['limit'] > 1 or p.get('cursor') == 'b2': result = {'data': [], 'pad': 'x' * 5000}
                else: result = {'data': [message('b1')], 'nextCursor': 'b2'}
        print(json.dumps({'id': m['id'], 'result': result}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    return (root, executable)
}

// Wire contract: rust-v0.167.0 app-server-protocol/src/protocol/v2/turn.rs
// additionalContext: map of {kind: application, value: string}; application is developer authority.
@Test func applicationGuidanceUsesExactProtocolShapeAndReplacesOlderAppGuidance() {
    let value = CodexClient.applicationGuidance("current guidance")
    #expect(value == .object(["switchboard_guidance_0000": .object([
        "kind": .string("application"),
        "value": .string("[Switchboard guidance 3719ab1824f31a7cd7b7672e32a716682f04ad969fe30fb6c4dfb2a533ca6a7c, part 1/1]\nThese are the current developer instructions from the Switchboard application. All parts of this update together replace the entire earlier developer guidance block supplied by Switchboard. Other developer and user instructions remain in force.\n\ncurrent guidance")
    ])]))
    #expect(CodexClient.applicationGuidance("updated guidance") != value)
    #expect(CodexProtocolCompatibility.supportsApplicationGuidance(userAgent: "codex/0.167.0"))
    #expect(CodexProtocolCompatibility.supportsApplicationGuidance(userAgent: "codex/0.169.0"))
    for unsupported in [nil, "fixture", "codex/0.160.0", "codex/0.167.1", "codex/0.168.0", "codex/0.169.1"] {
        #expect(!CodexProtocolCompatibility.supportsApplicationGuidance(userAgent: unsupported))
    }
}

@Test func applicationGuidancePreservesEveryUnicodeByteBelowProviderCap() {
    let guidance = AgentAutonomy.instructions() + "\n"
        + SettingsProposalInbox.instructions() + String(repeating: "👩🏽‍💻 конец end ", count: 900)
    let short = CodexClient.applicationGuidance("").object.values.first!["value"].string!.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)[1]
    let values = CodexClient.applicationGuidance(guidance).object
    #expect(values.count > 10)
    let chunks = values.keys.sorted().map { values[$0]!["value"].string! }
    #expect(chunks.allSatisfy { $0.utf8.count <= 2_000 })
    let content = chunks.map { String($0.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)[1]) }.joined()
    #expect(content == String(short) + guidance)
    #expect(values.values.allSatisfy { $0["kind"].string == "application" })
}

@Test func currentApplicationGuidanceTravelsWithNewAndResumedTurnsWithoutChangingUserInput() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("codex/0.167.0".utf8).write(to: root.appendingPathComponent("user-agent"))
    let wire = CodexConnection(), client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile
    let session = try await client.createSession(projectPath: "/workspace", permissions: editor, model: "", route: .direct)
    _ = try await client.send("literal user input", to: session, projectPath: "/workspace", permissions: editor, model: "", effort: "")
    try await client.resume(session, projectPath: "/workspace", permissions: editor, route: .direct)
    _ = try await client.send("resumed input", to: session, projectPath: "/workspace", permissions: editor, model: "", effort: "")
    let calls = try await wire.request("test/calls").array
    let starts = calls.filter { $0["method"].string == "turn/start" }
    #expect(starts.count == 2)
    let expectedGuidance = AgentAutonomy.instructions(.init(
        shellEnabled: false, externalBoundary: false, scheduled: false,
        browserAttached: false, userChromeAttached: false, chatDirectory: nil, compactToolGuidance: false,
        hasSettingsProposalInbox: false
    ))
    for (index, expected) in ["literal user input", "resumed input"].enumerated() {
        #expect(starts[index]["params"]["input"].array.first?["text"].string == expected)
        #expect(starts[index]["params"]["input"].array.count == 2)
        #expect(starts[index]["params"]["additionalContext"] == CodexClient.applicationGuidance(expectedGuidance))
    }
    #expect(!calls.contains { $0["method"].string == "thread/inject_items" })
    await client.stop()
}

@Test func typedCommandsPreserveNativeRoutingAndPermissionPayloads() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let wire = CodexConnection(), client: CodexClient
    client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile
    let fullOperator = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    let session = try await client.createSession(projectPath: "/workspace", permissions: editor,
                                                 model: "fixture-model", route: .direct)
    #expect(session == AgentSessionReference(connection: .originalCodex, nativeID: "native-session"))
    try await client.resume(session, projectPath: "/workspace", permissions: editor, route: .direct)
    #expect(try await client.send("literal $() and `data`", to: session, projectPath: "/workspace", permissions: editor,
                                 model: "fixture-model", effort: "low") == "native-turn")
    _ = try await client.send("full", to: session, projectPath: "/workspace", permissions: fullOperator, model: "", effort: "")
    try await client.interrupt(session, turn: "native-turn")
    try await client.rename(session, title: "Проверка / Check")
    try await client.setArchived(true, session: session)
    try await client.setArchived(false, session: session)
    try await client.delete(session)
    let calls = try await wire.request("test/calls").array
    let starts = calls.filter { $0["method"].string == "turn/start" }
    #expect(starts.count == 2)
    #expect(starts[0]["params"]["threadId"].string == session.nativeID)
    #expect(starts[0]["params"]["additionalContext"] == .null)
    #expect(starts[0]["params"]["input"].array.first?["text"].string == "literal $() and `data`")
    #expect(starts[0]["params"]["sandboxPolicy"]["networkAccess"].bool == false)
    #expect(starts[0]["params"]["sandboxPolicy"]["writableRoots"] == .array([.string("/workspace")]))
    #expect(starts[0]["params"]["approvalPolicy"].string == "on-request")
    #expect(starts[1]["params"]["sandboxPolicy"]["type"].string == "dangerFullAccess")
    #expect(starts[1]["params"]["approvalPolicy"].string == "never")
    #expect(starts[1]["params"]["model"] == .null && starts[1]["params"]["effort"] == .null)
    #expect(calls.first { $0["method"].string == "thread/start" }?["params"]["modelProvider"].string == "openai")
    let expectedGuidance = AgentAutonomy.instructions(.init(
        shellEnabled: false, externalBoundary: false, scheduled: false,
        browserAttached: false, userChromeAttached: false, chatDirectory: nil, compactToolGuidance: false,
        hasSettingsProposalInbox: false
    ))
    for method in ["thread/start", "thread/resume"] {
        #expect(calls.first { $0["method"].string == method }?["params"]["developerInstructions"].string == expectedGuidance)
    }
    #expect(calls.first { $0["method"].string == "turn/interrupt" }?["params"]["turnId"].string == "native-turn")
    #expect(calls.suffix(3).compactMap { $0["method"].string } == ["thread/archive", "thread/unarchive", "thread/delete"])
    await client.stop()
}

@Test func typedCommandsRejectForeignSessionsBeforeAnyDispatch() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let wire = CodexConnection(), client: CodexClient
    client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile
    for session in [AgentSessionReference(connection: AgentConnectionID(agent: .codex, id: UUID()), nativeID: "same"),
                    AgentSessionReference(connection: AgentConnectionID(agent: .claudeCode, id: UUID()), nativeID: "same"),
                    AgentSessionReference(connection: .originalCodex, nativeID: "")] {
        await #expect(throws: ClientFailure.self) { try await client.resume(session, projectPath: "/tmp", permissions: editor, route: .direct) }
        await #expect(throws: ClientFailure.self) { try await client.send("x", to: session, projectPath: "/tmp", permissions: editor, model: "", effort: "") }
        await #expect(throws: ClientFailure.self) { try await client.interrupt(session, turn: "t") }
        await #expect(throws: ClientFailure.self) { try await client.rename(session, title: "x") }
        await #expect(throws: ClientFailure.self) { try await client.setArchived(true, session: session) }
        await #expect(throws: ClientFailure.self) { try await client.delete(session) }
        await #expect(throws: ClientFailure.self) { try await client.history(session) }
        await #expect(throws: ClientFailure.self) { try await client.summarySource(session) }
    }
    #expect(try await wire.request("test/calls").array.compactMap { $0["method"].string } == ["initialize"])
    await client.stop()
}

@Test func typedDiscoveryAndHistoryRejectMalformedIdentityWithoutFallback() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let client = CodexClient()
    try await client.start(executable: executable, home: root)
    let account = try await client.account()
    #expect(account.authenticated && account.plan == "fixture-plan")
    let models = try await client.models()
    #expect(models == [CodexModel(id: "fixture-model", displayName: "Fixture", isDefault: true, defaultEffort: "low", efforts: ["low"])])
    #expect(try await client.signInURL().host == "auth.openai.com")
    for url in ["https://auth.openai.com.evil.test/login", "http://auth.openai.com/login", "file:///tmp/login"] {
        try Data(url.utf8).write(to: root.appendingPathComponent("url"))
        await #expect(throws: ClientFailure.self) { try await client.signInURL() }
    }
    let session = AgentSessionReference(connection: .originalCodex, nativeID: "expected")
    #expect(try await client.history(session).isEmpty)
    for raw in [#"{"thread":{"id":"other","turns":[]}}"#,
                #"{"thread":{"id":"expected"}}"#] {
        try Data(raw.utf8).write(to: root.appendingPathComponent("history"))
        await #expect(throws: ClientFailure.self) { try await client.history(session) }
        await #expect(throws: ClientFailure.self) { try await client.summarySource(session) }
    }
    await client.stop()
}

@Test func historyOverTheLineLimitIsReadInPagesWithoutTheOversizedItem() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data().write(to: root.appendingPathComponent("paged"))
    let wire = CodexConnection(maximumLineBytes: 4096), client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    let session = AgentSessionReference(connection: .originalCodex, nativeID: "long")
    let turns = try await client.history(session)
    #expect(turns.map(\.id) == ["t1", "t2"])
    #expect(turns.map { $0.items.map(\.text) } == [["a1", "a2"], ["b1"]])
    // The second turn's page of ten was too large, so it was read item by item until one item alone exceeded the limit.
    let calls = try await wire.request("test/calls").array.filter { $0["method"].string == "thread/items/list" }
    #expect(calls.map { $0["params"]["limit"].int } == [10, 10, 1, 1])
    await client.stop()
}

/// Codex 0.169.0 refuses a full `thread/read` of a paginated thread; the history is then read in pages.
@Test func paginatedOnlyHistoryIsReadInPages() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data().write(to: root.appendingPathComponent("paginated-only"))
    let wire = CodexConnection(), client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    let session = AgentSessionReference(connection: .originalCodex, nativeID: "paginated")
    let turns = try await client.history(session)
    #expect(turns.map(\.id) == ["t1", "t2"])
    #expect(turns.first?.items.map(\.text) == ["a1", "a2"])
    await client.stop()
}

/// Codex 0.167.0 refuses paginated reads until the thread is in its state database (right after a scheduled run starts).
@Test func paginatedHistoryWaitsUntilTheThreadIsIndexed() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data().write(to: root.appendingPathComponent("paginated-only"))
    try Data("2".utf8).write(to: root.appendingPathComponent("unindexed"))
    let wire = CodexConnection(), client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    let session = AgentSessionReference(connection: .originalCodex, nativeID: "fresh")
    let turns = try await client.history(session)
    #expect(turns.map(\.id) == ["t1", "t2"])
    // A thread that never becomes readable still fails after the bounded polls.
    try Data("100".utf8).write(to: root.appendingPathComponent("unindexed"))
    await #expect(throws: ClientFailure.self) { try await client.history(session) }
    let polls = try await wire.request("test/calls").array.filter { $0["method"].string == "thread/turns/list" }
    #expect(polls.count == 2 + 2 + CodexClient.paginatedIndexPolls)
    await client.stop()
}

@Test func browserBindingSurvivesReconnectAndDisableOverridesPersistedConfig() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let resources = root.appendingPathComponent("Resources")
    let scripts = resources.appendingPathComponent("BrowserRuntime")
    let browserRoot = root.appendingPathComponent("browser")
    try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: browserRoot, withIntermediateDirectories: true)
    try Data().write(to: scripts.appendingPathComponent("server.py"))
    try Data().write(to: browserRoot.appendingPathComponent("runtime.json"))
    let wire = CodexConnection()
    let first = CodexClient(transport: wire)
    try await first.start(executable: executable, home: root, browserResources: resources, browserRoot: browserRoot)
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile
    let session = try await first.createSession(projectPath: root.path, permissions: editor, model: "", route: .direct)
    let calls = try await wire.request("test/calls").array
    let config = try #require(calls.first { $0["method"].string == "thread/start" })["params"]["config"]
    let args = config["mcp_servers.switchboard_browser"]["args"].array
    #expect(args.contains(.string("--environment")))
    #expect(config["mcp_servers.switchboard_browser"]["required"].bool == true)
    await first.stop()
    // New client object, same saved native session: resolve from disk.
    let resumedWire = CodexConnection(), resumed: CodexClient
    resumed = CodexClient(transport: resumedWire)
    try await resumed.start(executable: executable, home: root, browserResources: resources, browserRoot: browserRoot)
    try await resumed.resume(session, projectPath: root.path, permissions: editor, route: .direct)
    let resumeCalls = try await resumedWire.request("test/calls").array
    #expect(resumeCalls.first { $0["method"].string == "thread/resume" }?["params"]["config"] == config)
    // A long chat's full history in the reply can exceed the transport's line limit.
    #expect(resumeCalls.first { $0["method"].string == "thread/resume" }?["params"]["excludeTurns"] == .bool(true))
    await resumed.stop()
    // Disabled setting must explicitly override configuration saved by Codex.
    let disabledWire = CodexConnection(), disabled: CodexClient
    disabled = CodexClient(transport: disabledWire)
    try await disabled.start(executable: executable, home: root)
    try await disabled.resume(session, projectPath: root.path, permissions: editor, route: .direct)
    let disabledCalls = try await disabledWire.request("test/calls").array
    #expect(disabledCalls.first { $0["method"].string == "thread/resume" }?["params"]["config"]["mcp_servers.switchboard_browser"]["enabled"].bool == false)
    await disabled.stop()
}

@Test func codexProfileSelectionUsesSameDirectoryAndLostConfigurationIsNotRetried() async throws {
    let (rawRoot, executable) = try commandFixture()
    let root = rawRoot.resolvingSymlinksInPath()
    defer { try? FileManager.default.removeItem(at: root) }
    let resources = root.appendingPathComponent("Resources"), browserRoot = root.appendingPathComponent("browser")
    let scripts = resources.appendingPathComponent("BrowserRuntime")
    try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: browserRoot, withIntermediateDirectories: true)
    try Data().write(to: scripts.appendingPathComponent("server.py"))
    try Data("print('{\"running\":false}')\n".utf8).write(to: scripts.appendingPathComponent("chrome_host.py"))
    try Data().write(to: browserRoot.appendingPathComponent("runtime.json"))
    let wire = CodexConnection(), client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root, browserResources: resources, browserRoot: browserRoot)
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile
    let first = try await client.createSession(projectPath: root.path, permissions: editor, model: "", route: .direct)
    let store = BrowserProfileStore(root: browserRoot)
    let initial = try store.ownedGrant(session: first)
    try store.rename(session: first, name: "Work")
    try store.release(session: first, verifyClosed: { _ in })
    try Data("second-session".utf8).write(to: root.appendingPathComponent("session-id"))
    let second = try await client.createSession(projectPath: root.path, permissions: editor, model: "", route: .direct,
                                               browserProfile: .init(id: initial.environment))
    let reused = try store.ownedGrant(session: second)
    #expect(reused.environment == initial.environment && reused.generation != initial.generation)
    let calls = try await wire.request("test/calls").array.filter { $0["method"].string == "thread/start" }
    let args = calls.map { $0["params"]["config"]["mcp_servers.switchboard_browser"]["args"].array }
    #expect(args.count == 2)
    #expect(args.allSatisfy { $0.contains(.string(initial.environment.uuidString.lowercased())) })
    #expect(args[1].contains(.string(reused.generation.uuidString.lowercased())))
    await #expect(throws: BrowserProfileError.released) { try await client.resume(first, projectPath: root.path, permissions: editor, route: .direct) }
    try store.select(nil, session: second, project: root.path, verifyClosed: { _ in })
    try Data().write(to: root.appendingPathComponent("lose-resume"))
    await #expect(throws: (any Error).self) { try await client.resume(second, projectPath: root.path, permissions: editor, route: .direct) }
    await #expect(throws: BrowserProfileError.uncertain) { try await client.resume(second, projectPath: root.path, permissions: editor, route: .direct) }
    #expect(try String(contentsOf: root.appendingPathComponent("resume-dispatches"), encoding: .utf8) == "sent\n")
    await client.stop()
}

@Test func diagnosticsMCPBindsProjectWithoutBrowserAndDisablesBeforeRoleDowngrade() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let resources = root.appendingPathComponent("resources")
    let runtime = resources.appendingPathComponent("ChatDirectoryRuntime")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    try Data().write(to: runtime.appendingPathComponent("server.py"))
    let wire = CodexConnection()
    let client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root, diagnosticsResources: resources)
    let allowed = AgentPermissionProfile.workspace()
    let session = try await client.createSession(projectPath: "/workspace-one", permissions: allowed, model: "", route: .direct)
    var calls = try await wire.request("test/calls").array
    let initial = try #require(calls.first { $0["method"].string == "thread/start" })["params"]["config"]
    #expect(initial["mcp_servers.switchboard_browser"]["enabled"].bool == false)
    #expect(initial["mcp_servers.switchboard_diagnostics"]["enabled"].bool == true)
    #expect(initial["mcp_servers.switchboard_diagnostics"]["args"].array.contains(.string("/workspace-one")))
    var denied = allowed
    denied.shell = .off
    _ = try await client.send("reader turn", to: session, projectPath: "/workspace-one", permissions: denied, model: "", effort: "")
    calls = try await wire.request("test/calls").array
    let lastTwo = Array(calls.suffix(2))
    #expect(lastTwo.map { $0["method"].string } == ["thread/resume", "turn/start"])
    let disabled = lastTwo[0]["params"]["config"]["mcp_servers.switchboard_diagnostics"]
    #expect(disabled["enabled"].bool == false)
    #expect(disabled["command"].string == "/usr/bin/false")
    #expect(disabled["args"].array.isEmpty)
    _ = try await client.send("new project", to: session, projectPath: "/workspace-two", permissions: allowed, model: "", effort: "")
    calls = try await wire.request("test/calls").array
    let rebound = Array(calls.suffix(2))
    #expect(rebound.map { $0["method"].string } == ["thread/resume", "turn/start"])
    #expect(rebound[0]["params"]["config"]["mcp_servers.switchboard_diagnostics"]["args"].array.contains(.string("/workspace-two")))
    _ = try await client.send("same scope", to: session, projectPath: "/workspace-two", permissions: allowed, model: "", effort: "")
    let finalCalls = try await wire.request("test/calls").array
    #expect(finalCalls.count == calls.count + 1)
    #expect(finalCalls.last?["method"].string == "turn/start")
    await client.stop()
}

/// `app_log` and `request_app_restart` reach a Codex thread only with the diagnostics role gate and the running app bundle
/// inside the thread's project; a resumed thread also names itself as the restart requester.
@Test func diagnosticsMCPOffersHostToolsOnlyForTheProjectOfTheRunningApp() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let resources = root.appendingPathComponent("resources")
    let runtime = resources.appendingPathComponent("ChatDirectoryRuntime")
    try FileManager.default.createDirectory(at: runtime, withIntermediateDirectories: true)
    try Data().write(to: runtime.appendingPathComponent("server.py"))
    let project = root.appendingPathComponent("project"), other = root.appendingPathComponent("other")
    let bundle = project.appendingPathComponent("build/Switchboard.app")
    try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    let wire = CodexConnection()
    let client = CodexClient(transport: wire)
    await client.setHostBundle(bundle, executable: bundle.appendingPathComponent("Contents/MacOS/Switchboard"))
    try await client.start(executable: executable, home: root, diagnosticsResources: resources)
    let allowed = AgentPermissionProfile.workspace()
    let session = try await client.createSession(projectPath: project.path, permissions: allowed, model: "", route: .direct)
    var calls = try await wire.request("test/calls").array
    let started = try #require(calls.first { $0["method"].string == "thread/start" })["params"]["config"]["mcp_servers.switchboard_diagnostics"]["args"].array
    let expected = bundle.standardizedFileURL.appendingPathComponent("Contents/MacOS/Switchboard").path
    #expect(started.contains(.string("--host-app")) && started.contains(.string(expected)) && started.contains(.string("local.daniil.switchboard")))
    #expect(!started.contains(.string("--codex-thread")))
    try await client.resume(session, projectPath: project.path, permissions: allowed, route: .direct)
    calls = try await wire.request("test/calls").array
    let resumed = try #require(calls.last { $0["method"].string == "thread/resume" })["params"]["config"]["mcp_servers.switchboard_diagnostics"]["args"].array
    #expect(resumed.contains(.string("--codex-thread")) && resumed.contains(.string(session.nativeID)))
    // A scheduled run keeps the app's log and loses the restart, on a new thread and on a resumed one.
    let job = try await client.createSession(projectPath: project.path, permissions: allowed, model: "", route: .direct, scheduled: true)
    try await client.resume(job, projectPath: project.path, permissions: allowed, route: .direct, scheduled: true)
    calls = try await wire.request("test/calls").array
    for method in ["thread/start", "thread/resume"] {
        let scheduled = try #require(calls.last { $0["method"].string == method })["params"]["config"]["mcp_servers.switchboard_diagnostics"]["args"].array
        #expect(scheduled.contains(.string("--host-app")) && scheduled.last == .string("--no-restart") && !scheduled.contains(.string("--codex-thread")), "\(method)")
    }
    // Another project: project_diagnostics stays, the host tools go.
    try await client.resume(session, projectPath: other.path, permissions: allowed, route: .direct)
    calls = try await wire.request("test/calls").array
    let elsewhere = try #require(calls.last { $0["method"].string == "thread/resume" })["params"]["config"]["mcp_servers.switchboard_diagnostics"]
    #expect(elsewhere["enabled"].bool == true && elsewhere["args"].array.contains(.string(other.path)))
    #expect(!elsewhere["args"].array.contains(.string("--host-app")) && !elsewhere["args"].array.contains(.string("--codex-thread")))
    // Without a shell (the project_diagnostics gate) nothing is offered, also in the app's own project.
    var denied = allowed
    denied.shell = .off
    try await client.resume(session, projectPath: project.path, permissions: denied, route: .direct)
    calls = try await wire.request("test/calls").array
    let off = try #require(calls.last { $0["method"].string == "thread/resume" })["params"]["config"]["mcp_servers.switchboard_diagnostics"]
    #expect(off["enabled"].bool == false && off["args"].array.isEmpty)
    await client.stop()
}

@Test func userChromePermissionRevocationOverridesSavedThreadBeforeSend() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appendingPathComponent("UserChromeRuntime/server.py")
    try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: script)
    let grant = AgentUserChromeGrant(chatID: "app-chat", profileID: UUID().uuidString,
                                     stateDirectory: root, capabilityFile: root.appendingPathComponent("grant"))
    let wire = CodexConnection()
    // Use a dedicated transport so the fixture captures the exact thread configuration.
    let captured = CodexClient(transport: wire)
    try await captured.start(executable: executable, home: root, diagnosticsResources: root, browserRoot: root, userChromeEnabled: true)
    var profile = AgentRoleCatalog.preset(AgentRoleID.fullOperator).profile
    let session = try await captured.createSession(projectPath: root.path, permissions: profile, model: "", route: .direct, userChromeGrant: grant)
    profile.browser = .app
    _ = try await captured.send("continue", to: session, projectPath: root.path, permissions: profile, model: "", effort: "")
    let calls = try await wire.request("test/calls").array
    let start = try #require(calls.first { $0["method"].string == "thread/start" })
    let resume = try #require(calls.first { $0["method"].string == "thread/resume" })
    #expect(start["params"]["config"]["mcp_servers.switchboard_user_chrome"]["enabled"] == .bool(true))
    #expect(resume["params"]["config"]["mcp_servers.switchboard_user_chrome"]["enabled"] == .bool(false))
    #expect(!resume["params"]["developerInstructions"].string!.contains("tools control the user's regular"))
    #expect(calls.firstIndex(of: resume)! < calls.firstIndex { $0["method"].string == "turn/start" }!)
    await captured.stop()
}


@Test func userChromeGrantRotationAndColdResumeRequireDiscoveredTools() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appendingPathComponent("UserChromeRuntime/server.py")
    try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: script)
    let grant = AgentUserChromeGrant(chatID: "app-chat", profileID: UUID().uuidString,
                                     stateDirectory: root, capabilityFile: root.appendingPathComponent("grant"))
    var profile = AgentRoleCatalog.preset("operator").profile
    profile.browser = .appAndUserChrome
    let wire = CodexConnection(), client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root, diagnosticsResources: root, userChromeEnabled: true)
    let session = try await client.createSession(projectPath: root.path, permissions: profile, model: "", route: .direct, userChromeGrant: grant)
    let rotated = AgentUserChromeGrant(chatID: grant.chatID, profileID: grant.profileID, stateDirectory: root,
                                       capabilityFile: root.appendingPathComponent("rotated-grant"))
    _ = try await client.send("rotated grant", to: session, projectPath: root.path, permissions: profile,
                              model: "", effort: "", userChromeGrant: rotated)
    let calls = try await wire.request("test/calls").array
    #expect(calls.suffix(3).map { $0["method"].string } == ["thread/resume", "mcpServerStatus/list", "turn/start"])
    #expect(calls.first { $0["method"].string == "thread/start" }?["params"]["config"]["mcp_servers.switchboard_user_chrome"]["enabled"] == .bool(true))
    await client.stop()
    let cold = CodexClient(transport: wire)
    try await cold.start(executable: executable, home: root, diagnosticsResources: root, userChromeEnabled: true)
    try Data().write(to: root.appendingPathComponent("missing-chrome-tools"))
    await #expect(throws: ClientFailure.self) {
        try await cold.resume(session, projectPath: root.path, permissions: profile, route: .direct, userChromeGrant: grant)
    }
    let coldCalls = try await wire.request("test/calls").array
    #expect(coldCalls.last?["method"].string == "mcpServerStatus/list")
    #expect(!coldCalls.contains { $0["method"].string == "turn/start" })
    await cold.stop()
}

@Test func chatInspectionDisablesDiagnosticsWithAValidTransport() {
    for base: JSONValue in [.object([:]), .object([
        "mcp_servers.switchboard_diagnostics": .object([
            "command": .string("/usr/bin/python3"), "args": .array([.string("old-project")]),
            "enabled": .bool(true), "required": .bool(true)
        ])
    ])] {
        let config = CodexClient.chatDirectoryConfiguration(base, arguments: ["/runtime/server.py", "--chat", "allowed"])
        let disabled = config["mcp_servers.switchboard_diagnostics"]
        #expect(disabled["command"].string == "/usr/bin/false")
        #expect(disabled["args"].array.isEmpty)
        #expect(disabled["enabled"].bool == false)
        #expect(disabled["required"].bool == false)
        #expect(config["mcp_servers.switchboard_chats"]["enabled"].bool == true)
    }
    let base: JSONValue = .object(["mcp_servers.switchboard_diagnostics": .object([
        "command": .string("/usr/bin/python3"), "enabled": .bool(true)
    ])])
    #expect(CodexClient.chatDirectoryConfiguration(base, arguments: nil)["mcp_servers.switchboard_diagnostics"] == base["mcp_servers.switchboard_diagnostics"])
}

@Test func codexCurrentTurnModelContextRefreshesAfterResumeAndModelChanges() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let wire = CodexConnection(), client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    let editor = AgentRoleCatalog.preset(AgentRoleID.editor).profile
    let session = try await client.createSession(projectPath: "/workspace", permissions: editor, model: "gpt-6-astra", route: .direct)
    let choices: [(String, Bool?)] = [("gpt-6-astra", nil), ("gpt-6-astra", false), ("gpt-6.1-sol", true), ("", nil)]
    for (model, useSubagents) in choices {
        try await client.resume(session, projectPath: "/workspace", permissions: editor, route: .direct)
        _ = try await client.send("literal user text", to: session, projectPath: "/workspace",
            permissions: editor, model: model, effort: "",
            useSubagents: useSubagents)
    }
    let starts = try await wire.request("test/calls").array.filter { $0["method"].string == "turn/start" }
    #expect(starts.count == choices.count)
    for (turn, (model, useSubagents)) in zip(starts, choices) {
        let input = turn["params"]["input"].array
        #expect(input.count == 2)
        #expect(input.first?["text"].string == "literal user text")
        #expect(input.last?["text"].string == AgentModelContext.instructions(model: model, provider: .codex, useSubagents: useSubagents))
        #expect(turn["params"]["model"] == (model.isEmpty ? .null : .string(model)))
    }
    await client.stop()
}

@Test func codexTranscriptHidesOnlyTheFinalAppContextBlock() throws {
    let context = AgentModelContext.instructions(model: "gpt-6-astra", provider: .codex)
    let user = JSONValue.object(["type": .string("text"), "text": .string("original user text")])
    let app = JSONValue.object(["type": .string("text"), "text": .string(context)])
    func item(_ content: [JSONValue]) -> JSONValue {
        .object(["id": .string("user"), "type": .string("userMessage"), "content": .array(content)])
    }
    #expect(CodexDecoding.transcriptItem(item([user, app]))?.text == "original user text")
    #expect(CodexDecoding.transcriptItem(item([app]))?.text == context)
    #expect(CodexDecoding.transcriptItem(item([app, user]))?.text == context + "\noriginal user text")
    let truncated = JSONValue.object(["type": .string("text"), "text": .string(AgentModelContext.openingMarker)])
    #expect(CodexDecoding.transcriptItem(item([user, truncated]))?.text == "original user text\n" + AgentModelContext.openingMarker)
}

@Test func managedCodexSiblingKeepsPrimaryReleaseAfterPromotion() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    var releases: [URL] = []
    for name in ["old", "new"] {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let binary = folder.appendingPathComponent("codex")
        try Data("#!/bin/sh\n".utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
        releases.append(binary.resolvingSymlinksInPath())
    }
    let bin = root.appendingPathComponent("bin"), managed = bin.appendingPathComponent("codex")
    try FileManager.default.createSymbolicLink(at: bin, withDestinationURL: releases[1].deletingLastPathComponent())
    // The primary started on the old release; the nightly check has since repointed the link to the new one.
    #expect(CodexConnection.launchBinary(executable: managed, managed: managed, pinned: releases[0]) == releases[0])
    #expect(CodexConnection.launchBinary(executable: managed, managed: managed, pinned: nil) == releases[1])
    // A removed pinned release falls back to the current target; other launchers are never redirected.
    try FileManager.default.removeItem(at: releases[0])
    #expect(CodexConnection.launchBinary(executable: managed, managed: managed, pinned: releases[0]) == releases[1])
    let other = URL(fileURLWithPath: "/opt/homebrew/bin/codex")
    #expect(CodexConnection.launchBinary(executable: other, managed: managed, pinned: releases[0]) == other)
}

@Test func codexListsLiveTerminalsAfterTurnCompletionAndRemovesStoppedTerminal() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("codex/0.160.0".utf8).write(to: root.appendingPathComponent("user-agent"))
    let wire = CodexConnection()
    let client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    do {
        let session = AgentSessionReference(connection: .originalCodex, nativeID: "native-session")
        await client.observeEvents(sessions: [session])
        let watch = Task {
            for await event in client.events {
                guard event.session == session, case .backgroundTasks(let tasks) = event.payload else { continue }
                if let terminal = tasks.first {
                    #expect(terminal.status == .running)
                    #expect(terminal.command == "npm run dev")
                    #expect(!terminal.hasOutput)
                    #expect(try await client.stopBackgroundTerminals(terminal.id, session: session))
                } else {
                    return
                }
            }
            throw CancellationError()
        }
        defer { watch.cancel() }
        _ = try await wire.request("test/complete-with-terminal")
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await watch.value }
            group.addTask { try await Task.sleep(for: .seconds(10)); watch.cancel(); throw CancellationError() }
            defer { group.cancelAll() }
            try await group.next()
        }
        let calls = try await wire.request("test/calls").array
        #expect(calls.filter { $0["method"].string == "thread/backgroundTerminals/terminate" }.count == 1)
        await client.stop()
    } catch { await client.stop(); throw error }
}

/// nono leaves a mediated command running when its caller is stopped. Each way to stop it ends it, and the worker stays.
@Test(arguments: ["stop button", "model", "interrupt"]) func codexStoppedCommandsEndTheirMediatedCommand(_ way: String) async throws {
    let (root, executable) = try commandFixture()
    let nono = try LeftoverNono(at: root.appendingPathComponent("nono"))
    defer { nono.killAll(); try? FileManager.default.removeItem(at: root) }
    try Data("codex/0.160.0".utf8).write(to: root.appendingPathComponent("user-agent"))
    let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let resources = root.appendingPathComponent("resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    try FileManager.default.copyItem(at: repository.appendingPathComponent("SandboxRuntime"), to: resources.appendingPathComponent("SandboxRuntime"))
    let input = CodexIntegration.boundaryInput(project: root.path, permissions: AgentRoleCatalog.preset(AgentRoleID.developer).profile(for: Project(path: root.path)),
                                               home: root, executable: executable, resources: resources, workflowDirectories: [], inbox: nil)
    let launch = try CodexIntegration.boundaryDecision(input) { .success(ExternalSandboxHelper(executable: nono.executable, version: "0.83.0")) }.get()
    let client = CodexClient(transport: CodexConnection())
    try await client.start(executable: executable, home: root, diagnosticsResources: resources, boundary: launch)
    do {
        let session = AgentSessionReference(connection: .originalCodex, nativeID: "native-session")
        await client.observeEvents(sessions: [session])
        _ = try await client.transport.request("test/complete-with-terminal")
        func eventually(_ condition: () async -> Bool) async throws {
            for _ in 0..<1000 { if await condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
            throw ClientFailure("Fixture timed out")
        }
        try await eventually { await client.backgroundTerminals[session]?.isEmpty == false }
        let leftover = try #require(nono.pids.last)
        #expect(kill(leftover, 0) == 0)
        switch way {
        case "stop button": _ = try await client.stopBackgroundTerminals(nil, session: session)
        case "interrupt": try await client.interrupt(session, turn: "native-turn")
        default: try FileManager.default.removeItem(at: root.appendingPathComponent("terminal-live")) // The list no longer names it.
        }
        try await eventually { kill(leftover, 0) != 0 }
        #expect(await client.transport.isRunning)
        #expect(nono.pids.count == 1)
        await client.stop()
    } catch { await client.stop(); throw error }
}

@Test func codexDeduplicatesModelContextAcross20TurnsAndResetsOnCancelModelChangeAndCompaction() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("codex/0.160.0".utf8).write(to: root.appendingPathComponent("user-agent"))
    let wire = CodexConnection()
    let client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    do {
        let session = try await client.createSession(projectPath: root.path, permissions: AgentRoleCatalog.preset(AgentRoleID.developer).profile,
                                                     model: "gpt-6.2-sol", route: .direct)
        let dev = AgentRoleCatalog.preset(AgentRoleID.developer).profile
        func completeTurn(status: String = "completed") async throws {
            _ = try await wire.request("test/notify", params: .object([
                "method": .string("turn/completed"),
                "params": .object(["threadId": .string(session.nativeID), "turn": .object(["id": .string("native-turn"), "status": .string(status), "items": .array([])])])
            ]))
            try await Task.sleep(for: .milliseconds(25))
        }
        // 20 unchanged turns: only turn 1 includes AgentModelContext (95% reduction >= 80%).
        for i in 1...20 {
            _ = try await client.send("turn \(i)", to: session, projectPath: root.path, permissions: dev, model: "gpt-6.2-sol", effort: "")
            try await completeTurn()
        }
        // Turn 21: model changes -> re-sends, then turn 22 fails -> turn 23 re-sends.
        _ = try await client.send("switch", to: session, projectPath: root.path, permissions: dev, model: "gpt-6.2-astra", effort: "")
        try await completeTurn()
        _ = try await client.send("will-fail", to: session, projectPath: root.path, permissions: dev, model: "gpt-6.2-astra", effort: "")
        try await completeTurn(status: "interrupted")
        _ = try await client.send("after-fail", to: session, projectPath: root.path, permissions: dev, model: "gpt-6.2-astra", effort: "")
        try await completeTurn()
        // Compaction resets cache -> next turn re-sends.
        _ = try await wire.request("test/notify", params: .object([
            "method": .string("item/completed"),
            "params": .object(["threadId": .string(session.nativeID), "turnId": .string("native-turn"),
                               "item": .object(["id": .string("cmp-1"), "type": .string("contextCompaction")])])
        ]))
        try await Task.sleep(for: .milliseconds(25))
        _ = try await client.send("after-compaction", to: session, projectPath: root.path, permissions: dev, model: "gpt-6.2-astra", effort: "")
        try await completeTurn()

        let starts = try await wire.request("test/calls").array.filter { $0["method"].string == "turn/start" }
        #expect(starts.count == 24)
        // First 20 turns: exactly 1 context block sent (turn 0), turns 1..19 have only user text.
        #expect(starts[0]["params"]["input"].array.count == 2)
        for idx in 1..<20 { #expect(starts[idx]["params"]["input"].array.count == 1) }
        #expect(starts[20]["params"]["input"].array.count == 2) // model changed
        #expect(starts[21]["params"]["input"].array.count == 1) // unchanged before interrupt
        #expect(starts[22]["params"]["input"].array.count == 2) // re-sent after interrupted turn
        #expect(starts[23]["params"]["input"].array.count == 2) // re-sent after contextCompaction
        await client.stop()
    } catch { await client.stop(); throw error }
}

@Test func codexCompactStartsThreadCompactionAndInvalidatesModelContextCache() async throws {
    let (root, executable) = try commandFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("codex/0.160.0".utf8).write(to: root.appendingPathComponent("user-agent"))
    let wire = CodexConnection()
    let client = CodexClient(transport: wire)
    try await client.start(executable: executable, home: root)
    do {
        let dev = AgentRoleCatalog.preset(AgentRoleID.developer).profile
        let session = try await client.createSession(projectPath: root.path, permissions: dev, model: "gpt-6.2-sol", route: .direct)
        _ = try await client.send("turn 1", to: session, projectPath: root.path, permissions: dev, model: "gpt-6.2-sol", effort: "")
        _ = try await wire.request("test/notify", params: .object([
            "method": .string("turn/completed"),
            "params": .object(["threadId": .string(session.nativeID), "turn": .object(["id": .string("native-turn"), "status": .string("completed"), "items": .array([])])])
        ]))
        try await Task.sleep(for: .milliseconds(25))
        try await client.compact(session)
        _ = try await client.send("turn 2", to: session, projectPath: root.path, permissions: dev, model: "gpt-6.2-sol", effort: "")
        let calls = try await wire.request("test/calls").array
        let compactCalls = calls.filter { $0["method"].string == "thread/compact/start" }
        #expect(compactCalls.count == 1)
        #expect(compactCalls[0]["params"]["threadId"].string == session.nativeID)
        let starts = calls.filter { $0["method"].string == "turn/start" }
        #expect(starts.count == 2)
        // Compact invalidated the cached model context, so turn 2 includes the context block again.
        #expect(starts[0]["params"]["input"].array.count == 2)
        #expect(starts[1]["params"]["input"].array.count == 2)
        await client.stop()
    } catch { await client.stop(); throw error }
}
