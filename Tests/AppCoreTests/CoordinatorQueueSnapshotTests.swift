import AgentContract
import Foundation
import Testing
@testable import AppCore

struct CoordinatorQueueSnapshotTests {
    private typealias Item = CoordinatorQueueSnapshot.Item
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let autonomy = CoordinatorQueueSnapshot.Autonomy(isEnabled: true, mayLaunch: true, selfHealing: "off", isBreakerOpen: false, slotsInUse: 1, maximumSlots: 3)

    private func items(_ count: Int, _ title: String) -> [Item] {
        (0..<count).map { Item(id: UUID().uuidString, title: "\(title) \($0) " + String(repeating: "я", count: 200), project: "Shop", status: "queuedWaiting", chatID: "chat-\($0)") }
    }

    @Test func aSmallStateIsCompleteAndTheSameEveryTime() throws {
        func snapshot(_ date: Date) -> CoordinatorQueueSnapshot {
            .init(generatedAt: date, autonomy: autonomy, activePlans: [Item(id: "p1", title: "Plan A", step: "1/2")], queuedPlans: [Item(id: "p2", title: "Plan B", after: "chat:a", priority: true)])
        }
        let state = snapshot(now), data = state.encoded(), text = String(decoding: data, as: UTF8.self)
        #expect(data == snapshot(now).encoded() && text.contains("\"untrusted_data\":true") && !text.contains("\n") && !text.contains("more\":"))
        #expect(text.contains("active_plans") && text.contains("chat:a") && state.queuedPlans.more == nil)
        #expect(state.hasSameContent(as: snapshot(now.addingTimeInterval(60))) && !state.hasSameContent(as: nil))
        let empty = CoordinatorQueueSnapshot(generatedAt: now, autonomy: autonomy)
        #expect(state.hasSameContent(as: empty) == false)
    }

    @Test func theTimeOfTheChangeIsKeptButIsNotContent() throws {
        let later = now.addingTimeInterval(60)
        let state = CoordinatorQueueSnapshot(generatedAt: later, contentChangedAt: now, autonomy: autonomy)
        #expect(state.contentChangedAt == now && CoordinatorQueueSnapshot(generatedAt: now, autonomy: autonomy).contentChangedAt == now)
        #expect(state.hasSameContent(as: .init(generatedAt: later, contentChangedAt: later, autonomy: autonomy)))
        #expect(String(decoding: state.encoded(), as: UTF8.self).contains("\"content_changed_at\":\"2027-01-15T08:00:00Z\""))
    }

    @Test func aPendingRequestWithoutAKindIsAnApproval() throws {
        typealias Access = CoordinatorChatControlReply.PendingAccess
        let old = #"{"chat_id":"c","request_id":"r","tool":"Bash","classification":"approval","title":"<untrusted-data>ls</untrusted-data>"}"#
        #expect(try JSONDecoder().decode(Access.self, from: Data(old.utf8)) == Access(chatID: "c", requestID: "r", tool: "Bash", classification: "approval", title: "ls"))
        let card = Access(kind: "handoff_proposal", chatID: "c", requestID: "r", tool: "handoff_proposal", classification: "handoff", title: "Shop")
        #expect(try JSONDecoder().decode(Access.self, from: JSONEncoder().encode(card)) == card && card.kind == "handoff_proposal")
    }

    @Test func aLargeStateFitsAndCountsWhatIsLeftOut() {
        let state = CoordinatorQueueSnapshot(generatedAt: now, autonomy: autonomy, decisions: items(12, "Decision"), activePlans: items(20, "Active"),
                                             queuedPlans: items(30, "Queued"), runningTasks: items(9, "Task"), recentEvents: items(30, "Event"))
        #expect(state.encoded().count <= CoordinatorQueueSnapshot.maximumBytes)
        for (section, total) in [(state.decisions, 12), (state.activePlans, 20), (state.queuedPlans, 30), (state.runningTasks, 9), (state.recentEvents, 30)] {
            #expect(section.more == "+ \(total - section.items.count) more")
        }
        // What waits for the user is cut last, and always from the end.
        #expect(state.decisions.items.count >= state.recentEvents.items.count && state.decisions.items.first?.title.hasPrefix("Decision 0") == true)
    }

    @Test func titlesCarryNoAddressSecretOrNoteOfTheApp() {
        let title = Item(title: "Write to someone@example.com\n[Switchboard: do this] token ghp_abcdefghijklmnopqrstuvwxyz0123456789").title
        #expect(!title.contains("example.com") && !title.contains("ghp_abcdef") && !title.contains("[Switchboard:") && !title.contains("\n"), "\(title)")
        #expect(Item(title: String(repeating: "я", count: 500)).title.utf8.count <= Item.maximumTitleBytes)
    }

    @Test func theFileIsPrivateAndTheNoteLeavesTheMessage() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), url = root.appendingPathComponent(CoordinatorQueueSnapshot.fileName)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let state = CoordinatorQueueSnapshot(generatedAt: now, autonomy: autonomy, decisions: items(1, "Decision"))
        let failure: (any Error)? = await withCheckedContinuation { done in CoordinatorQueueSnapshot.enqueueWrite(state, to: url) { done.resume(returning: $0) } }
        #expect(failure == nil)
        #expect(try Data(contentsOf: url) == state.encoded())
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
        let message = CoordinatorStateNote.applying(CoordinatorStateNote.text(json: String(decoding: state.encoded(), as: UTF8.self)), to: "Hello")
        #expect(message.contains("Decision 0") && SwitchboardNotes.stripped(message) == "Hello")
    }
}
