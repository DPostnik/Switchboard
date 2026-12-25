import Foundation
import Testing
@testable import AppCore
@testable import AppUI

private let example = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/overview/overview-v1.json")

/// What the fake script got. It answers with `outcome` and may change the data file as the real one does.
private actor ScriptProbe {
    private(set) var requests: [OverviewActionScript.Request] = []
    private var gate: CheckedContinuation<Void, Never>?
    private var held = false
    var outcome = OverviewActionScript.Outcome.succeeded
    var change: (@Sendable () -> Void)?
    func set(_ outcome: OverviewActionScript.Outcome, change: (@Sendable () -> Void)? = nil) { self.outcome = outcome; self.change = change }
    func hold() { held = true }
    func release() { held = false; gate?.resume(); gate = nil }
    func run(_ request: OverviewActionScript.Request) async -> OverviewActionScript.Outcome {
        requests.append(request)
        if held { await withCheckedContinuation { gate = $0 } }
        change?()
        return outcome
    }
}

private extension AppStore {
    /// Every save waits until the gate opens.
    func hold(_ gate: DispatchSemaphore, started: @Sendable () -> Void) { started(); gate.wait() }
}

@MainActor private struct ActionFixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("overview-actions-\(UUID().uuidString)")
    let connection = AgentIntegrationFactory.antigravityProfile.connection
    let agent: PlanModelTestAgent
    let model: WorkspaceModel
    let project: Project
    let script = ScriptProbe()
    var center: OverviewActionCenter { model.overviewActions }
    var file: URL { root.appendingPathComponent("project/runtime/overview.json") }

    init(submit: SubmitCase = .turn) async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("project/runtime"), withIntermediateDirectories: true)
        var profile = AgentIntegrationFactory.antigravityProfile
        profile.installation = nil
        agent = PlanModelTestAgent(connection: connection, models: [
            AgentModelInfo(id: "gemini-4-neon", displayName: "Gemini 4 Neon", defaultEffort: "medium", efforts: ["medium", "high"])])
        await agent.setSubmitReply(submit.reply)
        let home = root.appendingPathComponent("antigravity")
        var project = Project(path: root.appendingPathComponent("project").path)
        project.chatRoleID = AgentRoleID.developer
        project.overview = OverviewModule(enabled: true, handlerAgent: connection.agent.rawValue, handler: ModelChoice(model: "gemini-4-neon", effort: "high"))
        self.project = project
        model = WorkspaceModel(
            agents: [AgentRegistration(profile: profile, integration: agent, home: home, generationHome: home, generationExecutable: nil)],
            store: AppStore(file: root.appendingPathComponent("meta.sqlite")),
            capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
            summaryResources: nil, summaryHome: root.appendingPathComponent("claude"),
            jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        model.state.projects = [project]
        model.state.browserEnabled = false
        await model.connect(connection)
        model.overviewActions.poll = .milliseconds(5)
        let script = script
        model.overviewActions.runScript = { _, _, request in await script.run(request) }
        try write()
        model.projectOverviews.start(model: model)
        await model.projectOverviews.reread()
    }

    /// The example without the cards in `removed`, with the times near now.
    func write(removed: Set<String> = [], _ change: (String) -> String = { $0 }) throws { try Self.write(to: file, removed: removed, change) }
    nonisolated static func write(to file: URL, removed: Set<String> = [], _ change: (String) -> String = { $0 }) throws {
        let text = change(try String(contentsOf: example, encoding: .utf8)).replacingOccurrences(of: "2026-12-26T11:20:00+01:00", with: "2099-12-26T11:20:00+01:00")
        var object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        object["action_cards"] = (object["action_cards"] as? [[String: Any]])?.filter { !removed.contains($0["id"] as? String ?? "") }
        try JSONSerialization.data(withJSONObject: object).write(to: file, options: .atomic)
    }
    func card(_ id: String) throws -> ProjectOverview.Card {
        try #require(model.projectOverviews.snapshots[project.id]?.cards.first { $0.id == id })
    }
    func request(_ card: String, _ action: String, _ input: String? = nil) throws -> OverviewActionRequest {
        OverviewActionRequest(projectID: project.id, cardID: card, actionID: action, digest: try self.card(card).digest, input: input)
    }
    func submit(_ request: OverviewActionRequest, remote: Bool = false) async -> OverviewActionRequest.Refusal? {
        do throws(OverviewActionRequest.Refusal) { try await center.submit(request, remote: remote, bodyVisible: true); return nil } catch { return error }
    }
    func record(_ card: String) -> OverviewActionRecord? { center.record(of: card, in: project.id) }
    func eventually(_ condition: () async -> Bool) async -> Bool {
        for _ in 0..<500 { if await condition() { return true }; try? await Task.sleep(for: .milliseconds(10)) }
        return await condition()
    }
    /// The handler's turn ends the way the engine reports it.
    func endTurn(failed: Bool = false) throws {
        let chat = try #require(center.handlerChat(of: project.id)), turn = try #require(model.runs[chat.id]?.turnID)
        model.recordRecap(threadID: chat.id, failed: failed, error: failed ? "Network is down" : nil)
        model.finishActiveTurn(threadID: chat.id, turnID: turn, status: failed ? .failed : .completed, hasError: failed)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
}

@Test @MainActor func aScriptActionRunsOnceAndGoesAwayWithItsCard() async throws {
    let fixture = try await ActionFixture(), file = fixture.file
    defer { fixture.remove() }
    await fixture.script.set(.succeeded) { try? ActionFixture.write(to: file, removed: ["V-1521"]) }
    await fixture.script.hold()
    // A double click: two requests for one card.
    let first = try fixture.request("V-1521", "skip"), second = try fixture.request("V-1521", "skip")
    async let one = fixture.submit(first)
    async let two = fixture.submit(second)
    #expect(await [one, two].compactMap { $0 } == [.busy])
    #expect(await fixture.submit(first) == .busy)
    #expect(await fixture.eventually { fixture.record("V-1521")?.state == .running })
    #expect(fixture.center.isWorking && !fixture.model.readyForRestart)
    // The request was on disk before the script started.
    #expect(try await fixture.model.store.load().overviewActions?.map(\.state) == [.running])
    await fixture.script.release()
    #expect(await fixture.eventually { fixture.record("V-1521") == nil })
    #expect(await fixture.script.requests.map(\.actionID) == ["skip"])
    #expect(fixture.model.projectOverviews.snapshots[fixture.project.id]?.cards.map(\.id) == ["R-0172", "M-0008"])

    await fixture.model.capabilityLedger.flush()
    let rows = try await fixture.model.capabilityLedger.recent(days: 1, limit: 5)
    #expect(rows.count == 1 && rows[0].tool == "overview_action" && rows[0].decision == .allowed && rows[0].outcome == .succeeded
            && rows[0].reason == "overviewAction" && rows[0].source == "overviewMac" && rows[0].roleID == fixture.project.jobRole(fixture.model.roleCatalog).id)
}

@Test @MainActor func aChangedCardIsRefusedAndNothingStarts() async throws {
    let fixture = try await ActionFixture()
    defer { fixture.remove() }
    let request = try fixture.request("R-0172", "dismiss")
    // The page still shows the old card when the project rewrites its file.
    try fixture.write { $0.replacingOccurrences(of: "My rate is 100", with: "My rate is 10") }
    #expect(await fixture.submit(request) == .cardChanged)
    #expect(fixture.center.records.isEmpty)
    #expect(await fixture.script.requests.isEmpty)
    #expect(await fixture.submit(OverviewActionRequest(projectID: UUID(), cardID: "R-0172", actionID: "dismiss", digest: "", input: nil)) == .unavailable)
}

@Test @MainActor func aFailedScriptUnlocksTheCardAndAnUnclearOneLocksIt() async throws {
    let fixture = try await ActionFixture()
    defer { fixture.remove() }
    await fixture.script.set(.failed("V-1521 is not in the file"))
    #expect(await fixture.submit(try fixture.request("V-1521", "skip")) == nil)
    #expect(await fixture.eventually { fixture.record("V-1521")?.state == .failed })
    #expect(fixture.record("V-1521")?.message == "V-1521 is not in the file")

    // The time limit, and a success that changed nothing: the user decides, nothing is repeated.
    await fixture.script.set(.unknown("Stopped after 30 s."))
    #expect(await fixture.submit(try fixture.request("V-1521", "skip")) == nil)
    #expect(await fixture.eventually { fixture.record("V-1521")?.state == .notConfirmed })
    await fixture.script.set(.succeeded)
    #expect(await fixture.submit(try fixture.request("R-0172", "dismiss")) == nil)
    #expect(await fixture.eventually { fixture.record("R-0172")?.state == .notConfirmed })
    #expect(await fixture.submit(try fixture.request("V-1521", "skip")) == .busy)
    #expect(await fixture.script.requests.count == 3)

    let id = try #require(fixture.record("V-1521")?.id)
    #expect(fixture.center.unlock(id) && fixture.record("V-1521") == nil && !fixture.center.unlock(id))
    // The project confirms the other one later.
    try fixture.write(removed: ["R-0172"])
    #expect(await fixture.eventually { fixture.center.records.isEmpty })

    await fixture.script.set(.notStarted("No boundary"))
    #expect(await fixture.submit(try fixture.request("V-1521", "skip"), remote: true) == nil)
    #expect(await fixture.eventually { fixture.record("V-1521")?.state == .failed })
    await fixture.model.capabilityLedger.flush()
    let refused = try await fixture.model.capabilityLedger.recent(days: 1, limit: 1).first
    #expect(refused?.decision == .denied && refused?.reason == "overviewActionRefused" && refused?.source == "overviewWeb")
}

@Test @MainActor func aRequestThatIsStillBeingSavedNeitherStartsNorUnlocks() async throws {
    let fixture = try await ActionFixture(), store = fixture.model.store
    defer { fixture.remove() }
    await fixture.script.hold()
    #expect(await fixture.submit(try fixture.request("V-1521", "skip")) == nil)
    #expect(await fixture.eventually { await fixture.script.requests.count == 1 })

    let gate = DispatchSemaphore(value: 0)
    await withCheckedContinuation { started in Task.detached { await store.hold(gate) { started.resume() } } }
    let request = try fixture.request("R-0172", "dismiss")
    let second = Task { await fixture.submit(request) }
    #expect(await fixture.eventually { fixture.record("R-0172") != nil })
    let id = fixture.record("R-0172")?.id
    #expect(id.map(fixture.center.unlock) == false)
    // The first action ends, and its lane looks for the next one.
    await fixture.script.release()
    #expect(await fixture.eventually { fixture.record("V-1521")?.state == .notConfirmed })
    #expect(fixture.record("R-0172")?.state == .waiting)
    #expect(await fixture.script.requests.count == 1)

    gate.signal()
    #expect(await second.value == nil)
    #expect(await fixture.eventually { fixture.record("R-0172")?.state == .notConfirmed })
    #expect(await fixture.script.requests.map(\.actionID) == ["skip", "dismiss"])
}

@Test @MainActor func aRestartDuringAnActionLeavesItNotConfirmed() async throws {
    let fixture = try await ActionFixture()
    defer { fixture.remove() }
    let card = try fixture.card("R-0172"), other = try fixture.card("V-1521")
    var running = OverviewActionRecord(try fixture.request("R-0172", "dismiss"), action: card.actions[1]); running.state = .running
    let waiting = OverviewActionRecord(try fixture.request("V-1521", "skip"), action: other.actions[1])
    fixture.model.state.overviewActions = [running, waiting]
    fixture.center.recoverAfterRestart()
    #expect(fixture.record("R-0172")?.state == .notConfirmed && fixture.record("V-1521")?.state == .failed)
    await fixture.model.projectOverviews.reread()
    #expect(fixture.center.records.count == 2 && !fixture.center.isWorking)
    #expect(await fixture.script.requests.isEmpty)
}

@Test @MainActor func handlerActionsUseOneHiddenChatOneAtATime() async throws {
    let fixture = try await ActionFixture(), model = fixture.model
    defer { fixture.remove() }
    #expect(await fixture.submit(try fixture.request("R-0172", "send_reply", "Yes, 100 per hour.")) == nil)
    #expect(await fixture.submit(try fixture.request("M-0008", "pick_slot", "tue")) == nil)
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 1 })
    let chat = try #require(fixture.center.handlerChat(of: fixture.project.id))
    #expect(chat.isOverviewHandler && chat.inheritsProjectAccess == true && chat.roleID == nil && chat.effort == "high" && chat.projectID == fixture.project.id)
    #expect(model.state.sidebarHides(chat) && model.isRoutineChat(chat.id) && fixture.record("R-0172")?.chatID == chat.id)
    let message = try #require(await fixture.agent.submitted.first?.prompt)
    #expect(message.contains("action_id: send_reply") && message.contains("Yes, 100 per hour.") && !message.contains("pick_slot"))

    // The second action waits for the end of the first turn, not in the chat's queue, which would join both messages.
    #expect(await fixture.eventually { model.runs[chat.id]?.turnID != nil && model.runs[chat.id]?.sending != true })
    #expect(fixture.record("M-0008")?.state == .waiting && model.queuedMessages.isEmpty)
    #expect(await fixture.agent.submitted.count == 1)
    try fixture.write(removed: ["R-0172"])
    try fixture.endTurn()
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 2 })
    #expect(fixture.record("R-0172") == nil && fixture.center.handlerChat(of: fixture.project.id)?.id == chat.id)
    #expect(await fixture.agent.prepared.count == 1)

    // The turn ends and the card is the same: nobody claims success.
    #expect(await fixture.eventually { model.runs[chat.id]?.turnID != nil })
    try fixture.endTurn(failed: true)
    #expect(await fixture.eventually { fixture.record("M-0008")?.state == .notConfirmed })
    #expect(fixture.record("M-0008")?.message?.contains("Network is down") == true)

    // An archived handler is replaced by the next action.
    let index = try #require(model.state.chats.firstIndex { $0.id == chat.id })
    model.state.chats[index].archived = true
    #expect(await fixture.submit(try fixture.request("V-1521", "assist_open")) == nil)
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 3 })
    #expect(fixture.center.handlerChat(of: fixture.project.id)?.id != chat.id)
    #expect(await fixture.agent.prepared.count == 2)
}

@Test(arguments: [SubmitCase.rejection, .notSent, .uncertain, .unavailable]) @MainActor
func theCardShowsWhetherTheHandlerGotTheMessage(_ submit: SubmitCase) async throws {
    let fixture = try await ActionFixture(submit: submit)
    defer { fixture.remove() }
    #expect(await fixture.submit(try fixture.request("R-0172", "send_reply", "Hello")) == nil)
    #expect(await fixture.eventually { fixture.record("R-0172")?.state.isActive == false })
    #expect(fixture.record("R-0172")?.state == (submit.outcome == .rejected ? .failed : .notConfirmed))
    #expect(await fixture.agent.submitted.count == 1)
}

@Test @MainActor func aMissingHandlerAgentFailsBeforeAnythingIsSent() async throws {
    let fixture = try await ActionFixture()
    defer { fixture.remove() }
    fixture.model.state.projects[0].overview?.handlerAgent = "unknown"
    #expect(await fixture.submit(try fixture.request("R-0172", "send_reply", "Hello")) == nil)
    #expect(await fixture.eventually { fixture.record("R-0172")?.state == .failed })
    #expect(await fixture.agent.prepared.isEmpty)
    #expect(fixture.center.handlerChat(of: fixture.project.id) == nil)
}

@Test @MainActor func theWebStartsAndUnlocksOnlyWhatItShows() async throws {
    let fixture = try await ActionFixture(), model = fixture.model, project = fixture.project.id.uuidString
    defer { fixture.remove() }
    func click(_ card: String, _ action: String, _ input: String? = nil, _ change: (inout RemoteCommand) -> Void = { _ in }) async throws -> String {
        var command = try RemoteCommand.cardAction(owner: "o", device: "d", project: project, card: card, action: action, digest: try fixture.card(card).digest, input: input)
        change(&command)
        return try await model.executeRemote(command)
    }
    await #expect(throws: RemoteFailure.self) { try await click("V-1521", "assist_open") }
    await #expect(throws: RemoteFailure.self) { try await click("R-0172", "send_reply", "") }
    await #expect(throws: RemoteFailure.self) { try await click("R-0172", "dismiss") { $0.chat = "card:other" } }
    await #expect(throws: RemoteFailure.self) { try await click("R-0172", "dismiss") { $0.project = UUID().uuidString } }
    #expect(fixture.center.records.isEmpty)

    await fixture.script.set(.unknown("Stopped."))
    #expect(try await click("V-1521", "skip") == "submitted")
    #expect(await fixture.eventually { fixture.record("V-1521")?.state == .notConfirmed })
    let record = try #require(fixture.record("V-1521"))
    #expect(record.remote == true)
    let published = model.remoteOverview(model.state.projects[0], RoutineRunIndex(runs: [], selectedJobID: nil)).cards?.first { $0.id == "V-1521" }
    #expect(published?.run?.state == "notConfirmed" && published?.run?.id == record.id && published?.digest == record.digest)
    await #expect(throws: RemoteFailure.self) { try await click("V-1521", "skip") }

    func unlock(_ digest: String) async throws -> String {
        let text = String(decoding: try JSONEncoder().encode(RemoteControl(action: RemoteControl.unlockCard, digest: digest, request: record.id)), as: UTF8.self)
        return try await model.executeRemote(RemoteCommand(owner: "o", device: "d", project: project, chat: "card:" + digest, kind: RemoteCommand.controlKind, text: text))
    }
    await #expect(throws: RemoteFailure.self) { try await unlock("other") }
    #expect(try await unlock(record.digest) == "submitted")
    #expect(fixture.center.records.isEmpty)

    // A body that did not fit into the published copy was never read on the web.
    let long = String(repeating: "😀", count: 1_990)
    try fixture.write { text in
        var object = try! JSONSerialization.jsonObject(with: Data(text.utf8)) as! [String: Any]
        var cards = object["action_cards"] as! [[String: Any]]
        cards = (0..<8).map { var card = cards[0]; card["id"] = "R-\($0)"; card["body"] = long; return card }
        object["action_cards"] = cards
        return String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    await model.projectOverviews.reread()
    await #expect(throws: RemoteFailure.self) { try await click("R-7", "send_reply", "Hello") }
    #expect(await fixture.agent.submitted.isEmpty)
    #expect(await fixture.submit(try fixture.request("R-7", "send_reply", "Hello")) == nil)
}

@Test @MainActor func aWebClickIsCheckedAgainstTheNewestData() async throws {
    let fixture = try await ActionFixture(), model = fixture.model
    defer { fixture.remove() }
    let command = try RemoteCommand.cardAction(owner: "o", device: "d", project: fixture.project.id.uuidString, card: "R-0172", action: "send_reply",
                                               digest: try fixture.card("R-0172").digest, input: "Hello")
    // The Mac's copy is older than the file: it does not have the card, so it cannot tell whether the web showed its text.
    try fixture.write(removed: ["R-0172"])
    await model.projectOverviews.reread()
    try fixture.write()
    #expect(try await model.executeRemote(command) == "submitted")
    #expect(fixture.record("R-0172")?.remote == true)

    model.state.projects[0].overview?.enabled = false
    await #expect(throws: RemoteFailure.self) {
        try await model.executeRemote(RemoteCommand.cardAction(owner: "o", device: "d", project: fixture.project.id.uuidString, card: "V-1521",
                                                               action: "skip", digest: "any", input: nil))
    }
}

/// Without its own hold on the model, an action that ends after the model is gone stops the whole process.
@Test @MainActor func aRunningActionKeepsItsModelUntilItEnds() async throws {
    let script: ScriptProbe
    weak var model: WorkspaceModel?
    do {
        let fixture = try await ActionFixture()
        defer { fixture.remove() }
        (script, model) = (fixture.script, fixture.model)
        await script.hold()
        #expect(await fixture.submit(try fixture.request("V-1521", "skip")) == nil)
        #expect(await fixture.eventually { await !script.requests.isEmpty })
    }
    #expect(model != nil)
    await script.release()
    for _ in 0..<500 where model?.overviewActions.isWorking == true { try? await Task.sleep(for: .milliseconds(10)) }
    #expect(model?.overviewActions.isWorking != true)
}

@Test @MainActor func anActionWaitsForTheHandlersWorkerReviewAndAccessRequest() async throws {
    let fixture = try await ActionFixture(), model = fixture.model
    defer { fixture.remove() }
    #expect(await fixture.submit(try fixture.request("R-0172", "send_reply", "Yes")) == nil)
    #expect(await fixture.eventually { await fixture.agent.submitted.count == 1 })
    let chat = try #require(fixture.center.handlerChat(of: fixture.project.id))
    #expect(await fixture.eventually { model.runs[chat.id]?.turnID != nil && model.runs[chat.id]?.sending != true })
    try fixture.endTurn()
    model.codingWorkers[chat.id] = CodingWorkerRun(id: "worker", projectID: chat.projectID)
    model.crossReviews[chat.id] = try testCrossReview(chatID: chat.id, root: fixture.root)
    var change = SettingsProposal.Change(project: fixture.project.path); change.addPresets = ["swift"]
    model.settingsProposals = [SettingsProposalReview(id: "request.json", proposal: SettingsProposal(chat: chat.id, reason: "Build", changes: [change]), state: model.state)]
    #expect(model.settingsProposalsByChat[chat.id]?.count == 1)
    func stillRuns() async throws -> Bool {
        // Many times the poll interval.
        try await Task.sleep(for: .milliseconds(100))
        return fixture.record("R-0172")?.state == .running
    }
    #expect(try await stillRuns())
    model.codingWorkers[chat.id] = nil
    #expect(try await stillRuns())
    model.stopCrossReview(chat.id)
    #expect(try await stillRuns())
    model.settingsProposals = []
    #expect(await fixture.eventually { fixture.record("R-0172")?.state == .notConfirmed })
}
