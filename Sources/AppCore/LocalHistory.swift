import Foundation
import AgentContract
import CryptoKit

public enum LocalHistory {
    public static func snapshot(conversation: ConversationID, source: AgentSessionReference,
                                turns: [AgentHistoryTurn], timings: [String: ResponseTiming] = [:],
                                capturedAt: Date = Date()) throws -> AgentTranscriptSnapshot {
        let items = turns.flatMap { turn in
            var entries = turn.items
            for index in entries.indices { entries[index].turnID = turn.id }
            Self.applyAgentName(to: &entries, agent: source.connection.agent)
            ResponseTiming.apply(turn.timing(fallback: timings[turn.id ?? ""]), to: &entries)
            return entries
        }
        return try snapshot(conversation: conversation, source: source, items: items,
                            completeness: turns.allSatisfy(\.isComplete) ? .complete : .partial, capturedAt: capturedAt)
    }

    public static func snapshot(conversation: ConversationID, source: AgentSessionReference,
                                items: [TranscriptItem], completeness: AgentTranscriptSnapshot.Completeness = .partial,
                                capturedAt: Date = Date()) throws -> AgentTranscriptSnapshot {
        try snapshotWithItemsJSON(conversation: conversation, source: source, items: items,
                                  completeness: completeness, capturedAt: capturedAt).snapshot
    }

    /// Builds a normalized snapshot and returns the `.sortedKeys` JSON bytes of `items` used to compute `revision`,
    /// so `AppStore` can splice them into the stored blob without encoding `items` a second time.
    public static func snapshotWithItemsJSON(conversation: ConversationID, source: AgentSessionReference,
                                             items: [TranscriptItem], completeness: AgentTranscriptSnapshot.Completeness = .partial,
                                             capturedAt: Date = Date()) throws -> (snapshot: AgentTranscriptSnapshot, itemsJSON: Data) {
        // Tool bodies enter the store capped (`ActivityRetention`), whichever path recorded them.
        let normalized = items.map { entry in
            let item = ActivityRetention.cap(entry)
            return AgentTranscriptItem(id: item.id, kind: .init(rawValue: item.kind) ?? .activity,
                                       text: item.text, presentation: item)
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let itemsJSON = try encoder.encode(normalized)
        let revision = SHA256.hash(data: itemsJSON).map { String(format: "%02x", $0) }.joined()
        let snapshot = AgentTranscriptSnapshot(conversation: conversation, source: source, revision: revision,
                                               capturedAt: capturedAt, completeness: completeness, items: normalized)
        return (snapshot, itemsJSON)
    }

    private struct SnapshotHeader: Encodable {
        let version: Int
        let conversation: ConversationID
        let source: AgentSessionReference
        let revision: String
        let capturedAt: Date
        let completeness: AgentTranscriptSnapshot.Completeness
    }

    /// Encodes `snapshot` by encoding its small header and splicing pre-encoded `itemsJSON` bytes directly.
    public static func encodeSnapshot(_ snapshot: AgentTranscriptSnapshot, itemsJSON: Data) throws -> Data {
        let header = SnapshotHeader(version: snapshot.version, conversation: snapshot.conversation,
                                    source: snapshot.source, revision: snapshot.revision,
                                    capturedAt: snapshot.capturedAt, completeness: snapshot.completeness)
        let headerData = try JSONEncoder().encode(header)
        guard headerData.last == UInt8(ascii: "}") else {
            return try JSONEncoder().encode(snapshot)
        }
        var out = Data(capacity: headerData.count + 9 + itemsJSON.count)
        out.append(headerData.dropLast())
        out.append(contentsOf: #","items":"#.utf8)
        out.append(itemsJSON)
        out.append(UInt8(ascii: "}"))
        return out
    }

    public static func agentName(for agent: AgentID) -> String {
        switch agent.rawValue {
        case AgentID.codex.rawValue: "Codex"
        case AgentID.claudeCode.rawValue: "Claude"
        case "antigravity": "Antigravity"
        case "gemini-cli": "Gemini"
        default: agent.rawValue
        }
    }

    public static func applyAgentName(to entries: inout [TranscriptItem], agent: AgentID, name: String? = nil) {
        guard agent != .codex else { return }
        let resolved = (name?.isEmpty == false ? name : nil) ?? agentName(for: agent)
        for index in entries.indices where entries[index].agentName == nil {
            entries[index].agentName = resolved
        }
    }

    /// Restores who wrote each user message: from the transcript shown or stored so far (`previous`), then from the
    /// messages the coordinator is known to have sent. The app's own marker messages are left out.
    public static func applyOrigin(to items: inout [TranscriptItem], records: [CoordinatorSentMessageRecord],
                                   previous: [TranscriptItem] = []) {
        restoreOrigin(in: &items, records: records, previous: previous)
        items.removeAll(where: isBareMarker)
    }

    /// The same for an engine's history, whose items may lack their turn IDs.
    public static func applyOrigin(to turns: [AgentHistoryTurn], records: [CoordinatorSentMessageRecord],
                                   previous: [TranscriptItem] = []) -> [AgentHistoryTurn] {
        var all = turns.flatMap { turn in
            turn.items.map { item in
                var item = item
                item.turnID = item.turnID ?? turn.id
                return item
            }
        }
        let engine = all
        restoreOrigin(in: &all, records: records, previous: previous)
        guard all != engine || all.contains(where: isBareMarker) else { return turns }
        var start = 0
        return turns.map { turn in
            defer { start += turn.items.count }
            return turn.replacingItems(all[start..<start + turn.items.count].filter { !isBareMarker($0) })
        }
    }

    private static func isBareMarker(_ item: TranscriptItem) -> Bool {
        item.kind == "user" && item.origin == .system && item.text.isEmpty
    }

    private static func restoreOrigin(in items: inout [TranscriptItem], records: [CoordinatorSentMessageRecord], previous: [TranscriptItem]) {
        struct TurnText: Hashable { let turn: String; let text: String }
        var known: [String: MessageOrigin] = [:], knownTexts: [TurnText: MessageOrigin] = [:]
        for item in previous where item.kind == "user" {
            guard let origin = item.origin else { continue }
            known[item.id] = origin
            if let turn = item.turnID { knownTexts[TurnText(turn: turn, text: item.text)] = origin }
        }
        // Each record stands for one message, so the user's own message with the same text stays the user's.
        var open = Set(records.indices)
        let byID = Dictionary(records.indices.map { (records[$0].localID, $0) }, uniquingKeysWith: { _, last in last })
        let byTurn = Dictionary(records.indices.compactMap { index in records[index].turnID.map { ($0, index) } }, uniquingKeysWith: { _, last in last })
        let byText = Dictionary(grouping: records.indices, by: { records[$0].textSHA256 })
        func sameText(_ item: TranscriptItem) -> Int? {
            guard !open.isEmpty else { return nil }
            return byText[CoordinatorSentMessageRecord.sha256(item.text)]?.first {
                // Two different known turns are two different messages.
                open.contains($0) && (records[$0].turnID == nil || item.turnID == nil)
            }
        }
        for index in items.indices where items[index].kind == "user" {
            let item = items[index]
            if item.origin == nil {
                items[index].origin = known[item.id] ?? item.turnID.flatMap { knownTexts[TurnText(turn: $0, text: item.text)] }
            }
            if let record = [byID[item.id], item.turnID.flatMap { byTurn[$0] }].compactMap({ $0 }).first(where: open.contains) {
                open.remove(record)
                items[index].origin = items[index].origin ?? records[record].origin ?? .coordinator
            } else if items[index].origin?.isCoordinator == true, let record = sameText(item) {
                open.remove(record)
            }
        }
        for index in items.indices where items[index].kind == "user" && items[index].origin == nil {
            guard let record = sameText(items[index]) else { continue }
            open.remove(record)
            items[index].origin = records[record].origin ?? .coordinator
        }
    }

    public static func items(_ snapshot: AgentTranscriptSnapshot) -> [TranscriptItem] {
        snapshot.items.map { entry in
            var item = entry.presentation ?? TranscriptItem(id: entry.id, kind: entry.kind.rawValue, text: entry.text)
            item.id = entry.id; item.text = entry.text
            if item.agentName == nil && snapshot.source.connection.agent != .codex {
                item.agentName = Self.agentName(for: snapshot.source.connection.agent)
            }
            return item
        }
    }

    /// Preserves per-message timestamps recorded while the chat ran when the engine's history replaces the transcript.
    public static func applyTimestamps(to turns: [AgentHistoryTurn], previous: [TranscriptItem],
                                       timings: [String: ResponseTiming] = [:]) -> [AgentHistoryTurn] {
        struct TurnText: Hashable { let turn: String; let text: String }
        var byID: [String: Date] = [:]
        var userByTurnText: [TurnText: Date] = [:]
        var localUsersByText: [String: [Date]] = [:]
        for item in previous {
            let timestamp = item.createdAt ?? (item.kind == "assistant" ? item.timing?.completedAt : nil)
            guard let timestamp else { continue }
            if byID[item.id] == nil { byID[item.id] = timestamp }
            if item.kind == "user" {
                if let turn = item.turnID, userByTurnText[TurnText(turn: turn, text: item.text)] == nil {
                    userByTurnText[TurnText(turn: turn, text: item.text)] = timestamp
                }
                if item.id.hasPrefix("local-user:") {
                    localUsersByText[item.text, default: []].append(timestamp)
                }
            }
        }
        return turns.map { turn in
            let turnTiming = turn.timing(fallback: turn.id.flatMap { timings[$0] })
            let lastAssistantIndex = turn.items.lastIndex { $0.kind == "assistant" }
            var changed = false
            let updated = turn.items.enumerated().map { index, item -> TranscriptItem in
                guard item.createdAt == nil else { return item }
                var next = item
                if let known = byID[item.id] {
                    next.createdAt = known
                } else if item.kind == "user" {
                    if let turnID = item.turnID ?? turn.id, let known = userByTurnText[TurnText(turn: turnID, text: item.text)] {
                        next.createdAt = known
                    } else if var queue = localUsersByText[item.text], !queue.isEmpty {
                        next.createdAt = queue.removeFirst()
                        localUsersByText[item.text] = queue
                    } else if let startedAt = turnTiming?.startedAt {
                        next.createdAt = startedAt
                    }
                } else if item.kind == "assistant", index == lastAssistantIndex {
                    next.createdAt = item.timing?.completedAt ?? turnTiming?.completedAt
                }
                if next.createdAt != item.createdAt { changed = true }
                return next
            }
            return changed ? turn.replacingItems(updated) : turn
        }
    }

    private struct LightTranscriptBlob: Decodable {
        struct Item: Decodable {
            struct Presentation: Decodable {
                let kind: String
                let turnID: String?
                let origin: MessageOrigin?
                let plan: AgentPlan?
                let createdAt: Date?
                let timing: ResponseTiming?
            }
            let id: String
            let kind: String
            let text: String
            let presentation: Presentation?
        }
        let version: Int
        let conversation: ConversationID
        let items: [Item]
    }

    /// Lightweight decoder for stored transcript blobs that preserves `createdAt` and `timing` alongside the latest plan.
    public static func recentMessagesAndPlan(from blob: Data, conversationID: String, limit: Int,
                                             timings: [String: ResponseTiming] = [:])
        -> (messages: [TranscriptItem], plan: (plan: AgentPlan, turnID: String?)?)? {
        guard let light = try? JSONDecoder().decode(LightTranscriptBlob.self, from: blob),
              light.version == AgentTranscriptSnapshot.schemaVersion,
              light.conversation.value == conversationID else { return nil }
        let latestPlan: (plan: AgentPlan, turnID: String?)? = light.items.lazy.reversed().compactMap { item in
            guard let presentation = item.presentation, presentation.kind == AgentPlan.itemKind, let plan = presentation.plan else { return nil }
            return (plan, presentation.turnID)
        }.first
        var messages: [TranscriptItem] = light.items.compactMap { entry in
            let kind = entry.presentation?.kind ?? entry.kind
            guard RemoteTurnHistory.isMessage(kind: kind) else { return nil }
            var item = TranscriptItem(id: entry.id, kind: kind, text: "",
                                      timing: entry.presentation?.timing,
                                      origin: entry.presentation?.origin,
                                      createdAt: entry.presentation?.createdAt)
            item.text = entry.text
            item.turnID = entry.presentation?.turnID
            return item
        }
        if !timings.isEmpty {
            var lastAssistantByTurn: [String: Int] = [:]
            for index in messages.indices where messages[index].kind == "assistant" {
                if let turnID = messages[index].turnID { lastAssistantByTurn[turnID] = index }
            }
            for (turnID, index) in lastAssistantByTurn where messages[index].timing == nil {
                if let timing = timings[turnID] { messages[index].timing = timing }
            }
        }
        return (Array(messages.suffix(limit)), latestPlan)
    }

    public static func notice(_ snapshot: AgentTranscriptSnapshot?, language: AppLanguage = L10n.language) -> String {
        guard let snapshot else {
            return L10n.text("Локальная история ещё не сохранена. Подключи исходного агента, чтобы загрузить её.",
                             "Local history has not been saved yet. Connect the original agent to load it.", language: language)
        }
        switch snapshot.completeness {
        case .complete:
            return L10n.text("Показана сохранённая история. Последние изменения могут отсутствовать.",
                             "Showing saved history. Recent changes may be missing.", language: language)
        case .partial:
            return L10n.text("Сохранена неполная история: часть сообщений, вложений или деталей инструментов может отсутствовать.",
                             "Saved history is incomplete: some messages, attachments or tool details may be missing.", language: language)
        case .unavailable:
            return L10n.text("История недоступна в локальном снимке. Подключи исходного агента для загрузки.",
                             "History is unavailable in the local snapshot. Connect the original agent to load it.", language: language)
        }
    }
}

extension MessageOrigin {
    /// Shown on a message that the user did not write; nil for the user's own.
    public func label(language: AppLanguage = L10n.language) -> String? {
        switch self {
        case .coordinator: L10n.text("Координатор", "Coordinator", language: language)
        case .coordinatorAutoReply: L10n.text("Авто-ответ координатора", "Coordinator auto-reply", language: language)
        case .user, .system: nil
        }
    }
}

extension TranscriptItem {
    /// The message as it is copied out of the app, with its author when the user did not write it.
    public func copyText(language: AppLanguage = L10n.language) -> String {
        guard kind == "user", let author = origin?.label(language: language) else { return text }
        return author + ": " + text
    }
    /// Agent items recorded before agent names were stored come from the original Codex connection; non-Codex history
    /// is named when it is read (`LocalHistory.items`). Newer items always carry their agent's name.
    public static let legacyAgentName = "Codex"
    /// The name shown over an agent's message or actions.
    public var speakerName: String { agentName ?? Self.legacyAgentName }
}
