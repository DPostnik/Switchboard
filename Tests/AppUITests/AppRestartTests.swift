@_spi(NativeProtocol) import CodexAdapter
import Foundation
import Testing
import TestSupport
import AgentContract
import AppCore
import AppTranscript
@testable import AppUI

@Test @MainActor func restartRequestsCoalesceAndCanBeCancelled() {
    let restart = AppRestartController()
    restart.enqueueRestart()
    restart.enqueueRestart()
    #expect(restart.requested)
    restart.cancel()
    #expect(!restart.requested)
    restart.terminating = true
    restart.enqueueRestart()
    #expect(!restart.requested)
}

@Test func restartIsAnnouncedToAPhoneOnceBeforeItStarts() {
    #expect(AppRestartController.nextStep(ready: false, phonePresent: true, announced: false) == .wait)
    #expect(AppRestartController.nextStep(ready: true, phonePresent: true, announced: false) == .announce)
    #expect(AppRestartController.nextStep(ready: true, phonePresent: true, announced: true) == .restart)
    #expect(AppRestartController.nextStep(ready: false, phonePresent: true, announced: true) == .wait)
    #expect(AppRestartController.nextStep(ready: true, phonePresent: false, announced: false) == .restart)
}

@Test @MainActor func phonesSeeARequestedRestartUntilItIsCancelled() {
    let model = WorkspaceModel()
    model.restartRequested = true
    #expect(model.mobileRemote.restart == .pending)
    model.restartRequested = false
    #expect(model.mobileRemote.restart == nil)
}

@Test @MainActor func aRestartHeldByNewWorkIsAnnouncedAgain() {
    let model = WorkspaceModel(), delegate = AppDelegate()
    delegate.model = model
    delegate.restart.start(delegate: delegate)
    delegate.restart.announced = true
    delegate.restart.terminating = true
    model.mobileRemote.restart = .restarting
    delegate.restart.holdForNewWork()
    #expect(!delegate.restart.terminating)
    #expect(model.mobileRemote.restart == .pending)
    #expect(AppRestartController.nextStep(ready: true, phonePresent: true, announced: delegate.restart.announced) == .announce)
}

@Test(.tags(.critical)) func restartHelperWaitsForOwnerAndPreservesLiteralPaths() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appendingPathComponent("App ' quoted $(literal).app")
    let owner = Process()
    owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
    owner.arguments = ["1"]
    try owner.run()
    let started = ContinuousClock.now
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/bin/sh")
    helper.arguments = ["-c", AppRestartController.helperScript.replacingOccurrences(of: "/usr/bin/open", with: "/usr/bin/touch"),
                        "test-relaunch", String(owner.processIdentifier), marker.path]
    try helper.run()
    try await Task.sleep(for: .milliseconds(200))
    let reopenedEarly = FileManager.default.fileExists(atPath: marker.path)
    // A throttled run may wake after the owner exited; then only the final check below applies.
    if ContinuousClock.now - started < .milliseconds(800) { #expect(!reopenedEarly) }
    for _ in 0..<60 {
        if !helper.isRunning { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(!helper.isRunning)
    if helper.isRunning { helper.terminate() }
    #expect(FileManager.default.fileExists(atPath: marker.path))
}

@Test(.tags(.critical)) func restartHelperDoesNotReopenWhenOwnerStaysAlive() async throws {
    let marker = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: marker) }
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/bin/sh")
    let script = AppRestartController.helperScript
        .replacingOccurrences(of: "/usr/bin/open", with: "/usr/bin/touch")
        .replacingOccurrences(of: "-ge 120", with: "-ge 2")
        .replacingOccurrences(of: "/bin/sleep 1", with: "/bin/sleep 0.01")
    helper.arguments = ["-c", script, "test-timeout", String(ProcessInfo.processInfo.processIdentifier), marker.path]
    try helper.run()
    for _ in 0..<50 {
        if !helper.isRunning { break }
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(!helper.isRunning)
    if helper.isRunning { helper.terminate() }
    else { #expect(helper.terminationStatus == 1) }
    #expect(!FileManager.default.fileExists(atPath: marker.path))
}

@Test func theRelaunchedAppInheritsNoAgentSession() throws {
    let sessions = ["CLAUDE_CODE_SESSION_ID": "c", "ANTIGRAVITY_CONVERSATION_ID": "a", "CODEX_THREAD_ID": "x", "SWITCHBOARD_AGENT_KIND": "claude"]
    let environment = sessions.merging(["PATH": "/usr/bin:/bin", "HOME": "/h"]) { old, _ in old }
    #expect(AppRestartController.sanitizedRelaunchEnvironment(environment) == ["PATH": "/usr/bin:/bin", "HOME": "/h"])
    // The variable that each agent exports is on the list.
    #expect(AgentIntegrationFactory.profiles.compactMap(\.restartRequester?.environment).allSatisfy(AppRestartController.inheritedAgentVariables.contains))

    // The helper drops them by itself too. Its first argument names no process, so it opens the app at once.
    let helper = Process(), output = Pipe()
    helper.executableURL = URL(fileURLWithPath: "/bin/sh")
    helper.arguments = ["-c", AppRestartController.helperScript.replacingOccurrences(of: "/usr/bin/open \"$2\"", with: "/usr/bin/env"),
                        "test-environment", "none", "/nonexistent/App.app", "reopen-only"]
    helper.environment = environment; helper.standardOutput = output
    try helper.run()
    let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    helper.waitUntilExit()
    #expect(text.contains("HOME=/h") && !sessions.keys.contains { text.contains($0) })
}

@Test(.tags(.critical)) func restartContinuationMapsOnlyMatchingUnarchivedChats() {
    let project = UUID()
    let claude = Chat(session: .init(connection: .appClaude, nativeID: "claude-1"), projectID: project, title: "c", model: "")
    let codex = Chat(session: .init(connection: .originalCodex, nativeID: "thread-1"), projectID: project, title: "x", model: "")
    let antigravity = Chat(session: .init(connection: AgentIntegrationFactory.antigravityProfile.connection, nativeID: "ag-1"), projectID: project, title: "g", model: "")
    var archived = Chat(session: .init(connection: .appClaude, nativeID: "claude-2"), projectID: project, title: "a", model: "")
    archived.archived = true
    var archivedAntigravity = Chat(session: .init(connection: AgentIntegrationFactory.antigravityProfile.connection, nativeID: "ag-2"), projectID: project, title: "ga", model: "")
    archivedAntigravity.archived = true
    let chats = [claude, codex, antigravity, archived, archivedAntigravity]
    let info = RestartContinuation.requesterInfo(environment: ["CLAUDE_CODE_SESSION_ID": "claude-1", "CODEX_THREAD_ID": "", "PATH": "/bin"])
    #expect(info == [RestartContinuation.claudeSessionKey: "claude-1"])
    #expect(RestartContinuation.chatID(requestedBy: info, in: chats) == claude.id)
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.codexThreadKey: "thread-1"], in: chats) == codex.id)
    let agInfo = RestartContinuation.requesterInfo(environment: ["ANTIGRAVITY_CONVERSATION_ID": "ag-1"])
    #expect(agInfo == [RestartContinuation.antigravityConversationKey: "ag-1"])
    #expect(RestartContinuation.chatID(requestedBy: agInfo, in: chats) == antigravity.id)
    // The named agent is the only one asked, also when it exported nothing itself.
    let inherited = ["CLAUDE_CODE_SESSION_ID": "claude-1", "CODEX_THREAD_ID": "thread-1", ProcessLabels.agentKindKey: "codex"]
    #expect(RestartContinuation.requesterInfo(environment: inherited) == [RestartContinuation.codexThreadKey: "thread-1"])
    #expect(RestartContinuation.requesterInfo(environment: inherited.merging([ProcessLabels.agentKindKey: "antigravity"]) { _, new in new }).isEmpty)
    #expect(RestartContinuation.requesterInfo(environment: inherited.merging([ProcessLabels.agentKindKey: "future"]) { _, new in new }).count == 2)
    // A session ID never matches a chat of the other agent, an archived chat or an unknown session.
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.codexThreadKey: "claude-1"], in: chats) == nil)
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.antigravityConversationKey: "claude-1"], in: chats) == nil)
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.claudeSessionKey: "claude-2"], in: chats) == nil)
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.antigravityConversationKey: "ag-2"], in: chats) == nil)
    #expect(RestartContinuation.chatID(requestedBy: nil, in: chats) == nil)
    #expect(RestartContinuation.requesterInfo(environment: ["CLAUDE_CODE_SESSION_ID": String(repeating: "a", count: 129)]).isEmpty)
    #expect(RestartContinuation.requesterInfo(environment: ["ANTIGRAVITY_CONVERSATION_ID": String(repeating: "a", count: 129)]).isEmpty)
    // The app-owned restart tool names the chat by its Switchboard ID; unknown, archived and oversized IDs continue nothing.
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.chatKey: codex.id], in: chats) == codex.id)
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.chatKey: archived.id], in: chats) == nil)
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.chatKey: UUID().uuidString], in: chats) == nil)
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.chatKey: "claude-1"], in: chats) == nil)
    #expect(RestartContinuation.chatID(requestedBy: [RestartContinuation.chatKey: String(repeating: "a", count: 129)], in: chats) == nil)
}

/// The chat directory server posts the app's own restart notification; the name and the requester keys must match.
@Test @MainActor func restartToolUsesTheAppRestartChannel() throws {
    let hostTools = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("ChatDirectoryRuntime/host_tools.py"), encoding: .utf8)
    #expect(hostTools.contains("RESTART_NOTIFICATION = \"\(RestartCommand.outgoingNotification.rawValue)\""))
    // Both ids wake the app until Step 3 has moved every sender to the new one.
    #expect(RestartCommand.notification != RestartCommand.legacyNotification)
    #expect(Set(RestartCommand.observedNotifications) == [RestartCommand.notification, RestartCommand.legacyNotification])
    #expect(RestartCommand.observedNotifications.contains(RestartCommand.outgoingNotification))
    #expect(hostTools.contains("{\"\(RestartContinuation.chatKey)\": chat}"))
    #expect(hostTools.contains("{\"\(RestartContinuation.codexThreadKey)\": thread}"))
}

@Test(.tags(.critical)) func restartContinuationIsConsumedOnceAndExpires() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: url) }
    let now = Date()
    try RestartContinuation(chatIDs: ["a", "b"], requestedAt: now).save(to: url)
    #expect(RestartContinuation.take(from: url, now: now.addingTimeInterval(5)) == ["a", "b"])
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(RestartContinuation.take(from: url, now: now).isEmpty)
    try RestartContinuation(chatIDs: ["a"], requestedAt: now).save(to: url)
    #expect(RestartContinuation.take(from: url, now: now.addingTimeInterval(RestartContinuation.maximumAge + 1)).isEmpty)
    #expect(!FileManager.default.fileExists(atPath: url.path))
}

@Test @MainActor func restartCollectsSeveralRequestingChatsUntilCancelled() {
    let project = UUID()
    let first = Chat(session: .init(connection: .appClaude, nativeID: "claude-1"), projectID: project, title: "First", model: "")
    let second = Chat(id: "thread-2", projectID: project, title: "Second", model: "")
    let restart = AppRestartController()
    restart.record(requester: [RestartContinuation.claudeSessionKey: "claude-1"], chats: [first, second])
    restart.record(requester: [RestartContinuation.codexThreadKey: "thread-2"], chats: [first, second])
    restart.record(requester: [RestartContinuation.claudeSessionKey: "claude-1"], chats: [first, second])
    restart.record(requester: [RestartContinuation.codexThreadKey: "unknown"], chats: [first, second])
    restart.record(requester: nil, chats: [first, second])
    #expect(restart.requested)
    #expect(restart.continuationChatIDs == [first.id, second.id])
    #expect(restart.continuationTitles == [first.id: "First", second.id: "Second"])
    restart.cancel()
    #expect(restart.continuationChatIDs.isEmpty && restart.continuationTitles.isEmpty)
    restart.terminating = true
    restart.record(requester: [RestartContinuation.codexThreadKey: "thread-2"], chats: [first, second])
    #expect(restart.continuationChatIDs.isEmpty)
}

@Test(.tags(.critical)) @MainActor func registerContinuationQueuesChatsOnlyWhileRestartIsPending() async {
    let project = UUID()
    let active = Chat(id: "active-chat", projectID: project, title: "Active", model: "")
    var archived = Chat(id: "archived-chat", projectID: project, title: "Archived", model: "")
    archived.archived = true
    let chats = [active, archived]
    let model = WorkspaceModel(), delegate = AppDelegate()
    delegate.model = model
    let restart = delegate.restart
    restart.start(delegate: delegate)

    // Without a pending restart, nothing is queued and no restart is started.
    restart.registerContinuation(chatID: active.id, chats: chats)
    #expect(!restart.requested && restart.continuationChatIDs.isEmpty && model.restartWaitingChatIDs.isEmpty)

    // While an autonomous restart is pending, registering a chat queues it without replacing the restart kind.
    let autonomous = AutonomousRestart(bootNonce: "nonce-1", incidentID: nil, batchID: "b1", treeSHA: "tree", bundleSHA256: "sha")
    #expect(restart.enqueueAutonomousRestart(autonomous))
    let firstTime = Date()
    restart.registerContinuation(chatID: active.id, chats: chats, now: firstTime)
    restart.registerContinuation(chatID: active.id, chats: chats, now: firstTime.addingTimeInterval(30))
    restart.registerContinuation(chatID: archived.id, chats: chats, now: firstTime)
    restart.registerContinuation(chatID: "missing-chat", chats: chats, now: firstTime)
    #expect(restart.kind == .autonomousWatchdog(autonomous))
    #expect(restart.continuationChatIDs == [active.id] && model.restartWaitingChatIDs == [active.id])
    #expect(restart.continuationTitles == [active.id: "Active"])
    #expect(restart.continuationRequestedAt[active.id] == firstTime)

    restart.cancel()
    #expect(restart.continuationChatIDs.isEmpty && model.restartWaitingChatIDs.isEmpty)

    // Terminating ignores late registrations.
    restart.enqueueRestart()
    restart.terminating = true
    restart.registerContinuation(chatID: active.id, chats: chats)
    #expect(restart.continuationChatIDs.isEmpty)
    restart.terminating = false
    restart.cancel()
    await model.shutdown()
}

@Test(.tags(.critical)) @MainActor func restartContinuationIsDeliveredToEveryRequestingChat() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let executable = folder.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys, json, os, pathlib, traceback, atexit, time
    def TRACE(t):
        with open('/tmp/TRACE-restart.log', 'a') as f: f.write(f'{time.time():.3f} {os.getpid()} {t}\\n')
    sys.excepthook = lambda *e: TRACE(''.join(traceback.format_exception(*e)))
    atexit.register(lambda: TRACE('exit'))
    TRACE('start ' + ' '.join(sys.argv[1:]))
    import signal
    def onsig(n, f):
        TRACE(f'signal {n} ppid={os.getppid()} pgid={os.getpgrp()}'); os._exit(100 + n)
    for n in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGUSR1): signal.signal(n, onsig)
    calls = pathlib.Path(os.environ['CODEX_HOME']) / 'calls.jsonl'
    turns = 0
    for line in sys.stdin:
        m = json.loads(line)
        if 'id' not in m: continue
        method = m['method']
        TRACE(method)
        result = {'userAgent': 'codex/0.160.0 fixture'}
        if method == 'turn/start':
            turns += 1
            result = {'turn': {'id': 'v' + str(turns)}}
        if method == 'test/requests':
            result = [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
        else:
            with calls.open('a') as log: log.write(json.dumps(m) + '\n')
        print(json.dumps({'id': m['id'], 'result': result}), flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let connection = CodexConnection()
    let client = CodexClient(transport: connection)
    try await client.start(executable: executable, home: folder)
    let integration = CodexIntegration(client: client)
    defer { Task { await integration.disconnect() } }
    let model = WorkspaceModel(connection: integration,
                          store: AppStore(file: folder.appendingPathComponent("state.sqlite")), summaryExecutable: executable, summaryHome: folder)
    model.state.defaultRoute = .direct
    let project = Project(path: folder.path)
    model.state.projects = [project]
    var archived = Chat(id: "c", projectID: project.id, title: "Archived", model: "")
    archived.archived = true
    model.state.chats = [Chat(id: "a", projectID: project.id, title: "A", model: ""),
                         Chat(id: "b", projectID: project.id, title: "B", model: ""), archived]
    model.connected = true; model.authenticated = true
    #expect(!model.hasDeliverableQueue)
    model.continueAfterRestart(["a", "b", "c", "missing"])
    #expect(Set(model.queuedMessages.map(\.threadID)) == ["a", "b"])
    #expect(model.queuedMessages.allSatisfy { $0.text == RestartContinuation.message })
    // Until the queued continuations are sent, a further restart must wait.
    #expect(model.hasDeliverableQueue)
    #expect(model.restartBlockers.contains(L10n.text("Сообщение в очереди: ", "Queued message: ") + "A"))
    #expect(model.restartBlockers.contains(L10n.text("Сообщение в очереди: ", "Queued message: ") + "B"))
    var started: [JSONValue] = []
    for _ in 0..<200 {
        started = try await connection.request("test/requests").array.filter { $0["method"].string == "turn/start" }
        if started.count == 2 && model.queuedMessages.isEmpty { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(started.count == 2)
    #expect(model.queuedMessages.isEmpty)
    #expect(!model.hasDeliverableQueue)
}

@Test(.tags(.critical)) func restartHelperPromotesPendingBundleOnlyAfterOwnerExits() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func makeBundle(at url: URL, marker: String) throws {
        let macos = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let exe = macos.appendingPathComponent("Switchboard")
        try Data("#!/bin/sh\necho \(marker)\n".utf8).write(to: exe)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
        try Data(marker.utf8).write(to: url.appendingPathComponent("marker.txt"))
    }

    let live = root.appendingPathComponent("Switchboard.app", isDirectory: true)
    let pending = AppRestartController.pendingBundleURL(for: live)
    try makeBundle(at: live, marker: "old")
    #expect(!AppRestartController.hasPendingBundle(for: live))

    // A symlink at `.pending/Switchboard.app` is rejected by `hasPendingBundle`.
    try FileManager.default.createDirectory(at: pending.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: pending, withDestinationURL: live)
    #expect(!AppRestartController.hasPendingBundle(for: live))
    try FileManager.default.removeItem(at: pending)

    try makeBundle(at: pending, marker: "new")
    #expect(AppRestartController.hasPendingBundle(for: live))

    let owner = Process()
    owner.executableURL = URL(fileURLWithPath: "/bin/sleep")
    owner.arguments = ["1"]
    try owner.run()

    let reopenMarker = root.appendingPathComponent("reopened.txt")
    let helper = Process()
    helper.executableURL = URL(fileURLWithPath: "/bin/sh")
    let script = AppRestartController.helperScript
        .replacingOccurrences(of: "/usr/bin/open \"$2\"", with: "/usr/bin/touch \"\(reopenMarker.path)\"")
    helper.arguments = ["-c", script, "test-promote", String(owner.processIdentifier), live.path, "swap-only"]
    try helper.run()

    // While owner is alive, live bundle stays untouched.
    try await Task.sleep(for: .milliseconds(200))
    if owner.isRunning {
        #expect((try? String(contentsOf: live.appendingPathComponent("marker.txt"), encoding: .utf8)) == "old")
    }
    for _ in 0..<60 {
        if !helper.isRunning { break }
        try await Task.sleep(for: .milliseconds(100))
    }
    #expect(!helper.isRunning && helper.terminationStatus == 0)
    #expect(try String(contentsOf: live.appendingPathComponent("marker.txt"), encoding: .utf8) == "new")
    #expect(!FileManager.default.fileExists(atPath: pending.path))
    // `swap-only` promotes without reopening the app.
    #expect(!FileManager.default.fileExists(atPath: reopenMarker.path))
    let replaced = try FileManager.default.contentsOfDirectory(at: root.appendingPathComponent(".replaced"), includingPropertiesForKeys: nil)
    #expect(replaced.count == 1)
    #expect(try String(contentsOf: replaced[0].appendingPathComponent("marker.txt"), encoding: .utf8) == "old")
}

@Test(.tags(.critical)) @MainActor func appRestartIsNotBlockedByAStuckTurnButByEveryOtherOne() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = AppStore(file: root.appendingPathComponent("state.sqlite")), project = Project(path: root.path)
    var state = SavedState()
    state.projects = [project]
    state.chats = [Chat(id: "stuck", projectID: project.id, title: "Stuck", model: "m"), Chat(id: "live", projectID: project.id, title: "Live", model: "m")]
    try await store.save(state)
    let model = WorkspaceModel(agents: [], store: store, capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                          summaryResources: nil, summaryHome: root, jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    await model.boot()
    await model.awaitBootReadiness()
    await model.launchConnectTask?.value
    #expect(model.readyForRestart)
    let idle = model.restartBlockers
    let session = try #require(model.chat("stuck")?.nativeSession)
    await model.receive(.init(session: session, payload: .started(turn: "t")))
    #expect(!model.readyForRestart && model.restartBlockers.contains { $0.hasSuffix("Stuck") })

    let later = Date().addingTimeInterval(200)
    model.turnStallClock.lastCheck = later.addingTimeInterval(-15)
    model.checkStalledTurns(now: later)
    #expect(model.isTurnStalled(chatID: "stuck", turnID: "t") && !model.isTurnStalled(chatID: "stuck", turnID: "other"))
    #expect(model.readyForRestart && model.anyBusy && model.restartBlockers == idle)

    // A send in flight, background work or a live turn elsewhere still holds the restart.
    model.runs["stuck"]?.sending = true
    #expect(!model.readyForRestart)
    model.runs["stuck"]?.sending = false
    await model.receive(.init(session: session, payload: .backgroundTasks([AgentBackgroundTask(id: "b", kind: .shell, title: "build", startedAt: Date())])))
    #expect(!model.readyForRestart && !model.isTurnStalled(chatID: "stuck", turnID: "t"))
    await model.receive(.init(session: session, payload: .backgroundTasks([])))
    #expect(model.readyForRestart)
    await model.receive(.init(session: model.chat("live")?.nativeSession, payload: .started(turn: "l")))
    #expect(!model.readyForRestart)
    model.finishActiveTurn(threadID: "live", turnID: "l", status: .completed, hasError: false)
    #expect(model.readyForRestart)

    // New activity makes the turn live again at once.
    await model.receive(.init(session: session, payload: .delta(turn: "t", item: "a", text: "hi")))
    #expect(!model.readyForRestart)
    await model.shutdown()
}

/// A pending restart requested by the chat `initiator`. Everything after `request()` stays synchronous, so the real
/// restart timer cannot fire inside a test; `finish()` cancels it.
@MainActor private struct RestartDeadlockFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let start = Date()
    let model: WorkspaceModel
    let delegate = AppDelegate()
    let actions = Recorder()
    var restart: AppRestartController { delegate.restart }
    @MainActor final class Recorder { var all: [AppRestartController.InitiatorRecoveryAction] = [] }

    init() async throws {
        let store = AppStore(file: root.appendingPathComponent("state.sqlite")), project = Project(path: root.path)
        var state = SavedState()
        state.projects = [project]
        state.chats = [Chat(id: "initiator", projectID: project.id, title: "Initiator", model: "m"),
                       Chat(id: "other", projectID: project.id, title: "Other", model: "m")]
        try await store.save(state)
        model = WorkspaceModel(agents: [], store: store, capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                          summaryResources: nil, summaryHome: root, jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        await model.boot()
        await model.awaitBootReadiness()
        await model.launchConnectTask?.value
        delegate.model = model
        restart.start(delegate: delegate)
        restart.onInitiatorRecovery = { [actions] in actions.all.append($0) }
        #expect(model.readyForRestart)
    }
    func receive(_ payload: AgentEvent.Payload, chat: String = "initiator") async {
        await model.receive(.init(session: model.chat(chat)?.nativeSession, payload: payload))
    }
    func startTurn(chat: String = "initiator") async {
        await receive(.started(turn: "t-" + chat), chat: chat)
        model.turnStallClock.turns[chat] = TurnActivityTracker(turnID: "t-" + chat, startedAt: start)
    }
    func setBackgroundTask(_ running: Bool, chat: String = "initiator") async {
        await receive(.backgroundTasks(running ? [AgentBackgroundTask(id: "task-231", kind: .shell, title: "swift test", startedAt: start)] : []), chat: chat)
    }
    func request(after seconds: TimeInterval = 0) {
        restart.record(requester: [RestartContinuation.chatKey: "initiator"], chats: model.state.chats, now: start.addingTimeInterval(seconds))
    }
    func step(at seconds: TimeInterval) -> AppRestartController.Step { restart.evaluatePendingRestart(now: start.addingTimeInterval(seconds)) }
    func finish() async {
        restart.cancel()
        await model.shutdown()
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor struct AppRestartTests {
    @Test(.tags(.critical)) func theHostStartsOnceWithoutAWindow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = AppStore(file: root.appendingPathComponent("state.sqlite")), project = Project(path: root.path)
        var state = SavedState()
        state.projects = [project]
        try await store.save(state)
        let model = WorkspaceModel(agents: [], store: store, capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                                   summaryResources: nil, summaryHome: root, jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        let delegate = AppDelegate()
        delegate.startHostIfNeeded()
        #expect(!delegate.hostStarted, "Nothing to start without a model")
        delegate.model = model

        // The links are shared by all tests: they are checked and put back before the first suspension.
        let openChat = TranscriptLinks.openChat, openTurnChanges = TranscriptLinks.openTurnChanges
        let showMainWindow = TurnChangesWindow.showMainWindow, openImage = TranscriptImagePaths.openImage
        let projectFolders = EditorLauncher.projectFolders
        TranscriptLinks.openChat = nil; TranscriptLinks.openTurnChanges = nil
        TurnChangesWindow.showMainWindow = nil; TranscriptImagePaths.openImage = nil
        delegate.startHostIfNeeded()
        #expect(delegate.hostStarted && delegate.openMainWindow == nil)
        #expect(TranscriptLinks.openChat != nil && TranscriptLinks.openTurnChanges != nil)
        #expect(TurnChangesWindow.showMainWindow != nil && TranscriptImagePaths.openImage != nil)
        model.state.projects = [project]
        #expect(EditorLauncher.projectFolders() == [project.path])
        TranscriptLinks.openChat = openChat; TranscriptLinks.openTurnChanges = openTurnChanges
        TurnChangesWindow.showMainWindow = showMainWindow; TranscriptImagePaths.openImage = openImage
        EditorLauncher.projectFolders = projectFolders

        #expect(model.requestAutonomousWatchdogRestart != nil && model.registerRestartContinuation != nil)
        model.mobileRemote.requestRestart?()
        #expect(delegate.restart.requested)
        model.verificationObserver.onCancelPendingRestart?()
        #expect(!delegate.restart.requested)

        for _ in 0..<1000 where model.isBootstrapping { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!model.isBootstrapping && model.state.projects.map(\.id) == [project.id])
        // A second call neither wires nor loads again.
        model.registerRestartContinuation = nil
        delegate.startHostIfNeeded()
        #expect(model.registerRestartContinuation == nil && !model.isBootstrapping)
        await model.awaitBootReadiness()
        await model.launchConnectTask?.value
        await model.shutdown()
    }

    @Test(.tags(.critical)) func aHungInitiatorTurnIsInterruptedOnceAndTheRestartFollows() async throws {
        let fixture = try await RestartDeadlockFixture(), model = fixture.model
        await fixture.startTurn()
        await fixture.setBackgroundTask(true)
        #expect(model.runningBackgroundTaskLabels(for: "initiator") == ["task-231: swift test"])
        #expect(model.runningBackgroundTaskLabels(for: "other") == nil)
        fixture.request()
        // A repeated request does not extend the wait.
        fixture.request(after: 60)
        // The stall check sees the background task as other work; it must not hide the silence of the turn.
        model.turnStallClock.lastCheck = fixture.start.addingTimeInterval(100)
        model.checkStalledTurns(now: fixture.start.addingTimeInterval(110))
        #expect(fixture.step(at: 119) == .wait && fixture.actions.all.isEmpty)
        #expect(fixture.restart.blockers.contains { $0.hasSuffix("Initiator") })
        #expect(fixture.step(at: 120) == .wait && fixture.step(at: 125) == .wait)
        #expect(fixture.actions.all == [.interruptTurn(chatID: "initiator")])

        model.finishActiveTurn(threadID: "initiator", turnID: "t-initiator", status: .cancelled, hasError: false)
        #expect(fixture.step(at: 126) == .wait)
        model.activity.clearRuns(["initiator"])
        #expect(fixture.step(at: 127) == .restart)
        #expect(fixture.restart.initiatorRecoveryAttemptedAt.isEmpty && fixture.actions.all.count == 1)
        await fixture.finish()
    }

    @Test(.tags(.critical)) func onlyTheDeadlockedInitiatorIsReleased() async throws {
        let fixture = try await RestartDeadlockFixture(), model = fixture.model
        await fixture.startTurn()
        await fixture.setBackgroundTask(true)
        await fixture.startTurn(chat: "other")
        await fixture.setBackgroundTask(true, chat: "other")
        fixture.request()
        _ = fixture.step(at: 120)
        #expect(fixture.step(at: 149) == .wait && model.deadlockedRestartInitiatorChatIDs.isEmpty)
        #expect(fixture.step(at: 150) == .wait && model.deadlockedRestartInitiatorChatIDs == ["initiator"])
        #expect(!fixture.restart.blockers.contains { $0.hasSuffix("Initiator") })
        #expect(fixture.restart.blockers.filter { $0.hasSuffix("Other") }.count == 2)
        // The other chat's background task alone still holds the restart.
        model.finishActiveTurn(threadID: "other", turnID: "t-other", status: .completed, hasError: false)
        #expect(!model.isBusy(threadID: "other") && fixture.step(at: 500) == .wait)
        model.activity.clearRuns(["other"])
        #expect(fixture.step(at: 501) == .restart)
        // A send in the released chat blocks again.
        model.runs["initiator"]?.sending = true
        #expect(fixture.step(at: 502) == .wait && model.deadlockedRestartInitiatorChatIDs.isEmpty)
        model.runs["initiator"]?.sending = false
        #expect(fixture.actions.all == [.interruptTurn(chatID: "initiator")])
        await fixture.finish()
    }

    @Test(.tags(.critical)) func leftoverBackgroundWorkOfAnIdleInitiatorIsStopped() async throws {
        let fixture = try await RestartDeadlockFixture(), model = fixture.model
        await fixture.setBackgroundTask(true)
        fixture.request()
        #expect(fixture.step(at: 119) == .wait && fixture.actions.all.isEmpty)
        #expect(fixture.step(at: 120) == .wait)
        #expect(fixture.actions.all == [.stopBackgroundTasks(chatID: "initiator")])
        #expect(fixture.step(at: 149) == .wait)
        #expect(fixture.step(at: 150) == .restart && model.deadlockedRestartInitiatorChatIDs == ["initiator"])
        #expect(fixture.actions.all.count == 1)
        await fixture.finish()
    }

    @Test(.tags(.critical)) func protectedOrLiveInitiatorsAreNeverStopped() async throws {
        let fixture = try await RestartDeadlockFixture(), model = fixture.model
        await fixture.startTurn()
        let chat = try #require(model.chat("initiator")), session = try #require(chat.nativeSession)
        let review = try testCrossReview(chatID: chat.id, root: fixture.root)
        let approval = PendingAction(interaction: AgentInteraction(id: UUID(), session: session, turn: "t-initiator", kind: .approval(canAllow: true),
                                                                   reason: nil, details: "rm"), threadID: chat.id)
        let protections: [(String, () -> Void, () -> Void)] = [
            ("sending", { model.runs[chat.id]?.sending = true }, { model.runs[chat.id]?.sending = false }),
            ("approval", { model.pending = [approval] }, { model.pending = [] }),
            ("worker", { model.codingWorkers[chat.id] = CodingWorkerRun(id: "w", projectID: chat.projectID) }, { model.codingWorkers[chat.id] = nil }),
            ("review", { model.crossReviews[chat.id] = review }, { model.crossReviews[chat.id] = nil })]
        for (name, protect, release) in protections {
            fixture.request()
            protect()
            #expect(fixture.step(at: 1_000) == .wait && fixture.step(at: 2_000) == .wait, "\(name)")
            release()
            // The user may just have answered: the silence counts from the end of the protected work.
            #expect(fixture.step(at: 2_002) == .wait, "\(name)")
            #expect(fixture.actions.all.isEmpty && model.deadlockedRestartInitiatorChatIDs.isEmpty, "\(name)")
            // The same work after the interruption also prevents the release.
            #expect(fixture.step(at: 2_120) == .wait && fixture.actions.all.count == 1, "\(name)")
            protect()
            #expect(fixture.step(at: 3_000) == .wait && model.deadlockedRestartInitiatorChatIDs.isEmpty, "\(name)")
            release()
            fixture.actions.all = []
            fixture.restart.cancel()
        }

        fixture.request()
        fixture.restart.awakeSince = fixture.start.addingTimeInterval(9_000)
        #expect(fixture.step(at: 9_119) == .wait && fixture.actions.all.isEmpty)
        model.turnStallClock.awakeSince = fixture.start.addingTimeInterval(9_100)
        #expect(fixture.step(at: 9_219) == .wait && fixture.actions.all.isEmpty)
        model.observeTurnActivityDelta(turnID: "t-initiator", chatID: chat.id, now: fixture.start.addingTimeInterval(9_200))
        #expect(fixture.step(at: 9_319) == .wait && fixture.actions.all.isEmpty)
        #expect(fixture.step(at: 9_320) == .wait && fixture.actions.all.count == 1)
        // Real progress after the interruption starts the count again.
        model.observeTurnActivityDelta(turnID: "t-initiator", chatID: chat.id, now: fixture.start.addingTimeInterval(9_330))
        #expect(fixture.step(at: 9_350) == .wait && fixture.restart.initiatorRecoveryAttemptedAt.isEmpty)
        #expect(model.deadlockedRestartInitiatorChatIDs.isEmpty)
        await fixture.finish()
    }

    @Test func cancellingClearsTheDeadlockState() async throws {
        let fixture = try await RestartDeadlockFixture(), model = fixture.model
        await fixture.startTurn()
        fixture.request()
        #expect(fixture.restart.continuationRequestedAt == ["initiator": fixture.start])
        _ = fixture.step(at: 120)
        #expect(fixture.step(at: 150) == .restart)
        fixture.restart.awakeSince = fixture.start
        #expect(!fixture.restart.initiatorRecoveryAttemptedAt.isEmpty && !model.deadlockedRestartInitiatorChatIDs.isEmpty)
        fixture.restart.cancel()
        #expect(fixture.restart.continuationRequestedAt.isEmpty && fixture.restart.initiatorRecoveryAttemptedAt.isEmpty)
        #expect(fixture.restart.awakeSince == nil && model.deadlockedRestartInitiatorChatIDs.isEmpty && !model.readyForRestart)
        #expect(fixture.step(at: 1_000) == .wait)
        await fixture.finish()
    }

    @Test(.tags(.critical)) func pendingRestartSurfacesBlockingModals() async throws {
        let fixture = try await RestartDeadlockFixture(), model = fixture.model
        var modalOpen = true
        var alertDismissCalls = 0
        var terminateCalls = 0
        fixture.restart.dismissNonDestructiveAlertSheets = { alertDismissCalls += 1; return false }
        fixture.restart.hasBlockingModal = { modalOpen }
        fixture.restart.performTerminate = {
            terminateCalls += 1
            fixture.restart.terminating = true
        }

        fixture.restart.enqueueRestart(now: fixture.start)
        fixture.restart.restartIfIdle(now: fixture.start.addingTimeInterval(2))
        // Non-destructive alert sheets are dismissed, but the remaining open modal blocks termination
        // and is surfaced in blockers while mobile Web stays on `.pending` (never `.restarting`).
        #expect(alertDismissCalls == 1)
        #expect(fixture.restart.blockers.contains(AppRestartController.modalBlockerText))
        #expect(model.mobileRemote.restart == .pending)
        #expect(terminateCalls == 0)

        // Once the modal closes, the pending restart proceeds to termination.
        modalOpen = false
        fixture.restart.restartIfIdle(now: fixture.start.addingTimeInterval(4))
        #expect(fixture.restart.blockers.isEmpty)
        #expect(terminateCalls == 1)
        #expect(fixture.restart.terminating)
        fixture.restart.terminating = false
        await fixture.finish()
    }

    @Test(.tags(.critical)) func pendingRestartRecoversIfTerminateReturnsWithoutStartingShutdown() async throws {
        let fixture = try await RestartDeadlockFixture(), model = fixture.model
        var terminateCalls = 0
        fixture.restart.dismissNonDestructiveAlertSheets = { false }
        fixture.restart.hasBlockingModal = { false }
        fixture.restart.performTerminate = {
            // Simulate AppKit silently ignoring terminate(nil) without calling applicationShouldTerminate.
            terminateCalls += 1
        }

        fixture.restart.enqueueRestart(now: fixture.start)
        fixture.restart.announced = true
        model.mobileRemote.restart = .restarting
        fixture.restart.restartIfIdle(now: fixture.start.addingTimeInterval(2))

        #expect(terminateCalls == 1)
        #expect(!fixture.restart.terminating)
        #expect(fixture.restart.terminationBlocked)
        #expect(!fixture.restart.announced)
        #expect(model.mobileRemote.restart == .pending)
        #expect(fixture.restart.blockers.contains(AppRestartController.terminationBlockedText))
        await fixture.finish()
    }
}
