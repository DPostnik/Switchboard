import AgentContract
import AppCore
import Foundation

private struct SanitizedShadowEvalExport: Codable, Sendable {
    var schemaVersion: Int
    var decisionID: String
    var exportedAt: String
    var mode: String
    var trigger: String?
    var action: String
    var title: String
    var rationale: String?
    var itemKey: String?
    var userFeedback: String?
    var overrideReason: String?
    var outcomeStatus: String?
    var createdAt: String
}

enum AssistantBriefingFailure: LocalizedError, Equatable {
    case notFound, digestMismatch, feedbackRequired, alreadyRedone, notRedoable, settling, poolUnavailable, planUnavailable, storage
    case confirmation(DirectConfirmationRefusal)

    var errorDescription: String? {
        switch self {
        case .notFound: L10n.text("Эта запись уже недоступна. Обнови страницу.", "This entry is no longer available. Refresh the page.")
        case .digestMismatch: L10n.text("С момента просмотра всё изменилось. Проверь ещё раз и повтори.", "This changed after you opened it. Review it again and retry.")
        case .feedbackRequired: L10n.text("Напиши, что нужно сделать иначе.", "Say what should be done differently.")
        case .alreadyRedone: L10n.text("Переделка этого решения уже запрошена.", "A redo of this decision was already requested.")
        case .notRedoable: L10n.text("Это решение нельзя переделать.", "This decision cannot be redone.")
        case .settling: L10n.text("Изменение сейчас устанавливается или публикуется. Повтори позже.", "The change is being installed or published now. Try again later.")
        case .poolUnavailable: L10n.text("Опубликованное изменение этого проекта приложение отменить не может.", "The app cannot take back a published change of this project.")
        case .planUnavailable: L10n.text("План больше не ждёт ответа.", "The plan no longer waits for an answer.")
        case .storage: L10n.text("Не удалось записать изменение. Повтори попытку.", "The change could not be saved. Try again.")
        case .confirmation(let refusal): refusal.localizedMessage()
        }
    }
}

// MARK: - Briefing

extension WorkspaceModel {
    /// The facts come from the app's own records, so the page also works while the assistant is off. Nil `projectIDs`: all projects.
    func assistantBriefing(projectIDs: Set<UUID>? = nil, now: Date = Date()) async -> AssistantBriefing {
        let ledger = autonomyIntake.ledger, cutoff = AssistantBriefingBuilder.cutoff(now: now)
        await autonomyIntake.settle()
        let runs = (try? await ledger.completedBacklogRuns(since: cutoff)) ?? []
        let entries = (try? await ledger.batchPoolEntries(since: cutoff)) ?? []
        let stored = (try? await ledger.assistantBriefingItems()) ?? []
        let decisions = ((try? await ledger.assistantDecisions()) ?? []).filter { $0.dismissedAt == nil && $0.createdAt >= cutoff }
        let incidents = (try? await ledger.resolvedIncidents(since: cutoff)) ?? []
        let plans = (try? await ledger.assistantRuns(states: [.waitingUserPlan])) ?? []
        let dismissed = (try? await ledger.dismissedBriefingEpisodeKeys()) ?? []
        let projects = Dictionary(uniqueKeysWithValues: state.projects.filter { !$0.isRemoved && projectIDs?.contains($0.id) ?? true }.map { ($0.id, $0) })
        var briefing = AssistantBriefingBuilder.build(
            shipped: shippedItems(projects, entries: entries, runs: runs, stored: stored, dismissed: dismissed, cutoff: cutoff),
            decisionsMade: decisionItems(projects, decisions.filter { $0.mode == .live }, runs: runs, entries: entries) + groomedItems(projects, runs: runs, now: now),
            fixedInBackground: fixedItems(projects, entries: entries, stored: stored, incidents: incidents),
            shadowReviewItems: decisionItems(projects, decisions.filter { $0.mode == .shadow }, runs: runs, entries: entries),
            needsYou: releaseItems(projects, now: now) + runItems(projects) + planItems(projects, plans)
                + openDecisionItems(projects, isComplete: projectIDs == nil, now: now) + chatItems(projects, isComplete: projectIDs == nil, now: now),
            dismissedKeys: dismissed, now: now)
        // Only the items that stay, because each one may need git.
        let videos = AssistantVideoGuideRunner(dataRoot: backupDataRoot).artifacts(now: now)
        for index in briefing.shipped.indices {
            let item = briefing.shipped[index]
            guard let repository = UUID(uuidString: item.projectID).flatMap({ projects[$0] })?.path else { continue }
            let bullets = await AssistantFeatureRecapReader.shared.bullets(commit: item.shippedSHA, repository: repository, text: item.detail, title: item.title)
            briefing.shipped[index].recapBullets = bullets.isEmpty ? nil : bullets
            if let video = videos.first(where: { $0.explains(item) }) { briefing.shipped[index].hasVideoGuide = true; briefing.shipped[index].videoGuideID = video.id }
        }
        return briefing
    }

    private func shippedItems(_ projects: [UUID: Project], entries: [BatchPoolEntry], runs: [AutonomyBacklogRun], stored: [AssistantBriefingItemRecord],
                              dismissed: Set<String>, cutoff: Date) -> [AssistantBriefingShippedItem] {
        func published(_ commit: String?) -> String {
            commit.map { L10n.text("Опубликовано: \($0.prefix(8))", "Published: \($0.prefix(8))") } ?? L10n.text("Опубликовано", "Published")
        }
        var result = entries.filter { $0.status == .shipped }.compactMap { entry in
            projects[entry.projectID].map { project in
                AssistantBriefingShippedItem(episodeKey: BatchPoolEntry.episodeKey(entry.entryID), sourceKind: .batchPool, projectID: project.id.uuidString, projectName: project.name,
                                             title: entry.title, summary: published(entry.shippedSHA), detail: entry.verifyHint, chatID: poolAuthorChatID(for: entry),
                                             planID: SlotOwnerID.planID(of: entry.ownerID), shippedSHA: entry.shippedSHA, timestamp: entry.updatedAt)
            }
        }
        result += runs.compactMap { run in
            projects[run.projectID].map { project in
                .init(episodeKey: "backlog-run:" + run.runID.uuidString, sourceKind: .backlogExecution, projectID: project.id.uuidString, projectName: project.name,
                      title: autonomyBacklogExecutor.title(of: run), summary: published(run.publishedCommit), detail: run.evaluationSummary, chatID: run.chatID,
                      itemKey: run.itemKey, shippedSHA: run.publishedCommit, timestamp: run.updatedAt)
            }
        }
        result += overviewCompletedPlans.compactMap { plan in
            projects[plan.projectID].map { project in
                .init(episodeKey: "handoff-plan-completed:" + plan.id.lowercased(), sourceKind: .handoffPlan, projectID: project.id.uuidString, projectName: project.name,
                      title: plan.title, summary: plan.statusLabel, detail: plan.finalSummary, planID: plan.id, timestamp: plan.finishedAt)
            }
        }
        // By index: filtering the elements copies every chat of the archive.
        result += state.chats.indices.lazy.filter { self.state.chats[$0].isLaunchedByCoordinator }.compactMap { index in
            let chat = self.state.chats[index]
            return projects[chat.projectID].flatMap { AssistantBriefingBuilder.childChatShippedItem(chat: chat, projectName: $0.name, cutoff: cutoff, dismissedKeys: dismissed) }
        }
        result += stored.filter { $0.kind == .shipped }.compactMap { item in
            projects[item.projectID].map { project in
                .init(episodeKey: item.episodeKey, sourceKind: .assistantBriefing, projectID: project.id.uuidString, projectName: project.name, title: item.title,
                      detail: item.detail, chatID: item.chatID, timestamp: item.updatedAt)
            }
        }
        return result
    }

    private func decisionItems(_ projects: [UUID: Project], _ decisions: [AssistantDecisionRecord], runs: [AutonomyBacklogRun], entries: [BatchPoolEntry]) -> [AssistantBriefingDecisionItem] {
        decisions.compactMap { decision in
            guard let project = projects[decision.projectID] else { return nil }
            let publication = assistantPublication(of: decision, runs: runs, entries: entries)
            return .init(decision, projectName: project.name, shippedSHA: publication.commit, runState: publication.state,
                         canTakeBackPublished: project.id == autonomyBacklogExecutor.hostProject)
        }
    }
    private func groomedItems(_ projects: [UUID: Project], runs: [AutonomyBacklogRun], now: Date) -> [AssistantBriefingDecisionItem] {
        autoReadyOverviewItems().filter { projects[$0.projectID] != nil }.map {
            .init(groomedItemKey: $0.id, projectID: $0.projectID.uuidString, projectName: $0.projectName, title: $0.title, rationale: $0.summary, chatID: $0.chatID,
                  outcomeStatus: $0.phase.rawValue, timestamp: min($0.updatedAt, now))
        } + runs.filter { $0.isAutoReadyLight == true }.compactMap { run in
            projects[run.projectID].map {
                .init(groomedItemKey: run.itemKey, projectID: $0.id.uuidString, projectName: $0.name, title: autonomyBacklogExecutor.title(of: run), rationale: run.evaluationSummary,
                      chatID: run.chatID, shippedSHA: run.publishedCommit, outcomeStatus: run.state.rawValue, timestamp: run.updatedAt)
            }
        }
    }

    private func fixedItems(_ projects: [UUID: Project], entries: [BatchPoolEntry], stored: [AssistantBriefingItemRecord], incidents: [AutonomyIncident]) -> [AssistantBriefingFixedItem] {
        var result: [AssistantBriefingFixedItem] = stored.filter { $0.kind == .fixedBackground }.compactMap { item in
            projects[item.projectID].map {
                .init(episodeKey: item.episodeKey, sourceKind: .assistantBriefing, projectID: $0.id.uuidString, projectName: $0.name, title: item.title, detail: item.detail,
                      chatID: item.chatID, timestamp: item.updatedAt)
            }
        }
        result += incidents.compactMap { incident in
            incident.projectID.flatMap { projects[$0] }.map {
                .init(episodeKey: "incident:" + incident.id.uuidString, sourceKind: .selfHealing, projectID: $0.id.uuidString, projectName: $0.name,
                      title: L10n.text("Сбой устранён: \(incident.code)", "Incident resolved: \(incident.code)"), detail: incident.diagnosis?.outcome.rootCause,
                      chatID: incident.chatID, timestamp: incident.closedAt ?? incident.lastSeen)
            }
        }
        result += entries.filter(\.integratorTouched).compactMap { entry in
            projects[entry.projectID].map {
                .init(episodeKey: "batch-pool-integrated:" + entry.entryID.uuidString, sourceKind: .batchIntegrator, projectID: $0.id.uuidString, projectName: $0.name,
                      title: L10n.text("Конфликт веток решён: \(entry.title)", "Branch conflict resolved: \(entry.title)"), chatID: poolAuthorChatID(for: entry), timestamp: entry.updatedAt)
            }
        }
        result += (state.coordinatorActions ?? []).filter { $0.mode == .autonomous && $0.outcome == .done }.compactMap { action in
            chat(action.chatID).flatMap { projects[$0.projectID] }.map {
                .init(episodeKey: "coordinator-action:" + action.id, sourceKind: .stallRecovery, projectID: $0.id.uuidString, projectName: $0.name,
                      title: action.title() + ": " + action.chatTitle, detail: action.summary.isEmpty ? action.reason : action.summary, chatID: action.chatID, timestamp: action.createdAt)
            }
        }
        for project in projects.values {
            guard let snapshot = verificationObserver.snapshots[project.path] else { continue }
            result += (snapshot.status?.train_runs ?? []).filter { snapshot.cancelledOrphanTrainIDs.contains($0.id) }.compactMap { train in
                (train.updated_at ?? train.created_at).map {
                    .init(episodeKey: "orphan-train:" + train.id, sourceKind: .orphanTrain, projectID: project.id.uuidString, projectName: project.name,
                          title: L10n.text("Брошенный выпуск снят с очереди", "An abandoned release left the queue"), timestamp: Date(timeIntervalSince1970: $0))
                }
            }
        }
        return result
    }

    // MARK: What waits for the user

    /// The running app, the release pool and its queue.
    private func releaseItems(_ projects: [UUID: Project], now: Date) -> [AssistantBriefingNeedsYouItem] {
        var result: [AssistantBriefingNeedsYouItem] = []
        if let breaker = state.autonomyCircuitBreaker, breaker.isOpen {
            result.append(.init(id: "breaker", kind: .watchdog, title: L10n.text("Автономия остановлена", "Autonomy stopped"),
                                summary: L10n.text("Сбои повторялись. Проверь причину и сними паузу.", "Failures kept coming. Check the cause and clear the pause."),
                                createdAt: breaker.openedAt ?? now, episodeKey: "breaker", canDirectApprove: true, actions: ["clear_autonomy_pause"]))
        }
        if let host = autonomyBacklogExecutor.hostProject.flatMap({ projects[$0] }) {
            let pool = batchReleases, unpublished = pool.unpublishedActionInfo()
            if let unpublished {
                let members = unpublished.entryIDs.compactMap(pool.entry), key = members.lazy.flatMap { $0.episodeKeys ?? [] }.first { $0.hasPrefix(BatchPoolEntry.unpublishedEpisodePrefix) }
                result.append(.init(id: "unpublished:" + unpublished.confirmDigest, kind: .installedUnpublished, projectID: host.id.uuidString, projectName: host.name,
                                    title: L10n.text("Установлено, но не опубликовано: \(members.count)", "Installed but not published: \(members.count)"), detail: unpublished.titles.joined(separator: "\n"),
                                    createdAt: members.map(\.updatedAt).max() ?? now, episodeKey: key ?? members.first.map { BatchPoolEntry.episodeKey($0.entryID) },
                                    confirmDigest: unpublished.confirmDigest, canDirectApprove: true, actions: ["publish_unpublished", "dismiss"]))
            }
            for entry in pool.entries where !pool.isAcknowledged(entry) && !entry.awaitsIntegrator && unpublished?.entryIDs.contains(entry.entryID) != true {
                let kind: AssistantNeedsYouKind
                switch entry.status {
                case .installedUnpublished: kind = .installedUnpublished
                case .reverted: kind = .rollback
                case .failed, .conflict, .needsAttention: kind = .batchFailure
                case .ready, .waitingForQueue, .building, .stagedAwaitingRestart, .soak, .awaitingManualLive, .shipped, .withdrawn: continue
                }
                result.append(.init(id: BatchPoolEntry.episodeKey(entry.entryID), kind: kind, projectID: host.id.uuidString, projectName: host.name, title: entry.title,
                                    summary: entry.detail ?? entry.status.rawValue, createdAt: entry.createdAt, updatedAt: entry.updatedAt, episodeKey: BatchPoolEntry.episodeKey(entry.entryID),
                                    chatID: poolAuthorChatID(for: entry), runID: SlotOwnerID.backlogRunID(of: entry.ownerID)?.uuidString, planID: SlotOwnerID.planID(of: entry.ownerID),
                                    actions: ["open_chat", "dismiss"]))
            }
        }
        for project in projects.values {
            guard let train = remoteVerificationTrain(for: project), train.canCancelOrphanTrain == true else { continue }
            let since = verificationObserver.snapshots[project.path]?.status?.active_train.flatMap { $0.updated_at ?? $0.created_at }.map(Date.init(timeIntervalSince1970:)) ?? now
            result.append(.init(id: "orphan-train:" + train.id, kind: .orphanTrain, projectID: project.id.uuidString, projectName: project.name,
                                title: L10n.text("Брошенный выпуск держит очередь", "An abandoned release holds the queue"), summary: train.state, createdAt: since, trainID: train.id,
                                canDirectApprove: true, actions: ["cancel_orphan_train"]))
        }
        return result
    }

    /// Runs of the backlog that only the user moves on.
    private func runItems(_ projects: [UUID: Project]) -> [AssistantBriefingNeedsYouItem] {
        autonomyBacklogExecutor.runs.compactMap { run in
            guard let project = projects[run.projectID] else { return nil }
            let kind: AssistantNeedsYouKind, files: [String]?, actions: [String]
            switch run.state {
            case .installedUnpublished: (kind, files, actions) = (.installedUnpublished, nil, ["retry_publish", "release_to_user", "discard"])
            case .quarantined where AutonomyBacklogExecutor.awaitsNetworkDecision(run):
                let hasCode = run.clonePath != nil && !AutonomyBacklogExecutor.isSealed(run)
                (kind, files, actions) = (.needsNetwork, nil, hasCode ? ["run_standard_role", "take_over", "discard"] : ["run_standard_role", "discard"])
            // The user's own chat has the work.
            case .quarantined where run.quarantineReason != .userTookOver:
                if AutonomyBacklogRunsView.goesToCoordinator(run) {
                    (kind, files, actions) = (.quarantine, run.redProtectedFiles, ["coordinator", "release_to_user", "discard"])
                } else {
                    let hasCode = run.clonePath != nil && !AutonomyBacklogExecutor.isSealed(run)
                    (kind, files, actions) = (.quarantine, run.redProtectedFiles, hasCode ? ["take_over", "release_to_user", "discard"] : ["retry", "discard"])
                }
            case .branchReady where run.awaitsYellowApproval: (kind, files, actions) = (.yellowBranchReady, run.yellowProtectedFiles, ["merge_branch", "take_over", "discard"])
            default: return nil
            }
            return .init(id: "run:" + run.runID.uuidString, kind: kind, projectID: project.id.uuidString, projectName: project.name, title: autonomyBacklogExecutor.title(of: run),
                         summary: run.quarantineReason?.localizedDescription() ?? "", detail: run.lastFailureDetail ?? run.evaluationSummary, createdAt: run.createdAt, updatedAt: run.updatedAt,
                         episodeKey: kind == .needsNetwork ? AutonomyBacklogExecutor.needsNetworkEpisode(run.runID) : nil, chatID: run.chatID, itemKey: run.itemKey, runID: run.runID.uuidString,
                         files: files, workerRoleID: run.workerRoleID, canDirectApprove: kind == .needsNetwork || kind == .yellowBranchReady, actions: actions)
        }
    }

    private func planItems(_ projects: [UUID: Project], _ runs: [AssistantRunRecord]) -> [AssistantBriefingNeedsYouItem] {
        runs.compactMap { run in
            guard let project = projects[run.projectID], let plan = Self.refactorPlan(run) else { return nil }
            let files = plan.steps.flatMap(\.files).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            return .init(id: "assistant-plan:" + run.id.uuidString, kind: .planGate, projectID: project.id.uuidString, projectName: project.name,
                         title: L10n.text("Ассистент предлагает план: шагов \(plan.steps.count)", "The assistant proposes a plan: \(plan.steps.count) steps"),
                         summary: plan.steps.first?.title ?? "", createdAt: run.createdAt, updatedAt: run.updatedAt, episodeKey: "assistant-plan:" + run.id.uuidString,
                         chatID: run.auditChatID, itemKey: plan.itemKey, runID: run.id.uuidString, digest: plan.digest, planSteps: plan.steps, files: files,
                         workerRoleID: plan.workerRoleID, canDirectApprove: true, actions: ["approve_plan", "dismiss_plan"])
        }
    }
    private static func refactorPlan(_ run: AssistantRunRecord) -> AssistantRefactorPlan? {
        run.intentJSON.flatMap { try? JSONDecoder().decode(AssistantRefactorPlan.self, from: Data($0.utf8)) }
    }

    /// Items and incidents that wait for a decision, and the events about everything else. The builder drops an event whose matter has its own item.
    private func openDecisionItems(_ projects: [UUID: Project], isComplete: Bool, now: Date) -> [AssistantBriefingNeedsYouItem] {
        var result: [AssistantBriefingNeedsYouItem] = autonomyDecisionItems(projectID: nil).compactMap { item -> AssistantBriefingNeedsYouItem? in
            switch item {
            case .backlog(let entry, let isReady):
                guard let project = projects[entry.projectID] else { return nil }
                return .init(id: item.id, kind: .needsDecision, projectID: project.id.uuidString, projectName: project.name, title: entry.item.title,
                             summary: entry.spec?.decisionQuestions.first?.question ?? (isReady ? L10n.text("Готова к запуску", "Ready to start") : ""), detail: entry.spec?.summary ?? entry.item.details,
                             createdAt: now, itemKey: entry.item.itemKey, digest: entry.item.contentHash, files: entry.spec?.predictedFiles, actions: ["decide_item"])
            case .incident(let incident):
                let project = incident.projectID.flatMap { projects[$0] }
                guard project != nil || incident.projectID == nil && isComplete else { return nil }
                let kind: AssistantNeedsYouKind = incident.state == .installedUnpublished ? .installedUnpublished : incident.state == .quarantined ? .quarantine : .needsDecision
                return .init(id: item.id, kind: kind, projectID: project?.id.uuidString, projectName: project?.name,
                             title: L10n.text("Сбой приложения: \(incident.code)", "Incident of the app: \(incident.code)"), detail: incident.diagnosis?.outcome.recommendedUserAction ?? incident.detail,
                             createdAt: incident.firstSeen, updatedAt: incident.lastSeen, chatID: incident.chatID, itemKey: AutonomyBacklogRun.incidentItemKey(incident.id), actions: ["open_incident", "dismiss"])
            }
        }
        result += overviewAutonomyDecisions.compactMap { event -> AssistantBriefingNeedsYouItem? in
            let project = event.projectID.flatMap { projects[$0] }
            guard project != nil || event.projectID == nil else { return nil }
            let digest = batchReleases.unpublishedActionInfo(for: event)?.confirmDigest, isRampLift = event.episodeKey == AssistantEpisodeKey.rampLiftCard
            return .init(id: "event:" + event.id.uuidString, kind: AssistantNeedsYouKind(event), projectID: project?.id.uuidString, projectName: project?.name, title: event.title,
                         detail: event.detail, createdAt: event.createdAt, updatedAt: event.updatedAt, episodeKey: event.episodeKey, chatID: event.chatID, planID: event.planID,
                         confirmDigest: digest, canDirectApprove: digest != nil || isRampLift, actions: isRampLift ? ["raise_assistant_ramp", "dismiss"] : ["dismiss"])
        }
        if let report = backlogStore.inboxReconcileReport, report.needsAttention {
            result.append(.init(id: BacklogStore.inboxEpisodeKey, kind: .inboxUnstructured, title: BacklogInboxReconcileReport.attentionTitle, detail: report.attentionDetail,
                                createdAt: now, episodeKey: BacklogStore.inboxEpisodeKey, files: report.problems.map(\.file), actions: ["archive_inbox_note", "dismiss"]))
        }
        return result
    }

    private func chatItems(_ projects: [UUID: Project], isComplete: Bool, now: Date) -> [AssistantBriefingNeedsYouItem] {
        var result: [AssistantBriefingNeedsYouItem] = []
        func add(_ id: String, _ kind: AssistantNeedsYouKind, _ chat: Chat, title: String? = nil, _ summary: String, at date: Date? = nil, episodeKey: String? = nil, actions: [String]) {
            guard let project = projects[chat.projectID] else { return }
            result.append(.init(id: id, kind: kind, projectID: project.id.uuidString, projectName: project.name, title: title ?? chat.title, summary: summary,
                                createdAt: date ?? chat.updated, episodeKey: episodeKey, chatID: chat.id, actions: actions))
        }
        for action in pending {
            guard let chat = chat(action.threadID) else { continue }
            let isQuestion = if case .questions = action.interaction.kind { true } else { false }
            add("pending:" + action.id, isQuestion ? .chatQuestion : .chatApproval, chat, attentionDetail(chat) ?? action.title, actions: ["open_chat"])
        }
        for review in settingsProposals {
            let asking = review.requestingChat(in: state.chats), id = asking?.projectID ?? review.projects.first?.projectID
            let project = id.flatMap { projects[$0] }
            guard project != nil || id == nil && isComplete else { continue }
            result.append(.init(id: Self.settingsProposalNoticeID(review.id), kind: .settingsProposal, projectID: project?.id.uuidString, projectName: project?.name,
                                title: asking?.title ?? L10n.text("Запрос доступа", "Access request"), summary: review.reason ?? L10n.text("Агент просит доступ", "The agent asks for access"),
                                createdAt: asking?.updated ?? now, episodeKey: Self.settingsProposalNoticeID(review.id), chatID: asking?.id, actions: ["review_settings"]))
        }
        for card in handoffProposals where card.replacedAt == nil {
            // The user launches it from the chat that made it.
            guard let source = chat(card.sourceChatID), let project = projects[source.projectID] else { continue }
            result.append(.init(id: "handoff:" + card.id, kind: .chatApproval, projectID: project.id.uuidString, projectName: project.name, title: card.title,
                                summary: L10n.text("Хендофф в \(card.targetProjectName)", "Handoff to \(card.targetProjectName)"), createdAt: card.createdAt, chatID: source.id,
                                planID: card.planID, cardID: card.id, actions: ["launch_handoff", "dismiss"]))
        }
        for item in browserAssist.items where !item.done {
            guard let chat = item.chatID.flatMap(chat) else { continue }
            add("browser:" + item.id, .browserAssist, chat, title: item.tab.site, item.tab.reason, at: item.tab.parkedAt, episodeKey: "browser-assist:" + item.id, actions: ["open_browser", "done"])
        }
        // What a chat waits for is above already, with its own actions.
        let listed = Set(result.compactMap(\.chatID))
        for (chat, waiting) in attentionChats where !listed.contains(chat.id) {
            add("chat:" + chat.id, waiting == .approval ? .chatApproval : .chatQuestion, chat, attentionDetail(chat) ?? waiting.title, actions: ["open_chat"])
        }
        for alert in pullRequests.openAlerts {
            guard let chat = chat(alert.chatID) else { continue }
            add("pull-request:" + alert.id.uuidString, .prAlert, chat, title: "#\(alert.number) \(alert.title)", alert.kind.rawValue, at: alert.lastSeen,
                episodeKey: "pull-request:" + alert.id.uuidString, actions: ["open_url", "dismiss"])
        }
        for project in overviewModuleProjects where projects[project.id] != nil {
            result += (projectOverviews.snapshots[project.id]?.cards ?? []).map {
                .init(id: "card:\(project.id.uuidString):\($0.id)", kind: .projectCard, projectID: project.id.uuidString, projectName: project.name, title: $0.title, summary: $0.summary ?? "",
                      detail: $0.body, createdAt: $0.createdAt ?? now, cardID: $0.id, digest: $0.digest, actions: $0.actions.map(\.id))
            }
        }
        return result
    }

    // MARK: - Status and settings

    /// Both followers build a new snapshot: the direct connection listens only to `overviewChanges`, and the cloud waits longer after it.
    private func assistantMatterChanged() {
        overviewChanges.send()
        mobileRemote.requestPublication(immediate: true)
    }

    func assistantStatus(now: Date = Date()) async -> AssistantStatus {
        let ledger = autonomyIntake.ledger, mode = state.resolvedAssistantMode
        let budget = await assistantEngine.budget(mode).map(AssistantBudgetSummary.init) ?? .init()
        let open = (try? await ledger.openAssistantRuns()) ?? []
        return AssistantStatus(
            mode: mode, enabledProjectIDs: state.resolvedAssistantEnabledProjects.map(\.uuidString).sorted(), shadowStartedAt: state.assistantShadowStartedAt,
            shadowExtended: state.isAssistantShadowExtended, liveEnabledAt: state.assistantLiveEnabledAt, rampRaised: state.isAssistantRampRaised,
            shadowFeedback: (try? await ledger.assistantShadowFeedbackCounts()) ?? (0, 0), evals: AssistantEvalGateStatus.load(dataRoot: backupDataRoot), budget: budget,
            openRunsCount: open.count, waitingUserPlansCount: open.count { $0.state == .waitingUserPlan },
            activeRedoCount: ((try? await ledger.activeAssistantRedoDecisions()) ?? []).count, now: now)
    }

    func setOfflineBacklogWorker(projectID: UUID, enabled: Bool) {
        guard let index = state.projects.firstIndex(where: { $0.id == projectID && !$0.isRemoved }), state.projects[index].usesOfflineBacklogWorker != enabled else { return }
        state.projects[index].allowOfflineBacklogWorker = enabled
        persist()
        assistantMatterChanged()
    }

    // MARK: - Chats of the coordinator

    /// Called after a turn that ended without an error. The briefing gets the line without a model, whatever mode the assistant is in.
    func recordCompletedCoordinatorChildChatIfNeeded(_ chatID: String, now: Date = Date()) {
        guard !isCodingWorkerActive(chatID: chatID), let chat = chat(chatID), let project = project(chat.projectID),
              let item = AssistantBriefingBuilder.childChatShippedItem(chat: chat, projectName: project.name, cutoff: .distantPast, dismissedKeys: []) else { return }
        let record = AssistantBriefingItemRecord(kind: .shipped, episodeKey: item.episodeKey, projectID: chat.projectID, title: item.title, detail: item.detail, chatID: chat.id, createdAt: now)
        Task {
            guard await autonomyIntake.commit({ try await $0.saveAssistantBriefingItem(record) }) != nil else { return }
            assistantMatterChanged()
        }
    }

    // MARK: - The user's answers

    func recordAssistantDecisionFeedback(decisionID: UUID, feedback: String, overrideReason: String?, now: Date = Date()) async throws {
        guard let isSaved = await autonomyIntake.commit({ try await $0.recordAssistantFeedback(decisionID, feedback: feedback, overrideReason: overrideReason, now: now) }) else {
            throw AssistantBriefingFailure.storage
        }
        guard isSaved else { throw AssistantBriefingFailure.notFound }
        if let decision = try? await autonomyIntake.ledger.assistantDecision(decisionID), decision.mode == .shadow {
            let run: AssistantRunRecord? = if let runID = decision.runID { try? await autonomyIntake.ledger.assistantRun(runID) } else { nil }
            exportSanitizedShadowEval(decision: decision, run: run, now: now)
        }
        assistantMatterChanged()
    }

    /// Writes a redacted shadow eval case strictly into `<dataRoot>/assistant-eval-exports/shadow-<id>.json` with `0600` permissions (never into git).
    private func exportSanitizedShadowEval(decision: AssistantDecisionRecord, run: AssistantRunRecord?, now: Date) {
        let directory = backupDataRoot.appendingPathComponent("assistant-eval-exports", isDirectory: true)
        let target = directory.appendingPathComponent("shadow-\(decision.id.uuidString.lowercased()).json")
        let temp = directory.appendingPathComponent(".shadow-\(decision.id.uuidString.lowercased())-\(UUID().uuidString.lowercased()).tmp")
        let iso = ISO8601DateFormatter()
        let limit = AssistantDecisionRecord.textLimit
        func clean(_ value: String?) -> String? {
            guard let value else { return nil }
            let trimmed = CodingWorkerRedaction.redact(value).trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(limit))
        }
        let payload = SanitizedShadowEvalExport(
            schemaVersion: 1, decisionID: decision.id.uuidString.lowercased(), exportedAt: iso.string(from: now), mode: decision.mode.rawValue,
            trigger: clean(run?.trigger), action: decision.action, title: clean(decision.title) ?? "", rationale: clean(decision.rationale),
            itemKey: decision.itemKey, userFeedback: clean(decision.userFeedback), overrideReason: clean(decision.overrideReason),
            outcomeStatus: decision.outcomeStatus, createdAt: iso.string(from: decision.createdAt))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = chmod(directory.path, 0o700)
            let data = try encoder.encode(payload)
            let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            try data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < raw.count {
                    let step = write(fd, base.advanced(by: written), raw.count - written)
                    guard step > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    written += step
                }
            }
            guard rename(temp.path, target.path) == 0 else {
                _ = unlink(temp.path)
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            _ = chmod(target.path, 0o600)
        } catch {
            _ = unlink(temp.path)
            AppLog.lifecycle.error("Could not export shadow eval \(decision.id.uuidString, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Closes one entry or a whole block. Decisions of the shadow period leave only one by one, because the user has to judge them.
    func dismissAssistantBriefing(scope: AssistantBriefingDismissScope, id: String?, episodeKey: String?, projectID: UUID?, now: Date = Date()) async throws {
        typealias Entry = (kind: AssistantBriefingItemKind, key: String, project: String, title: String)
        let briefing = await assistantBriefing(projectIDs: projectID.map { [$0] }, now: now)
        let shipped = briefing.shipped.map { Entry(.shipped, $0.episodeKey, $0.projectID, $0.title) }
        let fixed = briefing.fixedInBackground.map { Entry(.fixedBackground, $0.episodeKey, $0.projectID, $0.title) }
        let groomed = briefing.decisionsMade.filter { $0.decisionID == nil }.map { Entry(.shipped, $0.id, $0.projectID, $0.title) }
        var entries: [Entry] = [], storedKinds: [AssistantBriefingItemKind] = [], closesDecisions = false, decisionID: UUID?
        switch scope {
        case .item:
            guard let key = episodeKey ?? id else { throw AssistantBriefingFailure.notFound }
            entries = (shipped + fixed).filter { $0.key == key }
            guard !entries.isEmpty else {
                // Closed before, for example by a repeated click.
                if (try? await autonomyIntake.ledger.dismissedBriefingEpisodeKeys().contains(key)) == true { return }
                throw AssistantBriefingFailure.notFound
            }
        case .decision:
            entries = groomed.filter { $0.key == id }
            decisionID = id.flatMap(UUID.init(uuidString:))
            guard decisionID != nil || !entries.isEmpty else { throw AssistantBriefingFailure.notFound }
        case .shipped: (entries, storedKinds) = (shipped, [.shipped])
        case .fixedInBackground: (entries, storedKinds) = (fixed, [.fixedBackground])
        case .decisionsMade: (entries, closesDecisions) = (groomed, true)
        case .allViewed: (entries, storedKinds, closesDecisions) = (shipped + fixed + groomed, [.shipped, .fixedBackground], true)
        }
        let chosen = entries, kinds = storedKinds, closesAll = closesDecisions, decision = decisionID
        guard await autonomyIntake.commit({ ledger -> Bool in
            for entry in chosen {
                guard let project = UUID(uuidString: entry.project) else { continue }
                try await ledger.dismissAssistantBriefingEpisode(kind: entry.kind, episodeKey: entry.key, projectID: project, title: entry.title, now: now)
            }
            for kind in kinds { try await ledger.dismissAssistantBriefingItems(kind: kind, projectID: projectID, before: now, now: now) }
            if closesAll { try await ledger.dismissAssistantDecisions(projectID: projectID, mode: .live, before: now, now: now) }
            if let decision { try await ledger.dismissAssistantDecision(decision, now: now) }
            return true
        }) != nil else { throw AssistantBriefingFailure.storage }
        assistantMatterChanged()
    }

    /// The user's answer to a plan with the digest that the user saw. An approved plan starts here.
    func handleAssistantPlanAction(runID: UUID, action: AssistantPlanUserAction, expectedDigest: String, now: Date = Date()) async throws -> AssistantRunState {
        let ledger = autonomyIntake.ledger
        guard let run = try await ledger.assistantRun(runID), run.state == .waitingUserPlan, let plan = Self.refactorPlan(run), let project = project(run.projectID) else {
            throw AssistantBriefingFailure.planUnavailable
        }
        guard plan.digest == expectedDigest else { throw AssistantBriefingFailure.digestMismatch }
        switch action {
        case .dismiss:
            guard await assistantEngine.dismissWaitingUserPlan(runID: runID) else { throw AssistantBriefingFailure.planUnavailable }
            assistantMatterChanged()
            return .dismissed
        case .approve:
            var contentHash: String?
            if let key = plan.itemKey { contentHash = try await ledger.backlogWorkItem(key: key)?.contentHash }
            guard let base = await assistantEngine.baseCommit(project),
                  let result = await assistantEngine.approveWaitingUserPlan(runID: runID, approvedDigest: expectedDigest, currentBaseSHA: base, currentContentHash: contentHash) else {
                throw AssistantBriefingFailure.planUnavailable
            }
            if result == .approved {
                let outcome = await startApprovedPlan(plan, runID: runID, project)
                _ = await autonomyIntake.commit { try await $0.setAssistantDecisionOutcome(runID, outcome, now: now) }
            }
            assistantMatterChanged()
            return result
        }
    }

    /// The plan of a backlog item goes into the item, which the user's click makes ready, so the executor works on it with its usual checks. Any other
    /// plan waits as a draft in a new chat: that chat has the rights of the project, not those of the worker in the plan, so the user starts it.
    private func startApprovedPlan(_ plan: AssistantRefactorPlan, runID: UUID, _ project: Project) async -> String {
        let text = (["Approved plan:"] + plan.steps.enumerated().map { index, step in
            "\(index + 1). \(step.title)\n\(step.instructions)" + (step.files.isEmpty ? "" : "\nFiles: " + step.files.joined(separator: ", "))
        }).joined(separator: "\n\n")
        let key = "assistant-plan-approved:" + runID.uuidString
        if let itemKey = plan.itemKey {
            do {
                guard let entry = (autonomyBacklogGrooming.decisions + autonomyBacklogGrooming.groomerReady).first(where: { $0.item.itemKey == itemKey }) else {
                    throw AutonomyBacklogExecutor.ActionFailure.itemChanged
                }
                try await applyBacklogDecision(entry, .ready, detailsAppend: text)
                autonomyBacklogExecutor.reconcile()
                return "approved_queued"
            } catch {
                await tellAssistantMatter(key, L10n.text("План одобрен, но не запущен", "The plan is approved but not started"), error.localizedDescription + "\n\n" + text, projectID: project.id)
                return "approved_not_started"
            }
        }
        let title = plan.steps.first?.title ?? L10n.text("План ассистента", "Plan of the assistant")
        let chatID = await openAssistantChat(project, title: title, text: text, sendsAs: nil)
        await tellAssistantMatter(key, L10n.text("План одобрен: \(title)", "The plan is approved: \(title)"),
                                  chatID != nil ? L10n.text("План лежит черновиком в новом чате. Отправь его, чтобы начать.", "The plan is a draft in a new chat. Send it to start.")
                                      : L10n.text("Чат не создан: нет подключённого агента.", "No chat was created: no agent is connected.") + "\n\n" + text, projectID: project.id, chatID: chatID)
        return chatID != nil ? "approved_drafted" : "approved_not_started"
    }

    /// An interactive chat with the project's own role. `sendsAs`: the ID of the message that is sent at once; nil leaves the text as a draft.
    private func openAssistantChat(_ project: Project, title: String, text: String, sendsAs localID: String?) async -> String? {
        let candidates = [currentAgent] + agentIDs
        guard let agent = candidates.first(where: { client($0) != nil && agentState($0).connected && agentState($0).authenticated }), let client = client(agent) else { return nil }
        let id = UUID().uuidString, role = project.chatRole(roleCatalog)
        let permissions = role.profile(for: project, addOns: Self.projectAddOns(project), sharedRoots: sharedRoots, catalog: roleCatalog)
        let choice = resolveValidatedHandoffModelAndEffort(agent: agent, model: nil, effort: nil, project: project.id)
        do {
            let session = try await client.createSession(projectPath: project.path, permissions: permissions, model: choice.model, route: .direct,
                chatDirectory: initialChatDirectoryArguments(id: id, agent: agent, projectPath: project.path, projectID: project.id, projectName: project.name,
                                                             permissions: permissions, roleID: role.id))
            var chat = Chat(session: session, projectID: project.id, title: title, model: choice.model)
            chat.id = id; chat.effort = choice.effort; chat.route = .direct; chat.inheritsProjectAccess = true
            state.chats.append(chat)
            tokenTotals[id] = .zero
            loadedThreads.insert(id)
            try await store.save(state)
        } catch {
            AppLog.lifecycle.error("No chat for a matter of the assistant: \(error.localizedDescription, privacy: .public)")
            return self.chat(id) == nil ? nil : id
        }
        if let localID {
            let outcome = await deliver(text: text, project: project, threadID: id, localID: localID, selectedModel: choice.model, selectedEffort: choice.effort)
            if outcome.isAcceptedOrQueued { return id }
        }
        updateDraft(chatID: id) { _ in text }
        return id
    }

    private func tellAssistantMatter(_ key: String, _ title: String, _ detail: String, projectID: UUID, chatID: String? = nil) async {
        _ = await autonomyIntake.recordOverviewEvent(.init(episodeKey: key, kind: .userDecision, tone: .warning, title: title, detail: detail, projectID: projectID, chatID: chatID, needsAttention: true))
        refreshDockBadge()
        assistantMatterChanged()
    }

    // MARK: - Redo

    private static func redoOwner(_ decisionID: UUID) -> String { "assistant-redo:" + decisionID.uuidString }

    /// The published commit of the run that the decision started, and how far that run came.
    private func assistantPublication(of decision: AssistantDecisionRecord, runs: [AutonomyBacklogRun], entries: [BatchPoolEntry]) -> (commit: String?, state: AutonomyBacklogExecutionState?) {
        guard let key = decision.itemKey,
              let run = (runs + autonomyBacklogExecutor.runs).filter({ $0.itemKey == key && $0.isAssistantReversible == true && $0.createdAt >= decision.createdAt })
                .max(by: { $0.createdAt < $1.createdAt }) else { return (decision.redoTargetSHA, nil) }
        return (decision.redoTargetSHA ?? run.publishedCommit ?? entries.first { $0.ownerID == SlotOwnerID.backlog(run.runID) && $0.status == .shipped }?.shippedSHA, run.state)
    }
    private func assistantPublication(of decision: AssistantDecisionRecord) async throws -> (commit: String?, state: AutonomyBacklogExecutionState?) {
        let ledger = autonomyIntake.ledger
        if !autonomyBacklogExecutor.isReady { await autonomyBacklogExecutor.reload() }
        return assistantPublication(of: decision, runs: try await ledger.completedBacklogRuns(projectID: decision.projectID, since: decision.createdAt, limit: 1_000),
                                    entries: try await ledger.batchPoolEntries(projectID: decision.projectID, statuses: [.shipped], since: decision.createdAt, limit: 1_000))
    }

    /// Takes back what the assistant decided. Unpublished work ends at once and the matter is open again. A published commit gets a commit that takes
    /// it back, which goes through the release pool; only a confirmed request over the Direct connection may ask for that. `expectedDigest` names
    /// the decision as the user saw it, and the same request never starts twice.
    func redoAssistantDecision(decisionID: UUID, feedback: String, expectedDigest: String, origin: DangerousActionOrigin, confirmationToken: String? = nil,
                               now: Date = Date()) async throws -> AssistantRedoOutcome {
        await autonomyIntake.settle()
        guard let decision = try await autonomyIntake.ledger.assistantDecision(decisionID) else { throw AssistantBriefingFailure.notFound }
        let key = AssistantRedoPolicy.idempotencyKey(decisionID: decisionID, expectedDigest: expectedDigest)
        if decision.redoState != nil { return try Self.repeatedRedo(decision, key) }
        let (project, commit) = try await redoSubject(decision, feedback: feedback, expectedDigest: expectedDigest)
        guard let commit else { return try await reopenUnpublished(decision, feedback, key, now: now) }

        if case .failure(let refusal) = directConfirmationGate.consume(token: confirmationToken, origin: origin, action: AssistantRedoPolicy.confirmationAction,
                                                                       target: AssistantRedoPolicy.confirmationTarget(decisionID: decisionID, expectedDigest: expectedDigest)) {
            throw AssistantBriefingFailure.confirmation(refusal)
        }
        return try await redoPublished(decision, commit, project, feedback, key, now: now)
    }

    /// What the user confirms before a published change is taken back.
    func validatePublishedRedo(decisionID: UUID, feedback: String, expectedDigest: String) async throws -> (decision: AssistantDecisionRecord, shippedSHA: String, project: Project) {
        await autonomyIntake.settle()
        guard let decision = try await autonomyIntake.ledger.assistantDecision(decisionID) else { throw AssistantBriefingFailure.notFound }
        guard decision.redoState == nil else { throw AssistantBriefingFailure.alreadyRedone }
        let (project, commit) = try await redoSubject(decision, feedback: feedback, expectedDigest: expectedDigest)
        // Unpublished work needs no confirmation: `redoAssistantDecision` takes it back.
        guard let commit else { throw AssistantBriefingFailure.notRedoable }
        return (decision, commit, project)
    }

    /// Only for `executeDirectDangerousAction`, which has just used up the one-time confirmation of this redo. It checks everything else again.
    func executeConfirmedPublishedRedo(decisionID: UUID, feedback: String, expectedDigest: String, now: Date = Date()) async throws -> AssistantRedoOutcome {
        let (decision, commit, project) = try await validatePublishedRedo(decisionID: decisionID, feedback: feedback, expectedDigest: expectedDigest)
        return try await redoPublished(decision, commit, project, feedback, AssistantRedoPolicy.idempotencyKey(decisionID: decisionID, expectedDigest: expectedDigest), now: now)
    }

    /// The project of a decision that can be redone now as the user saw it, and its published commit, if any.
    private func redoSubject(_ decision: AssistantDecisionRecord, feedback: String, expectedDigest: String) async throws -> (project: Project, commit: String?) {
        guard !feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AssistantBriefingFailure.feedbackRequired }
        guard AssistantRedoPolicy.isRedoable(decision), let project = project(decision.projectID), !project.isRemoved else { throw AssistantBriefingFailure.notRedoable }
        let (commit, runState) = try await assistantPublication(of: decision)
        guard AssistantRedoPolicy.decisionDigest(decision: decision, shippedSHA: commit, runState: runState) == expectedDigest else { throw AssistantBriefingFailure.digestMismatch }
        guard AssistantRedoPolicy.Publication(shippedSHA: commit, runState: runState) != .settling else { throw AssistantBriefingFailure.settling }
        // The release of the revert would end on `main` of a client.
        guard commit == nil || AssistantActionGate.allowsAutonomousMainDelivery(project.resolvedDeliveryBoundary) else { throw AssistantBriefingFailure.notRedoable }
        guard commit == nil || project.id == autonomyBacklogExecutor.hostProject else { throw AssistantBriefingFailure.poolUnavailable }
        return (project, commit)
    }

    private func redoPublished(_ decision: AssistantDecisionRecord, _ commit: String, _ project: Project, _ feedback: String, _ key: String, now: Date) async throws -> AssistantRedoOutcome {
        assistantRedosInFlight.insert(decision.id)
        defer { assistantRedosInFlight.remove(decision.id) }
        guard try await beginRedo(decision, .redoQueued, key, target: commit, feedback, now: now) else { return try await repeatedRedo(decision.id, key) }
        return await takeBackPublished(decision, commit, project, now: now)
    }

    private static func repeatedRedo(_ decision: AssistantDecisionRecord, _ key: String) throws -> AssistantRedoOutcome {
        guard decision.redoIdempotencyKey == key, let state = decision.redoState.flatMap(AssistantRedoState.init(rawValue:)) else { throw AssistantBriefingFailure.alreadyRedone }
        return .init(decisionID: decision.id, state: state, targetSHA: decision.redoTargetSHA, poolEntryID: decision.redoRunID, isRepeated: true)
    }
    private func repeatedRedo(_ id: UUID, _ key: String) async throws -> AssistantRedoOutcome {
        guard let decision = try await autonomyIntake.ledger.assistantDecision(id) else { throw AssistantBriefingFailure.notFound }
        return try Self.repeatedRedo(decision, key)
    }
    /// False when another request was first.
    private func beginRedo(_ decision: AssistantDecisionRecord, _ state: AssistantRedoState, _ key: String, target: String?, _ feedback: String, now: Date) async throws -> Bool {
        let id = decision.id
        guard let hasBegun = await autonomyIntake.commit({ ledger in
            guard try await ledger.beginAssistantRedo(id, idempotencyKey: key, to: state.rawValue, targetSHA: target, runID: nil, now: now) else { return false }
            try await ledger.recordAssistantFeedback(id, feedback: feedback, overrideReason: decision.overrideReason, now: now)
            return true
        }) else { throw AssistantBriefingFailure.storage }
        return hasBegun
    }

    private func reopenUnpublished(_ decision: AssistantDecisionRecord, _ feedback: String, _ key: String, now: Date) async throws -> AssistantRedoOutcome {
        if let itemKey = decision.itemKey, decision.action == AssistantActionKind.makeReversibleDecisionAndEnqueue.rawValue {
            do { _ = try await autonomyBacklogExecutor.cancelAssistantReversible(itemKey: itemKey) } catch { throw AssistantBriefingFailure.settling }
            // The release may have been faster than the click.
            guard try await assistantPublication(of: decision).commit == nil else { throw AssistantBriefingFailure.digestMismatch }
        }
        guard try await beginRedo(decision, .redoReopened, key, target: nil, feedback, now: now) else { return try await repeatedRedo(decision.id, key) }
        await reopenMatter(decision, feedback, takenBack: nil)
        assistantMatterChanged()
        return .init(decisionID: decision.id, state: .redoReopened)
    }

    /// The feedback goes to the chat of the decision, else to its backlog item, else to a new chat; without an agent a card keeps it.
    private func reopenMatter(_ decision: AssistantDecisionRecord, _ feedback: String, takenBack commit: String?) async {
        let feedback = CodingWorkerRedaction.redact(feedback), localID = "local-user:assistant-redo:" + decision.id.uuidString
        let text = "The user rejected a decision that the Assistant made without them, and wants it done differently.\nDecision: \(decision.title)\n"
            + (commit.map { "Its published commit \($0) was taken back by a new commit on main.\n" } ?? "") + "What the user says:\n" + feedback
        if let chatID = decision.chatID, queueContinuation(chatID, text: text, localID: localID) { return }
        if let itemKey = decision.itemKey, await autonomyIntake.commit({ try await $0.noteBacklogItem(itemKey: itemKey, note: feedback) }) == true {
            await refreshBacklogDecisions()
            overviewChanges.send()
            return
        }
        guard let project = project(decision.projectID) else { return }
        if await openAssistantChat(project, title: decision.title, text: text, sendsAs: localID) != nil { return }
        await tellAssistantMatter("assistant-redo-reopened:" + decision.id.uuidString, L10n.text("Решение снова открыто: \(decision.title)", "The decision is open again: \(decision.title)"),
                                  feedback, projectID: project.id)
    }

    private func takeBackPublished(_ decision: AssistantDecisionRecord, _ commit: String, _ project: Project, now: Date) async -> AssistantRedoOutcome {
        let id = decision.id, entryID = UUID()
        func failed(_ state: AssistantRedoState, _ reason: String) async -> AssistantRedoOutcome {
            await failRedo(decision, from: state, project, reason)
            return .init(decisionID: id, state: .redoFailed, targetSHA: commit, poolEntryID: state == .redoRunning ? entryID : nil)
        }
        let candidate: BatchPoolCandidate
        do { candidate = try await assistantRedoRevert(.init(decisionID: id, repository: project.path, commit: commit)) } catch {
            return await failed(.redoQueued, (error as? BatchPoolCandidate.Refusal)?.message ?? error.localizedDescription)
        }
        // The name of the entry first: after a crash in between there is a redo without an entry, never an entry without its redo.
        guard await autonomyIntake.commit({ try await $0.advanceAssistantRedo(id, from: AssistantRedoState.redoQueued.rawValue, to: AssistantRedoState.redoRunning.rawValue, runID: entryID, now: now) }) == true else {
            return await failed(.redoQueued, AssistantBriefingFailure.storage.localizedDescription)
        }
        let entry = BatchPoolEntry(entryID: entryID, projectID: project.id, ownerID: Self.redoOwner(id), sourceKind: .fixMerge, pinnedHeadSHA: candidate.headSHA, baseSHA: candidate.baseSHA,
                                   patchID: candidate.patchID, title: "Revert: " + decision.title, needsManualLive: candidate.needsManualLive(try? autonomyBacklogExecutor.protectedList(project)),
                                   fastLane: !candidate.files.contains(where: RunningBuild.isAppCode))
        guard case .parked? = await autonomyIntake.commit({ try await $0.parkBatchPoolEntry(entry) }) else { return await failed(.redoRunning, AssistantBriefingFailure.storage.localizedDescription) }
        AppLog.lifecycle.notice("Redo of assistant decision \(id.uuidString, privacy: .public): \(candidate.headSHA, privacy: .public) takes back \(commit, privacy: .public)")
        await autonomyIntake.refresh()
        publishCoordinatorState()
        batchReleases.reconcile()
        monitorAssistantRedos()
        assistantMatterChanged()
        return .init(decisionID: id, state: .redoRunning, targetSHA: commit, poolEntryID: entryID)
    }

    /// `reason` nil: the release pool has told the user already.
    private func failRedo(_ decision: AssistantDecisionRecord, from state: AssistantRedoState, _ project: Project, _ reason: String?) async {
        let id = decision.id, now = Date()
        guard await autonomyIntake.commit({ try await $0.advanceAssistantRedo(id, from: state.rawValue, to: AssistantRedoState.redoFailed.rawValue, now: now) }) == true else { return }
        await AssistantRedoWorktree.release(id, in: project.path)
        if let reason {
            await tellAssistantMatter("assistant-redo-failed:" + id.uuidString, L10n.text("Не удалось отменить: \(decision.title)", "Could not take back: \(decision.title)"), reason, projectID: project.id)
        }
        assistantMatterChanged()
    }

    /// Follows the redos through the release pool. One that takes longer than `redoTimeout` leaves the pool and fails; one that is being installed at
    /// that moment goes on, because its commit may still be published.
    func reconcileAssistantRedos(now: Date = Date()) async {
        let ledger = autonomyIntake.ledger
        for decision in (try? await ledger.activeAssistantRedoDecisions()) ?? [] where !assistantRedosInFlight.contains(decision.id) {
            guard let state = decision.redoState.flatMap(AssistantRedoState.init(rawValue:)), let project = project(decision.projectID) else { continue }
            var entry: BatchPoolEntry?
            if let entryID = decision.redoRunID {
                do { entry = try await ledger.batchPoolEntry(entryID) } catch { continue }
            }
            guard let entry else {
                await failRedo(decision, from: state, project, L10n.text("Приложение закрылось во время отмены. Ничего не опубликовано.", "The app closed during the redo. Nothing was published."))
                continue
            }
            switch entry.status {
            case .shipped:
                let id = decision.id
                guard await autonomyIntake.commit({ try await $0.advanceAssistantRedo(id, from: state.rawValue, to: AssistantRedoState.redoShipped.rawValue, now: now) }) == true else { continue }
                await AssistantRedoWorktree.release(id, in: project.path)
                await reopenMatter(decision, decision.userFeedback ?? "", takenBack: decision.redoTargetSHA)
                assistantMatterChanged()
            case .withdrawn:
                await failRedo(decision, from: state, project, L10n.text("Отмена снята с выпуска. Изменение осталось опубликованным.", "The redo was withdrawn from the release. The change stays published."))
            case .reverted, .failed, .needsAttention, .installedUnpublished: await failRedo(decision, from: state, project, nil)
            case .conflict where !entry.awaitsIntegrator: await failRedo(decision, from: state, project, nil)
            case .ready, .waitingForQueue, .building, .conflict, .stagedAwaitingRestart, .soak, .awaitingManualLive:
                guard AssistantRedoPolicy.isTimedOut(startedAt: decision.redoStartedAt ?? decision.updatedAt, now: now), await batchReleases.withdrawUnpublished(entry.entryID) else { continue }
                await failRedo(decision, from: state, project, L10n.text("Выпуск не начался за 45 минут. Изменение осталось опубликованным.", "The release did not start within 45 minutes. The change stays published."))
            }
        }
    }
    /// Looks at the redos until none is under way.
    func monitorAssistantRedos() {
        guard assistantRedoMonitor == nil else { return }
        assistantRedoMonitor = Task { [weak self] in
            while await self?.followAssistantRedos() == true { try? await Task.sleep(for: .seconds(30)) }
        }
    }
    private func followAssistantRedos() async -> Bool {
        if !shuttingDown {
            await reconcileAssistantRedos()
            if (try? await autonomyIntake.ledger.activeAssistantRedoDecisions().isEmpty) == false { return true }
        }
        assistantRedoMonitor = nil
        return false
    }
}

// MARK: - The commit that takes a change back

/// Makes it in a worktree of its own, so no checkout of the user or of a chat changes. Nothing is pushed here: the release pool publishes the
/// commit like any other, on top of `main`.
enum AssistantRedoWorktree {
    struct Request: Sendable { let decisionID: UUID, repository: String, commit: String }
    enum Failure: LocalizedError, Equatable {
        case notPublished, noIdentity, conflict([String]), git
        var errorDescription: String? {
            switch self {
            case .notPublished: L10n.text("Коммит решения не найден в main.", "The commit of the decision is not on main.")
            case .noIdentity: L10n.text("В git не заданы имя и почта автора.", "Git has no author name and email.")
            case .conflict(let files): L10n.text("Более новые изменения мешают отмене: ", "Newer changes are in the way: ") + files.prefix(5).joined(separator: ", ")
            case .git: L10n.text("Git не смог отменить коммит.", "Git could not take the commit back.")
            }
        }
    }
    private static let changelog = "CHANGELOG.md"
    /// Keeps the commit alive after its worktree is gone.
    static func reference(_ decisionID: UUID) -> String { "refs/switchboard/assistant-redo/" + decisionID.uuidString.lowercased() }

    static func revert(_ request: Request) async throws -> BatchPoolCandidate {
        let repository = request.repository, commit = request.commit
        guard RunningBuild.isCommitID(commit), let base = try? await AutonomyGit.main(in: repository),
              (try? await AutonomyGit.run(["merge-base", "--is-ancestor", commit, base], in: repository)) != nil else { throw Failure.notPublished }
        guard let identity = await AutonomyBacklogExecutor.identity(in: repository) else { throw Failure.noIdentity }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-redo-" + UUID().uuidString).path
        let result: Result<BatchPoolCandidate, any Error>
        do {
            _ = try await AutonomyGit.run(["worktree", "add", "--quiet", "--detach", folder, base], in: repository)
            let candidate = try await makeCommit(request, base: base, in: folder, identity)
            _ = try await AutonomyGit.run(["update-ref", reference(request.decisionID), candidate.headSHA], in: repository)
            result = .success(candidate)
        } catch { result = .failure(error) }
        _ = try? await AutonomyGit.run(["worktree", "remove", "--force", folder], in: repository)
        do { return try result.get() } catch let error as AutonomyVerificationFailure {
            AppLog.lifecycle.error("Redo \(request.decisionID.uuidString, privacy: .public): \(String(describing: error), privacy: .private)")
            throw Failure.git
        }
    }
    static func release(_ decisionID: UUID, in repository: String) async {
        _ = try? await AutonomyGit.run(["update-ref", "-d", reference(decisionID)], in: repository)
    }

    /// The release writes the changelog itself, so the commit may not touch it (`BatchPoolCandidate`), and a conflict in it alone is none.
    private static func makeCommit(_ request: Request, base: String, in folder: String, _ identity: [String: String]) async throws -> BatchPoolCandidate {
        func git(_ arguments: [String]) async throws { _ = try await AutonomyGit.run(arguments, in: folder, environment: identity) }
        let hasChangelog = (try? await git(["cat-file", "-e", "\(base):\(changelog)"])) != nil
        do { try await git(["revert", "--no-edit", "--no-gpg-sign", request.commit]) } catch {
            let unmerged = String(decoding: try await AutonomyGit.run(["diff", "--name-only", "--diff-filter=U", "-z"], in: folder), as: UTF8.self).split(separator: "\0").map(String.init)
            guard !unmerged.isEmpty else { throw error }
            guard hasChangelog, unmerged == [changelog] else { throw Failure.conflict(unmerged) }
            try await git(["checkout", base, "--", changelog])
            try await git(["commit", "--quiet", "--no-gpg-sign", "-m", "Revert \(request.commit)"])
        }
        if hasChangelog {
            let name = "changelog.d/assistant-redo-\(request.decisionID.uuidString.lowercased().prefix(8)).md", file = URL(fileURLWithPath: folder).appendingPathComponent(name)
            try await git(["checkout", base, "--", changelog])
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("- Take back commit \(request.commit.prefix(12)) at the user's request\n".utf8).write(to: file)
            try await git(["add", "--", name])
            try await git(["commit", "--quiet", "--amend", "--no-edit", "--no-gpg-sign"])
        }
        return try await .inspect(head: try await AutonomyGit.text(["rev-parse", "--verify", "HEAD^{commit}"], in: folder), base: base, in: folder)
    }
}
