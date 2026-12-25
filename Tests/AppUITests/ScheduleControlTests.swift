import Foundation
import Testing
@testable import AppCore
@testable import AppUI

private func controlRequest(job: ManagedJob? = nil) throws -> ScheduleControlRequest {
    var object: [String: Any] = ["version": 1, "id": UUID().uuidString, "expires": Date().addingTimeInterval(60).timeIntervalSinceReferenceDate, "operation": job == nil ? "list" : "update"]
    if let job { object["expected"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(job)) }
    return try JSONDecoder().decode(ScheduleControlRequest.self, from: JSONSerialization.data(withJSONObject: object))
}

@Test func scheduleControlPreservesPermissionsAndRequiresPausedSource() throws {
    var job = ManagedJob(); job.name = "Test"; job.prompt = "old"; job.projectID = UUID(); job.source = "codex:test"
    job.model = "selected-model"; job.effort = "medium"
    var request = try controlRequest(job: job); request.enabled = true; request.prompt = "new"; request.confirmSourceDisabled = true
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    let result = try ScheduleControl.updated(request, originalPaused: true)
    #expect(result.enabled && result.sourceDisabled && result.prompt == "new")
    #expect(result.projectID == job.projectID && result.route == job.route && result.model == job.model && result.effort == job.effort)
    #expect(result.acceptsExternalPolicy == job.acceptsExternalPolicy)
}

@Test func scheduleControlReplacesOnlyRecurringSupportedSchedules() throws {
    var job = ManagedJob(); job.name = "Test"; job.prompt = "keep"; job.projectID = UUID(); job.enabled = true
    job.schedule = JobSchedule(rule: "FREQ=DAILY;BYHOUR=8,9,10;BYMINUTE=0", timeZone: "Europe/Warsaw")
    var request = try controlRequest(job: job)
    request.schedule = JobSchedule(rule: "FREQ=DAILY;BYHOUR=8,10,12;BYMINUTE=0;BYSECOND=0", timeZone: "Europe/Warsaw")
    let result = try ScheduleControl.updated(request, originalPaused: false)
    #expect(result.schedule == request.schedule && result.prompt == "keep" && result.enabled)
    for invalid in [JobSchedule(rule: "FREQ=DAILY;BYHOUR=8;BYMINUTE=0;COUNT=3", timeZone: "Europe/Warsaw"),
                    JobSchedule(rule: "FREQ=DAILY;BYHOUR=8;BYMINUTE=0", timeZone: "Mars/Base"),
                    JobSchedule(rule: "", timeZone: "Europe/Warsaw", once: Date().addingTimeInterval(3600))] {
        request.schedule = invalid
        #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    }
    request.schedule = job.schedule; request.operation = "browser-import"; request.clearBrowserSessionImport = true
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
}

@Test func scheduleControlRejectsConcurrentChangesAndBusyJobs() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    var job = ManagedJob(); job.name = "Test"; job.prompt = "old"; job.projectID = UUID()
    _ = try await store.save(job)
    var other = job; other.prompt = "UI edit"; _ = try await store.save(other)
    job.prompt = "stale edit"
    await #expect(throws: (any Error).self) { try await store.save(job, expected: job) }
    #expect(try await store.load().jobs.first?.prompt == "UI edit")
    _ = try await store.claim(other.id, manual: true)
    await #expect(throws: (any Error).self) { try await store.save(other, expected: other) }
    await store.release()
}

@Test @MainActor func scheduleControlClaimsOnceAndRejectsExpiredCommands() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let request = try controlRequest()
    let file = root.appendingPathComponent(request.id.uuidString + ".request.json")
    let data = try JSONEncoder().encode(request)
    try data.write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    var count = 0
    try await ScheduleControl.drain(directory: root) { _ in count += 1; return [] }
    #expect(count == 1)
    // Resubmission with the same ID and a lost reply cannot repeat a mutation.
    try FileManager.default.removeItem(at: root.appendingPathComponent(request.id.uuidString + ".response.json"))
    try data.write(to: file)
    try await ScheduleControl.drain(directory: root) { _ in count += 1; return [] }
    #expect(count == 1)
    var expired = try controlRequest(); expired.expires = Date().addingTimeInterval(-1)
    try JSONEncoder().encode(expired).write(to: root.appendingPathComponent(expired.id.uuidString + ".request.json"))
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: root.appendingPathComponent(expired.id.uuidString + ".request.json").path)
    try await ScheduleControl.drain(directory: root) { _ in count += 1; return [] }
    let reply = try JSONDecoder().decode(ScheduleControlReply.self, from: Data(contentsOf: root.appendingPathComponent(expired.id.uuidString + ".response.json")))
    #expect(reply.status == "rejected" && count == 1)
}

@Test @MainActor func scheduleControlPrunesOldReceiptPairsBoundedAndKeepsYoungOnes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    func receipt(age: TimeInterval, stem: String = UUID().uuidString, response: Bool = true) throws {
        for suffix in response ? [".claimed.json", ".response.json"] : [".claimed.json"] {
            let file = root.appendingPathComponent(stem + suffix)
            try Data("{}".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o600, .modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: file.path)
        }
    }
    for _ in 0..<40 { try receipt(age: 25 * 3600) }
    try receipt(age: 3600, stem: "0F0F0F0F-0000-4000-8000-00000000000A")
    try receipt(age: 25 * 3600, stem: "0F0F0F0F-0000-4000-8000-00000000000B", response: false)
    try receipt(age: 25 * 3600, stem: "not-a-uuid")
    try receipt(age: 25 * 3600, stem: "0f0f0f0f-0000-4000-8000-00000000000c")
    func names() throws -> Set<String> { Set(try FileManager.default.contentsOfDirectory(atPath: root.path)) }
    try await ScheduleControl.drain(directory: root) { _ in Issue.record("No request was written"); return [] }
    // 64 deletions: 32 of the 40 old pairs; the rest waits for the next pass.
    #expect(try names().count == 16 + 7)
    try await ScheduleControl.drain(directory: root) { _ in Issue.record("No request was written"); return [] }
    #expect(try names() == ["0F0F0F0F-0000-4000-8000-00000000000A.claimed.json", "0F0F0F0F-0000-4000-8000-00000000000A.response.json",
                            "0F0F0F0F-0000-4000-8000-00000000000B.claimed.json",
                            "not-a-uuid.claimed.json", "not-a-uuid.response.json",
                            "0f0f0f0f-0000-4000-8000-00000000000c.claimed.json", "0f0f0f0f-0000-4000-8000-00000000000c.response.json"])
}

@Test @MainActor func scheduleControlSkipsListingWhileDirectoryModificationTimeIsUnchanged() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    var count = 0
    // A directory that settled before the pass is trusted; one written during the pass is listed again.
    let settled = Date().addingTimeInterval(-10)
    try FileManager.default.setAttributes([.modificationDate: settled], ofItemAtPath: root.path)
    try await ScheduleControl.drain(directory: root) { _ in count += 1; return [] }
    let request = try controlRequest()
    let file = root.appendingPathComponent(request.id.uuidString + ".request.json")
    try JSONEncoder().encode(request).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    try FileManager.default.setAttributes([.modificationDate: settled], ofItemAtPath: root.path)
    try await ScheduleControl.drain(directory: root) { _ in count += 1; return [] }
    #expect(count == 0 && FileManager.default.fileExists(atPath: file.path))
    try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: root.path)
    try await ScheduleControl.drain(directory: root) { _ in count += 1; return [] }
    #expect(count == 1 && !FileManager.default.fileExists(atPath: file.path))
    #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent(request.id.uuidString + ".response.json").path))
}

@Test @MainActor func scheduleControlUpdatesLiveModelAndPersistsWithoutDispatch() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let inbox = root.appendingPathComponent("control")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: store)
    let project = Project(path: root.path); model.state.projects = [project]; model.schedulerReady = true
    var job = ManagedJob(); job.name = "Test"; job.prompt = "old"; job.projectID = project.id
    #expect(await model.saveJob(job))
    var request = try controlRequest(job: job); request.enabled = true; request.prompt = "no submissions"
    let file = inbox.appendingPathComponent(request.id.uuidString + ".request.json")
    try JSONEncoder().encode(request).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    await model.processScheduleControl(directory: inbox)
    let updated = try #require(model.jobLedger.jobs.first)
    #expect(updated.enabled && updated.prompt == "no submissions")
    #expect(updated.nextRun != nil && model.jobLedger.runs.isEmpty)
    #expect(try await store.load().jobs.first == updated)
    var reschedule = try controlRequest(job: updated)
    reschedule.schedule = JobSchedule(rule: "FREQ=DAILY;BYHOUR=8,10;BYMINUTE=0", timeZone: "Europe/Warsaw")
    let rescheduleFile = inbox.appendingPathComponent(reschedule.id.uuidString + ".request.json")
    try JSONEncoder().encode(reschedule).write(to: rescheduleFile)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rescheduleFile.path)
    await model.processScheduleControl(directory: inbox)
    let rescheduled = try #require(model.jobLedger.jobs.first)
    #expect(rescheduled.schedule == reschedule.schedule && rescheduled.prompt == "no submissions")
    #expect(rescheduled.nextRun == (try reschedule.schedule?.next(after: Date())) && model.jobLedger.runs.isEmpty)
    await model.stopScheduler()
}

@Test @MainActor func scheduleControlFailsClosedAndReportsUncertainPersistence() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let request = try controlRequest()
    var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any])
    object["shell"] = "must never execute"
    let file = root.appendingPathComponent(request.id.uuidString + ".request.json")
    try JSONSerialization.data(withJSONObject: object).write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    var called = false
    try await ScheduleControl.drain(directory: root) { _ in called = true; return [] }
    #expect(!called)
    let second = try controlRequest()
    let secondFile = root.appendingPathComponent(second.id.uuidString + ".request.json")
    try JSONEncoder().encode(second).write(to: secondFile)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secondFile.path)
    try await ScheduleControl.drain(directory: root) { _ in throw ScheduleControlUncertain() }
    let reply = try JSONDecoder().decode(ScheduleControlReply.self, from: Data(contentsOf: root.appendingPathComponent(second.id.uuidString + ".response.json")))
    #expect(reply.status == "uncertain")
}

private func importFixture(_ root: URL, rule: String = "FREQ=DAILY;BYHOUR=9;BYMINUTE=30") throws -> URL {
    let folder = root.appendingPathComponent("sources/routine")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("version = 1\nid = \"routine\"\nname = \"Routine\"\nkind = \"heartbeat\"\nstatus = \"ACTIVE\"\nprompt = \"Read, never send.\"\nrrule = \"\(rule)\"\n".utf8).write(to: folder.appendingPathComponent("automation.toml"))
    return folder.deletingLastPathComponent()
}

@Test func scheduleControlCreatesOnlyBoundedRecurringTasks() throws {
    let project = ScheduleProject(id: UUID(), path: "/tmp")
    var input = ScheduleCreate(name: " Digest ", prompt: "Read, never send.", engine: .claude, projectID: project.id,
        schedule: JobSchedule(rule: "FREQ=DAILY;BYHOUR=8;BYMINUTE=0", timeZone: "Europe/Warsaw"), model: "claude-opus-5-5", effort: "medium")
    let job = try ScheduleControl.created(input, project: project)
    #expect(job.name == "Digest" && job.prompt == input.prompt && job.engine == .claude && job.projectID == project.id)
    #expect(!job.enabled && job.nextRun == nil && job.source == nil && !job.sourceDisabled)
    #expect(job.route == .direct && job.roleID == nil && job.routine == nil && job.acceptsExternalPolicy == nil && job.browserSessionImport == nil)
    #expect(job.schedule == JobSchedule(rule: "FREQ=DAILY;BYHOUR=8;BYMINUTE=0", timeZone: "Europe/Warsaw"))
    input.enabled = true
    #expect(try ScheduleControl.created(input, project: project).enabled)
    #expect(job.allowRemoteConnectors == nil)
    input.allowRemoteConnectors = true
    #expect(try ScheduleControl.created(input, project: project).allowsRemoteConnectors)
    for broken in [{ $0.name = " " }, { $0.prompt = "\n" }, { $0.model = "" }, { $0.effort = "turbo" },
                   { $0.projectID = UUID() }, { $0.schedule = JobSchedule(rule: "FREQ=DAILY;BYHOUR=8;BYMINUTE=0", timeZone: "Mars/Base") },
                   { $0.schedule = JobSchedule(rule: "FREQ=DAILY;BYHOUR=8;BYMINUTE=0;COUNT=2", timeZone: "UTC") },
                   { $0.schedule = JobSchedule(rule: "", timeZone: "UTC", once: Date().addingTimeInterval(3600)) },
                   { $0.schedule = JobSchedule(rule: "", timeZone: "UTC") }] as [(inout ScheduleCreate) -> Void] {
        var invalid = input; broken(&invalid)
        #expect(throws: (any Error).self) { try ScheduleControl.created(invalid, project: project) }
    }
}

@Test @MainActor func scheduleControlCreatesThroughOwningSchedulerAndRejectsExtraFields() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let inbox = root.appendingPathComponent("control"), originals = root.appendingPathComponent("originals")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: store)
    let project = Project(path: root.path); model.state.projects = [project]; model.schedulerReady = true
    func post(_ object: [String: Any]) throws -> UUID {
        var object = object
        let id = UUID(); object["version"] = 1; object["id"] = id.uuidString
        object["expires"] = Date().addingTimeInterval(60).timeIntervalSinceReferenceDate
        let file = inbox.appendingPathComponent(id.uuidString + ".request.json")
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return id
    }
    func reply(_ id: UUID) throws -> ScheduleControlReply {
        try JSONDecoder().decode(ScheduleControlReply.self, from: Data(contentsOf: inbox.appendingPathComponent(id.uuidString + ".response.json")))
    }
    let created: [String: Any] = ["name": "Digest", "prompt": "Read, never send.", "engine": "codex", "projectID": project.id.uuidString,
                                  "schedule": ["rule": "FREQ=HOURLY;INTERVAL=2", "timeZone": "Europe/Warsaw"], "model": "test-model", "effort": "medium", "enabled": true, "allowRemoteConnectors": true]
    let ok = try post(["operation": "create", "createRequest": created])
    await model.processScheduleControl(directory: inbox, originals: originals)
    let job = try #require(model.jobLedger.jobs.first)
    #expect(try reply(ok).status == "completed" && model.jobLedger.jobs.count == 1 && model.jobLedger.runs.isEmpty)
    #expect(job.enabled && job.nextRun != nil && job.projectID == project.id && job.source == nil && job.roleID == nil)
    #expect(job.allowsRemoteConnectors)
    #expect(try await store.load().jobs == model.jobLedger.jobs)
    // Fields the owner decides are rejected before any write; so is a one-time schedule and a foreign project.
    var leaked = created; leaked["roleID"] = "operator"
    var once = created; once["schedule"] = ["rule": "", "timeZone": "UTC", "once": Date().addingTimeInterval(3600).timeIntervalSinceReferenceDate]
    var foreign = created; foreign["projectID"] = UUID().uuidString
    var withSchedule: [String: Any] = ["operation": "create", "createRequest": created]
    withSchedule["schedule"] = ["rule": "FREQ=DAILY;BYHOUR=8;BYMINUTE=0", "timeZone": "UTC"]
    var withExpected: [String: Any] = ["operation": "create", "createRequest": created]
    withExpected["expected"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(job))
    var listWithCreate: [String: Any] = ["operation": "list"]; listWithCreate["createRequest"] = created
    for object in [["operation": "create", "createRequest": leaked], ["operation": "create", "createRequest": once],
                   ["operation": "create", "createRequest": foreign], withSchedule, withExpected, listWithCreate] {
        let id = try post(object)
        await model.processScheduleControl(directory: inbox, originals: originals)
        #expect(try reply(id).status == "rejected")
    }
    #expect(model.jobLedger.jobs.count == 1)
    await model.stopScheduler()
}

@Test func scheduleControlChangesModelPairWithoutChangingScope() throws {
    var job = ManagedJob(); job.name = "Coordinator"; job.prompt = "existing"; job.projectID = UUID()
    job.model = "gpt-6-sol"; job.effort = "high"
    var request = try controlRequest(job: job)
    request.model = "gpt-6-astra"; request.effort = "medium"
    let updated = try ScheduleControl.updated(request, originalPaused: false)
    var expected = job; expected.model = "gpt-6-astra"; expected.effort = "medium"
    #expect(updated == expected)
    request.model = nil
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    request.model = "gpt-6-astra"; request.effort = nil
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    request.effort = "unknown"
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    request.effort = "medium"; request.model = " "
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
}

@Test @MainActor func scheduleControlModelPairTransportAndReadOnlyRejection() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var job = ManagedJob(); job.name = "Coordinator"; job.prompt = "existing"; job.projectID = UUID()
    for operation in ["update", "list", "catalog"] {
        var request = try controlRequest(job: operation == "update" ? job : nil)
        request.operation = operation; request.model = "gpt-6-astra"; request.effort = "medium"
        let path = root.appendingPathComponent(request.id.uuidString + ".request.json")
        try JSONEncoder().encode(request).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        var called = false
        try await ScheduleControl.drain(directory: root) { incoming in
            called = true
            return [try ScheduleControl.updated(incoming, originalPaused: false)]
        }
        let reply = try JSONDecoder().decode(ScheduleControlReply.self, from: Data(contentsOf: root.appendingPathComponent(request.id.uuidString + ".response.json")))
        #expect(called == (operation == "update"))
        #expect(reply.status == (operation == "update" ? "completed" : "rejected"))
        if operation == "update" { #expect(reply.jobs?.first?.model == "gpt-6-astra") }
    }
}

@Test func scheduleControlSetsExternalPolicyOnlyForClaudeTasks() throws {
    var job = ManagedJob(); job.name = "Claude"; job.prompt = "run"; job.projectID = UUID()
    job.engine = .claude; job.model = "claude-opus-5-5"; job.effort = "low"
    var request = try controlRequest(job: job); request.acceptExternalPolicy = true; request.model = "claude-opus-5-5"; request.effort = "medium"
    let accepted = try ScheduleControl.updated(request, originalPaused: false)
    #expect(accepted.acceptsExternalPolicy == true && accepted.effort == "medium" && accepted.engine == .claude)
    #expect(accepted.projectID == job.projectID && accepted.route == job.route && accepted.enabled == job.enabled)
    request = try controlRequest(job: accepted); request.acceptExternalPolicy = false
    #expect(try ScheduleControl.updated(request, originalPaused: false).acceptsExternalPolicy == false)
    var codex = job; codex.engine = .codex
    request = try controlRequest(job: codex); request.acceptExternalPolicy = true
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
}

@Test func scheduleControlEditsConfirmedEnabledTaskWithoutSourceDefinition() throws {
    var job = ManagedJob(); job.name = "Imported"; job.prompt = "run"; job.projectID = UUID(); job.source = "codex:gone"
    job.engine = .claude; job.enabled = true; job.sourceDisabled = true
    var request = try controlRequest(job: job); request.acceptExternalPolicy = true
    #expect(try ScheduleControl.updated(request, originalPaused: false).acceptsExternalPolicy == true)
    request = try controlRequest(job: job); request.enabled = true
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    var unconfirmed = job; unconfirmed.sourceDisabled = false
    request = try controlRequest(job: unconfirmed); request.prompt = "new"
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
}

@Test func scheduleControlSwitchesEngineWithModelPairAndPerEngineConsent() throws {
    var job = ManagedJob(); job.name = "Digest"; job.prompt = "run"; job.projectID = UUID()
    job.model = "gpt-6-sol"; job.effort = "high"; job.route = RequestRoute(rawValue: "optimizer"); job.roleID = "editor"
    job.precondition = JobPrecondition(command: "test -f inbox")
    job.browserSessionImport = try ChromeSessionImportPolicy(profile: "Default", site: "linkedin.com")
    var request = try controlRequest(job: job)
    request.engine = .claude; request.model = "claude-opus-5-5"; request.effort = "medium"; request.acceptExternalPolicy = true
    let claude = try ScheduleControl.updated(request, originalPaused: false)
    var expected = job; expected.engine = .claude; expected.model = "claude-opus-5-5"; expected.effort = "medium"
    expected.route = .direct; expected.acceptsExternalPolicy = true
    #expect(claude == expected)
    // Consent is per engine: a switch back clears it, and a switch to Codex cannot record it.
    request = try controlRequest(job: claude); request.engine = .codex; request.model = "gpt-6-sol"; request.effort = "high"
    let codex = try ScheduleControl.updated(request, originalPaused: false)
    #expect(codex.engine == .codex && codex.acceptsExternalPolicy == nil && codex.browserSessionImport == job.browserSessionImport)
    request.acceptExternalPolicy = true
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    request = try controlRequest(job: codex); request.engine = .claude
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    request.engine = JobEngine(rawValue: "third"); request.model = "gemini-4"; request.effort = "medium"
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    // The ACP agents are known engines (user request 2026-12-09): the switch keeps the session import, needs the model
    // pair and never records the Claude consent.
    request = try controlRequest(job: claude); request.engine = .antigravity; request.model = "gemini-4-neon"; request.effort = "medium"
    let antigravity = try ScheduleControl.updated(request, originalPaused: false)
    #expect(antigravity.engine == .antigravity && antigravity.model == "gemini-4-neon" && antigravity.effort == "medium")
    #expect(antigravity.acceptsExternalPolicy == nil && antigravity.route == .direct && antigravity.browserSessionImport == job.browserSessionImport)
    request.acceptExternalPolicy = true
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    request = try controlRequest(job: codex); request.engine = .gemini; request.model = "gemini-3-pro"; request.effort = "medium"
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    // The same engine keeps consent and route; only the model pair changes.
    request = try controlRequest(job: claude); request.engine = .claude; request.model = "claude-sonnet-5"; request.effort = "low"
    var same = claude; same.model = "claude-sonnet-5"; same.effort = "low"
    #expect(try ScheduleControl.updated(request, originalPaused: false) == same)
    request.operation = "browser-import"; request.clearBrowserSessionImport = true
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
}

@Test @MainActor func scheduleControlRejectsEngineOutsideUpdate() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var job = ManagedJob(); job.name = "Digest"; job.prompt = "run"; job.projectID = UUID()
    let expected = try JSONSerialization.jsonObject(with: JSONEncoder().encode(job))
    let created: [String: Any] = ["name": "Digest", "prompt": "run", "engine": "codex", "projectID": UUID().uuidString,
                                  "schedule": ["rule": "FREQ=HOURLY;INTERVAL=2", "timeZone": "UTC"], "model": "m", "effort": "medium"]
    for (operation, extra) in [("update", ["expected": expected, "model": "m", "effort": "medium"]), ("list", [:]), ("catalog", [:]),
                               ("create", ["createRequest": created]),
                               ("browser-import", ["expected": expected, "clearBrowserSessionImport": true])] as [(String, [String: Any])] {
        let id = UUID()
        var object: [String: Any] = ["version": 1, "id": id.uuidString, "expires": Date().addingTimeInterval(60).timeIntervalSinceReferenceDate,
                                     "operation": operation, "engine": "claude"]
        object.merge(extra) { $1 }
        let file = root.appendingPathComponent(id.uuidString + ".request.json")
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        var called = false
        try await ScheduleControl.drain(directory: root) { incoming in
            called = true
            return [try ScheduleControl.updated(incoming, originalPaused: false)]
        }
        let reply = try JSONDecoder().decode(ScheduleControlReply.self, from: Data(contentsOf: root.appendingPathComponent(id.uuidString + ".response.json")))
        #expect(called == (operation == "update"), "\(operation)")
        #expect(reply.status == (operation == "update" ? "completed" : "rejected"), "\(operation)")
        if operation == "update" { #expect(reply.jobs?.first?.engine == .claude) }
    }
}

@Test @MainActor func scheduleControlChangesConnectorOptInOnlyOnUpdate() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    var job = ManagedJob(); job.name = "Digest"; job.prompt = "run"; job.projectID = UUID()
    for operation in ["update", "list", "catalog", "browser-import"] {
        var request = try controlRequest(job: ["update", "browser-import"].contains(operation) ? job : nil)
        request.operation = operation; request.allowRemoteConnectors = true
        if operation == "browser-import" { request.clearBrowserSessionImport = true }
        let path = root.appendingPathComponent(request.id.uuidString + ".request.json")
        try JSONEncoder().encode(request).write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
        try await ScheduleControl.drain(directory: root) { [try ScheduleControl.updated($0, originalPaused: false)] }
        let reply = try JSONDecoder().decode(ScheduleControlReply.self, from: Data(contentsOf: root.appendingPathComponent(request.id.uuidString + ".response.json")))
        #expect(reply.status == (operation == "update" ? "completed" : "rejected"), "\(operation)")
        if operation == "update" { #expect(reply.jobs?.first?.allowsRemoteConnectors == true) }
    }
    job.allowRemoteConnectors = true
    var request = try controlRequest(job: job); request.prompt = "new"
    #expect(try ScheduleControl.updated(request, originalPaused: false).allowsRemoteConnectors)
    request.allowRemoteConnectors = false
    #expect(try ScheduleControl.updated(request, originalPaused: false).allowRemoteConnectors == nil)
}

@Test func scheduleControlRenamesJobOnlyOnValidUpdate() throws {
    var job = ManagedJob(); job.name = "Old Name"; job.prompt = "run"; job.projectID = UUID()
    var request = try controlRequest(job: job)
    request.name = "  New Routine Name  "
    let updated = try ScheduleControl.updated(request, originalPaused: false)
    #expect(updated.name == "New Routine Name" && updated.prompt == "run")

    for bad in ["", "   ", "Line\nBreak", String(repeating: "a", count: 121)] {
        request.name = bad
        #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
    }
    request.name = "Valid"
    request.operation = "browser-import"
    request.clearBrowserSessionImport = true
    #expect(throws: (any Error).self) { try ScheduleControl.updated(request, originalPaused: false) }
}

@Test @MainActor func scheduleControlWatcherDrainsImmediatelyOnRequestWrite() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let inbox = root.appendingPathComponent("control")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = JobStore(file: root.appendingPathComponent("jobs.json"))
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: store)
    let project = Project(path: root.path); model.state.projects = [project]; model.schedulerReady = true
    model.startScheduleControlWatcher(directory: inbox)
    defer { model.scheduleControlWatcher?.cancel(); model.scheduleControlWatcher = nil }

    let request = try controlRequest()
    let pending = inbox.appendingPathComponent(request.id.uuidString + ".request.json")
    let response = inbox.appendingPathComponent(request.id.uuidString + ".response.json")
    try JSONEncoder().encode(request).write(to: pending)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: pending.path)

    for _ in 0..<40 {
        if FileManager.default.fileExists(atPath: response.path) { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    let reply = try JSONDecoder().decode(ScheduleControlReply.self, from: Data(contentsOf: response))
    #expect(reply.status == "completed")
    await model.stopScheduler()
}

@Test @MainActor func scheduleControlIgnoresRemovedProjects() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), inbox = root.appendingPathComponent("control")
    try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("state.sqlite")), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let live = Project(path: inbox.path), removed = Project(path: root.path)
    model.state.projects = [live, removed]; model.schedulerReady = true
    var job = ManagedJob(); job.name = "Test"; job.prompt = "old"; job.projectID = removed.id
    #expect(await model.saveJob(job))
    let saved = try #require(model.jobLedger.jobs.first)
    let gone = model.state.removeProject(removed.id)
    #expect(gone)
    func reply(_ object: [String: Any]) async throws -> ScheduleControlReply {
        let id = UUID()
        let request = object.merging(["version": 1, "id": id.uuidString, "expires": Date().addingTimeInterval(60).timeIntervalSinceReferenceDate]) { $1 }
        let file = inbox.appendingPathComponent(id.uuidString + ".request.json")
        try JSONSerialization.data(withJSONObject: request).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        await model.processScheduleControl(directory: inbox, originals: root)
        return try JSONDecoder().decode(ScheduleControlReply.self, from: Data(contentsOf: inbox.appendingPathComponent(id.uuidString + ".response.json")))
    }
    func create(in project: Project) -> [String: Any] {
        ["operation": "create", "createRequest": ["name": "Digest", "prompt": "Read.", "engine": "codex", "projectID": project.id.uuidString, "model": "m", "effort": "medium",
                                                   "schedule": ["rule": "FREQ=HOURLY;INTERVAL=2", "timeZone": "Europe/Warsaw"], "enabled": false] as [String: Any]]
    }
    #expect(try await reply(["operation": "catalog"]).catalog?.projects.map(\.id) == [live.id])
    #expect(try await reply(create(in: removed)).status == "rejected")
    let expected = try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved))
    #expect(try await reply(["operation": "update", "expected": expected, "prompt": "new"]).status == "rejected")
    #expect(model.jobLedger.jobs == [saved])
    #expect(try await reply(create(in: live)).status == "completed")
    await model.stopScheduler()
}
