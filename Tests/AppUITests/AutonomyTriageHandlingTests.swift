import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

@MainActor private extension CoordinatorAutomationFixture {
    var intake: AutonomyIncidentIntake { model.autonomyIntake }

    /// Both switches are on and the project allows autonomy.
    func allow() {
        model.state.projects[0].autonomyMode = .groomingOnly
        model.state.coordinatorAutonomyEnabled = true
        model.setAutonomyShadowEnabled(true)
    }
    func answer(_ body: @escaping @MainActor (WorkspaceModel.TurnTriageTarget, String) async throws -> AutonomyIncidentTriage.Outcome) {
        model.autonomyTriage.generationOverride = body
    }
    func fail(_ code: String = "turn.failed", severity: AutonomySeverity = .p2) { intake.collect(.turnFailed, severity, code: code, chatID: "a") { "The turn failed" } }
    var first: AutonomyIncident? { intake.incidents.first }
}

private let fix = AutonomyIncidentTriage.Outcome(action: .fix, closeTail: true, rootCause: "A cause", targetFiles: ["A.swift"], regressionTestPlan: "A test", recommendedUserAction: "An advice")

@MainActor private final class Hold {
    var entered = false
    func pass() async throws { entered = true; try await Task.sleep(for: .seconds(60)) }
}

@Suite @MainActor struct AutonomyTriageHandlingTests {
    private typealias Fixture = CoordinatorAutomationFixture

    @Test func shadowStoresADiagnosisAndChangesNothingElse() async throws {
        let fixture = try await Fixture(), model = fixture.model
        let file = URL(fileURLWithPath: fixture.project.path).appendingPathComponent("A.swift")
        try Data("let a = 1".utf8).write(to: file)
        var asked: [(WorkspaceModel.TurnTriageTarget, String)] = []
        fixture.answer { asked.append(($0, $1)); return fix }
        fixture.allow()
        let chats = model.state.chats
        fixture.fail()
        try await fixture.eventually { fixture.first?.diagnosis != nil }
        let incident = try #require(fixture.first)
        #expect(incident.state == .detected && incident.diagnosis?.outcome == fix && incident.diagnosis?.agent == "claude-code")
        #expect(asked.count == 1 && asked[0].0.model == incident.diagnosis?.model && asked[0].1.contains("untrusted-data=\"true\""))
        // No message, no turn, no approval, no file change.
        let agent = fixture.agent
        let calls = await [agent.prepared.count, agent.submitted.count, agent.cancelled.count, agent.answers.count]
        #expect(calls == [0, 0, 0, 0])
        #expect(model.state.chats == chats && model.queuedMessages.isEmpty && model.state.coordinatorActions == nil)
        #expect(try String(contentsOf: file, encoding: .utf8) == "let a = 1")
        #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.project.path) == ["A.swift"])
        let row = try #require(try await model.capabilityLedger.recent(days: 1).first { $0.source == "autonomy" })
        #expect(row.tool == "autonomy_triage" && row.reason == "autonomyTriageRun" && row.outcome == .succeeded && row.decision == .allowed)
        // A diagnosed incident is not asked about again, and another process reads the diagnosis.
        fixture.fail()
        await fixture.intake.settle()
        #expect(asked.count == 1 && fixture.first?.occurrences == 2)
        #expect(try await AutonomyLedger(file: fixture.root.appendingPathComponent(AutonomyLedger.fileName)).incident(incident.id)?.diagnosis?.outcome == fix)
        for action in AgentIncidentDiagnosis.Action.allCases {
            #expect(AutonomyIncidentsView.title(action, language: .russian) != AutonomyIncidentsView.title(action, language: .english))
        }
        #expect(AutonomyIncidentsView.diagnosisText(fix, language: .russian).contains("Вероятная причина: A cause") && AutonomyIncidentsView.diagnosisText(fix, language: .english).contains("already done"))
        await fixture.remove()
    }

    @Test func nothingIsAskedWithoutBothSwitchesTheProjectAndQuota() async throws {
        let fixture = try await Fixture(), model = fixture.model
        var asked = 0
        fixture.answer { _, _ in asked += 1; return fix }
        fixture.allow()
        model.setAutonomyShadowEnabled(false)
        fixture.fail()
        await fixture.intake.settle()
        model.setCoordinatorAutonomyEnabled(false); model.setAutonomyShadowEnabled(true)
        #expect(model.autonomyTriage.task == nil)
        // The project withdrew its consent after the incident was recorded.
        model.state.projects[0].autonomyMode = nil
        model.setCoordinatorAutonomyEnabled(true)
        #expect(model.autonomyTriage.task == nil)
        model.state.projects[0].autonomyMode = .groomingOnly
        await fixture.setQuota(19)
        model.reconcileAutonomyTriage()
        try await fixture.eventually { model.autonomyTriage.wake != nil }
        #expect(asked == 0 && fixture.first?.state == .detected && model.state.autonomyTriageBudget == nil)
        await fixture.setQuota(80)
        model.reconcileAutonomyTriage()
        try await fixture.eventually { fixture.first?.diagnosis != nil }
        #expect(asked == 1)
        await fixture.remove()
    }

    @Test func filesAreGivenOnceAndToTheSameModel() async throws {
        let fixture = try await Fixture()
        try Data("let marker = 1".utf8).write(to: URL(fileURLWithPath: fixture.project.path).appendingPathComponent("A.swift"))
        try Data("private".utf8).write(to: URL(fileURLWithPath: fixture.project.path).appendingPathComponent(".env"))
        var asked: [(WorkspaceModel.TurnTriageTarget, String)] = []
        let more = AutonomyIncidentTriage.Outcome(action: .needsCodeContext, rootCause: "Unclear", targetFiles: ["A.swift", ".env", "../x", "A.swift"])
        fixture.answer { asked.append(($0, $1)); return more }
        fixture.allow()
        fixture.fail()
        try await fixture.eventually { fixture.first?.diagnosis != nil }
        #expect(asked.count == 2 && asked[0].0 == asked[1].0)
        #expect(asked[0].1.contains(#""codeContext":"available""#) && asked[1].1.contains(#""codeContext":"final""#))
        #expect(asked[1].1.contains("let marker = 1") && !asked[1].1.contains("private") && asked[1].1.contains(#""refused":"secret""#) && asked[1].1.contains(#""refused":"outsideProject""#))
        #expect(fixture.first?.diagnosis?.outcome.action == .needsCodeContext)
        // Both requests are one diagnosis.
        #expect(try await fixture.model.capabilityLedger.recent(days: 1).filter { $0.reason == "autonomyTriageRun" }.count == 1)
        await fixture.remove()
    }

    @Test func aRestartCancelsAtOnceAndNeverWaits() async throws {
        let fixture = try await Fixture(), model = fixture.model, hold = Hold()
        fixture.answer { _, _ in try await hold.pass(); return fix }
        fixture.allow()
        let blockers = model.restartBlockers, ready = model.readyForRestart
        fixture.fail()
        try await fixture.eventually { hold.entered && fixture.first?.state == .triaging }
        #expect(model.restartBlockers == blockers && model.readyForRestart == ready)
        model.restartRequested = true
        #expect(model.autonomyTriage.task == nil)
        await fixture.intake.settle()
        #expect(fixture.first?.state == .detected && fixture.first?.diagnosis == nil)
        // A cancelled restart goes on after the pause of the problem, which keeps its place in the budget.
        model.restartRequested = false
        #expect(model.autonomyTriage.task == nil && model.autonomyTriage.wake != nil)
        await fixture.remove()
    }

    @Test func stoppingTheAutomationReturnsTheIncidentAndDropsALateAnswer() async throws {
        let fixture = try await Fixture(), hold = Hold()
        // Answers although it was cancelled.
        fixture.answer { _, _ in try? await hold.pass(); return fix }
        fixture.allow()
        fixture.fail()
        try await fixture.eventually { hold.entered && fixture.first?.state == .triaging }
        await fixture.model.stopCoordinatorAutomation()
        #expect(fixture.first?.state == .detected)
        try await Task.sleep(for: .milliseconds(50))
        await fixture.intake.settle()
        #expect(fixture.first?.state == .detected && fixture.first?.diagnosis == nil && fixture.model.autonomyTriage.task == nil)
        // An app that ended in the middle leaves the state behind; the next launch returns it.
        let id = try #require(fixture.first?.id)
        fixture.model.state.coordinatorAutonomyEnabled = false
        #expect(await fixture.intake.beginTriage(id))
        fixture.intake.start(diagnostics: AutonomyDiagnostics())
        await fixture.intake.settle()
        #expect(fixture.first?.state == .detected)
        await fixture.remove()
    }

    @Test func aFailedRequestWaitsBeforeItIsTriedAgain() async throws {
        let fixture = try await Fixture()
        var asked = 0
        fixture.answer { _, _ in asked += 1; throw ClientFailure("down") }
        fixture.allow()
        fixture.fail()
        try await fixture.eventually { fixture.model.autonomyTriage.wake != nil }
        #expect(asked == 1 && fixture.first?.state == .detected && fixture.first?.diagnosis == nil)
        #expect(try #require(fixture.model.autonomyTriage.wake?.at).timeIntervalSinceNow > 1700)
        await fixture.remove()
    }

    @Test func theProviderOrderIsStored() async throws {
        let fixture = try await Fixture(), model = fixture.model
        model.moveAutonomyProvider(.claudeCode, by: -1)
        #expect(model.state.autonomyProviderOrder == ["antigravity", "claude-code", "codex"])
        model.moveAutonomyProvider(.antigravity, by: -1); model.moveAutonomyProvider(.codex, by: 1)
        #expect(model.state.autonomyProviderOrder == ["antigravity", "claude-code", "codex"])
        await fixture.remove()
    }
}
