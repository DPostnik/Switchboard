import AgentContract
import Foundation
import Testing
@testable import ACPAdapter
@testable import AppCore

@MainActor struct AutonomyLaunchGateTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let claude = AgentConnectionID.appClaude, codex = AgentConnectionID.originalCodex
    private let antigravity = AgentConnectionID(agent: .antigravity, id: UUID())
    private let developer = AgentRoleCatalog.preset(AgentRoleID.developer), editor = AgentRoleCatalog.preset(AgentRoleID.editor)
    private let anyRole = AgentPermissionSupport(roleProfiles: true)
    /// As the Antigravity adapter declares itself under the external boundary.
    private let antigravitySupport = AgentPermissionSupport.acpPromptPolicy([.fileWrites, .shell, .network], enforcesAuditRoles: true)

    /// The app around the gate: a state that allows everything, which each test then limits.
    @MainActor private final class App {
        var state = SavedState()
        var liveSlots = 0, ceiling = AutonomyConcurrencyPolicy.limits.upperBound
        var attempts: Int? = 0
        var unknownLaunches: [AgentConnectionID: Int]? = [:]
        var access: [AgentConnectionID: AutonomyLaunchGate.RouteAccess] = [:]
        var quota: [AgentConnectionID: CoordinatorQuotaFloor.Decision] = [:]
        var refreshed: [AgentConnectionID] = []
        var onRefresh: ((App, AgentConnectionID) -> Void)?
        init() { state.coordinatorAutonomyEnabled = true; state.coordinatorLaunchMandateEnabled = true }

        func decide(_ step: HandoffPlanApprovedStep, order: [AgentID] = AutonomyQuotaRouter.defaultOrder, now: Date) async -> AutonomyLaunchGate.Decision {
            await decide(.queueReconciler, step, order: order, now: now)
        }
        func decide(_ entry: AutonomyLaunchEntryPoint, _ step: HandoffPlanApprovedStep, order: [AgentID] = AutonomyQuotaRouter.defaultOrder, now: Date) async -> AutonomyLaunchGate.Decision {
            await AutonomyLaunchGate.evaluate(
                entry, step: step, order: order, now: now,
                conditions: { .init(state: self.state, liveSlots: self.liveSlots, realAttempts: self.attempts, unknownQuotaLaunches: self.unknownLaunches,
                                    maxWorkerCeiling: self.ceiling) },
                access: { connection, _ in self.access[connection] }, quota: { connection, _ in self.quota[connection] ?? .unknown },
                refreshQuota: onRefresh.map { change in { connection, _ in
                    self.refreshed.append(connection)
                    await Task.yield()
                    change(self, connection)
                    return self.quota[connection] ?? .unknown
                } })
        }
    }
    private func access(_ role: AgentRole, boundary: Bool = true, permissions: AgentPermissionSupport? = nil) -> AutonomyLaunchGate.RouteAccess {
        .init(role: role, profile: role.profile(for: Project(path: "/tmp/gate")), runsUnderExternalBoundary: boundary, permissions: permissions ?? anyRole)
    }
    private func pinned(_ role: AgentRole, model: String? = nil, digest: Bool = true) -> HandoffPlanApprovedStep {
        .init(agent: claude, roleID: nil, effectiveRoleID: role.id, model: model, effort: nil,
              roleProfileDigest: digest ? HandoffPlanAutoAdvance.roleProfileDigest(for: role) : nil, digest: "")
    }
    private func routed(_ role: AgentRole, _ agents: [AgentConnectionID]) -> HandoffPlanApprovedStep {
        .init(agent: claude, roleID: nil, effectiveRoleID: role.id, model: nil, effort: nil, routingMode: .autoQuota,
              allowedRoutes: agents.map { .init(agent: $0, model: "m-" + $0.agent.rawValue, effort: "high", roleProfileDigest: HandoffPlanAutoAdvance.roleProfileDigest(for: role)) }, digest: "")
    }
    /// Every agent may run the role and has quota.
    private func ready(_ role: AgentRole? = nil) -> App {
        let app = App()
        for agent in [claude, codex, antigravity] { app.access[agent] = access(role ?? developer); app.quota[agent] = .allowed }
        return app
    }

    @Test func theUserIsNeverLimited() async {
        let app = App()
        app.state = SavedState(); app.state.autonomyCircuitBreaker = .init(); app.state.autonomyCircuitBreaker?.trip()
        app.liveSlots = 9; app.attempts = nil
        #expect(await app.decide(.manualUI, pinned(developer), now: now) == .allowed(nil))
        for entry in AutonomyLaunchEntryPoint.allCases where entry != .manualUI {
            let decision = await app.decide(entry, pinned(developer), now: now)
            #expect(decision.refusal == .mandateOff && decision.ledgerReason == AgentCapabilityRecord.Reason.autonomyLaunchGateRefused && decision.route == nil)
        }
    }

    @Test func everyLimitRefusesOnItsOwn() async throws {
        let step = pinned(developer, model: "m")
        let allowed = await ready().decide(step, now: now)
        #expect(allowed.isAllowed && allowed.ledgerReason == nil && allowed.route?.agent == claude && allowed.route?.model == "m")
        func refusal(_ change: (App) throws -> Void) async rethrows -> AutonomyLaunchGate.Refusal? {
            let app = ready(); try change(app); return await app.decide(step, now: now).refusal
        }
        #expect(await refusal { $0.state.coordinatorLaunchMandateEnabled = false } == .mandateOff)
        #expect(await refusal { $0.state.coordinatorLaunchMandateEnabled = nil } == nil)
        #expect(await refusal { $0.state.coordinatorAutonomyEnabled = false } == .mandateOff)
        #expect(await refusal { $0.state.autonomyCircuitBreaker = .init(); $0.state.autonomyCircuitBreaker?.trip() } == .breakerOpen)
        #expect(await refusal { $0.state.autonomyCircuitBreaker = .init() } == nil)
        #expect(try await refusal { $0.state.autonomyCircuitBreaker = try JSONDecoder().decode(AutonomyCircuitBreaker.self, from: Data(#""damaged""#.utf8)) } == .breakerCorrupt)
        #expect(await refusal { $0.liveSlots = 1 } == nil)
        #expect(await refusal { $0.liveSlots = 2 } == .noFreeSlot)
        #expect(await refusal { $0.liveSlots = 8; $0.state.maxConcurrentAutonomousWorkers = 9 } == nil)
        #expect(await refusal { $0.liveSlots = 9; $0.state.maxConcurrentAutonomousWorkers = 9 } == .noFreeSlot)
        #expect(await refusal { $0.liveSlots = 4; $0.state.maxConcurrentAutonomousWorkers = 9; $0.ceiling = 4 } == .noFreeSlot)
        #expect(await refusal { $0.attempts = 1 } == nil)
        #expect(await refusal { $0.attempts = 2 } == .attemptsSpent)
        #expect(await refusal { $0.attempts = nil } == .attemptsSpent)
        for refusal in AutonomyLaunchGate.Refusal.allCases { #expect(refusal.localizedDescription(language: .russian) != refusal.localizedDescription(language: .english)) }
    }

    @Test func theCoordinatorAndTheQueueSpendSeparateBudgets() async {
        var coordinator = CoordinatorWakeupBudget(), queue = AutonomyQueueBudget()
        #expect((0..<50).count { _ in coordinator.consume(.taskLaunch, now: now) } == 10)
        #expect((0..<50).count { _ in queue.consume(now: now) } == 30)
        let app = ready()
        app.state.coordinatorWakeupBudget = coordinator
        #expect(await app.decide(.coordinator, pinned(developer), now: now).refusal == .budgetSpent)
        #expect(await app.decide(.coordinatorManagedAutoAdvance, pinned(developer), now: now).isAllowed)
        app.state.coordinatorWakeupBudget = nil; app.state.autonomyQueueBudget = queue
        #expect(await app.decide(.coordinator, pinned(developer), now: now).isAllowed)
        for entry in [AutonomyLaunchEntryPoint.coordinatorManagedAutoAdvance, .queueReconciler] { #expect(await app.decide(entry, pinned(developer), now: now).refusal == .budgetSpent) }

        var total = 30, notices = 0
        for hour in 1..<24 {
            let time = now.addingTimeInterval(Double(hour) * 3600)
            total += (0..<50).count { _ in queue.consume(now: time) }
            notices += (0..<3).count { _ in queue.takeDailyLimitNotice(now: time) }
        }
        #expect(notices == 1)
        #expect(total == 300 && queue.allows(now: now.addingTimeInterval(47 * 3600)))
        #expect(try! JSONDecoder().decode(AutonomyQueueBudget.self, from: JSONEncoder().encode(queue)) == queue)
    }

    @Test func aRefusalSpendsNothing() async {
        let app = ready(); app.quota[claude] = .low(until: nil)
        for _ in 0..<5 { #expect(await app.decide(pinned(developer), now: now).refusal == .quotaLow) }
        #expect(app.attempts == 0 && app.state.autonomyQueueBudget == nil && app.state.coordinatorWakeupBudget == nil)
        app.quota[claude] = .allowed
        #expect(await app.decide(pinned(developer), now: now).isAllowed)
    }

    @Test func unknownAndLowQuotaStayClosedAfterOneQuietRefresh() async {
        let app = ready(), step = pinned(developer), reset = now.addingTimeInterval(500)
        app.unknownLaunches = [claude: 3]
        app.quota[claude] = .unknown
        #expect(await app.decide(step, now: now) == .refused(.quotaUnknown, resumeAfter: now.addingTimeInterval(300)))
        app.onRefresh = { _, _ in }
        #expect(await app.decide(step, now: now) == .refused(.quotaUnknown, resumeAfter: now.addingTimeInterval(300)))
        app.onRefresh = { app, agent in app.quota[agent] = .low(until: reset) }
        #expect(await app.decide(step, now: now) == .refused(.quotaLow, resumeAfter: reset))
        app.refreshed = []
        #expect(await app.decide(step, now: now).refusal == .quotaLow && app.refreshed.isEmpty)
        app.quota[claude] = .unknown
        app.onRefresh = { app, agent in app.quota[agent] = .allowed }
        #expect(await app.decide(step, now: now).isAllowed && app.refreshed == [claude])
    }

    @Test func whatChangesDuringTheRefreshCounts() async {
        func refusal(_ change: @escaping (App) -> Void) async -> AutonomyLaunchGate.Refusal? {
            let app = ready(); app.quota[claude] = .unknown
            app.onRefresh = { app, agent in app.quota[agent] = .allowed; change(app) }
            return await app.decide(pinned(developer), now: now).refusal
        }
        var wider = developer; wider.profile.connectors = .all
        #expect(await refusal { _ in } == nil)
        #expect(await refusal { $0.state.coordinatorAutonomyEnabled = false } == .mandateOff)
        #expect(await refusal { $0.liveSlots = 2 } == .noFreeSlot)
        #expect(await refusal { $0.access[claude] = access(wider) } == .roleChanged)
        #expect(await refusal { $0.access[claude]?.runsUnderExternalBoundary = false } == .noExternalBoundary)
    }

    @Test func aRouteIsCheckedAgainAtLaunch() async throws {
        var wider = developer; wider.profile.connectors = .all
        for step in [pinned(developer), routed(developer, [claude])] {
            func refusal(_ access: AutonomyLaunchGate.RouteAccess?) async -> AutonomyLaunchGate.Refusal? {
                let app = ready(); app.access[claude] = access; return await app.decide(step, now: now).refusal
            }
            #expect(await refusal(access(developer)) == nil)
            #expect(await refusal(nil) == .routeUnavailable)
            #expect(await refusal(access(wider)) == .roleChanged)
            #expect(await refusal(access(editor)) == .roleChanged)
            #expect(await refusal(access(developer, boundary: false)) == .noExternalBoundary)
            #expect(await refusal(access(developer, permissions: .init(roleProfiles: true, requires: [.fileWrites]))) == nil)
        }
        #expect(await ready().decide(routed(developer, []), now: now).refusal == .noApprovedRoute)
        // Approved before digests existed: the role ID still has to match.
        #expect(await ready().decide(pinned(developer, digest: false), now: now).isAllowed)
        #expect(await ready(editor).decide(pinned(developer, digest: false), now: now).refusal == .roleChanged)
        for id in [AgentRoleID.fullOperator, AgentRoleID.routineOperator] {
            let role = AgentRoleCatalog.preset(id)
            #expect(await ready(role).decide(pinned(role), now: now).refusal == .roleNotAllowed)
        }
    }

    @Test func aNarrowedStepIsBoundToItsBaseRoleAndProject() async throws {
        let role = try #require(AgentRoleCatalog.internalRole(AgentRoleID.autonomyNoSecrets))
        var project = Project(path: "/tmp/gate"); project.chatRoleID = AgentRoleID.developer; project.keychainItems = [.init(service: "service")]
        func access(base: String? = AgentRoleID.developer) -> AutonomyLaunchGate.RouteAccess {
            .init(role: role, baseRoleID: base, profile: role.profile(for: project), runsUnderExternalBoundary: true, permissions: anyRole)
        }
        func step(base: String? = AgentRoleID.developer, digest: String?) -> HandoffPlanApprovedStep {
            .init(agent: claude, roleID: role.id, effectiveRoleID: role.id, model: nil, effort: nil, roleProfileDigest: digest, baseRoleID: base, digest: "")
        }
        let digest = HandoffPlanAutoAdvance.roleProfileDigest(for: role, baseRoleID: AgentRoleID.developer, profile: role.profile(for: project))
        let app = ready(); app.access[claude] = access()
        #expect(await app.decide(step(digest: digest), now: now).route?.roleProfileDigest == digest)
        #expect(await app.decide(step(digest: nil), now: now).refusal == .roleChanged)
        #expect(await app.decide(step(base: AgentRoleID.editor, digest: digest), now: now).refusal == .roleChanged)
        app.access[claude] = access(base: nil)
        #expect(await app.decide(step(base: nil, digest: HandoffPlanAutoAdvance.roleProfileDigest(for: role)), now: now).refusal == .roleChanged)
        project.sandboxCommands = ["make"]; app.access[claude] = access()
        #expect(await app.decide(step(digest: digest), now: now).refusal == .roleChanged)
        // The project became an Operator one; even an approval of that state starts nothing.
        project.chatRoleID = AgentRoleID.fullOperator; app.access[claude] = access(base: AgentRoleID.fullOperator)
        let closed = HandoffPlanAutoAdvance.roleProfileDigest(for: role, baseRoleID: AgentRoleID.fullOperator, profile: role.profile(for: project))
        #expect(await app.decide(step(base: AgentRoleID.fullOperator, digest: closed), now: now).refusal == .roleNotAllowed)
    }

    @Test func automaticRoutingStaysInsideTheApprovedRoutes() async {
        let app = ready(), all = routed(developer, [claude, codex, antigravity])
        let saved: [AgentID] = [.antigravity, .codex, .claudeCode]
        #expect(await app.decide(all, now: now).route?.agent == claude)
        #expect(await app.decide(all, order: saved, now: now).route?.agent == antigravity)
        #expect(await app.decide(all, order: [.claudeCode, .codex, .antigravity], now: now).route == all.allowedRoutes?[0])
        app.quota[antigravity] = .low(until: nil)
        #expect(await app.decide(all, order: saved, now: now).route?.agent == codex)
        app.access[codex] = nil
        #expect(await app.decide(all, now: now).route?.agent == claude)
        app.quota[claude] = .low(until: now.addingTimeInterval(60))
        #expect(await app.decide(all, now: now) == .refused(.quotaLow, resumeAfter: now.addingTimeInterval(60)))
        // Quota elsewhere does not help.
        app.access[codex] = access(developer)
        #expect(await app.decide(routed(developer, [claude]), now: now).refusal == .quotaLow)
        // A pinned step never moves to another agent.
        #expect(await app.decide(pinned(developer, model: "m"), now: now).refusal == .quotaLow)
    }

    @Test func antigravityIsLeftOutForTheEditor() async {
        let app = ready(editor); app.access[antigravity] = access(editor, permissions: antigravitySupport)
        #expect(await app.decide(routed(editor, [antigravity, claude]), now: now).route?.agent == claude)
        #expect(await app.decide(routed(editor, [antigravity]), now: now).refusal == .permissionsUnmet)
        app.access[antigravity] = access(developer, permissions: antigravitySupport)
        #expect(await app.decide(routed(developer, [antigravity]), now: now).route?.agent == antigravity)
    }

    @Test func theWorkerLimitIsClampedInEveryStoredState() throws {
        #expect([-1, 0, 1, 2, 3, 4, .max].map { AutonomyConcurrencyPolicy.clamp($0) } == [1, 1, 1, 2, 3, 4, 12])
        #expect([-1, 4, 9].map { AutonomyConcurrencyPolicy.clamp($0, max: 4) } == [1, 4, 4])
        var state = SavedState()
        #expect(state.resolvedMaxConcurrentAutonomousWorkers == 2)
        state.maxConcurrentAutonomousWorkers = 40
        #expect(state.maxConcurrentAutonomousWorkers == 12 && state.resolvedMaxConcurrentAutonomousWorkers(clampedTo: 4) == 4)
        for (stored, expected) in [(40, 12), (0, 1), (2, 2)] {
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(SavedState())) as? [String: Any])
            json["maxConcurrentAutonomousWorkers"] = stored
            let loaded = try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: json))
            #expect(loaded.resolvedMaxConcurrentAutonomousWorkers == expected && loaded.autonomyQueueBudget == nil)
        }
    }

    @Test func liveSlotsCountEachWorkerOnce() {
        let project = UUID()
        func chat(_ id: String, coordinator: Bool = false, role: String? = nil, step: HandoffPlanRef? = nil) -> Chat {
            var chat = Chat(id: id, projectID: project, title: "", model: "")
            chat.launchedByCoordinator = coordinator ? true : nil; chat.roleID = role; chat.handoffPlanRef = step
            return chat
        }
        var state = SavedState()
        state.chats = [chat("user"), chat("idle", coordinator: true), chat("launched", coordinator: true, step: .init(planID: "p", stepID: "one")),
                       chat("narrow", role: AgentRoleID.autonomyNoSecrets), chat("fix", role: AgentRoleID.autonomyFixWorker)]
        func count(_ busy: Set<String>, own: HandoffPlanRef? = nil) -> Int {
            AutonomyConcurrencyPolicy.liveSlotCount(state: state, busyChatIDs: busy, excluding: own)
        }
        #expect(count([]) == 0 && count(["user"]) == 0 && count(["user", "launched", "narrow", "fix"]) == 3)

        state.handoffPlanControls = ["p": HandoffPlanControl(stepLaunchStates: ["one": .launching, "two": .preparing, "three": .launched, "four": .uncertain]),
                                     "q": HandoffPlanControl(stepChatIDs: ["one": "narrow"], stepLaunchStates: ["one": .launching])]
        #expect(count([]) == 3)
        // The chats of two of the launches run already.
        #expect(count(["launched", "narrow"]) == 3)
        #expect(count(["launched", "narrow"], own: .init(planID: "P", stepID: "two")) == 2)
    }

    // MARK: Backlog

    private func run(_ item: String, _ state: AutonomyBacklogExecutionState, chat: String? = nil) -> AutonomyBacklogRun {
        var run = AutonomyBacklogRun(itemKey: item, projectID: UUID(), contentHash: "h", state: state, baseBranch: "main", baseSHA: "b", createdAt: now)
        run.chatID = chat
        return run
    }

    @Test func fourKindsOfWorkShareTheSlots() {
        var state = SavedState()
        func chat(_ id: String, role: String? = nil, item: String? = nil) -> Chat {
            var chat = Chat(id: id, projectID: UUID(), title: "", model: ""); chat.roleID = role; chat.autonomyBacklogItemKey = item
            if role == nil { chat.launchedByCoordinator = true }
            return chat
        }
        state.chats = [chat("launched"), chat("worker", role: AgentRoleID.autonomyBacklogWorker, item: "a"), chat("new", role: AgentRoleID.autonomyBacklogWorker, item: "b")]
        state.handoffPlanControls = ["p": HandoffPlanControl(stepLaunchStates: ["one": .preparing])]
        func count(_ busy: Set<String>, _ runs: [AutonomyBacklogRun]) -> Int {
            AutonomyConcurrencyPolicy.liveSlotCount(state: state, busyChatIDs: busy, activeBacklogRuns: runs)
        }
        // A repair counts while its chat does not run, and not twice, also before the run knows its chat.
        let incident = AutonomyIncident(id: UUID(), fingerprint: "f", kind: .turnFailed, severity: .p1, state: .detected, code: "x", projectID: nil, chatID: nil, detail: nil, occurrences: 1,
                                        firstSeen: now, lastSeen: now, diagnosis: nil)
        var repair = AutonomyBacklogRun(incident: incident, projectID: UUID(), createdAt: now), fixer = chat("fix", role: AgentRoleID.autonomyFixWorker)
        repair.state = .running; fixer.autonomyIncidentID = incident.id
        state.chats.append(fixer)
        #expect(count(["launched"], [run("c", .verifying), repair]) == 4)
        #expect(count([], [repair]) == 2 && count(["fix"], [repair]) == 2)
        repair.chatID = "fix"
        #expect(count([], [repair]) == 2 && count(["fix"], [repair]) == 2)
        // One worker, seen as a chat and as a run; the run of `new` does not know its chat yet.
        #expect(count(["worker", "new"], [run("a", .running, chat: "worker"), run("b", .preparing)]) == 3)
        #expect(count([], [run("a", .running, chat: "worker")]) == 2)
        let twice = run("c", .evaluating)
        #expect(count([], [twice, twice]) == 2)
        // Waiting for the Mac, the evaluator's budget, quota or the user takes no slot, however many wait.
        for state in AutonomyBacklogExecutionState.allCases {
            let runs = (0..<5).map { run("i\($0)", state) }
            #expect(count([], runs) == ([.preparing, .running, .verifying, .evaluating].contains(state) ? 6 : 1), "\(state)")
        }
    }

    /// A Developer project whose backlog may be worked on.
    private var backlogProject: Project {
        var project = Project(path: "/tmp/gate"); project.chatRoleID = AgentRoleID.developer; project.autonomyMode = .branchOnly
        return project
    }
    private func workerAccess(_ project: Project, roleID: String = AgentRoleID.autonomyBacklogWorker, boundary: Bool = true, permissions: AgentPermissionSupport? = nil) throws -> AutonomyLaunchGate.RouteAccess {
        let role = try #require(AgentRoleCatalog.internalRole(roleID))
        return .init(role: role, baseRoleID: project.chatRoleID, profile: role.profile(for: project), runsUnderExternalBoundary: boundary, permissions: permissions ?? anyRole)
    }
    private func backlogApp(_ project: Project? = nil) throws -> App {
        let app = App()
        for agent in [claude, codex, antigravity] { app.access[agent] = try workerAccess(project ?? backlogProject); app.quota[agent] = .allowed }
        return app
    }
    private func decide(_ app: App, _ project: Project?, reserve: Bool = false, models: [AgentConnectionID: String]? = nil) async -> AutonomyLaunchGate.Decision {
        await AutonomyLaunchGate.evaluateBacklog(
            routes: [claude, codex, antigravity].compactMap { agent in (models ?? [claude: "c", codex: "x", antigravity: "g"])[agent].map { .init(agent: agent, model: $0, effort: "high") } },
            chatAgents: [.claudeCode, .codex, .antigravity], now: now, project: { project },
            conditions: { .init(state: app.state, liveSlots: app.liveSlots, realAttempts: app.attempts, reserveSlotForSeriousIncident: reserve, unknownQuotaLaunches: app.unknownLaunches) },
            access: { agent, _ in app.access[agent] }, quota: { agent, _ in app.quota[agent] ?? .unknown },
            refreshQuota: { agent, _ in
                app.refreshed.append(agent)
                await Task.yield()
                app.onRefresh?(app, agent)
                return app.quota[agent] ?? .unknown
            })
    }

    @Test func aBacklogItemPassesEveryLimitOfTheGate() async throws {
        let allowed = await decide(try backlogApp(), backlogProject)
        let access = try workerAccess(backlogProject)
        #expect(allowed.route == .init(agent: claude, model: "c", effort: "high", roleProfileDigest: HandoffPlanAutoAdvance.roleProfileDigest(
            for: access.role, baseRoleID: AgentRoleID.developer, profile: access.profile)))
        func refusal(_ project: Project? = nil, _ change: (App) throws -> Void) async throws -> AutonomyLaunchGate.Refusal? {
            let app = try backlogApp(); try change(app); return await decide(app, project ?? backlogProject).refusal
        }
        #expect(try await refusal { $0.state.coordinatorLaunchMandateEnabled = false } == .mandateOff)
        #expect(try await refusal { $0.state.coordinatorLaunchMandateEnabled = nil } == nil)
        #expect(try await refusal { $0.state.autonomyCircuitBreaker = .init(); $0.state.autonomyCircuitBreaker?.trip() } == .breakerOpen)
        #expect(try await refusal { $0.state.autonomyCircuitBreaker = try JSONDecoder().decode(AutonomyCircuitBreaker.self, from: Data(#""damaged""#.utf8)) } == .breakerCorrupt)
        #expect(try await refusal { $0.liveSlots = 2 } == .noFreeSlot)
        #expect(try await refusal { $0.attempts = 1 } == nil)
        #expect(try await refusal { $0.attempts = 2 } == .attemptsSpent)
        #expect(try await refusal { $0.attempts = nil } == .attemptsSpent)
        // The budget is the one of the plan queue.
        var spent = AutonomyQueueBudget(); for _ in 0..<30 { _ = spent.consume(now: now) }
        #expect(try await refusal { $0.state.autonomyQueueBudget = spent } == .budgetSpent)
        #expect(try await refusal { $0.access = [:] } == .routeUnavailable)
        #expect(try await refusal { app in for agent in app.access.keys { app.access[agent]?.runsUnderExternalBoundary = false } } == .noExternalBoundary)
        // Antigravity has no way to run the Editor's rights, so another agent takes the item, or none.
        var edited = backlogProject; edited.chatRoleID = AgentRoleID.editor
        let app = try backlogApp(edited); app.access[antigravity] = try workerAccess(edited, permissions: antigravitySupport)
        app.quota[claude] = .low(until: nil)
        #expect(await decide(app, edited).route?.agent == codex)
        #expect(await decide(app, edited, models: [antigravity: "g"]).refusal == .permissionsUnmet)
        // Another role than the worker's own, also a wider one, starts nothing.
        #expect(try await refusal { $0.access[claude] = self.access(developer) } == .roleNotAllowed)
        #expect(await decide(try backlogApp(), nil).refusal == .projectNotAutonomous)
        for mode in [ProjectAutonomyMode.off, .groomingOnly, .branchOnly, .fullCycle] {
            var project = backlogProject; project.autonomyMode = mode
            #expect(try await refusal(project) { _ in } == (mode >= .branchOnly ? nil : .projectNotAutonomous))
        }
        var removed = backlogProject; removed.removed = true
        #expect(try await refusal(removed) { _ in } == .projectNotAutonomous)
        for role in [AgentRoleID.fullOperator, AgentRoleID.reader] {
            var closed = backlogProject; closed.chatRoleID = role
            #expect(await decide(try backlogApp(closed), closed).refusal == .roleNotAllowed)
        }
    }

    @Test func theOfflineWorkerPassesTheGateOnlyWithABaseRoleAProfileAndABoundary() async throws {
        let offline = try workerAccess(backlogProject, roleID: AgentRoleID.autonomyBacklogWorkerOffline)
        func decision(_ access: AutonomyLaunchGate.RouteAccess, _ project: Project? = nil) async throws -> AutonomyLaunchGate.Decision {
            let app = try backlogApp(); for agent in app.access.keys { app.access[agent] = access }
            return await decide(app, project ?? backlogProject)
        }
        let digest = HandoffPlanAutoAdvance.roleProfileDigest(for: offline.role, baseRoleID: AgentRoleID.developer, profile: offline.profile)
        #expect(try await decision(offline).route == .init(agent: claude, model: "c", effort: "high", roleProfileDigest: digest))
        #expect(try workerAccess(backlogProject).digest != digest)

        var changed = offline; changed.baseRoleID = nil
        #expect(try await decision(changed).refusal == .roleNotAllowed)
        changed = offline; changed.profile = AgentRole.unreadableProfile
        #expect(try await decision(changed).refusal == .roleNotAllowed)
        changed = offline; changed.runsUnderExternalBoundary = false
        #expect(try await decision(changed).refusal == .noExternalBoundary)
        for base in [AgentRoleID.fullOperator, AgentRoleID.reader, AgentRoleID.routineOperator] {
            var closed = backlogProject; closed.chatRoleID = base
            #expect(try await decision(workerAccess(closed, roleID: AgentRoleID.autonomyBacklogWorkerOffline), closed).refusal == .roleNotAllowed, "\(base)")
        }
    }

    @Test func unknownLimitsAllowTheUserAndAFewOtherLaunches() async throws {
        let app = ready(), step = pinned(developer)
        app.quota[claude] = .unknown
        let unattended = [AutonomyLaunchEntryPoint.coordinatorManagedAutoAdvance, .queueReconciler]
        for used in 0..<3 {
            app.unknownLaunches = [claude: used, codex: 3]
            for entry in unattended {
                let decision = await app.decide(entry, step, now: now)
                #expect(decision.isAllowed && decision.hasUnknownQuota)
            }
        }
        func refusedWithoutTheUser() async {
            for entry in unattended { #expect(await app.decide(entry, step, now: now).refusal == .quotaUnknown) }
            let asked = await app.decide(.coordinator, step, now: now)
            #expect(asked.isAllowed && asked.hasUnknownQuota)
        }
        app.unknownLaunches = [claude: 3]; await refusedWithoutTheUser()
        app.unknownLaunches = nil; await refusedWithoutTheUser()
        app.unknownLaunches = [:]; app.state.unknownQuotaAllowUnattended = false; await refusedWithoutTheUser()
        app.quota[claude] = .low(until: nil)
        #expect(await app.decide(.coordinator, step, now: now).refusal == .quotaLow)

        // An agent with known quota comes before a preferred one without.
        app.state.unknownQuotaAllowUnattended = nil
        app.quota = [antigravity: .unknown, codex: .low(until: nil), claude: .allowed]
        let route = await app.decide(routed(developer, [antigravity, codex, claude]), now: now)
        #expect(route.route?.agent == claude && !route.hasUnknownQuota)
        app.quota[claude] = .low(until: nil)
        #expect(await app.decide(routed(developer, [antigravity, codex, claude]), now: now).route?.agent == antigravity)

        let backlog = try backlogApp()
        for agent in [claude, codex, antigravity] { backlog.quota[agent] = .unknown }
        let item = await decide(backlog, backlogProject)
        #expect(item.isAllowed && item.hasUnknownQuota)
        #expect(AutonomyUnknownQuotaPolicy.retry(since: now, now: now) == now.addingTimeInterval(300))
        #expect(AutonomyUnknownQuotaPolicy.retry(since: now.addingTimeInterval(-900), now: now) == now.addingTimeInterval(900))
        #expect(AutonomyUnknownQuotaPolicy.retry(since: now.addingTimeInterval(-90_000), now: now) == now.addingTimeInterval(3600))
    }

    @Test func aSeriousIncidentKeepsOneSlotFreeOfBacklogWork() async throws {
        let app = try backlogApp()
        for (maximum, live, expected) in [(1, 0, false), (2, 0, true), (2, 1, false), (3, 1, true), (3, 2, false)] {
            app.state.maxConcurrentAutonomousWorkers = maximum; app.liveSlots = live
            #expect(await decide(app, backlogProject, reserve: true).refusal == (expected ? nil : .noFreeSlot), "\(maximum) \(live)")
            #expect(await decide(app, backlogProject).isAllowed)
        }
        // Only backlog work yields; what the user asks the coordinator for may take one slot more.
        for entry in AutonomyLaunchEntryPoint.allCases where entry != .backlogExecutor {
            #expect(AutonomyConcurrencyPolicy.limit(1, for: entry, reserveSlotForSeriousIncident: true) == (entry == .coordinator ? 2 : 1))
        }
    }

    @Test func aBacklogItemStaysWithTheAllowedProvidersAndTheirQuota() async throws {
        var project = backlogProject; project.autonomyAllowedProviders = ["claude-code"]
        let app = try backlogApp()
        #expect(await decide(app, project).route?.agent == claude)
        app.quota[claude] = .low(until: now.addingTimeInterval(60))
        #expect(await decide(app, project) == .refused(.quotaLow, resumeAfter: now.addingTimeInterval(60)))
        for listed in [[], ["other"]] { project.autonomyAllowedProviders = listed; #expect(await decide(app, project).refusal == .noAllowedProvider) }
        #expect(await decide(app, backlogProject, models: [antigravity: ""]).refusal == .noAllowedProvider)

        // Unknown limits are asked for once and stay closed after the last launch without them.
        app.unknownLaunches = [codex: 3]
        project.autonomyAllowedProviders = ["codex"]; app.quota[codex] = .unknown
        #expect(await decide(app, project) == .refused(.quotaUnknown, resumeAfter: now.addingTimeInterval(300)) && app.refreshed == [codex])
        app.onRefresh = { app, agent in app.quota[agent] = .allowed }
        #expect(await decide(app, project).route?.agent == codex)
        app.quota[codex] = .unknown
        app.onRefresh = { app, agent in app.quota[agent] = .allowed; app.liveSlots = 2 }
        #expect(await decide(app, project).refusal == .noFreeSlot)

        let waits = Dictionary(grouping: AutonomyLaunchGate.Refusal.allCases, by: \.backlogWaitState)
        #expect(Set(waits.keys) == [nil, .queuedQuotaWait, .queuedCapacityWait])
        #expect(waits[.queuedQuotaWait] == [.quotaUnknown, .quotaLow] && waits[.queuedCapacityWait] == [.noFreeSlot, .budgetSpent])
    }
}
