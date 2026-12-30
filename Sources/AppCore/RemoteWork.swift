import Foundation
import AgentContract

/// Compact remote state of one sub-agent, stored in the snapshot on status changes and updated frequently over the live channel.
public struct RemoteSubagent: Codable, Identifiable, Sendable, Equatable {
    public static let chatLimit = 12
    public static let finishedRetention: TimeInterval = 30 * 60
    public static let titleLimit = 120
    public static let typeLimit = 40
    public static let activityLimit = 140
    public static let pendingToolLimit = 4
    public static let pendingToolNameLimit = 40

    public var id: String
    public var title: String
    public var type: String?
    /// `running`, `completed`, `failed`, or `stopped`.
    public var status: String
    public var stalled: Bool?
    public var background: Bool?
    /// ISO 8601 timestamps.
    public var startedAt: String
    public var endedAt: String?
    /// Short last activity line; volatile progress updates travel over the live channel without DB writes.
    public var activity: String?
    public var toolUses: Int?
    public var tokens: Int?
    /// Currently pending tool names while running; volatile progress.
    public var pendingTools: [String]?

    public init(
        id: String,
        title: String,
        type: String? = nil,
        status: String,
        stalled: Bool? = nil,
        background: Bool? = nil,
        startedAt: String,
        endedAt: String? = nil,
        activity: String? = nil,
        toolUses: Int? = nil,
        tokens: Int? = nil,
        pendingTools: [String]? = nil
    ) {
        self.id = id
        self.title = String(title.prefix(Self.titleLimit))
        self.type = type.flatMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(Self.typeLimit))
        }
        self.status = status
        self.stalled = stalled == true ? true : nil
        self.background = background == true ? true : nil
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.activity = activity.flatMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(Self.activityLimit))
        }
        self.toolUses = toolUses
        self.tokens = tokens
        if let pendingTools, !pendingTools.isEmpty {
            self.pendingTools = Array(pendingTools.prefix(Self.pendingToolLimit).map { String($0.prefix(Self.pendingToolNameLimit)) })
        } else {
            self.pendingTools = nil
        }
    }

    /// True when the durable lifecycle fields match (ignoring frequent progress fields sent over the live channel).
    public func sameLifecycle(as other: RemoteSubagent) -> Bool {
        id == other.id
            && title == other.title
            && type == other.type
            && status == other.status
            && stalled == other.stalled
            && background == other.background
            && startedAt == other.startedAt
            && endedAt == other.endedAt
    }

    /// Compacts a chat's sub-agents: keeps running entries and finished entries within `finishedRetention`, bounded by `chatLimit`.
    public static func compact(
        _ agents: [AgentSubagent],
        stalled: Set<String> = [],
        now: Date = Date(),
        formatDate: (Date) -> String
    ) -> [RemoteSubagent] {
        let kept = agents.filter { agent in
            if agent.status == .running { return true }
            let finishedAt = agent.endedAt ?? agent.lastActivityAt
            return now.timeIntervalSince(finishedAt) <= finishedRetention
        }
        let sorted = kept.sorted { lhs, rhs in
            let lhsRunning = lhs.status == .running
            let rhsRunning = rhs.status == .running
            if lhsRunning != rhsRunning { return lhsRunning }
            if lhsRunning {
                return lhs.startedAt == rhs.startedAt ? lhs.id < rhs.id : lhs.startedAt < rhs.startedAt
            }
            let lhsEnd = lhs.endedAt ?? lhs.lastActivityAt
            let rhsEnd = rhs.endedAt ?? rhs.lastActivityAt
            return lhsEnd == rhsEnd ? lhs.id < rhs.id : lhsEnd > rhsEnd
        }
        return sorted.prefix(chatLimit).map { agent in
            let isRunning = agent.status == .running
            return RemoteSubagent(
                id: agent.id,
                title: agent.title,
                type: agent.type,
                status: agent.status.rawValue,
                stalled: isRunning && stalled.contains(agent.id) ? true : nil,
                background: agent.background ? true : nil,
                startedAt: formatDate(agent.startedAt),
                endedAt: agent.endedAt.map(formatDate),
                activity: agent.activity,
                toolUses: agent.toolUses,
                tokens: agent.tokens,
                pendingTools: isRunning ? agent.pendingTools.map(\.name) : nil
            )
        }
    }
}

/// Compact remote state of one background task, stored in the snapshot on status changes and updated frequently over the live channel.
public struct RemoteBackgroundTask: Codable, Identifiable, Sendable, Equatable {
    public static let chatLimit = 12
    public static let finishedRetention: TimeInterval = 30 * 60
    public static let titleLimit = 120
    public static let commandLimit = 200
    public static let activityLimit = 140

    public var id: String
    /// `shell`, `monitor`, `workflow`, `mcp`, or `other`.
    public var kind: String
    public var title: String
    public var command: String?
    /// `running`, `completed`, `failed`, or `stopped`.
    public var status: String
    public var stalled: Bool?
    public var parentID: String?
    /// ISO 8601 timestamps.
    public var startedAt: String
    public var endedAt: String?
    /// Short last activity line; volatile progress updates travel over the live channel without DB writes.
    public var activity: String?
    public var hasOutput: Bool?

    public init(
        id: String,
        kind: String,
        title: String,
        command: String? = nil,
        status: String,
        stalled: Bool? = nil,
        parentID: String? = nil,
        startedAt: String,
        endedAt: String? = nil,
        activity: String? = nil,
        hasOutput: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = String(title.prefix(Self.titleLimit))
        self.command = command.flatMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(Self.commandLimit))
        }
        self.status = status
        self.stalled = stalled == true ? true : nil
        self.parentID = parentID
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.activity = activity.flatMap { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(Self.activityLimit))
        }
        self.hasOutput = hasOutput == true ? true : nil
    }

    /// True when the durable lifecycle fields match (ignoring frequent progress fields sent over the live channel).
    public func sameLifecycle(as other: RemoteBackgroundTask) -> Bool {
        id == other.id
            && kind == other.kind
            && title == other.title
            && command == other.command
            && status == other.status
            && stalled == other.stalled
            && parentID == other.parentID
            && startedAt == other.startedAt
            && endedAt == other.endedAt
            && hasOutput == other.hasOutput
    }

    /// Compacts a chat's background tasks: keeps running entries and finished entries within `finishedRetention`, bounded by `chatLimit`.
    public static func compact(
        _ tasks: [AgentBackgroundTask],
        stalled: Set<String> = [],
        now: Date = Date(),
        formatDate: (Date) -> String
    ) -> [RemoteBackgroundTask] {
        let kept = tasks.filter { task in
            if task.status == .running { return true }
            let finishedAt = task.endedAt ?? task.lastActivityAt
            return now.timeIntervalSince(finishedAt) <= finishedRetention
        }
        let sorted = kept.sorted { lhs, rhs in
            let lhsRunning = lhs.status == .running
            let rhsRunning = rhs.status == .running
            if lhsRunning != rhsRunning { return lhsRunning }
            if lhsRunning {
                return lhs.startedAt == rhs.startedAt ? lhs.id < rhs.id : lhs.startedAt < rhs.startedAt
            }
            let lhsEnd = lhs.endedAt ?? lhs.lastActivityAt
            let rhsEnd = rhs.endedAt ?? rhs.lastActivityAt
            return lhsEnd == rhsEnd ? lhs.id < rhs.id : lhsEnd > rhsEnd
        }
        return sorted.prefix(chatLimit).map { task in
            let isRunning = task.status == .running
            return RemoteBackgroundTask(
                id: task.id,
                kind: task.kind.rawValue,
                title: task.title,
                command: task.command,
                status: task.status.rawValue,
                stalled: isRunning && stalled.contains(task.id) ? true : nil,
                parentID: task.parentID,
                startedAt: formatDate(task.startedAt),
                endedAt: task.endedAt.map(formatDate),
                activity: task.activity,
                hasOutput: task.hasOutput ? true : nil
            )
        }
    }
}

/// Compact remote state of one coding worker run. Its goal, steps and result come with `RemoteWorkDetail`.
public struct RemoteCodingWorker: Codable, Identifiable, Sendable, Equatable {
    public static let chatLimit = 5
    public static let goalLimit = 160
    public static let activityLimit = 120
    public static let errorLimit = 160

    public var id: String
    public var goal: String
    public var model: String
    public var effort: String
    /// `CodingWorkerStatus`.
    public var status: String
    public var currentTurn: Int
    public var maxTurns: Int
    public var activity: String?
    /// ISO 8601 timestamps.
    public var startedAt: String
    public var finishedAt: String?
    public var changedFilesCount: Int?
    public var error: String?
    /// `CodingWorkerVerificationStatus`; nil when unknown.
    public var verificationStatus: String?

    public init(_ worker: CodingWorkerState, formatDate: (Date) -> String) {
        id = worker.id; goal = String(worker.goal.prefix(Self.goalLimit)); model = worker.model; effort = worker.effort
        status = worker.status.rawValue; currentTurn = worker.currentTurn; maxTurns = worker.maxTurns
        activity = worker.activity.map { String($0.prefix(Self.activityLimit)) }
        startedAt = formatDate(worker.startedAt); finishedAt = worker.finishedAt.map(formatDate)
        changedFilesCount = worker.workerChangedCount ?? worker.changedFiles?.count
        error = worker.error.map { String($0.prefix(Self.errorLimit)) }
        verificationStatus = worker.verificationStatus?.rawValue
    }

    /// True when only the progress that also travels over the live channel differs.
    public func sameLifecycle(as other: RemoteCodingWorker) -> Bool {
        var copy = self
        copy.currentTurn = other.currentTurn; copy.activity = other.activity
        return copy == other
    }

    /// The latest of `workers`, which come newest first; nil when there are none.
    public static func compact(_ workers: [CodingWorkerState], formatDate: (Date) -> String) -> [RemoteCodingWorker]? {
        workers.isEmpty ? nil : workers.prefix(chatLimit).map { RemoteCodingWorker($0, formatDate: formatDate) }
    }
}

/// Live-channel payload (`kind: "work"`) carrying frequent progress for a watched chat's sub-agents, background tasks and coding workers.
public struct RemoteLiveWork: Codable, Sendable, Equatable {
    public static let maxEncodedBytes = 32_768
    public var subagents: [RemoteSubagent]
    public var backgroundTasks: [RemoteBackgroundTask]
    /// Nil when none or on older hosts.
    public var codingWorkers: [RemoteCodingWorker]?

    public init(subagents: [RemoteSubagent] = [], backgroundTasks: [RemoteBackgroundTask] = [], codingWorkers: [RemoteCodingWorker]? = nil) {
        self.subagents = subagents
        self.backgroundTasks = backgroundTasks
        self.codingWorkers = codingWorkers
    }

    public var isEmpty: Bool { subagents.isEmpty && backgroundTasks.isEmpty && codingWorkers?.isEmpty != false }

    public func encodedJSON() -> String? {
        guard let data = try? JSONEncoder().encode(self), data.count <= Self.maxEncodedBytes else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// On-demand detail payload (`kind: "work_detail"`) for one sub-agent transcript, background task output or coding worker run, strictly size-limited.
public struct RemoteWorkDetail: Codable, Sendable, Equatable {
    public static let maxEncodedBytes = 32_768
    public static let maxPromptChars = 3_000
    public static let maxReportChars = 8_000
    public static let maxCommandChars = 2_000
    public static let maxOutputBytes = 16_000
    public static let maxSteps = 40
    public static let maxStepTextChars = 600
    public static let maxStepResultChars = 400
    public static let maxChangedFileChars = 300

    public struct Step: Codable, Identifiable, Sendable, Equatable {
        public var id: String
        /// `message`, `tool`, or `result`.
        public var kind: String
        public var title: String?
        public var text: String?
        public var command: String?
        public var resultText: String?
        /// For `tool`: `running`, `completed`, or `failed`.
        public var status: String?
        public var isError: Bool?

        public init(
            id: String,
            kind: String,
            title: String? = nil,
            text: String? = nil,
            command: String? = nil,
            resultText: String? = nil,
            status: String? = nil,
            isError: Bool? = nil
        ) {
            self.id = id
            self.kind = kind
            self.title = title
            self.text = text
            self.command = command
            self.resultText = resultText
            self.status = status
            self.isError = isError == true ? true : nil
        }
    }

    public var prompt: String?
    public var report: String?
    public var droppedSteps: Int?
    public var steps: [Step]?
    public var command: String?
    public var output: String?
    public var outputTotalBytes: Int?
    public var outputTruncated: Bool?
    public var outputError: String?
    public var truncated: Bool?
    public var notFound: Bool?
    /// Coding workers only, like the three below: `git diff --stat` of the workspace after the run.
    public var diffStat: String?
    /// `git status --short` lines of the workspace after the run.
    public var changedFiles: [String]?
    public var error: String?
    /// `CodingWorkerVerificationStatus`.
    public var verificationStatus: String?

    public init(
        prompt: String? = nil,
        report: String? = nil,
        droppedSteps: Int? = nil,
        steps: [Step]? = nil,
        command: String? = nil,
        output: String? = nil,
        outputTotalBytes: Int? = nil,
        outputTruncated: Bool? = nil,
        outputError: String? = nil,
        truncated: Bool? = nil,
        notFound: Bool? = nil,
        diffStat: String? = nil,
        changedFiles: [String]? = nil,
        error: String? = nil,
        verificationStatus: String? = nil
    ) {
        self.prompt = prompt
        self.report = report
        self.droppedSteps = droppedSteps
        self.steps = steps
        self.command = command
        self.output = output
        self.outputTotalBytes = outputTotalBytes
        self.outputTruncated = outputTruncated
        self.outputError = outputError
        self.truncated = truncated
        self.notFound = notFound
        self.diffStat = diffStat
        self.changedFiles = changedFiles
        self.error = error
        self.verificationStatus = verificationStatus
    }

    public static func forSubagent(_ agent: AgentSubagent) -> RemoteWorkDetail {
        var clipped = false
        let promptText = agent.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt: String?
        if promptText.isEmpty {
            prompt = nil
        } else if promptText.count > maxPromptChars {
            prompt = String(promptText.prefix(maxPromptChars))
            clipped = true
        } else {
            prompt = promptText
        }

        let report: String?
        if agent.status != .running, let rawReport = agent.report, !rawReport.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if rawReport.count > maxReportChars {
                report = String(rawReport.prefix(maxReportChars))
                clipped = true
            } else {
                report = rawReport
            }
        } else {
            report = nil
        }

        let (steps, extraDropped) = Self.steps(SubagentTimeline.blocks(for: agent), clipped: &clipped)

        var detail = RemoteWorkDetail(
            prompt: prompt,
            report: report,
            droppedSteps: (agent.droppedSteps + extraDropped) > 0 ? (agent.droppedSteps + extraDropped) : nil,
            steps: steps,
            truncated: clipped ? true : nil
        )
        detail.fitWithinByteLimit()
        return detail
    }

    /// The latest `maxSteps` steps with clipped texts, and how many older ones were left out.
    private static func steps(_ blocks: [SubagentTimeline.Block], clipped: inout Bool) -> (steps: [Step], dropped: Int) {
        var flatSteps: [Step] = []
        for block in blocks {
            switch block {
            case .message(let id, let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.count > maxStepTextChars { clipped = true }
                flatSteps.append(Step(id: id, kind: "message", text: String(trimmed.prefix(maxStepTextChars))))
            case .toolGroup(_, let calls):
                for call in calls {
                    let resultText = call.resultText.map { value -> String in
                        if value.count > maxStepResultChars { clipped = true }
                        return String(value.prefix(maxStepResultChars))
                    }
                    let summaryText = call.summary.map { String($0.prefix(200)) }
                    let cmdText = call.command.map { String($0.prefix(200)) }
                    flatSteps.append(Step(
                        id: call.id,
                        kind: "tool",
                        title: String(call.title.prefix(160)),
                        text: summaryText,
                        command: cmdText,
                        resultText: resultText,
                        status: call.status.rawValue,
                        isError: call.status == .failed
                    ))
                }
            case .orphanResult(let id, let text, let isError):
                if text.count > maxStepResultChars { clipped = true }
                flatSteps.append(Step(
                    id: id,
                    kind: "result",
                    text: String(text.prefix(maxStepResultChars)),
                    isError: isError
                ))
            }
        }

        var extraDropped = 0
        if flatSteps.count > maxSteps {
            extraDropped = flatSteps.count - maxSteps
            flatSteps = Array(flatSteps.suffix(maxSteps))
            clipped = true
        }
        return (flatSteps, extraDropped)
    }

    /// `timeline` lives only until the app quits; the outcome of the run stays with the chat. The worker's texts are already redacted.
    public static func forCodingWorker(_ worker: CodingWorkerState, timeline: CodingWorkerTimeline?) -> RemoteWorkDetail {
        var clipped = false
        let blocks = SubagentTimeline.blocks(steps: timeline?.steps ?? [], isRunning: worker.isActive, pendingToolIDs: Set((timeline?.pendingTools ?? []).map(\.id)))
        let (steps, extraDropped) = Self.steps(blocks, clipped: &clipped)
        let dropped = (timeline?.droppedSteps ?? 0) + extraDropped
        var detail = RemoteWorkDetail(
            prompt: worker.goal,
            report: worker.isActive ? nil : worker.summary,
            droppedSteps: dropped > 0 ? dropped : nil,
            steps: steps,
            truncated: clipped ? true : nil,
            diffStat: worker.diffStat,
            changedFiles: worker.changedFiles?.map { String($0.prefix(maxChangedFileChars)) },
            error: worker.error,
            verificationStatus: worker.verificationStatus?.rawValue
        )
        detail.fitWithinByteLimit()
        return detail
    }

    public static func forBackgroundTask(_ task: AgentBackgroundTask, output: AgentTaskOutput?, outputError: String?) -> RemoteWorkDetail {
        var clipped = false
        let command: String? = task.command.map { value in
            if value.count > maxCommandChars { clipped = true }
            return String(value.prefix(maxCommandChars))
        }
        let report: String? = (task.status != .running ? task.report : nil).map { value in
            if value.count > maxReportChars { clipped = true }
            return String(value.prefix(maxReportChars))
        }
        let clippedOutput: String?
        let outputTruncated: Bool?
        if let output {
            if output.text.utf8.count > maxOutputBytes {
                clippedOutput = ActivityRetention.suffix(output.text, bytes: maxOutputBytes)
                outputTruncated = true
                clipped = true
            } else {
                clippedOutput = output.text
                outputTruncated = output.truncated ? true : nil
            }
        } else {
            clippedOutput = nil
            outputTruncated = nil
        }

        var detail = RemoteWorkDetail(
            report: report,
            command: command,
            output: clippedOutput,
            outputTotalBytes: output?.totalBytes,
            outputTruncated: outputTruncated,
            outputError: outputError.map { String($0.prefix(300)) },
            truncated: clipped ? true : nil
        )
        detail.fitWithinByteLimit()
        return detail
    }

    /// Shrinks steps/output/report if needed so the encoded JSON never exceeds `maxEncodedBytes`.
    public mutating func fitWithinByteLimit() {
        let encoder = JSONEncoder()
        while let data = try? encoder.encode(self), data.count > Self.maxEncodedBytes {
            truncated = true
            if var list = steps, list.count > 1 {
                let drop = max(1, list.count / 3)
                list.removeFirst(drop)
                steps = list
                droppedSteps = (droppedSteps ?? 0) + drop
            } else if let text = output, text.utf8.count > 1024 {
                output = ActivityRetention.suffix(text, bytes: text.utf8.count / 2)
                outputTruncated = true
            } else if let text = report, text.count > 512 {
                report = String(text.prefix(text.count / 2))
            } else if let text = prompt, text.count > 512 {
                prompt = String(text.prefix(text.count / 2))
            } else if let files = changedFiles, files.count > 1 {
                changedFiles = Array(files.prefix(files.count / 2))
            } else {
                steps = nil
                break
            }
        }
    }

    public func encodedJSON() -> String {
        var copy = self
        copy.fitWithinByteLimit()
        guard let data = try? JSONEncoder().encode(copy) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
