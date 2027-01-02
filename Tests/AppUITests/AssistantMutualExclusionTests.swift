import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// The assistant live on the project of `CoordinatorAutomationFixture`, with a clock, a boundary and a quota that the test sets.
@MainActor final class AssistantLiveFixture {
    static let base = String(repeating: "a", count: 40)
    let automation: CoordinatorAutomationFixture
    var model: WorkspaceModel { automation.model }
    var engine: AssistantEngine { model.assistantEngine }
    var ledger: AutonomyLedger { model.autonomyIntake.ledger }
    var project: UUID { automation.project.id }
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    var hasBoundary = true, hasQuota = true
    var inputs = 0, effects = 0, dispatched: [(subject: String, files: [String], isUrgent: Bool, worker: UUID)] = []
    var answer: @MainActor () throws -> String = { AssistantLiveFixture.json("record_briefing", ["summary": "All is well"]) }

    init(_ mode: AssistantMode = .live) async throws {
        automation = try await CoordinatorAutomationFixture()
        let id = project, list = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../" + AutonomyProtectedPaths.repositoryPath).standardizedFileURL
        model.coordinatorAutomation.clock = { [weak self] in self?.now ?? .distantPast }
        model.coordinatorAutomation.quotaOverride = { [weak self] _, _ in self?.hasQuota == true ? .allowed : .low(until: nil) }
        model.userActivityClock = UserActivityClock(now: { [weak self] in self?.now ?? .distantPast }, systemIdleSeconds: { 600 })
        model.state.coordinatorAutonomyEnabled = true
        model.state.idleTakeoverEnabledAt = now
        model.state.coordinatorLaunchMandateEnabled = true
        model.state.projects[0].autonomyMode = .branchOnly
        model.state.projects[0].autonomyAllowedProviders = [AgentID.claudeCode.rawValue]
        model.autonomyBacklogExecutor.hostProjectID = { id }
        model.autonomyBacklogExecutor.protectedPaths = { try AutonomyProtectedPaths(url: list) }
        engine.baseCommit = { _ in Self.base }
        engine.nonoAvailableOverride = { [weak self] in self?.hasBoundary ?? false }
        engine.investigator.investigateOverride = { [weak self] _, _ in
            guard let self else { throw CancellationError() }
            self.inputs += 1
            return try self.answer()
        }
        engine.dispatchFixOverride = { [weak self] subject, _, _, files, isUrgent, _ in
            let id = UUID()
            self?.dispatched.append((subject, files, isUrgent, id))
            return id
        }
        await model.setAssistantMode(mode, now: now)
    }
    func remove() async { await automation.remove() }

    static func json(_ action: String, _ fields: [String: Any] = [:]) -> String {
        let all: [String: Any] = ["action": action, "bucket": AssistantDecisionBucket.aReversible.rawValue, "refactorTriggers": [String](), "summary": "", "brief": "",
                                  "files": [String](), "itemKey": "", "contentHash": "", "status": "none", "optionIndex": 0, "useRecommendedDefault": false, "steps": [Any]()]
        return String(decoding: try! JSONSerialization.data(withJSONObject: all.merging(fields) { $1 }, options: [.sortedKeys]), as: UTF8.self)
    }
    static let fix = json("dispatch_bounded_fix", ["summary": "Repair it", "brief": "Use the cache", "files": ["Sources/App/Foo.swift"]])

    func episode(_ key: String, _ trigger: AssistantTriggerKind = .childChatCompleted, recovery: AssistantActionGate.Recovery? = nil) -> AssistantEngine.Episode {
        .init(episodeKey: key, projectID: project, trigger: trigger, occurredAt: now, title: "Episode " + key, recovery: recovery)
    }
    func run(_ key: String) async throws -> AssistantRunRecord? {
        try await ledger.assistantRuns(states: Set(AssistantRunState.allCases)).last { $0.episodeKey == key }
    }
    func state(_ key: String) async throws -> AssistantRunState? { try await run(key)?.state }
    func look() async { engine.reconcile(); await engine.settle() }
    /// One look of the sweep after `seconds`.
    func sweep(after seconds: TimeInterval) async {
        now += seconds
        await engine.refreshHealth()
        await look()
    }
    func degrade() async {
        hasBoundary = false
        await sweep(after: 0); await sweep(after: 60)
        #expect(!engine.isAssistantHealthy)
    }
    func isCardOpen(_ key: String) async throws -> Bool {
        await model.autonomyIntake.settle()
        return try await ledger.recentOverviewEvents().contains { $0.episodeKey == key && $0.resolvedAt == nil && $0.needsAttention }
    }
    /// The run of `key` has a card that waits for the user.
    func hasCard(_ key: String) async throws -> Bool {
        let run = try #require(try await run(key))
        return try await isCardOpen("assistant:" + run.id.uuidString)
    }
    /// Chat "a" waits for an answer since six minutes.
    func ask() throws -> String {
        let date = now
        try automation.change("a") {
            $0.launchedByCoordinator = true; $0.lastTurnOutcome = .completed; $0.lastTurnFailed = false; $0.updated = date
            $0.turnCheck = TurnCheck(checkedUpdatedAt: date, waits: true, summary: "Waiting", question: AgentTurnQuestion(text: "Which format?", context: "", options: []))
        }
        now += 360
        let chat = try #require(model.chat("a"))
        return AssistantEpisodeKey.idleQuestion(chatID: "a", turnFingerprint: CoordinatorWakeupRouter.fingerprint(chat))
    }
}

@Suite @MainActor struct AssistantMutualExclusionTests {
    // MARK: Ownership and health

    @Test func onlyTheLiveHealthyAssistantOwnsAnEnabledProject() async throws {
        #expect(SavedState().resolvedAssistantMode == .off)
        let fixture = try await AssistantLiveFixture(.shadow), model = fixture.model, id = fixture.project
        #expect(!model.assistantOwnsProject(id))
        await model.setAssistantMode(.live, now: fixture.now)
        #expect(model.assistantOwnsProject(id) && !model.assistantOwnsProject(nil) && !model.assistantOwnsProject(UUID()))
        model.state.projects[0].removed = true
        #expect(!model.assistantOwnsProject(id))
        model.state.projects[0].removed = nil
        model.state.assistantEnabledProjects = []
        #expect(!model.assistantOwnsProject(id))
        model.state.assistantEnabledProjects = [id]
        await fixture.degrade()
        #expect(!model.assistantOwnsProject(id))
        #expect(try await fixture.isCardOpen(AssistantEpisodeKey.degradedCard))
        await model.setAssistantMode(.off, now: fixture.now)
        #expect(try await !fixture.isCardOpen(AssistantEpisodeKey.degradedCard))
        #expect(!model.assistantOwnsProject(id) && fixture.engine.isAssistantHealthy)
        await fixture.remove()
    }

    // MARK: Several projects

    /// `switchboard`, an own project and a client's one, all with the assistant on.
    private func threeProjects(_ fixture: AssistantLiveFixture) async -> (switchboard: UUID, own: UUID, client: UUID) {
        func add(_ name: String, _ boundary: ProjectDeliveryBoundary) -> UUID {
            var project = Project(path: fixture.automation.root.appendingPathComponent(name).path)
            project.autonomyMode = .branchOnly; project.autonomyAllowedProviders = [AgentID.claudeCode.rawValue]; project.deliveryBoundary = boundary
            fixture.model.state.projects.append(project)
            return project.id
        }
        let own = add("Own", .own), client = add("Client", .client)
        #expect(!fixture.model.assistantOwnsProject(own) && !fixture.model.assistantOwnsProject(client), "Nobody chose them yet")
        for id in [own, client] { await fixture.model.setAssistantProjectEnabled(projectID: id, enabled: true) }
        return (fixture.project, own, client)
    }
    private func episode(_ fixture: AssistantLiveFixture, _ key: String, _ project: UUID) -> AssistantEngine.Episode {
        .init(episodeKey: key, projectID: project, trigger: .childChatCompleted, occurredAt: fixture.now, title: "Episode " + key)
    }

    @Test(.tags(.critical)) func threeProjectsShareTheAssistantAndNothingElse() async throws {
        let fixture = try await AssistantLiveFixture(), model = fixture.model, engine = fixture.engine, executor = model.autonomyBacklogExecutor
        let (switchboard, own, client) = await threeProjects(fixture), all = ["switchboard": switchboard, "own": own, "client": client]
        #expect(all.values.allSatisfy(model.assistantOwnsProject) && model.state.resolvedAssistantEnabledProjects == Set(all.values))
        await model.setAssistantProjectEnabled(projectID: UUID(), enabled: true)
        #expect(model.state.resolvedAssistantEnabledProjects.count == 3)

        // Isolation: a scope reads its own project only, and the investigator refuses a project that is not enabled.
        for id in all.values {
            let project = try #require(model.project(id)), scope = try #require(HostGitReadOnlyHandler.scope(for: project, enabledProjects: model.state.resolvedAssistantEnabledProjects))
            for other in all.values where other != id {
                await #expect(throws: HostGitReadOnlyHandler.Refusal.foreignProject) { try await HostGitReadOnlyHandler.run(.init(projectID: other, operation: .status), scope: scope) }
            }
        }
        let stranger = Project(path: fixture.automation.root.appendingPathComponent("Stranger").path)
        model.state.projects.append(stranger)
        guard case .unavailable = await engine.investigator.investigate("{}", project: stranger) else { Issue.record("investigated"); return }
        #expect(await !engine.enqueue(episode(fixture, "stranger", stranger.id)) && fixture.inputs == 0)

        // Delivery: the mode is the same, and only the client's project stays on its branches.
        for index in model.state.projects.indices { model.state.projects[index].autonomyMode = .fullCycle }
        #expect(executor.wantsFullCycle(switchboard) && !executor.wantsFullCycle(client))
        executor.hostProjectID = { client }
        #expect(!executor.wantsFullCycle(client))
        executor.hostProjectID = { switchboard }
        for index in model.state.projects.indices { model.state.projects[index].autonomyMode = .branchOnly }

        // Each project has a plan that waits for the user, an episode that waits for quota, and a finished branch that the assistant decided.
        fixture.answer = {
            AssistantLiveFixture.json("propose_refactor_plan_for_signoff", [
                "bucket": AssistantDecisionBucket.bRefactorPlan.rawValue, "refactorTriggers": [AssistantRefactorTrigger.b1StorageOrWire.rawValue], "summary": "Split it",
                "steps": [["title": "One", "instructions": "Split the store", "files": ["Sources/App/Foo.swift"]]]])
        }
        var plans: [String: AssistantRefactorPlan] = [:], branches: [String: UUID] = [:]
        for (name, id) in all {
            #expect(await engine.enqueue(episode(fixture, name + "-plan", id)))
            await engine.settle()
            let run = try #require(try await fixture.run(name + "-plan"))
            #expect(run.state == .waitingUserPlan && run.projectID == id, "\(name)")
            plans[name] = try JSONDecoder().decode(AssistantRefactorPlan.self, from: Data((run.intentJSON ?? "").utf8))
        }
        #expect(plans["client"]?.deliveryBoundary == .client && plans["own"]?.deliveryBoundary == .own && plans["switchboard"]?.deliveryBoundary == .own)
        fixture.hasQuota = false
        for (name, id) in all {
            #expect(await engine.enqueue(episode(fixture, name + "-wait", id)))
            await engine.settle()
            #expect(try await fixture.state(name + "-wait") == .quotaWait, "\(name)")
            try await fixture.ledger.upsertBacklogWorkItem(.init(itemKey: name, projectID: id, source: "local", section: nil, title: name, contentHash: "h", backlogStatus: .ready,
                                                                 statusProvenance: .assistantReversible, spec: .init(summary: name, predictedFiles: ["A.swift"]), updatedAt: fixture.now))
            var run = AutonomyBacklogRun(itemKey: name, projectID: id, contentHash: "h", state: .branchReady, baseBranch: "main", baseSHA: AssistantLiveFixture.base, createdAt: fixture.now)
            run.isAssistantReversible = true; run.deliveryMode = .fullCycle
            #expect(try await fixture.ledger.claimBacklogRun(run, allowAssistantReversible: true) == .claimed)
            branches[name] = run.runID
        }

        // Only the own project leaves, and the older routers get it back.
        await model.setAssistantProjectEnabled(projectID: own, enabled: false)
        await engine.settle()
        for (name, id) in all {
            let isOff = name == "own", branchID = try #require(branches[name]), branch = try #require(try await fixture.ledger.backlogRun(branchID)), plan = try #require(try await fixture.run(name + "-plan"))
            #expect(model.assistantOwnsProject(id) != isOff, "\(name)")
            #expect(plan.state == (isOff ? .cancelled : .waitingUserPlan), "\(name)")
            #expect(try await fixture.state(name + "-wait") == (isOff ? .cancelled : .quotaWait), "\(name)")
            #expect(branch.state == .branchReady && branch.deliveryMode == (isOff ? .branchOnly : .fullCycle) && branch.autoReadyManualReview == (isOff ? true : nil), "\(name)")
            #expect(executor.isAssistantReversibleAllowed(projectID: id) != isOff, "\(name)")
            #expect(try await fixture.isCardOpen("assistant-plan:" + plan.id.uuidString) != isOff, "\(name)")
            #expect(await model.claimEpisodeForLegacy(name + "-wait") == isOff, "\(name)")
        }
        #expect(model.state.resolvedAssistantMode == .live && engine.isAssistantHealthy)
        #expect(await !engine.enqueue(episode(fixture, "own-new", own)))
        #expect(await executor.withdrawUnpublishedAssistantReversibleRuns(projectID: own) == 0)
        await fixture.remove()
    }

    @Test func aProjectThatLeavesFreesTheSlotForTheOthers() async throws {
        let fixture = try await AssistantLiveFixture(), model = fixture.model, engine = fixture.engine
        let (switchboard, own, _) = await threeProjects(fixture)
        var asked: [UUID] = []
        engine.investigator.investigateOverride = { _, project in
            asked.append(project)
            if project == own { try await Task.sleep(for: .seconds(60)) }
            return AssistantLiveFixture.json("record_briefing", ["summary": "Fine"])
        }
        #expect(await engine.enqueue(episode(fixture, "own", own)))
        try await fixture.automation.eventually { asked == [own] }
        #expect(await engine.enqueue(episode(fixture, "switchboard", switchboard)))
        await model.setAssistantProjectEnabled(projectID: own, enabled: false)
        try await fixture.automation.eventually { asked == [own, switchboard] }
        await engine.settle()
        #expect(try await fixture.state("own") == .cancelled)
        #expect(try await fixture.state("switchboard") == .completed)
        #expect(engine.isAssistantHealthy)
        #expect(await model.claimEpisodeForLegacy("own"))
        await fixture.remove()
    }

    @Test func aFlappingBoundaryDoesNotMoveTheProjectBackAndForth() async throws {
        let fixture = try await AssistantLiveFixture(), engine = fixture.engine
        fixture.hasBoundary = false
        await fixture.sweep(after: 0); await fixture.sweep(after: 30)
        #expect(engine.isAssistantHealthy)
        fixture.hasBoundary = true
        await fixture.sweep(after: 10)
        fixture.hasBoundary = false
        await fixture.sweep(after: 10); await fixture.sweep(after: 59)
        #expect(engine.isAssistantHealthy)
        #expect(try await !fixture.isCardOpen(AssistantEpisodeKey.degradedCard))
        await fixture.sweep(after: 1)
        #expect(!engine.isAssistantHealthy)
        #expect(try await fixture.isCardOpen(AssistantEpisodeKey.degradedCard))
        #expect(await !engine.enqueue(fixture.episode("refused")))

        fixture.hasBoundary = true
        await fixture.sweep(after: 1); await fixture.sweep(after: 299)
        #expect(!engine.isAssistantHealthy)
        // One miss starts the quiet window again.
        fixture.hasBoundary = false
        await fixture.sweep(after: 0)
        fixture.hasBoundary = true
        await fixture.sweep(after: 1); await fixture.sweep(after: 299)
        #expect(!engine.isAssistantHealthy)
        await fixture.sweep(after: 1)
        #expect(engine.isAssistantHealthy)
        #expect(try await !fixture.isCardOpen(AssistantEpisodeKey.degradedCard))
        await fixture.remove()
    }

    @Test func threeFailedRunsInARowGiveTheWorkBack() async throws {
        let fixture = try await AssistantLiveFixture(), engine = fixture.engine, model = fixture.model
        struct Broken: Error {}
        func attempt(_ key: String, fails: Bool) async {
            fixture.answer = { if fails { throw Broken() }; return AssistantLiveFixture.json("record_briefing", ["summary": "Fine"]) }
            #expect(await engine.enqueue(fixture.episode(key)))
            await engine.settle()
        }
        await attempt("1", fails: true); await attempt("2", fails: true); await attempt("3", fails: false)
        await attempt("4", fails: true); await attempt("5", fails: true)
        #expect(engine.isAssistantHealthy)
        await attempt("6", fails: true)
        #expect(!engine.isAssistantHealthy && !model.assistantOwnsProject(fixture.project))
        #expect(try await fixture.isCardOpen(AssistantEpisodeKey.degradedCard))
        #expect(try await fixture.state("5") == .escalated)
        #expect(try await fixture.state("6") == .cancelled)
        // The older routers may take the last one, and nothing that the assistant finished or told the user about.
        #expect(await model.claimEpisodeForLegacy("6"))
        for key in ["3", "5"] { #expect(await !model.claimEpisodeForLegacy(key), "\(key)") }
        await fixture.remove()
    }

    // MARK: One owner for an episode

    @Test func anEpisodeHasOneOwnerAcrossFlapping() async throws {
        let fixture = try await AssistantLiveFixture(), engine = fixture.engine, model = fixture.model
        #expect(await engine.enqueue(fixture.episode("done")))
        await engine.settle()
        #expect(try await fixture.ledger.sharedEpisodeOwner("done") == .assistant)
        await fixture.degrade()
        #expect(await !model.claimEpisodeForLegacy("done"))
        #expect(await model.claimEpisodeForLegacy("legacy"))
        // The same router may look at its own episode again.
        #expect(await model.claimEpisodeForLegacy("legacy"))
        fixture.hasBoundary = true
        await fixture.sweep(after: 1); await fixture.sweep(after: 300)
        #expect(engine.isAssistantHealthy)
        #expect(await !engine.enqueue(fixture.episode("legacy")))
        #expect(await !engine.enqueue(fixture.episode("done")))
        #expect(fixture.inputs == 1)
        await fixture.remove()
    }

    @Test func aShadowRunHoldsNobodyBack() async throws {
        let fixture = try await AssistantLiveFixture(.shadow)
        #expect(await fixture.engine.enqueue(fixture.episode("e")))
        await fixture.engine.settle()
        #expect(try await fixture.state("e") == .completed)
        #expect(try await fixture.ledger.sharedEpisodeOwner("e") == nil)
        #expect(await fixture.model.claimEpisodeForLegacy("e"))
        await fixture.remove()
    }

    /// The shadow assistant sees what the live one would get, and every older router still does its work.
    @Test(.tags(.critical)) func aShadowAssistantSeesEverythingBesideTheOlderRouters() async throws {
        let fixture = try await AssistantLiveFixture(.shadow), model = fixture.model, engine = fixture.engine, project = fixture.project
        #expect(model.assistantObservesProject(project) && !model.assistantOwnsProject(project))
        #expect(!model.assistantObservesProject(nil) && !model.assistantObservesProject(UUID()))
        func expectShadowRun(_ key: String, _ trigger: AssistantTriggerKind) async throws {
            await engine.settle()
            let run = try await fixture.run(key)
            #expect(run?.mode == .shadow && run?.trigger == trigger.rawValue && run?.state == .completed, "\(trigger)")
            #expect(!engine.isHeld(key), "\(trigger)")
        }

        var answered = 0
        model.wakeups.takeoverGenerationOverride = { _, _ in answered += 1; return .init(action: .escalateToDecisions, optionIndex: nil, escalationReason: nil, explanation: "") }
        let question = try fixture.ask()
        model.wakeups.reconcileIdleTakeovers(); model.wakeups.reconcileIdleTakeovers()
        #expect(!engine.isHeld(question))
        await model.wakeups.finished()
        try await expectShadowRun(question, .idleQuestion)
        #expect(answered == 1 && fixture.inputs == 1)
        #expect(try await fixture.ledger.sharedEpisodeOwner(question) == .legacy)

        var woken = 0
        model.wakeups.generationOverride = { _, _ in woken += 1; return .init(action: .noAction, stepStatus: .unknown, parkReason: nil, explanation: "") }
        try fixture.automation.change("b") { $0.launchedByCoordinator = true; $0.lastTurnOutcome = .failed; $0.lastTurnFailed = true; $0.updated = fixture.now }
        #expect(await model.wakeups.wake(.stallRecoveryFailed, chatID: "b"))
        await model.wakeups.finished()
        let failed = try #require(model.chat("b"))
        try await expectShadowRun(AssistantEpisodeKey.chatWakeup(chatID: "b", turnFingerprint: CoordinatorWakeupRouter.fingerprint(failed)), .healthSweep)
        #expect(woken == 1)

        var diagnosed = 0
        model.state.autonomySelfHealingMode = .live
        model.autonomyTriage.generationOverride = { _, _ in diagnosed += 1; return .init(action: .quarantine, rootCause: "unknown") }
        let now = fixture.now
        let incident = try #require(await model.autonomyIntake.commit { try await $0.record(.init(kind: .verificationFailed, severity: .p2, code: "calm", projectID: project, detail: "calm"), now: now) })
        model.reconcileAutonomyTriage()
        try await fixture.automation.eventually { diagnosed == 1 && model.autonomyTriage.task == nil }
        try await expectShadowRun(AssistantEpisodeKey.incident(incidentID: incident.id), .healthSweep)

        let item = BacklogHostItem(source: "local", title: "Cache the list", details: "text", readiness: "raw", itemKey: String(repeating: "b", count: 64), contentHash: String(repeating: "c", count: 64))
        let runtime = model.autonomyBacklogGrooming
        runtime.listOverride = { _ in .init(items: [item]) }
        runtime.protectedPathsOverride = { try AutonomyProtectedPaths.universal(extraPatterns: []) }
        model.reconcileAutonomyBacklogGrooming()
        try await fixture.automation.eventually { runtime.isSettled }
        let raw = AssistantEpisodeKey.backlogItem(itemKey: item.itemKey, contentHash: item.contentHash)
        try await expectShadowRun(raw, .backlogItem)
        #expect(await model.claimEpisodeForLegacy(raw))

        var worker = AutonomyBacklogRun(itemKey: "stopped", projectID: project, contentHash: "h", state: .quarantined, baseBranch: "main", baseSHA: AssistantLiveFixture.base, createdAt: now)
        worker.quarantineReason = .testsFailed
        await engine.handleQuarantinedBacklogRun(worker)
        try await expectShadowRun(AssistantEpisodeKey.backlogQuarantine(runID: worker.runID), .backlogQuarantine)
        #expect(fixture.effects == 0 && fixture.dispatched.isEmpty)
        await fixture.remove()
    }

    @Test func whatTheShadowSawIsOfferedAgainToTheLiveAssistant() async throws {
        let fixture = try await AssistantLiveFixture(.shadow), model = fixture.model, engine = fixture.engine
        engine.offer(fixture.episode("seen")); engine.offer(fixture.episode("seen"))
        await engine.settle()
        #expect(fixture.inputs == 1)
        // This one is still open when the mode changes.
        fixture.hasQuota = false
        engine.offer(fixture.episode("open"))
        await engine.settle()
        #expect(try await fixture.state("open") == .quotaWait)
        await model.setAssistantMode(.live, now: fixture.now)
        fixture.hasQuota = true
        engine.offer(fixture.episode("seen")); engine.offer(fixture.episode("open"))
        await engine.settle()
        #expect(try await fixture.run("seen")?.mode == .live)
        await fixture.look()
        #expect(try await fixture.state("open") == .completed)
        engine.offer(fixture.episode("open"))
        await engine.settle()
        #expect(try await fixture.run("open")?.mode == .live)
        #expect(try await fixture.ledger.sharedEpisodeOwner("open") == .assistant)
        await fixture.remove()
    }

    /// The ledger keeps what the live assistant did, and that must not stop the older router from going on to the next incident.
    @Test func anIncidentOfTheFormerLiveAssistantDoesNotBlockTheNextOne() async throws {
        let fixture = try await AssistantLiveFixture(.shadow), model = fixture.model, project = fixture.project, now = fixture.now
        func record(_ code: String, _ severity: AutonomySeverity) async throws -> AutonomyIncident {
            try #require(await model.autonomyIntake.commit { try await $0.record(.init(kind: .verificationFailed, severity: severity, code: code, projectID: project, detail: code), now: now) })
        }
        model.state.autonomySelfHealingMode = .live
        var diagnosed = 0
        model.autonomyTriage.generationOverride = { _, _ in diagnosed += 1; return .init(action: .quarantine, rootCause: "unknown") }
        // A recorded incident is looked at right away, so the switch stays off until both are there.
        model.state.coordinatorAutonomyEnabled = false
        let old = try await record("old", .p1), key = AssistantEpisodeKey.incident(incidentID: old.id)
        #expect(await model.autonomyIntake.commit { try await $0.claimSharedEpisode(key, owner: .assistant, now: now) } == true)
        _ = try await record("next", .p2)
        model.state.coordinatorAutonomyEnabled = true
        model.reconcileAutonomyTriage()
        // The first look may end with a retry; the next event goes on.
        try await fixture.automation.eventually { model.autonomyTriage.task == nil }
        model.reconcileAutonomyTriage()
        try await fixture.automation.eventually { diagnosed == 1 && model.autonomyTriage.task == nil }
        #expect(!fixture.engine.isHeld(key) && fixture.engine.isTaken(key))
        await fixture.remove()
    }

    @Test func anIdleQuestionGoesToTheAssistantOrToTheRouter() async throws {
        let fixture = try await AssistantLiveFixture(), model = fixture.model
        var asked = 0
        model.wakeups.takeoverGenerationOverride = { _, _ in asked += 1; return .init(action: .escalateToDecisions, optionIndex: nil, escalationReason: nil, explanation: "") }
        let first = try fixture.ask()
        model.wakeups.reconcileIdleTakeovers(); model.wakeups.reconcileIdleTakeovers()
        await fixture.engine.settle(); await model.wakeups.finished()
        #expect(asked == 0 && fixture.inputs == 1)
        #expect(try await fixture.ledger.sharedEpisodeOwner(first) == .assistant)

        await fixture.degrade()
        model.wakeups.reconcileIdleTakeovers()
        await model.wakeups.finished()
        #expect(asked == 0)
        let second = try fixture.ask()
        model.wakeups.reconcileIdleTakeovers()
        await model.wakeups.finished()
        #expect(asked == 1 && fixture.inputs == 1)
        #expect(try await fixture.ledger.sharedEpisodeOwner(second) == .legacy)
        await fixture.remove()
    }

    @Test func aFailedChatOfAnotherProjectStaysWithTheRouter() async throws {
        let fixture = try await AssistantLiveFixture(), model = fixture.model
        var other = Project(path: fixture.automation.root.appendingPathComponent("Other").path)
        other.autonomyMode = .branchOnly; other.autonomyAllowedProviders = [AgentID.claudeCode.rawValue]
        model.state.projects.append(other)
        let otherID = other.id
        for (chat, project) in [("a", fixture.project), ("b", otherID)] {
            try fixture.automation.change(chat) { $0.projectID = project; $0.launchedByCoordinator = true; $0.lastTurnOutcome = .failed; $0.lastTurnFailed = true; $0.updated = fixture.now }
        }
        var asked = 0
        model.wakeups.generationOverride = { _, _ in asked += 1; return .init(action: .noAction, stepStatus: .unknown, parkReason: nil, explanation: "") }
        #expect(await model.wakeups.wake(.stallRecoveryFailed, chatID: "a"))
        #expect(await model.wakeups.wake(.stallRecoveryFailed, chatID: "b"))
        await fixture.engine.settle(); await model.wakeups.finished()
        func key(_ id: String) throws -> String {
            let chat = try #require(model.chat(id))
            return AssistantEpisodeKey.chatWakeup(chatID: id, turnFingerprint: CoordinatorWakeupRouter.fingerprint(chat))
        }
        #expect(asked == 1 && fixture.inputs == 1)
        #expect(try await fixture.ledger.sharedEpisodeOwner(key("a")) == .assistant)
        #expect(try await fixture.ledger.sharedEpisodeOwner(key("b")) == .legacy)
        await fixture.remove()
    }

    @Test func anIncidentIsDiagnosedOnce() async throws {
        let fixture = try await AssistantLiveFixture(), model = fixture.model, project = fixture.project
        model.state.autonomySelfHealingMode = .live
        var diagnosed = 0
        model.autonomyTriage.generationOverride = { _, _ in diagnosed += 1; return .init(action: .quarantine, rootCause: "unknown") }
        func record(_ code: String, _ severity: AutonomySeverity) async throws -> AutonomyIncident {
            let now = fixture.now
            return try #require(await model.autonomyIntake.commit { try await $0.record(.init(kind: .verificationFailed, severity: severity, code: code, projectID: project, detail: code), now: now) })
        }
        let urgent = try await record("urgent", .p1), calm = try await record("calm", .p2)
        model.reconcileAutonomyTriage(); model.reconcileAutonomyTriage()
        await fixture.engine.settle()
        #expect(try await fixture.run(AssistantEpisodeKey.incident(incidentID: urgent.id))?.trigger == AssistantTriggerKind.urgentIncident.rawValue)
        #expect(try await fixture.run(AssistantEpisodeKey.incident(incidentID: calm.id))?.trigger == AssistantTriggerKind.healthSweep.rawValue)
        #expect(diagnosed == 0 && fixture.inputs == 2)
        await fixture.degrade()
        let late = try await record("late", .p2)
        model.reconcileAutonomyTriage()
        try await fixture.automation.eventually { diagnosed == 1 && model.autonomyTriage.task == nil }
        #expect(fixture.inputs == 2)
        #expect(try await fixture.ledger.sharedEpisodeOwner(AssistantEpisodeKey.incident(incidentID: late.id)) == .legacy)
        await fixture.remove()
    }

    @Test func aRawItemIsReadButNotGroomedTwice() async throws {
        let fixture = try await AssistantLiveFixture(), model = fixture.model, runtime = model.autonomyBacklogGrooming
        let item = BacklogHostItem(source: "local", title: "Cache the list", details: "text", readiness: "raw", itemKey: String(repeating: "b", count: 64), contentHash: String(repeating: "c", count: 64))
        runtime.listOverride = { _ in .init(items: [item]) }
        runtime.protectedPathsOverride = { try AutonomyProtectedPaths.universal(extraPatterns: []) }
        var groomed = 0
        runtime.generationOverride = { _, _ in groomed += 1; throw CancellationError() }
        model.reconcileAutonomyBacklogGrooming()
        try await fixture.automation.eventually { runtime.isSettled }
        await fixture.engine.settle()
        let key = AssistantEpisodeKey.backlogItem(itemKey: item.itemKey, contentHash: item.contentHash)
        #expect(try await fixture.ledger.backlogWorkItem(key: item.itemKey)?.title == item.title)
        #expect(try await fixture.run(key)?.trigger == AssistantTriggerKind.backlogItem.rawValue)
        #expect(groomed == 0)
        await fixture.degrade()
        try await fixture.automation.eventually { runtime.isSettled }
        #expect(groomed == 0)
        await fixture.remove()
    }

    // MARK: Release pool

    private func live(_ fixture: BatchPoolFixture, _ mode: AssistantMode = .live) {
        fixture.model.state.coordinatorAutonomyEnabled = true
        fixture.model.state.assistantMode = mode
        fixture.model.state.assistantEnabledProjects = [fixture.model.state.projects[0].id]
        fixture.pool.reconcile()
    }
    private func episodes(_ fixture: BatchPoolFixture) async throws -> [AssistantEngine.Episode] {
        await fixture.model.assistantEngine.settle()
        return try await fixture.model.autonomyIntake.ledger.assistantRuns(states: Set(AssistantRunState.allCases))
            .compactMap { try JSONDecoder().decode(AssistantEngine.Episode.self, from: Data(($0.intentJSON ?? "").utf8)) }
    }

    @Test func aFailedBranchGoesToTheAssistantAndNotToItsAuthor() async throws {
        for mode in [AssistantMode.live, .shadow, .off] {
            let fixture = try await BatchPoolFixture(), model = fixture.model, isLive = mode == .live
            if mode != .off { live(fixture, mode) }
            fixture.verifier.broken = ["Sources/App/Broken.swift"]; fixture.verifier.failureLog = "errSecInternalComponent: failed"
            let broken = try await fixture.park("Broken", ["Sources/App/Broken.swift": "?\n"]), good = try await fixture.park("Good", "Fine", "Well")
            try await fixture.look()
            try await fixture.eventually { try await fixture.status(broken) == .failed }
            try await fixture.eventually { fixture.pool.isSettled }
            let found = try await episodes(fixture), key = AssistantEpisodeKey.batchEntry(entryID: broken.entryID)
            #expect(found.map(\.episodeKey) == (mode == .off ? [] : [key]) && good.count == 3)
            if mode != .off { #expect(found.first?.recovery?.isCodesignFailure == true && found.first?.recovery?.previousAttemptSHA == broken.pinnedHeadSHA) }
            await model.autonomyIntake.settle()
            let card = try #require(try await model.autonomyIntake.ledger.recentOverviewEvents().first { $0.episodeKey == key })
            #expect(card.detail?.contains(isLive ? L10n.text("разбирает ассистент", "The assistant looks") : L10n.text("недоступен", "not available")) == true)
            await fixture.finish()
        }
    }

    @Test func aSuspectedBaseIsOneEpisode() async throws {
        let fixture = try await BatchPoolFixture()
        live(fixture)
        fixture.verifier.broken = ["Sources/App/A.swift", "Sources/App/B.swift", "Sources/App/C.swift"]
        let entries = try await fixture.park("A", "B", "C"), base = try await fixture.main()
        try await fixture.look()
        try await fixture.eventually { try await fixture.statuses(entries).allSatisfy { $0 == .needsAttention } }
        try await fixture.eventually { fixture.pool.isSettled }
        let found = try await episodes(fixture)
        #expect(found.map(\.episodeKey) == [AssistantEpisodeKey.batchBaseSuspect(baseSHA: base)])
        #expect(found.first?.recovery?.isBaseSuspect == true && found.first?.recovery?.isCodesignFailure == false)
        await fixture.finish()
    }

    @Test func aRollbackIsOneEpisodeAndStartsTheCleanDaysAgain() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model
        live(fixture)
        let entries = try await fixture.park("A", "B", "C")
        try await fixture.look()
        try await fixture.reach(.restartIssued)
        let release = try #require(fixture.pool.release)
        await fixture.pool.restartTakenBack(try #require(release.bootNonce), isBuildAtFault: true)
        #expect(try await fixture.statuses(entries).allSatisfy { $0 == .reverted })
        let found = try await episodes(fixture), recovery = found.first?.recovery
        #expect(found.map(\.episodeKey) == [AssistantEpisodeKey.batchReverted(releaseID: release.id)] && found.first?.trigger == .watchdogRollback)
        #expect(recovery?.isPostRollback == true && entries.contains { $0.pinnedHeadSHA == recovery?.previousAttemptSHA })
        #expect(model.state.assistantRampDisqualifiedAt != nil)
        await fixture.finish()
    }

    // MARK: Ramp

    @Test func sevenCleanDaysOfferHigherLimits() async throws {
        let fixture = try await AssistantLiveFixture(), model = fixture.model, day: TimeInterval = 86_400, card = AssistantEpisodeKey.rampLiftCard
        #expect(await fixture.engine.budget(.live)?.budget.reversibleDecisionsPerDay == 3)
        fixture.now += 7 * day - 1
        await fixture.look()
        #expect(try await !fixture.isCardOpen(card))
        fixture.now += 1
        await fixture.look()
        #expect(try await fixture.isCardOpen(card))
        let item = try #require(await model.assistantBriefing(now: fixture.now).trulyNeedsYou.first { $0.episodeKey == card })
        #expect(item.actions == ["raise_assistant_ramp", "dismiss"] && item.canDirectApprove)

        // A refusal for safety takes the offer back for seven more days.
        fixture.answer = { AssistantLiveFixture.json("dispatch_bounded_fix", ["summary": "s", "brief": "b", "files": ["AGENTS.md"]]) }
        #expect(await fixture.engine.enqueue(fixture.episode("red", .batchFailure, recovery: .init(subject: "s", attemptCount: 0, recursionDepth: 0, isSameFailureFingerprint: false, isCodesignFailure: false))))
        await fixture.engine.settle()
        #expect(model.state.assistantRampDisqualifiedAt == fixture.now && fixture.dispatched.isEmpty)
        #expect(try await !fixture.isCardOpen(card))
        fixture.now += 7 * day - 1
        await fixture.look()
        #expect(try await !fixture.isCardOpen(card))
        fixture.now += 1
        await fixture.look()
        #expect(try await fixture.isCardOpen(card))

        #expect(model.raiseAssistantRamp() && !model.raiseAssistantRamp())
        await fixture.look()
        #expect(try await !fixture.isCardOpen(card))
        let budget = await fixture.engine.budget(.live)?.budget
        #expect(budget?.reversibleDecisionsPerDay == 10 && budget?.nonUrgentFixesPerDay == 16)
        await model.setAssistantMode(.off, now: fixture.now)
        model.state.assistantRampRaised = nil
        #expect(!model.raiseAssistantRamp())
        await fixture.remove()
    }

    @Test func sixUrgentRepairsADayIgnoreTheRamp() async throws {
        let fixture = try await AssistantLiveFixture()
        fixture.answer = { AssistantLiveFixture.fix }
        for index in 1...7 {
            let recovery = AssistantActionGate.Recovery(subject: "s\(index)", attemptCount: 0, recursionDepth: 0, isSameFailureFingerprint: false, isCodesignFailure: false)
            #expect(await fixture.engine.enqueue(fixture.episode("p0-\(index)", .urgentIncident, recovery: recovery)))
            await fixture.engine.settle()
            #expect(try await fixture.state("p0-\(index)") == (index < 7 ? .waitingWorker : .escalated), "\(index)")
        }
        #expect(fixture.dispatched.count == 6 && fixture.dispatched.allSatisfy(\.isUrgent))
        await fixture.remove()
    }
}
