import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@MainActor private struct RoutineFixture {
    let root: URL, model: WorkspaceModel, project: Project, other: Project

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        for path in ["project", "other"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil,
                               jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        project = Project(path: root.appendingPathComponent("project").path)
        other = Project(path: root.appendingPathComponent("other").path)
        model.state.projects = [project, other]
        model.schedulerReady = true
    }
    func job(manual: Bool = false) async -> ManagedJob {
        var job = ManagedJob(); job.name = "Routine"; job.prompt = "Do it"; job.projectID = project.id; job.enabled = !manual
        if manual { job.schedule = JobSchedule(rule: "") }
        #expect(await model.saveJob(job))
        return job
    }
    func send(_ control: RemoteControl, _ chat: String, in target: Project? = nil) async throws -> String {
        try await model.executeRemote(RemoteCommand(owner: "o", device: "d", project: (target ?? project).id.uuidString, chat: chat,
                                                    kind: RemoteCommand.controlKind, text: String(decoding: JSONEncoder().encode(control), as: UTF8.self)))
    }
    func run(_ job: ManagedJob) async throws -> String {
        try await model.executeRemote(RemoteCommand.runJob(owner: "o", device: "d", project: project.id.uuidString, job: job.id.uuidString))
    }
    func toggle(_ job: ManagedJob, _ enabled: Bool, in target: Project? = nil) async throws -> String {
        try await send(RemoteControl(action: RemoteControl.toggleJob, job: job.id.uuidString.lowercased(), enabled: enabled),
                       RemoteControl.jobTogglePrefix + job.id.uuidString.lowercased(), in: target)
    }
    func delete(_ job: ManagedJob) async throws -> String {
        try await send(RemoteControl(action: RemoteControl.deleteJob, job: job.id.uuidString.lowercased()),
                       RemoteControl.jobDeletePrefix + job.id.uuidString.lowercased())
    }
    func runAction(_ action: String, _ prefix: String, _ job: ManagedJob, _ run: UUID) async throws -> String {
        try await send(RemoteControl(action: action, job: job.id.uuidString.lowercased(), request: run.uuidString.lowercased()), prefix + run.uuidString.lowercased())
    }
    func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 { if condition() { return true }; try? await Task.sleep(for: .milliseconds(25)) }
        return condition()
    }
}

@Test @MainActor func rapidRemoteRunsStartARoutineOnce() async throws {
    let fixture = try RoutineFixture(), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let job = await fixture.job()
    // Without an Overview module: any shared project can run its routines.
    #expect(try await fixture.run(job) == "submitted")
    await #expect(throws: RemoteFailure.self) { try await fixture.run(job) }
    #expect(await fixture.eventually { !model.jobLedger.runs.isEmpty && model.scheduledQuota.launching.isEmpty })
    #expect(model.jobLedger.runs.count == 1)

    // The reservation itself is exclusive and ends with the launch.
    let second = await fixture.job()
    #expect(model.reserveJobLaunch(second.id) && !model.reserveJobLaunch(second.id))
    await #expect(throws: RemoteFailure.self) { try await fixture.delete(second) }
    await #expect(throws: RemoteFailure.self) { try await fixture.toggle(second, false) }
    await model.launchReservedJob(second.id)
    #expect(model.scheduledQuota.launching.isEmpty && model.jobLedger.runs.filter { $0.jobID == second.id }.count == 1)
}

@Test @MainActor func remoteToggleAndDeleteRefuseABusyRoutine() async throws {
    let fixture = try RoutineFixture(), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let job = await fixture.job(), manual = await fixture.job(manual: true)
    func enabled() -> Bool? { model.jobLedger.jobs.first { $0.id == job.id }?.enabled }
    #expect(try await fixture.toggle(job, false) == "submitted" && enabled() == false)
    #expect(try await fixture.toggle(job, false) == "submitted" && enabled() == false)
    #expect(try await fixture.toggle(job, true) == "submitted" && enabled() == true)
    await #expect(throws: RemoteFailure.self) { try await fixture.toggle(manual, true) }
    await #expect(throws: RemoteFailure.self) { try await fixture.toggle(job, false, in: fixture.other) }

    let (_, run) = try #require(try await model.jobStore.claim(job.id, manual: true))
    model.jobLedger = try await model.jobStore.load()
    await #expect(throws: RemoteFailure.self) { try await fixture.toggle(job, false) }
    await #expect(throws: RemoteFailure.self) { try await fixture.delete(job) }
    #expect(try await fixture.runAction(RemoteControl.stopJobRun, RemoteControl.jobStopPrefix, job, run.id) == "submitted")
    await model.finishJob(run.id, status: .interrupted)
    await #expect(throws: RemoteFailure.self) { try await fixture.runAction(RemoteControl.stopJobRun, RemoteControl.jobStopPrefix, job, run.id) }

    model.schedulerReady = false
    await #expect(throws: RemoteFailure.self) { try await fixture.toggle(job, false) }
    await #expect(throws: RemoteFailure.self) { try await fixture.delete(job) }
    model.schedulerReady = true
    #expect(try await fixture.delete(job) == "submitted")
    #expect(model.jobLedger.jobs.map(\.id) == [manual.id])
}

@Test @MainActor func aRemoteUserChecksAndCancelsAQuotaWait() async throws {
    let fixture = try RoutineFixture(), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let job = await fixture.job()
    let (_, run) = try #require(try await model.jobStore.deferForQuota(job.id, manual: true, resetAt: nil, nextCheckAt: Date().addingTimeInterval(600),
                                                                       model: "", accountID: nil))
    model.jobLedger = try await model.jobStore.load()
    let listed = await model.remoteSnapshot(projects: model.state.remoteProjectIDs).projects.flatMap { $0.routines ?? [] }
    #expect(listed.map(\.blocker) == ["quota"] && listed[0].runID == run.id.uuidString.lowercased() && listed[0].quotaNextCheckAt != nil)

    model.scheduledQuota.checking.insert(run.id)
    await #expect(throws: RemoteFailure.self) { try await fixture.runAction(RemoteControl.checkJobQuota, RemoteControl.jobQuotaPrefix, job, run.id) }
    model.scheduledQuota.checking.remove(run.id)
    #expect(try await fixture.runAction(RemoteControl.checkJobQuota, RemoteControl.jobQuotaPrefix, job, run.id) == "submitted")

    #expect(try await fixture.runAction(RemoteControl.stopJobRun, RemoteControl.jobStopPrefix, job, run.id) == "submitted")
    #expect(model.jobLedger.runs.first?.status == .interrupted)
    await #expect(throws: RemoteFailure.self) { try await fixture.runAction(RemoteControl.checkJobQuota, RemoteControl.jobQuotaPrefix, job, run.id) }
}

@Test @MainActor func theSnapshotAndDetailDescribeRoutinesOfSharedProjects() async throws {
    let fixture = try RoutineFixture(), model = fixture.model
    defer { try? FileManager.default.removeItem(at: fixture.root) }
    let job = await fixture.job(), shared = model.state.remoteProjectIDs
    let ready = await model.remoteSnapshot(projects: shared).projects
    #expect(ready.map { $0.routines?.count } == [1, 0] && ready.map { $0.scheduler?.ready } == [true, nil])
    model.failScheduler(JobStoreLockBusy())
    #expect(!model.schedulerReady && model.error != nil && model.remoteSchedulerState.errorKind == "lock_busy" && model.remoteSchedulerState.error != nil)
    model.schedulerReady = true
    #expect(model.remoteSchedulerState == RemoteSchedulerState(ready: true))

    for _ in 0..<2 {
        let (_, run) = try #require(try await model.jobStore.claim(job.id, manual: true))
        model.jobLedger = try await model.jobStore.finish(run.id, status: .skipped)
    }
    func detail(_ project: Project, _ projects: Set<String>) throws -> RemoteRoutineDetail? {
        let packet = ["project": project.id.uuidString, "job": job.id.uuidString.lowercased()]
        return try MobileRemoteHost.routineDetailAnswer(packet, model: model, projects: projects)?["data"]
            .map { try JSONDecoder().decode(RemoteRoutineDetail.self, from: Data($0.utf8)) }
    }
    let own = try #require(try detail(fixture.project, shared))
    #expect(own.prompt == "Do it" && own.notFound == nil && own.roleTitle != nil && own.engineTitle == "Codex")
    #expect(own.runs.count == 1 && own.runs[0].skippedCount == 2 && own.totalRuns == 2)
    #expect(try detail(fixture.other, shared)?.notFound == true)
    #expect(try detail(fixture.project, []) == nil)
}
