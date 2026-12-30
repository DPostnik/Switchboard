import Foundation
import Darwin
import AppCore

@MainActor extension WorkspaceModel {
    func startScheduler() async {
        guard schedulerTask == nil, !schedulerStopping else { return }
        do {
            jobLedger = try await jobStore.load(); schedulerReady = true
            if let resources = Bundle.main.resourceURL {
                let source = resources.appendingPathComponent("Skills/schedule-control")
                let destination = Locations.root.appendingPathComponent("workflows/schedule-control")
                let copied = await Task.detached(priority: .utility) { () -> Bool in
                    guard FileManager.default.fileExists(atPath: source.path),
                          !FileManager.default.fileExists(atPath: destination.path) else { return false }
                    do {
                        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                        try FileManager.default.copyItem(at: source, to: destination)
                        return true
                    } catch { return false }
                }.value
                if copied {
                    for id in agentIDs where agentState(id).connected && agentState(id).descriptor?.capabilities.contains(.workflowRegistration) == true {
                        try? await client(id)?.registerWorkflows(at: summarySkillsDirectory)
                    }
                }
            }
        }
        catch { failScheduler(error); return }
        await reconcileQuotaAttention()
        startScheduleControlWatcher()
        schedulerTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.watchScheduler()
                await self?.tickJobs()
                if let self { await self.refreshChatDirectory(); self.refreshChatSearchIndex() }
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
            }
        }
    }
    /// Watchdog for unattended work (roles plan, Phase 3b). It never replays anything: an overdue run is stopped and
    /// recorded as uncertain, and a scheduler that stopped after a storage error retries taking the schedules.
    func watchScheduler(now: Date = Date()) async {
        guard !schedulerStopping else { return }
        if !schedulerReady {
            guard now >= schedulerRecoveryAfter else { return }
            schedulerRecoveryAfter = now.addingTimeInterval(300)
            do {
                jobLedger = try await jobStore.load(); schedulerReady = true
                AppLog.lifecycle.notice("Scheduler recovered after an error")
            } catch {
                jobsStore.failScheduler(error)
                AppLog.lifecycle.error("Scheduler recovery failed: \(error.localizedDescription, privacy: .public)")
            }
            return
        }
        await stopOverdueRuns(now: now)
    }
    func stopOverdueRuns(now: Date = Date()) async {
        for run in jobLedger.runs where run.isOverdue(now: now) {
            AppLog.lifecycle.error("Scheduled run \(run.id.uuidString, privacy: .public) passed its deadline; stopping it")
            // Record first, so the later cancellation outcome cannot replace the reason; finishing drops the executor.
            let executor = jobExecutors[run.id], task = jobTasks[run.id]
            await finishJob(run.id, status: .uncertain, output: L10n.text(
                "Запуск шёл дольше 3 часов, и сторож остановил его. Повтора не было; проверь результат в чате запуска.",
                "The run took longer than 3 hours and the watchdog stopped it. Nothing was retried; check the result in the run's chat."))
            task?.cancel()
            await executor?.stop()
        }
    }
    func tickJobs(now: Date = Date(), controlDirectory: URL = Locations.root.appendingPathComponent("schedule-control")) async {
        guard schedulerReady, !schedulerStopping else { return }
        await processScheduleControl(directory: controlDirectory)
        guard schedulerReady, !schedulerStopping else { return }
        await reconcileQuotaAttention()
        await checkScheduledQuotaWaits(now: now)
        for job in jobLedger.jobs where job.enabled && job.nextRun.map({ $0 <= now }) == true {
            // Offline Codex work remains due; no network call has been made and no run is claimed.
            guard AgentIntegrationFactory.scheduledReadiness[job.engine]?(self) == true else { continue }
            await launchJob(job.id, manual: false, now: now)
        }
    }
    func saveJob(_ job: ManagedJob) async -> Bool {
        await ensureSchedulerReady()
        do { jobLedger = try await jobStore.save(job); await reconcileQuotaAttention(); return true }
        catch { self.error = error.localizedDescription; return false }
    }
    func deleteJob(_ id: UUID) async {
        await ensureSchedulerReady()
        do { jobLedger = try await jobStore.remove(id); await reconcileQuotaAttention() } catch { self.error = error.localizedDescription }
    }
    func toggleJob(_ job: ManagedJob) async {
        var updated = job; updated.enabled.toggle(); _ = await saveJob(updated)
    }
    func launchJob(_ id: UUID, manual: Bool = true, now: Date = Date()) async {
        await ensureSchedulerReady()
        guard reserveJobLaunch(id) else { return }
        await launchReservedJob(id, manual: manual, now: now)
    }
    /// Marks the job as launching; only one caller gets `true`, and it must call `launchReservedJob`. A caller that launches
    /// in a new task reserves before it: otherwise a second request passes the same checks and starts the job again after a short run.
    func reserveJobLaunch(_ id: UUID) -> Bool {
        schedulerReady && !schedulerStopping && scheduledQuota.launching.insert(id).inserted
    }
    func launchReservedJob(_ id: UUID, manual: Bool = true, now: Date = Date()) async {
        defer { scheduledQuota.launching.remove(id) }
        guard schedulerReady, !schedulerStopping, let job = jobLedger.jobs.first(where: { $0.id == id }) else { return }
        if manual {
            recordUIAction(elementID: UIElementID.jobRunNow, action: .click, category: .job,
                           projectID: job.projectID, targetID: id.uuidString.lowercased())
        }
        do {
            if jobLedger.runs.contains(where: { $0.jobID == id && $0.status.blocksDuplicate }) {
                _ = try await jobStore.claim(id, manual: manual, now: now)
                jobLedger = try await jobStore.load()
                return
            }
            if let check = job.precondition, !check.isEmpty {
                guard let (claimedJob, run) = try await jobStore.claim(id, manual: manual, now: now) else { return }
                jobLedger = try await jobStore.load()
                await executeClaimedJob(claimedJob, run: run)
                return
            }
            let snapshot = await scheduledQuotaAdmission(job)
            guard schedulerReady, !schedulerStopping, jobLedger.jobs.first(where: { $0.id == id }) == job else { return }
            let decision = scheduledQuotaDecision(job, snapshot: snapshot, now: Date())
            guard decision == .allowed else {
                let reset: Date?
                if case .wait(let value) = decision { reset = value } else { reset = nil }
                if let (_, run) = try await jobStore.deferForQuota(id, manual: manual, resetAt: reset,
                    nextCheckAt: quotaNextCheck(reset: reset, now: now), model: job.model, accountID: snapshot.accountID, now: now) {
                    jobLedger = try await jobStore.updateQuotaWait(run.id, resetAt: reset,
                        nextCheckAt: quotaNextCheck(reset: reset, now: now), output: quotaWaitingText(reset: reset), countCheck: false)
                } else { jobLedger = try await jobStore.load() }
                await reconcileQuotaAttention()
                return
            }
            guard let (claimedJob, run) = try await jobStore.claim(id, manual: manual, now: now, accountID: snapshot.accountID) else { return }
            jobLedger = try await jobStore.load()
            await executeClaimedJob(claimedJob, run: run)
        } catch { failScheduler(error) }
    }
    func executeClaimedJob(_ savedJob: ManagedJob, run: JobRun) async {
        var resolvedJob = savedJob
        resolvedJob.model = modelCatalog(connection(for: savedJob.engine))?.resolveModel(savedJob.model) ?? savedJob.model
        let job = resolvedJob
        guard let project = state.projects.first(where: { $0.id == job.projectID }),
              FileManager.default.fileExists(atPath: project.path) else {
            await finishJob(run.id, status: .failed, output: L10n.text("Проект недоступен. Проверь папку задания.", "Project unavailable. Check the task folder.")); return
        }
        guard let makeExecutor = jobExecutorFactories[job.engine] else {
            await finishJob(run.id, status: .blocked, output: L10n.text("Исполнитель недоступен", "The agent is unavailable")); return
        }
        guard !schedulerStopping else { await finishJob(run.id, status: .interrupted); return }
        let permissions = job.executionProfile(project: project, catalog: roleCatalog, sharedRoots: sharedRoots)
        do {
            jobLedger = try await jobStore.bindExecution(run.id, model: job.model,
                permissions: permissions)
        } catch { failScheduler(error); return }
        jobTasks[run.id] = Task { [weak self] in
            guard let self else { return }
            defer {
                jobTasks.removeValue(forKey: run.id)
                if jobLedger.runs.first(where: { $0.id == run.id })?.status.active != true {
                    jobExecutors.removeValue(forKey: run.id)
                }
            }
            do {
                var runJob = job
                var preconditionOutput = run.quotaWait?.preconditionOutput
                if let check = job.precondition, !check.isEmpty {
                    if preconditionOutput == nil {
                        let outcome = await check.evaluate(in: project.path, label: "precondition-" + run.id.uuidString.lowercased())
                        guard !Task.isCancelled, !schedulerStopping else { await finishJob(run.id, status: .interrupted); return }
                        switch outcome {
                        case .skip: await finishJob(run.id, status: .skipped); return
                        case .broken(let reason): await finishJob(run.id, status: .blocked, output: reason); return
                        case .run(let output): preconditionOutput = output
                        }
                    }
                    if let preconditionOutput { runJob.prompt = JobPrecondition.prompt(job.prompt, output: preconditionOutput) }
                }
                let admission = await scheduledQuotaAdmission(job, expectedAccountID: run.executionAccountID)
                try Task.checkCancellation()
                guard schedulerReady, !schedulerStopping,
                      jobLedger.runs.contains(where: { $0.id == run.id && $0.status == .starting }) else { return }
                if let original = run.executionAccountID, let current = admission.accountID, original != current {
                    await finishJob(run.id, status: .interrupted, output: L10n.text("Аккаунт запуска изменился. Запуск отменён.", "The run's account changed. The run was cancelled.")); return
                }
                let now = Date()
                let decision = scheduledQuotaDecision(job, snapshot: admission, now: now)
                guard decision == .allowed else {
                    let reset: Date?
                    if case .wait(let date) = decision { reset = date } else { reset = run.quotaWait?.resetAt }
                    jobLedger = try await jobStore.deferClaimedForQuota(run.id, job: job, accountID: admission.accountID,
                        resetAt: reset, nextCheckAt: quotaNextCheck(reset: reset, count: run.quotaWait?.checkCount ?? 0, now: now),
                        preconditionOutput: preconditionOutput, output: quotaWaitingText(reset: reset))
                    await reconcileQuotaAttention()
                    return
                }
                if run.executionAccountID == nil {
                    jobLedger = try await jobStore.bindExecution(run.id, model: job.model, permissions: permissions,
                        accountID: admission.accountID)
                }
                try Task.checkCancellation()
                guard let boundRun = jobLedger.runs.first(where: { $0.id == run.id && $0.status == .starting }),
                      admission.accountID == boundRun.executionAccountID, admission.accountID != nil,
                      admission.context == agentState(connection(for: job.engine)).descriptor?.context else {
                    await finishJob(run.id, status: .interrupted, output: L10n.text("Аккаунт запуска больше не подтверждён. Запуск отменён.", "The run's account is no longer confirmed. The run was cancelled.")); return
                }
                // Bind validation and chat delivery to the same prompt, including precondition output.
                let executor = makeExecutor(self, runJob, boundRun, project)
                jobExecutors[run.id] = executor
                let descriptor = try await executor.descriptor().value()
                let request = runJob.executionRequest(runID: run.id, project: project, descriptor: descriptor, sharedRoots: sharedRoots)
                let result = try await executor.execute(request) { [weak self] in
                    guard let self else { throw CancellationError() }
                    // A print run (installed CLI) has no engine session; its chat is a local read-only record.
                    if descriptor.identityMode == .externalCLI {
                        try await self.attachScheduledRecord(boundRun, job: job, prompt: request.prompt, project: project)
                    } else { try await self.attachScheduledRun(run.id) }
                }.value()
                if case .finished(let outcome, let output) = result {
                    await finishJob(run.id, status: JobRunStatus(outcome), output: output)
                }
            } catch {
                let status: JobRunStatus
                if let failure = error as? AgentOperationFailure {
                    status = failure.uncertain ? .uncertain : failure.rejection != nil ? .blocked : .failed
                } else { status = error is CancellationError ? .interrupted : .failed }
                await finishJob(run.id, status: status, output: error.localizedDescription)
            }
        }
    }
    func attachScheduledRun(_ id: UUID) async throws {
        try Task.checkCancellation()
        guard !schedulerStopping else { throw CancellationError() }
        jobLedger = try await jobStore.attach(id)
    }
    /// `turnReported`: the run's chat turn already reported how it ended (`AutonomyIncidentIntake.turnFinished`).
    /// `failure`: why that turn failed.
    func finishJob(_ id: UUID, status: JobRunStatus, output: String = "", turnReported: Bool = false, failure: String? = nil) async {
        let wasActive = jobLedger.runs.first { $0.id == id }?.status.blocksDuplicate == true
        do { jobLedger = try await jobStore.finish(id, status: status, output: output); jobExecutors.removeValue(forKey: id) }
        catch { failScheduler(error) }
        await reconcileQuotaAttention()
        if wasActive {
            await finishScheduledRecord(id, status: status, output: output)
            if let run = jobLedger.runs.first(where: { $0.id == id }) { await recordAttention(run, status: status, output: output) }
            if !turnReported, let run = jobLedger.runs.first(where: { $0.id == id }), let project = jobLedger.jobs.first(where: { $0.id == run.jobID })?.projectID {
                autonomyIntake.jobFinished(projectID: project, status: status, output: output)
            }
            if let run = jobLedger.runs.first(where: { $0.id == id }) { await noteRoutineOutcome(run, status: status, reason: failure ?? output) }
            closeIdleRunBrowser(id)
        }
    }
    static let breakerEpisodeKey = "breaker"
    /// Names the Overview event of a routine's failures.
    static func routineEpisodeKey(_ job: UUID) -> String { "routine:" + job.uuidString }
    /// Tells a failure of a routine in Overview, one event for all failures until its next success. No model is asked and nothing
    /// is run again.
    func noteRoutineOutcome(_ run: JobRun, status: JobRunStatus, reason: String, now: Date = Date()) async {
        let key = Self.routineEpisodeKey(run.jobID)
        if status == .completed {
            if autonomyIntake.unsettledOverviewEvents.contains(where: { $0.episodeKey == key }) { autonomyIntake.resolveOverviewEvent(episodeKey: key) }
            return
        }
        guard status == .failed || status == .blocked, !AutonomyIncidentIntake.isTransient(reason) else { return }
        let project = jobLedger.jobs.first { $0.id == run.jobID }?.projectID
        await autonomyIntake.recordOverviewEvent(.init(
            episodeKey: key, kind: .routineFailed, tone: .warning,
            title: status == .blocked ? L10n.text("Рутина «\(run.name)» заблокирована", "The routine \"\(run.name)\" is blocked")
                : L10n.text("Рутина «\(run.name)» завершилась с ошибкой", "The routine \"\(run.name)\" failed"),
            detail: reason.isEmpty ? L10n.text("Причина указана в чате запуска.", "The reason is in the run's chat.") : reason,
            projectID: project, chatID: run.threadID ?? state.chats.first { $0.scheduledRecord == run.id }?.id, createdAt: now))
        guard Self.isFailureLoop(jobLedger.runs.filter { $0.jobID == run.jobID }, now: now) else { return }
        await openBreakerAfterRoutineFailures(run.name, project: project, now: now)
    }
    /// The latest runs of one routine failed one after another, as often and as fast as the breaker allows for the app's own failures.
    static func isFailureLoop(_ runs: [JobRun], now: Date) -> Bool {
        let ended = runs.compactMap { run in run.finished.map { (run: run, at: $0) } }.sorted { $0.at > $1.at }.prefix(AutonomyCircuitBreaker.threshold)
        return ended.count == AutonomyCircuitBreaker.threshold && ended.allSatisfy {
            ($0.run.status == .failed || $0.run.status == .blocked) && now.timeIntervalSince($0.at) < AutonomyCircuitBreaker.window && !AutonomyIncidentIntake.isTransient($0.run.output)
        }
    }
    private func openBreakerAfterRoutineFailures(_ name: String, project: UUID?, now: Date) async {
        var breaker = state.autonomyCircuitBreaker ?? .init()
        guard !breaker.isOpen else { return }
        breaker.trip(at: now)
        state.autonomyCircuitBreaker = breaker
        persist()
        AppLog.lifecycle.error("Autonomy circuit breaker opened after repeated failures of a routine")
        await recordAutonomyDecision(tool: "autonomy_breaker", target: "routine_failures", decision: .denied, outcome: nil, reason: "autonomyCircuitBreakerTripped",
                                     requestID: nil, projectID: project, chatID: nil)
        await autonomyIntake.recordOverviewEvent(.init(
            episodeKey: Self.breakerEpisodeKey, kind: .breakerOpened, tone: .critical, title: L10n.text("Автономия остановлена", "Autonomy stopped"),
            detail: L10n.text("Рутина «\(name)» несколько раз подряд завершилась с ошибкой. Проверь её и сбрось предохранитель в Настройках.",
                              "The routine \"\(name)\" failed several times in a row. Check it and reset the breaker in Settings."),
            projectID: project, createdAt: now))
    }
    /// A finished run leaves no browser task, but Chrome stayed open when the sign-in preflight launched it
    /// and the agent never opened a tab: no session could close it. Quit it only if every tab is blank.
    func closeIdleRunBrowser(_ id: UUID) {
        guard !schedulerStopping, let thread = jobLedger.runs.first(where: { $0.id == id })?.threadID,
              let session = chat(thread)?.nativeSession,
              let resources = Bundle.main.resourceURL else { return }
        let runtime = resources.appendingPathComponent("BrowserRuntime")
        Task.detached {
            let result = ScheduledBrowserCleanup.close(session: session, runtime: runtime, idleOnly: true)
            AppLog.delivery.info("Idle browser cleanup after scheduled run \(id, privacy: .public): \(String(describing: result), privacy: .public)")
            await MainActor.run { self.browserAssist.checkDue = true }
        }
    }
    func stopJob(_ run: JobRun) async {
        if run.status == .waitingForQuota {
            await finishJob(run.id, status: .interrupted, output: L10n.text("Ожидание лимита отменено.", "Quota wait cancelled."))
            return
        }
        jobTasks[run.id]?.cancel()
        if let executor = jobExecutors[run.id] { await executor.stop() }
        else if let thread = run.threadID { await interruptThread(thread) }
    }

    func stopScheduler() async {
        schedulerStopping = true; schedulerReady = false
        scheduleControlWatcher?.cancel(); scheduleControlWatcher = nil
        schedulerTask?.cancel(); schedulerTask = nil
        for task in jobTasks.values { task.cancel() }
        for executor in Array(jobExecutors.values) { await executor.stop() }
        for task in Array(jobTasks.values) { await task.value }
        for run in jobLedger.runs where run.status.active { await finishJob(run.id, status: .uncertain) }
        await jobStore.release()
    }
}

@MainActor extension WorkspaceModel {
    func startScheduleControlWatcher(directory: URL? = nil) {
        scheduleControlWatcher?.cancel()
        let target = directory ?? scheduleControlDirectory
        scheduleControlWatcher = Self.watchWrites(to: target) { [weak self] in
            guard let self, self.schedulerReady, !self.schedulerStopping else { return }
            Task { @MainActor [weak self] in
                await self?.processScheduleControl(directory: target)
            }
        }
    }
    /// Calls `changed` on the main queue when an entry of the owner-only folder, created if missing, is added or removed.
    static func watchWrites(to folder: URL, _ changed: @escaping @MainActor () -> Void) -> DispatchSourceFileSystemObject? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated(changed) }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    func processScheduleControl(directory: URL = Locations.root.appendingPathComponent("schedule-control"), originals: URL = Locations.automations) async {
        guard !processingScheduleControl else {
            pendingScheduleControlDrain = true
            return
        }
        processingScheduleControl = true
        defer { processingScheduleControl = false }
        repeat {
            pendingScheduleControlDrain = false
            do {
                try await ScheduleControl.drain(directory: directory, catalog: {
                    ScheduleCatalog(projects: self.state.projects.filter { !$0.isRemoved }.map { ScheduleProject(id: $0.id, path: $0.path) })
                }) { request in
                    guard self.schedulerReady, !self.schedulerStopping else { throw ScheduleControl.invalid }
                    if request.operation == "list" || request.operation == "catalog" { return try await self.jobStore.load().jobs }
                    if request.operation == "create" {
                        guard let input = request.createRequest,
                              let project = self.state.projects.first(where: { $0.id == input.projectID && !$0.isRemoved }),
                              FileManager.default.fileExists(atPath: project.path) else { throw ScheduleControl.invalid }
                        let job = try ScheduleControl.created(input, project: ScheduleProject(id: project.id, path: project.path))
                        do { self.jobLedger = try await self.jobStore.insertCreated(job) }
                        catch {
                            if error is ScheduleControlUncertain { self.jobsStore.failScheduler(error) }
                            throw error
                        }
                        return self.jobLedger.jobs
                    }
                    let job = try ScheduleControl.updated(request, originalPaused: false)
                    guard let project = self.state.projects.first(where: { $0.id == job.projectID && !$0.isRemoved }),
                          FileManager.default.fileExists(atPath: project.path) else { throw ScheduleControl.invalid }
                    do { self.jobLedger = try await self.jobStore.save(job, expected: request.expected) }
                    catch {
                        if error is ScheduleControlUncertain { self.jobsStore.failScheduler(error) }
                        throw error
                    }
                    return self.jobLedger.jobs
                }
            } catch { self.error = error.localizedDescription }
        } while pendingScheduleControlDrain && schedulerReady && !schedulerStopping
    }
}
