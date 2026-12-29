import Foundation
import AgentContract
import AppCore

/// One running prompt turn of one session: turns `session/update` notifications into the current contract's events.
///
/// Mapping (stage C contract): message chunks stream as `.delta` into one assistant item per segment (a tool call or
/// thought between chunks starts a new segment, a `messageId` names one); thought chunks become a thinking item; a tool
/// call is an `activity` item carrying its `AgentToolCall` (kind, status, title, locations, diffs and terminals), updated
/// in place by `toolCallId`, whose result item (`<call>:result`) carries the call's text output once it completes or
/// fails; the plan is the turn's `AgentPlan` (one plan item per turn, replaced on every update); `usage_update` is the
/// context size; a completed compaction is a `compaction` item. Commands, config options and the title are session
/// state the integration handles outside the turn; other known updates return nil and are counted.
struct ACPTurn {
    static let thinkingInterval: TimeInterval = 0.25
    let id: String
    let cwd: String
    let startedAt: Date
    /// Approval behavior of the turn's role: forward prompts to the user, or refuse every prompt.
    let attended: Bool
    /// Whether this turn came from an interactive chat (vs scheduled run); only interactive turns get in-turn
    /// continuation prompts after an Antigravity silent `end_turn` refusal.
    let interactive: Bool
    private(set) var items: [TranscriptItem]
    var cancelRequested = false
    private var segment = 0
    private var message: (id: String, text: String)?
    private var thought: (id: String, text: String, started: Date, published: Date)?
    private var tools: [String: ACPToolState] = [:]
    private var usedRecorded = Set<String>()
    private var compactionSummaries: [String: String] = [:]
    /// The latest app-side permission refusal during this turn (`denyList`, `outsideBoundary`, `shellOff`, `network`,
    /// `unattended`). Cleared as "silent" once the agent emits assistant text after it, so an agent that ends the turn
    /// immediately on `reject_once` without replying (Antigravity 1.5.26/1.6.2) can be prompted once to finish answering
    /// instead of ending silently.
    struct AppRefusal: Equatable {
        let reason: String
        let target: String
    }
    private(set) var lastRefusal: AppRefusal?
    private(set) var refusalCount = 0
    var lastContinuedRefusalCount = 0
    var refusalContinuations = 0
    private var hadAssistantTextAfterRefusal = false
    /// Non-nil when an app-side refusal occurred and no assistant message followed it in this turn.
    var silentRefusal: AppRefusal? { hadAssistantTextAfterRefusal ? nil : lastRefusal }

    mutating func recordRefusal(reason: String, target: String) {
        lastRefusal = AppRefusal(reason: reason, target: target)
        refusalCount += 1
        hadAssistantTextAfterRefusal = false
    }

    struct ACPToolState {
        var title: String
        var kind: String?
        var status: String?
        var locations: [ACPToolCallLocation] = []
        var rawInput: JSONValue?
        var content: [ACPToolCallContent] = []
        var rawOutput: JSONValue?
        var started: Date
        /// The app's own state of the call while the agent reports none: waiting for approval, refused, or ended with the turn.
        var appStatus: AgentToolCall.Status?
        /// Input text collected from deltas until the call carries its whole `rawInput`.
        var inputText = ""
        var rawInputBytes = 0
        /// How many times the input grew.
        var rawInputUpdateCount = 0
        var rawInputStartedAt: Date?
        var inputPublishedAt = Date.distantPast

        mutating func inputGrew(to bytes: Int, at now: Date) {
            // An empty input (`{}`) announces the call; it is not a first piece.
            guard bytes > max(2, rawInputBytes) else { return }
            rawInputBytes = bytes; rawInputUpdateCount += 1
            rawInputStartedAt = rawInputStartedAt ?? now
        }
        /// The model still writes a large or multi-chunk input.
        var isGeneratingInput: Bool {
            ACPTurn.status(self) == .pending && (rawInputUpdateCount > 1 || rawInputBytes >= TurnStallWatch.toolArgumentVisibleBytes)
        }
    }

    init(id: String, cwd: String, prompt: TranscriptItem, attended: Bool, interactive: Bool = true, startedAt: Date = Date()) {
        self.id = id; self.cwd = cwd; self.attended = attended; self.interactive = interactive; self.startedAt = startedAt; items = [prompt]
    }

    static func userItem(turn: String, text: String) -> TranscriptItem {
        var item = TranscriptItem(id: "user:" + turn, kind: "user", text: text)
        item.turnID = turn
        return item
    }
    static func callID(turn: String, tool: String) -> String { turn + ":tool:" + tool }

    private mutating func store(_ item: TranscriptItem) { TranscriptItem.merge(item, into: &items) }

    /// Stores a side-channel item (such as a compaction divider read from the native transcript) in this turn's history.
    mutating func recordHistoryItem(_ item: TranscriptItem) { store(item) }

    /// Payloads for one known update kind, or nil when the kind is not surfaced as an event.
    mutating func apply(_ kind: String, _ update: JSONValue, at now: Date = Date()) -> [AgentEvent.Payload]? {
        switch kind {
        case "agent_message_chunk":
            let text = Self.chunkText(update)
            guard !text.isEmpty else { return [] }
            if lastRefusal != nil { hadAssistantTextAfterRefusal = true }
            var payloads = closeThought(at: now)
            let named = update["messageId"].string.map { id + ":assistant:" + $0 }
            if let currentID = message?.id, named == nil || named == currentID {
                message?.text.append(text)
            } else {
                payloads += closeMessage()
                segment += 1
                message = (named ?? id + ":assistant:\(segment)", text)
                payloads.append(.status(turn: id, text: nil))
            }
            payloads.append(.delta(turn: id, item: message!.id, text: text))
            return payloads
        case "agent_thought_chunk":
            let text = Self.chunkText(update)
            guard !text.isEmpty else { return [] }
            var payloads = closeMessage()
            if thought != nil {
                thought?.text.append(text)
            } else {
                segment += 1
                thought = (id + ":thinking:\(segment)", text, now, .distantPast)
                payloads.append(.status(turn: id, text: L10n.text("Думает…", "Thinking…")))
            }
            if let published = thought?.published, now.timeIntervalSince(published) >= Self.thinkingInterval,
               let current = thought {
                thought?.published = now
                var item = TranscriptItem(id: current.id, kind: ActivityDetail.thinkingKind, text: current.text)
                item.turnID = id
                store(item); payloads.append(.item(item))
            }
            return payloads
        case "tool_call", "tool_call_update":
            guard let call = ACPToolCall(json: update) else { return [] }
            return closeMessage() + closeThought(at: now) + tool(call, at: now)
        case "plan":
            let plan = Self.plan(update)
            // Stored for the record's history; the app turns the event into the same item.
            store(plan.transcriptItem(turn: id))
            return [.plan(turn: id, plan)]
        case "usage_update":
            guard let used = update["used"].int, let size = update["size"].int else { return [] }
            return [.usage(turn: id, total: nil, snapshot: UsageSnapshot(last: used, window: size, measuredAt: now))]
        case "compaction_summary_chunk":
            let text = Self.chunkText(update)
            guard !text.isEmpty, let compaction = update["compactionId"].string else { return [] }
            compactionSummaries[compaction, default: ""].append(text)
            return []
        case "compaction_update":
            guard let compaction = update["compactionId"].string else { return [] }
            switch update["status"].string {
            case "completed":
                let headline = L10n.text("Контекст разговора сжат", "Conversation context compacted")
                let summary = compactionSummaries.removeValue(forKey: compaction)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let text = (summary.map { $0.isEmpty ? headline : headline + "\n" + $0 }) ?? headline
                var item = TranscriptItem(id: id + ":compaction:" + compaction, kind: "compaction", text: text, phase: "completed")
                item.compaction = ContextCompaction()
                store(item)
                return [.item(item), .status(turn: id, text: nil)]
            case "in_progress": return [.status(turn: id, text: L10n.text("Сжимает контекст…", "Compacting context…"))]
            default:
                compactionSummaries.removeValue(forKey: compaction)
                return [.status(turn: id, text: nil)]
            }
        case "notice":
            let parts = [update["title"].string, update["description"].string]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !parts.isEmpty else { return [] }
            return [.warning(parts.joined(separator: ": "))]
        default: return nil
        }
    }

    /// A permission request names a tool call that may not have been announced yet.
    mutating func observe(permission call: ACPToolCall, at now: Date = Date()) -> [AgentEvent.Payload] {
        closeMessage() + closeThought(at: now) + tool(call, at: now)
    }

    func tool(_ id: String) -> ACPToolState? { tools[id] }

    /// Sets the app's state of a call (approval asked, refused, ended with the turn) and shows it; nil returns to the agent's.
    mutating func mark(_ toolCallID: String, _ status: AgentToolCall.Status?) -> [AgentEvent.Payload] {
        guard var state = tools[toolCallID], state.appStatus != status, !Self.status(state).isFinal || status == nil else { return [] }
        state.appStatus = status
        tools[toolCallID] = state
        let item = callItem(toolCallID, state)
        store(item)
        return [.item(item)]
    }

    private func callItem(_ toolCallID: String, _ state: ACPToolState) -> TranscriptItem {
        let shell = Self.shellCommand(state)
        var item = TranscriptItem(id: Self.callID(turn: id, tool: toolCallID), kind: "activity", text: shell ?? Self.callText(state))
        item.turnID = id
        if shell != nil { item.tool = ActivityDetail.acpCommandTool }
        item.toolCall = Self.toolCall(toolCallID, state)
        return ActivityRetention.cap(item)
    }

    private mutating func tool(_ call: ACPToolCall, at now: Date) -> [AgentEvent.Payload] {
        var state = tools[call.toolCallId] ?? ACPToolState(title: call.title ?? call.toolCallId, started: now)
        let wasFinished = ["completed", "failed"].contains(state.status ?? "")
        if let title = call.title, !title.isEmpty { state.title = title }
        if let kind = call.kind { state.kind = kind }
        if let status = call.status {
            // The agent's own status replaces the app's, except that a call refused by the app stays rejected through
            // intermediate `in_progress`/`pending` and final `failed` updates (unless the agent actually completed it).
            if !(state.appStatus == .rejected && status != "completed") { state.appStatus = nil }
            state.status = status
        }
        if let locations = call.locations { state.locations = locations }
        if let input = call.rawInput {
            state.rawInput = input
            state.inputGrew(to: Self.inputText(input).utf8.count, at: now)
        } else if let delta = call.inputDelta {
            state.inputText += delta
            state.inputGrew(to: state.inputText.utf8.count, at: now)
        } else if !state.inputText.isEmpty, let input = try? JSONDecoder().decode(JSONValue.self, from: Data(state.inputText.utf8)) {
            // Permission checks and the transcript read the command and paths from the whole input.
            state.rawInput = input; state.inputText = ""
        }
        if let content = call.content { state.content = content }
        if let output = call.rawOutput { state.rawOutput = output }
        // Every chunk would otherwise re-encode and store the whole growing input.
        let onlyInput = call.title == nil && call.kind == nil && call.content == nil && call.locations == nil && call.rawOutput == nil
        if state.isGeneratingInput, state.rawInputUpdateCount > 1, onlyInput, call.rawInput != nil || call.inputDelta != nil {
            guard now.timeIntervalSince(state.inputPublishedAt) >= Self.thinkingInterval else { tools[call.toolCallId] = state; return [] }
        }
        if state.isGeneratingInput { state.inputPublishedAt = now }
        tools[call.toolCallId] = state
        if let plan = Self.updateStepsPlan(state) {
            store(plan.transcriptItem(turn: id))
            var payloads: [AgentEvent.Payload] = [.plan(turn: id, plan)]
            if !wasFinished, let status = state.status, ["completed", "failed"].contains(status) {
                payloads.append(.status(turn: id, text: nil))
            }
            return payloads
        }
        let callItem = callItem(call.toolCallId, state)
        store(callItem)
        var payloads: [AgentEvent.Payload] = [.item(callItem)]
        if !wasFinished, state.status == "pending" || state.status == "in_progress" || state.status == nil {
            let title = Self.displayTitle(state)
            payloads.append(.status(turn: id, text: state.isGeneratingInput
                ? ToolArgumentProgress(callID: callItem.id, toolName: title, bytes: state.rawInputBytes,
                                       startedAt: state.rawInputStartedAt ?? now).formattedLabel(now: now)
                : ActivityDetail.oneLine(title)))
        }
        if let status = state.status, ["completed", "failed"].contains(status) {
            let text = Self.resultText(state)
            var result = TranscriptItem(id: ActivityDetail.resultID(of: callItem.id), kind: "activity", text: text)
            result.turnID = id
            if Self.shellCommand(state) != nil { result.exitCode = ActivityDetail.leadingExitCode(text) }
            result.failed = (status == "failed" || (result.exitCode != nil && result.exitCode != 0)) ? true : nil
            result.seconds = max(0, now.timeIntervalSince(state.started))
            result = ActivityRetention.cap(result)
            store(result)
            payloads.append(.item(result))
            if !wasFinished { payloads.append(.status(turn: id, text: nil)) }
            if status == "completed", usedRecorded.insert(call.toolCallId).inserted {
                payloads.append(.capability(Self.capability(state, cwd: cwd, decision: .used, turn: id)))
            }
        }
        return payloads
    }

    /// Ends open text segments, for the end of the turn or before another kind of content.
    mutating func close(at now: Date = Date()) -> [AgentEvent.Payload] { closeMessage() + closeThought(at: now) }

    /// The end of the turn: open segments close, and calls a cancelled or failed turn left unfinished end with it (after an
    /// uncertain end their state is unknown and stays as last reported).
    mutating func close(outcome: AgentExecutionOutcome, at now: Date = Date()) -> [AgentEvent.Payload] {
        var payloads = close(at: now)
        guard outcome == .cancelled || outcome == .failed else { return payloads }
        for key in tools.keys.sorted() where tools[key].map({ !Self.status($0).isFinal }) == true {
            let ended = mark(key, outcome == .cancelled ? .cancelled : .failed)
            for case .item(let item) in ended { store(item) }
            payloads += ended
        }
        return payloads
    }

    private mutating func closeMessage() -> [AgentEvent.Payload] {
        guard let current = message else { return [] }
        message = nil
        var item = TranscriptItem(id: current.id, kind: "assistant", text: current.text)
        item.turnID = id
        store(item)
        return [.item(item)]
    }

    private mutating func closeThought(at now: Date) -> [AgentEvent.Payload] {
        guard let current = thought else { return [] }
        thought = nil
        var item = TranscriptItem(id: current.id, kind: ActivityDetail.thinkingKind, text: current.text)
        item.turnID = id
        item.seconds = max(0, now.timeIntervalSince(current.started))
        store(item)
        return [.item(item)]
    }

    static func chunkText(_ update: JSONValue) -> String {
        ACPContentBlock(json: update["content"])?.display ?? ""
    }

    /// Title first (the transcript's headline), then kind, locations and the raw input as data.
    static func callText(_ state: ACPToolState) -> String {
        var lines = [state.title]
        if let kind = state.kind { lines.append(L10n.text("Вид: ", "Kind: ") + kind) }
        for location in state.locations { lines.append(location.path + (location.line.map { ":\($0)" } ?? "")) }
        if let input = state.rawInput, input != .null { lines.append(input.display) }
        return lines.joined(separator: "\n")
    }

    /// The call's text output; diffs and terminals ride on its `AgentToolCall`.
    static func resultText(_ state: ACPToolState) -> String {
        var parts = state.content.filter { $0.type == "content" }.map(\.display).filter { !$0.isEmpty }
        if parts.isEmpty, let output = state.rawOutput, output != .null, output != .object([:]) { parts.append(output.display) }
        return parts.joined(separator: "\n\n")
    }

    /// Shell command line of an `execute` call (excludes MCP tool executions whose input has `ServerName`/`ToolName`).
    static func shellCommand(_ state: ACPToolState) -> String? {
        guard state.kind == "execute", let input = state.rawInput else { return nil }
        for key in ["CommandLine", "command", "cmd"] {
            if let text = input[key].string?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
        }
        return nil
    }

    /// Normalizes awkward relative-traversal file titles (e.g. `File ../../../../...`) using the call's location path.
    static func displayTitle(_ state: ACPToolState) -> String {
        if state.title.hasPrefix("File "), state.title.contains("../"), let path = state.locations.first?.path, !path.isEmpty {
            switch state.kind {
            case "read": return ToolCallText.read(path)
            case "edit": return ToolCallText.edit(path)
            case "delete": return ToolCallText.delete(path)
            default: return ToolCallText.name(path)
            }
        }
        return state.title
    }

    /// Antigravity updates its checklist through the `update_steps` tool rather than ACP `plan` updates.
    static func updateStepsPlan(_ state: ACPToolState) -> AgentPlan? {
        let lower = state.title.lowercased()
        guard lower == "run update_steps" || lower == "update_steps", let rawSteps = state.rawInput?["steps"] else { return nil }
        let array: [JSONValue]
        if case .array(let items) = rawSteps {
            array = items
        } else if let encoded = rawSteps.string,
                  let decoded = try? JSONDecoder().decode([JSONValue].self, from: Data(encoded.utf8)) {
            array = decoded
        } else {
            return nil
        }
        let entries: [AgentPlan.Entry] = array.compactMap { entry in
            let title = (entry["title"].string ?? entry["content"].string)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty else { return nil }
            let status: AgentPlan.Entry.Status = switch entry["status"].string {
            case "done", "completed": .completed
            case "in_progress": .inProgress
            case "skipped": .skipped
            case "failed": .failed
            default: .pending
            }
            return AgentPlan.Entry(content: title, status: status, priority: .medium)
        }
        return entries.isEmpty ? nil : AgentPlan(entries: entries)
    }

    static func status(_ state: ACPToolState) -> AgentToolCall.Status {
        if let app = state.appStatus { return app }
        switch state.status {
        case "in_progress": return .inProgress
        case "completed": return .completed
        case "failed": return .failed
        default: return .pending
        }
    }

    static func kind(_ raw: String?) -> AgentToolCall.Kind {
        raw == "switch_mode" ? .switchMode : raw.flatMap(AgentToolCall.Kind.init(rawValue:)) ?? .other
    }

    /// The call in the contract's form. Text output stays in the result item, so the row shows it once.
    static func toolCall(_ id: String, _ state: ACPToolState) -> AgentToolCall {
        let content: [AgentToolCall.Content] = state.content.compactMap { entry in
            switch entry.type {
            case "diff": entry.path.map { .diff(.init(path: $0, oldText: entry.oldText, newText: entry.newText ?? "")) }
            // The client offers no terminals, so a compliant agent sends none; one that does is named, never read.
            case "terminal": .terminal(.init(command: nil))
            default: nil
            }
        }
        var summary: String?
        if let input = state.rawInput, input != .null, input != .object([:]) {
            let line = ActivityDetail.oneLine(inputText(input), limit: 200)
            if !line.isEmpty { summary = line }
        }
        var call = AgentToolCall(id: id, kind: kind(state.kind), status: status(state), title: Self.displayTitle(state),
                                 locations: state.locations.map { .init(path: $0.path, line: $0.line) }, content: content, inputSummary: summary)
        if state.isGeneratingInput { call.inputBytes = state.rawInputBytes }
        return call
    }

    private static func inputText(_ input: JSONValue) -> String {
        if let text = input.string { return text }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: (try? encoder.encode(input)) ?? Data(), as: UTF8.self)
    }

    static func plan(_ update: JSONValue) -> AgentPlan {
        let entries = update["entries"].array.compactMap(ACPPlanEntry.init(json:))
        return AgentPlan(entries: entries.map { entry in
            let status: AgentPlan.Entry.Status = switch entry.status {
            case "completed": .completed
            case "in_progress": .inProgress
            case "skipped": .skipped
            case "failed": .failed
            default: .pending
            }
            let priority = entry.priority.flatMap(AgentPlan.Entry.Priority.init(rawValue:)) ?? .medium
            return AgentPlan.Entry(content: entry.content, status: status, priority: priority)
        })
    }

    static func capability(_ state: ACPToolState, cwd: String, decision: AgentCapabilityRecord.Decision, turn: String?) -> AgentCapabilityRecord {
        let target = state.locations.first?.path ?? ActivityDetail.oneLine(state.title, limit: 200)
        let capability: AgentCapabilityRecord.Capability
        switch state.kind {
        case "read", "search": capability = .read
        case "edit", "delete", "move": capability = state.locations.allSatisfy { isInside($0.path, cwd) } ? .writeInProject : .writeOutside
        case "execute": capability = .shell
        case "fetch": capability = .network
        default:
            let lower = state.title.lowercased()
            let browser = lower.contains("switchboard_browser") || lower.contains("switchboard_user_chrome")
                || lower.hasPrefix("browser_") || lower.contains("mcp__switchboard_browser") || lower.contains("mcp__switchboard_user_chrome")
            capability = browser ? .browser : .other
        }
        return AgentCapabilityRecord(tool: state.kind ?? "other", capability: capability, target: target, decision: decision, turn: turn)
    }

    /// Lexical containment of an absolute path in the project; only used for ledger labels and to refuse prompts.
    /// Decodes `file://` URLs and percent-encoded paths (e.g. `%20` for spaces) before lexical standardization so
    /// granted paths with spaces are not falsely rejected while `%2e%2e` traversals and NUL bytes stay refused.
    static func isInside(_ path: String, _ root: String) -> Bool {
        let baseURL = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        let base = baseURL.path
        let prefix = base.hasSuffix("/") ? base : base + "/"
        func contains(_ candidate: String) -> Bool {
            guard !candidate.contains("\0") else { return false }
            let target = URL(fileURLWithPath: candidate, relativeTo: baseURL).standardizedFileURL.path
            return target == base || target.hasPrefix(prefix)
        }
        if path.hasPrefix("file://"), let url = URL(string: path), url.isFileURL {
            return contains(url.path)
        }
        if contains(path) { return true }
        if path.contains("%"), let decoded = path.removingPercentEncoding, decoded != path {
            return contains(decoded)
        }
        return false
    }
}
