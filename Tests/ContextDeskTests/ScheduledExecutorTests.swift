import Foundation
import Testing
import TestSupport
import ClaudeAdapter
@_spi(NativeProtocol) import CodexAdapter
@testable import ContextCore
@testable import ContextDesk

// External print-run fixtures do not connect an interactive Claude profile. Supply fresh
// account admission evidence separately so these tests keep exercising executor behavior.
@MainActor private func admitClaudeExecutorFixture(_ model: DeskModel, engine: JobEngine) {
    guard engine == .claude else { return }
    guard let agent = model.connection(for: engine) else { Issue.record("Missing fixture connection"); return }; let now = Date()
    model.scheduledQuota.cached[agent] = .init(accountID: "claude-executor-fixture", limits:
        .init(buckets: [.init(id: "all", name: "All", windows: [
            .init(id: "five_hour", remainingPercent: 80, durationMinutes: 300, resetsAt: nil)])],
            ordinaryUsageAllowed: nil, fetchedAt: now),
        context: model.agentState(agent).descriptor?.context, fetchedAt: now)
}

private actor ScriptedScheduledExecutor: AgentScheduledExecutor {
    enum Behavior: Sendable {
        case complete(String)
        case block(String)
        case waitUntilStopped
    }
    private let behavior: Behavior
    private var stopped = false
    private let onStart: (@Sendable () -> Void)?
    init(behavior: Behavior, onStart: (@Sendable () -> Void)? = nil) {
        self.behavior = behavior; self.onStart = onStart
    }
    func descriptor() -> AgentResult<AgentDescriptor> {
        .success(.init(context: .init(connection: .appClaude, accountRevision: UUID()),
                       identityMode: .externalCLI, capabilities: [.scheduledExecution, .interruption],
                       permissions: .claudeRestrictedFiles(enforcesAuditRoles: true), routes: [.externalConfiguration]))
    }
    func execute(_ request: AgentExecutionRequest,
                 willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentScheduledResult> {
        do { try await willStart() } catch { return .failed(.init(delivery: .notSent, diagnostic: error.localizedDescription)) }
        onStart?()
        switch behavior {
        case .complete(let text):
            return .success(.finished(.completed, output: text))
        case .block(let text):
            return .success(.finished(.blocked, output: text))
        case .waitUntilStopped:
            while !stopped && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
            return .success(.finished(.uncertain, output: ""))
        }
    }
    func stop() { stopped = true }
}

@Test func managedJobLegacyFieldsAndProfileExecutionRequest() throws {
    let descriptor = AgentDescriptor(context: .init(connection: .appClaude, accountRevision: UUID()),
                                     identityMode: .appOwnedHome, capabilities: [.scheduledExecution],
                                     permissions: .claudeRestrictedFiles(enforcesAuditRoles: true), routes: [.direct])
    var project = Project(path: "/fixture")
    project.accessMode = .fullAccess
    var job = ManagedJob(); job.engine = .claude; job.acceptsExternalPolicy = true
    let request = job.executionRequest(runID: UUID(), project: project, descriptor: descriptor)
    if case .profile = request.permissions {
        #expect(descriptor.validate(request) == nil)
    } else {
        Issue.record("Scheduled jobs must always use role profiles, never externalPolicyDenyPrompts")
    }
    let legacy = try JSONDecoder().decode(ManagedJob.self, from: JSONEncoder().encode(ManagedJob()))
    #expect(legacy.acceptsExternalPolicy == nil)
    #expect(!legacy.keepsChatsFromAutoArchive)
}

@Test func claudeIntegrationExecutableAndMCPArguments() throws {
    let args = try ClaudeIntegration.mcpArguments(browser: ["BrowserRuntime/server.py", "--environment", "env-1"])
    let configIndex = try #require(args.firstIndex(of: "--mcp-config"))
    let allowedIndex = try #require(args.firstIndex(of: "--allowedTools"))
    #expect(args[allowedIndex + 1] == "mcp__switchboard_browser")
    let json = try JSONDecoder().decode(JSONValue.self, from: Data(args[configIndex + 1].utf8))
    #expect(json["mcpServers"]["switchboard_browser"]["command"].string == "/usr/bin/python3")
    #expect(json["mcpServers"]["switchboard_browser"]["args"].array.map(\.string) == ["BrowserRuntime/server.py", "--environment", "env-1"])
    do {
        let executable = try ClaudeIntegration.executable()
        #expect(FileManager.default.isExecutableFile(atPath: executable.path))
    } catch is ClientFailure {
        // Acceptable on hosts without the Claude CLI installed.
    }
}

@Test
@MainActor func scheduledCodexExecutorCompletionAndUncertainRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let native = root.appendingPathComponent("codex.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys,json,pathlib
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method']; result={'userAgent':'codex/0.158.0-alpha.2.1 fixture'}
        if method=='account/read': result={'account':{'type':'chatgpt','email':'executor@example.com','planType':'plus'}}
        if method=='account/rateLimits/read': result={'rateLimits':{'limitId':'codex','primary':{'usedPercent':0}}}
        if method=='thread/start': result={'thread':{'id':'session-'+str(len(list(pathlib.Path('.').glob('sent-*'))))}}
        if method=='turn/start':
            ledger=json.loads(pathlib.Path('jobs.json').read_text())
            assert ledger['runs'][0]['status']=='running'
            assert 'browser_import_session' in m['params']['input'][0]['text']
            assert m['params']['input'][0]['text'].startswith('test')
            pathlib.Path('sent-'+str(len(list(pathlib.Path('.').glob('sent-*'))))).write_text('sent')
            result={} if pathlib.Path('malformed').exists() else {'turn':{'id':'turn'}}
        print(json.dumps({'id':m['id'],'result':result}),flush=True)
    """#.utf8).write(to: native)
    // The native fixture must use the temporary root regardless of transport cwd.
    let encoder = JSONEncoder(); encoder.outputFormatting = [.withoutEscapingSlashes]
    var script = try String(contentsOf: native, encoding: .utf8)
    script = script.replacingOccurrences(of: "import sys,json,pathlib", with: "import sys,json,pathlib,os\nos.chdir(" + String(decoding: try encoder.encode(root.path), as: UTF8.self) + ")")
    try Data(script.utf8).write(to: native)
    try installFixtureExecutable(at: native)
    let transport = CodexConnection(); let fixtureClient = CodexClient(transport: transport)
    try await fixtureClient.start(executable: native, home: root)
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = DeskModel(connection: CodexIntegration(client: fixtureClient), store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: store)
    var project = Project(path: root.path); project.accessMode = .fullAccess
    model.state.projects = [project]; model.schedulerReady = true; model.connected = true; model.authenticated = true
    model.chatID = "visible"; model.draft = "keep draft"
    var job = ManagedJob(); job.name = "test"; job.prompt = "test"; job.engine = .codex; job.projectID = project.id
    job.browserSessionImport = try .init(profile: "Default", site: "linkedin.com")
    job.enabled = true; job.keepChatsActive = true
    #expect(await model.saveJob(job))
    let next = try #require(model.jobLedger.jobs.first?.nextRun)
    await model.launchJob(job.id)
    for task in Array(model.jobTasks.values) { await task.value }
    let run = try #require(model.jobLedger.runs.first)
    #expect(run.status == .running)
    #expect(model.state.chats.first { $0.id == run.threadID }?.isProtectedFromAutoArchive == true)
    #expect(model.jobExecutors[run.id] != nil)
    model.finishActiveTurn(threadID: run.threadID, turnID: "turn", status: .completed, hasError: false)
    for _ in 0..<100 {
        if model.jobLedger.runs.first?.status == .completed { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.jobLedger.runs.first?.status == .completed)
    #expect(model.chatID == "visible" && model.draft == "keep draft")
    try Data().write(to: root.appendingPathComponent("malformed"))
    await model.launchJob(job.id)
    for task in Array(model.jobTasks.values) { await task.value }
    #expect(model.jobLedger.runs.first?.status == .uncertain)
    #expect(model.jobLedger.jobs.first?.enabled == true)
    #expect(model.jobLedger.jobs.first?.nextRun == next)
    await model.tickJobs(now: next.addingTimeInterval(-1), controlDirectory: root.appendingPathComponent("schedule-control"))
    #expect(model.jobLedger.runs.count == 2)
    try FileManager.default.removeItem(at: root.appendingPathComponent("malformed"))
    await model.launchJob(job.id)
    for task in Array(model.jobTasks.values) { await task.value }
    let active = try #require(model.jobLedger.runs.first)
    #expect(active.status == .running)
    await model.stopJob(active)
    model.finishActiveTurn(threadID: active.threadID, turnID: "turn", status: .cancelled, hasError: false)
    for _ in 0..<100 {
        if model.jobLedger.runs.first?.status == .interrupted { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(model.jobLedger.runs.first?.status == .interrupted)
    #expect(model.jobLedger.jobs.first?.enabled == true)
    #expect(model.jobLedger.jobs.first?.nextRun == next)
    #expect(model.jobExecutors.isEmpty)
    await model.stopScheduler(); await transport.stop()
}

@Test @MainActor func claudeScheduledRecordIsReadOnlyAndSurvivesRemoval() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = DeskModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: store)
    var waitMode = false
    model.jobExecutorFactories[.claude] = { _, _, _, _ in
        ScriptedScheduledExecutor(behavior: waitMode ? .waitUntilStopped : .block("denied")) {
            try? Data().write(to: root.appendingPathComponent("sent"))
        }
    }
    var project = Project(path: root.path); project.accessMode = .fullAccess
    model.state.projects = [project]; model.schedulerReady = true
    var job = ManagedJob(); job.name = "Morning"; job.prompt = "collect"; job.engine = .claude; job.projectID = project.id
    job.enabled = true
    #expect(await model.saveJob(job))
    admitClaudeExecutorFixture(model, engine: job.engine)
    await model.launchJob(job.id)
    for task in Array(model.jobTasks.values) { await task.value }
    let run = try #require(model.jobLedger.runs.first)
    #expect(run.status == .blocked)
    let chat = try #require(model.state.chats.first { $0.scheduledRecord == run.id })
    #expect(run.threadID == chat.id && chat.title == "Morning" && chat.unreadCompletionID != nil)

    // Opening never contacts an engine (Claude is not connected here) and nothing is dispatched.
    try FileManager.default.removeItem(at: root.appendingPathComponent("sent"))
    await model.openChat(chat)
    #expect(model.error == nil && model.localHistoryNotice == nil)
    #expect(model.items.map(\.text) == ["collect", "denied", JobRunStatus.blocked.title])
    model.draft = "follow up"
    #expect(!model.canSend && !model.canGenerateSummary(chat.id))
    await model.send()
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("sent").path))
    // A reply becomes a new chat whose context is the record's saved run, built without any model call.
    let handoff = try await model.scheduledRecordHandoff(chat, goal: "follow up")
    let prompt = try handoff.prompt()
    #expect(handoff.origin.conversation.value == chat.id && handoff.includeTranscript)
    #expect(prompt.contains("follow up") && prompt.contains("collect") && prompt.contains("denied") && prompt.contains("Morning"))
    // Sending from the record reaches the follow-up with the typed text. The engine is unreachable here,
    // so it fails visibly: the record is not written to, no chat appears and the draft is kept.
    model.claudeConnected = true; model.claudeAuthenticated = true
    #expect(model.canSend)
    await model.send()
    #expect(model.error != nil && model.state.chats.count == 1 && model.chatID == chat.id && model.draft == "follow up")
    model.claudeConnected = false; model.claudeAuthenticated = false
    #expect(model.items.map(\.text) == ["collect", "denied", JobRunStatus.blocked.title])
    model.error = nil
    // The phone is told the record is read-only instead of offering a composer that is then rejected.
    let remote = try #require(await model.remoteSnapshot(projects: [project.id.uuidString]).chats.first { $0.id == chat.id })
    #expect(remote.readOnly == true && remote.supportsPhotos == false && remote.settings == nil)

    // Stopping from the chat stops the job; archive and delete need no engine and keep the run history.
    waitMode = true
    admitClaudeExecutorFixture(model, engine: job.engine)
    await model.launchJob(job.id)
    for _ in 0..<1500 {
        if FileManager.default.fileExists(atPath: root.appendingPathComponent("sent").path) { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    let active = try #require(model.jobLedger.runs.first)
    let live = try #require(model.state.chats.first { $0.scheduledRecord == active.id })
    #expect(active.status == .running && model.isBusy(threadID: live.id) && !model.canDeleteChat(live.id))
    await #expect(throws: ClientFailure.self) { _ = try await model.scheduledRecordHandoff(live, goal: "too early") }
    await model.openChat(live)
    await model.interrupt()
    for task in Array(model.jobTasks.values) { await task.value }
    #expect(model.jobLedger.runs.first?.status == .uncertain && !model.isBusy(threadID: live.id))
    #expect(await model.setChatArchived(live.id, archived: true, revealArchive: false))
    await model.deleteChat(chat.id)
    #expect(!model.state.chats.contains { $0.id == chat.id })
    #expect(model.jobLedger.runs.count == 2 && model.jobLedger.runs.last?.threadID == chat.id && model.jobLedger.runs.last?.output == "denied")
    #expect(model.error == nil)
    await model.stopScheduler()
}

@Test @MainActor func scheduledRunBlockersBecomeImportantMessages() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = DeskModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: store)
    model.jobExecutorFactories[.claude] = { _, _, _, _ in
        ScriptedScheduledExecutor(behavior: .complete("Report\n- BLOCKER: Answer Q-1 to unlock applications."))
    }
    var project = Project(path: root.path); project.accessMode = .fullAccess
    model.state.projects = [project]; model.schedulerReady = true
    var job = ManagedJob(); job.name = "Morning"; job.prompt = "collect"; job.engine = .claude; job.projectID = project.id
    #expect(await model.saveJob(job))
    for _ in 0..<2 {
        admitClaudeExecutorFixture(model, engine: job.engine)
        await model.launchJob(job.id)
        for task in Array(model.jobTasks.values) { await task.value }
    }
    #expect(model.jobLedger.runs.map(\.status) == [.completed, .completed])
    let item = try #require(model.attention.open.first)
    #expect(model.attention.open.count == 1 && item.kind == .blocker && item.occurrences == 2)
    #expect(item.text == "Answer Q-1 to unlock applications." && item.jobName == "Morning" && item.runID == model.jobLedger.runs.first?.id)
    #expect(model.state.chats.contains { $0.id == item.threadID })
    // Stored next to the job ledger, so the user's own file is never touched by tests.
    #expect(try await AttentionStore(file: root.appendingPathComponent("attention.json")).load().open.map(\.id) == [item.id])

    // While the blocker stays open, its chat is skipped by auto-archive; the superseded first run's chat is eligible.
    let later = Date().addingTimeInterval(7200)
    let blockerThread = try #require(item.threadID)
    let supersededThread = try #require(model.state.chats.first { $0.id != blockerThread }?.id)
    #expect(!model.autoArchiveCandidates(now: later).contains(blockerThread))
    #expect(model.autoArchiveCandidates(now: later).contains(supersededThread))

    model.openAttention()
    #expect(model.showingAttention && !model.showingJobs)
    await model.resolveAttention(item.id)
    #expect(model.openAttentionCount == 0 && model.attention.resolved.map(\.id) == [item.id])
    #expect(model.autoArchiveCandidates(now: later).contains(blockerThread))

    // Enabling per-routine protection marks future runs' chats protected from auto-archiving.
    job.keepChatsActive = true
    #expect(await model.saveJob(job))
    admitClaudeExecutorFixture(model, engine: job.engine)
    await model.launchJob(job.id)
    for task in Array(model.jobTasks.values) { await task.value }
    let protectedRunThread = try #require(model.jobLedger.runs.first?.threadID)
    #expect(model.state.chats.first { $0.id == protectedRunThread }?.isProtectedFromAutoArchive == true)
    #expect(!model.autoArchiveCandidates(now: later).contains(protectedRunThread))

    model.newChat()
    #expect(!model.showingAttention)
}
