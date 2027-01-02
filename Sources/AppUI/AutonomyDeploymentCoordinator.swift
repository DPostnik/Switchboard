import AgentContract
import AppCore
import Foundation

/// The one way from a verified change to a new running build of this app, for the runs of `AutonomyBacklogExecutor`: build, wait
/// for a quiet moment, restart, observation, publication. The batches of the release pool (`BatchReleaseCoordinator`) share it. Who holds
/// it follows from the stored states of the runs and of the batch, so it survives
/// a restart; only the build itself is marked in memory, because a build does not.
@MainActor final class AutonomyDeploymentCoordinator {
    enum Owner: Hashable { case incident(UUID), backlog(UUID), backlogTrain(trainID: String, runIDs: [UUID]), batchPool(batchID: String, entryIDs: [UUID]) }

    /// Why a change that needs no restart is not published yet: its push would move the base of a build that is already under way.
    struct FastLaneDeferral: Equatable, Sendable {
        let reasonCode: String
        /// The stored state of the holder, or `building`.
        let laneState: String
        /// When the present step of the holder ends at the latest.
        let deadline: Date
    }
    static let fastLaneDeferredCode = "staged_train_holds_lane"

    // Tests shorten these.
    /// The least time between two restarts for backlog work.
    var backlogCooldown: TimeInterval {
        get { backlogCooldownOverride ?? model.state.resolvedAutonomyDeploymentTiming.backlogCooldown }
        set { backlogCooldownOverride = newValue }
    }
    private var backlogCooldownOverride: TimeInterval?
    /// How long new autonomous work waits for the restart of a staged build.
    var backlogDrain: TimeInterval = 45 * 60, incidentDrain: TimeInterval = 30 * 60
    lazy var watchdogStatus: () -> AutonomyWatchdogStatus = { [unowned model] in model.autonomyWatchdogStatus() }

    /// A runner of its own for each step: the observation and a stop go on while the shared one checks another change.
    lazy var slot: @MainActor (AutonomySlotStep, _ batchID: String, _ baseSHA: String, Project) async -> AutonomySlotResult = { [unowned model] step, batchID, baseSHA, project in
        let id = project.id
        return await AutonomyVerificationRunner(model: model) { [weak model] in model?.project(id) }.slot(step, batchID: batchID, baseSHA: baseSHA)
    }

    lazy var worksAfterStart: () async -> Bool = { [unowned model] in await model.worksAfterStart() }

    private unowned let model: WorkspaceModel
    private(set) var turns: [TurnEvidence] = []
    /// Providers that already failed before the restart with this nonce.
    private var failingBefore: [String: Set<AgentConnectionID>] = [:]
    private var building: Owner?
    init(model: WorkspaceModel) { self.model = model }

    private var engine: AutonomySelfHealingEngine { model.autonomyEngine }
    private var executor: AutonomyBacklogExecutor { model.autonomyBacklogExecutor }
    private var pool: BatchReleaseCoordinator { model.batchReleases }
    /// The runs that go through the lane by themselves; the entry of the release pool answers for any other one.
    private var laneRuns: [AutonomyBacklogRun] { executor.runs.filter { $0.poolEntryID == nil } }

    // MARK: - Lane

    var holder: Owner? {
        if let building { return building }
        let runs = laneRuns.filter(\.state.holdsDeploymentLane)
        guard let run = runs.first else { return pool.laneOwner }
        guard let train = run.trainID else { return Self.owner(of: run) }
        return .backlogTrain(trainID: train, runIDs: runs.filter { $0.trainID == train }.map(\.runID))
    }
    static func owner(of run: AutonomyBacklogRun) -> Owner { run.source.incidentID.map(Owner.incident) ?? .backlog(run.runID) }

    /// A repair of a serious incident is ready or under way, so backlog work leaves the lane to it.
    var isSeriousRepairPending: Bool {
        // The run decides, not the mirror: whatever ends it or waits for the user frees the backlog at once.
        if executor.runs.contains(where: executor.isRepairUnderWay) { return true }
        guard let project = engine.project else { return false }
        return model.autonomyIntake.incidents.contains { incident in
            incident.state == .detected && Self.isSerious(incident) && engine.goesToExecutor(incident) && executor.repairRun(incident.id) == nil
                && (incident.projectID == nil || incident.projectID == project.id) && !engine.isRecursive(incident)
        }
    }

    /// What the incident of a repair shows while its run is in this state; nil when another run takes its place. Every state is named, so
    /// a new one cannot leave an incident under repair forever.
    nonisolated static func incidentState(for run: AutonomyBacklogRun) -> AutonomyIncidentState? {
        switch run.state {
        case .queued, .queuedConflict, .queuedQuotaWait, .queuedCapacityWait: .detected
        case .preparing, .running: .fixing
        case .queuedForVerify, .verifying: .verifying
        case .queuedForEvaluation, .evaluating: .evaluating
        case .branchReady: run.deliveryMode == .fullCycle && !run.awaitsYellowApproval ? .evaluating : .quarantined
        // The incident stays open for the user until the handed over work is done.
        case .branchReadyUnverified, .quarantined, .cancelled, .handedOffToUser: .quarantined
        case .awaitingWindow: .awaitingWindow
        case .installing: .installing
        case .restartIssued: .restartIssued
        case .postRestartSoak: .postRestartSoak
        case .publishing: .publishing
        case .installedUnpublished: .installedUnpublished
        case .published, .publishedClosePending, .mergedByUser: .resolved
        case .dismissed: .ignored
        case .superseded: nil
        }
    }
    func mirrorIncidentState(for run: AutonomyBacklogRun, reason: String? = nil) {
        guard let id = run.source.incidentID, let state = Self.incidentState(for: run),
              model.autonomyIntake.incidents.first(where: { $0.id == id })?.state != state else { return }
        model.autonomyIntake.mirrorIncidentState(id, to: state, reason: reason)
    }
    nonisolated static func isSerious(_ incident: AutonomyIncident) -> Bool { incident.severity == .p0 || incident.severity == .p1 }

    /// Takes the lane for a build. The owner keeps it through the stored state that follows.
    func claimBuild(_ owner: Owner) -> Bool {
        guard holder == nil || holder == owner else { return false }
        switch owner {
        case .incident(let id): if executor.repairRun(id)?.source.isSeriousIncident == false, isSeriousRepairPending { return false }
        case .backlog, .backlogTrain, .batchPool: if isSeriousRepairPending { return false }
        }
        building = owner
        return true
    }
    func releaseBuild(_ owner: Owner) { if building == owner { building = nil } }

    /// Lets a change without a restart pass a build of another project or branch. It keeps new builds away while the lane is free.
    func claimFastLane(_ run: AutonomyBacklogRun) -> Bool {
        guard run.source.isSeriousIncident || !isSeriousRepairPending,
              fastLaneDeferral(projectID: run.projectID, branch: run.baseBranch, excludingRunID: run.runID) == nil else { return false }
        if building == nil { building = Self.owner(of: run) }
        return true
    }
    /// What holds the lane on this branch; nil when a change without a restart may be published now.
    func fastLaneDeferral(projectID: UUID, branch: String, excludingRunID: UUID? = nil, now: Date = Date()) -> FastLaneDeferral? {
        func deferral(_ laneState: String, _ deadline: Date) -> FastLaneDeferral { .init(reasonCode: Self.fastLaneDeferredCode, laneState: laneState, deadline: deadline) }
        let step = now.addingTimeInterval(AutonomyDeployment.recoveryLimit)
        if let run = laneRuns.first(where: { $0.runID != excludingRunID && $0.state.holdsDeploymentLane && $0.projectID == projectID && $0.baseBranch == branch }) {
            let deadline = switch run.state {
            case .awaitingWindow: (run.awaitingWindowSince ?? now).addingTimeInterval(drain(of: run))
            case .postRestartSoak: (run.soakStartedAt ?? now).addingTimeInterval(run.source.isIncident ? AutonomyFixRun.soak : executor.soak)
            default: step
            }
            return deferral(run.state.rawValue, deadline)
        }
        let isPoolBranch = projectID == executor.hostProject && branch == "main"
        if isPoolBranch, pool.laneOwner != nil, let phase = pool.release?.phase { return deferral(phase.rawValue, pool.laneDeadline(now: now)) }
        let holdsBuild = switch building {
        case nil: false
        case .incident(let id): projectID == executor.hostProject && branch == "main" && (excludingRunID == nil || executor.repairRun(id)?.runID != excludingRunID)
        case .backlog(let id): id != excludingRunID && executor.run(id).map { $0.projectID == projectID && $0.baseBranch == branch } == true
        case .batchPool: isPoolBranch
        case .backlogTrain(_, let ids): ids.contains { id in executor.run(id).map { $0.projectID == projectID && $0.baseBranch == branch } == true }
        }
        return holdsBuild ? deferral("building", now.addingTimeInterval(TimeInterval(model.hostResources.buildTimeoutSeconds))) : nil
    }

    /// When the next restart for backlog work may follow the last one; nil when it may now. Restarts that never began do not count.
    func backlogCooldownEnd(now: Date = Date()) async -> Date? {
        guard let deployments = try? await model.autonomyIntake.ledger.deployments(limit: 100) else { return now.addingTimeInterval(backlogCooldown) }
        guard let last = deployments.first(where: { $0.isBacklogDeployment && $0.state != .aborted }) else { return nil }
        let end = last.issued.addingTimeInterval(backlogCooldown)
        return end > now ? end : nil
    }

    /// A train restarts the app once into its build, and once back to the previous one. Restarts that never began do not count, and a
    /// ledger that cannot be read allows none.
    func mayRestart(trainBatch batchID: String, rollsBack: Bool) async -> Bool {
        guard let deployments = try? await model.autonomyIntake.ledger.deployments(limit: 100) else { return false }
        return !deployments.contains { $0.batchID == batchID && $0.isRollbackDeployment == rollsBack && $0.state != .aborted }
    }

    /// The autonomous builds that were confirmed so recently that new trouble may come from any of them. Ways back do not count.
    func attributionWindowDeploymentNonces(including currentBootNonce: String? = nil, now: Date = Date()) async -> [String] {
        let start = now.addingTimeInterval(-AutonomyFixRun.attribution), deployments = (try? await model.autonomyIntake.ledger.deployments(limit: 100)) ?? []
        var nonces: [String] = []
        for deployment in deployments where deployment.state == .healthy && deployment.isForwardDeployment && deployment.updated > start
            && !nonces.contains(deployment.bootNonce) { nonces.append(deployment.bootNonce) }
        if let currentBootNonce, !nonces.contains(currentBootNonce) { nonces.insert(currentBootNonce, at: 0) }
        return nonces
    }

    // MARK: - Drain

    private func drain(of run: AutonomyBacklogRun) -> TimeInterval { run.source.isIncident ? incidentDrain : backlogDrain }
    /// Until when new autonomous work waits; nil while no staged build waits for its restart.
    var drainDeadline: Date? {
        guard let run = laneRuns.first(where: { $0.state == .awaitingWindow }), executor.wantsFullCycle(run.projectID) else { return pool.drainDeadline }
        return run.awaitingWindowSince?.addingTimeInterval(drain(of: run))
    }
    /// Work that runs goes on to its end; nothing new starts.
    var isDrainingForAutonomousRestart: Bool { drainDeadline.map { $0 > Date() } ?? false }

    // MARK: - Results of a restart

    // A nonce belongs either to runs or to a batch of the pool; whoever does not know it does nothing.
    func deploymentHealthy(_ bootNonce: String) async { await executor.deploymentHealthy(bootNonce); await pool.deploymentHealthy(bootNonce) }
    /// The build did not start, or the watchdog brought the previous one back.
    func restartTakenBack(_ bootNonce: String) async {
        let stored = (try? await model.autonomyIntake.ledger.deployment(bootNonce)) ?? nil
        await executor.restartTakenBack(bootNonce)
        // A restart that was given up before the swap says nothing about the build.
        await pool.restartTakenBack(bootNonce, isBuildAtFault: stored != nil && stored?.state != .aborted)
    }
    func restartNeverBegan(_ bootNonce: String) async { await executor.restartNeverBegan(bootNonce); await pool.restartTakenBack(bootNonce, isBuildAtFault: false) }
    func retryInstallation(_ bootNonce: String) async -> Bool { if await executor.retryInstallation(bootNonce) { true } else { await pool.retryInstallation(bootNonce) } }
    /// A pending autonomous restart was withdrawn, or a manual one took its place.
    func restartWithdrawn(_ restart: AutonomousRestart) { executor.restartWithdrawn(restart); Task { [pool] in await pool.restartWithdrawn(restart) } }

    // MARK: - Observation

    /// How one turn went, without any text of it.
    struct TurnEvidence: Equatable, Sendable {
        enum Result: Sendable { case succeeded, failed, stalled }
        let chatID: String, projectID: UUID?, connection: AgentConnectionID?
        /// Nil when this start of the app did not see it begin.
        let startedAt: Date?
        let date: Date, result: Result
        let isProviderDegraded: Bool
    }
    /// The build that the evidence counts for.
    struct Observed: Sendable {
        let healthyAt: Date, failingBefore: Set<AgentConnectionID>
        /// The project this app is built from.
        let host: UUID?
        /// The incident that the build repairs; it counts also when it only comes back.
        var repairing: UUID?
        /// The share of failed turns counts only at the end: one early failure says little.
        var isSoakOver = false
    }

    func noteTurn(_ chatID: String, _ result: TurnEvidence.Result, isProviderDegraded: Bool = false, now: Date = Date()) {
        let chat = model.chat(chatID), connection = chat?.nativeSession?.connection
        let isExhausted = model.agentState(connection).limits?.buckets.contains { $0.windows.contains { ($0.remainingPercent ?? 1) <= 0 } } ?? false
        turns.removeAll { now.timeIntervalSince($0.date) > AutonomyFixRun.attribution }
        turns.append(.init(chatID: chatID, projectID: chat?.projectID, connection: connection, startedAt: model.turnStallClock.turns[chatID]?.startedAt, date: now, result: result,
                           isProviderDegraded: isProviderDegraded || isExhausted))
    }
    /// Remembers which providers failed in the hour before the restart: the last turn that each of them ended then.
    func noteProviders(before bootNonce: String, healthyAt: Date) async {
        let issued = min((try? await model.autonomyIntake.ledger.deployment(bootNonce))?.issued ?? healthyAt, healthyAt)
        var last: [AgentConnectionID: Chat] = [:]
        for chat in model.state.chats where chat.updated < issued && issued.timeIntervalSince(chat.updated) <= 3600 {
            guard chat.lastTurnOutcome == .completed || chat.lastTurnOutcome == .failed, let connection = chat.nativeSession?.connection,
                  last[connection].map({ $0.updated < chat.updated }) != false else { continue }
            last[connection] = chat
        }
        failingBefore = [bootNonce: Set(last.filter { $0.value.lastTurnOutcome == .failed || $0.value.lastTurnFailed == true }.keys)]
    }
    func observed(_ bootNonce: String, healthyAt: Date, host: UUID?, repairing: UUID? = nil, isSoakOver: Bool = false) -> Observed {
        .init(healthyAt: healthyAt, failingBefore: failingBefore[bootNonce] ?? [], host: host, repairing: repairing, isSoakOver: isSoakOver)
    }
    func blamedIncident(_ observed: Observed) -> String? { Self.blamedIncident(model.autonomyIntake.incidents, turns: turns, observed) }

    /// The words in the details of the trouble since `date`; the code limits it to one incident.
    nonisolated static func words(of incidents: [AutonomyIncident], since date: Date, code: String? = nil) -> Set<String> {
        let text = incidents.filter { $0.firstSeen >= date && (code == nil || $0.code == code) }.compactMap(\.detail).joined(separator: "\n")
        return Set(text.split { !$0.isLetter && !$0.isNumber && $0 != "_" }.map(String.init))
    }
    /// Whether the trouble names a source file of a change.
    nonisolated static func names(_ words: Set<String>, anyOf files: [String]) -> Bool {
        files.contains { $0.hasPrefix("Sources/") && $0.hasSuffix(".swift") && words.contains((($0 as NSString).lastPathComponent as NSString).deletingPathExtension) }
    }

    /// Turns that began under this build and that no trouble of their provider explains.
    nonisolated static func relevant(_ turns: [TurnEvidence], _ observed: Observed) -> [TurnEvidence] {
        let new = turns.filter { turn in
            turn.startedAt.map { $0 >= observed.healthyAt } == true && turn.date <= observed.healthyAt.addingTimeInterval(AutonomyFixRun.attribution)
        }
        let working = Set(new.filter { $0.result == .succeeded }.compactMap(\.connection))
        return new.filter { turn in
            turn.result == .succeeded || !turn.isProviderDegraded && turn.connection.map { observed.failingBefore.contains($0) && !working.contains($0) } != true
        }
    }
    /// The code of what counts against the build; nil when nothing does.
    nonisolated static func blamedIncident(_ incidents: [AutonomyIncident], turns: [TurnEvidence], _ observed: Observed) -> String? {
        let end = observed.healthyAt.addingTimeInterval(AutonomyFixRun.attribution)
        func isNew(_ date: Date) -> Bool { date > observed.healthyAt && date <= end }
        if let back = incidents.first(where: { $0.id == observed.repairing && isNew($0.lastSeen) }) { return back.code }
        let new = incidents.filter { isNew($0.firstSeen) }
        if let hard = new.first(where: { $0.severity == .p0 || $0.kind == .unexpectedRestart || $0.kind == .diagnosticError }) { return hard.code }

        // An incident keeps only its latest chat, so the turns tell more about stalls than it does.
        let turns = relevant(turns, observed)
        let serious = new.filter { $0.severity == .p1 && $0.kind != .turnStalled && $0.kind != .turnFailed }.map { (code: $0.code, projectID: $0.projectID, chatID: $0.chatID) }
            + turns.filter { $0.result == .stalled }.map { (code: "turn_stalled", projectID: $0.projectID, chatID: $0.chatID) }
        if let own = serious.first(where: { $0.projectID == nil || $0.projectID == observed.host }) { return own.code }
        if Set(serious.compactMap(\.chatID)).count >= 2 { return serious[0].code }

        let ended = turns.filter { $0.result != .stalled }
        return observed.isSoakOver && !ended.isEmpty && ended.allSatisfy { $0.result == .failed } ? "turns_failed" : nil
    }
    /// At the end of an observation without a single turn, the app itself must show that it works.
    func worksWithoutTurns(_ observed: Observed) async -> Bool {
        guard !Self.relevant(turns, observed).contains(where: { $0.result != .stalled }) else { return true }
        let works = await worksAfterStart()
        AppLog.lifecycle.notice("soak_zero_turns: the app \(works ? "works" : "does not work", privacy: .public)")
        return works
    }

    // MARK: - Publication and return

    /// Whether the push of this batch arrived; `known` is false when the remote cannot tell.
    func publishedCommit(_ batchID: String, repository: String, remoteMain: (String) async -> RemoteMainResult) async -> (known: Bool, commit: String?) {
        let attempt = AutonomyVerificationRunner.attemptedCommit(batchID, repository: repository)
        let entry = VerificationQueueIO.readStatus(projectPath: repository).status?.tasks.first { $0.batch_id == batchID }
        if entry?.status == "published" || attempt?.confirmed == true, let commit = entry?.commit ?? attempt?.commit { return (true, commit) }
        guard let attempt else { return (true, nil) }
        guard case .commit(let tip) = await remoteMain(repository) else { return (false, nil) }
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
