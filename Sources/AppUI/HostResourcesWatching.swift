import AppCore
import Darwin
import Foundation

/// Notices changes of `host-resources.json` that the app did not make: the CLI, an editor, or a cleaned cache folder.
@MainActor final class HostResourcesWatcher {
    private let pollInterval: Duration
    private var provider: (any HostResourceProvider)?
    private var pollTask: Task<Void, Never>?
    private var directorySource: (any DispatchSourceFileSystemObject)?
    private var onChange: (@MainActor () -> Void)?
    /// Inode, size and time of the file at the last look; nil when there was none.
    private var signature: [Int]?

    init(pollInterval: Duration = .seconds(10)) { self.pollInterval = pollInterval }

    /// `onChange` runs at once, after each change, and at every look while the file is missing.
    func start(provider: any HostResourceProvider, onChange: @escaping @MainActor () -> Void, onPoll: @escaping @MainActor () async -> Void = {}) {
        stop()
        self.provider = provider; self.onChange = onChange
        look()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await onPoll()
                guard let interval = self?.pollInterval else { return }
                do { try await Task.sleep(for: interval) } catch { return }
                self?.look()
            }
        }
    }

    func stop() {
        pollTask?.cancel(); pollTask = nil
        directorySource?.cancel(); directorySource = nil
        provider = nil; onChange = nil; signature = nil
    }

    private func look() {
        guard let provider else { return }
        if directorySource == nil { watchDirectory(provider.cachesDirectory) }
        var info = stat()
        let now = lstat(provider.configURL.path, &info) == 0 ? [Int(info.st_ino), Int(info.st_size), info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec] : nil
        guard now == nil || now != signature else { return }
        signature = now
        onChange?()
    }

    private func watchDirectory(_ url: URL) {
        let folder = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard folder >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folder, eventMask: [.write, .rename, .extend, .delete], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let source = self.directorySource else { return }
                // The folder itself went away; the next look watches the new one.
                if !source.data.isDisjoint(with: [.delete, .rename]) { source.cancel(); self.directorySource = nil }
                self.look()
            }
        }
        source.setCancelHandler { close(folder) }
        directorySource = source
        source.resume()
    }
}

@MainActor extension WorkspaceModel {
    /// The most autonomous workers that this Mac may run at once.
    var tierMaxWorkers: Int { hostResourceProvider.hardwareProfile().tier.maxWorkers }

    /// The app itself reads and writes the shared file; anything else, such as a test, gets fixed values unless it injects its own.
    nonisolated static func defaultHostResourceProvider() -> any HostResourceProvider {
        Bundle.main.bundleURL.pathExtension == "app" ? LiveHostResourceProvider() : StaticHostResourceProvider()
    }

    /// Runs once at boot, right after the state is loaded.
    func bootHostResources() {
        let hardware = hostResourceProvider.hardwareProfile(), wasApplied = state.hostResourceTierHWorkersDefaultApplied
        state.applyHostResourceTierDefault(for: hardware)
        if state.hostResourceTierHWorkersDefaultApplied != wasApplied { persist() }
        if let mirror = state.lastValidHostResources { hostResources = mirror.clamped(for: hardware) }
        syncHostResources()
    }

    func startHostResourcesWatcher() {
        let locks = hostResourceProvider.locksDirectory
        hostResourcesWatcher.start(provider: hostResourceProvider, onChange: { [weak self] in self?.syncHostResources() },
                                   onPoll: { await ProcessSweeper.shared.sweepStaleBuildTokens(locksDirectory: locks) })
    }

    /// Takes over what the file says, or puts it back when it is gone or damaged.
    func syncHostResources() {
        // An own write is under way; the file still has the old values.
        guard hostResourceWrites == 0 else { return }
        switch hostResourceProvider.loadConfig() {
        case .loaded(let config): adoptHostResources(config)
        case .missing: restoreHostResources("missing")
        case .invalid(let reason): restoreHostResources(reason)
        }
    }

    private func adoptHostResources(_ config: HostResourceConfig) {
        let changes = config.changes(from: hostResources)
        if !changes.isEmpty {
            hostResources = config
            AppLog.lifecycle.notice("Host resources changed (\(config.updatedBy ?? "unknown", privacy: .public)): \(changes.joined(separator: ", "), privacy: .public)")
        }
        let isStored = state.maxConcurrentAutonomousWorkers == config.maxConcurrentAutonomousWorkers && state.lastValidHostResources.map { config.changes(from: $0).isEmpty } == true
        guard !isStored else { return }
        state.maxConcurrentAutonomousWorkers = config.maxConcurrentAutonomousWorkers
        state.lastValidHostResources = config
        persist()
        autonomyBacklogExecutor.reconcile()
    }

    private func restoreHostResources(_ reason: String) {
        let hardware = hostResourceProvider.hardwareProfile(), mirror = state.lastValidHostResources
        var config = mirror ?? .defaults(for: hardware)
        if mirror == nil, let saved = state.maxConcurrentAutonomousWorkers { config.maxConcurrentAutonomousWorkers = saved }
        config = config.clamped(for: hardware)
        adoptHostResources(config)
        writeHostResources(updatedBy: mirror == nil ? "switchboard" : "mirror") { [config] _ in config }
        if mirror != nil, !hostResourceWriteFailed { AppLog.lifecycle.notice("Host resources restored from the saved copy: \(reason, privacy: .public)") }
    }

    /// The user's choice in Settings.
    func updateMaxConcurrentAutonomousWorkers(_ value: Int) {
        let workers = AutonomyConcurrencyPolicy.clamp(value, max: tierMaxWorkers)
        guard workers != state.maxConcurrentAutonomousWorkers || workers != hostResources.maxConcurrentAutonomousWorkers else { return }
        AppLog.lifecycle.notice("Autonomous workers set in Settings: \(self.hostResources.maxConcurrentAutonomousWorkers, privacy: .public) -> \(workers, privacy: .public)")
        hostResources.maxConcurrentAutonomousWorkers = workers
        state.maxConcurrentAutonomousWorkers = workers
        state.lastValidHostResources = hostResources
        persist()
        // The other fields come from the file, which the CLI may have changed a moment ago.
        writeHostResources(updatedBy: "settings") { [hostResources] current in
            var config = if case .loaded(let config) = current { config } else { hostResources }
            config.maxConcurrentAutonomousWorkers = workers
            return config
        }
        autonomyBacklogExecutor.reconcile()
    }

    /// Writes in the background, one after another, because another process may hold the lock.
    private func writeHostResources(updatedBy: String, _ make: @escaping @Sendable (HostResourceReadResult) -> HostResourceConfig) {
        let provider = hostResourceProvider, previous = hostResourceWrite
        hostResourceWrites += 1
        hostResourceWrite = Task { [weak self] in
            await previous?.value
            let failure = await Task.detached(priority: .utility) { () -> String? in
                do { try provider.saveConfig(make(provider.loadConfig()), updatedBy: updatedBy); return nil } catch { return error.localizedDescription }
            }.value
            guard let self else { return }
            self.hostResourceWrites -= 1
            // The watcher tries again at every look, so only the first failure is told.
            if let failure, !self.hostResourceWriteFailed { AppLog.lifecycle.error("Host resources not written: \(failure, privacy: .public)") }
            self.hostResourceWriteFailed = failure != nil
            if failure == nil { self.syncHostResources() }
        }
    }
}
