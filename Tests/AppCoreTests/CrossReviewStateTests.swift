import Foundation
import Testing
import AgentContract
@testable import AppCore

struct CrossReviewStateTests {
    @Test func lifecycleProgressesThroughAllStagesAndCompletes() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var state = CrossReviewState.start(
            task: "Add persistent cross-review tracker",
            totalRounds: 2,
            authorModel: "gemini-4-neon",
            authorEffort: "high",
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            reviewerModelLocked: false,
            reviewerEffortLocked: false,
            now: t0
        )

        #expect(state.status == .running)
        #expect(state.currentRound == 1)
        #expect(state.rounds.count == 2)
        #expect(state.rounds[0].draft.status == .inProgress)
        #expect(state.rounds[0].review.status == .pending)
        #expect(state.rounds[1].draft.status == .pending)

        // Round 1 draft submitted -> review starts
        let t1 = t0.addingTimeInterval(35)
        state.markDraftSubmitted(
            round: 1,
            material: "# Plan\n- Persist CrossReviewState\n- Render tracker bar",
            explicitSummary: "Drafted 2-phase plan for persistent tracker.",
            explicitFeedbackSummary: nil,
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            requestArtifact: "1.request",
            now: t1
        )
        #expect(state.rounds[0].draft.status == .completed)
        #expect(state.rounds[0].draft.summary == "Drafted 2-phase plan for persistent tracker.")
        #expect(state.rounds[0].review.status == .inProgress)
        #expect(state.rounds[0].requestArtifact == "1.request")

        // Round 1 review completed -> feedback starts
        let t2 = t1.addingTimeInterval(140)
        state.markReviewCompleted(
            round: 1,
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            findings: "- Preserve revocation invariant by keeping ephemeral folder.\n- Add Web dismiss command validation.",
            resultArtifact: "1.result",
            now: t2
        )
        #expect(state.rounds[0].review.status == .completed)
        #expect(state.rounds[0].review.summary?.contains("Preserve revocation invariant") == true)
        #expect(state.rounds[0].feedback.status == .inProgress)
        #expect(state.rounds[0].resultArtifact == "1.result")

        // Round 2 submitted -> round 1 feedback completes, round 2 draft completes, round 2 review starts
        let t3 = t2.addingTimeInterval(50)
        state.markDraftSubmitted(
            round: 2,
            material: "# Revised Plan\n- Separate ephemeral and durable folders",
            explicitSummary: "Updated plan with split ephemeral/durable folders.",
            explicitFeedbackSummary: "Accepted both findings and added Web dismiss command.",
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            requestArtifact: "2.request",
            now: t3
        )
        #expect(state.rounds[0].feedback.status == .completed)
        #expect(state.rounds[0].feedback.summary == "Accepted both findings and added Web dismiss command.")
        #expect(state.rounds[1].draft.status == .completed)
        #expect(state.rounds[1].review.status == .inProgress)
        #expect(state.currentRound == 2)

        // Round 2 review completed + clean turn end -> completed
        let t4 = t3.addingTimeInterval(95)
        state.markReviewCompleted(
            round: 2,
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            findings: "No material issues remain.",
            resultArtifact: "2.result",
            now: t4
        )
        let t5 = t4.addingTimeInterval(25)
        state.markTurnEnded(outcome: .completed, hasError: false, finalMessage: "Final plan ready. Ready to implement on your go-ahead.", now: t5)
        #expect(state.status == .completed)
        #expect(state.rounds[1].feedback.status == .completed)
        #expect(state.finalSummary?.contains("Final plan ready") == true)
        #expect(!state.isResumable)
    }

    @Test func singleRoundReviewCompletesWithoutAskingForAnotherRound() throws {
        let invocation = try #require(PlanReview.Invocation("/cross-review --rounds=1 Small plan"))
        #expect(invocation.invalidOption == nil)
        #expect(invocation.rounds == 1)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var state = CrossReviewState.start(
            task: invocation.task,
            totalRounds: invocation.rounds,
            authorModel: "gemini-4-neon",
            authorEffort: "high",
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            reviewerModelLocked: false,
            reviewerEffortLocked: false,
            now: t0
        )
        #expect(state.rounds.count == 1)
        #expect(state.nextIncompleteReviewRound == 1)

        state.markDraftSubmitted(
            round: 1,
            material: "# Plan",
            explicitSummary: nil,
            explicitFeedbackSummary: nil,
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            requestArtifact: "1.request",
            now: t0.addingTimeInterval(30)
        )
        state.markReviewCompleted(
            round: 1,
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            findings: "No material issues remain.",
            resultArtifact: "1.result",
            now: t0.addingTimeInterval(60)
        )
        state.markTurnEnded(outcome: .completed, hasError: false, finalMessage: "Final plan ready.", now: t0.addingTimeInterval(90))
        #expect(state.status == .completed)
        #expect(state.completedReviewRounds == 1)
        #expect(state.nextIncompleteReviewRound == nil)
        #expect(!state.isResumable)

        let wake = PlanReview.Wake.completedMessage(round: 1, totalRounds: 1, reviewer: "claude-fable-5-2", effort: "high", findings: "No issues", language: .english)
        #expect(wake.contains("round 1 of 1"))
        #expect(wake.contains("Do not call review_plan again"))
        #expect(!wake.contains("round=2"))
    }

    @Test func interruptionAndRestartPreserveCompletedStagesAndResumeCleanly() throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var state = CrossReviewState.start(
            task: "Preparation automation",
            totalRounds: 2,
            authorModel: "gemini-4-neon",
            authorEffort: "high",
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            reviewerModelLocked: false,
            reviewerEffortLocked: false,
            now: t0
        )

        // Author submitted draft 1, reviewer is running, user interrupts ("какой статус?")
        state.markDraftSubmitted(
            round: 1,
            material: "- Stage A: gather metrics\n- Stage B: automate prep",
            explicitSummary: nil,
            explicitFeedbackSummary: nil,
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            requestArtifact: "1.request",
            now: t0.addingTimeInterval(30)
        )
        state.markInterrupted(reason: "Turn stopped by user.", now: t0.addingTimeInterval(150))

        #expect(state.status == .paused)
        #expect(state.isResumable)
        #expect(state.rounds[0].draft.status == .completed)
        #expect(state.rounds[0].draft.summary?.contains("Stage A: gather metrics") == true)
        #expect(state.rounds[0].review.status == .interrupted)
        #expect(state.nextIncompleteReviewRound == 1)

        // Prepare resume: draft stays completed, round 1 review resets to pending
        state.prepareResume(now: t0.addingTimeInterval(200))
        #expect(state.status == .running)
        #expect(state.currentRound == 1)
        #expect(state.rounds[0].draft.status == .completed)
        #expect(state.rounds[0].review.status == .pending)

        // Simulate app restart while round 1 review is running again
        state.markDraftSubmitted(
            round: 1,
            material: "Saved draft",
            explicitSummary: "Saved draft",
            explicitFeedbackSummary: nil,
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            requestArtifact: "1.request",
            now: t0.addingTimeInterval(210)
        )
        state.markInterruptedForRestart(now: t0.addingTimeInterval(240))
        #expect(state.status == .paused)
        #expect(state.rounds[0].review.status == .interrupted)
        #expect(state.pauseReason?.isEmpty == false)
    }

    @Test func invocationParsesResumeFlag() throws {
        let resumed = try #require(PlanReview.Invocation("/cross-review --resume"))
        #expect(resumed.resume == true)
        #expect(resumed.invalidOption == nil)
        #expect(resumed.task.isEmpty)

        let fresh = try #require(PlanReview.Invocation("/cross-review --rounds=3 Build tracker"))
        #expect(fresh.resume == false)
        #expect(fresh.rounds == 3)
        #expect(fresh.task == "Build tracker")
    }

    @Test func remoteCrossReviewAndDismissCommandRoundTrip() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var state = CrossReviewState.start(
            task: "Sync tracker to Web",
            totalRounds: 2,
            authorModel: "gemini-4-neon",
            authorEffort: "high",
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            reviewerModelLocked: false,
            reviewerEffortLocked: false,
            now: now
        )
        state.markInterrupted(reason: "Paused", now: now.addingTimeInterval(10))

        let fmt = ISO8601DateFormatter()
        let remote = RemoteCrossReview(state: state, formatDate: fmt.string(from:), modelTitle: { id in
            id == "claude-fable-5-2" ? "Claude Fable 5.2" : id
        })
        let encoded = try JSONEncoder().encode(remote)
        let decoded = try JSONDecoder().decode(RemoteCrossReview.self, from: encoded)
        #expect(decoded == remote)
        #expect(decoded.resumable == true)
        #expect(decoded.defaultReviewerModelTitle == "Claude Fable 5.2")
        #expect(RemoteCommand.isQueueControlText(RemoteCommand.crossReviewDismissPrefix + state.id))
    }

    @Test func wakeIdempotencyResumeResetBackwardsDecodeAndBilingualMessages() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        var state = CrossReviewState.start(
            task: "Async wakeup",
            totalRounds: 2,
            authorModel: "gemini-4-neon",
            authorEffort: "high",
            reviewerModel: "claude-fable-5-2",
            reviewerEffort: "high",
            reviewerModelLocked: false,
            reviewerEffortLocked: false,
            now: now
        )
        #expect(state.wakeAttempt == 0)
        #expect(state.deliveredWakeRounds.isEmpty)
        #expect(state.markWakeDelivered(for: 1, now: now) == true)
        #expect(state.markWakeDelivered(for: 1, now: now) == false)
        #expect(state.hasDeliveredWake(for: 1) == true)
        let firstID = state.wakeLocalID(for: 1)
        #expect(firstID == "cross-review-wake:\(state.id):a0:r1")

        // Resume increments wakeAttempt and clears deliveredWakeRounds so retried rounds get fresh wake IDs.
        state.markReviewFailed(round: 1, error: "timed out", now: now.addingTimeInterval(5))
        state.prepareResume(now: now.addingTimeInterval(10))
        #expect(state.wakeAttempt == 1)
        #expect(state.deliveredWakeRounds.isEmpty)
        #expect(state.wakeLocalID(for: 1) == "cross-review-wake:\(state.id):a1:r1")
        #expect(state.wakeLocalID(for: 1) != firstID)
        #expect(state.markWakeDelivered(for: 1, now: now.addingTimeInterval(15)) == true)

        // Backwards-compatible decoding when older persisted JSON omits wakeAttempt/deliveredWakeRounds.
        let encoded = try JSONEncoder().encode(state)
        var json = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        json.removeValue(forKey: "wakeAttempt")
        json.removeValue(forKey: "deliveredWakeRounds")
        let legacyData = try JSONSerialization.data(withJSONObject: json)
        let decodedLegacy = try JSONDecoder().decode(CrossReviewState.self, from: legacyData)
        #expect(decodedLegacy.wakeAttempt == 0)
        #expect(decodedLegacy.deliveredWakeRounds.isEmpty)

        // Fixed app-owned RU/EN wakeup messages for intermediate round, final round, and failure.
        let midEN = PlanReview.Wake.completedMessage(round: 1, totalRounds: 2, reviewer: "claude-fable-5-2", effort: "high", findings: "Check edge case", language: .english)
        #expect(midEN.contains("round 1 of 2"))
        #expect(midEN.contains("Check edge case"))
        #expect(midEN.contains("round=2"))
        #expect(midEN.contains("without polling"))

        let finalRU = PlanReview.Wake.completedMessage(round: 2, totalRounds: 2, reviewer: "claude-fable-5-2", effort: "high", findings: "No issues", language: .russian)
        #expect(finalRU.contains("раунд 2 из 2"))
        #expect(finalRU.contains("Не вызывай review_plan повторно"))

        let failEN = PlanReview.Wake.failedMessage(round: 1, totalRounds: 2, error: "Reviewer timed out", language: .english)
        #expect(failEN.contains("Reviewer timed out"))
        #expect(failEN.contains("Do not resubmit"))
        let failRU = PlanReview.Wake.failedMessage(round: 1, totalRounds: 2, error: "Таймаут", language: .russian)
        #expect(failRU.contains("Таймаут"))
        #expect(failRU.contains("Не отправляй ревью повторно"))
    }
}
