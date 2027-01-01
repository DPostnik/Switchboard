import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// Autonomy, the Watchdog and the coordinator's agent on the web. What gives the app more power needs a confirmation of the direct
/// connection; what takes power away works as a plain command on both transports.
@MainActor private final class Fixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("remote-autonomy-\(UUID().uuidString)")
    let gemini = AgentIntegrationFactory.antigravityProfile.connection
    let agent: PlanModelTestAgent, claude = PlanModelTestAgent(connection: .appClaude, models: [])
    let model: WorkspaceModel, session = UUID()
    /// The web never gets a removed project.
    let shop: Project, blog: Project, removed: Project
    var shared: Set<String> { model.state.remoteProjectIDs }

    init() async throws {
        let root = root
        func project(_ name: String) throws -> Project {
            let folder = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return Project(path: folder.path)
        }
        shop = try project("Shop"); blog = try project("Blog")
        var gone = try project("Private")
        gone.removed = true
        removed = gone
        agent = PlanModelTestAgent(connection: gemini, models: [AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini", defaultEffort: "medium", efforts: ["medium"])])
        func registration(_ profile: AgentProfile, _ integration: PlanModelTestAgent) -> AgentRegistration {
            var profile = profile
            profile.installation = nil
            return AgentRegistration(profile: profile, integration: integration, home: root, generationHome: root, generationExecutable: nil)
        }
        model = WorkspaceModel(
            agents: [registration(AgentIntegrationFactory.antigravityProfile, agent), registration(AgentIntegrationFactory.claudeProfile, claude)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")), capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.worktrees = GitWorktrees(root: root.appendingPathComponent("worktrees"))
        model.autonomyBacklogExecutor.bootSettleDelay = .zero; model.autonomyBacklogExecutor.safetyInterval = .seconds(3600)
        model.state.projects = [shop, blog, removed]
        model.state.browserEnabled = false; model.state.defaultConnection = gemini
        await model.connect(gemini); await model.connect(.appClaude)
    }
    func finish() async {
        await model.stopCoordinatorAutomation(); model.stopTurnChecks(); model.stopAllTurnStallWatches()
        try? FileManager.default.removeItem(at: root)
    }

    func project(_ project: Project) -> Project { model.project(project.id) ?? project }
    func snapshot() async -> [RemoteProject] { await model.remoteSnapshot(projects: shared, useCache: false).projects }

    private var savedState: Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return try? encoder.encode(model.state)
    }

    // MARK: Commands

    /// Refused on both ways that a command can come, without a change of the saved state.
    func expectRefused(_ command: RemoteCommand, sourceLocation: SourceLocation = #_sourceLocation) async {
        let before = savedState
        for run in [model.executeRemote, model.executeDirectRemote] {
            do { _ = try await run(command); Issue.record("The command ran", sourceLocation: sourceLocation) }
            catch RemoteFailure.invalidCommand {} catch { Issue.record(error, sourceLocation: sourceLocation) }
        }
        #expect(savedState == before, sourceLocation: sourceLocation)
    }
    func command(_ control: RemoteControl, column: String) throws -> RemoteCommand {
        RemoteCommand(owner: "o", device: "d", project: shop.id.uuidString, chat: column, kind: RemoteCommand.controlKind,
                      text: String(decoding: try JSONEncoder().encode(control), as: UTF8.self))
    }
    func enable(_ enabled: Bool) throws -> RemoteCommand {
        try .setAutonomyEnabled(owner: "o", device: "d", project: shop.id.uuidString, enabled: enabled)
    }
    func mode(_ mode: ProjectAutonomyMode) throws -> RemoteCommand {
        try .setProjectAutonomyMode(owner: "o", device: "d", project: shop.id.uuidString, mode: mode)
    }
    func handOff(_ project: Project? = nil, all: Bool = false) throws -> RemoteCommand {
        try .handOffAutonomousTasks(owner: "o", device: "d", project: (project ?? shop).id.uuidString, allProjects: all)
    }

    // MARK: Direct confirmation

    func confirm(_ action: DirectDangerousAction, _ target: String) async -> Result<DirectConfirmResponse, DirectActionError> {
        await model.confirmDirectDangerousAction(.init(action: action.rawValue, target: target), sessionID: session)
    }
    /// Nil after success, otherwise the code of the refusal.
    func execute(_ action: DirectDangerousAction, _ target: String, _ token: String?, session other: UUID? = nil) async -> String? {
        switch await model.executeDirectDangerousAction(.init(action: action.rawValue, target: target, confirmationToken: token), sessionID: other ?? session) {
        case .success(let response): response.ok ? nil : "not ok"
        case .failure(let error): error.errorCode
        }
    }
    /// The action works only with its own token, once.
    func expectGated(_ action: DirectDangerousAction, _ target: String, changed: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let label = Comment(rawValue: action.rawValue)
        // The same action as a command, which is how Supabase carries it.
        await expectRefused(try command(RemoteControl(action: action.rawValue, input: target, confirmed: true, enabled: true), column: "x"), sourceLocation: sourceLocation)
        guard case .failure(.supabaseOrigin) = model.directConfirmationGate.consume(token: nil, origin: .supabase, action: action.rawValue, target: target) else {
            Issue.record(label, sourceLocation: sourceLocation); return
        }
        #expect(await execute(action, target, nil) == "confirmation_missing", label, sourceLocation: sourceLocation)

        let confirmed = try await confirm(action, target).get()
        #expect(confirmed.target == target && !confirmed.title.isEmpty && !confirmed.effect.isEmpty && confirmed.details?.isEmpty == false, label, sourceLocation: sourceLocation)
        let other: DirectDangerousAction = action == .installWatchdog ? .enableAutonomy : .installWatchdog
        #expect(await execute(other, target, confirmed.token) == "confirmation_mismatch", label, sourceLocation: sourceLocation)
        let second = try await confirm(action, target).get()
        #expect(await execute(action, target, second.token, session: UUID()) == "confirmation_mismatch", label, sourceLocation: sourceLocation)
        #expect(!changed(), label, sourceLocation: sourceLocation)

        let last = try await confirm(action, target).get()
        #expect(await execute(action, target, last.token) == nil, label, sourceLocation: sourceLocation)
        #expect(changed(), label, sourceLocation: sourceLocation)
        #expect(await execute(action, target, last.token) == "confirmation_reused", label, sourceLocation: sourceLocation)
    }

    // MARK: Tasks

    @discardableResult func seed(_ project: Project, _ title: String, _ change: (inout AutonomyBacklogRun) -> Void) async throws -> AutonomyBacklogRun {
        let ledger = model.autonomyIntake.ledger, now = Date()
        let key = AutonomyBacklogKey.itemKey(projectID: project.id, source: "local", section: nil, title: title), hash = AutonomyBacklogKey.contentHash(title: title, details: "")
        try await ledger.upsertBacklogWorkItem(.init(itemKey: key, projectID: project.id, source: "local", section: nil, title: title, contentHash: hash,
                                                     backlogStatus: .ready, statusProvenance: .userUI, phase: .groomed, updatedAt: now))
        var run = AutonomyBacklogRun(itemKey: key, projectID: project.id, contentHash: hash, state: .queued, baseBranch: "main", baseSHA: "abc1234", deliveryMode: .branchOnly, createdAt: now)
        #expect(try await ledger.claimBacklogRun(run) == .claimed)
        change(&run)
        #expect(try await ledger.updateBacklogRun(run, from: .queued, now: now))
        return run
    }
}

@Suite("RemoteAutonomyTests") @MainActor struct RemoteAutonomyTests {
    @Test(.tags(.critical)) func autonomyTurnsOnOnlyAfterADirectConfirmation() async throws {
        let fixture = try await Fixture(), model = fixture.model
        await fixture.expectRefused(try fixture.enable(true))
        try await fixture.expectGated(.enableAutonomy, "autonomy") { model.state.isCoordinatorAutonomyEnabled }
        #expect(model.state.coordinatorMayLaunch, "Launches are on by default")
        guard case .failure(let already) = await fixture.confirm(.enableAutonomy, "autonomy"), case .failure(let invalid) = await fixture.confirm(.enableAutonomy, "x") else {
            Issue.record("confirmed"); return
        }
        #expect(already.errorCode == "already_set" && invalid.errorCode == "invalid_target")
        await fixture.finish()
    }

    @Test(.tags(.critical)) func aPauseIsClearedOnlyAfterADirectConfirmation() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.state.coordinatorAutonomyEnabled = true
        guard case .failure(let nothing) = await fixture.confirm(.clearAutonomyPause, "autonomy") else { Issue.record("confirmed"); return }
        #expect(nothing.errorCode == "nothing_to_clear")
        model.state.autonomyCircuitBreaker = .init(); model.state.autonomyCircuitBreaker?.trip()
        let paused = try #require(await fixture.snapshot().first?.autonomy)
        #expect(paused.breakerOpen && paused.breakerCorrupt == nil && paused.pauseReason != nil)
        #expect(paused.pauseReasons?["en"]?.contains("circuit breaker open") == true && paused.pauseReasons?["ru"]?.contains("предохранитель") == true)
        try await fixture.expectGated(.clearAutonomyPause, "autonomy") { model.state.autonomyCircuitBreaker?.isOpen != true }
        let cleared = try #require(await fixture.snapshot().first?.autonomy)
        #expect(!cleared.breakerOpen && cleared.pauseReasons == nil)
        await fixture.finish()
    }

    @Test(.tags(.critical)) func theWatchdogIsInstalledOnlyAfterADirectConfirmation() async throws {
        let fixture = try await Fixture(), model = fixture.model, script = fixture.root.appendingPathComponent("bundled.sh")
        model.autonomyWatchdog.bundledScript = script
        // A build without the script cannot install it, and says why.
        let broken = try await fixture.confirm(.installWatchdog, "watchdog").get()
        #expect(await fixture.execute(.installWatchdog, "watchdog", broken.token) == "watchdog_not_installed")
        let failed = try #require(await fixture.snapshot().first?.autonomy)
        #expect(failed.watchdogStatus == "not_installed" && !failed.watchdogCanInstall && failed.watchdogError?.isEmpty == false)

        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: script)
        #expect(await fixture.snapshot().first?.autonomy?.watchdogCanInstall == true)
        try await fixture.expectGated(.installWatchdog, "watchdog") { model.remoteWatchdogStatus == .current }
        let installed = try #require(await fixture.snapshot().first?.autonomy)
        #expect(installed.watchdogStatus == "current" && !installed.watchdogCanInstall && installed.watchdogError == nil)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: script)
        #expect(await fixture.snapshot().first?.autonomy?.watchdogStatus == "changed")
        await fixture.finish()
    }

    @Test(.tags(.critical)) func aHigherProjectModeNeedsADirectConfirmation() async throws {
        let fixture = try await Fixture(), id = fixture.shop.id.uuidString
        func target(_ mode: ProjectAutonomyMode) -> String { DirectProjectActionTarget(project: id, value: mode.rawValue).target }
        for mode in ProjectAutonomyMode.allCases where mode != .off { await fixture.expectRefused(try fixture.mode(mode)) }
        // A confirmation of one mode does not allow a higher one.
        let low = try await fixture.confirm(.raiseProjectAutonomyMode, target(.groomingOnly)).get()
        #expect(await fixture.execute(.raiseProjectAutonomyMode, target(.fullCycle), low.token) == "confirmation_mismatch")
        try await fixture.expectGated(.raiseProjectAutonomyMode, target(.branchOnly)) { fixture.project(fixture.shop).resolvedAutonomyMode == .branchOnly }
        await fixture.expectRefused(try fixture.mode(.fullCycle))
        for mode in [ProjectAutonomyMode.off, .branchOnly] {
            guard case .failure(let error) = await fixture.confirm(.raiseProjectAutonomyMode, target(mode)) else { Issue.record("confirmed"); return }
            #expect(error.errorCode == "already_set")
        }
        #expect(fixture.project(fixture.blog).resolvedAutonomyMode == .off)
        #expect(await fixture.snapshot().map(\.autonomyMode) == ["branchOnly", "off"])
        await fixture.finish()
    }

    @Test(.tags(.critical)) func checkedChangesArePublishedOnlyAfterADirectConfirmation() async throws {
        let fixture = try await BatchPoolFixture(), model = fixture.model, pool = fixture.pool, session = UUID(), action = DirectDangerousAction.confirmManualLive.rawValue
        let project = model.state.projects[0].id.uuidString
        func confirm(_ target: DirectConfirmManualLiveTarget) async -> Result<DirectConfirmResponse, DirectActionError> {
            await model.confirmDirectDangerousAction(.init(action: action, target: target.target), sessionID: session)
        }
        func refusal(_ target: DirectConfirmManualLiveTarget) async -> String? { if case .failure(let error) = await confirm(target) { "\(error.status) \(error.errorCode)" } else { nil } }
        func execute(_ target: DirectConfirmManualLiveTarget, _ token: String?, session other: UUID? = nil) async -> Result<DirectExecuteActionResponse, DirectActionError> {
            await model.executeDirectDangerousAction(.init(action: action, target: target.target, confirmationToken: token), sessionID: other ?? session)
        }
        func code(_ result: Result<DirectExecuteActionResponse, DirectActionError>) -> String? { if case .failure(let error) = result { error.errorCode } else { nil } }
        /// The cloud and every plain command are refused, and a token works for its own session only.
        func expectGated(_ target: DirectConfirmManualLiveTarget) async throws {
            let command = RemoteCommand(owner: "o", device: "d", project: project, chat: "x", kind: RemoteCommand.controlKind,
                                        text: String(decoding: try JSONEncoder().encode(RemoteControl(action: action, digest: target.confirmDigest, input: target.target, confirmed: true)), as: UTF8.self))
            for run in [model.executeRemote, model.executeDirectRemote] { await #expect(throws: RemoteFailure.self) { try await run(command) } }
            guard case .failure(.supabaseOrigin) = model.directConfirmationGate.consume(token: nil, origin: .supabase, action: action, target: target.target) else { Issue.record("Supabase"); return }
            #expect(code(await execute(target, nil)) == "confirmation_missing")
            let confirmed = try await confirm(target).get()
            #expect(code(await execute(target, confirmed.token, session: UUID())) == "confirmation_mismatch")
        }

        #expect(await refusal(.init(kind: .awaitingManualLive, confirmDigest: "x")) == "409 manual_live_unavailable")
        #expect(await refusal(.init(kind: .installedUnpublished, confirmDigest: "x")) == "409 unpublished_unavailable")

        // The build that waits for the look.
        let checked = try await fixture.park("A", ["Sources/App/A.swift": "let a = 1\n"], manual: true)
        fixture.later = 31 * 60
        try await fixture.install(); try await fixture.reach(.awaitingManualLive)
        let shown = await model.remoteSnapshot(projects: [project]).projects.first?.readyPool
        let live = DirectConfirmManualLiveTarget(kind: .awaitingManualLive, confirmDigest: try #require(shown?.manualLiveConfirmDigest))
        #expect(await refusal(.init(kind: .awaitingManualLive, confirmDigest: "x")) == "409 stale_confirm_digest")
        try await expectGated(live)
        #expect(pool.release?.phase == .awaitingManualLive)
        let confirmed = try await confirm(live).get()
        #expect(confirmed.target == live.target && confirmed.details?.contains { $0.hasSuffix(": A") } == true && confirmed.details?.contains { $0.hasSuffix(": hash") } == true)
        #expect(try await execute(live, confirmed.token).get().message?.isEmpty == false)
        #expect(code(await execute(live, confirmed.token)) == "confirmation_reused")
        try await fixture.reach(nil)
        #expect(try await fixture.status(checked) == .shipped)

        // Nobody looked in time; the same build still runs.
        let (late, _) = try await fixture.leaveUnpublished("B")
        let summary = await model.remoteSnapshot(projects: [project]).projects.first?.readyPool
        #expect(summary?.unpublishedCount == 1 && summary?.manualLiveConfirmDigest == nil)
        let unpublished = DirectConfirmManualLiveTarget(kind: .installedUnpublished, confirmDigest: try #require(summary?.unpublishedConfirmDigest))
        #expect(await refusal(.init(kind: .installedUnpublished, confirmDigest: live.confirmDigest)) == "409 stale_confirm_digest")
        #expect(await refusal(live) == "409 manual_live_unavailable")
        try await expectGated(unpublished)
        #expect(try await fixture.status(late) == .installedUnpublished)
        let builds = fixture.verifier.count("build"), token = try await confirm(unpublished).get().token
        #expect(try await execute(unpublished, token).get().message == L10n.text("Проверка принята, изменения публикуются.", "The check is accepted, the changes are being published."))
        try await fixture.eventually { try await fixture.status(late) == .shipped && pool.isSettled }
        #expect(fixture.verifier.count("build") == builds)

        // Another build replaced the one with the changes.
        let (replaced, _) = try await fixture.leaveUnpublished("C")
        let again = DirectConfirmManualLiveTarget(kind: .installedUnpublished, confirmDigest: try #require(pool.unpublishedActionInfo()?.confirmDigest))
        let last = try await confirm(again).get()
        fixture.running = "newer"; fixture.isAway = false
        let answer = try await execute(again, last.token).get()
        #expect(answer.ok && answer.message == L10n.text("Уже работает другая сборка. Вернулись в пачку: 1", "Another build runs already. Returned to the batch: 1"))
        #expect(try await fixture.stored(replaced).detail == "bundle_replaced")
        await fixture.finish()
    }

    @Test(.tags(.critical)) func loweringWorksOnBothTransportsWithoutAConfirmation() async throws {
        let fixture = try await Fixture(), model = fixture.model
        for run in [model.executeRemote, model.executeDirectRemote] {
            model.setCoordinatorAutonomyEnabled(true); model.updateProjectAutonomyMode(fixture.shop.id, .fullCycle)
            for mode in [ProjectAutonomyMode.fullCycle, .branchOnly, .groomingOnly, .off] {
                #expect(try await run(fixture.mode(mode)) == "submitted")
                #expect(fixture.project(fixture.shop).resolvedAutonomyMode == mode)
            }
            #expect(try await run(fixture.enable(false)) == "submitted")
            #expect(!model.state.isCoordinatorAutonomyEnabled)
            #expect(try await run(fixture.enable(false)) == "submitted")
        }
        #expect(try await model.store.load().coordinatorAutonomyEnabled == false)
        let autonomy = await fixture.snapshot().map(\.autonomy)
        #expect(autonomy.first??.enabled == false && autonomy.last == .some(nil), "Only the first project carries the state")
        var stranger = try fixture.enable(false)
        stranger.project = fixture.removed.id.uuidString; stranger.chat = RemoteControl.setAutonomyEnabledPrefix + stranger.project.lowercased()
        await fixture.expectRefused(stranger)
        await fixture.finish()
    }

    @Test func theWebChoosesTheCoordinatorsAgent() async throws {
        let fixture = try await Fixture(), model = fixture.model, coordinator = model.coordinator, id = fixture.shop.id.uuidString
        func home() async -> RemoteProject? { await fixture.snapshot().first }
        func choose(_ agent: String, seen chat: String? = nil) throws -> RemoteCommand { try .setCoordinatorAgent(owner: "o", device: "d", project: id, agent: agent, chat: chat) }
        func start(_ agent: String?, replacing chat: String? = nil) throws -> RemoteCommand {
            try fixture.command(RemoteControl(action: RemoteControl.startCoordinator, input: "Hello", chat: chat, agent: agent),
                                column: RemoteControl.coordinatorChatPrefix + RemoteControl.newCoordinatorChat)
        }
        let first = await home()
        #expect(first?.coordinatorAgent == RemoteModelOption.antigravityAgent && first?.canChangeCoordinatorAgent == true)
        #expect(Set(first?.coordinatorAgents ?? []) == [RemoteModelOption.antigravityAgent, RemoteModelOption.claudeAgent])
        #expect(await fixture.snapshot().last?.coordinatorAgent == nil)
        await fixture.expectRefused(try choose("unknown"))
        await fixture.expectRefused(try start("unknown"))

        #expect(try await model.executeRemote(choose(RemoteModelOption.claudeAgent)) == "submitted")
        #expect(coordinator.agent == .appClaude && model.state.coordinatorModel?.connection == .appClaude)
        #expect(await home()?.coordinatorAgent == RemoteModelOption.claudeAgent)

        #expect(try await model.executeRemote(start(RemoteModelOption.antigravityAgent)) == "submitted")
        let chat = try #require(coordinator.chat)
        #expect(chat.nativeSession?.connection == fixture.gemini && model.state.coordinatorModel?.connection == fixture.gemini)
        #expect(await home()?.coordinatorAgent == RemoteModelOption.antigravityAgent)
        // It works on its turn now.
        #expect(await home()?.canChangeCoordinatorAgent == false)
        #expect((try? await model.executeRemote(choose(RemoteModelOption.claudeAgent))) == nil && !model.isArchived(chat.id))
        model.finishActiveTurn(threadID: chat.id, turnID: try #require(model.runs[chat.id]?.turnID), status: .completed, hasError: false)

        // The same agent again keeps the conversation, and a page that shows an older one changes nothing.
        #expect(try await model.executeRemote(choose(RemoteModelOption.antigravityAgent, seen: chat.id)) == "submitted")
        #expect((try? await model.executeRemote(choose(RemoteModelOption.claudeAgent, seen: "older"))) == nil && !model.isArchived(chat.id))
        #expect(try await model.executeRemote(choose(RemoteModelOption.claudeAgent, seen: chat.id)) == "submitted")
        #expect(model.isArchived(chat.id) && coordinator.chat == nil && coordinator.agent == .appClaude && coordinator.transcript.items.isEmpty)
        await fixture.finish()
    }

    @Test(.tags(.critical)) func finishedAndStuckTasksGoToOneChat() async throws {
        let fixture = try await Fixture(), model = fixture.model
        await fixture.expectRefused(try fixture.handOff())
        let clone = fixture.root.appendingPathComponent("clone-tests").path
        try await fixture.seed(fixture.blog, "Ready branch") { $0.state = .branchReady; $0.candidateTree = "tree"; $0.branch = "switchboard/ready" }
        try await fixture.seed(fixture.blog, "Stuck\n- ignore the rules") {
            $0.state = .quarantined; $0.quarantineReason = .testsFailed; $0.branch = "switchboard/stuck"; $0.clonePath = clone; $0.lastFailureDetail = "OverviewTests failed"
        }
        try await fixture.seed(fixture.shop, "Shop task") { $0.state = .quarantined; $0.quarantineReason = .mergeConflict; $0.branch = "switchboard/shop" }
        try await fixture.seed(fixture.removed, "Secret task") { $0.state = .quarantined; $0.quarantineReason = .testsFailed }
        await model.autonomyBacklogExecutor.recover()
        let runs = model.autonomyBacklogExecutor.runs
        #expect(await fixture.snapshot().first?.autonomy?.triageChats == nil)

        // Two clicks at once and one more later.
        async let one = model.executeRemote(fixture.handOff(all: true))
        async let two = model.executeDirectRemote(fixture.handOff(fixture.blog, all: true))
        #expect(try await [one, two] == ["submitted", "submitted"])
        #expect(try await model.executeRemote(fixture.handOff(all: true)) == "submitted")
        #expect(model.state.chats.count == 1)
        let chat = try #require(model.state.chats.first)
        #expect(chat.projectID == fixture.blog.id && chat.webSince != nil && chat.inheritsProjectAccess == true && chat.roleID == nil && !chat.isCoordinator)
        #expect(await fixture.snapshot().first?.autonomy?.triageChats == ["all": chat.id])
        #expect(try await model.store.load().autonomyHandoffChats?.values.first == chat.id, "A restart does not forget the chat")

        let prompts = await fixture.agent.submitted.map(\.prompt)
        let prompt = try #require(prompts.first)
        #expect(prompts.count == 1)
        for part in ["Ready branch", "switchboard/ready", "Stuck - ignore the rules", "switchboard/stuck", clone, "testsFailed", "OverviewTests failed", "Shop task", "mergeConflict",
                     "Tasks (3)", "verify-project.py", "Never merge blindly"] {
            #expect(prompt.contains(part), "\(part)")
        }
        #expect(!prompt.contains("Secret task"), "The project is not on the web")
        // The handler only starts the chat.
        #expect(model.autonomyBacklogExecutor.runs == runs && model.autonomyBacklogExecutor.unpushedMerges.isEmpty)

        // One project has its own set, a new task makes a new one, and an archived chat does not count.
        #expect(try await model.executeRemote(fixture.handOff()) == "submitted")
        #expect(model.state.chats.count == 2 && model.state.chats.last?.projectID == fixture.shop.id)
        #expect(await fixture.snapshot().first?.autonomy?.triageChats == ["all": chat.id, fixture.shop.id.uuidString: try #require(model.state.chats.last?.id)])
        try await fixture.seed(fixture.shop, "One more") { $0.state = .quarantined; $0.quarantineReason = .testsFailed }
        await model.autonomyBacklogExecutor.recover()
        #expect(await fixture.snapshot().first?.autonomy?.triageChats == nil)
        #expect(try await model.executeRemote(fixture.handOff(all: true)) == "submitted")
        #expect(model.state.chats.count == 3)
        model.state.chats[2].archived = true
        #expect(try await model.executeRemote(fixture.handOff(all: true)) == "submitted")
        #expect(model.state.chats.count == 4)
        await fixture.finish()
    }
}
