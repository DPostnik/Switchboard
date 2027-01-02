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
        // A `[ready]` that the app did not see the user write is still no permission, but without questions there is nothing to ask.
        #expect(fixture.runtime.decisions.map(\.item.title) == ["Decide"] && fixture.runtime.decisions.map(\.isUnconfirmedReady) == [false])
        let direct = try #require(try await fixture.row("Direct"))
        #expect(AutonomyBacklogWorkItem.effectiveStatus(fileTag: .ready, fileChecked: false, currentContentHash: direct.contentHash, ledgerItem: direct) == .needsDecision)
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
        #expect(fixture.asked.isEmpty && fixture.runtime.decisions.count == 1 && fixture.runtime.groomerReady.isEmpty)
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
        fixture.answer { _ in Outcome(action: .needsCodeContext, summary: "Unclear", requestedFiles: ["A.swift", ".env.local", "link.swift"], decisionQuestions: [.init(question: "Which?", options: [], recommendation: nil)]) }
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

    @Test func anItemWhoseFilesAreMissingCanBePreparedAgain() async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw]\n"), model = fixture.model, project = fixture.base.project.id
        fixture.answer { _ in Outcome(action: .needsCodeContext, summary: "Unclear", requestedFiles: ["Missing.swift"]) }
        try await fixture.enable()
        #expect(fixture.asked.count == 1)
        #expect(try await fixture.row("Fix")?.spec?.needsDecisionReason == "needs_code_context_missing_files")
        let card = try #require(model.remoteBacklogCards(projectID: project).first { $0.title == "Fix" })
        #expect(card.actions == ["approve", "regroom", "postpone", "close"] && card.reasonCode == "needs_code_context_missing_files" && card.questions.isEmpty)
        func click(_ digest: String) async throws {
            _ = try await model.executeRemote(.backlogAction(owner: "o", device: "d", project: project.uuidString, card: card.id, action: .regroom, digest: digest))
        }
        await #expect(throws: RemoteFailure.self) { try await click("old") }
        #expect(fixture.asked.count == 1)
        fixture.answer { _ in Outcome(action: .groomed, summary: "Do it", predictedFiles: ["A.swift"], effort: "light") }
        try await click(card.digest)
        try await fixture.settle()
        #expect(fixture.asked.count == 2 && fixture.runtime.decisions.isEmpty && fixture.runtime.groomerReady.map(\.item.title) == ["Fix"])
        #expect(try fixture.text() == "- [ ] **Fix** [raw]\n")
        await fixture.remove()
    }

    @Test func aFailedItemIsPreparedAgainOnlyForTheContentOnScreen() async throws {
        let fixture = try await Fixture("- [ ] **Fix** [raw] — text\n"), model = fixture.model, project = fixture.base.project.id
        fixture.answer { _ in throw ClientFailure("down") }
        try await fixture.enable()
        try await fixture.pass()
        let failed = try #require(try await fixture.row("Fix"))
        #expect(failed.phase == .failed && failed.attemptCount == 2)
        await model.backlogStore.refresh(projectID: project, model: model, script: fixture.runtime.script)
        let card = try #require(model.remoteBacklogCardsPage(.init(), projects: [project.uuidString], offset: 0).cards.first)
        #expect(card.groomingFailed == true)
        func retry(_ digest: String, in owner: UUID? = nil) async throws -> String {
            try await model.executeRemote(.retryBacklogGrooming(owner: "o", device: "d", project: (owner ?? project).uuidString, card: card.id, digest: digest))
        }
        await #expect(throws: RemoteFailure.self) { try await retry("old") }
        await #expect(throws: RemoteFailure.self) { try await retry(card.digest, in: UUID()) }
        await #expect(throws: ClientFailure.self) { try await model.retryBacklogGrooming(projectID: project, itemKey: failed.itemKey, expectedContentHash: "old") }
        #expect(try await fixture.ledger.resetBacklogGrooming(itemKey: failed.itemKey, expectedContentHash: "old") == false)
        #expect(try await fixture.row("Fix") == failed)

        // Without the autonomy switch nothing is asked, so the reset itself is visible.
        model.setCoordinatorAutonomyEnabled(false)
        #expect(try await retry(card.digest) == "submitted")
        try await fixture.settle()
        let reset = try #require(try await fixture.row("Fix"))
        #expect(reset.phase == .pending && reset.attemptCount == 0 && reset.backlogStatus == .raw && reset.statusProvenance == .fileTag && reset.spec == nil && reset.groomedAt == nil)
        #expect(model.remoteBacklogCardsPage(.init(), projects: [project.uuidString], offset: 0).cards.first?.groomingFailed == nil)
        await #expect(throws: RemoteFailure.self) { try await retry(card.digest) }
        fixture.answer { _ in Outcome(action: .groomed, summary: "Do it", predictedFiles: ["A.swift"], effort: "light") }
        try await fixture.enable()
        #expect(fixture.asked.count == 3 && fixture.runtime.groomerReady.map(\.item.title) == ["Fix"])
        await fixture.remove()
    }

    @Test func aSpecWithoutAReasonIsStillRead() throws {
        let old = #"{"summary":"S","predictedFiles":[],"touchedModules":[],"decisionQuestions":[],"keychainHints":[],"requiresDevEnvFiles":false,"touchesProtectedPaths":false}"#
        #expect(try JSONDecoder().decode(AutonomyTaskSpec.self, from: Data(old.utf8)).needsDecisionReason == nil)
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
        #expect(fixture.runtime.decisions.isEmpty && fixture.runtime.groomerReady.isEmpty && fixture.asked.count == 1)
        await fixture.remove()
    }

    @Test func atMostTwoRunAndTheProjectsTakeTurns() async throws {
        let raw = (1...3).map { "- [ ] **Item \($0)** [raw]\n" }.joined(), fixture = try await Fixture(raw), gate = Gate()
        _ = try fixture.addProject("Second", raw)
        fixture.answer { _ in try await gate.pass(); return Outcome(action: .needsDecision, summary: "Choose", decisionQuestions: [.init(question: "Which?", options: [], recommendation: nil)]) }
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
            let host = NSHostingView(rootView: OverviewHomeTiles(model: model, projectID: project).frame(width: width))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        #expect(model.overviewCategories(projectID: nil).count(.decisions) == 0)
        try await fixture.pass()
        for width: CGFloat in [900, 420] { #expect(height(width: width) <= 320, "\(width)") }
        // Twelve decisions are one tile.
        let categories = model.overviewCategories(projectID: nil)
        #expect(categories.count(.decisions) == 12 && categories.shown(needsUser: true) == [.decisions] && height() > 30 && height() < 160)
        #expect(model.overviewCategories(projectID: UUID()).count(.decisions) == 0)
        for count in [1, 3] {
            #expect(AutonomyDecisionsView.triggerTitle(count, language: .russian) != AutonomyDecisionsView.triggerTitle(count, language: .english))
        }
        #expect(AutonomyDecisionsView.triggerTitle(3, language: .english) == "3 Decisions waiting" && AutonomyDecisionsView.triggerTitle(3, language: .russian) == "Ждут решения: 3")
        #expect(AutonomyDecisionsView.triggerSubtitle(backlog: 2, incidents: 1, language: .english) == "Incidents: 1 · Backlog: 2")
        #expect(AutonomyDecisionsView.triggerSubtitle(backlog: 2, incidents: 0, language: .russian) == "Бэклог: 2")

        #expect(AutonomyDecisionsView.duplicateTitle(language: .russian) == "Дубликат заголовка в бэклоге — переименуй для однозначности")
        #expect(AutonomyDecisionsView.duplicateTitle(language: .english) == "Duplicate backlog title — rename to disambiguate")
        let spec = AutonomyTaskSpec(summary: "s", keychainHints: [.init(service: "shop-token")], requiresDevEnvFiles: true, touchesProtectedPaths: true)
        var entry = AutonomyBacklogDecisionEntry(projectID: UUID(), projectName: "Shop", item: try #require(fixture.runtime.decisions.first).item, spec: spec, isUnconfirmedReady: true)
        // The tag is only for Switchboard itself.
        #expect(!AutonomyDecisionsView.badges(entry, language: .english).contains("Protected files"))
        entry.protection = .confirmedProtected
        for isQueued in [true, false] {
            #expect(AutonomyDecisionsModalView.handoverNotice(isQueued: isQueued, language: .russian) != AutonomyDecisionsModalView.handoverNotice(isQueued: isQueued, language: .english))
        }
        #expect(OverviewCoordinator.protectedItemText(entry, note: nil, language: .russian) != OverviewCoordinator.protectedItemText(entry, note: nil, language: .english))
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

    @Test func aPreparedItemIsShownWithAndWithoutQuestions() async throws {
        let backlog = "- [ ] **Raw** [raw]\n- [ ] **Later** [deferred]\n- [ ] **Outside** [waiting_external]\n"
        let fixture = try await Fixture(backlog)
        fixture.answer { _ in Outcome(action: .needsDecision, summary: "Unclear") }
        try await fixture.pass()
        #expect(fixture.runtime.decisions.isEmpty)
        try await fixture.enable()
        #expect(fixture.asked.count == 1 && fixture.runtime.decisions.map(\.canRegroom) == [true] && fixture.runtime.groomerReady.isEmpty)
        // The same content with a question, first `[raw]`, then `[ready]`.
        fixture.answer { _ in Outcome(action: .needsDecision, summary: "Two ways", decisionQuestions: [.init(question: "Which?", options: ["A", "B"], recommendation: "A")]) }
        try fixture.write("- [ ] **Raw** [raw] — new\n")
        try await fixture.pass()
        #expect(fixture.runtime.decisions.map(\.isUnconfirmedReady) == [false] && fixture.runtime.decisions.map(\.canRegroom) == [false])
        try fixture.write("- [ ] **Raw** [ready] — new\n")
        try await fixture.pass()
        #expect(fixture.runtime.decisions.map(\.isUnconfirmedReady) == [true])
        await fixture.remove()
    }

    @Test func anItemTakenBackFromAutoReadyStaysVisible() async throws {
        let fixture = try await Fixture("- [ ] **Raw** [raw]\n")
        fixture.model.state.backlogAutoReadyLightEnabled = true
        fixture.model.state.autoReadyLightEnabledAt = .distantPast
        try await fixture.enable()
        var row = try #require(try await fixture.row("Raw"))
        row.backlogStatus = .needsDecision; row.statusProvenance = .userUI; row.phase = .groomed
        try await fixture.ledger.upsertBacklogWorkItem(row)
        await fixture.model.refreshBacklogDecisions()
        #expect(fixture.runtime.decisions.map(\.item.title) == ["Raw"])
        await fixture.remove()
    }

    @Test(arguments: ["key", "title", "coordinator", "short"]) func anItemInWorkIsNotADecision(_ link: String) async throws {
        let title = link == "short" ? "Fix it" : "Rewrite the importer"
        let fixture = try await Fixture("- [ ] **\(title)** [needs_decision]\n"), model = fixture.model
        try await fixture.pass()
        let entry = try #require(fixture.runtime.decisions.first)
        let index = try #require(model.state.chats.firstIndex { $0.isCoordinator == (link == "coordinator") })
        if link == "key" { model.state.chats[index].autonomyBacklogItemKey = entry.item.itemKey } else { model.state.chats[index].title = " \(title.uppercased()) " }
        await model.refreshBacklogDecisions()
        #expect(fixture.runtime.decisions.isEmpty == (link == "key" || link == "title"))
        await fixture.remove()
    }

    @Test(arguments: [false, true]) func anItemWithProtectedFilesGoesToTheCoordinatorOnce(isBusy: Bool) async throws {
        let fixture = try await Fixture("- [ ] **Raw** [raw] — text\n"), model = fixture.model
        model.autonomyBacklogExecutor.hostProjectID = { [id = fixture.base.project.id] in id }
        fixture.answer { _ in Outcome(action: .groomed, summary: "Pin\nit", predictedFiles: ["Package.swift"], effort: "light") }
        try await fixture.enable()
        let entry = try #require(fixture.runtime.decisions.first)
        #expect(entry.protection == .confirmedProtected && entry.protectedFiles == ["Package.swift"] && AutonomyDecisionsView.badges(entry, language: .english) == ["Protected files"] && fixture.runtime.groomerReady.isEmpty)
        #expect(OverviewCoordinator.protectedItemText(entry, note: nil, language: .english).contains("Protected files: Package.swift"))
        #expect(OverviewCoordinator.protectedItemText(entry, note: nil, language: .russian).contains("Защищённые файлы: Package.swift"))

        // Nothing is lost while the coordinator cannot take it.
        let boss = try #require(model.state.chats.firstIndex { $0.isCoordinator }), session = model.state.chats[boss].nativeSession
        model.state.chats[boss].nativeSession = nil
        await #expect(throws: ClientFailure.self) { _ = try await model.runBacklogItemViaCoordinator(entry) }
        #expect(try await fixture.row("Raw")?.routedToCoordinatorAt == nil && fixture.runtime.decisions.count == 1)
        model.state.chats[boss].nativeSession = session

        if isBusy { model.runs["boss"] = ChatRunState(running: true, turnID: "t", queuePaused: false) }
        #expect(try await model.runBacklogItemViaCoordinator(entry, note: "Decision: A") == isBusy)
        #expect(fixture.runtime.decisions.isEmpty)
        let submitted = await fixture.base.agent.submitted.map(\.prompt), text = try #require(isBusy ? model.queuedMessages.first?.text : submitted.first)
        #expect(submitted.count == (isBusy ? 0 : 1) && text.contains("Raw") && text.contains("Pin it") && text.contains("Package.swift") && text.contains("> Decision: A"))
        #expect(try await fixture.row("Raw")?.routedToCoordinatorAt != nil)
        await #expect(throws: ClientFailure.self) { _ = try await model.runBacklogItemViaCoordinator(entry) }

        // Other content is another item.
        try fixture.write("- [ ] **Raw** [raw] — new\n")
        try await fixture.pass()
        #expect(try await fixture.row("Raw")?.routedToCoordinatorAt == nil && fixture.runtime.decisions.count == 1)
        await fixture.remove()
    }

    @Test func anOutdatedSpecIsRepairedWithoutTokensOrPreparedAgainOnce() async throws {
        let fixture = try await Fixture("- [ ] **Known** [raw]\n" + (1...3).map { "- [ ] **Empty \($0)** [raw]\n" }.joined()), model = fixture.model
        model.autonomyBacklogExecutor.hostProjectID = { [id = fixture.base.project.id] in id }
        model.state.autonomySelfHealingMode = .off
        try await fixture.pass()
        for title in ["Known", "Empty 1", "Empty 2", "Empty 3"] {
            var row = try #require(try await fixture.row(title))
            row.phase = .groomed; row.groomedAt = Date()
            row.backlogStatus = title == "Known" ? .ready : .needsDecision; row.statusProvenance = title == "Known" ? .groomerReady : .fileTag
            row.spec = title == "Known" ? .init(summary: "S", predictedFiles: ["Package.swift"]) : .init(summary: "S", decisionQuestions: [.init(question: "Which?")])
            try await fixture.ledger.upsertBacklogWorkItem(row)
        }
        await model.refreshBacklogDecisions()
        let known = try #require(try await fixture.row("Known"))
        #expect(known.spec?.touchesProtectedPaths == true && known.spec?.specVersion == AutonomyTaskSpec.threeZoneSpecVersion && known.backlogStatus == .needsDecision && fixture.asked.isEmpty)
        #expect(fixture.runtime.decisions.count == 4 && fixture.runtime.groomerReady.isEmpty)

        // A failure keeps what was known, and nobody asks again.
        fixture.answer { input in
            if input.contains("Empty 1") { throw ClientFailure("down") }
            return Outcome(action: .needsDecision, summary: "New", decisionQuestions: [.init(question: "Which?", options: [], recommendation: nil)])
        }
        try await fixture.enable()
        #expect(fixture.asked.count == AutonomyBacklogGroomingRuntime.maximumRegroomsPerPass && fixture.runtime.decisions.count == 4)
        for _ in 0..<2 { try await fixture.pass() }
        #expect(fixture.asked.count == 3 && fixture.runtime.decisions.count == 4)
        let failed = try #require(try await fixture.row("Empty 1"))
        #expect(failed.spec?.summary == "S" && failed.phase == .groomed)
        #expect(try await fixture.row("Empty 3")?.spec?.specVersion == AutonomyTaskSpec.threeZoneSpecVersion)
        await fixture.remove()
    }

    @Test func readyAndNonHostItemsWithProtectedFilesSurfaceInDecisions() async throws {
        // Non-host project with a `[ready]` file tag whose predicted files hit universal protected paths (`AGENTS.md`).
        let fixture = try await Fixture("- [ ] **ReadyProtected** [ready]\n- [ ] **RawProtected** [raw]\n"), model = fixture.model
        try await fixture.pass()
        for title in ["ReadyProtected", "RawProtected"] {
            var row = try #require(try await fixture.row(title))
            row.phase = .groomed; row.groomedAt = Date()
            row.backlogStatus = title == "RawProtected" ? .ready : .needsDecision
            row.statusProvenance = title == "RawProtected" ? .groomerReadyLight : .fileTag
            row.spec = .init(summary: "S", predictedFiles: ["AGENTS.md"], touchesProtectedPaths: false, effort: "light", specVersion: AutonomyTaskSpec.currentSpecVersion)
            try await fixture.ledger.upsertBacklogWorkItem(row)
        }
        await model.refreshBacklogDecisions()
        #expect(Set(fixture.runtime.decisions.map(\.item.title)) == ["ReadyProtected", "RawProtected"])
        #expect(fixture.runtime.autoReadyLight.isEmpty && fixture.runtime.groomerReady.isEmpty)
        for entry in fixture.runtime.decisions {
            #expect(entry.protection == .confirmedProtected && entry.protectedFiles == ["AGENTS.md"])
            #expect(AutonomyDecisionsView.badges(entry, language: .english).contains("Protected files"))
        }
        await fixture.remove()
    }

    @Test func crashesComeFirstInTheQueue() async throws {
        let fixture = try await Fixture("- [ ] **Raw** [raw]\n- [ ] **Decide** [needs_decision]\n"), intake = fixture.model.autonomyIntake, id = fixture.base.project.id
        try await fixture.enable()
        intake.collect(.unexpectedRestart, .p1, code: "crash", projectID: id)
        intake.collect(.turnFailed, .p2, code: "turn.failed", projectID: id)
        await intake.settle()
        let items = AutonomyDecisionItem.decisionItems(grooming: fixture.runtime, intake: intake, projectID: id)
        #expect(items.map(\.isIncident) == [true, false, false])
        guard case .incident(let crash)? = items.first, case .backlog(_, isReady: true)? = items.last else { Issue.record("Wrong order"); return await fixture.remove() }
        #expect(crash.kind == .unexpectedRestart)
        #expect(AutonomyDecisionItem.decisionItems(grooming: fixture.runtime, intake: intake, projectID: UUID()).isEmpty)
        var other = try #require(intake.incidents.first { $0.kind == .turnFailed })
        for state in AutonomyIncidentState.allCases {
            other.state = state
            #expect(AutonomyDecisionItem.isDecisionIncident(other) == (state == .quarantined || state == .installedUnpublished), "\(state)")
        }
        await fixture.remove()
    }

    @Test func theReviewGoesOnWithoutGoingBack() {
        var queue = AutonomyDecisionQueue()
        queue.update(live: ["a", "b", "c"])
        #expect(queue.currentID == "a" && queue.position == 1)
        queue.pass("a", live: ["a", "b", "c"])
        #expect(queue.currentID == "b" && queue.position == 2)
        // Decided: the entry leaves the list, and the late answer of its button changes nothing. A new entry waits at the end.
        queue.update(live: ["new", "a", "c"])
        queue.pass("b", live: ["new", "a", "c"])
        #expect(queue.currentID == "c" && queue.position == 3 && queue.order == ["a", "b", "c", "new"])
        queue.pass("c", live: ["new", "a"])
        #expect(queue.currentID == "new")
        queue.pass("new", live: ["a"])
        #expect(queue.currentID == nil)
    }

    @Test func theDeckMovesBothWaysAndKeepsItsOrder() {
        var queue = AutonomyDecisionQueue()
        queue.update(live: ["a", "b", "c"])
        queue.step(-1, live: ["a", "b", "c"])
        #expect(queue.currentID == "a")
        queue.step(1, live: ["a", "b", "c"]); queue.step(1, live: ["a", "b", "c"]); queue.step(1, live: ["a", "b", "c"])
        #expect(queue.currentID == "c" && queue.passed.isEmpty)
        queue.step(-1, live: ["a", "b", "c"])
        // The settled item gives its place to the next one, and a new one waits at the end.
        queue.update(live: ["new", "a", "c"])
        #expect(queue.currentID == "c")
        queue.step(1, live: ["new", "a", "c"])
        #expect(queue.currentID == "new")
        // After the last one the deck goes back to what is left.
        queue.update(live: ["a"])
        #expect(queue.currentID == "a")
        queue.update(live: [])
        #expect(queue.currentID == nil)
    }

    @Test func theChosenOptionGoesIntoTheItem() async throws {
        let questions = [AutonomyDecisionQuestion(question: "Which?", options: ["A", "B"], recommendation: "a "), .init(question: "Open?")]
        #expect(AutonomyDecisionsModalView.decisionNote(questions, answers: [:], language: .english) == "Decision: Which? → A")
        #expect(AutonomyDecisionsModalView.decisionNote(questions, answers: [0: 1], language: .russian) == "Решение: Which? → B")
        #expect(AutonomyDecisionsModalView.decisionNote([questions[1]], answers: [:]) == nil)
        let fixture = try await Fixture("- [ ] **Decide** [needs_decision] — text\n- [ ] **Other** [needs_decision] — text\n")
        try await fixture.pass()
        let entries = fixture.runtime.decisions
        try #require(entries.count == 2)
        try await fixture.model.decideBacklogItem(entries[0], .ready, detailsAppend: "Decision: B")
        try await fixture.model.decideBacklogItem(entries[1], .deferred, detailsAppend: "Decision: B")
        #expect(try fixture.text() == "- [ ] **Decide** [ready] — text Decision: B\n- [ ] **Other** [deferred] — text\n")
        let row = try #require(try await fixture.row("Decide"))
        #expect(row.backlogStatus == .ready && row.statusProvenance == .userUI && row.userDecision?.note == "Decision: B" && fixture.runtime.decisions.isEmpty)
        await fixture.remove()
    }

    @Test func onlyAnOptionAboutTheItemSettlesIt() {
        for option in ["Close as duplicate", "**Close** as duplicate of X", "Закрыть как дубликат", "Close", "Закрыть.", "Close - already done", "Закрыть (уже сделано)", "Close this item", "Закрыть задачу как дубликат",
                       "Close it as obsolete", "Дубликат"] {
            #expect(AutonomyDecisionOutcome(option: option) == .close(resolution: nil), "\(option)")
        }
        for option in ["Defer", "Отложить", "Defer: after the release", "Отложить до релиза", "Postpone this task", "Отложить на потом"] { #expect(AutonomyDecisionOutcome(option: option) == .deferItem, "\(option)") }
        #expect(AutonomyDecisionOutcome(option: "Ждёт других") == .waitingExternal)
        for option in ["Close the panel on Escape", "Закрыть доступ по умолчанию", "Закрытый список", "Don't close", "Не закрывать", "Closed captions", "Close as the user types", "Defer loading of images", "Отложить загрузку картинок",
                       "Duplicate the row", "A", ""] {
            #expect(AutonomyDecisionOutcome(option: option) == .ready, "\(option)")
        }
        let questions = [AutonomyDecisionQuestion(question: "How?", options: ["Do it", "Defer"], recommendation: "Do it"), .init(question: "Same?", options: ["Keep", "Close as duplicate"], recommendation: nil)]
        #expect(AutonomyDecisionOutcome(questions, answers: [:], note: "n") == .ready)
        #expect(AutonomyDecisionOutcome(questions, answers: [0: 1], note: "n") == .deferItem)
        #expect(AutonomyDecisionOutcome(questions, answers: [0: 1, 1: 1], note: "n") == .close(resolution: "n"))
        for outcome in [AutonomyDecisionOutcome.close(resolution: nil), .deferItem, .waitingExternal] {
            #expect(AutonomyDecisionsModalView.outcomeTitle(outcome, language: .english) != AutonomyDecisionsModalView.outcomeTitle(.ready, language: .english))
            #expect(AutonomyDecisionsModalView.outcomeTitle(outcome, language: .russian) != AutonomyDecisionsModalView.outcomeTitle(outcome, language: .english))
        }
    }

    enum CloseWay: CaseIterable { case mac, webApprove, webClose }

    @Test(arguments: CloseWay.allCases) func closeAsDuplicateNeverStartsTheItem(_ way: CloseWay) async throws {
        let fixture = try await Fixture("- [ ] **Decide** [needs_decision] — text\n- [ ] **Later** [needs_decision] — text\n"), model = fixture.model, project = fixture.base.project.id
        // With an executor that would take a `ready` item.
        model.state.projects[0].autonomyMode = .branchOnly
        try await fixture.pass()
        for title in ["Decide", "Later"] {
            var row = try #require(try await fixture.row(title))
            row.spec = .init(summary: "S", decisionQuestions: [.init(question: "What now?", options: ["Do it", "Close as duplicate", "Defer"], recommendation: "Do it")])
            try await fixture.ledger.upsertBacklogWorkItem(row)
        }
        await model.refreshBacklogDecisions()
        func entry(_ title: String) throws -> AutonomyBacklogDecisionEntry { try #require(fixture.runtime.decisions.first { $0.item.title == title }) }
        func click(_ title: String, _ action: RemoteBacklogCard.Action, _ answers: [Int]? = nil) async throws {
            let card = try #require(model.remoteBacklogCards(projectID: project).first { $0.title == title })
            #expect(card.questions.first?.outcomes == ["ready", "close", "defer"])
            _ = try await model.executeRemote(.backlogAction(owner: "o", device: "d", project: project.uuidString, card: card.id, action: action, digest: card.digest, answers: answers))
        }
        let decide = try entry("Decide"), later = try entry("Later"), questions = try #require(decide.spec?.decisionQuestions)
        switch way {
        case .mac:
            let note = AutonomyDecisionsModalView.decisionNote(questions, answers: [0: 1], language: .english)
            try await model.applyBacklogDecision(decide, .init(questions, answers: [0: 1], note: note), detailsAppend: note)
            try await model.applyBacklogDecision(later, .init(questions, answers: [0: 2], note: nil))
        case .webApprove: try await click("Decide", .approve, [1]); try await click("Later", .approve, [2])
        case .webClose: try await click("Decide", .close); try await click("Later", .postpone)
        }
        let text = try fixture.text()
        #expect(text.contains("- [x] **Decide** [needs_decision] — text") && text.contains("- [ ] **Later** [deferred] — text\n") && !text.contains("[ready]"))
        #expect(text.contains("What now? → Close as duplicate") == (way != .webClose))
        #expect(try await fixture.row("Decide")?.backlogStatus != .ready)
        try await fixture.settle()
        #expect(fixture.runtime.decisions.isEmpty && model.autonomyBacklogExecutor.runs.isEmpty)
        #expect(try await fixture.ledger.activeBacklogRuns().isEmpty)
        await model.capabilityLedger.flush()
        let records = try await model.capabilityLedger.recent(days: 1).filter { $0.tool == BacklogHostWriter.tool }
        #expect(records.contains { $0.target == "close Decide" && $0.decision == .allowed } && !records.contains { $0.target?.hasPrefix("ready") == true })

        // The item is closed, so the old card closes nothing more.
        await #expect(throws: ClientFailure.self) { try await model.closeBacklogItem(decide) }
        await fixture.remove()
    }

    @Test func theWebDecidesOnlyWhatItSees() async throws {
        let fixture = try await Fixture("- [ ] **Decide** [needs_decision] — text\n- [ ] **Other** [needs_decision] — text\n"), model = fixture.model
        let project = fixture.base.project.id
        try await fixture.pass()
        func card(_ title: String) throws -> RemoteBacklogCard { try #require(model.remoteBacklogCards(projectID: project).first { $0.title == title }) }
        func click(_ card: RemoteBacklogCard, _ action: RemoteBacklogCard.Action, digest: String? = nil, input: String? = nil, in owner: UUID? = nil) async throws -> String {
            try await model.executeRemote(.backlogAction(owner: "o", device: "d", project: (owner ?? project).uuidString, card: card.id, action: action, digest: digest ?? card.digest, input: input))
        }
        let decide = try card("Decide")
        #expect(decide.category == "decisions" && decide.actions == ["approve", "postpone", "close"] && decide.batch == nil)
        let other: AppLanguage = L10n.language == .russian ? .english : .russian
        let texts = try #require(decide.texts?[other.rawValue])
        #expect(texts.tag == L10n.text("Нужно решение", "Needs a decision", language: other) && texts.title == nil && texts.detail == nil)
        await #expect(throws: RemoteFailure.self) { try await click(decide, .approve, in: UUID()) }
        await #expect(throws: RemoteFailure.self) { try await click(decide, .approve, digest: "old") }
        await #expect(throws: RemoteFailure.self) { try await click(decide, .deliver) }
        #expect(try await click(decide, .approve, input: "Do\nit") == "submitted")
        #expect(try await click(card("Other"), .postpone) == "submitted")
        #expect(try fixture.text() == "- [ ] **Decide** [ready] — text Decision: Do it\n- [ ] **Other** [deferred] — text\n")
        #expect(try await fixture.row("Decide")?.statusProvenance == .userUI)
        // The card is gone, so the same click has nothing to act on.
        await #expect(throws: RemoteFailure.self) { try await click(decide, .approve) }
        await fixture.remove()
    }

    @Test func aWebAnswerFillsNothingInForTheUser() throws {
        let questions = [AutonomyDecisionQuestion(question: "Which?", options: ["A", "B"], recommendation: "A"), .init(question: "Open?")]
        #expect(try WorkspaceModel.remoteDecisionNote(questions, answers: [1, -1], input: nil) == "Decision: Which? → B")
        #expect(try WorkspaceModel.remoteDecisionNote(questions, answers: [0], input: " and\nC ") == "Decision: Which? → A; and C")
        #expect(try WorkspaceModel.remoteDecisionNote(questions, answers: [-1], input: "C") == "Decision: C")
        #expect(try WorkspaceModel.remoteDecisionNote([questions[1]], answers: nil, input: nil) == nil)
        for answers in [nil, [], [-1], [2], [0, -1, 0]] as [[Int]?] {
            #expect(throws: RemoteFailure.self) { try WorkspaceModel.remoteDecisionNote(questions, answers: answers, input: nil) }
        }
    }

    @Test func untrustedTextGetsNoLinks() {
        let text = AutonomyDecisionsModalView.inlineMarkdown("- **Bold** [here](https://example.com) <b>x</b>\n![i](https://example.com/i.png)")
        #expect(String(text.characters).hasPrefix("• Bold here <b>x</b>"))
        #expect(text.runs.allSatisfy { $0.link == nil && $0.imageURL == nil })
        #expect(text.runs.contains { $0.inlinePresentationIntent == .stronglyEmphasized })
    }

    @Test func aQuestionGoesOutBesideTheDraft() async throws {
        let fixture = try await Fixture(""), coordinator = fixture.model.coordinator
        coordinator.composer.text = "Mine"
        #expect(await coordinator.sendDecisionQuestion("  ", subject: "Raw", projectName: "Shop") == nil)
        let id = try #require(await coordinator.sendDecisionQuestion("Why?", subject: "Raw", projectName: "Shop", context: ["Two\nways", ""]))
        #expect(coordinator.composer.text == "Mine" && !coordinator.isExpanded)
        let prompt = try #require(await fixture.base.agent.submitted.first?.prompt)
        #expect(prompt.contains("Вопрос о решении «Raw» (проект Shop).") && prompt.contains("Отвечай на русском") && prompt.contains("wiki/backlog.md"))
        #expect(prompt.contains("> Two ways\n\nWhy?") && prompt.contains("Raw") && !prompt.contains("Mine"))
        let englishPrompt = OverviewCoordinator.decisionQuestionText("Why?", subject: "Raw", projectName: "Shop", context: ["Two ways"], language: .english)
        #expect(englishPrompt.contains("A question about the decision") && englishPrompt.contains("Reply in English") && englishPrompt.contains("wiki/backlog.md"))
        let items = [TranscriptItem(id: id, kind: "user", text: "Why?"), .init(id: "1", kind: "assistant", text: "Because"), .init(id: "2", kind: "user", text: "Next"),
                     .init(id: "3", kind: "assistant", text: "Other")]
        #expect(AutonomyDecisionDiscussion.reply(to: id, in: items) == "Because" && AutonomyDecisionDiscussion.reply(to: "none", in: items) == nil)
        await fixture.remove()
    }

    @Test func staleDecisionCardsAreRemovedOnModalOpenAndPeriodicSweep() async throws {
        let backlog = """
        - [ ] **Resolve me in chat** [needs_decision]
        - [ ] **Defer me later** [needs_decision]
        - [ ] **Keep me waiting** [needs_decision]
        """
        let fixture = try await Fixture(backlog), id = fixture.base.project.id
        try await fixture.pass()
        #expect(fixture.runtime.decisions.map(\.item.title) == ["Resolve me in chat", "Defer me later", "Keep me waiting"])

        // Closed in a separate chat -> modal-open reconciliation removes it immediately without waiting for the 5m poll.
        try fixture.write("""
        - [x] **Resolve me in chat** [needs_decision]
        - [ ] **Defer me later** [needs_decision]
        - [ ] **Keep me waiting** [needs_decision]
        """)
        await fixture.model.reconcileBacklogDecisionCards(projectID: id)
        #expect(fixture.runtime.decisions.map(\.item.title) == ["Defer me later", "Keep me waiting"])

        // Deferred externally -> periodic coordinator sweep removes it automatically.
        try fixture.write("""
        - [x] **Resolve me in chat** [needs_decision]
        - [ ] **Defer me later** [deferred]
        - [ ] **Keep me waiting** [needs_decision]
        """)
        fixture.model.planQueue.runPeriodicSweep()
        try await fixture.settle()
        #expect(fixture.runtime.decisions.map(\.item.title) == ["Keep me waiting"])

        // Separate chat started for the remaining item -> modal-open reconciliation removes it too.
        let index = try #require(fixture.model.state.chats.firstIndex { !$0.isCoordinator })
        fixture.model.state.chats[index].title = "Keep me waiting"
        await fixture.model.reconcileBacklogDecisionCards(projectID: id)
        #expect(fixture.runtime.decisions.isEmpty)
        await fixture.remove()
    }

    @Test func staleCardsLeaveTheQueueOrder() {
        var queue = AutonomyDecisionQueue()
        queue.update(live: ["a", "b", "c"])
        #expect(queue.currentID == "a" && queue.order == ["a", "b", "c"] && queue.position == 1)
        // "c" was resolved elsewhere: neither passed nor current, so it leaves the order and count.
        queue.update(live: ["a", "b"])
        #expect(queue.currentID == "a" && queue.order == ["a", "b"] && queue.position == 1)
        // All remaining cards become stale: queue finishes.
        queue.update(live: [])
        #expect(queue.currentID == nil)
    }

    @Test func modalDismissHandlesEscapeAndBackdropClick() {
        let content = CGRect(x: 0, y: 0, width: 1200, height: 760)
        // Escape without modifiers in modal or parent window closes the modal.
        #expect(AutonomyDecisionsModalDismiss.shouldDismissOnKeyDown(
            keyCode: AutonomyDecisionsModalDismiss.escapeKeyCode, isRepeat: false, modifiers: [],
            inModalOrParent: true, covered: false, hasMarkedText: false
        ))
        // Non-Escape, repeats, modifiers, child popovers, IME composition, or unrelated windows do not close it.
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnKeyDown(
            keyCode: 36, isRepeat: false, modifiers: [], inModalOrParent: true, covered: false, hasMarkedText: false
        ))
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnKeyDown(
            keyCode: AutonomyDecisionsModalDismiss.escapeKeyCode, isRepeat: true, modifiers: [],
            inModalOrParent: true, covered: false, hasMarkedText: false
        ))
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnKeyDown(
            keyCode: AutonomyDecisionsModalDismiss.escapeKeyCode, isRepeat: false, modifiers: [.command],
            inModalOrParent: true, covered: false, hasMarkedText: false
        ))
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnKeyDown(
            keyCode: AutonomyDecisionsModalDismiss.escapeKeyCode, isRepeat: false, modifiers: [],
            inModalOrParent: false, covered: false, hasMarkedText: false
        ))
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnKeyDown(
            keyCode: AutonomyDecisionsModalDismiss.escapeKeyCode, isRepeat: false, modifiers: [],
            inModalOrParent: true, covered: true, hasMarkedText: false
        ))
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnKeyDown(
            keyCode: AutonomyDecisionsModalDismiss.escapeKeyCode, isRepeat: false, modifiers: [],
            inModalOrParent: true, covered: false, hasMarkedText: true
        ))

        // Left-click on the dimmed parent content area closes the modal; clicks inside the sheet, titlebar, or when covered do not.
        #expect(AutonomyDecisionsModalDismiss.shouldDismissOnBackdropClick(
            isParentWindow: true, locationInParent: CGPoint(x: 40, y: 120), parentContentRect: content, covered: false
        ))
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnBackdropClick(
            isParentWindow: false, locationInParent: CGPoint(x: 40, y: 120), parentContentRect: content, covered: false
        ))
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnBackdropClick(
            isParentWindow: true, locationInParent: CGPoint(x: 40, y: 780), parentContentRect: content, covered: false
        ))
        #expect(!AutonomyDecisionsModalDismiss.shouldDismissOnBackdropClick(
            isParentWindow: true, locationInParent: CGPoint(x: 40, y: 120), parentContentRect: content, covered: true
        ))
    }
}
