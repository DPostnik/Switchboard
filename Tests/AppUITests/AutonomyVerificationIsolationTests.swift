import AgentContract
import Foundation
import TestSupport
import Testing
@testable import AppCore
@testable import AppUI

/// nono cannot start inside another sandbox, so the tests with the real one run only outside of it.
private let realHelper: ExternalSandboxHelper? = {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardizedFileURL
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
    probe.arguments = ["-p", "(version 1)(allow default)", "/usr/bin/true"]
    probe.standardError = FileHandle.nullDevice
    guard (try? probe.run()) != nil else { return nil }
    probe.waitUntilExit()
    guard probe.terminationStatus == 0 else { return nil }
    return try? ExternalSandboxHelper.verified(executable: root.appendingPathComponent(".build/nono/nono"), lock: root.appendingPathComponent("NonoRuntime/runtime.lock.json"))
}()

@Suite @MainActor struct AutonomyVerificationIsolationTests {
    private typealias Failure = AutonomyVerificationFailure
    private typealias Runner = AutonomyVerificationRunner

    /// The runner with a helper that starts the command without a sandbox: it shows the processes, not the isolation.
    @MainActor private final class RunnerFixture {
        let repair: AutonomyRepairFixture
        let runner: Runner
        let candidate: AutonomyCandidate
        let state: URL
        var model: WorkspaceModel { repair.model }

        init() async throws {
            repair = try await AutonomyRepairFixture()
            let model = repair.model, root = repair.automation.root
            state = repair.repository.appendingPathComponent(".build/verification")
            try repair.write("SandboxRuntime/mcp_relay.py", "", in: root.appendingPathComponent("resources"))
            let helper = root.appendingPathComponent("nono")
            try Data("#!\(fixturePython)\nimport os, sys\ncommand = sys.argv[sys.argv.index('--') + 1:]\nos.execvp(command[0], command)\n".utf8).write(to: helper)
            try installFixtureExecutable(at: helper)
            model.proposalBoundaryHelper = { .success(ExternalSandboxHelper(executable: helper, version: "fixture")) }
            model.proposalBoundaryResources = root.appendingPathComponent("resources")
            model.state.projects[0].accessPresets = ["github", "apple-signing", "swift"]
            model.autonomyWatchdog.readSignature = { _ in .init(teamID: "TEAM", cdHash: String(repeating: "a", count: 40)) }
            runner = Runner(model: model) { [weak model] in model?.state.projects.first }

            let work = root.appendingPathComponent("candidate").path
            try await repair.git(["worktree", "add", "-q", "--detach", work, "main"])
            var run = AutonomyFixRun(incidentID: UUID(), fingerprint: "f", baseSHA: repair.base)
            run.worktreePath = work
            try repair.edit(run)
            candidate = .init(incidentID: run.incidentID, baseSHA: repair.base, tree: try await AutonomyGit.snapshot(of: work, base: repair.base), title: "Fix")
        }
        func finish() async { await repair.finish() }
        func text(_ name: String) -> String? { try? String(contentsOf: state.appendingPathComponent(name), encoding: .utf8) }
        func slow(_ command: String, _ seconds: Double) throws { try repair.write("slow-" + command, String(seconds), in: state) }
        /// The started command, once it runs.
        func pid() async throws -> Int32 {
            for _ in 0..<1000 where text("pid").flatMap(Int32.init) == nil { try await Task.sleep(for: .milliseconds(10)) }
            return try #require(text("pid").flatMap(Int32.init))
        }
        func install(_ staged: AutonomyStagedBuild) throws {
            let bundle = model.hostBundle.bundle
            try FileManager.default.createDirectory(at: bundle.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: model.autonomyWatchdog.watchdog.pendingBundle(staged.bootNonce), to: bundle)
        }
        func publish(_ staged: AutonomyStagedBuild, integrity: String) async -> Result<String, Failure> {
            do { return .success(try await runner.publish(candidate, batchID: staged.batchID, bundleSHA256: staged.bundleSHA256, gitIntegrity: integrity)) } catch { return .failure(error) }
        }
        func sandbox(_ stage: Runner.Stage, workspace: String? = nil, closed: [String] = []) throws -> Runner.Sandbox {
            try Runner.sandbox(stage, project: model.state.projects[0], workspace: workspace ?? repair.repository.path, reads: [], closed: closed, workerID: "verify-test",
                               helper: model.proposalBoundaryHelper(), resources: model.proposalBoundaryResources)
        }
    }

    // MARK: Rights of each stage

    @Test func everyStageHasOnlyItsOwnRights() async throws {
        let fixture = try await RunnerFixture()
        func commands(_ sandbox: Runner.Sandbox) -> Set<String> { Set(sandbox.launch.plan.commands.map(\.name)) }
        let folder = fixture.repair.automation.root.appendingPathComponent("tests")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let tests = try fixture.sandbox(.tests, workspace: folder.path, closed: [fixture.repair.repository.path])
        #expect(commands(tests).isDisjoint(with: ["git", "gh", "codesign", "security"]))
        let repository = fixture.repair.repository.resolvingSymlinksInPath().path
        #expect(!tests.launch.plan.grants.contains { $0.path == repository || $0.path.hasPrefix(repository + "/") || (repository + "/").hasPrefix($0.path + "/") && $0.mode == .allow })
        let command = tests.command("/usr/bin/xcrun", ["swift", "test"]).arguments, helper = try #require(command.firstIndex(of: tests.launch.helper.executable.path))
        #expect(Array(command[(helper + 1)...(helper + 2)]) == ["run", "--block-net"])

        let build = try fixture.sandbox(.build), publish = try fixture.sandbox(.publish)
        #expect(commands(build).contains("codesign") && commands(build).isDisjoint(with: ["git", "gh"]))
        #expect(commands(publish).contains("git") && commands(publish).isDisjoint(with: ["codesign", "security"]))
        for sandbox in [build, publish] { #expect(!sandbox.command("/usr/bin/env", []).arguments.contains("--block-net")) }
        // The queue's Web checks run code of the candidate.
        #expect(throws: Failure.notAllowed("node")) { try fixture.sandbox(.webBuild) }
        fixture.model.state.projects[0].accessPresets?.append("node")
        let web = try fixture.sandbox(.webBuild)
        #expect(commands(web).isDisjoint(with: ["git", "gh", "codesign", "security"]) && web.command("/usr/bin/env", []).arguments.contains("--block-net"))
        // Tests that could write into the repository are refused as a whole.
        #expect(throws: Failure.notAllowed("folder")) { try fixture.sandbox(.tests, closed: [fixture.repair.repository.appendingPathComponent("build").path]) }
        await fixture.finish()
    }

    @Test func aStageNeedsTheProjectsConsent() throws {
        var project = Project(path: "/tmp/p")
        project.accessPresets = ["github"]
        #expect(throws: Failure.notAllowed("apple-signing")) { try Runner.profile(.build, for: project) }
        project.accessPresets = ["apple-signing"]
        #expect(throws: Failure.notAllowed("github")) { try Runner.profile(.publish, for: project) }
        project.commandSandbox = false
        for stage in Runner.Stage.allCases { #expect(throws: Failure.notAllowed("command_sandbox")) { try Runner.profile(stage, for: project) } }
        // Single commands that the user trusts for attended work open nothing either.
        project.commandSandbox = true; project.accessPresets = ["apple-signing", "github"]; project.sandboxCommands = ["git push", "/opt/homebrew/bin/gh pr", "codesign"]
        func trusted(_ stage: Runner.Stage) throws -> [String] { try Runner.profile(stage, for: project).commandSandbox?.unsandboxed ?? [] }
        #expect(try !trusted(.build).contains { $0.hasPrefix("git") || $0.contains("gh") } && !trusted(.publish).contains { $0.hasPrefix("codesign") })
    }

    @Test func theFixWorkerCanNeitherPushNorRestartTheApp() throws {
        var project = Project(path: "/tmp/p")
        project.accessPresets = ["github", "apple-signing"]; project.sandboxCommands = ["git push"]
        let role = try #require(AgentRoleCatalog.internalRole(AgentRoleID.autonomyFixWorker)), profile = role.profile(for: project)
        for command in ["git push", "git push origin main", "codesign -s - x"] {
            guard case .deny = AgentCommandPolicy.inspectRestriction(command: command, profile: profile, cwd: project.path, boundary: true) else { Issue.record("Not denied: \(command)"); continue }
        }
        // A build that does not know the role reads it as a role without any right.
        var chat = Chat(id: "f", projectID: project.id, title: "Fix", model: "")
        chat.roleID = "autonomy-fix-worker-of-a-newer-build"
        #expect(chat.resolvedRole(in: project, catalog: AgentRoleCatalog()).profile == AgentRole.unreadableProfile)
    }

    @Test func theFixWorkerIsNotOfferedTheRestart() async throws {
        let fixture = try await RunnerFixture(), model = fixture.model, project = model.state.projects[0]
        let bundle = fixture.repair.repository.appendingPathComponent("build/\(AppIdentity.bundleName)")
        model.hostBundle = (bundle, bundle.appendingPathComponent("Contents/MacOS/\(AppIdentity.executableName)"))
        func arguments(_ role: String) throws -> [String] {
            let permissions = try #require(model.roleCatalog.role(role)).profile(for: project)
            return try #require(model.initialChatDirectoryArguments(id: "f", agent: fixture.repair.automation.connection, projectPath: project.path, projectID: project.id,
                                                                    projectName: project.name, permissions: permissions, roleID: role, script: fixture.repair.repository))
        }
        #expect(try arguments(AgentRoleID.autonomyFixWorker).contains(ChatDirectory.Flag.noRestart) && !arguments(AgentRoleID.developer).contains(ChatDirectory.Flag.noRestart))
        await fixture.finish()
    }

    // MARK: V1

    @Test func theTestsRunOnlyInACopyOfTheBaseWithTheChange() async throws {
        let fixture = try await RunnerFixture()
        var folder: URL?
        fixture.runner.execute = { command in
            let copy = URL(fileURLWithPath: command.directory)
            folder = copy
            #expect(command.stage == .tests && command.arguments.last?.contains("valueIsTwo") == true)
            #expect(command.arguments.contains("--force-resolved-versions") && command.arguments.contains("--disable-index-store"))
            #expect(command.arguments.contains("-disable-sandbox") && !command.arguments.contains("--cache-path"))
            #expect((try? String(contentsOf: copy.appendingPathComponent("Sources/App/Value.swift"), encoding: .utf8)) == "let value = 2\n")
            #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent(".git").path))
            return .init(status: 0, log: "Test run with 1 test in 1 suite passed")
        }
        #expect(try await fixture.runner.runTests(fixture.candidate).contains("passed"))
        let copy = try #require(folder)
        #expect(copy.lastPathComponent.hasPrefix("autonomy-test-") && !FileManager.default.fileExists(atPath: copy.path))
        #expect(fixture.text("status.json") == nil)
        // No executed test is no proof.
        fixture.runner.execute = { _ in .init(status: 0, log: "Test run with 0 tests passed") }
        await #expect(throws: Failure.noTests) { try await fixture.runner.runTests(fixture.candidate) }
        fixture.runner.execute = { _ in .init(status: 1, log: "failed") }
        await #expect(throws: Failure.testsFailed(log: "failed")) { try await fixture.runner.runTests(fixture.candidate) }
        await fixture.finish()
    }

    @Test func onlyAPassedRunWithTestsIsAProof() {
        let passed = ["Test run with 12 tests in 2 suites passed", "Test Suite 'All tests' passed at 2026-12-28 10:00:00.000.\n\t Executed 3 tests, with 0 failures (0 unexpected) in 0.1 (0.2) seconds",
                      "      Tests  12 passed (12)", "\u{1B}[2m      Tests \u{1B}[22m \u{1B}[1m\u{1B}[32m3 passed\u{1B}[39m\u{1B}[22m | 1 skipped (4)",
                      "Test Suite 'Selected tests' passed at 10:00.\n\t Executed 1 test, with 0 failures (0 unexpected)"]
        // The end that is kept for people no longer holds the summary.
        for output in passed { #expect(Runner.provesTests("Building\n" + output + "\n" + String(repeating: "warning: noise\n", count: 2000)), "\(output)") }
        for output in ["", "Test run with 0 tests passed", "Test Suite 'All tests' passed at 10:00.\n\t Executed 0 tests, with 0 failures", "Test Suite 'All tests' failed at 10:00.\n\t Executed 3 tests, with 1 failure",
                       " Tests  no tests", " Tests  1 failed | 2 passed (3)", " Test Files  1 passed (1)", " Tests  0 passed (0)",
                       "Test Suite 'ATests' passed at 10:00.\n\t Executed 3 tests, with 0 failures"] { #expect(!Runner.provesTests(output), "\(output)") }
    }

    @Test func aChangeWithoutTestFilesRunsTheTestsOfItsModules() async throws {
        let fixture = try await RunnerFixture(), repair = fixture.repair
        for path in ["Tests/AppCoreTests/ATests.swift", "Tests/AppCoreTests/AgentContractTests.swift", "Tests/AppUITests/BTests.swift"] { try repair.write(path, "import Testing\n") }
        let base = try await repair.commit("tests")
        func filter(_ paths: [String]) async throws -> String? {
            for path in paths { try repair.write(path, "let x = 1\n") }
            let tree = try await AutonomyGit.snapshot(of: repair.repository.path, base: base)
            for path in paths { try FileManager.default.removeItem(at: repair.repository.appendingPathComponent(path)) }
            return try await Runner.testFilter(.init(incidentID: UUID(), baseSHA: base, tree: tree, title: ""), in: repair.repository.path)
        }
        #expect(try await filter(["Sources/AppCore/A.swift"]) == "(^|[./])(AppCoreTests)[./]")
        #expect(try await filter(["Sources/AppUI/A.swift", "Sources/AppTranscript/B.swift", "Sources/AgentContract/C.swift"]) == "(^|[./])(AgentContractTests|AppUITests)[./]")
        // No target of that name, and a module that nothing names.
        #expect(try await filter(["Sources/AppCore/A.swift", "Sources/ClaudeAdapter/A.swift"]) == nil)
        #expect(try await filter(["Sources/Other/A.swift"]) == nil)
        await #expect(throws: Failure.noTests) { try await filter(["docs/a.md"]) }
        #expect(!Runner.swiftTestArguments(filter: nil).contains("--filter"))
        await fixture.finish()
    }

    @Test func offlineTestsSeedSwiftPMCacheFromRepositoryWhenSharedCacheMissesDependency() async throws {
        let fixture = try await RunnerFixture()
        let emptySharedCache = fixture.repair.automation.root.appendingPathComponent("empty-swiftpm-cache", isDirectory: true)
        try FileManager.default.createDirectory(at: emptySharedCache, withIntermediateDirectories: true)
        fixture.runner.swiftPMCache = emptySharedCache
        try fixture.repair.write(".build/repositories/TOMLDecoder-3f1ebe57/HEAD", "ref: refs/heads/main\n")

        var seenCachePath: String?
        fixture.runner.execute = { command in
            if let flag = command.arguments.firstIndex(of: "--cache-path"), command.arguments.indices.contains(flag + 1) {
                let path = command.arguments[flag + 1]
                seenCachePath = path
                #expect(FileManager.default.fileExists(atPath: path + "/repositories/TOMLDecoder-3f1ebe57/HEAD"))
            }
            #expect(command.arguments.contains("--force-resolved-versions"))
            return .init(status: 0, log: "Test run with 1 test in 1 suite passed")
        }
        _ = try await fixture.runner.runTests(fixture.candidate)
        #expect(seenCachePath?.hasSuffix("/.swiftpm-cache") == true)

        // Once the shared cache holds the same dependency, `runTests` reuses it directly without copying.
        try fixture.repair.write("repositories/TOMLDecoder-3f1ebe57/HEAD", "ref: refs/heads/main\n", in: emptySharedCache)
        seenCachePath = nil
        _ = try await fixture.runner.runTests(fixture.candidate)
        #expect(seenCachePath == nil)
        await fixture.finish()
    }

    // MARK: Web

    @Test func theKindOfAChangeFollowsFromItsFiles() {
        func isWebOnly(_ files: [String]) -> Bool { Runner.isWebOnlyDiff(files, changelogFragment: "changelog.d/e4-1.md") }
        #expect(isWebOnly(["Web/src/a.ts"]) && isWebOnly(["Web/src/a.ts", "changelog.d/e4-1.md", "guides/FEATURE_MAP.md"]))
        for files in [[], ["guides/FEATURE_MAP.md"], ["Web/src/a.ts", "Sources/A.swift"], ["Web/src/a.ts", "changelog.d/other.md"], ["Website/a.ts"], ["Web/src/a.ts", "web/b.ts"]] { #expect(!isWebOnly(files), "\(files)") }
        #expect(Runner.editsWebDependencies(["Web/package.json"]) && Runner.editsWebDependencies(["Web/package-lock.json"]) && !Runner.editsWebDependencies(["Web/src/package.json"]))
    }

    @Test func onlyPackagesForAnotherSystemMayBeMissing() {
        func lock(_ packages: String) -> Data { Data(#"{"packages":{"":{"version":"1"}\#(packages)}}"#.utf8) }
        func matches(_ wanted: String, _ installed: String) -> Bool { Runner.webLockMatches(lock(wanted), installed: Data(#"{"packages":{\#(installed)}}"#.utf8), os: "darwin", cpu: "arm64") }
        let a = #""a":{"version":"1","integrity":"i","resolved":"r"}"#
        #expect(matches("," + a, a) && !matches("," + a, "") && !matches("", a) && !matches("," + a, a.replacingOccurrences(of: "\"i\"", with: "\"x\"")))
        for other in [#""optional":true,"os":["linux"]"#, #""optional":true,"os":"linux""#, #""optional":true,"cpu":["x64"]"#, #""optional":true,"os":["!darwin"]"#] { #expect(matches("," + a + #","b":{\#(other)}"#, a), "\(other)") }
        for needed in [#""os":["linux"]"#, #""optional":true"#, #""optional":true,"os":["darwin"],"cpu":["arm64"]"#, #""optional":true,"os":["any"]"#] { #expect(!matches("," + a + #","b":{\#(needed)}"#, a), "\(needed)") }
        #expect(!Runner.webLockMatches(Data("{}".utf8), installed: Data("{}".utf8)))
    }

    /// A repository with a Web app and its installed dependencies; returns its commit.
    private func addWeb(_ fixture: RunnerFixture) async throws -> String {
        let repair = fixture.repair, lock = #"{"packages":{"":{},"node_modules/a":{"version":"1"}}}"#
        try repair.write(".gitignore", ".build/\nbuild/\nnode_modules\n")
        try repair.write("Web/package.json", "{}"); try repair.write("Web/package-lock.json", lock); try repair.write("Web/src/a.ts", "1\n")
        try repair.write("Web/node_modules/.package-lock.json", #"{"packages":{"node_modules/a":{"version":"1"}}}"#)
        fixture.model.state.projects[0].accessPresets?.append("node")
        return try await repair.commit("web")
    }
    private func change(_ fixture: RunnerFixture, _ base: String, _ files: [String: String]) async throws -> AutonomyCandidate {
        for (path, text) in files { try fixture.repair.write(path, text) }
        let tree = try await AutonomyGit.snapshot(of: fixture.repair.repository.path, base: base)
        try await fixture.repair.git(["clean", "-q", "-f", "-d"]); try await fixture.repair.git(["checkout", "-q", "--", "."])
        return .init(incidentID: UUID(), baseSHA: base, tree: tree, title: "Web")
    }

    @Test func theWebChecksRunInACopyWithTheInstalledDependencies() async throws {
        let fixture = try await RunnerFixture(), base = try await addWeb(fixture), modules = fixture.repair.repository.path + "/Web/node_modules"
        let candidate = try await change(fixture, base, ["Web/src/a.ts": "2\n", "Web/src/a.test.ts": "it\n"])
        var commands: [[String]] = [], folder = ""
        fixture.runner.execute = { command in
            commands.append(command.arguments); folder = (command.directory as NSString).deletingLastPathComponent
            #expect(command.stage == .tests && command.sandbox.blocksNetwork && command.directory.hasSuffix("/Web"))
            #expect((try? String(contentsOfFile: command.directory + "/src/a.ts", encoding: .utf8)) == "2\n")
            #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: command.directory + "/node_modules")) == modules)
            for name in ["TMPDIR", "VITE_CACHE_DIR", "npm_config_cache"] { #expect(command.extraEnvironment[name]?.hasPrefix(folder + "/.vite-cache/") == true) }
            let repository = fixture.repair.repository.resolvingSymlinksInPath().path
            let grants = command.sandbox.launch.plan.grants.filter { $0.path == repository || $0.path.hasPrefix(repository + "/") }
            #expect(!grants.isEmpty && grants.allSatisfy { $0.mode == .read && $0.path == repository + "/Web/node_modules" })
            return .init(status: 0, log: " Tests  1 passed (1)")
        }
        #expect(try await fixture.runner.runWebChecks(candidate).contains("1 passed"))
        #expect(commands == [["npm", "test", "--", "--configLoader", "runner", "src/a.test.ts"], ["npm", "run", "build", "--", "--configLoader", "runner"]])
        #expect(!FileManager.default.fileExists(atPath: folder) && FileManager.default.fileExists(atPath: modules + "/.package-lock.json"))

        // Without a changed test all of them run, and none that ran is no proof.
        let plain = try await change(fixture, base, ["Web/src/a.ts": "3\n"])
        commands = []
        fixture.runner.execute = { command in commands.append(command.arguments); return .init(status: 0, log: "") }
        await #expect(throws: Failure.noTests) { try await fixture.runner.runWebChecks(plain) }
        #expect(commands == [["npm", "test", "--", "--configLoader", "runner"]])
        fixture.runner.execute = { command in .init(status: command.arguments.contains("build") ? 2 : 0, log: " Tests  1 passed (1)") }
        await #expect(throws: Failure.testsFailed(log: " Tests  1 passed (1)")) { try await fixture.runner.runWebChecks(plain) }
        // A runtime/sandbox abort (e.g. Node 24 SIGABRT in init) is classified as an environment failure, not testsFailed.
        fixture.runner.execute = { _ in .init(status: 134, log: "") }
        await #expect(throws: Failure.environmentFailure(status: 134, log: "")) { try await fixture.runner.runWebChecks(plain) }
        fixture.model.state.projects[0].accessPresets?.removeAll { $0 == "node" }
        await #expect(throws: Failure.notAllowed("node")) { try await fixture.runner.runWebChecks(plain) }
        await fixture.finish()
    }

    @Test func environmentFailuresAreClassifiedSeparatelyFromTestFailures() {
        #expect(Runner.isEnvironmentFailure(.init(status: 134, log: "")))
        #expect(Runner.isEnvironmentFailure(.init(status: 134, log: "Abort trap: 6")))
        #expect(Runner.isEnvironmentFailure(.init(status: 1, log: "dyld[123]: Library not loaded: libnode.137.dylib")))
        #expect(Runner.isEnvironmentFailure(.init(status: 1, log: "nono: error: sandbox failed")))
        #expect(Runner.isEnvironmentFailure(.init(status: 127, log: "env: npm: No such file or directory")))
        #expect(!Runner.isEnvironmentFailure(.init(status: 0, log: "")))
        #expect(!Runner.isEnvironmentFailure(.init(status: 1, log: "FAIL src/a.test.ts\nAssertionError: expected 1 to be 2")))
        #expect(!Runner.isEnvironmentFailure(.init(status: 134, log: "✘ Test example failed\nExpectation failed")))
        #expect(Runner.failure(for: .init(status: 134, log: "")) == .environmentFailure(status: 134, log: ""))
        #expect(Runner.failure(for: .init(status: 1, log: "FAIL src/a.test.ts")) == .testsFailed(log: "FAIL src/a.test.ts"))
    }

    @Test func verificationProcessesInheritPipeStdioNotUngrantedLogFile() async throws {
        let fixture = try await RunnerFixture()
        let check = AutonomyProjectCheck(
            projectID: fixture.model.state.projects[0].id,
            repository: fixture.repair.repository.path,
            subfolder: nil,
            baseSHA: fixture.repair.base,
            tree: nil,
            command: "\(fixturePython) -c 'import os, stat, sys; assert stat.S_ISFIFO(os.fstat(1).st_mode) and stat.S_ISFIFO(os.fstat(2).st_mode); print(\"pipe-stdout\"); print(\"pipe-stderr\", file=sys.stderr)'",
            prepareCommand: nil
        )
        let log = try await fixture.runner.runProjectCheck(check)
        #expect(log.contains("pipe-stdout") && log.contains("pipe-stderr"))
        await fixture.finish()
    }

    @Test func otherDependenciesStopTheWebChecks() async throws {
        let fixture = try await RunnerFixture(), base = try await addWeb(fixture), repair = fixture.repair, web = repair.repository.appendingPathComponent("Web")
        fixture.runner.execute = { _ in Issue.record("Started"); return .init(status: 0, log: "") }
        func isRefused(_ candidate: AutonomyCandidate) async -> Bool {
            do { _ = try await fixture.runner.runWebChecks(candidate); return false } catch { return error == .nodeModulesMismatch }
        }
        for file in ["Web/package.json", "Web/package-lock.json"] { #expect(await isRefused(try await change(fixture, base, [file: "{ }"])), "\(file)") }
        let candidate = try await change(fixture, base, ["Web/src/a.ts": "2\n"]), record = "Web/node_modules/.package-lock.json", installed = #"{"packages":{"node_modules/a":{"version":"1"}}}"#
        _ = try await Runner.verifyWebNodeModules(candidate, in: repair.repository.path)
        try repair.write(record, #"{"packages":{"node_modules/a":{"version":"2"}}}"#)
        #expect(await isRefused(candidate))
        try repair.write(record, installed)
        // The user has another lockfile in the project folder than the commit.
        try repair.write("Web/package-lock.json", "{}")
        #expect(await isRefused(candidate))
        try await repair.git(["checkout", "-q", "--", "."])
        let manager = FileManager.default
        try manager.moveItem(at: web.appendingPathComponent("node_modules"), to: web.appendingPathComponent("real"))
        try manager.createSymbolicLink(at: web.appendingPathComponent("node_modules"), withDestinationURL: web.appendingPathComponent("real"))
        #expect(await isRefused(candidate))
        await fixture.finish()
    }

    @Test func aWebOnlyBuildRunsOnlyTheWebChecks() async throws {
        let fixture = try await RunnerFixture(), base = try await addWeb(fixture)
        struct Manifest: Decodable { struct Check: Decodable { let kind: String, filters: [String] }; let id: String, checks: [Check], needs_live: Bool, restrictions: [String: Bool] }
        var manifests: [Manifest] = []
        fixture.runner.execute = { command in
            #expect(command.stage == .webBuild && command.sandbox.blocksNetwork)
            if command.arguments.contains("submit"), let file = command.arguments.last, let data = FileManager.default.contents(atPath: file), let manifest = try? JSONDecoder().decode(Manifest.self, from: data) {
                manifests.append(manifest)
                try? fixture.repair.write("status.json", #"{"schemaVersion":1,"tasks":[{"id":"\#(manifest.id)","status":"verified","batch_id":"b1"}]}"#, in: fixture.state)
            }
            return .init(status: 0, log: "")
        }
        #expect(try await fixture.runner.buildWebOnly(change(fixture, base, ["Web/src/a.ts": "2\n"])) == "b1")
        #expect(try await fixture.runner.buildWebOnly(change(fixture, base, ["Web/src/b.test.tsx": "it\n"])) == "b1")
        #expect(manifests.map { $0.checks.map(\.kind) } == [["web-build", "web-tests"], ["web-build", "web-tests"]] && manifests.map { $0.checks[1].filters } == [["all"], ["src/b.test.tsx"]])
        #expect(manifests.allSatisfy { !$0.needs_live && $0.restrictions.isEmpty })
        await fixture.finish()
    }

    @Test func aLogIsShortAndWithoutSecrets() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let token = "ghp_" + String(repeating: "a1B2", count: 9)
        try Data((String(repeating: "строка\n", count: 20_000) + "token \(token)\nend").utf8).write(to: file)
        let log = Runner.tail(file)
        #expect(log.utf8.count <= 8192 && log.hasSuffix("end") && !log.contains(token) && !log.contains("\u{FFFD}"))
    }

    @Test func materializeScriptsIncludesHostLocksRuntimeWhenPresent() async throws {
        let fixture = try await RunnerFixture(), repair = fixture.repair
        let withoutRuntime = try await fixture.runner.materializeScripts(repair.base, repository: repair.repository.path)
        #expect(FileManager.default.fileExists(atPath: withoutRuntime.appendingPathComponent("scripts/verify-project.py").path))
        #expect(!FileManager.default.fileExists(atPath: withoutRuntime.appendingPathComponent("ChatDirectoryRuntime/host_locks.py").path))

        try repair.write("ChatDirectoryRuntime/host_resources.py", "LIMIT = 4\n")
        try repair.write("ChatDirectoryRuntime/host_locks.py", "import importlib.util\nfrom pathlib import Path\n_s = importlib.util.spec_from_file_location('hr', Path(__file__).parent / 'host_resources.py')\n_m = importlib.util.module_from_spec(_s)\n_s.loader.exec_module(_m)\nLIMIT = _m.LIMIT\n")
        let withRuntimeBase = try await repair.commit("add host locks runtime")
        let withRuntime = try await fixture.runner.materializeScripts(withRuntimeBase, repository: repair.repository.path)
        #expect(FileManager.default.fileExists(atPath: withRuntime.appendingPathComponent("scripts/verify-project.py").path))
        #expect(FileManager.default.fileExists(atPath: withRuntime.appendingPathComponent("app-identity.json").path))
        #expect(FileManager.default.fileExists(atPath: withRuntime.appendingPathComponent("ChatDirectoryRuntime/host_locks.py").path))
        #expect(FileManager.default.fileExists(atPath: withRuntime.appendingPathComponent("ChatDirectoryRuntime/host_resources.py").path))
        await fixture.finish()
    }

    // MARK: V2 and V3

    @Test func aBuildIsStagedAndOnlyTheRunningOneIsPublished() async throws {
        let fixture = try await RunnerFixture(), integrity = try AutonomyGit.integrity(of: fixture.repair.repository.path)
        let staged = try await fixture.runner.build(fixture.candidate)
        let manifest = try #require(fixture.text("manifest"))
        #expect(manifest.contains(#""allow_tests": false"#) && manifest.contains(#""needs_live": true"#) && fixture.text("commands") == "submit\nrun\n")
        let bundle = fixture.model.autonomyWatchdog.watchdog.pendingBundle(staged.bootNonce)
        #expect(try AutonomyWatchdog.bundleSHA256(at: bundle) == staged.bundleSHA256)
        #expect(try FileManager.default.attributesOfItem(atPath: bundle.deletingLastPathComponent().path)[.posixPermissions] as? Int == 0o700)

        #expect(await fixture.publish(staged, integrity: integrity) == .failure(.bundle("not_running")))
        try fixture.install(staged)
        #expect(await fixture.publish(staged, integrity: integrity) == .success(String(repeating: "c", count: 40)))
        #expect(fixture.text("commands") == "submit\nrun\nconfirm-live\npublish\n")
        await fixture.finish()
    }

    @Test func aChangedHookOrMainStopsThePublication() async throws {
        let fixture = try await RunnerFixture(), repository = fixture.repair.repository, integrity = try AutonomyGit.integrity(of: repository.path)
        let staged = try await fixture.runner.build(fixture.candidate)
        try fixture.install(staged)
        let hook = repository.appendingPathComponent(".git/hooks/pre-push")
        try fixture.repair.write(".git/hooks/pre-push", "#!/bin/sh\n")
        #expect(await fixture.publish(staged, integrity: integrity) == .failure(.tampered))
        try FileManager.default.removeItem(at: hook)
        fixture.model.state.projects[0].accessPresets = ["apple-signing"]
        #expect(await fixture.publish(staged, integrity: integrity) == .failure(.notAllowed("github")))
        fixture.model.state.projects[0].accessPresets = ["github", "apple-signing"]
        try fixture.repair.write("Sources/App/Other.swift", "let other = 1\n")
        try await fixture.repair.commit("other")
        #expect(await fixture.publish(staged, integrity: integrity) == .failure(.staleBase))
        await #expect(throws: Failure.staleBase) { try await fixture.runner.build(fixture.candidate) }
        #expect(fixture.text("commands") == "submit\nrun\n")
        await fixture.finish()
    }

    @Test(arguments: ["signing", "stop", "github"]) func aWithdrawnRightEndsTheRunningProcess(_ change: String) async throws {
        let fixture = try await RunnerFixture(), runner = fixture.runner, candidate = fixture.candidate
        var staged: AutonomyStagedBuild?
        if change == "github" {
            staged = try await runner.build(candidate)
            try fixture.install(try #require(staged))
        }
        try fixture.slow(change == "github" ? "confirm-live" : "submit", 60)
        let integrity = try AutonomyGit.integrity(of: fixture.repair.repository.path)
        let work = Task { () -> Failure? in
            if let staged { if case .failure(let failure) = await fixture.publish(staged, integrity: integrity) { return failure }; return nil }
            do { _ = try await runner.build(candidate); return nil } catch { return error as? Failure }
        }
        let pid = try await fixture.pid()
        // Another setting does not end the stage.
        fixture.model.state.projects[0].name += "x"
        try await Task.sleep(for: .milliseconds(300))
        #expect(kill(pid, 0) == 0)
        switch change {
        case "signing": fixture.model.state.projects[0].accessPresets = ["github", "swift"]
        case "github": fixture.model.state.projects[0].accessPresets = ["apple-signing", "swift"]
        default: runner.stop()
        }
        #expect(await work.value == .revoked)
        #expect(kill(pid, 0) != 0)
        await fixture.finish()
    }

    @Test func aStopDuringThePushLeavesItsOutcomeUncertain() async throws {
        let fixture = try await RunnerFixture(), integrity = try AutonomyGit.integrity(of: fixture.repair.repository.path)
        let staged = try await fixture.runner.build(fixture.candidate)
        try fixture.install(staged)
        try fixture.slow("publish", 1)
        let work = Task { await fixture.publish(staged, integrity: integrity) }
        _ = try await fixture.pid()
        #expect(fixture.runner.isPushing)
        fixture.runner.stop()
        #expect(await work.value == .failure(.uncertain("stopped")))
        // The push itself was not cut.
        #expect(Runner.attemptedCommit("b1", repository: fixture.repair.repository.path)?.confirmed == true)
        await fixture.finish()
    }

    // MARK: Trains

    /// What the queue script is asked, without the arguments that name the script, the repository and the state folder.
    private func queueCommand(_ command: Runner.Command, _ fixture: RunnerFixture) -> [String] {
        let repository = fixture.repair.repository.path, arguments = command.arguments
        #expect(command.executable == "/usr/bin/env" && arguments.count > 8 && arguments[3].hasSuffix("/scripts/verify-project.py") && !arguments[3].hasPrefix(repository + "/"))
        #expect(Array(arguments[4..<8]) == ["--repo", repository, "--state-dir", repository + "/.build/verification"])
        return Array(arguments.dropFirst(8))
    }
    private func writeTasks(_ tasks: [(id: String, fields: String)], _ fixture: RunnerFixture) throws {
        try fixture.repair.write("status.json", #"{"schemaVersion":1,"tasks":[\#(tasks.map { #"{"id":"\#($0.id)",\#($0.fields)}"# }.joined(separator: ","))]}"#, in: fixture.state)
    }

    @Test func aTrainIsBuiltAndPublishedOnceWithTheCommitOfEachRun() async throws {
        struct Manifest: Decodable { let id: String, base: String, commit_message: String?, train_eligible: Bool?, needs_live: Bool, restrictions: [String: Bool] }
        let fixture = try await RunnerFixture(), repair = fixture.repair, base = fixture.candidate.baseSHA, train = UUID().uuidString
        let candidates = [fixture.candidate, try await change(fixture, base, ["Sources/App/Other.swift": "let other = 1\n"])], names = candidates.map { Runner.trainTask(train, $0.incidentID) }
        var commands: [[String]] = [], stages: [Runner.Stage] = [], manifests: [Manifest] = []
        fixture.runner.execute = { command in
            let arguments = queueCommand(command, fixture), batch = fixture.state.appendingPathComponent("batches/b1")
            commands.append(arguments); stages.append(command.stage)
            do {
                switch arguments[0] {
                case "submit": manifests.append(try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: URL(fileURLWithPath: arguments[1]))))
                case "train-run":
                    try repair.write("artifact/\(AppIdentity.bundleName)/app", "new", in: batch)
                    try repair.write("artifact/identity.json", #"{"executable_sha256":"e"}"#, in: batch); try repair.write("snapshot/manifest.json", #"{"digest":"d"}"#, in: batch)
                    try writeTasks(names.map { ($0, #""status":"awaiting_live","batch_id":"b1""#) }, fixture)
                case "publish":
                    try repair.write("publication-attempt.json", #"{"state":"published","plan":{"head":"\#(String(repeating: "1", count: 40))"}}"#, in: batch)
                    try writeTasks(names.enumerated().map { ($1, #""status":"published","batch_id":"b1","commit":"\#(String(repeating: String($0), count: 40))""#) }, fixture)
                default: break
                }
            } catch { Issue.record(error) }
            return .init(status: 0, log: "")
        }
        let staged = try await fixture.runner.buildTrain(candidates, trainID: train)
        #expect(staged.batchID == "b1" && staged.runIDs == Set(candidates.map(\.incidentID)))
        #expect(commands.map { $0[0] } == ["submit", "submit", "train-run"] && commands.prefix(2).allSatisfy { $0.count == 2 } && commands[2] == ["train-run", "--no-debounce"])
        #expect(manifests.map(\.id) == names && manifests.map(\.commit_message) == ["Fix", "Web"])
        #expect(manifests.allSatisfy { $0.base == base && $0.train_eligible == true && $0.needs_live && $0.restrictions == ["allow_tests": false] })

        try fixture.install(staged)
        let integrity = try AutonomyGit.integrity(of: repair.repository.path)
        commands = []
        let commits = try await fixture.runner.publishTrain(candidates, trainID: train, batchID: "b1", bundleSHA256: staged.bundleSHA256, gitIntegrity: integrity)
        #expect(candidates.map { commits[$0.incidentID] } == ["0", "1"].map { String(repeating: $0, count: 40) })
        // The queue knows the messages, so none is given.
        #expect(commands.count == 2 && commands[0].dropLast() == ["confirm-live", "b1"] && commands[0].last?.hasSuffix("/evidence.json") == true)
        #expect(commands.last == ["publish", "b1", "--expected-remote-base", base] && stages == [.build, .build, .build, .publish, .publish])
        await fixture.finish()
    }

    @Test(arguments: ["cancelled", "reverted"]) func aDiscardedTrainEndsInTheQueueWithItsState(_ state: String) async throws {
        let fixture = try await RunnerFixture(), train = UUID().uuidString, names = (0..<3).map { _ in Runner.trainTask(train, UUID()) }
        var commands: [[String]] = []
        fixture.runner.execute = { command in
            #expect(command.stage == .build)
            commands.append(queueCommand(command, fixture))
            return .init(status: 0, log: "")
        }
        // Nothing of the train is in the queue.
        try writeTasks([("another", #""status":"queued","train_id":"q2""#)], fixture)
        await fixture.runner.discardTrain(train, state: state)
        #expect(commands.isEmpty)
        try writeTasks([(names[0], #""status":"awaiting_live","train_id":"q1""#), (names[1], #""status":"awaiting_live","train_id":"q1""#), (names[2], #""status":"queued""#),
                        ("another", #""status":"queued","train_id":"q2""#)], fixture)
        if state == "cancelled" { await fixture.runner.discardTrain(train) } else { await fixture.runner.discardTrain(train, state: state) }
        #expect(commands == [["mark-train-state", "q1", "--state", state], ["cancel", names[2]]])
        await fixture.finish()
    }

    // MARK: The real sandbox

    @Test(.enabled(if: realHelper != nil, "nono cannot start inside another sandbox"))
    func theRealSandboxRefusesTheRepositoryAndTheNetwork() async throws {
        let fixture = try await RunnerFixture(), helper = try #require(realHelper), root = fixture.repair.automation.root
        fixture.model.proposalBoundaryHelper = { .success(helper) }
        let folder = root.appendingPathComponent("tests")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try fixture.repair.write(".build/verification/status.json", "{}")
        try fixture.repair.write("build/app", "old")
        let sandbox = try fixture.sandbox(.tests, workspace: folder.path, closed: [fixture.repair.repository.path]), plan = sandbox.launch.plan
        try plan.materialize()
        defer { plan.removeWorkerFolder() }
        func status(_ script: String) throws -> Int32 {
            let command = sandbox.command("/bin/sh", ["-c", script]), process = Process()
            process.executableURL = command.executable; process.arguments = command.arguments; process.currentDirectoryURL = folder
            process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()].merging(plan.environment) { _, new in new }
            process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
            try process.run(); process.waitUntilExit()
            return process.terminationStatus
        }
        #expect(try status("echo x > own") == 0)
        let repository = fixture.repair.repository.path
        #expect(try status("echo x > '\(repository)/.build/verification/status.json'") != 0 && status("echo x > '\(repository)/build/app'") != 0)
        #expect(try status("/usr/bin/curl -m 5 -s https://example.com") != 0)
        #expect(fixture.text("status.json") == "{}")
        await fixture.finish()
    }
}
