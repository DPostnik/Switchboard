import Foundation
import AgentContract

/// What the agent did in one turn besides its messages, in counts only: the snapshot stays small, and the web client
/// asks for the bodies (`RemoteTurnDetail`).
public struct RemoteTurnSummary: Codable, Identifiable, Sendable, Equatable {
    /// At most this many of the latest turns in a snapshot.
    public static let chatLimit = 20
    /// ID of a turn without messages, or of the part of a transcript before its first message.
    public static let leadingID = "leading"
    /// The first agent message of the turn; its user message while there is none; else `leadingID`.
    public var id: String
    /// True when `id` is a user message, so the summary goes after it; otherwise it goes before the message.
    public var after: Bool?
    /// Rows of the actions list; a call and its result are one row.
    public var actions: Int?
    public var thinking: Bool?
    public var thinkingSeconds: Int?
    public var planDone: Int?
    public var planTotal: Int?
    public init(id: String, after: Bool? = nil, actions: Int? = nil, thinking: Bool? = nil, thinkingSeconds: Int? = nil,
                planDone: Int? = nil, planTotal: Int? = nil) {
        self.id = id; self.after = after; self.actions = actions; self.thinking = thinking
        self.thinkingSeconds = thinkingSeconds; self.planDone = planDone; self.planTotal = planTotal
    }
}

/// On-demand page of one chat's messages (`kind: "chat_history"`). It never goes to the cloud database.
public struct RemoteChatHistoryPage: Codable, Sendable, Equatable {
    public static let pageSize = 40
    /// Longest text of one message; a longer one is cut and marked `truncated`.
    public static let textLimit = 12_000
    public static let maxEncodedBytes = 32_768
    /// Oldest first.
    public var messages: [RemoteMessage]
    /// Turns whose summary is placed at a message of this page.
    public var turnSummaries: [RemoteTurnSummary]?
    /// Compactions placed after a message of this page.
    public var compactions: [RemoteCompactionMarker]?
    /// Message ID to send as `before` for the previous page; nil when nothing older is left.
    public var before: String?
    /// All user and agent messages of the chat.
    public var total: Int
    /// The chat is not in a shared project.
    public var notFound: Bool?
    /// The stored transcript could not be read.
    public var unavailable: Bool?

    public init(notFound: Bool? = nil, unavailable: Bool? = nil) {
        messages = []; total = 0; self.notFound = notFound; self.unavailable = unavailable
    }
    /// The latest messages of `items`, or the ones that precede the message `before`. An unknown `before` gives no messages.
    public init(items: [TranscriptItem], before cursor: String? = nil, running: Bool = false, turnID: String? = nil, runningSince: Date? = nil) {
        self.init()
        let history = items.filter(RemoteTurnHistory.isMessage)
        total = history.count
        let end = cursor.map { id in history.firstIndex { $0.id == id } ?? 0 } ?? history.count
        let start = max(0, end - Self.pageSize)
        let times = RemoteTurnHistory.messageTimes(history, running: running, turnID: turnID, runningSince: runningSince)
        let formatter = ISO8601DateFormatter()
        messages = (start..<end).map { index in
            let item = history[index]
            var message = RemoteMessage(id: item.id, role: item.kind, text: item.text, origin: item.origin,
                                        at: times[index].at.map(formatter.string(from:)), duration: times[index].duration)
            if item.text.count > Self.textLimit {
                message.text = RemoteMessage.clip(item.text, limit: Self.textLimit); message.truncated = true
            }
            return message
        }
        if start > 0 { before = messages.first?.id }
        // What precedes the first message belongs to the page that starts the chat.
        let startsChat = start == 0 && (end > 0 || cursor == nil), ids = Set(messages.map(\.id))
        let summaries = RemoteTurnHistory.segments(items).compactMap { segment -> RemoteTurnSummary? in
            let anchor = RemoteTurnHistory.anchor(segment).id
            return ids.contains(anchor) || startsChat && anchor == RemoteTurnSummary.leadingID ? RemoteTurnHistory.summary(segment) : nil
        }
        turnSummaries = summaries.isEmpty ? nil : summaries
        let markers = RemoteCompactionMarker.extract(from: items, limit: items.count)
            .filter { $0.afterMessageID.map(ids.contains) ?? startsChat }
        compactions = markers.isEmpty ? nil : markers
    }

    /// Moves the oldest messages to the previous page until this one fits one live packet; a single longer message is cut.
    public func encodedJSON() -> String {
        var page = self
        while true {
            if let json = RemoteTurnHistory.encoded(page, limit: Self.maxEncodedBytes) { return json }
            if page.messages.count > 1 {
                let moved = page.messages.removeFirst().id
                page.before = page.messages.first?.id
                page.turnSummaries?.removeAll { $0.id == moved || $0.id == RemoteTurnSummary.leadingID }
                page.compactions?.removeAll { $0.afterMessageID == moved || $0.afterMessageID == nil }
            } else if let text = page.messages.first?.text, !text.isEmpty {
                page.messages[0].text = text.count > 1 ? RemoteMessage.clip(text, limit: text.count / 2) : ""
                page.messages[0].truncated = true
            } else { return #"{"messages":[],"total":0,"unavailable":true}"# }
        }
    }
}

/// One row of a turn's actions list: a shell command or a tool call together with its result.
public struct RemoteTurnActionStep: Codable, Identifiable, Sendable, Equatable {
    public var id: String
    public var title: String
    /// First line of a shell command; nil for other tools.
    public var command: String?
    public var badge: String?
    /// `AgentToolCall.Status`; nil when unknown.
    public var status: String?
    public var exitCode: Int?
    public var failed: Bool?
    public var seconds: Int?
    /// Ends of the paths the call names, each with its line when known.
    public var locations: [String]?
    /// The `step` section has more than this row.
    public var hasDetail: Bool?
}

/// On-demand part of one turn (`kind: "turn_detail"`): its thinking, actions, one action or its plan. It never goes to the
/// cloud database. File changes are named by path only.
public struct RemoteTurnDetail: Codable, Sendable, Equatable {
    public enum Section: String, Sendable, CaseIterable { case thinking, actions, step, plan }
    public static let maxEncodedBytes = 32_768
    /// Unicode scalars of text per page.
    public static let pageChars = 10_000
    public static let pageSteps = 40
    public static let commandLimit = 4_000

    /// Text of the `thinking` section, or the output of the `step` section, from `offset` on.
    public var text: String?
    /// Position of this page: Unicode scalars of the redacted text, or rows of the actions list.
    public var offset: Int?
    /// `offset` of the next page; nil on the last one.
    public var nextOffset: Int?
    public var totalChars: Int?
    public var thinkingSeconds: Int?
    public var steps: [RemoteTurnActionStep]?
    public var totalSteps: Int?
    public var title: String?
    public var command: String?
    public var inputSummary: String?
    public var status: String?
    public var exitCode: Int?
    public var failed: Bool?
    public var seconds: Int?
    public var locations: [String]?
    public var plan: RemoteChatPlan?
    /// A part of the text or the command is missing: the Mac stores long bodies without their middle.
    public var capped: Bool?
    /// The chat was archived, so the Mac keeps only the first line.
    public var archived: Bool?
    /// The chat is not in a shared project, or it has no such turn, step or section.
    public var notFound: Bool?
    /// The stored transcript could not be read.
    public var unavailable: Bool?

    public init(notFound: Bool? = nil, unavailable: Bool? = nil) { self.notFound = notFound; self.unavailable = unavailable }

    /// Moves the end of the text or list to the next page until this one fits one live packet.
    public func encodedJSON() -> String {
        var detail = self
        while true {
            if let json = RemoteTurnHistory.encoded(detail, limit: Self.maxEncodedBytes) { return json }
            let start = detail.offset ?? 0
            if let text = detail.text, text.unicodeScalars.count > 256 {
                let kept = text.unicodeScalars.count / 2
                detail.text = RemoteTurnHistory.prefix(text, kept)
                detail.nextOffset = start + kept
            } else if let steps = detail.steps, steps.count > 1 {
                detail.steps = Array(steps.dropLast())
                detail.nextOffset = start + steps.count - 1
            } else if let command = detail.command, command.unicodeScalars.count > 256 {
                detail.command = RemoteTurnHistory.prefix(command, command.unicodeScalars.count / 2) + "…"
                detail.capped = true
            } else if let steps = detail.plan?.steps, steps.count > 1 {
                detail.plan?.steps.removeLast()
            } else { return #"{"unavailable":true}"# }
        }
    }
}

/// Splits a transcript into turns for the web client. Turns and action rows follow the Mac's transcript
/// (`TranscriptScrollView.groupActivities` and `activitySteps`). Texts are redacted before they are cut: a cut secret no
/// longer matches its pattern.
public enum RemoteTurnHistory {
    static let titleLimit = 200
    static let lineLimit = 160
    static let badgeLimit = 60
    static let summaryLimit = 400
    static let rowLocations = 3
    static let stepLocations = 10

    /// What the user and the agent wrote, and a model's refusal to answer.
    public static func isMessage(_ item: TranscriptItem) -> Bool { isMessage(kind: item.kind) }
    static func isMessage(kind: String) -> Bool { kind == "user" || kind == "assistant" || kind == "refusal" }

    /// When each of `messages` was written: an answer when it was completed, a user message when its turn started.
    /// `turnID` and `runningSince` describe the running turn.
    public static func messageTimes(_ messages: [TranscriptItem], running: Bool = false, turnID: String? = nil,
                                    runningSince: Date? = nil) -> [(at: Date?, duration: Int?)] {
        var starts: [String: Date] = [:]
        for item in messages {
            if let turn = item.turnID, let started = item.timing?.startedAt, starts[turn] == nil { starts[turn] = started }
        }
        if running, let turnID, let runningSince, starts[turnID] == nil { starts[turnID] = runningSince }
        return messages.enumerated().map { index, item in
            if item.kind != "user" { return (item.timing?.completedAt ?? item.createdAt, item.timing?.resolvedDurationSeconds) }
            var nextTurnStart: Date?
            var cursor = index + 1
            while cursor < messages.count && messages[cursor].kind != "user" {
                if let startedAt = messages[cursor].timing?.startedAt {
                    nextTurnStart = startedAt
                    break
                }
                cursor += 1
            }
            return (item.createdAt ?? item.turnID.flatMap { starts[$0] } ?? nextTurnStart
                        ?? (running && index == messages.count - 1 ? runningSince : nil), nil)
        }
    }

    // MARK: Turns

    static func segments(_ items: [TranscriptItem]) -> [ArraySlice<TranscriptItem>] {
        var result: [ArraySlice<TranscriptItem>] = [], start = 0
        for index in items.indices where items[index].kind == "user" {
            if index > start { result.append(items[start..<index]) }
            start = index
        }
        if start < items.count { result.append(items[start...]) }
        return result
    }

    static func anchor(_ segment: ArraySlice<TranscriptItem>) -> (id: String, after: Bool?) {
        if let answer = segment.first(where: { $0.kind == "assistant" }) { return (answer.id, nil) }
        if let user = segment.first(where: { $0.kind == "user" }) { return (user.id, true) }
        return (RemoteTurnSummary.leadingID, nil)
    }

    /// Nil when the turn has no thinking, actions or plan.
    static func summary(_ segment: ArraySlice<TranscriptItem>) -> RemoteTurnSummary? {
        let actions = steps(segment).count, thinking = thinkingItems(segment)
        let plan = AgentPlan.latest(in: segment).flatMap { RemoteChatPlan(plan: $0.plan) }
        guard actions > 0 || !thinking.isEmpty || plan != nil else { return nil }
        let anchor = anchor(segment)
        return RemoteTurnSummary(id: anchor.id, after: anchor.after, actions: actions > 0 ? actions : nil, thinking: thinking.isEmpty ? nil : true,
                                 thinkingSeconds: thinkingSeconds(thinking), planDone: plan?.steps.count { $0.status == "completed" },
                                 planTotal: plan?.steps.count)
    }

    /// Summaries of the turns that the last `limit` messages belong to, oldest first. Reads only those turns.
    public static func summaries(in items: [TranscriptItem], lastMessages limit: Int) -> [RemoteTurnSummary] {
        var start = items.count, messages = 0
        while start > 0, messages < limit {
            start -= 1
            if isMessage(items[start]) { messages += 1 }
        }
        while start > 0, start < items.count, items[start].kind != "user" { start -= 1 }
        return segments(Array(items[start...])).compactMap(summary).suffix(RemoteTurnSummary.chatLimit)
    }

    /// The turn that shows the message `id`. Any of its messages names it: its first answer may come after the request.
    private static func segment(_ items: [TranscriptItem], turn id: String) -> ArraySlice<TranscriptItem>? {
        let segments = segments(items)
        if id == RemoteTurnSummary.leadingID { return segments.first.flatMap { $0.first?.kind == "user" ? nil : $0 } }
        return segments.first { $0.contains { isMessage($0) && $0.id == id } }
    }

    // MARK: Actions

    struct Step {
        var item: TranscriptItem
        var result: TranscriptItem?
        var isCommand = false
        /// An item stored before structured calls existed: a call or a result with its own row.
        var isLegacy: Bool { !isCommand && item.toolCall == nil }
        var outcome: ActivityDetail.Outcome? {
            ActivityDetail.outcome(isLegacy && item.id.hasSuffix(ActivityDetail.resultSuffix) ? item : result)
        }
    }

    static func steps(_ segment: ArraySlice<TranscriptItem>) -> [Step] {
        let actions = segment.filter { $0.kind == "activity" }
        let commands = Set(actions.lazy.filter(ActivityDetail.isShellCall).map(\.id))
        let calls = commands.union(actions.lazy.filter { $0.toolCall != nil }.map(\.id))
        let folded = Set(calls.map(ActivityDetail.resultID(of:)))
        let results = Dictionary(actions.lazy.filter { folded.contains($0.id) }.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        return actions.compactMap { item in
            if calls.contains(item.id) {
                return Step(item: item, result: results[ActivityDetail.resultID(of: item.id)], isCommand: commands.contains(item.id))
            }
            return folded.contains(item.id) ? nil : Step(item: item)
        }
    }

    private static func thinkingItems(_ segment: ArraySlice<TranscriptItem>) -> [TranscriptItem] {
        segment.filter { $0.kind == ActivityDetail.thinkingKind && !ActivityDetail.thinkingText($0).allSatisfy(\.isWhitespace) }
    }
    private static func thinkingSeconds(_ items: [TranscriptItem]) -> Int? {
        let known = items.compactMap(\.seconds)
        return known.isEmpty ? nil : wholeSeconds(max(1, known.reduce(0, +)))
    }
    /// Nil for less than a second, as the Mac shows it.
    private static func wholeSeconds(_ seconds: Double?) -> Int? {
        guard let seconds, seconds.isFinite, seconds >= 1, seconds < 1e7 else { return nil }
        return Int(seconds.rounded())
    }

    private static func failed(_ step: Step) -> Bool {
        switch step.outcome {
        case .exit, .failed: true
        case .succeeded, nil: step.item.toolCall?.status == .failed
        }
    }
    private static func exitCode(_ step: Step) -> Int? {
        switch step.outcome {
        case .succeeded: step.isCommand || step.result?.exitCode != nil ? 0 : nil
        case .exit(let code): code
        case .failed, nil: nil
        }
    }
    private static func status(_ step: Step) -> String? {
        let own = step.item.toolCall?.status
        if own == .rejected || own == .cancelled { return own?.rawValue }
        if failed(step) { return AgentToolCall.Status.failed.rawValue }
        return step.result == nil ? own?.rawValue : AgentToolCall.Status.completed.rawValue
    }

    private static func redactedCommand(_ call: TranscriptItem) -> String {
        if let command = ActivityRetention.parsedCall(call.text)?.input["command"] as? String { return CodingWorkerRedaction.redact(command) }
        // A command read out of a broken JSON body is cut while it is read.
        var safe = call
        safe.text = CodingWorkerRedaction.redact(call.text)
        return ActivityDetail.command(safe)
    }
    private static func title(_ step: Step) -> String {
        if let title = step.item.toolCall?.title, !title.isEmpty { return line(CodingWorkerRedaction.redact(title), titleLimit) }
        if step.isCommand { return line(redactedCommand(step.item), titleLimit) }
        if let call = ActivityRetention.parsedCall(step.item.text) {
            let value = ActivityRetention.headlineKeys.lazy.compactMap { call.input[$0] as? String }.first { !$0.isEmpty }
            return line(call.name + (value.map { " · " + CodingWorkerRedaction.redact($0) } ?? ""), titleLimit)
        }
        return line(ActivityRetention.headline(CodingWorkerRedaction.redact(step.item.text), limit: titleLimit), titleLimit)
    }
    /// The last two parts of each path: enough to know the file, without the Mac's folders.
    private static func locations(_ step: Step, limit: Int) -> [String]? {
        guard let call = step.item.toolCall else { return nil }
        var seen = Set<String>(), result: [String] = []
        for location in call.locations + call.diffs.map({ .init(path: $0.path) }) where seen.insert(location.path).inserted {
            guard result.count < limit else { break }
            let path = CodingWorkerRedaction.redact(location.path), parts = path.split(separator: "/")
            result.append(prefix((parts.count > 2 ? "…/" + parts.suffix(2).joined(separator: "/") : path), lineLimit)
                + (location.line.map { ":\($0)" } ?? ""))
        }
        return result.isEmpty ? nil : result
    }

    /// What the action printed or returned, as stored. Diffs are left out, also when a tool returns one as text.
    private static func output(_ step: Step) -> String {
        if step.isLegacy { return ActivityDetail.thinkingText(step.item) }
        let call = step.item.toolCall
        if step.isCommand {
            guard let result = step.result else { return call?.terminal?.output ?? "" }
            return ActivityDetail.output(result, lineLimit: .max, byteLimit: .max).text
        }
        var parts = call?.content.compactMap { content -> String? in
            switch content {
            case .text(let text): text
            case .terminal(let terminal): terminal.output
            case .diff: nil
            }
        } ?? []
        if let result = step.result.map(ActivityDetail.thinkingText), !parts.contains(result) { parts.append(result) }
        let changesFiles = call.map { [.edit, .delete, .move].contains($0.kind) || !$0.diffs.isEmpty } ?? false
        return parts.filter { part in
            !part.allSatisfy(\.isWhitespace)
                && !(changesFiles && part.range(of: #"(?m)^(?:@@ |diff --git |\+\+\+ )"#, options: .regularExpression) != nil)
        }.joined(separator: "\n\n")
    }

    static func row(_ step: Step) -> RemoteTurnActionStep {
        let command = step.isCommand ? redactedCommand(step.item) : nil, title = title(step)
        let shownCommand = command.map { line($0, lineLimit) }
        let hasDetail = if step.isLegacy {
            line(output(step), titleLimit) != title
        } else {
            step.result != nil || shownCommand != command || step.item.toolCall?.inputSummary?.isEmpty == false || !output(step).isEmpty
                || (locations(step, limit: stepLocations)?.count ?? 0) > rowLocations
        }
        return RemoteTurnActionStep(
            id: step.item.id, title: title, command: shownCommand,
            badge: step.item.toolCall?.badge.flatMap { $0.isEmpty ? nil : line(CodingWorkerRedaction.redact($0), badgeLimit) },
            status: status(step), exitCode: exitCode(step), failed: failed(step) ? true : nil,
            seconds: wholeSeconds(step.result?.seconds ?? step.item.seconds), locations: locations(step, limit: rowLocations),
            hasDetail: hasDetail ? true : nil)
    }

    // MARK: Detail

    /// One page of a turn's `section`; `turn` is `RemoteTurnSummary.id`, `step` an ID of its actions list.
    public static func detail(_ items: [TranscriptItem], turn: String, section: RemoteTurnDetail.Section, step: String? = nil,
                              offset: Int = 0) -> RemoteTurnDetail {
        guard let segment = segment(items, turn: turn) else { return RemoteTurnDetail(notFound: true) }
        var detail = RemoteTurnDetail()
        switch section {
        case .thinking:
            let thinking = thinkingItems(segment)
            guard !thinking.isEmpty else { return RemoteTurnDetail(notFound: true) }
            let text = thinking.map { ActivityDetail.thinkingText($0).trimmingCharacters(in: .whitespacesAndNewlines) }.joined(separator: "\n\n")
            setText(text, offset: offset, of: &detail)
            detail.thinkingSeconds = thinkingSeconds(thinking)
            setCompleteness(thinking, of: &detail)
        case .actions:
            let steps = steps(segment), start = min(max(0, offset), steps.count)
            let page = steps[start...].prefix(RemoteTurnDetail.pageSteps)
            detail.steps = page.map(row)
            detail.offset = start; detail.totalSteps = steps.count
            detail.nextOffset = page.endIndex < steps.count ? page.endIndex : nil
        case .step:
            guard let step = steps(segment).first(where: { $0.item.id == step }) else { return RemoteTurnDetail(notFound: true) }
            setText(output(step), offset: offset, of: &detail)
            setCompleteness([step.item, step.result].compactMap { $0 }, of: &detail)
            detail.title = title(step)
            if step.isCommand {
                let command = redactedCommand(step.item)
                detail.command = prefix(command, RemoteTurnDetail.commandLimit)
                if detail.command != command { detail.command? += "…"; detail.capped = true }
            }
            detail.inputSummary = step.item.toolCall?.inputSummary.flatMap { $0.isEmpty ? nil : prefix(CodingWorkerRedaction.redact($0), summaryLimit) }
            detail.status = status(step); detail.exitCode = exitCode(step); detail.failed = failed(step) ? true : nil
            detail.seconds = wholeSeconds(step.result?.seconds ?? step.item.seconds)
            detail.locations = locations(step, limit: stepLocations)
        case .plan:
            guard let latest = AgentPlan.latest(in: segment) else { return RemoteTurnDetail(notFound: true) }
            var plan = latest.plan
            plan.explanation = plan.explanation.map(CodingWorkerRedaction.redact)
            for index in plan.entries.indices { plan.entries[index].content = CodingWorkerRedaction.redact(plan.entries[index].content) }
            detail.plan = RemoteChatPlan(plan: plan, turnID: latest.turnID)
            if detail.plan == nil { detail.notFound = true }
        }
        return detail
    }

    private static func setText(_ stored: String, offset: Int, of detail: inout RemoteTurnDetail) {
        let scalars = CodingWorkerRedaction.redact(stored).unicodeScalars, total = scalars.count
        let start = min(max(0, offset), total), page = scalars.dropFirst(start).prefix(RemoteTurnDetail.pageChars)
        detail.text = String(page)
        detail.offset = start; detail.totalChars = total
        detail.nextOffset = start + page.count < total ? start + page.count : nil
    }
    private static func setCompleteness(_ items: [TranscriptItem], of detail: inout RemoteTurnDetail) {
        if items.contains(where: { $0.reduced == true }) { detail.archived = true }
        if items.contains(where: { $0.fullLength != nil && $0.reduced != true }) { detail.capped = true }
    }

    // MARK: Limits

    /// Counted in Unicode scalars, because one character can hold any number of them.
    static func prefix(_ text: String, _ limit: Int) -> String { String(text.unicodeScalars.prefix(limit)) }
    private static func line(_ text: String, _ limit: Int) -> String { prefix(ActivityDetail.oneLine(text, limit: limit), limit) }

    /// Nil when the JSON is longer than `limit` bytes.
    static func encoded(_ value: some Encodable, limit: Int) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        guard let data = try? encoder.encode(value), data.count <= limit else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
