import AppKit
import Foundation
import AgentContract
import AppCore

extension Chat {
    /// The inactivity delay of auto-archiving counts from here.
    var autoArchiveClockStart: Date { max(updated, webSince ?? .distantPast, readAt ?? .distantPast, restoredAt ?? .distantPast) }
}

extension WorkspaceModel {
    func toggleChatKeepActive(_ id: String) {
        // The coordinator always keeps its protection.
        guard chat(id)?.isCoordinator != true, chat(id)?.isWakeupAudit != true else { return }
        if state.toggleChatKeepActive(id) { persist() }
    }

    func setAutoArchiveEnabled(_ enabled: Bool) {
        guard state.isAutoArchiveEnabled != enabled else { return }
        state.autoArchiveInactiveChats = enabled
        persist()
    }

    func setAutoArchiveTimeout(_ timeout: AutoArchiveTimeout) {
        guard state.resolvedAutoArchiveTimeout != timeout else { return }
        state.autoArchiveTimeoutMinutes = timeout.rawValue
        state.autoArchiveTimeoutHours = timeout.legacyHours
        persist()
    }

    func startAutoArchiveControlWatcher() {
        autoArchiveControlWatcher?.cancel()
        autoArchiveControlWatcher = Self.watchWrites(to: autoArchiveControlDirectory) { [weak self] in self?.processAutoArchiveControlRequests() }
    }

    func processAutoArchiveControlRequests() {
        guard !shuttingDown else { return }
        for request in AutoArchiveControlInbox.take(directory: autoArchiveControlDirectory) {
            let reply = answerAutoArchiveControl(request)
            AppLog.lifecycle.notice("Auto-archive setting asked by \(request.sourceChatID, privacy: .public): \(reply.status.rawValue, privacy: .public), on \(reply.enabled, privacy: .public), \(reply.timeoutMinutes, privacy: .public) min")
            do { try AutoArchiveControlInbox.answer(reply, directory: autoArchiveControlDirectory) }
            catch { AppLog.lifecycle.error("Auto-archive answer not saved: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// `configure_auto_archive`: the same setting as in the archive, for the chats that have the app-state tools.
    func answerAutoArchiveControl(_ request: AutoArchiveControlRequest) -> AutoArchiveControlReply {
        func reply(_ status: AutoArchiveControlReply.Status, _ message: String) -> AutoArchiveControlReply {
            AutoArchiveControlReply(id: request.id, status: status, message: message, enabled: state.isAutoArchiveEnabled, timeout: state.resolvedAutoArchiveTimeout)
        }
        guard !shuttingDown, let source = chat(request.sourceChatID), mayUseAppStateControls(source) else {
            return reply(.refused, L10n.text("Этот чат не может менять автоархивирование.", "This chat cannot change auto-archiving."))
        }
        if source.isCoordinator, coordinator.activeTurn?.trigger != .user { return reply(.refused, Self.coordinatorTriggerRefusal) }
        let timeout = request.timeoutMinutes.flatMap(AutoArchiveTimeout.init(rawValue:))
        guard request.timeoutMinutes == nil || timeout != nil else {
            return reply(.refused, L10n.text("Такого срока нет.", "This timeout does not exist."))
        }
        let before = (state.isAutoArchiveEnabled, state.resolvedAutoArchiveTimeout)
        if let enabled = request.enabled { setAutoArchiveEnabled(enabled) }
        if let timeout { setAutoArchiveTimeout(timeout) }
        return before == (state.isAutoArchiveEnabled, state.resolvedAutoArchiveTimeout)
            ? reply(.unchanged, L10n.text("Настройка не изменилась.", "The setting did not change."))
            : reply(.done, L10n.text("Настройка изменена.", "The setting is changed."))
    }

    /// The gate of `--auto-archive-control` and `--cold-offload-control`, checked again when the request arrives: the role may have changed since the launch.
    func mayUseAppStateControls(_ chat: Chat) -> Bool {
        guard !chat.isArchived, !chat.isScheduledRecord, chat.chatSearch != true, chat.autonomyBacklogItemKey == nil, !chat.isBatchIntegrator,
              !jobLedger.runs.contains(where: { $0.threadID == chat.id && $0.status.active }),
              !chat.isCoordinator || chat.id == coordinator.chat?.id, let project = project(chat.projectID) else { return false }
        return ChatDirectory.appStateAllowed(roleID: chat.resolvedRole(in: project, catalog: roleCatalog).id, coordinator: chat.isCoordinator)
    }

    /// Active chats eligible for auto-archiving: done (`ChatState`), inactive longer than `autoArchiveInactivityThreshold`,
    /// not pinned, protected, unread, open or running an active job, and not needed by an unfinished handoff plan, a backlog run or an event in Overview. Never the coordinator.
    func autoArchiveCandidates(now: Date = Date()) -> [String] {
        guard state.isAutoArchiveEnabled, !shuttingDown else { return [] }
        let context = chatStateContext()
        let waitUntilReadJobIDs = Set(jobLedger.jobs.lazy.filter(\.keepsChatsFromAutoArchive).map(\.id))
        var scheduledRunChats: Set<String> = []
        var waitUntilReadChats: Set<String> = []
        var waitUntilReadRecords: Set<UUID> = []
        for run in jobLedger.runs {
            let waitUntilRead = waitUntilReadJobIDs.contains(run.jobID)
            if let threadID = run.threadID {
                scheduledRunChats.insert(threadID)
                if waitUntilRead { waitUntilReadChats.insert(threadID) }
            }
            if waitUntilRead { waitUntilReadRecords.insert(run.id) }
        }
        let backlogChats = Set(autonomyBacklogExecutor.runs.lazy.filter { Self.keepsChatFromAutoArchive($0, now: now) }.compactMap(\.chatID))
        let threshold = autoArchiveInactivityThreshold
        return state.chats.compactMap { chat in
            let isScheduledChat = chat.isScheduledRecord || chat.scheduledJobID != nil || scheduledRunChats.contains(chat.id)
            let waitUntilRead = waitUntilReadChats.contains(chat.id)
                || chat.scheduledRecord.map { waitUntilReadRecords.contains($0) } == true
                || chat.scheduledJobID.map { waitUntilReadJobIDs.contains($0) } == true
            let canArchiveUnread = isScheduledChat && !waitUntilRead
            guard !chat.isArchived,
                  !chat.isCoordinator,
                  !chat.isWakeupAudit,
                  !chat.isProtectedFromAutoArchive,
                  !chat.isPinned,
                  (!chat.hasUnreadResponse || canArchiveUnread),
                  chat.job?.isActive != true,
                  now.timeIntervalSince(chat.autoArchiveClockStart) > threshold,
                  canArchiveChat(chat.id),
                  chatState(chat, context) == .done,
                  !isChatProtectedByActiveHandoffPlan(chat),
                  !backlogChats.contains(chat.id),
                  // The runs are not loaded yet.
                  chat.autonomyBacklogItemKey == nil || autonomyBacklogExecutor.isReady,
                  batchReleases.integrator.chatID != chat.id,
                  !autonomyIntake.overviewEventChatIDs.contains(chat.id),
                  !(chat.id == chatID && !showingPage),
                  !(chat.id == chatID && composer.hasMessage) else { return nil }
            return chat.id
        }
    }

    /// A backlog run that goes on or waits for its delivery keeps its chat; a quarantined one gives the user a week to look at it.
    private static func keepsChatFromAutoArchive(_ run: AutonomyBacklogRun, now: Date) -> Bool {
        switch run.state {
        case .quarantined: now.timeIntervalSince(run.updatedAt) < 7 * 86_400
        case .cancelled, .published, .mergedByUser, .dismissed, .superseded, .handedOffToUser: false
        case .queued, .queuedConflict, .queuedQuotaWait, .queuedCapacityWait, .preparing, .running, .queuedForVerify, .verifying, .queuedForEvaluation, .evaluating,
             .branchReady, .branchReadyUnverified, .awaitingWindow, .installing, .restartIssued, .postRestartSoak, .publishing, .publishedClosePending, .installedUnpublished: true
        }
    }

    /// Runs one auto-archive pass and returns the chat IDs that were confirmed archived. A chat whose latest turn
    /// was not checked yet (`checkTurn`) is checked first; an existing check is reused without a model call.
    @discardableResult
    func runAutoArchivePass(now: Date = Date()) async -> [String] {
        guard !autoArchivePassRunning else { return [] }
        autoArchivePassRunning = true
        defer { autoArchivePassRunning = false }
        let planArchived = await autoArchiveCompletedPlanChats(now: now)
        var toArchive: [String] = []
        for id in autoArchiveCandidates(now: now) {
            guard !shuttingDown, let chat = chat(id) else { continue }
            if !chat.isScheduledRecord {
                guard await checkTurn(id) != nil else { continue }
            }
            // The check may have found a question, and the chat may have changed while it ran.
            if autoArchiveCandidates(now: now).contains(id) { toArchive.append(id) }
        }
        guard !toArchive.isEmpty else { return planArchived }
        await archiveChats(toArchive, autoArchivedAt: now, source: .automatic)
        let archived = toArchive.filter { isArchived($0) }
        if !archived.isEmpty {
            AppLog.lifecycle.notice("Auto-archived \(archived.count, privacy: .public) inactive chat(s)")
        }
        return planArchived + archived
    }

    private enum CompletedPlanStepArchiveDecision {
        case candidate(chatID: String)
        case keepAndMarkEvaluated
        case deferForLater
    }

    private func completedPlanStepArchiveDecision(
        plan: HandoffPlan,
        control: HandoffPlanControl,
        step: HandoffPlanStep,
        context: ChatStateContext
    ) -> CompletedPlanStepArchiveDecision {
        let stepKey = step.id.lowercased()
        let isSkipped = control.skippedStepIDs.contains(stepKey) || control.skippedStepIDs.contains(step.id)
        let isCompleted = step.status == .completed
            || control.manualStepCompletions[stepKey] != nil
            || control.manualStepCompletions[step.id] != nil
        guard !isSkipped, isCompleted else { return .keepAndMarkEvaluated }
        guard let stepChat = stepChat(step, of: plan) else { return .keepAndMarkEvaluated }
        guard stepChat.id != plan.sourceChatID, !stepChat.isCoordinator, !stepChat.isWakeupAudit else { return .keepAndMarkEvaluated }
        if stepChat.isArchived || stepChat.isPinned || stepChat.isProtectedFromAutoArchive || stepChat.restoredAt != nil {
            return .keepAndMarkEvaluated
        }
        let currentState = chatState(stepChat, context)
        if case .inProgress = currentState { return .deferForLater }
        if stepChat.job?.isActive == true
            || isBusy(threadID: stepChat.id)
            || runs[stepChat.id]?.sending == true
            || isChangingChat(stepChat.id)
            || isSummarizingArchiveChat(stepChat.id) {
            return .deferForLater
        }
        // Overview still asks the user to look at this chat; deliverable notices and events without a question link to an archived chat just as well.
        if autonomyIntake.openOverviewEvents.contains(where: { $0.chatID == stepChat.id && $0.kind != .deliverables }) { return .deferForLater }
        // Keep step chats with unresolved errors or open questions unread and unarchived.
        if step.result == .notDone || stepChat.lastTurnFailed == true {
            return .keepAndMarkEvaluated
        }
        if let outcome = stepChat.lastTurnOutcome, outcome != .completed {
            return .keepAndMarkEvaluated
        }
        if case .waiting = currentState {
            return .keepAndMarkEvaluated
        }
        if (stepChat.id == chatID && !showingPage) || (stepChat.id == chatID && composer.hasMessage) {
            return .deferForLater
        }
        guard canArchiveChat(stepChat.id) else { return .deferForLater }
        return .candidate(chatID: stepChat.id)
    }

    /// Automatically marks read and archives cleanly completed step chats when their handoff plan finishes.
    /// Step chats with unresolved errors or open questions remain unread and unarchived.
    @discardableResult
    func autoArchiveCompletedPlanChats(planID: String? = nil, now: Date = Date()) async -> [String] {
        guard !shuttingDown else { return [] }
        if completedPlanAutoArchiveRunning {
            completedPlanAutoArchiveNeedsRevisit = true
            return []
        }
        completedPlanAutoArchiveRunning = true
        defer { completedPlanAutoArchiveRunning = false }

        var allArchived: [String] = []
        var targetPlanID = planID?.lowercased()
        while !shuttingDown {
            completedPlanAutoArchiveNeedsRevisit = false
            let plans = handoffPlans.filter { plan in
                if let targetPlanID, plan.id.lowercased() != targetPlanID { return false }
                let control = handoffPlanControl(for: plan.id)
                return !control.isWithdrawn && (control.finishedAt != nil || plan.isFinished(control: control))
            }
            var evaluated: [(planKey: String, stepKey: String)] = []
            var pendingChecks: [(plan: HandoffPlan, step: HandoffPlanStep, chatID: String)] = []
            var seenChatIDs: Set<String> = []
            let initialContext = chatStateContext()

            for plan in plans {
                await collectAndSurfacePlanDeliverables(for: plan, now: now)
                let planKey = plan.id.lowercased()
                let control = handoffPlanControl(for: planKey)
                for step in plan.steps {
                    let stepKey = step.id.lowercased()
                    guard !control.completionArchiveEvaluatedStepIDs.contains(stepKey) else { continue }
                    switch completedPlanStepArchiveDecision(plan: plan, control: control, step: step, context: initialContext) {
                    case .candidate(let id):
                        if seenChatIDs.insert(id).inserted {
                            pendingChecks.append((plan, step, id))
                        }
                    case .keepAndMarkEvaluated:
                        evaluated.append((planKey, stepKey))
                    case .deferForLater:
                        break
                    }
                }
            }

            var toArchive: [(planKey: String, stepKey: String, chatID: String)] = []
            for item in pendingChecks {
                guard !shuttingDown, let currentChat = chat(item.chatID) else { continue }
                if !currentChat.isScheduledRecord {
                    guard await checkTurn(item.chatID) != nil else { continue }
                }
                let planKey = item.plan.id.lowercased()
                let stepKey = item.step.id.lowercased()
                let latestPlan = handoffPlan(id: planKey) ?? item.plan
                let latestControl = handoffPlanControl(for: planKey)
                guard !latestControl.isWithdrawn,
                      latestControl.finishedAt != nil || latestPlan.isFinished(control: latestControl),
                      let latestStep = latestPlan.step(id: stepKey) else { continue }
                switch completedPlanStepArchiveDecision(plan: latestPlan, control: latestControl, step: latestStep, context: chatStateContext()) {
                case .candidate(let id):
                    toArchive.append((planKey, stepKey, id))
                case .keepAndMarkEvaluated:
                    evaluated.append((planKey, stepKey))
                case .deferForLater:
                    break
                }
            }

            if !toArchive.isEmpty {
                await archiveChats(toArchive.map(\.chatID), autoArchivedAt: now, markReadAt: now, source: .automatic)
                var newlyArchived: [String] = []
                for entry in toArchive where isArchived(entry.chatID) {
                    evaluated.append((entry.planKey, entry.stepKey))
                    newlyArchived.append(entry.chatID)
                }
                if !newlyArchived.isEmpty {
                    allArchived.append(contentsOf: newlyArchived)
                    AppLog.lifecycle.notice("Auto-marked read and archived \(newlyArchived.count, privacy: .public) completed plan chat(s)")
                }
            }

            if !evaluated.isEmpty {
                var changed = false
                for (planKey, stepKey) in evaluated {
                    mutateHandoffPlanControl(for: planKey) { control in
                        if control.completionArchiveEvaluatedStepIDs.insert(stepKey).inserted {
                            changed = true
                        }
                    }
                }
                if changed { persist() }
            }

            guard completedPlanAutoArchiveNeedsRevisit else { break }
            targetPlanID = nil
        }
        return allArchived
    }

    /// Periodic pass that archives inactive chats while the app runs, with a catch-up pass after Mac wake.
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
                    await self.releaseIdleShippedWarmSlots()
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
