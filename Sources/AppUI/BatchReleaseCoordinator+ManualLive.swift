import AppCore
import Foundation

/// The publication of changes that stayed installed because their own publication failed.
extension BatchReleaseCoordinator {
    enum PublishUnpublishedResult: Equatable, Sendable {
        case published(count: Int)
        /// Another build runs now, so the changes wait for the next batch.
        case reparked(count: Int, reason: String)
        case staleTarget, unavailable
        case failed(code: String)
    }
    /// Installed changes of one build that one click publishes.
    struct UnpublishedActionInfo: Equatable, Sendable {
        let entryIDs: [UUID]
        let expectedHeadSHA: [UUID: String]
        let bundleSHA256: String
        let confirmDigest: String
        let titles: [String]
        /// `BatchPoolEntry.failureID` of the newest one.
        let newestFailureID: String?
    }

    // MARK: - What the user sees

    /// The changes of the newest build that were installed but not published; nil while the pool works on something.
    func unpublishedActionInfo() -> UnpublishedActionInfo? { unpublishedInfo { _ in true } }
    /// Only the changes that this event tells about.
    func unpublishedActionInfo(for event: OverviewAutonomyEvent) -> UnpublishedActionInfo? {
        unpublishedInfo { $0.episodeKeys?.contains(event.episodeKey) == true }
    }
    private func unpublishedInfo(_ isIncluded: (BatchPoolEntry) -> Bool) -> UnpublishedActionInfo? {
        guard release == nil, !isBuilding else { return nil }
        let waiting = entries.filter { isPublishable($0, among: entries) && !isAcknowledged($0) && isIncluded($0) }
        guard let newest = waiting.max(by: { $0.updatedAt < $1.updatedAt }), let hash = bundle(of: newest) else { return nil }
        let chosen = waiting.filter { bundle(of: $0) == hash }
        return .init(entryIDs: chosen.map(\.entryID), expectedHeadSHA: Dictionary(uniqueKeysWithValues: chosen.map { ($0.entryID, $0.releaseHeadSHA) }), bundleSHA256: hash,
                     confirmDigest: BatchRelease.unpublishedConfirmDigest(entries: chosen, bundleSHA256: hash), titles: chosen.map(\.title), newestFailureID: newest.failureID)
    }
    private func bundle(of entry: BatchPoolEntry) -> String? { entry.bundleSHA256 ?? entry.bootNonce.flatMap { deploymentBundles[$0] } }
    /// An entry stays `installedUnpublished` after its author parked a newer commit, which replaces it. A push that may have arrived is never
    /// repeated.
    private func isPublishable(_ entry: BatchPoolEntry, among all: [BatchPoolEntry]) -> Bool {
        entry.status == .installedUnpublished && entry.detail != "push_uncertain" && bundle(of: entry) != nil
            && !all.contains { $0.ownerID == entry.ownerID && $0.entryID != entry.entryID && $0.createdAt > entry.createdAt }
    }

    // MARK: - The user's answer

    /// Result of validating and starting a Direct web publication of installed-unpublished changes without blocking the HTTP request on tests.
    enum UnpublishedStartResult: Equatable, Sendable {
        case started(count: Int)
        case finished(PublishUnpublishedResult)
    }

    private enum PreparedUnpublishedPublish {
        case ready(targets: [BatchPoolEntry], project: Project, owner: AutonomyDeploymentCoordinator.Owner)
        case finished(PublishUnpublishedResult)
    }

    /// `publishInstalledUnpublished` for the changes that the user saw as `expectedDigest`.
    func publishUnpublished(expectedDigest: String) async -> PublishUnpublishedResult {
        guard let info = unpublishedActionInfo() else { return .unavailable }
        guard info.confirmDigest == expectedDigest else { return .staleTarget }
        return await publishUnpublished(info)
    }
    func publishUnpublished(_ info: UnpublishedActionInfo) async -> PublishUnpublishedResult {
        await publishInstalledUnpublished(entryIDs: info.entryIDs, expectedHeadSHA: info.expectedHeadSHA, expectedBundleSHA256: info.bundleSHA256)
    }
    /// Starts publishing installed changes for a Direct web caller without holding the HTTP request open across tests and git push.
    /// When a newer build already runs, re-parks synchronously and returns `.finished(.reparked(...))` immediately.
    func startPublishUnpublished(expectedDigest: String) async -> UnpublishedStartResult {
        guard let info = unpublishedActionInfo() else { return .finished(.unavailable) }
        guard info.confirmDigest == expectedDigest else { return .finished(.staleTarget) }
        switch await prepareUnpublishedPublish(entryIDs: info.entryIDs, expectedHeadSHA: info.expectedHeadSHA, expectedBundleSHA256: info.bundleSHA256) {
        case .finished(let result): return .finished(result)
        case .ready(let targets, let project, let owner):
            let count = targets.count
            unpublishedPublishTask = Task { [weak self] in
                guard let self else { return }
                _ = await self.finishUnpublishedPublish(targets: targets, project: project, owner: owner)
                self.unpublishedPublishTask = nil
            }
            return .started(count: count)
        }
    }
    /// Publishes installed changes without another build or restart of the app while the build that has them still runs. After that
    /// build was replaced they go back to the pool.
    func publishInstalledUnpublished(entryIDs: [UUID], expectedHeadSHA: [UUID: String], expectedBundleSHA256: String) async -> PublishUnpublishedResult {
        switch await prepareUnpublishedPublish(entryIDs: entryIDs, expectedHeadSHA: expectedHeadSHA, expectedBundleSHA256: expectedBundleSHA256) {
        case .finished(let result): return result
        case .ready(let targets, let project, let owner):
            return await finishUnpublishedPublish(targets: targets, project: project, owner: owner)
        }
    }
    private func prepareUnpublishedPublish(entryIDs: [UUID], expectedHeadSHA: [UUID: String], expectedBundleSHA256: String) async -> PreparedUnpublishedPublish {
        func mayAct() -> Bool { isReady && !isStopping && !isBuilding && !model.shuttingDown && !model.restartRequested }
        guard mayAct(), let project else { return .finished(.unavailable) }
        await intake.settle()
        // Only these entries are read again: a look may be under way, and it alone changes the rest.
        guard let stored = try? await intake.ledger.batchPoolEntries(projectID: project.id) else { return .finished(.unavailable) }
        let targets = entryIDs.compactMap { id in stored.first { $0.entryID == id } }
        guard !targets.isEmpty, targets.count == Set(entryIDs).count, targets.allSatisfy({ target in
            isPublishable(target, among: stored) && expectedHeadSHA[target.entryID] == target.releaseHeadSHA && bundle(of: target) == expectedBundleSHA256
                && entry(target.entryID) != nil
        }) else { return .finished(.staleTarget) }
        for id in entryIDs { await refresh(id) }

        // An unreadable bundle proves nothing about a replacement.
        guard let running = await executor.runningBundleSHA256(), mayAct() else { return .finished(.unavailable) }
        guard running == expectedBundleSHA256 else { return .finished(await repark(targets)) }
        guard await executor.canStartHeavyWork(weight: 1), release == nil, mayAct(), mayRelease(project), !isReleaseLaneBusy(project) else { return .finished(.unavailable) }
        let owner = AutonomyDeploymentCoordinator.Owner.batchPool(batchID: "installed-unpublished", entryIDs: entryIDs)
        guard deployment.claimBuild(owner) else { return .finished(.unavailable) }
        isBuilding = true
        switch await executor.runningBundleSHA256() {
        case expectedBundleSHA256: return .ready(targets: targets, project: project, owner: owner)
        case nil:
            isBuilding = false
            deployment.releaseBuild(owner)
            reconcile()
            return .finished(.unavailable)
        default:
            isBuilding = false
            deployment.releaseBuild(owner)
            return .finished(await repark(targets))
        }
    }
    private func finishUnpublishedPublish(targets: [BatchPoolEntry], project: Project, owner: AutonomyDeploymentCoordinator.Owner) async -> PublishUnpublishedResult {
        defer {
            isBuilding = false
            deployment.releaseBuild(owner)
            reconcile()
        }
        AppLog.lifecycle.notice("Release pool: the user publishes installed changes: \(targets.count, privacy: .public)")
        _ = await publishInTurn(targets, project)
        let after = targets.compactMap { entry($0.entryID) }
        // What failed or conflicts now has an event of its own.
        await releaseUnpublishedEvents(of: targets.filter { entry($0.entryID)?.status != .installedUnpublished })
        let shipped = after.count { $0.status == .shipped }
        guard shipped == 0 else { return .published(count: shipped) }
        return .failed(code: after.first { $0.status != .installedUnpublished }?.detail ?? "not_published")
    }
    private func repark(_ targets: [BatchPoolEntry]) async -> PublishUnpublishedResult {
        let reason = "bundle_replaced"
        var moved: [BatchPoolEntry] = []
        for target in targets where await move(target.entryID, to: .ready, detail: reason) { moved.append(target) }
        guard !moved.isEmpty else { return .staleTarget }
        AppLog.lifecycle.notice("Release pool: another build runs, installed changes wait again: \(moved.count, privacy: .public)")
        await releaseUnpublishedEvents(of: moved)
        reconcile()
        return .reparked(count: moved.count, reason: reason)
    }
    /// `left` are the entries as they were before they stopped to be installed and unpublished. An event stays while another entry holds it.
    private func releaseUnpublishedEvents(of left: [BatchPoolEntry]) async {
        guard !left.isEmpty else { return }
        let ids = left.map(\.entryID)
        _ = await intake.commit { try await $0.clearBatchPoolEpisodeKeys(ids, matchingPrefix: BatchPoolEntry.unpublishedEpisodePrefix) }
        for id in ids { await refresh(id) }
        let held = Set(entries.filter { $0.status == .installedUnpublished }.flatMap { $0.episodeKeys ?? [] })
        let told = Set(left.flatMap { $0.episodeKeys ?? [] }.filter { $0.hasPrefix(BatchPoolEntry.unpublishedEpisodePrefix) })
        intake.resolveOverviewEvents(episodeKeys: told.subtracting(held))
    }
}
