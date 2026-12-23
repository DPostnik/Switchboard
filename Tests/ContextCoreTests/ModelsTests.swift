import Foundation
import Testing
@testable import ContextCore

private func expectTolerant<Value: UnknownTolerantEnum & Encodable & Equatable>(_ known: [String], fallback: Value) throws {
    func decode(_ stored: some Encodable) throws -> [Value] {
        try JSONDecoder().decode([Value].self, from: JSONEncoder().encode(stored))
    }
    #expect(try decode(["from_newer_build"]) == [fallback])
    let values = try decode(known)
    #expect(values.map(\.rawValue) == known)
    #expect(try JSONDecoder().decode([String].self, from: JSONEncoder().encode(values)) == known)
    #expect(throws: DecodingError.self) { try decode([1]) }
    #expect(throws: DecodingError.self) { try decode([String?.none]) }
}

@Test func storedEnumsReadUnknownValuesAsTheirFallbackAndKeepKnownOnes() throws {
    try expectTolerant(["active", "done", "cancelled"], fallback: ChatJob.Status.cancelled)
    try expectTolerant(["running", "completed", "blocked", "max_turns", "timed_out", "cancelled", "rate_limited", "auth_error", "failed"],
                       fallback: CodingWorkerStatus.cancelled)
    try expectTolerant(["running", "paused", "completed", "failed"], fallback: CrossReviewStatus.paused)
    try expectTolerant(["draft", "review", "feedback"], fallback: CrossReviewStageKind.draft)
    try expectTolerant(["pending", "in_progress", "completed", "interrupted", "failed"], fallback: CrossReviewStageStatus.interrupted)
    try expectTolerant(["preparing", "launching", "launched", "uncertain"], fallback: HandoffPlanStepLaunchState.uncertain)
    try expectTolerant(HandoffPlanPauseReason.allCases.map(\.rawValue), fallback: HandoffPlanPauseReason.planModified)
    try expectTolerant(["gmail", "icloud", "fastmail", "custom"], fallback: MailAccountConfig.Preset.custom)
}

@Test func savedStateWithUnknownValuesKeepsItsChatsAndProjectsAndResumesNothing() throws {
    let project = Project(path: "/sample/app")
    var chat = Chat(id: "chat", projectID: project.id, title: "Title", model: "model")
    chat.job = ChatJob(doneWhen: "Checks pass")
    chat.crossReview = CrossReviewState.start(task: "Task", totalRounds: 1, authorModel: nil, authorEffort: nil,
                                              reviewerModel: "model", reviewerEffort: "high",
                                              reviewerModelLocked: false, reviewerEffortLocked: false)
    chat.codingWorker = CodingWorkerState(id: "worker", goal: "Goal", model: "model", effort: "high", maxTurns: 5, timeoutSeconds: 60)
    var state = SavedState()
    state.projects = [project]
    state.chats = [chat]
    state.mailAccount = MailAccountConfig()
    state.handoffPlanControls = ["plan": HandoffPlanControl(stepLaunchStates: ["step": .launched], autoAdvanceEnabled: true,
                                                            pausedReason: .userPaused)]
    let newer = String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
        .replacingOccurrences(of: #""(status|kind|preset|pausedReason|step)":"[^"]+""#, with: #""$1":"from_newer_build""#,
                              options: .regularExpression)

    let loaded = try ConversationIdentity.migrated(JSONDecoder().decode(SavedState.self, from: Data(newer.utf8)))
    #expect(loaded.projects == [project])
    #expect(loaded.chats.map(\.id) == ["chat"])
    let restored = try #require(loaded.chats.first)
    #expect(restored.job?.status == .cancelled)
    #expect(restored.codingWorker?.status == .cancelled)
    #expect(restored.crossReview?.status == .paused)
    #expect(restored.crossReview?.rounds.first?.stages.map(\.status) == [.interrupted, .interrupted, .interrupted])
    #expect(loaded.mailAccount?.preset == .custom)
    #expect(loaded.mailAccount?.imapHost == state.mailAccount?.imapHost)
    let control = try #require(loaded.handoffPlanControls?["plan"])
    #expect(control.stepLaunchStates == ["step": .uncertain])
    #expect(control.autoAdvanceEnabled)
    #expect(control.pausedReason?.requiresReapproval == true)
}

/// Paths whose value in `expected` is missing or different in `actual`.
private func lostPaths(_ expected: JSONValue, in actual: JSONValue?, at path: String = "state") -> [String] {
    switch (expected, actual) {
    case (.object(let expected), .object(let actual)):
        expected.flatMap { lostPaths($0.value, in: actual[$0.key], at: "\(path).\($0.key)") }
    case (.array(let expected), .array(let actual)) where expected.count == actual.count:
        zip(expected, actual).enumerated().flatMap { lostPaths($1.0, in: $1.1, at: "\(path)[\($0)]") }
    default:
        expected == actual ? [] : [path]
    }
}

/// `ChatDirectoryRuntime` reads the stored JSON by property name, so a renamed property would silently read as empty there.
/// `scripts/test-chat-directory-state.py` runs its readers on the same file.
@Test func savedStateKeepsEveryKeyOfTheFixtureSharedWithPython() throws {
    let fixture = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/saved-state.json"))
    let state = try JSONDecoder().decode(SavedState.self, from: fixture)
    let stored = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(state))
    #expect(lostPaths(try JSONDecoder().decode(JSONValue.self, from: fixture), in: stored) == [])
}
