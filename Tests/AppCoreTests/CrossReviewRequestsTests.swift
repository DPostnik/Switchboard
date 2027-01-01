import Foundation
import Testing
import AgentContract
@testable import AppCore

@Test func crossReviewRequestCommandTextBuildsAndValidatesSafely() throws {
    let basic = try #require(CrossReviewRequest.commandText(task: "Add cache layer", rounds: 2))
    #expect(basic == "/cross-review --rounds=2 -- Add cache layer")
    let parsedBasic = try #require(PlanReview.Invocation(basic))
    #expect(parsedBasic.invalidOption == nil)
    #expect(parsedBasic.rounds == 2)
    #expect(parsedBasic.task == "Add cache layer")

    let single = try #require(CrossReviewRequest.commandText(task: "ok", rounds: 1))
    #expect(single == "/cross-review --rounds=1 -- ok")
    let parsedSingle = try #require(PlanReview.Invocation(single))
    #expect(parsedSingle.invalidOption == nil)
    #expect(parsedSingle.rounds == 1)

    // Tasks starting with `--` must not be parsed as flags.
    let dashTask = try #require(CrossReviewRequest.commandText(
        task: "--rounds=3 --reviewer=bad real task",
        rounds: 3,
        reviewer: "opus",
        reviewerEffort: "x-high",
        author: "neon",
        authorEffort: "high"
    ))
    let parsedDash = try #require(PlanReview.Invocation(dashTask))
    #expect(parsedDash.invalidOption == nil)
    #expect(parsedDash.rounds == 3)
    #expect(parsedDash.reviewer == PlanReview.ModelSpec(model: "opus", effort: "xhigh"))
    #expect(parsedDash.author == PlanReview.ModelSpec(model: "neon", effort: "high"))
    #expect(parsedDash.task == "--rounds=3 --reviewer=bad real task")

    // Resume omits --rounds and task.
    let resumed = try #require(CrossReviewRequest.commandText(task: "ignored", rounds: 3, reviewer: "astra", resume: true))
    #expect(resumed == "/cross-review --resume --reviewer=astra")
    let parsedResume = try #require(PlanReview.Invocation(resumed))
    #expect(parsedResume.resume == true)
    #expect(parsedResume.reviewer == PlanReview.ModelSpec(model: "astra", effort: nil))

    // Empty task is allowed (uses current chat task).
    let emptyTask = try #require(CrossReviewRequest.commandText(task: "   ", rounds: 2))
    #expect(emptyTask == "/cross-review --rounds=2")

    // Rejects flag injection, invalid rounds, invalid effort, control characters, and oversized task.
    #expect(CrossReviewRequest.commandText(task: "ok", rounds: 0) == nil)
    #expect(CrossReviewRequest.commandText(task: "ok", rounds: 4) == nil)
    #expect(CrossReviewRequest.commandText(task: "ok", rounds: 2, reviewer: "opus --author=sol") == nil)
    #expect(CrossReviewRequest.commandText(task: "ok", rounds: 2, reviewerEffort: "ultra") == nil)
    #expect(CrossReviewRequest.commandText(task: "bad\u{0007}bell", rounds: 2) == nil)
    #expect(CrossReviewRequest.commandText(task: String(repeating: "a", count: CrossReviewRequest.maximumTaskBytes + 1), rounds: 2) == nil)
}

@Test func crossReviewRequestInboxLoadsOnlyValidInteractiveChatsAndCleansInvalid() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let conn = AgentConnectionID(agent: .claudeCode, id: UUID())
    let project = Project(path: "/tmp/demo")
    var interactive = Chat(session: .init(connection: conn, nativeID: "n1"), projectID: project.id, title: "Active", model: "m")
    interactive.id = "chat-active"
    var archived = Chat(session: .init(connection: conn, nativeID: "n2"), projectID: project.id, title: "Archived", model: "m")
    archived.id = "chat-archived"
    archived.archived = true
    var searchChat = Chat(session: .init(connection: conn, nativeID: "n3"), projectID: project.id, title: "Search", model: "m")
    searchChat.id = "chat-search"
    searchChat.chatSearch = true
    var state = SavedState()
    state.projects = [project]
    state.chats = [interactive, archived, searchChat]

    let valid = CrossReviewRequest(id: "req-1", sourceChatID: "chat-active", task: "Review plan", rounds: 3, reviewer: "opus", reviewerEffort: "xhigh")
    let forArchived = CrossReviewRequest(id: "req-arch", sourceChatID: "chat-archived", task: "Ignored", rounds: 2)
    let forSearch = CrossReviewRequest(id: "req-search", sourceChatID: "chat-search", task: "Ignored", rounds: 2)
    try CrossReviewRequestInbox.write(valid, directory: dir)
    try CrossReviewRequestInbox.write(forArchived, directory: dir)
    try CrossReviewRequestInbox.write(forSearch, directory: dir)
    try Data("{bad json".utf8).write(to: dir.appendingPathComponent("req-bad.json"))

    let loaded = CrossReviewRequestInbox.load(state: state, directory: dir)
    #expect(loaded.count == 1)
    #expect(loaded[0].id == "req-1")
    #expect(loaded[0].rounds == 3)
    #expect(loaded[0].reviewer == "opus")
    #expect(loaded[0].reviewerEffort == "xhigh")
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("req-arch.json").path))
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("req-search.json").path))
    #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("req-bad.json").path))

    #expect(CrossReviewRequestInbox.remove("req-1", directory: dir) == true)
    #expect(CrossReviewRequestInbox.remove("req-1", directory: dir) == false)
    #expect(CrossReviewRequestInbox.load(state: state, directory: dir).isEmpty)

    try CrossReviewRequestInbox.write(CrossReviewRequest(id: "req-single", sourceChatID: "chat-active", task: "Review plan", rounds: 1), directory: dir)
    #expect(CrossReviewRequestInbox.load(state: state, directory: dir).map(\.rounds) == [1])
}

@Test func agentAutonomyGatesStartCrossReviewGuidance() {
    let withStart = AgentAutonomy.Context(chatDirectory: .init(crossReviewStart: true))
    let withoutStart = AgentAutonomy.Context(chatDirectory: .init(crossReviewStart: false))

    let with = AgentAutonomy.instructions(withStart)
    let without = AgentAutonomy.instructions(withoutStart)

    #expect(with.contains("start_cross_review") && with.contains("Never call without an explicit user request"))
    #expect(!without.contains("start_cross_review"))
}
