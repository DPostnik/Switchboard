import Foundation
import Testing
@testable import AppCore

private func date(_ value: Date) -> String { value.ISO8601Format() }

private func routine(prompt: String = "Search") -> ManagedJob {
    var job = ManagedJob(); job.name = "Morning search"; job.prompt = prompt; job.projectID = UUID(); job.enabled = true
    return job
}

private func command(_ control: RemoteControl, chat: String) throws -> RemoteCommand {
    RemoteCommand(owner: "o", device: "d", project: UUID().uuidString, chat: chat, kind: RemoteCommand.controlKind,
                  text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
}

@Test func aBusyScheduleLockIsToldApartFromAStorageError() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("jobs.json"), owner = JobStore(file: file), second = JobStore(file: file)
    _ = try await owner.load()
    let error = await #expect(throws: JobStoreLockBusy.self) { _ = try await second.load() }
    #expect(RemoteSchedulerState.ErrorKind(try #require(error)) == .lockBusy)
    #expect(RemoteSchedulerState.ErrorKind(CocoaError(.fileReadCorruptFile)) == .storage)
    await owner.release()
    _ = try await second.load()
    await second.release()

    #expect(RemoteSchedulerState(ready: true, errorKind: .storage, error: "old") == RemoteSchedulerState(ready: true))
    #expect(RemoteSchedulerState(ready: false).errorKind == "starting")
    #expect(RemoteSchedulerState(ready: false, errorKind: .lockBusy, error: "Busy").errorKind == "lock_busy")
}

@Test func aRoutineSummaryCarriesItsScheduleAndQuotaWait() {
    var job = routine(); job.nextRun = Date(timeIntervalSince1970: 3000)
    let next = Date(timeIntervalSince1970: 2000)
    var run = JobRun(jobID: job.id, engine: job.engine, name: job.name, started: Date(timeIntervalSince1970: 1000), status: .waitingForQuota)
    run.quotaWait = JobQuotaWait(resetAt: nil, nextCheckAt: next, model: "", accountID: nil, suspendedTurnID: nil, job: job)
    let waiting = RemoteRoutine(job: job, run: run, blocker: "quota", quotaChecking: true, formatDate: date)
    #expect(waiting.next == date(Date(timeIntervalSince1970: 3000)) && waiting.scheduleRule == job.schedule.rule && waiting.scheduleOnce == nil)
    #expect(waiting.runID == run.id.uuidString.lowercased() && waiting.status == "waitingForQuota")
    #expect(waiting.quotaResetAt == nil && waiting.quotaNextCheckAt == date(next) && waiting.quotaChecking == true)

    run.status = .completed
    job.enabled = false
    let done = RemoteRoutine(job: job, run: run, quotaChecking: true, formatDate: date)
    #expect(done.next == nil && done.quotaNextCheckAt == nil && done.quotaChecking == nil)
    job.schedule = JobSchedule(rule: "", once: nil)
    #expect(RemoteRoutine(job: job, run: nil, formatDate: date).manual == true)
}

@Test func routineDetailFitsOneLivePacketAndSaysWhatItCut() throws {
    // Quotes double in JSON, and Cyrillic letters take two bytes.
    let job = routine(prompt: String(repeating: "\"ж\" ", count: 20_000))
    let runs = (0..<80).map { index -> RemoteRoutineDetail.RunEntry in
        var run = JobRun(jobID: job.id, engine: job.engine, name: job.name, started: Date(timeIntervalSince1970: Double(1000 - index)), status: .completed)
        run.output = String(repeating: "\"ж\"\n", count: 5000)
        return .init(run: run, formatDate: date)
    }
    #expect(runs[0].outputTruncated == true && (runs[0].output?.utf8.count ?? 0) <= RemoteRoutineDetail.outputBytes)
    let detail = RemoteRoutineDetail(project: "p", job: job, role: nil, roleAudit: false, runs: runs, totalRuns: 80, hasMoreRuns: false)
    #expect(detail.runs.count == RemoteRoutineDetail.runLimit && detail.hasMoreRuns == true && detail.promptTruncated == true)
    #expect((detail.prompt?.utf8.count ?? .max) <= RemoteRoutineDetail.promptBytes)

    let json = detail.encodedJSON()
    #expect(json.utf8.count <= 48_000)
    let sent = try JSONDecoder().decode(RemoteRoutineDetail.self, from: Data(json.utf8))
    #expect(sent.job == detail.job && sent.totalRuns == 80 && sent.hasMoreRuns == true && sent.promptTruncated == true)
    #expect(sent.runs.first?.id == runs[0].id && sent.runs.first?.outputTruncated == true && sent.prompt?.isEmpty == false)

    let short = RemoteRoutineDetail(project: "p", job: routine(), role: nil, roleAudit: false, runs: Array(runs.prefix(1)), totalRuns: 1, hasMoreRuns: false)
    #expect(try JSONDecoder().decode(RemoteRoutineDetail.self, from: Data(short.encodedJSON().utf8)) == short)
    #expect(short.promptTruncated == nil && short.hasMoreRuns == nil)
}

@Test func routineDetailHidesSecretsAndJoinsSkippedChecks() throws {
    var job = routine(prompt: "Use API_KEY=abcdef123456 now")
    job.precondition = JobPrecondition(command: "check --token=abcdef123456")
    let runs = (0..<3).map { JobRun(jobID: job.id, engine: job.engine, name: job.name, started: Date(timeIntervalSince1970: Double(1000 - $0)), status: .skipped) }
    let entry = try #require(RemoteRoutineDetail.RunEntry(skipped: runs, formatDate: date))
    #expect(entry.id == runs[0].id.uuidString.lowercased() && entry.skippedCount == 3 && entry.skippedSince == date(runs[2].started))
    let detail = RemoteRoutineDetail(project: "p", job: job, role: nil, roleAudit: false, runs: [entry], totalRuns: 3, hasMoreRuns: false)
    #expect(!detail.encodedJSON().contains("abcdef123456") && detail.hasPrecondition == true)
}

@Test func routineCommandsNeedTheirOwnChatColumn() throws {
    let job = UUID().uuidString.lowercased(), run = UUID().uuidString.lowercased()
    let valid: [(RemoteControl, String)] = [
        (RemoteControl(action: "toggle_job", job: job, enabled: false), "job-toggle:" + job),
        (RemoteControl(action: "stop_job_run", job: job, request: run), "job-stop:" + run),
        (RemoteControl(action: "check_job_quota", job: job, request: run), "job-quota:" + run),
        (RemoteControl(action: "delete_job", job: job), "job-delete:" + job),
    ]
    for (control, chat) in valid {
        try command(control, chat: chat).validate()
        #expect(throws: RemoteFailure.self) { try command(control, chat: "job:" + job).validate() }
        var broken = control; broken.job = "nope"
        #expect(throws: RemoteFailure.self) { try command(broken, chat: chat).validate() }
    }
    #expect(throws: RemoteFailure.self) { try command(RemoteControl(action: "toggle_job", job: job), chat: "job-toggle:" + job).validate() }
    #expect(throws: RemoteFailure.self) { try command(RemoteControl(action: "stop_job_run", job: job), chat: "job-stop:" + run).validate() }
}
