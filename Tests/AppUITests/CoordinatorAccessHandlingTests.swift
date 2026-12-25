import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@MainActor private extension CoordinatorAutomationFixture {
    var access: CoordinatorAccessRuntime { model.coordinatorAccess }
    var clone: URL { root.appendingPathComponent("worker/tmp/clone") }
    var log: [CoordinatorActionRecord] { model.state.coordinatorActions ?? [] }

    /// Autonomy is on, the agent takes answers, and the worker's temporary folder has one disposable folder.
    func prepare(_ mode: CoordinatorAccessMode, _ outcome: CoordinatorAccessTriage.Outcome = .init(decision: .allowOnce, reason: "A temporary copy")) async throws {
        try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
        await agent.setAnswerReply(.success(()))
        model.state.coordinatorAutonomyEnabled = true
        model.state.coordinatorAccessMode = mode
        access.triageOverride = { _, _ in outcome }
    }
    /// A request of chat "a", as its agent sends it.
    @discardableResult func ask(_ command: String? = nil, bypass: Bool = false) async throws -> PendingAction {
        let request = AgentInteraction(id: UUID(), session: try #require(model.chat("a")?.nativeSession), turn: "t", kind: .approval(canAllow: true), reason: nil, details: "details",
            approvalMetadata: .init(toolName: "Bash", capability: .shell, askReason: "roleAsk", executionMode: .externalBoundary, sandboxBypassRequested: bypass,
                                    rawCommand: command ?? "rm -rf \"\(clone.path)\"", authoritativeWorkingDirectory: project.path,
                                    sessionTemporaryRoot: root.appendingPathComponent("worker/tmp").path, mcpServer: nil))
        await model.receive(AgentEvent(session: request.session, payload: .interaction(request)), from: connection)
        return PendingAction(interaction: request, threadID: "a")
    }
    func notified(_ action: PendingAction) -> Bool { model.notices.contains { $0.actionID == action.id } }
    func answers() async -> [String] { await agent.answers.map { "\($0.response)" } }
    func reasons() async throws -> [String] {
        // Rows are written in tasks of their own.
        try await Task.sleep(for: .milliseconds(50))
        return try await model.capabilityLedger.recent(days: 1).filter { $0.source == "coordinator" }.compactMap(\.reason)
    }
    func decide(_ action: PendingAction, _ decision: String) async -> CoordinatorChatControlReply {
        _ = model.chatControlAccess()
        let now = Date().timeIntervalSince1970
        return await model.answerChatControl(CoordinatorChatControlRequest(
            id: UUID().uuidString, token: model.chatControlToken?.value ?? "", sourceChatID: "boss", action: .decideAccess, chatID: "a", reason: "Asked",
            requestID: action.id, decision: decision, createdAt: now, expiresAt: now + 60))
    }
    func turn(_ trigger: CoordinatorTurnTrigger) {
        model.coordinator.registerTrigger(trigger, for: "next", chatID: "boss")
        model.coordinator.beginTurn(chatID: "boss", localID: "next")
    }
}

/// Holds a check until the test lets it go.
@MainActor private final class Gate {
    var entered = false, open = false
    func pass() async { entered = true; while !open { try? await Task.sleep(for: .milliseconds(5)); if Task.isCancelled { return } } }
}

@Suite @MainActor struct CoordinatorAccessHandlingTests {
    private typealias Fixture = CoordinatorAutomationFixture

    @Test func liveAllowsOnceWithoutANotification() async throws {
        let fixture = try await Fixture(), model = fixture.model, gate = Gate()
        try await fixture.prepare(.live)
        var input = ""
        fixture.access.triageOverride = { _, text in input = text; await gate.pass(); return .init(decision: .allowOnce, reason: "A temporary copy") }
        let action = try await fixture.ask()
        try await fixture.eventually { gate.entered }
        #expect(!fixture.notified(action) && fixture.access.activeLiveTriage[action.id] == "a")
        #expect(model.restartBlockers.contains { $0.contains(L10n.text("Координатор проверяет запрос", "The coordinator is checking a request")) })
        #expect(input.contains("untrusted-data=\"true\"") && input.contains("worker/tmp/clone"))
        gate.open = true
        try await fixture.eventually { fixture.log.count == 1 }
        #expect(await fixture.answers() == ["allowOnce"])
        #expect(model.pending.isEmpty && model.notices.isEmpty && fixture.access.banners.isEmpty && fixture.access.activeLiveTriage.isEmpty)
        #expect(fixture.log.first?.kind == .accessAllowOnce && fixture.log.first?.mode == .autonomous && fixture.log.first?.outcome == .done)
        #expect(try await fixture.reasons() == ["coordinatorAllowOnce"])
        #expect(fixture.access.notifiedActionIDs.isEmpty && fixture.access.heldNotificationTasks.isEmpty)
        await fixture.remove()
    }

    @Test func trialNeverAnswersAndCountsTheUsersAnswers() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try await fixture.prepare(.trial)
        for (response, matches, mismatches) in [(AgentInteractionResponse.allowOnce, 1, 0), (.deny, 1, 1)] {
            let action = try await fixture.ask()
            #expect(fixture.notified(action))
            try await fixture.eventually { fixture.access.banners[action.id]?.kind == .suggestAllow }
            #expect(await fixture.answers().count == matches + mismatches - 1 && model.pending.count == 1)
            #expect(await model.answer(action, result: response) == nil)
            #expect(model.state.coordinatorAccessTrialStats?.matches == matches && model.state.coordinatorAccessTrialStats?.allowVsDenyMismatches == mismatches)
            #expect(fixture.access.banners.isEmpty && fixture.access.trialDecisions.isEmpty)
        }
        #expect(fixture.log.isEmpty)
        #expect(try await fixture.reasons() == ["coordinatorTrialAllow", "coordinatorTrialAllow"])

        // An answer before the recommendation is no observation.
        let gate = Gate()
        fixture.access.triageOverride = { _, _ in await gate.pass(); return .init(decision: .allowOnce, reason: "late") }
        let early = try await fixture.ask()
        try await fixture.eventually { gate.entered }
        _ = await model.answer(early, result: .deny)
        gate.open = true
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.state.coordinatorAccessTrialStats?.observations == 2 && fixture.access.banners.isEmpty)
        await fixture.remove()
    }

    @Test func liveLeavesEveryDoubtToTheUser() async throws {
        let cases: [(String, CoordinatorAccessBanner.Kind, @MainActor (Fixture) async throws -> Void)] = [
            ("escalate", .escalated, { try await $0.prepare(.live, .init(decision: .escalate, reason: "Unclear")) }),
            ("suggested denial", .suggestDeny, { try await $0.prepare(.live, .init(decision: .escalate, suggestDeny: true, reason: "Results")) }),
            ("failure", .escalated, { $0.access.triageOverride = { _, _ in throw ClientFailure("broken") } }),
            ("timeout", .escalated, {
                $0.access.holdDuration = .milliseconds(100)
                $0.access.triageOverride = { _, _ in try? await Task.sleep(for: .milliseconds(400)); return .init(decision: .allowOnce, reason: "late") }
            }),
            ("low quota", .escalated, { await $0.setQuota(19) }),
            ("spent budget", .escalated, {
                var budget = CoordinatorWakeupBudget()
                for _ in 0..<15 { _ = budget.consume(.accessTriage, now: Date()) }
                $0.model.state.coordinatorWakeupBudget = budget
            }),
            ("target replaced during the check", .escalated, { fixture in
                let clone = fixture.clone, project = fixture.project.path
                fixture.access.triageOverride = { _, _ in
                    try FileManager.default.removeItem(at: clone)
                    try FileManager.default.createSymbolicLink(atPath: clone.path, withDestinationPath: project)
                    return .init(decision: .allowOnce, reason: "A temporary copy")
                }
            }),
            ("role changed during the check", .escalated, { fixture in
                fixture.access.triageOverride = { _, _ in
                    try fixture.change("a") { $0.roleID = AgentRoleID.fullOperator }
                    return .init(decision: .allowOnce, reason: "A temporary copy")
                }
            })
        ]
        for (name, kind, arrange) in cases {
            let fixture = try await Fixture()
            try await fixture.prepare(.live)
            try await arrange(fixture)
            let action = try await fixture.ask()
            try await fixture.eventually { fixture.notified(action) }
            #expect(fixture.access.banners[action.id]?.kind == kind, "\(name)")
            if name == "timeout" { try await Task.sleep(for: .milliseconds(500)) }
            #expect(await fixture.answers().isEmpty && fixture.model.pending.count == 1 && fixture.log.isEmpty, "\(name)")
            #expect(fixture.model.notices.count == 1 && fixture.access.activeLiveTriage.isEmpty, "\(name)")
            #expect(try await fixture.reasons() == ["coordinatorEscalated"], "\(name)")
            await fixture.remove()
        }
    }

    @Test func theSwitchAndTheModeReturnTheRequestAtOnce() async throws {
        let switches: [@MainActor (WorkspaceModel) -> Void] = [{ $0.setCoordinatorAutonomyEnabled(false) }, { $0.setCoordinatorAccessMode(.trial) }, { $0.setCoordinatorAccessMode(.off) }]
        for change in switches {
            let fixture = try await Fixture(), gate = Gate()
            try await fixture.prepare(.live)
            fixture.access.triageOverride = { _, _ in await gate.pass(); return .init(decision: .allowOnce, reason: "late") }
            let action = try await fixture.ask()
            try await fixture.eventually { gate.entered }
            #expect(!fixture.notified(action))
            change(fixture.model)
            #expect(fixture.notified(action) && fixture.access.activeLiveTriage.isEmpty)
            gate.open = true
            try await Task.sleep(for: .milliseconds(100))
            #expect(await fixture.answers().isEmpty && fixture.model.notices.count == 1 && fixture.access.banners.isEmpty)
            await fixture.remove()
        }
    }

    @Test func redRequestsAndTheOffModeNotifyAtOnce() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try await fixture.prepare(.live)
        fixture.access.triageOverride = { _, _ in Issue.record("a red request was checked"); return .init(decision: .allowOnce, reason: "r") }
        for (command, bypass) in [("git reset --hard", false), ("rm -rf $TMPDIR/x", false), ("rm -rf /tmp/x", true)] {
            let action = try await fixture.ask(command, bypass: bypass)
            #expect(fixture.notified(action), "\(command)")
        }
        // Its grammar is allowed, its folder is not: only the file system tells.
        let outside = try await fixture.ask("rm -rf \"\(fixture.project.path)/dist\"")
        try await fixture.eventually { fixture.notified(outside) }
        model.state.coordinatorAccessMode = .off
        #expect(fixture.notified(try await fixture.ask()))
        model.state.coordinatorAccessMode = .live; model.state.coordinatorAutonomyEnabled = false
        #expect(fixture.notified(try await fixture.ask()))
        #expect(await fixture.answers().isEmpty && fixture.access.banners.isEmpty && fixture.access.activeLiveTriage.isEmpty)
        #expect(try await fixture.reasons().isEmpty)
        await fixture.remove()
    }

    @Test func anUnconfirmedAnswerIsNotRepeated() async throws {
        let fixture = try await Fixture()
        try await fixture.prepare(.live)
        await fixture.agent.setAnswerReply(.unavailable)
        let action = try await fixture.ask()
        try await fixture.eventually { fixture.notified(action) }
        try await fixture.eventually { fixture.log.count == 1 }
        #expect(await fixture.answers() == ["allowOnce"])
        #expect(fixture.model.pending.count == 1 && fixture.access.banners[action.id]?.kind == .escalated)
        #expect(fixture.log.first?.outcome == .uncertain && fixture.access.answering.isEmpty)
        await fixture.remove()
    }

    @Test func aWithdrawnRequestIsForgotten() async throws {
        let fixture = try await Fixture(), gate = Gate()
        try await fixture.prepare(.live)
        fixture.access.triageOverride = { _, _ in await gate.pass(); return .init(decision: .allowOnce, reason: "late") }
        let action = try await fixture.ask()
        try await fixture.eventually { gate.entered }
        await fixture.model.receive(AgentEvent(session: action.interaction.session, payload: .resolved(action.interaction.id)), from: fixture.connection)
        #expect(fixture.access.activeLiveTriage.isEmpty && fixture.access.heldNotificationTasks.isEmpty)
        gate.open = true
        try await Task.sleep(for: .milliseconds(50))
        #expect(await fixture.answers().isEmpty && fixture.model.notices.isEmpty && fixture.log.isEmpty)
        await fixture.remove()
    }

    @Test func aManualDecisionNeedsTheUserTheLiveModeAndAYellowRequest() async throws {
        let fixture = try await Fixture(), model = fixture.model
        try await fixture.prepare(.off)
        // Manual decisions work without autonomy.
        model.state.coordinatorAutonomyEnabled = false
        let action = try await fixture.ask(), red = try await fixture.ask("git reset --hard")
        fixture.turn(.user)
        for mode in [CoordinatorAccessMode.off, .trial] {
            model.state.coordinatorAccessMode = mode
            #expect(await fixture.decide(action, "allow_once").status == .refused)
        }
        model.state.coordinatorAccessMode = .live
        for trigger in [CoordinatorTurnTrigger.appInitiated, .autonomous(kind: .accessTriage, allowedChatIDs: ["a"])] {
            fixture.turn(trigger)
            #expect(await fixture.decide(action, "allow_once").status == .refused)
        }
        fixture.turn(.user)
        #expect(await fixture.decide(red, "allow_once").status == .refused)
        #expect(await fixture.decide(red, "deny").status == .refused)
        #expect(await fixture.decide(action, "allow_chat").status == .refused)
        #expect(await fixture.answers().isEmpty && fixture.log.isEmpty)

        #expect(await fixture.decide(action, "deny").status == .done)
        #expect(await fixture.decide(action, "deny").status == .refused)
        #expect(await fixture.decide(try await fixture.ask(), "allow_once").status == .done)
        #expect(await fixture.answers() == ["deny", "allowOnce"])
        #expect(fixture.log.map(\.kind) == [.accessManualDeny, .accessAllowOnce] && fixture.log.allSatisfy { $0.mode == .userRequested })
        #expect(Set(try await fixture.reasons()) == ["coordinatorManualDeny", "coordinatorAllowOnce"])
        #expect(model.pending.map(\.id) == [red.id])
        await fixture.remove()
    }
}
