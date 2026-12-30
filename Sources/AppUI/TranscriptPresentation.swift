import Combine
import Foundation
import AppCore

/// High-frequency text changes are observed only by the transcript and remote publisher.
@MainActor final class TranscriptPresentation: ObservableObject {
    @Published private(set) var items: [TranscriptItem] = []
    /// Incremented whenever any item before the active tail (last user message) may have changed; streaming deltas
    /// that only append to the active turn keep this stable so `NativeTranscript` can skip O(N) prefix comparisons.
    private(set) var prefixVersion: Int = 0
    /// Items that grow by streamed text in the change being published; nil when it is any other change.
    private(set) var activeDeltaIDs: Set<String>?
    private var hasRemoteReceipts = false
    private var displayInbox: URL?
    private var receiptText: [String: String] = [:]

    func displayItems(project: UUID?, chat: String?) -> [TranscriptItem] {
        guard hasRemoteReceipts, let project, let chat else { return items }
        let inbox = RemoteAttachmentInbox.folder(project: project, chat: chat)
        if displayInbox != inbox {
            displayInbox = inbox
            receiptText.removeAll()
        }
        var result = items
        for index in items.indices where items[index].kind == "user" {
            let text = items[index].text
            guard text.contains(inbox.path) else { continue }
            let displayed = receiptText[text] ?? RemoteAttachmentInbox.displayText(text, inbox: inbox)
            receiptText[text] = displayed
            if displayed != text { result[index].text = displayed }
        }
        return result
    }

    private struct Delta {
        var text: String
        var turn: String?
        var decorate: (inout TranscriptItem) -> Void
    }
    private var pending: [String: Delta] = [:]
    private var order: [String] = []
    private var task: Task<Void, Never>?
    private var generation = 0
    private let interval: Duration

    init(interval: Duration = .milliseconds(75)) { self.interval = interval }

    func replace(_ value: [TranscriptItem]) {
        guard items != value else { return }
        prefixVersion &+= 1
        hasRemoteReceipts = value.contains { $0.kind == "user" && $0.text.contains("/remote-inbox/") }
        items = value
    }

    /// Merges one completed or updated item without scanning the full prefix or bumping `prefixVersion` on tail updates.
    func merge(_ item: TranscriptItem) {
        let split = items.lastIndex { $0.kind == "user" } ?? 0
        if let index = items.lastIndex(where: { $0.id == item.id }) {
            var updated = item
            updated.timing = item.timing ?? items[index].timing
            updated.turnID = item.turnID ?? items[index].turnID
            updated.origin = item.origin ?? items[index].origin
            guard items[index] != updated else { return }
            if index < split || updated.kind == "user" { prefixVersion &+= 1 }
            if updated.kind == "user", updated.text.contains("/remote-inbox/") { hasRemoteReceipts = true }
            items[index] = updated
        } else if item.kind == "user", let index = items.firstIndex(where: {
            $0.kind == "user" && $0.id.hasPrefix("local-user:") && $0.text == item.text
        }) {
            var updated = item
            updated.origin = item.origin ?? items[index].origin
            guard items[index] != updated else { return }
            prefixVersion &+= 1
            if item.text.contains("/remote-inbox/") { hasRemoteReceipts = true }
            items[index] = updated
        } else {
            if item.kind == "user" {
                prefixVersion &+= 1
                if item.text.contains("/remote-inbox/") { hasRemoteReceipts = true }
            }
            items.append(item)
        }
    }

    func enqueue(id: String, text: String, turn: String?, decorate: @escaping (inout TranscriptItem) -> Void = { _ in }) {
        guard !text.isEmpty else { return }
        if pending[id] == nil {
            order.append(id)
            pending[id] = Delta(text: text, turn: turn, decorate: decorate)
        } else {
            pending[id]?.text += text
            pending[id]?.turn = turn
            pending[id]?.decorate = decorate
        }
        guard task == nil else { return }
        let ticket = generation
        let interval = interval
        task = Task { [weak self] in
            do { try await Task.sleep(for: interval) } catch { return }
            guard let self, generation == ticket else { return }
            flush()
        }
    }

    /// Completion/item boundaries publish immediately, including their pending text.
    func flush() {
        task?.cancel(); task = nil
        guard !order.isEmpty else { return }
        let split = items.lastIndex { $0.kind == "user" } ?? 0
        var next = items
        var touchedPrefix = false, addedItem = false
        for id in order {
            guard let delta = pending[id] else { continue }
            if let index = next.lastIndex(where: { $0.id == id }) {
                if index < split { touchedPrefix = true }
                next[index].text += delta.text
                next[index].turnID = delta.turn
                delta.decorate(&next[index])
            } else {
                var item = TranscriptItem(id: id, kind: "assistant", text: delta.text, createdAt: Date())
                item.turnID = delta.turn; delta.decorate(&item)
                next.append(item); addedItem = true
            }
        }
        activeDeltaIDs = addedItem ? nil : Set(order)
        defer { activeDeltaIDs = nil }
        pending.removeAll(keepingCapacity: true); order.removeAll(keepingCapacity: true)
        if touchedPrefix { prefixVersion &+= 1 }
        items = next
    }

    /// Invalidates delayed publication when the selected conversation changes.
    func cancelPending() {
        generation += 1
        task?.cancel(); task = nil
        pending.removeAll(); order.removeAll()
    }
}
