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
        var liveSlots = 0
        var attempts: Int? = 0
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
                conditions: { .init(state: self.state, liveSlots: self.liveSlots, realAttempts: self.attempts) },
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
        #expect(await refusal { $0.state.coordinatorLaunchMandateEnabled = nil } == .mandateOff)
        #expect(await refusal { $0.state.coordinatorAutonomyEnabled = false } == .mandateOff)
        #expect(await refusal { $0.state.autonomyCircuitBreaker = .init(); $0.state.autonomyCircuitBreaker?.trip() } == .breakerOpen)
        #expect(await refusal { $0.state.autonomyCircuitBreaker = .init() } == nil)
        #expect(try await refusal { $0.state.autonomyCircuitBreaker = try JSONDecoder().decode(AutonomyCircuitBreaker.self, from: Data(#""damaged""#.utf8)) } == .breakerCorrupt)
        #expect(await refusal { $0.liveSlots = 1 } == nil)
        #expect(await refusal { $0.liveSlots = 2 } == .noFreeSlot)
        #expect(await refusal { $0.liveSlots = 2; $0.state.maxConcurrentAutonomousWorkers = 9 } == nil)
        #expect(await refusal { $0.liveSlots = 3; $0.state.maxConcurrentAutonomousWorkers = 9 } == .noFreeSlot)
        #expect(await refusal { $0.attempts = 1 } == nil)
        #expect(await refusal { $0.attempts = 2 } == .attemptsSpent)
        #expect(await refusal { $0.attempts = nil } == .attemptsSpent)
        for refusal in AutonomyLaunchGate.Refusal.allCases { #expect(refusal.localizedDescription(language: .russian) != refusal.localizedDescription(language: .english)) }
    }

    @Test func theCoordinatorAndTheQueueSpendSeparateBudgets() async {
        var coordinator = CoordinatorWakeupBudget(), queue = AutonomyQueueBudget()
        #expect((0..<50).count { _ in coordinator.consume(.taskLaunch, now: now) } == 6)
        #expect((0..<50).count { _ in queue.consume(now: now) } == 20)
        let app = ready()
        app.state.coordinatorWakeupBudget = coordinator
        #expect(await app.decide(.coordinator, pinned(developer), now: now).refusal == .budgetSpent)
        #expect(await app.decide(.coordinatorManagedAutoAdvance, pinned(developer), now: now).isAllowed)
        app.state.coordinatorWakeupBudget = nil; app.state.autonomyQueueBudget = queue
        #expect(await app.decide(.coordinator, pinned(developer), now: now).isAllowed)
        for entry in [AutonomyLaunchEntryPoint.coordinatorManagedAutoAdvance, .queueReconciler] { #expect(await app.decide(entry, pinned(developer), now: now).refusal == .budgetSpent) }

        var total = 20
        for hour in 1..<24 { total += (0..<50).count { _ in queue.consume(now: now.addingTimeInterval(Double(hour) * 3600)) } }
        #expect(total == 80 && queue.allows(now: now.addingTimeInterval(47 * 3600)))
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
        #expect(await app.decide(all, now: now).route?.agent == antigravity)
        #expect(await app.decide(all, order: [.claudeCode, .codex, .antigravity], now: now).route == all.allowedRoutes?[0])
        app.quota[antigravity] = .low(until: nil)
        #expect(await app.decide(all, now: now).route?.agent == codex)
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
        #expect([-1, 0, 1, 2, 3, 4, .max].map(AutonomyConcurrencyPolicy.clamp) == [1, 1, 1, 2, 3, 3, 3])
        var state = SavedState()
        #expect(state.resolvedMaxConcurrentAutonomousWorkers == 2)
        state.maxConcurrentAutonomousWorkers = 4
        #expect(state.maxConcurrentAutonomousWorkers == 3)
        for (stored, expected) in [(4, 3), (0, 1), (2, 2)] {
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
        func count(_ busy: Set<String>, fix: Bool = false, own: HandoffPlanRef? = nil) -> Int {
            AutonomyConcurrencyPolicy.liveSlotCount(state: state, busyChatIDs: busy, fixWorkerActive: fix, excluding: own)
        }
        #expect(count([]) == 0 && count(["user"]) == 0 && count(["user", "launched", "narrow", "fix"]) == 3)
        // A self-repair counts while it has no running chat, and not twice.
        #expect(count([], fix: true) == 1 && count(["fix"], fix: true) == 1)

        state.handoffPlanControls = ["p": HandoffPlanControl(stepLaunchStates: ["one": .launching, "two": .preparing, "three": .launched, "four": .uncertain]),
                                     "q": HandoffPlanControl(stepChatIDs: ["one": "narrow"], stepLaunchStates: ["one": .launching])]
        #expect(count([]) == 3)
        // The chats of two of the launches run already.
        #expect(count(["launched", "narrow"]) == 3)
        #expect(count(["launched", "narrow"], own: .init(planID: "P", stepID: "two")) == 2)
    }
}
