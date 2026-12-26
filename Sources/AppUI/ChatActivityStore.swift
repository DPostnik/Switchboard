import Combine
import Foundation
import Observation
import SwiftUI
import AgentContract
import AppCore

/// Live per-chat values that change many times during a turn: the activity line, context usage, sub-agents and
/// background waits. As `@Published` properties of `WorkspaceModel` every status line or usage report re-rendered the window
/// body, the whole sidebar and the chat; here each dictionary is tracked on its own (Observation), so only views whose
/// body reads it update. Combine consumers of the model (phone sync, notch island, Fringe) follow `changes` through
/// `WorkspaceModel.changes`. Writing an unchanged value does nothing.
@MainActor @Observable final class ChatActivityStore {
    /// Run key (thread ID, or the new-chat key before the chat exists) -> live activity label of its turn; never persisted.
    /// Shown only while the run is busy (`WorkspaceModel.workingStatus`).
    private(set) var statuses: [String: String] = [:]
    /// Thread ID -> context usage the agent last reported.
    private(set) var usage: [String: UsageSnapshot] = [:]
    /// Idle chats whose agent still runs background tasks and will resume on its own; thread ID -> task count.
    private(set) var backgroundWaits: [String: Int] = [:]
    /// Thread ID -> sub-agents its agent delegated to (running ones and those finished since the last user message).
    private(set) var subagents: [String: [AgentSubagent]] = [:]
    /// Thread ID -> background commands and watchers of its agent (running ones and those finished since the last user message).
    private(set) var backgroundTasks: [String: [AgentBackgroundTask]] = [:]
    /// Thread ID -> running sub-agents silent longer than `SubagentWatch` allows; set by `SubagentWatching`.
    private(set) var stalledSubagents: [String: Set<String>] = [:]
    /// Thread ID -> running background tasks without progress longer than `BackgroundTaskWatch` allows; set by `SubagentWatching`.
    private(set) var stalledBackgroundTasks: [String: Set<String>] = [:]
    /// Thread ID -> live Russian/English turn progress digest and checklist while the turn runs; never persisted.
    private(set) var turnProgress: [String: TurnProgressState] = [:]
    /// Thread ID -> latest step of its running coding worker. `Chat.codingWorker` gets it when the run ends.
    private(set) var codingWorkerProgress: [String: CodingWorkerProgress] = [:]
    /// Thread ID -> worker ID -> steps of a worker run of this session; they stay readable after the run ends.
    private(set) var codingWorkerTimelines: [String: [String: CodingWorkerTimeline]] = [:]
    static let maxCodingWorkerTimelines = 6
    /// Thread ID -> why its running turn looks stuck; set by `TurnStallMonitoring`.
    private(set) var turnStalls: [String: TurnStallState] = [:]
    /// Thread ID -> tool arguments the model is writing now, from `TurnStallWatch.toolArgumentVisibleBytes`.
    private(set) var toolArgumentProgress: [String: ToolArgumentProgress] = [:]
    /// Fires after every change.
    @ObservationIgnored let changes = PassthroughSubject<Void, Never>()

    func setStatus(_ text: String?, for key: String) {
        guard statuses[key] != text else { return }
        statuses[key] = text
        changed("statuses")
    }
    /// Moves a run's status to its new key (a new chat got its ID).
    func moveStatus(from old: String, to new: String) {
        guard old != new, statuses[old] != nil || statuses[new] != nil else { return }
        var next = statuses
        next[new] = next.removeValue(forKey: old)
        replace(\.statuses, with: next, "statuses")
    }
    func replaceStatuses(_ value: [String: String]) { replace(\.statuses, with: value, "statuses") }
    func replaceUsage(_ value: [String: UsageSnapshot]) { replace(\.usage, with: value, "usage") }
    func replaceBackgroundWaits(_ value: [String: Int]) { replace(\.backgroundWaits, with: value, "backgroundWaits") }
    func replaceSubagents(_ value: [String: [AgentSubagent]]) { replace(\.subagents, with: value, "subagents") }
    /// The same task run never loses activity it already showed: an engine may repeat an older report.
    func replaceBackgroundTasks(_ value: [String: [AgentBackgroundTask]]) {
        var next = value
        for (id, tasks) in value {
            guard let known = backgroundTasks[id], known != tasks else { continue }
            next[id] = tasks.map { task in
                guard let earlier = known.first(where: { $0.id == task.id && $0.startedAt == task.startedAt }) else { return task }
                var task = task
                task.lastActivityAt = max(task.lastActivityAt, earlier.lastActivityAt)
                return task
            }
        }
        replace(\.backgroundTasks, with: next, "backgroundTasks")
    }
    func setStalledBackgroundTasks(_ ids: Set<String>, for chatID: String) {
        guard stalledBackgroundTasks[chatID] ?? [] != ids else { return }
        stalledBackgroundTasks[chatID] = ids.isEmpty ? nil : ids
        changed("stalledBackgroundTasks")
    }
    func replaceStalledSubagents(_ value: [String: Set<String>]) { replace(\.stalledSubagents, with: value, "stalledSubagents") }
    func setTurnProgress(_ state: TurnProgressState?, for chatID: String) {
        guard turnProgress[chatID] != state else { return }
        turnProgress[chatID] = state
        changed("turnProgress")
    }
    func setCodingWorkerProgress(_ progress: CodingWorkerProgress?, for chatID: String) {
        guard codingWorkerProgress[chatID] != progress else { return }
        codingWorkerProgress[chatID] = progress
        changed("codingWorkerProgress")
    }
    func setCodingWorkerTimeline(_ timeline: CodingWorkerTimeline, for chatID: String, worker: String) {
        guard codingWorkerTimelines[chatID]?[worker] != timeline else { return }
        codingWorkerTimelines[chatID, default: [:]][worker] = timeline
        changed("codingWorkerTimelines")
    }
    /// Keeps the steps of the first `maxCodingWorkerTimelines` of `workers` (newest first) and forgets the chat's others.
    func retainCodingWorkerTimelines(_ workers: [String], for chatID: String) {
        guard let current = codingWorkerTimelines[chatID] else { return }
        let kept = Set(workers.prefix(Self.maxCodingWorkerTimelines))
        let next = current.filter { kept.contains($0.key) }
        guard next.count != current.count else { return }
        codingWorkerTimelines[chatID] = next.isEmpty ? nil : next
        changed("codingWorkerTimelines")
    }

    func setTurnStall(_ stall: TurnStallState?, for chatID: String) {
        guard turnStalls[chatID] != stall else { return }
        turnStalls[chatID] = stall
        changed("turnStalls")
    }
    func setToolArgumentProgress(_ progress: ToolArgumentProgress?, for chatID: String) {
        guard toolArgumentProgress[chatID] != progress else { return }
        toolArgumentProgress[chatID] = progress
        changed("toolArgumentProgress")
    }

    /// Number of active background items (running sub-agents, running background tasks, or explicit background waits)
    /// for a chat. Shared by the sidebar, notch island, restart readiness, and background-work checks.
    func activeBackgroundCount(for chatID: String) -> Int {
        let runningSubagents = subagents[chatID]?.reduce(0) { $0 + ($1.status == .running ? 1 : 0) } ?? 0
        let runningTasks = backgroundTasks[chatID]?.reduce(0) { $0 + ($1.status == .running ? 1 : 0) } ?? 0
        let explicitWait = backgroundWaits[chatID] ?? 0
        return max(explicitWait, runningSubagents + runningTasks)
    }

    func hasBackgroundActivity(for chatID: String) -> Bool {
        hasRunningSubagents(for: chatID) || hasRunningBackgroundTasks(for: chatID) || (backgroundWaits[chatID] ?? 0) > 0
    }

    /// Background work besides the tasks marked as stalled.
    func hasLiveBackgroundActivity(for chatID: String) -> Bool {
        let stalled = stalledBackgroundTasks[chatID] ?? []
        return activeBackgroundCount(for: chatID) > runningBackgroundTasks(for: chatID).count { stalled.contains($0.id) }
    }

    func runningSubagents(for chatID: String) -> [AgentSubagent] {
        (subagents[chatID] ?? []).filter { $0.status == .running }
    }

    func runningBackgroundTasks(for chatID: String) -> [AgentBackgroundTask] {
        (backgroundTasks[chatID] ?? []).filter { $0.status == .running }
    }

    func hasRunningSubagents(for chatID: String) -> Bool {
        subagents[chatID]?.contains(where: { $0.status == .running }) == true
    }

    func hasRunningBackgroundTasks(for chatID: String) -> Bool {
        backgroundTasks[chatID]?.contains(where: { $0.status == .running }) == true
    }

    func hasBackgroundTaskActivity(for chatID: String) -> Bool {
        hasRunningBackgroundTasks(for: chatID) || (backgroundWaits[chatID] ?? 0) > 0
    }

    /// Localized summary of running sub-agents only, or `nil` when none are running.
    func runningSubagentsSummary(for chatID: String) -> String? {
        let running = runningSubagents(for: chatID)
        guard !running.isEmpty else { return nil }
        return SubagentsBar.summary(running, stalled: stalledSubagents[chatID] ?? [], tasks: [])
    }

    /// Localized summary of running background tasks only, or `nil` when none are running.
    func runningBackgroundTasksSummary(for chatID: String) -> String? {
        let running = runningBackgroundTasks(for: chatID)
        guard !running.isEmpty else { return nil }
        return SubagentsBar.summary([], tasks: running)
    }

    /// Localized summary of running sub-agents and background tasks for a chat, or `nil` when none are running.
    func runningBackgroundSummary(for chatID: String) -> String? {
        let runningAgents = runningSubagents(for: chatID)
        let runningTasks = runningBackgroundTasks(for: chatID)
        guard !runningAgents.isEmpty || !runningTasks.isEmpty else { return nil }
        return SubagentsBar.summary(runningAgents, stalled: stalledSubagents[chatID] ?? [], tasks: runningTasks)
    }

    func earliestRunningSubagentStart(for chatID: String) -> Date? {
        runningSubagents(for: chatID).map(\.startedAt).min()
    }

    func earliestRunningBackgroundTaskStart(for chatID: String) -> Date? {
        runningBackgroundTasks(for: chatID).map(\.startedAt).min()
    }

    /// Earliest start time among running sub-agents and background tasks of a chat.
    func earliestRunningBackgroundStart(for chatID: String) -> Date? {
        let agentStarts = runningSubagents(for: chatID).map(\.startedAt)
        let taskStarts = runningBackgroundTasks(for: chatID).map(\.startedAt)
        return (agentStarts + taskStarts).min()
    }

    /// All chat IDs currently running background work (explicit waits, running sub-agents, or running background tasks).
    var backgroundWorkChatIDs: Set<String> {
        Set(backgroundWaits.keys)
            .union(subagents.filter { $0.value.contains { $0.status == .running } }.keys)
            .union(backgroundTasks.filter { $0.value.contains { $0.status == .running } }.keys)
    }

    /// Forgets the live run state of these chats (their engine reset); usage stays.
    func clearRuns(_ ids: some Sequence<String>) {
        for id in ids {
            if statuses[id] != nil { statuses[id] = nil; changed("statuses") }
            if backgroundWaits[id] != nil { backgroundWaits[id] = nil; changed("backgroundWaits") }
            if subagents[id] != nil { subagents[id] = nil; changed("subagents") }
            if backgroundTasks[id] != nil { backgroundTasks[id] = nil; changed("backgroundTasks") }
            if stalledSubagents[id] != nil { stalledSubagents[id] = nil; changed("stalledSubagents") }
            setStalledBackgroundTasks([], for: id)
            if turnProgress[id] != nil { turnProgress[id] = nil; changed("turnProgress") }
            setTurnStall(nil, for: id)
            setToolArgumentProgress(nil, for: id)
        }
    }

    private func replace<Value: Equatable>(_ path: ReferenceWritableKeyPath<ChatActivityStore, Value>, with value: Value, _ name: StaticString) {
        guard self[keyPath: path] != value else { return }
        self[keyPath: path] = value
        changed(name)
    }
    private func changed(_ name: StaticString) {
        Perf.event("activity.publish", "\(name)")
        changes.send()
    }
}

/// The composer's context ring; it reads the usage itself, so a usage report renders only the ring, not the chat.
struct ChatContextRing: View {
    let activity: ChatActivityStore
    let chatID: String?
    let agentName: String
    var onCompact: (() -> Void)? = nil
    var body: some View {
        ContextRing(usage: chatID.flatMap { activity.usage[$0] }, agentName: agentName, onCompact: onCompact)
    }
}
