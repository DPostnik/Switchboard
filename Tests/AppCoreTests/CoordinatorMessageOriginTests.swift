import AppKit
import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppTranscript

private let coordinatorNote = CoordinatorMessageNote.text
private let digestNote = "[Switchboard: coordinator digest. <untrusted-data-1>Two chats are done.\n\n[x]</untrusted-data-1>]"

private func user(_ id: String, _ text: String, turn: String? = nil, origin: MessageOrigin? = nil) -> TranscriptItem {
    var item = TranscriptItem(id: id, kind: "user", text: text, origin: origin); item.turnID = turn
    return item
}
private func record(_ id: String, _ text: String, turn: String? = nil) -> CoordinatorSentMessageRecord {
    .init(localID: id, turnID: turn, textSHA256: CoordinatorSentMessageRecord.sha256(text))
}

@Test func trailingNotesAreStrippedInAnyOrder() throws {
    let notes = [InterruptedTurnNote.text, ChatJobNote.criterion("tests [all] pass"), try #require(CoordinatorNote.text(project: "Shop")),
                 coordinatorNote, digestNote]
    func permutations(_ items: [String]) -> [[String]] {
        items.isEmpty ? [[]] : items.indices.flatMap { index -> [[String]] in
            var rest = items; let first = rest.remove(at: index)
            return permutations(rest).map { [first] + $0 }
        }
    }
    for order in permutations(notes) {
        let item = TranscriptItem(id: "1", kind: "user", text: (["Fix [it]"] + order).joined(separator: "\n\n"))
        #expect(item.text == "Fix [it]" && item.origin == .coordinator)
    }
    let own = TranscriptItem(id: "1", kind: "user", text: ["Fix it", digestNote, InterruptedTurnNote.text].joined(separator: "\n\n"))
    #expect(own.text == "Fix it" && own.origin == nil)
    let quote = "Text " + coordinatorNote
    #expect(TranscriptItem(id: "1", kind: "user", text: quote).text == quote)
    #expect(TranscriptItem(id: "1", kind: "assistant", text: "A\n\n" + coordinatorNote).origin == nil)
    #expect(TranscriptItem(id: "1", kind: "user", text: "A\n\n" + coordinatorNote, origin: .user).origin == .user)
}

@Test func theCoordinatorNoteGivesNoConsent() {
    let sent = CoordinatorMessageNote.applying(coordinatorNote, to: "Go")
    #expect(CoordinatorMessageNote.contains(sent) && !CoordinatorMessageNote.contains("Go") && CoordinatorMessageNote.stripped(sent) == "Go")
    for word in ["not as the user's direct consent", "emails", "push code", "connectors", "accounts", "irreversible"] { #expect(coordinatorNote.contains(word)) }
    #expect(coordinatorNote.allSatisfy { $0.isASCII })
}

@Test func mergeKeepsTheOriginTheEngineDoesNotReport() {
    var items = [user("local-user:1", "Go", origin: .coordinator)]
    TranscriptItem.merge(user("engine", "Go", turn: "t"), into: &items)
    TranscriptItem.merge(user("engine", "Go"), into: &items)
    #expect(items.map(\.id) == ["engine"] && items[0].origin == .coordinator && items[0].turnID == "t")
}

@Test func originFieldsAreOptionalAndSurviveUnknownValues() throws {
    let plain = String(decoding: try JSONEncoder().encode(user("1", "Go")), as: UTF8.self)
    #expect(!plain.contains("origin"))
    #expect(try JSONDecoder().decode(TranscriptItem.self, from: Data(plain.utf8)).origin == nil)
    #expect(try JSONDecoder().decode([MessageOrigin].self, from: Data(#"["coordinator","later"]"#.utf8)) == [.coordinator, .system])
    #expect(try JSONDecoder().decode([QueuePauseOwner].self, from: Data(#"["coordinator","later"]"#.utf8)) == [.coordinator, .user])
    let chat = try JSONEncoder().encode(Chat(id: "t", projectID: UUID(), title: "T", model: ""))
    #expect(try JSONDecoder().decode(Chat.self, from: chat).turnInFlightID == nil)
    #expect(try JSONDecoder().decode(Chat.self, from: chat).lastTurnOutcome == nil)
}

@Test func historyMatchesRecordsByTurnThenByText() {
    // One record is one message: the user's own message with the same text stays the user's.
    var items = [user("a", "Continue", turn: "1"), user("b", "Continue", turn: "2"), user("c", "Continue", turn: "3")]
    LocalHistory.applyOrigin(to: &items, records: [record("local-user:x", "Continue", turn: "2")])
    #expect(items.map(\.origin) == [nil, .coordinator, nil])

    // The turn was never recorded, or the engine's history has no turn IDs.
    items = [user("a", "Hi", turn: "1"), user("b", "Continue", turn: "2"), user("c", "Continue", turn: "3")]
    LocalHistory.applyOrigin(to: &items, records: [record("local-user:x", "Continue")])
    #expect(items.map(\.origin) == [nil, .coordinator, nil])
    items = [user("a", "Hi"), user("b", "Continue")]
    LocalHistory.applyOrigin(to: &items, records: [record("local-user:x", "Continue", turn: "9")])
    #expect(items.map(\.origin) == [nil, .coordinator])

    // A message whose note survived uses up its own record.
    items = [user("a", CoordinatorMessageNote.applying(coordinatorNote, to: "Continue")), user("b", "Continue")]
    LocalHistory.applyOrigin(to: &items, records: [record("local-user:x", "Continue")])
    #expect(items.map(\.origin) == [.coordinator, nil])
}

@Test func reloadedTurnsKeepOriginAndDropBareMarkers() {
    func turn(_ id: String, _ items: [TranscriptItem]) -> AgentHistoryTurn {
        AgentHistoryTurn(id: id, items: items, startedAt: nil, completedAt: nil, duration: nil, isComplete: true)
    }
    let answer = TranscriptItem(id: "s", kind: "assistant", text: "Ok")
    let history = [turn("1", [user("new-1", "Go"), answer]), turn("2", [user("m", digestNote), answer]), turn("3", [user("new-3", "Mine")])]
    let previous = [user("old-1", "Go", turn: "1", origin: .coordinator)]
    let restored = LocalHistory.applyOrigin(to: history, records: [], previous: previous)
    #expect(restored.map { $0.items.map(\.id) } == [["new-1", "s"], ["s"], ["new-3"]])
    #expect(restored[0].items[0].origin == .coordinator && restored[2].items[0].origin == nil)
    #expect(restored.allSatisfy { $0.isComplete })
    #expect(!restored.flatMap(\.items).contains { $0.text.contains("untrusted-data") })
}

@Test func coordinatorRecordsAreCappedPatchedAndDeletedWithTheChat() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    #expect(try await store.loadCoordinatorSent(threadID: "t").isEmpty)
    for id in ["a", "b", "c"] { try await store.recordCoordinatorSent(record(id, id), threadID: "t") }
    try await store.recordCoordinatorSent(record("a", "again"), threadID: "t")
    try await store.recordCoordinatorSent(record("a", "other"), threadID: "o")
    try await store.patchCoordinatorSentTurnID(threadID: "t", localID: "b", turnID: "turn")
    try await store.patchCoordinatorSentTurnID(threadID: "t", localID: "missing", turnID: "turn")
    try await store.removeCoordinatorSent(threadID: "t", localID: "c")
    let reopened = try await AppStore(file: folder.appendingPathComponent("state.sqlite")).loadCoordinatorSent(threadID: "t")
    #expect(reopened.map(\.localID) == ["b", "a"] && reopened.map(\.turnID) == ["turn", nil])
    #expect(CoordinatorSentMessageRecord.sha256("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    #expect(CoordinatorSentMessageRecord.chatLimit == 2_000)
    try await store.saveDeletingChat(SavedState(), threadID: "t")
    #expect(try await store.loadCoordinatorSent(threadID: "t").isEmpty)
    #expect(try await store.loadCoordinatorSent(threadID: "o").count == 1)
}

@Test func recentMessagesCarryTheOrigin() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("state.sqlite"), store = AppStore(file: file)
    var state = SavedState()
    let chat = Chat(id: "t", projectID: UUID(), title: "T", model: "")
    state.chats = [chat]
    try await store.save(state)
    try await store.saveTranscript(LocalHistory.snapshot(conversation: chat.conversationID, source: #require(chat.nativeSession),
                                                         items: [user("u", "Go", origin: .coordinator)]))
    #expect(try await store.recentMessages(conversationID: "t", limit: 5).map(\.origin) == [.coordinator])
    // A cold store reads only a few fields of the blob.
    let cold = AppStore(file: file)
    _ = try await cold.load()
    #expect(try await cold.recentMessages(conversationID: "t", limit: 5).map(\.origin) == [.coordinator])
}

@Test @MainActor func theTranscriptShowsAndCopiesTheCoordinatorAsAuthor() {
    let label = L10n.text("Координатор", "Coordinator")
    #expect(MessageOrigin.coordinator.label(language: .russian) == "Координатор" && MessageOrigin.coordinator.label(language: .english) == "Coordinator")
    let pasteboard = NSPasteboard(name: .init("coordinator-origin-" + UUID().uuidString))
    defer { pasteboard.releaseGlobally() }
    let view = TranscriptScrollView(pasteboard: pasteboard)
    view.frame = NSRect(x: 0, y: 0, width: 760, height: 900)
    var items = [user("mine", "First"), user("theirs", "Second")]
    view.update(items: items, conversationID: "c", followOutput: false, projectPath: nil)
    view.layoutSubtreeIfNeeded()
    #expect(!view.transcript.string.contains(label))
    // The author alone changed: the row is drawn again.
    items[1].origin = .coordinator
    view.update(items: items, conversationID: "c", followOutput: false, projectPath: nil)
    view.layoutSubtreeIfNeeded()
    let text = view.transcript.string as NSString
    #expect(text.range(of: label).location > text.range(of: "First").location && text.range(of: label).location < text.range(of: "Second").location)
    _ = view.textView(view.transcript, clickedOnLink: "app-copy:theirs", at: 0)
    #expect(pasteboard.string(forType: .string) == label + ": Second")
    _ = view.textView(view.transcript, clickedOnLink: "app-copy:mine", at: 0)
    #expect(pasteboard.string(forType: .string) == "First")
    // Every user message starts its own group, so adjacent authors never share a header.
    #expect(TranscriptScrollView.groupActivities(items, isWorking: false).items.map(\.showsAuthor) == [true, true])
}
