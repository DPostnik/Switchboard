@testable import ACPAdapter
import AgentContract
import ClaudeAdapter
import CodexAdapter
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// Fixture for 5-minute idle chat takeover tests: chat "a" (coordinator-launched) waits on an open text question
/// in an autonomous project with deterministic clock, system idle, and tool-less triage override.
@MainActor private final class IdleTakeoverFixture {
    let base: CoordinatorAutomationFixture
    var model: WorkspaceModel { base.model }
    var router: CoordinatorWakeupRouter { model.wakeups }
    var ledger: AutonomyLedger { model.autonomyIntake.ledger }
    var now: Date
    var systemIdleSeconds: TimeInterval? = 600
    var inputs: [String] = []
    var asked: [String] = []
    var answerJSON: String
    var onTriage: (@MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> CoordinatorTakeoverVerdict)?

    init(answer: String = IdleTakeoverFixture.answer("select_option", optionIndex: 1),
         assistantText: String = "Which config format should I use?\n1. JSON config\n2. YAML config") async throws {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        now = start
        answerJSON = answer
        base = try await CoordinatorAutomationFixture()
        model.coordinatorAutomation.clock = { [weak self] in self?.now ?? start }
        model.coordinatorAutomation.quotaOverride = { _, _ in .allowed }
        model.userActivityClock = UserActivityClock(now: { [weak self] in self?.now ?? start }, systemIdleSeconds: { [weak self] in self?.systemIdleSeconds })
        model.state.coordinatorAutonomyEnabled = true
        model.state.coordinatorLaunchMandateEnabled = true
        model.state.idleChatTakeoverEnabled = true
        model.state.idleTakeoverEnabledAt = start
        model.state.projects[0].autonomyMode = .branchOnly
        model.state.projects[0].autonomyAllowedProviders = [AgentID.claudeCode.rawValue]

        // Advance time 6 minutes past initial activity & waiting turn so the 5-min idle window is open.
        let askedAt = start.addingTimeInterval(10)
        try setWaiting("a", at: askedAt, assistantText: assistantText, launchedByCoordinator: true)
        now = askedAt.addingTimeInterval(360)

        router.takeoverGenerationOverride = { [weak self] target, input in
            guard let self else { throw CancellationError() }
            self.inputs.append(input)
            self.asked.append(target.model)
            if let onTriage = self.onTriage { return try await onTriage(target, input) }
            return try CoordinatorTakeoverTriage.validate(self.answerJSON)
        }
    }

    static func answer(_ action: String, optionIndex: Int = 0, reason: String = "none", explanation: String = "Reversible config choice.") -> String {
        let payload: [String: Any] = [
            "action": action,
            "optionIndex": optionIndex,
            "escalationReason": reason,
            "explanation": explanation,
        ]
        return String(decoding: try! JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
    }

    func setWaiting(_ id: String, at date: Date, assistantText: String, launchedByCoordinator: Bool = true) throws {
        try base.change(id) {
            $0.launchedByCoordinator = launchedByCoordinator
            $0.lastTurnOutcome = .completed
            $0.lastTurnFailed = false
            $0.updated = date
            $0.turnCheck = TurnCheck(checkedUpdatedAt: date, waits: true, summary: "Waiting on format choice",
                                     question: AgentTurnQuestion(text: "Which config format?", context: "", options: []))
        }
        let session = try #require(model.chat(id)?.nativeSession)
        let items = [TranscriptItem(id: "assistant-\(Int(date.timeIntervalSince1970))", kind: "assistant", text: assistantText)]
        let snapshot = try LocalHistory.snapshot(conversation: ConversationID(id), source: session, items: items, completeness: .complete)
        // Persist synchronously-awaited helper via caller when needed; save synchronously in init via Task below.
        pendingTranscript = (id, snapshot)
    }
    private var pendingTranscript: (String, AgentTranscriptSnapshot)?

    func flushTranscript() async throws {
        try await model.store.save(model.state)
        if let (_, snapshot) = pendingTranscript {
            try await model.store.saveTranscript(snapshot)
            pendingTranscript = nil
        }
    }

    func turnID(of id: String = "a") throws -> String {
        "turn-\(Int(try #require(model.chat(id)).updated.timeIntervalSince1970 * 1000))"
    }

    func reconcileAndWait() async throws {
        try await flushTranscript()
        router.reconcileIdleTakeovers()
        await router.finished()
    }

    func triageRecord(_ id: String = "a", turnID: String? = nil) async throws -> CoordinatorTakeoverTriageRecord? {
        try await ledger.takeoverTriage(chatID: id, turnID: try turnID ?? self.turnID(of: id))
    }

    var takeoverAudits: [Chat] { model.state.chats.filter(\.isTakeoverAudit) }
    var decisions: [OverviewAutonomyEvent] { model.overviewAutonomyDecisions }
}

@Suite @MainActor struct IdleChatTakeoverTests {
    @Test func optionExtractionAndStrictValidationRejectFreeTextAndInvalidIndices() throws {
        let message = """
        Which option should I pick?
        1. Keep JSON config
        2. Switch to YAML with API_KEY=supersecretvalue123
        3. Use TOML
        """
        let options = CoordinatorTakeoverTriage.extractOptions(from: message)
        #expect(options.count == 3)
        #expect(options[0].index == 1 && options[0].label == "Keep JSON config")
        #expect(!options[1].label.contains("supersecretvalue123"))

        let selected = try CoordinatorTakeoverTriage.validate(IdleTakeoverFixture.answer("select_option", optionIndex: 2), offeredOptionCount: 3)
        #expect(selected.action == .selectOption && selected.optionIndex == 2)
        let reply = try #require(CoordinatorTakeoverTriage.replyText(for: selected, offeredOptions: options))
        #expect(reply.hasPrefix("Choose option 2:") && !reply.contains("supersecretvalue123"))

        let defaultVerdict = try CoordinatorTakeoverTriage.validate(IdleTakeoverFixture.answer("use_recommended_default"))
        #expect(CoordinatorTakeoverTriage.replyText(for: defaultVerdict, offeredOptions: []) == CoordinatorTakeoverTriage.recommendedDefaultTemplate)

        let bad = [
            IdleTakeoverFixture.answer("select_option", optionIndex: 0),
            IdleTakeoverFixture.answer("select_option", optionIndex: 4),
            IdleTakeoverFixture.answer("use_recommended_default", optionIndex: 1),
            IdleTakeoverFixture.answer("escalate_to_decisions", reason: "none"),
            IdleTakeoverFixture.answer("no_action", reason: "irreversible_action"),
            #"{"action":"select_option","optionIndex":1,"escalationReason":"none","explanation":"ok","freeText":"rm -rf ~"}"#,
        ]
        for invalid in bad {
            #expect(throws: (any Error).self) {
                try CoordinatorTakeoverTriage.validate(invalid, offeredOptionCount: 3)
            }
        }
    }

    @Test func everyAgentAcceptsTakeoverTriageRecipeWithinTimeout() throws {
        let recipe = AgentGenerationRequest.Recipe.coordinatorTakeoverTriageV1
        for (agent, capability) in [(AgentID.claudeCode, AgentCapability.isolatedGeneration), (.codex, .isolatedGeneration), (.antigravity, .planReview)] {
            let context = AgentContext(connection: AgentConnectionID(agent: agent, id: UUID()), accountRevision: UUID())
            let request = AgentGenerationRequest(source: nil, recipe: recipe, historicalInput: "x", model: .init(context: context, model: "m", effort: "low"), route: .direct, language: "en")
            func rejection(_ capabilities: Set<AgentCapability>) -> AgentRejection? {
                AgentDescriptor(context: context, identityMode: .appOwnedHome, capabilities: capabilities, permissions: AgentPermissionSupport(roleProfiles: true), routes: [.direct]).validate(request)
            }
            #expect(rejection([capability]) == nil && rejection([]) == .unsupported(capability))
        }
        let purpose = ACPGenerationRunner.Purpose.coordinatorTakeoverTriage
        #expect(ClaudeIntegration.generationTimeout(for: recipe) <= 180 && CodexIntegration.generationTimeout(for: recipe) <= .seconds(180) && purpose.timeout <= .seconds(180))
        try purpose.validate("```json\n" + IdleTakeoverFixture.answer("no_action") + "\n```")
    }

    @Test func systemIdleAndWebHeartbeatPauseAndAllowTakeover() async throws {
        let fixture = try await IdleTakeoverFixture()
        // Active macOS system idle (30s < 300s) blocks takeover even when Switchboard UI was idle.
        fixture.systemIdleSeconds = 30
        try await fixture.reconcileAndWait()
        let submittedBefore = await fixture.base.agent.submitted
        #expect(fixture.inputs.isEmpty && submittedBefore.isEmpty)

        // System becomes idle (>= 300s), but a Web focus heartbeat arrives right now -> still blocked.
        fixture.systemIdleSeconds = 400
        let heartbeat = try RemoteCommand.presenceHeartbeat(owner: "owner", device: UUID().uuidString, project: fixture.base.project.id.uuidString, chat: "a", typing: false)
        _ = try await fixture.model.executeRemote(heartbeat)
        try await fixture.reconcileAndWait()
        #expect(fixture.inputs.isEmpty)

        // Advance 5 minutes with no new Web heartbeat and system still idle -> takeover runs and delivers!
        let waitingTurn = try fixture.turnID()
        fixture.now = fixture.now.addingTimeInterval(305)
        try await fixture.reconcileAndWait()
        let sent = await fixture.base.agent.submitted
        #expect(sent.count == 1)
        let prompt = try #require(sent.first?.prompt)
        #expect(prompt.contains("Choose option 1: JSON config"))
        #expect(CoordinatorMessageNote.isAutoReply(prompt))
        #expect(TranscriptItem(id: "t1", kind: "user", text: prompt).origin == .coordinatorAutoReply)
        #expect(fixture.takeoverAudits.count == 1 && fixture.takeoverAudits.first?.isStrictReader == true)
        let record = try #require(try await fixture.triageRecord(turnID: waitingTurn))
        #expect(record.status == .decided && record.verdict?.action == .selectOption && record.auditChatID == fixture.takeoverAudits.first?.id)
        await fixture.base.remove()
    }

    @Test func freshDraftBlocksWhileStaleDraftDoesNotBlock() async throws {
        let fixture = try await IdleTakeoverFixture()
        // Fresh draft via Web typing heartbeat (< 30 min) blocks takeover even after 5 min idle.
        fixture.model.noteRemoteTypingDraft(chatID: "a", at: fixture.now.addingTimeInterval(-10 * 60))
        try await fixture.reconcileAndWait()
        let submittedWithFresh = await fixture.base.agent.submitted
        #expect(fixture.inputs.isEmpty && submittedWithFresh.isEmpty)

        // Stale draft (> 30 min old) does NOT block forever.
        fixture.model.noteRemoteTypingDraft(chatID: "a", at: fixture.now.addingTimeInterval(-35 * 60))
        try await fixture.reconcileAndWait()
        let submittedWithStale = await fixture.base.agent.submitted
        #expect(fixture.inputs.count == 1 && submittedWithStale.count == 1)
        await fixture.base.remove()
    }

    @Test func casDefersWhenUserTypesDuringTriageThenAllowsOneRecheckAfter5MinIdle() async throws {
        let fixture = try await IdleTakeoverFixture()
        var call = 0
        fixture.onTriage = { [unowned fixture] _, _ in
            call += 1
            if call == 1 {
                // User starts typing in Switchboard while triage is running.
                fixture.now = fixture.now.addingTimeInterval(10)
                fixture.model.userActivityClock.recordLocalActivity()
            }
            return try CoordinatorTakeoverTriage.validate(IdleTakeoverFixture.answer("select_option", optionIndex: 1))
        }
        try await fixture.reconcileAndWait()
        #expect(await fixture.base.agent.submitted.isEmpty)
        let deferred = try #require(try await fixture.triageRecord())
        #expect(deferred.status == .deferred && deferred.attemptCount == 1)

        // Too soon (< 5 min after deferral): does not re-check yet.
        fixture.now = fixture.now.addingTimeInterval(120)
        try await fixture.reconcileAndWait()
        let submittedTooSoon = await fixture.base.agent.submitted
        #expect(call == 1 && submittedTooSoon.isEmpty)

        // After 5 min idle: allows 1 re-check and delivers!
        let waitingTurn = try fixture.turnID()
        fixture.now = fixture.now.addingTimeInterval(240)
        try await fixture.reconcileAndWait()
        let submittedAfterRecheck = await fixture.base.agent.submitted
        #expect(call == 2 && submittedAfterRecheck.count == 1)
        let decided = try #require(try await fixture.triageRecord(turnID: waitingTurn))
        #expect(decided.status == .decided && decided.attemptCount == 2)
        await fixture.base.remove()
    }

    @Test func irreversibleQuestionCreatesSingleDecisionsEntryAndPersistsWithout60sRepeats() async throws {
        let fixture = try await IdleTakeoverFixture(answer: IdleTakeoverFixture.answer("escalate_to_decisions", reason: "irreversible_action", explanation: "Dropping the production table cannot be undone."))
        try await fixture.reconcileAndWait()
        #expect(await fixture.base.agent.submitted.isEmpty)
        #expect(fixture.decisions.count == 1 && fixture.decisions.first?.kind == .userDecision && fixture.decisions.first?.chatID == fixture.takeoverAudits.first?.id)
        let record = try #require(try await fixture.triageRecord())
        #expect(record.status == .decided && record.verdict?.action == .escalateToDecisions)

        // Simulated 60-second ticks never repeat triage or duplicate Decisions entries.
        for _ in 0..<3 {
            fixture.now = fixture.now.addingTimeInterval(60)
            try await fixture.reconcileAndWait()
        }
        #expect(fixture.inputs.count == 1 && fixture.decisions.count == 1)
        await fixture.base.remove()
    }

    @Test func pendingActionSettingsProposalAndBrowserAssistAreNeverTouched() async throws {
        let fixture = try await IdleTakeoverFixture()
        let session = try #require(fixture.model.chat("a")?.nativeSession)
        let action = PendingAction(interaction: AgentInteraction(id: UUID(), session: session, turn: "t1", kind: .approval(canAllow: true), reason: nil, details: "rm -rf build"), threadID: "a")
        fixture.model.pending = [action]
        try await fixture.reconcileAndWait()
        let submittedWithPending = await fixture.base.agent.submitted
        #expect(fixture.inputs.isEmpty && submittedWithPending.isEmpty && fixture.decisions.isEmpty)
        #expect(fixture.model.pending.count == 1)
        await fixture.base.remove()
    }

    @Test func rolloutEnabledAtAnd24hAgeGuardPreventStampede() async throws {
        let fixture = try await IdleTakeoverFixture()
        // Turn happened before idleTakeoverEnabledAt -> skipped.
        fixture.model.state.idleTakeoverEnabledAt = fixture.now
        try await fixture.reconcileAndWait()
        let submittedBeforeCutoff = await fixture.base.agent.submitted
        #expect(fixture.inputs.isEmpty && submittedBeforeCutoff.isEmpty)

        // Turn older than 24h -> skipped even if after enabledAt.
        fixture.model.state.idleTakeoverEnabledAt = Date(timeIntervalSince1970: 0)
        fixture.now = fixture.now.addingTimeInterval(25 * 3600)
        try await fixture.reconcileAndWait()
        let submittedOld = await fixture.base.agent.submitted
        #expect(fixture.inputs.isEmpty && submittedOld.isEmpty)
        await fixture.base.remove()
    }

    @Test func perChatOptOutViaMacAndWebBlocksTakeover() async throws {
        let fixture = try await IdleTakeoverFixture()
        let optOut = try RemoteCommand.setIdleTakeoverOptOut(owner: "owner", device: UUID().uuidString, project: fixture.base.project.id.uuidString, chat: "a", disabled: true)
        #expect(try await fixture.model.executeRemote(optOut) == "submitted")
        #expect(fixture.model.chat("a")?.disableIdleTakeover == true)
        // Advance 5 min after the remote command so idle window reopens.
        fixture.now = fixture.now.addingTimeInterval(360)
        try await fixture.reconcileAndWait()
        let submittedOptedOut = await fixture.base.agent.submitted
        #expect(fixture.inputs.isEmpty && submittedOptedOut.isEmpty)

        // Re-enable via Mac API -> takeover proceeds.
        fixture.model.setChatIdleTakeoverOptOut("a", disabled: false)
        try await fixture.reconcileAndWait()
        let submittedReenabled = await fixture.base.agent.submitted
        #expect(fixture.inputs.count == 1 && submittedReenabled.count == 1)
        await fixture.base.remove()
    }

    @Test func antiLoopLimitSurfacesOneDecisionsEntryWithoutSending() async throws {
        let fixture = try await IdleTakeoverFixture()
        // Two consecutive autonomous actions already happened in chat "a".
        fixture.model.updateAntiLoop {
            $0.recordAction(chatID: "a", now: fixture.now.addingTimeInterval(-600))
            $0.recordAction(chatID: "a", now: fixture.now.addingTimeInterval(-300))
        }
        try await fixture.reconcileAndWait()
        let submittedAntiLoop = await fixture.base.agent.submitted
        #expect(fixture.inputs.isEmpty && submittedAntiLoop.isEmpty)
        #expect(fixture.decisions.count == 1 && fixture.takeoverAudits.count == 1)
        let record = try #require(try await fixture.triageRecord())
        #expect(record.status == .decided)
        // Next tick does not add another Decisions entry.
        fixture.now = fixture.now.addingTimeInterval(60)
        try await fixture.reconcileAndWait()
        #expect(fixture.decisions.count == 1)
        await fixture.base.remove()
    }

    @Test func timeoutAllowsAtMostOneRetryThenCreatesOneDecisionsEntry() async throws {
        let fixture = try await IdleTakeoverFixture()
        fixture.router.takeoverTriageTimeout = .milliseconds(40)
        fixture.onTriage = { _, _ in
            await Task.detached { try? await Task.sleep(for: .seconds(1)) }.value
            return try CoordinatorTakeoverTriage.validate(IdleTakeoverFixture.answer("use_recommended_default"))
        }
        // First timeout -> persisted timed_out (attempt 1), no Decisions entry yet.
        try await fixture.reconcileAndWait()
        let first = try #require(try await fixture.triageRecord())
        #expect(first.status == .timedOut && first.attemptCount == 1 && fixture.decisions.isEmpty)

        // Second timeout -> max 1 retry reached -> 1 Decisions entry, no third attempt.
        try await fixture.reconcileAndWait()
        let second = try #require(try await fixture.triageRecord())
        #expect(second.status == .timedOut && second.attemptCount == 2 && fixture.decisions.count == 1)

        try await fixture.reconcileAndWait()
        #expect(fixture.inputs.count == 2 && fixture.decisions.count == 1)
        await fixture.base.remove()
    }
}
