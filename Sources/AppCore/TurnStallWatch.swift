import Foundation
import AgentContract

public enum TurnStallReason: String, Sendable, Equatable {
    case silentThinking, silentAfterTool, silentToolCall, toolArgumentGeneration, runawayOutput
}

/// The arguments of a tool call the model is still writing.
public struct ToolArgumentProgress: Sendable, Equatable {
    public let callID: String
    public let toolName: String
    /// UTF-8 size so far, when the engine reports it.
    public var bytes: Int?
    public let startedAt: Date
    public init(callID: String, toolName: String, bytes: Int?, startedAt: Date) {
        self.callID = callID; self.toolName = toolName; self.bytes = bytes; self.startedAt = startedAt
    }

    public func formattedLabel(now: Date = Date(), language: AppLanguage = L10n.language) -> String {
        let name = ActivityDetail.oneLine(toolName, limit: 80)
        let duration = ResponseTiming.duration(max(0, Int(now.timeIntervalSince(startedAt))), language: language)
        return [L10n.text("Готовит аргументы: \(name)", "Preparing arguments: \(name)", language: language),
                bytes.map { Self.size($0, language: language) }, duration].compactMap { $0 }.joined(separator: " · ")
    }

    static func size(_ bytes: Int, language: AppLanguage) -> String {
        bytes < 1024 ? L10n.text("\(bytes) Б", "\(bytes) B", language: language)
            : L10n.text("\(bytes / 1024) КБ", "\(bytes / 1024) KB", language: language)
    }
}

/// Why a running turn looks stuck.
public struct TurnStallState: Sendable, Equatable {
    public let turnID: String
    public let reason: TurnStallReason
    /// The turn's last activity; for a runaway output, when that output started.
    public let since: Date
    public let toolName: String?
    public let argumentBytes: Int?
    public let outputTokens: Int?

    public func headline(now: Date = Date(), language: AppLanguage = L10n.language) -> String {
        let time = since.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: language.locale))
        let duration = ResponseTiming.duration(max(0, Int(now.timeIntervalSince(since))), language: language)
        let tool = ActivityDetail.oneLine(toolName ?? "", limit: 80)
        if reason == .runawayOutput {
            return L10n.text("Аномально большой вывод с \(time) (\(duration)): \(outputDescription(language))",
                             "Runaway output since \(time) (\(duration)): \(outputDescription(language))", language: language)
        }
        let subject = switch reason {
        case .silentAfterTool:
            L10n.text("модель не ответила после «\(tool)»", "the model has not replied after “\(tool)”", language: language)
        case .silentToolCall:
            L10n.text("вызов «\(tool)» не вернул результат", "the call “\(tool)” has not returned a result", language: language)
        case .toolArgumentGeneration:
            L10n.text("аргументы «\(tool)» перестали поступать", "the arguments of “\(tool)” stopped arriving", language: language)
                + (argumentBytes.map { " (" + ToolArgumentProgress.size($0, language: language) + ")" } ?? "")
        case .silentThinking, .runawayOutput:
            L10n.text("модель не отвечает", "the model is not responding", language: language)
        }
        return L10n.text("Нет активности с \(time) (\(duration)): \(subject)",
                         "No activity since \(time) (\(duration)): \(subject)", language: language)
    }

    /// Shown when the app stopped the turn itself.
    public func autoStopNotice(language: AppLanguage = L10n.language) -> String {
        let limit = argumentBytes == nil
            ? L10n.text("\(TurnStallWatch.runawayOutputTokenLimit) токенов за один шаг", "\(TurnStallWatch.runawayOutputTokenLimit) tokens in one step", language: language)
            : L10n.text("\(ToolArgumentProgress.size(TurnStallWatch.runawayToolArgumentBytes, language: language)) аргументов одного вызова",
                        "\(ToolArgumentProgress.size(TurnStallWatch.runawayToolArgumentBytes, language: language)) of arguments in one call", language: language)
        return L10n.text("Switchboard останавливает ход: \(outputDescription(language)). Лимит: \(limit). Запрос не повторён.",
                         "Switchboard is stopping the turn: \(outputDescription(language)). Limit: \(limit). The request was not repeated.", language: language)
    }

    private func outputDescription(_ language: AppLanguage) -> String {
        if let argumentBytes {
            let size = ToolArgumentProgress.size(argumentBytes, language: language), tool = ActivityDetail.oneLine(toolName ?? "", limit: 80)
            return L10n.text("\(size) аргументов для «\(tool)»", "\(size) of arguments for “\(tool)”", language: language)
        }
        return L10n.text("\(outputTokens ?? 0) токенов за один шаг", "\(outputTokens ?? 0) tokens in one step", language: language)
    }
}

/// What a running turn did last, built from its events.
public struct TurnActivityTracker: Sendable, Equatable {
    public enum Phase: Sendable, Equatable { case thinking, afterTool(String), toolCall(String), toolArguments }
    struct OpenCall: Sendable, Equatable {
        let id: String
        let title: String
        let exempt: Bool
        let awaitingApproval: Bool
    }
    public let turnID: String
    public let startedAt: Date
    public private(set) var lastActivityAt: Date
    /// The turn's last real event; unlike `lastActivityAt` it never moves for work beside the turn.
    public private(set) var lastEventAt: Date
    public private(set) var activeToolArgument: ToolArgumentProgress?
    /// The largest single step so far: the turn's next small step must not hide a runaway one between two checks.
    public private(set) var latestStepOutputTokens = 0
    /// Counts only arguments seen growing: a large input that arrives whole is not a stream.
    public private(set) var largestPendingArgBytes = 0
    private(set) var openCalls: [OpenCall] = []
    /// A tool call runs now: interrupting it may leave its effect half done.
    public var hasOpenCalls: Bool { !openCalls.isEmpty }
    private var lastTool: String?

    public init(turnID: String, startedAt: Date) {
        self.turnID = turnID; self.startedAt = startedAt; lastActivityAt = startedAt; lastEventAt = startedAt
    }

    public var phase: Phase {
        if activeToolArgument != nil { return .toolArguments }
        if let call = openCalls.first { return .toolCall(call.title) }
        return lastTool.map(Phase.afterTool) ?? .thinking
    }

    public mutating func touch(at now: Date) {
        deferSilence(at: now)
        lastEventAt = max(lastEventAt, now)
    }
    /// Work beside the turn (a worker, background work, a wait for the user) excuses its silence without being an event.
    public mutating func deferSilence(at now: Date) { lastActivityAt = max(lastActivityAt, now) }

    public mutating func observeDelta(at now: Date) {
        touch(at: now)
        lastTool = nil; clearArgument()
    }

    public mutating func observe(_ item: TranscriptItem, at now: Date) {
        touch(at: now)
        guard item.kind == "activity" else {
            if item.kind == "assistant" || item.kind == ActivityDetail.thinkingKind { lastTool = nil; clearArgument() }
            return
        }
        if item.id.hasSuffix(ActivityDetail.resultSuffix) {
            close(String(item.id.dropLast(ActivityDetail.resultSuffix.count)))
            return
        }
        guard let call = item.toolCall else { return }
        if call.status.isFinal { close(item.id, title: call.title); return }
        let open = OpenCall(id: item.id, title: call.title, exempt: TurnStallWatch.isExemptLongRunningTool(call),
                            awaitingApproval: call.status == .awaitingApproval)
        if let index = openCalls.firstIndex(where: { $0.id == item.id }) { openCalls[index] = open } else { openCalls.append(open) }
        if call.status == .pending, let bytes = call.inputBytes {
            if let current = activeToolArgument, current.callID == item.id {
                if bytes > current.bytes ?? 0 { largestPendingArgBytes = bytes }
                activeToolArgument = ToolArgumentProgress(callID: item.id, toolName: call.title, bytes: bytes, startedAt: current.startedAt)
            } else {
                activeToolArgument = ToolArgumentProgress(callID: item.id, toolName: call.title, bytes: bytes, startedAt: now)
                largestPendingArgBytes = 0
            }
        } else if activeToolArgument?.callID == item.id { clearArgument() }
    }

    /// `previous` is the session's cumulative count before this report.
    public mutating func observeUsage(previous: TokenCounters?, total: TokenCounters?, snapshot: UsageSnapshot, at now: Date) {
        touch(at: now)
        if let total, let step = Self.stepOutput(previous: previous, total: total, snapshot: snapshot) {
            latestStepOutputTokens = max(latestStepOutputTokens, step)
        }
    }

    /// Output of one model request, or nil when the report does not show it. Codex and Claude snapshots carry the
    /// session's cumulative output; an Antigravity snapshot carries the latest request's own.
    static func stepOutput(previous: TokenCounters?, total: TokenCounters, snapshot: UsageSnapshot) -> Int? {
        guard let output = snapshot.output else { return nil }
        if output < total.output { return output }
        // The whole count is one request: its input (with or without its output) is the current context.
        if let last = snapshot.last, last == total.input || last == total.input + total.output { return output }
        return previous.flatMap { total.subtracting($0)?.output }
    }

    private mutating func close(_ id: String, title: String? = nil) {
        if let index = openCalls.firstIndex(where: { $0.id == id }) { lastTool = openCalls.remove(at: index).title }
        else if let title { lastTool = title }
        if activeToolArgument?.callID == id { clearArgument() }
    }
    private mutating func clearArgument() { activeToolArgument = nil; largestPendingArgBytes = 0 }
}

/// What the app does with a turn that stayed silent past `TurnStallWatch.watchdogInactivityLimit`.
public enum TurnWatchdogAction: Sendable, Equatable {
    case wait
    /// The turn finished but its completion was lost.
    case reconcileCompleted(reply: String)
    case failAndAlert
    /// The process may still work, so the turn stays and the user is told.
    case alertStalled
}

/// Finds running turns that stopped making progress. Silence only marks the turn for the user; the app stops a turn
/// by itself only at a runaway limit, and never repeats a request on its own.
public enum TurnStallWatch {
    /// How often the app looks at running turns.
    public static let checkInterval: TimeInterval = 15
    /// Silence allowed while the model works, also right after a tool result.
    public static let silentThinkingLimit: TimeInterval = 180
    /// Silence allowed inside a tool call that normally answers fast (read, edit, search).
    public static let nonExemptToolSilentLimit: TimeInterval = 600
    /// Silence allowed between two chunks of a tool call's arguments.
    public static let toolArgumentStallLimit: TimeInterval = 120
    /// Silence after which the app checks whether the turn's process still runs it.
    public static let watchdogInactivityLimit: TimeInterval = 720
    /// Pause between two checks of the same silent turn.
    public static let watchdogProbeInterval: TimeInterval = 60
    /// Arguments are shown to the user from this size.
    public static let toolArgumentVisibleBytes = 4_096
    /// Auto-stop limit: output tokens of a single model step (64 Ki tokens), not of the whole turn.
    public static let runawayOutputTokenLimit = 65_536
    /// Auto-stop limit: UTF-8 bytes of one tool call's arguments while they still stream (128 KiB).
    public static let runawayToolArgumentBytes = 131_072

    /// Words in the name of a tool that may legitimately run for a long time.
    private static let longRunningWords: Set<String> = ["build", "xcodebuild", "test", "tests", "verify", "worker", "wait", "agent", "task"]

    /// Calls that may stay silent without a limit: shell commands, delegation (`think`, as the adapters map it), builds,
    /// tests, project verification and coding workers.
    public static func isExemptLongRunningTool(_ call: AgentToolCall) -> Bool {
        switch call.kind {
        case .execute, .think: return true
        case .read, .edit, .delete, .move, .search: return false
        case .fetch, .switchMode, .other:
            return !longRunningWords.isDisjoint(with: call.title.lowercased().split { !$0.isLetter }.map(String.init))
        }
    }

    /// `hasOtherWork`: the chat has a coding worker, background work or a request waiting for the user.
    /// `awakeSince` is when the Mac last woke: sleep stops the agent too, so silence counts from then at the earliest.
    public static func evaluate(_ turn: TurnActivityTracker, now: Date, awakeSince: Date? = nil, hasOtherWork: Bool = false) -> TurnStallState? {
        guard !hasOtherWork, !turn.openCalls.contains(where: \.awaitingApproval) else { return nil }
        let argument = turn.activeToolArgument
        if turn.largestPendingArgBytes >= runawayToolArgumentBytes, let argument {
            return TurnStallState(turnID: turn.turnID, reason: .runawayOutput, since: argument.startedAt, toolName: argument.toolName,
                                  argumentBytes: turn.largestPendingArgBytes, outputTokens: nil)
        }
        if turn.latestStepOutputTokens >= runawayOutputTokenLimit {
            return TurnStallState(turnID: turn.turnID, reason: .runawayOutput, since: turn.startedAt, toolName: nil,
                                  argumentBytes: nil, outputTokens: turn.latestStepOutputTokens)
        }
        guard !turn.openCalls.contains(where: \.exempt) else { return nil }
        let (reason, limit, tool): (TurnStallReason, TimeInterval, String?) = switch turn.phase {
        case .toolArguments: (.toolArgumentGeneration, toolArgumentStallLimit, argument?.toolName)
        case .toolCall(let name): (.silentToolCall, nonExemptToolSilentLimit, name)
        case .afterTool(let name): (.silentAfterTool, silentThinkingLimit, name)
        case .thinking: (.silentThinking, silentThinkingLimit, nil)
        }
        guard now.timeIntervalSince(max(turn.lastActivityAt, awakeSince ?? .distantPast)) >= limit else { return nil }
        return TurnStallState(turnID: turn.turnID, reason: reason, since: turn.lastActivityAt, toolName: tool,
                              argumentBytes: argument?.bytes, outputTokens: nil)
    }

    /// An exempt long tool does not excuse the check itself: its process may be gone (`watchdogAction` waits if it is not).
    public static func shouldRunWatchdog(_ turn: TurnActivityTracker, now: Date, awakeSince: Date? = nil, hasOtherWork: Bool = false) -> Bool {
        guard !hasOtherWork, !turn.openCalls.contains(where: \.awaitingApproval) else { return false }
        return now.timeIntervalSince(max(turn.lastActivityAt, awakeSince ?? .distantPast)) >= watchdogInactivityLimit
    }

    /// Only a turn whose process is gone is ended; `fallbackAssistantReply` is the final reply in the app's own transcript.
    public static func watchdogAction(turn: TurnActivityTracker, probe: AgentTurnWatchdogProbe, fallbackAssistantReply: String?) -> TurnWatchdogAction {
        guard probe.processState == .gone else { return turn.openCalls.contains(where: \.exempt) ? .wait : .alertStalled }
        let reply = [probe.finalAssistantReply, fallbackAssistantReply].lazy
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
        return reply.map { .reconcileCompleted(reply: $0) } ?? .failAndAlert
    }

    /// Only a runaway output is stopped without the user.
    public static func shouldAutoStop(_ stall: TurnStallState) -> Bool { stall.reason == .runawayOutput }
}
