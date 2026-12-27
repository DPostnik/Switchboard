import Foundation
import AgentContract
import AppCore

/// Builds the active chat/request snapshot for Fringe from `WorkspaceModel`.
@MainActor enum FringeSnapshotSource {
    /// The chats and requests worth showing in Fringe.
    struct Snapshot {
        /// Every chat with something to show, unordered.
        var chats: [NotchChat]
        /// At most eight, most urgent first.
        var ordered: [NotchChat]
        /// Pending requests of the ordered chats.
        var actions: [PendingAction]
        /// Chats whose agent runs (main turn or running sub-agents), not passive background tasks:
        /// only active agent runs are tracked for completion announcements.
        var working: Set<String>
        var waitingChats: Set<String>
        /// Sub-agents of the ordered chats, by chat ID, as the engine reported them.
        var subagents: [String: [AgentSubagent]] = [:]
        /// Background tasks (dev servers, shell commands, watchers) of the ordered chats, by chat ID.
        var backgroundTasks: [String: [AgentBackgroundTask]] = [:]
    }

    /// An idle chat whose agent waits for background tasks shows as background with this activity.
    static func backgroundWaitActivity(tasks: Int) -> String {
        L10n.text("Фоновые задачи (\(tasks))", "Background tasks (\(tasks))")
    }

    static func snapshot(model: WorkspaceModel) -> Snapshot {
        let projects = Dictionary(model.state.projects.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        // A chat with an access request card waits too; the request is decided in the chat, not from Fringe.
        let waitingChats = Set(model.pending.map(\.threadID)).union(model.settingsProposalsByChat.keys).union(model.handoffProposalsByChat.keys)
        var chats: [NotchChat] = [], working: Set<String> = []
        for chat in model.state.chats where !chat.isArchived && !chat.isScheduledRecord && !chat.isWakeupAudit {
            // The gap between a worker's end and the turn it wakes is not a finished chat.
            let busy = model.isChatWorking(chat.id) || model.isCodingWorkerWakeInFlight(chatID: chat.id)
            let hasRunningSubagents = !busy && model.activity.hasRunningSubagents(for: chat.id)
            let agentWorking = busy || hasRunningSubagents
            let backgroundTaskCount = model.activity.runningBackgroundTasks(for: chat.id).count
            let explicitWait = model.activity.backgroundWaits[chat.id] ?? 0
            let hasBackgroundTasks = backgroundTaskCount > 0 || explicitWait > 0
            if agentWorking { working.insert(chat.id) }
            guard let phase = NotchChat.phase(running: agentWorking, waiting: waitingChats.contains(chat.id),
                                              unread: chat.hasUnreadResponse, background: !agentWorking && hasBackgroundTasks) else { continue }
            var activity = model.runActivity(threadID: chat.id)
            if hasRunningSubagents {
                activity.status = model.activity.runningSubagentsSummary(for: chat.id)
                activity.since = model.activity.earliestRunningSubagentStart(for: chat.id)
            } else if phase == .background {
                activity.status = model.activity.runningBackgroundTasksSummary(for: chat.id)
                    ?? backgroundWaitActivity(tasks: max(backgroundTaskCount, explicitWait))
                activity.since = model.activity.earliestRunningBackgroundTaskStart(for: chat.id)
            }
            chats.append(NotchChat(id: chat.id, title: chat.title, project: projects[chat.projectID] ?? "",
                                   phase: phase, activity: activity.status, since: activity.since, updated: chat.updated))
        }
        let ordered = NotchChat.ordered(chats)
        let visible = Set(ordered.map(\.id))
        let subagents = model.subagents.filter { visible.contains($0.key) }
        let backgroundTasks = model.backgroundTasks.filter { visible.contains($0.key) }
        return Snapshot(chats: chats, ordered: ordered, actions: model.pending.filter { visible.contains($0.threadID) },
                        working: working, waitingChats: waitingChats, subagents: subagents, backgroundTasks: backgroundTasks)
    }
}
