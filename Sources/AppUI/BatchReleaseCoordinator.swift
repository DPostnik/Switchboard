import AppCore
import Foundation
import Observation

/// The step of the release pool for the Mac and the Web. The raw values are part of the web protocol.
enum BatchPoolPhaseCode: String, CaseIterable, Sendable {
    case idle, building
    case waitingForQueue = "waiting_for_queue"
    case integrating
    case stagedAwaitingRestart = "staged_awaiting_restart"
    case soak
    case reverted, failed
}

struct BatchPoolStatusSnapshot: Codable, Equatable, Sendable {
    /// `BatchPoolPhaseCode`.
    var phaseCode: String
    /// Stable code of the latest failure or of the present wait.
    var errorCode: String?
    var readyCount: Int
    /// Names exactly what `flushNow` would release; nil when there is nothing.
    var poolDigest: String?
    var blockingChatTitle: String?
    var canFlush: Bool
    /// Names the failure that `dismissFailure` hides; nil when the phase is no past failure.
    var failureID: String?
    /// Installed changes that one click publishes, and the digest that names them.
    var unpublishedCount: Int? = nil
    var unpublishedConfirmDigest: String? = nil

    static let idle = Self(phaseCode: BatchPoolPhaseCode.idle.rawValue, errorCode: nil, readyCount: 0, poolDigest: nil, blockingChatTitle: nil, canFlush: false)
    /// The Mac and the Web show the pool whenever this is true.
    var isVisible: Bool { readyCount > 0 || (unpublishedCount ?? 0) > 0 || phaseCode != BatchPoolPhaseCode.idle.rawValue }
}

extension BatchPoolEntry {
    /// Names this failure of the entry; nil while the entry did not fail. A later failure of the same entry has another name.
    var failureID: String? {
        switch status {
        case .conflict where awaitsIntegrator: nil
        case .reverted, .failed, .conflict, .needsAttention, .installedUnpublished: "\(entryID.uuidString)@\(Int((updatedAt.timeIntervalSince1970 * 1000).rounded()))"
        case .ready, .waitingForQueue, .building, .stagedAwaitingRestart, .soak, .awaitingManualLive, .shipped, .withdrawn: nil
        }
    }
}

/// The latest status for the views, so a sidebar row does not follow the whole model.
@MainActor @Observable final class BatchPoolStatusStore {
    fileprivate(set) var status = BatchPoolStatusSnapshot.idle
    /// The project whose pool it is.
    fileprivate(set) var projectID: UUID?
}

/// Releases the parked branches of the project that this app is built from: combined tests, one signed build, one restart, observation,
/// and one commit for each entry. It has no way of its own to a new build: `AutonomyDeploymentCoordinator` decides who holds the lane,
/// and a serious repair always goes first. Every step is stored, so the next start of the app goes on with it.
@MainActor final class BatchReleaseCoordinator {
    // Tests shorten these.
    var queueRetry: TimeInterval = 30, remoteRetry: TimeInterval = 300, soakLook: TimeInterval = 15, bootSettleDelay: Duration = .seconds(15)
    var clock: () -> Date = { Date() }
    /// The redacted output of failed checks, for the authors of the branches.
    var failureLogsRoot: URL = AutonomyVerificationRunner.defaultCacheRoot().appendingPathComponent("batch-pool-failures", isDirectory: true)
    static let maximumFailureLogs = 30
    static let queueWaitLimit: TimeInterval = 60 * 60, urgentLook: TimeInterval = 5, publishLimit: TimeInterval = 45 * 60, planWaitLimit: TimeInterval = 60 * 60
    /// How often an entry that lost the release slot tries again by itself.
    static let maximumSlotDisplacedRetries = 2, slotDisplacedExhaustedCode = "slot_displaced_exhausted"

    unowned let model: WorkspaceModel
    /// The batch under way and the entries of its project, as the ledger has them.
    private(set) var release: BatchRelease? { didSet { noteStatus() } }
    private(set) var entries: [BatchPoolEntry] = [] { didSet { noteStatus() } }
    let statusStore = BatchPoolStatusStore()
    private var isStatusNoted = false
    private var schedule: Task<Void, Never>?, passTask: Task<Void, Never>?, soakTask: Task<Void, Never>?, wakeTask: Task<Void, Never>?
    var unpublishedPublishTask: Task<Void, Never>?
    private var needsAnotherPass = false
    private(set) var isStopping = false
    private(set) var isReady = false { didSet { noteStatus() } }
    /// Also while installed changes are published without a build of the app.
    var isBuilding = false { didSet { noteStatus() } }
    /// Hashes of builds by boot nonce, for entries that an older build stored without one.
    private(set) var deploymentBundles: [String: String] = [:]
    private var ownRunner: AutonomyVerificationRunner?
    /// The entries that the user asked to release now and that no staged build has yet.
    private var flushIDs: Set<UUID> = [] { didSet { noteStatus() } }
    private(set) lazy var integrator = BatchIntegrator(model: model)
    private var integration: (entryID: UUID, task: Task<Void, Never>)?
    /// Stored state changes only in a look, so a finished integration waits here for the next one.
    private var integrated: (entry: BatchPoolEntry, outcome: BatchIntegrator.Outcome)?
    /// When the app first wanted to resolve a conflict; the time limit of the integrator counts from here.
    private var integrationSince: [UUID: Date] = [:]
    /// Since when nothing else of the project works, and the entries that waited then. A change of either starts the quiet time again.
    private var projectIdleSince: Date?, lastIdlePoolSignature: String?

    init(model: WorkspaceModel) { self.model = model }
    deinit { schedule?.cancel(); passTask?.cancel(); soakTask?.cancel(); wakeTask?.cancel(); unpublishedPublishTask?.cancel(); integration?.task.cancel() }

    var deployment: AutonomyDeploymentCoordinator { model.autonomyDeployment }
    var executor: AutonomyBacklogExecutor { model.autonomyBacklogExecutor }
    var intake: AutonomyIncidentIntake { model.autonomyIntake }
    private var watchdog: AutonomyWatchdog { model.autonomyWatchdog.watchdog }
    var project: Project? { executor.hostProject.flatMap { model.project($0) }.flatMap { $0.isRemoved ? nil : $0 } }
    private var runner: any AutonomyBacklogVerifying {
        if let replaced = executor.verification { return replaced }
        if let ownRunner { return ownRunner }
        let new = AutonomyVerificationRunner(model: model) { [weak self] in self?.project }
        ownRunner = new
        return new
    }

    // MARK: - Lane

    /// The batch that holds the lane. A staged build gives way to a serious repair but stays, because nothing about it has changed.
    var laneOwner: AutonomyDeploymentCoordinator.Owner? {
        guard let release, release.phase.holdsDeploymentLane, release.phase != .stagedAwaitingRestart || !deployment.isSeriousRepairPending else { return nil }
        return Self.owner(of: release)
    }
    static func owner(of release: BatchRelease) -> AutonomyDeploymentCoordinator.Owner { .batchPool(batchID: release.batchID ?? release.trainID, entryIDs: release.entryIDs) }
    /// When the present step of the lane ends at the latest.
    func laneDeadline(now: Date) -> Date {
        switch release?.phase {
        case .stagedAwaitingRestart: drainDeadline ?? now
        case .soak: (release?.phaseSince ?? now).addingTimeInterval(executor.soak)
        default: now.addingTimeInterval(AutonomyDeployment.recoveryLimit)
        }
    }
    /// Until when new autonomous work waits for the restart. The build stays staged after that.
    var drainDeadline: Date? {
        guard let release, release.phase == .stagedAwaitingRestart, deployment.watchdogStatus() == .current else { return nil }
        return release.phaseSince.addingTimeInterval(deployment.backlogDrain)
    }
    /// Every verified backlog run of the host project enters the release pool so one pipeline owns its build, restart, and publication.
    func takesBacklogRuns(of projectID: UUID) -> Bool {
        isReady && projectID == executor.hostProject
    }

    // MARK: - Schedule

    func start() {
        guard schedule == nil else { return }
        isStopping = false
        schedule = Task { [weak self] in
            guard let delay = self?.bootSettleDelay else { return }
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.model.autonomyWatchdog.settling?.value
            await self?.recover()
            guard !Task.isCancelled else { return }
            self?.isReady = true
            while let interval = self?.queueRetry {
                self?.reconcile()
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            }
        }
    }
    func stop() async {
        isStopping = true
        for task in [schedule, soakTask, wakeTask] { task?.cancel() }
        schedule = nil; isReady = false
        ownRunner?.stop()
        integrator.cancel(isQuitting: true)
        integration?.task.cancel()
        passTask?.cancel()
        await passTask?.value
        unpublishedPublishTask?.cancel()
        await unpublishedPublishTask?.value
    }
    /// Safe to call at any event; one look runs at a time.
    func reconcile() {
        guard isReady, !isStopping, !model.shuttingDown else { return }
        guard passTask == nil else { needsAnotherPass = true; return }
        passTask = Task { [weak self] in
            await self?.pass()
            guard let self else { return }
            self.passTask = nil
            // Also what no stored state shows, such as the chat that holds the restart back.
            self.noteStatus()
            if self.needsAnotherPass, !Task.isCancelled { self.needsAnotherPass = false; self.reconcile() }
        }
    }
    /// Called at every change of the work in the app, so it ends at once while nothing waits for a build.
    func projectActivityChanged() {
        if isReady, !isStopping, !pending.isEmpty || statusStore.status.failureID != nil { noteStatus() }
        guard isReady, !isStopping, !model.shuttingDown, release == nil, flushIDs.isEmpty, !pending.isEmpty, let project else { return }
        let isActive = hasActiveProjectWork(project)
        guard isActive == (projectIdleSince != nil) else { return }
        if isActive { clearIdle() }
        reconcile()
    }
    /// No look is under way.
    var isSettled: Bool { isReady && passTask == nil && unpublishedPublishTask == nil }
    private func lookAgain(at date: Date) {
        wakeTask?.cancel()
        let delay = max(date.timeIntervalSince(clock()), 0.05)
        wakeTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            self?.reconcile()
        }
    }

    // MARK: - Stored state

    func reload() async {
        await intake.settle()
        guard let project else { release = nil; entries = []; return }
        let ledger = intake.ledger
        // A parking resolves events inside the ledger.
        if let waiting = try? await ledger.unresolvedAttentionOverviewEvents(), !Set(intake.openOverviewEvents.map(\.id)).isSubset(of: waiting.map(\.id)) {
            await intake.refresh()
            model.publishCoordinatorState()
        }
        if let stored = try? await ledger.batchPoolEntries(projectID: project.id) {
            for entry in stored where entry.status == .installedUnpublished && entry.bundleSHA256 == nil {
                guard let nonce = entry.bootNonce, deploymentBundles[nonce] == nil, let deployment = (try? await ledger.deployment(nonce)) ?? nil else { continue }
                deploymentBundles[nonce] = deployment.bundleSHA256
            }
            entries = stored
        }
        release = (try? await ledger.batchRelease(projectID: project.id)) ?? nil
    }
    func entry(_ id: UUID) -> BatchPoolEntry? { entries.first { $0.entryID == id } }
    var members: [BatchPoolEntry] { release?.entryIDs.compactMap(entry) ?? [] }

    /// The only way the batch changes. False when it is no longer in the phase that the caller saw, or could not be stored.
    @discardableResult func advance(to phase: BatchReleasePhase, from seen: BatchReleasePhase, _ change: (inout BatchRelease) -> Void = { _ in }) async -> Bool {
        guard var new = release, new.phase == seen else { return false }
        if phase != seen { new.phaseSince = clock(); new.isWaitTold = nil }
        new.phase = phase
        change(&new)
        guard await store(new) else { return false }
        return true
    }
    private func store(_ new: BatchRelease) async -> Bool {
        let old = release
        // Seen at once by everyone who asks for the lane.
        release = new
        guard await intake.commit({ try await $0.saveBatchRelease(new) }) != nil else { release = old; return false }
        return true
    }
    private func close() async {
        guard let ended = release else { return }
        let project = ended.projectID
        soakTask?.cancel(); soakTask = nil
        release = nil
        // Also for a batch that an older build stored without its keys.
        intake.resolveOverviewEvents(episodeKeys: Set(ended.episodeKeys ?? []).union([Self.liveEpisodeKey(ended.id), Self.watchdogEpisodeKey(ended.id)]))
        model.publishCoordinatorState()
        _ = await intake.commit { try await $0.removeBatchRelease(projectID: project) }
    }
    @discardableResult func move(_ id: UUID, to status: BatchPoolStatus, batchID: String? = nil, bootNonce: String? = nil, bundleSHA256: String? = nil, detail: String? = nil) async -> Bool {
        guard let old = entry(id)?.status, old != status else { return false }
        let moved = await intake.commit { try await $0.updateBatchPoolStatus(id, from: old, to: status, batchID: batchID, bootNonce: bootNonce, bundleSHA256: bundleSHA256, detail: detail) } == true
        await refresh(id)
        if moved, let entry = entry(id) {
            if status == .withdrawn { resolveEntryEvents(for: entry) }
            await executor.followPoolEntry(entry)
        }
        return moved
    }
    /// Takes an entry back before its installation begins; false when it is too late or the entry is over. Its run does not follow, because
    /// the caller decides what becomes of it. A build that has the entry is discarded before its restart (`openWindow`).
    func withdrawUnpublished(_ id: UUID) async -> Bool {
        guard let stored = (try? await intake.ledger.batchPoolEntry(id)) ?? nil else { return false }
        switch stored.status {
        case .ready, .waitingForQueue, .building, .stagedAwaitingRestart, .conflict, .failed: break
        case .soak, .awaitingManualLive, .installedUnpublished, .shipped, .reverted, .withdrawn, .needsAttention: return false
        }
        let batch = release == nil ? (try? await intake.ledger.batchRelease(projectID: stored.projectID)) ?? nil : release
        if let batch, batch.entryIDs.contains(id) {
            switch batch.phase {
            case .waitingForQueue, .verifying, .building, .stagedAwaitingRestart: break
            case .restartIssued, .soak, .awaitingManualLive, .publishing, .rollingBack, .unknown: return false
            }
        }
        guard await intake.commit({ try await $0.updateBatchPoolStatus(id, from: stored.status, to: .withdrawn, detail: "assistant_off") }) == true else { return false }
        await refresh(id)
        resolveEntryEvents(for: stored)
        reconcile()
        return true
    }
    func refresh(_ id: UUID) async {
        guard let index = entries.firstIndex(where: { $0.entryID == id }), let stored = try? await intake.ledger.batchPoolEntry(id) else { return }
        entries[index] = stored
    }
    private func ship(_ entry: BatchPoolEntry, _ commit: String) async {
        let id = entry.entryID, patch = entry.patchID
        guard await intake.commit({ try await $0.recordBatchPoolShipped(id, shippedSHA: commit, patchID: patch) }) == true else { return }
        await refresh(id)
        AppLog.lifecycle.notice("Release pool: \(entry.pinnedHeadSHA, privacy: .public) is \(commit, privacy: .public) on main")
        if let stored = self.entry(id) { resolveEntryEvents(for: stored); await executor.followPoolEntry(stored) }
        // A release that works answers the ones of the project that did not.
        intake.resolveOverviewEvents(episodeKeys: Set(intake.openOverviewEvents.filter {
            $0.projectID == entry.projectID && ($0.episodeKey.hasPrefix(Self.revertedEpisodePrefix) || $0.episodeKey.hasPrefix(Self.escalatedEpisodePrefix))
        }.map(\.episodeKey)))
        if entry.needsManualLive {
            // The release did not wait for the look. The hint is text of an agent: only for display.
            await tell("batch-pool-shipped:" + id.uuidString, kind: .digest, L10n.text("Опубликовано без твоей проверки: \(entry.title)", "Published without your check: \(entry.title)"),
                       entry.verifyHint ?? "", tone: .info)
        }
        model.poolEntryShipped(entry, commit: commit)
    }

    // MARK: - Overview events

    private static let revertedEpisodePrefix = BatchPoolEntry.revertedEpisodePrefix, escalatedEpisodePrefix = BatchPoolEntry.escalatedEpisodePrefix
    static func entryEpisodeKey(_ entryID: UUID) -> String { BatchPoolEntry.episodeKey(entryID) }
    static func liveEpisodeKey(_ releaseID: UUID) -> String { "batch-pool-live:" + releaseID.uuidString }
    static func unpublishedEpisodeKey(_ releaseID: UUID) -> String { BatchPoolEntry.unpublishedEpisodePrefix + releaseID.uuidString }
    static func revertedEpisodeKey(_ releaseID: UUID) -> String { revertedEpisodePrefix + releaseID.uuidString }
    static func escalatedEpisodeKey(_ releaseID: UUID) -> String { escalatedEpisodePrefix + releaseID.uuidString }
    static func watchdogEpisodeKey(_ releaseID: UUID) -> String { "batch-pool-watchdog:" + releaseID.uuidString }

    /// Before the batch is closed: the keys on its entries are the only way from a failure to its events after that.
    private func attach(_ key: String, to ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        _ = await intake.commit { try await $0.attachBatchPoolEpisodeKeys(ids, episodeKeys: [key]) }
        for id in ids { await refresh(id) }
    }
    /// The entry shipped or was taken back. Its batch shares the event about unpublished changes, which stays while another entry holds it.
    func resolveEntryEvents(for entry: BatchPoolEntry) {
        let held = Set(entries.filter { $0.entryID != entry.entryID && $0.status == .installedUnpublished }.flatMap { $0.episodeKeys ?? [] })
        let unpublished = (entry.episodeKeys ?? []).filter { $0.hasPrefix(BatchPoolEntry.unpublishedEpisodePrefix) && !held.contains($0) }
        intake.resolveOverviewEvents(episodeKeys: Set(unpublished + [Self.entryEpisodeKey(entry.entryID)]))
        model.publishCoordinatorState()
    }
    /// The user settled the event, so the pool no longer shows the failures that it told about.
    func acknowledgeFailures(toldBy key: String) {
        acknowledge(entries.filter { $0.failureID != nil && (Self.entryEpisodeKey($0.entryID) == key || $0.episodeKeys?.contains(key) == true) })
    }
    private func mayTry(_ kind: String, _ fingerprint: String, limit: Int = 1) async -> Bool {
        await intake.commit { try await $0.consumeAttempt(kind, fingerprint: fingerprint, limit: limit) } == true
    }

    // MARK: - One look

    private func pass() async {
        await reload()
        flushIDs.formIntersection(entries.filter { [.ready, .waitingForQueue, .building, .stagedAwaitingRestart].contains($0.status) }.map(\.entryID))
        if let id = integration?.entryID, entry(id)?.awaitsIntegrator != true { integrator.cancel(isQuitting: false) }
        await settleIntegration()
        await model.settleBatchPublishWaits(limit: Self.planWaitLimit, now: clock())
        guard let project, !isStopping, !model.shuttingDown, !model.restartRequested else { return }
        if release != nil { clearIdle() }
        if let release, release.phase != .waitingForQueue { return await follow(release, project) }
        guard mayRelease(project) else { return }
        if release == nil {
            await publishFastLane(project)
            await resolveConflict(project)
        }
        // The user asked for these; what was parked later waits for its own batch.
        let waiting = flushIDs.isEmpty ? pending : pending.filter { flushIDs.contains($0.entryID) }
        guard !waiting.isEmpty else {
            // Every entry of a waiting batch was taken back.
            if release != nil { await close() }
            return
        }
        if release == nil, flushIDs.isEmpty {
            noteIdle(waiting, project)
            let timing = model.state.resolvedAutonomyDeploymentTiming, idleEnd = projectIdleSince?.addingTimeInterval(timing.batchFlushIdleDebounceSeconds)
            guard isDue(waiting) || idleEnd.map({ clock() >= $0 }) == true else {
                let ageEnd = waiting.map(\.createdAt).min()?.addingTimeInterval(timing.batchFlushMaxAgeSeconds)
                if let next = [ageEnd, idleEnd].compactMap(\.self).min() { lookAgain(at: next) }
                return
            }
        }
        await build(waiting, project)
    }
    func mayRelease(_ project: Project) -> Bool {
        model.state.autonomyCircuitBreaker?.isOpen != true && Set(project.accessPresets ?? []).isSuperset(of: ["github", "apple-signing"])
    }
    /// What waits for a build. A change of a protected file boards a batch even when no file of the app is in it.
    private var pending: [BatchPoolEntry] { Self.pending(entries) }
    private static func pending(_ entries: [BatchPoolEntry]) -> [BatchPoolEntry] { entries.filter { ($0.status == .ready || $0.status == .waitingForQueue) && !($0.fastLane && !$0.needsManualLive) } }
    /// Enough entries, or one that has waited long enough. Nobody has to be away for the build itself.
    private func isDue(_ waiting: [BatchPoolEntry]) -> Bool {
        let timing = model.state.resolvedAutonomyDeploymentTiming
        return waiting.count >= timing.batchFlushThreshold || waiting.contains { clock().timeIntervalSince($0.createdAt) >= timing.batchFlushMaxAgeSeconds }
    }

    private func clearIdle() { projectIdleSince = nil; lastIdlePoolSignature = nil }
    private func noteIdle(_ waiting: [BatchPoolEntry], _ project: Project) {
        guard !hasActiveProjectWork(project) else { return clearIdle() }
        let signature = BatchRelease.digest(waiting)
        if projectIdleSince == nil || lastIdlePoolSignature != signature { projectIdleSince = clock(); lastIdlePoolSignature = signature }
    }
    /// Something other than the pool has the lane or the verification queue, so no batch can start now.
    func isReleaseLaneBusy(_ project: Project) -> Bool {
        if deployment.isSeriousRepairPending { return true }
        switch deployment.holder {
        case nil, .batchPool: break
        default: return true
        }
        if executor.runs.contains(where: { $0.poolEntryID == nil && $0.projectID == project.id && ($0.state.holdsLiveSlot || $0.state.holdsDeploymentLane) }) { return true }
        guard let queue = model.verificationObserver.snapshots[project.path] else { return false }
        if queue.executorActive { return true }
        // The queue still shows the slot and the train of the pool's own staged build.
        func isOther(_ batchID: String?) -> Bool { batchID == nil || batchID != release?.batchID }
        if let slot = queue.status?.release_slot, !queue.forceReleasedSlotIDs.contains(slot.slot_id), isOther(slot.batch_id) { return true }
        // The queue ends a train that the app gave up at its next command; another unfinished train may stand behind it.
        let trains = [queue.status?.active_train].compactMap(\.self) + (queue.status?.train_runs ?? [])
        return trains.first { !$0.isFinished && !queue.cancelledOrphanTrainIDs.contains($0.id) }.map { isOther($0.batch_id) } == true
    }
    /// The batches of the queue that the pool or a run of the backlog still works with; nil until both have read their stored state.
    func ownedBatchIDs(of projectID: UUID) -> Set<String>? {
        guard isReady, executor.isReady else { return nil }
        let pooled = entries.filter { $0.projectID == projectID && $0.status.isIntegrating }.compactMap(\.batchID)
        let runs = executor.runs.filter { $0.projectID == projectID && ($0.state.holdsLiveSlot || $0.state.holdsDeploymentLane || $0.state == .installedUnpublished) }.compactMap(\.batchID)
        return Set(pooled + runs + [release].compactMap { $0?.projectID == projectID ? $0?.batchID : nil })
    }
    /// Work that may soon park another branch, or that needs the build machine or the lane first.
    private func hasActiveProjectWork(_ project: Project) -> Bool {
        let id = project.id
        if integration != nil || isReleaseLaneBusy(project) { return true }
        // Only a running countdown is here; a plan that waits for this very release has none.
        if model.handoffPlanCountdowns.values.contains(where: { $0.config.targetProjectID == id }) { return true }
        let ledger = model.jobLedger
        if ledger.runs.contains(where: { run in
            run.status.active && (run.threadID.flatMap { model.chat($0)?.projectID } ?? ledger.jobs.first { $0.id == run.jobID }?.projectID) == id
        }) { return true }
        let queued = model.queuedMessages.map(\.threadID).filter { model.runs[$0]?.queuePaused == false }
        return model.chatStateBackground.union(model.busyChatIDs).union(model.pending.map(\.threadID)).union(queued).contains { chatID in
            model.chat(chatID).map { $0.projectID == id && !$0.isArchived } == true
        }
    }

    private func follow(_ release: BatchRelease, _ project: Project) async {
        switch release.phase {
        // Only a pass builds, so an earlier start of the app left this one.
        case .verifying, .building: await returnToPool("build_interrupted")
        case .stagedAwaitingRestart:
            if !flushIDs.isDisjoint(with: release.entryIDs) {
                await advance(to: .stagedAwaitingRestart, from: .stagedAwaitingRestart) { $0.skipsIdleWindow = true }
                flushIDs.subtract(release.entryIDs)
            }
            await openWindow(self.release ?? release, project)
        // An earlier version of the app left a batch in `awaitingManualLive`; `resume` observes it again.
        case .restartIssued, .soak, .awaitingManualLive, .rollingBack, .waitingForQueue: break
        case .publishing: await publish(release, project)
        case .unknown:
            for member in members { await move(member.entryID, to: .needsAttention, detail: "unknown_phase") }
            await close()
        }
    }

    // MARK: - Composition

    private struct Member { let entry: BatchPoolEntry, candidate: AutonomyCandidate }

    /// Compares the pinned commit with the real `main`: any program of the user can move the local copy of `origin/main`, so what was read
    /// at parking proves nothing. Nil when the entry left the batch.
    private func review(_ entry: BatchPoolEntry, on tip: String, _ project: Project, batchID: String) async -> Member? {
        let path = project.path, id = entry.entryID
        if entry.sourceKind == .backlogAuto, !executor.mayReleasePooled(entry) {
            await move(id, to: .withdrawn, detail: "run_changed")
            return nil
        }
        let found: BatchPoolCandidate
        do throws(BatchPoolCandidate.Refusal) {
            found = try await Self.candidate(entry, on: tip, in: path)
        } catch {
            await leave(entry, .needsAttention, code: error == .nothingToPark ? "nothing_to_release" : "refused_files")
            return nil
        }
        let needsManualLive = entry.needsManualLive || found.needsManualLive(try? executor.protectedList(project)) && entry.sourceKind != .backlogAuto
        // A change that hid files of the app must not go out without a restart.
        guard !entry.fastLane || !found.files.contains(where: RunningBuild.isAppCode) else {
            await leave(entry, .needsAttention, code: "base_was_moved")
            return nil
        }
        let patch = found.patchID
        guard await intake.commit({ try await $0.noteBatchPoolReview(id, needsManualLive: needsManualLive, patchID: patch) }) != nil else { return nil }
        await refresh(id)
        guard let tree = try? await AutonomyGit.rebase(entry.releaseHeadSHA, from: found.baseSHA, onto: tip, in: path), let stored = self.entry(id) else {
            await clash(entry, project, batchID: batchID)
            return nil
        }
        return Member(entry: stored, candidate: .init(incidentID: id, baseSHA: tip, tree: tree, title: entry.title))
    }
    private static func candidate(_ entry: BatchPoolEntry, on tip: String, in path: String) async throws(BatchPoolCandidate.Refusal) -> BatchPoolCandidate {
        try await .inspect(head: entry.releaseHeadSHA, base: BatchPoolCandidate.commit(["merge-base", entry.releaseHeadSHA, tip], in: path), in: path)
    }
    /// The entries that fit on `tip` together. A conflict takes only its own entry out.
    private func compose(_ waiting: [BatchPoolEntry], on tip: String, _ project: Project, batchID: String) async -> [Member] {
        var reviewed: [Member] = []
        for entry in waiting { if let member = await review(entry, on: tip, project, batchID: batchID) { reviewed.append(member) } }
        var stack: [Member] = []
        for member in reviewed where stack.count < model.hostResources.maxBatchSize {
            if (try? await AutonomyGit.stack((stack + [member]).map(\.candidate), in: project.path)) != nil { stack.append(member) } else {
                await clash(member.entry, project, batchID: batchID)
            }
        }
        return stack
    }
    /// Ends the way of an entry and tells its author why. A run of the backlog goes on by itself.
    /// One episode of the assistant covers all entries of a suspected base (`isBaseSuspect`) or of a rollback (`isRolledBack`).
    private func leave(_ entry: BatchPoolEntry, _ status: BatchPoolStatus, code: String, failure: AutonomyStackFailure? = nil, isBaseSuspect: Bool = false, isRolledBack: Bool = false) async {
        guard await move(entry.entryID, to: status, detail: code) else { return }
        AppLog.lifecycle.notice("Release pool: \(entry.pinnedHeadSHA, privacy: .public) is out: \(code, privacy: .public)")
        var logPath: String?
        if let failure {
            let stage = failure.stage.rawValue, tests = failure.failedTests.joined(separator: ", ")
            AppLog.lifecycle.notice("Release pool: \(entry.pinnedHeadSHA, privacy: .public) failed at \(stage, privacy: .public); failing tests: \(tests, privacy: .public)")
            logPath = persistFailureLog(entryID: entry.entryID, failure: failure)
        }
        guard entry.sourceKind != .backlogAuto else { return }
        let key = Self.entryEpisodeKey(entry.entryID)
        var isAssistants = model.assistantOwnsProject(entry.projectID)
        if model.assistantObservesProject(entry.projectID), !isBaseSuspect, !isRolledBack {
            let isEnqueued = await model.assistantEngine.enqueue(.init(
                episodeKey: AssistantEpisodeKey.batchEntry(entryID: entry.entryID), projectID: entry.projectID, trigger: .batchFailure, occurredAt: clock(), title: entry.title,
                details: (["Code: " + code] + (failure.map { [$0.failedTests.joined(separator: ", "), $0.logTail] } ?? [])).filter { !$0.isEmpty }.joined(separator: "\n"),
                recovery: .init(subject: "batch-entry:" + entry.entryID.uuidString, attemptCount: 0, recursionDepth: 0, isSameFailureFingerprint: false,
                                isCodesignFailure: AssistantRecoveryPolicy.isCodesignFailure(code: code, detail: failure?.logTail), previousAttemptSHA: entry.pinnedHeadSHA)))
            isAssistants = isAssistants && isEnqueued
        }
        // The author cannot repair a broken base.
        let woke = !isAssistants && !isBaseSuspect && model.wakePoolAuthor(entry, code: code, failure: failure, logPath: logPath)
        await attach(key, to: [entry.entryID])
        await tell(key, kind: .batchFailure, L10n.text("Ветка «\(entry.title)» не вошла в выпуск", "The branch \"\(entry.title)\" was not released"),
                   isAssistants ? L10n.text("Код: \(code). Сбой разбирает ассистент.", "Code: \(code). The assistant looks at the failure.")
                       : isBaseSuspect ? L10n.text("Код: \(code). Не прошла ни одна ветка, поэтому причина может быть в main.", "Code: \(code). Every branch failed, so the cause may be on main.")
                       : woke ? L10n.text("Код: \(code). Чат ветки получил сообщение о сбое и должен передать исправленный коммит.",
                                    "Code: \(code). The chat of the branch was told about the failure and has to park a fixed commit.")
                        : L10n.text("Код: \(code). Чат ветки недоступен.", "Code: \(code). The chat of the branch is not available."),
                   chatID: woke ? model.poolAuthorChatID(for: entry) : nil, needsAttention: true)
    }
    /// Writes the names of the failures and the kept output beside the caches and returns its path; nil when there is no output or it could not be written.
    func persistFailureLog(entryID: UUID, failure: AutonomyStackFailure) -> String? {
        guard !failure.logTail.isEmpty else { return nil }
        let manager = FileManager.default, folder = failureLogsRoot
        let file = folder.appendingPathComponent(entryID.uuidString + ".log"), partial = folder.appendingPathComponent(".partial-" + UUID().uuidString)
        var header = "Entry: \(entryID.uuidString)\nCode: \(failure.code)\nStage: \(failure.stage.rawValue)\n"
        if !failure.failedTests.isEmpty { header += "Failing tests: \(failure.failedTests.joined(separator: ", "))\n" }
        if !failure.compileLocations.isEmpty { header += "Compile errors: \(failure.compileLocations.joined(separator: ", "))\n" }
        let text = CodingWorkerRedaction.redact(header + "\n" + failure.logTail)
        try? manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Agents may write to the cache folder; through a link in its place the app would write and delete somewhere else.
        guard AutonomyVerificationRunner.isKind(S_IFDIR, folder.path),
              manager.createFile(atPath: partial.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]), rename(partial.path, file.path) == 0 else {
            unlink(partial.path)
            AppLog.lifecycle.error("Release pool: the failure log of \(entryID, privacy: .public) was not written")
            return nil
        }
        let logs = ((try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.pathExtension == "log" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil && $0.lastPathComponent != file.lastPathComponent }
            .map { (path: $0.path, date: (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast) }
        for old in logs.sorted(by: { $0.date > $1.date }).dropFirst(Self.maximumFailureLogs - 1) { unlink(old.path) }
        return file.path
    }
    private func tell(_ key: String, kind: OverviewAutonomyEvent.Kind = .queueBlocked, _ title: String, _ detail: String, chatID: String? = nil,
                      tone: OverviewAutonomyEvent.Tone = .warning, needsAttention: Bool = false) async {
        _ = await intake.recordOverviewEvent(.init(episodeKey: key, kind: kind, tone: tone, title: title, detail: detail, projectID: project?.id, chatID: chatID,
                                                   needsAttention: needsAttention, createdAt: clock()))
        model.refreshDockBadge()
        model.publishCoordinatorState()
    }

    // MARK: - Conflicts

    /// Autonomous work of the project is on. The conflicts of a project without it go to the author at once.
    private func mayIntegrate(_ project: Project) -> Bool { model.state.coordinatorMayLaunch && project.resolvedAutonomyMode != .off }
    /// An entry does not fit on `main` or beside the others. The author hears of it only when the app cannot resolve it.
    private func clash(_ entry: BatchPoolEntry, _ project: Project, batchID: String) async {
        guard mayIntegrate(project) else { return await leave(entry, .conflict, code: "merge_conflict") }
        if await move(entry.entryID, to: .conflict, batchID: batchID, detail: BatchPoolEntry.awaitsIntegratorDetail) { needsAnotherPass = true }
    }
    private func giveUp(_ entry: BatchPoolEntry, _ reason: String) async {
        AppLog.lifecycle.notice("Release pool: no integration of \(entry.pinnedHeadSHA, privacy: .public): \(reason, privacy: .public)")
        integrationSince[entry.entryID] = nil
        await leave(entry, .needsAttention, code: "unresolved_conflict")
    }
    /// Starts the integrator for the oldest conflict. Only between two batches: what the entry clashed with is on `main` by then, or is out.
    private func resolveConflict(_ project: Project) async {
        guard integration == nil, let entry = entries.first(where: \.awaitsIntegrator), let tip = try? await currentBase(project) else { return }
        let id = entry.entryID, path = project.path
        guard mayIntegrate(project), let found = try? await Self.candidate(entry, on: tip, in: path), let list = try? executor.protectedList(project),
              AutonomyPathZonePolicy.classify(found.files, protectedPaths: list).redFiles.isEmpty else { return await giveUp(entry, "not_allowed") }
        if (try? await AutonomyGit.rebase(entry.releaseHeadSHA, from: found.baseSHA, onto: tip, in: path)) != nil {
            await move(id, to: .ready, detail: "conflict_gone")
            return
        }
        let since = integrationSince[id] ?? clock()
        integrationSince[id] = since
        guard clock().timeIntervalSince(since) < BatchIntegrator.timeLimit else { return await giveUp(entry, "integration_timed_out") }
        guard !model.isHostHealthPaused, model.autonomousSlotsInUse() < model.state.resolvedMaxConcurrentAutonomousWorkers, !deployment.isSeriousRepairPending else { return }
        let job = BatchIntegrator.Job(entry: entry, project: project, batchID: entry.batchID ?? id.uuidString, base: found.baseSHA, tip: tip)
        let key = BatchPoolEntry.breakerKey(ownerID: entry.ownerID, pinnedHeadSHA: entry.pinnedHeadSHA)
        integration = (id, Task { [weak self] in
            guard let self else { return }
            let outcome = await integrator.resolve(job, remaining: { BatchIntegrator.timeLimit - self.clock().timeIntervalSince(since) },
                                                   mayTry: { await self.mayTry("batch-pool-integrate", key, limit: BatchIntegrator.maximumAttempts) })
            guard !isStopping else { return }
            integrated = (entry, outcome); integration = nil
            reconcile()
        })
    }
    /// Nothing that the integrator wrote is released before the app's own checks: a change of a chat needs the user's look, and a run of the
    /// backlog its tests and its review again.
    private func settleIntegration() async {
        guard let (entry, outcome) = integrated else { return }
        integrated = nil
        guard self.entry(entry.entryID)?.awaitsIntegrator == true else { return }
        switch outcome {
        case .resolved(let resolution):
            let id = entry.entryID, isRun = entry.sourceKind == .backlogAuto, found = resolution.candidate
            guard await intake.commit({ try await $0.recordBatchPoolIntegration(id, headSHA: found.headSHA, patchID: found.patchID, to: isRun ? .withdrawn : .ready) }) == true else { return }
            integrationSince[id] = nil
            await refresh(id)
            AppLog.lifecycle.notice("Release pool: the conflict of \(entry.pinnedHeadSHA, privacy: .public) is resolved in \(found.headSHA, privacy: .public)")
            if isRun { await executor.recheckIntegrated(entry, tree: resolution.tree, base: found.baseSHA) }
        case .failed(let code): await giveUp(entry, code)
        // The next look tries again until the time limit.
        case .unavailable, .stopped: break
        }
    }

    // MARK: - The user's request

    enum FlushResult: Equatable, Sendable {
        case started
        /// The pool is not the one that the user saw.
        case stalePoolDigest(current: String)
        case empty, unavailable, alreadyRunning
    }
    /// What "Build batch" would release: the entries that wait, and those of a build that waits for its restart.
    private static func flushable(_ entries: [BatchPoolEntry], _ release: BatchRelease?) -> [BatchPoolEntry] {
        (release?.phase == .stagedAwaitingRestart ? entries.filter { release?.entryIDs.contains($0.entryID) == true } : []) + pending(entries)
    }
    /// Releases the pool now if it still is the one with `expectedPoolDigest`: without the wait for more entries or for a quiet moment. Running
    /// turns still end first.
    func flushNow(projectPath: String, expectedPoolDigest: String) async -> FlushResult {
        func real(_ path: String) -> String { URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path }
        func mayFlush() -> Bool {
            guard let project else { return false }
            return isReady && !isStopping && !model.shuttingDown && !model.restartRequested && real(project.path) == real(projectPath) && mayRelease(project) && !isReleaseLaneBusy(project)
        }
        guard mayFlush(), let id = project?.id else { return .unavailable }
        await intake.settle()
        // Read beside a look that may be under way; only a look changes the stored state.
        guard let stored = try? await intake.ledger.batchPoolEntries(projectID: id), let release = try? await intake.ledger.batchRelease(projectID: id) as BatchRelease??, mayFlush() else { return .unavailable }
        guard flushIDs.isEmpty, !isBuilding else { return .alreadyRunning }
        switch release?.phase {
        case nil, .waitingForQueue: break
        case .stagedAwaitingRestart where release?.skipsIdleWindow != true:
            // Without the watchdog the restart never comes by itself.
            guard deployment.watchdogStatus() == .current else { return .unavailable }
        default: return .alreadyRunning
        }
        let chosen = Self.flushable(stored, release)
        guard !chosen.isEmpty else { return .empty }
        let current = BatchRelease.digest(chosen)
        guard current == expectedPoolDigest else { return .stalePoolDigest(current: current) }
        flushIDs = Set(chosen.map(\.entryID))
        reconcile()
        return .started
    }

    /// For changes outside the pool that decide whether it can be released, such as a requested restart.
    func refreshStatus() { noteStatus() }
    /// Tells the views and the Web once after the changes of one step.
    private func noteStatus() {
        guard !isStatusNoted else { return }
        isStatusNoted = true
        Task { [weak self] in
            guard let self else { return }
            isStatusNoted = false
            acknowledgeResumedWork()
            let status = statusSnapshot(), id = project?.id
            if statusStore.projectID != id { statusStore.projectID = id }
            guard statusStore.status != status else { return }
            statusStore.status = status
            model.objectWillChange.send()
        }
    }
    /// A failure is no news once the chat of its branch works again. Changes that are installed but not published wait for the user instead.
    private func acknowledgeResumedWork() {
        guard isReady, !isStopping else { return }
        acknowledge(entries.filter { $0.status != .installedUnpublished && $0.failureID != nil && !isAcknowledged($0) && model.isPoolAuthorWorking($0) })
    }
    func isAcknowledged(_ entry: BatchPoolEntry) -> Bool {
        entry.failureID.map { model.state.acknowledgedPoolFailures?.contains($0) == true } ?? false
    }
    private func acknowledge(_ failed: [BatchPoolEntry]) {
        guard !failed.isEmpty else { return }
        // Only failures that the pool still has, so the list does not grow.
        let known = Set(entries.compactMap(\.failureID))
        model.state.acknowledgedPoolFailures = (model.state.acknowledgedPoolFailures ?? []).intersection(known).union(failed.compactMap(\.failureID))
        model.persist()
        noteStatus()
    }
    /// Hides the failure that the user saw (`BatchPoolStatusSnapshot.failureID`) and the older ones behind it. False when a newer one took its place.
    @discardableResult func dismissFailure(_ id: String) -> Bool {
        guard let shown = statusSnapshot().failureID else { return true }
        guard shown == id else { return false }
        let failed = entries.filter { $0.failureID != nil }
        intake.resolveOverviewEvents(episodeKeys: Set(failed.flatMap { ($0.episodeKeys ?? []) + [Self.entryEpisodeKey($0.entryID)] }))
        acknowledge(failed)
        return true
    }
    /// Codes only: the Mac and the Web put them into words.
    func statusSnapshot() -> BatchPoolStatusSnapshot {
        let release = release, chosen = Self.flushable(entries, release), waits = !flushIDs.isEmpty, waiting = pending
        let restartPending = model.restartRequested || model.shuttingDown || isStopping, laneBusy = project.map(isReleaseLaneBusy) == true
        // An older failure is no news once something else moved.
        let latest = entries.filter { $0.status != .withdrawn && !isAcknowledged($0) }.max { $0.updatedAt < $1.updatedAt }
        let phase: BatchPoolPhaseCode = switch release?.phase {
        case .verifying, .building: .building
        case .waitingForQueue: .waitingForQueue
        case .stagedAwaitingRestart, .restartIssued: .stagedAwaitingRestart
        case .soak, .awaitingManualLive, .publishing: .soak
        case .rollingBack: .reverted
        case .unknown: .failed
        case nil:
            if isBuilding { .building } else if entries.contains(where: \.awaitsIntegrator) { .integrating } else if waits || !waiting.isEmpty && (restartPending || laneBusy) { .waitingForQueue } else {
                switch latest?.status {
                case .reverted: .reverted
                case .failed, .conflict, .needsAttention, .installedUnpublished: .failed
                default: .idle
                }
            }
        }
        let isOpen = release == nil || release?.phase == .waitingForQueue || release?.phase == .stagedAwaitingRestart && release?.skipsIdleWindow != true && deployment.watchdogStatus() == .current
        let canFlush = isOpen && !chosen.isEmpty && !waits && !isBuilding && isReady && !restartPending && !laneBusy && project.map(mayRelease) == true
        let error: String? = switch phase {
        case .waitingForQueue: entries.first { $0.status == .waitingForQueue }?.detail ?? (restartPending ? "restart_pending" : laneBusy ? "verification_queue_busy" : nil)
        case .reverted, .failed: release?.failureCode ?? latest?.detail
        case .idle where !waiting.isEmpty && !canFlush:
            !isReady ? "starting_up" : model.state.autonomyCircuitBreaker?.isOpen == true ? "autonomy_paused" : "missing_release_access"
        default: nil
        }
        let unpublished = unpublishedActionInfo()
        // Changes that wait for a publication can be closed even after something else moved.
        let failureID = release != nil ? nil : phase == .failed || phase == .reverted ? latest?.failureID : unpublished?.newestFailureID
        return .init(phaseCode: phase.rawValue, errorCode: error, readyCount: waiting.count, poolDigest: chosen.isEmpty ? nil : BatchRelease.digest(chosen),
                     blockingChatTitle: release?.phase == .stagedAwaitingRestart ? model.restartBlockingChatTitle : nil,
                     canFlush: canFlush, failureID: failureID,
                     unpublishedCount: unpublished?.entryIDs.count, unpublishedConfirmDigest: unpublished?.confirmDigest)
    }

    // MARK: - Tests and build

    /// The real `main`, when the local one is the same: only then can the queue build on it.
    private func currentBase(_ project: Project) async throws(AutonomyVerificationFailure) -> String {
        guard case .commit(let tip) = await executor.remoteMain(project.path) else { throw .remoteUnreachable }
        guard try await AutonomyGit.main(in: project.path) == tip else { throw .queueBusy }
        return tip
    }
    private func build(_ waiting: [BatchPoolEntry], _ project: Project) async {
        let earlier = release
        // A new name for each try: the queue still knows the tasks of the last one.
        var new = BatchRelease(projectID: project.id, phase: .verifying, entryIDs: waiting.map(\.entryID), baseSHA: "", treeSHA: "", poolDigest: BatchRelease.digest(waiting),
                               createdAt: earlier?.createdAt ?? clock())
        new.testedTree = earlier?.testedTree; new.isWaitTold = earlier?.isWaitTold
        new.skipsIdleWindow = !flushIDs.isEmpty || earlier?.skipsIdleWindow == true ? true : nil
        let owner = Self.owner(of: new)
        guard await executor.canStartHeavyWork(weight: model.hostResources.fullAppBuildSlotWeight), deployment.claimBuild(owner) else { return }
        isBuilding = true
        defer { isBuilding = false; deployment.releaseBuild(owner) }
        do {
            let base = try await currentBase(project)
            // The user may have installed a build that has more than `main`; this one would take that away.
            guard let running = executor.runningCommit(), await RunningBuild.isContained(commit: running, in: base, repository: project.path) else { throw AutonomyVerificationFailure.queueBusy }
            var stack = await compose(waiting, on: base, project, batchID: new.trainID)
            guard !stack.isEmpty else { return await close() }
            new.baseSHA = base; new.entryIDs = stack.map(\.entry.entryID)
            guard await store(new) else { return }
            for member in stack { await move(member.entry.entryID, to: .building) }

            // V1: without network and keys.
            var tree = try await AutonomyGit.stack(stack.map(\.candidate), in: project.path)
            if tree != new.testedTree {
                let result = try await runner.verifyStack(stack.map(\.candidate), in: project.path)
                let isBaseSuspect = result.failed.count > 1 && result.passed.isEmpty
                for member in stack { if let failure = result.failed[member.entry.entryID] {
                    await leave(member.entry, isBaseSuspect ? .needsAttention : .failed, code: isBaseSuspect ? "every_change_failed" : failure.code, failure: failure, isBaseSuspect: isBaseSuspect)
                } }
                if isBaseSuspect, model.assistantObservesProject(project.id) {
                    let logs = stack.compactMap { member in result.failed[member.entry.entryID].map { "\(member.entry.title): \($0.code)\n\($0.logTail)" } }
                    await model.assistantEngine.enqueue(.init(
                        episodeKey: AssistantEpisodeKey.batchBaseSuspect(baseSHA: base), projectID: project.id, trigger: .batchFailure, occurredAt: clock(),
                        title: L10n.text("Не прошла ни одна ветка выпуска", "Every branch of the release failed"), details: logs.joined(separator: "\n\n"),
                        recovery: .init(subject: "base:" + base, attemptCount: 0, recursionDepth: 0, isSameFailureFingerprint: false,
                                        isCodesignFailure: result.failed.values.contains { AssistantRecoveryPolicy.isCodesignFailure(code: $0.code, detail: $0.logTail) }, isBaseSuspect: true)))
                }
                stack.removeAll { result.failed[$0.entry.entryID] != nil }
                guard !stack.isEmpty else { return await close() }
                tree = result.tree
            }
            let ids = stack.map(\.entry.entryID), tested = tree
            guard await advance(to: .building, from: .verifying, { $0.entryIDs = ids; $0.treeSHA = tested; $0.testedTree = tested }) else { throw AutonomyVerificationFailure.revoked }

            // V2: with the signing key, so without tests; the scripts are the ones of the base.
            guard try await currentBase(project) == base else { throw AutonomyVerificationFailure.staleBase }
            let integrity = try AutonomyGit.integrity(of: project.path), candidates = stack.map(\.candidate)
            let staged = try await candidates.count == 1 ? runner.build(candidates[0]) : runner.buildTrain(candidates, trainID: new.trainID)
            if let aboard = staged.runIDs, aboard != Set(ids) {
                // The queue built another set than the one that passed the tests.
                await discard(staged.bootNonce, staged.batchID, "set_aside", project)
                for member in stack where !aboard.contains(member.entry.entryID) { await leave(member.entry, .conflict, code: "build_conflict") }
                throw AutonomyVerificationFailure.revoked
            }
            guard !isStopping, !Task.isCancelled, await advance(to: .stagedAwaitingRestart, from: .building, {
                $0.batchID = staged.batchID; $0.bootNonce = staged.bootNonce; $0.bundleSHA256 = staged.bundleSHA256; $0.gitIntegrity = integrity
            }) else {
                await discard(staged.bootNonce, staged.batchID, "stopped", project)
                throw AutonomyVerificationFailure.revoked
            }
            for id in ids { await move(id, to: .stagedAwaitingRestart, batchID: staged.batchID, bootNonce: staged.bootNonce, bundleSHA256: staged.bundleSHA256) }
            // Until the quiet moment comes, the queue belongs to the batches of the user's chats.
            _ = await deployment.slot(.release("awaiting_window"), staged.batchID, base, project)
            needsAnotherPass = true
        } catch { await buildFailed(error, new, project) }
    }
    /// Nothing was installed. A busy queue or a moved base may pass; any other failure gets a second try, then the user decides.
    private func buildFailed(_ error: any Error, _ attempted: BatchRelease, _ project: Project) async {
        let failure = error as? AutonomyVerificationFailure, building = release?.id == attempted.id ? members : attempted.entryIDs.compactMap(entry)
        var left = building.filter { [.ready, .waitingForQueue, .building].contains($0.status) }
        AppLog.lifecycle.error("Release pool: the build ended: \(failure?.code ?? "failed", privacy: .public)")
        // After the end of the app nothing is stored; the next start returns the entries.
        guard !isStopping else { return }
        if failure == .slotDisplaced { left = await settleDisplacement(left) }
        guard !left.isEmpty else { return await close() }
        if case .commandFailed(_, let log) = failure, left.count == 1 {
            await leave(left[0], .failed, code: "build_failed", failure: .parseFailure(code: "build_failed", stage: .swiftBuild, log: log))
            return await close()
        }
        let passes = [.queueBusy, .staleBase, .revoked, .remoteUnreachable, .slotDisplaced].contains(failure)
        guard await passes ? true : mayTry("batch-pool-build", BatchRelease.digest(left)) else {
            for entry in left { await leave(entry, .needsAttention, code: failure?.code ?? "failed") }
            return await close()
        }
        for entry in left { await move(entry.entryID, to: .waitingForQueue, detail: failure?.code) }
        var waiting = release?.id == attempted.id ? release ?? attempted : attempted
        waiting.phase = .waitingForQueue; waiting.entryIDs = left.map(\.entryID)
        if waiting.isWaitTold != true, clock().timeIntervalSince(waiting.createdAt) >= Self.queueWaitLimit {
            waiting.isWaitTold = true
            await tell("batch-pool-queue:" + project.id.uuidString, L10n.text("Общий выпуск ждёт больше часа", "The common release has waited for over an hour"),
                       L10n.text("Веток: \(left.count). Причина: \(failure?.code ?? "failed"). Выпуск начнётся сам, когда очередь проверки освободится.",
                                 "Branches: \(left.count). Reason: \(failure?.code ?? "failed"). The release starts by itself when the verification queue is free."))
        }
        _ = await store(waiting)
    }

    /// Another build took the slot. The entries that may try again; each other one goes to the user.
    private func settleDisplacement(_ entries: [BatchPoolEntry]) async -> [BatchPoolEntry] {
        var left: [BatchPoolEntry] = []
        for entry in entries {
            if await mayTry("batch-pool-slot-displaced", entry.entryID.uuidString, limit: Self.maximumSlotDisplacedRetries) { left.append(entry) } else {
                await leave(entry, .needsAttention, code: Self.slotDisplacedExhaustedCode)
            }
        }
        return left
    }
    private func discard(_ nonce: String?, _ batch: String?, _ reason: String, _ project: Project, trainState: String = "cancelled") async {
        if let nonce { watchdog.discard(nonce) }
        guard let batch, let release else { return }
        _ = await deployment.slot(.release(reason), batch, release.baseSHA, project)
        if release.entryIDs.count > 1 { await runner.discardTrain(release.trainID, state: trainState) }
        await model.verificationObserver.recordRolledBackBatch(projectPath: project.path, batchID: batch, reason: reason)
    }
    /// The build is of no use any more and nothing is wrong with the entries, so they wait for another one.
    private func returnToPool(_ reason: String) async {
        guard let release, let project = model.project(release.projectID) else { return }
        let waiting = reason == "slot_displaced" ? await settleDisplacement(members) : members
        AppLog.lifecycle.notice("Release pool: the build is discarded: \(reason, privacy: .public)")
        if release.phase == .building { await runner.discardTrain(release.trainID, state: "cancelled") }
        await discard(release.phase == .publishing ? nil : release.bootNonce, release.batchID, reason, project)
        // The next build of the same changes is as urgent as this one.
        if release.skipsIdleWindow == true { flushIDs.formUnion(waiting.map(\.entryID)) }
        for member in waiting { await move(member.entryID, to: .ready, detail: reason) }
        await close()
        if !waiting.isEmpty { needsAnotherPass = true }
    }

    // MARK: - Restart

    private enum Drift { case none, unknown, withoutAppCode, appCode }
    /// How the real `main` moved since the build.
    private func drift(_ release: BatchRelease, _ project: Project) async -> Drift {
        guard case .commit(let tip) = await executor.remoteMain(project.path) else { return .unknown }
        guard tip != release.baseSHA else { return .none }
        guard let files = try? await AutonomyGit.changedFiles(from: release.baseSHA, to: tip, in: project.path) else { return .unknown }
        return files.contains(where: RunningBuild.isAppCode) ? .appCode : .withoutAppCode
    }
    /// One more build of the same entries on a `main` that has other app code now; after that the user decides.
    private func recombine(_ project: Project, isInstalled: Bool) async {
        let left = members
        guard await mayTry("batch-pool-recombine", BatchRelease.digest(left)) else {
            if let release { await discard(isInstalled ? nil : release.bootNonce, release.batchID, "stale_base", project) }
            for entry in left { await leave(entry, .needsAttention, code: "main_keeps_moving") }
            return await close()
        }
        await returnToPool("stale_base")
    }

    /// Asks for the restart when the user is away and nothing runs. However long that takes, the build stays: it is made again only when
    /// `main` or the pool changed.
    private func openWindow(_ release: BatchRelease, _ project: Project) async {
        guard let nonce = release.bootNonce, let batch = release.batchID, let hash = release.bundleSHA256, FileManager.default.fileExists(atPath: watchdog.pendingBundle(nonce).path) else {
            return await returnToPool("bundle_missing")
        }
        let drift = await drift(release, project)
        if drift == .appCode { return await recombine(project, isInstalled: false) }
        if let gone = members.first(where: { $0.sourceKind == .backlogAuto && !executor.mayReleasePooled($0) }) {
            await move(gone.entryID, to: .withdrawn, detail: "run_changed")
            return await returnToPool("run_changed")
        }
        let isOverdue = clock().timeIntervalSince(release.phaseSince) >= deployment.backlogDrain
        let new = pending
        // A batch that the user chose keeps its changes.
        if isOverdue, release.skipsIdleWindow != true, isDue(new), BatchRelease.digest(members + new) != release.poolDigest { return await returnToPool("pool_changed") }
        let watchdogKey = Self.watchdogEpisodeKey(release.id)
        guard deployment.watchdogStatus() == .current else {
            // Nothing could take a bad build back, so the app does not restart by itself.
            if release.isWaitTold != true {
                await advance(to: .stagedAwaitingRestart, from: .stagedAwaitingRestart) { $0.isWaitTold = true; $0.episodeKeys = ($0.episodeKeys ?? []) + [watchdogKey] }
                await tell(watchdogKey, kind: .batchFailure, L10n.text("Общая сборка готова, но нужен Watchdog", "The common build is ready but needs the watchdog"),
                           L10n.text("Установи или обнови Watchdog в Настройках. После этого приложение перезапустится и опубликует изменения само.",
                                     "Install or update the watchdog in Settings. Then the app restarts and publishes the changes by itself."), needsAttention: true)
            }
            return
        }
        if release.episodeKeys?.contains(watchdogKey) == true {
            intake.resolveOverviewEvent(episodeKey: watchdogKey)
            // The next wait is another one.
            await advance(to: .stagedAwaitingRestart, from: .stagedAwaitingRestart) { $0.isWaitTold = nil; $0.episodeKeys = nil }
        }
        if isOverdue, release.isWaitTold != true {
            await advance(to: .stagedAwaitingRestart, from: .stagedAwaitingRestart) { $0.isWaitTold = true }
            let blocker = model.restartBlockers.first.map { L10n.text(" Сейчас мешает: \($0).", " Blocked now by: \($0).") } ?? ""
            await tell("batch-pool-window:" + release.id.uuidString, L10n.text("Сборка готова и ждёт перезапуск", "The build is ready and waits for a restart"),
                       L10n.text("Веток: \(release.entryIDs.count).", "Branches: \(release.entryIDs.count).") + blocker)
        }
        guard drift != .unknown, !deployment.isSeriousRepairPending, deployment.holder == Self.owner(of: release), isWindowOpen(release) else {
            if release.skipsIdleWindow == true { lookAgain(at: clock().addingTimeInterval(Self.urgentLook)) }
            return
        }
        guard await deployment.mayRestart(trainBatch: batch, rollsBack: false) else { return await returnToPool("restart_spent") }
        switch await deployment.slot(.claim, batch, release.baseSHA, project) {
        case .done, .unsupported: break
        case .displaced, .failed: return
        case .unusable: return await returnToPool("slot_displaced")
        }
        // Stored first: the restart may follow at once.
        guard isWindowOpen(release), !isStopping, !Task.isCancelled, !members.contains(where: { $0.sourceKind == .backlogAuto && !executor.mayReleasePooled($0) }),
              await advance(to: .restartIssued, from: .stagedAwaitingRestart) else {
            _ = await deployment.slot(.release("window_closed"), batch, release.baseSHA, project)
            return
        }
        let restart = AutonomousRestart(bootNonce: nonce, incidentID: nil, batchID: batch, treeSHA: release.treeSHA, bundleSHA256: hash, backlogItemKey: release.deploymentKey)
        guard model.requestAutonomousWatchdogRestart?(restart) == true else { return await backToWindow("restart_refused") }
    }
    /// Running turns keep the window closed in every case.
    private func isWindowOpen(_ release: BatchRelease) -> Bool {
        guard executor.isQuiet, !model.restartRequested else { return false }
        return release.skipsIdleWindow == true ? executor.readyForRestart()
            : executor.idleWindow.isOpen(now: clock(), lastActivityAt: model.userActivityClock.effectiveLastActivityAt(), readyForRestart: executor.readyForRestart())
    }
    /// The wait began with the build, not with the restart that did not happen.
    private func backToWindow(_ reason: String, _ change: (inout BatchRelease) -> Void = { _ in }) async {
        guard let release, let project = model.project(release.projectID), let batch = release.batchID, let since = members.map(\.updatedAt).min() else { return }
        await advance(to: .stagedAwaitingRestart, from: .restartIssued) { $0.phaseSince = since; change(&$0) }
        _ = await deployment.slot(.release(reason), batch, release.baseSHA, project)
    }

    func restartWithdrawn(_ restart: AutonomousRestart) async {
        if release?.revertNonce == restart.bootNonce { watchdog.discard(restart.bootNonce); return await escalate("restart_withdrawn") }
        if release?.bootNonce == restart.bootNonce { await backToWindow("restart_withdrawn") }
    }
    /// The watchdog was not started. The same build waits for another moment under a new nonce, once; false when it is not from the pool.
    func retryInstallation(_ nonce: String) async -> Bool {
        if release == nil { await reload() }
        guard let release, release.bootNonce == nonce, release.phase == .restartIssued else { return false }
        let new = UUID().uuidString, attempts = (release.installAttempts ?? 0) + 1
        guard attempts < AutonomyBacklogExecutor.maximumInstallAttempts, await model.stopWatchdogJob(nonce), watchdog.restage(nonce, as: new) else {
            await restartTakenBack(nonce, isBuildAtFault: false)
            return true
        }
        await backToWindow("install_failed") { $0.bootNonce = new; $0.installAttempts = attempts }
        return true
    }
    /// The build did not stay. `isBuildAtFault` is false when it never ran.
    func restartTakenBack(_ nonce: String, isBuildAtFault: Bool) async {
        if release == nil { await reload() }
        guard let release else { return }
        if release.revertNonce == nonce { return await escalate("rollback_failed") }
        guard release.bootNonce == nonce, [.stagedAwaitingRestart, .restartIssued].contains(release.phase) else { return }
        // The watchdog has already brought the previous build back, which was the one way back.
        if isBuildAtFault { return await settleFailure("watchdog_rolled_back") }
        guard await mayTry("batch-pool-install", BatchRelease.digest(members), limit: AutonomyBacklogExecutor.maximumInstallAttempts) else {
            for entry in members { await leave(entry, .needsAttention, code: "restart_failed") }
            return await close()
        }
        await returnToPool("restart_failed")
    }

    // MARK: - Observation

    func deploymentHealthy(_ nonce: String) async {
        if release == nil { await reload() }
        guard let release else { return }
        if release.revertNonce == nonce { return await settleFailure(release.failureCode ?? "not_working") }
        guard release.bootNonce == nonce, release.phase == .restartIssued else { return }
        await beginSoak(healthyAt: clock())
    }
    private func beginSoak(healthyAt: Date) async {
        guard let nonce = release?.bootNonce, let phase = release?.phase, await advance(to: .soak, from: phase, { $0.healthyAt = $0.healthyAt ?? healthyAt }) else { return }
        for member in members { await move(member.entryID, to: .soak) }
        await deployment.noteProviders(before: nonce, healthyAt: healthyAt)
        soakTask?.cancel()
        let end = clock().addingTimeInterval(executor.soak)
        soakTask = Task { [weak self] in
            while let left = self.map({ end.timeIntervalSince($0.clock()) }), left > 0 {
                guard let look = self?.soakLook else { return }
                do { try await Task.sleep(for: .seconds(min(look, left)), clock: .continuous) } catch { return }
                // A task of its own: a failure ends this one.
                if let code = await self?.soakTrouble(isOver: false) { Task { await self?.rollBack(code) }; return }
            }
            guard !Task.isCancelled else { return }
            await self?.finishSoak()
        }
    }
    /// The code of what speaks against the build. Keeps the release slot on the way.
    func soakTrouble(isOver: Bool) async -> String? {
        await intake.settle()
        guard let release, release.phase == .soak, let nonce = release.bootNonce, let healthyAt = release.healthyAt else { return nil }
        let observed = deployment.observed(nonce, healthyAt: healthyAt, host: executor.hostProject, isSoakOver: isOver)
        if let code = deployment.blamedIncident(observed) { return code }
        if isOver { return await deployment.worksWithoutTurns(observed) ? nil : "not_working" }
        _ = await holdSlot(release)
        return nil
    }
    private enum SlotHold { case kept, displaced, unusable }
    private func holdSlot(_ release: BatchRelease) async -> SlotHold {
        guard let batch = release.batchID, let project = model.project(release.projectID) else { return .displaced }
        switch await deployment.slot(.renew, batch, release.baseSHA, project) {
        case .done, .unsupported, .failed: return .kept
        case .displaced, .unusable: break
        }
        return switch await deployment.slot(.claim, batch, release.baseSHA, project) {
        case .done: .kept
        case .unusable: .unusable
        case .displaced, .failed, .unsupported: .displaced
        }
    }
    private func finishSoak() async {
        let trouble = await soakTrouble(isOver: true)
        guard !Task.isCancelled, !isStopping, let release, release.phase == .soak else { return }
        if let trouble { Task { await rollBack(trouble) }; return }
        await advance(to: .publishing, from: .soak)
        reconcile()
    }

    // MARK: - Way back

    /// The one restart back into the build from before.
    func rollBack(_ code: String) async {
        soakTask?.cancel()
        guard let release, release.phase == .soak, let nonce = release.bootNonce, let batch = release.batchID else { return }
        AppLog.lifecycle.error("Release pool: the build does not work: \(code, privacy: .public)")
        guard await advance(to: .rollingBack, from: .soak, { $0.failureCode = code }) else { return }
        guard !model.restartRequested, await deployment.mayRestart(trainBatch: batch, rollsBack: true), let previous = await deployment.stagePreviousBuild(before: nonce) else {
            return await escalate(code)
        }
        guard await advance(to: .rollingBack, from: .rollingBack, { $0.revertNonce = previous.bootNonce }),
              model.requestAutonomousWatchdogRestart?(.init(bootNonce: previous.bootNonce, incidentID: nil, batchID: batch, treeSHA: release.treeSHA, bundleSHA256: previous.bundleSHA256)) == true else {
            watchdog.discard(previous.bootNonce)
            return await escalate(code)
        }
    }
    /// The build does not work and the one from before cannot come back by itself.
    private func escalate(_ code: String) async {
        guard let release, let project = model.project(release.projectID) else { return }
        let left = members
        await executor.tripBreaker("batch_pool_escalated", runID: nil, projectID: project.id)
        await discard(nil, release.batchID, "escalated", project, trainState: "escalated")
        for entry in left { await move(entry.entryID, to: .needsAttention, detail: code) }
        let key = Self.escalatedEpisodeKey(release.id)
        await attach(key, to: left.map(\.entryID))
        await close()
        await tell(key, kind: .batchFailure, AutonomyBacklogExecutor.trainEscalatedTitle(), AutonomyBacklogExecutor.trainEscalatedDetail(left.map(\.title)),
                   tone: .critical, needsAttention: true)
    }
    /// The previous build runs again. The entries that the trouble points to are kept out with these commits; each other one gets one more
    /// batch by itself.
    private func settleFailure(_ code: String) async {
        guard let release, let project = model.project(release.projectID) else { return }
        model.assistantEngine.noteRampDisqualifier(at: clock())
        await intake.settle()
        let since = release.healthyAt ?? release.phaseSince, words = AutonomyDeploymentCoordinator.words(of: intake.incidents, since: since)
        var named: Set<UUID> = [], app: Set<UUID> = []
        for entry in members {
            let base = (try? await AutonomyGit.text(["merge-base", entry.releaseHeadSHA, release.baseSHA], in: project.path)) ?? entry.baseSHA
            let files = (try? await AutonomyGit.changedFiles(from: base, to: entry.releaseHeadSHA, in: project.path)) ?? []
            if AutonomyDeploymentCoordinator.names(words, anyOf: files) { named.insert(entry.entryID) }
            if files.isEmpty || files.contains(where: RunningBuild.isAppCode) { app.insert(entry.entryID) }
        }
        // Another build of the last minutes may have caused it as well; then only a name in the trouble counts.
        let isAmbiguous = await deployment.attributionWindowDeploymentNonces(including: release.bootNonce).count > 1
        let suspects = named.isEmpty ? isAmbiguous ? [] : app : named
        let left = members
        await discard(nil, release.batchID, "reverted", project, trainState: "reverted")
        var waiting = 0
        for entry in left {
            if suspects.contains(entry.entryID) { await leave(entry, .reverted, code: "reverted_" + code, isRolledBack: true) }
            else if await mayTry("batch-pool-innocent", BatchPoolEntry.breakerKey(ownerID: entry.ownerID, pinnedHeadSHA: entry.pinnedHeadSHA)) {
                if await move(entry.entryID, to: .ready, detail: "retry_after_revert") { waiting += 1 }
            } else { await leave(entry, .needsAttention, code: "retry_spent") }
        }
        let key = Self.revertedEpisodeKey(release.id)
        await attach(key, to: left.map(\.entryID))
        await close()
        let suspected = left.filter { suspects.contains($0.entryID) }, titles = suspected.map(\.title).joined(separator: ", ")
        if let suspect = suspected.first(where: { $0.sourceKind != .backlogAuto }), model.assistantObservesProject(project.id) {
            await model.assistantEngine.enqueue(.init(
                episodeKey: AssistantEpisodeKey.batchReverted(releaseID: release.id), projectID: project.id, trigger: .watchdogRollback, occurredAt: clock(), title: titles,
                details: "Code: " + code,
                recovery: .init(subject: "batch-reverted:" + release.id.uuidString, attemptCount: 0, recursionDepth: 0, isSameFailureFingerprint: false,
                                isCodesignFailure: AssistantRecoveryPolicy.isCodesignFailure(code: code, detail: nil), isPostRollback: true, previousAttemptSHA: suspect.pinnedHeadSHA)))
        }
        await tell(key, kind: .batchFailure, L10n.text("Общая сборка откачена", "The common build was taken back"),
                   L10n.text("Код: \(code). Под подозрением: \(titles.isEmpty ? "неясно" : titles). Ещё одну попытку получат: \(waiting).",
                             "Code: \(code). Suspected: \(titles.isEmpty ? "unclear" : titles). Entries that get one more try: \(waiting)."), needsAttention: true)
        reconcile()
    }

    // MARK: - Publication

    private func publish(_ release: BatchRelease, _ project: Project) async {
        guard let batch = release.batchID, let hash = release.bundleSHA256, let integrity = release.gitIntegrity else { return await leaveUnpublished(members, "batch_missing") }
        let earlier = await deployment.publishedCommit(batch, repository: project.path, remoteMain: executor.remoteMain)
        if let commit = earlier.commit { return await finish(commits(of: release, project, else: commit), project) }
        let isLate = clock().timeIntervalSince(release.phaseSince) >= Self.publishLimit
        guard AutonomyVerificationRunner.attemptedCommit(batch, repository: project.path) == nil else {
            // Never a second push while the first may have arrived.
            if earlier.known || isLate { await leaveUnpublished(members, earlier.known ? "push_not_confirmed" : "push_uncertain") }
            return
        }
        switch await drift(release, project) {
        case .none: break
        case .unknown:
            if isLate { await leaveUnpublished(members, "remote_unreachable") }
            return
        case .withoutAppCode: return await publishAgainOnMovedBase(members, project)
        case .appCode: return await recombine(project, isInstalled: true)
        }
        guard await executor.runningBundleSHA256() == hash else { return await leaveUnpublished(members, "bundle_not_running") }
        switch await holdSlot(release) {
        case .kept: break
        case .displaced where !isLate: return
        case .displaced, .unusable: return await returnToPool("slot_displaced")
        }
        let candidates = members.map { AutonomyCandidate(incidentID: $0.entryID, baseSHA: release.baseSHA, tree: release.treeSHA, title: $0.title) }
        guard let first = candidates.first, !isStopping else { return }
        await record(batch, project)
        do {
            let shipped = try await candidates.count == 1
                ? [first.incidentID: runner.publish(first, batchID: batch, bundleSHA256: hash, gitIntegrity: integrity)]
                : runner.publishTrain(candidates, trainID: release.trainID, batchID: batch, bundleSHA256: hash, gitIntegrity: integrity)
            await finish(shipped, project)
        } catch {
            AppLog.lifecycle.error("Release pool: not published: \((error as? AutonomyVerificationFailure)?.code ?? "failed", privacy: .public)")
            // The next look asks the remote about a push, and repeats what ended before one.
            if AutonomyVerificationRunner.attemptedCommit(batch, repository: project.path) != nil { needsAnotherPass = true } else if isLate {
                await leaveUnpublished(members, (error as? AutonomyVerificationFailure)?.code ?? "failed")
            }
        }
    }
    private func record(_ batch: String, _ project: Project) async {
        await model.recordAutonomyDecision(tool: "batch_pool_publish", target: batch, decision: .allowed, outcome: nil, reason: "autonomyAutoPublishAllowed", requestID: release?.id.uuidString,
                                           projectID: project.id, chatID: nil)
    }
    /// Each task of a train has a commit of its own.
    private func commits(of release: BatchRelease, _ project: Project, else commit: String) -> [UUID: String] {
        let tasks = VerificationQueueIO.readStatus(projectPath: project.path).status?.tasks ?? []
        return Dictionary(uniqueKeysWithValues: release.entryIDs.map { id in
            (id, tasks.first { $0.id == AutonomyVerificationRunner.trainTask(release.trainID, id) && $0.batch_id == release.batchID }?.commit ?? commit)
        })
    }
    private func finish(_ commits: [UUID: String], _ project: Project) async {
        guard let release else { return }
        if let batch = release.batchID { _ = await deployment.slot(.release("published"), batch, release.baseSHA, project) }
        for member in members { if let commit = commits[member.entryID] { await ship(member, commit) } else { await move(member.entryID, to: .needsAttention, detail: "commit_missing") } }
        await close()
        needsAnotherPass = true
    }
    /// The build is installed and stays; the user decides about its publication.
    private func leaveUnpublished(_ entries: [BatchPoolEntry], _ code: String) async {
        guard let release, let project = model.project(release.projectID) else { return }
        if let batch = release.batchID { _ = await deployment.slot(.release("installedUnpublished"), batch, release.baseSHA, project) }
        for entry in entries { await move(entry.entryID, to: .installedUnpublished, bundleSHA256: release.bundleSHA256, detail: code) }
        let key = Self.unpublishedEpisodeKey(release.id)
        await attach(key, to: entries.map(\.entryID))
        await close()
        guard !entries.isEmpty else { return }
        await tell(key, kind: .batchFailure, L10n.text("Изменения установлены, но не опубликованы", "Changes are installed but not published"),
                   L10n.text("Код: \(code). ", "Code: \(code). ") + entries.map(\.title).joined(separator: ", "), needsAttention: true)
    }
    /// Publishes entries that already run in the app without another restart: the queue's batch holds another base or more entries.
    private func publishAgainOnMovedBase(_ entries: [BatchPoolEntry], _ project: Project) async {
        guard let release else { return }
        if release.phase != .publishing { await advance(to: .publishing, from: release.phase) }
        await discard(nil, release.batchID, "published_without_restart", project)
        let left = await publishInTurn(entries, project)
        if left.isEmpty { await close() } else { await leaveUnpublished(left, "not_published") }
        needsAnotherPass = true
    }

    /// Tests the entries together, then publishes one after another, because the queue puts only changes with a live check into one batch.
    /// Returns the ones that did not go out.
    func publishInTurn(_ entries: [BatchPoolEntry], _ project: Project) async -> [BatchPoolEntry] {
        var left = entries
        do {
            let base = try await currentBase(project), batchID = release?.trainID ?? "fast-lane", stack = await compose(entries, on: base, project, batchID: batchID)
            guard !stack.isEmpty else { return left.filter { entry($0.entryID)?.status.isIntegrating == true } }
            let result = try await runner.verifyStack(stack.map(\.candidate), in: project.path)
            for member in stack { if let failure = result.failed[member.entry.entryID] { await leave(member.entry, .failed, code: failure.code, failure: failure) } }
            for member in stack where result.failed[member.entry.entryID] == nil {
                let id = member.entry.entryID, tip = try await currentBase(project)
                guard let next = await review(self.entry(id) ?? member.entry, on: tip, project, batchID: batchID) else { continue }
                let integrity = try AutonomyGit.integrity(of: project.path), batch = try await runner.buildBranch(next.candidate)
                guard !isStopping else { return left }
                await record(batch, project)
                let commit: String
                do { commit = try await runner.publishBranch(next.candidate, batchID: batch, gitIntegrity: integrity) } catch {
                    guard let attempt = AutonomyVerificationRunner.attemptedCommit(batch, repository: project.path) else { throw error }
                    guard attempt.confirmed else {
                        // The push may have arrived, so nothing repeats it.
                        await leave(next.entry, .needsAttention, code: "push_uncertain")
                        left.removeAll { $0.entryID == id }
                        return left
                    }
                    commit = attempt.commit
                }
                await ship(next.entry, commit)
                left.removeAll { $0.entryID == id }
            }
        } catch { AppLog.lifecycle.error("Release pool: publication without a restart ended: \((error as? AutonomyVerificationFailure)?.code ?? "failed", privacy: .public)") }
        return left.filter { entry($0.entryID)?.status.isIntegrating == true }
    }
    /// Changes without a file of the app: no restart, so they go out as soon as no build waits for its publication on the same `main`.
    private func publishFastLane(_ project: Project) async {
        let ready = entries.filter { $0.status == .ready && $0.fastLane && !$0.needsManualLive }
        guard !ready.isEmpty, deployment.fastLaneDeferral(projectID: project.id, branch: "main") == nil, await executor.canStartHeavyWork(weight: 1) else { return }
        let owner = AutonomyDeploymentCoordinator.Owner.batchPool(batchID: "fast-lane", entryIDs: ready.map(\.entryID))
        guard deployment.claimBuild(owner) else { return }
        defer { deployment.releaseBuild(owner) }
        for entry in ready { await move(entry.entryID, to: .building) }
        let taken = ready.compactMap { entry($0.entryID) }.filter { $0.status == .building }
        for entry in await publishInTurn(taken, project) where !isStopping {
            // A busy queue passes; three tries that all end without a push do not.
            if await mayTry("batch-pool-fast-lane", entry.entryID.uuidString, limit: 3) { await move(entry.entryID, to: .ready, detail: "retry") } else {
                await leave(entry, .needsAttention, code: "not_published")
            }
        }
    }

    // MARK: - After a restart

    /// Settles what the last end of the app cut off. No step is repeated whose effect is unknown.
    func recover() async {
        await reload()
        await integrator.removeLeftovers()
        guard let project else { return }
        // A fast-lane entry has no batch; whether its push arrived is not known.
        for entry in entries where entry.status == .building && release?.entryIDs.contains(entry.entryID) != true {
            await leave(entry, .needsAttention, code: "interrupted")
        }
        guard let release else { return }
        switch release.phase {
        case .restartIssued:
            // This start is the one that the watchdog watches; `deploymentHealthy` follows.
            guard let nonce = release.bootNonce, model.autonomyWatchdog.boot?.nonce != nonce else { return }
            guard let deployment = (try? await intake.ledger.deployment(nonce)) ?? nil else { return await backToWindow("restart_not_begun") }
            switch deployment.state {
            case .restartIssued: return
            case .healthy, .cleanQuit:
                guard await executor.runningBundleSHA256() == release.bundleSHA256 else { return await settleFailure("not_running") }
                await beginSoak(healthyAt: deployment.updated)
            case .aborted, .unknown: await restartTakenBack(nonce, isBuildAtFault: false)
            case .rolledBack: await settleFailure("watchdog_rolled_back")
            }
        case .soak, .awaitingManualLive:
            guard await executor.runningBundleSHA256() == release.bundleSHA256 else { return await leaveUnpublished(members, "bundle_not_running") }
            if let trouble = await soakTrouble(isOver: false) { return await rollBack(trouble) }
            // The build must run quietly in one piece.
            await beginSoak(healthyAt: release.healthyAt ?? clock())
        case .rollingBack:
            let revert = if let nonce = release.revertNonce { (try? await intake.ledger.deployment(nonce)) ?? nil } else { AutonomyDeployment?.none }
            if revert?.state == .healthy { await settleFailure(release.failureCode ?? "not_working") }
            else if revert?.state != .restartIssued, model.autonomyWatchdog.boot?.nonce != release.revertNonce || release.revertNonce == nil { await escalate(release.failureCode ?? "not_working") }
        case .verifying, .building, .waitingForQueue, .stagedAwaitingRestart, .publishing, .unknown: _ = project
        }
    }
}
