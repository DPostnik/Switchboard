import Foundation
import Darwin
import AgentContract
import AppCore

extension WorkspaceModel {
    func supportsSummaries(_ id: String) -> Bool {
        chat(id).map(supportsSummaries) ?? false
    }

    /// Takes the chat itself so list views avoid a linear lookup per row.
    func supportsSummaries(_ chat: Chat) -> Bool {
        !chat.isScheduledRecord && !chat.isWakeupAudit && isRegistered(chat.nativeSession?.connection)
    }

    /// Generation runs on `summaryConnection(for:)`; the chat's own agent reads the history.
    func canGenerateSummary(_ id: String) -> Bool {
        chat(id).map(canGenerateSummary) ?? false
    }

    func canGenerateSummary(_ chat: Chat) -> Bool {
        guard supportsSummaries(chat) else { return false }
        let source = agentState(chat.nativeSession?.connection)
        let target = agentState(summaryConnection(for: chat))
        return source.connected && source.authenticated && target.connected && target.authenticated
    }

    struct ArchiveSummaryModelOption: Equatable {
        let choice: ArchiveSummaryModelChoice?
        let title: String
    }

    var archiveSummaryModelOptions: [ArchiveSummaryModelOption] {
        var options: [ArchiveSummaryModelOption] = [
            .init(choice: nil, title: L10n.text("Модель архивного чата", "Archived chat’s model"))
        ]
        var seen = Set<ArchiveSummaryModelChoice>()
        func append(_ connection: AgentConnectionID, model id: String, label: String, provider: String) {
            let choice = ArchiveSummaryModelChoice(connection: connection, model: id)
            guard seen.insert(choice).inserted else { return }
            options.append(.init(choice: choice, title: "\(label) (\(provider))"))
        }
        for profile in [AgentIntegrationFactory.codexProfile, AgentIntegrationFactory.claudeProfile] {
            let connection = profile.connection
            if let catalog = modelCatalog(connection) {
                for entry in catalog.runnable {
                    append(connection, model: entry.id, label: entry.name, provider: profile.name)
                }
            } else {
                let discovered = selectableModels(for: connection)
                if !discovered.isEmpty {
                    for id in profile.featuredComposerModels {
                        if let info = discovered.first(where: { $0.id == id }) {
                            append(connection, model: info.id,
                                   label: profile.composerModelTitles[info.id] ?? info.displayName,
                                   provider: profile.name)
                        }
                    }
                    for info in discovered where !profile.featuredComposerModels.contains(info.id) {
                        append(connection, model: info.id,
                               label: profile.composerModelTitles[info.id] ?? info.displayName,
                               provider: profile.name)
                    }
                } else if connection == AgentIntegrationFactory.codexProfile.connection {
                    append(connection, model: CodexModelDefaults.model, label: "GPT-6.2 Sol", provider: profile.name)
                    for id in profile.featuredComposerModels where id != CodexModelDefaults.model {
                        append(connection, model: id, label: profile.composerModelTitles[id] ?? id, provider: profile.name)
                    }
                }
            }
        }
        if let saved = state.resolvedArchiveSummaryModel, !seen.contains(saved) {
            append(saved.connection, model: saved.model, label: saved.model, provider: agentName(saved.connection))
        }
        return options
    }

    /// The user's choice, else the chat's agent. Codex with little quota left gives way to Claude when Claude is ready and has enough.
    func summaryConnection(for chat: Chat) -> AgentConnectionID? {
        let selected = selectedSummaryConnection(for: chat)
        let codex = AgentIntegrationFactory.codexProfile.connection, claude = AgentIntegrationFactory.claudeProfile.connection
        guard selected == codex else { return selected }
        let now = coordinatorAutomation.clock(), status = agentState(claude)
        guard case .low = coordinatorQuota(codex, model: selectedSummaryModel(for: chat), now: now),
              status.connected, status.authenticated, client(claude) != nil,
              let light = AgentIntegrationFactory.turnTriageModels(for: claude).first else { return selected }
        if case .low = coordinatorQuota(claude, model: light, now: now) { return selected }
        return claude
    }

    private func selectedSummaryConnection(for chat: Chat) -> AgentConnectionID? {
        state.resolvedArchiveSummaryModel?.connection ?? chat.nativeSession?.connection
    }

    private func selectedSummaryModel(for chat: Chat) -> String {
        state.resolvedArchiveSummaryModel?.model ?? generationModel(for: chat)
    }

    /// The model for `connection`: the selected one, or the light model of an agent that took over, never another agent's model.
    func summaryModel(for chat: Chat, connection: AgentConnectionID) -> String {
        connection == selectedSummaryConnection(for: chat) ? selectedSummaryModel(for: chat)
            : AgentIntegrationFactory.turnTriageModels(for: connection).first ?? ""
    }

    func generationRunner(for id: String) -> AgentGenerationRunner? {
        chat(id).flatMap { summaryConnection(for: $0) }.flatMap { generationRunner(connection: $0) }
    }

    func setArchiveSummaryModel(_ choice: ArchiveSummaryModelChoice?) {
        state.archiveSummaryModel = choice
        state.archiveSummariesUseCodex = nil
        persist()
        startSummaryQueue()
    }

    func setArchiveSummaryCodex(_ enabled: Bool) {
        setArchiveSummaryModel(enabled ? .init(connection: AgentIntegrationFactory.codexProfile.connection, model: CodexModelDefaults.model) : nil)
    }

    func generationEnvironment(for id: String, workspace: String, recipe: String? = nil) -> AgentGenerationEnvironment {
        generationEnvironment(connection: connectionOfChat(id), workspace: workspace, recipe: recipe)
    }

    func generationEnvironment(connection: AgentConnectionID?, workspace: String, recipe: String? = nil,
                               readOnlyProject: AgentReadOnlyProjectAccess? = nil,
                               assistantInvestigation: AgentAssistantInvestigationAccess? = nil) -> AgentGenerationEnvironment {
        let registration = connection.flatMap { self.registration($0) }
        return .init(executable: registration?.generationExecutable, home: registration?.generationHome ?? summaryHome,
                     workspace: summarySkillsDirectory.appendingPathComponent(workspace),
                     recipeDirectory: recipe.map { summarySkillsDirectory.appendingPathComponent($0) },
                     readOnlyProject: readOnlyProject, assistantInvestigation: assistantInvestigation, resources: Bundle.main.resourceURL)
    }

    /// The chat's own model; an empty one falls back to its own agent's default, never to another agent's model.
    func generationModel(for chat: Chat) -> String {
        guard let catalog = modelCatalog(chat.nativeSession?.connection) else { return chat.model.isEmpty ? state.model : chat.model }
        return catalog.resolveModel(chat.model.isEmpty ? state.claudeModel : chat.model)
    }

    /// Stops in-flight summary work owned by one agent after its account or connection changed.
    func interruptSummaries(_ agent: AgentConnectionID, issue: String) async {
        let owned = { (id: String) in self.connectionOfChat(id) == agent }
        let interrupted = activeArchiveSummaries.filter { owned($0.value.threadID) || $0.value.connection == agent }
        for worker in interrupted.keys { summaryWorkers[worker]?.cancel() }
        let interruptedIDs = Set(interrupted.values.map(\.threadID))
        for id in archiveSummaries.keys where owned(id) || interruptedIDs.contains(id) {
            guard var record = archiveSummaries[id], [.queued, .reading, .generating].contains(record.status) else { continue }
            record.status = record.status == .generating ? .uncertain : .stale
            record.issue = issue
            archiveSummaries[id] = record
            do { try await store.saveArchiveSummary(record) } catch { self.error = error.localizedDescription }
        }
    }

    var summarySkillsDirectory: URL { summaryHome.deletingLastPathComponent().appendingPathComponent("workflows") }

    func prepareSummarySkills() throws {
        guard let summaryResources else { return }
        let manager = FileManager.default
        try manager.createDirectory(at: summarySkillsDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for name in ["archive-summary", "routine-optimizer", "history-patterns", "verify-app"] {
            let destination = summarySkillsDirectory.appendingPathComponent(name)
            // Recipes are user-editable. Rebuilding the app does not overwrite them.
            if !manager.fileExists(atPath: destination.path) {
                try manager.copyItem(at: summaryResources.appendingPathComponent(name), to: destination)
            }
        }
    }

    func restoreSummaryQueue() async {
        do {
            var loaded = try await store.loadArchiveSummaries()
            var changed: [ArchiveSummaryRecord] = []
            for id in loaded.keys.sorted() {
                guard let original = loaded[id] else { continue }
                var record = original
                record.recover()
                if record.status == .queued && !isArchived(id) { record.status = .stale }
                if record != original {
                    loaded[id] = record
                    changed.append(record)
                }
            }
            if !changed.isEmpty { try await store.saveArchiveSummaries(changed) }
            archiveSummaries = loaded
        } catch { self.error = error.localizedDescription }
    }

    /// Explicit backfill also covers an archive confirmed by Codex but not persisted locally.
    func queueMissingArchiveSummaries() async {
        guard !archiveSummaryQueueUpdating else { return }
        archiveSummaryQueueUpdating = true
        defer { finishArchiveSummaryQueueUpdate() }
        do {
            for chat in state.chats where chat.isArchived && supportsSummaries(chat.id) && archiveSummaries[chat.id] == nil {
                let record = ArchiveSummaryRecord(threadID: chat.id, projectID: chat.projectID)
                try await store.saveArchivingChat(state, summary: record)
                archiveSummaries[chat.id] = record
            }
        } catch { self.error = error.localizedDescription }
    }

    func retryArchiveSummary(_ id: String) async {
        guard !archiveSummaryQueueUpdating, supportsSummaries(id), isArchived(id), !isChangingChat(id), var record = archiveSummaries[id],
              [.failed, .uncertain, .stale].contains(record.status) else { return }
        archiveSummaryQueueUpdating = true
        defer { finishArchiveSummaryQueueUpdate() }
        record.enqueue()
        do { try await store.saveArchiveSummary(record); archiveSummaries[id] = record }
        catch { self.error = error.localizedDescription }
    }

    var hasWaitingArchiveSummaries: Bool {
        archiveSummaries.values.contains { $0.status == .queued && !isSummarizingArchiveChat($0.threadID) }
    }

    func cancelWaitingArchiveSummaries() async {
        guard !archiveSummaryQueueUpdating else { return }
        let now = Date()
        let cancelled = archiveSummaries.values.compactMap { record -> ArchiveSummaryRecord? in
            let id = record.threadID
            guard record.status == .queued, !isSummarizingArchiveChat(id), !isChangingChat(id) else { return nil }
            var updated = record
            updated.cancelQueued(at: now)
            return updated
        }
        guard !cancelled.isEmpty else { return }
        archiveSummaryCancellationIDs = Set(cancelled.map(\.threadID))
        archiveSummaryQueueUpdating = true
        defer {
            archiveSummaryCancellationIDs = []
            finishArchiveSummaryQueueUpdate()
        }
        do {
            try await store.saveArchiveSummaries(cancelled)
            var updated = archiveSummaries
            for record in cancelled where updated[record.threadID]?.status == .queued {
                updated[record.threadID] = record
            }
            archiveSummaries = updated
            AppLog.lifecycle.notice("Cancelled \(cancelled.count, privacy: .public) waiting archive summaries")
        } catch { self.error = error.localizedDescription }
    }

    private func finishArchiveSummaryQueueUpdate() {
        archiveSummaryQueueUpdating = false
        startSummaryQueue()
    }

    func startSummaryQueue() {
        guard summaryTask == nil, !restartRequested, !shuttingDown, nextArchiveSummary() != nil else { return }
        startSummaryWorker(.primary)
    }

    func isSummarizingArchiveChat(_ id: String) -> Bool {
        activeArchiveSummaries.values.contains { $0.threadID == id }
    }

    nonisolated static func archiveSummaryHostHasCapacity() -> Bool {
        let process = ProcessInfo.processInfo
        var load = 0.0
        return !process.isLowPowerModeEnabled && process.thermalState == .nominal
            && getloadavg(&load, 1) == 1 && load < Double(process.activeProcessorCount) / 2
    }

    private var canRunAdditionalSummary: Bool {
        let codex = AgentIntegrationFactory.codexProfile.connection
        return state.resolvedArchiveSummaryModel?.connection == codex && activeArchiveSummaries[.primary]?.connection == codex
            && !hasWorkOutsideArchiveSummaries && pending.isEmpty
            && backgroundWorkChatIDs.isEmpty && !anyAgentConnecting && !hasDeliverableQueue
            && (summaryParallelCapacity?() ?? (!isBootstrapping && Self.archiveSummaryHostHasCapacity()))
    }

    private func nextArchiveSummary() -> ArchiveSummaryRecord? {
        guard !archiveSummaryQueueUpdating else { return nil }
        return archiveSummaries.values.filter {
            guard $0.status == .queued, !isSummarizingArchiveChat($0.threadID),
                  let chat = chat($0.threadID), chat.isArchived else { return false }
            return canGenerateSummary(chat)
        }.min { ($0.updatedAt, $0.threadID) < ($1.updatedAt, $1.threadID) }
    }

    private func startSummaryWorker(_ worker: SummaryWorker) {
        summaryWorkers[worker] = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                self.activeArchiveSummaries[worker] = nil
                self.summaryWorkers[worker] = nil
                if worker == .additional && !Task.isCancelled { self.startSummaryQueue() }
            }
            while !Task.isCancelled && !self.restartRequested && !self.shuttingDown {
                guard worker == .primary || self.canRunAdditionalSummary,
                      let next = self.nextArchiveSummary(), let chat = self.chat(next.threadID),
                      let connection = self.summaryConnection(for: chat), let client = self.client(connection) else { return }
                self.activeArchiveSummaries[worker] = .init(threadID: next.threadID, connection: connection)
                if worker == .primary, self.summaryWorkers[.additional] == nil, self.canRunAdditionalSummary,
                   self.nextArchiveSummary() != nil {
                    self.startSummaryWorker(.additional)
                }
                if worker == .additional { AppLog.lifecycle.info("Additional archive summary started under low load") }
                let runner = AgentGenerationRunner(integration: client.integration)
                await self.buildArchiveSummary(next, chat: chat, connection: connection, runner: runner)
                self.activeArchiveSummaries[worker] = nil
            }
        }
    }

    private func saveSummaryProgress(_ record: ArchiveSummaryRecord) async throws {
        guard archiveSummaries[record.threadID]?.attempt == record.attempt,
              state.chats.contains(where: { $0.id == record.threadID && $0.isArchived }) else { throw CancellationError() }
        try await store.saveArchiveSummary(record)
        archiveSummaries[record.threadID] = record
    }

    private func markSummaryGenerating(id: String, attempt: UUID) async throws {
        try Task.checkCancellation()
        guard var record = archiveSummaries[id], record.attempt == attempt, isArchived(id) else { throw CancellationError() }
        record.status = .generating
        try await saveSummaryProgress(record)
    }

    private func buildArchiveSummary(_ queued: ArchiveSummaryRecord, chat: Chat, connection: AgentConnectionID,
                                     runner: AgentGenerationRunner) async {
        var record = queued
        do {
            let model = summaryModel(for: chat, connection: connection)
            let route = RequestRoute.direct
            // The original adapter reads history. Another agent receives a bounded excerpt in an isolated turn.
            let sourceSession = try sessionForChat(chat.id)
            let generationSource = sourceSession.connection == connection ? sourceSession : nil
            let environment = generationEnvironment(connection: connection, workspace: ".summary-workspace", recipe: "archive-summary")
            try prepareSummarySkills()
            let recipe = try ArchiveSummaryRecipe(directory: summarySkillsDirectory.appendingPathComponent("archive-summary"))
            let recipeDigest = SummarySource.hash(Data((recipe.digest + L10n.language.rawValue).utf8))
            record.status = .reading; record.issue = nil
            try await saveSummaryProgress(record)
            let source = try await readSummarySource(record.threadID)
            let reuse = record.recipeDigest == recipeDigest && record.model == model && record.route == route
            var matching = 0
            if reuse {
                for (part, chunk) in zip(record.parts, source.chunks) {
                    guard part.sourceDigest == chunk.digest else { break }
                    matching += 1
                }
            }
            record.parts = Array(record.parts.prefix(matching))
            record.sourceDigest = source.digest; record.recipeDigest = recipeDigest
            record.sourceReferences = source.references; record.omittedDetails = source.omittedDetails
            record.sourceTurnDates = source.turnDates
            record.partCount = source.chunks.count
            record.model = model
            record.route = route
            guard !record.model.isEmpty else {
                throw ClientFailure(L10n.text("Модель чата недоступна для подготовки итога", "The chat model is unavailable for summarization"))
            }
            try await saveSummaryProgress(record)
            for chunk in source.chunks.dropFirst(matching) {
                try Task.checkCancellation()
                let id = record.threadID, attempt = record.attempt
                let part = try await runner.summarize(source: generationSource, chunk: chunk, model: record.model,
                    route: record.route, environment: environment,
                    language: L10n.language) { [weak self] in
                        guard let self else { throw CancellationError() }
                        try await self.markSummaryGenerating(id: id, attempt: attempt)
                    }
                record.parts.append(part); record.status = .reading
                try await saveSummaryProgress(record)
            }
            try Task.checkCancellation()
            let latest = try await readSummarySource(record.threadID)
            guard latest.digest == source.digest else {
                record.status = .stale
                record.issue = L10n.text("Переписка изменилась во время подготовки итога", "Conversation changed during summarization")
                try await saveSummaryProgress(record)
                return
            }
            record.status = .ready; record.updatedAt = Date()
            try await saveSummaryProgress(record)
            if state.resolvedArchiveSummaryModel != nil || sourceSession.connection != connection {
                AppLog.lifecycle.info("Archive summary completed using \(connection.agent.rawValue, privacy: .public) (\(model, privacy: .public))")
            }
            // The summary no longer needs the tool bodies of the Claude session file.
            await reduceArchivedActivity(record.threadID)
        } catch {
            record.status = (error as? AgentOperationFailure)?.uncertain == true || archiveSummaries[record.threadID]?.status == .generating ? .uncertain : .failed
            // A completed, rejected result has a known outcome and can be explicitly regenerated.
            if let failure = error as? AgentOperationFailure, !failure.uncertain { record.status = .failed }
            record.issue = error.localizedDescription; record.updatedAt = Date()
            do { try await saveSummaryProgress(record) }
            catch {
                // Stop this in-memory attempt even if storage is unavailable; no tight retry loop.
                archiveSummaries[record.threadID] = record
                self.error = L10n.text("Не удалось сохранить состояние итога: ", "Could not save summary state: ") + error.localizedDescription
            }
        }
    }

    private func readSummarySource(_ id: String) async throws -> SummarySource {
        try await clientForChat(id).summarySource(sessionForChat(id))
    }
}
