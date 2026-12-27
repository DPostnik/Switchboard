import AppCore
import AgentContract
import Foundation

/// What `get_account_limits` needs from the app: the snapshot file, its background refresh and the refresh requests.
@MainActor final class AccountLimitsSharing {
    /// Tool requests ask the same connection at most once in this time.
    static let throttle: TimeInterval = 60
    static let backgroundInterval: Duration = .seconds(900)

    var publication: Task<Void, Never>?
    var backgroundRefresh: Task<Void, Never>?
    var watcher: DispatchSourceFileSystemObject?
    var askedAt: [AgentConnectionID: Date] = [:]

    func stop() {
        backgroundRefresh?.cancel(); backgroundRefresh = nil
        watcher?.cancel(); watcher = nil
    }
    deinit { backgroundRefresh?.cancel(); watcher?.cancel() }
}

@MainActor extension WorkspaceModel {
    // Beside the job store, so a model with its own test folder never writes to the app's data.
    var accountLimitsFile: URL { jobStore.file.deletingLastPathComponent().appendingPathComponent(AccountLimitsSnapshot.fileName) }
    var accountLimitsRefreshDirectory: URL {
        jobStore.file.deletingLastPathComponent().appendingPathComponent(AccountLimitsRefreshInbox.directoryName, isDirectory: true)
    }

    func startAccountLimitsSharing() {
        startAccountLimitsRefreshWatcher()
        startAccountLimitsBackgroundRefresh()
        Task { [weak self] in
            await self?.loadQuotaMemory()
            self?.publishAccountLimitsSnapshot()
        }
    }

    // MARK: Snapshot

    /// Rewrites the file once for all changes of one pass of the main actor.
    func publishAccountLimitsSnapshot() {
        guard accountLimitsSharing.publication == nil else { return }
        accountLimitsSharing.publication = Task { [weak self] in
            self?.accountLimitsSharing.publication = nil
            await self?.writeAccountLimitsSnapshot()
        }
    }

    func writeAccountLimitsSnapshot() async {
        let now = Date(), url = accountLimitsFile
        let snapshot = AccountLimitsSnapshot(generatedAt: now, connections: agentIDs.map { id in
            let agent = agentState(id)
            return .init(id, connected: agent.connected && agent.authenticated, limits: agent.limits,
                         stickyLows: coordinatorAutomation.stickyLows[id] ?? [], now: now)
        })
        let failure: (any Error)? = await withCheckedContinuation { continuation in
            AccountLimitsSnapshot.enqueueWrite(snapshot, to: url) { continuation.resume(returning: $0) }
        }
        if let failure { AppLog.lifecycle.error("Account limits were not saved: \(failure.localizedDescription, privacy: .public)") }
    }

    // MARK: Refresh

    /// Keeps the snapshot fresh while no window shows the limits.
    func startAccountLimitsBackgroundRefresh() {
        accountLimitsSharing.backgroundRefresh?.cancel()
        accountLimitsSharing.backgroundRefresh = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: AccountLimitsSharing.backgroundInterval) } catch { return }
                guard let self, !self.shuttingDown else { return }
                _ = await self.refreshAccountLimits()
            }
        }
    }

    /// Asks every connected and signed-in agent at once and waits `limitsTimeout` at most for all of them together.
    func refreshAccountLimits(agent: String? = nil) async -> AccountLimitsRefreshReply.Status {
        let now = coordinatorAutomation.clock()
        let connected = agentIDs.filter {
            agentState($0).connected && agentState($0).authenticated && (agent == nil || AccountLimitsSnapshot.providerKind($0.agent) == agent)
        }
        guard !connected.isEmpty else { return .notConnected }
        let due = connected.filter { id in
            accountLimitsSharing.askedAt[id].map { !(0..<AccountLimitsSharing.throttle).contains(now.timeIntervalSince($0)) } ?? true
        }
        guard !due.isEmpty else { return .throttled }
        let before = due.map { agentState($0).limits?.fetchedAt }
        for id in due { accountLimitsSharing.askedAt[id] = now }
        let answer = FirstAnswer(), timeout = coordinatorAutomation.limitsTimeout
        await withCheckedContinuation { continuation in
            answer.continuation = continuation
            let requests = due.map { id in Task { await refreshLimits(id, quiet: true) } }
            Task {
                for request in requests { await request.value }
                answer.finish()
            }
            Task { try? await Task.sleep(for: timeout); answer.finish(timedOut: true) }
        }
        if answer.timedOut { return .timeout }
        return due.map { agentState($0).limits?.fetchedAt } == before ? .notUpdated : .refreshed
    }

    func startAccountLimitsRefreshWatcher() {
        accountLimitsSharing.watcher?.cancel()
        accountLimitsSharing.watcher = Self.watchWrites(to: accountLimitsRefreshDirectory) { [weak self] in self?.processAccountLimitsRefreshRequests() }
    }

    /// Each request runs on its own, so none waits for the timeout of another.
    func processAccountLimitsRefreshRequests() {
        guard !shuttingDown else { return }
        let directory = accountLimitsRefreshDirectory
        for request in AccountLimitsRefreshInbox.take(directory: directory) {
            Task {
                let status = await refreshAccountLimits(agent: request.agent)
                // The tool reads the file as soon as it sees the answer.
                await writeAccountLimitsSnapshot()
                do { try AccountLimitsRefreshInbox.answer(.init(id: request.id, status: status), directory: directory) }
                catch { AppLog.lifecycle.error("Limits refresh answer not saved: \(error.localizedDescription, privacy: .public)") }
            }
        }
    }
}
