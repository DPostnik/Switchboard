import AgentContract
import AppKit
import Foundation
import SwiftUI
import Testing
@testable import AppCore
@testable import AppUI

/// Two projects: `on` allows autonomy, `off` has the default.
@MainActor private struct IntakeFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("autonomy-" + UUID().uuidString)
    let model: WorkspaceModel, on: Project, off: Project
    var intake: AutonomyIncidentIntake { model.autonomyIntake }

    init() {
        model = WorkspaceModel(store: AppStore(file: root.appendingPathComponent("store.sqlite")),
                               capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("capability.sqlite")),
                               summaryResources: nil, jobStore: JobStore(file: root.appendingPathComponent("jobs.json")))
        var on = Project(path: root.appendingPathComponent("on").path)
        on.autonomyMode = .groomingOnly
        self.on = on; off = Project(path: root.appendingPathComponent("off").path)
        model.state.projects = [on, off]
        model.state.chats = [on, off].map { project in
            var chat = Chat(session: .init(connection: .appClaude, nativeID: project.name), projectID: project.id, title: project.name, model: "claude")
            chat.id = project.name
            return chat
        }
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
    func receive(_ payload: AgentEvent.Payload, in chat: String) async {
        await model.receive(.init(session: .init(connection: .appClaude, nativeID: chat), payload: payload), from: .appClaude)
    }
    func incidents() async -> [AutonomyIncident] { await intake.settle(); return intake.incidents }
}
private func completion(_ status: AgentExecutionOutcome, error: String? = nil, limited: Bool = false) -> AgentTurnCompletion {
    AgentTurnCompletion(id: "turn", status: status, hasError: status != .completed && status != .cancelled, error: error,
                        history: AgentHistoryTurn(id: "turn", items: [], startedAt: nil, completedAt: nil, duration: nil, isComplete: true),
                        usageLimit: limited ? AgentUsageLimitStop(resetsAt: nil) : nil)
}

@MainActor struct AutonomyIncidentIntakeTests {
    @Test func aProjectWithoutAutonomyIsRefusedBeforeItsTextIsRead() async throws {
        let fixture = IntakeFixture(), intake = fixture.intake; defer { fixture.remove() }
        var reads = 0
        func text() -> String? { reads += 1; return "private" }
        #expect(!intake.collect(.turnFailed, .p2, code: "c", chatID: "off", detail: text))
        #expect(!intake.collect(.turnFailed, .p2, code: "c", projectID: fixture.off.id, detail: text))
        // The chat decides, not the project a caller names; a chat nobody knows may belong to any project.
        #expect(!intake.collect(.turnFailed, .p2, code: "c", chatID: "off", projectID: fixture.on.id, detail: text))
        #expect(!intake.collect(.turnFailed, .p2, code: "c", chatID: "gone", detail: text))
        // Every source of the same project.
        intake.turnFinished(chatID: "off", completion: completion(.failed, error: "private"), stopRequested: false)
        intake.jobFinished(projectID: fixture.off.id, status: .failed, output: "private")
        for _ in 0..<9 { intake.capabilityUsed(.init(tool: "Bash", capability: .shell, target: "private", decision: .denied), chatID: "off") }
        intake.receive(.init(category: "x", severity: .fault, code: "c", projectID: fixture.off.id, chatID: nil, redactedDetail: "private", metadataOnly: false))
        intake.receive(.init(category: "x", severity: .fault, code: "c", projectID: nil, chatID: "off", redactedDetail: nil, metadataOnly: true))
        #expect(await fixture.incidents().isEmpty && reads == 0)
        // Without a project only metadata stays, and the text is not even asked for.
        #expect(intake.collect(.diagnosticError, .p1, code: "c", detail: text))
        let system = try #require(await fixture.incidents().first)
        #expect(system.metadataOnly && system.detail == nil && reads == 0)
        #expect(intake.collect(.turnFailed, .p2, code: "c", chatID: "on", detail: text) && reads == 1)
        #expect(await fixture.incidents().map(\.detail).contains("private"))
    }

    @Test func anErrorIsAnIncidentAtOnceAndAWarningOnlyWhenItRepeats() async {
        let fixture = IntakeFixture(); defer { fixture.remove() }
        let diagnostics = AutonomyDiagnostics()
        fixture.intake.start(diagnostics: diagnostics)
        func settled(_ count: Int) async -> [AutonomyIncident] {
            for _ in 0..<200 where await fixture.incidents().count < count { try? await Task.sleep(for: .milliseconds(10)) }
            return await fixture.incidents()
        }
        // The autonomy code's own failures would feed themselves.
        diagnostics.emit(category: "autonomy", severity: .fault, code: "self")
        for _ in 0..<2 { diagnostics.emit(category: "remote", severity: .warning, code: "slow") }
        diagnostics.emit(category: "remote", severity: .error, code: "broken", redactedDetail: "text without a project")
        var found = await settled(1)
        #expect(found.map(\.code) == ["remote.broken"] && found[0].detail == nil && found[0].severity == .p1)
        diagnostics.emit(category: "remote", severity: .warning, code: "slow")
        found = await settled(2)
        #expect(Set(found.map(\.kind)) == [.diagnosticError, .diagnosticWarningBurst])
        diagnostics.emit(category: "remote", severity: .error, code: "leak", projectID: fixture.on.id, redactedDetail: "API_KEY=abcdef123456")
        found = await settled(3)
        #expect(found.first { $0.code == "remote.leak" }?.detail == "API_KEY=[REDACTED]")
    }

    @Test func onlyRealFailuresOfATurnAreReported() async {
        let fixture = IntakeFixture(), intake = fixture.intake; defer { fixture.remove() }
        for ended in [completion(.completed), completion(.cancelled), completion(.uncertain, error: "lost"), completion(.failed, limited: true)]
            + ["Rate limit reached", "HTTP 429", "API Error: 529 overloaded", "The request timed out", "read ECONNRESET", "Network is unreachable",
               "You've hit your session limit", "Достигнут лимит"].map({ completion(.failed, error: $0) }) {
            intake.turnFinished(chatID: "on", completion: ended, stopRequested: false)
        }
        intake.turnFinished(chatID: "on", completion: completion(.failed, error: "killed"), stopRequested: true)
        for status in [JobRunStatus.completed, .interrupted, .uncertain, .skipped] { intake.jobFinished(projectID: fixture.on.id, status: status, output: "x") }
        intake.jobFinished(projectID: fixture.on.id, status: .failed, output: "usage limit")
        #expect(await fixture.incidents().isEmpty)
        // Through the event the engine sends.
        await fixture.receive(.started(turn: "turn"), in: "on")
        await fixture.receive(.completed(completion(.failed, error: "Tool schema is invalid")), in: "on")
        intake.jobFinished(projectID: fixture.on.id, status: .failed, output: "Exit code 1")
        let found = await fixture.incidents()
        #expect(Set(found.map(\.kind)) == [.turnFailed, .scheduledJobFailed] && found.allSatisfy { $0.occurrences == 1 })
        #expect(found.first { $0.kind == .turnFailed }?.detail == "Tool schema is invalid")
    }

    @Test func aRepeatedDenialAndANewlyFailedBuildAreReported() async throws {
        let fixture = IntakeFixture(), intake = fixture.intake; defer { fixture.remove() }
        let denied = AgentCapabilityRecord(tool: "Bash", capability: .shell, target: "git push", decision: .denied)
        for _ in 0..<4 { await fixture.receive(.capability(denied), in: "on") }
        #expect(await fixture.incidents().isEmpty)
        await fixture.receive(.capability(denied), in: "on")
        #expect(await fixture.incidents().map(\.detail) == ["Bash: git push"])

        func status(_ batch: String) throws -> VerificationStatus {
            try .decode(Data(#"{"schemaVersion":1,"tasks":[{"id":"t","title":"Fix","status":"failed","blocker":"2 tests failed","batch_id":"b"}],"batches":[{"id":"b","status":"\#(batch)","created_at":1}]}"#.utf8))
        }
        // How things stood at launch is not news.
        intake.verificationChanged(projectID: fixture.on.id, from: nil, to: try status("failed"))
        intake.verificationChanged(projectID: fixture.on.id, from: try status("failed"), to: try status("failed"))
        #expect(await fixture.incidents().count == 1)
        intake.verificationChanged(projectID: fixture.on.id, from: try status("running"), to: try status("failed"))
        #expect(await fixture.incidents().first { $0.kind == .verificationFailed }?.detail == "Fix: 2 tests failed")
    }

    /// task-231: the hung command hid the stuck turn and held the restart, and nothing said so.
    @Test func aStalledTaskIsMarkedAndReportedOnceAndNeverStopped() async throws {
        let fixture = IntakeFixture(), model = fixture.model; defer { fixture.remove() }
        let start = Date()
        func task(activity: Date, telemetry: Bool = true) -> AgentBackgroundTask {
            AgentBackgroundTask(id: "task-231", kind: .shell, title: "swift test", startedAt: start, lastActivityAt: activity, hasProgressTelemetry: telemetry)
        }
        func check(after seconds: TimeInterval) {
            model.backgroundTaskWatch.lastCheck = start.addingTimeInterval(seconds - BackgroundTaskWatch.checkInterval)
            model.checkBackgroundTasks(now: start.addingTimeInterval(seconds))
        }
        for chat in ["on", "off"] { await fixture.receive(.backgroundTasks([task(activity: start.addingTimeInterval(60))]), in: chat) }
        // An older report does not take activity back.
        await fixture.receive(.backgroundTasks([task(activity: start)]), in: "on")
        #expect(model.backgroundTasks["on"]?.first?.lastActivityAt == start.addingTimeInterval(60))
        check(after: 1259)
        #expect(model.activity.stalledBackgroundTasks.isEmpty)
        for seconds in [1260.0, 1320, 1380] { check(after: seconds) }
        #expect(model.activity.stalledBackgroundTasks == ["on": ["task-231"], "off": ["task-231"]])
        let found = await fixture.incidents()
        #expect(found.map(\.kind) == [.backgroundTaskStalled] && found[0].chatID == "on" && found[0].occurrences == 1)
        #expect(model.backgroundTasks["on"]?.first?.status == .running && model.stoppingTasks.isEmpty)
        #expect(!model.activity.hasLiveBackgroundActivity(for: "on") && model.activity.hasBackgroundActivity(for: "on"))
        model.activity.replaceSubagents(["on": [AgentSubagent(id: "s", title: "s", type: nil, prompt: "", background: true, depth: 1, startedAt: start)]])
        #expect(model.activity.hasLiveBackgroundActivity(for: "on"))
        // New output clears the mark at once.
        await fixture.receive(.backgroundTasks([task(activity: Date().addingTimeInterval(5))]), in: "on")
        #expect(model.activity.stalledBackgroundTasks["on"] == nil)
        // A task without progress reports gets a note after an hour, never a mark.
        await fixture.receive(.backgroundTasks([]), in: "on")
        await fixture.receive(.backgroundTasks([task(activity: start, telemetry: false)]), in: "on")
        check(after: 3601)
        #expect(model.activity.stalledBackgroundTasks["on"] == nil)
        #expect(await fixture.incidents().first { $0.kind == .backgroundTaskLongRunning }?.severity == .info)
    }

    @Test func aStalledTaskStopsHidingAStuckTurnOnlyWithAutonomyOrAPendingRestart() async {
        let fixture = IntakeFixture(), model = fixture.model; defer { fixture.remove(); model.stopAllTurnStallWatches() }
        let start = Date()
        for chat in ["on", "off"] {
            await fixture.receive(.started(turn: chat), in: chat)
            await fixture.receive(.backgroundTasks([AgentBackgroundTask(id: "b", kind: .shell, title: "b", startedAt: start, hasProgressTelemetry: true)]), in: chat)
        }
        func check(after seconds: TimeInterval) -> Set<String> {
            let now = start.addingTimeInterval(seconds)
            model.backgroundTaskWatch.lastCheck = now; model.turnStallClock.lastCheck = now
            model.checkBackgroundTasks(now: now); model.checkStalledTurns(now: now)
            return Set(model.activity.turnStalls.keys)
        }
        #expect(check(after: 1000).isEmpty)
        #expect(check(after: 5000) == ["on"])
        model.restartRequested = true
        defer { model.restartRequested = false }
        #expect(check(after: 5001) == ["on"])
        #expect(check(after: 9000) == ["on", "off"])
    }

    @Test func incidentsAddNothingToOverviewAndLeaveWhenDismissed() async throws {
        let fixture = IntakeFixture(), intake = fixture.intake; defer { fixture.remove() }
        func height(width: CGFloat = 900, project: UUID? = nil) -> CGFloat {
            _ = NSApplication.shared
            let host = NSHostingView(rootView: OverviewHomeTiles(model: fixture.model, projectID: project).frame(width: width))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }
        let empty = height()
        for index in 0..<12 {
            intake.collect(.turnFailed, .p2, code: "c\(index)", chatID: "on") { String(repeating: "A long reason of the failure. ", count: 20) }
        }
        let found = await fixture.incidents()
        #expect(found.count == 12)
        // The app works on these by itself; only an incident that waits for the user is a decision.
        #expect(height() == empty && height(project: fixture.on.id) == height(project: fixture.off.id))
        #expect(OverviewCategory.allCases.allSatisfy { fixture.model.overviewCategories(projectID: nil).count($0) == 0 })
        for width: CGFloat in [900, 420] { #expect(height(width: width) <= 190, "\(width)") }
        for incident in found { intake.dismiss(incident.id) }
        #expect(await fixture.incidents().isEmpty)
        #expect(try await intake.ledger.incident(found[0].id)?.state == .ignored)
        for kind in AutonomyIncidentKind.allCases {
            #expect(AutonomyIncidentsView.title(kind, language: .russian) != AutonomyIncidentsView.title(kind, language: .english))
        }
    }
}
