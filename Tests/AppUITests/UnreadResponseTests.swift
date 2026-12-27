@testable import CodexAdapter
import AgentContract
import AppKit
import Foundation
import Testing
import AppCore
import AppTranscript
@testable import AppUI

@Test func unreadResponseSurvivesPersistenceAndLegacyChatsDecode() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    var chat = Chat(id: "thread", projectID: UUID(), title: "Chat", model: "")
    let legacy = try JSONEncoder().encode(chat)
    #expect(try JSONDecoder().decode(Chat.self, from: legacy).hasUnreadResponse == false)
    chat.unreadCompletionID = "turn:thread:first"
    var state = SavedState()
    state.chats = [chat]
    try await store.save(state)
    #expect(try await store.load().chats.first?.unreadCompletionID == "turn:thread:first")
    state.chats[0].unreadCompletionID = nil
    try await store.save(state)
    #expect(try await store.load().chats.first?.hasUnreadResponse == false)
}

@Test @MainActor func readingCompletionRequiresCurrentLoadedChatAndMatchingCompletion() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite"))
    let model = WorkspaceModel(store: store)
    let project = Project(path: folder.path)
    model.state.projects = [project]
    model.state.chats = [Chat(id: "thread", projectID: project.id, title: "Chat", model: "")]
    model.persistDelay = .milliseconds(50)
    model.recordUnreadCompletion(threadID: "thread", completionID: "latest")
    model.notices = [AppNotice(threadID: "thread", title: "Ответ готов", detail: "", completionID: "latest"),
                     AppNotice(threadID: "thread", title: "Требуется действие", detail: "")]
    model.chatID = "other"
    model.markResponseRead(threadID: "thread", completionID: "latest")
    #expect(model.state.chats[0].hasUnreadResponse)
    model.chatID = "thread"
    model.markResponseRead(threadID: "thread", completionID: "older")
    #expect(model.state.chats[0].hasUnreadResponse)
    model.loadingChat = true
    model.markResponseRead(threadID: "thread", completionID: "latest")
    #expect(model.state.chats[0].hasUnreadResponse)
    model.loadingChat = false
    model.showingJobs = true
    model.markResponseRead(threadID: "thread", completionID: "latest")
    #expect(model.state.chats[0].hasUnreadResponse)
    model.showingJobs = false
    model.openArchive()
    model.markResponseRead(threadID: "thread", completionID: "latest")
    #expect(model.state.chats[0].hasUnreadResponse)
    model.archiveViewingChat = true
    model.markResponseRead(threadID: "thread", completionID: "latest")
    #expect(!model.state.chats[0].hasUnreadResponse)
    #expect(model.notices.count == 1)
    #expect(model.notices.first?.completionID == nil)
    // Drain the model's asynchronous persistence before removing its temporary home.
    for _ in 0..<100 {
        await Task.yield()
        if let saved = try await store.load().chats.first, !saved.hasUnreadResponse { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    Issue.record("Read state was not persisted")
}

@Test @MainActor func turnWithoutAnswerCanBeReadFromIncompleteHistory() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let model = WorkspaceModel(store: AppStore(file: folder.appendingPathComponent("state.sqlite")))
    model.state.chats = [Chat(id: "thread", projectID: UUID(), title: "Chat", model: "")]
    model.chatID = "thread"
    model.localHistoryNotice = "partial"
    model.recordUnreadCompletion(threadID: "thread", completionID: "turn:thread:failed")
    model.markResponseRead(threadID: "thread", completionID: "turn:thread:failed")
    #expect(model.state.chats[0].hasUnreadResponse)
    var prompt = TranscriptItem(id: "user:failed", kind: "user", text: "Вопрос")
    prompt.turnID = "failed"
    model.items = [prompt]
    model.markResponseRead(threadID: "thread", completionID: "turn:thread:failed")
    #expect(!model.state.chats[0].hasUnreadResponse)
    try await Task.sleep(for: .milliseconds(50)) // Let persistence finish before removing the folder.
}

@Test @MainActor func unreadLongTranscriptOpensAtEndAndTracksTheActualEnd() {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
    let items = [TranscriptItem(id: "reply", kind: "assistant", text: String(repeating: "Ответ агента\n", count: 100))]
    view.update(items: items, conversationID: "thread", followOutput: true, unreadCompletionID: "completion")
    view.layoutSubtreeIfNeeded()
    #expect(view.isAtTranscriptEnd)
    view.transcript.scrollRangeToVisible(NSRange(location: view.transcript.string.utf16.count, length: 0))
    view.layoutSubtreeIfNeeded()
    #expect(view.isAtTranscriptEnd)
    view.contentView.scroll(to: .zero)
    view.reflectScrolledClipView(view.contentView)
    view.update(items: items + [TranscriptItem(id: "next", kind: "assistant", text: "Новый ответ")],
                conversationID: "thread", followOutput: true, unreadCompletionID: "next-completion")
    view.layoutSubtreeIfNeeded()
    #expect(!view.isAtTranscriptEnd)
}

@Test @MainActor func detachedTranscriptCannotAcknowledgeUnreadResponse() async throws {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
    var acknowledged = false
    view.onReadToEnd = { _, _ in acknowledged = true }
    view.update(items: [TranscriptItem(id: "reply", kind: "assistant", text: "Короткий ответ")],
                conversationID: "thread", followOutput: true, unreadCompletionID: "completion")
    view.layoutSubtreeIfNeeded()
    #expect(view.isAtTranscriptEnd)
    try await Task.sleep(for: .milliseconds(20))
    #expect(!acknowledged)
}

@Test @MainActor func readingActionClearsOnlyItsNoticeWithoutApproving() {
    let model = WorkspaceModel()
    let request = CodexInteraction(id: UUID(), session: .init(connection: .originalCodex, nativeID: "thread"),
                                   turn: "turn", kind: .approval(canAllow: true), reason: nil, details: "")
    let action = PendingAction(interaction: request, threadID: "thread")
    model.pending = [action]
    model.notices = [
        AppNotice(threadID: "thread", title: "Действие", detail: "", actionID: action.id),
        AppNotice(threadID: "other", title: "Действие", detail: "", actionID: action.id),
        AppNotice(threadID: "thread", title: "Ответ", detail: "", completionID: "unread")
    ]
    model.chatID = "other"
    model.markActionRead(action)
    #expect(model.notices.count == 3)
    model.chatID = "thread"
    model.loadingChat = true
    model.markActionRead(action)
    #expect(model.notices.count == 3)
    model.loadingChat = false
    model.showingJobs = true
    model.markActionRead(action)
    #expect(model.notices.count == 3)
    model.showingJobs = false
    model.markActionRead(action)
    #expect(model.notices.count == 2)
    #expect(model.notices.contains { $0.threadID == "other" })
    #expect(model.notices.contains { $0.completionID == "unread" })
    #expect(model.pending.map(\.id) == [action.id])
    model.markActionRead(action)
    #expect(model.notices.count == 2)
}

@Test @MainActor func completedAnswerCanBeReadWhileNextTurnIsRunning() {
    let view = TranscriptScrollView()
    view.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
    let items = [TranscriptItem(id: "finished", kind: "assistant", text: "Готово ✅"),
                 TranscriptItem(id: "next", kind: "assistant", text: String(repeating: "Следующий ответ\n", count: 100))]
    view.update(items: items, conversationID: "thread", followOutput: false, isWorking: true,
                unreadCompletionID: "completion", unreadResponseItemID: "finished")
    view.layoutSubtreeIfNeeded()
    view.contentView.scroll(to: .zero)
    view.reflectScrolledClipView(view.contentView)
    #expect(!view.isAtTranscriptEnd)
    #expect(view.isUnreadResponseVisible)
    view.update(items: items, conversationID: "thread", followOutput: false, isWorking: true,
                unreadCompletionID: "newer", unreadResponseItemID: "next")
    view.layoutSubtreeIfNeeded()
    #expect(!view.isUnreadResponseVisible)
}

@Test @MainActor func anOpenOrRecentlyReadChatIsNotAutoArchived() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let store = AppStore(file: folder.appendingPathComponent("state.sqlite")), model = WorkspaceModel(store: store, summaryResources: nil)
    let project = Project(path: folder.path), old = Date().addingTimeInterval(-30 * 24 * 3600)
    var chat = Chat(session: .init(connection: .appClaude, nativeID: UUID().uuidString), projectID: project.id, title: "Chat", model: "m")
    chat.updated = old
    let id = chat.id
    model.state.projects = [project]; model.state.chats = [chat]; model.claudeConnected = true
    #expect(model.autoArchiveCandidates() == [id])
    // Only the chat on screen is protected, not one behind another page.
    model.chatID = id
    #expect(model.autoArchiveCandidates().isEmpty)
    model.showingJobs = true
    #expect(model.autoArchiveCandidates() == [id])
    model.showingJobs = false

    model.recordUnreadCompletion(threadID: id, completionID: "done")
    model.markResponseRead(threadID: id, completionID: "done")
    model.chatID = nil
    let read = try #require(model.chat(id)?.readAt)
    #expect(model.chat(id)?.updated == old && model.autoArchiveCandidates().isEmpty)
    #expect(model.autoArchiveCandidates(now: read.addingTimeInterval(30 * 24 * 3600)) == [id])
    try await store.save(model.state)
    let stored = try #require(try await store.load().chats.first?.readAt)
    #expect(abs(stored.timeIntervalSince(read)) < 1)

    // Reading on the web counts the same.
    model.state.chats[0].readAt = nil
    model.recordUnreadCompletion(threadID: id, completionID: "web")
    let command = RemoteCommand.markRead(owner: UUID().uuidString, device: UUID().uuidString, project: project.id.uuidString, chat: id, completionID: "web")
    #expect(try await model.executeRemote(command) == "submitted")
    #expect(model.chat(id)?.readAt != nil && model.chat(id)?.updated == old && model.autoArchiveCandidates().isEmpty)
}
