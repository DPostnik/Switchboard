import Foundation
import Testing
import TestSupport
import AppCore
@testable import AppUI

// Web client chats (docs/web-client-plan.md): commands, retention, upload order and the Mac's snapshot.

@Test func webCommandsValidateAndOnlyWebPrefixesCreateWebChats() throws {
    let owner = UUID().uuidString, device = UUID().uuidString, project = UUID().uuidString
    let create = RemoteCommand.newWebChat(owner: owner, device: device, project: project, text: "Привет / Hello",
                                          options: RemoteChatOptions(model: "model"))
    try create.validate()
    #expect(create.chat == "web:" + create.id && create.createsChat && create.createsWebChat)
    let search = RemoteCommand.search(owner: owner, device: device, project: project, query: "анкета Andersen")
    try search.validate()
    #expect(search.createsChat && search.createsWebChat)
    let restore = RemoteCommand.restore(owner: owner, device: device, project: project, chat: "old-chat")
    try restore.validate()
    #expect(!restore.createsChat)
    // Phone chats keep their prefix and are not web chats.
    let phone = RemoteCommand.newChat(owner: owner, device: device, project: project, text: "Hi", options: RemoteChatOptions(model: "model"))
    #expect(phone.createsChat && !phone.createsWebChat)

    var bad = restore; bad.text = "text"
    #expect(throws: RemoteFailure.self) { try bad.validate() }
    bad = search; bad.text = "   "
    #expect(throws: RemoteFailure.self) { try bad.validate() }
    bad = search; bad.text = String(repeating: "a", count: WebChats.searchLimit + 1)
    #expect(throws: RemoteFailure.self) { try bad.validate() }
    bad = search; bad.chat = "mobile:" + search.id
    #expect(throws: RemoteFailure.self) { try bad.validate() }
    bad = search; bad.settings = RemoteSettingsChange(options: RemoteChatOptions(model: "model"))
    #expect(throws: RemoteFailure.self) { try bad.validate() }
    bad = restore; bad.turn = "turn"
    #expect(throws: RemoteFailure.self) { try bad.validate() }
}

@Test func webChatsStayVisibleForFifteenDaysAfterTheLastActivity() {
    let now = Date()
    let day: TimeInterval = 24 * 60 * 60
    #expect(WebChats.isVisible(updated: now, webSince: now, archived: false, now: now))
    #expect(!WebChats.isVisible(updated: now, webSince: nil, archived: false, now: now))
    #expect(!WebChats.isVisible(updated: now, webSince: now, archived: true, now: now))
    #expect(WebChats.isVisible(updated: now.addingTimeInterval(-14 * day), webSince: now.addingTimeInterval(-20 * day), archived: false, now: now))
    #expect(!WebChats.isVisible(updated: now.addingTimeInterval(-16 * day), webSince: now.addingTimeInterval(-20 * day), archived: false, now: now))
    // Restoring an old chat sets `webSince` now, which counts as activity.
    #expect(WebChats.isVisible(updated: now.addingTimeInterval(-90 * day), webSince: now, archived: false, now: now))
    #expect(WebChats.lastActive(updated: now, webSince: now.addingTimeInterval(-day)) == now)
}

@Test func webMessageOrderKeepsPublishedNumbersAndStaysIncreasing() {
    #expect(WebChats.sequence(["a", "b", "c"], previous: [:]) == [0, 1, 2])
    // An appended message takes the next number; the others keep theirs.
    #expect(WebChats.sequence(["a", "b", "c", "d"], previous: ["a": 0, "b": 1, "c": 2]) == [0, 1, 2, 3])
    // Older messages leaving the window do not renumber the rest.
    #expect(WebChats.sequence(["c", "d", "e"], previous: ["b": 1, "c": 2, "d": 3]) == [2, 3, 4])
    // A message inserted in the middle renumbers only what must move.
    #expect(WebChats.sequence(["a", "x", "b", "c"], previous: ["a": 0, "b": 1, "c": 5]) == [0, 1, 2, 5])
}

@Test func webMessagesKeepFullTextUpToTheLimitAndUploadInBoundedChunks() {
    let long = String(repeating: "слово ", count: 15_000)
    let message = RemoteWebMessage(id: "m", seq: 0, role: "assistant", fullText: long)
    #expect(message.text == long && message.truncated == nil)
    let huge = RemoteWebMessage(id: "h", seq: 1, role: "assistant", fullText: String(repeating: "a ", count: 60_000))
    #expect(huge.truncated == true && huge.text.count <= RemoteWebMessage.textLimit)

    let small = (0..<10).map { RemoteWebMessage(id: "s\($0)", seq: $0, role: "user", fullText: String(repeating: "x", count: 300_000)) }
    let chunks = WebChats.chunks(small)
    #expect(chunks.flatMap { $0 }.map(\.id) == small.map(\.id))
    #expect(chunks.allSatisfy { chunk in chunk.count == 1 || chunk.reduce(0) { $0 + $1.text.utf8.count } <= WebChats.chunkBytes })
    #expect(WebChats.chunks([]).isEmpty)
}

@Test func olderSnapshotsAndChatsDecodeWithoutWebFields() throws {
    let chat = RemoteChat(id: "c", project: UUID().uuidString, title: "T", running: false, messages: [], approvals: [])
    let encoded = String(decoding: try JSONEncoder().encode(chat), as: UTF8.self)
    #expect(!encoded.contains("\"web\"") && !encoded.contains("webMessages") && !encoded.contains("chatSearch"))
    let decoded = try JSONDecoder().decode(RemoteChat.self, from: Data(#"{"id":"c","project":"p","title":"T","running":false,"messages":[],"approvals":[]}"#.utf8))
    #expect(decoded.web == nil)
    let saved = try JSONEncoder().encode(Chat(id: "legacy", projectID: UUID(), title: "Old", model: "m"))
    #expect(try JSONDecoder().decode(Chat.self, from: saved).webSince == nil)
}

@Test @MainActor func snapshotListsWebChatsBesideThePhoneChatsWithFewMessages() async throws {
    let model = WorkspaceModel()
    let project = Project(path: "/tmp/web-project")
    model.state.projects = [project]
    var chats = (0..<22).map { index -> Chat in
        var chat = Chat(id: "phone\(index)", projectID: project.id, title: "Chat \(index)", model: "")
        chat.updated = Date().addingTimeInterval(-Double(index))
        return chat
    }
    var web = Chat(id: "web:one", projectID: project.id, title: "Web", model: "")
    web.updated = Date().addingTimeInterval(-3600); web.webSince = web.updated
    var expired = Chat(id: "web:old", projectID: project.id, title: "Old web", model: "")
    expired.updated = Date().addingTimeInterval(-16 * 24 * 3600); expired.webSince = expired.updated
    chats += [web, expired]
    model.state.chats = chats
    model.chatID = "web:one"
    model.items = (0..<8).map { TranscriptItem(id: "m\($0)", kind: $0 % 2 == 0 ? "user" : "assistant", text: String(repeating: "Ответ ", count: 1_000)) }
    let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
    // All 24 non-archived chats fit within RemoteSnapshot.chatLimit (60), including macOS chats beyond the top 20.
    #expect(snapshot.chats.count == 24)
    let listed = try #require(snapshot.chats.first { $0.id == "web:one" })
    #expect(listed.web == true && listed.messages.count == WebChats.snapshotMessages)
    #expect(listed.messages.allSatisfy { $0.truncated == true })
    let oldListed = try #require(snapshot.chats.first { $0.id == "web:old" })
    #expect(oldListed.web == nil)
    #expect(snapshot.chats.filter { $0.web == true }.map(\.id) == ["web:one"])
    // The web reads the full text.
    let full = try #require(await model.webMessages("web:one", limit: WebChats.messageLimit))
    #expect(full.count == 8 && full[0].text.count == 6_000)
    // A phone chat keeps a shorter window of full messages.
    #expect(try #require(await model.webMessages("web:one", limit: 3)).map(\.id) == ["m5", "m6", "m7"])
}

@Test func phoneTranscriptShowsFullTextAndKeepsLiveSnapshotMessages() {
    let long = String(repeating: "слово ", count: 1_000)
    var chat = RemoteChat(id: "c", project: "p", title: "Chat", running: true, messages: [
        RemoteMessage(id: "a1", role: "assistant", fullText: long),
        RemoteMessage(id: "a2", role: "assistant", text: "streamed further"),
        RemoteMessage(id: "u3", role: "user", text: "not in the table yet"),
    ], approvals: [])
    #expect(chat.messages[0].truncated == true)
    // Without rows (an older Mac, a refused upload) the snapshot's clipped messages stay.
    #expect(chat.transcript(full: nil) == chat.messages && chat.transcript(full: []) == chat.messages)

    var cut = RemoteWebMessage(id: "u0", seq: 0, role: "user", fullText: "earlier")
    cut.truncated = true
    let rows = [RemoteWebMessage(id: "a2", seq: 5, role: "assistant", fullText: "streamed"),
                RemoteWebMessage(id: "a1", seq: 2, role: "assistant", fullText: long), cut]
    let merged = chat.transcript(full: rows)
    #expect(merged.map(\.id) == ["u0", "a1", "a2", "u3"])
    #expect(merged[0].truncated == true)
    #expect(merged[1].text == long && merged[1].truncated == nil)
    // Streaming runs ahead of the table: the complete, longer snapshot text wins.
    #expect(merged[2].text == "streamed further")
    // A clipped snapshot copy never replaces the table's text, even when the table lags.
    chat.messages[1] = RemoteMessage(id: "a2", role: "assistant", fullText: long)
    #expect(chat.transcript(full: rows)[2].text == "streamed")
}

@Test func phoneReadsFullMessagesAndThenOnlyChangedRows() async throws {
    let recorder = PushRecorder(); let host = UUID().uuidString.lowercased() + ".invalid"
    let api = try pushAPI(recorder, host: host)
    defer { PushURLProtocol.registry.set(host, nil) }
    let device = UUID().uuidString
    recorder.lock.withLock { recorder.response = Data(#"[{"device":"d","chat":"web:1","owner":"o","id":"m1","seq":0,"role":"assistant","text":"Полный текст","truncated":null,"updated":"2026-12-01T08:00:00.5+00:00"}]"#.utf8) }
    let rows = try await api.webMessages(device: device, chat: "web:1")
    #expect(rows.map(\.text) == ["Полный текст"] && rows[0].updated == "2026-12-01T08:00:00.5+00:00")
    _ = try await api.webMessages(device: device, chat: "web:1", after: rows[0].updated)
    recorder.lock.withLock { recorder.response = Data(#"[{"id":"m1"},{"id":"m2"}]"#.utf8) }
    #expect(try await api.webMessageIDs(device: device, chat: "web:1") == ["m1", "m2"])
    let base = "https://\(host)/rest/v1/remote_web_messages?select="
    let filter = "&device=eq.\(device.lowercased())&chat=eq.web%3A1"
    #expect(recorder.lock.withLock { recorder.requests.map(\.url) } == [
        base + "*" + filter + "&order=seq.asc&limit=500",
        base + "*" + filter + "&order=seq.asc&limit=500&updated=gt.2026-12-01T08%3A00%3A00.5%2B00%3A00",
        base + "id" + filter + "&order=seq.asc&limit=500"])
    await #expect(throws: RemoteFailure.self) { _ = try await api.webMessages(device: "not-a-device", chat: "c") }
}

@Test func aRefusedFullTextUploadIsNotAConnectionFailure() {
    // The cloud rejected the rows: the chat keeps its clipped text and the snapshot is still published.
    #expect([400, 409, 413, 422].allSatisfy { RemoteFailure.request($0).refusedRows })
    // Sign-in, rate and server failures go to the usual recovery.
    #expect(![401, 403, 408, 429, 500, 503, 0].contains { RemoteFailure.request($0).refusedRows })
    #expect(!RemoteFailure.signedOut.refusedRows && !RemoteFailure.uncertain.refusedRows)
}

@Test @MainActor func restoreBringsAChatOfItsProjectBackToTheWeb() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("metadata.sqlite")), summaryResources: nil)
    let project = Project(path: "/fixture"), other = Project(path: "/other")
    var old = Chat(id: "old", projectID: project.id, title: "Old", model: "m")
    old.updated = Date().addingTimeInterval(-60 * 24 * 3600)
    var search = Chat(id: "web:search", projectID: project.id, title: "Search", model: "m"); search.chatSearch = true
    model.state.projects = [project, other]
    model.state.chats = [old, search]
    let owner = UUID().uuidString, device = UUID().uuidString
    #expect(!model.state.chats[0].isWebVisible)
    #expect(try await model.executeRemote(.restore(owner: owner, device: device, project: project.id.uuidString, chat: "old")) == "submitted")
    #expect(model.state.chats[0].isWebVisible)
    #expect(!model.autoArchiveCandidates().contains("old"))
    #expect(try await model.store.load().chats.first { $0.id == "old" }?.webSince != nil)
    // A link in another shared project's chat can lead here.
    model.state.chats[0].webSince = nil
    #expect(try await model.executeRemote(.restore(owner: owner, device: device, project: other.id.uuidString, chat: "old")) == "submitted")
    #expect(model.state.chats[0].isWebVisible)
    // A project that is not shared, on either side, an unknown chat and a search chat are refused.
    model.state.projects[1].removed = true
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.restore(owner: owner, device: device, project: other.id.uuidString, chat: "old")) }
    model.state.chats[0].projectID = other.id
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.restore(owner: owner, device: device, project: project.id.uuidString, chat: "old")) }
    model.state.chats[0].projectID = project.id
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.restore(owner: owner, device: device, project: project.id.uuidString, chat: "missing")) }
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.restore(owner: owner, device: device, project: project.id.uuidString, chat: "web:search")) }
    // Without a ready search agent the Mac refuses an archive search.
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(.search(owner: owner, device: device, project: project.id.uuidString, query: "анкета")) }
}

@Test @MainActor func remoteSnapshotPublishesSharedProjectAttentionAndResolveAttentionClearsAndAutoArchives() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("metadata.sqlite")),
                          summaryResources: nil,
                          jobStore: JobStore(file: root.appendingPathComponent("scheduled-jobs.json")))
    let shared = Project(path: "/shared"), hidden = Project(path: "/hidden")
    var staleChat = Chat(id: "job-chat", projectID: shared.id, title: "Job run", model: "m")
    staleChat.updated = Date().addingTimeInterval(-3 * 24 * 3600)
    var claudeRecord = Chat(id: "claude-record", projectID: shared.id, title: "Claude run", model: "m")
    claudeRecord.scheduledRecord = UUID()
    claudeRecord.updated = Date().addingTimeInterval(-3 * 24 * 3600)
    var sharedJob = ManagedJob(); sharedJob.name = "Daily sync"; sharedJob.projectID = shared.id
    var hiddenJob = ManagedJob(); hiddenJob.name = "Private sync"; hiddenJob.projectID = hidden.id
    model.state.projects = [shared, hidden]
    model.state.chats = [staleChat, claudeRecord]
    model.jobLedger.jobs = [sharedJob, hiddenJob]
    try await model.store.save(model.state)

    let now = Date()
    let sharedJobID = sharedJob.id, sharedJobName = sharedJob.name
    let hiddenJobID = hiddenJob.id, hiddenJobName = hiddenJob.name
    let staleChatID = staleChat.id, claudeRecordID = claudeRecord.id
    let (ledger, _) = try await model.attentionStore.update { ledger in
        ledger.record(AttentionSource(jobID: sharedJobID, jobName: sharedJobName, runID: UUID(), threadID: staleChatID),
                      status: .completed, output: "BLOCKER: Confirm deployment target", now: now)
        ledger.record(AttentionSource(jobID: sharedJobID, jobName: sharedJobName, runID: UUID(), threadID: claudeRecordID),
                      status: .failed, output: "Exit code 1", now: now.addingTimeInterval(-60))
        _ = ledger.reconcileQuotaWaits([(AttentionSource(jobID: sharedJobID, jobName: sharedJobName, runID: UUID(), threadID: nil), "Next check: 10:00")],
                                       now: now.addingTimeInterval(-120))
        ledger.record(AttentionSource(jobID: hiddenJobID, jobName: hiddenJobName, runID: UUID(), threadID: nil),
                      status: .completed, output: "BLOCKER: Secret project issue", now: now)
    }
    model.attention = ledger

    let snapshot = await model.remoteSnapshot(projects: [shared.id.uuidString])
    #expect(snapshot.projects.count == 1)
    let published = try #require(snapshot.projects.first?.attention)
    #expect(published.count == 3)
    #expect(!published.contains { $0.text.contains("Secret project") })
    let blocker = try #require(published.first { $0.kind == AttentionItem.Kind.blocker.rawValue })
    #expect(blocker.threadID == staleChatID)
    #expect(blocker.canRestoreChat == true)
    let runProblem = try #require(published.first { $0.kind == AttentionItem.Kind.runProblem.rawValue })
    #expect(runProblem.canRestoreChat == nil)
    let quotaWait = try #require(published.first { $0.kind == AttentionItem.Kind.quotaWait.rawValue })
    #expect(quotaWait.threadID == nil && quotaWait.canRestoreChat == nil)

    // While the blocker is open, auto-archive skips the stale chat.
    #expect(!model.autoArchiveCandidates().contains(staleChatID))

    let owner = UUID().uuidString, device = UUID().uuidString
    // Wrong project, bad chat prefix, or unknown ID fail closed.
    await #expect(throws: RemoteFailure.self) {
        try await model.executeRemote(.resolveAttention(owner: owner, device: device, project: hidden.id.uuidString, attentionID: blocker.id))
    }
    var badChat = RemoteCommand.resolveAttention(owner: owner, device: device, project: shared.id.uuidString, attentionID: blocker.id)
    badChat.chat = staleChatID
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(badChat) }
    await #expect(throws: RemoteFailure.self) {
        try await model.executeRemote(.resolveAttention(owner: owner, device: device, project: shared.id.uuidString, attentionID: UUID().uuidString))
    }

    // Resolving works without a live agent connection, persists, updates the snapshot and catches up auto-archiving.
    model.connected = false
    let resolve = RemoteCommand.resolveAttention(owner: owner, device: device, project: shared.id.uuidString, attentionID: blocker.id)
    #expect(RemoteCommand.isQueueControlText(resolve.text))
    #expect(try await model.executeRemote(resolve) == "submitted")
    let stillOpenInMemory = model.attention.open.contains { $0.id.uuidString.lowercased() == blocker.id }
    #expect(!stillOpenInMemory)
    let persisted = try await model.attentionStore.load()
    let stillOpenOnDisk = persisted.open.contains { $0.id.uuidString.lowercased() == blocker.id }
    #expect(!stillOpenOnDisk)
    let after = await model.remoteSnapshot(projects: [shared.id.uuidString])
    #expect(after.projects.first?.attention?.count == 2)
    // While runProblem is open, auto-archive skips the stale scheduled record; resolving it triggers immediate catch-up archiving.
    #expect(!model.autoArchiveCandidates().contains(claudeRecordID))
    #expect(!model.isArchived(claudeRecordID))
    let resolveProblem = RemoteCommand.resolveAttention(owner: owner, device: device, project: shared.id.uuidString, attentionID: runProblem.id)
    #expect(try await model.executeRemote(resolveProblem) == "submitted")
    #expect(model.isArchived(claudeRecordID))
    // Re-resolving an already resolved item fails closed.
    await #expect(throws: RemoteFailure.self) { try await model.executeRemote(resolve) }
}

@Test func remoteMessageAndChatTimestampsRoundTripAndMergeWithWebTranscript() throws {
    let at = "2026-12-29T14:35:00.000Z"
    let userAt = "2026-12-29T14:34:00.000Z"
    let stalledAt = "2026-12-29T14:38:00.000Z"
    var chat = RemoteChat(id: "c", project: "p", title: "Chat", running: true, messages: [
        RemoteMessage(id: "u1", role: "user", text: "Hi", at: userAt),
        RemoteMessage(id: "a1", role: "assistant", text: "Short", at: at, duration: 60),
    ], approvals: [], turn: "t1")
    chat.runningSince = userAt
    chat.lastActivityAt = at
    chat.stalledSince = stalledAt

    let data = try JSONEncoder().encode(chat)
    let decoded = try JSONDecoder().decode(RemoteChat.self, from: data)
    #expect(decoded.lastActivityAt == at)
    #expect(decoded.stalledSince == stalledAt)
    #expect(decoded.messages[0].at == userAt && decoded.messages[0].duration == nil)
    #expect(decoded.messages[1].at == at && decoded.messages[1].duration == 60)

    let merged = decoded.transcript(full: [
        RemoteWebMessage(id: "u1", seq: 0, role: "user", fullText: "Hi"),
        RemoteWebMessage(id: "a1", seq: 1, role: "assistant", fullText: "Full reply text from web table"),
    ])
    #expect(merged[0].at == userAt && merged[0].duration == nil)
    #expect(merged[1].text == "Full reply text from web table")
    #expect(merged[1].at == at && merged[1].duration == 60)

    let timing = ResponseTiming(startedAt: Date(timeIntervalSince1970: 100), completedAt: Date(timeIntervalSince1970: 142))
    #expect(timing.resolvedDurationSeconds == 42)
}
