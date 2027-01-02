import AppCore
import Foundation

/// Running work of the coordinator's state file (`CoordinatorQueueSnapshot`).
@MainActor final class CoordinatorStateSharing {
    /// Changes of one moment are written together.
    var delay: Duration = .seconds(1)
    var publication: Task<Void, Never>?
    var written: CoordinatorQueueSnapshot?
}

@MainActor extension WorkspaceModel {
    // Beside the job store, so a model with its own test folder never writes to the app's data.
    var coordinatorStateFile: URL { jobStore.file.deletingLastPathComponent().appendingPathComponent(CoordinatorQueueSnapshot.fileName) }

    /// Rewrites the file soon, if something in it changed. Safe to call at any change of the state.
    func publishCoordinatorState() {
        let sharing = coordinatorStateSharing
        guard sharing.publication == nil, handoffPlansLoaded, !shuttingDown else { return }
        sharing.publication = Task { [weak self] in
            try? await Task.sleep(for: sharing.delay)
            sharing.publication = nil
            await self?.writeCoordinatorState()
        }
    }

    func writeCoordinatorState() async {
        let snapshot = coordinatorQueueSnapshot(), url = coordinatorStateFile, sharing = coordinatorStateSharing
        guard !snapshot.hasSameContent(as: sharing.written) else { return }
        sharing.written = snapshot
        let failure: (any Error)? = await withCheckedContinuation { continuation in
            CoordinatorQueueSnapshot.enqueueWrite(snapshot, to: url) { continuation.resume(returning: $0) }
        }
        guard let failure else { return }
        if sharing.written == snapshot { sharing.written = nil }
        AppLog.lifecycle.error("The coordinator's state was not saved: \(failure.localizedDescription, privacy: .public)")
    }

    func coordinatorQueueSnapshot(now: Date = Date()) -> CoordinatorQueueSnapshot {
        typealias Item = CoordinatorQueueSnapshot.Item
        var decisions: [Item] = [], active: [(date: Date, item: Item)] = [], queued: [(rank: Int, date: Date, item: Item)] = [], told: Set<String> = []
        for event in autonomyIntake.openOverviewEvents {
            if let planID = event.planID { told.insert(planID.lowercased()) }
            decisions.append(Item(id: event.planID, title: event.title, project: event.projectID.flatMap { project($0)?.name }, status: event.kind.rawValue, chatID: event.chatID))
        }
        for plan in handoffPlans {
            let key = plan.id.lowercased(), control = handoffPlanControl(for: key)
            guard !control.isWithdrawn, plan.unhandledReplacement(control: control) == nil, control.finishedAt == nil, !plan.isFinished(control: control) else { continue }
            let isStarted = plan.steps.contains { isStartedStep($0, of: plan) }
            guard control.queueState != nil || isStarted else { continue }
            let current = remainingStepsForAutoAdvanceReview(plan: plan).first
            let after = control.queuedAfterPlanID.map { "plan:" + $0 } ?? control.queuedAfterChatID.map { "chat:" + $0 }
            let item = Item(id: key, title: plan.title, project: current.flatMap { project($0.targetProjectID)?.name } ?? plan.steps.first?.targetProjectName,
                            status: control.pausedReason?.rawValue ?? (control.autoAdvanceEnabled ? "running" : "stepByStep"),
                            step: "\(plan.completedCount(control: control))/\(plan.steps.count)", after: after, priority: control.isUserPriority ? true : nil)
            if control.needsUserInQueue(now: now) || control.pausedReason.map({ $0.requiresReapproval || $0 == .narrowAccessBlocked }) == true {
                if told.insert(key).inserted { decisions.append(item) }
            }
            if control.queueState == nil { active.append((plan.updatedAt, item)) } else { queued.append((control.isUserPriority ? 0 : 1, control.queuedAt ?? .distantPast, item)) }
        }
        for (chatID, reviews) in settingsProposalsByChat.sorted(by: { $0.key < $1.key }) {
            let projectName = chat(chatID).flatMap { project($0.projectID)?.name }
            decisions += reviews.map { Item(id: $0.id, title: $0.coordinatorTitle, project: projectName, status: "settings_proposal", chatID: chatID) }
        }
        for (chatID, proposals) in handoffProposalsByChat.sorted(by: { $0.key < $1.key }) {
            // A plan that is listed above already stands for the card of its step.
            decisions += proposals.filter { $0.planID.map { !told.contains($0.lowercased()) } ?? true }.map {
                Item(id: $0.id, title: $0.title, project: $0.targetProjectName, status: "handoff_proposal", chatID: chatID)
            }
        }
        decisions += browserAssist.items.map { item in
            Item(id: item.id, title: item.coordinatorTitle, project: item.chatID.flatMap { chat($0) }.flatMap { project($0.projectID)?.name },
                 status: "browser_assist", chatID: item.chatID)
        }
        let busy = Set(busyChatIDs).union(backgroundWorkChatIDs)
        let running = state.chats.filter { busy.contains($0.id) && !$0.isCoordinator && !isUserWork($0) }.sorted { ($0.updated, $0.id) > ($1.updated, $1.id) }
        return CoordinatorQueueSnapshot(
            generatedAt: now, contentChangedAt: now,
            autonomy: .init(isEnabled: state.isCoordinatorAutonomyEnabled, mayLaunch: state.coordinatorMayLaunch, selfHealing: (state.autonomySelfHealingMode ?? .off).rawValue,
                            isBreakerOpen: state.autonomyCircuitBreaker?.isOpen == true, slotsInUse: autonomousSlotsInUse(), maximumSlots: state.resolvedMaxConcurrentAutonomousWorkers,
                            assistantMode: state.resolvedAssistantMode.rawValue),
            decisions: decisions,
            activePlans: active.sorted { ($0.date, $0.item.id ?? "") > ($1.date, $1.item.id ?? "") }.map(\.item),
            queuedPlans: queued.sorted { ($0.rank, $0.date, $0.item.id ?? "") < ($1.rank, $1.date, $1.item.id ?? "") }.map(\.item),
            runningTasks: running.map { Item(title: $0.title, project: project($0.projectID)?.name, chatID: $0.id) },
            recentEvents: autonomyIntake.overviewEvents.filter { !$0.isOpen }.map {
                Item(title: $0.title, project: $0.projectID.flatMap { project($0)?.name }, status: $0.kind.rawValue, chatID: $0.chatID)
            },
            assistantSummary: assistantEngine.latestCoordinatorSummary)
    }
}

/// What the coordinator reads about a card; the caller cleans it, because it comes from an agent.
extension SettingsProposalReview {
    var coordinatorTitle: String {
        if let reason, !reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return reason }
        return projects.isEmpty ? "Semantic memory" : projects.map(\.name).joined(separator: ", ")
    }
}
extension BrowserAssistCenter.Item {
    var coordinatorTitle: String { tab.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? tab.site : tab.reason }
}
