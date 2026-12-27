import AppCore
import Foundation

/// The one way from a verified change to a new running build of this app, shared by `AutonomySelfHealingEngine` and
/// `AutonomyBacklogExecutor`: build, wait for a quiet moment, restart, observation, publication. Who holds it follows from the
/// stored states of both, so it survives a restart; only the build itself is marked in memory, because a build does not.
@MainActor final class AutonomyDeploymentCoordinator {
    enum Owner: Hashable { case incident(UUID), backlog(UUID) }

    // Tests shorten these.
    /// The least time between two restarts for backlog work.
    var backlogCooldown: TimeInterval = 30 * 60
    /// How long new autonomous work waits for the restart of a staged build.
    var backlogDrain: TimeInterval = 45 * 60, incidentDrain: TimeInterval = 30 * 60
    lazy var watchdogStatus: () -> AutonomyWatchdogStatus = { [unowned model] in model.autonomyWatchdogStatus() }

    private unowned let model: WorkspaceModel
    private var building: Owner?
    init(model: WorkspaceModel) { self.model = model }

    private var engine: AutonomySelfHealingEngine { model.autonomyEngine }
    private var executor: AutonomyBacklogExecutor { model.autonomyBacklogExecutor }

    // MARK: - Lane

    var holder: Owner? {
        if let building { return building }
        let lane: Set<AutonomyIncidentState> = [.awaitingWindow, .installing, .restartIssued, .postRestartSoak, .publishing]
        if let incident = model.autonomyIntake.incidents.first(where: { lane.contains($0.state) }) { return .incident(incident.id) }
        return executor.runs.first { $0.state.holdsDeploymentLane }.map { .backlog($0.runID) }
    }
    /// A repair of a serious incident is ready or under way, so backlog work leaves the lane to it.
    var isSeriousRepairPending: Bool {
        engine.project != nil && model.autonomyIntake.incidents.contains { incident in
            Self.isSerious(incident) && (incident.state == .detected ? incident.diagnosis != nil : [.fixing, .verifying, .evaluating].contains(incident.state))
        }
    }
    nonisolated static func isSerious(_ incident: AutonomyIncident) -> Bool { incident.severity == .p0 || incident.severity == .p1 }

    /// Takes the lane for a build. The owner keeps it through the stored state that follows.
    func claimBuild(_ owner: Owner) -> Bool {
        guard holder == nil || holder == owner else { return false }
        if case .backlog = owner, isSeriousRepairPending { return false }
        building = owner
        return true
    }
    func releaseBuild(_ owner: Owner) { if building == owner { building = nil } }

    /// When the next restart for backlog work may follow the last one; nil when it may now. Restarts that never began do not count.
    func backlogCooldownEnd(now: Date = Date()) async -> Date? {
        guard let deployments = try? await model.autonomyIntake.ledger.deployments(limit: 100) else { return now.addingTimeInterval(backlogCooldown) }
        guard let last = deployments.first(where: { $0.backlogItemKey != nil && $0.state != .aborted }) else { return nil }
        let end = last.issued.addingTimeInterval(backlogCooldown)
        return end > now ? end : nil
    }

    // MARK: - Drain

    /// Until when new autonomous work waits; nil while no staged build waits for its restart.
    var drainDeadline: Date? {
        if let incident = model.autonomyIntake.incidents.first(where: { $0.state == .awaitingWindow }) {
            guard engine.project?.resolvedAutonomyMode == .fullCycle else { return nil }
            return engine.run(incident.id)?.awaitingWindowSince?.addingTimeInterval(incidentDrain)
        }
        guard let run = executor.runs.first(where: { $0.state == .awaitingWindow }), executor.wantsFullCycle(run.projectID) else { return nil }
        return run.awaitingWindowSince?.addingTimeInterval(backlogDrain)
    }
    /// Work that runs goes on to its end; nothing new starts.
    var isDrainingForAutonomousRestart: Bool { drainDeadline.map { $0 > Date() } ?? false }

    // MARK: - Results of a restart

    func deploymentHealthy(_ bootNonce: String) async {
        await engine.deploymentHealthy(bootNonce)
        await executor.deploymentHealthy(bootNonce)
    }
    /// A pending autonomous restart was withdrawn, or a manual one took its place.
    func restartWithdrawn(_ restart: AutonomousRestart) {
        engine.restartWithdrawn(restart)
        executor.restartWithdrawn(restart)
    }

    // MARK: - Publication and return

    /// Whether the push of this batch arrived; `known` is false when the remote cannot tell.
    func publishedCommit(_ batchID: String, repository: String, remoteMain: (String) async -> String?) async -> (known: Bool, commit: String?) {
        let attempt = AutonomyVerificationRunner.attemptedCommit(batchID, repository: repository)
        let entry = VerificationQueueIO.readStatus(projectPath: repository).status?.tasks.first { $0.batch_id == batchID }
        if entry?.status == "published" || attempt?.confirmed == true, let commit = entry?.commit ?? attempt?.commit { return (true, commit) }
        guard let attempt else { return (true, nil) }
        guard let tip = await remoteMain(repository) else { return (false, nil) }
        if tip == attempt.commit { return (true, tip) }
        // Other commits may lie on top of it; that needs the remote's commit here.
        switch await model.worktrees.isAncestor(attempt.commit, of: tip, in: repository) {
        case true?: return (true, attempt.commit)
        case false?: return (true, nil)
        case nil: return (false, nil)
        }
    }

    /// Stages the build that the watchdog kept from before the restart `bootNonce`; nil when it is gone.
    func stagePreviousBuild(before bootNonce: String) async -> (bootNonce: String, bundleSHA256: String)? {
        let watchdog = model.autonomyWatchdog.watchdog, new = UUID().uuidString, staged = watchdog.pendingBundle(new)
        let previous = model.hostBundle.bundle.deletingLastPathComponent().appendingPathComponent(".replaced/\(AppIdentity.executableName)-\(bootNonce).app", isDirectory: true)
        guard FileManager.default.fileExists(atPath: previous.path) else { return nil }
        do {
            let hash = try await Task.detached {
                try FileManager.default.createDirectory(at: staged.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try FileManager.default.copyItem(at: previous, to: staged)
                return try AutonomyWatchdog.bundleSHA256(at: staged)
            }.value
            return (new, hash)
        } catch { watchdog.discard(new); return nil }
    }
}
