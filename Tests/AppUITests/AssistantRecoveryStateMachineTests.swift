import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@Suite @MainActor struct AssistantRecoveryStateMachineTests {
    private typealias Fixture = AssistantLiveFixture

    private func recovery(_ subject: String = "s", codesign: Bool = false, base: Bool = false, rolledBack: String? = nil) -> AssistantActionGate.Recovery {
        .init(subject: subject, attemptCount: 0, recursionDepth: 0, isSameFailureFingerprint: false, isCodesignFailure: codesign, isBaseSuspect: base, isPostRollback: rolledBack != nil,
              previousAttemptSHA: rolledBack)
    }
    /// The run of `key` waits for the worker that is returned.
    private func dispatch(_ fixture: Fixture, _ key: String, _ recovery: AssistantActionGate.Recovery, trigger: AssistantTriggerKind = .batchFailure) async throws -> AutonomyBacklogRun {
        fixture.answer = { Fixture.fix }
        #expect(await fixture.engine.enqueue(fixture.episode(key, trigger, recovery: recovery)))
        await fixture.engine.settle()
        #expect(try await fixture.state(key) == .waitingWorker)
        return worker(fixture)
    }
    /// The latest worker, as the executor tells about it.
    private func worker(_ fixture: Fixture) -> AutonomyBacklogRun {
        .init(runID: fixture.dispatched.last?.worker ?? UUID(), itemKey: "worker-item", projectID: fixture.project, contentHash: "h", state: .running, baseBranch: "main", baseSHA: Fixture.base, createdAt: fixture.now)
    }
    private func end(_ fixture: Fixture, _ worker: AutonomyBacklogRun, _ state: AutonomyBacklogExecutionState, _ reason: AutonomyBacklogQuarantineReason? = nil, _ detail: String? = nil) async {
        var ended = worker
        ended.state = state; ended.quarantineReason = reason; ended.lastFailureDetail = detail
        await fixture.engine.noteWorkerRunChanged(ended)
        await fixture.engine.settle()
    }

    // MARK: Batch recovery

    @Test func aBrokenBaseIsRepairedAndTheUserReadsAboutIt() async throws {
        let fixture = try await Fixture(), run = try await dispatch(fixture, "base", recovery("base:1", base: true))
        #expect(fixture.dispatched.count == 1 && fixture.dispatched[0].subject == "base:1" && fixture.dispatched[0].files == ["Sources/App/Foo.swift"] && fixture.dispatched[0].isUrgent)
        await end(fixture, run, .running)
        #expect(try await fixture.state("base") == .waitingWorker)
        await end(fixture, run, .published)
        #expect(try await fixture.state("base") == .completed)
        #expect(try await fixture.ledger.assistantBriefingItems(projectID: fixture.project).contains { $0.kind == .fixedBackground && $0.episodeKey == "base" })
        await fixture.remove()
    }

    @Test func aFailureOfCodeSigningIsNeverRepaired() async throws {
        let fixture = try await Fixture()
        fixture.answer = { Fixture.fix }
        #expect(await fixture.engine.enqueue(fixture.episode("sign", .batchFailure, recovery: recovery(codesign: true))))
        await fixture.engine.settle()
        #expect(try await fixture.state("sign") == .escalated && fixture.dispatched.isEmpty)
        await fixture.remove()
    }

    @Test func aRollbackGetsOneRepairOnANewCommit() async throws {
        let fixture = try await Fixture()
        fixture.answer = { Fixture.fix }
        #expect(await fixture.engine.enqueue(fixture.episode("same", .watchdogRollback, recovery: recovery(rolledBack: Fixture.base))))
        await fixture.engine.settle()
        #expect(try await fixture.state("same") == .escalated && fixture.dispatched.isEmpty)
        let run = try await dispatch(fixture, "new", recovery("r", rolledBack: String(repeating: "d", count: 40)), trigger: .watchdogRollback)
        await end(fixture, run, .quarantined, .testsFailed, "error: one")
        #expect(try await fixture.state("new") == .escalated && fixture.dispatched.count == 1)
        #expect(try await fixture.hasCard("new"))
        await fixture.remove()
    }

    // MARK: Quarantine recovery

    @Test func aSecondFailureOfAnotherKindGetsOneMoreAttempt() async throws {
        let fixture = try await Fixture(), first = try await dispatch(fixture, "e", recovery())
        await end(fixture, first, .quarantined, .testsFailed, "error: one failed")
        #expect(try await fixture.state("e") == .waitingWorker && fixture.dispatched.count == 2 && fixture.inputs == 2)
        // Each repair counts towards the daily limit.
        #expect(try await fixture.ledger.assistantFixCount(since: fixture.now - 1, mode: .live, urgent: true) == 2)
        // The end of the first worker is told once more and changes nothing.
        await end(fixture, first, .quarantined, .mergeConflict, "late")
        #expect(fixture.dispatched.count == 2)
        await end(fixture, worker(fixture), .quarantined, .mergeConflict, "conflict in B.swift")
        #expect(try await fixture.state("e") == .escalated && fixture.dispatched.count == 2)
        await fixture.remove()
    }

    @Test func theSameFailureStopsAtOnce() async throws {
        let fixture = try await Fixture(), engine = fixture.engine
        var stopped = worker(fixture)
        stopped.state = .quarantined; stopped.quarantineReason = .testsFailed; stopped.lastFailureDetail = "error: value is wrong at /tmp/1/A.swift"
        fixture.answer = { Fixture.fix }
        await engine.handleQuarantinedBacklogRun(stopped)
        await engine.settle()
        let key = AssistantEpisodeKey.backlogQuarantine(runID: stopped.runID)
        #expect(try await fixture.state(key) == .waitingWorker && fixture.dispatched.map(\.subject) == [stopped.itemKey])
        // Another path and time, but the same problem.
        await end(fixture, worker(fixture), .quarantined, .testsFailed, "error: value is wrong at /tmp/2/A.swift")
        #expect(try await fixture.state(key) == .escalated && fixture.dispatched.count == 1)
        await fixture.remove()
    }

    @Test func aHardStopAndAMissingNetworkStayWithTheUser() async throws {
        let fixture = try await Fixture(), engine = fixture.engine
        for reason in [AutonomyBacklogQuarantineReason.protectedPathViolation, .needsNetwork, .userTookOver] {
            var stopped = worker(fixture)
            stopped.state = .quarantined; stopped.quarantineReason = reason
            await engine.handleQuarantinedBacklogRun(stopped)
            #expect(try await fixture.run(AssistantEpisodeKey.backlogQuarantine(runID: stopped.runID)) == nil, "\(reason)")
        }
        for (key, reason, hasCard) in [("red", AutonomyBacklogQuarantineReason.protectedPathViolation, true), ("network", .needsNetwork, false)] {
            let run = try await dispatch(fixture, key, recovery(key))
            await end(fixture, run, .quarantined, reason)
            #expect(try await fixture.state(key) == .escalated)
            #expect(try await fixture.hasCard(key) == hasCard, "\(key)")
        }
        for reason in [AutonomyBacklogQuarantineReason.testsFailed, .mergeConflict, .preparingFailed] {
            var stopped = worker(fixture)
            stopped = .init(itemKey: "item-\(reason)", projectID: fixture.project, contentHash: "h", state: .quarantined, baseBranch: "main", baseSHA: Fixture.base, createdAt: fixture.now)
            stopped.quarantineReason = reason
            await engine.handleQuarantinedBacklogRun(stopped)
            await engine.settle()
            #expect(try await fixture.state(AssistantEpisodeKey.backlogQuarantine(runID: stopped.runID)) == .waitingWorker, "\(reason)")
        }
        await fixture.remove()
    }

    @Test func aStuckWorkerIsGivenUpAfter45Minutes() async throws {
        let fixture = try await Fixture(), run = try await dispatch(fixture, "slow", recovery())
        #expect(fixture.engine.workerWaitTimeout == 45 * 60)
        fixture.now += 45 * 60 - 1
        await fixture.look()
        #expect(try await fixture.state("slow") == .waitingWorker)
        fixture.now += 1
        await fixture.look()
        #expect(try await fixture.state("slow") == .escalated)
        await end(fixture, run, .published)
        #expect(try await fixture.state("slow") == .escalated)
        await fixture.remove()
    }

    @Test func aWorkerThatTheUserEndedEndsTheRun() async throws {
        let fixture = try await Fixture()
        for state in [AutonomyBacklogExecutionState.cancelled, .dismissed, .superseded] {
            let run = try await dispatch(fixture, state.rawValue, recovery(state.rawValue))
            await end(fixture, run, state)
            #expect(try await fixture.state(state.rawValue) == .cancelled)
        }
        await fixture.remove()
    }

    @Test func theKillSwitchEndsTheWaitAndAStartedRepairIsNeverGivenBack() async throws {
        let fixture = try await Fixture(), run = try await dispatch(fixture, "e", recovery())
        await fixture.degrade()
        #expect(try await fixture.state("e") == .waitingWorker)
        #expect(await !fixture.model.claimEpisodeForLegacy("e"))
        await fixture.model.setAssistantMode(.off, now: fixture.now)
        #expect(try await fixture.state("e") == .cancelled)
        #expect(try await fixture.ledger.sharedEpisodeOwner("e") == .assistant)
        await end(fixture, run, .quarantined, .testsFailed)
        #expect(try await fixture.state("e") == .cancelled && fixture.dispatched.count == 1)
        await fixture.remove()
    }

    // MARK: The executor

    @Test func theExecutorRepairsAnIncidentOfTheAssistant() async throws {
        let fixture = try await Fixture(), model = fixture.model, executor = model.autonomyBacklogExecutor
        fixture.engine.dispatchFixOverride = nil
        // Without self-healing no repair starts, and the user hears of it.
        fixture.answer = { Fixture.fix }
        #expect(await fixture.engine.enqueue(fixture.episode("off", .batchFailure, recovery: recovery("off"))))
        await fixture.engine.settle()
        #expect(try await fixture.state("off") == .escalated && executor.runs.isEmpty)

        model.state.autonomySelfHealingMode = .live
        #expect(await fixture.engine.enqueue(fixture.episode("on", .batchFailure, recovery: recovery("on"))))
        await fixture.engine.settle()
        #expect(try await fixture.state("on") == .waitingWorker)
        let run = try #require(executor.runs.first), incidentID = try #require(run.source.incidentID), incident = try #require(try await fixture.ledger.incident(incidentID))
        #expect(executor.runs.count == 1 && run.isAssistantReversible == true && run.state == .queued && incident.severity == .p1)
        #expect(incident.diagnosis?.outcome.rootCause.contains("Use the cache") == true && incident.diagnosis?.outcome.targetFiles == ["Sources/App/Foo.swift"])
        // A second repair of the same subject cannot run beside the first.
        #expect(await executor.enqueueAssistantFix(projectID: fixture.project, subject: "on", brief: "b", files: [], isUrgent: true, itemKey: nil) == nil)

        fixture.now += 45 * 60
        await fixture.look()
        #expect(try await fixture.state("on") == .escalated)
        #expect(try await fixture.ledger.backlogRun(run.runID)?.state == .cancelled)
        await fixture.remove()
    }

    @Test func theExecutorTriesAStoppedItemAgainWithTheBrief() async throws {
        let fixture = try await Fixture(), model = fixture.model, executor = model.autonomyBacklogExecutor, key = String(repeating: "b", count: 64), hash = String(repeating: "c", count: 64)
        let item = BacklogHostItem(source: "local", title: "Cache", details: "text", readiness: "ready", itemKey: key, contentHash: hash)
        model.autonomyBacklogGrooming.listOverride = { _ in .init(items: [item]) }
        try await fixture.ledger.upsertBacklogWorkItem(.init(itemKey: key, projectID: fixture.project, source: "local", section: nil, title: "Cache", contentHash: hash, backlogStatus: .ready,
                                                             statusProvenance: .userUI, updatedAt: fixture.now))
        var old = AutonomyBacklogRun(itemKey: key, projectID: fixture.project, contentHash: hash, state: .quarantined, baseBranch: "main", baseSHA: Fixture.base, createdAt: fixture.now)
        old.quarantineReason = .testsFailed
        #expect(try await fixture.ledger.claimBacklogRun(old) == .claimed)
        let id = try #require(await executor.enqueueAssistantFix(projectID: fixture.project, subject: key, brief: "Use the cache", files: ["A.swift"], isUrgent: true, itemKey: key))
        let new = try #require(executor.run(id)), spec = try await fixture.ledger.backlogWorkItem(key: key)?.spec
        #expect(id != old.runID && new.epoch == 1 && new.state == .queued && new.isAssistantReversible == true)
        #expect(spec?.summary == "Use the cache" && spec?.predictedFiles == ["A.swift"])
        #expect(try await fixture.ledger.backlogRun(old.runID)?.state == .superseded)
        // The assistant may not start anything once it is off.
        model.state.assistantMode = .off
        #expect(await executor.enqueueAssistantFix(projectID: fixture.project, subject: "x", brief: "b", files: [], isUrgent: false, itemKey: nil) == nil)
        await fixture.remove()
    }
}
