import ClaudeAdapter
@_spi(NativeProtocol) import CodexAdapter
import Foundation
import Darwin
import AppKit
import SwiftUI
import Testing
import TestSupport
@testable import AppCore
@testable import AppUI

private func instant(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }
private func jobFixture() -> ManagedJob {
    var job = ManagedJob(); job.name = "Morning · Утро"; job.prompt = "Review today's work"; job.projectID = UUID()
    job.schedule = JobSchedule(rule: "FREQ=HOURLY;INTERVAL=1", timeZone: "Europe/Warsaw"); job.enabled = true
    return job
}
@Test func schedulerCalendarZonesDSTAndUnsupportedRules() throws {
    let daily = JobSchedule(rule: "FREQ=DAILY;BYHOUR=9;BYMINUTE=30;BYSECOND=0", timeZone: "Europe/Warsaw")
    #expect(try daily.next(after: instant("2026-03-28T10:00:00Z")) == instant("2026-03-29T07:30:00Z"))
    #expect(try daily.next(after: instant("2026-10-24T10:00:00Z")) == instant("2026-10-25T08:30:00Z"))
    let weekday = JobSchedule(rule: "FREQ=WEEKLY;BYHOUR=9;BYMINUTE=0;BYDAY=MO,TU,WE,TH,FR", timeZone: "Europe/Warsaw")
    #expect(try weekday.next(after: instant("2026-09-25T08:00:00Z")) == instant("2026-09-28T07:00:00Z"))
    let many = JobSchedule(rule: "RRULE:FREQ=DAILY;BYHOUR=8,9,10;BYMINUTE=0,30", timeZone: "UTC")
    #expect(try many.next(after: instant("2026-09-27T08:30:00Z")) == instant("2026-09-27T09:00:00Z"))
    for rule in ["FREQ=MONTHLY", "FREQ=HOURLY;BYMINUTE=30", "FREQ=MINUTELY;INTERVAL=0", "FREQ=HOURLY;COUNT=2", "FREQ=DAILY;BYHOUR=24;BYMINUTE=0", "FREQ=WEEKLY;BYHOUR=9;BYMINUTE=0", "FREQ=DAILY;BYHOUR=9;BYMINUTE=0;FREQ=DAILY"] {
        #expect(throws: (any Error).self) { try JobSchedule(rule: rule).next(after: Date()) }
    }
    #expect(throws: (any Error).self) { try JobSchedule(timeZone: "invalid").next(after: Date()) }
}
@Test func schedulerClaimsPersistBeforeDispatchAndCollapseMissedRuns() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let now = instant("2026-09-27T08:00:00Z"), job = jobFixture()
    _ = try await store.save(job, now: now)
    #expect(try await store.claim(job.id, manual: false, now: now) == nil)
    let (_, run) = try #require(await store.claim(job.id, manual: false, now: now.addingTimeInterval(86400)))
    let disk = try JSONDecoder().decode(JobLedger.self, from: Data(contentsOf: file))
    #expect(disk.runs.first?.id == run.id)
    #expect(disk.jobs.first?.nextRun == now.addingTimeInterval(90000))
    #expect(try await store.claim(job.id, manual: true) == nil)
    _ = try await store.finish(run.id, status: .completed)
    #expect(try await store.claim(job.id, manual: false, now: now.addingTimeInterval(86401)) == nil)
    let second = try #require(await store.claim(job.id, manual: true))
    _ = try await store.attach(second.1.id, thread: "test-thread", turn: "turn")
    await store.release()
    let restored = try await JobStore(file: file).load()
    #expect(restored.runs.first?.status == .uncertain)
    #expect(restored.runs.first?.threadID == "test-thread")
    #expect(restored.jobs.first?.enabled == true)
    #expect(restored.jobs.first?.nextRun == now.addingTimeInterval(90000))
}
@Test func schedulerOwnershipOneShotAndManualFailure() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), store = JobStore(file: root.appendingPathComponent("jobs.json"))
    _ = try await store.load()
    let other = JobStore(file: file)
    await #expect(throws: (any Error).self) { try await other.load() }
    var job = jobFixture(); let now = Date()
    job.schedule.once = now.addingTimeInterval(60)
    _ = try await store.save(job, now: now)
    let claimed = try #require(await store.claim(job.id, manual: false, now: now.addingTimeInterval(70)))
    #expect(try await store.load().jobs.first?.enabled == false)
    _ = try await store.finish(claimed.1.id, status: .blocked, output: "denied")
    #expect(try await store.load().runs.first?.status == .blocked)
    var imported = jobFixture(); imported.source = "codex:external"
    await #expect(throws: (any Error).self) { try await store.save(imported) }
    imported.sourceDisabled = true
    _ = try await store.save(imported)
    let manual = try #require(await store.claim(imported.id, manual: true, now: now))
    #expect(try await store.load().jobs.first { $0.id == imported.id }?.nextRun != nil)
    _ = try await store.finish(manual.1.id, status: .failed)
    #expect(try await store.load().jobs.first { $0.id == imported.id }?.enabled == true)
    await store.release()
}

@Test(arguments: [JobRunStatus.completed, .failed, .interrupted, .uncertain, .blocked], [false, true])
func schedulerRunOutcomesPreserveRecurringSchedule(status: JobRunStatus, manual: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), store = JobStore(file: file)
    var job = jobFixture()
    job.schedule = JobSchedule(rule: "FREQ=DAILY;BYHOUR=10;BYMINUTE=15", timeZone: "Europe/Warsaw")
    let due = instant("2026-09-29T08:15:00Z")
    _ = try await store.save(job, now: due.addingTimeInterval(-60))
    let (_, run) = try #require(await store.claim(job.id, manual: manual, now: due.addingTimeInterval(manual ? -30 : 0)))
    let scheduled = try #require(await store.load().jobs.first)
    let next = try #require(scheduled.nextRun)
    #expect(next == (manual ? due : instant("2026-09-30T08:15:00Z")))
    let finished = try await store.finish(run.id, status: status, output: "Recorded result")
    #expect(finished.jobs.first == scheduled)
    #expect(finished.runs.first?.status == status)
    #expect(finished.runs.first?.output == "Recorded result")
    #expect(finished.runs.first?.finished != nil)
    await store.release()
    let reopened = JobStore(file: file)
    #expect(try await reopened.load().jobs.first == scheduled)
    #expect(try await reopened.claim(job.id, manual: false, now: next.addingTimeInterval(-1)) == nil)
    let (_, subsequent) = try #require(await reopened.claim(job.id, manual: false, now: next))
    #expect(subsequent.id != run.id)
    #expect(try await reopened.claim(job.id, manual: false, now: next) == nil)
    #expect(try await reopened.load().runs.first { $0.id == run.id }?.status == status)
    await reopened.release()
}

@Test(arguments: [JobRunStatus.starting, .running])
func schedulerRecoveryPreservesNextOccurrenceWithoutReplaying(activeStatus: JobRunStatus) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), store = JobStore(file: file)
    let job = jobFixture(), now = instant("2026-09-29T08:00:00Z")
    _ = try await store.save(job, now: now)
    let due = now.addingTimeInterval(3600)
    let (_, run) = try #require(await store.claim(job.id, manual: false, now: due))
    if activeStatus == .running { _ = try await store.attach(run.id, thread: "recovered-thread", turn: "recovered-turn") }
    let scheduled = try #require(await store.load().jobs.first)
    let next = try #require(scheduled.nextRun)
    await store.release()
    let reopened = JobStore(file: file)
    let recovered = try await reopened.load()
    #expect(recovered.jobs.first == scheduled)
    #expect(recovered.runs.count == 1)
    #expect(recovered.runs.first?.id == run.id)
    #expect(recovered.runs.first?.status == .uncertain)
    #expect(recovered.runs.first?.finished != nil)
    // Delayed completion cannot replace the uncertain receipt or change the schedule.
    #expect(try await reopened.finish(run.id, status: .failed).jobs.first == scheduled)
    #expect(try await reopened.claim(job.id, manual: false, now: due) == nil)
    await reopened.release()
    #expect(try await reopened.load().runs.first?.finished == recovered.runs.first?.finished)
    let (_, subsequent) = try #require(await reopened.claim(job.id, manual: false, now: next))
    #expect(subsequent.id != run.id)
    #expect(try await reopened.load().runs.first { $0.id == run.id }?.status == .uncertain)
    await reopened.release()
}

@Test func schedulerExplicitPauseSurvivesManualFailureAndRecovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), store = JobStore(file: file)
    let now = instant("2026-09-29T08:00:00Z")
    var job = jobFixture()
    _ = try await store.save(job, now: now)
    job.enabled = false
    let paused = try #require(await store.save(job, now: now).jobs.first)
    #expect(paused.nextRun == nil)
    let (_, manual) = try #require(await store.claim(job.id, manual: true, now: now))
    #expect(try await store.finish(manual.id, status: .failed).jobs.first == paused)
    let (_, unfinished) = try #require(await store.claim(job.id, manual: true, now: now))
    await store.release()
    let reopened = JobStore(file: file)
    let recovered = try await reopened.load()
    #expect(recovered.jobs.first == paused)
    #expect(recovered.runs.first { $0.id == unfinished.id }?.status == .uncertain)
    #expect(try await reopened.claim(job.id, manual: false, now: now.addingTimeInterval(86400)) == nil)
    await reopened.release()
}
@Test func schedulerPersistenceFailureCannotClaim() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let job = jobFixture(); _ = try await store.save(job)
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
    await #expect(throws: (any Error).self) { try await store.claim(job.id, manual: true) }
    #expect(try await store.load().runs.isEmpty)
    await store.release()
}
@Test @MainActor func scheduledCodexRoutesRespectPermissionsAndPreserveSelection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys, json
    import os, pathlib
    calls = pathlib.Path(os.environ['CODEX_HOME']) / 'calls.jsonl'
    def record(m):
        with calls.open('a') as log: log.write(json.dumps(m) + '\n')
    def recorded():
        return [json.loads(line) for line in calls.read_text().splitlines()] if calls.exists() else []
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method']
        result={'userAgent':'codex/0.160.0 fixture'}
        if method=='thread/start': result={'thread':{'id':'scheduled-thread'}}
        if method=='turn/start': result={'turn':{'id':'scheduled-turn'}}
        if method=='test/requests': result=recorded()
        else: record(m)
        print(json.dumps({'id':m['id'],'result':result}),flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let connection = CodexConnection(); let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: root)
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: store)
    let project = Project(path: root.path); model.state.projects = [project]; model.projectID = project.id
    model.chatID = "visible-chat"; model.draft = "Keep my draft"; model.connected = true; model.authenticated = true
    model.schedulerReady = true
    var job = jobFixture(); job.projectID = project.id; job.model = "selected-model"; job.effort = "low"
    #expect(await model.saveJob(job))
    admitScheduledQuotaFixture(model, engine: job.engine)
    await model.launchJob(job.id)
    for task in Array(model.jobTasks.values) { await task.value }
    #expect(model.chatID == "visible-chat" && model.draft == "Keep my draft")
    let requests = try await connection.request("test/requests").array
    let start = try #require(requests.first { $0["method"].string == "thread/start" })
    let turn = try #require(requests.first { $0["method"].string == "turn/start" })
    #expect(start["params"]["modelProvider"].string == "openai")
    #expect(start["params"]["approvalPolicy"].string == "on-request")
    #expect(turn["params"]["sandboxPolicy"]["type"].string == "workspaceWrite")
    #expect(turn["params"]["model"].string == "selected-model")
    let conversation = try #require(model.state.chats.first { $0.nativeSession?.nativeID == "scheduled-thread" })
    #expect(model.jobLedger.runs.first?.threadID == conversation.id)
    #expect(conversation.id != "scheduled-thread")
    admitScheduledQuotaFixture(model, engine: job.engine)
    await model.launchJob(job.id)
    #expect(model.jobLedger.runs.count == 1)
    model.finishActiveTurn(threadID: conversation.id, turnID: "scheduled-turn", status: .completed, hasError: false)
    for _ in 0..<100 { if model.jobLedger.runs.first?.status == .completed { break }; try await Task.sleep(for: .milliseconds(10)) }
    #expect(model.jobLedger.runs.first?.status == .completed)
    await model.stopScheduler(); await connection.stop()
}

@Test func schedulerSerializesConcurrentClaimsAndCapsRunningWork() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let job = jobFixture(); _ = try await store.save(job)
    let count = try await withThrowingTaskGroup(of: Int.self) { group in
        for _ in 0..<10 { group.addTask { try await store.claim(job.id, manual: true) == nil ? 0 : 1 } }
        var count = 0; for try await n in group { count += n }; return count
    }
    #expect(count == 1)
    for _ in 0..<2 { let other = jobFixture(); _ = try await store.save(other); #expect(try await store.claim(other.id, manual: true) != nil) }
    let fourth = jobFixture(); _ = try await store.save(fourth)
    #expect(try await store.claim(fourth.id, manual: true) == nil)
    await store.release()
}

@Test @MainActor func scheduledCodexUnconfirmedSendKeepsScheduleWithoutRetry() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let executable = root.appendingPathComponent("engine.py")
    try Data(#"""
    #!\#(fixturePython)
    import sys,json
    import os, pathlib
    counter = pathlib.Path(os.environ['CODEX_HOME']) / 'starts'
    def starts(): return int(counter.read_text()) if counter.exists() else 0
    for line in sys.stdin:
        m=json.loads(line)
        if 'id' not in m: continue
        method=m['method']; result={'userAgent':'codex/0.160.0 fixture'}
        if method=='thread/start': result={'thread':{'id':'uncertain-thread-'+str(starts())}}
        if method=='turn/start':
            counter.write_text(str(starts() + 1))
            # A malformed acknowledgement leaves delivery unconfirmed.
            result={'userAgent':'codex/0.160.0 fixture'}
        if method=='test/count': result={'starts':starts()}
        print(json.dumps({'id':m['id'],'result':result}),flush=True)
    """#.utf8).write(to: executable)
    try installFixtureExecutable(at: executable)
    let connection = CodexConnection(); let fixtureClient = CodexClient(transport: connection)
    try await fixtureClient.start(executable: executable, home: root)
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = WorkspaceModel(connection: CodexIntegration(client: fixtureClient), store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: store)
    let project = Project(path: root.path); model.state.projects = [project]; model.connected = true; model.authenticated = true; model.schedulerReady = true
    var job = jobFixture(); job.projectID = project.id
    #expect(await model.saveJob(job))
    let control = root.appendingPathComponent("schedule-control")
    let due = try #require(model.jobLedger.jobs.first?.nextRun)
    admitScheduledQuotaFixture(model, engine: job.engine)
    await model.tickJobs(now: due, controlDirectory: control)
    for task in Array(model.jobTasks.values) { await task.value }
    #expect(model.jobLedger.runs.first?.status == .uncertain)
    #expect(model.jobLedger.jobs.first?.enabled == true)
    let first = try #require(model.jobLedger.runs.first?.id)
    let next = try #require(model.jobLedger.jobs.first?.nextRun)
    #expect(next == due.addingTimeInterval(3600))
    admitScheduledQuotaFixture(model, engine: job.engine)
    await model.tickJobs(now: due, controlDirectory: control)
    await model.tickJobs(now: next.addingTimeInterval(-1), controlDirectory: control)
    #expect(try await connection.request("test/count")["starts"].int == 1)
    await model.tickJobs(now: next, controlDirectory: control)
    for task in Array(model.jobTasks.values) { await task.value }
    #expect(try await connection.request("test/count")["starts"].int == 2)
    #expect(model.jobLedger.runs.count == 2)
    #expect(model.jobLedger.runs.first?.id != first)
    #expect(model.jobLedger.runs.first { $0.id == first }?.status == .uncertain)
    await model.stopScheduler(); await connection.stop()
}

// Opt-in rendering uses synthetic data and process-local language defaults, never the running app.
@Test(.enabled(if: ProcessInfo.processInfo.environment["SWITCHBOARD_SCHEDULE_RENDER_DIR"] != nil))
@MainActor func schedulerEditorRenderProbe() throws {
    let language = ProcessInfo.processInfo.environment["SWITCHBOARD_SCHEDULE_RENDER_LANGUAGE"] ?? "ru"
    UserDefaults.standard.setVolatileDomain([AppLanguage.preferenceKey: language], forName: UserDefaults.argumentDomain)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let project = Project(path: "/tmp/example-project"); model.state.projects = [project]
    var job = jobFixture(); job.projectID = project.id; job.schedule = JobSchedule(); job.source = "claude:example"; job.enabled = false; job.engine = .claude
    let host = NSHostingView(rootView: JobEditor(model: model, job: job).environment(\.locale, L10n.locale).preferredColorScheme(.light).background(Color.white))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 700), styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host; host.frame = NSRect(x: 0, y: 0, width: 640, height: 700)
    window.backgroundColor = .white
    window.orderBack(nil)
    RunLoop.current.run(until: Date().addingTimeInterval(0.3))
    host.layoutSubtreeIfNeeded(); host.displayIfNeeded()
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SWITCHBOARD_SCHEDULE_RENDER_DIR"]!)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try data.write(to: folder.appendingPathComponent("schedule-editor-" + language + ".png"))
    #expect(L10n.language.rawValue == language)
    window.orderOut(nil)
}

@Test func schedulerReleaseUnlocksEvenWithDuplicatedDescriptor() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json")
    let store = JobStore(file: file)
    _ = try await store.load()
    // dup models the shared open file description retained briefly by a forked child.
    let suffix = "/" + root.lastPathComponent + "/jobs.json.lock"
    var duplicate: Int32 = -1
    let stride = MemoryLayout<proc_fdinfo>.stride
    let size = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, nil, 0)
    #expect(size > 0)
    var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 16)
    let filled = proc_pidinfo(getpid(), PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
    for entry in fds.prefix(max(0, Int(filled) / stride)) {
        let fd = entry.proc_fd
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let result = path.withUnsafeMutableBytes { fcntl(fd, F_GETPATH, $0.baseAddress!) }
        if result == 0 && String(cString: path).hasSuffix(suffix) {
            duplicate = dup(fd); break
        }
    }
    defer { if duplicate >= 0 { close(duplicate) } }
    #expect(duplicate >= 0)
    await store.release()
    let replacement = JobStore(file: file)
    _ = try await replacement.load()
    await replacement.release()
}

private actor HangingExecutorFixture: AgentScheduledExecutor {
    var stops = 0, executions = 0
    func descriptor() -> AgentResult<AgentDescriptor> {
        .success(.init(context: .init(connection: .init(agent: .claudeCode, id: UUID()), accountRevision: UUID()),
            identityMode: .externalCLI, capabilities: [.scheduledExecution], permissions: .externalPolicyOnly, routes: [.externalConfiguration]))
    }
    func execute(_ request: AgentExecutionRequest, willStart: @escaping @Sendable () async throws -> Void) async -> AgentResult<AgentScheduledResult> {
        executions += 1
        try? await willStart()
        while stops == 0 && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(10)) }
        return .success(.finished(.cancelled, output: "stopped"))
    }
    func stop() { stops += 1 }
}

@Test @MainActor func watchdogStopsOverdueRunsOnceAndNeverReplays() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")),
                          jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let fixture = HangingExecutorFixture()
    model.jobExecutorFactories[.claude] = { _, _, _, _ in fixture }
    let project = Project(path: root.path); model.state.projects = [project]; model.schedulerReady = true
    var job = ManagedJob(); job.name = "Hangs"; job.prompt = "work"; job.projectID = project.id; job.engine = .claude
    #expect(await model.saveJob(job))
    admitScheduledQuotaFixture(model, engine: job.engine)
    await model.launchJob(job.id)
    for _ in 0..<200 where model.jobLedger.runs.first?.status != .running { try await Task.sleep(for: .milliseconds(10)) }
    let run = try #require(model.jobLedger.runs.first)
    // Within the deadline nothing happens.
    await model.watchScheduler(now: run.started.addingTimeInterval(JobRun.deadline - 60))
    let stopsBefore = await fixture.stops
    #expect(model.jobLedger.runs.first?.status == .running && stopsBefore == 0)
    // Past it, the run is recorded as uncertain with the watchdog's reason, the executor is stopped once.
    await model.watchScheduler(now: run.started.addingTimeInterval(JobRun.deadline + 60))
    for task in Array(model.jobTasks.values) { await task.value }
    let finished = try #require(model.jobLedger.runs.first)
    #expect(finished.status == .uncertain && finished.output.contains("3"))
    let (stops, executions) = (await fixture.stops, await fixture.executions)
    #expect(stops == 1 && executions == 1)
    #expect(model.attention.open.contains { $0.runID == run.id })
    // A later tick neither stops nor replays it.
    await model.watchScheduler(now: run.started.addingTimeInterval(JobRun.deadline + 600))
    let (laterStops, laterExecutions) = (await fixture.stops, await fixture.executions)
    #expect(laterStops == 1 && laterExecutions == 1 && model.jobLedger.runs.count == 1)
}

@Test @MainActor func watchdogRetriesASchedulerThatStoppedAfterAnError() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json")
    let other = JobStore(file: file)
    _ = try await other.load() // Another owner holds the schedules.
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: JobStore(file: file))
    let now = Date()
    await model.watchScheduler(now: now)
    #expect(!model.schedulerReady)
    await other.release()
    // Retried no sooner than five minutes after the failed attempt.
    await model.watchScheduler(now: now.addingTimeInterval(60))
    #expect(!model.schedulerReady)
    await model.watchScheduler(now: now.addingTimeInterval(301))
    #expect(model.schedulerReady)
}

@Test func schedulerQuotaWaitSurvivesRestartAndConsumesNoSlot() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let now = instant("2026-11-12T08:00:00Z"), job = jobFixture()
    _ = try await store.save(job, now: now)
    let (_, waiting) = try #require(await store.deferForQuota(job.id, manual: false, resetAt: now.addingTimeInterval(7200),
        nextCheckAt: now.addingTimeInterval(7200), model: "bound-model", accountID: "bound-account", now: now.addingTimeInterval(3600)))
    #expect(!waiting.status.occupiesSlot && waiting.status.blocksDuplicate)
    #expect(!waiting.isOverdue(now: now.addingTimeInterval(86400)))
    #expect(try await store.claim(job.id, manual: true, now: now) == nil)
    #expect(try await store.claim(job.id, manual: false, now: now.addingTimeInterval(14400)) == nil)
    #expect(try await store.load().jobs.first?.nextRun == now.addingTimeInterval(18000))
    for _ in 0..<3 {
        let other = jobFixture(); _ = try await store.save(other, now: now)
        #expect(try await store.claim(other.id, manual: true, now: now) != nil)
    }
    await store.release()
    let reopened = JobStore(file: file)
    let saved = try #require(await reopened.load().runs.first { $0.id == waiting.id })
    #expect(saved.status == .waitingForQuota)
    #expect(saved.quotaWait?.model == "bound-model" && saved.quotaWait?.accountID == "bound-account")
    #expect(try await reopened.claimQuotaResume(waiting.id, now: now.addingTimeInterval(7199)) == nil)
    let (snapshot, resumed) = try #require(await reopened.claimQuotaResume(waiting.id, now: now.addingTimeInterval(7200)))
    #expect(snapshot.id == job.id && snapshot.prompt == job.prompt)
    #expect(resumed.id == waiting.id && resumed.status == .starting)
    #expect(!resumed.isOverdue(now: now.addingTimeInterval(7201)))
    #expect(try await reopened.claimQuotaResume(waiting.id, now: now.addingTimeInterval(7200)) == nil)
    await reopened.release()
    let crashed = JobStore(file: file)
    #expect(try await crashed.load().runs.first { $0.id == waiting.id }?.status == .uncertain)
    #expect(try await crashed.claimQuotaResume(waiting.id, now: now.addingTimeInterval(86400)) == nil)
    await crashed.release()
}

@Test func schedulerQuotaSuspendPreservesChatAndEditsCancelWait() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let now = Date(); var job = jobFixture()
    _ = try await store.save(job, now: now)
    let (_, run) = try #require(await store.claim(job.id, manual: true, now: now))
    _ = try await store.attach(run.id, thread: "original-chat", turn: "quota-turn")
    let ledger = try await store.suspendForQuota(run.id, resetAt: nil, nextCheckAt: now, model: "m", accountID: "a", now: now)
    #expect(ledger.runs.first?.threadID == "original-chat")
    #expect(ledger.runs.first?.quotaWait?.suspendedTurnID == "quota-turn")
    let later = now.addingTimeInterval(300)
    _ = try await store.updateQuotaWait(run.id, resetAt: later, nextCheckAt: later, output: "waiting")
    #expect(try await store.claimQuotaResume(run.id, now: now) == nil)
    job.enabled = false
    let edited = try await store.save(job, now: now)
    #expect(edited.runs.first?.status == .interrupted)
    #expect(try await store.claimQuotaResume(run.id, now: later) == nil)
    await store.release()
}

@Test func schedulerLegacyRunDecodesWithoutQuotaFields() throws {
    let run = JobRun(jobID: UUID(), engine: .codex, name: "legacy", started: Date())
    let data = try JSONEncoder().encode(run)
    let decoded = try JSONDecoder().decode(JobRun.self, from: data)
    #expect(decoded.quotaWait == nil && decoded.executionStartedAt == nil)
}

@Test func schedulerOneShotQuotaWaitResumesAfterNaturalDisableAndCancelIsFinal() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let now = Date(), due = now.addingTimeInterval(60)
    var job = jobFixture(); job.schedule = JobSchedule(once: due)
    _ = try await store.save(job, now: now)
    let (_, wait) = try #require(await store.deferForQuota(job.id, manual: false, resetAt: nil,
        nextCheckAt: due, model: "m", accountID: "original", now: due))
    #expect(try await store.load().jobs.first?.enabled == false)
    let (_, resumed) = try #require(await store.claimQuotaResume(wait.id, now: due))
    #expect(resumed.executionAccountID == "original")
    _ = try await store.attach(wait.id, thread: "chat", turn: "turn")
    _ = try await store.suspendForQuota(wait.id, resetAt: nil, nextCheckAt: due, model: "m", accountID: "replacement", now: due)
    #expect(try await store.load().runs.first?.quotaWait?.accountID == "original")
    _ = try await store.cancelQuotaWait(wait.id)
    #expect(try await store.claimQuotaResume(wait.id, now: due) == nil)
    await store.release()
}

@Test func schedulerQuotaResumeBindsFirstConfirmedAccountAndResolvedModel() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json")), now = Date()
    let job = jobFixture(); _ = try await store.save(job, now: now)
    let (_, waiting) = try #require(await store.deferForQuota(job.id, manual: true, resetAt: nil,
        nextCheckAt: now, model: "resolved-model", accountID: nil, now: now))
    let (snapshot, resumed) = try #require(await store.claimQuotaResume(waiting.id, now: now, accountID: "first-confirmed"))
    #expect(snapshot.model == "resolved-model")
    #expect(resumed.executionAccountID == "first-confirmed")
    #expect(resumed.quotaWait?.accountID == "first-confirmed")
    _ = try await store.suspendForQuota(waiting.id, resetAt: nil, nextCheckAt: now, model: "resolved-model", accountID: "other", now: now)
    #expect(try await store.claimQuotaResume(waiting.id, now: now, accountID: "other") == nil)
    let (_, sameAccount) = try #require(await store.claimQuotaResume(waiting.id, now: now, accountID: "first-confirmed"))
    #expect(sameAccount.executionAccountID == "first-confirmed")
    // The completion can precede attach; its turn ID still guards against late duplicate events.
    _ = try await store.suspendForQuota(waiting.id, resetAt: nil, nextCheckAt: now,
        model: "resolved-model", accountID: "first-confirmed", now: now, suspendedTurnID: "early-completion")
    _ = try await store.updateQuotaWait(waiting.id, resetAt: nil, nextCheckAt: now, output: "cleanup", countCheck: false)
    let preserved = try #require(await store.load().runs.first)
    #expect(preserved.quotaWait?.suspendedTurnID == "early-completion")
    #expect(preserved.quotaWait?.checkCount == nil)
    await store.release()
}

@Test func schedulerQuotaWaitPreservesBoundExecutionPermissionsAndModel() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let now = Date(), job = jobFixture()
    _ = try await store.save(job, now: now)
    let (_, run) = try #require(await store.claim(job.id, manual: true, now: now, accountID: "account"))
    let permissions = AgentPermissionProfile.workspace()
    _ = try await store.bindExecution(run.id, model: "actual-model", permissions: permissions)
    _ = try await store.suspendForQuota(run.id, resetAt: nil, nextCheckAt: now, model: "changed-default", accountID: "account", now: now)
    await store.release()
    let reopened = JobStore(file: file)
    let (snapshot, resumed) = try #require(await reopened.claimQuotaResume(run.id, now: now, accountID: "account"))
    #expect(snapshot.model == "actual-model")
    #expect(resumed.quotaWait?.model == "actual-model")
    #expect(resumed.executionModel == "actual-model")
    #expect(resumed.executionPermissions == permissions)
    await reopened.release()
}

@Test func schedulerQuotaResumeAtomicallyCoalescesOverdueRecurrence() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let now = instant("2026-11-12T08:00:00Z"), job = jobFixture()
    _ = try await store.save(job, now: now)
    let (_, waiting) = try #require(await store.deferForQuota(job.id, manual: false, resetAt: nil,
        nextCheckAt: now, model: "m", accountID: "a", now: now.addingTimeInterval(3600)))
    let resumeAt = now.addingTimeInterval(14400)
    let (_, resumed) = try #require(await store.claimQuotaResume(waiting.id, now: resumeAt, accountID: "a"))
    #expect(resumed.quotaWait?.coalescedOccurrences == 1)
    let ledger = try await store.load()
    #expect(ledger.jobs.first?.schedule == job.schedule)
    #expect(ledger.jobs.first?.nextRun == resumeAt.addingTimeInterval(3600))
    _ = try await store.finish(waiting.id, status: .completed)
    #expect(try await store.claim(job.id, manual: false, now: resumeAt) == nil)
    #expect(try await store.claim(job.id, manual: false, now: resumeAt.addingTimeInterval(3600)) != nil)
    await store.release()
}

@Test func jobStoreArchivesCompletedRunsBeyond200AndStaysCompatibleWithPythonJobs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("job-archive-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("scheduled-jobs.json")
    let job = jobFixture()
    let base = instant("2026-12-01T00:00:00Z")

    // Seed 215 completed runs plus 1 waitingForQuota run directly into scheduled-jobs.json.
    var seed = JobLedger()
    seed.jobs = [job]
    var waiting = JobRun(jobID: job.id, engine: job.engine, name: job.name, started: base.addingTimeInterval(-100))
    waiting.status = .waitingForQuota
    seed.runs.append(waiting)
    for i in 0..<215 {
        var run = JobRun(jobID: job.id, engine: job.engine, name: job.name, started: base.addingTimeInterval(Double(i) * 60))
        run.status = .completed
        run.finished = run.started.addingTimeInterval(30)
        run.output = "run-\(i)"
        seed.runs.append(run)
    }
    try JSONEncoder().encode(seed).write(to: file, options: .atomic)

    // Loading through JobStore archives the oldest 15 completed runs while keeping the waiting run + latest 200 completed runs.
    let store = JobStore(file: file)
    let loaded = try await store.load()
    #expect(loaded.runs.count == 201)
    #expect(loaded.runs.contains { $0.id == waiting.id && $0.status == .waitingForQuota })
    let keptCompleted = loaded.runs.filter { !$0.status.blocksDuplicate }
    #expect(keptCompleted.count == 200)
    #expect(keptCompleted.contains { $0.output == "run-214" })
    #expect(!keptCompleted.contains { $0.output == "run-0" })

    // Archived JSONL exists with 0600 permissions and holds all 15 oldest runs.
    let archiveURL = store.archiveFile
    #expect(archiveURL.lastPathComponent == "scheduled-jobs-archive.jsonl")
    let mode = try FileManager.default.attributesOfItem(atPath: archiveURL.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    let archiveLines = try Data(contentsOf: archiveURL).split(separator: 0x0A)
    #expect(archiveLines.count == 15)
    let archivedRuns = try archiveLines.map { try JSONDecoder().decode(JobRun.self, from: Data($0)) }
    #expect(archivedRuns.contains { $0.output == "run-0" })
    #expect(archivedRuns.contains { $0.output == "run-14" })
    #expect(!archivedRuns.contains { $0.output == "run-15" })

    // ChatDirectoryRuntime/jobs.py reads the pruned scheduled-jobs.json cleanly.
    let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("ChatDirectoryRuntime/server.py")
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    process.arguments = ["-I", script.path, "--chat", "c1", "--root", root.path, "--app-state"]
    let input = Pipe(), output = Pipe()
    process.standardInput = input; process.standardOutput = output
    try process.run()
    let reqs: [[String: Any]] = [
        ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": ["protocolVersion": "2025-06-18"]],
        ["jsonrpc": "2.0", "method": "notifications/initialized"],
        ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": ["name": "list_scheduled_jobs", "arguments": ["include_recent_runs": 2]]],
    ]
    for req in reqs { input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: req) + Data("\n".utf8)) }
    try input.fileHandleForWriting.close()
    process.waitUntilExit()
    let lines = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).split(separator: "\n")
    let reply = try #require(lines.compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }.first { $0["id"] as? Int == 2 })
    let textContent = try #require((((reply["result"] as? [String: Any])?["content"] as? [[String: Any]])?.first?["text"] as? String))
    let payload = try #require(try JSONSerialization.jsonObject(with: Data(textContent.utf8)) as? [String: Any])
    #expect(payload["status"] as? String == "ok")
    let jobsList = try #require(payload["jobs"] as? [[String: Any]])
    #expect(jobsList.count == 1 && jobsList[0]["total_runs"] as? Int == 201)
    await store.release()
}
