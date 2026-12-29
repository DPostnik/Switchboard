import AgentContract
import Darwin
import Foundation
import TestSupport
import Testing
@testable import AppCore
@testable import AppUI

private typealias Runner = AutonomyVerificationRunner
private typealias Failure = AutonomyVerificationFailure
private typealias Controller = AutonomySelfCheckController
private let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardizedFileURL

private func temporaryFolder(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// The rig itself. Only `swift test` inside `nono` is replaced: one sandbox cannot start inside another.
@Suite @MainActor struct AutonomySelfCheckRigTests {
    @MainActor private final class Tests {
        var commands: [Runner.Command] = [], hadBuild: [Bool] = []
        /// What `swift test` would do with the checkout, as far as the scenarios depend on it.
        func run(_ command: Runner.Command) -> Runner.Completion {
            let slot = URL(fileURLWithPath: command.directory), object = slot.appendingPathComponent(".build/object")
            commands.append(command); hadBuild.append(FileManager.default.fileExists(atPath: object.path))
            #expect(command.stage == .tests && command.sandbox.blocksNetwork)
            #expect(command.sandbox.command(command.executable, command.arguments).arguments.contains("--block-net"))
            #expect(slot.lastPathComponent == "slot-0" && FileManager.default.fileExists(atPath: slot.appendingPathComponent("Package.swift").path))
            do {
                try FileManager.default.createDirectory(at: object.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data("warm".utf8).write(to: object)
            } catch { Issue.record(error) }
            return .init(status: 0, log: "Test run with 1 test in 1 suite passed")
        }
    }
    private func check(_ scenario: AutonomySelfCheckScenario, _ body: (AutonomySelfCheckReport.ScenarioResult, Tests, _ repository: URL) async throws -> Void) async throws {
        let root = try temporaryFolder("self-check"), tests = Tests()
        defer { _ = Runner.removeTree(root.path) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("resources/SandboxRuntime"), withIntermediateDirectories: true)
        try Data().write(to: root.appendingPathComponent("resources/SandboxRuntime/mcp_relay.py"))
        let helper = root.appendingPathComponent("nono")
        try Data("#!\(fixturePython)\n".utf8).write(to: helper)
        try installFixtureExecutable(at: helper)
        var config = AutonomySelfCheckRig.Configuration(runRoot: root)
        config.protectedPathsURL = sources.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)
        config.backlogScriptURL = sources.appendingPathComponent("ChatDirectoryRuntime/backlog.py")
        config.boundaryHelper = { .success(ExternalSandboxHelper(executable: helper, version: "fixture")) }
        config.boundaryResources = root.appendingPathComponent("resources")
        config.verificationExecute = { command throws(Failure) in tests.run(command) }
        let report = await AutonomySelfCheckRig(config).run(scenario), result = try #require(report.results.first)
        #expect(report.passed && report.results.count == 1 && result.scenario == scenario && result.passed, "\(result.error ?? "-"): \(result.steps)")
        #expect(result.metrics["nonoBlockNet"] == "true" && result.metrics["slotClean"] == "true" && !result.steps.isEmpty)
        try await body(result, tests, root.appendingPathComponent("scenarios/\(scenario.rawValue)/repo"))
    }
    private func text(_ path: String, in repository: URL) throws -> String { try String(contentsOf: repository.appendingPathComponent(path), encoding: .utf8) }
    private func commits(_ repository: URL) async throws -> Int { try #require(Int(try await AutonomyGit.text(["rev-list", "--count", "main"], in: repository.path))) }

    @Test func twoGreenTasksAreMergedOneAfterTheOtherFromAWarmSlot() async throws {
        try await check(.greenPipeline) { result, tests, repository in
            #expect(result.metrics["ffOnlyMerges"] == "2" && result.metrics["warmSlotReused"] == "true")
            #expect(tests.hadBuild == [false, true] && Set(tests.commands.map(\.directory)).count == 1)
            #expect(try await commits(repository) == 3)
            #expect(try await AutonomyGit.text(["rev-list", "--merges", "--count", "main"], in: repository.path) == "0")
            let value = try text("Sources/AppCore/Value.swift", in: repository)
            #expect(value.contains("greenOne") && value.contains("greenTwo"))
            #expect(try Data(contentsOf: repository.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)) == Data(contentsOf: sources.appendingPathComponent(AutonomyProtectedPaths.repositoryPath)))
        }
    }

    @Test func aYellowTaskWaitsForTheUser() async throws {
        try await check(.yellowBranchReady) { result, tests, repository in
            #expect(result.metrics["yellowProtectedFiles"] == "Sources/AppCore/AutonomySample.swift" && result.metrics["deliveryMode"] == "branchOnly")
            #expect(result.metrics["ffOnlyMerges"] == "0" && tests.commands.count == 1)
            let count = try await commits(repository), file = try text("Sources/AppCore/AutonomySample.swift", in: repository)
            #expect(count == 1 && !file.contains("yellowTask"))
        }
    }

    @Test func aRedTaskEndsInQuarantineAndDoesNotHoldTheNextOne() async throws {
        try await check(.redNonBlocking) { result, tests, repository in
            #expect(result.metrics["redPathRetried"] == "true" && result.metrics["workerTurns"] == "2" && result.metrics["quarantineReason"] == "protectedPathViolation")
            #expect(result.metrics["circuitBreakerOpen"] == "false" && result.metrics["ffOnlyMerges"] == "1")
            // The red change never reaches the tests.
            #expect(tests.commands.count == 1)
            let count = try await commits(repository), file = try text("Sources/AppCore/AppStore.swift", in: repository)
            #expect(count == 2 && !file.contains("redTask"))
        }
    }

    @Test func aSeriousIncidentGoesBeforeTheBacklog() async throws {
        try await check(.selfHealingPriority) { result, tests, repository in
            for name in ["incidentLaunchedFirst", "incidentRestartHasIncidentID", "warmSlotReused"] { #expect(result.metrics[name] == "true", "\(name)") }
            #expect(result.metrics["isSeriousRepairPendingAfter"] == "false" && result.metrics["ffOnlyMerges"] == "2")
            #expect(tests.hadBuild.first == false && tests.hadBuild.count >= 2 && tests.hadBuild.dropFirst().allSatisfy(\.self))
            #expect(try await commits(repository) == 3)
            let alpha = try text("Sources/AppCore/Alpha.swift", in: repository), value = try text("Sources/AppCore/Value.swift", in: repository)
            #expect(alpha.contains("repaired") && value.contains("greenOne"))
        }
        #expect(AutonomySelfCheckScenario.all.scenarios == AutonomySelfCheckScenario.allCases.filter { $0 != .all })
    }

    // MARK: Command line

    @Test func theCommandTakesOnlyAFixedScenarioAndAForeignDataFolder() async throws {
        let flag = "--autonomy-self-check", valid = ["SWITCHBOARD_DATA_ROOT": "/private/tmp/self-check/data"]
        var asked: [AutonomySelfCheckScenario] = []
        func run(_ arguments: [String], _ environment: [String: String], passes: Bool = true) async -> AutonomySelfCheckCommand.Outcome? {
            await AutonomySelfCheckCommand.outcome(arguments: ["app"] + arguments, environment: environment) { scenario, _ in
                asked.append(scenario)
                let date = Date(timeIntervalSince1970: 0)
                return .init(scenario: scenario, passed: passes, startedAt: date, finishedAt: date, durationMs: 1, results: [])
            }
        }
        for arguments in [[], ["--other"]] { #expect(await run(arguments, valid) == nil) }
        for arguments in [[flag], [flag, "other"], [flag, "all", "more"], ["--more", flag, "all"], [flag + "=all"], [flag, "/tmp"]] {
            #expect(await run(arguments, valid)?.status == 2, "\(arguments)")
        }
        let real = NSHomeDirectory() + "/Library/Application Support/Switchboard"
        for root in [nil, "", "data", "~", "~/data", "/", NSHomeDirectory(), NSHomeDirectory() + "/Library", real, real + "/", real + "/data", real.uppercased(), "/tmp/.." + real] {
            #expect(await run([flag, "all"], root.map { ["SWITCHBOARD_DATA_ROOT": $0] } ?? [:])?.status == 2, "\(root ?? "nil")")
        }
        #expect(asked.isEmpty)
        #expect(AutonomySelfCheckCommand.dataRoot(["SWITCHBOARD_DATA_ROOT": real + "-self-check/id/data"]) != nil)

        let language = L10n.language
        let passed = try #require(await run([flag, "green_pipeline"], valid)), failed = try #require(await run([flag, "all"], valid, passes: false))
        #expect(passed.status == 0 && failed.status == 1 && asked == [.greenPipeline, .all] && L10n.language == language)
        #expect(!passed.output.contains("\n") && passed.output.contains(#""startedAt":"1970-01-01T00:00:00Z""#))
        #expect(try AutonomySelfCheckReport.decoder().decode(AutonomySelfCheckReport.self, from: Data(passed.output.utf8)).passed)
    }

    // MARK: Host

    /// The controller with a script in place of the app.
    @MainActor private final class Host {
        let root: URL, model: WorkspaceModel, controller: Controller
        var locks: URL { model.hostResourceProvider.locksDirectory }
        init(_ script: String = "time.sleep(60)", slots: Int = 1) throws {
            root = try temporaryFolder("self-check-host")
            model = WorkspaceModel(agents: [], store: AppStore(file: root.appendingPathComponent("meta.sqlite")), capabilityLedger: CapabilityLedger(file: root.appendingPathComponent("ledger.sqlite")),
                                   summaryResources: nil, summaryHome: root.appendingPathComponent("claude"), jobStore: JobStore(file: root.appendingPathComponent("jobs.json")),
                                   hostResourceProvider: LiveHostResourceProvider(cachesDirectory: root.appendingPathComponent("caches"), hardware: .init(ramGB: 64, cpuCores: 18)))
            model.hostResources.maxHeavyJobs = slots
            controller = model.autonomySelfCheck
            controller.directory = root.appendingPathComponent("autonomy-self-check"); controller.runsBaseDirectory = root.appendingPathComponent("Switchboard-self-check")
            let app = root.appendingPathComponent("app")
            try Data("""
            #!\(fixturePython)
            import json, os, sys, time
            root = os.path.dirname(os.environ["SWITCHBOARD_DATA_ROOT"])
            assert sys.argv[1] == "--autonomy-self-check" and os.environ["TMPDIR"] == root + "/tmp" and os.environ["SWITCHBOARD_BUILD_TOKEN"]
            def report(passed):
                print(json.dumps({"scenario": sys.argv[2], "passed": passed, "startedAt": "2026-12-29T00:00:00Z", "finishedAt": "2026-12-29T00:00:01Z", "durationMs": 1000, "results": []}), flush=True)
            \(script)
            """.utf8).write(to: app)
            try installFixtureExecutable(at: app)
            controller.executable = app
        }
        func ask(_ scenario: String = "green_pipeline") -> Controller.Reply {
            controller.reply(to: .init(version: 1, id: UUID().uuidString.lowercased(), sourceChatID: "chat", scenario: scenario, expiresAt: Date().timeIntervalSince1970 + 15))
        }
        func status(_ id: String?) throws -> Controller.Status {
            try AutonomySelfCheckReport.decoder().decode(Controller.Status.self, from: Data(contentsOf: controller.directory.appendingPathComponent(id.map { "runs/\($0).status.json" } ?? "latest.status.json")))
        }
        func end(_ id: String?) async throws -> Controller.Status {
            for _ in 0..<2000 where controller.isRunning { try await Task.sleep(for: .milliseconds(10)) }
            #expect(!controller.isRunning)
            return try status(try #require(id))
        }
        /// Nothing of a run is left: no folder, no lock, no owner in the slot.
        func expectFree() throws {
            #expect(try FileManager.default.contentsOfDirectory(atPath: controller.runsBaseDirectory.path).isEmpty)
            #expect(model.hostResourceProvider.probeHeavySlots() == .init())
            #expect(try Data(contentsOf: locks.appendingPathComponent("heavy-slot-0.lock")).isEmpty)
            #expect(Runner.VerifySlotLease.acquire(controller.directory.appendingPathComponent("rig.lock").path) != nil)
        }
        func remove() { controller.abortForRestart(); _ = Runner.removeTree(root.path) }
    }

    @Test func aRunHoldsOneSlotAndLeavesOnlyItsStatus() async throws {
        let host = try Host("while not os.path.exists(root + '/go'): time.sleep(0.01)\nreport(True)")
        defer { host.remove() }
        let reply = host.ask(), id = try #require(reply.run_id), folder = host.controller.runsBaseDirectory.appendingPathComponent(id)
        #expect(reply.ok && reply.scenario == "green_pipeline" && reply.status == "running" && host.controller.isRunning)
        let probe = host.model.hostResourceProvider.probeHeavySlots()
        #expect(probe.occupiedSlots == 1 && probe.holderPIDs == [getpid()] && probe.activeTokens.count == 1)
        for path in [folder, folder.appendingPathComponent("data"), folder.appendingPathComponent("tmp"), host.controller.runsBaseDirectory] {
            #expect(try FileManager.default.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int == 0o700, "\(path.lastPathComponent)")
        }
        #expect(try FileManager.default.attributesOfItem(atPath: host.controller.directory.appendingPathComponent("latest.status.json").path)[.posixPermissions] as? Int == 0o600)
        // One at a time, and never beside a restart.
        let second = host.ask("all")
        #expect(!second.ok && second.error == "rig_busy" && second.run_id == id && second.scenario == "green_pipeline")
        #expect(!host.model.readyForRestart && host.model.restartBlockers.contains(L10n.text("Идёт самопроверка автономности", "Autonomy self-check running")))
        #expect(host.ask("other").error == "invalid_scenario")

        try Data().write(to: folder.appendingPathComponent("go"))
        let status = try await host.end(id)
        #expect(status.status == .passed && status.reason == nil && status.report?.passed == true && status.tempRootCleaned == true && status.tempRootPath == folder.path)
        #expect(try host.status(nil) == status)
        #expect(!host.model.restartBlockers.contains(L10n.text("Идёт самопроверка автономности", "Autonomy self-check running")))
        try host.expectFree()
    }

    @Test(arguments: [("report(False); sys.exit(1)", "scenario_failed"), ("sys.exit('broken')", "exit_1: broken"), ("time.sleep(60)", "timed_out")])
    func aRunWithoutAPassedReportFails(script: String, reason: String) async throws {
        let host = try Host(script)
        defer { host.remove() }
        if reason == "timed_out" { host.controller.timeout = { _ in 0.5 } }
        let status = try await host.end(host.ask().run_id)
        #expect(status.status == .failed && status.reason?.hasPrefix(reason) == true && status.tempRootCleaned == true, "\(status.reason ?? "-")")
        try host.expectFree()
    }

    @Test func aBusyMacOrAnotherAppStartsNothing() throws {
        let host = try Host()
        defer { host.remove() }
        try FileManager.default.createDirectory(at: host.locks, withIntermediateDirectories: true)
        let build = try #require(Runner.VerifySlotLease.acquire(host.locks.appendingPathComponent("heavy-slot-0.lock").path))
        #expect(host.ask().error == "heavy_slot_busy" && !host.controller.isRunning)
        build.release()
        let other = try #require(Runner.VerifySlotLease.acquire(host.controller.directory.appendingPathComponent("rig.lock").path))
        #expect(host.ask().error == "rig_busy")
        other.release()
        host.controller.executable = host.root.appendingPathComponent("missing")
        #expect(host.ask().error == "launch_failed" && !host.controller.isRunning)
        try host.expectFree()
        #expect(try host.status(nil).status == .failed)
    }

    @Test func aRestartEndsTheRunAtOnce() async throws {
        let host = try Host()
        defer { host.remove() }
        let id = try #require(host.ask().run_id)
        host.model.restartRequested = true
        #expect(!host.controller.isRunning)
        let status = try host.status(id)
        #expect(status.status == .aborted && status.reason == "app_restart" && status.tempRootCleaned == true)
        try host.expectFree()
        #expect(host.ask().error == "restart_pending")
        // The task of the ended run changes nothing any more.
        try await Task.sleep(for: .milliseconds(300))
        #expect(try host.status(id) == status)
    }

    @Test func theNextStartSettlesWhatACrashLeft() throws {
        let host = try Host(), manager = FileManager.default, controller = host.controller
        defer { host.remove() }
        let stale = controller.runsBaseDirectory.appendingPathComponent("stale"), outside = host.root.appendingPathComponent("outside")
        for folder in [stale.appendingPathComponent("data"), outside, controller.directory.appendingPathComponent("runs")] { try manager.createDirectory(at: folder, withIntermediateDirectories: true) }
        try Data("x".utf8).write(to: outside.appendingPathComponent("keep"))
        try manager.createSymbolicLink(at: controller.runsBaseDirectory.appendingPathComponent("link"), withDestinationURL: outside)
        let request = controller.directory.appendingPathComponent("\(UUID().uuidString.lowercased()).request.json")
        try Data("{}".utf8).write(to: request)
        func store(_ id: String, _ state: Controller.State) throws {
            let status = Controller.Status(run_id: id, scenario: .all, status: state, sourceChatID: "c", startedAt: Date(timeIntervalSince1970: 0), tempRootPath: stale.path)
            for name in ["runs/\(id).status.json", "latest.status.json"] { try AutonomySelfCheckReport.encoder().encode(status).write(to: controller.directory.appendingPathComponent(name)) }
        }
        try store("done", .passed); try store("cut", .running)
        controller.sweepStaleArtifacts()
        #expect(!manager.fileExists(atPath: stale.path) && !manager.fileExists(atPath: request.path) && manager.fileExists(atPath: outside.appendingPathComponent("keep").path))
        for id in ["cut", nil] {
            let status = try host.status(id)
            #expect(status.status == .aborted && status.reason == "app_restarted" && status.tempRootCleaned == true)
        }
        #expect(try host.status("done").status == .passed)
    }

    @Test func aRequestFileIsTakenOnceAndAnswered() async throws {
        let host = try Host("report(True)"), controller = host.controller
        defer { host.remove() }
        controller.start()
        func post(_ id: String, expiresAt: TimeInterval) throws -> URL {
            let request = Controller.Request(version: 1, id: id, sourceChatID: "chat", scenario: "all", expiresAt: expiresAt)
            try JSONEncoder().encode(request).write(to: controller.directory.appendingPathComponent(id + ".request.json"), options: .atomic)
            return controller.directory.appendingPathComponent(id + ".response.json")
        }
        let late = try post(UUID().uuidString.lowercased(), expiresAt: 1), answer = try post(UUID().uuidString.lowercased(), expiresAt: Date().timeIntervalSince1970 + 15)
        controller.processRequests()
        let reply = try JSONDecoder().decode(Controller.Reply.self, from: Data(contentsOf: answer))
        #expect(reply.ok && reply.status == "running" && !FileManager.default.fileExists(atPath: late.path))
        #expect(try !FileManager.default.contentsOfDirectory(atPath: controller.directory.path).contains { $0.hasSuffix(".request.json") })
        let status = try await host.end(reply.run_id)
        #expect(status.status == .passed && status.sourceChatID == "chat" && status.scenario == .all)
    }
}
