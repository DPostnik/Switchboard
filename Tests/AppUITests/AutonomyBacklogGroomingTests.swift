import AgentContract
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AppCore
@testable import AppUI

private typealias Outcome = AutonomyBacklogGroomer.Outcome
private let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

/// The real `backlog.py` over a real file; only the model's answers are made up.
@MainActor private final class Fixture {
    let base: CoordinatorAutomationFixture
    var asked: [(target: WorkspaceModel.TurnTriageTarget, input: String)] = []
    var running = 0, mostRunning = 0
    var model: WorkspaceModel { base.model }
    var runtime: AutonomyBacklogGroomingRuntime { model.autonomyBacklogGrooming }
    var ledger: AutonomyLedger { model.autonomyIntake.ledger }
    var root: URL { URL(fileURLWithPath: base.project.path) }
    var file: URL { root.appendingPathComponent("BACKLOG.md") }

    init(_ backlog: String) async throws {
        base = try await CoordinatorAutomationFixture()
        try write(backlog)
        try Data("let marker = 1".utf8).write(to: root.appendingPathComponent("A.swift"))
        let list = repository.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)
        runtime.script = repository.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
        runtime.protectedPathsOverride = { try AutonomyProtectedPaths(url: list) }
        answer { _ in Outcome(action: .groomed, summary: "Do it", predictedFiles: ["A.swift"], effort: "light") }
        model.state.projects[0].autonomyMode = .groomingOnly
    }
    func answer(_ body: @escaping @MainActor (String) async throws -> Outcome) {
        runtime.generationOverride = { [weak self] target, input in
            guard let self else { throw CancellationError() }
            self.asked.append((target, input))
            self.running += 1; self.mostRunning = max(self.mostRunning, self.running)
            defer { self.running -= 1 }
            return try await body(input)
        }
    }
    func write(_ backlog: String) throws { try Data(backlog.utf8).write(to: file) }
    func text() throws -> String { try String(contentsOf: file, encoding: .utf8) }
    /// One look at the backlogs and everything that follows from it.
    func pass() async throws {
        model.reconcileAutonomyBacklogGrooming()
        try await settle()
    }
    func settle() async throws {
        try await base.eventually { self.runtime.isSettled }
        await model.autonomyIntake.settle()
    }
    func enable() async throws { model.setCoordinatorAutonomyEnabled(true); try await settle() }
    func row(_ title: String) async throws -> AutonomyBacklogWorkItem? {
        try await ledger.backlogWorkItems(projectID: base.project.id).first { $0.title == title }
    }
    func records() async throws -> [CapabilityDecision] { try await model.capabilityLedger.recent(days: 1).filter { $0.reason == "autonomyBacklogGroomed" } }
    func addProject(_ name: String, _ backlog: String, mode: ProjectAutonomyMode = .groomingOnly) throws -> Project {
        let folder = base.root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(backlog.utf8).write(to: folder.appendingPathComponent("BACKLOG.md"))
        try Data("let a = 1".utf8).write(to: folder.appendingPathComponent("A.swift"))
        var project = Project(path: folder.path)
        project.autonomyMode = mode; project.autonomyAllowedProviders = ["claude-code"]
        model.state.projects.append(project)
        return project
    }
    func remove() async { await base.remove() }
}

@MainActor private final class Gate {
    var isOpen = false
    func pass() async throws { while !isOpen { try await Task.sleep(for: .milliseconds(5)) } }
}

private let everyStatus = """
- [ ] **Raw** [raw] — do it
- [ ] **Decide** [needs_decision]
- [ ] **Wait** [waiting_external]
- [ ] **Direct** [ready]
- [ ] **Later** [deferred]
- [ ] **Untagged**
- [ ] **Twin** [raw]
- [ ] **Twin** [raw]
- [x] **Done** [raw]

"""

@Suite(.serialized) @MainActor struct AutonomyBacklogGroomingTests {
    @Test func onlyRawItemsAreAskedAboutAndNoFileChanges() async throws {
        let fixture = try await Fixture(everyStatus)
        try await fixture.enable()
        #expect(fixture.asked.count == 1 && fixture.asked[0].input.contains(#""title":"Raw""#) && fixture.asked[0].input.contains("untrusted-data=\"true\""))
        #expect(try fixture.text() == everyStatus)
        #expect(Set(try FileManager.default.contentsOfDirectory(atPath: fixture.root.path)) == ["A.swift", "BACKLOG.md"])
        // A `[ready]` that the app did not see the user write is a decision, not a permission.
        #expect(fixture.runtime.decisions.map(\.item.title) == ["Decide", "Direct"] && fixture.runtime.decisions.map(\.isUnconfirmedReady) == [false, true])
        #expect(fixture.runtime.groomerReady.map(\.item.title) == ["Raw"] && fixture.runtime.groomerReady[0].spec?.predictedFiles == ["A.swift"])
        #expect(fixture.runtime.duplicateWarnings.map(\.title) == ["Twin"] && fixture.runtime.duplicateWarnings[0].count == 2)
        #expect(try await fixture.row("Raw")?.statusProvenance == .groomerReady)
        let record = try #require(try await fixture.records().first)
        #expect(record.tool == "autonomy_backlog_groom" && record.capability == .read && record.decision == .allowed && record.source == "autonomy" && record.outcome == .succeeded)
        #expect(record.projectID == fixture.base.project.id && record.target?.hasPrefix("ready ") == true && record.target?.hasSuffix(" Raw") == true)
        #expect(await fixture.base.agent.submitted.isEmpty)
        // An unchanged backlog costs nothing.
        try await fixture.pass()
        #expect(fixture.asked.count == 1)
        #expect(try await fixture.records().count == 1)
        await fixture.remove()
    }

    @Test func aProjectWithoutAutonomyIsNeverRead() async throws {
        let fixture = try await Fixture(everyStatus), model = fixture.model, id = fixture.base.project.id
        var listed = 0
        fixture.runtime.listOverride = { _ in listed += 1; return BacklogHostSnapshot() }
        model.state.projects[0].autonomyMode = nil
        try await fixture.enable()
        #expect(listed == 0 && fixture.asked.isEmpty)
        #expect(try await fixture.ledger.backlogWorkItems(projectID: id).isEmpty)
        fixture.runtime.listOverride = nil
        model.updateProjectAutonomyMode(id, .groomingOnly)
        try await fixture.settle()
        #expect(model.state.projects[0].autonomyMode == .groomingOnly && !fixture.runtime.decisions.isEmpty && !fixture.runtime.groomerReady.isEmpty)
        model.updateProjectAutonomyMode(id, .off)
        #expect(model.state.projects[0].autonomyMode == nil)
        #expect(fixture.runtime.decisions.isEmpty && fixture.runtime.groomerReady.isEmpty && fixture.runtime.duplicateWarnings.isEmpty && fixture.runtime.coordinatorDecisionSummaries().isEmpty)
        try await fixture.settle()
        #expect(fixture.runtime.decisions.isEmpty)
        await fixture.remove()
    }

    @Test func aBacklogIsShownWithoutTheAutonomySwitchButNothingIsAsked() async throws {
        let fixture = try await Fixture(everyStatus)
        try await fixture.pass()
        #expect(fixture.asked.isEmpty && fixture.runtime.decisions.count == 2 && fixture.runtime.groomerReady.isEmpty)
        var breaker = AutonomyCircuitBreaker(); breaker.trip()
        fixture.model.state.autonomyCircuitBreaker = breaker
        try await fixture.enable()
        #expect(fixture.asked.isEmpty)
        await fixture.remove()
    }

    @Test func twoFailuresEndTheAttemptsForThisContent() async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw] — text\n")
        fixture.answer { _ in throw ClientFailure("down") }
        try await fixture.enable()
        #expect(fixture.asked.count == 1)
        var row = try #require(try await fixture.row("Fix"))
        #expect(row.phase == .pending && row.attemptCount == 1)
        try await fixture.pass(); try await fixture.pass()
        row = try #require(try await fixture.row("Fix"))
        #expect(fixture.asked.count == 2 && row.phase == .failed && row.attemptCount == 2)
        #expect(fixture.runtime.decisions.isEmpty && fixture.runtime.groomerReady.isEmpty)
        #expect(try await fixture.records().map(\.outcome) == [.failed, .failed])
        // New content is a new item to prepare.
        try fixture.write("- [ ] **Fix** [raw] — other text\n")
        try await fixture.pass()
        #expect(fixture.asked.count == 3)
        await fixture.remove()
    }

    @Test func filesAreGivenOnceAndNeverSecretsOrLinks() async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw]\n")
        try Data("private".utf8).write(to: fixture.root.appendingPathComponent(".env.local"))
        try FileManager.default.createSymbolicLink(at: fixture.root.appendingPathComponent("link.swift"), withDestinationURL: fixture.root.appendingPathComponent("A.swift"))
        fixture.answer { _ in Outcome(action: .needsCodeContext, summary: "Unclear", requestedFiles: ["A.swift", ".env.local", "link.swift"]) }
        try await fixture.enable()
        try #require(fixture.asked.count == 2)
        #expect(fixture.asked[0].target == fixture.asked[1].target)
        let (first, second) = (fixture.asked[0].input, fixture.asked[1].input)
        #expect(first.contains(#""codeContext":"available""#) && second.contains(#""codeContext":"final""#))
        #expect(second.contains("let marker = 1") && !second.contains("private") && second.contains(#""refused":"secret""#) && second.components(separatedBy: #""refused""#).count == 3)
        // Both requests are one item of the budget, and an answer that still wants more is the user's.
        #expect(try await fixture.records().count == 1)
        #expect(fixture.runtime.decisions.map(\.item.title) == ["Fix"])
        await fixture.remove()
    }

    @Test func theFileWinsWhenItStopsWork() async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw]\n")
        try await fixture.enable()
        #expect(fixture.runtime.groomerReady.count == 1)
        for tag in ["deferred", "waiting_external"] {
            try fixture.write("- [ ] **Fix** [\(tag)]\n")
            try await fixture.pass()
            #expect(fixture.runtime.groomerReady.isEmpty && fixture.runtime.decisions.isEmpty, "\(tag)")
        }
        try fixture.write("- [ ] **Fix** [ready]\n")
        try await fixture.pass()
        #expect(fixture.runtime.decisions.map(\.isUnconfirmedReady) == [true] && fixture.runtime.groomerReady.isEmpty && fixture.asked.count == 1)
        await fixture.remove()
    }

    @Test func atMostTwoRunAndTheProjectsTakeTurns() async throws {
        let raw = (1...3).map { "- [ ] **Item \($0)** [raw]\n" }.joined(), fixture = try await Fixture(raw), gate = Gate()
        _ = try fixture.addProject("Second", raw)
        fixture.answer { _ in try await gate.pass(); return Outcome(action: .needsDecision, summary: "Choose") }
        fixture.model.setCoordinatorAutonomyEnabled(true)
        try await fixture.base.eventually { fixture.asked.count == 2 }
        #expect(fixture.runtime.runningCount == 2)
        #expect(Set(fixture.asked.map { $0.input.contains(#""project":"Second""#) }) == [true, false])
        gate.isOpen = true
        try await fixture.settle()
        #expect(fixture.asked.count == 6 && fixture.mostRunning == 2 && fixture.runtime.decisions.count == 6)
        await fixture.remove()
    }

    @Test func theBudgetHoldsOverAllProjects() async throws {
        let raw = (1...8).map { "- [ ] **Item \($0)** [raw]\n" }.joined(), fixture = try await Fixture(raw)
        _ = try fixture.addProject("Second", raw)
        try await fixture.enable()
        #expect(fixture.asked.count == AutonomyGroomingBudget.perHour)
        #expect(fixture.asked.count { $0.input.contains(#""project":"Second""#) } == AutonomyGroomingBudget.perHour / 2)
        #expect(fixture.model.coordinatorAutonomyPause != nil)
        try await fixture.pass()
        #expect(fixture.asked.count == AutonomyGroomingBudget.perHour)
        await fixture.remove()
    }

    @Test func onlyProvidersOfTheProjectAreAsked() async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw]\n")
        fixture.model.state.projects[0].autonomyAllowedProviders = ["codex"]
        try await fixture.enable()
        #expect(fixture.asked.isEmpty && fixture.model.state.autonomyGroomingBudget == nil)
        // Without a list, the agents of its chats; the coordinator's own chat is not one of them.
        fixture.model.state.projects[0].autonomyAllowedProviders = nil
        let chats = fixture.model.state.chats
        fixture.model.state.chats = chats.filter(\.isCoordinator)
        try await fixture.pass()
        #expect(fixture.asked.isEmpty)
        fixture.model.state.chats = chats
        try await fixture.pass()
        #expect(fixture.asked.map(\.target.connection.agent) == [.claudeCode])
        await fixture.remove()
    }

    @Test func nothingIsAskedWithoutTheListOfProtectedPaths() async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw]\n")
        fixture.runtime.protectedPathsOverride = { throw AutonomyProtectedPaths.Failure.listMissing }
        try await fixture.enable()
        #expect(fixture.asked.isEmpty && fixture.model.state.autonomyGroomingBudget == nil)
        #expect(try await fixture.row("Fix")?.phase == .pending)
        await fixture.remove()
    }

    @Test(arguments: ["restart", "switch", "project", "stop"]) func cancellingCostsNoAttempt(_ cause: String) async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw]\n"), model = fixture.model, gate = Gate(), blockers = model.restartBlockers
        // The answer arrives although the request was cancelled.
        fixture.answer { _ in try? await gate.pass(); return Outcome(action: .groomed, summary: "Late", predictedFiles: ["A.swift"]) }
        model.setCoordinatorAutonomyEnabled(true)
        try await fixture.base.eventually { fixture.asked.count == 1 }
        #expect(try await fixture.row("Fix")?.phase == .grooming)
        #expect(model.restartBlockers == blockers)
        switch cause {
        case "restart": model.restartRequested = true
        case "switch": model.setCoordinatorAutonomyEnabled(false)
        case "project": model.updateProjectAutonomyMode(fixture.base.project.id, .off)
        default: await model.stopCoordinatorAutomation()
        }
        #expect(fixture.runtime.runningCount == 0)
        try await fixture.settle()
        try await Task.sleep(for: .milliseconds(50))
        await model.autonomyIntake.settle()
        let row = try #require(try await fixture.row("Fix"))
        #expect(row.phase == .pending && row.attemptCount == 0 && row.spec == nil)
        #expect(try await fixture.records().map(\.outcome) == [.cancelled])
        guard cause == "restart" || cause == "switch" else { return await fixture.remove() }
        gate.isOpen = true
        if cause == "restart" { model.restartRequested = false } else { model.setCoordinatorAutonomyEnabled(true) }
        try await fixture.settle()
        #expect(fixture.asked.count == 2 && fixture.runtime.groomerReady.count == 1)
        await fixture.remove()
    }

    @Test(arguments: [AutonomyBacklogStatus.ready, .deferred, .waitingExternal]) func aClickDecidesAndTheRowLeavesAtOnce(_ status: AutonomyBacklogStatus) async throws {
        let fixture = try await Fixture("- [ ] **Raw** [raw]\n- [ ] **Decide** [needs_decision]\n")
        try await fixture.enable()
        let entries = fixture.runtime.decisions + fixture.runtime.groomerReady
        #expect(entries.count == 2)
        for entry in entries { try await fixture.model.decideBacklogItem(entry, status) }
        #expect(fixture.runtime.decisions.isEmpty && fixture.runtime.groomerReady.isEmpty)
        #expect(try fixture.text() == "- [ ] **Raw** [\(status.rawValue)]\n- [ ] **Decide** [\(status.rawValue)]\n")
        for title in ["Raw", "Decide"] {
            let row = try #require(try await fixture.row(title))
            #expect(row.backlogStatus == status && row.statusProvenance == .userUI)
        }
        await fixture.remove()
    }

    @Test func aClickOnAnOldStateIsRefused() async throws {
        let fixture = try await Fixture("- [ ] **Decide** [needs_decision] — old\n")
        try await fixture.pass()
        let entry = try #require(fixture.runtime.decisions.first)
        try fixture.write("- [ ] **Decide** [needs_decision] — new\n")
        await #expect(throws: ClientFailure.self) { try await fixture.model.decideBacklogItem(entry, .ready) }
        #expect(try fixture.text() == "- [ ] **Decide** [needs_decision] — new\n")
        await fixture.remove()
    }

    @Test func theCoordinatorGetsTheWaitingItemsAndADraft() async throws {
        let fixture = try await Fixture("- [ ] **Raw** [raw]\n"), coordinator = fixture.model.coordinator
        fixture.answer { _ in Outcome(action: .needsDecision, summary: "Two ways", decisionQuestions: [.init(question: "Which\nway?", options: ["A", "B"], recommendation: "A")]) }
        try await fixture.enable()
        #expect(fixture.runtime.coordinatorDecisionSummaries() == [.init(project: "Shop", title: "Raw", summary: "Two ways", questionCount: 1, isGroomerReady: false)])
        let entry = try #require(fixture.runtime.decisions.first)
        coordinator.composer.text = "Mine"
        AutonomyDecisionsView.reply(entry, in: coordinator)
        #expect(coordinator.isExpanded && coordinator.composerFocusRequest != nil)
        let draft = coordinator.composer.text
        #expect(draft.hasPrefix("Mine\n\n") && draft.contains("Raw") && draft.contains("Shop") && draft.contains("- Which way?"))
        #expect(await fixture.base.agent.submitted.isEmpty)
        await coordinator.send()
        let prompt = try #require(await fixture.base.agent.submitted.first?.prompt)
        #expect(prompt.contains(CoordinatorDigestContextNote.start) && prompt.contains("Shop / Raw: Two ways"))
        await fixture.remove()
    }

    @Test func theHubIsReadPageByPageAndAMissingOneLosesNothing() async throws {
        let fixture = try await Fixture((1...250).map { "- [ ] **Item \($0)** [deferred]\n" }.joined()), id = fixture.base.project.id
        let hub = fixture.base.root.appendingPathComponent("hub")
        try FileManager.default.createDirectory(at: hub, withIntermediateDirectories: true)
        try Data("### Shop\n- [ ] **Central** [needs_decision] [heavy] — text\n### Other\n- [ ] **Foreign** [needs_decision]\n".utf8).write(to: hub.appendingPathComponent("BACKLOG.md"))
        #expect(fixture.model.updateBacklogHub(.init(hubPath: hub.path, backlogFile: "BACKLOG.md", inboxFolder: nil)) == nil)
        let snapshot = try await BacklogHostReader(script: #require(fixture.runtime.script)).list(project: fixture.model.state.projects[0], hub: fixture.model.backlogHub)
        #expect(snapshot.items.count == 251 && snapshot.sources == ["local", "hub"])
        let central = try #require(snapshot.items.last)
        #expect(central.source == "hub" && central.title == "Central" && central.effort == "heavy" && central.section == "Shop" && central.fileTag == .needsDecision)
        #expect(central.itemKey == AutonomyBacklogKey.itemKey(projectID: id, source: "hub", section: "Shop", title: "Central"))
        #expect(central.contentHash == AutonomyBacklogKey.contentHash(title: "Central", details: central.details))
        try await fixture.pass()
        #expect(fixture.runtime.decisions.map(\.item.title) == ["Central"])
        fixture.model.updateBacklogHub(nil)
        try await fixture.pass()
        #expect(fixture.runtime.decisions.isEmpty)
        #expect(try await fixture.row("Central") != nil)
        await fixture.remove()
    }

    @Test func theCardStaysLowAndSpeaksBothLanguages() async throws {
        let long = String(repeating: "A long explanation of the task. ", count: 30)
        let fixture = try await Fixture((1...12).map { "- [ ] **Item \($0)** [needs_decision] — \(long)\n" }.joined()), model = fixture.model
        func height(width: CGFloat = 900, project: UUID? = nil) -> CGFloat {
            _ = NSApplication.shared
            let host = NSHostingView(rootView: AutonomyDecisionsView(model: model, grooming: fixture.runtime, projectID: project).frame(width: width))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        #expect(height() == 0)
        try await fixture.pass()
        for width: CGFloat in [900, 420, 1] { #expect(height(width: width) <= AutonomyDecisionsView.maxHeight, "\(width)") }
        #expect(height() > 100 && height(project: UUID()) == 0)

        #expect(AutonomyDecisionsView.duplicateTitle(language: .russian) == "Дубликат заголовка в бэклоге — переименуй для однозначности")
        #expect(AutonomyDecisionsView.duplicateTitle(language: .english) == "Duplicate backlog title — rename to disambiguate")
        let spec = AutonomyTaskSpec(summary: "s", keychainHints: [.init(service: "shop-token")], requiresDevEnvFiles: true, touchesProtectedPaths: true)
        let entry = AutonomyBacklogDecisionEntry(projectID: UUID(), projectName: "Shop", item: try #require(fixture.runtime.decisions.first).item, spec: spec, isUnconfirmedReady: true)
        let russian = AutonomyDecisionsView.badges(entry, language: .russian), english = AutonomyDecisionsView.badges(entry, language: .english)
        #expect(russian.count == 4 && english.count == 4 && Set(russian).intersection(english) == ["Keychain: shop-token"])
        let question = AutonomyDecisionQuestion(question: "Which?", options: ["A", "B"], recommendation: "A")
        #expect(AutonomyDecisionsView.questionText(question, language: .russian) == "• Which?\nВарианты: A / B\nРекомендация: A")
        #expect(AutonomyDecisionsView.questionText(question, language: .english) == "• Which?\nOptions: A / B\nRecommendation: A")
        for mode in ProjectAutonomyMode.allCases {
            #expect(ProjectSettingsView.title(mode, language: .russian) != ProjectSettingsView.title(mode, language: .english))
            #expect(ProjectSettingsView.hint(mode, language: .russian) != ProjectSettingsView.hint(mode, language: .english))
        }
        await fixture.remove()
    }
}
