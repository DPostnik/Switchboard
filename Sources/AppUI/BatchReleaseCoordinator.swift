import AppCore
import Foundation

/// Releases the parked branches of the project that this app is built from: combined tests, one signed build, one restart, observation,
/// and one commit for each entry. It has no way of its own to a new build: `AutonomyDeploymentCoordinator` decides who holds the lane,
/// and a serious repair always goes first. Every step is stored, so the next start of the app goes on with it.
@MainActor final class BatchReleaseCoordinator {
    // Tests shorten these.
    var queueRetry: TimeInterval = 30, remoteRetry: TimeInterval = 300, soakLook: TimeInterval = 15, bootSettleDelay: Duration = .seconds(15)
    var clock: () -> Date = { Date() }
    static let queueWaitLimit: TimeInterval = 60 * 60, manualLiveLimit: TimeInterval = 30 * 60, publishLimit: TimeInterval = 45 * 60, planWaitLimit: TimeInterval = 60 * 60

    private unowned let model: WorkspaceModel
    /// The batch under way and the entries of its project, as the ledger has them.
    private(set) var release: BatchRelease?
    private(set) var entries: [BatchPoolEntry] = []
    private var schedule: Task<Void, Never>?, passTask: Task<Void, Never>?, soakTask: Task<Void, Never>?, wakeTask: Task<Void, Never>?
    private var needsAnotherPass = false, isReady = false, isStopping = false
    private var ownRunner: AutonomyVerificationRunner?

    init(model: WorkspaceModel) { self.model = model }
    deinit { schedule?.cancel(); passTask?.cancel(); soakTask?.cancel(); wakeTask?.cancel() }

    private var deployment: AutonomyDeploymentCoordinator { model.autonomyDeployment }
    private var executor: AutonomyBacklogExecutor { model.autonomyBacklogExecutor }
    private var intake: AutonomyIncidentIntake { model.autonomyIntake }
    private var watchdog: AutonomyWatchdog { model.autonomyWatchdog.watchdog }
    private var project: Project? { executor.hostProject.flatMap { model.project($0) }.flatMap { $0.isRemoved ? nil : $0 } }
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
        case .awaitingManualLive: (release?.phaseSince ?? now).addingTimeInterval(Self.manualLiveLimit)
        default: now.addingTimeInterval(AutonomyDeployment.recoveryLimit)
        }
    }
    /// Until when new autonomous work waits for the restart. The build stays staged after that.
    var drainDeadline: Date? {
        guard let release, release.phase == .stagedAwaitingRestart, deployment.watchdogStatus() == .current else { return nil }
        return release.phaseSince.addingTimeInterval(deployment.backlogDrain)
    }
    /// Branches of chats or plans wait, so a verified run of the backlog shares their build and restart.
    func takesBacklogRuns(of projectID: UUID) -> Bool {
        isReady && projectID == executor.hostProject && entries.contains { ($0.status == .ready || $0.status == .waitingForQueue) && $0.sourceKind != .backlogAuto }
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
        passTask?.cancel()
        await passTask?.value
    }
    /// Safe to call at any event; one look runs at a time.
    func reconcile() {
        guard isReady, !isStopping, !model.shuttingDown else { return }
        guard passTask == nil else { needsAnotherPass = true; return }
        passTask = Task { [weak self] in
            await self?.pass()
            guard let self else { return }
            self.passTask = nil
            if self.needsAnotherPass, !Task.isCancelled { self.needsAnotherPass = false; self.reconcile() }
        }
    }
    /// No look is under way.
    var isSettled: Bool { isReady && passTask == nil }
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
        if let stored = try? await ledger.batchPoolEntries(projectID: project.id) { entries = stored }
        release = (try? await ledger.batchRelease(projectID: project.id)) ?? nil
    }
    private func entry(_ id: UUID) -> BatchPoolEntry? { entries.first { $0.entryID == id } }
    private var members: [BatchPoolEntry] { release?.entryIDs.compactMap(entry) ?? [] }

    /// The only way the batch changes. False when it is no longer in the phase that the caller saw, or could not be stored.
    @discardableResult private func advance(to phase: BatchReleasePhase, from seen: BatchReleasePhase, _ change: (inout BatchRelease) -> Void = { _ in }) async -> Bool {
        guard var new = release, new.phase == seen else { return false }
        if phase != seen { new.phaseSince = clock(); new.isWaitTold = nil }
        new.phase = phase
        change(&new)
        return await store(new)
    }
    private func store(_ new: BatchRelease) async -> Bool {
        let old = release
        // Seen at once by everyone who asks for the lane.
        release = new
        guard await intake.commit({ try await $0.saveBatchRelease(new) }) != nil else { release = old; return false }
        return true
    }
    private func close() async {
        guard let project = release?.projectID else { return }
        soakTask?.cancel(); soakTask = nil
        release = nil
        _ = await intake.commit { try await $0.removeBatchRelease(projectID: project) }
    }
    @discardableResult private func move(_ id: UUID, to status: BatchPoolStatus, batchID: String? = nil, bootNonce: String? = nil, detail: String? = nil) async -> Bool {
        guard let old = entry(id)?.status, old != status else { return false }
        let moved = await intake.commit { try await $0.updateBatchPoolStatus(id, from: old, to: status, batchID: batchID, bootNonce: bootNonce, detail: detail) } == true
        await refresh(id)
        if moved, let entry = entry(id) { await executor.followPoolEntry(entry) }
        return moved
    }
    private func refresh(_ id: UUID) async {
        guard let index = entries.firstIndex(where: { $0.entryID == id }), let stored = try? await intake.ledger.batchPoolEntry(id) else { return }
        entries[index] = stored
    }
    private func ship(_ entry: BatchPoolEntry, _ commit: String) async {
        let id = entry.entryID, patch = entry.patchID
        guard await intake.commit({ try await $0.recordBatchPoolShipped(id, shippedSHA: commit, patchID: patch) }) == true else { return }
        await refresh(id)
        AppLog.lifecycle.notice("Release pool: \(entry.pinnedHeadSHA, privacy: .public) is \(commit, privacy: .public) on main")
        if let stored = self.entry(id) { await executor.followPoolEntry(stored) }
        model.poolEntryShipped(entry, commit: commit)
    }
    private func mayTry(_ kind: String, _ fingerprint: String, limit: Int = 1) async -> Bool {
        await intake.commit { try await $0.consumeAttempt(kind, fingerprint: fingerprint, limit: limit) } == true
    }

    // MARK: - One look

    private func pass() async {
        await reload()
        await model.settleBatchPublishWaits(limit: Self.planWaitLimit, now: clock())
        guard let project, !isStopping, !model.shuttingDown, !model.restartRequested else { return }
        if let release, release.phase != .waitingForQueue { return await follow(release, project) }
        let isOpen = model.state.autonomyCircuitBreaker?.isOpen != true && Set(project.accessPresets ?? []).isSuperset(of: ["github", "apple-signing"])
        guard isOpen else { return }
        if release == nil { await publishFastLane(project) }
        let waiting = pending
        guard !waiting.isEmpty else {
            // Every entry of a waiting batch was taken back.
            if release != nil { await close() }
            return
        }
        guard release != nil || isDue(waiting) else {
            if let oldest = waiting.map(\.createdAt).min() { lookAgain(at: oldest.addingTimeInterval(model.state.resolvedAutonomyDeploymentTiming.batchFlushMaxAgeSeconds)) }
            return
        }
        await build(waiting, project)
    }
    /// What waits for a build. A change that needs the user's look boards a batch even when no file of the app is in it.
    private var pending: [BatchPoolEntry] { entries.filter { ($0.status == .ready || $0.status == .waitingForQueue) && !($0.fastLane && !$0.needsManualLive) } }
    /// Enough entries, or one that has waited long enough. Nobody has to be away for the build itself.
    private func isDue(_ waiting: [BatchPoolEntry]) -> Bool {
        let timing = model.state.resolvedAutonomyDeploymentTiming
        return waiting.count >= timing.batchFlushThreshold || waiting.contains { clock().timeIntervalSince($0.createdAt) >= timing.batchFlushMaxAgeSeconds }
    }

    private func follow(_ release: BatchRelease, _ project: Project) async {
        switch release.phase {
        // Only a pass builds, so an earlier start of the app left this one.
        case .verifying, .building: await returnToPool("build_interrupted")
        case .stagedAwaitingRestart: await openWindow(release, project)
        case .restartIssued, .soak, .rollingBack, .waitingForQueue: break
        case .awaitingManualLive:
            if clock().timeIntervalSince(release.phaseSince) >= Self.manualLiveLimit { await publishWithoutManualTail(release, project) }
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
    private func review(_ entry: BatchPoolEntry, on tip: String, _ project: Project) async -> Member? {
        let path = project.path, id = entry.entryID
        if entry.sourceKind == .backlogAuto, !executor.mayReleasePooled(entry) {
            await move(id, to: .withdrawn, detail: "run_changed")
            return nil
        }
        let found: BatchPoolCandidate
        do throws(BatchPoolCandidate.Refusal) {
            let base = try await BatchPoolCandidate.commit(["merge-base", entry.pinnedHeadSHA, tip], in: path)
            found = try await BatchPoolCandidate.inspect(head: entry.pinnedHeadSHA, base: base, in: path)
        } catch {
            await leave(entry, .needsAttention, code: error == .nothingToPark ? "nothing_to_release" : "refused_files")
            return nil
        }
        let needsManualLive = entry.needsManualLive || found.needsManualLive(try? executor.protectedList(project)) && entry.sourceKind != .backlogAuto
            || !entry.fastLane && deployment.watchdogStatus() != .current
        // A change that hid files of the app must not go out without a restart.
        guard !entry.fastLane || !found.files.contains(where: RunningBuild.isAppCode) else {
            await leave(entry, .needsAttention, code: "base_was_moved")
            return nil
        }
        let patch = found.patchID
        guard await intake.commit({ try await $0.noteBatchPoolReview(id, needsManualLive: needsManualLive, patchID: patch) }) != nil else { return nil }
        await refresh(id)
        guard let tree = try? await AutonomyGit.rebase(entry.pinnedHeadSHA, from: found.baseSHA, onto: tip, in: path), let stored = self.entry(id) else {
            await leave(entry, .conflict, code: "merge_conflict")
            return nil
        }
        return Member(entry: stored, candidate: .init(incidentID: id, baseSHA: tip, tree: tree, title: entry.title))
    }
    /// The entries that fit on `tip` together, the ones that need the user's look last. A conflict takes only its own entry out.
    private func compose(_ waiting: [BatchPoolEntry], on tip: String, _ project: Project) async -> [Member] {
        var reviewed: [Member] = []
        for entry in waiting { if let member = await review(entry, on: tip, project) { reviewed.append(member) } }
        var stack: [Member] = []
        for member in reviewed.filter({ !$0.entry.needsManualLive }) + reviewed.filter(\.entry.needsManualLive) where stack.count < model.hostResources.maxBatchSize {
            if (try? await AutonomyGit.stack((stack + [member]).map(\.candidate), in: project.path)) != nil { stack.append(member) } else {
                await leave(member.entry, .conflict, code: "merge_conflict")
            }
        }
        return stack
    }
    /// Ends the way of an entry and tells its author why. A run of the backlog goes on by itself.
    private func leave(_ entry: BatchPoolEntry, _ status: BatchPoolStatus, code: String) async {
        guard await move(entry.entryID, to: status, detail: code) else { return }
        AppLog.lifecycle.notice("Release pool: \(entry.pinnedHeadSHA, privacy: .public) is out: \(code, privacy: .public)")
        guard entry.sourceKind != .backlogAuto, !model.wakePoolAuthor(entry, code: code) else { return }
        await tell("batch-pool-entry:" + entry.entryID.uuidString, L10n.text("Ветка «\(entry.title)» не вошла в выпуск", "The branch \"\(entry.title)\" was not released"),
                   L10n.text("Код: \(code). Чат ветки недоступен.", "Code: \(code). The chat of the branch is not available."), needsAttention: true)
    }
    private func tell(_ key: String, _ title: String, _ detail: String, tone: OverviewAutonomyEvent.Tone = .warning, needsAttention: Bool = false) async {
        _ = await intake.recordOverviewEvent(.init(episodeKey: key, kind: .queueBlocked, tone: tone, title: title, detail: detail, projectID: project?.id, chatID: nil,
                                                   needsAttention: needsAttention, createdAt: clock()))
        model.refreshDockBadge()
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
        let owner = Self.owner(of: new)
        guard await executor.canStartHeavyWork(weight: model.hostResources.fullAppBuildSlotWeight), deployment.claimBuild(owner) else { return }
        defer { deployment.releaseBuild(owner) }
        do {
            let base = try await currentBase(project)
            // The user may have installed a build that has more than `main`; this one would take that away.
            guard let running = executor.runningCommit(), await RunningBuild.isContained(commit: running, in: base, repository: project.path) else { throw AutonomyVerificationFailure.queueBusy }
            var stack = await compose(waiting, on: base, project)
            guard !stack.isEmpty else { return await close() }
            new.baseSHA = base; new.entryIDs = stack.map(\.entry.entryID)
            guard await store(new) else { return }
            for member in stack { await move(member.entry.entryID, to: .building) }

            // V1: without network and keys.
            var tree = try await AutonomyGit.stack(stack.map(\.candidate), in: project.path)
            if tree != new.testedTree {
                let result = try await runner.verifyStack(stack.map(\.candidate), in: project.path)
                let isBaseSuspect = result.failed.count > 1 && result.passed.isEmpty
                for member in stack { if let code = result.failed[member.entry.entryID] {
                    await leave(member.entry, isBaseSuspect ? .needsAttention : .failed, code: isBaseSuspect ? "every_change_failed" : code)
                } }
                stack.removeAll { result.failed[$0.entry.entryID] != nil }
                guard !stack.isEmpty else { return await close() }
                if !result.isProven { await requireManualLive(stack.map(\.entry)) }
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
            for id in ids { await move(id, to: .stagedAwaitingRestart, batchID: staged.batchID, bootNonce: staged.bootNonce) }
            // Until the quiet moment comes, the queue belongs to the batches of the user's chats.
            _ = await deployment.slot(.release("awaiting_window"), staged.batchID, base, project)
            needsAnotherPass = true
        } catch { await buildFailed(error, new, project) }
    }
    private func requireManualLive(_ entries: [BatchPoolEntry]) async {
        for entry in entries where !entry.needsManualLive {
            let id = entry.entryID
            _ = await intake.commit { try await $0.noteBatchPoolReview(id, needsManualLive: true, patchID: nil) }
            await refresh(id)
        }
    }
    /// Nothing was installed. A busy queue or a moved base may pass; any other failure gets a second try, then the user decides.
    private func buildFailed(_ error: any Error, _ attempted: BatchRelease, _ project: Project) async {
        let failure = error as? AutonomyVerificationFailure, building = release?.id == attempted.id ? members : attempted.entryIDs.compactMap(entry)
        let left = building.filter { [.ready, .waitingForQueue, .building].contains($0.status) }
        AppLog.lifecycle.error("Release pool: the build ended: \(failure?.code ?? "failed", privacy: .public)")
        // After the end of the app nothing is stored; the next start returns the entries.
        guard !isStopping else { return }
        guard !left.isEmpty else { return await close() }
        if case .commandFailed = failure, left.count == 1 {
            await leave(left[0], .failed, code: "build_failed")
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
        AppLog.lifecycle.notice("Release pool: the build is discarded: \(reason, privacy: .public)")
        if release.phase == .building { await runner.discardTrain(release.trainID, state: "cancelled") }
        await discard(release.bootNonce, release.batchID, reason, project)
        for member in members { await move(member.entryID, to: .ready, detail: reason) }
        await close()
        needsAnotherPass = true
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
        if isOverdue, isDue(new), BatchRelease.digest(members + new) != release.poolDigest { return await returnToPool("pool_changed") }
        guard deployment.watchdogStatus() == .current else {
            // Nothing could take a bad build back, so the user looks at every change, and at the watchdog first.
            await requireManualLive(members)
            if release.isWaitTold != true {
                await advance(to: .stagedAwaitingRestart, from: .stagedAwaitingRestart) { $0.isWaitTold = true }
                await tell("batch-pool-watchdog:" + release.id.uuidString, L10n.text("Общая сборка готова, но нужен Watchdog", "The common build is ready but needs the watchdog"),
                           L10n.text("Установи или обнови Watchdog в Настройках. После перезапуска изменения подождут твоей проверки.",
                                     "Install or update the watchdog in Settings. After the restart the changes wait for your check."), needsAttention: true)
            }
            return
        }
        if isOverdue, release.isWaitTold != true {
            await advance(to: .stagedAwaitingRestart, from: .stagedAwaitingRestart) { $0.isWaitTold = true }
            let blocker = model.restartBlockers.first.map { L10n.text(" Сейчас мешает: \($0).", " Blocked now by: \($0).") } ?? ""
            await tell("batch-pool-window:" + release.id.uuidString, L10n.text("Сборка готова и ждёт перезапуск", "The build is ready and waits for a restart"),
                       L10n.text("Веток: \(release.entryIDs.count).", "Branches: \(release.entryIDs.count).") + blocker)
        }
        guard drift != .unknown, !deployment.isSeriousRepairPending, deployment.holder == Self.owner(of: release), isWindowOpen else { return }
        guard await deployment.mayRestart(trainBatch: batch, rollsBack: false) else { return await returnToPool("restart_spent") }
        switch await deployment.slot(.claim, batch, release.baseSHA, project) {
        case .done, .unsupported: break
        case .displaced, .failed: return
        case .unusable: return await returnToPool("slot_displaced")
        }
        // Stored first: the restart may follow at once.
        guard isWindowOpen, !isStopping, !Task.isCancelled, await advance(to: .restartIssued, from: .stagedAwaitingRestart) else {
            _ = await deployment.slot(.release("window_closed"), batch, release.baseSHA, project)
            return
        }
        let restart = AutonomousRestart(bootNonce: nonce, incidentID: nil, batchID: batch, treeSHA: release.treeSHA, bundleSHA256: hash, backlogItemKey: release.deploymentKey)
        guard model.requestAutonomousWatchdogRestart?(restart) == true else { return await backToWindow("restart_refused") }
    }
    private var isWindowOpen: Bool {
        executor.isQuiet && !model.restartRequested
            && executor.idleWindow.isOpen(now: clock(), lastActivityAt: model.userActivityClock.effectiveLastActivityAt(), readyForRestart: executor.readyForRestart())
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
    private func soakTrouble(isOver: Bool) async -> String? {
        await intake.settle()
        guard let release, release.phase == .soak || release.phase == .awaitingManualLive, let nonce = release.bootNonce, let healthyAt = release.healthyAt else { return nil }
        let observed = deployment.observed(nonce, healthyAt: healthyAt, host: executor.hostProject, isSoakOver: isOver)
        if let code = deployment.blamedIncident(observed) { return code }
        if isOver { return await deployment.worksWithoutTurns(observed) ? nil : "not_working" }
        _ = await keepsSlot(release)
        return nil
    }
    private func keepsSlot(_ release: BatchRelease) async -> Bool {
        guard let batch = release.batchID, let project = model.project(release.projectID) else { return false }
        switch await deployment.slot(.renew, batch, release.baseSHA, project) {
        case .done, .unsupported, .failed: return true
        case .displaced, .unusable: return await deployment.slot(.claim, batch, release.baseSHA, project) == .done
        }
    }
    private func finishSoak() async {
        let trouble = await soakTrouble(isOver: true)
        guard !Task.isCancelled, !isStopping, let release, release.phase == .soak else { return }
        if let trouble { Task { await rollBack(trouble) }; return }
        let manual = members.filter(\.needsManualLive)
        guard !manual.isEmpty else {
            await advance(to: .publishing, from: .soak)
            return reconcile()
        }
        await advance(to: .awaitingManualLive, from: .soak)
        for entry in manual { await move(entry.entryID, to: .awaitingManualLive) }
        // The hint is text of an agent: only for display.
        let list = manual.map { "- " + $0.title + ($0.verifyHint.map { ": " + $0 } ?? "") }.joined(separator: "\n")
        await tell("batch-pool-live:" + release.id.uuidString, L10n.text("Проверь изменения в новой сборке", "Check the changes in the new build"), list, needsAttention: true)
        lookAgain(at: clock().addingTimeInterval(Self.manualLiveLimit))
    }
    /// The user looked at every change that needed it.
    func confirmManualLive() async {
        guard release?.phase == .awaitingManualLive else { return }
        if let trouble = await soakTrouble(isOver: false) { return await rollBack(trouble) }
        guard await advance(to: .publishing, from: .awaitingManualLive), let release else { return }
        intake.resolveOverviewEvent(episodeKey: "batch-pool-live:" + release.id.uuidString)
        reconcile()
    }

    // MARK: - Way back

    /// The one restart back into the build from before.
    private func rollBack(_ code: String) async {
        soakTask?.cancel()
        guard let release, release.phase == .soak || release.phase == .awaitingManualLive, let nonce = release.bootNonce, let batch = release.batchID else { return }
        AppLog.lifecycle.error("Release pool: the build does not work: \(code, privacy: .public)")
        guard await advance(to: .rollingBack, from: release.phase, { $0.failureCode = code }) else { return }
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
        await close()
        await tell("batch-pool-escalated:" + release.id.uuidString, AutonomyBacklogExecutor.trainEscalatedTitle(), AutonomyBacklogExecutor.trainEscalatedDetail(left.map(\.title)),
                   tone: .critical, needsAttention: true)
    }
    /// The previous build runs again. The entries that the trouble points to are kept out with these commits; each other one gets one more
    /// batch by itself.
    private func settleFailure(_ code: String) async {
        guard let release, let project = model.project(release.projectID) else { return }
        await intake.settle()
        let since = release.healthyAt ?? release.phaseSince, words = AutonomyDeploymentCoordinator.words(of: intake.incidents, since: since)
        var named: Set<UUID> = [], app: Set<UUID> = []
        for entry in members {
            let base = (try? await AutonomyGit.text(["merge-base", entry.pinnedHeadSHA, release.baseSHA], in: project.path)) ?? entry.baseSHA
            let files = (try? await AutonomyGit.changedFiles(from: base, to: entry.pinnedHeadSHA, in: project.path)) ?? []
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
            if suspects.contains(entry.entryID) { await leave(entry, .reverted, code: "reverted_" + code) }
            else if await mayTry("batch-pool-innocent", BatchPoolEntry.breakerKey(ownerID: entry.ownerID, pinnedHeadSHA: entry.pinnedHeadSHA)) {
                if await move(entry.entryID, to: .ready, detail: "retry_after_revert") { waiting += 1 }
            } else { await leave(entry, .needsAttention, code: "retry_spent") }
        }
        await close()
        let titles = left.filter { suspects.contains($0.entryID) }.map(\.title).joined(separator: ", ")
        await tell("batch-pool-reverted:" + release.id.uuidString, L10n.text("Общая сборка откачена", "The common build was taken back"),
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
        guard await keepsSlot(release) else {
            if isLate { await leaveUnpublished(members, "slot_displaced") }
            return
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
        for entry in entries { await move(entry.entryID, to: .installedUnpublished, detail: code) }
        await close()
        guard !entries.isEmpty else { return }
        await tell("batch-pool-unpublished:" + release.id.uuidString, L10n.text("Изменения установлены, но не опубликованы", "Changes are installed but not published"),
                   L10n.text("Код: \(code). ", "Code: \(code). ") + entries.map(\.title).joined(separator: ", "), needsAttention: true)
    }
    /// Nobody confirmed the changes that need the user's look. They are last in the stack, so the ones before them go out without them.
    private func publishWithoutManualTail(_ release: BatchRelease, _ project: Project) async {
        if let trouble = await soakTrouble(isOver: true) { return await rollBack(trouble) }
        let manual = members.filter(\.needsManualLive), automatic = members.filter { !$0.needsManualLive }
        intake.resolveOverviewEvent(episodeKey: "batch-pool-live:" + release.id.uuidString)
        guard !automatic.isEmpty else { return await leaveUnpublished(manual, "live_check_timed_out") }
        for entry in manual { await move(entry.entryID, to: .installedUnpublished, detail: "live_check_timed_out") }
        await publishAgainOnMovedBase(automatic, project)
        await tell("batch-pool-unpublished:" + release.id.uuidString, L10n.text("Изменения установлены, но не опубликованы", "Changes are installed but not published"),
                   L10n.text("Их никто не проверил за 30 минут: ", "Nobody checked them within 30 minutes: ") + manual.map(\.title).joined(separator: ", "), needsAttention: true)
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
    private func publishInTurn(_ entries: [BatchPoolEntry], _ project: Project) async -> [BatchPoolEntry] {
        var left = entries
        do {
            let base = try await currentBase(project), stack = await compose(entries, on: base, project)
            guard !stack.isEmpty else { return left.filter { entry($0.entryID)?.status.isIntegrating == true } }
            let result = try await runner.verifyStack(stack.map(\.candidate), in: project.path)
            for member in stack where result.failed[member.entry.entryID] != nil { await leave(member.entry, .failed, code: result.failed[member.entry.entryID] ?? "tests_failed") }
            for member in stack where result.failed[member.entry.entryID] == nil {
                let id = member.entry.entryID, tip = try await currentBase(project)
                guard let next = await review(self.entry(id) ?? member.entry, on: tip, project) else { continue }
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
            if release.phase == .soak { await beginSoak(healthyAt: release.healthyAt ?? clock()) }
        case .rollingBack:
            let revert = if let nonce = release.revertNonce { (try? await intake.ledger.deployment(nonce)) ?? nil } else { AutonomyDeployment?.none }
            if revert?.state == .healthy { await settleFailure(release.failureCode ?? "not_working") }
            else if revert?.state != .restartIssued, model.autonomyWatchdog.boot?.nonce != release.revertNonce || release.revertNonce == nil { await escalate(release.failureCode ?? "not_working") }
        case .verifying, .building, .waitingForQueue, .stagedAwaitingRestart, .publishing, .unknown: _ = project
        }
    }
}
