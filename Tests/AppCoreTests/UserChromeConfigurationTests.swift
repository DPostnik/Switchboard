@testable import CodexAdapter
import AgentContract
@testable import AppCore
import Darwin
import Foundation
import os
import Testing
import TestSupport

@Test func userChromeHonorsRoleGlobalToggleAndScheduledIsolation() throws {
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let grant = AgentUserChromeGrant(chatID: "chat", profileID: UUID().uuidString,
                                     stateDirectory: missing, capabilityFile: missing.appendingPathComponent("grant"))
    for browser in [AgentPermissionProfile.Browser.off, .app, .appAndUserChrome] {
        var profile = AgentRoleCatalog.preset("operator").profile
        profile.browser = browser
        for enabled in [false, true] {
            for scheduled in [false, true] {
                for authority in [nil, grant] where !enabled || browser != .appAndUserChrome || scheduled || authority == nil {
                    let config = try UserChromeConfiguration.configuration(enabled: enabled, permissions: profile, scheduled: scheduled,
                                                                            resources: missing, grant: authority)
                    let server = config["mcp_servers.switchboard_user_chrome"]
                    #expect(server["enabled"] == .bool(false))
                    #expect(server["command"] == .string("/usr/bin/false"))
                }
            }
        }
    }
}

@Test func userChromeUsesBundledExtensionAdapterWithExplicitChatAndProfileAuthority() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let script = root.appendingPathComponent("UserChromeRuntime/server.py")
    try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: script)
    var profile = AgentRoleCatalog.preset("operator").profile
    profile.browser = .appAndUserChrome
    let grant = AgentUserChromeGrant(chatID: "chat-id", profileID: UUID().uuidString,
                                     stateDirectory: root, capabilityFile: root.appendingPathComponent("private-grant"))
    let config = try UserChromeConfiguration.configuration(enabled: true, permissions: profile, scheduled: false, resources: root, grant: grant)
    let server = config["mcp_servers.switchboard_user_chrome"]
    #expect(server["enabled"] == .bool(true))
    #expect(server["required"] == .bool(true))
    #expect(server["command"] == .string("/usr/bin/python3"))
    #expect(server["args"].array.map(\.string) == ["-I", script.path, "mcp", "--state-dir", root.path,
        "--chat-id", grant.chatID, "--profile-id", grant.profileID, "--capability-file", grant.capabilityFile.path])
    let invalid = AgentUserChromeGrant(chatID: "chat", profileID: grant.profileID, stateDirectory: root,
                                       capabilityFile: root.deletingLastPathComponent().appendingPathComponent("outside"))
    #expect(throws: (any Error).self) {
        try UserChromeConfiguration.configuration(enabled: true, permissions: profile, scheduled: false, resources: root, grant: invalid)
    }
}

/// Mirrors real Codex: resume on a loaded thread keeps its original MCP configuration,
/// and a thread's writer lock stays with the process that loaded it until that process unloads it.
@Test func userChromeRoleChangeUsesColdWorkerWithoutChangingOtherChatsOrAccount() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("UserChromeRuntime"), withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("UserChromeRuntime/server.py"))
    let executable = root.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json,os,pathlib,sys
    root=pathlib.Path(os.environ['CODEX_HOME']); loaded={}
    locks=root/'locks'; locks.mkdir(exist_ok=True)
    unload_now=any(a=='-c' and b=='thread_unload_delay_secs=0' for a,b in zip(sys.argv,sys.argv[1:]))
    def alive(pid):
        try: os.kill(pid,0); return True
        except OSError: return False
    def writer(tid):
        lock=locks/tid
        return int(lock.read_text()) if lock.exists() and alive(int(lock.read_text())) else None
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method'];p=m.get('params',{});result={}
        tid=p.get('threadId','session')
        enabled=p.get('config',{}).get('mcp_servers.switchboard_user_chrome',{}).get('enabled',False)
        if method in ('thread/start','thread/resume') and writer(tid) not in (None,os.getpid()):
            with (root/'calls.jsonl').open('a') as f: f.write(json.dumps({'method':method+':conflict','pid':os.getpid()})+'\n')
            print(json.dumps({'id':m['id'],'error':{'code':-32600,'message':'thread '+tid+' already has an active writer'}}),flush=True)
            continue
        if method=='initialize': result={'userAgent':'codex/0.160.0 fixture'}
        if method=='thread/start': loaded[tid]=enabled;(locks/tid).write_text(str(os.getpid()));result={'thread':{'id':tid}}
        if method=='thread/resume' and tid not in loaded: loaded[tid]=enabled;(locks/tid).write_text(str(os.getpid()))
        if method=='thread/unsubscribe':
            result={'status':'unsubscribed' if tid in loaded else 'notLoaded'}
            if tid in loaded and unload_now: del loaded[tid];(locks/tid).unlink()
        if method=='thread/loaded/list': result={'data':list(loaded)}
        if method=='mcpServerStatus/list':
            result={'data':[{'name':'switchboard_user_chrome','tools':({'status':{'name':'status'}} if loaded.get(tid) else {})}]}
        if method=='turn/start':result={'turn':{'id':'turn'}}
        if method=='thread/read':result={'thread':{'id':tid,'turns':[]}}
        with (root/'calls.jsonl').open('a') as f:
            f.write(json.dumps({'method':method,'pid':os.getpid(),'enabled':loaded.get(tid,False)})+'\n')
        print(json.dumps({'id':m['id'],'result':result}),flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let integration = CodexIntegration()
    let app = AgentClient(integration: integration)
    let descriptor = try await app.start(.init(executable: executable, home: root, resources: root, userChromeEnabled: true))
    var permissions = AgentRoleCatalog.preset("operator").profile
    permissions.browser = .app
    let session = try await app.createSession(projectPath: root.path, permissions: permissions, model: "", route: .direct)
    let grant = AgentUserChromeGrant(chatID: "app-chat", profileID: UUID().uuidString,
                                     stateDirectory: root, capabilityFile: root.appendingPathComponent("grant"))
    permissions.browser = .appAndUserChrome
    try await app.resume(session, projectPath: root.path, permissions: permissions, route: .direct, userChromeGrant: grant)
    #expect(try await app.descriptor().context == descriptor.context)
    _ = try await app.send("Chrome permitted", to: session, projectPath: root.path, permissions: permissions,
                            model: "", effort: "", userChromeGrant: grant)
    _ = try await app.history(session)
    permissions.browser = .app
    _ = try await app.send("Chrome revoked", to: session, projectPath: root.path, permissions: permissions, model: "", effort: "")
    #expect(try await app.descriptor().context == descriptor.context)
    let calls = try String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map {
        try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
    }
    let creation = try #require(calls.first { $0["method"].string == "thread/start" })
    let turns = calls.filter { $0["method"].string == "turn/start" }
    #expect(turns.count == 2)
    #expect(turns[0]["pid"] != creation["pid"])
    #expect(turns[0]["enabled"] == .bool(true))
    #expect(turns[1]["pid"] != turns[0]["pid"])
    #expect(turns[1]["enabled"] == .bool(false))
    #expect(calls.first { $0["method"].string == "thread/read" }?["pid"] == turns[0]["pid"])
    #expect(!calls.contains { $0["method"].string?.hasSuffix(":conflict") == true })
    let releases = calls.filter { $0["method"].string == "thread/unsubscribe" }.map { $0["pid"] }
    #expect(releases == [creation["pid"], turns[0]["pid"]])
    await app.stop()
}

/// A subagent's thread completes inside the parent's turn on the same Chrome worker. Stopping the worker
/// then aborted the parent turn and sent the next request to a process without the thread ("thread not found").
@Test func userChromeWorkerSurvivesSubagentTurnCompletion() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root.appendingPathComponent("UserChromeRuntime"), withIntermediateDirectories: true)
    try Data().write(to: root.appendingPathComponent("UserChromeRuntime/server.py"))
    let executable = root.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import json,os,pathlib,sys
    root=pathlib.Path(os.environ['CODEX_HOME']); loaded=set()
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method'];p=m.get('params',{});result={}
        tid=p.get('threadId','session')
        if method=='initialize': result={'userAgent':'codex/0.160.0 fixture'}
        if method in ('thread/start','thread/resume'): loaded.add(tid);result={'thread':{'id':tid}}
        if method=='thread/unsubscribe': result={'status':'unsubscribed' if tid in loaded else 'notLoaded'};loaded.discard(tid)
        if method=='thread/loaded/list': result={'data':list(loaded)}
        if method=='mcpServerStatus/list': result={'data':[{'name':'switchboard_user_chrome','tools':{'status':{'name':'status'}}}]}
        if method=='turn/start':
            print(json.dumps({'method':'turn/completed','params':{'threadId':'child','turn':{'id':'child-turn','status':'completed'}}}),flush=True)
            result={'turn':{'id':'turn'}}
        if method in ('thread/read','turn/interrupt') and tid not in loaded:
            with (root/'calls.jsonl').open('a') as f: f.write(json.dumps({'method':method+':missing','pid':os.getpid()})+'\n')
            print(json.dumps({'id':m['id'],'error':{'code':-32600,'message':'thread not found: '+tid}}),flush=True)
            continue
        if method=='thread/read': result={'thread':{'id':tid,'turns':[]}}
        with (root/'calls.jsonl').open('a') as f: f.write(json.dumps({'method':method,'pid':os.getpid()})+'\n')
        print(json.dumps({'id':m['id'],'result':result}),flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let app = AgentClient(integration: CodexIntegration())
    _ = try await app.start(.init(executable: executable, home: root, resources: root, userChromeEnabled: true))
    var permissions = AgentRoleCatalog.preset("operator").profile
    permissions.browser = .appAndUserChrome
    let grant = AgentUserChromeGrant(chatID: "app-chat", profileID: UUID().uuidString,
                                     stateDirectory: root, capabilityFile: root.appendingPathComponent("grant"))
    let session = try await app.createSession(projectPath: root.path, permissions: permissions, model: "", route: .direct, userChromeGrant: grant)
    _ = try await app.send("Spawn a subagent", to: session, projectPath: root.path, permissions: permissions,
                            model: "", effort: "", userChromeGrant: grant)
    try await Task.sleep(for: .milliseconds(300))
    _ = try await app.history(session)
    let calls = try String(contentsOf: root.appendingPathComponent("calls.jsonl"), encoding: .utf8).split(separator: "\n").map {
        try JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
    }
    let turn = try #require(calls.first { $0["method"].string == "turn/start" })
    #expect(calls.first { $0["method"].string == "thread/read" }?["pid"] == turn["pid"])
    #expect(!calls.contains { $0["method"].string?.hasSuffix(":missing") == true })
    await app.stop()
}

@Test func userChromeInstructionsDescribeTheExtensionTools() {
    // Coordinate clicks, zoom, focused typing, form values, waits and frames (extension revision 2).
    let text = BrowserGuidance.userChrome(style: .standard)
    #expect(["triple_click", "x,y", "clip", "set_value", "waitSeconds", "frameId", "cmd+a"].allSatisfy { text.contains($0) })
}

@Test func userChromeControlDirectSocketRoundtripAndIdleRevoke() async throws {
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let serverSource = repoRoot.appendingPathComponent("UserChromeRuntime/server.py")
    guard FileManager.default.fileExists(atPath: serverSource.path) else {
        Issue.record("Missing UserChromeRuntime/server.py"); return
    }
    // Short path under /tmp so AF_UNIX sun_path stays well under macOS's 104-byte limit.
    let root = URL(fileURLWithPath: "/tmp/sb-uc-\(UUID().uuidString.prefix(8))", isDirectory: true)
    let projectDir = root.appendingPathComponent("proj", isDirectory: true)
    let runtimeDir = root.appendingPathComponent("runtime", isDirectory: true)
    try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
    defer { try? FileManager.default.removeItem(at: root) }

    try FileManager.default.copyItem(at: serverSource, to: runtimeDir.appendingPathComponent("server.py"))
    let token = UUID().uuidString + UUID().uuidString
    let tokenURL = root.appendingPathComponent("control-token")
    try Data(token.utf8).write(to: tokenURL, options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)

    let profileID = UUID().uuidString
    let initialState: [String: Any] = [
        "enabled": false,
        "selectedProfileId": profileID,
        "profiles": [profileID: ["name": "Work", "pairedAt": 1.0, "pairingSecret": "secret-token-value-1234567890"]],
        "grants": [:],
        "leases": [:]
    ]
    let stateData = try JSONSerialization.data(withJSONObject: initialState)
    try stateData.write(to: root.appendingPathComponent("state.json"), options: .atomic)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appendingPathComponent("state.json").path)

    let log = LogLines()
    let control = UserChromeControl(root: root) { log.append($0) }
    let socketPath = root.appendingPathComponent("coordinator.sock").path

    // 1. Revoking a chat with no coordinator and no persisted grant is a no-op and does not start the daemon.
    try await control.revoke(chat: "chat-never-granted")
    // Neither does a launch while Chrome control is off.
    #expect(try await !control.startIfConfigured())
    #expect(!FileManager.default.fileExists(atPath: socketPath))

    // 2. Starting via status() and toggling enabled + issuing grant over direct AF_UNIX socket.
    let initial = try await control.status()
    #expect(!initial.enabled)
    #expect(FileManager.default.fileExists(atPath: socketPath))

    try await control.setEnabled(true)
    let enabledStatus = try await control.status()
    #expect(enabledStatus.enabled)

    let grant = try await control.grant(chat: "chat-1", projectRoot: projectDir.path, allowed: true)
    let issued = try #require(grant)
    #expect(issued.chatID == "chat-1" && issued.profileID == profileID)
    #expect(FileManager.default.fileExists(atPath: issued.capabilityFile.path))

    // 3. Repeated managedTabs() calls over direct socket are sub-second (no python3 spawns).
    let started = ContinuousClock.now
    for _ in 0..<10 {
        let tabs = try await control.managedTabs()
        #expect(tabs.isEmpty)
    }
    let elapsed = started.duration(to: .now)
    #expect(elapsed < .seconds(1))

    // 4. Error codes map cleanly to localized ClientFailure.
    do {
        try await control.selectProfile("unpaired-profile-id")
        Issue.record("Expected profile_not_paired failure")
    } catch let error as ClientFailure {
        #expect(error.message == L10n.text("Сначала свяжи выбранный профиль.", "Pair the selected profile first."))
    }

    // 5. Revoke clears the grant; shut down the test coordinator cleanly.
    try await control.revoke(chat: "chat-1")
    let afterRevoke = try JSONSerialization.jsonObject(with: Data(contentsOf: root.appendingPathComponent("state.json"))) as? [String: Any]
    let grantsDict = afterRevoke?["grants"] as? [String: Any]
    #expect(grantsDict?["chat-1"] == nil)

    // Shut down the test coordinator process cleanly via shutdown-if-idle using the same direct socket.
    let shutdown = Process()
    shutdown.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    shutdown.arguments = ["-B", runtimeDir.appendingPathComponent("server.py").path, "shutdown-if-idle",
                          "--state-dir", root.path, "--control-token-file", tokenURL.path]
    shutdown.standardInput = FileHandle.nullDevice; shutdown.standardOutput = FileHandle.nullDevice; shutdown.standardError = FileHandle.nullDevice
    try? shutdown.run()
    shutdown.waitUntilExit()

    // 6. The coordinator's structured stderr reaches the app log together with its launch and exit.
    let deadline = ContinuousClock.now + .seconds(5)
    while !log.contains("coordinator_exited"), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(log.contains("coordinator_launched pid="))
    #expect(log.contains("coordinator_started revision="))
    #expect(log.contains("coordinator_exited"))
    #expect(!log.contains(token) && !log.contains("secret-token-value"))

    // 7. The next app launch starts it again, and a chat that asks during the start waits for the same process.
    let relaunchLog = LogLines()
    let relaunched = UserChromeControl(root: root) { relaunchLog.append($0) }
    async let launch = relaunched.startIfConfigured()
    async let chat = relaunched.status()
    let (didStart, relaunchedStatus) = try await (launch, chat)
    #expect(didStart && relaunchedStatus.enabled)
    #expect(relaunchLog.all.filter { $0.hasPrefix("coordinator_launched") }.count == 1)
    await relaunched.shutdownIfIdle()
}

private final class LogLines: Sendable {
    private let lines = OSAllocatedUnfairLock(initialState: [String]())
    func append(_ line: String) { lines.withLock { $0.append(line) } }
    func contains(_ text: String) -> Bool { lines.withLock { $0.contains { $0.contains(text) } } }
    var all: [String] { lines.withLock { $0 } }
}

@Test func userChromeForwardsCoordinatorEventsAndPlainStderr() async throws {
    let pipe = Pipe(), log = LogLines()
    UserChromeControl.forwardLog(from: pipe.fileHandleForReading) { log.append($0) }
    let output = pipe.fileHandleForWriting
    try output.write(contentsOf: Data(#"{"event":"profile_disconnected","profileId":"p1","paired":true,"reason":"native_"#.utf8))
    try output.write(contentsOf: Data(#"eof","droppedLeases":1,"unknownField":"hidden"}"#.utf8) + Data("\n\nTraceback".utf8))
    try output.close()
    let deadline = ContinuousClock.now + .seconds(5)
    while log.all.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(log.all == ["profile_disconnected profileId=p1 paired=true reason=native_eof droppedLeases=1",
                        "coordinator_stderr Traceback"])
}

@Test func userChromeMapsDisconnectedProfileToActionableMessage() {
    let fallback = UserChromeControl.mapErrorCode("other").message
    for code in ["paired_profile_disconnected", "paired_profile_disconnected: English guidance"] {
        let message = UserChromeControl.mapErrorCode(code).message
        #expect(message != fallback && message.contains("chrome://extensions"))
    }
    #expect(UserChromeControl.mapErrorCode("paired_profile_disconnected_other").message == fallback)
}

@Test func userChromeSocketTimeoutSupportsSubSecondDurations() {
    let subSecond = UserChromeControl.socketTimeout(0.4)
    #expect(subSecond.tv_sec == 0)
    #expect(subSecond.tv_usec == 400_000)
    let fractional = UserChromeControl.socketTimeout(2.5)
    #expect(fractional.tv_sec == 2)
    #expect(fractional.tv_usec == 500_000)
    let clamped = UserChromeControl.socketTimeout(0)
    #expect(clamped.tv_sec == 0)
    #expect(clamped.tv_usec == 50_000)
}

@Test func userChromeShutdownIfIdleBoundsStalledSocket() async throws {
    // Unix socket sun_path is capped at 104 bytes on macOS; use /tmp with a short folder name.
    let root = URL(fileURLWithPath: "/tmp/sb-uc-" + UUID().uuidString.prefix(8))
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let tokenURL = root.appendingPathComponent("control-token")
    try Data("test-token".utf8).write(to: tokenURL)
    let sockPath = root.appendingPathComponent("coordinator.sock").path

    let serverFD = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(serverFD >= 0)
    defer { Darwin.close(serverFD) }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let pathBytes = Array(sockPath.utf8)
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        for (i, byte) in pathBytes.enumerated() { raw[i] = byte }
        raw[pathBytes.count] = 0
    }
    let bound = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(serverFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    #expect(bound == 0)
    #expect(Darwin.listen(serverFD, 4) == 0)

    let control = UserChromeControl(root: root)
    let started = ContinuousClock.now
    await control.shutdownIfIdle()
    let elapsed = started.duration(to: .now)
    // Must complete well under the old 2-second timeout even when the server accepts and never responds.
    #expect(elapsed < .seconds(1))
}

@Test func userChromeInstructionsDescribeButtonAndCoordinateUploads() {
    let text = BrowserGuidance.userChrome(style: .standard)
    #expect(text.contains("switchboard_user_chrome_upload"))
    #expect(text.contains("Upload resume"))
    #expect(text.contains("controlsOffset"))
    #expect(text.contains("actionId"))
    #expect(!text.contains("media_"))
}

@Test func browserPriorityHasOneSourceAndNoConflictingToolDescription() throws {
    let rule = BrowserGuidance.browserPriorityRule
    for text in [BrowserGuidance.userChrome(style: .standard), BrowserGuidance.userChrome(style: .antigravity),
                 AgentAutonomy.instructions(.init(userChromeAttached: true))] {
        #expect(text.components(separatedBy: rule).count == 2)
    }
    let withoutChrome = AgentAutonomy.instructions(.init(userChromeAttached: false))
    #expect(withoutChrome.contains("Browsers in Switchboard") && !withoutChrome.contains("switchboard_user_chrome"))

    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let files = try #require(FileManager.default.enumerator(at: repoRoot.appendingPathComponent("Sources"), includingPropertiesForKeys: nil))
    let copies = try files.compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        .filter { try String(contentsOf: $0, encoding: .utf8).contains("start with `switchboard_browser`") }
    #expect(copies.map(\.lastPathComponent) == ["BrowserGuidance.swift"])
    // The servers describe their own tools only: neither names the other browser or ranks the two.
    for (runtime, other) in [("BrowserRuntime", "switchboard_user_chrome"), ("UserChromeRuntime", "switchboard_browser")] {
        let source = try String(contentsOf: repoRoot.appendingPathComponent(runtime + "/server.py"), encoding: .utf8).lowercased()
        for phrase in [other, "main browser", "primary browser", "agent browser", "основной браузер", "агентный браузер"] {
            #expect(!source.contains(phrase), "\(runtime): \(phrase)")
        }
    }
}

@Test func browserGuidanceToolSpecsMatchLivePythonSchemas() throws {
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let script = """
    import json, sys
    def enums(props):
        return {k: v['enum'] for k, v in props.items() if 'enum' in v}
    sys.path.insert(0, sys.argv[1] + '/UserChromeRuntime')
    import server as uc
    uc_schemas = {}
    for op in uc.OPERATIONS:
        s = uc.tool_schema(op)
        props = s['inputSchema']['properties']
        param_props = props.get('params', {}).get('properties', {})
        uc_schemas[s['name']] = {'top': sorted(props.keys()), 'params': sorted(param_props.keys()), 'enums': enums({**props, **param_props})}
    sys.path.pop(0)
    sys.modules.pop('server', None)
    sys.path.insert(0, sys.argv[1] + '/BrowserRuntime')
    import server as br
    br_schemas = {}
    for t in br.catalog():
        props = t['inputSchema'].get('properties', {})
        br_schemas[t['name']] = {'top': sorted(props.keys()), 'params': [], 'enums': enums(props)}
    print(json.dumps({'uc': uc_schemas, 'br': br_schemas}))
    """
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    proc.arguments = ["-B", "-c", script, repoRoot.path]
    let pipe = Pipe()
    proc.standardOutput = pipe
    try proc.run()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()
    #expect(proc.terminationStatus == 0)
    let decoded = try JSONDecoder().decode(JSONValue.self, from: data)

    let ucSchemas = decoded["uc"].object
    for spec in BrowserGuidance.userChromeSpecs {
        let entry = try #require(ucSchemas[spec.tool]?.object, "Missing UserChrome tool \(spec.tool)")
        let top = Set(entry["top"]?.array.compactMap(\.string) ?? [])
        let params = Set(entry["params"]?.array.compactMap(\.string) ?? [])
        for key in spec.topLevelKeys {
            #expect(top.contains(key), "UserChrome \(spec.tool) missing top-level key \(key)")
        }
        for key in spec.paramKeys {
            #expect(params.contains(key), "UserChrome \(spec.tool) missing params key \(key)")
        }
    }

    let brSchemas = decoded["br"].object
    for spec in BrowserGuidance.browserSpecs {
        let entry = try #require(brSchemas[spec.tool]?.object, "Missing BrowserRuntime tool \(spec.tool)")
        let top = Set(entry["top"]?.array.compactMap(\.string) ?? [])
        for key in spec.topLevelKeys {
            #expect(top.contains(key), "BrowserRuntime \(spec.tool) missing key \(key)")
        }
    }

    for (specs, schemas) in [(BrowserGuidance.userChromeSpecs, ucSchemas), (BrowserGuidance.browserSpecs, brSchemas)] {
        for spec in specs {
            let enums = schemas[spec.tool]?["enums"].object ?? [:]
            for match in spec.shape.matches(of: /"(\w+)":"([^"]+)"/) {
                guard let allowed = enums[String(match.1)]?.array.compactMap(\.string) else { continue }
                for value in match.2.split(separator: "|") {
                    #expect(allowed.contains(String(value)), "\(spec.tool) does not accept \(match.1) \(value)")
                }
            }
        }
    }
}

@Test func userChromeAutoSyncsInstalledComponentsOnlyWhenChanged() async throws {
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temp) }
    let root = temp.appendingPathComponent("user-chrome")
    let resources = temp.appendingPathComponent("resources")
    let fm = FileManager.default
    try fm.createDirectory(at: resources.appendingPathComponent("UserChromeRuntime"), withIntermediateDirectories: true)
    try fm.createDirectory(at: resources.appendingPathComponent("UserChromeExtension"), withIntermediateDirectories: true)
    try Data("print('v1')\n".utf8).write(to: resources.appendingPathComponent("UserChromeRuntime/server.py"))
    try Data(#"{"version":"1.5.11"}"#.utf8).write(to: resources.appendingPathComponent("UserChromeExtension/manifest.json"))

    let control = UserChromeControl(root: root, nativeHostsDirectory: temp.appendingPathComponent("hosts")) { _ in }
    // Not installed yet (no control-token): auto-sync is a no-op.
    #expect(try await control.syncInstalledComponentsIfNeeded(resources: resources) == false)

    // Simulate an installed copy matching bundled contents: no-op.
    try fm.createDirectory(at: root.appendingPathComponent("runtime"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("extension"), withIntermediateDirectories: true)
    try Data("tok".utf8).write(to: root.appendingPathComponent("control-token"))
    try Data("print('v1')\n".utf8).write(to: root.appendingPathComponent("runtime/server.py"))
    try Data(#"{"version":"1.5.11"}"#.utf8).write(to: root.appendingPathComponent("extension/manifest.json"))
    #expect(try await control.syncInstalledComponentsIfNeeded(resources: resources) == false)

    // Bundled extension updates to 1.5.12: auto-sync replaces installed copy and becomes a no-op afterwards.
    try Data(#"{"version":"1.5.12"}"#.utf8).write(to: resources.appendingPathComponent("UserChromeExtension/manifest.json"))
    #expect(try await control.syncInstalledComponentsIfNeeded(resources: resources) == true)
    let installedManifest = try String(contentsOf: root.appendingPathComponent("extension/manifest.json"), encoding: .utf8)
    #expect(installedManifest == #"{"version":"1.5.12"}"#)
    #expect(try await control.syncInstalledComponentsIfNeeded(resources: resources) == false)
}
