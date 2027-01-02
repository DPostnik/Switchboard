@testable import AppCore
import Foundation
import Testing

@Suite struct AssistantBriefingTests {
    private typealias NeedsYou = AssistantBriefingNeedsYouItem
    private let now = Date(timeIntervalSince1970: 1_800_000_000), project = UUID().uuidString, other = UUID().uuidString

    private func shipped(_ key: String, daysAgo: Double = 0, project: String? = nil, commit: String? = nil) -> AssistantBriefingShippedItem {
        .init(episodeKey: key, sourceKind: .batchPool, projectID: project ?? self.project, projectName: "P", title: key, shippedSHA: commit, timestamp: now.addingTimeInterval(-daysAgo * 86_400))
    }
    private func fixed(_ key: String, daysAgo: Double = 0) -> AssistantBriefingFixedItem {
        .init(episodeKey: key, sourceKind: .selfHealing, projectID: project, projectName: "P", title: key, timestamp: now.addingTimeInterval(-daysAgo * 86_400))
    }
    private func decision(_ mode: AssistantMode = .live, daysAgo: Double = 0) -> AssistantDecisionRecord {
        .init(episodeKey: "episode", projectID: UUID(uuidString: project)!, mode: mode, action: AssistantActionKind.makeReversibleDecisionAndEnqueue.rawValue, title: "T",
              itemKey: "item", createdAt: now.addingTimeInterval(-daysAgo * 86_400))
    }
    private func shown(_ decision: AssistantDecisionRecord) -> AssistantBriefingDecisionItem { .init(decision, projectName: "P", canTakeBackPublished: true) }

    @Test func whatNeedsTheUserIsSortedByPriorityThenKindThenAge() {
        let order: [(AssistantNeedsYouKind, Int)] = [
            (.installedUnpublished, 0), (.watchdog, 0), (.rollback, 0), (.quarantine, 1), (.batchFailure, 1), (.orphanTrain, 1), (.needsNetwork, 2), (.yellowBranchReady, 2),
            (.planGate, 3), (.needsDecision, 3), (.chatApproval, 4), (.settingsProposal, 4), (.browserAssist, 4), (.chatQuestion, 4), (.inboxUnstructured, 5), (.prAlert, 5), (.projectCard, 5)]
        #expect(order.count == AssistantNeedsYouKind.allCases.count)
        #expect(order.allSatisfy { $0.0.priority == $0.1 })
        // The least urgent is the newest, so a sort by date alone would turn the list around.
        let items = order.enumerated().map { NeedsYou(id: $1.0.rawValue, kind: $1.0, title: "T", createdAt: now.addingTimeInterval(Double($0))) }
        #expect(AssistantBriefingBuilder.build(needsYou: items.reversed(), now: now).trulyNeedsYou.map(\.kind) == order.map(\.0))

        let same = [NeedsYou(id: "b", kind: .quarantine, title: "T", createdAt: now), .init(id: "a", kind: .quarantine, title: "T", createdAt: now),
                    .init(id: "c", kind: .quarantine, title: "T", createdAt: .distantPast, updatedAt: now.addingTimeInterval(1))]
        #expect(AssistantBriefingBuilder.build(needsYou: same, now: now).trulyNeedsYou.map(\.id) == ["c", "a", "b"])
    }

    @Test func aMatterIsListedOnceWithItsMostUrgentAndRichestItem() {
        func unique(_ items: [NeedsYou]) -> [String] { AssistantBriefingBuilder.build(needsYou: items, now: now).trulyNeedsYou.map(\.id) }
        let run = UUID().uuidString, release = UUID().uuidString
        // The plan has its steps; the event about it names the run only in its episode, in another case.
        #expect(unique([.init(id: "event", kind: .planGate, title: "T", createdAt: now.addingTimeInterval(9), episodeKey: "assistant-plan:" + run.lowercased()),
                        .init(id: "plan", kind: .planGate, title: "T", createdAt: now, runID: run, digest: "d", planSteps: [.init(title: "S", instructions: "I")], canDirectApprove: true)]) == ["plan"])
        #expect(unique([.init(id: "event", kind: .needsNetwork, title: "T", createdAt: now, episodeKey: "backlog-needs-network:" + run),
                        .init(id: "decision", kind: .needsDecision, title: "T", createdAt: now, itemKey: "item", runID: run)]) == ["event"])
        #expect(unique([.init(id: "low", kind: .needsDecision, title: "T", createdAt: now, releaseID: release),
                        .init(id: "high", kind: .rollback, title: "T", createdAt: now, releaseID: release)]) == ["high"])
        #expect(unique([.init(id: "low", kind: .needsDecision, title: "T", createdAt: now, itemKey: "item"), .init(id: "high", kind: .quarantine, title: "T", createdAt: now, itemKey: "item")]) == ["high"])
        #expect(unique([.init(id: "a", kind: .inboxUnstructured, title: "T", createdAt: now, episodeKey: "backlog-inbox-reconciler"),
                        .init(id: "b", kind: .inboxUnstructured, title: "T", createdAt: now, episodeKey: "backlog-inbox-reconciler")]).count == 1)
        // The chat names a matter only for the same kind, and only when nothing stronger does.
        #expect(unique([.init(id: "a", kind: .chatQuestion, title: "T", createdAt: now, chatID: "chat"), .init(id: "b", kind: .chatQuestion, title: "T", createdAt: now, chatID: "chat")]) == ["a"])
        #expect(unique([.init(id: "a", kind: .chatQuestion, title: "T", createdAt: now, chatID: "chat"), .init(id: "b", kind: .chatApproval, title: "T", createdAt: now, chatID: "chat")]) == ["b", "a"])
        #expect(unique([.init(id: "a", kind: .quarantine, title: "T", createdAt: now, chatID: "chat", itemKey: "1"),
                        .init(id: "b", kind: .quarantine, title: "T", createdAt: now, chatID: "chat", itemKey: "2")]) == ["a", "b"])
    }

    @Test func theFinishedBlocksKeepSevenDaysAndTwentyEntries() {
        let old = decision(daysAgo: 7.01), recent = decision(daysAgo: 6.99), shadow = decision(.shadow)
        let briefing = AssistantBriefingBuilder.build(
            shipped: (0..<25).map { shipped("s\($0)", daysAgo: Double($0) / 10) } + [shipped("old", daysAgo: 7.01)], decisionsMade: [shown(old), shown(recent)],
            fixedInBackground: [fixed("old", daysAgo: 8), fixed("new", daysAgo: 6.99)], shadowReviewItems: [shown(shadow), shown(decision(.shadow, daysAgo: 8))],
            needsYou: (0..<25).map { .init(id: "\($0)", kind: .needsDecision, title: "T", createdAt: .distantPast) }, now: now)
        #expect(briefing.windowDays == 7)
        #expect(briefing.shipped.map(\.episodeKey) == (0..<20).map { "s\($0)" })
        #expect(briefing.decisionsMade.map(\.decisionID) == [recent.id])
        #expect(briefing.fixedInBackground.map(\.episodeKey) == ["new"])
        #expect(briefing.shadowReviewItems.map(\.decisionID) == [shadow.id])
        // What waits for the user never leaves by its age or by the number.
        #expect(briefing.needsYouCount == 25)
    }

    @Test func aDismissedEntryAndASecondRecordOfOneCommitAreNotShown() {
        let closed = decision()
        let briefing = AssistantBriefingBuilder.build(
            shipped: [shipped("a", commit: "c1"), shipped("b", commit: "c1"), shipped("closed")], decisionsMade: [shown(closed)], fixedInBackground: [fixed("closed"), fixed("open")],
            dismissedKeys: ["closed", closed.id.uuidString], now: now)
        #expect(briefing.shipped.map(\.episodeKey) == ["a"])
        #expect(briefing.decisionsMade.isEmpty)
        #expect(briefing.fixedInBackground.map(\.episodeKey) == ["open"])
    }

    @Test func dismissalsStayInTheLedger() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-briefing-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("autonomy.sqlite"), id = UUID(uuidString: project)!, ledger = AutonomyLedger(file: file)
        try await ledger.dismissAssistantBriefingEpisode(kind: .shipped, episodeKey: "batch", projectID: id, title: "T", now: now)
        try await ledger.saveAssistantBriefingItem(.init(kind: .fixedBackground, episodeKey: "fixed", projectID: id, title: "T", createdAt: now))
        // The writer may record the same episode again.
        try await ledger.saveAssistantBriefingItem(.init(kind: .shipped, episodeKey: "batch", projectID: id, title: "T", createdAt: now))
        #expect(try await ledger.assistantBriefingItems().map(\.episodeKey) == ["fixed"])
        #expect(try await ledger.dismissAssistantBriefingItems(kind: .fixedBackground, projectID: UUID(), before: now, now: now) == 0)
        #expect(try await ledger.dismissAssistantBriefingItems(kind: .fixedBackground, projectID: id, before: now, now: now) == 1)
        let reopened = AutonomyLedger(file: file)
        #expect(try await reopened.dismissedBriefingEpisodeKeys() == ["batch", "fixed"])
        #expect(try await reopened.dismissedBriefingEpisodeKeys(kind: .shipped, projectID: id) == ["batch"])
    }

    @Test func oneProjectKeepsTheCountsOfAll() {
        let briefing = AssistantBriefingBuilder.build(
            shipped: [shipped("mine"), shipped("other", project: other)], decisionsMade: [shown(decision())], fixedInBackground: [fixed("mine")],
            needsYou: [.init(id: "1", kind: .quarantine, projectID: project, title: "T", createdAt: now), .init(id: "2", kind: .prAlert, projectID: other, title: "T", createdAt: now),
                       .init(id: "3", kind: .watchdog, title: "T", createdAt: now)], now: now)
        #expect(briefing.needsYouCount == 3)
        #expect(briefing.needsYouByProject == [project: 1, other: 1])
        let filtered = briefing.filtered(projectID: other.lowercased())
        #expect(filtered.shipped.map(\.episodeKey) == ["other"])
        #expect(filtered.decisionsMade.isEmpty && filtered.fixedInBackground.isEmpty)
        #expect(filtered.trulyNeedsYou.map(\.id) == ["2"] && filtered.needsYouCount == 1)
        #expect(filtered.needsYouByProject == briefing.needsYouByProject)
        #expect(briefing.filtered(projectID: nil) == briefing)
    }

    @Test func aFinishedChatOfTheCoordinatorIsShippedWithoutAModel() throws {
        var chat = Chat(id: "child", projectID: UUID(uuidString: project)!, title: "Child", model: "")
        func item(_ chat: Chat, dismissed: Set<String> = []) -> AssistantBriefingShippedItem? {
            AssistantBriefingBuilder.childChatShippedItem(chat: chat, projectName: "P", cutoff: AssistantBriefingBuilder.cutoff(now: now), dismissedKeys: dismissed)
        }
        chat.updated = now; chat.lastTurnOutcome = .completed
        #expect(item(chat) == nil, "the user's own chat")
        chat.launchedByCoordinator = true
        let shipped = try #require(item(chat))
        #expect(shipped.episodeKey == "child-chat-completed:child" && shipped.sourceKind == .childChat && shipped.chatID == "child" && shipped.projectID == project)
        #expect(item(chat, dismissed: [shipped.episodeKey]) == nil)
        var running = chat, failed = chat, old = chat
        running.turnInFlightID = "turn"; failed.lastTurnOutcome = .failed; old.updated = now.addingTimeInterval(-8 * 86_400)
        #expect(item(running) == nil && item(failed) == nil && item(old) == nil)
        // The stored record of the same chat is the same entry.
        #expect(AssistantBriefingBuilder.build(shipped: [shipped, self.shipped(shipped.episodeKey)], now: now).shipped == [shipped])
    }

    @Test func aRedoNamesTheDecisionAndItsPublication() {
        let decision = decision(), commit = String(repeating: "a", count: 40)
        func digest(_ commit: String?, _ state: AutonomyBacklogExecutionState?) -> String { AssistantRedoPolicy.decisionDigest(decision: decision, shippedSHA: commit, runState: state) }
        #expect(digest(nil, nil) == digest(nil, .queued), "a run that moves on does not void what the user saw")
        #expect(Set([digest(nil, nil), digest(nil, .restartIssued), digest(commit, .published)]).count == 3)
        #expect(AssistantRedoPolicy.idempotencyKey(decisionID: decision.id, expectedDigest: "a") != AssistantRedoPolicy.idempotencyKey(decisionID: decision.id, expectedDigest: "b"))
        #expect(!AssistantRedoPolicy.isTimedOut(startedAt: now, now: now.addingTimeInterval(45 * 60 - 1)) && AssistantRedoPolicy.isTimedOut(startedAt: now, now: now.addingTimeInterval(45 * 60)))
        let published = AssistantBriefingDecisionItem(decision, projectName: "P", shippedSHA: commit, canTakeBackPublished: true)
        #expect(published.canRedo && published.redoRequiresDirect && published.redoDigest == digest(commit, nil))
        #expect(!AssistantBriefingDecisionItem(decision, projectName: "P", shippedSHA: commit, canTakeBackPublished: false).canRedo)
        #expect(!AssistantBriefingDecisionItem(decision, projectName: "P", runState: .restartIssued, canTakeBackPublished: true).canRedo)
        #expect(!shown(self.decision(.shadow)).canRedo)
    }

    @Test func earlyLiveNeedsACleanReportOfTheEvals() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("assistant-evals-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(AssistantEvalGateStatus.fileName)
        #expect(AssistantEvalGateStatus.load(dataRoot: folder) == nil)
        func write(misses: Int, mode: Int = 0o600) throws {
            try Data(#"{"layer1Passed":true,"replaySuitePassed":true,"criticalBucketBMisses":\#(misses),"recordedAt":"2027-01-01T10:00:00Z"}"#.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        try write(misses: 0)
        let passed = AssistantStatus(mode: .shadow, shadowStartedAt: now, evals: AssistantEvalGateStatus.load(dataRoot: folder), now: now)
        #expect(passed.evalsPassed && passed.canEnableEarlyLive && passed.evalsPassedAt != nil && passed.shadowRecommendedTarget == 15)
        try write(misses: 1)
        #expect(!AssistantStatus(mode: .shadow, evals: AssistantEvalGateStatus.load(dataRoot: folder), now: now).canEnableEarlyLive)
        try write(misses: 0, mode: 0o666)
        #expect(AssistantEvalGateStatus.load(dataRoot: folder) == nil, "others can write the file")
    }
}
