import AgentContract
import AppCore
import Foundation

/// The one way from a verified change to a new running build of this app, shared by `AutonomySelfHealingEngine` and
/// `AutonomyBacklogExecutor`: build, wait for a quiet moment, restart, observation, publication. Who holds it follows from the
/// stored states of both, so it survives a restart; only the build itself is marked in memory, because a build does not.
@MainActor final class AutonomyDeploymentCoordinator {
    enum Owner: Hashable { case incident(UUID), backlog(UUID), backlogTrain(trainID: String, runIDs: [UUID]) }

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

    // MARK: - Lane

    private static let incidentLane: Set<AutonomyIncidentState> = [.awaitingWindow, .installing, .restartIssued, .postRestartSoak, .publishing]
    var holder: Owner? {
        if let building { return building }
        if let incident = model.autonomyIntake.incidents.first(where: { Self.incidentLane.contains($0.state) }) { return .incident(incident.id) }
        let runs = executor.runs.filter(\.state.holdsDeploymentLane)
        guard let run = runs.first else { return nil }
        guard let train = run.trainID else { return .backlog(run.runID) }
        return .backlogTrain(trainID: train, runIDs: runs.filter { $0.trainID == train }.map(\.runID))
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
        switch owner {
        case .incident: break
        case .backlog, .backlogTrain: if isSeriousRepairPending { return false }
        }
        building = owner
        return true
    }
    func releaseBuild(_ owner: Owner) { if building == owner { building = nil } }

    /// Lets a change without a restart pass a build of another project or branch. It keeps new builds away while the lane is free.
    func claimFastLane(_ run: AutonomyBacklogRun) -> Bool {
        guard !isSeriousRepairPending, fastLaneDeferral(projectID: run.projectID, branch: run.baseBranch, excludingRunID: run.runID) == nil else { return false }
        if building == nil { building = .backlog(run.runID) }
        return true
    }
    /// What holds the lane on this branch; nil when a change without a restart may be published now.
    func fastLaneDeferral(projectID: UUID, branch: String, excludingRunID: UUID? = nil, now: Date = Date()) -> FastLaneDeferral? {
        func deferral(_ laneState: String, _ deadline: Date) -> FastLaneDeferral { .init(reasonCode: Self.fastLaneDeferredCode, laneState: laneState, deadline: deadline) }
        let step = now.addingTimeInterval(AutonomyDeployment.recoveryLimit), holdsIncidentBranch = projectID == executor.hostProject && branch == "main"
        if holdsIncidentBranch, let incident = model.autonomyIntake.incidents.first(where: { Self.incidentLane.contains($0.state) }) {
            let run = engine.run(incident.id)
            let deadline = switch incident.state {
            case .awaitingWindow: (run?.awaitingWindowSince ?? now).addingTimeInterval(incidentDrain)
            case .postRestartSoak: (run?.soakStartedAt ?? now).addingTimeInterval(engine.soak)
            default: step
            }
            return deferral(incident.state.rawValue, deadline)
        }
        if let run = executor.runs.first(where: { $0.runID != excludingRunID && $0.state.holdsDeploymentLane && $0.projectID == projectID && $0.baseBranch == branch }) {
            let deadline = switch run.state {
            case .awaitingWindow: (run.awaitingWindowSince ?? now).addingTimeInterval(backlogDrain)
            case .postRestartSoak: (run.soakStartedAt ?? now).addingTimeInterval(executor.soak)
            default: step
            }
            return deferral(run.state.rawValue, deadline)
        }
        let holdsBuild = switch building {
        case nil: false
        case .incident: holdsIncidentBranch
        case .backlog(let id): id != excludingRunID && executor.run(id).map { $0.projectID == projectID && $0.baseBranch == branch } == true
        case .backlogTrain(_, let ids): ids.contains { id in executor.run(id).map { $0.projectID == projectID && $0.baseBranch == branch } == true }
        }
        return holdsBuild ? deferral("building", now.addingTimeInterval(TimeInterval(model.hostResources.buildTimeoutSeconds))) : nil
    }

    /// When the next restart for backlog work may follow the last one; nil when it may now. Restarts that never began do not count.
    func backlogCooldownEnd(now: Date = Date()) async -> Date? {
        guard let deployments = try? await model.autonomyIntake.ledger.deployments(limit: 100) else { return now.addingTimeInterval(backlogCooldown) }
        guard let last = deployments.first(where: { $0.backlogItemKey != nil && $0.state != .aborted }) else { return nil }
        let end = last.issued.addingTimeInterval(backlogCooldown)
        return end > now ? end : nil
    }

    /// A train restarts the app once into its build, and once back to the previous one. Restarts that never began do not count, and a
    /// ledger that cannot be read allows none.
    func mayRestart(trainBatch batchID: String, rollsBack: Bool) async -> Bool {
        guard let deployments = try? await model.autonomyIntake.ledger.deployments(limit: 100) else { return false }
        // Only the way into a build names the item.
        return !deployments.contains { $0.batchID == batchID && ($0.backlogItemKey == nil) == rollsBack && $0.state != .aborted }
    }

    /// The autonomous builds that were confirmed so recently that new trouble may come from any of them. Ways back do not count.
    func attributionWindowDeploymentNonces(including currentBootNonce: String? = nil, now: Date = Date()) async -> [String] {
        let start = now.addingTimeInterval(-AutonomyFixRun.attribution), deployments = (try? await model.autonomyIntake.ledger.deployments(limit: 100)) ?? []
        var nonces: [String] = []
        for deployment in deployments where deployment.state == .healthy && (deployment.backlogItemKey != nil || deployment.incidentID != nil) && deployment.updated > start
            && !nonces.contains(deployment.bootNonce) { nonces.append(deployment.bootNonce) }
        if let currentBootNonce, !nonces.contains(currentBootNonce) { nonces.insert(currentBootNonce, at: 0) }
        return nonces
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
