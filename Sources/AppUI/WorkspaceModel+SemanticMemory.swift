import Foundation
import AppCore
import AgentContract

@MainActor extension WorkspaceModel {
    var semanticMemoryPaths: SemanticMemoryPaths {
        SemanticMemoryPaths(appDataRoot: Locations.root)
    }

    /// Resolves the Channel 3 `switchboard_memory` grant for an existing chat, or `nil` if disabled/excluded.
    func memoryGrant(for id: String, scheduled: Bool = false) -> AgentMemoryGrant? {
        guard let chat = chat(id) else { return nil }
        let project = state.projects.first { $0.id == chat.projectID }
        let roleID = project.map { chat.resolvedRole(in: $0, catalog: roleCatalog).id }
        let isAutonomousWorker = AgentRoleID.isAutonomousBacklogWorker(roleID)
            || roleID == AgentRoleID.autonomyFixWorker
            || roleID == AgentRoleID.autonomyBatchIntegrator
            || chat.autonomyBacklogItemKey != nil || chat.isBatchIntegrator
        return SemanticMemoryPolicy.grant(
            enabled: state.isSemanticMemoryEnabled,
            project: project,
            isCoordinator: chat.isCoordinator,
            scheduled: scheduled,
            isAutonomousWorker: isAutonomousWorker,
            isAuditChat: chat.isWakeupAudit,
            isChatSearch: chat.chatSearch == true,
            paths: semanticMemoryPaths
        )
    }

    /// Resolves the Channel 3 `switchboard_memory` grant before a new session is created.
    func initialMemoryGrant(project: Project, roleID: String? = nil, scheduled: Bool = false,
                            coordinator: Bool = false, autonomousBacklog: Bool = false) -> AgentMemoryGrant? {
        let isAutonomousWorker = autonomousBacklog
            || AgentRoleID.isAutonomousBacklogWorker(roleID)
            || roleID == AgentRoleID.autonomyFixWorker
            || roleID == AgentRoleID.autonomyBatchIntegrator
        return SemanticMemoryPolicy.grant(
            enabled: state.isSemanticMemoryEnabled,
            project: project,
            isCoordinator: coordinator,
            scheduled: scheduled,
            isAutonomousWorker: isAutonomousWorker,
            isAuditChat: false,
            isChatSearch: false,
            paths: semanticMemoryPaths
        )
    }

    func setSemanticMemoryEnabled(_ enabled: Bool) {
        let next: Bool? = enabled ? true : nil
        guard state.semanticMemoryEnabled != next else { return }
        state.semanticMemoryEnabled = next
        persist()
        semanticMemorySettingsChanged()
    }

    /// After the global switch or a project's group changed in saved state.
    func semanticMemorySettingsChanged() {
        refreshSemanticMemoryStatus()
        if state.isSemanticMemoryEnabled {
            scheduleSemanticMemorySync(debounceSeconds: 5)
        } else {
            semanticMemorySyncTask?.cancel()
            semanticMemorySyncTask = nil
        }
    }

    func updateProjectMemoryScope(_ projectID: UUID, scope: SemanticMemoryScope) {
        guard let index = state.projects.firstIndex(where: { $0.id == projectID }) else { return }
        let normalized: SemanticMemoryScope? = (scope == .isolated) ? nil : scope
        guard state.projects[index].memoryScope != normalized else { return }
        state.projects[index].memoryScope = normalized
        persist()
        semanticMemorySettingsChanged()
    }

    func refreshSemanticMemoryStatus() {
        let enabled = state.isSemanticMemoryEnabled
        let lock = SemanticMemoryRuntimeLock.load(resources: Bundle.main.resourceURL)
        let indexer = semanticMemoryIndexer
        Task { [weak self] in
            let status = await indexer.inspectStatus(enabled: enabled, lock: lock)
            await MainActor.run {
                self?.semanticMemoryStatus = status
            }
        }
    }

    /// Explicit user-triggered one-time download & verification of the pinned `funes` binary and model weights.
    func installSemanticMemoryRuntime() {
        guard semanticMemoryStatus.state != .installing else { return }
        semanticMemoryStatus.state = .installing
        semanticMemoryStatus.message = nil
        let indexer = semanticMemoryIndexer
        let resources = Bundle.main.resourceURL
        let enabled = state.isSemanticMemoryEnabled
        let lock = SemanticMemoryRuntimeLock.load(resources: resources)
        Task { [weak self] in
            do {
                try await indexer.installRuntime(resources: resources)
                let status = await indexer.inspectStatus(enabled: enabled, lock: lock)
                await MainActor.run {
                    self?.semanticMemoryStatus = status
                    if self?.state.isSemanticMemoryEnabled == true {
                        self?.scheduleSemanticMemorySync(debounceSeconds: 2)
                    }
                }
            } catch {
                var status = await indexer.inspectStatus(enabled: enabled, lock: lock)
                status.state = .error
                status.message = error.localizedDescription
                await MainActor.run {
                    self?.semanticMemoryStatus = status
                }
            }
        }
    }

    /// A working chat reports a change every 15 s, so this never replaces a waiting or running sync: that would postpone
    /// indexing for as long as any chat works.
    func semanticMemoryChatsChanged() {
        guard state.isSemanticMemoryEnabled else { return }
        guard semanticMemorySyncTask == nil else { semanticMemoryChangedDuringSync = true; return }
        scheduleSemanticMemorySync(debounceSeconds: 600)
    }

    /// Schedules an export + background `funes index` pass and replaces a waiting one (does not hold app restart).
    func scheduleSemanticMemorySync(debounceSeconds: Double) {
        guard state.isSemanticMemoryEnabled else { return }
        semanticMemorySyncTask?.cancel()
        semanticMemorySyncTask = Task { [weak self] in
            if debounceSeconds > 0 {
                try? await Task.sleep(for: .seconds(debounceSeconds))
            }
            guard !Task.isCancelled else { return }
            await self?.runSemanticMemorySync(bypassLoadCheck: false)
        }
    }

    func syncSemanticMemoryNow() {
        guard state.isSemanticMemoryEnabled else { return }
        semanticMemorySyncTask?.cancel()
        semanticMemorySyncTask = Task { [weak self] in
            await self?.runSemanticMemorySync(bypassLoadCheck: false)
        }
    }

    private func runSemanticMemorySync(bypassLoadCheck: Bool) async {
        guard state.isSemanticMemoryEnabled else { return }
        let projectsByID = Dictionary(uniqueKeysWithValues: state.projects.map { ($0.id, $0) })
        let candidates = state.chats.filter { chat in
            !chat.isCoordinator && !chat.isWakeupAudit && chat.chatSearch != true
                && chat.autonomyBacklogItemKey == nil && !chat.isBatchIntegrator && chat.nativeSession != nil
        }
        semanticMemoryChangedDuringSync = false
        let watermarksURL = semanticMemoryPaths.watermarksURL
        let watermarks = await Task.detached(priority: .utility) { SemanticMemoryExporter.loadWatermarks(at: watermarksURL) }.value
        var sources: [SemanticMemoryExporter.ChatSource] = []
        var unchanged: [String: String] = [:]
        let changed = candidates.filter { chat in
            guard let project = projectsByID[chat.projectID],
                  let scope = project.resolvedMemoryScope.directoryName(projectID: project.id) else { return false }
            guard SemanticMemoryExporter.isCurrent(watermarks[chat.id], scopeDirectory: scope, updatedAt: chat.updated) else { return true }
            unchanged[chat.id] = scope
            return false
        }
        for start in stride(from: 0, to: changed.count, by: 8) {
            guard !Task.isCancelled else { return }
            let batch = Array(changed[start..<min(start + 8, changed.count)])
            let blobs = (try? await store.transcriptBlobs(conversationIDs: batch.map(\.id))) ?? [:]
            for chat in batch {
                guard let project = projectsByID[chat.projectID],
                      let scopeDir = project.resolvedMemoryScope.directoryName(projectID: project.id),
                      let data = blobs[chat.id] else { continue }
                let harness = chat.nativeSession?.connection.agent.rawValue ?? "switchboard"
                sources.append(.init(
                    chatID: chat.id,
                    projectID: project.id,
                    projectPath: project.path,
                    scopeDirectory: scopeDir,
                    harness: harness,
                    updatedAt: chat.updated,
                    transcriptData: data
                ))
            }
        }
        let paths = semanticMemoryPaths
        let exportSummary: SemanticMemoryExporter.ExportSummary
        do {
            exportSummary = try await Task.detached(priority: .utility) { [sources, unchanged] in
                try SemanticMemoryExporter.sync(sources: sources, unchanged: unchanged, paths: paths)
            }.value
            AppLog.lifecycle.notice("Semantic memory: \(exportSummary.exportedChats, privacy: .public) chats exported, \(unchanged.count, privacy: .public) unchanged, \(exportSummary.pendingScopes.count, privacy: .public) groups to index")
        } catch {
            AppLog.lifecycle.error("Semantic memory export failed: \(error.localizedDescription, privacy: .public)")
            finishSemanticMemorySync(retryAfter: nil)
            semanticMemoryStatus.state = .error
            semanticMemoryStatus.message = error.localizedDescription
            return
        }
        let scopesToIndex = exportSummary.pendingScopes.sorted()
        guard !scopesToIndex.isEmpty else {
            refreshSemanticMemoryStatus()
            finishSemanticMemorySync(retryAfter: nil)
            return
        }
        guard await installMissingSemanticMemoryModels() else {
            finishSemanticMemorySync(retryAfter: nil)
            return
        }
        semanticMemoryStatus.state = .indexing
        semanticMemoryStatus.message = nil
        var deferred = false
        var retry = false
        var lastError: String?
        for scope in scopesToIndex {
            guard !Task.isCancelled, state.isSemanticMemoryEnabled else { break }
            let outcome = await semanticMemoryIndexer.indexScope(directoryName: scope, bypassLoadCheck: bypassLoadCheck) { progress in
                Task { @MainActor [weak self] in self?.semanticMemoryProgressed(scope: scope, progress) }
            }
            AppLog.lifecycle.notice("Semantic memory index of \(scope, privacy: .public): \(String(describing: outcome), privacy: .public)")
            switch outcome {
            case .deferredBusy:
                deferred = true
                retry = true
            case .skippedAlreadyRunning:
                retry = true
            case .failed(let msg):
                lastError = msg
            case .indexed, .skippedEmpty, .skippedNotInstalled:
                break
            }
        }
        let lock = SemanticMemoryRuntimeLock.load(resources: Bundle.main.resourceURL)
        var status = await semanticMemoryIndexer.inspectStatus(enabled: state.isSemanticMemoryEnabled, lock: lock)
        if let lastError, !lastError.isEmpty {
            status.state = .error
            status.message = lastError
        } else if deferred {
            status.state = .deferredBusy
            status.message = L10n.text("Индексация отложена: Mac занят другой тяжёлой задачей.",
                                       "Indexing deferred: Mac is busy with another heavy task.")
        }
        semanticMemoryStatus = status
        finishSemanticMemorySync(retryAfter: retry ? 300 : nil)
    }

    /// The user's switch covers the download: an install made for the earlier English model lacks the current one.
    private func installMissingSemanticMemoryModels() async -> Bool {
        let paths = semanticMemoryPaths
        guard !paths.modelsReady, FileManager.default.isExecutableFile(atPath: paths.binaryURL.path) else { return true }
        semanticMemoryStatus.state = .installing
        semanticMemoryStatus.message = nil
        do {
            try await semanticMemoryIndexer.installRuntime(resources: Bundle.main.resourceURL)
            AppLog.lifecycle.notice("Semantic memory models installed")
            return true
        } catch {
            AppLog.lifecycle.error("Semantic memory model install failed: \(error.localizedDescription, privacy: .public)")
            semanticMemoryStatus.state = .error
            semanticMemoryStatus.message = error.localizedDescription
            return false
        }
    }

    private func semanticMemoryProgressed(scope: String, _ progress: SemanticMemoryIndexer.Progress) {
        guard semanticMemoryStatus.state == .indexing else { return }
        semanticMemoryStatus.message = L10n.text(
            "Группа \(scope): обработано \(progress.embedded) из \(progress.total) фрагментов",
            "Group \(scope): \(progress.embedded) of \(progress.total) fragments processed")
        AppLog.lifecycle.notice("Semantic memory index of \(scope, privacy: .public): \(progress.embedded, privacy: .public)/\(progress.total, privacy: .public)")
    }

    private func finishSemanticMemorySync(retryAfter: Double?) {
        // A cancelled run was replaced by a newer one, which picks up the same pending scopes.
        guard !Task.isCancelled else { return }
        semanticMemorySyncTask = nil
        if let retryAfter {
            scheduleSemanticMemorySync(debounceSeconds: retryAfter)
        } else if semanticMemoryChangedDuringSync {
            semanticMemoryChatsChanged()
        }
    }
}
