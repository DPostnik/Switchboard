import Foundation
import AgentContract

/// Finds background tasks that stopped making progress. Observation only: a finding marks the task and reports an incident,
/// and nothing is stopped or retried.
public enum BackgroundTaskWatch {
    /// How often the app looks at running background tasks.
    public static let checkInterval: TimeInterval = 60
    /// Silence allowed to a task whose engine reports progress (`AgentBackgroundTask.hasProgressTelemetry`).
    public static let telemetryQuietLimit: TimeInterval = 1200
    /// A task without progress reports (Codex) says nothing until it ends, so its silence proves nothing; after this run
    /// time it only gets an informational note.
    public static let untrackedNoticeLimit: TimeInterval = 3600

    public struct Finding: Sendable, Equatable {
        public enum Level: String, Sendable { case stalled, longRunning }
        public let taskID: String
        public let title: String
        public let level: Level
        public let since: Date
        /// One stall: new activity and a later silence make a new key.
        public var key: String { "\(level.rawValue):\(taskID)@\(since.timeIntervalSinceReferenceDate)" }
    }

    /// `awakeSince` is when the Mac last woke: sleep stops the tasks too, so silence is counted from then at the earliest.
    public static func findings(_ tasks: [AgentBackgroundTask], now: Date, awakeSince: Date? = nil,
                                telemetryQuietLimit: TimeInterval = telemetryQuietLimit) -> [Finding] {
        tasks.compactMap { task in
            guard task.status == .running else { return nil }
            let since = task.hasProgressTelemetry ? task.lastActivityAt : task.startedAt
            let limit = task.hasProgressTelemetry ? telemetryQuietLimit : untrackedNoticeLimit
            guard now.timeIntervalSince(max(since, awakeSince ?? .distantPast)) >= limit else { return nil }
            return Finding(taskID: task.id, title: task.title, level: task.hasProgressTelemetry ? .stalled : .longRunning, since: since)
        }
    }
}
