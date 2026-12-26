import AgentContract
import Foundation
import Testing
@testable import AppCore
@testable import AppUI

/// An app model with its own data folder, an installed watchdog, a staged build and a batch that awaits live confirmation.
@MainActor private final class WatchdogFixture {
    let automation: CoordinatorAutomationFixture
    let nonce = "0A1B2C3D-0000-4000-8000-000000000001"
    let launches = Launches()
    var restart: AutonomousRestart
    let incident: UUID
    let delegate = AppDelegate()

    final class Launches: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [[String]] = []
        func add(_ arguments: [String]) { lock.withLock { all.append(arguments) } }
        var arguments: [[String]] { lock.withLock { all } }
    }

    var model: WorkspaceModel { automation.model }
    var watchdog: AutonomyWatchdog { model.autonomyWatchdog.watchdog }
    var ledger: AutonomyLedger { model.autonomyIntake.ledger }
    var projectPath: String { automation.project.path }
    var pending: URL { watchdog.pendingBundle(nonce) }

    init() async throws {
        automation = try await CoordinatorAutomationFixture()
        let model = automation.model, root = automation.root, nonce = nonce, launches = launches
        model.state.projects[0].autonomyMode = .groomingOnly
        model.hostBundle = (root.appendingPathComponent("build/\(AppIdentity.bundleName)"), nil)
        let runtime = model.autonomyWatchdog
        runtime.boot = nil
        runtime.stability = .milliseconds(10)
        runtime.readSignature = { _ in .init(teamID: "TEAM", cdHash: String(repeating: "a", count: 40)) }
        runtime.launcher = { launches.add($0) }
        try await model.store.save(model.state)
        await model.boot()
        await model.awaitBootReadiness()
        await model.launchConnectTask?.value
        let script = root.appendingPathComponent("bundled.sh")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        model.installAutonomyWatchdog(from: script)
        let staged = runtime.watchdog.pendingBundle(nonce)
        try FileManager.default.createDirectory(at: staged, withIntermediateDirectories: true)
        try Data("new".utf8).write(to: staged.appendingPathComponent("app"))
        incident = try await model.autonomyIntake.ledger.record(
            AutonomySignal(kind: .turnFailed, severity: .p2, code: "x", projectID: automation.project.id, detail: "d")).id
        restart = AutonomousRestart(bootNonce: nonce, incidentID: incident, batchID: "batch-1", treeSHA: "tree",
                                    bundleSHA256: try AutonomyWatchdog.bundleSHA256(at: staged))
        let queue = URL(fileURLWithPath: automation.project.path).appendingPathComponent(".build/verification")
        try FileManager.default.createDirectory(at: queue, withIntermediateDirectories: true)
        try Data(#"{"schemaVersion":1,"tasks":[{"id":"t","status":"awaiting_live","batch_id":"batch-1"}]}"#.utf8).write(to: queue.appendingPathComponent("status.json"))
        model.verificationObserver.start(model: model)
        delegate.model = model
        delegate.restart.start(delegate: delegate)
    }
    func finish() async {
        delegate.restart.cancel()
        model.autonomyWatchdog.task?.cancel()
        model.verificationObserver.stop()
        await model.shutdown()
        await automation.remove()
    }

    var rolledBack: [VerificationHostDirectives.RolledBackBatch] {
        get throws {
            let file = URL(fileURLWithPath: projectPath).appendingPathComponent(".build/verification/host-directives.json")
            return try JSONDecoder().decode(VerificationHostDirectives.self, from: Data(contentsOf: file)).rolledBackBatches
        }
    }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
    func report(_ reason: String, ips: String? = nil) throws {
        let text = #"{"reason": "\#(reason)", "boot_nonce": "\#(nonce)", "timestamp": 5\#(ips.map { #", "ips": "\#($0)""# } ?? "")}"#
        try Data(text.utf8).write(to: watchdog.reportFile)
    }
    func recordDeployment() async throws {
        try await ledger.recordDeployment(.init(bootNonce: nonce, incidentID: incident, batchID: "batch-1", treeSHA: "tree", bundleSHA256: "h", issued: Date()))
    }
}

@Suite @MainActor struct AutonomyWatchdogTests {
    @Test func aManualRestartNeverTouchesTheStagedAutonomousBuild() async throws {
        let fixture = try await WatchdogFixture(), restart = fixture.delegate.restart
        #expect(restart.enqueueAutonomousRestart(fixture.restart))
        #expect(restart.requested && restart.kind == .autonomousWatchdog(fixture.restart))
        restart.record(requester: nil, chats: [])
        #expect(restart.requested && restart.kind == .manual)
        #expect(!restart.enqueueAutonomousRestart(fixture.restart) && restart.kind == .manual)
        restart.cancel()
        #expect(fixture.exists(fixture.pending) && fixture.launches.arguments.isEmpty)
        #expect(try await fixture.ledger.deployments().isEmpty)
        #expect(!AppRestartController.hasPendingBundle(for: fixture.model.hostBundle.bundle))
        #expect(!AppRestartController.helperScript.contains("watchdog"))
        // The running build is not confirmed yet, so a second one must wait.
        fixture.model.autonomyWatchdog.boot = .init(arguments: ["--watchdog-boot-nonce", "n", "--watchdog-attempt", "1"])
        #expect(!restart.enqueueAutonomousRestart(fixture.restart) && !restart.requested)
        await fixture.finish()
    }

    @Test func aPreparedRestartIsRecordedAndLaunchedOnce() async throws {
        let fixture = try await WatchdogFixture(), folder = fixture.model.hostBundle.bundle.deletingLastPathComponent().path
        let handOver = try await fixture.model.prepareAutonomousRestart(fixture.restart)
        #expect(try await fixture.ledger.deployment(fixture.nonce)?.state == .restartIssued)
        #expect(fixture.exists(fixture.watchdog.snapshot(fixture.nonce).appendingPathComponent("complete.json")) && fixture.launches.arguments.isEmpty)
        try handOver.launch()
        #expect(throws: (any Error).self) { try handOver.launch() }
        let arguments = try #require(fixture.launches.arguments.first)
        #expect(fixture.launches.arguments.count == 1 && arguments.contains(fixture.pending.path))
        #expect(arguments.contains(folder + "/.replaced/Switchboard-\(fixture.nonce).app") && arguments.contains(folder + "/.quarantined"))
        await fixture.finish()
    }

    @Test(arguments: ["backup", "bundle", "script", "signature", "busy"]) func aFailureBeforeShutdownKeepsTheAppOpen(_ failure: String) async throws {
        let fixture = try await WatchdogFixture(), model = fixture.model
        switch failure {
        case "backup": try FileManager.default.createDirectory(at: fixture.watchdog.snapshot(fixture.nonce), withIntermediateDirectories: true)
        case "bundle": try Data("changed".utf8).write(to: fixture.pending.appendingPathComponent("app"))
        case "script": model.state.autonomyWatchdogSHA256 = "other"
        case "signature": model.autonomyWatchdog.readSignature = { _ in throw AutonomyWatchdog.Failure.signature }
        default: await model.receive(.init(session: model.chat("a")?.nativeSession, payload: .started(turn: "t")))
        }
        await #expect(throws: (any Error).self) { try await model.prepareAutonomousRestart(fixture.restart) }
        await model.abandonAutonomousRestart(fixture.restart)
        #expect(!fixture.exists(fixture.pending.deletingLastPathComponent()) && !fixture.exists(fixture.watchdog.snapshot(fixture.nonce)))
        #expect(try fixture.rolledBack.map(\.batch_id) == ["batch-1"] && fixture.rolledBack.first?.reason == "preflight_or_backup_failed")
        #expect(try await fixture.ledger.incident(fixture.incident)?.state == .quarantined)
        #expect(model.state.autonomyCircuitBreaker == nil && fixture.launches.arguments.isEmpty)
        #expect(try await fixture.ledger.deployments().isEmpty)
        await fixture.finish()
    }

    @Test func aQuitBeforeTheConfirmationIsNotACrash() async throws {
        let fixture = try await WatchdogFixture(), model = fixture.model
        model.markWatchdogCleanQuit()
        #expect(!fixture.exists(fixture.watchdog.folder.appendingPathComponent("clean-quit-\(fixture.nonce)")))
        model.autonomyWatchdog.boot = .init(arguments: ["--watchdog-boot-nonce", fixture.nonce, "--watchdog-attempt", "1"])
        try await fixture.recordDeployment()
        model.markWatchdogStart()
        model.markWatchdogCleanQuit()
        #expect(fixture.exists(fixture.watchdog.folder.appendingPathComponent("clean-quit-\(fixture.nonce)")) && model.autonomyWatchdog.boot == nil)
        // The next, unwatched start reads the end from the journal of the script.
        try Data(#"{"phase": "clean_quit"}"#.utf8).write(to: fixture.watchdog.journal(fixture.nonce))
        await model.settleOldDeployments()
        #expect(try await fixture.ledger.deployment(fixture.nonce)?.state == .cleanQuit)
        await fixture.finish()
    }

    @Test func aWorkingStartIsConfirmed() async throws {
        let fixture = try await WatchdogFixture(), model = fixture.model
        model.autonomyWatchdog.boot = .init(arguments: ["--watchdog-boot-nonce", fixture.nonce, "--watchdog-attempt", "1"])
        try await fixture.recordDeployment()
        model.markWatchdogStart()
        let health = fixture.watchdog.folder.appendingPathComponent("health-\(fixture.nonce)-attempt-1.json")
        let connection = fixture.automation.connection
        model.agentStates[connection]?.connected = false
        let waiting = Task { await model.confirmWatchdogStart() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!fixture.exists(health) && fixture.exists(fixture.watchdog.folder.appendingPathComponent("boot-pid-\(fixture.nonce)-attempt-1")))
        model.agentStates[connection]?.connected = true
        await waiting.value
        #expect(fixture.exists(health) && model.autonomyWatchdog.boot == nil)
        #expect(try await fixture.ledger.deployment(fixture.nonce)?.state == .healthy)
        await fixture.finish()
    }

    @Test func aFailedStartIsStoredOnceBeforeItsReportGoes() async throws {
        let fixture = try await WatchdogFixture(), model = fixture.model, crashes = fixture.automation.root
        let secret = "ghp_" + String(repeating: "a", count: 36)
        try Data("crash \(secret)\n".utf8).write(to: crashes.appendingPathComponent("Switchboard-1.ips"))
        try await fixture.recordDeployment()
        try fixture.report("crash_loop", ips: "Switchboard-1.ips")
        await model.ingestWatchdogReport(crashReports: crashes)
        #expect(fixture.watchdog.report() == nil)
        let incident = try #require(try await fixture.ledger.open().first { $0.code == "watchdog.crash_loop" })
        #expect(incident.severity == .p0 && incident.detail?.contains("crash [REDACTED]") == true && incident.occurrences == 1)
        #expect(try await fixture.ledger.incident(fixture.incident)?.state == .quarantined)
        #expect(try await fixture.ledger.deployment(fixture.nonce)?.state == .rolledBack)
        #expect(try await model.store.load().autonomyCircuitBreaker?.isOpen == true)
        #expect(try fixture.rolledBack.map(\.reason) == ["crash_loop"])
        let row = try #require(try await model.capabilityLedger.recent(days: 1).first { $0.reason == "autonomySelfBrickRolledBack" })
        #expect(row.source == "autonomy" && row.tool == "autonomy_watchdog" && row.requestID == fixture.nonce)

        // The app died after it stored the result and before it deleted the report.
        try fixture.report("crash_loop", ips: "Switchboard-1.ips")
        await model.ingestWatchdogReport(crashReports: crashes)
        #expect(fixture.watchdog.report() == nil)
        #expect(try await fixture.ledger.incident(incident.id)?.occurrences == 1)
        #expect(try await model.capabilityLedger.recent(days: 1).filter { $0.reason == "autonomySelfBrickRolledBack" }.count == 1)
        await fixture.finish()
    }

    @Test func aRestartThatNeverStartedTheBuildOnlyQuarantines() async throws {
        let fixture = try await WatchdogFixture(), model = fixture.model
        try await fixture.recordDeployment()
        try fixture.report("pending_integrity_mismatch")
        await model.ingestWatchdogReport()
        #expect(fixture.watchdog.report() == nil && model.state.autonomyCircuitBreaker == nil)
        #expect(try await fixture.ledger.incident(fixture.incident)?.state == .quarantined)
        #expect(try await fixture.ledger.deployment(fixture.nonce)?.state == .aborted)
        #expect(try await fixture.ledger.open().count == 1)
        #expect(try fixture.rolledBack.map(\.batch_id) == ["batch-1"])
        await fixture.finish()
    }

    @Test func settingsShowWhetherTheInstalledScriptIsTheBundledOne() async throws {
        let fixture = try await WatchdogFixture(), model = fixture.model, installed = try #require(model.state.autonomyWatchdogSHA256)
        #expect(model.autonomyWatchdogStatus(bundled: installed) == .current && model.autonomyWatchdogStatus(bundled: "newer") == .changed)
        model.state.autonomyWatchdogSHA256 = nil
        #expect(model.autonomyWatchdogStatus(bundled: installed) == .changed)
        try FileManager.default.removeItem(at: fixture.watchdog.installedScript)
        #expect(model.autonomyWatchdogStatus(bundled: installed) == .notInstalled)
        model.installAutonomyWatchdog(from: nil)
        #expect(model.autonomyWatchdogError != nil && model.state.autonomyWatchdogSHA256 == nil)
        for status in [AutonomyWatchdogStatus.notInstalled, .current, .changed] {
            #expect(status.title(language: .russian) != status.title(language: .english))
            #expect(status.installTitle(language: .russian) != status.installTitle(language: .english))
        }
        await fixture.finish()
    }

    @Test func aBlockedProtectedPathIsRecorded() async throws {
        let fixture = try await WatchdogFixture(), model = fixture.model
        await model.recordProtectedPathBlock([], incidentID: nil, projectID: nil)
        await model.recordProtectedPathBlock([.init(path: "AGENTS.md", reason: .protected(pattern: "AGENTS.md"))], incidentID: fixture.incident,
                                             projectID: fixture.automation.project.id)
        let rows = try await model.capabilityLedger.recent(days: 1).filter { $0.source == "autonomy" }
        #expect(rows.count == 1 && rows.first?.reason == "autonomyProtectedPathBlocked" && rows.first?.decision == .denied && rows.first?.target == "AGENTS.md")
        await fixture.finish()
    }
}
