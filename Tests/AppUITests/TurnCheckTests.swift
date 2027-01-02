import Foundation
import Testing
import AgentContract
@testable import AppCore
@testable import AppUI

@MainActor private func turnCheckModel(_ root: URL, chats ids: [String]) throws -> WorkspaceModel {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")), summaryResources: nil)
    let project = Project(path: root.path)
    model.state.projects = [project]; model.projectID = project.id
    model.state.chats = ids.map { Chat(session: .init(connection: .appClaude, nativeID: $0), projectID: project.id, title: $0, model: "claude") }
    model.turnCheckDelay = .milliseconds(50)
    return model
}

@MainActor private func run(_ model: WorkspaceModel, _ chat: Chat, turn: String, answer: String, failed: Bool = false) async {
    await model.receive(.init(session: chat.nativeSession, payload: .started(turn: turn)))
    var item = TranscriptItem(id: "assistant:" + turn, kind: "assistant", text: answer); item.turnID = turn
    await model.receive(.init(session: chat.nativeSession, payload: .item(item)))
    await model.receive(.init(session: chat.nativeSession, payload: .completed(.init(id: turn, status: failed ? .failed : .completed, hasError: failed,
        error: failed ? "Failed" : nil,
        history: AgentHistoryTurn(id: turn, items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)))))
}

@MainActor private func eventually(_ condition: () -> Bool) async throws {
    for _ in 0..<300 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
    #expect(condition())
}

@Test @MainActor func aFinishedTurnIsCheckedOnceAndAutoArchiveReusesTheAnswer() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["asks", "done"])
    let asks = model.state.chats[0], done = model.state.chats[1]
    var calls: [String] = []
    model.turnTriageOverride = { chat in
        calls.append(chat.title)
        return chat.title == "asks" ? .init(decision: .waiting, summary: "Choose a storage.") : .init(decision: .done, summary: "The crash is fixed.")
    }
    await run(model, asks, turn: "t1", answer: "SQLite or a file?")
    await run(model, done, turn: "t2", answer: "Fixed.")
    try await eventually { model.state.chats.allSatisfy { $0.currentTurnCheck != nil } }

    // Both are unread; only the question waits, and the summary replaces the recap.
    #expect(model.attentionChats.map(\.chat.id) == [asks.id] && model.attentionChats.first?.waiting == .reply)
    #expect(model.needsYouCount == 1)
    #expect(model.attentionDetail(try #require(model.chat(asks.id))) == "Choose a storage.")
    #expect(model.chatState(try #require(model.chat(done.id)), model.chatStateContext()) == .done)

    // Auto-archive asks nothing again.
    #expect(await model.checkTurn(done.id)?.summary == "The crash is fixed.")
    #expect(calls.sorted() == ["asks", "done"])
    // An unread ordinary chat is never archived.
    #expect(!model.autoArchiveCandidates(now: Date().addingTimeInterval(7 * 24 * 3600)).contains(done.id))

    // The next turn makes the answer stale and gets its own check.
    await run(model, asks, turn: "t3", answer: "Stored in SQLite.")
    #expect(model.attentionChats.isEmpty)
    try await eventually { calls.count == 3 }
}

@Test @MainActor func aNewTurnCancelsAPendingAndARunningCheck() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["chat"])
    let chat = model.state.chats[0]
    var calls = 0, cancelled = 0
    model.turnTriageOverride = { _ in
        calls += 1
        do { try await Task.sleep(for: .seconds(30)) } catch { cancelled += 1 }
        return .init(decision: .waiting, summary: "Stale")
    }
    model.turnCheckDelay = .seconds(30)
    await run(model, chat, turn: "t1", answer: "One?")
    #expect(model.turnCheckTimers.count == 1)
    await model.receive(.init(session: chat.nativeSession, payload: .started(turn: "t2")))
    #expect(model.turnCheckTimers.isEmpty && calls == 0)

    model.turnCheckDelay = .milliseconds(10)
    await run(model, chat, turn: "t2", answer: "Two?")
    try await eventually { calls == 1 }
    await model.receive(.init(session: chat.nativeSession, payload: .started(turn: "t3")))
    try await eventually { cancelled == 1 }
    await model.lastTurnCheck?.value
    #expect(model.state.chats[0].turnCheck == nil)
}

@Test @MainActor func exactRulesAndRoutinesUseNoModel() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["failed", "queued", "routine", "alert"])
    let chats = model.state.chats, project = chats[0].projectID
    model.turnCheckDelay = .seconds(30)
    model.state.chats[0].lastTurnFailed = true
    #expect(!model.needsTurnCheck(chats[0].id))
    model.state.queuedMessages = [QueuedMessage(id: "q", threadID: chats[1].id, projectID: project, text: "Later", model: "", effort: "")]
    #expect(!model.needsTurnCheck(chats[1].id))
    var job = ManagedJob(); job.projectID = project
    model.jobLedger.jobs = [job]
    model.jobLedger.runs = [JobRun(jobID: job.id, engine: .claude, name: "Routine", started: Date(), finished: Date(), status: .completed, threadID: chats[2].id)]
    #expect(!model.needsTurnCheck(chats[2].id))
    model.scheduleTurnCheck(chats[2].id)
    #expect(model.turnCheckTimers.isEmpty)
    // The page shows the message itself, so the chat is not listed twice.
    model.attention.items = [AttentionItem(kind: .blocker, text: "Reply", jobID: nil, jobName: "Mail", runID: nil, threadID: chats[3].id, now: Date())]
    #expect(model.chatState(chats[3], model.chatStateContext()) == .waiting(.important))
    #expect(model.attentionChats.map(\.chat.id) == [chats[0].id] && model.needsYouCount == 2)

    // A failed routine run waits while it is unread; afterwards only its important message does.
    model.state.chats[2].lastTurnFailed = true; model.state.chats[2].unreadCompletionID = "turn"
    #expect(model.chatState(model.state.chats[2], model.chatStateContext()) == .waiting(.failed))
    model.state.chats[2].unreadCompletionID = nil
    #expect(model.chatState(model.state.chats[2], model.chatStateContext()) == .done)

    // After a relaunch only chats without a check are taken up again.
    model.state.chats[3].turnCheck = TurnCheck(checkedUpdatedAt: model.state.chats[3].updated, waits: false, summary: "Done.")
    model.state.chats[1].updated = Date().addingTimeInterval(-3 * 24 * 3600)
    model.resumeTurnChecks()
    #expect(Set(model.turnCheckTimers.keys) == [chats[0].id])
    model.stopTurnChecks()
}

@Test @MainActor func aResolvedQuestionStaysAwayUntilTheChatAsksSomethingNew() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["chat"])
    let chat = model.state.chats[0]
    var question = "Is the coordinator visible?", calls = 0
    model.turnTriageOverride = { _ in calls += 1; return .init(decision: .waiting, summary: "Check it.", question: .init(text: question)) }
    func ask(_ turn: String, _ text: String) async throws {
        question = text
        let expected = calls + 1
        await run(model, chat, turn: turn, answer: text)
        try await eventually { calls == expected && model.state.chats[0].currentTurnCheck != nil }
    }
    var waits: Bool { model.attentionChats.contains { $0.chat.id == chat.id && $0.waiting == .reply } }

    try await ask("t1", "Is the coordinator visible?")
    #expect(waits && model.needsYouCount == 1)
    model.clearChatWaiting(chat.id, resolved: true)
    #expect(!waits && model.needsYouCount == 0)
    // The web page and the coordinator's list of chats read the same state.
    let published = try #require(await model.remoteSnapshot(projects: [chat.projectID.uuidString]).chats.first { $0.id == chat.id })
    #expect(published.state?.section == "done")
    #expect(ChatDirectory.state(model.chatState(model.state.chats[0], model.chatStateContext()), unread: false) == "idle")

    // A relaunch reads the stored state and checks nothing again.
    try await model.store.save(model.state)
    model.state = try await model.store.load()
    model.resumeTurnChecks()
    #expect(!waits && model.turnCheckTimers.isEmpty)

    // A turn that started by itself and reports the same question, then one with another question.
    try await ask("t2", "Is the **coordinator** visible?")
    #expect(!waits)
    try await ask("t3", "Which project is next?")
    #expect(waits)

    // Once the user has written, the same question is a new one.
    model.clearChatWaiting(chat.id, resolved: true)
    model.noteUserJoined(chat.id)
    try await ask("t4", "Which project is next?")
    #expect(waits)
    // "Not relevant" covers one reply only.
    model.clearChatWaiting(chat.id)
    #expect(!waits)
    try await ask("t5", "Which project is next?")
    #expect(waits)
}

@Test @MainActor func aFinalActionBlockIsCheckedAtOnceWithoutAModel() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["chat"])
    let chat = model.state.chats[0]
    var calls = 0
    model.turnTriageOverride = { _ in calls += 1; return .init(decision: .done, summary: "Done.") }
    model.turnCheckDelay = .seconds(30)
    let answer = "Built.\n\n> [!ACTION]\n> Publish it?\n>\n> 1. **Publish** *(recommended)* — users get it today\n> 2. **Wait**"
    await run(model, chat, turn: "t1", answer: answer)
    let check = try #require(model.chat(chat.id)?.currentTurnCheck)
    #expect(check.waits && check.source == .action && check.question == .init(text: "Publish it?", options: ["Publish", "Wait"]))
    #expect(model.attentionChats.first?.waiting == .reply && model.turnCheckTimers.isEmpty)
    #expect(try JSONDecoder().decode(TurnCheck.self, from: JSONEncoder().encode(check)) == check)

    // A resolved question stays away when the next turn repeats it.
    model.clearChatWaiting(chat.id, resolved: true)
    await run(model, chat, turn: "t2", answer: answer)
    #expect(model.chat(chat.id)?.currentTurnCheck?.waits == false && model.attentionChats.isEmpty && calls == 0)

    // A turn without an answer of its own does not reuse the earlier block, and a failed turn is no question.
    model.noteUserJoined(chat.id)
    await run(model, chat, turn: "t3", answer: "")
    #expect(model.chat(chat.id)?.currentTurnCheck == nil && model.turnCheckTimers.count == 1)
    await run(model, chat, turn: "t4", answer: answer, failed: true)
    #expect(model.attentionChats.first?.waiting == .failed && model.chat(chat.id)?.currentTurnCheck == nil)
    model.stopTurnChecks()
}

@Test @MainActor func aSettledFailureIsNotCheckedForAQuestion() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["chat"])
    let chat = model.state.chats[0]
    var calls = 0
    model.turnTriageOverride = { _ in calls += 1; return .init(decision: .waiting, summary: "Try again?") }
    model.turnCheckDelay = .seconds(30)
    await run(model, chat, turn: "t1", answer: "Shall I try again?", failed: true)
    #expect(model.attentionChats.first?.waiting == .failed)
    model.clearChatWaiting(chat.id, resolved: true)
    #expect(model.attentionChats.isEmpty && !model.needsTurnCheck(chat.id))
    model.stopTurnChecks()
    model.resumeTurnChecks()
    #expect(model.turnCheckTimers.isEmpty)
    #expect(await model.checkTurn(chat.id)?.waits == false && calls == 0)
    // The next failure is a new event.
    await run(model, chat, turn: "t2", answer: "Shall I try again?", failed: true)
    #expect(model.attentionChats.first?.waiting == .failed)
    model.stopTurnChecks()
}

@Test @MainActor func theCoordinatorAndAChatInReviewAreNotChecked() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["coordinator", "reviewed"])
    model.state.chats[0].coordinator = true
    let coordinator = model.state.chats[0], reviewed = model.state.chats[1]
    let review = try testCrossReview(chatID: reviewed.id, root: root)
    defer { review.stop() }
    var calls: [String] = []
    model.turnTriageOverride = { chat in
        calls.append(chat.title)
        // A review starts during the first check.
        if calls.count == 1 { model.crossReviews[reviewed.id] = review }
        return .init(decision: .waiting, summary: "Which one?")
    }
    model.turnCheckDelay = .seconds(30)
    await run(model, coordinator, turn: "t1", answer: "Which one?")
    #expect(model.turnCheckTimers.isEmpty && !model.needsTurnCheck(coordinator.id))
    model.resumeTurnChecks()
    #expect(Set(model.turnCheckTimers.keys) == [reviewed.id])
    model.stopTurnChecks()
    #expect(await model.checkTurn(coordinator.id) == nil)

    #expect(model.needsTurnCheck(reviewed.id))
    model.crossReviews[reviewed.id] = review
    #expect(!model.needsTurnCheck(reviewed.id))
    #expect(await model.checkTurn(reviewed.id) == nil && calls.isEmpty)
    // The answer of a check that a review overtook is dropped.
    model.crossReviews[reviewed.id] = nil
    #expect(await model.checkTurn(reviewed.id) == nil && calls == ["reviewed"])
    #expect(model.state.chats.allSatisfy { $0.turnCheck == nil })
    model.crossReviews[reviewed.id] = nil
    #expect(await model.checkTurn(reviewed.id)?.waits == true)
}

@Test func turnCheckExcerptNamesTheCoordinator() throws {
    let turn = AgentHistoryTurn(id: "1", items: [
        TranscriptItem(id: "u", kind: "user", text: CoordinatorMessageNote.applying(CoordinatorMessageNote.text, to: String(repeating: "x", count: 3_000))),
        TranscriptItem(id: "a", kind: "assistant", text: "Done.")
    ], startedAt: nil, completedAt: nil, duration: nil, isComplete: true)
    let excerpt = TurnTriage.excerpt(title: "Chat", turns: [turn])
    #expect(excerpt.messages.map(\.origin) == [.coordinator, nil])
    #expect(!excerpt.messages[0].text.contains("[Switchboard:"))
    #expect(try TurnTriage.encode(excerpt).contains(#""origin":"coordinator""#))
    #expect(TurnTriage.instructions(language: .english).contains("coordinator"))
    #expect(ChatTitle.fallback(from: CoordinatorMessageNote.applying(CoordinatorMessageNote.text, to: "Fix the build")) == "Fix the build")
}

@Test @MainActor func retryKeepsTheCoordinatorAsAuthor() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["a"]), id = model.state.chats[0].id
    model.beginTurnStallWatch(chatID: id, turnID: "1")
    defer { model.stopAllTurnStallWatches() }
    var item = TranscriptItem(id: "u", kind: "user", text: "Fix it", origin: .coordinator); item.turnID = "1"
    model.observeTurnActivityItem(item, chatID: id)
    #expect(model.turnStallClock.prompts[id]?.origin == .coordinator)
}

@Test @MainActor func remoteSnapshotPublishesTurnQuestionAndDismissChatWaitingClearsReply() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = try turnCheckModel(root, chats: ["asks", "done"])
    let project = model.state.projects[0]
    let asks = model.state.chats[0], done = model.state.chats[1]
    let question = AgentTurnQuestion(text: "Добавить 4 пункта в бэклог?", context: "A, B, C и D готовы к записи.", options: ["Добавить все", "Пропустить"])
    model.state.chats[0].turnCheck = TurnCheck(checkedUpdatedAt: asks.updated, waits: true, summary: "Добавить 4 пункта?", question: question)
    model.state.chats[1].turnCheck = TurnCheck(checkedUpdatedAt: done.updated, waits: false, summary: "Готово.")

    let snapshot = await model.remoteSnapshot(projects: [project.id.uuidString])
    let remoteAsks = try #require(snapshot.chats.first { $0.id == asks.id })
    #expect(remoteAsks.state?.section == "waiting" && remoteAsks.state?.reason == "reply")
    #expect(remoteAsks.state?.question == RemoteChatQuestion(
        text: "Добавить 4 пункта в бэклог?",
        context: "A, B, C и D готовы к записи.",
        options: ["Добавить все", "Пропустить"],
        checkedAt: WorkspaceModel.remoteTimestampFormatter.string(from: asks.updated)
    ))

    // Dismissing a done chat is rejected.
    let badDismiss = try RemoteCommand.dismissChatWaiting(owner: "o", device: UUID().uuidString, project: project.id.uuidString, chat: done.id)
    await #expect(throws: RemoteFailure.self) { _ = try await model.executeRemote(badDismiss) }

    // Dismissing a waiting(.reply) chat marks the question resolved and moves state to done.
    let dismiss = try RemoteCommand.dismissChatWaiting(owner: "o", device: UUID().uuidString, project: project.id.uuidString, chat: asks.id, resolved: true)
    #expect(try await model.executeRemote(dismiss) == "submitted")
    let updated = try #require(model.chat(asks.id))
    #expect(updated.currentTurnCheck?.waits == false)
    #expect(updated.resolvedQuestion == "Добавить 4 пункта в бэклог?")
    #expect(model.chatState(updated, model.chatStateContext()) == .done)
}

/// The app's own agents with test integrations, connected.
@MainActor func quotaFallbackModel(_ root: URL, agents: [PlanModelTestAgent]) async throws -> WorkspaceModel {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let registrations = agents.map { agent in
        var profile = AgentIntegrationFactory.profiles.first { $0.connection == agent.connection }!
        profile.installation = nil
        return AgentRegistration(profile: profile, integration: agent, home: root, generationHome: root, generationExecutable: nil)
    }
    let model = WorkspaceModel(agents: registrations, store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
                               capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")), summaryResources: nil,
                               summaryHome: root.appendingPathComponent("summary"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
    let project = Project(path: root.path)
    model.state.projects = [project]; model.projectID = project.id
    for agent in agents { await model.connect(agent.connection) }
    return model
}

@Test @MainActor func aTurnCheckMovesToClaudeWhenCodexHasNoQuota() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("turn-check-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let codexID = AgentConnectionID.originalCodex, antigravityID = AgentIntegrationFactory.antigravityProfile.connection
    let codex = PlanModelTestAgent(connection: codexID, models: [.init(id: "gpt-6.2-sol", displayName: "Sol", efforts: ["low"]),
                                                                 .init(id: "gpt-6-luna", displayName: "Luna", efforts: ["low"])])
    let claude = PlanModelTestAgent(connection: .appClaude, models: [])
    let antigravity = PlanModelTestAgent(connection: antigravityID, models: [.init(id: "gemini-4-neon", displayName: "Neon", efforts: ["high"])])
    let model = try await quotaFallbackModel(root, agents: [codex, claude, antigravity])
    model.state.archiveSummaryModel = .init(connection: codexID, model: "gpt-6.2-sol")
    await antigravity.setHistory([.init(id: "t", items: [.init(id: "u", kind: "user", text: "Add it"), .init(id: "a", kind: "assistant", text: "Added.")],
                                        startedAt: nil, completedAt: nil, duration: nil, isComplete: true)])
    await claude.setGenerateReply(.success(.turnTriage(waits: false, summary: "By Claude", question: nil, usage: nil)))
    let projectID = try #require(model.projectID)
    func check(_ id: String) async -> String? {
        model.state.chats.append(Chat(session: .init(connection: antigravityID, nativeID: id), projectID: projectID, title: id, model: "gemini-4-neon"))
        return await model.checkTurn(model.state.chats.last!.id)?.summary
    }

    // 0% of Codex: even the user's Codex choice goes last, and Claude answers first.
    model.coordinatorAutomation.quotaOverride = { connection, _ in connection == codexID ? .low(until: nil) : .allowed }
    #expect(await check("low") == "By Claude")
    #expect(await codex.generations.isEmpty)
    #expect(await claude.generations.map(\.model.model) == ["haiku"])
    let chat = try #require(model.state.chats.last)
    let targets = model.turnTriageTargets(for: chat, quota: await model.coordinatorQuotaSnapshot(model.turnTriageTargets(for: chat)))
    #expect(targets.map(\.model) == ["haiku", "gpt-6.2-sol", "gpt-6-luna"] && !targets.contains { $0.connection == antigravityID })

    // The app did not know about the limit: the typed refusal of Codex moves the check to Claude. The other Codex model is refused too.
    model.coordinatorAutomation.quotaOverride = { _, _ in .allowed }
    await codex.setGenerateReply(.failed(.init(delivery: .confirmed, stopReason: .usageLimit, usageLimit: .init(resetsAt: nil))))
    #expect(await check("refused") == "By Claude")
    #expect(await codex.generations.map(\.model.model) == ["gpt-6.2-sol", "gpt-6-luna"])
    #expect(await claude.generations.count == 2)

    // Any other confirmed failure, and an uncertain one, end the check: the offline heuristic answers.
    for failure in [AgentFailure(delivery: .confirmed, diagnostic: "usageLimitExceeded"), AgentFailure(delivery: .uncertain, stopReason: .usageLimit)] {
        await codex.setGenerateReply(.failed(failure))
        #expect(await check("other-\(failure.delivery)") == "Added.")
        #expect(await claude.generations.count == 2)
    }
    await model.shutdown()
}

@Test @MainActor func coordinatorGenerationMovesOnOnlyAfterATypedLimit() async throws {
    let model = WorkspaceModel(summaryResources: nil)
    let targets = [WorkspaceModel.TurnTriageTarget(connection: .originalCodex, model: "gpt-6-luna", route: .direct),
                   .init(connection: .appClaude, model: "haiku", route: .direct)]
    func answer(_ failure: AgentFailure) async throws -> String {
        try await model.runCoordinatorGeneration(targets) { target in
            if target.connection == .originalCodex { throw AgentOperationFailure(rejection: nil, failure: failure) }
            return target.model
        }
    }
    #expect(try await answer(.init(delivery: .confirmed, stopReason: .usageLimit)) == "haiku")
    await #expect(throws: AgentOperationFailure.self) { try await answer(.init(delivery: .confirmed, diagnostic: "usageLimitExceeded")) }
    await #expect(throws: AgentOperationFailure.self) { try await answer(.init(delivery: .uncertain, stopReason: .usageLimit)) }
}
