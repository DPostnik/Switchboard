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

extension TranscriptItem {
    /// Agent items recorded before agent names were stored come from the original Codex connection; non-Codex history
    /// is named when it is read (`LocalHistory.items`). Newer items always carry their agent's name.
    public static let legacyAgentName = "Codex"
    /// The name shown over an agent's message or actions.
    public var speakerName: String { agentName ?? Self.legacyAgentName }
}
