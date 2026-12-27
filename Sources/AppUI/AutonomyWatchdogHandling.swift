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
    /// How long the app must work before the watchdog may keep the build. The script waits 45 s in all.
    var stability: Duration = .seconds(10)
    var readSignature: @Sendable (URL) async throws -> AutonomyWatchdog.CodeSignature = { try await AutonomyWatchdog.codeSignature(of: $0) }
    var launcher: @Sendable ([String]) throws -> Void = { try AutonomyWatchdog.launchctl($0) }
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

    /// Only for the user's click in Settings: the stored hash decides which script may run.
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
            bundleSHA256: restart.bundleSHA256, issued: Date(), backlogItemKey: restart.backlogItemKey))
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
        autonomyWatchdog.watchdog.discard(restart.bootNonce)
        await reportRolledBack(batchID: restart.batchID, incidentID: restart.incidentID, backlogItemKey: restart.backlogItemKey, reason: reason)
        _ = await autonomyIntake.commit { ledger in
            if let id = restart.incidentID { try await ledger.transition(id, to: .quarantined, reason: reason) }
            try await ledger.finishDeployment(restart.bootNonce, .aborted)
        }
        await autonomyBacklogExecutor.restartTakenBack(restart.bootNonce)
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
        await autonomyBacklogExecutor.restartTakenBack(report.bootNonce)
        watchdog.removeReport()
    }

    /// Restarts whose end no report describes, then the files that nothing needs any more.
    func settleOldDeployments(now: Date = Date()) async {
        let watchdog = autonomyWatchdog.watchdog, current = autonomyWatchdog.boot?.nonce
        guard let deployments = await autonomyIntake.commit({ try await $0.deployments(limit: 1000) }) else { return }
        for deployment in deployments where deployment.state == .restartIssued && deployment.bootNonce != current {
            let nonce = deployment.bootNonce
            switch watchdog.phase(nonce) {
            case "healthy": _ = await autonomyIntake.commit { try await $0.finishDeployment(nonce, .healthy) }
            case "clean_quit": _ = await autonomyIntake.commit { try await $0.finishDeployment(nonce, .cleanQuit) }
            // The app ended before it handed over. A script file without a journal may mean that the watchdog is just starting.
            case nil where !FileManager.default.fileExists(atPath: watchdog.runScript(nonce).path) || now.timeIntervalSince(deployment.issued) > 600:
                await abandonAutonomousRestart(.init(bootNonce: nonce, incidentID: deployment.incidentID, batchID: deployment.batchID,
                                                     treeSHA: deployment.treeSHA, bundleSHA256: deployment.bundleSHA256, backlogItemKey: deployment.backlogItemKey),
                                                reason: "watchdog_not_started")
            default: break
            }
        }
        guard let open = await autonomyIntake.commit({ try await $0.deployments(limit: 1000).filter { $0.state == .restartIssued }.map(\.bootNonce) }) else { return }
        let folders = watchdogBundleFolders
        await Task.detached(priority: .utility) { watchdog.sweep(replaced: folders.replaced, quarantined: folders.quarantined, keeping: Set(open)) }.value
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
    private func worksAfterStart() async -> Bool {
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
        await recordAutonomyDecision(tool: "autonomy_protected_paths", target: violations.map(\.path).joined(separator: " "), decision: .denied, outcome: nil,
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
