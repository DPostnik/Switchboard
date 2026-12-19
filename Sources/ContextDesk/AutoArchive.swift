import AppKit
import Foundation
import AgentContract
import ContextCore

extension DeskModel {
    func toggleChatKeepActive(_ id: String) {
        if state.toggleChatKeepActive(id) { persist() }
    }

    func clearAutoArchiveHold(_ id: String) {
        guard let index = state.chats.firstIndex(where: { $0.id == id }), state.chats[index].autoArchiveHold != nil else { return }
        state.chats[index].autoArchiveHold = nil
        persist()
    }

    func setAutoArchiveEnabled(_ enabled: Bool) {
        guard state.isAutoArchiveEnabled != enabled else { return }
        state.autoArchiveInactiveChats = enabled
        persist()
    }

    func setAutoArchiveTimeout(_ timeout: AutoArchiveTimeout) {
        guard state.resolvedAutoArchiveTimeout != timeout else { return }
        state.autoArchiveTimeoutHours = timeout.rawValue
        persist()
    }

    /// Active chats eligible for hourly auto-archiving: inactive longer than `autoArchiveInactivityThreshold`,
    /// not pinned, unread, failed, protected, held open, or running an active job, with no open important messages
    /// or PR alerts, and idle with no queued, pending, or background work.
    func autoArchiveCandidates(now: Date = Date()) -> [String] {
        guard state.isAutoArchiveEnabled, !shuttingDown else { return [] }
        let busyBackground = backgroundWorkChatIDs
        let queued = Set(queuedMessages.map(\.threadID))
        let restartWaiting = Set(restartWaitingChatIDs)
        let attentionThreads = Set(attention.open.compactMap(\.threadID))
        let pullRequestAlertChats = Set(pullRequests.openAlerts.map(\.chatID))
        let scheduledRunChats = Set(jobLedger.runs.compactMap(\.threadID))
        let threshold = autoArchiveInactivityThreshold
        return state.chats.compactMap { chat in
            let lastActivity = max(chat.updated, chat.webSince ?? .distantPast)
            let isScheduledChat = chat.isScheduledRecord || scheduledRunChats.contains(chat.id)
            guard !chat.isArchived,
                  !chat.isProtectedFromAutoArchive,
                  !chat.isPinned,
                  (!chat.hasUnreadResponse || isScheduledChat),
                  chat.job?.isActive != true,
                  chat.lastTurnFailed != true,
                  chat.autoArchiveHold?.checkedUpdatedAt != chat.updated,
                  now.timeIntervalSince(lastActivity) > threshold,
                  canDeleteChat(chat.id),
                  !queued.contains(chat.id),
                  !busyBackground.contains(chat.id),
                  chat.limitResume?.isArmed != true,
                  !restartWaiting.contains(chat.id),
                  settingsProposalsByChat[chat.id] == nil,
                  handoffProposalsByChat[chat.id] == nil,
                  !isChatInActiveHandoffPlan(chat),
                  !attentionThreads.contains(chat.id),
                  !pullRequestAlertChats.contains(chat.id),
                  !(chat.id == chatID && composer.hasMessage) else { return nil }
            return chat.id
        }
    }

    /// Runs one auto-archive pass, triaging non-empty interactive chats before archiving,
    /// and returns the chat IDs that were confirmed archived.
    @discardableResult
    func runAutoArchivePass(now: Date = Date()) async -> [String] {
        guard !autoArchivePassRunning else { return [] }
        autoArchivePassRunning = true
        defer { autoArchivePassRunning = false }
        let candidates = autoArchiveCandidates(now: now)
        guard !candidates.isEmpty else { return [] }
        var toArchive: [String] = []
        var holdsChanged = false
        for id in candidates {
            guard !shuttingDown, let chat = state.chats.first(where: { $0.id == id }) else { continue }
            if chat.isScheduledRecord {
                toArchive.append(id)
                continue
            }
            guard let outcome = await triageChatForAutoArchive(chat) else { continue }
            // Re-verify the chat stayed idle and unchanged while triage ran.
            guard let index = state.chats.firstIndex(where: { $0.id == id }),
                  state.chats[index].updated == chat.updated,
                  autoArchiveCandidates(now: now).contains(id) else { continue }
            switch outcome.decision {
            case .archive:
                toArchive.append(id)
            case .keepOpen:
                state.chats[index].autoArchiveHold = AutoArchiveHold(checkedUpdatedAt: chat.updated, reason: outcome.reason)
                holdsChanged = true
                AppLog.lifecycle.notice("Auto-archive held open chat \(id, privacy: .public): \(outcome.reason, privacy: .public)")
            }
        }
        if holdsChanged { persist() }
        guard !toArchive.isEmpty else { return [] }
        await archiveChats(toArchive, autoArchivedAt: now)
        let archived = toArchive.filter { isArchived($0) }
        if !archived.isEmpty {
            AppLog.lifecycle.notice("Auto-archived \(archived.count, privacy: .public) inactive chat(s)")
        }
        return archived
    }

    private func triageChatForAutoArchive(_ chat: Chat) async -> AutoArchiveTriage.Outcome? {
        if let override = autoArchiveTriageOverride { return await override(chat) }
        let turns: [AgentHistoryTurn]
        do {
            turns = try await clientForChat(chat.id).history(sessionForChat(chat.id))
        } catch {
            turns = []
        }
        let excerpt = AutoArchiveTriage.excerpt(title: chat.title, turns: turns)
        guard !excerpt.messages.isEmpty else {
            return AutoArchiveTriage.Outcome(decision: .archive, reason: L10n.text("Пустой чат", "Empty chat"))
        }
        guard let target = autoArchiveTriageTarget(for: chat),
              let client = client(target.connection),
              routeIsAvailable(target.route),
              !target.model.isEmpty else {
            return AutoArchiveTriage.heuristic(excerpt)
        }
        do {
            let encoded = try AutoArchiveTriage.encode(excerpt)
            let sourceSession = try? sessionForChat(chat.id)
            let generationSource = sourceSession?.connection == target.connection ? sourceSession : nil
            let environment = generationEnvironment(connection: target.connection, workspace: ".summary-workspace")
            let runner = AgentGenerationRunner(integration: client.integration)
            return try await runner.triageAutoArchive(
                source: generationSource,
                input: encoded,
                model: target.model,
                route: target.route,
                environment: environment,
                language: L10n.language
            )
        } catch {
            AppLog.lifecycle.warning("Auto-archive triage failed for \(chat.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            let fallback = AutoArchiveTriage.heuristic(excerpt)
            return fallback.decision == .keepOpen ? fallback : nil
        }
    }

    private func autoArchiveTriageTarget(for chat: Chat) -> (connection: AgentConnectionID, model: String, route: RequestRoute)? {
        let supportedConnections: Set<AgentConnectionID> = [
            AgentIntegrationFactory.codexProfile.connection,
            AgentIntegrationFactory.claudeProfile.connection
        ]
        func isReady(_ connection: AgentConnectionID) -> Bool {
            let status = agentState(connection)
            return status.connected && status.authenticated && supportedConnections.contains(connection)
        }
        if let override = state.resolvedArchiveSummaryModel, isReady(override.connection) {
            return (override.connection, override.model, .direct)
        }
        if let own = chat.nativeSession?.connection, isReady(own) {
            return (own, generationModel(for: chat), chat.route ?? .direct)
        }
        let codex = AgentIntegrationFactory.codexProfile.connection
        if isReady(codex) {
            return (codex, state.model.isEmpty ? CodexModelDefaults.model : state.model, .direct)
        }
        let claude = AgentIntegrationFactory.claudeProfile.connection
        if isReady(claude) {
            let configured = state.claudeModel ?? ""
            let model = modelCatalog(claude)?.resolveModel(configured) ?? configured
            if !model.isEmpty { return (claude, model, .direct) }
        }
        return nil
    }

    /// Periodic hourly pass that archives inactive chats while the app runs, with a catch-up pass after Mac wake.
    func startAutoArchiveClock() {
        if autoArchiveWakeObserver == nil {
            autoArchiveWakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.restartAutoArchiveClock(initialDelay: self?.autoArchiveWakeDelay ?? .seconds(30)) }
            }
        }
        guard autoArchiveTask == nil else { return }
        restartAutoArchiveClock(initialDelay: autoArchiveInitialDelay)
    }

    func restartAutoArchiveClock(initialDelay: Duration) {
        autoArchiveTask?.cancel()
        autoArchiveTask = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: initialDelay) } catch { return }
            while !Task.isCancelled {
                if !self.shuttingDown {
                    _ = await self.runAutoArchivePass()
                }
                do { try await Task.sleep(for: self.autoArchiveInterval) } catch { return }
            }
        }
    }

    func stopAutoArchiveClock() {
        autoArchiveTask?.cancel()
        autoArchiveTask = nil
        if let observer = autoArchiveWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            autoArchiveWakeObserver = nil
        }
    }
}
