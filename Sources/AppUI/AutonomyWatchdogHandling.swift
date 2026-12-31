import AgentContract
import AppCore
import Foundation

/// The watchdog of this model's data folder and the start it watches. Tests replace the closures.
@MainActor final class AutonomyWatchdogRuntime {
    let watchdog: AutonomyWatchdog
    let dataFolder: URL
    /// The watched start of this process until it is confirmed or ends with a normal quit.
    var boot = AutonomyWatchdog.Boot()
    var task: Task<Void, Never>?
    /// Stores how the restarts of earlier starts ended. Whoever settles own work after a launch waits for it.
    var settling: Task<Void, Never>?
    /// Goes on with restarts whose watchdog had not ended when this start settled the others.
    var recovery: Task<Void, Never>?
    var recoveryInterval: Duration = .seconds(15)
    /// How long a removed launchd job may take to end.
    var jobExitLimit: Duration = .seconds(3)
    /// How long the app must work before the watchdog may keep the build. The script waits 45 s in all.
    var stability: Duration = .seconds(10)
    var readSignature: @Sendable (URL) async throws -> AutonomyWatchdog.CodeSignature = { try await AutonomyWatchdog.codeSignature(of: $0) }
    var launcher: @Sendable ([String]) throws -> Void = { try AutonomyWatchdog.launchctl($0) }
    /// The script that an installation from the web copies.
    var bundledScript = Bundle.main.resourceURL?.appendingPathComponent(AutonomyWatchdog.scriptName)
    init(dataFolder: URL) {
        self.dataFolder = dataFolder
        watchdog = AutonomyWatchdog(folder: dataFolder.appendingPathComponent("watchdog", isDirectory: true))
    }
}

/// Everything the watchdog needs, checked and saved while the app still runs.
struct AutonomyWatchdogHandOver: Sendable {
    let watchdog: AutonomyWatchdog
    let request: AutonomyWatchdog.Request
    let scriptSHA256: String
    let launcher: @Sendable ([String]) throws -> Void
    /// Works once: the script of this restart is created anew, so a second call fails.
    func launch() throws { try watchdog.launch(request, expectedSHA256: scriptSHA256, launcher: launcher) }
}

enum AutonomyWatchdogStatus: Equatable {
    case notInstalled, current, changed
    func title(language: AppLanguage = L10n.language) -> String {
        switch self {
        case .notInstalled: L10n.text("Не установлен", "Not installed", language: language)
        case .current: L10n.text("Установлен, совпадает с этой сборкой", "Installed, matches this build", language: language)
        case .changed: L10n.text("Устарел или изменён", "Outdated or modified", language: language)
        }
    }
    func installTitle(language: AppLanguage = L10n.language) -> String {
        self == .notInstalled ? L10n.text("Установить Watchdog", "Install Watchdog", language: language)
            : L10n.text("Обновить Watchdog", "Update Watchdog", language: language)
    }
}

extension WorkspaceModel {
    // MARK: - Installation

    func autonomyWatchdogStatus(bundled: String? = AutonomyWatchdog.bundledSHA256()) -> AutonomyWatchdogStatus {
        let installed = state.autonomyWatchdogSHA256
        do {
            try autonomyWatchdog.watchdog.checkedScript(expectedSHA256: installed ?? "")
            return installed == bundled ? .current : .changed
        } catch AutonomyWatchdog.Failure.scriptMissing { return .notInstalled } catch { return .changed }
    }

    /// Only for the user's click in Settings or a confirmed `DirectDangerousAction.installWatchdog`: the stored hash decides which script may run.
    func installAutonomyWatchdog(from bundled: URL? = Bundle.main.resourceURL?.appendingPathComponent(AutonomyWatchdog.scriptName)) {
        do {
            state.autonomyWatchdogSHA256 = try autonomyWatchdog.watchdog.install(from: bundled)
            autonomyWatchdogError = nil
            persist()
            AppLog.lifecycle.notice("Watchdog installed")
        } catch {
            autonomyWatchdogError = error.localizedDescription
            AppLog.lifecycle.error("Watchdog not installed: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - Restart into a self-made build

    /// Everything that can fail while the app may still stay open; the restart is recorded last. After an error the caller
    /// calls `abandonAutonomousRestart`.
    func prepareAutonomousRestart(_ restart: AutonomousRestart) async throws -> AutonomyWatchdogHandOver {
        let runtime = autonomyWatchdog, watchdog = runtime.watchdog, pending = watchdog.pendingBundle(restart.bootNonce)
        guard let script = state.autonomyWatchdogSHA256 else { throw AutonomyWatchdog.Failure.scriptMissing }
        try watchdog.checkedScript(expectedSHA256: script)
        let hash = try await Task.detached { try AutonomyWatchdog.bundleSHA256(at: pending) }.value
        guard hash == restart.bundleSHA256 else { throw AutonomyWatchdog.Failure.bundleChanged }
        let signature = try await runtime.readSignature(pending)
        guard readyForRestart else { throw RestartFailure.busy }
        try await store.save(state)
        await flushPersist()
        await store.flushTranscripts()
        try await watchdog.takeSnapshot(restart.bootNonce, store: store, dataFolder: runtime.dataFolder)
        // Saving suspends; work may have arrived in the meantime.
        guard readyForRestart else { throw RestartFailure.busy }
        try await autonomyIntake.ledger.recordDeployment(AutonomyDeployment(
            bootNonce: restart.bootNonce, incidentID: restart.incidentID, batchID: restart.batchID, treeSHA: restart.treeSHA,
            bundleSHA256: restart.bundleSHA256, issued: Date(), backlogItemKey: restart.backlogItemKey,
            bootSessionID: AutonomyWatchdog.bootSessionID(), issuedUptime: ProcessInfo.processInfo.systemUptime))
        let folders = watchdogBundleFolders
        let request = AutonomyWatchdog.Request(
            bootNonce: restart.bootNonce, bundle: hostBundle.bundle,
            backupBundle: folders.replaced.appendingPathComponent("\(AppIdentity.executableName)-\(restart.bootNonce).app", isDirectory: true),
            quarantineFolder: folders.quarantined, dataFolder: runtime.dataFolder, bundleSHA256: restart.bundleSHA256, signature: signature)
        return AutonomyWatchdogHandOver(watchdog: watchdog, request: request, scriptSHA256: script, launcher: runtime.launcher)
    }

    /// The build never started, which says nothing about its quality: the incident or the backlog run waits for the user and the
    /// circuit breaker stays as it is.
    func abandonAutonomousRestart(_ restart: AutonomousRestart, reason: String = "preflight_or_backup_failed") async {
        AppLog.lifecycle.error("Autonomous restart abandoned: \(reason, privacy: .public)")
        if reason == "watchdog_launch_failed", await autonomyDeployment.retryInstallation(restart.bootNonce) {
            autonomyWatchdog.watchdog.discard(restart.bootNonce)
            _ = await autonomyIntake.commit { try await $0.finishDeployment(restart.bootNonce, .aborted) }
            return
        }
        autonomyWatchdog.watchdog.discard(restart.bootNonce)
        await reportRolledBack(batchID: restart.batchID, incidentID: restart.incidentID, backlogItemKey: restart.backlogItemKey, reason: reason)
        _ = await autonomyIntake.commit { ledger in
            if let id = restart.incidentID { try await ledger.transition(id, to: .quarantined, reason: reason) }
            try await ledger.finishDeployment(restart.bootNonce, .aborted)
        }
        await autonomyDeployment.restartTakenBack(restart.bootNonce)
    }

    private var watchdogBundleFolders: (replaced: URL, quarantined: URL) {
        let folder = hostBundle.bundle.deletingLastPathComponent()
        return (folder.appendingPathComponent(".replaced", isDirectory: true), folder.appendingPathComponent(".quarantined", isDirectory: true))
    }
    /// The project that builds this app, or else the one the backlog item or the incident belongs to.
    private func deployedProject(incidentID: UUID?, backlogItemKey: String?) async -> Project? {
        if let host = verificationObserver.runningBuild.hostProject(in: self) { return host }
        if let backlogItemKey { return (try? await autonomyIntake.ledger.backlogWorkItem(key: backlogItemKey)).flatMap { project($0.projectID) } }
        guard let incidentID, let incident = await autonomyIntake.commit({ try await $0.incident(incidentID) }) else { return nil }
        return incident?.projectID.flatMap { project($0) }
    }
    private func reportRolledBack(batchID: String, incidentID: UUID?, backlogItemKey: String?, reason: String) async {
        guard let project = await deployedProject(incidentID: incidentID, backlogItemKey: backlogItemKey) else { return }
        await verificationObserver.recordRolledBackBatch(projectPath: project.path, batchID: batchID, reason: reason)
    }

    // MARK: - Start under the watchdog

    func markWatchdogStart() {
        guard let boot = autonomyWatchdog.boot else { return }
        do { try autonomyWatchdog.watchdog.markStarted(boot) }
        catch { AppLog.lifecycle.error("Watchdog start not marked: \(error.localizedDescription, privacy: .public)") }
    }
    /// The app ends on purpose before its start was confirmed; without the mark the watchdog would take that for a crash.
    func markWatchdogCleanQuit() {
        guard let boot = autonomyWatchdog.boot else { return }
        autonomyWatchdog.boot = nil
        autonomyWatchdog.task?.cancel()
        do { try autonomyWatchdog.watchdog.markCleanQuit(boot) }
        catch { AppLog.lifecycle.error("Watchdog quit not marked: \(error.localizedDescription, privacy: .public)") }
    }

    /// Called only after the saved state was loaded, so a build that cannot read it is never confirmed.
    func startWatchdogFollowUp() {
        let runtime = autonomyWatchdog
        guard runtime.boot != nil || FileManager.default.fileExists(atPath: runtime.watchdog.folder.path) else {
            Task { [weak self] in await self?.autonomyEngine.start() }
            return
        }
        let settling = Task { [weak self] in
            await self?.ingestWatchdogReport()
            await self?.settleOldDeployments()
        }
        runtime.settling = settling
        runtime.recovery = Task { [weak self] in
            await settling.value
            while let interval = await self?.recoveryDelay() {
                do { try await Task.sleep(for: interval) } catch { return }
                await self?.ingestWatchdogReport()
                await self?.settleOldDeployments(continuing: true)
            }
        }
        runtime.task = Task { [weak self] in
            // After the results of earlier restarts are stored, before this start is confirmed.
            await settling.value
            await self?.autonomyEngine.start()
            await self?.confirmWatchdogStart()
        }
    }

    /// Stores the result of a restart that was taken back. The report goes last: after a crash in between the next start
    /// reads it again, and the state of the deployment tells what is already stored.
    func ingestWatchdogReport(crashReports: URL? = nil) async {
        let watchdog = autonomyWatchdog.watchdog
        guard let report = watchdog.report(), let deployment = await autonomyIntake.commit({ try await $0.deployment(report.bootNonce) }) else { return }
        let reason = report.reason.rawValue, failed = report.reason.isFailedStart
        AppLog.lifecycle.error("The watchdog reports \(reason, privacy: .public) for restart \(report.bootNonce, privacy: .public)")
        if deployment == nil || deployment?.state == .restartIssued {
            let project = await deployedProject(incidentID: deployment?.incidentID, backlogItemKey: deployment?.backlogItemKey)
            var signal: AutonomySignal?
            if failed {
                let crash = await Task.detached { report.ips.flatMap { name in
                    crashReports.map { AutonomyWatchdog.crashReport(named: name, in: $0) } ?? AutonomyWatchdog.crashReport(named: name)
                } }.value
                // Text is kept only for a project that allows autonomy.
                let consenting = project.flatMap { $0.resolvedAutonomyMode == .off ? nil : $0.id }
                signal = AutonomySignal(kind: .diagnosticError, severity: .p0, code: "watchdog." + reason, projectID: consenting,
                                        detail: [reason, crash].compactMap(\.self).joined(separator: "\n"))
                state.autonomyCircuitBreaker = state.autonomyCircuitBreaker ?? .init()
                state.autonomyCircuitBreaker?.trip()
                do { try await store.save(state) } catch { self.error = error.localizedDescription; return }
                await recordAutonomyDecision(tool: "autonomy_watchdog", target: [reason, deployment?.batchID, report.bootNonce].compactMap(\.self).joined(separator: " "),
                                             decision: .used, outcome: .failed, reason: "autonomySelfBrickRolledBack",
                                             requestID: report.bootNonce, projectID: project?.id, chatID: nil)
                await capabilityLedger.flush()
            }
            let stored: Void? = await autonomyIntake.commit { [signal] ledger in
                if let signal { try await ledger.record(signal) }
                if let id = deployment?.incidentID { try await ledger.transition(id, to: .quarantined, reason: "watchdog: " + reason) }
                try await ledger.finishDeployment(report.bootNonce, failed ? .rolledBack : .aborted)
            }
            guard stored != nil else { return }
        }
        if let deployment { await reportRolledBack(batchID: deployment.batchID, incidentID: deployment.incidentID, backlogItemKey: deployment.backlogItemKey, reason: reason) }
        await autonomyDeployment.restartTakenBack(report.bootNonce)
        watchdog.removeReport()
    }

    /// Restarts whose end no report describes, then the files that nothing needs any more. Without `continuing`, whoever starts after
    /// this reads the results from the ledger.
    func settleOldDeployments(now: Date = Date(), bootSessionID: String? = AutonomyWatchdog.bootSessionID(),
                              uptime: TimeInterval = ProcessInfo.processInfo.systemUptime, continuing: Bool = false) async {
        let watchdog = autonomyWatchdog.watchdog
        guard let old = await unsettledDeployments() else { return }
        for deployment in old {
            let isHealthy = await settleOldDeployment(deployment, isOverdue: deployment.isOverdue(now: now, bootSessionID: bootSessionID, uptime: uptime))
            if isHealthy, continuing { await autonomyDeployment.deploymentHealthy(deployment.bootNonce) }
        }
        guard let open = await autonomyIntake.commit({ try await $0.deployments(limit: 1000).filter { $0.state == .restartIssued }.map(\.bootNonce) }) else { return }
        let folders = watchdogBundleFolders
        await Task.detached(priority: .utility) { watchdog.sweep(replaced: folders.replaced, quarantined: folders.quarantined, keeping: Set(open)) }.value
    }
    private func unsettledDeployments() async -> [AutonomyDeployment]? {
        let current = autonomyWatchdog.boot?.nonce
        return await autonomyIntake.commit { try await $0.deployments(limit: 1000).filter { $0.state == .restartIssued && $0.bootNonce != current } }
    }
    /// Nil when nothing is left to settle.
    private func recoveryDelay() async -> Duration? {
        guard !shuttingDown, await unsettledDeployments()?.isEmpty == false else { return nil }
        return autonomyWatchdog.recoveryInterval
    }

    /// True when the build of this restart runs and its watchdog can no longer take it back.
    private func settleOldDeployment(_ deployment: AutonomyDeployment, isOverdue: Bool) async -> Bool {
        let runtime = autonomyWatchdog, watchdog = runtime.watchdog, nonce = deployment.bootNonce, phase = watchdog.phase(nonce)
        func finish(_ state: AutonomyDeploymentState) async -> Bool { await autonomyIntake.commit { try await $0.finishDeployment(nonce, state) } != nil }
        if phase == "healthy" { return await finish(.healthy) }
        if phase == "clean_quit" { return await finish(.cleanQuit) }
        // Its result could not be stored yet.
        guard watchdog.report()?.bootNonce != nonce else { return false }
        // The app ended before it handed over. A script file without a journal may mean that the watchdog is just starting.
        let neverBegan = phase == nil && !FileManager.default.fileExists(atPath: watchdog.runScript(nonce).path)
        let isOver = isOverdue || neverBegan || phase == "aborted" || phase == "rolled_back"
        if !isOver, await isWatchdogJobAlive(nonce) { return false }
        guard let running = await runningBundleSHA256() else { return false }
        if running == deployment.bundleSHA256, phase != "rolled_back" {
            // Until the job is gone it could still take the build back in the middle of the observation.
            guard await stopWatchdogJob(nonce), watchdog.phase(nonce) != "rolling_back", watchdog.phase(nonce) != "rolled_back",
                  await runningBundleSHA256() == deployment.bundleSHA256 else { return false }
            do { try watchdog.finishJournal(nonce, phase: "healthy") } catch { return false }
            watchdog.discardPending(nonce)
            return await finish(.healthy)
        }
        guard isOver, await stopWatchdogJob(nonce) else { return false }
        switch watchdog.phase(nonce) {
        // The last step came while the job was stopped; the next look settles it.
        case "healthy", "clean_quit": return false
        case "swapping", "launching", "rolling_back", "rolled_back": await takeBack(deployment, swapped: true)
        default: await takeBack(deployment, swapped: false)
        }
        return false
    }
    func runningBundleSHA256() async -> String? {
        let bundle = hostBundle.bundle
        return try? await Task.detached { try AutonomyWatchdog.bundleSHA256(at: bundle) }.value
    }
    private func isWatchdogJobAlive(_ nonce: String) async -> Bool {
        let launcher = autonomyWatchdog.launcher
        return await Task.detached { (try? launcher(["list", AutonomyWatchdog.job(nonce)])) != nil }.value
    }
    /// The mark goes first, so a script that `launchctl` does not reach stops by itself before the swap. False while the job still exists.
    func stopWatchdogJob(_ nonce: String) async -> Bool {
        let runtime = autonomyWatchdog, launcher = runtime.launcher
        do { try runtime.watchdog.cancel(nonce) } catch { return false }
        await Task.detached { try? launcher(["remove", AutonomyWatchdog.job(nonce)]) }.value
        let deadline = ContinuousClock.now + runtime.jobExitLimit
        while await isWatchdogJobAlive(nonce) {
            guard ContinuousClock.now < deadline else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }
    /// The build of this restart does not run and its watchdog is gone. Only a build that was already swapped in counts as a failure.
    /// The deployment is finished last, so an interruption repeats all of it.
    private func takeBack(_ deployment: AutonomyDeployment, swapped: Bool) async {
        let nonce = deployment.bootNonce, reason = swapped ? "watchdog_lost_after_swap" : "watchdog_timed_out"
        AppLog.lifecycle.error("Restart \(nonce, privacy: .public) taken back: \(reason, privacy: .public)")
        autonomyWatchdog.watchdog.discardPending(nonce)
        if swapped {
            state.autonomyCircuitBreaker = state.autonomyCircuitBreaker ?? .init()
            state.autonomyCircuitBreaker?.trip()
            do { try await store.save(state) } catch { self.error = error.localizedDescription; return }
            let project = await deployedProject(incidentID: deployment.incidentID, backlogItemKey: deployment.backlogItemKey)
            await recordAutonomyDecision(tool: "autonomy_watchdog", target: [reason, deployment.batchID, nonce].joined(separator: " "), decision: .used, outcome: .failed,
                                         reason: "autonomySelfBrickRolledBack", requestID: nonce, projectID: project?.id, chatID: nil)
        }
        await reportRolledBack(batchID: deployment.batchID, incidentID: deployment.incidentID, backlogItemKey: deployment.backlogItemKey, reason: reason)
        if swapped { await autonomyDeployment.restartTakenBack(nonce) } else { await autonomyDeployment.restartNeverBegan(nonce) }
        do { try autonomyWatchdog.watchdog.finishJournal(nonce, phase: swapped ? "rolled_back" : "aborted") } catch { return }
        _ = await autonomyIntake.commit { ledger in
            if let id = deployment.incidentID { try await ledger.transition(id, to: .quarantined, reason: reason) }
            try await ledger.finishDeployment(nonce, swapped ? .rolledBack : .aborted)
        }
    }

    /// Tells the watchdog to keep this build once the app works and still does after `stability`. Without that the script
    /// ends the attempt by its own time limit.
    func confirmWatchdogStart() async {
        let runtime = autonomyWatchdog
        guard let boot = runtime.boot else { return }
        do {
            while true {
                while await !worksAfterStart() { try await Task.sleep(for: .milliseconds(250)) }
                try await Task.sleep(for: runtime.stability)
                if await worksAfterStart() { break }
            }
            try Task.checkCancellation()
            guard runtime.boot == boot, !shuttingDown else { return }
            try runtime.watchdog.markHealthy(boot)
        } catch is CancellationError { return } catch {
            AppLog.lifecycle.error("Watchdog health not marked: \(error.localizedDescription, privacy: .public)"); return
        }
        runtime.boot = nil
        AppLog.lifecycle.notice("The new build works; the watchdog keeps it")
        _ = await autonomyIntake.commit { try await $0.finishDeployment(boot.nonce, .healthy) }
        await autonomyDeployment.deploymentHealthy(boot.nonce)
    }
    /// The coordinator can open, and one connected agent answers; without an agent to connect at launch the app alone decides.
    func worksAfterStart() async -> Bool {
        guard !storeLoadFailed else { return false }
        _ = await ensureHandoffReady()
        guard !isBootstrapping, state.visibleProjects.isEmpty || coordinator.home != nil else { return false }
        let connected = agentIDs.filter { agentState($0).connected }
        guard !connected.isEmpty else {
            let jobEngines = Set(jobLedger.jobs.filter(\.enabled).map(\.engine))
            return !isLaunchConnecting && !launchAgentIDs(jobEngines: jobEngines, continuations: []).contains { agentState($0).installed }
        }
        for id in connected {
            if let client = client(id), (try? await client.descriptor()) != nil { return true }
        }
        return false
    }

    // MARK: - Capability ledger

    /// An autonomous change stopped because it touches files that only the user may change.
    func recordProtectedPathBlock(_ violations: [AutonomyProtectedPaths.Violation], incidentID: UUID?, projectID: UUID?, chatID: String? = nil) async {
        guard !violations.isEmpty else { return }
        await recordAutonomyDecision(tool: "autonomy_protected_paths", target: violations.map { $0.zone == .yellow ? $0.path + " [yellow]" : $0.path }.joined(separator: " "), decision: .denied, outcome: nil,
                                     reason: "autonomyProtectedPathBlocked", requestID: incidentID?.uuidString, projectID: projectID, chatID: chatID)
    }
    func recordAutonomyDecision(tool: String, target: String, decision: AgentCapabilityRecord.Decision, outcome: AgentCapabilityRecord.Outcome?,
                                        reason: String, requestID: String?, projectID: UUID?, chatID: String?) async {
        let record = AgentCapabilityRecord(tool: tool, capability: .other, target: target, decision: decision, requestID: requestID,
                                           source: "autonomy", stage: decision == .denied ? .requested : .completed, outcome: outcome, reason: reason)
        await capabilityLedger.record(CapabilityDecision(chatID: chatID, runID: nil, projectID: projectID, roleID: AgentRoleID.reader,
                                                         agent: "switchboard", record: record, audit: false))
    }
}
